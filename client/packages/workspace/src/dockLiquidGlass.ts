export interface RectLike {
    left: number;
    top: number;
    width: number;
    height: number;
}

export interface DockGlassGeometry {
    viewportW: number;
    viewportH: number;
    pillX: number;
    pillY: number;
    pillW: number;
    pillH: number;
    radius: number;
    canvasOriginX: number;
    canvasOriginY: number;
    canvasW: number;
    canvasH: number;
}

export interface DockGlassAccessibility {
    reducedTransparency: boolean;
    highContrast: boolean;
    dataReduceTransparency: boolean;
}

/**
 * Active S1 optical parameters (simplified Cal-R3, zero dead/zeroed branches).
 * Frozen Cal-R3 2x Retina baseline auto-calibrated against macOS 27 NSGlassEffectView .clear.
 * Shared as the single source of truth by both the production frozen shader
 * (8 runtime uniforms) and the calibration toolchain (uniform override mode).
 */
export const DOCK_GLASS_ACTIVE_PARAMS = {
    // 2D bevel refraction (zero center magnification)
    bevelW: 20.76,
    refractA: 26.48,
    refractExpA: 2.067,
    refractB: 23.3744,
    refractExpB: 5.5384,
    cornerRefractScale: 1.031,
    // Dual two-component 25-tap Vogel disk blur in gamma space
    blurCore: 4.656,
    blurRimRatio: 0.9,
    blurGaussK: 12.815,
    blurTailAmt: 0.2257,
    blurTailK: 1.6314,
    blurTransEnd: 0.18,
    blurGamma: 1.2018,
    // Optical body tone transfer & color preservation
    sat: 1.0833,
    toneLift0: 0.153,
    toneLiftMid: -0.075,
    toneLiftHi: 0.1776,
    toneGain: 1.06,
    topSheenAmt: 0.0018,
    // Integrated 1px additive Fresnel rim & inner bevel sheen
    rimDirExp: 4.8683,
    rimWidth: 0.58,
    rimTop: 0.46,
    rimBot: 0.5022,
    rimDiag: 0.1816,
    rimLumMin: 0.9,
    rimLumMax: 0.9845,
    sheenWidth: 2.4002,
    sheenAmt: 0.08,
};

export type DockGlassOpticalParams = typeof DOCK_GLASS_ACTIVE_PARAMS;

export const DOCK_GLASS_PARAM_KEYS = Object.keys(
    DOCK_GLASS_ACTIVE_PARAMS,
) as (keyof DockGlassOpticalParams)[];

/** Compact edge pad (CSS px) reserved around the Dock pill for 1px anti-aliasing. */
export const DOCK_GLASS_CANVAS_PAD = 2;
const DEFAULT_DOCK_RADIUS = 28;

export function shouldDisableDockGlass(flags: DockGlassAccessibility): boolean {
    return (
        flags.reducedTransparency ||
        flags.highContrast ||
        flags.dataReduceTransparency
    );
}

export function computeDockGlassGeometry(
    rootRect: RectLike,
    dockRect: RectLike,
    radius = DEFAULT_DOCK_RADIUS,
    canvasRect?: RectLike,
): DockGlassGeometry | null {
    if (
        rootRect.width <= 0 ||
        rootRect.height <= 0 ||
        dockRect.width <= 0 ||
        dockRect.height <= 0
    ) {
        return null;
    }
    const pillX = dockRect.left - rootRect.left;
    const pillY = dockRect.top - rootRect.top;
    const pillW = dockRect.width;
    const pillH = dockRect.height;
    const clampedRadius = Math.max(
        0,
        Math.min(radius, Math.min(pillW, pillH) * 0.5),
    );
    const hasCanvasRect =
        canvasRect && canvasRect.width > 0 && canvasRect.height > 0;
    return {
        viewportW: rootRect.width,
        viewportH: rootRect.height,
        pillX,
        pillY,
        pillW,
        pillH,
        radius: clampedRadius,
        canvasOriginX: hasCanvasRect
            ? canvasRect.left - rootRect.left
            : pillX - DOCK_GLASS_CANVAS_PAD,
        canvasOriginY: hasCanvasRect
            ? canvasRect.top - rootRect.top
            : pillY - DOCK_GLASS_CANVAS_PAD,
        canvasW: hasCanvasRect
            ? canvasRect.width
            : pillW + DOCK_GLASS_CANVAS_PAD * 2,
        canvasH: hasCanvasRect
            ? canvasRect.height
            : pillH + DOCK_GLASS_CANVAS_PAD * 2,
    };
}

export const DOCK_GLASS_VERTEX_SHADER = `
attribute vec2 a_pos;
varying vec2 v_uv;
void main() {
  v_uv = a_pos * 0.5 + 0.5;
  gl_Position = vec4(a_pos, 0.0, 1.0);
}
`;

function formatGlslFloat(value: number): string {
    const s = Number.isInteger(value) ? `${value}.0` : String(value);
    return s.includes(".") || s.includes("e") || s.includes("E") ? s : `${s}.0`;
}

/**
 * Single-source-of-truth S1 fragment shader builder.
 * - "frozen" (production): bakes optical constants into GLSL consts -> only 8 runtime uniforms.
 * - "uniforms" (calibration): exposes the exact same optical symbols as uniform floats.
 */
export function buildDockGlassFragmentShader(
    params: DockGlassOpticalParams = DOCK_GLASS_ACTIVE_PARAMS,
    mode: "frozen" | "uniforms" = "frozen",
): string {
    const opticalDecls = DOCK_GLASS_PARAM_KEYS.map((key) =>
        mode === "uniforms"
            ? `uniform float u_${key};`
            : `const float u_${key} = ${formatGlslFloat(params[key])};`,
    ).join("\n");

    return `
precision highp float;
varying vec2 v_uv;
uniform sampler2D u_tex;
uniform vec2 u_viewport;
uniform vec2 u_texSize;
uniform vec4 u_pillRect;
uniform vec2 u_canvasOrigin;
uniform vec2 u_canvasSize;
uniform float u_radius;
uniform float u_dpr;
${opticalDecls}

float safePow(float base, float expVal) { return base > 1e-6 ? pow(base, expVal) : 0.0; }
vec3 safePow3(vec3 v, float expVal) { return vec3(safePow(v.r, expVal), safePow(v.g, expVal), safePow(v.b, expVal)); }
float sq(float x) { return x * x; }

// Exact Euclidean L2 rounded rectangle SDF (cornerExp = 2)
float sdRoundRect(vec2 p, vec2 halfSize, float r) {
  float cr = min(r, min(halfSize.x, halfSize.y));
  vec2 q = abs(p) - max(halfSize - vec2(cr), vec2(0.0));
  return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - cr;
}

// Analytical outward unit normal (zero finite-difference SDF evaluations)
vec2 sdRoundRectGrad(vec2 p, vec2 halfSize, float r) {
  float cr = min(r, min(halfSize.x, halfSize.y));
  vec2 s = vec2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);
  vec2 q = abs(p) - max(halfSize - vec2(cr), vec2(0.0));
  vec2 g;
  if (max(q.x, q.y) > 0.0) {
    vec2 pos = max(q, vec2(0.0));
    float l = length(pos);
    g = l > 1e-5 ? pos / l : vec2(0.0, 1.0);
  } else {
    g = q.x > q.y ? vec2(1.0, 0.0) : vec2(0.0, 1.0);
  }
  return s * g;
}

// Analytical 1-physical-pixel box average of exp(-distIn / w) for sub-pixel shimmer-free rims
float integratedExpRim(float dMetric, float halfPx, float w) {
  float t0 = max(0.0, -dMetric - halfPx);
  float t1 = max(0.0, -dMetric + halfPx);
  float span = t1 - t0;
  if (span < 1e-5) return 0.0;
  float avg = w * (exp(-t0 / w) - exp(-t1 / w)) / span;
  float x = halfPx / w;
  float normFactor = x > 1e-3 ? (exp(x) - exp(-x)) / (2.0 * x) : 1.0;
  return avg / normFactor;
}

vec2 viewportToBgUV(vec2 vp) {
  float scale = max(u_viewport.x / u_texSize.x, u_viewport.y / u_texSize.y);
  vec2 drawSize = u_texSize * scale;
  vec2 offset = (u_viewport - drawSize) * 0.5;
  return clamp((vp - offset) / drawSize, vec2(0.0005), vec2(0.9995));
}

vec3 fetchSample(vec2 vp) {
  return safePow3(texture2D(u_tex, viewportToBgUV(vp)).rgb, u_blurGamma);
}

vec3 sampleBlur(vec2 vp, float radiusPx) {
  vec3 acc = fetchSample(vp) * (1.0 + u_blurTailAmt);
  float wSum = 1.0 + u_blurTailAmt;
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * radiusPx);
    float r2 = rNorm * rNorm;
    float w = exp(-u_blurGaussK * r2) + u_blurTailAmt * exp(-u_blurTailK * r2);
    acc += fetchSample(vp + offset) * w;
    wSum += w;
  }
  return safePow3(clamp(acc / wSum, 0.0, 1.0), 1.0 / u_blurGamma);
}

vec3 adjustSat(vec3 c, float sat) {
  float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
  return clamp(mix(vec3(l), c, sat), 0.0, 1.0);
}

void main() {
  vec2 localCss = vec2(v_uv.x, 1.0 - v_uv.y) * u_canvasSize;
  vec2 vp = u_canvasOrigin + localCss;
  vec2 pillCenter = u_pillRect.xy + u_pillRect.zw * 0.5;
  vec2 halfSize = u_pillRect.zw * 0.5;
  vec2 p = vp - pillCenter;

  float d = sdRoundRect(p, halfSize, u_radius);
  float halfPx = 0.5 / max(u_dpr, 1.0);
  float mask = clamp(0.5 - d / (2.0 * halfPx), 0.0, 1.0);
  if (mask < 0.001) { gl_FragColor = vec4(0.0); return; }

  float distIn = max(0.0, -d);
  vec2 n = sdRoundRectGrad(p, halfSize, u_radius);
  float bevelW = min(max(u_bevelW, 2.0), min(halfSize.x, halfSize.y) * 0.65);
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;
  float cornerMask = clamp(abs(n.x) * abs(n.y) * 2.0, 0.0, 1.0);
  float pullPx = (u_refractA * safePow(inv, u_refractExpA) + u_refractB * safePow(inv, u_refractExpB))
               * mix(1.0, u_cornerRefractScale, cornerMask);
  vec2 refractOffset = -n * pullPx;

  float blurT = smoothstep(0.0, max(u_blurTransEnd, 0.05), u);
  float blurRadius = mix(u_blurCore * clamp(u_blurRimRatio, 0.1, 1.0), u_blurCore, blurT);
  vec3 refracted = sampleBlur(vp + refractOffset, blurRadius);

  vec3 satC = adjustSat(refracted, u_sat);
  vec3 scaled = clamp(satC * u_toneGain, 0.0, 1.0);
  vec3 oneMinus = max(vec3(1.0) - scaled, vec3(0.0));
  vec3 glass = clamp(
    scaled + u_toneLift0 * oneMinus + u_toneLiftMid * scaled * oneMinus + u_toneLiftHi * scaled * scaled * oneMinus,
    0.0,
    1.0
  );

  float yNorm = clamp((p.y + halfSize.y) / max(u_pillRect.w, 1.0), 0.0, 1.0);
  glass = clamp(glass + vec3(1.0) * sq(max(0.0, 1.0 - yNorm * 2.2)) * u_topSheenAmt, 0.0, 1.0);

  float nyDir = safePow(abs(n.y), max(u_rimDirExp, 0.5));
  float vertGain = mix(u_rimTop, u_rimBot, smoothstep(-0.30, 0.30, n.y));
  float diagCatch = safePow(max(0.0, dot(n, normalize(vec2(-0.707, -0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, 0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, -0.707)))), 2.6) * 0.35
                  + safePow(max(0.0, dot(n, normalize(vec2(-0.707, 0.707)))), 2.6) * 0.35;
  float localLum = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float lumAdapt = mix(u_rimLumMin, u_rimLumMax, smoothstep(0.0, 0.75, localLum));
  float dirWeight = clamp(nyDir * vertGain + diagCatch * u_rimDiag, 0.0, 1.6);

  float rimSharp = integratedExpRim(d, halfPx, max(u_rimWidth, 0.15));
  float innerSheen = integratedExpRim(d, halfPx, max(u_sheenWidth, 0.4));
  float rimLift = (rimSharp * dirWeight + innerSheen * u_sheenAmt * (0.12 + 0.88 * nyDir)) * lumAdapt;
  glass = clamp(glass + vec3(1.0) * rimLift, 0.0, 1.0);

  gl_FragColor = vec4(glass * mask, mask);
}
`;
}

export const DOCK_GLASS_FRAGMENT_SHADER = buildDockGlassFragmentShader(
    DOCK_GLASS_ACTIVE_PARAMS,
    "frozen",
);

export type OpticalUniformLocations = Record<
    keyof DockGlassOpticalParams,
    WebGLUniformLocation | null
>;

export function resolveOpticalUniformLocations(
    gl: WebGLRenderingContext,
    program: WebGLProgram,
): OpticalUniformLocations {
    const out = {} as OpticalUniformLocations;
    for (const key of DOCK_GLASS_PARAM_KEYS) {
        out[key] = gl.getUniformLocation(program, `u_${key}`);
    }
    return out;
}

export function applyDockGlassOpticalUniforms(
    gl: WebGLRenderingContext,
    locs: OpticalUniformLocations,
    params: DockGlassOpticalParams,
): void {
    for (const key of DOCK_GLASS_PARAM_KEYS) {
        const loc = locs[key];
        if (loc) gl.uniform1f(loc, params[key]);
    }
}

export interface DockLiquidGlassHandle {
    update(wallpaperSrc: string, dark: boolean): void;
    destroy(): void;
}

interface CoreUniformLocations {
    tex: WebGLUniformLocation | null;
    viewport: WebGLUniformLocation | null;
    texSize: WebGLUniformLocation | null;
    pillRect: WebGLUniformLocation | null;
    canvasOrigin: WebGLUniformLocation | null;
    canvasSize: WebGLUniformLocation | null;
    radius: WebGLUniformLocation | null;
    dpr: WebGLUniformLocation | null;
}

const wallpaperCache = new Map<string, Promise<HTMLImageElement | null>>();

function loadWallpaperImage(src: string): Promise<HTMLImageElement | null> {
    if (!src) return Promise.resolve(null);
    const cached = wallpaperCache.get(src);
    if (cached) return cached;
    const promise = new Promise<HTMLImageElement | null>((resolve) => {
        const img = new Image();
        img.decoding = "async";
        img.onload = () => resolve(img);
        img.onerror = () => {
            wallpaperCache.delete(src);
            resolve(null);
        };
        img.src = src;
    });
    wallpaperCache.set(src, promise);
    return promise;
}

function compileShader(
    gl: WebGLRenderingContext,
    type: number,
    source: string,
): WebGLShader | null {
    const shader = gl.createShader(type);
    if (!shader) return null;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
        gl.deleteShader(shader);
        return null;
    }
    return shader;
}

function createProgram(gl: WebGLRenderingContext): WebGLProgram | null {
    const vs = compileShader(gl, gl.VERTEX_SHADER, DOCK_GLASS_VERTEX_SHADER);
    const fs = compileShader(
        gl,
        gl.FRAGMENT_SHADER,
        DOCK_GLASS_FRAGMENT_SHADER,
    );
    if (!vs || !fs) {
        if (vs) gl.deleteShader(vs);
        if (fs) gl.deleteShader(fs);
        return null;
    }
    const program = gl.createProgram();
    if (!program) {
        gl.deleteShader(vs);
        gl.deleteShader(fs);
        return null;
    }
    gl.attachShader(program, vs);
    gl.attachShader(program, fs);
    gl.linkProgram(program);
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
        gl.deleteProgram(program);
        return null;
    }
    return program;
}

function readAccessibilityFlags(): DockGlassAccessibility {
    const mq =
        typeof window !== "undefined" && typeof window.matchMedia === "function"
            ? window.matchMedia.bind(window)
            : null;
    return {
        reducedTransparency: Boolean(
            mq?.("(prefers-reduced-transparency: reduce)").matches,
        ),
        highContrast: Boolean(mq?.("(prefers-contrast: more)").matches),
        dataReduceTransparency:
            typeof document !== "undefined" &&
            document.documentElement.dataset.reduceTransparency === "true",
    };
}

function readReduceMotion(): boolean {
    if (
        typeof document !== "undefined" &&
        document.documentElement.dataset.reduceMotion === "true"
    ) {
        return true;
    }
    return Boolean(
        typeof window !== "undefined" &&
        typeof window.matchMedia === "function" &&
        window.matchMedia("(prefers-reduced-motion: reduce)").matches,
    );
}

function readComputedRadius(dockEl: HTMLElement): number {
    const raw = window.getComputedStyle(dockEl).borderTopLeftRadius;
    const parsed = Number.parseFloat(raw);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : DEFAULT_DOCK_RADIUS;
}

function geometryNearEqual(
    a: DockGlassGeometry,
    b: DockGlassGeometry,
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
 * Passive single-surface S1 Liquid Glass renderer locked directly to the fixed Dock Card shell.
 *
 * - Tracks the Dock shell's outer geometry directly via ResizeObserver and width transitions.
 * - Tracks ONLY the fixed `dockEl` shell's own CSS width transitions + ResizeObserver + wallpaper/a11y events.
 * - Pre-reserves the canvas buffer once from `dockEl.style.width` as expansion begins -> 0 mid-flight reallocs.
 * - Halts rAF completely once settled -> 0 GPU draws when idle or backgrounded.
 */
export function attachDockLiquidGlass(
    rootEl: HTMLElement,
    dockEl: HTMLElement,
    wallpaperSrc: string,
    dark: boolean,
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

    let lastDrawnGeo: DockGlassGeometry | null = null;
    let lastDrawnDpr = 0;
    let lastDrawnImage: HTMLImageElement | null = null;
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
            program = createProgram(gl);
            if (!program) {
                webglUnavailable = true;
                return false;
            }
            const posLoc = gl.getAttribLocation(program, "a_pos");
            vertexBuffer = gl.createBuffer();
            gl.bindBuffer(gl.ARRAY_BUFFER, vertexBuffer);
            gl.bufferData(
                gl.ARRAY_BUFFER,
                new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]),
                gl.STATIC_DRAW,
            );
            gl.enableVertexAttribArray(posLoc);
            gl.vertexAttribPointer(posLoc, 2, gl.FLOAT, false, 0, 0);
            uniforms = {
                tex: gl.getUniformLocation(program, "u_tex"),
                viewport: gl.getUniformLocation(program, "u_viewport"),
                texSize: gl.getUniformLocation(program, "u_texSize"),
                pillRect: gl.getUniformLocation(program, "u_pillRect"),
                canvasOrigin: gl.getUniformLocation(program, "u_canvasOrigin"),
                canvasSize: gl.getUniformLocation(program, "u_canvasSize"),
                radius: gl.getUniformLocation(program, "u_radius"),
                dpr: gl.getUniformLocation(program, "u_dpr"),
            };
        }
        if (!texture) {
            texture = gl.createTexture();
            gl.bindTexture(gl.TEXTURE_2D, texture);
            gl.texParameteri(
                gl.TEXTURE_2D,
                gl.TEXTURE_WRAP_S,
                gl.CLAMP_TO_EDGE,
            );
            gl.texParameteri(
                gl.TEXTURE_2D,
                gl.TEXTURE_WRAP_T,
                gl.CLAMP_TO_EDGE,
            );
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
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
        if (shouldDisableDockGlass(readAccessibilityFlags())) {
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
            cachedRadius = readComputedRadius(dockEl);
            radiusDirty = false;
        }

        // Pre-reserve buffer up to the fixed shell's inline target width while transitioning
        // so expansion causes 0 mid-flight canvas reallocations.
        const inlineTargetW = Number.parseFloat(dockEl.style.width) || 0;
        const neededW =
            Math.max(dockRect.width, isAnimating() ? inlineTargetW : 0) +
            DOCK_GLASS_CANVAS_PAD * 2;
        const neededH = dockRect.height + DOCK_GLASS_CANVAS_PAD * 2;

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
            dockRect.top - rootRect.top - DOCK_GLASS_CANVAS_PAD;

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
            geometryNearEqual(lastDrawnGeo, geo)
        ) {
            return false;
        }

        if (uploadedImage !== activeImage) {
            gl.bindTexture(gl.TEXTURE_2D, texture);
            gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, 0);
            gl.texImage2D(
                gl.TEXTURE_2D,
                0,
                gl.RGBA,
                gl.RGBA,
                gl.UNSIGNED_BYTE,
                activeImage,
            );
            uploadedImage = activeImage;
        }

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

        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
        canvas.style.display = "";
        dockEl.dataset.dockGlass = "webgl";
        lastDrawnGeo = geo;
        lastDrawnDpr = dpr;
        lastDrawnImage = activeImage;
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
        // Keep 1 extra trailing frame in case a CSS transition just started, then halt completely (0 idle draws).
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
        if (shouldDisableDockGlass(readAccessibilityFlags())) {
            stopLoop();
            clearActiveMarker();
            return;
        }
        stableFrames = 0;
        if (!rafId) {
            rafId = requestAnimationFrame(tick);
        }
    };

    const syncSource = (src: string, darkMode: boolean) => {
        currentSrc = src;
        currentDark = darkMode;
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

    // Listen ONLY to the fixed Dock shell itself — never internal slots.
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
        if (shouldDisableDockGlass(readAccessibilityFlags())) {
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
        syncSource(currentSrc, currentDark);
    } else {
        dockEl.dataset.dockAppearance = currentDark ? "dark" : "light";
        clearActiveMarker();
    }

    return {
        update(nextSrc: string, nextDark: boolean) {
            if (disposed) return;
            if (nextSrc !== currentSrc) {
                syncSource(nextSrc, nextDark);
            } else if (nextDark !== currentDark) {
                currentDark = nextDark;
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
