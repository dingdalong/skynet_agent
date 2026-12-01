#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."

missing=0
for source in \
    server/3rd/skynet/skynet-src/skynet_start.c \
    server/3rd/skynet/3rd/jemalloc/configure.ac \
    server/3rd/lua-openai/openai.lua \
    server/3rd/lua-cjson/lua_cjson.c \
    server/3rd/tableshape/tableshape/init.lua \
    server/3rd/lua-protobuf/pb.c \
    server/3rd/lfs/src/lfs.c \
    server/3rd/luaposix/ext/posix/unistd.c
do
    if [ ! -f "$source" ]; then
        printf '缺少子模块源码：%s\n' "$source" >&2
        missing=1
    fi
done
if [ "$missing" -ne 0 ]; then
    printf '%s\n' '请补齐子模块，或在仓库根目录运行 git submodule update --init --recursive。' >&2
    exit 1
fi
