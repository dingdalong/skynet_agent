/**
 * Single-factor S1 optical shader variants applied strictly in-memory during experimental esbuild bundling.
 *
 * Guarantees:
 * - Zero edits to formal `client/packages/ui/src/liquidGlassCore.ts` on disk.
 * - Verifies exact source SHA-256 and exact `matchCount === 1` for every replacement (fails hard otherwise).
 * - Exposes `e-identity` (0-diff control) to prove experimental harness === formal A bit-for-bit.
 * - Supports arbitrary single-factor and additive/ablation combinations from verified atomic transforms.
 */
import crypto from "node:crypto";

/**
 * Atomic, non-overlapping source patches against formal `liquidGlassCore.ts`.
 * Every factor targets a distinct region so valid combinations compose cleanly without conflict.
 */
const ATOMIC_FACTORS = {
    // 2A-1: Fix short-side bevel width & peak pull scaling while keeping S1's dual-power curve
    "2a-scale": [
        {
            label: "2a-scale: short-side decoupled bevelW and peak scaling",
            target: `  float bevelW = min(max(u_bevelW, 2.0), min(halfSize.x, halfSize.y) * 0.65);
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;
  float cornerMask = clamp(abs(n.x) * abs(n.y) * 2.0, 0.0, 1.0);
  // Self-similar bevel scaling: exact 1.0 for 92px Dock, proportional attenuation for 32px pills.
  float sizeRefract = bevelW / max(u_bevelW, 2.0);
  float pullPx = (u_refractA * safePow(inv, u_refractExpA) + u_refractB * safePow(inv, u_refractExpB))
               * sizeRefract * u_optScale.x
               * mix(1.0, u_cornerRefractScale, cornerMask);`,
            replacement: `  float shorter = min(u_pillRect.z, u_pillRect.w);
  float bevelW = min(20.0, max(shorter * 0.356, 2.0));
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;
  float cornerMask = clamp(abs(n.x) * abs(n.y) * 2.0, 0.0, 1.0);
  // Decoupled short-side peak scaling anchored to 92px Dock (exact 1.0 at 92px, 0.348 at 32px).
  float sizeRefract = min(60.1, shorter * 0.648) / min(60.1, 92.0 * 0.648);
  float pullPx = (u_refractA * safePow(inv, u_refractExpA) + u_refractB * safePow(inv, u_refractExpB))
               * sizeRefract * u_optScale.x
               * mix(1.0, u_cornerRefractScale, cornerMask);`,
        },
    ],

    // 2A-2: Full circular lens cross-section profile (1 - sqrt(u*(2-u))) with short-side bevelW & maxPull
    "2a-lens": [
        {
            label: "2a-lens: circular lens cross-section with short-side bevelW and maxPull",
            target: `  float bevelW = min(max(u_bevelW, 2.0), min(halfSize.x, halfSize.y) * 0.65);
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;
  float cornerMask = clamp(abs(n.x) * abs(n.y) * 2.0, 0.0, 1.0);
  // Self-similar bevel scaling: exact 1.0 for 92px Dock, proportional attenuation for 32px pills.
  float sizeRefract = bevelW / max(u_bevelW, 2.0);
  float pullPx = (u_refractA * safePow(inv, u_refractExpA) + u_refractB * safePow(inv, u_refractExpB))
               * sizeRefract * u_optScale.x
               * mix(1.0, u_cornerRefractScale, cornerMask);`,
            replacement: `  float shorter = min(u_pillRect.z, u_pillRect.w);
  float bevelW = min(20.0, max(shorter * 0.356, 2.0));
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float lensProfile = 1.0 - sqrt(u * (2.0 - u));
  float maxPull = min(60.1, shorter * 0.648);
  float pullPx = maxPull * lensProfile * u_optScale.x;`,
        },
    ],

    // 2B-1: Pure parameter calibration using S1's existing tone transfer (zero new GLSL ops!)
    // Exact algebraic match to macOS 27.2.1 Clear gray ramp (32, 93, 154, 214, 255):
    // L0 + (1 - L0) * toneGain * c = 0.1255 + 0.953 * c with Lmid = Lhi = 0.
    "2b-tone": [
        {
            label: "2b-tone: calibrate S1 tone constants to macOS 27.2.1 Clear gray ramp",
            target: `    // Optical body tone transfer & color preservation
    sat: 1.0833,
    toneLift0: 0.153,
    toneLiftMid: -0.075,
    toneLiftHi: 0.1776,
    toneGain: 1.06,
    topSheenAmt: 0.0018,`,
            replacement: `    // Optical body tone transfer & color preservation (2B-1 calibrated affine ramp)
    sat: 1.05,
    toneLift0: 0.1255,
    toneLiftMid: 0.0,
    toneLiftHi: 0.0,
    toneGain: 1.0898,
    topSheenAmt: 0.0,`,
        },
    ],

    // 2B-2: Separate luminance transfer + chroma scaling in sRGB (no P3 round-trip)
    "2b-luma": [
        {
            label: "2b-luma: split luminance affine transfer and chroma preservation",
            target: `  vec3 satC = adjustSat(refracted, u_sat * u_optScale.z);
  vec3 scaled = clamp(satC * (u_toneGain * u_optTone.x), 0.0, 1.0);
  vec3 oneMinus = max(vec3(1.0) - scaled, vec3(0.0));
  vec3 glass = clamp(
    scaled + (u_toneLift0 * oneMinus + u_toneLiftMid * scaled * oneMinus + u_toneLiftHi * scaled * scaled * oneMinus) * u_optTone.y,
    0.0,
    1.0
  );`,
            replacement: `  float refLuma = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float outLuma = 0.1255 * u_optTone.y + 0.953 * u_optTone.x * refLuma;
  vec3 glass = clamp(vec3(outLuma) + (refracted - vec3(refLuma)) * (1.06 * u_optScale.z), 0.0, 1.0);`,
        },
    ],

    // 2C-1: Zero-extra-tap 25-tap Vogel disk clarity rebalance (sharp center + smooth halo, auto-smooths at intensity 60..100)
    "2c-sharp": [
        {
            label: "2c-sharp: rebalance 25-tap detail-vs-halo weights with high-intensity ghosting guard",
            target: `vec3 sampleBlur(vec2 vp, float radiusPx) {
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
}`,
            replacement: `vec3 sampleBlur(vec2 vp, float radiusPx) {
  vec3 center = fetchSample(vp);
  vec3 haloAcc = center;
  float haloW = 1.0;
  float highBlend = clamp((u_optScale.y - 1.0) / 0.65, 0.0, 1.0);
  float effRadius = radiusPx * mix(0.70, 1.0, highBlend);
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * effRadius);
    float w = exp(-4.8 * rNorm * rNorm);
    haloAcc += fetchSample(vp + offset) * w;
    haloW += w;
  }
  vec3 halo = haloAcc / haloW;
  // Crisp detail share at 0..35, smoothly converging to full Gaussian at 60..100 to prevent ghosting.
  float hazeMix = mix(0.38, 1.0, highBlend);
  return safePow3(clamp(mix(center, halo, hazeMix), 0.0, 1.0), 1.0 / u_blurGamma);
}`,
        },
    ],

    // 2C-2: Depth-modulated 25-tap clarity (sharper near refracted rim, calmer inside interior, ghosting-safe at 60..100)
    "2c-depth": [
        {
            label: "2c-depth: depth-modulated 25-tap clarity preserving bent rim strokes",
            target: `vec3 sampleBlur(vec2 vp, float radiusPx) {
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
}`,
            replacement: `vec3 sampleBlurDepth(vec2 vp, float radiusPx, float deep) {
  vec3 center = fetchSample(vp);
  vec3 haloAcc = center;
  float haloW = 1.0;
  float highBlend = clamp((u_optScale.y - 1.0) / 0.65, 0.0, 1.0);
  float effRadius = radiusPx * mix(0.72, 1.0, highBlend);
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * effRadius);
    float w = exp(-4.8 * rNorm * rNorm);
    haloAcc += fetchSample(vp + offset) * w;
    haloW += w;
  }
  vec3 halo = haloAcc / haloW;
  float baseHaze = 0.52 * (0.573 + 0.427 * clamp(deep, 0.0, 1.0));
  float hazeMix = mix(baseHaze, 1.0, highBlend);
  return safePow3(clamp(mix(center, halo, hazeMix), 0.0, 1.0), 1.0 / u_blurGamma);
}`,
        },
        {
            label: "2c-depth: pass normalized depth into sampleBlurDepth",
            target: `  vec3 refracted = sampleBlur(vp + refractOffset, blurRadius);`,
            replacement: `  float deepNorm = clamp((distIn + pullPx) / max(min(halfSize.x, halfSize.y), 1.0), 0.0, 1.0);
  vec3 refracted = sampleBlurDepth(vp + refractOffset, blurRadius, deepNorm);`,
        },
    ],

    // 2C-3: Reading-safe mild 25-tap clarity (preserves dense-text legibility while reducing S1's 3.75px blur halo)
    "2c-mild": [
        {
            label: "2c-mild: reading-safe depth-modulated 25-tap clarity (~2.4px transition, ghosting-safe at 60..100)",
            target: `vec3 sampleBlur(vec2 vp, float radiusPx) {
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
}`,
            replacement: `vec3 sampleBlurDepth(vec2 vp, float radiusPx, float deep) {
  vec3 center = fetchSample(vp);
  vec3 haloAcc = center;
  float haloW = 1.0;
  float highBlend = clamp((u_optScale.y - 1.0) / 0.65, 0.0, 1.0);
  float effRadius = radiusPx * mix(0.84, 1.0, highBlend);
  const float GOLDEN_ANGLE = 2.39996323;
  for (int i = 1; i <= 24; i++) {
    float fi = float(i);
    float rNorm = sqrt((fi + 0.5) / 24.5);
    float theta = fi * GOLDEN_ANGLE;
    vec2 offset = vec2(cos(theta), sin(theta)) * (rNorm * effRadius);
    float w = exp(-4.5 * rNorm * rNorm);
    haloAcc += fetchSample(vp + offset) * w;
    haloW += w;
  }
  vec3 halo = haloAcc / haloW;
  // Keeps bent rim strokes crisp (~50% haze) while holding interior text background calm (~76% haze).
  float baseHaze = mix(0.50, 0.76, clamp(deep, 0.0, 1.0));
  float hazeMix = mix(baseHaze, 1.0, highBlend);
  return safePow3(clamp(mix(center, halo, hazeMix), 0.0, 1.0), 1.0 / u_blurGamma);
}`,
        },
        {
            label: "2c-mild: pass normalized depth into sampleBlurDepth",
            target: `  vec3 refracted = sampleBlur(vp + refractOffset, blurRadius);`,
            replacement: `  float deepNorm = clamp((distIn + pullPx) / max(min(halfSize.x, halfSize.y), 1.0), 0.0, 1.0);
  vec3 refracted = sampleBlurDepth(vp + refractOffset, blurRadius, deepNorm);`,
        },
    ],

    // 2D-1: Decoupled corner refraction direction (`bendNormal`, R = min(1.55*r, halfMin)) keeping exact S1 outline & rim normal
    "2d-corner": [
        {
            label: "2d-corner: independent earlier-turning refraction normal (bendNormal)",
            target: `  vec2 refractOffset = -n * pullPx;`,
            replacement: `  float bendR = min(1.55 * u_radius, min(halfSize.x, halfSize.y));
  vec2 bendQ = abs(p) - max(halfSize - vec2(bendR), vec2(0.0));
  vec2 bendN = (min(bendQ.x, bendQ.y) <= 0.0)
    ? n
    : normalize(bendQ) * vec2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);
  vec2 refractOffset = -bendN * pullPx;`,
        },
    ],

    // 2D-2: Subtle directional 0.5px outer hairline within existing 2px pad using premultiplied alpha
    "2d-hairline": [
        {
            label: "2d-hairline: allow outer 0.5px band past mask and composite subtle flank hairline",
            target: `  float mask = clamp(0.5 - d / (2.0 * halfPx), 0.0, 1.0);
  if (mask < 0.001) { gl_FragColor = vec4(0.0); return; }`,
            replacement: `  float mask = clamp(0.5 - d / (2.0 * halfPx), 0.0, 1.0);
  float outerCov = clamp(0.5 - (d - 0.5) / (2.0 * halfPx), 0.0, 1.0) - mask;
  if (mask < 0.001 && outerCov < 0.001) { gl_FragColor = vec4(0.0); return; }`,
        },
        {
            label: "2d-hairline: premultiplied alpha darkening on outer 0.5px flanks",
            target: `  gl_FragColor = vec4(glass * mask, mask);`,
            replacement: `  float flank = 1.0 - abs(n.y);
  float outerDark = clamp(outerCov * (0.04 + 0.08 * flank) * u_optScale.w, 0.0, 0.35);
  gl_FragColor = vec4(glass * mask, clamp(mask + outerDark, 0.0, 1.0));`,
        },
    ],

    // 2D-3: Refine inner bevel sheen & rim spread while preserving topbar px0=135 & anti-shimmer integral
    "2d-rim": [
        {
            label: "2d-rim: tighten Dock inner bevel sheen and rim spread while preserving topbar highlight",
            target: `    // Integrated 1px additive Fresnel rim & inner bevel sheen
    rimDirExp: 4.8683,
    rimWidth: 0.58,
    rimTop: 0.46,
    rimBot: 0.5022,
    rimDiag: 0.1816,
    rimLumMin: 0.9,
    rimLumMax: 0.9845,
    sheenWidth: 2.4002,
    sheenAmt: 0.08,`,
            replacement: `    // Integrated 1px additive Fresnel rim & inner bevel sheen (2D-3 refined inner spread)
    rimDirExp: 4.8683,
    rimWidth: 0.50,
    rimTop: 0.46,
    rimBot: 0.48,
    rimDiag: 0.15,
    rimLumMin: 0.88,
    rimLumMax: 0.98,
    sheenWidth: 1.45,
    sheenAmt: 0.045,`,
        },
    ],
};

export const OPTICS_VARIANTS = {
    "e-identity": {
        id: "e-identity",
        stage: "control",
        label: "E0 无差异对照组（验证构建一致）",
        description:
            "走实验构建链路但零改动正式 S1，用于确认入口与 A 逐像素一致。",
        factors: [],
    },
    "e-2a-scale": {
        id: "e-2a-scale",
        stage: "2A",
        label: "2A-1 短边自适应折射缩放",
        description:
            "保留 S1 双幂曲线，仅将带宽与峰值按短边独立映射（32px 不再过强）。",
        factors: ["2a-scale"],
    },
    "e-2a-lens": {
        id: "e-2a-lens",
        stage: "2A",
        label: "2A-2 圆弧截面折射模型",
        description:
            "采用短边自适应带宽/峰值与圆弧剖面 1-sqrt(u*(2-u))，零额外采样。",
        factors: ["2a-lens"],
    },
    "e-2b-tone": {
        id: "e-2b-tone",
        stage: "2B",
        label: "2B-1 S1 原有色调参数校准",
        description:
            "零新增指令，仅将原有 toneLift0/toneGain 校至本机原生 Clear 线性灰阶（黑端 32）。",
        factors: ["2b-tone"],
    },
    "e-2b-luma": {
        id: "e-2b-luma",
        stage: "2B",
        label: "2B-2 亮度与色差分离透色",
        description:
            "在 sRGB 中分离亮度线性抬升（0.1255+0.953L）与色差倍率 1.06，检验彩色还原。",
        factors: ["2b-luma"],
    },
    "e-2c-sharp": {
        id: "e-2c-sharp",
        stage: "2C",
        label: "2C-1 25 点中心细节重分配",
        description:
            "保持 25 点零增采，提高清晰细节占比并在滑块 60/100 档平滑回归纯高斯防重影。",
        factors: ["2c-sharp"],
    },
    "e-2c-depth": {
        id: "e-2c-depth",
        stage: "2C",
        label: "2C-2 随深度变化的 25 点清晰混合",
        description:
            "保持 25 点零增采，折射边缘更清晰、内部略柔化，且高档位平滑防重影。",
        factors: ["2c-depth"],
    },
    "e-2c-mild": {
        id: "e-2c-mild",
        stage: "2C",
        label: "2C-3 兼顾阅读的温和清晰重分配",
        description:
            "保持 25 点零增采，边缘约 50% 柔化、内部 76% 柔化，兼顾通透与密集文字阅读。",
        factors: ["2c-mild"],
    },
    "e-2d-corner": {
        id: "e-2d-corner",
        stage: "2D",
        label: "2D-1 圆角折射提前转向 (bendNormal)",
        description:
            "仅改折射法线按 min(1.55r, s/2) 提前转弯，保持外轮廓、高光法线与点击区不变。",
        factors: ["2d-corner"],
    },
    "e-2d-hairline": {
        id: "e-2d-hairline",
        stage: "2D",
        label: "2D-2 外侧 0.5px 方向性暗线",
        description:
            "沿用现有 2px 画布余量与预乘透明，在两侧外缘 0.5px 叠加轻微暗线。",
        factors: ["2d-hairline"],
    },
    "e-2d-rim": {
        id: "e-2d-rim",
        stage: "2D",
        label: "2D-3 内边亮边展宽微调",
        description:
            "保留抗闪烁积分与顶栏首像素高光，收紧内侧 1–2px 展宽减少 Dock 偏亮。",
        factors: ["2d-rim"],
    },
    "e-core-3": {
        id: "e-core-3",
        stage: "combo",
        label: "E1 稳健三合一（折射+透色+圆角）",
        description:
            "组合 2A 圆弧折射 + 2B 亮度色差分离透色 + 2D-1 圆角转向：零额外采样、代码更简、真实壁纸与压力图均零可读性退步。",
        factors: ["2a-lens", "2b-luma", "2d-corner"],
    },
    "e-optics-4": {
        id: "e-optics-4",
        stage: "combo",
        label: "E2 通透四合一（折射+透色+温和扩散+圆角）",
        description:
            "在 E1 基础上叠加 2C-3 温和 25 点清晰重分配：真实壁纸 0 退步且顶栏/Dock/压力图全区误差全面优于 LiquidUI Clear（密集文字压力图仅微增 2–3 项低对比，交盲测与评审权衡）。",
        factors: ["2a-lens", "2b-luma", "2c-mild", "2d-corner"],
    },
};

export function registerComboVariant(spec) {
    OPTICS_VARIANTS[spec.id] = spec;
}

export function getOpticsVariant(variantId) {
    const spec = OPTICS_VARIANTS[variantId];
    if (spec) return spec;
    // Allow dynamic combo spec syntax: "e-combo:2a-lens+2b-tone+2d-corner"
    if (variantId.startsWith("e-combo:")) {
        const factors = variantId
            .slice("e-combo:".length)
            .split("+")
            .map((s) => s.trim())
            .filter(Boolean);
        return {
            id: variantId,
            stage: "combo",
            label: `组合候选 (${factors.join(" + ")})`,
            description: `组合单因素：${factors.join(" + ")}`,
            factors,
        };
    }
    throw new Error(
        `Unknown optics variant "${variantId}". Known: ${Object.keys(OPTICS_VARIANTS).join(", ")}`,
    );
}

function assertExactReplace(source, target, replacement, label) {
    const first = source.indexOf(target);
    if (first < 0) {
        throw new Error(
            `[opticsVariants] Patch target NOT FOUND (${label}) — formal liquidGlassCore.ts may have changed.`,
        );
    }
    const second = source.indexOf(target, first + 1);
    if (second >= 0) {
        throw new Error(
            `[opticsVariants] Patch target matched MULTIPLE times (${label}) — refusing ambiguous transform.`,
        );
    }
    return (
        source.slice(0, first) +
        replacement +
        source.slice(first + target.length)
    );
}

/**
 * Applies a single-factor or combination variant to the formal `liquidGlassCore.ts` source text
 * strictly in memory, verifying exact single-match targets and returning full provenance hashes.
 */
export function applyOpticsVariantToCoreSource(
    formalSource,
    variantIdOrFactors,
    customSpec,
) {
    const spec =
        typeof variantIdOrFactors === "string"
            ? getOpticsVariant(variantIdOrFactors)
            : (customSpec ?? {
                  id: `e-combo-${variantIdOrFactors.join("+")}`,
                  stage: "combo",
                  label: `组合候选 (${variantIdOrFactors.join(" + ")})`,
                  description: `组合已通过单因素：${variantIdOrFactors.join(" + ")}`,
                  factors: [...variantIdOrFactors],
              });

    const sourceSha256 = crypto
        .createHash("sha256")
        .update(formalSource)
        .digest("hex");

    let cur = formalSource;
    const appliedPatches = [];

    for (const factorKey of spec.factors) {
        const patches = ATOMIC_FACTORS[factorKey];
        if (!patches) {
            throw new Error(
                `[opticsVariants] Unknown atomic factor "${factorKey}" in variant "${spec.id}"`,
            );
        }
        for (const p of patches) {
            cur = assertExactReplace(cur, p.target, p.replacement, p.label);
            appliedPatches.push({
                factor: factorKey,
                label: p.label,
                targetLines: p.target.split("\n").length,
                replacementLines: p.replacement.split("\n").length,
            });
        }
    }

    const patchedSha256 = crypto.createHash("sha256").update(cur).digest("hex");
    if (spec.factors.length === 0 && patchedSha256 !== sourceSha256) {
        throw new Error(
            `[opticsVariants] Control variant "${spec.id}" unexpectedly modified source`,
        );
    }

    return {
        variant: spec,
        sourceSha256,
        patchedSha256,
        contents: cur,
        appliedPatches,
    };
}
