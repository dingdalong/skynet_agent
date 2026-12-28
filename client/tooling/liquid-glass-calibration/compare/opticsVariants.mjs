/**
 * Single-factor S1 optical shader variants applied strictly in-memory during experimental esbuild bundling.
 *
 * Anchored to the current formal unified-E2 `client/packages/ui/src/liquidGlassCore.ts`:
 * - Zero edits to formal `liquidGlassCore.ts` on disk.
 * - Verifies exact source SHA-256 and exact `matchCount === 1` for every replacement (fails hard otherwise).
 * - Exposes `e-identity` (0-diff control), per-factor ablations (`no-2a-lens`, `no-2b-luma`, `no-2c-mild`,
 *   `no-2d-corner`), `e-legacy-calr3` (full historical pre-E2 Cal-R3 baseline), and optional follow-up probes.
 */
import crypto from "node:crypto";

/**
 * Atomic, non-overlapping source patches against formal `liquidGlassCore.ts`.
 * Every factor targets a distinct region so valid combinations compose cleanly without conflict.
 */
const ATOMIC_FACTORS = {
    // Ablation: revert circular-lens refraction to legacy Cal-R3 dual-power self-similar refraction
    "no-2a-lens": [
        {
            label: "no-2a-lens: revert circular-lens refraction to legacy Cal-R3 dual-power curve",
            target: `  float shorter = min(u_pillRect.z, u_pillRect.w);
  float bevelW = min(u_refractBandMax, max(shorter * u_refractBandRatio, 2.0));
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float lensProfile = 1.0 - sqrt(max(u * (2.0 - u), 0.0));
  float maxPull = min(u_refractPullMax, shorter * u_refractPullRatio);
  float pullPx = maxPull * lensProfile * u_optScale.x;`,
            replacement: `  float bevelW = min(20.76, min(halfSize.x, halfSize.y) * 0.65);
  float u = clamp(distIn / bevelW, 0.0, 1.0);
  float inv = 1.0 - u;
  float cornerMask = clamp(abs(n.x) * abs(n.y) * 2.0, 0.0, 1.0);
  float sizeRefract = bevelW / 20.76;
  float pullPx = (26.48 * safePow(inv, 2.067) + 23.3744 * safePow(inv, 5.5384))
               * sizeRefract * u_optScale.x
               * mix(1.0, 1.031, cornerMask);`,
        },
    ],

    // Ablation: revert decoupled corner refraction direction (`bendN`) to outer SDF normal `n`
    "no-2d-corner": [
        {
            label: "no-2d-corner: revert bendN to outer SDF normal n",
            target: `  // Decoupled earlier-turning corner refraction direction; preserves outer SDF mask and specular rim normal.
  float bendR = min(u_cornerBendRatio * u_radius, min(halfSize.x, halfSize.y));
  vec2 bendQ = abs(p) - max(halfSize - vec2(bendR), vec2(0.0));
  vec2 bendN = (min(bendQ.x, bendQ.y) <= 1e-5)
    ? n
    : normalize(bendQ) * vec2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);
  vec2 refractOffset = -bendN * pullPx;`,
            replacement: `  vec2 refractOffset = -n * pullPx;`,
        },
    ],

    // Ablation: revert depth-modulated clarity (`2c-mild`) to legacy Cal-R3 dual-component Gaussian blur
    "no-2c-mild": [
        {
            label: "no-2c-mild: revert sampleBlurDepth to legacy Cal-R3 dual-component 25-tap blur",
            target: `vec3 sampleBlurDepth(vec2 vp, float radiusPx, float deep) {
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
}`,
            replacement: `vec3 sampleBlurDepth(vec2 vp, float radiusPx, float deep) {
  vec3 acc = fetchSample(vp) * (1.0 + 0.2257);
  float wSum = 1.0 + 0.2257 + deep * 0.0;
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
  return safePow3(clamp(acc / wSum, 0.0, 1.0), 1.0 / u_blurGamma);
}`,
        },
    ],

    // Ablation: revert split luminance/chroma transfer (`2b-luma`) to legacy Cal-R3 cubic tone transfer
    "no-2b-luma": [
        {
            label: "no-2b-luma: revert split luminance transfer to legacy Cal-R3 cubic tone curve",
            target: `  float refLuma = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  float outLuma = u_toneLift * u_optTone.y + u_toneGain * u_optTone.x * refLuma;
  vec3 glass = clamp(vec3(outLuma) + (refracted - vec3(refLuma)) * (u_sat * u_optScale.z), 0.0, 1.0);`,
            replacement: `  float refLuma = dot(refracted, vec3(0.2126, 0.7152, 0.0722));
  vec3 satC = clamp(mix(vec3(refLuma), refracted, 1.0833 * u_optScale.z), 0.0, 1.0);
  vec3 scaled = clamp(satC * (1.06 * u_optTone.x), 0.0, 1.0);
  vec3 oneMinus = max(vec3(1.0) - scaled, vec3(0.0));
  vec3 glass = clamp(
    scaled + (0.153 * oneMinus - 0.075 * scaled * oneMinus + 0.1776 * scaled * scaled * oneMinus) * u_optTone.y,
    0.0,
    1.0
  );`,
        },
    ],

    // Follow-up probe: subtle directional 0.5px outer hairline within existing 2px pad using premultiplied alpha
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

    // Follow-up probe: tighten inner bevel sheen & rim spread while preserving topbar highlight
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
            replacement: `    // Integrated 1px additive Fresnel rim & inner bevel sheen (refined inner spread)
    rimDirExp: 4.8683,
    rimWidth: 0.5,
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
        label: "正式 S1 无差异对照组（验证构建一致）",
        description:
            "走实验构建链路但零改动正式 S1，用于确认实验入口与正式 A 逐像素一致。",
        factors: [],
    },
    "e-ablate-2a": {
        id: "e-ablate-2a",
        stage: "2A",
        label: "消融 2A：回退双幂折射",
        description:
            "仅移除圆弧截面折射并回退旧双幂折射，独立核验 2A 折射收益。",
        factors: ["no-2a-lens"],
    },
    "e-ablate-2b": {
        id: "e-ablate-2b",
        stage: "2B",
        label: "消融 2B：回退旧三次透色",
        description:
            "仅移除亮度/色差分离透色并回退旧三次多项式透色，独立核验 2B 收益。",
        factors: ["no-2b-luma"],
    },
    "e-ablate-2c": {
        id: "e-ablate-2c",
        stage: "2C",
        label: "消融 2C：回退双尾柔和模糊（E1 对照）",
        description:
            "仅移除 25 点随深度清晰混合并回退旧双尾高斯模糊，等价于 E1 三合一。",
        factors: ["no-2c-mild"],
    },
    "e-ablate-2d": {
        id: "e-ablate-2d",
        stage: "2D",
        label: "消融 2D：回退外轮廓折射法线",
        description:
            "仅移除圆角提前转向（bendN）并回退外轮廓法线 n，独立核验 2D-1 收益。",
        factors: ["no-2d-corner"],
    },
    "e-legacy-calr3": {
        id: "e-legacy-calr3",
        stage: "combo",
        label: "旧版 S1（Cal-R3 历史对照）",
        description:
            "完整回退 2A/2B/2C/2D 四项光学升级至旧版 Cal-R3，用于升级前后同场对比。",
        factors: ["no-2a-lens", "no-2b-luma", "no-2c-mild", "no-2d-corner"],
    },
    "e-2d-hairline": {
        id: "e-2d-hairline",
        stage: "2D",
        label: "2D 探索：外侧 0.5px 方向性暗线",
        description:
            "沿用现有 2px 画布余量与预乘透明，在两侧外缘 0.5px 叠加轻微暗线。",
        factors: ["2d-hairline"],
    },
    "e-2d-rim": {
        id: "e-2d-rim",
        stage: "2D",
        label: "2D 探索：内边亮边展宽微调",
        description:
            "保留抗闪烁积分与顶栏首像素高光，收紧内侧 1–2px 展宽减少 Dock 偏亮。",
        factors: ["2d-rim"],
    },
};

export function registerComboVariant(spec) {
    OPTICS_VARIANTS[spec.id] = spec;
}

export function getOpticsVariant(variantId) {
    const spec = OPTICS_VARIANTS[variantId];
    if (spec) return spec;
    // Allow dynamic combo spec syntax: "e-combo:no-2c-mild+2d-rim"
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
                  description: `组合单因素：${variantIdOrFactors.join(" + ")}`,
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
