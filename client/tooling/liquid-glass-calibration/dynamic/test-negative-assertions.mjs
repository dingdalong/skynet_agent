#!/usr/bin/env node
/**
 * Negative-mutation self-test for assert-dynamic-metrics.mjs.
 * 1) Verifies the unmutated baseline PASSES assert-dynamic-metrics.mjs first (exit 0).
 * 2) Injects 22 deliberate faults into cloned copies of the passing baseline and verifies
 *    EVERY mutation is rejected (exit !== 0) specifically for its targeted metric.
 *
 * Usage: node test-negative-assertions.mjs <passing_verify_json>
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const passingJsonPath = process.argv[2];
if (!passingJsonPath) {
    console.error(
        "Usage: node test-negative-assertions.mjs <passing_verify_json>",
    );
    process.exit(2);
}

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const assertScript = path.join(scriptDir, "assert-dynamic-metrics.mjs");

// Step 0: Unmutated baseline MUST pass before testing any mutation!
const baseRes = spawnSync(process.execPath, [assertScript, passingJsonPath], {
    encoding: "utf8",
});
if (baseRes.status !== 0) {
    console.error(
        `[NEG_TEST_BROKEN] Unmutated baseline failed before mutation testing (exit=${baseRes.status}):\n${baseRes.stderr || baseRes.stdout}`,
    );
    process.exit(1);
}
console.log(
    `[NEG_TEST_BASELINE_OK] Unmutated baseline passed: ${(baseRes.stdout || "").trim()}`,
);

const base = JSON.parse(fs.readFileSync(passingJsonPath, "utf8"));

const mutations = [
    // 8 core regression checks
    [
        "missing-field",
        /\[MISSING\] directBaseline\.t98MeanMs/,
        (d) => {
            delete d.scenarios.directBaseline.t98MeanMs;
        },
    ],
    [
        "duration-1500ms",
        /rapidOscillation60ms\.t98FromOnsetMs=1500/,
        (d) => {
            d.scenarios.rapidOscillation60ms.t98FromOnsetMs = 1500;
        },
    ],
    [
        "wrong-kb-order",
        /keyboard\.kbOrderLeft=/,
        (d) => {
            d.scenarios.concurrentAndKeyboard.keyboard.kbOrderLeft = [
                "agent",
                "app-center",
                "settings",
            ];
        },
    ],
    [
        "wrong-a11y-width",
        /bounds\.restoredW=308/,
        (d) => {
            d.scenarios.boundsTierA11yRecovery.restoredW = 308;
        },
    ],
    [
        "same-frame-gl-lag",
        /rapidOscillation60ms\.maxSameFrameGlDiffPt=6\.5/,
        (d) => {
            d.scenarios.rapidOscillation60ms.maxSameFrameGlDiffPt = 6.5;
        },
    ],
    [
        "chain-icon-jump",
        /chain3to2to3\.maxIconStepPt=48/,
        (d) => {
            d.scenarios.concurrentAndKeyboard.chain3to2to3.maxIconStepPt = 48.0;
        },
    ],
    [
        "chain-overlap",
        /chain2to4to3\.maxOverlapPt=8\.5/,
        (d) => {
            d.scenarios.concurrentAndKeyboard.chain2to4to3.maxOverlapPt = 8.5;
        },
    ],
    [
        "chain-overflow",
        /chain2to3to3\.maxOverflowPt=5\.5/,
        (d) => {
            d.scenarios.concurrentAndKeyboard.chain2to3to3.maxOverflowPt = 5.5;
        },
    ],
    // 4 closed blind-spot checks
    [
        "zero-same-frame-draws",
        /rapidOscillation60ms\.sameFrameDrawCount=0/,
        (d) => {
            d.scenarios.rapidOscillation60ms.sameFrameDrawCount = 0;
        },
    ],
    [
        "zero-screen-snap-glW",
        /screenSyncSnaps\.direct-150ms\.glW=0/,
        (d) => {
            d.scenarios.screenSyncSnaps["direct-150ms"].glW = 0;
        },
    ],
    [
        "chain-width-jump-144pt",
        /chain2to4to3\.maxSingleFrameWidthJumpPt=144/,
        (d) => {
            d.scenarios.concurrentAndKeyboard.chain2to4to3.maxSingleFrameWidthJumpPt = 144;
        },
    ],
    [
        "clamped-width-zero",
        /settleEdgeCases\.clampedWidthPt=0/,
        (d) => {
            d.scenarios.settleEdgeCases.clampedWidthPt = 0;
        },
    ],
    // 3 interaction/cadence guards
    [
        "blur-gesture-leak",
        /windowBlurActiveCancelOk !== true/,
        (d) => {
            d.scenarios.earlyReleaseRegrabEscapeRollback.windowBlurActiveCancelOk = false;
        },
    ],
    [
        "janky-60hz-frame-drop",
        /rapidOscillation60ms\.frameP95Ms=45 > 28ms jank ceiling/,
        (d) => {
            d.scenarios.rapidOscillation60ms.frameMedianMs = 16.7;
            d.scenarios.rapidOscillation60ms.frameP95Ms = 45.0;
            d.scenarios.rapidOscillation60ms.frameMeanMs = 28.0;
        },
    ],
    [
        "narrow-360-hit-fail",
        /settleEdgeCases\.supportedNarrow\.360\.allHitTested !== true/,
        (d) => {
            d.scenarios.settleEdgeCases.supportedNarrow["360"].allHitTested =
                false;
        },
    ],
    // 3 timing-breakdown guards (first-input, last-effective-input, pre-input setup wait)
    [
        "edge-wiggle-t98-from-input",
        /edgeWiggle\.t98FromInputMs=420 outside \[260, 405\]/,
        (d) => {
            const w = d.scenarios.edgeWiggle;
            w.t98AtMs = +(w.firstInputAtMs + 420).toFixed(1);
            w.t98FromInputMs = 420;
            w.t98FromLastInputMs = +(
                w.t98AtMs - w.lastEffectiveInputAtMs
            ).toFixed(1);
            w.t98FromOnsetMs = +(w.t98AtMs - w.onsetAtMs).toFixed(1);
        },
    ],
    [
        "edge-wiggle-t98-from-last-input",
        /edgeWiggle\.t98FromLastInputMs=375 outside \[220, 360\]/,
        (d) => {
            const w = d.scenarios.edgeWiggle;
            w.lastEffectiveInputAtMs = +(w.t98AtMs - 375).toFixed(1);
            w.t98FromLastInputMs = 375;
        },
    ],
    [
        "missing-pre-input-wait",
        /\[MISSING\] edgeWiggle\.preInputWaitMs/,
        (d) => {
            delete d.scenarios.edgeWiggle.preInputWaitMs;
        },
    ],
    // 4 edgeWiggle brief-vs-final onset separation & hidden-delay guards
    [
        "edge-wiggle-onset-leaked-before-last-input",
        /edgeWiggle\.onsetAtMs\([^)]+\) <= lastEffectiveInputAtMs/,
        (d) => {
            const w = d.scenarios.edgeWiggle;
            w.onsetAtMs = +(w.firstInputAtMs + 28).toFixed(1);
            w.onsetMs = +(w.onsetAtMs - w.firstInputAtMs).toFixed(1);
            w.onsetFromLastInputMs = +(
                w.onsetAtMs - w.lastEffectiveInputAtMs
            ).toFixed(1);
            w.t98FromOnsetMs = +(w.t98AtMs - w.onsetAtMs).toFixed(1);
        },
    ],
    [
        "edge-wiggle-initial-onset-after-last-input",
        /edgeWiggle\.initialOnsetAtMs\([^)]+\) outside \[firstInputAtMs/,
        (d) => {
            const w = d.scenarios.edgeWiggle;
            w.initialWiggleExceededHalfPt = true;
            w.initialPeakDeltaPt = 1.2;
            w.initialOnsetAtMs = +(w.lastEffectiveInputAtMs + 20).toFixed(1);
        },
    ],
    [
        "edge-wiggle-missing-width-at-last-input",
        /\[MISSING\] edgeWiggle\.widthAtLastEffectiveInputPt/,
        (d) => {
            delete d.scenarios.edgeWiggle.widthAtLastEffectiveInputPt;
        },
    ],
    [
        "edge-wiggle-hidden-start-delay-after-last-input",
        /edgeWiggle\.t98FromLastInputMs=370 outside \[220, 360\]/,
        (d) => {
            const w = d.scenarios.edgeWiggle;
            // True motion duration stays healthy (266ms <= 290ms), but onset stalled 104ms after last input:
            // overall response latency assertions MUST still reject it!
            w.onsetAtMs = +(w.lastEffectiveInputAtMs + 104).toFixed(1);
            w.t98AtMs = +(w.lastEffectiveInputAtMs + 370).toFixed(1);
            w.onsetMs = +(w.onsetAtMs - w.firstInputAtMs).toFixed(1);
            w.onsetFromLastInputMs = 104;
            w.t98FromInputMs = +(w.t98AtMs - w.firstInputAtMs).toFixed(1);
            w.t98FromLastInputMs = 370;
            w.t98FromOnsetMs = 266;
        },
    ],
];

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "lg-dyn-neg-"));
try {
    for (const [name, expectedPattern, mutate] of mutations) {
        const clone = structuredClone(base);
        mutate(clone);
        const f = path.join(tmpDir, `${name}.json`);
        fs.writeFileSync(f, JSON.stringify(clone));
        const res = spawnSync(process.execPath, [assertScript, f], {
            encoding: "utf8",
        });
        if (res.status === 0) {
            console.error(
                `[NEG_TEST_BROKEN] Mutation "${name}" unexpectedly PASSED!`,
            );
            process.exit(1);
        }
        const stderr = res.stderr || "";
        if (!expectedPattern.test(stderr)) {
            console.error(
                `[NEG_TEST_BROKEN] Mutation "${name}" failed for UNEXPECTED reason!\nExpected: ${expectedPattern}\nActual stderr:\n${stderr}`,
            );
            process.exit(1);
        }
        const matchedLine =
            stderr
                .trim()
                .split("\n")
                .find((line) => expectedPattern.test(line))
                ?.trim() || "(matched)";
        console.log(
            `[NEG_TEST_OK] "${name}" rejected for targeted metric (exit=${res.status}): ${matchedLine}`,
        );
    }
    console.log(
        `[NEG_TEST_ALL_PASS] Baseline passed + all ${mutations.length} targeted negative mutations rejected cleanly.`,
    );
} finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
}
