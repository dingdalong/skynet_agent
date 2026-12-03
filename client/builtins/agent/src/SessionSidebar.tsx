import { useEffect, useMemo, useRef, useState } from "react";
import {
    Button,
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
    StackItem,
    StatusDot,
    Text,
    TextInput,
    ToggleButton,
    VStack,
} from "@astryxdesign/core";
import {
    CloudIcon,
    Cog6ToothIcon,
    ComputerDesktopIcon,
    FolderIcon,
    SignalIcon,
    SparklesIcon,
} from "@heroicons/react/24/outline";
import { draftProject } from "@skynet/agent-client/selectors";
import type { AgentState, ChatSession } from "@skynet/agent-client/types";
import {
    connectionStatusMeta,
    groupSessionsByProject,
    projectGroupKey,
    projectGroupStatusKind,
    sessionStatusKind,
    type ProjectGroupKind,
} from "./format";

import { ProjectActions, SessionActions } from "./SidebarActions";

const VISIBLE_SESSIONS_LIMIT = 5;
const VISIBLE_PROJECTS_LIMIT = 20;

export interface ProjectTarget {
    location: "local" | "cloud";
    id: string;
}

interface SidebarSharedProps {
    state: AgentState;
    sessions: ChatSession[];
    onSelectSession: (sessionId: string) => void;
    onCreateSessionInProject: (project: ProjectTarget) => void;
    onOpenConnection: () => void;
    onOpenSettings: () => void;
}

function projectGroupIcon(kind: ProjectGroupKind) {
    switch (kind) {
        case "cloud":
            return CloudIcon;
        case "remote":
            return ComputerDesktopIcon;
        case "local":
        default:
            return FolderIcon;
    }
}

function sessionEndIndicator(chat: ChatSession, local: AgentState["local"]) {
    const status = sessionStatusKind(chat, local);
    if (status === "running") {
        return <StatusDot variant="accent" isPulsing label="任务运行中" />;
    }
    if (status === "error") {
        return <StatusDot variant="error" label="最近任务失败" />;
    }
    if (status === "warning") {
        return (
            <StatusDot
                variant="warning"
                label={chat.read_only ? "只读会话" : "原目录不可用"}
            />
        );
    }
    return undefined;
}

function projectGroupEndIndicator(
    sessions: ChatSession[],
    local: AgentState["local"],
) {
    const status = projectGroupStatusKind(sessions, local);
    if (status === "running") {
        return (
            <StatusDot variant="accent" isPulsing label="包含运行中的任务" />
        );
    }
    if (status === "error") {
        return <StatusDot variant="error" label="包含失败的任务" />;
    }
    if (status === "warning") {
        return <StatusDot variant="warning" label="包含需处理的会话" />;
    }
    return undefined;
}

function SessionGroups({
    sessions,
    state,
    selectedId,
    query,
    runningOnly,
    onClearQuery,
    onSelectSession,
    onCreateSessionInProject,
    isCollapsed,
}: {
    sessions: ChatSession[];
    state: AgentState;
    selectedId: string;
    query: string;
    runningOnly: boolean;
    onClearQuery: () => void;
    onSelectSession: (sessionId: string) => void;
    onCreateSessionInProject: (project: ProjectTarget) => void;
    isCollapsed: boolean;
}) {
    const filteredSessions = useMemo(
        () =>
            runningOnly
                ? sessions.filter(
                      (chat) =>
                          sessionStatusKind(chat, state.local) === "running",
                  )
                : sessions,
        [runningOnly, sessions, state.local],
    );
    const groups = useMemo(() => {
        const all = groupSessionsByProject(
            filteredSessions,
            state.cloudProjects,
            state.local?.workspaces ?? [],
            query,
            state.local?.deviceId,
            state.desktops,
            state.projects,
        );
        return runningOnly
            ? all.filter((group) => group.sessions.length > 0)
            : all;
    }, [
        filteredSessions,
        runningOnly,
        state.cloudProjects,
        state.local,
        state.desktops,
        state.projects,
        query,
    ]);
    const searching = query.trim().length > 0 || runningOnly;
    const activeGroupKey = groups.find((group) =>
        group.sessions.some((chat) => chat.session.id === selectedId),
    )?.key;
    const draft = draftProject(state);
    const activeDraftKey = useMemo(() => {
        if (!draft.id) return null;
        if (draft.location === "cloud") return projectGroupKey(null, draft.id);
        const workspace = state.local?.workspaces.find(
            (item) => item.workspace_id === draft.id,
        );
        return workspace ? projectGroupKey(workspace) : null;
    }, [draft.location, draft.id, state.local]);
    const firstNonEmptyKey = groups.find(
        (group) => group.sessions.length > 0,
    )?.key;
    const draftGroupHasSessions = Boolean(
        activeDraftKey &&
        groups.some(
            (group) =>
                group.key === activeDraftKey && group.sessions.length > 0,
        ),
    );
    const [expanded, setExpanded] = useState<Record<string, boolean>>({});
    const [searchCollapsed, setSearchCollapsed] = useState<
        Record<string, boolean>
    >({});
    const [expandedLists, setExpandedLists] = useState<Record<string, boolean>>(
        {},
    );
    const [showAllProjects, setShowAllProjects] = useState(false);

    useEffect(() => {
        setSearchCollapsed({});
    }, [query, runningOnly]);
    useEffect(() => {
        if (!activeGroupKey) return;
        const activeIndex = groups.findIndex(
            (group) => group.key === activeGroupKey,
        );
        if (activeIndex >= VISIBLE_PROJECTS_LIMIT) {
            setShowAllProjects(true);
        }
        setExpanded((previous) =>
            previous[activeGroupKey]
                ? previous
                : { ...previous, [activeGroupKey]: true },
        );
        const activeGroup = groups[activeIndex];
        const selectedIndex = activeGroup
            ? activeGroup.sessions.findIndex(
                  (chat) => chat.session.id === selectedId,
              )
            : -1;
        if (selectedIndex >= VISIBLE_SESSIONS_LIMIT) {
            setExpandedLists((previous) =>
                previous[activeGroupKey]
                    ? previous
                    : { ...previous, [activeGroupKey]: true },
            );
        }
    }, [activeGroupKey, groups, selectedId]);
    useEffect(() => {
        if (searching || selectedId) return;
        if (draftGroupHasSessions && activeDraftKey) {
            setExpanded((previous) =>
                previous[activeDraftKey] === undefined
                    ? { ...previous, [activeDraftKey]: true }
                    : previous,
            );
            return;
        }
        if (firstNonEmptyKey) {
            setExpanded((previous) =>
                Object.keys(previous).length === 0
                    ? { [firstNonEmptyKey]: true }
                    : previous,
            );
        }
    }, [
        searching,
        selectedId,
        draftGroupHasSessions,
        activeDraftKey,
        firstNonEmptyKey,
    ]);

    if (!groups.length) {
        if (isCollapsed) return null;
        return (
            <EmptyState
                isCompact
                title={
                    runningOnly
                        ? "暂无运行中的会话"
                        : searching
                          ? "未找到匹配项目或会话"
                          : "暂无项目"
                }
                description={
                    runningOnly
                        ? "当前没有进行中的任务。"
                        : searching
                          ? "试试其他关键词。"
                          : "在输入栏上方选择或创建项目。"
                }
                actions={
                    searching ? (
                        <Button
                            label="重置筛选"
                            size="sm"
                            variant="ghost"
                            onClick={onClearQuery}
                        />
                    ) : undefined
                }
            />
        );
    }

    const limitProjects =
        !searching &&
        !isCollapsed &&
        !showAllProjects &&
        groups.length > VISIBLE_PROJECTS_LIMIT;
    const visibleGroups = limitProjects
        ? groups.slice(0, VISIBLE_PROJECTS_LIMIT)
        : groups;
    const hiddenProjectCount = groups.length - visibleGroups.length;

    return (
        <SideNavSection title="项目">
            {visibleGroups.map((group) => {
                const hasSessions = group.sessions.length > 0;
                const isGroupExpanded = searching
                    ? !searchCollapsed[group.key]
                    : !!expanded[group.key];
                const showAll =
                    searching || isCollapsed || !!expandedLists[group.key];
                const visibleSessions = showAll
                    ? group.sessions
                    : group.sessions.slice(0, VISIBLE_SESSIONS_LIMIT);
                const hiddenCount =
                    group.sessions.length - visibleSessions.length;
                const canToggleLimit =
                    !searching &&
                    !isCollapsed &&
                    group.sessions.length > VISIBLE_SESSIONS_LIMIT;
                const isDraftSelected =
                    !selectedId && group.key === activeDraftKey;
                const isCollapsedActive =
                    group.key === activeGroupKey &&
                    (!isGroupExpanded || isCollapsed);
                const groupProject = group.project;
                return (
                    <SideNavItem
                        key={group.key}
                        label={group.name}
                        isSelected={isDraftSelected || isCollapsedActive}
                        icon={projectGroupIcon(group.kind)}
                        endContent={
                            hasSessions && !isGroupExpanded
                                ? projectGroupEndIndicator(
                                      group.sessions,
                                      state.local,
                                  )
                                : undefined
                        }
                        actions={
                            !isCollapsed ? (
                                <ProjectActions
                                    group={group}
                                    online={
                                        state.connection.status === "online" &&
                                        !state.syncing
                                    }
                                    onCreate={onCreateSessionInProject}
                                />
                            ) : undefined
                        }
                        onClick={
                            !hasSessions && groupProject
                                ? () => onCreateSessionInProject(groupProject)
                                : undefined
                        }
                        collapsible={
                            hasSessions
                                ? {
                                      isCollapsed: !isGroupExpanded,
                                      onCollapsedChange: (collapsed) => {
                                          if (searching) {
                                              setSearchCollapsed(
                                                  (previous) => ({
                                                      ...previous,
                                                      [group.key]: collapsed,
                                                  }),
                                              );
                                          } else {
                                              setExpanded((previous) => ({
                                                  ...previous,
                                                  [group.key]: !collapsed,
                                              }));
                                          }
                                      },
                                  }
                                : false
                        }
                    >
                        {hasSessions
                            ? [
                                  ...visibleSessions.map((chat) => (
                                      <SideNavItem
                                          key={chat.session.id}
                                          label={chat.session.title || "新会话"}
                                          isSelected={
                                              chat.session.id === selectedId
                                          }
                                          actions={
                                              !isCollapsed ? (
                                                  <SessionActions
                                                      chat={chat}
                                                      online={
                                                          state.connection
                                                              .status ===
                                                              "online" &&
                                                          !state.syncing
                                                      }
                                                  />
                                              ) : undefined
                                          }
                                          endContent={sessionEndIndicator(
                                              chat,
                                              state.local,
                                          )}
                                          onClick={() =>
                                              onSelectSession(chat.session.id)
                                          }
                                      />
                                  )),
                                  ...(canToggleLimit
                                      ? [
                                            <SideNavItem
                                                key={`${group.key}:toggle`}
                                                label={
                                                    hiddenCount > 0
                                                        ? "展开显示"
                                                        : "收起"
                                                }
                                                endContent={
                                                    hiddenCount > 0 ? (
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                        >
                                                            +{hiddenCount}
                                                        </Text>
                                                    ) : undefined
                                                }
                                                onClick={(event) => {
                                                    event.stopPropagation();
                                                    setExpandedLists(
                                                        (previous) => ({
                                                            ...previous,
                                                            [group.key]:
                                                                hiddenCount > 0,
                                                        }),
                                                    );
                                                }}
                                            />,
                                        ]
                                      : []),
                              ]
                            : undefined}
                    </SideNavItem>
                );
            })}
            {hiddenProjectCount > 0 && (
                <SideNavItem
                    key="projects:more"
                    label="展开更多项目"
                    endContent={
                        <Text type="supporting" color="secondary">
                            +{hiddenProjectCount}
                        </Text>
                    }
                    onClick={() => setShowAllProjects(true)}
                />
            )}
            {showAllProjects &&
                !searching &&
                !isCollapsed &&
                groups.length > VISIBLE_PROJECTS_LIMIT && (
                    <SideNavItem
                        key="projects:less"
                        label="收起多余项目"
                        onClick={() => setShowAllProjects(false)}
                    />
                )}
        </SideNavSection>
    );
}

function SidebarFilterBar({
    hasProjects,
    runningCount,
    searchQuery,
    runningOnly,
    onSearchChange,
    onRunningOnlyChange,
}: {
    hasProjects: boolean;
    runningCount: number;
    searchQuery: string;
    runningOnly: boolean;
    onSearchChange: (value: string) => void;
    onRunningOnlyChange: (value: boolean) => void;
}) {
    if (!hasProjects) return null;
    return (
        <HStack gap={1.5} vAlign="center" width="100%">
            <StackItem size="fill">
                <TextInput
                    type="search"
                    label="搜索项目或会话"
                    isLabelHidden
                    size="sm"
                    placeholder="搜索项目或会话…"
                    startIcon="search"
                    hasClear
                    width="100%"
                    value={searchQuery}
                    onChange={onSearchChange}
                />
            </StackItem>
            {(runningCount > 0 || runningOnly) && (
                <ToggleButton
                    label={`运行中 ${runningCount}`}
                    size="sm"
                    isPressed={runningOnly}
                    onPressedChange={onRunningOnlyChange}
                />
            )}
        </HStack>
    );
}

function ConnectionFooterCard({
    state,
    onOpenConnection,
    onOpenSettings,
}: {
    state: AgentState;
    onOpenConnection: () => void;
    onOpenSettings: () => void;
}) {
    const connection = connectionStatusMeta(
        state.connection.status,
        state.syncing,
    );
    return (
        <HStack gap={1.5} vAlign="center" width="100%">
            <ClickableCard
                label={`连接与设备：${connection.label}`}
                variant="muted"
                padding={2}
                style={{ flex: 1, minWidth: 0 }}
                onClick={onOpenConnection}
            >
                <HStack gap={2} vAlign="center" width="100%">
                    <StatusDot
                        variant={connection.dotVariant}
                        isPulsing={connection.pulsing}
                        label={connection.label}
                    />
                    <VStack gap={0} style={{ flex: 1, minWidth: 0 }}>
                        <Text type="label" weight="semibold" maxLines={1}>
                            {connection.label}
                        </Text>
                        <Text type="supporting" color="secondary" maxLines={1}>
                            {state.configuration.username || "连接与设备"}
                        </Text>
                    </VStack>
                    <Icon icon={SignalIcon} size="sm" color="secondary" />
                </HStack>
            </ClickableCard>
            <IconButton
                label="Agent 设置"
                tooltip="Agent 设置"
                variant="ghost"
                size="sm"
                icon={<Icon icon={Cog6ToothIcon} size="sm" />}
                onClick={onOpenSettings}
            />
        </HStack>
    );
}

export function SessionSideNav({
    state,
    sessions,
    isCollapsed,
    onCollapsedChange,
    onSelectSession,
    onCreateSessionInProject,
    onOpenConnection,
    onOpenSettings,
}: SidebarSharedProps & {
    isCollapsed: boolean;
    onCollapsedChange: (collapsed: boolean) => void;
}) {
    const [searchQuery, setSearchQuery] = useState("");
    const [runningOnly, setRunningOnly] = useState(false);
    const connection = connectionStatusMeta(
        state.connection.status,
        state.syncing,
    );
    const hasProjects =
        sessions.length > 0 ||
        Boolean(state.projects?.some((project) => !project.removed)) ||
        state.cloudProjects.length > 0 ||
        Boolean(state.local?.workspaces.length);
    const runningCount = useMemo(
        () =>
            sessions.filter(
                (chat) => sessionStatusKind(chat, state.local) === "running",
            ).length,
        [sessions, state.local],
    );

    return (
        <SideNav
            aria-label="会话列表"
            header={
                <SideNavHeading
                    heading="Agent"
                    subheading={
                        sessions.length
                            ? `${sessions.length} 个会话`
                            : undefined
                    }
                    icon={<Icon icon={SparklesIcon} size="md" />}
                />
            }
            topContent={
                !isCollapsed ? (
                    <SidebarFilterBar
                        hasProjects={hasProjects}
                        runningCount={runningCount}
                        searchQuery={searchQuery}
                        runningOnly={runningOnly}
                        onSearchChange={setSearchQuery}
                        onRunningOnlyChange={setRunningOnly}
                    />
                ) : undefined
            }
            footer={
                !isCollapsed ? (
                    <ConnectionFooterCard
                        state={state}
                        onOpenConnection={onOpenConnection}
                        onOpenSettings={onOpenSettings}
                    />
                ) : undefined
            }
            footerIcons={
                isCollapsed ? (
                    <>
                        <IconButton
                            label={`连接与设备（${connection.label}）`}
                            tooltip={`连接与设备 · ${connection.label}`}
                            variant="ghost"
                            size="sm"
                            icon={<Icon icon={SignalIcon} size="sm" />}
                            onClick={onOpenConnection}
                        />
                        <IconButton
                            label="Agent 设置"
                            tooltip="Agent 设置"
                            variant="ghost"
                            size="sm"
                            icon={<Icon icon={Cog6ToothIcon} size="sm" />}
                            onClick={onOpenSettings}
                        />
                    </>
                ) : undefined
            }
            collapsible={{
                hasButton: true,
                buttonLabel: isCollapsed ? "展开会话列表" : "收起会话列表",
            }}
            resizable={{
                defaultWidth: 260,
                minWidth: 210,
                maxWidth: 360,
                autoSaveId: "skynet.agent.sidebar",
                isCollapsed,
                onCollapseChange: onCollapsedChange,
            }}
        >
            <SessionGroups
                sessions={sessions}
                state={state}
                selectedId={state.selectedId}
                query={searchQuery}
                runningOnly={runningOnly}
                onClearQuery={() => {
                    setSearchQuery("");
                    setRunningOnly(false);
                }}
                onSelectSession={onSelectSession}
                onCreateSessionInProject={onCreateSessionInProject}
                isCollapsed={isCollapsed}
            />
        </SideNav>
    );
}

export function SessionDrawer({
    state,
    sessions,
    isOpen,
    onOpenChange,
    onSelectSession,
    onCreateSessionInProject,
    onOpenConnection,
    onOpenSettings,
}: SidebarSharedProps & {
    isOpen: boolean;
    onOpenChange: (open: boolean) => void;
}) {
    const [searchQuery, setSearchQuery] = useState("");
    const [runningOnly, setRunningOnly] = useState(false);

    const drawerRef = useRef<HTMLDialogElement>(null);
    const hasProjects =
        sessions.length > 0 ||
        Boolean(state.projects?.some((project) => !project.removed)) ||
        state.cloudProjects.length > 0 ||
        Boolean(state.local?.workspaces.length);
    const runningCount = useMemo(
        () =>
            sessions.filter(
                (chat) => sessionStatusKind(chat, state.local) === "running",
            ).length,
        [sessions, state.local],
    );

    return (
        <Drawer
            ref={drawerRef}
            isOpen={isOpen}
            onOpenChange={onOpenChange}
            side="start"
            width={300}
            label="会话列表"
        >
            <Layout
                header={
                    <DrawerHeader
                        title="会话列表"
                        subtitle={
                            sessions.length
                                ? `${sessions.length} 个会话`
                                : undefined
                        }
                        hasDivider
                        onOpenChange={onOpenChange}
                    />
                }
                content={
                    <LayoutContent>
                        <VStack gap={3}>
                            <SidebarFilterBar
                                hasProjects={hasProjects}
                                runningCount={runningCount}
                                searchQuery={searchQuery}
                                runningOnly={runningOnly}
                                onSearchChange={setSearchQuery}
                                onRunningOnlyChange={setRunningOnly}
                            />
                            <VStack as="nav" aria-label="会话列表" gap={2}>
                                <SessionGroups
                                    sessions={sessions}
                                    state={state}
                                    selectedId={state.selectedId}
                                    query={searchQuery}
                                    runningOnly={runningOnly}
                                    onClearQuery={() => {
                                        setSearchQuery("");
                                        setRunningOnly(false);
                                    }}
                                    onSelectSession={(sessionId) => {
                                        onSelectSession(sessionId);
                                        onOpenChange(false);
                                    }}
                                    onCreateSessionInProject={(project) => {
                                        const drawer = drawerRef.current;
                                        if (drawer?.open) {
                                            // The rest of the page stays inert until the drawer finishes closing.
                                            drawer.addEventListener(
                                                "close",
                                                () =>
                                                    onCreateSessionInProject(
                                                        project,
                                                    ),
                                                { once: true },
                                            );
                                            onOpenChange(false);
                                        } else
                                            onCreateSessionInProject(project);
                                    }}
                                    isCollapsed={false}
                                />
                            </VStack>
                        </VStack>
                    </LayoutContent>
                }
                footer={
                    <LayoutFooter hasDivider>
                        <ConnectionFooterCard
                            state={state}
                            onOpenConnection={() => {
                                onOpenChange(false);
                                onOpenConnection();
                            }}
                            onOpenSettings={() => {
                                onOpenChange(false);
                                onOpenSettings();
                            }}
                        />
                    </LayoutFooter>
                }
            />
        </Drawer>
    );
}
