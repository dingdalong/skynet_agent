import React, { useState } from "react";
import { createRoot } from "react-dom/client";
import { Button, LayerProvider } from "@astryxdesign/core";
import { AppBoundary, useAppSnapshot } from "@skynet/app-sdk/react";
import { LiquidGlass } from "@skynet/ui";
import { LiquidGlassRegion } from "@skynet/ui/s1";
import type { Wallpaper } from "@skynet/contracts";
import { wallpaperThumbnailSrc } from "../../../builtins/settings/src/wallpapers";

// Runs inside a REAL opaque-origin sandboxed Web iframe (`origin === "null"`) that ALREADY executed
// formal `client/apps/host/web/app-bootstrap.ts`. Verifies real postMessage snapshot sync across
// `35 -> 100 -> 0 -> 35` for DOM attributes, CSS vars, computed backdrop-filter, S1 uniforms,
// 6 inlined WebP thumbnails, and 45° diagonal real refraction negative control.
let disableRefraction = false;
let texUploads = 0;
let texErrors = 0;
let contexts = 0;
let draws = 0;
let lastOptScale: [number, number, number, number] = [0, 0, 0, 0];
let lastOptTone: [number, number, number, number] = [0, 0, 0, 0];
const glMap = new WeakMap<HTMLCanvasElement, WebGLRenderingContext>();
const locMap = new WeakMap<WebGLUniformLocation, string>();

const origGetCtx = HTMLCanvasElement.prototype.getContext;
HTMLCanvasElement.prototype.getContext = function (
    this: HTMLCanvasElement,
    type: string,
    attrs?: unknown,
) {
    if (type === "webgl" || type === "experimental-webgl") {
        const ctx = origGetCtx.call(this, type as "webgl", {
            ...(attrs as WebGLContextAttributes),
            preserveDrawingBuffer: true,
        });
        if (ctx) {
            contexts += 1;
            glMap.set(this, ctx as WebGLRenderingContext);
        }
        return ctx;
    }
    return origGetCtx.call(
        this,
        type as "2d",
        attrs as CanvasRenderingContext2DSettings,
    );
} as typeof HTMLCanvasElement.prototype.getContext;

const origGetLoc = WebGLRenderingContext.prototype.getUniformLocation;
WebGLRenderingContext.prototype.getUniformLocation = function (p, name) {
    const loc = origGetLoc.call(this, p, name);
    if (loc) locMap.set(loc, name);
    return loc;
};

const origU4f = WebGLRenderingContext.prototype.uniform4f;
WebGLRenderingContext.prototype.uniform4f = function (loc, x, y, z, w) {
    const name = loc ? locMap.get(loc) : undefined;
    if (name === "u_optScale") {
        const effX = disableRefraction ? 0 : x;
        lastOptScale = [effX, y, z, w];
        return origU4f.call(this, loc, effX, y, z, w);
    }
    if (name === "u_optTone") {
        lastOptTone = [x, y, z, w];
    }
    return origU4f.call(this, loc, x, y, z, w);
};

const origTex = WebGLRenderingContext.prototype.texImage2D;
WebGLRenderingContext.prototype.texImage2D = function (...args: unknown[]) {
    try {
        const r = (origTex as (...a: unknown[]) => void).apply(this, args);
        texUploads += 1;
        return r;
    } catch (e) {
        texErrors += 1;
        throw e;
    }
};

const origDraw = WebGLRenderingContext.prototype.drawArrays;
WebGLRenderingContext.prototype.drawArrays = function (m, f, c) {
    draws += 1;
    return origDraw.call(this, m, f, c);
};

function makeDiagUrl(): string {
    const c = document.createElement("canvas");
    c.width = 960;
    c.height = 152;
    const ctx = c.getContext("2d")!;
    ctx.fillStyle = "#181818";
    ctx.fillRect(0, 0, c.width, c.height);
    ctx.fillStyle = "#f2f2f2";
    ctx.beginPath();
    ctx.moveTo(0, 0);
    ctx.lineTo(100, 0);
    ctx.lineTo(100 + c.height, c.height);
    ctx.lineTo(0, c.height);
    ctx.closePath();
    ctx.fill();
    return c.toDataURL("image/png");
}

function findEdgeX(
    cvs: HTMLCanvasElement,
    pillLocal: { x: number; y: number; w: number; h: number },
    yOffCss: number,
) {
    const gl = glMap.get(cvs)!;
    const w = cvs.width;
    const h = cvs.height;
    const raw = new Uint8Array(w * h * 4);
    gl.readPixels(0, 0, w, h, gl.RGBA, gl.UNSIGNED_BYTE, raw);
    const dpr = window.devicePixelRatio || 1;
    const yTopDown = Math.min(
        h - 1,
        Math.max(0, Math.round((pillLocal.y + yOffCss) * dpr)),
    );
    const yGl = h - 1 - yTopDown;
    const xStart = Math.max(0, Math.round((pillLocal.x + 12) * dpr));
    const xEnd = Math.min(
        w - 1,
        Math.round((pillLocal.x + pillLocal.w - 12) * dpr),
    );
    const lums: number[] = [];
    let lo = 255;
    let hi = 0;
    for (let x = xStart; x < xEnd; x++) {
        const i = (yGl * w + x) * 4;
        const l = 0.2126 * raw[i] + 0.7152 * raw[i + 1] + 0.0722 * raw[i + 2];
        lums.push(l);
        if (l < lo) lo = l;
        if (l > hi) hi = l;
    }
    const mid = (lo + hi) * 0.5;
    for (let i = 1; i < lums.length; i++) {
        if (
            (lums[i - 1] >= mid && lums[i] <= mid) ||
            (lums[i - 1] <= mid && lums[i] >= mid)
        ) {
            const d = lums[i] - lums[i - 1];
            return (
                (xStart +
                    i -
                    1 +
                    (Math.abs(d) > 1e-4 ? (mid - lums[i - 1]) / d : 0)) /
                dpr
            );
        }
    }
    return NaN;
}

const nextFrame = () => new Promise((r) => requestAnimationFrame(r));
const waitFrames = async (n: number) => {
    for (let i = 0; i < n; i++) await nextFrame();
};
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

let setAppBg: ((src: string) => void) | null = null;
let setLocalPreview: ((val: number | undefined) => void) | null = null;

function SandboxedSubApp() {
    useAppSnapshot();
    const [bg, setBg] = useState(() => makeDiagUrl());
    const [previewInt, setPreviewInt] = useState<number | undefined>(undefined);
    setAppBg = setBg;
    setLocalPreview = setPreviewInt;
    return (
        <LayerProvider>
            <div style={{ width: 520, padding: 12 }}>
                <LiquidGlass
                    data-outside-fallback="true"
                    height={30}
                    paddingInline={2}
                >
                    <Button
                        label="区域外磨砂"
                        variant="ghost"
                        size="sm"
                        onClick={() => {}}
                    />
                </LiquidGlass>
                <div style={{ height: 12 }} />
                <LiquidGlassRegion
                    backgroundSrc={bg}
                    previewIntensity={previewInt}
                    hAlign="between"
                    vAlign="center"
                    paddingInline={3}
                    height={76}
                    width={480}
                >
                    <LiquidGlass
                        data-sb-pill="first"
                        height={30}
                        paddingInline={2}
                        style={{ width: 120 }}
                    >
                        <Button
                            label="折射胶囊"
                            variant="ghost"
                            size="sm"
                            onClick={() => {}}
                        />
                    </LiquidGlass>
                    <LiquidGlass
                        data-sb-pill="second"
                        height={30}
                        paddingInline={2}
                    >
                        <Button
                            label="桌面胶囊"
                            variant="ghost"
                            size="sm"
                            onClick={() => {}}
                        />
                    </LiquidGlass>
                </LiquidGlassRegion>
            </div>
        </LayerProvider>
    );
}

const root = createRoot(document.getElementById("root")!);
root.render(
    <AppBoundary>
        <SandboxedSubApp />
    </AppBoundary>,
);

function requestHostSnapshot(intensity: number): Promise<void> {
    return new Promise((resolve) => {
        const onMsg = (e: MessageEvent) => {
            if (
                e.data?.channel === "skynet-host" &&
                e.data?.value?.kind === "snapshot" &&
                e.data?.value?.value?.preferences?.glassIntensity === intensity
            ) {
                window.removeEventListener("message", onMsg);
                resolve();
            }
        };
        window.addEventListener("message", onMsg);
        parent.postMessage({ kind: "request-snapshot", intensity }, "*");
    });
}

(async () => {
    for (let i = 0; i < 60; i++) {
        const cvs = document.querySelector<HTMLCanvasElement>(
            "[data-liquid-glass-canvas]",
        );
        if (cvs && cvs.width > 0 && cvs.style.display !== "none") break;
        await nextFrame();
    }
    await waitFrames(5);

    const readSyncSample = (expectedIntensity: number) => {
        const rootEl = document.documentElement;
        const outsideEl = document.querySelector<HTMLElement>(
            '[data-outside-fallback="true"]',
        )!;
        const outsideStyle = getComputedStyle(outsideEl);
        const backdrop =
            outsideStyle.backdropFilter ||
            (
                outsideStyle as CSSStyleDeclaration & {
                    webkitBackdropFilter?: string;
                }
            ).webkitBackdropFilter ||
            "";
        return {
            expectedIntensity,
            dataGlassIntensity: rootEl.dataset.glassIntensity ?? null,
            cssPillBlur: getComputedStyle(rootEl)
                .getPropertyValue("--skynet-pill-blur")
                .trim(),
            computedBackdropFilter: backdrop,
            s1OptScale0: +lastOptScale[0].toFixed(3),
            s1OptTone3: +lastOptTone[3].toFixed(3),
        };
    };

    // 1. Verify REAL app-bootstrap + SDK + AppBoundary postMessage snapshot sync across 35 -> 100 -> 0 -> 35
    const syncUploadsBefore = texUploads;
    const snapshotSyncTrace = [readSyncSample(35)];
    for (const nextVal of [100, 0, 35]) {
        await requestHostSnapshot(nextVal);
        await waitFrames(4);
        snapshotSyncTrace.push(readSyncSample(nextVal));
    }
    const syncUploadsDelta = texUploads - syncUploadsBefore;

    // 2. Real refraction negative control inside opaque-origin sandboxed iframe
    const cvs = document.querySelector<HTMLCanvasElement>(
        "[data-liquid-glass-canvas]",
    )!;
    const regRect = cvs.getBoundingClientRect();
    const pillRect = document
        .querySelector<HTMLElement>('[data-sb-pill="first"]')!
        .getBoundingClientRect();
    const local = {
        x: pillRect.left - regRect.left,
        y: pillRect.top - regRect.top,
        w: pillRect.width,
        h: pillRect.height,
    };
    const topOn = findEdgeX(cvs, local, 1.5);
    const ctrOn = findEdgeX(cvs, local, local.h * 0.5);
    const botOn = findEdgeX(cvs, local, local.h - 1.5);

    disableRefraction = true;
    setLocalPreview!(36);
    await waitFrames(3);
    setLocalPreview!(35);
    await waitFrames(3);
    const topOff = findEdgeX(cvs, local, 1.5);
    const ctrOff = findEdgeX(cvs, local, local.h * 0.5);
    const botOff = findEdgeX(cvs, local, local.h - 1.5);
    disableRefraction = false;
    setLocalPreview!(undefined);
    await waitFrames(3);

    // 3. All 6 inlined Settings WebP thumbnails upload cleanly inside opaque-origin sandboxed iframe
    const uploadsBefore6 = texUploads;
    const errorsBefore6 = texErrors;
    for (const [wp, dark] of [
        ["forest", false],
        ["forest", true],
        ["coast", false],
        ["coast", true],
        ["dusk", false],
        ["dusk", true],
    ] as Array<[Wallpaper, boolean]>) {
        setAppBg!(wallpaperThumbnailSrc(wp, dark));
        await sleep(50);
        await waitFrames(4);
    }
    const activePills = document.querySelectorAll(
        '[data-liquid-glass="true"][data-glass-surface="webgl"]',
    ).length;
    const drawsIdleStart = draws;
    await sleep(2050);
    const idle2sDraws = draws - drawsIdleStart;

    parent.postMessage(
        {
            kind: "sandbox-result",
            payload: {
                opaqueOrigin: window.origin,
                snapshotSyncTrace,
                syncUploadsDelta,
                refraction: {
                    topEdgeShiftCssPx: +(topOn - topOff).toFixed(2),
                    centerShiftCssPx: +(ctrOn - ctrOff).toFixed(2),
                    botEdgeShiftCssPx: +(botOn - botOff).toFixed(2),
                },
                settings6WebP: {
                    contexts,
                    texUploads: texUploads - uploadsBefore6,
                    texErrors: texErrors - errorsBefore6,
                    activePills,
                    idle2sDraws,
                },
            },
        },
        "*",
    );
})().catch((err) => {
    parent.postMessage(
        {
            kind: "sandbox-error",
            error:
                err instanceof Error ? err.stack || err.message : String(err),
        },
        "*",
    );
});
