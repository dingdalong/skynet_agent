import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { AppSummary } from "@skynet/contracts";
import { AppPage } from "../builtins/app-center/src/AppPage";
import { DiscoverPage } from "../builtins/app-center/src/DiscoverPage";
import { InstalledPage } from "../builtins/app-center/src/InstalledPage";
import { ServiceDetailPage } from "../builtins/app-center/src/ServiceDetailPage";
import { ServicesPage } from "../builtins/app-center/src/ServicesPage";
import {
    addedGrants,
    availableCategories,
    availableServiceScopes,
    buildSettingInputs,
    buildStoreApps,
    defaultServiceScope,
    discoverEmptyState,
    featuredStoreApps,
    filterServices,
    filterStoreApps,
    formatAiReviewModeLabel,
    formatMemoryMiB,
    formatPackageMeta,
    formatSettingsError,
    formatUpdateTransition,
    formatVersionBadge,
    hasPendingMissingRequired,
    installedEmptyState,
    installedStoreApps,
    LIST_PAGE_SIZE,
    missingRequiredSettings,
    nextListVisibleLimit,
    pendingNeedsInspect,
    productionSaveActionMeta,
    releaseReadinessItems,
    serviceDisplayName,
    serviceHeaderStatusMeta,
    servicePendingBadges,
    serviceScopeLabel,
    servicesEmptyState,
    serviceStatusMeta,
    shortImageId,
    storeAction,
    summarizeAiReview,
    summarizeServices,
    testSaveActionMeta,
    validateSettingDefs,
    type Directory,
    type Service,
    type StoreApp,
} from "../builtins/app-center/src/presentation";

const localApps: AppSummary[] = [
    {
        id: "agent",
        name: "Agent",
        version: "1.1.0",
        digest: "a".repeat(64),
        category: "productivity",
        description: "连接 Gateway，与 Agent 对话并协作处理任务。",
        introduction:
            "Skynet Agent 是面向个人与团队的智能协作助手，支持多轮流式对话与沙盒子应用开发。",
        releaseNotes: "支持多轮流式对话与上架前 AI 辅助审查。",
        icon: "store/icon.webp",
        screenshots: ["store/screenshots/01.webp"],
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: ["network", "user.identity"],
        status: "running",
        pid: 1001,
        actions: {},
    },
    {
        id: "app-center",
        name: "应用中心",
        version: "1.1.0",
        digest: "b".repeat(64),
        category: "utilities",
        description: "发现、获取和管理应用。",
        introduction: "应用中心用于发现、获取、更新与管理平台内的业务子应用。",
        releaseNotes: "升级 App Store 风格展示与审批预览。",
        icon: "store/icon.webp",
        screenshots: ["store/screenshots/01.webp"],
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: ["user.identity"],
        status: "stopped",
        pid: 0,
        actions: {},
    },
];

function makeService(partial: Partial<Service> & { app_id: string }): Service {
    return {
        name: "",
        instances: 0,
        enabled: false,
        transition: "",
        desired: false,
        can_set_enabled: false,
        ...partial,
    };
}

describe("app-center presentation helpers", () => {
    it("computes categories, featured picks, and 6-item release readiness checklist", () => {
        const directory: Directory = {
            catalog: [
                {
                    app_id: "agent",
                    name: "Agent",
                    online: true,
                    version: "1.1.0",
                    developer: "平台内置",
                },
                {
                    app_id: "app-center",
                    name: "应用中心",
                    online: true,
                    version: "2.6.7",
                    developer: "平台内置",
                },
                {
                    app_id: "notes",
                    name: "云笔记",
                    online: true,
                    version: "1.0.0",
                    developer: "alice",
                    client: {
                        version: "1.0.0",
                        build: "1".repeat(12),
                        digest: "1".repeat(64),
                        size: 2048,
                        description: "随手记下灵感与清单",
                        category: "productivity",
                        introduction:
                            "一款轻量多端云笔记应用，支持快速检索与分组管理。",
                        release_notes: "首个版本发布，支持基础笔记管理。",
                        icon: "store/icon.png",
                        screenshots: ["store/screenshots/01.png"],
                        permissions: ["storage"],
                        network_origins: [],
                    },
                },
                {
                    app_id: "plain",
                    name: "仅服务端",
                    online: true,
                    version: "1.0.0",
                },
            ],
            services: [],
            administrator: false,
        };
        const items = buildStoreApps(directory, localApps);
        expect(availableCategories(items)).toEqual([
            "productivity",
            "utilities",
        ]);
        expect(featuredStoreApps(items, 2).map((x) => x.appId)).toEqual([
            "agent",
            "app-center",
        ]);
        expect(
            filterStoreApps(items, "", "productivity").map((x) => x.appId),
        ).toEqual(["agent", "notes"]);
        expect(
            filterStoreApps(items, "alice", "all").map((x) => x.appId),
        ).toEqual(["notes"]);

        const completeChecklist = releaseReadinessItems(
            directory.catalog[2].client,
        );
        expect(completeChecklist).toHaveLength(6);
        expect(completeChecklist.every((entry) => entry.ready)).toBe(true);

        const incompleteChecklist = releaseReadinessItems({
            version: "0.1.0",
            build: "2".repeat(12),
            digest: "2".repeat(64),
            size: 512,
            description: "短",
            permissions: [],
            network_origins: [],
        });
        expect(incompleteChecklist.filter((entry) => entry.ready)).toEqual([]);
    });

    it("formats version badges and shortens long docker digests", () => {
        expect(formatVersionBadge("1.2.3+012345abcdef")).toBe("v1.2.3");
        expect(formatVersionBadge("1.2.3-rc.1+012345abcdef")).toBe(
            "v1.2.3-rc.1",
        );
        expect(formatVersionBadge("v2.0.0")).toBe("v2.0.0");
        expect(formatVersionBadge("  ")).toBe("");
        expect(
            shortImageId(
                "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            ),
        ).toBe("sha256:0123456789ab");
        expect(shortImageId("short-id")).toBe("short-id");
        expect(shortImageId("abcdefghijklmnopqrstuvwxyz")).toBe(
            "abcdefghijklmnopqrstu…",
        );
        expect(shortImageId("")).toBe("—");
        expect(
            formatAiReviewModeLabel({
                status: "completed",
                review_mode: "incremental",
            }),
        ).toBe("增量审查");
        expect(
            formatAiReviewModeLabel({
                status: "completed",
                review_mode: "full",
            }),
        ).toBe("全量审查");
        expect(formatAiReviewModeLabel(undefined)).toBe("");
    });

    it("builds discover catalog merging online metadata and local apps", () => {
        const directory: Directory = {
            catalog: [
                {
                    app_id: "agent",
                    name: "Agent",
                    online: true,
                    version: "1.1.0",
                },
                {
                    app_id: "app-center",
                    name: "应用中心",
                    online: true,
                    version: "0.4.0",
                },
                {
                    app_id: "calendar",
                    name: "日历",
                    online: true,
                    version: "0.1.0",
                },
            ],
            services: [],
            administrator: false,
        };
        const items = buildStoreApps(directory, localApps);
        expect(items).toHaveLength(3);
        expect(items[0]).toMatchObject({
            name: "Agent",
            appId: "agent",
            version: "1.1.0",
            category: "productivity",
            screenshots: ["store/screenshots/01.webp"],
            assetDigest: "a".repeat(64),
            listed: true,
        });
        expect(items[0].localApp?.status).toBe("running");
        expect(items[1]).toMatchObject({
            name: "应用中心",
            appId: "app-center",
            listed: true,
        });
        expect(items[2]).toMatchObject({
            name: "日历",
            appId: "calendar",
            version: "0.1.0",
            screenshots: [],
            localApp: undefined,
        });
    });

    it("lists paused approved apps by ID", () => {
        const directory: Directory = {
            catalog: [
                { app_id: "agent", name: "Agent", online: false, version: "" },
                {
                    app_id: "calendar",
                    name: "日历",
                    online: false,
                    version: "",
                },
            ],
            services: [],
            administrator: false,
        };
        const items = buildStoreApps(directory, localApps);
        expect(items[0].appId).toBe("agent");
        expect(items[0].screenshots).toEqual(["store/screenshots/01.webp"]);
        expect(items[1].appId).toBe("calendar");
        expect(items[1].screenshots).toEqual([]);
    });

    it("filters with multi-token search and preserves catalog order", () => {
        const directory: Directory = {
            catalog: [
                {
                    app_id: "app-center",
                    name: "应用中心",
                    online: true,
                    version: "1.1.0",
                },
                {
                    app_id: "agent",
                    name: "Agent",
                    online: true,
                    version: "2.3.0",
                },
                {
                    app_id: "calendar",
                    name: "日历",
                    online: true,
                    version: "0.9.0",
                },
            ],
            services: [],
            administrator: false,
        };
        const catalog = buildStoreApps(directory, localApps);
        expect(
            filterStoreApps(catalog, "agent 2.3").map((x) => x.name),
        ).toEqual(["Agent"]);
        expect(catalog.map((x) => x.name)).toEqual([
            "应用中心",
            "Agent",
            "日历",
        ]);
    });

    it("distinguishes available builds, local packages, and restricted platforms", () => {
        const client = {
            version: "1.0.1",
            build: "new",
            digest: "new",
            size: 128,
            permissions: ["network"],
            network_origins: [
                "wss://existing.example.test",
                "wss://new.example.test",
            ],
        };
        const directory: Directory = {
            catalog: [
                {
                    app_id: "calendar",
                    name: "日历",
                    online: false,
                    version: "",
                    client,
                },
            ],
            administrator: false,
            services: [],
        };
        const [entry] = buildStoreApps(directory, localApps);
        expect(storeAction(entry, true, true)).toBe("get");
        expect(storeAction(entry, false, true)).toBe("browse");
        expect(storeAction(entry, true, false)).toBe("other-source");
        const gateway = "https://a.example.test";
        const local: AppSummary = {
            ...localApps[0],
            id: "calendar",
            source: "catalog",
            distributor: gateway,
            digest: "old",
            permissions: ["network"],
            networkOrigins: ["wss://existing.example.test"],
        };
        const [installed] = buildStoreApps(directory, [local], gateway);
        expect(storeAction(installed, true, true)).toBe("update");
        expect(storeAction(installed, true, false)).toBe("open");
        expect(addedGrants(client, local)).toEqual({
            permissions: [],
            origins: ["wss://new.example.test"],
        });
        expect(installedStoreApps([], [local], gateway)[0]).toMatchObject({
            appId: "calendar",
            listed: false,
            foreign: false,
            localApp: local,
        });
        expect(installedStoreApps([installed], [local], gateway)[0]).toBe(
            installed,
        );
    });

    it("pairs a listing only with an install from the same source", () => {
        const directory: Directory = {
            catalog: [
                {
                    app_id: "calendar",
                    name: "日历",
                    online: true,
                    version: "1.0.0",
                    client: {
                        version: "1.0.0",
                        build: "b".repeat(12),
                        digest: "b".repeat(64),
                        size: 1,
                        permissions: [],
                        network_origins: [],
                    },
                },
            ],
            administrator: false,
            services: [],
        };
        const other: AppSummary = {
            ...localApps[0],
            id: "calendar",
            name: "旧日历",
            source: "catalog",
            distributor: "https://b.example.test",
        };
        const gateway = "https://a.example.test";
        const [listing] = buildStoreApps(directory, [other], gateway);
        expect(listing.localApp).toBeUndefined();
        expect(listing.conflict).toBe(other);
        expect(storeAction(listing, true, true)).toBe("other-source");
        const [installed] = installedStoreApps([listing], [other], gateway);
        expect(installed).toMatchObject({
            name: "旧日历",
            listed: false,
            foreign: true,
            localApp: other,
        });
        expect(installed.client).toBeUndefined();
        const [builtin] = buildStoreApps(directory, [
            { ...localApps[0], id: "calendar" },
        ]);
        expect(storeAction(builtin, true, true)).toBe("open");
    });

    it("computes service status metadata across all transitions", () => {
        expect(
            serviceStatusMeta(
                makeService({ app_id: "a", transition: "enabling" }),
            ),
        ).toMatchObject({
            label: "正在启动",
            badgeVariant: "warning",
            pulsing: true,
            changing: true,
            attention: true,
        });
        expect(
            serviceStatusMeta(
                makeService({
                    app_id: "b",
                    enabled: false,
                    transition: "disable_failed",
                }),
            ),
        ).toMatchObject({
            label: "停用未完成",
            badgeVariant: "error",
            failed: true,
            attention: true,
            nextEnabled: false,
            toggleLabel: "重试变更",
        });
        expect(
            serviceStatusMeta(
                makeService({
                    app_id: "c",
                    enabled: false,
                    transition: "enable_failed",
                }),
            ),
        ).toMatchObject({
            label: "启动失败",
            nextEnabled: true,
            toggleLabel: "重试变更",
        });
        expect(
            serviceStatusMeta(
                makeService({ app_id: "d", transition: "unavailable" }),
            ),
        ).toMatchObject({
            label: "连接中断",
            badgeVariant: "error",
            attention: true,
        });
        expect(
            serviceStatusMeta(makeService({ app_id: "e", enabled: true })),
        ).toMatchObject({
            label: "运行中",
            badgeVariant: "success",
            nextEnabled: false,
            toggleLabel: "停用",
        });
        expect(
            serviceStatusMeta(makeService({ app_id: "f", desired: true })),
        ).toMatchObject({
            label: "等待启动",
            badgeVariant: "warning",
            nextEnabled: true,
            toggleLabel: "启用",
        });
    });

    it("summarizes and filters services accurately", () => {
        const services: Service[] = [
            makeService({
                app_id: "app-center",
                name: "应用中心",
                enabled: true,
                instances: 1,
            }),
            makeService({
                app_id: "agent",
                name: "Agent",
                enabled: true,
                instances: 1,
                approved: {
                    request_id: "r1",
                    name: "Agent",
                    image: "skynet/agent:1.1",
                    image_id: "sha256:123",
                    accepted: true,
                    reviewer: "alice",
                },
            }),
            makeService({
                app_id: "echo",
                pending: {
                    request_id: "r2",
                    name: "回显服务",
                    image: "skynet/echo:0.2",
                    image_id: "sha256:456",
                    accepted: false,
                    reviewer: "",
                },
            }),
            makeService({
                app_id: "broken",
                name: "故障服务",
                transition: "enable_failed",
                last: {
                    request_id: "r3",
                    name: "故障服务",
                    image: "skynet/broken:0.1",
                    image_id: "",
                    accepted: true,
                    reviewer: "bob",
                },
            }),
        ];
        expect(summarizeServices(services)).toEqual({
            total: 4,
            running: 2,
            pending: 1,
            stopped: 2,
            attention: 1,
        });
        expect(
            filterServices(services, "", "pending").map((s) => s.app_id),
        ).toEqual(["echo"]);
        expect(
            filterServices(services, "", "running").map((s) => s.app_id),
        ).toEqual(["app-center", "agent"]);
        expect(
            filterServices(services, "", "stopped").map((s) => s.app_id),
        ).toEqual(["echo", "broken"]);
        expect(
            filterServices(services, "", "attention").map((s) => s.app_id),
        ).toEqual(["broken"]);
        expect(
            filterServices(services, "bob 故障", "all").map((s) => s.app_id),
        ).toEqual(["broken"]);
        expect(serviceDisplayName(services[2])).toBe("回显服务");
    });

    it("formats update transitions and package metadata without undefined or orphan separators", () => {
        expect(formatUpdateTransition("1.0.0", "1.1.0", "128 KB")).toBe(
            "1.0.0 → 1.1.0 · 128 KB",
        );
        expect(formatUpdateTransition("1.0.0", "1.0.0", "128 KB")).toBe(
            "1.0.0 · 有新构建 · 128 KB",
        );
        expect(
            formatUpdateTransition(
                "1.0.0+012345abcdef",
                "1.0.0+fedcba987654",
                "128 KB",
            ),
        ).toBe("1.0.0 · 有新构建 · 128 KB");
        expect(formatUpdateTransition(undefined, "1.1.0", "128 KB")).toBe(
            "1.1.0 · 128 KB",
        );
        expect(formatUpdateTransition("1.0.0", "", "")).toBe("1.0.0");
        expect(formatUpdateTransition(undefined, undefined, undefined)).toBe(
            "",
        );

        expect(formatPackageMeta("1.2.0+012345abcdef", "2 MB")).toBe(
            "1.2.0 · 2 MB",
        );
        expect(formatPackageMeta("1.2.0-rc.1+012345abcdef", "2 MB")).toBe(
            "1.2.0-rc.1 · 2 MB",
        );
        expect(formatPackageMeta("1.2.0", "")).toBe("1.2.0");
    });

    it("selects distinct empty-state copy for empty catalogs vs filtered searches", () => {
        expect(discoverEmptyState("")).toEqual({
            title: "暂无可探索的应用",
            description: "获批的应用会出现在这里。",
        });
        expect(discoverEmptyState("agent")).toEqual({
            title: "没有找到匹配的应用",
            description: "试试更换关键词。",
            actionLabel: "清除搜索",
        });

        expect(installedEmptyState(0, "")).toEqual({
            title: "暂无已安装应用",
            description: "从探索页获取应用。",
        });
        expect(installedEmptyState(0, "agent")).toEqual({
            title: "暂无已安装应用",
            description: "从探索页获取应用。",
        });
        expect(installedEmptyState(3, "missing")).toEqual({
            title: "没有找到匹配的已安装应用",
            description: "试试更换关键词或清除搜索条件。",
            actionLabel: "清除搜索",
        });

        expect(servicesEmptyState(0)).toEqual({
            title: "暂无已注册服务",
            description: "新提交或获批的应用服务会显示在这里。",
        });
        expect(servicesEmptyState(2)).toEqual({
            title: "没有找到匹配的服务",
            description: "试试切换状态筛选或更换搜索关键词。",
            actionLabel: "重置筛选",
        });
    });

    it("formats memory limits and detects missing required settings", () => {
        expect(formatMemoryMiB(undefined)).toBe("默认 (512 MiB)");
        expect(formatMemoryMiB(512)).toBe("512 MiB");
        expect(formatMemoryMiB(2048)).toBe("2 GiB");

        const deploy = {
            memory_mib: 512,
            egress: true,
            volume_mount_path: "/work",
            settings: [
                {
                    key: "API_KEY",
                    title: "上游密钥",
                    secret: true,
                    required: true,
                },
                {
                    key: "ENDPOINT",
                    title: "地址",
                    required: true,
                },
                {
                    key: "APP_INSTANCES",
                    title: "实例数",
                    default_value: "2",
                    required: true,
                },
            ],
        };
        expect(missingRequiredSettings(deploy).map((item) => item.key)).toEqual(
            ["API_KEY", "ENDPOINT"],
        );
        expect(
            missingRequiredSettings(
                deploy,
                [{ key: "API_KEY", value: "", configured: true }],
                { ENDPOINT: "https://example.com" },
            ),
        ).toEqual([]);
        expect(
            missingRequiredSettings(
                deploy,
                [{ key: "API_KEY", value: "", configured: true }],
                {},
                { API_KEY: true },
            ).map((item) => item.key),
        ).toEqual(["API_KEY", "ENDPOINT"]);

        const pendingService = makeService({
            app_id: "demo",
            pending: {
                name: "Demo",
                request_id: "req-1",
                image: "demo:1",
                image_id: "sha256:1",
                accepted: false,
                reviewer: "",
                deploy,
            },
        });
        expect(hasPendingMissingRequired(pendingService)).toBe(true);

        const quotaPending = makeService({
            app_id: "notes",
            created: true,
            pending_test_quota: {
                request_id: "quota-1",
                max_memory_mib: 1024,
                allow_egress: true,
                allow_volume: false,
                applicant_user_id: "u-dev",
                applicant_username: "dev",
            },
        });
        expect(serviceStatusMeta(quotaPending).label).toBe("资源待审");
        expect(summarizeServices([quotaPending]).pending).toBe(1);
        expect(filterServices([quotaPending], "", "pending")).toHaveLength(1);
        expect(filterServices([quotaPending], "dev", "pending")).toHaveLength(
            1,
        );

        const missingTestSettings = makeService({
            app_id: "notes",
            created: true,
            test_slot: {
                image: "notes:build-1",
                image_id: "notes@sha256:1",
                version: "0.1.0",
                enabled: false,
                instances: 0,
                deploy,
            },
            test_settings: [],
        });
        expect(serviceStatusMeta(missingTestSettings)).toMatchObject({
            label: "测试缺参数",
            badgeVariant: "warning",
            attention: true,
        });

        const readyTestSettings = makeService({
            ...missingTestSettings,
            test_slot: { ...missingTestSettings.test_slot!, enabled: true },
            test_settings: [
                { key: "API_KEY", value: "", configured: true },
                {
                    key: "ENDPOINT",
                    value: "https://test.local",
                    configured: true,
                },
            ],
        });
        expect(serviceStatusMeta(readyTestSettings).label).toBe("测试中");
    });

    it("deduplicates pending badges against the primary status label", () => {
        const createPending = makeService({
            app_id: "calc",
            pending_create: {
                request_id: "req-create",
                name: "计算器",
                applicant_user_id: "u1",
                applicant_username: "user1",
            },
        });
        expect(serviceStatusMeta(createPending).label).toBe("立项待审");
        expect(
            servicePendingBadges(
                createPending,
                serviceStatusMeta(createPending).label,
            ),
        ).toEqual([]);

        const quotaPending = makeService({
            app_id: "calc",
            created: true,
            pending_test_quota: {
                request_id: "req-quota",
                max_memory_mib: 1024,
                allow_egress: true,
                allow_volume: false,
                applicant_user_id: "u1",
                applicant_username: "user1",
            },
        });
        expect(serviceStatusMeta(quotaPending).label).toBe("资源待审");
        expect(
            servicePendingBadges(
                quotaPending,
                serviceStatusMeta(quotaPending).label,
            ),
        ).toEqual([]);

        const firstReleasePending = makeService({
            app_id: "calc",
            created: true,
            test_slot: {
                image: "calc:test",
                image_id: "calc@sha256:1",
                enabled: true,
                instances: 1,
            },
            pending: {
                request_id: "req-rel-1",
                name: "计算器",
                image: "calc:test",
                image_id: "calc@sha256:1",
                accepted: false,
                reviewer: "",
            },
        });
        expect(serviceStatusMeta(firstReleasePending).label).toBe("测试中");
        expect(
            servicePendingBadges(
                firstReleasePending,
                serviceStatusMeta(firstReleasePending).label,
            ),
        ).toEqual(["首次上架待审"]);

        const updatePending = makeService({
            app_id: "calc",
            enabled: true,
            approved: {
                request_id: "req-rel-1",
                name: "计算器",
                image: "calc:1",
                image_id: "calc@sha256:1",
                accepted: true,
                reviewer: "admin",
            },
            pending: {
                request_id: "req-rel-2",
                name: "计算器",
                image: "calc:2",
                image_id: "calc@sha256:2",
                accepted: false,
                reviewer: "",
            },
        });
        expect(serviceStatusMeta(updatePending).label).toBe("运行中");
        expect(
            servicePendingBadges(
                updatePending,
                serviceStatusMeta(updatePending).label,
            ),
        ).toEqual(["更新待审"]);
    });

    it("summarizes AI review reports, sorts block findings first, and enforces detail inspection only on block/failed/missing", () => {
        const missing = summarizeAiReview(undefined);
        expect(missing).toMatchObject({
            label: "缺少 AI 审查",
            badgeVariant: "error",
            strongConfirmKind: null,
            missing: true,
        });

        const passed = summarizeAiReview({
            status: "completed",
            verdict: "pass",
            summary: "未发现违规项",
            findings: [],
        });
        expect(passed).toMatchObject({
            label: "AI 通过",
            badgeVariant: "success",
            strongConfirmKind: null,
            missing: false,
            blockCount: 0,
            warnCount: 0,
        });

        const warned = summarizeAiReview({
            status: "completed",
            verdict: "warn",
            summary: "存在 1 项警示",
            findings: [
                {
                    rule_id: "R6",
                    severity: "warn",
                    file: "src/service/calc/init.lua",
                    line: 12,
                    title: "缺少参数上限检查",
                    detail: "建议校验表达式长度",
                },
            ],
        });
        expect(warned).toMatchObject({
            label: "AI 有警示（1）",
            badgeVariant: "warning",
            strongConfirmKind: null,
            warnCount: 1,
        });

        const blocked = summarizeAiReview({
            status: "completed",
            verdict: "block",
            summary: "存在多用户越权",
            findings: [
                {
                    rule_id: "R6",
                    severity: "warn",
                    file: "src/service/calc/init.lua",
                    line: 20,
                    title: "警示项",
                    detail: "warn detail",
                },
                {
                    rule_id: "R1",
                    severity: "block",
                    file: "src/service/calc/init.lua",
                    line: 8,
                    title: "越权删除",
                    detail: "未过滤 identity.user_id",
                },
            ],
        });
        expect(blocked).toMatchObject({
            label: "AI 高风险（1）",
            badgeVariant: "error",
            strongConfirmKind: "block",
            blockCount: 1,
            warnCount: 1,
        });
        expect(blocked.findings.map((f) => f.rule_id)).toEqual(["R1", "R6"]);

        const failed = summarizeAiReview({
            status: "failed",
            error: "审查覆盖不完整",
            skipped_file_count: 2,
            skipped_files: ["src/lualib/huge.lua"],
        });
        expect(failed).toMatchObject({
            label: "AI 审查未完成",
            badgeVariant: "error",
            strongConfirmKind: "failed",
            missing: false,
        });

        // 纯服务端应用：pass 即使有历史 block_count > 0 也不强制进详情（列表已有警示徽章）；
        // block、failed 与缺少报告必须强制进详情审核。
        const basePending = {
            request_id: "req-1",
            name: "计算器",
            image: "calc:v1",
            image_id: "calc@sha256:1",
            accepted: false,
            reviewer: "",
        };
        expect(
            pendingNeedsInspect(
                makeService({
                    app_id: "calc",
                    pending: {
                        ...basePending,
                        block_count: 2,
                        ai_review: {
                            status: "completed",
                            verdict: "pass",
                            summary: "已修复",
                        },
                    },
                }),
            ),
        ).toBe(false);
        expect(
            pendingNeedsInspect(
                makeService({
                    app_id: "calc",
                    pending: {
                        ...basePending,
                        ai_review: {
                            status: "completed",
                            verdict: "block",
                            summary: "高风险",
                        },
                    },
                }),
            ),
        ).toBe(true);
        expect(
            pendingNeedsInspect(
                makeService({
                    app_id: "calc",
                    pending: {
                        ...basePending,
                        ai_review: {
                            status: "failed",
                            error: "模型超时",
                        },
                    },
                }),
            ),
        ).toBe(true);
        expect(
            pendingNeedsInspect(
                makeService({
                    app_id: "calc",
                    pending: basePending,
                }),
            ),
        ).toBe(true);
    });

    it("resolves service detail scopes, validates setting definitions, distinguishes zero/default/secret/clear, and maps errors to titles", () => {
        const prodAndPending = makeService({
            app_id: "echo",
            enabled: true,
            desired: true,
            approved: {
                name: "Echo",
                request_id: "r1",
                image: "echo:1",
                image_id: "sha256:1",
                accepted: true,
                reviewer: "admin",
            },
            test_slot: {
                image: "echo:2-test",
                image_id: "sha256:2",
                enabled: false,
                instances: 0,
            },
            pending: {
                name: "Echo",
                request_id: "r2",
                image: "echo:2",
                image_id: "sha256:2",
                accepted: false,
                reviewer: "",
            },
        });
        expect(availableServiceScopes(prodAndPending)).toEqual([
            "production",
            "test",
            "pending",
        ]);
        expect(defaultServiceScope(prodAndPending)).toBe("production");
        expect(defaultServiceScope(prodAndPending, "pending")).toBe("pending");
        expect(serviceScopeLabel("production")).toBe("正式服务");
        expect(serviceScopeLabel("test")).toBe("隔离测试槽");
        expect(serviceScopeLabel("pending")).toBe("待审申请");

        const pendingOnly = makeService({
            app_id: "new-app",
            pending_create: {
                request_id: "rc1",
                name: "新应用",
                applicant_user_id: "u1",
                applicant_username: "dev",
            },
        });
        expect(availableServiceScopes(pendingOnly)).toEqual(["pending"]);
        expect(defaultServiceScope(pendingOnly)).toBe("pending");

        // Setting definition validation rejects missing or duplicate display titles so users never fill blindly.
        expect(
            validateSettingDefs([
                { key: "WORKERS", title: "实例数", default_value: "2" },
                { key: "API_KEY", title: "上游密钥", secret: true },
            ]),
        ).toEqual({ valid: true });
        expect(
            validateSettingDefs([{ key: "RAW_ONLY", title: "   " }]).valid,
        ).toBe(false);
        expect(
            validateSettingDefs([
                { key: "A", title: "超时时间" },
                { key: "B", title: "超时时间" },
            ]).valid,
        ).toBe(false);

        // Distinguish default vs explicit zero vs leave-blank-unchanged secret vs explicit clear.
        const defs = [
            {
                key: "QUOTA",
                title: "云端存储上限 (MiB)",
                default_value: "10240",
            },
            { key: "RETRIES", title: "重试次数", default_value: "3" },
            { key: "API_KEY", title: "上游密钥", secret: true },
            { key: "NOTE", title: "备注" },
        ];
        const saved = [
            { key: "RETRIES", value: "2", configured: true },
            { key: "API_KEY", value: "", configured: true },
            { key: "NOTE", value: "old", configured: true },
        ];
        // Leaving blank secret or matching saved value produces no spurious writes; explicit "0" IS emitted; clear emits clear:true.
        expect(
            buildSettingInputs(
                defs,
                saved,
                { QUOTA: "0", RETRIES: "2", API_KEY: "" },
                { NOTE: true },
            ),
        ).toEqual([
            { key: "QUOTA", value: "0" },
            { key: "NOTE", clear: true },
        ]);
        // Typing a non-empty secret value emits overwrite; clearing a saved secret emits clear:true.
        expect(
            buildSettingInputs(defs, saved, { API_KEY: "new-secret" }, {}),
        ).toEqual([{ key: "API_KEY", value: "new-secret" }]);
        expect(buildSettingInputs(defs, saved, {}, { API_KEY: true })).toEqual([
            { key: "API_KEY", clear: true },
        ]);

        // Backend errors mentioning raw keys map cleanly to human titles.
        expect(
            formatSettingsError(
                "参数 QUOTA 必须为正整数，API_KEY 不能为空",
                defs,
            ),
        ).toBe(
            "参数 「云端存储上限 (MiB)」 必须为正整数，「上游密钥」 不能为空",
        );

        // Action labels reflect real runtime impact.
        expect(
            productionSaveActionMeta({ enabled: true, desired: true }),
        ).toMatchObject({ buttonLabel: "保存并重启" });
        expect(
            productionSaveActionMeta({ enabled: false, desired: false }),
        ).toMatchObject({ buttonLabel: "保存参数" });
        expect(testSaveActionMeta({ enabled: true })).toMatchObject({
            buttonLabel: "保存并重启",
        });
        expect(testSaveActionMeta({ enabled: false })).toMatchObject({
            buttonLabel: "保存并启动测试槽",
        });
    });

    it("renders AppPage in App Store section order (Hero -> Preview -> Introduction -> Release Notes -> Permissions -> Info) without duplicate description", () => {
        const desc = "连接 Gateway，与 Agent 对话并协作处理任务。";
        const item: StoreApp = {
            key: "agent",
            appId: "agent",
            name: "Agent",
            version: "1.19.1",
            developer: "平台内置",
            category: "productivity",
            description: desc,
            introduction:
                "Skynet Agent 是面向个人与团队的智能协作助手，支持多轮流式对话与独立子应用沙盒开发。",
            releaseNotes: "支持多轮对话、工具审批与上架前 AI 辅助审查。",
            icon: "store/icon.webp",
            screenshots: ["store/screenshots/01.webp"],
            assetDigest: "a".repeat(64),
            online: true,
            listed: true,
            foreign: false,
            client: {
                version: "1.13.8",
                build: "abc1234",
                description: desc,
                category: "productivity",
                introduction:
                    "Skynet Agent 是面向个人与团队的智能协作助手，支持多轮流式对话与独立子应用沙盒开发。",
                release_notes: "支持多轮对话、工具审批与上架前 AI 辅助审查。",
                icon: "store/icon.webp",
                screenshots: ["store/screenshots/01.webp"],
                digest: "a".repeat(64),
                size: 2400000,
                permissions: ["gateway", "user.identity"],
                network_origins: [],
            },
        };
        const html = renderToStaticMarkup(
            createElement(AppPage, {
                item,
                action: "open",
                busy: false,
                wide: true,
                onAction: () => {},
                onOpen: () => {},
            }),
        );
        expect(html.split(desc).length - 1).toBe(1);
        expect(html).not.toContain(">简介<");
        const heroIndex = html.indexOf('data-app-detail-hero="true"');
        const previewIndex = html.indexOf("预览");
        const introIndex = html.indexOf("应用介绍");
        const notesIndex = html.indexOf("新功能");
        const permissionsIndex = html.indexOf("权限与隐私");
        const metadataIndex = html.indexOf("应用标识");
        expect(heroIndex).toBeGreaterThan(0);
        expect(previewIndex).toBeGreaterThan(heroIndex);
        expect(introIndex).toBeGreaterThan(previewIndex);
        expect(notesIndex).toBeGreaterThan(introIndex);
        expect(permissionsIndex).toBeGreaterThan(notesIndex);
        expect(metadataIndex).toBeGreaterThan(permissionsIndex);
        expect(html).toContain("效率工具");
        expect(html).toContain("平台内置");
    });

    it("renders DiscoverPage category bar & featured showcase and ServiceDetailPage listing preview & readiness checklist", () => {
        const featuredApp: StoreApp = {
            key: "notes",
            appId: "notes",
            name: "云笔记",
            developer: "alice",
            category: "productivity",
            description: "随手记下灵感与待办清单",
            icon: "store/icon.png",
            screenshots: ["store/screenshots/01.png"],
            assetDigest: "1".repeat(64),
            online: true,
            listed: true,
        };
        const discoverHtml = renderToStaticMarkup(
            createElement(DiscoverPage, {
                items: [featuredApp],
                featured: [featuredApp],
                categories: ["productivity", "utilities"],
                category: "all",
                onCategoryChange: () => {},
                wide: true,
                loading: false,
                query: "",
                updates: 0,
                actionFor: () => "get" as const,
                onUpdates: () => {},
                onClear: () => {},
                onSelect: () => {},
                onAction: () => {},
            }),
        );
        expect(discoverHtml).toContain('data-discover-categories="true"');
        expect(discoverHtml).toContain('data-discover-featured="true"');
        expect(discoverHtml).toContain('data-featured-app="notes"');
        expect(discoverHtml).toContain("精选推荐");
        expect(discoverHtml).toContain("效率工具");
        expect(discoverHtml).toContain("实用工具");

        const svc = makeService({
            app_id: "notes",
            name: "云笔记",
            created: true,
            test_slot: {
                image: "notes:test",
                image_id: "notes@sha256:1",
                enabled: true,
                instances: 1,
                client: {
                    version: "0.1.0",
                    build: "1".repeat(12),
                    digest: "1".repeat(64),
                    size: 1024,
                    description: "短",
                    permissions: ["storage"],
                    network_origins: [],
                },
            },
            pending: {
                request_id: "req-1",
                name: "云笔记",
                image: "notes:v1",
                image_id: "notes@sha256:2",
                accepted: false,
                reviewer: "",
                client: {
                    version: "1.0.0",
                    build: "2".repeat(12),
                    digest: "2".repeat(64),
                    size: 2048,
                    description: "随手记下灵感与待办清单",
                    category: "productivity",
                    introduction: "轻量多端同步笔记，支持快速搜索和分组整理。",
                    release_notes: "首个正式版本发布。",
                    icon: "store/icon.png",
                    screenshots: ["store/screenshots/01.png"],
                    permissions: ["storage"],
                    network_origins: [],
                },
            },
        });
        const testScopeHtml = renderToStaticMarkup(
            createElement(ServiceDetailPage, {
                service: svc,
                scope: "test",
                onScopeChange: () => {},
                administrator: true,
                iosPlatform: false,
                wide: true,
                busy: false,
                onToggleEnabled: () => {},
                onReview: async () => ({ ok: true }),
                onReviewCreate: () => {},
                onReviewTestQuota: () => {},
                onOpenTest: () => {},
                onRemoveTest: () => {},
                onSaveSettings: async () => ({ ok: true }),
                onSaveTestSettings: async () => ({ ok: true }),
                onRequestRemove: () => {},
            }),
        );
        expect(testScopeHtml).toContain('data-release-readiness="true"');
        expect(testScopeHtml).toContain("正式上架资料就绪清单");
        expect(testScopeHtml).toContain("已就绪 0/6");

        const pendingScopeHtml = renderToStaticMarkup(
            createElement(ServiceDetailPage, {
                service: svc,
                scope: "pending",
                onScopeChange: () => {},
                administrator: true,
                iosPlatform: false,
                wide: true,
                busy: false,
                onToggleEnabled: () => {},
                onReview: async () => ({ ok: true }),
                onReviewCreate: () => {},
                onReviewTestQuota: () => {},
                onOpenTest: () => {},
                onRemoveTest: () => {},
                onSaveSettings: async () => ({ ok: true }),
                onSaveTestSettings: async () => ({ ok: true }),
                onRequestRemove: () => {},
            }),
        );
        expect(pendingScopeHtml).toContain("上架展示资料预览");
        expect(pendingScopeHtml).toContain(
            "轻量多端同步笔记，支持快速搜索和分组整理。",
        );
        expect(pendingScopeHtml).toContain("应用展示图（1 张）");
    });

    it("avoids duplicate scope/status headers in ServiceDetailPage and matches header status to scope", () => {
        const runningService = makeService({
            app_id: "agent",
            enabled: true,
            desired: true,
            instances: 2,
            approved: {
                request_id: "r1",
                name: "Agent",
                image: "skynet/agent:1.19",
                image_id: "sha256:1234",
                accepted: true,
                reviewer: "admin",
                deploy: {
                    memory_mib: 512,
                    egress: false,
                    settings: [
                        {
                            key: "APP_INSTANCES",
                            title: "实例数",
                            default_value: "2",
                        },
                    ],
                },
            },
            test_slot: {
                image: "skynet/agent:test",
                image_id: "sha256:test",
                enabled: false,
                instances: 0,
            },
            pending: {
                request_id: "r2",
                name: "Agent",
                image: "skynet/agent:1.20",
                image_id: "sha256:5678",
                accepted: false,
                reviewer: "",
            },
        });
        expect(serviceHeaderStatusMeta(runningService, "production")).toEqual({
            label: "运行中",
            badgeVariant: "success",
        });
        expect(serviceHeaderStatusMeta(runningService, "test")).toEqual({
            label: "启动中/未就绪",
            badgeVariant: "warning",
        });
        expect(serviceHeaderStatusMeta(runningService, "pending")).toEqual({
            label: "待审批",
            badgeVariant: "warning",
        });

        const html = renderToStaticMarkup(
            createElement(ServiceDetailPage, {
                service: runningService,
                scope: "production",
                onScopeChange: () => {},
                administrator: true,
                iosPlatform: false,
                busy: false,
                onToggleEnabled: () => {},
                onReview: async () => ({ ok: true }),
                onReviewCreate: () => {},
                onReviewTestQuota: () => {},
                onOpenTest: () => {},
                onRemoveTest: () => {},
                onSaveSettings: async () => ({ ok: true }),
                onSaveTestSettings: async () => ({ ok: true }),
                onRequestRemove: () => {},
            }),
        );
        // Header owns the scope title and status badge; production card shows actions and runtime data directly.
        expect(html).not.toContain(">服务状态<");
        expect(html).toContain(">运行状态<");
        expect(html).not.toContain("正式服务</h2>");
        expect(html).toContain("运行参数");
    });

    it("preserves controlled pagination counts across 24, 25, and 49 items for Discover, Installed, and Services", () => {
        expect(LIST_PAGE_SIZE).toBe(24);
        expect(nextListVisibleLimit(24)).toBe(48);
        expect(nextListVisibleLimit(48)).toBe(72);

        const makeApps = (count: number): StoreApp[] =>
            Array.from({ length: count }, (_, idx) => {
                const n = idx + 1;
                const appId = `app-${String(n).padStart(2, "0")}`;
                return {
                    key: appId,
                    appId,
                    name: `应用 ${n}`,
                    online: true,
                    listed: true,
                    foreign: false,
                    localApp: {
                        id: appId,
                        name: `应用 ${n}`,
                        version: "1.0.0",
                        source: "catalog",
                        size: 1024,
                        pid: 0,
                        networkOrigins: [],
                        permissions: [],
                        status: "stopped",
                        actions: {},
                    },
                };
            });

        const makeServices = (count: number): Service[] =>
            Array.from({ length: count }, (_, idx) =>
                makeService({
                    app_id: `svc-${String(idx + 1).padStart(2, "0")}`,
                    enabled: true,
                    desired: true,
                    instances: 1,
                }),
            );

        for (const [total, limit, expectedVisible, hasMore] of [
            [24, 24, 24, false],
            [25, 24, 24, true],
            [25, 48, 25, false],
            [49, 48, 48, true],
            [49, 72, 49, false],
        ] as const) {
            const apps = makeApps(total);
            const discoverHtml = renderToStaticMarkup(
                createElement(DiscoverPage, {
                    items: apps,
                    loading: false,
                    query: "",
                    updates: 0,
                    visibleLimit: limit,
                    onShowMore: () => {},
                    actionFor: () => "open" as const,
                    onUpdates: () => {},
                    onClear: () => {},
                    onSelect: () => {},
                    onAction: () => {},
                }),
            );
            expect(
                discoverHtml.match(/data-discover-app="/g)?.length ?? 0,
            ).toBe(expectedVisible);
            expect(discoverHtml.includes("显示更多")).toBe(hasMore);

            const installedHtml = renderToStaticMarkup(
                createElement(InstalledPage, {
                    items: apps,
                    updates: [],
                    totalCount: total,
                    query: "",
                    visibleLimit: limit,
                    onShowMore: () => {},
                    onClear: () => {},
                    onUpdate: () => {},
                    onOpen: () => {},
                    onDetails: () => {},
                    onRemove: () => {},
                }),
            );
            expect(
                installedHtml.match(/data-installed-app="/g)?.length ?? 0,
            ).toBe(expectedVisible);
            expect(installedHtml.includes("显示更多")).toBe(hasMore);

            const servicesHtml = renderToStaticMarkup(
                createElement(ServicesPage, {
                    services: makeServices(total),
                    administrator: true,
                    query: "",
                    loading: false,
                    filter: "all",
                    onFilter: () => {},
                    visibleLimit: limit,
                    onShowMore: () => {},
                    onCreateApp: () => {},
                    onInspect: () => {},
                    onToggle: () => {},
                    onReview: () => {},
                    onReviewCreate: () => {},
                    onReviewTestQuota: () => {},
                    onRemove: () => {},
                    onClear: () => {},
                }),
            );
            expect(servicesHtml.match(/data-service-id="/g)?.length ?? 0).toBe(
                expectedVisible,
            );
            expect(servicesHtml.includes("显示更多")).toBe(hasMore);
        }
    });

    it("enforces Stage 4C macOS surface tokens, zero !important CSS, grouped pages, and modal-close focus restoration", () => {
        const css = readFileSync(
            resolve(
                import.meta.dirname,
                "../builtins/app-center/src/styles.css",
            ),
            "utf8",
        );
        expect(css).not.toMatch(/#[0-9a-f]{3,8}\b/i);
        expect(css).not.toContain("!important");
        expect(css).not.toMatch(/\bx[0-9a-z]{5,}\b/);

        const viewSource = readFileSync(
            resolve(import.meta.dirname, "../builtins/app-center/src/view.tsx"),
            "utf8",
        );
        expect(viewSource).toContain("focusAfterModalClose");
        expect(viewSource).toContain('addEventListener("close"');
        expect(viewSource).toContain('data-service-dirty-badge="true"');

        const failedLocal: AppSummary = {
            ...localApps[0],
            id: "broken-app",
            name: "故障测试应用",
            source: "catalog",
            status: "failed",
            error: "连接超时",
        };
        const installedHtml = renderToStaticMarkup(
            createElement(InstalledPage, {
                items: [
                    {
                        key: "agent",
                        appId: "agent",
                        name: "Agent",
                        localApp: localApps[0],
                        listed: true,
                    },
                    {
                        key: "broken-app",
                        appId: "broken-app",
                        name: "故障测试应用",
                        localApp: failedLocal,
                        listed: true,
                    },
                ],
                updates: [
                    {
                        key: "broken-app",
                        appId: "broken-app",
                        name: "故障测试应用",
                        localApp: failedLocal,
                        client: {
                            version: "1.2.0",
                            build: "b2",
                            digest: "d2",
                            size: 1024,
                            permissions: [],
                            network_origins: [],
                        },
                        listed: true,
                    },
                ],
                totalCount: 2,
                query: "",
                onClear: () => {},
                onUpdate: () => {},
                onOpen: () => {},
                onDetails: () => {},
                onRemove: () => {},
            }),
        );
        expect(installedHtml).toContain('data-macos-group="true"');
        expect(installedHtml).toContain('data-macos-section-label="true"');
        expect(installedHtml).toContain('data-app-icon-tile="artwork"');
        expect(installedHtml).toContain('data-app-more-trigger=""');
        expect(installedHtml).toContain("运行异常");
        expect(viewSource).toContain("button[data-app-more-trigger]");

        const appDetailHtml = renderToStaticMarkup(
            createElement(AppPage, {
                item: {
                    key: "agent",
                    appId: "agent",
                    name: "Agent",
                    version: "1.19.3",
                    online: true,
                    listed: true,
                    localApp: localApps[0],
                    screenshots: ["store/screenshots/01.webp"],
                    assetDigest: "a".repeat(64),
                },
                action: "open",
                busy: false,
                onAction: () => {},
                onOpen: () => {},
            }),
        );
        expect(appDetailHtml.match(/<h1\b/g)?.length).toBe(1);
        expect(appDetailHtml).toContain('data-app-overview-strip="true"');
        expect(appDetailHtml).toContain('data-macos-group="true"');
        expect(appDetailHtml).toContain('data-macos-section-label="true"');

        const serviceSettingsFormSource = readFileSync(
            new URL(
                "../builtins/app-center/src/ServiceSettingsForm.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(serviceSettingsFormSource).not.toContain("保存后将恢复默认值。");
        expect(serviceSettingsFormSource).not.toContain("保存后将清除已填值。");
        const servicesPageSource = readFileSync(
            new URL(
                "../builtins/app-center/src/ServicesPage.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        expect(servicesPageSource).not.toContain(
            "包含新建应用立项、测试资源额度或正式发布审批，请审核后批准。",
        );

        // App Center inherits shared frosted DropdownMenu CSS via AppBoundary/viewport.css with zero S1 shader imports.
        const appCenterCss = readFileSync(
            new URL("../builtins/app-center/src/styles.css", import.meta.url),
            "utf8",
        );
        expect(viewSource).toContain("AppBoundary");
        expect(viewSource).not.toContain("@skynet/ui/s1");
        expect(appCenterCss).not.toContain("backdrop-filter");
        expect(appCenterCss).not.toContain("!important");
    });
});
