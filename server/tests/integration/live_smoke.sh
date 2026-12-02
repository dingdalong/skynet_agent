#!/bin/sh
set -eu

server_root=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
case "${1:-server}" in server|web) scenario=${1:-server} ;; *) printf '未知验收场景 %s，可选 server 或 web\n' "$1" >&2; exit 2 ;; esac
cd "$server_root/.."
export COMPOSE_PROJECT_NAME="skynet-test-live-$(date +%s)-$$"
export AGENT_BUILD_IMAGE="$COMPOSE_PROJECT_NAME-agent:test"
MONGO_ROOT_PASSWORD=$(od -An -N 24 -tx1 /dev/urandom | tr -d ' \n')
export MONGO_HOST=127.0.0.1 MONGO_ROOT_PASSWORD
env_file=${SKYNET_ENV_FILE:-"$server_root/.env"}
compose() { docker compose --env-file "$env_file" "$@"; }
run_in_dev_image() { sh "$server_root/tests/integration/run_in_dev_image.sh" "$@"; }
probe() { run_in_dev_image tests/integration/run_probe.sh "$@"; }

test -r "$env_file" || { printf '找不到服务端配置 %s\n' "$env_file" >&2; exit 1; }
make -C "$server_root" dev-image

ready=0
startup_log=$(mktemp)
cleanup() {
    result=$?
    trap - EXIT
    cleanup_failed=0
    if [ "$result" -ne 0 ]; then compose logs --tail 30 gateway app-center >&2 || :; fi
    if [ "$ready" -eq 1 ]; then "$server_root/control.sh" stop || cleanup_failed=1; fi
    APP_PROJECT="$COMPOSE_PROJECT_NAME" docker compose -p "$COMPOSE_PROJECT_NAME-app-agent" \
        -f server/deploy/agent/compose.yaml down --volumes || cleanup_failed=1
    docker image rm "$COMPOSE_PROJECT_NAME-project-executor:local" >/dev/null 2>&1 || true
    docker volume rm "${COMPOSE_PROJECT_NAME}_agent-work" >/dev/null 2>&1 || true
    compose down --volumes --rmi local || cleanup_failed=1
    docker image rm "$AGENT_BUILD_IMAGE" "$COMPOSE_PROJECT_NAME-app-agent:approved" >/dev/null 2>&1 || true
    rm -f "$startup_log"
    if [ "$result" -eq 0 ]; then result=$cleanup_failed; fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export SKYNET_ENV_FILE="$env_file"
for attempt in 1 2 3; do
    output=$(probe allocate_ports)
    ports=$(printf '%s\n' "$output" | grep -Ex '[0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+') || { printf '%s\n' "$output" >&2; exit 1; }
    set -- $ports
    [ "$#" -eq 5 ] || { echo '端口分配失败' >&2; exit 1; }
    export GATEWAY_PORT=$1 APP_CENTER_PORT=$2 GATEWAY_CLUSTER_PORT=$3 MONGO_PORT=$4 WEB_CLIENT_PORT=$5
    if "$server_root/start.sh" >"$startup_log" 2>&1; then
        ready=1
        break
    fi
    compose logs --no-color gateway app-center web-client >>"$startup_log" 2>&1 || true
    cat "$startup_log" >&2
    [ "$attempt" -lt 3 ] || exit 1
    if grep -Eiq 'address already in use|port is already allocated|EADDRINUSE' "$startup_log"; then
        compose down --volumes
    elif grep -Fq 'Listen error' "$startup_log"; then
        # Skynet 的监听错误省略了 errno。回收本项目后仍被监听，才确认端口冲突。
        compose down --volumes
        run_in_dev_image nc -z 127.0.0.1 "$GATEWAY_PORT" || run_in_dev_image nc -z 127.0.0.1 "$APP_CENTER_PORT" ||
            run_in_dev_image nc -z 127.0.0.1 "$GATEWAY_CLUSTER_PORT" ||
            run_in_dev_image nc -z 127.0.0.1 "$WEB_CLIENT_PORT" || exit 1
    else
        exit 1
    fi
done
agent_request=$("$server_root/appctl" submit --app-id agent --name Agent --image "$AGENT_BUILD_IMAGE")
export AGENT_TEST_REQUEST_ID="$agent_request"
export AGENT_WS_URL="ws://127.0.0.1:$GATEWAY_PORT/agent"
AGENT_TEST_BOOTSTRAP_KEY=$(compose logs --no-color gateway | sed -n 's/.*首次超管注册 key=\([0-9a-f]*\).*/\1/p' | tail -n 1)
export AGENT_TEST_BOOTSTRAP_KEY
if [ "$scenario" = web ]; then
    export SKYNET_TEST_ADMIN_USERNAME=web-bootstrap SKYNET_TEST_USERNAME=web-fixture
    SKYNET_TEST_ADMIN_PASSWORD=$(od -An -N 24 -tx1 /dev/urandom | tr -d ' \n')
    SKYNET_TEST_PASSWORD=$(od -An -N 24 -tx1 /dev/urandom | tr -d ' \n')
    export SKYNET_TEST_ADMIN_PASSWORD SKYNET_TEST_PASSWORD
    export SKYNET_WEB_BOOTSTRAP_KEY="$AGENT_TEST_BOOTSTRAP_KEY" SKYNET_WEB_REQUEST_ID="$agent_request"
    sh client/tooling/web.sh test-first
    exit 0
fi
attempt=0
until probe agent_gateway_probe approve_agent >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    [ "$attempt" -lt 60 ] || { echo "Agent 未通过审批" >&2; exit 1; }
    sleep 0.5
done
attempt=0
until probe agent_gateway_probe ready >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    [ "$attempt" -lt 60 ] || { echo "Agent 已批准但尚未就绪" >&2; exit 1; }
    sleep 0.5
done
probe agent_gateway_probe live_tools
probe agent_gateway_probe live
