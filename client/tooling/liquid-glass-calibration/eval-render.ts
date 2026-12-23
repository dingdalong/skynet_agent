import {
    applyLiquidGlassOpticalUniforms as applyDockGlassOpticalUniforms,
    buildLiquidGlassFragmentShader as buildDockGlassFragmentShader,
    LIQUID_GLASS_ACTIVE_PARAMS as DOCK_GLASS_ACTIVE_PARAMS,
    LIQUID_GLASS_CANVAS_PAD as DOCK_GLASS_CANVAS_PAD,
    LIQUID_GLASS_VERTEX_SHADER as DOCK_GLASS_VERTEX_SHADER,
    resolveOpticalUniformLocations,
} from "../../packages/ui/src/liquidGlassCore";
import {
    CAL_R2_FRAGMENT_SHADER,
    CAL_R3_1A_FRAGMENT_SHADER,
    CAL_R3_1A_PAD,
    V4_FRAGMENT_SHADER,
} from "./baselines";

const post = (name: string, payload: unknown) => {
    (
        window as unknown as {
            webkit: {
                messageHandlers: Record<
                    string,
                    { postMessage(v: unknown): void }
                >;
            };
        }
    ).webkit.messageHandlers[name].postMessage(payload);
};

interface Pill {
    x: number;
    y: number;
    w: number;
    h: number;
    r: number;
    iconMode?: "wide3" | "narrow3";
}

interface LayoutSpec {
    vpW: number;
    vpH: number;
    pills: Pill[];
}

const LAYOUTS: Record<string, LayoutSpec> = {
    grid: {
        vpW: 1280,
        vpH: 800,
        pills: [
            { x: 336, y: 150, w: 608, h: 92, r: 28 },
            { x: 240, y: 360, w: 100, h: 92, r: 28 },
            { x: 516, y: 360, w: 248, h: 92, r: 28 },
            { x: 336, y: 580, w: 608, h: 92, r: 28 },
        ],
    },
    val: {
        vpW: 1280,
        vpH: 800,
        pills: [
            { x: 444, y: 150, w: 392, h: 92, r: 28 },
            { x: 240, y: 360, w: 100, h: 92, r: 28 },
            { x: 580, y: 360, w: 248, h: 92, r: 28 },
            { x: 444, y: 580, w: 392, h: 92, r: 28 },
        ],
    },
    real: {
        vpW: 1280,
        vpH: 800,
        pills: [
            { x: 336, y: 418, w: 608, h: 92, r: 28 },
            { x: 516, y: 568, w: 248, h: 92, r: 28 },
            { x: 240, y: 688, w: 100, h: 92, r: 28 },
            { x: 516, y: 688, w: 248, h: 92, r: 28, iconMode: "wide3" },
        ],
    },
    "prod-wide": {
        vpW: 1280,
        vpH: 800,
        pills: [
            { x: 342, y: 418, w: 596, h: 92, r: 28 },
            { x: 522, y: 568, w: 236, h: 92, r: 28 },
            { x: 244, y: 688, w: 92, h: 92, r: 28 },
            { x: 522, y: 688, w: 236, h: 92, r: 28, iconMode: "wide3" },
        ],
    },
    "prod-narrow": {
        vpW: 430,
        vpH: 800,
        pills: [
            { x: 67, y: 418, w: 296, h: 92, r: 28 },
            { x: 101, y: 568, w: 228, h: 92, r: 28 },
            { x: 169, y: 688, w: 92, h: 92, r: 28 },
        ],
    },
};

type EvalMode = "s1" | "calr3-1a" | "r2" | "v4-light" | "v4-dark";

interface SceneJob {
    out: string;
    bg: string;
    layout: keyof typeof LAYOUTS;
    mode: EvalMode;
}

const JOBS: SceneJob[] = [
    // Optical charts: v4 + Cal-R2 + Cal-R3 (1A Historical) + S1 (Production Simplified)
    {
        out: "eval-v4-luminance-light.png",
        bg: "chart-luminance.png",
        layout: "grid",
        mode: "v4-light",
    },
    {
        out: "eval-r2-luminance-light.png",
        bg: "chart-luminance.png",
        layout: "grid",
        mode: "r2",
    },
    {
        out: "eval-calr3-1a-luminance-light.png",
        bg: "chart-luminance.png",
        layout: "grid",
        mode: "calr3-1a",
    },
    {
        out: "eval-s1-luminance-light.png",
        bg: "chart-luminance.png",
        layout: "grid",
        mode: "s1",
    },
    {
        out: "eval-r2-geometry-light.png",
        bg: "chart-geometry.png",
        layout: "grid",
        mode: "r2",
    },
    {
        out: "eval-s1-geometry-light.png",
        bg: "chart-geometry.png",
        layout: "grid",
        mode: "s1",
    },
    {
        out: "eval-r2-color-text-light.png",
        bg: "chart-color-text.png",
        layout: "grid",
        mode: "r2",
    },
    {
        out: "eval-s1-color-text-light.png",
        bg: "chart-color-text.png",
        layout: "grid",
        mode: "s1",
    },
    {
        out: "eval-r2-validation-light.png",
        bg: "chart-validation.png",
        layout: "val",
        mode: "r2",
    },
    {
        out: "eval-calr3-1a-validation-light.png",
        bg: "chart-validation.png",
        layout: "val",
        mode: "calr3-1a",
    },
    {
        out: "eval-s1-validation-light.png",
        bg: "chart-validation.png",
        layout: "val",
        mode: "s1",
    },

    // All 6 real wallpapers (historical layout for exact Cal-R2 vs Cal-R3(1A) vs S1 vs Native comparison)
    {
        out: "eval-r2-real-forest-light.png",
        bg: "forest-light.webp",
        layout: "real",
        mode: "r2",
    },
    {
        out: "eval-s1-real-forest-light.png",
        bg: "forest-light.webp",
        layout: "real",
        mode: "s1",
    },
    {
        out: "eval-r2-real-forest-dark.png",
        bg: "forest-dark.webp",
        layout: "real",
        mode: "r2",
    },
    {
        out: "eval-calr3-1a-real-forest-dark.png",
        bg: "forest-dark.webp",
        layout: "real",
        mode: "calr3-1a",
    },
    {
        out: "eval-s1-real-forest-dark.png",
        bg: "forest-dark.webp",
        layout: "real",
        mode: "s1",
    },
    {
        out: "eval-r2-real-coast-light.png",
        bg: "coast-light.webp",
        layout: "real",
        mode: "r2",
    },
    {
        out: "eval-s1-real-coast-light.png",
        bg: "coast-light.webp",
        layout: "real",
        mode: "s1",
    },
    {
        out: "eval-r2-real-coast-dark.png",
        bg: "coast-dark.webp",
        layout: "real",
        mode: "r2",
    },
    {
        out: "eval-s1-real-coast-dark.png",
        bg: "coast-dark.webp",
        layout: "real",
        mode: "s1",
    },
    {
        out: "eval-r2-real-dusk-light.png",
        bg: "dusk-light.webp",
        layout: "real",
        mode: "r2",
    },
    {
        out: "eval-s1-real-dusk-light.png",
        bg: "dusk-light.webp",
        layout: "real",
        mode: "s1",
    },
    {
        out: "eval-r2-real-dusk-dark.png",
        bg: "dusk-dark.webp",
        layout: "real",
        mode: "r2",
    },
    {
        out: "eval-s1-real-dusk-dark.png",
        bg: "dusk-dark.webp",
        layout: "real",
        mode: "s1",
    },

    // Production exact wide (92/236/596pt) & narrow (92/228/296pt) geometries!
    {
        out: "eval-r2-prod-wide-forest-dark.png",
        bg: "forest-dark.webp",
        layout: "prod-wide",
        mode: "r2",
    },
    {
        out: "eval-s1-prod-wide-forest-dark.png",
        bg: "forest-dark.webp",
        layout: "prod-wide",
        mode: "s1",
    },
    {
        out: "eval-r2-prod-wide-coast-light.png",
        bg: "coast-light.webp",
        layout: "prod-wide",
        mode: "r2",
    },
    {
        out: "eval-s1-prod-wide-coast-light.png",
        bg: "coast-light.webp",
        layout: "prod-wide",
        mode: "s1",
    },
    {
        out: "eval-r2-prod-narrow-forest-dark.png",
        bg: "forest-dark.webp",
        layout: "prod-narrow",
        mode: "r2",
    },
    {
        out: "eval-s1-prod-narrow-forest-dark.png",
        bg: "forest-dark.webp",
        layout: "prod-narrow",
        mode: "s1",
    },
    {
        out: "eval-r2-prod-narrow-dusk-light.png",
        bg: "dusk-light.webp",
        layout: "prod-narrow",
        mode: "r2",
    },
    {
        out: "eval-s1-prod-narrow-dusk-light.png",
        bg: "dusk-light.webp",
        layout: "prod-narrow",
        mode: "s1",
    },
];

function loadImage(url: string): Promise<HTMLImageElement> {
    return new Promise((resolve, reject) => {
        const img = new Image();
        img.onload = () => resolve(img);
        img.onerror = () => reject(new Error("Load failed: " + url));
        img.src = url;
    });
}

function drawRoundedIcon(
    ctx: CanvasRenderingContext2D,
    img: HTMLImageElement,
    x: number,
    y: number,
    size: number,
    radius: number,
) {
    ctx.save();
    ctx.beginPath();
    ctx.roundRect(x, y, size, size, radius);
    ctx.clip();
    const scale = Math.max(size / img.naturalWidth, size / img.naturalHeight);
    const dw = img.naturalWidth * scale;
    const dh = img.naturalHeight * scale;
    ctx.drawImage(img, x + (size - dw) * 0.5, y + (size - dh) * 0.5, dw, dh);
    ctx.restore();
}

async function main() {
    const DPR = 2;
    const PAD = DOCK_GLASS_CANVAS_PAD;

    const outCanvas = document.createElement("canvas");
    const glCanvas = document.createElement("canvas");
    glCanvas.width = 1360;
    glCanvas.height = 320;
    const gl = glCanvas.getContext("webgl", {
        alpha: true,
        antialias: false,
        premultipliedAlpha: true,
        preserveDrawingBuffer: true,
    })!;

    const compile = (type: number, src: string) => {
        const s = gl.createShader(type)!;
        gl.shaderSource(s, src);
        gl.compileShader(s);
        if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
            throw new Error(gl.getShaderInfoLog(s) || "shader err");
        }
        return s;
    };
    const link = (fs: string) => {
        const p = gl.createProgram()!;
        gl.attachShader(p, compile(gl.VERTEX_SHADER, DOCK_GLASS_VERTEX_SHADER));
        gl.attachShader(p, compile(gl.FRAGMENT_SHADER, fs));
        gl.linkProgram(p);
        if (!gl.getProgramParameter(p, gl.LINK_STATUS)) {
            throw new Error(gl.getProgramInfoLog(p) || "link err");
        }
        return p;
    };

    const progS1 = link(
        buildDockGlassFragmentShader(DOCK_GLASS_ACTIVE_PARAMS, "uniforms"),
    );
    const progCalR3Historical = link(CAL_R3_1A_FRAGMENT_SHADER);
    const progR2 = link(CAL_R2_FRAGMENT_SHADER);
    const progV4 = link(V4_FRAGMENT_SHADER);
    const optLocs = resolveOpticalUniformLocations(gl, progS1);

    const buf = gl.createBuffer()!;
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(
        gl.ARRAY_BUFFER,
        new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]),
        gl.STATIC_DRAW,
    );
    for (const p of [progS1, progCalR3Historical, progR2, progV4]) {
        gl.useProgram(p);
        const loc = gl.getAttribLocation(p, "a_pos");
        gl.enableVertexAttribArray(loc);
        gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
    }
    gl.enable(gl.SCISSOR_TEST);

    const icons = await Promise.all([
        loadImage("agent.webp"),
        loadImage("settings.webp"),
        loadImage("app-center.webp"),
    ]);

    const imgCache = new Map<string, HTMLImageElement>();
    const texCache = new Map<string, WebGLTexture>();
    const getBg = async (name: string) => {
        if (!imgCache.has(name)) {
            const img = await loadImage(name);
            imgCache.set(name, img);
            const tex = gl.createTexture()!;
            gl.bindTexture(gl.TEXTURE_2D, tex);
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
            gl.texImage2D(
                gl.TEXTURE_2D,
                0,
                gl.RGBA,
                gl.RGBA,
                gl.UNSIGNED_BYTE,
                img,
            );
            texCache.set(name, tex);
        }
        return { img: imgCache.get(name)!, tex: texCache.get(name)! };
    };

    const readBuf = new Uint8Array(1360 * 320 * 4);

    for (const job of JOBS) {
        const spec = LAYOUTS[job.layout];
        const W = spec.vpW * DPR;
        const H = spec.vpH * DPR;
        outCanvas.width = W;
        outCanvas.height = H;
        const ctx = outCanvas.getContext("2d", { willReadFrequently: true })!;

        const { img, tex } = await getBg(job.bg);
        const scale = Math.max(W / img.naturalWidth, H / img.naturalHeight);
        const dw = img.naturalWidth * scale;
        const dh = img.naturalHeight * scale;
        ctx.clearRect(0, 0, W, H);
        ctx.drawImage(img, (W - dw) * 0.5, (H - dh) * 0.5, dw, dh);

        const imgData = ctx.getImageData(0, 0, W, H);
        const dst = imgData.data;

        const prog =
            job.mode === "s1"
                ? progS1
                : job.mode === "calr3-1a"
                  ? progCalR3Historical
                  : job.mode === "r2"
                    ? progR2
                    : progV4;
        const jobPad =
            job.mode === "s1" ? DOCK_GLASS_CANVAS_PAD : CAL_R3_1A_PAD;
        gl.useProgram(prog);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, tex);

        for (const pill of spec.pills) {
            const cOrigX = pill.x - jobPad;
            const cOrigY = pill.y - jobPad;
            const cW = pill.w + jobPad * 2;
            const cH = pill.h + jobPad * 2;
            const pxW = Math.round(cW * DPR);
            const pxH = Math.round(cH * DPR);

            gl.viewport(0, 0, pxW, pxH);
            gl.scissor(0, 0, pxW, pxH);
            gl.clearColor(0, 0, 0, 0);
            gl.clear(gl.COLOR_BUFFER_BIT);

            gl.uniform1i(gl.getUniformLocation(prog, "u_tex"), 0);
            gl.uniform2f(
                gl.getUniformLocation(prog, "u_viewport"),
                spec.vpW,
                spec.vpH,
            );
            gl.uniform2f(
                gl.getUniformLocation(prog, "u_texSize"),
                img.naturalWidth,
                img.naturalHeight,
            );
            gl.uniform4f(
                gl.getUniformLocation(prog, "u_pillRect"),
                pill.x,
                pill.y,
                pill.w,
                pill.h,
            );
            gl.uniform2f(
                gl.getUniformLocation(prog, "u_canvasOrigin"),
                cOrigX,
                cOrigY,
            );
            gl.uniform2f(gl.getUniformLocation(prog, "u_canvasSize"), cW, cH);
            gl.uniform1f(gl.getUniformLocation(prog, "u_radius"), pill.r);
            const dprLoc = gl.getUniformLocation(prog, "u_dpr");
            if (dprLoc) gl.uniform1f(dprLoc, DPR);

            if (job.mode === "s1") {
                applyDockGlassOpticalUniforms(
                    gl,
                    optLocs,
                    DOCK_GLASS_ACTIVE_PARAMS,
                );
            } else if (job.mode === "v4-light" || job.mode === "v4-dark") {
                gl.uniform1f(
                    gl.getUniformLocation(prog, "u_dark"),
                    job.mode === "v4-dark" ? 1.0 : 0.0,
                );
            }
            gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);

            const view = readBuf.subarray(0, pxW * pxH * 4);
            gl.readPixels(0, 0, pxW, pxH, gl.RGBA, gl.UNSIGNED_BYTE, view);

            const oxPx = Math.round(cOrigX * DPR);
            const oyPx = Math.round(cOrigY * DPR);
            for (let y = 0; y < pxH; y++) {
                const ty = oyPx + y;
                if (ty < 0 || ty >= H) continue;
                const glRow = (pxH - 1 - y) * pxW * 4;
                for (let x = 0; x < pxW; x++) {
                    const tx = oxPx + x;
                    if (tx < 0 || tx >= W) continue;
                    const gi = glRow + x * 4;
                    const a = view[gi + 3] / 255;
                    if (a <= 0) continue;
                    const invA = 1 - a;
                    const di = (ty * W + tx) * 4;
                    dst[di] = Math.min(
                        255,
                        Math.round(view[gi] + dst[di] * invA),
                    );
                    dst[di + 1] = Math.min(
                        255,
                        Math.round(view[gi + 1] + dst[di + 1] * invA),
                    );
                    dst[di + 2] = Math.min(
                        255,
                        Math.round(view[gi + 2] + dst[di + 2] * invA),
                    );
                    dst[di + 3] = 255;
                }
            }
        }
        ctx.putImageData(imgData, 0, 0);

        for (const pill of spec.pills) {
            if (!pill.iconMode) continue;
            const strideX = pill.iconMode === "narrow3" ? 68 : 72;
            const insetX = job.layout === "real" ? 22 : 16;
            for (let i = 0; i < icons.length; i++) {
                const ix = (pill.x + insetX + i * strideX) * DPR;
                const iy = (pill.y + 16) * DPR;
                drawRoundedIcon(
                    ctx,
                    icons[i],
                    ix,
                    iy,
                    60 * DPR,
                    60 * 0.23 * DPR,
                );
            }
            ctx.fillStyle = "rgba(255,255,255,0.90)";
            ctx.beginPath();
            ctx.arc(
                (pill.x + insetX + 30) * DPR,
                (pill.y + 84) * DPR,
                2 * DPR,
                0,
                Math.PI * 2,
            );
            ctx.fill();
        }

        const dataUrl = outCanvas.toDataURL("image/png");
        const b64 = dataUrl.slice("data:image/png;base64,".length);
        post("save", { name: job.out, data: b64 });
        post("log", `[EVAL] Rendered ${job.out}`);
    }

    // Also render visual 6-step sub-pixel sweep strip (0.0..1.0pt vertical shift):
    // Row 0 = Cal-R2, Row 1 = Cal-R3 (1A Historical, 28pt pad), Row 2 = S1 (Production Simplified, 2pt pad)
    const sweepSteps = [0.0, 0.2, 0.4, 0.6, 0.8, 1.0];
    const stripW = 240; // logical pt per tile
    const stripH = 112;
    const outW = stripW * sweepSteps.length * DPR;
    const outH = stripH * 3 * DPR;
    outCanvas.width = outW;
    outCanvas.height = outH;
    const sctx = outCanvas.getContext("2d", { willReadFrequently: true })!;
    const { img: fdImg, tex: fdTex } = await getBg("forest-dark.webp");
    const fdCanvas = document.createElement("canvas");
    fdCanvas.width = 1280 * DPR;
    fdCanvas.height = 800 * DPR;
    const fdCtx = fdCanvas.getContext("2d", { willReadFrequently: true })!;
    const fScale = Math.max(
        (1280 * DPR) / fdImg.naturalWidth,
        (800 * DPR) / fdImg.naturalHeight,
    );
    const fdw = fdImg.naturalWidth * fScale;
    const fdh = fdImg.naturalHeight * fScale;
    fdCtx.drawImage(
        fdImg,
        (1280 * DPR - fdw) * 0.5,
        (800 * DPR - fdh) * 0.5,
        fdw,
        fdh,
    );
    const fdFull = fdCtx.getImageData(0, 0, 1280 * DPR, 800 * DPR);

    const sweepRows: Array<{
        mode: EvalMode;
        prog: WebGLProgram;
        pad: number;
    }> = [
        { mode: "r2", prog: progR2, pad: CAL_R3_1A_PAD },
        { mode: "calr3-1a", prog: progCalR3Historical, pad: CAL_R3_1A_PAD },
        { mode: "s1", prog: progS1, pad: DOCK_GLASS_CANVAS_PAD },
    ];
    for (let rowIdx = 0; rowIdx < sweepRows.length; rowIdx++) {
        const { mode, prog, pad: rowPad } = sweepRows[rowIdx];
        gl.useProgram(prog);
        gl.activeTexture(gl.TEXTURE0);
        gl.bindTexture(gl.TEXTURE_2D, fdTex);

        for (let si = 0; si < sweepSteps.length; si++) {
            const dy = sweepSteps[si];
            const pillX = 522;
            const baseY = 568;
            const pillW = 236;
            const pillH = 92;
            // Fixed integer canvas origin -> genuine sub-pixel phase shift relative to physical Retina grid!
            const cOrigX = pillX - rowPad;
            const cOrigY = baseY - rowPad;
            const cW = pillW + rowPad * 2;
            const cH = pillH + rowPad * 2;
            const pxW = Math.round(cW * DPR);
            const pxH = Math.round(cH * DPR);

            gl.viewport(0, 0, pxW, pxH);
            gl.scissor(0, 0, pxW, pxH);
            gl.clearColor(0, 0, 0, 0);
            gl.clear(gl.COLOR_BUFFER_BIT);

            gl.uniform1i(gl.getUniformLocation(prog, "u_tex"), 0);
            gl.uniform2f(gl.getUniformLocation(prog, "u_viewport"), 1280, 800);
            gl.uniform2f(
                gl.getUniformLocation(prog, "u_texSize"),
                fdImg.naturalWidth,
                fdImg.naturalHeight,
            );
            gl.uniform4f(
                gl.getUniformLocation(prog, "u_pillRect"),
                pillX,
                baseY + dy,
                pillW,
                pillH,
            );
            gl.uniform2f(
                gl.getUniformLocation(prog, "u_canvasOrigin"),
                cOrigX,
                cOrigY,
            );
            gl.uniform2f(gl.getUniformLocation(prog, "u_canvasSize"), cW, cH);
            gl.uniform1f(gl.getUniformLocation(prog, "u_radius"), 28);
            const dprLoc = gl.getUniformLocation(prog, "u_dpr");
            if (dprLoc) gl.uniform1f(dprLoc, DPR);
            if (mode === "s1")
                applyDockGlassOpticalUniforms(
                    gl,
                    optLocs,
                    DOCK_GLASS_ACTIVE_PARAMS,
                );
            gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);

            const view = readBuf.subarray(0, pxW * pxH * 4);
            gl.readPixels(0, 0, pxW, pxH, gl.RGBA, gl.UNSIGNED_BYTE, view);

            // Composite tile [pillX-2..pillX+238, baseY-10..baseY+102] (240x112pt)
            const tilePxW = stripW * DPR;
            const tilePxH = stripH * DPR;
            const tileData = sctx.createImageData(tilePxW, tilePxH);
            const td = tileData.data;
            for (let y = 0; y < tilePxH; y++) {
                const srcY = (baseY - 10) * DPR + y;
                const glY = pxH - 1 - (srcY - cOrigY * DPR);
                for (let x = 0; x < tilePxW; x++) {
                    const srcX = (pillX - 2) * DPR + x;
                    const glX = srcX - cOrigX * DPR;
                    const bgI = (srcY * 1280 * DPR + srcX) * 4;
                    const outI = (y * tilePxW + x) * 4;
                    if (glX >= 0 && glX < pxW && glY >= 0 && glY < pxH) {
                        const gi = (glY * pxW + glX) * 4;
                        const a = view[gi + 3] / 255;
                        const invA = 1 - a;
                        td[outI] = Math.min(
                            255,
                            Math.round(view[gi] + fdFull.data[bgI] * invA),
                        );
                        td[outI + 1] = Math.min(
                            255,
                            Math.round(
                                view[gi + 1] + fdFull.data[bgI + 1] * invA,
                            ),
                        );
                        td[outI + 2] = Math.min(
                            255,
                            Math.round(
                                view[gi + 2] + fdFull.data[bgI + 2] * invA,
                            ),
                        );
                    } else {
                        td[outI] = fdFull.data[bgI];
                        td[outI + 1] = fdFull.data[bgI + 1];
                        td[outI + 2] = fdFull.data[bgI + 2];
                    }
                    td[outI + 3] = 255;
                }
            }
            sctx.putImageData(tileData, si * tilePxW, rowIdx * tilePxH);
        }
    }
    const sUrl = outCanvas.toDataURL("image/png");
    post("save", {
        name: "eval-subpixel-sweep.png",
        data: sUrl.slice("data:image/png;base64,".length),
    });
    post("log", "[EVAL] Rendered eval-subpixel-sweep.png");
    post("log", "DONE");
}

main().catch((e) =>
    post(
        "log",
        "FATAL: " + (e instanceof Error ? e.stack || e.message : String(e)),
    ),
);
