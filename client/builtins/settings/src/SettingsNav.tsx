import { useMemo, useState } from "react";
import {
    Avatar,
    Button,
    Card,
    ClickableCard,
    Drawer,
    DrawerHeader,
    EmptyState,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    SideNav,
    SideNavHeading,
    SideNavItem,
    SideNavSection,
    StatusDot,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowRightStartOnRectangleIcon,
    Cog6ToothIcon,
    ComputerDesktopIcon,
    DevicePhoneMobileIcon,
    InformationCircleIcon,
    MagnifyingGlassIcon,
    Squares2X2Icon,
    SwatchIcon,
    UserGroupIcon,
} from "@heroicons/react/24/outline";
import {
    InformationCircleIcon as InformationCircleSolidIcon,
    Squares2X2Icon as Squares2X2SolidIcon,
    SwatchIcon as SwatchSolidIcon,
    UserGroupIcon as UserGroupSolidIcon,
} from "@heroicons/react/24/solid";
import type { AppSnapshot } from "@skynet/contracts";
import type { Section } from "./runtime";
import {
    SETTINGS_GROUPS,
    SETTINGS_SECTIONS,
    formatServerHost,
    formatVersion,
    platformLabel,
    searchSettings,
} from "./presentation";

const SECTION_ICONS: Record<
    Section,
    { outline: typeof SwatchIcon; solid: typeof SwatchSolidIcon }
> = {
    appearance: { outline: SwatchIcon, solid: SwatchSolidIcon },
    apps: { outline: Squares2X2Icon, solid: Squares2X2SolidIcon },
    users: { outline: UserGroupIcon, solid: UserGroupSolidIcon },
    about: {
        outline: InformationCircleIcon,
        solid: InformationCircleSolidIcon,
    },
};

function AccountFooter({
    snapshot,
    onSelectAbout,
    onRequestLogout,
}: {
    snapshot?: Pick<AppSnapshot, "about" | "capabilities" | "user">;
    onSelectAbout: () => void;
    onRequestLogout: () => void;
}) {
    const platform = platformLabel(snapshot?.capabilities?.platform);
    const clientVersion = formatVersion(snapshot?.about?.clientVersion);
    const PlatformIcon =
        snapshot?.capabilities?.platform === "ios"
            ? DevicePhoneMobileIcon
            : ComputerDesktopIcon;

    return (
        <VStack gap={2} width="100%">
            {snapshot?.user && (
                <Card variant="muted" padding={2} width="100%">
                    <HStack gap={2} vAlign="center" hAlign="between">
                        <HStack
                            gap={2}
                            vAlign="center"
                            style={{ flex: 1, minWidth: 0 }}
                        >
                            <Avatar name={snapshot.user.username} size={32} />
                            <VStack gap={0} style={{ flex: 1, minWidth: 0 }}>
                                <Text
                                    type="label"
                                    weight="semibold"
                                    maxLines={1}
                                >
                                    {snapshot.user.username}
                                </Text>
                                {formatServerHost(snapshot.user.url) && (
                                    <Text
                                        type="supporting"
                                        size="xsm"
                                        color="secondary"
                                        maxLines={1}
                                    >
                                        {formatServerHost(snapshot.user.url)}
                                    </Text>
                                )}
                            </VStack>
                        </HStack>
                        <IconButton
                            label="退出登录"
                            tooltip="退出登录"
                            variant="ghost"
                            size="sm"
                            icon={
                                <Icon
                                    icon={ArrowRightStartOnRectangleIcon}
                                    size="sm"
                                />
                            }
                            onClick={onRequestLogout}
                        />
                    </HStack>
                </Card>
            )}
            <ClickableCard
                label={`${platform} · ${clientVersion}`}
                variant="muted"
                padding={2}
                width="100%"
                onClick={onSelectAbout}
            >
                <HStack gap={2} vAlign="center" width="100%">
                    <Icon icon={PlatformIcon} size="sm" color="secondary" />
                    <Text type="supporting" size="xsm" maxLines={1}>
                        {platform} · {clientVersion}
                    </Text>
                </HStack>
            </ClickableCard>
        </VStack>
    );
}

function SettingsNavSections({
    section,
    canManageUsers,
    failedAppCount,
    searchQuery,
    isCollapsed,
    onSelectSection,
    onClearSearch,
}: {
    section: Section;
    canManageUsers: boolean;
    failedAppCount: number;
    searchQuery: string;
    isCollapsed: boolean;
    onSelectSection: (section: Section) => void;
    onClearSearch: () => void;
}) {
    const trimmedQuery = searchQuery.trim();
    const matches = useMemo(
        () =>
            trimmedQuery
                ? searchSettings(trimmedQuery).filter(
                      (entry) => canManageUsers || entry.section !== "users",
                  )
                : [],
        [canManageUsers, trimmedQuery],
    );

    if (trimmedQuery && !isCollapsed) {
        return matches.length > 0 ? (
            <SideNavSection
                title={`搜索结果 (${matches.length.toLocaleString("zh-CN")})`}
            >
                {matches.map((entry) => {
                    const icons = SECTION_ICONS[entry.section];
                    return (
                        <SideNavItem
                            key={entry.id}
                            label={entry.label}
                            icon={icons.outline}
                            selectedIcon={icons.solid}
                            isSelected={section === entry.section}
                            endContent={
                                <Text
                                    type="supporting"
                                    size="xsm"
                                    color="secondary"
                                >
                                    {entry.sectionLabel}
                                </Text>
                            }
                            onClick={() => {
                                onSelectSection(entry.section);
                                onClearSearch();
                            }}
                        />
                    );
                })}
            </SideNavSection>
        ) : (
            <EmptyState
                isCompact
                icon={
                    <Icon
                        icon={MagnifyingGlassIcon}
                        size="md"
                        color="secondary"
                    />
                }
                title="没有匹配的设置项"
                actions={
                    <Button
                        label="清除搜索"
                        variant="ghost"
                        size="sm"
                        onClick={onClearSearch}
                    />
                }
            />
        );
    }

    return (
        <>
            {SETTINGS_GROUPS.map((group) => (
                <SideNavSection key={group.id} title={group.title}>
                    {SETTINGS_SECTIONS.filter(
                        (item) =>
                            item.group === group.id &&
                            (item.id !== "users" || canManageUsers),
                    ).map((item) => {
                        const icons = SECTION_ICONS[item.id];
                        const endContent =
                            item.id === "apps" && failedAppCount > 0 ? (
                                <StatusDot
                                    variant="error"
                                    label={`${failedAppCount} 个应用运行异常`}
                                />
                            ) : undefined;
                        return (
                            <SideNavItem
                                key={item.id}
                                label={item.label}
                                aria-label={item.label}
                                icon={icons.outline}
                                selectedIcon={icons.solid}
                                isSelected={section === item.id}
                                endContent={endContent}
                                onClick={() => onSelectSection(item.id)}
                            />
                        );
                    })}
                </SideNavSection>
            ))}
        </>
    );
}

export function SettingsSideNav({
    section,
    isCollapsed,
    onCollapsedChange,
    onSelectSection,
    onRequestLogout,
    failedAppCount,
    canManageUsers,
    snapshot,
}: {
    section: Section;
    isCollapsed: boolean;
    onCollapsedChange: (collapsed: boolean) => void;
    onSelectSection: (section: Section) => void;
    onRequestLogout: () => void;
    failedAppCount: number;
    canManageUsers: boolean;
    snapshot?: Pick<AppSnapshot, "about" | "capabilities" | "user">;
}) {
    const [searchQuery, setSearchQuery] = useState("");
    const platform = platformLabel(snapshot?.capabilities?.platform);
    const clientVersion = formatVersion(snapshot?.about?.clientVersion);
    const PlatformIcon =
        snapshot?.capabilities?.platform === "ios"
            ? DevicePhoneMobileIcon
            : ComputerDesktopIcon;

    return (
        <SideNav
            aria-label="设置导航"
            header={
                <SideNavHeading
                    heading="设置"
                    icon={<Icon icon={Cog6ToothIcon} size="md" />}
                />
            }
            topContent={
                !isCollapsed ? (
                    <TextInput
                        type="search"
                        enterKeyHint="search"
                        label="搜索设置"
                        isLabelHidden
                        size="sm"
                        placeholder="搜索设置…"
                        startIcon="search"
                        hasClear
                        width="100%"
                        value={searchQuery}
                        onChange={setSearchQuery}
                    />
                ) : undefined
            }
            footer={
                !isCollapsed ? (
                    <AccountFooter
                        snapshot={snapshot}
                        onSelectAbout={() => onSelectSection("about")}
                        onRequestLogout={onRequestLogout}
                    />
                ) : undefined
            }
            footerIcons={
                isCollapsed ? (
                    <VStack gap={1} align="center">
                        {snapshot?.user && (
                            <IconButton
                                label="退出登录"
                                tooltip="退出登录"
                                variant="ghost"
                                size="sm"
                                icon={
                                    <Icon
                                        icon={ArrowRightStartOnRectangleIcon}
                                        size="sm"
                                    />
                                }
                                onClick={onRequestLogout}
                            />
                        )}
                        <IconButton
                            label={`关于（${platform} · ${clientVersion}）`}
                            tooltip={`${platform} · ${clientVersion}`}
                            variant="ghost"
                            size="sm"
                            icon={<Icon icon={PlatformIcon} size="sm" />}
                            onClick={() => onSelectSection("about")}
                        />
                    </VStack>
                ) : undefined
            }
            collapsible={{
                hasButton: true,
                buttonLabel: isCollapsed ? "展开设置导航" : "收起设置导航",
            }}
            resizable={{
                defaultWidth: 236,
                minWidth: 204,
                maxWidth: 310,
                autoSaveId: "skynet.settings.sidebar",
                isCollapsed,
                onCollapseChange: onCollapsedChange,
            }}
        >
            <SettingsNavSections
                section={section}
                canManageUsers={canManageUsers}
                failedAppCount={failedAppCount}
                searchQuery={searchQuery}
                isCollapsed={isCollapsed}
                onSelectSection={onSelectSection}
                onClearSearch={() => setSearchQuery("")}
            />
        </SideNav>
    );
}

export function SettingsDrawer({
    section,
    isOpen,
    onOpenChange,
    onSelectSection,
    onRequestLogout,
    failedAppCount,
    canManageUsers,
    snapshot,
}: {
    section: Section;
    isOpen: boolean;
    onOpenChange: (open: boolean) => void;
    onSelectSection: (section: Section) => void;
    onRequestLogout: () => void;
    failedAppCount: number;
    canManageUsers: boolean;
    snapshot?: Pick<AppSnapshot, "about" | "capabilities" | "user">;
}) {
    const [searchQuery, setSearchQuery] = useState("");
    return (
        <Drawer
            isOpen={isOpen}
            onOpenChange={onOpenChange}
            side="start"
            width={288}
            label="设置导航"
        >
            <Layout
                header={
                    <DrawerHeader
                        title="设置"
                        hasDivider
                        onOpenChange={onOpenChange}
                    />
                }
                content={
                    <LayoutContent>
                        <VStack gap={3}>
                            <TextInput
                                type="search"
                                enterKeyHint="search"
                                label="搜索设置"
                                isLabelHidden
                                size="sm"
                                placeholder="搜索设置…"
                                startIcon="search"
                                hasClear
                                width="100%"
                                value={searchQuery}
                                onChange={setSearchQuery}
                            />
                            <VStack as="nav" aria-label="设置导航" gap={2}>
                                <SettingsNavSections
                                    section={section}
                                    canManageUsers={canManageUsers}
                                    failedAppCount={failedAppCount}
                                    searchQuery={searchQuery}
                                    isCollapsed={false}
                                    onSelectSection={(next) => {
                                        onSelectSection(next);
                                        onOpenChange(false);
                                    }}
                                    onClearSearch={() => setSearchQuery("")}
                                />
                            </VStack>
                        </VStack>
                    </LayoutContent>
                }
                footer={
                    <LayoutFooter hasDivider>
                        <AccountFooter
                            snapshot={snapshot}
                            onSelectAbout={() => {
                                onSelectSection("about");
                                onOpenChange(false);
                            }}
                            onRequestLogout={() => {
                                onOpenChange(false);
                                onRequestLogout();
                            }}
                        />
                    </LayoutFooter>
                }
            />
        </Drawer>
    );
}
