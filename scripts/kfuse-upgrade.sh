#!/usr/bin/env bash
#
# kfuse-upgrade.sh -- orchestrated kfuse upgrade.
# This copy (kloudfuse-ext/customer scripts/kfuse-upgrade.sh) is the
# source of truth.
#
# See deploy/UPGRADE-ORCHESTRATOR-DESIGN.md in kloudfuse/charts for the
# full design. Summary:
# a single `helm upgrade` is run with `updateStrategy: OnDelete` injected
# for all stateful tiers (so nothing stateful restarts on its own), then
# this script restarts pods in dependency order:
#   [jobs: pgdb, kafka topics] -> zookeeper -> kafka controller -> kafka broker
#     -> pinot broker -> pinot controller -> [job: setup-pinot]
#     -> pinot server offline -> pinot server realtime -> pinot minion
# restarting only StatefulSets whose revision actually changed. The pinot
# controller comes up on the new version BEFORE setup-pinot is awaited (new
# table configs may not validate against the old controller); servers restart
# only AFTER setup-pinot completes (so consuming segments open on the new
# schema).
#
# archive-writer is not orchestrated: it keeps RollingUpdate and Kubernetes
# rolls it as soon as helm applies. A background watcher (see
# archive_writer_watch) deletes old-revision archive-writer pods that are
# stuck not Ready -- e.g. crash-looping because a new pod already migrated
# the archive DB past what the old binary knows -- since they would otherwise
# block the rolling update forever. The upgrade waits for that rollout
# before its final verification.
#
# Usage:
#   kfuse-upgrade.sh upgrade  <values.yaml> <version|local> [options]
#   kfuse-upgrade.sh status   [options]
#   kfuse-upgrade.sh restart  <sts-name-or-class-glob> [options]
#   kfuse-upgrade.sh rollback [helm-revision] [options]
#   kfuse-upgrade.sh run-job  <job-name> [options]
#   kfuse-upgrade.sh flush-rollup [options]
#   kfuse-upgrade.sh zk-check [options]
#
# Pre-upgrade step: upgrading from < 4.4.0 to >= 4.4.0 first scales the
# metrics-transformer StatefulSet to 0 (it stops writing kf_metrics_rollup_topic)
# and flushes the kf_metrics_rollup table (wait for lag 0, pause consumption
# until all segments seal, resume from lastConsumed), then runs helm upgrade,
# which scales metrics-transformer back up. If anything fails before helm
# upgrade succeeds, metrics-transformer is scaled back up and the upgrade
# stops. The original replica count is kept in the StatefulSet annotation
# kfuse-upgrade/transformer-replicas, so a re-run after a crash still
# restores it. These steps run without asking (--yes is not needed);
# --skip-rollup-flush upgrades without them. 'flush-rollup' runs only the
# flush (e.g. to finish an interrupted one); it does not scale anything.
# The gate compares major.minor.patch, so a 4.3.1 release candidate counts
# as below 4.4.0.
#
# Rollback step: the 4.4.0+ chart drains the legacy kf_metrics_rollup_topic
# by setting retention.bytes/retention.ms/segment.bytes/segment.ms on it
# (it keeps about a minute of data). Those topic overrides survive a helm
# rollback, and a < 4.4.0 metrics-transformer writes that topic again. So
# 'rollback' from >= 4.4.0 to a revision whose chart is < 4.4.0 first deletes
# the four overrides (kafka-configs.sh in a broker pod) BEFORE helm rollback
# restarts anything; if it cannot, it stops with nothing rolled back.
# PLAINTEXT and SASL_PLAINTEXT client listeners are handled from the broker
# pod env; for TLS pass --kafka-command-config. --skip-rollup-topic-reset
# skips it (only if you have reset the topic yourself).
#
# Rollback check: pinot 4.4.1 can keep a table's IdealState in chunk
# resources (<table>_REALTIME__<n>, <table>_OFFLINE__<n>) and its segment
# metadata in buckets (PROPERTYSTORE/SEGMENTS_BUCKETED); a < 4.4.1 pinot
# reads neither, and its controllers, servers and brokers lose track of
# those segments. So a 'rollback' (or an 'upgrade' of an existing release)
# that may leave pinot below 4.4.1 first reads ZooKeeper through each pinot
# controller's /zk API, BEFORE anything changes. That is when the target
# chart is < 4.4.1 or not a version x.y.z (main, v4.4.0, unknown), whatever
# the installed version says (an interrupted rollback, or a < 4.4.1 chart
# with a 4.4.1 pinot image), and, for a >= 4.4.1 target, when its values
# (this run's -f and --set for an upgrade, helm's record of the revision's
# for a rollback) set the pinot image and that image differs from the live
# StatefulSets' or from what any running pinot pod runs (a pinot tag cannot
# be ordered; after a stopped run the pods do not run the spec's image). A
# >= 4.4.1 chart on its own pinot image is not checked, and neither is a
# run that changes nothing for pinot (every replica of every pinot
# StatefulSet has its pod and every pod already runs the target's image)
# to a >= 4.4.1 target. To a lower or unknown target in that state (the way
# back from an upgrade stopped after setup-pinot set mode chunked, before
# any pinot restart; or pods recreated on the old image after a stopped
# rollback), it still scans but ignores mode chunked, and a refusal points
# forward (to a version with chunks), not back. It stops while an
# IdealState, ExternalView, participant CurrentState or pending message
# names a chunk, a SEGMENTS_BUCKETED record is 'mixed', 'bucketed', or has a
# missing or unknown state ('flat' and 'deleted' pass), or a table config
# says segmentLayout.mode chunked (a commit could start a chunk before the
# old controllers are up). It fails closed: a read that still fails after
# retrying (a minute; five before the pinot restarts) or does not return
# the JSON expected stops it too; a finding is never retried. When this
# script restarts the pods itself (not a rollback to a revision that
# predates it), it checks again just before the first pinot pod is deleted,
# unless a pinot pod still runs a < 4.4.1 chart's pinot (pinot creates no
# chunk while one does); if that finds the layout, it stops with helm
# already done and the pinot pods on their images, says what they run and,
# only when one helm revision has exactly those images, which revision to
# roll back to. 'restart' of pinot pods runs the same check while the pods
# do not run their StatefulSets' image, and 'status' warns of that state.
# A refusal prints the steps that move the tables back to the legacy layout
# (online: mode legacy in the values, an upgrade, the migrate API per
# table, then a rollback to an explicit revision; offline:
# CollapseSegmentChunks with pinot down, then 'zk-check', which makes the
# same reads with zkCli in the ZooKeeper pod, before the rollback).
# --skip-segment-layout-check skips it. A fresh install is not checked.
#
# Pack check: pinot from the pack release (PACK_VERSION in this script; not
# fixed yet) can write segments as packs (segment format v4), which an older
# pinot cannot load. A 'rollback', 'upgrade' or 'restart' that may leave
# pinot below it (decided as for the segment layout check, against that
# version) first reads each pinot controller's segment format census, and
# refuses while any table has pack segments or pack writes are enabled; the
# way back is a reverse repack (RepackTask, direction=tar) on the current
# release, whose steps a refusal prints. A controller that predates the
# census (HTTP 404) cannot count packs: it passes unless the cluster config
# says packs were written (pinot.segmentFormat.v4.used; the refusal's steps
# clear it on the current release once no pack is left). It checks again
# just before the first pinot pod is deleted, and fails closed like the
# layout check. --skip-pack-census-check skips it. An upgrade to the pack
# release or later, on its own pinot image, is not checked: no pack exists
# before it.
#
# 4.4.1 licensing: the customer's secret kfuse-image-pull-credentials is checked
# (and, for a 4.4.1+ target, its image pull secret must download the chart) before
# anything changes; --license <license.json> first backs it up and replaces it.
# Safe to re-run; helm users do the replace by hand (README.adoc).
#
# Options:
#   -n <namespace>        Kubernetes namespace (default: kfuse)
#   -r <release>          Helm release name (default: kfuse)
#   -f <values.yaml>      Additional values file (repeatable)
#   --set k=v             Extra helm --set (repeatable)
#   Restart modes ('upgrade' / 'rollback'):
#     zookeeper, kafka-controller        always rolling (one pod at a time)
#     kafka-broker, pinot-server-offline,
#     pinot-server-realtime, pinot-minion recreate by default: all stale pods
#                                         deleted at once (or --batch-size at
#                                         a time), then awaited
#     pinot-broker, pinot-controller     rolling by default
#   kafka-broker is recreated because kfuse topics are not replicated and the
#   ingester writes to every partition: any broker down already stalls
#   ingestion, so rolling one broker at a time only stretches the outage
#   over N restarts instead of one. Kafka itself is fine with mixed broker
#   versions -- use --rolling kafka-broker for a replicated deployment.
#   Pinot servers recreated without --batch-size go down a whole tier at a
#   time: queries on that tier are unavailable until its segments load, and
#   realtime ingestion pauses for the realtime phase. The restart plan says
#   "all N at once" for those.
#   'restart' rolls everything by default.
#   --rolling <glob>      Restart matching STS (name or class) one pod at a
#                         time instead of recreating them (repeatable); wins
#                         over --recreate. e.g. --rolling kafka-broker
#   --recreate <glob>     Restart matching STS (name or class) by deleting all
#                         pods at once instead of one-by-one (repeatable).
#                         Needed only for classes that roll by default, or
#                         with 'restart'. e.g. --recreate pinot-broker
#   --recreate-together <glob,glob,...>
#                         Recreate ALL matching STS (names or classes) as one
#                         group: every stale pod across the group is deleted
#                         in a single pass, then all are awaited (repeatable;
#                         each flag is its own group). Grouping applies within
#                         a restart phase: pinot-broker/controller restart
#                         before setup-pinot, servers/minion after it.
#                         e.g. --recreate-together 'pinot-server-*,pinot-minion'
#   --force-restart <glob> Restart matching STS even if its revision is
#                         unchanged (repeatable)
#   --chart-dir <path>    Local chart dir for 'local' (default: <repo>/kfuse)
#   --license <license.json>
#                         The license.json Kloudfuse sent (the Secret
#                         kfuse-image-pull-credentials as JSON): replaces the
#                         secret's contents before the upgrade, and its image
#                         pull secret logs in to the registry.
#                         Without --license, gcloud is used if available;
#                         otherwise an existing 'helm registry login' session
#                         is assumed.
#   --skip-login          Skip helm registry login entirely
#   --skip-deps           Skip 'helm dep update' for local installs
#   --job-timeout <sec>   Timeout waiting for each job (default: 1800)
#   --pod-timeout <sec>   Timeout waiting for each pod (default: 900)
#   --server-health-timeout <sec>
#                         Timeout for each pinot server's readiness check
#                         after its restart; segment loading can take tens of
#                         minutes (default: 2700)
#   --batch-size <N>      For every recreated STS: delete at most N pods at a
#                         time, waiting for each batch to be Ready and
#                         healthy before the next (default: all at once).
#                         No availability guarantee: pods are taken highest
#                         ordinal first, not by replica group, so with N >= 2
#                         a batch can hold every replica of some segments
#                         (or every replica of an unreplicated tier, N >= 1).
#                         A --recreate-together batch takes pods round-robin
#                         across its StatefulSets.
#   --error-segment-timeout <sec>
#                         After the server restarts, ERROR segments are reset
#                         once and awaited this long; any left only warn
#                         (default: 900)
#   --leader-timeout <sec>
#                         Before the server restarts, wait this long for every
#                         lead-controller partition to have a MASTER; on
#                         timeout it warns and continues (default: 900)
#   --yes                 Don't prompt before the restart phase
#   --skip-rollup-flush   Skip the pre-upgrade metrics-transformer scale-down
#                         and kf_metrics_rollup flush
#   --kafka-command-config <client.properties>
#                         (rollback) Kafka client config for resetting
#                         kf_metrics_rollup_topic, e.g. for a TLS listener;
#                         copied into the broker pod for the call
#   --skip-rollup-topic-reset
#                         (rollback) Don't delete the drain overrides on
#                         kf_metrics_rollup_topic when rolling back below 4.4.0
#   --skip-segment-layout-check
#                         (rollback, upgrade, restart) Don't check ZooKeeper for pinot
#                         chunk resources, mixed/bucketed segment metadata
#                         records and tables in segmentLayout.mode chunked
#                         when the target may run a pinot below 4.4.1 (a
#                         < 4.4.1 or unknown chart version, or another pinot
#                         image), before helm or before the pinot restarts.
#                         Unsafe: a < 4.4.1 pinot cannot see the segments
#                         they hold. For the offline way back (pinot scaled
#                         down, so the check cannot run), or a target whose
#                         pinot image you know reads the 4.4.1 layout
#   --skip-pack-census-check
#                         (rollback, upgrade, restart) Don't read the pinot
#                         controllers' segment format census for pack
#                         segments (segment format v4) and enabled pack
#                         writes when the target may run a pinot below
#                         the pack release (PACK_VERSION in this script; a
#                         lower or unknown chart version, or another pinot
#                         image), before helm or before the pinot restarts.
#                         Unsafe: an older pinot cannot load a pack. Only
#                         for a target whose pinot image you know reads
#                         packs; after a reverse repack, clear the packs
#                         record instead (the steps a refusal prints)
#   --dry-run             (upgrade) check the secret, print the secret step, and
#                         diff against the live release; no changes made.
#                         The diff renders with global.disableLookupValidations=true,
#                         which also skips the chart's other lookup checks.
#
# Resuming: if an upgrade stops partway through the restarts (a timeout, a
# failed health check, Ctrl-C), re-run the same 'upgrade' command. helm is a
# no-op for an unchanged release; the restart phases pick up only the pods
# still pending -- those not on the new revision, plus, when the schemas
# changed, server pods not yet cycled since (kept in the StatefulSet
# annotation kfuse-upgrade/force-restart-before) -- and the update
# strategies are restored at the end. 'status' lists what is pending.
# 'restart <glob>' instead cycles every pod of the matching StatefulSets and
# does not restore update strategies.
#
# Classes (for --recreate / --rolling / --force-restart / restart):
#   zookeeper kafka-controller kafka-broker pinot-broker pinot-controller
#   pinot-server-offline pinot-server-realtime pinot-minion
#   (zookeeper and kafka-controller are always rolled one pod at a time,
#   never recreated)

set -euo pipefail
# Disable pathname expansion: user-supplied globs (--recreate '*') and the
# stored glob lists are matched via 'case' and must never expand against
# the caller's working directory. Nothing in this script globs files.
set -f

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Charts from 4.4.1 on are in the release registry; older ones only in the
# internal one.
RELEASE_CHART="oci://us-docker.pkg.dev/kloudfuse-releases/charts/kfuse"
INTERNAL_CHART="oci://us-east1-docker.pkg.dev/mvp-demo-301906/kfuse-helm/kfuse"
OCI_CHART=""              # by target version (helm_chart_args)
REGISTRY_HOST="us-east1-docker.pkg.dev"  # OCI_CHART's registry; for 'local', the chart dependencies'

# Restart order. Classes are derived from STS labels in discover_sts, so all
# pinot aliases (pinot-logs, pinot-metrics, ...) fall into the same classes.
# The pinot controller restarts BEFORE we wait on setup-pinot: new table
# configs can reference features only the new controller validates (e.g. new
# minion task types), and the job retries (backoffLimit 100) until it's up.
# The pinot broker restarts before the pinot controller.
PRE_SETUP_CLASSES="zookeeper kafka-controller kafka-broker pinot-broker pinot-controller"
# Offline servers restart before realtime ones: completed realtime segments
# are relocated onto the offline servers, and once realtime servers run the
# new version they write segments (and the new table config, e.g. new
# forward-index codecs) that an offline server still on the old version
# cannot load -- they go to ERROR (bugzilla#1862 items 1-2). With offline
# first, relocation only ever targets upgraded offline servers.
POST_SETUP_CLASSES="pinot-server-offline pinot-server-realtime pinot-minion"
# Restart mode per class (upgrade / rollback; see restart_mode):
#   - always rolling, one pod at a time: quorum members, never mass-deleted
#   - recreate by default (delete the stale pods at once, or --batch-size at a
#     time): shortens the window where old and new versions run side by side
#     (bugzilla#1862); --rolling <glob> opts a StatefulSet back into rolling
#   - everything else rolling by default (pinot broker / controller: all at
#     once would take queries / the lead controller down); --recreate opts in
ALWAYS_ROLLING_CLASSES="zookeeper kafka-controller"
# kafka-broker: kfuse topics are not replicated and the ingester writes to
# every partition, so any broker down already stalls ingestion -- rolling one
# at a time only stretches that outage over N restarts. (Kafka itself is fine
# with mixed broker versions: use --rolling kafka-broker when replicated.)
DEFAULT_RECREATE_CLASSES="kafka-broker pinot-server-offline pinot-server-realtime pinot-minion"
# Rollback goes the other way: realtime first, so the (rolled-back) realtime
# servers stop writing new-version segments before offline ones roll back.
ROLLBACK_POST_SETUP_CLASSES="pinot-server-realtime pinot-server-offline pinot-minion"
CLASS_ORDER="$PRE_SETUP_CLASSES $POST_SETUP_CLASSES"

# Static-name jobs recreated by every upgrade (ttlSecondsAfterFinished: 60).
# Leftovers must be deleted pre-upgrade or helm hits immutable-spec errors.
INFRA_JOB_GLOBS="kfuse-create-pgdb-databases kfuse-kafka-topic-creation kfuse-kafka-kraft-topic-creation kfuse-kafka-external-topic-creation"
SETUP_JOB_GLOBS="kfuse-setup-pinot*"
JOB_GLOBS="$SETUP_JOB_GLOBS $INFRA_JOB_GLOBS"

NAMESPACE="kfuse"
RELEASE="kfuse"
CHART_DIR="$REPO_ROOT/kfuse"
VALUES_ARGS=""            # accumulated "-f <file>" args (paths must not contain spaces)
SET_ARGS=""
RECREATE_GLOBS=""
ROLLING_GLOBS=""          # --rolling: restart one pod at a time instead of recreating
RECREATE_GROUPS=""        # space-separated groups, each a comma-separated glob list
FORCE_GLOBS=""
JOB_TIMEOUT=1800
POD_TIMEOUT=900
SERVER_HEALTH_TIMEOUT=2700  # pinot server readiness (segment load) per pod
BATCH_SIZE=0              # recreate: max pods deleted at once (0 = all)
ERROR_SEGMENT_TIMEOUT=900 # wait for ERROR segments to clear after the server phase
LEADER_TIMEOUT=900        # wait for every lead-controller partition to have a MASTER
LICENSE_FILE=""
SKIP_LOGIN=false
SKIP_DEPS=false
ASSUME_YES=false
DRY_RUN=false
SKIP_ROLLUP_FLUSH=false
SKIP_ROLLUP_TOPIC_RESET=false
SKIP_SEGMENT_LAYOUT_CHECK=false
SKIP_PACK_CENSUS_CHECK=false
KAFKA_COMMAND_CONFIG=""

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/kfuse-upgrade.XXXXXX")"
LOCK_HELD=false
ROLLUP_RESUME_POD=""      # controller pod, set while this run has the rollup table paused
TRANSFORMER_RESTORE_REPLICAS=""  # set while this run has metrics-transformer scaled down
AW_WATCH_PID=""           # background archive-writer rollout watcher, while running
RESTART_PHASE=false       # set while cmd_upgrade is restarting pods
cleanup() {
  local rc=$?
  # Finish the resume even if the operator hits Ctrl-C again.
  trap '' INT TERM
  if [ "$rc" -ne 0 ] && [ "$RESTART_PHASE" = true ]; then
    warn "the upgrade stopped after pods started restarting (exit $rc). Pods not restarted yet stay on their old revision, and the managed StatefulSets stay on OnDelete (kubectl rollout restart does nothing on them)."
    # The original arguments are not echoed: they can carry secrets (--set).
    warn "To continue, re-run the same command: $0 upgrade with the same values file, version and options as this run"
    warn "It restarts only the pods still pending (old revision, or not yet cycled by a forced restart) and then restores the update strategies. '$0 status -n $NAMESPACE' lists them."
  fi
  if [ -n "$AW_WATCH_PID" ]; then kill "$AW_WATCH_PID" 2>/dev/null || true; fi
  rollup_resume || true
  transformer_restore || true
  if [ "$LOCK_HELD" = true ]; then
    kubectl -n "$NAMESPACE" delete configmap "kfuse-upgrade-lock-$RELEASE" --ignore-not-found >/dev/null 2>&1 || true
  fi
  rm -rf "$WORKDIR"
}
trap cleanup EXIT
# bash skips the EXIT trap when killed by an untrapped signal.
trap 'exit 130' INT
trap 'exit 143' TERM

# Per-release mutation lock: two concurrent upgrade/rollback/restart runs
# would interleave job deletion, pod deletion, and the RollingUpdate revert,
# reintroducing the concurrent rollout this orchestrator exists to prevent.
# ConfigMap creation is atomic (AlreadyExists on contention); released on
# exit via the trap. helm's own pending-operation lock only covers the helm
# step, not the surrounding phases.
acquire_lock() {
  local lock="kfuse-upgrade-lock-$RELEASE"
  if kubectl -n "$NAMESPACE" create configmap "$lock" \
       --from-literal=holder="$(whoami)@$(hostname) pid=$$" \
       --from-literal=started="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
       --from-literal=command="$COMMAND" >/dev/null 2>"$WORKDIR/lock.err"; then
    LOCK_HELD=true
    info "acquired orchestrator lock ($lock)"
  elif grep -qi 'already exists' "$WORKDIR/lock.err"; then
    die "another orchestrator run holds the lock: $(kubectl -n "$NAMESPACE" get configmap "$lock" -o jsonpath='{.data.holder} since {.data.started} ({.data.command})' 2>/dev/null). If that run crashed, remove the stale lock: kubectl -n $NAMESPACE delete configmap $lock"
  elif grep -qi 'not found' "$WORKDIR/lock.err"; then
    # Fresh install: create the namespace now (helm --create-namespace
    # would anyway) so the lock is real mutual exclusion from the start,
    # instead of two first-installs both proceeding unlocked.
    kubectl create ns "$NAMESPACE" >/dev/null 2>&1 || true
    if kubectl -n "$NAMESPACE" create configmap "$lock" \
         --from-literal=holder="$(whoami)@$(hostname) pid=$$" \
         --from-literal=started="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
         --from-literal=command="$COMMAND" >/dev/null 2>&1; then
      LOCK_HELD=true
      info "acquired orchestrator lock ($lock) after creating namespace"
    else
      warn "could not create namespace/lock up front -- proceeding unlocked (fresh install)"
    fi
  else
    die "cannot acquire orchestrator lock: $(tail -1 "$WORKDIR/lock.err" 2>/dev/null)"
  fi
}

# Every line carries a timestamp, so a long run can be followed (and a
# failure placed) from the log alone.
log()  { printf '\n\033[1m==> [%s] %s\033[0m\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*"; }
info() { printf '    [%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
warn() { printf '    [%s] \033[33mWARNING: %s\033[0m\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()  { printf '[%s] \033[31mERROR: %s\033[0m\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "required tool not found: $1"; }

usage() { awk 'NR > 1 && !/^#/ { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

[ $# -ge 1 ] || usage 1
COMMAND="$1"; shift
POSITIONAL=""

while [ $# -gt 0 ]; do
  case "$1" in
    -n) NAMESPACE="$2"; shift 2 ;;
    -r) RELEASE="$2"; shift 2 ;;
    -f) VALUES_ARGS="$VALUES_ARGS -f $2"; shift 2 ;;
    --set) SET_ARGS="$SET_ARGS --set $2"; shift 2 ;;
    --recreate) RECREATE_GLOBS="$RECREATE_GLOBS $2"; shift 2 ;;
    --rolling) ROLLING_GLOBS="$ROLLING_GLOBS $2"; shift 2 ;;
    --recreate-together) RECREATE_GROUPS="$RECREATE_GROUPS $2"; shift 2 ;;
    --force-restart) FORCE_GLOBS="$FORCE_GLOBS $2"; shift 2 ;;
    --chart-dir) CHART_DIR="$2"; shift 2 ;;
    --license) LICENSE_FILE="$2"; shift 2 ;;
    --skip-login) SKIP_LOGIN=true; shift ;;
    --skip-deps) SKIP_DEPS=true; shift ;;
    --job-timeout) JOB_TIMEOUT="$2"; shift 2 ;;
    --pod-timeout) POD_TIMEOUT="$2"; shift 2 ;;
    --server-health-timeout) SERVER_HEALTH_TIMEOUT="$2"; shift 2 ;;
    --batch-size) BATCH_SIZE="$2"; shift 2 ;;
    --error-segment-timeout) ERROR_SEGMENT_TIMEOUT="$2"; shift 2 ;;
    --leader-timeout) LEADER_TIMEOUT="$2"; shift 2 ;;
    --yes|-y) ASSUME_YES=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    --skip-rollup-flush) SKIP_ROLLUP_FLUSH=true; shift ;;
    --skip-rollup-topic-reset) SKIP_ROLLUP_TOPIC_RESET=true; shift ;;
    --skip-segment-layout-check) SKIP_SEGMENT_LAYOUT_CHECK=true; shift ;;
    --skip-pack-census-check) SKIP_PACK_CENSUS_CHECK=true; shift ;;
    --kafka-command-config) KAFKA_COMMAND_CONFIG="$2"; shift 2 ;;
    -h|--help) usage 0 ;;
    -*) die "unknown option: $1" ;;
    *) POSITIONAL="$POSITIONAL $1"; shift ;;
  esac
done
# shellcheck disable=SC2086
set -- $POSITIONAL

for _v in POD_TIMEOUT JOB_TIMEOUT SERVER_HEALTH_TIMEOUT BATCH_SIZE ERROR_SEGMENT_TIMEOUT LEADER_TIMEOUT; do
  case "${!_v}" in ''|*[!0-9]*) die "$_v must be a non-negative integer (got '${!_v}')" ;; esac
  # Normalize to base 10: $(( )) reads a leading 0 as octal ("08" fails).
  printf -v "$_v" '%d' "$((10#${!_v}))"
done

# ---------------------------------------------------------------------------
# OnDelete values injection (script-owned; see design doc section 5.1)
# ---------------------------------------------------------------------------

write_ondelete_values() {
  ONDELETE_FILE="$WORKDIR/ondelete-values.yaml"
  cat > "$ONDELETE_FILE" <<'EOF'
# Generated by kfuse-upgrade.sh. Sets updateStrategy: OnDelete on all
# stateful tiers so the orchestrator controls restart order. Values for
# disabled aliases/subcharts are ignored by helm.
pinot: &pinotOnDelete
  controller:
    updateStrategy:
      type: OnDelete
  broker:
    updateStrategy:
      type: OnDelete
  server:                    # one key covers realtime AND offline
    updateStrategy:
      type: OnDelete
  minion:
    updateStrategy:
      type: OnDelete
  zookeeper:
    updateStrategy: OnDelete # bitnami zookeeper: bare string, not .type
pinot-logs: *pinotOnDelete
pinot-metrics: *pinotOnDelete
pinot-traces: *pinotOnDelete
pinot-llm: *pinotOnDelete
pinot-events: *pinotOnDelete
pinot-rum: *pinotOnDelete
kafka-kraft:                 # no zookeeper subchart in kraft mode
  controller:
    updateStrategy:
      type: OnDelete
  broker:
    updateStrategy:
      type: OnDelete
# Legacy mode (global.kafka.deployLegacy). NOTE: kafka's vendored zookeeper
# is bitnami 13.x, which takes the OBJECT form (updateStrategy.type) --
# unlike pinot's vendored zookeeper 7.6.2 above, which takes a bare string.
kafka:
  controller:
    updateStrategy:
      type: OnDelete
  broker:
    updateStrategy:
      type: OnDelete
  zookeeper:
    updateStrategy:
      type: OnDelete
      # The chart default includes rollingUpdate: {}, which helm would
      # recursively merge alongside type: OnDelete -- an invalid combination
      # the API rejects. null deletes the inherited key.
      rollingUpdate: null
EOF
}

# ---------------------------------------------------------------------------
# Discovery / classification
# ---------------------------------------------------------------------------

# Emits lines: "<sts-name> <class> <replicas>" for every managed StatefulSet.
# Classification (verified against pisco):
#   - zookeeper: metadata.labels.role == zookeeper, or name ends -zookeeper
#     (covers pinot-zookeeper, per-alias zookeepers, legacy kafka-zookeeper)
#   - kafka: metadata.labels "app.kubernetes.io/part-of: kafka", split on
#     app.kubernetes.io/component (controller-eligible vs broker)
#   - pinot: spec.selector.matchLabels.app == pinot (identical across all
#     aliases -- this is why we never target pods by label), class from
#     selector "component" (controller|broker|server-realtime|server-offline|minion)
discover_sts() {
  kubectl -n "$NAMESPACE" get sts -o json | jq -r --arg rel "$RELEASE" '
    .items[]
    | .metadata.name as $n
    | (.metadata.labels // {}) as $ml
    | (.spec.selector.matchLabels // {}) as $sel
    # Scope to this helm release: never touch another release'"'"'s pods in a
    # shared namespace (pinot uses selector "release", bitnami charts use
    # the app.kubernetes.io/instance label).
    | select(($ml["app.kubernetes.io/instance"] == $rel) or ($sel["release"] == $rel) or ($ml["release"] == $rel))
    | ( if ($ml["role"] == "zookeeper") or ($n | endswith("-zookeeper")) then "zookeeper"
        elif $ml["app.kubernetes.io/part-of"] == "kafka" then
          ( if $ml["app.kubernetes.io/component"] == "controller-eligible"
            then "kafka-controller" else "kafka-broker" end )
        elif $sel["app"] == "pinot" then ("pinot-" + ($sel["component"] // "unknown"))
        else empty end ) as $class
    | "\($n) \($class) \(.spec.replicas // 0)"'
}

matches_any() { # <name> <class> <glob list...>
  local name="$1" class="$2" g; shift 2
  for g in "$@"; do
    # shellcheck disable=SC2254
    case "$name" in $g) return 0 ;; esac
    # shellcheck disable=SC2254
    case "$class" in $g) return 0 ;; esac
  done
  return 1
}

# Prints the restart mode of <sts>/<class>: "rolling" or "recreate".
# Precedence: always-rolling class (quorum) > --rolling > --recreate >
# the class default (DEFAULT_RECREATE_CLASSES).
restart_mode() { # <sts> <class>
  local sts="$1" class="$2"
  # shellcheck disable=SC2086
  if matches_any "$class" "$class" $ALWAYS_ROLLING_CLASSES; then echo rolling
  elif matches_any "$sts" "$class" $ROLLING_GLOBS; then echo rolling
  elif matches_any "$sts" "$class" $RECREATE_GLOBS; then echo recreate
  elif matches_any "$class" "$class" $DEFAULT_RECREATE_CLASSES; then echo recreate
  else echo rolling
  fi
}

# 1-based index of the first --recreate-together group matching <sts>/<class>,
# or nothing. A StatefulSet that restart_mode keeps rolling (quorum members,
# --rolling) is never grouped.
recreate_group_of() { # <sts> <class>
  local sts="$1" class="$2" grp i=0
  # shellcheck disable=SC2086
  matches_any "$class" "$class" $ALWAYS_ROLLING_CLASSES && return 0
  # shellcheck disable=SC2086
  matches_any "$sts" "$class" $ROLLING_GLOBS && return 0
  for grp in $RECREATE_GROUPS; do
    i=$((i + 1))
    # shellcheck disable=SC2046
    if matches_any "$sts" "$class" $(printf '%s' "$grp" | tr ',' ' '); then
      echo "$i"; return 0
    fi
  done
}

# helm upgrade returns when the API server accepts the spec; the StatefulSet
# controller populates status.updateRevision asynchronously. Reading status
# before it reconciles would make every pod look current and silently skip a
# needed restart (OnDelete never converges on its own), so gate staleness
# decisions on the controller having observed the latest generation.
wait_sts_observed() { # <sts>
  local sts="$1" gen obs deadline
  deadline=$(( $(date +%s) + 120 ))
  while :; do
    read -r gen obs <<EOF
$(kubectl -n "$NAMESPACE" get sts "$sts" -o jsonpath='{.metadata.generation} {.status.observedGeneration}')
EOF
    [ -n "${obs:-}" ] && [ "$obs" -ge "$gen" ] 2>/dev/null && return 0
    # Fail closed: judging staleness from a pre-reconcile status could
    # silently skip a required restart.
    [ "$(date +%s)" -ge "$deadline" ] && die "$sts: controller has not observed generation $gen after 2m -- cannot safely judge staleness"
    sleep 2
  done
}

sts_update_revision() { kubectl -n "$NAMESPACE" get sts "$1" -o jsonpath='{.status.updateRevision}'; }

pod_revision() { kubectl -n "$NAMESPACE" get pod "$1" -o jsonpath='{.metadata.labels.controller-revision-hash}' 2>/dev/null || true; }

pod_uid() { kubectl -n "$NAMESPACE" get pod "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null || true; }

pod_ready() {
  [ "$(kubectl -n "$NAMESPACE" get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = "True" ]
}

# A forced server restart (schema change) is recorded on each server
# StatefulSet as this annotation, holding the UTC time it was decided, and
# removed once that StatefulSet has fully restarted. A pod created before
# that time has not been cycled yet, so a re-run after an interrupted run
# still restarts it, even though its revision is current (the schema diff
# that triggered the force is gone by then: helm already applied it).
# The time comes from this machine's clock and is compared with pod
# creationTimestamps from the API server. Skew only matters for pods created
# within the skew of the decision, and the decision is made minutes after
# helm applied (so after any scale-up pods were created).
FORCE_ANNOTATION="kfuse-upgrade/force-restart-before"

sts_force_before() { # <sts>
  kubectl -n "$NAMESPACE" get sts "$1" -o "jsonpath={.metadata.annotations.kfuse-upgrade/force-restart-before}" 2>/dev/null || true
}

sts_mark_force() { # <sts> <utc-timestamp>
  kubectl -n "$NAMESPACE" annotate sts "$1" --overwrite "$FORCE_ANNOTATION=$2" >/dev/null 2>&1 \
    || warn "$1: cannot record the forced restart ($FORCE_ANNOTATION) -- if this run is interrupted, finish it with: $0 restart $1 -n $NAMESPACE"
}

# Marks every pinot server StatefulSet in <list-file> ("sts class replicas")
# with the current time (see FORCE_ANNOTATION).
mark_force_servers() { # <list-file>
  local now s c r
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  while read -r s c r; do
    case "$c" in pinot-server-realtime|pinot-server-offline) sts_mark_force "$s" "$now" ;; esac
  done < "$1"
}

sts_clear_force() { # <sts>
  [ -n "$(sts_force_before "$1")" ] || return 0
  kubectl -n "$NAMESPACE" annotate sts "$1" "${FORCE_ANNOTATION}-" >/dev/null 2>&1 \
    || warn "$1: cannot remove annotation $FORCE_ANNOTATION -- remove it by hand: kubectl -n $NAMESPACE annotate sts $1 ${FORCE_ANNOTATION}-"
}

# Pods of <sts> still to restart, highest ordinal first: not on the current
# updateRevision, or created before a pending forced restart.
pending_pods() { # <sts> <replicas>
  local sts="$1" replicas="$2" rev before i pod line prev created out=""
  rev="$(sts_update_revision "$sts")"
  before="$(sts_force_before "$sts")"
  i=$((replicas - 1))
  while [ "$i" -ge 0 ]; do
    pod="${sts}-${i}"
    if line="$(kubectl -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.metadata.labels.controller-revision-hash} {.metadata.creationTimestamp}' 2>/dev/null)"; then
      prev="${line%% *}" created="${line#* }"
      if [ "$prev" != "$rev" ] || { [ -n "$before" ] && [[ "$created" < "$before" ]]; }; then
        out="$out $pod"
      fi
    fi
    i=$((i - 1))
  done
  echo "$out"
}

wait_pod_ready() { # <pod> [old-uid] -- waits for existence + Ready + current revision
  # With <old-uid>, additionally requires a NEW pod instance (uid changed):
  # a just-deleted pod can linger Terminating-but-still-Ready on the current
  # revision (force-restart case) and must not satisfy the wait.
  local pod="$1" old_uid="${2:-}" sts rev deadline
  sts="${pod%-*}"
  rev="$(sts_update_revision "$sts")"
  deadline=$(( $(date +%s) + POD_TIMEOUT ))
  until kubectl -n "$NAMESPACE" get pod "$pod" >/dev/null 2>&1 \
        && { [ -z "$old_uid" ] || [ "$(pod_uid "$pod")" != "$old_uid" ]; } \
        && [ "$(pod_revision "$pod")" = "$rev" ] \
        && pod_ready "$pod"; do
    [ "$(date +%s)" -ge "$deadline" ] && die "timed out waiting for pod $pod (Ready on revision $rev)"
    sleep 5
  done
  info "$pod is Ready on new revision"
}

# Waits (POD_TIMEOUT) for a pod to exist and be Ready, regardless of
# revision -- used for scale-up ordinals, which are created on the new
# revision but may still be scheduling/starting.
wait_pod_exists_ready() { # <pod>
  local pod="$1" deadline
  deadline=$(( $(date +%s) + POD_TIMEOUT ))
  until kubectl -n "$NAMESPACE" get pod "$pod" >/dev/null 2>&1 && pod_ready "$pod"; do
    [ "$(date +%s)" -ge "$deadline" ] && die "timed out waiting for pod $pod to be Ready"
    sleep 5
  done
}

# Converges every ordinal of a component: waits for existence + Ready +
# current revision (covers missing pods and scale-up ordinals, which the
# stale-pod diff alone would skip) and applies the class health gate to
# each pod (covers replica-only scale-ups that were never restarted).
# Pods in [skip-list] were already verified by the caller this run and
# are not re-checked (a full restart would otherwise double every
# readiness wait and in-pod health probe).
verify_component() { # <sts> <class> <replicas> [skip-list]
  local sts="$1" class="$2" replicas="$3" skip=" ${4:-} " i=0 pod
  while [ "$i" -lt "$replicas" ]; do
    pod="${sts}-${i}"
    case "$skip" in
      *" $pod "*) ;;
      *)
        wait_pod_ready "$pod"
        health_gate "$class" "$pod" "$replicas"
        ;;
    esac
    i=$((i + 1))
  done
}

# Live-pin OnDelete on existing managed StatefulSets BEFORE any helm apply.
# Helm's three-way merge only patches fields whose value changed between
# release manifests; after a previous run's RollingUpdate revert, both old
# and new manifests say OnDelete, so helm would NOT reassert it and the
# live RollingUpdate would roll pods concurrently the moment the template
# changes. The pre-patch closes that hole; assert_strategies then verifies
# nothing (e.g. a user --set, which outranks the generated -f) undid it.
pin_strategies() { # <sts-list-file>
  local sts class replicas orig
  [ -s "$1" ] || return 0
  log "Pinning updateStrategy: OnDelete on managed StatefulSets (pre-apply)"
  : > "$WORKDIR/orig-strategies.tsv"
  while read -r sts class replicas; do
    # Snapshot the original strategy so revert_strategies can restore it
    # exactly (e.g. a user-configured rollingUpdate.partition) instead of
    # resetting everything to a bare RollingUpdate.
    orig="$(kubectl -n "$NAMESPACE" get sts "$sts" -o json | jq -c '.spec.updateStrategy // {"type":"RollingUpdate"}')"
    printf '%s\t%s\n' "$sts" "$orig" >> "$WORKDIR/orig-strategies.tsv"
    # rollingUpdate:null is required: the API server defaults
    # rollingUpdate:{partition:0} onto live RollingUpdate StatefulSets, and
    # a merge patch of type alone would leave it behind -- an OnDelete +
    # rollingUpdate combination the API rejects.
    kubectl -n "$NAMESPACE" patch sts "$sts" --type merge \
      -p '{"spec":{"updateStrategy":{"type":"OnDelete","rollingUpdate":null}}}' >/dev/null \
      || die "$sts: failed to pin OnDelete -- aborting before helm can roll it concurrently"
  done < "$1"
}

assert_strategies() { # <sts-list-file>
  local sts class replicas t
  [ -s "$1" ] || return 0
  while read -r sts class replicas; do
    t="$(kubectl -n "$NAMESPACE" get sts "$sts" -o jsonpath='{.spec.updateStrategy.type}')"
    [ "$t" = "OnDelete" ] \
      || die "$sts is on '$t', not OnDelete, after the helm apply -- a values/--set override is defeating orchestration; remove it and re-run"
  done < "$1"
}

# Scale-up ordinals are created by the StatefulSet controller as soon as
# helm bumps spec.replicas (updateStrategy does not gate scaling) and come
# up on the NEW revision. setup-pinot's set-tag initContainer tags the full
# target replica count via the controller API and fails until every
# instance has registered, so wait for scale-up pods to be Ready before
# waiting on the job -- otherwise it just burns retries.
wait_for_scale_up() {
  local sts class replicas i pod any=false
  [ -s "${DISCOVERED:-/dev/null}" ] || return 0
  while read -r sts class replicas; do
    i=0
    while [ "$i" -lt "$replicas" ]; do
      pod="${sts}-${i}"
      if ! kubectl -n "$NAMESPACE" get pod "$pod" >/dev/null 2>&1 || ! pod_ready "$pod"; then
        [ "$any" = false ] && { log "Waiting for scaled-up / not-yet-ready pods"; any=true; }
        info "waiting for $pod"
        wait_pod_exists_ready "$pod"
      fi
      i=$((i + 1))
    done
  done < "$DISCOVERED"
}

# ---------------------------------------------------------------------------
# Health gates
# ---------------------------------------------------------------------------

# Confirm the restarted pod rejoined the ensemble: the "srvr" 4lw command
# (whitelisted by default; same transport as the chart's own probes) reports
# "Mode: leader|follower" only once the node is participating in quorum.
# zkServer.sh is deliberately avoided -- it spawns a second JVM with the
# server's heap flags, which can fail inside the pod's memory limit.
zk_quorum_check() { # <pod> <replicas>
  local pod="$1" replicas="$2" want mode tries=0 max=$(( POD_TIMEOUT / 5 ))
  # standalone is only a healthy state for a single-node "ensemble";
  # on a real ensemble it means the node is serving WITHOUT quorum.
  if [ "$replicas" -le 1 ]; then want='Mode: (leader|follower|standalone)'
  else want='Mode: (leader|follower)'; fi
  while :; do
    mode="$(kubectl -n "$NAMESPACE" exec --request-timeout=60s "$pod" -- bash -c 'echo srvr | timeout 3 nc -w 2 localhost 2181' 2>/dev/null \
              | grep -Eo "$want" || true)"
    [ -n "$mode" ] && { info "$pod: $mode (in quorum)"; return 0; }
    tries=$((tries + 1))
    [ "$tries" -eq 1 ] && info "waiting for $pod to rejoin the ZK ensemble..."
    # Fail closed: deleting the next ordinal without evidence this one
    # rejoined can turn a rolling restart into quorum loss.
    [ "$tries" -ge "$max" ] && die "$pod did not rejoin the ZK ensemble within ${POD_TIMEOUT}s -- investigate before continuing (re-run resumes here)"
    sleep 5
  done
}

# KRaft controller quorum: the chart's controller readiness probe is only a
# TCP check, so Ready does not prove the node rejoined the metadata quorum.
# kafka-metadata-quorum.sh runs in-pod; the controller listener is
# SASL_PLAINTEXT (PLAIN) with credentials in the pod env, with a PLAINTEXT
# fallback attempt for environments that disable SASL.
# In-pod shell snippet (single-quoted bash -c scripts splice it in): sets
# $args to the kafka CLI client options for the broker's CLIENT listener --
# --command-config $cfg from the given file (GIVEN=yes, already copied to
# $cfg), SASL_PLAINTEXT built from the bitnami env into $cfg, or none for
# PLAINTEXT. The listener map comes from the env or, failing that, from
# server.properties. Prints KFUSE_NEEDS_CONFIG and exits 0 when it can't
# (TLS, or SASL without credentials in the env). Needs $cfg set first.
KAFKA_CLIENT_ARGS_SH='
    args=""
    if [ "$GIVEN" = yes ]; then
      args="--command-config $cfg"
    else
      # Older bitnami charts pass the listener map as env; the KRaft chart
      # renders it into server.properties only.
      map="$KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP"
      [ -n "$map" ] || map="$(sed -n "s/^listener.security.protocol.map=//p" /opt/bitnami/kafka/config/server.properties 2>/dev/null | tail -1)"
      case ",$map," in
        *,CLIENT:PLAINTEXT,*) ;;
        *,CLIENT:SASL_PLAINTEXT,*)
          user="${KAFKA_CLIENT_USERS%%,*}"; pass="${KAFKA_CLIENT_PASSWORDS%%,*}"
          [ -n "$user" ] || { echo KFUSE_NEEDS_CONFIG; exit 0; }
          printf "security.protocol=SASL_PLAINTEXT\nsasl.mechanism=PLAIN\nsasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username=\"%s\" password=\"%s\";\n" "$user" "$pass" > "$cfg"
          args="--command-config $cfg" ;;
        *) echo KFUSE_NEEDS_CONFIG; exit 0 ;;
      esac
    fi
'

# After a broker restart (rolling pod, recreate batch): wait until the broker
# answers on its client listener and no partition is without a leader.
# Topics are unreplicated, so a partition has no leader exactly while its
# broker is down; by the time health_gate runs, every broker outside the
# current batch was already up, so "no unavailable partitions" means Kafka is
# fully back before the next batch or the pinot phase. Pod readiness alone
# (a TCP probe) does not show that. Falls back to pod readiness, with a
# warning, when the client listener can't be reached with the pod env (TLS
# without --kafka-command-config).
kafka_broker_check() { # <pod>
  local pod="$1" out n lasterr start tries=0
  start=$(date +%s)
  if [ -n "$KAFKA_COMMAND_CONFIG" ]; then
    [ -f "$KAFKA_COMMAND_CONFIG" ] || die "--kafka-command-config file not found: $KAFKA_COMMAND_CONFIG"
    kubectl -n "$NAMESPACE" exec -i -c kafka "$pod" -- bash -c 'cat > /tmp/kfuse-broker-check.properties' < "$KAFKA_COMMAND_CONFIG" >/dev/null 2>&1 \
      || warn "$pod: cannot copy --kafka-command-config into the pod yet -- retrying with the pod env"
  fi
  while :; do
    out="$(kubectl -n "$NAMESPACE" exec --request-timeout=120s -c kafka "$pod" -- \
        env GIVEN="${KAFKA_COMMAND_CONFIG:+yes}" bash -c '
      unset JMX_PORT
      cfg=/tmp/kfuse-broker-check.properties
      [ "$GIVEN" = yes ] && [ ! -f "$cfg" ] && GIVEN=""
      '"$KAFKA_CLIENT_ARGS_SH"'
      [ "$GIVEN" = yes ] || trap "rm -f $cfg" EXIT
      e=/tmp/kfuse-broker-check.err
      if ! u="$(kafka-topics.sh --bootstrap-server localhost:9092 $args --describe --unavailable-partitions 2>"$e")"; then
        # Last error line for the waiting message (Java stack traces are long).
        m="$(grep -E "Exception|ERROR|Error" "$e" | tail -1)"
        [ -n "$m" ] || m="$(grep -v "^[[:space:]]*$" "$e" | tail -1)"
        rm -f "$e"; echo "KFUSE_UNREACHABLE $m" | cut -c1-240; exit 0
      fi
      rm -f "$e"
      echo "KFUSE_UNAVAILABLE $(printf "%s\n" "$u" | grep -c "Partition:")"' 2>&1 || true)"
    if printf '%s\n' "$out" | grep -q KFUSE_NEEDS_CONFIG; then
      warn "$pod: client listener needs TLS or credentials the script can't build -- relying on pod readiness only (pass --kafka-command-config to check partitions)"
      return 0
    fi
    n="$(printf '%s\n' "$out" | sed -n 's/^KFUSE_UNAVAILABLE //p')"
    if [ "$n" = 0 ]; then
      info "$pod: broker answering, every partition has a leader ($(( $(date +%s) - start ))s)"
      return 0
    fi
    # Why it isn't answering: the tool's last error line, or kubectl's own
    # error when the exec itself failed (pod not running yet).
    lasterr=""
    if [ -z "$n" ]; then
      if printf '%s\n' "$out" | grep -q '^KFUSE_UNREACHABLE'; then
        lasterr="$(printf '%s\n' "$out" | sed -n 's/^KFUSE_UNREACHABLE *//p' | tail -1)"
      else
        lasterr="$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -1 | cut -c1-240)"
      fi
    fi
    tries=$((tries + 1))
    if [ $((tries % 12)) -eq 1 ]; then
      if [ -n "$n" ]; then info "$pod: $n partition(s) without a leader -- waiting..."
      else info "$pod: broker not answering on its client listener yet${lasterr:+ (last error: $lasterr)} -- waiting..."; fi
    fi
    [ $(( $(date +%s) - start )) -ge "$POD_TIMEOUT" ] \
      && die "$pod: Kafka not fully available after ${POD_TIMEOUT}s (${n:-broker not answering}${n:+ partition(s) without a leader}${lasterr:+; last error: $lasterr}) -- investigate before continuing (re-run resumes here)"
    sleep 5
  done
}

kafka_quorum_check() { # <pod>
  local pod="$1" out tries=0 max=$(( POD_TIMEOUT / 5 ))
  while :; do
    # The probe supports SASL_PLAINTEXT (kfuse default) and PLAINTEXT. A
    # TLS controller listener (SASL_SSL/SSL) cannot be probed without the
    # deployment's truststore material -- detect it from the pod env and
    # fall back to pod readiness with a warning instead of blocking every
    # upgrade on an unprobeable-but-healthy quorum.
    out="$(kubectl -n "$NAMESPACE" exec --request-timeout=120s "$pod" -- bash -c '
      # The pod sets JMX_PORT for the server; a CLI tool started with it
      # tries to bind the same port and exits ("Port already in use").
      unset JMX_PORT
      map="$KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP"
      [ -n "$map" ] || map="$(sed -n "s/^listener.security.protocol.map=//p" /opt/bitnami/kafka/config/server.properties 2>/dev/null | tail -1)"
      case "$map" in
        *CONTROLLER:SSL*|*CONTROLLER:SASL_SSL*) echo KFUSE_TLS_CONTROLLER_LISTENER; exit 0 ;;
      esac
      cfg=/tmp/kfuse-quorum.properties
      printf "security.protocol=SASL_PLAINTEXT\nsasl.mechanism=PLAIN\nsasl.jaas.config=org.apache.kafka.common.security.plain.PlainLoginModule required username=\"%s\" password=\"%s\";\n" "$KAFKA_CONTROLLER_USER" "$KAFKA_CONTROLLER_PASSWORD" > "$cfg"
      kafka-metadata-quorum.sh --bootstrap-controller localhost:9093 --command-config "$cfg" describe --status 2>/dev/null \
        || kafka-metadata-quorum.sh --bootstrap-controller localhost:9093 describe --status 2>/dev/null
      rm -f "$cfg"' 2>/dev/null || true)"
    if printf '%s\n' "$out" | grep -q 'KFUSE_TLS_CONTROLLER_LISTENER'; then
      warn "$pod: controller listener uses TLS -- quorum probe unsupported, relying on pod readiness only"
      return 0
    fi
    # LeaderId >= 0 means the quorum has an elected leader (-1 = none).
    if printf '%s\n' "$out" | grep -Eq 'LeaderId:[[:space:]]*[0-9]'; then
      info "$pod: KRaft quorum has a leader"
      return 0
    fi
    tries=$((tries + 1))
    [ "$tries" -eq 1 ] && info "waiting for KRaft quorum after $pod restart..."
    [ "$tries" -ge "$max" ] && die "KRaft quorum not confirmed after ${POD_TIMEOUT}s following $pod restart -- investigate before continuing (re-run resumes here)"
    sleep 5
  done
}

# Defines curl inside a pod whose image has none (the Pinot image from 4.4.1 on),
# over bash's /dev/tcp; an image that has curl keeps using it. Prefix it to the
# script of a 'kubectl exec ... -- bash -c'. It covers only what this script
# uses: -s, -f, --max-time, -X, -w and a plain http:// URL, no request body.
# Exit codes are curl's (7 connect, 18 body cut short, 22 HTTP error with -f,
# 28 timeout, 52 empty answer, 56 headers cut short or not HTTP).
# shellcheck disable=SC2016
POD_CURL_SH='
type -P curl >/dev/null || curl() {
  local m=GET t=30 f= w= u= h p raw head line code len= chunked= body out= pos=0 n rc LC_ALL=C
  local crlf=$(printf "\r\nx"); crlf="${crlf%x}"
  while [ $# -gt 0 ]; do
    case "$1" in
      -s) shift ;;
      -f|-sf) f=1; shift ;;
      --max-time) t="$2"; shift 2 ;;
      -X) m="$2"; shift 2 ;;
      -w) w="$2"; shift 2 ;;
      http://*) u="${1#http://}"; shift ;;
      *) echo "curl stand-in: unsupported option $1" >&2; return 2 ;;
    esac
  done
  h="${u%%/*}"; p="/${u#*/}"
  # One timeout covers the whole request, as --max-time does.
  raw="$(timeout "$t" bash -c "
      exec 3<>\"/dev/tcp/\$1/\$2\" || exit 7
      printf \"%s %s HTTP/1.0\\r\\nHost: %s\\r\\nContent-Length: 0\\r\\n\\r\\n\" \"\$3\" \"\$4\" \"\$1:\$2\" >&3
      cat <&3" _ "${h%:*}" "${h#*:}" "$m" "$p" 2>/dev/null </dev/null; rc=$?; printf x; exit "$rc")"; rc=$?
  case "$rc" in 0) ;; 124) return 28 ;; 7) return 7 ;; *) return 56 ;; esac
  raw="${raw%x}"
  [ -n "$raw" ] || return 52
  # The headers must be complete: a server that is going down can close early.
  head="${raw:0:65536}"
  case "$head" in *"$crlf$crlf"*) head="${head%%"$crlf$crlf"*}" ;; *) return 56 ;; esac
  [[ "$head" =~ ^HTTP/1\.[01]\ ([1-5][0-9][0-9])(\ |"${crlf%?}"|$) ]] || return 56
  code="${BASH_REMATCH[1]}"
  body="${raw:${#head}+4}"
  while IFS= read -r line; do
    case "$line" in
      [Cc]ontent-[Ll]ength:*) len="${line#*:}"; len="${len//[^0-9]/}" ;;
      [Tt]ransfer-[Ee]ncoding:*chunked*) chunked=1 ;;
    esac
  done <<< "$head"
  # Pinot chunks large answers even for HTTP/1.0: <hex size>CRLF<data>CRLF, ending with size 0.
  if [ -n "$chunked" ]; then
    while :; do
      line="${body:pos:20}"; line="${line%%[^0-9A-Fa-f]*}"
      [ -n "$line" ] || return 18
      n=$((16#$line)); [ "$n" -gt 0 ] || break
      pos=$((pos + ${#line} + 2)); [ $((pos + n)) -le "${#body}" ] || return 18
      out+="${body:pos:n}"; pos=$((pos + n + 2))
    done
    body="$out"
  elif [ -n "$len" ] && [ "${#body}" -ne "$len" ]; then
    return 18
  fi
  if [ -n "$f" ] && [ "$code" -ge 400 ]; then return 22; fi
  printf "%s" "$body"
  [ -z "$w" ] || printf "${w//"%{http_code}"/$code}"
}
'

# Pinot health endpoints, checked in-pod. Needed because the kfuse chart
# disables the pinot readiness probes by default (server/broker), so pod
# Ready only proves the container started. Ports are the pinot chart
# defaults (controller.ports.admin/broker.ports.admin/server.ports.admin).
pinot_health() { # <pod> <url-path-with-port> [timeout-sec, default POD_TIMEOUT]
  local pod="$1" url="$2" timeout="${3:-$POD_TIMEOUT}" tries=0 start flag
  start=$(date +%s)
  flag="--pod-timeout"; [ "$timeout" = "$POD_TIMEOUT" ] || flag="--server-health-timeout"
  while :; do
    kubectl -n "$NAMESPACE" exec --request-timeout=60s "$pod" -- \
        bash -c "$POD_CURL_SH"'curl "$@"' _ -sf --max-time 5 "http://localhost:$url" >/dev/null 2>&1 \
      && { info "$pod: healthy ($url) after $(( $(date +%s) - start ))s"; return 0; }
    tries=$((tries + 1))
    [ "$tries" -eq 1 ] && info "waiting for $pod health ($url, up to ${timeout}s)..."
    [ $((tries % 60)) -eq 0 ] && info "$pod still not healthy on $url after $(( $(date +%s) - start ))s..."
    [ $(( $(date +%s) - start )) -ge "$timeout" ] \
      && die "$pod not healthy on $url after ${timeout}s (segment reload can be slow -- raise $flag if legitimate)"
    sleep 5
  done
}

health_gate() { # <class> <pod> <replicas>
  case "$1" in
    zookeeper)              zk_quorum_check "$2" "$3" ;;
    kafka-controller)       kafka_quorum_check "$2" ;;
    kafka-broker)           kafka_broker_check "$2" ;;
    pinot-controller)       pinot_health "$2" "9000/health" ;;
    pinot-broker)           pinot_health "$2" "8099/health" ;;
    pinot-server-realtime|pinot-server-offline)
                            pinot_health "$2" "8097/health/readiness" "$SERVER_HEALTH_TIMEOUT" ;;
    *) : ;;  # minion relies on pod readiness
  esac
}

# ---------------------------------------------------------------------------
# Restarts
# ---------------------------------------------------------------------------

# Pods of <sts> to restart: the stale ones, or every ordinal when forced.
# Force-restart cycles ALL ordinals, not just stale ones: scale-up pods
# created in Phase 1 are already on the new revision, but may have opened
# consuming segments against the old schema before setup-pinot completed,
# so a schema change must restart them too.
restart_targets() { # <sts> <class> <replicas>
  local sts="$1" class="$2" replicas="$3" pod out=""
  # shellcheck disable=SC2086
  if matches_any "$sts" "$class" $FORCE_GLOBS; then
    pod=$((replicas - 1))
    while [ "$pod" -ge 0 ]; do out="$out ${sts}-${pod}"; pod=$((pod - 1)); done
    echo "$out"
  else
    pending_pods "$sts" "$replicas"
  fi
}

# Deletes the pods in <plan-file> ("pod class replicas" lines, in order), at
# most BATCH_SIZE at a time (all at once when 0), and waits for each batch to
# be Ready on the new revision and healthy before deleting the next.
# Pods are addressed by ordinal name, never by label (pinot aliases share
# identical labels). kubectl delete bypasses PodDisruptionBudgets by design.
# --ignore-not-found: a force-listed ordinal may be absent (or vanish between
# the scan and the delete); the readiness wait converges it. Pre-delete UIDs
# let the wait tell the replacement from the old pod still Terminating (an
# absent pod yields "", disabling the check).
recreate_pods() { # <plan-file>
  local plan="$1" total size nb b=0 bf pods uids pod class replicas spec
  total=$(wc -l < "$plan" | tr -d ' ')
  [ "$total" -gt 0 ] || return 0
  size="$BATCH_SIZE"
  { [ "$size" -gt 0 ] && [ "$size" -lt "$total" ]; } || size="$total"
  nb=$(( (total + size - 1) / size ))
  awk -v n="$size" -v d="$WORKDIR" '{ print > (d "/recreate.batch." int((NR - 1) / n)) }' "$plan"
  while [ "$b" -lt "$nb" ]; do
    bf="$WORKDIR/recreate.batch.$b"
    pods="$(awk '{ printf " %s", $1 }' "$bf")"
    [ "$nb" -gt 1 ] && info "batch $((b + 1))/$nb ($(wc -l < "$bf" | tr -d ' ') of $total pods):$pods"
    uids=""
    for pod in $pods; do uids="$uids ${pod}=$(pod_uid "$pod")"; done
    # shellcheck disable=SC2086
    kubectl -n "$NAMESPACE" delete pod $pods --wait=false --ignore-not-found
    for spec in $uids; do wait_pod_ready "${spec%%=*}" "${spec#*=}"; done
    while read -r pod class replicas <&3; do health_gate "$class" "$pod" "$replicas"; done 3< "$bf"
    b=$((b + 1))
  done
}

restart_one_sts() { # <sts> <class> <replicas>
  local sts="$1" class="$2" replicas="$3" mode stale pod old_uid uids spec
  wait_sts_observed "$sts"
  mode="$(restart_mode "$sts" "$class")"

  stale="$(restart_targets "$sts" "$class" "$replicas")"
  # shellcheck disable=SC2086
  matches_any "$sts" "$class" $FORCE_GLOBS && info "$sts: force-restart -- cycling all $replicas pods"
  if [ -z "${stale// /}" ]; then
    info "$sts: up to date -- verifying all $replicas ordinals (readiness + health)"
    verify_component "$sts" "$class" "$replicas"
    sts_clear_force "$sts"
    return 0
  fi

  # Just before the first pod deletion: the pinot re-check, if armed (an
  # up-to-date StatefulSet above leaves it armed).
  pre_pinot_restart "$class"
  log "Restarting $sts ($class, mode=$mode):$stale"
  if [ "$mode" = "recreate" ]; then
    # OnDelete + podManagementPolicy: Parallel => all replacements of a batch
    # come up at once on the new revision.
    : > "$WORKDIR/recreate.plan"
    for pod in $stale; do echo "$pod $class $replicas" >> "$WORKDIR/recreate.plan"; done
    recreate_pods "$WORKDIR/recreate.plan"
  else
    for pod in $stale; do
      old_uid="$(pod_uid "$pod")"
      # --wait=false: kubectl's foreground delete blocks until it observes
      # the pod gone, but the StatefulSet controller recreates the same-named
      # pod almost immediately -- if kubectl misses that window (or its watch
      # connection stalls) it hangs forever with no timeout, freezing the
      # rolling restart after "pod deleted" with the pod already Running.
      # Replacement is detected by the UID change in wait_pod_ready instead.
      kubectl -n "$NAMESPACE" delete pod "$pod" --wait=false --ignore-not-found
      wait_pod_ready "$pod" "$old_uid"
      health_gate "$class" "$pod" "$replicas"
    done
  fi
  # Converge only the ordinals the restart loops above did not already
  # verify (missing pods / scale-ups); on a full restart this is a no-op.
  verify_component "$sts" "$class" "$replicas" "$stale"
  sts_clear_force "$sts"
  info "$sts: all $replicas replicas Ready and healthy on new revision"
}

# Recreates every StatefulSet in <list-file> ("sts class replicas" lines)
# as one unit: the targets of all members are deleted in a single kubectl
# call, so e.g. realtime servers, offline servers and minions come back
# concurrently instead of one StatefulSet at a time. Readiness and health
# are then gated per pod, as in restart_one_sts's recreate mode.
restart_group() { # <list-file>
  local list="$1" sts class replicas stale pods="" names="" pod i
  : > "$WORKDIR/group.plan"
  while read -r sts class replicas; do
    wait_sts_observed "$sts"
    stale="$(restart_targets "$sts" "$class" "$replicas")"
    # shellcheck disable=SC2086
    matches_any "$sts" "$class" $FORCE_GLOBS && info "$sts: force-restart -- cycling all $replicas pods"
    if [ -z "${stale// /}" ]; then
      info "$sts: up to date -- verifying all $replicas ordinals (readiness + health)"
    else
      names="$names $sts"
      pods="$pods$stale"
    fi
    echo "$sts $class $replicas $stale" >> "$WORKDIR/group.plan"
  done < "$list"

  if [ -n "${pods// /}" ]; then
    # The pinot re-check, if armed, only when a pinot member has pods to
    # delete (the members with targets: more than 3 fields in the plan).
    # shellcheck disable=SC2046
    pre_pinot_restart $(awk 'NF > 3 { print $2 }' "$WORKDIR/group.plan")
    log "Recreating together:$names"
    info "pods:$pods"
    # Round-robin across the members (each member's pods stay highest
    # ordinal first), so a --batch-size batch spreads over StatefulSets
    # instead of taking several replicas of one.
    while read -r sts class replicas stale; do
      i=0
      for pod in $stale; do echo "$i $pod $class $replicas"; i=$((i + 1)); done
    done < "$WORKDIR/group.plan" | sort -s -n -k1,1 | cut -d' ' -f2- > "$WORKDIR/recreate.plan"
    recreate_pods "$WORKDIR/recreate.plan"
  fi
  # Converge the rest of each member (missing pods / scale-ups / up-to-date
  # members); recreate_pods already gated the recreated pods.
  while read -r sts class replicas stale; do
    verify_component "$sts" "$class" "$replicas" "$stale"
    sts_clear_force "$sts"
    info "$sts: all $replicas replicas Ready and healthy on new revision"
  done < "$WORKDIR/group.plan"
}

# Restarts StatefulSets from <list-file> for the given classes, in order.
# A member of a --recreate-together group triggers the whole group (its
# members among these classes) at the point the first member is reached.
restart_from_list() { # <list-file> <class...>
  local list="$1" class sts c replicas g gc s2 c2 r2 done_groups=" "
  shift
  for class in "$@"; do
    while read -r sts c replicas; do
      [ "$c" = "$class" ] || continue
      g="$(recreate_group_of "$sts" "$c")"
      if [ -z "$g" ]; then
        restart_one_sts "$sts" "$c" "$replicas"
        continue
      fi
      case "$done_groups" in *" $g "*) continue ;; esac
      done_groups="$done_groups$g "
      : > "$WORKDIR/group.list"
      for gc in "$@"; do
        while read -r s2 c2 r2; do
          [ "$c2" = "$gc" ] && [ "$(recreate_group_of "$s2" "$c2")" = "$g" ] \
            && echo "$s2 $c2 $r2" >> "$WORKDIR/group.list"
        done < "$list"
      done
      restart_group "$WORKDIR/group.list"
    done < "$list"
  done
}

# Discovers managed STS, prints the full restart plan, and prompts once.
# Sets PLAN_ANY=true when at least one component needs action.
plan_restarts() {
  local class line sts c replicas any=false
  DISCOVERED="$WORKDIR/sts.list"
  discover_sts > "$DISCOVERED"
  PLAN_ANY=false
  [ -s "$DISCOVERED" ] || { warn "no managed StatefulSets found in namespace $NAMESPACE"; return 0; }

  # Ensure the controller has observed every new spec before computing the
  # plan, so what the operator confirms matches what actually runs.
  while read -r sts c replicas; do wait_sts_observed "$sts"; done < "$DISCOVERED"

  log "Restart plan (namespace=$NAMESPACE)"
  printf '    %-28s %-22s %-9s %s\n' STATEFULSET CLASS REPLICAS ACTION
  for class in $CLASS_ORDER; do
    while read -r sts c replicas; do
      [ "$c" = "$class" ] || continue
      local stale mode action g
      mode="$(restart_mode "$sts" "$c")"
      g="$(recreate_group_of "$sts" "$c")"
      [ -n "$g" ] && mode="recreate-together #$g"
      stale="$(pending_pods "$sts" "$replicas")"
      if [ "$mode" != rolling ]; then
        if [ "$BATCH_SIZE" -gt 0 ] && [ "$BATCH_SIZE" -lt "$replicas" ]; then mode="$mode, batches of $BATCH_SIZE"
        else mode="$mode, all at once"; fi
      fi
      # shellcheck disable=SC2086
      if matches_any "$sts" "$c" $FORCE_GLOBS; then action="$mode (forced, all $replicas)"
      elif [ -n "${stale// /}" ]; then action="$mode ($(echo $stale | wc -w | tr -d ' ') pod(s))"
      else action="skip (up to date)"; fi
      printf '    %-28s %-22s %-9s %s\n' "$sts" "$c" "$replicas" "$action"
      [ "$action" != "skip (up to date)" ] && any=true
    done < "$DISCOVERED"
  done

  if [ "$any" = false ]; then log "Nothing to restart."; return 0; fi
  PLAN_ANY=true
  if [ "$ASSUME_YES" = false ] && [ -t 0 ]; then
    printf '\nProceed with restarts? [y/N] '
    read -r reply
    case "$reply" in y|Y|yes) : ;; *) die "aborted by user" ;; esac
  fi
}

# After a successful run, flip the managed StatefulSets back to
# RollingUpdate. OnDelete is only needed WHILE the orchestrator sequences
# restarts; leaving it active between upgrades makes 'kubectl rollout
# restart' a silent no-op and risks unnoticed staleness. The patch touches
# only spec.updateStrategy (not the pod template), so nothing restarts, and
# all pods are already on the latest revision. The helm release manifest
# still records OnDelete -- harmless: the next upgrade (orchestrated or
# not) overwrites the strategy either way.
revert_strategies() {
  local sts class replicas failed=0
  [ -s "${DISCOVERED:-/dev/null}" ] || return 0
  log "Restoring original updateStrategy on managed StatefulSets"
  local orig
  while read -r sts class replicas; do
    # Restore the exact pre-run strategy when we snapshotted one (preserves
    # user-configured rollingUpdate fields); StatefulSets first seen during
    # this run (new aliases) get the plain RollingUpdate default. A
    # snapshotted OnDelete (stale from an aborted earlier run) is not worth
    # preserving -- restore RollingUpdate for it too.
    orig="$(awk -F'\t' -v s="$sts" '$1==s{print $2}' "$WORKDIR/orig-strategies.tsv" 2>/dev/null | head -1)"
    case "$orig" in *'"OnDelete"'*|"") orig='{"type":"RollingUpdate"}' ;; esac
    if kubectl -n "$NAMESPACE" patch sts "$sts" --type merge \
        -p "{\"spec\":{\"updateStrategy\":$orig}}" >/dev/null; then
      info "$sts: restored $orig"
    else
      warn "$sts: failed to restore updateStrategy"
      failed=$((failed + 1))
    fi
  done < "$DISCOVERED"
  [ "$failed" -eq 0 ] || die "$failed StatefulSet(s) still on OnDelete -- kubectl rollout restart will silently no-op on them; patch manually or re-run"
}

# Executes restarts for the given classes, in the given order, using the
# discovery from plan_restarts. Staleness is recomputed per StatefulSet at
# execution time, so an already-converged component is skipped.
run_restart_classes() { # <class...>
  [ -s "${DISCOVERED:-/dev/null}" ] || return 0
  restart_from_list "$DISCOVERED" "$@"
}

# ---------------------------------------------------------------------------
# Jobs
# ---------------------------------------------------------------------------

list_managed_jobs() { # [glob list] (default: all managed job globs)
  local globs="${1:-$JOB_GLOBS}" out j g
  if ! out="$(kubectl -n "$NAMESPACE" get jobs -o name 2>"$WORKDIR/jobs.err")"; then
    # Tolerate only a confirmed-missing namespace (fresh install, pre
    # --create-namespace), classified from the original error -- probing
    # 'kubectl get ns' is not a valid discriminator (it can be Forbidden
    # for a namespaced operator while the namespace exists). Anything else
    # must not read as "no jobs to wait for".
    grep -qi 'not found' "$WORKDIR/jobs.err" && return 0
    die "cannot list jobs in $NAMESPACE: $(tail -1 "$WORKDIR/jobs.err" 2>/dev/null)"
  fi
  for j in $(printf '%s\n' "$out" | sed 's#^job.batch/##'); do
    for g in $globs; do
      # shellcheck disable=SC2254
      case "$j" in $g) echo "$j" ;; esac
    done
  done
}

delete_stale_jobs() {
  local jobs
  jobs="$(list_managed_jobs)"
  [ -z "$jobs" ] && { info "no leftover setup jobs"; return 0; }
  log "Deleting leftover setup jobs (static names + immutable spec.template)"
  # shellcheck disable=SC2086
  kubectl -n "$NAMESPACE" delete job $jobs --ignore-not-found --wait=true
}

# Extracts <job> from the live release manifest into <outfile>. Returns
# non-zero if the release does not render that job.
extract_job_manifest() { # <job> <outfile>
  local job="$1" out="$2"
  # Capture first: awk exits at the first match, and under pipefail the
  # resulting SIGPIPE to helm would abort the command spuriously.
  helm get manifest "$RELEASE" -n "$NAMESPACE" > "$WORKDIR/release-manifest.yaml"
  awk -v job="$job" '
    function flush() {
      if (doc ~ /(^|\n)kind: Job(\n|$)/ && doc ~ ("(^|\n)  name: " job "(\n|$)")) { printf "%s", doc; found = 1; exit }
      doc = ""
    }
    /^---[[:space:]]*$/ { flush(); next }
    { doc = doc $0 "\n" }
    END { if (!found) flush() }
  ' "$WORKDIR/release-manifest.yaml" > "$out"
  [ -s "$out" ]
}

# Deletes (if present) and re-creates <job> from the release manifest.
reapply_job() { # <job>
  local job="$1"
  extract_job_manifest "$job" "$WORKDIR/job.yaml" || die "job $job not found in release manifest"
  kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found --wait=true
  kubectl -n "$NAMESPACE" apply -f "$WORKDIR/job.yaml" >/dev/null
}

job_uid() { kubectl -n "$NAMESPACE" get job "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null || true; }

# Job-controller event reasons for <job> ("Completed",
# "BackoffLimitExceeded", ...). Events outlive the TTL-collected job by
# ~1h, so they can disambiguate WHY a job disappeared. Scoped to <uid>:
# a same-named job from a previous run inside that hour leaves events
# too, and its stale Completed must not vouch for this incarnation.
# Empty on expiry or an empty uid.
job_event_reasons() { # <job> <uid>
  [ -n "${2:-}" ] || return 0
  kubectl -n "$NAMESPACE" get events \
    --field-selector "involvedObject.kind=Job,involvedObject.name=$1,involvedObject.uid=$2" \
    -o jsonpath='{range .items[*]}{.reason} {end}' 2>/dev/null || true
}

# Re-applies <job> from the release manifest -- once per wait; a second
# failure dies. Mutates the caller's per-job loop state (uid, seen,
# reapplied, deadline) via bash dynamic scoping: wait_for_jobs is the
# only caller.
retry_job_once() { # <job> <why>
  [ "$reapplied" = true ] && die "job $1 failed again after re-apply -- inspect with: kubectl -n $NAMESPACE logs job/$1 --all-containers (if already TTL-collected: kubectl -n $NAMESPACE get events | grep $1)"
  warn "$1: $2 -- re-applying from the release manifest"
  reapply_job "$1"
  uid="$(job_uid "$1")"
  reapplied=true seen=false
  deadline=$(( $(date +%s) + JOB_TIMEOUT ))
}

wait_for_jobs() { # [glob list]
  local jobs j deadline jout reasons juids spec uid
  # Jobs are created by the upgrade itself; give them a moment to appear.
  sleep 10
  jobs="$(list_managed_jobs "${1:-}")"
  [ -z "$jobs" ] && { info "no setup jobs found (nothing enabled?)"; return 0; }
  # Snapshot every job's UID immediately (they exist at listing time, and
  # a job later in the list may complete and be TTL-collected while we
  # wait on an earlier one): event disambiguation below must only trust
  # events for the incarnation this run is waiting on.
  juids="$(kubectl -n "$NAMESPACE" get jobs -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid} {end}' 2>/dev/null || true)"
  log "Waiting for setup jobs:"
  for j in $jobs; do info "$j"; done
  local seen reapplied
  for j in $jobs; do
    deadline=$(( $(date +%s) + JOB_TIMEOUT ))
    seen=false reapplied=false uid=""
    for spec in $juids; do [ "${spec%%=*}" = "$j" ] && uid="${spec#*=}"; done
    while :; do
      # One API call for existence AND conditions: separate reads could
      # race the TTL controller (job completes and is collected between
      # the existence check and the condition read, misreading success
      # as an external deletion).
      if ! jout="$(kubectl -n "$NAMESPACE" get job "$j" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}' 2>"$WORKDIR/jobget.err")"; then
        if grep -qi 'notfound\|not found' "$WORKDIR/jobget.err"; then
          if [ "$seen" = true ]; then
            # We polled this job every 10s and never observed Complete;
            # TTL (60s after finish) cannot outrun that -- something
            # external deleted it, or it failed and was collected.
            [ "$reapplied" = true ] && die "job $j (already re-applied by this run) disappeared without an observed Complete condition -- externally deleted mid-run? investigate before re-running"
            die "job $j disappeared without an observed Complete condition -- externally deleted? Re-run '$0 run-job $j' to re-apply it"
          fi
          # Never seen alive: either it completed and was TTL-collected
          # before our first poll, or it exhausted backoffLimit while an
          # earlier phase was still restarting pods (large clusters: the
          # zk -> kafka -> controller phase can outlast ~100 crash-loop
          # cycles of setup-pinot waiting for the new controller) and the
          # Failed job was TTL-collected just the same. Disambiguate via
          # job-controller events; without positive evidence of success,
          # re-apply the job (they are idempotent) rather than proceed on
          # schemas/table configs that may never have been applied.
          reasons=" $(job_event_reasons "$j" "$uid") "
          case "$reasons" in
            *" Completed "*) info "$j: gone (completed + TTL-collected)"; break ;;
            *" BackoffLimitExceeded "*) retry_job_once "$j" "exhausted its backoff limit and was GC'd" ;;
            *) retry_job_once "$j" "gone without evidence of success" ;;
          esac
          sleep 10; continue
        fi
        # Transient API error: keep polling until the deadline, don't
        # mistake it for TTL completion.
        [ "$(date +%s)" -ge "$deadline" ] && die "cannot read job $j: $(tail -1 "$WORKDIR/jobget.err" 2>/dev/null)"
        sleep 10; continue
      fi
      seen=true
      case " $jout " in
        *" Failed=True "*)
          # Expected on large clusters (see above): the job exhausted its
          # retries waiting on a component this script had not restarted
          # yet. Its dependencies are up by the time we wait on it, so one
          # fresh run is the fix, not an abort.
          retry_job_once "$j" "Failed (backoff limit exhausted while earlier restart phases ran)"
          ;;
        *" Complete=True "*) info "$j: complete"; break ;;
      esac
      [ "$(date +%s)" -ge "$deadline" ] && die "timed out waiting for job $j"
      sleep 10
    done
  done
}

# ---------------------------------------------------------------------------
# Pinot schema change detection (schema-only releases don't change server
# pod specs, so revision-diffing alone would skip the needed server restart)
# ---------------------------------------------------------------------------

snapshot_schemas() { # <outfile>
  local out
  if ! out="$(kubectl -n "$NAMESPACE" get cm -o json 2>"$WORKDIR/cm.err")"; then
    # Only a confirmed-missing namespace (fresh install) yields an empty
    # snapshot; any other error must not hide a schema change.
    grep -qi 'not found' "$WORKDIR/cm.err" && { : > "$1"; return 0; }
    die "cannot snapshot schema ConfigMaps: $(tail -1 "$WORKDIR/cm.err" 2>/dev/null)"
  fi
  # Only the pinot schema ConfigMaps (kfuse-<pinot-fullname>-<table>-schema);
  # a broader match could force server restarts on unrelated ConfigMaps.
  printf '%s\n' "$out" | jq -r '
    .items[] | select(.metadata.name | test("^kfuse-pinot.*-schema$"))
    | "\(.metadata.name)\t\(.data | tojson | @base64)"' | sort > "$1"
}

# ---------------------------------------------------------------------------
# Pre-upgrade: flush kf_metrics_rollup (from <4.4.0 to >=4.4.0)
# ---------------------------------------------------------------------------
# 4.4.0 moves kf_metrics_rollup from kf_metrics_rollup_topic onto new topics.
# After the upgrade nothing writes the legacy topic: a consuming segment
# holding rows from it only seals at the time threshold, and until then those
# rows are exposed to loss on restart (bugzilla#1794). So before helm upgrade:
# scale metrics-transformer (the producer) to 0, wait until the table has read
# everything (lag 0, offsets stable), pause consumption -- which seals every
# consuming segment -- then resume from where each segment stopped. helm
# upgrade then scales metrics-transformer back up.
#
# The pause is table-wide, so any failure after it must resume:
# ROLLUP_RESUME_POD is set before pausing and the EXIT trap resumes while it
# is set. Likewise TRANSFORMER_RESTORE_REPLICAS is set before scaling down and
# the trap scales metrics-transformer back up until helm upgrade succeeds.
# The count is also written to the StatefulSet annotation
# TRANSFORMER_REPLICAS_ANNOTATION before scaling down, so a run killed without
# its trap (kill -9, lost runner) is recovered by the next one: the
# pre-upgrade step re-arms from it, and every upgrade reconciles it after
# helm. Resuming with a commit in flight is safe.

ROLLUP_TABLE="kf_metrics_rollup"
ROLLUP_FLUSH_VERSION="4.4.0"
ROLLUP_PAUSE_COMMENT="flush-legacy-rollup-topic"
TRANSFORMER_STS="metrics-transformer"
TRANSFORMER_REPLICAS_ANNOTATION="kfuse-upgrade/transformer-replicas"

# pauseConsumption force-commits every consuming segment before it answers;
# with hundreds of consuming segments that takes minutes, not seconds.
ROLLUP_PAUSE_TIMEOUT=600

pinot_api() { # <controller-pod> <GET|POST> <path> [max-seconds, default 30]
  local t="${4:-30}"
  kubectl -n "$NAMESPACE" exec --request-timeout="$((t + 30))s" "$1" -- \
    bash -c "$POD_CURL_SH"'curl "$@"' _ -sf --max-time "$t" -X "$2" "http://localhost:9000$3"
}

# Prints "<pauseFlag> <reasonCode> <comment>" for ROLLUP_TABLE; fails if
# pauseStatus cannot be read.
rollup_pause_state() { # <controller-pod>
  local status
  status="$(pinot_api "$1" GET "/tables/$ROLLUP_TABLE/pauseStatus" 2>/dev/null)" || return 1
  printf '%s' "$status" | jq -er '"\(.pauseFlag // false) \(.reasonCode) \(.comment)"'
}

# Prints the controller pod (ordinal 0) of the pinot alias that hosts
# ROLLUP_TABLE (pinot or pinot-metrics, depending on the deployment), or
# nothing if every controller answered without it. Fails if a controller
# could not be queried: that must not read as "table not here".
rollup_controller() {
  local sts class replicas out failed=""
  discover_sts > "$WORKDIR/rollup-sts.list" || return 1
  while read -r sts class replicas; do
    [ "$class" = "pinot-controller" ] || continue
    if ! out="$(pinot_api "${sts}-0" GET /tables 2>/dev/null)" \
         || ! printf '%s' "$out" | jq -e '.tables | type == "array"' >/dev/null 2>&1; then
      failed="$failed ${sts}-0"
      continue
    fi
    if printf '%s' "$out" | jq -e --arg t "$ROLLUP_TABLE" '.tables | index($t) != null' >/dev/null; then
      echo "${sts}-0"; return 0
    fi
  done < "$WORKDIR/rollup-sts.list"
  if [ -n "$failed" ]; then
    warn "could not list tables on pinot controller(s):$failed"
    return 1
  fi
  return 0
}

# Prints "<lagging> <total> <offsets-signature>" for the table's consuming
# segments: lagging = segments where any replica is not reporting lag 0, plus
# servers that did not answer. Keeps the response
# in $WORKDIR/rollup-consuming.json for rollup_all_empty.
rollup_lag() { # <controller-pod>
  pinot_api "$1" GET "/tables/$ROLLUP_TABLE/consumingSegmentsInfo" > "$WORKDIR/rollup-consuming.json" || return 1
  jq -r '
    ((.serversFailingToRespond // 0) + (.serversUnparsableRespond // 0)) as $bad
    | [ (._segmentToConsumingInfoMap // {}) | to_entries[] ] as $segs
    | ([ $segs[]
         | select((.value | length) == 0
                  or any(.value[]; (.partitionOffsetInfo.recordsLagMap // {})
                         | length == 0 or any(.[]; tostring != "0"))) ]
       | length) as $lagging
    | ($segs | map([.key, (.value | map(.partitionOffsetInfo.latestUpstreamOffsetMap) | sort)])
       | tojson | @base64) as $sig
    | "\($lagging + $bad) \($segs | length) \($sig)"' "$WORKDIR/rollup-consuming.json"
}

# True only when every consuming segment is confirmed empty (all
# replicas still at the segment's start offset). Unknown counts as not empty.
rollup_all_empty() { # <controller-pod>
  pinot_api "$1" GET "/segments/$ROLLUP_TABLE/zkmetadata?type=REALTIME" > "$WORKDIR/rollup-zk.json" 2>/dev/null || return 1
  jq -e --slurpfile zk "$WORKDIR/rollup-zk.json" '
    [ (._segmentToConsumingInfoMap // {}) | to_entries[]
      | $zk[0][.key]["segment.realtime.startOffset"] as $start
      | ($start != null) and all(.value[];
          (.partitionOffsetInfo.currentOffsetsMap // {})
          | length > 0 and all(.[]; tostring == $start)) ] | all' \
    "$WORKDIR/rollup-consuming.json" >/dev/null 2>&1
}

# Resumes the table if this run paused it; no-op otherwise.
rollup_resume() {
  local pod="$ROLLUP_RESUME_POD" tries=0
  [ -n "$pod" ] || return 0
  while [ "$tries" -lt 3 ]; do
    if pinot_api "$pod" POST "/tables/$ROLLUP_TABLE/resumeConsumption?consumeFrom=lastConsumed" >/dev/null 2>&1; then
      ROLLUP_RESUME_POD=""
      info "consumption resumed (consumeFrom=lastConsumed)"
      return 0
    fi
    tries=$((tries + 1))
    sleep 5
  done
  warn "$ROLLUP_TABLE is still PAUSED and not ingesting. Resume it now: kubectl -n $NAMESPACE exec $pod -- curl -X POST 'http://localhost:9000/tables/$ROLLUP_TABLE/resumeConsumption?consumeFrom=lastConsumed'"
  return 1
}

flush_rollup() {
  local ctrl deadline status paused owner out lagging total sig prev_sig="" n
  ctrl="$(rollup_controller)" || return 1
  [ -n "$ctrl" ] || { info "table $ROLLUP_TABLE not found on any pinot controller -- nothing to flush"; return 0; }
  log "Flushing $ROLLUP_TABLE consuming segments (controller: $ctrl)"

  status="$(rollup_pause_state "$ctrl")" \
    || { warn "cannot read pauseStatus of $ROLLUP_TABLE"; return 1; }
  paused="${status%% *}" owner="${status#* }"
  if [ "$paused" = "true" ]; then
    # Only pick up a pause of our own (a run killed before its trap could
    # resume, or one set by hand with our comment). Anything else -- pinot's
    # resource-limit auto-pause, a pause an operator set on purpose -- is not
    # ours to lift.
    if [ "$owner" != "ADMINISTRATIVE $ROLLUP_PAUSE_COMMENT" ]; then
      warn "$ROLLUP_TABLE is paused by something else ($owner) -- leaving it as is; resolve that pause, then re-run: $0 flush-rollup -n $NAMESPACE"
      return 1
    fi
    info "$ROLLUP_TABLE is already paused by an earlier flush -- continuing at the seal wait"
    ROLLUP_RESUME_POD="$ctrl"
  else
    # 1. Wait for the consuming segments to read everything (lag 0), with
    # offsets unchanged across two polls: a producer still shutting down
    # could otherwise write after the pause.
    deadline=$(( $(date +%s) + JOB_TIMEOUT ))
    while :; do
      out="$(rollup_lag "$ctrl" 2>/dev/null || true)"
      lagging="" total="" sig=""
      read -r lagging total sig <<EOF
$out
EOF
      if [ "$lagging" = "0" ]; then
        [ "$total" != "0" ] || { info "no consuming segments -- nothing to flush"; return 0; }
        [ "$sig" = "$prev_sig" ] && break
        info "$total consuming segment(s) at lag 0 -- confirming no new writes..."
      elif [ -n "$lagging" ]; then
        info "$lagging of $total consuming segment(s)/server(s) not at lag 0..."
      else
        info "could not read consumingSegmentsInfo, retrying..."
      fi
      prev_sig="$sig"
      if [ "$(date +%s)" -ge "$deadline" ]; then
        warn "$ROLLUP_TABLE segments did not settle at lag 0 within ${JOB_TIMEOUT}s (raise --job-timeout). Nothing was paused."
        return 1
      fi
      sleep 15
    done
    info "all $total consuming segment(s) at lag 0"

    if rollup_all_empty "$ctrl"; then
      info "consuming segments are all empty -- nothing to flush, skipping the pause"
      return 0
    fi

    # 2. Pause consumption (seals every consuming segment). Armed before the
    # call: the pause can land even if the response is lost.
    # pauseConsumption seals each consuming segment before answering, so
    # it gets a long timeout. A timeout or lost response does not mean the
    # pause failed: pinot sets the pause flag first. Check pauseStatus before
    # giving up -- resuming a pause that landed only seals another batch of
    # small segments on the next attempt.
    ROLLUP_RESUME_POD="$ctrl"
    info "pausing consumption on $ROLLUP_TABLE (seals $total consuming segment(s); can take several minutes)"
    if pinot_api "$ctrl" POST "/tables/$ROLLUP_TABLE/pauseConsumption?comment=$ROLLUP_PAUSE_COMMENT" "$ROLLUP_PAUSE_TIMEOUT" >/dev/null; then
      info "consumption paused"
    else
      warn "pauseConsumption on $ROLLUP_TABLE did not answer cleanly -- checking whether the pause landed"
      # Read, then sleep only between failed reads, so the last read comes
      # after the last sleep (7 reads over ~60s).
      status="" n=0
      while :; do
        status="$(rollup_pause_state "$ctrl" || true)"
        [ -n "$status" ] && break
        n=$((n + 1))
        [ "$n" -ge 7 ] && break
        sleep 10
      done
      if [ "$status" = "true ADMINISTRATIVE $ROLLUP_PAUSE_COMMENT" ]; then
        info "consumption is paused (ADMINISTRATIVE, $ROLLUP_PAUSE_COMMENT) -- continuing at the seal wait"
      elif [ "${status%% *}" = "true" ]; then
        # Paused, but not by us: not ours to lift.
        ROLLUP_RESUME_POD=""
        warn "pauseConsumption on $ROLLUP_TABLE failed and the table is paused by something else (${status#* }) -- leaving it as is; resolve that pause, then re-run: $0 flush-rollup -n $NAMESPACE"
        return 1
      else
        warn "pauseConsumption on $ROLLUP_TABLE failed (pauseStatus: ${status:-unreadable})"
        rollup_resume || true
        return 1
      fi
    fi
  fi

  # 3. Wait until every consuming segment has sealed.
  deadline=$(( $(date +%s) + JOB_TIMEOUT ))
  while :; do
    n="$(pinot_api "$ctrl" GET "/tables/$ROLLUP_TABLE/pauseStatus" 2>/dev/null | jq -r '.consumingSegments | length' || true)"
    [ "$n" = "0" ] && { info "all consuming segments sealed"; break; }
    info "${n:-?} consuming segment(s) still sealing..."
    if [ "$(date +%s)" -ge "$deadline" ]; then
      warn "$ROLLUP_TABLE: consuming segments not sealed within ${JOB_TIMEOUT}s (raise --job-timeout) -- resuming ingestion"
      rollup_resume || true
      return 1
    fi
    sleep 10
  done

  # 4. Resume from where each segment stopped.
  rollup_resume
}

# ---------------------------------------------------------------------------
# Pinot cluster checks: lead controllers, ERROR segments
# ---------------------------------------------------------------------------

# Prints the controller pod (ordinal 0) of every pinot alias.
pinot_controllers() {
  discover_sts | awk '$2 == "pinot-controller" { print $1 "-0" }'
}

# Waits (LEADER_TIMEOUT, shared across aliases) until every partition of
# leadControllerResource has a MASTER. While one is missing, servers refuse
# to locate the lead controller for any table, so segment commits are not
# sent and realtime ingestion stalls (seen for 15-26 min after the controller
# roll). Warns and continues on timeout: it has always cleared on its own.
wait_lead_controllers() {
  local ctrl out enabled n total deadline
  deadline=$(( $(date +%s) + LEADER_TIMEOUT ))
  for ctrl in $(pinot_controllers); do
    while :; do
      enabled="" n="" total=""
      if out="$(pinot_api "$ctrl" GET /leader/tables 2>/dev/null)"; then
        read -r enabled n total <<EOF
$(printf '%s' "$out" | jq -r '"\(.leadControllerResourceEnabled) \([(.leadControllerEntryMap // {})[] | select(.leadControllerId != null)] | length) \((.leadControllerEntryMap // {}) | length)"' 2>/dev/null)
EOF
      fi
      if [ "$enabled" = "false" ]; then
        info "$ctrl: lead controller resource disabled -- nothing to wait for"; break
      elif [ "$enabled" = "true" ] && [ "$total" = "0" ]; then
        info "$ctrl: lead controller resource has no partitions -- nothing to wait for"; break
      elif [ -n "$total" ] && [ "$total" -gt 0 ] && [ "$n" = "$total" ]; then
        info "$ctrl: all $total lead-controller partitions have a MASTER"; break
      elif [ -n "$total" ]; then
        info "$ctrl: $n of $total lead-controller partitions have a MASTER -- waiting (segment commits stall until all do)..."
      else
        info "$ctrl: cannot read /leader/tables yet, retrying..."
      fi
      if [ "$(date +%s)" -ge "$deadline" ]; then
        warn "$ctrl: lead-controller partitions still incomplete after ${LEADER_TIMEOUT}s -- continuing; realtime segment commits stall until every partition has a MASTER (raise --leader-timeout to wait longer)"
        break
      fi
      sleep 15
    done
  done
}

# Prints "<controller-pod> <table_TYPE> <n>" for every table with n > 0
# segments that have an ERROR replica in the external view. Fails (after
# printing what it could read) if a controller or table could not be read.
error_segments() {
  local ctrl t out failed=0
  for ctrl in $(pinot_controllers); do
    if ! out="$(pinot_api "$ctrl" GET /tables 2>/dev/null)"; then failed=1; continue; fi
    for t in $(printf '%s' "$out" | jq -r '.tables[]?'); do
      if ! pinot_api "$ctrl" GET "/tables/$t/externalview" 120 > "$WORKDIR/ev.json" 2>/dev/null; then
        failed=1; continue
      fi
      jq -r --arg c "$ctrl" --arg t "$t" '
        to_entries[] | select(.value != null)
        | [.key, ([.value[] | select(any(.[]; . == "ERROR"))] | length)]
        | select(.[1] > 0) | "\($c) \($t)_\(.[0]) \(.[1])"' "$WORKDIR/ev.json" || failed=1
    done
  done
  return "$failed"
}

# After the server restarts: if any segment has an ERROR replica, reset the
# ERROR segments of those tables once (errorSegmentsOnly), then wait up to
# ERROR_SEGMENT_TIMEOUT for them to clear. A segment in ERROR stays there
# until it is reset, even on a healthy restarted server. Never fails the
# run: it warns with what is left.
error_segment_gate() {
  local out rc ctrl t n deadline
  [ -n "$(pinot_controllers)" ] || return 0
  log "Checking pinot tables for segments in ERROR state"
  rc=0; out="$(error_segments)" || rc=$?
  [ "$rc" -eq 0 ] || warn "could not read the external view of every pinot table -- the check below is partial"
  if [ -z "$out" ]; then info "no segments in ERROR state"; return 0; fi
  while read -r ctrl t n; do
    info "$t: $n segment(s) in ERROR -- resetting them"
    pinot_api "$ctrl" POST "/segments/$t/reset?errorSegmentsOnly=true" 600 >/dev/null 2>&1 \
      || warn "$t: reset of ERROR segments failed"
  done <<EOF
$out
EOF
  local partial=0
  deadline=$(( $(date +%s) + ERROR_SEGMENT_TIMEOUT ))
  while :; do
    rc=0; out="$(error_segments)" || rc=$?
    if [ -z "$out" ] && [ "$rc" -eq 0 ]; then info "ERROR segments cleared"; return 0; fi
    # No ERROR among the tables that could be read, twice in a row: stop
    # rather than wait out the timeout on a view that keeps timing out
    # (e.g. a very large kf_metrics external view).
    if [ -z "$out" ]; then
      partial=$((partial + 1))
      if [ "$partial" -ge 2 ]; then
        warn "no ERROR segments in the tables that could be read, but some external views could not be read -- check '$0 status -n $NAMESPACE'"
        return 0
      fi
    else
      partial=0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      [ -z "$out" ] || warn "segments still in ERROR after reset + ${ERROR_SEGMENT_TIMEOUT}s:$(printf '%s' "$out" | awk '{ printf " %s(%s)", $2, $3 }') -- see the server logs for why they fail to load; reset again with: kubectl -n $NAMESPACE exec <controller> -- curl -X POST 'http://localhost:9000/segments/<table_TYPE>/reset?errorSegmentsOnly=true'"
      [ "$rc" -eq 0 ] || warn "could not read the external view of every pinot table -- check '$0 status -n $NAMESPACE'"
      return 0
    fi
    info "ERROR segments:$(printf '%s' "$out" | awk '{ printf " %s(%s)", $2, $3 }') -- waiting..."
    sleep 30
  done
}

# Runs `kubectl <verb> statefulset <metrics-transformer> <args...>`. The resource
# must come right after the verb: `kubectl annotate` rejects key=value pairs placed
# before it ("all resources must be specified before annotation changes").
transformer_kubectl() {
  local verb="$1"; shift
  kubectl -n "$NAMESPACE" "$verb" statefulset "$TRANSFORMER_STS" "$@"
}

# Prints the replica count saved by a scale-down ("" if none).
transformer_saved_replicas() {
  transformer_kubectl get -o "jsonpath={.metadata.annotations.kfuse-upgrade/transformer-replicas}" 2>/dev/null || true
}

transformer_clear_annotation() {
  transformer_kubectl annotate "${TRANSFORMER_REPLICAS_ANNOTATION}-" >/dev/null 2>&1 \
    || warn "cannot remove annotation $TRANSFORMER_REPLICAS_ANNOTATION from $TRANSFORMER_STS -- remove it by hand: kubectl -n $NAMESPACE annotate statefulset $TRANSFORMER_STS ${TRANSFORMER_REPLICAS_ANNOTATION}-"
}

# Scales metrics-transformer back to the replica count it was scaled down
# from (TRANSFORMER_RESTORE_REPLICAS), then clears the annotation; no-op if
# nothing is armed.
transformer_restore() {
  local n="$TRANSFORMER_RESTORE_REPLICAS"
  [ -n "$n" ] || return 0
  if transformer_kubectl scale --replicas="$n" >/dev/null 2>&1; then
    TRANSFORMER_RESTORE_REPLICAS=""
    info "$TRANSFORMER_STS scaled back to $n replica(s)"
    transformer_clear_annotation
    return 0
  fi
  warn "$TRANSFORMER_STS is still scaled to 0 and metrics are not being transformed. Scale it back now: kubectl -n $NAMESPACE scale statefulset $TRANSFORMER_STS --replicas=$n"
  return 1
}

# Scales metrics-transformer to 0 and waits for its pods to stop. The
# original count is annotated on the StatefulSet first; if it is already at 0
# with a saved count (a crashed earlier run), restore is re-armed from it. A
# missing StatefulSet is not an error (nothing writes the rollup topic).
transformer_scale_down() {
  local n saved deadline
  if ! n="$(transformer_kubectl get -o jsonpath='{.spec.replicas}' 2>"$WORKDIR/transformer.err")"; then
    grep -qi 'not found' "$WORKDIR/transformer.err" \
      && { info "no $TRANSFORMER_STS StatefulSet -- nothing to scale down"; return 0; }
    warn "cannot read $TRANSFORMER_STS: $(tail -1 "$WORKDIR/transformer.err" 2>/dev/null)"
    return 1
  fi
  if [ "${n:-0}" = "0" ]; then
    saved="$(transformer_saved_replicas)"
    if [ -n "$saved" ] && [ "$saved" != "0" ]; then
      TRANSFORMER_RESTORE_REPLICAS="$saved"
      info "$TRANSFORMER_STS is at 0 replicas from an earlier run (original: $saved) -- will restore it"
    else
      info "$TRANSFORMER_STS is already at 0 replicas"
    fi
  else
    transformer_kubectl annotate --overwrite "$TRANSFORMER_REPLICAS_ANNOTATION=$n" >/dev/null \
      || { warn "cannot record $TRANSFORMER_STS replica count -- not scaling it down"; return 1; }
    # Armed before the call: the scale can land even if the response is lost.
    TRANSFORMER_RESTORE_REPLICAS="$n"
    transformer_kubectl scale --replicas=0 >/dev/null \
      || { warn "cannot scale $TRANSFORMER_STS to 0"; return 1; }
    info "scaled $TRANSFORMER_STS from $n to 0 replicas"
  fi
  deadline=$(( $(date +%s) + POD_TIMEOUT ))
  while :; do
    n="$(transformer_kubectl get -o jsonpath='{.status.replicas}' 2>/dev/null || echo "?")"
    [ "${n:-0}" = "0" ] && { info "$TRANSFORMER_STS pods stopped"; return 0; }
    if [ "$(date +%s)" -ge "$deadline" ]; then
      warn "$TRANSFORMER_STS still has $n pod(s) after ${POD_TIMEOUT}s (raise --pod-timeout)"
      return 1
    fi
    sleep 5
  done
}

# Prints the chart version being installed: TARGET, or Chart.yaml's version
# for 'local'.
target_version() {
  if [ "$TARGET" = "local" ]; then
    sed -n 's/^version:[[:space:]]*["'"'"']\{0,1\}\([^"'"'"' ]*\).*/\1/p' "$CHART_DIR/Chart.yaml" 2>/dev/null | head -1
  else
    echo "$TARGET"
  fi
}

# Before helm upgrade, when upgrading across ROLLUP_FLUSH_VERSION: scale
# metrics-transformer to 0 and flush kf_metrics_rollup. Required when
# crossing 4.4.0, so it runs without asking. Dies on failure, with
# metrics-transformer scaled back up by the EXIT trap; nothing has been
# upgraded yet.
pre_upgrade_rollup_flush() { # <from-version> <to-version>
  local from="$1" to="$2"
  [ -n "$from" ] || return 0
  [ -n "$to" ] || die "cannot tell the target chart version -- unable to decide whether the pre-upgrade $ROLLUP_TABLE flush is needed (use --skip-rollup-flush to proceed without it)"
  sort -V </dev/null >/dev/null 2>&1 \
    || die "sort -V unavailable; cannot tell whether $from -> $to needs the pre-upgrade $ROLLUP_TABLE flush (use --skip-rollup-flush to proceed without it)"
  version_lt "$from" "$ROLLUP_FLUSH_VERSION" && ! version_lt "$to" "$ROLLUP_FLUSH_VERSION" || return 0
  log "Phase 0b: $from -> $to crosses $ROLLUP_FLUSH_VERSION -- scale down $TRANSFORMER_STS and flush $ROLLUP_TABLE before upgrading"
  if [ "$SKIP_ROLLUP_FLUSH" = true ]; then
    warn "skipped (--skip-rollup-flush)"
    return 0
  fi
  transformer_scale_down || die "$TRANSFORMER_STS scale-down failed -- upgrade not started"
  flush_rollup || die "$ROLLUP_TABLE flush did not finish -- upgrade not started"
  info "metrics are queued in Kafka until $TRANSFORMER_STS is back -- proceeding with the upgrade"
}

# ---------------------------------------------------------------------------
# Rollback: undo the 4.4.0 drain of kf_metrics_rollup_topic
# ---------------------------------------------------------------------------
LEGACY_ROLLUP_TOPIC="kf_metrics_rollup_topic"
ROLLUP_DRAIN_CONFIGS="retention.bytes retention.ms segment.bytes segment.ms"

rollup_topic_reset_manual() {
  warn "reset it yourself, then re-run with --skip-rollup-topic-reset:"
  warn "  kafka-configs.sh --bootstrap-server <broker>:9092 [--command-config <client.properties>] --alter \\"
  warn "    --entity-type topics --entity-name $LEGACY_ROLLUP_TOPIC --delete-config $(printf '%s' "$ROLLUP_DRAIN_CONFIGS" | tr ' ' ',')"
}

# Delete whichever drain overrides are set on kf_metrics_rollup_topic, from a
# broker pod (localhost:9092, the chart's client listener). Dies -- before
# anything is rolled back -- when it can't, so a < 4.4.0 writer never comes
# back onto a topic that keeps a minute of data.
rollup_topic_reset() { # <target-revision>
  local rev="$1" current target_chart target pod sts class replicas out present
  current="$(installed_version)"
  [ -n "$current" ] || return 0
  version_lt "$current" "$ROLLUP_FLUSH_VERSION" && return 0
  target_chart="$(helm history "$RELEASE" -n "$NAMESPACE" -o json \
    | jq -r --arg r "$rev" '.[] | select((.revision | tostring) == $r) | .chart // empty')"
  target="${target_chart#kfuse-}"
  if [ -n "$target" ] && ! version_lt "$target" "$ROLLUP_FLUSH_VERSION"; then
    return 0
  fi
  log "Phase 0: rolling back $current -> ${target:-revision $rev (version unknown)} -- reset the drain overrides on $LEGACY_ROLLUP_TOPIC first"
  if [ "$SKIP_ROLLUP_TOPIC_RESET" = true ]; then
    warn "skipped (--skip-rollup-topic-reset): the < $ROLLUP_FLUSH_VERSION metrics-transformer will write a topic that keeps ~1 minute of data unless it was reset"
    return 0
  fi
  # cmd_rollback has already discovered the release's StatefulSets.
  pod=""
  while read -r sts class replicas; do
    if [ "$class" = "kafka-broker" ] && [ "${replicas:-0}" -gt 0 ]; then pod="$sts-0"; break; fi
  done < "$WORKDIR/pre-sts.list"
  if [ -z "$pod" ]; then
    warn "no in-cluster Kafka broker StatefulSet for release '$RELEASE' (external Kafka?)"
    rollup_topic_reset_manual
    die "cannot reset $LEGACY_ROLLUP_TOPIC -- rollback not started"
  fi
  if [ -n "$KAFKA_COMMAND_CONFIG" ]; then
    [ -f "$KAFKA_COMMAND_CONFIG" ] || die "--kafka-command-config file not found: $KAFKA_COMMAND_CONFIG"
    kubectl -n "$NAMESPACE" exec -i -c kafka "$pod" -- bash -c 'cat > /tmp/kfuse-rollup-reset.properties' < "$KAFKA_COMMAND_CONFIG" \
      || die "cannot copy --kafka-command-config into $pod -- rollback not started"
  fi
  # In-pod: pick the client config (given file, SASL_PLAINTEXT from the
  # bitnami env, or none for PLAINTEXT), list the dynamic topic configs,
  # delete the drain keys that are set, and print what is left.
  out="$(kubectl -n "$NAMESPACE" exec --request-timeout=180s -c kafka "$pod" -- env \
      TOPIC="$LEGACY_ROLLUP_TOPIC" KEYS="$ROLLUP_DRAIN_CONFIGS" GIVEN="${KAFKA_COMMAND_CONFIG:+yes}" bash -c '
    set -e
    # The broker already holds JMX_PORT; kafka-configs.sh fails if it is set.
    unset JMX_PORT
    cfg=/tmp/kfuse-rollup-reset.properties
    '"$KAFKA_CLIENT_ARGS_SH"'
    trap "rm -f $cfg" EXIT
    # Dynamic topic configs, one "  key=value sensitive=... synonyms=..." line each.
    # A failed describe must fail the call, not read as "nothing set".
    set_keys() {
      local d k found=""
      d="$(kafka-configs.sh --bootstrap-server localhost:9092 $args --entity-type topics --entity-name "$TOPIC" --describe)" || exit 1
      for k in $KEYS; do
        printf "%s\n" "$d" | grep -Fq " $k=" && found="$found${found:+,}$k"
      done
      echo "$found"
    }
    keys="$(set_keys)"
    if [ -n "$keys" ]; then
      kafka-configs.sh --bootstrap-server localhost:9092 $args --alter --entity-type topics --entity-name "$TOPIC" --delete-config "$keys" >/dev/null
      echo "KFUSE_RESET_DELETED $keys"
    else
      echo KFUSE_RESET_NONE
    fi
    left="$(set_keys)"
    [ -z "$left" ] || echo "KFUSE_RESET_LEFT $left"
    exit 0' 2>"$WORKDIR/rollup-reset.err")" || {
    warn "kafka-configs.sh in $pod failed: $(tail -1 "$WORKDIR/rollup-reset.err" 2>/dev/null)"
    rollup_topic_reset_manual
    die "cannot reset $LEGACY_ROLLUP_TOPIC -- rollback not started"
  }
  if printf '%s\n' "$out" | grep -q KFUSE_NEEDS_CONFIG; then
    warn "$pod's client listener needs TLS or credentials the script can't build -- pass --kafka-command-config <client.properties>"
    rollup_topic_reset_manual
    die "cannot reset $LEGACY_ROLLUP_TOPIC -- rollback not started"
  fi
  if printf '%s\n' "$out" | grep -q KFUSE_RESET_LEFT; then
    warn "still set on $LEGACY_ROLLUP_TOPIC after the reset: $(printf '%s\n' "$out" | sed -n 's/^KFUSE_RESET_LEFT //p')"
    rollup_topic_reset_manual
    die "cannot reset $LEGACY_ROLLUP_TOPIC -- rollback not started"
  fi
  present="$(printf '%s\n' "$out" | sed -n 's/^KFUSE_RESET_DELETED //p')"
  if [ -n "$present" ]; then
    info "deleted $present on $LEGACY_ROLLUP_TOPIC; it is back on the broker defaults"
  else
    info "no drain overrides set on $LEGACY_ROLLUP_TOPIC; nothing to reset"
  fi
}

# After helm upgrade, on every upgrade: helm normally restores
# metrics-transformer's replicas. If it is still at 0 and a count was saved
# (by this run, or by an earlier run that died without its trap), scale it
# back; then clear the annotation.
post_helm_transformer_check() {
  local n saved
  n="$(transformer_kubectl get -o jsonpath='{.spec.replicas}' 2>/dev/null)" || return 0
  saved="${TRANSFORMER_RESTORE_REPLICAS:-$(transformer_saved_replicas)}"
  [ -n "$saved" ] || return 0
  if [ -n "$n" ] && [ "$n" != "0" ]; then
    info "helm scaled $TRANSFORMER_STS back to $n replica(s)"
    TRANSFORMER_RESTORE_REPLICAS=""
    transformer_clear_annotation
  else
    warn "$TRANSFORMER_STS is still at ${n:-?} replicas after helm upgrade -- scaling it back to $saved"
    TRANSFORMER_RESTORE_REPLICAS="$saved"
    transformer_restore || true
  fi
}

# ---------------------------------------------------------------------------
# Rollback: refuse while ZooKeeper holds the 4.4.1 pinot segment layout
# ---------------------------------------------------------------------------
# Pinot 4.4.1 can split a table's IdealState into chunk resources
# <tableNameWithType>__<n> (n from 1000; the table name ends in _REALTIME or
# _OFFLINE, so a raw table name like kf_logs__123 gives kf_logs__123_REALTIME,
# not a chunk), named in IDEALSTATES, EXTERNALVIEW,
# every participant's CURRENTSTATES and pending MESSAGES, and keeps a
# per-table segment metadata record under PROPERTYSTORE/SEGMENTS_BUCKETED
# (field segmentMetadata.state: flat, mixed, bucketed, deleted). A < 4.4.1
# pinot reads neither. A flat or deleted record has no segment metadata in
# buckets (a deleted one is a tombstone, never removed online), so an old
# image loses nothing by ignoring it; mixed and bucketed records, and any
# state this script does not know or a record without one, block. So does a
# table whose config says segmentLayout.mode chunked (the chart's default):
# its next commit, before the old controllers are up, may start a chunk.
SEGMENT_LAYOUT_VERSION="4.4.1"
SEGMENT_CHUNK_RE='_(REALTIME|OFFLINE)__[0-9]+$'
ZK_BATCH=100              # znode reads per 'kubectl exec'
ZK_READ_TIMEOUT=30        # seconds per znode read
ZK_LS_SCHEMA='type == "array" and all(.[]; type == "string")'
# Set by segment_layout_check when this run checks the layout (not skipped):
# the re-check before the first pinot pod restarts runs only then. The
# others are for the messages.
SEGMENT_LAYOUT_CHECKED=false
SEGMENT_LAYOUT_ON_TARGET=false # every pinot pod already runs a < 4.4.1 target
SEGMENT_LAYOUT_OP=""      # rollback | upgrade
SEGMENT_LAYOUT_FROM=""    # the installed version, as a label
SEGMENT_LAYOUT_TO=""      # the target, as a label
SEGMENT_LAYOUT_RERUN=""   # the command that retries this run
SEGMENT_LAYOUT_BY_IMAGE=false  # checked only because the pinot image changes

# True if <version> is a release version: major.minor.patch in digits, then
# nothing or a -prerelease / +build suffix. Anything else (main, v4.4.0,
# 4.4, empty) cannot be ordered against SEGMENT_LAYOUT_VERSION.
version_known() { # <version>
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+].*)?$ ]]
}

# Chart version of a helm revision of the release (empty if not listed).
revision_version() { # <helm-revision>
  local chart
  chart="$(helm history "$RELEASE" -n "$NAMESPACE" -o json 2>/dev/null \
    | jq -r --arg r "$1" '.[] | select((.revision | tostring) == $r) | .chart // empty')" || return 1
  printf '%s\n' "${chart#kfuse-}"
}

# jq program: from StatefulSet JSON (objects, or Lists of them) prints
# "<name> <image>" for every pinot StatefulSet of release $rel (selected as
# discover_sts does): the image of its main container (controller, broker,
# server or minion, by its component), or "?" unless there is exactly one.
# shellcheck disable=SC2016
PINOT_STS_IMAGES_JQ='
  (if .kind == "List" then (.items // [])[] else . end)
  | select((.kind // "StatefulSet") == "StatefulSet")
  | .metadata.name as $n
  | (.metadata.labels // {}) as $ml
  | (.spec.selector.matchLabels // {}) as $sel
  | select(($ml["app.kubernetes.io/instance"] == $rel) or ($sel["release"] == $rel) or ($ml["release"] == $rel))
  | select($sel["app"] == "pinot")
  | (($sel["component"] // "") | if startswith("server") then "server" else . end) as $c
  | [(.spec.template.spec.containers // [])[] | select(.name == $c) | .image]
  | "\($n) \(if length == 1 and (.[0] | type == "string" and test("^\\S+$")) then .[0] else "?" end)"'

# jq program: from pod JSON (a List) prints "<sts> <pod> <image>" for every
# pod owned by a StatefulSet named in $names (" a b c "): the image of its
# main container (by its component label, as PINOT_STS_IMAGES_JQ), or "?".
# shellcheck disable=SC2016
PINOT_POD_IMAGES_JQ='
  (.items // [])[]
  | .metadata.name as $p
  | ([(.metadata.ownerReferences // [])[] | select(.kind == "StatefulSet") | .name] | first) as $o
  | select($o != null and ($names | contains(" " + $o + " ")))
  | (((.metadata.labels // {}).component // "") | if startswith("server") then "server" else . end) as $c
  | [(.spec.containers // [])[] | select(.name == $c) | .image]
  | "\($o) \($p) \(if length == 1 and (.[0] | type == "string" and test("^\\S+$")) then .[0] else "?" end)"'

# jq program: from a values JSON (helm's user-supplied values) prints one
# "<subchart key>: <setting>, ..." line per pinot subchart key (pinot,
# pinot-*) that sets anything under an 'image' key.
# shellcheck disable=SC2016
PINOT_IMAGE_VALUES_JQ='
  (. // {}) | to_entries[]
  | select((.key == "pinot" or (.key | startswith("pinot-"))) and (.value | type == "object"))
  | [.value | paths(scalars) | select(any(.[]; . == "image")) | map(tostring) | join(".")] as $p
  | select($p | length > 0)
  | "\(.key): \($p | join(", "))"'

# Reads what pinot runs now: $WORKDIR/img-live.list ("<sts> <image>", the
# main container of each pinot StatefulSet's spec) and $WORKDIR/run-pods.list
# ("<sts> <pod> <image>", every pod of those StatefulSets: what actually
# runs, which after a stopped run is not what the spec says). Fails, with
# the reason on stdout, when either cannot be read.
pinot_live_images() {
  local names
  if ! kubectl -n "$NAMESPACE" get sts -o json > "$WORKDIR/img-live.json" 2>"$WORKDIR/img.err" \
     || ! jq -r --arg rel "$RELEASE" "$PINOT_STS_IMAGES_JQ" "$WORKDIR/img-live.json" > "$WORKDIR/img-live.list" 2>"$WORKDIR/img.err"; then
    echo "cannot read the live pinot StatefulSets: $(tail -1 "$WORKDIR/img.err" 2>/dev/null)"
    return 1
  fi
  [ -s "$WORKDIR/img-live.list" ] || { echo "no live pinot StatefulSet found"; return 1; }
  names=" $(awk '{ printf "%s ", $1 }' "$WORKDIR/img-live.list")"
  if ! kubectl -n "$NAMESPACE" get pods -o json > "$WORKDIR/img-pods.json" 2>"$WORKDIR/img.err" \
     || ! jq -r --arg names "$names" "$PINOT_POD_IMAGES_JQ" "$WORKDIR/img-pods.json" > "$WORKDIR/run-pods.list" 2>"$WORKDIR/img.err"; then
    echo "cannot read the pinot pods: $(tail -1 "$WORKDIR/img.err" 2>/dev/null)"
    return 1
  fi
}

# Writes "<sts> <image>" for every pinot StatefulSet of the manifest split
# into <dir> (split_manifest) to <out>. kubectl parses the YAML, client side.
manifest_pinot_images() { # <split-manifest-dir> <out>
  local dir="$1" out="$2" f
  if [ -z "$dir" ] || [ ! -d "$dir" ]; then echo "no target manifest to compare"; return 1; fi
  # set -f is on: list the StatefulSets with find, not a glob.
  find "$dir" -maxdepth 1 -type f -name 'StatefulSet.*.yaml' > "$out.files" 2>"$WORKDIR/img.err" \
    || { echo "cannot list the StatefulSets of $dir: $(tail -1 "$WORKDIR/img.err" 2>/dev/null)"; return 1; }
  if ! { : > "$out.yaml" && : > "$out"; }; then echo "cannot write $out"; return 1; fi
  while read -r f; do
    { echo '---'; cat "$f"; } >> "$out.yaml" || { echo "cannot copy $f"; return 1; }
  done < "$out.files"
  [ -s "$out.yaml" ] || return 0
  if ! kubectl -n "$NAMESPACE" create --dry-run=client --validate=false -o json -f "$out.yaml" \
         > "$out.json" 2>"$WORKDIR/img.err" \
     || ! jq -r --arg rel "$RELEASE" "$PINOT_STS_IMAGES_JQ" "$out.json" > "$out" 2>"$WORKDIR/img.err"; then
    echo "cannot read the pinot StatefulSets of $dir: $(tail -1 "$WORKDIR/img.err" 2>/dev/null)"
    return 1
  fi
}

# Compares the pinot images the target would run with what runs now: for
# each pinot StatefulSet, the image of its main container in the target
# manifest (split into <dir>) against the live StatefulSet's spec (so a
# 'kubectl set image' counts, not helm's record of it) AND against every
# running pod of it (after a stopped rollback or upgrade, helm has set the
# spec to the target while the pods still run the other image). A pinot tag
# (1.4.0-<commit>) cannot be ordered, so any difference counts. Prints one
# line per difference, or per thing it could not read (which counts as one);
# prints nothing when they are the same.
pinot_image_changes() { # <split-manifest-dir>
  local dir="$1"
  pinot_live_images || return 0
  manifest_pinot_images "$dir" "$WORKDIR/img-target.list" || return 0
  awk 'FILENAME == ARGV[1] { live[$1] = $2; next }
       FILENAME == ARGV[2] { tgt[$1] = $2; next }
       { pod[$2] = $3; owner[$2] = $1 }
    END {
      for (s in live) {
        if (!(s in tgt)) print s ": not in the target"
        else if (live[s] == "?" || tgt[s] == "?") print s ": image unknown (" live[s] " -> " tgt[s] ")"
        else if (live[s] != tgt[s]) print s ": " live[s] " -> " tgt[s]
      }
      for (s in tgt) if (!(s in live)) print s ": only in the target (" tgt[s] ")"
      for (p in pod) {
        s = owner[p]
        if (!(s in tgt)) continue
        if (pod[p] == "?") print p ": running image unknown"
        else if (pod[p] != tgt[s]) print p ": runs " pod[p] " -> " tgt[s]
      }
    }' "$WORKDIR/img-live.list" "$WORKDIR/img-target.list" "$WORKDIR/run-pods.list" | sort \
    || echo "cannot compare the pinot images"
}

# Prints the pinot image settings in the values of this run (the -f files
# and --set), as PINOT_IMAGE_VALUES_JQ: nothing when they set none, so the
# chart's own pinot image renders. The values go through helm itself (a
# template of an empty chart prints .Values), so helm's own merge of the
# files and --set applies and no YAML parser is needed. Fails when that does
# not work: the caller then compares the images.
user_pinot_image_values() {
  local c="$WORKDIR/values-dump"
  { rm -rf "$c" && mkdir -p "$c/templates" \
      && printf 'apiVersion: v2\nname: kfuse-values-dump\nversion: 0.0.0\n' > "$c/Chart.yaml" \
      && printf '%s\n' '{{ .Values | toJson }}' > "$c/templates/values.json"; } 2>/dev/null || return 1
  # shellcheck disable=SC2086
  helm template kfuse-values-dump "$c" -f "$VALUES_FILE" $VALUES_ARGS $SET_ARGS \
    > "$WORKDIR/values-dump.out" 2>"$WORKDIR/values-dump.err" || return 1
  grep -v '^---\|^#' "$WORKDIR/values-dump.out" | jq -r "$PINOT_IMAGE_VALUES_JQ" 2>/dev/null
}

# The same for helm revision <rev> of the release: the values it was
# installed with (helm get values: user-supplied only). Fails when they
# cannot be read.
revision_pinot_image_values() { # <rev>
  helm get values "$RELEASE" -n "$NAMESPACE" --revision "$1" -o json 2>/dev/null \
    | jq -r "$PINOT_IMAGE_VALUES_JQ" 2>/dev/null
}

# Writes the pinot images of helm revision <rev> ("<sts> <image>") to
# $WORKDIR/rev-<rev>.list, once per run. Fails when they cannot be read.
revision_pinot_images() { # <rev>
  local r="$1"
  [ ! -f "$WORKDIR/rev-$r.ok" ] || return 0
  helm get manifest "$RELEASE" -n "$NAMESPACE" --revision "$r" > "$WORKDIR/rev-$r.yaml" 2>/dev/null || return 1
  rm -rf "$WORKDIR/rev-$r"
  split_manifest "$WORKDIR/rev-$r.yaml" "$WORKDIR/rev-$r" || return 1
  manifest_pinot_images "$WORKDIR/rev-$r" "$WORKDIR/rev-$r.list" >/dev/null || return 1
  [ -s "$WORKDIR/rev-$r.list" ] || return 1
  : > "$WORKDIR/rev-$r.ok"
}

# Works out what pinot actually runs, from its pods (not the StatefulSet
# specs or kfuse-version, which describe helm's target once helm has run):
#   RUN_READ      true when the pods and specs could be read
#   RUN_UNIFORM   true when every pod of each pinot StatefulSet runs one
#                 image (no '?')
#   RUN_SPEC      true when every pod runs its StatefulSet's spec image
#   RUN_REV/VER   the newest helm revision (and its chart version) whose
#                 manifest has exactly the images the pods run, if uniform
#   RUN_PRE       true when some pod runs the chart's own pinot image of a
#                 revision whose chart is < SEGMENT_LAYOUT_VERSION (its
#                 values set no pinot image): a pinot that predates the
#                 layout. While one runs, pinot's upgrade gate creates no
#                 chunk and no bucket.
#   RUN_DESC      "<image> (<n> pods)" per image the pods run
RUN_READ=false RUN_UNIFORM=false RUN_SPEC=false RUN_REV="" RUN_VER="" RUN_PRE=false RUN_DESC=""
pinot_running_state() {
  local revs r chart v
  RUN_READ=false RUN_UNIFORM=false RUN_SPEC=false RUN_REV="" RUN_VER="" RUN_PRE=false RUN_DESC=""
  pinot_live_images >/dev/null || return 0
  [ -s "$WORKDIR/run-pods.list" ] || return 0
  RUN_READ=true
  RUN_DESC="$(awk '{ n[$3]++ } END { for (i in n) printf "%s%s (%d pod(s))", (c++ ? "; " : ""), i, n[i] }' "$WORKDIR/run-pods.list")"
  # An image that could not be told ('?', in the spec or a pod) is never a
  # match: a '?' spec and a '?' pod prove nothing.
  awk 'NR == FNR { if ($2 == "?") bad = 1; spec[$1] = $2; next }
       !($1 in spec) || $3 == "?" || $3 != spec[$1] { bad = 1 } END { exit bad }' \
    "$WORKDIR/img-live.list" "$WORKDIR/run-pods.list" && RUN_SPEC=true
  # Per StatefulSet the one image its pods run.
  if awk '$3 == "?" { bad = 1 } { if (($1 in img) && img[$1] != $3) bad = 1; img[$1] = $3 }
          END { for (s in img) print s, img[s] > out; exit bad }' out="$WORKDIR/run-sts.list" "$WORKDIR/run-pods.list"; then
    RUN_UNIFORM=true
  fi
  revs="$(helm history "$RELEASE" -n "$NAMESPACE" -o json 2>/dev/null \
    | jq -r 'sort_by(.revision) | reverse | .[] | "\(.revision) \(.chart // "")"' 2>/dev/null)" || return 0
  while read -r r chart; do
    [ -n "$r" ] || continue
    revision_pinot_images "$r" || continue
    v="${chart#kfuse-}"
    if [ "$RUN_UNIFORM" = true ] && [ -z "$RUN_REV" ] \
       && awk 'NR == FNR { rev[$1] = $2; next } !($1 in rev) || rev[$1] == "?" || rev[$1] != $2 { bad = 1 } END { exit bad }' \
            "$WORKDIR/rev-$r.list" "$WORKDIR/run-sts.list"; then
      RUN_REV="$r" RUN_VER="$v"
    fi
    if [ "$RUN_PRE" = false ] && version_known "$v" && version_lt "$v" "$SEGMENT_LAYOUT_VERSION" \
       && awk 'NR == FNR { rev[$1] = $2; next } ($1 in rev) && $3 != "?" && rev[$1] == $3 { hit = 1 } END { exit !hit }' \
            "$WORKDIR/rev-$r.list" "$WORKDIR/run-pods.list"; then
      local ov
      if ov="$(revision_pinot_image_values "$r")" && [ -z "$ov" ]; then RUN_PRE=true; fi
    fi
  done <<< "$revs"
}

# What to do when pinot's pods do not run what helm now says: the state and
# a way back that names only an image that is running. Prints warnings.
pinot_running_advice() {
  pinot_running_state
  if [ "$RUN_READ" = false ]; then
    warn "cannot read the pinot pods: check with 'kubectl -n $NAMESPACE get pods -o wide' which image each runs before anything restarts them"
    return 0
  fi
  [ "$RUN_SPEC" = false ] || return 0
  warn "the pinot pods do not run their StatefulSets' images: they run $RUN_DESC"
  warn "act promptly: a pinot pod that crashes, is evicted or is deleted comes back on its StatefulSet's image, which may not read this layout. Do not restart pinot pods ('restart' of them is checked)."
  if [ "$RUN_UNIFORM" = true ] && [ -n "$RUN_REV" ]; then
    warn "they run the pinot images of helm revision $RUN_REV (chart $RUN_VER). To bring helm back to what runs: $0 rollback $RUN_REV [your usual options]"
    pinot_runs_target "$WORKDIR/rev-$RUN_REV" \
      || warn "not every pinot replica has a pod running those images, so that rollback checks ZooKeeper first and can refuse: get every pinot pod back up (without deleting any) first"
  else
    warn "no single helm revision has the images the pinot pods run (they differ among themselves, or no revision matches). Find the revision whose pinot images match the running pods -- 'helm history $RELEASE -n $NAMESPACE', then 'helm get manifest $RELEASE -n $NAMESPACE --revision <N> | grep image:' -- and roll back to it by number. Do not use --skip-segment-layout-check."
  fi
}

# Prints a line of the runbook (stderr, indented, no prefix).
rb() { printf '    %s\n' "$*" >&2; }

# The steps that move every table back to the legacy layout, for a refusal:
# printed whole (customers cannot read the pinot repo), with the tables and
# pinot clusters <found-file> names (lines "<controller-pod> <kind> <where>
# <name>", see segment_layout_scan). Mirrors docs/segment-chunks-design.md
# ("Rolling back (online, the normal way)", "Rolling back offline (worst
# case)") and docs/segment-metadata-buckets-design.md ("Gate, upgrade and
# downgrade") in the pinot repo.
segment_layout_runbook() { # <found-file>
  local f="$1" ns="$NAMESPACE" migrate modes leftovers ctrls keys pod t
  migrate="$(awk '$2 == "IDEALSTATE" { t = $4; sub(/__[0-9]+$/, "", t); print $1, t }
                  $2 == "SEGMENTS_BUCKETED" { print $1, $4 }' "$f" | sort -u)"
  modes="$(awk '$2 == "MODE" { print $4 " (" $1 ")" }' "$f" | sort -u | paste -sd ';' - | sed 's/;/, /g')"
  leftovers="$(awk '$2 == "EXTERNALVIEW" || $2 == "CURRENTSTATE" || $2 == "MESSAGE" { print $4 }' "$f" | sort -u | head -10 | paste -sd ';' - | sed 's/;/, /g')"
  ctrls="$(awk '{ p = $1; sub(/-[0-9]+$/, "", p); print p }' "$f" | sort -u)"
  keys="$(printf '%s\n' "$ctrls" | sed 's/-controller$//' | paste -sd ';' - | sed 's/;/, /g')"
  printf '\n' >&2
  rb "BEFORE ROLLING PINOT BACK BELOW $SEGMENT_LAYOUT_VERSION, MOVE EVERY TABLE BACK TO THE LEGACY LAYOUT."
  rb "Pinot clusters with something to move (controller StatefulSets): $(printf '%s\n' "$ctrls" | paste -sd ';' - | sed 's/;/, /g')"
  rb ""
  rb "ONLINE, with the cluster up (the normal way):"
  rb ""
  rb "1. In your values file, set the segment layout to legacy under the key of every pinot subchart"
  rb "   of the release (pinot, pinot-logs, pinot-metrics, ...; here at least: $keys):"
  rb "       segmentLayout:"
  rb "         mode: legacy"
  rb "   and delete any segmentLayout block under its table groups (logs:, metrics:, traces:, events:,"
  rb "   rum:, ...): a group's block overrides the top-level one. Then upgrade the release to the version"
  rb "   whose pinot runs now, with the values that set its image if any, so that the images stay:"
  rb "       $0 upgrade <values.yaml> <that version> [your usual options]"
  if [ "$RUN_READ" = true ] && [ "$RUN_UNIFORM" = true ] && [ -n "$RUN_REV" ]; then
    rb "   The pinot pods run the pinot images of helm revision $RUN_REV (chart $RUN_VER)."
  elif [ "$RUN_READ" = true ] && [ "$RUN_SPEC" = true ]; then
    rb "   The pinot pods run their StatefulSets' images (installed version before this run: $SEGMENT_LAYOUT_FROM)."
  else
    rb "   The pinot pods do not run one helm revision's images (see the warnings below): find the version"
    rb "   whose pinot images they run with 'helm history' and 'helm get manifest --revision <N>' first."
  fi
  rb "   New segments then go to the legacy IdealState and flat metadata; nothing moves yet. Do not edit"
  rb "   the table configs by hand: the setup job rewrites them on every upgrade."
  [ -z "$modes" ] || rb "   Tables in mode chunked now (step 1 is all they need): $modes"
  rb ""
  rb "2. Wait one flush interval (realtime.segment.flush.threshold.time of each realtime table), or"
  rb "   force-commit each realtime table, so that the consuming segments in the hot chunk commit:"
  rb "       kubectl -n $ns exec <controller pod> -- curl -s -X POST 'http://localhost:9000/tables/<table>/forceCommit'"
  rb ""
  rb "3. One table at a time, for every table listed below, repeat"
  rb "       kubectl -n $ns exec <controller pod> -- curl -s -X POST \\"
  rb "         'http://localhost:9000/tables/<table>/segmentLayout/migrate?direction=toLegacy'"
  rb "   until its answer has remaining, consuming and inBoth all 0 and metadataDone true, and then"
  rb "       kubectl -n $ns exec <controller pod> -- curl -s 'http://localhost:9000/tables/<table>/segmentLayout'"
  rb "   lists only the table's own resource (no <table>__<n>). The last call deletes the emptied chunks."
  rb "   - 409 about the mode: step 1 is not in effect yet (wait 10 seconds, check the upgrade ran)."
  rb "   - 409 about pending messages: wait for the servers to work through them, then call again."
  rb "   - 409 about room: add &maxLegacySegments=<n> (default 100000) to the call."
  rb "   - notServed above 0 keeps remaining above 0: fix those segments (notServedSample: bring their"
  rb "     servers back, reset them or rebalance the table), then call again. numStuck: reset the"
  rb "     segments named in stuck, or fix their servers, then call again."
  rb "   A table too big for one IdealState znode cannot be moved back: lower its retention first (or keep"
  rb "   it on the current version)."
  rb "   A table whose SEGMENTS_BUCKETED record stays mixed or bucketed although its migrate calls report"
  rb "   nothing left (a record left by an earlier table of the same name, which toLegacy leaves alone):"
  rb "   remove it with CleanupFlatSegmentMetadata for that table, the cleanup helper of OFFLINE below,"
  rb "   with the cluster up:"
  rb "       cleanup ',\"-tables\",\"<table>\",\"-dryRun\"'; cleanup ',\"-tables\",\"<table>\"'"
  if [ -n "$migrate" ]; then
    rb "   Tables (<controller pod> <table>):"
    while read -r pod t; do rb "       $pod $t"; done <<< "$migrate"
  else
    rb "   Tables: none found with chunks or with segment metadata in buckets."
  fi
  rb ""
  rb "4. Check again: run the command of step 5. It reads the whole cluster first and stops, changing"
  rb "   nothing, while anything is left. A chunk's ExternalView, CurrentState or pending message left"
  rb "   after its IdealState is gone means its servers are still dropping it: wait and re-run. One on a"
  rb "   server that is down stays until it starts: start it on the current image first."
  [ -z "$leftovers" ] || rb "   Seen now: $leftovers"
  rb ""
  if [ "$SEGMENT_LAYOUT_OP" = rollback ]; then
    rb "5. Roll back to the revision of the old version, BY NUMBER:"
    rb "       $SEGMENT_LAYOUT_RERUN"
    rb "   Step 1 added a helm revision (the version installed now, with mode legacy), so a bare"
    rb "   'rollback' now picks that revision, which goes nowhere. This run's target was"
    rb "   $SEGMENT_LAYOUT_TO; to list the revisions and their charts:"
    rb "       helm history $RELEASE -n $ns"
  else
    rb "5. Re-run this upgrade (its target is a chart version, which step 1 does not change):"
    rb "       $SEGMENT_LAYOUT_RERUN"
  fi
  rb "   Before rolling back while a table was mixed or bucketed: make sure the target's controller config"
  rb "   does not set controller.retentionManager.untrackedSegmentDeletionEnabled=true (off by default)."
  rb ""
  rb "OFFLINE (worst case: the migrate API cannot run, or the old image is already deployed; not for a"
  rb "table too big for one IdealState znode). pinot-admin runs in a pod with the image WITH chunks"
  rb "(the current pinot image, or the new tag from helm history if the old one is already deployed):"
  rb "       NS=$ns"
  rb "       CTRL=<controller StatefulSet: one of the above>; repeat a-d for each"
  rb "       C='{.spec.template.spec.containers[?(@.name==\"controller\")]'"
  rb "       IMAGE=\$(kubectl -n \$NS get sts \$CTRL -o jsonpath=\"\$C.image}\")   # must be an image with chunks"
  rb "       PULL=\$(kubectl -n \$NS get sts \$CTRL -o jsonpath='{.spec.template.spec.imagePullSecrets}')"
  rb "       SA=\$(kubectl -n \$NS get sts \$CTRL -o jsonpath='{.spec.template.spec.serviceAccountName}')"
  rb "       kubectl -n \$NS get cm \$CTRL-config -o jsonpath='{.data.pinot-controller\\.conf}' \\"
  rb "         | grep -E '^controller\\.(zk\\.str|helix\\.cluster\\.name)='"
  rb "       kubectl -n \$NS get sts \$CTRL -o jsonpath=\"\$C.env[?(@.name==\\\"JAVA_OPTS\\\")].value}\" \\"
  rb "         | grep -oE -- '-D(jute\\.maxbuffer|zk\\.serializer\\.znrecord\\.write\\.size\\.limit\\.bytes)=[0-9]+'"
  rb "       ZK=<controller.zk.str>; CLUSTER=<controller.helix.cluster.name>"
  rb "       OPTS=\"-Xmx4G -Dpinot.admin.system.exit=true <the -D options above>\""
  rb "       collapse() {  # \$1: extra args, e.g. ',\"-dryRun\"'"
  rb "         kubectl -n \$NS run pinot-collapse --rm -i --restart=Never --image=\"\$IMAGE\" --overrides=\"{\\\"spec\\\":{"
  rb "           \\\"serviceAccountName\\\":\\\"\$SA\\\",\\\"imagePullSecrets\\\":\${PULL:-[]},\\\"containers\\\":[{\\\"name\\\":\\\"pinot-collapse\\\","
  rb "           \\\"image\\\":\\\"\$IMAGE\\\",\\\"env\\\":[{\\\"name\\\":\\\"JAVA_OPTS\\\",\\\"value\\\":\\\"\$OPTS\\\"}],"
  rb "           \\\"args\\\":[\\\"CollapseSegmentChunks\\\",\\\"-zkAddress\\\",\\\"\$ZK\\\",\\\"-clusterName\\\",\\\"\$CLUSTER\\\"\$1]}]}}\""
  rb "       }"
  rb "       cleanup() {  # \$1: extra args, e.g. ',\"-dryRun\"' or ',\"-tables\",\"t1_REALTIME,t2_REALTIME\"'"
  rb "         kubectl -n \$NS run pinot-cleanup --rm -i --restart=Never --image=\"\$IMAGE\" --overrides=\"{\\\"spec\\\":{"
  rb "           \\\"serviceAccountName\\\":\\\"\$SA\\\",\\\"imagePullSecrets\\\":\${PULL:-[]},"
  rb "           \\\"volumes\\\":[{\\\"name\\\":\\\"config\\\",\\\"configMap\\\":{\\\"name\\\":\\\"\$CTRL-config\\\"}}],"
  rb "           \\\"containers\\\":[{\\\"name\\\":\\\"pinot-cleanup\\\",\\\"image\\\":\\\"\$IMAGE\\\","
  rb "           \\\"env\\\":[{\\\"name\\\":\\\"JAVA_OPTS\\\",\\\"value\\\":\\\"\$OPTS\\\"}],"
  rb "           \\\"volumeMounts\\\":[{\\\"name\\\":\\\"config\\\",\\\"mountPath\\\":\\\"/var/pinot/controller/config\\\"}],"
  rb "           \\\"args\\\":[\\\"CleanupFlatSegmentMetadata\\\",\\\"-zkAddress\\\",\\\"\$ZK\\\",\\\"-clusterName\\\",\\\"\$CLUSTER\\\","
  rb "           \\\"-controllerConfig\\\",\\\"/var/pinot/controller/config/pinot-controller.conf\\\"\$1]}]}}\""
  rb "       }"
  rb "a. While pinot still runs the image with chunks, remove the leftover flat metadata (it refuses while"
  rb "   a controller of an older image is live: then skip to b and run it in d):"
  rb "       cleanup ',\"-dryRun\"'     # review what it would delete, table by table"
  rb "       cleanup ''               # for real; re-run while it reports anything left"
  rb "b. Scale every pinot StatefulSet of the release to 0 (controller, broker, servers, minion; note"
  rb "   their replicas), keep ZooKeeper running, and wait until the pods are gone:"
  rb "       kubectl -n \$NS scale sts <name> --replicas=0"
  rb "c. Collapse the chunks and the bucketed metadata into the legacy layout:"
  rb "       collapse ',\"-dryRun\"'    # review: segments per resource, merged count, znodes"
  rb "       collapse ''              # for real; exit code 0 when every table is done, re-run if not"
  rb "d. Only for tables the collapse names (a record 'left in place for CleanupFlatSegmentMetadata', or a"
  rb "   table refused for unserved flat leftovers, then run the collapse again):"
  rb "       cleanup ',\"-tables\",\"<t1>,<t2>\",\"-dryRun\"'; cleanup ',\"-tables\",\"<t1>,<t2>\"'"
  rb "e. With every pinot instance still down, check ZooKeeper itself (zkCli in a ZooKeeper pod: the"
  rb "   same reads as this script's check, without the controllers; a JVM per read, minutes on a large"
  rb "   cluster):"
  rb "       $0 zk-check -n $ns -r $RELEASE"
  rb "   Go on ONLY if it ends with 'OK: nothing names a chunk and no metadata is in buckets'. A listed"
  rb "   line is what is left (re-run c/d); any other end is a read that failed (fix it, run it again)."
  if [ "$SEGMENT_LAYOUT_OP" = rollback ]; then
    rb "f. Roll back by revision number, skipping this script's check (the controllers are down, so it"
    rb "   cannot run; zk-check above is that check; the rollback brings the replicas back):"
    rb "       $0 rollback <revision of the old version> --skip-segment-layout-check [your usual options]"
  else
    rb "f. Re-run this upgrade with --skip-segment-layout-check (the controllers are down, so the check"
    rb "   cannot run; zk-check above is that check; the upgrade brings the replicas back)."
  fi
  rb ""
  rb "More detail: docs/segment-chunks-design.md, 'Upgrade and rollback', in the pinot repo (ask Kloudfuse)."
}

# Reads znodes through the controller's /zk API, ZK_BATCH per 'kubectl exec'
# (curl inside the controller pod, like pinot_api). <requests> holds one API
# path per line (/zk/ls?path=<url-encoded>). For request i (from 1) it
# writes <dir>/<i>.body, <i>.code (HTTP status) and <i>.rc (curl exit). A
# failed read ends its batch: later requests get no .rc, which
# zk_response reports. Fails, with the reason on stderr, if a batch's
# output is cut short or a file cannot be written. Runs where set -e may be
# off (segment_layout_scan), so every step that matters is checked.
zk_batch() { # <controller-pod> <requests> <dir>
  local pod="$1" reqs="$2" dir="$3" total base=0 n
  total="$(wc -l < "$reqs" | tr -d ' ')" && [ -n "$total" ] || { echo "cannot read $reqs" >&2; return 1; }
  mkdir -p "$dir" || { echo "cannot create $dir" >&2; return 1; }
  while [ "$base" -lt "$total" ]; do
    n=$((total - base)); [ "$n" -le "$ZK_BATCH" ] || n="$ZK_BATCH"
    [ "$total" -le "$ZK_BATCH" ] || info "$pod: reading znodes $((base + 1))-$((base + n)) of $total"
    sed -n "$((base + 1)),$((base + n))p" "$reqs" > "$dir/batch.req" \
      || { echo "cannot write $dir/batch.req" >&2; return 1; }
    # shellcheck disable=SC2016
    kubectl -n "$NAMESPACE" exec -i --request-timeout="$((n * ZK_READ_TIMEOUT + 30))s" "$pod" -- \
        env T="$ZK_READ_TIMEOUT" bash -c "$POD_CURL_SH"'
      n=0
      while IFS= read -r req; do
        n=$((n + 1))
        echo "KFUSE_ZK_REQ $n"
        curl -s --max-time "$T" -w "\nKFUSE_ZK_HTTP %{http_code}\n" "http://localhost:9000$req"
        rc=$?
        printf "\nKFUSE_ZK_RC %s\n" "$rc"
        [ "$rc" -eq 0 ] || break
      done
      echo "KFUSE_ZK_DONE $n"' < "$dir/batch.req" > "$dir/batch.out" 2>"$dir/batch.err" || {
      echo "kubectl exec failed: $(tail -1 "$dir/batch.err" 2>/dev/null)" >&2
      return 1
    }
    # Split into per-request files. The body is every line between the
    # request marker and its HTTP marker; curl's -w adds the newline before
    # that marker, so an empty body is a single empty line. awk fails on a
    # file it cannot write.
    awk -v base="$base" -v dir="$dir" '
      /^KFUSE_ZK_REQ [0-9]+$/ { if (f != "") close(f); i = base + $2; f = dir "/" i ".body"; printf "" > f; inb = 1; next }
      /^KFUSE_ZK_HTTP [0-9]+$/ && inb { close(f); f = ""; inb = 0; print $2 > (dir "/" i ".code"); close(dir "/" i ".code"); next }
      /^KFUSE_ZK_RC [0-9]+$/ && i { if (f != "") { close(f); f = "" }; inb = 0; print $2 > (dir "/" i ".rc"); close(dir "/" i ".rc"); next }
      /^KFUSE_ZK_DONE [0-9]+$/ { done = 1; next }
      inb { print > f }
      END { exit done ? 0 : 1 }' "$dir/batch.out" || {
      echo "output cut short or not saved (no end marker after $(grep -c '^KFUSE_ZK_RC ' "$dir/batch.out") read(s))" >&2
      return 1
    }
    base=$((base + n))
  done
}

# Checks response <i> of a zk_batch: an HTTP 200 whose body is exactly one
# JSON value passing the jq test <schema>; prints the jq filter <extract> of
# it. With gone_ok, the controller's explicit "does not exist"/"not found"
# 404 for the znode prints nothing. Anything else (a curl error or timeout,
# any other status, an empty, truncated or non-JSON body) fails, with the
# reason on stderr.
zk_response() { # <dir> <i> <znode> <schema> <extract> [gone_ok]
  local dir="$1" i="$2" what="$3" code="" rc="" snippet
  [ -f "$dir/$i.rc" ] && rc="$(cat "$dir/$i.rc")"
  [ -f "$dir/$i.code" ] && code="$(cat "$dir/$i.code")"
  snippet="$(head -c 200 "$dir/$i.body" 2>/dev/null | tr -d '\n' || true)"
  if [ -z "$rc" ]; then
    echo "$what: not read (an earlier read in its batch failed)" >&2; return 1
  elif [ "$rc" != 0 ]; then
    echo "$what: curl exit $rc$([ "$rc" = 28 ] && echo ' (timed out)')" >&2; return 1
  fi
  case "$code" in
    200) ;;
    404)
      if [ "${6:-}" = gone_ok ] \
         && jq -se 'length == 1 and (.[0] | type == "object" and .code == 404
                    and (.error | type == "string" and test("does not exist|not found")))' \
              "$dir/$i.body" >/dev/null 2>&1; then
        return 0
      fi
      echo "$what: HTTP 404: $snippet" >&2; return 1 ;;
    *) echo "$what: HTTP ${code:-none}: $snippet" >&2; return 1 ;;
  esac
  # -s: an empty body is [] (length 0), not a pass; truncated JSON fails to parse.
  if ! jq -se "length == 1 and (.[0] | $4)" "$dir/$i.body" >/dev/null 2>&1; then
    echo "$what: not the JSON expected: ${snippet:-<empty body>}" >&2; return 1
  fi
  jq -r "$5" "$dir/$i.body"
}

# Turns raw znode paths (stdin, one per line) into /zk/<endpoint> requests.
zk_requests() { # <endpoint: ls|get|getChildren>
  jq -Rr --arg e "$1" '"/zk/\($e)?path=" + (. | @uri)'
}

# Reads one pinot cluster's ZooKeeper through <controller-pod> and appends
# "<pod> <kind> <where> <name>" to <found-file> for every chunk resource
# named in IDEALSTATES / EXTERNALVIEW (where "-"), an instance's
# CURRENTSTATES / MESSAGES (where = instance), every SEGMENTS_BUCKETED
# record whose state is mixed, bucketed, unknown or missing (where = its
# state; flat and deleted pass), and every table whose config
# (PROPERTYSTORE/CONFIGS/TABLE) says segmentLayout.mode chunked (kind MODE;
# a config without the key is legacy, as pinot reads it). Fails, with the
# reason on stderr, unless every read succeeded and parsed as expected; a
# 404 is accepted only below an instance (dropped since it was listed, or a
# session ended), for a bucketed record or a table config (deleted since
# listed), and for SEGMENTS_BUCKETED and CONFIGS/TABLE themselves (none).
# It is called as 'segment_layout_scan ... || rc=$?', where bash turns
# set -e off for the whole call, so every write and read that matters ends
# in '|| exit 1'.
segment_layout_scan() ( # <controller-pod> <found-file>
  set -euo pipefail
  pod="$1"; found="$2"; dir="$WORKDIR/seglayout.$pod"
  if ! { rm -rf "$dir" && mkdir -p "$dir"; }; then echo "cannot create $dir" >&2; exit 1; fi
  out="$(pinot_api "$pod" GET /cluster/info 2>/dev/null)" \
    || { echo "cannot read /cluster/info" >&2; exit 1; }
  c="$(printf '%s' "$out" | jq -er '.clusterName | select(type == "string" and test("^[A-Za-z0-9_.-]+$"))' 2>/dev/null)" \
    || { echo "/cluster/info has no valid clusterName: $(printf '%s' "$out" | head -c 200)" >&2; exit 1; }
  # Appends "<pod> <kind> <where> <name>" for each chunk name on stdin.
  chunks() {
    { grep -E "$SEGMENT_CHUNK_RE" || true; } | awk -v p="$pod" -v k="$1" -v w="$2" 'NF { print p, k, w, $0 }' >> "$found" \
      || { echo "cannot write $found" >&2; return 1; }
  }
  # Appends one line to a file.
  put() { # <file> <line>
    printf '%s\n' "$2" >> "$1" || { echo "cannot write $1" >&2; return 1; }
  }

  info "$pod: cluster $c: listing IDEALSTATES, EXTERNALVIEW, INSTANCES, PROPERTYSTORE/SEGMENTS_BUCKETED, PROPERTYSTORE/CONFIGS/TABLE"
  printf '/%s/%s\n' "$c" IDEALSTATES "$c" EXTERNALVIEW "$c" INSTANCES "$c" PROPERTYSTORE/SEGMENTS_BUCKETED \
      "$c" PROPERTYSTORE/CONFIGS/TABLE \
    | zk_requests ls > "$dir/a.req" || { echo "cannot write $dir/a.req" >&2; exit 1; }
  zk_batch "$pod" "$dir/a.req" "$dir/a" || exit 1
  names="$(zk_response "$dir/a" 1 "/$c/IDEALSTATES" "$ZK_LS_SCHEMA" '.[]')" || exit 1
  printf '%s\n' "$names" | chunks IDEALSTATE - || exit 1
  names="$(zk_response "$dir/a" 2 "/$c/EXTERNALVIEW" "$ZK_LS_SCHEMA" '.[]')" || exit 1
  printf '%s\n' "$names" | chunks EXTERNALVIEW - || exit 1
  instances="$(zk_response "$dir/a" 3 "/$c/INSTANCES" "$ZK_LS_SCHEMA" '.[]')" || exit 1
  [ -n "$instances" ] || { echo "/$c/INSTANCES lists no instance" >&2; exit 1; }
  tables="$(zk_response "$dir/a" 4 "/$c/PROPERTYSTORE/SEGMENTS_BUCKETED" "$ZK_LS_SCHEMA" '.[]' gone_ok)" || exit 1
  configs="$(zk_response "$dir/a" 5 "/$c/PROPERTYSTORE/CONFIGS/TABLE" "$ZK_LS_SCHEMA" '.[]' gone_ok)" || exit 1

  # Batch b: per instance its CURRENTSTATES sessions and its MESSAGES (the
  # records, for RESOURCE_NAME); per bucketed table its record; per table
  # its config. meta.b says what request i is.
  if ! { : > "$dir/b.paths" && : > "$dir/b.meta"; }; then echo "cannot write $dir/b.paths" >&2; exit 1; fi
  for i in $instances; do
    put "$dir/b.paths" "ls /$c/INSTANCES/$i/CURRENTSTATES" && put "$dir/b.meta" "sessions $i" || exit 1
    put "$dir/b.paths" "getChildren /$c/INSTANCES/$i/MESSAGES" && put "$dir/b.meta" "messages $i" || exit 1
  done
  for t in $tables; do
    put "$dir/b.paths" "get /$c/PROPERTYSTORE/SEGMENTS_BUCKETED/$t" && put "$dir/b.meta" "record $t" || exit 1
  done
  for t in $configs; do
    put "$dir/b.paths" "get /$c/PROPERTYSTORE/CONFIGS/TABLE/$t" && put "$dir/b.meta" "config $t" || exit 1
  done
  jq -Rr 'capture("^(?<e>[^ ]+) (?<p>.*)$") | "/zk/\(.e)?path=" + (.p | @uri)' "$dir/b.paths" > "$dir/b.req" \
    || { echo "cannot write $dir/b.req" >&2; exit 1; }
  info "$pod: $(echo "$instances" | wc -l | tr -d ' ') instance(s): reading their CURRENTSTATES and MESSAGES; $(echo "$tables" | grep -c . || true) SEGMENTS_BUCKETED record(s); $(echo "$configs" | grep -c . || true) table config(s)"
  zk_batch "$pod" "$dir/b.req" "$dir/b" || exit 1
  : > "$dir/c.paths" || { echo "cannot write $dir/c.paths" >&2; exit 1; }
  n=0
  while read -r kind x; do
    n=$((n + 1))
    case "$kind" in
      sessions)
        sessions="$(zk_response "$dir/b" "$n" "/$c/INSTANCES/$x/CURRENTSTATES" "$ZK_LS_SCHEMA" '.[]' gone_ok)" || exit 1
        for s in $sessions; do
          put "$dir/c.paths" "/$c/INSTANCES/$x/CURRENTSTATES/$s" || exit 1
        done ;;
      messages)
        names="$(zk_response "$dir/b" "$n" "/$c/INSTANCES/$x/MESSAGES" \
          'type == "array" and all(.[]; type == "object" and ((.simpleFields // {}) | type == "object"))' \
          '.[] | ((.simpleFields // {}).RESOURCE_NAME // .RESOURCE_NAME // empty) | tostring' gone_ok)" || exit 1
        printf '%s\n' "$names" | chunks MESSAGE "$x" || exit 1 ;;
      record)
        # flat and deleted (a tombstone) hold no metadata in buckets. mixed,
        # bucketed, a state this script does not know, and a record without
        # one block. Empty: the record is gone (404).
        state="$(zk_response "$dir/b" "$n" "/$c/PROPERTYSTORE/SEGMENTS_BUCKETED/$x" \
          'type == "object" and (.simpleFields | type == "object")' \
          '.simpleFields["segmentMetadata.state"] | if . == null then "missing" elif type == "string" and test("^[a-z]+$") then . else "unknown" end' gone_ok)" || exit 1
        case "$state" in
          ''|flat|deleted) ;;
          *) put "$found" "$pod SEGMENTS_BUCKETED $state $x" || exit 1 ;;
        esac ;;
      config)
        # The table config's custom configs (simpleFields.metadata, a JSON
        # string): segmentLayout.mode, trimmed and lower-cased as pinot reads
        # it. Missing (or no custom configs): legacy. Empty: the config is
        # gone (404).
        mode="$(zk_response "$dir/b" "$n" "/$c/PROPERTYSTORE/CONFIGS/TABLE/$x" \
          'type == "object" and (.simpleFields | type == "object")
           and ((.simpleFields.metadata // null) | . == null
                or (type == "string" and (try (fromjson | type == "object" and ((.customConfigs // {}) | type == "object")) catch false)))' \
          '(.simpleFields.metadata // "{}" | fromjson | (.customConfigs // {})["segmentLayout.mode"])
           | if . == null then "legacy" elif type == "string" then (gsub("^\\s+|\\s+$"; "") | ascii_downcase) else "other" end' gone_ok)" || exit 1
        [ "$mode" != chunked ] || put "$found" "$pod MODE chunked $x" || exit 1 ;;
    esac
  done < "$dir/b.meta"

  if [ -s "$dir/c.paths" ]; then
    info "$pod: reading $(wc -l < "$dir/c.paths" | tr -d ' ') CURRENTSTATES session(s)"
    zk_requests ls < "$dir/c.paths" > "$dir/c.req" || { echo "cannot write $dir/c.req" >&2; exit 1; }
    zk_batch "$pod" "$dir/c.req" "$dir/c" || exit 1
    n=0
    while read -r p; do
      n=$((n + 1))
      names="$(zk_response "$dir/c" "$n" "$p" "$ZK_LS_SCHEMA" '.[]' gone_ok)" || exit 1
      x="${p#/"$c"/INSTANCES/}"; x="${x%%/*}"
      printf '%s\n' "$names" | chunks CURRENTSTATE "$x" || exit 1
    done < "$dir/c.paths"
  fi
)

# True when this run changes nothing for pinot: every replica of every
# pinot StatefulSet has its pod (<sts>-0 .. <sts>-<replicas-1>), and every
# pinot pod's main container already runs the image the target manifest
# (split into <dir>) gives its StatefulSet, with the same pinot
# StatefulSets on both sides and no image unknown. The pinot that runs
# then is the pinot that will run, whatever ZooKeeper holds: refusing
# cannot protect it, and would refuse the way back to what runs (an upgrade
# stopped after setup-pinot set mode chunked, before any pinot restart).
pinot_runs_target() { # <split-manifest-dir>
  pinot_live_images >/dev/null || return 1
  manifest_pinot_images "$1" "$WORKDIR/img-same.list" >/dev/null || return 1
  [ -s "$WORKDIR/img-same.list" ] && [ -s "$WORKDIR/run-pods.list" ] || return 1
  jq -r --arg rel "$RELEASE" '(.items // [])[] | select(.kind == "StatefulSet" or .kind == null)
      | "\(.metadata.name) \(.spec.replicas // 1)"' "$WORKDIR/img-live.json" > "$WORKDIR/img-replicas.list" 2>/dev/null \
    || return 1
  awk 'FILENAME == ARGV[1] { live[$1] = 1; next }
       FILENAME == ARGV[2] { tgt[$1] = $2; if ($2 == "?") bad = 1; next }
       FILENAME == ARGV[3] { if ($1 in live) want[$1] = $2; next }
       { if (!($1 in tgt) || $3 == "?" || $3 != tgt[$1]) bad = 1; have[$2] = 1 }
       END {
         for (s in live) if (!(s in tgt)) bad = 1
         for (s in tgt) if (!(s in live)) bad = 1
         for (s in want) for (i = 0; i < want[s]; i++) if (!((s "-" i) in have)) bad = 1
         exit bad
       }' "$WORKDIR/img-live.list" "$WORKDIR/img-same.list" "$WORKDIR/img-replicas.list" "$WORKDIR/run-pods.list"
}

# Whether the pinot that this rollback, upgrade or restart leaves running may
# be older than <min-version> (segment_layout_check: SEGMENT_LAYOUT_VERSION,
# pack_census_check: PACK_VERSION), from the target chart version and the
# pinot images. Sets
#   PTR_RESULT    none: no check (PTR_MSG says why, for an info line)
#                 on_target: every pinot pod already runs the target's pinot
#                 image, of a version below <min-version> or unknown
#                 (PTR_MSG: what runs)
#                 check: check first (PTR_MSG: why)
#   PTR_BY_IMAGE  true when it is checked only because the target's values
#                 pin a pinot image that differs from what runs
# The rules are segment_layout_check's (below). <reads> names what a pinot
# of <min-version> reads ("the 4.4.1 layout"), <prefix> starts its info
# lines ("segment layout"), <from-label> is the installed version.
PTR_RESULT="" PTR_MSG="" PTR_BY_IMAGE=false
pinot_target_reason() { # <op> <to-version|""> <to-label> <target-dir> <target-rev|""> <min-version> <reads> <prefix> <from-label>
  local op="$1" to="$2" label="$3" dir="$4" rev="$5" min="$6" reads="$7" prefix="$8" from="$9" changes overrides="" orc=0
  PTR_RESULT=check PTR_MSG="" PTR_BY_IMAGE=false
  if [ "$op" != restart ] && pinot_runs_target "$dir"; then
    local running
    running="$(awk '{ n[$3]++ } END { for (i in n) printf "%s%s (%d pod(s))", (c++ ? "; " : ""), i, n[i] }' "$WORKDIR/run-pods.list")"
    if version_known "$to" && ! version_lt "$to" "$min"; then
      PTR_RESULT=none PTR_MSG="every pinot pod already runs the target's pinot image and every replica is up ($running) -- nothing changes for pinot, no check and no re-check"
      return 0
    fi
    PTR_RESULT=on_target PTR_MSG="$running"
    return 0
  fi
  # The installed version does not matter for a target below <min-version>
  # (or one that cannot be ordered): an interrupted rollback leaves
  # kfuse-version at the old version while the newer pinot still runs, and
  # an older chart can carry a newer pinot image.
  if ! version_known "$to"; then
    PTR_MSG="the target ($label) is not a version x.y.z, so its pinot may be older than $min"
  elif version_lt "$to" "$min"; then
    PTR_MSG="the target $to is below $min"
  elif [ "$op" = restart ]; then
    # What a restart brings is the live specs, not helm's record of them:
    # pinot_restart_may_downgrade has found that they are not (or cannot be
    # told to be) a >= <min-version> chart's own image, so compare them.
    PTR_MSG="the pinot pods do not run their StatefulSets' image, and the StatefulSets do not have the own pinot image of a $min+ chart (or it cannot be told): $(pinot_image_changes "$dir" | head -5 | paste -sd ';' - | sed 's/;/; /g')"
  else
    if [ "$op" = upgrade ]; then overrides="$(user_pinot_image_values)" || orc=$?
    else overrides="$(revision_pinot_image_values "$rev")" || orc=$?
    fi
    if [ "$orc" -eq 0 ] && [ -z "$overrides" ]; then
      PTR_RESULT=none PTR_MSG="the target is a $to chart on its own pinot image, which reads $reads -- no check needed"
      return 0
    fi
    info "$prefix: the target's values set the pinot image (${overrides:-the values could not be read}) -- comparing it with what runs"
    changes="$(pinot_image_changes "$dir")"
    if [ -n "$changes" ]; then
      PTR_MSG="the target's pinot image is set by its values and differs from what runs, and which pinot an image tag holds cannot be told from it: $(printf '%s\n' "$changes" | head -5 | paste -sd ';' - | sed 's/;/; /g')"
      PTR_BY_IMAGE=true
    fi
  fi
  if [ -z "$PTR_MSG" ]; then
    PTR_RESULT=none PTR_MSG="$from -> $label keeps the pinot image that runs now -- no check needed"
  fi
}

# Decides whether this rollback, upgrade or restart can leave pinot running
# an image that cannot read the 4.4.1 segment layout and, if so, checks
# ZooKeeper through every pinot controller of the release and dies -- before
# anything is changed -- while it finds the layout (segment_layout_scan), and
# when it cannot complete the check: only a full, clean read passes. It
# checks when
#   - the target chart is below SEGMENT_LAYOUT_VERSION, or of a version it
#     cannot order (main, v4.4.0, empty), whatever the installed version
#     says (an interrupted rollback, a < 4.4.1 chart with a 4.4.1 pinot);
#   - otherwise (a >= 4.4.1 chart, whose own pinot image reads the layout:
#     that is what the release ships), when the target's values set the
#     pinot image (an image they pin can be older) and that image differs
#     from what runs: the StatefulSet specs or any running pinot pod
#     (pinot_image_changes). Values that cannot be read count as setting it.
# A fresh install has nothing to check. <target-dir> holds the target
# manifest, split (split_manifest); <target-rev> is the target revision
# (rollback, restart), whose values helm keeps. After a clean first check it
# arms the re-check before the first pinot pod deletion
# (SEGMENT_LAYOUT_CHECKED), unless a pinot that predates the layout still
# runs (pinot_running_state: RUN_PRE), which keeps pinot's upgrade gate
# closed: no chunk or bucket is created while it runs.
segment_layout_check() { # <install|upgrade|rollback|restart> <from-version|""> <to-version|""> <to-label> <target-dir> <rerun-command> [target-rev]
  local op="$1" from="$2" to="$3" label="$4" dir="$5" why=""
  [ "$op" != install ] || return 0
  SEGMENT_LAYOUT_OP="$op"; SEGMENT_LAYOUT_FROM="${from:-unknown version}"; SEGMENT_LAYOUT_TO="$label"
  SEGMENT_LAYOUT_RERUN="$6"
  sort -V </dev/null >/dev/null 2>&1 \
    || die "sort -V unavailable; cannot tell whether $SEGMENT_LAYOUT_FROM -> $label crosses $SEGMENT_LAYOUT_VERSION (use --skip-segment-layout-check to proceed without the segment layout check)"
  pinot_target_reason "$op" "$to" "$label" "$dir" "${7:-}" "$SEGMENT_LAYOUT_VERSION" \
    "the $SEGMENT_LAYOUT_VERSION layout" "segment layout" "$SEGMENT_LAYOUT_FROM"
  case "$PTR_RESULT" in
    none) info "segment layout: $PTR_MSG"; return 0 ;;
    on_target)
      # A < 4.4.1 (or unknown) pinot already runs. Mode chunked cannot start a
      # chunk while it does (pinot's upgrade gate), and the way back from an
      # upgrade stopped after setup-pinot set it must not be refused for it.
      # But chunks or bucketed metadata already there are segments that pinot
      # cannot read (pods recreated on the old image after a stopped
      # rollback): look for those, and say how to get forward.
      SEGMENT_LAYOUT_ON_TARGET=true
      log "Phase 0: every pinot pod already runs the target's pinot image ($PTR_MSG), which may be below $SEGMENT_LAYOUT_VERSION -- nothing changes for pinot, but check ZooKeeper for chunks and bucketed metadata it cannot read (mode chunked is ignored: no chunk starts while this pinot runs)"
      if [ "$SKIP_SEGMENT_LAYOUT_CHECK" = true ]; then
        warn "SKIPPED (--skip-segment-layout-check): chunk resources or mixed/bucketed segment metadata, if any, are segments this pinot does not see"
        return 0
      fi
      segment_layout_run first
      return 0 ;;
  esac
  why="$PTR_MSG"; SEGMENT_LAYOUT_BY_IMAGE="$PTR_BY_IMAGE"
  log "Phase 0: $why -- check ZooKeeper for the pinot $SEGMENT_LAYOUT_VERSION segment layout first"
  if [ "$SKIP_SEGMENT_LAYOUT_CHECK" = true ]; then
    warn "SKIPPED (--skip-segment-layout-check): if any table still has chunk resources, mixed/bucketed segment metadata or segmentLayout.mode chunked, a < $SEGMENT_LAYOUT_VERSION pinot will not see those segments"
    return 0
  fi
  segment_layout_run first
  [ "$op" != restart ] || return 0
  pinot_running_state
  if [ "$RUN_PRE" = true ]; then
    info "segment layout: a pinot pod runs the pinot of a < $SEGMENT_LAYOUT_VERSION chart ($RUN_DESC); while one does, pinot creates no chunk and no bucket, so no re-check before the pinot restarts"
    return 0
  fi
  SEGMENT_LAYOUT_CHECKED=true
}

# Again, just before the first pinot pod is deleted (after helm, the infra
# jobs, the restart prompt and the ZooKeeper and Kafka restarts): until then
# the controllers run the current image, and a commit can start a chunk.
# Only when segment_layout_check armed it. (A rollback that helm restarts by
# itself has no such point: its first check runs just before helm rollback.)
segment_layout_recheck() {
  [ "$SEGMENT_LAYOUT_CHECKED" = true ] || return 0
  log "Checking ZooKeeper again for the pinot $SEGMENT_LAYOUT_VERSION segment layout, just before the first pinot pod restarts"
  segment_layout_run before-restart
}

# The same for the pack census (pack_census_check armed it): until the
# controllers restart, a commit can still write a pack.
pack_census_recheck() {
  [ "$PACK_CENSUS_CHECKED" = true ] || return 0
  log "Checking pinot again for pack segments, just before the first pinot pod restarts"
  pack_census_run before-restart
}

# Set (to pinot_restart_recheck_hook) for a run that checked the layout or
# the pack census and restarts pods itself. restart_one_sts and restart_group call it once, just
# before the first pod of a pinot StatefulSet is deleted; a pinot
# StatefulSet with nothing to restart leaves it armed.
PRE_PINOT_RESTART_HOOK=""
pinot_restart_recheck_hook() {
  # A stop here is explained by segment_layout_state / pack_census_state,
  # not by the EXIT trap's "re-run the same upgrade" (which would restart
  # pinot).
  local phase="$RESTART_PHASE"
  RESTART_PHASE=false
  segment_layout_recheck
  pack_census_recheck
  RESTART_PHASE="$phase"
}
pre_pinot_restart() { # <class...> about to restart
  local c h
  [ -n "$PRE_PINOT_RESTART_HOOK" ] || return 0
  for c in "$@"; do
    case "$c" in
      pinot-*) h="$PRE_PINOT_RESTART_HOOK"; PRE_PINOT_RESTART_HOOK=""; "$h"; return 0 ;;
    esac
  done
}

# What the cluster is left with when the check stops the run (<stage>). The
# way back, from what the pinot pods run, is printed by
# pinot_running_advice.
segment_layout_state() { # <first|before-restart>
  case "$1" in
    first) echo "$SEGMENT_LAYOUT_OP not started: this run changed nothing" ;;
    before-restart) echo "$SEGMENT_LAYOUT_OP stopped before any pinot pod restarted: helm has already moved the release to $SEGMENT_LAYOUT_TO, and ZooKeeper and Kafka may have restarted onto it, while the pinot pods still run what they ran (see the warnings above for what that is and how to bring helm back to it, promptly); then follow the steps above and try again" ;;
  esac
}

# Seconds the scan waits, in all, between attempts after a failed read (not
# a finding) before giving up, by stage (the re-check runs right after the
# ZooKeeper and Kafka restarts), and its first wait (doubling, up to 60).
SEGMENT_LAYOUT_RETRY_FIRST="${SEGMENT_LAYOUT_RETRY_FIRST:-60}"
SEGMENT_LAYOUT_RETRY_RECHECK="${SEGMENT_LAYOUT_RETRY_RECHECK:-300}"
SEGMENT_LAYOUT_RETRY_DELAY="${SEGMENT_LAYOUT_RETRY_DELAY:-5}"

# The steps when pinot already runs a < 4.4.1 image and ZooKeeper holds
# the layout (found in <found-file>): the pinot that runs cannot serve those
# segments, so go forward to a pinot that reads them (the newest helm
# revision of a >= 4.4.1 chart on its own pinot image, if any), then follow
# the online steps of a refusal from there. Never a rollback to what runs:
# the check would refuse it again.
segment_layout_forward() { # <found-file>
  local revs r chart v ov fr="" fv=""
  revs="$(helm history "$RELEASE" -n "$NAMESPACE" -o json 2>/dev/null \
    | jq -r 'sort_by(.revision) | reverse | .[] | "\(.revision) \(.chart // "")"' 2>/dev/null)" || revs=""
  while read -r r chart; do
    [ -n "$r" ] || continue
    v="${chart#kfuse-}"
    if ! version_known "$v" || version_lt "$v" "$SEGMENT_LAYOUT_VERSION"; then continue; fi
    if ov="$(revision_pinot_image_values "$r")" && [ -z "$ov" ]; then fr="$r"; fv="$v"; break; fi
  done <<< "$revs"
  printf '\n' >&2
  rb "PINOT ALREADY RUNS AN IMAGE BELOW $SEGMENT_LAYOUT_VERSION, AND ZOOKEEPER HOLDS SEGMENTS IT CANNOT READ."
  rb "Those segments (chunk resources, bucketed metadata) are not served until a pinot that reads them runs."
  rb "Rolling back again changes nothing. Go forward first:"
  if [ -n "$fr" ]; then
    rb "1. Upgrade to a version with chunks, with segmentLayout.mode legacy in your values (see the online"
    rb "   steps of docs/segment-chunks-design.md, 'Rolling back (online)'), e.g. the chart of revision $fr:"
    rb "       $0 upgrade <values.yaml> $fv [your usual options]"
  else
    rb "1. Upgrade to a version with chunks ($SEGMENT_LAYOUT_VERSION or later, on its own pinot image), with"
    rb "   segmentLayout.mode legacy in your values ('helm history $RELEASE -n $NAMESPACE' lists the charts):"
    rb "       $0 upgrade <values.yaml> <a $SEGMENT_LAYOUT_VERSION+ version> [your usual options]"
  fi
  rb "2. Once every pinot pod runs it, move the tables back to the legacy layout (the migrate API's"
  rb "   toLegacy per table; re-run this command and its refusal lists them and the steps), then roll"
  rb "   back with: $SEGMENT_LAYOUT_RERUN"
  rb "More detail: docs/segment-chunks-design.md, 'Upgrade and rollback', in the pinot repo (ask Kloudfuse)."
}

# Scans every pinot cluster of the release (segment_layout_scan), retrying a
# scan whose reads fail for up to SEGMENT_LAYOUT_RETRY_* seconds (with
# backoff; what a failed scan found is dropped, so a finding is never lost
# or retried away: only a complete scan counts). Returns when nothing is
# found, else prints what was found, the runbook and the state of the pinot
# pods, and dies with what state the cluster is in (<stage>, see
# segment_layout_state).
segment_layout_run() { # <first|before-restart>
  local stage="$1" ctrls ctrl rc kind n ex what found="$WORKDIR/seglayout.found" budget waited delay
  local cannot="Fix the cause and re-run, or pass --skip-segment-layout-check if you have checked the layout yourself (see the steps a refusal prints)"
  # After helm, a skipped re-run would restart pinot onto the target's
  # image, which is not the one running: no skip there.
  [ "$stage" = first ] || cannot="Fix the cause, check the layout again (the steps a refusal prints), and do not restart pinot pods until it passes"
  discover_sts > "$WORKDIR/seglayout-sts.list" \
    || { warn "cannot list the StatefulSets"; pinot_running_advice; die "the segment layout check could not be completed -- $(segment_layout_state "$stage"). $cannot"; }
  ctrls="$(awk '$2 == "pinot-controller" { print $1 "-0" }' "$WORKDIR/seglayout-sts.list")"
  [ -n "$ctrls" ] || { warn "no pinot controller StatefulSet found for release '$RELEASE'"; pinot_running_advice; die "the segment layout check could not be completed -- $(segment_layout_state "$stage"). $cannot"; }
  : > "$found" || die "cannot write $found: the segment layout check could not be completed -- $(segment_layout_state "$stage")"
  # The budget counts the waits between attempts, not the reads: a scan of
  # a large cluster can take minutes by itself.
  if [ "$stage" = first ]; then budget="$SEGMENT_LAYOUT_RETRY_FIRST"; else budget="$SEGMENT_LAYOUT_RETRY_RECHECK"; fi
  waited=0
  for ctrl in $ctrls; do
    delay="$SEGMENT_LAYOUT_RETRY_DELAY"
    while :; do
      rc=0
      : > "$found.pod" || die "cannot write $found.pod: the segment layout check could not be completed -- $(segment_layout_state "$stage")"
      segment_layout_scan "$ctrl" "$found.pod" 2>"$WORKDIR/seglayout.err" || rc=$?
      [ "$rc" -ne 0 ] || break
      warn "$ctrl: $(tail -1 "$WORKDIR/seglayout.err" 2>/dev/null)"
      if [ "$((waited + delay))" -gt "$budget" ]; then
        pinot_running_advice
        die "the segment layout check could not be completed -- $(segment_layout_state "$stage"). $cannot"
      fi
      warn "$ctrl: the read failed -- reading again in ${delay}s"
      sleep "$delay"
      waited=$((waited + delay)); delay=$((delay * 2)); [ "$delay" -le 60 ] || delay=60
    done
    cat "$found.pod" >> "$found" || die "cannot write $found: the segment layout check could not be completed -- $(segment_layout_state "$stage")"
  done
  if [ "$SEGMENT_LAYOUT_ON_TARGET" = true ]; then
    if ! awk '$2 != "MODE"' "$found" > "$found.nomode" || ! mv "$found.nomode" "$found"; then
      die "cannot write $found: the segment layout check could not be completed -- $(segment_layout_state "$stage")"
    fi
    if [ ! -s "$found" ]; then
      info "no chunk resources and no mixed/bucketed segment metadata ($(echo "$ctrls" | wc -l | tr -d ' ') pinot cluster(s)); mode chunked ignored -- the pinot that runs reads everything"
      return 0
    fi
  fi
  if [ ! -s "$found" ]; then
    info "no chunk resources, no mixed/bucketed segment metadata, no table in mode chunked ($(echo "$ctrls" | wc -l | tr -d ' ') pinot cluster(s)) -- safe to go below $SEGMENT_LAYOUT_VERSION"
    return 0
  fi
  warn "ZooKeeper holds the pinot $SEGMENT_LAYOUT_VERSION segment layout, which a < $SEGMENT_LAYOUT_VERSION pinot cannot read:"
  for kind in IDEALSTATE EXTERNALVIEW CURRENTSTATE MESSAGE SEGMENTS_BUCKETED MODE; do
    n="$(awk -v k="$kind" '$2 == k' "$found" | wc -l | tr -d ' ')"
    [ "$n" -gt 0 ] || continue
    case "$kind" in
      IDEALSTATE)        what="chunk IdealState(s)" ;;
      EXTERNALVIEW)      what="chunk ExternalView(s)" ;;
      CURRENTSTATE)      what="instance CurrentState(s) of a chunk" ;;
      MESSAGE)           what="pending message(s) for a chunk" ;;
      SEGMENTS_BUCKETED) what="SEGMENTS_BUCKETED record(s) mixed, bucketed, or of missing/unknown state" ;;
      MODE)              what="table(s) with segmentLayout.mode chunked (a commit can start a chunk)" ;;
    esac
    ex="$(awk -v k="$kind" '$2 == k { print $4 ($3 == "-" ? "" : " (" $3 ")") " on " $1 }' "$found" \
      | sort -u | head -5 | paste -sd ';' - | sed 's/;/; /g')"
    warn "  $n $what, e.g. $ex"
  done
  pinot_running_state
  if [ "$SEGMENT_LAYOUT_ON_TARGET" = true ]; then
    segment_layout_forward "$found"
    die "$SEGMENT_LAYOUT_OP refused: every pinot pod already runs the target's image, which cannot read the $SEGMENT_LAYOUT_VERSION segment layout that ZooKeeper holds (see above): those segments are not served now. The way out is forward, not back: see the steps above. $(segment_layout_state "$stage")"
  fi
  segment_layout_runbook "$found"
  [ "$SEGMENT_LAYOUT_BY_IMAGE" = false ] || [ "$stage" != first ] \
    || warn "this was checked only because the target's values pin a pinot image: if you know that image reads the $SEGMENT_LAYOUT_VERSION layout (a pinot of kfuse $SEGMENT_LAYOUT_VERSION or later), --skip-segment-layout-check is safe"
  pinot_running_advice
  if [ "$stage" = first ]; then
    die "$SEGMENT_LAYOUT_OP refused: the pinot $SEGMENT_LAYOUT_VERSION segment layout is in ZooKeeper (see above) -- $(segment_layout_state "$stage"). --skip-segment-layout-check overrides (unsafe)"
  fi
  die "the pinot $SEGMENT_LAYOUT_VERSION segment layout is in ZooKeeper (see above) -- $(segment_layout_state "$stage")"
}

# ---------------------------------------------------------------------------
# Rollback: refuse while pinot holds pack segments (segment format v4)
# ---------------------------------------------------------------------------
# Pinot PACK_VERSION can write a segment as a pack (segment format v4: one
# range-readable object, segment.version v4 in its ZK metadata) instead of a
# tar; a pinot below it cannot download or load one, so a table with packs
# loses those segments on a rollback. Nothing writes a pack until the
# cluster's write gate is opened by hand (POST
# /cluster/segmentFormat/enableWrites, refused while any controller, server
# or minion is older) and a table's segmentFormat says packs. Before the
# first pack, pinot sets the cluster config key pinot.segmentFormat.v4.used
# (and again after each pack's ZK write); POST
# /cluster/segmentFormat/clearPackUsed removes it, refused (409) while
# writes are on or any table has packs or cannot be counted. The census (GET
# /cluster/segmentFormat/census) counts every table's tars and packs from
# their ZK metadata once that key is set. The way back is a reverse repack
# (pack to tar, lossless) on the pack release first.
#
# The check decides when to run like the segment layout check
# (pinot_target_reason, with PACK_VERSION), and reads every pinot cluster
# of the release through its controller's API:
#   - GET /cluster/segmentFormat: writeEnabled true blocks (a commit can
#     write a pack before the old controllers are up), except when every
#     pinot pod already runs the target (pinot_target_reason on_target);
#   - GET /cluster/segmentFormat/census: any table with packs, or with
#     segments of a format this pinot does not know, blocks; a census that
#     could not count a table ("complete": false) is a failed read. With no
#     pack left, a used key still set blocks too, until the refusal's
#     clearPackUsed step: the older pinot would go by it alone.
#   - A controller that predates the census (404 on /cluster/segmentFormat)
#     can count nothing: then the used key decides (GET /cluster/configs).
#     Not set: no pack was ever written, pass. Set: packs may be there that
#     this pinot cannot read, or the key was not cleared before the
#     rollback; refused, and the way out is forward (a pack release counts
#     them, and its refusal's steps clear the key).
# When every pinot pod already runs the target's image and its controller
# has the census, that pinot reads packs: pass. The re-check before the
# first pinot pod deletion always runs after a clean first check.
# TODO(objectstore-v4): set PACK_VERSION to the release that ships segment
# format v4 (the first chart whose pinot reads packs), the release after the
# segment chunks and buckets one (SEGMENT_LAYOUT_VERSION); not fixed yet.
PACK_VERSION="4.5.0"
PACK_USED_KEY="pinot.segmentFormat.v4.used"
PACK_CENSUS_TIMEOUT="${PACK_CENSUS_TIMEOUT:-600}" # the census reads every segment's ZK metadata
PACK_CENSUS_CHECKED=false # arms the re-check before the first pinot pod restarts
PACK_CENSUS_ON_TARGET=false
PACK_CENSUS_OP=""         # rollback | upgrade | restart
PACK_CENSUS_TO=""         # the target, as a label
PACK_CENSUS_RERUN=""      # the command that retries this run
PACK_CENSUS_BY_IMAGE=false

# Calls the controller API in <pod> (as pinot_api) and writes the body to
# <body-file>; prints the HTTP status. Fails, with the reason on stderr, when
# there is no HTTP answer (kubectl exec or curl failed, timed out, cut short).
pinot_api_http() { # <controller-pod> <GET|POST> <path> <max-seconds> <body-file>
  local t="$4" rc=0 code
  kubectl -n "$NAMESPACE" exec --request-timeout="$((t + 30))s" "$1" -- \
    bash -c "$POD_CURL_SH"'curl "$@"' _ -s --max-time "$t" -X "$2" -w '\nKFUSE_HTTP %{http_code}\n' \
    "http://localhost:9000$3" > "$5.raw" 2>"$5.err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "$3: no answer (exit $rc$([ "$rc" = 28 ] && echo ', timed out')): $(tail -1 "$5.err" 2>/dev/null)" >&2
    return 1
  fi
  code="$(tail -1 "$5.raw" | sed -n 's/^KFUSE_HTTP \([0-9][0-9][0-9]\)$/\1/p')"
  [ -n "$code" ] || { echo "$3: answer cut short (no status)" >&2; return 1; }
  sed '$d' "$5.raw" > "$5" || { echo "cannot write $5" >&2; return 1; }
  printf '%s\n' "$code"
}

# Reads one pinot cluster through <controller-pod> and appends to
# <found-file> "<pod> PACKS <table> <packs> <unknown>" for every table with
# packs or segments of an unknown format, "<pod> WRITES - - -" when pack
# writes are enabled (not on_target), "<pod> UNCLEARED - - -" when the
# census answers and the used key is still set (cleared by the runbook's
# clearPackUsed once no pack is left), and "<pod> USED - - -" when the
# controller predates the census while the used key is set. Fails, with the
# reason on stderr, unless every read answered as expected. Called as
# 'pack_census_scan ... || rc=$?' (set -e off there), so every step that
# matters ends in '|| exit 1'.
pack_census_scan() ( # <controller-pod> <found-file>
  set -euo pipefail
  pod="$1"; found="$2"; dir="$WORKDIR/packcensus.$pod"
  if ! { rm -rf "$dir" && mkdir -p "$dir"; }; then echo "cannot create $dir" >&2; exit 1; fi
  put() { printf '%s\n' "$1" >> "$found" || { echo "cannot write $found" >&2; return 1; }; }
  snippet() { head -c 200 "$1" 2>/dev/null | tr -d '\n' || true; }
  code="$(pinot_api_http "$pod" GET /cluster/segmentFormat 30 "$dir/gate.json")" || exit 1
  case "$code" in
    200) ;;
    404)
      # A pinot without packs: it cannot count them, but pinot sets the used
      # key before the first pack.
      code="$(pinot_api_http "$pod" GET /cluster/configs 30 "$dir/configs.json")" || exit 1
      [ "$code" = 200 ] || { echo "/cluster/configs: HTTP $code: $(snippet "$dir/configs.json")" >&2; exit 1; }
      # Only an absent key, false or "false" (any case) is false; true or
      # "true" (any case) is true. Anything else fails the read: pinot reads
      # the key with Boolean.parseBoolean, but a value this script does not
      # expect is not proof that no pack was written.
      used="$(jq -er --arg k "$PACK_USED_KEY" 'select(type == "object")
          | if has($k) | not then "false"
            elif (.[$k] | type) == "boolean" then (.[$k] | tostring)
            elif (.[$k] | type == "string" and (ascii_downcase == "true" or ascii_downcase == "false")) then (.[$k] | ascii_downcase)
            else "bad" end' "$dir/configs.json" 2>/dev/null)" \
        || { echo "/cluster/configs: not the JSON expected: $(snippet "$dir/configs.json")" >&2; exit 1; }
      [ "$used" != bad ] \
        || { echo "/cluster/configs: $PACK_USED_KEY is neither true nor false: $(jq -c --arg k "$PACK_USED_KEY" '.[$k]' "$dir/configs.json" | head -c 200)" >&2; exit 1; }
      if [ "$used" = true ]; then
        info "$pod: this controller predates the segment format census, and the cluster config says packs were written ($PACK_USED_KEY=true)"
        put "$pod USED - - -" || exit 1
      else
        info "$pod: this controller predates the segment format census, and no pack was ever written ($PACK_USED_KEY not set)"
      fi
      exit 0 ;;
    *) echo "/cluster/segmentFormat: HTTP $code: $(snippet "$dir/gate.json")" >&2; exit 1 ;;
  esac
  writes="$(jq -er 'select(type == "object" and (.writeEnabled | type == "boolean")) | .writeEnabled | tostring' "$dir/gate.json" 2>/dev/null)" \
    || { echo "/cluster/segmentFormat: not the JSON expected: $(snippet "$dir/gate.json")" >&2; exit 1; }
  if [ "$PACK_CENSUS_ON_TARGET" = true ]; then
    # The pinot that runs, and stays, has the census: it reads packs.
    info "$pod: the pinot that runs reads pack segments -- nothing to check"
    exit 0
  fi
  [ "$writes" != true ] || put "$pod WRITES - - -" || exit 1
  # The census, in a subshell of its own: with writes enabled the finding
  # above stands whatever it gives (a finding is never retried), and it only
  # adds the tables; with writes disabled its failure fails the read.
  rc=0
  (
    info "$pod: counting tar and pack segments (the census reads every segment's ZK metadata; up to ${PACK_CENSUS_TIMEOUT}s)"
    code="$(pinot_api_http "$pod" GET /cluster/segmentFormat/census "$PACK_CENSUS_TIMEOUT" "$dir/census.json")" || exit 1
    [ "$code" = 200 ] || { echo "/cluster/segmentFormat/census: HTTP $code: $(snippet "$dir/census.json")" >&2; exit 1; }
    # -s: an empty body is [] (length 0), not a pass; truncated JSON fails to parse.
    jq -se 'length == 1 and (.[0] | type == "object" and (.used | type == "boolean")
              and (.hasNonTar | type == "boolean") and (.complete | type == "boolean")
              and (.tables | type == "array" and all(.[]; type == "object" and (.table | type == "string"))))' \
        "$dir/census.json" >/dev/null 2>&1 \
      || { echo "/cluster/segmentFormat/census: not the JSON expected: $(snippet "$dir/census.json")" >&2; exit 1; }
    if ! jq -e '.complete' "$dir/census.json" >/dev/null; then
      echo "/cluster/segmentFormat/census could not count every table: $(jq -r '[.tables[] | select(has("error")) | "\(.table) (\(.error))"] | .[:5] | join("; ")' "$dir/census.json" | head -c 400)" >&2
      exit 1
    fi
    # Every table counted, whatever 'complete' says: a row with an error or
    # without both counts is a table that was not.
    bad="$(jq -r '[.tables[] | select(has("error") or (.packs | type != "number") or (.unknown | type != "number"))
                  | "\(.table)\(if has("error") then " (\(.error))" else " (no counts)" end)"] | .[:5] | join("; ")' \
      "$dir/census.json")" || { echo "cannot read $dir/census.json" >&2; exit 1; }
    [ -z "$bad" ] || { echo "/cluster/segmentFormat/census did not count: $(printf '%s' "$bad" | head -c 400)" >&2; exit 1; }
    jq -r --arg p "$pod" '.tables[] | select(.packs + .unknown > 0) | "\($p) PACKS \(.table) \(.packs) \(.unknown)"' \
      "$dir/census.json" > "$dir/packs.list" || { echo "cannot write $dir/packs.list" >&2; exit 1; }
    if jq -e '.hasNonTar' "$dir/census.json" >/dev/null && [ ! -s "$dir/packs.list" ]; then
      echo "/cluster/segmentFormat/census says hasNonTar but lists no table with packs" >&2; exit 1
    fi
    cat "$dir/packs.list" >> "$found" || { echo "cannot write $found" >&2; exit 1; }
    # No pack left but the record still set: the older pinot goes by the
    # record alone and would refuse every later check, so clear it first.
    if jq -e '.used' "$dir/census.json" >/dev/null; then put "$pod UNCLEARED - - -" || exit 1; fi
    info "$pod: $(jq -r '.tables | length' "$dir/census.json") table(s) counted$(jq -r 'if .used then "" else " (none read: no pack was ever written)" end' "$dir/census.json"); $(wc -l < "$dir/packs.list" | tr -d ' ') with packs; pack writes $([ "$writes" = true ] && echo enabled || echo disabled)"
  ) 2>"$dir/census.err" || rc=$?
  [ "$rc" -ne 0 ] || exit 0
  if [ "$writes" = true ]; then
    info "$pod: pack writes are enabled, which refuses by itself; the census could not list the tables ($(tail -1 "$dir/census.err" 2>/dev/null))"
    exit 0
  fi
  cat "$dir/census.err" >&2
  exit 1
)

# Decides, like segment_layout_check (pinot_target_reason with
# PACK_VERSION), whether this rollback, upgrade or restart can leave pinot
# running an image that cannot read pack segments and, if so, reads every
# pinot cluster's census and dies -- before anything changes -- while it
# finds packs (pack_census_scan) or cannot complete the read. After a clean
# first check it arms the re-check before the first pinot pod deletion
# (PACK_CENSUS_CHECKED); not for 'restart', which runs no helm.
pack_census_check() { # <install|upgrade|rollback|restart> <from-version|""> <to-version|""> <to-label> <target-dir> <rerun-command> [target-rev]
  local op="$1" from="$2" to="$3" label="$4" dir="$5"
  [ "$op" != install ] || return 0
  PACK_CENSUS_OP="$op"; PACK_CENSUS_TO="$label"; PACK_CENSUS_RERUN="$6"
  sort -V </dev/null >/dev/null 2>&1 \
    || die "sort -V unavailable; cannot tell whether ${from:-unknown version} -> $label crosses $PACK_VERSION (use --skip-pack-census-check to proceed without the pack census check)"
  pinot_target_reason "$op" "$to" "$label" "$dir" "${7:-}" "$PACK_VERSION" \
    "pack segments" "pack census" "${from:-unknown version}"
  case "$PTR_RESULT" in
    none) info "pack census: $PTR_MSG"; return 0 ;;
    on_target)
      # What runs stays: refusing protects nothing, unless packs are there
      # that it cannot read (pods recreated on an old image after a stopped
      # rollback). Pack writes enabled do not matter: an older pinot writes none.
      PACK_CENSUS_ON_TARGET=true
      log "Phase 0: every pinot pod already runs the target's pinot image ($PTR_MSG), which may be below $PACK_VERSION -- nothing changes for pinot, but check for pack segments it cannot read"
      if [ "$SKIP_PACK_CENSUS_CHECK" = true ]; then
        warn "SKIPPED (--skip-pack-census-check): pack segments, if any, are segments this pinot does not serve"
        return 0
      fi
      pack_census_run first
      return 0 ;;
  esac
  PACK_CENSUS_BY_IMAGE="$PTR_BY_IMAGE"
  log "Phase 0: $PTR_MSG -- check pinot for pack segments (segment format v4) first"
  if [ "$SKIP_PACK_CENSUS_CHECK" = true ]; then
    warn "SKIPPED (--skip-pack-census-check): if any table has pack segments, a < $PACK_VERSION pinot cannot load them"
    return 0
  fi
  pack_census_run first
  [ "$op" != restart ] || return 0
  PACK_CENSUS_CHECKED=true
}

# What the cluster is left with when the check stops the run (<stage>).
pack_census_state() { # <first|before-restart>
  case "$1" in
    first) echo "$PACK_CENSUS_OP not started: this run changed nothing" ;;
    before-restart) echo "$PACK_CENSUS_OP stopped before any pinot pod restarted: helm has already moved the release to $PACK_CENSUS_TO, and ZooKeeper and Kafka may have restarted onto it, while the pinot pods still run what they ran (see the warnings above for what that is and how to bring helm back to it, promptly); then follow the steps above and try again" ;;
  esac
}

# The steps that turn every pack back into a tar, for a refusal (lines of
# <found-file>, see pack_census_scan). Printed whole: customers cannot read
# the pinot repo. Mirrors docs/objectstore-pack-v4-design.md (Old tar and
# new pack segments together: Rollback, Downgrade; Phases) in it.
pack_census_runbook() { # <found-file>
  local f="$1" ns="$NAMESPACE" pods writes tables pod t n u raw type
  pods="$(awk '{ print $1 }' "$f" | sort -u | paste -sd ';' - | sed 's/;/, /g')"
  writes="$(awk '$2 == "WRITES" { print $1 }' "$f" | sort -u | paste -sd ';' - | sed 's/;/, /g')"
  tables="$(awk '$2 == "PACKS" { print $1, $3, $4, $5 }' "$f" | sort -u)"
  printf '\n' >&2
  rb "BEFORE ROLLING PINOT BACK BELOW $PACK_VERSION, TURN EVERY PACK SEGMENT BACK INTO A TAR."
  rb "Do it on the release installed now, with the cluster up: its pinot reads and writes both formats."
  rb "Pinot clusters with something to do (controller pods): $pods"
  rb ""
  rb "The calls below go to a controller's API; forward its port first, in another terminal, and keep it"
  rb "running (the pinot image has no curl):"
  rb "       kubectl -n $ns port-forward pod/<controller pod> 9000:9000"
  rb ""
  rb "1. Stop writing packs, on every pinot cluster listed${writes:+ (writes are enabled now on: $writes)}:"
  rb "       curl -s -X POST 'http://localhost:9000/cluster/segmentFormat/disableWrites'"
  rb "       curl -s 'http://localhost:9000/cluster/segmentFormat'        # writeEnabled: false"
  rb "   New segments are written as tars again; the packs stay, and are still read."
  rb ""
  rb "2. Move every stream back to Server disk in the Tiered Storage UI, and wait until no segment is in"
  rb "   Object store: a repack to tar skips those. Per table:"
  rb "       curl -s 'http://localhost:9000/segments/<table>/objectstoreStatus?type=<REALTIME|OFFLINE>'"
  rb ""
  rb "3. Repack each table listed below to tar:"
  rb "       curl -s -X POST 'http://localhost:9000/segments/<table>/repack?type=<REALTIME|OFFLINE>&direction=tar'"
  rb "   The table's lead controller starts RepackTasks on its runs, oldest segments first, at most the"
  rb "   stream's max_tasks at a time and none while the stream is paused (Tiered Storage). Its progress:"
  rb "       curl -s 'http://localhost:9000/segments/<table>/repack?type=<REALTIME|OFFLINE>'"
  rb "   A repack keeps each segment's CRC: nothing is lost. Segments of an unknown format were written by"
  rb "   a newer pinot than the one installed now, and a repack here cannot turn them back: ask Kloudfuse."
  if [ -n "$tables" ]; then
    rb "   Tables (<controller pod> <table> <type>: packs[, of an unknown format]):"
    while read -r pod t n u; do
      raw="${t%_*}"; type="${t##*_}"
      rb "       $pod $raw $type: $n$([ "$u" = 0 ] || echo ", $u unknown")"
    done <<< "$tables"
  else
    rb "   Tables: none found with packs (with pack writes off, only step 5 is left)."
  fi
  rb ""
  rb "4. Check: every table's packs and unknown are 0, and hasNonTar is false:"
  rb "       curl -s 'http://localhost:9000/cluster/segmentFormat/census'"
  rb ""
  rb "5. Clear pinot's record that packs were written ($PACK_USED_KEY), on every pinot"
  rb "   cluster listed: the older pinot cannot count packs, so it goes by that record alone:"
  rb "       curl -s -X POST 'http://localhost:9000/cluster/segmentFormat/clearPackUsed'"
  rb "   It answers 409 while pack writes are on (step 1), a table cannot be counted, or any table still"
  rb "   has packs or segments of an unknown format (steps 2-4): finish those and call it again."
  rb ""
  if [ "$PACK_CENSUS_OP" = rollback ]; then
    rb "6. Roll back again (it reads the census first and stops, changing nothing, while a pack is left):"
  else
    rb "6. Re-run this command (it reads the census first and stops, changing nothing, while a pack is left):"
  fi
  rb "       $PACK_CENSUS_RERUN"
  rb "   Keep pack writes off until then: a pack written after step 5 sets the record again, and this"
  rb "   check then refuses again."
  rb ""
  rb "More detail: docs/objectstore-pack-v4-design.md, 'Old tar and new pack segments together', in the"
  rb "pinot repo (ask Kloudfuse)."
}

# The steps when the controller that runs cannot count packs but the
# cluster says they were written (USED), or pinot already runs the target
# and it predates packs: go forward to a pinot that reads and counts them.
pack_census_forward() {
  printf '\n' >&2
  rb "PINOT RUNS AN IMAGE BELOW $PACK_VERSION, AND THE CLUSTER SAYS PACK SEGMENTS WERE WRITTEN"
  rb "($PACK_USED_KEY)."
  rb "That pinot cannot load packs, nor count them. A reverse repack on $PACK_VERSION or later clears"
  rb "that record last, so either packs may be left, or it was not cleared before the rollback."
  rb "Go forward first:"
  rb "1. Upgrade to $PACK_VERSION or later, on its own pinot image ('helm history $RELEASE -n $NAMESPACE' lists"
  rb "   the charts):"
  rb "       $0 upgrade <values.yaml> <a $PACK_VERSION+ version> [your usual options]"
  rb "2. Once every pinot pod runs it, re-run: $PACK_CENSUS_RERUN"
  rb "   It reads the census, and its refusal lists the tables with packs and the steps that turn them"
  rb "   back into tars and clear the record (with no pack left, only that last step remains)."
}

# Reads every pinot cluster of the release (pack_census_scan), retrying a
# read that fails as segment_layout_run does (a finding is never retried).
# Returns when nothing is found, else prints what was found and the steps,
# and dies with what state the cluster is in (<stage>).
pack_census_run() { # <first|before-restart>
  local stage="$1" ctrls ctrl rc delay budget waited found="$WORKDIR/packcensus.found" n
  local cannot="Fix the cause and re-run, or pass --skip-pack-census-check if you have checked the census yourself (GET /cluster/segmentFormat/census on every pinot controller)"
  [ "$stage" = first ] || cannot="Fix the cause, check the census again (GET /cluster/segmentFormat/census on every pinot controller), and do not restart pinot pods until no pack is left"
  discover_sts > "$WORKDIR/packcensus-sts.list" \
    || { warn "cannot list the StatefulSets"; pinot_running_advice; die "the pack census check could not be completed -- $(pack_census_state "$stage"). $cannot"; }
  ctrls="$(awk '$2 == "pinot-controller" { print $1 "-0" }' "$WORKDIR/packcensus-sts.list")"
  [ -n "$ctrls" ] || { warn "no pinot controller StatefulSet found for release '$RELEASE'"; pinot_running_advice; die "the pack census check could not be completed -- $(pack_census_state "$stage"). $cannot"; }
  : > "$found" || die "cannot write $found: the pack census check could not be completed -- $(pack_census_state "$stage")"
  if [ "$stage" = first ]; then budget="$SEGMENT_LAYOUT_RETRY_FIRST"; else budget="$SEGMENT_LAYOUT_RETRY_RECHECK"; fi
  waited=0
  for ctrl in $ctrls; do
    delay="$SEGMENT_LAYOUT_RETRY_DELAY"
    while :; do
      rc=0
      : > "$found.pod" || die "cannot write $found.pod: the pack census check could not be completed -- $(pack_census_state "$stage")"
      pack_census_scan "$ctrl" "$found.pod" 2>"$WORKDIR/packcensus.err" || rc=$?
      [ "$rc" -ne 0 ] || break
      warn "$ctrl: $(tail -1 "$WORKDIR/packcensus.err" 2>/dev/null)"
      if [ "$((waited + delay))" -gt "$budget" ]; then
        pinot_running_advice
        die "the pack census check could not be completed -- $(pack_census_state "$stage"). $cannot"
      fi
      warn "$ctrl: the read failed -- reading again in ${delay}s"
      sleep "$delay"
      waited=$((waited + delay)); delay=$((delay * 2)); [ "$delay" -le 60 ] || delay=60
    done
    cat "$found.pod" >> "$found" || die "cannot write $found: the pack census check could not be completed -- $(pack_census_state "$stage")"
  done
  if [ ! -s "$found" ]; then
    if [ "$PACK_CENSUS_ON_TARGET" = true ]; then
      info "no pack segments the pinot that runs cannot read ($(echo "$ctrls" | wc -l | tr -d ' ') pinot cluster(s))"
    else
      info "no pack segments and pack writes disabled ($(echo "$ctrls" | wc -l | tr -d ' ') pinot cluster(s)) -- safe to go below $PACK_VERSION"
    fi
    return 0
  fi
  warn "pinot may hold pack segments (segment format v4), which a < $PACK_VERSION pinot cannot load:"
  n="$(awk '$2 == "PACKS"' "$found" | wc -l | tr -d ' ')"
  [ "$n" -eq 0 ] || warn "  $n table(s) with packs, e.g. $(awk '$2 == "PACKS" { print $3 ": " $4 ($5 == 0 ? "" : " + " $5 " unknown") " on " $1 }' "$found" \
    | head -5 | paste -sd ';' - | sed 's/;/; /g')"
  n="$(awk '$2 == "WRITES" { print $1 }' "$found" | paste -sd ';' - | sed 's/;/, /g')"
  [ -z "$n" ] || warn "  pack writes enabled on: $n (a commit can write a pack before the old controllers are up)"
  n="$(awk '$2 == "USED" { print $1 }' "$found" | paste -sd ';' - | sed 's/;/, /g')"
  [ -z "$n" ] || warn "  packs were written, and this pinot cannot count them, on: $n"
  n="$(awk '$2 == "UNCLEARED" { print $1 }' "$found" | paste -sd ';' - | sed 's/;/, /g')"
  [ -z "$n" ] || warn "  the record that packs were written ($PACK_USED_KEY) is still set on: $n (an older pinot cannot count packs and goes by it: clear it first, step 5 below)"
  pinot_running_state
  # A cluster whose controller cannot count packs needs a pack release
  # first; one with packs or writes enabled, the reverse repack.
  ! awk '$2 == "USED" { f = 1 } END { exit !f }' "$found" || pack_census_forward
  if awk '$2 == "PACKS" || $2 == "WRITES" || $2 == "UNCLEARED" { f = 1 } END { exit !f }' "$found"; then
    pack_census_runbook "$found"
    [ "$PACK_CENSUS_BY_IMAGE" = false ] || [ "$stage" != first ] \
      || warn "this was checked only because the target's values pin a pinot image: if you know that image reads pack segments (a pinot of kfuse $PACK_VERSION or later), --skip-pack-census-check is safe"
  fi
  pinot_running_advice
  if [ "$stage" = first ]; then
    die "$PACK_CENSUS_OP refused: pinot may hold pack segments that a < $PACK_VERSION pinot cannot load (see above) -- $(pack_census_state "$stage"). --skip-pack-census-check overrides (unsafe)"
  fi
  die "pinot may hold pack segments that a < $PACK_VERSION pinot cannot load (see above) -- $(pack_census_state "$stage")"
}

# ---------------------------------------------------------------------------
# 4.4.1 licensing: the customer's secret
# ---------------------------------------------------------------------------
LICENSE_VERSION="4.4.1"
PULL_SECRET="kfuse-image-pull-credentials"

# The --license file (license.json, a Secret as JSON), checked to be JSON.
license_file_json() {
  jq -c . "$LICENSE_FILE" 2>"$WORKDIR/license-file.err" \
    || die "cannot read $LICENSE_FILE as JSON: $(tail -1 "$WORKDIR/license-file.err" 2>/dev/null) -- use the license.json Kloudfuse sent"
}

# Succeeds when the Docker config file <file> holds no registry login.
no_image_pull_secret() { # <file>
  jq -e '(.auths // {}) | length == 0' "$1" >/dev/null
}

# Prints entry <key> of the Secret JSON on stdin, decoded.
secret_entry() { # <key>
  jq -er --arg k "$1" 'if .stringData[$k] != null then .stringData[$k] elif .data[$k] != null then .data[$k] | @base64d else error("no \($k)") end'
}

# Fails unless the Secret JSON on stdin is the customer's secret with the
# entries every install has; the chart checks the ones that depend on the
# install.
check_customer_secret() { # <what>
  jq -e --arg n "$PULL_SECRET" '.apiVersion == "v1" and .kind == "Secret" and .metadata.name == $n
      and .type == "kubernetes.io/dockerconfigjson"
      and ((.data // {}) as $d | (.stringData // {}) as $s
           | all(".dockerconfigjson", "customer.json", "api-key";
               (if $s[.] != null then $s[.] elif $d[.] != null then $d[.] | @base64d else "" end)
               | type == "string" and . != ""))' >/dev/null 2>&1 \
    || die "$1 is not a license.json from Kloudfuse (expected a v1 Secret named $PULL_SECRET, type kubernetes.io/dockerconfigjson, with .dockerconfigjson, customer.json and api-key) -- use the license.json Kloudfuse sent"
}

# Fails when the Secret JSON on stdin is for another org than the installed
# cluster's: kfuse-version's orgId, or without one the release's global.orgId.
# A fresh install has neither; the chart checks it against the values.
check_license_org() { # <what>
  local org cluster_org
  [ "$IS_INSTALL" = false ] || return 0
  org="$(secret_entry customer.json | jq -r '.org_id // ""' 2>/dev/null)" \
    || die "customer.json in $1 is not valid JSON -- use the license.json Kloudfuse sent"
  if ! cluster_org="$(kubectl -n "$NAMESPACE" get cm kfuse-version -o jsonpath='{.data.orgId}' 2>"$WORKDIR/org.err")"; then
    grep -qi 'not found' "$WORKDIR/org.err" \
      || die "cannot read kfuse-version ConfigMap: $(tail -1 "$WORKDIR/org.err" 2>/dev/null)"
  fi
  [ -n "$cluster_org" ] \
    || cluster_org="$(helm get values "$RELEASE" -n "$NAMESPACE" -o json 2>"$WORKDIR/org.err" | jq -r '.global.orgId // ""')" \
    || die "cannot read the values of release $RELEASE: $(tail -1 "$WORKDIR/org.err" 2>/dev/null)"
  [ -n "$cluster_org" ] \
    || die "cannot tell this cluster's orgId (neither the kfuse-version ConfigMap nor the release's values have it), so $1 cannot be checked; nothing has been changed"
  [ "$org" = "$cluster_org" ] \
    || die "$1 is for org '$org', but this cluster's orgId is '$cluster_org' -- use the license.json for '$cluster_org' (ask Kloudfuse for it if there is none); nothing has been changed"
}

# Saves the live secret, without its server-set fields, to a file in the
# current directory (the work dir is removed on exit), so a wrong license.json
# can be undone with kubectl replace -f.
backup_pull_secret() {
  local f
  f="./$PULL_SECRET.backup-$(date -u +%Y%m%dT%H%M%SZ).json"
  if ! kubectl -n "$NAMESPACE" get secret "$PULL_SECRET" -o json > "$WORKDIR/secret-live.json" 2>"$WORKDIR/secret.err"; then
    grep -qi 'not found' "$WORKDIR/secret.err" \
      || die "cannot read secret $PULL_SECRET to back it up: $(tail -1 "$WORKDIR/secret.err" 2>/dev/null)"
    info "no $PULL_SECRET to back up"
    return 0
  fi
  ( umask 077
    jq 'del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.managedFields,
            .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])' \
      "$WORKDIR/secret-live.json" > "$f" ) || die "cannot write the backup of $PULL_SECRET to $f"
  info "saved $PULL_SECRET to $f; to restore: kubectl -n $NAMESPACE replace -f $f"
}

# Backs up the live secret and replaces it from license.json (--license). Called
# after license_preflight and render_target, so a failure there changes nothing.
replace_pull_secret() {
  [ -n "$LICENSE_FILE" ] || return 0
  if [ "$DRY_RUN" = true ]; then
    log "Dry run: would save the current $PULL_SECRET to a file, then replace its contents from $LICENSE_FILE, keeping its registry logins for registries $LICENSE_FILE does not have"
    return 0
  fi
  log "Replacing the contents of $PULL_SECRET from $LICENSE_FILE"
  backup_pull_secret
  # Keep the live secret's registry logins (license.json's win for the same
  # registry), so pods still on the previous release, and a rollback, can pull.
  { [ -s "$WORKDIR/secret-live.json" ] && secret_entry .dockerconfigjson < "$WORKDIR/secret-live.json"; } \
    > "$WORKDIR/auths-live.json" 2>/dev/null || echo '{}' > "$WORKDIR/auths-live.json"
  secret_entry .dockerconfigjson < "$WORKDIR/license-file.json" > "$WORKDIR/auths-license.json"
  jq --slurpfile old "$WORKDIR/auths-live.json" --slurpfile new "$WORKDIR/auths-license.json" \
      '.data[".dockerconfigjson"] = ($new[0] | .auths = (($old[0].auths // {}) + (.auths // {})) | tojson | @base64)
       | del(.stringData[".dockerconfigjson"])' "$WORKDIR/license-file.json" > "$WORKDIR/secret-new.json" \
    || die "cannot merge the registry logins of $PULL_SECRET into $LICENSE_FILE"
  kubectl -n "$NAMESPACE" replace -f "$WORKDIR/secret-new.json" >/dev/null 2>"$WORKDIR/secret.err" && return 0
  grep -qi 'not found' "$WORKDIR/secret.err" && kubectl -n "$NAMESPACE" create -f "$WORKDIR/secret-new.json" >/dev/null && return 0
  die "cannot replace $PULL_SECRET from $LICENSE_FILE: $(tail -1 "$WORKDIR/secret.err" 2>/dev/null)"
}

# Before anything changes. For a target at or above LICENSE_VERSION, the
# secret to use (license.json from --license, checked in cmd_upgrade, else the live one)
# is checked and its image pull secret must download the target chart. A bad secret
# stops the upgrade here.
license_preflight() { # <to-version>
  local to="$1" json="" what
  [ -z "$LICENSE_FILE" ] || json="$(cat "$WORKDIR/license-file.json")" what="$LICENSE_FILE"
  if [ -n "$to" ] && ! version_lt "$to" "$LICENSE_VERSION"; then
    log "Checking ${LICENSE_FILE:-secret $PULL_SECRET} for $to: entries and image pull secret"
    if [ -z "$json" ]; then
      json="$(kubectl -n "$NAMESPACE" get secret "$PULL_SECRET" -o json 2>"$WORKDIR/secret.err")" \
        || die "cannot read secret $PULL_SECRET: $(tail -1 "$WORKDIR/secret.err" 2>/dev/null) -- $to needs it: pass the license.json Kloudfuse sent with --license"
      what="secret $PULL_SECRET"
      printf '%s' "$json" | check_customer_secret "$what"
      printf '%s' "$json" | check_license_org "$what"
    fi
    printf '%s' "$json" | secret_entry .dockerconfigjson > "$WORKDIR/pull-test.json"
    if no_image_pull_secret "$WORKDIR/pull-test.json"; then
      info "$what has no image pull secret (images come from elsewhere) -- no pull test"
    elif [ "$TARGET" = local ]; then
      info "local chart -- no pull test"
    elif [ -n "$LICENSE_FILE" ] && [ "$IS_INSTALL" = false ]; then
      : # render_target downloads the chart with this key
    else
      HELM_REGISTRY_CONFIG="$WORKDIR/pull-test.json" helm show chart "$OCI_CHART" --version "$TARGET" \
          >/dev/null 2>"$WORKDIR/pull-test.err" \
        || die "the image pull secret in $what cannot download $OCI_CHART $TARGET: $(tail -1 "$WORKDIR/pull-test.err" 2>/dev/null) -- nothing has been changed"
      info "the image pull secret in $what downloads $OCI_CHART $TARGET"
    fi
  fi
}

# Renders the upgrade target client-side into the split manifest
# $WORKDIR/target. Lookups are off: the chart's own check of the secret
# would stop the render before the step that satisfies it.
render_target() {
  # shellcheck disable=SC2086
  helm template "$RELEASE" $CHART_ARGS_STR -n "$NAMESPACE" \
      -f "$VALUES_FILE" $VALUES_ARGS -f "$ONDELETE_FILE" $SET_ARGS \
      --set global.disableLookupValidations=true > "$WORKDIR/target.yaml" 2>"$WORKDIR/target.err" \
    || die "cannot render the target chart: $(tail -1 "$WORKDIR/target.err" 2>/dev/null) -- nothing has been changed"
  split_manifest "$WORKDIR/target.yaml" "$WORKDIR/target"
}

# ---------------------------------------------------------------------------
# Helm
# ---------------------------------------------------------------------------

registry_login() {
  [ "$SKIP_LOGIN" = true ] && return 0
  if [ -n "$LICENSE_FILE" ]; then
    # The image pull secret is a Docker config, the format helm keeps its registry
    # logins in, so helm reads it directly.
    secret_entry .dockerconfigjson < "$WORKDIR/license-file.json" > "$WORKDIR/registry.json"
    if no_image_pull_secret "$WORKDIR/registry.json"; then
      info "$LICENSE_FILE has no image pull secret -- keeping the existing helm registry login"
      return 0
    fi
    log "Logging in to $REGISTRY_HOST with the image pull secret in $LICENSE_FILE"
    export HELM_REGISTRY_CONFIG="$WORKDIR/registry.json"
  elif command -v gcloud >/dev/null 2>&1; then
    log "Logging in to $REGISTRY_HOST via gcloud"
    gcloud auth print-access-token | helm registry login -u oauth2accesstoken --password-stdin "$REGISTRY_HOST"
  else
    # helm caches registry credentials from any earlier 'helm registry login'
    info "no gcloud and no --license given; relying on an existing helm registry login session"
  fi
}

# Installed chart version from the kfuse-version ConfigMap ({{ .Chart.Version }}),
# or empty when it does not exist (fresh install).
installed_version() {
  local v
  if ! v="$(kubectl -n "$NAMESPACE" get cm kfuse-version -o jsonpath='{.data.version}' 2>"$WORKDIR/ver.err")"; then
    # Only a confirmed NotFound (ConfigMap or namespace) means fresh
    # install; an API/RBAC error must not bypass the version checks.
    grep -qi 'not found' "$WORKDIR/ver.err" \
      || die "cannot read kfuse-version ConfigMap: $(tail -1 "$WORKDIR/ver.err" 2>/dev/null)"
    v=""
  fi
  echo "$v"
}

# True if <a> < <b>, comparing major.minor.patch only (prerelease ignored).
version_lt() { # <a> <b>
  local a="${1%%-*}" b="${2%%-*}"
  [ "$a" != "$b" ] && [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -1)" = "$a" ]
}

version_guard() { # <target-version>
  local current cur_base tgt_base
  current="$(installed_version)"
  [ -z "$current" ] && { info "no kfuse-version ConfigMap (fresh install?)"; return 0; }
  info "current version: $current, target: $1"
  # Mirror the chart's guard (validation.yaml): compare major.minor.patch
  # only, so prerelease hops like 4.3.0-rc2 -> 4.3.0 are allowed.
  cur_base="${current%%-*}"; tgt_base="${1%%-*}"
  [ "$tgt_base" = "$cur_base" ] && return 0
  if sort -V </dev/null >/dev/null 2>&1; then
    if [ "$(printf '%s\n%s\n' "$tgt_base" "$cur_base" | sort -V | tail -1)" = "$cur_base" ]; then
      die "target $1 is older than installed $current -- the chart's downgrade guard will reject this; use '$0 rollback' instead"
    fi
  else
    warn "sort -V unavailable; skipping downgrade pre-check (the chart's own guard still applies)"
  fi
}

helm_chart_args() { # sets CHART_ARGS_STR
  if [ "$TARGET" = "local" ]; then
    [ -d "$CHART_DIR" ] || die "chart dir not found: $CHART_DIR"
    if [ "$SKIP_DEPS" = false ]; then
      log "Updating chart dependencies in $CHART_DIR"
      registry_login
      helm dep update "$CHART_DIR"
    fi
    CHART_ARGS_STR="$CHART_DIR"
  else
    # Releases from LICENSE_VERSION on are published to the release registry;
    # older ones only exist in the internal one.
    if version_lt "$TARGET" "$LICENSE_VERSION"; then OCI_CHART="$INTERNAL_CHART"; else OCI_CHART="$RELEASE_CHART"; fi
    REGISTRY_HOST="${OCI_CHART#oci://}"; REGISTRY_HOST="${REGISTRY_HOST%%/*}"
    registry_login
    version_guard "$TARGET"
    CHART_ARGS_STR="$OCI_CHART --version $TARGET"
  fi
}

split_manifest() { # <infile> <outdir>
  mkdir -p "$2"
  awk -v dir="$2" '
    function flush(   n, L, i, kind, nm, f) {
      if (doc == "") return
      n = split(doc, L, "\n")
      kind = ""; nm = ""
      for (i = 1; i <= n; i++) {
        if (L[i] ~ /^kind: /) kind = substr(L[i], 7)
        else if (L[i] ~ /^  name: / && nm == "") nm = substr(L[i], 9)
      }
      if (kind != "" && nm != "") {
        gsub(/[^A-Za-z0-9._-]/, "_", kind); gsub(/[^A-Za-z0-9._-]/, "_", nm)
        f = dir "/" kind "." nm ".yaml"
        printf "%s", doc > f
        close(f)
      }
      doc = ""
    }
    /^---[[:space:]]*$/ { flush(); next }
    { doc = doc $0 "\n" }
    END { flush() }
  ' "$1"
}

dry_run_diff() {
  # The chart's check of the live secret would fail here: a dry run does not
  # replace the secret. license_preflight covers it.
  local SET_ARGS="$SET_ARGS --set global.disableLookupValidations=true"
  info "dry run: the chart's check of $PULL_SECRET is skipped (global.disableLookupValidations=true); this script's preflight above covers it"
  if [ "$IS_INSTALL" = true ]; then
    log "Release $RELEASE not found -- rendering fresh-install manifest (no diff)"
    # No live objects to look up yet, so plain client-side render.
    # shellcheck disable=SC2086
    helm template "$RELEASE" $CHART_ARGS_STR -n "$NAMESPACE" \
      -f "$VALUES_FILE" $VALUES_ARGS -f "$ONDELETE_FILE" $SET_ARGS > "$WORKDIR/new.yaml"
    grep -E '^(kind|  name):' "$WORKDIR/new.yaml" | paste - - | sed 's/^/    /'
    return 0
  fi
  log "Rendering target manifest (helm template --dry-run=server --is-upgrade)"
  # shellcheck disable=SC2086
  helm template "$RELEASE" $CHART_ARGS_STR -n "$NAMESPACE" \
    -f "$VALUES_FILE" $VALUES_ARGS -f "$ONDELETE_FILE" $SET_ARGS \
    --dry-run=server --is-upgrade > "$WORKDIR/new.yaml"
  log "Fetching live release manifest"
  helm get manifest "$RELEASE" -n "$NAMESPACE" > "$WORKDIR/cur.yaml"
  split_manifest "$WORKDIR/cur.yaml" "$WORKDIR/cur"
  split_manifest "$WORKDIR/new.yaml" "$WORKDIR/new"
  # Redact Secret contents before any diff output persists: the rendered
  # manifests include live credential material (kafka SASL/TLS, PG, ...).
  # The resource-level listing still shows WHICH secrets changed.
  local d f
  for d in "$WORKDIR/cur" "$WORKDIR/new"; do
    find "$d" -name 'Secret.*.yaml' | while read -r f; do
      printf 'REDACTED Secret (content sha256: %s)\n' "$(shasum -a 256 "$f" | cut -d' ' -f1)" > "$f"
    done
  done
  log "Resources that would change:"
  diff -rq "$WORKDIR/cur" "$WORKDIR/new" | sed 's/^/    /' || true
  log "Dry run complete -- no changes applied."
  ( umask 077; diff -r "$WORKDIR/cur" "$WORKDIR/new" > "./kfuse-upgrade-dry-run.diff" || true )
  info "full diff (secrets redacted) written to ./kfuse-upgrade-dry-run.diff (mode 600)"
}

# ---------------------------------------------------------------------------
# archive-writer rollout watcher
# ---------------------------------------------------------------------------
# archive-writer keeps RollingUpdate (OrderedReady): helm's apply starts the
# roll, highest ordinal first. The first new pod migrates the archive DB, and
# from then on any OLD pod that restarts crash-loops ("no migration found for
# version N"). The StatefulSet controller never replaces a crash-looping pod
# (CrashLoopBackOff is phase Running, not Failed) and refuses to continue
# while any pod is not Ready, so one such pod stalls the rollout for good.
#
# The watcher deletes old-revision pods that have been not Ready for
# AW_STUCK_GRACE seconds; with an explicit rollingUpdate.partition the
# controller recreates any ordinal at or above it on the NEW revision, and
# the roll continues. The partition must be explicit: archive-writer's chart
# sets only {type: RollingUpdate}, and with rollingUpdate unset the
# controller recreates a deleted pod whose ordinal is below
# status.currentReplicas on the CURRENT (old) revision -- it would crash-loop
# again. So before its first delete the watcher sets partition: 0 (the
# behaviour an unset partition means for rolling, made explicit; helm leaves
# it in place, since the chart never sets the field). The patch is a JSON
# Patch guarded by the resourceVersion it was decided on, so it cannot
# overwrite a partition someone set meanwhile, and no pod is deleted until a
# later poll sees rollingUpdate set AND the controller has observed it
# (status.observedGeneration >= metadata.generation); deleting earlier could
# be reconciled from the pre-patch spec and recreate the pod old again. It never touches new-revision pods (a broken new release is not
# something a delete fixes), pods already terminating, or ordinals below the
# partition (those are meant to stay old, and would only come back old); the
# controller only deletes pods while all are Ready, so it never competes for
# the same pods. It ends when every ordinal at or above the partition is
# updated and all replicas are Ready, or fails when the updated count has not
# grown for POD_TIMEOUT seconds. A StatefulSet not on RollingUpdate (an
# operator-set OnDelete) is not rolled by Kubernetes; it is reported, not
# watched.
AW_STUCK_GRACE=60
AW_POLL=15

# Prints the archive-writer StatefulSet name for this release; prints
# nothing (and succeeds) only when the API confirms there is none. Returns
# non-zero when the lookup keeps failing, so an API error is never mistaken
# for "archive is disabled".
archive_writer_sts() {
  local i out
  for i in 1 2 3; do
    if out="$(kubectl -n "$NAMESPACE" get sts -l "app.kubernetes.io/name=archive-writer,app.kubernetes.io/instance=$RELEASE" \
                -o json 2>"$WORKDIR/aw-sts.err")"; then
      printf '%s' "$out" | jq -r '.items[0].metadata.name // empty'
      return
    fi
    [ "$i" -lt 3 ] && sleep 5
  done
  return 1
}

# Runs in the background; writes "ok" or "fail: <reason>" to $1. Must not
# call die (that would only end the subshell, with no result written). A
# failed API read skips that poll; POD_TIMEOUT still bounds the wait.
archive_writer_watch() { # <result-file> <sts>
  local out="$1" sts="$2" st gen rv ogen replicas updated ready rev strat part start sel target held
  local ru last=-1 deadline stuck p
  deadline=$(( $(date +%s) + POD_TIMEOUT ))
  while :; do
    st="$(kubectl -n "$NAMESPACE" get sts "$sts" -o json 2>/dev/null \
      | jq -r '[.metadata.generation, .metadata.resourceVersion, (.status.observedGeneration // 0), (.spec.replicas // 0),
                (.status.updatedReplicas // 0), (.status.readyReplicas // 0),
                (.status.updateRevision // "-"), (.spec.updateStrategy.type // "RollingUpdate"),
                (.spec.updateStrategy.rollingUpdate.partition // 0), (.spec.ordinals.start // 0),
                (if .spec.updateStrategy.rollingUpdate == null then "unset" else "set" end),
                (.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(","))] | @tsv' 2>/dev/null || true)"
    if [ -n "$st" ]; then
      read -r gen rv ogen replicas updated ready rev strat part start ru sel <<< "$st"
      if [ "$strat" != "RollingUpdate" ]; then
        echo "fail: $sts changed to updateStrategy '$strat' during the upgrade -- Kubernetes no longer rolls it; restart its stale pods by hand" > "$out"
        return 1
      fi
      # Ordinals below the partition stay on the old revision by design.
      # The partition compares absolute ordinals, which run from
      # .spec.ordinals.start (default 0), so the number held back is
      # partition - start, clamped to 0..replicas.
      held=$(( part - start )); [ "$held" -lt 0 ] && held=0; [ "$held" -gt "$replicas" ] && held="$replicas"
      target=$(( replicas - held ))
      if [ "$ogen" -ge "$gen" ] && [ "$updated" -ge "$target" ] && [ "$ready" -ge "$replicas" ]; then
        if [ "$held" -gt 0 ]; then
          info "[archive-writer] rollout complete up to partition $part: $updated/$replicas updated, all Ready"
        else
          info "[archive-writer] rollout complete: $replicas/$replicas updated and Ready"
        fi
        echo "ok" > "$out"; return 0
      fi
      if [ "$updated" -gt "$last" ]; then
        [ "$last" -ge 0 ] && info "[archive-writer] $updated/$target updated, $ready/$replicas Ready"
        last="$updated"; deadline=$(( $(date +%s) + POD_TIMEOUT ))
      fi
      if [ "$rev" != "-" ] && [ -n "$sel" ]; then
        stuck="$(kubectl -n "$NAMESPACE" get pods -l "$sel" -o json 2>/dev/null \
          | jq -r --arg rev "$rev" --argjson grace "$AW_STUCK_GRACE" --argjson part "$part" '
              .items[]
              | select(.metadata.deletionTimestamp == null)
              | select(.metadata.labels["controller-revision-hash"] != $rev)
              | select((.metadata.name | split("-") | last | tonumber? // -1) >= $part)
              | ((.status.conditions // []) | map(select(.type == "Ready")) | .[0]) as $r
              | select(($r.status // "False") != "True")
              | select((now - (($r.lastTransitionTime // .metadata.creationTimestamp) | fromdateiso8601)) >= $grace)
              | .metadata.name' 2>/dev/null || true)"
        if [ -n "$stuck" ] && [ "$ru" = "unset" ]; then
          # Deletes wait for a later poll: the controller must observe the
          # patch first. A failed resourceVersion test means the spec moved
          # since this snapshot; the next poll re-reads it.
          if kubectl -n "$NAMESPACE" patch sts "$sts" --type json -p \
               "[{\"op\":\"test\",\"path\":\"/metadata/resourceVersion\",\"value\":\"$rv\"},{\"op\":\"add\",\"path\":\"/spec/updateStrategy/rollingUpdate\",\"value\":{\"partition\":0}}]" \
               >/dev/null 2>&1; then
            info "[archive-writer] set rollingUpdate.partition: 0 on $sts so deleted pods come back on the new revision; deleting once the controller has observed it"
          else
            warn "[archive-writer] could not set rollingUpdate.partition on $sts (spec changed or API error) -- not deleting stuck pods (they would come back old); retrying next poll"
          fi
          stuck=""
        elif [ -n "$stuck" ] && [ "$ogen" -lt "$gen" ]; then
          stuck=""   # controller has not observed the current spec yet
        fi
        for p in $stuck; do
          if kubectl -n "$NAMESPACE" delete pod "$p" --wait=false >/dev/null 2>&1; then
            info "[archive-writer] deleted $p: old revision, not Ready for ${AW_STUCK_GRACE}s+ (blocks the rolling update); it comes back on the new revision"
          else
            warn "[archive-writer] failed to delete stuck pod $p"
          fi
        done
      fi
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "fail: $sts rollout made no progress for ${POD_TIMEOUT}s (${updated:-?}/${target:-?} updated, ${ready:-?}/${replicas:-?} Ready) -- check pods on the new revision: kubectl -n $NAMESPACE get pods -l ${sel:-app.kubernetes.io/name=archive-writer} -L controller-revision-hash" > "$out"
      return 1
    fi
    sleep "$AW_POLL"
  done
}

AW_NOT_WATCHED=""         # reason archive-writer exists but is not watched
start_archive_writer_watch() {
  local sts strat
  sts="$(archive_writer_sts)" \
    || die "cannot look up the archive-writer StatefulSet: $(tail -1 "$WORKDIR/aw-sts.err" 2>/dev/null) -- the helm upgrade is applied; once the API is reachable, check archive-writer is fully rolled ('kubectl -n $NAMESPACE rollout status sts -l app.kubernetes.io/name=archive-writer') and re-run to finish the remaining phases"
  if [ -z "$sts" ]; then info "no archive-writer StatefulSet in this release -- nothing to watch"; return 0; fi
  strat="$(kubectl -n "$NAMESPACE" get sts "$sts" -o jsonpath='{.spec.updateStrategy.type}' 2>/dev/null || true)"
  if [ -n "$strat" ] && [ "$strat" != "RollingUpdate" ]; then
    AW_NOT_WATCHED="$sts is on updateStrategy '$strat', so Kubernetes does not roll it -- restart its stale pods by hand"
    warn "$AW_NOT_WATCHED"
    return 0
  fi
  info "watching the archive-writer rollout in the background (deletes old pods stuck not Ready)"
  archive_writer_watch "$WORKDIR/aw-watch.result" "$sts" &
  AW_WATCH_PID=$!
}

finish_archive_writer_watch() {
  [ -z "$AW_NOT_WATCHED" ] || warn "archive-writer was not watched: $AW_NOT_WATCHED"
  [ -n "$AW_WATCH_PID" ] || return 0
  log "Waiting for the archive-writer rollout"
  wait "$AW_WATCH_PID" || true
  AW_WATCH_PID=""
  local r; r="$(cat "$WORKDIR/aw-watch.result" 2>/dev/null || echo "fail: watcher exited without a result")"
  [ "$r" = "ok" ] || die "archive-writer: ${r#fail: }"
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------

cmd_upgrade() {
  VALUES_FILE="${1:-}"; TARGET="${2:-}"
  [ -n "$VALUES_FILE" ] && [ -n "$TARGET" ] || die "usage: $0 upgrade <values.yaml> <version|local> [options]"
  [ -f "$VALUES_FILE" ] || die "values file not found: $VALUES_FILE"
  [ -z "$LICENSE_FILE" ] || [ -f "$LICENSE_FILE" ] || die "license file not found: $LICENSE_FILE"
  need kubectl; need helm; need jq
  if [ -n "$LICENSE_FILE" ]; then
    license_file_json > "$WORKDIR/license-file.json"
    check_customer_secret "$LICENSE_FILE" < "$WORKDIR/license-file.json"
  fi

  # Fresh install vs upgrade: on install there is nothing to restart --
  # StatefulSets create their pods normally regardless of OnDelete, and the
  # setup jobs run for the first time, so phases 0/3 mostly no-op.
  IS_INSTALL=false
  if ! helm status "$RELEASE" -n "$NAMESPACE" >/dev/null 2>"$WORKDIR/helm.err"; then
    # Only a confirmed missing release means fresh install; an API/RBAC/
    # context error must not silently switch to install-mode behavior.
    grep -qi "not found" "$WORKDIR/helm.err" && IS_INSTALL=true \
      || die "helm status failed: $(tail -1 "$WORKDIR/helm.err" 2>/dev/null)"
  fi

  [ -z "$LICENSE_FILE" ] || check_license_org "$LICENSE_FILE" < "$WORKDIR/license-file.json"

  write_ondelete_values
  helm_chart_args

  if [ "$DRY_RUN" = true ]; then
    license_preflight "$(target_version)"
    [ "$IS_INSTALL" = true ] || render_target
    replace_pull_secret
    dry_run_diff
    return 0
  fi

  # The generated OnDelete file is a -f layer, and helm gives ANY --set
  # higher precedence than every -f -- so a strategy override would defeat
  # orchestration before assert_strategies could catch it. Reject up front.
  case "$SET_ARGS" in *updateStrategy*) die "--set must not override updateStrategy keys -- the orchestrator owns them" ;; esac

  acquire_lock

  log "Phase 0: preflight (namespace=$NAMESPACE release=$RELEASE target=$TARGET install=$IS_INSTALL)"
  local from_version=""
  [ "$IS_INSTALL" = false ] && from_version="$(installed_version)"
  # Checks first: a failure there dies with the cluster untouched. Then the
  # secret is replaced (backed up first); later failures and rollback leave
  # the new secret in place.
  license_preflight "$(target_version)"
  [ "$IS_INSTALL" = true ] || render_target
  # An upgrade that may take pinot below the segment layout version (a < 4.4.1
  # or unknown target, or another pinot image; only 'local' gets past
  # version_guard downward) is checked like a rollback, before anything
  # changes, against the rendered target. IS_INSTALL, not an empty
  # from_version, marks a fresh install: an existing release without a
  # kfuse-version ConfigMap is checked.
  local to_version; to_version="$(target_version)"
  segment_layout_check "$([ "$IS_INSTALL" = true ] && echo install || echo upgrade)" \
    "$from_version" "$to_version" "${to_version:-$TARGET (version unknown)}" "$WORKDIR/target" \
    "$0 upgrade <values.yaml> $TARGET [your usual options] (the same command as this run)"
  # The same for pack segments (segment format v4), which a pinot below
  # PACK_VERSION cannot load: an upgrade to the pack release or later on its
  # own image is not checked (no pack exists before it).
  pack_census_check "$([ "$IS_INSTALL" = true ] && echo install || echo upgrade)" \
    "$from_version" "$to_version" "${to_version:-$TARGET (version unknown)}" "$WORKDIR/target" \
    "$0 upgrade <values.yaml> $TARGET [your usual options] (the same command as this run)"
  # Re-check just before the first pinot pod restarts onto the target.
  [ "$SEGMENT_LAYOUT_CHECKED" = false ] && [ "$PACK_CENSUS_CHECKED" = false ] \
    || PRE_PINOT_RESTART_HOOK=pinot_restart_recheck_hook
  replace_pull_secret
  pre_upgrade_rollup_flush "$from_version" "$(target_version)"
  delete_stale_jobs
  snapshot_schemas "$WORKDIR/schemas.pre"
  if [ "$IS_INSTALL" = false ]; then
    # Discovery failure OR an empty result must abort: an empty pin list
    # would reopen the three-way-merge hole (live RollingUpdate surviving
    # the upgrade). An existing kfuse release always has managed
    # StatefulSets; none found means the label contract broke.
    discover_sts > "$WORKDIR/pre-sts.list"
    [ -s "$WORKDIR/pre-sts.list" ] || die "no managed StatefulSets discovered for existing release '$RELEASE' -- refusing to proceed (discovery/label contract changed?)"
    pin_strategies "$WORKDIR/pre-sts.list"
  fi

  log "Phase 1: helm upgrade (stateful tiers pinned via OnDelete)"
  # shellcheck disable=SC2086
  helm upgrade --install --create-namespace "$RELEASE" $CHART_ARGS_STR -n "$NAMESPACE" \
    -f "$VALUES_FILE" $VALUES_ARGS -f "$ONDELETE_FILE" $SET_ARGS
  post_helm_transformer_check
  [ "$IS_INSTALL" = false ] && start_archive_writer_watch
  discover_sts > "$WORKDIR/post-sts.list"
  assert_strategies "$WORKDIR/post-sts.list"

  # The schema ConfigMaps change when helm applies, so decide (and persist)
  # the forced server restart now: a run that dies anywhere after this point
  # leaves the annotation for the re-run, whose pre-snapshot no longer shows
  # a diff. Schema diff only means "force server restart" on an upgrade; on a
  # fresh install the pre-snapshot is empty and the pods are already current.
  local schema_force=false
  snapshot_schemas "$WORKDIR/schemas.post"
  if [ "$IS_INSTALL" = false ] && ! cmp -s "$WORKDIR/schemas.pre" "$WORKDIR/schemas.post"; then
    log "Pinot schema ConfigMaps changed -- forcing server restart"
    schema_force=true
    FORCE_GLOBS="$FORCE_GLOBS pinot-server-realtime pinot-server-offline"
    mark_force_servers "$WORKDIR/post-sts.list"
  fi

  log "Phase 2a: waiting for infra jobs (pgdb, kafka topics)"
  wait_for_jobs "$INFRA_JOB_GLOBS"

  # Restart the control plane BEFORE waiting on setup-pinot: new table
  # configs may only validate against the new controller (e.g. new minion
  # task types like KfMergeTask); the job retries until the controller is up.
  log "Phase 3a: control-plane restarts (zookeeper -> kafka -> pinot broker -> pinot controller)"
  plan_restarts
  RESTART_PHASE=true
  # shellcheck disable=SC2086
  run_restart_classes $PRE_SETUP_CLASSES

  wait_for_scale_up

  log "Phase 2b: waiting for setup-pinot jobs (schemas/table configs land BEFORE data-plane restarts)"
  wait_for_jobs "$SETUP_JOB_GLOBS"

  # No server has restarted yet in this run, so move the marker up to now:
  # it then also covers scale-up pods created since helm, which may have
  # opened consuming segments on the old schema before setup-pinot finished.
  [ "$schema_force" = true ] && mark_force_servers "$DISCOVERED"

  if [ "$IS_INSTALL" = false ]; then
    log "Waiting for every lead-controller partition before restarting servers"
    wait_lead_controllers
  fi

  log "Phase 3b: data-plane restarts (pinot offline servers -> realtime servers -> minion)"
  # shellcheck disable=SC2086
  run_restart_classes $POST_SETUP_CLASSES
  [ "$IS_INSTALL" = false ] && error_segment_gate

  finish_archive_writer_watch

  log "Phase 4: verify"
  cmd_status || die "verification failed -- see stale components above"
  revert_strategies
  RESTART_PHASE=false

  log "Upgrade complete."
}

cmd_status() {
  need kubectl; need jq
  local line sts class replicas stale ready strat lock_absent=true bad=0 nstale=0 total=0 jobs j jf jc
  # Namespaced probe only: 'kubectl get ns' is cluster-scoped and may be
  # Forbidden for an operator Role that can do everything else it needs.
  discover_sts > "$WORKDIR/status.list" \
    || die "cannot list StatefulSets in namespace '$NAMESPACE'"
  kubectl -n "$NAMESPACE" get configmap "kfuse-upgrade-lock-$RELEASE" >/dev/null 2>&1 && lock_absent=false
  log "StatefulSet status (namespace=$NAMESPACE)"
  printf '    %-28s %-22s %-9s %-7s %-6s %s\n' STATEFULSET CLASS REPLICAS READY STALE STRATEGY
  while read -r sts class replicas; do
    wait_sts_observed "$sts"
    stale="$(pending_pods "$sts" "$replicas")"
    ready="$(kubectl -n "$NAMESPACE" get sts "$sts" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
    ready="${ready:-0}"
    strat="$(kubectl -n "$NAMESPACE" get sts "$sts" -o jsonpath='{.spec.updateStrategy.type}' 2>/dev/null)"
    # shellcheck disable=SC2086
    local n; n=$(echo $stale | wc -w | tr -d ' ')
    printf '    %-28s %-22s %-9s %-7s %-6s %s\n' "$sts" "$class" "$replicas" "$ready/$replicas" "${n:-0}" "$strat"
    total=$((total + 1)); nstale=$((nstale + n))
    [ "$ready" -lt "$replicas" ] && bad=$((bad + 1))
    # OnDelete with no orchestrator lock present = drift from an aborted
    # run: kubectl rollout restart silently no-ops on this tier. A present
    # lock might itself be stale (SIGKILL'd run never runs the trap), so
    # never stay silent about OnDelete -- warn either way, fail only when
    # no run can plausibly be in progress.
    if [ "$strat" = "OnDelete" ] && [ "$LOCK_HELD" = false ]; then
      if [ "$lock_absent" = true ]; then
        warn "$sts: stale OnDelete strategy (no orchestrator run in progress) -- re-run upgrade or restore RollingUpdate"
        bad=$((bad + 1))
      else
        warn "$sts: OnDelete while an orchestrator lock exists -- fine if a run is in progress; if not, the lock is stale (kubectl -n $NAMESPACE delete configmap kfuse-upgrade-lock-$RELEASE) and this tier needs attention"
      fi
    fi
  done < "$WORKDIR/status.list"
  jobs="$(list_managed_jobs)"
  if [ -n "$jobs" ]; then
    log "Setup jobs present (not yet TTL-collected):"
    for j in $jobs; do
      jf="$(kubectl -n "$NAMESPACE" get job "$j" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || true)"
      jc="$(kubectl -n "$NAMESPACE" get job "$j" -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}' 2>/dev/null || true)"
      if [ "$jf" = "True" ]; then
        warn "$j: FAILED"; bad=$((bad + 1))
      elif [ "$jc" = "True" ]; then
        info "$j: complete"
      else
        warn "$j: still running/pending"; bad=$((bad + 1))
      fi
    done
  fi
  # ERROR segments are a diagnostic of the standalone 'status' command only:
  # upgrade (error_segment_gate already checked, and only warns) and rollback
  # call cmd_status to verify rollout convergence, which they do not affect.
  if [ "$COMMAND" = status ] && [ -n "$(pinot_controllers)" ]; then
    log "Pinot segments in ERROR state"
    local segs rc=0
    segs="$(error_segments)" || rc=$?
    if [ -n "$segs" ]; then
      while read -r j jf jc; do warn "$jf: $jc segment(s) in ERROR (controller $j)"; done <<EOF
$segs
EOF
      bad=$((bad + 1))
    elif [ "$rc" -eq 0 ]; then
      info "none"
    fi
    [ "$rc" -eq 0 ] || { warn "could not read the external view of every pinot table"; bad=$((bad + 1)); }
  fi
  # Both warnings when both apply: a restart may leave pinot below either.
  if [ "$nstale" -gt 0 ] && [ "$COMMAND" = status ]; then
    local may_layout=false may_pack=false
    if pinot_restart_may_downgrade; then may_layout=true; fi
    if pinot_restart_may_downgrade "$PACK_VERSION"; then may_pack=true; fi
    if [ "$may_layout" = true ] || [ "$may_pack" = true ]; then
      pinot_running_advice
      [ "$may_layout" = false ] || warn "$nstale stale pod(s) across $total StatefulSets. Restarting the pinot pods may move them to a pinot that cannot read the $SEGMENT_LAYOUT_VERSION segment layout: read the warnings above first ('$0 restart' of pinot pods checks ZooKeeper for the layout before it deletes any)"
      [ "$may_pack" = false ] || warn "$nstale stale pod(s) across $total StatefulSets. Restarting the pinot pods may move them to a pinot that cannot load pack segments: read the warnings above first ('$0 restart' of pinot pods reads the pack census before it deletes any)"
      return 1
    fi
  fi
  [ "$nstale" -eq 0 ] || { warn "$nstale stale pod(s) across $total StatefulSets -- run '$0 restart \"<sts-or-class-glob>\" -n $NAMESPACE' (e.g. restart \"pinot-*\") to converge"; return 1; }
  [ "$bad" -eq 0 ] || { warn "$bad component(s) not fully ready / failed jobs"; return 1; }
  info "all $total managed StatefulSets are up to date and fully ready"
}

# For 'restart' and 'status': whether restarting the pinot pods may move
# them onto a pinot that cannot read the 4.4.1 layout (or, with
# <min-version> PACK_VERSION, pack segments). Not when every pinot
# pod runs its StatefulSet's image (a restart changes no image), nor when
# the release's revision now is a >= <min-version> chart whose
# values set no pinot image and whose pinot images are exactly the live
# StatefulSets' (no drift). Anything it cannot read or tell counts as may.
# Sets RESTART_REV (the release's revision now). Uses pinot_running_state.
RESTART_REV=""
pinot_restart_may_downgrade() { # [min-version, default SEGMENT_LAYOUT_VERSION]
  local v ov min="${1:-$SEGMENT_LAYOUT_VERSION}"
  pinot_running_state
  [ "$RUN_READ" = true ] || return 0
  [ "$RUN_SPEC" = false ] || return 1
  RESTART_REV="$(helm history "$RELEASE" -n "$NAMESPACE" -o json 2>/dev/null | jq -r '.[-1].revision // empty' 2>/dev/null)" || return 0
  [ -n "$RESTART_REV" ] || return 0
  v="$(revision_version "$RESTART_REV")" || return 0
  if ! version_known "$v" || version_lt "$v" "$min"; then return 0; fi
  ov="$(revision_pinot_image_values "$RESTART_REV")" || return 0
  [ -z "$ov" ] || return 0
  # The revision's own image is what a restart brings only while the live
  # specs still have it (a 'kubectl set image' changes the spec, not helm's
  # record): every pinot StatefulSet of the spec and of the revision, the
  # same image, none unknown.
  revision_pinot_images "$RESTART_REV" || return 0
  ! awk 'NR == FNR { rev[$1] = $2; next }
         { live[$1] = $2; if (!($1 in rev) || $2 == "?" || rev[$1] != $2) bad = 1 }
         END { for (s in rev) if (!(s in live)) bad = 1; exit bad }' \
      "$WORKDIR/rev-$RESTART_REV.list" "$WORKDIR/img-live.list"
}

cmd_restart() {
  local pattern="${1:-}"
  [ -n "$pattern" ] || die "usage: $0 restart <sts-name-or-class-glob> [options]"
  # helm: wait_for_jobs re-applies a failed/GC'd job from the release manifest
  need kubectl; need jq; need helm
  # Limit the plan to matching STS by treating everything else as up to date:
  # reuse restart_phase but filter via a wrapper around discover_sts output.
  discover_sts > "$WORKDIR/all.list"
  : > "$WORKDIR/sel.list"
  while read -r sts class replicas; do
    # shellcheck disable=SC2254
    case "$sts" in $pattern) echo "$sts $class $replicas" >> "$WORKDIR/sel.list"; continue ;; esac
    # shellcheck disable=SC2254
    case "$class" in $pattern) echo "$sts $class $replicas" >> "$WORKDIR/sel.list" ;; esac
  done < "$WORKDIR/all.list"
  [ -s "$WORKDIR/sel.list" ] || die "no managed StatefulSet matches '$pattern'"
  acquire_lock
  # Pinot pods that do not run their StatefulSet's image (a stopped rollback
  # or upgrade: helm moved the spec, the pods kept theirs) come back on the
  # spec's image: the same segment layout check as a rollback first.
  # The same for pack segments, against PACK_VERSION.
  if awk '$2 ~ /^pinot-/ { f = 1 } END { exit !f }' "$WORKDIR/sel.list"; then
    local rv="" min
    for min in "$SEGMENT_LAYOUT_VERSION" "$PACK_VERSION"; do
      pinot_restart_may_downgrade "$min" || continue
      rv=""
      if [ -n "$RESTART_REV" ] && revision_pinot_images "$RESTART_REV"; then rv="$(revision_version "$RESTART_REV")" || rv=""; fi
      if [ "$min" = "$SEGMENT_LAYOUT_VERSION" ]; then
        segment_layout_check restart "$(installed_version 2>/dev/null || true)" "$rv" \
          "the StatefulSets' pinot image (revision ${RESTART_REV:-unknown}, chart ${rv:-of unknown version})" \
          "${RESTART_REV:+$WORKDIR/rev-$RESTART_REV}" "$0 restart \"$pattern\" [your usual options]" "$RESTART_REV"
      else
        pack_census_check restart "$(installed_version 2>/dev/null || true)" "$rv" \
          "the StatefulSets' pinot image (revision ${RESTART_REV:-unknown}, chart ${rv:-of unknown version})" \
          "${RESTART_REV:+$WORKDIR/rev-$RESTART_REV}" "$0 restart \"$pattern\" [your usual options]" "$RESTART_REV"
      fi
    done
  fi
  # 'restart' implies the user wants a restart even if revisions are current.
  FORCE_GLOBS="$FORCE_GLOBS $pattern"
  # An ad-hoc restart of a running cluster has no mixed-version window to
  # shorten: everything rolls one pod at a time unless --recreate /
  # --recreate-together asks otherwise.
  DEFAULT_RECREATE_CLASSES=""
  # shellcheck disable=SC2086
  restart_from_list "$WORKDIR/sel.list" $CLASS_ORDER
}

cmd_rollback() {
  local revision="${1:-}" target_rev orchestrated=true
  need kubectl; need helm; need jq
  # Resolve the target revision (helm defaults to previous) and check
  # whether its manifest carries OnDelete. Rolling back to a revision from
  # the pre-orchestrator era re-applies RollingUpdate strategies AND new
  # pod templates in one shot -- kubernetes rolls everything concurrently
  # (plain helm behavior) and the ordered-restart phases have nothing to do.
  # Lock BEFORE resolving the implicit target: a concurrent upgrade could
  # commit a new revision between the history read and the rollback,
  # silently changing which revision "previous" refers to.
  acquire_lock
  if [ -n "$revision" ]; then target_rev="$revision"
  else target_rev="$(helm history "$RELEASE" -n "$NAMESPACE" -o json | jq -r '.[-2].revision // empty')"
  fi
  [ -n "$target_rev" ] || die "no previous revision to roll back to (helm history shows a single revision)"
  # Capture to a file: piping into grep -q under pipefail can SIGPIPE
  # helm and misclassify the target; a read error must abort, not
  # silently downgrade to unorchestrated behavior.
  helm get manifest "$RELEASE" -n "$NAMESPACE" --revision "$target_rev" \
    > "$WORKDIR/target-manifest.yaml" 2>"$WORKDIR/manifest.err" \
    || die "cannot read manifest for revision $target_rev: $(tail -1 "$WORKDIR/manifest.err" 2>/dev/null)"
  split_manifest "$WORKDIR/target-manifest.yaml" "$WORKDIR/target"
  # Before anything touches the cluster: refuse while ZooKeeper holds a
  # segment layout the target's pinot may not read (a target below 4.4.1 or
  # of unknown version, whatever the installed version says, or another
  # pinot image; see segment_layout_check). A rollback is never a fresh
  # install.
  local current_version target_version
  current_version="$(installed_version)" || exit 1
  target_version="$(revision_version "$target_rev")" || die "cannot read helm history for revision $target_rev"
  segment_layout_check rollback "$current_version" "$target_version" \
    "revision $target_rev (chart ${target_version:-of unknown version})" "$WORKDIR/target" \
    "$0 rollback $target_rev [your usual options]" "$target_rev"
  # And while pinot holds pack segments (segment format v4) that a target
  # below PACK_VERSION cannot load (see pack_census_check).
  pack_census_check rollback "$current_version" "$target_version" \
    "revision $target_rev (chart ${target_version:-of unknown version})" "$WORKDIR/target" \
    "$0 rollback $target_rev [your usual options]" "$target_rev"
  # Classify per managed StatefulSet, not by a manifest-wide grep: a mixed
  # target (some tiers OnDelete, some not) or a stray OnDelete string in an
  # unrelated resource must not count as orchestrated. Ambiguity is treated
  # conservatively as unorchestrated.
  discover_sts > "$WORKDIR/pre-sts.list"
  [ -s "$WORKDIR/pre-sts.list" ] || die "no managed StatefulSets discovered for release '$RELEASE' -- refusing to roll back (discovery/label contract changed?)"
  local msts found=false
  orchestrated=true
  while read -r msts class replicas; do
    if [ -f "$WORKDIR/target/StatefulSet.$msts.yaml" ]; then
      found=true
      grep -q 'type: OnDelete' "$WORKDIR/target/StatefulSet.$msts.yaml" || orchestrated=false
    fi
  done < "$WORKDIR/pre-sts.list"
  [ "$found" = true ] || orchestrated=false
  if [ "$orchestrated" = false ]; then
    warn "revision $target_rev predates the orchestrator (managed StatefulSets not uniformly OnDelete):"
    warn "helm will roll all components concurrently, like a plain 'helm rollback'"
  fi
  # Before helm rollback restarts anything (metrics-transformer included).
  rollup_topic_reset "$target_rev"
  log "Rolling back release $RELEASE (revision: $target_rev)"
  delete_stale_jobs
  snapshot_schemas "$WORKDIR/schemas.pre"
  if [ "$orchestrated" = true ]; then
    pin_strategies "$WORKDIR/pre-sts.list"   # helm won't reassert an unchanged field
  fi
  # Pass the resolved revision explicitly: it was determined under the
  # lock, so helm cannot re-resolve "previous" to something newer.
  helm rollback "$RELEASE" "$target_rev" -n "$NAMESPACE"
  wait_for_jobs "$INFRA_JOB_GLOBS"
  if [ "$orchestrated" = false ]; then
    wait_for_jobs "$SETUP_JOB_GLOBS"
    # Kubernetes is rolling everything itself; wait for convergence and
    # propagate failure so automation cannot mistake a stuck rollback
    # for success.
    log "Waiting for RollingUpdate convergence (unorchestrated rollback)"
    local sdeadline=$(( $(date +%s) + POD_TIMEOUT ))
    until cmd_status >/dev/null 2>&1; do
      [ "$(date +%s)" -ge "$sdeadline" ] && { cmd_status || true; die "rollback did not converge within ${POD_TIMEOUT}s"; }
      sleep 15
    done
    # Schema parity with the orchestrated path: a schema-only rollback
    # leaves server pod templates unchanged, so RollingUpdate never cycles
    # them and consuming segments keep the pre-rollback schema. Deleting
    # the pods under RollingUpdate recreates them on the same (rolled-back)
    # spec, which is exactly the restart needed.
    snapshot_schemas "$WORKDIR/schemas.post"
    if ! cmp -s "$WORKDIR/schemas.pre" "$WORKDIR/schemas.post"; then
      log "Pinot schema ConfigMaps changed by rollback -- restarting servers"
      DISCOVERED="$WORKDIR/pre-sts.list"
      FORCE_GLOBS="$FORCE_GLOBS pinot-server-realtime pinot-server-offline"
      run_restart_classes pinot-server-realtime pinot-server-offline
    fi
    cmd_status
    return 0
  fi
  log "Restarting components onto rolled-back revision"
  plan_restarts
  # Re-check the segment layout and the pack census just before the first
  # pinot pod restarts onto the target (the controllers ran the current
  # image until then).
  [ "$SEGMENT_LAYOUT_CHECKED" = false ] && [ "$PACK_CENSUS_CHECKED" = false ] \
    || PRE_PINOT_RESTART_HOOK=pinot_restart_recheck_hook
  # shellcheck disable=SC2086
  run_restart_classes $PRE_SETUP_CLASSES
  wait_for_scale_up
  wait_for_jobs "$SETUP_JOB_GLOBS"
  snapshot_schemas "$WORKDIR/schemas.post"
  if ! cmp -s "$WORKDIR/schemas.pre" "$WORKDIR/schemas.post"; then
    log "Pinot schema ConfigMaps changed by rollback -- forcing server restart"
    FORCE_GLOBS="$FORCE_GLOBS pinot-server-realtime pinot-server-offline"
  fi
  # Same checks as upgrade: the controllers were just restarted too.
  log "Waiting for every lead-controller partition before restarting servers"
  wait_lead_controllers
  # shellcheck disable=SC2086
  run_restart_classes $ROLLBACK_POST_SETUP_CLASSES
  error_segment_gate
  cmd_status
  revert_strategies
}

# ---------------------------------------------------------------------------
# zk-check: the segment layout check with every pinot instance down
# ---------------------------------------------------------------------------

# The check of docs/segment-chunks-design.md ("Before any rollback: check
# for chunks", the zkCli variant "With every Pinot instance down"), for one
# pinot cluster: the same reads as segment_layout_scan, made with zkCli.sh
# in the ZooKeeper pod <zk-pod>, so no controller has to run. Prints one
# line per thing left and exits 2, or prints the OK line and exits 0; any
# other exit is a read that failed (never clean). <root> is the chroot of
# controller.zk.str ("" for none).
zk_check_cluster() ( # <zk-pod> <root> <cluster>
  set -euo pipefail
  ZKPOD="$1"; C="${2%/}/$3"; C="${C#/}"
  CHUNK="$SEGMENT_CHUNK_RE"
  zkc() {
    kubectl -n "$NAMESPACE" exec "$ZKPOD" -- env CLIENT_JVMFLAGS=-Djute.maxbuffer=67108864 \
      zkCli.sh -server localhost:2181 -waitforconnection -timeout 30000 "$@"
  }
  zk_get() {
    local out err rc=0; err=$(mktemp)
    out=$(zkc "$1" "$2" 2>"$err") || rc=$?
    if [ "$rc" != 0 ]; then
      if [ "${3:-}" = gone_ok ] && grep -qxF "Node does not exist: $2" "$err"; then rm -f "$err"; return 3; fi
      echo "FAILED: $1 $2: exit $rc: $(head -c 300 "$err")" >&2; rm -f "$err"; return 1
    fi
    rm -f "$err"
    grep -Ev '^(Connecting to |WATCHER::$|WatchedEvent |[0-9]{4}-[0-9]{2}-[0-9]{2}[ T]|$)' <<<"$out" || true
  }
  ls_zk() {
    local out rc=0
    out=$(zk_get ls "$1" "${2:-}") || rc=$?
    if [ "$rc" = 3 ]; then return 0; fi
    if [ "$rc" != 0 ]; then return 1; fi
    if [ "$(grep -c '' <<<"$out")" != 1 ] || ! grep -qxE '\[.*\]' <<<"$out"; then
      echo "FAILED: ls $1: not one listing: ${out:0:200}" >&2; return 1
    fi
    awk '{ n = split(substr($0, 2, length($0) - 2), a, ", "); for (i = 1; i <= n; i++) if (a[i] != "") print a[i] }' \
      <<<"$out"
  }
  zk_read() {
    local out rc=0
    out=$(zk_get get "$1" "${4:-}") || rc=$?
    if [ "$rc" = 3 ]; then return 0; fi
    if [ "$rc" != 0 ]; then return 1; fi
    if ! jq -se "length == 1 and (.[0] | $2)" >/dev/null 2>&1 <<<"$out"; then
      echo "FAILED: get $1: not the JSON expected: ${out:0:200}" >&2; return 1
    fi
    jq -r "$3" <<<"$out"
  }
  resources_zk() {
    local ids id
    ids=$(ls_zk "$1" "${2:-}") || return 1
    for id in $ids; do
      zk_read "$1/$id" 'type == "object"' '.simpleFields.RESOURCE_NAME // empty' gone_ok || return 1
    done
  }
  found=""
  for d in IDEALSTATES EXTERNALVIEW; do
    names=$(ls_zk "/$C/$d") || exit 1
    found+=$(grep -E "$CHUNK" <<<"$names" | sed "s|^|$d |" || true)$'\n'
  done
  instances=$(ls_zk "/$C/INSTANCES") || exit 1
  [ -n "$instances" ] || { echo "FAILED: no instance listed" >&2; exit 1; }
  for i in $instances; do
    sessions=$(ls_zk "/$C/INSTANCES/$i/CURRENTSTATES" gone_ok) || exit 1
    for s in $sessions; do
      names=$(ls_zk "/$C/INSTANCES/$i/CURRENTSTATES/$s" gone_ok) || exit 1
      found+=$(grep -E "$CHUNK" <<<"$names" | sed "s|^|$i CURRENTSTATE |" || true)$'\n'
    done
    names=$(resources_zk "/$C/INSTANCES/$i/MESSAGES" gone_ok) || exit 1
    found+=$(grep -E "$CHUNK" <<<"$names" | sed "s|^|$i MESSAGE |" || true)$'\n'
  done
  records=$(ls_zk "/$C/PROPERTYSTORE/SEGMENTS_BUCKETED" gone_ok) || exit 1
  for t in $records; do
    state=$(zk_read "/$C/PROPERTYSTORE/SEGMENTS_BUCKETED/$t" \
      'type == "object" and (.simpleFields | type == "object")' '.simpleFields["segmentMetadata.state"] // "none"') \
      || exit 1
    case "$state" in flat|deleted) ;; *) found+="$t SEGMENTS_BUCKETED $state"$'\n' ;; esac
  done
  found=$(grep -v '^$' <<<"$found" || true)
  if [ -n "$found" ]; then echo "$found"; exit 2; fi
  echo "OK: nothing names a chunk and no metadata is in buckets"
)

# zk-check: runs zk_check_cluster for every pinot cluster of the release
# (one per pinot controller StatefulSet, scaled down or not), reading its
# ZooKeeper and cluster name from the controller's config map
# (controller.zk.str, controller.helix.cluster.name) and using pod 0 of the
# zookeeper StatefulSet of the release that zk.str names. Ends with the OK
# line (exit 0) only when every cluster is clean; exit 2 when something is
# left (listed, prefixed by the controller); exit 1 when any read failed.
cmd_zk_check() {
  local ctrls ctrl conf zkstr cluster host root zkpod out rc l worst=0
  need kubectl; need jq
  discover_sts > "$WORKDIR/zkc-sts.list" || die "cannot list the StatefulSets"
  ctrls="$(awk '$2 == "pinot-controller" { print $1 }' "$WORKDIR/zkc-sts.list")"
  [ -n "$ctrls" ] || die "no pinot controller StatefulSet found for release '$RELEASE'"
  for ctrl in $ctrls; do
    conf="$(kubectl -n "$NAMESPACE" get cm "$ctrl-config" -o jsonpath='{.data.pinot-controller\.conf}' 2>/dev/null)" \
      || { warn "$ctrl: cannot read config map $ctrl-config"; worst=1; continue; }
    zkstr="$(sed -n 's/^controller\.zk\.str=[[:space:]]*//p' <<<"$conf" | tail -1 | tr -d '\r ')"
    cluster="$(sed -n 's/^controller\.helix\.cluster\.name=[[:space:]]*//p' <<<"$conf" | tail -1 | tr -d '\r ')"
    if [ -z "$zkstr" ] || [ -z "$cluster" ]; then
      warn "$ctrl: no controller.zk.str or controller.helix.cluster.name in $ctrl-config"; worst=1; continue
    fi
    root=""; case "$zkstr" in */*) root="/${zkstr#*/}" ;; esac
    host="${zkstr%%/*}"; host="${host%%,*}"; host="${host%%:*}"; host="${host%%.*}"
    zkpod="$(awk -v h="$host" '$2 == "zookeeper" && (h == $1 || h == $1 "-headless" || h == $1 "-hs") { print $1 "-0"; exit }' \
      "$WORKDIR/zkc-sts.list")"
    if [ -z "$zkpod" ]; then
      warn "$ctrl: no zookeeper StatefulSet of the release matches controller.zk.str=$zkstr: run the zkCli check of docs/segment-chunks-design.md by hand"
      worst=1; continue
    fi
    log "$ctrl: checking cluster $cluster in ZooKeeper through $zkpod (zkCli; a second or so a read)"
    rc=0; out="$(zk_check_cluster "$zkpod" "$root" "$cluster")" || rc=$?
    case "$rc" in
      0) info "$ctrl: $out" ;;
      2) while IFS= read -r l; do echo "$ctrl: $l"; done <<<"$out"; [ "$worst" = 1 ] || worst=2 ;;
      *) warn "$ctrl: the check could not be completed (exit $rc): fix the cause and run it again"; worst=1 ;;
    esac
  done
  case "$worst" in
    0) echo "OK: nothing names a chunk and no metadata is in buckets"; return 0 ;;
    2) warn "the pinot $SEGMENT_LAYOUT_VERSION segment layout is still in ZooKeeper (listed above): not safe to roll back"; exit 2 ;;
    *) die "the check could not be completed for every pinot cluster: it does not count as clean" ;;
  esac
}

cmd_flush_rollup() {
  need kubectl; need jq
  acquire_lock
  flush_rollup || die "$ROLLUP_TABLE flush did not finish -- see the messages above"
  log "$ROLLUP_TABLE flush complete."
}

cmd_run_job() {
  local job="${1:-}"
  [ -n "$job" ] || die "usage: $0 run-job <job-name> [options]"
  need kubectl; need helm
  acquire_lock
  log "Extracting job $job from the live release manifest (helm get manifest)"
  reapply_job "$job"
  local deadline jout; deadline=$(( $(date +%s) + JOB_TIMEOUT ))
  while :; do
    # Single call for existence + conditions; we just created this job, so
    # NotFound here means it completed and hit ttlSecondsAfterFinished
    # between polls -- success, not failure.
    if ! jout="$(kubectl -n "$NAMESPACE" get job "$job" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}' 2>"$WORKDIR/jobget.err")"; then
      grep -qi 'notfound\|not found' "$WORKDIR/jobget.err" && { info "$job: gone (completed + TTL-collected)"; break; }
      [ "$(date +%s)" -ge "$deadline" ] && die "cannot read job $job: $(tail -1 "$WORKDIR/jobget.err" 2>/dev/null)"
      sleep 10; continue
    fi
    case " $jout " in
      *" Failed=True "*)   die "job $job failed -- kubectl -n $NAMESPACE logs job/$job --all-containers" ;;
      *" Complete=True "*) break ;;
    esac
    [ "$(date +%s)" -ge "$deadline" ] && die "timed out waiting for job $job"
    sleep 10
  done
  info "$job complete"
  # shellcheck disable=SC2254
  case "$job" in kfuse-setup-pinot*)
    warn "setup-pinot applies schemas/table configs; if schemas changed, restart the servers so consuming segments pick them up:"
    warn "  $0 restart 'pinot-server-*' -n $NAMESPACE"
  ;; esac
}

case "$COMMAND" in
  upgrade)  cmd_upgrade "$@" ;;
  status)   cmd_status "$@" ;;
  restart)  cmd_restart "$@" ;;
  rollback) cmd_rollback "$@" ;;
  run-job)  cmd_run_job "$@" ;;
  flush-rollup) cmd_flush_rollup "$@" ;;
  zk-check) cmd_zk_check "$@" ;;
  -h|--help|help) usage 0 ;;
  *) die "unknown command: $COMMAND (see --help)" ;;
esac
