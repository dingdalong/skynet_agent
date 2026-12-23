import {
    applyLiquidGlassOpticalUniforms as applyDockGlassOpticalUniforms,
    buildLiquidGlassFragmentShader as buildDockGlassFragmentShader,
    LIQUID_GLASS_ACTIVE_PARAMS as DOCK_GLASS_ACTIVE_PARAMS,
    LIQUID_GLASS_CANVAS_PAD as DOCK_GLASS_CANVAS_PAD,
    LIQUID_GLASS_VERTEX_SHADER as DOCK_GLASS_VERTEX_SHADER,
    resolveOpticalUniformLocations,
    type LiquidGlassOpticalParams as DockGlassOpticalParams,
} from "../../packages/ui/src/liquidGlassCore";
import {
    CAL_R2_FRAGMENT_SHADER,
    CAL_R3_1A_FRAGMENT_SHADER,
    CAL_R3_1A_PAD,
    DOCK_GLASS_CALIBRATION_SEED,
    V4_FRAGMENT_SHADER,
} from "./baselines";

const post = (msg: string) => {
    try {
        (
            window as unknown as {
                webkit?: {
                    messageHandlers?: {
                        log?: { postMessage(s: string): void };
                    };
                };
            }
        ).webkit?.messageHandlers?.log?.postMessage(msg);
    } catch {
        // fallback when run outside WKWebView
    }
    console.log(msg);
};

interface PillSpec {
    id: string;
    chart: "luminance" | "geometry" | "color-text" | "validation";
    split: "train" | "val";
    x: number;
    y: number;
    w: number;
    h: number;
    r: number;
}

const REG_OUT = 0;
const REG_SHADOW = 1;
const REG_OUTER1PX = 2; // 0 <= distIn <= 0.55pt (1st physical Retina pixel inside edge!)
const REG_RIM_INNER = 3; // 0.55pt < distIn < 3.0pt
const REG_CORNER = 4; // 3.0..22.0pt in corner quadrants
const REG_BEVEL = 5; // 3.0..22.0pt along straight bevels
const REG_CORE = 6; // distIn > 22.0pt flat interior

export interface DecomposedMAE {
    inside: number;
    core: number;
    bevel: number;
    corner: number;
    rim3pt: number;
    outer1px: number;
    shadow: number;
    weighted: number;
    overall: number;
}

interface PillTarget {
    spec: PillSpec;
    pxW: number;
    pxH: number;
    pxW1x: number;
    pxH1x: number;
    canvasOriginX: number;
    canvasOriginY: number;
    canvasW: number;
    canvasH: number;
    rawCrop: Uint8Array;
    nativeCrop: Uint8Array;
    regions: Uint8Array;
    rawCrop1x: Uint8Array;
    nativeCrop1x: Uint8Array;
    regions1x: Uint8Array;
}

const PILLS: PillSpec[] = [
    // TRAINING SET (7 pills across 3 charts)
    {
        id: "tr-luma-8top",
        chart: "luminance",
        split: "train",
        x: 336,
        y: 150,
        w: 608,
        h: 92,
        r: 28,
    },
    {
        id: "tr-luma-3mid",
        chart: "luminance",
        split: "train",
        x: 516,
        y: 360,
        w: 248,
        h: 92,
        r: 28,
    },
    {
        id: "tr-luma-8bot",
        chart: "luminance",
        split: "train",
        x: 336,
        y: 580,
        w: 608,
        h: 92,
        r: 28,
    },
    {
        id: "tr-geom-8top",
        chart: "geometry",
        split: "train",
        x: 336,
        y: 150,
        w: 608,
        h: 92,
        r: 28,
    },
    {
        id: "tr-geom-3mid",
        chart: "geometry",
        split: "train",
        x: 516,
        y: 360,
        w: 248,
        h: 92,
        r: 28,
    },
    {
        id: "tr-geom-8bot",
        chart: "geometry",
        split: "train",
        x: 336,
        y: 580,
        w: 608,
        h: 92,
        r: 28,
    },
    {
        id: "tr-col-8top",
        chart: "color-text",
        split: "train",
        x: 336,
        y: 150,
        w: 608,
        h: 92,
        r: 28,
    },

    // STRICTLY HELD-OUT VALIDATION SET (8 unseen pills)
    {
        id: "va-val-5top",
        chart: "validation",
        split: "val",
        x: 444,
        y: 150,
        w: 392,
        h: 92,
        r: 28,
    },
    {
        id: "va-val-1mid",
        chart: "validation",
        split: "val",
        x: 240,
        y: 360,
        w: 100,
        h: 92,
        r: 28,
    },
    {
        id: "va-val-3mid",
        chart: "validation",
        split: "val",
        x: 580,
        y: 360,
        w: 248,
        h: 92,
        r: 28,
    },
    {
        id: "va-val-5bot",
        chart: "validation",
        split: "val",
        x: 444,
        y: 580,
        w: 392,
        h: 92,
        r: 28,
    },
    {
        id: "va-col-1mid",
        chart: "color-text",
        split: "val",
        x: 240,
        y: 360,
        w: 100,
        h: 92,
        r: 28,
    },
    {
        id: "va-col-3mid",
        chart: "color-text",
        split: "val",
        x: 516,
        y: 360,
        w: 248,
        h: 92,
        r: 28,
    },
    {
        id: "va-col-8bot",
        chart: "color-text",
        split: "val",
        x: 336,
        y: 580,
        w: 608,
        h: 92,
        r: 28,
    },
    {
        id: "va-geom-1mid",
        chart: "geometry",
        split: "val",
        x: 240,
        y: 360,
        w: 100,
        h: 92,
        r: 28,
    },
];

const EVAL_DPR = 2;
const EVAL_PAD = CAL_R3_1A_PAD; // 28pt evaluation window covers both 28pt historical baselines and 2pt S1
const S1_PAD = DOCK_GLASS_CANVAS_PAD;

function padForMode(mode: RenderMode): number {
    return mode === "s1" ? S1_PAD : CAL_R3_1A_PAD;
}

function loadImage(url: string): Promise<HTMLImageElement> {
    return new Promise((resolve, reject) => {
        const img = new Image();
        img.onload = () => resolve(img);
        img.onerror = () => reject(new Error("Failed to load " + url));
        img.src = url;
    });
}

function extractImageData(img: HTMLImageElement): ImageData {
    const c = document.createElement("canvas");
    c.width = img.naturalWidth;
    c.height = img.naturalHeight;
    const ctx = c.getContext("2d", { willReadFrequently: true })!;
    ctx.drawImage(img, 0, 0);
    return ctx.getImageData(0, 0, c.width, c.height);
}

function cropRGBA(
    full: ImageData,
    originXPt: number,
    originYPt: number,
    wPt: number,
    hPt: number,
): Uint8Array {
    const sx = Math.round(originXPt * EVAL_DPR);
    const sy = Math.round(originYPt * EVAL_DPR);
    const cw = Math.round(wPt * EVAL_DPR);
    const ch = Math.round(hPt * EVAL_DPR);
    const out = new Uint8Array(cw * ch * 4);
    const src = full.data;
    const fullW = full.width;
    for (let y = 0; y < ch; y++) {
        const srcRow = ((sy + y) * fullW + sx) * 4;
        const dstRow = y * cw * 4;
        out.set(src.subarray(srcRow, srcRow + cw * 4), dstRow);
    }
    return out;
}

// Exact circular rounded-rect SDF (p = 2.0, matching macOS 27 NSGlassEffectView)
function sdRoundedBoxJS(
    px: number,
    py: number,
    hx: number,
    hy: number,
    r: number,
): number {
    const cr = Math.min(r, Math.min(hx, hy));
    const ix = Math.max(hx - cr, 0);
    const iy = Math.max(hy - cr, 0);
    const qx = Math.abs(px) - ix;
    const qy = Math.abs(py) - iy;
    const ox = Math.max(qx, 0);
    const oy = Math.max(qy, 0);
    return Math.hypot(ox, oy) + Math.min(Math.max(qx, qy), 0) - cr;
}

function classifyPixel(
    px: number,
    py: number,
    hx: number,
    hy: number,
    r: number,
): number {
    const d = sdRoundedBoxJS(px, py, hx, hy, r);
    if (d > 0.05) {
        return d <= 18.0 ? REG_SHADOW : REG_OUT;
    }
    const distIn = Math.max(0, -d);
    const inCornerQuad = Math.abs(px) > hx - r && Math.abs(py) > hy - r;
    if (distIn <= 0.55) return REG_OUTER1PX;
    if (distIn < 3.0) return REG_RIM_INNER;
    if (distIn <= 22.0) return inCornerQuad ? REG_CORNER : REG_BEVEL;
    return REG_CORE;
}

function buildPillTarget(
    spec: PillSpec,
    rawImg: ImageData,
    nativeImg: ImageData,
): PillTarget {
    const canvasOriginX = spec.x - EVAL_PAD;
    const canvasOriginY = spec.y - EVAL_PAD;
    const canvasW = spec.w + EVAL_PAD * 2;
    const canvasH = spec.h + EVAL_PAD * 2;
    const pxW = Math.round(canvasW * EVAL_DPR);
    const pxH = Math.round(canvasH * EVAL_DPR);
    const rawCrop = cropRGBA(
        rawImg,
        canvasOriginX,
        canvasOriginY,
        canvasW,
        canvasH,
    );
    const nativeCrop = cropRGBA(
        nativeImg,
        canvasOriginX,
        canvasOriginY,
        canvasW,
        canvasH,
    );
    const regions = new Uint8Array(pxW * pxH);

    const cx = spec.w * 0.5 + EVAL_PAD;
    const cy = spec.h * 0.5 + EVAL_PAD;
    const hx = spec.w * 0.5;
    const hy = spec.h * 0.5;

    for (let y = 0; y < pxH; y++) {
        const py = (y + 0.5) / EVAL_DPR - cy;
        for (let x = 0; x < pxW; x++) {
            const px = (x + 0.5) / EVAL_DPR - cx;
            regions[y * pxW + x] = classifyPixel(px, py, hx, hy, spec.r);
        }
    }

    const pxW1x = Math.round(canvasW);
    const pxH1x = Math.round(canvasH);
    const rawCrop1x = new Uint8Array(pxW1x * pxH1x * 4);
    const nativeCrop1x = new Uint8Array(pxW1x * pxH1x * 4);
    const regions1x = new Uint8Array(pxW1x * pxH1x);
    for (let y = 0; y < pxH1x; y++) {
        const py = y + 0.5 - cy;
        for (let x = 0; x < pxW1x; x++) {
            const px = x + 0.5 - cx;
            regions1x[y * pxW1x + x] = classifyPixel(px, py, hx, hy, spec.r);
            const o1 = (y * pxW1x + x) * 4;
            const i00 = (y * 2 * pxW + x * 2) * 4;
            const i10 = i00 + 4;
            const i01 = ((y * 2 + 1) * pxW + x * 2) * 4;
            const i11 = i01 + 4;
            for (let ch = 0; ch < 3; ch++) {
                rawCrop1x[o1 + ch] =
                    (rawCrop[i00 + ch] +
                        rawCrop[i10 + ch] +
                        rawCrop[i01 + ch] +
                        rawCrop[i11 + ch] +
                        2) >>
                    2;
                nativeCrop1x[o1 + ch] =
                    (nativeCrop[i00 + ch] +
                        nativeCrop[i10 + ch] +
                        nativeCrop[i01 + ch] +
                        nativeCrop[i11 + ch] +
                        2) >>
                    2;
            }
            rawCrop1x[o1 + 3] = 255;
            nativeCrop1x[o1 + 3] = 255;
        }
    }
    return {
        spec,
        pxW,
        pxH,
        pxW1x,
        pxH1x,
        canvasOriginX,
        canvasOriginY,
        canvasW,
        canvasH,
        rawCrop,
        nativeCrop,
        regions,
        rawCrop1x,
        nativeCrop1x,
        regions1x,
    };
}

type RenderMode = "s1" | "calr3-1a" | "r2" | "v4-light" | "v4-dark";

class CalibratorGL {
    canvas: HTMLCanvasElement;
    gl: WebGLRenderingContext;
    progS1: WebGLProgram;
    progCalR3Historical: WebGLProgram;
    progR2: WebGLProgram;
    progV4: WebGLProgram;
    optLocs: ReturnType<typeof resolveOpticalUniformLocations>;
    baseLocs: Map<WebGLProgram, Record<string, WebGLUniformLocation | null>> =
        new Map();
    textures: Record<string, { tex: WebGLTexture; w: number; h: number }> = {};
    readBuf = new Uint8Array(1400 * 320 * 4);

    constructor() {
        this.canvas = document.createElement("canvas");
        this.canvas.width = 1360;
        this.canvas.height = 320;
        const gl = this.canvas.getContext("webgl", {
            alpha: true,
            antialias: false,
            premultipliedAlpha: true,
            preserveDrawingBuffer: true,
        })!;
        this.gl = gl;
        this.canvas.addEventListener("webglcontextlost", () =>
            post("FATAL: WebGL context lost during calibration"),
        );

        const compile = (type: number, src: string) => {
            const s = gl.createShader(type)!;
            gl.shaderSource(s, src);
            gl.compileShader(s);
            if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
                throw new Error("Shader error: " + gl.getShaderInfoLog(s));
            }
            return s;
        };
        const link = (fs: string) => {
            const p = gl.createProgram()!;
            gl.attachShader(
                p,
                compile(gl.VERTEX_SHADER, DOCK_GLASS_VERTEX_SHADER),
            );
            gl.attachShader(p, compile(gl.FRAGMENT_SHADER, fs));
            gl.linkProgram(p);
            if (!gl.getProgramParameter(p, gl.LINK_STATUS)) {
                throw new Error("Link error: " + gl.getProgramInfoLog(p));
            }
            return p;
        };
        this.progS1 = link(
            buildDockGlassFragmentShader(DOCK_GLASS_ACTIVE_PARAMS, "uniforms"),
        );
        this.progCalR3Historical = link(CAL_R3_1A_FRAGMENT_SHADER);
        this.progR2 = link(CAL_R2_FRAGMENT_SHADER);
        this.progV4 = link(V4_FRAGMENT_SHADER);
        this.optLocs = resolveOpticalUniformLocations(gl, this.progS1);

        const buf = gl.createBuffer()!;
        gl.bindBuffer(gl.ARRAY_BUFFER, buf);
        gl.bufferData(
            gl.ARRAY_BUFFER,
            new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]),
            gl.STATIC_DRAW,
        );
        for (const p of [
            this.progS1,
            this.progCalR3Historical,
            this.progR2,
            this.progV4,
        ]) {
            gl.useProgram(p);
            const loc = gl.getAttribLocation(p, "a_pos");
            gl.enableVertexAttribArray(loc);
            gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
            this.baseLocs.set(p, {
                u_tex: gl.getUniformLocation(p, "u_tex"),
                u_viewport: gl.getUniformLocation(p, "u_viewport"),
                u_texSize: gl.getUniformLocation(p, "u_texSize"),
                u_pillRect: gl.getUniformLocation(p, "u_pillRect"),
                u_canvasOrigin: gl.getUniformLocation(p, "u_canvasOrigin"),
                u_canvasSize: gl.getUniformLocation(p, "u_canvasSize"),
                u_radius: gl.getUniformLocation(p, "u_radius"),
                u_dpr: gl.getUniformLocation(p, "u_dpr"),
                u_dark: gl.getUniformLocation(p, "u_dark"),
            });
        }
        gl.enable(gl.SCISSOR_TEST);
    }

    uploadTexture(name: string, img: HTMLImageElement) {
        const gl = this.gl;
        const tex = gl.createTexture()!;
        gl.bindTexture(gl.TEXTURE_2D, tex);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.texImage2D(
            gl.TEXTURE_2D,
            0,
            gl.RGBA,
            gl.RGBA,
            gl.UNSIGNED_BYTE,
            img,
        );
        this.textures[name] = {
            tex,
            w: img.naturalWidth,
            h: img.naturalHeight,
        };
    }

    renderRect(
        chart: string,
        pillX: number,
        pillY: number,
        pillW: number,
        pillH: number,
        radius: number,
        mode: RenderMode,
        params?: DockGlassOpticalParams,
        dpr = 2,
        fixedCanvasOrigin?: [number, number],
    ): { buf: Uint8Array; pxW: number; pxH: number; pad: number } {
        const gl = this.gl;
        const pad = padForMode(mode);
        const cOrigX = fixedCanvasOrigin ? fixedCanvasOrigin[0] : pillX - pad;
        const cOrigY = fixedCanvasOrigin ? fixedCanvasOrigin[1] : pillY - pad;
        const cW = pillW + pad * 2;
        const cH = pillH + pad * 2;
        const pxW = Math.round(cW * dpr);
        const pxH = Math.round(cH * dpr);

        const prog =
            mode === "s1"
                ? this.progS1
                : mode === "calr3-1a"
                  ? this.progCalR3Historical
                  : mode === "r2"
                    ? this.progR2
                    : this.progV4;
        const locs = this.baseLocs.get(prog)!;
        gl.useProgram(prog);
        const texEntry = this.textures[chart];
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, texEntry.tex);

        gl.viewport(0, 0, pxW, pxH);
        gl.scissor(0, 0, pxW, pxH);
        gl.clearColor(0, 0, 0, 0);
        gl.clear(gl.COLOR_BUFFER_BIT);

        gl.uniform1i(locs.u_tex, 0);
        gl.uniform2f(locs.u_viewport, 1280, 800);
        gl.uniform2f(locs.u_texSize, texEntry.w, texEntry.h);
        gl.uniform4f(locs.u_pillRect, pillX, pillY, pillW, pillH);
        gl.uniform2f(locs.u_canvasOrigin, cOrigX, cOrigY);
        gl.uniform2f(locs.u_canvasSize, cW, cH);
        gl.uniform1f(locs.u_radius, radius);
        if (locs.u_dpr) gl.uniform1f(locs.u_dpr, dpr);

        if (mode === "s1" && params) {
            applyDockGlassOpticalUniforms(gl, this.optLocs, params);
        } else if (locs.u_dark) {
            gl.uniform1f(locs.u_dark, mode === "v4-dark" ? 1.0 : 0.0);
        }
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);

        const needed = pxW * pxH * 4;
        if (this.readBuf.length < needed) this.readBuf = new Uint8Array(needed);
        const view = this.readBuf.subarray(0, needed);
        gl.readPixels(0, 0, pxW, pxH, gl.RGBA, gl.UNSIGNED_BYTE, view);
        return { buf: view, pxW, pxH, pad };
    }

    evaluatePill(
        target: PillTarget,
        mode: RenderMode,
        params?: DockGlassOpticalParams,
        halfRes = false,
        xStride = 1,
    ): DecomposedMAE {
        const dpr = halfRes ? 1 : 2;
        const {
            buf: glBuf,
            pxW: glPxW,
            pxH: glPxH,
            pad,
        } = this.renderRect(
            target.spec.chart,
            target.spec.x,
            target.spec.y,
            target.spec.w,
            target.spec.h,
            target.spec.r,
            mode,
            params,
            dpr,
        );
        const tPxW = halfRes ? target.pxW1x : target.pxW;
        const tPxH = halfRes ? target.pxH1x : target.pxH;
        const rawCrop = halfRes ? target.rawCrop1x : target.rawCrop;
        const nativeCrop = halfRes ? target.nativeCrop1x : target.nativeCrop;
        const regions = halfRes ? target.regions1x : target.regions;
        const padDeltaPx = Math.round((EVAL_PAD - pad) * dpr);
        const sums = new Float64Array(7);
        const cnts = new Int32Array(7);

        for (let y = 0; y < tPxH; y++) {
            const topRow = y * tPxW * 4;
            const regRow = y * tPxW;
            const gy = y - padDeltaPx;
            const inGlY = gy >= 0 && gy < glPxH;
            const glRow = inGlY ? (glPxH - 1 - gy) * glPxW * 4 : -1;
            for (let x = 0; x < tPxW; x += xStride) {
                const reg = regions[regRow + x];
                if (reg === REG_OUT) continue;
                const ti = topRow + x * 4;
                const gx = x - padDeltaPx;
                let r = rawCrop[ti];
                let g = rawCrop[ti + 1];
                let b = rawCrop[ti + 2];
                if (inGlY && gx >= 0 && gx < glPxW) {
                    const gi = glRow + gx * 4;
                    const a = glBuf[gi + 3] * (1 / 255);
                    const invA = 1 - a;
                    r = glBuf[gi] + r * invA;
                    g = glBuf[gi + 1] + g * invA;
                    b = glBuf[gi + 2] + b * invA;
                }
                const err =
                    (Math.abs(r - nativeCrop[ti]) +
                        Math.abs(g - nativeCrop[ti + 1]) +
                        Math.abs(b - nativeCrop[ti + 2])) *
                    (1 / 3);
                sums[reg] += err;
                cnts[reg] += 1;
            }
        }
        const core = cnts[REG_CORE] ? sums[REG_CORE] / cnts[REG_CORE] : 0;
        const bevel = cnts[REG_BEVEL] ? sums[REG_BEVEL] / cnts[REG_BEVEL] : 0;
        const corner = cnts[REG_CORNER]
            ? sums[REG_CORNER] / cnts[REG_CORNER]
            : 0;
        const outer1px = cnts[REG_OUTER1PX]
            ? sums[REG_OUTER1PX] / cnts[REG_OUTER1PX]
            : 0;
        const rimSum = sums[REG_OUTER1PX] + sums[REG_RIM_INNER];
        const rimCnt = cnts[REG_OUTER1PX] + cnts[REG_RIM_INNER];
        const rim3pt = rimCnt ? rimSum / rimCnt : 0;
        const shadow = cnts[REG_SHADOW]
            ? sums[REG_SHADOW] / cnts[REG_SHADOW]
            : 0;
        const inSum = sums[2] + sums[3] + sums[4] + sums[5] + sums[6];
        const inCnt = cnts[2] + cnts[3] + cnts[4] + cnts[5] + cnts[6];
        const inside = inCnt ? inSum / inCnt : 0;
        const totSum = inSum + sums[REG_SHADOW];
        const totCnt = inCnt + cnts[REG_SHADOW];
        const overall = totCnt ? totSum / totCnt : 0;
        const weighted =
            core * 1.0 +
            bevel * 1.6 +
            corner * 2.0 +
            rim3pt * 2.4 +
            outer1px * 2.6 +
            shadow * 2.0;
        return {
            inside,
            core,
            bevel,
            corner,
            rim3pt,
            outer1px,
            shadow,
            weighted,
            overall,
        };
    }
}

function avgMAE(list: DecomposedMAE[]): DecomposedMAE {
    const n = list.length || 1;
    const out: DecomposedMAE = {
        inside: 0,
        core: 0,
        bevel: 0,
        corner: 0,
        rim3pt: 0,
        outer1px: 0,
        shadow: 0,
        weighted: 0,
        overall: 0,
    };
    for (const m of list) {
        out.inside += m.inside / n;
        out.core += m.core / n;
        out.bevel += m.bevel / n;
        out.corner += m.corner / n;
        out.rim3pt += m.rim3pt / n;
        out.outer1px += m.outer1px / n;
        out.shadow += m.shadow / n;
        out.weighted += m.weighted / n;
        out.overall += m.overall / n;
    }
    return out;
}

const BOUNDS: Record<keyof DockGlassOpticalParams, [number, number, number]> = {
    bevelW: [13.0, 24.0, 2.0],
    refractA: [0.0, 34.0, 4.0],
    refractExpA: [1.2, 4.5, 0.35],
    refractB: [0.0, 48.0, 5.0],
    refractExpB: [2.8, 10.5, 0.7],
    cornerRefractScale: [0.35, 1.25, 0.12],
    blurCore: [2.0, 7.5, 0.6],
    blurRimRatio: [0.15, 0.9, 0.12],
    blurGaussK: [1.5, 14.0, 1.4],
    blurTailAmt: [0.0, 0.85, 0.12],
    blurTailK: [0.4, 4.5, 0.45],
    blurTransEnd: [0.18, 0.95, 0.12],
    blurGamma: [1.0, 2.5, 0.25],
    sat: [0.85, 1.25, 0.04],
    toneLift0: [0.08, 0.22, 0.015],
    toneLiftMid: [-0.15, 0.25, 0.03],
    toneLiftHi: [-0.2, 0.3, 0.04],
    toneGain: [0.92, 1.15, 0.025],
    topSheenAmt: [0.0, 0.06, 0.01],
    rimDirExp: [1.4, 6.0, 0.5],
    rimWidth: [0.22, 2.2, 0.18],
    rimTop: [0.1, 1.1, 0.1],
    rimBot: [0.1, 1.1, 0.1],
    rimDiag: [0.0, 0.6, 0.08],
    rimLumMin: [0.4, 1.5, 0.14],
    rimLumMax: [0.5, 1.8, 0.14],
    sheenWidth: [0.8, 6.0, 0.6],
    sheenAmt: [0.0, 0.32, 0.04],
};

function optimizeGroup(
    label: string,
    params: DockGlassOpticalParams,
    keys: (keyof DockGlassOpticalParams)[],
    lossFn: (p: DockGlassOpticalParams) => number,
    rounds: number,
): number {
    let bestLoss = lossFn(params);
    const steps: Record<string, number> = {};
    for (const k of keys) steps[k] = BOUNDS[k][2];
    let evals = 1;

    for (let round = 0; round < rounds; round++) {
        let improved = false;
        for (const k of keys) {
            const [lo, hi] = BOUNDS[k];
            const cur = params[k];
            const st = steps[k];
            let bestVal = cur;
            for (const dir of [-1, 1]) {
                const cand = Math.max(lo, Math.min(hi, cur + dir * st));
                if (Math.abs(cand - cur) < 1e-6) continue;
                params[k] = cand;
                const l = lossFn(params);
                evals++;
                if (l < bestLoss - 1e-4) {
                    bestLoss = l;
                    bestVal = cand;
                    improved = true;
                }
            }
            params[k] = bestVal;
        }
        const scale = improved ? 0.76 : 0.5;
        for (const k of keys) steps[k] *= scale;
        post(
            `[OPT] ${label} r${round + 1}/${rounds}: loss=${bestLoss.toFixed(3)} (evals=${evals})`,
        );
    }
    post(
        `[OPT] ${label} DONE: loss=${bestLoss.toFixed(3)} (${evals} GPU evals)`,
    );
    return bestLoss;
}

// Measure true sub-pixel motion stability against fixed physical Retina pixel grid (0.0..1.0pt in 0.1pt steps)
function measureSubpixelStability(
    glCal: CalibratorGL,
    rawLum: ImageData,
    mode: "r2" | "calr3-1a" | "s1",
    params?: DockGlassOpticalParams,
) {
    // 236x92 (production wide 3-slot) over uniform #808080 mid-gray band (x=522..758, y=150..242)
    // Fixed integer canvas origin ensures the pill edge moves genuinely sub-pixel across physical Retina rows!
    const pillX = 522;
    const baseY = 150;
    const pillW = 236;
    const pillH = 92;
    const pad = padForMode(mode);
    const fixedOrigin: [number, number] = [pillX - pad, baseY - pad];
    const rimEnergies: number[] = [];
    const peakBrights: number[] = [];
    for (let step = 0; step <= 10; step++) {
        const y = baseY + step * 0.1;
        const { buf, pxW, pxH } = glCal.renderRect(
            "luminance",
            pillX,
            y,
            pillW,
            pillH,
            28,
            mode,
            params,
            2,
            fixedOrigin,
        );
        const cxPx = Math.floor(pxW * 0.5);
        const topStartPx = Math.max(0, Math.floor((pad - 2) * 2));
        const topEndPx = Math.min(pxH - 1, Math.floor((pad + 7) * 2));
        let energy = 0;
        let peak = 0;
        for (let py = topStartPx; py <= topEndPx; py++) {
            const glRow = (pxH - 1 - py) * pxW * 4;
            const gi = glRow + cxPx * 4;
            const a = buf[gi + 3] / 255;
            const rawY = Math.round(fixedOrigin[1] * 2 + py);
            const rawX = Math.round(fixedOrigin[0] * 2 + cxPx);
            const bg = rawLum.data[(rawY * rawLum.width + rawX) * 4];
            const lum = buf[gi] + bg * (1 - a);
            if (lum > peak) peak = lum;
            // Integrate excess luminance above baseline glass interior (~155)
            if (lum > 156) energy += lum - 156;
        }
        rimEnergies.push(Number(energy.toFixed(2)));
        peakBrights.push(Number(peak.toFixed(1)));
    }
    const minE = Math.min(...rimEnergies);
    const maxE = Math.max(...rimEnergies);
    const meanE = rimEnergies.reduce((a, b) => a + b, 0) / rimEnergies.length;
    let maxStepDelta = 0;
    for (let i = 1; i < rimEnergies.length; i++) {
        maxStepDelta = Math.max(
            maxStepDelta,
            Math.abs(rimEnergies[i] - rimEnergies[i - 1]),
        );
    }
    return {
        rimEnergies,
        peakBrights,
        energyRipplePct: Number(
            (((maxE - minE) / Math.max(meanE, 1e-6)) * 100).toFixed(2),
        ),
        maxStepEnergyDelta: Number(maxStepDelta.toFixed(2)),
        peakMin: Math.min(...peakBrights),
        peakMax: Math.max(...peakBrights),
    };
}

async function main() {
    post(
        "[CAL-S1] Loading sRGB charts & normalized macOS 27 native captures (evaluating v4, Cal-R2, 1A Historical Cal-R3, and Production S1)...",
    );
    const chartNames: (
        "luminance" | "geometry" | "color-text" | "validation"
    )[] = ["luminance", "geometry", "color-text", "validation"];
    const rawImgs: Record<string, HTMLImageElement> = {};
    const rawData: Record<string, ImageData> = {};
    const natData: Record<string, ImageData> = {};

    for (const c of chartNames) {
        rawImgs[c] = await loadImage(`chart-${c}.png`);
        rawData[c] = extractImageData(rawImgs[c]);
        const natImg = await loadImage(`srgb-native-${c}-light.png`);
        natData[c] = extractImageData(natImg);
    }

    const targets = PILLS.map((spec) =>
        buildPillTarget(spec, rawData[spec.chart], natData[spec.chart]),
    );
    const byId = Object.fromEntries(targets.map((t) => [t.spec.id, t]));
    const trainTargets = targets.filter((t) => t.spec.split === "train");
    const valTargets = targets.filter((t) => t.spec.split === "val");

    const glCal = new CalibratorGL();
    for (const c of chartNames) glCal.uploadTexture(c, rawImgs[c]);

    // 1. Evaluate Baselines (v4-light, v4-dark, Cal-R2) at full 2x Retina
    const v4LightTrain = avgMAE(
        trainTargets.map((t) =>
            glCal.evaluatePill(t, "v4-light", undefined, false, 1),
        ),
    );
    const v4DarkTrain = avgMAE(
        trainTargets.map((t) =>
            glCal.evaluatePill(t, "v4-dark", undefined, false, 1),
        ),
    );
    const calR2Train = avgMAE(
        trainTargets.map((t) =>
            glCal.evaluatePill(t, "r2", undefined, false, 1),
        ),
    );
    const v4LightVal = avgMAE(
        valTargets.map((t) =>
            glCal.evaluatePill(t, "v4-light", undefined, false, 1),
        ),
    );
    const v4DarkVal = avgMAE(
        valTargets.map((t) =>
            glCal.evaluatePill(t, "v4-dark", undefined, false, 1),
        ),
    );
    const calR2Val = avgMAE(
        valTargets.map((t) => glCal.evaluatePill(t, "r2", undefined, false, 1)),
    );
    const calR3HistoricalTrain = avgMAE(
        trainTargets.map((t) =>
            glCal.evaluatePill(t, "calr3-1a", undefined, false, 1),
        ),
    );
    const calR3HistoricalVal = avgMAE(
        valTargets.map((t) =>
            glCal.evaluatePill(t, "calr3-1a", undefined, false, 1),
        ),
    );
    post(`[BASE] Cal-R2 TRAIN:           ${JSON.stringify(calR2Train)}`);
    post(`[BASE] Cal-R2 VAL:             ${JSON.stringify(calR2Val)}`);
    post(
        `[BASE] Cal-R3 (1A Hist) TRAIN: ${JSON.stringify(calR3HistoricalTrain)}`,
    );
    post(
        `[BASE] Cal-R3 (1A Hist) VAL:   ${JSON.stringify(calR3HistoricalVal)}`,
    );

    // 2. 5-Stage S1 Optimization (Stages 1-3 at 1x, Stages 4-5 at FULL 2x Retina!)
    const params: DockGlassOpticalParams = { ...DOCK_GLASS_CALIBRATION_SEED };
    const tStart = performance.now();

    // Stage 1: Tone & Color (core)
    const tonePills = [
        byId["tr-luma-8top"],
        byId["tr-luma-8bot"],
        byId["tr-col-8top"],
    ];
    optimizeGroup(
        "Stage 1 · Tone & Color (1x)",
        params,
        [
            "toneLift0",
            "toneLiftMid",
            "toneLiftHi",
            "toneGain",
            "sat",
            "topSheenAmt",
        ],
        (p) => {
            const r = tonePills.map((t) =>
                glCal.evaluatePill(t, "s1", p, true, 1),
            );
            return (r[0].core + r[1].core + r[2].core) / 3;
        },
        6,
    );

    // Stage 2: Two-Component 25-Tap Blur Kernel & Gamma (includes #808/#000 split on tr-luma-8top AND #FFF/#000 on tr-luma-3mid!)
    const blurPills = [
        byId["tr-luma-8top"],
        byId["tr-luma-3mid"],
        byId["tr-luma-8bot"],
        byId["tr-geom-8top"],
    ];
    optimizeGroup(
        "Stage 2 · Two-Component 25-Tap Blur (1x)",
        params,
        [
            "blurCore",
            "blurGaussK",
            "blurTailAmt",
            "blurTailK",
            "blurGamma",
            "blurRimRatio",
            "blurTransEnd",
        ],
        (p) => {
            const r = blurPills.map((t) =>
                glCal.evaluatePill(t, "s1", p, true, 1),
            );
            return (
                (r[0].core * 1.4 + r[1].core * 1.4 + r[2].core + r[3].core) /
                    4.8 +
                0.25 * r[3].bevel
            );
        },
        7,
    );

    // Stage 3: Crisp 2D Bevel & Corner Refraction (blurRimRatio strictly <= 0.90 to prevent mush cheating)
    const refrPills = [
        byId["tr-geom-8top"],
        byId["tr-geom-3mid"],
        byId["tr-geom-8bot"],
    ];
    optimizeGroup(
        "Stage 3 · Crisp 2D Refraction & Corners (1x)",
        params,
        [
            "bevelW",
            "refractA",
            "refractExpA",
            "refractB",
            "refractExpB",
            "cornerRefractScale",
            "blurRimRatio",
            "blurTransEnd",
        ],
        (p) => {
            const r = refrPills.map((t) =>
                glCal.evaluatePill(t, "s1", p, true, 1),
            );
            return (
                (r[0].bevel + r[1].bevel + r[2].bevel) / 3 +
                (1.2 * (r[0].corner + r[1].corner + r[2].corner)) / 3
            );
        },
        7,
    );

    // Stage 4: FULL 2x RETINA Rim Peak (1st Physical Pixel), 5-Pixel Decay, Sheen & Shadow!
    const rimPills = [
        byId["tr-luma-8top"],
        byId["tr-luma-3mid"],
        byId["tr-luma-8bot"],
        byId["tr-col-8top"],
    ];
    optimizeGroup(
        "Stage 4 · 2x Retina 1px Rim Peak & Decay",
        params,
        [
            "rimDirExp",
            "rimWidth",
            "rimTop",
            "rimBot",
            "rimDiag",
            "rimLumMin",
            "rimLumMax",
            "sheenWidth",
            "sheenAmt",
        ],
        (p) => {
            const avg = avgMAE(
                rimPills.map((t) => glCal.evaluatePill(t, "s1", p, false, 2)),
            );
            return (
                3.0 * avg.outer1px +
                2.4 * avg.rim3pt +
                1.4 * avg.corner +
                2.0 * avg.shadow +
                0.5 * avg.bevel
            );
        },
        5,
    );

    // Stage 5: FULL 2x RETINA Joint Balanced Polish across all 7 training pills
    optimizeGroup(
        "Stage 5 · 2x Retina Joint Polish",
        params,
        [
            "toneLift0",
            "toneLiftMid",
            "toneLiftHi",
            "toneGain",
            "sat",
            "blurCore",
            "blurRimRatio",
            "blurGaussK",
            "blurTailAmt",
            "blurTailK",
            "blurGamma",
            "blurTransEnd",
            "bevelW",
            "refractA",
            "refractExpA",
            "refractB",
            "refractExpB",
            "cornerRefractScale",
            "rimDirExp",
            "rimWidth",
            "rimTop",
            "rimBot",
            "rimDiag",
            "rimLumMin",
            "rimLumMax",
            "sheenWidth",
            "sheenAmt",
        ],
        (p) =>
            avgMAE(
                trainTargets.map((t) =>
                    glCal.evaluatePill(t, "s1", p, false, 2),
                ),
            ).weighted,
        2,
    );

    const optMs = Math.round(performance.now() - tStart);
    post(`[OPT] Finished S1 5-stage calibration in ${optMs}ms`);

    // 3. Full 2x Retina (xStride=1, yStride=1) Final Evaluation on Train & Held-Out Validation
    const s1TrainPerPill = Object.fromEntries(
        trainTargets.map((t) => [
            t.spec.id,
            glCal.evaluatePill(t, "s1", params, false, 1),
        ]),
    );
    const s1ValPerPill = Object.fromEntries(
        valTargets.map((t) => [
            t.spec.id,
            glCal.evaluatePill(t, "s1", params, false, 1),
        ]),
    );
    const s1Train = avgMAE(Object.values(s1TrainPerPill));
    const s1Val = avgMAE(Object.values(s1ValPerPill));
    const s1FrozenVal = avgMAE(
        valTargets.map((t) =>
            glCal.evaluatePill(t, "s1", DOCK_GLASS_ACTIVE_PARAMS, false, 1),
        ),
    );
    post(`[FINAL] S1 (Re-fit) TRAIN:     ${JSON.stringify(s1Train)}`);
    post(`[FINAL] S1 (Re-fit) VAL:       ${JSON.stringify(s1Val)}`);
    post(`[FINAL] S1 (Prod Frozen) VAL:  ${JSON.stringify(s1FrozenVal)}`);

    // 4. Slow Sub-Pixel Motion Continuity Check (0.0..1.0pt in 0.1pt steps)
    const subpixel = {
        calR2: measureSubpixelStability(glCal, rawData["luminance"], "r2"),
        calR3Historical: measureSubpixelStability(
            glCal,
            rawData["luminance"],
            "calr3-1a",
        ),
        s1: measureSubpixelStability(
            glCal,
            rawData["luminance"],
            "s1",
            DOCK_GLASS_ACTIVE_PARAMS,
        ),
    };
    post(
        `[SUBPX] R2=${subpixel.calR2.energyRipplePct}% | Cal-R3(1A)=${subpixel.calR3Historical.energyRipplePct}% | S1(Prod)=${subpixel.s1.energyRipplePct}%`,
    );

    // 5. Real 2x Retina GPU Perf Benchmark at exact PRODUCTION wide Dock sizes (92 / 236 / 596 pt)
    const perf: Record<string, Record<string, number>> = {
        v4: {},
        calR2: {},
        calR3Historical: {},
        s1: {},
    };
    const prodSizes = [
        ["slot1_92pt", 92],
        ["slot3_236pt", 236],
        ["slot8_596pt", 596],
    ] as const;
    for (const [label, w] of prodSizes) {
        for (const [tag, mode] of [
            ["v4", "v4-light"],
            ["calR2", "r2"],
            ["calR3Historical", "calr3-1a"],
            ["s1", "s1"],
        ] as const) {
            const pArg = mode === "s1" ? DOCK_GLASS_ACTIVE_PARAMS : undefined;
            for (let i = 0; i < 3; i++) {
                glCal.renderRect(
                    "geometry",
                    342,
                    150,
                    w,
                    92,
                    28,
                    mode,
                    pArg,
                    2,
                );
            }
            const trials: number[] = [];
            for (let tr = 0; tr < 3; tr++) {
                const t0 = performance.now();
                const gl = glCal.gl;
                for (let i = 0; i < 40; i++) {
                    gl.clear(gl.COLOR_BUFFER_BIT);
                    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
                }
                const px = new Uint8Array(4);
                gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, px);
                trials.push((performance.now() - t0) / 40);
            }
            trials.sort((a, b) => a - b);
            perf[tag][label] = Number(trials[1].toFixed(3));
        }
        post(
            `[PERF] ${label}: v4=${perf.v4[label]}ms r2=${perf.calR2[label]}ms calR3(1A)=${perf.calR3Historical[label]}ms s1=${perf.s1[label]}ms`,
        );
    }

    const report = {
        model: "S1 (Simplified Cal-R3, 25-tap, analytical normal, 2pt pad)",
        historicalBaseline:
            "Cal-R3 (Stage 1A, 25-tap, 4-tap FD normal, 28pt pad)",
        optMs,
        params,
        activeProductionParams: DOCK_GLASS_ACTIVE_PARAMS,
        metrics: {
            v4LightTrain,
            v4DarkTrain,
            calR2Train,
            calR3HistoricalTrain,
            s1Train,
            v4LightVal,
            v4DarkVal,
            calR2Val,
            calR3HistoricalVal,
            s1Val,
            s1FrozenVal,
            s1TrainPerPill,
            s1ValPerPill,
        },
        subpixel,
        perfMs: perf,
    };
    post("RESULT_JSON:" + JSON.stringify(report));
}

main().catch((e) =>
    post("FATAL: " + (e instanceof Error ? e.stack || e.message : String(e))),
);
