#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
compose() { docker compose "$@"; }
compose up -d --wait mongodb
# Agent 沙盒镜像按 App Center 实际使用的项目名打标签并同步写入 deploy.json；私有数据卷由 App Center 按 deploy.json 自动创建。
project=$(sh server/deploy/compose-project.sh)
make -C server/agent APP_PROJECT="$project" build
compose up --build -d --wait gateway sandbox-manager
# Web 单独启动：镜像或端口出错时，原生客户端使用的 Gateway 已经可用。
if ! compose up --build -d --wait web-client; then
    echo 'Web 客户端启动失败；Gateway 已运行，可用 compose logs web-client 排查' >&2
    exit 1
fi
