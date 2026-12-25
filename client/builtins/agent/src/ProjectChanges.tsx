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

export interface ProjectChangesProps {
    projectId: string | null;
    online: boolean;
    refreshKey?: number;
}

export function ProjectChanges({
    projectId,
    online,
    refreshKey = 0,
}: ProjectChangesProps) {
    const [baseId, setBaseId] = useState("baseline");
    const [loading, setLoading] = useState(false);
    const [error, setError] = useState("");
    const [summary, setSummary] = useState<ProjectChangesResponse | null>(null);
    const [expanded, setExpanded] = useState<Record<string, boolean>>({});
    const [diffs, setDiffs] = useState<Record<string, DiffCacheEntry>>({});
    const seqRef = useRef(0);

    const loadChanges = useCallback(
        async (targetProjectId: string, targetBase: string) => {
            const seq = ++seqRef.current;
            setLoading(true);
            setError("");
            try {
                const payload = await http.request<ProjectChangesResponse>({
                    method: "GET",
                    path: buildProjectChangesUrl(
                        targetProjectId,
                        targetBase === "baseline" ? undefined : targetBase,
                    ),
                });
                if (seq !== seqRef.current) return;
                setSummary(payload);
                setDiffs({});
                if (payload.files.length === 1) {
                    setExpanded({ [payload.files[0].path]: true });
                } else {
                    setExpanded({});
                }
            } catch (err) {
                if (seq !== seqRef.current) return;
                const message =
                    err instanceof AppHttpError
                        ? err.message
                        : err instanceof Error
                          ? err.message
                          : "读取项目改动汇总失败";
                setError(message);
            } finally {
                if (seq === seqRef.current) setLoading(false);
            }
        },
        [],
    );

    useEffect(() => {
        setBaseId("baseline");
        setSummary(null);
        setExpanded({});
        setDiffs({});
        setError("");
    }, [projectId]);

    useEffect(() => {
        if (!projectId || !online) return;
        void loadChanges(projectId, baseId);
    }, [projectId, online, baseId, refreshKey, loadChanges]);

    const loadFileDiff = useCallback(
        async (filePath: string) => {
            if (!projectId || !online) return;
            setDiffs((prev) => ({
                ...prev,
                [filePath]: { loading: true, error: "", data: null },
            }));
            try {
                const payload = await http.request<ProjectChangeDiffResponse>({
                    method: "GET",
                    path: buildProjectChangeDiffUrl(
                        projectId,
                        filePath,
                        baseId === "baseline" ? undefined : baseId,
                    ),
                });
                setDiffs((prev) => ({
                    ...prev,
                    [filePath]: { loading: false, error: "", data: payload },
                }));
            } catch (err) {
                const message =
                    err instanceof AppHttpError
                        ? err.message
                        : err instanceof Error
                          ? err.message
                          : "加载文件差异失败";
                setDiffs((prev) => ({
                    ...prev,
                    [filePath]: { loading: false, error: message, data: null },
                }));
            }
        },
        [projectId, online, baseId],
    );

    useEffect(() => {
        for (const [filePath, isOpen] of Object.entries(expanded)) {
            if (isOpen && !diffs[filePath]) {
                void loadFileDiff(filePath);
            }
        }
    }, [expanded, diffs, loadFileDiff]);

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
                    {summary?.has_baseline && (
                        <>
                            <Badge
                                variant="neutral"
                                label={`${summary.files.length.toLocaleString("zh-CN")} 个文件`}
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

            {baseOptions.length > 1 && (
                <Selector
                    label="对比基线"
                    options={baseOptions}
                    value={baseId}
                    onChange={(value) => {
                        if (value) setBaseId(value);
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
                    description="当前改动文件超过 500 个，仅展示前 500 项。"
                />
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
                        const diffState = diffs[file.path];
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
                                            ) : diffState?.error ? (
                                                <Banner
                                                    status="error"
                                                    title="加载差异失败"
                                                    description={
                                                        diffState.error
                                                    }
                                                />
                                            ) : diffState?.data?.binary ? (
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
                                                    {diffState?.data
                                                        ?.truncated && (
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                        >
                                                            差异内容超过 128 KiB
                                                            预览上限，尾部已截断。
                                                        </Text>
                                                    )}
                                                </>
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
