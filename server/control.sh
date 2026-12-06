#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
compose() { docker compose "$@"; }
project=$(sh server/deploy/compose-project.sh)
apps() { docker ps "$@" --filter "label=io.skynet.project=$project"; }
agent_stack() { APP_PROJECT="$project" docker compose -p "$project-app-agent" -f server/agent/deploy/compose.yaml "$@"; }
usage() { echo '用法: control.sh status|stop|force-stop|hotfix <gateway|app-center|应用ID> <源码文件>...' >&2; exit 1; }
# 把仓库内的源码路径换成节点工作目录的相对路径和容器内的绝对路径。
hotfix_path() {
    file=${1#./}
    case "$file" in
        *..*) ;;
        server/server_template/src/*.lua)
            relative="../${file#server/}"
            destination="${workdir%/*}/${file#server/}"
            return ;;
        "server/$node/src/"*.lua)
            relative=${file#server/"$node"/}
            destination="$workdir/$relative"
            return ;;
    esac
    echo "只能热修 server/server_template/src 或 server/$node/src 下的 Lua 文件: $1" >&2
    exit 1
}
hotfix() {
    [ "$#" -ge 2 ] || usage
    target=$1
    shift
    case "$target" in
        gateway|app-center) id=$(compose ps -q "$target") ;;
        *) id=$(docker inspect -f '{{if .State.Running}}{{.Id}}{{end}}' "$project-app-$target" 2>/dev/null || :) ;;
    esac
    [ -n "$id" ] || { echo "$target 没有在运行" >&2; exit 1; }
    workdir=$(docker inspect -f '{{.Config.WorkingDir}}' "$id")
    node=${workdir##*/}
    request=
    # 先校验全部文件再拷贝，避免只拷入一部分。
    for source in "$@"; do
        hotfix_path "$source"
        [ -f "$file" ] || { echo "文件不存在: $file" >&2; exit 1; }
        docker exec "$id" test -f "$destination" || { echo "$target 中没有 $relative，新增文件需重启生效" >&2; exit 1; }
        request="$request
$relative"
    done
    # 备份容器内的原文件：热修未生效时恢复，避免坏文件留到下次重启才被加载。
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
copy_hotfix_files() {
    direction=$1
    shift
    index=0
    for source in "$@"; do
        hotfix_path "$source"
        index=$((index + 1))
        # docker cp 保留宿主的属主和权限位，应用容器去掉了全部权限，容器内无法再改。
        # 先在宿主改成所有用户可读，非 root 运行的节点也能加载。
        case "$direction" in
            to-backup) docker cp "$id:$destination" "$backup/$index" ;;
            from-source)
                cp "$file" "$backup/source-$index"
                chmod 0644 "$backup/source-$index"
                docker cp "$backup/source-$index" "$id:$destination" ;;
            from-backup)
                chmod 0644 "$backup/$index"
                docker cp "$backup/$index" "$id:$destination" ;;
        esac
    done
}
# 写入请求文件并在容器内单次轮询等待节点写回结果，结果依次是请求编号、状态和说明。
send_hotfix_request() {
    sequence=$((${sequence:-0} + 1))
    token="$(date +%s)-$$-$sequence"
    if ! result=$(printf '%s%s\n' "$token" "$request" | docker exec -i "$id" sh -eu -c '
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
case "${1:-status}" in
    status) compose ps -a; apps -a; agent_stack ps -a project-executor ;;
    stop)
        for node in app-center gateway; do
            id=$(compose ps -q "$node")
            [ -n "$id" ] || continue
            compose exec -T "$node" sh -c 'touch "${NODE_CONTROL_DIR:-/tmp}/skynet-stop"'
            result=$(docker wait "$id")
            [ "$result" = 0 ] || { echo "$node 清理失败，退出码 $result" >&2; exit 1; }
        done
        agent_stack stop
        compose down
        ;;
    force-stop)
        compose kill app-center
        for id in $(apps -q); do docker kill "$id"; done
        agent_stack stop
        compose down
        ;;
    hotfix) shift; hotfix "$@" ;;
    *) usage ;;
esac
