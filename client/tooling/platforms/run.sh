#!/bin/sh
set -eu
action=$1
platform=$2
cd "$(dirname "$0")/../../.."
if [ "$platform" = web ]; then
    if [ "$action" = check ]; then action=test; fi
    exec sh client/tooling/web.sh "$action"
fi
export DEVELOPER_DIR="${XCODE_DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
case "$action" in
    install) (cd client && "${PNPM:-pnpm}" install --frozen-lockfile) ;;
    build|dev|test|archive|check) sh client/tooling/export-assets.sh ;;
    *) echo "未知平台操作：$action" >&2; exit 2 ;;
esac
if [ "$action" = check ]; then action=test; fi
exec node client/tooling/build.mjs "$action" --platform "$platform"
