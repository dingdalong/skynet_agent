#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. server/deploy/deploy-env.sh
skynet_load_deploy_env
. server/deploy/deploy-lock.sh
. server/deploy/deploy-target.sh

project="$SKYNET_PROJECT"
core_ns="$SKYNET_CORE_NAMESPACE"
apps_ns="$SKYNET_APPS_NAMESPACE"

control_action="${1:-status}"
case "$control_action" in
    stop|force-stop|hotfix)
        unset SKYNET_DEPLOY_LOCK_TOKEN
        SKYNET_LOCK_OWNED=0
        cleanup_control_lock() {
            _rc=$?
            trap - EXIT
            if ! skynet_deploy_lock_release; then
                [ "$_rc" -eq 0 ] && _rc=1
            fi
            exit "$_rc"
        }
        trap cleanup_control_lock EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        skynet_deploy_lock_acquire "$project" "control.sh:${control_action}" "$core_ns" "$apps_ns" "${KUBE_CONTEXT:-}" "$SKYNET_WEB_CLIENT_PORT"
        ;;
esac

skynet_target_resolve "${KUBE_CONTEXT:-}" "${SKYNET_BOUND_CLUSTER_UID:-}"
skynet_target_check_namespaces "$project" "$core_ns" "$apps_ns"

kctl() {
    kubectl --context "$SKYNET_RESOLVED_CONTEXT" "$@"
}

usage() {
    echo '用法: control.sh status|stop|force-stop|hotfix <gateway|app-center|sandbox-manager|平台应用ID> <源码文件>...' >&2
    exit 1
}

hotfix_path() {
    file=${1#./}
    case "$file" in
        *..*) ;;
        server/skynet_base/src/*.lua|server/platform_sdk/src/*.lua)
            relative="../${file#server/}"
            destination="${workdir%/*}/${file#server/}"
            return ;;
        "server/$node/src/"*.lua)
            relative=${file#server/"$node"/}
            destination="$workdir/$relative"
            return ;;
    esac
    echo "只能热修 server/skynet_base/src、server/platform_sdk/src 或 server/$node/src 下的 Lua 文件: $1" >&2
    exit 1
}

find_running_pod() {
    target=$1
    case "$target" in
        gateway|app-center|app-builder|sandbox-manager)
            ns="$core_ns"
            selector="skynet.io/component=${target}"
            ;;
        *)
            ns="$apps_ns"
            selector="skynet.io/role=app,skynet.io/app=${target}"
            ;;
    esac
    pod=$(kctl -n "$ns" get pods -l "$selector" --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || :)
    [ -n "$pod" ] || { echo "$target 没有在运行" >&2; exit 1; }
}

copy_hotfix_files() {
    direction=$1
    shift
    index=0
    for source in "$@"; do
        hotfix_path "$source"
        index=$((index + 1))
        case "$direction" in
            to-backup)
                kctl -n "$ns" cp "${pod}:${destination}" "$backup/$index" >/dev/null
                ;;
            from-source)
                cp "$file" "$backup/source-$index"
                chmod 0644 "$backup/source-$index"
                kctl -n "$ns" cp "$backup/source-$index" "${pod}:${destination}" >/dev/null
                ;;
            from-backup)
                chmod 0644 "$backup/$index"
                kctl -n "$ns" cp "$backup/$index" "${pod}:${destination}" >/dev/null
                ;;
        esac
    done
}

send_hotfix_request() {
    sequence=$((${sequence:-0} + 1))
    token="$(date +%s)-$$-$sequence"
    if ! result=$(printf '%s%s\n' "$token" "$request" | kctl -n "$ns" exec -i "$pod" -- sh -eu -c '
        token=$1
        dir=${NODE_CONTROL_DIR:-/tmp}
        rm -f "$dir/skynet-hotfix-result"
        cat >"$dir/skynet-hotfix.tmp"
        mv "$dir/skynet-hotfix.tmp" "$dir/skynet-hotfix"
        attempt=0
        while :; do
            if [ -f "$dir/skynet-hotfix-result" ]; then
                body=$(cat "$dir/skynet-hotfix-result" 2>/dev/null || :)
                if [ "$(printf "%s\n" "$body" | sed -n 1p)" = "$token" ]; then
                    printf "%s\n" "$body"
                    rm -f "$dir/skynet-hotfix-result"
                    exit 0
                fi
            fi
            attempt=$((attempt + 1))
            [ "$attempt" -lt 100 ] || exit 1
            sleep 0.2
        done
    ' sh "$token"); then
        echo "等待 $target 热修结果超时，请查看节点日志确认各服务和容器内源码的状态" >&2
        exit 1
    fi
    status=$(printf '%s\n' "$result" | sed -n 2p)
    summary=$(printf '%s\n' "$result" | sed 1,2d)
}

hotfix() {
    [ "$#" -ge 2 ] || usage
    target=$1
    shift
    find_running_pod "$target"
    workdir=$(kctl -n "$ns" exec "$pod" -- pwd)
    node=${workdir##*/}
    request=
    for source in "$@"; do
        hotfix_path "$source"
        [ -f "$file" ] || { echo "文件不存在: $file" >&2; exit 1; }
        kctl -n "$ns" exec "$pod" -- test -f "$destination" || { echo "$target 中没有 $relative，新增文件需重启生效" >&2; exit 1; }
        request="$request
$relative"
    done
    backup=$(mktemp -d)
    trap 'rm -rf "$backup"' EXIT
    copy_hotfix_files to-backup "$@"
    copy_hotfix_files from-source "$@"
    send_hotfix_request
    printf '%s\n' "$summary"
    [ "$status" = ok ] && return 0
    copy_hotfix_files from-backup "$@"
    if [ "$status" = rejected ]; then
        echo "已恢复 $target 中的原文件" >&2
        return 1
    fi
    echo "已恢复 $target 中的原文件，重新热修以回滚已更新的服务" >&2
    send_hotfix_request
    printf '%s\n' "$summary"
    [ "$status" = ok ] || echo "回滚未完成，请查看节点日志，必要时重启 $target" >&2
    return 1
}

wait_pods_zero() {
    target_ns=$1
    selector=$2
    timeout_sec=${3:-60}
    max_attempts=$((timeout_sec * 2))
    attempt=0
    while [ "$attempt" -lt "$max_attempts" ]; do
        if [ -n "$selector" ]; then
            count=$(kctl -n "$target_ns" get pods -l "$selector" --no-headers 2>/dev/null | wc -l | tr -d ' ')
        else
            count=$(kctl -n "$target_ns" get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')
        fi
        [ "$count" -eq 0 ] && return 0
        attempt=$((attempt + 1))
        sleep 0.5
    done
    return 1
}

case "${1:-status}" in
    status)
        echo "=== Core Namespace: $core_ns ==="
        kctl -n "$core_ns" get pods,svc,deploy,sts 2>/dev/null || true
        echo "=== Apps Namespace: $apps_ns ==="
        kctl -n "$apps_ns" get pods,svc,deploy,pvc 2>/dev/null || true
        ;;
    stop)
        if kctl get ns "$core_ns" >/dev/null 2>&1; then
            # ① 先停入口、构建器、沙盒管理器与 App Center，让 App Center 在 Gateway/MongoDB 在线窗口内尽量排空应用（最多等 100s）。
            for dep in local-entry web-client app-builder sandbox-manager app-center; do
                if kctl -n "$core_ns" get "deployment/$dep" >/dev/null 2>&1; then
                    kctl -n "$core_ns" scale "deployment/$dep" --replicas=0 >/dev/null
                fi
            done
            if ! wait_pods_zero "$core_ns" "skynet.io/component=app-center" 100; then
                echo "警告：等待 app-center 退出超时（100s），继续执行兜底停服" >&2
            fi
            # ② 兜底缩容应用命名空间残留 Deployment 并清理残留沙盒 Pod（最多等 60s，超时告警后继续）。
            if kctl get ns "$apps_ns" >/dev/null 2>&1; then
                for dep in $(kctl -n "$apps_ns" get deploy -o name 2>/dev/null || true); do
                    kctl -n "$apps_ns" scale "$dep" --replicas=0 >/dev/null 2>&1 || true
                done
                kctl -n "$apps_ns" delete pods -l skynet.io/role=sandbox --grace-period=2 --ignore-not-found >/dev/null 2>&1 || true
                if ! wait_pods_zero "$apps_ns" "" 60; then
                    echo "警告：等待 $apps_ns 残留 Pod 退出超时（60s），继续停服" >&2
                fi
            fi
            # ③ 缩容 Gateway 并等待退出，刷回在线持久化会话（最多等 60s，超时告警后继续，避免留下 MongoDB 未停）。
            if kctl -n "$core_ns" get deployment/gateway >/dev/null 2>&1; then
                kctl -n "$core_ns" scale deployment/gateway --replicas=0 >/dev/null
                if ! wait_pods_zero "$core_ns" "skynet.io/component=gateway" 60; then
                    echo "警告：等待 gateway 退出超时（60s），继续停止 MongoDB" >&2
                fi
            fi
            # ④ 最后缩容内置 Gitea 与 MongoDB（若存在）并等待核心命名空间全部 Pod 归零（超时 60s 报错退出）。
            for sts in gitea mongodb; do
                if kctl -n "$core_ns" get "statefulset/${sts}" >/dev/null 2>&1; then
                    kctl -n "$core_ns" scale "statefulset/${sts}" --replicas=0 >/dev/null
                fi
            done
            wait_pods_zero "$core_ns" "" 60 || { echo "等待 $core_ns Pod 停止超时" >&2; exit 1; }
        fi
        ;;
    force-stop)
        if kctl get ns "$apps_ns" >/dev/null 2>&1; then
            for dep in $(kctl -n "$apps_ns" get deploy -o name 2>/dev/null || true); do
                kctl -n "$apps_ns" scale "$dep" --replicas=0 >/dev/null 2>&1 || true
            done
            kctl -n "$apps_ns" delete pods --all --grace-period=0 --force --ignore-not-found >/dev/null 2>&1 || true
        fi
        if kctl get ns "$core_ns" >/dev/null 2>&1; then
            for dep in $(kctl -n "$core_ns" get deploy -o name 2>/dev/null || true); do
                kctl -n "$core_ns" scale "$dep" --replicas=0 >/dev/null 2>&1 || true
            done
            for sts in gitea mongodb; do
                kctl -n "$core_ns" scale "statefulset/${sts}" --replicas=0 >/dev/null 2>&1 || true
            done
            kctl -n "$core_ns" delete pods --all --grace-period=0 --force --ignore-not-found >/dev/null 2>&1 || true
        fi
        ;;
    hotfix) shift; hotfix "$@" ;;
    *) usage ;;
esac
