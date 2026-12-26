import { memo, useId, useRef, useState, type ReactNode } from "react";
import {
    AlertDialog,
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
    Dialog,
    DialogHeader,
    Divider,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    Lightbox,
    Link,
    Markdown,
    MetadataList,
    MetadataListItem,
    Spinner,
    Text,
    TextArea,
    Thumbnail,
    Timestamp,
    Tooltip,
    VStack,
    useClipboard,
    useToast,
    type MarkdownComponents,
} from "@astryxdesign/core";
import {
    ArrowDownTrayIcon,
    ArrowPathIcon,
    ArrowTopRightOnSquareIcon,
    ArrowUturnLeftIcon,
    CheckCircleIcon,
    DocumentTextIcon,
    FilmIcon,
    PencilSquareIcon,
    PhotoIcon,
    PlayIcon,
    XCircleIcon,
} from "@heroicons/react/24/outline";
import { ForkArrowIcon } from "./icons";
import { http } from "@skynet/app-sdk";
import {
    DEFAULT_MAX_MESSAGE_BYTES,
    utf8ByteLength,
} from "@skynet/agent-client/selectors";
import { useOnlineImageAsset } from "./useOnlineImageAsset";
import type {
    AgentTask,
    ChatAttachment,
    ChatMessage as Message,
    CompactionBlock,
    ReasoningBlock,
    SteerMessage,
    ToolCall,
    WebCitation,
} from "@skynet/agent-client/types";
import {
    assistantParts,
    assistantSteps,
    buildFileContentUrl,
    buildProjectChangesUrl,
    compressAssistantParts,
    formatAttachmentMeta,
    formatCompactionLabel,
    formatTokenUsageBrief,
    formatTokenUsageDetail,
    formatToolImageName,
    isValidTimestampMs,
    parseSafeHttpUrl,
    presentToolCall,
    type AssistantPart,
    type ProjectChangesResponse,
    type ToolCallPresentation,
} from "./format";
import type { PatchFile } from "./patch";
import { AppliedPatchDiff, PatchFileHeader } from "./PatchDiff";
import { TaskPanel } from "./TaskPanel";

function MessageCitations({ citations }: { citations: WebCitation[] }) {
    const valid = citations.filter((item) => parseSafeHttpUrl(item.url));
    if (valid.length === 0) return null;
    return (
        <VStack gap={1.5} width="100%" data-message-citations="true">
            <Divider variant="subtle" />
            <HStack gap={1.5} vAlign="center" wrap="wrap">
                <Text type="supporting" color="secondary" weight="semibold">
                    参考来源
                </Text>
                <Badge
                    variant="neutral"
                    label={valid.length.toLocaleString("zh-CN")}
                />
            </HStack>
            <VStack gap={1} width="100%">
                {valid.map((item, idx) => {
                    const safe = parseSafeHttpUrl(item.url);
                    if (!safe) return null;
                    const label = item.title?.trim() || safe.host;
                    return (
                        <HStack
                            key={item.url}
                            gap={1.5}
                            vAlign="center"
                            wrap="wrap"
                        >
                            <Text type="supporting" color="secondary">
                                {`${idx + 1}.`}
                            </Text>
                            <SafeMarkdownLink href={safe.href}>
                                {label}
                            </SafeMarkdownLink>
                            {label !== safe.host && (
                                <Text type="supporting" color="secondary">
                                    {`(${safe.host})`}
                                </Text>
                            )}
                        </HStack>
                    );
                })}
            </VStack>
        </VStack>
    );
}

const CHANGED_FILES_PAGE_SIZE = 24;

function SafeMarkdownLink({
    href,
    children,
}: {
    href?: string;
    children?: ReactNode;
}) {
    const [open, setOpen] = useState(false);
    const showToast = useToast();
    const { copy, isCopied } = useClipboard({ announce: "已复制链接" });
    const safe = parseSafeHttpUrl(href);
    if (!safe) {
        return <Text>{children}</Text>;
    }
    return (
        <>
            <Link
                href={safe.href}
                hasUnderline
                onClick={(event) => {
                    event.preventDefault();
                    setOpen(true);
                }}
            >
                {children}
            </Link>
            {open && (
                <Dialog
                    isOpen
                    width={460}
                    purpose="form"
                    data-safe-link-dialog="true"
                    onOpenChange={(nextOpen) => {
                        if (!nextOpen) setOpen(false);
                    }}
                >
                    <Layout
                        header={
                            <DialogHeader
                                title="打开外部链接"
                                hasDivider
                                onOpenChange={(nextOpen) => {
                                    if (!nextOpen) setOpen(false);
                                }}
                            />
                        }
                        content={
                            <LayoutContent>
                                <VStack gap={2} width="100%">
                                    <Text type="supporting" color="secondary">
                                        {`目标站点：${safe.host}。请确认链接来源可信后再打开。`}
                                    </Text>
                                    <Card
                                        variant="muted"
                                        padding={2}
                                        width="100%"
                                    >
                                        <Text
                                            type="code"
                                            style={{ overflowWrap: "anywhere" }}
                                        >
                                            {safe.href}
                                        </Text>
                                    </Card>
                                </VStack>
                            </LayoutContent>
                        }
                        footer={
                            <LayoutFooter hasDivider>
                                <HStack
                                    hAlign="end"
                                    gap={2}
                                    wrap="wrap"
                                    width="100%"
                                >
                                    <Button
                                        label="取消"
                                        variant="ghost"
                                        onClick={() => setOpen(false)}
                                    />
                                    <Button
                                        label={
                                            isCopied ? "已复制链接" : "复制链接"
                                        }
                                        variant="secondary"
                                        onClick={() => {
                                            void copy(safe.href).then((ok) => {
                                                showToast({
                                                    uniqueID: "agent-link-copy",
                                                    body: ok
                                                        ? "已复制链接到剪贴板"
                                                        : "无法写入剪贴板，请手动复制",
                                                    type: ok ? "info" : "error",
                                                    autoHideDuration: 2200,
                                                });
                                            });
                                        }}
                                    />
                                    <Button
                                        label="确认打开"
                                        variant="primary"
                                        icon={
                                            <Icon
                                                icon={ArrowTopRightOnSquareIcon}
                                                size="sm"
                                            />
                                        }
                                        onClick={() => {
                                            setOpen(false);
                                            window.open(
                                                safe.href,
                                                "_blank",
                                                "noopener,noreferrer",
                                            );
                                        }}
                                    />
                                </HStack>
                            </LayoutFooter>
                        }
                    />
                </Dialog>
            )}
        </>
    );
}

const safeContent: Partial<MarkdownComponents> = {
    link: ({ href, children }) => (
        <SafeMarkdownLink href={href}>{children}</SafeMarkdownLink>
    ),
    image: ({ alt }) => <Text>{alt || "图片"}</Text>,
    code: ({ code, language }) => (
        <CodeBlock
            code={code}
            language={language}
            isDiff={language === "diff"}
            isCollapsible
            isWrapped={false}
            width="100%"
        />
    ),
};

function CompactionDivider({ block }: { block: CompactionBlock }) {
    const running = block.status === "running";
    const failed = block.status === "failed";
    const label = formatCompactionLabel(block);
    return (
        <Divider
            variant="subtle"
            label={
                <HStack gap={1.5} vAlign="center">
                    {running && (
                        <Spinner size="sm" aria-label="正在压缩上下文" />
                    )}
                    {failed && <Icon icon={XCircleIcon} size="sm" />}
                    <Text type="supporting" color="secondary">
                        {label}
                    </Text>
                </HStack>
            }
        />
    );
}

function SteerTimelineItem({ steer }: { steer: SteerMessage }) {
    const hasValidTimestamp = isValidTimestampMs(steer.created_at);
    return (
        <VStack
            data-agent-steer-item="true"
            gap={1}
            paddingInline={3}
            paddingBlock={2}
            width="100%"
        >
            <HStack gap={2} hAlign="between" vAlign="center" wrap="wrap">
                <HStack gap={1.5} vAlign="center">
                    <Badge variant="info" label="中途插话" />
                    <Text type="supporting" color="secondary">
                        已注入当前任务
                    </Text>
                </HStack>
                {hasValidTimestamp && (
                    <Text type="supporting" color="secondary" hasTabularNumbers>
                        <Timestamp
                            value={steer.created_at / 1000}
                            format="time"
                        />
                    </Text>
                )}
            </HStack>
            <ChatTokenizedText className="user-message" data-selectable="true">
                {steer.text}
            </ChatTokenizedText>
        </VStack>
    );
}

function Reasoning({ block }: { block: ReasoningBlock }) {
    const [open, setOpen] = useState(false);
    const streaming = block.status === "streaming";
    const label =
        {
            cancelled: "思考已取消",
            failed: "思考中断",
        }[block.status] ?? "思考";
    if (!block.text) return null;
    return (
        <Collapsible
            isOpen={open}
            onOpenChange={setOpen}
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
            {open && (
                <VStack
                    data-agent-reasoning-body="true"
                    paddingInline={3}
                    paddingBlock={2}
                    width="100%"
                >
                    <Markdown
                        density="compact"
                        headingLevelStart={4}
                        components={safeContent}
                    >
                        {block.text}
                    </Markdown>
                </VStack>
            )}
        </Collapsible>
    );
}

const PATCH_COLLAPSE_THRESHOLD = 20;

export function PatchFileDiff({ file }: { file: PatchFile }) {
    const [collapsed, setCollapsed] = useState(false);
    const codeRegionId = useId();
    const title = file.moveTo ? `${file.path} → ${file.moveTo}` : file.path;
    if (!file.code) {
        const statusText =
            file.operation === "Delete"
                ? "删除文件"
                : file.moveTo
                  ? "移动文件"
                  : "新建空文件";
        return (
            <Card variant="muted" padding={0} width="100%">
                <PatchFileHeader
                    title={title}
                    statusText={statusText}
                    copyText={file.patch}
                    variant="card"
                />
            </Card>
        );
    }
    const language = /\.([a-z\d]+)$/i.exec(file.moveTo ?? file.path)?.[1];
    const lineCount = file.code.split("\n").length;
    const canCollapse = lineCount >= PATCH_COLLAPSE_THRESHOLD;
    return (
        <Card padding={0} width="100%" className="agent-applied-diff">
            <PatchFileHeader
                title={title}
                additions={file.additions}
                deletions={file.deletions}
                copyText={file.patch}
                variant="card"
                leading={
                    canCollapse ? (
                        <IconButton
                            label={collapsed ? "展开补丁内容" : "折叠补丁内容"}
                            tooltip={collapsed ? "展开补丁" : "折叠补丁"}
                            variant="ghost"
                            size="sm"
                            aria-expanded={!collapsed}
                            aria-controls={collapsed ? undefined : codeRegionId}
                            icon={
                                <Icon
                                    icon={
                                        collapsed
                                            ? "chevronRight"
                                            : "chevronDown"
                                    }
                                    size="sm"
                                />
                            }
                            onClick={() => setCollapsed((current) => !current)}
                        />
                    ) : undefined
                }
            />
            {!collapsed ? (
                <VStack id={codeRegionId} width="100%" gap={0}>
                    <CodeBlock
                        container="section"
                        language={language?.toLowerCase()}
                        hasLanguageLabel={false}
                        hasLineNumbers={file.operation === "Add"}
                        isDiff
                        hasCopyButton={false}
                        code={file.code}
                        width="100%"
                        size="sm"
                        maxHeight={360}
                        isWrapped
                    />
                </VStack>
            ) : (
                <HStack paddingInline={2} paddingBlock={1} vAlign="center">
                    <Button
                        size="sm"
                        variant="ghost"
                        label={`展开补丁（共 ${lineCount.toLocaleString("zh-CN")} 行）`}
                        onClick={() => setCollapsed(false)}
                    />
                </HStack>
            )}
        </Card>
    );
}

function ToolImageGallery({
    projectId,
    imagePaths,
    online = true,
}: {
    projectId?: string;
    imagePaths: ReadonlyArray<string>;
    online?: boolean;
}) {
    const showToast = useToast();
    const [preview, setPreview] = useState<{
        attachment: ChatAttachment;
        url: string;
    } | null>(null);
    const items: ChatAttachment[] = imagePaths.map((path) => ({
        name: formatToolImageName(path),
        mime_type: "image/*",
        size_bytes: 0,
        kind: "image",
        path,
    }));

    async function downloadImage(attachment: ChatAttachment) {
        if (!projectId) {
            showToast({
                uniqueID: "agent-tool-image-download",
                body: "当前项目不可用，无法下载图片",
                type: "error",
            });
            return;
        }
        try {
            await http.download({
                path: buildFileContentUrl(
                    projectId,
                    attachment.path,
                    "download",
                ),
                filename: attachment.name,
            });
        } catch (error) {
            showToast({
                uniqueID: "agent-tool-image-download",
                body:
                    error instanceof Error
                        ? error.message
                        : "下载图片失败，请稍后重试",
                type: "error",
            });
        }
    }

    return (
        <VStack gap={2} width="100%" data-tool-image-gallery="true">
            <HStack gap={2} wrap="wrap" vAlign="center">
                {items.map((attachment) => (
                    <MessageImageAttachment
                        key={attachment.path}
                        projectId={projectId}
                        attachment={attachment}
                        online={online}
                        onPreview={(item, url) =>
                            setPreview({ attachment: item, url })
                        }
                    />
                ))}
            </HStack>
            {preview && (
                <Lightbox
                    isOpen
                    onOpenChange={(open) => {
                        if (!open) setPreview(null);
                    }}
                    hasZoom
                    media={{
                        src: preview.url,
                        alt: preview.attachment.name,
                        caption: (
                            <HStack
                                gap={3}
                                vAlign="center"
                                hAlign="between"
                                width="100%"
                            >
                                <Text type="supporting" color="primary">
                                    {preview.attachment.name}
                                </Text>
                                <Button
                                    size="sm"
                                    variant="secondary"
                                    label="下载原图"
                                    icon={
                                        <Icon
                                            icon={ArrowDownTrayIcon}
                                            size="sm"
                                        />
                                    }
                                    onClick={() =>
                                        void downloadImage(preview.attachment)
                                    }
                                />
                            </HStack>
                        ),
                    }}
                />
            )}
        </VStack>
    );
}

function ToolDetails({
    tool,
    presentation,
    projectId,
    online,
}: {
    tool: ToolCall;
    presentation: ToolCallPresentation;
    projectId?: string;
    online?: boolean;
}) {
    const [changedLimit, setChangedLimit] = useState(CHANGED_FILES_PAGE_SIZE);
    const visibleChangedFiles = tool.changed_files.slice(0, changedLimit);
    const remainingChangedFiles = Math.max(
        0,
        tool.changed_files.length - visibleChangedFiles.length,
    );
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
                        <Text type="code" style={{ overflowWrap: "anywhere" }}>
                            {tool.working_directory}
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
                                {visibleChangedFiles.map((file) => (
                                    <Text
                                        type="code"
                                        key={file}
                                        style={{ overflowWrap: "anywhere" }}
                                    >
                                        {file}
                                    </Text>
                                ))}
                                {remainingChangedFiles > 0 && (
                                    <Button
                                        label={`显示更多（剩余 ${remainingChangedFiles.toLocaleString("zh-CN")} 个）`}
                                        variant="ghost"
                                        size="sm"
                                        onClick={() =>
                                            setChangedLimit(
                                                (current) =>
                                                    current +
                                                    CHANGED_FILES_PAGE_SIZE,
                                            )
                                        }
                                    />
                                )}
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
            {tool.image_paths && tool.image_paths.length > 0 && (
                <ToolImageGallery
                    projectId={projectId}
                    imagePaths={tool.image_paths}
                    online={online}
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

function ToolCalls({
    tools,
    projectId,
    online,
}: {
    tools: ToolCall[];
    projectId?: string;
    online?: boolean;
}) {
    return (
        <ChatToolCalls
            label={
                tools.length > 1
                    ? `已完成 ${tools.length.toLocaleString("zh-CN")} 个步骤`
                    : undefined
            }
            calls={tools.map((tool) => {
                const presentation = presentToolCall(tool);
                const statusBadge =
                    presentation.status === "error" ? (
                        <Badge
                            variant="error"
                            label={
                                presentation.failureReason ||
                                presentation.statusLabel
                            }
                        />
                    ) : presentation.status === "running" ? (
                        <Badge
                            variant="info"
                            label={presentation.statusLabel}
                        />
                    ) : undefined;
                return {
                    key: tool.id,
                    name: tool.name,
                    target: presentation.target,
                    node: presentation.node,
                    additions: presentation.additions,
                    deletions: presentation.deletions,
                    stats: statusBadge,
                    errorMessage: presentation.errorMessage,
                    status: presentation.status,
                    resultDetail: (
                        <ToolDetails
                            tool={tool}
                            presentation={presentation}
                            projectId={projectId}
                            online={online}
                        />
                    ),
                };
            })}
        />
    );
}

function partKey(part: AssistantPart): string {
    if (part.kind === "reasoning") return part.block.id;
    if (part.kind === "steer") return `steer-${part.steer.id || part.position}`;
    if (part.kind === "tools") {
        return `tools-${part.position}-${part.tools[0]?.id ?? "empty"}`;
    }
    if (part.kind === "tasks") {
        return `tasks-${part.position}-${part.tasks[0]?.id ?? "empty"}`;
    }
    return `${part.kind}-${part.position}`;
}

function MessageImageAttachment({
    projectId,
    attachment,
    online = true,
    onPreview,
}: {
    projectId?: string;
    attachment: ChatAttachment;
    online?: boolean;
    onPreview: (attachment: ChatAttachment, url: string) => void;
}) {
    const previewPath = projectId
        ? buildFileContentUrl(projectId, attachment.path, "preview")
        : null;
    const {
        url,
        loading,
        error,
        status,
        imgBroken,
        reloadNonce,
        handleRetry,
        onLoadCapture,
        onErrorCapture,
    } = useOnlineImageAsset(previewPath, online);

    if (loading) {
        return (
            <Thumbnail
                label={attachment.name}
                alt={attachment.name}
                isLoading
            />
        );
    }
    if (!previewPath || status === 404) {
        return (
            <Card
                variant="muted"
                padding={2}
                data-attachment-missing={attachment.path}
            >
                <HStack gap={1.5} vAlign="center">
                    <Icon icon={PhotoIcon} size="sm" color="secondary" />
                    <VStack gap={0}>
                        <Text type="supporting" color="primary" maxLines={1}>
                            {attachment.name}
                        </Text>
                        <Text type="supporting" color="secondary">
                            原图已移除
                        </Text>
                    </VStack>
                </HStack>
            </Card>
        );
    }
    if (status === 415) {
        return (
            <Card
                variant="muted"
                padding={2}
                data-attachment-unsupported={attachment.path}
            >
                <HStack gap={1.5} vAlign="center">
                    <Icon icon={PhotoIcon} size="sm" color="secondary" />
                    <VStack gap={0}>
                        <Text type="supporting" color="primary" maxLines={1}>
                            {attachment.name}
                        </Text>
                        <Text type="supporting" color="secondary">
                            无法在线预览
                        </Text>
                    </VStack>
                </HStack>
            </Card>
        );
    }
    if (!url || error || imgBroken) {
        return (
            <Card
                variant="muted"
                padding={2}
                data-attachment-error={attachment.path}
            >
                <HStack gap={2} vAlign="center">
                    <Icon icon={PhotoIcon} size="sm" color="secondary" />
                    <VStack gap={0}>
                        <Text type="supporting" color="primary" maxLines={1}>
                            {attachment.name}
                        </Text>
                        <Text type="supporting" color="secondary">
                            图片加载失败
                        </Text>
                    </VStack>
                    <Button
                        label="重试"
                        size="sm"
                        variant="secondary"
                        icon={<Icon icon={ArrowPathIcon} size="sm" />}
                        onClick={handleRetry}
                    />
                </HStack>
            </Card>
        );
    }
    return (
        <VStack
            gap={0}
            onLoadCapture={onLoadCapture}
            onErrorCapture={onErrorCapture}
        >
            <Thumbnail
                key={reloadNonce}
                src={url}
                alt={attachment.name}
                label={attachment.name}
                onClick={() => onPreview(attachment, url)}
            />
        </VStack>
    );
}

function MessageAttachments({
    projectId,
    attachments,
    online = true,
}: {
    projectId?: string;
    attachments: ChatAttachment[];
    online?: boolean;
}) {
    const showToast = useToast();
    const [preview, setPreview] = useState<{
        attachment: ChatAttachment;
        url: string;
    } | null>(null);
    const images = attachments.filter((item) => item.kind === "image");
    const files = attachments.filter((item) => item.kind !== "image");

    async function downloadAttachment(attachment: ChatAttachment) {
        if (!projectId) {
            showToast({
                uniqueID: "agent-attachment-download",
                body: "当前项目不可用，无法下载附件",
                type: "error",
            });
            return;
        }
        try {
            await http.download({
                path: buildFileContentUrl(
                    projectId,
                    attachment.path,
                    "download",
                ),
                filename: attachment.name,
            });
        } catch (error) {
            showToast({
                uniqueID: "agent-attachment-download",
                body:
                    error instanceof Error
                        ? error.message
                        : "下载附件失败，请稍后重试",
                type: "error",
            });
        }
    }

    return (
        <VStack gap={2} width="100%" data-message-attachments="true">
            {images.length > 0 && (
                <HStack gap={2} wrap="wrap" vAlign="center">
                    {images.map((attachment) => (
                        <MessageImageAttachment
                            key={attachment.path}
                            projectId={projectId}
                            attachment={attachment}
                            online={online}
                            onPreview={(item, url) =>
                                setPreview({ attachment: item, url })
                            }
                        />
                    ))}
                </HStack>
            )}
            {files.length > 0 && (
                <VStack gap={1.5} width="100%">
                    {files.map((attachment) => (
                        <Card
                            key={attachment.path}
                            variant="muted"
                            padding={2}
                            width="100%"
                            data-message-file-attachment={attachment.name}
                            data-message-attachment-kind={attachment.kind}
                        >
                            <HStack gap={2} vAlign="center" hAlign="between">
                                <HStack
                                    gap={1.5}
                                    vAlign="center"
                                    style={{ minWidth: 0 }}
                                >
                                    <Icon
                                        icon={
                                            attachment.kind === "video"
                                                ? FilmIcon
                                                : DocumentTextIcon
                                        }
                                        size="sm"
                                        color="secondary"
                                    />
                                    <VStack gap={0} style={{ minWidth: 0 }}>
                                        <Text
                                            type="supporting"
                                            color="primary"
                                            maxLines={1}
                                        >
                                            {attachment.name}
                                        </Text>
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                            maxLines={1}
                                        >
                                            {formatAttachmentMeta(attachment)}
                                        </Text>
                                    </VStack>
                                </HStack>
                                <IconButton
                                    label={`下载 ${attachment.name}`}
                                    tooltip="下载文件"
                                    size="sm"
                                    variant="ghost"
                                    isDisabled={!projectId}
                                    icon={
                                        <Icon
                                            icon={ArrowDownTrayIcon}
                                            size="sm"
                                        />
                                    }
                                    onClick={() =>
                                        void downloadAttachment(attachment)
                                    }
                                />
                            </HStack>
                        </Card>
                    ))}
                </VStack>
            )}
            {preview && (
                <Lightbox
                    isOpen
                    onOpenChange={(open) => {
                        if (!open) setPreview(null);
                    }}
                    hasZoom
                    media={{
                        src: preview.url,
                        alt: preview.attachment.name,
                        caption: (
                            <HStack
                                gap={3}
                                vAlign="center"
                                hAlign="between"
                                width="100%"
                            >
                                <Text type="supporting" color="primary">
                                    {`${preview.attachment.name} · ${formatAttachmentMeta(preview.attachment)}`}
                                </Text>
                                <Button
                                    size="sm"
                                    variant="secondary"
                                    label="下载原图"
                                    icon={
                                        <Icon
                                            icon={ArrowDownTrayIcon}
                                            size="sm"
                                        />
                                    }
                                    onClick={() =>
                                        void downloadAttachment(
                                            preview.attachment,
                                        )
                                    }
                                />
                            </HStack>
                        ),
                    }}
                />
            )}
        </VStack>
    );
}

export const MessageRow = memo(function MessageRow({
    message,
    projectId,
    online = true,
    reduceMotion = false,
    canRetry,
    onRetry,
    canContinue,
    onContinue,
    canEditResend,
    onEditResend,
    canRegenerate,
    onRegenerate,
    hasFollowingMessages = false,
    canFork,
    onFork,
    canRollbackCheckpoint,
    onRollbackCheckpoint,
    maxMessageBytes = DEFAULT_MAX_MESSAGE_BYTES,
    statusNotice,
    canCancelTasks = false,
    cancellingTaskIds,
    onPreviewTaskOutput,
    onCancelTask,
}: {
    message: Message;
    projectId?: string;
    online?: boolean;
    reduceMotion?: boolean;
    canRetry?: boolean;
    onRetry?: () => void;
    canContinue?: boolean;
    onContinue?: () => void;
    canEditResend?: boolean;
    onEditResend?: (message: Message, text: string) => void;
    canRegenerate?: boolean;
    onRegenerate?: (message: Message) => void;
    hasFollowingMessages?: boolean;
    canFork?: boolean;
    onFork?: (message: Message) => void;
    canRollbackCheckpoint?: boolean;
    onRollbackCheckpoint?: (message: Message) => void;
    maxMessageBytes?: number;
    statusNotice?: string;
    canCancelTasks?: boolean;
    cancellingTaskIds?: ReadonlySet<string>;
    onPreviewTaskOutput?: (task: AgentTask) => void;
    onCancelTask?: (task: AgentTask) => void;
}) {
    const showToast = useToast();
    const { copy, isCopied } = useClipboard({ announce: "已复制到剪贴板" });
    const [editOpen, setEditOpen] = useState(false);
    const [editText, setEditText] = useState("");
    const [editError, setEditError] = useState("");
    const [regenConfirmOpen, setRegenConfirmOpen] = useState(false);
    const [rollbackOpen, setRollbackOpen] = useState(false);
    const [rollbackPreview, setRollbackPreview] = useState<{
        loading: boolean;
        error: string;
        restored: number;
        deleted: number;
    } | null>(null);
    const user = message.role === 1;
    const streaming = message.status === 1;
    const attachments = message.attachments ?? [];
    const hasUserBody =
        user && (Boolean(message.content) || attachments.length > 0);
    const parts = user
        ? []
        : compressAssistantParts(assistantParts(message), streaming);
    const lastPart = parts.at(-1);
    const status = streaming
        ? "正在生成"
        : message.status === 3
          ? "已取消"
          : undefined;
    const canCopy = !!message.content && !streaming;
    const showEditResend = Boolean(user && canEditResend && onEditResend);
    const showRegenerate = Boolean(
        !user && !streaming && canRegenerate && onRegenerate,
    );
    const showFork = Boolean(!user && !streaming && canFork && onFork);
    const showRollbackCheckpoint = Boolean(
        user &&
        message.checkpoint_id &&
        canRollbackCheckpoint &&
        onRollbackCheckpoint,
    );
    const openRollbackDialog = () => {
        setRollbackOpen(true);
        const cpId = message.checkpoint_id;
        if (!projectId || !cpId || !online) {
            setRollbackPreview({
                loading: false,
                error: "",
                restored: 0,
                deleted: 0,
            });
            return;
        }
        setRollbackPreview({
            loading: true,
            error: "",
            restored: 0,
            deleted: 0,
        });
        void http
            .request<ProjectChangesResponse>({
                method: "GET",
                path: buildProjectChangesUrl(projectId, cpId),
            })
            .then((payload) => {
                let restored = 0;
                let deleted = 0;
                for (const file of payload.files ?? []) {
                    if (file.status === "added") deleted += 1;
                    else restored += 1;
                }
                setRollbackPreview({
                    loading: false,
                    error: "",
                    restored,
                    deleted,
                });
            })
            .catch((err) => {
                setRollbackPreview({
                    loading: false,
                    error:
                        err instanceof Error
                            ? err.message
                            : "无法预估本次影响文件数",
                    restored: 0,
                    deleted: 0,
                });
            });
    };
    const messageUsage =
        !user && !streaming && message.usage && message.usage.requests > 0
            ? message.usage
            : null;
    const usageRef = useRef<HTMLSpanElement>(null);

    const openEditDialog = () => {
        setEditText(message.content);
        setEditError("");
        setEditOpen(true);
    };
    const submitEditResend = () => {
        if (!editText.trim() && attachments.length === 0) {
            setEditError("请输入消息内容");
            return;
        }
        if (utf8ByteLength(editText) > maxMessageBytes) {
            setEditError(`消息长度不能超过 ${maxMessageBytes} 字节`);
            return;
        }
        setEditOpen(false);
        setEditError("");
        onEditResend?.(message, editText);
    };

    const footer =
        status ||
        messageUsage ||
        canCopy ||
        showEditResend ||
        showRegenerate ||
        showFork ||
        showRollbackCheckpoint ? (
            <HStack gap={1} vAlign="center">
                {status && (
                    <Text type="supporting" color="secondary">
                        {status}
                    </Text>
                )}
                {messageUsage && (
                    <>
                        <Text
                            ref={usageRef}
                            type="supporting"
                            color="secondary"
                            hasTabularNumbers
                            data-agent-message-usage="true"
                        >
                            {formatTokenUsageBrief(messageUsage)}
                        </Text>
                        <Tooltip
                            anchorRef={usageRef}
                            content={formatTokenUsageDetail(messageUsage)}
                            placement="above"
                        />
                    </>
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
                {showEditResend && (
                    <IconButton
                        data-message-action="edit-resend"
                        label="编辑并重发"
                        tooltip="编辑并重发（丢弃后续消息）"
                        variant="ghost"
                        size="sm"
                        icon={<Icon icon={PencilSquareIcon} size="sm" />}
                        onClick={openEditDialog}
                    />
                )}
                {showRollbackCheckpoint && (
                    <IconButton
                        data-message-action="rollback-checkpoint"
                        label="回滚代码到此步前"
                        tooltip="还原代码到此步前快照"
                        variant="ghost"
                        size="sm"
                        icon={<Icon icon={ArrowUturnLeftIcon} size="sm" />}
                        onClick={openRollbackDialog}
                    />
                )}
                {showRegenerate && (
                    <IconButton
                        data-message-action="regenerate"
                        label="重新生成"
                        tooltip={
                            hasFollowingMessages
                                ? "重新生成（丢弃后续消息）"
                                : "重新生成"
                        }
                        variant="ghost"
                        size="sm"
                        icon={<Icon icon={ArrowPathIcon} size="sm" />}
                        onClick={() => {
                            if (hasFollowingMessages) {
                                setRegenConfirmOpen(true);
                            } else {
                                onRegenerate?.(message);
                            }
                        }}
                    />
                )}
                {showFork && (
                    <IconButton
                        data-message-action="fork"
                        label="从此分叉"
                        tooltip="从此分叉新会话"
                        variant="ghost"
                        size="sm"
                        icon={<Icon icon={ForkArrowIcon} size="sm" />}
                        onClick={() => onFork?.(message)}
                    />
                )}
            </HStack>
        ) : undefined;
    const hasValidTimestamp = isValidTimestampMs(message.created_at);
    const metadata = (hasValidTimestamp || footer) && (
        <ChatMessageMetadata
            timestamp={
                hasValidTimestamp && (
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
    const showCancelContinue =
        !user && message.status === 3 && Boolean(canContinue && onContinue);
    const activeNotice = streaming && statusNotice ? statusNotice : "";
    const citations = !user ? (message.citations ?? []) : [];
    const hasAssistantBody =
        !user &&
        (parts.length > 0 ||
            failed ||
            showCancelContinue ||
            Boolean(activeNotice) ||
            citations.length > 0);
    return (
        <ChatMessage
            data-history-message={message.id}
            sender={user ? "user" : "assistant"}
            avatar={user ? undefined : <Avatar name="Agent" size="md" />}
            metadata={
                (user ? !hasUserBody : !hasAssistantBody) ? metadata : undefined
            }
        >
            {hasUserBody && (
                <ChatMessageBubble variant="filled" metadata={metadata}>
                    <VStack gap={2}>
                        {attachments.length > 0 && (
                            <MessageAttachments
                                projectId={projectId}
                                attachments={attachments}
                                online={online}
                            />
                        )}
                        {message.content && (
                            <ChatTokenizedText
                                className="user-message"
                                data-selectable="true"
                            >
                                {message.content}
                            </ChatTokenizedText>
                        )}
                    </VStack>
                </ChatMessageBubble>
            )}
            {/* 回复放进整列宽的 ghost 气泡，思考、说明和工具共用同一条文字左边线和右边界。 */}
            {hasAssistantBody && (
                <ChatMessageBubble
                    variant="ghost"
                    width="100%"
                    metadata={metadata}
                >
                    <VStack gap={5} data-selectable="true">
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
                                                    projectId={projectId}
                                                    online={online}
                                                />
                                            );
                                        case "tasks":
                                            return (
                                                <TaskPanel
                                                    key={partKey(part)}
                                                    tasks={part.tasks}
                                                    projectId={projectId}
                                                    online={online}
                                                    canCancel={canCancelTasks}
                                                    cancellingTaskIds={
                                                        cancellingTaskIds
                                                    }
                                                    onPreviewOutput={
                                                        onPreviewTaskOutput
                                                    }
                                                    onCancelTask={onCancelTask}
                                                />
                                            );
                                        case "compaction":
                                            return (
                                                <CompactionDivider
                                                    key={partKey(part)}
                                                    block={part.block}
                                                />
                                            );
                                        case "steer":
                                            return (
                                                <SteerTimelineItem
                                                    key={partKey(part)}
                                                    steer={part.steer}
                                                />
                                            );
                                        case "reply":
                                            return (
                                                <Markdown
                                                    key={partKey(part)}
                                                    headingLevelStart={3}
                                                    components={safeContent}
                                                    isStreaming={
                                                        streaming &&
                                                        part === lastPart &&
                                                        !reduceMotion
                                                    }
                                                >
                                                    {part.text}
                                                </Markdown>
                                            );
                                    }
                                })}
                            </VStack>
                        ))}
                        {citations.length > 0 && (
                            <MessageCitations citations={citations} />
                        )}
                        {activeNotice && (
                            <HStack
                                gap={2}
                                vAlign="center"
                                role="status"
                                aria-live="polite"
                                data-agent-retry-notice="true"
                            >
                                <Spinner size="sm" aria-label="任务状态提示" />
                                <Text type="supporting" color="secondary">
                                    {activeNotice}
                                </Text>
                            </HStack>
                        )}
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
                                    ) : canContinue && onContinue ? (
                                        <Button
                                            data-agent-continue-button="true"
                                            label="继续执行"
                                            variant="secondary"
                                            size="sm"
                                            icon={
                                                <Icon
                                                    icon={PlayIcon}
                                                    size="sm"
                                                />
                                            }
                                            onClick={onContinue}
                                        />
                                    ) : undefined
                                }
                            />
                        )}
                        {showCancelContinue && (
                            <HStack gap={2} vAlign="center">
                                <Button
                                    data-agent-continue-button="true"
                                    label="继续执行"
                                    variant="secondary"
                                    size="sm"
                                    icon={<Icon icon={PlayIcon} size="sm" />}
                                    onClick={onContinue}
                                />
                            </HStack>
                        )}
                    </VStack>
                </ChatMessageBubble>
            )}
            {editOpen && (
                <Dialog
                    isOpen
                    width={520}
                    purpose="form"
                    data-edit-resend-dialog="true"
                    onOpenChange={(open) => {
                        if (!open) setEditOpen(false);
                    }}
                >
                    <Layout
                        header={
                            <DialogHeader
                                title="编辑并重发"
                                hasDivider
                                onOpenChange={(open) => {
                                    if (!open) setEditOpen(false);
                                }}
                            />
                        }
                        content={
                            <LayoutContent>
                                <VStack gap={3} width="100%">
                                    <Text type="supporting" color="secondary">
                                        修改后将在当前会话重新发送，并丢弃该消息之后的全部对话记录（已修改的项目文件不会自动撤回）。如需保留后续记录，请使用「从此分叉」。
                                    </Text>
                                    {attachments.length > 0 && (
                                        <Badge
                                            variant="info"
                                            label={`保留原消息的 ${attachments.length} 个附件`}
                                        />
                                    )}
                                    <TextArea
                                        label="消息内容"
                                        rows={5}
                                        value={editText}
                                        onChange={(value) => {
                                            setEditText(value);
                                            if (editError) setEditError("");
                                        }}
                                        status={
                                            editError
                                                ? {
                                                      type: "error",
                                                      message: editError,
                                                  }
                                                : undefined
                                        }
                                    />
                                </VStack>
                            </LayoutContent>
                        }
                        footer={
                            <LayoutFooter hasDivider>
                                <HStack hAlign="end" gap={2} width="100%">
                                    <Button
                                        label="取消"
                                        variant="secondary"
                                        onClick={() => setEditOpen(false)}
                                    />
                                    <Button
                                        label="确认重发"
                                        variant="primary"
                                        isDisabled={
                                            !editText.trim() &&
                                            attachments.length === 0
                                        }
                                        onClick={submitEditResend}
                                    />
                                </HStack>
                            </LayoutFooter>
                        }
                    />
                </Dialog>
            )}
            {regenConfirmOpen && (
                <AlertDialog
                    isOpen
                    title="重新生成此回复？"
                    description="将在当前会话丢弃这条回复及其之后的全部对话记录，并使用原提问重新生成（已修改的项目文件不会自动撤回）。如需保留后续记录，请改用「从此分叉」。"
                    actionLabel="确认重新生成"
                    cancelLabel="取消"
                    actionVariant="destructive"
                    onOpenChange={(open) => {
                        if (!open) setRegenConfirmOpen(false);
                    }}
                    onAction={() => {
                        setRegenConfirmOpen(false);
                        onRegenerate?.(message);
                    }}
                />
            )}
            {rollbackOpen && message.checkpoint_id && (
                <Dialog
                    isOpen
                    width={520}
                    purpose="form"
                    data-rollback-confirm-dialog="true"
                    onOpenChange={(open) => {
                        if (!open) setRollbackOpen(false);
                    }}
                >
                    <Layout
                        header={
                            <DialogHeader
                                title="回滚代码到此步前"
                                hasDivider
                                onOpenChange={(open) => {
                                    if (!open) setRollbackOpen(false);
                                }}
                            />
                        }
                        content={
                            <LayoutContent>
                                <VStack gap={3} width="100%">
                                    <Text>
                                        将把当前项目代码还原到检查点（
                                        {message.checkpoint_id}
                                        ）对应的状态，回滚前会自动保存一份备份快照，对话记录保持不变。
                                    </Text>
                                    {rollbackPreview?.loading ? (
                                        <HStack gap={2} vAlign="center">
                                            <Spinner
                                                size="sm"
                                                aria-label="正在统计受影响文件"
                                            />
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                正在计算受控文件变更数量…
                                            </Text>
                                        </HStack>
                                    ) : rollbackPreview?.error ? (
                                        <Banner
                                            status="warning"
                                            title="暂未获取影响预览"
                                            description={rollbackPreview.error}
                                        />
                                    ) : rollbackPreview ? (
                                        <HStack
                                            gap={1.5}
                                            wrap="wrap"
                                            vAlign="center"
                                        >
                                            <Badge
                                                variant="info"
                                                label={`还原 ${rollbackPreview.restored} 个受控文件`}
                                            />
                                            <Badge
                                                variant="error"
                                                label={`移除 ${rollbackPreview.deleted} 个新增受控文件`}
                                            />
                                        </HStack>
                                    ) : null}
                                    <Card
                                        variant="muted"
                                        padding={3}
                                        width="100%"
                                    >
                                        <VStack gap={1} width="100%">
                                            <Text
                                                type="supporting"
                                                weight="semibold"
                                            >
                                                以下内容未纳入快照，回滚时不会被还原或删除：
                                            </Text>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                • .gitignore 忽略的文件（如
                                                .env、构建产物与缓存）
                                            </Text>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                • node_modules/ 依赖目录
                                            </Text>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                • 超过 10 MiB 的大文件
                                            </Text>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                • .skynet-attachments/
                                                会话附件目录
                                            </Text>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                • .skynet-tasks/
                                                异步任务报告与日志目录
                                            </Text>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                • 嵌套子 Git 仓库内部的改动
                                            </Text>
                                        </VStack>
                                    </Card>
                                </VStack>
                            </LayoutContent>
                        }
                        footer={
                            <LayoutFooter hasDivider>
                                <HStack hAlign="end" gap={2} width="100%">
                                    <Button
                                        label="取消"
                                        variant="secondary"
                                        onClick={() => setRollbackOpen(false)}
                                    />
                                    <Button
                                        label="确认回滚代码"
                                        variant="destructive"
                                        onClick={() => {
                                            setRollbackOpen(false);
                                            onRollbackCheckpoint?.(message);
                                        }}
                                    />
                                </HStack>
                            </LayoutFooter>
                        }
                    />
                </Dialog>
            )}
        </ChatMessage>
    );
});
