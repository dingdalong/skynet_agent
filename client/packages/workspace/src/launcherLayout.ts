import {
    DOCK_LIMITS,
    type LauncherLayout,
    type LayoutTier,
} from "@skynet/contracts";

export { DOCK_LIMITS };
export type { LauncherLayout, LayoutTier };
export type LauncherArea = "desktop" | "dock";
export type Destination = { area: LauncherArea; before: string };
export type Placement = Destination & { id: string };
export type PointerSample = { x: number; y: number; t: number };

export const DOCK_ICON_SIZE = 60 as const;

export const LAYOUT_TIER_BREAKPOINT = 720;

export const TIER_GRID_COLUMNS: Record<LayoutTier, number> = {
    wide: 6,
    narrow: 4,
};

export const TIER_DOCK_HALF_GAP: Record<LayoutTier, number> = {
    wide: 6,
    narrow: 4,
};

/**
 * Fixed-shell Dock layout track. Target shell width is always derived from
 * `dockShellWidth(dockIds.length, tier)` rather than persisted separately.
 * Each entry in `vacated` is the successor app ID a shrinking spacer precedes
 * (or `""` for a trailing spacer).
 */
export type DockShellTrack = {
    tier: LayoutTier;
    dockIds: string[];
    elasticIds: string[];
    vacated: string[];
    dragInsertedIds: string[];
    growRevealIds: string[];
    transitioning: boolean;
    noTransition: boolean;
};

export function dockShellWidth(count: number, tier: LayoutTier): number {
    const halfGap = TIER_DOCK_HALF_GAP[tier];
    const pitch = DOCK_ICON_SIZE + halfGap * 2;
    const outerPad = 32 - halfGap * 2;
    return Math.max(1, count) * pitch + outerPad;
}

export function createDockShellTrack(
    tier: LayoutTier,
    dockIds: readonly string[],
    overrides?: Partial<Pick<DockShellTrack, "growRevealIds" | "noTransition">>,
): DockShellTrack {
    return {
        tier,
        dockIds: [...dockIds],
        elasticIds: [],
        vacated: [],
        dragInsertedIds: [],
        growRevealIds: overrides?.growRevealIds ?? [],
        transitioning: false,
        noTransition: overrides?.noTransition ?? false,
    };
}

function sameIds(a: readonly string[], b: readonly string[]): boolean {
    if (a.length !== b.length) return false;
    for (let i = 0; i < a.length; i += 1) {
        if (a[i] !== b[i]) return false;
    }
    return true;
}

function computeVacatedBeforeIds(
    prevIds: readonly string[],
    nextIds: readonly string[],
): string[] {
    const nextSet = new Set(nextIds);
    const out: string[] = [];
    for (let i = 0; i < prevIds.length; i += 1) {
        if (nextSet.has(prevIds[i])) continue;
        let beforeId = "";
        for (let j = i + 1; j < prevIds.length; j += 1) {
            if (nextSet.has(prevIds[j])) {
                beforeId = prevIds[j];
                break;
            }
        }
        out.push(beforeId);
    }
    return out;
}

/**
 * Pure derivation of Fixed-Shell elastic slots and vacated spacers.
 *
 * Core geometry invariant:
 * - While the Card shell's width transition is starting or in flight, only items
 *   that already held fixed slots in `prev` stay fixed (`N_fixed * pitch <= W_inner(t)`).
 * - Every other member in `dockIds` becomes elastic (`flex: 1 1 0px; max-width: pitch`).
 * - Unbounded vacated spacers (`flex: 1 1 0px`) are emitted only when shrinking
 *   with zero elastic slots left to absorb the remaining shell space.
 */
export function deriveNextDockShellState(
    prev: DockShellTrack,
    input: {
        tier: LayoutTier;
        dockIds: readonly string[];
        reduceMotion: boolean;
        hidden: boolean;
        liftedId: string | null;
    },
): DockShellTrack {
    const { tier, dockIds, reduceMotion, hidden, liftedId } = input;
    const switchedTier = prev.tier !== tier;
    const prevWidth = dockShellWidth(prev.dockIds.length, prev.tier);
    const nextWidth = dockShellWidth(dockIds.length, tier);
    const changed = switchedTier || !sameIds(prev.dockIds, dockIds);

    if (!changed) {
        if (
            reduceMotion &&
            (prev.transitioning || prev.growRevealIds.length > 0)
        ) {
            return createDockShellTrack(prev.tier, prev.dockIds);
        }
        if (
            liftedId &&
            prev.elasticIds.includes(liftedId) &&
            !prev.dragInsertedIds.includes(liftedId)
        ) {
            return {
                ...prev,
                dragInsertedIds: [...prev.dragInsertedIds, liftedId],
                growRevealIds: prev.growRevealIds.filter(
                    (id) => id !== liftedId,
                ),
            };
        }
        return prev;
    }

    if (switchedTier || reduceMotion || hidden) {
        return createDockShellTrack(tier, dockIds, {
            noTransition: switchedTier || hidden,
        });
    }

    if (nextWidth === prevWidth && !prev.transitioning) {
        return createDockShellTrack(tier, dockIds, {
            growRevealIds: prev.growRevealIds.filter((id) =>
                dockIds.includes(id),
            ),
        });
    }

    const prevElasticSet = new Set(prev.elasticIds);
    const prevFixedSet = new Set(
        prev.dockIds.filter((id) => !prevElasticSet.has(id)),
    );
    const elasticIds = dockIds.filter((id) => !prevFixedSet.has(id));
    const dragInsertedIds = elasticIds.filter(
        (id) => id === liftedId || prev.dragInsertedIds.includes(id),
    );
    const dragInsertedSet = new Set(dragInsertedIds);
    const growRevealIds = dockIds.filter(
        (id) =>
            !dragInsertedSet.has(id) &&
            (elasticIds.includes(id) || prev.growRevealIds.includes(id)),
    );
    const vacated =
        elasticIds.length === 0 && nextWidth < prevWidth
            ? computeVacatedBeforeIds(prev.dockIds, dockIds)
            : elasticIds.length === 0 && prev.transitioning
              ? prev.vacated
              : [];

    return {
        tier,
        dockIds: [...dockIds],
        elasticIds,
        vacated,
        dragInsertedIds,
        growRevealIds,
        transitioning: true,
        noTransition: false,
    };
}

export function settleDockShellState(prev: DockShellTrack): DockShellTrack {
    if (
        !prev.transitioning &&
        prev.elasticIds.length === 0 &&
        prev.vacated.length === 0 &&
        prev.dragInsertedIds.length === 0
    ) {
        return prev;
    }
    return createDockShellTrack(prev.tier, prev.dockIds, {
        growRevealIds: prev.growRevealIds,
        noTransition: prev.noTransition,
    });
}

export function clearDockGrowReveal(
    prev: DockShellTrack,
    appId: string,
): DockShellTrack {
    if (!prev.growRevealIds.includes(appId)) return prev;
    return {
        ...prev,
        growRevealIds: prev.growRevealIds.filter((id) => id !== appId),
    };
}

export function layoutTierForWidth(width: number): LayoutTier {
    return width > 0 && width < LAYOUT_TIER_BREAKPOINT ? "narrow" : "wide";
}

export function canAcceptDrop(
    layout: LauncherLayout,
    id: string,
    area: LauncherArea,
    dockLimit: number,
): boolean {
    if (area !== "dock") return true;
    return layout.dock.includes(id) || layout.dock.length < dockLimit;
}

export function nextPreviewPlacement(
    previous: Placement | null,
    next: Placement | null,
): Placement | null {
    if (
        previous?.id === next?.id &&
        previous?.area === next?.area &&
        previous?.before === next?.before
    ) {
        return previous;
    }
    return next;
}

export function settleCommittedPlacement(
    current: Placement | null,
    pending: Placement,
): Placement | null {
    return current === pending ? null : current;
}

export type MoveOutcome = "noop" | "dock-full" | "committed" | "rejected";

export async function commitLauncherMove({
    layout,
    id,
    destination,
    tier,
    dockLimit,
    setPending,
    clearPending,
    execute,
}: {
    layout: LauncherLayout;
    id: string;
    destination: Destination;
    tier: LayoutTier;
    dockLimit: number;
    setPending: (pending: Placement) => void;
    clearPending: (pending: Placement) => void;
    execute: (
        name: "dock" | "undock",
        input: { appId: string; beforeAppId: string; tier: LayoutTier },
    ) => Promise<boolean>;
}): Promise<MoveOutcome> {
    const { area, before } = destination;
    if (!canAcceptDrop(layout, id, area, dockLimit)) {
        return "dock-full";
    }
    const current = layout[area].indexOf(id);
    if (current >= 0 && (layout[area][current + 1] ?? "") === before) {
        return "noop";
    }
    const pending: Placement = { id, ...destination };
    setPending(pending);
    try {
        const accepted = await execute(area === "dock" ? "dock" : "undock", {
            appId: id,
            beforeAppId: before,
            tier,
        });
        return accepted ? "committed" : "rejected";
    } catch {
        return "rejected";
    } finally {
        clearPending(pending);
    }
}

export function computeReleaseVelocity(
    samples: PointerSample[],
    releaseTime: number,
): { vx: number; vy: number } {
    if (samples.length < 2) return { vx: 0, vy: 0 };
    const last = samples[samples.length - 1];
    if (releaseTime - last.t > 100) {
        return { vx: 0, vy: 0 };
    }
    let first = samples[0];
    for (let i = samples.length - 2; i >= 0; i -= 1) {
        first = samples[i];
        if (last.t - first.t >= 60) break;
    }
    const dt = (last.t - first.t) / 1000;
    if (dt < 0.008 || last.t - samples[samples.length - 2].t > 100) {
        return { vx: 0, vy: 0 };
    }
    return {
        vx: Math.max(-2400, Math.min(2400, (last.x - first.x) / dt)),
        vy: Math.max(-2400, Math.min(2400, (last.y - first.y) / dt)),
    };
}

export function launcherDragCenter(
    bounds: Pick<DOMRect, "left" | "top" | "width" | "height">,
    pressX: number,
    pressY: number,
    iconSize: number,
) {
    const offsetX = ((pressX - bounds.left) / bounds.width - 0.5) * iconSize;
    const offsetY = ((pressY - bounds.top) / bounds.height - 0.5) * iconSize;
    return (pointerX: number, pointerY: number) => ({
        x: pointerX - offsetX,
        y: pointerY - offsetY,
    });
}

export function previewPlacement(
    layout: LauncherLayout,
    id: string,
    to: Destination,
    dockLimit?: number,
): LauncherLayout {
    if (
        dockLimit !== undefined &&
        !canAcceptDrop(layout, id, to.area, dockLimit)
    ) {
        return layout;
    }
    const result = {
        desktop: layout.desktop.filter((item) => item !== id),
        dock: layout.dock.filter((item) => item !== id),
    };
    const list = result[to.area];
    const index = to.before ? list.indexOf(to.before) : list.length;
    if (index < 0) return layout;
    list.splice(index, 0, id);
    return result;
}

type Slot = {
    id: string;
    rect: Pick<DOMRect, "top" | "bottom" | "left" | "right">;
};

export function insertionBefore(
    slots: Slot[],
    id: string,
    x: number,
    y: number,
): string {
    if (!slots.length || y > slots[slots.length - 1].rect.bottom) return "";
    let closest = 0;
    let rowDistance = Infinity;
    let columnDistance = Infinity;
    for (const [index, { rect }] of slots.entries()) {
        const row = Math.abs(y - (rect.top + rect.bottom) / 2);
        const column = Math.abs(x - (rect.left + rect.right) / 2);
        if (
            row < rowDistance ||
            (row === rowDistance && column < columnDistance)
        ) {
            closest = index;
            rowDistance = row;
            columnDistance = column;
        }
    }
    const grabbed = slots.findIndex((slot) => slot.id === id);
    const { rect } = slots[closest];
    const after =
        grabbed === -1 ? x > (rect.left + rect.right) / 2 : closest >= grabbed;
    let index = closest + Number(after);
    if (slots[index]?.id === id) index++;
    return slots[index]?.id ?? "";
}
