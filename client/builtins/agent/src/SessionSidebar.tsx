import {
    useEffect,
    useMemo,
    useRef,
    useState,
    type ComponentProps,
} from "react";
import {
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
    SegmentedControl,
    SegmentedControlItem,
    SideNav,
    SideNavItem,
    SideNavSection,
    StackItem,
    StatusDot,
    Text,
    TextInput,
    ToggleButton,
    Tooltip,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    BookmarkIcon,
    CloudIcon,
    Cog6ToothIcon,
    EllipsisHorizontalIcon,
    MagnifyingGlassIcon,
    RectangleStackIcon,
    SignalIcon,
} from "@heroicons/react/24/outline";
import { ForkArrowIcon } from "./icons";
import { app } from "@skynet/app-sdk";
import {
    activeChatProjects,
    draftProject,
    isWorkbenchSession,
    kernelShortLabel,
    normalizeKernelType,
} from "@skynet/agent-client/selectors";
import type { AgentState, ChatSession } from "@skynet/agent-client/types";
import {
    connectionStatusMeta,
    groupSessionsByProject,
    projectGroupKey,
    projectGroupStatusKind,
    selectVisibleGroupSessions,
    selectVisibleProjectGroups,
    sessionStatusKind,
} from "./format";

import { ProjectActions, SessionActions } from "./SidebarActions";

const VISIBLE_SESSIONS_LIMIT = 5;
const COLLAPSED_SESSIONS_LIMIT = 12;
const VISIBLE_PROJECTS_LIMIT = 20;

function TitledSideNavItem({
    showTooltip,
    ...props
}: ComponentProps<typeof SideNavItem> & { showTooltip: boolean }) {
    const itemRef = useRef<HTMLElement>(null);
    return (
        <>
            <SideNavItem ref={itemRef} {...props} />
            <Tooltip
                anchorRef={itemRef}
                content={props.label}
                isEnabled={showTooltip && props.label.length >= 12}
                hasHoverIndication={false}
                placement="end"
                touchTrigger="none"
            />
        </>
    );
}

interface SidebarSharedProps {
    state: AgentState;
    sessions: ChatSession[];
    appMode?: "chat" | "workbench";
    onAppModeChange?: (mode: "chat" | "workbench") => void;
    onSelectSession: (sessionId: string) => void;
    onCreateSessionInProject: (project: string) => void;
    onOpenProjectFiles: (projectId: string, projectName: string) => void;
    onOpenConnection: () => void;
    onReconnect: () => void;
    onOpenSettings: () => void;
}

function sessionEndIndicator(chat: ChatSession) {
    const status = sessionStatusKind(chat);
    const kernelType = normalizeKernelType(chat.kernel_type);
    const kernelTag =
        kernelType !== "native" ? (
            <Text
                type="supporting"
                color="secondary"
                data-agent-session-kernel={kernelType}
                style={{ flexShrink: 0 }}
            >
                {kernelShortLabel(kernelType)}
            </Text>
        ) : null;
    const dot =
        status === "running" ? (
            <StatusDot variant="accent" label="任务运行中" />
        ) : status === "error" ? (
            <StatusDot variant="error" label="最近任务失败" />
        ) : status === "warning" ? (
            <StatusDot
                variant="warning"
                label={chat.read_only ? "只读会话" : "原目录不可用"}
            />
        ) : null;
    if (!kernelTag && !dot) return undefined;
    if (kernelTag && dot) {
        return (
            <HStack gap={1} vAlign="center" style={{ flexShrink: 0 }}>
                {kernelTag}
                {dot}
            </HStack>
        );
    }
    return dot ?? kernelTag ?? undefined;
}

function projectGroupEndIndicator(sessions: ChatSession[]) {
    const status = projectGroupStatusKind(sessions);
    if (status === "running") {
        return <StatusDot variant="accent" label="包含运行中的任务" />;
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
    onOpenProjectFiles,
    onExpandSidebar,
    isCollapsed,
}: {
    sessions: ChatSession[];
    state: AgentState;
    selectedId: string;
    query: string;
    runningOnly: boolean;
    onClearQuery: () => void;
    onSelectSession: (sessionId: string) => void;
    onCreateSessionInProject: (project: string) => void;
    onOpenProjectFiles: (projectId: string, projectName: string) => void;
    onExpandSidebar?: () => void;
    isCollapsed: boolean;
}) {
    const filteredSessions = useMemo(
        () =>
            runningOnly
                ? sessions.filter(
                      (chat) => sessionStatusKind(chat) === "running",
                  )
                : sessions,
        [runningOnly, sessions],
    );
    const groups = useMemo(() => {
        const all = groupSessionsByProject(
            filteredSessions,
            state.projects,
            query,
        );
        return runningOnly
            ? all.filter((group) => group.sessions.length > 0)
            : all;
    }, [filteredSessions, runningOnly, state.projects, query]);
    const searching = query.trim().length > 0 || runningOnly;
    const activeGroupKey = groups.find((group) =>
        group.sessions.some((chat) => chat.session.id === selectedId),
    )?.key;
    const draft = draftProject(state);
    const activeDraftKey = useMemo(
        () => (draft ? projectGroupKey(draft) : null),
        [draft],
    );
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

    const trimmedQuery = query.trim();
    const online = state.connection.status === "online";
    const hasRemoteSearch = Boolean(state.sessionSearch?.query);
    const searchInvalidationSeq = state.searchInvalidationSeq ?? 0;
    const lastInvalidationSeqRef = useRef(searchInvalidationSeq);

    useEffect(() => {
        if (!trimmedQuery && hasRemoteSearch) {
            void app.command("session.search", { query: "" });
        }
    }, [trimmedQuery, hasRemoteSearch]);

    useEffect(() => {
        if (isCollapsed || !online || runningOnly || !trimmedQuery) {
            return;
        }
        const timer = window.setTimeout(() => {
            void app.command("session.search", {
                query: trimmedQuery,
                limit: 20,
                scope: "chat",
            });
        }, 300);
        return () => window.clearTimeout(timer);
    }, [isCollapsed, online, runningOnly, trimmedQuery]);

    useEffect(() => {
        if (searchInvalidationSeq === lastInvalidationSeqRef.current) {
            return;
        }
        lastInvalidationSeqRef.current = searchInvalidationSeq;
        if (isCollapsed || !online || runningOnly || !trimmedQuery) {
            return;
        }
        void app.command("session.search", {
            query: trimmedQuery,
            limit: 20,
            scope: "chat",
        });
    }, [searchInvalidationSeq, isCollapsed, online, runningOnly, trimmedQuery]);

    const activeSearch =
        !isCollapsed &&
        !runningOnly &&
        trimmedQuery.length > 0 &&
        state.sessionSearch?.query === trimmedQuery &&
        (state.sessionSearch?.scope ?? "chat") === "chat"
            ? state.sessionSearch
            : null;
    const contentHits = useMemo(
        () =>
            (activeSearch?.hits ?? []).filter((hit) => {
                const target = state.sessions[hit.session_id];
                return Boolean(target && !isWorkbenchSession(target));
            }),
        [activeSearch?.hits, state.sessions],
    );
    const hasContentSearchSection = Boolean(
        activeSearch &&
        (activeSearch.status === "loading" ||
            contentHits.length > 0 ||
            activeSearch.error),
    );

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

    if (!groups.length && !hasContentSearchSection) {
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

    const visibleGroups = selectVisibleProjectGroups(groups, {
        isCollapsed,
        searching,
        showAllProjects,
        activeGroupKey: (activeGroupKey || activeDraftKey) ?? undefined,
        limit: VISIBLE_PROJECTS_LIMIT,
    });
    const hiddenProjectCount = groups.length - visibleGroups.length;

    return (
        <>
            {visibleGroups.length > 0 && (
                <SideNavSection title="项目">
                    {visibleGroups.map((group) => {
                        const hasSessions = group.sessions.length > 0;
                        const isGroupExpanded = searching
                            ? !searchCollapsed[group.key]
                            : !!expanded[group.key];
                        const visibleSessions = selectVisibleGroupSessions(
                            group.sessions,
                            {
                                isCollapsed,
                                searching,
                                expandedList: !!expandedLists[group.key],
                                selectedId,
                                visibleLimit: VISIBLE_SESSIONS_LIMIT,
                                collapsedLimit: COLLAPSED_SESSIONS_LIMIT,
                            },
                        );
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
                            <TitledSideNavItem
                                key={group.key}
                                label={group.name}
                                showTooltip={!isCollapsed}
                                isSelected={
                                    isDraftSelected || isCollapsedActive
                                }
                                icon={CloudIcon}
                                endContent={
                                    hasSessions && !isGroupExpanded
                                        ? projectGroupEndIndicator(
                                              group.sessions,
                                          )
                                        : undefined
                                }
                                actions={
                                    !isCollapsed ? (
                                        <ProjectActions
                                            group={group}
                                            online={
                                                state.connection.status ===
                                                    "online" && !state.syncing
                                            }
                                            onCreate={onCreateSessionInProject}
                                            onOpenFiles={onOpenProjectFiles}
                                        />
                                    ) : undefined
                                }
                                onClick={
                                    !hasSessions && groupProject
                                        ? () =>
                                              onCreateSessionInProject(
                                                  groupProject,
                                              )
                                        : undefined
                                }
                                collapsible={
                                    hasSessions
                                        ? {
                                              isCollapsed: !isGroupExpanded,
                                              onCollapsedChange: (
                                                  collapsed,
                                              ) => {
                                                  if (searching) {
                                                      setSearchCollapsed(
                                                          (previous) => ({
                                                              ...previous,
                                                              [group.key]:
                                                                  collapsed,
                                                          }),
                                                      );
                                                  } else {
                                                      setExpanded(
                                                          (previous) => ({
                                                              ...previous,
                                                              [group.key]:
                                                                  !collapsed,
                                                          }),
                                                      );
                                                  }
                                              },
                                          }
                                        : false
                                }
                            >
                                {hasSessions
                                    ? [
                                          ...visibleSessions.map((chat) => {
                                              const sessionTitle =
                                                  chat.session.title ||
                                                  "新会话";
                                              return (
                                                  <TitledSideNavItem
                                                      key={chat.session.id}
                                                      label={sessionTitle}
                                                      icon={
                                                          chat.session.pinned
                                                              ? BookmarkIcon
                                                              : chat.session
                                                                      .forked_from
                                                                      ?.session_id
                                                                ? ForkArrowIcon
                                                                : undefined
                                                      }
                                                      showTooltip={!isCollapsed}
                                                      isSelected={
                                                          chat.session.id ===
                                                          selectedId
                                                      }
                                                      actions={
                                                          !isCollapsed ? (
                                                              <SessionActions
                                                                  chat={chat}
                                                                  online={
                                                                      state
                                                                          .connection
                                                                          .status ===
                                                                          "online" &&
                                                                      !state.syncing
                                                                  }
                                                              />
                                                          ) : undefined
                                                      }
                                                      endContent={sessionEndIndicator(
                                                          chat,
                                                      )}
                                                      onClick={() =>
                                                          onSelectSession(
                                                              chat.session.id,
                                                          )
                                                      }
                                                  />
                                              );
                                          }),
                                          ...(isCollapsed && hiddenCount > 0
                                              ? [
                                                    <SideNavItem
                                                        key={`${group.key}:expand-sidebar`}
                                                        label="展开侧栏查看全部"
                                                        endContent={
                                                            <Text
                                                                type="supporting"
                                                                color="secondary"
                                                                hasTabularNumbers
                                                            >
                                                                +
                                                                {hiddenCount.toLocaleString(
                                                                    "zh-CN",
                                                                )}
                                                            </Text>
                                                        }
                                                        onClick={(event) => {
                                                            event.stopPropagation();
                                                            onExpandSidebar?.();
                                                        }}
                                                    />,
                                                ]
                                              : []),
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
                                                                    hasTabularNumbers
                                                                >
                                                                    +
                                                                    {hiddenCount.toLocaleString(
                                                                        "zh-CN",
                                                                    )}
                                                                </Text>
                                                            ) : undefined
                                                        }
                                                        onClick={(event) => {
                                                            event.stopPropagation();
                                                            setExpandedLists(
                                                                (previous) => ({
                                                                    ...previous,
                                                                    [group.key]:
                                                                        hiddenCount >
                                                                        0,
                                                                }),
                                                            );
                                                        }}
                                                    />,
                                                ]
                                              : []),
                                      ]
                                    : undefined}
                            </TitledSideNavItem>
                        );
                    })}
                    {hiddenProjectCount > 0 && (
                        <SideNavItem
                            key="projects:more"
                            icon={
                                isCollapsed ? EllipsisHorizontalIcon : undefined
                            }
                            label={
                                isCollapsed
                                    ? `展开侧栏查看其余 ${hiddenProjectCount.toLocaleString("zh-CN")} 个项目`
                                    : "展开更多项目"
                            }
                            endContent={
                                !isCollapsed ? (
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        hasTabularNumbers
                                    >
                                        +
                                        {hiddenProjectCount.toLocaleString(
                                            "zh-CN",
                                        )}
                                    </Text>
                                ) : undefined
                            }
                            onClick={() => {
                                if (isCollapsed) onExpandSidebar?.();
                                else setShowAllProjects(true);
                            }}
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
            )}
            {hasContentSearchSection && activeSearch && (
                <SideNavSection title="消息内容匹配">
                    {activeSearch.status === "loading" &&
                        contentHits.length === 0 && (
                            <SideNavItem label="正在搜索消息内容…" isDisabled />
                        )}
                    {activeSearch.error && (
                        <SideNavItem label={activeSearch.error} isDisabled />
                    )}
                    {contentHits.map((hit) => (
                        <Button
                            key={`search-hit:${hit.session_id}`}
                            label={hit.title || "新会话"}
                            variant={
                                hit.session_id === selectedId
                                    ? "secondary"
                                    : "ghost"
                            }
                            size="sm"
                            style={{
                                width: "100%",
                                height: "auto",
                                justifyContent: "flex-start",
                                textAlign: "left",
                            }}
                            onClick={() => onSelectSession(hit.session_id)}
                        >
                            <VStack
                                gap={0.5}
                                width="100%"
                                paddingBlock={1}
                                style={{ minWidth: 0 }}
                            >
                                <HStack
                                    gap={1.5}
                                    vAlign="center"
                                    hAlign="between"
                                    width="100%"
                                    style={{ minWidth: 0 }}
                                >
                                    <HStack
                                        gap={1}
                                        vAlign="center"
                                        style={{ minWidth: 0, flex: 1 }}
                                    >
                                        <Icon
                                            icon={MagnifyingGlassIcon}
                                            size="sm"
                                            color="secondary"
                                            style={{ flexShrink: 0 }}
                                        />
                                        <Text
                                            size="sm"
                                            weight="medium"
                                            maxLines={1}
                                        >
                                            {hit.title || "新会话"}
                                        </Text>
                                    </HStack>
                                    {hit.cloud_project && (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                            maxLines={1}
                                            style={{ flexShrink: 0 }}
                                        >
                                            {hit.cloud_project}
                                        </Text>
                                    )}
                                </HStack>
                                {hit.snippet && (
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        maxLines={2}
                                    >
                                        {hit.snippet}
                                    </Text>
                                )}
                            </VStack>
                        </Button>
                    ))}
                </SideNavSection>
            )}
        </>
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
        <HStack gap={1.5} vAlign="center" wrap="wrap" width="100%">
            <StackItem size="fill" style={{ minWidth: 0 }}>
                <TextInput
                    type="search"
                    label="搜索项目或会话"
                    isLabelHidden
                    size="sm"
                    placeholder="搜索项目或会话…"
                    startIcon="search"
                    hasClear
                    enterKeyHint="search"
                    width="100%"
                    value={searchQuery}
                    onChange={onSearchChange}
                />
            </StackItem>
            {(runningCount > 0 || runningOnly) && (
                <ToggleButton
                    data-agent-running-filter="true"
                    label={`运行中 ${runningCount.toLocaleString("zh-CN")}`}
                    size="sm"
                    isPressed={runningOnly}
                    style={{
                        flexShrink: 0,
                        fontVariantNumeric: "tabular-nums",
                    }}
                    onPressedChange={onRunningOnlyChange}
                />
            )}
        </HStack>
    );
}

function ConnectionFooterCard({
    state,
    onOpenConnection,
    onReconnect,
    onOpenSettings,
}: {
    state: AgentState;
    onOpenConnection: () => void;
    onReconnect: () => void;
    onOpenSettings: () => void;
}) {
    const connection = connectionStatusMeta(
        state.connection.status,
        state.syncing,
    );
    const canRecover = ["offline", "error", "unavailable"].includes(
        state.connection.status,
    );
    return (
        <HStack gap={1} vAlign="center" hAlign="between" width="100%">
            <Button
                label={`服务器连接：${connection.label}`}
                variant="ghost"
                size="sm"
                style={{ flex: 1, minWidth: 0, justifyContent: "flex-start" }}
                onClick={onOpenConnection}
            >
                <HStack gap={2} vAlign="center" style={{ minWidth: 0 }}>
                    <StatusDot
                        variant={connection.dotVariant}
                        isPulsing={connection.pulsing}
                        label={connection.label}
                    />
                    <Text type="label" weight="medium" maxLines={1}>
                        {connection.label}
                    </Text>
                </HStack>
            </Button>
            {canRecover && (
                <IconButton
                    label="重新连接"
                    tooltip="重新连接"
                    variant="ghost"
                    size="sm"
                    icon={<Icon icon={ArrowPathIcon} size="sm" />}
                    onClick={onReconnect}
                />
            )}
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
    appMode = "chat",
    onAppModeChange,
    isCollapsed,
    onCollapsedChange,
    onSelectSession,
    onCreateSessionInProject,
    onOpenProjectFiles,
    onOpenConnection,
    onReconnect,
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
    const chatSessions = useMemo(
        () => sessions.filter((chat) => !isWorkbenchSession(chat)),
        [sessions],
    );
    const hasProjects =
        chatSessions.length > 0 || activeChatProjects(state).length > 0;
    const runningCount = useMemo(
        () =>
            chatSessions.filter((chat) => sessionStatusKind(chat) === "running")
                .length,
        [chatSessions],
    );

    return (
        <SideNav
            aria-label="会话列表"
            data-agent-sessions-nav=""
            topContent={
                !isCollapsed ? (
                    <VStack gap={2} width="100%">
                        {onAppModeChange && (
                            <SegmentedControl
                                label="Agent 视图模式"
                                data-agent-mode-switch="true"
                                value={appMode}
                                onChange={(val) => {
                                    if (val === "chat" || val === "workbench") {
                                        onAppModeChange(val);
                                    }
                                }}
                            >
                                <SegmentedControlItem
                                    value="chat"
                                    label="对话"
                                />
                                <SegmentedControlItem
                                    value="workbench"
                                    label="工作台"
                                />
                            </SegmentedControl>
                        )}
                        <SidebarFilterBar
                            hasProjects={hasProjects}
                            runningCount={runningCount}
                            searchQuery={searchQuery}
                            runningOnly={runningOnly}
                            onSearchChange={setSearchQuery}
                            onRunningOnlyChange={setRunningOnly}
                        />
                    </VStack>
                ) : undefined
            }
            footer={
                !isCollapsed ? (
                    <ConnectionFooterCard
                        state={state}
                        onOpenConnection={onOpenConnection}
                        onReconnect={onReconnect}
                        onOpenSettings={onOpenSettings}
                    />
                ) : undefined
            }
            footerIcons={
                isCollapsed ? (
                    <>
                        {onAppModeChange && (
                            <IconButton
                                label={
                                    appMode === "workbench"
                                        ? "切换到对话"
                                        : "切换到工作台"
                                }
                                tooltip={
                                    appMode === "workbench"
                                        ? "切换到对话"
                                        : "切换到工作台"
                                }
                                variant={
                                    appMode === "workbench"
                                        ? "secondary"
                                        : "ghost"
                                }
                                size="sm"
                                icon={
                                    <Icon icon={RectangleStackIcon} size="sm" />
                                }
                                onClick={() =>
                                    onAppModeChange(
                                        appMode === "workbench"
                                            ? "chat"
                                            : "workbench",
                                    )
                                }
                            />
                        )}
                        <IconButton
                            label={`服务器连接（${connection.label}）`}
                            tooltip={`服务器连接 · ${connection.label}`}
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
            collapsible={{ hasButton: false }}
            resizable={{
                defaultWidth: 248,
                minWidth: 204,
                maxWidth: 320,
                autoSaveId: "skynet.agent.sidebar",
                isCollapsed,
                onCollapseChange: onCollapsedChange,
            }}
        >
            <SessionGroups
                sessions={chatSessions}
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
                onOpenProjectFiles={onOpenProjectFiles}
                onExpandSidebar={() => onCollapsedChange(false)}
                isCollapsed={isCollapsed}
            />
        </SideNav>
    );
}

export function SessionDrawer({
    state,
    sessions,
    appMode = "chat",
    onAppModeChange,
    isOpen,
    onOpenChange,
    onSelectSession,
    onCreateSessionInProject,
    onOpenProjectFiles,
    onOpenConnection,
    onReconnect,
    onOpenSettings,
}: SidebarSharedProps & {
    isOpen: boolean;
    onOpenChange: (open: boolean) => void;
}) {
    const [searchQuery, setSearchQuery] = useState("");
    const [runningOnly, setRunningOnly] = useState(false);

    const drawerRef = useRef<HTMLDialogElement>(null);
    const chatSessions = useMemo(
        () => sessions.filter((chat) => !isWorkbenchSession(chat)),
        [sessions],
    );
    const hasProjects =
        chatSessions.length > 0 || activeChatProjects(state).length > 0;
    const runningCount = useMemo(
        () =>
            chatSessions.filter((chat) => sessionStatusKind(chat) === "running")
                .length,
        [chatSessions],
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
                            chatSessions.length
                                ? `${chatSessions.length.toLocaleString("zh-CN")} 个会话`
                                : undefined
                        }
                        hasDivider
                        onOpenChange={onOpenChange}
                    />
                }
                content={
                    <LayoutContent style={{ overscrollBehavior: "contain" }}>
                        <VStack gap={3}>
                            {onAppModeChange && (
                                <SegmentedControl
                                    label="Agent 视图模式"
                                    value={appMode}
                                    onChange={(val) => {
                                        if (
                                            val === "chat" ||
                                            val === "workbench"
                                        ) {
                                            onAppModeChange(val);
                                            onOpenChange(false);
                                        }
                                    }}
                                >
                                    <SegmentedControlItem
                                        value="chat"
                                        label="对话"
                                    />
                                    <SegmentedControlItem
                                        value="workbench"
                                        label="工作台"
                                    />
                                </SegmentedControl>
                            )}
                            <SidebarFilterBar
                                hasProjects={hasProjects}
                                runningCount={runningCount}
                                searchQuery={searchQuery}
                                runningOnly={runningOnly}
                                onSearchChange={setSearchQuery}
                                onRunningOnlyChange={setRunningOnly}
                            />
                            <VStack
                                as="nav"
                                aria-label="会话列表"
                                data-agent-sessions-nav=""
                                gap={2}
                            >
                                <SessionGroups
                                    sessions={chatSessions}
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
                                    onOpenProjectFiles={(
                                        projectId,
                                        projectName,
                                    ) => {
                                        onOpenChange(false);
                                        onOpenProjectFiles(
                                            projectId,
                                            projectName,
                                        );
                                    }}
                                    isCollapsed={!isOpen}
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
                            onReconnect={() => {
                                onOpenChange(false);
                                onReconnect();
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
