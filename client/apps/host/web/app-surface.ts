import type {
    AppSnapshot,
    PaneToolbar,
    WorkspaceRect,
} from "@skynet/contracts";
import {
    appPresentation,
    catalogPresentation,
    type CatalogPresentation,
    type PackagedAsset,
} from "./app-presentation";
import type { HostChannel } from "./host-channel";
import { toolbarItems } from "./surface-toolbar";

type Presentation = {
    html: string;
    styles?: string;
    source?: "builtin" | "catalog";
    assets?: Record<string, PackagedAsset>;
    name: string;
    snapshot: AppSnapshot;
};
type FrameMessage = {
    channel?: string;
    presentationId?: string;
    kind?: string;
    requestId?: string;
    dataUrl?: string;
    input?: Record<string, unknown>;
};

export class AppSurface {
    readonly frame = document.createElement("iframe");
    #id = "";
    #lease = "";
    #snapshot?: AppSnapshot;
    #ready = false;
    #attached = false;
    #unloaded = false;
    #active = false;
    #wasShown = false;
    #blocked = false;
    #disposed = false;
    #loading?: ReturnType<typeof setTimeout>;
    #previewTimer?: ReturnType<typeof setTimeout>;
    #previewWaiters: Array<() => void> = [];
    #toolbar: PaneToolbar["items"] = [];
    #pendingCatalog?: CatalogPresentation;

    constructor(
        readonly appId: string,
        layer: HTMLElement,
        private readonly channel: HostChannel,
        private readonly output: {
            toolbar(value?: PaneToolbar): void;
            error(value?: string): void;
            preview(dataUrl?: string): void;
            activate(): void;
            palette(): void;
            requestLogout(): void;
        },
    ) {
        // Let React handle submit events. Child CSP still blocks every form navigation.
        this.frame.setAttribute("sandbox", "allow-scripts allow-forms");
        this.frame.setAttribute("allow", "clipboard-write");
        this.frame.referrerPolicy = "no-referrer";
        Object.assign(this.frame.style, {
            position: "absolute",
            border: "0",
            display: "block",
            colorScheme: "normal",
        });
        this.renderVisibility();
        layer.append(this.frame);
    }

    async reload() {
        if (this.#disposed) return;
        clearTimeout(this.#loading);
        clearTimeout(this.#previewTimer);
        for (const finish of this.#previewWaiters.splice(0)) finish();
        this.#loading = undefined;
        this.#previewTimer = undefined;
        this.#ready = false;
        this.#attached = false;
        this.#unloaded = false;
        this.#wasShown = false;
        const old = this.#lease;
        const lease = (this.#lease = crypto.randomUUID());
        this.#id = "";
        this.#pendingCatalog = undefined;
        if (old)
            void this.channel.call("detach", { leaseId: old }).catch(() => {});
        this.#toolbar = [];
        this.output.toolbar();
        this.output.error();
        this.renderVisibility();
        try {
            const presentation = await this.channel.call<Presentation>(
                "attach",
                { appId: this.appId, leaseId: lease },
            );
            if (this.#disposed || this.#lease !== lease) return;
            const snapshot =
                this.#snapshot?.generation ===
                    presentation.snapshot.generation &&
                this.#snapshot.revision >= presentation.snapshot.revision
                    ? this.#snapshot
                    : presentation.snapshot;
            this.#snapshot = snapshot;
            // A failed runtime has no usable view; show the host retry entry instead.
            if (snapshot.error) {
                this.renderVisibility();
                this.output.error(snapshot.error);
                return;
            }
            this.#id = crypto.randomUUID();
            this.frame.title = presentation.name;
            if ((presentation.source ?? "builtin") === "catalog") {
                this.#pendingCatalog = catalogPresentation(
                    presentation.html,
                    this.#id,
                    snapshot,
                    location.origin,
                    presentation.styles ?? "",
                    presentation.assets ?? {},
                );
                this.frame.removeAttribute("srcdoc");
                this.frame.src =
                    "/catalog-frame.html?frame=" + encodeURIComponent(this.#id);
            } else {
                this.#pendingCatalog = undefined;
                this.frame.removeAttribute("src");
                this.frame.srcdoc = appPresentation(
                    presentation.html,
                    this.#id,
                    snapshot,
                    location.origin,
                    presentation.styles ?? "",
                );
            }
            this.updateTimer();
        } catch (error) {
            if (this.#lease === lease && !this.#disposed)
                this.output.error(
                    error instanceof Error ? error.message : String(error),
                );
        }
    }

    snapshot(snapshot: AppSnapshot) {
        if (this.#snapshot && snapshot.generation < this.#snapshot.generation)
            return;
        if (
            this.#snapshot?.generation === snapshot.generation &&
            snapshot.revision < this.#snapshot.revision
        )
            return;
        const newGeneration =
            this.#snapshot && snapshot.generation > this.#snapshot.generation;
        this.#snapshot = snapshot;
        if (newGeneration) void this.reload();
        else if (snapshot.error) {
            this.#ready = false;
            this.renderVisibility();
            this.output.error(snapshot.error);
        } else this.send("message", { kind: "snapshot", value: snapshot });
    }

    capturePreview(): Promise<void> {
        if (!this.#active || !this.#ready || this.#disposed || this.#unloaded) {
            return Promise.resolve();
        }
        return new Promise<void>((resolve) => {
            let done = false;
            const finish = () => {
                if (done) return;
                done = true;
                clearTimeout(timer);
                resolve();
            };
            const timer = setTimeout(finish, 180);
            this.#previewWaiters.push(finish);
            this.send("preview", {});
        });
    }

    layout(rect: WorkspaceRect | undefined, blocked: boolean, clip = "") {
        const nextActive = !!rect && rect.width > 0 && rect.height > 0;
        if (this.#active && !nextActive && this.#ready) {
            this.capturePreview();
        }
        this.#active = nextActive;
        this.#blocked = blocked;
        if (this.frame.style.clipPath !== clip)
            this.frame.style.clipPath = clip;
        if (rect) {
            const next = {
                left: rect.x,
                top: rect.y,
                width: rect.width,
                height: rect.height,
            };
            for (const [name, value] of Object.entries(next)) {
                const text = value + "px";
                if (this.frame.style.getPropertyValue(name) !== text)
                    this.frame.style.setProperty(name, text);
            }
        }
        this.renderVisibility();
        this.updateTimer();
    }

    private playOpenTransition() {
        const reduced =
            this.#snapshot?.preferences.reduceMotion ||
            matchMedia("(prefers-reduced-motion: reduce)").matches;
        if (reduced || typeof this.frame.animate !== "function") return;
        this.frame.animate(
            [
                {
                    filter: "blur(4px) brightness(0.97)",
                    opacity: 0.6,
                },
                {
                    filter: "blur(0px) brightness(1)",
                    opacity: 1,
                },
            ],
            {
                duration: 220,
                easing: "cubic-bezier(0.22, 1, 0.36, 1)",
            },
        );
    }

    private renderVisibility() {
        const shown = this.#active && this.#ready;
        this.frame.style.visibility = this.#active ? "visible" : "hidden";
        this.frame.style.opacity = shown ? "1" : "0";
        this.frame.style.pointerEvents =
            shown && !this.#blocked ? "auto" : "none";
        this.frame.inert = !shown || this.#blocked;
        if (shown && !this.#wasShown) {
            this.playOpenTransition();
        }
        this.#wasShown = shown;
    }

    private updateTimer() {
        if (!this.#id || !this.#active || this.#ready) {
            clearTimeout(this.#loading);
            this.#loading = undefined;
        } else if (!this.#loading) {
            const id = this.#id;
            this.#loading = setTimeout(() => {
                this.#loading = undefined;
                if (id === this.#id && !this.#ready)
                    this.output.error("应用界面未能就绪，请重载");
            }, 10_000);
        }
    }

    private send(kind: string, value: unknown) {
        // After pagehide the frame may hold another document; never post to it.
        if (this.#id && !this.#disposed && !this.#unloaded)
            this.frame.contentWindow?.postMessage(
                {
                    channel: "skynet-host",
                    presentationId: this.#id,
                    kind,
                    value,
                },
                "*",
            );
    }

    toolbarAction(presentationId: string, id: string) {
        if (
            presentationId !== this.#id ||
            !this.#toolbar.some((item) =>
                item.choices
                    ? item.choices.some((choice) => choice.id === id)
                    : item.id === id,
            )
        )
            return;
        this.send("toolbar", { presentationId, id });
    }

    receive(event: MessageEvent<FrameMessage>) {
        if (
            this.#disposed ||
            event.source !== this.frame.contentWindow ||
            event.origin !== "null"
        )
            return;
        const received = event.data;
        if (
            !this.#id ||
            received?.channel !== "skynet-view" ||
            received.presentationId !== this.#id ||
            typeof received.kind !== "string"
        )
            return;
        const { kind, requestId, input } = received;
        if (kind === "catalog.frameReady") {
            const payload = this.#pendingCatalog;
            if (
                !payload ||
                payload.presentationId !== this.#id ||
                this.#unloaded
            ) {
                void this.reload();
                return;
            }
            this.#pendingCatalog = undefined;
            this.send("catalog.init", {
                ...payload,
                snapshot: this.#snapshot ?? payload.snapshot,
            });
            return;
        }
        if (kind === "document.attached") {
            // srcdoc reload can commit the old markup after pagehide. Wait
            // for it to attach, then replace it with a fresh document identity.
            if (this.#attached || this.#unloaded) {
                void this.reload();
                return;
            }
            this.#attached = true;
            if (this.#snapshot)
                this.send("message", {
                    kind: "snapshot",
                    value: this.#snapshot,
                });
            return;
        }
        if (kind === "document.unload") {
            this.#unloaded = true;
            this.#ready = false;
            this.renderVisibility();
            this.updateTimer();
            return;
        }
        if (kind === "document.activate") {
            if (this.#active && this.#ready && !this.#blocked)
                this.output.activate();
            return;
        }
        if (kind === "document.palette") {
            if (this.#active && this.#ready && !this.#blocked)
                this.output.palette();
            return;
        }
        if (kind === "document.preview") {
            if (
                typeof received.dataUrl === "string" &&
                received.dataUrl.startsWith("data:image/jpeg;base64,") &&
                received.dataUrl.length <= 1_048_576
            ) {
                this.output.preview(received.dataUrl);
            }
            const waiters = this.#previewWaiters.splice(0);
            for (const finish of waiters) finish();
            return;
        }
        if (
            !requestId ||
            typeof requestId !== "string" ||
            requestId.length > 128
        )
            return;
        const from = this.#id;
        const reply = (value: unknown, error?: string) => {
            if (from === this.#id)
                this.send("message", { requestId, value, error });
        };
        try {
            if (
                kind === "http.upload" &&
                (!(input?.file instanceof Blob) ||
                    input.file.size > 64 * 1024 * 1024)
            )
                throw Error("上传文件无效或超过 64 MiB 上限");
            if (
                new TextEncoder().encode(JSON.stringify(input ?? {})).length >
                1_048_576
            )
                throw Error("应用请求超过上限");
            if (kind === "view.ready") {
                this.#ready = true;
                this.renderVisibility();
                this.updateTimer();
                this.output.error();
                clearTimeout(this.#previewTimer);
                this.#previewTimer = setTimeout(
                    () => this.capturePreview(),
                    280,
                );
                reply({});
            } else if (kind === "view.toolbar") {
                this.#toolbar = toolbarItems(this.appId, input?.items);
                this.output.toolbar({
                    presentationId: from,
                    items: this.#toolbar,
                });
                reply({});
            } else if (kind === "view.logout") {
                if (this.appId !== "settings")
                    throw Error("该应用无权请求退出登录");
                this.output.requestLogout();
                reply({});
            } else {
                void this.channel
                    .call("app", { leaseId: this.#lease, kind, input })
                    .then(
                        (value) => {
                            if (
                                kind === "apps.openTest" &&
                                value &&
                                typeof value === "object" &&
                                "__hostOpenUrl" in value &&
                                typeof (value as { __hostOpenUrl?: unknown })
                                    .__hostOpenUrl === "string"
                            ) {
                                const url = (value as { __hostOpenUrl: string })
                                    .__hostOpenUrl;
                                try {
                                    const parsed = new URL(url);
                                    const hostMatch =
                                        /^skynet-test-[0-9a-f]{12}-([0-9]+)\.localhost$/i.exec(
                                            parsed.hostname,
                                        );
                                    const actualPort = parsed.port
                                        ? Number(parsed.port)
                                        : parsed.protocol === "https:"
                                          ? 443
                                          : 80;
                                    if (
                                        (parsed.protocol !== "http:" &&
                                            parsed.protocol !== "https:") ||
                                        parsed.username ||
                                        parsed.password ||
                                        !hostMatch ||
                                        Number(hostMatch[1]) !== actualPort
                                    ) {
                                        reply(null, "无效的测试子域链接");
                                        return;
                                    }
                                    const opened = window.open(url, "_blank");
                                    if (!opened) {
                                        reply(
                                            null,
                                            "浏览器拦截了新标签页弹窗，请允许此站点弹出窗口后重试",
                                        );
                                        return;
                                    }
                                    try {
                                        opened.opener = null;
                                    } catch {
                                        // 忽略跨源窗口清理 opener 时的受限异常
                                    }
                                    // 票据与 URL 仅由宿主消费，不回传给子应用 iframe。
                                    reply({});
                                    return;
                                } catch {
                                    reply(null, "无效的测试子域链接");
                                    return;
                                }
                            }
                            if (
                                kind === "http.download" &&
                                value &&
                                typeof value === "object" &&
                                "__hostDownloadPath" in value &&
                                typeof (
                                    value as { __hostDownloadPath?: unknown }
                                ).__hostDownloadPath === "string"
                            ) {
                                const downloadPayload = value as {
                                    __hostDownloadPath: string;
                                    filename?: unknown;
                                };
                                const downloadPath =
                                    downloadPayload.__hostDownloadPath;
                                const filename =
                                    typeof downloadPayload.filename === "string"
                                        ? downloadPayload.filename
                                        : "download";
                                const prefix = `/apps/${encodeURIComponent(this.appId)}/`;
                                try {
                                    const parsed = new URL(
                                        downloadPath,
                                        location.origin,
                                    );
                                    if (
                                        parsed.origin !== location.origin ||
                                        !parsed.pathname.startsWith(prefix)
                                    ) {
                                        reply(null, "无效的下载路径");
                                        return;
                                    }
                                    const link = document.createElement("a");
                                    link.href = parsed.href;
                                    link.download = filename;
                                    link.rel = "noopener";
                                    link.style.display = "none";
                                    document.body.append(link);
                                    link.click();
                                    link.remove();
                                    reply({});
                                    return;
                                } catch {
                                    reply(null, "无效的下载路径");
                                    return;
                                }
                            }
                            reply(value);
                        },
                        (error: unknown) =>
                            reply(
                                null,
                                error instanceof Error
                                    ? error.message
                                    : String(error),
                            ),
                    );
            }
        } catch (error) {
            reply(null, error instanceof Error ? error.message : String(error));
        }
    }

    dispose() {
        this.#disposed = true;
        clearTimeout(this.#loading);
        clearTimeout(this.#previewTimer);
        for (const finish of this.#previewWaiters.splice(0)) finish();
        if (this.#lease)
            void this.channel
                .call("detach", { leaseId: this.#lease })
                .catch(() => {});
        this.frame.remove();
        this.output.toolbar();
        this.output.error();
        this.output.preview();
    }
}
