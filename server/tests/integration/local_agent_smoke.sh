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
port=$(kctl -n "$core_ns" exec deploy/web-client -- sh -c 'printf "%s" "${GATEWAY_STREAM_LISTEN##*:}"')

AGENT_RUNNING_IMAGE=$(kctl -n "$apps_ns" get deploy -l skynet.io/role=app,skynet.io/app=agent \
    -o jsonpath='{.items[0].spec.template.spec.containers[0].image}' 2>/dev/null || :)
export AGENT_TEST_IMAGE="$AGENT_RUNNING_IMAGE"
export AGENT_RUNNING_IMAGE
export AGENT_WS_URL="ws://127.0.0.1:${port}/agent"
exec sh server/tests/integration/run_in_dev_image.sh integration/run_probe.sh local_agent_probe
