#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
APP_PROJECT=$(docker compose config | sed -n '/^name: /{s/^name: //;s/^"//;s/"$//;p;}')
case "$APP_PROJECT" in ''|*[!a-z0-9_-]*) echo '无法读取 Compose 项目名' >&2; exit 1 ;; esac
export APP_PROJECT
# 项目容器复用此镜像。镜像本身不能带有 Compose 的服务标签。
# 审批和交付探针按镜像 ID 比对。构建证明带有构建时间，同样的输入也会得到新 ID，因此关闭。
docker build --provenance=false -f server/Dockerfile --target agent -t "${AGENT_BUILD_IMAGE:-skynet-agent-app:local}" .
exec docker compose -p "$APP_PROJECT-app-agent" -f server/deploy/agent/compose.yaml --profile browser build project-executor browser
