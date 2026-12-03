import type {
    AppSnapshot,
    WorkspaceRect,
    WorkspaceLayout,
} from "@skynet/contracts";

export function appPresentation(
    html: string,
    id: string,
    snapshot: AppSnapshot,
    origin: string,
    styles = "",
) {
    const base = new URL(
        "/builtins/" + encodeURIComponent(snapshot.appId) + ".skapp/ui/",
        origin,
    );
    const data = JSON.stringify({
        presentationId: id,
        snapshot,
        hostOrigin: origin,
    })
        .replaceAll("<", "\\u003c")
        .replaceAll("\u2028", "\\u2028")
        .replaceAll("\u2029", "\\u2029");
    const policy = [
        "default-src 'none'",
        "script-src " + origin,
        "style-src " + origin + " 'unsafe-inline'",
        "img-src " + origin + " data:",
        "font-src " + origin,
        "connect-src 'none'",
        "base-uri " + origin,
        "form-action 'none'",
        "frame-src 'none'",
        "object-src 'none'",
    ].join("; ");
    const inlineStyles = styles
        ? '<style id="skynet-app-styles">' +
          styles.replaceAll("</style", "<\\/style") +
          "</style>"
        : "";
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
    const source = html.replace(
        /<meta\b[^>]*http-equiv\s*=\s*["']Content-Security-Policy["'][^>]*>/gi,
        "",
    );
    if (!/<head(?:\s[^>]*)?>/i.test(source)) throw Error("内置应用缺少 head");
    return source.replace(/<head(?:\s[^>]*)?>/i, (head) => head + prelude);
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
