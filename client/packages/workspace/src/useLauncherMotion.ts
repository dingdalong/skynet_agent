import { useLayoutEffect, useRef, type RefObject } from "react";
import { createAnimator, type Animator } from "@astryxdesign/core";

type Position = {
    x: number;
    y: number;
    element: HTMLElement;
    animator: Animator;
};

type LandingOrigin = {
    id: string;
    x: number;
    y: number;
    vx?: number;
    vy?: number;
};

export function useLauncherMotion(
    root: RefObject<HTMLElement | null>,
    reduceMotion: boolean,
    layoutKey: string,
    skipDockFlip = false,
    resetKey = "",
) {
    const positions = useRef(new Map<string, Position>());
    const landing = useRef<LandingOrigin | null>(null);
    const wasSkippingDock = useRef(false);
    const previousResetKey = useRef(resetKey);
    const screenSize = useRef<{ width: number; height: number } | null>(null);
    const measureRef = useRef<
        (options: { animateChanges: boolean; forceReset: boolean }) => void
    >(() => {});

    useLayoutEffect(() => {
        const screen = root.current;
        if (!screen) return;
        const resetChanged = previousResetKey.current !== resetKey;
        previousResetKey.current = resetKey;
        if (resetChanged) {
            landing.current = null;
        }
        let justFinishedDockGap = wasSkippingDock.current && !skipDockFlip;
        wasSkippingDock.current = skipDockFlip;
        const measure = ({
            animateChanges,
            forceReset,
        }: {
            animateChanges: boolean;
            forceReset: boolean;
        }) => {
            const seen = new Set<string>();
            const reduced =
                !animateChanges ||
                reduceMotion ||
                matchMedia("(prefers-reduced-motion: reduce)").matches;

            // Phase 1: batch all layout reads before writing any transforms.
            const slots: Array<{
                id: string;
                element: HTMLElement;
                inDock: boolean;
                x: number;
                y: number;
                rectTop: number;
                buttonHeight: number;
            }> = [];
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
                const buttonHeight =
                    landing.current?.id === id
                        ? (element.querySelector("button")?.offsetHeight ?? 60)
                        : 60;
                slots.push({
                    id,
                    element,
                    inDock,
                    x,
                    y,
                    rectTop: rect.top,
                    buttonHeight,
                });
                seen.add(id);
            }

            // Phase 2: write transforms/animations without forced synchronous layouts.
            for (const item of slots) {
                const { id, element, inDock, x, y, rectTop, buttonHeight } =
                    item;
                const last = positions.current.get(id);
                const from =
                    landing.current?.id === id ? landing.current : null;
                if (
                    !forceReset &&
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
                if (
                    !forceReset &&
                    inDock &&
                    (skipDockFlip || justFinishedDockGap) &&
                    !from
                ) {
                    if (skipDockFlip) animator.set({ x: 0, y: 0 });
                    continue;
                }
                if (!reduced && (from || last)) {
                    animator.set({
                        x: from ? from.x - x : last!.x + (offset?.x ?? 0) - x,
                        y: from
                            ? from.y - rectTop - buttonHeight / 2
                            : last!.y + (offset?.y ?? 0) - y,
                    });
                    const hasVelocity =
                        from &&
                        (Math.abs(from.vx ?? 0) > 1 ||
                            Math.abs(from.vy ?? 0) > 1);
                    void animator.animate(
                        { x: 0, y: 0 },
                        hasVelocity
                            ? {
                                  velocity: {
                                      x: from.vx ?? 0,
                                      y: from.vy ?? 0,
                                  },
                              }
                            : undefined,
                    );
                } else {
                    animator.stop();
                    animator.set({ x: 0, y: 0 });
                }
            }
            for (const [id, position] of positions.current) {
                if (seen.has(id)) continue;
                position.animator.destroy();
                positions.current.delete(id);
            }
        };
        measureRef.current = measure;
        measure({ animateChanges: !resetChanged, forceReset: resetChanged });
        justFinishedDockGap = false;
    }, [root, layoutKey, reduceMotion, skipDockFlip, resetKey]);

    useLayoutEffect(() => {
        const screen = root.current;
        if (!screen) return;
        screenSize.current = {
            width: screen.clientWidth,
            height: screen.clientHeight,
        };
        // On window resize, update stored coordinates without springing icons behind the edge.
        // Ignore the initial observation fired right after observe() when size has not changed,
        // so active drag/drop FLIP springs are never cancelled.
        const observer = new ResizeObserver(() => {
            const width = screen.clientWidth;
            const height = screen.clientHeight;
            const previous = screenSize.current;
            if (
                previous &&
                previous.width === width &&
                previous.height === height
            ) {
                return;
            }
            screenSize.current = { width, height };
            measureRef.current({ animateChanges: false, forceReset: false });
        });
        observer.observe(screen);
        return () => observer.disconnect();
    }, [root]);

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
