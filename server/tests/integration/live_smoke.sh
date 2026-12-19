#!/bin/sh
set -eu

server_root=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
case "${1:-server}" in server|web) scenario=${1:-server} ;; *) printf '未知验收场景 %s，可选 server 或 web\n' "$1" >&2; exit 2 ;; esac
cd "$server_root/.."

kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
}

daily_project=$(sh "$server_root/deploy/project-name.sh")
model_settings=$(sh "$server_root/tests/integration/daily_model_provider.sh" "$daily_project")
daily_provider() { printf '%s\n' "$model_settings"; }

export APP_PROJECT="skynet-test-live-$(date +%s)-$$"
export CORE_NAMESPACE="${APP_PROJECT}-core"
export APPS_NAMESPACE="${APP_PROJECT}-apps"
export REGISTRY="${REGISTRY:-registry.skynet-registry.svc:15000}"
export LOCAL_REGISTRY_PUSH="${LOCAL_REGISTRY_PUSH:-127.0.0.1:15000}"
export AGENT_PUSH_IMAGE="${LOCAL_REGISTRY_PUSH}/${APP_PROJECT}-agent:test"
agent_ref="${REGISTRY}/${APP_PROJECT}-agent:test"

run_in_dev_image() { sh "$server_root/tests/integration/run_in_dev_image.sh" "$@"; }
probe() { run_in_dev_image integration/run_probe.sh "$@"; }

make -C "$server_root" dev-image

evidence=$(mktemp -d)
startup_log="$evidence/startup.log"
exec 3>&1 4>&2 >"$evidence/scenario.log" 2>&1

check_evidence() {
    if kctl get ns "$CORE_NAMESPACE" >/dev/null 2>&1; then
        for pod in $(kctl -n "$CORE_NAMESPACE" get pods -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true); do
            kctl -n "$CORE_NAMESPACE" logs "$pod" --all-containers >"$evidence/core-${pod}.log" 2>&1 || true
        done
    fi
    if kctl get ns "$APPS_NAMESPACE" >/dev/null 2>&1; then
        for pod in $(kctl -n "$APPS_NAMESPACE" get pods -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true); do
            kctl -n "$APPS_NAMESPACE" logs "$pod" --all-containers >"$evidence/apps-${pod}.log" 2>&1 || true
        done
    fi
    set -- --mount "type=bind,src=$evidence,dst=/evidence,readonly"
    if [ "$scenario" = web ] && [ -d "$PWD/client/test-artifacts/web" ]; then
        set -- "$@" --mount "type=bind,src=$PWD/client/test-artifacts/web,dst=/web,readonly"
    fi
    leaked=$(daily_provider | docker run -i --rm --network none "$@" skynet-agent-server-dev:local sh -eu -c '
        key=$(jq -er ".api_key | select(length > 0)")
        set -- /evidence
        if [ -d /web ]; then set -- "$@" /web; fi
        printf "%s\n" "$key" | grep -arlF -f - "$@" || test "$?" = 1') || return 1
    test -n "$leaked" || return 0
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
        if [ "$result" -ne 0 ]; then
            tail -40 "$evidence/core-"*.log "$evidence/apps-"*.log >&2 2>/dev/null || true
        fi
    else
        echo '密钥检查未通过，已停止输出测试日志' >&2
        result=1
    fi
    sh "$server_root/tests/integration/clean_test_projects.sh" "$APP_PROJECT" >/dev/null 2>&1 || cleanup_failed=1
    rm -rf "$evidence"
    if [ "$result" -eq 0 ]; then result=$cleanup_failed; fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ports=$(probe allocate_ports | grep -Ex '[0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9]+')
set -- $ports
export GATEWAY_PORT=$1
export WEB_CLIENT_PORT=$5

if ! "$server_root/start.sh" >"$startup_log" 2>&1; then
    cat "$startup_log" >&2
    exit 1
fi

agent_request=$("$server_root/app_center/appctl" submit --app-id agent --name Agent --image "$agent_ref")
export AGENT_TEST_REQUEST_ID="$agent_request"
export AGENT_WS_URL="ws://127.0.0.1:${GATEWAY_PORT}/agent"
AGENT_TEST_BOOTSTRAP_KEY=$(kctl -n "$CORE_NAMESPACE" logs deploy/gateway | sed -n 's/.*首次超管注册 key=\([0-9a-f]*\).*/\1/p' | tail -n 1)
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
    kctl -n "$APPS_NAMESPACE" logs --tail=-1 -l skynet.io/role=app,skynet.io/app=agent >"$evidence/llm.log" 2>&1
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

# DNS 失败验收：将模型地址设为无效域名（带临时 API Key），确认快速失败且日志为 llm_http_request_failed 而非 llm_timeout，再恢复配置。
if ! probe agent_gateway_probe dns_failure >"$evidence/dns_failure.log" 2>&1; then cat "$evidence/dns_failure.log"; exit 1; fi
cat "$evidence/dns_failure.log"
dns_run=$(sed -n 's/.*DNS 失败验证通过 run=\(run-[a-zA-Z0-9-]*\).*/\1/p' "$evidence/dns_failure.log" | tail -n 1)
test -n "$dns_run" || { echo 'DNS 失败验证未返回 run_id' >&2; exit 1; }
kctl -n "$APPS_NAMESPACE" logs --tail=-1 -l skynet.io/role=app,skynet.io/app=agent >"$evidence/dns_agent.log" 2>&1
grep -F "run=${dns_run} stage=request_model reason=llm_http_request_failed" "$evidence/dns_agent.log" >/dev/null || {
    echo "DNS 失败日志缺少预期 stage=request_model reason=llm_http_request_failed (run=${dns_run})" >&2
    grep -F "run=${dns_run}" "$evidence/dns_agent.log" >&2 || true
    exit 1
}
if grep -F "run=${dns_run}" "$evidence/dns_agent.log" | grep -F "reason=llm_timeout" >/dev/null; then
    echo "DNS 失败不应记录为 llm_timeout (run=${dns_run})" >&2
    exit 1
fi
daily_provider | probe agent_gateway_probe configure_models

probe agent_gateway_probe live

# 优雅停服验收：按 agent → sandbox-manager → gateway → app-center 顺序逐个删除 Pod，
# 删除前挂后台日志流，校验在宽限期内退出、日志包含「清理完成 succeeded=true」且新 Pod 与整条链路恢复就绪。
graceful_stop_pod() {
    comp=$1
    ns=$2
    selector=$3
    old_pod=$(kctl -n "$ns" get pods -l "$selector" -o jsonpath='{.items[0].metadata.name}')
    test -n "$old_pod" || { echo "找不到待停服的 ${comp} Pod (ns=${ns} selector=${selector})" >&2; exit 1; }
    grace=$(kctl -n "$ns" get pod "$old_pod" -o jsonpath='{.spec.terminationGracePeriodSeconds}')
    grace=${grace:-30}
    stop_log="$evidence/stop-${comp}.log"
    : >"$stop_log"
    kctl -n "$ns" logs -f "$old_pod" >"$stop_log" 2>&1 &
    log_pid=$!
    attach_attempt=0
    until [ -s "$stop_log" ] || [ "$attach_attempt" -ge 25 ]; do
        attach_attempt=$((attach_attempt + 1))
        sleep 0.2
    done
    started=$(date +%s)
    delete_ok=1
    kctl -n "$ns" delete pod "$old_pod" --wait=true --timeout=$((grace + 5))s >/dev/null || delete_ok=0
    ended=$(date +%s)
    elapsed=$((ended - started))
    wait_log=0
    while kill -0 "$log_pid" 2>/dev/null && [ "$wait_log" -lt 25 ]; do
        wait_log=$((wait_log + 1))
        sleep 0.2
    done
    if kill -0 "$log_pid" 2>/dev/null; then
        kill "$log_pid" 2>/dev/null || true
    fi
    wait "$log_pid" 2>/dev/null || true
    if [ "$delete_ok" -ne 1 ]; then
        echo "${comp} Pod (${old_pod}) 删除超时或失败 (耗时 ${elapsed}s)" >&2
        tail -40 "$stop_log" >&2 || true
        exit 1
    fi
    if [ "$elapsed" -ge "$grace" ]; then
        echo "${comp} Pod (${old_pod}) 优雅停服耗时 ${elapsed}s >= 宽限期 ${grace}s" >&2
        tail -40 "$stop_log" >&2 || true
        exit 1
    fi
    if ! grep -F "清理完成 succeeded=true" "$stop_log" >/dev/null; then
        echo "${comp} Pod (${old_pod}) 停服日志缺少「清理完成 succeeded=true」" >&2
        tail -40 "$stop_log" >&2 || true
        exit 1
    fi
    wait_attempt=0
    while true; do
        new_pod=$(kctl -n "$ns" get pods -l "$selector" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
        ready_status=$(kctl -n "$ns" get pods -l "$selector" \
            -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
        if [ -n "$new_pod" ] && [ "$new_pod" != "$old_pod" ] && [ "$ready_status" = "True" ]; then
            break
        fi
        wait_attempt=$((wait_attempt + 1))
        [ "$wait_attempt" -lt 180 ] || { echo "等待重建的 ${comp} Pod 就绪超时" >&2; exit 1; }
        sleep 0.5
    done
    probe_attempt=0
    until probe agent_gateway_probe ready >/dev/null 2>&1; do
        probe_attempt=$((probe_attempt + 1))
        [ "$probe_attempt" -lt 180 ] || { echo "删除 ${comp} Pod 后业务链路未恢复就绪" >&2; exit 1; }
        sleep 0.5
    done
    printf '优雅停服验证通过: %s (%s) 耗时 %ds\n' "$comp" "$old_pod" "$elapsed"
}

graceful_stop_pod agent "$APPS_NAMESPACE" "skynet.io/role=app,skynet.io/app=agent"
graceful_stop_pod sandbox-manager "$CORE_NAMESPACE" "skynet.io/component=sandbox-manager"
graceful_stop_pod gateway "$CORE_NAMESPACE" "skynet.io/component=gateway"
graceful_stop_pod app-center "$CORE_NAMESPACE" "skynet.io/component=app-center"
