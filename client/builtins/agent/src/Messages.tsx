import { useState, type ReactNode } from "react";
import {
    Avatar,
    Banner,
    Button,
    Card,
    ChatMessage,
    ChatMessageBubble,
    ChatMessageMetadata,
    ChatTokenizedText,
    ChatToolCalls,
    CodeBlock,
    Collapsible,
    HStack,
    Icon,
    IconButton,
    Markdown,
    MetadataList,
    MetadataListItem,
    Spinner,
    Text,
    Timestamp,
    VStack,
    useClipboard,
    useToast,
    type MarkdownComponents,
} from "@astryxdesign/core";
import { useStreamingText } from "@astryxdesign/core/hooks";
import { ArrowPathIcon } from "@heroicons/react/24/outline";
import type {
    ChatMessage as Message,
    ReasoningBlock,
    ToolCall,
} from "@skynet/agent-client/types";
import {
    assistantParts,
    presentToolCall,
    type ToolCallPresentation,
} from "./format";

const safeContent: Partial<MarkdownComponents> = {
    link: ({ href, children }) => (
        <Text>
            {children} ({href})
        </Text>
    ),
    image: ({ alt }) => <Text>{alt || "图片"}</Text>,
};

function Reasoning({ block }: { block: ReasoningBlock }) {
    const [open, setOpen] = useState<boolean>();
    const streaming = block.status === "streaming";
    const label =
        {
            streaming: "正在思考",
            completed: "思考记录",
            cancelled: "思考已取消",
            failed: "思考中断",
        }[block.status] ?? "思考记录";
    if (!block.text) return null;
    return (
        <Collapsible
            isOpen={open ?? streaming}
            onOpenChange={setOpen}
            chevronPosition="start"
            trigger={
                <HStack gap={1.5} vAlign="center">
                    {streaming && <Spinner size="sm" />}
                    <Text type="supporting" weight="medium">
                        {label}
                    </Text>
                </HStack>
            }
        >
            <Card variant="muted" padding={3}>
                <Markdown
                    density="compact"
                    headingLevelStart={4}
                    components={safeContent}
                >
                    {block.text}
                </Markdown>
            </Card>
        </Collapsible>
    );
}

function ToolDetails({
    tool,
    presentation,
}: {
    tool: ToolCall;
    presentation: ToolCallPresentation;
}) {
    return (
        <VStack gap={2}>
            <MetadataList label={{ position: "top" }}>
                <MetadataListItem label="执行状态">
                    {presentation.statusLabel}
                </MetadataListItem>
                {presentation.failureReason && (
                    <MetadataListItem label="失败原因">
                        {presentation.failureReason}
                    </MetadataListItem>
                )}
                {tool.working_directory && (
                    <MetadataListItem label="工作目录">
                        {tool.working_directory}
                    </MetadataListItem>
                )}
                {presentation.terminalSessionId && (
                    <MetadataListItem label="终端会话">
                        {presentation.terminalSessionId}
                    </MetadataListItem>
                )}
                {presentation.justification && (
                    <MetadataListItem label="申请原因">
                        {presentation.justification}
                    </MetadataListItem>
                )}
                {presentation.permissionReason && (
                    <MetadataListItem label="权限判定">
                        {presentation.permissionReason}
                    </MetadataListItem>
                )}
                {tool.exit_code !== undefined && (
                    <MetadataListItem label="退出码">
                        {tool.exit_code}
                    </MetadataListItem>
                )}
                {tool.changed_files.length > 0 && (
                    <MetadataListItem label="修改文件">
                        <VStack gap={1}>
                            {tool.changed_files.map((file) => (
                                <Text type="code" key={file}>
                                    {file}
                                </Text>
                            ))}
                        </VStack>
                    </MetadataListItem>
                )}
            </MetadataList>
            {presentation.detailCode && (
                <CodeBlock
                    title={presentation.detailCode.title}
                    language={presentation.detailCode.language}
                    isDiff={presentation.detailCode.isDiff}
                    code={presentation.detailCode.code}
                    width="100%"
                    size="sm"
                    maxHeight={presentation.detailCode.isDiff ? 360 : 280}
                    isCollapsible
                    collapsibleThreshold={
                        presentation.detailCode.isDiff ? 20 : 16
                    }
                    isWrapped
                />
            )}
            {tool.output && (
                <CodeBlock
                    title="输出"
                    code={tool.output}
                    width="100%"
                    size="sm"
                    maxHeight={320}
                    isCollapsible
                    collapsibleThreshold={16}
                    isWrapped
                />
            )}
            {tool.truncated && <Banner status="warning" title="输出已截断" />}
        </VStack>
    );
}

function ToolCalls({ tools }: { tools: ToolCall[] }) {
    return (
        <ChatToolCalls
            calls={tools.map((tool) => {
                const presentation = presentToolCall(tool);
                const target =
                    presentation.status === "running"
                        ? [presentation.statusLabel, presentation.target]
                              .filter(Boolean)
                              .join(" · ")
                        : presentation.target;
                return {
                    key: tool.id,
                    name: tool.name,
                    target,
                    node: presentation.node,
                    additions: presentation.additions,
                    deletions: presentation.deletions,
                    errorMessage: presentation.errorMessage,
                    status: presentation.status,
                    resultDetail: (
                        <ToolDetails tool={tool} presentation={presentation} />
                    ),
                };
            })}
        />
    );
}

function AssistantReply({
    text,
    isStreaming,
    reduceMotion,
    metadata,
}: {
    text: string;
    isStreaming: boolean;
    reduceMotion: boolean;
    metadata?: ReactNode;
}) {
    const displayedText = useStreamingText(text, isStreaming, {
        speed: reduceMotion ? "instant" : "fast",
    });
    return (
        <ChatMessageBubble variant="ghost" metadata={metadata}>
            <Markdown
                headingLevelStart={3}
                components={safeContent}
                isStreaming={isStreaming}
            >
                {displayedText}
            </Markdown>
        </ChatMessageBubble>
    );
}

export function MessageRow({
    message,
    reduceMotion = false,
    canRetry,
    onRetry,
}: {
    message: Message;
    reduceMotion?: boolean;
    canRetry?: boolean;
    onRetry?: () => void;
}) {
    const showToast = useToast();
    const { copy, isCopied } = useClipboard({ announce: "已复制到剪贴板" });
    const user = message.role === 1;
    const streaming = message.status === 1;
    const parts = user ? [] : assistantParts(message);
    const lastPart = parts.at(-1);
    const status = streaming
        ? "正在生成"
        : message.status === 3
          ? "已取消"
          : undefined;
    const canCopy = !!message.content && !streaming;
    const footer =
        status || canCopy ? (
            <HStack gap={1} vAlign="center">
                {status && (
                    <Text type="supporting" color="secondary">
                        {status}
                    </Text>
                )}
                {canCopy && (
                    <IconButton
                        label={isCopied ? "已复制" : "复制消息"}
                        tooltip={isCopied ? "已复制" : "复制"}
                        variant="ghost"
                        size="sm"
                        icon={
                            <Icon
                                icon={isCopied ? "check" : "copy"}
                                size="sm"
                            />
                        }
                        onClick={() => {
                            void copy(message.content).then((copied) => {
                                if (copied) {
                                    showToast({
                                        uniqueID: "agent-copy",
                                        body: "已复制到剪贴板",
                                        type: "info",
                                        autoHideDuration: 2200,
                                    });
                                } else {
                                    showToast({
                                        uniqueID: "agent-copy",
                                        body: "无法写入剪贴板，请手动复制",
                                        type: "error",
                                    });
                                }
                            });
                        }}
                    />
                )}
            </HStack>
        ) : undefined;
    const metadata = (message.created_at > 0 || footer) && (
        <ChatMessageMetadata
            timestamp={
                message.created_at > 0 && (
                    <Timestamp
                        value={message.created_at / 1000}
                        format="time"
                    />
                )
            }
            footer={footer}
        />
    );
    return (
        <ChatMessage
            data-history-message={message.id}
            sender={user ? "user" : "assistant"}
            avatar={user ? undefined : <Avatar name="Agent" size="md" />}
            metadata={
                lastPart?.kind !== "reply" && (!user || !message.content)
                    ? metadata
                    : undefined
            }
        >
            {user && message.content && (
                <ChatMessageBubble variant="filled" metadata={metadata}>
                    <ChatTokenizedText className="user-message">
                        {message.content}
                    </ChatTokenizedText>
                </ChatMessageBubble>
            )}
            {parts.map((part) => {
                switch (part.kind) {
                    case "reasoning":
                        return (
                            <Reasoning key={part.block.id} block={part.block} />
                        );
                    case "tools":
                        return (
                            <ToolCalls
                                key={`tools-${part.position}`}
                                tools={part.tools}
                            />
                        );
                    case "reply":
                        return (
                            <AssistantReply
                                key={`reply-${part.position}`}
                                text={part.text}
                                isStreaming={streaming && part === lastPart}
                                reduceMotion={reduceMotion}
                                metadata={
                                    part === lastPart ? metadata : undefined
                                }
                            />
                        );
                }
            })}
            {message.status === 4 && (
                <Banner
                    status="error"
                    title="任务失败"
                    description={message.error?.message || "服务器任务执行失败"}
                    endContent={
                        canRetry && onRetry ? (
                            <Button
                                label="重试本轮任务"
                                variant="secondary"
                                size="sm"
                                icon={<Icon icon={ArrowPathIcon} size="sm" />}
                                onClick={onRetry}
                            />
                        ) : undefined
                    }
                />
            )}
        </ChatMessage>
    );
}
