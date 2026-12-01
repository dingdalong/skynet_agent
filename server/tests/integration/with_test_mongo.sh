#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."

# 由宿主 Docker 解析 Compose 的相对挂载路径，测试容器不需要 Docker socket。
random_hex() {
    od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'
}
project="skynet-test-mongo-$(random_hex 8)"
export MONGO_HOST=127.0.0.1 MONGO_PORT=0
MONGO_ROOT_PASSWORD=$(random_hex 24)
export MONGO_ROOT_PASSWORD
compose() { docker compose --env-file /dev/null -p "$project" "$@"; }

cleanup() {
    result=$?
    trap - EXIT
    if [ "$result" -ne 0 ]; then compose logs --tail 20 mongodb >&2 || :; fi
    compose down --volumes || { [ "$result" -ne 0 ] || result=1; }
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

compose up -d --wait mongodb
address=$(compose port mongodb 27017)
MONGO_PORT=${address##*:}
case "$MONGO_PORT" in ''|0|*[!0-9]*) echo "未取得测试 MongoDB 端口" >&2; exit 1 ;; esac
"$@"
