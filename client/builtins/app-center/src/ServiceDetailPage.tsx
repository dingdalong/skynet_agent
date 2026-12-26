import { Fragment, useEffect, useState, type ReactNode } from "react";
import {
    Badge,
    Banner,
    Button,
    CheckboxInput,
    Dialog,
    DialogHeader,
    Divider,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    List,
    ListItem,
    MetadataList,
    MetadataListItem,
    SegmentedControl,
    SegmentedControlItem,
    Spinner,
    StackItem,
    StatusDot,
    Text,
    ToggleButton,
    ToggleButtonGroup,
    VStack,
    useToast,
} from "@astryxdesign/core";
import { useClipboard } from "@astryxdesign/core/hooks";
import { CheckIcon, ClipboardDocumentIcon } from "@heroicons/react/24/outline";
import {
    formatPackageSize,
    formatReleaseVersion,
    permissionLabel,
    storeCategoryLabel,
} from "@skynet/contracts";
import { AppCenterGroup } from "./AppCenterGroup";
import { StoreAppIcon, StoreScreenshotGallery } from "./AppCenterViews";
import { ServiceSettingsForm } from "./ServiceSettingsForm";
import {
    availableServiceScopes,
    buildSettingInputs,
    defaultServiceScope,
    formatAiReviewModeLabel,
    formatMemoryMiB,
    formatPackageMeta,
    missingRequiredSettings,
    productionSaveActionMeta,
    releaseReadinessItems,
    serviceDisplayName,
    serviceScopeLabel,
    serviceStatusMeta,
    summarizeAiReview,
    testSaveActionMeta,
    validateSettingDefs,
    type AiReview,
    type ClientPackage,
    type DeploySummary,
    type Service,
    type ServiceDetailScope,
    type SettingInput,
    type StrongConfirmKind,
} from "./presentation";

export type ActionOutcome = { ok: boolean; error?: string };

function CopyableValue({
    value,
    copyLabel,
    toastLabel,
}: {
    value?: string;
    copyLabel: string;
    toastLabel: string;
}) {
    const showToast = useToast();
    const { copy, isCopied } = useClipboard({
        announce: `已复制${toastLabel}`,
    });
    const display = value?.trim();
    if (!display) {
        return (
            <Text type="supporting" color="secondary">
                —
            </Text>
        );
    }

    async function handleCopy() {
        const copied = await copy(display!);
        if (copied) {
            showToast({
                uniqueID: `copy-${toastLabel}`,
                body: `已复制${toastLabel}`,
                type: "info",
                autoHideDuration: 2200,
            });
        } else {
            showToast({
                uniqueID: `copy-error-${toastLabel}`,
                body: "无法写入剪贴板，请手动复制",
                type: "error",
            });
        }
    }

    return (
        <HStack gap={1.5} vAlign="center" hAlign="between" width="100%">
            <Text
                type="supporting"
                maxLines={2}
                wordBreak="break-all"
                hasTruncateTooltip
                data-selectable="true"
            >
                {display}
            </Text>
            <IconButton
                label={isCopied ? `已复制${copyLabel}` : `复制${copyLabel}`}
                tooltip={isCopied ? "已复制" : `复制${copyLabel}`}
                size="sm"
                variant="ghost"
                icon={
                    <Icon
                        icon={isCopied ? CheckIcon : ClipboardDocumentIcon}
                        size="sm"
                    />
                }
                onClick={() => void handleCopy()}
            />
        </HStack>
    );
}

function PackageInfo({ client }: { client?: ClientPackage }) {
    if (!client) {
        return <MetadataListItem label="客户端包">仅服务端</MetadataListItem>;
    }
    return (
        <>
            <MetadataListItem label="客户端版本">
                <Text hasTabularNumbers style={{ overflowWrap: "anywhere" }}>
                    {formatPackageMeta(
                        client.version,
                        formatPackageSize(client.size),
                    )}
                </Text>
            </MetadataListItem>
            <MetadataListItem label="客户端包摘要">
                <CopyableValue
                    value={client.digest}
                    copyLabel="客户端包摘要"
                    toastLabel="客户端包摘要"
                />
            </MetadataListItem>
            <MetadataListItem label="客户端权限">
                {(client.permissions ?? []).map(permissionLabel).join("、") ||
                    "无"}
            </MetadataListItem>
            <MetadataListItem label="客户端网络来源">
                <Text
                    type="supporting"
                    wordBreak="break-all"
                    data-selectable="true"
                >
                    {(client.network_origins ?? []).join("、") || "无"}
                </Text>
            </MetadataListItem>
        </>
    );
}

function DeployInfo({ deploy }: { deploy?: DeploySummary }) {
    if (!deploy) return null;
    return (
        <>
            <MetadataListItem label="内存上限">
                <Text hasTabularNumbers>
                    {formatMemoryMiB(deploy.memory_mib)}
                </Text>
            </MetadataListItem>
            <MetadataListItem label="外部网络">
                {deploy.egress ? "允许出网" : "禁止出网"}
            </MetadataListItem>
            <MetadataListItem label="私有数据卷">
                {deploy.volume_mount_path || "无"}
            </MetadataListItem>
        </>
    );
}

function StoreListingPreview({
    section,
    title,
    appId,
    appName,
    client,
    showReadiness = false,
    wide = true,
}: {
    section: string;
    title: string;
    appId: string;
    appName: string;
    client: ClientPackage;
    showReadiness?: boolean;
    wide?: boolean;
}) {
    const checklist = showReadiness ? releaseReadinessItems(client) : [];
    const readyCount = checklist.filter((item) => item.ready).length;
    const allReady = checklist.length > 0 && readyCount === checklist.length;
    const screenshots = client.screenshots ?? [];

    return (
        <AppCenterGroup
            section={section}
            title={title}
            badge={
                showReadiness
                    ? {
                          variant: allReady ? "success" : "warning",
                          label: allReady
                              ? "资料齐全"
                              : `已就绪 ${readyCount}/${checklist.length}`,
                      }
                    : undefined
            }
            gap={3}
        >
            <HStack gap={3} vAlign="center" width="100%">
                <StoreAppIcon
                    item={{
                        appId,
                        name: appName,
                        icon: client.icon,
                        assetDigest: client.digest,
                    }}
                    size={60}
                />
                <StackItem size="fill" style={{ minWidth: 0 }}>
                    <VStack gap={1} width="100%">
                        <HStack gap={2} vAlign="center" wrap="wrap">
                            <Text weight="semibold">{appName}</Text>
                            <Badge
                                variant="neutral"
                                label={storeCategoryLabel(client.category)}
                            />
                        </HStack>
                        <Text
                            type="supporting"
                            color="secondary"
                            data-selectable="true"
                            style={{ overflowWrap: "anywhere" }}
                        >
                            {client.description || "尚未填写一句话简介"}
                        </Text>
                    </VStack>
                </StackItem>
            </HStack>

            {showReadiness && (
                <>
                    <Divider />
                    <VStack
                        gap={1.5}
                        width="100%"
                        data-release-readiness="true"
                    >
                        <Text type="label" weight="semibold">
                            正式上架资料就绪清单
                        </Text>
                        <List
                            aria-label="正式上架资料就绪清单"
                            density="compact"
                            edge="flush"
                            hasDividers
                        >
                            {checklist.map((item) => (
                                <ListItem
                                    key={item.key}
                                    label={item.label}
                                    description={item.hint}
                                    endContent={
                                        <Badge
                                            variant={
                                                item.ready
                                                    ? "success"
                                                    : "warning"
                                            }
                                            label={
                                                item.ready ? "已就绪" : "待补齐"
                                            }
                                            style={{ flexShrink: 0 }}
                                        />
                                    }
                                />
                            ))}
                        </List>
                    </VStack>
                </>
            )}

            {(client.introduction || client.release_notes) && (
                <>
                    <Divider />
                    <MetadataList
                        data-selectable="true"
                        label={{ position: "start", width: "6.5rem" }}
                    >
                        {client.introduction && (
                            <MetadataListItem label="详细介绍">
                                <Text
                                    type="supporting"
                                    style={{
                                        whiteSpace: "pre-line",
                                        overflowWrap: "anywhere",
                                    }}
                                >
                                    {client.introduction}
                                </Text>
                            </MetadataListItem>
                        )}
                        {client.release_notes && (
                            <MetadataListItem label="版本更新说明">
                                <Text
                                    type="supporting"
                                    style={{
                                        whiteSpace: "pre-line",
                                        overflowWrap: "anywhere",
                                    }}
                                >
                                    {client.release_notes}
                                </Text>
                            </MetadataListItem>
                        )}
                    </MetadataList>
                </>
            )}

            {screenshots.length > 0 && client.digest && (
                <>
                    <Divider />
                    <VStack gap={2} width="100%">
                        <Text type="label" weight="semibold">
                            应用展示图（{screenshots.length} 张）
                        </Text>
                        <StoreScreenshotGallery
                            appId={appId}
                            appName={appName}
                            digest={client.digest}
                            screenshots={screenshots}
                            wide={wide}
                        />
                    </VStack>
                </>
            )}
        </AppCenterGroup>
    );
}

function AiReviewReportGroup({
    section,
    title,
    review,
    running = false,
    blockCount = 0,
    mode = "pending",
    headerEnd,
}: {
    section: string;
    title: string;
    review?: AiReview;
    running?: boolean;
    blockCount?: number;
    mode?: "test" | "pending";
    headerEnd?: ReactNode;
}) {
    const summary = summarizeAiReview(review);
    const reviewedAtLabel =
        review?.reviewed_at && review.reviewed_at > 0
            ? new Date(review.reviewed_at * 1000).toLocaleString("zh-CN")
            : "";
    const modeLabel = formatAiReviewModeLabel(review);
    const badge = running
        ? { variant: "info" as const, label: "审查中" }
        : mode === "test" && summary.missing
          ? { variant: "neutral" as const, label: "待预检" }
          : { variant: summary.badgeVariant, label: summary.label };

    return (
        <AppCenterGroup
            section={section}
            title={title}
            badge={badge}
            headerEnd={headerEnd}
        >
            {blockCount > 0 && (
                <Banner
                    status="warning"
                    container="card"
                    title={`自上次批准以来累计已有 ${blockCount} 次镜像被 AI 判为高风险（含当前版本）`}
                />
            )}
            {running ? (
                <HStack gap={2} vAlign="center" width="100%">
                    <Spinner label="正在执行全栈 AI 安全审查…" />
                    <Text type="supporting" color="secondary">
                        正在从受保护 main
                        分支直读全栈源码并执行审查（大型应用将自动分批审查，可能需要数十秒至数分钟），完成后页面将自动刷新结果。
                    </Text>
                </HStack>
            ) : summary.missing ? (
                mode === "test" ? (
                    <Text type="supporting" color="secondary">
                        尚未对当前测试槽提交运行 AI 安全审查。点击「运行 AI
                        审查」即可自助完成可信预检，通过后提交正式上架时将直接复用本报告。
                    </Text>
                ) : (
                    <Banner
                        status="error"
                        container="card"
                        title="缺少 AI 辅助审查报告"
                        description="服务端要求必须完成上架前 AI 辅助审查方可批准；请先驳回并让开发者重新审查提交。"
                    />
                )
            ) : review?.status === "failed" ? (
                <Banner
                    status="error"
                    container="card"
                    title="AI 审查未完成"
                    description={
                        review.error ||
                        (mode === "test"
                            ? "审查未能正常完成，请稍后重试或检查模型服务配置。"
                            : "审查未能正常完成，建议先驳回让开发者重跑审查。")
                    }
                />
            ) : (
                <>
                    <HStack gap={2} vAlign="center" wrap="wrap" width="100%">
                        {modeLabel && (
                            <Badge variant="neutral" label={modeLabel} />
                        )}
                        {review?.commit_sha && (
                            <Text
                                type="supporting"
                                color="secondary"
                                data-selectable="true"
                            >
                                {`提交：${review.commit_sha.slice(0, 12)}`}
                            </Text>
                        )}
                        {review?.reviewer_model && (
                            <Text type="supporting" color="secondary">
                                {`模型：${review.reviewer_model}`}
                            </Text>
                        )}
                        {reviewedAtLabel && (
                            <Text type="supporting" color="secondary">
                                {`时间：${reviewedAtLabel}`}
                            </Text>
                        )}
                    </HStack>
                    {review?.diff_summary && (
                        <Text
                            type="supporting"
                            color="secondary"
                            data-selectable="true"
                        >
                            {review.diff_summary}
                        </Text>
                    )}
                    {review?.summary && (
                        <Text type="supporting" data-selectable="true">
                            {review.summary}
                        </Text>
                    )}
                    {summary.findings.length > 0 && (
                        <VStack gap={3} width="100%">
                            {summary.findings.map((finding, idx) => (
                                <Fragment
                                    key={`${finding.rule_id}-${finding.file}-${finding.line}-${idx}`}
                                >
                                    <Divider />
                                    <VStack gap={1} width="100%">
                                        <HStack
                                            gap={1.5}
                                            vAlign="center"
                                            wrap="wrap"
                                        >
                                            <Badge
                                                variant={
                                                    finding.severity === "block"
                                                        ? "error"
                                                        : "warning"
                                                }
                                                label={
                                                    finding.severity === "block"
                                                        ? `${finding.rule_id} 高风险`
                                                        : `${finding.rule_id} 警示`
                                                }
                                            />
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                                wordBreak="break-all"
                                                data-selectable="true"
                                            >
                                                {`${finding.file}:${finding.line}`}
                                            </Text>
                                        </HStack>
                                        <Text
                                            type="supporting"
                                            weight="semibold"
                                            data-selectable="true"
                                        >
                                            {finding.title}
                                        </Text>
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                            data-selectable="true"
                                        >
                                            {finding.detail}
                                        </Text>
                                        {finding.suggestion && (
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                                data-selectable="true"
                                            >
                                                {`建议：${finding.suggestion}`}
                                            </Text>
                                        )}
                                    </VStack>
                                </Fragment>
                            ))}
                        </VStack>
                    )}
                </>
            )}
            {(review?.skipped_file_count ?? 0) > 0 && (
                <>
                    <Divider />
                    <VStack gap={1} width="100%">
                        <Text type="supporting" color="secondary">
                            {`未审查文件（共 ${review?.skipped_file_count} 个${
                                (review?.skipped_files?.length ?? 0) > 0
                                    ? "，以下为样例"
                                    : ""
                            }）：`}
                        </Text>
                        {(review?.skipped_files ?? []).map((path) => (
                            <Text
                                key={path}
                                type="supporting"
                                color="secondary"
                                wordBreak="break-all"
                                data-selectable="true"
                            >
                                {`· ${path}`}
                            </Text>
                        ))}
                    </VStack>
                </>
            )}
            <Divider />
            <Text type="supporting" color="secondary">
                审查范围说明：本报告由平台直接读取受保护 main
                分支不可变提交的全栈明文源码（服务端 Lua/Proto/deploy.json
                与前端
                TS/TSX/HTML/CSS/manifest.json）生成，并严格绑定提交哈希与不可变镜像摘要；运行期动态行为仍依赖沙盒隔离、CSP、宿主权限校验与人工审批复核。
            </Text>
        </AppCenterGroup>
    );
}

export function ServiceDetailPage({
    service,
    scope,
    onScopeChange,
    administrator,
    iosPlatform,
    wide = true,
    busy,
    onToggleEnabled,
    onReview,
    onReviewCreate,
    onReviewTestQuota,
    onOpenTest,
    onRemoveTest,
    onRunAiReview,
    onSaveSettings,
    onSaveTestSettings,
    onRequestRemove,
    onDirtyChange,
}: {
    service: Service;
    scope: ServiceDetailScope;
    onScopeChange: (scope: ServiceDetailScope) => void;
    administrator: boolean;
    iosPlatform: boolean;
    wide?: boolean;
    busy: boolean;
    onToggleEnabled: (service: Service, enable: boolean) => void;
    onReview: (
        service: Service,
        approve: boolean,
        settings?: SettingInput[],
        forceApprove?: boolean,
    ) => Promise<ActionOutcome>;
    onReviewCreate: (service: Service, approve: boolean) => void;
    onReviewTestQuota: (service: Service, approve: boolean) => void;
    onOpenTest: (service: Service, asAdmin: boolean) => void;
    onRemoveTest: (service: Service) => void;
    onRunAiReview?: (service: Service) => void;
    onSaveSettings: (
        service: Service,
        settings: SettingInput[],
    ) => Promise<ActionOutcome>;
    onSaveTestSettings: (
        service: Service,
        settings: SettingInput[],
    ) => Promise<ActionOutcome>;
    onRequestRemove: (service: Service) => void;
    onDirtyChange?: (dirty: boolean) => void;
}) {
    const scopes = availableServiceScopes(service);
    const activeScope = defaultServiceScope(service, scope);
    useEffect(() => {
        if (activeScope !== scope) onScopeChange(activeScope);
    }, [activeScope, scope, onScopeChange]);

    const [testRole, setTestRole] = useState<"admin" | "user">("admin");
    useEffect(() => {
        setTestRole("admin");
    }, [service.app_id]);

    // Strictly isolated draft states per scope/target version so edits never cross environments.
    const [prodDrafts, setProdDrafts] = useState<Record<string, string>>({});
    const [prodClears, setProdClears] = useState<Record<string, boolean>>({});
    const [prodError, setProdError] = useState("");

    const [testDrafts, setTestDrafts] = useState<Record<string, string>>({});
    const [testClears, setTestClears] = useState<Record<string, boolean>>({});
    const [testError, setTestError] = useState("");

    const [pendingDrafts, setPendingDrafts] = useState<Record<string, string>>(
        {},
    );
    const [pendingError, setPendingError] = useState("");
    const [forceConfirm, setForceConfirm] = useState<{
        kind: Exclude<StrongConfirmKind, null>;
        inputs: SettingInput[];
        requestId: string;
    } | null>(null);
    const [forceChecked, setForceChecked] = useState(false);

    const prodScopeKey = `${service.app_id}:${service.approved?.image_id ?? ""}:${JSON.stringify(service.settings ?? [])}`;
    useEffect(() => {
        setProdDrafts({});
        setProdClears({});
        setProdError("");
    }, [prodScopeKey]);

    const testScopeKey = `${service.app_id}:${service.test_slot?.image_id ?? ""}:${JSON.stringify(service.test_settings ?? [])}`;
    useEffect(() => {
        setTestDrafts({});
        setTestClears({});
        setTestError("");
    }, [testScopeKey]);

    const pendingScopeKey = `${service.app_id}:${service.pending?.request_id ?? ""}:${JSON.stringify(service.settings ?? [])}`;
    useEffect(() => {
        setPendingDrafts({});
        setPendingError("");
        setForceConfirm(null);
        setForceChecked(false);
    }, [pendingScopeKey]);

    const status = serviceStatusMeta(service);
    const displayName = serviceDisplayName(service);

    const approvedDefs = service.approved?.deploy?.settings ?? [];
    const prodValidation = validateSettingDefs(approvedDefs);
    const prodInputs = buildSettingInputs(
        approvedDefs,
        service.settings ?? [],
        prodDrafts,
        prodClears,
    );
    const prodMissing = service.approved
        ? missingRequiredSettings(
              service.approved.deploy,
              service.settings ?? [],
              prodDrafts,
              prodClears,
          )
        : [];
    const prodAction = productionSaveActionMeta(service);

    const testDefs = service.test_slot?.deploy?.settings ?? [];
    const testValidation = validateSettingDefs(testDefs);
    const testInputs = buildSettingInputs(
        testDefs,
        service.test_settings ?? [],
        testDrafts,
        testClears,
    );
    const testMissing = service.test_slot
        ? missingRequiredSettings(
              service.test_slot.deploy,
              service.test_settings ?? [],
              testDrafts,
              testClears,
          )
        : [];
    const testAction = service.test_slot
        ? testSaveActionMeta(service.test_slot)
        : null;

    const pendingDefs = service.pending?.deploy?.settings ?? [];
    const pendingValidation = validateSettingDefs(pendingDefs);
    const pendingInputs = buildSettingInputs(
        pendingDefs,
        service.settings ?? [],
        pendingDrafts,
    );
    const hasDirtyChanges =
        prodInputs.length > 0 ||
        testInputs.length > 0 ||
        pendingInputs.length > 0;
    useEffect(() => {
        onDirtyChange?.(hasDirtyChanges);
    }, [hasDirtyChanges, onDirtyChange]);
    useEffect(() => {
        return () => {
            onDirtyChange?.(false);
        };
    }, [onDirtyChange]);
    const pendingMissing = service.pending
        ? missingRequiredSettings(
              service.pending.deploy,
              service.settings ?? [],
              pendingDrafts,
          )
        : [];
    const pendingAiReview: AiReview | undefined = service.pending?.ai_review;
    const pendingAiSummary = service.pending
        ? summarizeAiReview(pendingAiReview)
        : null;
    const pendingBlockCount = service.pending?.block_count ?? 0;
    const testAiReview: AiReview | undefined = service.test_slot?.ai_review;
    const testAiRunning = service.test_slot?.ai_review_running === true;
    const canRunTestAiReview =
        (administrator || service.is_app_admin) &&
        Boolean(onRunAiReview) &&
        Boolean(service.test_slot?.commit_sha) &&
        !(
            service.pending &&
            service.pending.image_id === service.test_slot?.image_id
        );

    async function handleSaveProd() {
        if (!prodInputs.length || !prodValidation.valid) return;
        setProdError("");
        const result = await onSaveSettings(service, prodInputs);
        if (result.ok) {
            setProdDrafts({});
            setProdClears({});
        } else if (result.error) {
            setProdError(result.error);
        }
    }

    async function handleSaveTest() {
        if (!testValidation.valid) return;
        setTestError("");
        const result = await onSaveTestSettings(service, testInputs);
        if (result.ok) {
            setTestDrafts({});
            setTestClears({});
        } else if (result.error) {
            setTestError(result.error);
        }
    }

    async function handleApprovePending(
        inputs: SettingInput[],
        forceApprove: boolean,
    ) {
        setPendingError("");
        const result = await onReview(service, true, inputs, forceApprove);
        if (result.ok) {
            setPendingDrafts({});
        } else if (result.error) {
            setPendingError(result.error);
        }
    }

    return (
        <VStack gap={4} width="100%" data-service-detail={service.app_id}>
            {scopes.length > 1 && (
                <SegmentedControl
                    label="服务管理范围"
                    value={activeScope}
                    onChange={(value) =>
                        onScopeChange(value as ServiceDetailScope)
                    }
                >
                    {scopes.map((item) => (
                        <SegmentedControlItem
                            key={item}
                            value={item}
                            label={serviceScopeLabel(item)}
                        />
                    ))}
                </SegmentedControl>
            )}

            {(status.failed || service.transition === "unavailable") && (
                <Banner
                    data-selectable="true"
                    status="error"
                    container="card"
                    title={status.label}
                    description={status.description}
                />
            )}

            {activeScope === "production" && (
                <VStack gap={4} width="100%" data-service-scope="production">
                    <AppCenterGroup
                        section="runtime"
                        title="运行状态"
                        headerEnd={
                            administrator && (
                                <HStack gap={2} vAlign="center" wrap="wrap">
                                    {service.can_set_enabled && (
                                        <Button
                                            label={status.toggleLabel}
                                            size="sm"
                                            variant="secondary"
                                            isLoading={busy}
                                            isDisabled={busy || status.changing}
                                            onClick={() =>
                                                onToggleEnabled(
                                                    service,
                                                    status.nextEnabled,
                                                )
                                            }
                                        />
                                    )}
                                    {(service.approved ||
                                        service.created ||
                                        service.test_slot) && (
                                        <Button
                                            label="下架"
                                            size="sm"
                                            variant="destructive"
                                            isDisabled={busy || status.changing}
                                            onClick={() =>
                                                onRequestRemove(service)
                                            }
                                        />
                                    )}
                                </HStack>
                            )
                        }
                    >
                        <MetadataList
                            data-selectable="true"
                            label={{ position: "start", width: "7.5rem" }}
                        >
                            {status.description && (
                                <MetadataListItem label="状态说明">
                                    <HStack gap={1.5} vAlign="center">
                                        <StatusDot
                                            variant={status.dotVariant}
                                            isPulsing={status.pulsing}
                                            label={status.label}
                                        />
                                        <Text type="supporting">
                                            {status.description}
                                        </Text>
                                    </HStack>
                                </MetadataListItem>
                            )}
                            <MetadataListItem label="应用标识">
                                <CopyableValue
                                    value={service.app_id}
                                    copyLabel="应用标识"
                                    toastLabel="应用标识"
                                />
                            </MetadataListItem>
                            <MetadataListItem label="运行实例">
                                <Text hasTabularNumbers>
                                    {service.instances.toLocaleString("zh-CN")}{" "}
                                    个
                                </Text>
                            </MetadataListItem>
                            <MetadataListItem label="期望状态">
                                {service.desired ? "已启用" : "已停用"}
                            </MetadataListItem>
                            <MetadataListItem label="启停控制">
                                {service.can_set_enabled
                                    ? "允许管理员启停"
                                    : service.app_id === "app-center"
                                      ? "平台核心受控"
                                      : "当前状态不可切换"}
                            </MetadataListItem>
                        </MetadataList>
                    </AppCenterGroup>

                    {administrator &&
                        service.approved &&
                        approvedDefs.length > 0 && (
                            <AppCenterGroup
                                section="prod-settings"
                                title="运行参数"
                            >
                                <ServiceSettingsForm
                                    defs={approvedDefs}
                                    saved={service.settings ?? []}
                                    drafts={prodDrafts}
                                    clears={prodClears}
                                    disabled={busy || status.changing}
                                    submitError={prodError}
                                    impactText={prodAction.impactText}
                                    submitLabel={prodAction.buttonLabel}
                                    submitBusy={busy}
                                    submitDisabled={
                                        !prodValidation.valid ||
                                        prodInputs.length === 0 ||
                                        prodMissing.length > 0
                                    }
                                    hasChanges={prodInputs.length > 0}
                                    onChangeField={(key, value) => {
                                        setProdError("");
                                        setProdClears((prev) => ({
                                            ...prev,
                                            [key]: false,
                                        }));
                                        setProdDrafts((prev) => ({
                                            ...prev,
                                            [key]: value,
                                        }));
                                    }}
                                    onToggleClear={(key) => {
                                        setProdError("");
                                        setProdClears((prev) => ({
                                            ...prev,
                                            [key]: !prev[key],
                                        }));
                                        setProdDrafts((prev) => {
                                            const next = { ...prev };
                                            delete next[key];
                                            return next;
                                        });
                                    }}
                                    onCancel={() => {
                                        setProdDrafts({});
                                        setProdClears({});
                                        setProdError("");
                                    }}
                                    onSubmit={() => void handleSaveProd()}
                                />
                            </AppCenterGroup>
                        )}

                    {service.approved && (
                        <AppCenterGroup section="approved" title="已批准版本">
                            <MetadataList
                                data-selectable="true"
                                label={{ position: "start", width: "7.5rem" }}
                            >
                                <MetadataListItem label="批准名称">
                                    {service.approved.name || displayName}
                                </MetadataListItem>
                                <MetadataListItem label="镜像地址">
                                    <CopyableValue
                                        value={service.approved.image}
                                        copyLabel="镜像地址"
                                        toastLabel="镜像地址"
                                    />
                                </MetadataListItem>
                                <MetadataListItem label="镜像摘要">
                                    <CopyableValue
                                        value={service.approved.image_id}
                                        copyLabel="镜像摘要"
                                        toastLabel="镜像摘要"
                                    />
                                </MetadataListItem>
                                <DeployInfo deploy={service.approved.deploy} />
                                <PackageInfo client={service.approved.client} />
                            </MetadataList>
                        </AppCenterGroup>
                    )}

                    {service.last && (
                        <AppCenterGroup
                            section="last-review"
                            title="最近审批记录"
                        >
                            <MetadataList
                                data-selectable="true"
                                label={{ position: "start", width: "7.5rem" }}
                            >
                                <MetadataListItem label="审批结果">
                                    <HStack
                                        gap={1.5}
                                        vAlign="center"
                                        wrap="wrap"
                                    >
                                        <Badge
                                            variant={
                                                service.last.accepted
                                                    ? "success"
                                                    : "error"
                                            }
                                            label={
                                                service.last.accepted
                                                    ? "已批准"
                                                    : "已拒绝"
                                            }
                                        />
                                        {service.last.override_risk && (
                                            <Badge
                                                variant="warning"
                                                label="例外强行批准"
                                            />
                                        )}
                                    </HStack>
                                </MetadataListItem>
                                <MetadataListItem label="审批人">
                                    {service.last.reviewer || "—"}
                                </MetadataListItem>
                                <MetadataListItem label="审批镜像">
                                    <CopyableValue
                                        value={service.last.image}
                                        copyLabel="审批镜像"
                                        toastLabel="镜像地址"
                                    />
                                </MetadataListItem>
                                {service.last.image_id && (
                                    <MetadataListItem label="镜像摘要">
                                        <CopyableValue
                                            value={service.last.image_id}
                                            copyLabel="镜像摘要"
                                            toastLabel="镜像摘要"
                                        />
                                    </MetadataListItem>
                                )}
                                <PackageInfo client={service.last.client} />
                            </MetadataList>
                        </AppCenterGroup>
                    )}
                </VStack>
            )}

            {activeScope === "test" && service.test_slot && (
                <VStack gap={4} width="100%" data-service-scope="test">
                    <AppCenterGroup
                        section="test-overview"
                        title="运行概览"
                        headerEnd={
                            (administrator || service.is_app_admin) && (
                                <Button
                                    label="清理测试槽"
                                    variant="destructive"
                                    size="sm"
                                    isDisabled={busy}
                                    onClick={() => onRemoveTest(service)}
                                />
                            )
                        }
                    >
                        <MetadataList
                            data-selectable="true"
                            label={{ position: "start", width: "7.5rem" }}
                        >
                            {service.test_slot.version && (
                                <MetadataListItem label="测试版本">
                                    {formatReleaseVersion(
                                        service.test_slot.version,
                                    ) || service.test_slot.version}
                                </MetadataListItem>
                            )}
                            <MetadataListItem label="测试实例">
                                <Text hasTabularNumbers>
                                    {service.test_slot.instances.toLocaleString(
                                        "zh-CN",
                                    )}{" "}
                                    个
                                </Text>
                            </MetadataListItem>
                            <MetadataListItem label="测试镜像">
                                <CopyableValue
                                    value={service.test_slot.image}
                                    copyLabel="测试镜像"
                                    toastLabel="镜像地址"
                                />
                            </MetadataListItem>
                            {service.test_slot.commit_sha && (
                                <MetadataListItem label="Git 提交">
                                    <CopyableValue
                                        value={service.test_slot.commit_sha}
                                        copyLabel="Git 提交哈希"
                                        toastLabel="Git 提交哈希"
                                    />
                                </MetadataListItem>
                            )}
                            <MetadataListItem label="镜像摘要">
                                <CopyableValue
                                    value={service.test_slot.image_id}
                                    copyLabel="镜像摘要"
                                    toastLabel="镜像摘要"
                                />
                            </MetadataListItem>
                            {service.test_slot.updated_by && (
                                <MetadataListItem label="最近部署人">
                                    {service.test_slot.updated_by}
                                </MetadataListItem>
                            )}
                            {service.test_quota && (
                                <MetadataListItem label="已批测试资源额度">
                                    {`${formatMemoryMiB(service.test_quota.max_memory_mib)} · ${service.test_quota.allow_egress ? "允许出网" : "禁止出网"} · ${service.test_quota.allow_volume ? "允许数据卷" : "无数据卷"}`}
                                </MetadataListItem>
                            )}
                            <DeployInfo deploy={service.test_slot.deploy} />
                            <PackageInfo client={service.test_slot.client} />
                        </MetadataList>
                        {(administrator || service.is_app_admin) && (
                            <>
                                <Divider />
                                <VStack gap={2} width="100%">
                                    {iosPlatform ? (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            iOS 暂不支持直接打开独立测试版，请在
                                            Web 或 macOS
                                            客户端打开测试子域标签页复核。
                                        </Text>
                                    ) : (
                                        <>
                                            <HStack
                                                gap={2}
                                                vAlign="center"
                                                hAlign="between"
                                                wrap="wrap"
                                                width="100%"
                                            >
                                                <ToggleButtonGroup
                                                    label="测试版打开视角"
                                                    value={testRole}
                                                    onChange={(val) =>
                                                        setTestRole(
                                                            val === "user"
                                                                ? "user"
                                                                : "admin",
                                                        )
                                                    }
                                                >
                                                    <ToggleButton
                                                        value="admin"
                                                        label="管理员视角"
                                                        size="sm"
                                                    />
                                                    <ToggleButton
                                                        value="user"
                                                        label="普通用户视角"
                                                        size="sm"
                                                    />
                                                </ToggleButtonGroup>
                                                <Button
                                                    label="打开测试版"
                                                    variant="primary"
                                                    size="sm"
                                                    isLoading={busy}
                                                    isDisabled={
                                                        busy ||
                                                        !service.test_slot
                                                            .enabled ||
                                                        !service.test_slot
                                                            .client
                                                    }
                                                    onClick={() =>
                                                        onOpenTest(
                                                            service,
                                                            testRole ===
                                                                "admin",
                                                        )
                                                    }
                                                />
                                            </HStack>
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                在独立测试子域打开，不影响当前主登录与正式环境数据；连接远端服务时需先转发本地
                                                Web 端口。
                                            </Text>
                                        </>
                                    )}
                                </VStack>
                            </>
                        )}
                    </AppCenterGroup>

                    <AiReviewReportGroup
                        section="test-ai-review"
                        title="测试槽 AI 安全预检"
                        review={testAiReview}
                        running={testAiRunning}
                        mode="test"
                        headerEnd={
                            canRunTestAiReview && (
                                <Button
                                    label={
                                        testAiRunning
                                            ? "审查中…"
                                            : testAiReview?.status === "failed"
                                              ? "重新运行 AI 审查"
                                              : "运行 AI 审查"
                                    }
                                    variant={
                                        testAiReview?.status === "completed"
                                            ? "secondary"
                                            : "primary"
                                    }
                                    size="sm"
                                    isLoading={testAiRunning}
                                    isDisabled={busy || testAiRunning}
                                    onClick={() => onRunAiReview?.(service)}
                                />
                            )
                        }
                    />

                    {service.test_slot.client && (
                        <StoreListingPreview
                            section="test-store-listing"
                            title="上架展示资料与就绪检查"
                            appId={service.app_id}
                            appName={displayName}
                            client={service.test_slot.client}
                            showReadiness
                            wide={wide}
                        />
                    )}

                    {(administrator || service.is_app_admin) &&
                        testDefs.length > 0 &&
                        testAction && (
                            <AppCenterGroup
                                section="test-settings"
                                title="测试槽运行参数"
                            >
                                <ServiceSettingsForm
                                    defs={testDefs}
                                    saved={service.test_settings ?? []}
                                    drafts={testDrafts}
                                    clears={testClears}
                                    disabled={busy}
                                    submitError={testError}
                                    impactText={testAction.impactText}
                                    submitLabel={testAction.buttonLabel}
                                    submitBusy={busy}
                                    submitDisabled={
                                        !testValidation.valid ||
                                        testMissing.length > 0 ||
                                        (testInputs.length === 0 &&
                                            service.test_slot.enabled)
                                    }
                                    hasChanges={testInputs.length > 0}
                                    onChangeField={(key, value) => {
                                        setTestError("");
                                        setTestClears((prev) => ({
                                            ...prev,
                                            [key]: false,
                                        }));
                                        setTestDrafts((prev) => ({
                                            ...prev,
                                            [key]: value,
                                        }));
                                    }}
                                    onToggleClear={(key) => {
                                        setTestError("");
                                        setTestClears((prev) => ({
                                            ...prev,
                                            [key]: !prev[key],
                                        }));
                                        setTestDrafts((prev) => {
                                            const next = { ...prev };
                                            delete next[key];
                                            return next;
                                        });
                                    }}
                                    onCancel={() => {
                                        setTestDrafts({});
                                        setTestClears({});
                                        setTestError("");
                                    }}
                                    onSubmit={() => void handleSaveTest()}
                                />
                            </AppCenterGroup>
                        )}
                </VStack>
            )}

            {activeScope === "pending" && (
                <VStack gap={4} width="100%" data-service-scope="pending">
                    {service.pending_create && (
                        <AppCenterGroup
                            section="pending-create"
                            title="新建应用立项申请"
                            badge={{ variant: "warning", label: "待审批" }}
                            description="批准后将登记该应用并授予申请人该应用的管理权限，不会直接发布正式服务。"
                        >
                            <MetadataList
                                data-selectable="true"
                                label={{ position: "start", width: "7.5rem" }}
                            >
                                <MetadataListItem label="应用名称">
                                    {service.pending_create.name}
                                </MetadataListItem>
                                <MetadataListItem label="申请人">
                                    {service.pending_create
                                        .applicant_username || "—"}
                                </MetadataListItem>
                                {service.pending_create.description && (
                                    <MetadataListItem label="应用简介">
                                        {service.pending_create.description}
                                    </MetadataListItem>
                                )}
                                <MetadataListItem label="申请编号">
                                    <CopyableValue
                                        value={
                                            service.pending_create.request_id
                                        }
                                        copyLabel="申请编号"
                                        toastLabel="申请编号"
                                    />
                                </MetadataListItem>
                            </MetadataList>
                            {administrator && (
                                <>
                                    <Divider />
                                    <HStack gap={2} hAlign="end" width="100%">
                                        <Button
                                            label="拒绝立项"
                                            variant="secondary"
                                            size="sm"
                                            isDisabled={busy}
                                            onClick={() =>
                                                onReviewCreate(service, false)
                                            }
                                        />
                                        <Button
                                            label="批准立项"
                                            variant="primary"
                                            size="sm"
                                            isLoading={busy}
                                            isDisabled={busy}
                                            onClick={() =>
                                                onReviewCreate(service, true)
                                            }
                                        />
                                    </HStack>
                                </>
                            )}
                        </AppCenterGroup>
                    )}

                    {service.pending_test_quota && (
                        <AppCenterGroup
                            section="pending-quota"
                            title="测试槽资源额度申请"
                            badge={{ variant: "warning", label: "待审批" }}
                            description="批准后仅放宽该应用隔离测试槽的资源上限，不影响正式环境配置。"
                        >
                            <MetadataList
                                data-selectable="true"
                                label={{ position: "start", width: "7.5rem" }}
                            >
                                <MetadataListItem label="申请人">
                                    {service.pending_test_quota
                                        .applicant_username || "—"}
                                </MetadataListItem>
                                <MetadataListItem label="申请内存上限">
                                    <Text hasTabularNumbers>
                                        {formatMemoryMiB(
                                            service.pending_test_quota
                                                .max_memory_mib,
                                        )}
                                    </Text>
                                </MetadataListItem>
                                <MetadataListItem label="申请外部网络">
                                    {service.pending_test_quota.allow_egress
                                        ? "允许出网"
                                        : "禁止出网"}
                                </MetadataListItem>
                                <MetadataListItem label="申请数据卷">
                                    {service.pending_test_quota.allow_volume
                                        ? "允许持久化数据卷"
                                        : "无"}
                                </MetadataListItem>
                                {service.test_quota && (
                                    <MetadataListItem label="当前已批准额度">
                                        {`${formatMemoryMiB(service.test_quota.max_memory_mib)} · ${service.test_quota.allow_egress ? "允许出网" : "禁止出网"} · ${service.test_quota.allow_volume ? "允许数据卷" : "无数据卷"}`}
                                    </MetadataListItem>
                                )}
                                <MetadataListItem label="申请编号">
                                    <CopyableValue
                                        value={
                                            service.pending_test_quota
                                                .request_id
                                        }
                                        copyLabel="申请编号"
                                        toastLabel="申请编号"
                                    />
                                </MetadataListItem>
                            </MetadataList>
                            {administrator && (
                                <>
                                    <Divider />
                                    <HStack gap={2} hAlign="end" width="100%">
                                        <Button
                                            label="拒绝资源"
                                            variant="secondary"
                                            size="sm"
                                            isDisabled={busy}
                                            onClick={() =>
                                                onReviewTestQuota(
                                                    service,
                                                    false,
                                                )
                                            }
                                        />
                                        <Button
                                            label="批准资源申请"
                                            variant="primary"
                                            size="sm"
                                            isLoading={busy}
                                            isDisabled={busy}
                                            onClick={() =>
                                                onReviewTestQuota(service, true)
                                            }
                                        />
                                    </HStack>
                                </>
                            )}
                        </AppCenterGroup>
                    )}

                    {service.pending && (
                        <>
                            <AppCenterGroup
                                section="pending-release"
                                title={
                                    service.approved
                                        ? "版本更新待审批"
                                        : "首次上架待审批"
                                }
                                badge={{ variant: "warning", label: "待处理" }}
                                description={
                                    service.approved
                                        ? "批准后将滚动更新正式服务镜像并保留现有正式数据库、数据卷与参数。"
                                        : "批准后将分配正式专属数据库与账号并默认启动正式服务。"
                                }
                            >
                                <MetadataList
                                    data-selectable="true"
                                    label={{
                                        position: "start",
                                        width: "7.5rem",
                                    }}
                                >
                                    <MetadataListItem label="申请名称">
                                        {service.pending.name || "—"}
                                    </MetadataListItem>
                                    {service.pending.request_id && (
                                        <MetadataListItem label="请求编号">
                                            <CopyableValue
                                                value={
                                                    service.pending.request_id
                                                }
                                                copyLabel="请求编号"
                                                toastLabel="请求编号"
                                            />
                                        </MetadataListItem>
                                    )}
                                    <MetadataListItem label="待审镜像">
                                        <CopyableValue
                                            value={service.pending.image}
                                            copyLabel="待审镜像"
                                            toastLabel="镜像地址"
                                        />
                                    </MetadataListItem>
                                    {service.pending.commit_sha && (
                                        <MetadataListItem label="Git 提交">
                                            <CopyableValue
                                                value={
                                                    service.pending.commit_sha
                                                }
                                                copyLabel="Git 提交哈希"
                                                toastLabel="Git 提交哈希"
                                            />
                                        </MetadataListItem>
                                    )}
                                    <MetadataListItem label="镜像摘要">
                                        <CopyableValue
                                            value={service.pending.image_id}
                                            copyLabel="镜像摘要"
                                            toastLabel="镜像摘要"
                                        />
                                    </MetadataListItem>
                                    <DeployInfo
                                        deploy={service.pending.deploy}
                                    />
                                    <PackageInfo
                                        client={service.pending.client}
                                    />
                                </MetadataList>
                            </AppCenterGroup>

                            {service.pending.client && (
                                <StoreListingPreview
                                    section="pending-store-listing"
                                    title="上架展示资料预览"
                                    appId={service.app_id}
                                    appName={
                                        service.pending.name || displayName
                                    }
                                    client={service.pending.client}
                                    wide={wide}
                                />
                            )}

                            {pendingAiSummary && (
                                <AiReviewReportGroup
                                    section="pending-ai-review"
                                    title="AI 辅助审查报告"
                                    review={pendingAiReview}
                                    blockCount={pendingBlockCount}
                                    mode="pending"
                                />
                            )}

                            {service.pending.exception_note && (
                                <AppCenterGroup
                                    section="pending-exception-note"
                                    title="开发者自述例外说明（非平台验证）"
                                    badge={{
                                        variant: "neutral",
                                        label: "开发者自述",
                                    }}
                                >
                                    <Text
                                        type="supporting"
                                        data-selectable="true"
                                    >
                                        {service.pending.exception_note}
                                    </Text>
                                </AppCenterGroup>
                            )}

                            {pendingDefs.length > 0 && (
                                <AppCenterGroup
                                    section="pending-settings"
                                    title="上架运行参数"
                                >
                                    <ServiceSettingsForm
                                        defs={pendingDefs}
                                        saved={service.settings ?? []}
                                        drafts={pendingDrafts}
                                        clears={{}}
                                        disabled={busy}
                                        allowClear={false}
                                        submitError={pendingError}
                                        onChangeField={(key, value) => {
                                            setPendingError("");
                                            setPendingDrafts((prev) => ({
                                                ...prev,
                                                [key]: value,
                                            }));
                                        }}
                                    />
                                </AppCenterGroup>
                            )}

                            {administrator && (
                                <HStack gap={2} hAlign="end" width="100%">
                                    <Button
                                        label="拒绝"
                                        variant="secondary"
                                        size="sm"
                                        isDisabled={busy}
                                        onClick={() =>
                                            void onReview(service, false)
                                        }
                                    />
                                    <Button
                                        label="批准"
                                        variant="primary"
                                        size="sm"
                                        isLoading={busy}
                                        isDisabled={
                                            busy ||
                                            !pendingValidation.valid ||
                                            pendingMissing.length > 0 ||
                                            Boolean(pendingAiSummary?.missing)
                                        }
                                        onClick={() => {
                                            const inputs = buildSettingInputs(
                                                pendingDefs,
                                                service.settings ?? [],
                                                pendingDrafts,
                                                {},
                                            );
                                            if (
                                                pendingAiSummary?.strongConfirmKind
                                            ) {
                                                setForceChecked(false);
                                                setForceConfirm({
                                                    kind: pendingAiSummary.strongConfirmKind,
                                                    inputs,
                                                    requestId:
                                                        service.pending
                                                            ?.request_id ?? "",
                                                });
                                                return;
                                            }
                                            void handleApprovePending(
                                                inputs,
                                                false,
                                            );
                                        }}
                                    />
                                </HStack>
                            )}
                        </>
                    )}
                </VStack>
            )}

            {forceConfirm &&
                service.pending?.request_id === forceConfirm.requestId && (
                    <Dialog
                        isOpen
                        width={460}
                        purpose="form"
                        onOpenChange={(open) => {
                            if (!open && !busy) {
                                setForceConfirm(null);
                                setForceChecked(false);
                            }
                        }}
                    >
                        <Layout
                            header={
                                <DialogHeader
                                    title={
                                        forceConfirm.kind === "block"
                                            ? "确认强行批准高风险版本？"
                                            : "确认在 AI 审查未完成时批准？"
                                    }
                                    hasDivider
                                    onOpenChange={(open) => {
                                        if (!open && !busy) {
                                            setForceConfirm(null);
                                            setForceChecked(false);
                                        }
                                    }}
                                />
                            }
                            content={
                                <LayoutContent>
                                    <VStack gap={3} width="100%">
                                        {forceConfirm.kind === "block" ? (
                                            <>
                                                <Banner
                                                    status="error"
                                                    title="AI 辅助审查发现高风险问题（block）"
                                                    description="批准后该镜像将直接上线至正式槽，且本次例外批准将记入服务端审计日志。"
                                                />
                                                <VStack gap={1} width="100%">
                                                    {(
                                                        pendingAiSummary?.findings ??
                                                        []
                                                    )
                                                        .filter(
                                                            (item) =>
                                                                item.severity ===
                                                                "block",
                                                        )
                                                        .map((item, idx) => (
                                                            <Text
                                                                key={`${item.rule_id}-${idx}`}
                                                                type="supporting"
                                                                data-selectable="true"
                                                            >
                                                                {`· [${item.rule_id}] ${item.title}（${item.file}:${item.line}）`}
                                                            </Text>
                                                        ))}
                                                </VStack>
                                            </>
                                        ) : (
                                            <Banner
                                                status="error"
                                                title="AI 辅助审查未完成（failed）"
                                                description={`失败原因：${pendingAiReview?.error || "未知原因"}。建议先驳回让开发者重跑审查；如确需人工放行，本次例外批准将记入服务端审计日志。`}
                                            />
                                        )}
                                        <CheckboxInput
                                            label={
                                                forceConfirm.kind === "block"
                                                    ? "我已核实上述高风险项并确认例外强行批准"
                                                    : "我确认在 AI 审查未完成的情况下人工放行"
                                            }
                                            value={forceChecked}
                                            isDisabled={busy}
                                            onChange={setForceChecked}
                                        />
                                    </VStack>
                                </LayoutContent>
                            }
                            footer={
                                <LayoutFooter hasDivider>
                                    <HStack hAlign="end" gap={2} width="100%">
                                        <Button
                                            label="取消"
                                            variant="ghost"
                                            isDisabled={busy}
                                            onClick={() => {
                                                setForceConfirm(null);
                                                setForceChecked(false);
                                            }}
                                        />
                                        <Button
                                            label="确认强行批准"
                                            variant="destructive"
                                            isLoading={busy}
                                            isDisabled={busy || !forceChecked}
                                            onClick={() => {
                                                const inputs =
                                                    forceConfirm.inputs;
                                                setForceConfirm(null);
                                                setForceChecked(false);
                                                void handleApprovePending(
                                                    inputs,
                                                    true,
                                                );
                                            }}
                                        />
                                    </HStack>
                                </LayoutFooter>
                            }
                        />
                    </Dialog>
                )}
        </VStack>
    );
}
