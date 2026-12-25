import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
    AlertDialog,
    Badge,
    Banner,
    BreadcrumbItem,
    Breadcrumbs,
    Button,
    Center,
    Dialog,
    DialogHeader,
    EmptyState,
    FileInput,
    Heading,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    LayoutHeader,
    SegmentedControl,
    SegmentedControlItem,
    Spinner,
    Table,
    Text,
    TextInput,
    VStack,
    type TableColumn,
} from "@astryxdesign/core";
import { pixel, proportional } from "@astryxdesign/core/Table";
import {
    ArchiveBoxArrowDownIcon,
    ArrowDownTrayIcon,
    ArrowPathIcon,
    ChevronLeftIcon,
    DocumentTextIcon,
    EyeIcon,
    FolderIcon,
    FolderPlusIcon,
    LinkIcon,
    TrashIcon,
    XMarkIcon,
} from "@heroicons/react/24/outline";
import { AppHttpError, http } from "@skynet/app-sdk";
import { focusAfterModalClose, useImeCompositionGuard } from "./AgentSurface";
import { FilePreviewDialog } from "./FilePreviewDialog";
import { ProjectChanges } from "./ProjectChanges";
import {
    buildFileArchiveUrl,
    buildFileContentUrl,
    buildFileDeleteUrl,
    buildFileListUrl,
    buildFileMkdirUrl,
    buildProjectUploadUrl,
    formatFileMtime,
    formatStorageBytes,
    type ProjectFileEntry,
    type ProjectFileListResponse,
} from "./format";

const MAX_PROJECT_UPLOAD_BYTES = 50 * 1024 * 1024;

interface FileTableRow extends Record<string, unknown> {
    readonly name: string;
    readonly path: string;
    readonly kind: "dir" | "file" | "link" | "other";
    readonly size_bytes: number;
    readonly mtime: number;
}

interface PendingUploadConflict {
    readonly nonConflicts: File[];
    readonly conflicts: File[];
    readonly blockedNames: string[];
}

export interface ProjectFilesProps {
    projectId: string | null;
    projectName: string;
    online: boolean;
    mode: "panel" | "page";
    onClose: () => void;
    refreshKey?: number;
}

export function ProjectFiles({
    projectId,
    projectName,
    online,
    mode,
    onClose,
    refreshKey = 0,
}: ProjectFilesProps) {
    const [activeTab, setActiveTab] = useState<"files" | "changes">("files");
    const [currentPath, setCurrentPath] = useState("");
    const [entries, setEntries] = useState<ProjectFileEntry[]>([]);
    const [truncated, setTruncated] = useState(false);
    const [loading, setLoading] = useState(false);
    const [uploading, setUploading] = useState(false);
    const [notice, setNotice] = useState<{
        status: "error" | "warning" | "info" | "success";
        title: string;
        description: string;
    } | null>(null);
    const [previewFile, setPreviewFile] = useState<ProjectFileEntry | null>(
        null,
    );
    const [mkdirOpen, setMkdirOpen] = useState(false);
    const [mkdirName, setMkdirName] = useState("");
    const [mkdirError, setMkdirError] = useState("");
    const [mkdirBusy, setMkdirBusy] = useState(false);
    const [deleteTarget, setDeleteTarget] = useState<ProjectFileEntry | null>(
        null,
    );
    const [deleteBusy, setDeleteBusy] = useState(false);
    const [pendingConflict, setPendingConflict] =
        useState<PendingUploadConflict | null>(null);

    const requestSeqRef = useRef(0);
    const lastProjectRef = useRef<string | null>(null);
    const backButtonRef = useRef<HTMLButtonElement>(null);
    const filesAreaRef = useRef<HTMLDivElement>(null);
    const [filesAreaWidth, setFilesAreaWidth] = useState(0);
    const imeGuard = useImeCompositionGuard();
    // Drive column visibility from the file area's own inline width rather than viewport breakpoints
    // so sidebars, split panes, and auxiliary panels never clip action controls.
    const showMtimeColumn = filesAreaWidth >= 500;
    const scopeRef = useRef({ projectId, currentPath, online });
    scopeRef.current = { projectId, currentPath, online };

    useEffect(() => {
        const node = filesAreaRef.current;
        if (!node) return;
        const update = (nextWidth: number) => {
            const rounded = Math.round(nextWidth);
            setFilesAreaWidth((current) =>
                current === rounded ? current : rounded,
            );
        };
        update(node.getBoundingClientRect().width);
        if (typeof ResizeObserver === "undefined") return;
        const observer = new ResizeObserver((list) => {
            for (const entry of list) {
                const inlineSize =
                    entry.contentBoxSize?.[0]?.inlineSize ??
                    entry.contentRect.width;
                update(inlineSize);
            }
        });
        observer.observe(node);
        return () => observer.disconnect();
    }, []);

    useEffect(() => {
        if (mode !== "page") return;
        return focusAfterModalClose(() => backButtonRef.current);
    }, [mode]);

    const isSameScope = useCallback(
        (targetProjectId: string, targetPath: string) =>
            scopeRef.current.projectId === targetProjectId &&
            scopeRef.current.currentPath === targetPath,
        [],
    );

    const loadDirectory = useCallback(
        async (targetProjectId: string, dirPath: string) => {
            const seq = ++requestSeqRef.current;
            setLoading(true);
            try {
                const res = await http.request<ProjectFileListResponse>({
                    method: "GET",
                    path: buildFileListUrl(targetProjectId, dirPath),
                });
                if (requestSeqRef.current !== seq) return;
                setEntries(Array.isArray(res.entries) ? res.entries : []);
                setTruncated(Boolean(res.truncated));
            } catch (err: unknown) {
                if (requestSeqRef.current !== seq) return;
                setNotice({
                    status: "error",
                    title: "加载目录失败",
                    description:
                        err instanceof Error ? err.message : "无法读取项目目录",
                });
            } finally {
                if (requestSeqRef.current === seq) {
                    setLoading(false);
                }
            }
        },
        [],
    );

    useEffect(() => {
        if (!projectId) {
            requestSeqRef.current += 1;
            setLoading(false);
            setMkdirOpen(false);
            setMkdirName("");
            setMkdirError("");
            setPendingConflict(null);
            setDeleteTarget(null);
            setPreviewFile(null);
            return;
        }
        if (lastProjectRef.current !== projectId) {
            lastProjectRef.current = projectId;
            requestSeqRef.current += 1;
            setEntries([]);
            setTruncated(false);
            setNotice(null);
            setPreviewFile(null);
            setMkdirOpen(false);
            setMkdirName("");
            setMkdirError("");
            setDeleteTarget(null);
            setPendingConflict(null);
            if (currentPath !== "") {
                setCurrentPath("");
                return;
            }
        }
        if (online) {
            void loadDirectory(projectId, currentPath);
        }
    }, [currentPath, loadDirectory, online, projectId]);

    const navigateTo = useCallback(
        (nextPath: string) => {
            if (!online) return;
            setNotice(null);
            setCurrentPath(nextPath);
        },
        [online],
    );

    const executeUploads = useCallback(
        async (
            items: Array<{ file: File; overwrite: boolean }>,
            blockedNames: string[] = [],
        ) => {
            if (!projectId || (!items.length && !blockedNames.length)) return;
            const targetProjectId = projectId;
            const targetPath = currentPath;
            setUploading(true);
            setNotice(null);
            let uploadedCount = 0;
            const failures: string[] = blockedNames.map(
                (name) => `「${name}」与现有目录或符号链接重名，无法覆盖`,
            );
            for (const { file, overwrite } of items) {
                if (scopeRef.current.projectId !== targetProjectId) {
                    break;
                }
                if (file.size > MAX_PROJECT_UPLOAD_BYTES) {
                    failures.push(`「${file.name}」超过 50 MiB 上限`);
                    continue;
                }
                try {
                    await http.upload({
                        path: buildProjectUploadUrl(
                            targetProjectId,
                            targetPath,
                            file.name || "file",
                            overwrite,
                        ),
                        file,
                        headers: {
                            "Content-Type":
                                file.type || "application/octet-stream",
                        },
                    });
                    uploadedCount += 1;
                } catch (err: unknown) {
                    if (err instanceof AppHttpError && err.status === 409) {
                        failures.push(`「${file.name}」已存在（重名冲突）`);
                    } else {
                        failures.push(
                            `「${file.name}」${err instanceof Error ? err.message : "上传失败"}`,
                        );
                    }
                }
            }
            setUploading(false);
            if (!isSameScope(targetProjectId, targetPath)) return;
            if (failures.length > 0) {
                setNotice({
                    status: uploadedCount > 0 ? "warning" : "error",
                    title:
                        uploadedCount > 0
                            ? `已上传 ${uploadedCount} 个文件，部分失败`
                            : "上传未完成",
                    description: failures.join("；"),
                });
            } else if (uploadedCount > 0) {
                setNotice({
                    status: "success",
                    title: "上传完成",
                    description: `已上传 ${uploadedCount} 个文件到当前目录。`,
                });
            }
            if (scopeRef.current.online) {
                await loadDirectory(targetProjectId, targetPath);
            }
        },
        [currentPath, isSameScope, loadDirectory, projectId],
    );

    useEffect(() => {
        if (projectId && online && refreshKey > 0) {
            void loadDirectory(projectId, currentPath);
        }
    }, [refreshKey]);

    const handleSelectUploadFiles = useCallback(
        (selected: File | File[] | null) => {
            if (!selected || !projectId || !online) return;
            const list = Array.isArray(selected) ? selected : [selected];
            if (!list.length) return;
            const entryByName = new Map(
                entries.map((entry) => [entry.name, entry]),
            );
            const conflicts: File[] = [];
            const blockedNames: string[] = [];
            const nonConflicts: File[] = [];
            for (const file of list) {
                const existing = entryByName.get(file.name);
                if (!existing) {
                    nonConflicts.push(file);
                } else if (existing.kind === "file") {
                    conflicts.push(file);
                } else {
                    blockedNames.push(file.name);
                }
            }
            if (conflicts.length > 0) {
                setPendingConflict({ nonConflicts, conflicts, blockedNames });
                return;
            }
            if (blockedNames.length > 0 && nonConflicts.length === 0) {
                setNotice({
                    status: "error",
                    title: "存在同名目录或符号链接，无法覆盖",
                    description: `请先更改文件名或移除同名项：${blockedNames.join("、")}`,
                });
                return;
            }
            void executeUploads(
                nonConflicts.map((file) => ({ file, overwrite: false })),
                blockedNames,
            );
        },
        [entries, executeUploads, online, projectId],
    );

    const handleResolveConflictOverwrite = () => {
        if (!pendingConflict) return;
        const plan = [
            ...pendingConflict.nonConflicts.map((file) => ({
                file,
                overwrite: false,
            })),
            ...pendingConflict.conflicts.map((file) => ({
                file,
                overwrite: true,
            })),
        ];
        const blockedNames = pendingConflict.blockedNames;
        setPendingConflict(null);
        void executeUploads(plan, blockedNames);
    };

    const handleResolveConflictSkip = () => {
        if (!pendingConflict) return;
        const remaining = pendingConflict.nonConflicts;
        const blockedNames = pendingConflict.blockedNames;
        setPendingConflict(null);
        if (remaining.length > 0 || blockedNames.length > 0) {
            void executeUploads(
                remaining.map((file) => ({ file, overwrite: false })),
                blockedNames,
            );
        }
    };

    const handleCreateDirectory = async () => {
        if (!projectId || !online) return;
        const trimmed = mkdirName.trim();
        if (
            !trimmed ||
            trimmed === "." ||
            trimmed === ".." ||
            trimmed.includes("/") ||
            trimmed.includes("\\")
        ) {
            setMkdirError("目录名称不能包含斜杠或为 . / ..");
            return;
        }
        const targetProjectId = projectId;
        const targetPath = currentPath;
        setMkdirBusy(true);
        setMkdirError("");
        try {
            await http.request({
                method: "POST",
                path: buildFileMkdirUrl(targetProjectId),
                body: { dir: targetPath, name: trimmed },
            });
            if (!isSameScope(targetProjectId, targetPath)) return;
            setMkdirOpen(false);
            setMkdirName("");
            setNotice(null);
            await loadDirectory(targetProjectId, targetPath);
        } catch (err: unknown) {
            if (!isSameScope(targetProjectId, targetPath)) return;
            setMkdirError(err instanceof Error ? err.message : "新建目录失败");
        } finally {
            setMkdirBusy(false);
        }
    };

    const handleConfirmDelete = async () => {
        if (!projectId || !deleteTarget) return;
        const targetProjectId = projectId;
        const targetPath = currentPath;
        setDeleteBusy(true);
        const target = deleteTarget;
        try {
            await http.request({
                method: "DELETE",
                path: buildFileDeleteUrl(targetProjectId, target.path),
            });
            if (!isSameScope(targetProjectId, targetPath)) return;
            setDeleteTarget(null);
            setNotice(null);
            await loadDirectory(targetProjectId, targetPath);
        } catch (err: unknown) {
            if (!isSameScope(targetProjectId, targetPath)) return;
            setDeleteTarget(null);
            setNotice({
                status: "error",
                title: `无法删除「${target.name}」`,
                description:
                    err instanceof Error ? err.message : "删除文件或目录失败",
            });
        } finally {
            setDeleteBusy(false);
        }
    };

    const triggerDownloadFile = useCallback(
        (entry: ProjectFileEntry) => {
            if (!projectId) return;
            setNotice(null);
            void http
                .download({
                    path: buildFileContentUrl(
                        projectId,
                        entry.path,
                        "download",
                    ),
                    filename: entry.name,
                })
                .catch((err: unknown) => {
                    setNotice({
                        status: "error",
                        title: `下载「${entry.name}」失败`,
                        description:
                            err instanceof Error ? err.message : "下载失败",
                    });
                });
        },
        [projectId],
    );

    const triggerDownloadArchive = useCallback(
        (dirPath: string, baseName: string) => {
            if (!projectId) return;
            setNotice(null);
            const archiveName = `${baseName.trim() || "project"}.tar.gz`;
            void http
                .download({
                    path: buildFileArchiveUrl(projectId, dirPath),
                    filename: archiveName,
                })
                .catch((err: unknown) => {
                    setNotice({
                        status: "error",
                        title: "导出目录失败",
                        description:
                            err instanceof Error ? err.message : "打包导出失败",
                    });
                });
        },
        [projectId],
    );

    const pathSegments = useMemo(
        () => (currentPath ? currentPath.split("/").filter(Boolean) : []),
        [currentPath],
    );

    const currentArchiveLabel =
        pathSegments.length > 0
            ? pathSegments[pathSegments.length - 1]
            : projectName || "project";

    const rows = useMemo<FileTableRow[]>(
        () => entries.map((entry) => ({ ...entry })),
        [entries],
    );

    const columns = useMemo<TableColumn<FileTableRow>[]>(() => {
        const list: TableColumn<FileTableRow>[] = [
            {
                key: "name",
                header: "名称",
                width: proportional(3, {
                    minWidth: 108,
                }),
                renderCell: (row) => {
                    if (row.kind === "dir") {
                        return (
                            <Button
                                label={row.name}
                                variant="ghost"
                                size="sm"
                                isDisabled={!online}
                                icon={<Icon icon={FolderIcon} size="sm" />}
                                onClick={() => navigateTo(row.path)}
                            />
                        );
                    }
                    if (row.kind === "file") {
                        return (
                            <Button
                                label={row.name}
                                variant="ghost"
                                size="sm"
                                isDisabled={!online}
                                icon={
                                    <Icon icon={DocumentTextIcon} size="sm" />
                                }
                                onClick={() => setPreviewFile(row)}
                            />
                        );
                    }
                    return (
                        <HStack gap={1.5} vAlign="center">
                            <Icon icon={LinkIcon} size="sm" color="disabled" />
                            <Text color="disabled" maxLines={1}>
                                {row.name}
                            </Text>
                            <Badge variant="neutral" label="符号链接" />
                        </HStack>
                    );
                },
            },
            {
                key: "size_bytes",
                header: "大小",
                width: pixel(76),
                align: "end",
                renderCell: (row) => (
                    <Text type="supporting" color="secondary" hasTabularNumbers>
                        {row.kind === "file"
                            ? formatStorageBytes(row.size_bytes)
                            : "—"}
                    </Text>
                ),
            },
        ];
        if (showMtimeColumn) {
            list.push({
                key: "mtime",
                header: "修改时间",
                width: pixel(136),
                renderCell: (row) => (
                    <Text type="supporting" color="secondary" hasTabularNumbers>
                        {formatFileMtime(row.mtime)}
                    </Text>
                ),
            });
        }
        list.push({
            key: "path",
            header: "操作",
            width: pixel(116),
            align: "end",
            renderCell: (row) => {
                if (row.kind === "dir") {
                    return (
                        <HStack gap={1} hAlign="end" vAlign="center">
                            <IconButton
                                label={`打包下载目录 ${row.name}`}
                                tooltip="打包下载 (.tar.gz)"
                                size="sm"
                                variant="ghost"
                                isDisabled={!online}
                                icon={
                                    <Icon
                                        icon={ArchiveBoxArrowDownIcon}
                                        size="sm"
                                    />
                                }
                                onClick={() =>
                                    triggerDownloadArchive(row.path, row.name)
                                }
                            />
                            <IconButton
                                label={`删除目录 ${row.name}`}
                                tooltip="删除空目录"
                                size="sm"
                                variant="ghost"
                                isDisabled={!online}
                                icon={<Icon icon={TrashIcon} size="sm" />}
                                onClick={() => setDeleteTarget(row)}
                            />
                        </HStack>
                    );
                }
                if (row.kind === "file") {
                    return (
                        <HStack gap={1} hAlign="end" vAlign="center">
                            <IconButton
                                label={`预览文件 ${row.name}`}
                                tooltip="只读预览"
                                size="sm"
                                variant="ghost"
                                isDisabled={!online}
                                icon={<Icon icon={EyeIcon} size="sm" />}
                                onClick={() => setPreviewFile(row)}
                            />
                            <IconButton
                                label={`下载文件 ${row.name}`}
                                tooltip="下载文件"
                                size="sm"
                                variant="ghost"
                                isDisabled={!online}
                                icon={
                                    <Icon icon={ArrowDownTrayIcon} size="sm" />
                                }
                                onClick={() => triggerDownloadFile(row)}
                            />
                            <IconButton
                                label={`删除文件 ${row.name}`}
                                tooltip="删除文件"
                                size="sm"
                                variant="ghost"
                                isDisabled={!online}
                                icon={<Icon icon={TrashIcon} size="sm" />}
                                onClick={() => setDeleteTarget(row)}
                            />
                        </HStack>
                    );
                }
                return (
                    <Text type="supporting" color="disabled">
                        不可访问
                    </Text>
                );
            },
        });
        return list;
    }, [
        navigateTo,
        online,
        showMtimeColumn,
        triggerDownloadArchive,
        triggerDownloadFile,
    ]);

    return (
        <>
            <Layout
                height="fill"
                header={
                    <LayoutHeader hasDivider padding={mode === "panel" ? 3 : 4}>
                        <VStack gap={2} width="100%">
                            {mode === "page" && (
                                <HStack width="100%">
                                    <Button
                                        ref={backButtonRef}
                                        label="返回对话"
                                        variant="ghost"
                                        size="sm"
                                        icon={
                                            <Icon
                                                icon={ChevronLeftIcon}
                                                size="sm"
                                            />
                                        }
                                        style={{
                                            marginInlineStart:
                                                "calc(-1 * var(--spacing-2))",
                                        }}
                                        onClick={onClose}
                                    />
                                </HStack>
                            )}
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                gap={2}
                                width="100%"
                            >
                                <VStack
                                    gap={0}
                                    style={{ flex: "1 1 0", minWidth: 0 }}
                                >
                                    <Heading level={mode === "page" ? 1 : 3}>
                                        项目文件
                                    </Heading>
                                    <Text
                                        type="supporting"
                                        color="secondary"
                                        maxLines={1}
                                    >
                                        {projectName || "云端项目"}
                                    </Text>
                                </VStack>
                                <HStack
                                    gap={1}
                                    vAlign="center"
                                    style={{ flexShrink: 0 }}
                                >
                                    <IconButton
                                        label="刷新文件列表"
                                        tooltip="刷新"
                                        size="sm"
                                        variant="ghost"
                                        isDisabled={
                                            !online || !projectId || loading
                                        }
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
                                        onClick={() => {
                                            if (projectId) {
                                                setNotice(null);
                                                void loadDirectory(
                                                    projectId,
                                                    currentPath,
                                                );
                                            }
                                        }}
                                    />
                                    {mode === "panel" && (
                                        <IconButton
                                            label="收起项目文件"
                                            tooltip="收起"
                                            size="sm"
                                            variant="ghost"
                                            icon={
                                                <Icon
                                                    icon={XMarkIcon}
                                                    size="sm"
                                                />
                                            }
                                            onClick={onClose}
                                        />
                                    )}
                                </HStack>
                            </HStack>
                            <SegmentedControl
                                label="项目面板视图"
                                value={activeTab}
                                onChange={(value) => {
                                    if (
                                        value === "files" ||
                                        value === "changes"
                                    )
                                        setActiveTab(value);
                                }}
                                data-project-files-tabs="true"
                            >
                                <SegmentedControlItem
                                    value="files"
                                    label="文件"
                                />
                                <SegmentedControlItem
                                    value="changes"
                                    label="改动汇总"
                                />
                            </SegmentedControl>
                            {activeTab === "files" && (
                                <HStack gap={1.5} wrap="wrap" vAlign="center">
                                    <Button
                                        label="新建目录"
                                        size="sm"
                                        variant="secondary"
                                        isDisabled={!online || !projectId}
                                        icon={
                                            <Icon
                                                icon={FolderPlusIcon}
                                                size="sm"
                                            />
                                        }
                                        onClick={() => {
                                            setMkdirName("");
                                            setMkdirError("");
                                            setMkdirOpen(true);
                                        }}
                                    />
                                    <Button
                                        label="导出 .tar.gz"
                                        size="sm"
                                        variant="secondary"
                                        isDisabled={!online || !projectId}
                                        icon={
                                            <Icon
                                                icon={ArchiveBoxArrowDownIcon}
                                                size="sm"
                                            />
                                        }
                                        onClick={() =>
                                            triggerDownloadArchive(
                                                currentPath,
                                                currentArchiveLabel,
                                            )
                                        }
                                    />
                                </HStack>
                            )}
                        </VStack>
                    </LayoutHeader>
                }
                content={
                    <LayoutContent
                        isScrollable
                        padding={mode === "panel" ? 3 : 4}
                        style={{ overscrollBehavior: "contain" }}
                    >
                        {activeTab === "changes" ? (
                            <ProjectChanges
                                projectId={projectId}
                                online={online}
                                refreshKey={refreshKey}
                            />
                        ) : (
                            <VStack
                                ref={filesAreaRef}
                                gap={3}
                                width="100%"
                                data-project-files-drawer="true"
                                data-project-files-mode={mode}
                            >
                                <Breadcrumbs
                                    variant="supporting"
                                    label="项目目录路径"
                                >
                                    <BreadcrumbItem
                                        isCurrent={
                                            !online || pathSegments.length === 0
                                        }
                                        onClick={() => {
                                            if (
                                                online &&
                                                pathSegments.length > 0
                                            )
                                                navigateTo("");
                                        }}
                                    >
                                        根目录
                                    </BreadcrumbItem>
                                    {pathSegments.map((segment, index) => {
                                        const target = pathSegments
                                            .slice(0, index + 1)
                                            .join("/");
                                        const isLast =
                                            index === pathSegments.length - 1;
                                        return (
                                            <BreadcrumbItem
                                                key={target}
                                                isCurrent={!online || isLast}
                                                onClick={() => {
                                                    if (online && !isLast)
                                                        navigateTo(target);
                                                }}
                                            >
                                                {segment}
                                            </BreadcrumbItem>
                                        );
                                    })}
                                </Breadcrumbs>

                                {!online && (
                                    <Banner
                                        status="warning"
                                        title="当前未连接服务器"
                                        description="连接恢复后可继续浏览、上传或管理项目文件。"
                                    />
                                )}

                                <FileInput
                                    label="上传项目文件"
                                    isLabelHidden
                                    mode="dropzone"
                                    isMultiple
                                    value={null}
                                    maxSize={MAX_PROJECT_UPLOAD_BYTES}
                                    isLoading={uploading}
                                    isDisabled={
                                        !online || !projectId || uploading
                                    }
                                    placeholder="选择或拖拽文件上传到当前目录（单文件 ≤ 50 MiB）"
                                    onChange={handleSelectUploadFiles}
                                />

                                {notice && (
                                    <Banner
                                        status={notice.status}
                                        title={notice.title}
                                        description={notice.description}
                                        isDismissable
                                        dismissLabel="关闭提示"
                                        onDismiss={() => setNotice(null)}
                                    />
                                )}

                                {truncated && (
                                    <Banner
                                        status="warning"
                                        title="目录条目已截断"
                                        description="当前目录包含超过 1000 个条目，仅展示前 1000 项。"
                                    />
                                )}

                                {loading && rows.length === 0 ? (
                                    <VStack
                                        data-macos-group="true"
                                        data-agent-files-group="true"
                                        width="100%"
                                        padding={4}
                                    >
                                        <Center axis="both" padding={4}>
                                            <Spinner label="正在读取项目文件…" />
                                        </Center>
                                    </VStack>
                                ) : rows.length === 0 ? (
                                    <VStack
                                        data-macos-group="true"
                                        data-agent-files-group="true"
                                        width="100%"
                                        padding={4}
                                    >
                                        <EmptyState
                                            isCompact
                                            icon={
                                                <Icon
                                                    icon={FolderIcon}
                                                    size="lg"
                                                />
                                            }
                                            title="当前目录为空"
                                            description="可拖拽文件到上方区域上传，或点击新建目录。"
                                        />
                                    </VStack>
                                ) : (
                                    <VStack
                                        data-macos-group="true"
                                        data-agent-files-group="true"
                                        width="100%"
                                        padding={0}
                                    >
                                        <Table<FileTableRow>
                                            data={rows}
                                            columns={columns}
                                            idKey="path"
                                            density="compact"
                                            hasHover
                                            textOverflow="truncate"
                                        />
                                    </VStack>
                                )}
                            </VStack>
                        )}
                    </LayoutContent>
                }
            />

            <Dialog
                purpose="form"
                isOpen={mkdirOpen}
                onOpenChange={(open) => {
                    if (!open && !mkdirBusy) {
                        setMkdirOpen(false);
                        setMkdirError("");
                    }
                }}
            >
                <Layout
                    header={
                        <DialogHeader
                            title="新建目录"
                            subtitle={
                                currentPath
                                    ? `位置：/${currentPath}`
                                    : "位置：项目根目录"
                            }
                            onOpenChange={(open) => {
                                if (!open && !mkdirBusy) {
                                    setMkdirOpen(false);
                                    setMkdirError("");
                                }
                            }}
                        />
                    }
                    content={
                        <LayoutContent>
                            <TextInput
                                label="目录名称"
                                placeholder="例如 src 或 assets"
                                enterKeyHint="done"
                                hasAutoFocus
                                value={mkdirName}
                                onChange={(val) => {
                                    setMkdirName(val);
                                    if (mkdirError) setMkdirError("");
                                }}
                                status={
                                    mkdirError
                                        ? { type: "error", message: mkdirError }
                                        : undefined
                                }
                                onCompositionStartCapture={
                                    imeGuard.onCompositionStartCapture
                                }
                                onCompositionEndCapture={
                                    imeGuard.onCompositionEndCapture
                                }
                                onKeyDown={(e) => {
                                    if (
                                        e.key === "Enter" &&
                                        !imeGuard.isImeComposingEvent(e)
                                    ) {
                                        void handleCreateDirectory();
                                    }
                                }}
                            />
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter>
                            <HStack gap={2} hAlign="end">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    isDisabled={mkdirBusy}
                                    onClick={() => {
                                        setMkdirOpen(false);
                                        setMkdirError("");
                                    }}
                                />
                                <Button
                                    label="创建"
                                    variant="primary"
                                    isLoading={mkdirBusy}
                                    isDisabled={!mkdirName.trim() || mkdirBusy}
                                    onClick={() => void handleCreateDirectory()}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>

            <AlertDialog
                isOpen={Boolean(pendingConflict)}
                onOpenChange={(open) => {
                    if (!open) handleResolveConflictSkip();
                }}
                title="检测到同名文件"
                description={
                    pendingConflict
                        ? `当前目录已存在以下同名文件：${pendingConflict.conflicts.map((f) => f.name).join("、")}。选择「覆盖」将替换原文件，选择「跳过」将保留原文件。`
                        : ""
                }
                actionLabel="覆盖"
                cancelLabel="跳过"
                actionVariant="primary"
                onAction={handleResolveConflictOverwrite}
            />

            <AlertDialog
                isOpen={Boolean(deleteTarget)}
                onOpenChange={(open) => {
                    if (!open && !deleteBusy) setDeleteTarget(null);
                }}
                title={
                    deleteTarget?.kind === "dir"
                        ? `删除空目录「${deleteTarget.name}」？`
                        : `删除文件「${deleteTarget?.name ?? ""}」？`
                }
                description={
                    deleteTarget?.kind === "dir"
                        ? "仅支持删除空目录；若目录内仍有文件请先清空后再删。"
                        : "文件删除后不可恢复，已发送消息中引用该文件的附件将降级显示。"
                }
                actionLabel="删除"
                cancelLabel="取消"
                actionVariant="destructive"
                isActionLoading={deleteBusy}
                onAction={() => void handleConfirmDelete()}
            />

            <FilePreviewDialog
                projectId={projectId}
                file={previewFile}
                online={online}
                onClose={() => setPreviewFile(null)}
            />
        </>
    );
}
