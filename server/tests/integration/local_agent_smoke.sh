#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."

for name in SKYNET_TEST_ADMIN_USERNAME SKYNET_TEST_ADMIN_PASSWORD SKYNET_TEST_USERNAME SKYNET_TEST_PASSWORD; do
    if [ -z "$(printenv "$name")" ]; then
        printf '请设置验收账号变量 %s\n' "$name" >&2
        exit 1
    fi
done
make -C server dev-image

compose() { docker compose --env-file "${SKYNET_ENV_FILE:-server/.env}" "$@"; }
port=$(compose exec -T gateway printenv GATEWAY_PORT)
project=$(compose exec -T app-center printenv APP_PROJECT)

./server/deploy/build-agent.sh >/dev/null
AGENT_TEST_IMAGE=$(docker image inspect -f '{{.Id}}' "${AGENT_BUILD_IMAGE:-skynet-agent-app:local}")
AGENT_RUNNING_IMAGE=$(docker inspect -f '{{if .State.Running}}{{.Image}}{{end}}' "${project}-app-agent" 2>/dev/null || :)
export AGENT_TEST_IMAGE AGENT_RUNNING_IMAGE
export AGENT_WS_URL="ws://127.0.0.1:${port}/agent"
exec sh server/tests/integration/run_in_dev_image.sh tests/integration/run_probe.sh local_agent_probe
