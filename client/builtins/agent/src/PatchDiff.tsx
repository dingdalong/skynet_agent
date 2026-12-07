import {
    Card,
    HStack,
    Icon,
    IconButton,
    ScrollableArea,
    StackItem,
    Text,
    Tooltip,
    VStack,
    VisuallyHidden,
    useClipboard,
    useToast,
} from "@astryxdesign/core";
import { tokenize, type TokenLine } from "@astryxdesign/core/CodeBlock";
import { Fragment, type CSSProperties } from "react";
import { truncatePathMiddle } from "./format";
import type { AppliedPatchFile } from "./patch";

export function PatchCopyButton({
    title,
    text,
}: {
    title: string;
    text: string;
}) {
    const showToast = useToast();
    const { copy, isCopied } = useClipboard({ announce: "已复制补丁" });
    return (
        <IconButton
            label={`${isCopied ? "已复制补丁" : "复制补丁"} ${title}`}
            tooltip={isCopied ? "已复制" : "复制补丁"}
            variant="ghost"
            size="sm"
            style={{ flexShrink: 0 }}
            icon={<Icon icon={isCopied ? "check" : "copy"} size="sm" />}
            onClick={() => {
                void copy(text).then((copied) => {
                    if (!copied) {
                        showToast({
                            uniqueID: "agent-copy-patch",
                            body: "无法复制补丁",
                            type: "error",
                        });
                    }
                });
            }}
        />
    );
}

function highlighted(text: string, tokens: TokenLine | undefined) {
    if (!tokens?.length) return text;
    let offset = 0;
    const pieces = tokens.map(({ type, start, end }) => {
        const gap = text.slice(offset, start);
        offset = end;
        return (
            <Fragment key={start}>
                {gap}
                <Text
                    type="inherit"
                    style={{
                        color: `var(--color-syntax-${type}, currentColor)`,
                    }}
                >
                    {text.slice(start, end)}
                </Text>
            </Fragment>
        );
    });
    return (
        <>
            {pieces}
            {text.slice(offset)}
        </>
    );
}

export function AppliedPatchDiff({ file }: { file: AppliedPatchFile }) {
    const title = file.move_to ? `${file.path} → ${file.move_to}` : file.path;
    const displayTitle = truncatePathMiddle(title);
    const language =
        /\.([a-z\d]+)$/i.exec(file.move_to || file.path)?.[1]?.toLowerCase() ??
        "plaintext";
    const digits = file.hunks.reduce(
        (width, hunk) =>
            hunk.reduce(
                (max, row) => Math.max(max, String(row.number).length),
                width,
            ),
        1,
    );
    const operation =
        file.operation === "add"
            ? "新建空文件"
            : file.operation === "delete"
              ? "删除空文件"
              : file.move_to
                ? "移动文件"
                : "无文本变化";

    return (
        <Card padding={0} width="100%" className="agent-applied-diff">
            <HStack
                hAlign="between"
                vAlign="center"
                paddingInline={2}
                gap={2}
                className="agent-diff-header"
            >
                <HStack
                    vAlign="center"
                    gap={1.5}
                    className="agent-diff-title"
                    style={{ flex: 1, minWidth: 0 }}
                >
                    <StackItem size="fill" style={{ minWidth: 0 }}>
                        <Tooltip
                            content={title}
                            isEnabled={displayTitle !== title}
                            hasHoverIndication={false}
                        >
                            <Text
                                type="supporting"
                                maxLines={1}
                                hasTruncateTooltip={displayTitle === title}
                                wordBreak="break-all"
                            >
                                {displayTitle}
                            </Text>
                        </Tooltip>
                    </StackItem>
                    <Text
                        type="supporting"
                        hasTabularNumbers
                        style={{
                            color: "var(--color-text-success)",
                            flexShrink: 0,
                            whiteSpace: "nowrap",
                        }}
                    >
                        +{file.additions.toLocaleString("zh-CN")}
                    </Text>
                    <Text
                        type="supporting"
                        hasTabularNumbers
                        style={{
                            color: "var(--color-text-error)",
                            flexShrink: 0,
                            whiteSpace: "nowrap",
                        }}
                    >
                        -{file.deletions.toLocaleString("zh-CN")}
                    </Text>
                </HStack>
                {file.copyText && (
                    <PatchCopyButton title={title} text={file.copyText} />
                )}
            </HStack>
            {file.hunks.length ? (
                <ScrollableArea
                    axis="both"
                    overscroll="contain"
                    label={`${title} 的文件差异`}
                    className="agent-diff-scroll"
                >
                    <VStack
                        as="pre"
                        gap={0}
                        className="agent-diff-lines"
                        style={
                            { "--agent-diff-digits": digits } as CSSProperties
                        }
                    >
                        <VStack as="code" gap={0}>
                            {file.hunks.map((hunk, index) => {
                                const tokens = tokenize(
                                    hunk.map((row) => row.text).join("\n"),
                                    language,
                                );
                                return (
                                    <Fragment key={index}>
                                        {index > 0 && (
                                            <Text
                                                type="inherit"
                                                className="agent-diff-fold"
                                            >
                                                ⋯
                                            </Text>
                                        )}
                                        {hunk.map((row, rowIndex) => (
                                            <HStack
                                                as="span"
                                                gap={0}
                                                key={rowIndex}
                                                className={`agent-diff-row agent-diff-${row.kind}`}
                                            >
                                                <Text
                                                    type="inherit"
                                                    color="inherit"
                                                    className="agent-diff-gutter"
                                                    style={{
                                                        color: "var(--agent-diff-edge, var(--color-text-secondary))",
                                                    }}
                                                >
                                                    {row.kind !== "context" && (
                                                        <VisuallyHidden>
                                                            {row.kind === "add"
                                                                ? "新增行 "
                                                                : "删除行 "}
                                                        </VisuallyHidden>
                                                    )}
                                                    {row.number}
                                                </Text>
                                                <Text
                                                    type="inherit"
                                                    color="inherit"
                                                    className="agent-diff-content"
                                                >
                                                    {highlighted(
                                                        row.text,
                                                        tokens[rowIndex],
                                                    )}
                                                </Text>
                                            </HStack>
                                        ))}
                                    </Fragment>
                                );
                            })}
                        </VStack>
                    </VStack>
                </ScrollableArea>
            ) : (
                <HStack paddingInline={2} paddingBlock={1}>
                    <Text type="supporting">{operation}</Text>
                </HStack>
            )}
        </Card>
    );
}
