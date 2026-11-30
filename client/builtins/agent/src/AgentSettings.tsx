import { useEffect, useState, type SubmitEvent } from "react";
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
    TextInput,
    VStack,
} from "@astryxdesign/core";
import type { AgentState } from "@skynet/agent-client/types";
import type { Send } from "./Composer";
import { formatStorageBytes } from "./format";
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
    const [token, setToken] = useState("");
    const { usage, policy, usageError, adminError, notice } =
        state.cloudStorage;
    const online = state.connection.status === "online";
    const pending = Object.values(state.connection.pending);
    const loading = pending.some(
        (request) => request.name === "AgentStorageUsageReq",
    );
    const adminBusy = pending.some((request) =>
        [
            "AppCenterStorageLimitGetReq",
            "AppCenterUnlockReq",
            "AppCenterStorageLimitSetReq",
        ].includes(request.name),
    );
    useEffect(() => {
        if (online) void send("storage.load");
    }, [online, send]);

    const unlock = (event: SubmitEvent<HTMLElement>) => {
        event.preventDefault();
        if (!online || adminBusy || !token) return;
        void send("storage.unlock", { token });
        setToken("");
    };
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
                        subtitle="管理 Agent 的云端项目存储"
                        hasDivider
                        onOpenChange={close}
                    />
                }
                content={
                    <LayoutContent isScrollable>
                        <VStack gap={4} width="100%">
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
                            {online &&
                                (policy ? (
                                    <StorageLimitSettings
                                        key={policy.limit_mib}
                                        policy={policy}
                                        busy={adminBusy || loading}
                                        send={send}
                                    />
                                ) : (
                                    <VStack as="form" onSubmit={unlock} gap={3}>
                                        <Heading level={2}>管理员上限</Heading>
                                        <TextInput
                                            label="管理令牌"
                                            type="password"
                                            value={token}
                                            onChange={setToken}
                                            description="解锁后可修改每个账号的通用上限，仅对当前 Agent 连接生效。"
                                            isRequired
                                        />
                                        <HStack>
                                            <Button
                                                label="解锁管理员设置"
                                                type="submit"
                                                variant="secondary"
                                                isLoading={adminBusy}
                                            />
                                        </HStack>
                                    </VStack>
                                ))}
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
