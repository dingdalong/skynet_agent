import {
    DEFAULT_GLASS_INTENSITY,
    normalizeGlassIntensity,
} from "@skynet/contracts";
import {
    applyLiquidGlassOpticalUniforms,
    bindFullscreenQuad,
    buildLiquidGlassFragmentShader,
    computeGlassGeometry,
    createLiquidGlassProgram,
    createWallpaperTexture,
    LIQUID_GLASS_ACTIVE_PARAMS,
    LIQUID_GLASS_CANVAS_PAD,
    LIQUID_GLASS_FRAGMENT_SHADER,
    LIQUID_GLASS_PARAM_KEYS,
    LIQUID_GLASS_VERTEX_SHADER,
    loadWallpaperImage,
    readComputedRadius,
    readGlassAccessibilityFlags,
    readReduceMotion,
    resolveCoreUniformLocations,
    resolveGlassOpticalUniforms,
    resolveOpticalUniformLocations,
    shouldDisableLiquidGlass,
    uploadWallpaperTexture,
    type CoreUniformLocations,
    type LiquidGlassAccessibility,
    type LiquidGlassGeometry,
    type LiquidGlassOpticalParams,
    type OpticalUniformLocations,
    type RectLike,
} from "./liquidGlass";

export type {
    LiquidGlassAccessibility as DockGlassAccessibility,
    LiquidGlassGeometry as DockGlassGeometry,
    LiquidGlassOpticalParams as DockGlassOpticalParams,
    OpticalUniformLocations,
    RectLike,
};

export {
    applyLiquidGlassOpticalUniforms as applyDockGlassOpticalUniforms,
    buildLiquidGlassFragmentShader as buildDockGlassFragmentShader,
    LIQUID_GLASS_ACTIVE_PARAMS as DOCK_GLASS_ACTIVE_PARAMS,
    LIQUID_GLASS_CANVAS_PAD as DOCK_GLASS_CANVAS_PAD,
    LIQUID_GLASS_FRAGMENT_SHADER as DOCK_GLASS_FRAGMENT_SHADER,
    LIQUID_GLASS_PARAM_KEYS as DOCK_GLASS_PARAM_KEYS,
    LIQUID_GLASS_VERTEX_SHADER as DOCK_GLASS_VERTEX_SHADER,
    resolveOpticalUniformLocations,
    shouldDisableLiquidGlass as shouldDisableDockGlass,
};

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

function geometryNearEqual(
    a: LiquidGlassGeometry,
    b: LiquidGlassGeometry,
    eps = 0.005,
): boolean {
    return (
        Math.abs(a.viewportW - b.viewportW) < eps &&
        Math.abs(a.viewportH - b.viewportH) < eps &&
        Math.abs(a.pillX - b.pillX) < eps &&
        Math.abs(a.pillY - b.pillY) < eps &&
        Math.abs(a.pillW - b.pillW) < eps &&
        Math.abs(a.pillH - b.pillH) < eps &&
        Math.abs(a.radius - b.radius) < eps &&
        Math.abs(a.canvasOriginX - b.canvasOriginX) < eps &&
        Math.abs(a.canvasOriginY - b.canvasOriginY) < eps &&
        Math.abs(a.canvasW - b.canvasW) < eps &&
        Math.abs(a.canvasH - b.canvasH) < eps
    );
}

/**
 * Passive single-surface S1 Liquid Glass adapter locked directly to the fixed Dock Card shell.
 *
 * - Reuses the shared S1 optical core and shader from `./liquidGlass`.
 * - Tracks ONLY the fixed `dockEl` shell's CSS width transitions + ResizeObserver + wallpaper/a11y events.
 * - Pre-reserves the canvas buffer once from `dockEl.style.width` as expansion begins -> 0 mid-flight reallocs.
 * - Halts rAF completely once settled -> 0 GPU draws when idle or backgrounded.
 */
export function attachDockLiquidGlass(
    rootEl: HTMLElement,
    dockEl: HTMLElement,
    wallpaperSrc: string,
    dark: boolean,
    intensity: number = DEFAULT_GLASS_INTENSITY,
): DockLiquidGlassHandle {
    const canvas = document.createElement("canvas");
    canvas.setAttribute("data-dock-liquid-glass", "");
    canvas.setAttribute("aria-hidden", "true");
    canvas.style.display = "none";
    dockEl.prepend(canvas);

    let gl: WebGLRenderingContext | null = null;
    let program: WebGLProgram | null = null;
    let texture: WebGLTexture | null = null;
    let vertexBuffer: WebGLBuffer | null = null;
    let uniforms: CoreUniformLocations | null = null;

    let currentSrc = wallpaperSrc;
    let currentDark = dark;
    let currentIntensity = normalizeGlassIntensity(intensity);
    let activeImage: HTMLImageElement | null = null;
    let uploadedImage: HTMLImageElement | null = null;
    let loadSeq = 0;
    let disposed = false;
    let contextLost = false;
    let webglUnavailable = false;
    let shellTransitioning = false;

    let bufCssW = 0;
    let bufCssH = 0;
    let bufPxW = 0;
    let bufPxH = 0;
    let cachedRadius = DEFAULT_DOCK_RADIUS;
    let radiusDirty = true;

    let lastDrawnGeo: LiquidGlassGeometry | null = null;
    let lastDrawnDpr = 0;
    let lastDrawnImage: HTMLImageElement | null = null;
    let lastDrawnDark = dark;
    let lastDrawnIntensity = currentIntensity;
    let stableFrames = 0;
    let rafId = 0;

    const isAnimating = () => shellTransitioning && !readReduceMotion();

    const clearActiveMarker = () => {
        delete dockEl.dataset.dockGlass;
        canvas.style.display = "none";
        lastDrawnGeo = null;
    };

    const stopLoop = () => {
        if (rafId) {
            cancelAnimationFrame(rafId);
            rafId = 0;
        }
    };

    const initGL = (): boolean => {
        if (disposed || webglUnavailable) return false;
        if (!gl) {
            gl = canvas.getContext("webgl", {
                alpha: true,
                antialias: false,
                depth: false,
                stencil: false,
                premultipliedAlpha: true,
                preserveDrawingBuffer: false,
                powerPreference: "default",
            });
            if (!gl) {
                webglUnavailable = true;
                return false;
            }
        }
        if (gl.isContextLost()) {
            contextLost = true;
            return false;
        }
        if (!program) {
            program = createLiquidGlassProgram(gl);
            if (!program) {
                webglUnavailable = true;
                return false;
            }
            vertexBuffer = bindFullscreenQuad(gl, program);
            if (!vertexBuffer) {
                webglUnavailable = true;
                return false;
            }
            uniforms = resolveCoreUniformLocations(gl, program);
        }
        if (!texture) {
            texture = createWallpaperTexture(gl);
            if (!texture) {
                webglUnavailable = true;
                return false;
            }
            uploadedImage = null;
        }
        return true;
    };

    const ensureCanvasSize = (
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
        canvas.width = nextPxW;
        canvas.height = nextPxH;
        return true;
    };

    const drawFrame = (allowCompact: boolean, force = false): boolean => {
        if (disposed || webglUnavailable || contextLost) return false;
        dockEl.dataset.dockAppearance = currentDark ? "dark" : "light";
        if (shouldDisableLiquidGlass(readGlassAccessibilityFlags())) {
            stopLoop();
            clearActiveMarker();
            return false;
        }
        if (
            !activeImage ||
            !initGL() ||
            !gl ||
            !program ||
            !texture ||
            !uniforms
        ) {
            return false;
        }

        const dpr = Math.min(window.devicePixelRatio || 1, 3);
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

        const geo = computeDockGlassGeometry(rootRect, dockRect, cachedRadius, {
            left: rootRect.left + canvasOriginX,
            top: rootRect.top + canvasOriginY,
            width: bufCssW,
            height: bufCssH,
        });
        if (!geo) return false;

        if (
            !force &&
            !resized &&
            lastDrawnGeo &&
            lastDrawnDpr === dpr &&
            lastDrawnImage === activeImage &&
            lastDrawnDark === currentDark &&
            lastDrawnIntensity === currentIntensity &&
            geometryNearEqual(lastDrawnGeo, geo)
        ) {
            return false;
        }

        if (uploadedImage !== activeImage) {
            uploadWallpaperTexture(gl, texture, activeImage);
            uploadedImage = activeImage;
        }

        const opt = resolveGlassOpticalUniforms(currentIntensity, currentDark);

        gl.viewport(0, 0, bufPxW, bufPxH);
        gl.clearColor(0, 0, 0, 0);
        gl.clear(gl.COLOR_BUFFER_BIT);
        gl.useProgram(program);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, texture);

        gl.uniform1i(uniforms.tex, 0);
        gl.uniform2f(uniforms.viewport, geo.viewportW, geo.viewportH);
        gl.uniform2f(
            uniforms.texSize,
            activeImage.naturalWidth || activeImage.width,
            activeImage.naturalHeight || activeImage.height,
        );
        gl.uniform4f(
            uniforms.pillRect,
            geo.pillX,
            geo.pillY,
            geo.pillW,
            geo.pillH,
        );
        gl.uniform2f(
            uniforms.canvasOrigin,
            geo.canvasOriginX,
            geo.canvasOriginY,
        );
        gl.uniform2f(uniforms.canvasSize, geo.canvasW, geo.canvasH);
        gl.uniform1f(uniforms.radius, geo.radius);
        gl.uniform1f(uniforms.dpr, dpr);
        gl.uniform4f(uniforms.optScale, ...opt.optScale);
        gl.uniform4f(uniforms.optTone, ...opt.optTone);

        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
        canvas.style.display = "";
        dockEl.dataset.dockGlass = "webgl";
        lastDrawnGeo = geo;
        lastDrawnDpr = dpr;
        lastDrawnImage = activeImage;
        lastDrawnDark = currentDark;
        lastDrawnIntensity = currentIntensity;
        return true;
    };

    const tick = () => {
        rafId = 0;
        if (disposed || document.hidden) return;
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
        if (document.hidden) {
            stopLoop();
            drawFrame(true, false);
            return;
        }
        if (shouldDisableLiquidGlass(readGlassAccessibilityFlags())) {
            stopLoop();
            clearActiveMarker();
            return;
        }
        stableFrames = 0;
        if (!rafId) {
            rafId = requestAnimationFrame(tick);
        }
    };

    const syncSource = (src: string, darkMode: boolean, nextInt: number) => {
        currentSrc = src;
        currentDark = darkMode;
        currentIntensity = nextInt;
        dockEl.dataset.dockAppearance = darkMode ? "dark" : "light";
        if (webglUnavailable) {
            clearActiveMarker();
            return;
        }
        const seq = ++loadSeq;
        void loadWallpaperImage(src).then((img) => {
            if (disposed || seq !== loadSeq) return;
            if (!img) {
                activeImage = null;
                clearActiveMarker();
                return;
            }
            activeImage = img;
            drawFrame(!isAnimating(), true);
        });
    };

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

    const onContextLost = (event: Event) => {
        event.preventDefault();
        stopLoop();
        contextLost = true;
        program = null;
        texture = null;
        vertexBuffer = null;
        uniforms = null;
        uploadedImage = null;
        clearActiveMarker();
    };
    const onContextRestored = () => {
        contextLost = false;
        radiusDirty = true;
        drawFrame(!isAnimating(), true);
        if (isAnimating()) startTracking();
    };
    canvas.addEventListener("webglcontextlost", onContextLost);
    canvas.addEventListener("webglcontextrestored", onContextRestored);

    const resizeObserver =
        typeof ResizeObserver === "function"
            ? new ResizeObserver(() => {
                  radiusDirty = true;
                  if (document.hidden || readReduceMotion()) {
                      stopLoop();
                      drawFrame(true, false);
                  } else {
                      startTracking();
                  }
              })
            : null;
    resizeObserver?.observe(rootEl);
    resizeObserver?.observe(dockEl);

    const onWindowResize = () => {
        radiusDirty = true;
        startTracking();
    };
    window.addEventListener("resize", onWindowResize);

    const onVisibilityChange = () => {
        if (document.hidden) {
            stopLoop();
            drawFrame(true, false);
        } else {
            radiusDirty = true;
            drawFrame(!isAnimating(), true);
            if (isAnimating()) startTracking();
        }
    };
    document.addEventListener("visibilitychange", onVisibilityChange);

    const onA11yChange = () => {
        radiusDirty = true;
        if (readReduceMotion()) {
            shellTransitioning = false;
        }
        if (shouldDisableLiquidGlass(readGlassAccessibilityFlags())) {
            stopLoop();
            clearActiveMarker();
        } else {
            drawFrame(!isAnimating(), true);
            if (isAnimating()) startTracking();
        }
    };
    const mediaQueries: MediaQueryList[] = [];
    if (typeof window.matchMedia === "function") {
        for (const query of [
            "(prefers-reduced-transparency: reduce)",
            "(prefers-contrast: more)",
            "(prefers-reduced-motion: reduce)",
        ]) {
            const mq = window.matchMedia(query);
            mq.addEventListener("change", onA11yChange);
            mediaQueries.push(mq);
        }
    }

    const rootAttrObserver =
        typeof MutationObserver === "function"
            ? new MutationObserver(onA11yChange)
            : null;
    rootAttrObserver?.observe(document.documentElement, {
        attributes: true,
        attributeFilter: ["data-reduce-transparency", "data-reduce-motion"],
    });

    if (initGL()) {
        syncSource(currentSrc, currentDark, currentIntensity);
    } else {
        dockEl.dataset.dockAppearance = currentDark ? "dark" : "light";
        clearActiveMarker();
    }

    return {
        update(nextSrc: string, nextDark: boolean, nextIntensity?: number) {
            if (disposed) return;
            const norm = normalizeGlassIntensity(nextIntensity);
            if (nextSrc !== currentSrc) {
                syncSource(nextSrc, nextDark, norm);
            } else if (nextDark !== currentDark || norm !== currentIntensity) {
                currentDark = nextDark;
                currentIntensity = norm;
                drawFrame(!isAnimating(), true);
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
            rootAttrObserver?.disconnect();
            window.removeEventListener("resize", onWindowResize);
            document.removeEventListener(
                "visibilitychange",
                onVisibilityChange,
            );
            for (const mq of mediaQueries) {
                mq.removeEventListener("change", onA11yChange);
            }
            canvas.removeEventListener("webglcontextlost", onContextLost);
            canvas.removeEventListener(
                "webglcontextrestored",
                onContextRestored,
            );
            if (gl && !contextLost) {
                if (texture) gl.deleteTexture(texture);
                if (vertexBuffer) gl.deleteBuffer(vertexBuffer);
                if (program) gl.deleteProgram(program);
            }
            canvas.remove();
            delete dockEl.dataset.dockGlass;
            delete dockEl.dataset.dockAppearance;
        },
    };
}
