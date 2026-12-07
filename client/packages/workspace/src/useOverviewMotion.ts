import { useLayoutEffect, useRef, type RefObject } from "react";
import { createAnimator, type Animator } from "@astryxdesign/core";

type CardPosition = {
    x: number;
    y: number;
    element: HTMLElement;
    animator: Animator;
};

/**
 * FLIP layout animator for Overview cards: when a card is dismissed, trailing
 * cards smoothly glide from their previous (x, y) into the vacated slot.
 */
export function useOverviewMotion(
    root: RefObject<HTMLElement | null>,
    reduceMotion: boolean,
    orderKey: string,
    layoutResetKey: string,
) {
    const positions = useRef(new Map<string, CardPosition>());
    const prevResetKey = useRef(layoutResetKey);

    useLayoutEffect(() => {
        const container = root.current;
        if (!container) return;
        const resetChanged = prevResetKey.current !== layoutResetKey;
        prevResetKey.current = layoutResetKey;
        const reduced =
            resetChanged ||
            reduceMotion ||
            matchMedia("(prefers-reduced-motion: reduce)").matches;
        const seen = new Set<string>();

        // Phase 1: batch all DOM measurements before writing styles.
        const measurements: Array<{
            id: string;
            card: HTMLElement;
            x: number;
            y: number;
        }> = [];
        for (const card of container.querySelectorAll<HTMLElement>(
            "[data-overview-card]",
        )) {
            const id = card.dataset.overviewCard!;
            const rect = card.getBoundingClientRect();
            measurements.push({ id, card, x: rect.left, y: rect.top });
            seen.add(id);
        }

        // Phase 2: apply FLIP animations without interleaving reads and writes.
        for (const { id, card, x, y } of measurements) {
            const last = positions.current.get(id);
            if (
                !resetChanged &&
                last?.element === card &&
                last.x === x &&
                last.y === y
            ) {
                continue;
            }
            const offset = last?.animator.get();
            if (last && last.element !== card) last.animator.destroy();
            const animator =
                last?.element === card ? last.animator : createAnimator(card);
            positions.current.set(id, { x, y, element: card, animator });

            if (!reduced && last) {
                const dx = last.x + (offset?.x ?? 0) - x;
                const dy = last.y + (offset?.y ?? 0) - y;
                if (Math.abs(dx) > 0.5 || Math.abs(dy) > 0.5) {
                    animator.set({ x: dx, y: dy });
                    void animator.animate({ x: 0, y: 0 });
                }
            } else {
                animator.set({ x: 0, y: 0 });
            }
        }

        for (const [id, entry] of positions.current) {
            if (seen.has(id)) continue;
            entry.animator.destroy();
            positions.current.delete(id);
        }
    }, [root, orderKey, layoutResetKey, reduceMotion]);

    useLayoutEffect(
        () => () => {
            for (const entry of positions.current.values()) {
                entry.animator.destroy();
            }
            positions.current.clear();
        },
        [],
    );
}
