#!/usr/bin/env node
// Fits macOS 27 System Dock active-drag edge & neighbor-icon trajectories
// from active-drag-trace.json without external dependencies.
// Usage: node fit-active-drag.mjs <trace_json> <out_fit_json>

import { readFileSync, writeFileSync } from "node:fs";

const [tracePath, outPath] = process.argv.slice(2);
if (!tracePath || !outPath) {
    console.error(
        "Usage: node fit-active-drag.mjs <trace_json> <out_fit_json>",
    );
    process.exit(1);
}

const trace = JSON.parse(readFileSync(tracePath, "utf8"));
const frames = trace.frames;

function cubicBezier(uIn, x1, y1, x2, y2) {
    if (uIn <= 0) return 0;
    if (uIn >= 1) return 1;
    let lo = 0;
    let hi = 1;
    let t = uIn;
    for (let i = 0; i < 16; i++) {
        const mt = 1 - t;
        const bx = 3 * mt * mt * t * x1 + 3 * mt * t * t * x2 + t * t * t;
        if (Math.abs(bx - uIn) < 1e-6) break;
        if (bx < uIn) lo = t;
        else hi = t;
        const dbx =
            3 * mt * mt * x1 + 6 * mt * t * (x2 - x1) + 3 * t * t * (1 - x2);
        if (dbx > 1e-5) {
            const nt = t - (bx - uIn) / dbx;
            t = nt > lo && nt < hi ? nt : 0.5 * (lo + hi);
        } else {
            t = 0.5 * (lo + hi);
        }
    }
    const mt = 1 - t;
    return 3 * mt * mt * t * y1 + 3 * mt * t * t * y2 + t * t * t;
}

const easeInOut = (u) => cubicBezier(u, 0.42, 0.0, 0.58, 1.0);
const oldFastOut = (u) => cubicBezier(u, 0.22, 1.0, 0.36, 1.0);

function fitWindow(name, passId, field, direction, x0, x1, seg) {
    const span = x1 - x0;
    const progress = seg.map((f) => ({
        ptsSec: f.ptsSec,
        val: f[field],
        p: (f[field] - x0) / span,
        ptrX: f.ptrX,
        ptrY: f.ptrY,
    }));

    const onsetIdx = progress.findIndex((q) => q.p >= 0.015);
    if (onsetIdx < 0) return null;
    const startIdx = Math.max(0, onsetIdx - 1);
    const t0 = progress[startIdx].ptsSec;
    const pts = [];
    for (let i = startIdx; i < progress.length; i++) {
        const q = progress[i];
        const tMs = +((q.ptsSec - t0) * 1000).toFixed(2);
        if (tMs > 380) break;
        pts.push({
            tMs,
            p: +q.p.toFixed(5),
            val: +q.val.toFixed(2),
            ptrX: +q.ptrX.toFixed(2),
        });
    }
    if (pts.length < 6) return null;

    const interpT = (targetP) => {
        for (let i = 1; i < pts.length; i++) {
            if (pts[i].p >= targetP && pts[i - 1].p <= targetP) {
                const f =
                    (targetP - pts[i - 1].p) /
                    Math.max(1e-6, pts[i].p - pts[i - 1].p);
                return pts[i - 1].tMs + f * (pts[i].tMs - pts[i - 1].tMs);
            }
        }
        return -1;
    };
    const t10 = interpT(0.1);
    const t90 = interpT(0.9);
    const t98 = interpT(0.98);
    const maxP = Math.max(...pts.map((q) => q.p));
    const overshootPct = +Math.max(0, (maxP - 1) * 100).toFixed(2);

    let best = { dur: 300, shift: 0, rmse: Infinity };
    for (let dur = 180; dur <= 560; dur += 2) {
        for (let sh = -30; sh <= 30; sh += 1) {
            let s2 = 0;
            for (const q of pts) {
                const pred = easeInOut((q.tMs - sh) / dur);
                const d = pred - q.p;
                s2 += d * d;
            }
            const rmse = Math.sqrt(s2 / pts.length);
            if (rmse < best.rmse) best = { dur, shift: sh, rmse };
        }
    }

    const rmseFor = (fn, dur) => {
        let s2 = 0;
        for (const q of pts) {
            const d = fn(q.tMs / dur) - q.p;
            s2 += d * d;
        }
        return +(Math.sqrt(s2 / pts.length) * 100).toFixed(2);
    };

    return {
        name,
        passId,
        field,
        direction,
        x0: +x0.toFixed(2),
        x1: +x1.toFixed(2),
        spanPt: +span.toFixed(2),
        triggerPtrX: pts[0]?.ptrX ?? -1,
        t10to90Ms: +(t90 - t10).toFixed(1),
        t98Ms: +t98.toFixed(1),
        overshootPct,
        fitEaseInOut: {
            durationMs: best.dur,
            timeShiftMs: best.shift,
            rmsePct: +(best.rmse * 100).toFixed(2),
        },
        rmseFixed300Pct: rmseFor(easeInOut, 300),
        rmseOld220Pct: rmseFor(oldFastOut, 220),
        pts,
    };
}

// Compute global Dock resting (collapsed) vs expanded leftX bounds from unoccluded frames (ptrX > 140 or inactive)
const validLeft = frames
    .filter(
        (f) => f.leftX > 55 && f.leftX < 105 && (!f.ptrActive || f.ptrX > 140),
    )
    .map((f) => f.leftX)
    .sort((a, b) => a - b);
const expandedX = validLeft[Math.floor(validLeft.length * 0.05)];
const restingX = validLeft[Math.floor(validLeft.length * 0.95)];
const fullSpan = restingX - expandedX;
const midX = (restingX + expandedX) * 0.5;

const runs = [];
for (const pass of trace.passes ?? []) {
    // Only analyze clean horizontal full-Dock sweeps where pointer is past Finder (ptrX >= 150)
    const dx = Math.abs((pass.endX ?? 0) - (pass.startX ?? 0));
    if (dx < 500) continue;
    const seg = frames.filter(
        (f) =>
            f.ptsSec >= pass.startPtsSec &&
            f.ptsSec <= pass.endPtsSec + 0.65 &&
            f.leftX > 55 &&
            f.leftX < 105 &&
            (!f.ptrActive || f.ptrX >= 145),
    );
    if (seg.length < 15) continue;
    const minL = Math.min(...seg.map((f) => f.leftX));
    const maxL = Math.max(...seg.map((f) => f.leftX));
    if (maxL - minL < fullSpan * 0.85) continue;

    const speedPtPerSec = dx / Math.max(0.1, pass.durationMs / 1000);
    const speedTag = speedPtPerSec < 550 ? "slow" : "fast";

    // Find clean expand crossing (resting -> expanded) and shrink crossing (expanded -> resting)
    for (let i = 1; i < seg.length; i++) {
        if (seg[i - 1].leftX >= midX && seg[i].leftX < midX) {
            const tc = seg[i].ptsSec;
            const win = seg.filter(
                (f) => f.ptsSec >= tc - 0.22 && f.ptsSec <= tc + 0.28,
            );
            const r = fitWindow(
                `${speedTag}_drag_in_expand`,
                pass.id,
                "leftX",
                "expand",
                restingX,
                expandedX,
                win,
            );
            if (r && !runs.some((x) => x.name === r.name)) runs.push(r);
            break;
        }
    }
    for (let i = 1; i < seg.length; i++) {
        if (seg[i - 1].leftX <= midX && seg[i].leftX > midX) {
            const tc = seg[i].ptsSec;
            const win = seg.filter(
                (f) => f.ptsSec >= tc - 0.22 && f.ptsSec <= tc + 0.28,
            );
            const r = fitWindow(
                `${speedTag}_drag_out_shrink`,
                pass.id,
                "leftX",
                "shrink",
                expandedX,
                restingX,
                win,
            );
            if (r && !runs.some((x) => x.name === r.name)) runs.push(r);
            break;
        }
    }
}

const byName = Object.fromEntries(runs.map((r) => [r.name, r]));
const table = [
    {
        name: "CSS ease-in-out 300ms (0-shift)",
        slowExpandRmse: byName.slow_drag_in_expand?.rmseFixed300Pct ?? null,
        fastExpandRmse: byName.fast_drag_in_expand?.rmseFixed300Pct ?? null,
        slowShrinkRmse: byName.slow_drag_out_shrink?.rmseFixed300Pct ?? null,
        fastShrinkRmse: byName.fast_drag_out_shrink?.rmseFixed300Pct ?? null,
    },
    {
        name: "Old CSS 220ms cb(0.22,1,0.36,1)",
        slowExpandRmse: byName.slow_drag_in_expand?.rmseOld220Pct ?? null,
        fastExpandRmse: byName.fast_drag_in_expand?.rmseOld220Pct ?? null,
        slowShrinkRmse: byName.slow_drag_out_shrink?.rmseOld220Pct ?? null,
        fastShrinkRmse: byName.fast_drag_out_shrink?.rmseOld220Pct ?? null,
    },
];

const out = {
    sourceTrace: tracePath,
    restingLeftX: +restingX.toFixed(2),
    expandedLeftX: +expandedX.toFixed(2),
    fullSpanPt: +fullSpan.toFixed(2),
    note: "Time shifts reflect 30fps frame quantization (33.3ms/frame) + 1.5% onset detection threshold.",
    runs,
    table,
};
writeFileSync(outPath, JSON.stringify(out, null, 2));
console.log(
    `[FIT] Fitted ${runs.length} full-span active-drag transitions -> ${outPath}`,
);
for (const r of runs) {
    console.log(
        `  ${r.name}: 10-90=${r.t10to90Ms}ms t98=${r.t98Ms}ms ov=${r.overshootPct}% fit=${r.fitEaseInOut.durationMs}ms(sh=${r.fitEaseInOut.timeShiftMs}ms,rmse=${r.fitEaseInOut.rmsePct}%) fixed300=${r.rmseFixed300Pct}%`,
    );
}
