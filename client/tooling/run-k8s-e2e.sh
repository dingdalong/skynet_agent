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
runner="skynet-e2e-runner-$(date +%s)-$$"
exec docker run --name "$runner" -e "SKYNET_E2E_RUNNER=$runner" --rm --init --network host \
    --user "$(id -u):$(id -g)" --group-add "$socket_gid" \
    -e HOME=/tmp -e "SKYNET_E2E_REPOSITORY=$repository" \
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
    "$image" node /opt/skynet/client/tooling/k8s-apps-e2e.mjs
