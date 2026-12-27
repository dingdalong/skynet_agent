import { useEffect, useRef, useState } from "react";
import {
    Avatar,
    Banner,
    Button,
    Card,
    CheckboxInput,
    Field,
    FormLayout,
    Heading,
    HStack,
    Icon,
    IconButton,
    Text,
    TextInput,
    VStack,
    useToast,
} from "@astryxdesign/core";
import { useClipboard } from "@astryxdesign/core/hooks";
import type { HostAuthState } from "@skynet/contracts";
import { InfoPopover } from "@skynet/ui";
import {
    CheckIcon,
    ClipboardDocumentIcon,
    EyeIcon,
    EyeSlashIcon,
    GlobeAltIcon,
    UserIcon,
} from "@heroicons/react/24/outline";
import { agentArtwork } from "../../../packages/tokens/artwork";
import {
    formatServerHost,
    parseServerAddress,
    validateLoginInput,
} from "../../../packages/workspace/src/presentation";

type RegistrationStatus = "setup_required" | "open" | "closed";
export type GatewayInput = { url: string; isFixed: boolean };

const BOOTSTRAP_KEY_COMMAND =
    "kubectl -n skynet-agent-core logs deploy/gateway | grep '首次超管注册 key'";

function BootstrapKeyHelp() {
    const showToast = useToast();
    const { copy, isCopied } = useClipboard({
        announce: "已复制查看命令",
    });

    async function handleCopy() {
        const copied = await copy(BOOTSTRAP_KEY_COMMAND);
        if (copied) {
            showToast({
                uniqueID: "copy-bootstrap-key-cmd",
                body: "已复制查看命令",
                type: "info",
                autoHideDuration: 2200,
            });
        } else {
            showToast({
                uniqueID: "copy-bootstrap-key-cmd-error",
                body: "无法写入剪贴板，请手动复制",
                type: "error",
            });
        }
    }

    return (
        <VStack gap={2} width="100%">
            <Text type="supporting" color="secondary">
                通过安装向导部署时，终端已打印带实际上下文与命名空间的命令；也可在服务器终端执行：
            </Text>
            <HStack
                gap={1.5}
                vAlign="center"
                hAlign="between"
                width="100%"
                padding={2}
                style={{
                    borderRadius: "var(--radius-element)",
                    backgroundColor: "var(--color-background-muted)",
                }}
            >
                <Text
                    type="code"
                    data-selectable="true"
                    style={{
                        overflowWrap: "anywhere",
                        flex: 1,
                        minWidth: 0,
                    }}
                >
                    {BOOTSTRAP_KEY_COMMAND}
                </Text>
                <IconButton
                    type="button"
                    label={isCopied ? "已复制查看命令" : "复制查看命令"}
                    tooltip={isCopied ? "已复制" : "复制命令"}
                    variant="ghost"
                    size="sm"
                    icon={
                        <Icon
                            icon={isCopied ? CheckIcon : ClipboardDocumentIcon}
                            size="sm"
                        />
                    }
                    onClick={() => void handleCopy()}
                />
            </HStack>
            <Text type="supporting" color="secondary">
                若使用非默认 kubectl 上下文或自定义项目，请补充 --context
                或替换核心命名空间。
            </Text>
        </VStack>
    );
}

function discoveryMode(
    url: string,
    isFixed: boolean,
): "local" | "remote" | undefined {
    const parsed = parseServerAddress(url, { isFixed });
    if (!parsed.ok) return undefined;
    if (isFixed) return "local";
    // A remote Gateway may require native trust confirmation. Wait for an explicit action.
    return parsed.isSecure ? "remote" : "local";
}

export function Login({
    gateway,
    auth,
    login,
    retryAutoLogin,
    forgetSavedLogin,
    registrationStatus,
}: {
    gateway: GatewayInput;
    auth?: HostAuthState;
    login(
        url: string,
        username: string,
        password: string,
        rememberMe: boolean,
        registrationKey?: string,
    ): Promise<void>;
    retryAutoLogin(): Promise<unknown>;
    forgetSavedLogin(): Promise<unknown>;
    registrationStatus(url: string): Promise<RegistrationStatus>;
}) {
    const [url, setUrl] = useState(
        !gateway.isFixed && auth?.url ? auth.url : gateway.url,
    );
    const [username, setUsername] = useState(auth?.username ?? "");
    const [password, setPassword] = useState("");
    const [rememberMe, setRememberMe] = useState(true);
    const [showPassword, setShowPassword] = useState(false);
    const [registering, setRegistering] = useState(false);
    const [checked, setChecked] = useState<{
        url: string;
        status?: RegistrationStatus;
    }>();
    const [key, setKey] = useState("");
    const [busy, setBusy] = useState(false);
    const [error, setError] = useState("");
    const [fieldErrors, setFieldErrors] = useState<{
        url?: string;
        username?: string;
        password?: string;
        key?: string;
    }>({});
    const urlRef = useRef<HTMLInputElement>(null);
    const usernameRef = useRef<HTMLInputElement>(null);
    const passwordRef = useRef<HTMLInputElement>(null);
    const keyRef = useRef<HTMLInputElement>(null);
    const probe = useRef(Promise.resolve());
    const retrying = auth?.status === "retry";
    const address = url.trim();
    const parsedAddress = parseServerAddress(address, {
        isFixed: gateway.isFixed,
    });
    const normalizedAddress = parsedAddress.ok ? parsedAddress.origin : address;
    const defaultParsed = parseServerAddress(gateway.url, {
        isFixed: gateway.isFixed,
    });
    const defaultOrigin = defaultParsed.ok ? defaultParsed.origin : gateway.url;
    const status =
        checked?.url === normalizedAddress ? checked.status : undefined;
    const needsAdmin = status === "setup_required";
    const registration = needsAdmin || registering;
    const registrationClosed = registration && status === "closed";
    const discovery =
        checked?.url !== normalizedAddress
            ? discoveryMode(address, gateway.isFixed)
            : undefined;
    const checking = !retrying && discovery === "local";
    const connecting = discovery === "remote";
    const action = registration ? "注册账号" : "登录";

    useEffect(() => {
        if (!gateway.isFixed && auth?.url) setUrl(auth.url);
        if (auth?.username) setUsername(auth.username);
    }, [auth?.url, auth?.username, gateway.isFixed]);

    useEffect(() => {
        if (!checking) return;
        let active = true;
        const timer = window.setTimeout(
            () => {
                // The native bridge handles one pre-login operation at a time.
                probe.current = probe.current.then(async () => {
                    if (!active) return;
                    const status = await registrationStatus(
                        normalizedAddress,
                    ).catch(() => undefined);
                    if (active) setChecked({ url: normalizedAddress, status });
                });
            },
            normalizedAddress === defaultOrigin ? 0 : 250,
        );
        return () => {
            active = false;
            window.clearTimeout(timer);
        };
    }, [normalizedAddress, checking, defaultOrigin, registrationStatus]);

    async function checkStatus(url: string) {
        await probe.current;
        const status = await registrationStatus(url);
        setChecked({ url, status });
        return status;
    }

    async function switchMode() {
        setError("");
        setPassword("");
        setShowPassword(false);
        setKey("");
        if (registration) {
            setRegistering(false);
            setFieldErrors({});
            return;
        }
        const check = validateLoginInput(url, username, {
            isFixed: gateway.isFixed,
        });
        if (check.errors.url) {
            setFieldErrors({ url: check.errors.url });
            urlRef.current?.focus();
            return;
        }
        setBusy(true);
        try {
            setFieldErrors({});
            await checkStatus(check.url);
            setRegistering(true);
        } catch (failure) {
            setError(
                failure instanceof Error ? failure.message : String(failure),
            );
        } finally {
            setBusy(false);
        }
    }

    return (
        <VStack
            as="main"
            height="100dvh"
            width="100%"
            gap={0}
            style={{
                backgroundColor: "var(--color-background-body)",
                minHeight: 0,
            }}
        >
            <HStack data-window-drag-region="true" aria-hidden="true" />
            <VStack
                width="100%"
                isScrollable
                style={{
                    flex: 1,
                    minHeight: 0,
                    overscrollBehavior: "contain",
                }}
            >
                <VStack
                    hAlign="center"
                    vAlign="start"
                    width="100%"
                    padding={6}
                    style={{
                        flex: "1 0 auto",
                        paddingTop: "clamp(2rem, 12vh, 5.5rem)",
                        paddingBottom:
                            "max(var(--spacing-6), var(--safe-area-bottom, env(safe-area-inset-bottom, 0px)))",
                        paddingInlineStart:
                            "max(var(--spacing-6), var(--safe-area-left, env(safe-area-inset-left, 0px)))",
                        paddingInlineEnd:
                            "max(var(--spacing-6), var(--safe-area-right, env(safe-area-inset-right, 0px)))",
                    }}
                >
                    <VStack
                        gap={5}
                        hAlign="center"
                        width="100%"
                        style={{ maxWidth: 400 }}
                    >
                        <VStack gap={2} hAlign="center">
                            <HStack
                                as="span"
                                width={48}
                                height={48}
                                align="center"
                                justify="center"
                                aria-hidden="true"
                                data-app-artwork="tile"
                                data-app-artwork-id="agent"
                            >
                                <Avatar
                                    src={agentArtwork}
                                    name="Skynet Agent"
                                    alt=""
                                    size={48}
                                    shape="square"
                                    tooltip={false}
                                />
                            </HStack>
                            <Text weight="bold" size="lg" justify="center">
                                Skynet Agent
                            </Text>
                        </VStack>
                        <Card
                            data-macos-login-card="true"
                            padding={6}
                            width="100%"
                            elevation="low"
                        >
                            {retrying ? (
                                <VStack gap={4} hAlign="stretch">
                                    <VStack gap={1} hAlign="center">
                                        <Heading
                                            level={2}
                                            accessibilityLevel={1}
                                            justify="center"
                                        >
                                            无法自动恢复登录
                                        </Heading>
                                        <Text
                                            color="secondary"
                                            size="sm"
                                            justify="center"
                                            style={{
                                                maxWidth: "100%",
                                                overflowWrap: "anywhere",
                                            }}
                                        >
                                            {auth?.username
                                                ? `已保留 ${auth.username} 的本地登录状态`
                                                : "已保留本地登录状态，网络恢复后可重试"}
                                        </Text>
                                    </VStack>
                                    <Banner
                                        status="warning"
                                        title="暂时无法连接服务器"
                                        description={
                                            error ||
                                            auth?.message ||
                                            "请检查网络或服务器状态后重试。"
                                        }
                                        container="card"
                                        data-selectable="true"
                                    />
                                    {auth?.url && !gateway.isFixed && (
                                        <Text
                                            color="secondary"
                                            size="sm"
                                            justify="center"
                                            data-selectable="true"
                                            style={{
                                                maxWidth: "100%",
                                                overflowWrap: "anywhere",
                                            }}
                                        >
                                            服务器地址 {auth.url}
                                        </Text>
                                    )}
                                    <Button
                                        type="button"
                                        label={
                                            busy ? "正在重连…" : "重试自动登录"
                                        }
                                        variant="primary"
                                        size="lg"
                                        width="100%"
                                        isLoading={busy}
                                        onClick={async () => {
                                            setBusy(true);
                                            setError("");
                                            try {
                                                await retryAutoLogin();
                                            } catch (failure) {
                                                setError(
                                                    failure instanceof Error
                                                        ? failure.message
                                                        : String(failure),
                                                );
                                            } finally {
                                                setBusy(false);
                                            }
                                        }}
                                    />
                                    <Button
                                        type="button"
                                        label="使用其他账号登录"
                                        variant="ghost"
                                        isDisabled={busy}
                                        onClick={async () => {
                                            setBusy(true);
                                            setError("");
                                            try {
                                                await forgetSavedLogin();
                                            } catch (failure) {
                                                setError(
                                                    failure instanceof Error
                                                        ? failure.message
                                                        : String(failure),
                                                );
                                            } finally {
                                                setBusy(false);
                                            }
                                        }}
                                    />
                                </VStack>
                            ) : (
                                <VStack
                                    as="form"
                                    {...{ noValidate: true }}
                                    gap={4}
                                    hAlign="stretch"
                                    onSubmit={async (event) => {
                                        event.preventDefault();
                                        if (
                                            busy ||
                                            checking ||
                                            registrationClosed
                                        )
                                            return;
                                        const check = validateLoginInput(
                                            url,
                                            username,
                                            { isFixed: gateway.isFixed },
                                        );
                                        if (connecting) {
                                            setBusy(true);
                                            setError("");
                                            try {
                                                await checkStatus(check.url);
                                            } catch (failure) {
                                                setError(
                                                    failure instanceof Error
                                                        ? failure.message
                                                        : String(failure),
                                                );
                                            } finally {
                                                setBusy(false);
                                            }
                                            return;
                                        }
                                        const errors: typeof fieldErrors = {
                                            ...check.errors,
                                        };
                                        const passwordBytes =
                                            new TextEncoder().encode(
                                                password,
                                            ).length;
                                        if (
                                            passwordBytes < 6 ||
                                            passwordBytes > 256
                                        )
                                            errors.password =
                                                "密码长度须为 6–256 字节";
                                        if (needsAdmin && !key.trim())
                                            errors.key = "请输入超级管理员 key";
                                        setFieldErrors(errors);
                                        if (
                                            Object.values(errors).some(Boolean)
                                        ) {
                                            if (errors.url)
                                                urlRef.current?.focus();
                                            else if (errors.username)
                                                usernameRef.current?.focus();
                                            else if (errors.password)
                                                passwordRef.current?.focus();
                                            else keyRef.current?.focus();
                                            return;
                                        }
                                        setBusy(true);
                                        setError("");
                                        try {
                                            await probe.current;
                                            await login(
                                                check.url,
                                                check.username,
                                                password,
                                                rememberMe,
                                                registration
                                                    ? key.trim()
                                                    : undefined,
                                            );
                                        } catch (failure) {
                                            setError(
                                                failure instanceof Error
                                                    ? failure.message
                                                    : String(failure),
                                            );
                                            if (needsAdmin) {
                                                const latest =
                                                    await checkStatus(
                                                        check.url,
                                                    ).catch(() => undefined);
                                                if (
                                                    latest &&
                                                    latest !== "setup_required"
                                                ) {
                                                    setRegistering(false);
                                                    setKey("");
                                                }
                                            }
                                        } finally {
                                            setBusy(false);
                                        }
                                    }}
                                >
                                    <VStack gap={1} hAlign="center">
                                        <Heading
                                            level={2}
                                            accessibilityLevel={1}
                                            justify="center"
                                        >
                                            {discovery
                                                ? "连接服务器"
                                                : registration
                                                  ? action
                                                  : "登录"}
                                        </Heading>
                                    </VStack>
                                    {error ? (
                                        <Banner
                                            status="error"
                                            title="账号操作未完成"
                                            description={error}
                                            container="card"
                                            data-selectable="true"
                                        />
                                    ) : auth?.message ? (
                                        <Banner
                                            status="info"
                                            title="请重新登录"
                                            description={auth.message}
                                            container="card"
                                            data-selectable="true"
                                        />
                                    ) : null}
                                    <FormLayout defaultOptionality="required">
                                        {gateway.isFixed ? (
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                                data-selectable="true"
                                                style={{
                                                    maxWidth: "100%",
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                服务器：
                                                {formatServerHost(
                                                    gateway.url,
                                                ) || gateway.url}
                                            </Text>
                                        ) : (
                                            <TextInput
                                                ref={urlRef}
                                                label="服务器地址"
                                                id="gateway-url"
                                                htmlName="url"
                                                type="text"
                                                inputMode="url"
                                                enterKeyHint={
                                                    connecting ? "go" : "next"
                                                }
                                                size="lg"
                                                isRequired
                                                isDisabled={busy}
                                                value={url}
                                                placeholder={gateway.url}
                                                description="输入域名或 https:// 地址"
                                                labelTooltip="本机地址默认明文连接，请仅连接你信任的服务器"
                                                startIcon={GlobeAltIcon}
                                                status={
                                                    fieldErrors.url
                                                        ? {
                                                              type: "error",
                                                              message:
                                                                  fieldErrors.url,
                                                          }
                                                        : undefined
                                                }
                                                onChange={(next) => {
                                                    setUrl(next);
                                                    setKey("");
                                                    setRegistering(false);
                                                    const nextTrimmed =
                                                        next.trim();
                                                    const nextParsed =
                                                        parseServerAddress(
                                                            nextTrimmed,
                                                            {
                                                                isFixed:
                                                                    gateway.isFixed,
                                                            },
                                                        );
                                                    const nextKey =
                                                        nextParsed.ok
                                                            ? nextParsed.origin
                                                            : nextTrimmed;
                                                    if (
                                                        nextKey !==
                                                        normalizedAddress
                                                    ) {
                                                        setChecked(undefined);
                                                        setError("");
                                                        setFieldErrors(
                                                            (prev) => ({
                                                                ...prev,
                                                                url: undefined,
                                                                key: undefined,
                                                            }),
                                                        );
                                                    }
                                                }}
                                                autoCapitalize="none"
                                                hasAutoCorrect={false}
                                                hasSpellCheck={false}
                                            />
                                        )}
                                        {discovery ? null : registrationClosed ? (
                                            <Banner
                                                status="info"
                                                title="服务器未开放注册"
                                                description="请联系管理员创建账号，或使用已有账号登录。"
                                            />
                                        ) : (
                                            <>
                                                <TextInput
                                                    ref={usernameRef}
                                                    label="用户名"
                                                    isRequired
                                                    isDisabled={busy}
                                                    id="gateway-username"
                                                    htmlName="username"
                                                    enterKeyHint="next"
                                                    size="lg"
                                                    value={username}
                                                    placeholder="输入用户名"
                                                    startIcon={UserIcon}
                                                    status={
                                                        fieldErrors.username
                                                            ? {
                                                                  type: "error",
                                                                  message:
                                                                      fieldErrors.username,
                                                              }
                                                            : undefined
                                                    }
                                                    onChange={(next) => {
                                                        setUsername(next);
                                                        if (
                                                            fieldErrors.username
                                                        )
                                                            setFieldErrors(
                                                                (prev) => ({
                                                                    ...prev,
                                                                    username:
                                                                        undefined,
                                                                }),
                                                            );
                                                    }}
                                                    autoComplete="username"
                                                    autoCapitalize="none"
                                                    hasAutoCorrect={false}
                                                    hasSpellCheck={false}
                                                />
                                                <Field
                                                    label="密码"
                                                    inputID="gateway-password"
                                                    isRequired
                                                    isDisabled={busy}
                                                    status={
                                                        fieldErrors.password
                                                            ? {
                                                                  type: "error",
                                                                  message:
                                                                      fieldErrors.password,
                                                              }
                                                            : undefined
                                                    }
                                                >
                                                    <HStack
                                                        width="100%"
                                                        vAlign="center"
                                                        style={{
                                                            position:
                                                                "relative",
                                                        }}
                                                    >
                                                        <TextInput
                                                            ref={passwordRef}
                                                            id="gateway-password"
                                                            htmlName="password"
                                                            label="密码"
                                                            isLabelHidden
                                                            isRequired
                                                            isDisabled={busy}
                                                            type={
                                                                showPassword
                                                                    ? "text"
                                                                    : "password"
                                                            }
                                                            size="lg"
                                                            width="100%"
                                                            controlStyle={{
                                                                paddingInlineEnd:
                                                                    "var(--spacing-10)",
                                                            }}
                                                            status={
                                                                fieldErrors.password
                                                                    ? {
                                                                          type: "error",
                                                                          message:
                                                                              "",
                                                                      }
                                                                    : undefined
                                                            }
                                                            value={password}
                                                            onChange={(
                                                                next,
                                                            ) => {
                                                                setPassword(
                                                                    next,
                                                                );
                                                                setFieldErrors(
                                                                    (prev) => ({
                                                                        ...prev,
                                                                        password:
                                                                            undefined,
                                                                    }),
                                                                );
                                                            }}
                                                            autoComplete={
                                                                registration
                                                                    ? "new-password"
                                                                    : "current-password"
                                                            }
                                                            enterKeyHint={
                                                                needsAdmin
                                                                    ? "next"
                                                                    : "go"
                                                            }
                                                            autoCapitalize="none"
                                                            hasAutoCorrect={
                                                                false
                                                            }
                                                            hasSpellCheck={
                                                                false
                                                            }
                                                        />
                                                        <IconButton
                                                            type="button"
                                                            label={
                                                                showPassword
                                                                    ? "隐藏密码"
                                                                    : "显示密码"
                                                            }
                                                            tooltip={
                                                                showPassword
                                                                    ? "隐藏密码"
                                                                    : "显示密码"
                                                            }
                                                            aria-pressed={
                                                                showPassword
                                                            }
                                                            variant="ghost"
                                                            size="sm"
                                                            isDisabled={busy}
                                                            style={{
                                                                position:
                                                                    "absolute",
                                                                insetInlineEnd:
                                                                    "var(--spacing-1)",
                                                                top: "50%",
                                                                transform:
                                                                    "translateY(-50%)",
                                                                zIndex: 1,
                                                            }}
                                                            icon={
                                                                <Icon
                                                                    icon={
                                                                        showPassword
                                                                            ? EyeSlashIcon
                                                                            : EyeIcon
                                                                    }
                                                                    size="sm"
                                                                />
                                                            }
                                                            onClick={() =>
                                                                setShowPassword(
                                                                    !showPassword,
                                                                )
                                                            }
                                                        />
                                                    </HStack>
                                                </Field>
                                                {needsAdmin && (
                                                    <VStack gap={1}>
                                                        <TextInput
                                                            ref={keyRef}
                                                            id="gateway-bootstrap-key"
                                                            htmlName="bootstrap-key"
                                                            label="超级管理员 key"
                                                            aria-describedby="gateway-bootstrap-key-hint"
                                                            isRequired
                                                            isDisabled={busy}
                                                            type="password"
                                                            value={key}
                                                            onChange={(
                                                                next,
                                                            ) => {
                                                                setKey(next);
                                                                setFieldErrors(
                                                                    (prev) => ({
                                                                        ...prev,
                                                                        key: undefined,
                                                                    }),
                                                                );
                                                            }}
                                                            autoComplete="one-time-code"
                                                            enterKeyHint="go"
                                                            hasAutoCorrect={
                                                                false
                                                            }
                                                            autoCapitalize="none"
                                                            status={
                                                                fieldErrors.key
                                                                    ? {
                                                                          type: "error",
                                                                          message:
                                                                              fieldErrors.key,
                                                                      }
                                                                    : undefined
                                                            }
                                                        />
                                                        <HStack
                                                            gap={1}
                                                            vAlign="center"
                                                            width="100%"
                                                        >
                                                            <Text
                                                                id="gateway-bootstrap-key-hint"
                                                                color="secondary"
                                                                size="sm"
                                                            >
                                                                在 Gateway
                                                                启动日志中查找「首次超管注册
                                                                key」。
                                                            </Text>
                                                            <InfoPopover
                                                                label="获取超级管理员 key 方法"
                                                                title="获取首次超管注册 key"
                                                                placement="above"
                                                                width={320}
                                                            >
                                                                <BootstrapKeyHelp />
                                                            </InfoPopover>
                                                        </HStack>
                                                    </VStack>
                                                )}
                                                <HStack
                                                    gap={1}
                                                    vAlign="center"
                                                    width="100%"
                                                >
                                                    <CheckboxInput
                                                        label="保持登录状态"
                                                        htmlName="remember-me"
                                                        isOptional
                                                        isDisabled={busy}
                                                        value={rememberMe}
                                                        onChange={(checked) =>
                                                            setRememberMe(
                                                                checked,
                                                            )
                                                        }
                                                    />
                                                    <InfoPopover
                                                        label="保持登录状态说明"
                                                        placement="above"
                                                    >
                                                        连续 7
                                                        天未使用，或登录满 30
                                                        天后，再次连接需重新登录。
                                                    </InfoPopover>
                                                </HStack>
                                            </>
                                        )}
                                    </FormLayout>
                                    {!registrationClosed && (
                                        <Button
                                            type="submit"
                                            label={
                                                checking
                                                    ? "正在检查…"
                                                    : busy
                                                      ? "正在连接…"
                                                      : connecting
                                                        ? "连接服务器"
                                                        : action
                                            }
                                            variant="primary"
                                            size="lg"
                                            width="100%"
                                            isLoading={busy || checking}
                                            isDisabled={busy || checking}
                                        />
                                    )}
                                    {!discovery && !needsAdmin && (
                                        <Button
                                            type="button"
                                            label={
                                                registration
                                                    ? "返回登录"
                                                    : "注册账号"
                                            }
                                            variant="ghost"
                                            onClick={() => void switchMode()}
                                            isDisabled={busy}
                                        />
                                    )}
                                </VStack>
                            )}
                        </Card>
                    </VStack>
                </VStack>
            </VStack>
        </VStack>
    );
}
