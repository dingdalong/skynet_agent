import {
    useEffect,
    useLayoutEffect,
    useMemo,
    useRef,
    useState,
    useSyncExternalStore,
    type ReactNode,
} from "react";
import {
    Button,
    Center,
    EmptyState,
    HStack,
    LayerProvider,
    Spinner,
    Theme,
    VStack,
    useToast,
} from "@astryxdesign/core";
import { InternationalizationProvider } from "@astryxdesign/core/i18n";
import chinese from "@astryxdesign/core/locales/zh-CN.generated.js";
import { neutralTheme } from "@astryxdesign/theme-neutral/built";
import { createHostStore } from "../../../packages/host-bridge/src";
import {
    collectShellOverlays,
    collectShellToolbarGeometry,
    OVERLAY_SELECTOR,
    SHELL_TITLEBAR_SELECTOR,
} from "../../../packages/workspace/src/overlays";
import { applyDocumentGlassIntensity } from "../../../packages/ui/src/glassMaterial";
import { Workspace } from "../../../packages/workspace/src/Workspace";
import { Login, type GatewayInput } from "./Login";
import {
    DEFAULT_GLASS_INTENSITY,
    type HostSnapshot,
    type PaneToolbar,
    type WorkspaceHostMessage,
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
    const [webIcons, setWebIcons] = useState<Record<string, string>>({});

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
        const iconUpdate = (event: Event) =>
            setWebIcons(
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
        const accessibility = (event: Event) => {
            const detail = (
                event as CustomEvent<{ reduceTransparency?: boolean }>
            ).detail;
            if (!detail) return;
            document.documentElement.dataset.reduceTransparency = String(
                Boolean(detail.reduceTransparency),
            );
        };
        window.addEventListener("workspace:errors", surfaces);
        window.addEventListener("workspace:toolbars", controls);
        window.addEventListener("workspace:previews", previewUpdate);
        window.addEventListener("workspace:icons", iconUpdate);
        window.addEventListener("workspace:windowControls", windowControls);
        window.addEventListener("workspace:safeArea", safeArea);
        window.addEventListener("workspace:accessibility", accessibility);
        return () => {
            window.removeEventListener("workspace:errors", surfaces);
            window.removeEventListener("workspace:toolbars", controls);
            window.removeEventListener("workspace:previews", previewUpdate);
            window.removeEventListener("workspace:icons", iconUpdate);
            window.removeEventListener(
                "workspace:windowControls",
                windowControls,
            );
            window.removeEventListener("workspace:safeArea", safeArea);
            window.removeEventListener(
                "workspace:accessibility",
                accessibility,
            );
        };
    }, []);
    const activeUserId = snapshot?.user?.userId ?? null;
    const prevUserIdRef = useRef<string | null>(null);
    useLayoutEffect(() => {
        const previous = prevUserIdRef.current;
        prevUserIdRef.current = activeUserId;
        if (previous !== null && previous !== activeUserId) {
            setErrors({});
            setToolbars({});
            setPreviews({});
            setWebIcons({});
        }
    }, [activeUserId]);
    const appIcons = useMemo<Record<string, string>>(() => {
        if (!snapshot) return {};
        const platform = snapshot.capabilities?.platform;
        if (platform === "macos" || platform === "ios") {
            const next: Record<string, string> = {};
            for (const item of snapshot.apps) {
                if (item.source === "catalog" && item.icon && item.digest) {
                    next[item.id] =
                        `skynet-host://workspace/_app-icon/${encodeURIComponent(item.id)}/${encodeURIComponent(item.digest)}`;
                }
            }
            return next;
        }
        return webIcons;
    }, [snapshot, webIcons]);
    const effectiveGlassIntensity = snapshot?.user
        ? snapshot.preferences.glassIntensity
        : DEFAULT_GLASS_INTENSITY;
    useLayoutEffect(() => {
        applyDocumentGlassIntensity(effectiveGlassIntensity, true);
    }, [effectiveGlassIntensity]);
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
            const desktop =
                Boolean(snapshot.user) && snapshot.workspace.mode !== "apps";
            const background = hostTheme[mode].background;
            const chrome = desktop
                ? tokens.wallpapers[preferences.wallpaper][mode]
                : [background];
            syncThemeColorMeta(chrome[0]);
            const { overlays, modal } = collectShellOverlays(document);
            const { titlebars, buttons } =
                collectShellToolbarGeometry(document);
            void post({
                kind: "layout",
                frames,
                revision: snapshot.revision,
                background,
                chrome,
                lightStatus: dark,
                overlays,
                modal,
                titlebars,
                buttons,
            }).catch(report);
        };
        const RELEVANT_TARGET_SELECTOR = `${OVERLAY_SELECTOR}, [data-app-slot], [data-toast-id], ${SHELL_TITLEBAR_SELECTOR}`;
        const IGNORED_SUBTREE_SELECTOR =
            "[data-web-surfaces], [data-launcher], [data-overview-card], [data-drag-preview]";
        let syncFrame = 0;
        let pendingObserve = false;
        const flush = () => {
            syncFrame = 0;
            if (pendingObserve) {
                pendingObserve = false;
                observe();
                return;
            }
            sync();
        };
        const scheduleSync = (reobserve = false) => {
            if (reobserve) pendingObserve = true;
            // L-071: hidden/occluded WebViews suspend animation frames; sync immediately.
            if (document.hidden) {
                if (syncFrame) {
                    cancelAnimationFrame(syncFrame);
                    syncFrame = 0;
                }
                flush();
                return;
            }
            if (!syncFrame) {
                syncFrame = requestAnimationFrame(flush);
            }
        };
        const observer = new ResizeObserver(() => scheduleSync(false));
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
            scheduleSync(false);
        };
        const hasRelevantNode = (nodes: NodeList) =>
            Array.from(nodes).some(
                (node) =>
                    node instanceof Element &&
                    (node.matches(RELEVANT_TARGET_SELECTOR) ||
                        node.querySelector(RELEVANT_TARGET_SELECTOR) !== null),
            );
        const isRelevantRecord = (record: MutationRecord) => {
            const target = record.target;
            if (
                target instanceof Element &&
                target.closest("[data-web-surfaces]")
            ) {
                return false;
            }
            if (record.type === "childList") {
                if (
                    target instanceof Element &&
                    target.closest(IGNORED_SUBTREE_SELECTOR) &&
                    !hasRelevantNode(record.addedNodes) &&
                    !hasRelevantNode(record.removedNodes)
                ) {
                    return false;
                }
                return true;
            }
            if (
                record.attributeName === "style" ||
                record.attributeName === "class"
            ) {
                if (!(target instanceof Element)) return false;
                if (
                    target.closest(IGNORED_SUBTREE_SELECTOR) &&
                    !target.matches(RELEVANT_TARGET_SELECTOR)
                ) {
                    return false;
                }
                return Boolean(target.closest(RELEVANT_TARGET_SELECTOR));
            }
            return true;
        };
        const mutation = new MutationObserver((records) => {
            if (!records.some(isRelevantRecord)) return;
            scheduleSync(true);
        });
        const onMotionEnd = (event: Event) => {
            const target = event.target;
            if (
                target instanceof Element &&
                target.closest(RELEVANT_TARGET_SELECTOR)
            ) {
                scheduleSync(false);
            }
        };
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
        const onVisibilityChange = () => {
            if (document.hidden && syncFrame) {
                cancelAnimationFrame(syncFrame);
                syncFrame = 0;
                flush();
            }
        };
        observe();
        media.addEventListener("change", sync);
        document.addEventListener("visibilitychange", onVisibilityChange);
        document.addEventListener("toggle", onToggle, true);
        document.addEventListener("transitionend", onMotionEnd, true);
        document.addEventListener("animationend", onMotionEnd, true);
        return () => {
            if (syncFrame) cancelAnimationFrame(syncFrame);
            observer.disconnect();
            mutation.disconnect();
            media.removeEventListener("change", sync);
            document.removeEventListener(
                "visibilitychange",
                onVisibilityChange,
            );
            document.removeEventListener("toggle", onToggle, true);
            document.removeEventListener("transitionend", onMotionEnd, true);
            document.removeEventListener("animationend", onMotionEnd, true);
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
                    ) : !snapshot.user &&
                      snapshot.auth?.status === "test_expired" ? (
                        <ShellStatusContainer>
                            <EmptyState
                                title="测试会话已失效"
                                description={
                                    snapshot.auth.message ||
                                    "请回应用中心重新打开测试版。"
                                }
                            />
                        </ShellStatusContainer>
                    ) : !snapshot.user &&
                      snapshot.auth?.status === "retry" &&
                      snapshot.auth.testSubdomain ? (
                        <ShellStatusContainer>
                            <VStack gap={4} hAlign="center">
                                <EmptyState
                                    title="暂时无法连接测试会话"
                                    description={
                                        snapshot.auth.message ||
                                        "请稍后重试，或回应用中心重新打开测试版。"
                                    }
                                />
                                <Button
                                    label="重试连接"
                                    variant="primary"
                                    onClick={() =>
                                        void store.command("auth.retry", {})
                                    }
                                />
                            </VStack>
                        </ShellStatusContainer>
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
                    ) : snapshot.testScope &&
                      snapshot.workspace.mode !== "apps" ? (
                        <ShellFrame label="正在载入测试版应用…" />
                    ) : (
                        <Workspace
                            key={snapshot.user.userId}
                            snapshot={snapshot}
                            errors={errors}
                            toolbars={toolbars}
                            previews={previews}
                            appIcons={appIcons}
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
function ShellStatusContainer({ children }: { children: ReactNode }) {
    return (
        <VStack
            as="main"
            height="100dvh"
            width="100%"
            style={{
                backgroundColor: "var(--color-background-body)",
                minHeight: 0,
            }}
        >
            <HStack data-window-drag-region="true" aria-hidden="true" />
            <Center
                axis="both"
                width="100%"
                padding={6}
                style={{
                    flex: 1,
                    minHeight: 0,
                    paddingTop: 0,
                    paddingBottom:
                        "max(var(--spacing-6), var(--safe-area-bottom, env(safe-area-inset-bottom, 0px)))",
                    paddingInlineStart:
                        "max(var(--spacing-6), var(--safe-area-left, env(safe-area-inset-left, 0px)))",
                    paddingInlineEnd:
                        "max(var(--spacing-6), var(--safe-area-right, env(safe-area-inset-right, 0px)))",
                }}
            >
                {children}
            </Center>
        </VStack>
    );
}

export function ShellFrame({
    label = "正在载入工作区",
    standalone = false,
}: {
    label?: string;
    standalone?: boolean;
} = {}) {
    const content = (
        <ShellStatusContainer>
            <Spinner label={label} />
        </ShellStatusContainer>
    );
    return standalone ? (
        <Theme theme={neutralTheme} mode="system">
            {content}
        </Theme>
    ) : (
        content
    );
}
