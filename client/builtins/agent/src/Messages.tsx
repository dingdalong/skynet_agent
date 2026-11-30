import {
    Avatar,
    Badge,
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
import {
    ArrowPathIcon,
    CheckCircleIcon,
    XCircleIcon,
} from "@heroicons/react/24/outline";
import type {
    ChatMessage as Message,
    ReasoningBlock,
    ToolCall,
} from "@skynet/agent-client/types";
import {
    assistantParts,
    assistantSteps,
    presentToolCall,
    type AssistantPart,
    type ToolCallPresentation,
} from "./format";
import type { PatchFile } from "./patch";
import { AppliedPatchDiff, PatchCopyButton } from "./PatchDiff";

const safeContent: Partial<MarkdownComponents> = {
    link: ({ href, children }) => (
        <Text>
            {children} ({href})
        </Text>
    ),
    image: ({ alt }) => <Text>{alt || "图片"}</Text>,
};

function Reasoning({ block }: { block: ReasoningBlock }) {
    const streaming = block.status === "streaming";
    const label =
        {
            cancelled: "思考已取消",
            failed: "思考中断",
        }[block.status] ?? "思考";
    if (!block.text) return null;
    return (
        <Collapsible
            defaultIsOpen={false}
            chevronPosition="start"
            trigger={
                <HStack gap={1.5} vAlign="center">
                    {streaming && <Spinner size="sm" aria-label="思考进行中" />}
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

function PatchFileDiff({ file }: { file: PatchFile }) {
    const title = file.moveTo ? `${file.path} → ${file.moveTo}` : file.path;
    const copyButton = <PatchCopyButton title={title} text={file.patch} />;
    if (!file.code) {
        return (
            <Card variant="muted" padding={2}>
                <HStack vAlign="center" gap={2}>
                    <Text type="code">{title}</Text>
                    <Text type="supporting" color="secondary">
                        {file.operation === "Delete"
                            ? "删除文件"
                            : file.moveTo
                              ? "移动文件"
                              : "新建空文件"}
                    </Text>
                    {copyButton}
                </HStack>
            </Card>
        );
    }
    const language = /\.([a-z\d]+)$/i.exec(file.moveTo ?? file.path)?.[1];
    return (
        <CodeBlock
            title={title}
            language={language?.toLowerCase()}
            hasLanguageLabel={false}
            hasLineNumbers={file.operation === "Add"}
            isDiff
            hasCopyButton={false}
            endContent={
                <HStack vAlign="center" gap={2}>
                    {file.additions > 0 && (
                        <Badge variant="success" label={`+${file.additions}`} />
                    )}
                    {file.deletions > 0 && (
                        <Badge variant="error" label={`−${file.deletions}`} />
                    )}
                    {copyButton}
                </HStack>
            }
            code={file.code}
            width="100%"
            size="sm"
            maxHeight={360}
            isCollapsible
            collapsibleThreshold={20}
            isWrapped
        />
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
        <VStack gap={3}>
            <MetadataList label={{ position: "start", width: "5em" }}>
                <MetadataListItem label="执行状态">
                    <Text type="supporting" color="primary">
                        {presentation.statusLabel}
                    </Text>
                </MetadataListItem>
                {presentation.failureReason && (
                    <MetadataListItem label="失败原因">
                        <Text type="supporting" color="primary">
                            {presentation.failureReason}
                        </Text>
                    </MetadataListItem>
                )}
                {tool.working_directory && (
                    <MetadataListItem label="工作目录">
                        <Text type="code">{tool.working_directory}</Text>
                    </MetadataListItem>
                )}
                {presentation.terminalSessionId && (
                    <MetadataListItem label="终端会话">
                        <Text type="code">
                            {presentation.terminalSessionId}
                        </Text>
                    </MetadataListItem>
                )}
                {presentation.justification && (
                    <MetadataListItem label="申请原因">
                        <Text type="supporting" color="primary">
                            {presentation.justification}
                        </Text>
                    </MetadataListItem>
                )}
                {presentation.permission && (
                    <MetadataListItem label="权限判定">
                        <VStack gap={1}>
                            <HStack gap={1} vAlign="center">
                                <Icon
                                    icon={
                                        presentation.permission.allowed
                                            ? CheckCircleIcon
                                            : XCircleIcon
                                    }
                                    color={
                                        presentation.permission.allowed
                                            ? "success"
                                            : "error"
                                    }
                                    size="sm"
                                />
                                <Text
                                    type="supporting"
                                    weight="semibold"
                                    color="primary"
                                >
                                    {presentation.permission.allowed
                                        ? "已允许"
                                        : "已拒绝"}
                                </Text>
                            </HStack>
                            {presentation.permission.reason && (
                                <Text type="supporting" color="primary">
                                    {presentation.permission.reason}
                                </Text>
                            )}
                        </VStack>
                    </MetadataListItem>
                )}
                {tool.exit_code !== undefined && (
                    <MetadataListItem label="退出码">
                        <Text type="code" hasTabularNumbers>
                            {tool.exit_code}
                        </Text>
                    </MetadataListItem>
                )}
                {!presentation.appliedPatchFiles &&
                    tool.changed_files.length > 0 && (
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
            {tool.patch_diff_omitted && (
                <Banner
                    status="warning"
                    title="无法展示文件差异，以下为原始补丁预览"
                />
            )}
            {presentation.appliedPatchFiles?.map((file, index) => (
                <AppliedPatchDiff key={`${index}:${file.path}`} file={file} />
            ))}
            {presentation.patchFiles?.map((file, index) => (
                <PatchFileDiff key={`${index}:${file.path}`} file={file} />
            ))}
            {presentation.detailCode && (
                <CodeBlock
                    title={presentation.detailCode.title}
                    language={presentation.detailCode.language}
                    code={presentation.detailCode.code}
                    width="100%"
                    size="sm"
                    maxHeight={280}
                    isCollapsible
                    collapsibleThreshold={16}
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
}: {
    text: string;
    isStreaming: boolean;
    reduceMotion: boolean;
}) {
    const displayedText = useStreamingText(text, isStreaming, {
        speed: reduceMotion ? "instant" : "fast",
    });
    return (
        <Markdown
            headingLevelStart={3}
            components={safeContent}
            isStreaming={isStreaming}
        >
            {displayedText}
        </Markdown>
    );
}

function partKey(part: AssistantPart): string {
    return part.kind === "reasoning"
        ? part.block.id
        : `${part.kind}-${part.position}`;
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
    const failed = message.status === 4;
    const hasAssistantBody = !user && (parts.length > 0 || failed);
    return (
        <ChatMessage
            data-history-message={message.id}
            sender={user ? "user" : "assistant"}
            avatar={user ? undefined : <Avatar name="Agent" size="md" />}
            metadata={
                (user ? !message.content : !hasAssistantBody)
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
            {/* 回复放进整列宽的 ghost 气泡，思考、说明和工具共用同一条文字左边线和右边界。 */}
            {hasAssistantBody && (
                <ChatMessageBubble
                    variant="ghost"
                    width="100%"
                    metadata={metadata}
                >
                    <VStack gap={5}>
                        {assistantSteps(parts).map((step) => (
                            <VStack key={partKey(step[0])} gap={1}>
                                {step.map((part) => {
                                    switch (part.kind) {
                                        case "reasoning":
                                            return (
                                                <Reasoning
                                                    key={partKey(part)}
                                                    block={part.block}
                                                />
                                            );
                                        case "tools":
                                            return (
                                                <ToolCalls
                                                    key={partKey(part)}
                                                    tools={part.tools}
                                                />
                                            );
                                        case "reply":
                                            return (
                                                <AssistantReply
                                                    key={partKey(part)}
                                                    text={part.text}
                                                    isStreaming={
                                                        streaming &&
                                                        part === lastPart
                                                    }
                                                    reduceMotion={reduceMotion}
                                                />
                                            );
                                    }
                                })}
                            </VStack>
                        ))}
                        {failed && (
                            <Banner
                                status="error"
                                title="任务失败"
                                description={
                                    message.error?.message ||
                                    "服务器任务执行失败"
                                }
                                endContent={
                                    canRetry && onRetry ? (
                                        <Button
                                            label="重试本轮任务"
                                            variant="secondary"
                                            size="sm"
                                            icon={
                                                <Icon
                                                    icon={ArrowPathIcon}
                                                    size="sm"
                                                />
                                            }
                                            onClick={onRetry}
                                        />
                                    ) : undefined
                                }
                            />
                        )}
                    </VStack>
                </ChatMessageBubble>
            )}
        </ChatMessage>
    );
}
