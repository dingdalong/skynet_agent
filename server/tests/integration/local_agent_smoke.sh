#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."

kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
}

make -C server dev-image
. server/tests/integration/test_accounts.sh

project=$(sh server/deploy/project-name.sh)
core_ns="${CORE_NAMESPACE:-${project}-core}"
apps_ns="${APPS_NAMESPACE:-${project}-apps}"
registry="${REGISTRY:-registry.skynet-registry.svc:15000}"
push_registry="${LOCAL_REGISTRY_PUSH:-127.0.0.1:15000}"
agent_push="${AGENT_PUSH_IMAGE:-${push_registry}/${project}-agent:local}"
agent_repo_tag="${agent_push#${push_registry}/}"
agent_repo="${agent_repo_tag%:*}"
agent_tag="${agent_repo_tag##*:}"
[ "$agent_tag" != "$agent_repo_tag" ] || agent_tag="local"
port=$(kctl -n "$core_ns" exec deploy/local-entry -- sh -c 'printf "%s" "${LOCAL_GATEWAY_LISTEN##*:}"')

if [ -z "${AGENT_TEST_IMAGE:-}" ]; then
    digest=$(curl -fsSI \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
        "http://${push_registry}/v2/${agent_repo}/manifests/${agent_tag}" 2>/dev/null \
        | tr -d '\r' \
        | awk 'tolower($1) == "docker-content-digest:" { print $2; exit }' || :)
    if [ -z "$digest" ]; then
        digest=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$agent_push" 2>/dev/null \
            | sed -n "s#^${push_registry}/${agent_repo}@\\(sha256:[0-9a-f]\\{64\\}\\)\$#\\1#p" | head -n 1 || :)
    fi
    if [ -z "$digest" ]; then
        echo "无法读取私仓最新推送的 Agent 镜像摘要（${agent_push}），请先执行 ./server/start.sh 或显式传入 AGENT_TEST_IMAGE" >&2
        exit 1
    fi
    AGENT_TEST_IMAGE="${registry}/${agent_repo}@${digest}"
fi

AGENT_RUNNING_IMAGE=$(kctl -n "$apps_ns" get deploy -l skynet.io/role=app,skynet.io/app=agent \
    -o jsonpath='{.items[0].spec.template.spec.containers[0].image}' 2>/dev/null || :)
export AGENT_TEST_IMAGE
export AGENT_RUNNING_IMAGE
export AGENT_WS_URL="ws://127.0.0.1:${port}/agent"
exec sh server/tests/integration/run_in_dev_image.sh integration/run_probe.sh local_agent_probe
