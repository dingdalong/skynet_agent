import { describe, expect, it } from "vitest";
import {
    analyzeExpandTrajectory,
    type ExpandTrajectorySample,
} from "./expand-curve";

function makeSamples(
    pairs: Array<[number, number]>,
    firstInputAtMs: number,
): ExpandTrajectorySample[] {
    return pairs.map(([tFromStartMs, dockW]) => ({
        tMs: +(tFromStartMs - firstInputAtMs).toFixed(2),
        tFromStartMs,
        dockW,
    }));
}

describe("analyzeExpandTrajectory (Stage 1B edgeWiggle brief-vs-final onset separation)", () => {
    it("separates brief initial expansion (>= 0.5pt at drag-out) from final expansion at 60Hz", () => {
        // Faithful 60Hz WKWebView trajectory matching real repro Runs 1/4/5:
        // firstInput=7ms, dragOut=36ms (dock already nudged +0.9pt to 236.9),
        // lastEffectiveInput=53ms (dock=237.2), final onset=70ms (+1.2pt over 237.2), t98=336ms.
        const samples = makeSamples(
            [
                [7, 236.0],
                [20, 236.3],
                [36, 236.9], // brief first drag-in crossed +0.5pt right at dragOut
                [53, 237.2], // lastEffectiveInputAtMs (re-entry)
                [70, 238.4], // true final expansion onset (+1.2pt from 237.2)
                [120, 248.0],
                [200, 276.0],
                [320, 305.8],
                [336, 306.8], // >= 236 + 72 * 0.98 = 306.56
                [353, 308.0],
            ],
            7,
        );
        const timing = {
            preInputWaitMs: 7,
            firstInputAtMs: 7,
            lastEffectiveInputAtMs: 53,
        };

        // Old whole-trace semantics would have latched onsetAtMs=36 -> t98FromOnsetMs=300 (>290ms).
        const legacy = analyzeExpandTrajectory(samples, 236, 308, timing, {
            separateInitialWiggle: false,
        });
        expect(legacy.onsetAtMs).toBe(36);
        expect(legacy.t98FromOnsetMs).toBe(300);

        // Separated edgeWiggle semantics isolate final expansion onset cleanly while preserving overall latency.
        const res = analyzeExpandTrajectory(samples, 236, 308, timing, {
            separateInitialWiggle: true,
        });
        expect(res.preInputWaitMs).toBe(7);
        expect(res.firstInputAtMs).toBe(7);
        expect(res.lastEffectiveInputAtMs).toBe(53);
        expect(res.initialWiggleExceededHalfPt).toBe(true);
        expect(res.initialOnsetAtMs).toBe(36);
        expect(res.initialPeakDeltaPt).toBe(1.2);
        expect(res.widthAtLastEffectiveInputPt).toBe(237.2);
        expect(res.finalOnsetBaseWidthPt).toBe(237.2);
        expect(res.onsetAtMs).toBe(70);
        expect(res.onsetFromLastInputMs).toBe(17);
        expect(res.t98AtMs).toBe(336);
        expect(res.t98FromInputMs).toBe(329);
        expect(res.t98FromLastInputMs).toBe(283);
        expect(res.t98FromOnsetMs).toBe(266);
        expect(res.wrongWayFramesAfterOnset).toBe(0);
    });

    it("matches real 60Hz WKWebView Run 3 flat-pause trajectory (initial +1.61pt >= 0.5pt)", () => {
        // Verbatim first frames + completion from real macOS 27 WKWebView 60Hz capture (wk-60hz-run-3.json):
        // brief first drag-in jumps +1.61pt to 237.61 at dragOut=41ms, pauses flat at 237.61 through
        // lastEffectiveInput=58ms and 74ms, resumes at 88ms (237.92), crosses +0.5pt at 104ms (239.06).
        const samples = makeSamples(
            [
                [9, 236],
                [24, 236.34],
                [41, 237.61],
                [58, 237.61],
                [74, 237.61],
                [88, 237.92],
                [104, 239.06],
                [119, 240.95],
                [137, 244.27],
                [153, 248.2],
                [321, 305.4],
                [338, 306.8],
                [355, 308],
            ],
            9,
        );
        const timing = {
            preInputWaitMs: 9,
            firstInputAtMs: 9,
            lastEffectiveInputAtMs: 58,
        };
        const legacy = analyzeExpandTrajectory(samples, 236, 308, timing, {
            separateInitialWiggle: false,
        });
        expect(legacy.onsetAtMs).toBe(41);
        expect(legacy.t98FromOnsetMs).toBe(297);

        const res = analyzeExpandTrajectory(samples, 236, 308, timing, {
            separateInitialWiggle: true,
        });
        expect(res.initialWiggleExceededHalfPt).toBe(true);
        expect(res.initialOnsetAtMs).toBe(41);
        expect(res.initialPeakDeltaPt).toBe(1.61);
        expect(res.widthAtLastEffectiveInputPt).toBe(237.61);
        expect(res.finalOnsetBaseWidthPt).toBe(237.61);
        expect(res.onsetAtMs).toBe(104);
        expect(res.onsetFromLastInputMs).toBe(46);
        expect(res.t98FromInputMs).toBe(329);
        expect(res.t98FromLastInputMs).toBe(280);
        expect(res.t98FromOnsetMs).toBe(234);
        expect(res.wrongWayFramesAfterOnset).toBe(0);
    });

    it("tracks residual drag-out trough after lastEffectiveInputAtMs before final expansion rises (Run 2 class)", () => {
        // Faithful 60Hz Run 2 trajectory: brief drag-in crosses +1.5pt at out=44ms,
        // last=61ms at 237.8pt, residual drag-out dips to 236.6pt at 77ms,
        // final re-entry rises +0.9pt to 237.5pt at 94ms, reaches t98 at 360ms.
        const samples = makeSamples(
            [
                [12, 236.0],
                [28, 236.4],
                [44, 237.5], // brief initial onset >= +0.5pt
                [61, 237.8], // lastEffectiveInputAtMs
                [77, 236.6], // residual retract trough before re-entry takes hold
                [94, 237.5], // final expansion onset (+0.9pt above 236.6 trough)
                [160, 256.0],
                [240, 286.0],
                [344, 305.5],
                [360, 306.7],
                [377, 308.0],
            ],
            12,
        );
        const res = analyzeExpandTrajectory(
            samples,
            236,
            308,
            {
                preInputWaitMs: 12,
                firstInputAtMs: 12,
                lastEffectiveInputAtMs: 61,
            },
            { separateInitialWiggle: true },
        );
        expect(res.initialWiggleExceededHalfPt).toBe(true);
        expect(res.initialOnsetAtMs).toBe(44);
        expect(res.widthAtLastEffectiveInputPt).toBe(237.8);
        expect(res.finalOnsetBaseWidthPt).toBe(236.6);
        expect(res.onsetAtMs).toBe(94);
        expect(res.onsetFromLastInputMs).toBe(33);
        expect(res.t98FromInputMs).toBe(348);
        expect(res.t98FromLastInputMs).toBe(299);
        expect(res.t98FromOnsetMs).toBe(266);
        expect(res.wrongWayFramesAfterOnset).toBe(0);
    });

    it("matches original timing when brief initial wiggle stays below 0.5pt (60Hz Runs 3/6 & Chromium)", () => {
        const samples = makeSamples(
            [
                [9, 236.0],
                [26, 236.0],
                [43, 236.2], // below +0.5pt
                [60, 236.1], // lastEffectiveInputAtMs
                [76, 236.2],
                [93, 237.1], // first >= +0.5pt
                [180, 266.0],
                [343, 305.9],
                [359, 306.8],
                [376, 308.0],
            ],
            9,
        );
        const res = analyzeExpandTrajectory(
            samples,
            236,
            308,
            {
                preInputWaitMs: 9,
                firstInputAtMs: 9,
                lastEffectiveInputAtMs: 60,
            },
            { separateInitialWiggle: true },
        );
        expect(res.initialWiggleExceededHalfPt).toBe(false);
        expect(res.initialOnsetAtMs).toBeNull();
        expect(res.initialPeakDeltaPt).toBe(0.2);
        expect(res.widthAtLastEffectiveInputPt).toBe(236.1);
        expect(res.finalOnsetBaseWidthPt).toBe(236.1);
        expect(res.onsetAtMs).toBe(93);
        expect(res.onsetFromLastInputMs).toBe(33);
        expect(res.t98FromInputMs).toBe(350);
        expect(res.t98FromLastInputMs).toBe(299);
        expect(res.t98FromOnsetMs).toBe(266);
        expect(res.wrongWayFramesAfterOnset).toBe(0);
    });

    it("remains fully compatible with 30Hz Battery WKWebView cadence (matching final-v2-dock)", () => {
        // Matches real 30Hz Battery sample: first=10, out=43, last=78, onsetAt=149, t98At=411
        const samples = makeSamples(
            [
                [10, 236.0],
                [43, 236.0],
                [78, 236.0],
                [112, 236.3],
                [149, 239.2],
                [216, 260.0],
                [283, 286.0],
                [378, 305.2],
                [411, 307.6],
                [444, 308.0],
            ],
            10,
        );
        const res = analyzeExpandTrajectory(
            samples,
            236,
            308,
            {
                preInputWaitMs: 10,
                firstInputAtMs: 10,
                lastEffectiveInputAtMs: 78,
            },
            { separateInitialWiggle: true },
        );
        expect(res.initialWiggleExceededHalfPt).toBe(false);
        expect(res.initialOnsetAtMs).toBeNull();
        expect(res.widthAtLastEffectiveInputPt).toBe(236);
        expect(res.onsetAtMs).toBe(149);
        expect(res.onsetFromLastInputMs).toBe(71);
        expect(res.t98FromInputMs).toBe(401);
        expect(res.t98FromLastInputMs).toBe(333);
        expect(res.t98FromOnsetMs).toBe(262);
        expect(res.wrongWayFramesAfterOnset).toBe(0);
    });

    it("keeps original semantics for direct drag-in / lateral sweeps and still catches post-onset stalls or reversals", () => {
        // Direct drag-in (separateInitialWiggle omitted / false)
        const direct = makeSamples(
            [
                [12, 236.0],
                [28, 236.0],
                [45, 236.8],
                [295, 306.9],
                [312, 308.0],
            ],
            12,
        );
        const directRes = analyzeExpandTrajectory(direct, 236, 308, {
            preInputWaitMs: 12,
            firstInputAtMs: 12,
            lastEffectiveInputAtMs: 12,
        });
        expect(directRes.initialWiggleExceededHalfPt).toBeUndefined();
        expect(directRes.onsetAtMs).toBe(45);
        expect(directRes.t98FromOnsetMs).toBe(250);

        // Broken Dock: genuinely stalls 110ms after lastEffectiveInput before moving -> overall response latency catches it!
        const stalled = makeSamples(
            [
                [10, 236.0],
                [43, 236.8],
                [60, 237.0],
                [170, 238.0], // 110ms stall after lastEffectiveInput
                [436, 307.0],
            ],
            10,
        );
        const stalledRes = analyzeExpandTrajectory(
            stalled,
            236,
            308,
            {
                preInputWaitMs: 10,
                firstInputAtMs: 10,
                lastEffectiveInputAtMs: 60,
            },
            { separateInitialWiggle: true },
        );
        expect(stalledRes.t98FromOnsetMs).toBe(266);
        expect(stalledRes.t98FromLastInputMs).toBe(376); // > 360ms ceiling -> caught!
        expect(stalledRes.t98FromInputMs).toBe(426); // > 405ms ceiling -> caught!

        // Broken Dock: wrong-way drop AFTER final onset -> wrongWayFramesAfterOnset catches it!
        const bounced = makeSamples(
            [
                [10, 236.0],
                [43, 236.8],
                [60, 237.0],
                [77, 239.0], // final onset
                [94, 244.0],
                [110, 242.5], // -1.5pt wrong-way bounce after final onset!
                [340, 307.0],
            ],
            10,
        );
        const bouncedRes = analyzeExpandTrajectory(
            bounced,
            236,
            308,
            {
                preInputWaitMs: 10,
                firstInputAtMs: 10,
                lastEffectiveInputAtMs: 60,
            },
            { separateInitialWiggle: true },
        );
        expect(bouncedRes.wrongWayFramesAfterOnset).toBe(1);
    });
});
