{
    const element = document.getElementById("skynet-bootstrap-data");
    if (!element?.textContent) throw Error("缺少应用文档身份");
    const { presentationId, snapshot, hostOrigin } = JSON.parse(
        element.textContent,
    );
    element.remove();
    const send = (value: Record<string, unknown>) =>
        parent.postMessage(
            { ...value, channel: "skynet-view", presentationId },
            hostOrigin,
        );
    let latestSnapshot = snapshot;
    const acceptLatestSnapshot = (next: unknown) => {
        if (!next || typeof next !== "object") return;
        const candidate = next as {
            generation?: unknown;
            revision?: unknown;
        };
        if (
            typeof candidate.generation !== "number" ||
            typeof candidate.revision !== "number"
        )
            return;
        if (
            latestSnapshot &&
            (candidate.generation < latestSnapshot.generation ||
                (candidate.generation === latestSnapshot.generation &&
                    candidate.revision < latestSnapshot.revision))
        )
            return;
        latestSnapshot = next;
    };
    Object.defineProperties(window, {
        __skynetInitialSnapshot: { get: () => latestSnapshot },
        __skynetPresentationId: { value: presentationId },
        __skynetTransport: { value: Object.freeze({ postMessage: send }) },
    });
    const root = document.documentElement;
    let preferences = snapshot.preferences;
    const applyTheme = () => {
        const { appearance, reduceMotion, glassIntensity } = preferences;
        root.dataset.astryxTheme = "neutral";
        if (appearance === "light" || appearance === "dark") {
            root.dataset.theme = appearance;
        } else {
            delete root.dataset.theme;
        }
        root.dataset.reduceMotion = String(reduceMotion);
        root.toggleAttribute(
            "data-astryx-reduced-motion",
            Boolean(reduceMotion),
        );
        const intensity =
            typeof glassIntensity === "number" &&
            Number.isFinite(glassIntensity)
                ? Math.max(0, Math.min(100, Math.round(glassIntensity)))
                : 35;
        root.dataset.glassIntensity = String(intensity);
    };
    applyTheme();

    const capturePreview = () => {
        try {
            const width = Math.max(1, Math.round(window.innerWidth));
            const height = Math.max(1, Math.round(window.innerHeight));
            const targetWidth = Math.min(960, width);
            const targetHeight = Math.min(
                960,
                Math.max(1, Math.round((height / width) * targetWidth)),
            );
            const clone = root.cloneNode(true) as HTMLElement;
            clone
                .querySelectorAll("script, link[rel='stylesheet']")
                .forEach((node) => node.remove());
            clone.querySelectorAll("img").forEach((img) => {
                const src = img.getAttribute("src") ?? "";
                if (!src.startsWith("data:")) {
                    img.removeAttribute("src");
                    img.style.background =
                        "var(--color-background-muted, rgba(128,128,128,0.16))";
                }
            });
            const cssTexts: string[] = [];
            document.querySelectorAll("style").forEach((styleNode) => {
                if (styleNode.textContent) cssTexts.push(styleNode.textContent);
            });
            const head = clone.querySelector("head");
            if (head && cssTexts.length) {
                const merged = document.createElement("style");
                merged.textContent = cssTexts.join("\n");
                head.appendChild(merged);
            }
            clone.setAttribute("xmlns", "http://www.w3.org/1999/xhtml");
            const serialized = new XMLSerializer().serializeToString(clone);
            const svg =
                `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}">` +
                `<foreignObject width="100%" height="100%">${serialized}</foreignObject></svg>`;
            const img = new Image();
            img.onload = () => {
                try {
                    const canvas = document.createElement("canvas");
                    canvas.width = targetWidth;
                    canvas.height = targetHeight;
                    const ctx = canvas.getContext("2d");
                    if (!ctx) return;
                    ctx.drawImage(img, 0, 0, targetWidth, targetHeight);
                    const dataUrl = canvas.toDataURL("image/jpeg", 0.82);
                    if (dataUrl.startsWith("data:image/jpeg;base64,")) {
                        send({ kind: "document.preview", dataUrl });
                    }
                } catch {
                    // Canvas tainted or unavailable — ignore and fall back cleanly.
                }
            };
            img.src =
                "data:image/svg+xml;charset=utf-8," + encodeURIComponent(svg);
        } catch {
            // Best-effort live preview capture.
        }
    };

    window.addEventListener("message", (event) => {
        const message = event.data;
        if (
            event.source !== parent ||
            event.origin !== hostOrigin ||
            message?.channel !== "skynet-host" ||
            message.presentationId !== presentationId
        )
            return;
        if (message.kind === "preview") {
            capturePreview();
            return;
        }
        if (message.value?.kind === "snapshot" && message.value.value) {
            acceptLatestSnapshot(message.value.value);
            if (message.value.value.preferences) {
                preferences = message.value.value.preferences;
                applyTheme();
            }
        }
        window.dispatchEvent(
            new CustomEvent(
                message.kind === "toolbar"
                    ? "skynet:toolbar"
                    : "skynet:message",
                { detail: message.value },
            ),
        );
    });
    window.addEventListener("pagehide", () =>
        send({ kind: "document.unload" }),
    );
    document.addEventListener(
        "pointerdown",
        () => send({ kind: "document.activate" }),
        { capture: true },
    );
    document.addEventListener("keydown", (event) => {
        if (
            (event.ctrlKey || event.metaKey) &&
            !event.altKey &&
            !event.shiftKey &&
            !event.repeat &&
            event.key.toLowerCase() === "k"
        ) {
            event.preventDefault();
            send({ kind: "document.palette" });
        }
    });
    send({ kind: "document.attached" });
}
