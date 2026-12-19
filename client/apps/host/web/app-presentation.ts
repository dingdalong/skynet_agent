import type {
    AppSnapshot,
    WorkspaceRect,
    WorkspaceLayout,
} from "@skynet/contracts";

export type PackagedAsset = {
    type: string;
    base64: string;
};

function generateNonce(): string {
    const bytes = new Uint8Array(16);
    crypto.getRandomValues(bytes);
    let binary = "";
    for (const value of bytes) binary += String.fromCharCode(value);
    return btoa(binary);
}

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

function rewriteCatalogHtml(
    html: string,
    assets: Record<string, PackagedAsset>,
    nonce: string,
): string {
    let rewritten = html.replace(/<base\b[^>]*>/gi, "");

    // Strip verified package stylesheet links; their rewritten CSS is already inlined in #skynet-app-styles.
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

    // Only rewrite empty <script src="./..."> tags whose target resolves to a verified package JS asset.
    // Inline scripts and external URLs never receive a nonce and remain blocked by CSP.
    rewritten = rewritten.replace(
        /<script\b([^>]*)>([\s\S]*?)<\/script>/gi,
        (tag, attrs: string, body: string) => {
            if (body.trim() !== "") return tag;
            const src = extractAttr(attrs, "src");
            if (!src) return tag;
            const resolved = resolveRelativeUiPath(src);
            if (
                !resolved ||
                !Object.hasOwn(assets, resolved) ||
                !/\.(?:m?js)$/i.test(resolved)
            )
                return tag;
            const asset = assets[resolved];
            return `<script defer nonce="${nonce}" src="data:text/javascript;base64,${asset.base64}"></script>`;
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

    return rewritten;
}

export function appPresentation(
    html: string,
    id: string,
    snapshot: AppSnapshot,
    origin: string,
    styles = "",
    source: "builtin" | "catalog" = "builtin",
    assets?: Record<string, PackagedAsset>,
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

    if (source === "catalog") {
        const nonce = generateNonce();
        const policy = [
            "default-src 'none'",
            "script-src 'nonce-" + nonce + "'",
            "style-src 'unsafe-inline'",
            "img-src data:",
            "font-src data:",
            "connect-src 'none'",
            "base-uri 'none'",
            "form-action 'none'",
            "frame-src 'none'",
            "object-src 'none'",
        ].join("; ");
        const prelude =
            '<meta http-equiv="Content-Security-Policy" content="' +
            policy +
            '">' +
            inlineStyles +
            '<script type="application/json" id="skynet-bootstrap-data">' +
            data +
            "</script>" +
            '<script nonce="' +
            nonce +
            '" src="' +
            origin +
            '/app-bootstrap.js"></script>';
        const body = rewriteCatalogHtml(stripped, assets ?? {}, nonce).replace(
            /^\s*<!doctype\b[^>]*>/i,
            "",
        );
        // 始终在不受信任的目录 HTML 之前注入 DOCTYPE 与 <head> 内的 CSP 元标签，避免被注释或 <title> 吞掉。
        return "<!doctype html><head>" + prelude + "</head>" + body;
    }

    const base = new URL(
        "/builtins/" + encodeURIComponent(snapshot.appId) + ".skapp/ui/",
        origin,
    );
    const policy = [
        "default-src 'none'",
        "script-src " + origin,
        "style-src " + origin + " 'unsafe-inline'",
        "img-src " + origin + " data:",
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
