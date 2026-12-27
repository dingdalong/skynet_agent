import { useEffect, useMemo, useState } from "react";
import {
    AlertDialog,
    Badge,
    Banner,
    Button,
    Card,
    Divider,
    HStack,
    Icon,
    IconButton,
    Link,
    MetadataList,
    MetadataListItem,
    SegmentedControl,
    SegmentedControlItem,
    Spinner,
    Text,
    TextArea,
    TextInput,
    VStack,
    useClipboard,
    useToast,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    ArrowRightOnRectangleIcon,
    ClipboardDocumentIcon,
    ExclamationTriangleIcon,
    ShieldCheckIcon,
} from "@heroicons/react/24/outline";
import {
    isCliAuthRequestPending,
    utf8ByteLength,
} from "@skynet/agent-client/selectors";
import type {
    AgentState,
    CliAuthFlowState,
    CliAuthKernelStatus,
    ExternalKernelType,
} from "@skynet/agent-client/types";
import { InfoPopover } from "@skynet/ui";
import { AgentSectionGroup } from "./AgentSurface";
import type { Send } from "./Composer";
import { formatFileMtime, parseSafeHttpUrl } from "./format";

const MAX_API_KEY_BYTES = 512;
const MAX_ADC_JSON_BYTES = 65536;
const MAX_CALLBACK_CODE_BYTES = 4096;

export function cliAuthStatusMeta(status?: string): {
    label: string;
    variant: "success" | "warning" | "error" | "info" | "neutral";
} {
    switch (status) {
        case "authorized":
            return { label: "已授权", variant: "success" };
        case "pending_login":
            return { label: "登录中", variant: "info" };
        case "expired":
            return { label: "授权已过期", variant: "warning" };
        case "locked_unconfirmed":
            return { label: "旧沙盒未确认", variant: "error" };
        default:
            return { label: "未授权", variant: "neutral" };
    }
}

export function formatCliAuthMode(mode?: string): string {
    switch (mode) {
        case "oauth":
            return "OAuth 账号登录";
        case "api_key":
            return "API Key";
        case "adc":
            return "GCP ADC 凭据";
        default:
            return "未配置";
    }
}

export function validateApiKeyInput(raw: string): string {
    const trimmed = raw.trim();
    if (!trimmed) return "请输入 OpenAI API Key";
    if (/[\r\n\u0000-\u001f\u007f]/.test(trimmed)) {
        return "API Key 不能包含换行或控制字符";
    }
    if (utf8ByteLength(trimmed) > MAX_API_KEY_BYTES) {
        return "API Key 长度超出上限（最多 512 字节）";
    }
    return "";
}

export function validateAdcJsonInput(raw: string): string {
    const trimmed = raw.trim();
    if (!trimmed) return "请粘贴完整的 GCP ADC JSON 凭据";
    if (utf8ByteLength(trimmed) > MAX_ADC_JSON_BYTES) {
        return "ADC JSON 超出上限（最多 64 KiB）";
    }
    try {
        const parsed: unknown = JSON.parse(trimmed);
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
            return "ADC 凭据必须是合法的 JSON 对象";
        }
    } catch {
        return "ADC JSON 格式无效，请检查后重试";
    }
    return "";
}

export function validateCallbackCodeInput(raw: string): string {
    const trimmed = raw.trim();
    if (!trimmed) return "请粘贴浏览器回调显示的授权码";
    if (/[\r\n\u0000-\u001f\u007f]/.test(trimmed)) {
        return "授权码不能包含换行或控制字符";
    }
    if (utf8ByteLength(trimmed) > MAX_CALLBACK_CODE_BYTES) {
        return "授权码长度超出上限";
    }
    return "";
}

function emptyKernelView(kernelType: ExternalKernelType): CliAuthKernelStatus {
    return {
        kernel_type: kernelType,
        authorized: false,
        auth_mode: "",
        account_label: "",
        status: "unauthorized",
        message: "",
        updated_at: 0,
        models: [],
        default_model_id: "",
        busy: false,
        active_exec: null,
        quota_summary: "",
    };
}

function KernelAuthSection({
    kernelType,
    title,
    infoText,
    status,
    flow,
    errorMessage,
    noticeMessage,
    online,
    pending,
    send,
}: {
    kernelType: ExternalKernelType;
    title: string;
    infoText: string;
    status: CliAuthKernelStatus;
    flow?: CliAuthFlowState;
    errorMessage: string;
    noticeMessage: string;
    online: boolean;
    pending: boolean;
    send: Send;
}) {
    const showToast = useToast();
    const { copy } = useClipboard({ announce: "已复制" });

    const [agyMode, setAgyMode] = useState<"oauth" | "adc">("oauth");
    const [codexMode, setCodexMode] = useState<"oauth" | "api_key">("oauth");
    const [apiKey, setApiKey] = useState("");
    const [apiKeyBlurred, setApiKeyBlurred] = useState(false);
    const [apiKeySubmitted, setApiKeySubmitted] = useState(false);
    const [adcJson, setAdcJson] = useState("");
    const [adcBlurred, setAdcBlurred] = useState(false);
    const [adcSubmitted, setAdcSubmitted] = useState(false);
    const [callbackCode, setCallbackCode] = useState("");
    const [codeBlurred, setCodeBlurred] = useState(false);
    const [codeSubmitted, setCodeSubmitted] = useState(false);
    const [logoutOpen, setLogoutOpen] = useState(false);

    const badgeMeta = cliAuthStatusMeta(status.status);
    const isLocked = status.status === "locked_unconfirmed";
    const hasPendingFlow = Boolean(
        flow && flow.flow_id && flow.flow_state === "pending",
    );
    const safeVerificationUrl = useMemo(
        () => parseSafeHttpUrl(flow?.verification_url),
        [flow?.verification_url],
    );

    const apiKeyError = useMemo(() => validateApiKeyInput(apiKey), [apiKey]);
    const adcError = useMemo(() => validateAdcJsonInput(adcJson), [adcJson]);
    const codeError = useMemo(
        () => validateCallbackCodeInput(callbackCode),
        [callbackCode],
    );

    const showApiKeyError =
        (apiKeySubmitted || (apiKeyBlurred && apiKey.length > 0)) &&
        Boolean(apiKeyError);
    const showAdcError =
        (adcSubmitted || (adcBlurred && adcJson.length > 0)) &&
        Boolean(adcError);
    const showCodeError =
        (codeSubmitted || (codeBlurred && callbackCode.length > 0)) &&
        Boolean(codeError);

    const modelsCount = status.models?.length ?? 0;
    const updatedLabel =
        status.updated_at > 0
            ? formatFileMtime(Math.floor(status.updated_at / 1000))
            : "尚未同步";

    const copyText = (text: string, label: string) => {
        void copy(text).then((ok) => {
            showToast({
                uniqueID: `cli-auth-copy-${kernelType}`,
                body: ok ? `已复制${label}` : `无法复制${label}，请手动选择`,
                type: ok ? "info" : "error",
                autoHideDuration: 2200,
            });
        });
    };

    const submitApiKey = () => {
        setApiKeySubmitted(true);
        if (apiKeyError) return;
        const secret = apiKey.trim();
        setApiKey("");
        setApiKeyBlurred(false);
        setApiKeySubmitted(false);
        void send("cli_auth.start", {
            kernel_type: "codex",
            auth_mode: "api_key",
            api_key: secret,
        });
    };

    const submitAdcJson = () => {
        setAdcSubmitted(true);
        if (adcError) return;
        const secret = adcJson.trim();
        setAdcJson("");
        setAdcBlurred(false);
        setAdcSubmitted(false);
        void send("cli_auth.start", {
            kernel_type: "agy",
            auth_mode: "adc",
            adc_json: secret,
        });
    };

    const submitCallbackCode = () => {
        if (!flow?.flow_id) return;
        setCodeSubmitted(true);
        if (codeError) return;
        const code = callbackCode.trim();
        setCallbackCode("");
        setCodeBlurred(false);
        setCodeSubmitted(false);
        void send("cli_auth.submitCode", {
            kernel_type: kernelType,
            flow_id: flow.flow_id,
            code,
        });
    };

    return (
        <>
            <AgentSectionGroup
                title={title}
                badge={
                    <HStack gap={1.5} vAlign="center">
                        <Badge
                            variant={badgeMeta.variant}
                            label={badgeMeta.label}
                        />
                        {status.busy && <Badge variant="info" label="执行中" />}
                    </HStack>
                }
                info={
                    <InfoPopover label={`${title} 隔离与凭据说明`}>
                        {infoText}
                    </InfoPopover>
                }
                endContent={
                    <HStack gap={1.5} vAlign="center">
                        <IconButton
                            data-cli-auth-refresh={kernelType}
                            label={`刷新 ${title} 授权状态`}
                            tooltip={
                                status.busy
                                    ? "引擎正在执行中，点击将提示当前占用"
                                    : "手动刷新授权与模型列表"
                            }
                            size="sm"
                            variant="ghost"
                            icon={
                                <Icon
                                    icon={ArrowPathIcon}
                                    size="sm"
                                    className={
                                        pending ? "skynet-spin" : undefined
                                    }
                                />
                            }
                            isDisabled={!online || pending || isLocked}
                            onClick={() =>
                                void send("cli_auth.refresh", {
                                    kernel_type: kernelType,
                                })
                            }
                        />
                        {(status.authorized || status.status === "expired") && (
                            <Button
                                data-cli-auth-logout={kernelType}
                                label="退出登录"
                                size="sm"
                                variant="ghost"
                                icon={
                                    <Icon
                                        icon={ArrowRightOnRectangleIcon}
                                        size="sm"
                                    />
                                }
                                isDisabled={!online || pending || isLocked}
                                onClick={() => setLogoutOpen(true)}
                            />
                        )}
                    </HStack>
                }
            >
                <VStack
                    gap={3}
                    width="100%"
                    data-cli-auth-kernel={kernelType}
                    data-cli-auth-status={status.status}
                >
                    {isLocked && (
                        <Banner
                            status="error"
                            collapsible={false}
                            title="旧沙盒退出状态未确认，已暂停 Codex 调用"
                            description={
                                status.message ||
                                "为保护同账号 OAuth 凭据不被并发损坏，必须确认旧沙盒彻底销毁后才能解除锁定。"
                            }
                            data-cli-auth-lock-banner="true"
                            endContent={
                                <Button
                                    data-cli-auth-recover-lock="true"
                                    label="重新检查并销毁旧沙盒"
                                    variant="primary"
                                    size="sm"
                                    isLoading={pending}
                                    isDisabled={!online || pending}
                                    onClick={() =>
                                        void send("cli_auth.recoverLock", {
                                            kernel_type: "codex",
                                        })
                                    }
                                />
                            }
                        >
                            {status.active_exec && (
                                <MetadataList
                                    label={{ position: "start", width: "6em" }}
                                >
                                    <MetadataListItem label="执行状态">
                                        <Text type="code">
                                            {status.active_exec.state}
                                        </Text>
                                    </MetadataListItem>
                                    {status.active_exec.pod_name && (
                                        <MetadataListItem label="旧沙盒实例">
                                            <Text
                                                type="code"
                                                style={{
                                                    overflowWrap: "anywhere",
                                                }}
                                            >
                                                {status.active_exec.pod_name}
                                            </Text>
                                        </MetadataListItem>
                                    )}
                                    {status.active_exec.template_name && (
                                        <MetadataListItem label="沙盒模板">
                                            <Text type="code">
                                                {
                                                    status.active_exec
                                                        .template_name
                                                }
                                            </Text>
                                        </MetadataListItem>
                                    )}
                                </MetadataList>
                            )}
                        </Banner>
                    )}

                    {status.busy && (
                        <Banner
                            status="info"
                            title="当前引擎正在执行任务"
                            description="执行期间将拒绝刷新与登出操作，请等待当前任务完成或手动停止后再调整授权。"
                        />
                    )}

                    {errorMessage && (
                        <Banner
                            status="error"
                            title="授权操作未完成"
                            description={errorMessage}
                            data-selectable="true"
                        />
                    )}

                    {noticeMessage && (
                        <Text role="status" type="supporting" color="secondary">
                            {noticeMessage}
                        </Text>
                    )}

                    <MetadataList label={{ position: "start", width: "6em" }}>
                        <MetadataListItem label="授权方式">
                            <Text>{formatCliAuthMode(status.auth_mode)}</Text>
                        </MetadataListItem>
                        {status.account_label && (
                            <MetadataListItem label="账号标识">
                                <Text style={{ overflowWrap: "anywhere" }}>
                                    {status.account_label}
                                </Text>
                            </MetadataListItem>
                        )}
                        <MetadataListItem label="可用模型">
                            <Text hasTabularNumbers>
                                {modelsCount > 0
                                    ? `${modelsCount.toLocaleString("zh-CN")} 个${status.default_model_id ? `（默认 ${status.default_model_id}）` : ""}`
                                    : status.authorized
                                      ? "已授权（点击右上角刷新同步清单）"
                                      : "授权后自动拉取"}
                            </Text>
                        </MetadataListItem>
                        {status.quota_summary && (
                            <MetadataListItem label="配额摘要">
                                <Text style={{ overflowWrap: "anywhere" }}>
                                    {status.quota_summary}
                                </Text>
                            </MetadataListItem>
                        )}
                        <MetadataListItem label="上次同步">
                            <Text hasTabularNumbers>{updatedLabel}</Text>
                        </MetadataListItem>
                    </MetadataList>

                    {!isLocked && hasPendingFlow && flow && (
                        <>
                            <Divider variant="subtle" />
                            <Card
                                variant="muted"
                                padding={3}
                                width="100%"
                                data-cli-auth-flow={kernelType}
                            >
                                <VStack gap={3} width="100%">
                                    <HStack
                                        hAlign="between"
                                        vAlign="start"
                                        gap={2}
                                        wrap="wrap"
                                        width="100%"
                                    >
                                        <HStack gap={2} vAlign="center">
                                            <Spinner
                                                size="sm"
                                                aria-label="等待完成浏览器授权"
                                            />
                                            <Text weight="semibold">
                                                {flow.needs_callback_code
                                                    ? "第一步：打开链接登录并复制回调授权码"
                                                    : "等待浏览器完成设备码授权"}
                                            </Text>
                                        </HStack>
                                        <Button
                                            label="取消登录"
                                            size="sm"
                                            variant="ghost"
                                            isDisabled={!online || pending}
                                            onClick={() =>
                                                void send("cli_auth.cancel", {
                                                    kernel_type: kernelType,
                                                    flow_id: flow.flow_id,
                                                })
                                            }
                                        />
                                    </HStack>

                                    {safeVerificationUrl ? (
                                        <VStack gap={1.5} width="100%">
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                请在浏览器打开以下官方授权页面：
                                            </Text>
                                            <HStack
                                                gap={2}
                                                vAlign="center"
                                                wrap="wrap"
                                                width="100%"
                                            >
                                                <Link
                                                    href={
                                                        safeVerificationUrl.href
                                                    }
                                                    isExternalLink
                                                    hasUnderline
                                                    style={{
                                                        overflowWrap:
                                                            "anywhere",
                                                    }}
                                                >
                                                    {safeVerificationUrl.href}
                                                </Link>
                                                <Button
                                                    label="复制链接"
                                                    size="sm"
                                                    variant="secondary"
                                                    icon={
                                                        <Icon
                                                            icon={
                                                                ClipboardDocumentIcon
                                                            }
                                                            size="sm"
                                                        />
                                                    }
                                                    onClick={() =>
                                                        copyText(
                                                            safeVerificationUrl.href,
                                                            "授权链接",
                                                        )
                                                    }
                                                />
                                            </HStack>
                                        </VStack>
                                    ) : (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            正在获取官方授权链接，请稍候…
                                        </Text>
                                    )}

                                    {flow.user_code && (
                                        <HStack
                                            gap={2}
                                            vAlign="center"
                                            wrap="wrap"
                                            width="100%"
                                        >
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                一次性设备码：
                                            </Text>
                                            <Text
                                                type="code"
                                                weight="semibold"
                                                data-selectable="true"
                                                data-cli-auth-user-code="true"
                                            >
                                                {flow.user_code}
                                            </Text>
                                            <Button
                                                label="复制设备码"
                                                size="sm"
                                                variant="secondary"
                                                icon={
                                                    <Icon
                                                        icon={
                                                            ClipboardDocumentIcon
                                                        }
                                                        size="sm"
                                                    />
                                                }
                                                onClick={() =>
                                                    copyText(
                                                        flow.user_code,
                                                        "设备码",
                                                    )
                                                }
                                            />
                                        </HStack>
                                    )}

                                    {flow.needs_callback_code && (
                                        <VStack
                                            gap={2}
                                            width="100%"
                                            onBlurCapture={() =>
                                                setCodeBlurred(true)
                                            }
                                        >
                                            <TextInput
                                                label="浏览器回调授权码"
                                                description="完成 Google 登录后，将页面返回的授权码完整粘贴到此处"
                                                placeholder="粘贴授权码…"
                                                value={callbackCode}
                                                autoComplete="off"
                                                autoCapitalize="none"
                                                hasAutoCorrect={false}
                                                hasSpellCheck={false}
                                                enterKeyHint="done"
                                                isDisabled={!online || pending}
                                                status={
                                                    showCodeError
                                                        ? {
                                                              type: "error",
                                                              message:
                                                                  codeError,
                                                          }
                                                        : undefined
                                                }
                                                onChange={(value) => {
                                                    setCallbackCode(value);
                                                    if (codeSubmitted)
                                                        setCodeSubmitted(false);
                                                }}
                                                onEnter={submitCallbackCode}
                                            />
                                            <HStack hAlign="end" width="100%">
                                                <Button
                                                    label="提交授权码"
                                                    variant="primary"
                                                    size="sm"
                                                    isLoading={pending}
                                                    isDisabled={
                                                        !online || pending
                                                    }
                                                    onClick={submitCallbackCode}
                                                />
                                            </HStack>
                                        </VStack>
                                    )}
                                </VStack>
                            </Card>
                        </>
                    )}

                    {!isLocked && !hasPendingFlow && (
                        <>
                            <Divider variant="subtle" />
                            {kernelType === "agy" ? (
                                <VStack gap={3} width="100%">
                                    <HStack
                                        hAlign="between"
                                        vAlign="center"
                                        gap={2}
                                        wrap="wrap"
                                        width="100%"
                                    >
                                        <SegmentedControl
                                            label="Antigravity 授权方式"
                                            size="sm"
                                            value={agyMode}
                                            onChange={(value) =>
                                                setAgyMode(
                                                    value as "oauth" | "adc",
                                                )
                                            }
                                        >
                                            <SegmentedControlItem
                                                value="oauth"
                                                label="Google 账号登录"
                                            />
                                            <SegmentedControlItem
                                                value="adc"
                                                label="GCP ADC 凭据"
                                            />
                                        </SegmentedControl>
                                        {agyMode === "oauth" && (
                                            <Button
                                                data-cli-auth-start="agy-oauth"
                                                label={
                                                    status.authorized
                                                        ? "重新登录 Google"
                                                        : "开始 Google 登录"
                                                }
                                                variant="primary"
                                                size="sm"
                                                isLoading={pending}
                                                isDisabled={
                                                    !online ||
                                                    pending ||
                                                    status.busy
                                                }
                                                onClick={() =>
                                                    void send(
                                                        "cli_auth.start",
                                                        {
                                                            kernel_type: "agy",
                                                            auth_mode: "oauth",
                                                        },
                                                    )
                                                }
                                            />
                                        )}
                                    </HStack>
                                    {agyMode === "adc" && (
                                        <VStack
                                            gap={2}
                                            width="100%"
                                            onBlurCapture={() =>
                                                setAdcBlurred(true)
                                            }
                                        >
                                            <TextArea
                                                label="GCP Application Default Credentials (JSON)"
                                                description="机密字段：仅写入服务端当前用户私有目录，保存后不回显、不入日志"
                                                placeholder='{"type": "authorized_user", ...}'
                                                rows={5}
                                                value={adcJson}
                                                autoComplete="off"
                                                autoCapitalize="none"
                                                hasAutoCorrect={false}
                                                hasSpellCheck={false}
                                                isDisabled={
                                                    !online ||
                                                    pending ||
                                                    status.busy
                                                }
                                                status={
                                                    showAdcError
                                                        ? {
                                                              type: "error",
                                                              message: adcError,
                                                          }
                                                        : undefined
                                                }
                                                onChange={(value) => {
                                                    setAdcJson(value);
                                                    if (adcSubmitted)
                                                        setAdcSubmitted(false);
                                                }}
                                            />
                                            <HStack hAlign="end" width="100%">
                                                <Button
                                                    data-cli-auth-start="agy-adc"
                                                    label="保存并校验 ADC"
                                                    variant="primary"
                                                    size="sm"
                                                    isLoading={pending}
                                                    isDisabled={
                                                        !online ||
                                                        pending ||
                                                        status.busy
                                                    }
                                                    onClick={submitAdcJson}
                                                />
                                            </HStack>
                                        </VStack>
                                    )}
                                </VStack>
                            ) : (
                                <VStack gap={3} width="100%">
                                    <HStack
                                        hAlign="between"
                                        vAlign="center"
                                        gap={2}
                                        wrap="wrap"
                                        width="100%"
                                    >
                                        <SegmentedControl
                                            label="Codex 授权方式"
                                            size="sm"
                                            value={codexMode}
                                            onChange={(value) =>
                                                setCodexMode(
                                                    value as
                                                        "oauth" | "api_key",
                                                )
                                            }
                                        >
                                            <SegmentedControlItem
                                                value="oauth"
                                                label="ChatGPT 设备码登录"
                                            />
                                            <SegmentedControlItem
                                                value="api_key"
                                                label="OpenAI API Key"
                                            />
                                        </SegmentedControl>
                                        {codexMode === "oauth" && (
                                            <Button
                                                data-cli-auth-start="codex-oauth"
                                                label={
                                                    status.authorized
                                                        ? "重新登录 ChatGPT"
                                                        : "开始设备码登录"
                                                }
                                                variant="primary"
                                                size="sm"
                                                isLoading={pending}
                                                isDisabled={
                                                    !online ||
                                                    pending ||
                                                    status.busy
                                                }
                                                onClick={() =>
                                                    void send(
                                                        "cli_auth.start",
                                                        {
                                                            kernel_type:
                                                                "codex",
                                                            auth_mode: "oauth",
                                                        },
                                                    )
                                                }
                                            />
                                        )}
                                    </HStack>
                                    {codexMode === "oauth" ? (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            ChatGPT
                                            订阅登录按官方并发限制保持单账号串行执行；如需并发请改用
                                            OpenAI API Key。
                                        </Text>
                                    ) : (
                                        <VStack
                                            gap={2}
                                            width="100%"
                                            onBlurCapture={() =>
                                                setApiKeyBlurred(true)
                                            }
                                        >
                                            <TextInput
                                                type="password"
                                                label="OpenAI API Key"
                                                description="机密字段：仅写入服务端用户私有凭据目录，保存后不回显、不入日志"
                                                placeholder="sk-..."
                                                value={apiKey}
                                                autoComplete="off"
                                                autoCapitalize="none"
                                                hasAutoCorrect={false}
                                                hasSpellCheck={false}
                                                enterKeyHint="done"
                                                isDisabled={
                                                    !online ||
                                                    pending ||
                                                    status.busy
                                                }
                                                status={
                                                    showApiKeyError
                                                        ? {
                                                              type: "error",
                                                              message:
                                                                  apiKeyError,
                                                          }
                                                        : undefined
                                                }
                                                onChange={(value) => {
                                                    setApiKey(value);
                                                    if (apiKeySubmitted)
                                                        setApiKeySubmitted(
                                                            false,
                                                        );
                                                }}
                                                onEnter={submitApiKey}
                                            />
                                            <HStack hAlign="end" width="100%">
                                                <Button
                                                    data-cli-auth-start="codex-apikey"
                                                    label="保存并校验 API Key"
                                                    variant="primary"
                                                    size="sm"
                                                    isLoading={pending}
                                                    isDisabled={
                                                        !online ||
                                                        pending ||
                                                        status.busy
                                                    }
                                                    onClick={submitApiKey}
                                                />
                                            </HStack>
                                        </VStack>
                                    )}
                                </VStack>
                            )}
                        </>
                    )}
                </VStack>
            </AgentSectionGroup>

            <AlertDialog
                isOpen={logoutOpen}
                onOpenChange={(open) => {
                    if (!open) setLogoutOpen(false);
                }}
                title={`退出 ${title} 授权？`}
                description="将清理当前账号保存在服务端的该引擎登录凭据，已有历史会话保留为可阅记录，新发送前需重新授权。"
                actionLabel="确认退出"
                cancelLabel="取消"
                actionVariant="destructive"
                onAction={() => {
                    setLogoutOpen(false);
                    void send("cli_auth.logout", { kernel_type: kernelType });
                }}
            />
        </>
    );
}

export function CliAuthSettings({
    state,
    send,
}: {
    state: AgentState;
    send: Send;
}) {
    const online = state.connection.status === "online";
    const cliAuth = state.cliAuth;
    const loading = cliAuth?.status === "loading";

    useEffect(() => {
        if (!online) return;
        if (!cliAuth || cliAuth.status === "idle") {
            void send("cli_auth.load");
        }
    }, [cliAuth, online, send]);

    const agyStatus = cliAuth?.kernels?.agy ?? emptyKernelView("agy");
    const codexStatus = cliAuth?.kernels?.codex ?? emptyKernelView("codex");

    return (
        <VStack gap={5} width="100%" data-agent-cli-auth="true">
            {!online && (
                <Banner
                    status="warning"
                    title="未连接到 Agent 服务"
                    description="连接恢复后可管理外部 CLI 引擎授权状态。"
                />
            )}
            {cliAuth?.error && (
                <Banner
                    status="error"
                    title="无法加载外部引擎授权状态"
                    description={cliAuth.error}
                    data-selectable="true"
                />
            )}
            {online &&
                loading &&
                !Object.keys(cliAuth?.kernels ?? {}).length && (
                    <HStack gap={2} vAlign="center">
                        <Spinner size="sm" aria-label="正在加载外部引擎状态" />
                        <Text type="supporting" color="secondary">
                            正在读取已缓存的授权状态…
                        </Text>
                    </HStack>
                )}

            <KernelAuthSection
                kernelType="agy"
                title="Antigravity (Neon)"
                infoText="通过官方未修改的 agy CLI 运行在隔离沙盒内，凭据保存在当前账号私有的 cli-state/agy 目录。注意：agy 当前由官方引擎按用户级维护会话历史，同账号项目间存在用户级状态共享边界；不建议在不受信任代码仓中运行。"
                status={agyStatus}
                flow={cliAuth?.flows?.agy}
                errorMessage={cliAuth?.kernelErrors?.agy ?? ""}
                noticeMessage={cliAuth?.kernelNotices?.agy ?? ""}
                online={online}
                pending={isCliAuthRequestPending(state, "agy")}
                send={send}
            />

            <KernelAuthSection
                kernelType="codex"
                title="Codex (GPT)"
                infoText="通过官方未修改的 codex app-server 运行在隔离沙盒内。授权凭据位于账号私有 cli-state/codex，项目级会话状态与 SQLite 独立挂载至 /proj-state（不与 /workspace 项目代码目录重叠）。ChatGPT OAuth 登录遵循单并发写锁保护；异常中断需先确认旧沙盒彻底销毁后方可解锁。"
                status={codexStatus}
                flow={cliAuth?.flows?.codex}
                errorMessage={cliAuth?.kernelErrors?.codex ?? ""}
                noticeMessage={cliAuth?.kernelNotices?.codex ?? ""}
                online={online}
                pending={isCliAuthRequestPending(state, "codex")}
                send={send}
            />

            <AgentSectionGroup
                title="合规与安全边界"
                badge={<Badge variant="neutral" label="说明" />}
            >
                <VStack gap={2} width="100%">
                    <HStack gap={2} vAlign="start">
                        <Icon
                            icon={ShieldCheckIcon}
                            size="sm"
                            color="secondary"
                            style={{ flexShrink: 0 }}
                        />
                        <Text type="supporting" color="secondary">
                            仅通过官方未修改 CLI（agy /
                            codex）与个人授权接入，不反代、不篡改客户端。外部引擎授权状态与模型清单持久化在服务端数据库，打开页面不会启动沙盒容器。
                        </Text>
                    </HStack>
                    <HStack gap={2} vAlign="start">
                        <Icon
                            icon={ExclamationTriangleIcon}
                            size="sm"
                            color="secondary"
                            style={{ flexShrink: 0 }}
                        />
                        <Text type="supporting" color="secondary">
                            工作区沙盒中代码与当前引擎凭据处于同一容器运行用户下，请勿在未审阅的高风险第三方代码仓库中启用外部引擎。
                        </Text>
                    </HStack>
                </VStack>
            </AgentSectionGroup>
        </VStack>
    );
}
