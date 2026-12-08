#!/bin/sh
set -eu

server_root=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
case "${1:-server}" in server|web) scenario=${1:-server} ;; *) printf '未知验收场景 %s，可选 server 或 web\n' "$1" >&2; exit 2 ;; esac
cd "$server_root/.."
daily_project=$(docker compose config --format json | sed -n 's/^  "name": "\([a-z0-9_-]*\)",*$/\1/p')
test -n "$daily_project" || { echo '无法确定日常部署项目' >&2; exit 1; }
model_settings=$(sh "$server_root/tests/integration/daily_model_provider.sh" "$daily_project")
daily_provider() { printf '%s\n' "$model_settings"; }
export COMPOSE_PROJECT_NAME="skynet-test-live-$(date +%s)-$$"
export AGENT_IMAGE="$COMPOSE_PROJECT_NAME-agent:test"
compose() { docker compose "$@"; }
run_in_dev_image() { sh "$server_root/tests/integration/run_in_dev_image.sh" "$@"; }
probe() { run_in_dev_image integration/run_probe.sh "$@"; }

make -C "$server_root" dev-image

ready=0
evidence=$(mktemp -d)
startup_log="$evidence/startup.log"
exec 3>&1 4>&2 >"$evidence/scenario.log" 2>&1
check_evidence() {
    compose logs --no-color >"$evidence/platform.log" || return 1
    app_ids=$(docker ps -aq --filter "label=io.skynet.project=$COMPOSE_PROJECT_NAME") || return 1
    for id in $app_ids; do docker logs "$id" >"$evidence/$id.log" 2>&1 || return 1; done
    set -- --mount "type=bind,src=$evidence,dst=/evidence,readonly"
    if [ "$scenario" = web ] && [ -d "$PWD/client/test-artifacts/web" ]; then
        set -- "$@" --mount "type=bind,src=$PWD/client/test-artifacts/web,dst=/web,readonly"
    fi
    leaked=$(daily_provider | docker run -i --rm --network none "$@" skynet-agent-server-dev:local sh -eu -c '
        key=$(jq -er ".api_key | select(length > 0)")
        set -- /evidence
        if [ -d /web ]; then set -- "$@" /web; fi
        # grep 从 stdin 取匹配模式，只输出有命中的文件名；无命中返回 1，不算检查失败。
        printf "%s\n" "$key" | grep -arlF -f - "$@" || test "$?" = 1') || return 1
    test -n "$leaked" || return 0
    # 证据目录随清理删除；Web 产物留在仓库目录，命中时一并删除，避免密钥留在本机。
    printf '%s\n' "$leaked" | sed -n "s#^/web/#$PWD/client/test-artifacts/web/#p" | while IFS= read -r file; do
        rm -f -- "$file"
        printf '已删除含密钥的 Web 产物 %s\n' "$file" >&2
    done
    return 1
}
cleanup() {
    result=$?
    trap - EXIT
    cleanup_failed=0
    exec 1>&3 2>&4
    if check_evidence; then
        cat "$evidence/scenario.log"
        if [ "$result" -ne 0 ]; then tail -30 "$evidence/platform.log" >&2; fi
    else
        echo '密钥检查未通过，已停止输出测试日志' >&2
        result=1
    fi
    if [ "$ready" -eq 1 ]; then "$server_root/control.sh" stop || cleanup_failed=1; fi
    for cid in $(docker ps -aq --filter "label=io.skynet.project=$COMPOSE_PROJECT_NAME"); do
        docker rm -fv "$cid" >/dev/null 2>&1 || true
    done
    docker network rm "$COMPOSE_PROJECT_NAME-sandbox-exec" >/dev/null 2>&1 || true
    docker image rm "$COMPOSE_PROJECT_NAME-agent-workspace:local" >/dev/null 2>&1 || true
    docker image rm "$COMPOSE_PROJECT_NAME-agent-browser:local" >/dev/null 2>&1 || true
    docker image rm "$COMPOSE_PROJECT_NAME-app-agent-sb-workspace-runner:approved" >/dev/null 2>&1 || true
    docker image rm "$COMPOSE_PROJECT_NAME-app-agent-sb-workspace-browser:approved" >/dev/null 2>&1 || true
    docker volume rm "${COMPOSE_PROJECT_NAME}_vol_agent" >/dev/null 2>&1 || true
    compose down --volumes --rmi local || cleanup_failed=1
    docker image rm "$AGENT_IMAGE" "$COMPOSE_PROJECT_NAME-app-agent:approved" >/dev/null 2>&1 || true
    rm -rf "$evidence"
    if [ "$result" -eq 0 ]; then result=$cleanup_failed; fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for attempt in 1 2 3; do
    output=$(probe allocate_ports)
    ports=$(printf '%s\n' "$output" | grep -Ex '[0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+') || { printf '%s\n' "$output" >&2; exit 1; }
    set -- $ports
    [ "$#" -eq 7 ] || { echo '端口分配失败' >&2; exit 1; }
    export GATEWAY_PORT=$1 APP_CENTER_PORT=$2 GATEWAY_CLUSTER_PORT=$3 MONGO_PORT=$4 WEB_CLIENT_PORT=$5 \
        SANDBOX_MANAGER_PORT=$6 SANDBOX_MANAGER_CLUSTER_PORT=$7
    if "$server_root/start.sh" >"$startup_log" 2>&1; then
        ready=1
        break
    fi
    compose logs --no-color gateway app-center sandbox-manager web-client >>"$startup_log" 2>&1 || true
    cat "$startup_log" >&2
    [ "$attempt" -lt 3 ] || exit 1
    if grep -Eiq 'address already in use|port is already allocated|EADDRINUSE' "$startup_log"; then
        compose down --volumes
    elif grep -Fq 'Listen error' "$startup_log"; then
        # Skynet 的监听错误省略了 errno。回收本项目后仍被监听，才确认端口冲突。
        compose down --volumes
        run_in_dev_image nc -z 127.0.0.1 "$GATEWAY_PORT" || run_in_dev_image nc -z 127.0.0.1 "$APP_CENTER_PORT" ||
            run_in_dev_image nc -z 127.0.0.1 "$GATEWAY_CLUSTER_PORT" ||
            run_in_dev_image nc -z 127.0.0.1 "$SANDBOX_MANAGER_PORT" ||
            run_in_dev_image nc -z 127.0.0.1 "$SANDBOX_MANAGER_CLUSTER_PORT" ||
            run_in_dev_image nc -z 127.0.0.1 "$WEB_CLIENT_PORT" || exit 1
    else
        exit 1
    fi
done
agent_request=$("$server_root/app_center/appctl" submit --app-id agent --name Agent --image "$AGENT_IMAGE")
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
    daily_provider | sh client/tooling/web.sh test-first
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
daily_provider | probe agent_gateway_probe configure_models
if ! probe agent_gateway_probe live_tools >"$evidence/tools.log" 2>&1; then cat "$evidence/tools.log"; exit 1; fi
cat "$evidence/tools.log"
permission_line=$(grep '独立权限模型运行' "$evidence/tools.log" | tail -n 1 || true)
if [ -n "$permission_line" ]; then
    permission_run=$(printf '%s\n' "$permission_line" | sed -n 's/.*独立权限模型运行 \(run-[a-zA-Z0-9-]*\).*/\1/p')
    expected_judged=$(printf '%s\n' "$permission_line" | sed -n 's/.*judged=\([0-9][0-9]*\).*/\1/p')
    test -n "$permission_run" && test -n "$expected_judged"
    docker logs "$COMPOSE_PROJECT_NAME-app-agent" >"$evidence/llm.log" 2>&1
    awk -v run="run=$permission_run" -v expected="$expected_judged" '
        {
            for (i=2; i<NF; i++) {
                if ($i==run && $(i+1) ~ /^model=/) {
                    models[$(i-1)]=$(i+1)
                    counts[$(i-1)]++
                }
            }
        }
        END {
            exit !(models["purpose=main"] && models["purpose=permission"] &&
                models["purpose=main"]!=models["purpose=permission"] &&
                counts["purpose=permission"] == expected + 0)
        }
    ' "$evidence/llm.log" || { echo '同一轮对话的独立权限模型用量或免检调用次数校验失败' >&2; exit 1; }
fi
probe agent_gateway_probe live
