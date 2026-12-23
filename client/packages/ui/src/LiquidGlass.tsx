import type { ComponentProps } from "react";
import { HStack } from "@astryxdesign/core";
import "./glass.css";

export type LiquidGlassProps = Omit<
    ComponentProps<typeof HStack>,
    "data-liquid-glass" | "data-glass-surface"
>;

/**
 * Lightweight shared Liquid Glass capsule container built directly on Astryx `HStack`.
 * - Inside a `<LiquidGlassRegion>` (or host desktop S1 band): automatically adopts real S1 refraction.
 * - Outside an S1 region or when degraded: renders calibrated CSS frosted / solid fallback.
 * - Zero canvas, WebGL, observers, timers, or optical configuration props.
 */
export function LiquidGlass({
    align = "center",
    gap = 0.5,
    ...props
}: LiquidGlassProps) {
    const safeProps = { ...props } as Record<string, unknown>;
    delete safeProps["data-liquid-glass"];
    delete safeProps["data-glass-surface"];
    return (
        <HStack
            align={align}
            gap={gap}
            {...(safeProps as LiquidGlassProps)}
            data-liquid-glass="true"
        />
    );
}
