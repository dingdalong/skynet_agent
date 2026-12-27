import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    Center,
    EmptyState,
    HStack,
    Icon,
    Selector,
    Spinner,
    Text,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    ChevronDownIcon,
    ChevronRightIcon,
    DocumentTextIcon,
} from "@heroicons/react/24/outline";
import { AppHttpError, http } from "@skynet/app-sdk";
import { InfoPopover } from "@skynet/ui";
import { AppliedPatchDiff } from "./PatchDiff";
import { formatSkippedReasonLabel } from "./RollbackDialog";
import {
    buildProjectChangeDiffUrl,
    buildProjectChangesUrl,
    formatFileMtime,
    type ProjectChangeDiffResponse,
    type ProjectChangeFile,
    type ProjectChangesResponse,
} from "./format";
import { presentAppliedPatch } from "./patch";

interface DiffCacheEntry {
    readonly loading: boolean;
    readonly error: string;
    readonly conflict?: boolean;
    readonly data: ProjectChangeDiffResponse | null;
}

const STATUS_BADGE: Record<
    ProjectChangeFile["status"],
    { label: string; variant: "success" | "info" | "error" | "neutral" }
> = {
    added: { label: "新增", variant: "success" },
    modified: { label: "修改", variant: "info" },
    deleted: { label: "删除", variant: "error" },
    renamed: { label: "重命名", variant: "neutral" },
};

export function projectChangesDiffCacheKey(
    viewSeq: number,
    projectId: string,
    baseId: string,
    filePath: string,
): string {
    return `${viewSeq}\0${projectId}\0${baseId}\0${filePath}`;
}

export function formatChangesCountLabel(
    summary: ProjectChangesResponse,
): string {
    const shown = summary.files.length;
    if (summary.truncated) {
        const fullTotal =
            (summary.restored_count ?? 0) + (summary.deleted_count ?? 0);
        if (fullTotal > shown) {
            return `已展示 ${shown.toLocaleString("zh-CN")} / 共 ${fullTotal.toLocaleString("zh-CN")} 个文件`;
        }
        return `${shown.toLocaleString("zh-CN")}+ 个文件`;
    }
    return `${shown.toLocaleString("zh-CN")} 个文件`;
}

export interface ProjectChangesProps {
    projectId: string | null;
    online: boolean;
    refreshKey?: number;
    fixedBaseCheckpointId?: string;
}

export function ProjectChanges({
    projectId,
    online,
    refreshKey = 0,
    fixedBaseCheckpointId,
}: ProjectChangesProps) {
    const lockedBase = fixedBaseCheckpointId?.trim() || "";
    const [selectedBaseId, setSelectedBaseId] = useState("baseline");
    const baseId = lockedBase || selectedBaseId;
    const [loading, setLoading] = useState(false);
    const [error, setError] = useState("");
    const [summary, setSummary] = useState<ProjectChangesResponse | null>(null);
    const [viewSeq, setViewSeq] = useState(0);
    const [expanded, setExpanded] = useState<Record<string, boolean>>({});
    const [diffs, setDiffs] = useState<Record<string, DiffCacheEntry>>({});
    const seqRef = useRef(0);
    const lastProjectRef = useRef<string | null>(null);
    const mountedRef = useRef(true);

    useEffect(() => {
        mountedRef.current = true;
        return () => {
            mountedRef.current = false;
            seqRef.current += 1;
        };
    }, []);

    const loadChanges = useCallback(
        async (targetProjectId: string, targetBase: string) => {
            const seq = ++seqRef.current;
            setLoading(true);
            setError("");
            setExpanded({});
            setDiffs({});
            try {
                const payload = await http.request<ProjectChangesResponse>({
                    method: "GET",
                    path: buildProjectChangesUrl(
                        targetProjectId,
                        targetBase === "baseline" ? undefined : targetBase,
                    ),
                });
                if (!mountedRef.current || seq !== seqRef.current) return;
                setSummary(payload);
                setViewSeq(seq);
                setDiffs({});
                if (payload.files.length === 1) {
                    setExpanded({ [payload.files[0].path]: true });
                } else {
                    setExpanded({});
                }
            } catch (err) {
                if (!mountedRef.current || seq !== seqRef.current) return;
                const message =
                    err instanceof AppHttpError
                        ? err.message
                        : err instanceof Error
                          ? err.message
                          : "读取项目改动汇总失败";
                setError(message);
            } finally {
                if (mountedRef.current && seq === seqRef.current)
                    setLoading(false);
            }
        },
        [],
    );

    useEffect(() => {
        if (!projectId) {
            lastProjectRef.current = null;
            seqRef.current += 1;
            setLoading(false);
            setSummary(null);
            setViewSeq(0);
            setExpanded({});
            setDiffs({});
            setError("");
            return;
        }
        if (lastProjectRef.current !== projectId) {
            lastProjectRef.current = projectId;
            seqRef.current += 1;
            setLoading(false);
            setSummary(null);
            setViewSeq(0);
            setExpanded({});
            setDiffs({});
            setError("");
            if (!lockedBase && selectedBaseId !== "baseline") {
                setSelectedBaseId("baseline");
                return;
            }
        }
        if (!online) {
            seqRef.current += 1;
            setLoading(false);
            setDiffs((prev) => {
                let changed = false;
                const next: Record<string, DiffCacheEntry> = {};
                for (const [key, entry] of Object.entries(prev)) {
                    if (entry.loading) {
                        changed = true;
                    } else {
                        next[key] = entry;
                    }
                }
                return changed ? next : prev;
            });
            return;
        }
        void loadChanges(projectId, baseId);
    }, [
        projectId,
        online,
        baseId,
        lockedBase,
        selectedBaseId,
        refreshKey,
        loadChanges,
    ]);

    const loadFileDiff = useCallback(
        async (file: ProjectChangeFile) => {
            const treeId = summary?.tree_id ?? "";
            if (!projectId || !online || loading || !treeId) return;
            const requestSeq = seqRef.current;
            if (viewSeq !== requestSeq) return;
            const cacheKey = projectChangesDiffCacheKey(
                requestSeq,
                projectId,
                baseId,
                file.path,
            );
            setDiffs((prev) => ({
                ...prev,
                [cacheKey]: {
                    loading: true,
                    error: "",
                    conflict: false,
                    data: null,
                },
            }));
            try {
                const payload = await http.request<ProjectChangeDiffResponse>({
                    method: "GET",
                    path: buildProjectChangeDiffUrl(
                        projectId,
                        file.path,
                        baseId === "baseline" ? undefined : baseId,
                        treeId,
                        file.old_path,
                    ),
                });
                if (!mountedRef.current || requestSeq !== seqRef.current)
                    return;
                setDiffs((prev) => ({
                    ...prev,
                    [cacheKey]: {
                        loading: false,
                        error: "",
                        conflict: false,
                        data: payload,
                    },
                }));
            } catch (err) {
                if (!mountedRef.current || requestSeq !== seqRef.current)
                    return;
                const isConflict =
                    err instanceof AppHttpError && err.status === 409;
                const message =
                    err instanceof AppHttpError
                        ? err.message
                        : err instanceof Error
                          ? err.message
                          : "加载文件差异失败";
                setDiffs((prev) => ({
                    ...prev,
                    [cacheKey]: {
                        loading: false,
                        error: message,
                        conflict: isConflict,
                        data: null,
                    },
                }));
            }
        },
        [projectId, online, baseId, loading, viewSeq, summary?.tree_id],
    );

    useEffect(() => {
        if (
            !projectId ||
            !online ||
            loading ||
            viewSeq !== seqRef.current ||
            !summary?.tree_id
        )
            return;
        for (const file of summary.files) {
            if (!expanded[file.path]) continue;
            const cacheKey = projectChangesDiffCacheKey(
                viewSeq,
                projectId,
                baseId,
                file.path,
            );
            if (!diffs[cacheKey]) {
                void loadFileDiff(file);
            }
        }
    }, [
        expanded,
        diffs,
        loadFileDiff,
        projectId,
        online,
        baseId,
        loading,
        viewSeq,
        summary,
    ]);

    const baseOptions = useMemo(() => {
        const list = [{ value: "baseline", label: "首次改动前（默认基线）" }];
        for (const cp of summary?.checkpoints ?? []) {
            const label = cp.created_at
                ? `${cp.id.slice(0, 14)} · ${formatFileMtime(Math.floor(cp.created_at / 1000))}`
                : cp.id;
            list.push({ value: cp.id, label });
        }
        return list;
    }, [summary?.checkpoints]);

    const toggleFile = (filePath: string) => {
        setExpanded((prev) => {
            const nextOpen = !prev[filePath];
            return { ...prev, [filePath]: nextOpen };
        });
    };

    return (
        <VStack gap={3} width="100%" data-project-changes="true">
            {!online && (
                <Banner
                    status="warning"
                    title="当前未连接服务器"
                    description="连接恢复后可查看项目改动汇总与文件差异。"
                />
            )}

            <HStack
                hAlign="between"
                vAlign="center"
                gap={2}
                wrap="wrap"
                width="100%"
            >
                <HStack gap={1.5} vAlign="center" wrap="wrap">
                    <Text type="supporting" color="secondary" weight="semibold">
                        改动汇总
                    </Text>
                    <InfoPopover label="改动汇总说明">
                        Agent
                        在本项目执行写入或命令前会自动记录基线快照；.gitignore
                        忽略项、node_modules/、超 10 MiB
                        大文件、附件与嵌套子仓库不计入快照。
                    </InfoPopover>
                    {lockedBase && (
                        <Badge
                            variant="info"
                            label={`锁定基线：${lockedBase}`}
                            data-project-changes-fixed-base={lockedBase}
                        />
                    )}
                    {summary?.has_baseline && (
                        <>
                            <Badge
                                variant="neutral"
                                label={formatChangesCountLabel(summary)}
                            />
                            {summary.total_additions > 0 && (
                                <Badge
                                    variant="success"
                                    label={`+${summary.total_additions.toLocaleString("zh-CN")}`}
                                />
                            )}
                            {summary.total_deletions > 0 && (
                                <Badge
                                    variant="error"
                                    label={`−${summary.total_deletions.toLocaleString("zh-CN")}`}
                                />
                            )}
                        </>
                    )}
                </HStack>
                <Button
                    label="刷新"
                    size="sm"
                    variant="secondary"
                    isDisabled={!online || !projectId || loading}
                    icon={
                        <Icon
                            icon={ArrowPathIcon}
                            size="sm"
                            className={loading ? "skynet-spin" : undefined}
                        />
                    }
                    onClick={() => {
                        if (projectId) void loadChanges(projectId, baseId);
                    }}
                />
            </HStack>

            {!lockedBase && baseOptions.length > 1 && (
                <Selector
                    label="对比基线"
                    options={baseOptions}
                    value={baseId}
                    onChange={(value) => {
                        if (value) setSelectedBaseId(value);
                    }}
                />
            )}

            {error && (
                <Banner
                    status="error"
                    title="读取改动失败"
                    description={error}
                />
            )}

            {summary?.truncated && (
                <Banner
                    status="warning"
                    title="改动文件列表已截断"
                    description={
                        (summary.restored_count ?? 0) +
                            (summary.deleted_count ?? 0) >
                        summary.files.length
                            ? `当前共有 ${((summary.restored_count ?? 0) + (summary.deleted_count ?? 0)).toLocaleString("zh-CN")} 个受控改动文件，仅展示前 ${summary.files.length.toLocaleString("zh-CN")} 项。`
                            : "当前改动文件超过 500 个，仅展示前 500 项。"
                    }
                />
            )}

            {summary &&
                ((summary.skipped_total ?? 0) > 0 ||
                    (summary.skipped_paths?.length ?? 0) > 0) && (
                    <Card
                        variant="muted"
                        padding={3}
                        width="100%"
                        data-project-changes-skipped="true"
                    >
                        <VStack gap={1} width="100%">
                            <Text type="supporting" weight="semibold">
                                {`快照范围说明：以下 ${Math.max(summary.skipped_total ?? 0, summary.skipped_paths?.length ?? 0)} 处路径未纳入快照（不计入受控 Diff）：`}
                            </Text>
                            {(summary.skipped_paths ?? [])
                                .slice(0, 10)
                                .map((item) => (
                                    <Text
                                        key={item.path}
                                        type="supporting"
                                        color="secondary"
                                    >
                                        {`• ${item.path}（${formatSkippedReasonLabel(item.reason)}）`}
                                    </Text>
                                ))}
                            {(summary.skipped_truncated ||
                                (summary.skipped_paths?.length ?? 0) > 10) && (
                                <Text type="supporting" color="secondary">
                                    {`… 其余 ${Math.max(0, Math.max(summary.skipped_total ?? 0, summary.skipped_paths?.length ?? 0) - Math.min(10, summary.skipped_paths?.length ?? 0))} 处已省略`}
                                </Text>
                            )}
                        </VStack>
                    </Card>
                )}

            {loading && !summary ? (
                <Center axis="both" padding={6}>
                    <Spinner label="正在计算项目改动…" />
                </Center>
            ) : !summary?.has_baseline || summary.files.length === 0 ? (
                <EmptyState
                    isCompact
                    icon={<Icon icon={DocumentTextIcon} size="lg" />}
                    title="暂无受控代码改动"
                    description="Agent 修改项目文件后会在此展示改动"
                />
            ) : (
                <VStack gap={2} width="100%">
                    {summary.files.map((file) => {
                        const isOpen = Boolean(expanded[file.path]);
                        const diffCacheKey = projectId
                            ? projectChangesDiffCacheKey(
                                  viewSeq,
                                  projectId,
                                  baseId,
                                  file.path,
                              )
                            : "";
                        const diffState = diffCacheKey
                            ? diffs[diffCacheKey]
                            : undefined;
                        const badge =
                            STATUS_BADGE[file.status] ?? STATUS_BADGE.modified;
                        const applied =
                            diffState?.data &&
                            !diffState.data.binary &&
                            diffState.data.unified_diff
                                ? presentAppliedPatch(
                                      [
                                          {
                                              path: diffState.data.path,
                                              operation:
                                                  diffState.data.operation,
                                              unified_diff:
                                                  diffState.data.unified_diff,
                                          },
                                      ],
                                      undefined,
                                  )?.[0]
                                : undefined;

                        return (
                            <Card
                                key={file.path}
                                variant="default"
                                padding={2}
                                width="100%"
                                data-change-file={file.path}
                            >
                                <VStack gap={2} width="100%">
                                    <HStack
                                        hAlign="between"
                                        vAlign="center"
                                        gap={2}
                                        width="100%"
                                    >
                                        <HStack
                                            gap={1.5}
                                            vAlign="center"
                                            style={{ flex: 1, minWidth: 0 }}
                                        >
                                            <Button
                                                label={
                                                    file.old_path
                                                        ? `${file.old_path} → ${file.path}`
                                                        : file.path
                                                }
                                                size="sm"
                                                variant="ghost"
                                                icon={
                                                    <Icon
                                                        icon={
                                                            isOpen
                                                                ? ChevronDownIcon
                                                                : ChevronRightIcon
                                                        }
                                                        size="sm"
                                                    />
                                                }
                                                onClick={() =>
                                                    toggleFile(file.path)
                                                }
                                            />
                                        </HStack>
                                        <HStack
                                            gap={1}
                                            vAlign="center"
                                            style={{ flexShrink: 0 }}
                                        >
                                            <Badge
                                                variant={badge.variant}
                                                label={badge.label}
                                            />
                                            {file.binary ? (
                                                <Badge
                                                    variant="neutral"
                                                    label="二进制"
                                                />
                                            ) : (
                                                <>
                                                    {file.additions > 0 && (
                                                        <Badge
                                                            variant="success"
                                                            label={`+${file.additions.toLocaleString("zh-CN")}`}
                                                        />
                                                    )}
                                                    {file.deletions > 0 && (
                                                        <Badge
                                                            variant="error"
                                                            label={`−${file.deletions.toLocaleString("zh-CN")}`}
                                                        />
                                                    )}
                                                </>
                                            )}
                                        </HStack>
                                    </HStack>

                                    {isOpen && (
                                        <VStack gap={1.5} width="100%">
                                            {diffState?.loading ? (
                                                <Center axis="both" padding={3}>
                                                    <Spinner label="正在加载差异…" />
                                                </Center>
                                            ) : diffState?.conflict ? (
                                                <Banner
                                                    status="warning"
                                                    title="改动视图已过期"
                                                    description={
                                                        diffState.error ||
                                                        "当前改动汇总对应的快照树已被清理，请刷新改动汇总后再展开。"
                                                    }
                                                    endContent={
                                                        <Button
                                                            label="刷新改动汇总"
                                                            size="sm"
                                                            variant="secondary"
                                                            isDisabled={
                                                                !online ||
                                                                !projectId ||
                                                                loading
                                                            }
                                                            onClick={() => {
                                                                if (projectId) {
                                                                    void loadChanges(
                                                                        projectId,
                                                                        baseId,
                                                                    );
                                                                }
                                                            }}
                                                        />
                                                    }
                                                />
                                            ) : diffState?.error ? (
                                                <Banner
                                                    status="error"
                                                    title="加载差异失败"
                                                    description={
                                                        diffState.error
                                                    }
                                                    endContent={
                                                        <Button
                                                            label="重试"
                                                            size="sm"
                                                            variant="secondary"
                                                            isDisabled={!online}
                                                            onClick={() =>
                                                                void loadFileDiff(
                                                                    file,
                                                                )
                                                            }
                                                        />
                                                    }
                                                />
                                            ) : !diffState?.data ? (
                                                !online ? (
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        当前未连接服务器，恢复连接后可查看文件差异。
                                                    </Text>
                                                ) : loading ||
                                                  (viewSeq === seqRef.current &&
                                                      Boolean(
                                                          summary?.tree_id,
                                                      )) ? (
                                                    <Center
                                                        axis="both"
                                                        padding={3}
                                                    >
                                                        <Spinner label="正在加载差异…" />
                                                    </Center>
                                                ) : (
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        当前改动汇总尚未刷新成功，请先点击顶部「刷新」后再展开查看。
                                                    </Text>
                                                )
                                            ) : diffState.data.binary ? (
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                >
                                                    二进制文件，无法展示文本差异。
                                                </Text>
                                            ) : applied ? (
                                                <>
                                                    <AppliedPatchDiff
                                                        file={applied}
                                                    />
                                                    {diffState.data
                                                        .truncated && (
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                        >
                                                            差异内容超过 128 KiB
                                                            预览上限，尾部已截断。
                                                        </Text>
                                                    )}
                                                </>
                                            ) : diffState.data.truncated ? (
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                >
                                                    差异内容超过 128 KiB
                                                    预览上限，首个变更块过大，无法在线展示。
                                                </Text>
                                            ) : (
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                >
                                                    无文本行变更（空文件或仅权限变化）。
                                                </Text>
                                            )}
                                        </VStack>
                                    )}
                                </VStack>
                            </Card>
                        );
                    })}
                </VStack>
            )}
        </VStack>
    );
}
