import {
    Fragment,
    useEffect,
    useLayoutEffect,
    useMemo,
    useRef,
    useState,
} from "react";
import {
    AlertDialog,
    Avatar,
    Badge,
    Banner,
    Button,
    CheckboxInput,
    Divider,
    FormLayout,
    Heading,
    HStack,
    Icon,
    Layout,
    LayoutContent,
    LayoutFooter,
    RadioList,
    RadioListItem,
    Text,
    Token,
    VStack,
} from "@astryxdesign/core";
import { ChevronLeftIcon } from "@heroicons/react/24/outline";
import { request } from "@skynet/app-sdk";
import type { Json, SystemRole } from "@skynet/contracts";
import {
    accountMatchesPermissionsPayload,
    buildPermissionsSavePayload,
    classifyPermissionsSaveError,
    formatPermissionsConflictDescription,
    normalizeAppIdSet,
    roleLabel,
    SYSTEM_ROLE_OPTIONS,
    type ManageableApplication,
    type PermissionsAccount,
    type PermissionsSavePayload,
} from "./presentation";

const SHORT_FORM_APP_LIMIT = 6;

export type AccountLookupResult =
    | { status: "found"; account: PermissionsAccount }
    | { status: "not_found" }
    | { status: "forbidden"; message: string }
    | { status: "error"; message: string };

type EditorAlert =
    | { kind: "conflict"; message: string }
    | {
          kind: "uncertain";
          message: string;
          submitted: PermissionsSavePayload;
      }
    | { kind: "info"; title: string; message: string }
    | {
          kind: "error";
          message: string;
          showReturn?: boolean;
          blocking?: boolean;
      };

function normalizeAccount(account: PermissionsAccount): PermissionsAccount {
    return {
        user_id: account.user_id,
        username: account.username,
        system_role: account.system_role,
        app_admin_ids: normalizeAppIdSet(account.app_admin_ids),
    };
}

function buildExpectedAccount(
    baseline: PermissionsAccount,
    payload: PermissionsSavePayload,
): PermissionsAccount {
    const nextRole = payload.system_role ?? baseline.system_role;
    const nextApps = new Set(normalizeAppIdSet(baseline.app_admin_ids));
    for (const change of payload.app_admin_changes) {
        if (change.enabled) nextApps.add(change.app_id);
        else nextApps.delete(change.app_id);
    }
    return {
        user_id: baseline.user_id,
        username: baseline.username,
        system_role: nextRole,
        app_admin_ids: normalizeAppIdSet([...nextApps]),
    };
}

export function UserPermissionsPage({
    account,
    viewerRole,
    currentUserId,
    duplicateUsername,
    applications,
    wide,
    leaveRequestNonce,
    onDirtyChange,
    onCancel,
    onSaved,
    onAccountRefreshed,
    onPermissionLost,
    findAccountById,
}: {
    account: PermissionsAccount;
    viewerRole: SystemRole;
    currentUserId?: string;
    duplicateUsername: boolean;
    applications: ReadonlyArray<ManageableApplication>;
    wide: boolean;
    leaveRequestNonce: number;
    onDirtyChange: (dirty: boolean) => void;
    onCancel: (userId: string) => void;
    onSaved: (updated: PermissionsAccount, toastBody?: string) => void;
    onAccountRefreshed: (latest: PermissionsAccount) => void;
    onPermissionLost: (message?: string) => void;
    findAccountById: (userId: string) => Promise<AccountLookupResult>;
}) {
    const [baseline, setBaseline] = useState<PermissionsAccount>(() =>
        normalizeAccount(account),
    );
    const [draftRole, setDraftRole] = useState<SystemRole>(account.system_role);
    const [draftAppIds, setDraftAppIds] = useState<string[]>(() =>
        normalizeAppIdSet(account.app_admin_ids),
    );
    const [saving, setSaving] = useState(false);
    const [reconciling, setReconciling] = useState(false);
    const [alert, setAlert] = useState<EditorAlert | null>(null);
    const [alertVersion, setAlertVersion] = useState(0);
    const [confirmDiscardOpen, setConfirmDiscardOpen] = useState(false);

    const alertBannerRef = useRef<HTMLDivElement>(null);
    const inFlightRef = useRef(false);
    const requestSeqRef = useRef(0);
    const mountedRef = useRef(true);
    const lastLeaveNonceRef = useRef(leaveRequestNonce);

    useEffect(() => {
        mountedRef.current = true;
        return () => {
            mountedRef.current = false;
        };
    }, []);

    const canEditRole = viewerRole === "super_admin";
    const isSelf = Boolean(currentUserId && currentUserId === baseline.user_id);
    const manageableAppIds = useMemo(
        () => applications.map((item) => item.id),
        [applications],
    );

    const payload = useMemo(
        () =>
            buildPermissionsSavePayload({
                account: baseline,
                canEditRole,
                draftRole,
                draftAppIds,
                manageableAppIds,
            }),
        [baseline, canEditRole, draftRole, draftAppIds, manageableAppIds],
    );

    const isDirty = payload !== null;
    const hasBlockingAlert =
        alert?.kind === "conflict" ||
        alert?.kind === "uncertain" ||
        (alert?.kind === "error" && alert.blocking === true);
    const effectiveRole: SystemRole = canEditRole
        ? draftRole
        : baseline.system_role;
    const usePinnedFooter =
        effectiveRole !== "super_admin" &&
        applications.length > SHORT_FORM_APP_LIMIT;

    useEffect(() => {
        onDirtyChange(isDirty);
    }, [isDirty, onDirtyChange]);

    useEffect(() => {
        return () => {
            onDirtyChange(false);
        };
    }, [onDirtyChange]);

    useLayoutEffect(() => {
        if (!alert) return;
        const node = alertBannerRef.current;
        if (!node) return;
        node.scrollIntoView({ behavior: "auto", block: "nearest" });
        node.focus({ preventScroll: true });
    }, [alert, alertVersion]);

    function showEditorAlert(next: EditorAlert) {
        setAlert(next);
        setAlertVersion((value) => value + 1);
    }

    function requestReturnToList() {
        if (saving || reconciling) return;
        if (isDirty) {
            setConfirmDiscardOpen(true);
            return;
        }
        onCancel(baseline.user_id);
    }

    useEffect(() => {
        if (leaveRequestNonce === lastLeaveNonceRef.current) return;
        lastLeaveNonceRef.current = leaveRequestNonce;
        if (saving || reconciling) return;
        if (isDirty) {
            setConfirmDiscardOpen(true);
        } else {
            onCancel(baseline.user_id);
        }
    }, [
        leaveRequestNonce,
        saving,
        reconciling,
        isDirty,
        baseline.user_id,
        onCancel,
    ]);

    const appNameCounts = useMemo(() => {
        const counts = new Map<string, number>();
        for (const item of applications) {
            counts.set(item.name, (counts.get(item.name) ?? 0) + 1);
        }
        return counts;
    }, [applications]);

    const roleConsequence = useMemo(() => {
        if (!canEditRole || draftRole === baseline.system_role) return "";
        if (isSelf) {
            if (draftRole === "user") {
                return "保存后，当前账号将立即失去用户管理与系统管理权限。";
            }
            if (draftRole === "admin") {
                return "保存后，当前账号将降级为系统管理员，不再拥有系统角色修改与全部应用的隐式管理权限。";
            }
            return "保存后，当前账号的系统角色将立即变更。";
        }
        if (draftRole === "super_admin") {
            return "保存后，该账号将拥有所有应用的管理权限以及管理其他账号和系统配置的权限。";
        }
        if (baseline.system_role === "user" && draftRole === "admin") {
            return "保存后，该账号将获得管理其他普通账号与应用管理权限的能力。";
        }
        if (baseline.system_role === "super_admin") {
            return "保存后，该账号将不再自动拥有全部应用权限，仅保留下方勾选的显式应用管理权限。";
        }
        return "";
    }, [canEditRole, draftRole, baseline.system_role, isSelf]);

    const isHighImpactRoleChange =
        Boolean(roleConsequence) &&
        (isSelf ||
            draftRole === "super_admin" ||
            baseline.system_role === "super_admin");

    const identitySubtitle = useMemo(() => {
        if (isSelf && duplicateUsername) {
            return `当前登录账号 · ID: ${baseline.user_id}`;
        }
        if (isSelf) return "当前登录账号";
        if (duplicateUsername) return `ID: ${baseline.user_id}`;
        return "";
    }, [isSelf, duplicateUsername, baseline.user_id]);

    function toggleAppPermission(appId: string, enabled: boolean) {
        setDraftAppIds((prev) => {
            if (enabled) {
                return prev.includes(appId) ? prev : [...prev, appId];
            }
            return prev.filter((item) => item !== appId);
        });
    }

    function handleExplicitCancel() {
        if (saving || reconciling) return;
        setDraftRole(baseline.system_role);
        setDraftAppIds(normalizeAppIdSet(baseline.app_admin_ids));
        setAlert(null);
        onCancel(baseline.user_id);
    }

    async function handleSave() {
        if (
            !payload ||
            inFlightRef.current ||
            saving ||
            reconciling ||
            hasBlockingAlert
        ) {
            return;
        }
        inFlightRef.current = true;
        setSaving(true);
        setAlert(null);
        const seq = ++requestSeqRef.current;
        const targetId = baseline.user_id;
        try {
            const response = await request(
                "user-management.setPermissions",
                payload as unknown as Record<string, Json>,
            );
            if (!mountedRef.current || requestSeqRef.current !== seq) return;
            const rawAccount = response.account as unknown as
                PermissionsAccount | undefined;
            const updated =
                rawAccount && rawAccount.user_id === targetId
                    ? normalizeAccount(rawAccount)
                    : buildExpectedAccount(baseline, payload);
            onSaved(updated);
        } catch (reason) {
            if (!mountedRef.current || requestSeqRef.current !== seq) return;
            const detail =
                reason instanceof Error ? reason.message : String(reason);
            const kind = classifyPermissionsSaveError(detail);
            if (kind === "conflict") {
                showEditorAlert({
                    kind: "conflict",
                    message: formatPermissionsConflictDescription(detail),
                });
            } else if (kind === "uncertain") {
                showEditorAlert({
                    kind: "uncertain",
                    message: detail.includes("待确认")
                        ? detail
                        : `${detail}。保存结果尚未确认，请先核对最新权限后再决定是否重新保存。`,
                    submitted: payload,
                });
            } else if (kind === "forbidden") {
                if (/需要系统管理员权限|登录会话已过期/.test(detail)) {
                    onPermissionLost(detail);
                    return;
                }
                showEditorAlert({
                    kind: "error",
                    message: detail,
                    showReturn: true,
                    blocking: true,
                });
            } else {
                showEditorAlert({
                    kind: "error",
                    message: detail,
                });
            }
        } finally {
            inFlightRef.current = false;
            if (mountedRef.current && requestSeqRef.current === seq) {
                setSaving(false);
            }
        }
    }

    async function handleReconcile() {
        if (!alert || inFlightRef.current || reconciling || saving) return;
        if (alert.kind !== "conflict" && alert.kind !== "uncertain") return;
        const currentAlert = alert;
        inFlightRef.current = true;
        setReconciling(true);
        const seq = ++requestSeqRef.current;
        const targetId = baseline.user_id;
        try {
            const result = await findAccountById(targetId);
            if (!mountedRef.current || requestSeqRef.current !== seq) return;
            if (result.status === "forbidden") {
                if (/需要系统管理员权限|登录会话已过期/.test(result.message)) {
                    onPermissionLost(result.message);
                    return;
                }
                showEditorAlert({
                    kind: "error",
                    message: result.message,
                    showReturn: true,
                    blocking: true,
                });
                return;
            }
            if (result.status === "not_found") {
                showEditorAlert({
                    kind: "error",
                    message:
                        "未在账号列表中找到该账号，可能已被移除或暂无权限管理。请返回用户列表重新核对。",
                    showReturn: true,
                    blocking: true,
                });
                return;
            }
            if (result.status === "error") {
                if (currentAlert.kind === "uncertain") {
                    showEditorAlert({
                        kind: "uncertain",
                        message: `核对最新权限失败：${result.message}。请重试或返回用户列表重新打开。`,
                        submitted: currentAlert.submitted,
                    });
                } else {
                    showEditorAlert({
                        kind: "conflict",
                        message: `加载最新权限失败：${result.message}。请重试或返回用户列表重新打开。`,
                    });
                }
                return;
            }
            const latest = normalizeAccount(result.account);
            if (
                currentAlert.kind === "uncertain" &&
                accountMatchesPermissionsPayload(latest, currentAlert.submitted)
            ) {
                onSaved(latest, `已核对：「${latest.username}」的权限已生效`);
                return;
            }
            setBaseline(latest);
            setDraftRole(latest.system_role);
            setDraftAppIds(normalizeAppIdSet(latest.app_admin_ids));
            onAccountRefreshed(latest);
            if (currentAlert.kind === "uncertain") {
                showEditorAlert({
                    kind: "info",
                    title: "已加载最新权限",
                    message:
                        "服务端当前权限与刚才提交的内容不一致，请重新核对并选择后再保存。",
                });
            } else {
                setAlert(null);
            }
        } finally {
            inFlightRef.current = false;
            if (mountedRef.current && requestSeqRef.current === seq) {
                setReconciling(false);
            }
        }
    }

    const actionButtons = (
        <HStack
            hAlign="end"
            vAlign="center"
            gap={2}
            width="100%"
            data-permissions-actions="true"
        >
            <Button
                label="取消"
                variant="secondary"
                isDisabled={saving || reconciling}
                onClick={handleExplicitCancel}
            />
            <Button
                label="保存"
                variant="primary"
                isDisabled={
                    !isDirty || saving || reconciling || hasBlockingAlert
                }
                isLoading={saving}
                onClick={() => void handleSave()}
            />
        </HStack>
    );

    const alertBanner = alert ? (
        <VStack
            ref={alertBannerRef}
            tabIndex={-1}
            width="100%"
            data-permissions-alert="true"
            data-alert-kind={alert.kind}
            style={{ outline: "none" }}
        >
            <Banner
                data-selectable="true"
                status={
                    alert.kind === "conflict" || alert.kind === "uncertain"
                        ? "warning"
                        : alert.kind === "info"
                          ? "info"
                          : "error"
                }
                title={
                    alert.kind === "conflict"
                        ? "权限已被他人更新"
                        : alert.kind === "uncertain"
                          ? "保存结果待确认"
                          : alert.kind === "info"
                            ? alert.title
                            : "权限未保存"
                }
                description={alert.message}
                endContent={
                    alert.kind === "conflict" ? (
                        <Button
                            label="加载最新权限"
                            size="sm"
                            variant="secondary"
                            isLoading={reconciling}
                            isDisabled={reconciling || saving}
                            onClick={() => void handleReconcile()}
                        />
                    ) : alert.kind === "uncertain" ? (
                        <Button
                            label="核对最新权限"
                            size="sm"
                            variant="secondary"
                            isLoading={reconciling}
                            isDisabled={reconciling || saving}
                            onClick={() => void handleReconcile()}
                        />
                    ) : alert.kind === "error" && alert.showReturn ? (
                        <Button
                            label="返回用户列表"
                            size="sm"
                            variant="secondary"
                            isDisabled={saving || reconciling}
                            onClick={() => onCancel(baseline.user_id)}
                        />
                    ) : undefined
                }
            />
        </VStack>
    ) : null;

    return (
        <>
            <Layout
                height="fill"
                contentWidth="40rem"
                data-permissions-editor="true"
                data-target-user={baseline.user_id}
                data-dirty={isDirty ? "true" : "false"}
                data-blocking={hasBlockingAlert ? "true" : "false"}
                content={
                    <LayoutContent
                        isScrollable
                        padding={wide ? 5 : 4}
                        style={{
                            paddingBlockStart: "var(--spacing-3)",
                            overscrollBehavior: "contain",
                        }}
                    >
                        <VStack
                            as="section"
                            data-settings-content
                            gap={5}
                            width="100%"
                        >
                            <VStack gap={2} width="100%">
                                <HStack
                                    hAlign="start"
                                    vAlign="center"
                                    width="100%"
                                >
                                    <Button
                                        label="用户管理"
                                        variant="ghost"
                                        size="sm"
                                        isDisabled={saving || reconciling}
                                        style={{
                                            marginInlineStart:
                                                "calc(var(--spacing-2) * -1)",
                                        }}
                                        icon={
                                            <Icon
                                                icon={ChevronLeftIcon}
                                                size="sm"
                                            />
                                        }
                                        onClick={requestReturnToList}
                                    />
                                </HStack>
                                <HStack
                                    gap={2}
                                    vAlign="center"
                                    wrap="wrap"
                                    width="100%"
                                >
                                    <Heading level={1}>编辑权限</Heading>
                                    {isDirty && (
                                        <Badge
                                            variant="info"
                                            label="未保存修改"
                                            data-permissions-dirty-badge="true"
                                            style={{ flexShrink: 0 }}
                                        />
                                    )}
                                </HStack>
                            </VStack>

                            <HStack
                                data-macos-group="true"
                                padding={4}
                                gap={3}
                                hAlign="between"
                                vAlign="center"
                                wrap="wrap"
                                width="100%"
                            >
                                <HStack
                                    gap={3}
                                    vAlign="center"
                                    style={{ flex: 1, minWidth: 0 }}
                                >
                                    <Avatar
                                        name={baseline.username}
                                        size={40}
                                        tooltip={false}
                                    />
                                    <VStack
                                        gap={0.5}
                                        style={{ flex: 1, minWidth: 0 }}
                                    >
                                        <Heading
                                            level={3}
                                            accessibilityLevel={2}
                                            weight="semibold"
                                            style={{ overflowWrap: "anywhere" }}
                                        >
                                            {baseline.username}
                                        </Heading>
                                        {identitySubtitle && (
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                {identitySubtitle}
                                            </Text>
                                        )}
                                    </VStack>
                                </HStack>
                                <Token
                                    label={roleLabel(baseline.system_role)}
                                />
                            </HStack>

                            {alertBanner}

                            <FormLayout>
                                <VStack gap={2} width="100%">
                                    <Heading
                                        data-macos-section-label="true"
                                        level={3}
                                        accessibilityLevel={2}
                                        weight="semibold"
                                    >
                                        系统角色
                                    </Heading>
                                    <VStack
                                        data-macos-group="true"
                                        padding={4}
                                        gap={2}
                                        width="100%"
                                    >
                                        {canEditRole ? (
                                            <VStack gap={2} width="100%">
                                                <RadioList
                                                    label="系统角色"
                                                    isLabelHidden
                                                    value={draftRole}
                                                    isDisabled={
                                                        saving || reconciling
                                                    }
                                                    width="100%"
                                                    controlStyle={{
                                                        gap: "var(--spacing-3)",
                                                    }}
                                                    onChange={(value) =>
                                                        setDraftRole(
                                                            value as SystemRole,
                                                        )
                                                    }
                                                >
                                                    {SYSTEM_ROLE_OPTIONS.map(
                                                        (
                                                            { value, label },
                                                            index,
                                                        ) => (
                                                            <Fragment
                                                                key={value}
                                                            >
                                                                {index > 0 && (
                                                                    <Divider />
                                                                )}
                                                                <RadioListItem
                                                                    value={
                                                                        value
                                                                    }
                                                                    label={
                                                                        label
                                                                    }
                                                                />
                                                            </Fragment>
                                                        ),
                                                    )}
                                                </RadioList>
                                                {roleConsequence && (
                                                    <Banner
                                                        data-permissions-role-consequence="true"
                                                        status={
                                                            isHighImpactRoleChange
                                                                ? "warning"
                                                                : "info"
                                                        }
                                                        title={
                                                            isHighImpactRoleChange
                                                                ? "注意权限影响"
                                                                : "权限变更说明"
                                                        }
                                                        description={
                                                            roleConsequence
                                                        }
                                                    />
                                                )}
                                            </VStack>
                                        ) : (
                                            <Text color="secondary">
                                                {roleLabel(
                                                    baseline.system_role,
                                                )}
                                                （仅超级管理员可修改系统角色）
                                            </Text>
                                        )}
                                    </VStack>
                                </VStack>

                                <VStack
                                    gap={2}
                                    paddingBlockStart={2}
                                    width="100%"
                                >
                                    <Heading
                                        data-macos-section-label="true"
                                        level={3}
                                        accessibilityLevel={2}
                                        weight="semibold"
                                    >
                                        应用管理权限
                                    </Heading>
                                    <VStack
                                        data-macos-group="true"
                                        padding={4}
                                        width="100%"
                                    >
                                        {effectiveRole === "super_admin" ? (
                                            <Text
                                                color="secondary"
                                                data-super-admin-note="true"
                                            >
                                                超级管理员拥有所有应用的管理权限。
                                            </Text>
                                        ) : (
                                            <VStack
                                                role="group"
                                                aria-label="应用管理权限"
                                                gap={3}
                                                width="100%"
                                                data-app-permissions-group="true"
                                            >
                                                {applications.map(
                                                    (entry, index) => {
                                                        const duplicateName =
                                                            (appNameCounts.get(
                                                                entry.name,
                                                            ) ?? 0) > 1 &&
                                                            entry.name !==
                                                                entry.id;
                                                        const label =
                                                            duplicateName
                                                                ? `${entry.name}（${entry.id}）`
                                                                : entry.name;
                                                        return (
                                                            <Fragment
                                                                key={entry.id}
                                                            >
                                                                {index > 0 && (
                                                                    <Divider />
                                                                )}
                                                                <CheckboxInput
                                                                    label={
                                                                        label
                                                                    }
                                                                    value={draftAppIds.includes(
                                                                        entry.id,
                                                                    )}
                                                                    isDisabled={
                                                                        saving ||
                                                                        reconciling
                                                                    }
                                                                    onChange={(
                                                                        checked,
                                                                    ) =>
                                                                        toggleAppPermission(
                                                                            entry.id,
                                                                            checked ===
                                                                                true,
                                                                        )
                                                                    }
                                                                />
                                                            </Fragment>
                                                        );
                                                    },
                                                )}
                                            </VStack>
                                        )}
                                    </VStack>
                                </VStack>
                            </FormLayout>

                            {!usePinnedFooter && (
                                <VStack
                                    gap={4}
                                    paddingBlockStart={2}
                                    width="100%"
                                >
                                    <Divider />
                                    {actionButtons}
                                </VStack>
                            )}
                        </VStack>
                    </LayoutContent>
                }
                footer={
                    usePinnedFooter ? (
                        <LayoutFooter hasDivider padding={wide ? 5 : 4}>
                            {actionButtons}
                        </LayoutFooter>
                    ) : undefined
                }
            />

            <AlertDialog
                isOpen={confirmDiscardOpen}
                onOpenChange={(open) => {
                    if (!open) setConfirmDiscardOpen(false);
                }}
                title="放弃尚未保存的权限修改？"
                description="离开当前页面将丢弃本次编辑草稿，不会向服务器提交任何变更。"
                actionLabel="放弃修改"
                actionVariant="destructive"
                cancelLabel="继续编辑"
                onAction={() => {
                    setConfirmDiscardOpen(false);
                    onCancel(baseline.user_id);
                }}
            />
        </>
    );
}
