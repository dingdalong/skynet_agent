import type {
    AppSnapshot,
    HostSnapshot,
    PaneToolbar,
    WorkspaceLayout,
} from "@skynet/contracts";
import { AppSurface } from "./app-surface";
import { blocksAppSurfaces, overlayClipPath } from "./app-presentation";
import type { HostChannel } from "./host-channel";

export class WorkspaceHost {
    #layer = document.createElement("div");
    #surfaces = new Map<string, AppSurface>();
    #toolbars = new Map<string, PaneToolbar>();
    #errors = new Map<string, string>();
    #previews = new Map<string, string>();
    #icons = new Map<string, { digest: string; url: string }>();
    #loadingIcons = new Set<string>();
    #disposed = false;
    #snapshot?: HostSnapshot;
    #revision = 0;

    constructor(private readonly channel: HostChannel) {
        this.#layer.dataset.webSurfaces = "";
        Object.assign(this.#layer.style, {
            position: "fixed",
            inset: "0",
            zIndex: "2",
            pointerEvents: "none",
        });
        document.body.append(this.#layer);
        window.addEventListener("message", this.onMessage);
    }

    private onMessage = (event: MessageEvent) => {
        for (const surface of this.#surfaces.values()) surface.receive(event);
    };

    private emitPreviews() {
        window.dispatchEvent(
            new CustomEvent("workspace:previews", {
                detail: Object.fromEntries(this.#previews),
            }),
        );
    }

    emitCurrentIcons() {
        this.emitIcons();
    }

    private emitIcons() {
        window.dispatchEvent(
            new CustomEvent("workspace:icons", {
                detail: Object.fromEntries(
                    Array.from(this.#icons, ([id, entry]) => [id, entry.url]),
                ),
            }),
        );
    }

    private clearIcons() {
        if (this.#icons.size === 0 && this.#loadingIcons.size === 0) return;
        for (const entry of this.#icons.values()) {
            URL.revokeObjectURL(entry.url);
        }
        this.#icons.clear();
        this.#loadingIcons.clear();
        this.emitIcons();
    }

    private syncAppIcons(value: HostSnapshot) {
        if (!value.user) {
            this.clearIcons();
            return;
        }
        const wanted = new Map<string, string>();
        for (const app of value.apps) {
            if (app.source === "catalog" && app.icon && app.digest) {
                wanted.set(app.id, app.digest);
            }
        }
        let changed = false;
        for (const [id, entry] of [...this.#icons.entries()]) {
            if (!wanted.has(id)) {
                URL.revokeObjectURL(entry.url);
                this.#icons.delete(id);
                changed = true;
            }
        }
        if (changed) this.emitIcons();
        for (const [appId, pkgDigest] of wanted.entries()) {
            if (this.#icons.get(appId)?.digest === pkgDigest) continue;
            const inflightKey = `${appId}:${pkgDigest}`;
            if (this.#loadingIcons.has(inflightKey)) continue;
            this.#loadingIcons.add(inflightKey);
            void this.channel
                .call<{ blob?: Blob } | null>("appIcon", {
                    appId,
                    digest: pkgDigest,
                })
                .then(
                    (res) => {
                        this.#loadingIcons.delete(inflightKey);
                        if (this.#disposed || !this.#snapshot?.user) return;
                        const current = this.#snapshot.apps.find(
                            (item) => item.id === appId,
                        );
                        if (
                            !current ||
                            current.source !== "catalog" ||
                            !current.icon ||
                            current.digest !== pkgDigest
                        ) {
                            return;
                        }
                        if (!(res?.blob instanceof Blob)) return;
                        const previous = this.#icons.get(appId);
                        const nextUrl = URL.createObjectURL(res.blob);
                        this.#icons.set(appId, {
                            digest: pkgDigest,
                            url: nextUrl,
                        });
                        if (previous) URL.revokeObjectURL(previous.url);
                        this.emitIcons();
                    },
                    () => {
                        this.#loadingIcons.delete(inflightKey);
                    },
                );
        }
    }

    captureVisiblePreviews(): Promise<void> {
        return Promise.all(
            Array.from(this.#surfaces.values(), (surface) =>
                surface.capturePreview(),
            ),
        ).then(() => {});
    }

    private remove(id: string) {
        this.#surfaces.get(id)?.dispose();
        this.#surfaces.delete(id);
        if (this.#previews.delete(id)) this.emitPreviews();
    }

    workspace(value: HostSnapshot) {
        if (this.#snapshot && value.revision < this.#snapshot.revision) return;
        this.#snapshot = value;
        for (const id of this.#surfaces.keys()) {
            const app = value.apps.find((item) => item.id === id);
            if (!value.user || !app || app.status === "stopped")
                this.remove(id);
        }
        this.syncAppIcons(value);
        window.dispatchEvent(
            new CustomEvent("workspace:snapshot", { detail: value }),
        );
    }

    app(snapshot: AppSnapshot) {
        this.#surfaces.get(snapshot.appId)?.snapshot(snapshot);
    }

    layout(layout: WorkspaceLayout) {
        if (
            layout.revision < this.#revision ||
            layout.revision < (this.#snapshot?.revision ?? 0)
        )
            return;
        this.#revision = layout.revision;
        for (const id of Object.keys(layout.frames)) {
            if (this.#surfaces.has(id)) continue;
            const target = this.#snapshot?.apps.find((app) => app.id === id);
            if (!target || target.status === "stopped") continue;
            const surface = new AppSurface(id, this.#layer, this.channel, {
                activate: () => {
                    const workspace = this.#snapshot?.workspace;
                    if (
                        workspace?.panes.length === 2 &&
                        workspace.panes.includes(id) &&
                        workspace.recent.find((app) =>
                            workspace.panes.includes(app),
                        ) !== id
                    )
                        void this.channel
                            .call("command", {
                                name: "restore",
                                input: { appId: id },
                            })
                            .catch((error) => {
                                window.dispatchEvent(
                                    new CustomEvent("workspace:error", {
                                        detail: String(error),
                                    }),
                                );
                            });
                },
                palette: () =>
                    window.dispatchEvent(
                        new CustomEvent("workspace:commandPalette"),
                    ),
                requestLogout: () =>
                    window.dispatchEvent(
                        new CustomEvent("workspace:requestLogout"),
                    ),
                preview: (dataUrl) => {
                    if (dataUrl) this.#previews.set(id, dataUrl);
                    else this.#previews.delete(id);
                    this.emitPreviews();
                },
                toolbar: (value) => {
                    if (value) this.#toolbars.set(id, value);
                    else this.#toolbars.delete(id);
                    window.dispatchEvent(
                        new CustomEvent("workspace:toolbars", {
                            detail: Object.fromEntries(this.#toolbars),
                        }),
                    );
                },
                error: (value) => {
                    if (value) this.#errors.set(id, value);
                    else this.#errors.delete(id);
                    window.dispatchEvent(
                        new CustomEvent("workspace:errors", {
                            detail: Object.fromEntries(this.#errors),
                        }),
                    );
                },
            });
            this.#surfaces.set(id, surface);
            void surface.reload();
        }
        const blocked = blocksAppSurfaces(layout);
        for (const [id, surface] of this.#surfaces)
            surface.layout(
                layout.frames[id],
                blocked,
                overlayClipPath(layout.frames[id], layout.overlays),
            );
    }

    toolbarAction(app: string, presentation: string, action: string) {
        this.#surfaces.get(app)?.toolbarAction(presentation, action);
    }

    async retry(id: string) {
        await this.channel.call("command", {
            name: "recover",
            input: { appId: id },
        });
        await this.#surfaces.get(id)?.reload();
    }

    dispose() {
        this.#disposed = true;
        window.removeEventListener("message", this.onMessage);
        this.clearIcons();
        for (const id of this.#surfaces.keys()) this.remove(id);
        this.#layer.remove();
    }
}
