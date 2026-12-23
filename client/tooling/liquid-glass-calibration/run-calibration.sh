#!/usr/bin/env bash
set -euo pipefail

# End-to-end reproducible static optical calibration & verification runner (macOS 27).
# Evaluates v4, Cal-R2, Stage 1A Historical Cal-R3 (28pt pad), and Production S1 (2pt pad).
# Usage:
#   ./run-calibration.sh <output_dir> [--reuse-native <existing_srgb_native_dir>]
#
# When --reuse-native is omitted, captures all 14 live macOS 27 NSGlassEffectView (.clear)
# scenes directly via native-optical + screencapture (requires macOS Screen Recording grant
# on the calling terminal) and normalizes them to CGColorSpace.sRGB.

if [ $# -lt 1 ]; then
    echo "Usage: $0 <output_dir> [--reuse-native <dir>]" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CLIENT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR="$1"
REUSE_NATIVE=""
if [ "${2:-}" = "--reuse-native" ] && [ -n "${3:-}" ]; then
    REUSE_NATIVE="$(cd "$3" && pwd)"
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
PORT="${CALIBRATION_PORT:-18769}"

echo "[1/7] Copying real wallpapers, official icons, and WKWebView HTML harnesses into $OUT_DIR"
cp "$CLIENT_DIR/packages/workspace/src/artwork/"*.webp "$OUT_DIR/"
cp "$CLIENT_DIR/packages/tokens/artwork/agent.webp" \
   "$CLIENT_DIR/packages/tokens/artwork/settings.webp" \
   "$CLIENT_DIR/packages/tokens/artwork/app-center.webp" "$OUT_DIR/"
cp "$SCRIPT_DIR/wk-calibrator.html" "$SCRIPT_DIR/wk-eval-batch.html" "$OUT_DIR/"

echo "[2/7] Generating 4 explicit CGColorSpace.sRGB 2560x1600 calibration & held-out validation charts"
env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework AppKit -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers \
    "$SCRIPT_DIR/make-srgb-charts.swift" -o "$OUT_DIR/make-srgb-charts"
"$OUT_DIR/make-srgb-charts" "$OUT_DIR"

echo "[3/7] Preparing macOS 27 NSGlassEffectView (.clear) sRGB ground-truth captures"
env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework AppKit -framework ImageIO \
    "$SCRIPT_DIR/native-optical.swift" -o "$OUT_DIR/native-optical"
env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers \
    "$SCRIPT_DIR/normalize-srgb.swift" -o "$OUT_DIR/normalize-srgb"

REQUIRED_NATIVE=(
    srgb-native-luminance-light.png
    srgb-native-geometry-light.png
    srgb-native-color-text-light.png
    srgb-native-validation-light.png
    srgb-native-real-forest-light.png
    srgb-native-real-forest-dark.png
    srgb-native-real-coast-light.png
    srgb-native-real-coast-dark.png
    srgb-native-real-dusk-light.png
    srgb-native-real-dusk-dark.png
    srgb-native-prod-wide-forest-dark.png
    srgb-native-prod-wide-coast-light.png
    srgb-native-prod-narrow-forest-dark.png
    srgb-native-prod-narrow-dusk-light.png
)

if [ -n "$REUSE_NATIVE" ]; then
    for f in "${REQUIRED_NATIVE[@]}"; do
        cp "$REUSE_NATIVE/$f" "$OUT_DIR/$f"
    done
else
    FIFO="$OUT_DIR/.native-in.fifo"
    rm -f "$FIFO" && mkfifo "$FIFO"
    exec 3<>"$FIFO"
    "$OUT_DIR/native-optical" "$OUT_DIR" <&3 >"$OUT_DIR/native-optical.log" 2>&1 &
    NAT_PID=$!
    cleanup_nat() {
        echo "QUIT" >&3 2>/dev/null || true
        exec 3>&- 2>/dev/null || true
        rm -f "$FIFO"
        kill "$NAT_PID" 2>/dev/null || true
    }
    trap cleanup_nat EXIT
    sleep 1.2
    WID="$(osascript -e 'tell application "System Events" to get id of front window of (first process whose unix id is '"$NAT_PID"')' 2>/dev/null || true)"
    if [ -z "$WID" ]; then
        WID="$(swift -e 'import CoreGraphics; let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []; if let w = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int) == '"$NAT_PID"' && ($0[kCGWindowLayer as String] as? Int) == 0 }) { print(w[kCGWindowNumber as String] ?? "") }')"
    fi
    capture_one() {
        local bg="$1" mode="$2" layout="$3" outname="$4"
        echo "$bg $mode clear $layout" >&3
        sleep 0.6
        screencapture -x -o -l "$WID" "$OUT_DIR/rawcap-${outname}.png"
        "$OUT_DIR/normalize-srgb" "$OUT_DIR/rawcap-${outname}.png" "$OUT_DIR/srgb-native-${outname}.png"
    }
    capture_one "chart-luminance.png" "light" "grid" "luminance-light"
    capture_one "chart-geometry.png" "light" "grid" "geometry-light"
    capture_one "chart-color-text.png" "light" "grid" "color-text-light"
    capture_one "chart-validation.png" "light" "val" "validation-light"
    capture_one "forest-light.webp" "light" "real" "real-forest-light"
    capture_one "forest-dark.webp" "dark" "real" "real-forest-dark"
    capture_one "coast-light.webp" "light" "real" "real-coast-light"
    capture_one "coast-dark.webp" "dark" "real" "real-coast-dark"
    capture_one "dusk-light.webp" "light" "real" "real-dusk-light"
    capture_one "dusk-dark.webp" "dark" "real" "real-dusk-dark"
    capture_one "forest-dark.webp" "dark" "prod-wide" "prod-wide-forest-dark"
    capture_one "coast-light.webp" "light" "prod-wide" "prod-wide-coast-light"
    capture_one "forest-dark.webp" "dark" "prod-narrow" "prod-narrow-forest-dark"
    capture_one "dusk-light.webp" "light" "prod-narrow" "prod-narrow-dusk-light"
    cleanup_nat
    trap - EXIT
fi

echo "[4/7] Running 5-stage live WKWebView GPU auto-calibration (S1 production vs 1A Historical Cal-R3)"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$OUT_DIR" >/dev/null 2>&1 &
SRV_PID=$!
trap 'kill "$SRV_PID" 2>/dev/null || true' EXIT
sleep 0.4

"$CLIENT_DIR/node_modules/.bin/esbuild" "$SCRIPT_DIR/calibrator.ts" \
    --bundle --format=iife --outfile="$OUT_DIR/calibrator.bundle.js"
env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework AppKit -framework WebKit \
    "$SCRIPT_DIR/wk-calibrator.swift" -o "$OUT_DIR/wk-calibrator"
"$OUT_DIR/wk-calibrator" "http://127.0.0.1:$PORT/wk-calibrator.html" "$OUT_DIR/calibration-result.json"

echo "[5/7] Rendering v4 / Cal-R2 / Cal-R3(1A Historical) / S1 evaluation PNGs and 3-row sub-pixel sweep"
"$CLIENT_DIR/node_modules/.bin/esbuild" "$SCRIPT_DIR/eval-render.ts" \
    --bundle --format=iife --outfile="$OUT_DIR/eval-render.bundle.js"
env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework AppKit -framework WebKit \
    "$SCRIPT_DIR/wk-eval-batch.swift" -o "$OUT_DIR/wk-eval-batch"
"$OUT_DIR/wk-eval-batch" "http://127.0.0.1:$PORT/wk-eval-batch.html" "$OUT_DIR"
kill "$SRV_PID" 2>/dev/null || true
trap - EXIT

echo "[6/7] Measuring live production Dock getBoundingClientRect() and capturing packaged 6-wallpaper shots"
APP_WS="$CLIENT_DIR/test-artifacts/macos/skynet agent test.app/Contents/Resources/workspace"
if [ ! -d "$APP_WS" ]; then
    APP_WS="$CLIENT_DIR/dist/workspace"
fi
if [ -d "$APP_WS" ]; then
    env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
        swiftc -O -framework AppKit -framework WebKit \
        "$SCRIPT_DIR/measure-production-dock.swift" -o "$OUT_DIR/measure-production-dock"
    "$OUT_DIR/measure-production-dock" "$APP_WS" > "$OUT_DIR/production-dock-geometry.json"

    env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
        swiftc -O -framework AppKit -framework WebKit -framework ImageIO -framework UniformTypeIdentifiers \
        "$SCRIPT_DIR/capture-prod-app.swift" -o "$OUT_DIR/capture-prod-app"
    "$OUT_DIR/capture-prod-app" "$APP_WS" "$OUT_DIR"
else
    echo "WARN: Packaged workspace not found at $APP_WS; run 'make macos-test-app' first to capture production component shots."
fi

echo "[7/7] Generating aspect-true comparison sheets, error heatmaps, optical curves, and continuity sheets"
env -u SDKROOT DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swiftc -O -framework AppKit -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers \
    "$SCRIPT_DIR/make-eval-visuals.swift" -o "$OUT_DIR/make-eval-visuals"
"$OUT_DIR/make-eval-visuals" "$OUT_DIR"

echo "DONE: Clean-room optical calibration & visual verification written to $OUT_DIR"
