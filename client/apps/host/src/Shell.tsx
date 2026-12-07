import {
    useEffect,
    useLayoutEffect,
    useMemo,
    useState,
    useSyncExternalStore,
} from "react";
import {
    Center,
    LayerProvider,
    Spinner,
    Theme,
    useToast,
} from "@astryxdesign/core";
import { InternationalizationProvider } from "@astryxdesign/core/i18n";
import chinese from "@astryxdesign/core/locales/zh-CN.generated.js";
import { neutralTheme } from "@astryxdesign/theme-neutral/built";
import { createHostStore } from "../../../packages/host-bridge/src";
import {
    collectShellOverlays,
    OVERLAY_SELECTOR,
} from "../../../packages/workspace/src/overlays";
import { Workspace } from "../../../packages/workspace/src/Workspace";
import { Login, type GatewayInput } from "./Login";
import type {
    HostSnapshot,
    PaneToolbar,
    WorkspaceHostMessage,
} from "@skynet/contracts";
import { tokens, hostTheme } from "@skynet/tokens";
import { installNativeInteraction } from "../../../packages/tokens/native-interaction";
import { installAutoHideScrollbars } from "../../../packages/tokens/scrollbars";
import "@astryxdesign/core/reset.css";
import "@astryxdesign/core/astryx.css";
import "@astryxdesign/theme-neutral/theme.css";
import "../../../packages/tokens/theme.css";
import "../../../packages/app-sdk/src/viewport.css";

export type HostPost = (value: WorkspaceHostMessage) => Promise<unknown>;

async function readRegistrationStatus(post: HostPost, url: string) {
    const response = (await post({
        kind: "command",
        name: "registration.status",
        input: { url },
    })) as unknown as { status?: string } | null;
    const status = response?.status;
    if (status === "setup_required" || status === "open" || status === "closed")
        return status;
    throw Error("服务器未返回有效注册状态");
}

function createWorkspaceStore(post: HostPost) {
    return createHostStore({
        async command(name, input) {
            const next = await post({ kind: "command", name, input });
            if (!next) throw Error("工作区未响应");
            return next as HostSnapshot;
        },
        subscribe(accept) {
            const listener = (event: Event) =>
                accept((event as CustomEvent<HostSnapshot>).detail);
            window.addEventListener("workspace:snapshot", listener);
            void post({ kind: "initial" })
                .then((next) => next && accept(next as HostSnapshot))
                .catch(report);
            return () =>
                window.removeEventListener("workspace:snapshot", listener);
        },
    });
}
function report(error: unknown) {
    const detail =
        error instanceof Error && error.message ? error.message : String(error);
    window.dispatchEvent(new CustomEvent("workspace:error", { detail }));
}

function syncThemeColorMeta(color: string) {
    const metas = Array.from(
        document.querySelectorAll<HTMLMetaElement>('meta[name="theme-color"]'),
    );
    if (metas.length === 0) {
        const meta = document.createElement("meta");
        meta.name = "theme-color";
        meta.content = color;
        document.head.append(meta);
        return;
    }
    const [primary, ...rest] = metas;
    primary.removeAttribute("media");
    primary.content = color;
    for (const extra of rest) extra.remove();
}
function ShellErrorToast() {
    const showToast = useToast();
    useEffect(() => {
        const fail = (event: Event) => {
            const detail = (event as CustomEvent<string>).detail;
            if (!detail) return;
            showToast({
                type: "error",
                body: `工作区操作失败：${detail}`,
                uniqueID: "workspace-error",
            });
        };
        window.addEventListener("workspace:error", fail);
        return () => window.removeEventListener("workspace:error", fail);
    }, [showToast]);
    return null;
}
export function WorkspaceShell({
    post,
    gateway,
}: {
    post: HostPost;
    gateway: GatewayInput;
}) {
    const store = useMemo(() => createWorkspaceStore(post), [post]);
    const registrationStatus = useMemo(
        () => (url: string) => readRegistrationStatus(post, url),
        [post],
    );
    const snapshot = useSyncExternalStore(store.subscribe, store.getSnapshot);
    const [errors, setErrors] = useState<Record<string, string>>({});
    const [toolbars, setToolbars] = useState<Record<string, PaneToolbar>>({});
    const [previews, setPreviews] = useState<Record<string, string>>({});

    useEffect(() => installAutoHideScrollbars(), []);
    useEffect(() => installNativeInteraction(), []);

    useLayoutEffect(() => {
        const surfaces = (event: Event) =>
            setErrors((event as CustomEvent<Record<string, string>>).detail);
        const controls = (event: Event) =>
            setToolbars(
                (event as CustomEvent<Record<string, PaneToolbar>>).detail,
            );
        const previewUpdate = (event: Event) =>
            setPreviews(
                (event as CustomEvent<Record<string, string>>).detail ?? {},
            );
        const windowControls = (event: Event) => {
            const { end, height } = (
                event as CustomEvent<{ end: number; height: number }>
            ).detail;
            document.documentElement.style.setProperty(
                "--window-controls-end",
                `${end}px`,
            );
            document.documentElement.style.setProperty(
                "--window-controls-height",
                `${height}px`,
            );
        };
        const safeArea = (event: Event) => {
            const detail = (
                event as CustomEvent<{
                    top?: number;
                    bottom?: number;
                    left?: number;
                    right?: number;
                }>
            ).detail;
            if (!detail) return;
            document.documentElement.style.setProperty(
                "--safe-area-top",
                `${detail.top ?? 0}px`,
            );
            document.documentElement.style.setProperty(
                "--safe-area-bottom",
                `${detail.bottom ?? 0}px`,
            );
            document.documentElement.style.setProperty(
                "--safe-area-left",
                `${detail.left ?? 0}px`,
            );
            document.documentElement.style.setProperty(
                "--safe-area-right",
                `${detail.right ?? 0}px`,
            );
        };
        window.addEventListener("workspace:errors", surfaces);
        window.addEventListener("workspace:toolbars", controls);
        window.addEventListener("workspace:previews", previewUpdate);
        window.addEventListener("workspace:windowControls", windowControls);
        window.addEventListener("workspace:safeArea", safeArea);
        return () => {
            window.removeEventListener("workspace:errors", surfaces);
            window.removeEventListener("workspace:toolbars", controls);
            window.removeEventListener("workspace:previews", previewUpdate);
            window.removeEventListener(
                "workspace:windowControls",
                windowControls,
            );
            window.removeEventListener("workspace:safeArea", safeArea);
        };
    }, []);
    useLayoutEffect(() => {
        if (!snapshot) return;
        const preferences = snapshot.preferences;
        document.documentElement.dataset.reduceMotion = String(
            preferences.reduceMotion,
        );
        document.documentElement.toggleAttribute(
            "data-astryx-reduced-motion",
            preferences.reduceMotion,
        );
        if (snapshot.capabilities?.platform) {
            document.documentElement.dataset.platform =
                snapshot.capabilities.platform;
        }
        const media = matchMedia("(prefers-color-scheme: dark)");
        const sync = () => {
            const frames: Record<string, DOMRect> = {};
            for (const slot of document.querySelectorAll<HTMLElement>(
                "[data-app-slot]",
            ))
                frames[slot.dataset.appSlot!] = slot
                    .getBoundingClientRect()
                    .toJSON();
            const dark =
                preferences.appearance === "dark" ||
                (preferences.appearance === "system" && media.matches);
            const mode = dark ? "dark" : "light";
            const desktop = snapshot.workspace.mode !== "apps";
            const background = hostTheme[mode].background;
            const chrome = desktop
                ? tokens.wallpapers[preferences.wallpaper][mode]
                : [background];
            syncThemeColorMeta(chrome[0]);
            const rects = (selector: string) =>
                Array.from(document.querySelectorAll(selector), (element) =>
                    element.getBoundingClientRect(),
                )
                    .filter((rect) => rect.width > 0 && rect.height > 0)
                    .map((rect) => rect.toJSON());
            const { overlays, modal } = collectShellOverlays(document);
            void post({
                kind: "layout",
                frames,
                revision: snapshot.revision,
                background,
                chrome,
                lightStatus: dark,
                overlays,
                modal,
                titlebars: rects('[role="toolbar"]:not([aria-label="Dock"])'),
                buttons: rects(
                    '[role="toolbar"] :is(button, a, input, [role="button"])',
                ),
            }).catch(report);
        };
        const observer = new ResizeObserver(sync);
        const root = document.querySelector("#root")!;
        const observe = () => {
            observer.disconnect();
            observer.observe(root);
            root.querySelectorAll("[data-app-slot]").forEach((slot) =>
                observer.observe(slot),
            );
            document
                .querySelectorAll(OVERLAY_SELECTOR)
                .forEach((overlay) => observer.observe(overlay));
            document
                .querySelectorAll("[data-toast-id] .astryx-toast")
                .forEach((toast) => observer.observe(toast));
            sync();
        };
        const onToggle = () => {
            observe();
            requestAnimationFrame(sync);
        };
        const mutation = new MutationObserver((records) => {
            if (
                records.every(
                    ({ target }) =>
                        target instanceof Element &&
                        target.closest("[data-web-surfaces]"),
                )
            )
                return;
            observe();
        });
        mutation.observe(document.body, {
            childList: true,
            subtree: true,
            attributes: true,
            attributeFilter: [
                "data-app-slot",
                "style",
                "aria-expanded",
                "open",
                "class",
                "popover",
                "role",
                "data-toast-id",
                "data-workspace-overlay",
            ],
        });
        observe();
        media.addEventListener("change", sync);
        document.addEventListener("toggle", onToggle, true);
        document.addEventListener("transitionend", sync, true);
        document.addEventListener("animationend", sync, true);
        return () => {
            observer.disconnect();
            mutation.disconnect();
            media.removeEventListener("change", sync);
            document.removeEventListener("toggle", onToggle, true);
            document.removeEventListener("transitionend", sync, true);
            document.removeEventListener("animationend", sync, true);
        };
    }, [snapshot, post]);
    return (
        <Theme
            theme={neutralTheme}
            mode={snapshot?.preferences.appearance ?? "system"}
        >
            <InternationalizationProvider
                locale="zh-CN"
                messages={{ "zh-CN": chinese }}
            >
                <LayerProvider toast={{ position: "bottomEnd", maxVisible: 3 }}>
                    <ShellErrorToast />
                    {!snapshot ||
                    (!snapshot.user &&
                        snapshot.auth?.status === "restoring") ? (
                        <ShellFrame
                            label={
                                snapshot ? "正在恢复登录…" : "正在载入工作区"
                            }
                        />
                    ) : !snapshot.user ? (
                        <Login
                            gateway={gateway}
                            auth={snapshot.auth}
                            login={(
                                url,
                                username,
                                password,
                                rememberMe,
                                bootstrapKey,
                            ) =>
                                bootstrapKey === undefined
                                    ? store.command("login", {
                                          url,
                                          username,
                                          password,
                                          rememberMe,
                                      })
                                    : store.command("register", {
                                          url,
                                          username,
                                          password,
                                          rememberMe,
                                          bootstrapKey,
                                      })
                            }
                            retryAutoLogin={() =>
                                store.command("auth.retry", {})
                            }
                            forgetSavedLogin={() =>
                                store.command("auth.forget", {})
                            }
                            registrationStatus={registrationStatus}
                        />
                    ) : (
                        <Workspace
                            snapshot={snapshot}
                            errors={errors}
                            toolbars={toolbars}
                            previews={previews}
                            activate={(appId, presentationId, action) => {
                                void post({
                                    kind: "toolbarAction",
                                    appId,
                                    presentationId,
                                    action,
                                }).catch(report);
                            }}
                            retry={(id) => {
                                void post({ kind: "retry", id }).catch(report);
                            }}
                            execute={(name, input) => {
                                return store.command(name, input).then(
                                    () => true,
                                    (error) => {
                                        report(error);
                                        return false;
                                    },
                                );
                            }}
                        />
                    )}
                </LayerProvider>
            </InternationalizationProvider>
        </Theme>
    );
}
export function ShellFrame({
    label = "正在载入工作区",
}: {
    label?: string;
} = {}) {
    return (
        <Center height="100dvh">
            <Spinner label={label} />
        </Center>
    );
}
