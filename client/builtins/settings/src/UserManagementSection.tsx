import { useEffect, useState } from "react";
import {
    Banner,
    Button,
    FormLayout,
    Heading,
    HStack,
    List,
    ListItem,
    RadioList,
    RadioListItem,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import { request } from "@skynet/app-sdk";
import type { Json, SystemRole } from "@skynet/contracts";

type Account = {
    user_id: string;
    username: string;
    system_role: SystemRole;
    app_admin_ids?: string[];
};

const labels: Record<SystemRole, string> = {
    user: "普通用户",
    admin: "普通系统管理员",
    super_admin: "超级管理员",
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
    const [registrationOpen, setRegistrationOpen] = useState(false);
    const [refresh, setRefresh] = useState(0);
    const [busy, setBusy] = useState(false);
    const [loading, setLoading] = useState(true);
    const [error, setError] = useState("");
    const [feedback, setFeedback] = useState("");
    const superAdmin = role === "super_admin";
    const cursor = cursors.at(-1) ?? "";
    const target = page.find(({ user_id }) => selected === user_id);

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

    async function change(
        operation: string,
        input: Record<string, Json>,
        message: string,
        done?: () => void,
    ) {
        if (busy || loading) return;
        setBusy(true);
        setError("");
        setFeedback("");
        try {
            await request(`user-management.${operation}`, input);
            done?.();
            setFeedback(message);
            setRefresh((value) => value + 1);
        } catch (reason) {
            setError(reason instanceof Error ? reason.message : String(reason));
        } finally {
            setBusy(false);
        }
    }

    function dismissCreate() {
        setCreating(false);
        setUsername("");
        setPassword("");
    }

    return (
        <VStack gap={4} width="100%" aria-busy={loading || busy}>
            {superAdmin &&
                (loading ? null : (
                    <VStack gap={2}>
                        <Heading level={2}>公开注册</Heading>
                        <Text color="secondary">
                            {registrationOpen
                                ? "已开放。新用户可自行注册普通账号。"
                                : "已关闭。系统管理员仍可创建普通账号。"}
                        </Text>
                        <Button
                            variant="secondary"
                            label={
                                registrationOpen
                                    ? "关闭公开注册"
                                    : "开放公开注册"
                            }
                            isDisabled={busy}
                            onClick={() =>
                                void change(
                                    "setRegistration",
                                    { enabled: !registrationOpen },
                                    "公开注册设置已更新",
                                )
                            }
                        />
                    </VStack>
                ))}
            <HStack wrap="wrap" hAlign="between" vAlign="center" gap={2}>
                <Heading level={2}>账号</Heading>
                <HStack gap={2}>
                    <Button
                        label="刷新账号"
                        variant="ghost"
                        isDisabled={busy || loading}
                        onClick={() => setRefresh((value) => value + 1)}
                    />
                    <Button
                        label={creating ? "取消创建" : "创建普通账号"}
                        variant="secondary"
                        isDisabled={busy}
                        onClick={() =>
                            creating ? dismissCreate() : setCreating(true)
                        }
                    />
                </HStack>
            </HStack>
            {creating && (
                <VStack
                    as="form"
                    gap={2}
                    onSubmit={(event) => {
                        event.preventDefault();
                        const bytes = new TextEncoder().encode(password).length;
                        if (bytes < 6 || bytes > 256) {
                            setError("密码长度须为 6–256 字节");
                            return;
                        }
                        void change(
                            "create",
                            { username, password },
                            "普通账号已创建",
                            dismissCreate,
                        );
                    }}
                >
                    <FormLayout defaultOptionality="required">
                        <TextInput
                            label="用户名"
                            value={username}
                            onChange={setUsername}
                            htmlName="username"
                            autoComplete="off"
                            autoCapitalize="none"
                            hasAutoCorrect={false}
                            hasSpellCheck={false}
                            isRequired
                        />
                        <TextInput
                            label="初始密码"
                            type="password"
                            value={password}
                            onChange={setPassword}
                            htmlName="new-password"
                            autoComplete="new-password"
                            isRequired
                            description="使用 6–256 字节的密码，创建后请私下交给用户。"
                        />
                    </FormLayout>
                    <Button
                        type="submit"
                        label="创建账号"
                        isDisabled={busy || loading}
                    />
                </VStack>
            )}
            {error && (
                <Banner
                    status="error"
                    title="用户管理操作未完成"
                    description={error}
                />
            )}
            {feedback && <Text role="status">{feedback}</Text>}
            {loading && <Text role="status">正在读取账号…</Text>}
            {!loading && !page.length && !error && (
                <Text color="secondary">没有可管理的账号。</Text>
            )}
            {page.length > 0 && (
                <List aria-label="可管理的账号" hasDividers edge="flush">
                    {page.map((row) => (
                        <ListItem
                            key={row.user_id}
                            label={row.username}
                            description={`${labels[row.system_role]} · ${
                                row.system_role === "super_admin"
                                    ? "全部应用"
                                    : applications
                                          .filter(({ id }) =>
                                              row.app_admin_ids?.includes(id),
                                          )
                                          .map(({ name }) => name)
                                          .join("、") || "未授予应用权限"
                            }`}
                            endContent={
                                <Button
                                    variant="ghost"
                                    size="sm"
                                    label={`管理 ${row.username}`}
                                    isDisabled={busy || loading}
                                    onClick={() => {
                                        select(row.user_id);
                                        setDesiredRole(row.system_role);
                                    }}
                                />
                            }
                        />
                    ))}
                </List>
            )}
            {(cursor || next) && (
                <HStack gap={2}>
                    <Button
                        label="上一页"
                        variant="secondary"
                        isDisabled={!cursor || loading || busy}
                        onClick={() => {
                            select("");
                            setCursors(cursors.slice(0, -1));
                        }}
                    />
                    <Button
                        label="下一页"
                        variant="secondary"
                        isDisabled={!next || loading || busy}
                        onClick={() => {
                            select("");
                            setCursors([...cursors, next]);
                        }}
                    />
                </HStack>
            )}
            {target && !loading && (
                <VStack gap={3}>
                    <HStack gap={2} wrap="wrap" hAlign="between">
                        <Heading level={2}>{target.username} 的权限</Heading>
                        <Button
                            label="关闭权限编辑"
                            variant="ghost"
                            onClick={() => select("")}
                        />
                    </HStack>
                    {superAdmin && (
                        <VStack
                            as="form"
                            gap={2}
                            onSubmit={(event) => {
                                event.preventDefault();
                                void change(
                                    "setSystemRole",
                                    {
                                        user_id: target.user_id,
                                        system_role: desiredRole,
                                    },
                                    "系统角色已更新",
                                );
                            }}
                        >
                            <RadioList
                                label="系统角色"
                                value={desiredRole}
                                onChange={(value) =>
                                    setDesiredRole(value as SystemRole)
                                }
                            >
                                {Object.entries(labels).map(([id, label]) => (
                                    <RadioListItem
                                        key={id}
                                        value={id}
                                        label={label}
                                    />
                                ))}
                            </RadioList>
                            <Button
                                type="submit"
                                label="保存系统角色"
                                isDisabled={
                                    busy || desiredRole === target.system_role
                                }
                            />
                        </VStack>
                    )}
                    {target.system_role === "super_admin" ? (
                        <Text color="secondary">
                            超级管理员自动拥有所有子应用的管理员权限。
                        </Text>
                    ) : (
                        <List aria-label="子应用授权" hasDividers edge="flush">
                            {applications.map(({ id, name }) => {
                                const granted =
                                    target.app_admin_ids?.includes(id) === true;
                                return (
                                    <ListItem
                                        key={id}
                                        label={name}
                                        description={
                                            granted ? "已授权" : "未授权"
                                        }
                                        endContent={
                                            <Button
                                                size="sm"
                                                variant="secondary"
                                                isDisabled={busy}
                                                label={`${granted ? "收回" : "授予"}${name}管理员`}
                                                onClick={() =>
                                                    void change(
                                                        "setAppAdmin",
                                                        {
                                                            user_id:
                                                                target.user_id,
                                                            app_id: id,
                                                            enabled: !granted,
                                                        },
                                                        `${name}授权已更新`,
                                                    )
                                                }
                                            />
                                        }
                                    />
                                );
                            })}
                        </List>
                    )}
                </VStack>
            )}
        </VStack>
    );
}
