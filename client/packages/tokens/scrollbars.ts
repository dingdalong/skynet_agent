const SCROLL_IDLE_MS = 800;

export function installAutoHideScrollbars(
    doc: Document = document,
): () => void {
    const timers = new WeakMap<Element, ReturnType<typeof setTimeout>>();

    const markScrolling = (target: EventTarget | null) => {
        const element =
            target === doc || target === doc.defaultView
                ? doc.documentElement
                : target instanceof Element
                  ? target
                  : null;
        if (!element) return;
        if (element.getAttribute("data-scrolling") !== "true") {
            element.setAttribute("data-scrolling", "true");
        }
        const existing = timers.get(element);
        if (existing !== undefined) clearTimeout(existing);
        timers.set(
            element,
            setTimeout(() => {
                element.removeAttribute("data-scrolling");
                timers.delete(element);
            }, SCROLL_IDLE_MS),
        );
    };

    const onScroll = (event: Event) => markScrolling(event.target);
    doc.addEventListener("scroll", onScroll, { capture: true, passive: true });
    return () => {
        doc.removeEventListener("scroll", onScroll, { capture: true });
    };
}
