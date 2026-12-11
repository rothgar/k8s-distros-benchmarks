#!/usr/bin/env bash
# ==============================================================================
# resolve-versions.sh — turn versions.conf into concrete, pinned artifacts.
#
# Reads ../versions.conf (the only file a human edits), asks every upstream
# what its current release is, and writes:
#
#   ../versions.env        make-syntax vars, included by the Makefile
#   ../versions.lock.json  provenance: what was asked, what was answered, when
#
# Usage:
#   bench/resolve-versions.sh             resolve, write both files, print table
#   bench/resolve-versions.sh --check     exit 1 if the lock is missing/stale or
#                                         upstream moved (use in CI and before a run)
#   bench/resolve-versions.sh --print     print the table only, write nothing
#
# Design notes:
#   * A value in versions.conf that is not "auto" is a pin: it is used verbatim
#     and never queried. That is how you freeze a run for reproducibility.
#   * Every query has a fallback. If an upstream is unreachable, the previous
#     lock value is reused and reported as "cached" rather than failing the run.
#     Only a value with neither a pin nor a lock nor a live answer is fatal.
#   * Rolling images (MicroOS, Ubuntu cloud images) have no version scheme we
#     can pin against, so their identity is the build date + sha256 we actually
#     fetched, recorded in the lock.
# ==============================================================================
set -euo pipefail

HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
ROOT="$(cd "$HERE/.." && pwd)"
CONF="$ROOT/versions.conf"
ENV_FILE="$ROOT/versions.env"
LOCK_FILE="$ROOT/versions.lock.json"

MODE="write"
case "${1:-}" in
  --check) MODE="check" ;;
  --print) MODE="print" ;;
  "" ) ;;
  * ) echo "usage: $0 [--check|--print]" >&2; exit 2 ;;
esac

[ -f "$CONF" ] || { echo "missing $CONF" >&2; exit 1; }
# shellcheck source=/dev/null
. "$CONF"

_need() { command -v "$1" >/dev/null 2>&1 || { echo "need $1 to resolve versions" >&2; exit 1; }; }
_need curl
_need jq
if ! command -v gh >/dev/null 2>&1; then echo "note: gh not found, GitHub queries use unauthenticated curl (rate limited)" >&2; fi

# resolved[key]=value / source[key]=where it came from
declare -A RES=() SRC=()
RESOLVED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

log()  { printf '%s\n' "$*" >&2; }
warn() { printf 'warn: %s\n' "$*" >&2; }

# ---- old lock, used as fallback when an upstream is down --------------------
OLD="{}"
[ -f "$LOCK_FILE" ] && OLD="$(cat "$LOCK_FILE")"
old_val() { printf '%s' "$OLD" | jq -r --arg k "$1" '.values[$k].value // empty' 2>/dev/null || true; }

# ---- HTTP helpers ------------------------------------------------------------
curl_get() { # url -> body
  curl -fsSL --max-time "${CURL_TIMEOUT:-45}" "$1" 2>/dev/null
}
curl_head_field() { # url field -> value
  local url="$1" field="$2" out
  out="$(curl -fsSIL --max-time "${CURL_TIMEOUT:-45}" "$url" 2>/dev/null \
        | awk -v f="$field" 'tolower($1)==tolower(f)":" {sub(/^[^:]*:[ \t]*/,""); v=$0} END{print v}')"
  printf '%s' "$out"
}

# gh_api path -> json (falls back to curl, honours GITHUB_TOKEN either way)
gh_api() {
  local path="$1"
  if command -v gh >/dev/null 2>&1; then
    gh api "$path" 2>/dev/null && return 0
  fi
  local auth=()
  [ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  curl -fsSL --max-time "${CURL_TIMEOUT:-45}" "${auth[@]}" "https://api.github.com/$path" 2>/dev/null || return 1
}

# github_tags owner/repo [pattern] -> newest matching release tag, pre-releases dropped
github_tags() {
  local repo="$1" pattern="${2:-}"
  local tags
  tags="$(gh_api "repos/$repo/releases?per_page=100" | jq -r '.[].tag_name' 2>/dev/null)"
  [ -n "$tags" ] || return 1
  if [ -n "$pattern" ]; then
    printf '%s\n' "$tags" | grep -E "$pattern" || return 1
  else
    printf '%s\n' "$tags"
  fi | grep -viE 'rc|alpha|beta|preview|-dev' | sort -V | tail -1
}

# first_existing url... -> the first URL that answers 200 (upstream layouts move)
first_existing() {
  local u
  for u in "$@"; do
    [ -z "$u" ] && continue
    if curl -fsIL --max-time "${CURL_TIMEOUT:-45}" -o /dev/null "$u" 2>/dev/null; then printf '%s' "$u"; return 0; fi
  done
  return 1
}

# set_val key intent resolver_fn [fallback] — pin wins, then live answer, then
# the cached lock, then the fallback. Live is always queried (even under --check)
# so upstream drift stays visible.
set_val() {
  local key="$1" intent="$2" fn="${3:-}" fallback="${4:-}" val="" from=""
  if [ -n "${intent:-}" ] && [ "$intent" != "auto" ] && [ "$intent" != "latest" ]; then
    val="$intent"; from="pinned in versions.conf"
  else
    if [ -n "$fn" ]; then
      val="$("$fn" 2>/dev/null || true)"
      [ -n "$val" ] && from="resolved live"
    fi
    if [ -z "$val" ]; then
      val="$(old_val "$key")"
      [ -n "$val" ] && { from="cached from versions.lock.json"; warn "could not resolve $key live, using $val"; }
    fi
    # Only things the harness needs to *start* carry a fallback: an empty tag
    # would render as `image:` and fail in docker with a message that points
    # nowhere near the real cause. The table says plainly that it is a fallback.
    if [ -z "$val" ] && [ -n "$fallback" ]; then
      val="$fallback"; from="fallback default (upstream unreachable)"
      warn "$key: falling back to $val"
    fi
  fi
  if [ -z "$val" ]; then
    echo "cannot resolve $key — no pin, no live answer, no cached lock value" >&2
    exit 1
  fi
  RES["$key"]="$val"; SRC["$key"]="$from"
}

# ==============================================================================
# Kubernetes parity
# ==============================================================================
KM="${K8S_MINOR:?K8S_MINOR is required in versions.conf}"

r_k8s_full() {
  # official per-minor stable pointer, e.g. v1.37.3
  local v; v="$(curl_get "https://dl.k8s.io/release/stable-${KM}.txt" || true)"
  case "$v" in v${KM}.*) printf '%s' "$v"; return 0 ;; esac
  v="$(curl_get "https://dl.k8s.io/release/stable.txt" || true)"
  case "$v" in v${KM}.*) printf '%s' "$v" ;; *) return 1 ;; esac
}
r_k8s_minor() { printf 'v%s' "$KM"; }
r_k3s()  { github_tags k3s-io/k3s        "^v${KM}\.[0-9]+\+k3s[0-9]+$"; }
r_k0s()  { github_tags k0sproject/k0s    "^v${KM}\.[0-9]+\+k0s\.[0-9]+$"; }
r_rke2() { github_tags rancher/rke2      "^v${KM}\.[0-9]+\+rke2r[0-9]+$"; }
# KubeSolo versions itself, not Kubernetes: the newest release, whatever minor it bundles.
# kinc tags its releases <kubernetes version>-<kinc revision>, e.g. v1.37.3-3.
r_kinc() { github_tags T0MASD/kinc "^v${KM}\.[0-9]+-[0-9]+$"; }
r_kubesolo() { github_tags portainer/kubesolo "^v[0-9]+\.[0-9]+\.[0-9]+$"; }
# Canonical names the k8s snap's tracks "<minor>-classic" and does not publish
# every minor on every risk — 1.37 was on candidate and edge while 1.37/stable did
# not exist at all, so `snap install --channel=1.37/stable` died halfway through a
# leg with "not available on 1.37/stable". Ask the store which channels exist and
# choose from those: the pinned minor if it has one at the wanted risk, otherwise
# the newest that does (and the report then shows Canonical running behind the
# pin, which is the honest outcome rather than a silent downgrade).
CANONICAL_RISK="${CANONICAL_K8S_RISK:-stable}"
r_canonical_channel() {
  local tracks exact newest
  tracks="$(curl -fsSL --max-time "${RESOLVE_TIMEOUT:-25}" \
              'https://api.snapcraft.io/v2/snaps/info/k8s?fields=channel-map' \
              -H 'Snap-Device-Series: 16' 2>/dev/null \
            | jq -r --arg risk "$CANONICAL_RISK" \
                '.["channel-map"][] | select(.channel.risk == $risk) | .channel.track' \
            | sort -u)"
  [ -n "$tracks" ] || return 1
  exact="$(printf '%s\n' "$tracks" | grep -xE "${KM}-classic|${KM}" | head -1)"
  if [ -n "$exact" ]; then printf '%s/%s' "$exact" "$CANONICAL_RISK"; return 0; fi
  newest="$(printf '%s\n' "$tracks" | sed 's/-classic$//' | grep -E '^[0-9]+\.[0-9]+$' | sort -V | tail -1)"
  [ -n "$newest" ] || return 1
  exact="$(printf '%s\n' "$tracks" | grep -xE "${newest}-classic|${newest}" | head -1)"
  printf '%s/%s' "$exact" "$CANONICAL_RISK"
}
r_kubelet() { github_tags siderolabs/kubelet "^v${KM}\.[0-9]+$"; }

set_val K8S_MINOR          "${KM}"             ""
set_val K8S_MINOR_TAG      "v${KM}"            r_k8s_minor
set_val K8S_VERSION        ""                   r_k8s_full
set_val K3S_VERSION        "${K3S_VERSION:-auto}"    r_k3s
set_val K0S_VERSION        "${K0S_VERSION:-auto}"    r_k0s
set_val RKE2_VERSION       "${RKE2_VERSION:-auto}"   r_rke2
set_val KUBESOLO_VERSION   "${KUBESOLO_VERSION:-auto}" r_kubesolo
set_val KINC_VERSION       "${KINC_VERSION:-auto}"   r_kinc
set_val CANONICAL_K8S_CHANNEL "${CANONICAL_K8S_CHANNEL:-auto}" r_canonical_channel
# "resolved live" is true but not informative here: name the channel and why, so a
# row measured a minor behind the pin traces back to the store's own list.
case "${RES[CANONICAL_K8S_CHANNEL]}" in
  "${KM}-classic/"*|"${KM}/"*)
    SRC[CANONICAL_K8S_CHANNEL]="snapcraft channel-map, ${CANONICAL_RISK} channel for ${KM}" ;;
  *)
    SRC[CANONICAL_K8S_CHANNEL]="snapcraft channel-map, newest ${CANONICAL_RISK} track (Canonical has none for ${KM})"
    warn "Canonical has no ${CANONICAL_RISK} channel for Kubernetes ${KM}: measuring ${RES[CANONICAL_K8S_CHANNEL]} instead. The report prints the version it actually ran; CANONICAL_K8S_RISK=candidate in versions.conf waits for the exact minor." ;;
esac
set_val KUBELET_IMAGE_TAG  ""                   r_kubelet

# apt repo for kubeadm/kubelet/kubectl from the Kubernetes-owned pkgs.k8s.io pool
RES[KUBE_APT_REPO]="https://pkgs.k8s.io/core:/stable:/${RES[K8S_MINOR_TAG]}/deb/"
SRC[KUBE_APT_REPO]="derived from K8S_MINOR"

# ==============================================================================
# Base OS images
# ==============================================================================
UB_SERIES="${UBUNTU_SERIES:-noble}"
UB_IMG="ubuntu-${UB_SERIES/noble/24.04}-server-cloudimg-amd64.img"
UB_DIR="https://cloud-images.ubuntu.com/releases/${UB_SERIES}/release"

r_ubuntu_url() { printf '%s/%s' "$UB_DIR" "$UB_IMG"; }
r_ubuntu_ver() {
  local lm; lm="$(curl_head_field "$(r_ubuntu_url)" last-modified || true)"
  [ -n "$lm" ] || return 1
  # 2026.10.17 from "Sat, 17 Oct 2026 20:31:19 GMT"
  printf 'cloudimg-%s' "$(date -d "$lm" +%Y.%m.%d 2>/dev/null || printf '%s' "$lm" | tr ' ,' '--')"
}
r_ubuntu_sha() {
  curl_get "$UB_DIR/SHA256SUMS" | awk -v f="$UB_IMG" '$2 ~ f {print $1; exit}'
}

set_val UBUNTU_SERIES      "${UB_SERIES}"        ""
set_val UBUNTU_IMAGE_URL   ""                     r_ubuntu_url
set_val UBUNTU_IMAGE_VERSION "${UBUNTU_IMAGE_VERSION:-auto}" r_ubuntu_ver
set_val UBUNTU_IMAGE_SHA256 ""                     r_ubuntu_sha

# Fedora CoreOS — official stream JSON is authoritative
FCOS_STREAM="${FCOS_STREAM:-stable}"
r_fcos_url() {
  curl_get "https://builds.coreos.fedoraproject.org/streams/${FCOS_STREAM}.json" \
    | jq -r '.architectures.x86_64.artifacts.qemu.formats["qcow2.xz"].disk.location // empty'
}
r_fcos_ver() {
  local u; u="$(r_fcos_url || true)"
  printf '%s' "$u" | sed -n 's#.*/fedora-coreos-\([0-9.]*\)-qemu.x86_64.qcow2.xz#\1#p'
}
set_val FCOS_STREAM   "${FCOS_STREAM}"  ""
set_val FCOS_QCOW2_URL ""                r_fcos_url
set_val FCOS_VERSION  "${FCOS_VERSION:-auto}" r_fcos_ver

# Flatcar — release JSON is keyed by version; images live per channel on
# <channel>.release.flatcar-linux.net/<board>/<version>/, with "current" as an
# alias. Probe both so a retagged release still resolves.
FLATCAR_CHANNEL="${FLATCAR_CHANNEL:-stable}"
FLATCAR_BOARD="${FLATCAR_BOARD:-amd64-usr}"
r_flatcar_ver() {
  curl_get "https://www.flatcar.org/releases-json/releases-${FLATCAR_CHANNEL}.json" \
    | jq -r 'del(.current) | to_entries
             | map(select(.value.channel=="'"$FLATCAR_CHANNEL"'"))
             | map(.key) | sort_by(split(".")|map(tonumber)) | last // empty'
}
r_flatcar_iso() {
  local v="${RES[FLATCAR_VERSION]:-}"
  [ -n "$v" ] || return 1
  first_existing \
    "https://${FLATCAR_CHANNEL}.release.flatcar-linux.net/${FLATCAR_BOARD}/${v}/flatcar_production_iso_image.iso" \
    "https://${FLATCAR_CHANNEL}.release.flatcar-linux.net/${FLATCAR_BOARD}/current/flatcar_production_iso_image.iso"
}
set_val FLATCAR_CHANNEL "${FLATCAR_CHANNEL}" ""
set_val FLATCAR_BOARD   "${FLATCAR_BOARD}"   ""
set_val FLATCAR_VERSION "${FLATCAR_VERSION:-auto}" r_flatcar_ver
set_val FLATCAR_ISO_URL ""                         r_flatcar_iso

# Kairos — pick the ISO that already contains the right Kubernetes flavour, and
# record the Kubernetes version baked into it (it is part of the asset name).
r_kairos_tag() {
  gh_api "repos/kairos-io/kairos/releases/latest" | jq -r '.tag_name // empty'
}
# Pick the Kairos ISO that already ships the requested Kubernetes flavour, e.g.
#   kairos-hadron-v0.6.3-standard-amd64-generic-v4.8.0-k3sv1.37.2+k3s1.iso
# Matching is plain shell patterns so a change in upstream naming is obvious.
r_kairos_asset() {
  local tag="${RES[KAIROS_VERSION]:-}" variant="${KAIROS_VARIANT:-standard}" flavor="${KAIROS_FLAVOR:-k3s}"
  [ -n "$tag" ] || return 1
  local clean="${tag#v}" names n best="" pat
  names="$(gh_api "repos/kairos-io/kairos/releases/tags/${tag}" | jq -r '.assets[].name' 2>/dev/null)"
  [ -n "$names" ] || return 1
  while IFS= read -r n; do
    case "$n" in *.iso) ;; *) continue ;; esac
    case "$n" in *amd64*) ;; *) continue ;; esac
    case "$n" in *"-customized"*) continue ;; esac
    case "$n" in *-"${variant}"-amd64*) ;; *) continue ;; esac
    case "$n" in *"-v${clean}-"*) ;; *) continue ;; esac
    if [ "$flavor" != "generic" ]; then
      # The pattern has to be unquoted where it is used: in `case`, a *quoted*
      # pattern is matched literally, so `case "$n" in "$pat")` never matches a
      # glob and every asset is dropped — "cannot find a Kairos ISO" while the ISO
      # is sitting right there in the release. [[ x == $pat ]] matches as a pattern
      # without word-splitting it.
      pat="*-${flavor}v${KM}.*"
      # shellcheck disable=SC2053,SC2254  # $pat is a pattern on purpose: quoting the
      # right-hand side would compare literally, which is the bug this replaced
      [[ "$n" == $pat ]] || continue
    fi
    best="$n"
  done <<< "$(printf '%s\n' "$names" | sort -V)"
  [ -n "$best" ] || return 1
  printf '%s' "$best"
}
set_val KAIROS_VERSION "${KAIROS_VERSION:-auto}" r_kairos_tag
KAIROS_ASSET="$(r_kairos_asset 2>/dev/null || true)"
if [ -z "$KAIROS_ASSET" ]; then KAIROS_ASSET="$(old_val KAIROS_ISO_NAME)"; fi
[ -n "$KAIROS_ASSET" ] || { echo "cannot find a Kairos ISO for flavour=${KAIROS_FLAVOR:-k3s} minor=${KM}" >&2; exit 1; }
RES[KAIROS_ISO_NAME]="$KAIROS_ASSET"; SRC[KAIROS_ISO_NAME]="kairos release assets"
RES[KAIROS_ISO_URL]="https://github.com/kairos-io/kairos/releases/download/${RES[KAIROS_VERSION]}/${KAIROS_ASSET}"
SRC[KAIROS_ISO_URL]="built from tag + asset name"
# The Kubernetes version baked into that ISO is part of its name
# (...-k3sv1.37.2+k3s1.iso), so read it back instead of assuming parity.
case "${KAIROS_FLAVOR:-k3s}" in
  k3s|k0s)
    RES[KAIROS_BUNDLED_K8S]="$(printf '%s' "$KAIROS_ASSET" | sed -e "s/.*-${KAIROS_FLAVOR}v//" -e 's/\.iso$//')"
    SRC[KAIROS_BUNDLED_K8S]="parsed from the ISO asset name" ;;
  *)
    RES[KAIROS_BUNDLED_K8S]=""; SRC[KAIROS_BUNDLED_K8S]="generic flavour, no bundled Kubernetes" ;;
esac

# openSUSE MicroOS — rolling; identify the build by what the web server says
r_microos_ver() {
  local lm; lm="$(curl_head_field "${RES[MICROOS_QCOW2_URL]:-https://download.opensuse.org/tumbleweed/appliances/openSUSE-MicroOS.x86_64-OpenStack-Cloud.qcow2}" last-modified || true)"
  [ -n "$lm" ] || return 1
  printf 'tumbleweed-%s' "$(date -d "$lm" +%Y.%m.%d 2>/dev/null || printf '%s' "$lm" | tr ' ,' '--')"
}
set_val MICROOS_CHANNEL "${MICROOS_CHANNEL:-tumbleweed}" ""
set_val MICROOS_QCOW2_URL "https://download.opensuse.org/${MICROOS_CHANNEL:-tumbleweed}/appliances/openSUSE-MicroOS.x86_64-OpenStack-Cloud.qcow2" ""
set_val MICROOS_VERSION "" r_microos_ver

# NixOS — the flake input branch, pinned to an exact commit so builds repeat
r_nixos_commit() { gh_api "repos/NixOS/nixpkgs/commits/${NIXOS_BRANCH}" | jq -r '.sha // empty'; }
set_val NIXOS_BRANCH "${NIXOS_BRANCH:-nixpkgs-unstable}" ""
set_val NIXOS_COMMIT "${NIXOS_COMMIT:-auto}" r_nixos_commit

# Talos + the SSH extension it needs to be driven like everyone else
r_talos() { gh_api "repos/siderolabs/talos/releases/latest" | jq -r '.tag_name // empty'; }
set_val TALOS_VERSION "${TALOS_VERSION:-auto}" r_talos
RES[TALOS_INSTALLER_IMAGE]="ghcr.io/siderolabs/installer:${RES[TALOS_VERSION]}"
SRC[TALOS_INSTALLER_IMAGE]="derived from TALOS_VERSION"
RES[TALOS_IMAGER_IMAGE]="ghcr.io/siderolabs/imager:${RES[TALOS_VERSION]}"
SRC[TALOS_IMAGER_IMAGE]="derived from TALOS_VERSION"
RES[TALOS_KUBELET_IMAGE]="ghcr.io/siderolabs/kubelet:${RES[KUBELET_IMAGE_TAG]}"
SRC[TALOS_KUBELET_IMAGE]="siderolabs/kubelet releases, matched to K8S_MINOR"
set_val TALOS_SSH_EXTENSION_VERSION "${TALOS_SSH_EXTENSION_VERSION:-auto}" ""
set_val OPENSSH_VERSION "${OPENSSH_VERSION:-auto}" ""
set_val BASH_VERSION "${BASH_VERSION:-auto}" ""

r_node_exporter() { gh_api "repos/prometheus/node_exporter/releases/latest" | jq -r '.tag_name // empty'; }
set_val NODE_EXPORTER_VERSION "${NODE_EXPORTER_VERSION:-auto}" r_node_exporter v1.13.1
r_flannel() { github_tags flannel-io/flannel '^v[0-9]+\.[0-9]+\.[0-9]+$'; }
set_val FLANNEL_VERSION "${FLANNEL_VERSION:-auto}" r_flannel v0.28.0

# The load table's payload (bench/load.sh). One image everywhere, resolved from
# the registry's own tag list — pod latencies compared across distros mean
# nothing if the distros pulled different bytes.
r_pause() {
  # -L matters: registry.k8s.io answers /v2/ with a 307 to the artifact registry,
  # and without it every refresh silently falls back.
  curl -fsSL --max-time 30 https://registry.k8s.io/v2/pause/tags/list 2>/dev/null \
    | jq -r '.tags[]?' | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?$' | sort -V | tail -1
}
set_val PAUSE_VERSION "${PAUSE_VERSION:-auto}" r_pause 3.9
RES[PAUSE_IMAGE]="registry.k8s.io/pause:${RES[PAUSE_VERSION]}"
SRC[PAUSE_IMAGE]="registry.k8s.io pause tags"

# The standalone etcd the k3s and Kairos legs run (bench/provision/standalone-
# etcd.sh). Pinned like the observers: it is part of what those rows measure, so
# it must not move between legs.
r_etcd() { github_tags etcd-io/etcd '^v[0-9]+\.[0-9]+\.[0-9]+$'; }
set_val ETCD_VERSION "${ETCD_VERSION:-auto}" r_etcd v3.6.7
RES[ETCD_BINARY_URL]="https://github.com/etcd-io/etcd/releases/download/${RES[ETCD_VERSION]}/etcd-${RES[ETCD_VERSION]}-linux-amd64.tar.gz"
SRC[ETCD_BINARY_URL]="derived from ETCD_VERSION"
# Two upstream shapes: old releases carry a .sha256sum beside each asset, newer
# ones publish a single SHA256SUMS for the whole release. On a transient miss we
# keep the previously locked one rather than fall back to "whatever the mirror
# serves", which is the failure this whole file exists to prevent.
etcd_sha="$(curl -fsSL --max-time 30 "${RES[ETCD_BINARY_URL]}.sha256sum" 2>/dev/null | awk 'NR==1{print $1}' || true)"
if [ -z "$etcd_sha" ]; then
  etcd_asset="$(basename "${RES[ETCD_BINARY_URL]}")"
  etcd_sha="$(curl -fsSL --max-time 30 "https://github.com/etcd-io/etcd/releases/download/${RES[ETCD_VERSION]}/SHA256SUMS" 2>/dev/null \
    | awk -v n="$etcd_asset" '{a=$2; sub(/^\*/,"",a); if (a==n) print $1}' | head -1)"
fi
[ -n "$etcd_sha" ] || etcd_sha="$(old_val ETCD_SHA256)"
[ -n "$etcd_sha" ] || { echo "cannot get a checksum for ${RES[ETCD_BINARY_URL]}" >&2; exit 1; }
RES[ETCD_SHA256]="$etcd_sha"; SRC[ETCD_SHA256]="etcd release SHA256SUMS/.sha256sum"

# The observers are pinned too. `latest` is the one thing that must not move
# underneath a comparison: Prometheus is what computes every number, so a
# silently upgraded Prometheus between two legs is a changed instrument.
r_prometheus() { github_tags prometheus/prometheus '^v[0-9]+\.[0-9]+\.[0-9]+$'; }
set_val PROMETHEUS_VERSION "${PROMETHEUS_VERSION:-auto}" r_prometheus v3.5.0
r_grafana() { github_tags grafana/grafana '^v[0-9]+\.[0-9]+\.[0-9]+$'; }
set_val GRAFANA_VERSION "${GRAFANA_VERSION:-auto}" r_grafana v12.3.0

RES[NODE_EXPORTER_IMAGE]="docker.io/prom/node-exporter:${RES[NODE_EXPORTER_VERSION]}"
SRC[NODE_EXPORTER_IMAGE]="derived from NODE_EXPORTER_VERSION"
RES[PROMETHEUS_IMAGE]="quay.io/prometheus/prometheus:${RES[PROMETHEUS_VERSION]}"
SRC[PROMETHEUS_IMAGE]="derived from PROMETHEUS_VERSION"
# Grafana publishes image tags without the leading v
RES[GRAFANA_IMAGE]="docker.io/grafana/grafana:${RES[GRAFANA_VERSION]#v}"
SRC[GRAFANA_IMAGE]="derived from GRAFANA_VERSION"

# ==============================================================================
# Output
# ==============================================================================
KEYS=(
  K8S_MINOR K8S_MINOR_TAG K8S_VERSION KUBELET_IMAGE_TAG KUBE_APT_REPO
  K3S_VERSION K0S_VERSION RKE2_VERSION KUBESOLO_VERSION KINC_VERSION CANONICAL_K8S_CHANNEL
  UBUNTU_SERIES UBUNTU_IMAGE_VERSION UBUNTU_IMAGE_URL UBUNTU_IMAGE_SHA256
  TALOS_VERSION TALOS_INSTALLER_IMAGE TALOS_IMAGER_IMAGE TALOS_KUBELET_IMAGE
  TALOS_SSH_EXTENSION_VERSION OPENSSH_VERSION BASH_VERSION
  FCOS_STREAM FCOS_VERSION FCOS_QCOW2_URL
  FLATCAR_CHANNEL FLATCAR_BOARD FLATCAR_VERSION FLATCAR_ISO_URL
  KAIROS_VERSION KAIROS_ISO_NAME KAIROS_ISO_URL KAIROS_BUNDLED_K8S
  MICROOS_CHANNEL MICROOS_VERSION MICROOS_QCOW2_URL
  NIXOS_BRANCH NIXOS_COMMIT
  NODE_EXPORTER_VERSION NODE_EXPORTER_IMAGE FLANNEL_VERSION
  ETCD_VERSION ETCD_BINARY_URL ETCD_SHA256
  PAUSE_VERSION PAUSE_IMAGE
  PROMETHEUS_VERSION PROMETHEUS_IMAGE GRAFANA_VERSION GRAFANA_IMAGE
)

print_table() {
  printf '%-26s %-44s %s\n' "VARIABLE" "VALUE" "SOURCE"
  printf '%-26s %-44s %s\n' "--------------------------" "--------------------------------------------" "------"
  local k
  for k in "${KEYS[@]}"; do
    printf '%-26s %-44s %s\n' "$k" "${RES[$k]:-<unset>}" "${SRC[$k]:-}"
  done
}

write_files() {
  local tmp; tmp="$(mktemp)"
  {
    echo "# GENERATED by bench/resolve-versions.sh at ${RESOLVED_AT} — do not edit."
    echo "# Edit versions.conf and run: make versions-refresh"
    echo "# Syntax is KEY=value, which is valid in both make and shell, so the"
    echo "# Makefile and bench/*.sh can both consume this one file."
    local k
    for k in "${KEYS[@]}"; do printf '%s=%s\n' "$k" "${RES[$k]:-}"; done
  } > "$tmp"
  mv "$tmp" "$ENV_FILE"

  # one jq pass over key<TAB>value<TAB>source lines, not one per key
  local tsv rows out
  tsv="$(mktemp)"; rows="$(mktemp)"
  local k
  for k in "${KEYS[@]}"; do printf '%s\t%s\t%s\n' "$k" "${RES[$k]:-}" "${SRC[$k]:-}" >> "$tsv"; done
  while IFS=$'\t' read -r k v s; do
    jq -cn --arg k "$k" --arg v "$v" --arg s "$s" '{k:$k,v:$v,s:$s}' >> "$rows"
  done < "$tsv"
  out="$LOCK_FILE.tmp"
  jq -Rn --arg at "$RESOLVED_AT" --arg minor "${RES[K8S_MINOR]:-}" --slurpfile lines "$rows" \
    '{generator: "bench/resolve-versions.sh", resolved_at: $at, k8s_minor: $minor,
      values: (reduce $lines[] as $e ({}; .[$e.k] = {value: $e.v, source: $e.s, resolved_at: $at}))}' \
    > "$out"
  mv "$out" "$LOCK_FILE"
  rm -f "$tsv" "$rows"
}

case "$MODE" in
  print) print_table ;;
  write) write_files; print_table; log ""; log "wrote $ENV_FILE and $LOCK_FILE" ;;
  check)
    if [ ! -f "$LOCK_FILE" ] || [ ! -f "$ENV_FILE" ]; then
      echo "lock/env missing — run: make versions-refresh" >&2; exit 1
    fi
    print_table
    drifted=0
    for k in "${KEYS[@]}"; do
      old="$(old_val "$k")"
      if [ -n "$old" ] && [ "$old" != "${RES[$k]:-}" ]; then
        echo "drift: $k ${old} -> ${RES[$k]:-}" >&2; drifted=1
      fi
    done
    if [ "$drifted" = 1 ]; then
      echo "upstream moved — run: make versions-refresh" >&2; exit 1
    fi
    log "versions.lock.json is current (${RESOLVED_AT})"
    ;;
esac
