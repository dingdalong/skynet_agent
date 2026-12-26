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

exec node deploy/setup-ui/server.mjs "$@"
