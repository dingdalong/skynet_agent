import { useEffect, useMemo, useState } from "react";
import {
    Banner,
    Dialog,
    DialogHeader,
    Heading,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    List,
    ListItem,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import { ArrowPathIcon } from "@heroicons/react/24/outline";
import type { AgentState } from "@skynet/agent-client/types";
import type { Send } from "./Composer";
import { formatStorageBytes } from "./format";
import { ModelProviderSettings } from "./ModelProviderSettings";
import { StorageLimitSettings } from "./StorageLimitSettings";

export function AgentSettings({
    state,
    send,
    close,
}: {
    state: AgentState;
    send: Send;
    close: () => void;
}) {
    const { usage, policy, usageError, adminError, notice } =
        state.cloudStorage;
    const online = state.connection.status === "online";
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

    const limit = (usage?.limit_mib ?? 0) * 1024 * 1024;
    return (
        <Dialog
            isOpen
            width={520}
            purpose="form"
            onOpenChange={(open) => {
                if (!open) close();
            }}
        >
            <Layout
                header={
                    <DialogHeader
                        title="Agent 设置"
                        subtitle="模型服务与云端存储"
                        hasDivider
                        onOpenChange={close}
                    />
                }
                content={
                    <LayoutContent isScrollable>
                        <VStack gap={4} width="100%">
                            {online && state.modelProvider.settings && (
                                <ModelProviderSettings
                                    key={state.modelProvider.settings.revision}
                                    settings={state.modelProvider.settings}
                                    send={send}
                                    busy={pending.some((r) =>
                                        r.name.startsWith("AgentModelProvider"),
                                    )}
                                />
                            )}
                            {state.modelProvider.error && (
                                <Banner
                                    status="error"
                                    title="模型服务操作未完成"
                                    description={state.modelProvider.error}
                                />
                            )}
                            {state.modelProvider.notice && (
                                <Text role="status">
                                    {state.modelProvider.notice}
                                </Text>
                            )}
                            <HStack
                                gap={2}
                                wrap="wrap"
                                hAlign="between"
                                vAlign="center"
                                width="100%"
                            >
                                <Heading level={2}>云端存储</Heading>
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
                                    isDisabled={!online || adminBusy || loading}
                                    onClick={() => void send("storage.load")}
                                />
                            </HStack>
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
                                />
                            )}
                            {!usage && loading && (
                                <Text color="secondary">正在统计项目文件…</Text>
                            )}
                            {online && usage && (
                                <>
                                    <Text hasTabularNumbers>
                                        已用{" "}
                                        {formatStorageBytes(usage.used_bytes)} /{" "}
                                        {formatStorageBytes(limit)}
                                    </Text>
                                    {usage.used_bytes >= limit && (
                                        <Banner
                                            status="warning"
                                            title="已达新建上限"
                                            description="已有项目不受影响，清理后可新建云端项目。"
                                        />
                                    )}
                                    <HStack
                                        hAlign="between"
                                        vAlign="center"
                                        gap={2}
                                        wrap="wrap"
                                        width="100%"
                                    >
                                        <Heading level={2}>各项目占用</Heading>
                                        {usage.projects.length > 8 && (
                                            <TextInput
                                                type="search"
                                                label="搜索云端项目"
                                                isLabelHidden
                                                size="sm"
                                                placeholder="搜索项目…"
                                                startIcon="search"
                                                hasClear
                                                width={200}
                                                value={projectQuery}
                                                onChange={setProjectQuery}
                                            />
                                        )}
                                    </HStack>
                                    {visibleProjects.length ? (
                                        <VStack
                                            width="100%"
                                            style={
                                                visibleProjects.length > 6
                                                    ? {
                                                          maxHeight: 260,
                                                          overflowY: "auto",
                                                      }
                                                    : undefined
                                            }
                                        >
                                            <List
                                                hasDividers
                                                edge="flush"
                                                density="compact"
                                            >
                                                {visibleProjects.map(
                                                    (project) => (
                                                        <ListItem
                                                            key={
                                                                project.project_id
                                                            }
                                                            label={project.name}
                                                            endContent={
                                                                <Text
                                                                    hasTabularNumbers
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
                                        </VStack>
                                    ) : (
                                        <Text color="secondary">
                                            {usage.projects.length
                                                ? "没有匹配的项目。"
                                                : "暂无云端项目。"}
                                        </Text>
                                    )}
                                </>
                            )}
                            <Text type="supporting" color="secondary">
                                仅统计云端项目文件，不含本机文件与对话历史。
                            </Text>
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
                                />
                            )}
                            {notice && <Text role="status">{notice}</Text>}
                        </VStack>
                    </LayoutContent>
                }
            />
        </Dialog>
    );
}
