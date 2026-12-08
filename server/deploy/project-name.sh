#!/bin/sh
# 输出当前部署使用的 K8s 项目前缀（DNS 标签规范，默认 skynet-agent）。
set -eu
raw="${APP_PROJECT:-${SKYNET_PROJECT:-skynet-agent}}"
project=$(printf '%s' "$raw" | tr '_' '-')
case "$project" in
    ''|*[!a-z0-9-]*|-*|*-)
        printf '无效的 K8s 项目前缀: %s\n' "$raw" >&2
        exit 2
        ;;
esac
if [ "${#project}" -gt 40 ]; then
    printf 'K8s 项目前缀过长（上限 40 字符）: %s\n' "$project" >&2
    exit 2
fi
printf '%s\n' "$project"
