#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."

mkdir -p client/dist
output=$(mktemp -d client/dist/.assets.XXXXXX)
trap 'rm -rf "$output"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 本地 exporter 会尝试保留镜像里的 UID/GID，改由宿主解包并保留权限位。
archive="$output/assets.tar"
case "${1:-assets}" in
    assets) target=assets ;;
    web) target=web-assets ;;
    *) echo '未知资产目标' >&2; exit 2 ;;
esac
sh deploy/docker-build.sh -f client/Dockerfile --target "$target" --output "type=tar,dest=$archive" .
tar -xpf "$archive" --no-same-owner -C "$output"
if [ "$target" = web-assets ]; then
    test -f "$output/web/host-version.json"
    test -f "$output/web/workspace.wasm"
    rm -rf client/dist/web
    mv "$output/web" client/dist/web
    exit 0
fi
test -f "$output/workspace/index.html"
test -f "$output/builtins/gateway.js"
for app in settings app-center agent; do
    test -f "$output/builtins/$app.skapp/manifest.json"
done
for folder in workspace builtins; do
    rm -rf "client/dist/$folder"
    mv "$output/$folder" "client/dist/$folder"
done
