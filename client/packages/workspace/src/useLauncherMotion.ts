import { useLayoutEffect, useRef, type RefObject } from "react";
import { createAnimator, type Animator } from "@astryxdesign/core";

type Position = {
    x: number;
    y: number;
    element: HTMLElement;
    animator: Animator;
};

export function useLauncherMotion(
    root: RefObject<HTMLElement | null>,
    reduceMotion: boolean,
    layoutKey: string,
    skipDockFlip = false,
) {
    const positions = useRef(new Map<string, Position>());
    const landing = useRef<{ id: string; x: number; y: number } | null>(null);
    const wasSkippingDock = useRef(false);
    useLayoutEffect(() => {
        const screen = root.current;
        if (!screen) return;
        let justFinishedDockGap = wasSkippingDock.current && !skipDockFlip;
        wasSkippingDock.current = skipDockFlip;
        const measure = () => {
            const seen = new Set<string>();
            const reduced =
                reduceMotion ||
                matchMedia("(prefers-reduced-motion: reduce)").matches;
            for (const slot of screen.querySelectorAll<HTMLElement>(
                "[data-launcher]",
            )) {
                const id = slot.dataset.launcher!;
                const element = slot.firstElementChild as HTMLElement;
                const rect = slot.getBoundingClientRect();
                const inDock = slot.hasAttribute("data-dock-slot");
                const scroll =
                    slot.closest<HTMLElement>("[data-drop-area]")?.scrollTop ??
                    0;
                const x = rect.left + rect.width / 2;
                const y = rect.top + scroll;
                const last = positions.current.get(id);
                const from =
                    landing.current?.id === id ? landing.current : null;
                seen.add(id);
                if (
                    last?.element === element &&
                    last.x === x &&
                    last.y === y &&
                    !from
                )
                    continue;
                const offset = last?.animator.get();
                if (last && last.element !== element) last.animator.destroy();
                const animator =
                    last?.element === element
                        ? last.animator
                        : createAnimator(element);
                positions.current.set(id, { x, y, element, animator });
                if (from) landing.current = null;
                // While Dock slots are smoothly expanding/collapsing their gap width—and on
                // the settle commit right after that transition completes—keep Dock icons synced
                // to their CSS flex coordinates instead of re-running FLIP from the old position.
                if (inDock && (skipDockFlip || justFinishedDockGap) && !from) {
                    if (skipDockFlip) animator.set({ x: 0, y: 0 });
                    continue;
                }
                if (!reduced && (from || last)) {
                    const button = element.querySelector("button");
                    animator.set({
                        x: from ? from.x - x : last!.x + (offset?.x ?? 0) - x,
                        y: from
                            ? from.y -
                              rect.top -
                              (button?.offsetHeight ?? 60) / 2
                            : last!.y + (offset?.y ?? 0) - y,
                    });
                    void animator.animate({ x: 0, y: 0 });
                } else {
                    animator.set({ x: 0, y: 0 });
                }
            }
            for (const [id, position] of positions.current) {
                if (seen.has(id)) continue;
                position.animator.destroy();
                positions.current.delete(id);
            }
        };
        measure();
        justFinishedDockGap = false;
        const observer = new ResizeObserver(measure);
        observer.observe(screen);
        return () => observer.disconnect();
    }, [root, layoutKey, reduceMotion, skipDockFlip]);
    useLayoutEffect(
        () => () => {
            for (const position of positions.current.values())
                position.animator.destroy();
            positions.current.clear();
        },
        [],
    );
    return landing;
}
