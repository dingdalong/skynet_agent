#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

missing=0
for source in \
    3rd/lua-openai/openai.lua \
    3rd/tableshape/tableshape/init.lua
do
    if [ ! -f "$source" ]; then
        printf '缺少子模块源码：server/agent/%s\n' "$source" >&2
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    printf '%s\n' '请补齐子模块，或在仓库根目录运行 git submodule update --init --recursive。' >&2
    exit 1
fi
