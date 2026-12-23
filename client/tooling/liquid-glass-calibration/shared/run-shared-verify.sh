#!/usr/bin/env bash
set -euo pipefail

# Clean-room reproducible Stage 3D.5 shared S1 Liquid Glass verification runner.
# Runs ONLY against formal source modules (@skynet/ui, @skynet/ui/s1, Launchers,
# AppearanceSection, app-bootstrap.ts, @skynet/app-sdk) into an isolated output directory.
#
# Usage:
#   ./run-shared-verify.sh <output_dir> [--chromium] [--toolchain] [--negative-test]

if [ $# -lt 1 ]; then
    echo "Usage: $0 <output_dir> [--chromium] [--toolchain] [--negative-test]" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CALIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CLIENT_DIR="$(cd "$CALIB_DIR/../.." && pwd)"
REPO_DIR="$(cd "$CLIENT_DIR/.." && pwd)"
OUT_DIR="$1"
shift

RUN_CHROMIUM=0
RUN_TOOLCHAIN=0
RUN_NEG_TEST=0
while [ $# -gt 0 ]; do
    case "$1" in
        --chromium)
            RUN_CHROMIUM=1
            shift
            ;;
        --toolchain)
            RUN_TOOLCHAIN=1
            shift
            ;;
        --negative-test)
            RUN_NEG_TEST=1
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

mkdir -p "$OUT_DIR/snaps"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
PORT="${SHARED_VERIFY_PORT:-18773}"

echo "[1/4] Bundling formal shared S1, app-bootstrap, and sandbox verification entries into $OUT_DIR"
cp "$SCRIPT_DIR/wk-shared.html" "$OUT_DIR/"
node -e '
const fs = require("node:fs/promises");
const path = require("node:path");
const { createRequire } = require("node:module");
const [clientDir, scriptDir, outDir] = process.argv.slice(1);
const esbuild = createRequire(path.join(clientDir, "package.json"))("esbuild");
const inlineWebpPlugin = {
    name: "inline-webp",
    setup(build) {
        build.onResolve({ filter: /\.webp\?inline$/ }, (args) => ({
            path: path.resolve(args.resolveDir, args.path.replace(/\?inline$/, "")),
            namespace: "inline-webp",
        }));
        build.onLoad({ filter: /.*/, namespace: "inline-webp" }, async (args) => {
            const buf = await fs.readFile(args.path);
            return { contents: `export default ${JSON.stringify("data:image/webp;base64," + buf.toString("base64"))};`, loader: "js" };
        });
    },
};
const alias = {
    "@skynet/contracts": path.join(clientDir, "packages/contracts/src/index.ts"),
    "@skynet/tokens": path.join(clientDir, "packages/tokens/theme.ts"),
    "@skynet/app-sdk/react": path.join(clientDir, "packages/app-sdk/src/react.tsx"),
    "@skynet/app-sdk": path.join(clientDir, "packages/app-sdk/src/index.ts"),
    "@skynet/ui/s1": path.join(clientDir, "packages/ui/src/s1.ts"),
    "@skynet/ui": path.join(clientDir, "packages/ui/src/index.ts"),
};
(async () => {
    await esbuild.build({
        entryPoints: [path.join(scriptDir, "verify-shared-glass.tsx")],
        outfile: path.join(outDir, "verify-shared-glass.bundle.js"),
        bundle: true,
        format: "iife",
        loader: { ".webp": "file", ".css": "css" },
        plugins: [inlineWebpPlugin],
        alias,
    });
    await esbuild.build({
        entryPoints: [path.join(scriptDir, "verify-web-sandbox.tsx")],
        outfile: path.join(outDir, "verify-web-sandbox.bundle.js"),
        bundle: true,
        format: "iife",
        loader: { ".webp": "file", ".css": "css" },
        plugins: [inlineWebpPlugin],
        alias,
    });
    await esbuild.build({
        entryPoints: [path.join(clientDir, "apps/host/web/app-bootstrap.ts")],
        outfile: path.join(outDir, "app-bootstrap.bundle.js"),
        bundle: true,
        format: "iife",
    });
})().catch((e) => { console.error(e); process.exit(1); });
' "$CLIENT_DIR" "$SCRIPT_DIR" "$OUT_DIR"

echo "[2/4] Running formal shared S1 verification in real macOS WKWebView"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$OUT_DIR" >/dev/null 2>&1 &
SRV_PID=$!
trap 'kill "$SRV_PID" 2>/dev/null || true' EXIT
sleep 0.4

env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework AppKit -framework WebKit \
    "$CALIB_DIR/dynamic/wk-verify-dock.swift" -o "$OUT_DIR/wk-verify-shared"
"$OUT_DIR/wk-verify-shared" \
    "http://127.0.0.1:$PORT/wk-shared.html" \
    "$OUT_DIR/wk-shared-result.json" \
    "$OUT_DIR/snaps"
kill "$SRV_PID" 2>/dev/null || true
trap - EXIT

ASSERT_ARGS=("$OUT_DIR/wk-shared-result.json")

if [ "$RUN_CHROMIUM" -eq 1 ]; then
    echo "[2b/4] Running formal shared S1 + real app-bootstrap sandbox iframe in headless Chromium"
    cp "$SCRIPT_DIR/chromium-verify-shared.mjs" "$OUT_DIR/"
    docker run --rm --ipc=host \
        -v "$OUT_DIR:/work" \
        skynet-agent-web-test:local \
        node /work/chromium-verify-shared.mjs /work /work/chromium-shared-result.json /work/chromium-sandbox-result.json
    ASSERT_ARGS+=(--chromium "$OUT_DIR/chromium-shared-result.json" --sandbox "$OUT_DIR/chromium-sandbox-result.json")
fi

if [ "$RUN_TOOLCHAIN" -eq 1 ]; then
    echo "[3/4] Verifying 6-entry app-toolchain dual-template matrix inside Docker"
    TEMP_TAG="skynet-client-app-toolchain:shared-verify-$$"
    trap 'docker rmi -f "$TEMP_TAG" >/dev/null 2>&1 || true' EXIT
    docker build -f "$CLIENT_DIR/Dockerfile" --target app-toolchain -t "$TEMP_TAG" "$REPO_DIR"
    cp "$SCRIPT_DIR/verify-templates-toolchain.mjs" "$OUT_DIR/"
    docker run --rm \
        -v "$OUT_DIR:/work" \
        "$TEMP_TAG" \
        node /work/verify-templates-toolchain.mjs /work
    docker rmi -f "$TEMP_TAG" >/dev/null 2>&1 || true
    trap - EXIT
    ASSERT_ARGS+=(--toolchain "$OUT_DIR/templates-toolchain-report.json")
else
    echo "[3/4] Skipping Docker app-toolchain matrix (pass --toolchain to run)"
fi

if [ "$RUN_NEG_TEST" -eq 1 ]; then
    ASSERT_ARGS+=(--negative-test)
fi

echo "[4/4] Enforcing automated shared S1 acceptance assertions"
node "$SCRIPT_DIR/assert-shared-glass.mjs" "${ASSERT_ARGS[@]}"
echo "DONE: Clean-room shared S1 verification written to $OUT_DIR"
