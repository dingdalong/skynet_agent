import type {
    AppSnapshot,
    HostSnapshot,
    PaneToolbar,
    WorkspaceLayout,
} from "@skynet/contracts";
import { AppSurface } from "./app-surface";
import { overlayClipPath } from "./app-presentation";
import type { HostChannel } from "./host-channel";

export class WorkspaceHost {
    #layer = document.createElement("div");
    #surfaces = new Map<string, AppSurface>();
    #toolbars = new Map<string, PaneToolbar>();
    #errors = new Map<string, string>();
    #previews = new Map<string, string>();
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
        const blocked =
            layout.modal || layout.overlays.some((overlay) => overlay.capture);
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
        window.removeEventListener("message", this.onMessage);
        for (const id of this.#surfaces.keys()) this.remove(id);
        this.#layer.remove();
    }
}
