#!/bin/sh
# 输出仓库根目录 Compose 项目名。Compose 输出的顶级 name 已包含 .env、环境变量覆盖和规范化。
set -eu
cd "$(dirname "$0")/../.."
project=$(docker compose config | sed -n '/^name: /{s/^name: //;s/^"//;s/"$//;p;}')
case "$project" in ''|*[!a-z0-9_-]*) echo '无法读取 Compose 项目名' >&2; exit 1 ;; esac
printf '%s\n' "$project"
