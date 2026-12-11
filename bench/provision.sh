#!/usr/bin/env bash
# ==============================================================================
# provision.sh — bring up ONE distribution from factory state to a measured-
# ready single-node cluster with node-exporter running.
#
#   bench/provision.sh k3s
#   bench/provision.sh talos --no-reset     # keep the existing disk
#   bench/provision.sh --list
#
# Steps, in order. The first three are the distro's own script
# (bench/provision/<distro>.sh: phase_pre, phase_install, phase_ready_check):
#   pre           build seeds / configs locally
#   install       boot the VM and create the cluster
#   ready         wait for the node to report Ready
#   datastore     probe what actually backs the API server and record it
#   observe       apply the identical node-exporter manifest, run the CNI canary,
#                 publish the scrape target, write the ready marker
#
# collect.sh measures from the ready marker's timestamp, so the install never
# lands inside the measured window.
#
# Tunables (environment):
#   BENCH_SETTLE=10            minutes to let the install quiesce before the window
#   BENCH_IDLE=60              minutes of idle to measure
#   BENCH_DATASTORE=default    default | etcd (see datastore_expect in lib.sh)
#   BENCH_SSH_TIMEOUT=600      seconds to wait for SSH on first boot
#   BENCH_READY_TIMEOUT=420    seconds to wait for the node to report Ready
#   BENCH_KAIROS_INSTALL_TIMEOUT=900   live-ISO install step
#   BENCH_PROM_TARGET_HOST=host.docker.internal   how Prometheus reaches the VM
#   BENCH_TALOS_EXTRA_KERNEL_ARGS=console=ttyS0,talos.dashboard.disabled=1
#   BENCH_TALOS_USE_FACTORY=1  0 installs from ghcr.io instead of an Image
#                              Factory schematic — then the local dashboard
#                              stays on and there is no serial output
#   BENCH_TALOS_API_TIMEOUT=420 / BENCH_TALOS_INSTALL_TIMEOUT=900
# ==============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

require_versions
need_cmd jq ssh scp mkisofs

DO_RESET=1
DISTRO=""
for a in "$@"; do
  case "$a" in
    --list) printf '%s\n' "${ALL_DISTROS[@]}"; exit 0 ;;
    --no-reset) DO_RESET=0 ;;
    -*) usage ;;
    *) DISTRO="$a" ;;
  esac
done
valid_distro "$DISTRO" || usage

if [ -n "$(active_overrides)" ]; then
  warn "$DISTRO: version overrides active: $(active_overrides | paste -sd' ' -)"
  warn "  versions.lock.json is untouched; the row records lock vs used, and report.py keeps it as its own variant row"
fi

RUN_ID="${BENCH_RUN_ID:-$(runid)}"
log "provisioning $DISTRO (run $RUN_ID)"

# shellcheck source=/dev/null
. "$BENCH_DIR/provision/ubuntu-base.sh"
# shellcheck source=/dev/null
. "$BENCH_DIR/provision/$DISTRO.sh"

# ---------------------------------------------------------------------------
# helpers the distro scripts call
# ---------------------------------------------------------------------------
node_ready() {
  run_kubectl "$1" 'get nodes -o json' 2>/dev/null \
    | jq -e '.items[0].status.conditions[]? | select(.type=="Ready" and .status=="True")' >/dev/null 2>&1
}

wait_node_ready() { # distro
  local timeout="${BENCH_READY_TIMEOUT:-420}"
  if wait_until "$timeout" 10 node_ready "$1"; then
    log "$1: node Ready after $(dur "$WAITED")"
  else
    warn "$1: node never became Ready within $(dur "$timeout")"
    return 1
  fi
}

guest_version() { run_kubectl "$1" 'get nodes -o jsonpath={.items[0].status.nodeInfo.kubeletVersion}' 2>/dev/null || true; }

record_installed_versions() { # distro installer-version running-kubelet-version
  local d="$1" want="$2" got="$3" got_minor
  record_meta "$d" "$(jq -n --arg w "$want" --arg g "$got" --arg minor "${K8S_MINOR}" \
    '{installer_version:$w, running_kubelet:$g, target_k8s_minor:$minor}')"
  log "$d: running ${got:-unknown} (installed via ${want:-unknown})"
  got_minor="$(printf '%s' "$got" | sed -n 's/^v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
  if [ -n "$got_minor" ] && [ "$got_minor" != "${K8S_MINOR}" ]; then
    warn "$d: running Kubernetes ${got}, not ${K8S_MINOR} which the comparison is pinned to — visible in the report"
  fi
}

# ---------------------------------------------------------------------------
# datastore and variant — recorded from the node, not from what was asked for
# ---------------------------------------------------------------------------
record_datastore() { # distro
  local d="$1" expect probe label detail mismatch=false probed=true script
  expect="$(datastore_expect "$d")"
  script="$(datastore_probe_cmd)"

  if declare -F distro_datastore_probe >/dev/null 2>&1; then
    # no ssh (Talos): the distro answers through its own API with the same tokens
    probe="$(distro_datastore_probe 2>/dev/null || true)"
  elif [ "$(distro_os "$d")" = ubuntu ]; then
    probe="$(vm_run "$d" "$script" 2>/dev/null || true)"
  else
    # vm_run elevates on Ubuntu only; Kairos needs sudo to see root-owned databases
    probe="$(vm_run "$d" "sudo -n bash -c $(printf '%q' "$script")" 2>/dev/null || true)"
  fi
  label="$(classify_datastore "$probe")"
  detail="$(printf '%s\n' "$probe" | grep -v '^[[:space:]]*$' | tr '\n' ' ' | sed 's/ *$//')"
  [ -n "$detail" ] || detail="probe found no positive evidence"
  if [ "$label" = unknown ]; then
    # Stay unknown: writing the expectation here would put a datastore in the
    # table that nobody observed.
    mismatch=true; probed=false
    warn "$d: could not tell what datastore is running — recording 'unknown' (expected '$expect')"
  elif [ "$(datastore_kind "$label")" != "$(datastore_kind "$expect")" ]; then
    mismatch=true
    warn "$d: datastore is '$label' but '$expect' was expected in '$DATASTORE' mode — probe said: $detail"
  fi

  record_meta "$d" "$(jq -n --arg l "$label" --arg x "$detail" --arg e "$expect" --arg m "$DATASTORE" \
        --argjson v "$mismatch" --argjson p "$probed" \
    '{datastore_label:$l, datastore_detail:$x, datastore_expected:$e,
      datastore_mode:$m, datastore_mismatch:$v, datastore_probed:$p}')"
  log "$d: datastore $label (mode: $DATASTORE)$([ "$probed" = true ] || printf ', not probed')"
}

record_variant() { # distro
  local d="$1" label kv
  label="$(variant_label "$d")"
  record_meta "$d" "$(jq -n --arg v "$label" '{variant:$v}')"
  [ "$label" != "$VARIANT_DEFAULT" ] || return 0
  log "  $d: variant '$label' — report.py keeps this a separate row, never averaged with the default one"
  while IFS= read -r kv; do
    [ -n "$kv" ] || continue
    log "  $d: override ${kv%%=*}: lock says '$(lock_declared "${kv%%=*}")', this row uses '${kv#*=}'"
  done < <(active_overrides)
}

# ---------------------------------------------------------------------------
# observation
# ---------------------------------------------------------------------------
exporter_ready() {
  run_kubectl "$1" 'get pods -n bench-monitoring -l app=node-exporter -o json' 2>/dev/null \
    | jq -e '.items[0].status.containerStatuses[0].ready == true' >/dev/null 2>&1
}

# The exporter must be up before the window starts, or its first minutes are
# missing from the averages.
apply_node_exporter() { # distro
  local d="$1" manifest
  manifest="$(state_dir "$d")/node-exporter.yaml"
  sed "s#__NODE_EXPORTER_IMAGE__#$(lock_get NODE_EXPORTER_IMAGE)#" \
    "$BENCH_DIR/observe/node-exporter.yaml" > "$manifest"
  run_kubectl "$d" 'apply -f -' "$manifest" >/dev/null \
    || die "$d: could not apply node-exporter"
  if wait_until 240 10 exporter_ready "$d"; then
    log "$d: node-exporter ready"
    return 0
  fi
  # say why: admission, an undeliverable image and an unschedulable node all
  # look the same from the outside
  run_kubectl "$d" 'get pods -n bench-monitoring -o wide 2>&1 | head -8' | sed 's/^/  /' || true
  run_kubectl "$d" 'get events -A --field-selector reason=FailedCreate,reason=FailedScheduling,reason=ErrImagePull 2>&1 | tail -6' | sed 's/^/  /' || true
  die "$d: node-exporter never became ready after 240s — nothing to measure"
}

# What the distro itself runs: every pod outside the harness's own namespace,
# counted once the cluster has settled enough to schedule the canary and before
# the window opens. bench-monitoring is left out because the exporter is the
# harness's, not the distro's, and on kinc it is not a pod at all.
record_system_pods() { # distro
  local d="$1" json
  json="$(run_kubectl "$d" 'get pods -A -o json' 2>/dev/null | jq -c '
    [.items[] | select(.metadata.namespace != "bench-monitoring")
              | select(.metadata.name != "bench-cni-canary")] as $p
    | {total: ($p | length),
       running: ([$p[] | select(.status.phase == "Running")] | length),
       containers: ([$p[] | .spec.containers | length] | add // 0),
       by_namespace: ($p | group_by(.metadata.namespace)
                         | map({key: .[0].metadata.namespace, value: length}) | from_entries)}' 2>/dev/null)" || true
  if [ -z "$json" ]; then
    warn "$d: could not count the distro's own pods"; return 0
  fi
  record_meta "$d" "$(jq -n --argjson s "$json" '{system_pods:$s}')"
  log "$d: runs $(jq -r '.total' <<<"$json") pods of its own ($(jq -r '.by_namespace | to_entries | map("\(.key) \(.value)") | join(", ")' <<<"$json"))"
}

publish_target() { # distro — the Prometheus file_sd entry for this VM
  local d="$1" target
  target="${PROM_TARGET_HOST}:$(distro_port "$d" node)"
  mkdir -p "$TARGETS_DIR"
  jq -n --arg t "$target" --arg d "$d" --arg r "$RUN_ID" \
    '[{targets:[$t], labels:{distro:$d, hostname:$d, run_id:$r}}]' > "$TARGETS_DIR/$d.json"
  log "$d: scrape target $target"
}

mark_ready() { # distro
  jq -n --arg d "$1" --arg r "$RUN_ID" --arg at "$(date -u +%FT%TZ)" \
        --argjson settle "$SETTLE_MINUTES" --argjson idle "$IDLE_MINUTES" \
    '{distro:$d, run_id:$r, ready_at:$at, settle_minutes:$settle, idle_minutes:$idle}' \
    > "$(state_dir "$1")/ready"
  log "$1: ready — idle window starts after ${SETTLE_MINUTES}m settle"
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------
[ "$DO_RESET" = 1 ] && "$BENCH_DIR/vm.sh" reset "$DISTRO"

phase_pre
if [ "$(distro_os "$DISTRO")" = ubuntu ]; then
  # Every Ubuntu leg boots the same cloud-init seed; Talos and Kairos boot their
  # own live ISO inside phase_install, because they install to disk first.
  "$BENCH_DIR/vm.sh" up "$DISTRO" --seed "$(ubuntu_seed_iso "$DISTRO")"
  wait_for_ssh "$DISTRO" "${BENCH_SSH_TIMEOUT:-600}" || die "$DISTRO: VM never answered ssh"
  ubuntu_base_prep "$DISTRO"
fi
phase_install
phase_ready_check || die "$DISTRO: never reached Ready"

record_datastore "$DISTRO"
record_variant "$DISTRO"
# A distro whose kubelet cannot see the VM (kinc: the node is a container)
# starts the same exporter image on the VM itself instead.
if declare -F distro_node_exporter >/dev/null 2>&1; then distro_node_exporter
else apply_node_exporter "$DISTRO"; fi
cni_canary "$DISTRO"   # before the marker: the window must not contain the canary
record_system_pods "$DISTRO"
publish_target "$DISTRO"
mark_ready "$DISTRO"
log "$DISTRO: provisioned in $(dur "$SECONDS")"
