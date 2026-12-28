import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import test from "node:test";
import { fileURLToPath } from "node:url";
import {
    BACKUP_ANNOTATION_KEYS,
    PROBE_JSON_MARKER,
    buildBuiltinGiteaProbeScript,
    buildMongoProbeScript,
    checkK3sRegistryMirror,
    computePortDiff,
    evaluateBuiltinSwitchbackReadiness,
    evaluateRerunGuard,
    normalizeIpv4CidrList,
    parseBuiltinGiteaProbeOutput,
    parseDeployEnvResolveOutput,
    parseMongoProbeOutput,
    renderDeployEnv,
    sanitizeCleanupWarnings,
    sanitizeDiagnosticText,
    testExternalGitea,
    validateSetupInput,
} from "./wizard-core.mjs";
import {
    checkIpv6LoopbackConflict,
    createK8sAdapter,
    createWizardServer,
    probeFormalWebOnce,
    readExpectedHostVersion,
    runSetupWizardCli,
    verifyFormalWebReady,
} from "./server.mjs";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");

function parseRenderedKv(text) {
    const out = {};
    for (const rawLine of String(text ?? "").split(/\r?\n/)) {
        const line = rawLine.trim();
        if (!line || line.startsWith("#")) continue;
        const eq = line.indexOf("=");
        assert.ok(eq > 0, `无效配置行: ${line}`);
        out[line.slice(0, eq).trim()] = line.slice(eq + 1).trim();
    }
    return out;
}

function resolveEnvViaShell(env) {
    const stdout = execFileSync("sh", ["server/deploy/deploy-env.sh", "--resolve"], {
        cwd: REPO_ROOT,
        env: { PATH: process.env.PATH, HOME: process.env.HOME, ...env },
        encoding: "utf8",
    });
    return parseDeployEnvResolveOutput(stdout);
}

function makeMockStartChild({
    code = 0,
    delayMs = 5,
    lines = ["mock start ok"],
    failBeforeWrite = false,
    failAfterWrite = false,
    onPrepare = null,
    onProceedHandoff = null,
} = {}) {
    const child = new EventEmitter();
    child.stdout = new PassThrough();
    child.stderr = new PassThrough();
    const signalOutFromChild = new PassThrough();
    const signalInToChild = new PassThrough();
    child.stdio = [null, child.stdout, child.stderr, signalOutFromChild, signalInToChild];
    child.exitCode = null;
    child.signalCode = null;
    child.kill = (sig = "SIGTERM") => {
        if (child.exitCode !== null || child.signalCode !== null) return;
        child.signalCode = sig;
        child.stdout.end();
        child.stderr.end();
        signalOutFromChild.end();
        child.emit("close", null, sig);
    };

    const finish = (rc) => {
        if (child.exitCode !== null || child.signalCode !== null) return;
        child.exitCode = rc;
        for (const l of lines) child.stdout.write(`${l}\n`);
        child.stdout.end();
        child.stderr.end();
        signalOutFromChild.end();
        child.emit("close", rc, null);
    };

    let stage = 0;
    let buf = "";
    signalInToChild.on("data", (chunk) => {
        buf += chunk.toString("utf8");
        const parts = buf.split("\n");
        buf = parts.pop() ?? "";
        for (const raw of parts) {
            const cmd = raw.trim();
            if (!cmd) continue;
            if (cmd === "ABORT") {
                finish(1);
                return;
            }
            if (stage === 1 && (cmd === "PROCEED_WRITE" || cmd.startsWith("PROCEED_WRITE "))) {
                if (cmd.startsWith("PROCEED_WRITE ")) {
                    try {
                        child.proceedWritePayload = JSON.parse(cmd.slice("PROCEED_WRITE ".length).trim());
                    } catch {
                        child.proceedWritePayload = null;
                    }
                }
                if (failAfterWrite) {
                    setTimeout(() => finish(1), delayMs);
                    return;
                }
                stage = 2;
                setTimeout(() => {
                    if (child.exitCode !== null || child.signalCode !== null) return;
                    signalOutFromChild.write("READY_FOR_HANDOFF\n");
                }, delayMs);
            } else if (stage === 2 && cmd === "PROCEED_HANDOFF") {
                stage = 3;
                Promise.resolve(onProceedHandoff ? onProceedHandoff() : null)
                    .then(() => setTimeout(() => finish(code), delayMs))
                    .catch(() => setTimeout(() => finish(1), delayMs));
            }
        }
    });
    signalInToChild.on("end", () => {
        if (stage < 3) finish(1);
    });

    Promise.resolve(onPrepare ? onPrepare() : null).then(() => {
        setTimeout(() => {
            if (child.exitCode !== null || child.signalCode !== null) return;
            if (failBeforeWrite) {
                child.stderr.write("mock docker build failed\n");
                finish(1);
                return;
            }
            stage = 1;
            signalOutFromChild.write("READY_FOR_WRITE\n");
        }, delayMs);
    });

    return child;
}

async function allocateFreeIpv4Port() {
    const srv = net.createServer();
    await new Promise((r) => srv.listen(0, "127.0.0.1", r));
    const port = srv.address().port;
    await new Promise((r) => srv.close(r));
    return port;
}

function rawLoopbackRequest({ port, method = "GET", reqPath = "/", headers = {}, body = null }) {
    return new Promise((resolve, reject) => {
        const req = http.request(
            { host: "127.0.0.1", family: 4, port, method, path: reqPath, headers },
            (res) => {
                const chunks = [];
                res.on("data", (c) => chunks.push(c));
                res.on("end", () =>
                    resolve({
                        status: res.statusCode,
                        headers: res.headers,
                        body: Buffer.concat(chunks).toString("utf8"),
                    }),
                );
            },
        );
        req.on("error", reject);
        if (body !== null) req.end(body);
        else req.end();
    });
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
    const parsedEnv = parseRenderedKv(envText);
    assert.equal(parsedEnv.DEPLOY_MODE, "external-local");
    assert.equal(parsedEnv.MONGO_EGRESS_CIDRS, "10.0.0.10/32");
    assert.equal(parsedEnv.GITEA_EGRESS_CIDRS, "10.0.0.20/32");

    // 重跑向导保存其他参数时，必须无损保留已有的 PUBLIC_ORIGIN / REAL_IP_HEADER / LOCAL_ENTRY_CIDR，且不保留未知字段。
    const preservedText = renderDeployEnv(localCfg, {
        PUBLIC_ORIGIN: "https://skynet.example.com:8443",
        REAL_IP_HEADER: "CF-Connecting-IP",
        LOCAL_ENTRY_CIDR: "10.42.0.1/32",
        UNRELATED_SECRET: "should-not-persist",
        BUILD_PROXY: "http://proxy:8080",
    });
    const parsedPreserved = parseRenderedKv(preservedText);
    assert.equal(parsedPreserved.DEPLOY_MODE, "local");
    assert.equal(parsedPreserved.PUBLIC_ORIGIN, "https://skynet.example.com:8443");
    assert.equal(parsedPreserved.REAL_IP_HEADER, "CF-Connecting-IP");
    assert.equal(parsedPreserved.LOCAL_ENTRY_CIDR, "10.42.0.1/32");
    assert.equal(parsedPreserved.UNRELATED_SECRET, undefined);
    assert.equal(parsedPreserved.BUILD_PROXY, undefined);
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

test("Wizard HTTP Server 强校验精确 127.0.0.1 Host/Origin、GET/POST 启动令牌、拒绝代理转发头且首页不嵌令牌", async () => {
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
    const { server, token } = createWizardServer({
        adapter: fakeAdapter,
        probePort: async () => ({ free: true }),
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const port = server.address().port;
    try {
        // 1. 精确 127.0.0.1:<port> 打开首页返回 200，且首页绝不内嵌令牌
        const htmlRes = await rawLoopbackRequest({
            port,
            reqPath: "/",
            headers: { Host: `127.0.0.1:${port}` },
        });
        assert.equal(htmlRes.status, 200);
        assert.equal(htmlRes.headers["cache-control"], "no-store");
        assert.equal(htmlRes.headers["referrer-policy"], "no-referrer");
        assert.ok(!htmlRes.body.includes(token), "首页 HTML 绝不得内嵌启动令牌");

        // 2. 使用 localhost:<port> 或伪造端口访问首页返回 403 启动指引（不含令牌）
        const localhostRoot = await rawLoopbackRequest({
            port,
            reqPath: "/",
            headers: { Host: `localhost:${port}` },
        });
        assert.equal(localhostRoot.status, 403);
        assert.ok(!localhostRoot.body.includes(token));

        // 3. 携带任意代理转发头访问首页或 API 一律 403（反代误指向向导无法读状态或提交）
        for (const proxyHeader of [
            { "X-Forwarded-For": "203.0.113.1" },
            { "X-Forwarded-Proto": "https" },
            { "X-Forwarded-Host": "skynet.example.com" },
            { Forwarded: "for=203.0.113.1;proto=https" },
            { "CF-Connecting-IP": "203.0.113.1" },
        ]) {
            const pRoot = await rawLoopbackRequest({
                port,
                reqPath: "/",
                headers: { Host: `127.0.0.1:${port}`, ...proxyHeader },
            });
            assert.equal(pRoot.status, 403);
            const pApi = await rawLoopbackRequest({
                port,
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${port}`, "X-Setup-Token": token, ...proxyHeader },
            });
            assert.equal(pApi.status, 403);
        }

        // 4. GET /api/status 缺失令牌、错误令牌或 Host 为 localhost 均返回 403
        const noTokStatus = await rawLoopbackRequest({
            port,
            reqPath: "/api/status",
            headers: { Host: `127.0.0.1:${port}` },
        });
        assert.equal(noTokStatus.status, 403);

        const wrongTokStatus = await rawLoopbackRequest({
            port,
            reqPath: "/api/status",
            headers: { Host: `127.0.0.1:${port}`, "X-Setup-Token": "0".repeat(token.length) },
        });
        assert.equal(wrongTokStatus.status, 403);

        const localhostApi = await rawLoopbackRequest({
            port,
            reqPath: "/api/status",
            headers: { Host: `localhost:${port}`, "X-Setup-Token": token },
        });
        assert.equal(localhostApi.status, 403);

        // 5. POST 缺失令牌、非精确 Origin 或 cross-site 均 403
        const noCsrf = await rawLoopbackRequest({
            port,
            method: "POST",
            reqPath: "/api/check-apply",
            headers: { Host: `127.0.0.1:${port}`, "Content-Type": "application/json" },
            body: JSON.stringify({ deployMode: "local" }),
        });
        assert.equal(noCsrf.status, 403);

        const badOrigin = await rawLoopbackRequest({
            port,
            method: "POST",
            reqPath: "/api/check-apply",
            headers: {
                Host: `127.0.0.1:${port}`,
                Origin: `http://localhost:${port}`,
                "X-Setup-Token": token,
                "Content-Type": "application/json",
            },
            body: JSON.stringify({ deployMode: "local" }),
        });
        assert.equal(badOrigin.status, 403);

        const crossSite = await rawLoopbackRequest({
            port,
            method: "POST",
            reqPath: "/api/check-apply",
            headers: {
                Host: `127.0.0.1:${port}`,
                "Sec-Fetch-Site": "cross-site",
                "X-Setup-Token": token,
                "Content-Type": "application/json",
            },
            body: JSON.stringify({ deployMode: "local" }),
        });
        assert.equal(crossSite.status, 403);

        // 6. 已移除旧接口 /api/test-local-pull 与 /api/shutdown 返回 404
        for (const removed of ["/api/test-local-pull", "/api/shutdown"]) {
            const rmRes = await rawLoopbackRequest({
                port,
                method: "POST",
                reqPath: removed,
                headers: {
                    Host: `127.0.0.1:${port}`,
                    Origin: `http://127.0.0.1:${port}`,
                    "X-Setup-Token": token,
                    "Content-Type": "application/json",
                },
                body: "{}",
            });
            assert.equal(rmRes.status, 404, `${removed} 必须已移除`);
        }

        // 7. 精确 127.0.0.1:<port> + 正确令牌 + 正确 Origin 放行（先完成首屏状态检查再纯计算预览）
        const okStatus = await rawLoopbackRequest({
            port,
            method: "GET",
            reqPath: "/api/status",
            headers: {
                Host: `127.0.0.1:${port}`,
                "X-Setup-Token": token,
            },
        });
        assert.equal(okStatus.status, 200);
        const okCheck = await rawLoopbackRequest({
            port,
            method: "POST",
            reqPath: "/api/check-apply",
            headers: {
                Host: `127.0.0.1:${port}`,
                Origin: `http://127.0.0.1:${port}`,
                "X-Setup-Token": token,
                "Content-Type": "application/json",
            },
            body: JSON.stringify({ deployMode: "local" }),
        });
        assert.equal(okCheck.status, 200);
        const body = JSON.parse(okCheck.body);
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

    // 旧库连不上 + 镜像仓地址变化 → 优先给出确定性阻断 GITEA_IDENTITY_LOCKED（避免无用探测）
    const regBlocked = evaluateRerunGuard({
        existing: failedExisting,
        target: extTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: false, hasSuperAdmin: false },
        confirmManualMigration: false,
    });
    assert.equal(regBlocked.allowed, false);
    assert.equal(regBlocked.code, "GITEA_IDENTITY_LOCKED");

    // 旧库连不上 + 镜像仓不变但目标是空库 → 必须拦截 TARGET_MONGO_UNINITIALIZED（绝不当首次安装放行）
    const sameRegTarget = {
        ...extTarget,
        gitea: {
            ...extTarget.gitea,
            registryHost: "gitea.skynet-agent-core.svc:3000",
        },
    };
    const emptyBlocked = evaluateRerunGuard({
        existing: failedExisting,
        target: sameRegTarget,
        coreNs: "skynet-agent-core",
        mongoProbe: { ok: true, hasBootstrap: false, hasSuperAdmin: false },
        confirmManualMigration: false,
    });
    assert.equal(emptyBlocked.allowed, false);
    assert.equal(emptyBlocked.code, "TARGET_MONGO_UNINITIALIZED");

    // 旧库连不上 + 地址不变但未勾选确认 → 要求差异确认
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
    const secretObjs = {
        "skynet-mongo-config": {
            exists: true,
            uid: "uid-m-sec",
            resourceVersion: "11",
            labels: { "skynet.io/project": "skynet-test", "custom.io/keep": "yes" },
            annotations: { "custom.io/note": "preserve-me" },
            data: {
                host: "mongodb.skynet-test-core.svc",
                port: "27017",
                username: "root",
                password: "builtin-mongo-random-pass",
                authdb: "admin",
                name: "skynet_agent",
            },
        },
        "skynet-gitea-admin": {
            exists: true,
            uid: "uid-g-sec",
            resourceVersion: "12",
            labels: { "skynet.io/project": "skynet-test" },
            annotations: {},
            data: {
                url: "http://gitea.skynet-test-core.svc:3000",
                org: "skynet-apps",
                registry_host: "gitea.skynet-test-core.svc:3000",
                insecure: "1",
                username: "skynet-admin",
                password: "builtin-gitea-random-pass",
            },
        },
    };
    let nextRv = 20;
    let hasBuiltinVolumes = true;
    let curDeployMode = "local";
    let lastProceedPayload = null;
    const makeBuiltinState = () => ({
        activeMongoMeta: secretObjs["skynet-mongo-config"]
            ? { ...secretObjs["skynet-mongo-config"] }
            : { exists: false, uid: "", resourceVersion: "", labels: {}, annotations: {} },
        activeGiteaMeta: secretObjs["skynet-gitea-admin"]
            ? { ...secretObjs["skynet-gitea-admin"] }
            : { exists: false, uid: "", resourceVersion: "", labels: {}, annotations: {} },
        mongoBackupMeta: secretObjs["skynet-mongo-config-builtin-backup"]
            ? { ...secretObjs["skynet-mongo-config-builtin-backup"] }
            : { exists: false, uid: "", resourceVersion: "", labels: {}, annotations: {} },
        giteaBackupMeta: secretObjs["skynet-gitea-admin-builtin-backup"]
            ? { ...secretObjs["skynet-gitea-admin-builtin-backup"] }
            : { exists: false, uid: "", resourceVersion: "", labels: {}, annotations: {} },
        mongoBackupData: secretObjs["skynet-mongo-config-builtin-backup"]?.data
            ? { ...secretObjs["skynet-mongo-config-builtin-backup"].data }
            : null,
        giteaBackupData: secretObjs["skynet-gitea-admin-builtin-backup"]?.data
            ? { ...secretObjs["skynet-gitea-admin-builtin-backup"].data }
            : null,
        mongoPvc: hasBuiltinVolumes
            ? { exists: true, name: "mongo-data-mongodb-0", uid: "uid-pvc-mongo-1", resourceVersion: "5", phase: "Bound", volumeName: "pv-m1" }
            : { exists: false, name: "mongo-data-mongodb-0", uid: "", resourceVersion: "", phase: "", volumeName: "" },
        giteaPvc: hasBuiltinVolumes
            ? { exists: true, name: "gitea-data-gitea-0", uid: "uid-pvc-gitea-1", resourceVersion: "6", phase: "Bound", volumeName: "pv-g1" }
            : { exists: false, name: "gitea-data-gitea-0", uid: "", resourceVersion: "", phase: "", volumeName: "" },
        anyMongoPvc: hasBuiltinVolumes,
        anyGiteaPvc: hasBuiltinVolumes,
        mongoSts: hasBuiltinVolumes ? { exists: true, uid: "uid-sts-m", replicas: 1, readyReplicas: 1, pvcTemplateName: "mongo-data" } : { exists: false, replicas: 0, readyReplicas: 0 },
        giteaSts: hasBuiltinVolumes ? { exists: true, uid: "uid-sts-g", replicas: 1, readyReplicas: 1, pvcTemplateName: "gitea-data" } : { exists: false, replicas: 0, readyReplicas: 0 },
        mongoPod: hasBuiltinVolumes ? { exists: true, name: "mongodb-0", uid: "uid-pod-m0", phase: "Running", ready: true, mountedPvcName: "mongo-data-mongodb-0" } : { exists: false, ready: false },
        giteaPod: hasBuiltinVolumes ? { exists: true, name: "gitea-0", uid: "uid-pod-g0", phase: "Running", ready: true, mountedPvcName: "gitea-data-gitea-0" } : { exists: false, ready: false },
        mongoSvc: hasBuiltinVolumes ? { exists: true, uid: "uid-svc-m", endpointPodUids: ["uid-pod-m0"] } : { exists: false, endpointPodUids: [] },
        giteaSvc: hasBuiltinVolumes ? { exists: true, uid: "uid-svc-g", endpointPodUids: ["uid-pod-g0"] } : { exists: false, endpointPodUids: [] },
    });
    const fakeAdapter = {
        envFilePath: "/tmp/skynet-setup-switch-test.env",
        rawEnvFile: "/tmp/skynet-setup-switch-test.env",
        resolveProject: async () => ({
            project: "skynet-test",
            coreNs: "skynet-test-core",
            appsNs: "skynet-test-apps",
            kubeContext: "ctx-1",
            clusterUid: "uid-c1",
            coreNsExists: true,
            coreNsUid: "uid-ns-core",
            appsNsExists: true,
            appsNsUid: "uid-ns-apps",
            policiesState: "present",
        }),
        checkNodePidsLimit: async () => ({
            ok: true,
            nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }],
        }),
        ensureCoreNamespace: async () => {},
        readSecretFull: async (_ns, name) =>
            secretObjs[name]
                ? {
                      ...secretObjs[name],
                      data: { ...secretObjs[name].data },
                      labels: { ...secretObjs[name].labels },
                      annotations: { ...secretObjs[name].annotations },
                  }
                : null,
        readSecret: async (_ns, name) => (secretObjs[name]?.data ? { ...secretObjs[name].data } : null),
        writeSecretConditional: async ({
            name,
            project,
            stringData,
            expectedMeta,
            annotations,
            stripBackupAnnotations,
        }) => {
            const cur = secretObjs[name];
            if (expectedMeta?.exists) {
                assert.ok(cur, `期望更新已有 Secret ${name}`);
                assert.equal(cur.uid, expectedMeta.uid, `${name} UID 前提不匹配`);
                assert.equal(cur.resourceVersion, expectedMeta.resourceVersion, `${name} RV 前提不匹配`);
            } else {
                assert.equal(cur, undefined, `期望创建不存在的 Secret ${name}`);
            }
            const nextAnn = { ...(expectedMeta?.annotations || {}) };
            if (stripBackupAnnotations) {
                for (const k of Object.keys(nextAnn)) {
                    if (k.startsWith("skynet.io/backup-")) delete nextAnn[k];
                }
            }
            if (annotations) Object.assign(nextAnn, annotations);
            const rv = String(++nextRv);
            secretObjs[name] = {
                exists: true,
                uid: cur?.uid || `uid-${name}-${rv}`,
                resourceVersion: rv,
                labels: { ...(expectedMeta?.labels || {}), "skynet.io/project": project },
                annotations: nextAnn,
                data: { ...stringData },
            };
            return { uid: secretObjs[name].uid, resourceVersion: rv, annotations: nextAnn };
        },
        deleteSecret: async (_ns, name) => {
            delete secretObjs[name];
        },
        hasBuiltinMongoPvc: async () => hasBuiltinVolumes,
        probeMongo: async () => ({
            ok: true,
            hasBootstrap: false,
            hasSuperAdmin: false,
            accountCount: 0,
            hasAccounts: false,
            businessAppCount: 0,
            hasBusinessApps: false,
            cleanupWarnings: [],
        }),
        probeBuiltinGitea: async () => ({
            ok: true,
            basicChecked: true,
            orgExists: false,
            orgPrivate: true,
            hasRepos: false,
            ociOk: true,
            message: "ok",
        }),
        inspectExisting: async () => ({
            hasAnyConfig: true,
            k8sReadFailed: false,
            mixedState: false,
            deployMode: curDeployMode,
            appCenterMode: curDeployMode,
            gatewayPort: 18787,
            webClientPort: 18788,
            giteaRegistryEntryPort: 18790,
            initialized: false,
            hasSuperAdmin: false,
            accountCount: 0,
            hasAccounts: false,
            inspectFailed: false,
            hasBusinessApps: false,
            businessAppCount: 0,
            hasBuiltinMongoPvc: hasBuiltinVolumes,
            hasBuiltinGiteaPvc: hasBuiltinVolumes,
            builtinBackupAvailable: Boolean(secretObjs["skynet-mongo-config-builtin-backup"]),
            builtinGiteaBackupAvailable: Boolean(secretObjs["skynet-gitea-admin-builtin-backup"]),
            builtinState: makeBuiltinState(),
            mongo: secretObjs["skynet-mongo-config"]?.data ? { ...secretObjs["skynet-mongo-config"].data } : null,
            gitea: secretObjs["skynet-gitea-admin"]?.data
                ? {
                      url: secretObjs["skynet-gitea-admin"].data.url,
                      org: secretObjs["skynet-gitea-admin"].data.org,
                      registryHost: secretObjs["skynet-gitea-admin"].data.registry_host,
                      username: secretObjs["skynet-gitea-admin"].data.username,
                      passwordConfigured: Boolean(secretObjs["skynet-gitea-admin"].data.password),
                      tokenConfigured: Boolean(secretObjs["skynet-gitea-admin"].data.token),
                      egressCidrs: (secretObjs["skynet-gitea-admin"].data.egress_cidrs || "").split(",").filter(Boolean),
                  }
                : null,
        }),
        writeDeployEnv: (t) => {
            curDeployMode = t.deployMode;
            return "/tmp/skynet-setup-switch-test.env";
        },
        readK3sMirrorConfig: async () => ({ configured: true }),
        spawnStartScript: () => {
            const c = makeMockStartChild({ code: 0 });
            const origWrite = c.stdio[4].write.bind(c.stdio[4]);
            c.stdio[4].write = (chunk, ...rest) => {
                const s = String(chunk || "");
                if (s.startsWith("PROCEED_WRITE ")) {
                    try {
                        lastProceedPayload = JSON.parse(s.slice("PROCEED_WRITE ".length).trim());
                    } catch {}
                }
                return origWrite(chunk, ...rest);
            };
            return c;
        },
    };

    const runOneSwitch = async (payload, { builtinVerify = false } = {}) => {
        const { server, token } = createWizardServer({
            adapter: fakeAdapter,
            testGitea: async () => ({ ok: true, message: "ok" }),
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({
                ok: true,
                hostVersion: { version: "0.21.3", build: "test" },
                authStatus: "setup_required",
                ipv6: { conflict: false, checked: true },
            }),
        });
        await new Promise((r) => server.listen(0, "127.0.0.1", r));
        const port = server.address().port;
        const postJson = async (p, data) => {
            const res = await fetch(`http://127.0.0.1:${port}${p}`, {
                method: "POST",
                headers: {
                    "Content-Type": "application/json",
                    "X-Setup-Token": token,
                },
                body: JSON.stringify(data),
            });
            return { status: res.status, data: await res.json() };
        };
        try {
            const stRes = await fetch(`http://127.0.0.1:${port}/api/status`, {
                headers: { "X-Setup-Token": token },
            });
            assert.equal(stRes.status, 200);
            if (payload.deployMode === "external-local") {
                assert.equal((await postJson("/api/test-mongo", { mongo: payload.mongo })).data.ok, true);
                assert.equal((await postJson("/api/test-gitea", { gitea: payload.gitea })).data.ok, true);
            } else if (builtinVerify) {
                assert.equal((await postJson("/api/test-mongo", { targetKind: "builtin" })).data.ok, true);
                assert.equal((await postJson("/api/test-gitea", { targetKind: "builtin" })).data.ok, true);
            }
            const reqPayload = { confirmManualMigration: true, ...payload };
            const preview = await postJson("/api/check-apply", reqPayload);
            assert.equal(preview.status, 200);
            assert.equal(preview.data.guard.allowed, true, preview.data.guard.error);
            const res = await fetch(`http://127.0.0.1:${port}/api/apply`, {
                method: "POST",
                headers: {
                    "Content-Type": "application/json",
                    "X-Setup-Token": token,
                },
                body: JSON.stringify({ ...reqPayload, reviewToken: preview.data.reviewToken }),
            });
            assert.equal(res.status, 200);
            const lines = (await res.text()).trim().split("\n").map((l) => JSON.parse(l));
            assert.equal(lines.at(-1)?.ok, true, lines.at(-1)?.error);
        } finally {
            try {
                await new Promise((r) => server.close(r));
            } catch {}
        }
    };
    // 1. local → external-local：带原卷 UID 注解备份并核实双凭据，按版本前提替换活动 Secret 且保留无关注解
    await runOneSwitch({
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
            token: "ext-stale-token",
            egressCidrs: "10.0.0.20",
        },
    });
    assert.equal(secretObjs["skynet-mongo-config"].data.host, "10.0.0.10");
    assert.equal(secretObjs["skynet-mongo-config"].annotations["custom.io/note"], "preserve-me");
    assert.equal(secretObjs["skynet-mongo-config"].annotations[BACKUP_ANNOTATION_KEYS.pvcUid], undefined);
    assert.equal(secretObjs["skynet-mongo-config-builtin-backup"].data.password, "builtin-mongo-random-pass");
    assert.equal(secretObjs["skynet-mongo-config-builtin-backup"].annotations[BACKUP_ANNOTATION_KEYS.pvcUid], "uid-pvc-mongo-1");
    assert.equal(secretObjs["skynet-gitea-admin-builtin-backup"].data.password, "builtin-gitea-random-pass");
    assert.equal(secretObjs["skynet-gitea-admin-builtin-backup"].annotations[BACKUP_ANNOTATION_KEYS.pvcUid], "uid-pvc-gitea-1");
    assert.equal(lastProceedPayload?.cleanupBuiltin, true);

    // 1b. external-local → external-local 普通重配绝不覆盖原内置备份，且 cleanupBuiltin=false
    lastProceedPayload = null;
    await runOneSwitch({
        deployMode: "external-local",
        mongo: {
            host: "10.0.0.11",
            port: 27017,
            authdb: "admin",
            name: "skynet_agent",
            username: "extroot",
            password: "ext-mongo-password-2",
            egressCidrs: "10.0.0.11",
        },
        gitea: {
            url: "https://git.corp.example:3000",
            org: "skynet-apps",
            registryHost: "git.corp.example:3000",
            username: "extadmin",
            password: "ext-gitea-password-2",
            egressCidrs: "10.0.0.20",
        },
    });
    assert.equal(secretObjs["skynet-mongo-config-builtin-backup"].data.password, "builtin-mongo-random-pass");
    assert.equal(lastProceedPayload?.cleanupBuiltin, false, "外部模式普通重配绝不得清理管理员临时恢复的内置服务");

    // 2. external-local → local：双卷在线 + 双实测后精确恢复并清除过期外部 token 与 egress_cidrs
    await runOneSwitch({ deployMode: "local" }, { builtinVerify: true });
    assert.equal(secretObjs["skynet-mongo-config"].data.host, "mongodb.skynet-test-core.svc");
    assert.equal(secretObjs["skynet-mongo-config"].data.password, "builtin-mongo-random-pass");
    assert.equal(secretObjs["skynet-mongo-config"].data.egress_cidrs, undefined);
    assert.equal(secretObjs["skynet-mongo-config"].data.was_initialized, undefined);
    assert.equal(secretObjs["skynet-gitea-admin"].data.url, "http://gitea.skynet-test-core.svc:3000");
    assert.equal(secretObjs["skynet-gitea-admin"].data.password, "builtin-gitea-random-pass");
    assert.equal(secretObjs["skynet-gitea-admin"].data.token, undefined);
    assert.equal(secretObjs["skynet-gitea-admin"].data.egress_cidrs, undefined);

    // 3. 无内置卷与备份且源库证实未初始化/无账号/无应用的纯外部环境切 local：删除旧外部 Secret
    hasBuiltinVolumes = false;
    delete secretObjs["skynet-mongo-config-builtin-backup"];
    delete secretObjs["skynet-gitea-admin-builtin-backup"];
    secretObjs["skynet-mongo-config"].data = { host: "10.0.0.99", password: "ext" };
    secretObjs["skynet-gitea-admin"].data = { url: "https://ext.example", org: "skynet-apps", registry_host: "ext.example", password: "ext" };
    curDeployMode = "external-local";
    await runOneSwitch({ deployMode: "local" });
    assert.equal(secretObjs["skynet-mongo-config"], undefined);
    assert.equal(secretObjs["skynet-gitea-admin"], undefined);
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
                if (args.includes("--ignore-not-found")) {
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

        // 3. Secret 缺失但集群里已有内置 MongoDB PVC → 仍 fail-closed（按混杂状态拦截，绝不当新装放行）
        const pvcOnlyAdapter = createK8sAdapter({
            deployEnvFile: envFile,
            kctl: async (args) => {
                if (args.includes("pvc") && args.includes("-l") && args.includes("skynet.io/component=mongodb")) {
                    return { stdout: "persistentvolumeclaim/mongo-data-mongodb-0\n", stderr: "" };
                }
                if (args.includes("--ignore-not-found")) return { stdout: "", stderr: "" };
                throw new Error(`unexpected kctl: ${args.join(" ")}`);
            },
        });
        const pvcInspect = await pvcOnlyAdapter.inspectExisting({
            project: "skynet-test",
            coreNs: "skynet-test-core",
        });
        assert.equal(pvcInspect.hasAnyConfig, true);
        assert.equal(pvcInspect.k8sReadFailed, false);
        assert.equal(pvcInspect.mixedState, true);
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
        assert.equal(blockedPvcRegChange.code, "MIXED_CLUSTER_STATE");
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
        const saved = parseRenderedKv(fs.readFileSync(envPath, "utf8"));
        assert.equal(saved.GITEA_REGISTRY_ENTRY_PORT, "18791");
        assert.equal(saved.PUBLIC_ORIGIN, "https://skynet.example.com");
        assert.equal(saved.REAL_IP_HEADER, "CF-Connecting-IP");
        assert.equal(saved.LOCAL_ENTRY_CIDR, "10.42.0.1/32");
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("统一配置来源区分、三端口校验、external-local 保存镜像端口、重复键与原子写入失败保护", () => {
    // 1. external-local 必须保存并回读自定义 GITEA_REGISTRY_ENTRY_PORT（如 28790），写入绑定身份且过滤敏感与未知键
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
    const renderedExt = renderDeployEnv(
        ext28790,
        [
            { key: "REGISTRY", value: "registry.internal:5000" },
            { key: "PUBLIC_ORIGIN", value: "https://demo.example.com:8443" },
            { key: "REAL_IP_HEADER", value: "CF-Connecting-IP" },
            { key: "LOCAL_ENTRY_CIDR", value: "10.42.0.9/32" },
            { key: "OFFLINE", value: "1" },
            { key: "UNKNOWN_KEY", value: "drop-me" },
            { key: "BUILD_PROXY", value: "http://secret-proxy:8080" },
            { key: "API_TOKEN", value: "never-persist" },
            { key: "DB_PASSWORD", value: "never-persist" },
        ],
        {
            project: "demo-inst",
            coreNs: "demo-inst-core",
            appsNs: "demo-inst-apps",
            kubeContext: "skynet-k3s",
            clusterUid: "cluster-uid-123",
        },
    );
    const parsedExt = parseRenderedKv(renderedExt);
    assert.equal(parsedExt.DEPLOY_MODE, "external-local");
    assert.equal(parsedExt.GITEA_REGISTRY_ENTRY_PORT, "28790");
    assert.equal(parsedExt.APP_PROJECT, "demo-inst");
    assert.equal(parsedExt.CORE_NAMESPACE, "demo-inst-core");
    assert.equal(parsedExt.APPS_NAMESPACE, "demo-inst-apps");
    assert.equal(parsedExt.KUBE_CONTEXT, "skynet-k3s");
    assert.equal(parsedExt.DEPLOY_CLUSTER_UID, "cluster-uid-123");
    assert.equal(parsedExt.REGISTRY, "registry.internal:5000");
    assert.equal(parsedExt.PUBLIC_ORIGIN, "https://demo.example.com:8443");
    assert.equal(parsedExt.OFFLINE, "1");
    assert.equal(parsedExt.UNKNOWN_KEY, undefined);
    assert.equal(parsedExt.BUILD_PROXY, undefined);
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

    // 2. 经 deploy-env.sh --resolve 区分 env / file / default，显式环境变量固定项拒绝页面改写
    const resolveTmp = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-wizard-resolve-"));
    try {
        const cfgFile = path.join(resolveTmp, "cfg.env");
        fs.writeFileSync(
            cfgFile,
            "DEPLOY_MODE=external-local\nGATEWAY_PORT=29087\nGITEA_REGISTRY_ENTRY_PORT=29090\nAPP_PROJECT=team_a\n",
            "utf8",
        );
        const eff = resolveEnvViaShell({
            DEPLOY_ENV_FILE: cfgFile,
            WEB_CLIENT_PORT: "29088",
            DEPLOY_MODE: "local",
            SKIP_BUILD: "0",
        });
        assert.equal(eff.values.APP_PROJECT, "team-a");
        assert.equal(eff.values.WEB_CLIENT_PORT, "29088");
        assert.equal(eff.values.GATEWAY_PORT, "29087");
        assert.equal(eff.sources.WEB_CLIENT_PORT, "env");
        assert.equal(eff.sources.DEPLOY_MODE, "env");
        assert.equal(eff.sources.SKIP_BUILD, "env");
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
                    { lockedEnv: eff.lockedEnv, fixedWebPort: 29088 },
                ),
            /固定/,
        );
        assert.throws(
            () =>
                validateSetupInput(
                    {
                        deployMode: "local",
                        gatewayPort: 29087,
                        webClientPort: 29088,
                        giteaRegistryEntryPort: 29090,
                        skipBuild: true,
                    },
                    { lockedEnv: eff.lockedEnv, fixedWebPort: 29088 },
                ),
            /SKIP_BUILD=0.*固定/,
        );
        assert.throws(
            () =>
                validateSetupInput(
                    {
                        deployMode: "local",
                        gatewayPort: 29087,
                        webClientPort: 29088,
                        giteaRegistryEntryPort: 29090,
                        skipBuild: "yes",
                    },
                    { fixedWebPort: 29088 },
                ),
            /布尔值/,
        );

        // 3. 重复键、显式空端口、前导零端口均当场报错
        const dupFile = path.join(resolveTmp, "dup.env");
        fs.writeFileSync(dupFile, "GATEWAY_PORT=18787\nGATEWAY_PORT=18799\n", "utf8");
        assert.throws(
            () => resolveEnvViaShell({ DEPLOY_ENV_FILE: dupFile }),
            /重复键：GATEWAY_PORT/,
        );
        assert.throws(
            () => resolveEnvViaShell({ DEPLOY_ENV_FILE: path.join(resolveTmp, "none.env"), WEB_CLIENT_PORT: "" }),
            /WEB_CLIENT_PORT.*环境变量/,
        );
        const zeroFile = path.join(resolveTmp, "zero.env");
        fs.writeFileSync(zeroFile, "GATEWAY_PORT=018787\n", "utf8");
        assert.throws(
            () => resolveEnvViaShell({ DEPLOY_ENV_FILE: zeroFile }),
            /GATEWAY_PORT.*十进制端口/,
        );
    } finally {
        fs.rmSync(resolveTmp, { recursive: true, force: true });
    }

    // 4. 端口变更单列为 portDiff，且无旧入口不编造旧值
    const portDiff = computePortDiff(
        { localEntryExists: true, gatewayPort: 18787, webClientPort: 18788, giteaRegistryEntryPort: 18790 },
        { gatewayPort: 18787, webClientPort: 28788, giteaRegistryEntryPort: 28790 },
    );
    assert.equal(portDiff.length, 2);
    assert.equal(portDiff[0].field, "webClientPort");
    assert.equal(portDiff[1].field, "giteaRegistryEntryPort");
    assert.deepEqual(
        computePortDiff(
            { localEntryExists: false, gatewayPort: null, webClientPort: null, giteaRegistryEntryPort: null },
            { gatewayPort: 28787, webClientPort: 28788, giteaRegistryEntryPort: 28790 },
        ),
        [],
    );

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
            return makeMockStartChild({
                code: 0,
                onPrepare: () => {
                    if (!releaseStartScript) return null;
                    return new Promise((r) => {
                        releaseStartScript.resolveStarted();
                        releaseStartScript.finish = r;
                    });
                },
            });
        },
    };

    const { server, token } = createWizardServer({
        adapter: fakeAdapter,
        testGitea: async () => {
            giteaProbeCalls += 1;
            return { ok: true, message: "gitea ok" };
        },
        probePort: async () => ({ free: true }),
        waitPortFree: async () => ({ free: true }),
        verifyFormalWeb: async () => ({
            ok: true,
            hostVersion: { version: "0.21.3", build: "test" },
            authStatus: "setup_required",
            ipv6: { conflict: false, checked: true },
        }),
    });
    await new Promise((r) => server.listen(0, "127.0.0.1", r));
    const port = server.address().port;
    const reqJson = async (method, p, body) => {
        const res = await fetch(`http://127.0.0.1:${port}${p}`, {
            method,
            headers: {
                "Content-Type": "application/json",
                "X-Setup-Token": token,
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

        // 提交已占用并作废原 reviewToken，重用旧凭据必须返回 REVIEW_REQUIRED
        const reusedTokenApply = await reqJson("POST", "/api/apply", {
            deployMode: "local",
            reviewToken: prev1.data.reviewToken,
        });
        assert.equal(reusedTokenApply.status, 409);
        assert.equal(reusedTokenApply.data.code, "REVIEW_REQUIRED");

        // 集群现状（例如突然变为已初始化）在确认后漂移 → 写入前 READY_FOR_WRITE 阶段复核中止且不写持久配置
        const prev3 = await reqJson("POST", "/api/check-apply", { deployMode: "local" });
        liveInitialized = true;
        const stateDrift = await reqJson("POST", "/api/apply", {
            deployMode: "local",
            reviewToken: prev3.data.reviewToken,
        });
        assert.equal(stateDrift.status, 200);
        assert.equal(stateDrift.events.at(-1)?.ok, false);
        assert.equal(stateDrift.events.at(-1)?.code, "PREVIEW_STALE");
        assert.equal(stateDrift.events.at(-1)?.wrotePersistent, false);
        liveInitialized = false;
        await reqJson("GET", "/api/status?refresh=1");
        const pidsAfterRefresh = pidsCalls;

        // 外部切回内置：未通过双卷与双备份核实前，自动预览纯计算直接阻断且不新增 Pod
        liveInitialized = true;
        liveDeployMode = "external-local";
        await reqJson("GET", "/api/status?refresh=1");
        const beforeBackupPreviewInspect = inspectCalls;
        const beforeBackupPreviewProbe = mongoProbeCalls;
        const backupPreview = await reqJson("POST", "/api/check-apply", {
            deployMode: "local",
        });
        assert.equal(backupPreview.status, 200);
        assert.equal(backupPreview.data.guard.allowed, false);
        assert.equal(backupPreview.data.guard.code, "BUILTIN_BACKUP_MISSING");
        assert.equal(inspectCalls, beforeBackupPreviewInspect, "外部切内置预览不增 inspect");
        assert.equal(mongoProbeCalls, beforeBackupPreviewProbe, "外部切内置预览不增探测 Pod");
        liveInitialized = false;
        liveDeployMode = "local";
        await reqJson("GET", "/api/status?refresh=1");
        const pidsBeforeFinalApply = pidsCalls;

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
        const spawnBeforeFinal = spawnCalls;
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
        assert.equal(spawnCalls - spawnBeforeFinal, 1, "移除 dryRunStart 后必须走真实启动路径且并发提交仅执行一次");
        assert.equal(pidsCalls, pidsBeforeFinalApply, "正式提交不重复执行 checkNodePidsLimit（复用 start.sh 检查）");
        assert.equal(doneEv.cleanupWarnings.length, 2, "应归集 inspect 与拉镜自检两处脱敏清理告警");
        assert.ok(
            doneEv.cleanupWarnings.every((w) => !w.error.includes("secret123")),
            "清理告警不得泄露敏感凭据",
        );
    } finally {
        try {
            await new Promise((r) => server.close(r));
        } catch {}
    }
});

test("任务5：真实同端口 IPv4 交接（向导释放监听、子进程绑定同端口、流式进度不中断、首次/已初始化终端引导与退出后管理口消失）", async () => {
    const expectedVersion = readExpectedHostVersion();
    assert.ok(expectedVersion, "应能读取 client/apps/host/package.json 版本号");

    for (const authStatus of ["setup_required", "open"]) {
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-handoff-e2e-"));
        const lockDir = path.join(tmpDir, "locks");
        const envFile = path.join(tmpDir, ".deploy.env");
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        let formalServer = null;
        const receivedHeaders = [];
        let exitedCode = null;
        let outText = "";
        let errText = "";
        let exitResolve;
        const exitPromise = new Promise((r) => {
            exitResolve = r;
        });

        try {
            let localEntryReady = false;
            const realEnvAdapter = createK8sAdapter({
                deployEnvFile: envFile,
                env: {
                    APP_PROJECT: "handoff-demo",
                    KUBE_CONTEXT: "ctx-handoff",
                    WEB_CLIENT_PORT: String(webPort),
                    GATEWAY_PORT: String(gwPort),
                    GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
                },
                inspectTarget: async () => ({
                    kubeContext: "ctx-handoff",
                    contextExplicit: true,
                    clusterName: "cluster-handoff",
                    clusterServer: "https://127.0.0.1:6443",
                    clusterUid: "uid-cluster-handoff",
                    coreNsExists: false,
                    coreNsUid: "",
                    appsNsExists: false,
                    appsNsUid: "",
                    policiesState: "absent",
                    localEntry: localEntryReady
                        ? {
                              exists: true,
                              uid: "uid-new-entry",
                              projectLabel: "handoff-demo",
                              replicas: 1,
                              readyReplicas: 1,
                              webPort,
                              gatewayPort: gwPort,
                              giteaPort,
                          }
                        : {
                              exists: false,
                              uid: "",
                              projectLabel: "",
                              replicas: 0,
                              readyReplicas: 0,
                              webPort: null,
                              gatewayPort: null,
                              giteaPort: null,
                          },
                }),
            });
            const adapter = {
                ...realEnvAdapter,
                checkNodePidsLimit: async () => ({
                    ok: true,
                    nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }],
                }),
                ensureCoreNamespace: async () => {},
                readSecret: async () => null,
                applySecret: async () => {},
                deleteSecret: async () => {},
                hasBuiltinMongoPvc: async () => false,
                inspectLocalEntry: async () =>
                    localEntryReady
                        ? {
                              exists: true,
                              uid: "uid-new-entry",
                              projectLabel: "handoff-demo",
                              replicas: 1,
                              readyReplicas: 1,
                              webPort,
                              gatewayPort: gwPort,
                              giteaPort,
                          }
                        : {
                              exists: false,
                              uid: "",
                              projectLabel: "",
                              replicas: 0,
                              readyReplicas: 0,
                              webPort: null,
                              gatewayPort: null,
                              giteaPort: null,
                          },
                scaleLocalEntry: async () => {},
                inspectExisting: async () => ({
                    hasAnyConfig: false,
                    k8sReadFailed: false,
                    deployMode: "local",
                    gatewayPort: gwPort,
                    webClientPort: webPort,
                    giteaRegistryEntryPort: giteaPort,
                    initialized: authStatus === "open",
                    inspectFailed: false,
                    hasBusinessApps: false,
                    businessAppCount: 0,
                    cleanupWarnings: [],
                    mongo: null,
                    gitea: null,
                }),
                readK3sMirrorConfig: async () => ({
                    configured: true,
                    registryHost: "gitea.handoff-demo-core.svc:3000",
                    entryPort: giteaPort,
                    snippet: "",
                }),
                spawnStartScript: () => {
                    // 使用真实子进程模拟 start.sh 双阶段握手，并在 PROCEED_HANDOFF 后绑定同一个 127.0.0.1:<webPort>
                    const childScript = `
const fs = require("node:fs");
const net = require("node:net");
const sock = new net.Socket({ fd: 4, readable: true, writable: false });
let buf = "";
let stage = 1;
fs.writeSync(3, "READY_FOR_WRITE\\n");
sock.on("data", (c) => {
    buf += c.toString("utf8");
    const lines = buf.split("\\n");
    buf = lines.pop();
    for (const raw of lines) {
        const line = raw.trim();
        if (stage === 1 && (line === "PROCEED_WRITE" || line.startsWith("PROCEED_WRITE "))) {
            stage = 2;
            process.stdout.write("core applied\\n");
            fs.writeSync(3, "READY_FOR_HANDOFF\\n");
        } else if (stage === 2 && line === "PROCEED_HANDOFF") {
            process.stdout.write("handoff accepted\\n");
            process.exit(0);
        } else if (line === "ABORT") {
            process.exit(1);
        }
    }
});
`;
                    const child = spawn(process.execPath, ["-e", childScript], {
                        stdio: ["ignore", "pipe", "pipe", "pipe", "pipe"],
                    });
                    // 当子进程收到 PROCEED_HANDOFF 退出后，立即在同一个 127.0.0.1:<webPort> 拉起真实模拟正式 Web 服务
                    child.on("close", (code) => {
                        if (code !== 0) return;
                        localEntryReady = true;
                        formalServer = http.createServer((req, res) => {
                            receivedHeaders.push({ url: req.url, headers: { ...req.headers } });
                            if (req.url === "/") {
                                res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
                                res.end("<!doctype html><html><body>Formal Web Ready</body></html>");
                                return;
                            }
                            if (req.url === "/host-version.json") {
                                res.writeHead(200, { "Content-Type": "application/json" });
                                res.end(JSON.stringify({ version: expectedVersion, build: "test-build-1" }));
                                return;
                            }
                            if (req.method === "POST" && req.url === "/auth/status") {
                                res.writeHead(200, { "Content-Type": "application/json" });
                                res.end(JSON.stringify({ ok: true, status: authStatus }));
                                return;
                            }
                            res.writeHead(404);
                            res.end("not found");
                        });
                        formalServer.listen(webPort, "127.0.0.1");
                    });
                    return child;
                },
            };

            const cli = await runSetupWizardCli({
                adapter,
                lockDir,
                env: {
                    APP_PROJECT: "handoff-demo",
                    KUBE_CONTEXT: "ctx-handoff",
                    WEB_CLIENT_PORT: String(webPort),
                    GATEWAY_PORT: String(gwPort),
                    GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
                },
                stdout: { write: (s) => { outText += s; } },
                stderr: { write: (s) => { errText += s; } },
                exit: (code) => {
                    exitedCode = code;
                    exitResolve(code);
                },
            });
            assert.equal(cli.actualPort, webPort);
            const expectedLink = `http://127.0.0.1:${webPort}/#${cli.wizard.token}`;
            assert.ok(outText.includes(expectedLink), "终端必须打印精确 127.0.0.1 片段启动链接");
            assert.ok(!outText.includes(`http://localhost:${webPort}/#`), "绝不得打印带令牌的 localhost 链接");

            // 1. 完成首屏加载 + 自动预览
            const st = await rawLoopbackRequest({
                port: webPort,
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${webPort}`, "X-Setup-Token": cli.wizard.token },
            });
            assert.equal(st.status, 200);
            const prev = await rawLoopbackRequest({
                port: webPort,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: {
                    Host: `127.0.0.1:${webPort}`,
                    Origin: `http://127.0.0.1:${webPort}`,
                    "X-Setup-Token": cli.wizard.token,
                    "Content-Type": "application/json",
                },
                body: JSON.stringify({
                    deployMode: "local",
                    webClientPort: webPort,
                    gatewayPort: gwPort,
                    giteaRegistryEntryPort: giteaPort,
                    skipBuild: true,
                }),
            });
            assert.equal(prev.status, 200);
            const prevData = JSON.parse(prev.body);

            // 2. 发起 /api/apply，验证构建准备期仍监听、同端口交接期间原流式响应持续收到所有阶段事件直到 done
            const applyRes = await rawLoopbackRequest({
                port: webPort,
                method: "POST",
                reqPath: "/api/apply",
                headers: {
                    Host: `127.0.0.1:${webPort}`,
                    Origin: `http://127.0.0.1:${webPort}`,
                    "X-Setup-Token": cli.wizard.token,
                    "Content-Type": "application/json",
                },
                body: JSON.stringify({
                    deployMode: "local",
                    webClientPort: webPort,
                    gatewayPort: gwPort,
                    giteaRegistryEntryPort: giteaPort,
                    skipBuild: true,
                    reviewToken: prevData.reviewToken,
                }),
            });
            assert.equal(applyRes.status, 200);
            const events = applyRes.body
                .trim()
                .split("\n")
                .map((l) => JSON.parse(l));
            const phases = events.filter((e) => e.type === "phase").map((e) => `${e.phase}:${e.status}`);
            assert.ok(phases.includes("prepare:done"));
            assert.ok(phases.includes("write:done"));
            assert.ok(phases.includes("deploy:done"));
            assert.ok(phases.includes("handoff:done"));
            assert.ok(phases.includes("verify:done"));

            const done = events.at(-1);
            assert.equal(done.type, "done");
            assert.equal(done.ok, true);
            assert.equal(done.webReady, true);
            assert.equal(done.autoRedirect, true);
            assert.equal(done.webUrl, `http://localhost:${webPort}/`);
            assert.equal(done.authStatus, authStatus);
            assert.equal(done.firstRun, authStatus === "setup_required");

            // 核实向正式服务发出的所有探针请求绝未携带向导令牌、Cookie 或 Authorization
            assert.ok(receivedHeaders.length >= 3);
            for (const rec of receivedHeaders) {
                assert.equal(rec.headers["x-setup-token"], undefined, "不得向正式服务发送安装凭据");
                assert.equal(rec.headers.cookie, undefined);
                assert.equal(rec.headers.authorization, undefined);
                assert.equal(rec.headers.host, `localhost:${webPort}`);
            }

            await exitPromise;
            assert.equal(exitedCode, 0);
            assert.equal(fs.existsSync(cli.lockInfo.lockPath), false, "向导退出后应释放项目锁");

            // 核实首次注册引导：仅 setup_required 时终端打印正确 context + coreNs 的 logs deploy/gateway 命令
            const expectedGuideCmd = "kubectl --context ctx-handoff -n handoff-demo-core logs deploy/gateway";
            if (authStatus === "setup_required") {
                assert.ok(outText.includes(expectedGuideCmd), `setup_required 必须输出取 key 命令，实际:\n${outText}`);
            } else {
                assert.ok(!outText.includes(expectedGuideCmd), `已初始化(open)不得重复输出首次注册指引`);
            }

            // 交接并退出后，同端口已由正式服务接管，向导管理接口不可用
            const afterStatus = await rawLoopbackRequest({
                port: webPort,
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${webPort}`, "X-Setup-Token": cli.wizard.token },
            });
            assert.equal(afterStatus.status, 404, "交接完成后向导管理接口必须不可用");
            assert.equal(errText, "");
        } finally {
            if (formalServer) await new Promise((r) => formalServer.close(r));
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    }

    // 额外核实：存在镜像转发缺失与清理告警时，终端必须打印告警明细与 registries.yaml 片段且不泄露口令
    {
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-handoff-warn-"));
        const lockDir = path.join(tmpDir, "locks");
        const envFile = path.join(tmpDir, ".deploy.env");
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        let outText = "";
        let exitResolve;
        const exitPromise = new Promise((r) => { exitResolve = r; });
        try {
            const base = createK8sAdapter({
                deployEnvFile: envFile,
                env: {
                    APP_PROJECT: "warn-demo",
                    KUBE_CONTEXT: "ctx-warn",
                    WEB_CLIENT_PORT: String(webPort),
                    GATEWAY_PORT: String(gwPort),
                    GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
                },
                inspectTarget: async () => ({
                    kubeContext: "ctx-warn",
                    contextExplicit: true,
                    clusterName: "cluster-warn",
                    clusterServer: "https://127.0.0.1:6443",
                    clusterUid: "uid-cluster-warn",
                    coreNsExists: false,
                    coreNsUid: "",
                    appsNsExists: false,
                    appsNsUid: "",
                    policiesState: "absent",
                    localEntry: { exists: false, uid: "", projectLabel: "", replicas: 0, readyReplicas: 0 },
                }),
            });
            const cli = await runSetupWizardCli({
                adapter: {
                    ...base,
                    checkNodePidsLimit: async () => ({ ok: true, nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }] }),
                    inspectLocalEntry: async () => ({
                        exists: true,
                        uid: "u1",
                        projectLabel: "warn-demo",
                        replicas: 1,
                        readyReplicas: 1,
                        webPort,
                        gatewayPort: gwPort,
                        giteaPort,
                    }),
                    inspectExisting: async () => ({
                        hasAnyConfig: false,
                        k8sReadFailed: false,
                        deployMode: "local",
                        gatewayPort: gwPort,
                        webClientPort: webPort,
                        giteaRegistryEntryPort: giteaPort,
                        initialized: false,
                        inspectFailed: false,
                        hasBusinessApps: false,
                        businessAppCount: 0,
                        cleanupWarnings: [
                            { kind: "pod", namespace: "warn-demo-core", name: "probe-leftover", error: "password=supersecret delete timeout" },
                        ],
                        mongo: null,
                        gitea: null,
                    }),
                    readK3sMirrorConfig: async () => ({
                        configured: false,
                        registryHost: "gitea.warn-demo-core.svc:3000",
                        entryPort: giteaPort,
                        snippet: 'mirrors:\n  "gitea.warn-demo-core.svc:3000":',
                    }),
                    spawnStartScript: () => makeMockStartChild({ code: 0 }),
                },
                lockDir,
                env: {
                    APP_PROJECT: "warn-demo",
                    KUBE_CONTEXT: "ctx-warn",
                    WEB_CLIENT_PORT: String(webPort),
                    GATEWAY_PORT: String(gwPort),
                    GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
                },
                probePort: async () => ({ free: true }),
                waitPortFree: async () => ({ free: true }),
                verifyFormalWeb: async () => ({
                    ok: true,
                    hostVersion: { version: expectedVersion, build: "b-warn" },
                    authStatus: "open",
                    ipv6: { conflict: false, checked: true },
                }),
                stdout: { write: (s) => { outText += s; } },
                stderr: { write: () => {} },
                exit: (code) => exitResolve(code),
            });
            await rawLoopbackRequest({
                port: webPort,
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${webPort}`, "X-Setup-Token": cli.wizard.token },
            });
            const prev = JSON.parse((await rawLoopbackRequest({
                port: webPort,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${webPort}`, Origin: `http://127.0.0.1:${webPort}`, "X-Setup-Token": cli.wizard.token, "Content-Type": "application/json" },
                body: JSON.stringify({ deployMode: "local", webClientPort: webPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort, skipBuild: true }),
            })).body);
            await rawLoopbackRequest({
                port: webPort,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${webPort}`, Origin: `http://127.0.0.1:${webPort}`, "X-Setup-Token": cli.wizard.token, "Content-Type": "application/json" },
                body: JSON.stringify({ deployMode: "local", webClientPort: webPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort, skipBuild: true, reviewToken: prev.reviewToken }),
            });
            assert.equal(await exitPromise, 0);
            assert.ok(outText.includes("临时资源清理告警明细"), "终端必须打印清理告警明细");
            assert.ok(outText.includes("[pod] warn-demo-core/probe-leftover"), "终端必须列出具体残留资源名");
            assert.ok(outText.includes('gitea.warn-demo-core.svc:3000'), "终端必须打印缺失的镜像转发配置片段");
            assert.ok(!outText.includes("supersecret"), "终端告警明细不得泄露明文密码");
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    }
});

test("任务5：正式就绪验证严格拦截 302/500/非法 authStatus/过期 Web 镜像，并检测 IPv6 [::1] 冲突", async () => {
    const expectedVersion = readExpectedHostVersion();
    let mode = "redirect";
    const srv = http.createServer((req, res) => {
        if (mode === "redirect" && req.url === "/") {
            res.writeHead(302, { Location: "http://evil.example/" });
            res.end();
            return;
        }
        if (req.url === "/") {
            res.writeHead(200, { "Content-Type": "text/html" });
            res.end("<html>ok</html>");
            return;
        }
        if (req.url === "/host-version.json") {
            res.writeHead(200, { "Content-Type": "application/json" });
            if (mode === "stale") {
                res.end(JSON.stringify({ version: "0.0.1-stale", build: "old" }));
            } else {
                res.end(JSON.stringify({ version: expectedVersion, build: "cur-build" }));
            }
            return;
        }
        if (req.url === "/auth/status") {
            if (mode === "auth500") {
                res.writeHead(500, { "Content-Type": "application/json" });
                res.end(JSON.stringify({ error: "boom" }));
            } else if (mode === "authBadStatus") {
                res.writeHead(200, { "Content-Type": "application/json" });
                res.end(JSON.stringify({ ok: true, status: "mystery" }));
            } else {
                res.writeHead(200, { "Content-Type": "application/json" });
                res.end(JSON.stringify({ ok: true, status: "open" }));
            }
            return;
        }
        res.writeHead(404);
        res.end();
    });
    await new Promise((r) => srv.listen(0, "127.0.0.1", r));
    const port = srv.address().port;
    let ipv6ConflictSrv = null;
    try {
        // 1. 首页 302 拒绝
        const r1 = await probeFormalWebOnce({ port, expectedHostVersion: expectedVersion });
        assert.equal(r1.ok, false);
        assert.equal(r1.step, "root");

        // 2. 过期镜像版本立即失败（不误判成功）
        mode = "stale";
        const r2 = await verifyFormalWebReady({
            port,
            expectedHostVersion: expectedVersion,
            timeoutMs: 3000,
            pollMs: 50,
        });
        assert.equal(r2.ok, false);
        assert.equal(r2.staleVersion, true);
        assert.match(r2.error, /版本过期/);

        // 3. /auth/status 500 拒绝
        mode = "auth500";
        const r3 = await probeFormalWebOnce({ port, expectedHostVersion: expectedVersion });
        assert.equal(r3.ok, false);
        assert.equal(r3.step, "auth_status");

        // 4. /auth/status 未知状态拒绝
        mode = "authBadStatus";
        const r4 = await probeFormalWebOnce({ port, expectedHostVersion: expectedVersion });
        assert.equal(r4.ok, false);
        assert.equal(r4.step, "auth_status");

        // 5. 全部合法通过，且无 IPv6 监听时无冲突
        mode = "ok";
        const r5 = await verifyFormalWebReady({
            port,
            expectedHostVersion: expectedVersion,
            timeoutMs: 2000,
            pollMs: 50,
        });
        assert.equal(r5.ok, true);
        assert.equal(r5.authStatus, "open");
        assert.equal(r5.ipv6.conflict, false);

        // 6. 在 [::1]:<port> 上起一个无关服务，验证 IPv6 冲突检测准确告警
        ipv6ConflictSrv = http.createServer((_req, res) => {
            res.writeHead(200, { "Content-Type": "text/plain" });
            res.end("other ipv6 app");
        });
        let ipv6Bound = false;
        try {
            await new Promise((resolve, reject) => {
                ipv6ConflictSrv.once("error", reject);
                ipv6ConflictSrv.listen({ host: "::1", port, ipv6Only: true }, () => {
                    ipv6Bound = true;
                    resolve();
                });
            });
        } catch {
            // 某些无 IPv6 环回的环境跳过绑定断言
        }
        if (ipv6Bound) {
            const c6 = await checkIpv6LoopbackConflict({
                port,
                expectedHostVersion: r5.hostVersion,
            });
            assert.equal(c6.conflict, true);
            assert.match(c6.error, /\[::1\]/);
        }
    } finally {
        await new Promise((r) => srv.close(r));
        if (ipv6ConflictSrv) {
            try {
                await new Promise((r) => ipv6ConflictSrv.close(r));
            } catch {}
        }
    }
});

test("任务5：维护确认（非交互拒绝/取消/同意暂停）、写入前取消与 Ctrl+C 恢复、UID 变化拒恢复、构建失败可重试与写入后失败不误恢复、端口抢占", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-maint-"));
    const lockDir = path.join(tmpDir, "locks");
    const envFile = path.join(tmpDir, ".deploy.env");

    const buildTestAdapter = (state, webPort, gwPort, giteaPort) => {
        const base = createK8sAdapter({
            deployEnvFile: envFile,
            env: {
                APP_PROJECT: "maint-proj",
                WEB_CLIENT_PORT: String(webPort),
                GATEWAY_PORT: String(gwPort),
                GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
            },
            inspectTarget: async () => ({
                kubeContext: "ctx-maint",
                contextExplicit: false,
                clusterName: "cluster-maint",
                clusterServer: "https://127.0.0.1:6443",
                clusterUid: "uid-cluster-maint",
                coreNsExists: true,
                coreNsUid: "uid-maint-core",
                appsNsExists: true,
                appsNsUid: "uid-maint-apps",
                policiesState: "present",
                localEntry: { ...state.localEntry },
            }),
        });
        return {
            ...base,
            checkNodePidsLimit: async () => ({
                ok: true,
                nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }],
            }),
            ensureCoreNamespace: async () => {},
            readSecret: async () => null,
            applySecret: async () => {
                state.secretsWritten += 1;
            },
            deleteSecret: async () => {},
            hasBuiltinMongoPvc: async () => false,
            inspectLocalEntry: async () => ({ ...state.localEntry }),
            scaleLocalEntry: async (_ns, replicas) => {
                state.scaleCalls.push(replicas);
                state.localEntry.replicas = replicas;
                state.localEntry.readyReplicas = replicas;
            },
            inspectExisting: async () => ({
                hasAnyConfig: true,
                k8sReadFailed: false,
                mixedState: false,
                deployMode: "local",
                gatewayPort: gwPort,
                webClientPort: webPort,
                giteaRegistryEntryPort: giteaPort,
                initialized: false,
                inspectFailed: false,
                hasBusinessApps: false,
                businessAppCount: 0,
                cleanupWarnings: [],
                mongo: {
                    host: "mongodb.maint-proj-core.svc",
                    port: 27017,
                    authdb: "admin",
                    name: "skynet_agent",
                    username: "root",
                    passwordConfigured: true,
                    egressCidrs: [],
                },
                gitea: {
                    url: "http://gitea.maint-proj-core.svc:3000",
                    org: "skynet-apps",
                    registryHost: "gitea.maint-proj-core.svc:3000",
                    insecure: true,
                    username: "skynet-admin",
                    passwordConfigured: true,
                    egressCidrs: [],
                },
            }),
            readK3sMirrorConfig: async () => ({ configured: true }),
            writeDeployEnv: (t) => {
                state.envWritten += 1;
                return base.writeDeployEnv(t);
            },
            spawnStartScript: () => state.spawnFn(),
        };
    };

    try {
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();

        // 1. 已有 local-entry 运行在另一端口（18788 != webPort）也必须触发维护确认；非交互终端直接拒绝且不暂停服务
        const st1 = {
            localEntry: {
                exists: true,
                uid: "uid-entry-1",
                projectLabel: "maint-proj",
                replicas: 1,
                readyReplicas: 1,
                webPort: 18788,
                gatewayPort: 18787,
                giteaPort: 18790,
            },
            scaleCalls: [],
            secretsWritten: 0,
            envWritten: 0,
            spawnFn: () => makeMockStartChild(),
        };
        let exitCode1 = null;
        let err1 = "";
        await runSetupWizardCli({
            adapter: buildTestAdapter(st1, webPort, gwPort, giteaPort),
            lockDir,
            env: { APP_PROJECT: "maint-proj", WEB_CLIENT_PORT: String(webPort), GATEWAY_PORT: String(gwPort), GITEA_REGISTRY_ENTRY_PORT: String(giteaPort) },
            stdin: { isTTY: false },
            stdout: { write: () => {} },
            stderr: { write: (s) => { err1 += s; } },
            exit: (c) => { exitCode1 = c; },
            probePort: async () => ({ free: true }),
        });
        assert.equal(exitCode1, 1);
        assert.deepEqual(st1.scaleCalls, [], "非交互拒绝维护前绝不得暂停 local-entry");
        assert.match(err1, /非交互终端/);

        // 2. 交互选择取消（n）→ 保持现状退出 0，不暂停服务
        let exitCode2 = null;
        await runSetupWizardCli({
            adapter: buildTestAdapter(st1, webPort, gwPort, giteaPort),
            lockDir,
            env: { APP_PROJECT: "maint-proj", WEB_CLIENT_PORT: String(webPort), GATEWAY_PORT: String(gwPort), GITEA_REGISTRY_ENTRY_PORT: String(giteaPort) },
            confirmMaintenance: async () => ({ confirmed: false, nonInteractive: false }),
            stdout: { write: () => {} },
            stderr: { write: () => {} },
            exit: (c) => { exitCode2 = c; },
            probePort: async () => ({ free: true }),
        });
        assert.equal(exitCode2, 0);
        assert.deepEqual(st1.scaleCalls, []);

        // 3. 同意维护 → 暂停 local-entry → 重复启动同项目被互斥锁拦截 → 点击取消按钮恢复原副本数
        let exitCode3 = null;
        let exit3Resolve;
        const exit3Promise = new Promise((r) => { exit3Resolve = r; });
        const sigTarget3 = new EventEmitter();
        const cli3 = await runSetupWizardCli({
            adapter: buildTestAdapter(st1, webPort, gwPort, giteaPort),
            lockDir,
            env: { APP_PROJECT: "maint-proj", WEB_CLIENT_PORT: String(webPort), GATEWAY_PORT: String(gwPort), GITEA_REGISTRY_ENTRY_PORT: String(giteaPort) },
            confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
            stdout: { write: () => {} },
            stderr: { write: () => {} },
            exit: (c) => { exitCode3 = c; exit3Resolve(c); },
            signalTarget: sigTarget3,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
        });
        assert.deepEqual(st1.scaleCalls, [0], "确认进入维护后应缩容 local-entry 至 0");

        // 同项目重复启动被互斥锁拒绝且不改动集群
        let dupExit = null;
        let dupErr = "";
        await runSetupWizardCli({
            adapter: buildTestAdapter(st1, webPort, gwPort, giteaPort),
            lockDir,
            env: { APP_PROJECT: "maint-proj", WEB_CLIENT_PORT: String(webPort), GATEWAY_PORT: String(gwPort), GITEA_REGISTRY_ENTRY_PORT: String(giteaPort) },
            confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
            stdout: { write: () => {} },
            stderr: { write: (s) => { dupErr += s; } },
            exit: (c) => { dupExit = c; },
            probePort: async () => ({ free: true }),
        });
        assert.equal(dupExit, 1);
        assert.match(dupErr, /不会自动抢锁/);

        // 模拟单纯打开后关闭页面（socket 断开）不退出维护
        const sockCheck = await rawLoopbackRequest({
            port: webPort,
            reqPath: "/",
            headers: { Host: `127.0.0.1:${webPort}`, Connection: "close" },
        });
        assert.equal(sockCheck.status, 200);
        assert.equal(exitCode3, null, "单纯关闭页面不得退出向导或恢复入口");

        // 点击取消安装并恢复入口
        const cancelRes = await rawLoopbackRequest({
            port: webPort,
            method: "POST",
            reqPath: "/api/cancel",
            headers: {
                Host: `127.0.0.1:${webPort}`,
                Origin: `http://127.0.0.1:${webPort}`,
                "X-Setup-Token": cli3.wizard.token,
                "Content-Type": "application/json",
            },
            body: "{}",
        });
        assert.equal(cancelRes.status, 200);
        const cancelData = JSON.parse(cancelRes.body);
        assert.equal(cancelData.ok, true);
        assert.equal(cancelData.restored, true);
        assert.match(cancelData.message, /恢复原有正式入口服务/, "维护模式取消并恢复后必须返回已恢复入口提示");
        await exit3Promise;
        assert.equal(exitCode3, 0);
        assert.deepEqual(st1.scaleCalls, [0, 1], "取消安装后必须恢复原副本数 1");
        assert.equal(fs.existsSync(cli3.lockInfo.lockPath), false);

        // 4. UID 变化时 Ctrl+C 必须拒绝自动恢复并打印人工恢复指引
        const st4 = {
            localEntry: {
                exists: true,
                uid: "uid-orig",
                projectLabel: "maint-proj",
                replicas: 1,
                readyReplicas: 1,
                webPort,
                gatewayPort: gwPort,
                giteaPort,
            },
            scaleCalls: [],
            secretsWritten: 0,
            envWritten: 0,
            spawnFn: () => makeMockStartChild(),
        };
        let exitCode4 = null;
        let exit4Resolve;
        const exit4Promise = new Promise((r) => { exit4Resolve = r; });
        let err4 = "";
        const sigTarget4 = new EventEmitter();
        await runSetupWizardCli({
            adapter: buildTestAdapter(st4, webPort, gwPort, giteaPort),
            lockDir,
            env: { APP_PROJECT: "maint-proj", WEB_CLIENT_PORT: String(webPort), GATEWAY_PORT: String(gwPort), GITEA_REGISTRY_ENTRY_PORT: String(giteaPort) },
            confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
            stdout: { write: () => {} },
            stderr: { write: (s) => { err4 += s; } },
            exit: (c) => { exitCode4 = c; exit4Resolve(c); },
            signalTarget: sigTarget4,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
        });
        st4.localEntry.uid = "uid-replaced-by-someone-else";
        sigTarget4.emit("SIGINT");
        await exit4Promise;
        assert.equal(exitCode4, 1, "无法证明应当恢复时必须非零退出");
        assert.deepEqual(st4.scaleCalls, [0], "原 local-entry UID 变化时绝不得盲目自动恢复");
        assert.match(err4, /身份已变化.*停止自动恢复/);

        // 5. 构建失败（READY_FOR_WRITE 之前）：不写部署文件、向导仍存活可重试；
        //    写入后失败（deploy 阶段退出非零）：明确报告阶段、不假装回滚、禁止 /api/cancel；
        //    端口抢占（handoff 阶段 waitPortFree 返回占用）：明确报告 handoff 失败并退出。
        const st5 = {
            localEntry: {
                exists: true,
                uid: "uid-5",
                projectLabel: "maint-proj",
                replicas: 1,
                readyReplicas: 1,
                webPort,
                gatewayPort: gwPort,
                giteaPort,
            },
            scaleCalls: [],
            secretsWritten: 0,
            envWritten: 0,
            spawnFn: () => makeMockStartChild({ failBeforeWrite: true }),
        };
        let exitCode5 = null;
        let exit5Resolve;
        const exit5Promise = new Promise((r) => { exit5Resolve = r; });
        const sigTarget5 = new EventEmitter();
        let err5 = "";
        const cli5 = await runSetupWizardCli({
            adapter: buildTestAdapter(st5, webPort, gwPort, giteaPort),
            lockDir,
            env: { APP_PROJECT: "maint-proj", WEB_CLIENT_PORT: String(webPort), GATEWAY_PORT: String(gwPort), GITEA_REGISTRY_ENTRY_PORT: String(giteaPort) },
            confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
            stdout: { write: () => {} },
            stderr: { write: (s) => { err5 += s; } },
            exit: (c) => { exitCode5 = c; exit5Resolve(c); },
            signalTarget: sigTarget5,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
        });
        await rawLoopbackRequest({
            port: webPort,
            method: "GET",
            reqPath: "/api/status",
            headers: {
                Host: `127.0.0.1:${webPort}`,
                "X-Setup-Token": cli5.wizard.token,
            },
        });
        const prev5a = JSON.parse(
            (
                await rawLoopbackRequest({
                    port: webPort,
                    method: "POST",
                    reqPath: "/api/check-apply",
                    headers: {
                        Host: `127.0.0.1:${webPort}`,
                        Origin: `http://127.0.0.1:${webPort}`,
                        "X-Setup-Token": cli5.wizard.token,
                        "Content-Type": "application/json",
                    },
                    body: JSON.stringify({ deployMode: "local", webClientPort: webPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort }),
                })
            ).body,
        );
        const failBuildRes = await rawLoopbackRequest({
            port: webPort,
            method: "POST",
            reqPath: "/api/apply",
            headers: {
                Host: `127.0.0.1:${webPort}`,
                Origin: `http://127.0.0.1:${webPort}`,
                "X-Setup-Token": cli5.wizard.token,
                "Content-Type": "application/json",
            },
            body: JSON.stringify({ deployMode: "local", webClientPort: webPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort, reviewToken: prev5a.reviewToken }),
        });
        const failBuildDone = failBuildRes.body.trim().split("\n").map((l) => JSON.parse(l)).at(-1);
        assert.equal(failBuildDone.ok, false);
        assert.equal(failBuildDone.phase, "prepare");
        assert.equal(failBuildDone.wrotePersistent, false);
        assert.equal(st5.envWritten, 0, "构建失败时绝不得写入 .deploy.env");
        assert.equal(exitCode5, null, "写入前构建失败时向导必须保持运行以支持重试或取消");

        // 重试并模拟写入后在 deploy 阶段失败（写前失败后会刷新状态再预览）
        st5.spawnFn = () => makeMockStartChild({ failAfterWrite: true });
        await rawLoopbackRequest({
            port: webPort,
            method: "GET",
            reqPath: "/api/status?refresh=1",
            headers: {
                Host: `127.0.0.1:${webPort}`,
                "X-Setup-Token": cli5.wizard.token,
            },
        });
        const prev5b = JSON.parse(
            (
                await rawLoopbackRequest({
                    port: webPort,
                    method: "POST",
                    reqPath: "/api/check-apply",
                    headers: {
                        Host: `127.0.0.1:${webPort}`,
                        Origin: `http://127.0.0.1:${webPort}`,
                        "X-Setup-Token": cli5.wizard.token,
                        "Content-Type": "application/json",
                    },
                    body: JSON.stringify({ deployMode: "local", webClientPort: webPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort }),
                })
            ).body,
        );
        const failDeployRes = await rawLoopbackRequest({
            port: webPort,
            method: "POST",
            reqPath: "/api/apply",
            headers: {
                Host: `127.0.0.1:${webPort}`,
                Origin: `http://127.0.0.1:${webPort}`,
                "X-Setup-Token": cli5.wizard.token,
                "Content-Type": "application/json",
            },
            body: JSON.stringify({ deployMode: "local", webClientPort: webPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort, reviewToken: prev5b.reviewToken }),
        });
        const failDeployDone = failDeployRes.body.trim().split("\n").map((l) => JSON.parse(l)).at(-1);
        assert.equal(failDeployDone.ok, false);
        assert.equal(failDeployDone.phase, "deploy");
        assert.equal(failDeployDone.wrotePersistent, true);
        assert.equal(st5.envWritten, 1);

        // 写入后失败按统一退出规则自动收尾退出非零，且绝不自动恢复旧入口
        await exit5Promise;
        assert.equal(exitCode5, 1);
        assert.deepEqual(st5.scaleCalls, [0], "已开始持久写入后绝不得自动恢复旧 local-entry");
        assert.match(err5, /不会假装回滚也不会自动恢复旧入口/);

        // 退出后原向导端口不再提供服务
        await assert.rejects(
            () =>
                rawLoopbackRequest({
                    port: webPort,
                    method: "POST",
                    reqPath: "/api/cancel",
                    headers: {
                        Host: `127.0.0.1:${webPort}`,
                        Origin: `http://127.0.0.1:${webPort}`,
                        "X-Setup-Token": cli5.wizard.token,
                        "Content-Type": "application/json",
                    },
                    body: "{}",
                }),
            /ECONNREFUSED|ECONNRESET/,
        );

        // 6. 端口抢占：handoff 阶段 waitPortFree 返回占用 → 明确报错在 handoff 阶段并退出 1
        let hijackExit = null;
        const hijackDonePromise = new Promise((r) => {
            hijackExit = r;
        });
        const st6 = {
            localEntry: { exists: false, uid: "", projectLabel: "", replicas: 0, readyReplicas: 0 },
            scaleCalls: [],
            secretsWritten: 0,
            envWritten: 0,
            spawnFn: () => makeMockStartChild({ code: 0 }),
        };
        const { server: srv6, token: tok6 } = createWizardServer({
            adapter: buildTestAdapter(st6, webPort, gwPort, giteaPort),
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: false, code: "EADDRINUSE", error: "port stolen" }),
            onWizardExit: (code) => hijackExit(code),
        });
        await new Promise((r) => srv6.listen(0, "127.0.0.1", r));
        const p6 = srv6.address().port;
        await rawLoopbackRequest({
            port: p6,
            method: "GET",
            reqPath: "/api/status",
            headers: {
                Host: `127.0.0.1:${p6}`,
                "X-Setup-Token": tok6,
            },
        });
        const prev6 = JSON.parse(
            (
                await rawLoopbackRequest({
                    port: p6,
                    method: "POST",
                    reqPath: "/api/check-apply",
                    headers: {
                        Host: `127.0.0.1:${p6}`,
                        Origin: `http://127.0.0.1:${p6}`,
                        "X-Setup-Token": tok6,
                        "Content-Type": "application/json",
                    },
                    body: JSON.stringify({ deployMode: "local", webClientPort: webPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort }),
                })
            ).body,
        );
        const hijackRes = await rawLoopbackRequest({
            port: p6,
            method: "POST",
            reqPath: "/api/apply",
            headers: {
                Host: `127.0.0.1:${p6}`,
                Origin: `http://127.0.0.1:${p6}`,
                "X-Setup-Token": tok6,
                "Content-Type": "application/json",
            },
            body: JSON.stringify({ deployMode: "local", webClientPort: webPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort, reviewToken: prev6.reviewToken }),
        });
        const hijackDone = hijackRes.body.trim().split("\n").map((l) => JSON.parse(l)).at(-1);
        assert.equal(hijackDone.ok, false);
        assert.equal(hijackDone.phase, "handoff");
        assert.match(hijackDone.error, /抢占|未释放/);
        assert.equal(await hijackDonePromise, 1);

        // 7. 构建准备期间（READY_FOR_WRITE 之前）向导仍在监听，且写入前目标上下文漂移中止不落盘、绑定端口失败自动恢复原入口、外部密码不泄露
        const busySrv = net.createServer();
        await new Promise((r) => busySrv.listen(0, "127.0.0.1", r));
        const busyPort = busySrv.address().port;
        try {
            const stBindFail = {
                localEntry: {
                    exists: true,
                    uid: "uid-bind-fail",
                    projectLabel: "maint-proj",
                    replicas: 2,
                    readyReplicas: 2,
                    webPort: busyPort,
                    gatewayPort: gwPort,
                    giteaPort,
                },
                scaleCalls: [],
                secretsWritten: 0,
                envWritten: 0,
                spawnFn: () => makeMockStartChild(),
            };
            let bindExit = null;
            await runSetupWizardCli({
                adapter: buildTestAdapter(stBindFail, busyPort, gwPort, giteaPort),
                lockDir,
                env: { APP_PROJECT: "maint-proj", WEB_CLIENT_PORT: String(busyPort), GATEWAY_PORT: String(gwPort), GITEA_REGISTRY_ENTRY_PORT: String(giteaPort) },
                confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
                stdout: { write: () => {} },
                stderr: { write: () => {} },
                exit: (c) => { bindExit = c; },
                probePort: async () => ({ free: true }),
                waitPortFree: async () => ({ free: true }),
            });
            assert.equal(bindExit, 1, "绑定端口失败必须非零退出");
            assert.deepEqual(stBindFail.scaleCalls, [0, 2], "绑定端口失败后必须按原副本数 2 恢复原 local-entry");
        } finally {
            await new Promise((r) => busySrv.close(r));
        }

        // 构建期监听 + 准备阶段上下文漂移拦截（不写盘）
        const buildPort = await allocateFreeIpv4Port();
        let liveCtx = "ctx-a";
        let releasePrep;
        const prepStarted = new Promise((r) => {
            releasePrep = { resolveStarted: r, finish: null };
        });
        let envWriteCount = 0;
        const driftAdapter = {
            ...buildTestAdapter(
                {
                    localEntry: { exists: false, uid: "", projectLabel: "", replicas: 0, readyReplicas: 0 },
                    scaleCalls: [],
                    secretsWritten: 0,
                    envWritten: 0,
                    spawnFn: () => {},
                },
                buildPort,
                gwPort,
                giteaPort,
            ),
            resolveProject: async () => ({
                project: "maint-proj",
                coreNs: "maint-proj-core",
                appsNs: "maint-proj-apps",
                kubeContext: liveCtx,
                effective: {
                    values: {
                        DEPLOY_MODE: "local",
                        GATEWAY_PORT: String(gwPort),
                        WEB_CLIENT_PORT: String(buildPort),
                        GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
                        PUBLIC_ORIGIN: "",
                        REAL_IP_HEADER: "X-Forwarded-For",
                        LOCAL_ENTRY_CIDR: "10.42.0.1/32",
                    },
                    sources: {},
                    lockedEnv: {},
                    ignoreDeployEnv: false,
                    fileHash: "h1",
                },
            }),
            writeDeployEnv: () => {
                envWriteCount += 1;
                return envFile;
            },
            spawnStartScript: () =>
                makeMockStartChild({
                    onPrepare: () =>
                        new Promise((r) => {
                            releasePrep.resolveStarted();
                            releasePrep.finish = r;
                        }),
                }),
        };
        const { server: srv7, token: tok7 } = createWizardServer({
            adapter: driftAdapter,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
        });
        await new Promise((r) => srv7.listen(buildPort, "127.0.0.1", r));
        try {
            await rawLoopbackRequest({
                port: buildPort,
                method: "GET",
                reqPath: "/api/status",
                headers: {
                    Host: `127.0.0.1:${buildPort}`,
                    "X-Setup-Token": tok7,
                },
            });
            const prev7 = JSON.parse(
                (
                    await rawLoopbackRequest({
                        port: buildPort,
                        method: "POST",
                        reqPath: "/api/check-apply",
                        headers: {
                            Host: `127.0.0.1:${buildPort}`,
                            Origin: `http://127.0.0.1:${buildPort}`,
                            "X-Setup-Token": tok7,
                            "Content-Type": "application/json",
                        },
                        body: JSON.stringify({ deployMode: "local", webClientPort: buildPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort }),
                    })
                ).body,
            );
            const applyPromise = rawLoopbackRequest({
                port: buildPort,
                method: "POST",
                reqPath: "/api/apply",
                headers: {
                    Host: `127.0.0.1:${buildPort}`,
                    Origin: `http://127.0.0.1:${buildPort}`,
                    "X-Setup-Token": tok7,
                    "Content-Type": "application/json",
                },
                body: JSON.stringify({ deployMode: "local", webClientPort: buildPort, gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort, reviewToken: prev7.reviewToken }),
            });
            await prepStarted;
            // 构建期间向导仍保留监听（GET / 返回 200）
            const duringBuildRoot = await rawLoopbackRequest({
                port: buildPort,
                reqPath: "/",
                headers: { Host: `127.0.0.1:${buildPort}` },
            });
            assert.equal(duringBuildRoot.status, 200, "构建准备期间向导必须保持监听");
            // 构建期间切换上下文 → READY_FOR_WRITE 复核拦截且零落盘
            liveCtx = "ctx-b-drifted";
            releasePrep.finish();
            const driftDone = (await applyPromise).body.trim().split("\n").map((l) => JSON.parse(l)).at(-1);
            assert.equal(driftDone.ok, false);
            assert.equal(driftDone.code, "TARGET_IDENTITY_CHANGED");
            assert.equal(driftDone.mustRestartWizard, true);
            assert.equal(driftDone.wrotePersistent, false);
            assert.equal(envWriteCount, 0);
        } finally {
            await new Promise((r) => srv7.close(r));
        }
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("任务1（修复）：真实旧端口 diff、BUILD_PROXY 隐身、锁定网段校验、自定义项目拒绝默认文件、独占建文件与外部探测临时 Namespace 清理", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-task1-fixes-"));
    try {
        let customErr = "";
        let customCode = null;
        await runSetupWizardCli({
            env: {
                PATH: process.env.PATH,
                HOME: process.env.HOME,
                APP_PROJECT: "custom-proj",
            },
            lockDir: path.join(tmpDir, "locks"),
            stdout: { write: () => {} },
            stderr: { write: (s) => { customErr += s; } },
            exit: (c) => { customCode = c; },
        });
        assert.equal(customCode, 1);
        assert.match(customErr, /自定义项目.*必须指定独立的 DEPLOY_ENV_FILE/);

        const raceEnvFile = path.join(tmpDir, "race.env");
        const raceAdapter = createK8sAdapter({
            deployEnvFile: raceEnvFile,
            env: { PATH: process.env.PATH, HOME: process.env.HOME, APP_PROJECT: "race-proj" },
        });
        const validLocal = validateSetupInput({
            deployMode: "local",
            gatewayPort: 28787,
            webClientPort: 28788,
            giteaRegistryEntryPort: 28790,
        });
        fs.writeFileSync(raceEnvFile, "APP_PROJECT=other\nDEPLOY_MODE=local\n", "utf8");
        assert.throws(
            () =>
                raceAdapter.writeDeployEnv(validLocal, {
                    expectedFileHash: "missing",
                    boundIdentity: {
                        project: "race-proj",
                        coreNs: "race-proj-core",
                        appsNs: "race-proj-apps",
                        kubeContext: "ctx1",
                        clusterUid: "uid-1",
                    },
                }),
            /外部变更|冲突/,
        );

        const kctlCalls = [];
        const tempNsCreated = [];
        const probeAdapter = createK8sAdapter({
            deployEnvFile: path.join(tmpDir, "probe.env"),
            env: { PATH: process.env.PATH, HOME: process.env.HOME, APP_PROJECT: "probe-proj" },
            kctl: async (args, opts) => {
                kctlCalls.push(args.join(" "));
                if (args[0] === "create" && args[1] === "-f" && opts?.input) {
                    const doc = JSON.parse(opts.input);
                    if (doc.kind === "Namespace") {
                        tempNsCreated.push(doc.metadata.name);
                        return {
                            stdout: JSON.stringify({
                                metadata: { name: doc.metadata.name, uid: "uid-temp-probe-ns" },
                            }),
                            stderr: "",
                        };
                    }
                    return { stdout: "", stderr: "" };
                }
                if (args[0] === "-n" && args[2] === "get" && args[3] === "pod") {
                    return { stdout: "Succeeded", stderr: "" };
                }
                if (args[0] === "-n" && args[2] === "logs") {
                    return {
                        stdout: `${PROBE_JSON_MARKER}${JSON.stringify({ ok: true, hasBootstrap: false, hasSuperAdmin: false, businessAppCount: 0, steps: ["ping"], cleanupWarnings: [] })}\n`,
                        stderr: "",
                    };
                }
                if (args[0] === "get" && args[1] === "namespace") {
                    return { stdout: "uid-temp-probe-ns\tprobe-proj\ttrue", stderr: "" };
                }
                return { stdout: "", stderr: "" };
            },
        });
        const probeRes = await probeAdapter.probeMongo({
            project: "probe-proj",
            coreNs: "probe-proj-core",
            coreNsExists: false,
            mongo: {
                host: "10.0.0.10",
                port: 27017,
                authdb: "admin",
                name: "skynet_agent",
                username: "root",
                password: "pw",
                egressCidrs: ["10.0.0.10/32"],
            },
            mode: "full",
        });
        assert.equal(probeRes.ok, true);
        assert.equal(tempNsCreated.length, 1);
        assert.match(tempNsCreated[0], /^skynet-setup-probe-[0-9a-f]{12}$/);
        assert.equal(tempNsCreated.includes("probe-proj-core"), false, "探测绝不得提前创建正式 coreNs");
        assert.ok(
            kctlCalls.some((c) => c.includes(`delete namespace ${tempNsCreated[0]}`)),
            "临时探测命名空间必须在结束后按 UID 校验清理",
        );

        const envFile = path.join(tmpDir, "diff.env");
        fs.writeFileSync(
            envFile,
            "APP_PROJECT=diff-proj\nDEPLOY_MODE=external-local\nWEB_CLIENT_PORT=28788\nGATEWAY_PORT=28787\nGITEA_REGISTRY_ENTRY_PORT=28790\n",
            "utf8",
        );
        const diffAdapterBase = createK8sAdapter({
            deployEnvFile: envFile,
            env: {
                PATH: process.env.PATH,
                HOME: process.env.HOME,
                DEPLOY_ENV_FILE: envFile,
                BUILD_PROXY: "http://secret-proxy:8080",
                MONGO_EGRESS_CIDRS: "10.0.0.10",
                GITEA_EGRESS_CIDRS: "10.0.0.20",
            },
            inspectTarget: async () => ({
                kubeContext: "ctx-diff",
                contextExplicit: true,
                clusterName: "cluster-diff",
                clusterServer: "https://127.0.0.1:6443",
                clusterUid: "uid-cluster-diff",
                coreNsExists: true,
                coreNsUid: "uid-diff-core",
                appsNsExists: true,
                appsNsUid: "uid-diff-apps",
                policiesState: "present",
                localEntry: {
                    exists: true,
                    uid: "uid-entry-diff",
                    projectLabel: "diff-proj",
                    replicas: 0,
                    readyReplicas: 0,
                    webPort: 18788,
                    gatewayPort: 18787,
                    giteaPort: 18790,
                },
            }),
        });
        const diffAdapter = {
            ...diffAdapterBase,
            checkNodePidsLimit: async () => ({ ok: true, nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }] }),
            inspectExisting: async (info) => ({
                hasAnyConfig: true,
                k8sReadFailed: false,
                localEntryExists: true,
                deployMode: "local",
                webClientPort: info.localEntry.webPort,
                gatewayPort: info.localEntry.gatewayPort,
                giteaRegistryEntryPort: info.localEntry.giteaPort,
                initialized: false,
                inspectFailed: false,
                hasBusinessApps: false,
                businessAppCount: 0,
                cleanupWarnings: [],
                mongo: null,
                gitea: null,
            }),
            readK3sMirrorConfig: async () => ({ configured: true }),
        };
        const { server, token } = createWizardServer({
            adapter: diffAdapter,
            port: 28788,
            probePort: async () => ({ free: true }),
        });
        await new Promise((r) => server.listen(0, "127.0.0.1", r));
        const port = server.address().port;
        try {
            const stRes = await fetch(`http://127.0.0.1:${port}/api/status`, {
                headers: { "X-Setup-Token": token },
            });
            const stJson = await stRes.json();
            assert.equal(stRes.status, 200);
            assert.ok(!JSON.stringify(stJson).includes("secret-proxy"), "BUILD_PROXY 绝不得回显到 /api/status");
            assert.ok(!stJson.lockedEnvKeys.includes("BUILD_PROXY"));
            assert.ok(stJson.lockedEnvKeys.includes("MONGO_EGRESS_CIDRS"));

            const badMongo = await fetch(`http://127.0.0.1:${port}/api/test-mongo`, {
                method: "POST",
                headers: { "Content-Type": "application/json", "X-Setup-Token": token },
                body: JSON.stringify({
                    mongo: {
                        host: "10.0.0.10",
                        username: "root",
                        password: "pw",
                        egressCidrs: "10.0.0.99",
                    },
                }),
            });
            assert.equal(badMongo.status, 400);
            const badMongoJson = await badMongo.json();
            assert.match(badMongoJson.error, /MONGO_EGRESS_CIDRS.*固定/);

            const chkRes = await fetch(`http://127.0.0.1:${port}/api/check-apply`, {
                method: "POST",
                headers: { "Content-Type": "application/json", "X-Setup-Token": token },
                body: JSON.stringify({
                    deployMode: "local",
                    webClientPort: 28788,
                    gatewayPort: 28787,
                    giteaRegistryEntryPort: 28790,
                }),
            });
            const chkJson = await chkRes.json();
            assert.equal(chkRes.status, 200);
            const webDiff = chkJson.portDiff.find((d) => d.field === "webClientPort");
            assert.ok(webDiff, "必须展示真实旧端口差异");
            assert.equal(webDiff.oldValue, "18788");
            assert.equal(webDiff.newValue, "28788");

            // 试图改写已固定的 Web 端口（28788 -> 29999）必须被服务端拒绝
            const badWeb = await fetch(`http://127.0.0.1:${port}/api/check-apply`, {
                method: "POST",
                headers: { "Content-Type": "application/json", "X-Setup-Token": token },
                body: JSON.stringify({
                    deployMode: "local",
                    webClientPort: 29999,
                    gatewayPort: 28787,
                    giteaRegistryEntryPort: 28790,
                }),
            });
            assert.equal(badWeb.status, 400);
            const badWebJson = await badWeb.json();
            assert.match(badWebJson.error, /Web 入口端口.*固定/);
        } finally {
            server.close();
        }
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("任务2（修复）：取消与复核/写入决定竞争、双击防重入、慢请求跨阶段拦截、预算不足中止、中途断管与真套接字关页释放锁", async () => {
    const webPort = await allocateFreeIpv4Port();
    const gwPort = await allocateFreeIpv4Port();
    const giteaPort = await allocateFreeIpv4Port();

    const makeAdapter = (opts = {}) => {
        const st = {
            inspectCalls: 0,
            spawnCalls: 0,
            secretsWritten: 0,
            envWritten: 0,
            ctx: opts.ctx || "skynet-k3s",
            fileHash: opts.fileHash || "hash-v1",
            ...opts.state,
        };
        const adapter = {
            envFilePath: path.join(REPO_ROOT, "server/.deploy.env"),
            rawEnvFile: "server/.deploy.env",
            resolveProject: async () => ({
                project: "t2-race",
                coreNs: "t2-race-core",
                appsNs: "t2-race-apps",
                kubeContext: st.ctx,
                contextExplicit: true,
                clusterName: "c1",
                clusterServer: "https://127.0.0.1:6443",
                clusterUid: "uid-c1",
                coreNsExists: true,
                coreNsUid: "uid-core",
                appsNsExists: true,
                appsNsUid: "uid-apps",
                policiesState: "present",
                effective: {
                    values: {
                        APP_PROJECT: "t2-race",
                        CORE_NAMESPACE: "t2-race-core",
                        APPS_NAMESPACE: "t2-race-apps",
                        DEPLOY_MODE: "local",
                        GATEWAY_PORT: String(gwPort),
                        WEB_CLIENT_PORT: String(webPort),
                        GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
                        SKIP_BUILD: "1",
                    },
                    sources: {},
                    isSet: {},
                    lockedEnv: {},
                    fileEntries: [],
                    ignoreDeployEnv: false,
                    fileHash: st.fileHash,
                },
            }),
            checkNodePidsLimit: async () => ({ ok: true, nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }] }),
            inspectExisting: async () => {
                st.inspectCalls += 1;
                if (opts.onInspect) await opts.onInspect(st.inspectCalls);
                return {
                    hasAnyConfig: false,
                    k8sReadFailed: false,
                    deployMode: "local",
                    gatewayPort: gwPort,
                    webClientPort: webPort,
                    giteaRegistryEntryPort: giteaPort,
                    initialized: false,
                    inspectFailed: false,
                    hasBusinessApps: false,
                    businessAppCount: 0,
                    hasBuiltinMongoPvc: false,
                    builtinBackupAvailable: false,
                    cleanupWarnings: [],
                };
            },
            readK3sMirrorConfig: async () => ({ configured: true, snippet: "" }),
            readSecret: async () => null,
            applySecret: async (_ns, name) => {
                st.secretsWritten += 1;
                if (opts.onApplySecret) await opts.onApplySecret(name, st.secretsWritten);
                return { resourceVersion: String(100 + st.secretsWritten) };
            },
            deleteSecret: async () => {},
            hasBuiltinMongoPvc: async () => false,
            probeMongo: async () => ({ ok: true, hasBootstrap: false, hasSuperAdmin: false, cleanupWarnings: [] }),
            syncGiteaCredsToMongo: async () => ({ cleanupWarnings: [] }),
            inspectLocalEntry: async () => ({
                exists: true,
                uid: "uid-le",
                resourceVersion: "10",
                generation: 2,
                image: "nginx:1.27",
                specFingerprint: `nginx:1.27|${webPort}|${gwPort}|${giteaPort}`,
                projectLabel: "t2-race",
                replicas: 1,
                readyReplicas: 1,
                webPort,
                gatewayPort: gwPort,
                giteaPort,
            }),
            writeDeployEnv: () => {
                st.envWritten += 1;
                if (opts.onWriteEnv) opts.onWriteEnv();
                return path.join(REPO_ROOT, "server/.deploy.env");
            },
            spawnStartScript: (spawnArgs) => {
                st.spawnCalls += 1;
                return opts.spawnFn ? opts.spawnFn(spawnArgs) : makeMockStartChild({ delayMs: 5 });
            },
        };
        return { adapter, st };
    };

    // 场景 1：写前取消抢在写入决定之前（在 READY_FOR_WRITE 复核期间）→ 零持久化写入、仅恢复一次、退出码 0、重复取消共享收尾
    {
        let releaseInspect;
        let inspectHit = 0;
        const inspectGate = new Promise((r) => { releaseInspect = r; });
        let cancelHookCalls = 0;
        let exitArgs = null;
        let exitResolve;
        const exitDone = new Promise((r) => { exitResolve = r; });

        const { adapter, st } = makeAdapter({
            onInspect: async (n) => {
                inspectHit = n;
                if (n === 2) await inspectGate;
            },
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            maintenance: { active: true, originalReplicas: 1 },
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({ ok: true, authStatus: "setup_required", hostVersion: { version: "0.21.3", build: "b1" }, ipv6: { conflict: false } }),
            onCancel: async () => {
                cancelHookCalls += 1;
                return { restored: true };
            },
            onWizardExit: (code, opts) => {
                exitArgs = { code, opts };
                exitResolve();
            },
        });
        await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
        const p = wiz.server.address().port;
        try {
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            });
            const localBody = { deployMode: "local", gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort };
            const prev = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);
            assert.ok(prev.reviewToken, `prev 应发放 reviewToken: ${JSON.stringify(prev)}`);

            const applyReq = rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify({ ...localBody, reviewToken: prev.reviewToken }),
            });

            // 等到进入 READY_FOR_WRITE 复核（第 2 次 inspectExisting）
            while (inspectHit < 2) await new Promise((r) => setTimeout(r, 10));

            // 忙碌期间查 GET /api/status 不得触发第 3 次 inspectExisting
            const busyStatus = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            })).body);
            assert.equal(busyStatus.applying, true);
            assert.equal(st.inspectCalls, 2, "已有任务时 GET /api/status 只返回当前状态，不重复探测");

            // 并发发出两次 /api/cancel 与一次信号取消（确保两个 HTTP 取消请求都已进入服务端后再放行复核）
            const c1 = rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/cancel",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: "{}",
            });
            const c2 = rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/cancel",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: "{}",
            });
            while (!wiz.getState().cancelRequested) await new Promise((r) => setTimeout(r, 5));
            await new Promise((r) => setTimeout(r, 20));
            const sigP = wiz.handleProcessSignal("SIGINT");
            // 放行复核
            releaseInspect();

            const [r1, r2, sigRes] = await Promise.all([c1, c2, sigP, applyReq]);
            await exitDone;
            assert.equal(r1.status, 200);
            assert.equal(JSON.parse(r1.body).restored, true);
            assert.equal(r2.status, 200);
            assert.equal(JSON.parse(r2.body).restored, true);
            assert.equal(sigRes.persistentWriteStarted, false);
            assert.equal(st.secretsWritten, 0, "写前取消先到，持久化 Secret 写入必须为零");
            assert.equal(st.envWritten, 0, "写前取消先到，部署文件写入必须为零");
            assert.equal(cancelHookCalls, 1, "并发取消与信号必须共享一次收尾且最多恢复一次");
            assert.equal(exitArgs.code, 0);
            assert.equal(exitArgs.opts?.retainLock, false);
        } finally {
            wiz.server.close();
        }
    }

    // 场景 2：写入决定先到 → /api/cancel 返回 409、SIGINT 等待在途部署安全结束且零自动恢复、不打断独立子进程
    {
        let enteredWrite;
        const writeEnteredP = new Promise((r) => { enteredWrite = r; });
        let releaseWrite;
        const writeGate = new Promise((r) => { releaseWrite = r; });
        let cancelHookCalls = 0;
        let childKilled = false;

        const { adapter, st } = makeAdapter({
            onWriteEnv: () => {},
            spawnFn: () => {
                const c = makeMockStartChild({ delayMs: 10 });
                const origKill = c.kill;
                c.kill = (sig) => {
                    childKilled = true;
                    return origKill(sig);
                };
                return c;
            },
        });
        // 用纯外部未初始化切全新内置场景触发 deleteSecret 并精确卡在写入后
        adapter.inspectExisting = async () => ({
            hasAnyConfig: true,
            k8sReadFailed: false,
            mixedState: false,
            deployMode: "external-local",
            gatewayPort: gwPort,
            webClientPort: webPort,
            giteaRegistryEntryPort: giteaPort,
            initialized: false,
            accountCount: 0,
            hasAccounts: false,
            inspectFailed: false,
            hasBusinessApps: false,
            businessAppCount: 0,
            hasBuiltinMongoPvc: false,
            hasBuiltinGiteaPvc: false,
            builtinBackupAvailable: false,
            builtinGiteaBackupAvailable: false,
            cleanupWarnings: [],
            mongo: { host: "10.0.0.99", port: 27017, authdb: "admin", name: "skynet_agent", username: "u", egressCidrs: ["10.0.0.99/32"] },
            gitea: { url: "https://old.example", org: "skynet-apps", registryHost: "old.example", egressCidrs: ["10.0.0.98/32"] },
        });
        let writeSecretCount = 0;
        adapter.deleteSecret = async () => {
            writeSecretCount += 1;
            if (writeSecretCount === 1) {
                enteredWrite();
                await writeGate;
            }
        };

        let exitCode = null;
        const exitDone = new Promise((r) => {
            adapter._onExit = (c) => { exitCode = c; r(); };
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            maintenance: { active: true, originalReplicas: 1 },
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({ ok: true, authStatus: "open", hostVersion: { version: "0.21.3", build: "b1" }, ipv6: { conflict: false } }),
            onCancel: async () => { cancelHookCalls += 1; return { restored: true }; },
            onWizardExit: (code) => adapter._onExit(code),
        });
        await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
        const p = wiz.server.address().port;
        try {
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            });
            const localBody = { deployMode: "local", gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort, confirmManualMigration: true };
            const prev = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);
            const applyP = rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify({ ...localBody, reviewToken: prev.reviewToken }),
            });
            await writeEnteredP;

            // 写入决定已做出：网页取消返回 409，终端信号等待任务安全完成且绝不杀子进程或自动恢复
            const cancelRes = await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/cancel",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: "{}",
            });
            assert.equal(cancelRes.status, 409);
            assert.equal(JSON.parse(cancelRes.body).code, "CANNOT_CANCEL_AFTER_WRITE");

            const sigP = wiz.handleProcessSignal("SIGTERM");
            releaseWrite();
            const [applyRes, sigRes] = await Promise.all([applyP, sigP]);
            await exitDone;
            assert.equal(sigRes.persistentWriteStarted, true);
            assert.equal(childKilled, false, "写入决定后收到信号不得杀掉启动脚本");
            assert.equal(cancelHookCalls, 0, "写入决定先到，自动恢复必须为零");
            assert.equal(st.envWritten, 1);
            assert.equal(exitCode, 0);
            const doneEv = applyRes.body.trim().split("\n").map((l) => JSON.parse(l)).at(-1);
            assert.equal(doneEv.ok, true);
        } finally {
            wiz.server.close();
        }
    }

    // 场景 3：双击并发提交 + 慢请求体跨阶段提交 → 仅启动一次脚本，慢请求在读完 body 后被 409 拒绝
    {
        let releasePrep;
        const prepGate = new Promise((r) => { releasePrep = r; });
        const { adapter, st } = makeAdapter({
            spawnFn: () => makeMockStartChild({ delayMs: 5, onPrepare: () => prepGate }),
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({ ok: true, authStatus: "open", hostVersion: { version: "0.21.3", build: "b1" }, ipv6: { conflict: false } }),
        });
        await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
        const p = wiz.server.address().port;
        try {
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            });
            const localBody = { deployMode: "local", gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort };
            const prevA = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);
            const prevB = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);

            // 打开一个慢 body 的 /api/check-apply（请求头在 apply 前发出，但 body 在 apply 启动后才发完）
            const slowBodyPromise = new Promise((resolve, reject) => {
                const req = http.request(
                    {
                        host: "127.0.0.1",
                        family: 4,
                        port: p,
                        method: "POST",
                        path: "/api/check-apply",
                        headers: {
                            Host: `127.0.0.1:${p}`,
                            "X-Setup-Token": wiz.token,
                            "Content-Type": "application/json",
                        },
                    },
                    (res) => {
                        const chunks = [];
                        res.on("data", (c) => chunks.push(c));
                        res.on("end", () => resolve({ status: res.statusCode, body: Buffer.concat(chunks).toString("utf8") }));
                    },
                );
                req.on("error", reject);
                req.write('{"deployMode":');
                setTimeout(() => req.end('"local"}'), 60);
            });

            // 立刻并发双击两次 /api/apply
            const a1 = rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify({ ...localBody, reviewToken: prevA.reviewToken }),
            });
            const a2 = rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify({ ...localBody, reviewToken: prevB.reviewToken }),
            });
            await new Promise((r) => setTimeout(r, 100));
            const slowRes = await slowBodyPromise;
            assert.equal(slowRes.status, 409, "慢请求体跨过 apply 开始阶段后必须返回 409");
            releasePrep();
            const [resA, resB] = await Promise.all([a1, a2]);
            const statuses = [resA.status, resB.status].sort();
            assert.deepEqual(statuses, [200, 409], "并发双击只能放行一次提交");
            assert.equal(st.spawnCalls, 1, "一次提交只启动一次脚本");
        } finally {
            wiz.server.close();
        }
    }

    // 场景 4：真实套接字在部署中途关闭（用户关闭标签页）→ 任务继续完成、终端收到结果并可靠触发退出与锁释放
    {
        let releasePrep;
        const prepGate = new Promise((r) => { releasePrep = r; });
        const { adapter, st } = makeAdapter({
            spawnFn: () => makeMockStartChild({ delayMs: 10, onPrepare: () => prepGate }),
        });
        let terminalSummary = null;
        let exitCode = null;
        const exitDone = new Promise((r) => {
            adapter._onExit = (c) => { exitCode = c; r(); };
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            responseFlushTimeoutMs: 200,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({ ok: true, authStatus: "setup_required", hostVersion: { version: "0.21.3", build: "b1" }, ipv6: { conflict: false } }),
            onDeployComplete: (s) => { terminalSummary = s; },
            onWizardExit: (c) => adapter._onExit(c),
        });
        await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
        const p = wiz.server.address().port;
        try {
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            });
            const localBody = { deployMode: "local", gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort };
            const prev = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);

            // 收到第一条 NDJSON 事件后立刻暴力销毁客户端 TCP 连接（模拟关闭浏览器标签页）
            await new Promise((resolve, reject) => {
                const req = http.request(
                    {
                        host: "127.0.0.1",
                        family: 4,
                        port: p,
                        method: "POST",
                        path: "/api/apply",
                        headers: {
                            Host: `127.0.0.1:${p}`,
                            "X-Setup-Token": wiz.token,
                            "Content-Type": "application/json",
                        },
                    },
                    (res) => {
                        res.once("data", () => {
                            req.destroy();
                            resolve();
                        });
                    },
                );
                req.on("error", () => resolve());
                req.end(JSON.stringify({ ...localBody, reviewToken: prev.reviewToken }));
            });

            releasePrep();
            await exitDone;
            assert.equal(st.envWritten, 1, "关闭标签页后已提交任务必须继续完成");
            assert.equal(terminalSummary?.ok, true, "关页后终端仍必须收到最终成功摘要");
            assert.equal(exitCode, 0, "关页后不得因 HTTP 回调丢失而卡住退出或漏释放锁");
        } finally {
            wiz.server.close();
        }
    }

    // 场景 5：写入前握手余量不足 → 写前中止且零写入；写入中途子进程退出 → 停止后续写入并报告已完成/未完成步骤
    {
        const { adapter, st } = makeAdapter({
            onInspect: async (n) => {
                if (n === 2) await new Promise((r) => setTimeout(r, 90));
            },
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            writeHandshakeBudgetMs: 120,
            minWriteReserveMs: 60,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
        });
        await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
        const p = wiz.server.address().port;
        try {
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            });
            const localBody = { deployMode: "local", gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort };
            const prev = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);
            const res = await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify({ ...localBody, reviewToken: prev.reviewToken }),
            });
            const done = res.body.trim().split("\n").map((l) => JSON.parse(l)).at(-1);
            assert.equal(done.ok, false);
            assert.equal(done.code, "WRITE_BUDGET_EXHAUSTED");
            assert.equal(done.wrotePersistent, false);
            assert.equal(done.retryable, true);
            assert.equal(st.envWritten, 0);
        } finally {
            wiz.server.close();
        }
    }

    // 场景 6：写入中途（写完第一项 Secret 后）子进程突然退出 → 不启动后续写部署文件步骤，报告已完成与未完成项
    {
        let activeMockChild = null;
        let exitCode = null;
        const exitDone = new Promise((r) => {
            setTimeout(() => {}, 0);
            activeMockChild = { resolveExit: (c) => { exitCode = c; r(); } };
        });
        let spawnedChild = null;
        const { adapter, st } = makeAdapter({
            spawnFn: () => {
                spawnedChild = makeMockStartChild({ delayMs: 5 });
                return spawnedChild;
            },
        });
        adapter.inspectExisting = async () => ({
            hasAnyConfig: true,
            k8sReadFailed: false,
            mixedState: false,
            deployMode: "external-local",
            gatewayPort: gwPort,
            webClientPort: webPort,
            giteaRegistryEntryPort: giteaPort,
            initialized: false,
            accountCount: 0,
            hasAccounts: false,
            inspectFailed: false,
            hasBusinessApps: false,
            businessAppCount: 0,
            hasBuiltinMongoPvc: false,
            hasBuiltinGiteaPvc: false,
            builtinBackupAvailable: false,
            builtinGiteaBackupAvailable: false,
            cleanupWarnings: [],
            mongo: { host: "10.0.0.99", port: 27017, authdb: "admin", name: "skynet_agent", username: "u", egressCidrs: ["10.0.0.99/32"] },
            gitea: { url: "https://old.example", org: "skynet-apps", registryHost: "old.example", egressCidrs: ["10.0.0.98/32"] },
        });
        let delCount = 0;
        adapter.deleteSecret = async () => {
            delCount += 1;
            if (delCount === 1) {
                // 第一项 Secret 清理完后，子进程异常死亡
                spawnedChild.kill("SIGKILL");
            }
        };
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            responseFlushTimeoutMs: 200,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            onWizardExit: (c) => activeMockChild.resolveExit(c),
        });
        await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
        const p = wiz.server.address().port;
        try {
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            });
            const localBody = { deployMode: "local", gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort, confirmManualMigration: true };
            const prev = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);
            const res = await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify({ ...localBody, reviewToken: prev.reviewToken }),
            });
            await exitDone;
            const done = res.body.trim().split("\n").map((l) => JSON.parse(l)).at(-1);
            assert.equal(done.ok, false);
            assert.equal(done.wrotePersistent, true);
            assert.equal(st.envWritten, 0, "子进程中途退出后绝不得继续写部署文件");
            assert.ok(done.completedSteps.length >= 1, "应报告已完成步骤");
            assert.ok(done.pendingSteps.includes("保存部署配置文件"), "应报告未完成步骤");
            assert.equal(exitCode, 1);
        } finally {
            wiz.server.close();
        }
    }

    // 场景 7：写前目标漂移（TARGET_IDENTITY_CHANGED）与文件外部改动（DEPLOY_FILE_CHANGED）均触发清理、按条件恢复原入口并退出非零
    for (const driftKind of ["ctx", "file"]) {
        let cancelCalls = 0;
        let exitCode = null;
        let resolveExit;
        const exitP = new Promise((r) => { resolveExit = r; });
        const { adapter, st } = makeAdapter();
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            maintenance: { active: true, originalReplicas: 1 },
            responseFlushTimeoutMs: 200,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            onCancel: async () => { cancelCalls += 1; return { restored: true }; },
            onWizardExit: (c) => { exitCode = c; resolveExit(); },
        });
        await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
        const p = wiz.server.address().port;
        try {
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            });
            const localBody = { deployMode: "local", gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort };
            const prev = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);
            if (driftKind === "ctx") st.ctx = "other-cluster";
            else st.fileHash = "hash-modified-externally";
            const res = await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify({ ...localBody, reviewToken: prev.reviewToken }),
            });
            await exitP;
            assert.equal(res.status, 409);
            const data = JSON.parse(res.body);
            assert.equal(data.code, driftKind === "ctx" ? "TARGET_IDENTITY_CHANGED" : "DEPLOY_FILE_CHANGED");
            assert.equal(data.mustRestartWizard, true);
            assert.equal(data.restored, true);
            assert.equal(cancelCalls, 1);
            assert.equal(exitCode, 1);
        } finally {
            wiz.server.close();
        }
    }
});

test("任务2（修复）：可核实维护暂停与恢复（回执丢失、原副本为零、正常状态 RV 变更 vs 外部规格变更、锁释放失败与未确认停止子进程保留锁）", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-task2-cli-"));
    const lockDir = path.join(tmpDir, "locks");
    const webPort = await allocateFreeIpv4Port();
    const gwPort = await allocateFreeIpv4Port();
    const giteaPort = await allocateFreeIpv4Port();

    const makeCliAdapter = (st) => ({
        envFilePath: path.join(tmpDir, "t2.env"),
        rawEnvFile: path.join(tmpDir, "t2.env"),
        resolveProject: async () => ({
            project: "t2-cli",
            coreNs: "t2-cli-core",
            appsNs: "t2-cli-apps",
            kubeContext: "ctx-1",
            contextExplicit: true,
            clusterName: "c1",
            clusterServer: "https://127.0.0.1:6443",
            clusterUid: st.clusterUid || "uid-c1",
            coreNsExists: true,
            coreNsUid: "uid-core",
            appsNsExists: true,
            appsNsUid: "uid-apps",
            policiesState: "present",
            localEntry: { ...st.localEntry },
            effective: {
                values: {
                    APP_PROJECT: "t2-cli",
                    CORE_NAMESPACE: "t2-cli-core",
                    APPS_NAMESPACE: "t2-cli-apps",
                    DEPLOY_MODE: "local",
                    GATEWAY_PORT: String(gwPort),
                    WEB_CLIENT_PORT: String(webPort),
                    GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
                    SKIP_BUILD: "1",
                },
                sources: {},
                isSet: {},
                lockedEnv: {},
                fileEntries: [],
                ignoreDeployEnv: false,
                fileHash: "missing",
            },
        }),
        checkNodePidsLimit: async () => ({ ok: true, nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }] }),
        readSecret: async () => null,
        hasBuiltinMongoPvc: async () => false,
        inspectLocalEntry: async () => ({ ...st.localEntry }),
        scaleLocalEntry: async (_ns, replicas, opts = {}) => {
            st.scaleCalls.push({ replicas, opts });
            if (st.onScale) return st.onScale(replicas, opts);
            st.localEntry.replicas = replicas;
            st.localEntry.readyReplicas = replicas;
            st.localEntry.generation = Number(st.localEntry.generation || 1) + 1;
            st.localEntry.resourceVersion = String(Number(st.localEntry.resourceVersion || 10) + 1);
            return {
                ok: true,
                receiptVerified: true,
                uid: st.localEntry.uid,
                resourceVersion: st.localEntry.resourceVersion,
                generation: st.localEntry.generation,
                replicas,
                specFingerprint: st.localEntry.specFingerprint,
            };
        },
        inspectExisting: async () => ({
            hasAnyConfig: true,
            k8sReadFailed: false,
            deployMode: "local",
            gatewayPort: gwPort,
            webClientPort: webPort,
            giteaRegistryEntryPort: giteaPort,
            initialized: true,
            inspectFailed: false,
            hasBusinessApps: false,
            businessAppCount: 0,
            hasBuiltinMongoPvc: true,
            builtinBackupAvailable: false,
            cleanupWarnings: [],
        }),
        readK3sMirrorConfig: async () => ({ configured: true, snippet: "" }),
        writeDeployEnv: () => path.join(tmpDir, "t2.env"),
        spawnStartScript: () => (st.spawnFn ? st.spawnFn() : makeMockStartChild({ delayMs: 5 })),
    });

    const baseEnv = {
        APP_PROJECT: "t2-cli",
        DEPLOY_ENV_FILE: path.join(tmpDir, "t2.env"),
        WEB_CLIENT_PORT: String(webPort),
        GATEWAY_PORT: String(gwPort),
        GITEA_REGISTRY_ENTRY_PORT: String(giteaPort),
    };

    try {
        // 1. 回执丢失场景：scale(0) 网络超时报错但集群实际已变为 replicas=0 → 读回后绝不单凭 replicas=0 认定由本次暂停，禁止自动恢复
        {
            const st = {
                localEntry: {
                    exists: true,
                    uid: "uid-e1",
                    resourceVersion: "10",
                    generation: 3,
                    image: "nginx:1.27",
                    specFingerprint: `nginx:1.27|${webPort}|${gwPort}|${giteaPort}`,
                    projectLabel: "t2-cli",
                    replicas: 1,
                    readyReplicas: 1,
                    webPort,
                    gatewayPort: gwPort,
                    giteaPort,
                },
                scaleCalls: [],
                onScale: async () => {
                    // 模拟 apiserver 已缩为 0 但回执丢失
                    st.localEntry.replicas = 0;
                    st.localEntry.generation = 4;
                    throw new Error("i/o timeout waiting for scale response");
                },
            };
            let exitCode = null;
            let errOut = "";
            await runSetupWizardCli({
                adapter: makeCliAdapter(st),
                lockDir,
                env: baseEnv,
                confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
                stdout: { write: () => {} },
                stderr: { write: (s) => { errOut += s; } },
                exit: (c) => { exitCode = c; },
                signalTarget: new EventEmitter(),
                probePort: async () => ({ free: true }),
                waitPortFree: async () => ({ free: true }),
            });
            assert.equal(exitCode, 1);
            assert.equal(st.scaleCalls.length, 1, "回执丢失时禁止自动扩容恢复");
            assert.match(errOut, /回执丢失.*单凭副本为零不能证明由本次暂停/);
        }

        // 2. 原副本本来为 0：不提示维护、不暂停、取消后保持 replicas=0（零 scale 调用）
        {
            const st = {
                localEntry: {
                    exists: true,
                    uid: "uid-zero",
                    resourceVersion: "10",
                    generation: 2,
                    image: "nginx:1.27",
                    specFingerprint: `nginx:1.27|${webPort}|${gwPort}|${giteaPort}`,
                    projectLabel: "t2-cli",
                    replicas: 0,
                    readyReplicas: 0,
                    webPort,
                    gatewayPort: gwPort,
                    giteaPort,
                },
                scaleCalls: [],
            };
            let confirmCalled = false;
            let exitCode = null;
            let resolveExit;
            const exitP = new Promise((r) => { resolveExit = r; });
            const sigTarget = new EventEmitter();
            await runSetupWizardCli({
                adapter: makeCliAdapter(st),
                lockDir,
                env: baseEnv,
                confirmMaintenance: async () => { confirmCalled = true; return { confirmed: true, nonInteractive: false }; },
                stdout: { write: () => {} },
                stderr: { write: () => {} },
                exit: (c) => { exitCode = c; resolveExit(); },
                signalTarget: sigTarget,
                probePort: async () => ({ free: true }),
                waitPortFree: async () => ({ free: true }),
            });
            assert.equal(confirmCalled, false, "原副本为 0 不应要求暂停维护");
            sigTarget.emit("SIGINT");
            await exitP;
            assert.equal(exitCode, 0);
            assert.equal(st.scaleCalls.length, 0, "原先已停必须保持停止");
        }

        // 3. 区分正常状态 RV 更新（允许带最新 RV 恢复）与外部规格变更（generation/image 变化禁止恢复并退出 1）
        {
            const st = {
                localEntry: {
                    exists: true,
                    uid: "uid-rv",
                    resourceVersion: "20",
                    generation: 5,
                    image: "nginx:1.27",
                    specFingerprint: `nginx:1.27|${webPort}|${gwPort}|${giteaPort}`,
                    projectLabel: "t2-cli",
                    replicas: 2,
                    readyReplicas: 2,
                    webPort,
                    gatewayPort: gwPort,
                    giteaPort,
                },
                scaleCalls: [],
            };
            let exitCode = null;
            let resolveExit;
            const exitP = new Promise((r) => { resolveExit = r; });
            const sigTarget = new EventEmitter();
            await runSetupWizardCli({
                adapter: makeCliAdapter(st),
                lockDir,
                env: baseEnv,
                confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
                stdout: { write: () => {} },
                stderr: { write: () => {} },
                exit: (c) => { exitCode = c; resolveExit(); },
                signalTarget: sigTarget,
                probePort: async () => ({ free: true }),
                waitPortFree: async () => ({ free: true }),
            });
            // 模拟 Pod 退场导致 status 刷新（仅 resourceVersion 增长，generation 与 specFingerprint 不变）
            st.localEntry.resourceVersion = "99";
            sigTarget.emit("SIGINT");
            await exitP;
            assert.equal(exitCode, 0, "正常状态 RV 更新应允许按最新 RV 恢复");
            assert.equal(st.scaleCalls.length, 2);
            assert.equal(st.scaleCalls[0].opts.resourceVersion, "20");
            assert.equal(st.scaleCalls[0].opts.currentReplicas, 2);
            assert.equal(st.scaleCalls[1].replicas, 2);
            assert.equal(st.scaleCalls[1].opts.resourceVersion, "99", "恢复必须带上最新核实的 resourceVersion 前提");
            assert.equal(st.scaleCalls[1].opts.currentReplicas, 0);
        }

        // 4. 外部规格变更（generation 增长且镜像变更）→ 拒绝自动恢复且非零退出
        {
            const st = {
                localEntry: {
                    exists: true,
                    uid: "uid-spec",
                    resourceVersion: "30",
                    generation: 5,
                    image: "nginx:1.27",
                    specFingerprint: `nginx:1.27|${webPort}|${gwPort}|${giteaPort}`,
                    projectLabel: "t2-cli",
                    replicas: 1,
                    readyReplicas: 1,
                    webPort,
                    gatewayPort: gwPort,
                    giteaPort,
                },
                scaleCalls: [],
            };
            let exitCode = null;
            let resolveExit;
            const exitP = new Promise((r) => { resolveExit = r; });
            const sigTarget = new EventEmitter();
            let errOut = "";
            await runSetupWizardCli({
                adapter: makeCliAdapter(st),
                lockDir,
                env: baseEnv,
                confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
                stdout: { write: () => {} },
                stderr: { write: (s) => { errOut += s; } },
                exit: (c) => { exitCode = c; resolveExit(); },
                signalTarget: sigTarget,
                probePort: async () => ({ free: true }),
                waitPortFree: async () => ({ free: true }),
            });
            st.localEntry.generation = 7;
            st.localEntry.specFingerprint = `nginx:1.28|${webPort}|${gwPort}|${giteaPort}`;
            sigTarget.emit("SIGINT");
            await exitP;
            assert.equal(exitCode, 1);
            assert.equal(st.scaleCalls.length, 1, "外部规格变更后禁止自动恢复");
            assert.match(errOut, /规格代次发生外部变更.*停止自动恢复/);
        }

        // 5. 规则 9：无法确认子进程停止 → 阻止自动恢复、保留互斥锁、退出码 1
        {
            const st = {
                localEntry: {
                    exists: true,
                    uid: "uid-stubborn",
                    resourceVersion: "40",
                    generation: 2,
                    image: "nginx:1.27",
                    specFingerprint: `nginx:1.27|${webPort}|${gwPort}|${giteaPort}`,
                    projectLabel: "t2-cli",
                    replicas: 1,
                    readyReplicas: 1,
                    webPort,
                    gatewayPort: gwPort,
                    giteaPort,
                },
                scaleCalls: [],
                spawnFn: () => {
                    // 构造拒绝响应 SIGTERM/SIGKILL 且永不触发 close 的顽固假子进程
                    const stubborn = new EventEmitter();
                    stubborn.pid = 999999;
                    stubborn.stdout = new PassThrough();
                    stubborn.stderr = new PassThrough();
                    stubborn.stdio = [null, stubborn.stdout, stubborn.stderr, new PassThrough(), new PassThrough()];
                    stubborn.exitCode = null;
                    stubborn.signalCode = null;
                    stubborn.kill = () => {};
                    return stubborn;
                },
            };
            let exitCode = null;
            let resolveExit;
            const exitP = new Promise((r) => { resolveExit = r; });
            let releaseCalled = false;
            let errOut = "";
            const sigTarget = new EventEmitter();
            const cli = await runSetupWizardCli({
                adapter: makeCliAdapter(st),
                lockDir,
                env: baseEnv,
                childTerminateTimeoutMs: 60,
                responseFlushTimeoutMs: 100,
                confirmMaintenance: async () => ({ confirmed: true, nonInteractive: false }),
                acquireLock: async () => ({ lockPath: path.join(lockDir, "fake.lock"), lockDir, token: "tok-9" }),
                releaseLock: async () => { releaseCalled = true; return { ok: true }; },
                stdout: { write: () => {} },
                stderr: { write: (s) => { errOut += s; } },
                exit: (c) => { exitCode = c; resolveExit(); },
                signalTarget: sigTarget,
                probePort: async () => ({ free: true }),
                waitPortFree: async () => ({ free: true }),
            });
            const p = cli.actualPort;
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": cli.wizard.token },
            });
            const localBody = { deployMode: "local", gatewayPort: gwPort, giteaRegistryEntryPort: giteaPort };
            const prev = JSON.parse((await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/check-apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": cli.wizard.token, "Content-Type": "application/json" },
                body: JSON.stringify(localBody),
            })).body);
            const applyP = rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/apply",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": cli.wizard.token, "Content-Type": "application/json" },
                body: JSON.stringify({ ...localBody, reviewToken: prev.reviewToken }),
            });
            await new Promise((r) => setTimeout(r, 30));
            const cancelRes = await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath: "/api/cancel",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": cli.wizard.token, "Content-Type": "application/json" },
                body: "{}",
            });
            await Promise.all([applyP, exitP]);
            assert.equal(cancelRes.status, 500);
            assert.equal(JSON.parse(cancelRes.body).childStopUnverified, true);
            assert.equal(st.scaleCalls.length, 1, "未确认子进程停止时绝不能自动恢复");
            assert.equal(releaseCalled, false, "未确认子进程停止时必须保留项目互斥锁");
            assert.equal(exitCode, 1);
            assert.match(errOut, /已保留项目互斥锁/);
        }

        // 6. 锁释放失败时必须告警并以非零退出码结束
        {
            const st = {
                localEntry: { exists: false, uid: "", replicas: 0, readyReplicas: 0 },
                scaleCalls: [],
            };
            let exitCode = null;
            let resolveExit;
            const exitP = new Promise((r) => { resolveExit = r; });
            let errOut = "";
            const sigTarget = new EventEmitter();
            await runSetupWizardCli({
                adapter: makeCliAdapter(st),
                lockDir,
                env: baseEnv,
                acquireLock: async () => ({ lockPath: path.join(lockDir, "ro.lock"), lockDir, token: "tok-ro" }),
                releaseLock: async () => ({ ok: false, error: "EACCES: permission denied" }),
                stdout: { write: () => {} },
                stderr: { write: (s) => { errOut += s; } },
                exit: (c) => { exitCode = c; resolveExit(); },
                signalTarget: sigTarget,
                probePort: async () => ({ free: true }),
                waitPortFree: async () => ({ free: true }),
            });
            sigTarget.emit("SIGINT");
            await exitP;
            assert.equal(exitCode, 1, "锁释放失败时不得静默返回 0");
            assert.match(errOut, /释放项目互斥锁失败.*EACCES/);
        }
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("任务3（修复）：双依赖联合核实、混杂与矛盾阻断、纯外部转内置证据、切回离线/卷UID/后端/认证阻断、内测不抵扣外测、确认漂移与写到一半中断", async () => {
    const coreNs = "t3-core";
    const project = "t3";
    const localTarget = validateSetupInput({ deployMode: "local" });
    const extTarget = validateSetupInput({
        deployMode: "external-local",
        mongo: { host: "10.0.0.10", port: 27017, authdb: "admin", name: "skynet_agent", username: "root", password: "pw", egressCidrs: "10.0.0.10" },
        gitea: { url: "https://git.corp.example:3000", org: "skynet-apps", registryHost: "git.corp.example:3000", username: "admin", password: "pw", egressCidrs: "10.0.0.20" },
    });

    const makeFullBuiltinState = (overrides = {}) => ({
        activeMongoMeta: { exists: true, uid: "uid-am", resourceVersion: "10", labels: {}, annotations: {} },
        activeGiteaMeta: { exists: true, uid: "uid-ag", resourceVersion: "11", labels: {}, annotations: {} },
        mongoBackupMeta: {
            exists: true,
            uid: "uid-bm",
            resourceVersion: "20",
            labels: {},
            annotations: {
                [BACKUP_ANNOTATION_KEYS.project]: project,
                [BACKUP_ANNOTATION_KEYS.pvcName]: "mongo-data-mongodb-0",
                [BACKUP_ANNOTATION_KEYS.pvcUid]: "pvc-uid-m1",
                [BACKUP_ANNOTATION_KEYS.initialized]: "1",
            },
        },
        giteaBackupMeta: {
            exists: true,
            uid: "uid-bg",
            resourceVersion: "21",
            labels: {},
            annotations: {
                [BACKUP_ANNOTATION_KEYS.project]: project,
                [BACKUP_ANNOTATION_KEYS.pvcName]: "gitea-data-gitea-0",
                [BACKUP_ANNOTATION_KEYS.pvcUid]: "pvc-uid-g1",
                [BACKUP_ANNOTATION_KEYS.initialized]: "1",
            },
        },
        mongoBackupData: { host: `mongodb.${coreNs}.svc`, port: "27017", username: "root", password: "m-backup-pass", authdb: "admin", name: "skynet_agent" },
        giteaBackupData: { url: `http://gitea.${coreNs}.svc:3000`, org: "skynet-apps", registry_host: `gitea.${coreNs}.svc:3000`, insecure: "1", username: "skynet-admin", password: "g-backup-pass" },
        mongoPvc: { exists: true, name: "mongo-data-mongodb-0", uid: "pvc-uid-m1", resourceVersion: "30", phase: "Bound", volumeName: "pv-m" },
        giteaPvc: { exists: true, name: "gitea-data-gitea-0", uid: "pvc-uid-g1", resourceVersion: "31", phase: "Bound", volumeName: "pv-g" },
        anyMongoPvc: true,
        anyGiteaPvc: true,
        mongoSts: { exists: true, uid: "sts-m", replicas: 1, readyReplicas: 1, pvcTemplateName: "mongo-data" },
        giteaSts: { exists: true, uid: "sts-g", replicas: 1, readyReplicas: 1, pvcTemplateName: "gitea-data" },
        mongoPod: { exists: true, name: "mongodb-0", uid: "pod-uid-m0", phase: "Running", ready: true, mountedPvcName: "mongo-data-mongodb-0" },
        giteaPod: { exists: true, name: "gitea-0", uid: "pod-uid-g0", phase: "Running", ready: true, mountedPvcName: "gitea-data-gitea-0" },
        mongoSvc: { exists: true, uid: "svc-m", endpointPodUids: ["pod-uid-m0"] },
        giteaSvc: { exists: true, uid: "svc-g", endpointPodUids: ["pod-uid-g0"] },
        ...overrides,
    });

    // 1. 数据库矛盾状态：无初始化标记但有业务应用 / 已有账号但缺超管 → 均直接阻断
    const appWithoutBootstrap = evaluateRerunGuard({
        existing: { hasAnyConfig: true, deployMode: "external-local", initialized: false, hasSuperAdmin: false, hasBusinessApps: true, businessAppCount: 2, gitea: { registryHost: "git.corp.example:3000", org: "skynet-apps" } },
        target: extTarget,
        coreNs,
        project,
    });
    assert.equal(appWithoutBootstrap.allowed, false);
    assert.equal(appWithoutBootstrap.code, "DB_STATE_CONTRADICTION");

    const acctWithoutSuper = evaluateRerunGuard({
        existing: { hasAnyConfig: true, deployMode: "external-local", initialized: false, hasSuperAdmin: false, accountCount: 1, hasAccounts: true, businessAppCount: 0, gitea: { registryHost: "git.corp.example:3000", org: "skynet-apps" } },
        target: extTarget,
        coreNs,
        project,
    });
    assert.equal(acctWithoutSuper.allowed, false);
    assert.equal(acctWithoutSuper.code, "DB_STATE_CONTRADICTION");

    // 2. 已有业务应用但原镜像仓或组织缺失 → 优先阻断 GITEA_IDENTITY_LOCKED
    const missingOldReg = evaluateRerunGuard({
        existing: { hasAnyConfig: true, deployMode: "external-local", initialized: true, hasSuperAdmin: true, businessAppCount: 1, gitea: { registryHost: "", org: "skynet-apps" } },
        target: extTarget,
        coreNs,
        project,
    });
    assert.equal(missingOldReg.allowed, false);
    assert.equal(missingOldReg.code, "GITEA_IDENTITY_LOCKED");

    // 3. 孤立 Gitea 卷或孤立备份 Secret → inspectExisting 标记 mixedState，绝不当首次安装
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-t3-"));
    try {
        const envFile = path.join(tmpDir, "t3.env");
        fs.writeFileSync(envFile, "DEPLOY_MODE=local\nAPP_PROJECT=t3\n", "utf8");
        const isolatedGiteaAdapter = createK8sAdapter({
            deployEnvFile: envFile,
            kctl: async (args) => {
                if (args.includes("pvc") && args.includes("-l") && args.includes("skynet.io/component=gitea")) {
                    return { stdout: "persistentvolumeclaim/gitea-data-gitea-0\n", stderr: "" };
                }
                if (args.includes("--ignore-not-found")) return { stdout: "", stderr: "" };
                throw new Error(`unexpected: ${args.join(" ")}`);
            },
        });
        const isoInspect = await isolatedGiteaAdapter.inspectExisting({ project, coreNs });
        assert.equal(isoInspect.hasAnyConfig, true);
        assert.equal(isoInspect.hasBuiltinGiteaPvc, true);
        assert.equal(isoInspect.mixedState, true);
        const isoGuard = evaluateRerunGuard({ existing: isoInspect, target: localTarget, coreNs, project });
        assert.equal(isoGuard.allowed, false);
        assert.equal(isoGuard.code, "MIXED_CLUSTER_STATE");

        // 4. 外部切回保留内置：逐项测试离线、缺一份备份、缺卷 UID 注解、同名卷重建（UID 不匹配）、Pod 错挂载、Service 错后端
        const baseExt = {
            hasAnyConfig: true,
            k8sReadFailed: false,
            mixedState: false,
            deployMode: "external-local",
            initialized: true,
            hasSuperAdmin: true,
            accountCount: 2,
            hasAccounts: true,
            businessAppCount: 0,
            hasBusinessApps: false,
            mongo: { host: "10.0.0.10", port: 27017, authdb: "admin", name: "skynet_agent", username: "root", egressCidrs: ["10.0.0.10/32"] },
            gitea: { url: "https://git.corp.example:3000", org: "skynet-apps", registryHost: "git.corp.example:3000", egressCidrs: ["10.0.0.20/32"] },
        };
        const switchbackBlockCases = [
            {
                name: "内置 Gitea 离线",
                bs: makeFullBuiltinState({ giteaSts: { exists: false, replicas: 0 }, giteaPod: { exists: false, ready: false } }),
                expectCode: "BUILTIN_SERVICES_OFFLINE",
            },
            {
                name: "缺少 Gitea 备份 Secret",
                bs: makeFullBuiltinState({ giteaBackupMeta: { exists: false }, giteaBackupData: null }),
                expectCode: "BUILTIN_BACKUP_MISSING",
            },
            {
                name: "备份缺少原卷 UID 注解（禁止自动补证）",
                bs: makeFullBuiltinState({
                    mongoBackupMeta: { exists: true, uid: "uid-bm", resourceVersion: "20", labels: {}, annotations: {} },
                }),
                expectCode: "BUILTIN_BACKUP_IDENTITY_MISSING",
            },
            {
                name: "同名卷重建导致 PVC UID 不匹配",
                bs: makeFullBuiltinState({
                    giteaPvc: { exists: true, name: "gitea-data-gitea-0", uid: "pvc-uid-recreated-999", resourceVersion: "99", phase: "Bound", volumeName: "pv-new" },
                }),
                expectCode: "BUILTIN_PVC_UID_MISMATCH",
            },
            {
                name: "Pod 未挂载预期 PVC",
                bs: makeFullBuiltinState({
                    mongoPod: { exists: true, name: "mongodb-0", uid: "pod-uid-m0", phase: "Running", ready: true, mountedPvcName: "other-pvc" },
                }),
                expectCode: "BUILTIN_POD_PVC_MISMATCH",
            },
            {
                name: "Service Endpoints 指向错误后端 Pod",
                bs: makeFullBuiltinState({
                    giteaSvc: { exists: true, uid: "svc-g", endpointPodUids: ["pod-uid-rogue"] },
                }),
                expectCode: "BUILTIN_SERVICE_BACKEND_MISMATCH",
            },
        ];
        for (const c of switchbackBlockCases) {
            const sb = evaluateBuiltinSwitchbackReadiness({ existing: { ...baseExt, builtinState: c.bs }, project, coreNs });
            assert.equal(sb.blocked, true, `${c.name} 必须阻断`);
            assert.equal(sb.code, c.expectCode, `${c.name} 阻断码应为 ${c.expectCode}，实际 ${sb.code}`);
        }

        // 5. 纯外部转首次内置：源端已初始化或有账号或不可达时阻断；仅全证清白且无内置卷/备份才允许
        const blockedPureExtInit = evaluateBuiltinSwitchbackReadiness({
            existing: {
                ...baseExt,
                initialized: true,
                builtinState: makeFullBuiltinState({
                    mongoBackupMeta: { exists: false },
                    giteaBackupMeta: { exists: false },
                    mongoPvc: { exists: false },
                    giteaPvc: { exists: false },
                    anyMongoPvc: false,
                    anyGiteaPvc: false,
                }),
            },
            project,
            coreNs,
        });
        assert.equal(blockedPureExtInit.blocked, true);
        assert.equal(blockedPureExtInit.code, "PURE_EXTERNAL_TO_BUILTIN_BLOCKED");

        // 6. 双方均未初始化但内置卷存在残留仓库 → 阻断 BUILTIN_RESIDUAL_DATA_UNCERTAIN
        const residualGuard = evaluateRerunGuard({
            existing: {
                ...baseExt,
                initialized: false,
                hasSuperAdmin: false,
                accountCount: 0,
                hasAccounts: false,
                builtinState: makeFullBuiltinState(),
            },
            target: localTarget,
            coreNs,
            project,
            mongoProbe: { ok: true, hasBootstrap: false, hasSuperAdmin: false, accountCount: 0, hasAccounts: false, businessAppCount: 0 },
            giteaProbe: { ok: true, orgExists: true, orgPrivate: true, hasRepos: true, ociOk: true },
            confirmManualMigration: true,
        });
        assert.equal(residualGuard.allowed, false);
        assert.equal(residualGuard.code, "BUILTIN_RESIDUAL_DATA_UNCERTAIN");

        // 7. 内置验证结果不可抵扣外部权限实测 + 确认后修改备份/卷 RV 使旧确认在 READY_FOR_WRITE 失效（零写入）
        const liveBs = makeFullBuiltinState();
        let giteaVerifyOk = true;
        let writeCount = 0;
        const t3Adapter = {
            envFilePath: envFile,
            rawEnvFile: envFile,
            resolveProject: async () => ({
                project,
                coreNs,
                appsNs: "t3-apps",
                kubeContext: "ctx-1",
                clusterUid: "uid-c1",
                coreNsExists: true,
                coreNsUid: "uid-core",
                appsNsExists: true,
                appsNsUid: "uid-apps",
                policiesState: "present",
                effective: {
                    values: {
                        APP_PROJECT: project,
                        CORE_NAMESPACE: coreNs,
                        APPS_NAMESPACE: "t3-apps",
                        DEPLOY_MODE: "external-local",
                        GATEWAY_PORT: "18787",
                        WEB_CLIENT_PORT: "18788",
                        GITEA_REGISTRY_ENTRY_PORT: "18790",
                        SKIP_BUILD: "1",
                    },
                    sources: {},
                    isSet: {},
                    lockedEnv: {},
                    fileEntries: [],
                    ignoreDeployEnv: false,
                    fileHash: "h-t3",
                },
            }),
            checkNodePidsLimit: async () => ({ ok: true, nodes: [{ name: "n1", podPidsLimit: 2048, ok: true }] }),
            readK3sMirrorConfig: async () => ({ configured: true, snippet: "" }),
            inspectExisting: async () => ({
                ...baseExt,
                builtinBackupAvailable: true,
                builtinGiteaBackupAvailable: true,
                hasBuiltinMongoPvc: true,
                hasBuiltinGiteaPvc: true,
                builtinState: JSON.parse(JSON.stringify(liveBs)),
                builtinSwitchback: evaluateBuiltinSwitchbackReadiness({
                    existing: { ...baseExt, builtinState: liveBs },
                    project,
                    coreNs,
                }),
            }),
            probeMongo: async () => ({
                ok: true,
                hasBootstrap: true,
                hasSuperAdmin: true,
                accountCount: 2,
                hasAccounts: true,
                businessAppCount: 0,
                hasBusinessApps: false,
                cleanupWarnings: [],
            }),
            probeBuiltinGitea: async () =>
                giteaVerifyOk
                    ? { ok: true, basicChecked: true, orgExists: true, orgPrivate: true, hasRepos: false, ociOk: true, message: "ok" }
                    : { ok: false, message: "内置 Gitea 管理员认证失败（HTTP 401）" },
            writeSecretConditional: async () => {
                writeCount += 1;
                return { uid: "u", resourceVersion: "99", annotations: {} };
            },
            writeDeployEnv: () => {
                writeCount += 1;
                return envFile;
            },
            spawnStartScript: () => makeMockStartChild({ delayMs: 5 }),
        };

        const wiz = createWizardServer({
            adapter: t3Adapter,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({ ok: true, authStatus: "open", hostVersion: { version: "0.21.3", build: "b1" }, ipv6: { conflict: false } }),
        });
        await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
        const p = wiz.server.address().port;
        const post = async (reqPath, data) => {
            const r = await rawLoopbackRequest({
                port: p,
                method: "POST",
                reqPath,
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token, "Content-Type": "application/json" },
                body: JSON.stringify(data),
            });
            return { status: r.status, body: r.body };
        };
        try {
            // 先完成首屏状态加载，再执行内置双端只读验证
            assert.equal(
                (
                    await rawLoopbackRequest({
                        port: p,
                        method: "GET",
                        reqPath: "/api/status",
                        headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
                    })
                ).status,
                200,
            );
            assert.equal(JSON.parse((await post("/api/test-mongo", { targetKind: "builtin" })).body).ok, true);
            assert.equal(JSON.parse((await post("/api/test-gitea", { targetKind: "builtin" })).body).ok, true);

            // 试图拿内置验证抵扣 external-local 外部权限实测 → 必须被 MONGO_PROBE_REQUIRED 拦截
            const crossModePrev = JSON.parse((await post("/api/check-apply", {
                deployMode: "external-local",
                mongo: { host: "10.0.0.10", port: 27017, authdb: "admin", name: "skynet_agent", username: "root", password: "pw", egressCidrs: "10.0.0.10" },
                gitea: { url: "https://git.corp.example:3000", org: "skynet-apps", registryHost: "git.corp.example:3000", username: "admin", password: "pw", egressCidrs: "10.0.0.20" },
                confirmManualMigration: true,
            })).body);
            assert.equal(crossModePrev.guard.allowed, false);
            assert.equal(crossModePrev.guard.code, "MONGO_PROBE_REQUIRED", "内置只读验证结果绝不可抵扣外部权限实测");

            // 内置切回预览通过
            const localPrev = JSON.parse((await post("/api/check-apply", {
                deployMode: "local",
                confirmManualMigration: true,
            })).body);
            assert.equal(localPrev.guard.allowed, true);

            // 提交前备份 Secret RV 发生变更 → READY_FOR_WRITE 复核检测到 stateDigest 变化立即中止且零写入
            liveBs.giteaBackupMeta.resourceVersion = "22-rotated";
            const driftedApply = await post("/api/apply", {
                deployMode: "local",
                confirmManualMigration: true,
                reviewToken: localPrev.reviewToken,
            });
            const driftedDone = driftedApply.body.trim().split("\n").map((l) => JSON.parse(l)).at(-1);
            assert.equal(driftedDone.ok, false);
            assert.equal(driftedDone.code, "PREVIEW_STALE");
            assert.equal(driftedDone.wrotePersistent, false);
            assert.equal(writeCount, 0, "卷或备份变更后旧确认必须失效且零写入");

            // 内置 Gitea 认证失败时切回必阻断
            giteaVerifyOk = false;
            await rawLoopbackRequest({
                port: p,
                method: "GET",
                reqPath: "/api/status?refresh=1",
                headers: { Host: `127.0.0.1:${p}`, "X-Setup-Token": wiz.token },
            });
            const badGitea = JSON.parse((await post("/api/test-gitea", { targetKind: "builtin" })).body);
            assert.equal(badGitea.ok, false);
            assert.match(badGitea.message, /认证失败/);
        } finally {
            wiz.server.close();
        }

        // 8. buildBuiltinGiteaProbeScript：确认脚本文本绝不含明文凭据，且 parseBuiltinGiteaProbeOutput 正确解析成功与失败 JSON
        const giteaScript = buildBuiltinGiteaProbeScript();
        assert.ok(giteaScript.includes("read -r GITEA_PASS"), "凭据只能通过 stdin 读入");
        assert.ok(giteaScript.includes("curl -sS --max-time 10 -K"), "必须使用 curl -K 避免命令行暴露凭据");
        const parsedOk = parseBuiltinGiteaProbeOutput(`noise\n${PROBE_JSON_MARKER}{"ok":true,"basicChecked":true,"orgExists":true,"orgPrivate":true,"hasRepos":false,"ociOk":true}\n`);
        assert.equal(parsedOk.ok, true);
        assert.equal(parsedOk.ociOk, true);
        const parsedFail = parseBuiltinGiteaProbeOutput(`${PROBE_JSON_MARKER}{"ok":false,"error":"HTTP 401"}\n`);
        assert.equal(parsedFail.ok, false);
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("任务4（修复）：主动重检失败作废缓存与旧确认、迟到探测被旧代次丢弃、可编辑端口增量检测与纯计算预览零联网", async () => {
    let inspectCalls = 0;
    let pidsCalls = 0;
    let resolveCalls = 0;
    let probedPorts = [];
    let busyPorts = new Set([28787]);
    let failInspect = false;
    let pidsOk = true;
    let releaseSlowMongo = null;

    const adapter = {
        envFilePath: path.join(REPO_ROOT, "server/.deploy.env"),
        rawEnvFile: "server/.deploy.env",
        resolveProject: async () => {
            resolveCalls += 1;
            return {
                project: "t4-pure",
                coreNs: "t4-pure-core",
                appsNs: "t4-pure-apps",
                kubeContext: "ctx-t4",
                clusterUid: "uid-t4",
                coreNsExists: true,
                coreNsUid: "uid-core-t4",
                appsNsExists: true,
                appsNsUid: "uid-apps-t4",
                policiesState: "present",
                effective: {
                    values: {
                        APP_PROJECT: "t4-pure",
                        CORE_NAMESPACE: "t4-pure-core",
                        APPS_NAMESPACE: "t4-pure-apps",
                        DEPLOY_MODE: "local",
                        GATEWAY_PORT: "18787",
                        WEB_CLIENT_PORT: "18788",
                        GITEA_REGISTRY_ENTRY_PORT: "18790",
                        SKIP_BUILD: "1",
                    },
                    sources: { GATEWAY_PORT: "default", GITEA_REGISTRY_ENTRY_PORT: "default" },
                    isSet: {},
                    lockedEnv: {},
                    fileEntries: [],
                    ignoreDeployEnv: false,
                    fileHash: "h-t4",
                },
            };
        },
        checkNodePidsLimit: async () => {
            pidsCalls += 1;
            return { ok: pidsOk, nodes: [{ name: "n1", podPidsLimit: pidsOk ? 2048 : -1, ok: pidsOk }] };
        },
        inspectExisting: async () => {
            inspectCalls += 1;
            if (failInspect) throw new Error("apiserver temporarily unavailable");
            return {
                hasAnyConfig: false,
                k8sReadFailed: false,
                mixedState: false,
                deployMode: "local",
                gatewayPort: null,
                webClientPort: null,
                giteaRegistryEntryPort: null,
                initialized: false,
                inspectFailed: false,
                hasBusinessApps: false,
                businessAppCount: 0,
                cleanupWarnings: [],
                mongo: null,
                gitea: null,
            };
        },
        probeMongo: async () => {
            if (releaseSlowMongo) {
                await new Promise((r) => {
                    releaseSlowMongo.started();
                    releaseSlowMongo.done = r;
                });
            }
            return { ok: true, hasBootstrap: false, hasSuperAdmin: false, businessAppCount: 0, cleanupWarnings: [] };
        },
        readK3sMirrorConfig: async () => ({ configured: true, snippet: "" }),
        writeDeployEnv: () => path.join(REPO_ROOT, "server/.deploy.env"),
        spawnStartScript: () => makeMockStartChild({ delayMs: 5 }),
    };

    const wiz = createWizardServer({
        adapter,
        port: 18788,
        testGitea: async () => ({ ok: true, message: "ok" }),
        probePort: async (p) => {
            probedPorts.push(Number(p));
            return busyPorts.has(Number(p)) ? { free: false, code: "EADDRINUSE" } : { free: true };
        },
        waitPortFree: async () => ({ free: true }),
    });
    await new Promise((r) => wiz.server.listen(0, "127.0.0.1", r));
    const port = wiz.server.address().port;
    const req = async (method, p, body) => {
        const res = await rawLoopbackRequest({
            port,
            method,
            reqPath: p,
            headers: {
                Host: `127.0.0.1:${port}`,
                Origin: `http://127.0.0.1:${port}`,
                "X-Setup-Token": wiz.token,
                ...(body !== undefined ? { "Content-Type": "application/json" } : {}),
            },
            body: body !== undefined ? JSON.stringify(body) : undefined,
        });
        return { status: res.status, data: JSON.parse(res.body) };
    };

    try {
        // 1. 未加载 /api/status 前直接调用 /api/check-apply 必拒 409 STATUS_REQUIRED，且零联网/零端口探测
        const earlyPrev = await req("POST", "/api/check-apply", { deployMode: "local" });
        assert.equal(earlyPrev.status, 409);
        assert.equal(earlyPrev.data.code, "STATUS_REQUIRED");
        assert.equal(inspectCalls, 0);
        assert.equal(probedPorts.length, 0);

        // 2. 首屏 GET /api/status 检查初始端口；随后 /api/check-apply 纯计算零 resolve/inspect/pids/probePort
        const st1 = await req("GET", "/api/status");
        assert.equal(st1.status, 200);
        assert.equal(inspectCalls, 1);
        const snapResolve = resolveCalls;
        const snapInspect = inspectCalls;
        const snapPids = pidsCalls;
        probedPorts = [];

        const purePrev = await req("POST", "/api/check-apply", {
            deployMode: "local",
            gatewayPort: 18787,
            giteaRegistryEntryPort: 18790,
        });
        assert.equal(purePrev.status, 200);
        assert.equal(purePrev.data.guard.allowed, true);
        assert.ok(purePrev.data.reviewToken);
        assert.equal(resolveCalls, snapResolve, "预览不得调用 resolveProject");
        assert.equal(inspectCalls, snapInspect, "预览不得调用 inspectExisting");
        assert.equal(pidsCalls, snapPids, "预览不得调用 checkNodePidsLimit");
        assert.deepEqual(probedPorts, [], "预览不得调用 probePort");

        // 3. 改动可编辑端口但未执行 checkPorts=1 → 预览拒发 reviewToken（PORT_CHECK_REQUIRED），且不复用其他端口结果
        const uncheckedPrev = await req("POST", "/api/check-apply", {
            deployMode: "local",
            gatewayPort: 28787,
            giteaRegistryEntryPort: 18790,
        });
        assert.equal(uncheckedPrev.status, 200);
        assert.equal(uncheckedPrev.data.guard.allowed, false);
        assert.equal(uncheckedPrev.data.guard.code, "PORT_CHECK_REQUIRED");
        assert.equal(uncheckedPrev.data.reviewToken, "", "硬性阻断绝不发放提交许可");
        assert.deepEqual(probedPorts, [], "预览阶段绝不隐式探测端口");

        // 4. GET /api/status?checkPorts=1 仅检测变动端口 28787，不重查未变端口 18790，也不重跑 inspectExisting
        const chkBusy = await req("GET", "/api/status?checkPorts=1&gatewayPort=28787&giteaRegistryEntryPort=18790");
        assert.equal(chkBusy.status, 200);
        assert.equal(chkBusy.data.ok, false);
        assert.deepEqual(probedPorts, [28787], "仅检测变动端口 28787，不重测已空闲的 18790");
        assert.equal(inspectCalls, snapInspect, "checkPorts=1 不得重跑整套环境检查");

        // 冲突端口直接进预览仍被 PORT_CONFLICT 拦截且 reviewToken 为空、零 probePort
        probedPorts = [];
        const conflictPrev = await req("POST", "/api/check-apply", {
            deployMode: "local",
            gatewayPort: 28787,
            giteaRegistryEntryPort: 18790,
        });
        assert.equal(conflictPrev.data.guard.allowed, false);
        assert.equal(conflictPrev.data.guard.code, "PORT_CONFLICT");
        assert.equal(conflictPrev.data.reviewToken, "");
        assert.deepEqual(probedPorts, []);

        // 改为空闲端口 29787 并通过 checkPorts=1，预览纯计算通过且发放 reviewToken
        const chkFree = await req("GET", "/api/status?checkPorts=1&gatewayPort=29787&giteaRegistryEntryPort=18790");
        assert.equal(chkFree.status, 200);
        assert.equal(chkFree.data.ok, true);
        assert.deepEqual(probedPorts, [29787]);
        probedPorts = [];
        const freePrev = await req("POST", "/api/check-apply", {
            deployMode: "local",
            gatewayPort: 29787,
            giteaRegistryEntryPort: 18790,
        });
        assert.equal(freePrev.data.guard.allowed, true);
        assert.ok(freePrev.data.reviewToken);
        assert.deepEqual(probedPorts, []);

        // 5. 发起慢外部探测，期间触发 refresh=1 且失败 → 同步作废旧缓存与旧 reviewToken，迟到探测完成后也不得写入缓存
        let startedSlow;
        const slowStartedP = new Promise((r) => { startedSlow = r; });
        releaseSlowMongo = { started: startedSlow, done: null };
        const slowMongoReq = req("POST", "/api/test-mongo", {
            mongo: {
                host: "10.0.0.10",
                port: 27017,
                authdb: "admin",
                name: "skynet_agent",
                username: "root",
                password: "pw",
                egressCidrs: "10.0.0.10",
            },
        });
        await slowStartedP;

        failInspect = true;
        const failedRefresh = await req("GET", "/api/status?refresh=1");
        assert.equal(failedRefresh.status, 400);

        // 重检失败后：/api/check-apply 返回 409 STATUS_REQUIRED，旧 reviewToken 提交返回 409 REVIEW_REQUIRED
        const prevAfterFail = await req("POST", "/api/check-apply", {
            deployMode: "local",
            gatewayPort: 29787,
            giteaRegistryEntryPort: 18790,
        });
        assert.equal(prevAfterFail.status, 409);
        assert.equal(prevAfterFail.data.code, "STATUS_REQUIRED");

        // 探测未结束时提交返回 409 PROBE_IN_PROGRESS
        const applyWhileProbe = await req("POST", "/api/apply", {
            deployMode: "local",
            gatewayPort: 29787,
            giteaRegistryEntryPort: 18790,
            reviewToken: freePrev.data.reviewToken,
        });
        assert.equal(applyWhileProbe.status, 409);
        assert.equal(applyWhileProbe.data.code, "PROBE_IN_PROGRESS");

        // 放行迟到的慢探测：此时重检仍处于失败态，旧 reviewToken 必须返回 409 REVIEW_REQUIRED 且无法预览
        releaseSlowMongo.done();
        releaseSlowMongo = null;
        assert.equal((await slowMongoReq).data.ok, true);

        const applyOldToken = await req("POST", "/api/apply", {
            deployMode: "local",
            gatewayPort: 29787,
            giteaRegistryEntryPort: 18790,
            reviewToken: freePrev.data.reviewToken,
        });
        assert.equal(applyOldToken.status, 409);
        assert.equal(applyOldToken.data.code, "REVIEW_REQUIRED");

        // 恢复正常重检，旧代次的 mongo 探测绝不能在新代次生效
        failInspect = false;
        const stRecovered = await req("GET", "/api/status?refresh=1");
        assert.equal(stRecovered.status, 200);
        const extPrevStale = await req("POST", "/api/check-apply", {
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
        });
        assert.equal(extPrevStale.data.guard.allowed, false);
        assert.equal(extPrevStale.data.guard.code, "MONGO_PROBE_REQUIRED", "旧代次迟到探测绝不得在新代次生效");
        assert.equal(extPrevStale.data.reviewToken, "");

        // 6. podPidsLimit 缺失（硬性阻断）绝不发放 reviewToken
        pidsOk = false;
        assert.equal((await req("GET", "/api/status?refresh=1")).status, 200);
        const pidsBlockedPrev = await req("POST", "/api/check-apply", { deployMode: "local" });
        assert.equal(pidsBlockedPrev.data.guard.allowed, false);
        assert.equal(pidsBlockedPrev.data.guard.code, "NODE_PIDS_LIMIT_MISSING");
        assert.equal(pidsBlockedPrev.data.reviewToken, "");
    } finally {
        if (releaseSlowMongo?.done) releaseSlowMongo.done();
        wiz.server.closeAllConnections?.();
        wiz.server.close();
    }
});
