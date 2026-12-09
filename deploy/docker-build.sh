#!/bin/sh
set -eu

# 仓库根薄包装：追加本平台集群内镜像仓库免代理地址，再转发给 skynet_base 统一构建脚本。
repo_root=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
base_script="${repo_root}/server/skynet_base/deploy/docker-build.sh"

if [ ! -f "$base_script" ]; then
    printf '缺少底座构建脚本：%s\n' "$base_script" >&2
    printf '%s\n' '请先在仓库根目录执行：git submodule update --init --recursive' >&2
    exit 1
fi

if [ -n "${BUILD_EXTRA_NO_PROXY:-}" ]; then
    BUILD_EXTRA_NO_PROXY="registry.skynet-registry.svc,${BUILD_EXTRA_NO_PROXY}"
else
    BUILD_EXTRA_NO_PROXY="registry.skynet-registry.svc"
fi
export BUILD_EXTRA_NO_PROXY

exec sh "$base_script" "$@"
