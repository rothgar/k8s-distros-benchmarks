#!/usr/bin/env bash
# ==============================================================================
# run.sh — the whole comparison: images up, distros provisioned, each left idle
# for the measured window, metrics collected, report printed.
#
#   bench/run.sh                            # all eight, 10m settle + 60m idle (~10-11h)
#   bench/run.sh --distros=kubeadm,talos    # a slice
#   bench/run.sh --quick                    # 5m settle + 15m idle, to prove the plumbing
#   bench/run.sh --idle=30 --settle=5       # explicit window lengths, in minutes
#   bench/run.sh --parallel                 # idle them together (needs host CPU/RAM to spare)
#   bench/run.sh --runs=3                   # average each distro over 3 idle windows
#   bench/run.sh --datastore=etcd           # move every distro that can choose onto etcd
#                                           #   (the blog's criteria; changes k0s and Kairos)
#   bench/run.sh --load                     # also measure a load window (bench/load.sh)
#   bench/run.sh --load-only                # the load window only, no idle window
#   bench/run.sh --no-teardown              # leave the VMs up for inspection
#   bench/run.sh --no-fetch                 # do not check/download base images
#   bench/run.sh --no-observe               # Prometheus is managed somewhere else
#
# Exploratory rows come from the environment, never from the lock; each records
# a variant label and report.py keeps them apart (publish with --variant default):
#
#   BENCH_OVERRIDE_TALOS_VERSION=v1.15.0-beta.0 bench/run.sh --distros=talos
#   BENCH_TALOS_EXTRA_KERNEL_ARGS=console=ttyS0,talos.dashboard.disabled=1 bench/run.sh --distros=talos
#
# Method, fairness rules and known limits: bench/README.md.
# ==============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

require_versions
require_kvm
need_cmd docker jq

SELECTED=("${DISTROS[@]}")
PARALLEL=0 TEARDOWN=1 FETCH=1 OBSERVE=1 RUNS=1 LOAD=0
LOAD_PODS="${BENCH_LOAD_PODS:-50}"        # pods total; one is the untimed warmup
LOAD_WINDOW="${BENCH_LOAD_WINDOW:-600}"   # seconds measured, from last-pod-Ready

for a in "$@"; do
  case "$a" in
    --distros=*) IFS=, read -r -a SELECTED <<< "${a#*=}" ;;
    --parallel) PARALLEL=1 ;;
    --no-teardown) TEARDOWN=0 ;;
    --no-fetch) FETCH=0 ;;
    --no-observe) OBSERVE=0 ;;
    --runs=*) RUNS="${a#*=}" ;;
    --idle=*) IDLE_MINUTES="${a#*=}" ;;
    --settle=*) SETTLE_MINUTES="${a#*=}" ;;
    --quick) SETTLE_MINUTES=5; IDLE_MINUTES=15 ;;
    --datastore=*) DATASTORE="${a#*=}" ;;
    --load) LOAD=1 ;;
    --load-only) LOAD=1; IDLE_MINUTES=0; export BENCH_LOAD_ONLY=1 ;;
    -h|--help) usage 0 ;;
    *) die "unknown argument: $a" ;;
  esac
done

for d in "${SELECTED[@]}"; do valid_distro "$d" || die "unknown distro '$d' (want: ${ALL_DISTROS[*]})"; done
[ "$LOAD" = 1 ] || [ "$IDLE_MINUTES" -gt 0 ] || die "nothing to measure — idle is 0 and --load was not given"

# Exported because provision.sh and collect.sh source lib.sh in their own
# processes: they must install and report the datastore this suite asked for.
validate_datastore
export BENCH_DATASTORE="$DATASTORE"

RUN_ID="$(runid)"
export BENCH_RUN_ID="$RUN_ID"
mkdir -p "$RESULTS_DIR" "$TARGETS_DIR"

log "run $RUN_ID: ${#SELECTED[@]} distros (${SELECTED[*]}), Kubernetes $(lock_get K8S_MINOR)"
log "VM shape: ${VM_CPUS} vCPU / ${VM_MEMORY} MB / ${VM_DISK} disk; settle ${SETTLE_MINUTES}m + idle ${IDLE_MINUTES}m"
if [ "$DATASTORE" = etcd ]; then
  log "datastore: etcd everywhere it can be — this is the blog's comparison; Kairos and k0s switch, the rest already run it (RKE2 ships a standalone etcd, so its etcd mode is a no-op)"
else
  log "datastore: each distro's own default, which for k0s and Kairos means SQLite behind Kine (report.py --datastore etcd for the like-for-like table)"
fi
if [ -n "$(active_overrides)" ]; then
  log "WARN overrides: $(active_overrides | paste -sd' ' -) — these rows are variants, not the pinned configuration"
  log "       versions.lock.json is untouched; report.py keeps them apart (publish with --variant default)"
fi
if [ "$PARALLEL" = 1 ]; then
  log "parallel idle: ${#SELECTED[@]} VMs at once — only fair if the host has $((${#SELECTED[@]} * VM_CPUS)) vCPU and $((${#SELECTED[@]} * VM_MEMORY)) MB free, otherwise host contention becomes the measurement"
  export BENCH_PARALLEL=1 BENCH_PARALLEL_N="${#SELECTED[@]}"
fi

# ---------------------------------------------------------------------------
# prep
# ---------------------------------------------------------------------------
PROM_IMAGE="$(lock_get PROMETHEUS_IMAGE)"
[ -n "$PROM_IMAGE" ] && [ -n "$(lock_get GRAFANA_IMAGE)" ] \
  || die "versions.lock.json has no PROMETHEUS_IMAGE/GRAFANA_IMAGE — run: make versions-refresh"
log "observers pinned: prometheus=$PROM_IMAGE grafana=$(lock_get GRAFANA_IMAGE) node_exporter=$(lock_get NODE_EXPORTER_IMAGE)"

if [ "$OBSERVE" = 1 ]; then
  prom_ready || die "Prometheus is not answering on $PROM_URL — run: make bench-observe"
  # Recreate the observers instead of reusing them: the targets bind mount is
  # pinned to the directory that existed at container creation, and an old TSDB
  # carries series from earlier runs that could be averaged into this one's rows.
  if compose ps --status running --services 2>/dev/null | grep -qx prometheus; then
    log "recreating the observer stack (fresh target mount, empty TSDB for this run)"
    compose up -d --force-recreate prometheus grafana >/dev/null 2>&1 \
      || warn "could not recreate the observers — reusing the running ones"
    wait_until 30 1 prom_ready || true
    # pinned on paper is not pinned in the container: say what is actually running
    prom_cid="$(compose ps -q prometheus 2>/dev/null | head -1)"
    if [ -n "$prom_cid" ]; then
      prom_run="$(docker inspect --format '{{.Config.Image}}' "$prom_cid" 2>/dev/null || true)"
      [ "$prom_run" = "$PROM_IMAGE" ] \
        || warn "Prometheus is running '${prom_run:-nothing}', not the pinned $PROM_IMAGE — the measurement stack must not float between runs (docker compose up -d --force-recreate prometheus)"
    fi
  fi
fi

if [ "$FETCH" = 1 ]; then
  "$BENCH_DIR/fetch-images.sh"
else
  for d in "${SELECTED[@]}"; do require_base_image "$(distro_os "$d")" >/dev/null; done
fi

# stale targets from an earlier run would be scraped alongside this one
rm -f "$TARGETS_DIR"/*.json 2>/dev/null || true

# ---------------------------------------------------------------------------
# one leg
# ---------------------------------------------------------------------------
provision_one() {
  log "=== $1: provisioning ==="
  BENCH_SETTLE="$SETTLE_MINUTES" BENCH_IDLE="$IDLE_MINUTES" "$BENCH_DIR/provision.sh" "$1"
}

# Both windows are derived from the same instant — the ready marker plus the
# settle period — so the idle and load rows of a leg agree on where they begin.
window_start() { # distro -> epoch seconds
  local ready; ready="$(state_dir "$1")/ready"
  [ -f "$ready" ] || die "$1: no ready marker"
  echo $(( $(to_epoch "$(jq -r .ready_at "$ready")") + $(jq -r .settle_minutes "$ready") * 60 ))
}

sleep_until() { # epoch message
  local left=$(( $1 - $(date +%s) ))
  if [ "$left" -gt 0 ]; then log "$2 (${left}s)"; sleep "$left"; fi
}

# A leg counts as measured only if its row exists and parses, whatever the
# collector's exit code claims.
row_ok() { # distro row.json
  if [ ! -s "$2" ]; then
    err "$1: the collector exited cleanly but wrote no row ($2) — not measured; bench/vm.sh logs $1"
    return 1
  fi
  jq -e '.distro and .metrics' "$2" >/dev/null 2>&1 \
    || { err "$1: row $2 is not a valid measurement — not measured"; return 1; }
}

# Load row first, so it is not delayed by the idle wait. Note the idle window is
# counted from the ready marker, so with --load it overlaps the burst.
collect_all() { # distro run_n
  local d="$1" out="$RESULTS_DIR/$1-$RUN_ID-r$2"
  if [ "$LOAD" = 1 ]; then
    sleep_until "$(window_start "$d")" "$d: settling before the load phase"
    BENCH_LOAD_PODS="$LOAD_PODS" BENCH_LOAD_WINDOW="$LOAD_WINDOW" \
      "$BENCH_DIR/load.sh" "$d" --out "$out-load.json" || return 1
    row_ok "$d" "$out-load.json" || return 1
    log "$d: collected load run $2"
  fi
  if [ "$IDLE_MINUTES" -gt 0 ]; then
    sleep_until "$(( $(window_start "$d") + IDLE_MINUTES * 60 ))" \
      "$d: idle window — no ssh, no API calls, nothing but the scrape"
    "$BENCH_DIR/collect.sh" "$d" --phase idle --out "$out.json" >/dev/null || return 1
    row_ok "$d" "$out.json" || return 1
    log "$d: collected run $2"
  fi
}

# ---------------------------------------------------------------------------
# the suite
# ---------------------------------------------------------------------------
# One distro failing must not cost the whole night: failures are recorded,
# reported at the end, and reflected in the exit status.
started=$SECONDS
ok=() failed=()
for run_n in $(seq 1 "$RUNS"); do
  if [ "$PARALLEL" = 1 ]; then
    provisioned=()
    for d in "${SELECTED[@]}"; do
      if provision_one "$d"; then provisioned+=("$d"); else failed+=("run $run_n: $d (provision)"); fi
    done
    declare -A legpid=()
    for d in "${provisioned[@]}"; do
      collect_all "$d" "$run_n" & legpid["$d"]=$!
    done
    for d in "${!legpid[@]}"; do   # wait by pid, so a failure names its distro
      if wait "${legpid[$d]}"; then ok+=("$d"); else failed+=("run $run_n: $d (collect)"); fi
    done
    unset legpid
  else
    for d in "${SELECTED[@]}"; do
      if provision_one "$d" && collect_all "$d" "$run_n"; then
        ok+=("$d")
      else
        failed+=("run $run_n: $d")
        err "$d: leg failed (run $run_n) — continuing; the reason is in the log above, and bench/vm.sh logs $d has the VM's side"
        "$BENCH_DIR/vm.sh" down "$d" >/dev/null 2>&1 || true
      fi
      [ "$TEARDOWN" = 1 ] && "$BENCH_DIR/vm.sh" down "$d"
    done
  fi
done

if [ "$TEARDOWN" = 1 ] && [ "$PARALLEL" = 1 ]; then
  "$BENCH_DIR/vm.sh" down --all
fi

log "suite finished in $(dur "$((SECONDS - started))")"
echo
# Print the table this suite produced: a --load-only run has no idle rows. Leg
# failures decide the exit status, not the report's.
report=("$BENCH_DIR/report.py" --results "$RESULTS_DIR" --run-id "$RUN_ID" --baseline kubeadm)
[ "$IDLE_MINUTES" -gt 0 ] || report+=(--load)
"${report[@]}" || true
echo

if [ "${#failed[@]}" -gt 0 ]; then
  err "${#failed[@]} leg(s) produced no row: ${failed[*]}"
  retry="$(printf '%s\n' "${failed[@]}" | sed 's/^run [0-9]*: //; s/ (.*//' | sort -u | paste -sd, -)"
  extra=""
  [ "$DATASTORE" = etcd ] && extra=" --datastore=etcd"   # or the retry quietly measures sqlite rows
  log "retry just those: bench/run.sh --distros=$retry$extra"
  exit 1
fi
log "all ${#SELECTED[@]} distros measured (${#ok[@]} leg(s) across $RUNS run(s))"
log "markdown version: bench/report.py --format markdown"
