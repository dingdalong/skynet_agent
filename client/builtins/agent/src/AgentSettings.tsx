import { useEffect } from "react";
import {
    Banner,
    Button,
    Dialog,
    DialogHeader,
    Heading,
    HStack,
    Layout,
    LayoutContent,
    List,
    ListItem,
    Text,
    VStack,
} from "@astryxdesign/core";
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
    useEffect(() => {
        if (online) {
            void send("storage.load");
            void send("model_provider.load");
        }
    }, [online, send]);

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
                        subtitle="管理 Agent 的模型服务与云端项目存储"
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
                                <Heading level={2}>云端存储空间</Heading>
                                <Button
                                    label="刷新用量"
                                    size="sm"
                                    variant="secondary"
                                    isLoading={loading}
                                    isDisabled={!online || adminBusy}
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
                                        {formatStorageBytes(usage.used_bytes)} /
                                        新建项目上限 {formatStorageBytes(limit)}
                                    </Text>
                                    {usage.used_bytes >= limit && (
                                        <Banner
                                            status="warning"
                                            title="已达到上限，无法新建云端项目"
                                            description="已有项目仍可正常使用。清理文件或移除不需要的项目后，可以再次新建。"
                                        />
                                    )}
                                    <Heading level={2}>各项目占用</Heading>
                                    {usage.projects.length ? (
                                        <List
                                            hasDividers
                                            edge="flush"
                                            density="compact"
                                        >
                                            {usage.projects.map((project) => (
                                                <ListItem
                                                    key={project.project_id}
                                                    label={project.name}
                                                    endContent={
                                                        <Text hasTabularNumbers>
                                                            {formatStorageBytes(
                                                                project.used_bytes,
                                                            )}
                                                        </Text>
                                                    }
                                                />
                                            ))}
                                        </List>
                                    ) : (
                                        <Text color="secondary">
                                            没有云端项目。
                                        </Text>
                                    )}
                                </>
                            )}
                            <Text color="secondary">
                                只统计云端项目文件，不含本机文件和聊天历史。达到上限只影响新建云端项目。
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
