#!/bin/sh
set -eu

action=$1
case "$2" in
    Darwin) host=darwin ;;
    Linux) host=linux ;;
    CYGWIN*|MINGW*|MSYS*) host=win32 ;;
    *) host=$2 ;;
esac
platform=$3
origin=$4
registry="$(dirname "$0")/targets.txt"

fail() { printf '%s\n' "$*" >&2; exit 2; }

if [ "$origin" = undefined ]; then
    platform=$(awk -F '|' -v host="$host" '$5 == host { print $1; exit }' "$registry")
fi
target=$(awk -F '|' -v platform="$platform" '$1 == platform { print; exit }' "$registry")
[ -n "$target" ] || fail "未知平台 ${platform:-$host}；可查询 make client-platforms"
IFS='|' read -r name status required renderer preference detail <<EOF_TARGET
$target
EOF_TARGET
if [ "$status" != supported ]; then
    fail "$name 尚不可构建：$detail"
fi
[ -z "$required" ] || [ "$required" = "$host" ] || fail "$name 需要 $required 构建环境，当前为 $host"
case "$action/$name" in
    archive/ios|test-app/macos|live/macos|live/web) ;;
    live/*) fail 'test-live 仅支持 macos 与 web' ;;
    archive/*) fail '归档入口仅支持 iOS，请指定 PLATFORM=ios' ;;
    test-app/*) fail '固定的 skynet agent test.app 仅支持 macOS' ;;
esac
printf '%s\n' "$name"
