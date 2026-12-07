import { useEffect, useMemo, useRef, useState } from "react";
import {
    Avatar,
    Badge,
    Banner,
    Button,
    Card,
    Dialog,
    DialogHeader,
    Drawer,
    DrawerHeader,
    EmptyState,
    FormLayout,
    Heading,
    HStack,
    Icon,
    IconButton,
    Layout,
    LayoutContent,
    LayoutFooter,
    List,
    ListItem,
    RadioList,
    RadioListItem,
    Switch,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    PencilSquareIcon,
    PlusIcon,
} from "@heroicons/react/24/outline";
import { request } from "@skynet/app-sdk";
import type { Json, SystemRole } from "@skynet/contracts";
import {
    resolveMutationErrorDestination,
    roleLabel,
    SYSTEM_ROLE_OPTIONS,
    validateUsername,
} from "./presentation";

type Account = {
    user_id: string;
    username: string;
    system_role: SystemRole;
    app_admin_ids?: string[];
};

const applications = [
    { id: "app-center", name: "应用中心" },
    { id: "agent", name: "Agent" },
];

export function UserManagementSection({
    role,
    revision,
}: {
    role: SystemRole;
    revision?: number;
}) {
    const [page, setPage] = useState<Account[]>([]);
    const [next, setNext] = useState("");
    const [cursors, setCursors] = useState([""]);
    const [selected, select] = useState("");
    const [desiredRole, setDesiredRole] = useState<SystemRole>("user");
    const [creating, setCreating] = useState(false);
    const [username, setUsername] = useState("");
    const [password, setPassword] = useState("");
    const [createError, setCreateError] = useState("");
    const [drawerError, setDrawerError] = useState("");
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
    const superAdmin = role === "super_admin";
    const cursor = cursors.at(-1) ?? "";
    const target = page.find(({ user_id }) => selected === user_id);
    const creatingRef = useRef(creating);
    creatingRef.current = creating;
    const targetUserIdRef = useRef(target && !loading ? target.user_id : "");
    targetUserIdRef.current = target && !loading ? target.user_id : "";

    useEffect(() => {
        setDrawerError("");
    }, [target?.user_id]);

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
                setPage((list.accounts ?? []) as unknown as Account[]);
                setNext(String(list.after ?? ""));
                setRegistrationOpen(registration.enabled === true);
            })
            .catch((reason) => {
                if (!current) return;
                setPage([]);
                setNext("");
                setError(String(reason.message ?? reason));
            })
            .finally(() => {
                if (current) setLoading(false);
            });
        return () => {
            current = false;
        };
    }, [cursor, revision, refresh, superAdmin]);

    const visibleAccounts = useMemo(() => {
        const trimmed = query.trim().toLowerCase();
        if (!trimmed) return page;
        return page.filter(
            (row) =>
                row.username.toLowerCase().includes(trimmed) ||
                roleLabel(row.system_role).toLowerCase().includes(trimmed),
        );
    }, [page, query]);

    async function change(
        operation: string,
        input: Record<string, Json>,
        message: string,
        done?: () => void,
        modalError?: {
            isOpen: () => boolean;
            set: (message: string) => void;
        },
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
            if (
                modalError &&
                resolveMutationErrorDestination(modalError.isOpen()) === "modal"
            ) {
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

    return (
        <VStack gap={4} width="100%" aria-busy={loading || busy}>
            {superAdmin && !loading && (
                <Card padding={4} width="100%">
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
                </Card>
            )}

            <Card padding={4} width="100%">
                <VStack gap={3} width="100%">
                    <HStack
                        wrap="wrap"
                        hAlign="between"
                        vAlign="center"
                        gap={2}
                    >
                        <Heading level={2}>账号列表</Heading>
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
                                            loading ? "skynet-spin" : undefined
                                        }
                                    />
                                }
                                isDisabled={busy || loading}
                                onClick={() => setRefresh((value) => value + 1)}
                            />
                            <Button
                                label="创建账号"
                                variant="secondary"
                                size="sm"
                                icon={<Icon icon={PlusIcon} size="sm" />}
                                isDisabled={busy}
                                onClick={openCreate}
                            />
                        </HStack>
                    </HStack>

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
                        <Text role="status" size="sm" color="secondary">
                            {feedback}
                        </Text>
                    )}
                    {loading && (
                        <Text role="status" size="sm" color="secondary">
                            正在读取账号…
                        </Text>
                    )}
                    {!loading && !visibleAccounts.length && !error && (
                        <EmptyState
                            isCompact
                            title={
                                query ? "没有匹配的账号" : "没有可管理的账号"
                            }
                            actions={
                                query ? (
                                    <Button
                                        label="清除搜索"
                                        size="sm"
                                        variant="secondary"
                                        onClick={() => setQuery("")}
                                    />
                                ) : undefined
                            }
                        />
                    )}
                    {visibleAccounts.length > 0 && (
                        <List
                            aria-label="可管理的账号"
                            density="compact"
                            hasDividers
                            edge="flush"
                        >
                            {visibleAccounts.map((row) => (
                                <ListItem
                                    key={row.user_id}
                                    label={row.username}
                                    startContent={
                                        <Avatar name={row.username} size={24} />
                                    }
                                    description={
                                        row.system_role === "super_admin"
                                            ? "全部应用"
                                            : applications
                                                  .filter(({ id }) =>
                                                      row.app_admin_ids?.includes(
                                                          id,
                                                      ),
                                                  )
                                                  .map(({ name }) => name)
                                                  .join("、") || "无应用管理"
                                    }
                                    endContent={
                                        <HStack gap={1.5} vAlign="center">
                                            <Badge
                                                variant="neutral"
                                                label={roleLabel(
                                                    row.system_role,
                                                )}
                                                style={{ flexShrink: 0 }}
                                            />
                                            <IconButton
                                                variant="ghost"
                                                size="sm"
                                                label={`管理 ${row.username}`}
                                                tooltip="编辑权限"
                                                icon={
                                                    <Icon
                                                        icon={PencilSquareIcon}
                                                        size="sm"
                                                    />
                                                }
                                                isDisabled={busy || loading}
                                                onClick={() => {
                                                    select(row.user_id);
                                                    setDesiredRole(
                                                        row.system_role,
                                                    );
                                                }}
                                            />
                                        </HStack>
                                    }
                                />
                            ))}
                        </List>
                    )}
                    {(cursor || next) && (
                        <HStack gap={2} hAlign="end">
                            <Button
                                label="上一页"
                                variant="secondary"
                                size="sm"
                                isDisabled={!cursor || loading || busy}
                                onClick={() => {
                                    select("");
                                    setQuery("");
                                    setCursors(cursors.slice(0, -1));
                                }}
                            />
                            <Button
                                label="下一页"
                                variant="secondary"
                                size="sm"
                                isDisabled={!next || loading || busy}
                                onClick={() => {
                                    select("");
                                    setQuery("");
                                    setCursors([...cursors, next]);
                                }}
                            />
                        </HStack>
                    )}
                </VStack>
            </Card>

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
                                        {
                                            isOpen: () => creatingRef.current,
                                            set: setCreateError,
                                        },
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
                                        onChange={(next) => {
                                            setUsername(next);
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
                                        onChange={(next) => {
                                            setPassword(next);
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

            <Drawer
                isOpen={Boolean(target && !loading)}
                onOpenChange={(open) => {
                    if (!open && !busy) {
                        setDrawerError("");
                        select("");
                    }
                }}
                side="end"
                width={360}
                label={target ? `${target.username} 的权限` : "权限编辑"}
            >
                {target && (
                    <Layout
                        header={
                            <DrawerHeader
                                title={`${target.username} 的权限`}
                                hasDivider
                                onOpenChange={(open) => {
                                    if (!open && !busy) {
                                        setDrawerError("");
                                        select("");
                                    }
                                }}
                            />
                        }
                        content={
                            <LayoutContent
                                style={{ overscrollBehavior: "contain" }}
                            >
                                <VStack gap={4}>
                                    {drawerError && (
                                        <Banner
                                            data-selectable="true"
                                            status="error"
                                            title="权限更新失败"
                                            description={drawerError}
                                            onDismiss={() => setDrawerError("")}
                                        />
                                    )}
                                    {superAdmin && (
                                        <VStack
                                            as="form"
                                            gap={3}
                                            onSubmit={(event) => {
                                                event.preventDefault();
                                                setDrawerError("");
                                                const targetId = target.user_id;
                                                void change(
                                                    "setSystemRole",
                                                    {
                                                        user_id: targetId,
                                                        system_role:
                                                            desiredRole,
                                                    },
                                                    "系统角色已更新",
                                                    undefined,
                                                    {
                                                        isOpen: () =>
                                                            targetUserIdRef.current ===
                                                            targetId,
                                                        set: setDrawerError,
                                                    },
                                                );
                                            }}
                                        >
                                            <RadioList
                                                label="系统角色"
                                                value={desiredRole}
                                                onChange={(value) =>
                                                    setDesiredRole(
                                                        value as SystemRole,
                                                    )
                                                }
                                            >
                                                {SYSTEM_ROLE_OPTIONS.map(
                                                    ({ value, label }) => (
                                                        <RadioListItem
                                                            key={value}
                                                            value={value}
                                                            label={label}
                                                        />
                                                    ),
                                                )}
                                            </RadioList>
                                            <Button
                                                type="submit"
                                                size="sm"
                                                label="保存系统角色"
                                                variant="primary"
                                                isDisabled={
                                                    busy ||
                                                    desiredRole ===
                                                        target.system_role
                                                }
                                            />
                                        </VStack>
                                    )}
                                    {target.system_role === "super_admin" ? (
                                        <Text size="sm" color="secondary">
                                            超级管理员自动拥有全部应用管理权限。
                                        </Text>
                                    ) : (
                                        <VStack gap={2}>
                                            <Heading level={3}>
                                                应用管理员权限
                                            </Heading>
                                            {applications.map(
                                                ({ id, name }) => {
                                                    const granted =
                                                        target.app_admin_ids?.includes(
                                                            id,
                                                        ) === true;
                                                    return (
                                                        <Switch
                                                            key={id}
                                                            label={`${name}管理员`}
                                                            labelPosition="start"
                                                            labelSpacing="spread"
                                                            value={granted}
                                                            isDisabled={busy}
                                                            onChange={(
                                                                enabled,
                                                            ) => {
                                                                setDrawerError(
                                                                    "",
                                                                );
                                                                const targetId =
                                                                    target.user_id;
                                                                void change(
                                                                    "setAppAdmin",
                                                                    {
                                                                        user_id:
                                                                            targetId,
                                                                        app_id: id,
                                                                        enabled,
                                                                    },
                                                                    `${name}授权已更新`,
                                                                    undefined,
                                                                    {
                                                                        isOpen: () =>
                                                                            targetUserIdRef.current ===
                                                                            targetId,
                                                                        set: setDrawerError,
                                                                    },
                                                                );
                                                            }}
                                                        />
                                                    );
                                                },
                                            )}
                                        </VStack>
                                    )}
                                </VStack>
                            </LayoutContent>
                        }
                    />
                )}
            </Drawer>
        </VStack>
    );
}
