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

export interface DockGlassOpticalParams {
    // Contour geometry
    cornerExp: number;
    // 2D bevel refraction (zero center magnification)
    bevelW: number;
    refractA: number;
    refractExpA: number;
    refractB: number;
    refractExpB: number;
    cornerRefractScale: number;
    dispStrength: number;
    dispExp: number;
    // Dual two-component blur kernel (full 25-tap Vogel disk, exact-identity gamma space)
    blurCore: number;
    blurRimRatio: number;
    blurGaussK: number;
    blurTailAmt: number;
    blurTailK: number;
    blurTransEnd: number;
    blurGamma: number;
    // Optical body tone transfer & color preservation
    sat: number;
    toneLift0: number;
    toneLiftMid: number;
    toneLiftHi: number;
    toneGain: number;
    topSheenAmt: number;
    // Two-scale additive Fresnel rim, inner bevel caustic, outer edge & flank absorption
    rimDirExp: number;
    rimWidth: number;
    rimTop: number;
    rimBot: number;
    rimFlank: number;
    rimDiag: number;
    rimLumMin: number;
    rimLumMax: number;
    rimColorMix: number;
    sheenWidth: number;
    sheenAmt: number;
    outerDark: number;
    wallDark: number;
    // External floating shadow
    shadowSoft: number;
    shadowTight: number;
    shadowDecay: number;
    shadowYOffset: number;
}

export const DOCK_GLASS_PARAM_KEYS: readonly (keyof DockGlassOpticalParams)[] =
    [
        "cornerExp",
        "bevelW",
        "refractA",
        "refractExpA",
        "refractB",
        "refractExpB",
        "cornerRefractScale",
        "dispStrength",
        "dispExp",
        "blurCore",
        "blurRimRatio",
        "blurGaussK",
        "blurTailAmt",
        "blurTailK",
        "blurTransEnd",
        "blurGamma",
        "sat",
        "toneLift0",
        "toneLiftMid",
        "toneLiftHi",
        "toneGain",
        "topSheenAmt",
        "rimDirExp",
        "rimWidth",
        "rimTop",
        "rimBot",
        "rimFlank",
        "rimDiag",
        "rimLumMin",
        "rimLumMax",
        "rimColorMix",
        "sheenWidth",
        "sheenAmt",
        "outerDark",
        "wallDark",
        "shadowSoft",
        "shadowTight",
        "shadowDecay",
        "shadowYOffset",
    ] as const;

// Initial physics-informed seed before automated calibration.
export const DOCK_GLASS_INITIAL_PARAMS: DockGlassOpticalParams = {
    cornerExp: 2.0,
    bevelW: 18.0,
    refractA: 20.0,
    refractExpA: 2.2,
    refractB: 20.0,
    refractExpB: 5.5,
    cornerRefractScale: 0.95,
    dispStrength: 0.0,
    dispExp: 3.0,
    blurCore: 4.8,
    blurRimRatio: 0.42,
    blurGaussK: 7.5,
    blurTailAmt: 0.22,
    blurTailK: 1.6,
    blurTransEnd: 0.55,
    blurGamma: 1.5,
    sat: 1.11,
    toneLift0: 0.138,
    toneLiftMid: -0.015,
    toneLiftHi: 0.16,
    toneGain: 1.06,
    topSheenAmt: 0.0,
    rimDirExp: 3.6,
    rimWidth: 0.58,
    rimTop: 0.46,
    rimBot: 0.46,
    rimFlank: 0.0,
    rimDiag: 0.06,
    rimLumMin: 0.9,
    rimLumMax: 1.15,
    rimColorMix: 0.0,
    sheenWidth: 2.2,
    sheenAmt: 0.08,
    outerDark: 0.0,
    wallDark: 0.0,
    shadowSoft: 0.0,
    shadowTight: 0.0,
    shadowDecay: 0.16,
    shadowYOffset: 2.5,
};

// Active optical params used by production Dock (Round-3 2x Retina auto-calibrated against macOS 27 NSGlassEffectView .clear).
export const DOCK_GLASS_ACTIVE_PARAMS: DockGlassOpticalParams = {
    cornerExp: 2.0,
    bevelW: 20.76,
    refractA: 26.48,
    refractExpA: 2.067,
    refractB: 23.3744,
    refractExpB: 5.5384,
    cornerRefractScale: 1.031,
    dispStrength: 0.0,
    dispExp: 3.0,
    blurCore: 4.656,
    blurRimRatio: 0.9,
    blurGaussK: 12.815,
    blurTailAmt: 0.2257,
    blurTailK: 1.6314,
    blurTransEnd: 0.18,
    blurGamma: 1.2018,
    sat: 1.0833,
    toneLift0: 0.153,
    toneLiftMid: -0.075,
    toneLiftHi: 0.1776,
    toneGain: 1.06,
    topSheenAmt: 0.0018,
    rimDirExp: 4.8683,
    rimWidth: 0.58,
    rimTop: 0.46,
    rimBot: 0.5022,
    rimFlank: 0.0,
    rimDiag: 0.1816,
    rimLumMin: 0.9,
    rimLumMax: 0.9845,
    rimColorMix: 0.0,
    sheenWidth: 2.4002,
    sheenAmt: 0.08,
    outerDark: 0.0,
    wallDark: 0.0,
    shadowSoft: 0.0,
    shadowTight: 0.0,
    shadowDecay: 0.16,
    shadowYOffset: 2.5,
};

export const DOCK_GLASS_SHADOW_PAD = 28;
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
    radiusPx = DEFAULT_DOCK_RADIUS,
    padPx = DOCK_GLASS_SHADOW_PAD,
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
    const maxRadius = Math.min(pillW, pillH) * 0.5;
    const safeRadius =
        Number.isFinite(radiusPx) && radiusPx > 0
            ? Math.min(radiusPx, maxRadius)
            : Math.min(DEFAULT_DOCK_RADIUS, maxRadius);
    return {
        viewportW: rootRect.width,
        viewportH: rootRect.height,
        pillX,
        pillY,
        pillW,
        pillH,
        radius: safeRadius,
        canvasOriginX: pillX - padPx,
        canvasOriginY: pillY - padPx,
        canvasW: pillW + padPx * 2,
        canvasH: pillH + padPx * 2,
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

// Parameterized Physical SDF Liquid Glass fragment shader (GLSL ES 1.00 UB-free).
// Single source of truth shared verbatim between production Dock and optical calibration harness.
export const DOCK_GLASS_FRAGMENT_SHADER = `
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

uniform float u_cornerExp;
uniform float u_bevelW;
uniform float u_refractA;
uniform float u_refractExpA;
uniform float u_refractB;
uniform float u_refractExpB;
uniform float u_cornerRefractScale;
uniform float u_dispStrength;
uniform float u_dispExp;

uniform float u_blurCore;
uniform float u_blurRimRatio;
uniform float u_blurGaussK;
uniform float u_blurTailAmt;
uniform float u_blurTailK;
uniform float u_blurTransEnd;
uniform float u_blurGamma;

uniform float u_sat;
uniform float u_toneLift0;
uniform float u_toneLiftMid;
uniform float u_toneLiftHi;
uniform float u_toneGain;
uniform float u_topSheenAmt;

uniform float u_rimDirExp;
uniform float u_rimWidth;
uniform float u_rimTop;
uniform float u_rimBot;
uniform float u_rimFlank;
uniform float u_rimDiag;
uniform float u_rimLumMin;
uniform float u_rimLumMax;
uniform float u_rimColorMix;
uniform float u_sheenWidth;
uniform float u_sheenAmt;
uniform float u_outerDark;
uniform float u_wallDark;

uniform float u_shadowSoft;
uniform float u_shadowTight;
uniform float u_shadowDecay;
uniform float u_shadowYOffset;

float safePow(float base, float expVal) {
  return base > 1e-6 ? pow(base, expVal) : 0.0;
}

vec3 safePow3(vec3 v, float expVal) {
  return vec3(
    safePow(v.r, expVal),
    safePow(v.g, expVal),
    safePow(v.b, expVal)
  );
}

float smoothstepDown(float low, float high, float x) {
  return 1.0 - smoothstep(low, high, x);
}

float sq(float x) {
  return x * x;
}

float sdSquircleBox(vec2 p, vec2 halfSize, float r, float pExp) {
  float cr = min(r, min(halfSize.x, halfSize.y));
  vec2 inner = max(halfSize - vec2(cr), vec2(0.0));
  vec2 q = abs(p) - inner;
  vec2 pos = max(q, vec2(0.0));
  float cornerSum = safePow(pos.x, pExp) + safePow(pos.y, pExp);
  float cornerDist = safePow(cornerSum, 1.0 / pExp);
  float insideDist = min(max(q.x, q.y), 0.0);
  return cornerDist + insideDist - cr;
}

vec2 sdGrad(vec2 p, vec2 halfSize, float r, float pExp) {
  float e = 0.6;
  float dx = sdSquircleBox(p + vec2(e, 0.0), halfSize, r, pExp) - sdSquircleBox(p - vec2(e, 0.0), halfSize, r, pExp);
  float dy = sdSquircleBox(p + vec2(0.0, e), halfSize, r, pExp) - sdSquircleBox(p - vec2(0.0, e), halfSize, r, pExp);
  vec2 g = vec2(dx, dy);
  float len = length(g);
  return len > 1e-4 ? g / len : vec2(0.0);
}

vec2 viewportToBgUV(vec2 vp) {
  float scale = max(u_viewport.x / u_texSize.x, u_viewport.y / u_texSize.y);
  vec2 drawSize = u_texSize * scale;
  vec2 offset = (u_viewport - drawSize) * 0.5;
  vec2 uv = (vp - offset) / drawSize;
  return clamp(uv, vec2(0.0005), vec2(0.9995));
}

vec3 fetchSample(vec2 vp, float gamma) {
  vec3 c = texture2D(u_tex, viewportToBgUV(vp)).rgb;
  if (abs(gamma - 1.0) > 0.01) {
    return safePow3(c, gamma);
  }
  return c;
}

// 25-tap Vogel-disk two-component Gaussian blur (sharp center + soft Gaussian tail, exact-identity gamma space)
vec3 sampleBlur(vec2 vp, float radiusPx) {
  if (radiusPx < 0.2) {
    return texture2D(u_tex, viewportToBgUV(vp)).rgb;
  }
  float gamma = clamp(u_blurGamma, 0.8, 2.6);
  vec3 acc = fetchSample(vp, gamma) * (1.0 + u_blurTailAmt);
  float wSum = 1.0 + u_blurTailAmt;
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * radiusPx);
    float r2 = rNorm * rNorm;
    float w = exp(-u_blurGaussK * r2) + u_blurTailAmt * exp(-u_blurTailK * r2);
    acc += fetchSample(vp + offset, gamma) * w;
    wSum += w;
  }
  vec3 avg = acc / wSum;
  if (abs(gamma - 1.0) > 0.01) {
    return safePow3(clamp(avg, 0.0, 1.0), 1.0 / gamma);
  }
  return avg;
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

  float pExp = max(u_cornerExp, 1.5);
  float d = sdSquircleBox(p, halfSize, u_radius, pExp);

  // External floating shadow
  float dShadow = sdSquircleBox(p - vec2(0.0, u_shadowYOffset), halfSize - vec2(0.5), u_radius, pExp);
  float shadowSoft = exp(-max(dShadow, 0.0) * max(u_shadowDecay, 0.02)) * smoothstepDown(-2.0, 24.0, dShadow);
  float shadowTight = exp(-max(d - 0.3, 0.0) * 0.42) * smoothstepDown(-1.0, 7.0, d);
  float shadowAlpha = clamp(shadowSoft * u_shadowSoft + shadowTight * u_shadowTight, 0.0, 0.45);

  // Exact 1-physical-pixel analytical SDF anti-aliasing (zero exterior bleed, full 100% coverage on 1st physical pixel inside integer edges)
  float halfPx = 0.5 / max(u_dpr, 1.0);
  float mask = smoothstepDown(-halfPx, halfPx, d);
  if (mask < 0.001) {
    gl_FragColor = vec4(0.0, 0.0, 0.0, shadowAlpha);
    return;
  }

  float distIn = max(0.0, -d);
  vec2 n = sdGrad(p, halfSize, u_radius, pExp);

  // 2D convex meniscus bevel refraction (strictly zero distortion inside flat core u == 1;
  // corner curvature modulates radial pull to match native rounded-rect corner optics)
  float bevelW = min(max(u_bevelW, 2.0), min(halfSize.x, halfSize.y) * 0.65);
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;

  float cornerMask = clamp(abs(n.x) * abs(n.y) * 2.0, 0.0, 1.0);
  float pullPx = (u_refractA * safePow(inv, u_refractExpA)
                + u_refractB * safePow(inv, u_refractExpB))
               * mix(1.0, u_cornerRefractScale, cornerMask);
  vec2 refractOffset = -n * pullPx;

  // Dual blur radius smoothly transitioning from crisp bevel rim to softer interior core
  float blurT = smoothstep(0.0, max(u_blurTransEnd, 0.05), u);
  float blurRim = u_blurCore * clamp(u_blurRimRatio, 0.1, 1.0);
  float blurRadius = mix(blurRim, u_blurCore, blurT);

  // Chromatic micro-dispersion strictly on steep outer bevel (full blur quality preserved during visual calibration)
  float dispPx = u_dispStrength * safePow(inv, u_dispExp);
  vec3 refracted;
  if (dispPx > 0.02) {
    float rCh = sampleBlur(vp + refractOffset - n * dispPx, blurRadius).r;
    float gCh = sampleBlur(vp + refractOffset, blurRadius).g;
    float bCh = sampleBlur(vp + refractOffset + n * dispPx, blurRadius).b;
    refracted = vec3(rCh, gCh, bCh);
  } else {
    refracted = sampleBlur(vp + refractOffset, blurRadius);
  }

  // Optical tone transfer & saturation preservation (monotonic: 0 -> toneLift0, 1 -> 1)
  vec3 satC = adjustSat(refracted, u_sat);
  vec3 scaled = clamp(satC * u_toneGain, 0.0, 1.0);
  vec3 oneMinus = max(vec3(1.0) - scaled, vec3(0.0));
  vec3 glass = clamp(
    scaled
      + u_toneLift0 * oneMinus
      + u_toneLiftMid * scaled * oneMinus
      + u_toneLiftHi * scaled * scaled * oneMinus,
    0.0,
    1.0
  );

  float yNorm = clamp((p.y + halfSize.y) / max(u_pillRect.w, 1.0), 0.0, 1.0);
  glass = clamp(glass + vec3(1.0) * sq(max(0.0, 1.0 - yNorm * 2.2)) * u_topSheenAmt, 0.0, 1.0);

  // Optional subtle curved glass-wall flank absorption
  if (u_wallDark > 0.001) {
    float flankFactor = smoothstep(0.28, 0.96, abs(n.x));
    float wallBand = exp(-sq((distIn - 5.0) / 4.8));
    glass *= 1.0 - wallBand * u_wallDark * (0.25 + 0.75 * flankFactor);
  }

  // Directional Fresnel specular around contour normal (two-scale exponential anchored at distIn = 0)
  float nyDir = safePow(abs(n.y), max(u_rimDirExp, 0.5));
  float vertGain = mix(u_rimTop, u_rimBot, smoothstep(-0.30, 0.30, n.y));
  float flankEdge = smoothstep(0.20, 0.94, abs(n.x));
  float diagCatch = safePow(max(0.0, dot(n, normalize(vec2(-0.707, -0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, 0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, -0.707)))), 2.6) * 0.35
                  + safePow(max(0.0, dot(n, normalize(vec2(-0.707, 0.707)))), 2.6) * 0.35;

  float localLum = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float lumAdapt = mix(u_rimLumMin, u_rimLumMax, smoothstep(0.0, 0.75, localLum));
  float dirWeight = clamp(
    nyDir * vertGain + flankEdge * u_rimFlank + diagCatch * u_rimDiag,
    0.0,
    1.6
  );

  // Sharp outer Fresnel edge + soft inner bevel caustic (additive white lift so white never darkens)
  float rimSharp = exp(-distIn / max(u_rimWidth, 0.15));
  float innerSheen = exp(-distIn / max(u_sheenWidth, 0.4));
  vec3 specTint = mix(vec3(1.0), clamp(refracted * 1.25 + vec3(0.28), 0.0, 1.0), clamp(u_rimColorMix, 0.0, 1.0));
  float rimLift = (rimSharp * dirWeight + innerSheen * u_sheenAmt * (0.12 + 0.88 * nyDir)) * lumAdapt;
  glass = clamp(glass + specTint * rimLift, 0.0, 1.0);

  // Optional whisper-thin outer optical contour (predominantly visible on curved flanks against bright paper)
  if (u_outerDark > 0.001) {
    float outerBand = smoothstepDown(0.0, 1.0, distIn);
    float contourWeight = 0.25 + 0.75 * flankEdge;
    glass = mix(glass, vec3(0.04, 0.05, 0.07), outerBand * u_outerDark * contourWeight);
  }

  // Exact Porter-Duff premultiplied source-over compositing
  vec3 premulRgb = glass * mask;
  float outAlpha = mask + shadowAlpha * (1.0 - mask);
  gl_FragColor = vec4(premulRgb, outAlpha);
}
`;

export type OpticalUniformLocations = Record<
    keyof DockGlassOpticalParams,
    WebGLUniformLocation | null
>;

interface UniformLocations {
    tex: WebGLUniformLocation | null;
    viewport: WebGLUniformLocation | null;
    texSize: WebGLUniformLocation | null;
    pillRect: WebGLUniformLocation | null;
    canvasOrigin: WebGLUniformLocation | null;
    canvasSize: WebGLUniformLocation | null;
    radius: WebGLUniformLocation | null;
    dpr: WebGLUniformLocation | null;
    optical: OpticalUniformLocations;
}

export function resolveOpticalUniformLocations(
    gl: WebGLRenderingContext,
    prog: WebGLProgram,
): OpticalUniformLocations {
    const out = {} as OpticalUniformLocations;
    for (const key of DOCK_GLASS_PARAM_KEYS) {
        out[key] = gl.getUniformLocation(prog, `u_${key}`);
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
        if (loc !== null) {
            gl.uniform1f(loc, params[key]);
        }
    }
}

const wallpaperImageCache = new Map<string, HTMLImageElement>();

function loadWallpaperImage(src: string): Promise<HTMLImageElement | null> {
    const cached = wallpaperImageCache.get(src);
    if (cached && cached.complete && cached.naturalWidth > 0) {
        return Promise.resolve(cached);
    }
    return new Promise((resolve) => {
        const img = cached ?? new Image();
        if (!cached) {
            wallpaperImageCache.set(src, img);
            img.decoding = "async";
            if (!src.startsWith("data:")) {
                img.crossOrigin = "anonymous";
            }
        }
        const onLoad = () => {
            cleanup();
            resolve(img.naturalWidth > 0 ? img : null);
        };
        const onError = () => {
            cleanup();
            wallpaperImageCache.delete(src);
            resolve(null);
        };
        const cleanup = () => {
            img.removeEventListener("load", onLoad);
            img.removeEventListener("error", onError);
        };
        img.addEventListener("load", onLoad);
        img.addEventListener("error", onError);
        if (!cached) {
            img.src = src;
        }
        if (img.complete && img.naturalWidth > 0) {
            cleanup();
            resolve(img);
        }
    });
}

function readAccessibilityFlags(): DockGlassAccessibility {
    const reducedTransparency =
        typeof window.matchMedia === "function" &&
        window.matchMedia("(prefers-reduced-transparency: reduce)").matches;
    const highContrast =
        typeof window.matchMedia === "function" &&
        window.matchMedia("(prefers-contrast: more)").matches;
    const dataReduceTransparency =
        document.documentElement.dataset.reduceTransparency === "true";
    return { reducedTransparency, highContrast, dataReduceTransparency };
}

export interface DockLiquidGlassHandle {
    update(wallpaperSrc: string, dark: boolean): void;
    destroy(): void;
}

export function attachDockLiquidGlass(
    rootEl: HTMLElement,
    dockEl: HTMLElement,
    initialWallpaperSrc: string,
    initialDark: boolean,
): DockLiquidGlassHandle {
    let disposed = false;
    let currentSrc = initialWallpaperSrc;
    let currentDark = initialDark;
    let activeImage: HTMLImageElement | null = null;
    let uploadedImage: HTMLImageElement | null = null;
    let loadSeq = 0;
    let rafId = 0;

    const canvas = document.createElement("canvas");
    canvas.setAttribute("data-dock-liquid-glass", "");
    canvas.setAttribute("aria-hidden", "true");
    dockEl.prepend(canvas);

    let gl: WebGLRenderingContext | null = null;
    let program: WebGLProgram | null = null;
    let vertexBuffer: WebGLBuffer | null = null;
    let texture: WebGLTexture | null = null;
    let uniforms: UniformLocations | null = null;
    let contextLost = false;
    let webglUnavailable = false;

    const clearActiveMarker = () => {
        delete dockEl.dataset.dockGlass;
        canvas.style.display = "none";
    };

    const initGL = (): boolean => {
        if (contextLost || webglUnavailable) return false;
        const ctx =
            gl ??
            canvas.getContext("webgl", {
                alpha: true,
                antialias: true,
                premultipliedAlpha: true,
                depth: false,
                stencil: false,
            });
        if (!ctx) {
            webglUnavailable = true;
            return false;
        }
        if (ctx.isContextLost()) {
            contextLost = true;
            return false;
        }
        gl = ctx;

        const compile = (type: number, source: string): WebGLShader | null => {
            const shader = ctx.createShader(type);
            if (!shader) return null;
            ctx.shaderSource(shader, source);
            ctx.compileShader(shader);
            if (!ctx.getShaderParameter(shader, ctx.COMPILE_STATUS)) {
                ctx.deleteShader(shader);
                return null;
            }
            return shader;
        };

        const vs = compile(ctx.VERTEX_SHADER, DOCK_GLASS_VERTEX_SHADER);
        const fs = compile(ctx.FRAGMENT_SHADER, DOCK_GLASS_FRAGMENT_SHADER);
        if (!vs || !fs) {
            if (vs) ctx.deleteShader(vs);
            if (fs) ctx.deleteShader(fs);
            return false;
        }

        const prog = ctx.createProgram();
        if (!prog) {
            ctx.deleteShader(vs);
            ctx.deleteShader(fs);
            return false;
        }
        ctx.attachShader(prog, vs);
        ctx.attachShader(prog, fs);
        ctx.linkProgram(prog);
        ctx.deleteShader(vs);
        ctx.deleteShader(fs);
        if (!ctx.getProgramParameter(prog, ctx.LINK_STATUS)) {
            ctx.deleteProgram(prog);
            return false;
        }
        program = prog;
        ctx.useProgram(prog);

        const buf = ctx.createBuffer();
        if (!buf) return false;
        vertexBuffer = buf;
        ctx.bindBuffer(ctx.ARRAY_BUFFER, buf);
        ctx.bufferData(
            ctx.ARRAY_BUFFER,
            new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]),
            ctx.STATIC_DRAW,
        );
        const posLoc = ctx.getAttribLocation(prog, "a_pos");
        ctx.enableVertexAttribArray(posLoc);
        ctx.vertexAttribPointer(posLoc, 2, ctx.FLOAT, false, 0, 0);

        const tex = ctx.createTexture();
        if (!tex) return false;
        texture = tex;
        ctx.bindTexture(ctx.TEXTURE_2D, tex);
        ctx.texParameteri(
            ctx.TEXTURE_2D,
            ctx.TEXTURE_WRAP_S,
            ctx.CLAMP_TO_EDGE,
        );
        ctx.texParameteri(
            ctx.TEXTURE_2D,
            ctx.TEXTURE_WRAP_T,
            ctx.CLAMP_TO_EDGE,
        );
        ctx.texParameteri(ctx.TEXTURE_2D, ctx.TEXTURE_MIN_FILTER, ctx.LINEAR);
        ctx.texParameteri(ctx.TEXTURE_2D, ctx.TEXTURE_MAG_FILTER, ctx.LINEAR);

        uniforms = {
            tex: ctx.getUniformLocation(prog, "u_tex"),
            viewport: ctx.getUniformLocation(prog, "u_viewport"),
            texSize: ctx.getUniformLocation(prog, "u_texSize"),
            pillRect: ctx.getUniformLocation(prog, "u_pillRect"),
            canvasOrigin: ctx.getUniformLocation(prog, "u_canvasOrigin"),
            canvasSize: ctx.getUniformLocation(prog, "u_canvasSize"),
            radius: ctx.getUniformLocation(prog, "u_radius"),
            dpr: ctx.getUniformLocation(prog, "u_dpr"),
            optical: resolveOpticalUniformLocations(ctx, prog),
        };
        uploadedImage = null;
        return true;
    };

    const drawNow = () => {
        if (disposed) return;
        dockEl.dataset.dockAppearance = currentDark ? "dark" : "light";

        if (shouldDisableDockGlass(readAccessibilityFlags())) {
            clearActiveMarker();
            return;
        }
        if (
            !activeImage ||
            !activeImage.naturalWidth ||
            !activeImage.naturalHeight
        ) {
            return;
        }
        if (!program && !initGL()) {
            clearActiveMarker();
            return;
        }
        if (!gl || !program || !texture || !uniforms || contextLost) {
            clearActiveMarker();
            return;
        }

        const radiusPx =
            Number.parseFloat(getComputedStyle(dockEl).borderTopLeftRadius) ||
            DEFAULT_DOCK_RADIUS;
        const geom = computeDockGlassGeometry(
            rootEl.getBoundingClientRect(),
            dockEl.getBoundingClientRect(),
            radiusPx,
            DOCK_GLASS_SHADOW_PAD,
        );
        if (!geom) return;

        const dpr = Math.min(Math.max(window.devicePixelRatio || 1, 1), 3);
        const targetW = Math.max(1, Math.round(geom.canvasW * dpr));
        const targetH = Math.max(1, Math.round(geom.canvasH * dpr));
        if (canvas.width !== targetW || canvas.height !== targetH) {
            canvas.width = targetW;
            canvas.height = targetH;
        }

        canvas.style.display = "block";
        gl.useProgram(program);
        gl.bindBuffer(gl.ARRAY_BUFFER, vertexBuffer);
        gl.bindTexture(gl.TEXTURE_2D, texture);

        if (uploadedImage !== activeImage) {
            try {
                gl.texImage2D(
                    gl.TEXTURE_2D,
                    0,
                    gl.RGBA,
                    gl.RGBA,
                    gl.UNSIGNED_BYTE,
                    activeImage,
                );
                uploadedImage = activeImage;
            } catch {
                clearActiveMarker();
                return;
            }
        }

        gl.viewport(0, 0, targetW, targetH);
        gl.clearColor(0, 0, 0, 0);
        gl.clear(gl.COLOR_BUFFER_BIT);

        gl.uniform1i(uniforms.tex, 0);
        gl.uniform2f(uniforms.viewport, geom.viewportW, geom.viewportH);
        gl.uniform2f(
            uniforms.texSize,
            activeImage.naturalWidth,
            activeImage.naturalHeight,
        );
        gl.uniform4f(
            uniforms.pillRect,
            geom.pillX,
            geom.pillY,
            geom.pillW,
            geom.pillH,
        );
        gl.uniform2f(
            uniforms.canvasOrigin,
            geom.canvasOriginX,
            geom.canvasOriginY,
        );
        gl.uniform2f(uniforms.canvasSize, geom.canvasW, geom.canvasH);
        gl.uniform1f(uniforms.radius, geom.radius);
        gl.uniform1f(uniforms.dpr, dpr);
        applyDockGlassOpticalUniforms(
            gl,
            uniforms.optical,
            DOCK_GLASS_ACTIVE_PARAMS,
        );

        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
        dockEl.dataset.dockGlass = "webgl";
    };

    const scheduleDraw = () => {
        if (disposed || rafId) return;
        rafId = requestAnimationFrame(() => {
            rafId = 0;
            drawNow();
        });
    };

    const syncSource = (src: string, dark: boolean) => {
        currentSrc = src;
        currentDark = dark;
        dockEl.dataset.dockAppearance = dark ? "dark" : "light";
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
            drawNow();
        });
    };

    const onContextLost = (event: Event) => {
        event.preventDefault();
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
        drawNow();
    };
    canvas.addEventListener("webglcontextlost", onContextLost);
    canvas.addEventListener("webglcontextrestored", onContextRestored);

    const resizeObserver =
        typeof ResizeObserver === "function"
            ? new ResizeObserver(() => scheduleDraw())
            : null;
    resizeObserver?.observe(rootEl);
    resizeObserver?.observe(dockEl);

    const onWindowResize = () => scheduleDraw();
    window.addEventListener("resize", onWindowResize);

    const mediaQueries: MediaQueryList[] = [];
    if (typeof window.matchMedia === "function") {
        for (const query of [
            "(prefers-reduced-transparency: reduce)",
            "(prefers-contrast: more)",
        ]) {
            const mq = window.matchMedia(query);
            mq.addEventListener("change", drawNow);
            mediaQueries.push(mq);
        }
    }

    const rootAttrObserver =
        typeof MutationObserver === "function"
            ? new MutationObserver(() => drawNow())
            : null;
    rootAttrObserver?.observe(document.documentElement, {
        attributes: true,
        attributeFilter: ["data-reduce-transparency"],
    });

    if (initGL()) {
        syncSource(currentSrc, currentDark);
    } else {
        dockEl.dataset.dockAppearance = currentDark ? "dark" : "light";
        clearActiveMarker();
    }

    return {
        update(wallpaperSrc: string, dark: boolean) {
            if (disposed) return;
            if (wallpaperSrc !== currentSrc) {
                syncSource(wallpaperSrc, dark);
            } else if (dark !== currentDark) {
                currentDark = dark;
                drawNow();
            } else {
                scheduleDraw();
            }
        },
        destroy() {
            disposed = true;
            if (rafId) cancelAnimationFrame(rafId);
            resizeObserver?.disconnect();
            rootAttrObserver?.disconnect();
            window.removeEventListener("resize", onWindowResize);
            for (const mq of mediaQueries) {
                mq.removeEventListener("change", drawNow);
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
