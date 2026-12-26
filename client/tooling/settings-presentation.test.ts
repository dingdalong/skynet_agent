import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import type { AppSummary, HostCapabilities } from "@skynet/contracts";
import {
    accountMatchesPermissionsPayload,
    appStatusMeta,
    buildAboutAppRows,
    buildManageableApplications,
    buildPermissionsSavePayload,
    classifyPermissionsSaveError,
    filterAboutRows,
    filterSettingsApps,
    formatCredentialSourceLabel,
    formatDeployModeLabel,
    formatDiagnosticSummary,
    formatGlassIntensityLabel,
    formatInfraModeLabel,
    formatPermissionsConflictDescription,
    formatServerHost,
    formatVersion,
    platformLabel,
    roleLabel,
    searchSettings,
    sectionMeta,
    validateGiteaRotationDraft,
    validateUsername,
    groupApps,
} from "../builtins/settings/src/presentation";

function makeApp(overrides: Partial<AppSummary> = {}): AppSummary {
    return {
        id: "agent",
        name: "Agent",
        version: "1.1.0",
        build: "abc123",
        source: "builtin",
        size: 0,
        networkOrigins: [],
        permissions: ["user.identity"],
        status: "running",
        pid: 4201,
        actions: {},
        ...overrides,
    };
}

describe("settings presentation helpers", () => {
    it("searches settings entries across Chinese labels, descriptions, and English aliases", () => {
        expect(searchSettings("")).toEqual([]);
        expect(searchSettings("   ")).toEqual([]);
        expect(searchSettings("深色").map((item) => item.section)).toEqual([
            "appearance",
        ]);
        expect(searchSettings("暮色").map((item) => item.section)).toEqual([
            "appearance",
        ]);
        expect(
            searchSettings("reduce motion").map((item) => item.section),
        ).toEqual(["appearance"]);
        expect(searchSettings("液态玻璃").map((item) => item.id)).toEqual([
            "liquid-glass",
        ]);
        expect(searchSettings("liquid glass").map((item) => item.id)).toEqual([
            "liquid-glass",
        ]);
        expect(searchSettings("通透").map((item) => item.section)).toEqual([
            "appearance",
        ]);
        expect(formatGlassIntensityLabel(0)).toBe("0（偏通透）");
        expect(formatGlassIntensityLabel(35)).toBe("35（默认）");
        expect(formatGlassIntensityLabel(60)).toBe("60");
        expect(formatGlassIntensityLabel(100)).toBe("100（偏厚重）");
        expect(searchSettings("权限").map((item) => item.section)).toEqual([
            "apps",
            "users",
        ]);
        expect(searchSettings("网络访问").map((item) => item.section)).toEqual([
            "apps",
        ]);
        expect(searchSettings("gateway").map((item) => item.section)).toEqual([
            "about",
        ]);
        expect(searchSettings("不存在的关键词")).toEqual([]);
        expect(sectionMeta("appearance").label).toBe("外观与显示");
        expect(sectionMeta("apps").label).toBe("应用");
        expect(formatServerHost("https://gw.example.com")).toBe(
            "gw.example.com",
        );
    });

    it("formats release versions, status metadata, and human-friendly labels", () => {
        expect(formatVersion("1.2.0")).toBe("1.2.0");
        expect(formatVersion("1.2.0+012345abcdef")).toBe("1.2.0");
        expect(formatVersion("1.2.3-rc.1+012345abcdef")).toBe("1.2.3-rc.1");
        expect(formatVersion("1.2.3+custom")).toBe("1.2.3+custom");
        expect(formatVersion("  ")).toBe("未上报");
        expect(formatVersion(undefined)).toBe("未上报");

        expect(appStatusMeta("running")).toMatchObject({
            label: "运行中",
            badgeVariant: "success",
            pulsing: false,
        });
        expect(appStatusMeta("starting")).toMatchObject({
            label: "正在启动",
            badgeVariant: "info",
            pulsing: true,
        });
        expect(appStatusMeta("failed")).toMatchObject({
            label: "运行异常",
            badgeVariant: "error",
        });
        expect(appStatusMeta("stopped")).toMatchObject({
            label: "未运行",
            badgeVariant: "neutral",
        });
    });

    it("groups built-in, catalog, and developer apps for read-only settings", () => {
        const apps: AppSummary[] = [
            makeApp({
                id: "agent",
                name: "Agent",
                source: "builtin",
                status: "running",
            }),
            makeApp({
                id: "settings",
                name: "设置",
                source: "builtin",
                status: "running",
                permissions: ["host.preferences", "host.apps"],
            }),
            makeApp({
                id: "notes",
                name: "随手记",
                source: "catalog",
                status: "failed",
                permissions: ["user.identity"],
                error: "启动崩溃",
            }),
            makeApp({
                id: "timer",
                name: "计时器",
                source: "catalog",
                status: "stopped",
                permissions: [],
            }),
        ];

        const grouped = groupApps(apps);
        expect(grouped.builtin.map((app) => app.id)).toEqual([
            "agent",
            "settings",
        ]);
        expect(grouped.installed.map((app) => app.id)).toEqual([
            "notes",
            "timer",
        ]);
        expect(
            filterSettingsApps(apps, "", "failed").map((app) => app.id),
        ).toEqual(["notes"]);
        expect(
            filterSettingsApps(apps, "计时", "installed").map((app) => app.id),
        ).toEqual(["timer"]);
        expect(
            filterSettingsApps(apps, "agent", "builtin").map((app) => app.id),
        ).toEqual(["agent"]);
    });

    it("builds release-only about version rows and clean diagnostic summary", () => {
        const macCapabilities: HostCapabilities = {
            platform: "macos",
            splitView: true,
            installApplications: true,
            runtimeIsolation: "process",
        };
        const iosCapabilities: HostCapabilities = {
            platform: "ios",
            splitView: true,
            installApplications: false,
            runtimeIsolation: "in-process",
        };

        expect(platformLabel(macCapabilities.platform)).toBe("macOS");
        expect(platformLabel(iosCapabilities.platform)).toBe("iOS");
        expect(platformLabel(undefined)).toBe("未知平台");

        const localApps: AppSummary[] = [
            makeApp({
                id: "agent",
                name: "Agent",
                version: "1.1.0",
                build: "a1b2c3d4e5f6",
            }),
            makeApp({
                id: "settings",
                name: "设置",
                version: "1.2.0",
                build: "b2c3d4e5f601",
            }),
            makeApp({
                id: "offline-app",
                name: "离线应用",
                version: "0.9.0",
                build: "",
                source: "catalog",
            }),
        ];

        const loadingRows = buildAboutAppRows(
            localApps,
            undefined,
            true,
            false,
        );
        expect(
            loadingRows.find((row) => row.id === "settings")?.serverVersion,
        ).toBe("仅本机");
        expect(
            loadingRows.find((row) => row.id === "agent")?.serverVersion,
        ).toBe("正在读取…");

        const errorRows = buildAboutAppRows(localApps, undefined, false, true);
        expect(errorRows.find((row) => row.id === "agent")?.statusVariant).toBe(
            "error",
        );

        const loadedRows = buildAboutAppRows(
            localApps,
            [
                {
                    app_id: "agent",
                    name: "Agent",
                    version: "1.0.0-rc.1+012345abcdef",
                },
                {
                    app_id: "remote-only",
                    name: "云端应用",
                    version: "2.0.0+fedcba987654",
                },
                {
                    app_id: "missing-ver",
                    name: "无版本应用",
                    version: "",
                },
            ],
            false,
            false,
        );
        expect(loadedRows.map((row) => row.id)).toEqual([
            "agent",
            "missing-ver",
            "offline-app",
            "remote-only",
            "settings",
        ]);
        expect(loadedRows.find((row) => row.id === "agent")).toMatchObject({
            localVersion: "1.1.0",
            serverVersion: "1.0.0-rc.1",
            statusLabel: "在线",
            statusVariant: "success",
        });
        expect(
            loadedRows.find((row) => row.id === "missing-ver"),
        ).toMatchObject({
            localVersion: "未安装",
            serverVersion: "未上报",
            statusLabel: "仅服务端",
            statusVariant: "info",
        });
        expect(
            loadedRows.find((row) => row.id === "offline-app"),
        ).toMatchObject({
            serverVersion: "未发现在线服务",
            statusVariant: "warning",
        });
        expect(
            loadedRows.find((row) => row.id === "remote-only"),
        ).toMatchObject({
            localVersion: "未安装",
            serverVersion: "2.0.0",
            statusLabel: "仅服务端",
            statusVariant: "info",
        });

        const diagnostics = formatDiagnosticSummary({
            about: {
                clientVersion: "0.19.2",
                build: "0635bcc12345",
                gatewayVersion: "1.9.0+aabbccddeeff",
                catalogRevision: 1,
            },
            capabilities: macCapabilities,
            rows: loadedRows,
        });
        expect(diagnostics).toContain("Skynet Agent: 0.19.2");
        expect(diagnostics).toContain("Gateway: 1.9.0");
        expect(diagnostics).toContain("运行平台: macOS");
        expect(diagnostics).toContain(
            "- Agent: 客户端 1.1.0 / 服务端 1.0.0-rc.1（在线）",
        );
        expect(diagnostics).not.toContain("0635bcc12345");
        expect(diagnostics).not.toContain("aabbccddeeff");
        expect(diagnostics).not.toContain("012345abcdef");
        expect(diagnostics).not.toContain("独立进程隔离");
        expect(diagnostics).not.toContain("系统能力");
        expect(diagnostics).not.toContain("(agent)");

        // Duplicate display names are disambiguated with app ID.
        const dupRows = buildAboutAppRows(
            [
                makeApp({ id: "notes-a", name: "随手记", version: "1.0.0" }),
                makeApp({ id: "notes-b", name: "随手记", version: "2.0.0" }),
            ],
            [],
            false,
            false,
        );
        const dupDiag = formatDiagnosticSummary({
            about: {
                clientVersion: "0.19.2",
                build: "deadbeef1234",
                gatewayVersion: "1.9.0",
                catalogRevision: 1,
            },
            capabilities: macCapabilities,
            rows: dupRows,
        });
        expect(dupDiag).toContain("- 随手记 (notes-a):");
        expect(dupDiag).toContain("- 随手记 (notes-b):");

        expect(filterAboutRows(loadedRows, "云端").map((r) => r.id)).toEqual([
            "remote-only",
        ]);
        expect(filterAboutRows(loadedRows, "1.1.0").map((r) => r.id)).toEqual([
            "agent",
        ]);
    });

    it("validates created usernames and falls back safely for unknown system roles", () => {
        expect(validateUsername("   ")).toBe("请输入用户名");
        expect(validateUsername("a".repeat(32))).toBeUndefined();
        expect(validateUsername("🦊".repeat(32))).toBeUndefined();
        expect(validateUsername("a".repeat(33))).toBe(
            "用户名长度不能超过 32 个字符",
        );
        expect(validateUsername("bad\u0000name")).toBe(
            "用户名不能包含控制字符",
        );
        expect(roleLabel("user")).toBe("普通用户");
        expect(roleLabel("admin")).toBe("系统管理员");
        expect(roleLabel("super_admin")).toBe("超级管理员");
        expect(roleLabel("auditor")).toBe("auditor");
    });

    it("builds manageable application list with built-ins plus deduplicated business app admin IDs", () => {
        expect(buildManageableApplications([])).toEqual([
            { id: "app-center", name: "应用中心" },
            { id: "agent", name: "Agent" },
        ]);

        const installed: AppSummary[] = [
            makeApp({ id: "agent", name: "Agent" }),
            makeApp({ id: "app-center", name: "应用中心" }),
            makeApp({
                id: "test-calculator",
                name: "计算器",
                source: "catalog",
            }),
        ];

        expect(
            buildManageableApplications(
                [
                    {
                        app_admin_ids: [
                            "zeta-tool",
                            "test-calculator",
                            "agent",
                            "   ",
                        ],
                    },
                    {
                        app_admin_ids: ["test-calculator", "alpha-notes"],
                    },
                    {},
                ],
                installed,
            ),
        ).toEqual([
            { id: "app-center", name: "应用中心" },
            { id: "agent", name: "Agent" },
            { id: "alpha-notes", name: "alpha-notes" },
            { id: "test-calculator", name: "计算器" },
            { id: "zeta-tool", name: "zeta-tool" },
        ]);
    });

    it("builds atomic permissions save payloads, hides super-admin app deltas, and reconciles server state", () => {
        const account = {
            user_id: "u-1",
            username: "tester",
            system_role: "user" as const,
            app_admin_ids: ["app-center", "unshown-app"],
        };

        // No-op returns null so Save stays disabled.
        expect(
            buildPermissionsSavePayload({
                account,
                canEditRole: true,
                draftRole: "user",
                draftAppIds: ["app-center"],
                manageableAppIds: ["app-center", "agent"],
            }),
        ).toBeNull();

        // Single payload captures role change + explicit grant + explicit revoke (false),
        // without touching unshown app grants outside manageableAppIds.
        const combined = buildPermissionsSavePayload({
            account,
            canEditRole: true,
            draftRole: "admin",
            draftAppIds: ["agent"],
            manageableAppIds: ["app-center", "agent"],
        });
        expect(combined).toEqual({
            user_id: "u-1",
            expected_system_role: "user",
            expected_app_admin_ids: ["app-center", "unshown-app"],
            system_role: "admin",
            app_admin_changes: [
                { app_id: "app-center", enabled: false },
                { app_id: "agent", enabled: true },
            ],
        });

        // Reconciling uncertain saves compares full resulting set (preserving unshown-app).
        expect(
            accountMatchesPermissionsPayload(
                {
                    ...account,
                    system_role: "admin",
                    app_admin_ids: ["unshown-app", "agent"],
                },
                combined!,
            ),
        ).toBe(true);
        expect(
            accountMatchesPermissionsPayload(
                {
                    ...account,
                    system_role: "admin",
                    app_admin_ids: ["agent"],
                },
                combined!,
            ),
        ).toBe(false);

        // Promoting to super_admin never emits hidden app_admin_changes.
        const promoted = buildPermissionsSavePayload({
            account,
            canEditRole: true,
            draftRole: "super_admin",
            draftAppIds: ["agent"],
            manageableAppIds: ["app-center", "agent"],
        });
        expect(promoted).toEqual({
            user_id: "u-1",
            expected_system_role: "user",
            expected_app_admin_ids: ["app-center", "unshown-app"],
            system_role: "super_admin",
            app_admin_changes: [],
        });

        // System admin cannot emit system_role field even if draftRole differs.
        const adminOnly = buildPermissionsSavePayload({
            account,
            canEditRole: false,
            draftRole: "super_admin",
            draftAppIds: ["app-center", "agent"],
            manageableAppIds: ["app-center", "agent"],
        });
        expect(adminOnly).toEqual({
            user_id: "u-1",
            expected_system_role: "user",
            expected_app_admin_ids: ["app-center", "unshown-app"],
            app_admin_changes: [{ app_id: "agent", enabled: true }],
        });

        // Error classification distinguishes conflict, uncertain, forbidden, and definite business errors.
        expect(
            classifyPermissionsSaveError(
                "权限已被他人更新，请先加载最新权限后再核对保存",
            ),
        ).toBe("conflict");
        expect(
            classifyPermissionsSaveError(
                "权限保存结果待确认，请刷新核对最新权限后再试",
            ),
        ).toBe("uncertain");
        expect(classifyPermissionsSaveError("等待网关响应超时")).toBe(
            "uncertain",
        );
        expect(classifyPermissionsSaveError("网关连接已断开")).toBe(
            "uncertain",
        );
        expect(classifyPermissionsSaveError("需要系统管理员权限")).toBe(
            "forbidden",
        );
        expect(classifyPermissionsSaveError("账号不可管理")).toBe("forbidden");
        expect(
            classifyPermissionsSaveError("系统至少需要保留一名超级管理员"),
        ).toBe("error");
        expect(
            formatPermissionsConflictDescription(
                "权限已被他人更新，请先加载最新权限后再核对保存",
            ),
        ).toBe("请先加载最新权限后再核对保存");
        expect(formatPermissionsConflictDescription("权限已被他人更新")).toBe(
            "请先加载最新权限后再核对保存。",
        );
    });

    it("shares elevated AppShell navigation and macOS 27 grouped surfaces across Settings and App Center", () => {
        const settingsView = readFileSync(
            new URL("../builtins/settings/src/view.tsx", import.meta.url),
            "utf8",
        );
        const appCenterView = readFileSync(
            new URL("../builtins/app-center/src/view.tsx", import.meta.url),
            "utf8",
        );
        const settingsCss = readFileSync(
            new URL("../builtins/settings/src/styles.css", import.meta.url),
            "utf8",
        ).replace(/\/\*[\s\S]*?\*\//g, "");

        const appearanceSection = readFileSync(
            new URL(
                "../builtins/settings/src/AppearanceSection.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        const settingsAppIcon = readFileSync(
            new URL(
                "../builtins/settings/src/SettingsAppIcon.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        const appsSection = readFileSync(
            new URL(
                "../builtins/settings/src/AppsSection.tsx",
                import.meta.url,
            ),
            "utf8",
        );
        const appDetail = readFileSync(
            new URL("../builtins/settings/src/AppDetail.tsx", import.meta.url),
            "utf8",
        );
        const userPermissions = readFileSync(
            new URL(
                "../builtins/settings/src/UserPermissionsPage.tsx",
                import.meta.url,
            ),
            "utf8",
        );

        expect(settingsView).toContain('variant="elevated"');
        expect(appCenterView).toContain('variant="elevated"');
        expect(appearanceSection).toContain('from "@skynet/ui"');
        expect(appearanceSection).toContain('from "@skynet/ui/s1"');
        expect(appearanceSection).toContain("<LiquidGlassRegion");
        expect(appearanceSection).toContain("<LiquidGlass");
        expect(appearanceSection).toContain("InfoPopover");
        expect(appearanceSection).toContain('data-appearance-effective=""');
        expect(appearanceSection).toContain("当前{effectiveLabel}");
        expect(appearanceSection).not.toContain("当前跟随系统：");
        expect(appearanceSection).not.toContain(
            "预览效果与桌面保持一致，降低透明度时自动退回实底",
        );
        expect(appearanceSection).toContain('label="液态玻璃说明"');
        expect(appearanceSection).toContain('label="动态效果说明"');
        expect(settingsAppIcon).toContain("builtinAppArtworkSrc");
        expect(appsSection).toContain('from "./SettingsAppIcon"');
        expect(appsSection).toContain('label="运行异常"');
        expect(appsSection).toContain('addEventListener("close"');
        expect(appDetail).toContain('from "./SettingsAppIcon"');
        expect(appDetail).not.toContain('from "./AppsSection"');
        expect(appDetail).toContain('data-app-detail="true"');
        expect(appDetail).toContain('data-macos-group="true"');
        expect(appDetail).toContain('data-macos-section-label="true"');
        expect(appDetail).toContain("ChevronLeftIcon");
        expect(appDetail).toContain("SettingsAppIcon");
        expect(userPermissions).toContain(
            'data-permissions-dirty-badge="true"',
        );
        expect(userPermissions).toContain(
            'data-permissions-role-consequence="true"',
        );
        expect(userPermissions).toContain('title="注意权限影响"');
        expect(userPermissions).not.toContain("权限变更说明");
        expect(settingsCss).toContain(
            '.skynet-wallpaper-card[data-selected="true"]',
        );
        expect(settingsCss).toContain(".skynet-glass-preview-stage");
        expect(settingsCss).toContain("[data-settings-app-icon]");
        expect(settingsCss).not.toContain(".skynet-glass-preview-pill");
        expect(settingsCss).toContain("@media (prefers-contrast: more)");
        expect(settingsCss).toContain("var(--color-info)");
        expect(settingsCss).not.toMatch(/#[0-9a-fA-F]{3,8}\b/);
        expect(settingsCss).not.toContain("!important");
        expect(settingsCss).not.toMatch(/\.x[a-z0-9]{5,}\b/);
    });

    it("formats infrastructure labels and validates Gitea credential rotation input", () => {
        expect(sectionMeta("infrastructure").label).toBe("基础设施");
        expect(searchSettings("gitea").map((item) => item.section)).toEqual([
            "infrastructure",
        ]);
        expect(searchSettings("mongodb").map((item) => item.section)).toEqual([
            "infrastructure",
        ]);
        expect(formatDeployModeLabel("local")).toContain("local");
        expect(formatDeployModeLabel("external-local")).toContain(
            "external-local",
        );
        expect(formatInfraModeLabel("builtin")).toBe("平台内置容器");
        expect(formatInfraModeLabel("external")).toBe("外部托管");
        expect(formatCredentialSourceLabel("database")).toContain(
            "platform_settings",
        );
        expect(formatCredentialSourceLabel("secret")).toContain(
            "skynet-gitea-admin",
        );

        expect(
            validateGiteaRotationDraft({
                username: "",
                password: "",
                token: "",
            }).ok,
        ).toBe(false);
        expect(
            validateGiteaRotationDraft({
                username: "admin",
                password: "",
                token: "",
            }).ok,
        ).toBe(false);
        expect(
            validateGiteaRotationDraft({
                username: "admin",
                password: "secret",
                token: "",
            }).ok,
        ).toBe(true);
        expect(
            validateGiteaRotationDraft({
                username: "",
                password: "",
                token: "tok_123",
            }).ok,
        ).toBe(true);
    });
});
