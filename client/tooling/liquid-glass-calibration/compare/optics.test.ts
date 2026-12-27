import { describe, expect, it } from "vitest";
import { type DecodedPng } from "./report.ts";
import {
    auditNativePlateQuality,
    compareRefractionProfiles,
    computeZonedPillMetrics,
    measureEdgeLighting,
    measurePeriodicGridRefraction,
    measureSingleLineRefraction,
    measureStepTransitionWidth,
    measureTonePatches,
    sdRoundRectCss,
} from "./optics.ts";
import type { MeasuredPillGeometry } from "./scenes.tsx";

function makeCanvas(
    width: number,
    height: number,
    fill: [number, number, number] = [0, 0, 0],
): DecodedPng {
    const data = new Uint8Array(width * height * 4);
    for (let i = 0; i < width * height; i++) {
        data[i * 4] = fill[0];
        data[i * 4 + 1] = fill[1];
        data[i * 4 + 2] = fill[2];
        data[i * 4 + 3] = 255;
    }
    return { width, height, data };
}

function setPx(
    img: DecodedPng,
    x: number,
    y: number,
    r: number,
    g: number,
    b: number,
): void {
    if (x < 0 || y < 0 || x >= img.width || y >= img.height) return;
    const i = (y * img.width + x) * 4;
    img.data[i] = Math.max(0, Math.min(255, Math.round(r)));
    img.data[i + 1] = Math.max(0, Math.min(255, Math.round(g)));
    img.data[i + 2] = Math.max(0, Math.min(255, Math.round(b)));
    img.data[i + 3] = 255;
}

function erfApprox(x: number): number {
    const sign = x < 0 ? -1 : 1;
    const ax = Math.abs(x);
    const t = 1 / (1 + 0.3275911 * ax);
    const y =
        1 -
        ((((1.061405429 * t - 1.453152027) * t + 1.421413741) * t -
            0.284496736) *
            t +
            0.254829592) *
            t *
            Math.exp(-ax * ax);
    return sign * y;
}

describe("optics metrology & negative tests", () => {
    it("sdRoundRectCss matches Euclidean rounded-rectangle signed distance", () => {
        // Center of 200x92 pill with r=28: distance to top/bottom edge = -46
        expect(sdRoundRectCss(0, 0, 100, 46, 28)).toBeCloseTo(-46, 5);
        // Right straight boundary
        expect(sdRoundRectCss(100, 0, 100, 46, 28)).toBeCloseTo(0, 5);
        // 1px outside top boundary
        expect(sdRoundRectCss(0, -47, 100, 46, 28)).toBeCloseTo(1, 5);
        // Corner diagonal point outside corner center (72, 18) by r=28
        const diag = 28 / Math.SQRT2;
        expect(sdRoundRectCss(72 + diag, 18 + diag, 100, 46, 28)).toBeCloseTo(
            0,
            4,
        );
    });

    it("recovers known straight-edge refraction displacement on both periodic grid and isolated diagonal", () => {
        const dpr = 2;
        const w = 400;
        const h = 240;
        const pill: MeasuredPillGeometry = {
            id: "dock",
            x: 20,
            y: 20,
            w: 160,
            h: 92,
            radius: 28,
        };

        // Known circular lens displacement profile (band = 20 CSS px, maxPull = 30 CSS px)
        const truePull = (withinCss: number): number => {
            const t = Math.max(0, Math.min(1, withinCss / 20));
            return 30 * (1 - Math.sqrt(t * (2 - t)));
        };

        // 1) Periodic 24px 45-deg red diagonals (x + y mod 24)
        const rawGrid = makeCanvas(w, h, [245, 245, 245]);
        const glassGrid = makeCanvas(w, h, [245, 245, 245]);
        const gridColor = (
            xCss: number,
            yCss: number,
        ): [number, number, number] => {
            const phase = (((xCss + yCss) % 24) + 24) % 24;
            const d = Math.min(phase, 24 - phase);
            if (d < 1.5) return [230, 35, 50];
            return [245, 245, 245];
        };
        for (let y = 0; y < h; y++) {
            const yCss = (y + 0.5) / dpr;
            const within = yCss - pill.y;
            const pull =
                within >= 0 && within <= pill.h * 0.5 ? truePull(within) : 0;
            for (let x = 0; x < w; x++) {
                const xCss = (x + 0.5) / dpr;
                const [rr, rg, rb] = gridColor(xCss, yCss);
                setPx(rawGrid, x, y, rr, rg, rb);
                const [gr, gg, gb] = gridColor(xCss, yCss + pull);
                setPx(glassGrid, x, y, gr, gg, gb);
            }
        }

        const gridProf = measurePeriodicGridRefraction(
            glassGrid,
            rawGrid,
            pill,
            dpr,
            "top",
            52,
            148,
            24,
            20,
        );
        expect(gridProf.at1_25Css).not.toBeNull();
        expect(gridProf.at8_25Css).not.toBeNull();
        expect(Math.abs(gridProf.at1_25Css! - truePull(1.25))).toBeLessThan(
            0.35,
        );
        expect(Math.abs(gridProf.at8_25Css! - truePull(8.25))).toBeLessThan(
            0.35,
        );
        expect(gridProf.monotonicNonIncreasing).toBe(true);

        // 2) Isolated non-repeating 45-deg cyan diagonal (x + y = 150)
        const rawSingle = makeCanvas(w, h, [18, 22, 30]);
        const glassSingle = makeCanvas(w, h, [18, 22, 30]);
        const singleColor = (
            xCss: number,
            yCss: number,
        ): [number, number, number] => {
            const d = Math.abs(xCss + yCss - 150);
            if (d < 1.5) return [20, 240, 200];
            return [18, 22, 30];
        };
        for (let y = 0; y < h; y++) {
            const yCss = (y + 0.5) / dpr;
            const within = yCss - pill.y;
            const pull =
                within >= 0 && within <= pill.h * 0.5 ? truePull(within) : 0;
            for (let x = 0; x < w; x++) {
                const xCss = (x + 0.5) / dpr;
                const [rr, rg, rb] = singleColor(xCss, yCss);
                setPx(rawSingle, x, y, rr, rg, rb);
                const [gr, gg, gb] = singleColor(xCss, yCss + pull);
                setPx(glassSingle, x, y, gr, gg, gb);
            }
        }

        const singleProf = measureSingleLineRefraction(
            glassSingle,
            rawSingle,
            pill,
            dpr,
            "top",
            40,
            150,
            "cyan",
            20,
        );
        expect(singleProf.at1_25Css).not.toBeNull();
        expect(singleProf.at8_25Css).not.toBeNull();
        expect(Math.abs(singleProf.at1_25Css! - truePull(1.25))).toBeLessThan(
            0.3,
        );
        expect(Math.abs(singleProf.at8_25Css! - truePull(8.25))).toBeLessThan(
            0.3,
        );

        const cmp = compareRefractionProfiles(gridProf, singleProf);
        expect(cmp.mae1to4Css!).toBeLessThan(0.35);
        expect(cmp.mae4to10Css!).toBeLessThan(0.35);
    });

    it("measures Gaussian step 10%-90% transition width accurately", () => {
        const dpr = 2;
        const img = makeCanvas(200, 40, [32, 32, 32]);
        const sigmaCss = 1.5; // Theoretical 10%->90% Gaussian CDF width = 2.5631 * sigma = 3.845 CSS px
        const splitCss = 50;
        for (let y = 0; y < 40; y++) {
            for (let x = 0; x < 200; x++) {
                const xCss = (x + 0.5) / dpr;
                const cdf =
                    0.5 *
                    (1 +
                        erfApprox((xCss - splitCss) / (sigmaCss * Math.SQRT2)));
                const v = 32 + cdf * (250 - 32);
                setPx(img, x, y, v, v, v);
            }
        }
        const res = measureStepTransitionWidth(img, splitCss, 10, 12, dpr);
        expect(res.valid).toBe(true);
        expect(res.darkPlateauGray!).toBeCloseTo(32, 0);
        expect(res.lightPlateauGray!).toBeCloseTo(250, 0);
        expect(Math.abs(res.width10to90Css! - 2.5631 * sigmaCss)).toBeLessThan(
            0.2,
        );
    });

    it("detects pill misalignment, outer rim delta, and center bias separately in zoned metrics", () => {
        const dpr = 2;
        const pill: MeasuredPillGeometry = {
            id: "dock",
            x: 10,
            y: 10,
            w: 120,
            h: 92,
            radius: 28,
        };
        const nat = makeCanvas(280, 224, [100, 100, 100]);
        const biased = makeCanvas(280, 224, [100, 100, 100]);
        const shifted = makeCanvas(280, 224, [100, 100, 100]);

        // Draw bright 1px inner rim and dark outer hairline on native, +6 constant lift inside biased,
        // and +2 CSS px horizontal shift on shifted.
        const paintPill = (
            img: DecodedPng,
            dxCss: number,
            centerLift: number,
        ) => {
            const cx = pill.x + pill.w * 0.5 + dxCss;
            const cy = pill.y + pill.h * 0.5;
            for (let y = 0; y < img.height; y++) {
                const py = (y + 0.5) / dpr - cy;
                for (let x = 0; x < img.width; x++) {
                    const px = (x + 0.5) / dpr - cx;
                    const d = sdRoundRectCss(
                        px,
                        py,
                        pill.w * 0.5,
                        pill.h * 0.5,
                        pill.radius,
                    );
                    if (d > 0 && d <= 1) {
                        setPx(img, x, y, 60, 60, 60);
                    } else if (d <= 0 && d >= -1) {
                        setPx(img, x, y, 220, 220, 220);
                    } else if (d < -1) {
                        setPx(
                            img,
                            x,
                            y,
                            100 + centerLift,
                            100 + centerLift,
                            100 + centerLift,
                        );
                    }
                }
            }
        };

        paintPill(nat, 0, 0);
        paintPill(biased, 0, 6);
        paintPill(shifted, 2, 0);

        const biasReport = computeZonedPillMetrics(
            nat,
            biased,
            pill,
            dpr,
            true,
        );
        expect(biasReport).not.toBeNull();
        expect(biasReport!.center.mae).toBe(6);
        expect(biasReport!.centerBiasMean).toBe(6);
        expect(biasReport!.centerBiasRemovedMae).toBe(0);
        expect(biasReport!.inner_0_1.mae).toBe(0);

        const shiftReport = computeZonedPillMetrics(
            nat,
            shifted,
            pill,
            dpr,
            true,
        );
        expect(shiftReport!.inner_0_1.mae!).toBeGreaterThan(20);
        expect(shiftReport!.outer_0_1.mae!).toBeGreaterThan(10);

        const lighting = measureEdgeLighting(nat, pill, dpr, 70, 56);
        expect(lighting.topInnerPx0Gray).toBe(220);
        expect(lighting.rightOuterPx0Gray).toBe(60);

        const patches = measureTonePatches(
            biased,
            nat,
            [{ name: "center", x: 50, y: 40, w: 30, h: 30 }],
            dpr,
        );
        expect(patches[0].biasVsNative).toBe(6);
        expect(patches[0].maeVsNative).toBe(6);
    });

    it("negative test: rejects stable flat/frosted inactive-window plate masquerading as Clear", () => {
        const dpr = 2;
        const pill: MeasuredPillGeometry = {
            id: "dock",
            x: 20,
            y: 20,
            w: 120,
            h: 92,
            radius: 28,
        };
        // Even if consecutive frames are 100% identical (MAE=0) and active=true, a flat frosted
        // interior over stress-grid MUST be flagged as NATIVE_FLAT_OR_FROSTED_CLEAR.
        const flatFrosted = makeCanvas(320, 260, [132, 136, 140]);
        const auditFrosted = auditNativePlateQuality({
            sceneId: "stress-grid-light",
            viewportId: "narrow",
            style: "clear",
            img: flatFrosted,
            prevImg: flatFrosted,
            pills: [pill],
            viewportWidth: 160,
            dpr,
            active: true,
            key: true,
        });
        expect(auditFrosted.valid).toBe(false);
        expect(auditFrosted.consecutiveFrameMae).toBe(0);
        expect(
            auditFrosted.issues.some((i) =>
                i.startsWith("NATIVE_FLAT_OR_FROSTED_CLEAR"),
            ),
        ).toBe(true);

        // Sparse ramp chart with flat frosted plate is also rejected
        const auditFrostedRamp = auditNativePlateQuality({
            sceneId: "optics-ramp-light",
            viewportId: "wide",
            style: "clear",
            img: flatFrosted,
            prevImg: flatFrosted,
            pills: [pill],
            viewportWidth: 160,
            dpr,
            active: true,
            key: true,
        });
        expect(auditFrostedRamp.valid).toBe(false);
        expect(
            auditFrostedRamp.issues.some((i) =>
                i.startsWith("NATIVE_FLAT_OR_FROSTED_CLEAR"),
            ),
        ).toBe(true);

        // Missing image negative test
        const auditMissing = auditNativePlateQuality({
            sceneId: "stress-grid-light",
            viewportId: "narrow",
            style: "clear",
            img: null,
            pills: [pill],
            viewportWidth: 160,
            dpr,
            active: false,
            key: false,
        });
        expect(auditMissing.valid).toBe(false);
        expect(auditMissing.issues).toContain("NATIVE_IMAGE_MISSING");

        // Dimension mismatch returns null in zoned metrics (mask/size mismatch negative test)
        const wrongSize = makeCanvas(100, 100, [0, 0, 0]);
        expect(
            computeZonedPillMetrics(flatFrosted, wrongSize, pill, dpr, true),
        ).toBeNull();
    });
});
