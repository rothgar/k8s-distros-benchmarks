# shellcheck shell=bash
# kinc — Kubernetes in a rootless Podman container, one container per node
# (https://github.com/T0MASD/kinc). Inside the node container it is kubeadm,
# CRI-O and Antrea, with etcd as a stacked static pod — the same control plane
# as the kubeadm row, wrapped in a different node. Multi-node (KINC_WORKERS, or
# nodes on other hosts over a tunnel), so it meets the main table's rule.
#
# Installed the way kinc's own CI installs it on ubuntu-24.04: the host prepared
# by tools/ci-prepare-host.sh (linger, io delegation, sysctls, openvswitch and
# geneve), then tools/deploy.sh with the released image, rootless as the ubuntu
# user, on its defaults: one node, Antrea, no Faro, no audit.
#
# One deviation from every other Ubuntu row, and why: node-exporter runs on the
# VM (rootful podman, host network and PID namespace), not as the in-cluster
# DaemonSet. kinc's kubelet lives inside the node container, so a hostNetwork
# pod gets the container's network namespace and hostPath / is the container's
# overlay root: Network and Disk used would describe the container, not the VM,
# and the forwarded :9100 would not reach it at all. The image and its arguments
# are taken from bench/observe/node-exporter.yaml, so the collector is the same
# binary asked the same questions — only who starts it differs.

KINC_CLUSTER=default
KINC_CP="kinc-${KINC_CLUSTER}-control-plane"
KINC_HOME=/home/${SSH_USER_UBUNTU}
KINC_KUBECONFIG="${KINC_HOME}/.kube/config"

# kubectl on the VM, pointed at the published API port — what the other Ubuntu
# rows do, so the harness's 10 s polls cost the same everywhere.
guest_kubectl() { printf 'KUBECONFIG=%s /usr/local/bin/kubectl' "$KINC_KUBECONFIG"; }

kinc_image() { printf 'ghcr.io/t0masd/kinc:%s' "$KINC_VERSION"; }

phase_pre() {
  [ -n "${KINC_VERSION:-}" ] || die "KINC_VERSION unresolved — run: make versions-refresh"
  [ -n "${K8S_VERSION:-}" ] || die "K8S_VERSION unresolved"
}

phase_install() {
  local d=kinc
  # Packages deploy.sh and ci-prepare-host.sh call, and the kubectl the README
  # lists as a prerequisite — pinned to K8S_VERSION and checksummed.
  vm_run "$d" "set -e
    apt-get update -qq
    apt-get install -y -qq podman uidmap jq openssl
    curl -sfLo /tmp/kubectl https://dl.k8s.io/release/${K8S_VERSION}/bin/linux/amd64/kubectl
    curl -sfLo /tmp/kubectl.sha256 https://dl.k8s.io/release/${K8S_VERSION}/bin/linux/amd64/kubectl.sha256
    echo \"\$(cat /tmp/kubectl.sha256)  /tmp/kubectl\" | sha256sum -c --quiet
    install -m 0755 /tmp/kubectl /usr/local/bin/kubectl
    install -d -o ${SSH_USER_UBUNTU} -g ${SSH_USER_UBUNTU} ${KINC_HOME}/kinc ${KINC_HOME}/.kube
    curl -sfL https://github.com/T0MASD/kinc/archive/refs/tags/${KINC_VERSION}.tar.gz \
      | sudo -u ${SSH_USER_UBUNTU} tar -xz --strip-components=1 -C ${KINC_HOME}/kinc
  " || die "$d: package or source install failed"

  # As the user the cluster belongs to: rootless is the point of kinc.
  vm_ssh "$d" "set -e; cd ~/kinc; ./tools/ci-prepare-host.sh" \
    || die "$d: tools/ci-prepare-host.sh failed"
  # A fresh session: ci-prepare-host.sh may have restarted the user manager.
  vm_ssh "$d" "set -e; cd ~/kinc
    KINC_IMAGE=$(kinc_image) USE_BAKED_IN_CONFIG=true ./tools/deploy.sh
    port=\$(podman inspect ${KINC_CP} --format '{{(index .NetworkSettings.Ports \"6443/tcp\" 0).HostPort}}')
    podman cp ${KINC_CP}:/etc/kubernetes/admin.conf ~/.kube/config
    sed -i \"s|server: https://.*:6443|server: https://127.0.0.1:\${port}|\" ~/.kube/config
  " || die "$d: tools/deploy.sh failed ($(state_dir "$d")/serial.log)"
}

phase_ready_check() {
  local d=kinc digest
  wait_node_ready "$d" || return 1
  digest="$(vm_ssh "$d" "podman image inspect $(kinc_image) --format '{{.Digest}}'" 2>/dev/null || true)"
  record_meta "$d" "$(jq -n --arg i "$(kinc_image)" --arg g "$digest" \
    '{kinc_image:$i, kinc_image_digest:$g, node_exporter_placement:"vm (rootful podman, host net+pid)"}')"
  record_installed_versions "$d" "${KINC_VERSION}" "$(guest_version "$d")"
}

# The probe runs as root on the VM, which sees the node container's processes
# (kube-apiserver's --etcd-servers, the etcd binary); the static-pod manifest is
# inside the container's filesystem, so ask the container for that one token.
distro_datastore_probe() {
  vm_run kinc "$(datastore_probe_cmd)"
  vm_ssh kinc "podman exec ${KINC_CP} test -e /etc/kubernetes/manifests/etcd.yaml && echo ETCD_POD || true"
}

# node-exporter on the VM — see the header for why. Same image (the lock's
# NODE_EXPORTER_IMAGE) and the same args, read out of the shared manifest; the
# manifest's \$\$ is Kubernetes' escape for a literal \$, which podman does not need.
kinc_exporter_ready() { vm_run kinc "curl -fsS --max-time 5 http://127.0.0.1:9100/metrics >/dev/null"; }

distro_node_exporter() {
  local d=kinc image args=() a q=""
  image="$(lock_get NODE_EXPORTER_IMAGE)"
  while IFS= read -r a; do args+=("${a//\$\$/\$}"); done < <(
    sed -n '/^ *args:/,/^ *ports:/s/^ *- //p' "$BENCH_DIR/observe/node-exporter.yaml")
  [ "${#args[@]}" -gt 0 ] || die "$d: no exporter args found in observe/node-exporter.yaml"
  for a in "${args[@]}"; do q="$q $(printf '%q' "$a")"; done
  vm_run "$d" "set -e
    podman rm -f bench-node-exporter >/dev/null 2>&1 || true
    podman run -d --name bench-node-exporter --restart=always \
      --net=host --pid=host \
      -v /proc:/host/proc:ro -v /sys:/host/sys:ro -v /:/host/root:ro,rslave \
      $(printf '%q' "$image")$q >/dev/null
  " || die "$d: could not start node-exporter on the VM"
  if wait_until 240 10 kinc_exporter_ready; then
    log "$d: node-exporter ready (on the VM, not in the cluster)"
  else
    vm_run "$d" "podman logs --tail 15 bench-node-exporter 2>&1" | sed 's/^/  /' || true
    die "$d: node-exporter never answered on :9100 after 240s — nothing to measure"
  fi
}
