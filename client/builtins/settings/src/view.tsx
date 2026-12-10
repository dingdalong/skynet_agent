import { useCallback, useMemo, useState } from "react";
import { createRoot } from "react-dom/client";
import {
    AppShell,
    Banner,
    Card,
    Heading,
    HStack,
    LayerProvider,
    Layout,
    LayoutContent,
    LayoutHeader,
    Skeleton,
    VStack,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import { app, request } from "@skynet/app-sdk";
import {
    AppBoundary,
    useAppSnapshot,
    usePaneToolbar,
} from "@skynet/app-sdk/react";
import type { PaneToolbarItem } from "@skynet/contracts";
import { About } from "./About";
import { AppearanceSection } from "./AppearanceSection";
import { AppsSection } from "./AppsSection";
import { SettingsDrawer, SettingsSideNav } from "./SettingsNav";
import { UserManagementSection } from "./UserManagementSection";
import { sectionMeta } from "./presentation";
import type { Section, State } from "./runtime";
import "../../../packages/tokens/theme.css";

function LoadingSkeleton() {
    return (
        <VStack gap={4} role="status" aria-label="正在载入设置…" width="100%">
            {[0, 1].map((index) => (
                <Card key={index} padding={4} width="100%">
                    <VStack gap={3}>
                        <Skeleton
                            width="32%"
                            height={22}
                            radius={1}
                            index={index}
                        />
                        <Skeleton
                            width="78%"
                            height={16}
                            radius={1}
                            index={index}
                        />
                    </VStack>
                </Card>
            ))}
        </VStack>
    );
}

function Settings() {
    const snapshot = useAppSnapshot<State>();
    const iosPlatform = snapshot?.capabilities?.platform === "ios";
    const wide = useMediaQuery("(min-width: 720px)");
    const compact = useMediaQuery("(max-width: 480px)");
    const [error, setError] = useState("");
    const [busy, setBusy] = useState(false);
    const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
    const [drawerOpen, setDrawerOpen] = useState(false);

    const role = snapshot?.systemRole ?? "user";
    const canManageUsers = role === "admin" || role === "super_admin";
    const activeSection = snapshot?.state?.section;
    const section: Section =
        activeSection === "users" && !canManageUsers
            ? "appearance"
            : activeSection === "apps" ||
                activeSection === "users" ||
                activeSection === "about"
              ? activeSection
              : "appearance";
    const preferences = snapshot?.preferences;
    const currentSection = sectionMeta(section);
    const failedAppCount =
        snapshot?.apps.filter((item) => item.status === "failed").length ?? 0;

    const run = useCallback(async (operation: () => Promise<unknown>) => {
        setError("");
        setBusy(true);
        try {
            await operation();
        } catch (failure) {
            setError(
                failure instanceof Error ? failure.message : String(failure),
            );
        } finally {
            setBusy(false);
        }
    }, []);

    const navigate = useCallback(
        (next: Section) => {
            if (next === section) return;
            void run(() => app.command("navigate", { section: next }));
        },
        [run, section],
    );

    const requestLogout = useCallback(() => {
        void request("view.logout").catch((failure) => {
            setError(
                failure instanceof Error ? failure.message : String(failure),
            );
        });
    }, []);

    const toolbarItems: PaneToolbarItem[] = useMemo(() => {
        if (!snapshot?.state) return [];
        return [
            {
                id: "sidebar",
                label: "设置导航",
                icon: "sidebar",
                placement: "start",
                selected: wide ? !sidebarCollapsed : drawerOpen,
            },
        ];
    }, [snapshot?.state, wide, sidebarCollapsed, drawerOpen]);

    usePaneToolbar(toolbarItems, (id) => {
        if (id === "sidebar") {
            if (wide) setSidebarCollapsed((collapsed) => !collapsed);
            else setDrawerOpen((open) => !open);
        }
    });

    return (
        <>
            <AppShell
                variant="section"
                height="fill"
                style={iosPlatform ? { height: "100%" } : undefined}
                mobileNav={{ breakpoint: "none" }}
                sideNav={
                    wide ? (
                        <SettingsSideNav
                            section={section}
                            canManageUsers={canManageUsers}
                            isCollapsed={sidebarCollapsed}
                            onCollapsedChange={setSidebarCollapsed}
                            onSelectSection={navigate}
                            onRequestLogout={requestLogout}
                            failedAppCount={failedAppCount}
                            snapshot={snapshot}
                        />
                    ) : undefined
                }
            >
                <Layout
                    height="fill"
                    contentWidth="48rem"
                    header={
                        <LayoutHeader hasDivider padding={wide ? 5 : 4}>
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                gap={3}
                                width="100%"
                            >
                                <Heading level={1}>
                                    {currentSection.label}
                                </Heading>
                            </HStack>
                        </LayoutHeader>
                    }
                    content={
                        <LayoutContent
                            isScrollable
                            padding={wide ? 5 : 4}
                            style={{ overscrollBehavior: "contain" }}
                        >
                            <VStack
                                as="section"
                                data-settings-content
                                gap={4}
                                width="100%"
                            >
                                {error && (
                                    <Banner
                                        data-selectable="true"
                                        status="error"
                                        title="操作未完成"
                                        description={error}
                                        onDismiss={() => setError("")}
                                    />
                                )}
                                {snapshot?.error && (
                                    <Banner
                                        data-selectable="true"
                                        status="error"
                                        title="应用运行时已停止"
                                        description={snapshot.error}
                                    />
                                )}

                                {!preferences || !snapshot ? (
                                    <LoadingSkeleton />
                                ) : (
                                    <>
                                        {section === "appearance" && (
                                            <AppearanceSection
                                                preferences={preferences}
                                                busy={busy}
                                                compact={compact}
                                                onChangeAppearance={(
                                                    appearance,
                                                ) =>
                                                    void run(() =>
                                                        app.setPreferences({
                                                            appearance,
                                                        }),
                                                    )
                                                }
                                                onChangeWallpaper={(
                                                    wallpaper,
                                                ) =>
                                                    void run(() =>
                                                        app.setPreferences({
                                                            wallpaper,
                                                        }),
                                                    )
                                                }
                                                onChangeReduceMotion={(
                                                    reduceMotion,
                                                ) =>
                                                    void run(() =>
                                                        app.setPreferences({
                                                            reduceMotion,
                                                        }),
                                                    )
                                                }
                                            />
                                        )}
                                        {section === "apps" && (
                                            <AppsSection apps={snapshot.apps} />
                                        )}
                                        {section === "users" &&
                                            canManageUsers && (
                                                <UserManagementSection
                                                    role={role}
                                                    revision={
                                                        snapshot.permissionsRevision
                                                    }
                                                />
                                            )}
                                        {section === "about" && (
                                            <About snapshot={snapshot} />
                                        )}
                                    </>
                                )}
                            </VStack>
                        </LayoutContent>
                    }
                />
            </AppShell>
            {!wide && (
                <SettingsDrawer
                    section={section}
                    isOpen={drawerOpen}
                    onOpenChange={setDrawerOpen}
                    onSelectSection={navigate}
                    onRequestLogout={requestLogout}
                    failedAppCount={failedAppCount}
                    canManageUsers={canManageUsers}
                    snapshot={snapshot}
                />
            )}
        </>
    );
}

createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <LayerProvider toast={{ position: "bottomEnd", maxVisible: 3 }}>
            <Settings />
        </LayerProvider>
    </AppBoundary>,
);
