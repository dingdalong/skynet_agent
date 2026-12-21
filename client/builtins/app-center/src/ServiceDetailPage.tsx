import { useEffect, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    CheckboxInput,
    Dialog,
    DialogHeader,
    Heading,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    MetadataList,
    MetadataListItem,
    SegmentedControl,
    SegmentedControlItem,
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
} from "@skynet/contracts";
import { ServiceSettingsForm } from "./ServiceSettingsForm";
import {
    availableServiceScopes,
    buildSettingInputs,
    defaultServiceScope,
    formatMemoryMiB,
    formatPackageMeta,
    missingRequiredSettings,
    productionSaveActionMeta,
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

export function ServiceDetailPage({
    service,
    scope,
    onScopeChange,
    administrator,
    iosPlatform,
    busy,
    onToggleEnabled,
    onReview,
    onReviewCreate,
    onReviewTestQuota,
    onOpenTest,
    onRemoveTest,
    onSaveSettings,
    onSaveTestSettings,
    onRequestRemove,
}: {
    service: Service;
    scope: ServiceDetailScope;
    onScopeChange: (scope: ServiceDetailScope) => void;
    administrator: boolean;
    iosPlatform: boolean;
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
    onSaveSettings: (
        service: Service,
        settings: SettingInput[],
    ) => Promise<ActionOutcome>;
    onSaveTestSettings: (
        service: Service,
        settings: SettingInput[],
    ) => Promise<ActionOutcome>;
    onRequestRemove: (service: Service) => void;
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
    const reviewedAtLabel =
        pendingAiReview?.reviewed_at && pendingAiReview.reviewed_at > 0
            ? new Date(pendingAiReview.reviewed_at * 1000).toLocaleString(
                  "zh-CN",
              )
            : "";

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
                    <Card padding={4} width="100%">
                        <VStack gap={3} width="100%">
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                gap={2}
                                wrap="wrap"
                            >
                                <HStack gap={2} vAlign="center">
                                    <Heading level={2}>正式服务</Heading>
                                    <Badge
                                        variant={status.badgeVariant}
                                        label={status.label}
                                    />
                                </HStack>
                                {administrator && (
                                    <HStack gap={2} vAlign="center" wrap="wrap">
                                        {service.can_set_enabled && (
                                            <Button
                                                label={status.toggleLabel}
                                                size="sm"
                                                variant="secondary"
                                                isLoading={busy}
                                                isDisabled={
                                                    busy || status.changing
                                                }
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
                                                isDisabled={
                                                    busy || status.changing
                                                }
                                                onClick={() =>
                                                    onRequestRemove(service)
                                                }
                                            />
                                        )}
                                    </HStack>
                                )}
                            </HStack>
                            <MetadataList
                                title="运行状态"
                                data-selectable="true"
                            >
                                <MetadataListItem label="服务状态">
                                    <HStack gap={1.5} vAlign="center">
                                        <StatusDot
                                            variant={status.dotVariant}
                                            isPulsing={status.pulsing}
                                            label={status.label}
                                        />
                                        <Text type="supporting">
                                            {[status.label, status.description]
                                                .filter(Boolean)
                                                .join(" · ")}
                                        </Text>
                                    </HStack>
                                </MetadataListItem>
                                <MetadataListItem label="应用标识">
                                    <CopyableValue
                                        value={service.app_id}
                                        copyLabel="应用标识"
                                        toastLabel="应用标识"
                                    />
                                </MetadataListItem>
                                <MetadataListItem label="运行实例">
                                    <Text hasTabularNumbers>
                                        {service.instances.toLocaleString(
                                            "zh-CN",
                                        )}{" "}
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
                        </VStack>
                    </Card>

                    {administrator &&
                        service.approved &&
                        approvedDefs.length > 0 && (
                            <Card padding={4} width="100%">
                                <VStack gap={3} width="100%">
                                    <Heading level={2}>运行参数</Heading>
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
                                        hasChanges={
                                            Object.keys(prodDrafts).length >
                                                0 ||
                                            Object.values(prodClears).some(
                                                Boolean,
                                            )
                                        }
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
                                </VStack>
                            </Card>
                        )}

                    {service.approved && (
                        <Card padding={4} width="100%">
                            <MetadataList
                                title="已批准版本"
                                data-selectable="true"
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
                        </Card>
                    )}

                    {service.last && (
                        <Card padding={4} width="100%">
                            <MetadataList
                                title="最近审批记录"
                                data-selectable="true"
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
                        </Card>
                    )}
                </VStack>
            )}

            {activeScope === "test" && service.test_slot && (
                <VStack gap={4} width="100%" data-service-scope="test">
                    <Card padding={4} width="100%">
                        <VStack gap={3} width="100%">
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                gap={2}
                                wrap="wrap"
                            >
                                <HStack gap={2} vAlign="center">
                                    <Heading level={2}>隔离测试槽</Heading>
                                    <Badge
                                        variant={
                                            service.test_slot.enabled
                                                ? "success"
                                                : "warning"
                                        }
                                        label={
                                            service.test_slot.enabled
                                                ? "运行中"
                                                : "启动中/未就绪"
                                        }
                                    />
                                </HStack>
                                {(administrator || service.is_app_admin) && (
                                    <Button
                                        label="清理测试槽"
                                        variant="destructive"
                                        size="sm"
                                        isDisabled={busy}
                                        onClick={() => onRemoveTest(service)}
                                    />
                                )}
                            </HStack>
                            <MetadataList data-selectable="true">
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
                                <PackageInfo
                                    client={service.test_slot.client}
                                />
                            </MetadataList>
                            {(administrator || service.is_app_admin) && (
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
                            )}
                        </VStack>
                    </Card>

                    {(administrator || service.is_app_admin) &&
                        testDefs.length > 0 &&
                        testAction && (
                            <Card padding={4} width="100%">
                                <VStack gap={3} width="100%">
                                    <Heading level={2}>测试槽运行参数</Heading>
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
                                        hasChanges={
                                            Object.keys(testDrafts).length >
                                                0 ||
                                            Object.values(testClears).some(
                                                Boolean,
                                            )
                                        }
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
                                </VStack>
                            </Card>
                        )}
                </VStack>
            )}

            {activeScope === "pending" && (
                <VStack gap={4} width="100%" data-service-scope="pending">
                    {service.pending_create && (
                        <Card padding={4} width="100%">
                            <VStack gap={3} width="100%">
                                <HStack
                                    hAlign="between"
                                    vAlign="center"
                                    gap={2}
                                    wrap="wrap"
                                >
                                    <Heading level={2}>
                                        新建应用立项申请
                                    </Heading>
                                    <Badge variant="warning" label="待审批" />
                                </HStack>
                                <Text type="supporting" color="secondary">
                                    批准后将登记该应用并授予申请人该应用的管理权限，不会直接发布正式服务。
                                </Text>
                                <MetadataList data-selectable="true">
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
                                                service.pending_create
                                                    .request_id
                                            }
                                            copyLabel="申请编号"
                                            toastLabel="申请编号"
                                        />
                                    </MetadataListItem>
                                </MetadataList>
                                {administrator && (
                                    <HStack gap={2} hAlign="end">
                                        <Button
                                            label="拒绝立项"
                                            variant="secondary"
                                            isDisabled={busy}
                                            onClick={() =>
                                                onReviewCreate(service, false)
                                            }
                                        />
                                        <Button
                                            label="批准立项"
                                            variant="primary"
                                            isLoading={busy}
                                            isDisabled={busy}
                                            onClick={() =>
                                                onReviewCreate(service, true)
                                            }
                                        />
                                    </HStack>
                                )}
                            </VStack>
                        </Card>
                    )}

                    {service.pending_test_quota && (
                        <Card padding={4} width="100%">
                            <VStack gap={3} width="100%">
                                <HStack
                                    hAlign="between"
                                    vAlign="center"
                                    gap={2}
                                    wrap="wrap"
                                >
                                    <Heading level={2}>
                                        测试槽资源额度申请
                                    </Heading>
                                    <Badge variant="warning" label="待审批" />
                                </HStack>
                                <Text type="supporting" color="secondary">
                                    批准后仅放宽该应用隔离测试槽的资源上限，不影响正式环境配置。
                                </Text>
                                <MetadataList data-selectable="true">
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
                                    <HStack gap={2} hAlign="end">
                                        <Button
                                            label="拒绝资源"
                                            variant="secondary"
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
                                            isLoading={busy}
                                            isDisabled={busy}
                                            onClick={() =>
                                                onReviewTestQuota(service, true)
                                            }
                                        />
                                    </HStack>
                                )}
                            </VStack>
                        </Card>
                    )}

                    {service.pending && (
                        <Card padding={4} width="100%">
                            <VStack gap={3} width="100%">
                                <HStack
                                    hAlign="between"
                                    vAlign="center"
                                    gap={2}
                                    wrap="wrap"
                                >
                                    <Heading level={2}>
                                        {service.approved
                                            ? "版本更新待审批"
                                            : "首次上架待审批"}
                                    </Heading>
                                    <Badge variant="warning" label="待处理" />
                                </HStack>
                                <Text type="supporting" color="secondary">
                                    {service.approved
                                        ? "批准后将滚动更新正式服务镜像并保留现有正式数据库、数据卷与参数。"
                                        : "批准后将分配正式专属数据库与账号并默认启动正式服务。"}
                                </Text>
                                <MetadataList data-selectable="true">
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

                                {pendingAiSummary && (
                                    <Card
                                        variant="muted"
                                        padding={3}
                                        elevation="none"
                                    >
                                        <VStack gap={2} width="100%">
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                            >
                                                <Heading level={3}>
                                                    AI 辅助审查报告
                                                </Heading>
                                                <Badge
                                                    variant={
                                                        pendingAiSummary.badgeVariant
                                                    }
                                                    label={
                                                        pendingAiSummary.label
                                                    }
                                                />
                                            </HStack>
                                            {pendingBlockCount > 0 && (
                                                <Banner
                                                    status="warning"
                                                    container="card"
                                                    title={`自上次批准以来累计已有 ${pendingBlockCount} 次镜像被 AI 判为高风险（含当前版本）`}
                                                />
                                            )}
                                            {pendingAiSummary.missing ? (
                                                <Banner
                                                    status="error"
                                                    container="card"
                                                    title="缺少 AI 辅助审查报告"
                                                    description="服务端要求必须完成上架前 AI 辅助审查方可批准；请先驳回并让开发者重新审查提交。"
                                                />
                                            ) : pendingAiReview?.status ===
                                              "failed" ? (
                                                <Banner
                                                    status="error"
                                                    container="card"
                                                    title="AI 审查未完成"
                                                    description={
                                                        pendingAiReview.error ||
                                                        "审查未能正常完成，建议先驳回让开发者重跑审查。"
                                                    }
                                                />
                                            ) : (
                                                <>
                                                    {(pendingAiReview?.reviewer_model ||
                                                        reviewedAtLabel) && (
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                        >
                                                            {[
                                                                pendingAiReview?.reviewer_model
                                                                    ? `模型：${pendingAiReview.reviewer_model}`
                                                                    : "",
                                                                reviewedAtLabel
                                                                    ? `时间：${reviewedAtLabel}`
                                                                    : "",
                                                            ]
                                                                .filter(Boolean)
                                                                .join(" · ")}
                                                        </Text>
                                                    )}
                                                    {pendingAiReview?.summary && (
                                                        <Text
                                                            type="supporting"
                                                            data-selectable="true"
                                                        >
                                                            {
                                                                pendingAiReview.summary
                                                            }
                                                        </Text>
                                                    )}
                                                    {pendingAiSummary.findings
                                                        .length > 0 && (
                                                        <VStack
                                                            gap={2}
                                                            width="100%"
                                                        >
                                                            {pendingAiSummary.findings.map(
                                                                (
                                                                    finding,
                                                                    idx,
                                                                ) => (
                                                                    <Card
                                                                        key={`${finding.rule_id}-${finding.file}-${finding.line}-${idx}`}
                                                                        padding={
                                                                            2
                                                                        }
                                                                        elevation="none"
                                                                    >
                                                                        <VStack
                                                                            gap={
                                                                                1
                                                                            }
                                                                            width="100%"
                                                                        >
                                                                            <HStack
                                                                                gap={
                                                                                    1.5
                                                                                }
                                                                                vAlign="center"
                                                                                wrap="wrap"
                                                                            >
                                                                                <Badge
                                                                                    variant={
                                                                                        finding.severity ===
                                                                                        "block"
                                                                                            ? "error"
                                                                                            : "warning"
                                                                                    }
                                                                                    label={
                                                                                        finding.severity ===
                                                                                        "block"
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
                                                                                {
                                                                                    finding.title
                                                                                }
                                                                            </Text>
                                                                            <Text
                                                                                type="supporting"
                                                                                color="secondary"
                                                                                data-selectable="true"
                                                                            >
                                                                                {
                                                                                    finding.detail
                                                                                }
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
                                                                    </Card>
                                                                ),
                                                            )}
                                                        </VStack>
                                                    )}
                                                </>
                                            )}
                                            {(pendingAiReview?.skipped_file_count ??
                                                0) > 0 && (
                                                <VStack gap={1} width="100%">
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        {`未审查文件（共 ${pendingAiReview?.skipped_file_count} 个${
                                                            (pendingAiReview
                                                                ?.skipped_files
                                                                ?.length ?? 0) >
                                                            0
                                                                ? "，以下为样例"
                                                                : ""
                                                        }）：`}
                                                    </Text>
                                                    {(
                                                        pendingAiReview?.skipped_files ??
                                                        []
                                                    ).map((path) => (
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
                                            )}
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                审查盲区说明：客户端打包产物（client/ui/
                                                与 client/runtime.js）不纳入本期
                                                AI
                                                审查，依赖各端已有的运行时隔离、CSP、宿主权限校验和管理员权限清单复核；不同端的隔离强度存在差异，客户端业务行为仍属于审查盲区。
                                            </Text>
                                        </VStack>
                                    </Card>
                                )}

                                {service.pending.exception_note && (
                                    <Card
                                        variant="muted"
                                        padding={3}
                                        elevation="none"
                                    >
                                        <VStack gap={1.5} width="100%">
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                            >
                                                <Heading level={3}>
                                                    开发者自述例外说明（非平台验证）
                                                </Heading>
                                                <Badge
                                                    variant="neutral"
                                                    label="开发者自述"
                                                />
                                            </HStack>
                                            <Text
                                                type="supporting"
                                                data-selectable="true"
                                            >
                                                {service.pending.exception_note}
                                            </Text>
                                        </VStack>
                                    </Card>
                                )}

                                {pendingDefs.length > 0 && (
                                    <VStack gap={3} width="100%">
                                        <Heading level={3}>
                                            上架运行参数
                                        </Heading>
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
                                    </VStack>
                                )}

                                {administrator && (
                                    <HStack gap={2} hAlign="end">
                                        <Button
                                            label="拒绝"
                                            variant="secondary"
                                            isDisabled={busy}
                                            onClick={() =>
                                                void onReview(service, false)
                                            }
                                        />
                                        <Button
                                            label="批准"
                                            variant="primary"
                                            isLoading={busy}
                                            isDisabled={
                                                busy ||
                                                !pendingValidation.valid ||
                                                pendingMissing.length > 0 ||
                                                Boolean(
                                                    pendingAiSummary?.missing,
                                                )
                                            }
                                            onClick={() => {
                                                const inputs =
                                                    buildSettingInputs(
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
                                                                ?.request_id ??
                                                            "",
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
                            </VStack>
                        </Card>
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
