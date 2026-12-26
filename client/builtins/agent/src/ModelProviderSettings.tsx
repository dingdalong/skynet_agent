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
    ScrollableArea,
    Selector,
    Text,
    TextInput,
    VStack,
} from "@astryxdesign/core";
import {
    ArrowPathIcon,
    PlusIcon,
    TrashIcon,
} from "@heroicons/react/24/outline";
import {
    DEFAULT_MAX_CONCURRENT_REQUESTS,
    MAX_CONCURRENT_REQUESTS,
    MIN_CONCURRENT_REQUESTS,
    REASONING_EFFORTS,
    normalizeReasoningEfforts,
    resolveReasoningEffort,
} from "@skynet/agent-client/selectors";
import type {
    AgentModelProvider,
    ApiModeOption,
    ModelProviderEntry,
    ProviderModel,
    ReasoningEffort,
    RemoteModelInfo,
    RemoteModelsState,
} from "@skynet/agent-client/types";
import { InfoPopover } from "@skynet/ui";
import { AgentSectionGroup } from "./AgentSurface";
import type { Send } from "./Composer";
import { REASONING_EFFORT_LABELS } from "./format";

const MAX_CONTEXT_WINDOW = 4000000;
const MAX_PROVIDERS = 16;
const MAX_MODELS_PER_PROVIDER = 64;
const MAX_TOTAL_MODELS = 128;

const FALLBACK_API_MODES: ApiModeOption[] = [
    {
        id: "openai_responses",
        label: "OpenAI Responses",
        default_reasoning_efforts: [...REASONING_EFFORTS],
        url_hint:
            "支持 Responses API 的基础地址，请求时追加 /responses 与 /models。",
    },
];

export interface ProviderModelRow {
    id: string;
    name: string;
    image_input: boolean;
    web_search: boolean;
    context_window: string;
    row: number;
}

export interface ProviderDraft {
    row: number;
    id: string;
    name: string;
    api_mode: string;
    base_url: string;
    saved_base_url: string;
    api_key: string;
    api_key_configured: boolean;
    reasoning_efforts: ReasoningEffort[];
    models: ProviderModelRow[];
    remoteOpen: boolean;
    remoteQuery: string;
}

export function parseMaxConcurrentRequests(value: string): number | null {
    const trimmed = value.trim();
    if (!/^\d+$/.test(trimmed)) return null;
    const parsed = Number(trimmed);
    if (
        !Number.isSafeInteger(parsed) ||
        parsed < MIN_CONCURRENT_REQUESTS ||
        parsed > MAX_CONCURRENT_REQUESTS
    ) {
        return null;
    }
    return parsed;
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

export function composeModelId(providerId: string, modelId: string): string {
    return `${providerId}/${modelId}`;
}

export function effortsForMonitorModel(
    list: ProviderDraft[],
    compositeId: string,
): ReasoningEffort[] {
    if (!compositeId) return [...REASONING_EFFORTS];
    for (const provider of list) {
        for (const item of provider.models) {
            if (
                item.id &&
                composeModelId(provider.id, item.id) === compositeId
            ) {
                return provider.reasoning_efforts;
            }
        }
    }
    return [];
}

export function alignMonitorEffort(
    list: ProviderDraft[],
    compositeId: string,
    currentEffort: string,
): string {
    if (!currentEffort) return "";
    if (!compositeId) return currentEffort;
    const supported = effortsForMonitorModel(list, compositeId);
    if (supported.length === 0) return "";
    if (supported.includes(currentEffort as ReasoningEffort)) {
        return currentEffort;
    }
    return resolveReasoningEffort(
        { reasoning_efforts: supported },
        currentEffort,
    );
}

export function supportedApiModesOf(
    settings: Pick<AgentModelProvider, "supported_api_modes">,
): ApiModeOption[] {
    const list = settings.supported_api_modes ?? [];
    return list.length > 0 ? list : FALLBACK_API_MODES;
}

export function initialModelRows(
    models: ProviderModel[],
    startRow = 0,
): ProviderModelRow[] {
    return models.map((item, index) => ({
        id: item.id,
        name: item.name,
        image_input: Boolean(item.image_input),
        web_search: Boolean(item.web_search),
        context_window:
            typeof item.context_window === "number" &&
            Number.isInteger(item.context_window) &&
            item.context_window > 0
                ? String(item.context_window)
                : "",
        row: startRow + index,
    }));
}

export function initialProviderDrafts(
    providers: ModelProviderEntry[],
    supportedModes: ApiModeOption[],
): ProviderDraft[] {
    const defaultMode = supportedModes[0]?.id ?? "openai_responses";
    return providers.map((entry, index) => ({
        row: index,
        id: entry.id,
        name: entry.name,
        api_mode: entry.api_mode || defaultMode,
        base_url: entry.base_url,
        saved_base_url: entry.base_url,
        api_key: "",
        api_key_configured: Boolean(entry.api_key_configured),
        reasoning_efforts: normalizeReasoningEfforts(entry.reasoning_efforts),
        models: initialModelRows(entry.models ?? [], index * 1000),
        remoteOpen: true,
        remoteQuery: "",
    }));
}

export function serializeProviderInputs(drafts: ProviderDraft[]) {
    return drafts.map((provider) => ({
        id: provider.id,
        name: provider.name,
        api_mode: provider.api_mode,
        base_url: normalizedAddress(provider.base_url),
        api_key: provider.api_key,
        reasoning_efforts: normalizeReasoningEfforts(
            provider.reasoning_efforts,
        ),
        models: provider.models.map(
            ({ id, name, image_input, web_search, context_window }) => ({
                id,
                name,
                image_input: Boolean(image_input),
                web_search: Boolean(web_search),
                context_window: parseContextWindow(context_window) ?? 0,
            }),
        ),
    }));
}

function createProviderId(existing: ProviderDraft[], seq: number): string {
    const used = new Set(existing.map((item) => item.id));
    let suffix = seq;
    while (true) {
        const candidate = `provider-${suffix}`;
        if (!used.has(candidate)) return candidate;
        suffix += 1;
    }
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

function validProviderId(value: string) {
    return /^[a-zA-Z0-9_-]{1,64}$/.test(value);
}

export function ModelProviderSettings({
    settings,
    remoteModelsState = {},
    busy,
    send,
}: {
    settings: AgentModelProvider;
    remoteModelsState?: Record<string, RemoteModelsState>;
    busy: boolean;
    send: Send;
}) {
    const supportedModes = supportedApiModesOf(settings);
    const modeById = new Map(supportedModes.map((mode) => [mode.id, mode]));
    const providerSeq = useRef((settings.providers?.length ?? 0) + 1);
    const modelSeq = useRef(((settings.providers?.length ?? 0) + 1) * 1000);

    const [providers, setProviders] = useState<ProviderDraft[]>(() =>
        initialProviderDrafts(settings.providers ?? [], supportedModes),
    );
    const [selectedRow, setSelectedRow] = useState<number | null>(() =>
        (settings.providers?.length ?? 0) > 0 ? 0 : null,
    );
    const [defaultId, setDefault] = useState(settings.default_model_id ?? "");
    const [permission, setPermission] = useState(
        settings.permission_model_id ?? "",
    );
    const [subagentModel, setSubagentModel] = useState(
        settings.subagent_model_id ?? "",
    );
    const [monitorModel, setMonitorModel] = useState(
        settings.monitor_model_id ?? "",
    );
    const [monitorReasoningEffort, setMonitorReasoningEffort] = useState(
        settings.monitor_reasoning_effort ?? "",
    );
    const [maxConcurrentText, setMaxConcurrentText] = useState(() => {
        const saved = settings.max_concurrent_requests;
        return typeof saved === "number" &&
            Number.isInteger(saved) &&
            saved >= MIN_CONCURRENT_REQUESTS &&
            saved <= MAX_CONCURRENT_REQUESTS
            ? String(saved)
            : String(DEFAULT_MAX_CONCURRENT_REQUESTS);
    });
    const [concurrencyError, setConcurrencyError] = useState("");
    const [error, setError] = useState("");
    const [localFetchErrors, setLocalFetchErrors] = useState<
        Record<string, string>
    >({});

    const modelOptions = (() => {
        const seen = new Set<string>();
        const list: { value: string; label: string }[] = [];
        for (const provider of providers) {
            const providerLabel = provider.name.trim() || "未命名供应商";
            for (const item of provider.models) {
                if (!item.id) continue;
                const composite = composeModelId(provider.id, item.id);
                if (seen.has(composite)) continue;
                seen.add(composite);
                const modelLabel = item.name.trim() || item.id;
                list.push({
                    value: composite,
                    label: `${providerLabel} · ${modelLabel}`,
                });
            }
        }
        return list;
    })();

    const apiModeOptions = supportedModes.map((mode) => ({
        value: mode.id,
        label: mode.label,
    }));

    function syncFallbackPolicies(nextProviders: ProviderDraft[]) {
        const validIds = new Set<string>();
        let firstId = "";
        for (const provider of nextProviders) {
            for (const item of provider.models) {
                if (!item.id) continue;
                const composite = composeModelId(provider.id, item.id);
                validIds.add(composite);
                if (!firstId) firstId = composite;
            }
        }
        if (defaultId && !validIds.has(defaultId)) {
            setDefault(firstId);
        } else if (!defaultId && firstId) {
            setDefault(firstId);
        }
        if (permission && !validIds.has(permission)) {
            setPermission("");
        }
        if (subagentModel && !validIds.has(subagentModel)) {
            setSubagentModel("");
        }
        let nextMonitorModel = monitorModel;
        if (monitorModel && !validIds.has(monitorModel)) {
            nextMonitorModel = "";
            setMonitorModel("");
        }
        const alignedEffort = alignMonitorEffort(
            nextProviders,
            nextMonitorModel,
            monitorReasoningEffort,
        );
        if (alignedEffort !== monitorReasoningEffort) {
            setMonitorReasoningEffort(alignedEffort);
        }
    }

    function updateProvider(
        providerRow: number,
        updater: (provider: ProviderDraft) => ProviderDraft,
    ) {
        setProviders((prev) =>
            prev.map((item) =>
                item.row === providerRow ? updater(item) : item,
            ),
        );
    }

    function addProvider() {
        const defaultMode = supportedModes[0];
        const nextRow = providerSeq.current++;
        const id = createProviderId(providers, nextRow);
        const defaultEfforts = normalizeReasoningEfforts(
            defaultMode?.default_reasoning_efforts ?? REASONING_EFFORTS,
        );
        setProviders((prev) => [
            ...prev,
            {
                row: nextRow,
                id,
                name: "",
                api_mode: defaultMode?.id ?? "openai_responses",
                base_url: "",
                saved_base_url: "",
                api_key: "",
                api_key_configured: false,
                reasoning_efforts: defaultEfforts,
                models: [],
                remoteOpen: true,
                remoteQuery: "",
            },
        ]);
        setSelectedRow(nextRow);
        setError("");
    }

    function removeProvider(providerRow: number) {
        const index = providers.findIndex((item) => item.row === providerRow);
        const next = providers.filter((item) => item.row !== providerRow);
        setProviders(next);
        if (selectedRow === providerRow) {
            const fallback = next[Math.min(index, next.length - 1)] ?? null;
            setSelectedRow(fallback ? fallback.row : null);
        }
        syncFallbackPolicies(next);
    }

    function toggleProviderEffort(
        providerRow: number,
        effort: ReasoningEffort,
        checked: boolean,
    ) {
        const next = providers.map((provider) =>
            provider.row === providerRow
                ? {
                      ...provider,
                      reasoning_efforts: checked
                          ? normalizeReasoningEfforts([
                                ...provider.reasoning_efforts,
                                effort,
                            ])
                          : provider.reasoning_efforts.filter(
                                (val) => val !== effort,
                            ),
                  }
                : provider,
        );
        setProviders(next);
        const alignedEffort = alignMonitorEffort(
            next,
            monitorModel,
            monitorReasoningEffort,
        );
        if (alignedEffort !== monitorReasoningEffort) {
            setMonitorReasoningEffort(alignedEffort);
        }
    }

    function addManualModel(providerRow: number) {
        updateProvider(providerRow, (provider) => {
            if (provider.models.length >= MAX_MODELS_PER_PROVIDER)
                return provider;
            return {
                ...provider,
                models: [
                    ...provider.models,
                    {
                        id: "",
                        name: "",
                        image_input: false,
                        web_search: false,
                        context_window: "",
                        row: modelSeq.current++,
                    },
                ],
            };
        });
    }

    function editModel(
        providerRow: number,
        modelRow: number,
        field: "id" | "name" | "context_window",
        value: string,
    ) {
        const targetProvider = providers.find(
            (item) => item.row === providerRow,
        );
        const oldModel = targetProvider?.models.find(
            (item) => item.row === modelRow,
        );
        const next = providers.map((provider) =>
            provider.row === providerRow
                ? {
                      ...provider,
                      models: provider.models.map((item) =>
                          item.row === modelRow
                              ? { ...item, [field]: value }
                              : item,
                      ),
                  }
                : provider,
        );
        setProviders(next);
        if (field === "id" && targetProvider && oldModel) {
            const oldComposite = composeModelId(targetProvider.id, oldModel.id);
            const newComposite = value
                ? composeModelId(targetProvider.id, value)
                : "";
            if (defaultId === oldComposite) {
                setDefault(newComposite);
            } else if (!defaultId && newComposite) {
                setDefault(newComposite);
            }
            if (permission && permission === oldComposite)
                setPermission(newComposite);
            if (subagentModel && subagentModel === oldComposite)
                setSubagentModel(newComposite);
            if (monitorModel && monitorModel === oldComposite)
                setMonitorModel(newComposite);
        }
    }

    function toggleModelImageInput(
        providerRow: number,
        modelRow: number,
        checked: boolean,
    ) {
        updateProvider(providerRow, (provider) => ({
            ...provider,
            models: provider.models.map((item) =>
                item.row === modelRow
                    ? { ...item, image_input: checked }
                    : item,
            ),
        }));
    }

    function toggleModelWebSearch(
        providerRow: number,
        modelRow: number,
        checked: boolean,
    ) {
        updateProvider(providerRow, (provider) => ({
            ...provider,
            models: provider.models.map((item) =>
                item.row === modelRow ? { ...item, web_search: checked } : item,
            ),
        }));
    }

    function removeModel(providerRow: number, modelRow: number) {
        const next = providers.map((provider) =>
            provider.row === providerRow
                ? {
                      ...provider,
                      models: provider.models.filter(
                          (item) => item.row !== modelRow,
                      ),
                  }
                : provider,
        );
        setProviders(next);
        syncFallbackPolicies(next);
    }

    function toggleRemoteModel(
        providerRow: number,
        remote: RemoteModelInfo,
        checked: boolean,
    ) {
        const next = providers.map((provider) => {
            if (provider.row !== providerRow) return provider;
            const exists = provider.models.some(
                (item) => item.id === remote.id,
            );
            if (checked) {
                if (
                    exists ||
                    provider.models.length >= MAX_MODELS_PER_PROVIDER
                ) {
                    return provider;
                }
                return {
                    ...provider,
                    models: [
                        ...provider.models,
                        {
                            id: remote.id,
                            name: remote.name || remote.id,
                            image_input: Boolean(remote.image_input),
                            web_search: Boolean(remote.web_search),
                            context_window:
                                typeof remote.context_window === "number" &&
                                remote.context_window > 0
                                    ? String(remote.context_window)
                                    : "",
                            row: modelSeq.current++,
                        },
                    ],
                };
            }
            return {
                ...provider,
                models: provider.models.filter((item) => item.id !== remote.id),
            };
        });
        setProviders(next);
        syncFallbackPolicies(next);
    }

    function handleFetchModels(provider: ProviderDraft) {
        const normalized = normalizedAddress(provider.base_url);
        const needsKey =
            !provider.api_key_configured ||
            normalized !== provider.saved_base_url;
        if (!normalized) {
            setLocalFetchErrors((prev) => ({
                ...prev,
                [provider.id]:
                    "请输入有效的 HTTP 或 HTTPS 基础地址，不含用户信息、查询或片段",
            }));
            return;
        }
        if (
            (needsKey && !provider.api_key) ||
            (provider.api_key &&
                (!validText(provider.api_key, 4096) ||
                    /\s/.test(provider.api_key)))
        ) {
            setLocalFetchErrors((prev) => ({
                ...prev,
                [provider.id]: needsKey
                    ? "请先输入有效的 API Key 再获取模型列表"
                    : "请输入有效的 API Key",
            }));
            return;
        }
        setLocalFetchErrors((prev) => {
            if (!prev[provider.id]) return prev;
            const copy = { ...prev };
            delete copy[provider.id];
            return copy;
        });
        updateProvider(provider.row, (item) => ({
            ...item,
            remoteOpen: true,
        }));
        void send("model_provider.fetchModels", {
            rowKey: provider.id,
            provider_id: provider.api_key_configured ? provider.id : "",
            api_mode: provider.api_mode,
            base_url: normalized,
            api_key: provider.api_key,
        });
    }

    function validateConcurrencyOnBlur() {
        if (parseMaxConcurrentRequests(maxConcurrentText) === null) {
            setConcurrencyError(
                `请输入 ${MIN_CONCURRENT_REQUESTS}–${MAX_CONCURRENT_REQUESTS} 的整数`,
            );
        } else if (concurrencyError) {
            setConcurrencyError("");
        }
    }

    function submit(event: SubmitEvent<HTMLFormElement>) {
        event.preventDefault();
        if (busy) return;
        if (providers.length < 1 || providers.length > MAX_PROVIDERS) {
            return setError(`请先添加 1–${MAX_PROVIDERS} 个模型供应商`);
        }
        const providerIds = new Set<string>();
        const compositeIds = new Set<string>();
        let totalModels = 0;

        function failProvider(providerRow: number, message: string) {
            setSelectedRow(providerRow);
            setError(message);
        }

        for (const [index, provider] of providers.entries()) {
            const label = provider.name.trim() || `供应商 ${index + 1}`;
            if (!validProviderId(provider.id) || providerIds.has(provider.id)) {
                return failProvider(
                    provider.row,
                    "供应商标识无效或重复，请重新添加供应商",
                );
            }
            providerIds.add(provider.id);
            if (!validText(provider.name, 64)) {
                return failProvider(
                    provider.row,
                    `请为第 ${index + 1} 个供应商填写有效名称（最多 64 字节，首尾不能有空格）`,
                );
            }
            if (!modeById.has(provider.api_mode)) {
                return failProvider(
                    provider.row,
                    `请为「${label}」选择有效的 API 模式`,
                );
            }
            const normalized = normalizedAddress(provider.base_url);
            if (!normalized) {
                return failProvider(
                    provider.row,
                    `「${label}」的服务地址无效，请输入 HTTP 或 HTTPS 基础地址`,
                );
            }
            const needsKey =
                !provider.api_key_configured ||
                normalized !== provider.saved_base_url;
            if (
                (needsKey && !provider.api_key) ||
                (provider.api_key &&
                    (!validText(provider.api_key, 4096) ||
                        /\s/.test(provider.api_key)))
            ) {
                return failProvider(
                    provider.row,
                    `请为「${label}」输入有效的 API Key`,
                );
            }
            if (
                provider.models.length < 1 ||
                provider.models.length > MAX_MODELS_PER_PROVIDER
            ) {
                return failProvider(
                    provider.row,
                    `请为「${label}」启用 1–${MAX_MODELS_PER_PROVIDER} 个模型`,
                );
            }
            const localIds = new Set<string>();
            for (const model of provider.models) {
                if (!validText(model.id, 256) || !validText(model.name, 128)) {
                    return failProvider(
                        provider.row,
                        `「${label}」的模型 ID 和显示名称最多为 256 和 128 字节，首尾不能有空格`,
                    );
                }
                if (parseContextWindow(model.context_window) === null) {
                    return failProvider(
                        provider.row,
                        `「${label}」的上下文窗口请留空（使用默认值）或输入 1–4000000 的整数`,
                    );
                }
                if (localIds.has(model.id)) {
                    return failProvider(
                        provider.row,
                        `「${label}」下存在重复的模型 ID`,
                    );
                }
                localIds.add(model.id);
                totalModels += 1;
                if (totalModels > MAX_TOTAL_MODELS) {
                    return failProvider(
                        provider.row,
                        `所有供应商启用的模型总数不能超过 ${MAX_TOTAL_MODELS} 个`,
                    );
                }
                compositeIds.add(composeModelId(provider.id, model.id));
            }
        }

        if (
            !compositeIds.has(defaultId) ||
            (permission && !compositeIds.has(permission)) ||
            (subagentModel && !compositeIds.has(subagentModel)) ||
            (monitorModel && !compositeIds.has(monitorModel))
        ) {
            return setError(
                "请从已启用的模型清单中选择默认模型、权限判断模型、子智能体模型与任务监控模型",
            );
        }
        if (
            monitorReasoningEffort &&
            !effortsForMonitorModel(providers, monitorModel).includes(
                monitorReasoningEffort as ReasoningEffort,
            )
        ) {
            return setError("所选任务监控模型不支持当前任务监控思考深度");
        }

        const parsedMaxConcurrent =
            parseMaxConcurrentRequests(maxConcurrentText);
        if (parsedMaxConcurrent === null) {
            const msg = `请输入 ${MIN_CONCURRENT_REQUESTS}–${MAX_CONCURRENT_REQUESTS} 的整数`;
            setConcurrencyError(msg);
            return setError(`全局最大并发请求数无效：${msg}`);
        }

        setConcurrencyError("");
        setError("");
        void send("model_provider.set", {
            revision: settings.revision,
            providers: serializeProviderInputs(providers),
            default_model_id: defaultId,
            permission_model_id: permission,
            subagent_model_id: subagentModel,
            monitor_model_id: monitorModel,
            monitor_reasoning_effort: monitorReasoningEffort,
            max_concurrent_requests: parsedMaxConcurrent,
        });
    }

    const activeIndex = providers.findIndex((item) => item.row === selectedRow);
    const activeProvider =
        activeIndex >= 0 ? providers[activeIndex] : providers[0];
    const activeProviderIndex = activeIndex >= 0 ? activeIndex : 0;

    const providerOptions = providers.map((item, index) => {
        const title = item.name.trim() || `供应商 ${index + 1}`;
        const address = item.base_url.trim() || "尚未填写服务地址";
        return {
            value: String(item.row),
            label: title,
            description: `${address} · 已启用 ${item.models.length} 个模型`,
        };
    });

    return (
        <VStack
            as="form"
            aria-label="模型服务"
            gap={5}
            width="100%"
            onSubmit={submit}
            onChange={() => {
                setError("");
                setLocalFetchErrors({});
            }}
        >
            <AgentSectionGroup
                title="供应商清单"
                badge={
                    <HStack gap={1.5} vAlign="center">
                        <Badge variant="info" label="管理员配置" />
                        <Badge
                            variant="neutral"
                            label={providers.length.toLocaleString("zh-CN")}
                            style={{ fontVariantNumeric: "tabular-nums" }}
                        />
                    </HStack>
                }
                info={
                    <InfoPopover label="供应商清单说明">
                        按供应商管理连接地址、密钥、思考深度与已启用模型；修改配置不影响当前运行中的任务与工具权限。
                    </InfoPopover>
                }
                endContent={
                    <Button
                        type="button"
                        label="添加供应商"
                        size="sm"
                        icon={<Icon icon={PlusIcon} size="sm" />}
                        isDisabled={providers.length >= MAX_PROVIDERS}
                        variant="secondary"
                        onClick={addProvider}
                    />
                }
            >
                {providers.length === 0 ? (
                    <VStack
                        gap={2}
                        width="100%"
                        data-agent-empty-providers="true"
                    >
                        <Divider variant="subtle" />
                        <Text color="secondary">
                            尚未配置模型供应商，点击「添加供应商」开始配置。
                        </Text>
                    </VStack>
                ) : (
                    activeProvider &&
                    (() => {
                        const provider = activeProvider;
                        const mode =
                            modeById.get(provider.api_mode) ??
                            supportedModes[0];
                        const normalized = normalizedAddress(provider.base_url);
                        const needsKey =
                            !provider.api_key_configured ||
                            normalized !== provider.saved_base_url;
                        const remoteState = remoteModelsState[provider.id];
                        const isFetching = remoteState?.status === "loading";
                        const remoteModels = remoteState?.models ?? [];
                        const fetchError =
                            localFetchErrors[provider.id] ||
                            (remoteState?.status === "error"
                                ? remoteState.error
                                : "");
                        const enabledModelIds = new Set(
                            provider.models.map((item) => item.id),
                        );
                        const needle = provider.remoteQuery
                            .trim()
                            .toLowerCase();
                        const visibleRemote = needle
                            ? remoteModels.filter(
                                  (item) =>
                                      item.id.toLowerCase().includes(needle) ||
                                      item.name.toLowerCase().includes(needle),
                              )
                            : remoteModels;
                        const providerTitle =
                            provider.name.trim() ||
                            `供应商 ${activeProviderIndex + 1}`;

                        return (
                            <VStack gap={3} width="100%">
                                <HStack gap={2} vAlign="end" width="100%">
                                    <Selector
                                        label="当前供应商"
                                        options={providerOptions}
                                        value={String(provider.row)}
                                        width="100%"
                                        containerStyle={{
                                            flex: 1,
                                            minWidth: 0,
                                        }}
                                        onChange={(value) => {
                                            if (value == null) return;
                                            const row = Number(value);
                                            if (Number.isInteger(row)) {
                                                setSelectedRow(row);
                                            }
                                        }}
                                    />
                                    <IconButton
                                        label={`移除供应商 ${providerTitle}`}
                                        tooltip="移除供应商"
                                        icon={
                                            <Icon icon={TrashIcon} size="sm" />
                                        }
                                        size="md"
                                        variant="ghost"
                                        onClick={() =>
                                            removeProvider(provider.row)
                                        }
                                    />
                                </HStack>

                                <Divider variant="subtle" />

                                <VStack
                                    key={provider.row}
                                    gap={3}
                                    width="100%"
                                    data-agent-provider-card={provider.id}
                                >
                                    <HStack
                                        gap={2}
                                        vAlign="end"
                                        wrap="wrap"
                                        width="100%"
                                    >
                                        <TextInput
                                            label="供应商名称"
                                            placeholder="例如：DeepSeek / OpenAI"
                                            isRequired
                                            value={provider.name}
                                            onChange={(value) =>
                                                updateProvider(
                                                    provider.row,
                                                    (item) => ({
                                                        ...item,
                                                        name: value,
                                                    }),
                                                )
                                            }
                                        />
                                        <Selector
                                            label="API 模式"
                                            options={apiModeOptions}
                                            value={provider.api_mode}
                                            onChange={(value) => {
                                                if (!value) return;
                                                updateProvider(
                                                    provider.row,
                                                    (item) => ({
                                                        ...item,
                                                        api_mode: value,
                                                    }),
                                                );
                                            }}
                                        />
                                    </HStack>

                                    <TextInput
                                        label="服务地址"
                                        value={provider.base_url}
                                        onChange={(value) =>
                                            updateProvider(
                                                provider.row,
                                                (item) => ({
                                                    ...item,
                                                    base_url: value,
                                                }),
                                            )
                                        }
                                        type="url"
                                        isRequired
                                        autoCapitalize="none"
                                        hasAutoCorrect={false}
                                        hasSpellCheck={false}
                                        description="HTTP(S) 基础地址"
                                        labelTooltip={
                                            mode?.url_hint ??
                                            "支持 Responses API 的基础地址，请求时追加 /responses 与 /models。"
                                        }
                                    />

                                    <VStack gap={1.5} width="100%">
                                        <HStack
                                            gap={1.5}
                                            vAlign="center"
                                            wrap="wrap"
                                        >
                                            <Badge
                                                variant="neutral"
                                                label="机密字段"
                                            />
                                        </HStack>
                                        <TextInput
                                            label="API Key"
                                            type="password"
                                            autoComplete="new-password"
                                            autoCapitalize="none"
                                            hasAutoCorrect={false}
                                            hasSpellCheck={false}
                                            value={provider.api_key}
                                            onChange={(value) =>
                                                updateProvider(
                                                    provider.row,
                                                    (item) => ({
                                                        ...item,
                                                        api_key: value,
                                                    }),
                                                )
                                            }
                                            isRequired={needsKey}
                                            description={
                                                needsKey
                                                    ? provider.api_key_configured
                                                        ? "已更换地址，请重填密钥"
                                                        : "保存后不再回显明文"
                                                    : "已保存，留空保持不变"
                                            }
                                        />
                                    </VStack>

                                    <VStack gap={1.5} width="100%">
                                        <HStack gap={1} vAlign="center">
                                            <Text
                                                type="supporting"
                                                color="secondary"
                                            >
                                                思考深度
                                            </Text>
                                            <InfoPopover label="思考深度说明">
                                                该供应商下所有启用模型共用，全不选表示不支持思考。
                                            </InfoPopover>
                                        </HStack>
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
                                                        REASONING_EFFORT_LABELS[
                                                            effort
                                                        ]
                                                    }
                                                    value={provider.reasoning_efforts.includes(
                                                        effort,
                                                    )}
                                                    onChange={(checked) =>
                                                        toggleProviderEffort(
                                                            provider.row,
                                                            effort,
                                                            checked,
                                                        )
                                                    }
                                                />
                                            ))}
                                        </HStack>
                                    </VStack>

                                    <Divider variant="subtle" />

                                    <HStack
                                        hAlign="between"
                                        vAlign="center"
                                        gap={2}
                                        wrap="wrap"
                                        width="100%"
                                    >
                                        <HStack gap={1.5} vAlign="center">
                                            <Text
                                                as="h3"
                                                type="supporting"
                                                weight="semibold"
                                                color="secondary"
                                            >
                                                模型清单
                                            </Text>
                                            <Badge
                                                variant="neutral"
                                                label={provider.models.length.toLocaleString(
                                                    "zh-CN",
                                                )}
                                                style={{
                                                    fontVariantNumeric:
                                                        "tabular-nums",
                                                }}
                                            />
                                            <InfoPopover label="官方联网搜索说明">
                                                开启「官方联网搜索」后，主对话将向
                                                OpenAI Responses API 注入
                                                web_search
                                                工具，搜索出口经由上游模型供应商，不经过本地沙盒代理；纯内网或不支持原生搜索的中转模型请保持关闭。
                                            </InfoPopover>
                                        </HStack>
                                        <HStack
                                            gap={1.5}
                                            vAlign="center"
                                            wrap="wrap"
                                        >
                                            <Button
                                                type="button"
                                                label="获取模型列表"
                                                size="sm"
                                                variant="secondary"
                                                isLoading={isFetching}
                                                isDisabled={busy || isFetching}
                                                icon={
                                                    <Icon
                                                        icon={ArrowPathIcon}
                                                        size="sm"
                                                    />
                                                }
                                                onClick={() =>
                                                    handleFetchModels(provider)
                                                }
                                            />
                                            <Button
                                                type="button"
                                                label="手动添加模型"
                                                size="sm"
                                                variant="ghost"
                                                isDisabled={
                                                    provider.models.length >=
                                                    MAX_MODELS_PER_PROVIDER
                                                }
                                                onClick={() =>
                                                    addManualModel(provider.row)
                                                }
                                            />
                                        </HStack>
                                    </HStack>

                                    {fetchError && (
                                        <Banner
                                            status="error"
                                            title="获取模型列表失败"
                                            description={fetchError}
                                            data-selectable="true"
                                        />
                                    )}

                                    {remoteState?.status === "ready" && (
                                        <VStack
                                            gap={2}
                                            width="100%"
                                            padding={3}
                                            data-agent-remote-models={
                                                provider.id
                                            }
                                        >
                                            <HStack
                                                hAlign="between"
                                                vAlign="center"
                                                gap={2}
                                                wrap="wrap"
                                                width="100%"
                                            >
                                                <Text
                                                    type="supporting"
                                                    color="secondary"
                                                >
                                                    已获取{" "}
                                                    {remoteModels.length.toLocaleString(
                                                        "zh-CN",
                                                    )}{" "}
                                                    个远端模型，勾选即启用
                                                </Text>
                                                <HStack
                                                    gap={1.5}
                                                    vAlign="center"
                                                >
                                                    {remoteModels.length >
                                                        6 && (
                                                        <TextInput
                                                            type="search"
                                                            label="搜索远端模型"
                                                            isLabelHidden
                                                            size="sm"
                                                            placeholder="搜索远端模型…"
                                                            startIcon="search"
                                                            hasClear
                                                            width="min(180px, 100%)"
                                                            value={
                                                                provider.remoteQuery
                                                            }
                                                            onChange={(value) =>
                                                                updateProvider(
                                                                    provider.row,
                                                                    (item) => ({
                                                                        ...item,
                                                                        remoteQuery:
                                                                            value,
                                                                    }),
                                                                )
                                                            }
                                                        />
                                                    )}
                                                    <Button
                                                        type="button"
                                                        size="sm"
                                                        variant="ghost"
                                                        label={
                                                            provider.remoteOpen
                                                                ? "收起列表"
                                                                : "展开列表"
                                                        }
                                                        onClick={() =>
                                                            updateProvider(
                                                                provider.row,
                                                                (item) => ({
                                                                    ...item,
                                                                    remoteOpen:
                                                                        !item.remoteOpen,
                                                                }),
                                                            )
                                                        }
                                                    />
                                                </HStack>
                                            </HStack>
                                            {provider.remoteOpen &&
                                                (visibleRemote.length > 0 ? (
                                                    <ScrollableArea
                                                        axis="block"
                                                        overscroll="contain"
                                                        label={`${providerTitle} 远端模型列表`}
                                                        width="100%"
                                                        style={{
                                                            maxHeight: 220,
                                                        }}
                                                    >
                                                        <VStack
                                                            gap={1.5}
                                                            width="100%"
                                                        >
                                                            {visibleRemote.map(
                                                                (remote) => {
                                                                    const label =
                                                                        remote.name &&
                                                                        remote.name !==
                                                                            remote.id
                                                                            ? `${remote.name} (${remote.id})`
                                                                            : remote.id;
                                                                    return (
                                                                        <CheckboxInput
                                                                            key={
                                                                                remote.id
                                                                            }
                                                                            label={
                                                                                label
                                                                            }
                                                                            value={enabledModelIds.has(
                                                                                remote.id,
                                                                            )}
                                                                            onChange={(
                                                                                checked,
                                                                            ) =>
                                                                                toggleRemoteModel(
                                                                                    provider.row,
                                                                                    remote,
                                                                                    checked,
                                                                                )
                                                                            }
                                                                        />
                                                                    );
                                                                },
                                                            )}
                                                        </VStack>
                                                    </ScrollableArea>
                                                ) : (
                                                    <Text
                                                        type="supporting"
                                                        color="secondary"
                                                    >
                                                        {remoteModels.length > 0
                                                            ? "没有匹配的远端模型。"
                                                            : "远端未返回可用模型，可点击「手动添加模型」补充。"}
                                                    </Text>
                                                ))}
                                        </VStack>
                                    )}

                                    {provider.models.length === 0 ? (
                                        <Text
                                            type="supporting"
                                            color="secondary"
                                        >
                                            尚未启用模型，请点击「获取模型列表」勾选启用，或「手动添加模型」。
                                        </Text>
                                    ) : (
                                        <VStack gap={3} width="100%">
                                            {provider.models.map((item, i) => (
                                                <Fragment key={item.row}>
                                                    {i > 0 && (
                                                        <Divider variant="subtle" />
                                                    )}
                                                    <VStack
                                                        gap={2}
                                                        width="100%"
                                                    >
                                                        <HStack
                                                            gap={2}
                                                            vAlign="end"
                                                            wrap="wrap"
                                                        >
                                                            <TextInput
                                                                label={`模型 ID ${i + 1}`}
                                                                isRequired
                                                                value={item.id}
                                                                onChange={(v) =>
                                                                    editModel(
                                                                        provider.row,
                                                                        item.row,
                                                                        "id",
                                                                        v,
                                                                    )
                                                                }
                                                                autoCapitalize="none"
                                                                hasAutoCorrect={
                                                                    false
                                                                }
                                                                hasSpellCheck={
                                                                    false
                                                                }
                                                            />
                                                            <TextInput
                                                                label={`显示名称 ${i + 1}`}
                                                                isRequired
                                                                value={
                                                                    item.name
                                                                }
                                                                onChange={(v) =>
                                                                    editModel(
                                                                        provider.row,
                                                                        item.row,
                                                                        "name",
                                                                        v,
                                                                    )
                                                                }
                                                            />
                                                            <TextInput
                                                                label={`上下文窗口（tokens） ${i + 1}`}
                                                                isOptional
                                                                placeholder="留空使用默认值"
                                                                inputMode="numeric"
                                                                autoCapitalize="none"
                                                                hasAutoCorrect={
                                                                    false
                                                                }
                                                                hasSpellCheck={
                                                                    false
                                                                }
                                                                value={
                                                                    item.context_window
                                                                }
                                                                onChange={(v) =>
                                                                    editModel(
                                                                        provider.row,
                                                                        item.row,
                                                                        "context_window",
                                                                        v,
                                                                    )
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
                                                            <HStack
                                                                gap={3}
                                                                vAlign="center"
                                                                wrap="wrap"
                                                            >
                                                                <CheckboxInput
                                                                    label="支持图片输入"
                                                                    value={
                                                                        item.image_input
                                                                    }
                                                                    onChange={(
                                                                        checked,
                                                                    ) =>
                                                                        toggleModelImageInput(
                                                                            provider.row,
                                                                            item.row,
                                                                            checked,
                                                                        )
                                                                    }
                                                                />
                                                                <CheckboxInput
                                                                    label="官方联网搜索"
                                                                    value={
                                                                        item.web_search
                                                                    }
                                                                    onChange={(
                                                                        checked,
                                                                    ) =>
                                                                        toggleModelWebSearch(
                                                                            provider.row,
                                                                            item.row,
                                                                            checked,
                                                                        )
                                                                    }
                                                                />
                                                            </HStack>
                                                            <IconButton
                                                                label={`移除模型 ${i + 1}`}
                                                                icon={
                                                                    <Icon
                                                                        icon={
                                                                            TrashIcon
                                                                        }
                                                                        size="sm"
                                                                    />
                                                                }
                                                                tooltip="移除模型"
                                                                onClick={() =>
                                                                    removeModel(
                                                                        provider.row,
                                                                        item.row,
                                                                    )
                                                                }
                                                                variant="ghost"
                                                                size="sm"
                                                            />
                                                        </HStack>
                                                    </VStack>
                                                </Fragment>
                                            ))}
                                        </VStack>
                                    )}
                                </VStack>
                            </VStack>
                        );
                    })()
                )}
            </AgentSectionGroup>

            <AgentSectionGroup
                title="默认策略"
                info={
                    <InfoPopover label="默认策略说明">
                        权限判断模型、子智能体模型与任务监控模型留空时均跟随当前会话模型；任务监控思考深度默认关闭（不思考）以降低耗时与开销，开启且跟随会话模型时运行期自动对齐至最接近的受支持档位；全局最大并发请求数限制全站模型并发（1–100，默认
                        10），超限时自动排队不拒绝，主对话优先于子智能体与任务监控。
                    </InfoPopover>
                }
            >
                <Selector
                    label="默认模型"
                    options={modelOptions}
                    value={defaultId || undefined}
                    onChange={(v) => setDefault(v ?? "")}
                />
                <Selector
                    label="权限判断模型"
                    options={[
                        { value: "", label: "跟随会话模型" },
                        ...modelOptions,
                    ]}
                    value={permission}
                    onChange={(v) => setPermission(v ?? "")}
                />
                <Selector
                    label="子智能体模型"
                    options={[
                        { value: "", label: "跟随会话模型" },
                        ...modelOptions,
                    ]}
                    value={subagentModel}
                    onChange={(v) => setSubagentModel(v ?? "")}
                />
                <Selector
                    label="任务监控模型"
                    options={[
                        { value: "", label: "跟随会话模型" },
                        ...modelOptions,
                    ]}
                    value={monitorModel}
                    onChange={(v) => {
                        const nextModel = v ?? "";
                        setMonitorModel(nextModel);
                        const aligned = alignMonitorEffort(
                            providers,
                            nextModel,
                            monitorReasoningEffort,
                        );
                        if (aligned !== monitorReasoningEffort) {
                            setMonitorReasoningEffort(aligned);
                        }
                    }}
                />
                {(() => {
                    const monitorEfforts = effortsForMonitorModel(
                        providers,
                        monitorModel,
                    );
                    const effortLocked =
                        Boolean(monitorModel) && monitorEfforts.length === 0;
                    return (
                        <Selector
                            label="任务监控思考深度"
                            options={[
                                { value: "", label: "关闭（不思考）" },
                                ...monitorEfforts.map((effort) => ({
                                    value: effort,
                                    label: REASONING_EFFORT_LABELS[effort],
                                })),
                            ]}
                            value={monitorReasoningEffort}
                            isDisabled={effortLocked}
                            disabledMessage={
                                effortLocked
                                    ? "所选任务监控模型的供应商未启用思考深度"
                                    : undefined
                            }
                            onChange={(v) => setMonitorReasoningEffort(v ?? "")}
                        />
                    );
                })()}
                <VStack
                    gap={0}
                    width="100%"
                    onBlurCapture={validateConcurrencyOnBlur}
                >
                    <TextInput
                        label="全局最大并发请求数"
                        placeholder={`1–100（默认 ${DEFAULT_MAX_CONCURRENT_REQUESTS}）`}
                        inputMode="numeric"
                        autoCapitalize="none"
                        hasAutoCorrect={false}
                        hasSpellCheck={false}
                        value={maxConcurrentText}
                        onChange={(value) => {
                            setMaxConcurrentText(value);
                            if (concurrencyError) setConcurrencyError("");
                        }}
                        status={
                            concurrencyError
                                ? { type: "error", message: concurrencyError }
                                : undefined
                        }
                    />
                </VStack>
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
