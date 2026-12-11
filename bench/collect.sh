#!/usr/bin/env bash
# ==============================================================================
# collect.sh — pull the metrics for one distro's window out of Prometheus and
# write one row: bench/results/<distro>-<runid>.json.
#
#   bench/collect.sh k3s                       # the window provision.sh planned:
#                                              #   ready marker + settle, then idle
#   bench/collect.sh k3s --window 60           # the last 60 minutes, ending now
#   bench/collect.sh k3s --from 2026-12-04T13:00:00Z --to 2026-12-04T14:00:00Z
#   bench/collect.sh k3s --phase load --out row.json   # what bench/load.sh calls
#
# Nothing here SSHes into the VM: the numbers come from Prometheus only, exactly
# like the blog's node_exporter + Grafana setup.
# ==============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

require_versions
need_cmd curl jq

DISTRO="" WINDOW="" FROM="" TO="" OUT="" PHASE=idle
while [ $# -gt 0 ]; do
  case "$1" in
    --window) WINDOW="$2"; shift ;;
    --from) FROM="$2"; shift ;;
    --to) TO="$2"; shift ;;
    --out) OUT="$2"; shift ;;
    --phase) PHASE="$2"; shift ;;
    --prom) PROM_URL="$2"; shift ;;
    -*) usage ;;
    *) DISTRO="$1" ;;
  esac
  shift
done
valid_distro "$DISTRO" || usage
# Idle and load rows share queries and differ only in window; the phase keeps
# them out of each other's tables.
case "$PHASE" in idle|load) ;; *) die "--phase must be idle or load, got '$PHASE'" ;; esac

state="$(state_dir "$DISTRO")"
[ -f "$state/ready" ] || die "$DISTRO has no ready marker — run: bench/provision.sh $DISTRO"
RUN_ID="$(jq -r .run_id "$state/ready")"

# ---------------------------------------------------------------------------
# window
# ---------------------------------------------------------------------------
planned_start=$(( $(to_epoch "$(jq -r .ready_at "$state/ready")") + $(jq -r .settle_minutes "$state/ready") * 60 ))
if   [ -n "$TO" ];     then end="$(to_epoch "$TO")"
elif [ -n "$WINDOW" ]; then end="$(date +%s)"
else end=$(( planned_start + $(jq -r .idle_minutes "$state/ready") * 60 ))
fi
if   [ -n "$FROM" ];   then start="$(to_epoch "$FROM")"
elif [ -n "$WINDOW" ]; then start=$(( end - WINDOW * 60 ))
else start="$planned_start"
fi

mins=$(( (end - start) / 60 ))
now="$(date +%s)"
if [ "$end" -gt "$now" ]; then
  die "$DISTRO: that window ends in $(( end - now ))s — the idle period has not finished yet, and averaging the future returns nothing. Wait for it, or pass --window N to measure the last N minutes."
fi
[ "$mins" -ge "${BENCH_MIN_WINDOW:-5}" ] || die "window is only ${mins}m — too short for a stable average (BENCH_MIN_WINDOW to override)"

log "$DISTRO: collecting $(to_iso "$start") .. $(to_iso "$end") (${mins}m)"

# ---------------------------------------------------------------------------
# queries — the same expressions as the Grafana dashboard and the blog's panels
# ---------------------------------------------------------------------------
prom() { # promql jq-path -> the value at the end of the window, empty if none
  curl -fsSL --max-time 60 --data-urlencode "query=$1" --data "time=$end" \
    "$PROM_URL/api/v1/query" 2>/dev/null | jq -r "$2 // empty" 2>/dev/null || true
}

q() { # name promql -> "name<TAB>value"
  local val; val="$(prom "$2" '.data.result[0].value[1]')"
  if [ -z "$val" ] || [ "$val" = "NaN" ]; then
    val=null
    warn "$DISTRO: no data for $1 — was node-exporter up during the window?"
  fi
  printf '%s\t%s\n' "$1" "$val"
}

# bench/check-queries.py asserts the Grafana panels use these two selectors
# verbatim, so keep each a single-quoted assignment on one line.
NET_DEV='device!~"lo|veth.*|cni.*|flannel.*|tap.*|cali.*|lxc.*|cilium.*|kube-bridge|dummy.*"'
# The mounts an install actually lives on, pseudo-filesystems excluded. Immutable
# bases make this easy to get wrong: Talos has no `/` series at all, and Kairos
# sums to 124 GB for a 6.4 GB install if the wrong mounts are counted.
FS_MOUNTS='mountpoint=~"/|/var|/var/lib|/oem|/usr/local|/run/initramfs/cos-state|/system/state|/system/overlay|/sysroot|/boot|/boot/efi", fstype!~"tmpfs|overlay|squashfs|erofs|ramfs|devtmpfs|cgroup2?"'

W="${mins}m"
D="distro=\"$DISTRO\""
metrics="$({
  q mem_bytes       "avg_over_time(node_memory_MemTotal_bytes{$D}[$W]) - avg_over_time(node_memory_MemFree_bytes{$D}[$W]) - avg_over_time(node_memory_Buffers_bytes{$D}[$W]) - avg_over_time(node_memory_Cached_bytes{$D}[$W])"
  q cpu_percent     "sum(increase(node_cpu_seconds_total{$D, mode=~\"system|user\"}[$W])) / sum(increase(node_cpu_seconds_total{$D}[$W])) * 100"
  q disk_io_bytes   "sum(increase(node_disk_read_bytes_total{$D}[$W])) + sum(increase(node_disk_written_bytes_total{$D}[$W]))"
  q net_bytes       "sum(increase(node_network_receive_bytes_total{$D, $NET_DEV}[$W])) + sum(increase(node_network_transmit_bytes_total{$D, $NET_DEV}[$W]))"
  q disk_size_bytes "sum(node_filesystem_size_bytes{$D, $FS_MOUNTS})"
  q disk_used_bytes "sum(node_filesystem_size_bytes{$D, $FS_MOUNTS} - node_filesystem_avail_bytes{$D, $FS_MOUNTS})"
  q load1_avg       "avg_over_time(node_load1{$D}[$W])"
  # boot time, not uptime: if the node rebooted inside the window, min and max differ
  q boot_time_min   "min_over_time(node_boot_time_seconds{$D}[$W])"
  q boot_time_max   "max_over_time(node_boot_time_seconds{$D}[$W])"
  q scrape_coverage "avg_over_time(up{$D}[$W])"
  q scrape_samples  "count_over_time(up{$D}[$W])"
} | jq -Rn '[inputs | select(length > 0) | split("\t") as $f
             | {($f[0]): ($f[1] | if . == "null" then null else (tonumber? // .) end)}]
            | add // {}')"
metric() { jq -r --arg k "$1" '.[$k] // empty' <<<"$metrics"; }

# ---------------------------------------------------------------------------
# is the window usable?
# ---------------------------------------------------------------------------
coverage="$(metric scrape_coverage)"
[ -n "$coverage" ] || die "$DISTRO: Prometheus never saw node-exporter during the window — check 'make bench-observe' and $state/serial.log"
# under 95% of scrapes landed: empty when the window is fine, else the percentage
blind="$(awk -v c="$coverage" 'BEGIN{ if (c + 0 < 0.95) printf "%.0f", c * 100 }')"
[ -z "$blind" ] || warn "$DISTRO: only ${blind}% of scrapes succeeded during the window — averages are over a partly blind period"

# A reboot inside the window means the "idle hour" is really two shorter boots.
bt_min="$(metric boot_time_min)" bt_max="$(metric boot_time_max)"
if [ -n "$bt_min" ] && [ "$bt_min" != "$bt_max" ] && [ "${BENCH_ALLOW_REBOOTED_WINDOW:-0}" != 1 ]; then
  die "$DISTRO: the node rebooted inside the window (boot time $bt_min -> $bt_max), so this is not an idle measurement. Re-run the leg, or set BENCH_ALLOW_REBOOTED_WINDOW=1 to keep it anyway."
fi
# Sequentially a blind window is only a warning; under --parallel it usually
# means the host is oversubscribed, which must be a decision, not a published row.
if [ -n "$blind" ] && [ "${BENCH_PARALLEL:-0}" = 1 ] && [ "${BENCH_ALLOW_BLIND_WINDOW:-0}" != 1 ]; then
  die "$DISTRO: only ${blind}% of scrapes landed while ${BENCH_PARALLEL_N:-several} VMs ran at once — that is normally host contention, not the distro being quiet. Give the host enough cores/RAM for every VM, or set BENCH_ALLOW_BLIND_WINDOW=1."
fi

# ---------------------------------------------------------------------------
# what produced the numbers — recorded as run, not as pinned
# ---------------------------------------------------------------------------
obs_image() { # compose service -> the image its container actually runs
  local id; id="$(compose ps -q "$1" 2>/dev/null | head -1)"
  [ -n "$id" ] && docker inspect --format '{{.Config.Image}}' "$id" 2>/dev/null || printf 'unknown'
}
# kernel and exporter version come back as labels (`.metric` in an instant query)
kernel="$(prom "node_uname_info{$D}" '.data.result[0].metric.release')"
exporter="$(prom "node_exporter_build_info{$D}" '.data.result[0].metric.version')"

# ---------------------------------------------------------------------------
# the row
# ---------------------------------------------------------------------------
# report.py keys rows on (distro, datastore, variant, phase), all of which are
# copied from what provisioning observed on the node (meta.json), not recomputed.
results_file="${OUT:-$RESULTS_DIR/$DISTRO-$RUN_ID.json}"
mkdir -p "$(dirname "$results_file")"

jq -n \
  --arg distro "$DISTRO" --arg run_id "$RUN_ID" --arg phase "$PHASE" \
  --arg start "$(to_iso "$start")" --arg end "$(to_iso "$end")" \
  --argjson minutes "$mins" --argjson end_epoch "$end" \
  --argjson m "$metrics" \
  --slurpfile meta "$state/meta.json" --slurpfile lock "$LOCK_FILE" \
  --arg kernel "$kernel" \
  --arg prometheus "$(obs_image prometheus)" --arg grafana "$(obs_image grafana)" \
  --arg exporter "${exporter:-unknown}" \
  --argjson overrides "$(active_overrides | jq -R -s 'split("\n") | map(select(length > 0))')" \
  '$meta[0] as $M | $lock[0] as $L |
   {
     distro: $distro,
     run_id: $run_id,
     phase: $phase,
     variant: ($M.variant // "default"),
     provenance: { overrides: $overrides, lock_resolved_at: ($L.resolved_at // null) },
     window: {start: $start, end: $end, minutes: $minutes},
     metrics: $m,
     kernel: $kernel,
     observers: {
       prometheus_as_run: $prometheus,
       grafana_as_run: $grafana,
       node_exporter_as_run: $exporter,
       # "pod" everywhere but kinc, whose kubelet cannot see the VM
       node_exporter_placement: ($M.node_exporter_placement // "pod")
     },
     continuity: {
       up_coverage: $m.scrape_coverage,
       samples: $m.scrape_samples,
       boot_time_min: $m.boot_time_min,
       boot_time_max: $m.boot_time_max,
       rebooted: ($m.boot_time_min != null and $m.boot_time_max != null
                  and $m.boot_time_min != $m.boot_time_max),
       uptime_seconds: ($end_epoch - $m.boot_time_min)
     },
     # did an ordinary (non-hostNetwork) pod reach Ready? — the provision.sh canary
     cni: ($M.cni_canary // "unknown"),
     # pods the distro runs itself, counted before the window (provision.sh)
     system_pods: ($M.system_pods // null),
     vm: ({memory_mb: $M.memory_mb, cpus: $M.cpus, boot: $M.boot}
          # Talos only: what the node booted with, which the variant label is built from
          + (if $M.talos_dashboard != null then {talos: {
               dashboard: $M.talos_dashboard,
               cmdline: ($M.talos_cmdline // null),
               version: ($M.talos_version // $M.talos_version_used // null),
               version_requested: ($M.talos_version_used // null),
               installer_image: ($M.installer_image // null),
               extra_kernel_args: ($M.talos_extra_kernel_args // null)
             }} else {} end)
          + (if $M.kinc_image != null then {kinc: {
               image: $M.kinc_image, image_digest: ($M.kinc_image_digest // null)
             }} else {} end)),
     datastore: {
       label: ($M.datastore_label // "unknown"),
       detail: ($M.datastore_detail // null),
       expected: ($M.datastore_expected // null),
       mode: ($M.datastore_mode // "default"),
       mismatch: ($M.datastore_mismatch // false),
       probed: ($M.datastore_probed // true)
     },
     versions: {
       kubernetes: ($M.running_kubelet // null),
       installer: ($M.installer_version // null),
       target_minor: ($M.target_k8s_minor // null),
       # the base OS as the node reports it (Kairos records this)
       os_release: ($M.os_release_pretty // null),
       os_id: ($M.os_release_id // null),
       # the standalone etcd as it answered on the node (k3s, Kairos etcd mode)
       etcd: ($M.etcd_version // null),
       base_os: (if $M.kairos_base_os != null
                 then ([$M.kairos_base_os, $M.kairos_base_version]
                       | map(select(. != null and . != "")) | join(" "))
                 else null end),
       base_image: ($M.kairos_iso // null),
       os: ($M.os // null),
       resolved: ($L.values | {
         talos: .TALOS_VERSION.value,
         k3s: .K3S_VERSION.value,
         k0s: .K0S_VERSION.value,
         rke2: .RKE2_VERSION.value,
         canonical: .CANONICAL_K8S_CHANNEL.value,
         kairos: .KAIROS_VERSION.value,
         kinc: .KINC_VERSION.value,
         ubuntu: .UBUNTU_IMAGE_VERSION.value,
         node_exporter: .NODE_EXPORTER_VERSION.value
       })
     },
     collected_at: now | todate
   }' > "$results_file"

log "$DISTRO: wrote $results_file"
printf '%s\n' "$results_file"
