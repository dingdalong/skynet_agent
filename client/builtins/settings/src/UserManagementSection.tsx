import {
    useCallback,
    useEffect,
    useLayoutEffect,
    useMemo,
    useRef,
    useState,
} from "react";
import {
    Avatar,
    Badge,
    Banner,
    Button,
    Dialog,
    DialogHeader,
    EmptyState,
    FormLayout,
    Heading,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    LayoutHeader,
    List,
    ListItem,
    Switch,
    Text,
    TextInput,
    Token,
    VStack,
    useToast,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    PencilSquareIcon,
    PlusIcon,
} from "@heroicons/react/24/outline";
import { request } from "@skynet/app-sdk";
import type { AppSummary, Json, SystemRole } from "@skynet/contracts";
import {
    buildManageableApplications,
    classifyPermissionsSaveError,
    normalizeAppIdSet,
    roleLabel,
    validateUsername,
    type PermissionsAccount,
} from "./presentation";
import {
    UserPermissionsPage,
    type AccountLookupResult,
} from "./UserPermissionsPage";

const MAX_RECONCILE_PAGES = 50;

export function UserManagementSection({
    role,
    revision,
    apps = [],
    wide,
    currentUserId,
    shellError,
    snapshotError,
    leaveRequestNonce,
    onDismissShellError,
    onEditingChange,
    onDirtyChange,
    onPermissionLost,
}: {
    role: SystemRole;
    revision?: number;
    apps?: ReadonlyArray<AppSummary>;
    wide: boolean;
    currentUserId?: string;
    shellError?: string;
    snapshotError?: string;
    leaveRequestNonce: number;
    onDismissShellError?: () => void;
    onEditingChange: (editing: boolean) => void;
    onDirtyChange: (dirty: boolean) => void;
    onPermissionLost: (message?: string) => void;
}) {
    const showToast = useToast();
    const [page, setPage] = useState<PermissionsAccount[]>([]);
    const [next, setNext] = useState("");
    const [cursors, setCursors] = useState([""]);
    const [editingAccount, setEditingAccount] =
        useState<PermissionsAccount | null>(null);
    const [creating, setCreating] = useState(false);
    const [username, setUsername] = useState("");
    const [password, setPassword] = useState("");
    const [createError, setCreateError] = useState("");
    const [createFieldErrors, setCreateFieldErrors] = useState<{
        username?: string;
        password?: string;
    }>({});
    const [query, setQuery] = useState("");
    const [registrationOpen, setRegistrationOpen] = useState(false);
    const [refresh, setRefresh] = useState(0);
    const [busy, setBusy] = useState(false);
    const [loading, setLoading] = useState(true);
    const [error, setError] = useState("");
    const [feedback, setFeedback] = useState("");

    const rowButtonRefs = useRef(new Map<string, HTMLButtonElement>());
    const pendingReturnUserIdRef = useRef<string | null>(null);
    const listScrollRef = useRef<HTMLDivElement>(null);
    const savedScrollTopRef = useRef(0);

    const superAdmin = role === "super_admin";
    const cursor = cursors.at(-1) ?? "";

    useEffect(() => {
        onEditingChange(editingAccount !== null);
    }, [editingAccount, onEditingChange]);

    useEffect(() => {
        return () => {
            onEditingChange(false);
            onDirtyChange(false);
        };
    }, [onEditingChange, onDirtyChange]);

    useEffect(() => {
        let current = true;
        setLoading(true);
        setError("");
        void Promise.all([
            request("user-management.list", { after: cursor }),
            superAdmin
                ? request("user-management.registration")
                : Promise.resolve({ enabled: false }),
        ])
            .then(([list, registration]) => {
                if (!current) return;
                const accounts = (
                    (list.accounts ?? []) as unknown as PermissionsAccount[]
                ).map((item) => ({
                    ...item,
                    app_admin_ids: normalizeAppIdSet(item.app_admin_ids),
                }));
                setPage(accounts);
                setNext(String(list.after ?? ""));
                setRegistrationOpen(registration.enabled === true);
            })
            .catch((reason) => {
                if (!current) return;
                const detail =
                    reason instanceof Error ? reason.message : String(reason);
                setPage([]);
                setNext("");
                setError(detail);
            })
            .finally(() => {
                if (current) setLoading(false);
            });
        return () => {
            current = false;
        };
    }, [cursor, revision, refresh, superAdmin]);

    useLayoutEffect(() => {
        if (editingAccount) return;
        if (listScrollRef.current && savedScrollTopRef.current > 0) {
            listScrollRef.current.scrollTop = savedScrollTopRef.current;
        }
        const targetId = pendingReturnUserIdRef.current;
        if (!targetId) return;
        const focusReturnRow = () => {
            if (pendingReturnUserIdRef.current !== targetId) return;
            pendingReturnUserIdRef.current = null;
            rowButtonRefs.current.get(targetId)?.focus({ preventScroll: true });
        };
        const modalDialog =
            document.querySelector<HTMLDialogElement>("dialog[open]");
        if (modalDialog) {
            modalDialog.addEventListener("close", focusReturnRow, {
                once: true,
            });
            return () => {
                modalDialog.removeEventListener("close", focusReturnRow);
            };
        }
        focusReturnRow();
    }, [editingAccount, page]);

    const applications = useMemo(
        () => buildManageableApplications(page, apps),
        [page, apps],
    );

    const editorApplications = useMemo(
        () =>
            buildManageableApplications(
                editingAccount ? [editingAccount, ...page] : page,
                apps,
            ),
        [editingAccount, page, apps],
    );

    const usernameCounts = useMemo(() => {
        const counts = new Map<string, number>();
        for (const item of page) {
            counts.set(item.username, (counts.get(item.username) ?? 0) + 1);
        }
        return counts;
    }, [page]);

    const visibleAccounts = useMemo(() => {
        const trimmed = query.trim().toLowerCase();
        if (!trimmed) return page;
        return page.filter(
            (row) =>
                row.username.toLowerCase().includes(trimmed) ||
                roleLabel(row.system_role).toLowerCase().includes(trimmed),
        );
    }, [page, query]);

    const findAccountById = useCallback(
        async (userId: string): Promise<AccountLookupResult> => {
            let after = "";
            const visited = new Set<string>();
            let truncated = false;
            try {
                for (let step = 0; step < MAX_RECONCILE_PAGES; step += 1) {
                    if (visited.has(after)) break;
                    visited.add(after);
                    const list = await request("user-management.list", {
                        after,
                    });
                    const accounts = (list.accounts ??
                        []) as unknown as PermissionsAccount[];
                    const found = accounts.find(
                        (item) => item.user_id === userId,
                    );
                    if (found) {
                        return {
                            status: "found",
                            account: {
                                ...found,
                                app_admin_ids: normalizeAppIdSet(
                                    found.app_admin_ids,
                                ),
                            },
                        };
                    }
                    const nextCursor = String(list.after ?? "");
                    if (!nextCursor) break;
                    if (step === MAX_RECONCILE_PAGES - 1) {
                        truncated = true;
                        break;
                    }
                    after = nextCursor;
                }
                if (truncated) {
                    return {
                        status: "error",
                        message:
                            "账号列表页数较多，暂未定位到目标账号，请返回用户列表重新打开。",
                    };
                }
                return { status: "not_found" };
            } catch (reason) {
                const message =
                    reason instanceof Error ? reason.message : String(reason);
                if (classifyPermissionsSaveError(message) === "forbidden") {
                    return { status: "forbidden", message };
                }
                return { status: "error", message };
            }
        },
        [],
    );

    async function change(
        operation: string,
        input: Record<string, Json>,
        message: string,
        done?: () => void,
        modalError?: { set: (message: string) => void },
    ) {
        if (busy || loading) return;
        setBusy(true);
        if (modalError) modalError.set("");
        else setError("");
        setFeedback("");
        try {
            await request(`user-management.${operation}`, input);
            done?.();
            setFeedback(message);
            setRefresh((value) => value + 1);
        } catch (reason) {
            const detail =
                reason instanceof Error ? reason.message : String(reason);
            if (modalError) {
                modalError.set(detail);
            } else {
                setError(detail);
            }
        } finally {
            setBusy(false);
        }
    }

    function openCreate() {
        setCreateError("");
        setCreateFieldErrors({});
        setCreating(true);
    }

    function dismissCreate(force = false) {
        if (!force && busy) return;
        setCreating(false);
        setUsername("");
        setPassword("");
        setCreateError("");
        setCreateFieldErrors({});
    }

    function openEditorFor(row: PermissionsAccount) {
        if (busy) return;
        savedScrollTopRef.current = listScrollRef.current?.scrollTop ?? 0;
        setEditingAccount({
            ...row,
            app_admin_ids: normalizeAppIdSet(row.app_admin_ids),
        });
    }

    const handleCancelEditor = useCallback(
        (userId: string) => {
            pendingReturnUserIdRef.current = userId;
            setEditingAccount(null);
            onDirtyChange(false);
        },
        [onDirtyChange],
    );

    const handleAccountRefreshed = useCallback((latest: PermissionsAccount) => {
        setEditingAccount((prev) =>
            prev && prev.user_id === latest.user_id ? latest : prev,
        );
        setPage((prev) =>
            prev.map((item) =>
                item.user_id === latest.user_id ? latest : item,
            ),
        );
    }, []);

    const handleSavedEditor = useCallback(
        (updated: PermissionsAccount, toastBody?: string) => {
            pendingReturnUserIdRef.current = updated.user_id;
            setPage((prev) =>
                prev.map((item) =>
                    item.user_id === updated.user_id ? updated : item,
                ),
            );
            setEditingAccount(null);
            onDirtyChange(false);
            showToast({
                type: "info",
                body: toastBody ?? `已更新「${updated.username}」的权限`,
                uniqueID: "perm-saved",
                autoHideDuration: 2200,
            });
            if (
                currentUserId &&
                updated.user_id === currentUserId &&
                updated.system_role === "user"
            ) {
                onPermissionLost();
                return;
            }
            setRefresh((value) => value + 1);
        },
        [currentUserId, onDirtyChange, onPermissionLost, showToast],
    );

    if (editingAccount) {
        return (
            <UserPermissionsPage
                key={editingAccount.user_id}
                account={editingAccount}
                viewerRole={role}
                currentUserId={currentUserId}
                duplicateUsername={
                    (usernameCounts.get(editingAccount.username) ?? 0) > 1
                }
                applications={editorApplications}
                wide={wide}
                leaveRequestNonce={leaveRequestNonce}
                onDirtyChange={onDirtyChange}
                onCancel={handleCancelEditor}
                onSaved={handleSavedEditor}
                onAccountRefreshed={handleAccountRefreshed}
                onPermissionLost={onPermissionLost}
                findAccountById={findAccountById}
            />
        );
    }

    return (
        <>
            <Layout
                height="fill"
                contentWidth="48rem"
                header={
                    <LayoutHeader
                        padding={wide ? 5 : 4}
                        style={{
                            paddingBlockEnd: "var(--spacing-1)",
                        }}
                    >
                        <HStack
                            hAlign="between"
                            vAlign="center"
                            gap={3}
                            width="100%"
                        >
                            <Heading level={1}>用户管理</Heading>
                        </HStack>
                    </LayoutHeader>
                }
                content={
                    <LayoutContent
                        ref={listScrollRef}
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
                            aria-busy={loading || busy}
                        >
                            {shellError && (
                                <Banner
                                    data-selectable="true"
                                    status="error"
                                    title="操作未完成"
                                    description={shellError}
                                    onDismiss={onDismissShellError}
                                />
                            )}
                            {snapshotError && (
                                <Banner
                                    data-selectable="true"
                                    status="error"
                                    title="应用运行时已停止"
                                    description={snapshotError}
                                />
                            )}

                            {superAdmin && !loading && (
                                <VStack gap={2} width="100%">
                                    <Heading
                                        data-macos-section-label="true"
                                        level={3}
                                        accessibilityLevel={2}
                                    >
                                        注册与访问
                                    </Heading>
                                    <VStack
                                        data-macos-group="true"
                                        padding={4}
                                        width="100%"
                                    >
                                        <Switch
                                            label="开放公开注册"
                                            description={
                                                registrationOpen
                                                    ? "允许新用户自行注册普通账号"
                                                    : "关闭后仅管理员可创建账号"
                                            }
                                            labelPosition="start"
                                            labelSpacing="spread"
                                            value={registrationOpen}
                                            isDisabled={busy}
                                            onChange={(enabled) =>
                                                void change(
                                                    "setRegistration",
                                                    { enabled },
                                                    "公开注册设置已更新",
                                                )
                                            }
                                        />
                                    </VStack>
                                </VStack>
                            )}

                            <VStack gap={2} width="100%">
                                <HStack
                                    wrap="wrap"
                                    hAlign="between"
                                    vAlign="center"
                                    gap={2}
                                    width="100%"
                                >
                                    <HStack
                                        data-macos-section-label="true"
                                        gap={2}
                                        vAlign="center"
                                    >
                                        <Heading
                                            level={3}
                                            accessibilityLevel={2}
                                        >
                                            账号列表
                                        </Heading>
                                        {!loading && page.length > 0 && (
                                            <Badge
                                                variant="neutral"
                                                label={
                                                    query.trim()
                                                        ? `${visibleAccounts.length.toLocaleString("zh-CN")} / ${page.length.toLocaleString("zh-CN")}`
                                                        : page.length.toLocaleString(
                                                              "zh-CN",
                                                          )
                                                }
                                                style={{
                                                    flexShrink: 0,
                                                    fontVariantNumeric:
                                                        "tabular-nums",
                                                }}
                                            />
                                        )}
                                    </HStack>
                                    <HStack gap={1.5} vAlign="center">
                                        <IconButton
                                            label="刷新账号"
                                            tooltip="刷新账号"
                                            variant="ghost"
                                            size="sm"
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
                                            isDisabled={busy || loading}
                                            onClick={() =>
                                                setRefresh((value) => value + 1)
                                            }
                                        />
                                        <Button
                                            label="创建账号"
                                            variant="secondary"
                                            size="sm"
                                            icon={
                                                <Icon
                                                    icon={PlusIcon}
                                                    size="sm"
                                                />
                                            }
                                            isDisabled={busy}
                                            onClick={openCreate}
                                        />
                                    </HStack>
                                </HStack>

                                <VStack
                                    data-macos-group="true"
                                    paddingInline={4}
                                    paddingBlock={
                                        visibleAccounts.length > 0 &&
                                        !error &&
                                        !feedback &&
                                        !loading &&
                                        !(page.length > 6 || Boolean(query)) &&
                                        !(cursor || next)
                                            ? 1
                                            : 3
                                    }
                                    gap={3}
                                    width="100%"
                                >
                                    {(page.length > 6 || Boolean(query)) && (
                                        <TextInput
                                            type="search"
                                            enterKeyHint="search"
                                            label="筛选当前页账号"
                                            isLabelHidden
                                            size="sm"
                                            placeholder="搜索用户名或角色…"
                                            startIcon="search"
                                            hasClear
                                            width="100%"
                                            value={query}
                                            onChange={setQuery}
                                        />
                                    )}

                                    {error && (
                                        <Banner
                                            data-selectable="true"
                                            status="error"
                                            title="用户管理操作未完成"
                                            description={error}
                                        />
                                    )}
                                    {feedback && (
                                        <Text
                                            role="status"
                                            size="sm"
                                            color="secondary"
                                        >
                                            {feedback}
                                        </Text>
                                    )}
                                    {loading && (
                                        <Text
                                            role="status"
                                            size="sm"
                                            color="secondary"
                                        >
                                            正在读取账号…
                                        </Text>
                                    )}
                                    {!loading &&
                                        !visibleAccounts.length &&
                                        !error && (
                                            <EmptyState
                                                isCompact
                                                title={
                                                    query
                                                        ? "没有匹配的账号"
                                                        : "没有可管理的账号"
                                                }
                                                actions={
                                                    query ? (
                                                        <Button
                                                            label="清除搜索"
                                                            size="sm"
                                                            variant="secondary"
                                                            onClick={() =>
                                                                setQuery("")
                                                            }
                                                        />
                                                    ) : undefined
                                                }
                                            />
                                        )}
                                    {visibleAccounts.length > 0 && (
                                        <List
                                            aria-label="可管理的账号"
                                            density="balanced"
                                            hasDividers
                                            edge="flush"
                                        >
                                            {visibleAccounts.map((row) => {
                                                const duplicate =
                                                    (usernameCounts.get(
                                                        row.username,
                                                    ) ?? 0) > 1;
                                                const appSummary =
                                                    row.system_role ===
                                                    "super_admin"
                                                        ? "全部应用管理权限"
                                                        : applications
                                                              .filter(
                                                                  ({ id }) =>
                                                                      row.app_admin_ids?.includes(
                                                                          id,
                                                                      ),
                                                              )
                                                              .map(
                                                                  ({ name }) =>
                                                                      name,
                                                              )
                                                              .join("、") ||
                                                          "无应用管理权限";
                                                return (
                                                    <ListItem
                                                        key={row.user_id}
                                                        data-user-row={
                                                            row.user_id
                                                        }
                                                        label={
                                                            <Text
                                                                weight="semibold"
                                                                style={{
                                                                    overflowWrap:
                                                                        "anywhere",
                                                                }}
                                                            >
                                                                {row.username}
                                                            </Text>
                                                        }
                                                        startContent={
                                                            <Avatar
                                                                name={
                                                                    row.username
                                                                }
                                                                size={32}
                                                                tooltip={false}
                                                            />
                                                        }
                                                        description={
                                                            <Text color="secondary">
                                                                {duplicate
                                                                    ? `ID: ${row.user_id} · ${appSummary}`
                                                                    : appSummary}
                                                            </Text>
                                                        }
                                                        endContent={
                                                            <HStack
                                                                gap={2}
                                                                vAlign="center"
                                                            >
                                                                <Token
                                                                    label={roleLabel(
                                                                        row.system_role,
                                                                    )}
                                                                />
                                                                <Button
                                                                    ref={(
                                                                        node,
                                                                    ) => {
                                                                        if (
                                                                            node
                                                                        ) {
                                                                            rowButtonRefs.current.set(
                                                                                row.user_id,
                                                                                node,
                                                                            );
                                                                        } else {
                                                                            rowButtonRefs.current.delete(
                                                                                row.user_id,
                                                                            );
                                                                        }
                                                                    }}
                                                                    data-edit-user={
                                                                        row.user_id
                                                                    }
                                                                    variant="secondary"
                                                                    size="sm"
                                                                    label="编辑权限"
                                                                    aria-label={`编辑 ${row.username} 权限`}
                                                                    icon={
                                                                        <Icon
                                                                            icon={
                                                                                PencilSquareIcon
                                                                            }
                                                                            size="sm"
                                                                        />
                                                                    }
                                                                    isDisabled={
                                                                        busy ||
                                                                        loading
                                                                    }
                                                                    onClick={(
                                                                        event,
                                                                    ) => {
                                                                        event.stopPropagation();
                                                                        openEditorFor(
                                                                            row,
                                                                        );
                                                                    }}
                                                                />
                                                            </HStack>
                                                        }
                                                        onClick={() => {
                                                            if (busy || loading)
                                                                return;
                                                            openEditorFor(row);
                                                        }}
                                                    />
                                                );
                                            })}
                                        </List>
                                    )}
                                    {(cursor || next) && (
                                        <HStack gap={2} hAlign="end">
                                            <Button
                                                label="上一页"
                                                variant="secondary"
                                                size="sm"
                                                isDisabled={
                                                    !cursor || loading || busy
                                                }
                                                onClick={() => {
                                                    setQuery("");
                                                    setCursors(
                                                        cursors.slice(0, -1),
                                                    );
                                                }}
                                            />
                                            <Button
                                                label="下一页"
                                                variant="secondary"
                                                size="sm"
                                                isDisabled={
                                                    !next || loading || busy
                                                }
                                                onClick={() => {
                                                    setQuery("");
                                                    setCursors([
                                                        ...cursors,
                                                        next,
                                                    ]);
                                                }}
                                            />
                                        </HStack>
                                    )}
                                </VStack>
                            </VStack>
                        </VStack>
                    </LayoutContent>
                }
            />

            <Dialog
                isOpen={creating}
                width={420}
                purpose="form"
                onOpenChange={(open) => {
                    if (!open) dismissCreate();
                }}
            >
                <Layout
                    header={
                        <DialogHeader
                            title="创建普通账号"
                            hasDivider
                            onOpenChange={(open) => {
                                if (!open) dismissCreate();
                            }}
                        />
                    }
                    content={
                        <LayoutContent>
                            <VStack
                                as="form"
                                id="create-user-form"
                                {...{ noValidate: true }}
                                gap={3}
                                onSubmit={(event) => {
                                    event.preventDefault();
                                    const usernameError =
                                        validateUsername(username);
                                    const bytes = new TextEncoder().encode(
                                        password,
                                    ).length;
                                    const passwordError =
                                        bytes < 6 || bytes > 256
                                            ? "密码长度须为 6–256 字节"
                                            : undefined;
                                    if (usernameError || passwordError) {
                                        setCreateFieldErrors({
                                            username: usernameError,
                                            password: passwordError,
                                        });
                                        setCreateError(
                                            usernameError ??
                                                passwordError ??
                                                "",
                                        );
                                        return;
                                    }
                                    setCreateFieldErrors({});
                                    void change(
                                        "create",
                                        {
                                            username: username.trim(),
                                            password,
                                        },
                                        "普通账号已创建",
                                        () => dismissCreate(true),
                                        { set: setCreateError },
                                    );
                                }}
                            >
                                {createError && (
                                    <Banner
                                        data-selectable="true"
                                        status="error"
                                        title="无法创建账号"
                                        description={createError}
                                    />
                                )}
                                <FormLayout defaultOptionality="required">
                                    <TextInput
                                        label="用户名"
                                        value={username}
                                        onChange={(nextValue) => {
                                            setUsername(nextValue);
                                            if (
                                                createFieldErrors.username ||
                                                createError
                                            ) {
                                                setCreateFieldErrors(
                                                    (prev) => ({
                                                        ...prev,
                                                        username: undefined,
                                                    }),
                                                );
                                                setCreateError("");
                                            }
                                        }}
                                        htmlName="username"
                                        enterKeyHint="next"
                                        autoComplete="off"
                                        autoCapitalize="none"
                                        hasAutoCorrect={false}
                                        hasSpellCheck={false}
                                        isRequired
                                        status={
                                            createFieldErrors.username
                                                ? {
                                                      type: "error",
                                                      message:
                                                          createFieldErrors.username,
                                                  }
                                                : undefined
                                        }
                                    />
                                    <TextInput
                                        label="初始密码"
                                        type="password"
                                        value={password}
                                        onChange={(nextValue) => {
                                            setPassword(nextValue);
                                            if (
                                                createFieldErrors.password ||
                                                createError
                                            ) {
                                                setCreateFieldErrors(
                                                    (prev) => ({
                                                        ...prev,
                                                        password: undefined,
                                                    }),
                                                );
                                                setCreateError("");
                                            }
                                        }}
                                        htmlName="new-password"
                                        enterKeyHint="done"
                                        autoComplete="new-password"
                                        autoCapitalize="none"
                                        hasAutoCorrect={false}
                                        hasSpellCheck={false}
                                        isRequired
                                        description="6–256 字节"
                                        status={
                                            createFieldErrors.password
                                                ? {
                                                      type: "error",
                                                      message:
                                                          createFieldErrors.password,
                                                  }
                                                : undefined
                                        }
                                    />
                                </FormLayout>
                            </VStack>
                        </LayoutContent>
                    }
                    footer={
                        <LayoutFooter hasDivider>
                            <HStack gap={2} hAlign="end">
                                <Button
                                    label="取消"
                                    variant="secondary"
                                    isDisabled={busy || loading}
                                    onClick={() => dismissCreate()}
                                />
                                <Button
                                    type="submit"
                                    form="create-user-form"
                                    label="创建账号"
                                    variant="primary"
                                    isDisabled={busy || loading}
                                />
                            </HStack>
                        </LayoutFooter>
                    }
                />
            </Dialog>
        </>
    );
}
