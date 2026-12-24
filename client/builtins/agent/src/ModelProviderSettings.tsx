import { Fragment, useRef, useState, type SubmitEvent } from "react";
import {
    Badge,
    Banner,
    Button,
    CheckboxInput,
    Divider,
    HStack,
    Icon,
    IconButton,
    Selector,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import { TrashIcon } from "@heroicons/react/24/outline";
import {
    REASONING_EFFORTS,
    normalizeReasoningEfforts,
} from "@skynet/agent-client/selectors";
import type {
    AgentModelProvider,
    ModelOption,
    ReasoningEffort,
} from "@skynet/agent-client/types";
import { AgentSectionGroup } from "./AgentSurface";
import type { Send } from "./Composer";
import { REASONING_EFFORT_LABELS } from "./format";

const MAX_CONTEXT_WINDOW = 4000000;

export interface ModelRow {
    id: string;
    name: string;
    image_input: boolean;
    context_window: string;
    reasoning_efforts: ReasoningEffort[];
    row: number;
}

export function parseContextWindow(value: string): number | null {
    const trimmed = value.trim();
    if (!trimmed) return 0;
    if (!/^\d+$/.test(trimmed)) return null;
    const parsed = Number(trimmed);
    if (
        !Number.isSafeInteger(parsed) ||
        parsed < 1 ||
        parsed > MAX_CONTEXT_WINDOW
    ) {
        return null;
    }
    return parsed;
}

export function initialModelRows(models: ModelOption[]): ModelRow[] {
    if (!models.length) {
        return [
            {
                id: "",
                name: "",
                image_input: false,
                context_window: "",
                reasoning_efforts: [...REASONING_EFFORTS],
                row: 0,
            },
        ];
    }
    return models.map((item, index) => ({
        id: item.id,
        name: item.name,
        image_input: Boolean(item.image_input),
        context_window:
            typeof item.context_window === "number" &&
            Number.isInteger(item.context_window) &&
            item.context_window > 0
                ? String(item.context_window)
                : "",
        reasoning_efforts: normalizeReasoningEfforts(item.reasoning_efforts),
        row: index,
    }));
}

export function serializeModelOptions(rows: ModelRow[]) {
    return rows.map(
        ({ id, name, image_input, context_window, reasoning_efforts }) => ({
            id,
            name,
            image_input: Boolean(image_input),
            context_window: parseContextWindow(context_window) ?? 0,
            reasoning_efforts: normalizeReasoningEfforts(reasoning_efforts),
        }),
    );
}

function normalizedAddress(value: string) {
    if (/[\s?#\\]/.test(value) || new TextEncoder().encode(value).length > 2048)
        return "";
    try {
        const url = new URL(value);
        if (
            !["http:", "https:"].includes(url.protocol) ||
            url.username ||
            url.password
        )
            return "";
        const parts =
            /^https?:\/\/(\[[\da-f:.]+\]|[\da-z.-]+)(?::\d+)?(\/.*)?$/i.exec(
                value,
            );
        if (!parts) return "";
        return (
            url.protocol +
            "//" +
            parts[1].toLowerCase() +
            (url.port ? ":" + url.port : "") +
            (parts[2] ?? "").replace(/\/+$/, "")
        );
    } catch {
        return "";
    }
}

function validText(value: string, limit: number) {
    return (
        value.length > 0 &&
        value === value.trim() &&
        !/[\u0000-\u001f\u007f]/.test(value) &&
        new TextEncoder().encode(value).length <= limit
    );
}

export function ModelProviderSettings({
    settings,
    busy,
    send,
}: {
    settings: AgentModelProvider;
    busy: boolean;
    send: Send;
}) {
    const [address, setAddress] = useState(settings.base_url);
    const [key, setKey] = useState("");
    const sequence = useRef(settings.models.length || 1);
    const [models, setModels] = useState<ModelRow[]>(() =>
        initialModelRows(settings.models),
    );
    const [defaultId, setDefault] = useState(settings.default_model_id);
    const [permission, setPermission] = useState(settings.permission_model_id);
    const [error, setError] = useState("");
    const normalized = normalizedAddress(address);
    const needsKey =
        !settings.api_key_configured || normalized !== settings.base_url;
    const options = (() => {
        const seen = new Set<string>();
        const list: { value: string; label: string }[] = [];
        for (const item of models) {
            if (!item.id || seen.has(item.id)) continue;
            seen.add(item.id);
            list.push({ value: item.id, label: item.name || item.id });
        }
        return list;
    })();

    function edit(
        row: number,
        field: "id" | "name" | "context_window",
        value: string,
    ) {
        const old = models.find((item) => item.row === row)!;
        setModels(
            models.map((item) =>
                item.row === row ? { ...item, [field]: value } : item,
            ),
        );
        if (field === "id") {
            if (defaultId === old.id) setDefault(value);
            if (permission && permission === old.id) setPermission(value);
        }
    }

    function toggleImageInput(row: number, checked: boolean) {
        setModels(
            models.map((item) =>
                item.row === row ? { ...item, image_input: checked } : item,
            ),
        );
    }

    function toggleReasoningEffort(
        row: number,
        effort: ReasoningEffort,
        checked: boolean,
    ) {
        setModels(
            models.map((item) => {
                if (item.row !== row) return item;
                const next = checked
                    ? normalizeReasoningEfforts([
                          ...item.reasoning_efforts,
                          effort,
                      ])
                    : item.reasoning_efforts.filter((val) => val !== effort);
                return { ...item, reasoning_efforts: next };
            }),
        );
    }

    function remove(row: number) {
        const next = models.filter((item) => item.row !== row);
        setModels(next);
        if (!next.some((item) => item.id === defaultId))
            setDefault(next[0]?.id ?? "");
        if (!next.some((item) => item.id === permission)) setPermission("");
    }

    function submit(event: SubmitEvent<HTMLFormElement>) {
        event.preventDefault();
        if (busy) return;
        const ids = new Set(models.map((item) => item.id));
        if (!normalized)
            return setError(
                "请输入有效的 HTTP 或 HTTPS 基础地址，不含用户信息、查询或片段",
            );
        if (
            (needsKey && !key) ||
            (key && (!validText(key, 4096) || /\s/.test(key)))
        )
            return setError("请输入有效的 API Key");
        if (
            models.some(
                (item) =>
                    !validText(item.id, 256) || !validText(item.name, 128),
            )
        )
            return setError(
                "模型 ID 和显示名称最多为 256 和 128 字节，首尾不能有空格",
            );
        if (
            models.some(
                (item) => parseContextWindow(item.context_window) === null,
            )
        )
            return setError(
                "上下文窗口请留空（使用默认值）或输入 1–4000000 的整数",
            );
        if (ids.size !== models.length) return setError("模型 ID 不能重复");
        if (!ids.has(defaultId) || (permission && !ids.has(permission)))
            return setError("请从模型清单中选择默认模型和权限判断模型");
        setError("");
        void send("model_provider.set", {
            revision: settings.revision,
            base_url: normalized,
            api_key: key,
            models: serializeModelOptions(models),
            default_model_id: defaultId,
            permission_model_id: permission,
        });
    }

    return (
        <VStack
            as="form"
            aria-label="模型服务"
            gap={5}
            width="100%"
            onSubmit={submit}
            onChange={() => setError("")}
        >
            <AgentSectionGroup
                title="连接与密钥"
                badge={<Badge variant="info" label="管理员配置" />}
            >
                <Text type="supporting" color="secondary">
                    仅修改模型与密钥配置，不影响当前运行中的任务与工具权限。
                </Text>
                <TextInput
                    label="服务地址"
                    value={address}
                    onChange={setAddress}
                    type="url"
                    isRequired
                    autoCapitalize="none"
                    hasAutoCorrect={false}
                    hasSpellCheck={false}
                    description="支持 Responses API 的基础地址，请求时追加 /responses。"
                />
                <Divider variant="subtle" />
                <VStack gap={1.5} width="100%">
                    <HStack gap={1.5} vAlign="center" wrap="wrap">
                        <Badge variant="neutral" label="机密字段" />
                        <Text type="supporting" color="secondary">
                            {settings.api_key_configured
                                ? "已保存密钥，保存后不会回显明文"
                                : "仅写入服务端，保存后不会回显明文"}
                        </Text>
                    </HStack>
                    <TextInput
                        label="API Key"
                        type="password"
                        autoComplete="new-password"
                        autoCapitalize="none"
                        hasAutoCorrect={false}
                        hasSpellCheck={false}
                        value={key}
                        onChange={setKey}
                        isRequired={needsKey}
                        description={
                            needsKey
                                ? settings.api_key_configured
                                    ? "服务地址已变更，请重新输入 API Key"
                                    : "首次配置需要 API Key"
                                : "留空保持不变"
                        }
                    />
                </VStack>
            </AgentSectionGroup>

            <AgentSectionGroup
                title="模型清单"
                badge={
                    <Badge
                        variant="neutral"
                        label={models.length.toLocaleString("zh-CN")}
                        style={{ fontVariantNumeric: "tabular-nums" }}
                    />
                }
                endContent={
                    <Button
                        type="button"
                        label="添加模型"
                        size="sm"
                        isDisabled={models.length >= 32}
                        variant="secondary"
                        onClick={() =>
                            setModels([
                                ...models,
                                {
                                    id: "",
                                    name: "",
                                    image_input: false,
                                    context_window: "",
                                    reasoning_efforts: [...REASONING_EFFORTS],
                                    row: sequence.current++,
                                },
                            ])
                        }
                    />
                }
            >
                {models.map((item, i) => (
                    <Fragment key={item.row}>
                        {i > 0 && <Divider variant="subtle" />}
                        <VStack gap={2} width="100%">
                            <HStack gap={2} vAlign="end" wrap="wrap">
                                <TextInput
                                    label={`模型 ID ${i + 1}`}
                                    isRequired
                                    value={item.id}
                                    onChange={(v) => edit(item.row, "id", v)}
                                    autoCapitalize="none"
                                    hasAutoCorrect={false}
                                    hasSpellCheck={false}
                                />
                                <TextInput
                                    label={`显示名称 ${i + 1}`}
                                    isRequired
                                    value={item.name}
                                    onChange={(v) => edit(item.row, "name", v)}
                                />
                                <TextInput
                                    label={`上下文窗口（tokens） ${i + 1}`}
                                    isOptional
                                    placeholder="留空使用默认值"
                                    inputMode="numeric"
                                    autoCapitalize="none"
                                    hasAutoCorrect={false}
                                    hasSpellCheck={false}
                                    value={item.context_window}
                                    onChange={(v) =>
                                        edit(item.row, "context_window", v)
                                    }
                                />
                            </HStack>
                            <HStack
                                gap={2}
                                hAlign="between"
                                vAlign="center"
                                wrap="wrap"
                                width="100%"
                            >
                                <CheckboxInput
                                    label="支持图片输入"
                                    value={item.image_input}
                                    onChange={(checked) =>
                                        toggleImageInput(item.row, checked)
                                    }
                                />
                                <IconButton
                                    label={`移除模型 ${i + 1}`}
                                    icon={<Icon icon={TrashIcon} size="sm" />}
                                    tooltip="移除模型"
                                    isDisabled={models.length <= 1}
                                    onClick={() => remove(item.row)}
                                    variant="ghost"
                                    size="sm"
                                />
                            </HStack>
                            <VStack gap={1.5} width="100%">
                                <Text type="supporting" color="secondary">
                                    思考深度档位（全不选表示不支持思考）
                                </Text>
                                <HStack
                                    gap={3}
                                    vAlign="center"
                                    wrap="wrap"
                                    width="100%"
                                >
                                    {REASONING_EFFORTS.map((effort) => (
                                        <CheckboxInput
                                            key={effort}
                                            label={
                                                REASONING_EFFORT_LABELS[effort]
                                            }
                                            value={item.reasoning_efforts.includes(
                                                effort,
                                            )}
                                            onChange={(checked) =>
                                                toggleReasoningEffort(
                                                    item.row,
                                                    effort,
                                                    checked,
                                                )
                                            }
                                        />
                                    ))}
                                </HStack>
                            </VStack>
                        </VStack>
                    </Fragment>
                ))}
            </AgentSectionGroup>

            <AgentSectionGroup title="默认策略">
                <Selector
                    label="默认模型"
                    options={options}
                    value={defaultId || undefined}
                    onChange={(v) => setDefault(v ?? "")}
                />
                <Selector
                    label="权限判断模型"
                    options={[{ value: "", label: "跟随会话模型" }, ...options]}
                    value={permission}
                    onChange={(v) => setPermission(v ?? "")}
                />
                {error && (
                    <Banner
                        status="error"
                        title="请检查模型服务配置"
                        description={error}
                        data-selectable="true"
                    />
                )}
                <Divider variant="subtle" />
                <HStack gap={2} wrap="wrap">
                    <Button
                        type="submit"
                        label="保存模型服务"
                        variant="primary"
                        isDisabled={busy}
                    />
                    <Button
                        type="button"
                        label="重新加载配置"
                        variant="secondary"
                        isDisabled={busy}
                        onClick={() => void send("model_provider.load")}
                    />
                </HStack>
            </AgentSectionGroup>
        </VStack>
    );
}
