#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."

env_file=${SKYNET_ENV_FILE:-server/.env}
make -C server dev-image
accounts=$(sh server/tests/integration/test_accounts.sh "$env_file") || exit
eval "$accounts"
: "${SKYNET_TEST_ADMIN_USERNAME:?请设置验收管理员账号}"
: "${SKYNET_TEST_ADMIN_PASSWORD:?请设置验收管理员密码}"
: "${SKYNET_TEST_USERNAME:?请设置普通验收账号}"
: "${SKYNET_TEST_PASSWORD:?请设置普通验收密码}"

compose() { docker compose --env-file "$env_file" "$@"; }
port=$(compose exec -T gateway printenv GATEWAY_PORT)
project=$(compose exec -T app-center printenv APP_PROJECT)

./server/deploy/build-agent.sh >/dev/null
AGENT_TEST_IMAGE=$(docker image inspect -f '{{.Id}}' "${AGENT_BUILD_IMAGE:-skynet-agent-app:local}")
AGENT_RUNNING_IMAGE=$(docker inspect -f '{{if .State.Running}}{{.Image}}{{end}}' "${project}-app-agent" 2>/dev/null || :)
export AGENT_TEST_IMAGE AGENT_RUNNING_IMAGE
export AGENT_WS_URL="ws://127.0.0.1:${port}/agent"
exec sh server/tests/integration/run_in_dev_image.sh tests/integration/run_probe.sh local_agent_probe
