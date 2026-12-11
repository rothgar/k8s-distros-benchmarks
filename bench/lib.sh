#!/usr/bin/env bash
# ==============================================================================
# lib.sh — shared helpers for the benchmark harness. Source it, don't run it.
#
#   bench/.state/<distro>/disk.qcow2     copy-on-write overlay over the golden image
#   bench/.state/<distro>/vm.pid         QEMU pid (from -pidfile)
#   bench/.state/<distro>/serial.log     guest console, for post-mortems
#   bench/.state/<distro>/meta.json      what provisioning observed about the node
#   bench/.state/<distro>/ready          written when a cluster is measured-ready
#   bench/results/<distro>-<runid>.json  one row; lives outside .state so it
#                                        survives teardown
# ==============================================================================
# shellcheck disable=SC2034
set -euo pipefail

# readlink, not `cd && pwd`: with CDPATH exported, cd prints the directory and
# the captured path gains a second line.
BENCH_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
ROOT_DIR="${BENCH_DIR%/*}"
STATE_DIR="${BENCH_STATE_DIR:-$BENCH_DIR/.state}"
RESULTS_DIR="${BENCH_RESULTS_DIR:-$BENCH_DIR/results}"
IMAGES_DIR="${BENCH_IMAGES_DIR:-$ROOT_DIR/images}"
TARGETS_DIR="$BENCH_DIR/observe/targets"
LOCK_FILE="$ROOT_DIR/versions.lock.json"
ENV_FILE="$ROOT_DIR/versions.env"

# The distros under test. Order matters: it is each distro's offset into the
# port blocks below, so any number of VMs can run side by side.
DISTROS=(kubeadm k3s k0s rke2 canonical talos kairos kinc)
# Single-node-only distros: measured the same way but never part of the main
# suite or its tables (no second server, no etcd, no scheduler). Run them by
# name: bench/run.sh --distros=kubesolo. Ports follow on after DISTROS.
SOLO_DISTROS=(kubesolo)
ALL_DISTROS=("${DISTROS[@]}" "${SOLO_DISTROS[@]}")
SSH_PORT_BASE="${BENCH_SSH_PORT_BASE:-2230}"
NODE_PORT_BASE="${BENCH_NODE_PORT_BASE:-9110}"
API_PORT_BASE="${BENCH_API_PORT_BASE:-6450}"
TALOS_API_PORT_BASE="${BENCH_TALOS_API_PORT_BASE:-50010}"

PROM_URL="${BENCH_PROM_URL:-http://127.0.0.1:9090}"
# How Prometheus reaches a VM's forwarded exporter port. The forward is on the
# HOST's loopback, so a containerised Prometheus needs host.docker.internal
# (mapped in observe/docker-compose.yaml); 127.0.0.1 would be its own loopback.
# Set BENCH_PROM_TARGET_HOST=127.0.0.1 if Prometheus runs on the host.
PROM_TARGET_HOST="${BENCH_PROM_TARGET_HOST:-host.docker.internal}"

SETTLE_MINUTES="${BENCH_SETTLE:-10}"   # let the install quiesce before the window
IDLE_MINUTES="${BENCH_IDLE:-60}"       # the measured window, per the blog
SSH_USER_UBUNTU=ubuntu
SSH_USER_TALOS=root
SSH_USER_KAIROS=kairos

# ---------------------------------------------------------------------------
# output
# ---------------------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] warn: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
# err is loud but keeps going (one failed leg must not end a suite); die is fatal.
err()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { printf '[%s] error: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }

# usage [exit-code] — print the calling script's header comment and exit.
usage() { awk 'NR>2{ if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-2}"; }

need_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "missing required command: $c"
  done
}

require_kvm() {
  [ -e /dev/kvm ] || die "/dev/kvm not present — the whole comparison collapses if QEMU silently falls back to TCG emulation, which inflates CPU usage by an order of magnitude"
  [ -r /dev/kvm ] && [ -w /dev/kvm ] || die "/dev/kvm is not readable/writable for $(id -un) — add yourself to the kvm group"
}

runid()    { date -u +%Y%m%d-%H%M%S; }
dur()      { printf '%dm%02ds' "$(($1 / 60))" "$(($1 % 60))"; }   # seconds -> 3m07s
to_epoch() { date -d "$1" +%s; }                                  # ISO-8601 -> epoch
to_iso()   { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }              # epoch -> ISO-8601

# wait_until TIMEOUT INTERVAL CMD... — poll CMD until it succeeds or TIMEOUT
# seconds pass. The seconds waited are left in WAITED either way.
wait_until() {
  local timeout="$1" every="$2"; shift 2
  WAITED=0
  while [ "$WAITED" -lt "$timeout" ]; do
    "$@" && return 0
    sleep "$every"; WAITED=$((WAITED + every))
  done
  return 1
}

# ---------------------------------------------------------------------------
# datastore mode
# ---------------------------------------------------------------------------
#   default — every distro keeps what it ships (k0s and Kairos: SQLite behind Kine)
#   etcd    — the distros that can choose are moved onto etcd, so rows compare
#             control plane against control plane
# There is no sqlite mode: Talos has etcd compiled in and Canonical removed
# k8s-dqlite in 1.36.
DATASTORE="${BENCH_DATASTORE:-default}"
validate_datastore() {
  case "$DATASTORE" in
    default|etcd) ;;
    *) die "datastore must be default or etcd, got '$DATASTORE'" ;;
  esac
}
validate_datastore

# ---------------------------------------------------------------------------
# versions
# ---------------------------------------------------------------------------
require_versions() {
  [ -f "$ROOT_DIR/versions.conf" ] || die "versions.conf missing"
  [ -f "$ENV_FILE" ] || die "versions.env missing — run: make versions-refresh"
  [ -f "$LOCK_FILE" ] || die "versions.lock.json missing — run: make versions-refresh"
  # versions.conf carries intent + VM shape, versions.env the resolved versions;
  # the generated file wins on collisions.
  # shellcheck source=/dev/null
  . "$ROOT_DIR/versions.conf"
  # shellcheck source=/dev/null
  . "$ENV_FILE"
  apply_overrides
}

# BENCH_OVERRIDE_<KEY>=value beats the lock for this process only and never
# writes to it: that is how an exploratory row (a Talos beta, say) is measured
# without rewriting the published pin. Overrides are recorded in the row and
# become part of its variant label.

# lock_declared KEY — what versions.lock.json pins, ignoring any override.
lock_declared() {
  jq -r --arg k "$1" '.values[$k].value // empty' "$LOCK_FILE" 2>/dev/null
}

# lock_get KEY — the version this run should use: the override, else the lock.
lock_get() {
  local ov="BENCH_OVERRIDE_$1"
  if [ -n "${!ov:-}" ]; then printf '%s' "${!ov}"; else lock_declared "$1"; fi
}

# active_overrides — the overrides in effect, as sorted KEY=value lines.
active_overrides() {
  local kv
  for kv in "${!BENCH_OVERRIDE_@}"; do
    printf '%s=%s\n' "${kv#BENCH_OVERRIDE_}" "${!kv}"
  done | sort
}

# apply_overrides — restate each override as the variable itself, so a script
# reading $TALOS_VERSION and one calling lock_get agree. Only keys already in
# the lock are accepted: unrestricted indirection would happily overwrite PATH.
apply_overrides() {
  local kv key
  for kv in "${!BENCH_OVERRIDE_@}"; do
    key="${kv#BENCH_OVERRIDE_}"
    if [ -z "$(lock_declared "$key")" ]; then
      warn "ignoring BENCH_OVERRIDE_$key: '$key' is not a key in versions.lock.json"
      unset "$kv"
      continue
    fi
    printf -v "$key" '%s' "${!kv}"
    log "override: $key=${!key} (lock has $(lock_declared "$key"))"
  done
}

# kairos_iso_url — where to fetch KAIROS_ISO_NAME from. Name and URL are separate
# lock keys, so overriding only the name must not leave the URL on the old image.
kairos_iso_url() {
  local iso url
  iso="$(lock_get KAIROS_ISO_NAME)"; url="$(lock_get KAIROS_ISO_URL)"
  case "$url" in
    */"$iso") printf '%s' "$url" ;;
    *)
      local old="$url"
      url="https://github.com/kairos-io/kairos/releases/download/$(lock_get KAIROS_VERSION)/$iso"
      warn "kairos: KAIROS_ISO_URL ('$(basename "${old:-<empty>}")') does not match KAIROS_ISO_NAME ('$iso') — fetching $url instead"
      printf '%s' "$url" ;;
  esac
}

# ---------------------------------------------------------------------------
# observers
# ---------------------------------------------------------------------------
# compose ARGS... — docker compose for the Prometheus/Grafana stack, always with
# the pinned image tags (the compose file refuses to render without them, so a
# recreate can never fall back to :latest).
compose() {
  PROMETHEUS_IMAGE="$(lock_get PROMETHEUS_IMAGE)" GRAFANA_IMAGE="$(lock_get GRAFANA_IMAGE)" \
    docker compose -f "$BENCH_DIR/observe/docker-compose.yaml" "$@"
}

prom_ready() { curl -fsS --max-time 5 "$PROM_URL/-/ready" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# distro registry
# ---------------------------------------------------------------------------
distro_index() {
  local i
  for i in "${!ALL_DISTROS[@]}"; do
    [ "${ALL_DISTROS[$i]}" = "$1" ] && { printf '%s' "$i"; return 0; }
  done
  return 1
}

valid_distro() { distro_index "$1" >/dev/null; }

# Ubuntu is the common base, as in the blog, except where the distro IS the OS.
distro_os() {
  case "$1" in
    kubeadm|k3s|k0s|rke2|canonical|kinc|kubesolo) printf 'ubuntu' ;;
    talos|kairos) printf '%s' "$1" ;;
    *) return 1 ;;
  esac
}

distro_ssh_user() {
  case "$(distro_os "$1")" in
    ubuntu) printf '%s' "$SSH_USER_UBUNTU" ;;
    talos)  printf '%s' "$SSH_USER_TALOS" ;;
    kairos) printf '%s' "$SSH_USER_KAIROS" ;;
  esac
}

distro_port() { # distro ssh|node|api|talos
  local idx base
  idx="$(distro_index "$1")" || die "unknown distro: $1"
  case "$2" in
    ssh)   base=$SSH_PORT_BASE ;;
    node)  base=$NODE_PORT_BASE ;;
    api)   base=$API_PORT_BASE ;;
    talos) base=$TALOS_API_PORT_BASE ;;
    *) die "unknown port role: $2" ;;
  esac
  printf '%s' "$((base + idx))"
}

# ---------------------------------------------------------------------------
# golden images — one immutable base per OS; every VM boots its own overlay
# ---------------------------------------------------------------------------
base_image() {
  case "$1" in
    ubuntu)  printf '%s/ubuntu-%s.img' "$IMAGES_DIR" "$(lock_get UBUNTU_SERIES)" ;;
    fcos)    printf '%s/fcos-%s.qcow2' "$IMAGES_DIR" "$(lock_get FCOS_VERSION)" ;;
    microos) printf '%s/microos-%s.qcow2' "$IMAGES_DIR" "$(lock_get MICROOS_VERSION)" ;;
    flatcar) printf '%s/flatcar-%s.iso' "$IMAGES_DIR" "$(lock_get FLATCAR_VERSION)" ;;
    talos)   printf '%s/talos-%s-metal.iso' "$IMAGES_DIR" "$(lock_get TALOS_VERSION)" ;;
    kairos)  printf '%s/%s' "$IMAGES_DIR" "$(lock_get KAIROS_ISO_NAME)" ;;
    *) return 1 ;;
  esac
}

require_base_image() {
  local img
  img="$(base_image "$1")" || die "unknown OS: $1"
  [ -s "$img" ] || die "missing base image $img — run: make bench-images"
  printf '%s' "$img"
}

# ---------------------------------------------------------------------------
# state
# ---------------------------------------------------------------------------
state_dir() { printf '%s/%s' "$STATE_DIR" "$1"; }

ensure_state_dir() {
  mkdir -p "$(state_dir "$1")"
  state_dir "$1"
}

vm_pid() {
  local pid
  pid="$(cat "$(state_dir "$1")/vm.pid" 2>/dev/null)" || return 1
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 1
  printf '%s' "$pid"
}

vm_running() { vm_pid "$1" >/dev/null 2>&1; }

# record_meta distro json — merge a JSON fragment into <state>/meta.json
record_meta() {
  local f; f="$(state_dir "$1")/meta.json"
  [ -f "$f" ] || echo '{}' > "$f"
  jq -s '.[0] * .[1]' "$f" <(printf '%s' "$2") > "$f.tmp" && mv "$f.tmp" "$f"
}

meta_get() { # distro key
  local f; f="$(state_dir "$1")/meta.json"
  [ -f "$f" ] || return 1
  jq -r --arg k "$2" '.[$k] // empty' "$f"
}

# ---------------------------------------------------------------------------
# ssh
# ---------------------------------------------------------------------------
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes)
ssh_key()    { printf '%s' "${BENCH_SSH_KEY:-$HOME/.ssh/id_rsa}"; }
ssh_pubkey() { cat "$(ssh_key).pub"; }

vm_ssh() { # distro command...
  local d="$1"; shift
  ssh "${SSH_OPTS[@]}" -i "$(ssh_key)" -p "$(distro_port "$d" ssh)" \
    "$(distro_ssh_user "$d")@127.0.0.1" "$@"
}

vm_scp() { # distro src dest
  scp "${SSH_OPTS[@]}" -i "$(ssh_key)" -P "$(distro_port "$1" ssh)" -q \
    "$2" "$(distro_ssh_user "$1")@127.0.0.1:$3"
}

# vm_run distro command... — as root on Ubuntu; Talos/Kairos commands sudo themselves
vm_run() {
  local d="$1"; shift
  case "$(distro_os "$d")" in
    ubuntu) vm_ssh "$d" "sudo -n bash -c $(printf '%q' "$*")" ;;
    *)      vm_ssh "$d" "bash -c $(printf '%q' "$*")" ;;
  esac
}

wait_for_ssh() { # distro [timeout_seconds]
  local d="$1" timeout="${2:-300}" waited=0
  while [ "$waited" -lt "$timeout" ]; do
    vm_ssh "$d" true >/dev/null 2>&1 \
      && { log "$d: ssh up on :$(distro_port "$d" ssh) after ${waited}s"; return 0; }
    vm_running "$d" || { warn "$d: QEMU exited while waiting for ssh — bench/vm.sh logs $d"; return 1; }
    sleep 5; waited=$((waited + 5))
  done
  warn "$d: ssh not up after ${timeout}s — bench/vm.sh logs $d"
  return 1
}

# make_seed_iso DIR — pack DIR/seed/{meta-data,user-data} into a cloud-init
# cidata ISO at DIR/seed.iso and print its path.
make_seed_iso() {
  local iso="$1/seed.iso"
  if [ ! -s "$iso" ] || [ "${BENCH_FORCE_SEED:-0}" = 1 ]; then
    need_cmd mkisofs
    rm -f "$iso"
    mkisofs -quiet -o "$iso" -V cidata -r -J "$1/seed" >/dev/null
  fi
  printf '%s' "$iso"
}

# ---------------------------------------------------------------------------
# kubectl, wherever it lives
# ---------------------------------------------------------------------------
# Each distro script defines guest_kubectl (run over ssh inside the VM) or, for
# Talos which has no ssh, host_kubectl_prefix (the host's kubectl through the
# forwarded API). Everything that drives a cluster goes through this function.
run_kubectl() { # distro "kubectl args as one string" [stdin-file]
  local args="$2" stdin="${3:-}" run=(vm_run "$1") pre
  if declare -F host_kubectl_prefix >/dev/null 2>&1; then
    run=(bash -c); pre="$(host_kubectl_prefix)"
  else
    pre="$(guest_kubectl)"
  fi
  if [ -n "$stdin" ]; then "${run[@]}" "$pre $args" < "$stdin"
  else "${run[@]}" "$pre $args"; fi
}

# ---------------------------------------------------------------------------
# datastores
# ---------------------------------------------------------------------------
# datastore_expect distro — what the distro should be running in the current
# mode. The node probe is compared against this, so a distro that quietly
# changes its default shows up as a logged mismatch. Each was measured on a node:
#   rke2      a flagless `rke2 server` already runs a standalone etcd, so etcd
#             mode changes nothing (cluster-init would swap in an embedded one)
#   k0s       `--single` runs Kine on SQLite even though its config says etcd
#   kairos    bundled k3s on SQLite; etcd mode adds the harness's standalone etcd
#   k3s       always the harness's standalone etcd, never --cluster-init
#   kubesolo  Kine on SQLite, always: it has no etcd to switch to
#   kinc      kubeadm inside the node container: etcd as a static pod, as kubeadm
datastore_expect() {
  case "$1:$DATASTORE" in
    kubeadm:*|kinc:*)                     printf 'etcd (static pod)' ;;
    talos:*)                              printf 'etcd (appliance service)' ;;
    k3s:*|rke2:*|canonical:*|kairos:etcd) printf 'etcd' ;;
    k0s:etcd)                             printf 'etcd (k0s-managed)' ;;
    k0s:*|kairos:*|kubesolo:*)            printf 'sqlite (kine)' ;;
    *)                                    printf 'unknown' ;;
  esac
}

# datastore_kind label — etcd | sqlite | unknown. Expectations are compared on
# this, not on the full label: the parenthetical ("static pod", "embedded") is
# prose the probe cannot always confirm.
datastore_kind() {
  case "$1" in
    sqlite*) printf 'sqlite' ;;
    etcd*)   printf 'etcd' ;;
    *)       printf 'unknown' ;;
  esac
}

# classify_datastore <probe output> — turn the probe's tokens into a label. A
# pure function of its input, so bench/selftest.sh asserts every branch.
#
# Evidence, strongest first:
#   1. --cluster-init in the server's argv: the distro itself says etcd is inside it.
#   2. the endpoint the API server talks to (kube-apiserver's --etcd-servers, or
#      k3s/RKE2's --datastore-endpoint, which have no separate apiserver process).
#   3. artefacts on disk. Without an endpoint a SQLite file beats a listening
#      2379; with one, the endpoint wins because the file may be a stale left-over.
# Lines are matched whole and anchored: the ETCD_BIN path can contain "etcd".
classify_datastore() {
  local line sqlite=0 pod=0 proc=0 port=0 appl=0 cluster_init=0 apisrv="" srv=""
  while IFS= read -r line; do
    case "$line" in
      SQLITE:*)           sqlite=1 ;;
      ETCD_POD)           pod=1 ;;
      ETCD_PROC)          proc=1 ;;
      ETCD_PORT)          port=1 ;;
      ETCD_APPLIANCE)     appl=1 ;;
      K3S_CLUSTER_INIT)   cluster_init=1 ;;
      APISERVER_DS:*)     apisrv="${line#APISERVER_DS:}" ;;
      SERVER_DATASTORE:*) srv="${line#SERVER_DATASTORE:}" ;;
    esac
  done <<<"$1"

  local endpoint="${apisrv:-$srv}"
  if [ "$cluster_init" = 1 ]; then printf 'etcd (embedded)'; return; fi
  case "$endpoint" in
    *kine*|*sqlite*) printf 'sqlite (kine)'; return ;;
    "") [ "$sqlite" = 1 ] && { printf 'sqlite (kine)'; return; } ;;
  esac
  if   [ "$appl" = 1 ]; then printf 'etcd (appliance service)'
  elif [ "$pod" = 1 ];  then printf 'etcd (static pod)'
  elif [ "$proc" = 1 ]; then printf 'etcd'
  elif [ -n "$endpoint" ] || [ "$port" = 1 ]; then printf 'etcd (embedded)'
  else printf 'unknown'
  fi
}

# datastore_probe_cmd — the script run on the node: read-only, one token per
# thing it saw. Positive evidence only; an empty probe classifies as unknown.
# It reads /proc directly with tools busybox certainly has (Kairos): a process
# lookup that silently finds nothing would look like evidence of absence.
datastore_probe_cmd() {
  cat <<'PROBE'
# bench-datastore-probe — the scan below skips any argv containing this marker,
# so the probe never reports evidence about itself.
for f in /var/lib/rancher/k3s/server/db/state.db \
         /var/lib/rancher/rke2/db/db \
         /var/lib/k0s/db/state.db \
         /var/lib/kubesolo/kine/db/state.db; do
  [ -e "$f" ] && echo "SQLITE:$f"
done
apiserver_seen=0; etcd_seen=0; k3s_seen=0
for d in /proc/[0-9]*; do
  [ -r "$d/cmdline" ] || continue
  cmd=$(tr '\0' '\n' < "$d/cmdline" 2>/dev/null) || continue
  case "$cmd" in *bench-datastore-probe*) continue ;; esac
  if [ "$apiserver_seen" = 0 ]; then
    v=$(printf '%s\n' "$cmd" | grep -m1 '^--etcd-servers=' || true)
    if [ -n "$v" ]; then echo "APISERVER_DS:${v#--etcd-servers=}"; apiserver_seen=1; fi
  fi
  if [ "$k3s_seen" = 0 ]; then
    v=$(printf '%s\n' "$cmd" | grep -m1 '^--datastore-endpoint=' || true)
    if [ -n "$v" ]; then echo "SERVER_DATASTORE:${v#--datastore-endpoint=}"; k3s_seen=1; fi
    w=$(printf '%s\n' "$cmd" | grep -m1 '^--cluster-init$' || true)
    if [ -n "$w" ]; then echo K3S_CLUSTER_INIT; k3s_seen=1; fi
  fi
  if [ "$etcd_seen" = 0 ]; then
    a=$(printf '%s\n' "$cmd" | head -1)
    case "$a" in
      */etcd|etcd)
        echo ETCD_PROC
        # /proc/<pid>/exe is root-only; argv[0] is the fallback
        echo "ETCD_BIN:$(readlink "$d/exe" 2>/dev/null || printf '%s' "$a")"
        etcd_seen=1 ;;
    esac
  fi
done
[ -e /etc/kubernetes/manifests/etcd.yaml ] && echo ETCD_POD
# a LISTEN (0A) socket on port 2379 (094B); /proc/net/tcp because busybox has no ss
awk 'NR > 1 && $4 == "0A" && $2 ~ /:094B$/ {found = 1}
     END {if (found) print "ETCD_PORT"}' /proc/net/tcp /proc/net/tcp6 2>/dev/null
true
PROBE
}

# ---------------------------------------------------------------------------
# CNI canary
# ---------------------------------------------------------------------------
# A node reports Ready before its CNI can give a pod a sandbox, and node-exporter
# cannot tell: it runs with hostNetwork. So before the ready marker, schedule one
# ordinary pod and record whether it became Ready. Never fatal — the answer goes
# into the row and report.py calls out a cluster that cannot run a pod.
canary_ready() {
  # -o json + jq: kubectl's jsonpath filter quoting does not survive the ssh wrapper
  run_kubectl "$1" 'get pod bench-cni-canary -o json' 2>/dev/null \
    | jq -e '.status.conditions[]? | select(.type=="Ready" and .status=="True")' >/dev/null 2>&1
}

cni_canary() { # distro
  local d="$1" image yaml timeout="${BENCH_CNI_CANARY_TIMEOUT:-180}"
  image="$(lock_get PAUSE_IMAGE)"
  [ -n "$image" ] || { warn "$d: PAUSE_IMAGE unresolved — cannot run the CNI canary"; return 0; }
  yaml="$(state_dir "$d")/cni-canary.yaml"
  cat > "$yaml" <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: bench-cni-canary
  namespace: default
spec:
  tolerations:
    - {key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}
    - {key: node-role.kubernetes.io/master, operator: Exists, effect: NoSchedule}
  containers:
    - {name: pause, image: $image, imagePullPolicy: IfNotPresent}
EOF
  run_kubectl "$d" "apply -f -" "$yaml" >/dev/null 2>&1 \
    || { warn "$d: the CNI canary would not apply"; record_meta "$d" '{"cni_canary":"not-applied"}'; return 0; }
  if wait_until "$timeout" 10 canary_ready "$d"; then
    log "$d: CNI canary Ready after $(dur "$WAITED") — this cluster can schedule a pod"
    record_meta "$d" '{"cni_canary":"ready"}'
  else
    run_kubectl "$d" 'get pod bench-cni-canary -o json 2>&1' \
      | jq -c '{phase:.status.phase, cond:[.status.conditions[]?|{t:.type,s:.status}], cs:[.status.containerStatuses[]?|{ready,waiting:(.state.waiting//null)}]}' 2>/dev/null \
      | sed 's/^/  /' || true
    run_kubectl "$d" 'get events -A --sort-by=.lastTimestamp 2>&1 | tail -4' 2>&1 | sed 's/^/  /' || true
    warn "$d: CNI canary never became Ready in $(dur "$timeout") — the idle numbers describe a cluster that cannot run a pod"
    record_meta "$d" '{"cni_canary":"failed"}'
  fi
  # gone before the window opens: the measurement must not contain the canary
  run_kubectl "$d" "delete pod bench-cni-canary --ignore-not-found --wait=false" >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------
# variants — the second axis a row is keyed on
# ---------------------------------------------------------------------------
# A Talos beta, or Talos with its dashboard running, is a different system from
# the pinned one; averaging them is the same mistake as averaging SQLite with
# etcd. So provisioning writes a variant label into the row and report.py keys
# on it. "default" means versions.conf plus distro defaults.
#
# A distro script may define variant_suffix (one label part per line, derived
# from what the node actually ran) and VARIANT_COVERS (override keys its parts
# already describe). Any other active override becomes a key=value part.
VARIANT_DEFAULT=default

variant_parts() { # distro
  local d="$1" part parts=() kv key val seen c
  if declare -F variant_suffix >/dev/null 2>&1; then
    while IFS= read -r part; do [ -n "$part" ] && parts+=("$part"); done < <(variant_suffix "$d")
  fi
  while IFS= read -r kv; do
    key="${kv%%=*}"; val="${kv#*=}"; seen=0
    [ -n "$kv" ] && [ -n "$val" ] || continue
    for c in "${VARIANT_COVERS[@]+"${VARIANT_COVERS[@]}"}"; do
      [ "$c" = "$key" ] && seen=1
    done
    for part in "${parts[@]+"${parts[@]}"}"; do
      case "$part" in *"${val// /}"*) seen=1 ;; esac
    done
    [ "$seen" = 1 ] && continue
    parts+=("$(printf '%s=%s' "$key" "$val" | tr '[:upper:]' '[:lower:]' | tr -d ' ')")
  done < <(active_overrides)
  [ ${#parts[@]} -gt 0 ] && printf '%s\n' "${parts[@]}"
  return 0
}

variant_label() { # distro -> 'default' or 'part+part'
  local parts; parts="$(variant_parts "$1" | sort -u | paste -sd+ -)"
  printf '%s' "${parts:-$VARIANT_DEFAULT}"
}
