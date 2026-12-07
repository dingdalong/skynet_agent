import { useLayoutEffect, useRef, type RefObject } from "react";
import { createAnimator, type Animator } from "@astryxdesign/core";

type CardPosition = {
    x: number;
    y: number;
    element: HTMLElement;
    animator: Animator;
};

/**
 * FLIP layout animator for Overview cards: measures the static outer slot
 * (`[data-overview-card]`) and translates its inner motion wrapper
 * (`[data-overview-motion]`) so in-flight transforms never pollute layout reads.
 */
export function useOverviewMotion(
    root: RefObject<HTMLElement | null>,
    active: boolean,
    reduceMotion: boolean,
    orderKey: string,
    layoutResetKey: string,
) {
    const positions = useRef(new Map<string, CardPosition>());
    const prevResetKey = useRef(layoutResetKey);
    const containerSize = useRef<{ width: number; height: number } | null>(
        null,
    );
    const measureRef = useRef<
        (options: { animateChanges: boolean; forceReset: boolean }) => void
    >(() => {});

    const clearPositions = () => {
        for (const entry of positions.current.values()) {
            entry.animator.destroy();
        }
        positions.current.clear();
    };

    useLayoutEffect(() => {
        const container = root.current;
        if (!active || !container) {
            clearPositions();
            prevResetKey.current = layoutResetKey;
            containerSize.current = null;
            return;
        }
        const resetChanged = prevResetKey.current !== layoutResetKey;
        prevResetKey.current = layoutResetKey;

        const measure = ({
            animateChanges,
            forceReset,
        }: {
            animateChanges: boolean;
            forceReset: boolean;
        }) => {
            const reduced =
                !animateChanges ||
                reduceMotion ||
                matchMedia("(prefers-reduced-motion: reduce)").matches;
            const seen = new Set<string>();

            // Phase 1: read static outer slots (never transformed) before writing styles.
            const measurements: Array<{
                id: string;
                motionEl: HTMLElement;
                x: number;
                y: number;
            }> = [];
            for (const slot of container.querySelectorAll<HTMLElement>(
                "[data-overview-card]",
            )) {
                const id = slot.dataset.overviewCard!;
                const motionEl =
                    slot.querySelector<HTMLElement>("[data-overview-motion]") ??
                    (slot.firstElementChild as HTMLElement | null) ??
                    slot;
                const rect = slot.getBoundingClientRect();
                measurements.push({
                    id,
                    motionEl,
                    x: rect.left,
                    y: rect.top,
                });
                seen.add(id);
            }

            // Phase 2: apply FLIP animations on the inner motion wrapper only.
            for (const { id, motionEl, x, y } of measurements) {
                const last = positions.current.get(id);
                if (
                    !forceReset &&
                    last?.element === motionEl &&
                    Math.abs(last.x - x) < 0.5 &&
                    Math.abs(last.y - y) < 0.5
                ) {
                    continue;
                }
                const offset = last?.animator.get();
                if (last && last.element !== motionEl) last.animator.destroy();
                const animator =
                    last?.element === motionEl
                        ? last.animator
                        : createAnimator(motionEl);
                positions.current.set(id, {
                    x,
                    y,
                    element: motionEl,
                    animator,
                });

                if (!reduced && last) {
                    const dx = last.x + (offset?.x ?? 0) - x;
                    const dy = last.y + (offset?.y ?? 0) - y;
                    if (Math.abs(dx) > 0.5 || Math.abs(dy) > 0.5) {
                        animator.set({ x: dx, y: dy });
                        void animator.animate({ x: 0, y: 0 });
                    }
                } else {
                    animator.stop();
                    animator.set({ x: 0, y: 0 });
                }
            }

            for (const [id, entry] of positions.current) {
                if (seen.has(id)) continue;
                entry.animator.destroy();
                positions.current.delete(id);
            }
        };

        measureRef.current = measure;
        measure({ animateChanges: !resetChanged, forceReset: resetChanged });
    }, [root, active, orderKey, layoutResetKey, reduceMotion]);

    useLayoutEffect(() => {
        const container = root.current;
        if (!active || !container) return;
        containerSize.current = {
            width: container.clientWidth,
            height: container.clientHeight,
        };
        const observer = new ResizeObserver(() => {
            const width = container.clientWidth;
            const height = container.clientHeight;
            const previous = containerSize.current;
            if (
                previous &&
                previous.width === width &&
                previous.height === height
            ) {
                return;
            }
            containerSize.current = { width, height };
            measureRef.current({ animateChanges: false, forceReset: false });
        });
        observer.observe(container);

        // Keep stored viewport baselines aligned during vertical or carousel scrolling
        // without interrupting any active card glide.
        const syncScrollPositions = () => {
            for (const slot of container.querySelectorAll<HTMLElement>(
                "[data-overview-card]",
            )) {
                const id = slot.dataset.overviewCard;
                if (!id) continue;
                const entry = positions.current.get(id);
                if (!entry) continue;
                const rect = slot.getBoundingClientRect();
                entry.x = rect.left;
                entry.y = rect.top;
            }
        };
        container.addEventListener("scroll", syncScrollPositions, {
            capture: true,
            passive: true,
        });
        return () => {
            observer.disconnect();
            container.removeEventListener("scroll", syncScrollPositions, {
                capture: true,
            });
        };
    }, [root, active]);

    useLayoutEffect(() => clearPositions, []);
}
