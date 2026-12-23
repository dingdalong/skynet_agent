import React, { useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { LayerProvider, Theme } from "@astryxdesign/core";
import { InternationalizationProvider } from "@astryxdesign/core/i18n";
import chinese from "@astryxdesign/core/locales/zh-CN.generated.js";
import { neutralTheme } from "@astryxdesign/theme-neutral/built";
import "@astryxdesign/core/reset.css";
import "@astryxdesign/core/astryx.css";
import "@astryxdesign/theme-neutral/theme.css";
import "../../../packages/tokens/theme.css";
import type {
    AppSummary,
    HostSnapshot,
    Json,
    LayoutTier,
    WorkspaceCommandName,
} from "@skynet/contracts";
import { Launchers } from "../../../packages/workspace/src/Launchers";
import { previewPlacement } from "../../../packages/workspace/src/launcherLayout";

declare global {
    interface Window {
        __verifyDockResult?: unknown;
        __verifyDockError?: string;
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

// =========================================================================
// Instrument WebGL canvas reallocations, draw CPU, & same-frame u_pillRect
// =========================================================================
const glState = {
    drawCount: 0,
    reallocCount: 0,
    pillX: 0,
    pillY: 0,
    pillW: 0,
    pillH: 0,
    capturing: false,
    maxWidthLagPt: 0,
    maxHeightBouncePt: 0,
    baseHeightPt: 92,
    drawEvents: [] as Array<{
        drawTs: number;
        domW: number;
        glW: number;
        cpuMs: number;
    }>,
};

let activeDockGl: WebGLRenderingContext | null = null;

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
        if (this.hasAttribute("data-dock-liquid-glass") && prev !== v) {
            glState.reallocCount += 1;
        }
        origWDesc.set!.call(this, v);
    },
});

const locNames = new WeakMap<WebGLUniformLocation, string>();
const origGetUniform = WebGLRenderingContext.prototype.getUniformLocation;
WebGLRenderingContext.prototype.getUniformLocation = function (prog, name) {
    const loc = origGetUniform.call(this, prog, name);
    if (loc) locNames.set(loc, name);
    return loc;
};

const origUniform4f = WebGLRenderingContext.prototype.uniform4f;
WebGLRenderingContext.prototype.uniform4f = function (loc, x, y, z, w) {
    const cvs = this.canvas as HTMLCanvasElement | null;
    if (
        cvs &&
        cvs.hasAttribute("data-dock-liquid-glass") &&
        loc &&
        locNames.get(loc) === "u_pillRect"
    ) {
        glState.pillX = x;
        glState.pillY = y;
        glState.pillW = z;
        glState.pillH = w;
    }
    return origUniform4f.call(this, loc, x, y, z, w);
};

const origDraw = WebGLRenderingContext.prototype.drawArrays;
WebGLRenderingContext.prototype.drawArrays = function (mode, first, count) {
    const cvs = this.canvas as HTMLCanvasElement | null;
    const isDock = Boolean(cvs && cvs.hasAttribute("data-dock-liquid-glass"));
    const t0 = isDock ? performance.now() : 0;
    const ret = origDraw.call(this, mode, first, count);
    if (isDock) {
        const cpuMs = performance.now() - t0;
        activeDockGl = this;
        glState.drawCount += 1;
        if (glState.capturing) {
            const dock = document.querySelector<HTMLElement>(
                '[data-drop-area="dock"]',
            );
            if (dock) {
                const dr = dock.getBoundingClientRect();
                if (dr.width > 0) {
                    glState.maxWidthLagPt = Math.max(
                        glState.maxWidthLagPt,
                        Math.abs(glState.pillW - dr.width),
                    );
                    glState.maxHeightBouncePt = Math.max(
                        glState.maxHeightBouncePt,
                        Math.abs(glState.pillH - glState.baseHeightPt),
                    );
                    glState.drawEvents.push({
                        drawTs: t0,
                        domW: dr.width,
                        glW: glState.pillW,
                        cpuMs,
                    });
                }
            }
        }
    }
    return ret;
};

// =========================================================================
// Formal <Launchers /> harness
// =========================================================================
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

const APPS: AppSummary[] = [
    makeApp("agent", "Agent", true),
    makeApp("app-center", "应用中心"),
    makeApp("settings", "设置"),
    makeApp("notes", "笔记"),
    makeApp("files", "文件"),
    makeApp("calendar", "日历"),
    makeApp("mail", "邮件"),
    makeApp("music", "音乐"),
    makeApp("photos", "照片"),
];

function makeSnapshot(
    dock: string[],
    desktop: string[],
    reduceMotion = false,
): HostSnapshot {
    return {
        revision: 1,
        user: {
            userId: "u1",
            username: "tester",
            url: "http://127.0.0.1:18787",
        },
        apps: APPS,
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
                wide: { dock, desktop },
                narrow: { dock, desktop },
            },
        },
        preferences: {
            appearance: "dark",
            wallpaper: "forest",
            reduceMotion,
        },
    } as unknown as HostSnapshot;
}

let setSnapExternal: ((s: HostSnapshot) => void) | null = null;
let setTierExternal: ((t: LayoutTier) => void) | null = null;
let setContainerWidthExternal: ((w: number | null) => void) | null = null;
let executeHook:
    | ((
          name: WorkspaceCommandName,
          input?: Record<string, Json>,
      ) => Promise<boolean>)
    | null = null;
let commandLog: Array<{ name: string; input?: Record<string, Json> }> = [];

function VerifyApp() {
    const [snap, setSnap] = useState<HostSnapshot>(() =>
        makeSnapshot(["agent", "app-center", "settings"], ["notes"]),
    );
    const [tier, setTier] = useState<LayoutTier>("wide");
    const [containerWidth, setContainerWidth] = useState<number | null>(null);

    useEffect(() => {
        setSnapExternal = setSnap;
        setTierExternal = setTier;
        setContainerWidthExternal = setContainerWidth;
    }, []);

    const execute = async (
        name: WorkspaceCommandName,
        input?: Record<string, Json>,
    ): Promise<boolean> => {
        commandLog.push({ name, input });
        if (executeHook) return executeHook(name, input);
        if ((name === "dock" || name === "undock") && input) {
            const appId = String(input.appId);
            const beforeAppId = String(input.beforeAppId ?? "");
            const targetTier = (input.tier as LayoutTier) || tier;
            setSnap((prev) => {
                const nextTierLayout = previewPlacement(
                    prev.workspace.layouts[targetTier],
                    appId,
                    {
                        area: name === "dock" ? "dock" : "desktop",
                        before: beforeAppId,
                    },
                    targetTier === "wide" ? 8 : 4,
                );
                return {
                    ...prev,
                    workspace: {
                        ...prev.workspace,
                        layouts: {
                            ...prev.workspace.layouts,
                            [targetTier]: nextTierLayout,
                        },
                    },
                };
            });
        }
        return true;
    };

    return (
        <InternationalizationProvider
            locale="zh-CN"
            messages={{ "zh-CN": chinese }}
        >
            <Theme theme={neutralTheme} mode="dark">
                <LayerProvider>
                    <div
                        style={{
                            width: `${containerWidth ?? (tier === "wide" ? 1280 : 430)}px`,
                            height: "800px",
                            position: "relative",
                            overflow: "hidden",
                        }}
                    >
                        <Launchers
                            snapshot={snap}
                            execute={execute}
                            layoutTier={tier}
                        />
                    </div>
                </LayerProvider>
            </Theme>
        </InternationalizationProvider>
    );
}

const wait = (ms: number) => new Promise((r) => setTimeout(r, ms));
const nextFrame = () =>
    new Promise<number>((r) => requestAnimationFrame((ts) => r(ts)));

type FrameSample = {
    tMs: number;
    tFromStartMs: number;
    absTs: number;
    rafWorkMs: number;
    dockW: number;
    dockLeft: number;
    dockRight: number;
    preCallbackGlW: number;
    sameFrameGlW: number | null;
    glW: number;
    maxOverlapPt: number;
    maxOverflowPt: number;
    icons: Record<
        string,
        { cx: number; left: number; right: number; w: number }
    >;
};

type MotionTimingMeta = {
    preInputWaitMs: number;
    firstInputAtMs: number;
    lastEffectiveInputAtMs: number;
};

type TickMark = {
    firstInput: (effective?: boolean) => void;
    effectiveInput: () => void;
};

type MotionSampleResult = FrameSample[] & {
    timing: MotionTimingMeta;
    drawEvents?: Array<{
        drawTs: number;
        domW: number;
        glW: number;
        cpuMs: number;
    }>;
};

function inspectDock(
    dockEl: HTMLElement,
    excludeIds: Set<string>,
): Omit<
    FrameSample,
    | "tMs"
    | "tFromStartMs"
    | "absTs"
    | "rafWorkMs"
    | "preCallbackGlW"
    | "sameFrameGlW"
    | "glW"
> {
    const dr = dockEl.getBoundingClientRect();
    const icons: Record<
        string,
        { cx: number; left: number; right: number; w: number }
    > = {};
    const visibleRects: Array<{ id: string; left: number; right: number }> = [];
    for (const slot of dockEl.querySelectorAll<HTMLElement>(
        "[data-launcher]",
    )) {
        const id = slot.dataset.launcher!;
        const btn = slot.querySelector<HTMLElement>("[data-launcher-button]");
        if (!btn) continue;
        const inner = slot.firstElementChild as HTMLElement | null;
        if (inner && getComputedStyle(inner).visibility === "hidden") continue;
        const r = btn.getBoundingClientRect();
        const op = parseFloat(getComputedStyle(btn).opacity);
        if (r.width <= 0.2 || op <= 0.01) continue;
        icons[id] = {
            cx: +(r.left + r.width * 0.5).toFixed(2),
            left: +r.left.toFixed(2),
            right: +r.right.toFixed(2),
            w: +r.width.toFixed(2),
        };
        if (!excludeIds.has(id)) {
            visibleRects.push({ id, left: r.left, right: r.right });
        }
    }
    visibleRects.sort((a, b) => a.left - b.left);
    let maxOverlapPt = 0;
    let maxOverflowPt = 0;
    for (let i = 0; i < visibleRects.length; i += 1) {
        maxOverflowPt = Math.max(
            maxOverflowPt,
            dr.left - visibleRects[i].left,
            visibleRects[i].right - dr.right,
        );
        if (i > 0) {
            maxOverlapPt = Math.max(
                maxOverlapPt,
                visibleRects[i - 1].right - visibleRects[i].left,
            );
        }
    }
    return {
        dockW: +dr.width.toFixed(2),
        dockLeft: +dr.left.toFixed(2),
        dockRight: +dr.right.toFixed(2),
        maxOverlapPt: +Math.max(0, maxOverlapPt).toFixed(3),
        maxOverflowPt: +Math.max(0, maxOverflowPt).toFixed(3),
        icons,
    };
}

function attachTransitionCounter(dockEl: HTMLElement) {
    let starts = 0;
    let cancels = 0;
    let ends = 0;
    let waapiWidthStarts = 0;
    const origAnimate = Element.prototype.animate;
    Element.prototype.animate = function patchedAnimate(
        this: Element,
        keyframes: Keyframe[] | PropertyIndexedKeyframes | null,
        options?: number | KeyframeAnimationOptions,
    ) {
        if (
            dockEl.contains(this) &&
            (this === dockEl || this.hasAttribute("data-dock-slot"))
        ) {
            const hasWidth = Array.isArray(keyframes)
                ? keyframes.some((k) => k && "width" in k)
                : Boolean(keyframes && "width" in keyframes);
            if (hasWidth) waapiWidthStarts += 1;
        }
        return origAnimate.call(this, keyframes, options);
    };
    const isTarget = (ev: TransitionEvent) =>
        ev.propertyName === "width" && ev.target === dockEl;
    const onRun = (ev: TransitionEvent) => {
        if (isTarget(ev)) starts += 1;
    };
    const onCancel = (ev: TransitionEvent) => {
        if (isTarget(ev)) cancels += 1;
    };
    const onEnd = (ev: TransitionEvent) => {
        if (isTarget(ev)) ends += 1;
    };
    dockEl.addEventListener("transitionrun", onRun);
    dockEl.addEventListener("transitioncancel", onCancel);
    dockEl.addEventListener("transitionend", onEnd);
    return {
        read: () => ({
            starts,
            cancels,
            ends,
            waapiWidthStarts,
            totalWidthDrivers: starts + waapiWidthStarts,
        }),
        detach: () => {
            Element.prototype.animate = origAnimate;
            dockEl.removeEventListener("transitionrun", onRun);
            dockEl.removeEventListener("transitioncancel", onCancel);
            dockEl.removeEventListener("transitionend", onEnd);
        },
    };
}

async function sampleMotion(
    dockEl: HTMLElement,
    durationMs: number,
    onTick: (tMs: number, mark: TickMark) => void,
    excludeIds = new Set<string>(),
    options: { inputAtStart?: boolean } = {},
): Promise<MotionSampleResult> {
    const samples = [] as unknown as MotionSampleResult;
    glState.drawEvents = [];
    const testStartTs = performance.now();
    let firstInputTs: number | null = options.inputAtStart ? testStartTs : null;
    let lastEffectiveInputTs: number | null = options.inputAtStart
        ? testStartTs
        : null;
    let currentFrameTs = testStartTs;
    const mark: TickMark = {
        firstInput(effective = true) {
            if (firstInputTs === null) firstInputTs = currentFrameTs;
            if (effective) lastEffectiveInputTs = currentFrameTs;
        },
        effectiveInput() {
            if (firstInputTs === null) firstInputTs = currentFrameTs;
            lastEffectiveInputTs = currentFrameTs;
        },
    };
    await new Promise<void>((resolve) => {
        const step = () => {
            const absTs = performance.now();
            currentFrameTs = absTs;
            const tBeforeTick =
                firstInputTs !== null ? absTs - firstInputTs : 0;
            onTick(tBeforeTick, mark);
            const originTs = firstInputTs ?? testStartTs;
            const tFromInput = Math.max(0, absTs - originTs);
            const tFromStart = Math.max(0, absTs - testStartTs);
            const info = inspectDock(dockEl, excludeIds);
            const rafWorkMs = performance.now() - absTs;
            samples.push({
                tMs: +tFromInput.toFixed(2),
                tFromStartMs: +tFromStart.toFixed(2),
                absTs,
                rafWorkMs: +rafWorkMs.toFixed(3),
                ...info,
                preCallbackGlW: +glState.pillW.toFixed(2),
                sameFrameGlW: null,
                glW: +glState.pillW.toFixed(2),
            });
            if (tFromInput < durationMs) requestAnimationFrame(step);
            else resolve();
        };
        requestAnimationFrame(step);
    });
    const resolvedFirst = firstInputTs ?? testStartTs;
    const resolvedLast = lastEffectiveInputTs ?? resolvedFirst;
    samples.timing = {
        preInputWaitMs: +Math.max(0, resolvedFirst - testStartTs).toFixed(1),
        firstInputAtMs: +Math.max(0, resolvedFirst - testStartTs).toFixed(1),
        lastEffectiveInputAtMs: +Math.max(
            0,
            resolvedLast - testStartTs,
        ).toFixed(1),
    };
    const draws = [...glState.drawEvents];
    samples.drawEvents = draws;
    for (const d of draws) {
        let bestIdx = -1;
        let bestDt = 4.6;
        for (let i = 0; i < samples.length; i += 1) {
            const dt = d.drawTs - samples[i].absTs;
            if (dt >= -1.5 && dt <= 4.5 && Math.abs(dt) < bestDt) {
                bestDt = Math.abs(dt);
                bestIdx = i;
            }
        }
        if (bestIdx >= 0 && samples[bestIdx].sameFrameGlW === null) {
            samples[bestIdx].sameFrameGlW = +d.glW.toFixed(2);
            samples[bestIdx].glW = +d.glW.toFixed(2);
        }
    }
    return samples;
}

function summarizeWindow(samples: MotionSampleResult, persistentIds: string[]) {
    let maxSingleFrameWidthJumpPt = 0;
    for (let i = 1; i < samples.length; i += 1) {
        maxSingleFrameWidthJumpPt = Math.max(
            maxSingleFrameWidthJumpPt,
            Math.abs(samples[i].dockW - samples[i - 1].dockW),
        );
    }
    let maxIconStepPt = 0;
    const perIconMaxStepPt: Record<string, number> = {};
    for (const id of persistentIds) {
        let prevCx: number | null = null;
        let maxIdStep = 0;
        for (const s of samples) {
            const ic = s.icons[id];
            if (!ic) continue;
            if (prevCx !== null) {
                const step = Math.abs(ic.cx - prevCx);
                maxIdStep = Math.max(maxIdStep, step);
                maxIconStepPt = Math.max(maxIconStepPt, step);
            }
            prevCx = ic.cx;
        }
        perIconMaxStepPt[id] = +maxIdStep.toFixed(2);
    }
    const dts: number[] = [];
    for (let i = 1; i < samples.length; i += 1) {
        dts.push(samples[i].tMs - samples[i - 1].tMs);
    }
    const sortedDts = [...dts].sort((a, b) => a - b);
    const frameMeanMs = sortedDts.length
        ? +(sortedDts.reduce((a, b) => a + b, 0) / sortedDts.length).toFixed(2)
        : 0;
    const frameMedianMs = sortedDts.length
        ? +sortedDts[Math.floor(sortedDts.length * 0.5)].toFixed(2)
        : 0;
    const frameP95Ms = sortedDts.length
        ? +sortedDts[
              Math.min(
                  sortedDts.length - 1,
                  Math.floor(sortedDts.length * 0.95),
              )
          ].toFixed(2)
        : 0;
    const droppedFramesOver24ms = dts.filter((dt) => dt > 24).length;

    const works = samples.map((s) => s.rafWorkMs).sort((a, b) => a - b);
    const rafWorkMeanMs = works.length
        ? +(works.reduce((a, b) => a + b, 0) / works.length).toFixed(3)
        : 0;
    const rafWorkP95Ms = works.length
        ? +works[
              Math.min(works.length - 1, Math.floor(works.length * 0.95))
          ].toFixed(3)
        : 0;

    const draws = samples.drawEvents ?? [];
    const drawCpus = draws.map((d) => d.cpuMs).sort((a, b) => a - b);
    const glDrawCpuMeanMs = drawCpus.length
        ? +(drawCpus.reduce((a, b) => a + b, 0) / drawCpus.length).toFixed(3)
        : 0;
    const glDrawCpuP95Ms = drawCpus.length
        ? +drawCpus[
              Math.min(drawCpus.length - 1, Math.floor(drawCpus.length * 0.95))
          ].toFixed(3)
        : 0;

    let maxPreCallbackGlDiffPt = 0;
    let maxSameFrameGlDiffPt = 0;
    let sameFrameDrawCount = 0;
    for (const s of samples) {
        maxPreCallbackGlDiffPt = Math.max(
            maxPreCallbackGlDiffPt,
            Math.abs(s.dockW - s.preCallbackGlW),
        );
        if (s.sameFrameGlW !== null) {
            sameFrameDrawCount += 1;
            maxSameFrameGlDiffPt = Math.max(
                maxSameFrameGlDiffPt,
                Math.abs(s.dockW - s.sameFrameGlW),
            );
        }
    }

    return {
        finalWidthPt: samples[samples.length - 1]?.dockW ?? 0,
        maxSingleFrameWidthJumpPt: +maxSingleFrameWidthJumpPt.toFixed(2),
        maxIconStepPt: +maxIconStepPt.toFixed(2),
        perIconMaxStepPt,
        maxOverlapPt: +Math.max(
            0,
            ...samples.map((s) => s.maxOverlapPt),
        ).toFixed(3),
        maxOverflowPt: +Math.max(
            0,
            ...samples.map((s) => s.maxOverflowPt),
        ).toFixed(3),
        frameMeanMs,
        frameMedianMs,
        frameP95Ms,
        droppedFramesOver24ms,
        rafWorkMeanMs,
        rafWorkP95Ms,
        glDrawCount: draws.length,
        glDrawCpuMeanMs,
        glDrawCpuP95Ms,
        sameFrameDrawCount,
        maxPreCallbackGlDiffPt: +maxPreCallbackGlDiffPt.toFixed(2),
        maxSameFrameGlDiffPt: +maxSameFrameGlDiffPt.toFixed(3),
    };
}

function analyzeExpandCurve(
    samples: MotionSampleResult,
    startW: number,
    targetW: number,
    fixedIconIds: string[],
) {
    const delta = targetW - startW;
    const dir = Math.sign(delta);
    const thresh98 = Math.abs(delta) * 0.98;
    const timing = samples.timing ?? {
        preInputWaitMs: 0,
        firstInputAtMs: 0,
        lastEffectiveInputAtMs: 0,
    };

    let onsetAtMs: number | null = null;
    let t98AtMs: number | null = null;
    let settleAtMs: number | null = null;
    let wrongWayFramesAfterOnset = 0;

    for (let i = 0; i < samples.length; i += 1) {
        const progressed = (samples[i].dockW - startW) * dir;
        if (onsetAtMs === null && progressed >= 0.5)
            onsetAtMs = samples[i].tFromStartMs;
        if (t98AtMs === null && progressed >= thresh98)
            t98AtMs = samples[i].tFromStartMs;
        if (
            settleAtMs === null &&
            Math.abs(samples[i].dockW - targetW) <= 0.35
        ) {
            settleAtMs = samples[i].tFromStartMs;
        }
        if (i > 0) {
            const step = samples[i].dockW - samples[i - 1].dockW;
            if (onsetAtMs !== null && t98AtMs === null && step * dir < -0.5) {
                wrongWayFramesAfterOnset += 1;
            }
        }
    }

    const win = summarizeWindow(samples, fixedIconIds);
    return {
        preInputWaitMs: timing.preInputWaitMs,
        firstInputAtMs: timing.firstInputAtMs,
        lastEffectiveInputAtMs: timing.lastEffectiveInputAtMs,
        onsetAtMs: onsetAtMs !== null ? +onsetAtMs.toFixed(1) : null,
        t98AtMs: t98AtMs !== null ? +t98AtMs.toFixed(1) : null,
        settleAtMs: settleAtMs !== null ? +settleAtMs.toFixed(1) : null,
        onsetMs:
            onsetAtMs !== null
                ? +(onsetAtMs - timing.firstInputAtMs).toFixed(1)
                : null,
        onsetFromLastInputMs:
            onsetAtMs !== null
                ? +(onsetAtMs - timing.lastEffectiveInputAtMs).toFixed(1)
                : null,
        t98FromInputMs:
            t98AtMs !== null
                ? +(t98AtMs - timing.firstInputAtMs).toFixed(1)
                : null,
        t98FromLastInputMs:
            t98AtMs !== null
                ? +(t98AtMs - timing.lastEffectiveInputAtMs).toFixed(1)
                : null,
        t98FromOnsetMs:
            onsetAtMs !== null && t98AtMs !== null
                ? +(t98AtMs - onsetAtMs).toFixed(1)
                : null,
        settleMs:
            settleAtMs !== null
                ? +(settleAtMs - timing.firstInputAtMs).toFixed(1)
                : null,
        intermediateFrames: samples.filter(
            (s) =>
                (s.dockW - startW) * dir > 3 && (targetW - s.dockW) * dir > 3,
        ).length,
        wrongWayFramesAfterOnset,
        ...win,
    };
}

let nextPid = 100;

async function startDesktopDrag(rootEl: HTMLElement, appId: string) {
    const btn = document.querySelector<HTMLElement>(
        `[data-drop-area="desktop"] [data-launcher="${appId}"] [data-launcher-button]`,
    );
    if (!btn) throw new Error(`Desktop button not found for ${appId}`);
    const r = btn.getBoundingClientRect();
    const sx = r.left + r.width * 0.5;
    const sy = r.top + r.height * 0.5;
    const pid = ++nextPid;
    btn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pid,
            isPrimary: true,
            button: 0,
            clientX: sx,
            clientY: sy,
        }),
    );
    rootEl.dispatchEvent(
        new PointerEvent("pointermove", {
            bubbles: true,
            cancelable: true,
            pointerId: pid,
            isPrimary: true,
            button: 0,
            buttons: 1,
            clientX: sx,
            clientY: sy + 18,
        }),
    );
    await nextFrame();
    return { pid, sx, sy };
}

function movePointer(rootEl: HTMLElement, pid: number, x: number, y: number) {
    rootEl.dispatchEvent(
        new PointerEvent("pointermove", {
            bubbles: true,
            cancelable: true,
            pointerId: pid,
            isPrimary: true,
            button: 0,
            buttons: 1,
            clientX: x,
            clientY: y,
        }),
    );
}

async function cancelDragEscape(rootEl: HTMLElement, pid: number) {
    document.body.dispatchEvent(
        new KeyboardEvent("keydown", {
            key: "Escape",
            bubbles: true,
            cancelable: true,
        }),
    );
    rootEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pid,
            isPrimary: true,
            button: 0,
            clientX: 100,
            clientY: 100,
        }),
    );
    await wait(440);
}

async function runSuite() {
    const rootEl = document.querySelector<HTMLElement>("[data-layout-tier]")!;
    const dockEl = document.querySelector<HTMLElement>(
        '[data-drop-area="dock"]',
    )!;
    const fixed3 = ["agent", "app-center", "settings"];

    const reset3 = async () => {
        executeHook = null;
        setContainerWidthExternal!(null);
        setTierExternal!("wide");
        setSnapExternal!(
            makeSnapshot(["agent", "app-center", "settings"], ["notes"]),
        );
        await wait(480);
    };

    const getDockIconCenters = () => {
        const res: Record<string, { x: number; y: number }> = {};
        for (const id of fixed3) {
            const el = dockEl.querySelector<HTMLElement>(
                `[data-launcher="${id}"] [data-launcher-button]`,
            )!;
            const r = el.getBoundingClientRect();
            res[id] = { x: r.left + r.width * 0.5, y: r.top + r.height * 0.5 };
        }
        return res;
    };

    // 1. Direct drag-in 3 -> 4 (5 repeats)
    const directRepeats: Array<Record<string, unknown>> = [];
    for (let rep = 0; rep < 5; rep += 1) {
        await reset3();
        const dr0 = dockEl.getBoundingClientRect();
        const { pid } = await startDesktopDrag(rootEl, "notes");
        const tc = attachTransitionCounter(dockEl);
        glState.maxWidthLagPt = 0;
        glState.maxHeightBouncePt = 0;
        glState.capturing = true;
        const rBefore = glState.reallocCount;
        let entered = false;
        const samples = await sampleMotion(dockEl, 520, (_t, mark) => {
            if (!entered) {
                entered = true;
                mark.firstInput(true);
                movePointer(
                    rootEl,
                    pid,
                    dr0.right - 14,
                    dr0.top + dr0.height * 0.5,
                );
            }
        });
        glState.capturing = false;
        const reallocs = glState.reallocCount - rBefore;
        const counts = tc.read();
        tc.detach();
        const idleStart = glState.drawCount;
        await wait(320);
        const idleDraws320ms = glState.drawCount - idleStart;
        const stats = analyzeExpandCurve(samples, 236, 308, fixed3);
        directRepeats.push({
            ...stats,
            transitionStarts: counts.starts,
            transitionCancels: counts.cancels,
            waapiWidthStarts: counts.waapiWidthStarts,
            totalWidthDrivers: counts.totalWidthDrivers,
            maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
            maxGlHeightBouncePt: +glState.maxHeightBouncePt.toFixed(3),
            reallocs,
            idleDraws320ms,
        });
        await cancelDragEscape(rootEl, pid);
    }
    const t98Vals = directRepeats
        .map((r) => r.t98FromOnsetMs as number)
        .filter((v) => typeof v === "number");
    const t98Mean =
        t98Vals.reduce((a, b) => a + b, 0) / Math.max(1, t98Vals.length);
    const t98Std = Math.sqrt(
        t98Vals.reduce((acc, v) => acc + (v - t98Mean) ** 2, 0) /
            Math.max(1, t98Vals.length),
    );
    const directBaseline = {
        repeats: directRepeats,
        t98MeanMs: +t98Mean.toFixed(1),
        t98StdMs: +t98Std.toFixed(1),
        t98MinMs: +Math.min(...t98Vals).toFixed(1),
        t98MaxMs: +Math.max(...t98Vals).toFixed(1),
    };

    // 2. Aim at existing icon center + vertical wiggle
    await reset3();
    const iconsAim = getDockIconCenters();
    const { pid: pidAim } = await startDesktopDrag(rootEl, "notes");
    const tcAim = attachTransitionCounter(dockEl);
    glState.maxWidthLagPt = 0;
    glState.maxHeightBouncePt = 0;
    glState.capturing = true;
    const rAim = glState.reallocCount;
    let aimStep = 0;
    const aimSamples = await sampleMotion(dockEl, 520, (t, mark) => {
        if (aimStep === 0) {
            aimStep = 1;
            mark.firstInput(true);
            movePointer(
                rootEl,
                pidAim,
                iconsAim["app-center"].x - 6,
                iconsAim["app-center"].y - 4,
            );
        } else if (aimStep === 1 && t >= 25) {
            aimStep = 2;
            movePointer(
                rootEl,
                pidAim,
                iconsAim["app-center"].x - 6,
                iconsAim["app-center"].y + 2,
            );
        } else if (aimStep === 2 && t >= 55) {
            aimStep = 3;
            movePointer(
                rootEl,
                pidAim,
                iconsAim["app-center"].x - 5,
                iconsAim["app-center"].y + 6,
            );
        }
    });
    glState.capturing = false;
    const aimIconCenter = {
        ...analyzeExpandCurve(aimSamples, 236, 308, fixed3),
        transitionStarts: tcAim.read().starts,
        transitionCancels: tcAim.read().cancels,
        waapiWidthStarts: tcAim.read().waapiWidthStarts,
        totalWidthDrivers: tcAim.read().totalWidthDrivers,
        maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
        reallocs: glState.reallocCount - rAim,
    };
    tcAim.detach();
    await cancelDragEscape(rootEl, pidAim);

    // 3. Diagonal multi-icon sweep (slot 0 -> 1 -> 2 -> 3)
    await reset3();
    const iconsDiag = getDockIconCenters();
    const drDiag = dockEl.getBoundingClientRect();
    const { pid: pidDiag } = await startDesktopDrag(rootEl, "notes");
    const tcDiag = attachTransitionCounter(dockEl);
    glState.maxWidthLagPt = 0;
    glState.maxHeightBouncePt = 0;
    glState.capturing = true;
    const rDiag = glState.reallocCount;
    let diagPhase = 0;
    const diagSamples = await sampleMotion(dockEl, 640, (t, mark) => {
        const y = drDiag.top + drDiag.height * 0.5;
        if (diagPhase === 0) {
            diagPhase = 1;
            mark.firstInput(true);
            movePointer(rootEl, pidDiag, iconsDiag.agent.x - 18, y);
        } else if (diagPhase === 1 && t >= 55) {
            diagPhase = 2;
            movePointer(rootEl, pidDiag, iconsDiag["app-center"].x - 12, y);
        } else if (diagPhase === 2 && t >= 115) {
            diagPhase = 3;
            movePointer(rootEl, pidDiag, iconsDiag.settings.x - 12, y);
        } else if (diagPhase === 3 && t >= 175) {
            diagPhase = 4;
            movePointer(rootEl, pidDiag, drDiag.right - 8, y);
        }
    });
    glState.capturing = false;
    const diagonalMultiSweep = {
        ...analyzeExpandCurve(diagSamples, 236, 308, fixed3),
        transitionStarts: tcDiag.read().starts,
        transitionCancels: tcDiag.read().cancels,
        waapiWidthStarts: tcDiag.read().waapiWidthStarts,
        totalWidthDrivers: tcDiag.read().totalWidthDrivers,
        maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
        reallocs: glState.reallocCount - rDiag,
    };
    tcDiag.detach();
    await cancelDragEscape(rootEl, pidDiag);

    // 4. Rapid ~60ms left-right oscillation (slot 0 -> 1 -> 2 -> 1 -> 0 -> 1)
    await reset3();
    const iconsOsc = getDockIconCenters();
    const drOsc = dockEl.getBoundingClientRect();
    const oscTargets = [
        iconsOsc.agent.x - 18,
        iconsOsc["app-center"].x - 14,
        iconsOsc.settings.x - 14,
        iconsOsc["app-center"].x - 14,
        iconsOsc.agent.x - 18,
        iconsOsc["app-center"].x - 14,
    ];
    const { pid: pidOsc } = await startDesktopDrag(rootEl, "notes");
    const tcOsc = attachTransitionCounter(dockEl);
    glState.maxWidthLagPt = 0;
    glState.maxHeightBouncePt = 0;
    glState.capturing = true;
    const rOsc = glState.reallocCount;
    let oscIdx = 0;
    const oscSamples = await sampleMotion(dockEl, 680, (t, mark) => {
        const y = drOsc.top + drOsc.height * 0.5;
        const wanted = Math.min(oscTargets.length - 1, Math.floor(t / 60));
        if (oscIdx === 0 || wanted >= oscIdx) {
            if (oscIdx === 0) mark.firstInput(true);
            movePointer(rootEl, pidOsc, oscTargets[wanted], y);
            oscIdx = wanted + 1;
        }
    });
    glState.capturing = false;
    const rapidOscillation60ms = {
        ...analyzeExpandCurve(oscSamples, 236, 308, fixed3),
        transitionStarts: tcOsc.read().starts,
        transitionCancels: tcOsc.read().cancels,
        waapiWidthStarts: tcOsc.read().waapiWidthStarts,
        totalWidthDrivers: tcOsc.read().totalWidthDrivers,
        maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
        reallocs: glState.reallocCount - rOsc,
    };
    tcOsc.detach();
    await cancelDragEscape(rootEl, pidOsc);

    // 5. Edge wiggle + First / Middle / Last 2->3 insertions + Shrink 3->2
    await reset3();
    const drWig = dockEl.getBoundingClientRect();
    const { pid: pidWig } = await startDesktopDrag(rootEl, "notes");
    glState.maxWidthLagPt = 0;
    glState.capturing = true;
    let wigStep = 0;
    let wigOutOffsetMs: number | null = null;
    const wigSamples = await sampleMotion(dockEl, 560, (t, mark) => {
        if (wigStep === 0) {
            wigStep = 1;
            mark.firstInput(true);
            movePointer(rootEl, pidWig, drWig.right - 14, drWig.top + 8);
        } else if (wigStep === 1 && t >= 20) {
            wigStep = 2;
            wigOutOffsetMs = +t.toFixed(1);
            movePointer(rootEl, pidWig, drWig.right - 14, drWig.top - 12);
        } else if (wigStep === 2 && t >= 45) {
            wigStep = 3;
            mark.effectiveInput();
            movePointer(rootEl, pidWig, drWig.right - 14, drWig.top + 24);
        }
    });
    glState.capturing = false;
    const wigCurve = analyzeExpandCurve(wigSamples, 236, 308, fixed3);
    const edgeWiggle = {
        ...wigCurve,
        dragOutAtMs:
            wigOutOffsetMs !== null
                ? +(wigCurve.firstInputAtMs + wigOutOffsetMs).toFixed(1)
                : null,
        maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
    };
    await cancelDragEscape(rootEl, pidWig);

    const runSnapTransition = async (
        fromDock: string[],
        fromDesk: string[],
        toDock: string[],
        toDesk: string[],
        startW: number,
        targetW: number,
        persistentIds: string[],
        tier: LayoutTier = "wide",
    ) => {
        setContainerWidthExternal!(null);
        setTierExternal!(tier);
        setSnapExternal!(makeSnapshot(fromDock, fromDesk));
        await wait(460);
        glState.maxWidthLagPt = 0;
        glState.maxHeightBouncePt = 0;
        glState.capturing = true;
        const rBefore = glState.reallocCount;
        setSnapExternal!(makeSnapshot(toDock, toDesk));
        const samples = await sampleMotion(dockEl, 460, () => {}, new Set(), {
            inputAtStart: true,
        });
        glState.capturing = false;
        return {
            ...analyzeExpandCurve(samples, startW, targetW, persistentIds),
            maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
            maxGlHeightBouncePt: +glState.maxHeightBouncePt.toFixed(3),
            reallocs: glState.reallocCount - rBefore,
        };
    };

    const expand2to3Last = await runSnapTransition(
        ["agent", "app-center"],
        ["settings", "notes"],
        ["agent", "app-center", "settings"],
        ["notes"],
        164,
        236,
        ["agent", "app-center"],
    );
    const expand2to3First = await runSnapTransition(
        ["agent", "app-center"],
        ["settings", "notes"],
        ["settings", "agent", "app-center"],
        ["notes"],
        164,
        236,
        ["agent", "app-center"],
    );
    const expand2to3Middle = await runSnapTransition(
        ["agent", "app-center"],
        ["settings", "notes"],
        ["agent", "settings", "app-center"],
        ["notes"],
        164,
        236,
        ["agent", "app-center"],
    );
    const shrink3to2 = await runSnapTransition(
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center"],
        ["settings", "notes"],
        236,
        164,
        ["agent", "app-center"],
    );
    const narrowShrink3to2 = await runSnapTransition(
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center"],
        ["settings", "notes"],
        228,
        160,
        ["agent", "app-center"],
        "narrow",
    );

    // 6. Mid-expand exit (130ms) & re-enter (240ms)
    await reset3();
    const drMid = dockEl.getBoundingClientRect();
    const { pid: pidMid } = await startDesktopDrag(rootEl, "notes");
    glState.maxWidthLagPt = 0;
    glState.capturing = true;
    let midStep = 0;
    const midSamples = await sampleMotion(dockEl, 700, (t, mark) => {
        if (midStep === 0) {
            midStep = 1;
            mark.firstInput(true);
            movePointer(rootEl, pidMid, drMid.right - 14, drMid.top + 40);
        } else if (midStep === 1 && t >= 130) {
            midStep = 2;
            movePointer(rootEl, pidMid, drMid.right - 14, drMid.top - 80);
        } else if (midStep === 2 && t >= 240) {
            midStep = 3;
            mark.effectiveInput();
            movePointer(rootEl, pidMid, drMid.right - 14, drMid.top + 40);
        }
    });
    glState.capturing = false;
    let widthAtExit = 0;
    let minAfterExit = 999;
    for (const s of midSamples) {
        if (s.tMs >= 130 && widthAtExit === 0) widthAtExit = s.dockW;
        if (s.tMs >= 140 && s.tMs <= 265)
            minAfterExit = Math.min(minAfterExit, s.dockW);
    }
    const midExpandExitAndReenter = {
        widthAtExit,
        minWidthDuringRetract: +minAfterExit.toFixed(2),
        retractedCleanly: minAfterExit < widthAtExit - 4,
        ...summarizeWindow(midSamples, fixed3),
        maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
    };
    await cancelDragEscape(rootEl, pidMid);

    // 7. Early release, immediate re-grab, Escape (active BODY + pre-threshold),
    //    outside-window release, lostpointercapture, async rollback
    await reset3();
    commandLog = [];
    const drRel = dockEl.getBoundingClientRect();
    const { pid: pidRel } = await startDesktopDrag(rootEl, "notes");
    glState.maxWidthLagPt = 0;
    glState.capturing = true;
    const rRel = glState.reallocCount;
    let relStep = 0;
    let landingBtnWidthAt130ms = 0;
    const relSamples = await sampleMotion(
        dockEl,
        480,
        (t, mark) => {
            if (relStep === 0) {
                relStep = 1;
                mark.firstInput(true);
                movePointer(rootEl, pidRel, drRel.right - 14, drRel.top + 40);
            } else if (relStep === 1 && t >= 100) {
                relStep = 2;
                mark.effectiveInput();
                rootEl.dispatchEvent(
                    new PointerEvent("pointerup", {
                        bubbles: true,
                        cancelable: true,
                        pointerId: pidRel,
                        isPrimary: true,
                        button: 0,
                        clientX: drRel.right - 14,
                        clientY: drRel.top + 40,
                    }),
                );
            } else if (t >= 130 && landingBtnWidthAt130ms === 0) {
                const btn = dockEl.querySelector<HTMLElement>(
                    '[data-launcher="notes"] [data-launcher-button]',
                );
                landingBtnWidthAt130ms = +(
                    btn?.getBoundingClientRect().width ?? 0
                ).toFixed(2);
            }
        },
        new Set(["notes"]),
    );
    glState.capturing = false;
    const earlyRelease = {
        committedCommand: commandLog[0]?.name ?? null,
        landingBtnWidthAt130ms,
        noShrinkFlash: landingBtnWidthAt130ms >= 58,
        ...summarizeWindow(relSamples, fixed3),
        maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
        reallocs: glState.reallocCount - rRel,
    };

    // Immediate re-grab 40ms after release
    await reset3();
    const drRg = dockEl.getBoundingClientRect();
    const { pid: pidRg } = await startDesktopDrag(rootEl, "notes");
    movePointer(rootEl, pidRg, drRg.right - 14, drRg.top + 40);
    await wait(90);
    rootEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidRg,
            isPrimary: true,
            button: 0,
            clientX: drRg.right - 14,
            clientY: drRg.top + 40,
        }),
    );
    await wait(40);
    const notesBtnRg = dockEl.querySelector<HTMLElement>(
        '[data-launcher="notes"] [data-launcher-button]',
    );
    let immediateRegrabOk = false;
    if (notesBtnRg) {
        const nr = notesBtnRg.getBoundingClientRect();
        const ar = dockEl
            .querySelector<HTMLElement>(
                '[data-launcher="agent"] [data-launcher-button]',
            )!
            .getBoundingClientRect();
        const pid2 = ++nextPid;
        notesBtnRg.dispatchEvent(
            new PointerEvent("pointerdown", {
                bubbles: true,
                cancelable: true,
                pointerId: pid2,
                isPrimary: true,
                button: 0,
                clientX: nr.left + 30,
                clientY: nr.top + 30,
            }),
        );
        movePointer(rootEl, pid2, ar.left + 10, ar.top + 30);
        await wait(60);
        rootEl.dispatchEvent(
            new PointerEvent("pointerup", {
                bubbles: true,
                cancelable: true,
                pointerId: pid2,
                isPrimary: true,
                button: 0,
                clientX: ar.left + 10,
                clientY: ar.top + 30,
            }),
        );
        await wait(420);
        const ids = Array.from(
            dockEl.querySelectorAll("[data-launcher]"),
            (el) => el.getAttribute("data-launcher"),
        );
        immediateRegrabOk = ids[0] === "notes";
    }

    // Active drag Escape (focus on BODY)
    await reset3();
    commandLog = [];
    const drEsc = dockEl.getBoundingClientRect();
    const { pid: pidEsc } = await startDesktopDrag(rootEl, "notes");
    movePointer(rootEl, pidEsc, drEsc.right - 14, drEsc.top + 40);
    await wait(90);
    if (document.activeElement && document.activeElement !== document.body) {
        (document.activeElement as HTMLElement).blur();
    }
    const activeTagBeforeEsc = document.activeElement?.tagName ?? "NONE";
    const previewBeforeEsc =
        document.querySelector("[data-drag-preview]") !== null;
    await cancelDragEscape(rootEl, pidEsc);
    const activeEsc = {
        activeTagBeforeEsc,
        previewBeforeEsc,
        previewAfterEsc: document.querySelector("[data-drag-preview]") !== null,
        commandsCommitted: commandLog.length,
        restoredDockWidthPt: +dockEl.getBoundingClientRect().width.toFixed(2),
    };

    // Pre-threshold (<8px) Escape + normal click + keyboard Enter
    const preBtn = document.querySelector<HTMLElement>(
        '[data-drop-area="desktop"] [data-launcher="notes"] [data-launcher-button]',
    )!;
    const pr = preBtn.getBoundingClientRect();
    const px = pr.left + 30;
    const py = pr.top + 30;
    commandLog = [];
    const pidPre = ++nextPid;
    preBtn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidPre,
            isPrimary: true,
            button: 0,
            clientX: px,
            clientY: py,
        }),
    );
    movePointer(rootEl, pidPre, px + 3, py + 2);
    document.body.dispatchEvent(
        new KeyboardEvent("keydown", {
            key: "Escape",
            bubbles: true,
            cancelable: true,
        }),
    );
    preBtn.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidPre,
            isPrimary: true,
            button: 0,
            clientX: px + 3,
            clientY: py + 2,
        }),
    );
    preBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const preEscSuppressed = commandLog.length === 0;
    commandLog = [];
    const pidPre2 = ++nextPid;
    preBtn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidPre2,
            isPrimary: true,
            button: 0,
            clientX: px,
            clientY: py,
        }),
    );
    preBtn.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidPre2,
            isPrimary: true,
            button: 0,
            clientX: px,
            clientY: py,
        }),
    );
    preBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const nextClickWorks = commandLog[0]?.name === "open";
    commandLog = [];
    preBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 0,
            button: 0,
        }),
    );
    const keyboardClickWorks = commandLog[0]?.name === "open";

    // Outside-window release & lostpointercapture
    await reset3();
    commandLog = [];
    const { pid: pidOut } = await startDesktopDrag(rootEl, "notes");
    movePointer(rootEl, pidOut, 640, 740);
    await wait(60);
    rootEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidOut,
            isPrimary: true,
            button: 0,
            clientX: -30,
            clientY: -30,
        }),
    );
    await wait(420);
    const outsideWindowCancelOk =
        document.querySelector("[data-drag-preview]") === null &&
        commandLog.length === 0 &&
        Math.abs(dockEl.getBoundingClientRect().width - 236) < 0.5;

    await reset3();
    commandLog = [];
    const { pid: pidLost } = await startDesktopDrag(rootEl, "notes");
    movePointer(rootEl, pidLost, 640, 740);
    await wait(60);
    const previewBeforeLost =
        document.querySelector("[data-drag-preview]") !== null;
    rootEl.dispatchEvent(
        new PointerEvent("lostpointercapture", {
            bubbles: true,
            pointerId: pidLost,
        }),
    );
    await wait(420);
    const lostCaptureCancelOk =
        previewBeforeLost &&
        document.querySelector("[data-drag-preview]") === null &&
        commandLog.length === 0;

    // Window blur & page hide gesture cancellation (active drag, pre-threshold <8px, touch hold 220ms, inner blur non-cancel)
    await reset3();
    commandLog = [];
    const drBlur = dockEl.getBoundingClientRect();
    const { pid: pidInnerBlur } = await startDesktopDrag(rootEl, "notes");
    movePointer(rootEl, pidInnerBlur, drBlur.right - 14, drBlur.top + 40);
    await wait(60);
    const innerTarget = dockEl.querySelector<HTMLElement>(
        '[data-launcher="agent"] [data-launcher-button]',
    );
    innerTarget?.dispatchEvent(new FocusEvent("blur", { bubbles: false }));
    await wait(30);
    const innerBlurIgnoredOk =
        document.querySelector("[data-drag-preview]") !== null;
    // Now fire real window blur -> cancels active drag cleanly
    window.dispatchEvent(new FocusEvent("blur"));
    await wait(30);
    const previewAfterWindowBlur =
        document.querySelector("[data-drag-preview]") !== null;
    rootEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidInnerBlur,
            isPrimary: true,
            button: 0,
            clientX: drBlur.right - 14,
            clientY: drBlur.top + 40,
        }),
    );
    await wait(400);
    const windowBlurActiveCancelOk =
        !previewAfterWindowBlur &&
        commandLog.length === 0 &&
        Math.abs(dockEl.getBoundingClientRect().width - 236) < 0.5;

    // Window blur during pre-threshold (<8px) mouse press
    const preBlurBtn = document.querySelector<HTMLElement>(
        '[data-drop-area="desktop"] [data-launcher="notes"] [data-launcher-button]',
    )!;
    const pbr = preBlurBtn.getBoundingClientRect();
    commandLog = [];
    const pidPreBlur = ++nextPid;
    preBlurBtn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidPreBlur,
            isPrimary: true,
            button: 0,
            clientX: pbr.left + 30,
            clientY: pbr.top + 30,
        }),
    );
    movePointer(rootEl, pidPreBlur, pbr.left + 33, pbr.top + 32);
    window.dispatchEvent(new FocusEvent("blur"));
    preBlurBtn.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidPreBlur,
            isPrimary: true,
            button: 0,
            clientX: pbr.left + 33,
            clientY: pbr.top + 32,
        }),
    );
    preBlurBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const preBlurSuppressed = commandLog.length === 0;
    commandLog = [];
    const pidAfterBlur = ++nextPid;
    preBlurBtn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidAfterBlur,
            isPrimary: true,
            button: 0,
            clientX: pbr.left + 30,
            clientY: pbr.top + 30,
        }),
    );
    preBlurBtn.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidAfterBlur,
            isPrimary: true,
            button: 0,
            clientX: pbr.left + 30,
            clientY: pbr.top + 30,
        }),
    );
    preBlurBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const windowBlurPreThresholdOk =
        preBlurSuppressed && commandLog[0]?.name === "open";

    // Window blur during touch long-press (220ms holdTimer)
    commandLog = [];
    const pidTouchBlur = ++nextPid;
    preBlurBtn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidTouchBlur,
            pointerType: "touch",
            isPrimary: true,
            button: 0,
            clientX: pbr.left + 30,
            clientY: pbr.top + 30,
        }),
    );
    await wait(80);
    window.dispatchEvent(new FocusEvent("blur"));
    await wait(260);
    const touchPreviewAfterBlur =
        document.querySelector("[data-drag-preview]") !== null;
    preBlurBtn.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidTouchBlur,
            pointerType: "touch",
            isPrimary: true,
            button: 0,
            clientX: pbr.left + 30,
            clientY: pbr.top + 30,
        }),
    );
    preBlurBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const windowBlurTouchHoldOk =
        !touchPreviewAfterBlur && commandLog.length === 0;

    // Document visibilitychange (page hidden) cancels active drag synchronously without waiting for next rAF
    const setMockHidden = (hidden: boolean) => {
        Object.defineProperty(document, "hidden", {
            configurable: true,
            get: () => hidden,
        });
        document.dispatchEvent(new Event("visibilitychange"));
    };
    const restoreRealHidden = () => {
        delete (document as unknown as Record<string, unknown>).hidden;
        document.dispatchEvent(new Event("visibilitychange"));
    };

    await reset3();
    commandLog = [];
    const drHide = dockEl.getBoundingClientRect();
    const { pid: pidHide } = await startDesktopDrag(rootEl, "notes");
    movePointer(rootEl, pidHide, drHide.right - 14, drHide.top + 40);
    await wait(70);
    const previewBeforeHide =
        document.querySelector("[data-drag-preview]") !== null;
    setMockHidden(true);
    // Must clear preview & elastic slots synchronously inside visibilitychange (ZERO rAF / macrotask delay!)
    const syncPreviewClearedOnHide =
        document.querySelector("[data-drag-preview]") === null;
    const syncElasticClearedOnHide =
        dockEl.querySelectorAll('[data-dock-elastic="true"]').length === 0;
    const syncDockWidthOnHide = +dockEl
        .getBoundingClientRect()
        .width.toFixed(2);
    restoreRealHidden();
    rootEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidHide,
            isPrimary: true,
            button: 0,
            clientX: drHide.right - 14,
            clientY: drHide.top + 40,
        }),
    );
    await wait(120);
    const pageHideActiveSyncCancelOk =
        previewBeforeHide &&
        syncPreviewClearedOnHide &&
        syncElasticClearedOnHide &&
        Math.abs(syncDockWidthOnHide - 236) < 0.5 &&
        commandLog.length === 0 &&
        Math.abs(dockEl.getBoundingClientRect().width - 236) < 0.5;

    // Document visibilitychange during pre-threshold (<8px) and touch hold (220ms)
    // Re-query desktop button freshly (prior drag preview temporarily moved notes into Dock).
    const preHideBtn = document.querySelector<HTMLElement>(
        '[data-drop-area="desktop"] [data-launcher="notes"] [data-launcher-button]',
    )!;
    const phr = preHideBtn.getBoundingClientRect();
    commandLog = [];
    const pidHidePre = ++nextPid;
    preHideBtn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidHidePre,
            isPrimary: true,
            button: 0,
            clientX: phr.left + 30,
            clientY: phr.top + 30,
        }),
    );
    setMockHidden(true);
    restoreRealHidden();
    preHideBtn.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidHidePre,
            isPrimary: true,
            button: 0,
            clientX: phr.left + 30,
            clientY: phr.top + 30,
        }),
    );
    preHideBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const hidePreSuppressed = commandLog.length === 0;

    commandLog = [];
    const pidHideTouch = ++nextPid;
    preHideBtn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidHideTouch,
            pointerType: "touch",
            isPrimary: true,
            button: 0,
            clientX: phr.left + 30,
            clientY: phr.top + 30,
        }),
    );
    await wait(80);
    setMockHidden(true);
    restoreRealHidden();
    await wait(260);
    const hideTouchNoPreview =
        document.querySelector("[data-drag-preview]") === null;
    preHideBtn.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidHideTouch,
            pointerType: "touch",
            isPrimary: true,
            button: 0,
            clientX: phr.left + 30,
            clientY: phr.top + 30,
        }),
    );
    preHideBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const hideTouchSuppressed = hideTouchNoPreview && commandLog.length === 0;
    // Verify next normal click + keyboard activation work after hide interruptions
    commandLog = [];
    const pidAfterHide = ++nextPid;
    preHideBtn.dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidAfterHide,
            isPrimary: true,
            button: 0,
            clientX: phr.left + 30,
            clientY: phr.top + 30,
        }),
    );
    preHideBtn.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidAfterHide,
            isPrimary: true,
            button: 0,
            clientX: phr.left + 30,
            clientY: phr.top + 30,
        }),
    );
    preHideBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const hideNormalClickOk = commandLog[0]?.name === "open";
    commandLog = [];
    preHideBtn.dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 0,
            button: 0,
        }),
    );
    const hideKbClickOk = commandLog[0]?.name === "open";
    const pageHidePreAndTouchOk =
        hidePreSuppressed &&
        hideTouchSuppressed &&
        hideNormalClickOk &&
        hideKbClickOk;

    // Async commit failure rollback (@80ms)
    await reset3();
    commandLog = [];
    executeHook = async () => {
        await wait(80);
        return false;
    };
    const drRb = dockEl.getBoundingClientRect();
    const { pid: pidRb } = await startDesktopDrag(rootEl, "notes");
    glState.maxWidthLagPt = 0;
    glState.capturing = true;
    movePointer(rootEl, pidRb, drRb.right - 14, drRb.top + 40);
    await wait(90);
    rootEl.dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidRb,
            isPrimary: true,
            button: 0,
            clientX: drRb.right - 14,
            clientY: drRb.top + 40,
        }),
    );
    const rbSamples = await sampleMotion(
        dockEl,
        520,
        () => {},
        new Set(["notes"]),
        { inputAtStart: true },
    );
    glState.capturing = false;
    executeHook = null;
    const rbDockIds = Array.from(
        dockEl.querySelectorAll("[data-launcher]"),
        (el) => el.getAttribute("data-launcher"),
    );
    const asyncRollback = {
        revertedIds: rbDockIds,
        ...summarizeWindow(rbSamples, fixed3),
        maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
        passed:
            rbDockIds.join(",") === "agent,app-center,settings" &&
            Math.abs((rbSamples[rbSamples.length - 1]?.dockW ?? 0) - 236) < 0.5,
    };

    // 8. Concurrent add/remove + 4 Chained mutations (with multi-interval 60/120/180ms coverage) + Keyboard
    const add2to4 = await runSnapTransition(
        ["agent", "app-center"],
        ["settings", "notes"],
        ["agent", "app-center", "settings", "notes"],
        [],
        164,
        308,
        ["agent", "app-center"],
    );
    const rem4to2 = await runSnapTransition(
        ["agent", "app-center", "settings", "notes"],
        [],
        ["agent", "app-center"],
        ["settings", "notes"],
        308,
        164,
        ["agent", "app-center"],
    );

    const runChainedMutation = async (
        initialDock: string[],
        initialDesktop: string[],
        step1Dock: string[],
        step1Desktop: string[],
        step2Dock: string[],
        step2Desktop: string[],
        persistentIds: string[],
        delayMs: number,
    ) => {
        setContainerWidthExternal!(null);
        setTierExternal!("wide");
        setSnapExternal!(makeSnapshot(initialDock, initialDesktop));
        await wait(480);
        glState.maxWidthLagPt = 0;
        glState.capturing = true;
        setSnapExternal!(makeSnapshot(step1Dock, step1Desktop));
        let firedStep2 = false;
        const samples = await sampleMotion(
            dockEl,
            640,
            (t, mark) => {
                if (!firedStep2 && t >= delayMs) {
                    firedStep2 = true;
                    mark.effectiveInput();
                    setSnapExternal!(makeSnapshot(step2Dock, step2Desktop));
                }
            },
            new Set(),
            { inputAtStart: true },
        );
        glState.capturing = false;
        return {
            delayMs,
            finalIds: Array.from(
                dockEl.querySelectorAll("[data-launcher]"),
                (el) => el.getAttribute("data-launcher"),
            ),
            ...summarizeWindow(samples, persistentIds),
            maxGlWidthLagPt: +glState.maxWidthLagPt.toFixed(3),
        };
    };

    const chain3to2to3 = await runChainedMutation(
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center"],
        ["settings", "notes"],
        ["notes", "agent", "app-center"],
        ["settings"],
        ["agent", "app-center"],
        120,
    );
    const chain3to2to3_60ms = await runChainedMutation(
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center"],
        ["settings", "notes"],
        ["notes", "agent", "app-center"],
        ["settings"],
        ["agent", "app-center"],
        60,
    );
    const chain3to2to3_180ms = await runChainedMutation(
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center"],
        ["settings", "notes"],
        ["notes", "agent", "app-center"],
        ["settings"],
        ["agent", "app-center"],
        180,
    );
    const chain2to4to3 = await runChainedMutation(
        ["agent", "app-center"],
        ["settings", "notes"],
        ["agent", "app-center", "settings", "notes"],
        [],
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center"],
        120,
    );
    const chain2to4to3_60ms = await runChainedMutation(
        ["agent", "app-center"],
        ["settings", "notes"],
        ["agent", "app-center", "settings", "notes"],
        [],
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center"],
        60,
    );
    const chain2to3to3 = await runChainedMutation(
        ["agent", "app-center"],
        ["settings", "notes"],
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center", "notes"],
        ["settings"],
        ["agent", "app-center"],
        120,
    );
    const chain4to3to2 = await runChainedMutation(
        ["agent", "app-center", "settings", "notes"],
        [],
        ["agent", "app-center", "settings"],
        ["notes"],
        ["agent", "app-center"],
        ["settings", "notes"],
        ["agent", "app-center"],
        120,
    );

    // Keyboard Alt+ArrowLeft / Up / Down
    await reset3();
    const sBtn = dockEl.querySelector<HTMLButtonElement>(
        '[data-launcher="settings"] [data-launcher-button]',
    )!;
    sBtn.focus();
    sBtn.dispatchEvent(
        new KeyboardEvent("keydown", {
            key: "ArrowLeft",
            altKey: true,
            bubbles: true,
            cancelable: true,
        }),
    );
    await wait(120);
    const kbOrderLeft = Array.from(
        dockEl.querySelectorAll("[data-launcher]"),
        (el) => el.getAttribute("data-launcher"),
    );
    const kbFocusLeft =
        document.activeElement
            ?.closest("[data-launcher]")
            ?.getAttribute("data-launcher") ?? null;

    document.activeElement?.dispatchEvent(
        new KeyboardEvent("keydown", {
            key: "ArrowUp",
            altKey: true,
            bubbles: true,
            cancelable: true,
        }),
    );
    await wait(440);
    const kbFocusUp =
        document.activeElement
            ?.closest("[data-launcher]")
            ?.getAttribute("data-launcher") ?? null;

    glState.maxWidthLagPt = 0;
    glState.capturing = true;
    document.activeElement?.dispatchEvent(
        new KeyboardEvent("keydown", {
            key: "ArrowDown",
            altKey: true,
            bubbles: true,
            cancelable: true,
        }),
    );
    const kbDownSamples = await sampleMotion(dockEl, 460, () => {}, new Set(), {
        inputAtStart: true,
    });
    glState.capturing = false;
    const kbFocusDown =
        document.activeElement
            ?.closest("[data-launcher]")
            ?.getAttribute("data-launcher") ?? null;
    const kbOrderDown = Array.from(
        dockEl.querySelectorAll("[data-launcher]"),
        (el) => el.getAttribute("data-launcher"),
    );
    const kbDownWin = summarizeWindow(kbDownSamples, ["agent", "app-center"]);
    const keyboard = {
        kbOrderLeft,
        kbFocusLeft,
        kbFocusUp,
        kbFocusDown,
        kbOrderDown,
        downMaxOverlapPt: kbDownWin.maxOverlapPt,
        downMaxOverflowPt: kbDownWin.maxOverflowPt,
        downMaxIconStepPt: kbDownWin.maxIconStepPt,
        downFinalWidthPt: kbDownWin.finalWidthPt,
        downMaxGlLagPt: +glState.maxWidthLagPt.toFixed(3),
    };

    // 9. Empty/Full, Wide<->Narrow tier switch, A11y toggles & WebGL context recovery
    setSnapExternal!(makeSnapshot([], ["agent", "app-center", "settings"]));
    await wait(460);
    const emptyW = +dockEl.getBoundingClientRect().width.toFixed(2);
    setSnapExternal!(makeSnapshot(["agent"], ["app-center", "settings"]));
    await wait(240);
    const oneW = +dockEl.getBoundingClientRect().width.toFixed(2);

    setSnapExternal!(
        makeSnapshot(
            [
                "agent",
                "app-center",
                "settings",
                "notes",
                "files",
                "calendar",
                "mail",
                "music",
            ],
            ["photos"],
        ),
    );
    await wait(460);
    const wide8W = +dockEl.getBoundingClientRect().width.toFixed(2);
    const { pid: pidFull } = await startDesktopDrag(rootEl, "photos");
    const dr8 = dockEl.getBoundingClientRect();
    movePointer(rootEl, pidFull, dr8.left + dr8.width * 0.5, dr8.top + 40);
    await wait(70);
    const wideFullRejected = dockEl.dataset.dockFull === "true";
    await cancelDragEscape(rootEl, pidFull);

    await reset3();
    setTierExternal!("narrow");
    await wait(120);
    const narrow3W = +dockEl.getBoundingClientRect().width.toFixed(2);
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings", "notes"], ["files"]),
    );
    await wait(460);
    const narrow4W = +dockEl.getBoundingClientRect().width.toFixed(2);
    const { pid: pidNarFull } = await startDesktopDrag(rootEl, "files");
    const dr4 = dockEl.getBoundingClientRect();
    movePointer(rootEl, pidNarFull, dr4.left + dr4.width * 0.5, dr4.top + 40);
    await wait(70);
    const narrowFullRejected = dockEl.dataset.dockFull === "true";
    await cancelDragEscape(rootEl, pidNarFull);

    await reset3();
    const { pid: pidA11y } = await startDesktopDrag(rootEl, "notes");
    const drA11y = dockEl.getBoundingClientRect();
    movePointer(rootEl, pidA11y, drA11y.right - 14, drA11y.top + 40);
    await wait(90);
    document.documentElement.dataset.reduceTransparency = "true";
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings"], ["notes"], true),
    );
    await wait(90);
    const glassMidDragRT = dockEl.dataset.dockGlass ?? null;
    const rtDrawsStart = glState.drawCount;
    await cancelDragEscape(rootEl, pidA11y);
    const drawsDuringRT = glState.drawCount - rtDrawsStart;
    delete document.documentElement.dataset.reduceTransparency;
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings"], ["notes"], false),
    );
    await wait(240);
    const restoredW = +dockEl.getBoundingClientRect().width.toFixed(2);
    const restoredGlW = +glState.pillW.toFixed(2);
    const idleAfterRestoreStart = glState.drawCount;
    await wait(320);
    const idleDrawsAfterRestore = glState.drawCount - idleAfterRestoreStart;

    let ctxLostGlass: string | null = "unsupported";
    let ctxRestoredGlass: string | null = "unsupported";
    const loseExt = activeDockGl?.getExtension("WEBGL_lose_context");
    if (loseExt) {
        loseExt.loseContext();
        await wait(80);
        ctxLostGlass = dockEl.dataset.dockGlass ?? null;
        loseExt.restoreContext();
        await wait(140);
        ctxRestoredGlass = dockEl.dataset.dockGlass ?? null;
    }

    // 10. Settle edge cases:
    //   10a. Computed CSS transition audit (single source of truth in launcher.css)
    //   10b. Officially supported narrow widths (320px iOS min, 360px macOS min, 375px narrow):
    //        all 4 icons unclipped + real document.elementFromPoint(cx, cy) coordinate hit-test & pointer click
    //   10c. Extreme 220px sub-minimum stress clamp: no deadlock, honest clip overhang report, post-restore hit-test OK
    //   10d. Same-frame bounce & reduceMotion toggle no-replay check
    await reset3();
    const csDock = getComputedStyle(dockEl);
    const computedTransition = {
        property: csDock.transitionProperty,
        duration: csDock.transitionDuration,
        timingFunction: csDock.transitionTimingFunction,
    };

    const verifySupportedWidth = async (widthPx: number) => {
        setTierExternal!("narrow");
        setContainerWidthExternal!(widthPx);
        setSnapExternal!(
            makeSnapshot(["agent", "app-center", "settings", "notes"], []),
        );
        await wait(240);
        const cRect = rootEl.getBoundingClientRect();
        const dRect = dockEl.getBoundingClientRect();
        const ids = ["agent", "app-center", "settings", "notes"];
        let maxClipPt = 0;
        let allHitTested = true;
        let allPointerClicked = true;
        for (const id of ids) {
            const btn = dockEl.querySelector<HTMLButtonElement>(
                `[data-launcher="${id}"] [data-launcher-button]`,
            );
            if (!btn) {
                allHitTested = false;
                allPointerClicked = false;
                continue;
            }
            const r = btn.getBoundingClientRect();
            const clipL = Math.max(0, cRect.left - r.left, dRect.left - r.left);
            const clipR = Math.max(
                0,
                r.right - cRect.right,
                r.right - dRect.right,
            );
            maxClipPt = Math.max(maxClipPt, clipL, clipR);
            const cx = r.left + r.width * 0.5;
            const cy = r.top + r.height * 0.5;
            const hit = document.elementFromPoint(cx, cy);
            const hitBtn = hit?.closest("[data-launcher-button]") === btn;
            if (!hitBtn) allHitTested = false;
            commandLog = [];
            const pidClick = ++nextPid;
            (hit ?? btn).dispatchEvent(
                new PointerEvent("pointerdown", {
                    bubbles: true,
                    cancelable: true,
                    pointerId: pidClick,
                    isPrimary: true,
                    button: 0,
                    clientX: cx,
                    clientY: cy,
                }),
            );
            (hit ?? btn).dispatchEvent(
                new PointerEvent("pointerup", {
                    bubbles: true,
                    cancelable: true,
                    pointerId: pidClick,
                    isPrimary: true,
                    button: 0,
                    clientX: cx,
                    clientY: cy,
                }),
            );
            (hit ?? btn).dispatchEvent(
                new MouseEvent("click", {
                    bubbles: true,
                    cancelable: true,
                    detail: 1,
                    button: 0,
                    clientX: cx,
                    clientY: cy,
                }),
            );
            if (
                commandLog[0]?.name !== "open" ||
                commandLog[0]?.input?.appId !== id
            ) {
                allPointerClicked = false;
            }
        }
        return {
            widthPx,
            dockW: +dRect.width.toFixed(2),
            maxClipPt: +maxClipPt.toFixed(2),
            allHitTested,
            allPointerClicked,
        };
    };

    const supportedNarrow: Record<
        string,
        {
            widthPx: number;
            dockW: number;
            maxClipPt: number;
            allHitTested: boolean;
            allPointerClicked: boolean;
        }
    > = {
        "320": await verifySupportedWidth(320),
        "360": await verifySupportedWidth(360),
        "375": await verifySupportedWidth(375),
    };

    // Extreme 220px sub-minimum stress test (below iOS 320px & macOS 360px):
    // verify zero deadlock, honestly measure icon overhang, and verify clean recovery once restored.
    await reset3();
    setContainerWidthExternal!(220);
    await wait(120);
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings", "notes"], []),
    );
    await wait(160);
    const clampedElasticAfter160ms = dockEl.querySelectorAll(
        '[data-dock-elastic="true"]',
    ).length;
    const clampedRect = dockEl.getBoundingClientRect();
    const clampedWidthPt = +clampedRect.width.toFixed(2);
    const clampedContainerRect = rootEl.getBoundingClientRect();
    let clampedIconClipPt = 0;
    for (const btn of dockEl.querySelectorAll<HTMLElement>(
        "[data-launcher-button]",
    )) {
        const r = btn.getBoundingClientRect();
        clampedIconClipPt = Math.max(
            clampedIconClipPt,
            Math.max(0, clampedContainerRect.left - r.left),
            Math.max(0, r.right - clampedContainerRect.right),
        );
    }
    clampedIconClipPt = +clampedIconClipPt.toFixed(2);
    setContainerWidthExternal!(null);
    await wait(440);
    const postRestoreBtn = dockEl.querySelector<HTMLButtonElement>(
        '[data-launcher="agent"] [data-launcher-button]',
    )!;
    const prRect = postRestoreBtn.getBoundingClientRect();
    const prHit = document.elementFromPoint(
        prRect.left + prRect.width * 0.5,
        prRect.top + prRect.height * 0.5,
    );
    commandLog = [];
    const pidRestoreClick = ++nextPid;
    (prHit ?? postRestoreBtn).dispatchEvent(
        new PointerEvent("pointerdown", {
            bubbles: true,
            cancelable: true,
            pointerId: pidRestoreClick,
            isPrimary: true,
            button: 0,
            clientX: prRect.left + prRect.width * 0.5,
            clientY: prRect.top + prRect.height * 0.5,
        }),
    );
    (prHit ?? postRestoreBtn).dispatchEvent(
        new PointerEvent("pointerup", {
            bubbles: true,
            cancelable: true,
            pointerId: pidRestoreClick,
            isPrimary: true,
            button: 0,
            clientX: prRect.left + prRect.width * 0.5,
            clientY: prRect.top + prRect.height * 0.5,
        }),
    );
    (prHit ?? postRestoreBtn).dispatchEvent(
        new MouseEvent("click", {
            bubbles: true,
            cancelable: true,
            detail: 1,
            button: 0,
        }),
    );
    const postRestoreHitTestOk =
        prHit?.closest("[data-launcher-button]") === postRestoreBtn &&
        commandLog[0]?.name === "open" &&
        commandLog[0]?.input?.appId === "agent";

    await reset3();
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings", "notes"], []),
    );
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings"], ["notes"]),
    );
    await wait(160);
    const bounceElasticAfter160ms = dockEl.querySelectorAll(
        '[data-dock-elastic="true"]',
    ).length;
    const bounceVacatedAfter160ms = dockEl.querySelectorAll(
        "[data-dock-vacated-spacer]",
    ).length;
    const bounceFinalWidthPt = +dockEl.getBoundingClientRect().width.toFixed(2);

    // Reduce-motion false -> true -> false after a completed grow-reveal must NEVER replay!
    setSnapExternal!(
        makeSnapshot(["agent", "app-center"], ["settings", "notes"]),
    );
    await wait(440);
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings"], ["notes"]),
    );
    await wait(460);
    const growAttrAfterFinish =
        dockEl
            .querySelector('[data-launcher="settings"]')
            ?.getAttribute("data-dock-elastic-reveal") ?? null;
    document.documentElement.dataset.reduceMotion = "true";
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings"], ["notes"], true),
    );
    await wait(60);
    delete document.documentElement.dataset.reduceMotion;
    setSnapExternal!(
        makeSnapshot(["agent", "app-center", "settings"], ["notes"], false),
    );
    await wait(60);
    const growAttrAfterRmToggle =
        dockEl
            .querySelector('[data-launcher="settings"]')
            ?.getAttribute("data-dock-elastic-reveal") ?? null;
    const settingsBtn = dockEl.querySelector<HTMLElement>(
        '[data-launcher="settings"] [data-launcher-button]',
    );
    const replayAnimsAfterRmToggle =
        settingsBtn?.getAnimations?.().filter((a) => {
            const name =
                "animationName" in a ? (a as CSSAnimation).animationName : "";
            return name.includes("skynet-dock-elastic-reveal");
        }).length ?? 0;

    const settleEdgeCases = {
        computedTransition,
        supportedNarrow,
        clampedWidthPt,
        clampedElasticAfter160ms,
        clampedIconClipPt,
        postRestoreHitTestOk,
        bounceElasticAfter160ms,
        bounceVacatedAfter160ms,
        bounceFinalWidthPt,
        growAttrAfterFinish,
        growAttrAfterRmToggle,
        replayAnimsAfterRmToggle,
        reduceMotionNoReplayOk:
            growAttrAfterFinish === null &&
            growAttrAfterRmToggle === null &&
            replayAnimsAfterRmToggle === 0,
    };

    // 11. Dedicated clean 3-layer screen-sync snapshots (zero contamination of timed runs)
    const screenSyncSnaps: Record<
        string,
        { dockW: number; dockLeft: number; dockRight: number; glW: number }
    > = {};
    const recordSnapMeta = (tag: string) => {
        const dr = dockEl.getBoundingClientRect();
        screenSyncSnaps[tag] = {
            dockW: +dr.width.toFixed(2),
            dockLeft: +dr.left.toFixed(2),
            dockRight: +dr.right.toFixed(2),
            glW: +glState.pillW.toFixed(2),
        };
        log(`SNAP:${tag}`);
    };

    await reset3();
    await wait(120);
    recordSnapMeta("settled-3slot");
    log("SNAP:s1-idle-3slot");
    await wait(140);

    await reset3();
    const drSyncDir = dockEl.getBoundingClientRect();
    const { pid: pidSyncDir } = await startDesktopDrag(rootEl, "notes");
    movePointer(
        rootEl,
        pidSyncDir,
        drSyncDir.right - 14,
        drSyncDir.top + drSyncDir.height * 0.5,
    );
    await wait(150);
    await nextFrame();
    recordSnapMeta("direct-150ms");
    await wait(140);
    await cancelDragEscape(rootEl, pidSyncDir);

    await reset3();
    const iconsSyncOsc = getDockIconCenters();
    const drSyncOsc = dockEl.getBoundingClientRect();
    const syncOscTargets = [
        iconsSyncOsc.agent.x - 18,
        iconsSyncOsc["app-center"].x - 14,
        iconsSyncOsc.settings.x - 14,
    ];
    const { pid: pidSyncOsc } = await startDesktopDrag(rootEl, "notes");
    const ySyncOsc = drSyncOsc.top + drSyncOsc.height * 0.5;
    movePointer(rootEl, pidSyncOsc, syncOscTargets[0], ySyncOsc);
    await wait(60);
    movePointer(rootEl, pidSyncOsc, syncOscTargets[1], ySyncOsc);
    await wait(60);
    movePointer(rootEl, pidSyncOsc, syncOscTargets[2], ySyncOsc);
    await wait(30);
    await nextFrame();
    recordSnapMeta("osc-150ms");
    await wait(140);
    await cancelDragEscape(rootEl, pidSyncOsc);

    // Mid-expansion 1:1 keyframes for make-dynamic-visuals.swift
    for (const [tag, dockTarget, delayMs] of [
        ["expand-last-66ms", ["agent", "app-center", "settings"], 66],
        ["expand-last-133ms", ["agent", "app-center", "settings"], 133],
        ["expand-last-200ms", ["agent", "app-center", "settings"], 200],
        ["expand-first-150ms", ["settings", "agent", "app-center"], 150],
        ["expand-middle-150ms", ["agent", "settings", "app-center"], 150],
    ] as const) {
        setSnapExternal!(
            makeSnapshot(["agent", "app-center"], ["settings", "notes"]),
        );
        await wait(440);
        setSnapExternal!(makeSnapshot([...dockTarget], ["notes"]));
        await wait(delayMs);
        await nextFrame();
        log(`SNAP:${tag}`);
        await wait(360);
    }

    return {
        meta: {
            userAgent: navigator.userAgent,
            dpr: window.devicePixelRatio,
            timestamp: new Date().toISOString(),
        },
        scenarios: {
            directBaseline,
            aimIconCenter,
            diagonalMultiSweep,
            rapidOscillation60ms,
            edgeWiggle,
            expand2to3Last,
            expand2to3First,
            expand2to3Middle,
            shrink3to2,
            narrowShrink3to2,
            midExpandExitAndReenter,
            earlyReleaseRegrabEscapeRollback: {
                earlyRelease,
                immediateRegrabOk,
                activeEsc,
                preEscSuppressed,
                nextClickWorks,
                keyboardClickWorks,
                outsideWindowCancelOk,
                lostCaptureCancelOk,
                innerBlurIgnoredOk,
                windowBlurActiveCancelOk,
                windowBlurPreThresholdOk,
                windowBlurTouchHoldOk,
                pageHideActiveSyncCancelOk,
                pageHidePreAndTouchOk,
                asyncRollback,
            },
            concurrentAndKeyboard: {
                add2to4,
                rem4to2,
                chain3to2to3,
                chain3to2to3_60ms,
                chain3to2to3_180ms,
                chain2to4to3,
                chain2to4to3_60ms,
                chain2to3to3,
                chain4to3to2,
                keyboard,
            },
            boundsTierA11yRecovery: {
                emptyW,
                oneW,
                wide8W,
                wideFullRejected,
                narrow3W,
                narrow4W,
                narrowFullRejected,
                glassMidDragRT,
                drawsDuringRT,
                restoredW,
                restoredGlW,
                restoredLagPt: +(restoredGlW - restoredW).toFixed(3),
                idleDrawsAfterRestore,
                ctxLostGlass,
                ctxRestoredGlass,
            },
            settleEdgeCases,
            screenSyncSnaps,
        },
    };
}

async function main() {
    createRoot(document.getElementById("root")!).render(<VerifyApp />);
    await wait(450);
    const payload = await runSuite();
    window.__verifyDockResult = payload;
    log("RESULT_JSON:" + JSON.stringify(payload));
}

main().catch((err) => {
    window.__verifyDockError = String(err?.stack ?? err);
    log("FATAL:" + String(err?.stack ?? err));
});
