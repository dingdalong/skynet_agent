import {
    useCallback,
    useEffect,
    useLayoutEffect,
    useMemo,
    useRef,
    type ComponentProps,
    type CSSProperties,
    type Ref,
} from "react";
import { HStack, useTheme } from "@astryxdesign/core";
import { resolveGlassSurfaceCssVars } from "./glassMaterial";
import {
    attachLiquidGlassRegion,
    type LiquidGlassRegionHandle,
} from "./liquidGlassCore";
import "./liquidGlassRegion.css";

export type LiquidGlassRegionProps = Omit<
    ComponentProps<typeof HStack>,
    "data-liquid-glass-region"
> & {
    /** Real background image URL (or inlined data URL) rendered as `center / cover` and sampled by S1. */
    backgroundSrc: string;
    /** Optional local intensity override (e.g. Settings live preview slider); omit to follow document preference. */
    previewIntensity?: number;
};

function assignRef<T>(ref: Ref<T> | undefined, value: T | null) {
    if (!ref) return;
    if (typeof ref === "function") ref(value);
    else (ref as { current: T | null }).current = value;
}

/**
 * Optional S1 real-refraction region built directly on Astryx `HStack`.
 * - Renders `backgroundSrc` as `center / cover` and mounts ONE shared local WebGL canvas for all descendant `<LiquidGlass>` pills.
 * - Automatically tracks dynamic `<LiquidGlass>` mount/unmount, theme, document `glassIntensity`, resize, scroll visibility, and a11y fallbacks.
 */
export function LiquidGlassRegion({
    backgroundSrc,
    previewIntensity,
    style,
    ref,
    ...props
}: LiquidGlassRegionProps) {
    const regionRef = useRef<HTMLElement | null>(null);
    const handleRef = useRef<LiquidGlassRegionHandle | null>(null);
    const { mode } = useTheme();
    const dark = mode === "dark";

    const mergedRef = useCallback(
        (node: HTMLElement | null) => {
            regionRef.current = node;
            assignRef(ref as Ref<HTMLElement> | undefined, node);
        },
        [ref],
    );

    useLayoutEffect(() => {
        const el = regionRef.current;
        if (!el) return;
        const handle = attachLiquidGlassRegion({
            rootEl: el,
            hostEl: el,
            backgroundSrc,
            dark,
            intensity: previewIntensity,
            watchViewportIntersection: true,
        });
        handleRef.current = handle;
        return () => {
            handleRef.current = null;
            handle.destroy();
        };
        // eslint-disable-next-line react-hooks/exhaustive-deps -- attach once; dynamic updates flow via update()
    }, []);

    useEffect(() => {
        handleRef.current?.update({
            backgroundSrc,
            dark,
            intensity: previewIntensity,
        });
    }, [backgroundSrc, dark, previewIntensity]);

    useLayoutEffect(() => {
        handleRef.current?.syncLayout();
    });

    const mergedStyle = useMemo<CSSProperties>(() => {
        const previewVars =
            previewIntensity !== undefined
                ? resolveGlassSurfaceCssVars(previewIntensity)
                : undefined;
        return {
            backgroundImage: backgroundSrc
                ? `url("${backgroundSrc}")`
                : undefined,
            backgroundSize: "cover",
            backgroundPosition: "center",
            backgroundRepeat: "no-repeat",
            ...previewVars,
            ...style,
        } as CSSProperties;
    }, [backgroundSrc, previewIntensity, style]);

    const safeProps = { ...props } as Record<string, unknown>;
    delete safeProps["data-liquid-glass-region"];

    return (
        <HStack
            ref={mergedRef as Ref<HTMLDivElement>}
            {...(safeProps as Omit<
                LiquidGlassRegionProps,
                "backgroundSrc" | "previewIntensity" | "style" | "ref"
            >)}
            data-liquid-glass-region="true"
            style={mergedStyle}
        />
    );
}
