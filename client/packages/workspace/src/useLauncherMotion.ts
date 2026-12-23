import {
    Component,
    useLayoutEffect,
    useRef,
    type ReactNode,
    type RefObject,
} from "react";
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

type LiveDockSnap = {
    slotX: number;
    slotY: number;
    visualX: number;
    visualY: number;
};

/**
 * Standard React commit-phase boundary (renders zero extra DOM nodes).
 * Invokes `onBeforeCommit` synchronously in `getSnapshotBeforeUpdate` right before
 * React mutates the DOM whenever `layoutKey` changes, unifying live coordinate
 * capture for drag preview, keyboard moves, async rollback, and external snapshots.
 */
export class LayoutSnapshotBoundary extends Component<{
    layoutKey: string;
    onBeforeCommit: () => void;
    children: ReactNode;
}> {
    getSnapshotBeforeUpdate(prevProps: { layoutKey: string }) {
        if (prevProps.layoutKey !== this.props.layoutKey) {
            this.props.onBeforeCommit();
        }
        return null;
    }

    componentDidUpdate() {
        // Required companion to getSnapshotBeforeUpdate.
    }

    render() {
        return this.props.children;
    }
}

export interface LauncherMotionHandle {
    landing: RefObject<LandingOrigin | null>;
    captureDockBeforeCommit: () => void;
}

export function useLauncherMotion(
    root: RefObject<HTMLElement | null>,
    reduceMotion: boolean,
    layoutKey: string,
    resetKey = "",
): LauncherMotionHandle {
    const positions = useRef(new Map<string, Position>());
    const liveDockSnapshot = useRef(new Map<string, LiveDockSnap>());
    const landing = useRef<LandingOrigin | null>(null);
    const previousResetKey = useRef(resetKey);
    const screenSize = useRef<{ width: number; height: number } | null>(null);
    const measureRef = useRef<
        (options: { animateChanges: boolean; forceReset: boolean }) => void
    >(() => {});

    const captureDockBeforeCommit = () => {
        const screen = root.current;
        if (!screen) return;
        const map = new Map<string, LiveDockSnap>();
        for (const slot of screen.querySelectorAll<HTMLElement>(
            '[data-drop-area="dock"] [data-launcher]',
        )) {
            const id = slot.dataset.launcher!;
            const element = slot.firstElementChild as HTMLElement | null;
            if (!element) continue;
            const slotRect = slot.getBoundingClientRect();
            const visRect = element.getBoundingClientRect();
            if (slotRect.width <= 0 || visRect.width <= 0) continue;
            map.set(id, {
                slotX: slotRect.left + slotRect.width / 2,
                slotY: slotRect.top,
                visualX: visRect.left + visRect.width / 2,
                visualY: visRect.top,
            });
        }
        liveDockSnapshot.current = map;
    };

    useLayoutEffect(() => {
        const screen = root.current;
        if (!screen) return;
        const resetChanged = previousResetKey.current !== resetKey;
        previousResetKey.current = resetKey;
        if (resetChanged) {
            landing.current = null;
            liveDockSnapshot.current.clear();
        }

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
            const freshSnap = liveDockSnapshot.current;
            liveDockSnapshot.current = new Map();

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

            // Phase 2: apply FLIP / landing animations without interleaved layout reads.
            for (const item of slots) {
                const { id, element, inDock, x, y, rectTop, buttonHeight } =
                    item;
                const last = positions.current.get(id);
                const from =
                    landing.current?.id === id ? landing.current : null;
                const fresh = inDock ? freshSnap.get(id) : undefined;

                const offset = last?.animator.get();
                if (last && last.element !== element) last.animator.destroy();
                const animator =
                    last?.element === element
                        ? last.animator
                        : createAnimator(element);
                positions.current.set(id, { x, y, element, animator });
                if (from) landing.current = null;

                if (forceReset) {
                    animator.stop();
                    animator.set({ x: 0, y: 0 });
                    continue;
                }

                if (!animateChanges) {
                    continue;
                }

                // Newly inserted Dock icon without pointer release (snapshot / keyboard):
                // grow cleanly inside its elastic slot rather than flying from desktop coordinates.
                if (inDock && !from && !fresh) {
                    animator.stop();
                    animator.set({ x: 0, y: 0 });
                    continue;
                }

                // Existing Dock icon whose own slot coordinate didn't shift across a reorder
                // stays locked to the shell's CSS width transition (leaving any in-flight spring intact).
                if (
                    inDock &&
                    !from &&
                    fresh &&
                    Math.abs(fresh.slotX - x) < 0.75 &&
                    Math.abs(fresh.slotY - rectTop) < 0.75
                ) {
                    continue;
                }

                const dx = from
                    ? from.x - x
                    : fresh
                      ? fresh.visualX - x
                      : last
                        ? last.x + (offset?.x ?? 0) - x
                        : 0;
                const dy = from
                    ? from.y - rectTop - buttonHeight / 2
                    : fresh
                      ? fresh.visualY - rectTop
                      : last
                        ? last.y + (offset?.y ?? 0) - y
                        : 0;

                if (!from && Math.abs(dx) < 0.75 && Math.abs(dy) < 0.75) {
                    continue;
                }

                if (!reduced && (from || fresh || last)) {
                    animator.set({ x: dx, y: dy });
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
    }, [root, layoutKey, reduceMotion, resetKey]);

    useLayoutEffect(() => {
        const screen = root.current;
        if (!screen) return;
        screenSize.current = {
            width: screen.clientWidth,
            height: screen.clientHeight,
        };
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
            for (const position of positions.current.values()) {
                position.animator.destroy();
            }
            positions.current.clear();
        },
        [],
    );

    return { landing, captureDockBeforeCommit };
}
