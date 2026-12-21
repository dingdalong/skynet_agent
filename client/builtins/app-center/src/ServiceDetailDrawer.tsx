import {
    formatPackageSize,
    formatReleaseVersion,
    permissionLabel,
} from "@skynet/contracts";
import { useEffect, useState } from "react";
import {
    Badge,
    Banner,
    Button,
    Card,
    CheckboxInput,
    Dialog,
    DialogHeader,
    Drawer,
    DrawerHeader,
    Heading,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    MetadataList,
    MetadataListItem,
    StatusDot,
    Text,
    TextInput,
    ToggleButton,
    ToggleButtonGroup,
    VStack,
    useToast,
} from "@astryxdesign/core";
import { useClipboard } from "@astryxdesign/core/hooks";
import { CheckIcon, ClipboardDocumentIcon } from "@heroicons/react/24/outline";
import { AppArtwork } from "./AppCenterViews";
import {
    coverForApp,
    formatMemoryMiB,
    formatPackageMeta,
    missingRequiredSettings,
    serviceDisplayName,
    serviceStatusMeta,
    summarizeAiReview,
    type AiReview,
    type ClientPackage,
    type DeploySummary,
    type Service,
    type SettingDef,
    type SettingInput,
    type SettingValue,
    type StrongConfirmKind,
} from "./presentation";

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
    if (!client)
        return <MetadataListItem label="客户端包">仅服务端</MetadataListItem>;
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

function SettingField({
    def,
    saved,
    draft,
    cleared,
    disabled,
    onChange,
    onToggleClear,
}: {
    def: SettingDef;
    saved?: SettingValue;
    draft?: string;
    cleared?: boolean;
    disabled: boolean;
    onChange: (value: string) => void;
    onToggleClear?: () => void;
}) {
    const label = def.title ? `${def.title}（${def.key}）` : def.key;
    const isSecret = Boolean(def.secret);
    const hasSaved = Boolean(saved?.configured);
    const value =
        draft !== undefined
            ? draft
            : !isSecret && hasSaved && !cleared
              ? (saved?.value ?? "")
              : "";
    const placeholder = isSecret
        ? hasSaved && !cleared
            ? "已配置，留空保持不变"
            : "请输入机密参数值"
        : def.default_value
          ? `默认值：${def.default_value}`
          : "请输入参数值";
    const description = isSecret
        ? cleared
            ? "保存后将清除已存储的机密值。"
            : hasSaved
              ? "已保存机密值，输入新值可覆盖；不会回显明文。"
              : "机密参数，保存后不再回显明文。"
        : cleared
          ? def.default_value
              ? `保存后将恢复默认值 ${def.default_value}。`
              : "保存后将清除已配置值。"
          : def.default_value
            ? `未配置时使用默认值 ${def.default_value}。`
            : undefined;
    const canClear =
        Boolean(onToggleClear) &&
        hasSaved &&
        (!def.required || Boolean(def.default_value));

    return (
        <VStack gap={1.5} width="100%">
            <TextInput
                label={label}
                type={isSecret ? "password" : "text"}
                autoComplete={isSecret ? "new-password" : "off"}
                autoCapitalize="none"
                hasAutoCorrect={false}
                hasSpellCheck={false}
                isRequired={Boolean(def.required)}
                isDisabled={disabled}
                placeholder={placeholder}
                description={description}
                value={value}
                onChange={onChange}
            />
            {canClear && (
                <HStack hAlign="end" width="100%">
                    <Button
                        size="sm"
                        variant="ghost"
                        label={
                            cleared
                                ? "取消清除"
                                : isSecret
                                  ? "清除密钥"
                                  : "恢复默认"
                        }
                        isDisabled={disabled}
                        onClick={onToggleClear}
                    />
                </HStack>
            )}
        </VStack>
    );
}

function buildSettingInputs(
    defs: SettingDef[],
    drafts: Record<string, string>,
    clears: Record<string, boolean>,
): SettingInput[] {
    const inputs: SettingInput[] = [];
    for (const def of defs) {
        if (clears[def.key]) {
            inputs.push({ key: def.key, clear: true });
            continue;
        }
        if (!Object.hasOwn(drafts, def.key)) continue;
        const raw = drafts[def.key];
        if (def.secret) {
            if (raw !== "") inputs.push({ key: def.key, value: raw });
        } else {
            inputs.push({ key: def.key, value: raw });
        }
    }
    return inputs;
}

export function ServiceDetailDrawer({
    service,
    administrator,
    iosPlatform,
    busy,
    onClose,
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
    service: Service | null;
    administrator: boolean;
    iosPlatform: boolean;
    busy: boolean;
    onClose: () => void;
    onToggleEnabled: (service: Service, enable: boolean) => void;
    onReview: (
        service: Service,
        approve: boolean,
        settings?: SettingInput[],
        forceApprove?: boolean,
    ) => void;
    onReviewCreate: (service: Service, approve: boolean) => void;
    onReviewTestQuota: (service: Service, approve: boolean) => void;
    onOpenTest: (service: Service, asAdmin: boolean) => void;
    onRemoveTest: (service: Service) => void;
    onSaveSettings: (service: Service, settings: SettingInput[]) => void;
    onSaveTestSettings: (service: Service, settings: SettingInput[]) => void;
    onRequestRemove: (service: Service) => void;
}) {
    const [cached, setCached] = useState<Service | null>(service);
    const [testRole, setTestRole] = useState<"admin" | "user">("admin");
    useEffect(() => {
        if (service) setCached(service);
    }, [service]);

    const active = service ?? cached;
    useEffect(() => {
        setTestRole("admin");
    }, [active?.app_id]);
    const [reviewDrafts, setReviewDrafts] = useState<Record<string, string>>(
        {},
    );
    const [editDrafts, setEditDrafts] = useState<Record<string, string>>({});
    const [editClears, setEditClears] = useState<Record<string, boolean>>({});
    const [testDrafts, setTestDrafts] = useState<Record<string, string>>({});
    const [testClears, setTestClears] = useState<Record<string, boolean>>({});
    const [forceConfirm, setForceConfirm] = useState<{
        kind: Exclude<StrongConfirmKind, null>;
        inputs: SettingInput[];
    } | null>(null);
    const [forceChecked, setForceChecked] = useState(false);

    const pendingKey = `${active?.app_id ?? ""}:${active?.pending?.request_id ?? ""}`;
    useEffect(() => {
        setReviewDrafts({});
        setForceConfirm(null);
        setForceChecked(false);
    }, [pendingKey]);

    const settingsKey = `${active?.app_id ?? ""}:${JSON.stringify(active?.settings ?? [])}`;
    useEffect(() => {
        setEditDrafts({});
        setEditClears({});
    }, [settingsKey]);

    const testSettingsKey = `${active?.app_id ?? ""}:${active?.test_slot?.image_id ?? ""}:${JSON.stringify(active?.test_settings ?? [])}`;
    useEffect(() => {
        setTestDrafts({});
        setTestClears({});
    }, [testSettingsKey]);

    const status = active ? serviceStatusMeta(active) : null;
    const pendingAiReview: AiReview | undefined = active?.pending?.ai_review;
    const pendingAiSummary = active?.pending
        ? summarizeAiReview(pendingAiReview)
        : null;
    const pendingBlockCount = active?.pending?.block_count ?? 0;
    const reviewedAtLabel =
        pendingAiReview?.reviewed_at && pendingAiReview.reviewed_at > 0
            ? new Date(pendingAiReview.reviewed_at * 1000).toLocaleString(
                  "zh-CN",
              )
            : "";
    const displayName = active ? serviceDisplayName(active) : "服务详情";
    const cover = active ? coverForApp(active.app_id) : undefined;
    const savedByKey = new Map(
        (active?.settings ?? []).map((item) => [item.key, item]),
    );
    const testSavedByKey = new Map(
        (active?.test_settings ?? []).map((item) => [item.key, item]),
    );
    const pendingDefs = active?.pending?.deploy?.settings ?? [];
    const pendingMissing = active?.pending
        ? missingRequiredSettings(
              active.pending.deploy,
              active.settings,
              reviewDrafts,
          )
        : [];
    const approvedDefs = active?.approved?.deploy?.settings ?? [];
    const editMissing = active?.approved
        ? missingRequiredSettings(
              active.approved.deploy,
              active.settings,
              editDrafts,
              editClears,
          )
        : [];
    const editInputs = buildSettingInputs(approvedDefs, editDrafts, editClears);
    const testDefs = active?.test_slot?.deploy?.settings ?? [];
    const testMissing = active?.test_slot
        ? missingRequiredSettings(
              active.test_slot.deploy,
              active.test_settings,
              testDrafts,
              testClears,
          )
        : [];
    const testInputs = buildSettingInputs(testDefs, testDrafts, testClears);

    return (
        <Drawer
            isOpen={Boolean(service)}
            onOpenChange={(open) => {
                if (!open) onClose();
            }}
            side="end"
            width={460}
            label={`${displayName} 服务详情`}
        >
            {active && status && (
                <Layout
                    height="fill"
                    header={
                        <DrawerHeader
                            title={displayName}
                            subtitle={active.app_id}
                            endContent={
                                <Badge
                                    variant={status.badgeVariant}
                                    label={status.label}
                                />
                            }
                            hasDivider
                            onOpenChange={(open) => {
                                if (!open) onClose();
                            }}
                        />
                    }
                    content={
                        <LayoutContent
                            isScrollable
                            style={{ overscrollBehavior: "contain" }}
                        >
                            <VStack gap={5}>
                                {cover && (
                                    <Card padding={0} elevation="none">
                                        <AppArtwork cover={cover} />
                                    </Card>
                                )}

                                {(status.failed ||
                                    active.transition === "unavailable") && (
                                    <Banner
                                        data-selectable="true"
                                        status="error"
                                        container="card"
                                        title={status.label}
                                        description={status.description}
                                    />
                                )}

                                {active.pending_create && (
                                    <Card variant="muted" padding={4}>
                                        <VStack gap={3}>
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                            >
                                                <Heading level={3}>
                                                    新建应用立项申请
                                                </Heading>
                                                <Badge
                                                    variant="warning"
                                                    label="待审批"
                                                />
                                            </HStack>
                                            <MetadataList data-selectable="true">
                                                <MetadataListItem label="应用名称">
                                                    {active.pending_create.name}
                                                </MetadataListItem>
                                                <MetadataListItem label="申请人">
                                                    {active.pending_create
                                                        .applicant_username ||
                                                        "—"}
                                                </MetadataListItem>
                                                {active.pending_create
                                                    .description && (
                                                    <MetadataListItem label="应用简介">
                                                        {
                                                            active
                                                                .pending_create
                                                                .description
                                                        }
                                                    </MetadataListItem>
                                                )}
                                                <MetadataListItem label="申请编号">
                                                    <CopyableValue
                                                        value={
                                                            active
                                                                .pending_create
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
                                                            onReviewCreate(
                                                                active,
                                                                false,
                                                            )
                                                        }
                                                    />
                                                    <Button
                                                        label="批准立项"
                                                        variant="primary"
                                                        isLoading={busy}
                                                        isDisabled={busy}
                                                        onClick={() =>
                                                            onReviewCreate(
                                                                active,
                                                                true,
                                                            )
                                                        }
                                                    />
                                                </HStack>
                                            )}
                                        </VStack>
                                    </Card>
                                )}

                                {active.pending_test_quota && (
                                    <Card variant="muted" padding={4}>
                                        <VStack gap={3}>
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                            >
                                                <Heading level={3}>
                                                    测试槽资源额度申请
                                                </Heading>
                                                <Badge
                                                    variant="warning"
                                                    label="待审批"
                                                />
                                            </HStack>
                                            <MetadataList data-selectable="true">
                                                <MetadataListItem label="申请人">
                                                    {active.pending_test_quota
                                                        .applicant_username ||
                                                        "—"}
                                                </MetadataListItem>
                                                <MetadataListItem label="申请内存上限">
                                                    <Text hasTabularNumbers>
                                                        {formatMemoryMiB(
                                                            active
                                                                .pending_test_quota
                                                                .max_memory_mib,
                                                        )}
                                                    </Text>
                                                </MetadataListItem>
                                                <MetadataListItem label="申请外部网络">
                                                    {active.pending_test_quota
                                                        .allow_egress
                                                        ? "允许出网"
                                                        : "禁止出网"}
                                                </MetadataListItem>
                                                <MetadataListItem label="申请数据卷">
                                                    {active.pending_test_quota
                                                        .allow_volume
                                                        ? "允许持久化数据卷"
                                                        : "无"}
                                                </MetadataListItem>
                                                {active.test_quota && (
                                                    <MetadataListItem label="当前已批准额度">
                                                        {`${formatMemoryMiB(active.test_quota.max_memory_mib)} · ${active.test_quota.allow_egress ? "允许出网" : "禁止出网"} · ${active.test_quota.allow_volume ? "允许数据卷" : "无数据卷"}`}
                                                    </MetadataListItem>
                                                )}
                                                <MetadataListItem label="申请编号">
                                                    <CopyableValue
                                                        value={
                                                            active
                                                                .pending_test_quota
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
                                                                active,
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
                                                            onReviewTestQuota(
                                                                active,
                                                                true,
                                                            )
                                                        }
                                                    />
                                                </HStack>
                                            )}
                                        </VStack>
                                    </Card>
                                )}

                                {active.test_slot && (
                                    <Card variant="muted" padding={4}>
                                        <VStack gap={3} width="100%">
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                            >
                                                <Heading level={3}>
                                                    隔离测试槽
                                                </Heading>
                                                <Badge
                                                    variant={
                                                        active.test_slot.enabled
                                                            ? "success"
                                                            : "warning"
                                                    }
                                                    label={
                                                        active.test_slot.enabled
                                                            ? "运行中"
                                                            : "启动中/未就绪"
                                                    }
                                                />
                                            </HStack>
                                            <MetadataList data-selectable="true">
                                                {active.test_slot.version && (
                                                    <MetadataListItem label="测试版本">
                                                        {formatReleaseVersion(
                                                            active.test_slot
                                                                .version,
                                                        ) ||
                                                            active.test_slot
                                                                .version}
                                                    </MetadataListItem>
                                                )}
                                                <MetadataListItem label="测试实例">
                                                    <Text hasTabularNumbers>
                                                        {active.test_slot.instances.toLocaleString(
                                                            "zh-CN",
                                                        )}{" "}
                                                        个
                                                    </Text>
                                                </MetadataListItem>
                                                <MetadataListItem label="测试镜像">
                                                    <CopyableValue
                                                        value={
                                                            active.test_slot
                                                                .image
                                                        }
                                                        copyLabel="测试镜像"
                                                        toastLabel="镜像地址"
                                                    />
                                                </MetadataListItem>
                                                <MetadataListItem label="镜像摘要">
                                                    <CopyableValue
                                                        value={
                                                            active.test_slot
                                                                .image_id
                                                        }
                                                        copyLabel="镜像摘要"
                                                        toastLabel="镜像摘要"
                                                    />
                                                </MetadataListItem>
                                                {active.test_slot
                                                    .updated_by && (
                                                    <MetadataListItem label="最近部署人">
                                                        {
                                                            active.test_slot
                                                                .updated_by
                                                        }
                                                    </MetadataListItem>
                                                )}
                                                {active.test_quota && (
                                                    <MetadataListItem label="已批测试资源额度">
                                                        {`${formatMemoryMiB(active.test_quota.max_memory_mib)} · ${active.test_quota.allow_egress ? "允许出网" : "禁止出网"} · ${active.test_quota.allow_volume ? "允许数据卷" : "无数据卷"}`}
                                                    </MetadataListItem>
                                                )}
                                                <DeployInfo
                                                    deploy={
                                                        active.test_slot.deploy
                                                    }
                                                />
                                                <PackageInfo
                                                    client={
                                                        active.test_slot.client
                                                    }
                                                />
                                            </MetadataList>
                                            {(administrator ||
                                                active.is_app_admin) &&
                                                testDefs.length > 0 && (
                                                    <VStack
                                                        gap={3}
                                                        width="100%"
                                                    >
                                                        <Heading level={4}>
                                                            测试槽运行参数
                                                        </Heading>
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                        >
                                                            仅用于隔离测试槽，与正式版运行参数完全隔离；清理测试槽或下架时一并清空。保存后自动启动或重启测试槽。
                                                        </Text>
                                                        {testDefs.map((def) => (
                                                            <SettingField
                                                                key={def.key}
                                                                def={def}
                                                                saved={testSavedByKey.get(
                                                                    def.key,
                                                                )}
                                                                draft={
                                                                    testDrafts[
                                                                        def.key
                                                                    ]
                                                                }
                                                                cleared={
                                                                    testClears[
                                                                        def.key
                                                                    ]
                                                                }
                                                                disabled={busy}
                                                                onChange={(
                                                                    value,
                                                                ) => {
                                                                    setTestClears(
                                                                        (
                                                                            prev,
                                                                        ) => ({
                                                                            ...prev,
                                                                            [def.key]: false,
                                                                        }),
                                                                    );
                                                                    setTestDrafts(
                                                                        (
                                                                            prev,
                                                                        ) => ({
                                                                            ...prev,
                                                                            [def.key]:
                                                                                value,
                                                                        }),
                                                                    );
                                                                }}
                                                                onToggleClear={() => {
                                                                    setTestClears(
                                                                        (
                                                                            prev,
                                                                        ) => ({
                                                                            ...prev,
                                                                            [def.key]:
                                                                                !prev[
                                                                                    def
                                                                                        .key
                                                                                ],
                                                                        }),
                                                                    );
                                                                    setTestDrafts(
                                                                        (
                                                                            prev,
                                                                        ) => {
                                                                            const next =
                                                                                {
                                                                                    ...prev,
                                                                                };
                                                                            delete next[
                                                                                def
                                                                                    .key
                                                                            ];
                                                                            return next;
                                                                        },
                                                                    );
                                                                }}
                                                            />
                                                        ))}
                                                        {testMissing.length >
                                                            0 && (
                                                            <Banner
                                                                status="warning"
                                                                container="card"
                                                                title="请先填齐测试槽必填参数"
                                                                description={`缺少必填项：${testMissing.map((item) => item.title || item.key).join("、")}`}
                                                            />
                                                        )}
                                                        <HStack
                                                            hAlign="end"
                                                            width="100%"
                                                        >
                                                            <Button
                                                                label="保存测试参数"
                                                                variant="primary"
                                                                size="sm"
                                                                isLoading={busy}
                                                                isDisabled={
                                                                    busy ||
                                                                    testMissing.length >
                                                                        0 ||
                                                                    (testInputs.length ===
                                                                        0 &&
                                                                        active
                                                                            .test_slot
                                                                            .enabled)
                                                                }
                                                                onClick={() =>
                                                                    onSaveTestSettings(
                                                                        active,
                                                                        testInputs,
                                                                    )
                                                                }
                                                            />
                                                        </HStack>
                                                    </VStack>
                                                )}
                                            {(administrator ||
                                                active.is_app_admin) && (
                                                <VStack gap={2} width="100%">
                                                    {iosPlatform ? (
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                        >
                                                            iOS
                                                            暂不支持直接打开独立测试版，请在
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
                                                                    value={
                                                                        testRole
                                                                    }
                                                                    onChange={(
                                                                        val,
                                                                    ) =>
                                                                        setTestRole(
                                                                            val ===
                                                                                "user"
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
                                                                    isLoading={
                                                                        busy
                                                                    }
                                                                    isDisabled={
                                                                        busy ||
                                                                        !active
                                                                            .test_slot
                                                                            .enabled ||
                                                                        !active
                                                                            .test_slot
                                                                            .client
                                                                    }
                                                                    onClick={() =>
                                                                        onOpenTest(
                                                                            active,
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
                                                                现签一次性测试票据并在独立测试子域打开，不顶掉当前主登录。连接远端服务时需先转发本地
                                                                Web 端口。
                                                            </Text>
                                                        </>
                                                    )}
                                                    <HStack
                                                        hAlign="end"
                                                        width="100%"
                                                    >
                                                        <Button
                                                            label="清理测试槽"
                                                            variant="destructive"
                                                            size="sm"
                                                            isDisabled={busy}
                                                            onClick={() =>
                                                                onRemoveTest(
                                                                    active,
                                                                )
                                                            }
                                                        />
                                                    </HStack>
                                                </VStack>
                                            )}
                                        </VStack>
                                    </Card>
                                )}

                                {active.pending && (
                                    <Card variant="muted" padding={4}>
                                        <VStack gap={3}>
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                            >
                                                <Heading level={3}>
                                                    {active.approved
                                                        ? "版本更新待审批"
                                                        : "首次上架待审批"}
                                                </Heading>
                                                <Badge
                                                    variant="warning"
                                                    label="待处理"
                                                />
                                            </HStack>
                                            <MetadataList data-selectable="true">
                                                <MetadataListItem label="申请名称">
                                                    {active.pending.name || "—"}
                                                </MetadataListItem>
                                                {active.pending.request_id && (
                                                    <MetadataListItem label="请求编号">
                                                        <CopyableValue
                                                            value={
                                                                active.pending
                                                                    .request_id
                                                            }
                                                            copyLabel="请求编号"
                                                            toastLabel="请求编号"
                                                        />
                                                    </MetadataListItem>
                                                )}
                                                <MetadataListItem label="待审镜像">
                                                    <CopyableValue
                                                        value={
                                                            active.pending.image
                                                        }
                                                        copyLabel="待审镜像"
                                                        toastLabel="镜像地址"
                                                    />
                                                </MetadataListItem>
                                                <MetadataListItem label="镜像摘要">
                                                    <CopyableValue
                                                        value={
                                                            active.pending
                                                                .image_id
                                                        }
                                                        copyLabel="镜像摘要"
                                                        toastLabel="镜像摘要"
                                                    />
                                                </MetadataListItem>
                                                <DeployInfo
                                                    deploy={
                                                        active.pending.deploy
                                                    }
                                                />
                                                <PackageInfo
                                                    client={
                                                        active.pending.client
                                                    }
                                                />
                                            </MetadataList>
                                            {pendingAiSummary && (
                                                <Card
                                                    padding={3}
                                                    elevation="none"
                                                >
                                                    <VStack
                                                        gap={2}
                                                        width="100%"
                                                    >
                                                        <HStack
                                                            hAlign="between"
                                                            vAlign="center"
                                                            gap={2}
                                                            wrap="wrap"
                                                        >
                                                            <Heading level={4}>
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
                                                        {pendingBlockCount >
                                                            0 && (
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
                                                                            .filter(
                                                                                Boolean,
                                                                            )
                                                                            .join(
                                                                                " · ",
                                                                            )}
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
                                                                {pendingAiSummary
                                                                    .findings
                                                                    .length >
                                                                    0 && (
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
                                                                                    variant="muted"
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
                                                            <VStack
                                                                gap={1}
                                                                width="100%"
                                                            >
                                                                <Text
                                                                    type="supporting"
                                                                    color="secondary"
                                                                >
                                                                    {`未审查文件（共 ${pendingAiReview?.skipped_file_count} 个${
                                                                        (pendingAiReview
                                                                            ?.skipped_files
                                                                            ?.length ??
                                                                            0) >
                                                                        0
                                                                            ? "，以下为样例"
                                                                            : ""
                                                                    }）：`}
                                                                </Text>
                                                                {(
                                                                    pendingAiReview?.skipped_files ??
                                                                    []
                                                                ).map(
                                                                    (path) => (
                                                                        <Text
                                                                            key={
                                                                                path
                                                                            }
                                                                            type="supporting"
                                                                            color="secondary"
                                                                            wordBreak="break-all"
                                                                            data-selectable="true"
                                                                        >
                                                                            {`· ${path}`}
                                                                        </Text>
                                                                    ),
                                                                )}
                                                            </VStack>
                                                        )}
                                                        <Text
                                                            type="supporting"
                                                            color="secondary"
                                                        >
                                                            审查盲区说明：客户端打包产物（client/ui/
                                                            与
                                                            client/runtime.js）不纳入本期
                                                            AI
                                                            审查，依赖各端已有的运行时隔离、CSP、宿主权限校验和管理员权限清单复核；不同端的隔离强度存在差异，客户端业务行为仍属于审查盲区。
                                                        </Text>
                                                    </VStack>
                                                </Card>
                                            )}
                                            {active.pending.exception_note && (
                                                <Card
                                                    padding={3}
                                                    elevation="none"
                                                >
                                                    <VStack
                                                        gap={1.5}
                                                        width="100%"
                                                    >
                                                        <HStack
                                                            hAlign="between"
                                                            vAlign="center"
                                                            gap={2}
                                                            wrap="wrap"
                                                        >
                                                            <Heading level={4}>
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
                                                            {
                                                                active.pending
                                                                    .exception_note
                                                            }
                                                        </Text>
                                                    </VStack>
                                                </Card>
                                            )}
                                            {pendingDefs.length > 0 && (
                                                <VStack gap={3} width="100%">
                                                    <Heading level={4}>
                                                        上架运行参数
                                                    </Heading>
                                                    {pendingDefs.map((def) => (
                                                        <SettingField
                                                            key={def.key}
                                                            def={def}
                                                            saved={savedByKey.get(
                                                                def.key,
                                                            )}
                                                            draft={
                                                                reviewDrafts[
                                                                    def.key
                                                                ]
                                                            }
                                                            disabled={busy}
                                                            onChange={(value) =>
                                                                setReviewDrafts(
                                                                    (prev) => ({
                                                                        ...prev,
                                                                        [def.key]:
                                                                            value,
                                                                    }),
                                                                )
                                                            }
                                                        />
                                                    ))}
                                                    {pendingMissing.length >
                                                        0 && (
                                                        <Banner
                                                            status="warning"
                                                            container="card"
                                                            title="请先填齐必填参数"
                                                            description={`缺少必填项：${pendingMissing.map((item) => item.title || item.key).join("、")}`}
                                                        />
                                                    )}
                                                </VStack>
                                            )}
                                            {administrator && (
                                                <HStack gap={2} hAlign="end">
                                                    <Button
                                                        label="拒绝"
                                                        variant="secondary"
                                                        isDisabled={busy}
                                                        onClick={() =>
                                                            onReview(
                                                                active,
                                                                false,
                                                            )
                                                        }
                                                    />
                                                    <Button
                                                        label="批准"
                                                        variant="primary"
                                                        isLoading={busy}
                                                        isDisabled={
                                                            busy ||
                                                            pendingMissing.length >
                                                                0 ||
                                                            Boolean(
                                                                pendingAiSummary?.missing,
                                                            )
                                                        }
                                                        onClick={() => {
                                                            const inputs =
                                                                buildSettingInputs(
                                                                    pendingDefs,
                                                                    reviewDrafts,
                                                                    {},
                                                                );
                                                            if (
                                                                pendingAiSummary?.strongConfirmKind
                                                            ) {
                                                                setForceChecked(
                                                                    false,
                                                                );
                                                                setForceConfirm(
                                                                    {
                                                                        kind: pendingAiSummary.strongConfirmKind,
                                                                        inputs,
                                                                    },
                                                                );
                                                                return;
                                                            }
                                                            onReview(
                                                                active,
                                                                true,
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
                                                {[
                                                    status.label,
                                                    status.description,
                                                ]
                                                    .filter(Boolean)
                                                    .join(" · ")}
                                            </Text>
                                        </HStack>
                                    </MetadataListItem>
                                    <MetadataListItem label="应用标识">
                                        <CopyableValue
                                            value={active.app_id}
                                            copyLabel="应用标识"
                                            toastLabel="应用标识"
                                        />
                                    </MetadataListItem>
                                    <MetadataListItem label="运行实例">
                                        <Text hasTabularNumbers>
                                            {active.instances.toLocaleString(
                                                "zh-CN",
                                            )}{" "}
                                            个
                                        </Text>
                                    </MetadataListItem>
                                    <MetadataListItem label="期望状态">
                                        {active.desired ? "已启用" : "已停用"}
                                    </MetadataListItem>
                                    <MetadataListItem label="启停控制">
                                        {active.can_set_enabled
                                            ? "允许管理员启停"
                                            : active.app_id === "app-center"
                                              ? "平台核心受控"
                                              : "当前状态不可切换"}
                                    </MetadataListItem>
                                </MetadataList>

                                {administrator &&
                                    active.approved &&
                                    approvedDefs.length > 0 && (
                                        <Card padding={4}>
                                            <VStack gap={3} width="100%">
                                                <Heading level={3}>
                                                    运行参数
                                                </Heading>
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                >
                                                    保存参数后，运行中的服务将自动重启以使新配置生效。
                                                </Text>
                                                {approvedDefs.map((def) => (
                                                    <SettingField
                                                        key={def.key}
                                                        def={def}
                                                        saved={savedByKey.get(
                                                            def.key,
                                                        )}
                                                        draft={
                                                            editDrafts[def.key]
                                                        }
                                                        cleared={
                                                            editClears[def.key]
                                                        }
                                                        disabled={
                                                            busy ||
                                                            status.changing
                                                        }
                                                        onChange={(value) => {
                                                            setEditClears(
                                                                (prev) => ({
                                                                    ...prev,
                                                                    [def.key]: false,
                                                                }),
                                                            );
                                                            setEditDrafts(
                                                                (prev) => ({
                                                                    ...prev,
                                                                    [def.key]:
                                                                        value,
                                                                }),
                                                            );
                                                        }}
                                                        onToggleClear={() => {
                                                            setEditClears(
                                                                (prev) => ({
                                                                    ...prev,
                                                                    [def.key]:
                                                                        !prev[
                                                                            def
                                                                                .key
                                                                        ],
                                                                }),
                                                            );
                                                            setEditDrafts(
                                                                (prev) => {
                                                                    const next =
                                                                        {
                                                                            ...prev,
                                                                        };
                                                                    delete next[
                                                                        def.key
                                                                    ];
                                                                    return next;
                                                                },
                                                            );
                                                        }}
                                                    />
                                                ))}
                                                {editMissing.length > 0 && (
                                                    <Banner
                                                        status="warning"
                                                        container="card"
                                                        title="必填参数不能为空"
                                                        description={`请填写：${editMissing.map((item) => item.title || item.key).join("、")}`}
                                                    />
                                                )}
                                                <HStack
                                                    hAlign="end"
                                                    width="100%"
                                                >
                                                    <Button
                                                        label="保存参数"
                                                        variant="primary"
                                                        isLoading={busy}
                                                        isDisabled={
                                                            busy ||
                                                            status.changing ||
                                                            editInputs.length ===
                                                                0 ||
                                                            editMissing.length >
                                                                0
                                                        }
                                                        onClick={() =>
                                                            onSaveSettings(
                                                                active,
                                                                editInputs,
                                                            )
                                                        }
                                                    />
                                                </HStack>
                                            </VStack>
                                        </Card>
                                    )}

                                {active.approved && (
                                    <MetadataList
                                        title="已批准版本"
                                        data-selectable="true"
                                    >
                                        <MetadataListItem label="批准名称">
                                            {active.approved.name ||
                                                displayName}
                                        </MetadataListItem>
                                        <MetadataListItem label="镜像地址">
                                            <CopyableValue
                                                value={active.approved.image}
                                                copyLabel="镜像地址"
                                                toastLabel="镜像地址"
                                            />
                                        </MetadataListItem>
                                        <MetadataListItem label="镜像摘要">
                                            <CopyableValue
                                                value={active.approved.image_id}
                                                copyLabel="镜像摘要"
                                                toastLabel="镜像摘要"
                                            />
                                        </MetadataListItem>
                                        <DeployInfo
                                            deploy={active.approved.deploy}
                                        />
                                        <PackageInfo
                                            client={active.approved.client}
                                        />
                                    </MetadataList>
                                )}

                                {active.last && (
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
                                                        active.last.accepted
                                                            ? "success"
                                                            : "error"
                                                    }
                                                    label={
                                                        active.last.accepted
                                                            ? "已批准"
                                                            : "已拒绝"
                                                    }
                                                />
                                                {active.last.override_risk && (
                                                    <Badge
                                                        variant="warning"
                                                        label="例外强行批准"
                                                    />
                                                )}
                                            </HStack>
                                        </MetadataListItem>
                                        <MetadataListItem label="审批人">
                                            {active.last.reviewer || "—"}
                                        </MetadataListItem>
                                        <MetadataListItem label="审批镜像">
                                            <CopyableValue
                                                value={active.last.image}
                                                copyLabel="审批镜像"
                                                toastLabel="镜像地址"
                                            />
                                        </MetadataListItem>
                                        {active.last.image_id && (
                                            <MetadataListItem label="镜像摘要">
                                                <CopyableValue
                                                    value={active.last.image_id}
                                                    copyLabel="镜像摘要"
                                                    toastLabel="镜像摘要"
                                                />
                                            </MetadataListItem>
                                        )}
                                        <PackageInfo
                                            client={active.last.client}
                                        />
                                    </MetadataList>
                                )}
                            </VStack>
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter hasDivider>
                            <HStack
                                hAlign="between"
                                vAlign="center"
                                gap={2}
                                wrap="wrap"
                            >
                                <HStack gap={2} vAlign="center">
                                    {administrator &&
                                        active.can_set_enabled && (
                                            <Button
                                                label={status.toggleLabel}
                                                variant="secondary"
                                                isLoading={busy}
                                                isDisabled={
                                                    busy || status.changing
                                                }
                                                onClick={() =>
                                                    onToggleEnabled(
                                                        active,
                                                        status.nextEnabled,
                                                    )
                                                }
                                            />
                                        )}
                                    {administrator &&
                                        (active.approved ||
                                            active.created ||
                                            active.test_slot) && (
                                            <Button
                                                label="下架"
                                                variant="destructive"
                                                isDisabled={
                                                    busy || status.changing
                                                }
                                                onClick={() =>
                                                    onRequestRemove(active)
                                                }
                                            />
                                        )}
                                </HStack>
                                <Button
                                    label="关闭"
                                    variant="ghost"
                                    onClick={onClose}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            )}
            {active && forceConfirm && (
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
                                            const inputs = forceConfirm.inputs;
                                            setForceConfirm(null);
                                            setForceChecked(false);
                                            onReview(
                                                active,
                                                true,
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
        </Drawer>
    );
}
