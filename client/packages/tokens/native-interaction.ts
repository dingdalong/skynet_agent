const NON_TEXT_INPUT_TYPES = new Set([
    "button",
    "checkbox",
    "color",
    "file",
    "hidden",
    "image",
    "radio",
    "range",
    "reset",
    "submit",
]);

const NON_SELECTABLE_CONTROL_SELECTOR =
    'button, [role="button"], [role="menuitem"], [role="tab"], img, picture, svg, .agent-diff-gutter';
const SELECTABLE_CONTENT_SELECTOR = '[data-selectable="true"], pre, code';
const BLOCKED_DRAG_SELECTOR = "img, picture, svg, a";
const BLOCKED_PRIMARY_SHORTCUTS = new Set(["s", "p", "u"]);

function resolveElement(target: EventTarget | null): Element | null {
    if (!target || typeof target !== "object") return null;
    if ("closest" in target && typeof target.closest === "function") {
        return target as Element;
    }
    if ("parentElement" in target) {
        const parent = (target as Node).parentElement;
        return parent ?? null;
    }
    return null;
}

export function isTextEditableTarget(target: EventTarget | null): boolean {
    const element = resolveElement(target);
    if (!element) return false;
    const tag = element.tagName.toLowerCase();
    if (tag === "textarea") return true;
    if (tag === "input") {
        const type = (element.getAttribute("type") ?? "text").toLowerCase();
        return !NON_TEXT_INPUT_TYPES.has(type);
    }
    if ((element as HTMLElement).isContentEditable) return true;
    return Boolean(
        element.closest('[contenteditable]:not([contenteditable="false"])'),
    );
}

export function isSelectableContentTarget(target: EventTarget | null): boolean {
    const element = resolveElement(target);
    if (!element) return false;
    if (element.closest(NON_SELECTABLE_CONTROL_SELECTOR)) return false;
    return Boolean(element.closest(SELECTABLE_CONTENT_SELECTOR));
}

function hasNonEmptySelection(doc: Document): boolean {
    const selection = doc.defaultView?.getSelection?.();
    if (!selection || selection.isCollapsed) return false;
    return selection.toString().trim().length > 0;
}

export function installNativeInteraction(doc: Document = document): () => void {
    const onContextMenu = (event: MouseEvent) => {
        if (isTextEditableTarget(event.target)) return;
        if (
            isSelectableContentTarget(event.target) &&
            hasNonEmptySelection(doc)
        ) {
            return;
        }
        event.preventDefault();
    };

    const onDragStart = (event: DragEvent) => {
        const element = resolveElement(event.target);
        if (!element) {
            event.preventDefault();
            return;
        }
        if (element.closest('[data-allow-drag="true"]')) return;
        if (element.closest(BLOCKED_DRAG_SELECTOR)) {
            event.preventDefault();
            return;
        }
        if (isTextEditableTarget(element)) return;
        event.preventDefault();
    };

    const onDragOver = (event: DragEvent) => {
        const element = resolveElement(event.target);
        if (
            element?.closest('[data-drop-zone="true"]') ||
            isTextEditableTarget(element)
        ) {
            return;
        }
        event.preventDefault();
        if (event.dataTransfer) {
            event.dataTransfer.dropEffect = "none";
        }
    };

    const onDrop = (event: DragEvent) => {
        const element = resolveElement(event.target);
        if (
            element?.closest('[data-drop-zone="true"]') ||
            isTextEditableTarget(element)
        ) {
            return;
        }
        event.preventDefault();
    };

    const onKeyDown = (event: KeyboardEvent) => {
        if (event.defaultPrevented) return;
        const primary = (event.metaKey || event.ctrlKey) && !event.altKey;
        if (!primary || event.shiftKey) return;
        const key = event.key.toLowerCase();
        if (BLOCKED_PRIMARY_SHORTCUTS.has(key)) {
            event.preventDefault();
            return;
        }
        if (
            key === "a" &&
            !isTextEditableTarget(event.target) &&
            !isTextEditableTarget(doc.activeElement)
        ) {
            event.preventDefault();
        }
    };

    doc.addEventListener("contextmenu", onContextMenu, true);
    doc.addEventListener("dragstart", onDragStart, true);
    doc.addEventListener("dragover", onDragOver, true);
    doc.addEventListener("drop", onDrop, true);
    doc.addEventListener("keydown", onKeyDown, true);

    return () => {
        doc.removeEventListener("contextmenu", onContextMenu, true);
        doc.removeEventListener("dragstart", onDragStart, true);
        doc.removeEventListener("dragover", onDragOver, true);
        doc.removeEventListener("drop", onDrop, true);
        doc.removeEventListener("keydown", onKeyDown, true);
    };
}
