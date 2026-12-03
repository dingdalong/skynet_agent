import type { WorkspaceLayout } from "@skynet/contracts";

export const OVERLAY_SELECTOR =
    'dialog[open], [role="menu"], [role="tooltip"], [role="dialog"][popover], [data-toast-id], [data-workspace-overlay]';

function isPopoverOpen(element: HTMLElement): boolean {
    if (!element.hasAttribute("popover")) return true;
    try {
        return element.matches(":popover-open");
    } catch {
        // Fallback for older engines that do not support :popover-open
        return true;
    }
}

function isTopLayer(element: HTMLElement): boolean {
    try {
        if (typeof CSS === "undefined") return false;
        return (
            (CSS.supports("selector(:modal)") && element.matches(":modal")) ||
            (CSS.supports("selector(:popover-open)") &&
                !!element.closest(":popover-open"))
        );
    } catch {
        return false;
    }
}

export function collectShellOverlays(doc: Document): {
    overlays: WorkspaceLayout["overlays"];
    modal: boolean;
} {
    const matched = Array.from(
        doc.querySelectorAll<HTMLElement>(OVERLAY_SELECTOR),
    ).filter((element) => {
        if (!isPopoverOpen(element)) return false;
        const style = doc.defaultView?.getComputedStyle(element);
        if (
            style &&
            (style.display === "none" || style.visibility === "hidden")
        ) {
            return false;
        }
        const rect = element.getBoundingClientRect();
        return rect.width > 0 && rect.height > 0;
    });

    const topOverlays = matched.filter(
        (element) =>
            !matched.some(
                (other) => other !== element && other.contains(element),
            ),
    );

    const overlays: WorkspaceLayout["overlays"] = topOverlays.flatMap(
        (element) => {
            const outer = element.getBoundingClientRect();
            const surface = element.matches("[data-toast-id]")
                ? (element.querySelector<HTMLElement>(".astryx-toast") ??
                  element)
                : element;
            const inner =
                surface === element ? outer : surface.getBoundingClientRect();
            const x = Math.max(outer.x, inner.x);
            const y = Math.max(outer.y, inner.y);
            const width = Math.min(outer.right, inner.right) - x;
            const height = Math.min(outer.bottom, inner.bottom) - y;
            if (width <= 0 || height <= 0) return [];
            const computed = doc.defaultView?.getComputedStyle(surface);
            const radius =
                parseFloat(computed?.borderTopLeftRadius ?? "0") || 0;
            const capture =
                element.matches('dialog[open], [role="menu"]') ||
                (element.hasAttribute("popover") &&
                    !element.matches('[role="tooltip"], [data-toast-id]') &&
                    !element.querySelector(
                        '[role="tooltip"], [data-toast-id]',
                    ) &&
                    element.getAttribute("popover") !== "manual");
            return [
                {
                    x,
                    y,
                    width,
                    height,
                    radius,
                    capture,
                    topLayer: isTopLayer(element),
                },
            ];
        },
    );

    const modal = topOverlays.some((element) =>
        element.matches("dialog[open]"),
    );
    return { overlays, modal };
}
