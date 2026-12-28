import {
    DEFAULT_GLASS_INTENSITY,
    GLASS_INTENSITY_MAX,
    normalizeGlassIntensity,
} from "@skynet/contracts";
import { readDocumentGlassIntensity } from "./glassMaterial";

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

export interface GlassDrawTarget {
    rect: RectLike;
    radius: number;
}

export interface LiquidGlassSurfaceCallbacks {
    onNeedsDraw: (reason: "image" | "restore" | "visible" | "env") => void;
    onDeactivate: () => void;
    onReduceMotionChange?: () => void;
}

export interface LiquidGlassSurfaceOptions {
    hostEl: HTMLElement;
    canvasAttr: string;
    canvasAttrValue?: string;
    prependCanvas?: boolean;
    watchReduceMotion?: boolean;
    watchRootStyle?: boolean;
    watchViewportIntersection?: boolean;
    callbacks: LiquidGlassSurfaceCallbacks;
}

export interface LiquidGlassRenderRequest {
    rootRect: RectLike;
    canvasRect: RectLike;
    dpr: number;
    dark: boolean;
    intensity: number;
    targets: GlassDrawTarget[];
    /** When true, uses explicit canvas buffer dimensions instead of deriving from canvasRect. */
    explicitBufferPx?: [number, number];
    /** When true, skips gl.scissor/sub-viewport slicing (used by Dock compact pre-reserved buffer). */
    singleFullViewport?: boolean;
    force?: boolean;
}

export interface LiquidGlassSurface {
    readonly canvas: HTMLCanvasElement;
    setSource(src: string): void;
    isBlocked(): boolean;
    isVisible(): boolean;
    isActive(): boolean;
    hasReadyImage(): boolean;
    render(req: LiquidGlassRenderRequest): boolean;
    hideCanvas(): void;
    invalidateFrame(): void;
    destroy(): void;
}

export interface LiquidGlassRegionHandle {
    update(opts: {
        backgroundSrc?: string;
        dark?: boolean;
        intensity?: number;
    }): void;
    /** Re-check geometry after React layout commits (position/alignment/gap/same-size swaps); skips GPU draw when unchanged. */
    syncLayout(): void;
    destroy(): void;
}

export interface AttachLiquidGlassRegionOptions {
    rootEl: HTMLElement;
    hostEl: HTMLElement;
    backgroundSrc: string;
    pillSelector?: string;
    /** Explicit dark mode override; omit to track document theme / prefers-color-scheme automatically. */
    dark?: boolean;
    /** Explicit intensity override (e.g. Settings preview draft or Desktop snapshot); omit to follow document preference. */
    intensity?: number;
    /** Enable viewport intersection gating (recommended for scrollable child-app regions). */
    watchViewportIntersection?: boolean;
}

/**
 * Active S1 optical parameters (unified E2 optics, zero dead/zeroed branches).
 * Calibrated against macOS 27 NSGlassEffectView .clear across 32px topbar capsules and 92px Dock,
 * combining short-side circular-lens refraction, decoupled corner refraction direction,
 * depth-modulated 25-tap Vogel blur, split luminance/chroma transfer, and integrated 1px Fresnel rim.
 * Single source of truth shared by production surfaces (Dock, Desktop topbar, child-app regions)
 * and the optical calibration toolchain.
 */
export const LIQUID_GLASS_ACTIVE_PARAMS = {
    // Short-side adaptive circular-lens bevel refraction + decoupled corner turn
    refractBandRatio: 0.356,
    refractBandMax: 20.0,
    refractPullRatio: 0.648,
    refractPullMax: 60.1,
    cornerBendRatio: 1.55,
    // Depth-modulated 25-tap Vogel disk blur in gamma space (zero extra taps)
    blurCore: 4.656,
    blurRimRatio: 0.9,
    blurTransEnd: 0.18,
    blurLowScale: 0.84,
    blurHaloK: 4.5,
    blurHazeRim: 0.5,
    blurHazeCenter: 0.76,
    blurGamma: 1.2018,
    // Split luminance transfer + chroma preservation (calibrated to macOS 27 Clear gray ramp)
    toneLift: 0.1255,
    toneGain: 0.953,
    sat: 1.06,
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

export const LIQUID_GLASS_PILL_SELECTOR = '[data-liquid-glass="true"]';

function lerp(a: number, b: number, t: number): number {
    return a + (b - a) * t;
}

/**
 * Calibrated continuous intensity mapping (0 = translucent -> 35 = default S1 -> 100 = dense frosted).
 * At DEFAULT_GLASS_INTENSITY (35), optScale = [1, 1, 1, 1] and optTone = [1, 1, frostLuma, 0],
 * guaranteeing bit-for-bit parity with the accepted unified S1 optical baseline.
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

export function readEffectiveDark(hostEl?: HTMLElement): boolean {
    if (hostEl) {
        if (
            typeof window !== "undefined" &&
            typeof window.getComputedStyle === "function"
        ) {
            const scheme = window
                .getComputedStyle(hostEl)
                .colorScheme?.trim()
                .toLowerCase();
            if (scheme === "dark") return true;
            if (scheme === "light") return false;
        }
        const scopedTheme =
            typeof hostEl.closest === "function"
                ? hostEl.closest<HTMLElement>("[data-theme]")?.dataset.theme
                : undefined;
        if (scopedTheme === "dark") return true;
        if (scopedTheme === "light") return false;
    }
    if (typeof document !== "undefined") {
        const theme = document.documentElement.dataset.theme;
        if (theme === "dark") return true;
        if (theme === "light") return false;
    }
    return Boolean(
        typeof window !== "undefined" &&
        typeof window.matchMedia === "function" &&
        window.matchMedia("(prefers-color-scheme: dark)").matches,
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
 * - "frozen" (production): bakes 25 optical constants into GLSL consts -> 10 runtime uniforms.
 * - "uniforms" (calibration): exposes all 25 optical symbols as uniform floats with identity intensity.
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

vec3 sampleBlurDepth(vec2 vp, float radiusPx, float deep) {
  vec3 center = fetchSample(vp);
  vec3 haloAcc = center;
  float haloW = 1.0;
  float highBlend = clamp((u_optScale.y - 1.0) / 0.65, 0.0, 1.0);
  float effRadius = radiusPx * mix(u_blurLowScale, 1.0, highBlend);
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * effRadius);
    float w = exp(-u_blurHaloK * rNorm * rNorm);
    haloAcc += fetchSample(vp + offset) * w;
    haloW += w;
  }
  vec3 halo = haloAcc / haloW;
  // Keeps bent rim strokes crisp while holding interior calm; converges to full Gaussian at high intensity (60..100).
  float baseHaze = mix(u_blurHazeRim, u_blurHazeCenter, clamp(deep, 0.0, 1.0));
  float hazeMix = mix(baseHaze, 1.0, highBlend);
  return safePow3(clamp(mix(center, halo, hazeMix), 0.0, 1.0), 1.0 / u_blurGamma);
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
  float shorter = min(u_pillRect.z, u_pillRect.w);
  float bevelW = min(u_refractBandMax, max(shorter * u_refractBandRatio, 2.0));
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float lensProfile = 1.0 - sqrt(max(u * (2.0 - u), 0.0));
  float maxPull = min(u_refractPullMax, shorter * u_refractPullRatio);
  float pullPx = maxPull * lensProfile * u_optScale.x;
  // Decoupled earlier-turning corner refraction direction; preserves outer SDF mask and specular rim normal.
  float bendR = min(u_cornerBendRatio * u_radius, min(halfSize.x, halfSize.y));
  vec2 bendQ = abs(p) - max(halfSize - vec2(bendR), vec2(0.0));
  vec2 bendN = (min(bendQ.x, bendQ.y) <= 1e-5)
    ? n
    : normalize(bendQ) * vec2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);
  vec2 refractOffset = -bendN * pullPx;

  float blurT = smoothstep(0.0, max(u_blurTransEnd, 0.05), u);
  float blurCoreEff = u_blurCore * u_optScale.y;
  float blurRadius = mix(blurCoreEff * clamp(u_blurRimRatio, 0.1, 1.0), blurCoreEff, blurT);
  float deepNorm = clamp((distIn + pullPx) / max(min(halfSize.x, halfSize.y), 1.0), 0.0, 1.0);
  vec3 refracted = sampleBlurDepth(vp + refractOffset, blurRadius, deepNorm);

  float refLuma = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float outLuma = u_toneLift * u_optTone.y + u_toneGain * u_optTone.x * refLuma;
  vec3 glass = clamp(vec3(outLuma) + (refracted - vec3(refLuma)) * (u_sat * u_optScale.z), 0.0, 1.0);
  glass = mix(glass, vec3(u_optTone.z), clamp(u_optTone.w, 0.0, 1.0));

  float nyDir = safePow(abs(n.y), max(u_rimDirExp, 0.5));
  float vertGain = mix(u_rimTop, u_rimBot, smoothstep(-0.30, 0.30, n.y));
  float diagCatch = safePow(max(0.0, dot(n, normalize(vec2(-0.707, -0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, 0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, -0.707)))), 2.6) * 0.35
                  + safePow(max(0.0, dot(n, normalize(vec2(-0.707, 0.707)))), 2.6) * 0.35;
  float lumAdapt = mix(u_rimLumMin, u_rimLumMax, smoothstep(0.0, 0.75, refLuma));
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

interface RetainedGlassImage {
    refs: number;
    ready: HTMLImageElement | null;
    promise: Promise<HTMLImageElement | null> | null;
}

const retainedGlassImages = new Map<string, RetainedGlassImage>();

function retainGlassImageSrc(src: string): RetainedGlassImage | null {
    if (!src) return null;
    let entry = retainedGlassImages.get(src);
    if (!entry) {
        entry = { refs: 0, ready: null, promise: null };
        retainedGlassImages.set(src, entry);
    }
    entry.refs += 1;
    return entry;
}

function releaseGlassImageSrc(src: string): void {
    if (!src) return;
    const entry = retainedGlassImages.get(src);
    if (!entry) return;
    entry.refs -= 1;
    if (entry.refs <= 0) {
        entry.ready = null;
        entry.promise = null;
        retainedGlassImages.delete(src);
    }
}

function loadRetainedGlassImage(src: string): Promise<HTMLImageElement | null> {
    if (!src) return Promise.resolve(null);
    const entry = retainedGlassImages.get(src);
    if (!entry) return Promise.resolve(null);
    if (entry.ready) return Promise.resolve(entry.ready);
    if (entry.promise) return entry.promise;
    const promise = new Promise<HTMLImageElement | null>((resolve) => {
        const img = new Image();
        img.decoding = "async";
        img.onload = () => {
            if (retainedGlassImages.get(src) !== entry || entry.refs <= 0) {
                resolve(null);
                return;
            }
            entry.ready = img;
            resolve(img);
        };
        img.onerror = () => {
            if (retainedGlassImages.get(src) === entry) {
                entry.ready = null;
                entry.promise = null;
            }
            resolve(null);
        };
        img.src = src;
    });
    entry.promise = promise;
    return promise;
}

/** Diagnostic counter for active reference-counted background image entries (drops to 0 once all regions unmount). */
export function getRetainedGlassImageCount(): number {
    return retainedGlassImages.size;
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

function createLiquidGlassProgram(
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

function bindFullscreenQuad(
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

function resolveCoreUniformLocations(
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

function createGlassTexture(gl: WebGLRenderingContext): WebGLTexture | null {
    const texture = gl.createTexture();
    if (!texture) return null;
    gl.bindTexture(gl.TEXTURE_2D, texture);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    return texture;
}

function uploadGlassTexture(
    gl: WebGLRenderingContext,
    texture: WebGLTexture,
    image: HTMLImageElement,
): boolean {
    try {
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, 0);
        gl.texImage2D(
            gl.TEXTURE_2D,
            0,
            gl.RGBA,
            gl.RGBA,
            gl.UNSIGNED_BYTE,
            image,
        );
        return true;
    } catch {
        return false;
    }
}

interface DrawnFrameKey {
    pxW: number;
    pxH: number;
    dpr: number;
    image: HTMLImageElement;
    dark: boolean;
    intensity: number;
    rootW: number;
    rootH: number;
    canvasOriginX: number;
    canvasOriginY: number;
    canvasW: number;
    canvasH: number;
    rects: number[];
}

function frameKeyNearEqual(a: DrawnFrameKey, b: DrawnFrameKey): boolean {
    if (
        a.pxW !== b.pxW ||
        a.pxH !== b.pxH ||
        a.dpr !== b.dpr ||
        a.image !== b.image ||
        a.dark !== b.dark ||
        a.intensity !== b.intensity ||
        a.rects.length !== b.rects.length
    ) {
        return false;
    }
    const eps = 0.005;
    if (
        Math.abs(a.rootW - b.rootW) >= eps ||
        Math.abs(a.rootH - b.rootH) >= eps ||
        Math.abs(a.canvasOriginX - b.canvasOriginX) >= eps ||
        Math.abs(a.canvasOriginY - b.canvasOriginY) >= eps ||
        Math.abs(a.canvasW - b.canvasW) >= eps ||
        Math.abs(a.canvasH - b.canvasH) >= eps
    ) {
        return false;
    }
    for (let i = 0; i < a.rects.length; i++) {
        if (Math.abs(a.rects[i] - b.rects[i]) >= eps) return false;
    }
    return true;
}

function isRectInViewport(rect: RectLike): boolean {
    if (typeof window === "undefined") return true;
    if (rect.width <= 0 || rect.height <= 0) return false;
    const vw = window.innerWidth || 1280;
    const vh = window.innerHeight || 800;
    return (
        rect.left < vw &&
        rect.left + rect.width > 0 &&
        rect.top < vh &&
        rect.top + rect.height > 0
    );
}

/**
 * Unified local WebGL S1 surface engine shared across Dock, desktop topbar, and `<LiquidGlassRegion>`.
 * Owns ONE implementation of lazy WebGL init, image loading, texture dedup/error handling,
 * uniform binding, clipped multi/single-target rendering, context loss/restore, a11y, visibility,
 * viewport intersection, and deterministic teardown.
 */
export function createLiquidGlassSurface(
    options: LiquidGlassSurfaceOptions,
): LiquidGlassSurface {
    const {
        hostEl,
        canvasAttr,
        canvasAttrValue = "true",
        prependCanvas = false,
        watchReduceMotion = false,
        watchRootStyle = false,
        watchViewportIntersection = false,
        callbacks,
    } = options;

    const canvas = document.createElement("canvas");
    canvas.setAttribute(canvasAttr, canvasAttrValue);
    canvas.setAttribute("aria-hidden", "true");
    canvas.style.display = "none";
    if (prependCanvas) hostEl.prepend(canvas);
    else hostEl.append(canvas);

    let gl: WebGLRenderingContext | null = null;
    let program: WebGLProgram | null = null;
    let texture: WebGLTexture | null = null;
    let vertexBuffer: WebGLBuffer | null = null;
    let uniforms: CoreUniformLocations | null = null;

    let currentSrc = "";
    let retainedSrc = "";
    let activeImage: HTMLImageElement | null = null;
    let uploadedImage: HTMLImageElement | null = null;
    let failedUploadSrc: string | null = null;
    let loadSeq = 0;
    let imageRequestedForSrc = "";

    let disposed = false;
    let contextLost = false;
    let webglUnavailable = false;
    let inViewport = true;
    let hasDrawnActive = false;
    let lastFrame: DrawnFrameKey | null = null;

    const isBlocked = () =>
        disposed ||
        webglUnavailable ||
        contextLost ||
        shouldDisableLiquidGlass(readGlassAccessibilityFlags());

    const isVisible = () =>
        !disposed &&
        !(typeof document !== "undefined" && document.hidden) &&
        (!watchViewportIntersection || inViewport);

    const hideCanvas = () => {
        canvas.style.display = "none";
        hasDrawnActive = false;
        lastFrame = null;
    };

    const ensureImageRequested = () => {
        if (
            disposed ||
            !currentSrc ||
            isBlocked() ||
            !isVisible() ||
            failedUploadSrc === currentSrc
        ) {
            return;
        }
        const ready = retainedGlassImages.get(currentSrc)?.ready ?? null;
        if (ready) {
            activeImage = ready;
            imageRequestedForSrc = currentSrc;
            return;
        }
        if (imageRequestedForSrc === currentSrc) return;
        imageRequestedForSrc = currentSrc;
        const seq = ++loadSeq;
        const requestedSrc = currentSrc;
        void loadRetainedGlassImage(requestedSrc).then((img) => {
            if (disposed || seq !== loadSeq || currentSrc !== requestedSrc) {
                return;
            }
            if (!img) {
                activeImage = null;
                hideCanvas();
                callbacks.onDeactivate();
                return;
            }
            activeImage = img;
            if (!isBlocked() && isVisible()) {
                callbacks.onNeedsDraw("image");
            }
        });
    };

    const ensureGL = (): boolean => {
        if (isBlocked() || !isVisible()) return false;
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
            texture = createGlassTexture(gl);
            if (!texture) {
                webglUnavailable = true;
                return false;
            }
            uploadedImage = null;
        }
        return true;
    };

    const setSource = (src: string) => {
        if (disposed) return;
        if (src === currentSrc) {
            if (!activeImage) ensureImageRequested();
            return;
        }
        const prevRetained = retainedSrc;
        if (src) retainGlassImageSrc(src);
        retainedSrc = src;
        if (prevRetained) releaseGlassImageSrc(prevRetained);

        currentSrc = src;
        imageRequestedForSrc = "";
        if (failedUploadSrc !== src) {
            failedUploadSrc = null;
        }
        lastFrame = null;
        const ready = src
            ? (retainedGlassImages.get(src)?.ready ?? null)
            : null;
        if (ready) {
            activeImage = ready;
            imageRequestedForSrc = src;
        } else {
            // Never retain stale refraction pixels from the previous background while the new image loads.
            activeImage = null;
            hideCanvas();
            callbacks.onDeactivate();
            ensureImageRequested();
        }
    };

    const render = (req: LiquidGlassRenderRequest): boolean => {
        if (isBlocked() || !isVisible()) {
            if (isBlocked()) {
                hideCanvas();
                callbacks.onDeactivate();
            }
            return false;
        }
        if (req.targets.length === 0 || failedUploadSrc === currentSrc) {
            hideCanvas();
            callbacks.onDeactivate();
            return false;
        }
        if (!activeImage) {
            ensureImageRequested();
            return false;
        }
        if (
            req.rootRect.width <= 0 ||
            req.rootRect.height <= 0 ||
            req.canvasRect.width <= 0 ||
            req.canvasRect.height <= 0
        ) {
            hideCanvas();
            callbacks.onDeactivate();
            return false;
        }
        if (watchViewportIntersection && !isRectInViewport(req.canvasRect)) {
            if (!hasDrawnActive) canvas.style.display = "none";
            return false;
        }

        const dpr = Math.min(Math.max(req.dpr || 1, 1), 3);
        const pxW = req.explicitBufferPx
            ? req.explicitBufferPx[0]
            : Math.max(1, Math.round(req.canvasRect.width * dpr));
        const pxH = req.explicitBufferPx
            ? req.explicitBufferPx[1]
            : Math.max(1, Math.round(req.canvasRect.height * dpr));
        const canvasOriginX = req.canvasRect.left - req.rootRect.left;
        const canvasOriginY = req.canvasRect.top - req.rootRect.top;
        const normIntensity = normalizeGlassIntensity(req.intensity);

        const rectsKey: number[] = [];
        const validTargets: Array<{
            pillX: number;
            pillY: number;
            pillW: number;
            pillH: number;
            radius: number;
        }> = [];
        for (const t of req.targets) {
            if (t.rect.width <= 0 || t.rect.height <= 0) continue;
            const pillX = t.rect.left - req.rootRect.left;
            const pillY = t.rect.top - req.rootRect.top;
            const radius = Math.max(
                0,
                Math.min(t.radius, Math.min(t.rect.width, t.rect.height) * 0.5),
            );
            validTargets.push({
                pillX,
                pillY,
                pillW: t.rect.width,
                pillH: t.rect.height,
                radius,
            });
            rectsKey.push(pillX, pillY, t.rect.width, t.rect.height, radius);
        }
        if (validTargets.length === 0) {
            hideCanvas();
            callbacks.onDeactivate();
            return false;
        }

        const nextFrame: DrawnFrameKey = {
            pxW,
            pxH,
            dpr,
            image: activeImage,
            dark: req.dark,
            intensity: normIntensity,
            rootW: req.rootRect.width,
            rootH: req.rootRect.height,
            canvasOriginX,
            canvasOriginY,
            canvasW: req.canvasRect.width,
            canvasH: req.canvasRect.height,
            rects: rectsKey,
        };

        if (
            !req.force &&
            lastFrame &&
            canvas.style.display !== "none" &&
            canvas.width === pxW &&
            canvas.height === pxH &&
            frameKeyNearEqual(lastFrame, nextFrame)
        ) {
            return false;
        }

        if (!ensureGL() || !gl || !program || !texture || !uniforms) {
            hideCanvas();
            callbacks.onDeactivate();
            return false;
        }

        if (canvas.width !== pxW || canvas.height !== pxH) {
            canvas.width = pxW;
            canvas.height = pxH;
        }

        if (uploadedImage !== activeImage) {
            const ok = uploadGlassTexture(gl, texture, activeImage);
            if (!ok) {
                failedUploadSrc = currentSrc;
                uploadedImage = null;
                hideCanvas();
                callbacks.onDeactivate();
                return false;
            }
            uploadedImage = activeImage;
        }

        const opt = resolveGlassOpticalUniforms(normIntensity, req.dark);

        gl.disable(gl.SCISSOR_TEST);
        gl.viewport(0, 0, pxW, pxH);
        gl.clearColor(0, 0, 0, 0);
        gl.clear(gl.COLOR_BUFFER_BIT);

        gl.useProgram(program);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.uniform1i(uniforms.tex, 0);
        gl.uniform2f(
            uniforms.viewport,
            req.rootRect.width,
            req.rootRect.height,
        );
        gl.uniform2f(
            uniforms.texSize,
            activeImage.naturalWidth || activeImage.width,
            activeImage.naturalHeight || activeImage.height,
        );
        gl.uniform1f(uniforms.dpr, dpr);
        gl.uniform4f(uniforms.optScale, ...opt.optScale);
        gl.uniform4f(uniforms.optTone, ...opt.optTone);

        let drawnAny = false;
        if (req.singleFullViewport && validTargets.length === 1) {
            const t = validTargets[0];
            gl.uniform4f(uniforms.pillRect, t.pillX, t.pillY, t.pillW, t.pillH);
            gl.uniform2f(uniforms.canvasOrigin, canvasOriginX, canvasOriginY);
            gl.uniform2f(
                uniforms.canvasSize,
                req.canvasRect.width,
                req.canvasRect.height,
            );
            gl.uniform1f(uniforms.radius, t.radius);
            gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
            drawnAny = true;
        } else {
            gl.enable(gl.SCISSOR_TEST);
            for (const t of validTargets) {
                const subX = t.pillX - canvasOriginX - LIQUID_GLASS_CANVAS_PAD;
                const subY = t.pillY - canvasOriginY - LIQUID_GLASS_CANVAS_PAD;
                const subW = t.pillW + LIQUID_GLASS_CANVAS_PAD * 2;
                const subH = t.pillH + LIQUID_GLASS_CANVAS_PAD * 2;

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
                gl.uniform4f(
                    uniforms.pillRect,
                    t.pillX,
                    t.pillY,
                    t.pillW,
                    t.pillH,
                );
                gl.uniform2f(
                    uniforms.canvasOrigin,
                    canvasOriginX + vx / dpr,
                    canvasOriginY + vyTop / dpr,
                );
                gl.uniform2f(uniforms.canvasSize, vw / dpr, vh / dpr);
                gl.uniform1f(uniforms.radius, t.radius);
                gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
                drawnAny = true;
            }
            gl.disable(gl.SCISSOR_TEST);
        }

        if (drawnAny) {
            canvas.style.display = "";
            hasDrawnActive = true;
            lastFrame = nextFrame;
        } else {
            hideCanvas();
            callbacks.onDeactivate();
        }
        return drawnAny;
    };

    const onContextLost = (event: Event) => {
        event.preventDefault();
        contextLost = true;
        program = null;
        texture = null;
        vertexBuffer = null;
        uniforms = null;
        uploadedImage = null;
        hideCanvas();
        callbacks.onDeactivate();
    };
    const onContextRestored = () => {
        contextLost = false;
        failedUploadSrc = null;
        lastFrame = null;
        ensureImageRequested();
        if (!isBlocked() && isVisible()) {
            callbacks.onNeedsDraw("restore");
        }
    };
    canvas.addEventListener("webglcontextlost", onContextLost);
    canvas.addEventListener("webglcontextrestored", onContextRestored);

    const onVisibilityChange = () => {
        if (document.hidden) {
            return;
        }
        ensureImageRequested();
        if (!isBlocked() && isVisible()) {
            callbacks.onNeedsDraw("visible");
        }
    };
    document.addEventListener("visibilitychange", onVisibilityChange);

    const onEnvChange = () => {
        if (watchReduceMotion) {
            callbacks.onReduceMotionChange?.();
        }
        if (isBlocked()) {
            hideCanvas();
            callbacks.onDeactivate();
        } else {
            ensureImageRequested();
            if (isVisible()) {
                callbacks.onNeedsDraw("env");
            }
        }
    };

    const mediaQueries: MediaQueryList[] = [];
    if (
        typeof window !== "undefined" &&
        typeof window.matchMedia === "function"
    ) {
        const queries = [
            "(prefers-reduced-transparency: reduce)",
            "(prefers-contrast: more)",
            "(prefers-color-scheme: dark)",
        ];
        if (watchReduceMotion) {
            queries.push("(prefers-reduced-motion: reduce)");
        }
        for (const q of queries) {
            const mq = window.matchMedia(q);
            mq.addEventListener("change", onEnvChange);
            mediaQueries.push(mq);
        }
    }

    const attrFilter = [
        "data-reduce-transparency",
        "data-theme",
        "data-glass-intensity",
    ];
    if (watchReduceMotion) attrFilter.push("data-reduce-motion");
    if (watchRootStyle) attrFilter.push("style");

    const rootAttrObserver =
        typeof MutationObserver === "function"
            ? new MutationObserver(onEnvChange)
            : null;
    rootAttrObserver?.observe(document.documentElement, {
        attributes: true,
        attributeFilter: attrFilter,
    });

    const onWindowResize = () => {
        if (!isBlocked() && isVisible()) {
            callbacks.onNeedsDraw("env");
        }
    };
    window.addEventListener("resize", onWindowResize);

    const intersectionObserver =
        watchViewportIntersection && typeof IntersectionObserver === "function"
            ? new IntersectionObserver((entries) => {
                  const visible = entries.some((e) => e.isIntersecting);
                  if (visible === inViewport) return;
                  inViewport = visible;
                  if (visible && !isBlocked() && !document.hidden) {
                      ensureImageRequested();
                      callbacks.onNeedsDraw("visible");
                  }
              })
            : null;
    intersectionObserver?.observe(hostEl);

    return {
        canvas,
        setSource,
        isBlocked,
        isVisible,
        isActive: () => hasDrawnActive,
        hasReadyImage: () => activeImage !== null,
        render,
        hideCanvas,
        invalidateFrame: () => {
            lastFrame = null;
        },
        destroy() {
            disposed = true;
            rootAttrObserver?.disconnect();
            intersectionObserver?.disconnect();
            window.removeEventListener("resize", onWindowResize);
            document.removeEventListener(
                "visibilitychange",
                onVisibilityChange,
            );
            for (const mq of mediaQueries) {
                mq.removeEventListener("change", onEnvChange);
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
            if (retainedSrc) {
                releaseGlassImageSrc(retainedSrc);
                retainedSrc = "";
            }
            gl = null;
            program = null;
            texture = null;
            vertexBuffer = null;
            uniforms = null;
            uploadedImage = null;
            activeImage = null;
            canvas.remove();
        },
    };
}

/**
 * Shared multi-capsule regional S1 controller used by both `<LiquidGlassRegion>` and the host desktop topbar.
 * - Auto-discovers `[data-liquid-glass="true"]` capsules inside `hostEl` via a single childList MutationObserver
 *   and single ResizeObserver (zero manual `syncPills()` plumbing).
 * - Coalesces updates into at most 1 rAF per frame; executes 0 draws when hidden, off-screen, solid-degraded, or unchanged.
 */
export function attachLiquidGlassRegion(
    options: AttachLiquidGlassRegionOptions,
): LiquidGlassRegionHandle {
    const {
        rootEl,
        hostEl,
        pillSelector = LIQUID_GLASS_PILL_SELECTOR,
        watchViewportIntersection = false,
    } = options;

    let darkOverride: boolean | undefined = options.dark;
    let intensityOverride: number | undefined = options.intensity;
    let disposed = false;
    let rafId = 0;
    let observedEls = new Set<Element>();

    const getPills = () =>
        Array.from(hostEl.querySelectorAll<HTMLElement>(pillSelector));

    const clearMarkers = (pills?: HTMLElement[]) => {
        delete hostEl.dataset.glassRegionActive;
        for (const pill of pills ?? getPills()) {
            delete pill.dataset.glassSurface;
        }
    };

    const setActiveMarkers = (pills: HTMLElement[]) => {
        hostEl.dataset.glassRegionActive = "webgl";
        for (const pill of pills) {
            pill.dataset.glassSurface = "webgl";
        }
    };

    let surface: LiquidGlassSurface;

    const draw = () => {
        rafId = 0;
        if (disposed || !surface.isVisible()) return;
        const pills = getPills();
        if (surface.isBlocked() || pills.length === 0) {
            surface.hideCanvas();
            clearMarkers(pills);
            return;
        }
        if (!surface.hasReadyImage()) {
            return;
        }

        // Measure canvas box while unhidden (inline display="") so layout rect is live;
        // if draw skips or fails, render() hides it cleanly.
        const wasHidden = surface.canvas.style.display === "none";
        if (wasHidden) {
            surface.canvas.style.display = "";
        }
        const rootRect = rootEl.getBoundingClientRect();
        const canvasRect = surface.canvas.getBoundingClientRect();
        if (
            rootRect.width <= 0 ||
            rootRect.height <= 0 ||
            canvasRect.width <= 0 ||
            canvasRect.height <= 0
        ) {
            surface.hideCanvas();
            clearMarkers(pills);
            return;
        }

        const targets: GlassDrawTarget[] = [];
        const drawnPills: HTMLElement[] = [];
        for (const pill of pills) {
            const rect = pill.getBoundingClientRect();
            if (rect.width <= 0 || rect.height <= 0) continue;
            targets.push({
                rect,
                radius: readComputedRadius(pill, rect.height * 0.5),
            });
            drawnPills.push(pill);
        }

        const effectiveDark = darkOverride ?? readEffectiveDark(hostEl);
        const effectiveIntensity =
            intensityOverride !== undefined
                ? normalizeGlassIntensity(intensityOverride)
                : readDocumentGlassIntensity();

        const drew = surface.render({
            rootRect,
            canvasRect,
            dpr: window.devicePixelRatio || 1,
            dark: effectiveDark,
            intensity: effectiveIntensity,
            targets,
            force: wasHidden,
        });

        if (drew || (surface.isActive() && drawnPills.length > 0)) {
            setActiveMarkers(drawnPills);
        } else {
            surface.hideCanvas();
            clearMarkers(pills);
        }
    };

    const scheduleDraw = () => {
        if (disposed || rafId || !surface.isVisible()) return;
        rafId = requestAnimationFrame(draw);
    };

    surface = createLiquidGlassSurface({
        hostEl,
        canvasAttr: "data-liquid-glass-canvas",
        canvasAttrValue: "true",
        prependCanvas: false,
        watchReduceMotion: false,
        watchRootStyle: true,
        watchViewportIntersection,
        callbacks: {
            onNeedsDraw: () => scheduleDraw(),
            onDeactivate: () => {
                if (rafId) {
                    cancelAnimationFrame(rafId);
                    rafId = 0;
                }
                clearMarkers();
            },
        },
    });

    const resizeObserver =
        typeof ResizeObserver === "function"
            ? new ResizeObserver(() => scheduleDraw())
            : null;

    const syncObservedElements = () => {
        if (!resizeObserver) return;
        const next = new Set<Element>([rootEl, hostEl]);
        for (const child of Array.from(hostEl.children)) {
            if (child !== surface.canvas) next.add(child);
        }
        const currentPills = getPills();
        for (const pill of currentPills) {
            next.add(pill);
        }
        for (const oldEl of observedEls) {
            if (!next.has(oldEl)) {
                resizeObserver.unobserve(oldEl);
                if (oldEl instanceof HTMLElement) {
                    delete oldEl.dataset.glassSurface;
                }
            }
        }
        for (const el of next) {
            if (!observedEls.has(el)) {
                resizeObserver.observe(el);
            }
        }
        observedEls = next;
    };

    const isOwnCanvasMutation = (record: MutationRecord): boolean => {
        if (record.target === surface.canvas) return true;
        if (record.type === "childList") {
            const added = Array.from(record.addedNodes);
            const removed = Array.from(record.removedNodes);
            const all = [...added, ...removed];
            return all.length > 0 && all.every((n) => n === surface.canvas);
        }
        return false;
    };

    const childObserver =
        typeof MutationObserver === "function"
            ? new MutationObserver((records) => {
                  if (records.every(isOwnCanvasMutation)) return;
                  if (records.some((r) => r.type === "childList")) {
                      syncObservedElements();
                  }
                  scheduleDraw();
              })
            : null;
    childObserver?.observe(hostEl, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ["class", "style"],
    });

    syncObservedElements();
    surface.setSource(options.backgroundSrc);
    scheduleDraw();

    return {
        update(next) {
            if (disposed) return;
            let changed = false;
            if (next.dark !== undefined && next.dark !== darkOverride) {
                darkOverride = next.dark;
                changed = true;
            }
            if ("intensity" in next && next.intensity !== intensityOverride) {
                intensityOverride = next.intensity;
                changed = true;
            }
            if (next.backgroundSrc !== undefined) {
                surface.setSource(next.backgroundSrc);
                changed = true;
            }
            if (changed) {
                scheduleDraw();
            }
        },
        syncLayout() {
            if (disposed) return;
            syncObservedElements();
            scheduleDraw();
        },
        destroy() {
            disposed = true;
            if (rafId) {
                cancelAnimationFrame(rafId);
                rafId = 0;
            }
            childObserver?.disconnect();
            resizeObserver?.disconnect();
            observedEls.clear();
            clearMarkers();
            surface.destroy();
        },
    };
}
