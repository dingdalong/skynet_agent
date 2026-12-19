#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

project=$(sh server/deploy/project-name.sh)
core_ns="${CORE_NAMESPACE:-${project}-core}"
apps_ns="${APPS_NAMESPACE:-${project}-apps}"

kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
}

usage() {
    echo '用法: control.sh status|stop|force-stop|hotfix <gateway|app-center|app-builder|sandbox-manager|应用ID> <源码文件>...' >&2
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

wait_ns_pods_zero() {
    target_ns=$1
    attempt=0
    while [ "$attempt" -lt 90 ]; do
        count=$(kctl -n "$target_ns" get pods --no-headers 2>/dev/null | wc -l | tr -d ' ')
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
            # 停服顺序：先停入口和沙盒/应用控制面（SIGTERM 由底座入口脚本翻译为 skynet-stop 优雅排空），最后停 MongoDB。
            for dep in local-entry web-client app-builder app-center sandbox-manager gateway; do
                if kctl -n "$core_ns" get "deployment/$dep" >/dev/null 2>&1; then
                    kctl -n "$core_ns" scale "deployment/$dep" --replicas=0 >/dev/null
                fi
            done
            if kctl get ns "$apps_ns" >/dev/null 2>&1; then
                for dep in $(kctl -n "$apps_ns" get deploy -o name 2>/dev/null || true); do
                    kctl -n "$apps_ns" scale "$dep" --replicas=0 >/dev/null 2>&1 || true
                done
                kctl -n "$apps_ns" delete pods -l skynet.io/role=sandbox --grace-period=2 --ignore-not-found >/dev/null 2>&1 || true
            fi
            if kctl -n "$core_ns" get statefulset/mongodb >/dev/null 2>&1; then
                kctl -n "$core_ns" scale statefulset/mongodb --replicas=0 >/dev/null
            fi
            wait_ns_pods_zero "$core_ns" || { echo "等待 $core_ns Pod 停止超时" >&2; exit 1; }
            if kctl get ns "$apps_ns" >/dev/null 2>&1; then
                wait_ns_pods_zero "$apps_ns" || true
            fi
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
            kctl -n "$core_ns" scale statefulset/mongodb --replicas=0 >/dev/null 2>&1 || true
            kctl -n "$core_ns" delete pods --all --grace-period=0 --force --ignore-not-found >/dev/null 2>&1 || true
        fi
        ;;
    hotfix) shift; hotfix "$@" ;;
    *) usage ;;
esac
