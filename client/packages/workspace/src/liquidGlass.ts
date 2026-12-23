import {
    DEFAULT_GLASS_INTENSITY,
    GLASS_INTENSITY_MAX,
    normalizeGlassIntensity,
} from "@skynet/contracts";

export interface RectLike {
    left: number;
    top: number;
    width: number;
    height: number;
}

export interface LiquidGlassGeometry {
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

export interface LiquidGlassAccessibility {
    reducedTransparency: boolean;
    highContrast: boolean;
    dataReduceTransparency: boolean;
}

export interface GlassOpticalUniforms {
    /** (refractScale, blurScale, satScale, rimScale) */
    optScale: [number, number, number, number];
    /** (toneGainScale, toneLiftScale, frostLuma, frostAlpha) */
    optTone: [number, number, number, number];
}

export interface CoreUniformLocations {
    tex: WebGLUniformLocation | null;
    viewport: WebGLUniformLocation | null;
    texSize: WebGLUniformLocation | null;
    pillRect: WebGLUniformLocation | null;
    canvasOrigin: WebGLUniformLocation | null;
    canvasSize: WebGLUniformLocation | null;
    radius: WebGLUniformLocation | null;
    dpr: WebGLUniformLocation | null;
    optScale: WebGLUniformLocation | null;
    optTone: WebGLUniformLocation | null;
}

export interface SharedGlassSurfaceHandle {
    update(wallpaperSrc: string, dark: boolean, intensity?: number): void;
    syncPills(): void;
    destroy(): void;
}

/**
 * Active S1 optical parameters (simplified Cal-R3, zero dead/zeroed branches).
 * Frozen Cal-R3 2x Retina baseline auto-calibrated against macOS 27 NSGlassEffectView .clear.
 * Shared as the single source of truth by:
 * - Production shared S1 shader (Dock + desktop topbar capsules, 10 runtime uniforms)
 * - Optical calibration toolchain (uniform override mode)
 */
export const LIQUID_GLASS_ACTIVE_PARAMS = {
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

export type LiquidGlassOpticalParams = typeof LIQUID_GLASS_ACTIVE_PARAMS;

export const LIQUID_GLASS_PARAM_KEYS = Object.keys(
    LIQUID_GLASS_ACTIVE_PARAMS,
) as (keyof LiquidGlassOpticalParams)[];

/** Compact edge pad (CSS px) reserved around glass surfaces for 1px anti-aliasing. */
export const LIQUID_GLASS_CANVAS_PAD = 2;

function lerp(a: number, b: number, t: number): number {
    return a + (b - a) * t;
}

/**
 * Calibrated continuous intensity mapping (0 = translucent -> 35 = default S1 Cal-R3 -> 100 = dense frosted).
 * At DEFAULT_GLASS_INTENSITY (35), optScale = [1, 1, 1, 1] and optTone = [1, 1, frostLuma, 0],
 * guaranteeing bit-for-bit parity with the accepted 92px Dock S1 baseline.
 */
export function resolveGlassOpticalUniforms(
    intensity: number | undefined,
    dark: boolean,
): GlassOpticalUniforms {
    const value = normalizeGlassIntensity(intensity);
    const frostLuma = dark ? 0.16 : 0.96;
    if (value <= DEFAULT_GLASS_INTENSITY) {
        const t = value / DEFAULT_GLASS_INTENSITY;
        return {
            optScale: [
                lerp(1.12, 1.0, t),
                lerp(0.58, 1.0, t),
                lerp(1.04, 1.0, t),
                lerp(1.06, 1.0, t),
            ],
            optTone: [lerp(0.985, 1.0, t), lerp(0.52, 1.0, t), frostLuma, 0.0],
        };
    }
    const u =
        (value - DEFAULT_GLASS_INTENSITY) /
        (GLASS_INTENSITY_MAX - DEFAULT_GLASS_INTENSITY);
    const uFrost = Math.pow(u, 1.15);
    if (!dark) {
        return {
            optScale: [
                lerp(1.0, 0.52, u),
                lerp(1.0, 1.65, u),
                lerp(1.0, 1.05, u),
                lerp(1.0, 0.48, u),
            ],
            optTone: [
                lerp(1.0, 0.88, u),
                lerp(1.0, 1.32, u),
                frostLuma,
                lerp(0.0, 0.62, uFrost),
            ],
        };
    }
    return {
        optScale: [
            lerp(1.0, 0.5, u),
            lerp(1.0, 1.65, u),
            lerp(1.0, 1.04, u),
            lerp(1.0, 0.32, u),
        ],
        optTone: [
            lerp(1.0, 0.73, u),
            lerp(1.0, 0.69, u),
            frostLuma,
            lerp(0.0, 0.54, uFrost),
        ],
    };
}

function interpolateTriple(
    value: number,
    low: number,
    def: number,
    high: number,
): number {
    if (value <= DEFAULT_GLASS_INTENSITY) {
        return lerp(low, def, value / DEFAULT_GLASS_INTENSITY);
    }
    return lerp(
        def,
        high,
        (value - DEFAULT_GLASS_INTENSITY) /
            (GLASS_INTENSITY_MAX - DEFAULT_GLASS_INTENSITY),
    );
}

/**
 * Derives host CSS custom properties from glassIntensity for non-S1 frosted host surfaces
 * (menus, CommandPalette, and WebGL-fallback topbar pills), keeping safe readable bounds
 * and matching accepted Stage 2 / 3A defaults identically at DEFAULT_GLASS_INTENSITY (35).
 */
export function resolveHostGlassCssVars(
    intensity: number | undefined,
): Record<string, string> {
    const v = normalizeGlassIntensity(intensity);
    const pct = (low: number, def: number, high: number) =>
        `${Math.round(interpolateTriple(v, low, def, high))}%`;
    const px = (low: number, def: number, high: number) =>
        `${Math.round(interpolateTriple(v, low, def, high))}px`;
    return {
        "--skynet-menu-alpha-light": pct(64, 76, 92),
        "--skynet-menu-alpha-dark": pct(54, 66, 88),
        "--skynet-menu-blur": px(22, 36, 46),
        "--skynet-palette-alpha-light": pct(78, 88, 96),
        "--skynet-palette-alpha-dark": pct(74, 84, 95),
        "--skynet-pill-alpha-light": pct(56, 74, 90),
        "--skynet-pill-alpha-dark": pct(48, 64, 86),
        "--skynet-pill-blur": px(18, 28, 40),
    };
}

export function shouldDisableLiquidGlass(
    flags: LiquidGlassAccessibility,
): boolean {
    return (
        flags.reducedTransparency ||
        flags.highContrast ||
        flags.dataReduceTransparency
    );
}

export function readGlassAccessibilityFlags(): LiquidGlassAccessibility {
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

export function readReduceMotion(): boolean {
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

export function readComputedRadius(
    element: HTMLElement,
    fallback: number,
): number {
    const raw = window.getComputedStyle(element).borderTopLeftRadius;
    const parsed = Number.parseFloat(raw);
    return Number.isFinite(parsed) && parsed > 0 ? parsed : fallback;
}

export function computeGlassGeometry(
    rootRect: RectLike,
    pillRect: RectLike,
    radius: number,
    canvasRect?: RectLike,
): LiquidGlassGeometry | null {
    if (
        rootRect.width <= 0 ||
        rootRect.height <= 0 ||
        pillRect.width <= 0 ||
        pillRect.height <= 0
    ) {
        return null;
    }
    const pillX = pillRect.left - rootRect.left;
    const pillY = pillRect.top - rootRect.top;
    const pillW = pillRect.width;
    const pillH = pillRect.height;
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
            : pillX - LIQUID_GLASS_CANVAS_PAD,
        canvasOriginY: hasCanvasRect
            ? canvasRect.top - rootRect.top
            : pillY - LIQUID_GLASS_CANVAS_PAD,
        canvasW: hasCanvasRect
            ? canvasRect.width
            : pillW + LIQUID_GLASS_CANVAS_PAD * 2,
        canvasH: hasCanvasRect
            ? canvasRect.height
            : pillH + LIQUID_GLASS_CANVAS_PAD * 2,
    };
}

export const LIQUID_GLASS_VERTEX_SHADER = `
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
 * - "frozen" (production): bakes 28 optical constants into GLSL consts -> 10 runtime uniforms
 *   (8 geometry/texture uniforms + u_optScale + u_optTone for continuous glassIntensity).
 * - "uniforms" (calibration): exposes all 28 optical symbols as uniform floats and fixes
 *   u_optScale/u_optTone to identity so 1A calibration tools remain directly compatible.
 */
export function buildLiquidGlassFragmentShader(
    params: LiquidGlassOpticalParams = LIQUID_GLASS_ACTIVE_PARAMS,
    mode: "frozen" | "uniforms" = "frozen",
): string {
    const intensityDecls =
        mode === "frozen"
            ? "uniform vec4 u_optScale;\nuniform vec4 u_optTone;"
            : "const vec4 u_optScale = vec4(1.0, 1.0, 1.0, 1.0);\nconst vec4 u_optTone = vec4(1.0, 1.0, 0.96, 0.0);";
    const opticalDecls = LIQUID_GLASS_PARAM_KEYS.map((key) =>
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
${intensityDecls}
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
  // Self-similar bevel scaling: exact 1.0 for 92px Dock, proportional attenuation for 32px pills.
  float sizeRefract = bevelW / max(u_bevelW, 2.0);
  float pullPx = (u_refractA * safePow(inv, u_refractExpA) + u_refractB * safePow(inv, u_refractExpB))
               * sizeRefract * u_optScale.x
               * mix(1.0, u_cornerRefractScale, cornerMask);
  vec2 refractOffset = -n * pullPx;

  float blurT = smoothstep(0.0, max(u_blurTransEnd, 0.05), u);
  float blurCoreEff = u_blurCore * u_optScale.y;
  float blurRadius = mix(blurCoreEff * clamp(u_blurRimRatio, 0.1, 1.0), blurCoreEff, blurT);
  vec3 refracted = sampleBlur(vp + refractOffset, blurRadius);

  vec3 satC = adjustSat(refracted, u_sat * u_optScale.z);
  vec3 scaled = clamp(satC * (u_toneGain * u_optTone.x), 0.0, 1.0);
  vec3 oneMinus = max(vec3(1.0) - scaled, vec3(0.0));
  vec3 glass = clamp(
    scaled + (u_toneLift0 * oneMinus + u_toneLiftMid * scaled * oneMinus + u_toneLiftHi * scaled * scaled * oneMinus) * u_optTone.y,
    0.0,
    1.0
  );
  glass = mix(glass, vec3(u_optTone.z), clamp(u_optTone.w, 0.0, 1.0));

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
  float rimLift = (rimSharp * dirWeight + innerSheen * u_sheenAmt * (0.12 + 0.88 * nyDir)) * lumAdapt * u_optScale.w;
  glass = clamp(glass + vec3(1.0) * rimLift, 0.0, 1.0);

  gl_FragColor = vec4(glass * mask, mask);
}
`;
}

export const LIQUID_GLASS_FRAGMENT_SHADER = buildLiquidGlassFragmentShader(
    LIQUID_GLASS_ACTIVE_PARAMS,
    "frozen",
);

export type OpticalUniformLocations = Record<
    keyof LiquidGlassOpticalParams,
    WebGLUniformLocation | null
>;

export function resolveOpticalUniformLocations(
    gl: WebGLRenderingContext,
    program: WebGLProgram,
): OpticalUniformLocations {
    const out = {} as OpticalUniformLocations;
    for (const key of LIQUID_GLASS_PARAM_KEYS) {
        out[key] = gl.getUniformLocation(program, `u_${key}`);
    }
    return out;
}

export function applyLiquidGlassOpticalUniforms(
    gl: WebGLRenderingContext,
    locs: OpticalUniformLocations,
    params: LiquidGlassOpticalParams,
): void {
    for (const key of LIQUID_GLASS_PARAM_KEYS) {
        const loc = locs[key];
        if (loc) gl.uniform1f(loc, params[key]);
    }
}

const wallpaperCache = new Map<string, Promise<HTMLImageElement | null>>();

export function loadWallpaperImage(
    src: string,
): Promise<HTMLImageElement | null> {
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

export function createLiquidGlassProgram(
    gl: WebGLRenderingContext,
): WebGLProgram | null {
    const vs = compileShader(gl, gl.VERTEX_SHADER, LIQUID_GLASS_VERTEX_SHADER);
    const fs = compileShader(
        gl,
        gl.FRAGMENT_SHADER,
        LIQUID_GLASS_FRAGMENT_SHADER,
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

export function bindFullscreenQuad(
    gl: WebGLRenderingContext,
    program: WebGLProgram,
): WebGLBuffer | null {
    const buffer = gl.createBuffer();
    if (!buffer) return null;
    const posLoc = gl.getAttribLocation(program, "a_pos");
    gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
    gl.bufferData(
        gl.ARRAY_BUFFER,
        new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]),
        gl.STATIC_DRAW,
    );
    gl.enableVertexAttribArray(posLoc);
    gl.vertexAttribPointer(posLoc, 2, gl.FLOAT, false, 0, 0);
    return buffer;
}

export function resolveCoreUniformLocations(
    gl: WebGLRenderingContext,
    program: WebGLProgram,
): CoreUniformLocations {
    return {
        tex: gl.getUniformLocation(program, "u_tex"),
        viewport: gl.getUniformLocation(program, "u_viewport"),
        texSize: gl.getUniformLocation(program, "u_texSize"),
        pillRect: gl.getUniformLocation(program, "u_pillRect"),
        canvasOrigin: gl.getUniformLocation(program, "u_canvasOrigin"),
        canvasSize: gl.getUniformLocation(program, "u_canvasSize"),
        radius: gl.getUniformLocation(program, "u_radius"),
        dpr: gl.getUniformLocation(program, "u_dpr"),
        optScale: gl.getUniformLocation(program, "u_optScale"),
        optTone: gl.getUniformLocation(program, "u_optTone"),
    };
}

export function createWallpaperTexture(
    gl: WebGLRenderingContext,
): WebGLTexture | null {
    const texture = gl.createTexture();
    if (!texture) return null;
    gl.bindTexture(gl.TEXTURE_2D, texture);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    return texture;
}

export function uploadWallpaperTexture(
    gl: WebGLRenderingContext,
    texture: WebGLTexture,
    image: HTMLImageElement,
): void {
    gl.bindTexture(gl.TEXTURE_2D, texture);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, 0);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, image);
}

/**
 * Shared local-band S1 Liquid Glass surface for multiple capsules in one host band (e.g. desktop topbar).
 * - One local <canvas> covering only the host band (+2px AA pad), never fullscreen.
 * - One WebGL context, one shader program, one wallpaper texture shared across all matching pills.
 * - Uses gl.viewport + gl.scissor per pill so blank middle space executes zero optical sampling.
 * - Event-driven rendering with zero idle animation loops and zero Dock-drag coupling.
 */
export function attachSharedGlassSurface(
    rootEl: HTMLElement,
    hostEl: HTMLElement,
    pillSelector: string,
    wallpaperSrc: string,
    dark: boolean,
    intensity: number = DEFAULT_GLASS_INTENSITY,
): SharedGlassSurfaceHandle {
    const canvas = document.createElement("canvas");
    canvas.setAttribute("data-shared-liquid-glass", "topbar");
    canvas.setAttribute("aria-hidden", "true");
    canvas.style.display = "none";
    hostEl.prepend(canvas);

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
    let rafId = 0;
    let observedPills = new Set<HTMLElement>();

    const getPills = () =>
        Array.from(hostEl.querySelectorAll<HTMLElement>(pillSelector));

    const setSurfaceState = (active: boolean, pills?: HTMLElement[]) => {
        const list = pills ?? getPills();
        if (active) {
            hostEl.dataset.topbarGlass = "webgl";
            for (const pill of list) {
                pill.dataset.glassSurface = "webgl";
            }
            canvas.style.display = "";
        } else {
            delete hostEl.dataset.topbarGlass;
            for (const pill of list) {
                delete pill.dataset.glassSurface;
            }
            canvas.style.display = "none";
        }
    };

    const initGL = (): boolean => {
        if (disposed || webglUnavailable) return false;
        if (!gl) {
            try {
                gl = canvas.getContext("webgl", {
                    alpha: true,
                    antialias: false,
                    depth: false,
                    stencil: false,
                    premultipliedAlpha: true,
                    preserveDrawingBuffer: false,
                    powerPreference: "default",
                });
            } catch {
                gl = null;
            }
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

    const draw = () => {
        rafId = 0;
        if (disposed || webglUnavailable || contextLost) return;
        const pills = getPills();
        if (
            shouldDisableLiquidGlass(readGlassAccessibilityFlags()) ||
            pills.length === 0
        ) {
            setSurfaceState(false, pills);
            return;
        }
        if (
            !activeImage ||
            !initGL() ||
            !gl ||
            !program ||
            !texture ||
            !uniforms
        ) {
            setSurfaceState(false, pills);
            return;
        }

        // Unhide canvas before reading its layout rect so inset:-2px geometry is live.
        if (canvas.style.display === "none") {
            canvas.style.display = "";
        }
        const rootRect = rootEl.getBoundingClientRect();
        const canvasRect = canvas.getBoundingClientRect();
        if (
            rootRect.width <= 0 ||
            rootRect.height <= 0 ||
            canvasRect.width <= 0 ||
            canvasRect.height <= 0
        ) {
            setSurfaceState(false, pills);
            return;
        }

        const dpr = Math.min(Math.max(window.devicePixelRatio || 1, 1), 3);
        const pxW = Math.max(1, Math.round(canvasRect.width * dpr));
        const pxH = Math.max(1, Math.round(canvasRect.height * dpr));
        if (canvas.width !== pxW || canvas.height !== pxH) {
            canvas.width = pxW;
            canvas.height = pxH;
        }

        if (uploadedImage !== activeImage) {
            uploadWallpaperTexture(gl, texture, activeImage);
            uploadedImage = activeImage;
        }

        const canvasOriginX = canvasRect.left - rootRect.left;
        const canvasOriginY = canvasRect.top - rootRect.top;
        const opt = resolveGlassOpticalUniforms(currentIntensity, currentDark);

        gl.disable(gl.SCISSOR_TEST);
        gl.viewport(0, 0, pxW, pxH);
        gl.clearColor(0, 0, 0, 0);
        gl.clear(gl.COLOR_BUFFER_BIT);
        gl.enable(gl.SCISSOR_TEST);

        gl.useProgram(program);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.uniform1i(uniforms.tex, 0);
        gl.uniform2f(uniforms.viewport, rootRect.width, rootRect.height);
        gl.uniform2f(
            uniforms.texSize,
            activeImage.naturalWidth || activeImage.width,
            activeImage.naturalHeight || activeImage.height,
        );
        gl.uniform1f(uniforms.dpr, dpr);
        gl.uniform4f(uniforms.optScale, ...opt.optScale);
        gl.uniform4f(uniforms.optTone, ...opt.optTone);

        let drawnAny = false;
        for (const pill of pills) {
            const pr = pill.getBoundingClientRect();
            if (pr.width <= 0 || pr.height <= 0) continue;
            const radius = Math.max(
                0,
                Math.min(
                    readComputedRadius(pill, pr.height * 0.5),
                    Math.min(pr.width, pr.height) * 0.5,
                ),
            );
            const pillX = pr.left - rootRect.left;
            const pillY = pr.top - rootRect.top;

            const subX = pillX - canvasOriginX - LIQUID_GLASS_CANVAS_PAD;
            const subY = pillY - canvasOriginY - LIQUID_GLASS_CANVAS_PAD;
            const subW = pr.width + LIQUID_GLASS_CANVAS_PAD * 2;
            const subH = pr.height + LIQUID_GLASS_CANVAS_PAD * 2;

            const vx = Math.max(0, Math.floor(subX * dpr));
            const vyTop = Math.max(0, Math.floor(subY * dpr));
            const vxEnd = Math.min(pxW, Math.ceil((subX + subW) * dpr));
            const vyTopEnd = Math.min(pxH, Math.ceil((subY + subH) * dpr));
            const vw = vxEnd - vx;
            const vh = vyTopEnd - vyTop;
            if (vw <= 0 || vh <= 0) continue;
            const vy = pxH - vyTopEnd;

            gl.viewport(vx, vy, vw, vh);
            gl.scissor(vx, vy, vw, vh);
            gl.uniform4f(uniforms.pillRect, pillX, pillY, pr.width, pr.height);
            gl.uniform2f(
                uniforms.canvasOrigin,
                canvasOriginX + vx / dpr,
                canvasOriginY + vyTop / dpr,
            );
            gl.uniform2f(uniforms.canvasSize, vw / dpr, vh / dpr);
            gl.uniform1f(uniforms.radius, radius);
            gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
            drawnAny = true;
        }
        setSurfaceState(drawnAny, pills);
    };

    const scheduleDraw = () => {
        if (disposed || rafId) return;
        if (document.hidden) {
            draw();
            return;
        }
        rafId = requestAnimationFrame(draw);
    };

    const syncObservedPills = () => {
        if (!resizeObserver) return;
        const current = new Set(getPills());
        for (const oldEl of observedPills) {
            if (!current.has(oldEl)) {
                resizeObserver.unobserve(oldEl);
                delete oldEl.dataset.glassSurface;
            }
        }
        for (const el of current) {
            if (!observedPills.has(el)) {
                resizeObserver.observe(el);
            }
        }
        observedPills = current;
    };

    const syncSource = (src: string, darkMode: boolean, nextInt: number) => {
        currentSrc = src;
        currentDark = darkMode;
        currentIntensity = nextInt;
        if (webglUnavailable) {
            setSurfaceState(false);
            return;
        }
        const seq = ++loadSeq;
        void loadWallpaperImage(src).then((img) => {
            if (disposed || seq !== loadSeq) return;
            if (!img) {
                activeImage = null;
                setSurfaceState(false);
                return;
            }
            activeImage = img;
            scheduleDraw();
        });
    };

    const onContextLost = (event: Event) => {
        event.preventDefault();
        if (rafId) {
            cancelAnimationFrame(rafId);
            rafId = 0;
        }
        contextLost = true;
        program = null;
        texture = null;
        vertexBuffer = null;
        uniforms = null;
        uploadedImage = null;
        setSurfaceState(false);
    };
    const onContextRestored = () => {
        contextLost = false;
        scheduleDraw();
    };
    canvas.addEventListener("webglcontextlost", onContextLost);
    canvas.addEventListener("webglcontextrestored", onContextRestored);

    const resizeObserver =
        typeof ResizeObserver === "function"
            ? new ResizeObserver(() => scheduleDraw())
            : null;
    resizeObserver?.observe(rootEl);
    resizeObserver?.observe(hostEl);
    syncObservedPills();

    const onWindowResize = () => scheduleDraw();
    window.addEventListener("resize", onWindowResize);

    const onVisibilityChange = () => {
        if (!document.hidden) scheduleDraw();
    };
    document.addEventListener("visibilitychange", onVisibilityChange);

    const onA11yChange = () => {
        if (shouldDisableLiquidGlass(readGlassAccessibilityFlags())) {
            if (rafId) {
                cancelAnimationFrame(rafId);
                rafId = 0;
            }
            setSurfaceState(false);
        } else {
            scheduleDraw();
        }
    };
    const mediaQueries: MediaQueryList[] = [];
    if (typeof window.matchMedia === "function") {
        for (const query of [
            "(prefers-reduced-transparency: reduce)",
            "(prefers-contrast: more)",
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
        attributeFilter: ["data-reduce-transparency"],
    });

    if (initGL()) {
        syncSource(currentSrc, currentDark, currentIntensity);
    } else {
        setSurfaceState(false);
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
                scheduleDraw();
            }
        },
        syncPills() {
            if (disposed) return;
            syncObservedPills();
            scheduleDraw();
        },
        destroy() {
            disposed = true;
            if (rafId) {
                cancelAnimationFrame(rafId);
                rafId = 0;
            }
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
            setSurfaceState(false);
            canvas.remove();
        },
    };
}
