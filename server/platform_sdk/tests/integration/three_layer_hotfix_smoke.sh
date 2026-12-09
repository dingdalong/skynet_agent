#!/bin/sh
set -eu

platform_dir=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
base_dir=$(CDPATH= cd -P "$platform_dir/../skynet_base" && pwd)
temp_dir=$(mktemp -d)
project="$temp_dir/server/project"
platform="$temp_dir/server/platform_sdk"
base="$temp_dir/server/skynet_base"
node_pid=
node_log="$temp_dir/node.log"
conflict_log="$temp_dir/conflict.log"
port=${THREE_LAYER_HOTFIX_PORT:-18019}

cleanup() {
    result=$?
    if [ "$result" -ne 0 ]; then
        for log in "$conflict_log" "$node_log"; do
            if [ -f "$log" ]; then cat "$log" >&2; fi
        done
    fi
    if [ -n "$node_pid" ]; then
        kill -KILL "$node_pid" 2>/dev/null || true
        wait "$node_pid" 2>/dev/null || true
    fi
    rm -rf "$temp_dir"
}
trap cleanup EXIT INT TERM

mkdir -p "$project/etc/cfg" "$project/src/service/layer_worker" "$platform" "$base" "$temp_dir/ctrl"
ln -s "$platform_dir/../../common" "$temp_dir/common"
cp -R "$platform_dir/src" "$platform/src"
for entry in etc luaclib bin deploy; do
    ln -s "$platform_dir/$entry" "$platform/$entry"
done
for entry in 3rd luaclib bin etc deploy src; do
    ln -s "$base_dir/$entry" "$base/$entry"
done

cat >"$platform/src/lualib/platform/test_tag.lua" <<'EOF'
local M = {}

function M.value()
    return "PLAT_V1"
end

return M
EOF

cat >"$project/etc/config" <<'EOF'
thread = 2
include "../../platform_sdk/etc/config.path"
EOF

cat >"$project/src/service/layer_worker/init.lua" <<'EOF'
local class = require("class")
local test_tag = require("platform.test_tag")

local Worker = class()
Worker.commands = { tag = true }

function Worker:ctor()
end

function Worker:init()
end

function Worker:tag()
    return test_tag.value()
end

return Worker
EOF

cat >"$project/etc/cfg/common.lua" <<'EOF'
return require("platform.config").defaults()
EOF

cat >"$project/etc/cfg/init.lua" <<'EOF'
return require("platform.config").load()
EOF

cat >"$project/src/main.lua" <<'EOF'
require("node").init(function(node)
    node:launch("layer_worker", 1)
end)
EOF

# 验证构建期三层模块冲突检查包含 common/enum
(cd "$project" && ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua)
mkdir -p "$project/src/lualib"
printf 'return {}\n' >"$project/src/lualib/error_code.lua"
conflict_status=0
(cd "$project" && ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua) \
    >"$conflict_log" 2>&1 || conflict_status=$?
if [ "$conflict_status" -eq 0 ]; then
    printf '%s\n' "common/enum 短名冲突时 check_modules.lua 必须报错" >&2
    exit 1
fi
grep -Fq "模块名冲突" "$conflict_log" || {
    printf '%s\n' "common/enum 冲突报错缺少「模块名冲突」关键字" >&2
    exit 1
}
rm -f "$project/src/lualib/error_code.lua"

(cd "$project" && NODE_CONTROL_DIR="$temp_dir/ctrl" SKYNET_DEBUG_CONSOLE_PORT="$port" \
    ../skynet_base/3rd/skynet/skynet etc/config) >"$node_log" 2>&1 &
node_pid=$!

attempt=0
until [ -f "$temp_dir/ctrl/skynet-ready" ]; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 100 ] || ! kill -0 "$node_pid" 2>/dev/null; then
        printf '%s\n' "三层热修测试节点未就绪" >&2
        exit 1
    fi
    sleep 0.1
done

output=$(
    cd "$platform_dir"
    THREE_LAYER_PLATFORM_ROOT="$platform" \
    THREE_LAYER_CONTROL_DIR="$temp_dir/ctrl" \
    THREE_LAYER_CONTROL_PORT="$port" \
        ../skynet_base/3rd/skynet/skynet tests/integration/three_layer_hotfix_probe.config 2>&1
) || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' "$output" | grep -q THREE_LAYER_HOTFIX_OK || {
    printf '%s\n' "$output" >&2
    exit 1
}

touch "$temp_dir/ctrl/skynet-stop"
status=0
wait "$node_pid" || status=$?
node_pid=
if [ "$status" -ne 0 ]; then
    printf '三层热修测试节点关服退出码异常: %s\n' "$status" >&2
    exit 1
fi
printf '%s\n' '三层架构热修（platform_sdk/src 模块）与 common/enum 冲突拦截测试通过'
