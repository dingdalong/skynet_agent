/**
 * Optical metrology & SDF-zoned error analysis for S1 Liquid Glass vs LiquidUI vs macOS Native.
 *
 * Pure, zero-dependency pixel analysis reusing DecodedPng from report.ts.
 * Separates geometry/displacement, diffusion transition width, tone/color fidelity,
 * rim/hairline lighting, and native ground-truth quality auditing.
 */
import type { DecodedPng } from "./report.ts";
import type { MeasuredPillGeometry } from "./scenes.tsx";

export interface ZoneMetricBucket {
    readonly mae: number | null;
    readonly pixelCount: number;
}

export interface ZonedPillErrorReport {
    readonly pillId: string;
    readonly isDock: boolean;
    readonly outer_0_1: ZoneMetricBucket;
    readonly inner_0_1: ZoneMetricBucket;
    readonly inner_1_4: ZoneMetricBucket;
    readonly inner_4_mid: ZoneMetricBucket;
    readonly center: ZoneMetricBucket;
    readonly inside_all: ZoneMetricBucket;
    readonly corners: ZoneMetricBucket;
    /** Signed mean (test - native) per channel in zero-displacement center (Dock d<=-21, topbar d<=-12). */
    readonly centerBiasRgb: [number, number, number] | null;
    readonly centerBiasMean: number | null;
    /** Center MAE after subtracting a single constant per-image scalar bias (offline diagnostic only). */
    readonly centerBiasRemovedMae: number | null;
    /** Legacy inset-4px rectangular MAE kept strictly separate for traceability. */
    readonly legacyInset4Mae: number | null;
}

export interface RefractionRowPoint {
    readonly withinCss: number;
    readonly displacementCss: number;
    readonly signalStrength: number;
}

export interface RefractionProfileResult {
    readonly method: "grid-phase" | "single-line-centroid";
    readonly edge: "top" | "bottom";
    readonly rows: RefractionRowPoint[];
    readonly at1_25Css: number | null;
    readonly at8_25Css: number | null;
    readonly monotonicNonIncreasing: boolean;
    readonly maxJumpCss: number;
}

export interface RefractionComparisonSummary {
    readonly mae1to4Css: number | null;
    readonly mae4to10Css: number | null;
    readonly maxAbsDiff1to10Css: number | null;
    readonly comparedRows: number;
}

export interface StepTransitionResult {
    readonly width10to90Css: number | null;
    readonly darkPlateauRgb: [number, number, number] | null;
    readonly lightPlateauRgb: [number, number, number] | null;
    readonly darkPlateauGray: number | null;
    readonly lightPlateauGray: number | null;
    readonly valid: boolean;
}

export interface EdgeLightingSample {
    /** Inner top edge first 2 physical pixels over dark backdrop (mean RGB gray 0..255). */
    readonly topInnerPx0Gray: number | null;
    readonly topInnerPx1Gray: number | null;
    /** Outer flank first physical pixel immediately outside right edge over bright backdrop. */
    readonly rightOuterPx0Gray: number | null;
}

export interface TonePatchReading {
    readonly name: string;
    readonly testRgb: [number, number, number];
    readonly nativeRgb: [number, number, number] | null;
    readonly maeVsNative: number | null;
    readonly biasVsNative: number | null;
}

export interface NativePlateQualityAudit {
    readonly sceneId: string;
    readonly viewportId: "wide" | "narrow";
    readonly style: "regular" | "clear";
    readonly active: boolean | null;
    readonly key: boolean | null;
    readonly consecutiveFrameMae: number | null;
    readonly uncoveredBgMae: number | null;
    readonly interiorGradMean: number | null;
    readonly rimEdgeContrast: number | null;
    readonly valid: boolean;
    readonly issues: string[];
}

function round2(n: number): number {
    return Math.round(n * 100) / 100;
}

function round3(n: number): number {
    return Math.round(n * 1000) / 1000;
}

/**
 * Exact Euclidean L2 rounded-rectangle SDF matching liquidGlassCore.ts (`sdRoundRect`).
 * Negative inside the pill, 0 on the boundary, positive outside.
 */
export function sdRoundRectCss(
    px: number,
    py: number,
    halfW: number,
    halfH: number,
    r: number,
): number {
    const cr = Math.min(Math.max(0, r), Math.min(halfW, halfH));
    const qx = Math.abs(px) - Math.max(halfW - cr, 0);
    const qy = Math.abs(py) - Math.max(halfH - cr, 0);
    const mx = Math.max(qx, 0);
    const my = Math.max(qy, 0);
    return Math.hypot(mx, my) + Math.min(Math.max(qx, qy), 0) - cr;
}

function readRgb(
    img: DecodedPng,
    xPx: number,
    yPx: number,
): [number, number, number] {
    const cx = Math.max(0, Math.min(img.width - 1, xPx));
    const cy = Math.max(0, Math.min(img.height - 1, yPx));
    const idx = (cy * img.width + cx) * 4;
    return [img.data[idx], img.data[idx + 1], img.data[idx + 2]];
}

function rgbGray(rgb: [number, number, number]): number {
    return (rgb[0] + rgb[1] + rgb[2]) / 3;
}

export function computeImageRegionMae(
    a: DecodedPng,
    b: DecodedPng,
    xPx: number,
    yPx: number,
    wPx: number,
    hPx: number,
    stride = 1,
): number | null {
    if (a.width !== b.width || a.height !== b.height) return null;
    const x0 = Math.max(0, Math.floor(xPx));
    const y0 = Math.max(0, Math.floor(yPx));
    const x1 = Math.min(a.width, Math.ceil(xPx + wPx));
    const y1 = Math.min(a.height, Math.ceil(yPx + hPx));
    let sum = 0;
    let count = 0;
    for (let y = y0; y < y1; y += stride) {
        for (let x = x0; x < x1; x += stride) {
            const idx = (y * a.width + x) * 4;
            sum +=
                Math.abs(a.data[idx] - b.data[idx]) +
                Math.abs(a.data[idx + 1] - b.data[idx + 1]) +
                Math.abs(a.data[idx + 2] - b.data[idx + 2]);
            count += 3;
        }
    }
    return count > 0 ? round2(sum / count) : null;
}

/**
 * Computes exact 2x pixel-center SDF zoned RGB MAE between a test glass image and native reference.
 */
export function computeZonedPillMetrics(
    nativeImg: DecodedPng,
    testImg: DecodedPng,
    pill: MeasuredPillGeometry,
    dpr: number,
    isDock: boolean,
): ZonedPillErrorReport | null {
    if (
        nativeImg.width !== testImg.width ||
        nativeImg.height !== testImg.height
    ) {
        return null;
    }

    const halfW = pill.w * 0.5;
    const halfH = pill.h * 0.5;
    const cx = pill.x + halfW;
    const cy = pill.y + halfH;
    const r = Math.min(Math.max(0, pill.radius), Math.min(halfW, halfH));
    const midThreshold = isDock ? 20 : 12;
    const biasThreshold = isDock ? 21 : 12;
    const padCss = 2;

    const x0 = Math.max(0, Math.floor((pill.x - padCss) * dpr));
    const y0 = Math.max(0, Math.floor((pill.y - padCss) * dpr));
    const x1 = Math.min(
        nativeImg.width,
        Math.ceil((pill.x + pill.w + padCss) * dpr),
    );
    const y1 = Math.min(
        nativeImg.height,
        Math.ceil((pill.y + pill.h + padCss) * dpr),
    );

    const acc = {
        outer_0_1: { sum: 0, px: 0 },
        inner_0_1: { sum: 0, px: 0 },
        inner_1_4: { sum: 0, px: 0 },
        inner_4_mid: { sum: 0, px: 0 },
        center: { sum: 0, px: 0 },
        inside_all: { sum: 0, px: 0 },
        corners: { sum: 0, px: 0 },
    };

    let biasR = 0;
    let biasG = 0;
    let biasB = 0;
    let biasPx = 0;
    const biasPixels: Array<[number, number, number]> = [];

    for (let y = y0; y < y1; y++) {
        const yCss = (y + 0.5) / dpr;
        const py = yCss - cy;
        for (let x = x0; x < x1; x++) {
            const xCss = (x + 0.5) / dpr;
            const px = xCss - cx;
            const d = sdRoundRectCss(px, py, halfW, halfH, r);
            if (d > 1.0) continue;

            const idx = (y * nativeImg.width + x) * 4;
            const dr = testImg.data[idx] - nativeImg.data[idx];
            const dg = testImg.data[idx + 1] - nativeImg.data[idx + 1];
            const db = testImg.data[idx + 2] - nativeImg.data[idx + 2];
            const absErr = Math.abs(dr) + Math.abs(dg) + Math.abs(db);

            if (d > 0 && d <= 1.0) {
                acc.outer_0_1.sum += absErr;
                acc.outer_0_1.px += 1;
                continue;
            }

            // Inside outline (d <= 0)
            const distIn = -d;
            acc.inside_all.sum += absErr;
            acc.inside_all.px += 1;

            if (distIn <= 1.0) {
                acc.inner_0_1.sum += absErr;
                acc.inner_0_1.px += 1;
            } else if (distIn <= 4.0) {
                acc.inner_1_4.sum += absErr;
                acc.inner_1_4.px += 1;
            } else if (distIn < midThreshold) {
                acc.inner_4_mid.sum += absErr;
                acc.inner_4_mid.px += 1;
            } else {
                acc.center.sum += absErr;
                acc.center.px += 1;
            }

            if (
                Math.abs(px) > Math.max(0, halfW - r) &&
                Math.abs(py) > Math.max(0, halfH - r)
            ) {
                acc.corners.sum += absErr;
                acc.corners.px += 1;
            }

            if (distIn >= biasThreshold) {
                biasR += dr;
                biasG += dg;
                biasB += db;
                biasPx += 1;
                biasPixels.push([dr, dg, db]);
            }
        }
    }

    const fin = (b: { sum: number; px: number }): ZoneMetricBucket => ({
        mae: b.px > 0 ? round2(b.sum / (b.px * 3)) : null,
        pixelCount: b.px,
    });

    let centerBiasRgb: [number, number, number] | null = null;
    let centerBiasMean: number | null = null;
    let centerBiasRemovedMae: number | null = null;
    if (biasPx > 0) {
        const mr = biasR / biasPx;
        const mg = biasG / biasPx;
        const mb = biasB / biasPx;
        const scalar = (mr + mg + mb) / 3;
        centerBiasRgb = [round2(mr), round2(mg), round2(mb)];
        centerBiasMean = round2(scalar);
        let sumRemoved = 0;
        for (const [dr, dg, db] of biasPixels) {
            sumRemoved +=
                Math.abs(dr - scalar) +
                Math.abs(dg - scalar) +
                Math.abs(db - scalar);
        }
        centerBiasRemovedMae = round2(sumRemoved / (biasPx * 3));
    }

    const legacyInset4Mae = computeImageRegionMae(
        nativeImg,
        testImg,
        (pill.x + 4) * dpr,
        (pill.y + 4) * dpr,
        Math.max(4, (pill.w - 8) * dpr),
        Math.max(4, (pill.h - 8) * dpr),
        2,
    );

    return {
        pillId: pill.id,
        isDock,
        outer_0_1: fin(acc.outer_0_1),
        inner_0_1: fin(acc.inner_0_1),
        inner_1_4: fin(acc.inner_1_4),
        inner_4_mid: fin(acc.inner_4_mid),
        center: fin(acc.center),
        inside_all: fin(acc.inside_all),
        corners: fin(acc.corners),
        centerBiasRgb,
        centerBiasMean,
        centerBiasRemovedMae,
        legacyInset4Mae,
    };
}

/**
 * Estimates straight-edge inward refraction displacement (CSS px) from periodic 45-deg colored
 * diagonals (such as stress-grid.png with period 24 CSS px) using fundamental R-G phase difference,
 * unwrapped continuously from interior toward the edge.
 */
export function measurePeriodicGridRefraction(
    glassImg: DecodedPng,
    rawBgImg: DecodedPng,
    pill: MeasuredPillGeometry,
    dpr: number,
    edge: "top" | "bottom",
    xStartCss: number,
    xEndCss: number,
    periodCss = 24,
    maxWithinCss = 20,
): RefractionProfileResult {
    const x0Px = Math.max(0, Math.round(xStartCss * dpr));
    const x1Px = Math.min(glassImg.width, Math.round(xEndCss * dpr));
    const k = (2 * Math.PI) / periodCss;

    const rowPhase = (
        img: DecodedPng,
        yPx: number,
    ): { phase: number; amp: number } => {
        let re = 0;
        let im = 0;
        let n = 0;
        for (let x = x0Px; x < x1Px; x++) {
            const xCss = (x + 0.5) / dpr;
            const [r, g] = readRgb(img, x, yPx);
            const sig = r - g;
            const ang = k * xCss;
            re += sig * Math.cos(ang);
            im += sig * Math.sin(ang);
            n += 1;
        }
        if (n === 0) return { phase: 0, amp: 0 };
        re /= n;
        im /= n;
        return { phase: Math.atan2(im, re), amp: Math.hypot(re, im) };
    };

    const limitWithin = Math.min(maxWithinCss, pill.h * 0.5);
    const stepCss = 1 / dpr;
    const rawRows: Array<{
        withinCss: number;
        wrappedDeltaRad: number;
        amp: number;
    }> = [];

    for (let within = 0.75; within <= limitWithin + 1e-4; within += stepCss) {
        const yCss =
            edge === "top" ? pill.y + within : pill.y + pill.h - within;
        const yPx = Math.floor(yCss * dpr);
        if (yPx < 0 || yPx >= glassImg.height) continue;
        const gp = rowPhase(glassImg, yPx);
        const bp = rowPhase(rawBgImg, yPx);
        // On a +45 deg bottom-left -> top-right line (x + y = const):
        // Pulling sample inward from top edge (+dy) shifts x_line by -dy, so phase(glass) - phase(bg) has sign -k*pull.
        // Pulling inward from bottom edge (-dy) shifts x_line by +dy, so phase(glass) - phase(bg) has sign +k*pull.
        const rawDiff =
            edge === "top" ? bp.phase - gp.phase : gp.phase - bp.phase;
        let wrapped = rawDiff;
        while (wrapped > Math.PI) wrapped -= 2 * Math.PI;
        while (wrapped < -Math.PI) wrapped += 2 * Math.PI;
        rawRows.push({
            withinCss: round2(within),
            wrappedDeltaRad: wrapped,
            amp: round2(gp.amp),
        });
    }

    // Unwrap from deep interior (where displacement ≈ 0) outward toward edge.
    const unwrapped: RefractionRowPoint[] = new Array(rawRows.length);
    let prevRad = 0;
    for (let i = rawRows.length - 1; i >= 0; i--) {
        let cur = rawRows[i].wrappedDeltaRad;
        if (i === rawRows.length - 1) {
            prevRad = cur;
        } else {
            while (cur - prevRad > Math.PI) cur -= 2 * Math.PI;
            while (cur - prevRad < -Math.PI) cur += 2 * Math.PI;
            prevRad = cur;
        }
        unwrapped[i] = {
            withinCss: rawRows[i].withinCss,
            displacementCss: round2((cur / (2 * Math.PI)) * periodCss),
            signalStrength: rawRows[i].amp,
        };
    }

    return summarizeRefractionRows("grid-phase", edge, unwrapped);
}

/**
 * Estimates straight-edge inward refraction displacement directly from an isolated non-repeating
 * 45-degree colored diagonal (optics-ramp.png), avoiding any periodic phase ambiguity.
 */
export function measureSingleLineRefraction(
    glassImg: DecodedPng,
    rawBgImg: DecodedPng,
    pill: MeasuredPillGeometry,
    dpr: number,
    edge: "top" | "bottom",
    xStartCss: number,
    xEndCss: number,
    channelMode: "red" | "cyan",
    maxWithinCss = 20,
): RefractionProfileResult {
    const x0Px = Math.max(0, Math.round(xStartCss * dpr));
    const x1Px = Math.min(glassImg.width, Math.round(xEndCss * dpr));

    const scorePixel = (rgb: [number, number, number]): number => {
        if (channelMode === "red") {
            return Math.max(0, rgb[0] - Math.max(rgb[1], rgb[2]) - 24);
        }
        // cyan-emerald: high G & B, low R
        return Math.max(0, 0.5 * (rgb[1] + rgb[2]) - rgb[0] - 24);
    };

    const centroidX = (
        img: DecodedPng,
        yPx: number,
    ): { xCss: number | null; strength: number } => {
        let wSum = 0;
        let xSum = 0;
        let maxW = 0;
        for (let x = x0Px; x < x1Px; x++) {
            const w = scorePixel(readRgb(img, x, yPx));
            if (w <= 0) continue;
            const w2 = w * w;
            wSum += w2;
            xSum += ((x + 0.5) / dpr) * w2;
            if (w > maxW) maxW = w;
        }
        if (wSum <= 1e-3 || maxW < 10) return { xCss: null, strength: maxW };
        return { xCss: xSum / wSum, strength: maxW };
    };

    const limitWithin = Math.min(maxWithinCss, pill.h * 0.5);
    const stepCss = 1 / dpr;
    const rows: RefractionRowPoint[] = [];

    for (let within = 0.75; within <= limitWithin + 1e-4; within += stepCss) {
        const yCss =
            edge === "top" ? pill.y + within : pill.y + pill.h - within;
        const yPx = Math.floor(yCss * dpr);
        if (yPx < 0 || yPx >= glassImg.height) continue;
        const gc = centroidX(glassImg, yPx);
        const bc = centroidX(rawBgImg, yPx);
        if (gc.xCss === null || bc.xCss === null) continue;
        // On a bottom-left -> top-right 45-deg line (x + y = const):
        // Sampling at y + pull shifts x_seen to x_bg - pull -> pull = x_bg - x_glass (top edge)
        // Sampling at y - pull shifts x_seen to x_bg + pull -> pull = x_glass - x_bg (bottom edge)
        const disp = edge === "top" ? bc.xCss - gc.xCss : gc.xCss - bc.xCss;
        rows.push({
            withinCss: round2(within),
            displacementCss: round2(disp),
            signalStrength: round2(gc.strength),
        });
    }

    return summarizeRefractionRows("single-line-centroid", edge, rows);
}

function summarizeRefractionRows(
    method: "grid-phase" | "single-line-centroid",
    edge: "top" | "bottom",
    rows: RefractionRowPoint[],
): RefractionProfileResult {
    const findNear = (target: number): number | null => {
        let best: RefractionRowPoint | null = null;
        let bestD = Infinity;
        for (const r of rows) {
            const d = Math.abs(r.withinCss - target);
            if (d < bestD && d <= 0.3) {
                bestD = d;
                best = r;
            }
        }
        return best ? best.displacementCss : null;
    };

    let monotonic = true;
    let maxJump = 0;
    for (let i = 1; i < rows.length; i++) {
        const diff = rows[i].displacementCss - rows[i - 1].displacementCss;
        if (diff > 0.6) monotonic = false;
        const jump = Math.abs(diff);
        if (jump > maxJump) maxJump = jump;
    }

    return {
        method,
        edge,
        rows,
        at1_25Css: findNear(1.25),
        at8_25Css: findNear(8.25),
        monotonicNonIncreasing: monotonic,
        maxJumpCss: round2(maxJump),
    };
}

export function compareRefractionProfiles(
    testProf: RefractionProfileResult,
    nativeProf: RefractionProfileResult,
): RefractionComparisonSummary {
    const nativeByWithin = new Map<number, number>();
    for (const r of nativeProf.rows) {
        nativeByWithin.set(Math.round(r.withinCss * 4), r.displacementCss);
    }

    let sum1to4 = 0;
    let n1to4 = 0;
    let sum4to10 = 0;
    let n4to10 = 0;
    let maxDiff = 0;
    let total = 0;

    for (const r of testProf.rows) {
        const key = Math.round(r.withinCss * 4);
        const nat = nativeByWithin.get(key);
        if (nat === undefined) continue;
        const absDiff = Math.abs(r.displacementCss - nat);
        total += 1;
        if (r.withinCss >= 1.0 && r.withinCss <= 4.0) {
            sum1to4 += absDiff;
            n1to4 += 1;
        } else if (r.withinCss > 4.0 && r.withinCss <= 10.0) {
            sum4to10 += absDiff;
            n4to10 += 1;
        }
        if (r.withinCss >= 1.0 && r.withinCss <= 10.0 && absDiff > maxDiff) {
            maxDiff = absDiff;
        }
    }

    return {
        mae1to4Css: n1to4 > 0 ? round2(sum1to4 / n1to4) : null,
        mae4to10Css: n4to10 > 0 ? round2(sum4to10 / n4to10) : null,
        maxAbsDiff1to10Css: total > 0 ? round2(maxDiff) : null,
        comparedRows: total,
    };
}

/**
 * Measures 10%–90% horizontal step transition width (CSS px) across a vertical B/W split,
 * plus pure dark and bright plateau sRGB values.
 */
export function measureStepTransitionWidth(
    img: DecodedPng,
    xSplitCss: number,
    yCss: number,
    halfSpanCss: number,
    dpr: number,
): StepTransitionResult {
    const yPx = Math.max(0, Math.min(img.height - 1, Math.floor(yCss * dpr)));
    const x0Px = Math.max(0, Math.floor((xSplitCss - halfSpanCss) * dpr));
    const x1Px = Math.min(
        img.width - 1,
        Math.ceil((xSplitCss + halfSpanCss) * dpr),
    );
    if (x1Px - x0Px < 6) {
        return {
            width10to90Css: null,
            darkPlateauRgb: null,
            lightPlateauRgb: null,
            darkPlateauGray: null,
            lightPlateauGray: null,
            valid: false,
        };
    }

    const xs: number[] = [];
    const vals: number[] = [];
    const rgbs: Array<[number, number, number]> = [];
    for (let x = x0Px; x <= x1Px; x++) {
        const rgb = readRgb(img, x, yPx);
        xs.push((x + 0.5) / dpr);
        vals.push(rgbGray(rgb));
        rgbs.push(rgb);
    }

    // Estimate left & right plateaus from outermost 25% of span on each side
    const edgeCount = Math.max(2, Math.floor(vals.length * 0.2));
    const avgRgb = (start: number, end: number): [number, number, number] => {
        let r = 0;
        let g = 0;
        let b = 0;
        const n = end - start;
        for (let i = start; i < end; i++) {
            r += rgbs[i][0];
            g += rgbs[i][1];
            b += rgbs[i][2];
        }
        return [round2(r / n), round2(g / n), round2(b / n)];
    };

    const leftRgb = avgRgb(0, edgeCount);
    const rightRgb = avgRgb(vals.length - edgeCount, vals.length);
    const leftVal = rgbGray(leftRgb);
    const rightVal = rgbGray(rightRgb);
    const span = Math.abs(rightVal - leftVal);
    if (span < 30) {
        return {
            width10to90Css: null,
            darkPlateauRgb: leftVal <= rightVal ? leftRgb : rightRgb,
            lightPlateauRgb: leftVal <= rightVal ? rightRgb : leftRgb,
            darkPlateauGray: round2(Math.min(leftVal, rightVal)),
            lightPlateauGray: round2(Math.max(leftVal, rightVal)),
            valid: false,
        };
    }

    const ascending = rightVal > leftVal;
    const lo = Math.min(leftVal, rightVal);
    const hi = Math.max(leftVal, rightVal);
    const t10 = lo + 0.1 * (hi - lo);
    const t90 = lo + 0.9 * (hi - lo);

    const findCrossing = (target: number): number | null => {
        for (let i = 1; i < vals.length; i++) {
            const v0 = vals[i - 1];
            const v1 = vals[i];
            if (ascending && v0 <= target && v1 >= target && v1 > v0) {
                const f = (target - v0) / (v1 - v0);
                return xs[i - 1] + f * (xs[i] - xs[i - 1]);
            }
            if (!ascending && v0 >= target && v1 <= target && v0 > v1) {
                const f = (v0 - target) / (v0 - v1);
                return xs[i - 1] + f * (xs[i] - xs[i - 1]);
            }
        }
        return null;
    };

    const x10 = findCrossing(t10);
    const x90 = findCrossing(t90);
    const width10to90Css =
        x10 !== null && x90 !== null ? round2(Math.abs(x90 - x10)) : null;

    return {
        width10to90Css,
        darkPlateauRgb: ascending ? leftRgb : rightRgb,
        lightPlateauRgb: ascending ? rightRgb : leftRgb,
        darkPlateauGray: round2(lo),
        lightPlateauGray: round2(hi),
        valid: width10to90Css !== null,
    };
}

/**
 * Samples inner top-edge physical pixels (rim highlight) and outer right-flank physical pixel
 * (outer hairline) at exact CSS coordinates.
 */
export function measureEdgeLighting(
    img: DecodedPng,
    pill: MeasuredPillGeometry,
    dpr: number,
    topSampleXCss: number,
    flankSampleYCss: number,
): EdgeLightingSample {
    const topX = Math.round(topSampleXCss * dpr);
    const topY0 = Math.round(pill.y * dpr);
    const topInnerPx0Gray =
        topY0 >= 0 && topY0 < img.height
            ? round2(rgbGray(readRgb(img, topX, topY0)))
            : null;
    const topInnerPx1Gray =
        topY0 + 1 >= 0 && topY0 + 1 < img.height
            ? round2(rgbGray(readRgb(img, topX, topY0 + 1)))
            : null;

    const rightOutX = Math.round((pill.x + pill.w) * dpr);
    const flankY = Math.round(flankSampleYCss * dpr);
    const rightOuterPx0Gray =
        rightOutX >= 0 &&
        rightOutX < img.width &&
        flankY >= 0 &&
        flankY < img.height
            ? round2(rgbGray(readRgb(img, rightOutX, flankY)))
            : null;

    return {
        topInnerPx0Gray,
        topInnerPx1Gray,
        rightOuterPx0Gray,
    };
}

/**
 * Measures grayscale & saturated color patch fidelity inside a pill on optics-ramp.png.
 */
export function measureTonePatches(
    testImg: DecodedPng,
    nativeImg: DecodedPng | null,
    patches: ReadonlyArray<{
        readonly name: string;
        readonly x: number;
        readonly y: number;
        readonly w: number;
        readonly h: number;
    }>,
    dpr: number,
): TonePatchReading[] {
    const meanRgb = (
        img: DecodedPng,
        xCss: number,
        yCss: number,
        wCss: number,
        hCss: number,
    ): [number, number, number] => {
        const x0 = Math.max(0, Math.floor(xCss * dpr));
        const y0 = Math.max(0, Math.floor(yCss * dpr));
        const x1 = Math.min(img.width, Math.ceil((xCss + wCss) * dpr));
        const y1 = Math.min(img.height, Math.ceil((yCss + hCss) * dpr));
        let r = 0;
        let g = 0;
        let b = 0;
        let n = 0;
        for (let y = y0; y < y1; y++) {
            for (let x = x0; x < x1; x++) {
                const idx = (y * img.width + x) * 4;
                r += img.data[idx];
                g += img.data[idx + 1];
                b += img.data[idx + 2];
                n += 1;
            }
        }
        return n > 0
            ? [round2(r / n), round2(g / n), round2(b / n)]
            : [0, 0, 0];
    };

    return patches.map((p) => {
        const testRgb = meanRgb(testImg, p.x, p.y, p.w, p.h);
        const nativeRgb = nativeImg
            ? meanRgb(nativeImg, p.x, p.y, p.w, p.h)
            : null;
        const maeVsNative = nativeRgb
            ? round2(
                  (Math.abs(testRgb[0] - nativeRgb[0]) +
                      Math.abs(testRgb[1] - nativeRgb[1]) +
                      Math.abs(testRgb[2] - nativeRgb[2])) /
                      3,
              )
            : null;
        const biasVsNative = nativeRgb
            ? round2(
                  (testRgb[0] -
                      nativeRgb[0] +
                      (testRgb[1] - nativeRgb[1]) +
                      (testRgb[2] - nativeRgb[2])) /
                      3,
              )
            : null;
        return {
            name: p.name,
            testRgb,
            nativeRgb,
            maeVsNative,
            biasVsNative,
        };
    });
}

/**
 * Audits a captured macOS NSGlassEffectView ground-truth plate for:
 * 1) Active/key window status,
 * 2) Consecutive-frame stability (no mid-transition blur),
 * 3) Uncovered wallpaper parity against Web A,
 * 4) Clear-glass refraction & rim signal presence (catches flat/frosted inactive-window fallback
 *    even when consecutive frames are 100% stable!).
 */
export function auditNativePlateQuality(opts: {
    sceneId: string;
    viewportId: "wide" | "narrow";
    style: "regular" | "clear";
    img: DecodedPng | null;
    prevImg?: DecodedPng | null;
    webAImg?: DecodedPng | null;
    pills: readonly MeasuredPillGeometry[];
    viewportWidth: number;
    dpr: number;
    active: boolean | null;
    key: boolean | null;
}): NativePlateQualityAudit {
    const issues: string[] = [];
    if (!opts.img) {
        return {
            sceneId: opts.sceneId,
            viewportId: opts.viewportId,
            style: opts.style,
            active: opts.active,
            key: opts.key,
            consecutiveFrameMae: null,
            uncoveredBgMae: null,
            interiorGradMean: null,
            rimEdgeContrast: null,
            valid: false,
            issues: ["NATIVE_IMAGE_MISSING"],
        };
    }

    if (opts.active === false || opts.key === false) {
        issues.push(
            `NATIVE_WINDOW_INACTIVE(active=${String(opts.active)},key=${String(opts.key)})`,
        );
    }

    const consecutiveFrameMae = opts.prevImg
        ? computeImageRegionMae(
              opts.img,
              opts.prevImg,
              0,
              0,
              opts.img.width,
              opts.img.height,
              2,
          )
        : null;
    if (consecutiveFrameMae !== null && consecutiveFrameMae > 0.5) {
        issues.push(`NATIVE_UNSTABLE_TRANSITION(mae=${consecutiveFrameMae})`);
    }

    const uncoveredBgMae = opts.webAImg
        ? computeImageRegionMae(
              opts.img,
              opts.webAImg,
              Math.round(opts.viewportWidth * 0.2 * opts.dpr),
              Math.round(220 * opts.dpr),
              Math.round(opts.viewportWidth * 0.6 * opts.dpr),
              Math.round(240 * opts.dpr),
              4,
          )
        : null;
    if (uncoveredBgMae !== null && uncoveredBgMae > 2.5) {
        issues.push(`NATIVE_UNCOVERED_BG_MISMATCH(mae=${uncoveredBgMae})`);
    }

    // Measure interior high-frequency gradient & rim contrast on Dock (or widest pill)
    const targetPill =
        opts.pills.find((p) => p.id === "dock") ?? opts.pills[0] ?? null;
    let interiorGradMean: number | null = null;
    let rimEdgeContrast: number | null = null;

    if (targetPill) {
        const x0 = Math.max(1, Math.floor((targetPill.x + 8) * opts.dpr));
        const x1 = Math.min(
            opts.img.width - 2,
            Math.ceil((targetPill.x + targetPill.w - 8) * opts.dpr),
        );
        const y0 = Math.max(1, Math.floor((targetPill.y + 8) * opts.dpr));
        const y1 = Math.min(
            opts.img.height - 2,
            Math.ceil((targetPill.y + targetPill.h - 8) * opts.dpr),
        );
        let gradSum = 0;
        let gradN = 0;
        for (let y = y0; y < y1; y += 2) {
            for (let x = x0; x < x1; x += 2) {
                const c = rgbGray(readRgb(opts.img, x, y));
                const r = rgbGray(readRgb(opts.img, x + 2, y));
                const d = rgbGray(readRgb(opts.img, x, y + 2));
                gradSum += Math.abs(r - c) + Math.abs(d - c);
                gradN += 1;
            }
        }
        interiorGradMean = gradN > 0 ? round3(gradSum / gradN) : null;

        // Rim edge contrast: compare top 1px rim (y = pill.y) vs 4px inward
        const rimY = Math.max(0, Math.round(targetPill.y * opts.dpr));
        const inY = Math.min(
            opts.img.height - 1,
            Math.round((targetPill.y + 4) * opts.dpr),
        );
        const rx0 = Math.max(
            0,
            Math.round((targetPill.x + targetPill.radius) * opts.dpr),
        );
        const rx1 = Math.min(
            opts.img.width - 1,
            Math.round(
                (targetPill.x + targetPill.w - targetPill.radius) * opts.dpr,
            ),
        );
        let rimSum = 0;
        let rimN = 0;
        for (let x = rx0; x < rx1; x += 2) {
            rimSum += Math.abs(
                rgbGray(readRgb(opts.img, x, rimY)) -
                    rgbGray(readRgb(opts.img, x, inY)),
            );
            rimN += 1;
        }
        rimEdgeContrast = rimN > 0 ? round2(rimSum / rimN) : null;

        // On high-frequency grid / ramp charts, Clear glass MUST transmit sharp interior lines & rim!
        // A flat frosted inactive window collapses interior gradient to ~1 and rim contrast to < 5.
        // Dense grid charts maintain interiorGrad > 12 (typical ~31); sparse single-line + solid-swatch
        // ramp charts maintain interiorGrad ~4 and rimContrast ~85.
        const isDenseGrid = opts.sceneId.startsWith("stress-grid");
        const isSparseRamp = opts.sceneId.startsWith("optics-ramp");
        const failedDenseClear =
            isDenseGrid && interiorGradMean !== null && interiorGradMean < 6.0;
        const failedRampClear =
            isSparseRamp &&
            ((interiorGradMean !== null && interiorGradMean < 2.0) ||
                (rimEdgeContrast !== null && rimEdgeContrast < 15.0));
        if (opts.style === "clear" && (failedDenseClear || failedRampClear)) {
            issues.push(
                `NATIVE_FLAT_OR_FROSTED_CLEAR(interiorGrad=${interiorGradMean},rimContrast=${rimEdgeContrast ?? -1})`,
            );
        }
    }

    return {
        sceneId: opts.sceneId,
        viewportId: opts.viewportId,
        style: opts.style,
        active: opts.active,
        key: opts.key,
        consecutiveFrameMae,
        uncoveredBgMae,
        interiorGradMean,
        rimEdgeContrast,
        valid: issues.length === 0,
        issues,
    };
}

// ---------- Aggregated Per-Engine Optical Baseline Report ----------

export interface ZonedAggregateRow {
    readonly outer_0_1: number | null;
    readonly inner_0_1: number | null;
    readonly inner_1_4: number | null;
    readonly inner_4_mid: number | null;
    readonly center: number | null;
    readonly inside_all: number | null;
    readonly corners: number | null;
    readonly centerBiasMean: number | null;
    readonly centerBiasRemovedMae: number | null;
    readonly legacyInset4Mae: number | null;
    readonly sceneCount: number;
}

export interface EngineZonedGroupSummary {
    readonly engine: "wkwebview" | "chromium";
    readonly viewportId: "wide" | "narrow";
    readonly sceneGroup:
        "wallpaper" | "stress" | "optics-ramp" | "optics-unseen";
    readonly style: "clear" | "regular";
    readonly bySample: Record<
        string,
        {
            readonly topbar: ZonedAggregateRow;
            readonly dock: ZonedAggregateRow;
        }
    >;
}

export interface SampleRefractionSummary {
    readonly at1_25Css: number | null;
    readonly at8_25Css: number | null;
    readonly mae1to4VsNativeCss: number | null;
    readonly mae4to10VsNativeCss: number | null;
    readonly monotonicNonIncreasing: boolean;
    readonly maxJumpCss: number;
}

export interface EngineMetrologySummary {
    readonly engine: "wkwebview" | "chromium";
    readonly refractionGridWide: {
        readonly topbarTop: Record<string, SampleRefractionSummary>;
        readonly topbarBottom: Record<string, SampleRefractionSummary>;
        readonly dockTop: Record<string, SampleRefractionSummary>;
    };
    readonly refractionSingleLineWide: {
        readonly topbarTop: Record<string, SampleRefractionSummary>;
        readonly topbarBottom: Record<string, SampleRefractionSummary>;
        readonly dockTop: Record<string, SampleRefractionSummary>;
    };
    readonly stepTransitionWide: {
        readonly topbar: Record<string, StepTransitionResult>;
        readonly dock: Record<string, StepTransitionResult>;
    };
    readonly edgeLightingWide: {
        readonly topbarOverBlack: Record<string, EdgeLightingSample>;
        readonly dockOverWhite: Record<string, EdgeLightingSample>;
    };
    readonly tonePatchesWide: Record<
        string,
        {
            readonly dockLight: TonePatchReading[];
            readonly dockDark: TonePatchReading[];
            readonly meanGrayMae: number | null;
            readonly meanColorMae: number | null;
        }
    >;
}

export interface OpticalBaselineReport {
    readonly complete: boolean;
    readonly incompleteReasons: string[];
    readonly nativeQuality: {
        readonly systemPrefs: Record<string, unknown> | null;
        readonly narrowOrderCrossCheck: Record<string, unknown> | null;
        readonly totalPlates: number;
        readonly validPlates: number;
        readonly invalidPlates: number;
        readonly audits: NativePlateQualityAudit[];
    };
    readonly zonedSummaries: EngineZonedGroupSummary[];
    readonly metrologyByEngine: EngineMetrologySummary[];
}

function avgNums(vals: Array<number | null | undefined>): number | null {
    const valid = vals.filter(
        (v): v is number => typeof v === "number" && Number.isFinite(v),
    );
    if (valid.length === 0) return null;
    return round2(valid.reduce((a, b) => a + b, 0) / valid.length);
}

function aggregateZoneList(
    list: ZonedPillErrorReport[],
    sceneCount: number,
): ZonedAggregateRow {
    return {
        outer_0_1: avgNums(list.map((r) => r.outer_0_1.mae)),
        inner_0_1: avgNums(list.map((r) => r.inner_0_1.mae)),
        inner_1_4: avgNums(list.map((r) => r.inner_1_4.mae)),
        inner_4_mid: avgNums(list.map((r) => r.inner_4_mid.mae)),
        center: avgNums(list.map((r) => r.center.mae)),
        inside_all: avgNums(list.map((r) => r.inside_all.mae)),
        corners: avgNums(list.map((r) => r.corners.mae)),
        centerBiasMean: avgNums(list.map((r) => r.centerBiasMean)),
        centerBiasRemovedMae: avgNums(list.map((r) => r.centerBiasRemovedMae)),
        legacyInset4Mae: avgNums(list.map((r) => r.legacyInset4Mae)),
        sceneCount,
    };
}

function sceneGroupOf(
    sceneId: string,
): "wallpaper" | "stress" | "optics-ramp" | "optics-unseen" {
    if (sceneId.startsWith("optics-ramp")) return "optics-ramp";
    if (sceneId.startsWith("optics-unseen")) return "optics-unseen";
    if (sceneId.startsWith("stress-")) return "stress";
    return "wallpaper";
}

export interface OpticalBaselineInput {
    readonly webDir: string;
    readonly snapDir: string;
    readonly nativeManifest: {
        readonly status?: string;
        readonly systemPrefs?: Record<string, unknown> | null;
        readonly narrowOrderCrossCheck?: Record<string, unknown> | null;
        readonly files?: ReadonlyArray<{
            readonly vpId: "wide" | "narrow";
            readonly sceneId: string;
            readonly appearance: "light" | "dark";
            readonly bgFile: string;
            readonly style: "regular" | "clear";
            readonly relPath: string;
            readonly exists: boolean;
            readonly active?: boolean | null;
            readonly key?: boolean | null;
            readonly consecutiveFrameMae?: number | null;
        }>;
    } | null;
    readonly engineResults: ReadonlyArray<{
        readonly engine: "wkwebview" | "chromium";
        readonly env: { readonly dpr: number };
        readonly geometry: Record<
            "wide" | "narrow",
            {
                readonly width: number;
                readonly height: number;
                readonly pills: MeasuredPillGeometry[];
            }
        >;
        readonly captures: ReadonlyArray<{
            readonly sceneId: string;
            readonly viewportId: "wide" | "narrow";
            readonly sampleId: string;
            readonly backdropImage: string;
        }>;
    }>;
    readonly loadPng: (absPath: string) => DecodedPng | null;
}

export function analyzeOpticalBaseline(
    input: OpticalBaselineInput,
): OpticalBaselineReport {
    const incompleteReasons: string[] = [];
    const nativeFiles = input.nativeManifest?.files ?? [];
    const refSuite =
        input.engineResults.find((e) => e.engine === "wkwebview") ??
        input.engineResults[0] ??
        null;

    if (!input.engineResults.some((e) => e.engine === "wkwebview")) {
        incompleteReasons.push("missing-wkwebview-engine");
    }
    if (!input.engineResults.some((e) => e.engine === "chromium")) {
        incompleteReasons.push("missing-chromium-engine");
    }
    if (nativeFiles.length === 0) {
        incompleteReasons.push("missing-native-plates");
    }

    // 1. Audit every native plate against quality & active/key/clear-signal gates
    const audits: NativePlateQualityAudit[] = [];
    for (const nf of nativeFiles) {
        const natImg = nf.exists
            ? input.loadPng(`${input.webDir}/${nf.relPath}`)
            : null;
        const geom = refSuite?.geometry?.[nf.vpId];
        const aCap = refSuite?.captures.find(
            (c) =>
                c.viewportId === nf.vpId &&
                c.sceneId === nf.sceneId &&
                c.sampleId === "a-35",
        );
        const webAImg = aCap
            ? input.loadPng(`${input.snapDir}/${aCap.backdropImage}`)
            : null;

        const baseAudit = auditNativePlateQuality({
            sceneId: nf.sceneId,
            viewportId: nf.vpId,
            style: nf.style,
            img: natImg,
            webAImg,
            pills: geom?.pills ?? [],
            viewportWidth: geom?.width ?? (nf.vpId === "wide" ? 1280 : 430),
            dpr: refSuite?.env.dpr ?? 2,
            active: nf.active ?? null,
            key: nf.key ?? null,
        });
        const mergedIssues = [...baseAudit.issues];
        if (
            typeof nf.consecutiveFrameMae === "number" &&
            nf.consecutiveFrameMae > 0.5
        ) {
            mergedIssues.push(
                `NATIVE_UNSTABLE_TRANSITION(mae=${nf.consecutiveFrameMae})`,
            );
        }
        audits.push({
            ...baseAudit,
            consecutiveFrameMae:
                nf.consecutiveFrameMae ?? baseAudit.consecutiveFrameMae,
            valid: mergedIssues.length === 0,
            issues: mergedIssues,
        });
    }

    const invalidPlates = audits.filter((a) => !a.valid).length;
    if (invalidPlates > 0) {
        incompleteReasons.push(`invalid-native-plates(${invalidPlates})`);
    }

    // 2. Per-engine SDF zoned error tables against native C Clear (same-material comparison)
    const zonedSummaries: EngineZonedGroupSummary[] = [];
    const groups: Array<
        "wallpaper" | "stress" | "optics-ramp" | "optics-unseen"
    > = ["wallpaper", "stress", "optics-ramp", "optics-unseen"];

    for (const suite of input.engineResults) {
        const dpr = suite.env.dpr;
        const clearSampleIds = [
            ...new Set(
                suite.captures
                    .map((c) => c.sampleId)
                    .filter(
                        (id) =>
                            id === "a-35" ||
                            id === "b-clear" ||
                            id.startsWith("e-"),
                    ),
            ),
        ];

        for (const vpId of ["wide", "narrow"] as const) {
            const geom = suite.geometry?.[vpId];
            if (!geom) continue;
            const leftPill = geom.pills.find((p) => p.id === "topbar-left");
            const rightPill = geom.pills.find((p) => p.id === "topbar-right");
            const dockPill = geom.pills.find((p) => p.id === "dock");

            for (const grp of groups) {
                const matchingNative = nativeFiles.filter(
                    (nf) =>
                        nf.vpId === vpId &&
                        nf.style === "clear" &&
                        sceneGroupOf(nf.sceneId) === grp &&
                        nf.exists,
                );
                if (matchingNative.length === 0) continue;

                const bySample: EngineZonedGroupSummary["bySample"] = {};
                for (const sid of clearSampleIds) {
                    const topbarPerScene: ZonedPillErrorReport[] = [];
                    const dockPerScene: ZonedPillErrorReport[] = [];
                    let countedScenes = 0;

                    for (const nf of matchingNative) {
                        const natImg = input.loadPng(
                            `${input.webDir}/${nf.relPath}`,
                        );
                        const cap = suite.captures.find(
                            (c) =>
                                c.viewportId === vpId &&
                                c.sceneId === nf.sceneId &&
                                c.sampleId === sid,
                        );
                        const testImg = cap
                            ? input.loadPng(
                                  `${input.snapDir}/${cap.backdropImage}`,
                              )
                            : null;
                        if (!natImg || !testImg) continue;
                        countedScenes += 1;

                        const zl = leftPill
                            ? computeZonedPillMetrics(
                                  natImg,
                                  testImg,
                                  leftPill,
                                  dpr,
                                  false,
                              )
                            : null;
                        const zr = rightPill
                            ? computeZonedPillMetrics(
                                  natImg,
                                  testImg,
                                  rightPill,
                                  dpr,
                                  false,
                              )
                            : null;
                        if (zl) topbarPerScene.push(zl);
                        if (zr) topbarPerScene.push(zr);

                        const zd = dockPill
                            ? computeZonedPillMetrics(
                                  natImg,
                                  testImg,
                                  dockPill,
                                  dpr,
                                  true,
                              )
                            : null;
                        if (zd) dockPerScene.push(zd);
                    }

                    if (countedScenes > 0) {
                        bySample[sid] = {
                            topbar: aggregateZoneList(
                                topbarPerScene,
                                countedScenes,
                            ),
                            dock: aggregateZoneList(
                                dockPerScene,
                                countedScenes,
                            ),
                        };
                    }
                }

                if (Object.keys(bySample).length > 0) {
                    zonedSummaries.push({
                        engine: suite.engine,
                        viewportId: vpId,
                        sceneGroup: grp,
                        style: "clear",
                        bySample,
                    });
                }
            }
        }
    }

    // 3. Direct physical metrology per engine on wide viewport
    const metrologyByEngine: EngineMetrologySummary[] = [];
    const rawGridImg = input.loadPng(`${input.webDir}/stress-grid.png`);
    const rawRampImg = input.loadPng(`${input.webDir}/optics-ramp.png`);

    const toSummary = (
        prof: RefractionProfileResult,
        natProf: RefractionProfileResult | null,
    ): SampleRefractionSummary => {
        const cmp = natProf ? compareRefractionProfiles(prof, natProf) : null;
        return {
            at1_25Css: prof.at1_25Css,
            at8_25Css: prof.at8_25Css,
            mae1to4VsNativeCss: cmp?.mae1to4Css ?? null,
            mae4to10VsNativeCss: cmp?.mae4to10Css ?? null,
            monotonicNonIncreasing: prof.monotonicNonIncreasing,
            maxJumpCss: prof.maxJumpCss,
        };
    };

    // Calibrated 9 swatches placed at x=640..757 behind Dock right half (each width = 13 CSS px)
    const swatchNames = [
        "black-0",
        "gray-64",
        "gray-128",
        "gray-191",
        "white-255",
        "red",
        "green",
        "blue",
        "amber",
    ];
    const dockPatchRects = swatchNames.map((name, idx) => ({
        name,
        x: 640 + idx * 13 + 3,
        y: 720,
        w: 7,
        h: 28,
    }));

    for (const suite of input.engineResults) {
        const dpr = suite.env.dpr;
        const wideGeom = suite.geometry?.wide;
        if (!wideGeom) continue;
        const leftPill = wideGeom.pills.find((p) => p.id === "topbar-left");
        const dockPill = wideGeom.pills.find((p) => p.id === "dock");
        const sampleIds = [
            ...new Set(
                suite.captures
                    .map((c) => c.sampleId)
                    .filter(
                        (id) =>
                            id === "a-35" ||
                            id === "b-clear" ||
                            id.startsWith("e-"),
                    ),
            ),
        ];

        const getPlate = (sceneId: string, sid: string): DecodedPng | null => {
            if (sid === "native-clear") {
                const nf = nativeFiles.find(
                    (f) =>
                        f.vpId === "wide" &&
                        f.sceneId === sceneId &&
                        f.style === "clear" &&
                        f.exists,
                );
                return nf
                    ? input.loadPng(`${input.webDir}/${nf.relPath}`)
                    : null;
            }
            const cap = suite.captures.find(
                (c) =>
                    c.viewportId === "wide" &&
                    c.sceneId === sceneId &&
                    c.sampleId === sid,
            );
            return cap
                ? input.loadPng(`${input.snapDir}/${cap.backdropImage}`)
                : null;
        };

        const allIds = [...sampleIds, "native-clear"];

        // 3A. Periodic grid refraction
        const gridTopbarTop: Record<string, SampleRefractionSummary> = {};
        const gridTopbarBottom: Record<string, SampleRefractionSummary> = {};
        const gridDockTop: Record<string, SampleRefractionSummary> = {};
        if (rawGridImg && leftPill && dockPill) {
            const natGrid = getPlate("stress-grid-light", "native-clear");
            const natTop = natGrid
                ? measurePeriodicGridRefraction(
                      natGrid,
                      rawGridImg,
                      leftPill,
                      dpr,
                      "top",
                      112,
                      160,
                  )
                : null;
            const natBot = natGrid
                ? measurePeriodicGridRefraction(
                      natGrid,
                      rawGridImg,
                      leftPill,
                      dpr,
                      "bottom",
                      112,
                      160,
                  )
                : null;
            const natDock = natGrid
                ? measurePeriodicGridRefraction(
                      natGrid,
                      rawGridImg,
                      dockPill,
                      dpr,
                      "top",
                      576,
                      624,
                  )
                : null;
            for (const sid of allIds) {
                const img = getPlate("stress-grid-light", sid);
                if (!img) continue;
                gridTopbarTop[sid] = toSummary(
                    measurePeriodicGridRefraction(
                        img,
                        rawGridImg,
                        leftPill,
                        dpr,
                        "top",
                        112,
                        160,
                    ),
                    sid === "native-clear" ? null : natTop,
                );
                gridTopbarBottom[sid] = toSummary(
                    measurePeriodicGridRefraction(
                        img,
                        rawGridImg,
                        leftPill,
                        dpr,
                        "bottom",
                        112,
                        160,
                    ),
                    sid === "native-clear" ? null : natBot,
                );
                gridDockTop[sid] = toSummary(
                    measurePeriodicGridRefraction(
                        img,
                        rawGridImg,
                        dockPill,
                        dpr,
                        "top",
                        576,
                        624,
                    ),
                    sid === "native-clear" ? null : natDock,
                );
            }
        }

        // 3B. Non-repeating isolated diagonal refraction (optics-ramp-light)
        const singleTopbarTop: Record<string, SampleRefractionSummary> = {};
        const singleTopbarBottom: Record<string, SampleRefractionSummary> = {};
        const singleDockTop: Record<string, SampleRefractionSummary> = {};
        if (rawRampImg && leftPill && dockPill) {
            const natRamp = getPlate("optics-ramp-light", "native-clear");
            const natTop = natRamp
                ? measureSingleLineRefraction(
                      natRamp,
                      rawRampImg,
                      leftPill,
                      dpr,
                      "top",
                      112,
                      196,
                      "red",
                  )
                : null;
            const natBot = natRamp
                ? measureSingleLineRefraction(
                      natRamp,
                      rawRampImg,
                      leftPill,
                      dpr,
                      "bottom",
                      112,
                      196,
                      "red",
                  )
                : null;
            const natDock = natRamp
                ? measureSingleLineRefraction(
                      natRamp,
                      rawRampImg,
                      dockPill,
                      dpr,
                      "top",
                      545,
                      635,
                      "cyan",
                  )
                : null;
            for (const sid of allIds) {
                const img = getPlate("optics-ramp-light", sid);
                if (!img) continue;
                singleTopbarTop[sid] = toSummary(
                    measureSingleLineRefraction(
                        img,
                        rawRampImg,
                        leftPill,
                        dpr,
                        "top",
                        112,
                        196,
                        "red",
                    ),
                    sid === "native-clear" ? null : natTop,
                );
                singleTopbarBottom[sid] = toSummary(
                    measureSingleLineRefraction(
                        img,
                        rawRampImg,
                        leftPill,
                        dpr,
                        "bottom",
                        112,
                        196,
                        "red",
                    ),
                    sid === "native-clear" ? null : natBot,
                );
                singleDockTop[sid] = toSummary(
                    measureSingleLineRefraction(
                        img,
                        rawRampImg,
                        dockPill,
                        dpr,
                        "top",
                        545,
                        635,
                        "cyan",
                    ),
                    sid === "native-clear" ? null : natDock,
                );
            }
        }

        // 3C. Step transition width & edge lighting on stress-bw-split-light
        const stepTopbar: Record<string, StepTransitionResult> = {};
        const stepDock: Record<string, StepTransitionResult> = {};
        const lightTopbar: Record<string, EdgeLightingSample> = {};
        const lightDock: Record<string, EdgeLightingSample> = {};
        for (const sid of allIds) {
            const img = getPlate("stress-bw-split-light", sid);
            if (!img) continue;
            if (leftPill) {
                stepTopbar[sid] = measureStepTransitionWidth(
                    img,
                    152,
                    leftPill.y + leftPill.h * 0.5,
                    6,
                    dpr,
                );
                lightTopbar[sid] = measureEdgeLighting(
                    img,
                    leftPill,
                    dpr,
                    128,
                    leftPill.y + leftPill.h * 0.5,
                );
            }
            if (dockPill) {
                stepDock[sid] = measureStepTransitionWidth(
                    img,
                    640,
                    720,
                    6,
                    dpr,
                );
                lightDock[sid] = measureEdgeLighting(
                    img,
                    dockPill,
                    dpr,
                    580,
                    720,
                );
            }
        }

        // 3D. Grayscale & saturated color patches on optics-ramp-light / dark
        const tonePatchesWide: EngineMetrologySummary["tonePatchesWide"] = {};
        const natRampLight = getPlate("optics-ramp-light", "native-clear");
        const natRampDark = getPlate("optics-ramp-dark", "native-clear");
        for (const sid of sampleIds) {
            const imgL = getPlate("optics-ramp-light", sid);
            const imgD = getPlate("optics-ramp-dark", sid);
            if (!imgL && !imgD) continue;
            const dockLight = imgL
                ? measureTonePatches(imgL, natRampLight, dockPatchRects, dpr)
                : [];
            const dockDark = imgD
                ? measureTonePatches(imgD, natRampDark, dockPatchRects, dpr)
                : [];
            const allPatches = [...dockLight, ...dockDark];
            const grayPatches = allPatches.filter(
                (p) =>
                    p.name.startsWith("black") ||
                    p.name.startsWith("gray") ||
                    p.name.startsWith("white"),
            );
            const colorPatches = allPatches.filter(
                (p) =>
                    !p.name.startsWith("black") &&
                    !p.name.startsWith("gray") &&
                    !p.name.startsWith("white"),
            );
            tonePatchesWide[sid] = {
                dockLight,
                dockDark,
                meanGrayMae: avgNums(grayPatches.map((p) => p.maeVsNative)),
                meanColorMae: avgNums(colorPatches.map((p) => p.maeVsNative)),
            };
        }

        metrologyByEngine.push({
            engine: suite.engine,
            refractionGridWide: {
                topbarTop: gridTopbarTop,
                topbarBottom: gridTopbarBottom,
                dockTop: gridDockTop,
            },
            refractionSingleLineWide: {
                topbarTop: singleTopbarTop,
                topbarBottom: singleTopbarBottom,
                dockTop: singleDockTop,
            },
            stepTransitionWide: {
                topbar: stepTopbar,
                dock: stepDock,
            },
            edgeLightingWide: {
                topbarOverBlack: lightTopbar,
                dockOverWhite: lightDock,
            },
            tonePatchesWide,
        });
    }

    return {
        complete: incompleteReasons.length === 0,
        incompleteReasons,
        nativeQuality: {
            systemPrefs: input.nativeManifest?.systemPrefs ?? null,
            narrowOrderCrossCheck:
                input.nativeManifest?.narrowOrderCrossCheck ?? null,
            totalPlates: audits.length,
            validPlates: audits.length - invalidPlates,
            invalidPlates,
            audits,
        },
        zonedSummaries,
        metrologyByEngine,
    };
}
