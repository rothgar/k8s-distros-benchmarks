#!/usr/bin/env bash
# ==============================================================================
# check-deps.sh — report what this lab needs and what is missing.
#
# Run it before blaming a failed run on the harness. On NixOS the hints install
# into your profile; or use the dev shell: `nix develop`.
# ==============================================================================
set -uo pipefail

missing=0
missing_optional=0
have=()

check() { # name [nix attribute] [note] — call after `section` sets required-ness
  local name="$1" attr="${2:-}" note="${3:-}"
  if command -v "$name" >/dev/null 2>&1; then
    have+=("$name")
    printf '  ok      %-16s %s\n' "$name" "$(command -v "$name")"
  else
    if [ "${REQUIRED:-1}" = 1 ]; then
      missing=$((missing + 1))
    else
      missing_optional=$((missing_optional + 1))
    fi
    printf '  MISSING %-16s %s\n' "$name" "${note:-needed by the lab}"
    [ -n "$attr" ] && printf '          install: nix-env -iA nixpkgs.%s\n' "$attr"
  fi
}

echo "Core"
REQUIRED=1
check qemu-system-x86_64 qemu "boots every VM"
check qemu-img qemu
check curl curl
check jq jq
check git git

echo
echo "Benchmark"
check docker docker "Prometheus + Grafana via bench/observe/docker-compose.yaml"
check mkisofs genisoimage "cloud-init / Ignition seed ISOs"
check python3 python3 "load.sh timing, report.py, selftest"
check ssh openssh "provisioning the Ubuntu and Kairos legs"
check scp openssh
check talosctl sidestreamTools.talos "drives the Talos leg from the host"

echo
echo "Optional"
REQUIRED=0
check butane butane "Fedora CoreOS ignition config (make fcos-setup)"
check distrobox distrobox "builds the NixOS image (make nix-build)"
check gh gh "authenticated GitHub version resolution (avoids rate limits)"
check kubectl kubectl
check helm helm

echo
echo "Host"
# Not tools, and not fatal here — run.sh dies without /dev/kvm and QEMU fails
# loudly when a qcow2 runs out of room. But both failures arrive hours into a
# suite, and "you needed 30 GB and had 8" is a bad thing to learn at 4am, so say
# the numbers up front.
lab_dir="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"

if [ -e /dev/kvm ]; then
  printf '  ok      %-16s %s\n' "/dev/kvm" "hardware virtualisation"
else
  missing=$((missing + 1))
  printf '  MISSING %-16s %s\n' "/dev/kvm" "without it QEMU falls back to TCG and every CPU number is fiction"
fi

free_gb="$(df -BG --output=avail "$lab_dir" 2>/dev/null | tail -1 | tr -dc '0-9')"
if [ -n "$free_gb" ]; then
  # 1.5 GB of golden images + ~6 GB for the fattest VM disk + room for the rest of
  # the eight to be measured without failing mid-window.
  if [ "$free_gb" -ge 30 ]; then
    printf '  ok      %-16s %s\n' "free disk" "${free_gb} GB at $lab_dir"
  else
    missing=$((missing + 1))
    printf '  MISSING %-16s %s GB at %s — want 30 (images ~1.5, VM disks up to ~25); make bench-clean reclaims the last run\n' \
      "free disk" "$free_gb" "$lab_dir"
  fi
fi

mem_gb="$(awk '/MemTotal/ {printf "%d", $2 / 1048576}' /proc/meminfo 2>/dev/null)"
if [ -n "$mem_gb" ]; then
  # legs run one at a time, so this is one 4 GB VM plus the observers
  if [ "$mem_gb" -ge 6 ]; then
    printf '  ok      %-16s %s\n' "RAM" "${mem_gb} GB (one 4 GB VM at a time)"
  else
    missing_optional=$((missing_optional + 1))
    printf '  MISSING %-16s %s GB — a 4096 MB VM plus Prometheus and Grafana wants ~6, and a starved VM measures the host\n' \
      "RAM" "$mem_gb"
  fi
fi

echo
if [ "$missing" -eq 0 ]; then
  if [ "$missing_optional" -gt 0 ]; then
    echo "all required tools present ($missing_optional optional missing)"
  else
    echo "all tools present"
  fi
  exit 0
fi
echo "$missing required tool(s) missing — see Core and Benchmark above"
echo "one-shot dev shell: nix develop   (or see flake.nix devShells.default)"
exit 1
