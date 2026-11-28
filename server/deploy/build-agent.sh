#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
env_file=${SKYNET_ENV_FILE:-server/.env}
if [ -z "${SKYNET_ENV_FILE:-}" ] && [ ! -f "$env_file" ]; then env_file=/dev/null; fi
APP_PROJECT=$(docker compose --env-file "$env_file" config | sed -n '/^name: /{s/^name: //;s/^"//;s/"$//;p;}')
case "$APP_PROJECT" in ''|*[!a-z0-9_-]*) echo '无法读取 Compose 项目名' >&2; exit 1 ;; esac
export APP_PROJECT
# 项目容器复用此镜像。镜像本身不能带有 Compose 的服务标签。
docker build -f server/Dockerfile --target agent -t "${AGENT_BUILD_IMAGE:-skynet-agent-app:local}" .
exec docker compose --env-file "$env_file" -p "$APP_PROJECT-app-agent" -f server/deploy/agent/compose.yaml build project-executor
