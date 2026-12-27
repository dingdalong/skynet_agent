import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import test from "node:test";
import {
    PROBE_JSON_MARKER,
    buildMongoProbeScript,
    checkK3sRegistryMirror,
    computePortDiff,
    evaluateRerunGuard,
    normalizeIpv4CidrList,
    parseDeployEnv,
    parseDeployEnvStrict,
    parseMongoProbeOutput,
    renderDeployEnv,
    resolveEffectiveDeployConfig,
    sanitizeCleanupWarnings,
    sanitizeDiagnosticText,
    testExternalGitea,
    validateSetupInput,
} from "./wizard-core.mjs";
import { createK8sAdapter, createWizardServer } from "./server.mjs";

function makeMockStartChild({ code = 0, delayMs = 10, lines = ["mock start ok"] } = {}) {
    const child = new EventEmitter();
    child.stdout = new PassThrough();
    child.stderr = new PassThrough();
    setTimeout(() => {
        for (const l of lines) child.stdout.write(`${l}\n`);
        child.stdout.end();
        child.stderr.end();
        child.emit("close", code);
    }, delayMs);
    return child;
}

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

    // 重跑向导保存其他参数时，必须无损保留已有的 PUBLIC_ORIGIN / REAL_IP_HEADER / LOCAL_ENTRY_CIDR，且不保留未知字段。
    const preservedText = renderDeployEnv(localCfg, {
        PUBLIC_ORIGIN: "https://skynet.example.com:8443",
        REAL_IP_HEADER: "CF-Connecting-IP",
        LOCAL_ENTRY_CIDR: "10.42.0.1/32",
        UNRELATED_SECRET: "should-not-persist",
    });
    const parsedPreserved = parseDeployEnv(preservedText);
    assert.equal(parsedPreserved.DEPLOY_MODE, "local");
    assert.equal(parsedPreserved.PUBLIC_ORIGIN, "https://skynet.example.com:8443");
    assert.equal(parsedPreserved.REAL_IP_HEADER, "CF-Connecting-IP");
    assert.equal(parsedPreserved.LOCAL_ENTRY_CIDR, "10.42.0.1/32");
    assert.equal(parsedPreserved.UNRELATED_SECRET, undefined);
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

test("旧库探测失败时 fail-closed 按已初始化且存在业务应用拦截，防止误切空库或改镜像仓", () => {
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
    const failedExisting = {
        hasAnyConfig: true,
        deployMode: "local",
        initialized: false,
        inspectFailed: true,
        businessAppCount: 0,
        mongo: { host: "mongodb.skynet-agent-core.svc", port: 27017 },
        gitea: {
            url: "http://gitea.skynet-agent-core.svc:3000",
            org: "skynet-apps",
            registryHost: "gitea.skynet-agent-core.svc:3000",
        },
    };

    // 旧库连不上 + 目标是空库 → 必须拦截（绝不当首次安装放行）
    const emptyBlocked = evaluateRerunGuard({
        existing: failedExisting,
        target: extTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: false, hasSuperAdmin: false },
        confirmManualMigration: false,
    });
    assert.equal(emptyBlocked.allowed, false);
    assert.equal(emptyBlocked.code, "TARGET_MONGO_UNINITIALIZED");

    // 旧库连不上 + 目标非空但镜像仓地址变化 → 保守按已有业务应用拦截
    const regBlocked = evaluateRerunGuard({
        existing: failedExisting,
        target: extTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
        confirmManualMigration: true,
    });
    assert.equal(regBlocked.allowed, false);
    assert.equal(regBlocked.code, "GITEA_IDENTITY_LOCKED");

    // 旧库连不上 + 地址不变但未勾选确认 → 要求差异确认
    const sameRegTarget = {
        ...extTarget,
        gitea: {
            ...extTarget.gitea,
            registryHost: "gitea.skynet-agent-core.svc:3000",
        },
    };
    const confirmBlocked = evaluateRerunGuard({
        existing: failedExisting,
        target: sameRegTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
        confirmManualMigration: false,
    });
    assert.equal(confirmBlocked.allowed, false);
    assert.equal(confirmBlocked.needsConfirmation, true);
});

test("模式切换 local → external-local → local 备份并完整恢复内置 Secret，纯外部切内置清理旧外部 Secret", async () => {
    const secrets = {
        "skynet-mongo-config": {
            host: "mongodb.skynet-test-core.svc",
            port: "27017",
            username: "root",
            password: "builtin-mongo-random-pass",
            authdb: "admin",
            name: "skynet_agent",
        },
        "skynet-gitea-admin": {
            url: "http://gitea.skynet-test-core.svc:3000",
            org: "skynet-apps",
            registry_host: "gitea.skynet-test-core.svc:3000",
            insecure: "1",
            username: "skynet-admin",
            password: "builtin-gitea-random-pass",
        },
    };
    let curDeployMode = "local";
    const fakeAdapter = {
        envFilePath: "/tmp/skynet-setup-switch-test.env",
        resolveProject: async () => ({
            project: "skynet-test",
            coreNs: "skynet-test-core",
            appsNs: "skynet-test-apps",
        }),
        checkNodePidsLimit: async () => ({
            ok: true,
            nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }],
        }),
        ensureCoreNamespace: async () => {},
        readSecret: async (_ns, name) => (secrets[name] ? { ...secrets[name] } : null),
        applySecret: async (_ns, name, _proj, data) => {
            secrets[name] = { ...data };
        },
        deleteSecret: async (_ns, name) => {
            delete secrets[name];
        },
        hasBuiltinMongoPvc: async () => true,
        probeMongo: async () => ({
            ok: true,
            hasBootstrap: false,
            hasSuperAdmin: false,
            cleanupWarnings: [],
        }),
        inspectExisting: async () => ({
            hasAnyConfig: true,
            deployMode: curDeployMode,
            gatewayPort: 18787,
            webClientPort: 18788,
            giteaRegistryEntryPort: 18790,
            initialized: false,
            inspectFailed: false,
            businessAppCount: 0,
            mongo: secrets["skynet-mongo-config"] ?? null,
            gitea: secrets["skynet-gitea-admin"] ?? null,
        }),
        writeDeployEnv: (t) => {
            curDeployMode = t.deployMode;
            return "/tmp/skynet-setup-switch-test.env";
        },
        readK3sMirrorConfig: async () => ({ configured: true }),
        spawnStartScript: () => makeMockStartChild({ code: 0 }),
    };

    const { server, token } = createWizardServer({
        adapter: fakeAdapter,
        testGitea: async () => ({ ok: true, message: "ok" }),
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const port = server.address().port;
    const postJson = async (p, payload) => {
        const res = await fetch(`http://127.0.0.1:${port}${p}`, {
            method: "POST",
            headers: {
                "Content-Type": "application/json",
                "X-Setup-Token": token,
            },
            body: JSON.stringify(payload),
        });
        return { status: res.status, data: await res.json() };
    };
    const postApply = async (payload) => {
        if (payload.deployMode === "external-local") {
            assert.equal((await postJson("/api/test-mongo", { mongo: payload.mongo })).data.ok, true);
            assert.equal((await postJson("/api/test-gitea", { gitea: payload.gitea })).data.ok, true);
        }
        const preview = await postJson("/api/check-apply", payload);
        assert.equal(preview.status, 200);
        const res = await fetch(`http://127.0.0.1:${port}/api/apply`, {
            method: "POST",
            headers: {
                "Content-Type": "application/json",
                "X-Setup-Token": token,
            },
            body: JSON.stringify({ ...payload, reviewToken: preview.data.reviewToken }),
        });
        assert.equal(res.status, 200);
        const lines = (await res.text()).trim().split("\n").map((l) => JSON.parse(l));
        assert.equal(lines.at(-1)?.ok, true);
    };
    try {
        // 1. local → external-local：自动备份原内置随机密码并写入外部 Secret
        await postApply({
            deployMode: "external-local",
            mongo: {
                host: "10.0.0.10",
                port: 27017,
                authdb: "admin",
                name: "skynet_agent",
                username: "extroot",
                password: "ext-mongo-password",
                egressCidrs: "10.0.0.10",
            },
            gitea: {
                url: "https://git.corp.example:3000",
                org: "skynet-apps",
                registryHost: "git.corp.example:3000",
                username: "extadmin",
                password: "ext-gitea-password",
                egressCidrs: "10.0.0.20",
            },
        });
        assert.equal(secrets["skynet-mongo-config"].host, "10.0.0.10");
        assert.equal(
            secrets["skynet-mongo-config-builtin-backup"].password,
            "builtin-mongo-random-pass",
        );
        assert.equal(
            secrets["skynet-gitea-admin-builtin-backup"].password,
            "builtin-gitea-random-pass",
        );

        // 2. external-local → local：从备份精确恢复原内置密码与地址，匹配原内置 PVC
        await postApply({ deployMode: "local" });
        assert.equal(secrets["skynet-mongo-config"].host, "mongodb.skynet-test-core.svc");
        assert.equal(secrets["skynet-mongo-config"].password, "builtin-mongo-random-pass");
        assert.equal(secrets["skynet-gitea-admin"].url, "http://gitea.skynet-test-core.svc:3000");
        assert.equal(secrets["skynet-gitea-admin"].password, "builtin-gitea-random-pass");

        // 3. 无内置备份的纯外部环境切 local：删除旧外部 Secret，避免 start.sh 跳过重建仍连外部库
        delete secrets["skynet-mongo-config-builtin-backup"];
        delete secrets["skynet-gitea-admin-builtin-backup"];
        secrets["skynet-mongo-config"] = { host: "10.0.0.99", password: "ext" };
        secrets["skynet-gitea-admin"] = { url: "https://ext.example", password: "ext" };
        curDeployMode = "external-local";
        await postApply({ deployMode: "local" });
        assert.equal(secrets["skynet-mongo-config"], undefined);
        assert.equal(secrets["skynet-gitea-admin"], undefined);
    } finally {
        await new Promise((r) => server.close(r));
    }
});

test("首次本地安装中途失败遗留 .deploy.env 时重跑可按首次安装放行，kubectl 读取异常或已有 PVC 仍 fail-closed", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-wizard-inspect-"));
    const envFile = path.join(tmpDir, ".deploy.env");
    try {
        // 1. 首次安装中途失败：本地已有 .deploy.env，但集群里没有两个 Secret 也没有内置 MongoDB PVC → 按首次安装放行
        fs.writeFileSync(envFile, "DEPLOY_MODE=local\nGATEWAY_PORT=18787\n", "utf8");
        const cleanAdapter = createK8sAdapter({
            deployEnvFile: envFile,
            kctl: async (args) => {
                if (args.includes("secret") && args.includes("--ignore-not-found")) {
                    return { stdout: "", stderr: "" };
                }
                if (args.includes("pvc")) {
                    return { stdout: "", stderr: "" };
                }
                throw new Error(`unexpected kctl: ${args.join(" ")}`);
            },
        });
        const fresh = await cleanAdapter.inspectExisting({
            project: "skynet-test",
            coreNs: "skynet-test-core",
        });
        assert.equal(fresh.hasAnyConfig, false);
        assert.equal(fresh.inspectFailed, false);
        assert.equal(fresh.initialized, false);
        const freshGuard = evaluateRerunGuard({
            existing: fresh,
            target: validateSetupInput({ deployMode: "local" }),
            coreNs: "skynet-test-core",
        });
        assert.equal(freshGuard.allowed, true);

        // 2. 没有 .deploy.env 但 kubectl 读取 Secret 超时/失败 → readSecret 抛错，inspectExisting 必须 fail-closed 拦截切空库
        fs.unlinkSync(envFile);
        const timeoutAdapter = createK8sAdapter({
            deployEnvFile: envFile,
            kctl: async () => {
                throw new Error("Unable to connect to the server: i/o timeout");
            },
        });
        await assert.rejects(
            () => timeoutAdapter.readSecret("skynet-test-core", "skynet-mongo-config"),
            /i\/o timeout/,
        );
        const failedInspect = await timeoutAdapter.inspectExisting({
            project: "skynet-test",
            coreNs: "skynet-test-core",
        });
        assert.equal(failedInspect.hasAnyConfig, true);
        assert.equal(failedInspect.k8sReadFailed, true);
        assert.equal(failedInspect.inspectFailed, true);
        assert.match(failedInspect.inspectWarning, /i\/o timeout/);
        // 即使目标库已初始化且管理员勾选确认、试图更换镜像仓地址，读不到集群现状时也必须直接拦截停下
        const blockedByClusterRead = evaluateRerunGuard({
            existing: failedInspect,
            target: validateSetupInput({
                deployMode: "external-local",
                mongo: {
                    host: "10.0.0.10",
                    port: 27017,
                    authdb: "admin",
                    name: "skynet_agent",
                    username: "extroot",
                    password: "secret",
                    egressCidrs: "10.0.0.10",
                },
                gitea: {
                    url: "https://other-git.example:3000",
                    org: "other-org",
                    registryHost: "other-git.example:3000",
                    username: "admin",
                    password: "secret",
                    egressCidrs: "10.0.0.20",
                },
            }),
            coreNs: "skynet-test-core",
            mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
            confirmManualMigration: true,
        });
        assert.equal(blockedByClusterRead.allowed, false);
        assert.equal(blockedByClusterRead.code, "CLUSTER_INSPECT_FAILED");

        // 3. Secret 缺失但集群里已有内置 MongoDB PVC → 仍 fail-closed，且无法跳过核对更换镜像仓
        const pvcOnlyAdapter = createK8sAdapter({
            deployEnvFile: envFile,
            kctl: async (args) => {
                if (args.includes("secret")) return { stdout: "", stderr: "" };
                if (args.includes("pvc")) return { stdout: "persistentvolumeclaim/data-mongodb-0\n", stderr: "" };
                throw new Error(`unexpected kctl: ${args.join(" ")}`);
            },
        });
        const pvcInspect = await pvcOnlyAdapter.inspectExisting({
            project: "skynet-test",
            coreNs: "skynet-test-core",
        });
        assert.equal(pvcInspect.hasAnyConfig, true);
        assert.equal(pvcInspect.k8sReadFailed, false);
        assert.equal(pvcInspect.inspectFailed, true);
        const blockedPvcRegChange = evaluateRerunGuard({
            existing: pvcInspect,
            target: validateSetupInput({
                deployMode: "external-local",
                mongo: {
                    host: "10.0.0.10",
                    port: 27017,
                    authdb: "admin",
                    name: "skynet_agent",
                    username: "extroot",
                    password: "secret",
                    egressCidrs: "10.0.0.10",
                },
                gitea: {
                    url: "https://other-git.example:3000",
                    org: "other-org",
                    registryHost: "other-git.example:3000",
                    username: "admin",
                    password: "secret",
                    egressCidrs: "10.0.0.20",
                },
            }),
            coreNs: "skynet-test-core",
            mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
            confirmManualMigration: true,
        });
        assert.equal(blockedPvcRegChange.allowed, false);
        assert.equal(blockedPvcRegChange.code, "GITEA_IDENTITY_LOCKED");
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("createK8sAdapter.writeDeployEnv 覆写 .deploy.env 时无损保留已有外网参数", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-wizard-preserve-"));
    const envPath = path.join(tmpDir, ".deploy.env");
    try {
        fs.writeFileSync(
            envPath,
            [
                "DEPLOY_MODE=local",
                "PUBLIC_ORIGIN=https://skynet.example.com",
                "REAL_IP_HEADER=CF-Connecting-IP",
                "LOCAL_ENTRY_CIDR=10.42.0.1/32",
                "",
            ].join("\n"),
            "utf8",
        );
        const adapter = createK8sAdapter({ deployEnvFile: envPath });
        const target = validateSetupInput({
            deployMode: "local",
            gatewayPort: 18787,
            webClientPort: 18788,
            giteaRegistryEntryPort: 18791,
        });
        adapter.writeDeployEnv(target);
        const saved = parseDeployEnv(fs.readFileSync(envPath, "utf8"));
        assert.equal(saved.GITEA_REGISTRY_ENTRY_PORT, "18791");
        assert.equal(saved.PUBLIC_ORIGIN, "https://skynet.example.com");
        assert.equal(saved.REAL_IP_HEADER, "CF-Connecting-IP");
        assert.equal(saved.LOCAL_ENTRY_CIDR, "10.42.0.1/32");
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("统一配置来源区分、三端口校验、external-local 保存镜像端口、重复键与原子写入失败保护", () => {
    // 1. external-local 必须保存并回读自定义 GITEA_REGISTRY_ENTRY_PORT（如 28790），且拒绝三端口冲突
    const ext28790 = validateSetupInput({
        deployMode: "external-local",
        gatewayPort: 28787,
        webClientPort: 28788,
        giteaRegistryEntryPort: 28790,
        mongo: {
            host: "10.0.0.10",
            username: "root",
            password: "pw",
            egressCidrs: "10.0.0.10",
        },
        gitea: {
            url: "https://git.example.com:3000",
            org: "skynet-apps",
            username: "admin",
            password: "pw",
            egressCidrs: "10.0.0.20",
        },
    });
    const renderedExt = renderDeployEnv(ext28790, [
        { key: "APP_PROJECT", value: "demo-inst" },
        { key: "CORE_NAMESPACE", value: "demo-inst-core" },
        { key: "APPS_NAMESPACE", value: "demo-inst-apps" },
        { key: "KUBE_CONTEXT", value: "skynet-k3s" },
        { key: "REGISTRY", value: "registry.internal:5000" },
        { key: "PUBLIC_ORIGIN", value: "https://demo.example.com:8443" },
        { key: "REAL_IP_HEADER", value: "CF-Connecting-IP" },
        { key: "LOCAL_ENTRY_CIDR", value: "10.42.0.9/32" },
        { key: "CUSTOM_BUILD_NOTE", value: "keep-me" },
        { key: "API_TOKEN", value: "never-persist" },
        { key: "DB_PASSWORD", value: "never-persist" },
    ]);
    const parsedExt = parseDeployEnv(renderedExt);
    assert.equal(parsedExt.DEPLOY_MODE, "external-local");
    assert.equal(parsedExt.GITEA_REGISTRY_ENTRY_PORT, "28790");
    assert.equal(parsedExt.APP_PROJECT, "demo-inst");
    assert.equal(parsedExt.KUBE_CONTEXT, "skynet-k3s");
    assert.equal(parsedExt.REGISTRY, "registry.internal:5000");
    assert.equal(parsedExt.PUBLIC_ORIGIN, "https://demo.example.com:8443");
    assert.equal(parsedExt.CUSTOM_BUILD_NOTE, "keep-me");
    assert.equal(parsedExt.API_TOKEN, undefined);
    assert.equal(parsedExt.DB_PASSWORD, undefined);

    assert.throws(
        () =>
            validateSetupInput({
                deployMode: "external-local",
                gatewayPort: 28787,
                webClientPort: 28788,
                giteaRegistryEntryPort: 28788,
                mongo: {
                    host: "10.0.0.10",
                    username: "root",
                    password: "pw",
                    egressCidrs: "10.0.0.10",
                },
                gitea: {
                    url: "https://git.example.com:3000",
                    org: "skynet-apps",
                    username: "admin",
                    password: "pw",
                    egressCidrs: "10.0.0.20",
                },
            }),
        /端口冲突/,
    );

    // 2. 区分 env / file / default，显式环境变量固定项拒绝页面改写
    const eff = resolveEffectiveDeployConfig({
        env: { WEB_CLIENT_PORT: "29088", DEPLOY_MODE: "local" },
        filePath: "tmp/.deploy.env",
        fileExists: true,
        fileText: "DEPLOY_MODE=external-local\nGATEWAY_PORT=29087\nGITEA_REGISTRY_ENTRY_PORT=29090\nAPP_PROJECT=team_a\n",
    });
    assert.equal(eff.values.APP_PROJECT, "team-a");
    assert.equal(eff.values.WEB_CLIENT_PORT, "29088");
    assert.equal(eff.values.GATEWAY_PORT, "29087");
    assert.equal(eff.sources.WEB_CLIENT_PORT, "env");
    assert.equal(eff.sources.DEPLOY_MODE, "env");
    assert.equal(eff.sources.GATEWAY_PORT, "file");
    assert.equal(eff.sources.GITEA_REGISTRY_ENTRY_PORT, "file");
    assert.equal(eff.sources.LOCAL_ENTRY_CIDR, "default");

    assert.throws(
        () =>
            validateSetupInput(
                {
                    deployMode: "local",
                    gatewayPort: 29087,
                    webClientPort: 18788,
                    giteaRegistryEntryPort: 29090,
                },
                { lockedEnv: eff.lockedEnv },
            ),
        /已由环境变量固定/,
    );

    // 3. 重复键、显式空端口、前导零端口均当场报错
    assert.throws(
        () => parseDeployEnvStrict("GATEWAY_PORT=18787\nGATEWAY_PORT=18799\n", "dup.env"),
        /重复键：GATEWAY_PORT/,
    );
    assert.throws(
        () =>
            resolveEffectiveDeployConfig({
                env: { WEB_CLIENT_PORT: "" },
                filePath: "empty.env",
                fileExists: false,
            }),
        /WEB_CLIENT_PORT.*不能为空.*环境变量/,
    );
    assert.throws(
        () =>
            resolveEffectiveDeployConfig({
                env: {},
                filePath: "zero.env",
                fileExists: true,
                fileText: "GATEWAY_PORT=018787\n",
            }),
        /GATEWAY_PORT.*十进制整数/,
    );

    // 4. 端口变更单列为 portDiff，不混入基础设施迁移差异
    const portDiff = computePortDiff(
        { hasAnyConfig: true, gatewayPort: 18787, webClientPort: 18788, giteaRegistryEntryPort: 18790 },
        { gatewayPort: 18787, webClientPort: 28788, giteaRegistryEntryPort: 28790 },
    );
    assert.equal(portDiff.length, 2);
    assert.equal(portDiff[0].field, "webClientPort");
    assert.equal(portDiff[1].field, "giteaRegistryEntryPort");

    // 5. IGNORE_DEPLOY_ENV=1 不覆盖已有部署文件；部分写入失败（目录只读）时原文件保持完好无残留
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-wizard-atomic-"));
    const envPath = path.join(tmpDir, ".deploy.env");
    try {
        const original = "DEPLOY_MODE=local\nGATEWAY_PORT=18787\nWEB_CLIENT_PORT=18788\nGITEA_REGISTRY_ENTRY_PORT=18790\n";
        fs.writeFileSync(envPath, original, "utf8");
        const ignoreAdapter = createK8sAdapter({
            deployEnvFile: envPath,
            env: { IGNORE_DEPLOY_ENV: "1" },
        });
        assert.throws(
            () => ignoreAdapter.writeDeployEnv(validateSetupInput({ deployMode: "local" })),
            /IGNORE_DEPLOY_ENV=1/,
        );
        assert.equal(fs.readFileSync(envPath, "utf8"), original);

        // 将父目录设为只读模拟临时文件写入失败，验证原文件丝毫未损且无 .tmp 残留
        const roDir = path.join(tmpDir, "ro");
        fs.mkdirSync(roDir, { mode: 0o700 });
        const roEnv = path.join(roDir, ".deploy.env");
        fs.writeFileSync(roEnv, original, "utf8");
        fs.chmodSync(roDir, 0o500);
        try {
            const roAdapter = createK8sAdapter({ deployEnvFile: roEnv, env: {} });
            assert.throws(() => roAdapter.writeDeployEnv(validateSetupInput({ deployMode: "local" })));
            assert.equal(fs.readFileSync(roEnv, "utf8"), original);
            assert.deepEqual(fs.readdirSync(roDir), [".deploy.env"]);
        } finally {
            fs.chmodSync(roDir, 0o700);
        }
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("任务4：数据库业务应用计数精简、预览纯计算不增 Pod、提交复核/状态漂移/并发互斥与清理告警脱敏", async () => {
    // 1. Mongo 探测脚本直接计数且不再传输全量 businessAppIds
    const script = buildMongoProbeScript();
    assert.ok(script.includes("countDocuments(appFilter)"));
    assert.ok(script.includes("hasBusinessApps"));
    assert.ok(!script.includes("businessAppIds"));

    // 2. 脱敏清理告警与错误文案不泄露口令或连接串密码
    assert.equal(
        sanitizeDiagnosticText("mongodb://admin:s3cr3t@10.0.0.1:27017/admin Basic dXNlcjpwYXNz token ghp_abc123"),
        "mongodb://***@10.0.0.1:27017/admin Basic *** token ***",
    );
    const cleanWarnings = sanitizeCleanupWarnings([
        { kind: "pod", namespace: "ns", name: "p1", error: "mongodb://u:pw@host:27017 failed" },
        { kind: "pod", namespace: "ns", name: "p1", error: "mongodb://u:pw@host:27017 failed" },
    ]);
    assert.equal(cleanWarnings.length, 1);
    assert.ok(!cleanWarnings[0].error.includes("pw"));

    // 3. 完整服务端流程校验：
    //    - GET /api/status 仅调用一次 inspectExisting；自动预览 /api/check-apply 复用内存结果，不新增 Pod；
    //    - 伪造客户端 mongoProbe 不被信任；
    //    - 提交前改参 / 目标身份变更 / 集群状态漂移分别精确拒绝；
    //    - 并发双击提交与探测重叠同步拦截 409；
    //    - 移除 dryRunStart 后始终走 spawnStartScript，且汇总各阶段清理告警。
    let inspectCalls = 0;
    let pidsCalls = 0;
    let mongoProbeCalls = 0;
    let giteaProbeCalls = 0;
    let spawnCalls = 0;
    let liveKubeContext = "skynet-k3s";
    let liveFileHash = "hash-v1";
    let liveBusinessApps = 0;
    let liveInitialized = false;
    let liveDeployMode = "local";
    let releaseMongoProbe = null;
    let releaseStartScript = null;

    const fakeAdapter = {
        envFilePath: "/tmp/skynet-task4-test.env",
        resolveProject: async () => ({
            project: "skynet-task4",
            coreNs: "skynet-task4-core",
            appsNs: "skynet-task4-apps",
            kubeContext: liveKubeContext,
            effective: {
                values: {
                    DEPLOY_MODE: liveDeployMode,
                    GATEWAY_PORT: "18787",
                    WEB_CLIENT_PORT: "18788",
                    GITEA_REGISTRY_ENTRY_PORT: "18790",
                    PUBLIC_ORIGIN: "",
                    REAL_IP_HEADER: "X-Forwarded-For",
                    LOCAL_ENTRY_CIDR: "10.42.0.1/32",
                },
                sources: { DEPLOY_MODE: "default" },
                lockedEnv: {},
                ignoreDeployEnv: false,
                fileHash: liveFileHash,
            },
        }),
        checkNodePidsLimit: async () => {
            pidsCalls += 1;
            return { ok: true, nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }] };
        },
        ensureCoreNamespace: async () => {},
        readSecret: async () => null,
        applySecret: async () => {},
        deleteSecret: async () => {},
        hasBuiltinMongoPvc: async () => true,
        inspectExisting: async () => {
            inspectCalls += 1;
            return {
                hasAnyConfig: liveInitialized,
                k8sReadFailed: false,
                deployMode: liveDeployMode,
                gatewayPort: 18787,
                webClientPort: 18788,
                giteaRegistryEntryPort: 18790,
                initialized: liveInitialized,
                inspectFailed: false,
                hasBusinessApps: liveBusinessApps > 0,
                businessAppCount: liveBusinessApps,
                hasBuiltinMongoPvc: true,
                builtinBackupAvailable: true,
                builtinBackupInitialized: liveInitialized,
                cleanupWarnings: [
                    { kind: "pod", namespace: "skynet-task4-core", name: "inspect-p", error: "token secret123 timeout" },
                ],
                mongo: liveInitialized
                    ? { host: "mongodb.skynet-task4-core.svc", port: 27017, authdb: "admin", name: "skynet_agent", username: "root" }
                    : null,
                gitea: liveInitialized
                    ? { url: "http://gitea.skynet-task4-core.svc:3000", org: "skynet-apps", registryHost: "gitea.skynet-task4-core.svc:3000" }
                    : null,
            };
        },
        probeMongo: async () => {
            mongoProbeCalls += 1;
            if (releaseMongoProbe) {
                await new Promise((r) => {
                    releaseMongoProbe.resolveStarted();
                    releaseMongoProbe.finish = r;
                });
            }
            return {
                ok: true,
                latencyMs: 12,
                probeName: "app_probe_1234",
                hasBootstrap: true,
                hasSuperAdmin: true,
                hasBusinessApps: false,
                businessAppCount: 0,
                steps: ["ping", "createUser"],
                cleanupWarnings: [
                    { kind: "user", db: "app_credentials", name: "app_probe_1234", error: "password=supersecret drop failed" },
                ],
            };
        },
        syncGiteaCredsToMongo: async () => ({
            cleanupWarnings: [{ kind: "pod", namespace: "skynet-task4-core", name: "sync-p", error: "delete timeout" }],
        }),
        readK3sMirrorConfig: async () => ({
            configured: true,
            registryHost: "gitea.skynet-task4-core.svc:3000",
            entryPort: 18790,
            snippet: "mirrors:",
        }),
        runLocalPullSelfTest: async () => ({
            ok: true,
            message: "拉镜自检通过",
            cleanupWarnings: [{ kind: "oci-image", name: "probe:1", error: "delete 500" }],
        }),
        writeDeployEnv: () => "/tmp/skynet-task4-test.env",
        spawnStartScript: () => {
            spawnCalls += 1;
            const child = new EventEmitter();
            child.stdout = new PassThrough();
            child.stderr = new PassThrough();
            const finish = () => {
                child.stdout.write("start ok\n");
                child.stdout.end();
                child.stderr.end();
                child.emit("close", 0);
            };
            if (releaseStartScript) {
                releaseStartScript.resolveStarted();
                releaseStartScript.finish = finish;
            } else {
                setTimeout(finish, 10);
            }
            return child;
        },
    };

    const { server, token } = createWizardServer({
        adapter: fakeAdapter,
        testGitea: async () => {
            giteaProbeCalls += 1;
            return { ok: true, message: "gitea ok" };
        },
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const port = server.address().port;
    const reqJson = async (method, p, body) => {
        const res = await fetch(`http://127.0.0.1:${port}${p}`, {
            method,
            headers: {
                "Content-Type": "application/json",
                ...(method === "POST" ? { "X-Setup-Token": token } : {}),
            },
            ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
        });
        const ct = res.headers.get("content-type") || "";
        if (ct.includes("application/x-ndjson")) {
            const text = await res.text();
            return {
                status: res.status,
                events: text.trim().split("\n").map((l) => JSON.parse(l)),
            };
        }
        return { status: res.status, data: await res.json() };
    };

    try {
        // 首屏加载执行一次 inspect + pids，再次调用 /api/status 与自动预览 /api/check-apply 均不新增 inspect/Pod！
        const st1 = await reqJson("GET", "/api/status");
        assert.equal(st1.status, 200);
        assert.equal("businessAppIds" in st1.data.existing, false);
        assert.equal(inspectCalls, 1);
        assert.equal(pidsCalls, 1);

        await reqJson("GET", "/api/status");
        assert.equal(inspectCalls, 1, "未带 refresh=1 的状态读取应复用内存缓存");

        const prev1 = await reqJson("POST", "/api/check-apply", { deployMode: "local" });
        assert.equal(prev1.status, 200);
        assert.equal(prev1.data.guard.allowed, true);
        assert.equal(prev1.data.firstRunNotice, true);
        assert.ok(prev1.data.reviewToken);
        assert.equal(inspectCalls, 1, "自动预览必须纯计算，不得新增 inspectExisting / 探测 Pod");

        // 伪造客户端 mongoProbe 不得绕过外部服务实测
        const extBody = {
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
                url: "https://git.corp.example:3000",
                org: "skynet-apps",
                registryHost: "git.corp.example:3000",
                username: "admin",
                password: "pw",
                egressCidrs: "10.0.0.20",
            },
            mongoProbe: { ok: true, hasBootstrap: true, hasSuperAdmin: true },
        };
        const forgedPreview = await reqJson("POST", "/api/check-apply", extBody);
        assert.equal(forgedPreview.data.guard.allowed, false);
        assert.equal(forgedPreview.data.guard.code, "MONGO_PROBE_REQUIRED");

        // 缺少 reviewToken 或确认后篡改参数均被拒绝
        const noTokenApply = await reqJson("POST", "/api/apply", { deployMode: "local" });
        assert.equal(noTokenApply.status, 409);
        assert.equal(noTokenApply.data.code, "REVIEW_REQUIRED");

        const tamperedApply = await reqJson("POST", "/api/apply", {
            deployMode: "local",
            gatewayPort: 19787,
            reviewToken: prev1.data.reviewToken,
        });
        assert.equal(tamperedApply.status, 409);
        assert.equal(tamperedApply.data.code, "CONFIG_CHANGED_REPREVIEW");

        // 目标身份（kubeContext）在确认后漂移 → 要求重启向导
        liveKubeContext = "other-cluster";
        const ctxDrift = await reqJson("POST", "/api/apply", {
            deployMode: "local",
            reviewToken: prev1.data.reviewToken,
        });
        assert.equal(ctxDrift.status, 409);
        assert.equal(ctxDrift.data.code, "TARGET_IDENTITY_CHANGED");
        assert.equal(ctxDrift.data.mustRestartWizard, true);
        liveKubeContext = "skynet-k3s";

        // 部署文件在确认后发生外部变更 → 要求刷新重确认
        const prev2 = await reqJson("POST", "/api/check-apply", { deployMode: "local" });
        liveFileHash = "hash-v2-external-edit";
        const fileDrift = await reqJson("POST", "/api/apply", {
            deployMode: "local",
            reviewToken: prev2.data.reviewToken,
        });
        assert.equal(fileDrift.status, 409);
        assert.equal(fileDrift.data.code, "DEPLOY_FILE_CHANGED");
        liveFileHash = "hash-v1";

        // 集群现状（例如突然变为已初始化）在确认后漂移 → 409 PREVIEW_STALE
        const prev3 = await reqJson("POST", "/api/check-apply", { deployMode: "local" });
        liveInitialized = true;
        const stateDrift = await reqJson("POST", "/api/apply", {
            deployMode: "local",
            reviewToken: prev3.data.reviewToken,
        });
        assert.equal(stateDrift.status, 409);
        assert.equal(stateDrift.data.code, "PREVIEW_STALE");
        liveInitialized = false;
        await reqJson("GET", "/api/status?refresh=1");
        const pidsAfterRefresh = pidsCalls;

        // 外部探测进行中时提交 → 同步拦截 409 PROBE_IN_PROGRESS
        let startedProbe;
        const probeStartedPromise = new Promise((r) => {
            startedProbe = r;
        });
        releaseMongoProbe = { resolveStarted: startedProbe, finish: null };
        const inFlightProbe = reqJson("POST", "/api/test-mongo", { mongo: extBody.mongo });
        await probeStartedPromise;
        const prevDuringProbe = await reqJson("POST", "/api/check-apply", { deployMode: "local" });
        const applyDuringProbe = await reqJson("POST", "/api/apply", {
            deployMode: "local",
            reviewToken: prevDuringProbe.data.reviewToken,
        });
        assert.equal(applyDuringProbe.status, 409);
        assert.equal(applyDuringProbe.data.code, "PROBE_IN_PROGRESS");
        releaseMongoProbe.finish();
        releaseMongoProbe = null;
        assert.equal((await inFlightProbe).data.ok, true);

        // 并发双击提交：即使传了 dryRunStart: true，也必须同步互斥只启动一次真实 spawnStartScript，且不重复调 checkNodePidsLimit
        const prev4 = await reqJson("POST", "/api/check-apply", {
            deployMode: "local",
            runLocalPullSelfTest: true,
        });
        let startedScript;
        const scriptStartedPromise = new Promise((r) => {
            startedScript = r;
        });
        releaseStartScript = { resolveStarted: startedScript, finish: null };
        const p1 = reqJson("POST", "/api/apply", {
            deployMode: "local",
            runLocalPullSelfTest: true,
            dryRunStart: true,
            reviewToken: prev4.data.reviewToken,
        });
        await scriptStartedPromise;
        const res2 = await reqJson("POST", "/api/apply", {
            deployMode: "local",
            runLocalPullSelfTest: true,
            dryRunStart: true,
            reviewToken: prev4.data.reviewToken,
        });
        assert.equal(res2.status, 409);
        assert.equal(res2.data.code, "ALREADY_APPLYING");
        releaseStartScript.finish();
        releaseStartScript = null;
        const winner = await p1;
        assert.equal(winner.status, 200);
        const doneEv = winner.events.at(-1);
        assert.equal(doneEv.type, "done");
        assert.equal(doneEv.ok, true);
        assert.equal(doneEv.pullSelfTest.ok, true);
        assert.equal(spawnCalls, 1, "移除 dryRunStart 后必须走真实启动路径且并发提交仅执行一次");
        assert.equal(pidsCalls, pidsAfterRefresh, "正式提交不重复执行 checkNodePidsLimit（复用 start.sh 检查）");
        assert.equal(doneEv.cleanupWarnings.length, 2, "应归集 inspect 与拉镜自检两处脱敏清理告警");
        assert.ok(
            doneEv.cleanupWarnings.every((w) => !w.error.includes("secret123")),
            "清理告警不得泄露敏感凭据",
        );

        // 外部切回内置：已初始化且有内置备份 + PVC 时，自动预览纯计算放行差异确认，不新增 Pod
        liveInitialized = true;
        liveDeployMode = "external-local";
        await reqJson("GET", "/api/status?refresh=1");
        const beforeBackupPreviewInspect = inspectCalls;
        const beforeBackupPreviewProbe = mongoProbeCalls;
        const backupPreview = await reqJson("POST", "/api/check-apply", {
            deployMode: "local",
        });
        assert.equal(backupPreview.status, 200);
        assert.equal(backupPreview.data.requiresManualMigrationConfirm, true);
        assert.equal(backupPreview.data.guard.code, "MIGRATION_CONFIRM_REQUIRED");
        assert.equal(inspectCalls, beforeBackupPreviewInspect, "外部切内置预览不增 inspect");
        assert.equal(mongoProbeCalls, beforeBackupPreviewProbe, "外部切内置预览不增探测 Pod");
    } finally {
        await new Promise((r) => server.close(r));
    }
});
