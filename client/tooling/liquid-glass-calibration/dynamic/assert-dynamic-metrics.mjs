#!/usr/bin/env node
/**
 * Unified fail-fast regression gate for Stage 1B formal Fixed-Shell Dock verification.
 * Validates EVERY applicable dynamic scenario, closing all known assertion blind spots:
 *  - Requires non-zero same-frame WebGL draw matches (`sameFrameDrawCount >= minDraws`)
 *  - Requires valid non-zero DOM & WebGL widths on all screen-sync snapshots (`screenSyncSnaps`)
 *  - Enforces max single-frame width jump & icon step across ALL chained & concurrent scenarios
 *  - Verifies narrow clamped container actual width (`clampedWidthPt`) & icon clickability
 *  - Verifies reduceMotion toggle never replays completed grow-reveal animations
 *  - Fails immediately if any required metric is missing or non-numeric
 *
 * Usage:
 *   node assert-dynamic-metrics.mjs <verify_json> [active_drag_fit_json]
 */
import fs from "node:fs";

const verifyPath = process.argv[2];
const fitPath = process.argv[3];
if (!verifyPath) {
    console.error(
        "Usage: node assert-dynamic-metrics.mjs <verify_json> [active_drag_fit_json]",
    );
    process.exit(2);
}

const data = JSON.parse(fs.readFileSync(verifyPath, "utf8"));
const s = data?.scenarios;
const failures = [];

function reqNum(val, label) {
    if (typeof val !== "number" || Number.isNaN(val)) {
        failures.push(`[MISSING] ${label} is missing or non-numeric (${val})`);
        return null;
    }
    return val;
}
function check(cond, msg) {
    if (!cond) failures.push(msg);
}
function checkRange(val, min, max, label) {
    const n = reqNum(val, label);
    if (n !== null && (n < min || n > max)) {
        failures.push(`[FAIL] ${label}=${n} outside [${min}, ${max}]`);
    }
}
function checkEq(actual, expected, label) {
    if (JSON.stringify(actual) !== JSON.stringify(expected)) {
        failures.push(
            `[FAIL] ${label}=${JSON.stringify(actual)} expected ${JSON.stringify(expected)}`,
        );
    }
}
/**
 * Scales per-frame physical displacement & frame-count bounds ONLY when the device runs at a
 * genuinely steady low refresh rate (e.g. macOS Battery Low Power Mode steady 30Hz: median 30-36ms
 * and tight p95-median spread <= 8ms). Mid-animation jank/frame drops on a 60Hz display NEVER
 * relax thresholds and hard-fail immediately.
 */
function cadenceScale(obj, label) {
    const median = reqNum(obj?.frameMedianMs, `${label}.frameMedianMs`);
    const p95 = reqNum(obj?.frameP95Ms, `${label}.frameP95Ms`);
    const mean = reqNum(obj?.frameMeanMs, `${label}.frameMeanMs`);
    if (median === null || p95 === null || mean === null) return 1.0;
    if (median < 6 || median > 36) {
        failures.push(
            `[FAIL] ${label}.frameMedianMs=${median} outside [6, 36]`,
        );
        return 1.0;
    }
    if (median <= 20) {
        // 60Hz / 120Hz device: never relax step thresholds; reject janky p95 frame drops.
        if (p95 > 28) {
            failures.push(
                `[FAIL] ${label}.frameP95Ms=${p95} > 28ms jank ceiling on 60Hz cadence (median=${median})`,
            );
        }
        return 1.0;
    }
    // Steady low-refresh mode (e.g. 30Hz Low Power Mode): require tight cadence spread.
    const spread = +(p95 - median).toFixed(2);
    if (p95 > 40 || spread > 8) {
        failures.push(
            `[FAIL] ${label} unstable cadence: median=${median}, p95=${p95} (spread=${spread}ms > 8ms)`,
        );
        return 1.0;
    }
    return Math.min(Math.max(median / 16.67, 1.0), 2.15);
}

function checkTimingBreakdown(
    obj,
    label,
    { requireLaterEffectiveInput = false } = {},
) {
    const preWait = reqNum(obj?.preInputWaitMs, `${label}.preInputWaitMs`);
    const firstIn = reqNum(obj?.firstInputAtMs, `${label}.firstInputAtMs`);
    const lastIn = reqNum(
        obj?.lastEffectiveInputAtMs,
        `${label}.lastEffectiveInputAtMs`,
    );
    const onsetAt = reqNum(obj?.onsetAtMs, `${label}.onsetAtMs`);
    const t98At = reqNum(obj?.t98AtMs, `${label}.t98AtMs`);
    const onsetFromFirst = reqNum(obj?.onsetMs, `${label}.onsetMs`);
    const t98FromFirst = reqNum(obj?.t98FromInputMs, `${label}.t98FromInputMs`);
    const t98FromLast = reqNum(
        obj?.t98FromLastInputMs,
        `${label}.t98FromLastInputMs`,
    );
    const t98FromOnset = reqNum(obj?.t98FromOnsetMs, `${label}.t98FromOnsetMs`);
    if (
        preWait === null ||
        firstIn === null ||
        lastIn === null ||
        onsetAt === null ||
        t98At === null ||
        onsetFromFirst === null ||
        t98FromFirst === null ||
        t98FromLast === null ||
        t98FromOnset === null
    ) {
        return;
    }
    check(preWait >= 0, `[FAIL] ${label}.preInputWaitMs=${preWait} < 0`);
    check(
        Math.abs(preWait - firstIn) <= 0.25,
        `[FAIL] ${label}.preInputWaitMs(${preWait}) !== firstInputAtMs(${firstIn})`,
    );
    if (requireLaterEffectiveInput) {
        check(
            lastIn > firstIn,
            `[FAIL] ${label}.lastEffectiveInputAtMs(${lastIn}) <= firstInputAtMs(${firstIn})`,
        );
        check(
            onsetAt > lastIn,
            `[FAIL] ${label}.onsetAtMs(${onsetAt}) <= lastEffectiveInputAtMs(${lastIn}) (brief initial wiggle leaked into final expansion onset)`,
        );
        const onsetFromLast = reqNum(
            obj?.onsetFromLastInputMs,
            `${label}.onsetFromLastInputMs`,
        );
        if (onsetFromLast !== null) {
            check(
                onsetFromLast > 0 &&
                    Math.abs(onsetAt - lastIn - onsetFromLast) <= 0.25,
                `[FAIL] ${label}.onsetFromLastInputMs(${onsetFromLast}) !== onsetAtMs(${onsetAt}) - lastEffectiveInputAtMs(${lastIn})`,
            );
        }
        const widthAtLast = reqNum(
            obj?.widthAtLastEffectiveInputPt,
            `${label}.widthAtLastEffectiveInputPt`,
        );
        const initialPeak = reqNum(
            obj?.initialPeakDeltaPt,
            `${label}.initialPeakDeltaPt`,
        );
        const finalBase = reqNum(
            obj?.finalOnsetBaseWidthPt,
            `${label}.finalOnsetBaseWidthPt`,
        );
        if (widthAtLast !== null) {
            checkRange(
                widthAtLast,
                235.5,
                308.5,
                `${label}.widthAtLastEffectiveInputPt`,
            );
        }
        if (initialPeak !== null) {
            check(
                initialPeak >= 0,
                `[FAIL] ${label}.initialPeakDeltaPt=${initialPeak} < 0`,
            );
        }
        if (finalBase !== null && widthAtLast !== null) {
            check(
                finalBase <= widthAtLast + 0.05 && finalBase >= 235.5,
                `[FAIL] ${label}.finalOnsetBaseWidthPt=${finalBase} invalid vs widthAtLastEffectiveInputPt=${widthAtLast}`,
            );
        }
        check(
            typeof obj?.initialWiggleExceededHalfPt === "boolean",
            `[MISSING] ${label}.initialWiggleExceededHalfPt must be boolean (${obj?.initialWiggleExceededHalfPt})`,
        );
        if (obj?.initialWiggleExceededHalfPt === true) {
            const initOnset = reqNum(
                obj?.initialOnsetAtMs,
                `${label}.initialOnsetAtMs`,
            );
            if (initOnset !== null) {
                check(
                    initOnset >= firstIn && initOnset <= lastIn + 0.05,
                    `[FAIL] ${label}.initialOnsetAtMs(${initOnset}) outside [firstInputAtMs(${firstIn}), lastEffectiveInputAtMs(${lastIn})]`,
                );
            }
            if (initialPeak !== null) {
                check(
                    initialPeak >= 0.5,
                    `[FAIL] ${label}.initialPeakDeltaPt(${initialPeak}) < 0.5 when initialWiggleExceededHalfPt=true`,
                );
            }
        } else if (obj?.initialWiggleExceededHalfPt === false) {
            check(
                obj?.initialOnsetAtMs === null,
                `[FAIL] ${label}.initialOnsetAtMs(${obj?.initialOnsetAtMs}) expected null when initialWiggleExceededHalfPt=false`,
            );
            if (initialPeak !== null) {
                check(
                    initialPeak < 0.5,
                    `[FAIL] ${label}.initialPeakDeltaPt(${initialPeak}) >= 0.5 when initialWiggleExceededHalfPt=false`,
                );
            }
        }
    } else {
        check(
            lastIn >= firstIn,
            `[FAIL] ${label}.lastEffectiveInputAtMs(${lastIn}) < firstInputAtMs(${firstIn})`,
        );
    }
    check(
        onsetAt >= firstIn && t98At >= onsetAt,
        `[FAIL] ${label} non-monotonic timestamps: first=${firstIn}, onset=${onsetAt}, t98=${t98At}`,
    );
    check(
        Math.abs(onsetAt - firstIn - onsetFromFirst) <= 0.25,
        `[FAIL] ${label}.onsetMs(${onsetFromFirst}) !== onsetAtMs(${onsetAt}) - firstInputAtMs(${firstIn})`,
    );
    check(
        Math.abs(t98At - firstIn - t98FromFirst) <= 0.25,
        `[FAIL] ${label}.t98FromInputMs(${t98FromFirst}) !== t98AtMs(${t98At}) - firstInputAtMs(${firstIn})`,
    );
    check(
        Math.abs(t98At - lastIn - t98FromLast) <= 0.25,
        `[FAIL] ${label}.t98FromLastInputMs(${t98FromLast}) !== t98AtMs(${t98At}) - lastEffectiveInputAtMs(${lastIn})`,
    );
    check(
        Math.abs(t98At - onsetAt - t98FromOnset) <= 0.25,
        `[FAIL] ${label}.t98FromOnsetMs(${t98FromOnset}) !== t98AtMs(${t98At}) - onsetAtMs(${onsetAt})`,
    );
}

if (!s) {
    console.error(`[FAIL] Missing scenarios object in ${verifyPath}`);
    process.exit(1);
}

// 1. Direct drag-in baseline (5 repeats)
const db = s.directBaseline;
check(
    Array.isArray(db?.repeats) && db.repeats.length === 5,
    "[FAIL] directBaseline requires 5 repeats",
);
const baseT98 = reqNum(db?.t98MeanMs, "directBaseline.t98MeanMs");
checkRange(baseT98, 220, 290, "directBaseline.t98MeanMs");
if (Array.isArray(db?.repeats)) {
    for (let i = 0; i < db.repeats.length; i += 1) {
        const rep = db.repeats[i];
        const repScale = cadenceScale(rep, `directBaseline[${i}]`);
        checkTimingBreakdown(rep, `directBaseline[${i}]`);
        checkRange(
            rep.onsetMs,
            1,
            Math.round(95 + 35 * (repScale - 1)),
            `directBaseline[${i}].onsetMs`,
        );
        checkRange(
            rep.t98FromOnsetMs,
            220,
            290,
            `directBaseline[${i}].t98FromOnsetMs`,
        );
        checkRange(
            rep.finalWidthPt,
            307.5,
            308.5,
            `directBaseline[${i}].finalWidthPt`,
        );
        checkRange(
            rep.maxSingleFrameWidthJumpPt,
            0.5,
            16,
            `directBaseline[${i}].maxSingleFrameWidthJumpPt`,
        );
        checkRange(
            rep.wrongWayFramesAfterOnset,
            0,
            0,
            `directBaseline[${i}].wrongWayFramesAfterOnset`,
        );
        checkRange(
            rep.maxIconStepPt,
            0,
            8,
            `directBaseline[${i}].maxIconStepPt`,
        );
        checkRange(
            rep.maxOverlapPt,
            0,
            0.25,
            `directBaseline[${i}].maxOverlapPt`,
        );
        checkRange(
            rep.maxOverflowPt,
            0,
            0.25,
            `directBaseline[${i}].maxOverflowPt`,
        );
        checkRange(
            rep.transitionStarts,
            1,
            1,
            `directBaseline[${i}].transitionStarts`,
        );
        checkRange(
            rep.transitionCancels,
            0,
            0,
            `directBaseline[${i}].transitionCancels`,
        );
        checkRange(
            rep.waapiWidthStarts,
            0,
            0,
            `directBaseline[${i}].waapiWidthStarts`,
        );
        checkRange(
            rep.sameFrameDrawCount,
            8,
            120,
            `directBaseline[${i}].sameFrameDrawCount`,
        );
        checkRange(
            rep.maxGlWidthLagPt,
            0,
            0.1,
            `directBaseline[${i}].maxGlWidthLagPt`,
        );
        checkRange(
            rep.maxSameFrameGlDiffPt,
            0,
            0.25,
            `directBaseline[${i}].maxSameFrameGlDiffPt`,
        );
        checkRange(
            rep.maxGlHeightBouncePt,
            0,
            0.1,
            `directBaseline[${i}].maxGlHeightBouncePt`,
        );
        checkRange(rep.reallocs, 0, 1, `directBaseline[${i}].reallocs`);
        checkRange(
            rep.idleDraws320ms,
            0,
            0,
            `directBaseline[${i}].idleDraws320ms`,
        );
    }
}

// 2-4. Aim icon center, diagonal multi-sweep, 60ms rapid oscillation
for (const [name, maxIconStep] of [
    ["aimIconCenter", 8],
    ["diagonalMultiSweep", 10],
    ["rapidOscillation60ms", 10],
]) {
    const obj = s[name];
    check(Boolean(obj), `[MISSING] scenarios.${name}`);
    if (!obj) continue;
    const objScale = cadenceScale(obj, name);
    checkTimingBreakdown(obj, name);
    checkRange(
        obj.onsetMs,
        1,
        Math.round(95 + 35 * (objScale - 1)),
        `${name}.onsetMs`,
    );
    checkRange(obj.t98FromOnsetMs, 220, 290, `${name}.t98FromOnsetMs`);
    if (baseT98 !== null && typeof obj.t98FromOnsetMs === "number") {
        check(
            Math.abs(obj.t98FromOnsetMs - baseT98) <= 25,
            `[FAIL] ${name}.t98FromOnsetMs=${obj.t98FromOnsetMs} deviates >25ms from directBaseline=${baseT98}`,
        );
    }
    checkRange(obj.finalWidthPt, 307.5, 308.5, `${name}.finalWidthPt`);
    checkRange(
        obj.maxSingleFrameWidthJumpPt,
        0.5,
        16,
        `${name}.maxSingleFrameWidthJumpPt`,
    );
    checkRange(
        obj.wrongWayFramesAfterOnset,
        0,
        0,
        `${name}.wrongWayFramesAfterOnset`,
    );
    checkRange(obj.transitionStarts, 1, 1, `${name}.transitionStarts`);
    checkRange(obj.transitionCancels, 0, 0, `${name}.transitionCancels`);
    checkRange(obj.waapiWidthStarts, 0, 0, `${name}.waapiWidthStarts`);
    checkRange(obj.totalWidthDrivers, 1, 1, `${name}.totalWidthDrivers`);
    checkRange(obj.maxIconStepPt, 0, maxIconStep, `${name}.maxIconStepPt`);
    checkRange(obj.maxOverlapPt, 0, 0.25, `${name}.maxOverlapPt`);
    checkRange(obj.maxOverflowPt, 0, 0.25, `${name}.maxOverflowPt`);
    checkRange(obj.sameFrameDrawCount, 8, 120, `${name}.sameFrameDrawCount`);
    checkRange(obj.maxGlWidthLagPt, 0, 0.1, `${name}.maxGlWidthLagPt`);
    checkRange(
        obj.maxSameFrameGlDiffPt,
        0,
        0.25,
        `${name}.maxSameFrameGlDiffPt`,
    );
    checkRange(obj.reallocs, 0, 1, `${name}.reallocs`);
}

// 5. Edge wiggle + First/Middle/Last 2->3 + Shrink 3->2 (wide & narrow)
const wig = s.edgeWiggle;
const wigScale = cadenceScale(wig, "edgeWiggle");
checkTimingBreakdown(wig, "edgeWiggle", { requireLaterEffectiveInput: true });
checkRange(wig?.finalWidthPt, 307.5, 308.5, "edgeWiggle.finalWidthPt");
checkRange(
    wig?.t98FromOnsetMs,
    210,
    Math.round(290 + 65 * (wigScale - 1)),
    "edgeWiggle.t98FromOnsetMs",
);
checkRange(wig?.t98FromInputMs, 260, 405, "edgeWiggle.t98FromInputMs");
checkRange(wig?.t98FromLastInputMs, 220, 360, "edgeWiggle.t98FromLastInputMs");
checkRange(
    wig?.maxSingleFrameWidthJumpPt,
    0.5,
    16,
    "edgeWiggle.maxSingleFrameWidthJumpPt",
);
checkRange(
    wig?.wrongWayFramesAfterOnset,
    0,
    0,
    "edgeWiggle.wrongWayFramesAfterOnset",
);
checkRange(wig?.maxIconStepPt, 0, 8, "edgeWiggle.maxIconStepPt");
checkRange(wig?.maxOverlapPt, 0, 0.25, "edgeWiggle.maxOverlapPt");
checkRange(wig?.maxOverflowPt, 0, 0.25, "edgeWiggle.maxOverflowPt");
checkRange(wig?.sameFrameDrawCount, 8, 120, "edgeWiggle.sameFrameDrawCount");
checkRange(wig?.maxGlWidthLagPt, 0, 0.1, "edgeWiggle.maxGlWidthLagPt");

for (const [name, expectedW] of [
    ["expand2to3Last", 236],
    ["expand2to3First", 236],
    ["expand2to3Middle", 236],
    ["shrink3to2", 164],
    ["narrowShrink3to2", 160],
]) {
    const obj = s[name];
    check(Boolean(obj), `[MISSING] scenarios.${name}`);
    if (!obj) continue;
    checkRange(
        obj.finalWidthPt,
        expectedW - 0.5,
        expectedW + 0.5,
        `${name}.finalWidthPt`,
    );
    checkRange(obj.t98FromOnsetMs, 220, 295, `${name}.t98FromOnsetMs`);
    checkRange(
        obj.maxSingleFrameWidthJumpPt,
        0.5,
        16,
        `${name}.maxSingleFrameWidthJumpPt`,
    );
    checkRange(obj.maxIconStepPt, 0, 10, `${name}.maxIconStepPt`);
    checkRange(obj.maxOverlapPt, 0, 0.25, `${name}.maxOverlapPt`);
    checkRange(obj.maxOverflowPt, 0, 0.25, `${name}.maxOverflowPt`);
    checkRange(obj.sameFrameDrawCount, 8, 120, `${name}.sameFrameDrawCount`);
    checkRange(obj.maxGlWidthLagPt, 0, 0.1, `${name}.maxGlWidthLagPt`);
    checkRange(
        obj.maxSameFrameGlDiffPt,
        0,
        0.25,
        `${name}.maxSameFrameGlDiffPt`,
    );
    checkRange(obj.reallocs, 0, 2, `${name}.reallocs`);
}

// 6. Mid-expand exit & re-enter
const mid = s.midExpandExitAndReenter;
check(
    mid?.retractedCleanly === true,
    "[FAIL] midExpandExitAndReenter.retractedCleanly !== true",
);
checkRange(
    mid?.finalWidthPt,
    307.5,
    308.5,
    "midExpandExitAndReenter.finalWidthPt",
);
checkRange(
    mid?.maxSingleFrameWidthJumpPt,
    0.5,
    16,
    "midExpandExitAndReenter.maxSingleFrameWidthJumpPt",
);
checkRange(mid?.maxIconStepPt, 0, 10, "midExpandExitAndReenter.maxIconStepPt");
checkRange(mid?.maxOverlapPt, 0, 0.25, "midExpandExitAndReenter.maxOverlapPt");
checkRange(
    mid?.maxOverflowPt,
    0,
    0.25,
    "midExpandExitAndReenter.maxOverflowPt",
);
checkRange(
    mid?.sameFrameDrawCount,
    8,
    120,
    "midExpandExitAndReenter.sameFrameDrawCount",
);
checkRange(
    mid?.maxGlWidthLagPt,
    0,
    0.1,
    "midExpandExitAndReenter.maxGlWidthLagPt",
);

// 7. Early release, immediate re-grab, Escape (active + pre-threshold), pointer cancels, async rollback
const g7 = s.earlyReleaseRegrabEscapeRollback;
checkEq(
    g7?.earlyRelease?.committedCommand,
    "dock",
    "earlyRelease.committedCommand",
);
check(
    g7?.earlyRelease?.noShrinkFlash === true,
    "[FAIL] earlyRelease.noShrinkFlash !== true",
);
checkRange(
    g7?.earlyRelease?.landingBtnWidthAt130ms,
    58,
    62,
    "earlyRelease.landingBtnWidthAt130ms",
);
checkRange(
    g7?.earlyRelease?.finalWidthPt,
    307.5,
    308.5,
    "earlyRelease.finalWidthPt",
);
checkRange(
    g7?.earlyRelease?.maxSingleFrameWidthJumpPt,
    0.5,
    16,
    "earlyRelease.maxSingleFrameWidthJumpPt",
);
checkRange(
    g7?.earlyRelease?.maxIconStepPt,
    0,
    10,
    "earlyRelease.maxIconStepPt",
);
checkRange(
    g7?.earlyRelease?.maxOverlapPt,
    0,
    0.25,
    "earlyRelease.maxOverlapPt",
);
checkRange(
    g7?.earlyRelease?.maxOverflowPt,
    0,
    0.25,
    "earlyRelease.maxOverflowPt",
);
checkRange(
    g7?.earlyRelease?.sameFrameDrawCount,
    8,
    120,
    "earlyRelease.sameFrameDrawCount",
);
checkRange(
    g7?.earlyRelease?.maxGlWidthLagPt,
    0,
    0.1,
    "earlyRelease.maxGlWidthLagPt",
);
check(g7?.immediateRegrabOk === true, "[FAIL] immediateRegrabOk !== true");
check(
    g7?.activeEsc?.activeTagBeforeEsc === "BODY",
    `[FAIL] activeEsc.activeTagBeforeEsc=${g7?.activeEsc?.activeTagBeforeEsc}`,
);
check(
    g7?.activeEsc?.previewBeforeEsc === true,
    "[FAIL] activeEsc.previewBeforeEsc !== true",
);
check(
    g7?.activeEsc?.previewAfterEsc === false,
    "[FAIL] activeEsc.previewAfterEsc !== false",
);
checkRange(
    g7?.activeEsc?.commandsCommitted,
    0,
    0,
    "activeEsc.commandsCommitted",
);
checkRange(
    g7?.activeEsc?.restoredDockWidthPt,
    235.5,
    236.5,
    "activeEsc.restoredDockWidthPt",
);
check(g7?.preEscSuppressed === true, "[FAIL] preEscSuppressed !== true");
check(g7?.nextClickWorks === true, "[FAIL] nextClickWorks !== true");
check(g7?.keyboardClickWorks === true, "[FAIL] keyboardClickWorks !== true");
check(
    g7?.outsideWindowCancelOk === true,
    "[FAIL] outsideWindowCancelOk !== true",
);
check(g7?.lostCaptureCancelOk === true, "[FAIL] lostCaptureCancelOk !== true");
check(g7?.innerBlurIgnoredOk === true, "[FAIL] innerBlurIgnoredOk !== true");
check(
    g7?.windowBlurActiveCancelOk === true,
    "[FAIL] windowBlurActiveCancelOk !== true",
);
check(
    g7?.windowBlurPreThresholdOk === true,
    "[FAIL] windowBlurPreThresholdOk !== true",
);
check(
    g7?.windowBlurTouchHoldOk === true,
    "[FAIL] windowBlurTouchHoldOk !== true",
);
check(
    g7?.pageHideActiveSyncCancelOk === true,
    "[FAIL] pageHideActiveSyncCancelOk !== true",
);
check(
    g7?.pageHidePreAndTouchOk === true,
    "[FAIL] pageHidePreAndTouchOk !== true",
);
check(
    g7?.asyncRollback?.passed === true,
    "[FAIL] asyncRollback.passed !== true",
);
checkEq(
    g7?.asyncRollback?.revertedIds,
    ["agent", "app-center", "settings"],
    "asyncRollback.revertedIds",
);
checkRange(
    g7?.asyncRollback?.finalWidthPt,
    235.5,
    236.5,
    "asyncRollback.finalWidthPt",
);
checkRange(
    g7?.asyncRollback?.maxSingleFrameWidthJumpPt,
    0.5,
    16,
    "asyncRollback.maxSingleFrameWidthJumpPt",
);
checkRange(
    g7?.asyncRollback?.maxIconStepPt,
    0,
    10,
    "asyncRollback.maxIconStepPt",
);
checkRange(
    g7?.asyncRollback?.maxOverlapPt,
    0,
    0.25,
    "asyncRollback.maxOverlapPt",
);
checkRange(
    g7?.asyncRollback?.maxOverflowPt,
    0,
    0.25,
    "asyncRollback.maxOverflowPt",
);
checkRange(
    g7?.asyncRollback?.sameFrameDrawCount,
    6,
    120,
    "asyncRollback.sameFrameDrawCount",
);
checkRange(
    g7?.asyncRollback?.maxGlWidthLagPt,
    0,
    0.1,
    "asyncRollback.maxGlWidthLagPt",
);

// 8. Concurrent add/remove + 4 Chained mutations (multi-interval 60/120/180ms) + Keyboard
const g8 = s.concurrentAndKeyboard;
for (const [name, expectedW] of [
    ["add2to4", 308],
    ["rem4to2", 164],
]) {
    const obj = g8?.[name];
    check(Boolean(obj), `[MISSING] concurrentAndKeyboard.${name}`);
    if (!obj) continue;
    const scale = cadenceScale(obj, name);
    checkRange(
        obj.finalWidthPt,
        expectedW - 0.5,
        expectedW + 0.5,
        `${name}.finalWidthPt`,
    );
    checkRange(obj.t98FromOnsetMs, 220, 295, `${name}.t98FromOnsetMs`);
    checkRange(
        obj.maxSingleFrameWidthJumpPt,
        0.5,
        +(16 * scale).toFixed(2),
        `${name}.maxSingleFrameWidthJumpPt`,
    );
    checkRange(
        obj.maxIconStepPt,
        0,
        +(9 * scale).toFixed(2),
        `${name}.maxIconStepPt`,
    );
    checkRange(obj.maxOverlapPt, 0, 0.25, `${name}.maxOverlapPt`);
    checkRange(obj.maxOverflowPt, 0, 0.25, `${name}.maxOverflowPt`);
    checkRange(
        obj.sameFrameDrawCount,
        Math.max(4, Math.round(12 / scale)),
        120,
        `${name}.sameFrameDrawCount`,
    );
    checkRange(obj.maxGlWidthLagPt, 0, 0.1, `${name}.maxGlWidthLagPt`);
    checkRange(
        obj.maxSameFrameGlDiffPt,
        0,
        0.25,
        `${name}.maxSameFrameGlDiffPt`,
    );
}

// Tuple: [name, expectedW, expectedIds, maxIconStep60Hz, maxWJump60Hz, minDraws60Hz]
const chainSpecs = [
    ["chain3to2to3", 236, ["notes", "agent", "app-center"], 10, 12, 10],
    ["chain3to2to3_60ms", 236, ["notes", "agent", "app-center"], 10, 12, 5],
    ["chain3to2to3_180ms", 236, ["notes", "agent", "app-center"], 10, 12, 12],
    ["chain2to4to3", 236, ["agent", "app-center", "settings"], 9, 16, 10],
    ["chain2to4to3_60ms", 236, ["agent", "app-center", "settings"], 9, 16, 10],
    ["chain2to3to3", 236, ["agent", "app-center", "notes"], 10, 12, 10],
    ["chain4to3to2", 164, ["agent", "app-center"], 10, 14, 10],
];
for (const [
    name,
    expectedW,
    expectedIds,
    maxStep60,
    maxWJump60,
    minDraws60,
] of chainSpecs) {
    const obj = g8?.[name];
    check(Boolean(obj), `[MISSING] concurrentAndKeyboard.${name}`);
    if (!obj) continue;
    const scale = cadenceScale(obj, name);
    checkEq(obj.finalIds, expectedIds, `${name}.finalIds`);
    checkRange(
        obj.finalWidthPt,
        expectedW - 0.5,
        expectedW + 0.5,
        `${name}.finalWidthPt`,
    );
    checkRange(
        obj.maxSingleFrameWidthJumpPt,
        0.5,
        +(maxWJump60 * scale).toFixed(2),
        `${name}.maxSingleFrameWidthJumpPt`,
    );
    checkRange(
        obj.maxIconStepPt,
        0,
        +(maxStep60 * scale).toFixed(2),
        `${name}.maxIconStepPt`,
    );
    checkRange(obj.maxOverlapPt, 0, 0.25, `${name}.maxOverlapPt`);
    checkRange(obj.maxOverflowPt, 0, 0.25, `${name}.maxOverflowPt`);
    checkRange(
        obj.sameFrameDrawCount,
        Math.max(3, Math.round(minDraws60 / scale)),
        140,
        `${name}.sameFrameDrawCount`,
    );
    checkRange(obj.maxGlWidthLagPt, 0, 0.1, `${name}.maxGlWidthLagPt`);
    checkRange(
        obj.maxSameFrameGlDiffPt,
        0,
        0.25,
        `${name}.maxSameFrameGlDiffPt`,
    );
}

const kb = g8?.keyboard;
checkEq(
    kb?.kbOrderLeft,
    ["agent", "settings", "app-center"],
    "keyboard.kbOrderLeft",
);
checkEq(kb?.kbFocusLeft, "settings", "keyboard.kbFocusLeft");
checkEq(kb?.kbFocusUp, "settings", "keyboard.kbFocusUp");
checkEq(kb?.kbFocusDown, "settings", "keyboard.kbFocusDown");
checkEq(
    kb?.kbOrderDown,
    ["agent", "app-center", "settings"],
    "keyboard.kbOrderDown",
);
checkRange(kb?.downFinalWidthPt, 235.5, 236.5, "keyboard.downFinalWidthPt");
checkRange(kb?.downMaxIconStepPt, 0, 10, "keyboard.downMaxIconStepPt");
checkRange(kb?.downMaxOverlapPt, 0, 0.25, "keyboard.downMaxOverlapPt");
checkRange(kb?.downMaxOverflowPt, 0, 0.25, "keyboard.downMaxOverflowPt");
checkRange(kb?.downMaxGlLagPt, 0, 0.1, "keyboard.downMaxGlLagPt");

// 9. Bounds, tier switch, A11y restore, WebGL context recovery
const g9 = s.boundsTierA11yRecovery;
checkRange(g9?.emptyW, 91.5, 92.5, "bounds.emptyW");
checkRange(g9?.oneW, 91.5, 92.5, "bounds.oneW");
checkRange(g9?.wide8W, 595.5, 596.5, "bounds.wide8W");
check(g9?.wideFullRejected === true, "[FAIL] bounds.wideFullRejected !== true");
checkRange(g9?.narrow3W, 227.5, 228.5, "bounds.narrow3W");
checkRange(g9?.narrow4W, 295.5, 296.5, "bounds.narrow4W");
check(
    g9?.narrowFullRejected === true,
    "[FAIL] bounds.narrowFullRejected !== true",
);
check(
    g9?.glassMidDragRT === null,
    `[FAIL] bounds.glassMidDragRT=${g9?.glassMidDragRT} expected null`,
);
checkRange(g9?.drawsDuringRT, 0, 0, "bounds.drawsDuringRT");
checkRange(g9?.restoredW, 235.5, 236.5, "bounds.restoredW");
checkRange(g9?.restoredGlW, 235.5, 236.5, "bounds.restoredGlW");
checkRange(Math.abs(g9?.restoredLagPt ?? 999), 0, 0.25, "bounds.restoredLagPt");
checkRange(g9?.idleDrawsAfterRestore, 0, 0, "bounds.idleDrawsAfterRestore");
check(
    g9?.ctxLostGlass === null,
    `[FAIL] bounds.ctxLostGlass=${g9?.ctxLostGlass} expected null`,
);
check(
    g9?.ctxRestoredGlass === "webgl",
    `[FAIL] bounds.ctxRestoredGlass=${g9?.ctxRestoredGlass} expected webgl`,
);

// 10. Settle edge cases (CSS computed transition, supported narrow hit-tests, 220px stress recovery, bounce, reduceMotion no-replay)
const se = s.settleEdgeCases;
check(Boolean(se), "[MISSING] scenarios.settleEdgeCases");
if (se) {
    checkEq(
        se.computedTransition?.property,
        "width",
        "settleEdgeCases.computedTransition.property",
    );
    checkEq(
        se.computedTransition?.duration,
        "0.3s",
        "settleEdgeCases.computedTransition.duration",
    );
    const tf = se.computedTransition?.timingFunction ?? "";
    check(
        tf === "ease-in-out" || tf.includes("0.42, 0, 0.58, 1"),
        `[FAIL] settleEdgeCases.computedTransition.timingFunction=${tf}`,
    );
    for (const widthKey of ["320", "360", "375"]) {
        const nw = se.supportedNarrow?.[widthKey];
        check(
            Boolean(nw),
            `[MISSING] settleEdgeCases.supportedNarrow.${widthKey}`,
        );
        if (!nw) continue;
        checkRange(
            nw.dockW,
            295.5,
            296.5,
            `settleEdgeCases.supportedNarrow.${widthKey}.dockW`,
        );
        checkRange(
            nw.maxClipPt,
            0,
            0.25,
            `settleEdgeCases.supportedNarrow.${widthKey}.maxClipPt`,
        );
        check(
            nw.allHitTested === true,
            `[FAIL] settleEdgeCases.supportedNarrow.${widthKey}.allHitTested !== true`,
        );
        check(
            nw.allPointerClicked === true,
            `[FAIL] settleEdgeCases.supportedNarrow.${widthKey}.allPointerClicked !== true`,
        );
    }
    checkRange(se.clampedWidthPt, 120, 220, "settleEdgeCases.clampedWidthPt");
    checkRange(
        se.clampedElasticAfter160ms,
        0,
        0,
        "settleEdgeCases.clampedElasticAfter160ms",
    );
    reqNum(se.clampedIconClipPt, "settleEdgeCases.clampedIconClipPt");
    check(
        se.postRestoreHitTestOk === true,
        "[FAIL] settleEdgeCases.postRestoreHitTestOk !== true",
    );
    checkRange(
        se.bounceElasticAfter160ms,
        0,
        0,
        "settleEdgeCases.bounceElasticAfter160ms",
    );
    checkRange(
        se.bounceVacatedAfter160ms,
        0,
        0,
        "settleEdgeCases.bounceVacatedAfter160ms",
    );
    checkRange(
        se.bounceFinalWidthPt,
        235.5,
        236.5,
        "settleEdgeCases.bounceFinalWidthPt",
    );
    check(
        se.reduceMotionNoReplayOk === true,
        `[FAIL] settleEdgeCases.reduceMotionNoReplayOk !== true (${JSON.stringify(se)})`,
    );
}

// 11. Screen-sync snapshot validity (non-zero valid DOM & WebGL widths matching within 0.5pt)
const snaps = s.screenSyncSnaps;
for (const [k, minW, maxW] of [
    ["settled-3slot", 235.5, 236.5],
    ["direct-150ms", 240, 308.5],
    ["osc-150ms", 240, 308.5],
]) {
    const snap = snaps?.[k];
    check(Boolean(snap), `[MISSING] screenSyncSnaps.${k}`);
    if (!snap) continue;
    const dw = reqNum(snap.dockW, `screenSyncSnaps.${k}.dockW`);
    const gw = reqNum(snap.glW, `screenSyncSnaps.${k}.glW`);
    checkRange(dw, minW, maxW, `screenSyncSnaps.${k}.dockW`);
    checkRange(gw, minW, maxW, `screenSyncSnaps.${k}.glW`);
    if (dw !== null && gw !== null) {
        check(
            Math.abs(gw - dw) <= 0.5,
            `[FAIL] screenSyncSnaps.${k}: |glW(${gw}) - dockW(${dw})|=${Math.abs(gw - dw).toFixed(2)} > 0.5pt`,
        );
    }
}

// 12. Optional native macOS 27 active-drag fit verification
if (fitPath && fs.existsSync(fitPath)) {
    const fit = JSON.parse(fs.readFileSync(fitPath, "utf8"));
    const runs = fit.runs ?? [];
    for (const expectedName of [
        "slow_drag_in_expand",
        "slow_drag_out_shrink",
        "fast_drag_in_expand",
        "fast_drag_out_shrink",
    ]) {
        const r = runs.find((entry) => entry.name === expectedName);
        const fitRmse = r?.fitEaseInOut?.rmsePct ?? 100;
        const fixed300 = r?.rmseFixed300Pct ?? 100;
        check(
            Boolean(r) && fitRmse <= 3 && fixed300 <= 6,
            `[FAIL] nativeFit[${expectedName}]: fitEaseInOut rmse=${fitRmse.toFixed(2)}% <= 3%, fixed300=${fixed300.toFixed(2)}% <= 6%`,
        );
    }
}

if (failures.length > 0) {
    console.error(
        `[ASSERT_FAIL] ${verifyPath} failed ${failures.length} Stage 1B dynamic assertion(s):`,
    );
    for (const f of failures) console.error("  " + f);
    process.exit(1);
}

console.log(
    `[ASSERT_PASS] ${verifyPath}: all Stage 1B dynamic acceptance assertions passed.`,
);
