import { useCallback, useEffect, useRef, useState } from "react";
import {
    Button,
    Center,
    CodeBlock,
    Dialog,
    DialogHeader,
    EmptyState,
    HStack,
    Icon,
    Layout,
    LayoutContent,
    LayoutFooter,
    Lightbox,
    Spinner,
    Text,
    VStack,
    useToast,
} from "@astryxdesign/core";
import {
    ArrowDownTrayIcon,
    ArrowPathIcon,
    DocumentIcon,
    ExclamationTriangleIcon,
} from "@heroicons/react/24/outline";
import { AppHttpError, http } from "@skynet/app-sdk";
import { useAppAssetUrl } from "@skynet/app-sdk/react";
import {
    buildFileContentUrl,
    formatStorageBytes,
    inferCodeLanguage,
    isPreviewableImageName,
    type ProjectFileEntry,
} from "./format";

const MAX_PREVIEW_IMAGE_BYTES = 5 * 1024 * 1024;

export interface FilePreviewDialogProps {
    projectId: string | null;
    file: ProjectFileEntry | null;
    online?: boolean;
    onClose: () => void;
}

function ImageFilePreview({
    projectId,
    file,
    online = true,
    onClose,
}: {
    projectId: string;
    file: ProjectFileEntry;
    online?: boolean;
    onClose: () => void;
}) {
    const showToast = useToast();
    const oversized = file.size_bytes > MAX_PREVIEW_IMAGE_BYTES;
    const previewPath = oversized
        ? null
        : buildFileContentUrl(projectId, file.path, "preview");
    const downloadPath = buildFileContentUrl(projectId, file.path, "download");
    const { url, loading, error, status, retry } = useAppAssetUrl(previewPath);
    const [imgBroken, setImgBroken] = useState(false);
    const [imgLoaded, setImgLoaded] = useState(false);
    const [reloadNonce, setReloadNonce] = useState(0);
    const [downloadError, setDownloadError] = useState("");
    const pendingOnlineRetryRef = useRef(false);

    const handleRetry = useCallback(() => {
        setImgBroken(false);
        setImgLoaded(false);
        setReloadNonce((n) => n + 1);
        retry();
    }, [retry]);

    useEffect(() => {
        setImgBroken(false);
        setImgLoaded(false);
    }, [file.path, url]);

    useEffect(() => {
        if (oversized || imgLoaded) {
            pendingOnlineRetryRef.current = false;
            return;
        }
        if (!online) {
            pendingOnlineRetryRef.current = true;
            return;
        }
        if (!loading && pendingOnlineRetryRef.current) {
            if ((error && status !== 404 && status !== 415) || imgBroken) {
                pendingOnlineRetryRef.current = false;
                handleRetry();
            } else if (status === 404 || status === 415) {
                pendingOnlineRetryRef.current = false;
            }
        }
    }, [
        online,
        oversized,
        loading,
        error,
        status,
        imgBroken,
        imgLoaded,
        handleRetry,
    ]);

    const triggerDownload = () => {
        setDownloadError("");
        void http
            .download({ path: downloadPath, filename: file.name })
            .catch((err) => {
                const message =
                    err instanceof Error ? err.message : "下载文件失败";
                setDownloadError(message);
                showToast({
                    uniqueID: "agent-file-download",
                    body: message,
                    type: "error",
                });
            });
    };

    if (!oversized && url && !loading && !error && !imgBroken) {
        return (
            <VStack
                gap={0}
                onLoadCapture={() => setImgLoaded(true)}
                onErrorCapture={() => {
                    setImgLoaded(false);
                    setImgBroken(true);
                }}
            >
                <Lightbox
                    key={reloadNonce}
                    isOpen
                    onOpenChange={(open) => {
                        if (!open) onClose();
                    }}
                    hasZoom
                    media={{
                        src: url,
                        alt: file.name,
                        caption: (
                            <HStack gap={2} vAlign="center" hAlign="between">
                                <Text type="supporting" color="primary">
                                    {file.name}（
                                    {formatStorageBytes(file.size_bytes)}）
                                </Text>
                                <Button
                                    label="下载原图"
                                    size="sm"
                                    variant="secondary"
                                    icon={
                                        <Icon
                                            icon={ArrowDownTrayIcon}
                                            size="sm"
                                        />
                                    }
                                    onClick={triggerDownload}
                                />
                            </HStack>
                        ),
                    }}
                />
            </VStack>
        );
    }

    return (
        <Dialog
            isOpen
            width="min(520px, 92vw)"
            onOpenChange={(open) => {
                if (!open) onClose();
            }}
        >
            <Layout
                header={
                    <DialogHeader
                        title={file.name}
                        subtitle={formatStorageBytes(file.size_bytes)}
                        onOpenChange={(open) => {
                            if (!open) onClose();
                        }}
                    />
                }
                content={
                    <LayoutContent>
                        <Center axis="both" padding={4}>
                            {loading ? (
                                <Spinner label="正在加载图片预览…" />
                            ) : (
                                <EmptyState
                                    isCompact
                                    icon={
                                        <Icon
                                            icon={ExclamationTriangleIcon}
                                            size="lg"
                                        />
                                    }
                                    title={
                                        status === 404
                                            ? "原图已移除"
                                            : !oversized &&
                                                status !== 415 &&
                                                (error || imgBroken)
                                              ? "图片加载失败"
                                              : "无法在线预览该图片"
                                    }
                                    description={
                                        downloadError ||
                                        (oversized
                                            ? "图片超过 5 MiB 在线预览上限，请下载查看。"
                                            : undefined) ||
                                        (status === 404
                                            ? "原文件不存在或已被删除。"
                                            : undefined) ||
                                        error ||
                                        (imgBroken
                                            ? "无法加载该图片，请重试或下载查看。"
                                            : undefined) ||
                                        "图片过大或格式不受支持，请下载查看。"
                                    }
                                    actions={
                                        status === 404 ? undefined : (
                                            <HStack gap={2}>
                                                {!oversized &&
                                                    status !== 415 &&
                                                    (error || imgBroken) && (
                                                        <Button
                                                            label="重试"
                                                            variant="secondary"
                                                            icon={
                                                                <Icon
                                                                    icon={
                                                                        ArrowPathIcon
                                                                    }
                                                                    size="sm"
                                                                />
                                                            }
                                                            onClick={
                                                                handleRetry
                                                            }
                                                        />
                                                    )}
                                                <Button
                                                    label="下载文件"
                                                    variant="primary"
                                                    icon={
                                                        <Icon
                                                            icon={
                                                                ArrowDownTrayIcon
                                                            }
                                                            size="sm"
                                                        />
                                                    }
                                                    onClick={triggerDownload}
                                                />
                                            </HStack>
                                        )
                                    }
                                />
                            )}
                        </Center>
                    </LayoutContent>
                }
                footer={
                    <LayoutFooter>
                        <HStack gap={2} hAlign="end">
                            <Button
                                label="关闭"
                                variant="secondary"
                                onClick={onClose}
                            />
                        </HStack>
                    </LayoutFooter>
                }
            />
        </Dialog>
    );
}

export function FilePreviewDialog({
    projectId,
    file,
    online = true,
    onClose,
}: FilePreviewDialogProps) {
    const showToast = useToast();
    const [loading, setLoading] = useState(false);
    const [textContent, setTextContent] = useState<string | null>(null);
    const [unsupportedMessage, setUnsupportedMessage] = useState<string | null>(
        null,
    );
    const [errorMessage, setErrorMessage] = useState<string | null>(null);
    const [downloading, setDownloading] = useState(false);

    const isImage = Boolean(file && isPreviewableImageName(file.name));

    useEffect(() => {
        if (!projectId || !file || isImage) {
            setLoading(false);
            setTextContent(null);
            setUnsupportedMessage(null);
            setErrorMessage(null);
            return;
        }
        let cancelled = false;
        setLoading(true);
        setTextContent(null);
        setUnsupportedMessage(null);
        setErrorMessage(null);
        void http
            .request<string>({
                method: "GET",
                path: buildFileContentUrl(projectId, file.path, "preview"),
                responseType: "text",
            })
            .then((text) => {
                if (cancelled) return;
                if (text.includes("\0")) {
                    setUnsupportedMessage(
                        "二进制文件不支持在线预览，请下载查看",
                    );
                } else {
                    setTextContent(text);
                }
            })
            .catch((err: unknown) => {
                if (cancelled) return;
                if (err instanceof AppHttpError && err.status === 415) {
                    setUnsupportedMessage(
                        err.message || "该文件不支持在线预览，请下载查看",
                    );
                } else {
                    setErrorMessage(
                        err instanceof Error ? err.message : "加载文件预览失败",
                    );
                }
            })
            .finally(() => {
                if (!cancelled) setLoading(false);
            });
        return () => {
            cancelled = true;
        };
    }, [file, isImage, projectId]);

    if (!projectId || !file) return null;

    if (isImage) {
        return (
            <ImageFilePreview
                projectId={projectId}
                file={file}
                online={online}
                onClose={onClose}
            />
        );
    }

    const downloadPath = buildFileContentUrl(projectId, file.path, "download");
    const triggerDownload = () => {
        setDownloading(true);
        void http
            .download({ path: downloadPath, filename: file.name })
            .catch((err: unknown) => {
                showToast({
                    uniqueID: "agent-file-download",
                    body: err instanceof Error ? err.message : "下载文件失败",
                    type: "error",
                });
            })
            .finally(() => setDownloading(false));
    };

    return (
        <Dialog
            isOpen
            width="min(760px, 92vw)"
            maxHeight="82dvh"
            onOpenChange={(open) => {
                if (!open) onClose();
            }}
        >
            <Layout
                header={
                    <DialogHeader
                        title={file.name}
                        subtitle={`${file.path} · ${formatStorageBytes(file.size_bytes)}`}
                        onOpenChange={(open) => {
                            if (!open) onClose();
                        }}
                    />
                }
                content={
                    <LayoutContent isScrollable>
                        <VStack gap={3} width="100%">
                            {loading ? (
                                <Center axis="both" padding={6}>
                                    <Spinner label="正在加载文件内容…" />
                                </Center>
                            ) : unsupportedMessage ? (
                                <Center axis="both" padding={4}>
                                    <EmptyState
                                        isCompact
                                        icon={
                                            <Icon
                                                icon={DocumentIcon}
                                                size="lg"
                                            />
                                        }
                                        title="不支持在线预览"
                                        description={unsupportedMessage}
                                        actions={
                                            <Button
                                                label="下载文件"
                                                variant="primary"
                                                isLoading={downloading}
                                                icon={
                                                    <Icon
                                                        icon={ArrowDownTrayIcon}
                                                        size="sm"
                                                    />
                                                }
                                                onClick={triggerDownload}
                                            />
                                        }
                                    />
                                </Center>
                            ) : errorMessage ? (
                                <Center axis="both" padding={4}>
                                    <EmptyState
                                        isCompact
                                        icon={
                                            <Icon
                                                icon={ExclamationTriangleIcon}
                                                size="lg"
                                            />
                                        }
                                        title="无法加载预览"
                                        description={errorMessage}
                                    />
                                </Center>
                            ) : (
                                <CodeBlock
                                    code={textContent ?? ""}
                                    language={inferCodeLanguage(file.name)}
                                    width="100%"
                                    container="section"
                                    maxHeight="58dvh"
                                    hasCopyButton
                                    data-testid="project-file-preview-code"
                                />
                            )}
                        </VStack>
                    </LayoutContent>
                }
                footer={
                    <LayoutFooter>
                        <HStack gap={2} hAlign="between" width="100%">
                            <Button
                                label="下载文件"
                                variant="secondary"
                                isLoading={downloading}
                                icon={
                                    <Icon icon={ArrowDownTrayIcon} size="sm" />
                                }
                                onClick={triggerDownload}
                            />
                            <Button
                                label="关闭"
                                variant="primary"
                                onClick={onClose}
                            />
                        </HStack>
                    </LayoutFooter>
                }
            />
        </Dialog>
    );
}
