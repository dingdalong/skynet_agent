import { useCallback, useMemo, useState } from "react";
import { createRoot } from "react-dom/client";
import {
    AppShell,
    Banner,
    Button,
    Card,
    Heading,
    HStack,
    Icon,
    LayerProvider,
    Layout,
    LayoutContent,
    LayoutHeader,
    Skeleton,
    Text,
    VStack,
} from "@astryxdesign/core";
import { useMediaQuery } from "@astryxdesign/core/hooks";
import { ArrowPathIcon } from "@heroicons/react/24/outline";
import { app } from "@skynet/app-sdk";
import {
    AppBoundary,
    useAppSnapshot,
    usePaneToolbar,
} from "@skynet/app-sdk/react";
import type { PaneToolbarItem } from "@skynet/contracts";
import { About } from "./About";
import { AppearanceSection } from "./AppearanceSection";
import { AppsSection } from "./AppsSection";
import { MotionSection } from "./MotionSection";
import { SettingsSideNav, SettingsTabBar } from "./SettingsNav";
import { UserManagementSection } from "./UserManagementSection";
import { WallpaperSection } from "./WallpaperSection";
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
                        <Skeleton
                            width="56%"
                            height={32}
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
    const wide = useMediaQuery("(min-width: 720px)");
    const compact = useMediaQuery("(max-width: 480px)");
    const [error, setError] = useState("");
    const [busy, setBusy] = useState(false);
    const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
    const [aboutRefreshToken, setAboutRefreshToken] = useState(0);
    const [aboutLoading, setAboutLoading] = useState(false);

    const role = snapshot?.systemRole ?? "user";
    const canManageUsers = role === "admin" || role === "super_admin";
    const activeSection = snapshot?.state?.section;
    const section =
        activeSection === "users" && !canManageUsers
            ? "appearance"
            : (activeSection ?? "appearance");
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

    const handleRefreshVersions = useCallback(() => {
        setAboutRefreshToken((value) => value + 1);
    }, []);

    const toolbarItems: PaneToolbarItem[] = useMemo(() => {
        if (!snapshot?.state || !wide) return [];
        return [
            {
                id: "sidebar",
                label: "设置导航",
                selected: !sidebarCollapsed,
            },
        ];
    }, [snapshot?.state, wide, sidebarCollapsed]);

    usePaneToolbar(toolbarItems, (id) => {
        if (id === "sidebar") {
            setSidebarCollapsed((collapsed) => !collapsed);
        }
    });

    const renderHeaderAction = () => {
        if (section === "about") {
            return (
                <Button
                    label="刷新版本"
                    variant="secondary"
                    size="sm"
                    icon={<Icon icon={ArrowPathIcon} size="sm" />}
                    isLoading={aboutLoading}
                    onClick={handleRefreshVersions}
                />
            );
        }
        return null;
    };

    return (
        <AppShell
            variant="section"
            height="fill"
            mobileNav={{ breakpoint: "none" }}
            sideNav={
                wide ? (
                    <SettingsSideNav
                        section={section}
                        canManageUsers={canManageUsers}
                        isCollapsed={sidebarCollapsed}
                        onCollapsedChange={setSidebarCollapsed}
                        onSelectSection={navigate}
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
                    <LayoutHeader
                        hasDivider
                        padding={wide ? 6 : 4}
                        paddingBlockEnd={wide ? 4 : 0}
                    >
                        <VStack gap={wide ? 0 : 3} width="100%">
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                gap={3}
                                wrap="wrap"
                                width="100%"
                            >
                                <VStack gap={0.5} style={{ minWidth: 0 }}>
                                    <Heading level={1}>
                                        {currentSection.label}
                                    </Heading>
                                    <Text
                                        type="supporting"
                                        size="sm"
                                        color="secondary"
                                    >
                                        {currentSection.description}
                                    </Text>
                                </VStack>
                                {renderHeaderAction()}
                            </HStack>
                            {!wide && (
                                <SettingsTabBar
                                    canManageUsers={canManageUsers}
                                    section={section}
                                    failedAppCount={failedAppCount}
                                    onSelectSection={navigate}
                                />
                            )}
                        </VStack>
                    </LayoutHeader>
                }
                content={
                    <LayoutContent isScrollable padding={wide ? 6 : 4}>
                        <VStack
                            as="section"
                            data-settings-content
                            gap={4}
                            width="100%"
                        >
                            {error && (
                                <Banner
                                    status="error"
                                    title="操作未完成"
                                    description={error}
                                    onDismiss={() => setError("")}
                                />
                            )}
                            {snapshot?.error && (
                                <Banner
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
                                            onChangeAppearance={(appearance) =>
                                                void run(() =>
                                                    app.setPreferences({
                                                        appearance,
                                                    }),
                                                )
                                            }
                                            onOpenWallpaper={() =>
                                                navigate("wallpaper")
                                            }
                                        />
                                    )}
                                    {section === "wallpaper" && (
                                        <WallpaperSection
                                            preferences={preferences}
                                            busy={busy}
                                            compact={compact}
                                            onChangeWallpaper={(wallpaper) =>
                                                void run(() =>
                                                    app.setPreferences({
                                                        wallpaper,
                                                    }),
                                                )
                                            }
                                        />
                                    )}
                                    {section === "motion" && (
                                        <MotionSection
                                            preferences={preferences}
                                            busy={busy}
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
                                    {section === "users" && canManageUsers && (
                                        <UserManagementSection
                                            role={role}
                                            revision={
                                                snapshot.permissionsRevision
                                            }
                                        />
                                    )}
                                    {section === "about" && (
                                        <About
                                            snapshot={snapshot}
                                            refreshToken={aboutRefreshToken}
                                            onLoadingChange={setAboutLoading}
                                        />
                                    )}
                                </>
                            )}
                        </VStack>
                    </LayoutContent>
                }
            />
        </AppShell>
    );
}

createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <LayerProvider toast={{ position: "bottomEnd", maxVisible: 3 }}>
            <Settings />
        </LayerProvider>
    </AppBoundary>,
);
