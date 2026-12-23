#!/usr/bin/env bash
set -euo pipefail

# Clean-room reproducible Stage 1B dynamic calibration & formal Fixed-Shell Dock verification runner (macOS 27).
# Resolves all paths relative to SCRIPT_DIR (safe regardless of current working directory).
#
# Usage:
#   ./run-dynamic-verify.sh <output_dir> [--reuse-native <native_drag_dir>] [--chromium] [--negative-test]

if [ $# -lt 1 ]; then
    echo "Usage: $0 <output_dir> [--reuse-native <native_drag_dir>] [--chromium] [--negative-test]" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CLIENT_DIR="$(cd "$SCRIPT_DIR/../../.." && pwd)"
OUT_DIR="$1"
shift

REUSE_NATIVE=""
RUN_CHROMIUM=0
RUN_NEG_TEST=0
while [ $# -gt 0 ]; do
    case "$1" in
        --reuse-native)
            REUSE_NATIVE="$(cd "$2" && pwd)"
            shift 2
            ;;
        --chromium)
            RUN_CHROMIUM=1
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
PORT="${DYNAMIC_VERIFY_PORT:-18771}"

if [ -n "$REUSE_NATIVE" ]; then
    echo "[1/5] Analyzing & fitting native macOS 27 System Dock active-drag trace from $REUSE_NATIVE"
    env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
        swiftc -O -framework AVFoundation -framework CoreMedia -framework CoreVideo \
        "$SCRIPT_DIR/analyze-active-drag.swift" -o "$OUT_DIR/analyze-active-drag"
    "$OUT_DIR/analyze-active-drag" "$REUSE_NATIVE" "$OUT_DIR/active-drag-trace.json"
    node "$SCRIPT_DIR/fit-active-drag.mjs" \
        "$OUT_DIR/active-drag-trace.json" "$OUT_DIR/active-drag-fit.json"
else
    echo "[1/5] Skipping native drag trace (pass --reuse-native <dir> to re-run trace & curve fit)"
fi

echo "[2/5] Bundling formal Fixed-Shell <Launchers /> + S1 verification harness into $OUT_DIR"
cp "$SCRIPT_DIR/wk-verify-dock.html" "$OUT_DIR/"
"$CLIENT_DIR/node_modules/.bin/esbuild" "$SCRIPT_DIR/verify-dock-motion.tsx" \
    --bundle --format=iife --loader:.webp=file --loader:.css=css \
    "--alias:@skynet/ui/s1=$CLIENT_DIR/packages/ui/src/s1.ts" \
    "--alias:@skynet/ui=$CLIENT_DIR/packages/ui/src/index.ts" \
    --outfile="$OUT_DIR/verify-dock-motion.bundle.js"

echo "[3/5] Running formal <Launchers /> + S1 interactive verification in real macOS 27 WKWebView"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$OUT_DIR" >/dev/null 2>&1 &
SRV_PID=$!
trap 'kill "$SRV_PID" 2>/dev/null || true' EXIT
sleep 0.4

env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework AppKit -framework WebKit \
    "$SCRIPT_DIR/wk-verify-dock.swift" -o "$OUT_DIR/wk-verify-dock"
"$OUT_DIR/wk-verify-dock" \
    "http://127.0.0.1:$PORT/wk-verify-dock.html" \
    "$OUT_DIR/verify-dock-motion-result.json" \
    "$OUT_DIR/snaps"
kill "$SRV_PID" 2>/dev/null || true
trap - EXIT

if [ "$RUN_CHROMIUM" -eq 1 ]; then
    echo "[3b/5] Running identical formal <Launchers /> bundle in headless Chromium (Docker)"
    cp "$SCRIPT_DIR/chromium-verify-dock.mjs" "$OUT_DIR/"
    docker run --rm --ipc=host \
        -v "$OUT_DIR:/work" \
        skynet-agent-web-test:local \
        node /work/chromium-verify-dock.mjs /work /work/verify-dock-motion-chromium.json
fi

echo "[4/5] Generating 1:1 aspect-true dynamic verification sheets from actual JSON & snapshots"
env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework AppKit -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers \
    "$SCRIPT_DIR/make-dynamic-visuals.swift" -o "$OUT_DIR/make-dynamic-visuals"
"$OUT_DIR/make-dynamic-visuals" "$OUT_DIR" "$OUT_DIR"

echo "[5/5] Enforcing automated Stage 1B acceptance assertions"
if [ -f "$OUT_DIR/active-drag-fit.json" ]; then
    node "$SCRIPT_DIR/assert-dynamic-metrics.mjs" \
        "$OUT_DIR/verify-dock-motion-result.json" \
        "$OUT_DIR/active-drag-fit.json"
else
    node "$SCRIPT_DIR/assert-dynamic-metrics.mjs" \
        "$OUT_DIR/verify-dock-motion-result.json"
fi

if [ "$RUN_CHROMIUM" -eq 1 ]; then
    node "$SCRIPT_DIR/assert-dynamic-metrics.mjs" \
        "$OUT_DIR/verify-dock-motion-chromium.json"
fi

if [ "$RUN_NEG_TEST" -eq 1 ]; then
    echo "[5b/5] Running 22-fault targeted negative-mutation assertion self-test"
    node "$SCRIPT_DIR/test-negative-assertions.mjs" \
        "$OUT_DIR/verify-dock-motion-result.json"
    if [ "$RUN_CHROMIUM" -eq 1 ]; then
        node "$SCRIPT_DIR/test-negative-assertions.mjs" \
            "$OUT_DIR/verify-dock-motion-chromium.json"
    fi
fi

echo "DONE: Clean-room Stage 1B dynamic verification written to $OUT_DIR"
