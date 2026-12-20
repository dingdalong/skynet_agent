{
    const frameId = new URLSearchParams(location.search).get("frame") ?? "";
    const hostOrigin = new URL(location.href).origin;
    if (frameId && hostOrigin !== "null") {
        const decodeBase64 = (value: string): Uint8Array<ArrayBuffer> => {
            const binary = atob(value);
            const bytes = new Uint8Array(new ArrayBuffer(binary.length));
            for (let i = 0; i < binary.length; i += 1) {
                bytes[i] = binary.charCodeAt(i);
            }
            return bytes;
        };

        const stripUnsafeNodes = (doc: Document) => {
            doc.querySelectorAll(
                "script, base, iframe, object, embed, meta[http-equiv='Content-Security-Policy' i], link[rel~='stylesheet' i]",
            ).forEach((node) => node.remove());
            for (const el of doc.querySelectorAll("*")) {
                for (const attr of Array.from(el.attributes)) {
                    const name = attr.name.toLowerCase();
                    const val = attr.value.trim().toLowerCase();
                    if (
                        name.startsWith("on") ||
                        ((name === "href" ||
                            name === "src" ||
                            name === "action" ||
                            name === "formaction" ||
                            name === "xlink:href") &&
                            (val.startsWith("javascript:") ||
                                val.startsWith("vbscript:")))
                    ) {
                        el.removeAttribute(attr.name);
                    }
                }
            }
        };

        const onInit = (event: MessageEvent) => {
            const message = event.data;
            if (
                event.source !== parent ||
                event.origin !== hostOrigin ||
                message?.channel !== "skynet-host" ||
                message.kind !== "catalog.init" ||
                message.presentationId !== frameId
            ) {
                return;
            }
            window.removeEventListener("message", onInit);
            const payload = message.value;
            if (
                !payload ||
                typeof payload !== "object" ||
                typeof payload.html !== "string" ||
                typeof payload.styles !== "string" ||
                !Array.isArray(payload.scripts) ||
                !payload.snapshot
            ) {
                return;
            }

            const parsed = new DOMParser().parseFromString(
                payload.html,
                "text/html",
            );
            stripUnsafeNodes(parsed);

            if (parsed.documentElement) {
                for (const attr of Array.from(
                    parsed.documentElement.attributes,
                )) {
                    const name = attr.name.toLowerCase();
                    if (
                        name === "lang" ||
                        name === "dir" ||
                        name === "class" ||
                        name === "style" ||
                        name.startsWith("data-")
                    ) {
                        document.documentElement.setAttribute(
                            attr.name,
                            attr.value,
                        );
                    }
                }
            }
            if (parsed.title) document.title = parsed.title;

            for (const link of parsed.head.querySelectorAll("link")) {
                const rel = (link.getAttribute("rel") ?? "").toLowerCase();
                const href = (link.getAttribute("href") ?? "").trim();
                if (
                    rel
                        .split(/\s+/)
                        .some((t) => t === "icon" || t === "shortcut") &&
                    /^data:image\//i.test(href)
                ) {
                    const next = document.createElement("link");
                    next.rel = rel;
                    next.href = href;
                    document.head.append(next);
                }
            }
            for (const meta of parsed.head.querySelectorAll("meta[name]")) {
                const name = (meta.getAttribute("name") ?? "").toLowerCase();
                if (
                    name === "viewport" ||
                    name === "color-scheme" ||
                    name === "description"
                ) {
                    const next = document.createElement("meta");
                    next.name = name;
                    next.content = meta.getAttribute("content") ?? "";
                    document.head.append(next);
                }
            }

            if (payload.styles) {
                const style = document.createElement("style");
                style.id = "skynet-app-styles";
                style.textContent = payload.styles;
                document.head.append(style);
            }
            for (const styleEl of parsed.head.querySelectorAll("style")) {
                const next = document.createElement("style");
                const media = styleEl.getAttribute("media");
                if (media) next.setAttribute("media", media);
                next.textContent = styleEl.textContent ?? "";
                document.head.append(next);
            }

            document.body.replaceChildren();
            if (parsed.body) {
                for (const attr of Array.from(parsed.body.attributes)) {
                    const name = attr.name.toLowerCase();
                    if (
                        name === "class" ||
                        name === "id" ||
                        name === "dir" ||
                        name === "lang" ||
                        name === "style" ||
                        name.startsWith("data-")
                    ) {
                        document.body.setAttribute(attr.name, attr.value);
                    }
                }
                while (parsed.body.firstChild) {
                    document.body.append(
                        document.adoptNode(parsed.body.firstChild),
                    );
                }
            }

            const bootstrapData = document.createElement("script");
            bootstrapData.type = "application/json";
            bootstrapData.id = "skynet-bootstrap-data";
            bootstrapData.textContent = JSON.stringify({
                presentationId: frameId,
                snapshot: payload.snapshot,
                hostOrigin,
            });
            document.head.append(bootstrapData);

            const dispatchReadyEvents = () => {
                document.dispatchEvent(
                    new Event("DOMContentLoaded", {
                        bubbles: true,
                        cancelable: false,
                    }),
                );
                window.dispatchEvent(new Event("load"));
            };

            const bootstrapScript = document.createElement("script");
            bootstrapScript.src = "/app-bootstrap.js";
            bootstrapScript.async = false;
            bootstrapScript.onload = () => {
                const scripts = payload.scripts.filter(
                    (item: unknown): item is string =>
                        typeof item === "string" && item.length > 0,
                );
                if (scripts.length === 0) {
                    dispatchReadyEvents();
                    return;
                }
                let remaining = scripts.length;
                const finishOne = () => {
                    remaining -= 1;
                    if (remaining === 0) {
                        dispatchReadyEvents();
                    }
                };
                for (const item of scripts) {
                    const blobUrl = URL.createObjectURL(
                        new Blob([decodeBase64(item)], {
                            type: "text/javascript",
                        }),
                    );
                    const script = document.createElement("script");
                    script.src = blobUrl;
                    script.async = false;
                    const cleanup = () => {
                        URL.revokeObjectURL(blobUrl);
                        finishOne();
                    };
                    script.onload = cleanup;
                    script.onerror = cleanup;
                    document.body.append(script);
                }
            };
            document.head.append(bootstrapScript);
        };

        window.addEventListener("message", onInit);
        parent.postMessage(
            {
                channel: "skynet-view",
                kind: "catalog.frameReady",
                presentationId: frameId,
            },
            hostOrigin,
        );
    }
}
