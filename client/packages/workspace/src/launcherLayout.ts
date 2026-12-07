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

export const LAYOUT_TIER_BREAKPOINT = 720;

export const TIER_GRID_COLUMNS: Record<LayoutTier, number> = {
    wide: 6,
    narrow: 4,
};

export const TIER_DOCK_HALF_GAP: Record<LayoutTier, number> = {
    wide: 6,
    narrow: 4,
};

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
