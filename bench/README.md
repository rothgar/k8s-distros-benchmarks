# Which Kubernetes distribution uses the fewest resources?

An automated re-run of [Which Kubernetes is the
smallest?](https://www.siderolabs.com/blog/which-kubernetes-is-the-smallest):
identical VMs, one Kubernetes version, each distro installed from factory state,
then measured while idle — and, with `--load`, while occupied.

## What is measured

Five blog metrics from `bench/collect.sh`, plus a disk column the blog lacked:

| Column | PromQL, over the window |
|---|---|
| Memory | `MemTotal − MemFree − Buffers − Cached` (the blog's definition) |
| CPU | `increase(node_cpu_seconds_total{mode=~"system\|user"}) / increase(node_cpu_seconds_total)` × 100 |
| Disk I/O | `increase(read_bytes_total) + increase(written_bytes_total)` |
| Network | same for `node_network_{receive,transmit}_bytes_total`, `NET_DEV` excluding lo/veth/CNI/tap |
| Disk used | `sum(node_filesystem_size_bytes − avail_bytes)` over `FS_MOUNTS` |
| Filesystem | `sum(node_filesystem_size_bytes)` over the same mounts |

Both disk columns because they answer different questions: bytes occupied versus
the partition the distro carved. Kairos reports 124 GB of filesystem for a 6.4 GB
install. `FS_MOUNTS` is an explicit allowlist (`/`, `/var`, `/oem`,
`/system/state`, …) minus pseudo-filesystems (`tmpfs`, `overlay`, `erofs`, …);
`bench/check-queries.py` fails if the Grafana panels ever drift from it.

Continuity is enforced, not printed: a changed `node_boot_time_seconds` means the
node rebooted and `collect.sh` refuses to average across two boots
(`BENCH_ALLOW_REBOOTED_WINDOW=1` overrides); `up` coverage below 95% warns
sequentially and is fatal under `--parallel` (`BENCH_ALLOW_BLIND_WINDOW=1`).

Each run also counts the pods the distro runs itself, once it is Ready and before
the window. The harness's own `bench-monitoring` namespace and its CNI canary pod
are left out. The count is saved in the row's meta as `system_pods` (total, running,
containers, and by namespace), and `report.py` prints it under the table. It is a
fact about the row, not a metric: a distro that ships storage or a heavier CNI
carries more pods, and the memory column should be read with that in mind.

**Inclusion rule (the blog's):** only distros that can grow into a real cluster —
control plane and etcd on the node, workers possible. KinD, minikube and
sqlite-only k3s are out.

| Distro | Runs on | Kubernetes from | Datastore as measured | `--datastore=etcd` |
|---|---|---|---|---|
| `kubeadm` (baseline) | Ubuntu 24.04 | `pkgs.k8s.io` for `K8S_MINOR` | etcd, stacked static pod | unchanged |
| `talos` | Talos Linux | `machine.kubelet.image` | etcd, appliance service | unchanged |
| `k3s` | Ubuntu 24.04 | `INSTALL_K3S_VERSION` | **etcd as its own process** (`bench-etcd.service`, loopback TLS) — never `--cluster-init` | unchanged |
| `k0s` | Ubuntu 24.04 | `K0S_VERSION`, `k0s install controller --single` | **SQLite behind Kine** — measured: the API server uses `unix:/run/k0s/kine/kine.sock:2379` despite `storage.type` defaulting to etcd | `/etc/k0s/k0s.yaml` with `storage.type: etcd`, written before first start |
| `rke2` | Ubuntu 24.04 | `INSTALL_RKE2_VERSION` | etcd, its own process (`/var/lib/rancher/rke2/server/db/etcd`) — what a flagless `rke2 server` gives you | unchanged (`cluster-init` would swap in *embedded* etcd: a different thing under test) |
| `canonical` | Ubuntu 24.04 | `k8s` snap, `<minor>/stable` | etcd (`k8s-dqlite` was removed in 1.36) | unchanged |
| `kairos` | **Hadron** (Kairos' musl+systemd base; the only amd64 ISO since v4.4.0) + bundled k3s | fixed by the ISO chosen at resolve time | **SQLite behind Kine** | the same `bench-etcd.service` against the bundled k3s; `/etc/k0s/k0s.yaml` where the image bundles k0s |
| `kinc` | Ubuntu 24.04, rootless Podman | `ghcr.io/t0masd/kinc:<KINC_VERSION>` (kubeadm + CRI-O inside one node container) | etcd, stacked static pod inside the node container | unchanged |

`kubesolo` is measured separately (`SOLO_DISTROS` in `bench/lib.sh`): it is built for
one node only, with no scheduler (a webhook sets the node name), no etcd (Kine on
SQLite, always) and no overlay network, so it cannot meet the main comparison's
multi-node rule. Ubuntu 24.04, installed with `get.kubesolo.io` on its defaults at
`KUBESOLO_VERSION`, which bundles its own Kubernetes minor. It never runs in the
default suite and `report.py` leaves it out unless `--distros` names it:

    bench/run.sh --distros=kubesolo [--load-only]
    bench/report.py --distros kubeadm,k3s,kubesolo

## Two tables, because there are two fair questions

The blog asks for "control plane and etcd—or embedded etcd—on each node" and says
sqlite builds were not tested. Installing things the easy way does not always obey
that: k0s and the bundled Kairos k3s run on SQLite behind Kine. So both answers are
published:

| question | command |
|---|---|
| what does installing it the easy way cost? | `make bench-suite` → `make bench-report` |
| what does each control plane cost? | `make bench-suite-etcd` → `make bench-report-etcd` (fails if any row is not on etcd) |

Only the `k0s` and `kairos` legs change, so after a defaults run the second table is
`bench/run.sh --distros=k0s,kairos --datastore=etcd` away, not nine more hours.
A sqlite-normalised table is not on offer at all: Talos compiles etcd in with no
Kine path, and Canonical deleted `k8s-dqlite` in 1.36.

**One permission the blog grants is declined: no row runs embedded etcd.** Embedded
means the etcd threads live inside the k3s process, so its memory, disk I/O and
"what does this node run" stop being comparable with every row where etcd stands
alone. The k3s and Kairos legs therefore run a pinned etcd binary (`ETCD_VERSION`,
checksummed from the lock) as `bench-etcd.service` with TLS on loopback — what
kubeadm pays, so k3s is not the one row measured for free — and k3s joins it as any
external datastore. Rows carry proof, not claims: the probe sees the second binary
(`ETCD_PROC`/`ETCD_BIN`) ⇒ plain `etcd`; a lone 2379 listener ⇒ `etcd (embedded)`;
`--cluster-init` in a server's argv ⇒ `etcd (embedded)`, decisive; a SQLite database
left on disk kills the leg before the window.

Three properties this is built to enforce:

- **Labels come from the node, not the flag.** Each Ready node is probed for a
  SQLite file, an etcd manifest, an etcd process, a 2379 listener and the API
  server's own `--etcd-servers`; the evidence is kept in `datastore.detail`.
  Disagreement with the requested mode warns and is printed in the table.
- **Rows are keyed on (distro, datastore, variant, phase).** An "RKE2" row averaged
  over one sqlite run and one etcd run describes a cluster that never existed.
- **A probe that sees nothing says `unknown`**, never a guessed `sqlite`. Absence of
  a file is not evidence; paths move between releases.

## Variants — measuring something that is not the pinned configuration

A `talos` row averaged over dashboard-on, dashboard-off and a beta is the same
mistake as averaging sqlite with etcd, so variants are a row key alongside distro
and datastore. Labels come from what provisioning *observed*: Talos reads its kernel
args back from `/proc/cmdline` over the machine API and derives `dashboard on|off`;
its version comes from `talosctl version` on the node, then the request, then the
lock. `BENCH_OVERRIDE_<KEY>` beats `versions.lock.json` for one process and never
writes to it, so an exploratory row cannot rewrite a published pin — and only keys
already in the lock may be overridden, because unrestricted indirection would happily
overwrite `PATH`. Both the pinned and the used value land in `provenance`.

```bash
BENCH_TALOS_EXTRA_KERNEL_ARGS=console=ttyS0,talos.dashboard.disabled=1 bench/run.sh --distros=talos   # dashboard off
BENCH_OVERRIDE_TALOS_VERSION=v1.15.0-beta.0 bench/run.sh --distros=talos        # beta, K8s still 1.37
```

Kairos is where this matters most: "Kairos" names a wrapper, not an OS. Base and
bundled Kubernetes are read from the image name (v4.x and v3.x shapes), then
confirmed against `/etc/os-release` — if they disagree, the row believes the node.
The published row says `hadron v0.6.3`, which is not the Alpine-era Kairos with k3s
1.30–1.32 the Sidero post measured. A `core` image (no bundled Kubernetes, so it
fails the blog's criteria) labels itself `kairos-core`. Publish the pinned
comparison with `bench/report.py --variant default`.

## The load table — the same clusters while they are working

Same VMs, same observers, same queries; only the window changes. Each leg settles,
applies a crowd of bare pods, and measures ten minutes with the cluster occupied:

```bash
make bench-load-suite              # all eight, ~4h
bench/run.sh --distros=k3s --load  # idle window AND a load window
bench/report.py --load             # the table
```

The workload is identical everywhere or the table is not a comparison:

- one payload, the pinned `PAUSE_IMAGE`; each row records the `imageID` digest its
  own node pulled, and the report says whether every row ran the same bytes;
- one `kubectl apply` for the whole burst, after a warmup pod is Ready, so the
  one-time pull is outside the timed path;
- the window starts at the **last** pod's Ready transition, so a slow scheduler
  cannot bank its distro's quiet minutes;
- latencies from node-side timestamps only (`creationTimestamp` vs the Ready
  condition), one clock per cluster;
- the API polled the same way everywhere (pod and node list every 10 s);
- control-plane tolerations, so bare pods land on the one node of any distro.

`BENCH_LOAD_PODS` (50 — the honest saturation point for 2 vCPU; at 200 everything
queues for the same sandbox budget and the table flattens) and `BENCH_LOAD_WINDOW`
(600 s). A distro that misses the Ready deadline records `timed_out` with the count
that made it and is named in the table, rather than returning a flattering zero.
Load rows and idle rows never share a table or an average.

## Running it

```bash
make deps                 make versions-refresh   make bench-observe   make bench-images
make bench-selftest       # no VMs, ~3 min — run this before anything expensive
make bench-quick          # 5m settle + 15m idle, ~3-4h
make bench-suite          # 10m settle + 60m idle x 7, ~9-10h
make bench-load-suite     # the occupied table, ~3.5h
bench/run.sh --distros=kubeadm,talos          # a slice
make bench-provision DISTRO=k3s; make bench-status; make bench-report
```

`bench-selftest` serves a synthetic exporter, registers it, waits for a real scrape,
collects a real window and prints the report — a broken query shows up in three
minutes instead of after nine hours. `--parallel` idles VMs together, but only with
`distros × VM_CPUS` and `distros × VM_MEMORY` genuinely free, or you measure host
contention. Rows are `bench/results/<distro>-<runid>.json`; `report.py` renders text,
`--format markdown|html|json` with `--baseline`.

## Versions

One file: [`../versions.conf`](../versions.conf) — channels and pins, no URLs, and no
tag hardcoded anywhere else.

```bash
make versions   make versions-refresh   make versions-check   # check before a suite
```

`resolve-versions.sh` writes `versions.env` (shared by make and shell) and
`versions.lock.json` (provenance per value: resolved live, pinned, or cached). Any
`auto` can be replaced with an exact version to freeze a run; pinned values are used
verbatim and never queried. Rolling images (Ubuntu cloud, MicroOS) are identified by
build date plus the sha256 actually downloaded. Instruments are pinned the same way
(`PROMETHEUS_VERSION`, `GRAFANA_VERSION`, `NODE_EXPORTER_VERSION`): nothing that
produces a number is `latest`. If an upstream is unreachable the resolver falls back
to the lock, then a documented default, and says which. Kairos pins whatever its ISO
carries, read back out of the asset name. A distro that lands on a different minor
than `K8S_MINOR` warns and prints what the node actually ran.

## Why a separate harness from `make <distro>-start`

Four properties of the interactive targets make them unusable for measurement: they
pass `accel=kvm:tcg` (silent CPU emulation = fiction; `vm.sh` asserts `/dev/kvm` and
fails loudly); they run in the foreground with no pidfile; `-snapshot` throws the
install away, putting the install inside the idle window; and fixed ports allow only
one VM at a time (each distro now owns a block: SSH `2230+i`, exporter `9110+i`, API
`6450+i`, Talos `50000+i`). Two bugs in the surviving manual targets were fixed on
the way: `microos-start` booted the base image instead of its overlay, and
`flatcar-start` delegated `-smp` to the *host's* CPU count.

## Fairness rules baked in

- one `K8S_MINOR` for all eight; identical `VM_CPUS`/`VM_MEMORY`/`VM_DISK`;
- the same `node_exporter` manifest and version everywhere (kinc: the same image and
  arguments, started on the VM — see Known limits), ready before the window
  opens — otherwise `collect.sh` refuses to produce a row;
- Ubuntu base masks `unattended-upgrades`, `apt-daily*` and `motd-news` and removes
  the swapfile; `provision.sh` verifies they stayed off;
- `kubeadm`'s control-plane taint is removed, or the exporter cannot schedule on the
  only node and the baseline row comes back empty;
- nothing SSHes into a VM during the window — the scrape is the only outside traffic;
- defaults are kept (no `--disable=traefik`, no tuning). Talos keeps its local
  dashboard on in the default idle suite; the etcd and load-only suites turn it off.
  Since Talos 1.14 kernel args belong to the installer image, so the harness asks
  [Image Factory](https://factory.talos.dev) for a schematic carrying `console=ttyS0`
  (plus `talos.dashboard.disabled=1` when the dashboard is off).

## Known limits

- **Network is comparable only within this harness** — QEMU user-mode (slirp)
  networking puts every row behind the same emulation path. Publishable figures need
  tap/bridge and a full re-run.
- **Immutable disk accounting is a trap** (see `FS_MOUNTS` above). Talos has no `/`
  series at all. Sanity-check a row with `bench/vm.sh ssh <distro> df -h`.
- **kinc's node-exporter runs on the VM, not in the cluster.** Its kubelet is inside
  a rootless container, so a hostNetwork/hostPath pod would report the container's
  network namespace and overlay root, not the VM. The same image runs with the
  manifest's own arguments under rootful Podman (`--net=host --pid=host`), and the
  row records `observers.node_exporter_placement`; it is still the only row whose exporter
  is not a pod.
- **CNIs differ** — Flannel (kubeadm, Talos), kube-router (k0s), Canal (RKE2), Antrea (kinc), k3s's
  own (k3s, Kairos), the snap's (Canonical). That is part of what "this distribution"
  means, and it is a real variable in CPU/network deltas.
- **One idle hour is not reproducible to the decimal.** Use `--runs=3` and read the
  run count in the row. Never run a suite while compiling or building containers.
- `canonical` recommends 8 GB and is given 4 for comparability; raising `VM_MEMORY`
  means re-running every row.
- **Canonical can lag a whole minor**: 1.37 has no stable snap track here, so that
  row measures `1.36-classic/stable` and says so (`CANONICAL_K8S_RISK=candidate`
  changes what "its own defaults" means). `k0s` usually trails one patch.

## Layout

```
bench/
  lib.sh                 helpers, distro registry, ports, datastore probe + classifier
  resolve-versions.sh    versions.conf -> versions.env + versions.lock.json
  check-deps.sh  fetch-images.sh  vm.sh                 host check, images, VM lifecycle
  provision.sh           orchestrator: pre -> install -> ready -> observe
  provision/             per-distro installers, the shared Ubuntu base, standalone-etcd.sh
  collect.sh             PromQL over one window -> results/*.json   (--phase idle|load)
  load.sh                pod burst + load window
  report.py              the tables (text, markdown, html, json)
  run.sh                 the suite: --distros= --datastore= --runs= --parallel --load
  selftest.sh            the measurement path with fake exporters, no VMs
  observe/               compose (Prometheus + Grafana), scrape targets, exporter manifest
  .state/<distro>/       overlay, pidfile, serial.log, meta.json, ready    results/  rows
```

## Troubleshooting

| Symptom | Where to look |
|---|---|
| VM will not start (`accel=kvm`) | `/dev/kvm` missing or not writable: add yourself to the `kvm` group |
| `QEMU exited` seconds after boot | `bench/vm.sh logs <distro>` (QEMU stderr + serial + apply-config log) |
| never reaches Ready | `bench/vm.sh logs <distro>`, then `console <distro>`; Talos: `talosctl logs --nodes 127.0.0.1 --endpoints 127.0.0.1:50015 --talosconfig bench/.state/talos/config/talosconfig` |
| Talos rejects the machine config | the schema error is in `bench/.state/talos/apply-config.log`; patch with `gen config` flags, never yq over the whole file |
| `no data for mem_bytes` | exporter or port: `make bench-status`, Prometheus targets at `:9090/targets` |
| `the node rebooted inside the window` | true positive: re-run the leg, or keep it with `BENCH_ALLOW_REBOOTED_WINDOW=1` |
| low `up` coverage in `--parallel` | host oversubscribed: give it `n × VM_CPUS` / `n × VM_MEMORY` or run sequentially |
| SSH never comes up | first boot runs `apt-get upgrade`; raise `BENCH_SSH_TIMEOUT` |
| Kairos install seems stuck | `BENCH_KAIROS_INSTALL_TIMEOUT`, `bench/vm.sh logs kairos` |
| version resolution rate-limited | export `GITHUB_TOKEN`, or authenticate `gh` |
| every target `DOWN` | container cannot reach the host: `extra_hosts`, or `BENCH_PROM_TARGET_HOST=127.0.0.1` |

The Talos **live ISO** prints nothing to serial (no `console=ttyS0`), which is why the
machine config adds it and why that leg is diagnosed through its API.
