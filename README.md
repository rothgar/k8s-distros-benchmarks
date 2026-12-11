# Kubernetes distro resource benchmark

Which Kubernetes distribution uses the fewest resources? Seven distros, each on an
identical 2 vCPU / 4 GB / 20 GB VM with its own defaults, measured with
`node_exporter` + Prometheus.

## Under load

- **Talos is the lightest node**: least memory, a third of the disk space, and about
  half of kubeadm's disk I/O.
- **kubeadm uses the least CPU**; k3s starts all pods fastest (6 s, p95 4 s).
- **RKE2 and Canonical cost the most**: ~55% more memory, ~60% more CPU and about
  double the disk I/O of kubeadm.

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used | Load avg | All Ready | p95 pod-ready | Pods |
|---|---|---|---|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd | 1.22 GiB | 🏆 **5.22%** | 61.7 MiB | 2.4 MiB | 3.84 GiB | 0.51 | 🏆 **6.0 s** | 6.0 s | 49 |
| talos* | v1.37.3 | etcd | 🏆 **1.20 GiB** (−2%) | 5.47% (+5%) | 🏆 **33.7 MiB** (−45%) | 4.4 MiB (+85%) | 🏆 **1.26 GiB** (−67%) | 1.14 (+123%) | 8.0 s (+33%) | 8.0 s (+33%) | 49 |
| k3s | v1.37.3+k3s1 | etcd | 1.52 GiB (+25%) | 7.18% (+37%) | 81.0 MiB (+31%) | 2.4 MiB (+0%) | 3.70 GiB (−4%) | 🏆 **0.38** (−26%) | 🏆 **6.0 s** (+0%) | 🏆 **4.0 s** (−33%) | 49 |
| k0s | v1.37.3+k0s | sqlite | 1.26 GiB (+4%) | 6.17% (+18%) | 70.8 MiB (+15%) | 🏆 **2.4 MiB** (+0%) | 3.65 GiB (−5%) | 0.63 (+23%) | 9.0 s (+50%) | 7.0 s (+17%) | 49 |
| kairos | v1.37.2+k3s1 | sqlite | 1.34 GiB (+10%) | 6.12% (+17%) | 89.9 MiB (+46%) | 2.9 MiB (+22%) | 3.95 GiB (+3%) | 0.71 (+39%) | 15.0 s (+150%) | 11.0 s (+83%) | 49 |
| rke2 | v1.37.3+rke2r1 | etcd | 1.87 GiB (+53%) | 8.43% (+62%) | 119.0 MiB (+93%) | 2.4 MiB (+0%) | 6.99 GiB (+82%) | 0.42 (−18%) | 8.0 s (+33%) | 7.0 s (+17%) | 49 |
| canonical | v1.36.6 | etcd | 1.92 GiB (+58%) | 8.12% (+56%) | 130.1 MiB (+111%) | 2.4 MiB (+1%) | 6.04 GiB (+57%) | 0.98 (+91%) | 11.0 s (+83%) | 10.0 s (+67%) | 49 |

\* Talos dashboard disabled. The harness polls the Kubernetes API every 10 s; for Talos
those polls come from the host over the network and add ~2 MiB to its Network column,
on the other distros they run inside the VM.

49 `pause` pods started at once, measured for 10 minutes. Percentages are against
kubeadm; 🏆 is the smallest in each column.

## Idle

- **Talos uses the least memory** and a third of the disk space of the others.
- **Least CPU**: Kairos on its defaults (SQLite), k0s on etcd. **Least disk I/O**:
  Kairos on its defaults, Talos on etcd.
- **RKE2 and Canonical use ~70% more memory** than kubeadm and the most disk I/O.

Each distro on its own defaults:

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd | 853.4 MiB | 2.48% | 128.3 MiB | 🏆 **3.4 MiB** | 3.83 GiB |
| talos | v1.37.3 | etcd | 🏆 **786.9 MiB** (−8%) | 2.15% (−13%) | 125.7 MiB (−2%) | 4.3 MiB (+27%) | 🏆 **1.27 GiB** (−67%) |
| k3s | v1.37.3+k3s1 | etcd | 1.10 GiB (+32%) | 1.92% (−22%) | 254.8 MiB (+99%) | 5.8 MiB (+69%) | 3.71 GiB (−3%) |
| k0s | v1.37.3+k0s | sqlite | 861.3 MiB (+1%) | 1.45% (−41%) | 193.0 MiB (+50%) | 5.4 MiB (+58%) | 3.66 GiB (−4%) |
| kairos | v1.37.2+k3s1 | sqlite | 893.9 MiB (+5%) | 🏆 **1.23%** (−50%) | 🏆 **106.9 MiB** (−17%) | 4.0 MiB (+18%) | 3.93 GiB (+3%) |
| rke2 | v1.37.3+rke2r1 | etcd | 1.38 GiB (+66%) | 4.18% (+68%) | 300.6 MiB (+134%) | 14.7 MiB (+328%) | 7.00 GiB (+83%) |
| canonical | v1.36.6 | etcd | 1.41 GiB (+69%) | 2.55% (+3%) | 384.9 MiB (+200%) | 5.8 MiB (+69%) | 6.03 GiB (+58%) |

Every distro on etcd:

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd | 843.2 MiB | 2.00% | 151.5 MiB | 5.5 MiB | 3.86 GiB |
| talos* | v1.37.3 | etcd | 🏆 **771.3 MiB** (−9%) | 2.63% (+31%) | 🏆 **135.5 MiB** (−11%) | 4.3 MiB (−21%) | 🏆 **1.27 GiB** (−67%) |
| k3s | v1.37.3+k3s1 | etcd | 1.07 GiB (+30%) | 1.62% (−19%) | 158.6 MiB (+5%) | 3.6 MiB (−35%) | 3.69 GiB (−4%) |
| k0s | v1.37.3+k0s | etcd | 901.8 MiB (+7%) | 🏆 **1.30%** (−35%) | 178.6 MiB (+18%) | 🏆 **3.4 MiB** (−39%) | 3.74 GiB (−3%) |
| kairos | v1.37.2+k3s1 | etcd | 949.8 MiB (+13%) | 1.76% (−12%) | 179.1 MiB (+18%) | 4.1 MiB (−26%) | 4.08 GiB (+6%) |
| rke2 | v1.37.3+rke2r1 | etcd | 1.38 GiB (+68%) | 3.79% (+89%) | 273.9 MiB (+81%) | 3.6 MiB (−34%) | 6.97 GiB (+81%) |
| canonical | v1.36.7 | etcd | 1.45 GiB (+76%) | 3.02% (+51%) | 410.2 MiB (+171%) | 5.8 MiB (+6%) | 6.05 GiB (+57%) |

\* Talos dashboard disabled.

A fresh single-node cluster left alone for 60 minutes.

## Single-node only: KubeSolo

- **At idle KubeSolo is the lightest of the three**: 18% less memory than kubeadm,
  about a third of its CPU and 37% less disk I/O.
- **Under load it keeps the lowest memory and load average** but uses 13% more CPU
  than kubeadm, and the last of the 49 pods was Ready after 9 s.
- It still runs on Ubuntu, so Talos (1.27 GiB) needs far less disk space.

Trade-offs: no scheduler (a webhook sets each pod's node), no etcd (SQLite behind
Kine only), no overlay network, and it can never add a second node. It bundles
Kubernetes v1.36, not 1.37. That is why it is kept out of the tables above.

Idle, each on its defaults:

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd | 853.4 MiB | 2.48% | 128.3 MiB | 3.4 MiB | 3.83 GiB |
| k3s | v1.37.3+k3s1 | etcd | 1.10 GiB (+32%) | 1.92% (−22%) | 254.8 MiB (+99%) | 5.8 MiB (+69%) | 3.71 GiB (−3%) |
| kubesolo | v1.36.6+kubesolo-v1.3.2 | sqlite | 🏆 **700.1 MiB** (−18%) | 🏆 **0.89%** (−64%) | 🏆 **80.5 MiB** (−37%) | 🏆 **3.3 MiB** (−4%) | 🏆 **3.33 GiB** (−13%) |

Under load:

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used | Load avg | All Ready | p95 pod-ready | Pods |
|---|---|---|---|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.3 | etcd | 1.22 GiB | 🏆 **5.22%** | 61.7 MiB | 2.4 MiB | 3.84 GiB | 0.51 | 🏆 **6.0 s** | 6.0 s | 49 |
| k3s | v1.37.3+k3s1 | etcd | 1.52 GiB (+25%) | 7.18% (+37%) | 81.0 MiB (+31%) | 2.4 MiB (+0%) | 3.70 GiB (−4%) | 0.38 (−26%) | 🏆 **6.0 s** (+0%) | 4.0 s (−33%) | 49 |
| kubesolo | v1.36.6+kubesolo-v1.3.2 | sqlite | 🏆 **1.11 GiB** (−9%) | 5.91% (+13%) | 🏆 **60.2 MiB** (−2%) | 🏆 **2.4 MiB** (−1%) | 🏆 **3.34 GiB** (−13%) | 🏆 **0.16** (−69%) | 9.0 s (+50%) | 🏆 **2.0 s** (−67%) | 49 |

KubeSolo v1.3.2, one run each, installed with `get.kubesolo.io` on its defaults (plus
kubectl, which it does not ship).
kubeadm and k3s rows are the ones from the tables above.

## kinc (measured on a different host)

- **At idle kinc uses 22% more memory than kubeadm** (about 190 MiB) and 24% more
  disk space. Its CPU is 0.3 points higher.
- **Under load the two are level** on memory and CPU, and all 49 pods were Ready
  in 6 s, against kubeadm's 15 s on this host.

These rows come from a different host than the tables above: an 8-thread Fedora
workstation in normal use. kubeadm was re-measured on it beside kinc, and the
percentages are against that kubeadm. A run on the same host as the other tables
should replace them. kubeadm's 15 s to all Ready is a quirk of this host; the load
table above has 6 s.

Idle, 2 vCPU / 4 GB, each on its defaults:

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.4 | etcd | 🏆 **855.0 MiB** | 🏆 **2.04%** | 147.4 MiB | 3.4 MiB | 🏆 **3.86 GiB** |
| kinc | v1.37.4 | etcd | 1.02 GiB (+22%) | 2.33% (+14%) | 🏆 **124.2 MiB** (−16%) | 🏆 **3.0 MiB** (−12%) | 4.77 GiB (+24%) |

Under load, 2 vCPU / 4 GB:

| distro | kubernetes | datastore | Memory | CPU | Disk I/O | Network | Disk used | Load avg | All Ready | p95 pod-ready | Pods |
|---|---|---|---|---|---|---|---|---|---|---|---|
| kubeadm | v1.37.4 | etcd | 1.22 GiB | 4.77% | 🏆 **62.5 MiB** | 2.1 MiB | 🏆 **3.88 GiB** | 0.26 | 15.0 s | 12.0 s | 49 |
| kinc | v1.37.4 | etcd | 🏆 **1.20 GiB** (−2%) | 🏆 **4.46%** (−6%) | 65.0 MiB (+4%) | 🏆 **1.5 MiB** (−29%) | 4.79 GiB (+23%) | 🏆 **0.24** (−8%) | 🏆 **6.0 s** (−60%) | 🏆 **1.0 s** (−92%) | 49 |

Pods each distro runs itself, outside the harness's own monitoring pod and CNI
canary, counted once the node is Ready (same host, one count each):

| distro | pods | running | namespaces |
|---|---|---|---|
| kubesolo | 1 | 1 | kube-system 1 |
| k0s | 4 | 4 | kube-system 4 |
| talos | 7 | 7 | kube-system 7 |
| canonical | 7 | 3 | kube-system 7 |
| kubeadm | 8 | 8 | kube-system 7, kube-flannel 1 |
| k3s | 8 | 3 | kube-system 8 |
| kairos | 8 | 3 | kube-system 8 |
| kinc | 10 | 10 | kube-system 9, local-path-storage 1 |
| rke2 | 22 | 12 | kube-system 22 |

Pods that aren't running are mostly finished one-off install jobs.

kinc v1.37.4-2, one run each, installed with kinc's own
`tools/ci-prepare-host.sh` and `tools/deploy.sh` on its defaults. Under load the
nodes report different `pause:3.10.2` digests, but the bytes are the same: kubeadm's
containerd reports the multi-arch index and kinc's CRI-O reports the amd64 manifest
inside it.

## Pre-release: Talos v1.15.0-beta.1

- **No clear change at idle**: memory is slightly lower, and CPU moved by about half a
  point in opposite directions with the dashboard on and off, which is within
  run-to-run noise.
- **Under load the resources match v1.14.7**, but all 49 pods took 17 s to be Ready
  versus 8 s (one run, not yet repeated).

| test | Talos | Memory | CPU | Disk I/O | Network | Disk used |
|---|---|---|---|---|---|---|
| Idle, defaults (dashboard on) | v1.14.7 | 786.9 MiB | 2.15% | 125.7 MiB | 4.3 MiB | 1.27 GiB |
| | **v1.15.0-beta.1** | 783.7 MiB | 2.65% | 160.9 MiB | 7.1 MiB | 1.28 GiB |
| Idle, dashboard off | v1.14.7 | 771.3 MiB | 2.63% | 135.5 MiB | 4.3 MiB | 1.27 GiB |
| | **v1.15.0-beta.1** | 738.0 MiB | 2.11% | 124.0 MiB | 4.3 MiB | 1.27 GiB |
| Under load, dashboard off | v1.14.7 | 1.20 GiB | 5.47% | 33.7 MiB | 4.4 MiB | 1.26 GiB |
| | **v1.15.0-beta.1** | 1.20 GiB | 5.49% | 31.6 MiB | 5.0 MiB | 1.26 GiB |

One run each, same VM and Kubernetes v1.37.3. Kept apart from the main tables until
v1.15.0 is released.

## What is compared

| distro | installed by | on |
|---|---|---|
| `kubeadm` | `kubeadm init` + Flannel | Ubuntu 24.04 |
| `talos` | Image Factory installer, `talosctl apply-config`, `bootstrap` | Talos |
| `k3s` | official script, on the harness's own standalone etcd (`bench-etcd.service`) | Ubuntu 24.04 |
| `k0s` | official script | Ubuntu 24.04 |
| `rke2` | official script | Ubuntu 24.04 |
| `canonical` | `snap install k8s --channel=…` | Ubuntu 24.04 |
| `kairos` | live ISO → `kairos-agent manual-install`, k3s bundled | Hadron (Kairos' musl+systemd base since v4.4.0) |
| `kinc` | `tools/ci-prepare-host.sh` + `tools/deploy.sh`, rootless Podman (kubeadm, CRI-O and Antrea inside the node container) | Ubuntu 24.04 |
| `kubesolo` | official script (`get.kubesolo.io`); single node only, so it has its own table | Ubuntu 24.04 |

## Caveats

Details are in [bench/README.md](bench/README.md).

- The datastore column is what the node was found running, not what was asked for.
- k3s and Kairos run etcd as a separate service, never embedded, so every etcd row
  is comparable.
- Canonical is on Kubernetes 1.36 (no 1.37 snap yet) and gets 4 GB though it
  recommends 8. k0s and Kairos trail by one patch release.
- Each distro keeps its default CNI, which affects CPU and network.
- Network numbers are only comparable within this harness (QEMU user-mode networking).
- Talos keeps its dashboard on in the defaults table; it is off in the etcd and load tables.

## Run it

```bash
make deps                # host tool check (needs /dev/kvm, docker, ~25 GB for VM disks)
make versions-refresh    # resolve every version from versions.conf
make bench-observe       # Prometheus :9090 + Grafana :3000 (admin/admin)
make bench-images        # golden base images, size + sha verified
make bench-selftest      # no VMs: proves scrape -> query -> collect -> report
make bench-quick         # short windows, ~3-4h — try this first
make bench-suite         # as shipped, 60 idle minutes each, ~9-10h
make bench-suite-etcd    # every node on etcd
make bench-load-suite    # under load: 50 pinned pause pods, 10 min each, ~3.5h
make bench-report        # the table, as percentages vs kubeadm
make bench-report-etcd   # that table, and fail if any row is not on etcd
make bench-report-load   # the load table
make bench-teardown  make bench-clean
```

One distro at a time, for debugging:

```bash
bench/provision.sh k3s;  bench/collect.sh k3s --window 15;  bench/report.py
bench/vm.sh logs k3s
```

- Keep the host otherwise idle while a suite runs.
- Results land in `bench/results/<distro>-<run>.json`.
- Every version is set in [`versions.conf`](versions.conf): `auto` follows upstream,
  an exact value pins it. `versions.env` and `versions.lock.json` are generated.

## Layout

```
versions.conf            every version + URL intent
Makefile                 versions, deps, VM lab, bench-* targets
bench/README.md          criteria, fairness rules, known limits
bench/                   lib.sh  vm.sh  provision.sh + provision/  collect.sh  load.sh
                         report.py  run.sh  selftest.sh  observe/  results/
```

The Makefile also carries an older QEMU lab (`flatcar-*`, `fcos-*`, `kairos-*`,
`nix-*`, `talos-*`, `microos-*`). Its images and keys are not in this repo, and the
benchmark does not use it.
