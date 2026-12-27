import React, { useEffect, useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";
import {
    Avatar,
    Button,
    Card,
    DropdownMenu,
    HStack,
    Icon,
    IconButton,
    LayerProvider,
    Text,
    Theme,
    Toolbar,
    VStack,
} from "@astryxdesign/core";
import { InternationalizationProvider } from "@astryxdesign/core/i18n";
import chinese from "@astryxdesign/core/locales/zh-CN.generated.js";
import { neutralTheme } from "@astryxdesign/theme-neutral/built";
import "@astryxdesign/core/reset.css";
import "@astryxdesign/core/astryx.css";
import "@astryxdesign/theme-neutral/theme.css";
import "../../../packages/tokens/theme.css";
import "../../../builtins/settings/src/styles.css";
import type {
    AppSummary,
    HostSnapshot,
    LayoutTier,
    Wallpaper,
} from "@skynet/contracts";
import { applyDocumentGlassIntensity, LiquidGlass } from "@skynet/ui";
import { LiquidGlassRegion } from "@skynet/ui/s1";
import { getRetainedGlassImageCount } from "../../../packages/ui/src/liquidGlassCore";
import {
    AppArtwork,
    Launchers,
} from "../../../packages/workspace/src/Launchers";
import {
    DOCK_ICON_SIZE,
    dockShellWidth,
    TIER_DOCK_HALF_GAP,
} from "../../../packages/workspace/src/launcherLayout";
import {
    ArrowRightStartOnRectangleIcon,
    Cog6ToothIcon,
    MagnifyingGlassIcon,
    RectangleStackIcon,
} from "@heroicons/react/24/outline";
import {
    mountLiquidUIScene,
    type LiquidUIDiagnostics,
    type LiquidUIMaterial,
    type MountedLiquidUIScene,
} from "./liquidui.ts";
import {
    CANDIDATE_VARIANTS,
    CandidateDesktopView,
    CandidateSettingsPreviewView,
    HELD_OUT_WALLPAPER_ID,
    type CandidateDVariant,
} from "./candidate.tsx";

export type CompareLayer = "full" | "backdrop" | "mask";
export type SampleId =
    | "a-35"
    | "a-0"
    | "a-100"
    | "b-regular"
    | "b-clear"
    | "c-regular"
    | "c-clear"
    | "d-token"
    | "d-scrim"
    | `e-${string}`;

export interface SceneDescriptor {
    readonly id: string;
    readonly label: string;
    readonly kind: "wallpaper" | "stress" | "optics";
    readonly wallpaper: Wallpaper;
    readonly appearance: "light" | "dark";
    readonly bgFile: string;
}

export interface ViewportDescriptor {
    readonly id: "wide" | "narrow";
    readonly width: number;
    readonly height: number;
    readonly compact: boolean;
    readonly layoutTier: LayoutTier;
    readonly windowControlsEndPx: number;
}

export interface MeasuredRect {
    readonly x: number;
    readonly y: number;
    readonly w: number;
    readonly h: number;
}

export interface MeasuredPillGeometry extends MeasuredRect {
    readonly id: string;
    readonly radius: number;
    readonly iconMode?: "none" | "wide3" | "narrow3";
}

export interface MeasuredElementGeometry extends MeasuredRect {
    readonly id: string;
    readonly pillId: "topbar-left" | "topbar-right";
    readonly role: "text" | "secondary-text" | "icon" | "avatar";
    readonly minContrast: number | null;
    readonly label: string;
    readonly fontSizePx: number | null;
    readonly computedColor: string;
}

export interface ViewportGeometryReport {
    readonly viewportId: "wide" | "narrow";
    readonly width: number;
    readonly height: number;
    readonly pills: MeasuredPillGeometry[];
    readonly elements: MeasuredElementGeometry[];
}

export interface CaptureRecord {
    readonly sceneId: string;
    readonly sceneKind: "wallpaper" | "stress" | "optics";
    readonly heldOut?: boolean;
    readonly appearance: "light" | "dark";
    readonly viewportId: "wide" | "narrow";
    readonly width: number;
    readonly height: number;
    readonly sampleId: Exclude<SampleId, "c-regular" | "c-clear">;
    readonly family: "A" | "B" | "D";
    readonly variant: string;
    readonly fullImage: string;
    readonly backdropImage: string;
    readonly maskImage: string;
    readonly webglActive: boolean;
    readonly fallbackReason: string | null;
    readonly canvasCount: number;
    readonly geometryDeltaMaxPx: number;
    readonly liquidUiDiagnostics?: LiquidUIDiagnostics;
}

export interface EngineEnvInfo {
    readonly engine: "wkwebview" | "chromium" | "preview";
    readonly userAgent: string;
    readonly dpr: number;
    readonly webgl1: boolean;
    readonly webgl2: boolean;
    readonly offscreenCanvas: boolean;
    readonly vendor: string;
    readonly renderer: string;
    readonly softwareRenderer: boolean;
    readonly colorSpace: string;
}

export interface WebglFallbackCheckRecord {
    readonly sampleId: "a-35" | "b-regular" | "d-token" | "d-scrim";
    readonly webglActive: boolean;
    readonly fallbackDetected: boolean;
    readonly canvasCount: number;
    readonly error: string | null;
    readonly snapshotImage: string;
    readonly remainingCanvasesAfterTeardown: number;
}

export interface CandidateConsistencyAuditRecord {
    readonly variant: CandidateDVariant;
    readonly label: string;
    readonly singleFactorDescription: string;
    readonly heldOutWallpaper: string;
    readonly desktopKbdColorDark: string;
    readonly settingsKbdColorDark: string;
    readonly desktopVsSettingsColorMatch: boolean;
    readonly desktopPillBgDark: string;
    readonly settingsPillBgDark: string;
    readonly desktopVsSettingsSurfaceMatch: boolean;
    readonly settingsPreviewWebglActive: boolean;
    readonly settingsPreviewCanvasCount: number;
    readonly lightDarkSwitchVerified: boolean;
    readonly reduceTransparencyFallbackVerified: boolean;
    readonly highContrastFallbackVerified: boolean;
    readonly reduceMotionZeroIdleDraws: boolean;
    readonly noWebglFallbackVerified: boolean;
    readonly settingsSnapshotDark: string;
    readonly settingsSnapshotReduceTransparency: string;
    readonly teardownZeroLeak: boolean;
}

export interface ColdStartTrial {
    readonly trial: number;
    readonly totalMs: number;
    readonly firstPresentMs: number | null;
    readonly firstDrawCpuMs: number | null;
    readonly settled: boolean;
    readonly marks: Array<{ name: string; startTimeMs: number }>;
}

export interface MotionTrackStats {
    readonly track: "topbar-motion" | "dock-motion";
    readonly rounds: number;
    readonly framesPerRound: number;
    readonly rafMedianMs: number;
    readonly rafP95Ms: number;
    readonly rafMaxMs: number;
    readonly jankOver20ms: number;
    readonly mainScriptMedianMs: number;
    readonly mainScriptP95Ms: number;
    readonly drawCallsTotal: number;
    readonly drawCpuMedianMs: number | null;
    readonly drawCpuP95Ms: number | null;
    readonly canvasReallocs: number;
    readonly texUploads: number;
    readonly workerPresentCount: number | null;
    readonly workerPresentIntervalMedianMs: number | null;
    readonly workerPresentIntervalP95Ms: number | null;
    readonly telemetryTotals: Record<
        string,
        { count: number; ms: number }
    > | null;
    readonly workerTotals: Record<string, { count: number; ms: number }> | null;
}

export interface SamplePerfBenchmark {
    readonly sampleId: "a-35" | "b-regular" | "b-clear" | "d-token" | "d-scrim";
    readonly family: "A" | "B" | "D";
    readonly variant: string;
    readonly initialColdBootMs: number | null;
    readonly initialColdFirstPresentMs: number | null;
    readonly initialColdMarks: Array<{ name: string; startTimeMs: number }>;
    readonly coldStartTrials: ColdStartTrial[];
    readonly coldStartMedianMs: number;
    readonly coldStartFirstPresentMedianMs: number | null;
    readonly tracks: MotionTrackStats[];
    readonly idle2sDraws: number;
    readonly idle2sWorkerPresents: number | null;
    readonly idle2sFrameCallbacks: number | null;
    readonly teardownRemainingCanvases: number;
    readonly teardownRetainedImages: number;
}

export interface OpticsMultiHeightCapture {
    readonly stepDyCss: number;
    readonly image: string;
    readonly pills: MeasuredPillGeometry[];
    readonly webglActive: boolean;
}

export interface OpticsSliderCapture {
    readonly sceneId: string;
    readonly intensity: number;
    readonly fullImage: string;
    readonly backdropImage: string;
    readonly webglActive: boolean;
}

export interface OpticsFullAuditResult {
    readonly dockSlot1Count: number;
    readonly dockSlot3Count: number;
    readonly dockSlot6Count: number;
    readonly dockFullSlotImage: string;
    readonly dockDragMidImage: string;
    readonly dockDragCancelRecovered: boolean;
    readonly settingsPreviewWebglActive: boolean;
    readonly settingsPreviewCanvasCount: number;
    readonly settingsPreviewDarkImage: string;
    readonly lightDarkSwitchVerified: boolean;
    readonly reduceTransparencyFallbackVerified: boolean;
    readonly highContrastFallbackVerified: boolean;
    readonly highContrastDistinctFromReduceTransparency: boolean;
    readonly reduceMotionZeroIdleDraws: boolean;
    readonly noWebglFallbackVerified: boolean;
    readonly contextLossRestoreVerified: boolean;
    readonly maxDesktopCanvasCount: number;
    readonly teardownZeroLeak: boolean;
}

export interface OpticsSyncReadPixelsStats {
    readonly frames: number;
    readonly medianMs: number;
    readonly p95Ms: number;
}

export interface OpticsVariantSuiteResult {
    readonly mode: "optics-variant";
    readonly variantId: string;
    readonly engine: "wkwebview" | "chromium";
    readonly timestamp: string;
    readonly env: EngineEnvInfo;
    readonly geometry: Record<"wide" | "narrow", ViewportGeometryReport>;
    readonly captures: CaptureRecord[];
    readonly multiHeightCaptures: OpticsMultiHeightCapture[];
    readonly sliderCaptures: OpticsSliderCapture[];
    readonly fullAudit: OpticsFullAuditResult | null;
    readonly benchmark: SamplePerfBenchmark | null;
    readonly syncReadPixels: OpticsSyncReadPixelsStats | null;
    readonly teardownZeroLeakVerified: boolean;
}
export interface EngineSuiteResult {
    readonly engine: "wkwebview" | "chromium";
    readonly timestamp: string;
    readonly env: EngineEnvInfo;
    readonly liquidUiAvailable: boolean;
    readonly liquidUiError: string | null;
    readonly geometry: Record<"wide" | "narrow", ViewportGeometryReport>;
    readonly captures: CaptureRecord[];
    readonly fallbackChecks: WebglFallbackCheckRecord[];
    readonly candidateAudits: CandidateConsistencyAuditRecord[];
    readonly benchmarks: SamplePerfBenchmark[];
    readonly workerLifecycle: {
        readonly created: number;
        readonly terminated: number;
        readonly activeAfterTeardown: number;
        readonly activeAfterPagehide: number;
    };
    readonly teardownZeroLeakVerified: boolean;
}

declare global {
    interface Window {
        __compareWallpaperOverride?: string | null;
        __compareSuiteResult?: EngineSuiteResult;
        __compareSuiteError?: string;
        __wkHostAck?: (id: string, ok: boolean, detail: string) => void;
        __chromiumHostResize?: (w: number, h: number) => Promise<boolean>;
        __chromiumHostSnapshot?: (
            relPath: string,
            w: number,
            h: number,
        ) => Promise<string>;
    }
}

interface WKCompareMessageHandler {
    postMessage: (payload: Record<string, unknown>) => void;
}

function getWkCompareHandler(): WKCompareMessageHandler | undefined {
    const w = window as unknown as {
        webkit?: {
            messageHandlers?: { compare?: WKCompareMessageHandler };
        };
    };
    return w.webkit?.messageHandlers?.compare;
}

export const SCENES: readonly SceneDescriptor[] = [
    {
        id: "forest-light",
        label: "森林 · 浅色",
        kind: "wallpaper",
        wallpaper: "forest",
        appearance: "light",
        bgFile: "forest-light.webp",
    },
    {
        id: "forest-dark",
        label: "森林 · 深色",
        kind: "wallpaper",
        wallpaper: "forest",
        appearance: "dark",
        bgFile: "forest-dark.webp",
    },
    {
        id: "coast-light",
        label: "海岸 · 浅色",
        kind: "wallpaper",
        wallpaper: "coast",
        appearance: "light",
        bgFile: "coast-light.webp",
    },
    {
        id: "coast-dark",
        label: "海岸 · 深色",
        kind: "wallpaper",
        wallpaper: "coast",
        appearance: "dark",
        bgFile: "coast-dark.webp",
    },
    {
        id: "dusk-light",
        label: "暮色 · 浅色",
        kind: "wallpaper",
        wallpaper: "dusk",
        appearance: "light",
        bgFile: "dusk-light.webp",
    },
    {
        id: "dusk-dark",
        label: "暮色 · 深色",
        kind: "wallpaper",
        wallpaper: "dusk",
        appearance: "dark",
        bgFile: "dusk-dark.webp",
    },
    {
        id: "stress-bw-split-light",
        label: "压力 · 黑白硬交界（浅）",
        kind: "stress",
        wallpaper: "forest",
        appearance: "light",
        bgFile: "stress-bw-split.png",
    },
    {
        id: "stress-bw-split-dark",
        label: "压力 · 黑白硬交界（深）",
        kind: "stress",
        wallpaper: "forest",
        appearance: "dark",
        bgFile: "stress-bw-split.png",
    },
    {
        id: "stress-grid-light",
        label: "压力 · 高频网格（浅）",
        kind: "stress",
        wallpaper: "forest",
        appearance: "light",
        bgFile: "stress-grid.png",
    },
    {
        id: "stress-grid-dark",
        label: "压力 · 高频网格（深）",
        kind: "stress",
        wallpaper: "forest",
        appearance: "dark",
        bgFile: "stress-grid.png",
    },
    {
        id: "stress-dense-text-light",
        label: "压力 · 密集文字（浅）",
        kind: "stress",
        wallpaper: "forest",
        appearance: "light",
        bgFile: "stress-dense-text.png",
    },
    {
        id: "stress-dense-text-dark",
        label: "压力 · 密集文字（深）",
        kind: "stress",
        wallpaper: "forest",
        appearance: "dark",
        bgFile: "stress-dense-text.png",
    },
    {
        id: "optics-ramp-light",
        label: "光学 · 单斜线/灰阶/色带（浅）",
        kind: "optics",
        wallpaper: "forest",
        appearance: "light",
        bgFile: "optics-ramp.png",
    },
    {
        id: "optics-ramp-dark",
        label: "光学 · 单斜线/灰阶/色带（深）",
        kind: "optics",
        wallpaper: "forest",
        appearance: "dark",
        bgFile: "optics-ramp.png",
    },
    {
        id: "optics-unseen-light",
        label: "光学 · 独立未见复验图",
        kind: "optics",
        wallpaper: "forest",
        appearance: "light",
        bgFile: "optics-unseen.png",
    },
];

export const VIEWPORTS: readonly ViewportDescriptor[] = [
    {
        id: "wide",
        width: 1280,
        height: 800,
        compact: false,
        layoutTier: "wide",
        windowControlsEndPx: 72,
    },
    {
        id: "narrow",
        width: 430,
        height: 800,
        compact: true,
        layoutTier: "narrow",
        windowControlsEndPx: 0,
    },
];

const LIQUIDUI_MODULE_URL = new URL(
    "./vendor/liquidui/index.js",
    window.location.href,
).href;

const FICTIONAL_APPS: AppSummary[] = [
    {
        id: "agent",
        name: "Agent",
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "running",
        pid: 1,
        actions: {},
    },
    {
        id: "settings",
        name: "设置",
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "stopped",
        pid: 0,
        actions: {},
    },
    {
        id: "app-center",
        name: "应用中心",
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "stopped",
        pid: 0,
        actions: {},
    },
];

function makeFictionalSnapshot(
    wallpaper: Wallpaper,
    appearance: "light" | "dark",
    glassIntensity: number,
): HostSnapshot {
    return {
        revision: 1,
        user: {
            userId: "compare-user",
            username: "示例用户",
            url: "http://127.0.0.1:0",
        },
        apps: FICTIONAL_APPS,
        capabilities: {
            platform: "macos",
            canSplit: true,
            canInstall: false,
        },
        preferences: {
            appearance,
            wallpaper,
            reduceMotion: true,
            glassIntensity,
        },
        workspace: {
            mode: "desktop",
            panes: [],
            recent: ["agent"],
            ratio: 0.5,
            layouts: {
                wide: {
                    desktop: [],
                    dock: ["agent", "settings", "app-center"],
                },
                narrow: {
                    desktop: [],
                    dock: ["agent", "settings", "app-center"],
                },
            },
        },
    } as unknown as HostSnapshot;
}

// ---------- Low-level instrumentation for WebGL draw counting & no-WebGL fallback test ----------

let blockAllWebGL = false;
const webglStats = {
    drawCalls: 0,
    drawCpuMs: [] as number[],
    texUploads: 0,
    canvasReallocs: 0,
};

function resetWebglStats() {
    webglStats.drawCalls = 0;
    webglStats.drawCpuMs = [];
    webglStats.texUploads = 0;
    webglStats.canvasReallocs = 0;
}

const origGetContext = HTMLCanvasElement.prototype.getContext;
HTMLCanvasElement.prototype.getContext = function (
    this: HTMLCanvasElement,
    type: string,
    attrs?: unknown,
) {
    if (
        blockAllWebGL &&
        (type === "webgl" || type === "webgl2" || type === "experimental-webgl")
    ) {
        return null;
    }
    return origGetContext.call(
        this,
        type as "2d",
        attrs as CanvasRenderingContext2DSettings,
    );
} as typeof HTMLCanvasElement.prototype.getContext;

if (typeof OffscreenCanvas !== "undefined") {
    const origOffscreenGetContext = OffscreenCanvas.prototype.getContext;
    OffscreenCanvas.prototype.getContext = function (
        this: OffscreenCanvas,
        type: string,
        attrs?: unknown,
    ) {
        if (
            blockAllWebGL &&
            (type === "webgl" ||
                type === "webgl2" ||
                type === "experimental-webgl")
        ) {
            return null;
        }
        return origOffscreenGetContext.call(
            this,
            type as "2d",
            attrs as CanvasRenderingContext2DSettings,
        );
    } as typeof OffscreenCanvas.prototype.getContext;
}

// Track live Workers & inject OffscreenCanvas WebGL disabling inside inline data-URL Workers when
// simulating no-WebGL, so Worker-based renderers (LiquidUI) exercise their genuine fallback path.
const workerTracker = {
    created: 0,
    terminated: 0,
    active: 0,
};

if (typeof window !== "undefined" && typeof window.Worker === "function") {
    const OrigWorker = window.Worker;
    const workerNoWebglPrefix =
        'if(typeof OffscreenCanvas!=="undefined"){const _og=OffscreenCanvas.prototype.getContext;OffscreenCanvas.prototype.getContext=function(t,a){if(t==="webgl"||t==="webgl2"||t==="experimental-webgl")return null;return _og.call(this,t,a);};}\n';
    const wrapWorker = (w: Worker): Worker => {
        workerTracker.created += 1;
        workerTracker.active += 1;
        let ended = false;
        const origTerminate = w.terminate.bind(w);
        w.terminate = () => {
            if (!ended) {
                ended = true;
                workerTracker.terminated += 1;
                workerTracker.active = Math.max(0, workerTracker.active - 1);
            }
            return origTerminate();
        };
        const origPost = w.postMessage.bind(w);
        w.postMessage = ((msg: unknown, transfer?: Transferable[]) => {
            if (
                msg &&
                typeof msg === "object" &&
                (msg as { type?: string }).type === "dispose" &&
                !ended
            ) {
                ended = true;
                workerTracker.terminated += 1;
                workerTracker.active = Math.max(0, workerTracker.active - 1);
            }
            return transfer ? origPost(msg, transfer) : origPost(msg);
        }) as Worker["postMessage"];
        return w;
    };
    const PatchedWorker = function (
        this: Worker,
        scriptURL: string | URL,
        options?: WorkerOptions,
    ) {
        if (blockAllWebGL) {
            const urlStr = String(scriptURL);
            if (urlStr.startsWith("blob:")) {
                // Force LiquidUI's built-in catch branch to use data-URL worker so we can disable
                // WebGL inside the worker's OffscreenCanvas without touching upstream source.
                throw new Error(
                    "Simulated WebGL-disabled blob worker redirect",
                );
            }
            const prefix = "data:text/javascript;charset=utf-8,";
            if (urlStr.startsWith(prefix)) {
                const body = decodeURIComponent(urlStr.slice(prefix.length));
                const patchedUrl =
                    prefix + encodeURIComponent(workerNoWebglPrefix + body);
                return wrapWorker(new OrigWorker(patchedUrl, options));
            }
        }
        return wrapWorker(new OrigWorker(scriptURL, options));
    } as unknown as typeof Worker;
    PatchedWorker.prototype = OrigWorker.prototype;
    window.Worker = PatchedWorker;
}

const origDrawArrays = WebGLRenderingContext.prototype.drawArrays;
WebGLRenderingContext.prototype.drawArrays = function (mode, first, count) {
    const t0 = performance.now();
    const out = origDrawArrays.call(this, mode, first, count);
    webglStats.drawCalls += 1;
    webglStats.drawCpuMs.push(performance.now() - t0);
    return out;
};

const origTexImage2D = WebGLRenderingContext.prototype.texImage2D;
WebGLRenderingContext.prototype.texImage2D = function (...args: unknown[]) {
    webglStats.texUploads += 1;
    return (origTexImage2D as (...a: unknown[]) => void).apply(this, args);
};

const origCanvasWidthDesc = Object.getOwnPropertyDescriptor(
    HTMLCanvasElement.prototype,
    "width",
);
if (origCanvasWidthDesc?.get && origCanvasWidthDesc.set) {
    Object.defineProperty(HTMLCanvasElement.prototype, "width", {
        get() {
            return origCanvasWidthDesc.get!.call(this);
        },
        set(v: number) {
            const prev = origCanvasWidthDesc.get!.call(this);
            if (prev > 0 && prev !== v) {
                webglStats.canvasReallocs += 1;
            }
            origCanvasWidthDesc.set!.call(this, v);
        },
    });
}

// ---------- Host IPC abstraction (WKWebView & Chromium) ----------

let wkReqSeq = 0;
const wkPending = new Map<
    string,
    { resolve: (v: { ok: boolean; detail: string }) => void }
>();

window.__wkHostAck = (id, ok, detail) => {
    const item = wkPending.get(id);
    if (item) {
        wkPending.delete(id);
        item.resolve({ ok, detail });
    }
};

function detectEngine(): "wkwebview" | "chromium" | "preview" {
    const params = new URLSearchParams(window.location.search);
    const explicit = params.get("engine");
    if (explicit === "wkwebview" || explicit === "chromium") return explicit;
    if (params.get("mode") === "preview") return "preview";
    if (getWkCompareHandler()) return "wkwebview";
    if (window.__chromiumHostSnapshot) return "chromium";
    return "preview";
}

function hostLog(msg: string) {
    console.log(msg);
    getWkCompareHandler()?.postMessage({
        type: "log",
        text: msg,
    });
}

async function hostResize(width: number, height: number): Promise<void> {
    if (window.__chromiumHostResize) {
        await window.__chromiumHostResize(width, height);
        await waitFrames(2);
        return;
    }
    const wk = getWkCompareHandler();
    if (wk) {
        const id = `resize-${++wkReqSeq}`;
        await new Promise<{ ok: boolean; detail: string }>((resolve) => {
            wkPending.set(id, { resolve });
            wk.postMessage({
                type: "resize",
                id,
                width,
                height,
            });
        });
        await waitFrames(2);
    }
}

async function hostSnapshot(
    relPath: string,
    width: number,
    height: number,
): Promise<string> {
    if (window.__chromiumHostSnapshot) {
        return await window.__chromiumHostSnapshot(relPath, width, height);
    }
    const wk = getWkCompareHandler();
    if (wk) {
        const id = `snap-${++wkReqSeq}`;
        const res = await new Promise<{ ok: boolean; detail: string }>(
            (resolve) => {
                wkPending.set(id, { resolve });
                wk.postMessage({
                    type: "snapshot",
                    id,
                    relPath,
                    width,
                    height,
                    scale: 2,
                });
            },
        );
        if (!res.ok) {
            throw new Error(`WK snapshot failed for ${relPath}: ${res.detail}`);
        }
        return relPath;
    }
    return relPath;
}

function nextFrame(): Promise<number> {
    return new Promise((resolve) => requestAnimationFrame(resolve));
}

async function waitFrames(count: number): Promise<void> {
    for (let i = 0; i < count; i++) {
        await nextFrame();
    }
}

async function waitMs(ms: number): Promise<void> {
    await new Promise<void>((resolve) => window.setTimeout(resolve, ms));
}

const preloadCache = new Map<string, Promise<void>>();
function preloadImage(src: string): Promise<void> {
    let p = preloadCache.get(src);
    if (!p) {
        p = new Promise<void>((resolve, reject) => {
            const img = new Image();
            img.onload = () => resolve();
            img.onerror = () => reject(new Error(`Failed to preload ${src}`));
            img.src = src;
        });
        preloadCache.set(src, p);
    }
    return p;
}

function probeEnvInfo(
    engine: "wkwebview" | "chromium" | "preview",
): EngineEnvInfo {
    const c1 = document.createElement("canvas");
    const gl2 = c1.getContext("webgl2");
    const c2 = document.createElement("canvas");
    const gl1 = c2.getContext("webgl");
    const gl = gl2 || gl1;
    let vendor = "none";
    let renderer = "none";
    if (gl) {
        const ext = gl.getExtension("WEBGL_debug_renderer_info");
        vendor = String(
            ext
                ? gl.getParameter(ext.UNMASKED_VENDOR_WEBGL)
                : gl.getParameter(gl.VENDOR),
        );
        renderer = String(
            ext
                ? gl.getParameter(ext.UNMASKED_RENDERER_WEBGL)
                : gl.getParameter(gl.RENDERER),
        );
    }
    const softwareRenderer =
        /swiftshader|llvmpipe|software|mesa offscreen|basic render/i.test(
            renderer,
        ) || !gl;
    return {
        engine,
        userAgent: navigator.userAgent,
        dpr: window.devicePixelRatio || 1,
        webgl1: Boolean(gl1),
        webgl2: Boolean(gl2),
        offscreenCanvas: typeof OffscreenCanvas !== "undefined",
        vendor,
        renderer,
        softwareRenderer,
        colorSpace: "sRGB",
    };
}

function percentile(values: readonly number[], p: number): number {
    if (values.length === 0) return 0;
    const sorted = [...values].sort((a, b) => a - b);
    const idx = Math.min(
        sorted.length - 1,
        Math.max(0, Math.ceil((p / 100) * sorted.length) - 1),
    );
    return Number(sorted[idx].toFixed(3));
}

function round2(n: number): number {
    return Number(n.toFixed(2));
}

// ---------- Exact formal & LiquidUI scenes ----------

function FormalSampleAView({
    scene,
    viewport,
    intensity,
    layer,
    motionDx,
    dockExtraWidth,
}: {
    scene: SceneDescriptor;
    viewport: ViewportDescriptor;
    intensity: number;
    layer: CompareLayer;
    motionDx: number;
    dockExtraWidth: number;
}) {
    const wrapRef = useRef<HTMLDivElement>(null);

    // Synchronously set the wallpaper override BEFORE <Launchers /> renders so its initial
    // wallpaperArtworkSrc() call and useLayoutEffect S1 attachment receive the exact stress chart.
    window.__compareWallpaperOverride =
        scene.kind !== "wallpaper" ? `./${scene.bgFile}` : null;

    useLayoutEffect(() => {
        document.documentElement.dataset.theme = scene.appearance;
        document.documentElement.style.setProperty(
            "--window-controls-end",
            `${viewport.windowControlsEndPx + motionDx}px`,
        );
        applyDocumentGlassIntensity(intensity);
    }, [scene, viewport, intensity, motionDx]);

    useLayoutEffect(() => {
        if (!wrapRef.current) return;
        const dockEl = wrapRef.current.querySelector<HTMLElement>(
            '[data-drop-area="dock"]',
        );
        if (dockEl) {
            const baseW = dockShellWidth(3, viewport.layoutTier);
            dockEl.style.width = `${baseW + dockExtraWidth}px`;
        }
    }, [dockExtraWidth, viewport.layoutTier]);

    const snapshot = makeFictionalSnapshot(
        scene.wallpaper,
        scene.appearance,
        intensity,
    );

    return (
        <div
            ref={wrapRef}
            data-compare-stage-root="true"
            data-compare-layer={layer}
            style={{
                width: viewport.width,
                height: viewport.height,
                overflow: "hidden",
                position: "relative",
            }}
        >
            <Theme theme={neutralTheme} mode={scene.appearance}>
                <InternationalizationProvider
                    locale="zh-CN"
                    messages={{ "zh-CN": chinese }}
                >
                    <LayerProvider>
                        <Launchers
                            key={`${scene.id}-${viewport.id}`}
                            snapshot={snapshot}
                            execute={async () => true}
                            compact={viewport.compact}
                            layoutTier={viewport.layoutTier}
                            onOpenPalette={() => {}}
                            onRequestLogout={() => {}}
                        />
                    </LayerProvider>
                </InternationalizationProvider>
            </Theme>
        </div>
    );
}

function LiquidUISampleBView({
    scene,
    viewport,
    material,
    layer,
    motionDx,
    dockExtraWidth,
    onMounted,
}: {
    scene: SceneDescriptor;
    viewport: ViewportDescriptor;
    material: LiquidUIMaterial;
    layer: CompareLayer;
    motionDx: number;
    dockExtraWidth: number;
    onMounted?: (
        mounted: MountedLiquidUIScene | null,
        err: string | null,
    ) => void;
}) {
    const rootRef = useRef<HTMLDivElement>(null);
    const leftPillRef = useRef<HTMLDivElement>(null);
    const rightPillRef = useRef<HTMLDivElement>(null);
    const dockRef = useRef<HTMLDivElement>(null);
    const mountedRef = useRef<MountedLiquidUIScene | null>(null);
    const onMountedRef = useRef(onMounted);
    onMountedRef.current = onMounted;
    const [fallback, setFallback] = useState(false);

    const dockSlotHalfGap = TIER_DOCK_HALF_GAP[viewport.layoutTier];
    const dockTargetWidth =
        dockShellWidth(3, viewport.layoutTier) + dockExtraWidth;

    useLayoutEffect(() => {
        document.documentElement.dataset.theme = scene.appearance;
        document.documentElement.style.setProperty(
            "--window-controls-end",
            `${viewport.windowControlsEndPx + motionDx}px`,
        );
    }, [scene.appearance, viewport.windowControlsEndPx, motionDx]);

    useEffect(() => {
        let cancelled = false;
        const rootEl = rootRef.current;
        const leftEl = leftPillRef.current;
        const rightEl = rightPillRef.current;
        const dockEl = dockRef.current;
        if (!rootEl || !leftEl || !rightEl || !dockEl) return;

        setFallback(false);
        void mountLiquidUIScene({
            moduleUrl: LIQUIDUI_MODULE_URL,
            root: rootEl,
            material,
            appearance: scene.appearance,
            telemetry: true,
            targets: [
                {
                    id: "topbar-left",
                    element: leftEl,
                    radius: "capsule",
                    roomy: true,
                },
                {
                    id: "topbar-right",
                    element: rightEl,
                    radius: "capsule",
                    roomy: true,
                },
                {
                    id: "dock",
                    element: dockEl,
                    radius: 28,
                    roomy: true,
                },
            ],
        })
            .then((mounted) => {
                if (cancelled) {
                    mounted.destroy();
                    return;
                }
                mountedRef.current = mounted;
                if (mounted.scene.error) {
                    setFallback(true);
                }
                onMountedRef.current?.(mounted, mounted.scene.error);
            })
            .catch((err) => {
                if (cancelled) return;
                setFallback(true);
                onMountedRef.current?.(null, String(err));
            });

        return () => {
            cancelled = true;
            if (mountedRef.current) {
                mountedRef.current.destroy();
                mountedRef.current = null;
            }
            onMountedRef.current?.(null, null);
        };
        // Mount once per (scene, viewport, material) combination
    }, [scene.id, viewport.id, material]);

    useEffect(() => {
        if (mountedRef.current) {
            mountedRef.current.scene.requestFrame();
        }
    }, [motionDx, dockExtraWidth]);

    const bgUrl = `./${scene.bgFile}`;

    return (
        <div
            ref={rootRef}
            data-compare-stage-root="true"
            data-compare-layer={layer}
            style={{
                width: viewport.width,
                height: viewport.height,
                overflow: "hidden",
                position: "relative",
                backgroundColor:
                    scene.appearance === "dark" ? "#111317" : "#eef0f3",
            }}
        >
            {/* Full-bleed cover image identical to CSS background-size: cover; background-position: center */}
            {layer !== "mask" && (
                <img
                    src={bgUrl}
                    alt=""
                    aria-hidden="true"
                    style={{
                        position: "absolute",
                        inset: 0,
                        width: "100%",
                        height: "100%",
                        objectFit: "cover",
                        objectPosition: "center",
                        pointerEvents: "none",
                        zIndex: 0,
                        display: "block",
                    }}
                />
            )}
            <Theme theme={neutralTheme} mode={scene.appearance}>
                <InternationalizationProvider
                    locale="zh-CN"
                    messages={{ "zh-CN": chinese }}
                >
                    <LayerProvider>
                        <VStack
                            data-layout-tier={viewport.layoutTier}
                            height="100%"
                            gap={0}
                            padding={0}
                            style={{
                                position: "relative",
                                zIndex: 1,
                                minHeight: 0,
                            }}
                        >
                            <Toolbar
                                label="桌面"
                                data-single-row-toolbar=""
                                style={{
                                    paddingBlockStart: "0px",
                                    paddingInlineStart: "0px",
                                    paddingInlineEnd: "0px",
                                }}
                                startContent={
                                    <HStack
                                        align="center"
                                        gap={2}
                                        style={{
                                            paddingInlineStart:
                                                "var(--window-controls-end, 0px)",
                                        }}
                                    >
                                        <HStack
                                            ref={leftPillRef}
                                            align="center"
                                            gap={0.5}
                                            data-compare-b-pill="true"
                                            data-compare-pill-id="topbar-left"
                                            data-compare-fallback={
                                                fallback ? "true" : undefined
                                            }
                                        >
                                            {viewport.compact ? (
                                                <IconButton
                                                    icon={
                                                        <Icon
                                                            icon={
                                                                MagnifyingGlassIcon
                                                            }
                                                        />
                                                    }
                                                    label="搜索"
                                                    variant="ghost"
                                                    onClick={() => {}}
                                                />
                                            ) : (
                                                <Button
                                                    label="搜索"
                                                    variant="ghost"
                                                    size="sm"
                                                    icon={
                                                        <Icon
                                                            icon={
                                                                MagnifyingGlassIcon
                                                            }
                                                        />
                                                    }
                                                    endContent={
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                        >
                                                            ⌘K
                                                        </Text>
                                                    }
                                                    onClick={() => {}}
                                                />
                                            )}
                                        </HStack>
                                    </HStack>
                                }
                                endContent={
                                    <HStack
                                        ref={rightPillRef}
                                        align="center"
                                        gap={0.5}
                                        data-compare-b-pill="true"
                                        data-compare-pill-id="topbar-right"
                                        data-compare-fallback={
                                            fallback ? "true" : undefined
                                        }
                                        style={{
                                            minWidth: 0,
                                            maxWidth: "100%",
                                        }}
                                    >
                                        <IconButton
                                            icon={
                                                <Icon
                                                    icon={RectangleStackIcon}
                                                />
                                            }
                                            label="后台应用"
                                            variant="ghost"
                                            onClick={() => {}}
                                        />
                                        <DropdownMenu
                                            alignment="end"
                                            hasChevron
                                            button={{
                                                label: "示例用户",
                                                variant: "ghost",
                                                size: "sm",
                                                style: {
                                                    maxWidth: viewport.compact
                                                        ? "min(10rem, 46vw)"
                                                        : "13.75rem",
                                                    minWidth: 0,
                                                },
                                                icon: (
                                                    <Avatar
                                                        name="示例用户"
                                                        size={20}
                                                        tooltip={false}
                                                    />
                                                ),
                                            }}
                                            items={[
                                                {
                                                    id: "settings",
                                                    label: "打开设置",
                                                    icon: (
                                                        <Icon
                                                            icon={Cog6ToothIcon}
                                                        />
                                                    ),
                                                    onClick: () => {},
                                                },
                                                {
                                                    id: "logout",
                                                    label: "退出登录",
                                                    icon: (
                                                        <Icon
                                                            icon={
                                                                ArrowRightStartOnRectangleIcon
                                                            }
                                                        />
                                                    ),
                                                    variant: "destructive",
                                                    onClick: () => {},
                                                },
                                            ]}
                                        />
                                    </HStack>
                                }
                            />

                            <VStack
                                gap={3}
                                style={{
                                    flex: 1,
                                    minHeight: 0,
                                    paddingBlockStart: "var(--spacing-3)",
                                    paddingBlockEnd: "var(--spacing-3)",
                                    paddingInlineStart: "var(--spacing-3)",
                                    paddingInlineEnd: "var(--spacing-3)",
                                }}
                            >
                                <VStack style={{ flex: 1, minHeight: 0 }} />
                                <HStack
                                    justify="center"
                                    paddingBlockEnd={2}
                                    width="100%"
                                    style={{ overflow: "visible" }}
                                >
                                    <Card
                                        ref={dockRef}
                                        role="group"
                                        aria-label="Dock"
                                        padding={2}
                                        variant="transparent"
                                        elevation="med"
                                        maxWidth="100%"
                                        data-compare-b-dock="true"
                                        data-compare-fallback={
                                            fallback ? "true" : undefined
                                        }
                                        style={
                                            {
                                                width: `${dockTargetWidth}px`,
                                                overflow: "visible",
                                                "--dock-slot-half-gap": `${dockSlotHalfGap}px`,
                                            } as React.CSSProperties
                                        }
                                    >
                                        <HStack
                                            justify="center"
                                            align="end"
                                            gap={0}
                                            wrap="nowrap"
                                            width="100%"
                                            paddingBlockStart={2}
                                            style={{
                                                minHeight:
                                                    "calc(60px + var(--spacing-4))",
                                                overflow: "visible",
                                            }}
                                        >
                                            {FICTIONAL_APPS.map((app, idx) => (
                                                <VStack
                                                    key={app.id}
                                                    align="center"
                                                    width={DOCK_ICON_SIZE}
                                                    style={{
                                                        flex: `0 0 ${DOCK_ICON_SIZE}px`,
                                                        minWidth: 0,
                                                        marginInline: `${dockSlotHalfGap}px`,
                                                    }}
                                                >
                                                    <VStack
                                                        align="center"
                                                        gap={1}
                                                        style={{ minWidth: 0 }}
                                                    >
                                                        <Button
                                                            data-launcher-button=""
                                                            label={app.name}
                                                            variant="ghost"
                                                            elevation="low"
                                                            width={
                                                                DOCK_ICON_SIZE
                                                            }
                                                            style={{
                                                                height: DOCK_ICON_SIZE,
                                                                padding: 0,
                                                            }}
                                                            onClick={() => {}}
                                                        >
                                                            <AppArtwork
                                                                app={app}
                                                                size={
                                                                    DOCK_ICON_SIZE
                                                                }
                                                            />
                                                        </Button>
                                                        <HStack
                                                            aria-hidden="true"
                                                            width={4}
                                                            height={4}
                                                            data-dock-indicator={
                                                                idx === 0
                                                                    ? "active"
                                                                    : undefined
                                                            }
                                                            style={{
                                                                opacity:
                                                                    idx === 0
                                                                        ? 1
                                                                        : 0,
                                                            }}
                                                        />
                                                    </VStack>
                                                </VStack>
                                            ))}
                                        </HStack>
                                    </Card>
                                </HStack>
                            </VStack>
                        </VStack>
                    </LayerProvider>
                </InternationalizationProvider>
            </Theme>
        </div>
    );
}

// ---------- DOM Geometry measurement ----------

function findTextNodeRect(
    root: Element,
    needle: string,
): { rect: MeasuredRect; color: string; fontSizePx: number | null } | null {
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    let node: Node | null;
    while ((node = walker.nextNode())) {
        const text = node.textContent?.trim();
        if (text === needle) {
            const range = document.createRange();
            range.selectNodeContents(node);
            const r = range.getBoundingClientRect();
            const parentEl = node.parentElement;
            const cs = parentEl ? getComputedStyle(parentEl) : null;
            if (r.width > 0 && r.height > 0) {
                return {
                    rect: {
                        x: round2(r.left),
                        y: round2(r.top),
                        w: round2(r.width),
                        h: round2(r.height),
                    },
                    color: cs?.color ?? "",
                    fontSizePx: cs
                        ? round2(parseFloat(cs.fontSize) || 0)
                        : null,
                };
            }
        }
    }
    return null;
}

function measureStageGeometry(
    stageEl: HTMLElement,
    viewport: ViewportDescriptor,
    family: "A" | "B",
): ViewportGeometryReport {
    const pillSelector =
        family === "A"
            ? '[data-liquid-glass="true"]'
            : '[data-compare-b-pill="true"]';
    const dockSelector =
        family === "A"
            ? '[data-drop-area="dock"]'
            : '[data-compare-b-dock="true"]';

    const pillEls = Array.from(
        stageEl.querySelectorAll<HTMLElement>(pillSelector),
    );
    const dockEl = stageEl.querySelector<HTMLElement>(dockSelector);
    if (pillEls.length < 2 || !dockEl) {
        throw new Error(
            `Expected >= 2 topbar pills and dock in family ${family}, got pills=${pillEls.length}, dock=${Boolean(dockEl)}`,
        );
    }

    const leftPill = pillEls[0];
    const rightPill = pillEls[1];

    const toPill = (
        id: string,
        el: HTMLElement,
        iconMode?: "none" | "wide3" | "narrow3",
    ): MeasuredPillGeometry => {
        const r = el.getBoundingClientRect();
        const cs = getComputedStyle(el);
        const rawRadius = parseFloat(cs.borderTopLeftRadius) || r.height * 0.5;
        return {
            id,
            x: round2(r.left),
            y: round2(r.top),
            w: round2(r.width),
            h: round2(r.height),
            radius: round2(
                Math.min(rawRadius, Math.min(r.width, r.height) * 0.5),
            ),
            iconMode,
        };
    };

    const pills: MeasuredPillGeometry[] = [
        toPill("topbar-left", leftPill, "none"),
        toPill("topbar-right", rightPill, "none"),
        toPill("dock", dockEl, viewport.compact ? "narrow3" : "wide3"),
    ];

    const elements: MeasuredElementGeometry[] = [];

    // Left pill elements
    const leftSvg = leftPill.querySelector("svg");
    if (leftSvg) {
        const r = leftSvg.getBoundingClientRect();
        const cs = getComputedStyle(leftSvg);
        elements.push({
            id: "search-icon",
            pillId: "topbar-left",
            role: "icon",
            minContrast: 3.0,
            label: "搜索图标",
            x: round2(r.left),
            y: round2(r.top),
            w: round2(r.width),
            h: round2(r.height),
            fontSizePx: null,
            computedColor: cs.color,
        });
    }
    if (!viewport.compact) {
        const searchText = findTextNodeRect(leftPill, "搜索");
        if (searchText) {
            elements.push({
                id: "search-label",
                pillId: "topbar-left",
                role: "text",
                minContrast: 4.5,
                label: "搜索",
                ...searchText.rect,
                fontSizePx: searchText.fontSizePx,
                computedColor: searchText.color,
            });
        }
        const kbdText = findTextNodeRect(leftPill, "⌘K");
        if (kbdText) {
            elements.push({
                id: "search-shortcut",
                pillId: "topbar-left",
                role: "secondary-text",
                minContrast: 4.5,
                label: "⌘K",
                ...kbdText.rect,
                fontSizePx: kbdText.fontSizePx,
                computedColor: kbdText.color,
            });
        }
    }

    // Right pill elements (present on both wide and narrow!)
    const rightPillRect = rightPill.getBoundingClientRect();
    const visibleRightSvgs = Array.from(
        rightPill.querySelectorAll("svg"),
    ).filter((svg) => {
        const r = svg.getBoundingClientRect();
        return (
            r.width > 1 &&
            r.height > 1 &&
            r.left >= rightPillRect.left - 1 &&
            r.right <= rightPillRect.right + 1
        );
    });
    if (visibleRightSvgs[0]) {
        const r = visibleRightSvgs[0].getBoundingClientRect();
        const cs = getComputedStyle(visibleRightSvgs[0]);
        elements.push({
            id: "overview-icon",
            pillId: "topbar-right",
            role: "icon",
            minContrast: 3.0,
            label: "后台应用图标",
            x: round2(r.left),
            y: round2(r.top),
            w: round2(r.width),
            h: round2(r.height),
            fontSizePx: null,
            computedColor: cs.color,
        });
    }
    const avatarEl = rightPill.querySelector<HTMLElement>(".astryx-avatar");
    if (avatarEl) {
        const r = avatarEl.getBoundingClientRect();
        if (r.width > 0 && r.height > 0) {
            elements.push({
                id: "user-avatar",
                pillId: "topbar-right",
                role: "avatar",
                minContrast: null,
                label: "用户头像",
                x: round2(r.left),
                y: round2(r.top),
                w: round2(r.width),
                h: round2(r.height),
                fontSizePx: null,
                computedColor: getComputedStyle(avatarEl).backgroundColor,
            });
        }
    }
    const userText = findTextNodeRect(rightPill, "示例用户");
    if (userText) {
        elements.push({
            id: "user-name",
            pillId: "topbar-right",
            role: "text",
            minContrast: 4.5,
            label: "示例用户",
            ...userText.rect,
            fontSizePx: userText.fontSizePx,
            computedColor: userText.color,
        });
    }
    if (visibleRightSvgs.length >= 2) {
        const chevron = visibleRightSvgs[visibleRightSvgs.length - 1];
        const r = chevron.getBoundingClientRect();
        const cs = getComputedStyle(chevron);
        elements.push({
            id: "user-chevron",
            pillId: "topbar-right",
            role: "icon",
            minContrast: 3.0,
            label: "用户下拉箭头",
            x: round2(r.left),
            y: round2(r.top),
            w: round2(r.width),
            h: round2(r.height),
            fontSizePx: null,
            computedColor: cs.color,
        });
    }

    return {
        viewportId: viewport.id,
        width: viewport.width,
        height: viewport.height,
        pills,
        elements,
    };
}

function maxPillGeometryDelta(
    ref: ViewportGeometryReport,
    other: ViewportGeometryReport,
): number {
    let maxD = 0;
    for (const rp of ref.pills) {
        const op = other.pills.find((p) => p.id === rp.id);
        if (!op) return 999;
        maxD = Math.max(
            maxD,
            Math.abs(rp.x - op.x),
            Math.abs(rp.y - op.y),
            Math.abs(rp.w - op.w),
            Math.abs(rp.h - op.h),
        );
    }
    return round2(maxD);
}

// ---------- Automated Capture & Benchmark Runner ----------

async function waitForFormalS1Ready(
    container: HTMLElement,
    timeoutMs = 5000,
): Promise<{ webglActive: boolean; canvasCount: number }> {
    const t0 = performance.now();
    while (performance.now() - t0 < timeoutMs) {
        const pills = Array.from(
            container.querySelectorAll<HTMLElement>(
                '[data-liquid-glass="true"]',
            ),
        );
        const dock = container.querySelector<HTMLElement>(
            '[data-drop-area="dock"]',
        );
        const topCanvas = container.querySelector<HTMLCanvasElement>(
            "[data-liquid-glass-canvas]",
        );
        const dockCanvas = container.querySelector<HTMLCanvasElement>(
            "[data-dock-liquid-glass]",
        );
        const allPillsActive =
            pills.length >= 2 &&
            pills.every((p) => p.dataset.glassSurface === "webgl");
        const dockActive = dock?.dataset.dockGlass === "webgl";
        if (
            allPillsActive &&
            dockActive &&
            topCanvas &&
            topCanvas.width > 0 &&
            topCanvas.style.display !== "none" &&
            dockCanvas &&
            dockCanvas.width > 0 &&
            dockCanvas.style.display !== "none"
        ) {
            await waitFrames(2);
            return {
                webglActive: true,
                canvasCount: container.querySelectorAll("canvas").length,
            };
        }
        await nextFrame();
    }
    return {
        webglActive: false,
        canvasCount: container.querySelectorAll("canvas").length,
    };
}

async function runAutomatedSuite(
    engine: "wkwebview" | "chromium",
): Promise<void> {
    const rootEl = document.getElementById("root")!;
    const reactRoot = createRoot(rootEl);
    const urlParams = new URLSearchParams(window.location.search);
    const runProfile =
        urlParams.get("profile") === "optics" ? "optics" : "full";
    const skipPerf = urlParams.get("skipPerf") === "1";

    try {
        const env = probeEnvInfo(engine);
        hostLog(
            `[COMPARE] Starting ${engine} suite (profile=${runProfile}, skipPerf=${skipPerf}, dpr=${env.dpr}, renderer=${env.renderer}, software=${env.softwareRenderer})`,
        );

        // Preload all 9 unique background images upfront
        const uniqueBgs = [...new Set(SCENES.map((s) => `./${s.bgFile}`))];
        await Promise.all(uniqueBgs.map((src) => preloadImage(src)));

        // Verify LiquidUI module availability
        let liquidUiAvailable = true;
        let liquidUiError: string | null = null;
        try {
            const resp = await fetch(LIQUIDUI_MODULE_URL);
            if (!resp.ok) {
                liquidUiAvailable = false;
                liquidUiError = `HTTP ${resp.status} fetching ${LIQUIDUI_MODULE_URL}`;
            }
        } catch (err) {
            liquidUiAvailable = false;
            liquidUiError = String(err);
        }

        const geometry = {} as Record<
            "wide" | "narrow",
            ViewportGeometryReport
        >;
        const captures: CaptureRecord[] = [];
        const initialColdBoot: Record<
            "a-35" | "b-regular" | "b-clear",
            {
                totalMs: number;
                firstPresentMs: number | null;
                marks: Array<{ name: string; startTimeMs: number }>;
            } | null
        > = { "a-35": null, "b-regular": null, "b-clear": null };

        const unmountAll = async () => {
            flushSync(() => {
                reactRoot.render(null);
            });
            await waitFrames(2);
        };

        // ---- Phase 1: Full-matrix captures for both viewports ----
        for (const viewport of VIEWPORTS) {
            await hostResize(viewport.width, viewport.height);

            // 1A. Measure formal A geometry & capture fixed high-contrast mask for A (records true first cold boot of A)
            const maskScene = SCENES[0];
            const coldAStart = performance.now();
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={maskScene}
                        viewport={viewport}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitForFormalS1Ready(rootEl);
            if (!initialColdBoot["a-35"]) {
                const ms = round2(performance.now() - coldAStart);
                initialColdBoot["a-35"] = {
                    totalMs: ms,
                    firstPresentMs: ms,
                    marks: [],
                };
            }
            const formalGeom = measureStageGeometry(rootEl, viewport, "A");
            geometry[viewport.id] = formalGeom;

            // Capture fixed mask for A (white backdrop + pure black foreground glyphs)
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={maskScene}
                        viewport={viewport}
                        intensity={35}
                        layer="mask"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitFrames(3);
            const maskRelA = `${engine}/mask-${viewport.id}-A.png`;
            await hostSnapshot(maskRelA, viewport.width, viewport.height);
            await unmountAll();

            // 1B. Capture Sample A (intensities 35, 0, 100) across ALL 12 scenes
            const aVariants: Array<{
                id: "a-35" | "a-0" | "a-100";
                intensity: number;
                variant: string;
            }> = [
                { id: "a-35", intensity: 35, variant: "S1 default (35)" },
                { id: "a-0", intensity: 0, variant: "S1 translucent (0)" },
                { id: "a-100", intensity: 100, variant: "S1 dense (100)" },
            ];

            for (const scene of SCENES) {
                for (const av of aVariants) {
                    flushSync(() => {
                        reactRoot.render(
                            <FormalSampleAView
                                scene={scene}
                                viewport={viewport}
                                intensity={av.intensity}
                                layer="full"
                                motionDx={0}
                                dockExtraWidth={0}
                            />,
                        );
                    });
                    const ready = await waitForFormalS1Ready(rootEl);
                    const curGeom = measureStageGeometry(rootEl, viewport, "A");
                    const deltaPx = maxPillGeometryDelta(formalGeom, curGeom);

                    const fullRel = `${engine}/${viewport.id}/${scene.id}/${av.id}-full.png`;
                    await hostSnapshot(
                        fullRel,
                        viewport.width,
                        viewport.height,
                    );

                    // Backdrop-only layer (same live WebGL surface, visibility:hidden on foreground)
                    flushSync(() => {
                        reactRoot.render(
                            <FormalSampleAView
                                scene={scene}
                                viewport={viewport}
                                intensity={av.intensity}
                                layer="backdrop"
                                motionDx={0}
                                dockExtraWidth={0}
                            />,
                        );
                    });
                    await waitFrames(3);
                    const backdropRel = `${engine}/${viewport.id}/${scene.id}/${av.id}-backdrop.png`;
                    await hostSnapshot(
                        backdropRel,
                        viewport.width,
                        viewport.height,
                    );

                    captures.push({
                        sceneId: scene.id,
                        sceneKind: scene.kind,
                        heldOut:
                            scene.kind === "wallpaper" &&
                            scene.wallpaper === HELD_OUT_WALLPAPER_ID,
                        appearance: scene.appearance,
                        viewportId: viewport.id,
                        width: viewport.width,
                        height: viewport.height,
                        sampleId: av.id,
                        family: "A",
                        variant: av.variant,
                        fullImage: fullRel,
                        backdropImage: backdropRel,
                        maskImage: maskRelA,
                        webglActive: ready.webglActive,
                        fallbackReason: ready.webglActive
                            ? null
                            : "S1 WebGL inactive",
                        canvasCount: ready.canvasCount,
                        geometryDeltaMaxPx: deltaPx,
                    });
                    await unmountAll();
                }
            }

            // 1C. Capture Sample B (LiquidUI Mac Regular & Clear) across ALL 12 scenes
            if (liquidUiAvailable) {
                let bMaskCaptured = false;
                const maskRelB = `${engine}/mask-${viewport.id}-B.png`;

                const bVariants: Array<{
                    id: "b-regular" | "b-clear";
                    material: LiquidUIMaterial;
                    variant: string;
                }> = [
                    {
                        id: "b-regular",
                        material: "regular",
                        variant: "LiquidUI Mac Regular",
                    },
                    {
                        id: "b-clear",
                        material: "clear",
                        variant: "LiquidUI Mac Clear",
                    },
                ];

                for (const scene of SCENES) {
                    for (const bv of bVariants) {
                        let mountedHandle: MountedLiquidUIScene | null = null;
                        let mountErr: string | null = null;
                        const onMounted = (
                            m: MountedLiquidUIScene | null,
                            err: string | null,
                        ) => {
                            mountedHandle = m;
                            mountErr = err;
                        };

                        const coldBStart = performance.now();
                        flushSync(() => {
                            reactRoot.render(
                                <LiquidUISampleBView
                                    scene={scene}
                                    viewport={viewport}
                                    material={bv.material}
                                    layer="full"
                                    motionDx={0}
                                    dockExtraWidth={0}
                                    onMounted={onMounted}
                                />,
                            );
                        });

                        // Wait for mount callback
                        const waitStart = performance.now();
                        while (
                            !mountedHandle &&
                            !mountErr &&
                            performance.now() - waitStart < 5000
                        ) {
                            await waitMs(20);
                        }
                        if (mountedHandle) {
                            await (
                                mountedHandle as MountedLiquidUIScene
                            ).waitDrawn(8000);
                            if (!initialColdBoot[bv.id]) {
                                const totalMs = round2(
                                    performance.now() - coldBStart,
                                );
                                const d0 = (
                                    mountedHandle as MountedLiquidUIScene
                                ).getDiagnostics();
                                const sMark = d0.marks.find(
                                    (m) => m.name === "liquid-glass:scene",
                                );
                                const pMark = d0.marks.find(
                                    (m) =>
                                        m.name === "liquid-glass:first-present",
                                );
                                initialColdBoot[bv.id] = {
                                    totalMs,
                                    firstPresentMs:
                                        sMark && pMark
                                            ? round2(
                                                  pMark.startTimeMs -
                                                      sMark.startTimeMs,
                                              )
                                            : null,
                                    marks: d0.marks,
                                };
                            }
                            // Allow LiquidUI's adaptive readability transition (0.35s delay + 0.5s cross-fade)
                            // to fully settle before capturing steady-state full & backdrop frames.
                            await waitMs(950);
                            await waitFrames(3);
                        }
                        const diag = mountedHandle
                            ? (
                                  mountedHandle as MountedLiquidUIScene
                              ).getDiagnostics()
                            : undefined;
                        const bGeom = measureStageGeometry(
                            rootEl,
                            viewport,
                            "B",
                        );
                        const deltaPx = maxPillGeometryDelta(formalGeom, bGeom);

                        const fullRel = `${engine}/${viewport.id}/${scene.id}/${bv.id}-full.png`;
                        await hostSnapshot(
                            fullRel,
                            viewport.width,
                            viewport.height,
                        );

                        // Backdrop-only layer (foreground hidden without altering glass)
                        flushSync(() => {
                            reactRoot.render(
                                <LiquidUISampleBView
                                    scene={scene}
                                    viewport={viewport}
                                    material={bv.material}
                                    layer="backdrop"
                                    motionDx={0}
                                    dockExtraWidth={0}
                                    onMounted={onMounted}
                                />,
                            );
                        });
                        await waitFrames(4);
                        const backdropRel = `${engine}/${viewport.id}/${scene.id}/${bv.id}-backdrop.png`;
                        await hostSnapshot(
                            backdropRel,
                            viewport.width,
                            viewport.height,
                        );

                        if (!bMaskCaptured) {
                            flushSync(() => {
                                reactRoot.render(
                                    <LiquidUISampleBView
                                        scene={scene}
                                        viewport={viewport}
                                        material={bv.material}
                                        layer="mask"
                                        motionDx={0}
                                        dockExtraWidth={0}
                                        onMounted={onMounted}
                                    />,
                                );
                            });
                            await waitFrames(3);
                            await hostSnapshot(
                                maskRelB,
                                viewport.width,
                                viewport.height,
                            );
                            bMaskCaptured = true;
                        }

                        const webglActive = Boolean(
                            diag &&
                            !diag.error &&
                            diag.enteredCount >= 3 &&
                            diag.canvasCount >= 3,
                        );
                        captures.push({
                            sceneId: scene.id,
                            sceneKind: scene.kind,
                            heldOut:
                                scene.kind === "wallpaper" &&
                                scene.wallpaper === HELD_OUT_WALLPAPER_ID,
                            appearance: scene.appearance,
                            viewportId: viewport.id,
                            width: viewport.width,
                            height: viewport.height,
                            sampleId: bv.id,
                            family: "B",
                            variant: bv.variant,
                            fullImage: fullRel,
                            backdropImage: backdropRel,
                            maskImage: maskRelB,
                            webglActive,
                            fallbackReason:
                                mountErr ??
                                diag?.error ??
                                (webglActive
                                    ? null
                                    : "LiquidUI surfaces not entered"),
                            canvasCount: diag?.canvasCount ?? 0,
                            geometryDeltaMaxPx: deltaPx,
                            liquidUiDiagnostics: diag,
                        });

                        await unmountAll();
                        const leftover = document.querySelectorAll(
                            "canvas[data-lg-canvas]",
                        ).length;
                        if (leftover > 0) {
                            hostLog(
                                `[COMPARE] WARN: ${leftover} leftover LiquidUI canvases after unmount`,
                            );
                        }
                    }
                }
            }

            // 1D. Capture Candidate D single-factor variants (only in full profile; optics profile keeps text untouched)
            if (runProfile === "full") {
                for (const scene of SCENES) {
                    if (scene.kind === "optics") continue;
                    for (const dv of CANDIDATE_VARIANTS) {
                        const snap = makeFictionalSnapshot(
                            scene.wallpaper,
                            scene.appearance,
                            35,
                        );
                        flushSync(() => {
                            reactRoot.render(
                                <CandidateDesktopView
                                    variant={dv.id}
                                    scene={scene}
                                    viewport={viewport}
                                    snapshot={snap}
                                    layer="full"
                                    motionDx={0}
                                    dockExtraWidth={0}
                                />,
                            );
                        });
                        const ready = await waitForFormalS1Ready(rootEl);
                        const curGeom = measureStageGeometry(
                            rootEl,
                            viewport,
                            "A",
                        );
                        const deltaPx = maxPillGeometryDelta(
                            formalGeom,
                            curGeom,
                        );

                        const fullRel = `${engine}/${viewport.id}/${scene.id}/${dv.id}-full.png`;
                        await hostSnapshot(
                            fullRel,
                            viewport.width,
                            viewport.height,
                        );

                        flushSync(() => {
                            reactRoot.render(
                                <CandidateDesktopView
                                    variant={dv.id}
                                    scene={scene}
                                    viewport={viewport}
                                    snapshot={snap}
                                    layer="backdrop"
                                    motionDx={0}
                                    dockExtraWidth={0}
                                />,
                            );
                        });
                        await waitFrames(3);
                        const backdropRel = `${engine}/${viewport.id}/${scene.id}/${dv.id}-backdrop.png`;
                        await hostSnapshot(
                            backdropRel,
                            viewport.width,
                            viewport.height,
                        );

                        captures.push({
                            sceneId: scene.id,
                            sceneKind: scene.kind,
                            heldOut:
                                scene.kind === "wallpaper" &&
                                scene.wallpaper === HELD_OUT_WALLPAPER_ID,
                            appearance: scene.appearance,
                            viewportId: viewport.id,
                            width: viewport.width,
                            height: viewport.height,
                            sampleId: dv.id,
                            family: "D",
                            variant: dv.label,
                            fullImage: fullRel,
                            backdropImage: backdropRel,
                            maskImage: maskRelA,
                            webglActive: ready.webglActive,
                            fallbackReason: ready.webglActive
                                ? null
                                : `Candidate ${dv.id} WebGL inactive`,
                            canvasCount: ready.canvasCount,
                            geometryDeltaMaxPx: deltaPx,
                        });
                        await unmountAll();
                    }
                }
            }
            hostLog(
                `[COMPARE] Completed captures for viewport=${viewport.id} (${captures.length} records so far)`,
            );
        }

        // ---- Phase 2: Simulated WebGL-disabled fallback checks ----
        const wideVp = VIEWPORTS[0];
        const fallbackScene = SCENES[0];
        await hostResize(wideVp.width, wideVp.height);
        const fallbackChecks: WebglFallbackCheckRecord[] = [];

        blockAllWebGL = true;
        try {
            // A fallback
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={fallbackScene}
                        viewport={wideVp}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitFrames(6);
            const aSnap = `${engine}/fallback-a-35.png`;
            await hostSnapshot(aSnap, wideVp.width, wideVp.height);
            const aActivePills = rootEl.querySelectorAll(
                '[data-glass-surface="webgl"]',
            ).length;
            const aVisibleCanvas = Array.from(
                rootEl.querySelectorAll<HTMLCanvasElement>("canvas"),
            ).filter((c) => c.style.display !== "none").length;
            await unmountAll();
            fallbackChecks.push({
                sampleId: "a-35",
                webglActive: aActivePills > 0,
                fallbackDetected: aActivePills === 0 && aVisibleCanvas === 0,
                canvasCount: aVisibleCanvas,
                error: null,
                snapshotImage: aSnap,
                remainingCanvasesAfterTeardown:
                    document.querySelectorAll("canvas").length,
            });

            // B fallback: evict any idle pooled LiquidUI worker via pagehide first so a fresh worker
            // boots under simulated WebGL-disabled conditions.
            if (liquidUiAvailable) {
                window.dispatchEvent(new Event("pagehide"));
                await waitMs(120);
                let bMounted: MountedLiquidUIScene | null = null;
                let bErr: string | null = null;
                flushSync(() => {
                    reactRoot.render(
                        <LiquidUISampleBView
                            scene={fallbackScene}
                            viewport={wideVp}
                            material="regular"
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                            onMounted={(m, e) => {
                                bMounted = m;
                                bErr = e;
                            }}
                        />,
                    );
                });
                await waitMs(1500);
                if (bMounted) {
                    await (bMounted as MountedLiquidUIScene).waitDrawn(2000);
                }
                await waitFrames(3);
                const diag = bMounted
                    ? (bMounted as MountedLiquidUIScene).getDiagnostics()
                    : null;
                const bSnap = `${engine}/fallback-b-regular.png`;
                await hostSnapshot(bSnap, wideVp.width, wideVp.height);
                const activeCount = diag?.enteredCount ?? 0;
                const errText = bErr ?? diag?.error ?? null;
                await unmountAll();
                window.dispatchEvent(new Event("pagehide"));
                await waitMs(80);
                fallbackChecks.push({
                    sampleId: "b-regular",
                    webglActive: activeCount > 0 && !errText,
                    fallbackDetected: activeCount === 0 || Boolean(errText),
                    canvasCount: diag?.canvasCount ?? 0,
                    error: errText,
                    snapshotImage: bSnap,
                    remainingCanvasesAfterTeardown:
                        document.querySelectorAll("canvas").length,
                });
            }

            // D candidates no-WebGL fallback (full profile only)
            if (runProfile === "full") {
                for (const dv of CANDIDATE_VARIANTS) {
                    const snap = makeFictionalSnapshot(
                        fallbackScene.wallpaper,
                        fallbackScene.appearance,
                        35,
                    );
                    flushSync(() => {
                        reactRoot.render(
                            <CandidateDesktopView
                                variant={dv.id}
                                scene={fallbackScene}
                                viewport={wideVp}
                                snapshot={snap}
                                layer="full"
                                motionDx={0}
                                dockExtraWidth={0}
                            />,
                        );
                    });
                    await waitFrames(6);
                    const dSnap = `${engine}/fallback-${dv.id}.png`;
                    await hostSnapshot(dSnap, wideVp.width, wideVp.height);
                    const dActivePills = rootEl.querySelectorAll(
                        '[data-glass-surface="webgl"]',
                    ).length;
                    const dVisibleCanvas = Array.from(
                        rootEl.querySelectorAll<HTMLCanvasElement>("canvas"),
                    ).filter((c) => c.style.display !== "none").length;
                    await unmountAll();
                    fallbackChecks.push({
                        sampleId: dv.id,
                        webglActive: dActivePills > 0,
                        fallbackDetected:
                            dActivePills === 0 && dVisibleCanvas === 0,
                        canvasCount: dVisibleCanvas,
                        error: null,
                        snapshotImage: dSnap,
                        remainingCanvasesAfterTeardown:
                            document.querySelectorAll("canvas").length,
                    });
                }
            }
        } finally {
            blockAllWebGL = false;
        }

        // ---- Phase 2B: Candidate D desktop-vs-Settings consistency, light/dark & a11y audit ----
        const candidateAudits: CandidateConsistencyAuditRecord[] = [];
        const heldOutDarkScene =
            SCENES.find((s) => s.id === `${HELD_OUT_WALLPAPER_ID}-dark`) ??
            SCENES[1];
        const heldOutLightScene =
            SCENES.find((s) => s.id === `${HELD_OUT_WALLPAPER_ID}-light`) ??
            SCENES[0];

        const readKbdAndPillStyles = (container: HTMLElement) => {
            const pill = container.querySelector<HTMLElement>(
                '[data-liquid-glass="true"]',
            );
            const kbdInfo = pill ? findTextNodeRect(pill, "⌘K") : null;
            return {
                kbdColor: kbdInfo?.color ?? "",
                pillBg: pill ? getComputedStyle(pill).backgroundColor : "",
            };
        };

        if (runProfile === "full") {
            for (const dv of CANDIDATE_VARIANTS) {
                hostLog(
                    `[COMPARE] Auditing Candidate ${dv.id} consistency & a11y on held-out ${HELD_OUT_WALLPAPER_ID}...`,
                );
                // 1. Desktop held-out dark baseline styles
                const darkSnap = makeFictionalSnapshot(
                    HELD_OUT_WALLPAPER_ID,
                    "dark",
                    35,
                );
                flushSync(() => {
                    reactRoot.render(
                        <CandidateDesktopView
                            variant={dv.id}
                            scene={heldOutDarkScene}
                            viewport={wideVp}
                            snapshot={darkSnap}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                await waitForFormalS1Ready(rootEl);
                const desktopDark = readKbdAndPillStyles(rootEl);

                // Light switch check on desktop
                const lightSnap = makeFictionalSnapshot(
                    HELD_OUT_WALLPAPER_ID,
                    "light",
                    35,
                );
                flushSync(() => {
                    reactRoot.render(
                        <CandidateDesktopView
                            variant={dv.id}
                            scene={heldOutLightScene}
                            viewport={wideVp}
                            snapshot={lightSnap}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                await waitForFormalS1Ready(rootEl);
                const desktopLight = readKbdAndPillStyles(rootEl);
                const lightDarkSwitchVerified =
                    desktopDark.kbdColor !== "" &&
                    desktopLight.kbdColor !== "" &&
                    desktopDark.kbdColor !== desktopLight.kbdColor;

                // Reduce motion 0 idle draws check
                flushSync(() => {
                    reactRoot.render(
                        <CandidateDesktopView
                            variant={dv.id}
                            scene={heldOutDarkScene}
                            viewport={wideVp}
                            snapshot={darkSnap}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                            reduceMotion={true}
                        />,
                    );
                });
                await waitForFormalS1Ready(rootEl);
                await waitMs(150);
                resetWebglStats();
                await waitMs(600);
                const reduceMotionZeroIdleDraws = webglStats.drawCalls === 0;
                await unmountAll();

                // 2. Formal Settings <AppearanceSection /> preview check (held-out dusk-dark)
                flushSync(() => {
                    reactRoot.render(
                        <CandidateSettingsPreviewView
                            variant={dv.id}
                            wallpaper={HELD_OUT_WALLPAPER_ID}
                            appearance="dark"
                        />,
                    );
                });
                const stWait0 = performance.now();
                let settingsWebglActive = false;
                while (performance.now() - stWait0 < 4000) {
                    const pills = Array.from(
                        rootEl.querySelectorAll<HTMLElement>(
                            '[data-glass-preview="true"] [data-liquid-glass="true"]',
                        ),
                    );
                    const cvs = rootEl.querySelector<HTMLCanvasElement>(
                        '[data-glass-preview="true"] [data-liquid-glass-canvas]',
                    );
                    if (
                        pills.length >= 2 &&
                        pills.every(
                            (p) => p.dataset.glassSurface === "webgl",
                        ) &&
                        cvs &&
                        cvs.width > 0 &&
                        cvs.style.display !== "none"
                    ) {
                        settingsWebglActive = true;
                        break;
                    }
                    await nextFrame();
                }
                await waitFrames(3);
                const settingsCanvasCount =
                    rootEl.querySelectorAll("canvas").length;
                const settingsDark = readKbdAndPillStyles(rootEl);
                const settingsSnapDark = `${engine}/audit-${dv.id}-settings-dark.png`;
                await hostSnapshot(settingsSnapDark, 720, 560);

                // 3. Reduce transparency fallback check on Settings preview
                flushSync(() => {
                    reactRoot.render(
                        <CandidateSettingsPreviewView
                            variant={dv.id}
                            wallpaper={HELD_OUT_WALLPAPER_ID}
                            appearance="dark"
                            reduceTransparency={true}
                        />,
                    );
                });
                await waitFrames(5);
                const rtStage = rootEl.querySelector<HTMLElement>(
                    '[data-glass-preview="true"]',
                );
                const rtVisibleCanvas = Array.from(
                    rootEl.querySelectorAll<HTMLCanvasElement>("canvas"),
                ).filter((c) => getComputedStyle(c).display !== "none").length;
                const rtBlocked = rtStage?.dataset.glassBlocked === "true";
                const rtPill = rootEl.querySelector<HTMLElement>(
                    '[data-glass-preview="true"] [data-liquid-glass="true"]',
                );
                const rtSolidBg = rtPill
                    ? getComputedStyle(rtPill).backgroundColor !==
                          "rgba(0, 0, 0, 0)" &&
                      getComputedStyle(rtPill).backgroundColor !== "transparent"
                    : false;
                const settingsSnapRt = `${engine}/audit-${dv.id}-settings-reduce-transparency.png`;
                await hostSnapshot(settingsSnapRt, 720, 560);
                const reduceTransparencyFallbackVerified =
                    rtBlocked && rtVisibleCanvas === 0 && rtSolidBg;

                // 4. High contrast fallback verification
                flushSync(() => {
                    reactRoot.render(
                        <CandidateSettingsPreviewView
                            variant={dv.id}
                            wallpaper={HELD_OUT_WALLPAPER_ID}
                            appearance="dark"
                            highContrastSimulated={true}
                        />,
                    );
                });
                await waitFrames(4);
                const hcVisibleCanvas = Array.from(
                    rootEl.querySelectorAll<HTMLCanvasElement>("canvas"),
                ).filter((c) => getComputedStyle(c).display !== "none").length;
                const highContrastFallbackVerified = hcVisibleCanvas === 0;

                await unmountAll();
                delete document.documentElement.dataset.reduceTransparency;
                delete document.documentElement.dataset.reduceMotion;

                const fbEntry = fallbackChecks.find(
                    (f) => f.sampleId === dv.id,
                );
                candidateAudits.push({
                    variant: dv.id,
                    label: dv.label,
                    singleFactorDescription: dv.singleFactorDescription,
                    heldOutWallpaper: HELD_OUT_WALLPAPER_ID,
                    desktopKbdColorDark: desktopDark.kbdColor,
                    settingsKbdColorDark: settingsDark.kbdColor,
                    desktopVsSettingsColorMatch:
                        desktopDark.kbdColor !== "" &&
                        desktopDark.kbdColor === settingsDark.kbdColor,
                    desktopPillBgDark: desktopDark.pillBg,
                    settingsPillBgDark: settingsDark.pillBg,
                    desktopVsSettingsSurfaceMatch:
                        desktopDark.pillBg === settingsDark.pillBg,
                    settingsPreviewWebglActive: settingsWebglActive,
                    settingsPreviewCanvasCount: settingsCanvasCount,
                    lightDarkSwitchVerified,
                    reduceTransparencyFallbackVerified,
                    highContrastFallbackVerified,
                    reduceMotionZeroIdleDraws,
                    noWebglFallbackVerified: Boolean(
                        fbEntry &&
                        !fbEntry.webglActive &&
                        fbEntry.fallbackDetected,
                    ),
                    settingsSnapshotDark: settingsSnapDark,
                    settingsSnapshotReduceTransparency: settingsSnapRt,
                    teardownZeroLeak:
                        document.querySelectorAll("canvas").length === 0 &&
                        getRetainedGlassImageCount() === 0,
                });
            }
        }

        // ---- Phase 3: Dual-engine cold-start, hot motion trajectories & 2s idle benchmarks ----
        const benchmarks: SamplePerfBenchmark[] = [];
        const benchScene = SCENES[0]; // forest-light 1280x800
        const ROUNDS = 3;
        const FRAMES_PER_ROUND = 45;

        if (!skipPerf) {
            // 3A. Formal S1 (A default 35)
            {
                hostLog(
                    `[PERF] Benchmarking A (S1 default 35) on ${engine}...`,
                );
                const coldTrials: ColdStartTrial[] = [];
                for (let t = 0; t < 3; t++) {
                    await unmountAll();
                    resetWebglStats();
                    const t0 = performance.now();
                    flushSync(() => {
                        reactRoot.render(
                            <FormalSampleAView
                                scene={benchScene}
                                viewport={wideVp}
                                intensity={35}
                                layer="full"
                                motionDx={0}
                                dockExtraWidth={0}
                            />,
                        );
                    });
                    const ready = await waitForFormalS1Ready(rootEl, 5000);
                    const totalMs = round2(performance.now() - t0);
                    coldTrials.push({
                        trial: t + 1,
                        totalMs,
                        firstPresentMs: totalMs,
                        firstDrawCpuMs:
                            webglStats.drawCpuMs.length > 0
                                ? Number(
                                      webglStats.drawCpuMs
                                          .reduce((a, b) => a + b, 0)
                                          .toFixed(3),
                                  )
                                : null,
                        settled: ready.webglActive,
                        marks: [],
                    });
                }

                // Keep mounted for hot motion tracks
                const tracks: MotionTrackStats[] = [];
                for (const track of ["topbar-motion", "dock-motion"] as const) {
                    const rafIntervals: number[] = [];
                    const scriptTimes: number[] = [];
                    let totalDraws = 0;
                    const allDrawCpu: number[] = [];
                    let totalReallocs = 0;
                    let totalTexUploads = 0;

                    for (let r = 0; r < ROUNDS; r++) {
                        resetWebglStats();
                        let prevTs = await nextFrame();
                        for (let f = 0; f < FRAMES_PER_ROUND; f++) {
                            const phase =
                                (f / (FRAMES_PER_ROUND - 1)) * Math.PI * 2;
                            const dx =
                                track === "topbar-motion"
                                    ? Math.round(Math.sin(phase) * 18)
                                    : 0;
                            const dw =
                                track === "dock-motion"
                                    ? Math.round(
                                          (1 - Math.cos(phase)) * 0.5 * 72,
                                      )
                                    : 0;
                            const s0 = performance.now();
                            flushSync(() => {
                                reactRoot.render(
                                    <FormalSampleAView
                                        scene={benchScene}
                                        viewport={wideVp}
                                        intensity={35}
                                        layer="full"
                                        motionDx={dx}
                                        dockExtraWidth={dw}
                                    />,
                                );
                            });
                            scriptTimes.push(performance.now() - s0);
                            const nowTs = await nextFrame();
                            rafIntervals.push(nowTs - prevTs);
                            prevTs = nowTs;
                        }
                        totalDraws += webglStats.drawCalls;
                        allDrawCpu.push(...webglStats.drawCpuMs);
                        totalReallocs += webglStats.canvasReallocs;
                        totalTexUploads += webglStats.texUploads;
                    }

                    // Reset to resting geometry
                    flushSync(() => {
                        reactRoot.render(
                            <FormalSampleAView
                                scene={benchScene}
                                viewport={wideVp}
                                intensity={35}
                                layer="full"
                                motionDx={0}
                                dockExtraWidth={0}
                            />,
                        );
                    });
                    await waitFrames(4);

                    tracks.push({
                        track,
                        rounds: ROUNDS,
                        framesPerRound: FRAMES_PER_ROUND,
                        rafMedianMs: percentile(rafIntervals, 50),
                        rafP95Ms: percentile(rafIntervals, 95),
                        rafMaxMs: percentile(rafIntervals, 100),
                        jankOver20ms: rafIntervals.filter((x) => x > 20).length,
                        mainScriptMedianMs: percentile(scriptTimes, 50),
                        mainScriptP95Ms: percentile(scriptTimes, 95),
                        drawCallsTotal: totalDraws,
                        drawCpuMedianMs:
                            allDrawCpu.length > 0
                                ? percentile(allDrawCpu, 50)
                                : null,
                        drawCpuP95Ms:
                            allDrawCpu.length > 0
                                ? percentile(allDrawCpu, 95)
                                : null,
                        canvasReallocs: totalReallocs,
                        texUploads: totalTexUploads,
                        workerPresentCount: null,
                        workerPresentIntervalMedianMs: null,
                        workerPresentIntervalP95Ms: null,
                        telemetryTotals: null,
                        workerTotals: null,
                    });
                }

                // 2s idle check
                await waitMs(250);
                resetWebglStats();
                await waitMs(2000);
                const idle2sDraws = webglStats.drawCalls;

                await unmountAll();
                benchmarks.push({
                    sampleId: "a-35",
                    family: "A",
                    variant: "S1 default (35)",
                    initialColdBootMs: initialColdBoot["a-35"]?.totalMs ?? null,
                    initialColdFirstPresentMs:
                        initialColdBoot["a-35"]?.firstPresentMs ?? null,
                    initialColdMarks: initialColdBoot["a-35"]?.marks ?? [],
                    coldStartTrials: coldTrials,
                    coldStartMedianMs: percentile(
                        coldTrials.map((c) => c.totalMs),
                        50,
                    ),
                    coldStartFirstPresentMedianMs: percentile(
                        coldTrials.map((c) => c.firstPresentMs ?? c.totalMs),
                        50,
                    ),
                    tracks,
                    idle2sDraws,
                    idle2sWorkerPresents: null,
                    idle2sFrameCallbacks: null,
                    teardownRemainingCanvases:
                        document.querySelectorAll("canvas").length,
                    teardownRetainedImages: getRetainedGlassImageCount(),
                });
            }

            // 3B. LiquidUI (Mac Regular & Clear)
            if (liquidUiAvailable) {
                for (const bv of [
                    {
                        id: "b-regular" as const,
                        material: "regular" as LiquidUIMaterial,
                        variant: "LiquidUI Mac Regular",
                    },
                    {
                        id: "b-clear" as const,
                        material: "clear" as LiquidUIMaterial,
                        variant: "LiquidUI Mac Clear",
                    },
                ]) {
                    hostLog(
                        `[PERF] Benchmarking ${bv.variant} on ${engine}...`,
                    );
                    const coldTrials: ColdStartTrial[] = [];
                    const activeBox: { current: MountedLiquidUIScene | null } =
                        {
                            current: null,
                        };

                    for (let t = 0; t < 3; t++) {
                        await unmountAll();
                        activeBox.current = null;
                        let errMsg: string | null = null;
                        const t0 = performance.now();
                        flushSync(() => {
                            reactRoot.render(
                                <LiquidUISampleBView
                                    scene={benchScene}
                                    viewport={wideVp}
                                    material={bv.material}
                                    layer="full"
                                    motionDx={0}
                                    dockExtraWidth={0}
                                    onMounted={(m, e) => {
                                        activeBox.current = m;
                                        errMsg = e;
                                    }}
                                />,
                            );
                        });
                        const w0 = performance.now();
                        while (
                            !activeBox.current &&
                            !errMsg &&
                            performance.now() - w0 < 5000
                        ) {
                            await waitMs(10);
                        }
                        let settled = false;
                        const mountedNow =
                            activeBox.current as MountedLiquidUIScene | null;
                        if (mountedNow) {
                            const res = await mountedNow.waitDrawn(8000);
                            settled = res.settled;
                        }
                        const totalMs = round2(performance.now() - t0);
                        const diag = mountedNow
                            ? mountedNow.getDiagnostics()
                            : null;
                        const sceneMark = diag?.marks.find(
                            (m) => m.name === "liquid-glass:scene",
                        );
                        const firstPresentMark = diag?.marks.find(
                            (m) => m.name === "liquid-glass:first-present",
                        );
                        const firstPresentMs =
                            sceneMark && firstPresentMark
                                ? round2(
                                      firstPresentMark.startTimeMs -
                                          sceneMark.startTimeMs,
                                  )
                                : null;
                        coldTrials.push({
                            trial: t + 1,
                            totalMs,
                            firstPresentMs,
                            firstDrawCpuMs: null,
                            settled,
                            marks: diag?.marks ?? [],
                        });
                    }

                    // Hot motion tracks using the mounted LiquidUI scene
                    const tracks: MotionTrackStats[] = [];
                    for (const track of [
                        "topbar-motion",
                        "dock-motion",
                    ] as const) {
                        const rafIntervals: number[] = [];
                        const scriptTimes: number[] = [];
                        const workerIntervals: number[] = [];
                        let totalWorkerPresents = 0;
                        const mergedTelemetry: Record<
                            string,
                            { count: number; ms: number }
                        > = {};
                        const mergedWorker: Record<
                            string,
                            { count: number; ms: number }
                        > = {};

                        const addMap = (
                            dst: Record<string, { count: number; ms: number }>,
                            src: Record<string, { count: number; ms: number }>,
                        ) => {
                            for (const [k, v] of Object.entries(src)) {
                                if (dst[k]) {
                                    dst[k].count += v.count;
                                    dst[k].ms = Number(
                                        (dst[k].ms + v.ms).toFixed(3),
                                    );
                                } else {
                                    dst[k] = {
                                        count: v.count,
                                        ms: Number(v.ms.toFixed(3)),
                                    };
                                }
                            }
                        };

                        for (let r = 0; r < ROUNDS; r++) {
                            activeBox.current?.resetCounters();
                            let prevTs = await nextFrame();
                            for (let f = 0; f < FRAMES_PER_ROUND; f++) {
                                const phase =
                                    (f / (FRAMES_PER_ROUND - 1)) * Math.PI * 2;
                                const dx =
                                    track === "topbar-motion"
                                        ? Math.round(Math.sin(phase) * 18)
                                        : 0;
                                const dw =
                                    track === "dock-motion"
                                        ? Math.round(
                                              (1 - Math.cos(phase)) * 0.5 * 72,
                                          )
                                        : 0;
                                const s0 = performance.now();
                                flushSync(() => {
                                    reactRoot.render(
                                        <LiquidUISampleBView
                                            scene={benchScene}
                                            viewport={wideVp}
                                            material={bv.material}
                                            layer="full"
                                            motionDx={dx}
                                            dockExtraWidth={dw}
                                        />,
                                    );
                                });
                                scriptTimes.push(performance.now() - s0);
                                const nowTs = await nextFrame();
                                rafIntervals.push(nowTs - prevTs);
                                prevTs = nowTs;
                            }
                            await waitMs(120);
                            const stamps =
                                activeBox.current?.getFrameTimestamps() ?? [];
                            for (let i = 1; i < stamps.length; i++) {
                                workerIntervals.push(stamps[i] - stamps[i - 1]);
                            }
                            totalWorkerPresents += stamps.length;
                            const diag = activeBox.current?.getDiagnostics();
                            if (diag) {
                                addMap(mergedTelemetry, diag.telemetryTotals);
                                addMap(mergedWorker, diag.workerTotals);
                            }
                        }

                        flushSync(() => {
                            reactRoot.render(
                                <LiquidUISampleBView
                                    scene={benchScene}
                                    viewport={wideVp}
                                    material={bv.material}
                                    layer="full"
                                    motionDx={0}
                                    dockExtraWidth={0}
                                />,
                            );
                        });
                        await waitFrames(4);

                        tracks.push({
                            track,
                            rounds: ROUNDS,
                            framesPerRound: FRAMES_PER_ROUND,
                            rafMedianMs: percentile(rafIntervals, 50),
                            rafP95Ms: percentile(rafIntervals, 95),
                            rafMaxMs: percentile(rafIntervals, 100),
                            jankOver20ms: rafIntervals.filter((x) => x > 20)
                                .length,
                            mainScriptMedianMs: percentile(scriptTimes, 50),
                            mainScriptP95Ms: percentile(scriptTimes, 95),
                            drawCallsTotal: totalWorkerPresents,
                            drawCpuMedianMs: null,
                            drawCpuP95Ms: null,
                            canvasReallocs: 0,
                            texUploads: 0,
                            workerPresentCount: totalWorkerPresents,
                            workerPresentIntervalMedianMs:
                                workerIntervals.length > 0
                                    ? percentile(workerIntervals, 50)
                                    : null,
                            workerPresentIntervalP95Ms:
                                workerIntervals.length > 0
                                    ? percentile(workerIntervals, 95)
                                    : null,
                            telemetryTotals: mergedTelemetry,
                            workerTotals: mergedWorker,
                        });
                    }

                    // 2s idle check: let trailing telemetry reports flush before resetting counters
                    await waitMs(1200);
                    activeBox.current?.resetCounters();
                    await waitMs(2000);
                    const idleDiag = activeBox.current?.getDiagnostics();
                    const idleCallbacks =
                        activeBox.current?.getFrameTimestamps().length ?? 0;
                    const idleWorkerPresents =
                        idleDiag?.workerTotals["worker.present"]?.count ??
                        idleDiag?.telemetryTotals["worker.present"]?.count ??
                        0;

                    await unmountAll();
                    benchmarks.push({
                        sampleId: bv.id,
                        family: "B",
                        variant: bv.variant,
                        initialColdBootMs:
                            initialColdBoot[bv.id]?.totalMs ?? null,
                        initialColdFirstPresentMs:
                            initialColdBoot[bv.id]?.firstPresentMs ?? null,
                        initialColdMarks: initialColdBoot[bv.id]?.marks ?? [],
                        coldStartTrials: coldTrials,
                        coldStartMedianMs: percentile(
                            coldTrials.map((c) => c.totalMs),
                            50,
                        ),
                        coldStartFirstPresentMedianMs: coldTrials.some(
                            (c) => c.firstPresentMs !== null,
                        )
                            ? percentile(
                                  coldTrials
                                      .map((c) => c.firstPresentMs)
                                      .filter((x): x is number => x !== null),
                                  50,
                              )
                            : null,
                        tracks,
                        idle2sDraws: idleCallbacks,
                        idle2sWorkerPresents: idleWorkerPresents,
                        idle2sFrameCallbacks: idleCallbacks,
                        teardownRemainingCanvases:
                            document.querySelectorAll("canvas").length,
                        teardownRetainedImages: getRetainedGlassImageCount(),
                    });
                }
            }

            // 3C. Candidate D performance verification (full profile only)
            if (runProfile === "full") {
                for (const dv of CANDIDATE_VARIANTS) {
                    hostLog(
                        `[PERF] Benchmarking Candidate ${dv.id} on ${engine}...`,
                    );
                    const coldTrials: ColdStartTrial[] = [];
                    const benchSnap = makeFictionalSnapshot(
                        benchScene.wallpaper,
                        benchScene.appearance,
                        35,
                    );
                    for (let t = 0; t < 3; t++) {
                        await unmountAll();
                        resetWebglStats();
                        const t0 = performance.now();
                        flushSync(() => {
                            reactRoot.render(
                                <CandidateDesktopView
                                    variant={dv.id}
                                    scene={benchScene}
                                    viewport={wideVp}
                                    snapshot={benchSnap}
                                    layer="full"
                                    motionDx={0}
                                    dockExtraWidth={0}
                                />,
                            );
                        });
                        const ready = await waitForFormalS1Ready(rootEl, 5000);
                        const totalMs = round2(performance.now() - t0);
                        coldTrials.push({
                            trial: t + 1,
                            totalMs,
                            firstPresentMs: totalMs,
                            firstDrawCpuMs:
                                webglStats.drawCpuMs.length > 0
                                    ? Number(
                                          webglStats.drawCpuMs
                                              .reduce((a, b) => a + b, 0)
                                              .toFixed(3),
                                      )
                                    : null,
                            settled: ready.webglActive,
                            marks: [],
                        });
                    }

                    const tracks: MotionTrackStats[] = [];
                    for (const track of [
                        "topbar-motion",
                        "dock-motion",
                    ] as const) {
                        const rafIntervals: number[] = [];
                        const scriptTimes: number[] = [];
                        let totalDraws = 0;
                        const allDrawCpu: number[] = [];
                        let totalReallocs = 0;
                        let totalTexUploads = 0;

                        for (let r = 0; r < ROUNDS; r++) {
                            resetWebglStats();
                            let prevTs = await nextFrame();
                            for (let f = 0; f < FRAMES_PER_ROUND; f++) {
                                const phase =
                                    (f / (FRAMES_PER_ROUND - 1)) * Math.PI * 2;
                                const dx =
                                    track === "topbar-motion"
                                        ? Math.round(Math.sin(phase) * 18)
                                        : 0;
                                const dw =
                                    track === "dock-motion"
                                        ? Math.round(
                                              (1 - Math.cos(phase)) * 0.5 * 72,
                                          )
                                        : 0;
                                const s0 = performance.now();
                                flushSync(() => {
                                    reactRoot.render(
                                        <CandidateDesktopView
                                            variant={dv.id}
                                            scene={benchScene}
                                            viewport={wideVp}
                                            snapshot={benchSnap}
                                            layer="full"
                                            motionDx={dx}
                                            dockExtraWidth={dw}
                                        />,
                                    );
                                });
                                scriptTimes.push(performance.now() - s0);
                                const nowTs = await nextFrame();
                                rafIntervals.push(nowTs - prevTs);
                                prevTs = nowTs;
                            }
                            totalDraws += webglStats.drawCalls;
                            allDrawCpu.push(...webglStats.drawCpuMs);
                            totalReallocs += webglStats.canvasReallocs;
                            totalTexUploads += webglStats.texUploads;
                        }

                        flushSync(() => {
                            reactRoot.render(
                                <CandidateDesktopView
                                    variant={dv.id}
                                    scene={benchScene}
                                    viewport={wideVp}
                                    snapshot={benchSnap}
                                    layer="full"
                                    motionDx={0}
                                    dockExtraWidth={0}
                                />,
                            );
                        });
                        await waitFrames(4);

                        tracks.push({
                            track,
                            rounds: ROUNDS,
                            framesPerRound: FRAMES_PER_ROUND,
                            rafMedianMs: percentile(rafIntervals, 50),
                            rafP95Ms: percentile(rafIntervals, 95),
                            rafMaxMs: percentile(rafIntervals, 100),
                            jankOver20ms: rafIntervals.filter((x) => x > 20)
                                .length,
                            mainScriptMedianMs: percentile(scriptTimes, 50),
                            mainScriptP95Ms: percentile(scriptTimes, 95),
                            drawCallsTotal: totalDraws,
                            drawCpuMedianMs:
                                allDrawCpu.length > 0
                                    ? percentile(allDrawCpu, 50)
                                    : null,
                            drawCpuP95Ms:
                                allDrawCpu.length > 0
                                    ? percentile(allDrawCpu, 95)
                                    : null,
                            canvasReallocs: totalReallocs,
                            texUploads: totalTexUploads,
                            workerPresentCount: null,
                            workerPresentIntervalMedianMs: null,
                            workerPresentIntervalP95Ms: null,
                            telemetryTotals: null,
                            workerTotals: null,
                        });
                    }

                    await waitMs(250);
                    resetWebglStats();
                    await waitMs(2000);
                    const idle2sDraws = webglStats.drawCalls;

                    await unmountAll();
                    benchmarks.push({
                        sampleId: dv.id,
                        family: "D",
                        variant: dv.label,
                        initialColdBootMs: coldTrials[0]?.totalMs ?? null,
                        initialColdFirstPresentMs:
                            coldTrials[0]?.firstPresentMs ?? null,
                        initialColdMarks: [],
                        coldStartTrials: coldTrials,
                        coldStartMedianMs: percentile(
                            coldTrials.map((c) => c.totalMs),
                            50,
                        ),
                        coldStartFirstPresentMedianMs: percentile(
                            coldTrials.map(
                                (c) => c.firstPresentMs ?? c.totalMs,
                            ),
                            50,
                        ),
                        tracks,
                        idle2sDraws,
                        idle2sWorkerPresents: null,
                        idle2sFrameCallbacks: null,
                        teardownRemainingCanvases:
                            document.querySelectorAll("canvas").length,
                        teardownRetainedImages: getRetainedGlassImageCount(),
                    });
                }
            }
        }

        const finalCanvases = document.querySelectorAll("canvas").length;
        const finalRetained = getRetainedGlassImageCount();
        const activeAfterTeardown = workerTracker.active;
        window.dispatchEvent(new Event("pagehide"));
        await waitMs(80);
        const activeAfterPagehide = workerTracker.active;
        const result: EngineSuiteResult = {
            engine,
            timestamp: new Date().toISOString(),
            env,
            liquidUiAvailable,
            liquidUiError,
            geometry,
            captures,
            fallbackChecks,
            candidateAudits,
            benchmarks,
            workerLifecycle: {
                created: workerTracker.created,
                terminated: workerTracker.terminated,
                activeAfterTeardown,
                activeAfterPagehide,
            },
            teardownZeroLeakVerified:
                finalCanvases === 0 &&
                finalRetained === 0 &&
                activeAfterPagehide === 0,
        };

        window.__compareSuiteResult = result;
        getWkCompareHandler()?.postMessage({
            type: "result",
            json: JSON.stringify(result, null, 2),
        });
        hostLog(
            `[COMPARE] Finished ${engine} suite: ${captures.length} captures, ${benchmarks.length} benchmarks, zeroLeak=${result.teardownZeroLeakVerified}`,
        );
    } catch (err) {
        const msg =
            err instanceof Error ? (err.stack ?? err.message) : String(err);
        window.__compareSuiteError = msg;
        getWkCompareHandler()?.postMessage({
            type: "fatal",
            text: msg,
        });
        console.error("[COMPARE] FATAL:", msg);
    }
}

// ---------- Multi-Height & Sub-Pixel Optics Probe + Single-Variant Automated Suite ----------

const EXTRA_DOCK_APPS: AppSummary[] = [
    ...FICTIONAL_APPS,
    {
        id: "notes",
        name: "笔记",
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "stopped",
        pid: 0,
        actions: {},
    },
    {
        id: "calendar",
        name: "日历",
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "stopped",
        pid: 0,
        actions: {},
    },
    {
        id: "files",
        name: "文件",
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: "stopped",
        pid: 0,
        actions: {},
    },
];

function makeDockCountSnapshot(
    wallpaper: Wallpaper,
    appearance: "light" | "dark",
    glassIntensity: number,
    dockCount: 1 | 3 | 6,
): HostSnapshot {
    const apps = EXTRA_DOCK_APPS.slice(0, dockCount);
    const dockIds = apps.map((a) => a.id);
    return {
        revision: 1,
        user: {
            userId: "compare-user",
            username: "示例用户",
            url: "http://127.0.0.1:0",
        },
        apps,
        capabilities: {
            platform: "macos",
            canSplit: true,
            canInstall: false,
        },
        preferences: {
            appearance,
            wallpaper,
            reduceMotion: true,
            glassIntensity,
        },
        workspace: {
            mode: "desktop",
            panes: [],
            recent: ["agent"],
            ratio: 0.5,
            layouts: {
                wide: { desktop: [], dock: dockIds },
                narrow: { desktop: [], dock: dockIds },
            },
        },
    } as unknown as HostSnapshot;
}

const MULTI_HEIGHT_PILL_SPECS: ReadonlyArray<{
    readonly id: string;
    readonly height: number;
    readonly radius: number;
    readonly top: number;
    readonly left: number;
    readonly width: number;
}> = [
    // Positioned over the middle isolated 45-deg red diagonal of optics-ramp.png (center at x=640, y=500 -> x+y=1140)
    { id: "h-30", height: 30, radius: 15, top: 392, left: 640, width: 170 },
    { id: "h-32", height: 32, radius: 16, top: 432, left: 600, width: 170 },
    { id: "h-44", height: 44, radius: 22, top: 474, left: 550, width: 180 },
    { id: "h-64", height: 64, radius: 28, top: 528, left: 486, width: 190 },
    { id: "h-92", height: 92, radius: 28, top: 688, left: 522, width: 236 },
];

function MultiHeightOpticsStrip({
    stepDyCss,
    intensity = 35,
}: {
    stepDyCss: number;
    intensity?: number;
}) {
    useLayoutEffect(() => {
        document.documentElement.dataset.theme = "light";
        applyDocumentGlassIntensity(intensity);
    }, [intensity]);

    return (
        <div style={{ width: 1280, height: 800, position: "relative" }}>
            <Theme theme={neutralTheme} mode="light">
                <InternationalizationProvider
                    locale="zh-CN"
                    messages={{ "zh-CN": chinese }}
                >
                    <LiquidGlassRegion
                        backgroundSrc="./optics-ramp.png"
                        previewIntensity={intensity}
                        style={{
                            position: "relative",
                            width: 1280,
                            height: 800,
                            overflow: "hidden",
                        }}
                    >
                        {MULTI_HEIGHT_PILL_SPECS.map((spec) => (
                            <LiquidGlass
                                key={spec.id}
                                data-multi-height-id={spec.id}
                                style={{
                                    position: "absolute",
                                    left: spec.left,
                                    top: spec.top + stepDyCss,
                                    width: spec.width,
                                    height: spec.height,
                                    borderRadius: spec.radius,
                                }}
                            />
                        ))}
                    </LiquidGlassRegion>
                </InternationalizationProvider>
            </Theme>
        </div>
    );
}

async function runOpticsVariantSuite(
    engine: "wkwebview" | "chromium",
    variantId: string,
): Promise<void> {
    const rootEl = document.getElementById("root")!;
    const reactRoot = createRoot(rootEl);
    const urlParams = new URLSearchParams(window.location.search);
    const withPerf = urlParams.get("withPerf") === "1";
    const withFullAudit = urlParams.get("withFullAudit") === "1";

    try {
        const env = probeEnvInfo(engine);
        hostLog(
            `[OPTICS-VAR] Starting ${variantId} on ${engine} (withPerf=${withPerf}, withFullAudit=${withFullAudit}, renderer=${env.renderer})`,
        );

        const uniqueBgs = [...new Set(SCENES.map((s) => `./${s.bgFile}`))];
        await Promise.all(uniqueBgs.map((src) => preloadImage(src)));

        const geometry = {} as Record<
            "wide" | "narrow",
            ViewportGeometryReport
        >;
        const captures: CaptureRecord[] = [];
        const multiHeightCaptures: OpticsMultiHeightCapture[] = [];
        const sliderCaptures: OpticsSliderCapture[] = [];

        const unmountAll = async () => {
            flushSync(() => {
                reactRoot.render(null);
            });
            await waitFrames(2);
        };

        // Phase A: Full 15 scenes x wide/narrow at default intensity 35 (exact formal <Launchers />)
        for (const viewport of VIEWPORTS) {
            await hostResize(viewport.width, viewport.height);
            const maskScene = SCENES[0];
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={maskScene}
                        viewport={viewport}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitForFormalS1Ready(rootEl);
            const formalGeom = measureStageGeometry(rootEl, viewport, "A");
            geometry[viewport.id] = formalGeom;
            const maskRel = `${engine}/mask-${viewport.id}-${variantId}.png`;
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={maskScene}
                        viewport={viewport}
                        intensity={35}
                        layer="mask"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitFrames(3);
            await hostSnapshot(maskRel, viewport.width, viewport.height);
            await unmountAll();

            for (const scene of SCENES) {
                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={scene}
                            viewport={viewport}
                            intensity={35}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                const ready = await waitForFormalS1Ready(rootEl);
                const curGeom = measureStageGeometry(rootEl, viewport, "A");
                const deltaPx = maxPillGeometryDelta(formalGeom, curGeom);
                const fullRel = `${engine}/${viewport.id}/${scene.id}/${variantId}-full.png`;
                await hostSnapshot(fullRel, viewport.width, viewport.height);

                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={scene}
                            viewport={viewport}
                            intensity={35}
                            layer="backdrop"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                await waitFrames(3);
                const backdropRel = `${engine}/${viewport.id}/${scene.id}/${variantId}-backdrop.png`;
                await hostSnapshot(
                    backdropRel,
                    viewport.width,
                    viewport.height,
                );

                captures.push({
                    sceneId: scene.id,
                    sceneKind: scene.kind,
                    heldOut:
                        scene.kind === "wallpaper" &&
                        scene.wallpaper === HELD_OUT_WALLPAPER_ID,
                    appearance: scene.appearance,
                    viewportId: viewport.id,
                    width: viewport.width,
                    height: viewport.height,
                    sampleId: variantId as CaptureRecord["sampleId"],
                    family: "A",
                    variant: variantId,
                    fullImage: fullRel,
                    backdropImage: backdropRel,
                    maskImage: maskRel,
                    webglActive: ready.webglActive,
                    fallbackReason: ready.webglActive
                        ? null
                        : `${variantId} WebGL inactive`,
                    canvasCount: ready.canvasCount,
                    geometryDeltaMaxPx: deltaPx,
                });
                await unmountAll();
            }
        }

        // Phase B: Multi-height (30, 32, 44, 64, 92px) + 0.25px sub-pixel stepping
        const wideVp = VIEWPORTS[0];
        await hostResize(wideVp.width, wideVp.height);
        for (const dy of [0, 0.25, 0.5, 0.75]) {
            flushSync(() => {
                reactRoot.render(
                    <MultiHeightOpticsStrip stepDyCss={dy} intensity={35} />,
                );
            });
            // Wait for region WebGL active
            const deadline = performance.now() + 5000;
            let active = false;
            while (performance.now() < deadline) {
                const pills = rootEl.querySelectorAll(
                    '[data-glass-surface="webgl"]',
                );
                if (pills.length >= MULTI_HEIGHT_PILL_SPECS.length) {
                    active = true;
                    break;
                }
                await nextFrame();
            }
            await waitFrames(3);
            const pills: MeasuredPillGeometry[] = MULTI_HEIGHT_PILL_SPECS.map(
                (spec) => {
                    const el = rootEl.querySelector<HTMLElement>(
                        `[data-multi-height-id="${spec.id}"]`,
                    );
                    const r = el?.getBoundingClientRect();
                    return {
                        id: spec.id,
                        x: r ? r.left : spec.left,
                        y: r ? r.top : spec.top + dy,
                        w: r ? r.width : spec.width,
                        h: r ? r.height : spec.height,
                        radius: spec.radius,
                    };
                },
            );
            const imgRel = `${engine}/multi-height/${variantId}-dy-${String(dy).replace(".", "_")}.png`;
            await hostSnapshot(imgRel, wideVp.width, wideVp.height);
            multiHeightCaptures.push({
                stepDyCss: dy,
                image: imgRel,
                pills,
                webglActive: active,
            });
        }
        await unmountAll();

        // Phase C: Full intensity slider sweep (0 / 20 / 35 / 60 / 100) on dense-text & grid
        const sliderScenes = SCENES.filter(
            (s) =>
                s.id === "stress-dense-text-light" ||
                s.id === "stress-grid-light",
        );
        for (const sc of sliderScenes) {
            for (const intensity of [0, 20, 35, 60, 100]) {
                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={sc}
                            viewport={wideVp}
                            intensity={intensity}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                const ready = await waitForFormalS1Ready(rootEl);
                const fullRel = `${engine}/slider/${variantId}-${sc.id}-i${intensity}-full.png`;
                await hostSnapshot(fullRel, wideVp.width, wideVp.height);

                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={sc}
                            viewport={wideVp}
                            intensity={intensity}
                            layer="backdrop"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                await waitFrames(3);
                const backRel = `${engine}/slider/${variantId}-${sc.id}-i${intensity}-backdrop.png`;
                await hostSnapshot(backRel, wideVp.width, wideVp.height);
                sliderCaptures.push({
                    sceneId: sc.id,
                    intensity,
                    fullImage: fullRel,
                    backdropImage: backRel,
                    webglActive: ready.webglActive,
                });
                await unmountAll();
            }
        }

        // Phase D: Optional Stage 3 full acceptance audit (Dock 1/3/6 + drag/cancel + Settings + real highContrast + context restore)
        let fullAudit: OpticsFullAuditResult | null = null;
        if (withFullAudit) {
            const forestLight = SCENES[0];
            const forestDark = SCENES[1];
            let maxDesktopCanvasCount = 0;

            const renderWithDockCount = async (cnt: 1 | 3 | 6, extraW = 0) => {
                const snap = makeDockCountSnapshot("forest", "light", 35, cnt);
                window.__compareWallpaperOverride = null;
                document.documentElement.dataset.theme = "light";
                document.documentElement.style.setProperty(
                    "--window-controls-end",
                    `${wideVp.windowControlsEndPx}px`,
                );
                applyDocumentGlassIntensity(35);
                flushSync(() => {
                    reactRoot.render(
                        <div
                            style={{
                                width: wideVp.width,
                                height: wideVp.height,
                                position: "relative",
                                overflow: "hidden",
                            }}
                        >
                            <Theme theme={neutralTheme} mode="light">
                                <InternationalizationProvider
                                    locale="zh-CN"
                                    messages={{ "zh-CN": chinese }}
                                >
                                    <LayerProvider>
                                        <Launchers
                                            key={`audit-dock-${cnt}`}
                                            snapshot={snap}
                                            execute={async () => true}
                                            compact={false}
                                            layoutTier="wide"
                                            onOpenPalette={() => {}}
                                            onRequestLogout={() => {}}
                                        />
                                    </LayerProvider>
                                </InternationalizationProvider>
                            </Theme>
                        </div>,
                    );
                });
                const dockEl = rootEl.querySelector<HTMLElement>(
                    '[data-drop-area="dock"]',
                );
                if (dockEl && extraW > 0) {
                    dockEl.style.width = `${dockShellWidth(cnt, "wide") + extraW}px`;
                } else if (dockEl) {
                    dockEl.style.width = `${dockShellWidth(cnt, "wide")}px`;
                }
                const r = await waitForFormalS1Ready(rootEl);
                if (r.canvasCount > maxDesktopCanvasCount) {
                    maxDesktopCanvasCount = r.canvasCount;
                }
                return r;
            };

            await renderWithDockCount(1);
            const dockSlot1Count = rootEl.querySelectorAll(
                '[data-drop-area="dock"] button',
            ).length;
            await unmountAll();

            await renderWithDockCount(3);
            const dockSlot3Count = rootEl.querySelectorAll(
                '[data-drop-area="dock"] button',
            ).length;
            await unmountAll();

            await renderWithDockCount(6);
            const dockSlot6Count = rootEl.querySelectorAll(
                '[data-drop-area="dock"] button',
            ).length;
            const dockFullSlotImage = `${engine}/audit/${variantId}-dock-6slot.png`;
            await hostSnapshot(dockFullSlotImage, wideVp.width, wideVp.height);

            // Simulate drag-in expansion -> mid-drag -> reverse-cancel recovery
            const dockBefore = rootEl
                .querySelector<HTMLElement>('[data-drop-area="dock"]')
                ?.getBoundingClientRect().width;
            await renderWithDockCount(6, 72);
            const dockDragMidImage = `${engine}/audit/${variantId}-dock-drag-mid.png`;
            await hostSnapshot(dockDragMidImage, wideVp.width, wideVp.height);
            await renderWithDockCount(6, 0);
            const dockAfter = rootEl
                .querySelector<HTMLElement>('[data-drop-area="dock"]')
                ?.getBoundingClientRect().width;
            const dockDragCancelRecovered =
                dockBefore !== undefined &&
                dockAfter !== undefined &&
                Math.abs(dockBefore - dockAfter) < 1;
            await unmountAll();

            // Settings <AppearanceSection /> preview audit (1 WebGL context, unmodified a-35 variant!)
            flushSync(() => {
                reactRoot.render(
                    <CandidateSettingsPreviewView
                        variant="a-35"
                        wallpaper="forest"
                        appearance="dark"
                    />,
                );
            });
            await waitFrames(8);
            const settingsPreviewWebglActive =
                rootEl.querySelectorAll('[data-glass-surface="webgl"]').length >
                0;
            const settingsPreviewCanvasCount =
                rootEl.querySelectorAll("canvas").length;
            const settingsPreviewDarkImage = `${engine}/audit/${variantId}-settings-dark.png`;
            await hostSnapshot(
                settingsPreviewDarkImage,
                wideVp.width,
                wideVp.height,
            );
            await unmountAll();

            // Light/dark switch
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={forestLight}
                        viewport={wideVp}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            const rLight = await waitForFormalS1Ready(rootEl);
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={forestDark}
                        viewport={wideVp}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            const rDark = await waitForFormalS1Ready(rootEl);
            const lightDarkSwitchVerified =
                rLight.webglActive && rDark.webglActive;
            await unmountAll();

            // Reduce transparency fallback (explicitly distinct from prefers-contrast: more)
            document.documentElement.dataset.reduceTransparency = "true";
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={forestDark}
                        viewport={wideVp}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitFrames(5);
            const reduceTransparencyFallbackVerified =
                rootEl.querySelectorAll('[data-glass-surface="webgl"]')
                    .length === 0;
            delete document.documentElement.dataset.reduceTransparency;
            await unmountAll();

            // Real prefers-contrast: more check (mock matchMedia strictly for prefers-contrast: more, NOT reduceTransparency!)
            const origMatchMedia = window.matchMedia.bind(window);
            let hcFallback = false;
            window.matchMedia = ((q: string) => {
                if (q === "(prefers-contrast: more)") {
                    return {
                        matches: true,
                        media: q,
                        onchange: null,
                        addEventListener: () => {},
                        removeEventListener: () => {},
                        addListener: () => {},
                        removeListener: () => {},
                        dispatchEvent: () => false,
                    } as MediaQueryList;
                }
                return origMatchMedia(q);
            }) as typeof window.matchMedia;
            try {
                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={forestDark}
                            viewport={wideVp}
                            intensity={35}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                await waitFrames(5);
                hcFallback =
                    rootEl.querySelectorAll('[data-glass-surface="webgl"]')
                        .length === 0 &&
                    document.documentElement.dataset.reduceTransparency !==
                        "true";
                await unmountAll();
            } finally {
                window.matchMedia = origMatchMedia;
            }

            // Reduce motion 0 idle draws
            document.documentElement.dataset.reduceMotion = "true";
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={forestLight}
                        viewport={wideVp}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitForFormalS1Ready(rootEl);
            await waitMs(200);
            resetWebglStats();
            await waitMs(1000);
            const reduceMotionZeroIdleDraws = webglStats.drawCalls === 0;
            delete document.documentElement.dataset.reduceMotion;
            await unmountAll();

            // No-WebGL fallback
            blockAllWebGL = true;
            let noWebglFallbackVerified = false;
            try {
                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={forestLight}
                            viewport={wideVp}
                            intensity={35}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                await waitFrames(6);
                noWebglFallbackVerified =
                    rootEl.querySelectorAll('[data-glass-surface="webgl"]')
                        .length === 0;
                await unmountAll();
            } finally {
                blockAllWebGL = false;
            }

            // Real WebGL context loss + restore recovery via WEBGL_lose_context
            let contextLossRestoreVerified = false;
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={forestLight}
                        viewport={wideVp}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitForFormalS1Ready(rootEl);
            const canvas = rootEl.querySelector<HTMLCanvasElement>("canvas");
            if (canvas) {
                const gl =
                    canvas.getContext("webgl") ??
                    canvas.getContext("experimental-webgl");
                const ext = (gl as WebGLRenderingContext | null)?.getExtension(
                    "WEBGL_lose_context",
                );
                if (ext) {
                    ext.loseContext();
                    await waitMs(120);
                    ext.restoreContext();
                    await waitMs(250);
                    await waitFrames(4);
                    contextLossRestoreVerified =
                        rootEl.querySelectorAll('[data-glass-surface="webgl"]')
                            .length > 0;
                }
            }
            await unmountAll();

            fullAudit = {
                dockSlot1Count,
                dockSlot3Count,
                dockSlot6Count,
                dockFullSlotImage,
                dockDragMidImage,
                dockDragCancelRecovered,
                settingsPreviewWebglActive,
                settingsPreviewCanvasCount,
                settingsPreviewDarkImage,
                lightDarkSwitchVerified,
                reduceTransparencyFallbackVerified,
                highContrastFallbackVerified: hcFallback,
                highContrastDistinctFromReduceTransparency: hcFallback,
                reduceMotionZeroIdleDraws,
                noWebglFallbackVerified,
                contextLossRestoreVerified,
                maxDesktopCanvasCount,
                teardownZeroLeak:
                    document.querySelectorAll("canvas").length === 0 &&
                    getRetainedGlassImageCount() === 0,
            };
        }

        // Phase E: Optional Stage 3 performance benchmark + auxiliary sync readPixels timing
        let benchmark: SamplePerfBenchmark | null = null;
        let syncReadPixels: OpticsSyncReadPixelsStats | null = null;
        if (withPerf) {
            const benchScene = SCENES[0];
            const ROUNDS = 3;
            const FRAMES_PER_ROUND = 45;

            // Warmup pass before timing
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={benchScene}
                        viewport={wideVp}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitForFormalS1Ready(rootEl, 5000);
            await waitFrames(5);
            await unmountAll();

            const coldTrials: ColdStartTrial[] = [];
            for (let t = 0; t < 3; t++) {
                await unmountAll();
                resetWebglStats();
                const t0 = performance.now();
                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={benchScene}
                            viewport={wideVp}
                            intensity={35}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                const ready = await waitForFormalS1Ready(rootEl, 5000);
                const totalMs = round2(performance.now() - t0);
                coldTrials.push({
                    trial: t + 1,
                    totalMs,
                    firstPresentMs: totalMs,
                    firstDrawCpuMs:
                        webglStats.drawCpuMs.length > 0
                            ? Number(
                                  webglStats.drawCpuMs
                                      .reduce((a, b) => a + b, 0)
                                      .toFixed(3),
                              )
                            : null,
                    settled: ready.webglActive,
                    marks: [],
                });
            }

            const tracks: MotionTrackStats[] = [];
            for (const track of ["topbar-motion", "dock-motion"] as const) {
                const rafIntervals: number[] = [];
                const scriptTimes: number[] = [];
                let totalDraws = 0;
                const allDrawCpu: number[] = [];
                let totalReallocs = 0;
                let totalTexUploads = 0;

                for (let r = 0; r < ROUNDS; r++) {
                    resetWebglStats();
                    let prevTs = await nextFrame();
                    for (let f = 0; f < FRAMES_PER_ROUND; f++) {
                        const phase =
                            (f / (FRAMES_PER_ROUND - 1)) * Math.PI * 2;
                        const dx =
                            track === "topbar-motion"
                                ? Math.round(Math.sin(phase) * 18)
                                : 0;
                        const dw =
                            track === "dock-motion"
                                ? Math.round((1 - Math.cos(phase)) * 0.5 * 72)
                                : 0;
                        const s0 = performance.now();
                        flushSync(() => {
                            reactRoot.render(
                                <FormalSampleAView
                                    scene={benchScene}
                                    viewport={wideVp}
                                    intensity={35}
                                    layer="full"
                                    motionDx={dx}
                                    dockExtraWidth={dw}
                                />,
                            );
                        });
                        scriptTimes.push(performance.now() - s0);
                        const nowTs = await nextFrame();
                        rafIntervals.push(nowTs - prevTs);
                        prevTs = nowTs;
                    }
                    totalDraws += webglStats.drawCalls;
                    allDrawCpu.push(...webglStats.drawCpuMs);
                    totalReallocs += webglStats.canvasReallocs;
                    totalTexUploads += webglStats.texUploads;
                }

                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={benchScene}
                            viewport={wideVp}
                            intensity={35}
                            layer="full"
                            motionDx={0}
                            dockExtraWidth={0}
                        />,
                    );
                });
                await waitFrames(4);

                tracks.push({
                    track,
                    rounds: ROUNDS,
                    framesPerRound: FRAMES_PER_ROUND,
                    rafMedianMs: percentile(rafIntervals, 50),
                    rafP95Ms: percentile(rafIntervals, 95),
                    rafMaxMs: percentile(rafIntervals, 100),
                    jankOver20ms: rafIntervals.filter((x) => x > 20).length,
                    mainScriptMedianMs: percentile(scriptTimes, 50),
                    mainScriptP95Ms: percentile(scriptTimes, 95),
                    drawCallsTotal: totalDraws,
                    drawCpuMedianMs:
                        allDrawCpu.length > 0
                            ? percentile(allDrawCpu, 50)
                            : null,
                    drawCpuP95Ms:
                        allDrawCpu.length > 0
                            ? percentile(allDrawCpu, 95)
                            : null,
                    canvasReallocs: totalReallocs,
                    texUploads: totalTexUploads,
                    workerPresentCount: null,
                    workerPresentIntervalMedianMs: null,
                    workerPresentIntervalP95Ms: null,
                    telemetryTotals: null,
                    workerTotals: null,
                });
            }

            // Auxiliary synchronous readPixels timing (same methodology as calibrator.ts; strictly separated from async rAF)
            const syncSamples: number[] = [];
            const canvases = Array.from(
                rootEl.querySelectorAll<HTMLCanvasElement>("canvas"),
            );
            const probePx = new Uint8Array(4);
            for (let i = 0; i < 30; i++) {
                const dx = (i % 2 === 0 ? 1 : -1) * 8;
                const t0 = performance.now();
                flushSync(() => {
                    reactRoot.render(
                        <FormalSampleAView
                            scene={benchScene}
                            viewport={wideVp}
                            intensity={35}
                            layer="full"
                            motionDx={dx}
                            dockExtraWidth={0}
                        />,
                    );
                });
                for (const c of canvases) {
                    const gl = c.getContext("webgl");
                    if (gl) {
                        gl.readPixels(
                            0,
                            0,
                            1,
                            1,
                            gl.RGBA,
                            gl.UNSIGNED_BYTE,
                            probePx,
                        );
                    }
                }
                syncSamples.push(performance.now() - t0);
            }
            syncReadPixels = {
                frames: syncSamples.length,
                medianMs: percentile(syncSamples, 50),
                p95Ms: percentile(syncSamples, 95),
            };

            // Reset resting state and verify 2s idle zero redraws
            flushSync(() => {
                reactRoot.render(
                    <FormalSampleAView
                        scene={benchScene}
                        viewport={wideVp}
                        intensity={35}
                        layer="full"
                        motionDx={0}
                        dockExtraWidth={0}
                    />,
                );
            });
            await waitMs(250);
            resetWebglStats();
            await waitMs(2000);
            const idle2sDraws = webglStats.drawCalls;

            await unmountAll();
            benchmark = {
                sampleId: variantId as SamplePerfBenchmark["sampleId"],
                family: "A",
                variant: variantId,
                initialColdBootMs: coldTrials[0]?.totalMs ?? null,
                initialColdFirstPresentMs:
                    coldTrials[0]?.firstPresentMs ?? null,
                initialColdMarks: [],
                coldStartTrials: coldTrials,
                coldStartMedianMs: percentile(
                    coldTrials.map((c) => c.totalMs),
                    50,
                ),
                coldStartFirstPresentMedianMs: percentile(
                    coldTrials.map((c) => c.firstPresentMs ?? c.totalMs),
                    50,
                ),
                tracks,
                idle2sDraws,
                idle2sWorkerPresents: null,
                idle2sFrameCallbacks: null,
                teardownRemainingCanvases:
                    document.querySelectorAll("canvas").length,
                teardownRetainedImages: getRetainedGlassImageCount(),
            };
        }

        const finalCanvases = document.querySelectorAll("canvas").length;
        const finalRetained = getRetainedGlassImageCount();
        const result: OpticsVariantSuiteResult = {
            mode: "optics-variant",
            variantId,
            engine,
            timestamp: new Date().toISOString(),
            env,
            geometry,
            captures,
            multiHeightCaptures,
            sliderCaptures,
            fullAudit,
            benchmark,
            syncReadPixels,
            teardownZeroLeakVerified:
                finalCanvases === 0 && finalRetained === 0,
        };
        (
            window as unknown as { __compareSuiteResult?: unknown }
        ).__compareSuiteResult = result;
        getWkCompareHandler()?.postMessage({
            type: "result",
            json: JSON.stringify(result, null, 2),
        });
        hostLog(
            `[OPTICS-VAR] Finished ${variantId} on ${engine}: ${captures.length} captures, ${multiHeightCaptures.length} multi-height, ${sliderCaptures.length} slider, zeroLeak=${result.teardownZeroLeakVerified}`,
        );
    } catch (err) {
        const msg =
            err instanceof Error ? (err.stack ?? err.message) : String(err);
        window.__compareSuiteError = msg;
        getWkCompareHandler()?.postMessage({ type: "fatal", text: msg });
        console.error("[OPTICS-VAR] FATAL:", msg);
    }
}

// ---------- Isolated Preview Frame (?mode=preview-frame) ----------

function PreviewFrameView() {
    const params = new URLSearchParams(window.location.search);
    const sceneId = params.get("scene") || SCENES[0].id;
    const vpId = params.get("viewport") === "narrow" ? "narrow" : "wide";
    const layer = (
        params.get("layer") === "backdrop" ? "backdrop" : "full"
    ) as CompareLayer;
    const sample = params.get("sample") || "a-35";
    const intensity = Number(params.get("intensity") ?? "35");
    const safeIntensity = Number.isFinite(intensity) ? intensity : 35;

    const scene = SCENES.find((s) => s.id === sceneId) ?? SCENES[0];
    const viewport = VIEWPORTS.find((v) => v.id === vpId) ?? VIEWPORTS[0];

    if (sample === "b-regular" || sample === "b-clear") {
        return (
            <LiquidUISampleBView
                scene={scene}
                viewport={viewport}
                material={sample === "b-regular" ? "regular" : "clear"}
                layer={layer}
                motionDx={0}
                dockExtraWidth={0}
            />
        );
    }
    return (
        <FormalSampleAView
            scene={scene}
            viewport={viewport}
            intensity={safeIntensity}
            layer={layer}
            motionDx={0}
            dockExtraWidth={0}
        />
    );
}

// ---------- Interactive Local Preview Workbench (?mode=preview) ----------

interface PreviewManifestVariant {
    readonly id: string;
    readonly bundleSlug: string;
    readonly label: string;
    readonly description: string;
    readonly stage: string;
    readonly recommended?: boolean;
}

function PreviewWorkbench() {
    const [sceneId, setSceneId] = useState(SCENES[0].id);
    const [viewportId, setViewportId] = useState<"wide" | "narrow">("wide");
    const [sampleId, setSampleId] = useState<string>("a-35");
    const [layer, setLayer] = useState<CompareLayer>("full");
    const [intensity, setIntensity] = useState<number>(35);
    const [showNames, setShowNames] = useState(false); // Blind-first by default!
    const [focusArea, setFocusArea] = useState<"all" | "topbar" | "dock">(
        "all",
    );
    const [nativeAvailable, setNativeAvailable] = useState(true);
    const [extraVariants, setExtraVariants] = useState<
        PreviewManifestVariant[]
    >([]);
    const [blindOrder, setBlindOrder] = useState<string[]>([]);
    const [env] = useState(() => probeEnvInfo("preview"));

    useEffect(() => {
        fetch("./preview-manifest.json")
            .then((r) => (r.ok ? r.json() : null))
            .then((data) => {
                if (data && Array.isArray(data.variants)) {
                    const list = data.variants as PreviewManifestVariant[];
                    setExtraVariants(list);
                    // Build randomized blind order across core candidates (A, B-clear, C-clear, E*)
                    const coreIds = [
                        "a-35",
                        "b-clear",
                        "c-clear",
                        ...list.map((v) => v.id),
                    ];
                    const shuffled = [...coreIds];
                    for (let i = shuffled.length - 1; i > 0; i--) {
                        const j = Math.floor(Math.random() * (i + 1));
                        [shuffled[i], shuffled[j]] = [shuffled[j], shuffled[i]];
                    }
                    setBlindOrder(shuffled);
                    setSampleId(shuffled[0]);
                } else {
                    setShowNames(true);
                }
            })
            .catch(() => {
                setShowNames(true);
            });
    }, []);

    const scene = SCENES.find((s) => s.id === sceneId) ?? SCENES[0];
    const viewport = VIEWPORTS.find((v) => v.id === viewportId) ?? VIEWPORTS[0];

    const nativeImgUrl = `./native/srgb-native-${viewport.id}-${scene.id}-${sampleId === "c-regular" ? "regular" : "clear"}.png`;

    useEffect(() => {
        document.body.dataset.compareMode = "preview";
        setNativeAvailable(true);
    }, [nativeImgUrl]);

    const stageStyle: React.CSSProperties =
        focusArea === "topbar"
            ? { width: viewport.width, height: 110, overflow: "hidden" }
            : focusArea === "dock"
              ? { width: viewport.width, height: 150, overflow: "hidden" }
              : { width: viewport.width, height: viewport.height };

    const innerOffsetStyle: React.CSSProperties =
        focusArea === "dock"
            ? { transform: `translateY(-${viewport.height - 150}px)` }
            : {};

    const baseLabels: Record<string, string> = {
        "a-35": "A 正式 S1 (35)",
        "a-0": "A S1 (0)",
        "a-100": "A S1 (100)",
        "b-regular": "B LiquidUI Regular",
        "b-clear": "B LiquidUI Clear",
        "c-regular": "C 原生 Regular (静图)",
        "c-clear": "C 原生 Clear (静图)",
        "d-token": "D1 前景令牌",
        "d-scrim": "D2 局部衬底",
    };
    for (const v of extraVariants) {
        baseLabels[v.id] = v.recommended ? `★ ${v.label}` : v.label;
    }

    const activeSampleOrder =
        extraVariants.length > 0 && blindOrder.length > 0
            ? showNames
                ? [
                      "a-35",
                      ...extraVariants.map((v) => v.id),
                      "b-clear",
                      "c-clear",
                  ]
                : blindOrder
            : [
                  "a-35",
                  "a-0",
                  "a-100",
                  "b-regular",
                  "b-clear",
                  "c-regular",
                  "c-clear",
                  "d-token",
                  "d-scrim",
              ];

    const selectedExtra = extraVariants.find((v) => v.id === sampleId) ?? null;

    return (
        <div className="cmp-shell">
            <div className="cmp-bar">
                <span className="cmp-group">
                    <label>壁纸 / 标定图</label>
                    <select
                        value={sceneId}
                        onChange={(e) => setSceneId(e.target.value)}
                    >
                        {SCENES.map((s) => (
                            <option key={s.id} value={s.id}>
                                {s.label}
                            </option>
                        ))}
                    </select>
                </span>
                <span className="cmp-group">
                    <label>宽窄</label>
                    {(["wide", "narrow"] as const).map((id) => (
                        <button
                            key={id}
                            type="button"
                            className={viewportId === id ? "active" : ""}
                            onClick={() => setViewportId(id)}
                        >
                            {id === "wide" ? "宽屏 1280×800" : "窄屏 430×800"}
                        </button>
                    ))}
                </span>
                <span className="cmp-group">
                    <label>聚焦</label>
                    {(
                        [
                            ["all", "整页"],
                            ["topbar", "顶栏"],
                            ["dock", "Dock"],
                        ] as const
                    ).map(([k, text]) => (
                        <button
                            key={k}
                            type="button"
                            className={focusArea === k ? "active" : ""}
                            onClick={() => setFocusArea(k)}
                        >
                            {text}
                        </button>
                    ))}
                </span>
                <span className="cmp-group">
                    <label>图层</label>
                    {(
                        [
                            ["full", "有前景"],
                            ["backdrop", "无前景底板"],
                        ] as const
                    ).map(([k, text]) => (
                        <button
                            key={k}
                            type="button"
                            className={layer === k ? "active" : ""}
                            onClick={() => setLayer(k)}
                        >
                            {text}
                        </button>
                    ))}
                </span>
                <span className="cmp-group">
                    <label>质感 {intensity}</label>
                    {[0, 20, 35, 60, 100].map((v) => (
                        <button
                            key={v}
                            type="button"
                            className={intensity === v ? "active" : ""}
                            onClick={() => setIntensity(v)}
                        >
                            {v}
                        </button>
                    ))}
                </span>
                <span className="cmp-group">
                    <label>
                        {showNames ? "候选实现" : "盲测编号（随机顺序）"}
                    </label>
                    {activeSampleOrder.map((id, idx) => (
                        <button
                            key={id}
                            type="button"
                            className={sampleId === id ? "active" : ""}
                            onClick={() => setSampleId(id)}
                        >
                            {showNames
                                ? (baseLabels[id] ?? id)
                                : `盲测 #${idx + 1}`}
                        </button>
                    ))}
                </span>
                <button type="button" onClick={() => setShowNames((v) => !v)}>
                    {showNames ? "隐藏名称（盲评）" : "揭晓版本名称"}
                </button>
                <a
                    href={
                        extraVariants.length > 0
                            ? "./optics-sweep.html"
                            : "./report.html"
                    }
                    target="_blank"
                    rel="noreferrer"
                    style={{
                        color: "#5ac8fa",
                        fontSize: 12,
                        textDecoration: "none",
                        marginLeft: "auto",
                    }}
                >
                    打开技术指标与误差报告 →
                </a>
            </div>

            <div className="cmp-meta">
                <span>
                    <strong>当前引擎：</strong>
                    {env.renderer} (DPR {env.dpr})
                </span>
                <span>
                    <strong>场景：</strong>
                    {scene.label} · {viewport.width}×{viewport.height} · 质感{" "}
                    {intensity}
                </span>
                <span>
                    <strong>活动实现：</strong>
                    {showNames
                        ? (baseLabels[sampleId] ?? sampleId)
                        : "盲评中（点击“揭晓版本名称”查看）"}
                </span>
            </div>

            <div className="cmp-stage-frame" style={stageStyle}>
                <div style={innerOffsetStyle}>
                    {selectedExtra ? (
                        <iframe
                            key={`${selectedExtra.bundleSlug}-${scene.id}-${viewport.id}-${layer}-${intensity}`}
                            title="isolated-optics-variant"
                            src={`./index.html?mode=preview-frame&bundle=${encodeURIComponent(selectedExtra.bundleSlug)}&sample=${encodeURIComponent(selectedExtra.id)}&scene=${encodeURIComponent(scene.id)}&viewport=${viewport.id}&layer=${layer}&intensity=${intensity}`}
                            width={viewport.width}
                            height={viewport.height}
                            style={{
                                border: 0,
                                display: "block",
                                width: viewport.width,
                                height: viewport.height,
                            }}
                        />
                    ) : sampleId === "a-35" ||
                      sampleId === "a-0" ||
                      sampleId === "a-100" ? (
                        <FormalSampleAView
                            scene={scene}
                            viewport={viewport}
                            intensity={
                                sampleId === "a-0"
                                    ? 0
                                    : sampleId === "a-100"
                                      ? 100
                                      : intensity
                            }
                            layer={layer}
                            motionDx={0}
                            dockExtraWidth={0}
                        />
                    ) : sampleId === "b-regular" || sampleId === "b-clear" ? (
                        <LiquidUISampleBView
                            scene={scene}
                            viewport={viewport}
                            material={
                                sampleId === "b-regular" ? "regular" : "clear"
                            }
                            layer={layer}
                            motionDx={0}
                            dockExtraWidth={0}
                        />
                    ) : sampleId === "d-token" || sampleId === "d-scrim" ? (
                        <CandidateDesktopView
                            variant={sampleId}
                            scene={scene}
                            viewport={viewport}
                            snapshot={makeFictionalSnapshot(
                                scene.wallpaper,
                                scene.appearance,
                                35,
                            )}
                            layer={layer}
                            motionDx={0}
                            dockExtraWidth={0}
                        />
                    ) : nativeAvailable ? (
                        <img
                            src={nativeImgUrl}
                            alt="macOS Native NSGlassEffectView"
                            width={viewport.width}
                            height={viewport.height}
                            style={{ display: "block" }}
                            onError={() => setNativeAvailable(false)}
                        />
                    ) : (
                        <div style={{ padding: 24, color: "#f6a6a6" }}>
                            未找到原生采集图（{nativeImgUrl}
                            ），请先运行完整采集。
                        </div>
                    )}
                </div>
            </div>
        </div>
    );
}

// ---------- Entrypoint ----------

const urlSearch = new URLSearchParams(window.location.search);
const modeParam = urlSearch.get("mode");
if (modeParam === "preview-frame") {
    const rootEl = document.getElementById("root")!;
    createRoot(rootEl).render(<PreviewFrameView />);
} else if (modeParam === "optics-variant") {
    const eng =
        urlSearch.get("engine") === "chromium" ? "chromium" : "wkwebview";
    const vid = urlSearch.get("variantId") || "e-identity";
    void runOpticsVariantSuite(eng, vid);
} else {
    const engineMode = detectEngine();
    if (engineMode === "preview") {
        const rootEl = document.getElementById("root")!;
        createRoot(rootEl).render(<PreviewWorkbench />);
    } else {
        void runAutomatedSuite(engineMode);
    }
}
