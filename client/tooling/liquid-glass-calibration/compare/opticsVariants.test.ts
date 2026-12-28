import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
    OPTICS_VARIANTS,
    applyOpticsVariantToCoreSource,
} from "./opticsVariants.mjs";

const COMPARE_DIR = path.dirname(fileURLToPath(import.meta.url));
const FORMAL_CORE_PATH = path.resolve(
    COMPARE_DIR,
    "../../../packages/ui/src/liquidGlassCore.ts",
);

describe("opticsVariants exact-match patching against formal liquidGlassCore.ts", () => {
    const formalSource = fs.readFileSync(FORMAL_CORE_PATH, "utf8");

    it("e-identity produces bit-for-bit identical source hash", () => {
        const res = applyOpticsVariantToCoreSource(formalSource, "e-identity");
        expect(res.patchedSha256).toBe(res.sourceSha256);
        expect(res.appliedPatches).toHaveLength(0);
    });

    it("every single-factor and ablation variant matches formal S1 exactly once with valid GLSL structure", () => {
        for (const variantId of Object.keys(OPTICS_VARIANTS)) {
            if (variantId === "e-identity") continue;
            const res = applyOpticsVariantToCoreSource(formalSource, variantId);
            expect(res.patchedSha256).not.toBe(res.sourceSha256);
            expect(res.appliedPatches.length).toBeGreaterThan(0);
            expect(res.contents).toContain("gl_FragColor = vec4(");
            expect(res.contents).toContain("void main()");
        }
    });

    it("orthogonal ablation and probe factors compose cleanly without target collision", () => {
        const combo = applyOpticsVariantToCoreSource(formalSource, [
            "no-2a-lens",
            "no-2b-luma",
            "no-2c-mild",
            "no-2d-corner",
            "2d-hairline",
            "2d-rim",
        ]);
        expect(combo.appliedPatches.length).toBe(7);
        expect(combo.contents).toContain("26.48 * safePow(inv, 2.067)");
        expect(combo.contents).toContain("0.153 * oneMinus");
        expect(combo.contents).toContain("exp(-12.815 * r2)");
        expect(combo.contents).toContain("vec2 refractOffset = -n * pullPx;");
        expect(combo.contents).toContain("outerDark");
        expect(combo.contents).toContain("sheenWidth: 1.45");
    });

    it("fails hard when target is missing or duplicated", () => {
        expect(() =>
            applyOpticsVariantToCoreSource(
                "const unrelated = 1;",
                "e-ablate-2a",
            ),
        ).toThrow(/NOT FOUND/);
        expect(() =>
            applyOpticsVariantToCoreSource(
                formalSource + "\n" + formalSource,
                "e-ablate-2a",
            ),
        ).toThrow(/MULTIPLE/);
    });
});
