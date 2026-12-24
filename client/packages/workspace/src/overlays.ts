import type { OverlayInput, WorkspaceLayout } from "@skynet/contracts";

export const OVERLAY_SELECTOR =
    'dialog[open], [role="menu"], [role="tooltip"], [role="dialog"][popover], [data-toast-id], [data-workspace-overlay]';

export const SHELL_TITLEBAR_SELECTOR =
    '[role="toolbar"]:not([aria-label="Dock"]), [data-window-drag-region="true"]';

export const SHELL_TOOLBAR_BUTTON_SELECTOR =
    '[role="toolbar"]:not([aria-label="Dock"]) :is(button, a, input, [role="button"])';

function isVisibleToolbarElement(doc: Document, element: Element): boolean {
    if (element.closest('[inert], [aria-hidden="true"]')) return false;
    const style = doc.defaultView?.getComputedStyle(element);
    if (
        style &&
        (style.display === "none" ||
            style.visibility === "hidden" ||
            style.pointerEvents === "none")
    ) {
        return false;
    }
    const rect = element.getBoundingClientRect();
    return rect.width > 0 && rect.height > 0;
}

export function collectShellToolbarGeometry(doc: Document): {
    titlebars: WorkspaceLayout["titlebars"];
    buttons: WorkspaceLayout["buttons"];
} {
    const titlebars = Array.from(doc.querySelectorAll(SHELL_TITLEBAR_SELECTOR))
        .filter((element) => {
            if (element.matches('[data-window-drag-region="true"]')) {
                const style = doc.defaultView?.getComputedStyle(element);
                if (
                    style &&
                    (style.display === "none" || style.visibility === "hidden")
                ) {
                    return false;
                }
                const rect = element.getBoundingClientRect();
                return rect.width > 0 && rect.height > 0;
            }
            return isVisibleToolbarElement(doc, element);
        })
        .map((element) => element.getBoundingClientRect().toJSON());

    const buttons = Array.from(
        doc.querySelectorAll(SHELL_TOOLBAR_BUTTON_SELECTOR),
    )
        .filter((element) => isVisibleToolbarElement(doc, element))
        .map((element) => element.getBoundingClientRect().toJSON());

    return { titlebars, buttons };
}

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

function classifyOverlayInput(element: HTMLElement): OverlayInput {
    if (element.matches('dialog[open], [role="menu"]')) return "window";
    if (
        element.matches("[data-toast-id]") ||
        element.querySelector("[data-toast-id]") !== null
    ) {
        return "area";
    }
    if (
        element.matches('[role="tooltip"]') ||
        element.querySelector('[role="tooltip"]') !== null
    ) {
        return "none";
    }
    if (
        element.matches(
            '[data-workspace-overlay="split-preview"], [data-workspace-overlay="placement-preview"]',
        )
    ) {
        return "none";
    }
    if (
        element.hasAttribute("popover") &&
        element.getAttribute("popover") !== "manual"
    ) {
        return "window";
    }
    return "area";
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
            return [
                {
                    x,
                    y,
                    width,
                    height,
                    radius,
                    input: classifyOverlayInput(element),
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
