#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

if ! command -v node >/dev/null 2>&1; then
    echo "缺少 node（需要 Node.js >= 18）" >&2
    exit 1
fi
if ! command -v kubectl >/dev/null 2>&1; then
    echo "缺少 kubectl，请先安装并配置集群 kubeconfig" >&2
    exit 1
fi

if [ -n "${SETUP_UI_PORT:-}" ]; then
    echo "SETUP_UI_PORT 已移除；安装向导直接监听 Web 入口端口（默认 18788），如需自定义请使用 WEB_CLIENT_PORT=<端口> ./server/setup-ui.sh" >&2
    exit 2
fi

# 在子 shell 中复用共享配置解析器做预检（校验部署文件格式、重复键、三端口与目标项目），
# 保持原始进程环境变量纯净，让向导精确区分“显式环境变量”与“部署文件项”。
(
    . server/deploy/deploy-env.sh
    skynet_load_deploy_env
)

exec node deploy/setup-ui/server.mjs "$@"
