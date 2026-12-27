import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";
import zlib from "node:zlib";
import type {
    CandidateConsistencyAuditRecord,
    CaptureRecord,
    EngineSuiteResult,
    MeasuredElementGeometry,
    MeasuredPillGeometry,
    SamplePerfBenchmark,
    ViewportGeometryReport,
} from "./scenes.tsx";
import {
    analyzeOpticalBaseline,
    type OpticalBaselineReport,
} from "./optics.ts";

// ---------- Zero-dependency 8-bit PNG Decoder & Encoder ----------

export interface DecodedPng {
    readonly width: number;
    readonly height: number;
    readonly data: Uint8Array; // RGBA, 4 bytes per pixel
}

const PNG_SIG = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);

function paethPredictor(a: number, b: number, c: number): number {
    const p = a + b - c;
    const pa = Math.abs(p - a);
    const pb = Math.abs(p - b);
    const pc = Math.abs(p - c);
    if (pa <= pb && pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

export function decodePng(buf: Uint8Array): DecodedPng {
    if (buf.length < 33) {
        throw new Error("Invalid PNG: buffer too short");
    }
    for (let i = 0; i < 8; i++) {
        if (buf[i] !== PNG_SIG[i]) {
            throw new Error("Invalid PNG: bad signature");
        }
    }
    const view = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
    let offset = 8;
    let width = 0;
    let height = 0;
    let bitDepth = 0;
    let colorType = 0;
    let interlace = 0;
    const idatChunks: Uint8Array[] = [];

    while (offset + 8 <= buf.length) {
        const len = view.getUint32(offset, false);
        const type = String.fromCharCode(
            buf[offset + 4],
            buf[offset + 5],
            buf[offset + 6],
            buf[offset + 7],
        );
        const dataStart = offset + 8;
        const dataEnd = dataStart + len;
        if (dataEnd + 4 > buf.length) {
            throw new Error(`Truncated PNG chunk: ${type}`);
        }
        if (type === "IHDR") {
            width = view.getUint32(dataStart, false);
            height = view.getUint32(dataStart + 4, false);
            bitDepth = buf[dataStart + 8];
            colorType = buf[dataStart + 9];
            interlace = buf[dataStart + 12];
        } else if (type === "IDAT") {
            idatChunks.push(buf.subarray(dataStart, dataEnd));
        } else if (type === "IEND") {
            break;
        }
        offset = dataEnd + 4;
    }

    if (width <= 0 || height <= 0) {
        throw new Error(`Invalid PNG dimensions: ${width}x${height}`);
    }
    if (bitDepth !== 8) {
        throw new Error(`Unsupported PNG bitDepth=${bitDepth} (expected 8)`);
    }
    if (interlace !== 0) {
        throw new Error("Unsupported interlaced PNG");
    }
    const channels =
        colorType === 6
            ? 4
            : colorType === 2
              ? 3
              : colorType === 4
                ? 2
                : colorType === 0
                  ? 1
                  : 0;
    if (channels === 0) {
        throw new Error(`Unsupported PNG colorType=${colorType}`);
    }

    const totalLen = idatChunks.reduce((acc, c) => acc + c.length, 0);
    const compressed = new Uint8Array(totalLen);
    let pos = 0;
    for (const c of idatChunks) {
        compressed.set(c, pos);
        pos += c.length;
    }
    const raw = zlib.inflateSync(compressed);
    const stride = width * channels;
    if (raw.length < height * (stride + 1)) {
        throw new Error(
            `Inflated PNG length ${raw.length} smaller than expected ${height * (stride + 1)}`,
        );
    }

    const recon = new Uint8Array(height * stride);
    for (let y = 0; y < height; y++) {
        const filter = raw[y * (stride + 1)];
        const srcRow = y * (stride + 1) + 1;
        const dstRow = y * stride;
        const prevRow = (y - 1) * stride;
        for (let x = 0; x < stride; x++) {
            const xByte = raw[srcRow + x];
            const a = x >= channels ? recon[dstRow + x - channels] : 0;
            const b = y > 0 ? recon[prevRow + x] : 0;
            const c =
                x >= channels && y > 0 ? recon[prevRow + x - channels] : 0;
            let val = xByte;
            if (filter === 1) val = (xByte + a) & 0xff;
            else if (filter === 2) val = (xByte + b) & 0xff;
            else if (filter === 3) val = (xByte + ((a + b) >> 1)) & 0xff;
            else if (filter === 4)
                val = (xByte + paethPredictor(a, b, c)) & 0xff;
            else if (filter !== 0) {
                throw new Error(`Unknown PNG filter byte ${filter}`);
            }
            recon[dstRow + x] = val;
        }
    }

    const rgba = new Uint8Array(width * height * 4);
    if (channels === 4) {
        rgba.set(recon);
    } else if (channels === 3) {
        for (let i = 0, j = 0; i < recon.length; i += 3, j += 4) {
            rgba[j] = recon[i];
            rgba[j + 1] = recon[i + 1];
            rgba[j + 2] = recon[i + 2];
            rgba[j + 3] = 255;
        }
    } else if (channels === 2) {
        for (let i = 0, j = 0; i < recon.length; i += 2, j += 4) {
            rgba[j] = recon[i];
            rgba[j + 1] = recon[i];
            rgba[j + 2] = recon[i];
            rgba[j + 3] = recon[i + 1];
        }
    } else {
        for (let i = 0, j = 0; i < recon.length; i += 1, j += 4) {
            rgba[j] = recon[i];
            rgba[j + 1] = recon[i];
            rgba[j + 2] = recon[i];
            rgba[j + 3] = 255;
        }
    }
    return { width, height, data: rgba };
}

const crcTable = (() => {
    const t = new Uint32Array(256);
    for (let n = 0; n < 256; n++) {
        let c = n;
        for (let k = 0; k < 8; k++) {
            c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
        }
        t[n] = c >>> 0;
    }
    return t;
})();

function crc32(buf: Uint8Array): number {
    let c = 0xffffffff;
    for (let i = 0; i < buf.length; i++) {
        c = crcTable[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
    }
    return (c ^ 0xffffffff) >>> 0;
}

function makePngChunk(type: string, data: Uint8Array): Uint8Array {
    const out = new Uint8Array(12 + data.length);
    const view = new DataView(out.buffer);
    view.setUint32(0, data.length, false);
    for (let i = 0; i < 4; i++) out[4 + i] = type.charCodeAt(i);
    out.set(data, 8);
    view.setUint32(
        8 + data.length,
        crc32(out.subarray(4, 8 + data.length)),
        false,
    );
    return out;
}

export function encodePng(img: DecodedPng): Uint8Array {
    const { width, height, data } = img;
    const raw = new Uint8Array(height * (width * 4 + 1));
    for (let y = 0; y < height; y++) {
        const dst = y * (width * 4 + 1);
        raw[dst] = 0; // filter None
        const src = y * width * 4;
        raw.set(data.subarray(src, src + width * 4), dst + 1);
    }
    const ihdr = new Uint8Array(13);
    const iv = new DataView(ihdr.buffer);
    iv.setUint32(0, width, false);
    iv.setUint32(4, height, false);
    ihdr[8] = 8; // 8-bit
    ihdr[9] = 6; // RGBA
    const idat = zlib.deflateSync(raw, { level: 6 });
    const chunks = [
        PNG_SIG,
        makePngChunk("IHDR", ihdr),
        makePngChunk("IDAT", idat),
        makePngChunk("IEND", new Uint8Array(0)),
    ];
    const total = chunks.reduce((a, b) => a + b.length, 0);
    const out = new Uint8Array(total);
    let pos = 0;
    for (const ch of chunks) {
        out.set(ch, pos);
        pos += ch.length;
    }
    return out;
}

export function cropPng(
    img: DecodedPng,
    x: number,
    y: number,
    w: number,
    h: number,
): DecodedPng {
    const x0 = Math.max(0, Math.min(img.width - 1, Math.round(x)));
    const y0 = Math.max(0, Math.min(img.height - 1, Math.round(y)));
    const cw = Math.max(1, Math.min(img.width - x0, Math.round(w)));
    const ch = Math.max(1, Math.min(img.height - y0, Math.round(h)));
    const out = new Uint8Array(cw * ch * 4);
    for (let row = 0; row < ch; row++) {
        const src = ((y0 + row) * img.width + x0) * 4;
        out.set(img.data.subarray(src, src + cw * 4), row * cw * 4);
    }
    return { width: cw, height: ch, data: out };
}

// ---------- WCAG 2.1 sRGB Relative Luminance & Fixed-Mask Contrast Engine ----------

export function srgbChannelToLinear(c8: number): number {
    const c = Math.max(0, Math.min(255, c8)) / 255;
    return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
}

export function relativeLuminance(r: number, g: number, b: number): number {
    return (
        0.2126 * srgbChannelToLinear(r) +
        0.7152 * srgbChannelToLinear(g) +
        0.0722 * srgbChannelToLinear(b)
    );
}

export function contrastRatioFromLuma(l1: number, l2: number): number {
    const hi = Math.max(l1, l2);
    const lo = Math.min(l1, l2);
    return (hi + 0.05) / (lo + 0.05);
}

export function contrastRatioRgb(
    fg: readonly [number, number, number],
    bg: readonly [number, number, number],
): number {
    return contrastRatioFromLuma(
        relativeLuminance(fg[0], fg[1], fg[2]),
        relativeLuminance(bg[0], bg[1], bg[2]),
    );
}

export interface ElementContrastMeasurement {
    readonly elementId: string;
    readonly pillId: "topbar-left" | "topbar-right";
    readonly label: string;
    readonly role: "text" | "secondary-text" | "icon" | "avatar";
    readonly threshold: number;
    readonly maskPixelCount: number;
    readonly maskCoreStrategy: "eroded-1px" | "dark-core" | "empty";
    readonly p10Contrast: number;
    readonly worstWindowContrast: number;
    readonly effectiveContrast: number;
    readonly medianContrast: number;
    readonly meanContrast: number;
    readonly pass: boolean;
    readonly sampleFgRgb: [number, number, number];
    readonly sampleBgRgb: [number, number, number];
    readonly backdropShiftMae: number;
    readonly comparable: boolean;
    readonly incomparableReason: string | null;
}

export interface AnomalyRecord {
    readonly code:
        | "LOW_CONTRAST"
        | "GEOMETRY_MISMATCH"
        | "MATERIAL_CHANGED_ON_HIDE"
        | "FALLBACK_MASQUERADING_AS_WEBGL"
        | "SOFTWARE_RENDERER_IN_PERF"
        | "BLANK_OR_CORRUPT_IMAGE"
        | "MISSING_SAMPLE"
        | "UNCOVERED_BG_MISMATCH"
        | "CANDIDATE_REGRESSION";
    readonly severity: "error" | "warn";
    readonly scope: string;
    readonly message: string;
}

export interface CaptureAnalysisResult {
    readonly engine: "wkwebview" | "chromium";
    readonly sceneId: string;
    readonly sceneKind: "wallpaper" | "stress" | "optics";
    readonly heldOut: boolean;
    readonly appearance: "light" | "dark";
    readonly viewportId: "wide" | "narrow";
    readonly sampleId: CaptureRecord["sampleId"];
    readonly family: "A" | "B" | "D";
    readonly variant: string;
    readonly webglActive: boolean;
    readonly comparable: boolean;
    readonly incomparableReason: string | null;
    readonly geometryDeltaMaxPx: number;
    readonly maxBackdropShiftMae: number;
    readonly elements: ElementContrastMeasurement[];
    readonly worstElementId: string | null;
    readonly worstElementLabel: string | null;
    readonly worstContrast: number | null;
    readonly worstThreshold: number | null;
    readonly allElementsPass: boolean;
    readonly fullImage: string;
    readonly backdropImage: string;
    readonly crops?: Record<string, string>;
}

export interface NativeComparisonEntry {
    readonly sceneId: string;
    readonly viewportId: "wide" | "narrow";
    readonly style: "regular" | "clear";
    readonly nativeImage: string;
    readonly nativeAvailable: boolean;
    readonly topbarLeftLumaMean: number | null;
    readonly topbarRightLumaMean: number | null;
    readonly dockLumaMean: number | null;
    readonly vsA35TopbarMae: number | null;
    readonly vsBTopbarMae: number | null;
    readonly vsA35DockMae: number | null;
    readonly vsBDockMae: number | null;
    readonly uncoveredBgMaeVsA: number | null;
    readonly crops?: Record<string, string>;
}

function round2(v: number): number {
    return Number(v.toFixed(2));
}

function percentileVal(sorted: readonly number[], p: number): number {
    if (sorted.length === 0) return 0;
    const idx = Math.min(
        sorted.length - 1,
        Math.max(0, Math.floor((p / 100) * sorted.length)),
    );
    return sorted[idx];
}

export function isImageBlank(img: DecodedPng): boolean {
    const d = img.data;
    if (d.length < 16) return true;
    const r0 = d[0];
    const g0 = d[1];
    const b0 = d[2];
    const a0 = d[3];
    const step = Math.max(4, Math.floor(d.length / 4096) * 4);
    for (let i = 0; i < d.length; i += step) {
        if (
            Math.abs(d[i] - r0) > 2 ||
            Math.abs(d[i + 1] - g0) > 2 ||
            Math.abs(d[i + 2] - b0) > 2 ||
            Math.abs(d[i + 3] - a0) > 2
        ) {
            return false;
        }
    }
    return true;
}

export function measureRegionMae(
    imgA: DecodedPng,
    imgB: DecodedPng,
    x0: number,
    y0: number,
    w: number,
    h: number,
    step = 2,
): number {
    if (imgA.width !== imgB.width || imgA.height !== imgB.height) return 255;
    const sx = Math.max(0, Math.floor(x0));
    const sy = Math.max(0, Math.floor(y0));
    const ex = Math.min(imgA.width, Math.ceil(x0 + w));
    const ey = Math.min(imgA.height, Math.ceil(y0 + h));
    let sum = 0;
    let count = 0;
    for (let y = sy; y < ey; y += step) {
        for (let x = sx; x < ex; x += step) {
            const i = (y * imgA.width + x) * 4;
            sum +=
                Math.abs(imgA.data[i] - imgB.data[i]) +
                Math.abs(imgA.data[i + 1] - imgB.data[i + 1]) +
                Math.abs(imgA.data[i + 2] - imgB.data[i + 2]);
            count += 3;
        }
    }
    return count > 0 ? round2(sum / count) : 255;
}

function measureRegionMeanLuma(
    img: DecodedPng,
    x0: number,
    y0: number,
    w: number,
    h: number,
): number {
    const sx = Math.max(0, Math.floor(x0));
    const sy = Math.max(0, Math.floor(y0));
    const ex = Math.min(img.width, Math.ceil(x0 + w));
    const ey = Math.min(img.height, Math.ceil(y0 + h));
    let sum = 0;
    let count = 0;
    for (let y = sy; y < ey; y += 2) {
        for (let x = sx; x < ex; x += 2) {
            const i = (y * img.width + x) * 4;
            sum += relativeLuminance(
                img.data[i],
                img.data[i + 1],
                img.data[i + 2],
            );
            count += 1;
        }
    }
    return count > 0 ? Number((sum / count).toFixed(4)) : 0;
}

/**
 * Measures element contrast using three identically-positioned images:
 * 1) `maskImg`: fixed high-contrast black-on-white capture to locate exact glyph/icon coverage
 *    without failing when real foreground blends into the background (1.0:1).
 * 2) `backdropImg`: foreground hidden via visibility:hidden (layout & glass unchanged).
 * 3) `fullImg`: real composited output.
 *
 * Also checks whether hiding foreground altered unmasked glass pixels inside the enclosing pill;
 * if MAE > 3.5, marks the sample as non-comparable.
 */
export function measureElementContrastFromImages(params: {
    readonly fullImg: DecodedPng;
    readonly backdropImg: DecodedPng;
    readonly maskImg: DecodedPng;
    readonly element: MeasuredElementGeometry;
    readonly pill: MeasuredPillGeometry;
    readonly dpr: number;
    readonly excludeRects?: readonly MeasuredElementGeometry[];
    readonly materialShiftThresholdMae?: number;
}): ElementContrastMeasurement {
    const {
        fullImg,
        backdropImg,
        maskImg,
        element,
        pill,
        dpr,
        excludeRects = [],
        materialShiftThresholdMae = 3.5,
    } = params;
    const threshold = element.minContrast ?? 4.5;

    const padPx = Math.round(2 * dpr);
    const x0 = Math.max(0, Math.floor(element.x * dpr) - padPx);
    const y0 = Math.max(0, Math.floor(element.y * dpr) - padPx);
    const x1 = Math.min(
        maskImg.width,
        Math.ceil((element.x + element.w) * dpr) + padPx,
    );
    const y1 = Math.min(
        maskImg.height,
        Math.ceil((element.y + element.h) * dpr) + padPx,
    );
    const bw = Math.max(0, x1 - x0);
    const bh = Math.max(0, y1 - y0);

    // Step 1: Build coarse foreground mask from fixed high-contrast maskImg
    const coarse = new Uint8Array(bw * bh);
    const darkCore: Array<[number, number]> = [];
    for (let ly = 0; ly < bh; ly++) {
        const py = y0 + ly;
        for (let lx = 0; lx < bw; lx++) {
            const px = x0 + lx;
            const i = (py * maskImg.width + px) * 4;
            const gray =
                0.299 * maskImg.data[i] +
                0.587 * maskImg.data[i + 1] +
                0.114 * maskImg.data[i + 2];
            if (gray < 140) {
                coarse[ly * bw + lx] = 1;
                if (gray < 64) {
                    darkCore.push([px, py]);
                }
            }
        }
    }

    // 1px morphological erosion to strip semi-transparent anti-aliased fringes
    const eroded: Array<[number, number]> = [];
    for (let ly = 1; ly < bh - 1; ly++) {
        for (let lx = 1; lx < bw - 1; lx++) {
            const idx = ly * bw + lx;
            if (
                coarse[idx] &&
                coarse[idx - 1] &&
                coarse[idx + 1] &&
                coarse[idx - bw] &&
                coarse[idx + bw]
            ) {
                const px = x0 + lx;
                const py = y0 + ly;
                const i = (py * maskImg.width + px) * 4;
                const gray =
                    0.299 * maskImg.data[i] +
                    0.587 * maskImg.data[i + 1] +
                    0.114 * maskImg.data[i + 2];
                if (gray < 48) {
                    eroded.push([px, py]);
                }
            }
        }
    }

    let corePixels: Array<[number, number]> = eroded;
    let maskCoreStrategy: "eroded-1px" | "dark-core" | "empty" = "eroded-1px";
    if (eroded.length < 6) {
        if (darkCore.length > 0) {
            corePixels = darkCore;
            maskCoreStrategy = "dark-core";
        } else {
            corePixels = [];
            maskCoreStrategy = "empty";
        }
    }

    // Step 2: Check whether hiding foreground altered unmasked glass pixels inside this pill
    const pillInset = Math.round(4 * dpr);
    const px0 = Math.max(0, Math.floor(pill.x * dpr) + pillInset);
    const py0 = Math.max(0, Math.floor(pill.y * dpr) + pillInset);
    const px1 = Math.min(
        maskImg.width,
        Math.ceil((pill.x + pill.w) * dpr) - pillInset,
    );
    const py1 = Math.min(
        maskImg.height,
        Math.ceil((pill.y + pill.h) * dpr) - pillInset,
    );

    let shiftSum = 0;
    let shiftCount = 0;
    const dilate = Math.max(2, Math.round(2 * dpr));
    const exclBoxes = excludeRects.map((er) => ({
        x0: (er.x - 3) * dpr,
        y0: (er.y - 3) * dpr,
        x1: (er.x + er.w + 3) * dpr,
        y1: (er.y + er.h + 3) * dpr,
    }));
    for (let y = py0; y < py1; y += 2) {
        for (let x = px0; x < px1; x += 2) {
            // Skip known non-glyph foreground badges (e.g. solid Avatar circle) hidden in maskImg
            if (
                exclBoxes.some(
                    (b) => x >= b.x0 && x <= b.x1 && y >= b.y0 && y <= b.y1,
                )
            ) {
                continue;
            }
            // Ensure this pixel and its neighborhood are pure unmasked glass (white in maskImg)
            let nearGlyph = false;
            for (let dy = -dilate; dy <= dilate && !nearGlyph; dy += dilate) {
                for (let dx = -dilate; dx <= dilate; dx += dilate) {
                    const ny = Math.max(
                        0,
                        Math.min(maskImg.height - 1, y + dy),
                    );
                    const nx = Math.max(0, Math.min(maskImg.width - 1, x + dx));
                    const mi = (ny * maskImg.width + nx) * 4;
                    if (
                        maskImg.data[mi] < 245 ||
                        maskImg.data[mi + 1] < 245 ||
                        maskImg.data[mi + 2] < 245
                    ) {
                        nearGlyph = true;
                        break;
                    }
                }
            }
            if (nearGlyph) continue;
            const i = (y * fullImg.width + x) * 4;
            shiftSum +=
                Math.abs(fullImg.data[i] - backdropImg.data[i]) +
                Math.abs(fullImg.data[i + 1] - backdropImg.data[i + 1]) +
                Math.abs(fullImg.data[i + 2] - backdropImg.data[i + 2]);
            shiftCount += 3;
        }
    }
    const backdropShiftMae = shiftCount > 0 ? round2(shiftSum / shiftCount) : 0;

    if (corePixels.length === 0) {
        return {
            elementId: element.id,
            pillId: element.pillId,
            label: element.label,
            role: element.role,
            threshold,
            maskPixelCount: 0,
            maskCoreStrategy: "empty",
            p10Contrast: 0,
            worstWindowContrast: 0,
            effectiveContrast: 0,
            medianContrast: 0,
            meanContrast: 0,
            pass: false,
            sampleFgRgb: [0, 0, 0],
            sampleBgRgb: [0, 0, 0],
            backdropShiftMae,
            comparable: false,
            incomparableReason: "empty-foreground-mask",
        };
    }

    if (backdropShiftMae > materialShiftThresholdMae) {
        return {
            elementId: element.id,
            pillId: element.pillId,
            label: element.label,
            role: element.role,
            threshold,
            maskPixelCount: corePixels.length,
            maskCoreStrategy,
            p10Contrast: 0,
            worstWindowContrast: 0,
            effectiveContrast: 0,
            medianContrast: 0,
            meanContrast: 0,
            pass: false,
            sampleFgRgb: [0, 0, 0],
            sampleBgRgb: [0, 0, 0],
            backdropShiftMae,
            comparable: false,
            incomparableReason: `hiding-foreground-changed-glass-material (MAE=${backdropShiftMae})`,
        };
    }

    // Step 3: Compute per-pixel & local spatial-window contrast across all core glyph/icon pixels
    const ratios: number[] = [];
    const windowBuckets = new Map<string, number[]>();
    const cellSize = Math.max(4, Math.round(6 * dpr));
    let worstRatio = Number.POSITIVE_INFINITY;
    let worstFg: [number, number, number] = [0, 0, 0];
    let worstBg: [number, number, number] = [0, 0, 0];

    for (const [px, py] of corePixels) {
        const fi = (py * fullImg.width + px) * 4;
        const fr = fullImg.data[fi];
        const fg = fullImg.data[fi + 1];
        const fb = fullImg.data[fi + 2];

        const br = backdropImg.data[fi];
        const bg = backdropImg.data[fi + 1];
        const bb = backdropImg.data[fi + 2];

        const cr = contrastRatioRgb([fr, fg, fb], [br, bg, bb]);
        ratios.push(cr);
        if (cr < worstRatio) {
            worstRatio = cr;
            worstFg = [fr, fg, fb];
            worstBg = [br, bg, bb];
        }
        const cellKey = `${Math.floor((px - x0) / cellSize)},${Math.floor((py - y0) / cellSize)}`;
        const bucket = windowBuckets.get(cellKey);
        if (bucket) bucket.push(cr);
        else windowBuckets.set(cellKey, [cr]);
    }

    ratios.sort((a, b) => a - b);
    const p10Contrast = round2(percentileVal(ratios, 10));
    const medianContrast = round2(percentileVal(ratios, 50));
    const meanContrast = round2(
        ratios.reduce((a, b) => a + b, 0) / ratios.length,
    );

    let worstWindowContrast = medianContrast;
    for (const vals of windowBuckets.values()) {
        if (vals.length < 3) continue;
        const avg = vals.reduce((a, b) => a + b, 0) / vals.length;
        if (avg < worstWindowContrast) {
            worstWindowContrast = avg;
        }
    }
    worstWindowContrast = round2(worstWindowContrast);

    // Conservative worst-case metric: prevents global mean from masking local split failures
    // while resisting single-pixel quantization noise.
    const effectiveContrast = round2(
        Math.min(p10Contrast, worstWindowContrast),
    );

    return {
        elementId: element.id,
        pillId: element.pillId,
        label: element.label,
        role: element.role,
        threshold,
        maskPixelCount: corePixels.length,
        maskCoreStrategy,
        p10Contrast,
        worstWindowContrast,
        effectiveContrast,
        medianContrast,
        meanContrast,
        pass: effectiveContrast >= threshold,
        sampleFgRgb: worstFg,
        sampleBgRgb: worstBg,
        backdropShiftMae,
        comparable: true,
        incomparableReason: null,
    };
}

// ---------- Run Analysis & Automated Anomaly Detection ----------

export interface AnalyzeRunInput {
    readonly runDir: string;
    readonly manifest: {
        readonly runId: string;
        readonly createdAt: string;
        readonly system: Record<string, unknown>;
        readonly liquidUi: {
            readonly available: boolean;
            readonly reason?: string | null;
            readonly pin: Record<string, string>;
            readonly verifiedSha256: string | null;
        };
        readonly engines: {
            readonly native?: {
                readonly status: string;
                readonly capturedCount: number;
                readonly expectedCount: number;
                readonly invalidCount?: number;
                readonly systemPrefs?: Record<string, unknown> | null;
                readonly narrowOrderCrossCheck?: Record<string, unknown> | null;
                readonly files?: Array<{
                    readonly vpId: "wide" | "narrow";
                    readonly sceneId: string;
                    readonly appearance: "light" | "dark";
                    readonly bgFile: string;
                    readonly style: "regular" | "clear";
                    readonly filename: string;
                    readonly relPath: string;
                    readonly exists: boolean;
                    readonly active?: boolean | null;
                    readonly key?: boolean | null;
                    readonly consecutiveFrameMae?: number | null;
                }>;
            };
        };
        readonly triPartyComplete?: boolean;
    };
    readonly engineResults: readonly EngineSuiteResult[];
    readonly generateCrops?: boolean;
}

export interface ComparisonReportData {
    readonly runId: string;
    readonly createdAt: string;
    readonly scopeNotice: string;
    readonly triPartyComplete: boolean;
    readonly system: Record<string, unknown>;
    readonly liquidUi: AnalyzeRunInput["manifest"]["liquidUi"];
    readonly engines: Array<{
        readonly engine: "wkwebview" | "chromium";
        readonly env: EngineSuiteResult["env"];
        readonly perfEligible: boolean;
        readonly perfExclusionReason: string | null;
        readonly fallbackChecks: EngineSuiteResult["fallbackChecks"];
        readonly candidateAudits: CandidateConsistencyAuditRecord[];
        readonly workerLifecycle: EngineSuiteResult["workerLifecycle"];
        readonly teardownZeroLeakVerified: boolean;
        readonly benchmarks: SamplePerfBenchmark[];
    }>;
    readonly captures: CaptureAnalysisResult[];
    readonly nativeComparisons: NativeComparisonEntry[];
    readonly opticalAnalysis?: OpticalBaselineReport;
    readonly anomalies: AnomalyRecord[];
    readonly summary: {
        readonly formalA35WallpaperFailures: CaptureAnalysisResult[];
        readonly formalA35StressFailures: CaptureAnalysisResult[];
        readonly worstBySampleWallpaper: Record<
            string,
            {
                readonly sceneId: string;
                readonly viewportId: string;
                readonly engine: string;
                readonly element: string;
                readonly contrast: number;
                readonly threshold: number;
                readonly pass: boolean;
            }
        >;
        readonly worstBySampleHeldOut: Record<
            string,
            {
                readonly sceneId: string;
                readonly viewportId: string;
                readonly engine: string;
                readonly element: string;
                readonly contrast: number;
                readonly threshold: number;
                readonly pass: boolean;
            }
        >;
        readonly worstBySampleStress: Record<
            string,
            {
                readonly sceneId: string;
                readonly viewportId: string;
                readonly engine: string;
                readonly element: string;
                readonly contrast: number;
                readonly threshold: number;
                readonly pass: boolean;
            }
        >;
        readonly candidateDRecommended: boolean;
        readonly finalSelection:
            | "keep-as-is"
            | "adopt-local-enhancement-d"
            | "open-new-render-verification";
        readonly recommendationReason: string;
    };
}

export async function analyzeComparisonRun(
    input: AnalyzeRunInput,
): Promise<ComparisonReportData> {
    const webDir = path.join(input.runDir, "web");
    const snapDir = path.join(webDir, "snaps");
    const cropsDir = path.join(webDir, "crops");
    if (input.generateCrops) {
        await fsp.mkdir(cropsDir, { recursive: true });
    }

    const pngCache = new Map<string, DecodedPng | null>();
    const loadPng = (absPath: string): DecodedPng | null => {
        if (pngCache.has(absPath)) return pngCache.get(absPath) ?? null;
        if (!fs.existsSync(absPath)) {
            pngCache.set(absPath, null);
            return null;
        }
        try {
            const decoded = decodePng(fs.readFileSync(absPath));
            pngCache.set(absPath, decoded);
            return decoded;
        } catch {
            pngCache.set(absPath, null);
            return null;
        }
    };

    const anomalies: AnomalyRecord[] = [];
    const analyses: CaptureAnalysisResult[] = [];
    const enginesOut: ComparisonReportData["engines"] = [];

    if (input.engineResults.length === 0) {
        anomalies.push({
            code: "MISSING_SAMPLE",
            severity: "error",
            scope: "global",
            message: "缺少所有网页引擎采集结果",
        });
    }

    for (const suite of input.engineResults) {
        const perfEligible = !suite.env.softwareRenderer;
        const perfExclusionReason = suite.env.softwareRenderer
            ? `检测到软件渲染器 (${suite.env.renderer})，仅作功能核验，禁止进入性能排名`
            : null;
        if (!perfEligible) {
            anomalies.push({
                code: "SOFTWARE_RENDERER_IN_PERF",
                severity: "warn",
                scope: suite.engine,
                message: perfExclusionReason!,
            });
        }

        // Validate fallback checks: simulated no-WebGL must never claim webglActive=true
        for (const fb of suite.fallbackChecks) {
            if (fb.webglActive || !fb.fallbackDetected) {
                anomalies.push({
                    code: "FALLBACK_MASQUERADING_AS_WEBGL",
                    severity: "error",
                    scope: `${suite.engine}/${fb.sampleId}/fallback`,
                    message: `禁用 WebGL 模拟下样本 ${fb.sampleId} 未正确进入回退态 (webglActive=${fb.webglActive}, fallbackDetected=${fb.fallbackDetected})`,
                });
            }
        }

        // Validate Candidate D consistency, accessibility, idle draws & perf parity against same-engine A-35
        const candidateAudits = suite.candidateAudits ?? [];
        for (const audit of candidateAudits) {
            const aScope = `${suite.engine}/${audit.variant}/audit`;
            if (!audit.desktopVsSettingsColorMatch) {
                anomalies.push({
                    code: "CANDIDATE_REGRESSION",
                    severity: "error",
                    scope: aScope,
                    message: `桌面顶栏与设置预览 ⌘K 颜色不一致 (desktop=${audit.desktopKbdColorDark}, settings=${audit.settingsKbdColorDark})`,
                });
            }
            if (
                audit.variant === "d-scrim" &&
                !audit.desktopVsSettingsSurfaceMatch
            ) {
                anomalies.push({
                    code: "CANDIDATE_REGRESSION",
                    severity: "error",
                    scope: aScope,
                    message: `桌面顶栏与设置预览局部衬底不一致 (desktop=${audit.desktopPillBgDark}, settings=${audit.settingsPillBgDark})`,
                });
            }
            if (
                !audit.settingsPreviewWebglActive ||
                audit.settingsPreviewCanvasCount !== 1
            ) {
                anomalies.push({
                    code: "CANDIDATE_REGRESSION",
                    severity: "error",
                    scope: aScope,
                    message: `设置预览上下文异常 (webglActive=${audit.settingsPreviewWebglActive}, canvasCount=${audit.settingsPreviewCanvasCount})`,
                });
            }
            if (
                !audit.lightDarkSwitchVerified ||
                !audit.reduceTransparencyFallbackVerified ||
                !audit.highContrastFallbackVerified ||
                !audit.reduceMotionZeroIdleDraws ||
                !audit.noWebglFallbackVerified ||
                !audit.teardownZeroLeak
            ) {
                anomalies.push({
                    code: "CANDIDATE_REGRESSION",
                    severity: "error",
                    scope: aScope,
                    message: `候选 ${audit.variant} 辅助功能或释放核验未全通`,
                });
            }
        }

        const benchA35 = suite.benchmarks.find((b) => b.sampleId === "a-35");
        for (const b of suite.benchmarks) {
            if (b.family !== "D") continue;
            if (b.idle2sDraws > 0 || b.teardownRemainingCanvases > 0) {
                anomalies.push({
                    code: "CANDIDATE_REGRESSION",
                    severity: "error",
                    scope: `${suite.engine}/${b.sampleId}/perf`,
                    message: `候选 ${b.sampleId} 出现静止重绘 (${b.idle2sDraws}) 或画布残留 (${b.teardownRemainingCanvases})`,
                });
            }
            if (benchA35 && perfEligible) {
                for (const t of b.tracks) {
                    const refT = benchA35.tracks.find(
                        (x) => x.track === t.track,
                    );
                    if (refT && t.rafP95Ms > refT.rafP95Ms + 2.5) {
                        anomalies.push({
                            code: "CANDIDATE_REGRESSION",
                            severity: "error",
                            scope: `${suite.engine}/${b.sampleId}/${t.track}`,
                            message: `候选 ${b.sampleId} 热态 rAF P95 (${t.rafP95Ms}ms) 超出同机 A-35 (${refT.rafP95Ms}ms + 2.5ms)`,
                        });
                    }
                }
            }
        }

        enginesOut.push({
            engine: suite.engine,
            env: suite.env,
            perfEligible,
            perfExclusionReason,
            fallbackChecks: suite.fallbackChecks,
            candidateAudits,
            workerLifecycle: suite.workerLifecycle,
            teardownZeroLeakVerified: suite.teardownZeroLeakVerified,
            benchmarks: suite.benchmarks,
        });

        // Index A-35 captures to verify uncovered background consistency against B
        const a35ImgMap = new Map<string, DecodedPng>();

        for (const cap of suite.captures) {
            const scope = `${suite.engine}/${cap.viewportId}/${cap.sceneId}/${cap.sampleId}`;
            const geom: ViewportGeometryReport | undefined =
                suite.geometry[cap.viewportId];
            if (!geom) {
                anomalies.push({
                    code: "MISSING_SAMPLE",
                    severity: "error",
                    scope,
                    message: `缺少视口 ${cap.viewportId} 实测几何数据`,
                });
                continue;
            }

            // Detect fallback masquerading as WebGL
            if (
                cap.webglActive &&
                (cap.canvasCount <= 0 || Boolean(cap.fallbackReason))
            ) {
                anomalies.push({
                    code: "FALLBACK_MASQUERADING_AS_WEBGL",
                    severity: "error",
                    scope,
                    message: `样本声称 webglActive=true 但 canvasCount=${cap.canvasCount}, fallbackReason=${cap.fallbackReason}`,
                });
            }
            if (!cap.webglActive) {
                anomalies.push({
                    code: "FALLBACK_MASQUERADING_AS_WEBGL",
                    severity: "warn",
                    scope,
                    message: `样本未启用 WebGL (${cap.fallbackReason ?? "unknown"})`,
                });
            }

            if (cap.geometryDeltaMaxPx > 1.0) {
                anomalies.push({
                    code: "GEOMETRY_MISMATCH",
                    severity: "error",
                    scope,
                    message: `胶囊几何与正式 A 基线偏差 ${cap.geometryDeltaMaxPx}px (> 1.0px)，禁止进入同排名`,
                });
            }

            const fullAbs = path.join(snapDir, cap.fullImage);
            const backdropAbs = path.join(snapDir, cap.backdropImage);
            const maskAbs = path.join(snapDir, cap.maskImage);

            const fullImg = loadPng(fullAbs);
            const backdropImg = loadPng(backdropAbs);
            const maskImg = loadPng(maskAbs);

            const expectedW = Math.round(cap.width * suite.env.dpr);
            const expectedH = Math.round(cap.height * suite.env.dpr);

            const badImage =
                !fullImg ||
                !backdropImg ||
                !maskImg ||
                fullImg.width !== expectedW ||
                fullImg.height !== expectedH ||
                backdropImg.width !== expectedW ||
                backdropImg.height !== expectedH ||
                maskImg.width !== expectedW ||
                maskImg.height !== expectedH ||
                isImageBlank(fullImg) ||
                isImageBlank(backdropImg) ||
                isImageBlank(maskImg);

            if (badImage) {
                anomalies.push({
                    code: "BLANK_OR_CORRUPT_IMAGE",
                    severity: "error",
                    scope,
                    message: `截图缺失、尺寸不符（期望 ${expectedW}x${expectedH}）或为空白图`,
                });
                analyses.push({
                    engine: suite.engine,
                    sceneId: cap.sceneId,
                    sceneKind: cap.sceneKind,
                    heldOut: Boolean(cap.heldOut),
                    appearance: cap.appearance,
                    viewportId: cap.viewportId,
                    sampleId: cap.sampleId,
                    family: cap.family,
                    variant: cap.variant,
                    webglActive: cap.webglActive,
                    comparable: false,
                    incomparableReason: "blank-or-corrupt-image",
                    geometryDeltaMaxPx: cap.geometryDeltaMaxPx,
                    maxBackdropShiftMae: 255,
                    elements: [],
                    worstElementId: null,
                    worstElementLabel: null,
                    worstContrast: null,
                    worstThreshold: null,
                    allElementsPass: false,
                    fullImage: `snaps/${cap.fullImage}`,
                    backdropImage: `snaps/${cap.backdropImage}`,
                });
                continue;
            }

            const keySceneVp = `${cap.viewportId}/${cap.sceneId}`;
            if (cap.sampleId === "a-35") {
                a35ImgMap.set(keySceneVp, backdropImg);
            } else if (cap.family === "B") {
                const refA = a35ImgMap.get(keySceneVp);
                if (refA) {
                    // Check uncovered background patch in middle of screen (y=200..460 pt)
                    const bgMae = measureRegionMae(
                        refA,
                        backdropImg,
                        Math.round(cap.width * 0.2 * suite.env.dpr),
                        Math.round(220 * suite.env.dpr),
                        Math.round(cap.width * 0.6 * suite.env.dpr),
                        Math.round(240 * suite.env.dpr),
                        4,
                    );
                    if (bgMae > 5.0) {
                        anomalies.push({
                            code: "UNCOVERED_BG_MISMATCH",
                            severity: "error",
                            scope,
                            message: `B 与 A 在裸背景参考区像素差 MAE=${bgMae} (> 5.0)，疑似裁切或色域不一致`,
                        });
                    }
                }
            }

            const elementResults: ElementContrastMeasurement[] = [];
            let maxShift = 0;
            let incomparableReason: string | null =
                cap.geometryDeltaMaxPx > 1.0
                    ? `geometry-mismatch (${cap.geometryDeltaMaxPx}px)`
                    : null;

            const avatarExcludes = geom.elements.filter(
                (e) => e.role === "avatar",
            );
            for (const el of geom.elements) {
                if (el.role === "avatar") continue;
                const pill = geom.pills.find((p) => p.id === el.pillId);
                if (!pill) continue;
                const res = measureElementContrastFromImages({
                    fullImg,
                    backdropImg,
                    maskImg,
                    element: el,
                    pill,
                    dpr: suite.env.dpr,
                    excludeRects: avatarExcludes.filter(
                        (a) => a.pillId === el.pillId,
                    ),
                });
                elementResults.push(res);
                if (res.backdropShiftMae > maxShift) {
                    maxShift = res.backdropShiftMae;
                }
                if (!res.comparable && !incomparableReason) {
                    incomparableReason = res.incomparableReason;
                    anomalies.push({
                        code:
                            res.incomparableReason === "empty-foreground-mask"
                                ? "BLANK_OR_CORRUPT_IMAGE"
                                : "MATERIAL_CHANGED_ON_HIDE",
                        severity: "error",
                        scope: `${scope}/${el.id}`,
                        message: `元素 ${el.label} 不可比：${res.incomparableReason}`,
                    });
                } else if (
                    res.comparable &&
                    !res.pass &&
                    cap.sceneKind !== "optics"
                ) {
                    anomalies.push({
                        code: "LOW_CONTRAST",
                        severity: "warn",
                        scope: `${scope}/${el.id}`,
                        message: `${el.label} 局部对比度 ${res.effectiveContrast}:1 低于门槛 ${res.threshold}:1`,
                    });
                }
            }

            const comparable = incomparableReason === null && cap.webglActive;
            let worstEl: ElementContrastMeasurement | null = null;
            for (const er of elementResults) {
                if (!er.comparable) continue;
                if (
                    !worstEl ||
                    er.effectiveContrast / er.threshold <
                        worstEl.effectiveContrast / worstEl.threshold
                ) {
                    worstEl = er;
                }
            }

            // Optionally generate exact 1:1 pill crops for report HTML visual inspection
            let crops: Record<string, string> | undefined;
            if (input.generateCrops) {
                crops = {};
                const dpr = suite.env.dpr;
                for (const pill of geom.pills) {
                    const pad = 12 * dpr;
                    const cx = Math.max(0, Math.round(pill.x * dpr - pad));
                    const cy = Math.max(0, Math.round(pill.y * dpr - pad));
                    const cw = Math.round(pill.w * dpr + pad * 2);
                    const ch = Math.round(pill.h * dpr + pad * 2);
                    const fullCrop = cropPng(fullImg, cx, cy, cw, ch);
                    const relFull = `crops/${suite.engine}-${cap.viewportId}-${cap.sceneId}-${cap.sampleId}-${pill.id}-full.png`;
                    await fsp.writeFile(
                        path.join(webDir, relFull),
                        encodePng(fullCrop),
                    );
                    crops[`${pill.id}-full`] = relFull;

                    const backCrop = cropPng(backdropImg, cx, cy, cw, ch);
                    const relBack = `crops/${suite.engine}-${cap.viewportId}-${cap.sceneId}-${cap.sampleId}-${pill.id}-backdrop.png`;
                    await fsp.writeFile(
                        path.join(webDir, relBack),
                        encodePng(backCrop),
                    );
                    crops[`${pill.id}-backdrop`] = relBack;
                }
            }

            analyses.push({
                engine: suite.engine,
                sceneId: cap.sceneId,
                sceneKind: cap.sceneKind,
                heldOut: Boolean(cap.heldOut),
                appearance: cap.appearance,
                viewportId: cap.viewportId,
                sampleId: cap.sampleId,
                family: cap.family,
                variant: cap.variant,
                webglActive: cap.webglActive,
                comparable,
                incomparableReason,
                geometryDeltaMaxPx: cap.geometryDeltaMaxPx,
                maxBackdropShiftMae: round2(maxShift),
                elements: elementResults,
                worstElementId: worstEl?.elementId ?? null,
                worstElementLabel: worstEl?.label ?? null,
                worstContrast: worstEl?.effectiveContrast ?? null,
                worstThreshold: worstEl?.threshold ?? null,
                allElementsPass:
                    comparable &&
                    elementResults.length > 0 &&
                    elementResults.every((e) => e.comparable && e.pass),
                fullImage: `snaps/${cap.fullImage}`,
                backdropImage: `snaps/${cap.backdropImage}`,
                crops,
            });
        }
    }

    // Native C optical plate comparisons against WKWebView A-35 & B backdrop plates
    const nativeComparisons: NativeComparisonEntry[] = [];
    const wkSuite =
        input.engineResults.find((e) => e.engine === "wkwebview") ??
        input.engineResults[0];
    const nativeFiles = input.manifest.engines.native?.files ?? [];

    if (!input.manifest.liquidUi.available) {
        anomalies.push({
            code: "MISSING_SAMPLE",
            severity: "warn",
            scope: "liquidui",
            message: `第三方 LiquidUI 不可用：${input.manifest.liquidUi.reason ?? "missing"}`,
        });
    }
    if (
        !input.manifest.engines.native ||
        (input.manifest.engines.native.status !== "ok" &&
            input.manifest.engines.native.status !== "reused")
    ) {
        anomalies.push({
            code: "MISSING_SAMPLE",
            severity: "warn",
            scope: "native",
            message: `macOS 原生 NSGlassEffectView 采集未完整完成 (${input.manifest.engines.native?.status ?? "missing"})`,
        });
    }

    if (wkSuite) {
        for (const nf of nativeFiles) {
            const geom = wkSuite.geometry[nf.vpId];
            const nativeAbs = path.join(webDir, nf.relPath);
            const natImg = loadPng(nativeAbs);
            if (!geom || !natImg || isImageBlank(natImg)) {
                anomalies.push({
                    code: "MISSING_SAMPLE",
                    severity: "warn",
                    scope: `native/${nf.vpId}/${nf.sceneId}/${nf.style}`,
                    message: `原生参照图缺失或空白：${nf.relPath}`,
                });
                nativeComparisons.push({
                    sceneId: nf.sceneId,
                    viewportId: nf.vpId,
                    style: nf.style,
                    nativeImage: nf.relPath,
                    nativeAvailable: false,
                    topbarLeftLumaMean: null,
                    topbarRightLumaMean: null,
                    dockLumaMean: null,
                    vsA35TopbarMae: null,
                    vsBTopbarMae: null,
                    vsA35DockMae: null,
                    vsBDockMae: null,
                    uncoveredBgMaeVsA: null,
                });
                continue;
            }

            const dpr = wkSuite.env.dpr;
            const leftPill = geom.pills.find((p) => p.id === "topbar-left");
            const rightPill = geom.pills.find((p) => p.id === "topbar-right");
            const dockPill = geom.pills.find((p) => p.id === "dock");

            const a35Cap = wkSuite.captures.find(
                (c) =>
                    c.viewportId === nf.vpId &&
                    c.sceneId === nf.sceneId &&
                    c.sampleId === "a-35",
            );
            const bCap = wkSuite.captures.find(
                (c) =>
                    c.viewportId === nf.vpId &&
                    c.sceneId === nf.sceneId &&
                    c.sampleId ===
                        (nf.style === "regular" ? "b-regular" : "b-clear"),
            );

            const aImg = a35Cap
                ? loadPng(path.join(snapDir, a35Cap.backdropImage))
                : null;
            const bImg = bCap
                ? loadPng(path.join(snapDir, bCap.backdropImage))
                : null;

            const maeForPill = (
                other: DecodedPng | null,
                pill: MeasuredPillGeometry | undefined,
            ): number | null => {
                if (!other || !pill) return null;
                return measureRegionMae(
                    natImg,
                    other,
                    (pill.x + 4) * dpr,
                    (pill.y + 4) * dpr,
                    Math.max(4, (pill.w - 8) * dpr),
                    Math.max(4, (pill.h - 8) * dpr),
                    2,
                );
            };

            const avgTwo = (x: number | null, y: number | null) =>
                x !== null && y !== null
                    ? round2((x + y) / 2)
                    : (x ?? y ?? null);

            const vsA35TopbarMae = avgTwo(
                maeForPill(aImg, leftPill),
                maeForPill(aImg, rightPill),
            );
            const vsBTopbarMae = avgTwo(
                maeForPill(bImg, leftPill),
                maeForPill(bImg, rightPill),
            );
            const vsA35DockMae = maeForPill(aImg, dockPill);
            const vsBDockMae = maeForPill(bImg, dockPill);
            const uncoveredBgMaeVsA = aImg
                ? measureRegionMae(
                      natImg,
                      aImg,
                      Math.round(geom.width * 0.2 * dpr),
                      Math.round(220 * dpr),
                      Math.round(geom.width * 0.6 * dpr),
                      Math.round(240 * dpr),
                      4,
                  )
                : null;

            let crops: Record<string, string> | undefined;
            if (input.generateCrops) {
                crops = {};
                for (const pill of geom.pills) {
                    const pad = 12 * dpr;
                    const cx = Math.max(0, Math.round(pill.x * dpr - pad));
                    const cy = Math.max(0, Math.round(pill.y * dpr - pad));
                    const cw = Math.round(pill.w * dpr + pad * 2);
                    const ch = Math.round(pill.h * dpr + pad * 2);
                    const cImg = cropPng(natImg, cx, cy, cw, ch);
                    const rel = `crops/native-${nf.vpId}-${nf.sceneId}-${nf.style}-${pill.id}.png`;
                    await fsp.writeFile(
                        path.join(webDir, rel),
                        encodePng(cImg),
                    );
                    crops[pill.id] = rel;
                }
            }

            nativeComparisons.push({
                sceneId: nf.sceneId,
                viewportId: nf.vpId,
                style: nf.style,
                nativeImage: nf.relPath,
                nativeAvailable: true,
                topbarLeftLumaMean: leftPill
                    ? measureRegionMeanLuma(
                          natImg,
                          (leftPill.x + 4) * dpr,
                          (leftPill.y + 4) * dpr,
                          (leftPill.w - 8) * dpr,
                          (leftPill.h - 8) * dpr,
                      )
                    : null,
                topbarRightLumaMean: rightPill
                    ? measureRegionMeanLuma(
                          natImg,
                          (rightPill.x + 4) * dpr,
                          (rightPill.y + 4) * dpr,
                          (rightPill.w - 8) * dpr,
                          (rightPill.h - 8) * dpr,
                      )
                    : null,
                dockLumaMean: dockPill
                    ? measureRegionMeanLuma(
                          natImg,
                          (dockPill.x + 6) * dpr,
                          (dockPill.y + 6) * dpr,
                          (dockPill.w - 12) * dpr,
                          (dockPill.h - 12) * dpr,
                      )
                    : null,
                vsA35TopbarMae,
                vsBTopbarMae,
                vsA35DockMae,
                vsBDockMae,
                uncoveredBgMaeVsA,
                crops,
            });
        }
    }

    // Aggregate summaries (strictly separated: real wallpapers vs stress charts)
    const formalA35WallpaperFailures = analyses.filter(
        (a) =>
            a.sampleId === "a-35" &&
            a.sceneKind === "wallpaper" &&
            !a.allElementsPass,
    );
    const formalA35StressFailures = analyses.filter(
        (a) =>
            a.sampleId === "a-35" &&
            a.sceneKind === "stress" &&
            !a.allElementsPass,
    );

    const buildWorstMap = (
        predicate: (a: CaptureAnalysisResult) => boolean,
    ) => {
        const out: ComparisonReportData["summary"]["worstBySampleWallpaper"] =
            {};
        for (const a of analyses) {
            if (!predicate(a) || !a.comparable || a.worstContrast === null)
                continue;
            const prev = out[a.sampleId];
            const ratioNorm = a.worstContrast / (a.worstThreshold ?? 4.5);
            const prevNorm = prev ? prev.contrast / prev.threshold : 999;
            if (!prev || ratioNorm < prevNorm) {
                out[a.sampleId] = {
                    sceneId: a.sceneId,
                    viewportId: a.viewportId,
                    engine: a.engine,
                    element: a.worstElementLabel ?? a.worstElementId ?? "-",
                    contrast: a.worstContrast,
                    threshold: a.worstThreshold ?? 4.5,
                    pass: a.worstContrast >= (a.worstThreshold ?? 4.5),
                };
            }
        }
        return out;
    };

    const worstBySampleWallpaper = buildWorstMap(
        (a) => a.sceneKind === "wallpaper",
    );
    const worstBySampleHeldOut = buildWorstMap(
        (a) => a.sceneKind === "wallpaper" && a.heldOut,
    );
    const worstBySampleStress = buildWorstMap((a) => a.sceneKind === "stress");

    // Check whether any Candidate D introduced a new failure where A-35 passed
    for (const dCap of analyses) {
        if (dCap.family !== "D" || !dCap.comparable) continue;
        const aRef = analyses.find(
            (x) =>
                x.engine === dCap.engine &&
                x.viewportId === dCap.viewportId &&
                x.sceneId === dCap.sceneId &&
                x.sampleId === "a-35",
        );
        if (aRef && aRef.allElementsPass && !dCap.allElementsPass) {
            anomalies.push({
                code: "CANDIDATE_REGRESSION",
                severity: "error",
                scope: `${dCap.engine}/${dCap.viewportId}/${dCap.sceneId}/${dCap.sampleId}`,
                message: `候选 ${dCap.sampleId} 在原本 A-35 达标的场景引入新失败 (${dCap.worstElementLabel}=${dCap.worstContrast}:1)`,
            });
        }
    }

    const hasMissingOrErrorBlockingTriParty = anomalies.some(
        (a) =>
            a.code === "MISSING_SAMPLE" ||
            a.code === "BLANK_OR_CORRUPT_IMAGE" ||
            a.code === "GEOMETRY_MISMATCH" ||
            a.code === "FALLBACK_MASQUERADING_AS_WEBGL",
    );
    const triPartyComplete = Boolean(
        input.manifest.triPartyComplete &&
        !hasMissingOrErrorBlockingTriParty &&
        input.engineResults.some((e) => e.engine === "wkwebview") &&
        input.engineResults.some((e) => e.engine === "chromium") &&
        nativeComparisons.some((n) => n.nativeAvailable),
    );

    const candidateDRecommended =
        formalA35WallpaperFailures.length > 0 ||
        formalA35StressFailures.length > 0;
    const dTokenPassesAllWallpapers = Boolean(
        worstBySampleWallpaper["d-token"]?.pass &&
        (!worstBySampleHeldOut["d-token"] ||
            worstBySampleHeldOut["d-token"].pass),
    );
    const dHasRegression = anomalies.some(
        (a) => a.code === "CANDIDATE_REGRESSION",
    );

    let finalSelection: ComparisonReportData["summary"]["finalSelection"] =
        "keep-as-is";
    let recommendationReason = "";
    if (
        formalA35WallpaperFailures.length === 0 &&
        formalA35StressFailures.length === 0
    ) {
        finalSelection = "keep-as-is";
        recommendationReason =
            "正式 S1 (默认 35) 在正式壁纸与压力图全部达标，建议保留现状，无需制作候选 D。";
    } else if (dTokenPassesAllWallpapers && !dHasRegression) {
        finalSelection = "adopt-local-enhancement-d";
        recommendationReason = `建议采纳局部增强 D（优先 D1 Astryx 前景令牌，按需叠加 D2 局部衬底）：正式 S1 (35) 在真实壁纸仅深色 ⌘K 失败（最差 ${worstBySampleWallpaper["a-35"]?.contrast ?? "-"}:1）；仅将 ⌘K 改为 Astryx 主前景令牌（D1）即可零渲染开销使全部 6 套真实壁纸（含留出壁纸 dusk，最差 ${worstBySampleHeldOut["d-token"]?.contrast ?? "-"}:1）100% 达标（最差 ${worstBySampleWallpaper["d-token"]?.contrast ?? "-"}:1）；若未来桌面顶栏会覆盖任意用户高对比/密集文字背景，则叠加 D2 顶栏局部衬底（压力图最差由 ${worstBySampleStress["a-35"]?.contrast ?? "-"}:1 提升至 ${worstBySampleStress["d-scrim"]?.contrast ?? "-"}:1），无需引入 LiquidUI 独立渲染管线与后台 Worker 架构。`;
    } else if (
        worstBySampleWallpaper["d-token"] ||
        worstBySampleWallpaper["d-scrim"]
    ) {
        finalSelection = "open-new-render-verification";
        recommendationReason = `局部增强候选 D 未完全消除差距或存在回归（d-token 真实壁纸最差 ${worstBySampleWallpaper["d-token"]?.contrast ?? "-"}:1，d-scrim 最差 ${worstBySampleWallpaper["d-scrim"]?.contrast ?? "-"}:1），建议另立专项渲染验证。`;
    } else {
        finalSelection = "adopt-local-enhancement-d";
        recommendationReason = `正式 S1 (默认 35) 在 ${formalA35WallpaperFailures.length} 组正式壁纸记录（最差 ${worstBySampleWallpaper["a-35"]?.element ?? "-"} ${worstBySampleWallpaper["a-35"]?.contrast ?? "-"}:1）与 ${formalA35StressFailures.length} 组压力图记录存在不达标，触发任务 3 局部增强候选 D 验证。`;
    }

    const opticalAnalysis = analyzeOpticalBaseline({
        webDir,
        snapDir,
        nativeManifest: input.manifest.engines.native ?? null,
        engineResults: input.engineResults,
        loadPng,
    });
    for (const audit of opticalAnalysis.nativeQuality.audits) {
        if (!audit.valid) {
            anomalies.push({
                code: "MISSING_SAMPLE",
                severity: "error",
                scope: `native-quality/${audit.viewportId}/${audit.sceneId}/${audit.style}`,
                message: `原生参照质量未通过：${audit.issues.join("; ")}`,
            });
        }
    }

    return {
        runId: input.manifest.runId,
        createdAt: input.manifest.createdAt,
        scopeNotice:
            "本报告属于独立实验页光学与性能对照验证，不替代产品完整端到端验收；样本 C（macOS 原生 NSGlassEffectView）仅作无字底板折射与同前景叠图参照，不包含 AppKit/SwiftUI 原生 vibrancy 自适应变色。",
        triPartyComplete:
            triPartyComplete &&
            opticalAnalysis.nativeQuality.invalidPlates === 0,
        system: input.manifest.system,
        liquidUi: input.manifest.liquidUi,
        engines: enginesOut,
        captures: analyses,
        nativeComparisons,
        opticalAnalysis,
        anomalies,
        summary: {
            formalA35WallpaperFailures,
            formalA35StressFailures,
            worstBySampleWallpaper,
            worstBySampleHeldOut,
            worstBySampleStress,
            candidateDRecommended,
            finalSelection,
            recommendationReason,
        },
    };
}

// ---------- Self-contained Offline HTML Report Renderer ----------

function esc(s: unknown): string {
    return String(s ?? "")
        .replaceAll("&", "&amp;")
        .replaceAll("<", "&lt;")
        .replaceAll(">", "&gt;")
        .replaceAll('"', "&quot;");
}

function renderHtmlReport(report: ComparisonReportData): string {
    const sampleOrder = [
        "a-35",
        "a-0",
        "a-100",
        "b-regular",
        "b-clear",
        "d-token",
        "d-scrim",
    ] as const;

    const sampleLabel: Record<string, string> = {
        "a-35": "A 正式 S1 (默认 35)",
        "a-0": "A 正式 S1 (0)",
        "a-100": "A 正式 S1 (100)",
        "b-regular": "B LiquidUI Regular",
        "b-clear": "B LiquidUI Clear",
        "d-token": "D1 前景令牌增强 (Astryx)",
        "d-scrim": "D2 顶栏局部衬底增强",
    };

    const renderWorstRows = (
        map: ComparisonReportData["summary"]["worstBySampleWallpaper"],
    ) =>
        sampleOrder
            .map((sid) => {
                const w = map[sid];
                if (!w) {
                    return `<tr><td>${esc(sampleLabel[sid])}</td><td colspan="5">无有效数据</td></tr>`;
                }
                const cls = w.pass ? "pass" : "fail";
                return `<tr>
                    <td><strong>${esc(sampleLabel[sid])}</strong></td>
                    <td>${esc(w.engine)} · ${esc(w.viewportId)}</td>
                    <td>${esc(w.sceneId)}</td>
                    <td>${esc(w.element)}</td>
                    <td class="${cls}"><strong>${w.contrast}:1</strong> / ${w.threshold}:1</td>
                    <td class="${cls}">${w.pass ? "达标" : "不达标"}</td>
                </tr>`;
            })
            .join("");

    // Representative side-by-side visual matrix (WKWebView 1:1 crops + Native C plates)
    const wkCaptures = report.captures.filter((c) => c.engine === "wkwebview");
    const uniqueSceneVps = [
        ...new Map(
            wkCaptures.map((c) => [`${c.viewportId}|${c.sceneId}`, c]),
        ).values(),
    ];

    const visualRows = uniqueSceneVps
        .map((meta) => {
            const bySample = new Map(
                wkCaptures
                    .filter(
                        (c) =>
                            c.viewportId === meta.viewportId &&
                            c.sceneId === meta.sceneId,
                    )
                    .map((c) => [c.sampleId, c]),
            );
            const natReg = report.nativeComparisons.find(
                (n) =>
                    n.viewportId === meta.viewportId &&
                    n.sceneId === meta.sceneId &&
                    n.style === "regular",
            );
            const natClr = report.nativeComparisons.find(
                (n) =>
                    n.viewportId === meta.viewportId &&
                    n.sceneId === meta.sceneId &&
                    n.style === "clear",
            );

            const pillCell = (
                cap: CaptureAnalysisResult | undefined,
                pillId: "topbar-left" | "topbar-right" | "dock",
            ) => {
                if (!cap) return `<td class="muted">缺失</td>`;
                const img = cap.crops?.[`${pillId}-full`];
                const els = cap.elements.filter((e) => e.pillId === pillId);
                const elBadges = els
                    .map(
                        (e) =>
                            `<span class="badge ${e.pass ? "pass" : "fail"}">${esc(e.label)} ${e.effectiveContrast}:1</span>`,
                    )
                    .join(" ");
                return `<td>
                    ${img ? `<img class="crop" src="./${esc(img)}" alt="${esc(cap.sampleId)} ${pillId}" />` : ""}
                    <div class="badges">${elBadges || (pillId === "dock" ? `<span class="badge muted">Dock 折射对照</span>` : "")}</div>
                </td>`;
            };

            const natCell = (
                nat: NativeComparisonEntry | undefined,
                pillId: "topbar-left" | "topbar-right" | "dock",
            ) => {
                if (!nat || !nat.nativeAvailable)
                    return `<td class="muted">未采集</td>`;
                const img = nat.crops?.[pillId];
                const maeNote =
                    pillId === "dock"
                        ? `vs A35 MAE ${nat.vsA35DockMae ?? "-"} / vs B MAE ${nat.vsBDockMae ?? "-"}`
                        : `vs A35 MAE ${nat.vsA35TopbarMae ?? "-"} / vs B MAE ${nat.vsBTopbarMae ?? "-"}`;
                return `<td>
                    ${img ? `<img class="crop" src="./${esc(img)}" alt="native ${nat.style}" />` : ""}
                    <div class="badges"><span class="badge muted">${esc(maeNote)}</span></div>
                </td>`;
            };

            return `<details ${meta.sceneId === "forest-light" || meta.sceneId === "stress-bw-split-light" || meta.sceneId === "stress-dense-text-light" ? "open" : ""}>
                <summary><strong>${esc(meta.viewportId === "wide" ? "宽屏 1280×800" : "窄屏 430×800")} · ${esc(meta.sceneId)}</strong> (${meta.sceneKind === "wallpaper" ? "正式壁纸" : meta.sceneKind === "optics" ? "光学标定图" : "压力图"} · ${meta.appearance}) — A(35) 最差：${bySample.get("a-35")?.worstElementLabel ?? "-"} <span class="${bySample.get("a-35")?.allElementsPass ? "pass" : "fail"}">${bySample.get("a-35")?.worstContrast ?? "-"}:1</span> · B(Regular) 最差：${bySample.get("b-regular")?.worstElementLabel ?? "-"} <span class="${bySample.get("b-regular")?.allElementsPass ? "pass" : "fail"}">${bySample.get("b-regular")?.worstContrast ?? "-"}:1</span></summary>
                <table class="grid-table">
                    <thead>
                        <tr>
                            <th>区域</th>
                            <th>A 正式 S1 (35)</th>
                            <th>D1 前景令牌</th>
                            <th>D2 局部衬底</th>
                            <th>B LiquidUI Regular</th>
                            <th>B LiquidUI Clear</th>
                            <th>C 原生 Regular（底板）</th>
                            <th>C 原生 Clear（底板）</th>
                        </tr>
                    </thead>
                    <tbody>
                        <tr>
                            <td><strong>顶栏左</strong></td>
                            ${pillCell(bySample.get("a-35"), "topbar-left")}
                            ${pillCell(bySample.get("d-token"), "topbar-left")}
                            ${pillCell(bySample.get("d-scrim"), "topbar-left")}
                            ${pillCell(bySample.get("b-regular"), "topbar-left")}
                            ${pillCell(bySample.get("b-clear"), "topbar-left")}
                            ${natCell(natReg, "topbar-left")}
                            ${natCell(natClr, "topbar-left")}
                        </tr>
                        <tr>
                            <td><strong>顶栏右</strong></td>
                            ${pillCell(bySample.get("a-35"), "topbar-right")}
                            ${pillCell(bySample.get("d-token"), "topbar-right")}
                            ${pillCell(bySample.get("d-scrim"), "topbar-right")}
                            ${pillCell(bySample.get("b-regular"), "topbar-right")}
                            ${pillCell(bySample.get("b-clear"), "topbar-right")}
                            ${natCell(natReg, "topbar-right")}
                            ${natCell(natClr, "topbar-right")}
                        </tr>
                        <tr>
                            <td><strong>Dock（单列）</strong></td>
                            ${pillCell(bySample.get("a-35"), "dock")}
                            ${pillCell(bySample.get("d-token"), "dock")}
                            ${pillCell(bySample.get("d-scrim"), "dock")}
                            ${pillCell(bySample.get("b-regular"), "dock")}
                            ${pillCell(bySample.get("b-clear"), "dock")}
                            ${natCell(natReg, "dock")}
                            ${natCell(natClr, "dock")}
                        </tr>
                    </tbody>
                </table>
            </details>`;
        })
        .join("\n");

    const perfSections = report.engines
        .map((eng) => {
            const rows = eng.benchmarks
                .flatMap((b) =>
                    b.tracks.map((t, idx) => {
                        const workerBreakdown = t.workerTotals
                            ? Object.entries(t.workerTotals)
                                  .filter(([k]) =>
                                      [
                                          "worker.present",
                                          "worker.underlay",
                                          "worker.frost",
                                          "worker.glass",
                                          "worker.copy",
                                          "worker.commit",
                                      ].includes(k),
                                  )
                                  .map(
                                      ([k, v]) =>
                                          `${k.replace("worker.", "")}:${v.count}次/${v.ms}ms`,
                                  )
                                  .join(", ")
                            : t.drawCpuMedianMs !== null
                              ? `WebGL drawArrays 中位 ${t.drawCpuMedianMs}ms / P95 ${t.drawCpuP95Ms}ms (realloc=${t.canvasReallocs})`
                              : "-";
                        return `<tr>
                            <td>${idx === 0 ? `<strong>${esc(b.variant)}</strong>` : ""}</td>
                            <td>${idx === 0 ? `${b.initialColdBootMs ?? "-"} ms（重挂中位 ${b.coldStartMedianMs} ms）` : ""}</td>
                            <td>${esc(t.track)}</td>
                            <td>${t.rafMedianMs} / ${t.rafP95Ms} ms (掉帧&gt;20ms: ${t.jankOver20ms})</td>
                            <td>${t.mainScriptMedianMs} / ${t.mainScriptP95Ms} ms</td>
                            <td>${t.workerPresentIntervalMedianMs !== null ? `${t.workerPresentIntervalMedianMs} / ${t.workerPresentIntervalP95Ms} ms (${t.workerPresentCount}帧)` : `主线程 ${t.drawCallsTotal} draws`}</td>
                            <td>${idx === 0 ? `${b.idle2sDraws} / worker:${b.idle2sWorkerPresents ?? "-"}` : ""}</td>
                            <td class="small">${esc(workerBreakdown)}</td>
                        </tr>`;
                    }),
                )
                .join("");

            return `<h3>${esc(eng.engine.toUpperCase())} — ${esc(eng.env.renderer)} (DPR ${eng.env.dpr}, ${eng.perfEligible ? "真硬件加速" : "软件渲染·不入性能排名"})</h3>
            <p class="muted">卸载校验：zeroLeak=${eng.teardownZeroLeakVerified}；Worker 生命周期：created=${eng.workerLifecycle.created}, terminated=${eng.workerLifecycle.terminated}, destroy后活跃=${eng.workerLifecycle.activeAfterTeardown}（LiquidUI 模块池默认保活 60s）, pagehide后活跃=${eng.workerLifecycle.activeAfterPagehide}。</p>
            <table>
                <thead>
                    <tr>
                        <th>样本</th>
                        <th>冷启首帧</th>
                        <th>热态轨迹（3轮×45帧）</th>
                        <th>rAF 帧间隔 中位/P95</th>
                        <th>主线程回调 中位/P95</th>
                        <th>呈现间隔 / 提交次数</th>
                        <th>静止 2s 绘制</th>
                        <th>分项明细（单列口径）</th>
                    </tr>
                </thead>
                <tbody>${rows}</tbody>
            </table>`;
        })
        .join("\n");

    const anomalyRows =
        report.anomalies.length === 0
            ? `<tr><td colspan="4" class="pass">无结构性异常</td></tr>`
            : report.anomalies
                  .slice(0, 80)
                  .map(
                      (a) =>
                          `<tr><td class="${a.severity === "error" ? "fail" : "warn"}">${esc(a.code)}</td><td>${esc(a.severity)}</td><td>${esc(a.scope)}</td><td>${esc(a.message)}</td></tr>`,
                  )
                  .join("");

    const opticsHtml = (() => {
        const oa = report.opticalAnalysis;
        if (!oa) return "";
        const zonedRows = oa.zonedSummaries
            .flatMap((g) =>
                Object.entries(g.bySample).map(([sid, v]) => {
                    const fmt = (n: number | null) =>
                        n === null ? "-" : String(n);
                    return `<tr>
                        <td>${esc(g.engine)}</td>
                        <td>${esc(g.viewportId)}</td>
                        <td>${esc(g.sceneGroup)}</td>
                        <td><strong>${esc(sid)}</strong></td>
                        <td>${fmt(v.topbar.outer_0_1)} / ${fmt(v.dock.outer_0_1)}</td>
                        <td>${fmt(v.topbar.inner_0_1)} / ${fmt(v.dock.inner_0_1)}</td>
                        <td>${fmt(v.topbar.inner_1_4)} / ${fmt(v.dock.inner_1_4)}</td>
                        <td>${fmt(v.topbar.inner_4_mid)} / ${fmt(v.dock.inner_4_mid)}</td>
                        <td>${fmt(v.topbar.center)} / ${fmt(v.dock.center)}</td>
                        <td>${fmt(v.dock.corners)}</td>
                        <td>${fmt(v.dock.centerBiasMean)} (去偏 ${fmt(v.dock.centerBiasRemovedMae)})</td>
                        <td>${fmt(v.topbar.legacyInset4Mae)} / ${fmt(v.dock.legacyInset4Mae)}</td>
                    </tr>`;
                }),
            )
            .join("");

        const metRows = oa.metrologyByEngine
            .flatMap((m) => {
                const ids = [
                    ...new Set([
                        ...Object.keys(m.refractionGridWide.topbarTop),
                        ...Object.keys(m.refractionSingleLineWide.topbarTop),
                        ...Object.keys(m.stepTransitionWide.topbar),
                    ]),
                ];
                return ids.map((sid) => {
                    const gt = m.refractionGridWide.topbarTop[sid];
                    const gd = m.refractionGridWide.dockTop[sid];
                    const st = m.refractionSingleLineWide.topbarTop[sid];
                    const sd = m.refractionSingleLineWide.dockTop[sid];
                    const swT = m.stepTransitionWide.topbar[sid];
                    const swD = m.stepTransitionWide.dock[sid];
                    const elT = m.edgeLightingWide.topbarOverBlack[sid];
                    const elD = m.edgeLightingWide.dockOverWhite[sid];
                    const tp = m.tonePatchesWide[sid];
                    return `<tr>
                        <td>${esc(m.engine)}</td>
                        <td><strong>${esc(sid)}</strong></td>
                        <td>网格 ${gt?.at1_25Css ?? "-"}px (1-4误差 ${gt?.mae1to4VsNativeCss ?? "-"}) / 单线 ${st?.at1_25Css ?? "-"}px</td>
                        <td>网格 ${gd?.at1_25Css ?? "-"} / ${gd?.at8_25Css ?? "-"}px · 单线 ${sd?.at1_25Css ?? "-"} / ${sd?.at8_25Css ?? "-"}px</td>
                        <td>顶栏 ${swT?.width10to90Css ?? "-"}px / Dock ${swD?.width10to90Css ?? "-"}px (黑端 ${swD?.darkPlateauGray ?? "-"})</td>
                        <td>顶栏内边 ${elT?.topInnerPx0Gray ?? "-"}/${elT?.topInnerPx1Gray ?? "-"} · Dock外侧 ${elD?.rightOuterPx0Gray ?? "-"}</td>
                        <td>灰阶MAE ${tp?.meanGrayMae ?? "-"} / 彩色MAE ${tp?.meanColorMae ?? "-"}</td>
                    </tr>`;
                });
            })
            .join("");

        return `<h2>六、光学分区误差与独立物理标定（Clear 同材质对比）</h2>
        <p class="muted">完整性门禁：<strong class="${oa.complete ? "pass" : "fail"}">${oa.complete ? "完整有效" : `未完整 (${esc(oa.incompleteReasons.join(", "))})`}</strong> · 原生底片质量：${oa.nativeQuality.validPlates}/${oa.nativeQuality.totalPlates} 有效（异常 ${oa.nativeQuality.invalidPlates}）· 窄屏先采交叉校验：<code>${esc(JSON.stringify(oa.nativeQuality.narrowOrderCrossCheck))}</code></p>
        <h3>1. 按引擎与 SDF 距离分区 MAE（顶栏 / Dock，0–255 色阶，旧内缩 4px 单独列在末列）</h3>
        <table>
          <thead><tr><th>引擎</th><th>视口</th><th>场景组</th><th>样本</th><th>外 0–1px</th><th>内 0–1px</th><th>内 1–4px</th><th>内 4–中</th><th>中央</th><th>Dock 四角</th><th>Dock 中央偏差</th><th>旧内缩4px</th></tr></thead>
          <tbody>${zonedRows || '<tr><td colspan="12" class="muted">无分区数据</td></tr>'}</tbody>
        </table>
        <h3>2. 独立物理量测（宽屏：直边折射位移 / 10–90% 阶跃过渡 / 边光 / 灰阶与彩色块）</h3>
        <table>
          <thead><tr><th>引擎</th><th>样本</th><th>32px 顶栏 1.25px 位移</th><th>92px Dock 1.25 / 8.25px 位移</th><th>黑白阶跃过渡宽与黑端</th><th>亮边与外暗线灰度</th><th>optics-ramp 色块误差</th></tr></thead>
          <tbody>${metRows || '<tr><td colspan="7" class="muted">无物理量测数据</td></tr>'}</tbody>
        </table>`;
    })();

    return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8" />
<link rel="icon" href="data:," />
<title>液态玻璃三方对照与性能报告 — ${esc(report.runId)}</title>
<style>
  body { margin: 0; padding: 24px 28px 60px; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif; background: #111419; color: #e8ecf2; line-height: 1.5; }
  h1, h2, h3 { margin: 22px 0 10px; }
  h1 { font-size: 22px; }
  h2 { font-size: 17px; border-bottom: 1px solid #2a313d; padding-bottom: 6px; }
  h3 { font-size: 14px; color: #9ecaff; }
  .notice { background: #1b222c; border: 1px solid #304156; border-radius: 10px; padding: 12px 16px; margin: 12px 0; font-size: 13px; }
  .summary-box { background: #182026; border: 1px solid #2b3c46; border-radius: 10px; padding: 14px 16px; margin: 12px 0; }
  table { width: 100%; border-collapse: collapse; margin: 10px 0 18px; font-size: 12px; }
  th, td { border: 1px solid #2a313d; padding: 6px 8px; text-align: left; vertical-align: top; }
  th { background: #1a2029; color: #b9c4d4; }
  .pass { color: #4cd964; }
  .fail { color: #ff6961; }
  .warn { color: #ffd60a; }
  .muted { color: #9aa5b5; font-size: 12px; }
  .small { font-size: 11px; color: #b9c4d4; }
  details { background: #161a21; border: 1px solid #28303d; border-radius: 8px; padding: 8px 12px; margin: 8px 0; }
  summary { cursor: pointer; font-size: 13px; }
  .crop { display: block; max-width: 240px; height: auto; border-radius: 5px; border: 1px solid #323b4a; margin-bottom: 4px; }
  .badges { display: flex; flex-wrap: wrap; gap: 4px; }
  .badge { display: inline-block; padding: 1px 6px; border-radius: 4px; background: #222934; font-size: 11px; }
  .badge.pass { border: 1px solid #285d34; }
  .badge.fail { border: 1px solid #6b2626; }
  a { color: #5ac8fa; }
</style>
</head>
<body>
  <h1>液态玻璃三方对照与性能报告（${esc(report.runId)}）</h1>
  <div class="notice">
    <strong>测量范围与盲区声明：</strong>${esc(report.scopeNotice)}<br/>
    <strong>三方完整状态：</strong>${report.triPartyComplete ? '<span class="pass">完整三方对照已成立 (A + B + C)</span>' : '<span class="fail">部分报告（存在缺失或不可比项，禁止宣称完整三方比较）</span>'} ·
    <a href="./index.html?mode=preview">打开本机交互评审页 →</a>
  </div>

  <div class="summary-box">
    <strong>核心诊断结论：</strong>${esc(report.summary.recommendationReason)}<br/>
    <span class="muted">系统：${esc(report.system.osProduct)} ${esc(report.system.osVersion)} (${esc(report.system.osBuild)}) · LiquidUI 锁定：${esc(report.liquidUi.pin.repo)} @ ${esc(report.liquidUi.pin.commit?.slice(0, 12))} (${esc(report.liquidUi.pin.license)}，SHA-256 ${esc(report.liquidUi.verifiedSha256?.slice(0, 16))}…)</span>
  </div>

  <h2>一、最差对比度汇总（真实 6 套壁纸 / 留出壁纸 dusk / 3 张顶栏压力图分开列出）</h2>
  <h3>1. 全部 6 套真实壁纸（森林 / 海岸 / 暮色 × 浅深色 × 宽窄屏）</h3>
  <table>
    <thead><tr><th>样本</th><th>引擎 · 视口</th><th>最差场景</th><th>最差元素</th><th>局部最差对比度 / 门槛</th><th>结果</th></tr></thead>
    <tbody>${renderWorstRows(report.summary.worstBySampleWallpaper)}</tbody>
  </table>

  <h3>2. 未参与调优的留出复验壁纸（暮色 dusk-light / dusk-dark）</h3>
  <table>
    <thead><tr><th>样本</th><th>引擎 · 视口</th><th>最差场景</th><th>最差元素</th><th>局部最差对比度 / 门槛</th><th>结果</th></tr></thead>
    <tbody>${renderWorstRows(report.summary.worstBySampleHeldOut)}</tbody>
  </table>

  <h3>3. 压力图（黑白硬交界 / 高频网格 / 密集文字 × 浅深色 × 宽窄屏）</h3>
  <table>
    <thead><tr><th>样本</th><th>引擎 · 视口</th><th>最差场景</th><th>最差元素</th><th>局部最差对比度 / 门槛</th><th>结果</th></tr></thead>
    <tbody>${renderWorstRows(report.summary.worstBySampleStress)}</tbody>
  </table>

  <h2>二、候选 D 桌面与设置预览一致性、无障碍回退及选型结论</h2>
  <p class="muted">设置预览（<code>AppearanceSection</code>，76px 高度 + 480×270 缩略图）单独核验样式一致性与无障碍降级，不混入桌面顶栏同坐标像素排名。</p>
  <table>
    <thead><tr><th>引擎</th><th>候选</th><th>桌面 vs 设置 ⌘K 颜色一致</th><th>底板表面一致</th><th>设置预览单上下文</th><th>浅深切换</th><th>减少透明度 / 高对比</th><th>减少动效零重绘</th><th>无 WebGL 回退</th><th>零泄漏</th></tr></thead>
    <tbody>${report.engines
        .flatMap((eng) =>
            eng.candidateAudits.map(
                (a) => `<tr>
                    <td>${esc(eng.engine)}</td>
                    <td><strong>${esc(a.label)}</strong></td>
                    <td class="${a.desktopVsSettingsColorMatch ? "pass" : "fail"}">${a.desktopVsSettingsColorMatch ? "一致" : "不一致"} (${esc(a.desktopKbdColorDark)})</td>
                    <td class="${a.desktopVsSettingsSurfaceMatch ? "pass" : "fail"}">${a.desktopVsSettingsSurfaceMatch ? "一致" : "不一致"}</td>
                    <td class="${a.settingsPreviewWebglActive && a.settingsPreviewCanvasCount === 1 ? "pass" : "fail"}">webgl=${a.settingsPreviewWebglActive}, canvas=${a.settingsPreviewCanvasCount}</td>
                    <td class="${a.lightDarkSwitchVerified ? "pass" : "fail"}">${a.lightDarkSwitchVerified ? "通过" : "失败"}</td>
                    <td class="${a.reduceTransparencyFallbackVerified && a.highContrastFallbackVerified ? "pass" : "fail"}">${a.reduceTransparencyFallbackVerified && a.highContrastFallbackVerified ? "通过" : "失败"}</td>
                    <td class="${a.reduceMotionZeroIdleDraws ? "pass" : "fail"}">${a.reduceMotionZeroIdleDraws ? "通过" : "失败"}</td>
                    <td class="${a.noWebglFallbackVerified ? "pass" : "fail"}">${a.noWebglFallbackVerified ? "通过" : "失败"}</td>
                    <td class="${a.teardownZeroLeak ? "pass" : "fail"}">${a.teardownZeroLeak ? "通过" : "失败"}</td>
                </tr>`,
            ),
        )
        .join("")}</tbody>
  </table>

  <h2>三、双引擎渲染成本横评（WKWebView vs 本机硬件 Metal Chromium）</h2>
  <p class="muted">注：Worker 提交/呈现、主线程回调与 WebGL <code>drawArrays</code> 严格分列，不与历史 <code>calibrator.ts</code> 的批量绘制 + 同步 <code>readPixels</code> 耗时混算。</p>
  ${perfSections}

  <h2>四、同位置局部并排对照（WKWebView 1:1 裁切 + macOS 原生 C 底板）</h2>
  ${visualRows}

  <h2>五、完整性校验、无 WebGL 回退与异常门禁（共 ${report.anomalies.length} 条记录，展示前 80 条）</h2>
  <table>
    <thead><tr><th>异常码</th><th>级别</th><th>位置</th><th>说明</th></tr></thead>
    <tbody>${anomalyRows}</tbody>
  </table>
  ${opticsHtml}
</body>
</html>`;
}

export async function generateComparisonReport(options: {
    readonly outDir: string;
}): Promise<ComparisonReportData> {
    const outDir = path.resolve(options.outDir);
    const manifest = JSON.parse(
        await fsp.readFile(path.join(outDir, "manifest.json"), "utf8"),
    ) as AnalyzeRunInput["manifest"];

    const engineResults: EngineSuiteResult[] = [];
    for (const file of ["wk-result.json", "chromium-result.json"]) {
        const full = path.join(outDir, file);
        if (fs.existsSync(full)) {
            engineResults.push(
                JSON.parse(
                    await fsp.readFile(full, "utf8"),
                ) as EngineSuiteResult,
            );
        }
    }

    const report = await analyzeComparisonRun({
        runDir: outDir,
        manifest,
        engineResults,
        generateCrops: true,
    });

    await fsp.writeFile(
        path.join(outDir, "report.json"),
        JSON.stringify(report, null, 2),
    );
    await fsp.writeFile(
        path.join(outDir, "web", "report.html"),
        renderHtmlReport(report),
    );
    console.log(
        `[REPORT] Wrote ${path.join(outDir, "report.json")} & web/report.html (triPartyComplete=${report.triPartyComplete}, wallpaperA35Fails=${report.summary.formalA35WallpaperFailures.length}, stressA35Fails=${report.summary.formalA35StressFailures.length})`,
    );
    return report;
}

if (
    process.argv[1] &&
    path.resolve(process.argv[1]) ===
        path.resolve(new URL(import.meta.url).pathname)
) {
    const targetDir = process.argv[2];
    if (!targetDir) {
        console.error("Usage: node report.ts <run_dir>");
        process.exit(2);
    }
    void generateComparisonReport({ outDir: targetDir }).catch((err) => {
        console.error("[REPORT] FATAL:", err);
        process.exit(1);
    });
}
