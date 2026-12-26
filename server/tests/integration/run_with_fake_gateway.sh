#!/bin/sh
set -eu

if [ "$#" -eq 0 ]; then
    printf '%s\n' "用法: run_with_fake_gateway.sh <Lua probe>" >&2
    exit 1
fi

server_root=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
: "${MONGO_HOST:?请通过 make -C server test-integration 启动测试数据库}"
: "${MONGO_PORT:?缺少测试数据库端口}"
: "${MONGO_ROOT_PASSWORD:?缺少测试数据库密码}"
export APP_PROJECT="skynet-test-fake-gw-$$"
. "$server_root/tests/integration/test_accounts.sh"
probe=$1
gateway_port=18791
fake_llm_port=18792
gateway_url="ws://127.0.0.1:$gateway_port/agent"
fake_llm_url="http://127.0.0.1:$fake_llm_port"
temp_dir=$(mktemp -d)
fake_llm_pid=
fake_broker_pid=
server_pid=
manager_pid=
probe_pid=
fake_llm_log="$temp_dir/fake-llm.log"
fake_broker_log="$temp_dir/fake-broker.log"
server_log="$temp_dir/server.log"

cleanup() {
    result=$?
    if [ "$result" -ne 0 ]; then
        for log in "$server_log" "$fake_llm_log" "$fake_broker_log" "$temp_dir/app.log" "$temp_dir/echo.log" "$temp_dir/center.log"; do
            if [ -f "$log" ]; then cat "$log" >&2; fi
        done
    fi
    for app in echo agent; do
        if [ -f "$temp_dir/native-container-$app" ]; then
            read -r app_pid _ < "$temp_dir/native-container-$app" || true
            if [ -n "${app_pid:-}" ]; then
                kill -TERM "$app_pid" 2>/dev/null || true
                attempt=0
                while kill -0 "$app_pid" 2>/dev/null && [ "$attempt" -lt 30 ]; do
                    attempt=$((attempt + 1))
                    sleep 0.1
                done
                kill -KILL "$app_pid" 2>/dev/null || true
            fi
        fi
    done
    for pid in "$probe_pid" "$server_pid" "$manager_pid" "$fake_broker_pid" "$fake_llm_pid"; do
        if [ -z "$pid" ]; then continue; fi
        kill "$pid" 2>/dev/null || true
        attempt=0
        while kill -0 "$pid" 2>/dev/null && [ "$attempt" -lt 30 ]; do
            attempt=$((attempt + 1))
            sleep 0.1
        done
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    rm -rf "$temp_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$temp_dir/server/app_center/deploy" "$temp_dir/ctrl-center" "$temp_dir/ctrl-gateway"
ln -s "$server_root/../common" "$temp_dir/common"
ln -s "$server_root/skynet_base" "$temp_dir/server/skynet_base"
ln -s "$server_root/platform_sdk" "$temp_dir/server/platform_sdk"
ln -s "$server_root/gateway" "$temp_dir/server/gateway"
ln -s "$server_root/agent" "$temp_dir/server/agent"
for entry in src etc luaclib tests VERSION; do
    ln -s "$server_root/app_center/$entry" "$temp_dir/server/app_center/$entry"
done
cp "$server_root/tests/integration/native_container.sh" "$temp_dir/server/app_center/deploy/k8s_deployer.lua"
chmod +x "$temp_dir/server/app_center/deploy/k8s_deployer.lua"

if [ "$probe" = service_control_probe ] || [ "$probe" = http_stream_probe ]; then
    echo_drain_ticks=0
    if [ "$probe" = service_control_probe ]; then
        echo_drain_ticks=550
    fi
    mkdir -p "$temp_dir/server/echo/etc/cfg" "$temp_dir/server/echo/tests/fixtures" \
        "$temp_dir/server/echo/src/service/echo" "$temp_dir/server/echo/proto"
    cp "$server_root/platform_sdk/etc/app/config" "$temp_dir/server/echo/etc/config"
    cp "$server_root/platform_sdk/etc/app/cfg/init.lua" "$temp_dir/server/echo/etc/cfg/init.lua"
    cp "$server_root/platform_sdk/etc/app/cfg/common.lua" "$temp_dir/server/echo/etc/cfg/common.lua"
    cp "$server_root/platform_sdk/etc/app/cfg/schema.lua" "$temp_dir/server/echo/etc/cfg/schema.lua"
    cat >"$temp_dir/server/echo/tests/fixtures/config.lua" <<EOF
return {
    runtime = { debug_console_port = 18005 },
    application = { instances = 1 },
    protocol = { agent_gateway_schema_dir = "proto" },
    echo = { drain_ticks = $echo_drain_ticks },
}
EOF
    cp "$server_root/platform_sdk/tests/fixtures/echo/init.lua" "$temp_dir/server/echo/src/service/echo/init.lua"
    cp "$server_root/platform_sdk/tests/fixtures/echo/echo.proto" "$temp_dir/server/echo/proto/echo.proto"
    cp "$server_root/platform_sdk/tests/fixtures/echo/VERSION" "$temp_dir/server/echo/VERSION"
fi

FAKE_LLM_PORT="$fake_llm_port" "$server_root/tests/integration/run_probe.sh" fake_llm_server \
    >"$fake_llm_log" 2>&1 &
fake_llm_pid=$!

attempt=1
fake_llm_ready=
while [ "$attempt" -le 20 ]; do
    if grep -q FAKE_LLM_READY "$fake_llm_log"; then
        fake_llm_ready=1
        break
    fi
    if ! kill -0 "$fake_llm_pid" 2>/dev/null; then
        printf '%s\n' "假模型服务提前退出" >&2
        cat "$fake_llm_log" >&2
        exit 1
    fi
    attempt=$((attempt + 1))
    sleep 0.1
done
if [ -z "$fake_llm_ready" ]; then
    printf '%s\n' "假模型服务未在预期时间内启动" >&2
    cat "$fake_llm_log" >&2
    exit 1
fi

export SKYNET_CFG_OVERRIDE="tests/fixtures/config.lua"
export AGENT_WORKSPACE_ROOT="$temp_dir/work_dir"
fake_sm_port_file="$temp_dir/fake-sm.port"
fake_sm_token="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
mkdir -p "$AGENT_WORKSPACE_ROOT"
(
    umask 077
    mkdir -p "$temp_dir/mongo-config"
    printf '%s\n' "$MONGO_HOST" >"$temp_dir/mongo-config/host"
    printf '%s\n' "$MONGO_PORT" >"$temp_dir/mongo-config/port"
    printf '%s\n' "root" >"$temp_dir/mongo-config/username"
    printf '%s\n' "admin" >"$temp_dir/mongo-config/authdb"
    printf '%s\n' "$MONGO_ROOT_PASSWORD" >"$temp_dir/mongo-config/password"
)
export MONGO_CONFIG_DIR="$temp_dir/mongo-config"
unset MONGO_ROOT_PASSWORD
"$server_root/skynet_base/bin/lua" "$server_root/agent/tests/integration/fake_broker.lua" \
    "$server_root/agent" "$fake_sm_port_file" "$AGENT_WORKSPACE_ROOT" \
    "$server_root/skynet_base/bin/lua" "$server_root/platform_sdk/bin/process_launcher" \
    "/usr/local/libexec/workspace-sandbox" "$fake_sm_token" "53,80,443" >"$fake_broker_log" 2>&1 &
fake_broker_pid=$!
attempt=1
while [ "$attempt" -le 30 ]; do
    if [ -s "$fake_sm_port_file" ]; then break; fi
    if ! kill -0 "$fake_broker_pid" 2>/dev/null; then
        cat "$fake_broker_log" >&2
        exit 1
    fi
    attempt=$((attempt + 1))
    sleep 0.1
done
[ -s "$fake_sm_port_file" ]
fake_sm_port=$(cat "$fake_sm_port_file")
export SANDBOX_MANAGER_ADDR="127.0.0.1:$fake_sm_port"
export APP_SANDBOX_TOKEN="$fake_sm_token"
cat >"$temp_dir/agent-override.lua" <<EOF
local cfg = dofile("tests/fixtures/config.lua")
cfg.agent = cfg.agent or {}
cfg.agent.tools = cfg.agent.tools or {}
cfg.agent.tools.workspace_root = [[$temp_dir/work_dir]]
cfg.agent.tools.sandbox_addr = [[127.0.0.1:$fake_sm_port]]
cfg.agent.tools.sandbox_token = [[$fake_sm_token]]
return cfg
EOF

export APP_CENTER_PORT=19881
export GATEWAY_CLUSTER_PORT=19882
export GATEWAY_PORT="$gateway_port"
export CLUSTER_KEY_FILE="$temp_dir/cluster.key"
openssl rand -hex 32 > "$CLUSTER_KEY_FILE"
export CLIENT_PACKAGE_ROOT="$temp_dir/client-packages"
export FIXTURE_DIR="$temp_dir"

if [ "$probe" = service_control_probe ] || [ "$probe" = http_stream_probe ]; then
    export APP_CENTER_PLATFORM_APPS='[{"app_id":"agent","name":"Agent","image":"fixture"},{"app_id":"echo","name":"Echo","image":"fixture"}]'
else
    export APP_CENTER_PLATFORM_APPS='[{"app_id":"agent","name":"Agent","image":"fixture"}]'
fi

start_center() {
    rm -f "$temp_dir/ctrl-center/skynet-ready"
    (cd "$temp_dir/server/app_center" && NODE_CONTROL_DIR="$temp_dir/ctrl-center" \
        exec ../skynet_base/3rd/skynet/skynet etc/config) \
        >>"$temp_dir/center.log" 2>&1 &
    manager_pid=$!
    attempt=0
    until [ -f "$temp_dir/ctrl-center/skynet-ready" ] && nc -z 127.0.0.1 "$APP_CENTER_PORT"; do
        attempt=$((attempt + 1))
        [ "$attempt" -lt 100 ] && kill -0 "$manager_pid" || { cat "$temp_dir/center.log" >&2; return 1; }
        sleep 0.1
    done
}
start_center

start_gateway() {
    (cd "$temp_dir/server/gateway" && NODE_CONTROL_DIR="$temp_dir/ctrl-gateway" \
        exec ../skynet_base/3rd/skynet/skynet etc/config) >"$server_log" 2>&1 &
    server_pid=$!
}
start_gateway

wait_for_gateway() {
    attempt=1
    while [ "$attempt" -le 40 ] && kill -0 "$server_pid" 2>/dev/null; do
        if AGENT_WS_URL="$gateway_url" AGENT_TEST_SERVER_LOG="$server_log" \
            "$server_root/tests/integration/run_probe.sh" agent_gateway_probe "${1:-ready}" >/dev/null 2>&1; then
            return
        fi
        attempt=$((attempt + 1))
        sleep 0.25
    done
    printf '%s\n' "Agent 网关未在预期时间内启动" >&2
    return 1
}
wait_for_gateway bootstrap_admin
wait_for_gateway
AGENT_WS_URL="$gateway_url" AGENT_TEST_SERVER_LOG="$server_log" \
    "$server_root/tests/integration/run_probe.sh" agent_gateway_probe configure_fixture

set +e
AGENT_WS_URL="$gateway_url" AGENT_FAKE_LLM_URL="$fake_llm_url" \
    AGENT_TEST_SERVER_LOG="$server_log" AGENT_TEST_APP_LOG="$temp_dir/app.log" \
    "$server_root/tests/integration/run_probe.sh" "$probe" &
probe_pid=$!
wait "$probe_pid"
command_status=$?
probe_pid=
set -e

case "$probe" in
    service_control_probe|agent_gateway_probe)
        attempt=0
        while [ "$command_status" -eq 0 ] && kill -0 "$server_pid" 2>/dev/null; do
            if [ "$attempt" -ge 150 ]; then
                printf '%s\n' "关闭命令未在预期时间内结束 Gateway 进程" >&2
                command_status=1
                break
            fi
            attempt=$((attempt + 1))
            sleep 0.1
        done
        ;;
esac
if ! kill -0 "$server_pid" 2>/dev/null; then
    set +e
    wait "$server_pid"
    server_status=$?
    set -e
    server_pid=
    if [ "$server_status" -ne 0 ]; then
        printf 'Gateway 进程异常退出 status=%s\n' "$server_status" >&2
        command_status=1
    fi
fi
if [ "$command_status" -eq 0 ] && [ "$probe" = service_control_probe ]; then
    set +e
    wait "$manager_pid"
    manager_status=$?
    set -e
    manager_pid=
    if [ "$manager_status" -ne 0 ]; then
        printf 'App Center 进程异常退出 status=%s\n' "$manager_status" >&2
        command_status=1
    fi
    for app in agent echo; do
        code=$(cat "$temp_dir/exit-$app" 2>/dev/null || printf 'missing')
        if [ "$code" != "0" ]; then
            printf '应用 %s 排空退出码异常: %s\n' "$app" "$code" >&2
            command_status=1
        fi
    done
fi
if [ "$command_status" -eq 0 ] && [ "$probe" = agent_gateway_probe ]; then
    server_log="$temp_dir/restart.log"
    wait "$manager_pid"
    manager_pid=
    start_center
    start_gateway
    wait_for_gateway directory_ready
    AGENT_WS_URL="$gateway_url" AGENT_TEST_SERVER_LOG="$server_log" \
        "$server_root/tests/integration/run_probe.sh" "$probe" offline_restart
fi
if [ "$command_status" -ne 0 ]; then
    printf '%s\n' "假模型全链路命令执行失败" >&2
fi
exit "$command_status"
