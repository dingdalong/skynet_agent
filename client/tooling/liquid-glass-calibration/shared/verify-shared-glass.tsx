import React, { useState } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { Button, LayerProvider, Theme } from "@astryxdesign/core";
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
    Preferences,
    Wallpaper,
} from "@skynet/contracts";
import { applyDocumentGlassIntensity, LiquidGlass } from "@skynet/ui";
import { LiquidGlassRegion } from "@skynet/ui/s1";
import { getRetainedGlassImageCount } from "../../../packages/ui/src/liquidGlassCore";
import { Launchers } from "../../../packages/workspace/src/Launchers";
import { AppearanceSection } from "../../../builtins/settings/src/AppearanceSection";

declare global {
    interface Window {
        __sharedGlassResult?: unknown;
        __sharedGlassError?: string;
    }
}

interface WebKitLogWindow {
    webkit?: {
        messageHandlers?: {
            log?: { postMessage: (msg: string) => void };
        };
    };
}

function log(msg: string) {
    console.log(msg);
    (
        window as unknown as WebKitLogWindow
    ).webkit?.messageHandlers?.log?.postMessage(msg);
}

type AreaKind = "dock" | "topbar" | "region" | "other";

function classifyCanvas(cvs: HTMLCanvasElement | null | undefined): AreaKind {
    if (!cvs) return "other";
    if (cvs.hasAttribute("data-dock-liquid-glass")) return "dock";
    if (cvs.hasAttribute("data-liquid-glass-canvas")) {
        if (cvs.closest('[data-liquid-glass-region="bleed"]')) return "topbar";
        return "region";
    }
    return "other";
}

const counters = {
    getContextCalls: { dock: 0, topbar: 0, region: 0, other: 0 },
    getContextSuccess: { dock: 0, topbar: 0, region: 0, other: 0 },
    programsCreated: { dock: 0, topbar: 0, region: 0, other: 0 },
    programsDeleted: { dock: 0, topbar: 0, region: 0, other: 0 },
    texturesCreated: { dock: 0, topbar: 0, region: 0, other: 0 },
    texturesDeleted: { dock: 0, topbar: 0, region: 0, other: 0 },
    texUploads: { dock: 0, topbar: 0, region: 0, other: 0 },
    draws: { dock: 0, topbar: 0, region: 0, other: 0 },
    reallocs: { dock: 0, topbar: 0, region: 0, other: 0 },
    drawCpuMs: {
        dock: [] as number[],
        topbar: [] as number[],
        region: [] as number[],
    },
    lastPillRect: {
        dock: [0, 0, 0, 0] as [number, number, number, number],
        topbar: [] as Array<[number, number, number, number]>,
        region: [] as Array<[number, number, number, number]>,
    },
    lastOptScale: {
        region: [0, 0, 0, 0] as [number, number, number, number],
    },
    lastOptTone: {
        region: [0, 0, 0, 0] as [number, number, number, number],
    },
    activeResizeObservers: 0,
    activeMutationObservers: 0,
};

let simulateDockGetContextThrow = false;
let simulateNextRegionTexSecurityError = false;
let forceDisableRefractionOnRegion = false;
let preserveRegionDrawingBuffer = false;
const canvasGLMap = new WeakMap<HTMLCanvasElement, WebGLRenderingContext>();

const origGetContext = HTMLCanvasElement.prototype.getContext;
HTMLCanvasElement.prototype.getContext = function (
    this: HTMLCanvasElement,
    type: string,
    attrs?: unknown,
) {
    if (type === "webgl" || type === "experimental-webgl") {
        const area = classifyCanvas(this);
        counters.getContextCalls[area] += 1;
        if (simulateDockGetContextThrow && area === "dock") {
            throw new Error("Simulated WebGL getContext failure");
        }
        const effectiveAttrs =
            preserveRegionDrawingBuffer && area === "region"
                ? {
                      ...(attrs as WebGLContextAttributes),
                      preserveDrawingBuffer: true,
                  }
                : (attrs as WebGLContextAttributes);
        const ctx = origGetContext.call(this, type as "webgl", effectiveAttrs);
        if (ctx) {
            counters.getContextSuccess[area] += 1;
            canvasGLMap.set(this, ctx as WebGLRenderingContext);
        }
        return ctx;
    }
    return origGetContext.call(
        this,
        type as "2d",
        attrs as CanvasRenderingContext2DSettings,
    );
} as typeof HTMLCanvasElement.prototype.getContext;

const origWDesc = Object.getOwnPropertyDescriptor(
    HTMLCanvasElement.prototype,
    "width",
)!;
Object.defineProperty(HTMLCanvasElement.prototype, "width", {
    get() {
        return origWDesc.get!.call(this);
    },
    set(v: number) {
        const prev = origWDesc.get!.call(this);
        const area = classifyCanvas(this);
        if (prev !== v && prev > 0) counters.reallocs[area] += 1;
        origWDesc.set!.call(this, v);
    },
});

const glArea = (gl: WebGLRenderingContext): AreaKind =>
    classifyCanvas(gl.canvas as HTMLCanvasElement | null);

const origCreateProgram = WebGLRenderingContext.prototype.createProgram;
WebGLRenderingContext.prototype.createProgram = function () {
    const p = origCreateProgram.call(this);
    if (p) counters.programsCreated[glArea(this)] += 1;
    return p;
};
const origDeleteProgram = WebGLRenderingContext.prototype.deleteProgram;
WebGLRenderingContext.prototype.deleteProgram = function (p) {
    if (p) counters.programsDeleted[glArea(this)] += 1;
    return origDeleteProgram.call(this, p);
};

const origCreateTexture = WebGLRenderingContext.prototype.createTexture;
WebGLRenderingContext.prototype.createTexture = function () {
    const t = origCreateTexture.call(this);
    if (t) counters.texturesCreated[glArea(this)] += 1;
    return t;
};
const origDeleteTexture = WebGLRenderingContext.prototype.deleteTexture;
WebGLRenderingContext.prototype.deleteTexture = function (t) {
    if (t) counters.texturesDeleted[glArea(this)] += 1;
    return origDeleteTexture.call(this, t);
};

const origTexImage2D = WebGLRenderingContext.prototype.texImage2D;
WebGLRenderingContext.prototype.texImage2D = function (...args: unknown[]) {
    const area = glArea(this);
    counters.texUploads[area] += 1;
    if (simulateNextRegionTexSecurityError && area === "region") {
        simulateNextRegionTexSecurityError = false;
        throw new DOMException("Tainted canvas/image", "SecurityError");
    }
    return (origTexImage2D as (...a: unknown[]) => void).apply(this, args);
};

const locNames = new WeakMap<WebGLUniformLocation, string>();
const origGetUniform = WebGLRenderingContext.prototype.getUniformLocation;
WebGLRenderingContext.prototype.getUniformLocation = function (prog, name) {
    const loc = origGetUniform.call(this, prog, name);
    if (loc) locNames.set(loc, name);
    return loc;
};

let currentTopbarBatch: Array<[number, number, number, number]> = [];
let currentRegionBatch: Array<[number, number, number, number]> = [];
const origClear = WebGLRenderingContext.prototype.clear;
WebGLRenderingContext.prototype.clear = function (mask) {
    const area = glArea(this);
    if (area === "topbar") currentTopbarBatch = [];
    if (area === "region") currentRegionBatch = [];
    return origClear.call(this, mask);
};

const origUniform4f = WebGLRenderingContext.prototype.uniform4f;
WebGLRenderingContext.prototype.uniform4f = function (loc, x, y, z, w) {
    const name = loc ? locNames.get(loc) : undefined;
    const area = glArea(this);
    if (name === "u_optScale" && area === "region") {
        const effX = forceDisableRefractionOnRegion ? 0 : x;
        counters.lastOptScale.region = [effX, y, z, w];
        return origUniform4f.call(this, loc, effX, y, z, w);
    }
    if (name === "u_optTone" && area === "region") {
        counters.lastOptTone.region = [x, y, z, w];
    }
    if (name === "u_pillRect") {
        if (area === "dock") {
            counters.lastPillRect.dock = [x, y, z, w];
        } else if (area === "topbar") {
            currentTopbarBatch.push([x, y, z, w]);
            counters.lastPillRect.topbar = [...currentTopbarBatch];
        } else if (area === "region") {
            currentRegionBatch.push([x, y, z, w]);
            counters.lastPillRect.region = [...currentRegionBatch];
        }
    }
    return origUniform4f.call(this, loc, x, y, z, w);
};

const origDrawArrays = WebGLRenderingContext.prototype.drawArrays;
WebGLRenderingContext.prototype.drawArrays = function (mode, first, count) {
    const area = glArea(this);
    const t0 = performance.now();
    const res = origDrawArrays.call(this, mode, first, count);
    const dt = performance.now() - t0;
    counters.draws[area] += 1;
    if (area === "dock" || area === "topbar" || area === "region") {
        counters.drawCpuMs[area].push(dt);
    }
    return res;
};

const liveRO = new WeakSet<ResizeObserver>();
const origROObserve = ResizeObserver.prototype.observe;
const origRODisconnect = ResizeObserver.prototype.disconnect;
ResizeObserver.prototype.observe = function (...args) {
    if (!liveRO.has(this)) {
        liveRO.add(this);
        counters.activeResizeObservers += 1;
    }
    return origROObserve.apply(this, args);
};
ResizeObserver.prototype.disconnect = function () {
    if (liveRO.has(this)) {
        liveRO.delete(this);
        counters.activeResizeObservers -= 1;
    }
    return origRODisconnect.call(this);
};

const liveMO = new WeakSet<MutationObserver>();
const origMOObserve = MutationObserver.prototype.observe;
const origMODisconnect = MutationObserver.prototype.disconnect;
MutationObserver.prototype.observe = function (...args) {
    if (!liveMO.has(this)) {
        liveMO.add(this);
        counters.activeMutationObservers += 1;
    }
    return origMOObserve.apply(this, args);
};
MutationObserver.prototype.disconnect = function () {
    if (liveMO.has(this)) {
        liveMO.delete(this);
        counters.activeMutationObservers -= 1;
    }
    return origMODisconnect.call(this);
};

function nextFrame(): Promise<number> {
    return new Promise((r) => requestAnimationFrame(r));
}
async function waitFrames(
    n: number,
): Promise<{ frames: number; wallMs: number }> {
    const t0 = performance.now();
    for (let i = 0; i < n; i++) await nextFrame();
    return { frames: n, wallMs: +(performance.now() - t0).toFixed(2) };
}
function sleep(ms: number): Promise<void> {
    return new Promise((r) => setTimeout(r, ms));
}
function stats(arr: number[]) {
    if (!arr.length) return { count: 0, min: 0, median: 0, p95: 0, max: 0 };
    const s = [...arr].sort((a, b) => a - b);
    const pick = (p: number) =>
        s[Math.min(s.length - 1, Math.floor(p * (s.length - 1)))];
    return {
        count: s.length,
        min: +s[0].toFixed(3),
        median: +pick(0.5).toFixed(3),
        p95: +pick(0.95).toFixed(3),
        max: +s[s.length - 1].toFixed(3),
    };
}
function snapCounters() {
    return {
        getContextCalls: { ...counters.getContextCalls },
        getContextSuccess: { ...counters.getContextSuccess },
        programsCreated: { ...counters.programsCreated },
        programsDeleted: { ...counters.programsDeleted },
        texturesCreated: { ...counters.texturesCreated },
        texturesDeleted: { ...counters.texturesDeleted },
        texUploads: { ...counters.texUploads },
        draws: { ...counters.draws },
        reallocs: { ...counters.reallocs },
        activeResizeObservers: counters.activeResizeObservers,
        activeMutationObservers: counters.activeMutationObservers,
    };
}

function makeApp(id: string, name: string, running = false): AppSummary {
    return {
        id,
        name,
        version: "1.0.0",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: [],
        status: running ? "running" : "stopped",
        pid: running ? 1 : 0,
        actions: {},
    };
}

function makeSnapshot(
    opts: {
        dockIds?: string[];
        wallpaper?: Wallpaper;
        appearance?: "light" | "dark" | "system";
        glassIntensity?: number;
    } = {},
): HostSnapshot {
    const apps = [
        makeApp("agent", "Agent", true),
        makeApp("app-center", "应用中心", false),
        makeApp("settings", "设置", false),
        makeApp("notes", "备忘录", false),
    ];
    const dockIds = opts.dockIds ?? ["agent", "app-center"];
    const desktopIds = apps
        .map((a) => a.id)
        .filter((id) => !dockIds.includes(id));
    return {
        revision: 1,
        user: {
            userId: "u1",
            username: "alice",
            url: "http://127.0.0.1:18787",
        },
        apps,
        preferences: {
            appearance: opts.appearance ?? "light",
            wallpaper: opts.wallpaper ?? "forest",
            reduceMotion: false,
            glassIntensity: opts.glassIntensity ?? 35,
        },
        capabilities: {
            platform: "macos",
            splitView: true,
            installApplications: true,
            runtimeIsolation: "process",
        },
        workspace: {
            mode: "desktop",
            panes: [],
            ratio: 0.5,
            recent: ["agent"],
            layouts: {
                wide: { desktop: desktopIds, dock: dockIds },
                narrow: { desktop: desktopIds, dock: dockIds },
            },
        },
    };
}

function createDiagonalDataUrl(w = 960, h = 152): string {
    const c = document.createElement("canvas");
    c.width = w;
    c.height = h;
    const ctx = c.getContext("2d")!;
    ctx.fillStyle = "#181818";
    ctx.fillRect(0, 0, w, h);
    ctx.fillStyle = "#f2f2f2";
    ctx.beginPath();
    ctx.moveTo(0, 0);
    ctx.lineTo(100, 0);
    ctx.lineTo(100 + h, h);
    ctx.lineTo(0, h);
    ctx.closePath();
    ctx.fill();
    return c.toDataURL("image/png");
}

function createSolidSwatchUrl(index: number): string {
    const c = document.createElement("canvas");
    c.width = 64;
    c.height = 32;
    const ctx = c.getContext("2d")!;
    ctx.fillStyle = `hsl(${(index * 19) % 360}, 65%, 45%)`;
    ctx.fillRect(0, 0, 64, 32);
    return c.toDataURL("image/png");
}

function readCanvasPixels(
    cvs: HTMLCanvasElement,
): { data: Uint8Array; w: number; h: number } | null {
    const gl = canvasGLMap.get(cvs);
    if (!gl || cvs.width <= 0 || cvs.height <= 0) return null;
    const w = cvs.width;
    const h = cvs.height;
    const raw = new Uint8Array(w * h * 4);
    gl.readPixels(0, 0, w, h, gl.RGBA, gl.UNSIGNED_BYTE, raw);
    const topDown = new Uint8Array(w * h * 4);
    for (let y = 0; y < h; y++) {
        topDown.set(
            raw.subarray((h - 1 - y) * w * 4, (h - y) * w * 4),
            y * w * 4,
        );
    }
    return { data: topDown, w, h };
}

function findEdgeXInPill(
    px: { data: Uint8Array; w: number; h: number },
    pillRect: { x: number; y: number; w: number; h: number },
    yOffsetCss: number,
    dpr: number,
): number {
    const yPx = Math.min(
        px.h - 1,
        Math.max(0, Math.round((pillRect.y + yOffsetCss) * dpr)),
    );
    const xStart = Math.max(0, Math.round((pillRect.x + 12) * dpr));
    const xEnd = Math.min(
        px.w - 1,
        Math.round((pillRect.x + pillRect.w - 12) * dpr),
    );
    const lums: number[] = [];
    let lo = 255;
    let hi = 0;
    for (let x = xStart; x < xEnd; x++) {
        const i = (yPx * px.w + x) * 4;
        const l =
            0.2126 * px.data[i] +
            0.7152 * px.data[i + 1] +
            0.0722 * px.data[i + 2];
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
            const denom = lums[i] - lums[i - 1];
            const frac =
                Math.abs(denom) > 1e-4 ? (mid - lums[i - 1]) / denom : 0;
            return (xStart + i - 1 + frac) / dpr;
        }
    }
    return NaN;
}

let desktopCtrl: {
    setSnap: (s: HostSnapshot) => void;
    setBox: (w: number, h: number) => void;
    setMounted: (m: boolean) => void;
} | null = null;

function DesktopHarness({ initial }: { initial: HostSnapshot }) {
    const [snap, setSnap] = useState(initial);
    const [box, setBox] = useState({ w: 1280, h: 800 });
    const [mounted, setMounted] = useState(true);
    desktopCtrl = { setSnap, setBox: (w, h) => setBox({ w, h }), setMounted };
    return (
        <Theme theme={neutralTheme} mode={snap.preferences.appearance}>
            <InternationalizationProvider
                locale="zh-CN"
                messages={{ "zh-CN": chinese }}
            >
                <LayerProvider>
                    <div
                        style={{
                            width: box.w,
                            height: box.h,
                            overflow: "hidden",
                            position: "relative",
                        }}
                    >
                        {mounted && (
                            <Launchers
                                snapshot={snap}
                                execute={async () => true}
                                compact={box.w < 720}
                                layoutTier={box.w < 720 ? "narrow" : "wide"}
                                onOpenPalette={() => {}}
                                onRequestLogout={() => {}}
                            />
                        )}
                    </div>
                </LayerProvider>
            </InternationalizationProvider>
        </Theme>
    );
}

let setThirdPillVisible: ((v: boolean) => void) | null = null;
let setSecondPillVisible: ((v: boolean) => void) | null = null;

function DynamicSecondPill() {
    const [shown, setShown] = useState(false);
    setSecondPillVisible = setShown;
    if (!shown) return null;
    return (
        <LiquidGlass data-test-pill="second" height={30} paddingInline={2}>
            <Button
                label="第二组"
                variant="ghost"
                size="sm"
                onClick={() => {}}
            />
        </LiquidGlass>
    );
}

function DynamicThirdPill() {
    const [shown, setShown] = useState(false);
    setThirdPillVisible = setShown;
    if (!shown) return null;
    return (
        <LiquidGlass data-test-pill="third" height={30} paddingInline={2}>
            <Button
                label="第三组"
                variant="ghost"
                size="sm"
                onClick={() => {}}
            />
        </LiquidGlass>
    );
}

let regionCtrl: {
    setBg: (s: string) => void;
    setPreviewInt: (v: number | undefined) => void;
} | null = null;

function RegionTestHarness({
    initialBg,
    initialIntensity,
}: {
    initialBg: string;
    initialIntensity?: number;
}) {
    const [bg, setBg] = useState(initialBg);
    const [previewInt, setPreviewInt] = useState<number | undefined>(
        initialIntensity,
    );
    regionCtrl = { setBg, setPreviewInt };
    return (
        <Theme theme={neutralTheme} mode="light">
            <InternationalizationProvider
                locale="zh-CN"
                messages={{ "zh-CN": chinese }}
            >
                <LayerProvider>
                    <div style={{ width: 480, padding: 0 }}>
                        <LiquidGlassRegion
                            backgroundSrc={bg}
                            previewIntensity={previewInt}
                            hAlign="between"
                            vAlign="center"
                            gap={2}
                            paddingInline={3}
                            height={76}
                            width={480}
                        >
                            <LiquidGlass
                                data-test-pill="first"
                                height={30}
                                paddingInline={2}
                                style={{ width: 120 }}
                            >
                                <Button
                                    label="第一组"
                                    variant="ghost"
                                    size="sm"
                                    onClick={() => {}}
                                />
                            </LiquidGlass>
                            <DynamicThirdPill />
                            <DynamicSecondPill />
                        </LiquidGlassRegion>
                    </div>
                </LayerProvider>
            </InternationalizationProvider>
        </Theme>
    );
}

type PosHarnessState = {
    hAlign: "start" | "center" | "end";
    vAlign: "start" | "center" | "end";
    gap: 2 | 10;
    showSecond: boolean;
    firstKey: string;
    bg: string;
    mounted: boolean;
    unrelatedNonce: number;
};

let posCtrl: ((fn: (prev: PosHarnessState) => PosHarnessState) => void) | null =
    null;

function PositionAndCacheHarness({ initialBg }: { initialBg: string }) {
    const [state, setState] = useState<PosHarnessState>({
        hAlign: "start",
        vAlign: "center",
        gap: 2,
        showSecond: false,
        firstKey: "pill-a",
        bg: initialBg,
        mounted: true,
        unrelatedNonce: 0,
    });
    posCtrl = setState;
    return (
        <Theme theme={neutralTheme} mode="light">
            <InternationalizationProvider
                locale="zh-CN"
                messages={{ "zh-CN": chinese }}
            >
                <LayerProvider>
                    <div
                        data-unrelated-nonce={state.unrelatedNonce}
                        style={{ width: 560, padding: 0 }}
                    >
                        {state.mounted && (
                            <LiquidGlassRegion
                                backgroundSrc={state.bg}
                                hAlign={state.hAlign}
                                vAlign={state.vAlign}
                                gap={state.gap}
                                paddingInline={0}
                                height={96}
                                width={560}
                            >
                                <LiquidGlass
                                    key={state.firstKey}
                                    data-pos-pill="first"
                                    data-pill-key={state.firstKey}
                                    height={32}
                                    paddingInline={2}
                                    style={{ width: 115.25 }}
                                >
                                    <Button
                                        label="位移"
                                        variant="ghost"
                                        size="sm"
                                        onClick={() => {}}
                                    />
                                </LiquidGlass>
                                {state.showSecond && (
                                    <LiquidGlass
                                        data-pos-pill="second"
                                        height={32}
                                        paddingInline={2}
                                        style={{ width: 115.25 }}
                                    >
                                        <Button
                                            label="间距"
                                            variant="ghost"
                                            size="sm"
                                            onClick={() => {}}
                                        />
                                    </LiquidGlass>
                                )}
                            </LiquidGlassRegion>
                        )}
                    </div>
                </LayerProvider>
            </InternationalizationProvider>
        </Theme>
    );
}

let settingsCtrl: {
    setPrefs: (p: Preferences) => void;
    setMounted: (m: boolean) => void;
} | null = null;

function SettingsHarness({
    initial,
    onWrite,
}: {
    initial: Preferences;
    onWrite: (v: number) => Promise<boolean>;
}) {
    const [prefs, setPrefs] = useState(initial);
    const [mounted, setMounted] = useState(true);
    settingsCtrl = { setPrefs, setMounted };
    return (
        <Theme theme={neutralTheme} mode={prefs.appearance}>
            <InternationalizationProvider
                locale="zh-CN"
                messages={{ "zh-CN": chinese }}
            >
                <LayerProvider>
                    <div style={{ width: 760, padding: 24 }}>
                        {mounted && (
                            <AppearanceSection
                                preferences={prefs}
                                compact={false}
                                onChangeAppearance={() => {}}
                                onChangeGlassIntensity={onWrite}
                                onChangeWallpaper={() => {}}
                                onChangeReduceMotion={() => {}}
                            />
                        )}
                    </div>
                </LayerProvider>
            </InternationalizationProvider>
        </Theme>
    );
}

async function waitForCanvasReady(
    selector: string,
    timeoutMs = 4000,
): Promise<HTMLCanvasElement | null> {
    const t0 = performance.now();
    while (performance.now() - t0 < timeoutMs) {
        const el = document.querySelector<HTMLCanvasElement>(selector);
        if (el && el.width > 0 && el.style.display !== "none") return el;
        await nextFrame();
    }
    return document.querySelector<HTMLCanvasElement>(selector);
}

async function runSuite() {
    const container = document.getElementById("root")!;
    const root: Root = createRoot(container);
    const results: Record<string, unknown> = {
        userAgent: navigator.userAgent,
        dpr: window.devicePixelRatio,
        viewport: { w: 1280, h: 800 },
    };

    // A. Initial Desktop Load (3 fresh-mount repeats)
    log("[SHARED] A. Initial Desktop Load...");
    const initRuns: Array<Record<string, unknown>> = [];
    root.render(<DesktopHarness initial={makeSnapshot()} />);
    await waitFrames(2);
    desktopCtrl!.setMounted(false);
    await waitFrames(3);
    for (let rep = 0; rep < 3; rep++) {
        counters.drawCpuMs.dock = [];
        counters.drawCpuMs.topbar = [];
        const before = snapCounters();
        const tMount = performance.now();
        desktopCtrl!.setMounted(true);
        const dockCvs = await waitForCanvasReady("[data-dock-liquid-glass]");
        const topCvs = await waitForCanvasReady(
            '[data-liquid-glass-region="bleed"] [data-liquid-glass-canvas]',
        );
        const firstPaintMs = +(performance.now() - tMount).toFixed(2);
        const settleWait = await waitFrames(4);
        const after = snapCounters();
        const topRect = topCvs?.getBoundingClientRect();
        const dockRect = dockCvs?.getBoundingClientRect();
        initRuns.push({
            repeat: rep + 1,
            firstPaintWallMs: firstPaintMs,
            scriptSettleWait: settleWait,
            contextsDelta: {
                dock:
                    after.getContextSuccess.dock -
                    before.getContextSuccess.dock,
                topbar:
                    after.getContextSuccess.topbar -
                    before.getContextSuccess.topbar,
                total:
                    after.getContextSuccess.dock +
                    after.getContextSuccess.topbar -
                    (before.getContextSuccess.dock +
                        before.getContextSuccess.topbar),
            },
            programsDelta: {
                dock: after.programsCreated.dock - before.programsCreated.dock,
                topbar:
                    after.programsCreated.topbar -
                    before.programsCreated.topbar,
            },
            texUploadsDelta: {
                dock: after.texUploads.dock - before.texUploads.dock,
                topbar: after.texUploads.topbar - before.texUploads.topbar,
            },
            drawsDelta: {
                dock: after.draws.dock - before.draws.dock,
                topbar: after.draws.topbar - before.draws.topbar,
            },
            drawCpuMs: {
                dock: stats(counters.drawCpuMs.dock),
                topbar: stats(counters.drawCpuMs.topbar),
            },
            canvasBuffers: {
                dockPx: dockCvs ? [dockCvs.width, dockCvs.height] : [0, 0],
                dockCss: dockRect
                    ? [+dockRect.width.toFixed(1), +dockRect.height.toFixed(1)]
                    : [0, 0],
                dockBufferMiB: dockCvs
                    ? +(
                          (dockCvs.width * dockCvs.height * 4) /
                          (1024 * 1024)
                      ).toFixed(3)
                    : 0,
                topbarPx: topCvs ? [topCvs.width, topCvs.height] : [0, 0],
                topbarCss: topRect
                    ? [+topRect.width.toFixed(1), +topRect.height.toFixed(1)]
                    : [0, 0],
                topbarBufferMiB: topCvs
                    ? +(
                          (topCvs.width * topCvs.height * 4) /
                          (1024 * 1024)
                      ).toFixed(3)
                    : 0,
            },
        });
        if (rep < 2) {
            desktopCtrl!.setMounted(false);
            await waitFrames(3);
        }
    }
    results.initialLoad = initRuns;

    // B. Intensity Scrub
    log("[SHARED] B. Intensity Scrub...");
    counters.drawCpuMs.dock = [];
    counters.drawCpuMs.topbar = [];
    const bBefore = snapCounters();
    const scrubSeq = [20, 10, 0, 25, 50, 75, 100, 70, 50, 35];
    let scrubWaitFrames = 0;
    let scrubWaitWallMs = 0;
    for (const val of scrubSeq) {
        desktopCtrl!.setSnap(makeSnapshot({ glassIntensity: val }));
        const w = await waitFrames(2);
        scrubWaitFrames += w.frames;
        scrubWaitWallMs += w.wallMs;
    }
    const bAfter = snapCounters();
    results.intensityScrub = {
        steps: scrubSeq.length,
        scriptWait: {
            frames: scrubWaitFrames,
            wallMs: +scrubWaitWallMs.toFixed(2),
        },
        texUploadsDelta: {
            dock: bAfter.texUploads.dock - bBefore.texUploads.dock,
            topbar: bAfter.texUploads.topbar - bBefore.texUploads.topbar,
        },
        programsDelta: {
            dock: bAfter.programsCreated.dock - bBefore.programsCreated.dock,
            topbar:
                bAfter.programsCreated.topbar - bBefore.programsCreated.topbar,
        },
        drawsDelta: {
            dock: bAfter.draws.dock - bBefore.draws.dock,
            topbar: bAfter.draws.topbar - bBefore.draws.topbar,
        },
        drawCpuMs: {
            dock: stats(counters.drawCpuMs.dock),
            topbar: stats(counters.drawCpuMs.topbar),
        },
    };

    // C. Dock Expand/Shrink isolation & Idle 2s & 10x Mount/Unmount
    log("[SHARED] C. Dock Isolation, Idle 2s & 10x Mount/Unmount...");
    await waitFrames(5);
    const dBefore = snapCounters();
    desktopCtrl!.setSnap(
        makeSnapshot({ dockIds: ["agent", "app-center", "settings"] }),
    );
    await sleep(420);
    await waitFrames(5);
    const dMid = snapCounters();
    desktopCtrl!.setSnap(makeSnapshot({ dockIds: ["agent", "app-center"] }));
    await sleep(420);
    await waitFrames(5);
    const dAfter = snapCounters();
    results.dockMotion = {
        expand: {
            dockDraws: dMid.draws.dock - dBefore.draws.dock,
            topbarDraws: dMid.draws.topbar - dBefore.draws.topbar,
            dockReallocs: dMid.reallocs.dock - dBefore.reallocs.dock,
            topbarReallocs: dMid.reallocs.topbar - dBefore.reallocs.topbar,
        },
        shrink: {
            dockDraws: dAfter.draws.dock - dMid.draws.dock,
            topbarDraws: dAfter.draws.topbar - dMid.draws.topbar,
            dockReallocs: dAfter.reallocs.dock - dMid.reallocs.dock,
            topbarReallocs: dAfter.reallocs.topbar - dMid.reallocs.topbar,
        },
    };

    const fBefore = snapCounters();
    await sleep(2050);
    const fAfter = snapCounters();
    results.idle2s = {
        dockDraws: fAfter.draws.dock - fBefore.draws.dock,
        topbarDraws: fAfter.draws.topbar - fBefore.draws.topbar,
    };

    desktopCtrl!.setMounted(false);
    await waitFrames(4);
    const gBefore = snapCounters();
    const canvasesBefore = document.querySelectorAll("canvas").length;
    for (let i = 0; i < 10; i++) {
        desktopCtrl!.setMounted(true);
        await waitFrames(3);
        desktopCtrl!.setMounted(false);
        await waitFrames(2);
    }
    const gAfter = snapCounters();
    results.mountUnmount10x = {
        canvasesDelta:
            document.querySelectorAll("canvas").length - canvasesBefore,
        netProgramsDock:
            gAfter.programsCreated.dock -
            gBefore.programsCreated.dock -
            (gAfter.programsDeleted.dock - gBefore.programsDeleted.dock),
        netProgramsTopbar:
            gAfter.programsCreated.topbar -
            gBefore.programsCreated.topbar -
            (gAfter.programsDeleted.topbar - gBefore.programsDeleted.topbar),
        netTexturesDock:
            gAfter.texturesCreated.dock -
            gBefore.texturesCreated.dock -
            (gAfter.texturesDeleted.dock - gBefore.texturesDeleted.dock),
        netTexturesTopbar:
            gAfter.texturesCreated.topbar -
            gBefore.texturesCreated.topbar -
            (gAfter.texturesDeleted.topbar - gBefore.texturesDeleted.topbar),
        resizeObserversDelta:
            gAfter.activeResizeObservers - gBefore.activeResizeObservers,
        mutationObserversDelta:
            gAfter.activeMutationObservers - gBefore.activeMutationObservers,
        retainedImagesAfterDesktopUnmount: getRetainedGlassImageCount(),
    };

    // D. Desktop Lifecycle Fixes (H1-H4)
    log("[SHARED] D. Desktop Lifecycle Fixes...");
    const fixes: Record<string, unknown> = {};
    document.documentElement.dataset.reduceTransparency = "true";
    const h1Before = snapCounters();
    desktopCtrl!.setMounted(true);
    await sleep(80);
    await waitFrames(4);
    const h1After = snapCounters();
    delete document.documentElement.dataset.reduceTransparency;
    await sleep(100);
    await waitFrames(5);
    fixes.fix1_initialSolidA11y = {
        getContextCallsDock:
            h1After.getContextCalls.dock - h1Before.getContextCalls.dock,
        getContextCallsTopbar:
            h1After.getContextCalls.topbar - h1Before.getContextCalls.topbar,
        programsCreatedDock:
            h1After.programsCreated.dock - h1Before.programsCreated.dock,
        programsCreatedTopbar:
            h1After.programsCreated.topbar - h1Before.programsCreated.topbar,
        texUploadsTotal:
            h1After.texUploads.dock +
            h1After.texUploads.topbar -
            (h1Before.texUploads.dock + h1Before.texUploads.topbar),
        drawsTotal:
            h1After.draws.dock +
            h1After.draws.topbar -
            (h1Before.draws.dock + h1Before.draws.topbar),
        recoveredTopbarPills: document.querySelectorAll(
            '[data-liquid-glass="true"][data-glass-surface="webgl"]',
        ).length,
    };

    const origHiddenDesc =
        Object.getOwnPropertyDescriptor(Document.prototype, "hidden") ||
        Object.getOwnPropertyDescriptor(document, "hidden");
    let fakeHidden = true;
    Object.defineProperty(document, "hidden", {
        configurable: true,
        get: () => fakeHidden,
    });
    document.dispatchEvent(new Event("visibilitychange"));
    await waitFrames(3);
    const h2Before = snapCounters();
    desktopCtrl!.setSnap(
        makeSnapshot({ glassIntensity: 85, wallpaper: "coast" }),
    );
    await sleep(100);
    await waitFrames(4);
    const h2Hidden = snapCounters();
    fakeHidden = false;
    if (origHiddenDesc)
        Object.defineProperty(document, "hidden", origHiddenDesc);
    else delete (document as unknown as Record<string, unknown>).hidden;
    document.dispatchEvent(new Event("visibilitychange"));
    await sleep(100);
    await waitFrames(4);
    const h2Visible = snapCounters();
    fixes.fix2_hiddenUpdateDraws = {
        dockDrawsWhileHidden: h2Hidden.draws.dock - h2Before.draws.dock,
        topbarDrawsWhileHidden: h2Hidden.draws.topbar - h2Before.draws.topbar,
        dockDrawsAfterVisible: h2Visible.draws.dock - h2Hidden.draws.dock,
        topbarDrawsAfterVisible: h2Visible.draws.topbar - h2Hidden.draws.topbar,
    };

    desktopCtrl!.setSnap(
        makeSnapshot({ glassIntensity: 35, wallpaper: "forest" }),
    );
    await sleep(100);
    await waitFrames(4);
    const pillsBeforeShift = Array.from(
        document.querySelectorAll<HTMLElement>('[data-liquid-glass="true"]'),
    );
    const rootRect3 = document
        .querySelector("[data-layout-tier]")!
        .getBoundingClientRect();
    const domBeforeX =
        pillsBeforeShift[0].getBoundingClientRect().left - rootRect3.left;
    const h3Before = snapCounters();
    document.documentElement.style.setProperty("--window-controls-end", "72px");
    await waitFrames(5);
    const h3After = snapCounters();
    const domAfterX =
        pillsBeforeShift[0].getBoundingClientRect().left - rootRect3.left;
    const glAfterX = counters.lastPillRect.topbar[0]?.[0] ?? -1;
    document.documentElement.style.removeProperty("--window-controls-end");
    await waitFrames(4);
    fixes.fix3_positionOnlyShift = {
        domBeforeX: +domBeforeX.toFixed(2),
        domAfterX: +domAfterX.toFixed(2),
        glAfterX: +glAfterX.toFixed(2),
        lagPx: +Math.abs(domAfterX - glAfterX).toFixed(2),
        topbarDrawsOnShift: h3After.draws.topbar - h3Before.draws.topbar,
    };

    desktopCtrl!.setMounted(false);
    await waitFrames(3);
    let uncaughtErr = "";
    const onErr = (e: ErrorEvent) => {
        uncaughtErr = e.message || String(e.error);
        e.preventDefault();
    };
    window.addEventListener("error", onErr);
    simulateDockGetContextThrow = true;
    desktopCtrl!.setMounted(true);
    await waitFrames(5);
    const dockElAfterThrow = document.querySelector<HTMLElement>(
        '[data-drop-area="dock"]',
    );
    simulateDockGetContextThrow = false;
    window.removeEventListener("error", onErr);
    fixes.fix4_dockGetContextThrow = {
        dockStillMounted: Boolean(dockElAfterThrow),
        dockGlassAttr: dockElAfterThrow?.dataset.dockGlass ?? null,
        uncaughtError: uncaughtErr,
    };

    // E. Real Refraction Proof + Dynamic 1 -> 2 -> 3 -> 2 + Tainted Recovery
    log(
        "[SHARED] E. Refraction Proof, Dynamic 1->2->3->2 & Tainted Recovery...",
    );
    preserveRegionDrawingBuffer = true;
    const diagUrl = createDiagonalDataUrl();
    root.render(
        <RegionTestHarness initialBg={diagUrl} initialIntensity={35} />,
    );
    const regCvs = await waitForCanvasReady(
        '[data-liquid-glass-region="true"] [data-liquid-glass-canvas]',
    );
    await waitFrames(5);

    const regRect = regCvs!.getBoundingClientRect();
    const firstPillEl = document.querySelector<HTMLElement>(
        '[data-test-pill="first"]',
    )!;
    const fpRect = firstPillEl.getBoundingClientRect();
    const fpLocal = {
        x: fpRect.left - regRect.left,
        y: fpRect.top - regRect.top,
        w: fpRect.width,
        h: fpRect.height,
    };

    const pxOn = readCanvasPixels(regCvs!)!;
    const topXOn = findEdgeXInPill(pxOn, fpLocal, 1.5, window.devicePixelRatio);
    const ctrXOn = findEdgeXInPill(
        pxOn,
        fpLocal,
        fpLocal.h * 0.5,
        window.devicePixelRatio,
    );
    const botXOn = findEdgeXInPill(
        pxOn,
        fpLocal,
        fpLocal.h - 1.5,
        window.devicePixelRatio,
    );

    forceDisableRefractionOnRegion = true;
    regionCtrl!.setPreviewInt(36);
    await waitFrames(3);
    regionCtrl!.setPreviewInt(35);
    await waitFrames(3);
    const pxOff = readCanvasPixels(regCvs!)!;
    const topXOff = findEdgeXInPill(
        pxOff,
        fpLocal,
        1.5,
        window.devicePixelRatio,
    );
    const ctrXOff = findEdgeXInPill(
        pxOff,
        fpLocal,
        fpLocal.h * 0.5,
        window.devicePixelRatio,
    );
    const botXOff = findEdgeXInPill(
        pxOff,
        fpLocal,
        fpLocal.h - 1.5,
        window.devicePixelRatio,
    );
    forceDisableRefractionOnRegion = false;
    regionCtrl!.setPreviewInt(36);
    await waitFrames(2);
    regionCtrl!.setPreviewInt(35);
    await waitFrames(3);

    results.refractionProof = {
        topEdgeShiftCssPx: +(topXOn - topXOff).toFixed(2),
        centerShiftCssPx: +(ctrXOn - ctrXOff).toFixed(2),
        botEdgeShiftCssPx: +(botXOn - botXOff).toFixed(2),
        firstPillSurface: firstPillEl.dataset.glassSurface ?? null,
    };

    const dynBefore = snapCounters();
    setSecondPillVisible!(true);
    await waitFrames(4);
    const pillsAt2 = counters.lastPillRect.region.length;
    setThirdPillVisible!(true);
    await waitFrames(4);
    const dynAt3 = snapCounters();
    const pillsAt3 = counters.lastPillRect.region.length;
    const thirdEl = document.querySelector<HTMLElement>(
        '[data-test-pill="third"]',
    )!;
    const thirdRect = thirdEl.getBoundingClientRect();
    const thirdLocalX = thirdRect.left - regRect.left;
    const thirdGlRect = counters.lastPillRect.region[1] ?? [0, 0, 0, 0];
    const thirdLagPx = +Math.abs(thirdLocalX - thirdGlRect[0]).toFixed(2);
    const thirdSurfaceAt3 = thirdEl.dataset.glassSurface ?? null;
    const sampleCenterAlpha = (
        px: { data: Uint8Array; w: number; h: number },
        xCss: number,
        yCss: number,
    ) => {
        const sx = Math.min(
            px.w - 1,
            Math.max(0, Math.round(xCss * window.devicePixelRatio)),
        );
        const sy = Math.min(
            px.h - 1,
            Math.max(0, Math.round(yCss * window.devicePixelRatio)),
        );
        return px.data[(sy * px.w + sx) * 4 + 3];
    };
    const pxAt3 = readCanvasPixels(regCvs!)!;
    const thirdAlphaWhileMounted = sampleCenterAlpha(
        pxAt3,
        thirdLocalX + thirdRect.width * 0.5,
        thirdRect.top - regRect.top + thirdRect.height * 0.5,
    );
    setThirdPillVisible!(false);
    await waitFrames(4);
    const dynBackAt2 = snapCounters();
    const pillsBackAt2 = counters.lastPillRect.region.length;
    const pxBackAt2 = readCanvasPixels(regCvs!)!;
    const thirdAlphaAfterUnmount = sampleCenterAlpha(
        pxBackAt2,
        thirdLocalX + thirdRect.width * 0.5,
        thirdRect.top - regRect.top + thirdRect.height * 0.5,
    );

    results.dynamicPills1232 = {
        pillsAt2,
        pillsAt3,
        pillsBackAt2,
        thirdLagPx,
        thirdSurfaceAt3,
        thirdAlphaWhileMounted,
        thirdAlphaAfterUnmount,
        newContexts:
            dynBackAt2.getContextSuccess.region -
            dynBefore.getContextSuccess.region,
        newPrograms:
            dynBackAt2.programsCreated.region -
            dynBefore.programsCreated.region,
        newTexUploads:
            dynBackAt2.texUploads.region - dynBefore.texUploads.region,
        newResizeObservers:
            dynAt3.activeResizeObservers - dynBefore.activeResizeObservers,
        newMutationObservers:
            dynAt3.activeMutationObservers - dynBefore.activeMutationObservers,
    };

    regionCtrl!.setPreviewInt(undefined);
    await waitFrames(3);
    const prefBefore = snapCounters();
    const prefTrace: Array<{
        set: number;
        optScale0: number;
        optTone3: number;
        cssBlur: string;
    }> = [];
    for (const val of [35, 100, 0, 35]) {
        applyDocumentGlassIntensity(val, false);
        await waitFrames(3);
        prefTrace.push({
            set: val,
            optScale0: +counters.lastOptScale.region[0].toFixed(3),
            optTone3: +counters.lastOptTone.region[3].toFixed(3),
            cssBlur: getComputedStyle(document.documentElement)
                .getPropertyValue("--skynet-pill-blur")
                .trim(),
        });
    }
    const prefAfter = snapCounters();
    results.documentPreferenceSync = {
        trace: prefTrace,
        texUploadsDelta:
            prefAfter.texUploads.region - prefBefore.texUploads.region,
        programsDelta:
            prefAfter.programsCreated.region -
            prefBefore.programsCreated.region,
    };

    const secBefore = snapCounters();
    simulateNextRegionTexSecurityError = true;
    const altDiag = createDiagonalDataUrl(960, 152) + "#taint-test";
    regionCtrl!.setBg(altDiag);
    await sleep(60);
    await waitFrames(5);
    const secAfterFail = snapCounters();
    const surfaceDuringFail = firstPillEl.dataset.glassSurface ?? null;
    await waitFrames(5);
    const secAfterWait = snapCounters();
    regionCtrl!.setBg(diagUrl);
    await sleep(60);
    await waitFrames(4);
    const surfaceAfterRecover = firstPillEl.dataset.glassSurface ?? null;
    results.taintedUploadRecovery = {
        surfaceDuringFail,
        retryUploadsWhileFailed:
            secAfterWait.texUploads.region - secAfterFail.texUploads.region,
        surfaceAfterRecover,
        totalUploadsDuringFailAndRecover:
            secAfterFail.texUploads.region - secBefore.texUploads.region,
    };

    // F. Public LiquidGlassRegion Position-Only Changes & Bounded Image Cache Release
    log("[SHARED] F. Position-Only Region Changes & Image Cache Release...");
    root.render(<PositionAndCacheHarness initialBg={diagUrl} />);
    await waitFrames(3);
    await waitForCanvasReady(
        '[data-liquid-glass-region="true"] [data-liquid-glass-canvas]',
    );
    await waitFrames(4);
    const measurePosPill = (which: "first" | "second", glIndex: number) => {
        const el = document.querySelector<HTMLElement>(
            `[data-pos-pill="${which}"]`,
        )!;
        const regEl = el.closest<HTMLElement>(
            '[data-liquid-glass-region="true"]',
        )!;
        const regR = regEl.getBoundingClientRect();
        const r = el.getBoundingClientRect();
        const domX = +(r.left - regR.left).toFixed(2);
        const domY = +(r.top - regR.top).toFixed(2);
        const gl = counters.lastPillRect.region[glIndex] ?? [-1, -1, 0, 0];
        return {
            domX,
            domY,
            glX: +gl[0].toFixed(2),
            glY: +gl[1].toFixed(2),
            lagX: +Math.abs(domX - gl[0]).toFixed(2),
            lagY: +Math.abs(domY - gl[1]).toFixed(2),
            surface: el.dataset.glassSurface ?? null,
            key: el.dataset.pillKey ?? null,
        };
    };

    const pStart = measurePosPill("first", 0);
    const dBeforeHEnd = counters.draws.region;
    posCtrl!((s) => ({ ...s, hAlign: "end" }));
    await waitFrames(4);
    const pEnd = measurePosPill("first", 0);
    const drawsOnHEnd = counters.draws.region - dBeforeHEnd;

    const dBeforeHCenter = counters.draws.region;
    posCtrl!((s) => ({ ...s, hAlign: "center" }));
    await waitFrames(4);
    const pCenter = measurePosPill("first", 0);
    const drawsOnHCenter = counters.draws.region - dBeforeHCenter;

    const dBeforeVStart = counters.draws.region;
    posCtrl!((s) => ({ ...s, vAlign: "start" }));
    await waitFrames(4);
    const pVStart = measurePosPill("first", 0);
    const drawsOnVStart = counters.draws.region - dBeforeVStart;

    const dBeforeVEnd = counters.draws.region;
    posCtrl!((s) => ({ ...s, vAlign: "end" }));
    await waitFrames(4);
    const pVEnd = measurePosPill("first", 0);
    const drawsOnVEnd = counters.draws.region - dBeforeVEnd;

    // Gap change with 2 fixed-size pills (hAlign="start", gap 2 -> 10)
    posCtrl!((s) => ({
        ...s,
        hAlign: "start",
        vAlign: "center",
        showSecond: true,
        gap: 2,
    }));
    await waitFrames(4);
    const pGapBefore = measurePosPill("second", 1);
    const dBeforeGap = counters.draws.region;
    posCtrl!((s) => ({ ...s, gap: 10 }));
    await waitFrames(4);
    const pGapAfter = measurePosPill("second", 1);
    const drawsOnGap = counters.draws.region - dBeforeGap;

    // Same-size node replacement (different React key, exact same dimensions & position)
    posCtrl!((s) => ({ ...s, showSecond: false }));
    await waitFrames(4);
    const dBeforeSwap = counters.draws.region;
    posCtrl!((s) => ({ ...s, firstKey: "pill-b" }));
    await waitFrames(4);
    const pAfterSwap = measurePosPill("first", 0);
    const drawsOnSamePosSwap = counters.draws.region - dBeforeSwap;

    // Unrelated React re-render -> MUST perform 0 WebGL draws!
    const dBeforeUnrelated = counters.draws.region;
    posCtrl!((s) => ({ ...s, unrelatedNonce: s.unrelatedNonce + 1 }));
    await waitFrames(4);
    const drawsOnUnrelatedRerender = counters.draws.region - dBeforeUnrelated;

    results.regionPositionChanges = {
        hStart: pStart,
        hEnd: { ...pEnd, drawsDelta: drawsOnHEnd },
        hCenter: { ...pCenter, drawsDelta: drawsOnHCenter },
        vStart: { ...pVStart, drawsDelta: drawsOnVStart },
        vEnd: { ...pVEnd, drawsDelta: drawsOnVEnd },
        gapChange: {
            beforeDomX: pGapBefore.domX,
            afterDomX: pGapAfter.domX,
            afterGlX: pGapAfter.glX,
            lagX: pGapAfter.lagX,
            drawsDelta: drawsOnGap,
        },
        sameSizeSwap: { ...pAfterSwap, drawsDelta: drawsOnSamePosSwap },
        drawsOnUnrelatedRerender,
    };

    // Bounded image cache lifecycle: 20 distinct images -> retained <= 1, unmount -> retained === 0!
    let maxRetainedDuring20 = 0;
    for (let i = 0; i < 20; i++) {
        posCtrl!((s) => ({ ...s, bg: createSolidSwatchUrl(i) }));
        await sleep(15);
        await waitFrames(2);
        const cur = getRetainedGlassImageCount();
        if (cur > maxRetainedDuring20) maxRetainedDuring20 = cur;
    }
    const retainedBeforeUnmount = getRetainedGlassImageCount();
    posCtrl!((s) => ({ ...s, mounted: false }));
    await waitFrames(4);
    const retainedAfterUnmount = getRetainedGlassImageCount();
    results.imageCacheRelease = {
        distinctImagesSwitched: 20,
        maxRetainedDuringSwitches: maxRetainedDuring20,
        retainedBeforeUnmount,
        retainedAfterUnmount,
    };

    // G. Outside-Region <LiquidGlass> + Off-Screen Lazy Init
    log("[SHARED] G. Outside-Region Fallback & Off-Screen Lazy Init...");
    const jBefore = snapCounters();
    let outsideClicked = false;
    root.render(
        <Theme theme={neutralTheme} mode="light">
            <InternationalizationProvider
                locale="zh-CN"
                messages={{ "zh-CN": chinese }}
            >
                <LayerProvider>
                    <div
                        style={{
                            height: 400,
                            overflow: "auto",
                            position: "relative",
                        }}
                        data-scroll-box=""
                    >
                        <LiquidGlass data-outside-pill="true">
                            <Button
                                label="返回桌面"
                                variant="ghost"
                                size="sm"
                                onClick={() => {
                                    outsideClicked = true;
                                }}
                            />
                        </LiquidGlass>
                        <div style={{ height: 1400 }} />
                        <LiquidGlassRegion
                            backgroundSrc={diagUrl}
                            height={76}
                            width={480}
                        >
                            <LiquidGlass height={30} paddingInline={2}>
                                <Button
                                    label="离屏胶囊"
                                    variant="ghost"
                                    size="sm"
                                    onClick={() => {}}
                                />
                            </LiquidGlass>
                        </LiquidGlassRegion>
                    </div>
                </LayerProvider>
            </InternationalizationProvider>
        </Theme>,
    );
    await waitFrames(5);
    const jOffscreen = snapCounters();
    const outPill = document.querySelector<HTMLElement>(
        '[data-outside-pill="true"]',
    )!;
    outPill.querySelector("button")!.click();
    const scrollBox = document.querySelector<HTMLElement>("[data-scroll-box]")!;
    scrollBox.scrollTop = 1400;
    await sleep(80);
    await waitFrames(5);
    const jOnscreen = snapCounters();
    results.outsideAndOffscreen = {
        outsideHasLiquidGlassAttr: outPill.dataset.liquidGlass === "true",
        outsideSurfaceAttr: outPill.dataset.glassSurface ?? null,
        outsideButtonClicked: outsideClicked,
        contextsWhileOffscreen:
            jOffscreen.getContextCalls.region - jBefore.getContextCalls.region,
        drawsWhileOffscreen: jOffscreen.draws.region - jBefore.draws.region,
        contextsAfterScrollIntoView:
            jOnscreen.getContextSuccess.region -
            jOffscreen.getContextSuccess.region,
        drawsAfterScrollIntoView:
            jOnscreen.draws.region - jOffscreen.draws.region,
    };

    // H. Settings AppearanceSection: 6 WebP + Slider Cancel, Fast Revert, Rapid Multi-Commit & Rollback
    log("[SHARED] H. Settings 6 WebP & Full Slider Race/Cancel Suite...");
    const writes: number[] = [];
    let persistedVal = 35;
    let deferWrites = false;
    let nextWriteOk = true;
    const pendingSaves: Array<{
        val: number;
        resolve: (ok: boolean) => void;
    }> = [];
    const sBefore = snapCounters();
    root.render(
        <SettingsHarness
            initial={{
                appearance: "light",
                wallpaper: "forest",
                reduceMotion: false,
                glassIntensity: 35,
            }}
            onWrite={async (val) => {
                writes.push(val);
                if (deferWrites) {
                    return new Promise<boolean>((resolve) => {
                        pendingSaves.push({
                            val,
                            resolve: (ok) => {
                                if (ok) {
                                    persistedVal = val;
                                    settingsCtrl!.setPrefs({
                                        appearance: "light",
                                        wallpaper: "forest",
                                        reduceMotion: false,
                                        glassIntensity: val,
                                    });
                                }
                                resolve(ok);
                            },
                        });
                    });
                }
                if (nextWriteOk) {
                    persistedVal = val;
                    settingsCtrl!.setPrefs({
                        appearance: "light",
                        wallpaper: "forest",
                        reduceMotion: false,
                        glassIntensity: val,
                    });
                }
                return nextWriteOk;
            }}
        />,
    );
    const setCvs = await waitForCanvasReady(
        '[data-glass-preview="true"] [data-liquid-glass-canvas]',
    );
    await waitFrames(5);

    const pxSet = readCanvasPixels(setCvs!)!;
    const midAlpha =
        pxSet.data[
            (Math.floor(pxSet.h * 0.5) * pxSet.w + Math.floor(pxSet.w * 0.5)) *
                4 +
                3
        ];
    const sAfterFirst = snapCounters();
    const previewPillsActive = document.querySelectorAll(
        '[data-glass-preview="true"] [data-liquid-glass="true"][data-glass-surface="webgl"]',
    ).length;

    const thumbUploadChecks: Record<string, number> = {};
    for (const [wp, app] of [
        ["coast", "light"],
        ["coast", "dark"],
        ["dusk", "light"],
        ["dusk", "dark"],
        ["forest", "dark"],
        ["forest", "light"],
    ] as Array<[Wallpaper, "light" | "dark"]>) {
        const u0 = snapCounters().texUploads.region;
        settingsCtrl!.setPrefs({
            appearance: app,
            wallpaper: wp,
            reduceMotion: false,
            glassIntensity: 35,
        });
        await sleep(60);
        await waitFrames(4);
        thumbUploadChecks[`${wp}-${app}`] =
            snapCounters().texUploads.region - u0;
    }

    await waitFrames(4);
    const sIdle0 = snapCounters().draws.region;
    await sleep(2050);
    const sIdleDraws = snapCounters().draws.region - sIdle0;

    const getSlider = () =>
        document.querySelector<HTMLElement>('[role="slider"]')!;
    const getControl = () =>
        (getSlider().closest(".astryx-slider-control") as HTMLElement) ||
        getSlider().parentElement!.parentElement!;
    const getValLabel = () =>
        document.querySelector("[data-glass-intensity-value]")?.textContent ??
        "";
    const resetSettingsTo = async (v: number) => {
        deferWrites = false;
        nextWriteOk = true;
        pendingSaves.length = 0;
        writes.length = 0;
        persistedVal = v;
        settingsCtrl!.setPrefs({
            appearance: "light",
            wallpaper: "forest",
            reduceMotion: false,
            glassIntensity: v,
        });
        await waitFrames(3);
    };

    const ctrlEl = getControl();
    const rect = ctrlEl.getBoundingClientRect();

    // H1: Track pointercancel -> 0 writes
    await resetSettingsTo(35);
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 21,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect.left + rect.width * 0.85,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(2);
    const draftDuringTrackDrag = getValLabel();
    ctrlEl.dispatchEvent(
        new PointerEvent("pointercancel", {
            bubbles: true,
            pointerId: 21,
            pointerType: "mouse",
            clientX: rect.left + rect.width * 0.85,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(3);
    const trackCancel = {
        draftDuringDrag: draftDuringTrackDrag,
        draftAfterCancel: getValLabel(),
        writes: [...writes],
    };

    // H2: Thumb pointercancel -> 0 writes
    await resetSettingsTo(35);
    const thumbEl = getSlider();
    const tRect = thumbEl.getBoundingClientRect();
    thumbEl.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 22,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: tRect.left + tRect.width / 2,
            clientY: tRect.top + tRect.height / 2,
        }),
    );
    await waitFrames(2);
    window.dispatchEvent(
        new PointerEvent("pointermove", {
            bubbles: true,
            pointerId: 22,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect.left + rect.width * 0.78,
            clientY: tRect.top + tRect.height / 2,
        }),
    );
    await waitFrames(2);
    const draftDuringThumbDrag = getValLabel();
    window.dispatchEvent(
        new PointerEvent("pointercancel", {
            bubbles: true,
            pointerId: 22,
            pointerType: "mouse",
            clientX: rect.left + rect.width * 0.78,
            clientY: tRect.top + tRect.height / 2,
        }),
    );
    await waitFrames(3);
    const thumbCancel = {
        draftDuringDrag: draftDuringThumbDrag,
        draftAfterCancel: getValLabel(),
        writes: [...writes],
    };

    // H3: Escape & Blur cancel -> 0 writes
    await resetSettingsTo(35);
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 23,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect.left + rect.width * 0.7,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(2);
    window.dispatchEvent(
        new KeyboardEvent("keydown", { key: "Escape", bubbles: true }),
    );
    await waitFrames(2);
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            pointerId: 23,
            pointerType: "mouse",
            button: 0,
            clientX: rect.left + rect.width * 0.7,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(3);
    const escapeCancel = {
        draftAfterEscape: getValLabel(),
        writes: [...writes],
    };

    await resetSettingsTo(35);
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 24,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect.left + rect.width * 0.65,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(2);
    window.dispatchEvent(new Event("blur"));
    await waitFrames(2);
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            pointerId: 24,
            pointerType: "mouse",
            button: 0,
            clientX: rect.left + rect.width * 0.65,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(3);
    const blurCancel = { draftAfterBlur: getValLabel(), writes: [...writes] };

    // H4: Normal drag commit & keyboard commit & single fail rollback
    await resetSettingsTo(35);
    const uBeforeScrub = snapCounters().texUploads.region;
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 25,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect.left + rect.width * 0.8,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(2);
    const writesDuringDrag = writes.length;
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            pointerId: 25,
            pointerType: "mouse",
            button: 0,
            clientX: rect.left + rect.width * 0.8,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(3);
    const normalCommit = {
        writesDuringDrag,
        writes: [...writes],
        scrubTexUploads: snapCounters().texUploads.region - uBeforeScrub,
    };

    await resetSettingsTo(35);
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(3);
    const keyboardCommit = { writes: [...writes] };

    await resetSettingsTo(35);
    nextWriteOk = false;
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 26,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect.left + rect.width * 0.15,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(2);
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            pointerId: 26,
            pointerType: "mouse",
            button: 0,
            clientX: rect.left + rect.width * 0.15,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(4);
    const failRollback = {
        writes: [...writes],
        draftAfterFailure: getValLabel(),
    };

    // H5: Fast revert 35 -> 36 -> 35 while save(36) is still pending!
    await resetSettingsTo(35);
    deferWrites = true;
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(2);
    // Before 36 resolves, user immediately reverts back to 35!
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowLeft", bubbles: true }),
    );
    await waitFrames(2);
    // Resolve 36 (ok) -> MUST trigger queued save(35) instead of staying at 36!
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    const draftAfterFirstResolves = getValLabel();
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    const revert35_36_35 = {
        writes: [...writes],
        persistedVal,
        draftAfterFirstResolves,
        finalDraft: getValLabel(),
    };

    // H6: Fast revert 35 -> 100 -> 35 while save(100) is pending!
    await resetSettingsTo(35);
    deferWrites = true;
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "End", bubbles: true }),
    );
    await waitFrames(2);
    // Click 恢复默认 (35) while 100 is still saving!
    const resetBtn = Array.from(
        document.querySelectorAll<HTMLButtonElement>("button"),
    ).find((b) => b.textContent?.includes("恢复默认"))!;
    resetBtn.click();
    await waitFrames(2);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    const revert35_100_35 = {
        writes: [...writes],
        persistedVal,
        finalDraft: getValLabel(),
    };

    // H7: Rapid continuous commits (35 -> 36 -> 37 -> 100) while 36 is pending -> coalesces to [36, 100]
    await resetSettingsTo(35);
    deferWrites = true;
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(1);
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(1);
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "End", bubbles: true }),
    );
    await waitFrames(2);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    const rapidCoalesce = {
        writes: [...writes],
        persistedVal,
        finalDraft: getValLabel(),
    };

    // H8: First save fails, queued newer save succeeds -> final persisted is newer value (100)!
    await resetSettingsTo(35);
    deferWrites = true;
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(1);
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "End", bubbles: true }),
    );
    await waitFrames(2);
    pendingSaves.shift()?.resolve(false);
    await waitFrames(3);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    const failThenQueuedOk = {
        writes: [...writes],
        persistedVal,
        finalDraft: getValLabel(),
    };

    // H9: First save succeeds (36), queued newer save (100) fails -> rolls back cleanly to 36!
    await resetSettingsTo(35);
    deferWrites = true;
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(1);
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "End", bubbles: true }),
    );
    await waitFrames(2);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    pendingSaves.shift()?.resolve(false);
    await waitFrames(3);
    const okThenQueuedFail = {
        writes: [...writes],
        persistedVal,
        finalDraft: getValLabel(),
    };

    // H10: Unmount mid-drag -> 0 writes & retained image count drops to 0!
    await resetSettingsTo(35);
    ctrlEl.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 29,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect.left + rect.width * 0.2,
            clientY: rect.top + rect.height / 2,
        }),
    );
    await waitFrames(2);
    settingsCtrl!.setMounted(false);
    await waitFrames(4);
    const unmountCancel = {
        writes: [...writes],
        retainedImagesAfterSettingsUnmount: getRetainedGlassImageCount(),
    };

    // H11: Committed 35 -> 36 (pending) -> 35 (committed) -> IMMEDIATE page switch (unmount)
    //      -> wait for saves -> return (remount) -> MUST emit [36, 35], persist 35, show "35（默认）"!
    settingsCtrl!.setMounted(true);
    await waitFrames(4);
    await resetSettingsTo(35);
    deferWrites = true;
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(2);
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowLeft", bubbles: true }),
    );
    // Switch section immediately before save(36) settles!
    settingsCtrl!.setMounted(false);
    await waitFrames(2);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    const pendingAfterFirstOnUnmount = pendingSaves.length;
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    // Return to Appearance section
    settingsCtrl!.setMounted(true);
    await waitFrames(4);
    const revert35_36_35_unmount = {
        writes: [...writes],
        pendingAfterFirstOnUnmount,
        persistedVal,
        labelAfterReturn: getValLabel(),
    };

    // H12: Pointer release commit (35 -> 36 [pending] -> pointer drag + pointerup to ~80)
    //      followed IMMEDIATELY (same tick!) by page switch (unmount) -> MUST flush both!
    await resetSettingsTo(35);
    deferWrites = true;
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(2);
    const ctrlEl12 = getControl();
    const rect12 = ctrlEl12.getBoundingClientRect();
    ctrlEl12.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 30,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect12.left + rect12.width * 0.8,
            clientY: rect12.top + rect12.height / 2,
        }),
    );
    await waitFrames(2);
    ctrlEl12.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            pointerId: 30,
            pointerType: "mouse",
            button: 0,
            clientX: rect12.left + rect12.width * 0.8,
            clientY: rect12.top + rect12.height / 2,
        }),
    );
    // Unmount in the very same synchronous tick after pointerup (before microtask runs)!
    flushSync(() => {
        settingsCtrl!.setMounted(false);
    });
    await waitFrames(2);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    const pendingAfterFirstPointerUnmount = pendingSaves.length;
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    settingsCtrl!.setMounted(true);
    await waitFrames(4);
    const pointerCommitThenUnmount = {
        writes: [...writes],
        pendingAfterFirstPointerUnmount,
        persistedVal,
        labelAfterReturn: getValLabel(),
    };

    // H13: Unfinished drag WHILE save(36) is pending -> immediate unmount -> MUST NOT write drag value!
    await resetSettingsTo(35);
    deferWrites = true;
    getSlider().focus();
    getSlider().dispatchEvent(
        new KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true }),
    );
    await waitFrames(2);
    const ctrlEl13 = getControl();
    const rect13 = ctrlEl13.getBoundingClientRect();
    ctrlEl13.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            pointerId: 31,
            pointerType: "mouse",
            button: 0,
            buttons: 1,
            clientX: rect13.left + rect13.width * 0.85,
            clientY: rect13.top + rect13.height / 2,
        }),
    );
    await waitFrames(2);
    settingsCtrl!.setMounted(false);
    await waitFrames(2);
    pendingSaves.shift()?.resolve(true);
    await waitFrames(3);
    const unfinishedDragDuringPendingUnmount = {
        writes: [...writes],
        remainingPending: pendingSaves.length,
        persistedVal,
        retainedImagesAfterSettingsUnmount: getRetainedGlassImageCount(),
    };

    fixes.fix5_sliderCancelAndCommit = {
        trackCancel,
        thumbCancel,
        escapeCancel,
        blurCancel,
        normalCommit,
        keyboardCommit,
        failRollback,
        revert35_36_35,
        revert35_100_35,
        rapidCoalesce,
        failThenQueuedOk,
        okThenQueuedFail,
        unmountCancel,
        revert35_36_35_unmount,
        pointerCommitThenUnmount,
        unfinishedDragDuringPendingUnmount,
    };

    results.settingsPreview = {
        contextsCreated:
            sAfterFirst.getContextSuccess.region -
            sBefore.getContextSuccess.region,
        programsCreated:
            sAfterFirst.programsCreated.region - sBefore.programsCreated.region,
        previewPillsActive,
        midBlankGapAlpha: midAlpha,
        thumbUploadChecks,
        idle2sDraws: sIdleDraws,
    };
    results.fixes = fixes;

    preserveRegionDrawingBuffer = false;
    root.unmount();
    window.__sharedGlassResult = results;
    log("RESULT_JSON:" + JSON.stringify(results));
}

runSuite().catch((err) => {
    const msg = err instanceof Error ? err.stack || err.message : String(err);
    window.__sharedGlassError = msg;
    log("FATAL:" + msg);
});
