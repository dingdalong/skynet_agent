import {
    DEFAULT_GLASS_INTENSITY,
    normalizeGlassIntensity,
} from "@skynet/contracts";
import {
    computeGlassGeometry,
    createLiquidGlassSurface,
    LIQUID_GLASS_CANVAS_PAD,
    readComputedRadius,
    readReduceMotion,
    type LiquidGlassGeometry,
    type RectLike,
} from "../../ui/src/liquidGlassCore";

export type { LiquidGlassGeometry as DockGlassGeometry, RectLike };

const DEFAULT_DOCK_RADIUS = 28;

export function computeDockGlassGeometry(
    rootRect: RectLike,
    dockRect: RectLike,
    radius = DEFAULT_DOCK_RADIUS,
    canvasRect?: RectLike,
): LiquidGlassGeometry | null {
    return computeGlassGeometry(rootRect, dockRect, radius, canvasRect);
}

export interface DockLiquidGlassHandle {
    update(wallpaperSrc: string, dark: boolean, intensity?: number): void;
    destroy(): void;
}

/**
 * Passive single-surface S1 Liquid Glass adapter locked directly to the fixed Dock Card shell.
 *
 * - Delegates ALL WebGL init, texture upload/dedup, uniform binding, context loss/restore,
 *   visibility, a11y, and teardown to `createLiquidGlassSurface` in `packages/ui/src/liquidGlassCore`.
 * - Keeps ONLY Dock-specific fixed-shell responsibilities:
 *   1. Tracking `dockEl` CSS `width` transitions via rAF until settled (2 stable frames -> 0 idle draws).
 *   2. Pre-reserving the compact canvas width once from `dockEl.style.width` during expansion (0 mid-flight reallocs).
 *   3. Compacting the canvas buffer back down once settled.
 */
export function attachDockLiquidGlass(
    rootEl: HTMLElement,
    dockEl: HTMLElement,
    wallpaperSrc: string,
    dark: boolean,
    intensity: number = DEFAULT_GLASS_INTENSITY,
): DockLiquidGlassHandle {
    let currentDark = dark;
    let currentIntensity = normalizeGlassIntensity(intensity);
    let disposed = false;
    let shellTransitioning = false;

    let bufCssW = 0;
    let bufCssH = 0;
    let bufPxW = 0;
    let bufPxH = 0;
    let cachedRadius = DEFAULT_DOCK_RADIUS;
    let radiusDirty = true;
    let stableFrames = 0;
    let rafId = 0;

    const isAnimating = () => shellTransitioning && !readReduceMotion();

    const stopLoop = () => {
        if (rafId) {
            cancelAnimationFrame(rafId);
            rafId = 0;
        }
    };

    const clearActiveMarker = () => {
        delete dockEl.dataset.dockGlass;
    };

    const ensureCanvasSize = (
        canvas: HTMLCanvasElement,
        desiredCssW: number,
        desiredCssH: number,
        dpr: number,
        allowShrink: boolean,
    ): boolean => {
        const nextCssW = allowShrink
            ? Math.ceil(desiredCssW)
            : Math.max(bufCssW, Math.ceil(desiredCssW));
        const nextCssH = allowShrink
            ? Math.ceil(desiredCssH)
            : Math.max(bufCssH, Math.ceil(desiredCssH));
        const nextPxW = Math.max(1, Math.round(nextCssW * dpr));
        const nextPxH = Math.max(1, Math.round(nextCssH * dpr));

        if (
            bufPxW === nextPxW &&
            bufPxH === nextPxH &&
            bufCssW === nextCssW &&
            bufCssH === nextCssH
        ) {
            return false;
        }
        if (
            allowShrink &&
            Math.abs(bufCssW - nextCssW) <= 1 &&
            Math.abs(bufCssH - nextCssH) <= 1 &&
            bufPxW === nextPxW &&
            bufPxH === nextPxH
        ) {
            return false;
        }

        bufCssW = nextCssW;
        bufCssH = nextCssH;
        bufPxW = nextPxW;
        bufPxH = nextPxH;
        canvas.style.width = `${nextCssW}px`;
        canvas.style.height = `${nextCssH}px`;
        return true;
    };

    let surface: ReturnType<typeof createLiquidGlassSurface>;

    const drawFrame = (allowCompact: boolean, force = false): boolean => {
        if (disposed) return false;
        dockEl.dataset.dockAppearance = currentDark ? "dark" : "light";
        if (surface.isBlocked()) {
            stopLoop();
            surface.hideCanvas();
            clearActiveMarker();
            return false;
        }
        if (!surface.isVisible() || !surface.hasReadyImage()) {
            return false;
        }

        const dpr = Math.min(Math.max(window.devicePixelRatio || 1, 1), 3);
        const rootRect = rootEl.getBoundingClientRect();
        const dockRect = dockEl.getBoundingClientRect();
        if (
            rootRect.width <= 0 ||
            rootRect.height <= 0 ||
            dockRect.width <= 0 ||
            dockRect.height <= 0
        ) {
            return false;
        }

        if (radiusDirty) {
            cachedRadius = readComputedRadius(dockEl, DEFAULT_DOCK_RADIUS);
            radiusDirty = false;
        }

        const inlineTargetW = Number.parseFloat(dockEl.style.width) || 0;
        const neededW =
            Math.max(dockRect.width, isAnimating() ? inlineTargetW : 0) +
            LIQUID_GLASS_CANVAS_PAD * 2;
        const neededH = dockRect.height + LIQUID_GLASS_CANVAS_PAD * 2;

        const resized = ensureCanvasSize(
            surface.canvas,
            neededW,
            neededH,
            dpr,
            allowCompact && !isAnimating(),
        );

        const canvasOriginX =
            dockRect.left -
            rootRect.left +
            dockRect.width * 0.5 -
            bufCssW * 0.5;
        const canvasOriginY =
            dockRect.top - rootRect.top - LIQUID_GLASS_CANVAS_PAD;

        const drew = surface.render({
            rootRect,
            canvasRect: {
                left: rootRect.left + canvasOriginX,
                top: rootRect.top + canvasOriginY,
                width: bufCssW,
                height: bufCssH,
            },
            dpr,
            dark: currentDark,
            intensity: currentIntensity,
            targets: [{ rect: dockRect, radius: cachedRadius }],
            explicitBufferPx: [bufPxW, bufPxH],
            singleFullViewport: true,
            force: force || resized,
        });

        if (drew) {
            dockEl.dataset.dockGlass = "webgl";
        }
        return drew;
    };

    const tick = () => {
        rafId = 0;
        if (disposed || !surface.isVisible()) return;
        const animating = isAnimating();
        const changed = drawFrame(!animating, false);
        if (animating || changed) {
            stableFrames = 0;
            rafId = requestAnimationFrame(tick);
            return;
        }
        stableFrames += 1;
        if (stableFrames < 2) {
            rafId = requestAnimationFrame(tick);
        } else {
            drawFrame(true, false);
        }
    };

    const startTracking = () => {
        if (disposed) return;
        if (!surface.isVisible()) {
            stopLoop();
            return;
        }
        if (surface.isBlocked()) {
            stopLoop();
            surface.hideCanvas();
            clearActiveMarker();
            return;
        }
        stableFrames = 0;
        if (!rafId) {
            rafId = requestAnimationFrame(tick);
        }
    };

    surface = createLiquidGlassSurface({
        hostEl: dockEl,
        canvasAttr: "data-dock-liquid-glass",
        canvasAttrValue: "",
        prependCanvas: true,
        watchReduceMotion: true,
        watchRootStyle: true,
        watchViewportIntersection: false,
        callbacks: {
            onNeedsDraw: (reason) => {
                radiusDirty = true;
                drawFrame(
                    !isAnimating(),
                    reason === "restore" || reason === "visible",
                );
                if (isAnimating()) startTracking();
            },
            onDeactivate: () => {
                stopLoop();
                clearActiveMarker();
            },
            onReduceMotionChange: () => {
                if (readReduceMotion()) {
                    shellTransitioning = false;
                }
            },
        },
    });

    const onShellTransitionRun = (event: TransitionEvent) => {
        if (event.target !== dockEl || event.propertyName !== "width") return;
        shellTransitioning = true;
        drawFrame(false, false);
        startTracking();
    };
    const onShellTransitionDone = (event: TransitionEvent) => {
        if (event.target !== dockEl || event.propertyName !== "width") return;
        shellTransitioning = false;
        startTracking();
    };
    dockEl.addEventListener("transitionrun", onShellTransitionRun);
    dockEl.addEventListener("transitionend", onShellTransitionDone);
    dockEl.addEventListener("transitioncancel", onShellTransitionDone);

    const resizeObserver =
        typeof ResizeObserver === "function"
            ? new ResizeObserver(() => {
                  radiusDirty = true;
                  if (!surface.isVisible() || readReduceMotion()) {
                      stopLoop();
                      drawFrame(true, false);
                  } else {
                      startTracking();
                  }
              })
            : null;
    resizeObserver?.observe(rootEl);
    resizeObserver?.observe(dockEl);

    dockEl.dataset.dockAppearance = currentDark ? "dark" : "light";
    surface.setSource(wallpaperSrc);
    if (surface.hasReadyImage()) {
        drawFrame(true, true);
    }

    return {
        update(nextSrc: string, nextDark: boolean, nextIntensity?: number) {
            if (disposed) return;
            const norm = normalizeGlassIntensity(nextIntensity);
            const changed =
                nextDark !== currentDark || norm !== currentIntensity;
            currentDark = nextDark;
            currentIntensity = norm;
            dockEl.dataset.dockAppearance = nextDark ? "dark" : "light";
            surface.setSource(nextSrc);
            if (changed || surface.hasReadyImage()) {
                drawFrame(!isAnimating(), changed);
            }
        },
        destroy() {
            disposed = true;
            stopLoop();
            dockEl.removeEventListener("transitionrun", onShellTransitionRun);
            dockEl.removeEventListener("transitionend", onShellTransitionDone);
            dockEl.removeEventListener(
                "transitioncancel",
                onShellTransitionDone,
            );
            resizeObserver?.disconnect();
            surface.destroy();
            clearActiveMarker();
            delete dockEl.dataset.dockAppearance;
        },
    };
}
