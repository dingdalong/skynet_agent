#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
compose() { docker compose "$@"; }
project=$(sh server/deploy/compose-project.sh)
apps() { docker ps "$@" --filter "label=io.skynet.project=$project"; }
agent_stack() { APP_PROJECT="$project" docker compose -p "$project-app-agent" -f server/agent/deploy/compose.yaml "$@"; }
case "${1:-status}" in
    status) compose ps -a; apps -a; agent_stack ps -a project-executor ;;
    stop)
        for node in app-center gateway; do
            id=$(compose ps -q "$node")
            [ -n "$id" ] || continue
            compose exec -T "$node" touch /tmp/skynet-stop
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
    *) echo '用法: control.sh status|stop|force-stop' >&2; exit 1 ;;
esac
