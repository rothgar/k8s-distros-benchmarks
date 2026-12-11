#!/usr/bin/env bash
# ==============================================================================
# selftest.sh — exercise the measurement path with no VMs and no installs.
#
# Boots nothing. Serves a synthetic node_exporter, registers it as a scrape
# target, waits for Prometheus to see it, runs collect.sh over a short window,
# and prints the report. Proves that port allocation, file_sd registration, the
# PromQL, the window maths and the report all work before you spend nine hours
# on a real suite.
#
#   bench/selftest.sh            # needs 'make bench-observe' running
#   make bench-selftest
#
# Everything happens in throwaway state/results dirs, so a real run is not
# touched. It borrows a distro name for the label (k3s by default, or pass one);
# do not run it while a suite is in flight, because the fake series carry that
# same distro label and Prometheus would then hold two sets of series for the same
# distro — enough to make collect.sh's vector subtractions return nothing.
# ==============================================================================
set -euo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

require_versions
need_cmd python3 jq curl

# One guard, because a selftest that quietly ruins something is worse than none:
# this script destroys VMs and tears down the observe containers, and it registers a
# fake exporter under a real distro label. Its own state/results live under a temp
# dir (see TMP below), so it never writes into bench/results.
# shellcheck disable=SC2009  # the scripts are matched by name, not by process name
if command -v pgrep >/dev/null 2>&1; then
  while IFS= read -r procline; do
    pat=$(printf '%s' "$procline" | awk '{print $2}')
    [ -n "$pat" ] || continue
    case "$pat" in */state/suite-*) continue ;; esac
    # Bracket the first character: pgrep's own command line contains the pattern, so
    # an unbracketed one matches itself and this guard would fire on an idle host.
    if pgrep -af "$(printf '%s' "$pat" | sed 's/^\(.\)/[\1]/')" >/dev/null 2>&1; then
      die "selftest: a suite appears to be running ($pat) — it destroys VMs and containers, wait for it to finish"
    fi
  done < <(ps -eo args | grep -E 'bench/(run|provision|collect|observe)\.sh' || true)
fi

# Cheap, and it catches a class of bug nothing else can see: the dashboard and
# collect.sh filtering the same series differently.
python3 "$BENCH_DIR/check-queries.py"

# ---------------------------------------------------------------------------
# datastore classifier
# ---------------------------------------------------------------------------
# classify_datastore decides what the published table says a node runs, it is a
# pure function of the probe text, and every branch is a claim about a real
# distro. The interesting case is the third one: a node that was once created on
# SQLite keeps the file even after it is pointed at etcd, so if the order ever
# changed the row would describe a cluster that has never existed.
ds_case() { # want probe
  local want="$1" probe="$2" got
  got="$(classify_datastore "$probe")"
  [ "$got" = "$want" ] \
    || die "selftest: classify_datastore said '$got' for [$probe], want '$want'"
}
ds_case 'sqlite (kine)'       'SQLITE:/var/lib/rancher/rke2/db/db'
ds_case 'sqlite (kine)'       'SQLITE:/var/lib/k0s/db/state.db
ETCD_PORT'
ds_case 'etcd (static pod)'   'ETCD_POD
ETCD_PROC'
ds_case 'etcd'                'ETCD_PROC'
ds_case 'etcd (embedded)'     'ETCD_PORT'
# The shape the first Kairos-on-etcd leg produced: busybox pgrep found no etcd
# process, so the classifier saw only the port and called it embedded while a real
# standalone etcd was running. These cases pin what the fixed probe must produce —
# the server's own --datastore-endpoint plus a separate binary — and the shape a
# genuine --cluster-init regression must produce instead.
ds_case 'etcd'                'SERVER_DATASTORE:https://127.0.0.1:2379
ETCD_PROC
ETCD_BIN:/var/lib/bench-etcd/bin/etcd
ETCD_PORT'
ds_case 'etcd (embedded)'     'K3S_CLUSTER_INIT
SERVER_DATASTORE:https://127.0.0.1:2379
ETCD_PROC
ETCD_PORT'
ds_case 'etcd (embedded)'     'K3S_CLUSTER_INIT
ETCD_PORT'
ds_case 'sqlite (kine)'       'SERVER_DATASTORE:sqlite:///var/lib/rancher/k3s/server/db/state.db
ETCD_PORT'
# and the probe itself must never go back to the tools that lied on Hadron
_probe="$(datastore_probe_cmd)"
printf '%s' "$_probe" | grep -q 'pgrep' \
  && die "selftest: datastore_probe_cmd uses pgrep again — busybox's version silently finds nothing on Kairos, which is how an etcd node got labelled embedded"
printf '%s' "$_probe" | grep -q 'bench-datastore-probe' \
  || die "selftest: the probe lost its self-marker — it would classify its own argv as evidence"
printf '%s' "$_probe" | grep -q '/proc/\[0-9\]\*' \
  || die "selftest: the probe no longer scans /proc directly"
unset _probe
ds_case 'unknown'             ''
# What the API server itself talks to outranks every artefact: a SQLite file can
# outlive a cluster that was moved to etcd (the RKE2 default really is a standalone
# etcd, and the leftover file is what fooled the first version of this harness), and
# k0s says "type: etcd" in its config while pointing kube-apiserver at a kine socket.
ds_case 'sqlite (kine)'       'APISERVER_DS:unix:/run/k0s/kine/kine.sock:2379'
ds_case 'etcd'                'SQLITE:/var/lib/rancher/rke2/db/db
APISERVER_DS:https://127.0.0.1:2379
ETCD_PROC'
ds_case 'etcd (static pod)'   'APISERVER_DS:https://127.0.0.1:2379
ETCD_POD'
# The ETCD_BIN line carries a path full of "etcd"; it must not answer for another
# token, so a probe whose only real evidence is SQLite still says SQLite.
ds_case 'sqlite (kine)'       'SQLITE:/var/lib/k0s/db/state.db
ETCD_BIN:/var/lib/rancher/rke2/server/db/etcd/config'
# The shape the k3s and Kairos legs must produce once etcd is the harness's own
# process (bench/provision/standalone-etcd.sh): a separate binary answers, so the
# label is the plain one — not the lone-port shape that means "inside some other
# process", and not sqlite smuggled in by a k3s that ignored its datastore endpoint.
ds_case 'etcd'                'ETCD_PROC
ETCD_BIN:/var/lib/bench-etcd/bin/etcd
ETCD_PORT'
log "selftest: datastore classifier ok (sqlite, stale-sqlite-beats-2379, apiserver endpoint, static pod, etcd, standalone-process etcd, embedded, unknown)"

# ---------------------------------------------------------------------------
# what the legs expect of their datastore, where the harness owns it
# ---------------------------------------------------------------------------
# Expectations matter because they are what mismatches are judged against: k3s now
# runs a standalone etcd in BOTH tables and Kairos does in --datastore=etcd, and the
# label the probe gives a separate binary is plain 'etcd'. If these drifted back to
# 'etcd (embedded)' — the --cluster-init shape — every honest standalone row would
# suddenly warn as a mismatch, and worse, a real embedded run would match quietly.
_DS_WAS="$DATASTORE"
DATASTORE=default
[ "$(datastore_kind "$(datastore_expect k3s)")" = etcd ] \
  || die "selftest: k3s must be etcd in default mode too — standalone-etcd.sh runs in both modes"
DATASTORE=etcd
[ "$(datastore_expect k3s)" = etcd ] \
  || die "selftest: k3s must expect the plain 'etcd' label; 'etcd (embedded)' was the --cluster-init shape and has no expectation left"
[ "$(datastore_expect kairos)" = etcd ] \
  || die "selftest: Kairos in etcd mode must expect the plain 'etcd' of the separate binary"
DATASTORE=default
[ "$(datastore_kind "$(datastore_expect kairos)")" = sqlite ] \
  || die "selftest: Kairos as shipped stays on its bundled k3s' SQLite behind Kine — the switch is not free of notice"
for DATASTORE in default etcd; do
  [ "$(datastore_kind "$(datastore_expect kubesolo)")" = sqlite ] \
    || die "selftest: KubeSolo has no etcd to switch to — it must expect SQLite in every mode"
done
for DATASTORE in default etcd; do
  [ "$(datastore_expect kinc)" = "etcd (static pod)" ] \
    || die "selftest: kinc runs kubeadm's stacked etcd in every mode"
done
[ "$(distro_os kinc)" = ubuntu ] || die "selftest: kinc runs on the shared Ubuntu base"
valid_distro kubesolo || die "selftest: kubesolo must be a valid distro for --distros"
case " ${DISTROS[*]} " in *" kubesolo "*) die "selftest: kubesolo must stay out of the main suite" ;; esac
[ "$(distro_port kubesolo ssh)" != "$(distro_port kairos ssh)" ] || die "selftest: kubesolo needs its own ports"
DATASTORE="$_DS_WAS"
log "selftest: k3s and Kairos expect the standalone etcd wherever the harness owns one"

# ---------------------------------------------------------------------------
# rows are keyed by distro *and* datastore
# ---------------------------------------------------------------------------
# Nothing in the measurement path stops one RKE2 row being averaged across a
# SQLite run and an etcd run; only the key does. Assert the split, and assert the
# gate that refuses to publish a "like for like" table which still contains one.
dsdir="$(mktemp -d)"
mk_ds_row() { # distro datastore
  jq -n --arg d "$1" --arg ds "$2" \
    '{distro:$d, run_id:"fixture",
      metrics:{mem_bytes:1000, cpu_percent:1, disk_io_bytes:1, net_bytes:1,
               disk_used_bytes:1, disk_size_bytes:1},
      datastore:{label:$ds, mode:"default", mismatch:false},
      continuity:{up_coverage:1, samples:10, rebooted:false},
      vm:{os:"ubuntu", cpus:2, memory_mb:4096},
      window:{minutes:60}, versions:{kubernetes:"v1.37.3"}}' > "$dsdir/$1-$2.json"
}
mk_ds_row rke2 'sqlite (kine)'
mk_ds_row rke2 'etcd (embedded)'
[ "$("$BENCH_DIR/report.py" --results "$dsdir" --format json | jq 'length')" = "2" ] \
  || die "selftest: one distro on two datastores must be two rows, report.py merged them"
"$BENCH_DIR/report.py" --results "$dsdir" --datastore etcd --require-datastore etcd >/dev/null \
  || die "selftest: --datastore etcd should leave a clean etcd-only table"
if "$BENCH_DIR/report.py" --results "$dsdir" --require-datastore etcd >/dev/null 2>&1; then
  die "selftest: --require-datastore etcd accepted a table that still had a sqlite row"
fi
rm -rf "$dsdir"
log "selftest: distro+datastore row keying and the --require-datastore gate both behave"

# ---------------------------------------------------------------------------
# variants: two Talos rows are two machines
# ---------------------------------------------------------------------------
# The dashboard is a running process and an overridden version is a different build,
# so a "talos" row averaged across dashboard-on, dashboard-off and a beta describes a
# machine that has never existed. Same failure shape as the datastore above, which is
# why it is keyed the same way — and the fixture checks that two runs of the *same*
# variant still average, or the mechanism would just be a way to hide replicate runs.
ds_case 'etcd (appliance service)' 'ETCD_APPLIANCE
ETCD_MEMBER_DIR:/var/lib/etcd/member/snap'
vdir="$(mktemp -d)"
mk_v_row() { # distro variant filename [dashboard] [probed version] [requested version]
  # Keys mirror what collect.sh actually writes (vm.talos.{dashboard,version,
  # version_requested,extra_kernel_args}), not what feels natural to name here — a
  # fixture invented from intuition proves the report agrees with itself, not that it
  # agrees with the harness.
  jq -n --arg d "$1" --arg v "$2" --arg dash "${4:-off}" --arg ver "${5:-v1.14.7}" --arg req "${6:-v1.14.7}" \
    '{distro:$d, run_id:"fixture", variant:$v, provenance:{overrides:[]},
      metrics:{mem_bytes:1000, cpu_percent:1, disk_io_bytes:1, net_bytes:1,
               disk_used_bytes:1, disk_size_bytes:1},
      datastore:{label:"etcd (appliance service)", mode:"default", mismatch:false, probed:true},
      continuity:{up_coverage:1, samples:10, rebooted:false},
      vm:{os:"talos", cpus:2, memory_mb:4096,
          talos:{dashboard:$dash, version:$ver, version_requested:$req,
                 extra_kernel_args:(if $dash == "on" then "console=ttyS0" else "console=ttyS0,talos.dashboard.disabled=1" end)}},
      window:{minutes:60}, versions:{kubernetes:"v1.37.3"}}' > "$vdir/$3.json"
}
mk_v_row talos default          talos-a
mk_v_row talos default          talos-b
mk_v_row talos dashboard-on     talos-dash on
mk_v_row talos talos-v1.15.0-beta.0 talos-beta off v1.15.0-beta.0 v1.15.0-beta.0
[ "$("$BENCH_DIR/report.py" --results "$vdir" --format json | jq 'length')" = "3" ] \
  || die "selftest: talos default/dashboard-on/beta must be three rows, report.py merged them"
[ "$("$BENCH_DIR/report.py" --results "$vdir" --format json | jq '[.[] | select(.distro=="talos" and .variant=="default")][0].runs')" = "2" ] \
  || die "selftest: two runs of the SAME variant still average into one row"
[ "$("$BENCH_DIR/report.py" --results "$vdir" --variant default --format json | jq 'length')" = "1" ] \
  || die "selftest: --variant default must publish only the pinned configuration"
"$BENCH_DIR/report.py" --results "$vdir" --format markdown | grep -q 'talos·dashboard-on' \
  || die "selftest: a variant row must be visibly a variant in the table, not plain 'talos'"
# The footnote states the deviation from the node's own record, not from the label.
"$BENCH_DIR/report.py" --results "$vdir" --format markdown \
  | grep -q 'talos·dashboard-on (dashboard on, kernel args: console=ttyS0' \
  || die "selftest: the variant footnote must say dashboard on and quote the kernel args"
"$BENCH_DIR/report.py" --results "$vdir" --format markdown \
  | grep -q 'talos·talos-v1.15.0-beta.0 (.*talos v1.15.0-beta.0' \
  || die "selftest: the beta footnote must name the Talos build the node reported"
"$BENCH_DIR/report.py" --results "$vdir" --format markdown | grep -q 'publish the pinned comparison alone' \
  || die "selftest: variant rows need a footnote saying how to publish the pinned run alone"
# A row written before variants existed has no field and is the default configuration.
jq 'del(.variant)' "$vdir/talos-a.json" > "$vdir/legacy.json" && rm "$vdir/talos-a.json"
[ "$("$BENCH_DIR/report.py" --results "$vdir" --variant default --format json | jq 'length')" = "1" ] \
  || die "selftest: rows without a variant field must read as 'default', not vanish"
rm -rf "$vdir"

# ---------------------------------------------------------------------------
# load rows are a different question about the same machine
# ---------------------------------------------------------------------------
# A load row is the same distro, the same queries, a different window — exactly
# the shape that would otherwise average a busy cluster into a quiet one under
# one row. Assert the tables never mix, that the latency columns read the load
# block (not the metrics block), that a timed-out row admits it, and that a
# digest disagreement voids the "one comparison" claim loudly.
ldir="$(mktemp -d)"
mk_ld_row() { # distro phase file [timed_out] [digest]
  local timed="${4:-false}" digest="${5:-sha256:aaa}"
  jq -n --arg d "$1" --arg ph "$2" --argjson to "$timed" --arg dg "$digest" \
    '{distro:$d, run_id:"fixture", phase:$ph, variant:"default",
      metrics:{mem_bytes:1000, cpu_percent:1, disk_io_bytes:1, net_bytes:1,
               disk_used_bytes:1, disk_size_bytes:1, load1_avg:0.5},
      datastore:{label:"etcd", mode:"default", mismatch:false, probed:true},
      continuity:{up_coverage:1, samples:10, rebooted:false},
      vm:{os:"ubuntu", cpus:2, memory_mb:4096},
      window:{minutes:10}, versions:{kubernetes:"v1.37.3"},
      observers:{prometheus_as_run:"p", node_exporter_as_run:"n"},
      load:{pods:9, pods_ready:(if $to then 5 else 9 end), timed_out:$to,
            apply_to_last_ready_seconds:(if $to then null else 12.5 end),
            window_seconds:600, image:"registry.k8s.io/pause:3.10",
            image_digests:[$dg],
            pod_ready_seconds:{min:1.0, median:2.5, p95:6.0, max:9.0}}}' > "$ldir/$3.json"
}
mk_ld_row kubeadm idle  ki
mk_ld_row talos   idle  ti
mk_ld_row kubeadm load  kl
mk_ld_row talos   load  tl true
[ "$("$BENCH_DIR/report.py" --results "$ldir" --format json | jq 'length')" = "2" ] \
  || die "selftest: the idle table gained a load row — phase filtering is broken"
[ "$("$BENCH_DIR/report.py" --results "$ldir" --load --format json | jq 'length')" = "2" ] \
  || die "selftest: the load table is not the two load rows"
md="$("$BENCH_DIR/report.py" --results "$ldir" --load --format markdown)"
printf '%s' "$md" | grep -q '12\.5 s' \
  || die "selftest: All Ready column missing — latency columns are not wired to the load block"
printf '%s' "$md" | grep -q '6\.0 s' \
  || die "selftest: p95 pod-ready column missing"
printf '%s' "$md" | grep -q '9/5 (timed out)' \
  || die "selftest: a timed_out load row must show pods/ready and say it timed out, not a clean 9"
printf '%s' "$md" | grep -q 'never fully scheduled' \
  || die "selftest: the load table must announce which rows never scheduled fully"
printf '%s' "$md" | grep -q 'the same bytes' \
  || die "selftest: identical pause digests across rows must be stated, not assumed"
# A mirror prefix is not a different payload: k0s reports the same sha256 through
# docker.io/rancher/mirrored-pause, and calling that "not one comparison" would bury a
# valid table under a false alarm.
jq '.load.image_digests = ["docker.io/rancher/mirrored-pause@sha256:aaa"]' "$ldir/tl.json" > "$ldir/tl.json.new" && mv "$ldir/tl.json.new" "$ldir/tl.json"
md="$("$BENCH_DIR/report.py" --results "$ldir" --load --format markdown)"
printf '%s' "$md" | grep -q 'every row ran the same bytes' \
  || die "selftest: the same sha256 under a different registry mirror is still one payload"
printf '%s' "$md" | grep -q 'not one comparison' \
  && die "selftest: a mirrored image reference must not void the comparison"

jq '.load.image_digests = ["sha256:bbb"]' "$ldir/tl.json" > "$ldir/tl.json.new" && mv "$ldir/tl.json.new" "$ldir/tl.json"
"$BENCH_DIR/report.py" --results "$ldir" --load --format markdown \
  | grep -q 'NOT identical across rows' \
  || die "selftest: differing pause digests must void the one-comparison claim"
# --load with a --run-id list still filters by run
"$BENCH_DIR/report.py" --results "$ldir" --load --run-id fixture --format json | jq -e 'length == 2' >/dev/null \
  || die "selftest: --run-id and --load must compose"
rm -rf "$ldir"
# the CNI canary must be able to shame a row: a node that never scheduled an ordinary
# pod produced the kubeadm rows for weeks, all of them green, because the exporter is
# host-networked and the node says Ready regardless.
cdir="$(mktemp -d)"
for x in ok broken; do
  jq -n --arg d "$x" '{distro:$d, run_id:"fixture", phase:"idle", variant:"default",
      metrics:{mem_bytes:1000, cpu_percent:1, disk_io_bytes:1, net_bytes:1,
               disk_used_bytes:1, disk_size_bytes:1, load1_avg:0.5},
      datastore:{label:"etcd", mode:"default", mismatch:false, probed:true},
      continuity:{up_coverage:1, samples:10, rebooted:false},
      cni:(if $d == "broken" then "failed" else "ready" end),
      vm:{os:"ubuntu", cpus:2, memory_mb:4096}, window:{minutes:10},
      versions:{kubernetes:"v1.37.3"},
      observers:{prometheus_as_run:"p", node_exporter_as_run:"n"}}' > "$cdir/$x.json"
done
"$BENCH_DIR/report.py" --results "$cdir" --format markdown | grep -q 'CNI canary FAILED' \
  || die "selftest: a row whose CNI canary failed must say so in the table"
jq '.cni = "ready"' "$cdir/broken.json" > "$cdir/broken.json.new" && mv "$cdir/broken.json.new" "$cdir/broken.json"
"$BENCH_DIR/report.py" --results "$cdir" --format markdown | grep -q 'CNI canary FAILED' \
  && die "selftest: the CNI caveat must disappear once every row scheduled a pod"
rm -rf "$cdir"
log "selftest: a cluster that cannot schedule a pod is called out by name"

log "selftest: load rows stay out of idle tables, latencies render from the block, digest splits are refused"

# ---------------------------------------------------------------------------
# Highlighting: the table must answer "which distro is the smallest" itself —
# bold the minimum of every column — and refuse to crown artifacts: a column
# where every row ties, Filesystem (a partition size, not consumption), Pods
# (the burst the harness asked for) and the latency columns of a row that
# timed out (a floor, not a latency) are all unrankable.
# ---------------------------------------------------------------------------
hdir="$(mktemp -d)"
mk_h_row() { # distro mem cpu disksize allready timed_out
  jq -n --arg d "$1" --argjson m "$2" --argjson c "$3" --argjson fs "$4" --argjson ar "$5" --argjson to "$6" \
    '{distro:$d, run_id:"fixture", phase:"load", variant:"default",
      metrics:{mem_bytes:$m, cpu_percent:$c, disk_io_bytes:1, net_bytes:1,
               disk_used_bytes:1, disk_size_bytes:$fs, load1_avg:0.5},
      datastore:{label:"etcd", mode:"default", mismatch:false, probed:true},
      continuity:{up_coverage:1, samples:10, rebooted:false},
      vm:{os:"ubuntu", cpus:2, memory_mb:4096}, window:{minutes:10},
      versions:{kubernetes:"v1.37.3"},
      observers:{prometheus_as_run:"p", node_exporter_as_run:"n"},
      load:{pods:9, pods_ready:(if $to then 5 else 9 end), timed_out:$to,
            apply_to_last_ready_seconds:$ar, window_seconds:600,
            image:"registry.k8s.io/pause:3.10", image_digests:["sha256:aaa"],
            pod_ready_seconds:{min:1.0, median:2.5, p95:6.0, max:9.0}}}' > "$hdir/$1.json"
}
mk_h_row kubeadm 2000 2 21474836480 12 false
mk_h_row talos   1000 3 10737418240  4 true   # smallest mem; timed out, so All Ready must pass it over
mk_h_row k3s     3000 1 21474836480  6 false
md="$("$BENCH_DIR/report.py" --results "$hdir" --load --format markdown)"
printf '%s' "$md" | grep -q '🏆 \*\*1000 B\*\*' \
  || die "selftest: the markdown winner needs the trophy too — bold alone is nearly invisible in a dense table"
printf '%s' "$md" | grep -q 'smallest in each column:' \
  || die "selftest: markdown must name the winners per column, not only style them"
printf '%s' "$md" | grep -q '🏆 \*\*4\.0 s\*\*' \
  && die "selftest: a timed-out row must not carry the trophy either"
printf '%s' "$md" | grep -q '\*\*1000 B\*\*' || die "selftest: the smallest Memory was not bolded"
printf '%s' "$md" | grep -q '\*\*1\.00%\*\*' || die "selftest: the smallest CPU was not bolded"
printf '%s' "$md" | grep -q '\*\*6\.0 s\*\*' || die "selftest: the fastest All-Ready was not bolded"
printf '%s' "$md" | grep -q '\*\*4\.0 s\*\*' \
  && die "selftest: a timed-out row won a latency column — its number is a floor, not a latency"
printf '%s' "$md" | grep -q '\*\*10\.00 GiB\*\*' \
  && die "selftest: Filesystem is a partition size, not a result — it must never be ranked"
printf '%s' "$md" | grep -q '\*\*1 B\*\*\|\*\*0\.50\*\*\|\*\*9\*\*' \
  && die "selftest: uniform columns and Pods were highlighted — bold there says nothing"
"$BENCH_DIR/report.py" --results "$hdir" --load --format text | grep -q 'smallest in each column:' \
  || die "selftest: piped text cannot bold, so it must name the winners in a footer line"
"$BENCH_DIR/report.py" --results "$hdir" --load --format html | grep -q '<b>1000 B</b>' \
  || die "selftest: the html renderer must bold the minimum without escaping its own tags"
rm -rf "$hdir"
log "selftest: the smallest number in each column is bolded; floors, partitions and burst sizes cannot win"

log "selftest: variant row keying, --variant default and the legacy-row default all behave"

# ---------------------------------------------------------------------------
# BENCH_OVERRIDE_<KEY> — an exploratory row without rewriting the lock
# ---------------------------------------------------------------------------
(
  locked="$(lock_get TALOS_VERSION)"
  [ "$(BENCH_OVERRIDE_TALOS_VERSION=v1.15.0-beta.0 lock_get TALOS_VERSION)" = "v1.15.0-beta.0" ] \
    || exit 1
  [ "$(BENCH_OVERRIDE_TALOS_VERSION=v1.15.0-beta.0 lock_declared TALOS_VERSION)" = "$locked" ] \
    || exit 1     # provenance must still be able to see what was actually pinned
  [ "$(BENCH_OVERRIDE_TALOS_VERSION=v1.15.0-beta.0 active_overrides)" = "TALOS_VERSION=v1.15.0-beta.0" ] \
    || exit 1
  # An override for something that is not a lock key must be refused, not applied:
  # unrestricted indirection in require_versions would happily overwrite PATH.
  [ "$(BENCH_OVERRIDE_NOT_A_KEY=x require_versions 2>/dev/null; printf '%s' "${NOT_A_KEY:-unset}")" = "unset" ] \
    || exit 1
) || die "selftest: BENCH_OVERRIDE_<KEY> does not behave (lock_get/lock_declared/active_overrides)"
log "selftest: version overrides reach lock_get, leave the lock intact, and refuse unknown keys"

# ---------------------------------------------------------------------------
# Kairos: the base OS is read off the image and off the node, not assumed
# ---------------------------------------------------------------------------
# "Kairos" is a wrapper. Every amd64 ISO from v4.4.0 on is built on Hadron, the Kairos
# team's own musl+systemd distribution, while the release the Sidero post measured was
# Alpine/Ubuntu-based with k3s 1.30-1.32. So the label has to come from the image name
# and be confirmed by the node, or a table would silently compare two different
# operating systems under one name.
(
  . "$BENCH_DIR/provision/kairos.sh"
  use_iso() { BENCH_OVERRIDE_KAIROS_ISO_NAME="$1"; export BENCH_OVERRIDE_KAIROS_ISO_NAME; apply_overrides >/dev/null 2>&1; }
  use_iso kairos-hadron-v0.6.3-standard-amd64-generic-v4.8.0-k3sv1.37.2+k3s1.iso
  [ "$(kairos_iso_field base)" = hadron ] || exit 1
  [ "$(kairos_iso_field base_version)" = v0.6.3 ] || exit 1
  [ "$(kairos_iso_field variant)" = standard ] || exit 1
  [ "$(kairos_iso_field kairos_version)" = v4.8.0 ] || exit 1
  [ "$(kairos_iso_field flavour)" = k3s ] || exit 1
  # the v3.x naming shape, which has no 'v' before the bundled version
  use_iso kairos-alpine-3.21-standard-amd64-generic-v3.4.1k3s1.32.3-k3s1.iso
  [ "$(kairos_iso_field base)" = alpine ] || exit 1
  [ "$(kairos_iso_field base_version)" = 3.21 ] || exit 1
  [ "$(kairos_iso_field flavour)" = k3s ] || exit 1
  # an image with no bundled Kubernetes must never look like a standard row
  use_iso kairos-hadron-v0.6.3-core-amd64-generic-v4.8.0.iso
  [ "$(kairos_iso_field variant)" = core ] || exit 1
  case "$(variant_parts kairos)" in *kairos-core*) ;; *) exit 1 ;; esac
  # an overridden flavour is a variant, named after the image that ran
  use_iso kairos-hadron-v0.6.3-standard-amd64-generic-v4.8.0-k0sv1.37.2+k0s.1.iso
  case "$(variant_parts kairos)" in *k0s*) ;; *) exit 1 ;; esac
  # the locked image is not a variant at all
  unset BENCH_OVERRIDE_KAIROS_ISO_NAME
  [ "$(variant_label kairos)" = "$VARIANT_DEFAULT" ] || exit 1
  # and the kubectl to drive it with follows the unit the node runs, not the ISO hoped
  # for. STATE_DIR is redirected to a scratch dir: this must not write into the real
  # bench/.state of a suite that may be running.
  STATE_DIR="$(mktemp -d)"
  mkdir -p "$STATE_DIR/kairos"
  printf '{"kairos_service":"k0scontroller.service"}' > "$STATE_DIR/kairos/meta.json"
  [ "$(guest_kubectl)" = "sudo k0s kubectl" ] || exit 1
  printf '{"kairos_service":"k3s.service"}' > "$STATE_DIR/kairos/meta.json"
  [ "$(guest_kubectl)" = "sudo k3s kubectl" ] || exit 1
  rm -rf "$STATE_DIR"
) || die "selftest: Kairos image parsing / variant labelling is wrong (base OS would be assumed rather than read)"
log "selftest: Kairos reads its base OS and flavour off the image, and labels overrides as variants"

PROM_URL="${BENCH_PROM_URL:-http://127.0.0.1:9090}"
NAME="${1:-k3s}"
WINDOW="${BENCH_SELFTEST_WINDOW:-2}"      # minutes of real data to accumulate
export BENCH_MIN_WINDOW=1                 # collect.sh normally insists on 5m
valid_distro "$NAME" || die "unknown distro '$NAME'"

TMP="$(mktemp -d)"
STATE="$TMP/state"; RESULTS="$TMP/results"
mkdir -p "$STATE/$NAME" "$RESULTS" "$TARGETS_DIR"
export BENCH_STATE_DIR="$STATE" BENCH_RESULTS_DIR="$RESULTS"

PORT="${BENCH_SELFTEST_PORT:-$((NODE_PORT_BASE + 7))}"   # outside the per-distro block
TARGET_FILE="$TARGETS_DIR/selftest-$NAME.json"
STALE_TARGET="$TARGETS_DIR/$NAME.json"
STALE_BACKUP=""
pid=""

# POST, never GET: Prometheus answers 405 to a GET on /-/reload and every one of
# these calls was `|| true`, so they reloaded nothing at all — a changed
# prometheus.yml needed a container restart before it took effect, which is how a
# metric collect.sh depends on stayed dropped while everything looked healthy.
# Target files themselves are picked up by file_sd's refresh_interval, not by this.
prom_reload() { curl -fsS --max-time 5 -X POST "$PROM_URL/-/reload" >/dev/null 2>&1 || true; }

cleanup() {
  [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  rm -f "$TARGET_FILE"
  # put back whatever the real leg had published, so running the selftest does not
  # leave Prometheus with a hole where a distro's scrape target used to be
  [ -n "$STALE_BACKUP" ] && [ -f "$STALE_BACKUP" ] && mv "$STALE_BACKUP" "$STALE_TARGET"
  prom_reload
  rm -rf "$TMP"
}
trap cleanup EXIT

# No point burning the sample window if the observer stack is not up: an
# unreachable Prometheus is almost always "make bench-observe was never run".
curl -fsS --max-time 5 "$PROM_URL/-/ready" >/dev/null 2>&1 \
  || die "Prometheus is not answering on $PROM_URL — run: make bench-observe (or export BENCH_PROM_URL if it lives elsewhere)"

# If a real leg for this distro ran earlier, its file_sd entry is still there and
# now points at a stopped VM. Left alone, Prometheus keeps writing up=0 for it, the
# average up over the window drops to ~0.5, and collect.sh rightly concludes the
# window was blind. Move it aside for the duration and restore it at the end.
if [ -f "$STALE_TARGET" ]; then
  STALE_BACKUP="$TMP/$(basename "$STALE_TARGET").bak"
  cp "$STALE_TARGET" "$STALE_BACKUP"
  rm -f "$STALE_TARGET"
  prom_reload
  log "selftest: set the real $NAME scrape target aside (restored on exit)"
fi

log "selftest: fake node_exporter for '$NAME' on :$PORT"
python3 "$BENCH_DIR/observe/fake-exporter.py" --port "$PORT" --distro "$NAME" --seed 3 >/dev/null 2>&1 &
pid=$!

jq -n --arg t "${PROM_TARGET_HOST}:$PORT" --arg d "$NAME" \
  '[{targets:[$t], labels:{distro:$d, hostname:$d, run_id:"selftest", selftest:"true"}}]' > "$TARGET_FILE"
prom_reload

# Let real samples accumulate for the whole window, then pretend the VM finished
# provisioning long enough ago that the window is exactly the period we have data
# for. Fabricating the window *before* the exporter existed would measure empty
# minutes and report them as an idle hour.
log "selftest: accumulating ${WINDOW}m of samples (window must contain real data)"
sleep "$(( WINDOW * 60 ))"

ready_at="$(python3 -c "import datetime;print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(minutes=$((WINDOW + 1)))).strftime('%Y-%m-%dT%H:%M:%SZ'))")"
jq -n --arg d "$NAME" --arg at "$ready_at" --argjson w "$WINDOW" \
  '{distro:$d, run_id:"selftest", ready_at:$at, settle_minutes:1, idle_minutes:$w}' > "$STATE/$NAME/ready"
jq -n --arg os ubuntu --argjson mem "${VM_MEMORY}" --argjson cpus "${VM_CPUS}" \
  '{distro:"'"$NAME"'", os:$os, boot:"disk", memory_mb:$mem, cpus:$cpus,
    installer_version:"selftest", running_kubelet:"v0.0.0-selftest", target_k8s_minor:"0.0",
    datastore_label:"etcd (embedded)",
    datastore_detail:"ETCD_PORT (synthetic, for the selftest)",
    datastore_expected:"etcd (embedded)", datastore_mode:"default", datastore_mismatch:false}' \
    > "$STATE/$NAME/meta.json"

# Keyed on the selftest label rather than the distro: even with the leg's target
# file moved aside, a stale series can still carry distro="<name>", and watching
# that would time out here for a reason that has nothing to do with the fake one.
log "selftest: waiting for Prometheus to scrape $PROM_TARGET_HOST:$PORT"
waited=0
until [ "$(curl -fsSL --max-time 5 "$PROM_URL/api/v1/query" \
             --data-urlencode 'query=up{selftest="true",distro="'"$NAME"'"}' 2>/dev/null \
             | jq -r '.data.result[0].value[1] // empty')" = "1" ]; do
  [ "$waited" -lt 120 ] || die "Prometheus never reported up=1 for $NAME on :$PORT — is 'make bench-observe' running? can the container reach the host (BENCH_PROM_TARGET_HOST)? does something else already listen on :$PORT (BENCH_SELFTEST_PORT)?"
  sleep 5; waited=$((waited + 5))
done
log "selftest: scraped after ${waited}s"

out="$RESULTS/$NAME-selftest.json"
BENCH_STATE_DIR="$STATE" "$BENCH_DIR/collect.sh" "$NAME" \
  --window "$WINDOW" --out "$out" >/dev/null

got="$(jq -r '.metrics.mem_bytes' "$out")"
expect="$(python3 -c 'print(int((4 - 1.4 - 0.2 - 1.3) * 1024**3))')"
log "selftest: mem_bytes=$got (synthetic expectation ~${expect}, tolerance is the averaging window)"
awk -v g="$got" -v e="$expect" 'BEGIN{ d=(g-e)/e; if (d<0) d=-d; exit !(d < 0.25) }' \
  || die "selftest: mem_bytes is off by more than 25% — the query or the labels are wrong"

# What provisioning recorded has to survive into the row. The datastore label and
# the observer versions are the only things that let a reader tell the two tables
# apart, neither is recomputed at report time, and a silent drop here would leave a
# table that looks sourced and is not.
jq -e '.datastore.label == "etcd (embedded)" and .datastore.mode == "default"' "$out" >/dev/null \
  || die "selftest: collect.sh did not carry the recorded datastore into the row"
[ "$(jq -r '.observers.node_exporter_as_run' "$out")" = "1.13.1-fake" ] \
  || die "selftest: the row does not say which node_exporter built it (got '$(jq -r '.observers.node_exporter_as_run' "$out")') — node_exporter_build_info never reached Prometheus: either bench/observe/prometheus.yml drops it (bench/check-queries.py checks that) or the running Prometheus is still using a config from before it was edited (make bench-observe, or recreate: docker compose -f bench/observe/docker-compose.yaml up -d --force-recreate prometheus)"
log "selftest: row carries datastore='$(jq -r '.datastore.label' "$out")' node_exporter=$(jq -r '.observers.node_exporter_as_run' "$out") prometheus=$(jq -r '.observers.prometheus_as_run' "$out")"

# Exact checks. The fake exporter deliberately serves four filesystems: `/` on
# ext4 (20 GiB, 12 GiB free) and `/var` on xfs (4 GiB, 3 GiB free), which are the
# mounts an install lives on, plus a tmpfs `/run` and a containerd `overlay` that
# must NOT be counted — counting them would bill RAM as disk. Immutable bases make
# this the easiest metric to get wrong (Talos has no `/` at all, Kairos keeps state
# on /oem), so the numbers are asserted to the byte: if the mountpoint/fstype
# filter in collect.sh and the Grafana disk panels drift apart, this fails.
size="$(jq -r '.metrics.disk_size_bytes' "$out")"
used="$(jq -r '.metrics.disk_used_bytes' "$out")"
want_size="$(( 20 * 1024**3 + 4 * 1024**3 ))"
want_used="$(( 8 * 1024**3 + 1 * 1024**3 ))"
[ "$size" = "$want_size" ] || die "selftest: disk_size_bytes=$size, expected $want_size (/ + /var, no tmpfs/overlay) — the mountpoint/fstype filter is wrong"
[ "$used" = "$want_used" ] || die "selftest: disk_used_bytes=$used, expected $want_used"

cpu="$(jq -r '.metrics.cpu_percent' "$out")"
awk -v c="$cpu" 'BEGIN{ exit !(c > 0 && c < 100) }' || die "selftest: cpu_percent=$cpu out of range"

# Every metric report.py knows about must come back non-null. Named here rather
# than hardcoded so adding a column to report.py without teaching collect.sh
# about it fails the selftest instead of printing a blank cell forever.
missing="$(python3 - "$out" "$BENCH_DIR/report.py" <<'PY'
import importlib.util, json, sys
# argv[1] is the result file, argv[2] report.py — python reads this from stdin, so
# there is no __file__ to locate report.py from
spec = importlib.util.spec_from_file_location("bench_report", sys.argv[2])
report = importlib.util.module_from_spec(spec)
spec.loader.exec_module(report)
row = json.load(open(sys.argv[1]))
print(" ".join(k for k, _, _ in report.METRICS if row["metrics"].get(k) is None))
PY
)"
[ -z "$missing" ] || die "selftest: these metrics came back null: $missing"

# Continuity: the fake exporter never reboots and is always reachable, so a
# window here is by definition fully covered. Anything else means the fields
# collect.sh derives (up coverage, boot time, the rebooted flag) are broken, and
# those are what make a real row trustworthy.
[ "$(jq -r '.continuity.up_coverage' "$out")" = "1" ] || die "selftest: up_coverage should be 1 for a fake exporter that never fails"
[ "$(jq -r '.continuity.rebooted' "$out")" = "false" ] || die "selftest: continuity.rebooted should be false"
[ "$(jq -r '.continuity.samples' "$out")" != "null" ] || die "selftest: continuity.samples missing — collect.sh is not recording scrape history"
log "selftest: continuity ok (coverage=$(jq -r .continuity.up_coverage "$out"), samples=$(jq -r .continuity.samples "$out"))"

for k in disk_io_bytes net_bytes; do
  v="$(jq -r --arg k "$k" '.metrics[$k]' "$out")"
  [ "$v" != "null" ] || die "selftest: metric $k came back null"
  awk -v v="$v" 'BEGIN{ exit !(v > 0) }' || die "selftest: $k=$v should be a positive increase over the window"
  log "selftest: $k = $v"
done
log "selftest: cpu=$cpu% disk_size=$size disk_used=$used kernel=$(jq -r .kernel "$out")"
[ "$(jq -r .kernel "$out")" = "6.12.0-fake" ] || die "selftest: kernel label not read back correctly"
[ "$(jq -r .vm.cpus "$out")" = "${VM_CPUS}" ] || die "selftest: VM shape not recorded in the result"

echo
"$BENCH_DIR/report.py" --results "$RESULTS" --baseline "$NAME"
# Render every format here, not just text: a broken markdown or html template
# should surface in a two-minute selftest rather than the first time someone tries
# to paste the table into a blog post.
for fmt in markdown html json; do
  case "$fmt" in
    markdown) "$BENCH_DIR/report.py" --results "$RESULTS" --baseline "$NAME" --format markdown \
                | grep -q '^| distro' || die "selftest: markdown report has no header row" ;;
    html)     "$BENCH_DIR/report.py" --results "$RESULTS" --baseline "$NAME" --format html \
                | grep -q '<table' || die "selftest: html report has no table" ;;
    json)     "$BENCH_DIR/report.py" --results "$RESULTS" --baseline "$NAME" --format json \
                | python3 -m json.tool >/dev/null || die "selftest: json report is not valid JSON" ;;
  esac
done
log "selftest: text, markdown, html and json all rendered"
echo
log "selftest passed — scrape path, queries and report are working"
