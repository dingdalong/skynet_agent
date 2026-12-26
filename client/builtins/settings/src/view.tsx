import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import {
    AlertDialog,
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
import { InfrastructureSection } from "./InfrastructureSection";
import { SettingsDrawer, SettingsSideNav } from "./SettingsNav";
import { UserManagementSection } from "./UserManagementSection";
import { sectionMeta } from "./presentation";
import type { Section, State } from "./runtime";
import "../../../packages/tokens/theme.css";
import "./styles.css";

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
    const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
    const [drawerOpen, setDrawerOpen] = useState(false);
    const [permissionsEditing, setPermissionsEditing] = useState(false);
    const [permissionsDirty, setPermissionsDirty] = useState(false);
    const [pendingSection, setPendingSection] = useState<Section | null>(null);
    const [usersLeaveNonce, setUsersLeaveNonce] = useState(0);
    const [appsLeaveNonce, setAppsLeaveNonce] = useState(0);

    const role = snapshot?.systemRole ?? "user";
    const canManageUsers = role === "admin" || role === "super_admin";
    const canManageInfra = role === "super_admin";
    const activeSection = snapshot?.state?.section;
    const section: Section =
        activeSection === "users" && !canManageUsers
            ? "appearance"
            : activeSection === "infrastructure" && !canManageInfra
              ? "appearance"
              : activeSection === "apps" ||
                  activeSection === "users" ||
                  activeSection === "infrastructure" ||
                  activeSection === "about"
                ? activeSection
                : "appearance";
    const preferences = snapshot?.preferences;
    const currentUserId = snapshot?.user?.userId ?? "";
    const currentUserIdRef = useRef(currentUserId);
    currentUserIdRef.current = currentUserId;
    const appearanceMountSeqRef = useRef(0);
    const prevAppearanceMountKeyRef = useRef("");
    const appearanceMountKey =
        section === "appearance" ? `${currentUserId}:appearance` : "";
    if (appearanceMountKey !== prevAppearanceMountKeyRef.current) {
        prevAppearanceMountKeyRef.current = appearanceMountKey;
        if (appearanceMountKey) appearanceMountSeqRef.current += 1;
    }
    const appearanceMountSeq = appearanceMountSeqRef.current;
    const latestGlassCommitSeqRef = useRef(0);
    const currentSection = sectionMeta(section);
    const failedAppCount =
        snapshot?.apps.filter((item) => item.status === "failed").length ?? 0;

    useEffect(() => {
        if (wide) setDrawerOpen(false);
    }, [wide]);

    useEffect(() => {
        if (section !== "users" || !canManageUsers) {
            setPermissionsEditing(false);
            setPermissionsDirty(false);
            setPendingSection(null);
        }
    }, [section, canManageUsers]);

    const run = useCallback(async (operation: () => Promise<unknown>) => {
        setError("");
        try {
            await operation();
            return true;
        } catch (failure) {
            setError(
                failure instanceof Error ? failure.message : String(failure),
            );
            return false;
        }
    }, []);

    const navigate = useCallback(
        (next: Section) => {
            if (next === section) {
                if (section === "users" && permissionsEditing) {
                    setUsersLeaveNonce((value) => value + 1);
                } else if (section === "apps") {
                    setAppsLeaveNonce((value) => value + 1);
                }
                return;
            }
            if (section === "users" && permissionsDirty) {
                setPendingSection(next);
                return;
            }
            void run(() => app.command("navigate", { section: next }));
        },
        [permissionsDirty, permissionsEditing, run, section],
    );

    const handlePermissionLost = useCallback(
        (message?: string) => {
            setPermissionsDirty(false);
            setPermissionsEditing(false);
            setPendingSection(null);
            void run(() =>
                app.command("navigate", { section: "appearance" }),
            ).then(() => {
                if (message) setError(message);
            });
        },
        [run],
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
                variant="elevated"
                height="fill"
                style={iosPlatform ? { height: "100%" } : undefined}
                mobileNav={{ breakpoint: "none" }}
                sideNav={
                    wide ? (
                        <SettingsSideNav
                            section={section}
                            canManageUsers={canManageUsers}
                            canManageInfra={canManageInfra}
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
                {section === "users" &&
                canManageUsers &&
                preferences &&
                snapshot ? (
                    <UserManagementSection
                        role={role}
                        revision={snapshot.permissionsRevision}
                        apps={snapshot.apps}
                        wide={wide}
                        currentUserId={snapshot.user?.userId}
                        shellError={error}
                        snapshotError={snapshot.error ?? undefined}
                        leaveRequestNonce={usersLeaveNonce}
                        onDismissShellError={() => setError("")}
                        onEditingChange={setPermissionsEditing}
                        onDirtyChange={setPermissionsDirty}
                        onPermissionLost={handlePermissionLost}
                    />
                ) : section === "apps" && preferences && snapshot ? (
                    <AppsSection
                        apps={snapshot.apps}
                        wide={wide}
                        shellError={error}
                        snapshotError={snapshot.error ?? undefined}
                        leaveRequestNonce={appsLeaveNonce}
                        onDismissShellError={() => setError("")}
                    />
                ) : (
                    <Layout
                        height="fill"
                        contentWidth="48rem"
                        header={
                            <LayoutHeader
                                padding={wide ? 5 : 4}
                                style={{
                                    paddingBlockEnd: "var(--spacing-1)",
                                }}
                            >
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
                                style={{
                                    paddingBlockStart: "var(--spacing-3)",
                                    overscrollBehavior: "contain",
                                }}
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
                                                    key={currentUserId}
                                                    preferences={preferences}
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
                                                    onChangeGlassIntensity={(
                                                        glassIntensity,
                                                    ) => {
                                                        if (
                                                            currentUserIdRef.current !==
                                                                currentUserId ||
                                                            appearanceMountSeq <
                                                                latestGlassCommitSeqRef.current
                                                        ) {
                                                            return Promise.resolve(
                                                                false,
                                                            );
                                                        }
                                                        latestGlassCommitSeqRef.current =
                                                            appearanceMountSeq;
                                                        return run(() =>
                                                            app.setPreferences({
                                                                glassIntensity,
                                                            }),
                                                        );
                                                    }}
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
                                            {section === "infrastructure" &&
                                                canManageInfra && (
                                                    <InfrastructureSection />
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
                )}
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
                    canManageInfra={canManageInfra}
                    snapshot={snapshot}
                />
            )}
            <AlertDialog
                isOpen={pendingSection !== null}
                onOpenChange={(open) => {
                    if (!open) setPendingSection(null);
                }}
                title="放弃尚未保存的权限修改？"
                description="切换设置页面将丢弃本次编辑草稿，不会向服务器提交任何变更。"
                actionLabel="放弃修改"
                actionVariant="destructive"
                cancelLabel="继续编辑"
                onAction={() => {
                    const next = pendingSection;
                    setPendingSection(null);
                    setPermissionsDirty(false);
                    setPermissionsEditing(false);
                    if (next) {
                        void run(() =>
                            app.command("navigate", { section: next }),
                        );
                    }
                }}
            />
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
