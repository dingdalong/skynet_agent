import assert from "node:assert/strict";
import test from "node:test";
import {
    PROBE_JSON_MARKER,
    checkK3sRegistryMirror,
    evaluateRerunGuard,
    normalizeIpv4CidrList,
    parseDeployEnv,
    parseMongoProbeOutput,
    renderDeployEnv,
    testExternalGitea,
    validateSetupInput,
} from "./wizard-core.mjs";
import { createWizardServer } from "./server.mjs";

test("normalizeIpv4CidrList 自动将单 IP 转为 /32 并拒绝非法网段", () => {
    assert.deepEqual(
        normalizeIpv4CidrList("10.0.0.10, 192.168.1.0/24 10.0.0.10"),
        ["10.0.0.10/32", "192.168.1.0/24"],
    );
    assert.throws(() => normalizeIpv4CidrList(""), /不能为空/);
    assert.throws(() => normalizeIpv4CidrList("git.example.com"), /合法 IPv4/);
    assert.throws(() => normalizeIpv4CidrList("10.0.0.256/32"), /越界/);
    assert.throws(() => normalizeIpv4CidrList("10.0.0.1/33"), /越界/);
});

test("validateSetupInput 强校验 external-local 必填稳定 CIDR、禁止 mongodb+srv 与 HTTPS 禁 insecure", () => {
    const localCfg = validateSetupInput({ deployMode: "local" });
    assert.equal(localCfg.deployMode, "local");
    assert.equal(localCfg.gatewayPort, 18787);
    assert.equal(localCfg.giteaRegistryEntryPort, 18790);

    assert.throws(
        () =>
            validateSetupInput({
                deployMode: "external-local",
                mongo: {
                    host: "mongodb+srv://cluster.example",
                    username: "root",
                    password: "pw",
                    egressCidrs: "10.0.0.10",
                },
                gitea: {
                    url: "https://git.corp.example:3000",
                    org: "skynet-apps",
                    username: "admin",
                    password: "pw",
                    egressCidrs: "10.0.0.20",
                },
            }),
        /mongodb\+srv/,
    );

    assert.throws(
        () =>
            validateSetupInput({
                deployMode: "external-local",
                mongo: {
                    host: "10.0.0.10",
                    username: "root",
                    password: "pw",
                    egressCidrs: "",
                },
                gitea: {
                    url: "https://git.corp.example:3000",
                    org: "skynet-apps",
                    username: "admin",
                    password: "pw",
                    egressCidrs: "10.0.0.20",
                },
            }),
        /稳定 IP\/CIDR/,
    );

    const ext = validateSetupInput({
        deployMode: "external-local",
        mongo: {
            host: "10.0.0.10",
            port: 27017,
            authdb: "admin",
            name: "skynet_agent",
            username: "root",
            password: "pw",
            egressCidrs: "10.0.0.10",
        },
        gitea: {
            url: "https://git.corp.example:3000/",
            org: "skynet-apps",
            registryHost: "git.corp.example:3000",
            username: "admin",
            password: "pw",
            egressCidrs: "10.0.0.20",
        },
    });
    assert.equal(ext.gitea.insecure, false);
    assert.deepEqual(ext.mongo.egressCidrs, ["10.0.0.10/32"]);
    assert.deepEqual(ext.gitea.egressCidrs, ["10.0.0.20/32"]);

    const envText = renderDeployEnv(ext);
    assert.ok(!envText.includes("pw"), ".deploy.env 绝不得落盘明文密码");
    const parsedEnv = parseDeployEnv(envText);
    assert.equal(parsedEnv.DEPLOY_MODE, "external-local");
    assert.equal(parsedEnv.MONGO_EGRESS_CIDRS, "10.0.0.10/32");
    assert.equal(parsedEnv.GITEA_EGRESS_CIDRS, "10.0.0.20/32");
});

test("evaluateRerunGuard 首次空库放行，已初始化重跑拦截空库、拦截改 Registry/Org 并强制确认差异", () => {
    const extTarget = validateSetupInput({
        deployMode: "external-local",
        mongo: {
            host: "10.0.0.11",
            port: 27017,
            authdb: "admin",
            name: "skynet_agent",
            username: "root",
            password: "pw",
            egressCidrs: "10.0.0.11",
        },
        gitea: {
            url: "https://git.corp.example:3000",
            org: "skynet-apps",
            registryHost: "git.corp.example:3000",
            username: "admin",
            password: "pw",
            egressCidrs: "10.0.0.20",
        },
    });

    // 1. 首次空库安装放行
    const fresh = evaluateRerunGuard({
        existing: { hasAnyConfig: false, initialized: false, businessAppCount: 0 },
        target: extTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: false, hasSuperAdmin: false },
    });
    assert.equal(fresh.allowed, true);

    const existingInit = {
        hasAnyConfig: true,
        deployMode: "external-local",
        initialized: true,
        businessAppCount: 2,
        mongo: {
            host: "10.0.0.10",
            port: 27017,
            authdb: "admin",
            name: "skynet_agent",
            username: "root",
            egressCidrs: ["10.0.0.10/32"],
        },
        gitea: {
            url: "https://git.corp.example:3000",
            org: "skynet-apps",
            registryHost: "git.corp.example:3000",
            egressCidrs: ["10.0.0.20/32"],
        },
    };

    // 2. 已初始化重跑遇到空库（缺 bootstrap=true 或 super_admin）→ 强拒
    const emptyTarget = evaluateRerunGuard({
        existing: existingInit,
        target: extTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: false, hasSuperAdmin: true },
        confirmManualMigration: true,
    });
    assert.equal(emptyTarget.allowed, false);
    assert.equal(emptyTarget.code, "TARGET_MONGO_UNINITIALIZED");

    // 3. 已有未下架业务应用时尝试修改 Registry 端口或组织名 → 强拒
    const changedRegTarget = {
        ...extTarget,
        gitea: { ...extTarget.gitea, registryHost: "git.corp.example:3443" },
    };
    const lockedReg = evaluateRerunGuard({
        existing: existingInit,
        target: changedRegTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
        confirmManualMigration: true,
    });
    assert.equal(lockedReg.allowed, false);
    assert.equal(lockedReg.code, "GITEA_IDENTITY_LOCKED");

    const changedOrgTarget = {
        ...extTarget,
        gitea: { ...extTarget.gitea, org: "other-org" },
    };
    const lockedOrg = evaluateRerunGuard({
        existing: existingInit,
        target: changedOrgTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
        confirmManualMigration: true,
    });
    assert.equal(lockedOrg.allowed, false);
    assert.equal(lockedOrg.code, "GITEA_IDENTITY_LOCKED");

    // 4. 满足两条底线但地址发生变化且未勾选确认 → 要求差异确认
    const needsConfirm = evaluateRerunGuard({
        existing: existingInit,
        target: extTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
        confirmManualMigration: false,
    });
    assert.equal(needsConfirm.allowed, false);
    assert.equal(needsConfirm.needsConfirmation, true);
    assert.ok(needsConfirm.diff.some((d) => d.field === "mongo.host"));

    // 5. 勾选确认后放行
    const confirmed = evaluateRerunGuard({
        existing: existingInit,
        target: extTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
        confirmManualMigration: true,
    });
    assert.equal(confirmed.allowed, true);
});

test("parseMongoProbeOutput 保留清理失败残留告警", () => {
    const parsed = parseMongoProbeOutput(
        `warning noise\n${PROBE_JSON_MARKER}${JSON.stringify({
            ok: false,
            probeName: "app_probe_abc123",
            error: "dropDatabase 失败",
            cleanupWarnings: [
                { kind: "database", name: "app_probe_abc123", error: "not authorized" },
            ],
        })}\n`,
    );
    assert.equal(parsed.ok, false);
    assert.equal(parsed.cleanupWarnings.length, 1);
    assert.equal(parsed.cleanupWarnings[0].name, "app_probe_abc123");
});

test("testExternalGitea 与 checkK3sRegistryMirror 校验完整能力", async () => {
    const fakeReq = async ({ url }) => {
        if (url.endsWith("/api/v1/user")) return { status: 200, json: { is_admin: true } };
        if (url.includes("/api/v1/admin/users")) return { status: 200, json: [] };
        if (url.endsWith("/api/v1/orgs/skynet-apps")) {
            return { status: 200, json: { visibility: "private" } };
        }
        if (url.endsWith("/api/v1/users/admin/tokens")) return { status: 200, json: [] };
        if (url.endsWith("/v2/")) {
            return { status: 401, headers: { "docker-distribution-api-version": "registry/2.0" } };
        }
        return { status: 404, json: {} };
    };
    const res = await testExternalGitea(
        {
            url: "https://git.corp.example:3000",
            org: "skynet-apps",
            registryHost: "git.corp.example:3000",
            username: "admin",
            password: "secret",
        },
        fakeReq,
    );
    assert.equal(res.ok, true);
    assert.equal(res.basicChecked, true);

    const mirrorOk = checkK3sRegistryMirror({
        registriesYaml:
            'mirrors:\n  "gitea.skynet-agent-core.svc:3000":\n    endpoint:\n      - "http://127.0.0.1:18790"\n',
        registryHost: "gitea.skynet-agent-core.svc:3000",
        entryPort: 18790,
    });
    assert.equal(mirrorOk.configured, true);

    const mirrorMissing = checkK3sRegistryMirror({
        registriesYaml: "",
        registryHost: "gitea.skynet-agent-core.svc:3000",
        entryPort: 18790,
    });
    assert.equal(mirrorMissing.configured, false);
    assert.ok(mirrorMissing.snippet.includes("127.0.0.1:18790"));
});

test("Wizard HTTP Server 强校验 127.0.0.1 Host 与一次性 CSRF Token", async () => {
    const fakeAdapter = {
        envFilePath: "/tmp/skynet-setup-test.env",
        resolveProject: async () => ({
            project: "skynet-test",
            coreNs: "skynet-test-core",
            appsNs: "skynet-test-apps",
        }),
        checkNodePidsLimit: async () => ({
            ok: true,
            nodes: [{ name: "node1", podPidsLimit: 2048, ok: true }],
        }),
        inspectExisting: async () => ({
            hasAnyConfig: false,
            deployMode: "local",
            gatewayPort: 18787,
            webClientPort: 18788,
            giteaRegistryEntryPort: 18790,
            initialized: false,
            businessAppCount: 0,
            mongo: null,
            gitea: null,
        }),
        readK3sMirrorConfig: async () => ({
            configured: false,
            registryHost: "gitea.skynet-test-core.svc:3000",
            entryPort: 18790,
            snippet: "mirrors:",
        }),
    };
    const { server, token } = createWizardServer({ adapter: fakeAdapter });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const port = server.address().port;
    try {
        const htmlRes = await fetch(`http://127.0.0.1:${port}/`);
        assert.equal(htmlRes.status, 200);
        const html = await htmlRes.text();
        assert.ok(html.includes(token));

        // 缺少 CSRF Token 的 POST 必须被 403 拒绝
        const noCsrf = await fetch(`http://127.0.0.1:${port}/api/check-apply`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ deployMode: "local" }),
        });
        assert.equal(noCsrf.status, 403);

        // 携带正确 CSRF Token 的 POST 放行
        const okCheck = await fetch(`http://127.0.0.1:${port}/api/check-apply`, {
            method: "POST",
            headers: {
                "Content-Type": "application/json",
                "X-Setup-Token": token,
            },
            body: JSON.stringify({ deployMode: "local" }),
        });
        assert.equal(okCheck.status, 200);
        const body = await okCheck.json();
        assert.equal(body.guard.allowed, true);
    } finally {
        await new Promise((r) => server.close(r));
    }
});
