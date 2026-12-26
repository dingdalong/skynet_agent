import { useMemo, useState } from "react";
import {
    Avatar,
    Badge,
    Button,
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
    SideNavItem,
    SideNavSection,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowRightStartOnRectangleIcon,
    InformationCircleIcon,
    MagnifyingGlassIcon,
    ServerStackIcon,
    Squares2X2Icon,
    SwatchIcon,
    UserGroupIcon,
} from "@heroicons/react/24/outline";
import {
    InformationCircleIcon as InformationCircleSolidIcon,
    ServerStackIcon as ServerStackSolidIcon,
    Squares2X2Icon as Squares2X2SolidIcon,
    SwatchIcon as SwatchSolidIcon,
    UserGroupIcon as UserGroupSolidIcon,
} from "@heroicons/react/24/solid";
import type { AppSnapshot } from "@skynet/contracts";
import type { Section } from "./runtime";
import {
    SETTINGS_SECTIONS,
    formatServerHost,
    searchSettings,
} from "./presentation";

const SECTION_ICONS: Record<
    Section,
    { outline: typeof SwatchIcon; solid: typeof SwatchSolidIcon }
> = {
    appearance: { outline: SwatchIcon, solid: SwatchSolidIcon },
    apps: { outline: Squares2X2Icon, solid: Squares2X2SolidIcon },
    users: { outline: UserGroupIcon, solid: UserGroupSolidIcon },
    infrastructure: {
        outline: ServerStackIcon,
        solid: ServerStackSolidIcon,
    },
    about: {
        outline: InformationCircleIcon,
        solid: InformationCircleSolidIcon,
    },
};

function AccountFooter({
    snapshot,
    onRequestLogout,
}: {
    snapshot?: Pick<AppSnapshot, "user">;
    onRequestLogout: () => void;
}) {
    if (!snapshot?.user) return null;
    const host = formatServerHost(snapshot.user.url);
    return (
        <HStack gap={2} vAlign="center" hAlign="between" width="100%">
            <HStack gap={2} vAlign="center" style={{ flex: 1, minWidth: 0 }}>
                <Avatar
                    name={snapshot.user.username}
                    size={24}
                    tooltip={false}
                />
                <VStack gap={0} style={{ flex: 1, minWidth: 0 }}>
                    <Text type="label" weight="medium" maxLines={1}>
                        {snapshot.user.username}
                    </Text>
                    {host && (
                        <Text type="supporting" color="secondary" maxLines={1}>
                            {host}
                        </Text>
                    )}
                </VStack>
            </HStack>
            <IconButton
                label="退出登录"
                tooltip="退出登录"
                variant="ghost"
                size="sm"
                icon={<Icon icon={ArrowRightStartOnRectangleIcon} size="sm" />}
                onClick={onRequestLogout}
            />
        </HStack>
    );
}

function SettingsNavItems({
    section,
    canManageUsers,
    canManageInfra,
    failedAppCount,
    searchQuery,
    isCollapsed,
    onSelectSection,
    onClearSearch,
}: {
    section: Section;
    canManageUsers: boolean;
    canManageInfra: boolean;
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
                      (entry) =>
                          (canManageUsers || entry.section !== "users") &&
                          (canManageInfra ||
                              entry.section !== "infrastructure"),
                  )
                : [],
        [canManageInfra, canManageUsers, trimmedQuery],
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
                                <Text type="supporting" color="secondary">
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
            {SETTINGS_SECTIONS.filter(
                (item) =>
                    (item.id !== "users" || canManageUsers) &&
                    (item.id !== "infrastructure" || canManageInfra),
            ).map((item) => {
                const icons = SECTION_ICONS[item.id];
                const endContent =
                    item.id === "apps" && failedAppCount > 0 ? (
                        <Badge
                            variant="error"
                            label={failedAppCount.toLocaleString("zh-CN")}
                            aria-label={`${failedAppCount} 个应用运行异常`}
                            style={{
                                flexShrink: 0,
                                fontVariantNumeric: "tabular-nums",
                            }}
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
    canManageInfra,
    snapshot,
}: {
    section: Section;
    isCollapsed: boolean;
    onCollapsedChange: (collapsed: boolean) => void;
    onSelectSection: (section: Section) => void;
    onRequestLogout: () => void;
    failedAppCount: number;
    canManageUsers: boolean;
    canManageInfra: boolean;
    snapshot?: Pick<AppSnapshot, "user">;
}) {
    const [searchQuery, setSearchQuery] = useState("");

    return (
        <SideNav
            aria-label="设置导航"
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
                !isCollapsed && snapshot?.user ? (
                    <AccountFooter
                        snapshot={snapshot}
                        onRequestLogout={onRequestLogout}
                    />
                ) : undefined
            }
            footerIcons={
                isCollapsed && snapshot?.user ? (
                    <VStack gap={2} hAlign="center">
                        <Avatar name={snapshot.user.username} size={24} />
                        <IconButton
                            label="退出登录"
                            tooltip={`退出登录（${snapshot.user.username}）`}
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
                    </VStack>
                ) : undefined
            }
            collapsible={{ hasButton: false }}
            resizable={{
                defaultWidth: 224,
                minWidth: 196,
                maxWidth: 288,
                autoSaveId: "skynet.settings.sidebar",
                isCollapsed,
                onCollapseChange: onCollapsedChange,
            }}
        >
            <SettingsNavItems
                section={section}
                canManageUsers={canManageUsers}
                canManageInfra={canManageInfra}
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
    canManageInfra,
    snapshot,
}: {
    section: Section;
    isOpen: boolean;
    onOpenChange: (open: boolean) => void;
    onSelectSection: (section: Section) => void;
    onRequestLogout: () => void;
    failedAppCount: number;
    canManageUsers: boolean;
    canManageInfra: boolean;
    snapshot?: Pick<AppSnapshot, "user">;
}) {
    const [searchQuery, setSearchQuery] = useState("");
    return (
        <Drawer
            isOpen={isOpen}
            onOpenChange={onOpenChange}
            side="start"
            width={280}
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
                            <VStack as="nav" aria-label="设置导航" gap={1}>
                                <SettingsNavItems
                                    section={section}
                                    canManageUsers={canManageUsers}
                                    canManageInfra={canManageInfra}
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
                    snapshot?.user ? (
                        <LayoutFooter hasDivider>
                            <AccountFooter
                                snapshot={snapshot}
                                onRequestLogout={() => {
                                    onOpenChange(false);
                                    onRequestLogout();
                                }}
                            />
                        </LayoutFooter>
                    ) : undefined
                }
            />
        </Drawer>
    );
}
