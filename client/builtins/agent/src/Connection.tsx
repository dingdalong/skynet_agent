import {
    Badge,
    Button,
    Card,
    Dialog,
    DialogHeader,
    HStack,
    Layout,
    LayoutContent,
    LayoutFooter,
    MetadataList,
    MetadataListItem,
    StatusDot,
    Text,
    VStack,
} from "@astryxdesign/core";
import type { AgentState } from "@skynet/agent-client/types";
import type { Send } from "./Composer";
import { connectionStatusMeta } from "./format";

export function Connection({
    state,
    send,
    close,
}: {
    state: AgentState;
    send: Send;
    close(): void;
}) {
    const connection = connectionStatusMeta(
        state.connection.status,
        state.syncing,
    );
    const canReconnect = [
        "offline",
        "error",
        "retrying",
        "unavailable",
    ].includes(state.connection.status);
    const canDisconnect = [
        "online",
        "connecting",
        "restoring",
        "retrying",
    ].includes(state.connection.status);

    return (
        <Dialog
            isOpen
            width={480}
            purpose="form"
            onOpenChange={(open) => {
                if (!open) close();
            }}
        >
            <Layout
                header={
                    <DialogHeader
                        title="服务器连接"
                        subtitle={connection.description}
                        hasDivider
                        onOpenChange={close}
                    />
                }
                content={
                    <LayoutContent
                        isScrollable
                        style={{ overscrollBehavior: "contain" }}
                    >
                        <VStack gap={4}>
                            <Card variant="muted" padding={3}>
                                <VStack gap={3}>
                                    <HStack
                                        gap={2}
                                        vAlign="center"
                                        hAlign="between"
                                        wrap="wrap"
                                    >
                                        <HStack gap={2} vAlign="center">
                                            <StatusDot
                                                variant={connection.dotVariant}
                                                isPulsing={connection.pulsing}
                                                label={connection.label}
                                            />
                                            <Text
                                                type="label"
                                                weight="semibold"
                                            >
                                                服务器连接
                                            </Text>
                                            <Badge
                                                variant={
                                                    connection.badgeVariant
                                                }
                                                label={connection.label}
                                            />
                                        </HStack>
                                        <HStack gap={1.5}>
                                            {canReconnect && (
                                                <Button
                                                    label="重新连接"
                                                    variant="primary"
                                                    size="sm"
                                                    onClick={() =>
                                                        void send(
                                                            "connection.reconnect",
                                                        )
                                                    }
                                                />
                                            )}
                                            {canDisconnect && (
                                                <Button
                                                    label="断开连接"
                                                    variant="ghost"
                                                    size="sm"
                                                    onClick={() =>
                                                        void send(
                                                            "connection.disconnect",
                                                        )
                                                    }
                                                />
                                            )}
                                        </HStack>
                                    </HStack>
                                    <MetadataList label={{ position: "top" }}>
                                        <MetadataListItem label="当前账号">
                                            <Text
                                                data-selectable="true"
                                                style={{
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                {state.configuration.username ||
                                                    "未登录"}
                                            </Text>
                                        </MetadataListItem>
                                        <MetadataListItem label="服务器地址">
                                            <Text
                                                type="code"
                                                data-selectable="true"
                                                style={{
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                {state.configuration.url ||
                                                    "未配置"}
                                            </Text>
                                        </MetadataListItem>
                                        <MetadataListItem label="同步状态">
                                            {state.syncing
                                                ? "正在同步会话"
                                                : "已同步"}
                                        </MetadataListItem>
                                    </MetadataList>
                                </VStack>
                            </Card>
                        </VStack>
                    </LayoutContent>
                }
                footer={
                    <LayoutFooter hasDivider>
                        <HStack hAlign="end">
                            <Button
                                label="完成"
                                variant="secondary"
                                onClick={close}
                            />
                        </HStack>
                    </LayoutFooter>
                }
            />
        </Dialog>
    );
}
