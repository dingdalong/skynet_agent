import fs from "node:fs";
import fsp from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import {
    analyzeComparisonRun,
    contrastRatioRgb,
    decodePng,
    encodePng,
    measureElementContrastFromImages,
    type DecodedPng,
} from "./report.ts";
import type {
    EngineSuiteResult,
    MeasuredElementGeometry,
    MeasuredPillGeometry,
} from "./scenes.tsx";

function makeSolidImage(
    width: number,
    height: number,
    rgb: readonly [number, number, number],
): DecodedPng {
    const data = new Uint8Array(width * height * 4);
    for (let i = 0; i < data.length; i += 4) {
        data[i] = rgb[0];
        data[i + 1] = rgb[1];
        data[i + 2] = rgb[2];
        data[i + 3] = 255;
    }
    return { width, height, data };
}

function fillRect(
    img: DecodedPng,
    x: number,
    y: number,
    w: number,
    h: number,
    rgb: readonly [number, number, number],
): void {
    for (let py = y; py < y + h; py++) {
        if (py < 0 || py >= img.height) continue;
        for (let px = x; px < x + w; px++) {
            if (px < 0 || px >= img.width) continue;
            const i = (py * img.width + px) * 4;
            img.data[i] = rgb[0];
            img.data[i + 1] = rgb[1];
            img.data[i + 2] = rgb[2];
            img.data[i + 3] = 255;
        }
    }
}

const SAMPLE_PILL: MeasuredPillGeometry = {
    id: "topbar-left",
    x: 10,
    y: 10,
    w: 100,
    h: 36,
    radius: 18,
};

const SAMPLE_TEXT: MeasuredElementGeometry = {
    id: "search-label",
    pillId: "topbar-left",
    role: "text",
    minContrast: 4.5,
    label: "搜索",
    x: 24,
    y: 18,
    w: 40,
    h: 16,
    fontSizePx: 13,
    computedColor: "rgb(0, 0, 0)",
};

describe("compare/report contrast engine & negative assertions", () => {
    it("round-trips PNG encode/decode losslessly and matches exact WCAG ratios", () => {
        const img = makeSolidImage(32, 24, [12, 34, 56]);
        fillRect(img, 4, 4, 10, 10, [240, 220, 180]);
        const decoded = decodePng(encodePng(img));
        expect(decoded.width).toBe(32);
        expect(decoded.height).toBe(24);
        expect(decoded.data).toEqual(img.data);

        // Black on white = 21:1; #767676 on white ≈ 4.54:1
        expect(contrastRatioRgb([0, 0, 0], [255, 255, 255])).toBeCloseTo(21, 2);
        expect(contrastRatioRgb([118, 118, 118], [255, 255, 255])).toBeCloseTo(
            4.54,
            1,
        );
        expect(contrastRatioRgb([128, 128, 128], [128, 128, 128])).toBeCloseTo(
            1.0,
            2,
        );
    });

    it("measures exact contrast on known solid & mixed split backgrounds without mean dilution", () => {
        const dpr = 2;
        const w = 320;
        const h = 140;

        // Fixed high-contrast mask: white background, black glyph block spanning x=52..124, y=40..64 (in 2x px)
        const maskImg = makeSolidImage(w, h, [255, 255, 255]);
        fillRect(maskImg, 52, 40, 72, 24, [0, 0, 0]);
        // Add a 1px semi-transparent anti-aliased fringe (gray 120) around the glyph that must be excluded
        fillRect(maskImg, 51, 39, 74, 1, [120, 120, 120]);
        fillRect(maskImg, 51, 64, 74, 1, [120, 120, 120]);

        // Case 1: Known solid #FFFFFF backdrop with #767676 text -> ~4.54:1 PASS
        const backdropSolid = makeSolidImage(w, h, [255, 255, 255]);
        const fullSolid = makeSolidImage(w, h, [255, 255, 255]);
        fillRect(fullSolid, 52, 40, 72, 24, [118, 118, 118]);

        const solidRes = measureElementContrastFromImages({
            fullImg: fullSolid,
            backdropImg: backdropSolid,
            maskImg,
            element: SAMPLE_TEXT,
            pill: SAMPLE_PILL,
            dpr,
        });
        expect(solidRes.comparable).toBe(true);
        expect(solidRes.maskCoreStrategy).toBe("eroded-1px");
        expect(solidRes.effectiveContrast).toBeCloseTo(4.54, 1);
        expect(solidRes.pass).toBe(true);

        // Case 2: Mixed split background (left half dark #181818, right half bright #FFFFFF) with dark text #101010.
        // Mean contrast would be > 10:1, but the left half fails catastrophically (~1.05:1) -> MUST FAIL and NOT be masked!
        const backdropSplit = makeSolidImage(w, h, [255, 255, 255]);
        fillRect(backdropSplit, 0, 0, 88, h, [24, 24, 24]);
        const fullSplit = decodePng(encodePng(backdropSplit));
        fillRect(fullSplit, 52, 40, 72, 24, [16, 16, 16]);

        const splitRes = measureElementContrastFromImages({
            fullImg: fullSplit,
            backdropImg: backdropSplit,
            maskImg,
            element: SAMPLE_TEXT,
            pill: SAMPLE_PILL,
            dpr,
        });
        expect(splitRes.comparable).toBe(true);
        expect(splitRes.meanContrast).toBeGreaterThan(8.0);
        expect(splitRes.effectiveContrast).toBeLessThan(1.3);
        expect(splitRes.pass).toBe(false);
    });

    it("detects near-invisible 1.05:1 text via fixed mask (never drops low-contrast glyphs)", () => {
        const dpr = 2;
        const w = 320;
        const h = 140;
        const maskImg = makeSolidImage(w, h, [255, 255, 255]);
        fillRect(maskImg, 54, 42, 60, 20, [0, 0, 0]);

        const backdropImg = makeSolidImage(w, h, [30, 30, 30]);
        const fullImg = makeSolidImage(w, h, [30, 30, 30]);
        fillRect(fullImg, 54, 42, 60, 20, [36, 36, 36]); // Almost identical to backdrop

        const res = measureElementContrastFromImages({
            fullImg,
            backdropImg,
            maskImg,
            element: SAMPLE_TEXT,
            pill: SAMPLE_PILL,
            dpr,
        });
        expect(res.comparable).toBe(true);
        expect(res.maskPixelCount).toBeGreaterThan(500);
        expect(res.effectiveContrast).toBeLessThan(1.2);
        expect(res.pass).toBe(false);
    });

    it("marks capture as non-comparable if hiding foreground changes glass material pixels", () => {
        const dpr = 2;
        const w = 320;
        const h = 140;
        const maskImg = makeSolidImage(w, h, [255, 255, 255]);
        fillRect(maskImg, 54, 42, 60, 20, [0, 0, 0]);

        const backdropImg = makeSolidImage(w, h, [220, 220, 220]);
        const fullImg = makeSolidImage(w, h, [180, 180, 180]); // Unmasked pill glass shifted by 40
        fillRect(fullImg, 54, 42, 60, 20, [0, 0, 0]);

        const res = measureElementContrastFromImages({
            fullImg,
            backdropImg,
            maskImg,
            element: SAMPLE_TEXT,
            pill: SAMPLE_PILL,
            dpr,
        });
        expect(res.comparable).toBe(false);
        expect(res.backdropShiftMae).toBeGreaterThan(30);
        expect(res.incomparableReason).toContain(
            "hiding-foreground-changed-glass-material",
        );
    });

    it("catches injected low contrast, geometry mismatch, fallback masquerade, software renderer, blank image, and missing samples", async () => {
        const tmpDir = await fsp.mkdtemp(
            path.join(os.tmpdir(), "compare-report-neg-"),
        );
        try {
            const snapDir = path.join(tmpDir, "web", "snaps");
            await fsp.mkdir(snapDir, { recursive: true });

            const w = 240;
            const h = 120;
            const dpr = 2;

            const maskImg = makeSolidImage(w, h, [255, 255, 255]);
            fillRect(maskImg, 54, 42, 40, 18, [0, 0, 0]);
            fs.writeFileSync(
                path.join(snapDir, "mask.png"),
                encodePng(maskImg),
            );

            // Low-contrast image
            const lowBack = makeSolidImage(w, h, [110, 110, 110]);
            fillRect(lowBack, 0, 0, 10, 10, [130, 130, 130]); // Non-blank variance
            const lowFull = decodePng(encodePng(lowBack));
            fillRect(lowFull, 54, 42, 40, 18, [130, 130, 130]);
            fs.writeFileSync(
                path.join(snapDir, "low-back.png"),
                encodePng(lowBack),
            );
            fs.writeFileSync(
                path.join(snapDir, "low-full.png"),
                encodePng(lowFull),
            );

            // Pure blank image
            const blank = makeSolidImage(w, h, [255, 255, 255]);
            fs.writeFileSync(path.join(snapDir, "blank.png"), encodePng(blank));

            const fakeEngine: EngineSuiteResult = {
                engine: "chromium",
                timestamp: new Date().toISOString(),
                env: {
                    engine: "chromium",
                    userAgent: "test",
                    dpr,
                    webgl1: true,
                    webgl2: true,
                    offscreenCanvas: true,
                    vendor: "Google",
                    renderer: "ANGLE (Google, SwiftShader Device)",
                    softwareRenderer: true, // Injected software renderer!
                    colorSpace: "sRGB",
                },
                liquidUiAvailable: false,
                liquidUiError: "missing",
                geometry: {
                    wide: {
                        viewportId: "wide",
                        width: w / dpr,
                        height: h / dpr,
                        pills: [SAMPLE_PILL],
                        elements: [SAMPLE_TEXT],
                    },
                    narrow: {
                        viewportId: "narrow",
                        width: w / dpr,
                        height: h / dpr,
                        pills: [SAMPLE_PILL],
                        elements: [SAMPLE_TEXT],
                    },
                },
                captures: [
                    // 1. Low contrast + geometry mismatch + fallback masquerade
                    {
                        sceneId: "forest-light",
                        sceneKind: "wallpaper",
                        appearance: "light",
                        viewportId: "wide",
                        width: w / dpr,
                        height: h / dpr,
                        sampleId: "a-35",
                        family: "A",
                        variant: "S1 default",
                        fullImage: "low-full.png",
                        backdropImage: "low-back.png",
                        maskImage: "mask.png",
                        webglActive: true,
                        fallbackReason: "simulated-fallback", // Masquerade!
                        canvasCount: 0, // Masquerade!
                        geometryDeltaMaxPx: 4.5, // Mismatch!
                    },
                    // 2. Blank image
                    {
                        sceneId: "coast-light",
                        sceneKind: "wallpaper",
                        appearance: "light",
                        viewportId: "wide",
                        width: w / dpr,
                        height: h / dpr,
                        sampleId: "a-35",
                        family: "A",
                        variant: "S1 default",
                        fullImage: "blank.png",
                        backdropImage: "blank.png",
                        maskImage: "mask.png",
                        webglActive: true,
                        fallbackReason: null,
                        canvasCount: 2,
                        geometryDeltaMaxPx: 0,
                    },
                ],
                fallbackChecks: [
                    {
                        sampleId: "a-35",
                        webglActive: true, // Masquerade!
                        fallbackDetected: false,
                        canvasCount: 1,
                        error: null,
                        snapshotImage: "blank.png",
                        remainingCanvasesAfterTeardown: 0,
                    },
                ],
                candidateAudits: [],
                benchmarks: [],
                workerLifecycle: {
                    created: 0,
                    terminated: 0,
                    activeAfterTeardown: 0,
                    activeAfterPagehide: 0,
                },
                teardownZeroLeakVerified: true,
            };

            const report = await analyzeComparisonRun({
                runDir: tmpDir,
                manifest: {
                    runId: "neg-test",
                    createdAt: new Date().toISOString(),
                    system: {},
                    liquidUi: {
                        available: false,
                        reason: "missing-artifact",
                        pin: { repo: "test", commit: "abc", license: "MIT" },
                        verifiedSha256: null,
                    },
                    engines: {
                        native: {
                            status: "skipped-no-screen-recording-permission",
                            capturedCount: 0,
                            expectedCount: 48,
                        },
                    },
                    triPartyComplete: true, // Deliberately false-positive manifest; report must override to false!
                },
                engineResults: [fakeEngine],
                generateCrops: false,
            });

            const codes = new Set(report.anomalies.map((a) => a.code));
            expect(report.triPartyComplete).toBe(false);
            expect(report.engines[0].perfEligible).toBe(false);
            expect(codes.has("SOFTWARE_RENDERER_IN_PERF")).toBe(true);
            expect(codes.has("FALLBACK_MASQUERADING_AS_WEBGL")).toBe(true);
            expect(codes.has("GEOMETRY_MISMATCH")).toBe(true);
            expect(codes.has("LOW_CONTRAST")).toBe(true);
            expect(codes.has("BLANK_OR_CORRUPT_IMAGE")).toBe(true);
            expect(codes.has("MISSING_SAMPLE")).toBe(true);
        } finally {
            await fsp.rm(tmpDir, { recursive: true, force: true });
        }
    });

    it("detects Candidate D regressions (idle redraws, frame-time spike, settings mismatch) and isolates held-out wallpaper results", async () => {
        const tmpDir = await fsp.mkdtemp(
            path.join(os.tmpdir(), "compare-report-cand-"),
        );
        try {
            const snapDir = path.join(tmpDir, "web", "snaps");
            await fsp.mkdir(snapDir, { recursive: true });
            const w = 240;
            const h = 120;
            const dpr = 2;

            const maskImg = makeSolidImage(w, h, [255, 255, 255]);
            fillRect(maskImg, 54, 42, 40, 18, [0, 0, 0]);
            fs.writeFileSync(
                path.join(snapDir, "mask.png"),
                encodePng(maskImg),
            );

            const back = makeSolidImage(w, h, [40, 40, 40]);
            fillRect(back, 0, 0, 10, 10, [60, 60, 60]);
            const passFull = decodePng(encodePng(back));
            fillRect(passFull, 54, 42, 40, 18, [245, 245, 245]); // High contrast PASS
            fs.writeFileSync(path.join(snapDir, "back.png"), encodePng(back));
            fs.writeFileSync(
                path.join(snapDir, "pass.png"),
                encodePng(passFull),
            );

            const engineRes: EngineSuiteResult = {
                engine: "wkwebview",
                timestamp: new Date().toISOString(),
                env: {
                    engine: "wkwebview",
                    userAgent: "test",
                    dpr,
                    webgl1: true,
                    webgl2: true,
                    offscreenCanvas: true,
                    vendor: "Apple",
                    renderer: "Apple GPU",
                    softwareRenderer: false,
                    colorSpace: "sRGB",
                },
                liquidUiAvailable: true,
                liquidUiError: null,
                geometry: {
                    wide: {
                        viewportId: "wide",
                        width: w / dpr,
                        height: h / dpr,
                        pills: [SAMPLE_PILL],
                        elements: [SAMPLE_TEXT],
                    },
                    narrow: {
                        viewportId: "narrow",
                        width: w / dpr,
                        height: h / dpr,
                        pills: [SAMPLE_PILL],
                        elements: [SAMPLE_TEXT],
                    },
                },
                captures: [
                    {
                        sceneId: "dusk-dark",
                        sceneKind: "wallpaper",
                        heldOut: true,
                        appearance: "dark",
                        viewportId: "wide",
                        width: w / dpr,
                        height: h / dpr,
                        sampleId: "d-token",
                        family: "D",
                        variant: "D1",
                        fullImage: "pass.png",
                        backdropImage: "back.png",
                        maskImage: "mask.png",
                        webglActive: true,
                        fallbackReason: null,
                        canvasCount: 2,
                        geometryDeltaMaxPx: 0,
                    },
                ],
                fallbackChecks: [],
                candidateAudits: [
                    {
                        variant: "d-token",
                        label: "D1",
                        singleFactorDescription: "test",
                        heldOutWallpaper: "dusk",
                        desktopKbdColorDark: "rgb(255, 255, 255)",
                        settingsKbdColorDark: "rgb(140, 140, 140)", // Mismatch!
                        desktopVsSettingsColorMatch: false,
                        desktopPillBgDark: "rgba(0, 0, 0, 0)",
                        settingsPillBgDark: "rgba(0, 0, 0, 0)",
                        desktopVsSettingsSurfaceMatch: true,
                        settingsPreviewWebglActive: true,
                        settingsPreviewCanvasCount: 2, // Extra context!
                        lightDarkSwitchVerified: true,
                        reduceTransparencyFallbackVerified: true,
                        highContrastFallbackVerified: true,
                        reduceMotionZeroIdleDraws: true,
                        noWebglFallbackVerified: true,
                        settingsSnapshotDark: "pass.png",
                        settingsSnapshotReduceTransparency: "pass.png",
                        teardownZeroLeak: true,
                    },
                ],
                benchmarks: [
                    {
                        sampleId: "a-35",
                        family: "A",
                        variant: "A",
                        initialColdBootMs: 50,
                        initialColdFirstPresentMs: 50,
                        initialColdMarks: [],
                        coldStartTrials: [],
                        coldStartMedianMs: 50,
                        coldStartFirstPresentMedianMs: 50,
                        tracks: [
                            {
                                track: "topbar-motion",
                                rounds: 3,
                                framesPerRound: 45,
                                rafMedianMs: 16.7,
                                rafP95Ms: 17.0,
                                rafMaxMs: 18.0,
                                jankOver20ms: 0,
                                mainScriptMedianMs: 2.0,
                                mainScriptP95Ms: 3.0,
                                drawCallsTotal: 100,
                                drawCpuMedianMs: 0.1,
                                drawCpuP95Ms: 0.2,
                                canvasReallocs: 0,
                                texUploads: 0,
                                workerPresentCount: null,
                                workerPresentIntervalMedianMs: null,
                                workerPresentIntervalP95Ms: null,
                                telemetryTotals: null,
                                workerTotals: null,
                            },
                        ],
                        idle2sDraws: 0,
                        idle2sWorkerPresents: null,
                        idle2sFrameCallbacks: null,
                        teardownRemainingCanvases: 0,
                        teardownRetainedImages: 0,
                    },
                    {
                        sampleId: "d-token",
                        family: "D",
                        variant: "D1",
                        initialColdBootMs: 50,
                        initialColdFirstPresentMs: 50,
                        initialColdMarks: [],
                        coldStartTrials: [],
                        coldStartMedianMs: 50,
                        coldStartFirstPresentMedianMs: 50,
                        tracks: [
                            {
                                track: "topbar-motion",
                                rounds: 3,
                                framesPerRound: 45,
                                rafMedianMs: 16.7,
                                rafP95Ms: 24.0, // Spike > 17 + 2.5!
                                rafMaxMs: 28.0,
                                jankOver20ms: 5,
                                mainScriptMedianMs: 2.0,
                                mainScriptP95Ms: 3.0,
                                drawCallsTotal: 100,
                                drawCpuMedianMs: 0.1,
                                drawCpuP95Ms: 0.2,
                                canvasReallocs: 0,
                                texUploads: 0,
                                workerPresentCount: null,
                                workerPresentIntervalMedianMs: null,
                                workerPresentIntervalP95Ms: null,
                                telemetryTotals: null,
                                workerTotals: null,
                            },
                        ],
                        idle2sDraws: 3, // Idle redraw regression!
                        idle2sWorkerPresents: null,
                        idle2sFrameCallbacks: null,
                        teardownRemainingCanvases: 0,
                        teardownRetainedImages: 0,
                    },
                ],
                workerLifecycle: {
                    created: 0,
                    terminated: 0,
                    activeAfterTeardown: 0,
                    activeAfterPagehide: 0,
                },
                teardownZeroLeakVerified: true,
            };

            const report = await analyzeComparisonRun({
                runDir: tmpDir,
                manifest: {
                    runId: "cand-test",
                    createdAt: new Date().toISOString(),
                    system: {},
                    liquidUi: {
                        available: true,
                        pin: { repo: "test", commit: "abc", license: "MIT" },
                        verifiedSha256: "abc",
                    },
                    engines: {},
                    triPartyComplete: false,
                },
                engineResults: [engineRes],
                generateCrops: false,
            });

            expect(
                report.summary.worstBySampleHeldOut["d-token"]?.sceneId,
            ).toBe("dusk-dark");
            expect(report.summary.worstBySampleHeldOut["d-token"]?.pass).toBe(
                true,
            );
            const candAnoms = report.anomalies.filter(
                (a) => a.code === "CANDIDATE_REGRESSION",
            );
            expect(candAnoms.length).toBeGreaterThanOrEqual(4);
        } finally {
            await fsp.rm(tmpDir, { recursive: true, force: true });
        }
    });
});
