#!/usr/bin/env node
/**
 * Negative-mutation self-test for assert-dynamic-metrics.mjs.
 * Injects 15 deliberate faults (8 core + 4 blind-spot + blur-leak / jank-60hz / narrow-360-hit)
 * into a passing verification JSON and asserts EVERY mutation is rejected with exit !== 0.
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
const base = JSON.parse(fs.readFileSync(passingJsonPath, "utf8"));

const mutations = [
    // 8 core regression checks
    [
        "missing-field",
        (d) => {
            delete d.scenarios.directBaseline.t98MeanMs;
        },
    ],
    [
        "duration-1500ms",
        (d) => {
            d.scenarios.rapidOscillation60ms.t98FromOnsetMs = 1500;
        },
    ],
    [
        "wrong-kb-order",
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
        (d) => {
            d.scenarios.boundsTierA11yRecovery.restoredW = 308;
        },
    ],
    [
        "same-frame-gl-lag",
        (d) => {
            d.scenarios.rapidOscillation60ms.maxSameFrameGlDiffPt = 6.5;
        },
    ],
    [
        "chain-icon-jump",
        (d) => {
            d.scenarios.concurrentAndKeyboard.chain3to2to3.maxIconStepPt = 48.0;
        },
    ],
    [
        "chain-overlap",
        (d) => {
            d.scenarios.concurrentAndKeyboard.chain2to4to3.maxOverlapPt = 8.5;
        },
    ],
    [
        "chain-overflow",
        (d) => {
            d.scenarios.concurrentAndKeyboard.chain2to3to3.maxOverflowPt = 5.5;
        },
    ],
    // 4 newly closed blind-spot checks
    [
        "zero-same-frame-draws",
        (d) => {
            d.scenarios.rapidOscillation60ms.sameFrameDrawCount = 0;
        },
    ],
    [
        "zero-screen-snap-glW",
        (d) => {
            d.scenarios.screenSyncSnaps["direct-150ms"].glW = 0;
        },
    ],
    [
        "chain-width-jump-144pt",
        (d) => {
            d.scenarios.concurrentAndKeyboard.chain2to4to3.maxSingleFrameWidthJumpPt = 144;
        },
    ],
    [
        "clamped-width-zero",
        (d) => {
            d.scenarios.settleEdgeCases.clampedWidthPt = 0;
        },
    ],
    // 3 additional guards: window-blur leak, 60Hz jank masquerading as 30Hz, supported 360px hit-test fail
    [
        "blur-gesture-leak",
        (d) => {
            d.scenarios.earlyReleaseRegrabEscapeRollback.windowBlurActiveCancelOk = false;
        },
    ],
    [
        "janky-60hz-frame-drop",
        (d) => {
            d.scenarios.rapidOscillation60ms.frameMedianMs = 16.7;
            d.scenarios.rapidOscillation60ms.frameP95Ms = 45.0;
            d.scenarios.rapidOscillation60ms.frameMeanMs = 28.0;
        },
    ],
    [
        "narrow-360-hit-fail",
        (d) => {
            d.scenarios.settleEdgeCases.supportedNarrow["360"].allHitTested =
                false;
        },
    ],
];

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "lg-dyn-neg-"));
try {
    for (const [name, mutate] of mutations) {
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
        const reason =
            (res.stderr || "").trim().split("\n")[1]?.trim() || "(rejected)";
        console.log(
            `[NEG_TEST_OK] "${name}" rejected (exit=${res.status}): ${reason}`,
        );
    }
    console.log(
        `[NEG_TEST_ALL_PASS] All ${mutations.length} negative mutations rejected cleanly.`,
    );
} finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
}
