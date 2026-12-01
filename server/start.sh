#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
compose() { docker compose --env-file "${SKYNET_ENV_FILE:-server/.env}" "$@"; }
compose up -d --wait mongodb
./server/deploy/build-agent.sh
compose up --build -d --wait gateway
# Web 单独启动：镜像或端口出错时，原生客户端使用的 Gateway 已经可用。
if ! compose up --build -d --wait web-client; then
    echo 'Web 客户端启动失败；Gateway 已运行，可用 compose logs web-client 排查' >&2
    exit 1
fi
