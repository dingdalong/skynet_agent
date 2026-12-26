#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."

image=${1:?请提供客户端开发镜像}
repository=$(pwd -P)
socket=/var/run/docker.sock
socket_mount="type=bind,src=$socket,dst=$socket"
socket_gid=$(docker run --rm --network none --mount "$socket_mount,readonly" "$image" stat -c %g "$socket")
kubeconfig_host="${KUBECONFIG:-$HOME/.kube/config}"
test -f "$kubeconfig_host" || { echo "找不到 kubeconfig: $kubeconfig_host" >&2; exit 1; }

. server/tests/integration/test_accounts.sh
resolved_build_proxy=$(sh deploy/docker-build.sh --print-build-proxy)
sh deploy/docker-build.sh --load -f client/Dockerfile --target web-test -t skynet-agent-web-test:local .

# 预先分配本次测试项目名与内置 Gitea 镜像转发端口，并在 k3s 节点临时注册 containerd certs.d mirror（退出自动清理）。
e2e_project="${APP_PROJECT:-skynet-test-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')}"
e2e_core_ns="${e2e_project}-core"
e2e_gitea_port="${GITEA_REGISTRY_ENTRY_PORT:-$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')}"

gitea_mirror_mode=""
setup_gitea_mirror() {
    hosts_toml="server = \"http://gitea.${e2e_core_ns}.svc:3000/v2\"
capabilities = [\"pull\", \"resolve\"]

[host.\"http://127.0.0.1:${e2e_gitea_port}/v2\"]
  capabilities = [\"pull\", \"resolve\"]
"
    certs_root="/var/lib/rancher/k3s/agent/etc/containerd/certs.d"
    host1="gitea.${e2e_core_ns}.svc:3000"
    host2="gitea.${e2e_core_ns}.svc.cluster.local:3000"
    if command -v orb >/dev/null 2>&1 && { [ -z "${KUBE_CONTEXT:-}" ] || [ "${KUBE_CONTEXT:-}" = "skynet-k3s" ]; }; then
        if orb -m skynet-k3s -u root sh -ec "test -d '$certs_root'" >/dev/null 2>&1; then
            orb -m skynet-k3s -u root sh -ec "
                mkdir -p '$certs_root/$host1' '$certs_root/$host2'
                cat > '$certs_root/$host1/hosts.toml'
                cp '$certs_root/$host1/hosts.toml' '$certs_root/$host2/hosts.toml'
            " <<EOF
$hosts_toml
EOF
            gitea_mirror_mode="orb"
            return 0
        fi
    fi
    if [ -d "$certs_root" ] && [ -w "$certs_root" ]; then
        mkdir -p "$certs_root/$host1" "$certs_root/$host2"
        printf '%s' "$hosts_toml" > "$certs_root/$host1/hosts.toml"
        printf '%s' "$hosts_toml" > "$certs_root/$host2/hosts.toml"
        gitea_mirror_mode="local"
    fi
}

cleanup_gitea_mirror() {
    certs_root="/var/lib/rancher/k3s/agent/etc/containerd/certs.d"
    host1="gitea.${e2e_core_ns}.svc:3000"
    host2="gitea.${e2e_core_ns}.svc.cluster.local:3000"
    if [ "$gitea_mirror_mode" = "orb" ]; then
        orb -m skynet-k3s -u root rm -rf "$certs_root/$host1" "$certs_root/$host2" >/dev/null 2>&1 || true
    elif [ "$gitea_mirror_mode" = "local" ]; then
        rm -rf "$certs_root/$host1" "$certs_root/$host2" >/dev/null 2>&1 || true
    fi
}
trap cleanup_gitea_mirror EXIT INT TERM
setup_gitea_mirror

runner="skynet-e2e-runner-$(date +%s)-$$"
status=0
docker run --name "$runner" -e "SKYNET_E2E_RUNNER=$runner" --rm --init --network host \
    --user "$(id -u):$(id -g)" --group-add "$socket_gid" \
    -e HOME=/tmp -e "SKYNET_E2E_REPOSITORY=$repository" \
    -e "APP_PROJECT=$e2e_project" \
    -e "GITEA_REGISTRY_ENTRY_PORT=$e2e_gitea_port" \
    -e SKYNET_TEST_ADMIN_USERNAME -e SKYNET_TEST_USERNAME \
    -e SKYNET_TEST_TIMEOUT_SCALE \
    -e KUBECONFIG=/tmp/kubeconfig \
    -e "KUBE_CONTEXT=${KUBE_CONTEXT:-}" \
    -e "BUILD_PROXY=${resolved_build_proxy:-off}" \
    -e "OFFLINE=${OFFLINE:-0}" \
    -e "BASE_IMAGE_MODE=${BASE_IMAGE_MODE:-}" \
    -e "BASE_IMAGE_REGISTRY=${BASE_IMAGE_REGISTRY:-}" \
    -e "ENV_IMAGE_MODE=${ENV_IMAGE_MODE:-}" \
    -e "ENV_IMAGE_REGISTRY=${ENV_IMAGE_REGISTRY:-}" \
    -e "NO_PROXY=${NO_PROXY:-${no_proxy:-}}" \
    -e "REGISTRY=${REGISTRY:-registry.skynet-registry.svc:15000}" \
    -e "LOCAL_REGISTRY_PUSH=${LOCAL_REGISTRY_PUSH:-127.0.0.1:15000}" \
    -e "LOCAL_ENTRY_CIDR=${LOCAL_ENTRY_CIDR:-10.42.0.1/32}" \
    --mount "$socket_mount" \
    --mount "type=bind,src=$kubeconfig_host,dst=/tmp/kubeconfig,readonly" \
    --mount "type=bind,src=$repository,dst=$repository,readonly" \
    "$image" node /opt/skynet/client/tooling/k8s-apps-e2e.mjs || status=$?
exit "$status"
