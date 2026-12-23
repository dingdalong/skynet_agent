import {
    DEFAULT_GLASS_INTENSITY,
    GLASS_INTENSITY_MAX,
    normalizeGlassIntensity,
} from "@skynet/contracts";

function interpolateTriple(
    value: number,
    low: number,
    def: number,
    high: number,
): number {
    if (value <= DEFAULT_GLASS_INTENSITY) {
        return low + (def - low) * (value / DEFAULT_GLASS_INTENSITY);
    }
    return (
        def +
        (high - def) *
            ((value - DEFAULT_GLASS_INTENSITY) /
                (GLASS_INTENSITY_MAX - DEFAULT_GLASS_INTENSITY))
    );
}

/**
 * Pure lightweight CSS variables for `<LiquidGlass>` fallback capsules.
 * Shared by host and sub-app documents with zero WebGL or shader side effects.
 */
export function resolveGlassSurfaceCssVars(
    intensity: number | undefined,
): Record<string, string> {
    const v = normalizeGlassIntensity(intensity);
    const pct = (low: number, def: number, high: number) =>
        `${Math.round(interpolateTriple(v, low, def, high))}%`;
    const px = (low: number, def: number, high: number) =>
        `${Math.round(interpolateTriple(v, low, def, high))}px`;
    return {
        "--skynet-pill-alpha-light": pct(56, 74, 90),
        "--skynet-pill-alpha-dark": pct(48, 64, 86),
        "--skynet-pill-blur": px(18, 28, 40),
    };
}

/**
 * Extends shared capsule CSS variables with host-only frosted menu and CommandPalette variables.
 * At DEFAULT_GLASS_INTENSITY (35), every value matches accepted Stage 2 / 3A defaults identically.
 */
export function resolveHostGlassCssVars(
    intensity: number | undefined,
): Record<string, string> {
    const v = normalizeGlassIntensity(intensity);
    const pct = (low: number, def: number, high: number) =>
        `${Math.round(interpolateTriple(v, low, def, high))}%`;
    const px = (low: number, def: number, high: number) =>
        `${Math.round(interpolateTriple(v, low, def, high))}px`;
    return {
        "--skynet-menu-alpha-light": pct(64, 76, 92),
        "--skynet-menu-alpha-dark": pct(54, 66, 88),
        "--skynet-menu-blur": px(22, 36, 46),
        "--skynet-palette-alpha-light": pct(78, 88, 96),
        "--skynet-palette-alpha-dark": pct(74, 84, 95),
        ...resolveGlassSurfaceCssVars(v),
    };
}

/**
 * Applies the active document's glassIntensity preference once at the document root.
 * Skips redundant style writes when the normalized intensity and scope are unchanged.
 */
export function applyDocumentGlassIntensity(
    intensity: number | undefined,
    includeHostSurfaces = false,
): number {
    const normalized = normalizeGlassIntensity(intensity);
    if (typeof document === "undefined") return normalized;
    const root = document.documentElement;
    const scope = includeHostSurfaces ? "host" : "surface";
    const expected = String(normalized);
    if (
        root.dataset.glassIntensity === expected &&
        root.dataset.glassScope === scope
    ) {
        return normalized;
    }
    root.dataset.glassIntensity = expected;
    root.dataset.glassScope = scope;
    const vars = includeHostSurfaces
        ? resolveHostGlassCssVars(normalized)
        : resolveGlassSurfaceCssVars(normalized);
    for (const [prop, val] of Object.entries(vars)) {
        root.style.setProperty(prop, val);
    }
    return normalized;
}

/**
 * Reads the current document's committed glassIntensity preference, defaulting to 35 while preserving 0.
 */
export function readDocumentGlassIntensity(): number {
    if (typeof document === "undefined") return DEFAULT_GLASS_INTENSITY;
    const raw = document.documentElement.dataset.glassIntensity;
    if (raw === undefined || raw === "") return DEFAULT_GLASS_INTENSITY;
    const parsed = Number(raw);
    return Number.isFinite(parsed)
        ? normalizeGlassIntensity(parsed)
        : DEFAULT_GLASS_INTENSITY;
}
