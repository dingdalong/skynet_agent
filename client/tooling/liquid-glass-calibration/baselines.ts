// Preserved historical baselines (v4 pre-calibration & Cal-R2 previous auto-calibrated)
// for strict side-by-side optical regression comparison and zero-risk rollback.

export const V4_FRAGMENT_SHADER = `
precision highp float;
varying vec2 v_uv;
uniform sampler2D u_tex;
uniform vec2 u_viewport;
uniform vec2 u_texSize;
uniform vec4 u_pillRect;
uniform vec2 u_canvasOrigin;
uniform vec2 u_canvasSize;
uniform float u_radius;
uniform float u_dark;

float safePow(float base, float expVal) { return base > 1e-6 ? pow(base, expVal) : 0.0; }
float smoothstepDown(float low, float high, float x) { return 1.0 - smoothstep(low, high, x); }
float sq(float x) { return x * x; }

float sdSquircleBox(vec2 p, vec2 halfSize, float r) {
  float cr = min(r, min(halfSize.x, halfSize.y));
  vec2 inner = max(halfSize - vec2(cr), vec2(0.0));
  vec2 q = abs(p) - inner;
  vec2 pos = max(q, vec2(0.0));
  float pExp = 2.35;
  float cornerSum = safePow(pos.x, pExp) + safePow(pos.y, pExp);
  float cornerDist = safePow(cornerSum, 1.0 / pExp);
  float insideDist = min(max(q.x, q.y), 0.0);
  return cornerDist + insideDist - cr;
}

vec2 sdGrad(vec2 p, vec2 halfSize, float r) {
  float e = 0.6;
  float dx = sdSquircleBox(p + vec2(e, 0.0), halfSize, r) - sdSquircleBox(p - vec2(e, 0.0), halfSize, r);
  float dy = sdSquircleBox(p + vec2(0.0, e), halfSize, r) - sdSquircleBox(p - vec2(0.0, e), halfSize, r);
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

vec3 sampleBlur(vec2 vp, float radiusPx) {
  if (radiusPx < 0.2) return texture2D(u_tex, viewportToBgUV(vp)).rgb;
  vec3 acc = texture2D(u_tex, viewportToBgUV(vp)).rgb;
  float wSum = 1.0;
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * radiusPx);
    float w = exp(-2.2 * rNorm * rNorm);
    acc += texture2D(u_tex, viewportToBgUV(vp + offset)).rgb * w;
    wSum += w;
  }
  return acc / wSum;
}

vec3 adjustSat(vec3 c, float sat) {
  float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
  return mix(vec3(l), c, sat);
}

void main() {
  vec2 localCss = vec2(v_uv.x, 1.0 - v_uv.y) * u_canvasSize;
  vec2 vp = u_canvasOrigin + localCss;
  vec2 pillCenter = u_pillRect.xy + u_pillRect.zw * 0.5;
  vec2 halfSize = u_pillRect.zw * 0.5;
  vec2 p = vp - pillCenter;
  float d = sdSquircleBox(p, halfSize, u_radius);

  float dShadow = sdSquircleBox(p - vec2(0.0, 6.5), halfSize - vec2(1.0), u_radius);
  float shadowSoft = exp(-max(dShadow, 0.0) * 0.115) * smoothstepDown(-2.0, 22.0, dShadow);
  float shadowTight = exp(-max(d - 0.4, 0.0) * 0.42) * smoothstepDown(-1.0, 6.0, d);
  float shadowAlpha = clamp(shadowSoft * (u_dark > 0.5 ? 0.26 : 0.14) + shadowTight * (u_dark > 0.5 ? 0.22 : 0.11), 0.0, 0.46);

  float mask = smoothstepDown(-0.55, 0.55, d);
  if (mask < 0.001) { gl_FragColor = vec4(0.0, 0.0, 0.0, shadowAlpha); return; }

  float distIn = max(0.0, -d);
  vec2 n = sdGrad(p, halfSize, u_radius);
  float bevelW = min(26.0, min(halfSize.x, halfSize.y) * 0.56);
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;
  float domeH = sqrt(max(1.0 - inv * inv, 0.014));
  float slope = min(inv / domeH, 4.3);
  vec3 surfN = normalize(vec3(n * slope * 0.96, 1.0));
  vec3 refrDir = refract(vec3(0.0, 0.0, -1.0), surfN, 1.0 / 1.52);
  vec2 rimOffset = (refrDir.xy / max(-refrDir.z, 0.26)) * 33.0;
  vec2 centerLens = -p * 0.015 * smoothstep(0.0, 0.85, u);
  vec2 refractOffset = rimOffset + centerLens;
  float blurRadius = mix(0.85, 2.90, smoothstep(0.08, 0.85, u));
  float dispStrength = 0.28 * safePow(inv, 2.6);
  float rCh = sampleBlur(vp + refractOffset - n * dispStrength, blurRadius).r;
  float gCh = sampleBlur(vp + refractOffset, blurRadius).g;
  float bCh = sampleBlur(vp + refractOffset + n * dispStrength, blurRadius).b;
  vec3 refracted = adjustSat(vec3(rCh, gCh, bCh), u_dark > 0.5 ? 1.18 : 1.20);
  float localLum = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float yNorm = clamp((p.y + halfSize.y) / max(u_pillRect.w, 1.0), 0.0, 1.0);
  vec3 glass;
  if (u_dark > 0.5) {
    vec3 scatterTint = vec3(0.72, 0.83, 0.96);
    float darkLift = mix(0.052, 0.026, smoothstep(0.03, 0.45, localLum));
    glass = mix(refracted, scatterTint, darkLift * mix(0.55, 1.0, smoothstep(0.0, 0.65, u)));
    glass += vec3(0.78, 0.88, 1.0) * sq(max(0.0, 1.0 - yNorm * 2.4)) * 0.035;
  } else {
    vec3 scatterTint = vec3(0.98, 0.99, 1.0);
    glass = mix(refracted, scatterTint, mix(0.02, 0.062, smoothstep(0.0, 0.72, u)));
    glass += vec3(1.0) * sq(max(0.0, 1.0 - yNorm * 2.5)) * 0.028;
  }
  float flankFactor = smoothstep(0.28, 0.96, abs(n.x));
  float cornerFactor = smoothstep(0.22, 0.75, abs(n.x) * abs(n.y) * 2.0);
  float wallBand = exp(-sq((distIn - 5.2) / 4.8));
  glass *= 1.0 - wallBand * (u_dark > 0.5 ? 0.14 : 0.11) * clamp(flankFactor * 0.88 + cornerFactor * 0.55 + 0.15, 0.0, 1.0);
  float topEdge = smoothstep(-0.22, 0.94, -n.y);
  float bottomEdge = smoothstep(-0.22, 0.94, n.y);
  float horizRim = clamp(topEdge + bottomEdge * 0.92, 0.0, 1.0);
  float innerCaustic = exp(-sq((distIn - 2.3) / 3.4));
  float causticAdapt = mix(0.45, 1.30, smoothstep(0.04, 0.62, localLum));
  vec3 causticColor = u_dark > 0.5 ? vec3(0.84, 0.92, 1.0) : vec3(1.0);
  glass += causticColor * innerCaustic * (0.14 + 0.86 * horizRim) * (u_dark > 0.5 ? 0.095 : 0.115) * causticAdapt;
  float rimSharp = smoothstepDown(0.50, 1.95, distIn) * smoothstep(0.0, 0.68, distIn);
  float cornerGleam = safePow(max(0.0, dot(n, normalize(vec2(-0.60, -0.80)))), 2.2) * 0.36
                    + safePow(max(0.0, dot(n, normalize(vec2(0.60, 0.80)))), 2.2) * 0.32
                    + safePow(max(0.0, dot(n, normalize(vec2(0.60, -0.80)))), 2.4) * 0.24
                    + safePow(max(0.0, dot(n, normalize(vec2(-0.60, 0.80)))), 2.4) * 0.22;
  float directionalSpec = clamp(topEdge * 0.96 + bottomEdge * 0.92 + cornerGleam + 0.07, 0.0, 1.30);
  float specLumFactor = mix(0.55, 1.25, smoothstep(0.03, 0.58, localLum));
  float specIntensity = rimSharp * directionalSpec * specLumFactor * (u_dark > 0.5 ? 0.78 : 0.90);
  vec3 specTint = u_dark > 0.5 ? mix(vec3(0.86, 0.93, 1.0), refracted * 1.45 + vec3(0.44), 0.24) : mix(vec3(1.0), refracted * 1.30 + vec3(0.40), 0.20);
  glass = mix(glass, clamp(specTint, 0.0, 1.0), clamp(specIntensity, 0.0, 0.95));
  float outerDarkEdge = smoothstepDown(0.0, 1.02, distIn);
  glass = mix(glass, vec3(0.03, 0.05, 0.07), outerDarkEdge * (u_dark > 0.5 ? 0.48 : 0.38));
  vec3 premulRgb = glass * mask;
  float outAlpha = mask + shadowAlpha * (1.0 - mask);
  gl_FragColor = vec4(premulRgb, outAlpha);
}
`;

// Exact Round-2 Auto-Calibrated baseline (retained for 3-way Native | Cal-R2 | Cal-R3 comparison & instant rollback)
export const CAL_R2_FRAGMENT_SHADER = `
precision highp float;
varying vec2 v_uv;
uniform sampler2D u_tex;
uniform vec2 u_viewport;
uniform vec2 u_texSize;
uniform vec4 u_pillRect;
uniform vec2 u_canvasOrigin;
uniform vec2 u_canvasSize;
uniform float u_radius;

float safePow(float base, float expVal) { return base > 1e-6 ? pow(base, expVal) : 0.0; }
vec3 safePow3(vec3 v, float expVal) { return vec3(safePow(v.r, expVal), safePow(v.g, expVal), safePow(v.b, expVal)); }
float smoothstepDown(float low, float high, float x) { return 1.0 - smoothstep(low, high, x); }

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

vec3 fetchSample(vec2 vp) {
  vec3 c = texture2D(u_tex, viewportToBgUV(vp)).rgb;
  return mix(c, safePow3(c, 2.2), 0.15);
}

vec3 sampleBlur(vec2 vp, float radiusPx) {
  if (radiusPx < 0.2) return texture2D(u_tex, viewportToBgUV(vp)).rgb;
  vec3 acc = fetchSample(vp);
  float wSum = 1.0;
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * radiusPx);
    float w = exp(-3.7034 * rNorm * rNorm);
    acc += fetchSample(vp + offset) * w;
    wSum += w;
  }
  vec3 avg = acc / wSum;
  return mix(avg, safePow3(clamp(avg, 0.0, 1.0), 1.0 / 2.2), 0.15);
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
  float d = sdSquircleBox(p, halfSize, u_radius, 2.0);
  float mask = smoothstepDown(-0.70, 0.05, d);
  if (mask < 0.001) { gl_FragColor = vec4(0.0); return; }

  float distIn = max(0.0, -d);
  vec2 n = sdGrad(p, halfSize, u_radius, 2.0);
  float bevelW = min(22.5746, min(halfSize.x, halfSize.y) * 0.65);
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;
  float cornerMask = clamp(abs(n.x) * abs(n.y) * 2.0, 0.0, 1.0);
  float pullPx = (25.4806 * safePow(inv, 2.1) + 23.9292 * safePow(inv, 6.1518)) * mix(1.0, 1.035, cornerMask);
  vec2 refractOffset = -n * pullPx;
  float blurT = smoothstep(0.0, 0.6145, u);
  float blurRadius = mix(5.7755, 3.565, blurT);
  vec3 refracted = sampleBlur(vp + refractOffset, blurRadius);

  vec3 satC = adjustSat(refracted, 1.1148);
  vec3 scaled = clamp(satC * 1.0627, 0.0, 1.0);
  vec3 oneMinus = max(vec3(1.0) - scaled, vec3(0.0));
  vec3 glass = clamp(scaled + 0.138 * oneMinus - 0.0169 * scaled * oneMinus + 0.1597 * scaled * scaled * oneMinus, 0.0, 1.0);

  float nyDir = safePow(abs(n.y), 5.8108);
  float vertGain = mix(0.6225, 0.6093, smoothstep(-0.30, 0.30, n.y));
  float flankEdge = smoothstep(0.20, 0.94, abs(n.x));
  float diagCatch = safePow(max(0.0, dot(n, normalize(vec2(-0.707, -0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, 0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, -0.707)))), 2.6) * 0.35
                  + safePow(max(0.0, dot(n, normalize(vec2(-0.707, 0.707)))), 2.6) * 0.35;
  float localLum = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float lumAdapt = mix(1.07, 1.0396, smoothstep(0.0, 0.75, localLum));
  float dirWeight = clamp(nyDir * vertGain + diagCatch * 0.0866, 0.0, 1.6);
  float rimSharp = exp(-distIn / 0.7356);
  float innerSheen = exp(-distIn / 0.6);
  float rimLift = (rimSharp * dirWeight + innerSheen * 0.1327 * (0.12 + 0.88 * nyDir)) * lumAdapt;
  glass = clamp(glass + vec3(1.0) * rimLift, 0.0, 1.0);

  float outerBand = smoothstepDown(0.0, 1.0, distIn);
  glass = mix(glass, vec3(0.04, 0.05, 0.07), outerBand * 0.0243 * (0.25 + 0.75 * flankEdge));

  gl_FragColor = vec4(glass * mask, mask);
}
`;

// Initial physics-informed calibration seed (kept out of production runtime module).
export const DOCK_GLASS_CALIBRATION_SEED = {
    bevelW: 18.0,
    refractA: 20.0,
    refractExpA: 2.2,
    refractB: 20.0,
    refractExpB: 5.5,
    cornerRefractScale: 0.95,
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
    rimDiag: 0.06,
    rimLumMin: 0.9,
    rimLumMax: 1.15,
    sheenWidth: 2.2,
    sheenAmt: 0.08,
};

// Preserved Stage 1A Cal-R3 baseline (28pt pad + 4-tap FD normal) for historical regression checks.
export const CAL_R3_1A_PAD = 28;
export const CAL_R3_1A_FRAGMENT_SHADER = `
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

float safePow(float base, float expVal) { return base > 1e-6 ? pow(base, expVal) : 0.0; }
vec3 safePow3(vec3 v, float expVal) { return vec3(safePow(v.r, expVal), safePow(v.g, expVal), safePow(v.b, expVal)); }
float smoothstepDown(float low, float high, float x) { return 1.0 - smoothstep(low, high, x); }
float sq(float x) { return x * x; }

float sdSquircleBox(vec2 p, vec2 halfSize, float r) {
  float cr = min(r, min(halfSize.x, halfSize.y));
  vec2 q = abs(p) - max(halfSize - vec2(cr), vec2(0.0));
  return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - cr;
}

vec2 sdGrad(vec2 p, vec2 halfSize, float r) {
  float e = 0.6;
  float dx = sdSquircleBox(p + vec2(e, 0.0), halfSize, r) - sdSquircleBox(p - vec2(e, 0.0), halfSize, r);
  float dy = sdSquircleBox(p + vec2(0.0, e), halfSize, r) - sdSquircleBox(p - vec2(0.0, e), halfSize, r);
  vec2 g = vec2(dx, dy);
  float len = length(g);
  return len > 1e-4 ? g / len : vec2(0.0);
}

vec2 viewportToBgUV(vec2 vp) {
  float scale = max(u_viewport.x / u_texSize.x, u_viewport.y / u_texSize.y);
  vec2 drawSize = u_texSize * scale;
  vec2 offset = (u_viewport - drawSize) * 0.5;
  return clamp((vp - offset) / drawSize, vec2(0.0005), vec2(0.9995));
}

vec3 fetchSample(vec2 vp) {
  return safePow3(texture2D(u_tex, viewportToBgUV(vp)).rgb, 1.2018);
}

vec3 sampleBlur(vec2 vp, float radiusPx) {
  vec3 acc = fetchSample(vp) * 1.2257;
  float wSum = 1.2257;
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * radiusPx);
    float r2 = rNorm * rNorm;
    float w = exp(-12.815 * r2) + 0.2257 * exp(-1.6314 * r2);
    acc += fetchSample(vp + offset) * w;
    wSum += w;
  }
  return safePow3(clamp(acc / wSum, 0.0, 1.0), 1.0 / 1.2018);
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
  float d = sdSquircleBox(p, halfSize, u_radius);
  float halfPx = 0.5 / max(u_dpr, 1.0);
  float mask = smoothstepDown(-halfPx * 0.35, halfPx * 0.85, d);
  if (mask < 0.001) { gl_FragColor = vec4(0.0); return; }

  float distIn = max(0.0, -d);
  vec2 n = sdGrad(p, halfSize, u_radius);
  float bevelW = min(20.76, min(halfSize.x, halfSize.y) * 0.65);
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;
  float cornerMask = clamp(abs(n.x) * abs(n.y) * 2.0, 0.0, 1.0);
  float pullPx = (26.48 * safePow(inv, 2.067) + 23.3744 * safePow(inv, 5.5384)) * mix(1.0, 1.031, cornerMask);
  float blurT = smoothstep(0.0, 0.18, u);
  float blurRadius = mix(4.656 * 0.9, 4.656, blurT);
  vec3 refracted = sampleBlur(vp - n * pullPx, blurRadius);

  vec3 satC = adjustSat(refracted, 1.0833);
  vec3 scaled = clamp(satC * 1.06, 0.0, 1.0);
  vec3 oneMinus = max(vec3(1.0) - scaled, vec3(0.0));
  vec3 glass = clamp(scaled + 0.153 * oneMinus - 0.075 * scaled * oneMinus + 0.1776 * scaled * scaled * oneMinus, 0.0, 1.0);
  float yNorm = clamp((p.y + halfSize.y) / max(u_pillRect.w, 1.0), 0.0, 1.0);
  glass = clamp(glass + vec3(1.0) * sq(max(0.0, 1.0 - yNorm * 2.2)) * 0.0018, 0.0, 1.0);

  float nyDir = safePow(abs(n.y), 4.8683);
  float vertGain = mix(0.46, 0.5022, smoothstep(-0.30, 0.30, n.y));
  float diagCatch = safePow(max(0.0, dot(n, normalize(vec2(-0.707, -0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, 0.707)))), 2.4) * 0.55
                  + safePow(max(0.0, dot(n, normalize(vec2(0.707, -0.707)))), 2.6) * 0.35
                  + safePow(max(0.0, dot(n, normalize(vec2(-0.707, 0.707)))), 2.6) * 0.35;
  float localLum = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float lumAdapt = mix(0.9, 0.9845, smoothstep(0.0, 0.75, localLum));
  float dirWeight = clamp(nyDir * vertGain + diagCatch * 0.1816, 0.0, 1.6);
  float rimSharp = exp(-distIn / 0.58);
  float innerSheen = exp(-distIn / 2.4002);
  float rimLift = (rimSharp * dirWeight + innerSheen * 0.08 * (0.12 + 0.88 * nyDir)) * lumAdapt;
  glass = clamp(glass + vec3(1.0) * rimLift, 0.0, 1.0);

  gl_FragColor = vec4(glass * mask, mask);
}
`;

// Experimental 13-tap symmetric blur kernel (kept strictly in tooling for reference, NOT shipped in production S1).
export const S2_13TAP_KERNEL_RETINA_PX = [
    { dx: 0, dy: 0, w: 1.0 },
    { dx: 1.45, dy: 0, w: 0.985938 },
    { dx: -1.45, dy: 0, w: 0.985938 },
    { dx: 0, dy: 1.45, w: 0.985938 },
    { dx: 0, dy: -1.45, w: 0.985938 },
    { dx: 3.59375, dy: 3.59375, w: 0.576563 },
    { dx: -3.59375, dy: 3.59375, w: 0.576563 },
    { dx: 3.59375, dy: -3.59375, w: 0.576563 },
    { dx: -3.59375, dy: -3.59375, w: 0.576563 },
    { dx: 6.5, dy: 0, w: 0.539375 },
    { dx: -6.5, dy: 0, w: 0.539375 },
    { dx: 0, dy: 6.5, w: 0.539375 },
    { dx: 0, dy: -6.5, w: 0.539375 },
] as const;
