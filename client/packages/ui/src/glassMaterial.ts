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
 * Pure lightweight CSS variables for shared frosted capsules, menus, and short help popovers.
 * Shared by host and sub-app documents with zero WebGL or shader side effects.
 * At DEFAULT_GLASS_INTENSITY (35), every value matches the calibrated baseline defaults.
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
        "--skynet-menu-alpha-light": pct(64, 76, 92),
        "--skynet-menu-alpha-dark": pct(54, 66, 88),
        "--skynet-menu-blur": px(22, 36, 46),
        // Dark InfoPopover uses secondary gray body text (--color-text-secondary), so its dark
        // frosted substrate stays anchored to --color-background-popover with higher opacity
        // to preserve WCAG AA contrast across intensity 0..100 without altering text colors.
        "--skynet-popover-alpha-dark": pct(76, 82, 92),
    };
}

/**
 * Extends shared surface/popover CSS variables with host-only CommandPalette variables.
 * At DEFAULT_GLASS_INTENSITY (35), every value matches the baseline defaults identically.
 */
export function resolveHostGlassCssVars(
    intensity: number | undefined,
): Record<string, string> {
    const v = normalizeGlassIntensity(intensity);
    const pct = (low: number, def: number, high: number) =>
        `${Math.round(interpolateTriple(v, low, def, high))}%`;
    return {
        "--skynet-palette-alpha-light": pct(78, 88, 96),
        "--skynet-palette-alpha-dark": pct(74, 84, 95),
        ...resolveGlassSurfaceCssVars(v),
    };
}

/**
 * Applies the active document's glassIntensity preference at the document root as the single source of truth.
 * Updates CSS custom properties first, then `data-glass-intensity`, skipping only values already applied.
 */
export function applyDocumentGlassIntensity(
    intensity: number | undefined,
    includeHostSurfaces = false,
): number {
    const normalized = normalizeGlassIntensity(intensity);
    if (typeof document === "undefined") return normalized;
    const root = document.documentElement;
    const expected = String(normalized);
    const vars = includeHostSurfaces
        ? resolveHostGlassCssVars(normalized)
        : resolveGlassSurfaceCssVars(normalized);
    for (const [prop, val] of Object.entries(vars)) {
        if (root.style.getPropertyValue(prop) !== val) {
            root.style.setProperty(prop, val);
        }
    }
    if (root.dataset.glassIntensity !== expected) {
        root.dataset.glassIntensity = expected;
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
