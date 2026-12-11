#!/usr/bin/env python3
"""Turn bench/results/*.json into the comparison table.

Same framing as the Sidero Labs post: one baseline (kubeadm) and every other row
as a percentage of it. Numbers are averages/totals over the measured window, and
the smallest number in every measured column is marked: the table exists to
answer "which distro is the smallest", so it says.

    bench/report.py                       # idle table, text, vs kubeadm
    bench/report.py --load                # the load table (bench/load.sh rows)
    bench/report.py --datastore etcd      # only etcd-backed rows: the blog's comparison
    bench/report.py --variant default     # only the pinned configuration
    bench/report.py --baseline talos
    bench/report.py --format markdown     # or html, json
    bench/report.py --run-id 20261204-113000,20261205-071059

Rows are keyed by (distro, datastore, variant), and idle and load rows never
share a table. Runs with the same key are averaged; runs with different keys are
never merged, because the result would describe a machine that never existed:

  datastore  what the node was *observed* running (bench/provision.sh probes it).
             The blog compares control planes on etcd, but k0s and the k3s that
             Kairos bundles ship on SQLite behind Kine, so both show up as such.
  variant    anything else that makes the node a different machine from the
             pinned one: Talos with its dashboard on, an overridden version.
             Shown as `talos·dashboard-on`.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import statistics
import sys
from collections import defaultdict

COMMON_METRICS = [
    ("mem_bytes", "Memory", "bytes"),
    ("cpu_percent", "CPU", "percent"),
    ("disk_io_bytes", "Disk I/O", "bytes"),
    ("net_bytes", "Network", "bytes"),
    ("disk_used_bytes", "Disk used", "bytes"),
]
# Two disk numbers in the idle table because they answer different questions:
# bytes the install occupies, and the size of the filesystems that hold it. On
# an immutable base the second can dwarf the first (Kairos: 124 GB for a 6.4 GB
# install), so showing only one invites the mistake the blog warned about.
IDLE_METRICS = COMMON_METRICS + [("disk_size_bytes", "Filesystem", "bytes")]
# The load table: same queries over the load window, plus what a schedulable
# cluster is judged on — how long the crowd took, and its slowest tolerated member.
LOAD_METRICS = COMMON_METRICS + [
    ("load1_avg", "Load avg", "raw"),
    ("apply_to_last_ready_seconds", "All Ready", "seconds"),
    ("p95_pod_ready_seconds", "p95 pod-ready", "seconds"),
    ("pods", "Pods", "count"),
]
# These three columns come from a row's load block, not its metrics block.
LATENCY_KEYS = ("apply_to_last_ready_seconds", "p95_pod_ready_seconds")
LOAD_BLOCK_KEYS = LATENCY_KEYS + ("pods",)

# The table being rendered; main() switches it to LOAD_METRICS for --load.
METRICS = IDLE_METRICS

ORDER = ["kubeadm", "talos", "k3s", "k0s", "kairos", "rke2", "canonical", "kinc", "kubesolo"]
# Single-node-only distros: left out of every table unless --distros names them.
SOLO = {"kubesolo"}


def human_seconds(n: float | None) -> str:
    if n is None:
        return "—"
    n = float(n)
    if n < 1:
        return f"{n * 1000:.0f} ms"
    if n < 120:
        return f"{n:.1f} s"
    return f"{n / 60:.1f} min"


def human_bytes(n: float | None) -> str:
    if n is None:
        return "—"
    v = float(n)
    if abs(v) < 1024:
        return f"{int(v)} B"
    for u in ("KiB", "MiB"):
        v /= 1024.0
        if abs(v) < 1024:
            return f"{v:.1f} {u}"
    v /= 1024.0  # two decimals from GiB up: 1.23 and 1.20 must not both read "1.2"
    return f"{v:.2f} GiB" if abs(v) < 1024 else f"{v / 1024.0:.2f} TiB"


def fmt(kind: str, value: float | None) -> str:
    if value is None:
        return "—"
    if kind == "percent":
        return f"{value:.2f}%"
    if kind == "bytes":
        return human_bytes(value)
    return f"{value:.2f}"


def row_datastore(d: dict) -> str:
    """The datastore label collect.sh copied out of the provisioning record."""
    ds = d.get("datastore") or {}
    return str(ds.get("label") or "unknown")


def row_variant(d: dict) -> str:
    """What else about this node differs from the pinned default configuration.

    Rows written before variants existed have no field and are the default
    configuration, which is the truth for them: no override was in effect.
    """
    return str(d.get("variant") or "default")


def row_overrides(d: dict) -> list:
    prov = d.get("provenance") or {}
    ov = prov.get("overrides")
    return ov if isinstance(ov, list) else []


def load(results_dir: str, run_id: str | None, want: list[str] | None,
         datastore: str, variant: str, phase: str = "idle") -> dict[tuple[str, str, str], list[dict]]:
    """Group the result files that pass the filters by (distro, datastore, variant)."""
    by_key: dict[tuple[str, str, str], list[dict]] = defaultdict(list)
    # comma-separated: a published table can span suites (a re-measured row or two)
    run_ids = [s.strip() for s in run_id.split(",")] if run_id else None
    paths = sorted(glob.glob(os.path.join(results_dir, "*.json")))
    for p in paths:
        try:
            with open(p) as fh:
                d = json.load(fh)
        except (OSError, json.JSONDecodeError) as e:
            print(f"warn: skipping {p}: {e}", file=sys.stderr)
            continue
        if "metrics" not in d:
            continue
        # rows written before phases (or variants) existed are idle, default rows
        if d.get("phase", "idle") != phase:
            continue
        if run_ids and d.get("run_id") not in run_ids:
            continue
        if want and d.get("distro") not in want:
            continue
        if not want and d.get("distro") in SOLO:
            continue
        label = row_datastore(d)
        if datastore != "any" and not label.startswith(datastore):
            continue
        vt = row_variant(d)
        if variant == "default" and vt != "default":
            continue
        if variant not in ("any", "default") and vt != variant:
            continue
        by_key[(d["distro"], label, vt)].append(d)
    return by_key


def load_metric_value(r: dict, key: str):
    """One of the LOAD_BLOCK_KEYS, from a row's load block."""
    ld = r.get("load") or {}
    if key == "p95_pod_ready_seconds":
        return (ld.get("pod_ready_seconds") or {}).get("p95")
    return ld.get(key)


def _cni_status(runs: list[dict]) -> str:
    """Can this node run an ordinary pod? A load window that scheduled its whole
    burst is the demonstration and outranks the provisioning canary; only a row
    with no yes from either source is called out."""
    def scheduled(r: dict) -> bool:
        ld = r.get("load") or {}
        return bool(ld.get("pods")) and ld.get("pods_ready") == ld.get("pods") and not ld.get("timed_out")

    if any(scheduled(r) for r in runs):
        return "ready"
    canary = [(r.get("cni") or "") for r in runs]
    if "failed" in canary:
        return "failed"
    if canary and all(c == "ready" for c in canary):
        return "ready"
    return "unknown"


def _stats(values: list) -> dict:
    nums = [float(v) for v in values if isinstance(v, (int, float))]
    if not nums:
        return {"mean": None, "n": 0, "spread": None}
    return {"mean": statistics.fmean(nums), "n": len(nums),
            "spread": (max(nums) - min(nums)) if len(nums) > 1 else None}


def aggregate(runs: list[dict]) -> dict:
    """Average each metric over the runs of one row key; keep n and spread."""
    out = {key: _stats([r["metrics"].get(key) for r in runs]) for key, _, _ in METRICS}
    for key in LOAD_BLOCK_KEYS:
        out[key] = _stats([load_metric_value(r, key) for r in runs])
    versions = runs[0].get("versions", {}) or {}
    # continuity is per run: the worst coverage of any run, and whether any of
    # them caught a reboot. Both decide whether a row is usable at all.
    conts = [r.get("continuity") or {} for r in runs]
    covs = [c.get("up_coverage") for c in conts if isinstance(c.get("up_coverage"), (int, float))]
    ds = runs[0].get("datastore") or {}
    obs = runs[0].get("observers") or {}
    labels = {row_datastore(r) for r in runs}
    return {
        "metrics": out,
        "distro": runs[0].get("distro") or "?",
        "kubernetes": versions.get("kubernetes") or "—",
        "datastore": sorted(labels)[0] if labels else "unknown",
        "observers": obs,
        "datastore_detail": ds.get("detail"),
        "datastore_mode": ds.get("mode") or "default",
        # unverified = the label is what the harness expected, not what a probe saw
        "datastore_verified": bool(ds) and not ds.get("mismatch") and ds.get("probed", True) is not False,
        "datastore_probed": ds.get("probed", True) is not False,
        "datastore_mismatch": bool(ds.get("mismatch")),
        "variant": row_variant(runs[0]),
        "overrides": sorted({o for r in runs for o in row_overrides(r)}),
        "talos": (runs[0].get("vm") or {}).get("talos"),
        "os": (runs[0].get("vm") or {}).get("os") or versions.get("os") or "—",
        "os_release": versions.get("os_release"),
        "base_os": versions.get("base_os"),
        "base_image": versions.get("base_image"),
        "etcd_version": versions.get("etcd"),
        "kernel": runs[0].get("kernel") or "—",
        "cni": _cni_status(runs),
        "load": (runs[0].get("load") or {}),
        "system_pods": runs[0].get("system_pods"),
        "cpus": (runs[0].get("vm") or {}).get("cpus"),
        "memory_mb": (runs[0].get("vm") or {}).get("memory_mb"),
        "window_min": (runs[0].get("window") or {}).get("minutes"),
        "run_ids": sorted({str(r.get("run_id")) for r in runs if r.get("run_id")}),
        "runs": len(runs),
        "up_coverage": min(covs) if covs else None,
        "rebooted": any(bool(c.get("rebooted")) for c in conts),
        "mixed_datastores": sorted(labels) if len(labels) > 1 else None,
    }


def pct(value: float | None, base: float | None) -> str:
    if value is None or not base:
        return ""
    ratio = value / base * 100.0
    delta = ratio - 100.0
    sign = "+" if delta >= 0 else ""
    return f" ({sign}{delta:.0f}%)"


def row_sort_key(r: dict) -> tuple[int, str, str, str]:
    d = r["distro"]
    # default first, then variants alphabetically: the published table leads with the
    # pinned configuration and the exploratory rows follow it.
    return (ORDER.index(d) if d in ORDER else len(ORDER), d,
            r["variant"] != "default", r["variant"])


def row_label(r: dict) -> str:
    """What goes in the distro cell: the distro, plus the variant if it is not the
    pinned configuration. A variant row must never look like the ordinary one."""
    if r.get("variant", "default") == "default":
        return r["distro"]
    return f"{r['distro']}·{r['variant']}"


def baseline_row(rows: dict[str, dict], baseline: str) -> dict | None:
    """The row percentages are taken against, picked so it cannot depend on the
    order files happened to sort in when a distro has several rows: the pinned
    configuration first (default variant, most runs, etcd), never an exploratory
    variant row."""
    cands = [r for r in rows.values() if r["distro"] == baseline]
    if not cands:
        return None
    cands.sort(key=lambda r: (r.get("variant", "default") != "default", -r["runs"],
                              not r["datastore"].startswith("etcd"), r["datastore"]))
    return cands[0]


def footer_notes(rows: dict[str, dict], baseline: str, base: dict | None,
                 datastore_filter: str | None = None, marked: bool = True) -> list[str]:
    lines: list[str] = []
    if base:
        on = f" on {base['datastore']}" if base["datastore"] != "unknown" else ""
        lines.append(f"baseline: {row_label(base)}{on}   (percentages are vs the baseline, lower is smaller)")
    else:
        lines.append(f"incomplete rows: baseline '{baseline}' has no results; showing absolute values only")

    # Say what the highlighting means, and name the winners outright: font weight is
    # the decoration, the tally line is the answer — it survives any renderer.
    wins = column_winners(rows)
    if wins:
        labels = {k: lbl for k, lbl, _ in METRICS}
        if marked:
            lines.append("bold = the smallest number in its column; Filesystem and Pods are not ranked "
                         "(a partition size and the requested burst are not results)")
        lines.append("smallest in each column: " + " · ".join(
            f"{labels[k]} {', '.join(sorted(w))}" for k, w in wins.items()))

    shape = next(iter(rows.values()), {})
    if shape.get("cpus") and shape.get("memory_mb"):
        lines.append(f"every VM: {shape['cpus']} vCPU / {shape['memory_mb']} MB RAM, "
                     f"{shape.get('window_min')}m {'load' if METRICS is LOAD_METRICS else 'idle'} window")

    # The datastore line is the one that decides whether this table is the blog's
    # comparison or something looser, so it is stated even when it is tidy.
    counts: dict[str, int] = defaultdict(int)
    for r in rows.values():
        counts[r["datastore"]] += 1
    summary = " · ".join(f"{k} ×{v}" for k, v in sorted(counts.items()))
    lines.append(f"datastores observed: {summary}")
    # Not ranked: a count of what each distro chose to run, which explains its
    # numbers rather than being one of them.
    pods = [f"{row_label(r)} {r['system_pods']['total']}" for r in rows.values() if r.get("system_pods")]
    if pods:
        lines.append("system pods (the distro's own, outside the window): " + " · ".join(pods))
    sqlite_distros = sorted({row_label(r) for r in rows.values() if r["datastore"].startswith("sqlite")})
    if sqlite_distros:
        lines.append(f"  the {', '.join(sqlite_distros)} row(s) run that distro's own default backend, which the "
                     "blog's criteria exclude — it ran \"control plane and etcd—or embedded etcd—on each node\" and "
                     "says SQLite builds were not tested. The like-for-like table is: "
                     "bench/report.py --datastore etcd")
    if "unknown" in counts:
        lines.append(f"  {counts['unknown']} row(s) have no observed datastore: written before the probe existed, "
                     "or the probe saw nothing. Do not quote the datastore column for them.")
    if datastore_filter == "etcd":
        have = {r["distro"] for r in rows.values()}
        absent = [d for d in ORDER if d not in have] + sorted(d for d in have - set(ORDER))
        if absent:
            lines.append("  no etcd-backed row measured yet for: " + ", ".join(absent)
                         + f" — get one with: bench/run.sh --distros={','.join(absent)} --datastore=etcd")
    # Talos is the row whose datastore may not be an observation: no shell, and the
    # machine API only tells us as much as it exposes. Say so rather than let it look
    # like the other six.
    unprobed = sorted({row_label(r) for r in rows.values() if not r.get("datastore_probed", True)})
    if unprobed:
        lines.append("datastore declared, not probed (no shell into the node): " + ", ".join(unprobed)
                     + " — Talos compiles etcd in and ships no Kine, so that label describes the image")
    mismatched = [row_label(r) for r in rows.values() if r.get("datastore_mismatch")]
    if mismatched:
        lines.append("datastore differed from what this mode asked for, or could not be determined: "
                     + ", ".join(sorted(set(mismatched))))
    mixed = [row_label(r) for r in rows.values() if r.get("mixed_datastores")]
    if mixed:
        lines.append("ONE distro averaged over two datastores, do not quote these: "
                     + ", ".join(sorted(set(mixed))))

    # Variants: rows that are not the pinned configuration. They belong in the table
    # (that is the point of measuring them) but never among the ordinary rows, and
    # never averaged with them.
    variants = [r for r in rows.values() if r.get("variant", "default") != "default"]
    if variants:
        lines.append("variant rows, not the pinned configuration — their own rows, never averaged with the default:")
        for r in sorted(variants, key=row_sort_key):
            why = []
            t = r.get("talos") or {}
            if r["distro"] == "talos" and t.get("dashboard"):
                why.append("dashboard " + t["dashboard"]
                           + (f", kernel args: {t['extra_kernel_args']}"
                              if t.get("extra_kernel_args") else ""))
            if r.get("overrides"):
                why.append("overrides " + ", ".join(r["overrides"]))
            if t.get("version"):
                why.append("talos " + t["version"]
                           + (f" (asked for {t['version_requested']})"
                              if t.get("version_requested") and t["version_requested"] != t["version"] else ""))
            lines.append(f"  {row_label(r)}" + (f" ({'; '.join(why)})" if why else ""))
        lines.append("  publish the pinned comparison alone with: bench/report.py --variant default")

    # Say what scraped the data. The stack is pinned, but a hand-started observer
    # is a real possibility and a node_exporter change moves metric names, which
    # moves columns — two rows measured by two different collectors are not one
    # comparison, and the table should admit that rather than hide it.
    if METRICS is LOAD_METRICS:
        digests = sorted({d for r in rows.values() for d in ((r.get("load") or {}).get("image_digests") or [])})
        images = sorted({(r.get("load") or {}).get("image") for r in rows.values() if (r.get("load") or {}).get("image")})
        lines.append("load table: pods applied at once after an untimed warmup pod; the window starts at the "
                     "LAST pod's Ready transition so the slowest scheduler cannot bank quiet minutes; "
                     "API polled every 10s during it; latencies from node-side timestamps only")
        if images:
            lines.append("load image: " + ", ".join(images))
        if digests:
            # Compare the content, not the spelling of where it came from: k0s mirrors
            # pause through its own registry, so its node reports the same sha256 under
            # a different prefix (docker.io/rancher/mirrored-pause vs registry.k8s.io/pause).
            # That is one payload; only a differing sha256 means the rows ran different bytes.
            ids = sorted({d.rsplit("@", 1)[-1] for d in digests})
            same = len(ids) == 1
            lines.append("image digests reported by the nodes: " + ", ".join(digests)
                         + (" — every row ran the same bytes" if same
                            else " — NOT identical across rows: the digests above differ; this is not one comparison")
                         + ("" if same or len(ids) == len(digests)
                            else " (same sha256, different registry mirror — still one payload)"))
        late = sorted({row_label(r) for r in rows.values() if (r.get("load") or {}).get("timed_out")})
        if late:
            lines.append("never fully scheduled — these rows' percentages describe a cluster stuck short of its "
                         "target, and their latencies are floors, not ceilings: " + ", ".join(late))

    broken = sorted({row_label(r) for r in rows.values() if (r.get("cni") or "") == "failed"})
    if broken:
        lines.append("CNI canary FAILED — a plain (non-hostNetwork) pod never reached Ready on these nodes, so these "
                     "numbers describe a control plane that cannot schedule work, not a working cluster: "
                     + ", ".join(broken))

    proms = sorted({str((r.get("observers") or {}).get("prometheus_as_run") or "—") for r in rows.values()})
    nes = sorted({str((r.get("observers") or {}).get("node_exporter_as_run") or "—") for r in rows.values()})
    if proms != ["—"] or nes != ["—"]:
        lines.append("observers: prometheus " + ", ".join(proms) + " · node_exporter " + ", ".join(nes))
        if len(proms) > 1 or len(nes) > 1:
            lines.append("  more than one observer build appears in this table — these rows are not one comparison")

    # Name the base OS where a row has one, from the node's own /etc/os-release. This
    # is the row a reader is most likely to assume about: "Kairos" is a wrapper, and the
    # operating system underneath it has changed since the post being compared to.
    bases = sorted({row_label(r) + " = " + (r.get("base_os") or r.get("os_release"))
                    for r in rows.values() if r.get("base_os") or r.get("os_release")})
    if bases:
        lines.append("base OS as the node reported it: " + ", ".join(bases))
        if any(r["distro"] == "kairos" for r in rows.values()):
            lines.append("  Kairos is a wrapper around a base OS plus a bundled Kubernetes; this row's base is Hadron, "
                         "the Kairos team's own musl+systemd distribution, which every amd64 ISO from v4.4.0 onward "
                         "ships. The Sidero post measured Kairos in July 2025, when releases offered ~90 ISOs across "
                         "Alpine/Ubuntu/Debian with k3s 1.30-1.32 — so its Kairos row is a different operating system, "
                         "not a different version of the same one.")

    # The harness-pinned etcd those rows answered the health check with, named
    # like the observers are: two rows whose etcd binaries differ are not one
    # comparison, and anyone matching these rows against the Sidero post (k3s
    # with --cluster-init) or against an earlier table needs to see what ran.
    ets = sorted({row_label(r) + " on etcd " + r["etcd_version"]
                  for r in rows.values() if r.get("etcd_version")})
    if ets:
        lines.append("standalone etcd (pinned binary, own process): " + ", ".join(ets))

    multi = [r for r in rows.values() if r["runs"] > 1]
    if multi:
        lines.append("averaged over multiple runs: "
                     + ", ".join(f"{row_label(r)} on {r['datastore']} x{r['runs']}" for r in multi))
    run_ids = {rid for r in rows.values() for rid in r["run_ids"]}
    if len(run_ids) > 1:
        lines.append(f"rows come from {len(run_ids)} different runs ({', '.join(sorted(run_ids))}) — "
                     "same host and pinned versions, but not the same hour")
    missing = [row_label(r) for r in rows.values() if any(r["metrics"][k]["mean"] is None for k, _, _ in METRICS)]
    if missing:
        lines.append(f"incomplete rows (no data for at least one metric): {', '.join(sorted(set(missing)))}")
    reboots = [row_label(r) for r in rows.values() if r.get("rebooted")]
    if reboots:
        lines.append("REBOOTED during the idle window, do not quote these: " + ", ".join(sorted(set(reboots))))
    blind = [(row_label(r), r["datastore"], r["up_coverage"]) for r in rows.values()
             if isinstance(r.get("up_coverage"), (int, float)) and r["up_coverage"] < 0.95]
    if blind:
        lines.append("scrape coverage below 95% (averaged over a partly blind window): "
                     + ", ".join(f"{d} on {ds} {c * 100:.0f}%" for d, ds, c in blind))
    return lines


# Highlighting. The question this whole harness exists to answer is "which distro
# is the smallest", so the table answers it itself: the smallest number in every
# measured column is wrapped in markers, and each renderer turns that into bold
# for its format. Two columns are deliberately not ranked — Filesystem records the
# partition the installer happened to make, not something the distro consumes
# (Kairos once reported 124 GB for a 6.4 GB install), and Pods is the burst size
# the harness asked for, identical by design. A "winner" in either would be an
# artifact of the harness, not a result.
MARK_ON, MARK_OFF = "\x01", "\x02"          # renderers translate; they never print
HIGHLIGHT_SKIP = {"disk_size_bytes", "pods"}


def column_winners(rows: dict[str, dict]) -> dict[str, set[str]]:
    """metric key -> the row labels holding the smallest value in that column.

    Only rows with a number can win, ties all win, and a column where every row
    ties is not highlighted at all — bold on every row says nothing. A row that
    never scheduled its burst is excluded from the latency columns: its number is
    a floor, not a latency, and letting it win would crown the failure the
    footer already names."""
    wins: dict[str, set[str]] = {}
    for key, _, _ in METRICS:
        if key in HIGHLIGHT_SKIP:
            continue
        vals: dict[str, float] = {}
        for r in rows.values():
            if key in LATENCY_KEYS and (r.get("load") or {}).get("timed_out"):
                continue
            v = (r.get("metrics") or {}).get(key, {}).get("mean")
            if isinstance(v, (int, float)):
                vals[row_label(r)] = float(v)
        if len(vals) < 2:
            continue
        best = min(vals.values())
        top = {lbl for lbl, v in vals.items() if v == best}
        if len(top) < len(vals):        # a uniform column has no story to tell
            wins[key] = top
    return wins


def _marked(text: str) -> str:
    return MARK_ON + text + MARK_OFF


# How etcd or SQLite is hosted is in the footer notes; the column says which it is.
PLAIN_DATASTORE = {"etcd (static pod)": "etcd", "etcd (appliance service)": "etcd",
                   "sqlite (kine)": "sqlite"}


def cells(r: dict, base: dict | None, sep: str, wins: dict[str, set[str]]) -> list[str]:
    label = row_label(r)
    out = [label, str(r["kubernetes"]), PLAIN_DATASTORE.get(r["datastore"], r["datastore"])]
    for key, _, kind in METRICS:
        win = label in wins.get(key, ())
        if key in LOAD_BLOCK_KEYS:
            out.append(load_cell(r, key, base, sep, win))
            continue
        v = r["metrics"][key]["mean"]
        b = base["metrics"][key]["mean"] if base else None
        txt = fmt(kind, v)
        out.append((_marked(txt) if win else txt) + pct(v, b).replace(" (", sep + "("))
    return out


def load_cell(r: dict, key: str, base: dict | None, sep: str, win: bool) -> str:
    """The latency and pod-count columns. A timed-out row gets no percentage and
    no highlight: its latency is a floor, not a result."""
    ld = r.get("load") or {}
    v = load_metric_value(r, key)
    late = " (timed out)" if ld.get("timed_out") else ""
    if key == "pods":
        ready = ld.get("pods_ready")
        return ("—" if v is None else (f"{v}/{ready}" if ready != v else str(v))) + late
    if not isinstance(v, (int, float)):
        return "—" + late
    txt = human_seconds(v)
    if late:
        return txt + late
    b = load_metric_value(base, key) if base else None
    if not isinstance(b, (int, float)) or b <= 0:
        b = None
    return (_marked(txt) if win else txt) + pct(v, b).replace(" (", sep + "(")


def headers() -> list[str]:
    return ["distro", "kubernetes", "datastore"] + [label for _, label, _ in METRICS]


def widths() -> list[int]:
    # 16 for kubernetes: v1.37.3+k3s1 is 14 chars. 20 for datastore: "etcd (k0s-managed)" is 18.
    return [10, 16, 20] + [18] * len(METRICS)


def table_rows(rows: dict[str, dict], baseline: str, sep: str) -> tuple[list[str], list[list[str]], dict | None]:
    """(headers, body, baseline) shared by every format: one sort, one cells(), one
    baseline, one set of column winners — three renderers disagreeing about ordering
    or about which cell is the smallest would be a silent bug."""
    base = baseline_row(rows, baseline)
    wins = column_winners(rows)
    body = [cells(r, base, sep=sep, wins=wins) for r in sorted(rows.values(), key=row_sort_key)]
    return headers(), body, base


def render_text(rows: dict[str, dict], baseline: str, datastore_filter: str | None = None) -> str:
    headers, body, base = table_rows(rows, baseline, " ")
    # ANSI bold only on a terminal: a table captured into a log file must not be
    # scattered with escape codes. Off a tty the winners are named in a footer line
    # instead (footer_notes does that when marked is false), so the answer is
    # present either way — styled on screen, spelled out in the log.
    marked = sys.stdout.isatty()

    def pad(cell: str, w: int) -> str:
        plain = cell.replace(MARK_ON, "").replace(MARK_OFF, "")
        shown = (cell.replace(MARK_ON, "\033[1m").replace(MARK_OFF, "\033[0m")
                 if marked else plain)
        return shown + " " * max(0, w - len(plain))

    lines = ["".join(pad(h, w) for h, w in zip(headers, widths())).rstrip(), "-" * 80]
    lines += ["".join(pad(c, w) for c, w in zip(row, widths())).rstrip() for row in body]
    lines.append("")
    lines += footer_notes(rows, baseline, base, datastore_filter, marked=marked)
    return "\n".join(lines)


def render_markdown(rows: dict[str, dict], baseline: str, datastore_filter: str | None = None) -> str:
    headers, body, base = table_rows(rows, baseline, "<br>")
    # A trophy, not just font weight: bold inside a dense markdown table is nearly
    # invisible (dark themes, percent suffixes crowding the cell), and "which is the
    # smallest" is the whole point of the page. The footer also spells the winners out
    # per column, so the answer survives even renderers that eat emoji or bold.
    out = ["| " + " | ".join(headers) + " |", "|" + "---|" * len(headers)]
    out += ["| " + " | ".join(c.replace(MARK_ON, "\U0001F3C6 **").replace(MARK_OFF, "**") for c in row) + " |"
            for row in body]
    out.append("")
    out += footer_notes(rows, baseline, base, datastore_filter)
    return "\n".join(out)


def render_html(rows: dict[str, dict], baseline: str, datastore_filter: str | None = None) -> str:
    import html as _html

    headers, body, base = table_rows(rows, baseline, " ")   # " " keeps cells plain text under escape()
    esc = _html.escape

    def cell(c: str) -> str:
        # escape() leaves the \x01/\x02 markers untouched, so the tags go in after
        # escaping and cannot be smuggled through a cell's own text
        return esc(c).replace(MARK_ON, "<b>").replace(MARK_OFF, "</b>")

    out = ["<table border=1 cellpadding=6 style='font-family:ui-monospace,monospace'>",
           "<tr>" + "".join(f"<th>{esc(h)}</th>" for h in headers) + "</tr>"]
    out += ["<tr>" + "".join(f"<td style='font-weight:600'>{cell(c)}</td>" if i == 0 else f"<td>{cell(c)}</td>"
                             for i, c in enumerate(row)) + "</tr>" for row in body]
    out.append("</table>")
    out.append("<p>" + "<br>".join(esc(l) for l in footer_notes(rows, baseline, base, datastore_filter)) + "</p>")
    return "\n".join(out)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--results", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "results"))
    ap.add_argument("--baseline", default="kubeadm")
    ap.add_argument("--format", choices=["text", "markdown", "json", "html"], default="text")
    ap.add_argument("--run-id", help="only these run ids (comma-separated; a table may span suites)")
    ap.add_argument("--distros", help="comma-separated subset")
    ap.add_argument("--datastore", choices=["any", "etcd", "sqlite"], default="any",
                    help="only rows whose node was observed running this backend "
                         "('etcd' is the blog's comparison)")
    ap.add_argument("--require-datastore", choices=["etcd", "sqlite"],
                    help="fail if any row in the table runs something else — use it before "
                         "publishing a table that claims to be like-for-like")
    ap.add_argument("--load", action="store_true",
                    help="the load table (bench/load.sh): same queries, window measured while the "
                         "cluster is occupied — plus all-Ready and p95 pod-latency columns")
    ap.add_argument("--variant", default="any",
                    help="'default' for the pinned configuration only (what you publish), 'any' (default) to "
                         "also show variant rows, or an exact variant label")
    args = ap.parse_args()

    global METRICS
    if args.load:
        METRICS = LOAD_METRICS

    want = [d.strip() for d in args.distros.split(",")] if args.distros else None
    raw = load(args.results, args.run_id, want, args.datastore, args.variant,
               phase="load" if args.load else "idle")
    if not raw:
        hint = f" in {args.results}"
        if args.datastore != "any":
            hint += f" with a {args.datastore}-backed datastore"
        if args.variant not in ("any",):
            hint += f" as variant '{args.variant}'"
        print(f"no results{hint} — run: make bench-suite"
              + (" (or bench/run.sh --load-only for load rows)" if args.load else ""), file=sys.stderr)
        return 1
    rows = {f"{k[0]}|{k[1]}|{k[2]}": aggregate(runs) for k, runs in raw.items()}

    if args.require_datastore:
        bad = sorted({f"{row_label(r)} on {r['datastore']}" for r in rows.values()
                      if not r["datastore"].startswith(args.require_datastore)})
        if bad:
            print(f"--require-datastore {args.require_datastore}: these rows are not {args.require_datastore}: "
                  + ", ".join(bad), file=sys.stderr)
            return 1

    if args.format == "json":
        print(json.dumps(rows, indent=2, sort_keys=True))
    else:
        render = {"markdown": render_markdown, "html": render_html, "text": render_text}[args.format]
        print(render(rows, args.baseline, args.datastore))
    return 0


if __name__ == "__main__":
    sys.exit(main())
