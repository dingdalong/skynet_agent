import {
    formatReleaseVersion,
    isStoreCategory,
    STORE_CATEGORIES,
    storeCategoryLabel,
    type AppSummary,
    type StoreCategory,
} from "@skynet/contracts";

export interface ClientPackage {
    version: string;
    build: string;
    digest: string;
    size: number;
    description?: string;
    category?: StoreCategory;
    introduction?: string;
    release_notes?: string;
    icon?: string;
    screenshots?: string[];
    permissions: string[];
    network_origins: string[];
}

export interface CatalogEntry {
    app_id: string;
    name: string;
    version: string;
    online: boolean;
    client?: ClientPackage;
    is_test?: boolean;
    developer?: string;
}

export interface SettingDef {
    key: string;
    title: string;
    default_value?: string;
    secret?: boolean;
    required?: boolean;
}

export interface DeploySummary {
    memory_mib?: number;
    egress?: boolean;
    volume_mount_path?: string;
    settings?: SettingDef[];
}

export interface SettingValue {
    key: string;
    value?: string;
    configured?: boolean;
}

export interface SettingInput {
    key: string;
    value?: string;
    clear?: boolean;
}

export interface AiReviewFinding {
    rule_id: string;
    severity: string;
    file: string;
    line: number;
    title: string;
    detail: string;
    suggestion?: string;
}

export interface AiReview {
    status: string;
    verdict?: string;
    summary?: string;
    findings?: AiReviewFinding[];
    reviewer_model?: string;
    reviewed_at?: number;
    image_id?: string;
    error?: string;
    skipped_file_count?: number;
    skipped_files?: string[];
    commit_sha?: string;
    review_mode?: string;
    diff_summary?: string;
    base_commit_sha?: string;
}

export type StrongConfirmKind = "block" | "failed" | null;

export interface AiReviewSummary {
    label: string;
    badgeVariant: "success" | "warning" | "error" | "neutral";
    strongConfirmKind: StrongConfirmKind;
    findings: AiReviewFinding[];
    blockCount: number;
    warnCount: number;
    missing: boolean;
}

export interface ServiceVersion {
    name: string;
    request_id: string;
    image: string;
    image_id: string;
    commit_sha?: string;
    accepted: boolean;
    reviewer: string;
    client?: ClientPackage;
    deploy?: DeploySummary;
    ai_review?: AiReview;
    exception_note?: string;
    block_count?: number;
    override_risk?: boolean;
}

export interface CreatePending {
    request_id: string;
    name: string;
    description?: string;
    applicant_user_id: string;
    applicant_username: string;
}

export interface TestSlot {
    image: string;
    image_id: string;
    commit_sha?: string;
    version?: string;
    enabled: boolean;
    instances: number;
    transition?: string;
    client?: ClientPackage;
    deploy?: DeploySummary;
    updated_by?: string;
    ai_review?: AiReview;
    ai_review_running?: boolean;
}

export interface TestQuota {
    max_memory_mib: number;
    allow_egress: boolean;
    allow_volume: boolean;
}

export interface TestQuotaPending {
    request_id: string;
    max_memory_mib: number;
    allow_egress: boolean;
    allow_volume: boolean;
    applicant_user_id: string;
    applicant_username: string;
}

export interface Service {
    app_id: string;
    name: string;
    description?: string;
    created?: boolean;
    is_app_admin?: boolean;
    instances: number;
    enabled: boolean;
    transition: string;
    approved?: ServiceVersion;
    pending?: ServiceVersion;
    pending_create?: CreatePending;
    test_slot?: TestSlot;
    test_quota?: TestQuota;
    pending_test_quota?: TestQuotaPending;
    last?: ServiceVersion;
    desired: boolean;
    can_set_enabled: boolean;
    settings?: SettingValue[];
    test_settings?: SettingValue[];
    lifecycle_id?: string;
}

export interface Directory {
    catalog: CatalogEntry[];
    services: Service[];
    administrator: boolean;
}

export interface StoreApp {
    key: string;
    name: string;
    appId: string;
    version?: string;
    developer?: string;
    category?: StoreCategory;
    description?: string;
    introduction?: string;
    releaseNotes?: string;
    icon?: string;
    screenshots?: string[];
    assetDigest?: string;
    /** Installed copy that belongs to this listing (built-in or from the current gateway). */
    localApp?: AppSummary;
    /** Same ID installed from another gateway; this listing cannot replace it. */
    conflict?: AppSummary;
    /** Installed from another gateway's App Center. */
    foreign?: boolean;
    client?: ClientPackage;
    online?: boolean;
    listed: boolean;
}

export type StoreCategoryFilter = "all" | StoreCategory;

export interface ReleaseReadinessItem {
    key:
        | "description"
        | "category"
        | "introduction"
        | "releaseNotes"
        | "icon"
        | "screenshots";
    label: string;
    ready: boolean;
    hint: string;
}

export type ServiceFilter =
    "all" | "pending" | "running" | "stopped" | "attention";

export type ServiceDetailScope = "production" | "test" | "pending";

export interface SettingDefsValidation {
    valid: boolean;
    reason?: string;
}

export function serviceHasPending(service: Service): boolean {
    return Boolean(
        service.pending || service.pending_create || service.pending_test_quota,
    );
}

export function availableServiceScopes(service: Service): ServiceDetailScope[] {
    const scopes: ServiceDetailScope[] = [];
    const hasPending = serviceHasPending(service);
    if (
        service.approved ||
        service.can_set_enabled ||
        (!service.test_slot && !hasPending)
    ) {
        scopes.push("production");
    }
    if (service.test_slot) {
        scopes.push("test");
    }
    if (hasPending) {
        scopes.push("pending");
    }
    return scopes;
}

export function defaultServiceScope(
    service: Service,
    preferred?: ServiceDetailScope,
): ServiceDetailScope {
    const scopes = availableServiceScopes(service);
    if (preferred && scopes.includes(preferred)) return preferred;
    if (!service.approved && scopes.includes("pending")) return "pending";
    if (!service.approved && scopes.includes("test")) return "test";
    return scopes[0] ?? "production";
}

export const LIST_PAGE_SIZE = 24;

export function nextListVisibleLimit(
    current: number,
    step = LIST_PAGE_SIZE,
): number {
    return Math.max(LIST_PAGE_SIZE, current) + step;
}

export function serviceScopeLabel(scope: ServiceDetailScope): string {
    switch (scope) {
        case "production":
            return "正式服务";
        case "test":
            return "隔离测试槽";
        case "pending":
            return "待审申请";
    }
}

export function validateSettingDefs(
    defs: ReadonlyArray<SettingDef>,
): SettingDefsValidation {
    const seenKeys = new Set<string>();
    const seenTitles = new Set<string>();
    for (const def of defs) {
        const key = def.key?.trim() ?? "";
        const title = def.title?.trim() ?? "";
        if (!key || !title) {
            return {
                valid: false,
                reason: "部分运行参数缺少显示名称或标识，为避免误配置已暂停保存，请联系开发者修正部署定义。",
            };
        }
        if (seenKeys.has(key) || seenTitles.has(title)) {
            return {
                valid: false,
                reason: "存在重名且无法区分的运行参数，为避免误配置已暂停保存，请联系开发者修正部署定义。",
            };
        }
        seenKeys.add(key);
        seenTitles.add(title);
    }
    return { valid: true };
}

export function buildSettingInputs(
    defs: ReadonlyArray<SettingDef>,
    saved: ReadonlyArray<SettingValue> = [],
    drafts: Record<string, string> = {},
    clears: Record<string, boolean> = {},
): SettingInput[] {
    const savedByKey = new Map(saved.map((item) => [item.key, item]));
    const inputs: SettingInput[] = [];
    for (const def of defs) {
        const stored = savedByKey.get(def.key);
        const hasSaved = Boolean(stored?.configured);
        if (clears[def.key]) {
            if (hasSaved) inputs.push({ key: def.key, clear: true });
            continue;
        }
        if (!Object.hasOwn(drafts, def.key)) continue;
        const raw = drafts[def.key];
        if (def.secret) {
            if (raw !== "") inputs.push({ key: def.key, value: raw });
            continue;
        }
        if (hasSaved) {
            if (raw !== (stored?.value ?? "")) {
                inputs.push({ key: def.key, value: raw });
            }
        } else if (raw !== "") {
            inputs.push({ key: def.key, value: raw });
        }
    }
    return inputs;
}

function escapeRegExp(raw: string): string {
    return raw.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function formatSettingsError(
    rawError: string,
    defs: ReadonlyArray<SettingDef>,
): string {
    let text = rawError.trim();
    if (!text) return "保存运行参数失败，请检查填写内容后重试。";
    const sorted = [...defs]
        .filter((def) => def.key.trim() && def.title.trim())
        .sort((a, b) => b.key.length - a.key.length);
    for (const def of sorted) {
        const key = def.key.trim();
        const title = def.title.trim();
        const pattern = new RegExp(
            `(?<![A-Za-z0-9_])${escapeRegExp(key)}(?![A-Za-z0-9_])`,
            "g",
        );
        text = text.replace(pattern, `「${title}」`);
    }
    return text;
}

export function productionSaveActionMeta(
    service: Pick<Service, "enabled" | "desired">,
): { buttonLabel: string; impactText: string } {
    if (service.enabled || service.desired) {
        return {
            buttonLabel: "保存并重启",
            impactText: "保存后，正在运行的服务将自动重启。",
        };
    }
    return {
        buttonLabel: "保存参数",
        impactText: "服务当前未运行，保存的参数将在下次启用时生效。",
    };
}

export function testSaveActionMeta(testSlot: Pick<TestSlot, "enabled">): {
    buttonLabel: string;
    impactText: string;
} {
    if (testSlot.enabled) {
        return {
            buttonLabel: "保存并重启",
            impactText:
                "仅用于隔离测试槽，与正式环境隔离；保存后将自动重启测试槽。",
        };
    }
    return {
        buttonLabel: "保存并启动测试槽",
        impactText:
            "仅用于隔离测试槽，与正式环境隔离；保存后将自动启动测试槽。",
    };
}

export interface ServiceStatusMeta {
    label: string;
    description: string;
    badgeVariant: "error" | "warning" | "success" | "neutral";
    dotVariant: "error" | "warning" | "success" | "neutral";
    pulsing: boolean;
    failed: boolean;
    changing: boolean;
    attention: boolean;
    nextEnabled: boolean;
    toggleLabel: string;
}

export interface ServiceSummary {
    total: number;
    running: number;
    pending: number;
    stopped: number;
    attention: number;
}

export function releaseReadinessItems(
    pkg?: ClientPackage,
): ReleaseReadinessItem[] {
    const desc = (pkg?.description ?? "").trim();
    const descLen = [...desc].length;
    const intro = (pkg?.introduction ?? "").trim();
    const introLen = [...intro].length;
    const notes = (pkg?.release_notes ?? "").trim();
    const notesLen = [...notes].length;
    const shots = pkg?.screenshots ?? [];
    return [
        {
            key: "description",
            label: "一句话简介",
            ready: descLen >= 4 && descLen <= 120,
            hint:
                descLen >= 4 && descLen <= 120
                    ? `${descLen} 字`
                    : "需 4–120 字（description）",
        },
        {
            key: "category",
            label: "应用分类",
            ready: isStoreCategory(pkg?.category),
            hint: isStoreCategory(pkg?.category)
                ? storeCategoryLabel(pkg.category)
                : "需填写 7 个平台分类之一（store.category）",
        },
        {
            key: "introduction",
            label: "详细介绍",
            ready: introLen >= 10 && introLen <= 2000,
            hint:
                introLen >= 10 && introLen <= 2000
                    ? `${introLen} 字`
                    : "需 10–2000 字（store.introduction）",
        },
        {
            key: "releaseNotes",
            label: "版本更新说明",
            ready: notesLen >= 4 && notesLen <= 500,
            hint:
                notesLen >= 4 && notesLen <= 500
                    ? `${notesLen} 字`
                    : "需 4–500 字（store.releaseNotes）",
        },
        {
            key: "icon",
            label: "应用图标",
            ready: Boolean(pkg?.icon && pkg.icon.startsWith("store/")),
            hint:
                pkg?.icon && pkg.icon.startsWith("store/")
                    ? pkg.icon
                    : "需 256–1024px 正方形 PNG/WebP（store.icon）",
        },
        {
            key: "screenshots",
            label: "应用展示图",
            ready: shots.length >= 1 && shots.length <= 5,
            hint:
                shots.length >= 1 && shots.length <= 5
                    ? `已提供 ${shots.length} 张`
                    : "需 1–5 张 PNG/WebP/JPEG（store.screenshots）",
        },
    ];
}

export function formatVersionBadge(version?: string): string {
    const trimmed = formatReleaseVersion(version);
    if (!trimmed) return "";
    return /^[vV]/.test(trimmed) ? trimmed : `v${trimmed}`;
}

export function formatUpdateTransition(
    localVersion?: string,
    nextVersion?: string,
    sizeLabel?: string,
): string {
    const current = formatReleaseVersion(localVersion);
    const next = formatReleaseVersion(nextVersion);
    const versionPart =
        current && next
            ? current === next
                ? `${next} · 有新构建`
                : `${current} → ${next}`
            : next || current;
    return [versionPart, sizeLabel?.trim() ?? ""].filter(Boolean).join(" · ");
}

export function formatPackageMeta(
    version?: string,
    sizeLabel?: string,
): string {
    return [formatReleaseVersion(version), sizeLabel?.trim()]
        .filter(Boolean)
        .join(" · ");
}

export function shortImageId(imageId?: string): string {
    const trimmed = imageId?.trim() ?? "";
    if (!trimmed) return "—";
    const match = trimmed.match(/^([a-z0-9]+):([0-9a-f]{12})[0-9a-f]+$/i);
    if (match) return `${match[1]}:${match[2]}`;
    if (trimmed.length > 24) return `${trimmed.slice(0, 21)}…`;
    return trimmed;
}

export function formatMemoryMiB(memoryMiB?: number): string {
    if (!memoryMiB || memoryMiB <= 0) return "默认 (512 MiB)";
    if (memoryMiB >= 1024 && memoryMiB % 1024 === 0) {
        return `${memoryMiB / 1024} GiB`;
    }
    return `${memoryMiB} MiB`;
}

export function missingRequiredSettings(
    deploy?: DeploySummary,
    saved: SettingValue[] = [],
    drafts: Record<string, string> = {},
    clears: Record<string, boolean> = {},
): SettingDef[] {
    const defs = deploy?.settings ?? [];
    if (!defs.length) return [];
    const savedByKey = new Map(saved.map((item) => [item.key, item]));
    return defs.filter((def) => {
        if (!def.required) return false;
        const cleared = clears[def.key] === true;
        const hasDraft = Object.hasOwn(drafts, def.key);
        const draft = drafts[def.key] ?? "";
        const stored = savedByKey.get(def.key);
        if (def.secret) {
            if (draft !== "") return false;
            if (!cleared && stored?.configured) return false;
            return true;
        }
        if (hasDraft) return draft === "";
        if (cleared) return !(def.default_value ?? "");
        if (stored?.configured) return (stored.value ?? "") === "";
        return !(def.default_value ?? "");
    });
}

export function hasPendingMissingRequired(service: Service): boolean {
    return (
        missingRequiredSettings(service.pending?.deploy, service.settings)
            .length > 0
    );
}

export function summarizeAiReview(review?: AiReview): AiReviewSummary {
    if (!review || !review.status) {
        return {
            label: "缺少 AI 审查",
            badgeVariant: "error",
            strongConfirmKind: null,
            findings: [],
            blockCount: 0,
            warnCount: 0,
            missing: true,
        };
    }
    if (review.status === "failed") {
        return {
            label: "AI 审查未完成",
            badgeVariant: "error",
            strongConfirmKind: "failed",
            findings: [],
            blockCount: 0,
            warnCount: 0,
            missing: false,
        };
    }
    const findings = [...(review.findings ?? [])].sort((a, b) => {
        if (a.severity !== b.severity) {
            return a.severity === "block" ? -1 : 1;
        }
        if (a.rule_id !== b.rule_id) {
            return a.rule_id.localeCompare(b.rule_id);
        }
        if (a.file !== b.file) {
            return a.file.localeCompare(b.file);
        }
        return a.line - b.line;
    });
    const blockCount = findings.filter(
        (item) => item.severity === "block",
    ).length;
    const warnCount = findings.length - blockCount;
    if (review.verdict === "block") {
        return {
            label: blockCount > 0 ? `AI 高风险（${blockCount}）` : "AI 高风险",
            badgeVariant: "error",
            strongConfirmKind: "block",
            findings,
            blockCount,
            warnCount,
            missing: false,
        };
    }
    if (review.verdict === "warn") {
        return {
            label: warnCount > 0 ? `AI 有警示（${warnCount}）` : "AI 有警示",
            badgeVariant: "warning",
            strongConfirmKind: null,
            findings,
            blockCount,
            warnCount,
            missing: false,
        };
    }
    return {
        label: "AI 通过",
        badgeVariant: "success",
        strongConfirmKind: null,
        findings,
        blockCount,
        warnCount,
        missing: false,
    };
}

export function pendingNeedsInspect(service: Service): boolean {
    if (!service.pending) return false;
    const summary = summarizeAiReview(service.pending.ai_review);
    return (
        Boolean(service.pending.client) ||
        hasPendingMissingRequired(service) ||
        summary.strongConfirmKind !== null ||
        summary.missing
    );
}

function tokenizeQuery(query: string): string[] {
    return query.trim().toLocaleLowerCase().split(/\s+/).filter(Boolean);
}

function matchesTokens(
    tokens: string[],
    fields: (string | undefined)[],
): boolean {
    if (!tokens.length) return true;
    const haystack = fields
        .filter((value): value is string => Boolean(value))
        .join(" ")
        .toLocaleLowerCase();
    return tokens.every((token) => haystack.includes(token));
}

function fromGateway(app: AppSummary, gateway?: string): boolean {
    return (
        app.source === "builtin" ||
        (app.source === "catalog" &&
            gateway !== undefined &&
            app.distributor === gateway)
    );
}

export function buildStoreApps(
    directory?: Directory,
    localApps: AppSummary[] = [],
    gateway?: string,
): StoreApp[] {
    if (!directory) return [];
    const localById = new Map(localApps.map((item) => [item.id, item]));
    return (directory.catalog ?? []).map(
        ({ app_id: appId, name, version, client, online, developer }) => {
            const local = localById.get(appId);
            const owned = local && fromGateway(local, gateway);
            const ownedLocal = owned ? local : undefined;
            const rawCategory = client?.category ?? ownedLocal?.category;
            const category = isStoreCategory(rawCategory)
                ? rawCategory
                : undefined;
            const description =
                client?.description || ownedLocal?.description || undefined;
            const introduction =
                client?.introduction || ownedLocal?.introduction || undefined;
            const releaseNotes =
                client?.release_notes || ownedLocal?.releaseNotes || undefined;
            const clientHasAssets = Boolean(
                client?.icon || (client?.screenshots?.length ?? 0) > 0,
            );
            const icon = client?.icon || ownedLocal?.icon || undefined;
            const screenshots =
                client?.screenshots && client.screenshots.length > 0
                    ? client.screenshots
                    : ownedLocal?.screenshots &&
                        ownedLocal.screenshots.length > 0
                      ? ownedLocal.screenshots
                      : [];
            const assetDigest = clientHasAssets
                ? client?.digest
                : ownedLocal?.digest;
            return {
                key: appId,
                name,
                appId,
                version,
                developer:
                    developer ||
                    (ownedLocal?.source === "builtin" ? "平台内置" : undefined),
                category,
                description,
                introduction,
                releaseNotes,
                icon,
                screenshots,
                assetDigest,
                client,
                online,
                localApp: ownedLocal,
                conflict: owned ? undefined : local,
                listed: true,
            };
        },
    );
}

export function availableCategories(items: StoreApp[]): StoreCategory[] {
    const present = new Set<StoreCategory>();
    for (const item of items) {
        if (item.category && isStoreCategory(item.category)) {
            present.add(item.category);
        }
    }
    return STORE_CATEGORIES.filter((cat) => present.has(cat));
}

export function featuredStoreApps(items: StoreApp[], maxCount = 2): StoreApp[] {
    return items
        .filter(
            (item) =>
                Boolean(item.assetDigest) &&
                (item.screenshots?.length ?? 0) > 0,
        )
        .slice(0, maxCount);
}

export function filterStoreApps(
    items: StoreApp[],
    query: string,
    category: StoreCategoryFilter = "all",
): StoreApp[] {
    const tokens = tokenizeQuery(query);
    return items.filter((item) => {
        if (category !== "all" && item.category !== category) return false;
        return matchesTokens(tokens, [
            item.name,
            item.appId,
            item.version,
            item.developer,
            item.category ? storeCategoryLabel(item.category) : undefined,
            item.description ?? item.client?.description,
            item.introduction ?? item.client?.introduction,
            item.client?.version,
        ]);
    });
}

export function installedStoreApps(
    catalog: StoreApp[],
    apps: AppSummary[],
    gateway?: string,
): StoreApp[] {
    const listed = new Map(catalog.map((app) => [app.appId, app]));
    return apps.map((app) => {
        const item = listed.get(app.id);
        if (item?.localApp === app) return item;
        return {
            key: app.id,
            appId: app.id,
            name: app.name,
            developer: app.source === "builtin" ? "平台内置" : undefined,
            category: isStoreCategory(app.category) ? app.category : undefined,
            description: app.description,
            introduction: app.introduction,
            releaseNotes: app.releaseNotes,
            icon: app.icon,
            screenshots: app.screenshots ?? [],
            assetDigest: app.digest,
            localApp: app,
            foreign: app.source === "catalog" && app.distributor !== gateway,
            listed: false,
        };
    });
}

export type StoreAction =
    "get" | "update" | "open" | "browse" | "other-source" | "unavailable";

export function storeAction(
    app: StoreApp,
    canInstall: boolean,
    sameDistributor: boolean,
): StoreAction {
    if (app.conflict) return "other-source";
    if (app.localApp) {
        if (
            canInstall &&
            sameDistributor &&
            app.localApp.source === "catalog" &&
            app.client &&
            app.localApp.digest !== app.client.digest
        )
            return "update";
        return "open";
    }
    if (!app.client) return "unavailable";
    if (!canInstall) return "browse";
    return sameDistributor ? "get" : "other-source";
}

export function addedGrants(client: ClientPackage, installed?: AppSummary) {
    return {
        permissions: (client.permissions ?? []).filter(
            (value) => !installed?.permissions.includes(value),
        ),
        origins: (client.network_origins ?? []).filter(
            (value) => !installed?.networkOrigins.includes(value),
        ),
    };
}

export function serviceHeaderStatusMeta(
    service: Service,
    scope: ServiceDetailScope,
): {
    label: string;
    badgeVariant: "error" | "warning" | "success" | "neutral";
} {
    if (scope === "test" && service.test_slot) {
        return service.test_slot.enabled
            ? { label: "运行中", badgeVariant: "success" }
            : { label: "启动中/未就绪", badgeVariant: "warning" };
    }
    if (scope === "pending") {
        return { label: "待审批", badgeVariant: "warning" };
    }
    const status = serviceStatusMeta(service);
    return { label: status.label, badgeVariant: status.badgeVariant };
}

export function serviceStatusMeta(service: Service): ServiceStatusMeta {
    const transition = service.transition ?? "";
    const failed = transition.endsWith("_failed");
    const changing = transition === "enabling" || transition === "disabling";
    const unavailable = transition === "unavailable";
    const attention = failed || changing || unavailable;
    const nextEnabled = !service.enabled && transition !== "disable_failed";
    const toggleLabel = failed ? "重试变更" : nextEnabled ? "启用" : "停用";

    if (transition === "enabling") {
        return {
            label: "正在启动",
            description: "正在拉起应用容器并等待服务就绪。",
            badgeVariant: "warning",
            dotVariant: "warning",
            pulsing: true,
            failed: false,
            changing: true,
            attention: true,
            nextEnabled,
            toggleLabel,
        };
    }
    if (transition === "disabling") {
        return {
            label: "正在停用",
            description: "正在结束在途任务并停止应用容器。",
            badgeVariant: "warning",
            dotVariant: "warning",
            pulsing: true,
            failed: false,
            changing: true,
            attention: true,
            nextEnabled,
            toggleLabel,
        };
    }
    if (transition === "enable_failed") {
        return {
            label: "启动失败",
            description: "上次启用未能完成，请检查服务状态后重试变更。",
            badgeVariant: "error",
            dotVariant: "error",
            pulsing: false,
            failed: true,
            changing: false,
            attention: true,
            nextEnabled,
            toggleLabel,
        };
    }
    if (transition === "disable_failed") {
        return {
            label: "停用未完成",
            description: "上次停用未完全结束，请先重试停用以完成服务下线。",
            badgeVariant: "error",
            dotVariant: "error",
            pulsing: false,
            failed: true,
            changing: false,
            attention: true,
            nextEnabled,
            toggleLabel,
        };
    }
    if (unavailable) {
        return {
            label: "连接中断",
            description: "当前与该应用服务实例失去连接，正在等待恢复。",
            badgeVariant: "error",
            dotVariant: "error",
            pulsing: false,
            failed: false,
            changing: false,
            attention: true,
            nextEnabled,
            toggleLabel,
        };
    }
    if (service.enabled) {
        return {
            label: "运行中",
            description: "服务已启用并对外提供能力。",
            badgeVariant: "success",
            dotVariant: "success",
            pulsing: false,
            failed: false,
            changing: false,
            attention: false,
            nextEnabled,
            toggleLabel,
        };
    }
    if (service.desired) {
        return {
            label: "等待启动",
            description: "已标记为期望启用，正在等待实例注册上线。",
            badgeVariant: "warning",
            dotVariant: "warning",
            pulsing: false,
            failed: false,
            changing: false,
            attention: false,
            nextEnabled,
            toggleLabel,
        };
    }
    if (service.pending_create && !service.approved) {
        return {
            label: "立项待审",
            description: "新建应用立项申请等待应用中心管理员批准。",
            badgeVariant: "warning",
            dotVariant: "warning",
            pulsing: false,
            failed: false,
            changing: false,
            attention: false,
            nextEnabled,
            toggleLabel,
        };
    }
    if (service.pending_test_quota && !service.approved) {
        return {
            label: "资源待审",
            description: "测试槽超出默认资源基线，等待应用中心管理员批准。",
            badgeVariant: "warning",
            dotVariant: "warning",
            pulsing: false,
            failed: false,
            changing: false,
            attention: false,
            nextEnabled,
            toggleLabel,
        };
    }
    if (service.test_slot && !service.approved) {
        const missingTest = missingRequiredSettings(
            service.test_slot.deploy,
            service.test_settings,
        );
        if (missingTest.length > 0) {
            return {
                label: "测试缺参数",
                description:
                    "测试槽存在未配置的必填参数，请前往服务详情填写并保存后自动启动。",
                badgeVariant: "warning",
                dotVariant: "warning",
                pulsing: false,
                failed: false,
                changing: false,
                attention: true,
                nextEnabled,
                toggleLabel,
            };
        }
        return {
            label: service.test_slot.enabled ? "测试中" : "测试槽待就绪",
            description: "应用已在隔离测试槽部署，尚未正式发布。",
            badgeVariant: service.test_slot.enabled ? "warning" : "neutral",
            dotVariant: service.test_slot.enabled ? "warning" : "neutral",
            pulsing: false,
            failed: false,
            changing: false,
            attention: false,
            nextEnabled,
            toggleLabel,
        };
    }
    return {
        label: "未运行",
        description: "服务当前处于停用或未上架运行状态。",
        badgeVariant: "neutral",
        dotVariant: "neutral",
        pulsing: false,
        failed: false,
        changing: false,
        attention: false,
        nextEnabled,
        toggleLabel,
    };
}

export function servicePendingBadges(
    service: Service,
    primaryLabel: string,
): string[] {
    const labels: string[] = [];
    if (service.pending_create) labels.push("立项待审");
    if (service.pending_test_quota) labels.push("资源待审");
    if (service.pending) {
        labels.push(service.approved ? "更新待审" : "首次上架待审");
    }
    return labels.filter((label) => label !== primaryLabel);
}

export function summarizeServices(services: Service[]): ServiceSummary {
    let running = 0;
    let pending = 0;
    let stopped = 0;
    let attention = 0;
    for (const service of services) {
        const status = serviceStatusMeta(service);
        if (service.enabled) running += 1;
        else stopped += 1;
        if (
            service.pending ||
            service.pending_create ||
            service.pending_test_quota
        )
            pending += 1;
        if (status.attention) attention += 1;
    }
    return {
        total: services.length,
        running,
        pending,
        stopped,
        attention,
    };
}

export function filterServices(
    services: Service[],
    query: string,
    filter: ServiceFilter = "all",
): Service[] {
    const tokens = tokenizeQuery(query);
    return services.filter((service) => {
        const status = serviceStatusMeta(service);
        if (
            filter === "pending" &&
            !service.pending &&
            !service.pending_create &&
            !service.pending_test_quota
        )
            return false;
        if (filter === "running" && !service.enabled) return false;
        if (filter === "stopped" && service.enabled) return false;
        if (filter === "attention" && !status.attention) return false;
        return matchesTokens(tokens, [
            service.name,
            service.app_id,
            service.description,
            service.approved?.name,
            service.approved?.image,
            service.pending?.name,
            service.pending?.image,
            service.pending_create?.name,
            service.pending_create?.applicant_username,
            service.pending_test_quota?.applicant_username,
            service.test_slot?.image,
            service.last?.reviewer,
            service.last?.image,
            status.label,
        ]);
    });
}

export function formatAiReviewModeLabel(review?: AiReview): string {
    if (!review?.review_mode) return "";
    if (review.review_mode === "incremental") return "增量审查";
    if (review.review_mode === "full") return "全量审查";
    return review.review_mode;
}

export function serviceDisplayName(service: Service): string {
    return (
        service.name?.trim() ||
        service.approved?.name?.trim() ||
        service.pending?.name?.trim() ||
        service.pending_create?.name?.trim() ||
        service.app_id
    );
}

export interface EmptyStateCopy {
    title: string;
    description: string;
    actionLabel?: string;
}

export function discoverEmptyState(
    query: string,
    category: StoreCategoryFilter = "all",
): EmptyStateCopy {
    if (query.trim()) {
        return {
            title: "没有找到匹配的应用",
            description:
                category !== "all"
                    ? `「${storeCategoryLabel(category)}」分类下暂无匹配结果，试试更换关键词或切换全部分类。`
                    : "试试更换关键词。",
            actionLabel: category !== "all" ? "重置筛选" : "清除搜索",
        };
    }
    if (category !== "all") {
        return {
            title: `「${storeCategoryLabel(category)}」暂无应用`,
            description: "该分类下目前没有可获取的应用。",
            actionLabel: "查看全部应用",
        };
    }
    return {
        title: "暂无可探索的应用",
        description: "获批的应用会出现在这里。",
    };
}

export function installedEmptyState(
    totalCount: number,
    query: string,
): EmptyStateCopy {
    if (totalCount > 0 && query.trim()) {
        return {
            title: "没有找到匹配的已安装应用",
            description: "试试更换关键词或清除搜索条件。",
            actionLabel: "清除搜索",
        };
    }
    return {
        title: "暂无已安装应用",
        description: "从探索页获取应用。",
    };
}

export function servicesEmptyState(totalCount: number): EmptyStateCopy {
    if (totalCount === 0) {
        return {
            title: "暂无已注册服务",
            description: "新提交或获批的应用服务会显示在这里。",
        };
    }
    return {
        title: "没有找到匹配的服务",
        description: "试试切换状态筛选或更换搜索关键词。",
        actionLabel: "重置筛选",
    };
}
