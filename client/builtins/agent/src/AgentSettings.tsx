import { useEffect, useMemo, useRef, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Divider,
    Heading,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutHeader,
    List,
    ListItem,
    ScrollableArea,
    SegmentedControl,
    SegmentedControlItem,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import { ArrowPathIcon, ChevronLeftIcon } from "@heroicons/react/24/outline";
import type { AgentState } from "@skynet/agent-client/types";
import { AgentSectionGroup, focusAfterModalClose } from "./AgentSurface";
import type { Send } from "./Composer";
import { formatStorageBytes } from "./format";
import { CustomSkillsSettings } from "./CustomSkillsSettings";
import { ModelProviderSettings } from "./ModelProviderSettings";
import { StorageLimitSettings } from "./StorageLimitSettings";
import { UsageStatsSettings } from "./UsageStatsSettings";

const PROJECT_PAGE_SIZE = 24;

type SettingsTab = "models" | "skills" | "usage" | "storage";

export function AgentSettings({
    state,
    send,
    wide,
    close,
}: {
    state: AgentState;
    send: Send;
    wide: boolean;
    close: () => void;
}) {
    const { usage, policy, usageError, adminError, notice } =
        state.cloudStorage;
    const online = state.connection.status === "online";
    const hasModelConfig = Boolean(online && state.modelProvider.settings);
    const [tab, setTab] = useState<SettingsTab>(
        hasModelConfig ? "models" : "usage",
    );
    const [tabTouched, setTabTouched] = useState(false);

    useEffect(() => {
        if (!tabTouched && hasModelConfig) {
            setTab("models");
        } else if (!hasModelConfig && tab === "models") {
            setTab("usage");
        }
    }, [hasModelConfig, tab, tabTouched]);

    const pending = Object.values(state.connection.pending);
    const loading = pending.some(
        (request) => request.name === "AgentStorageUsageReq",
    );
    const adminBusy = pending.some((request) =>
        ["AgentStoragePolicyGetReq", "AgentStoragePolicySetReq"].includes(
            request.name,
        ),
    );
    const [projectQuery, setProjectQuery] = useState("");
    const [visibleLimit, setVisibleLimit] = useState(PROJECT_PAGE_SIZE);
    useEffect(() => {
        if (online) {
            void send("storage.load");
            void send("model_provider.load");
        }
    }, [online, send]);

    const visibleProjects = useMemo(() => {
        const list = usage?.projects ?? [];
        const needle = projectQuery.trim().toLowerCase();
        if (!needle) return list;
        return list.filter(
            (project) =>
                project.name.toLowerCase().includes(needle) ||
                project.project_id.toLowerCase().includes(needle),
        );
    }, [usage?.projects, projectQuery]);
    const pagedProjects = useMemo(
        () => visibleProjects.slice(0, visibleLimit),
        [visibleProjects, visibleLimit],
    );
    const remainingProjects = Math.max(
        0,
        visibleProjects.length - pagedProjects.length,
    );

    const limit = (usage?.limit_mib ?? 0) * 1024 * 1024;
    const activeTab: SettingsTab =
        !hasModelConfig && tab === "models" ? "usage" : tab;
    const backButtonRef = useRef<HTMLButtonElement>(null);

    useEffect(() => focusAfterModalClose(() => backButtonRef.current), []);

    return (
        <Layout
            height="fill"
            contentWidth="48rem"
            header={
                <LayoutHeader hasDivider padding={wide ? 5 : 4}>
                    <VStack gap={2} width="100%">
                        <HStack width="100%">
                            <Button
                                ref={backButtonRef}
                                label="返回对话"
                                variant="ghost"
                                size="sm"
                                icon={<Icon icon={ChevronLeftIcon} size="sm" />}
                                style={{
                                    marginInlineStart:
                                        "calc(-1 * var(--spacing-2))",
                                }}
                                onClick={close}
                            />
                        </HStack>
                        <HStack
                            hAlign="between"
                            vAlign="center"
                            gap={3}
                            wrap="wrap"
                            width="100%"
                        >
                            <Heading level={1}>Agent 设置</Heading>
                            <SegmentedControl
                                label="Agent 设置分类"
                                value={activeTab}
                                onChange={(value) => {
                                    setTabTouched(true);
                                    setTab(value as SettingsTab);
                                }}
                            >
                                {hasModelConfig && (
                                    <SegmentedControlItem
                                        value="models"
                                        label="模型服务"
                                    />
                                )}
                                <SegmentedControlItem
                                    value="skills"
                                    label="技能管理"
                                />
                                <SegmentedControlItem
                                    value="usage"
                                    label="用量统计"
                                />
                                <SegmentedControlItem
                                    value="storage"
                                    label="云端存储"
                                />
                            </SegmentedControl>
                        </HStack>
                    </VStack>
                </LayoutHeader>
            }
            content={
                <LayoutContent
                    isScrollable
                    padding={wide ? 5 : 4}
                    style={{ overscrollBehavior: "contain" }}
                >
                    <VStack gap={5} width="100%" data-agent-settings="true">
                        {activeTab === "models" &&
                            online &&
                            state.modelProvider.settings && (
                                <VStack gap={4} width="100%">
                                    <ModelProviderSettings
                                        key={
                                            state.modelProvider.settings
                                                .revision
                                        }
                                        settings={state.modelProvider.settings}
                                        remoteModelsState={
                                            state.modelProvider.remoteModels
                                        }
                                        send={send}
                                        busy={pending.some(
                                            (r) =>
                                                r.name ===
                                                    "AgentModelProviderGetReq" ||
                                                r.name ===
                                                    "AgentModelProviderSetReq",
                                        )}
                                    />
                                    {state.modelProvider.error && (
                                        <Banner
                                            status="error"
                                            title="模型服务操作未完成"
                                            description={
                                                state.modelProvider.error
                                            }
                                            data-selectable="true"
                                        />
                                    )}
                                    {state.modelProvider.notice && (
                                        <Text role="status">
                                            {state.modelProvider.notice}
                                        </Text>
                                    )}
                                </VStack>
                            )}

                        {activeTab === "skills" && (
                            <CustomSkillsSettings state={state} send={send} />
                        )}

                        {activeTab === "usage" && (
                            <UsageStatsSettings
                                state={state}
                                send={send}
                                isAdmin={hasModelConfig}
                            />
                        )}

                        {activeTab === "storage" && (
                            <VStack gap={5} width="100%">
                                <AgentSectionGroup
                                    title="个人云端用量"
                                    badge={
                                        <Badge
                                            variant="neutral"
                                            label="只读用量"
                                        />
                                    }
                                    endContent={
                                        <IconButton
                                            label="刷新用量"
                                            tooltip="刷新用量"
                                            size="sm"
                                            variant="ghost"
                                            icon={
                                                <Icon
                                                    icon={ArrowPathIcon}
                                                    size="sm"
                                                    className={
                                                        loading
                                                            ? "skynet-spin"
                                                            : undefined
                                                    }
                                                />
                                            }
                                            isDisabled={
                                                !online || adminBusy || loading
                                            }
                                            onClick={() =>
                                                void send("storage.load")
                                            }
                                        />
                                    }
                                >
                                    {!online && (
                                        <Text color="secondary">
                                            连接 Agent 后可查看云端存储。
                                        </Text>
                                    )}
                                    {usageError && (
                                        <Banner
                                            status="error"
                                            title="无法统计云端存储空间"
                                            description={usageError}
                                            data-selectable="true"
                                        />
                                    )}
                                    {!usage && loading && (
                                        <Text color="secondary">
                                            正在统计项目文件…
                                        </Text>
                                    )}
                                    {online && usage && (
                                        <>
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                                width="100%"
                                            >
                                                <Text
                                                    weight="medium"
                                                    hasTabularNumbers
                                                >
                                                    已用{" "}
                                                    {formatStorageBytes(
                                                        usage.used_bytes,
                                                    )}{" "}
                                                    /{" "}
                                                    {formatStorageBytes(limit)}
                                                </Text>
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                >
                                                    仅统计云端项目文件，不含本机文件与对话历史
                                                </Text>
                                            </HStack>
                                            {limit > 0 &&
                                                usage.used_bytes >= limit && (
                                                    <Banner
                                                        status="warning"
                                                        title="已达新建上限"
                                                        description="已有项目不受影响，清理后可新建云端项目。"
                                                    />
                                                )}
                                            <Divider variant="subtle" />
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                                width="100%"
                                            >
                                                <Text
                                                    as="h3"
                                                    type="supporting"
                                                    weight="semibold"
                                                    color="secondary"
                                                >
                                                    各项目占用
                                                </Text>
                                                {(usage.projects.length > 8 ||
                                                    projectQuery.trim().length >
                                                        0) && (
                                                    <TextInput
                                                        type="search"
                                                        label="搜索云端项目"
                                                        isLabelHidden
                                                        size="sm"
                                                        placeholder="搜索项目…"
                                                        startIcon="search"
                                                        hasClear
                                                        enterKeyHint="search"
                                                        width="min(200px, 100%)"
                                                        value={projectQuery}
                                                        onChange={(value) => {
                                                            setProjectQuery(
                                                                value,
                                                            );
                                                            setVisibleLimit(
                                                                PROJECT_PAGE_SIZE,
                                                            );
                                                        }}
                                                    />
                                                )}
                                            </HStack>
                                            {visibleProjects.length ? (
                                                <VStack gap={2} width="100%">
                                                    <ScrollableArea
                                                        axis="block"
                                                        overscroll="contain"
                                                        label="各项目云端存储占用"
                                                        width="100%"
                                                        style={
                                                            pagedProjects.length >
                                                            6
                                                                ? {
                                                                      maxHeight: 280,
                                                                  }
                                                                : undefined
                                                        }
                                                    >
                                                        <List
                                                            hasDividers
                                                            edge="flush"
                                                            density="compact"
                                                        >
                                                            {pagedProjects.map(
                                                                (project) => (
                                                                    <ListItem
                                                                        key={
                                                                            project.project_id
                                                                        }
                                                                        label={
                                                                            <Text
                                                                                maxLines={
                                                                                    1
                                                                                }
                                                                            >
                                                                                {
                                                                                    project.name
                                                                                }
                                                                            </Text>
                                                                        }
                                                                        endContent={
                                                                            <Text
                                                                                hasTabularNumbers
                                                                                style={{
                                                                                    flexShrink: 0,
                                                                                }}
                                                                            >
                                                                                {formatStorageBytes(
                                                                                    project.used_bytes,
                                                                                )}
                                                                            </Text>
                                                                        }
                                                                    />
                                                                ),
                                                            )}
                                                        </List>
                                                    </ScrollableArea>
                                                    {remainingProjects > 0 && (
                                                        <Button
                                                            label={`显示更多（剩余 ${remainingProjects.toLocaleString("zh-CN")} 个）`}
                                                            variant="ghost"
                                                            size="sm"
                                                            onClick={() =>
                                                                setVisibleLimit(
                                                                    (current) =>
                                                                        current +
                                                                        PROJECT_PAGE_SIZE,
                                                                )
                                                            }
                                                        />
                                                    )}
                                                </VStack>
                                            ) : (
                                                <HStack
                                                    gap={2}
                                                    vAlign="center"
                                                    wrap="wrap"
                                                >
                                                    <Text color="secondary">
                                                        {usage.projects.length
                                                            ? "没有匹配的项目。"
                                                            : "暂无云端项目。"}
                                                    </Text>
                                                    {projectQuery.trim()
                                                        .length > 0 && (
                                                        <Button
                                                            label="清除搜索"
                                                            variant="ghost"
                                                            size="sm"
                                                            onClick={() => {
                                                                setProjectQuery(
                                                                    "",
                                                                );
                                                                setVisibleLimit(
                                                                    PROJECT_PAGE_SIZE,
                                                                );
                                                            }}
                                                        />
                                                    )}
                                                </HStack>
                                            )}
                                        </>
                                    )}
                                    {(!online || !usage) && (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            仅统计云端项目文件，不含本机文件与对话历史。
                                        </Text>
                                    )}
                                </AgentSectionGroup>

                                {online && policy && (
                                    <StorageLimitSettings
                                        key={policy.limit_mib}
                                        policy={policy}
                                        busy={adminBusy || loading}
                                        send={send}
                                    />
                                )}
                                {adminError && (
                                    <Banner
                                        status="error"
                                        title="管理员操作未完成"
                                        description={adminError}
                                        data-selectable="true"
                                    />
                                )}
                                {notice && <Text role="status">{notice}</Text>}
                            </VStack>
                        )}
                    </VStack>
                </LayoutContent>
            }
        />
    );
}
