#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."

image=${1:?请提供客户端开发镜像}
repository=$(pwd -P)
socket=/var/run/docker.sock
socket_mount="type=bind,src=$socket,dst=$socket"
# 由 Docker 引擎那边读取组号，兼容 Linux 和 Mac 的 Docker VM。
socket_gid=$(docker run --rm --network none --mount "$socket_mount,readonly" "$image" stat -c %g "$socket")
runner="skynet-e2e-runner-$(date +%s)-$$"
exec docker run --name "$runner" -e "SKYNET_E2E_RUNNER=$runner" --rm --init --network host \
    --user "$(id -u):$(id -g)" --group-add "$socket_gid" \
    -e HOME=/tmp -e "SKYNET_E2E_REPOSITORY=$repository" \
    --mount "$socket_mount" \
    --mount "type=bind,src=$repository,dst=$repository,readonly" \
    "$image" node /opt/skynet/client/tooling/docker-apps-e2e.mjs
