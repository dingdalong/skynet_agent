import type {
    AppSnapshot,
    WorkspaceRect,
    WorkspaceLayout,
} from "@skynet/contracts";

export type PackagedAsset = {
    type: string;
    base64: string;
};

export type CatalogPresentation = {
    presentationId: string;
    snapshot: AppSnapshot;
    hostOrigin: string;
    styles: string;
    html: string;
    scripts: string[];
};

function resolveRelativeUiPath(rawRef: string): string | null {
    const trimmed = rawRef.trim();
    if (
        !trimmed ||
        trimmed.startsWith("#") ||
        trimmed.startsWith("//") ||
        /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(trimmed)
    )
        return null;
    const clean = trimmed.split(/[?#]/, 1)[0];
    if (!clean || clean.startsWith("/")) return null;
    const stack: string[] = [];
    for (const part of clean.split("/")) {
        if (!part || part === ".") continue;
        if (part === "..") {
            if (!stack.length) return null;
            stack.pop();
        } else {
            stack.push(part);
        }
    }
    return stack.length ? stack.join("/") : null;
}

function extractAttr(attrs: string, name: string): string | null {
    const pattern = new RegExp(
        `\\b${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)'|([^\\s"'=<>` + "`" + `]+))`,
        "i",
    );
    const match = pattern.exec(attrs);
    return match ? (match[1] ?? match[2] ?? match[3] ?? "") : null;
}

function replaceAttr(tag: string, name: string, nextValue: string): string {
    const pattern = new RegExp(
        `(\\b${name}\\s*=\\s*)(?:"[^"]*"|'[^']*'|[^\\s"'=<>` + "`" + `]+)`,
        "i",
    );
    return tag.replace(
        pattern,
        (_match, prefix: string) => `${prefix}"${nextValue}"`,
    );
}

function extractCatalogAssets(
    html: string,
    assets: Record<string, PackagedAsset>,
): { html: string; scripts: string[] } {
    const scripts: string[] = [];
    let rewritten = html
        .replace(/<base\b[^>]*>/gi, "")
        .replace(
            /<meta\b[^>]*http-equiv\s*=\s*["']Content-Security-Policy["'][^>]*>/gi,
            "",
        );

    // Strip verified package stylesheet links; their rewritten CSS is injected via #skynet-app-styles.
    rewritten = rewritten.replace(/<link\b([^>]*)>/gi, (tag, attrs: string) => {
        const rel = (extractAttr(attrs, "rel") ?? "").toLowerCase();
        const href = extractAttr(attrs, "href");
        if (!href) return tag;
        const resolved = resolveRelativeUiPath(href);
        if (!resolved || !Object.hasOwn(assets, resolved)) return tag;
        const asset = assets[resolved];
        if (rel.split(/\s+/).includes("stylesheet")) return "";
        if (
            rel
                .split(/\s+/)
                .some((token) => token === "icon" || token === "shortcut")
        ) {
            return replaceAttr(
                tag,
                "href",
                `data:${asset.type};base64,${asset.base64}`,
            );
        }
        return tag;
    });

    // Extract ONLY empty <script src="./..."> tags whose target resolves to a verified package JS asset.
    // All <script> tags (including inline or external scripts) are removed from the HTML payload.
    rewritten = rewritten.replace(
        /<script\b([^>]*)>([\s\S]*?)<\/script>/gi,
        (_tag, attrs: string, body: string) => {
            if (body.trim() !== "") return "";
            const src = extractAttr(attrs, "src");
            if (!src) return "";
            const resolved = resolveRelativeUiPath(src);
            if (
                !resolved ||
                !Object.hasOwn(assets, resolved) ||
                !/\.(?:m?js)$/i.test(resolved)
            )
                return "";
            scripts.push(assets[resolved].base64);
            return "";
        },
    );

    // Inline verified package images and media sources referenced in static HTML.
    rewritten = rewritten.replace(
        /<(img|source)\b([^>]*)>/gi,
        (tag, _el: string, attrs: string) => {
            const src = extractAttr(attrs, "src");
            if (!src) return tag;
            const resolved = resolveRelativeUiPath(src);
            if (
                !resolved ||
                !Object.hasOwn(assets, resolved) ||
                /\.(?:m?js|html?)$/i.test(resolved)
            )
                return tag;
            const asset = assets[resolved];
            return replaceAttr(
                tag,
                "src",
                `data:${asset.type};base64,${asset.base64}`,
            );
        },
    );

    return { html: rewritten, scripts };
}

export function catalogPresentation(
    html: string,
    id: string,
    snapshot: AppSnapshot,
    origin: string,
    styles = "",
    assets: Record<string, PackagedAsset> = {},
): CatalogPresentation {
    const extracted = extractCatalogAssets(html, assets);
    return {
        presentationId: id,
        snapshot,
        hostOrigin: origin,
        styles,
        html: extracted.html,
        scripts: extracted.scripts,
    };
}

export function appPresentation(
    html: string,
    id: string,
    snapshot: AppSnapshot,
    origin: string,
    styles = "",
) {
    const data = JSON.stringify({
        presentationId: id,
        snapshot,
        hostOrigin: origin,
    })
        .replaceAll("<", "\\u003c")
        .replaceAll("\u2028", "\\u2028")
        .replaceAll("\u2029", "\\u2029");
    const inlineStyles = styles
        ? '<style id="skynet-app-styles">' +
          styles.replace(/<\/style/gi, "<\\/style") +
          "</style>"
        : "";
    const stripped = html.replace(
        /<meta\b[^>]*http-equiv\s*=\s*["']Content-Security-Policy["'][^>]*>/gi,
        "",
    );

    const base = new URL(
        "/builtins/" + encodeURIComponent(snapshot.appId) + ".skapp/ui/",
        origin,
    );
    const policy = [
        "default-src 'none'",
        "script-src " + origin,
        "style-src " + origin + " 'unsafe-inline'",
        "img-src " + origin + " data: blob:",
        "font-src " + origin + " data:",
        "connect-src 'none'",
        "base-uri " + origin,
        "form-action 'none'",
        "frame-src 'none'",
        "object-src 'none'",
    ].join("; ");
    const prelude =
        '<meta http-equiv="Content-Security-Policy" content="' +
        policy +
        '">' +
        '<base href="' +
        base.href +
        '">' +
        inlineStyles +
        '<script type="application/json" id="skynet-bootstrap-data">' +
        data +
        "</script>" +
        '<script src="' +
        origin +
        '/app-bootstrap.js"></script>';
    if (!/<head(?:\s[^>]*)?>/i.test(stripped)) throw Error("内置应用缺少 head");
    return stripped.replace(/<head(?:\s[^>]*)?>/i, (head) => head + prelude);
}

export function blocksAppSurfaces(
    layout: Pick<WorkspaceLayout, "modal" | "overlays">,
) {
    return (
        layout.modal ||
        layout.overlays.some((overlay) => overlay.input === "window")
    );
}

export function overlayClipPath(
    rect: WorkspaceRect | undefined,
    overlays: WorkspaceLayout["overlays"],
) {
    if (!rect) return "";
    const holes = overlays.filter(
        (o) =>
            !o.topLayer &&
            o.x < rect.x + rect.width &&
            rect.x < o.x + o.width &&
            o.y < rect.y + rect.height &&
            rect.y < o.y + o.height,
    );
    if (!holes.length) return "";
    const path = [`M0 0 H${rect.width} V${rect.height} H0 Z`];
    for (const hole of holes) {
        const x = hole.x - rect.x,
            y = hole.y - rect.y,
            right = x + hole.width,
            bottom = y + hole.height;
        const r = Math.min(hole.radius, hole.width / 2, hole.height / 2);
        path.push(
            `M${x + r} ${y} H${right - r} Q${right} ${y} ${right} ${y + r} V${bottom - r} Q${right} ${bottom} ${right - r} ${bottom} H${x + r} Q${x} ${bottom} ${x} ${bottom - r} V${y + r} Q${x} ${y} ${x + r} ${y} Z`,
        );
    }
    return `path(evenodd, "${path.join(" ")}")`;
}
