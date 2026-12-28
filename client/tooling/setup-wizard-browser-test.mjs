import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import http from "node:http";
import net from "node:net";
import { PassThrough } from "node:stream";
import { chromium } from "playwright-core";
import {
    BACKUP_ANNOTATION_KEYS,
    evaluateBuiltinSwitchbackReadiness,
} from "../../deploy/setup-ui/wizard-core.mjs";
import { createWizardServer } from "../../deploy/setup-ui/server.mjs";

const TEST_TIMEOUT = 15_000;

async function allocateFreeIpv4Port() {
    return new Promise((resolve, reject) => {
        const srv = net.createServer();
        srv.once("error", reject);
        srv.listen(0, "127.0.0.1", () => {
            const p = srv.address().port;
            srv.close(() => resolve(p));
        });
    });
}

function makeMockStartChild({
    onPrepare = null,
    onBeforeHandoff = null,
    onHandoffAccepted = null,
    delayMs = 5,
    hangInPrepare = false,
} = {}) {
    const child = new EventEmitter();
    const stdout = new PassThrough();
    const stderr = new PassThrough();
    const fd3 = new PassThrough();
    const fd4 = new PassThrough();
    child.stdout = stdout;
    child.stderr = stderr;
    child.stdio = [null, stdout, stderr, fd3, fd4];
    child.pid = 77777;
    child.exitCode = null;
    child.signalCode = null;
    let finished = false;
    const finish = (code, sig = null) => {
        if (finished) return;
        finished = true;
        child.exitCode = code;
        child.signalCode = sig;
        stdout.end();
        stderr.end();
        fd3.end();
        child.emit("exit", code, sig);
        child.emit("close", code, sig);
    };
    child.kill = (sig) => {
        finish(null, sig || "SIGTERM");
        return true;
    };

    let buf = "";
    let stage = 1;
    fd4.on("data", (chunk) => {
        buf += chunk.toString("utf8");
        const lines = buf.split(/\r?\n/);
        buf = lines.pop() ?? "";
        for (const raw of lines) {
            const line = raw.trim();
            if (!line) continue;
            if (line === "ABORT") {
                finish(1);
                return;
            }
            if (
                stage === 1 &&
                (line === "PROCEED_WRITE" || line.startsWith("PROCEED_WRITE "))
            ) {
                stage = 2;
                stdout.write("core manifests applied\n");
                Promise.resolve(
                    onBeforeHandoff ? onBeforeHandoff() : null,
                ).then(() => {
                    if (!finished) {
                        setTimeout(() => {
                            if (!finished) fd3.write("READY_FOR_HANDOFF\n");
                        }, delayMs);
                    }
                });
            } else if (stage === 2 && line === "PROCEED_HANDOFF") {
                stdout.write("handoff accepted\n");
                Promise.resolve(
                    onHandoffAccepted ? onHandoffAccepted() : null,
                ).then(() => {
                    if (!finished) setTimeout(() => finish(0), delayMs);
                });
            }
        }
    });

    if (!hangInPrepare) {
        Promise.resolve(onPrepare ? onPrepare() : null).then(() => {
            if (!finished) {
                setTimeout(() => {
                    if (!finished) {
                        stdout.write("manifests prepared\n");
                        fd3.write("READY_FOR_WRITE\n");
                    }
                }, delayMs);
            }
        });
    }
    return child;
}

function makeBaseAdapter({
    project = "wiz-browser",
    webPort,
    gwPort,
    giteaPort,
    deployMode = "local",
    lockedEnv = {},
    existingOverrides = {},
    mirrorConfigured = true,
    onResolve = null,
    onPids = null,
    onInspect = null,
    onProbeMongo = null,
    onProbeBuiltinGitea = null,
    onSpawn = null,
} = {}) {
    const coreNs = `${project}-core`;
    const appsNs = `${project}-apps`;
    return {
        envFilePath: `/tmp/${project}.env`,
        rawEnvFile: `/tmp/${project}.env`,
        resolveProject: async () => {
            if (onResolve) await onResolve();
            return {
                project,
                coreNs,
                appsNs,
                kubeContext: "ctx-browser-test",
                contextExplicit: true,
                clusterName: "cluster-browser-test",
                clusterServer: "https://127.0.0.1:6443",
                clusterUid: "uid-cluster-browser",
                coreNsExists: true,
                coreNsUid: "uid-core-browser",
                appsNsExists: true,
                appsNsUid: "uid-apps-browser",
                policiesState: "present",
                effective: {
                    values: {
                        APP_PROJECT: project,
                        CORE_NAMESPACE: coreNs,
                        APPS_NAMESPACE: appsNs,
                        DEPLOY_MODE: lockedEnv.DEPLOY_MODE || deployMode,
                        GATEWAY_PORT: String(lockedEnv.GATEWAY_PORT || gwPort),
                        WEB_CLIENT_PORT: String(webPort),
                        GITEA_REGISTRY_ENTRY_PORT: String(
                            lockedEnv.GITEA_REGISTRY_ENTRY_PORT || giteaPort,
                        ),
                        SKIP_BUILD: lockedEnv.SKIP_BUILD ?? "1",
                        MONGO_EGRESS_CIDRS: lockedEnv.MONGO_EGRESS_CIDRS || "",
                        GITEA_EGRESS_CIDRS: lockedEnv.GITEA_EGRESS_CIDRS || "",
                    },
                    sources: Object.fromEntries(
                        Object.keys(lockedEnv).map((k) => [k, "env"]),
                    ),
                    isSet: Object.fromEntries(
                        Object.keys(lockedEnv).map((k) => [k, true]),
                    ),
                    lockedEnv,
                    fileEntries: [],
                    ignoreDeployEnv: false,
                    fileHash: "h-browser-v1",
                },
            };
        },
        checkNodePidsLimit: async () => {
            if (onPids) await onPids();
            return {
                ok: true,
                nodes: [{ name: "node-1", podPidsLimit: 2048, ok: true }],
            };
        },
        inspectExisting: async () => {
            if (onInspect) await onInspect();
            return {
                hasAnyConfig: false,
                k8sReadFailed: false,
                mixedState: false,
                deployMode,
                gatewayPort: null,
                webClientPort: null,
                giteaRegistryEntryPort: null,
                initialized: false,
                hasSuperAdmin: false,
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
                mongo: null,
                gitea: null,
                ...existingOverrides,
            };
        },
        probeMongo: async (args) => {
            if (onProbeMongo) return onProbeMongo(args);
            return {
                ok: true,
                latencyMs: 8,
                probeName: "app_probe_browser",
                hasBootstrap: false,
                hasSuperAdmin: false,
                accountCount: 0,
                hasAccounts: false,
                hasBusinessApps: false,
                businessAppCount: 0,
                steps: ["ping", "createUser"],
                cleanupWarnings: [],
            };
        },
        probeBuiltinGitea: async (args) => {
            if (onProbeBuiltinGitea) return onProbeBuiltinGitea(args);
            return {
                ok: true,
                basicChecked: true,
                orgExists: true,
                orgPrivate: true,
                hasRepos: false,
                ociOk: true,
                message: "内置 Gitea 只读核验通过",
            };
        },
        readK3sMirrorConfig: async () => ({
            configured: mirrorConfigured,
            registryHost: `gitea.${coreNs}.svc:3000`,
            entryPort: giteaPort,
            snippet: mirrorConfigured
                ? ""
                : `mirrors:\n  "gitea.${coreNs}.svc:3000":\n    endpoint:\n      - "http://127.0.0.1:${giteaPort}"`,
        }),
        readSecret: async () => null,
        readSecretFull: async () => null,
        writeSecretConditional: async () => ({
            uid: "u1",
            resourceVersion: "2",
            annotations: {},
        }),
        applySecret: async () => ({
            uid: "u1",
            resourceVersion: "2",
            annotations: {},
        }),
        deleteSecret: async () => {},
        syncGiteaCredsToMongo: async () => ({ cleanupWarnings: [] }),
        inspectLocalEntry: async () => ({
            exists: true,
            uid: "uid-entry-ready",
            projectLabel: project,
            replicas: 1,
            readyReplicas: 1,
            webPort,
            gatewayPort: gwPort,
            giteaPort,
        }),
        writeDeployEnv: () => `/tmp/${project}.env`,
        spawnStartScript: (args) =>
            onSpawn ? onSpawn(args) : makeMockStartChild(),
    };
}

async function assertNoHorizontalOverflow(page, label) {
    for (const vp of [
        { width: 375, height: 812, name: "375px" },
        { width: 1360, height: 950, name: "1360px" },
    ]) {
        await page.setViewportSize({ width: vp.width, height: vp.height });
        const metrics = await page.evaluate(() => ({
            scrollWidth: document.documentElement.scrollWidth,
            innerWidth: window.innerWidth,
        }));
        assert.ok(
            metrics.scrollWidth <= metrics.innerWidth,
            `${label} 在 ${vp.name} 存在横向溢出：scrollWidth=${metrics.scrollWidth} > innerWidth=${metrics.innerWidth}`,
        );
    }
    await page.setViewportSize({ width: 1360, height: 950 });
}

async function assertHiddenStepsNotTabbable(page, visibleStepId) {
    const leaked = await page.evaluate((visId) => {
        const panels = Array.from(document.querySelectorAll(".step-panel"));
        const bad = [];
        for (const panel of panels) {
            if (panel.id === visId) continue;
            if (!panel.hidden) bad.push(`panel ${panel.id} should be hidden`);
            const rect = panel.getBoundingClientRect();
            if (rect.width > 0 || rect.height > 0) {
                bad.push(`hidden panel ${panel.id} still rendered`);
            }
            const focusables = panel.querySelectorAll(
                'a[href], button:not([disabled]), input:not([disabled]), summary, [tabindex="0"]',
            );
            for (const el of focusables) {
                const style = window.getComputedStyle(el);
                if (style.display !== "none" && el.offsetParent !== null) {
                    bad.push(
                        `hidden panel ${panel.id} contains tabbable ${el.id || el.tagName}`,
                    );
                }
            }
        }
        return bad;
    }, visibleStepId);
    assert.deepEqual(leaked, [], `隐藏步骤不应参与导航：${leaked.join("; ")}`);
}

async function assertNoSecretLeak(page, secrets, label) {
    const dump = await page.evaluate(() => ({
        href: window.location.href,
        hash: window.location.hash,
        html: document.documentElement.outerHTML,
    }));
    assert.equal(dump.hash, "", `${label}: URL hash 必须已清除`);
    for (const s of secrets) {
        if (!s) continue;
        assert.ok(!dump.href.includes(s), `${label}: URL 泄露敏感串`);
        assert.ok(!dump.html.includes(s), `${label}: DOM 泄露敏感串`);
    }
}

const browser = await chromium.launch({
    executablePath: process.env.SKYNET_WEB_CHROMIUM,
});

try {
    // =========================================================================
    // 场景 1：非法/缺令牌指引、慢首屏立即可见、重检失败作废旧确认、无令牌泄露、响应式零溢出
    // =========================================================================
    {
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        let releaseInitialInspect;
        const initialInspectGate = new Promise((r) => {
            releaseInitialInspect = r;
        });
        let inspectCount = 0;
        let failInspect = false;

        const adapter = makeBaseAdapter({
            project: "wiz-s1",
            webPort,
            gwPort,
            giteaPort,
            onInspect: async () => {
                inspectCount += 1;
                if (inspectCount === 1) await initialInspectGate;
                if (failInspect) throw new Error("apiserver unreachable");
            },
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
        });
        await new Promise((r) => wiz.server.listen(webPort, "127.0.0.1", r));
        const context = await browser.newContext({
            viewport: { width: 1360, height: 950 },
        });
        const page = await context.newPage();
        page.setDefaultTimeout(TEST_TIMEOUT);
        const pageErrors = [];
        page.on("pageerror", (e) => pageErrors.push(e.message));
        try {
            // 1a. 缺启动凭据展示指引页并聚焦标题
            await page.goto(`http://127.0.0.1:${webPort}/`);
            await page.locator("#stepAuthGuide").waitFor({ state: "visible" });
            assert.equal(
                await page.evaluate(() =>
                    document.activeElement?.textContent?.trim(),
                ),
                "请通过终端给出的启动链接打开向导",
            );

            // 1b. 有效链接在慢首屏期间立即展示第一步与内联检查进度，同时禁用输入与下一步，URL 片段立即清除
            await page.goto(`http://127.0.0.1:${webPort}/#${wiz.token}`);
            await page.locator("#stepChoose").waitFor({ state: "visible" });
            assert.match(
                await page.locator("#preflightSummary").textContent(),
                /正在检查环境/,
            );
            assert.equal(
                await page.locator("#btnChooseNext").isDisabled(),
                true,
            );
            assert.equal(await page.locator("#radioLocal").isDisabled(), true);
            assert.equal(await page.locator("#gatewayPort").isDisabled(), true);
            await assertNoSecretLeak(page, [wiz.token], "慢首屏");
            await assertNoHorizontalOverflow(page, "慢首屏");

            // 放行首屏检查
            releaseInitialInspect();
            await page.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );
            assert.match(
                await page.locator("#preflightSummary").textContent(),
                /环境检查通过/,
            );
            assert.equal(await page.locator("#radioLocal").isDisabled(), false);

            // 1c. 主动重检失败：作废旧状态，禁用下一步，且服务端拒绝 /api/check-apply
            failInspect = true;
            await page.locator("#btnRecheck").click();
            await page.waitForFunction(() =>
                (
                    document.getElementById("preflightSummary")?.textContent ||
                    ""
                ).includes("环境检查失败"),
            );
            assert.equal(
                await page.locator("#btnChooseNext").isDisabled(),
                true,
            );
            assert.match(
                await page.locator("#chooseAlert").textContent(),
                /apiserver unreachable/,
            );

            // 恢复后再次重检通过
            failInspect = false;
            await page.locator("#btnRecheck").click();
            await page.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );
            assert.deepEqual(pageErrors, []);
        } finally {
            await context.close();
            wiz.server.close();
        }
        console.log(
            "[setup-wizard-browser] PASS 1: 鉴权指引、慢首屏、重检失败与响应式零溢出",
        );
    }

    // =========================================================================
    // 场景 2：可编辑端口冲突/改空闲、预览零联网/零端口绑定、内置两次确认、键盘焦点与成功同端口自动跳转
    // =========================================================================
    {
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const busyGwPort = await allocateFreeIpv4Port();
        const freeGwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        let resolveCount = 0;
        let inspectCount = 0;
        let pidsCount = 0;
        let probedPorts = [];
        let formalServer = null;

        const adapter = makeBaseAdapter({
            project: "wiz-s2",
            webPort,
            gwPort,
            giteaPort,
            onResolve: () => {
                resolveCount += 1;
            },
            onPids: () => {
                pidsCount += 1;
            },
            onInspect: () => {
                inspectCount += 1;
            },
            onSpawn: () =>
                makeMockStartChild({
                    delayMs: 10,
                    onHandoffAccepted: async () => {
                        formalServer = http.createServer((req, res) => {
                            if (req.url === "/") {
                                res.writeHead(200, {
                                    "Content-Type": "text/html; charset=utf-8",
                                });
                                res.end(
                                    "<!doctype html><html><head><title>Formal Ready</title></head><body><h1>Formal Web OK</h1></body></html>",
                                );
                                return;
                            }
                            res.writeHead(200, {
                                "Content-Type": "application/json",
                            });
                            res.end(JSON.stringify({ ok: true }));
                        });
                        await new Promise((r) =>
                            formalServer.listen(webPort, "127.0.0.1", r),
                        );
                    },
                }),
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            probePort: async (p) => {
                probedPorts.push(Number(p));
                return Number(p) === busyGwPort
                    ? { free: false, code: "EADDRINUSE" }
                    : { free: true };
            },
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({
                ok: true,
                hostVersion: { version: "0.21.3", build: "b-browser" },
                authStatus: "setup_required",
                ipv6: { conflict: false, checked: true },
            }),
            onWizardExit: () => {},
        });
        await new Promise((r) => wiz.server.listen(webPort, "127.0.0.1", r));
        const context = await browser.newContext({
            viewport: { width: 1360, height: 950 },
        });
        const page = await context.newPage();
        page.setDefaultTimeout(TEST_TIMEOUT);
        const pageErrors = [];
        page.on("pageerror", (e) => pageErrors.push(e.message));

        try {
            await page.goto(`http://127.0.0.1:${webPort}/#${wiz.token}`);
            await page.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );
            await assertHiddenStepsNotTabbable(page, "stepChoose");

            // 改动 Gateway 端口为占用端口，按 Enter 离开选择页：仅检测变动端口，冲突时展开高级设置并聚焦该字段
            const inspectBeforeEdit = inspectCount;
            probedPorts = [];
            await page.locator("#advancedSettings summary").click();
            await page.locator("#gatewayPort").fill(String(busyGwPort));
            await page.locator("#gatewayPort").press("Enter");
            await page.waitForFunction(() =>
                (
                    document.getElementById("chooseAlert")?.textContent || ""
                ).includes("已被宿主机其他进程占用"),
            );
            assert.deepEqual(
                probedPorts,
                [busyGwPort],
                "离开选择页时仅检测变动端口，不重查未变端口",
            );
            assert.equal(
                inspectCount,
                inspectBeforeEdit,
                "检测变动端口不得重跑整套环境检查",
            );
            assert.equal(
                await page.evaluate(() => document.activeElement?.id),
                "gatewayPort",
                "端口冲突必须定位焦点到冲突字段",
            );
            assert.equal(
                await page.locator("#gatewayPort").getAttribute("aria-invalid"),
                "true",
            );

            // 改为空闲端口后点击下一步进入确认页
            probedPorts = [];
            await page.locator("#gatewayPort").fill(String(freeGwPort));
            assert.equal(
                await page.locator("#gatewayPort").getAttribute("aria-invalid"),
                "false",
            );
            const snapResolve = resolveCount;
            const snapInspect = inspectCount;
            const snapPids = pidsCount;
            await page.locator("#btnChooseNext").click();
            await page.locator("#stepConfirm").waitFor({ state: "visible" });
            await page.waitForFunction(
                () => !document.getElementById("btnStartInstall")?.disabled,
            );

            // 断言预览阶段零 resolve/inspect/pids，且 probePort 仅在离开选择页检测了 freeGwPort 一次（预览零端口绑定）
            assert.deepEqual(probedPorts, [freeGwPort]);
            assert.equal(
                resolveCount,
                snapResolve,
                "确认页预览零 resolveProject",
            );
            assert.equal(
                inspectCount,
                snapInspect,
                "确认页预览零 inspectExisting",
            );
            assert.equal(
                pidsCount,
                snapPids,
                "确认页预览零 checkNodePidsLimit",
            );
            assert.equal(
                await page.evaluate(() => document.activeElement?.tagName),
                "H2",
                "切换步骤必须聚焦新步骤标题",
            );
            await assertHiddenStepsNotTabbable(page, "stepConfirm");
            await assertNoHorizontalOverflow(page, "内置确认页");

            // 点击开始安装（内置共 2 次确认点击），等待验证通过后自动 location.replace 到 http://localhost:<webPort>/
            await page.locator("#btnStartInstall").click();
            await page.waitForURL(`http://localhost:${webPort}/`, {
                timeout: TEST_TIMEOUT,
            });
            assert.match(
                await page.locator("body").textContent(),
                /Formal Web OK/,
            );
            await assertNoSecretLeak(page, [wiz.token], "正式跳转后");
            assert.deepEqual(pageErrors, []);
        } finally {
            await context.close();
            try {
                wiz.server.close();
            } catch {}
            if (formalServer) await new Promise((r) => formalServer.close(r));
        }
        console.log(
            "[setup-wizard-browser] PASS 2: 可编辑端口、预览零联网、内置两步确认与成功自动跳转",
        );
    }

    // =========================================================================
    // 场景 3：外部五步流程、返回未改输入保留验证、迟到外部探测不串步、切内置不提交外部项
    // =========================================================================
    {
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        let mongoProbeCalls = 0;
        let giteaProbeCalls = 0;
        let releaseSlowGitea = null;
        let lastPreviewBody = null;

        const adapter = makeBaseAdapter({
            project: "wiz-s3",
            webPort,
            gwPort,
            giteaPort,
            onProbeMongo: async () => {
                mongoProbeCalls += 1;
                return {
                    ok: true,
                    latencyMs: 6,
                    probeName: "app_probe_s3",
                    hasBootstrap: false,
                    hasSuperAdmin: false,
                    accountCount: 0,
                    hasAccounts: false,
                    hasBusinessApps: false,
                    businessAppCount: 0,
                    steps: ["ping"],
                    cleanupWarnings: [],
                };
            },
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            testGitea: async () => {
                giteaProbeCalls += 1;
                if (releaseSlowGitea) {
                    await new Promise((r) => {
                        releaseSlowGitea.started();
                        releaseSlowGitea.finish = r;
                    });
                }
                return { ok: true, message: "gitea ok" };
            },
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
        });
        await new Promise((r) => wiz.server.listen(webPort, "127.0.0.1", r));
        const context = await browser.newContext({
            viewport: { width: 1360, height: 950 },
        });
        const page = await context.newPage();
        page.setDefaultTimeout(TEST_TIMEOUT);
        page.on("request", (req) => {
            if (
                req.url().endsWith("/api/check-apply") &&
                req.method() === "POST"
            ) {
                try {
                    lastPreviewBody = JSON.parse(req.postData() || "{}");
                } catch {}
            }
        });
        const pageErrors = [];
        page.on("pageerror", (e) => pageErrors.push(e.message));

        try {
            await page.goto(`http://127.0.0.1:${webPort}/#${wiz.token}`);
            await page.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );

            // 切到外部模式：步骤条变为 5 步
            await page.locator("#optExternal").click();
            assert.equal(
                await page.locator("#stepperWide li:not(.step-sep)").count(),
                5,
            );
            await page.locator("#btnChooseNext").click();
            await page.locator("#stepMongo").waitFor({ state: "visible" });
            assert.equal(
                await page.evaluate(() =>
                    document.activeElement?.textContent?.trim(),
                ),
                "验证 MongoDB",
            );

            // 填写并验证外部 MongoDB
            await page.locator("#mongoHost").fill("10.0.0.10");
            await page.locator("#mongoUser").fill("extadmin");
            await page.locator("#mongoPass").fill("ext-mongo-secret");
            await page.locator("#mongoCidrs").fill("10.0.0.10");
            await page.locator("#btnMongoNext").click();
            await page.locator("#stepGitea").waitFor({ state: "visible" });
            assert.equal(mongoProbeCalls, 1);

            // 返回 Mongo 步骤且不改动输入：保留已填输入与已验证状态，点击继续不再重跑 /api/test-mongo
            await page.locator("#btnGiteaBack").click();
            await page.locator("#stepMongo").waitFor({ state: "visible" });
            assert.equal(
                await page.locator("#mongoHost").inputValue(),
                "10.0.0.10",
            );
            await page
                .locator("#mongoVerifiedBanner")
                .waitFor({ state: "visible" });
            assert.equal(
                await page.locator("#btnMongoNext").textContent(),
                "继续下一步",
            );
            await page.locator("#btnMongoNext").click();
            await page.locator("#stepGitea").waitFor({ state: "visible" });
            assert.equal(
                mongoProbeCalls,
                1,
                "返回未改输入继续时不得重复探测 MongoDB",
            );

            // 在 Gitea 页发起慢探测，立即回退并改选内置服务，再放行迟到的 Gitea 探测
            await page
                .locator("#giteaUrl")
                .fill("https://git.corp.example:3000");
            await page.locator("#giteaCidrs").fill("10.0.0.20");
            await page.locator("#giteaUser").fill("gitea-admin");
            await page.locator("#giteaPass").fill("ext-gitea-secret");
            let giteaStarted;
            const giteaStartedP = new Promise((r) => {
                giteaStarted = r;
            });
            releaseSlowGitea = { started: giteaStarted, finish: null };
            await page.locator("#btnGiteaNext").click();
            await giteaStartedP;

            await page.locator("#btnGiteaBack").click();
            await page.locator("#btnMongoBack").click();
            await page.locator("#optLocal").click();
            // 放行迟到的外部 Gitea 响应
            releaseSlowGitea.finish();
            releaseSlowGitea = null;
            await page.waitForTimeout(150);

            // 页面必须停留在内置选择页，绝不会被迟到响应拉去确认页或外部页
            assert.equal(await page.locator("#stepChoose").isVisible(), true);
            assert.equal(await page.locator("#radioLocal").isChecked(), true);

            // 切内置后进入确认页：提交预览中不含任何外部 mongo/gitea 字段
            await page.locator("#btnChooseNext").click();
            await page.locator("#stepConfirm").waitFor({ state: "visible" });
            await page.waitForFunction(
                () => !document.getElementById("btnStartInstall")?.disabled,
            );
            assert.equal(lastPreviewBody?.deployMode, "local");
            assert.equal(
                lastPreviewBody?.mongo,
                undefined,
                "切内置绝不提交外部 mongo 配置",
            );
            assert.equal(
                lastPreviewBody?.gitea,
                undefined,
                "切内置绝不提交外部 gitea 配置",
            );

            // 退回改选外部模式，Mongo 仍保留已验证状态，再完成 Gitea 验证走完外部 5 步预览
            await page.locator("#btnConfirmBack").click();
            await page.locator("#optExternal").click();
            await page.locator("#btnChooseNext").click();
            await page.locator("#btnMongoNext").click();
            await page.locator("#stepGitea").waitFor({ state: "visible" });
            assert.equal(
                mongoProbeCalls,
                1,
                "切回外部仍保留未修改的 Mongo 已验证状态",
            );
            await page.locator("#btnGiteaNext").click();
            await page.locator("#stepConfirm").waitFor({ state: "visible" });
            await page.waitForFunction(
                () => !document.getElementById("btnStartInstall")?.disabled,
            );
            assert.equal(lastPreviewBody?.deployMode, "external-local");
            await assertNoHorizontalOverflow(page, "外部五步确认页");
            await assertNoSecretLeak(
                page,
                [wiz.token, "ext-mongo-secret", "ext-gitea-secret"],
                "外部五步",
            );
            assert.deepEqual(pageErrors, []);
        } finally {
            await context.close();
            wiz.server.close();
        }
        console.log(
            "[setup-wizard-browser] PASS 3: 外部五步、返回保留验证、迟到响应拦截与切内置去外项",
        );
    }

    // =========================================================================
    // 场景 4：内置双依赖单按钮「验证并继续」+ 离线阻断态
    // =========================================================================
    {
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        const coreNs = "wiz-s4-core";
        const project = "wiz-s4";
        let giteaOnline = false;
        let builtinMongoCalls = 0;
        let builtinGiteaCalls = 0;

        const buildExisting = () => {
            const bs = {
                activeMongoMeta: {
                    exists: true,
                    uid: "am",
                    resourceVersion: "10",
                    labels: {},
                    annotations: {},
                },
                activeGiteaMeta: {
                    exists: true,
                    uid: "ag",
                    resourceVersion: "11",
                    labels: {},
                    annotations: {},
                },
                mongoBackupMeta: {
                    exists: true,
                    uid: "bm",
                    resourceVersion: "20",
                    labels: {},
                    annotations: {
                        [BACKUP_ANNOTATION_KEYS.project]: project,
                        [BACKUP_ANNOTATION_KEYS.pvcName]:
                            "mongo-data-mongodb-0",
                        [BACKUP_ANNOTATION_KEYS.pvcUid]: "pvc-m",
                        [BACKUP_ANNOTATION_KEYS.initialized]: "1",
                    },
                },
                giteaBackupMeta: {
                    exists: true,
                    uid: "bg",
                    resourceVersion: "21",
                    labels: {},
                    annotations: {
                        [BACKUP_ANNOTATION_KEYS.project]: project,
                        [BACKUP_ANNOTATION_KEYS.pvcName]: "gitea-data-gitea-0",
                        [BACKUP_ANNOTATION_KEYS.pvcUid]: "pvc-g",
                        [BACKUP_ANNOTATION_KEYS.initialized]: "1",
                    },
                },
                mongoBackupData: {
                    host: `mongodb.${coreNs}.svc`,
                    port: "27017",
                    username: "root",
                    password: "m-p",
                    authdb: "admin",
                    name: "skynet_agent",
                },
                giteaBackupData: {
                    url: `http://gitea.${coreNs}.svc:3000`,
                    org: "skynet-apps",
                    registry_host: `gitea.${coreNs}.svc:3000`,
                    insecure: "1",
                    username: "skynet-admin",
                    password: "g-p",
                },
                mongoPvc: {
                    exists: true,
                    name: "mongo-data-mongodb-0",
                    uid: "pvc-m",
                    resourceVersion: "30",
                    phase: "Bound",
                    volumeName: "pv-m",
                },
                giteaPvc: {
                    exists: true,
                    name: "gitea-data-gitea-0",
                    uid: "pvc-g",
                    resourceVersion: "31",
                    phase: "Bound",
                    volumeName: "pv-g",
                },
                anyMongoPvc: true,
                anyGiteaPvc: true,
                mongoSts: {
                    exists: true,
                    uid: "sm",
                    replicas: 1,
                    readyReplicas: 1,
                    pvcTemplateName: "mongo-data",
                },
                giteaSts: giteaOnline
                    ? {
                          exists: true,
                          uid: "sg",
                          replicas: 1,
                          readyReplicas: 1,
                          pvcTemplateName: "gitea-data",
                      }
                    : { exists: false, replicas: 0, readyReplicas: 0 },
                mongoPod: {
                    exists: true,
                    name: "mongodb-0",
                    uid: "pm",
                    phase: "Running",
                    ready: true,
                    mountedPvcName: "mongo-data-mongodb-0",
                },
                giteaPod: giteaOnline
                    ? {
                          exists: true,
                          name: "gitea-0",
                          uid: "pg",
                          phase: "Running",
                          ready: true,
                          mountedPvcName: "gitea-data-gitea-0",
                      }
                    : { exists: false, ready: false },
                mongoSvc: { exists: true, uid: "vm", endpointPodUids: ["pm"] },
                giteaSvc: {
                    exists: true,
                    uid: "vg",
                    endpointPodUids: giteaOnline ? ["pg"] : [],
                },
            };
            const ex = {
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
                hasBuiltinMongoPvc: true,
                hasBuiltinGiteaPvc: true,
                builtinBackupAvailable: true,
                builtinGiteaBackupAvailable: true,
                builtinState: bs,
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
                cleanupWarnings: [],
            };
            ex.builtinSwitchback = evaluateBuiltinSwitchbackReadiness({
                existing: ex,
                project,
                coreNs,
            });
            return ex;
        };

        const adapter = makeBaseAdapter({
            project,
            webPort,
            gwPort,
            giteaPort,
            deployMode: "external-local",
            onProbeMongo: async () => {
                builtinMongoCalls += 1;
                return {
                    ok: true,
                    hasBootstrap: true,
                    hasSuperAdmin: true,
                    accountCount: 2,
                    hasAccounts: true,
                    businessAppCount: 0,
                    hasBusinessApps: false,
                    cleanupWarnings: [],
                };
            },
            onProbeBuiltinGitea: async () => {
                builtinGiteaCalls += 1;
                return {
                    ok: true,
                    basicChecked: true,
                    orgExists: true,
                    orgPrivate: true,
                    hasRepos: false,
                    ociOk: true,
                    message: "ok",
                };
            },
        });
        adapter.inspectExisting = async () => buildExisting();

        const wiz = createWizardServer({
            adapter,
            port: webPort,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
        });
        await new Promise((r) => wiz.server.listen(webPort, "127.0.0.1", r));
        const context = await browser.newContext({
            viewport: { width: 1360, height: 950 },
        });
        const page = await context.newPage();
        page.setDefaultTimeout(TEST_TIMEOUT);
        try {
            await page.goto(`http://127.0.0.1:${webPort}/#${wiz.token}`);
            await page.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );
            // 切到内置服务，离线时应阻断并禁用下一步
            await page.locator("#optLocal").click();
            assert.match(
                await page.locator("#builtinSwitchbackBox").textContent(),
                /切回内置服务当前受阻/,
            );
            assert.equal(
                await page.locator("#btnChooseNext").isDisabled(),
                true,
            );

            // 模拟管理员人工恢复在线后重检，显示单个「验证并继续」按钮
            giteaOnline = true;
            await page.locator("#btnRecheck").click();
            await page.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );
            assert.equal(
                await page.locator("#btnChooseNext").textContent(),
                "验证并继续",
            );
            await page.locator("#btnChooseNext").click();

            // 依次调用内置 Mongo + 内置 Gitea 后自动进入确认页（含差异与手工迁移勾选）
            await page.locator("#stepConfirm").waitFor({ state: "visible" });
            assert.equal(builtinMongoCalls, 1);
            assert.equal(builtinGiteaCalls, 1);
            await page
                .locator("#confirmMigrationWrap")
                .waitFor({ state: "visible" });
            assert.equal(
                await page.locator("#btnStartInstall").isDisabled(),
                true,
            );
            await page.locator("#confirmManualMigration").check();
            assert.equal(
                await page.locator("#btnStartInstall").isDisabled(),
                false,
            );

            // 返回第一步保留已核验状态，按钮变为「下一步」且不再重测
            await page.locator("#btnConfirmBack").click();
            await page.locator("#stepChoose").waitFor({ state: "visible" });
            assert.equal(
                await page.locator("#btnChooseNext").textContent(),
                "下一步",
            );
            await page.locator("#btnChooseNext").click();
            await page.locator("#stepConfirm").waitFor({ state: "visible" });
            assert.equal(builtinMongoCalls, 1);
            assert.equal(builtinGiteaCalls, 1);
        } finally {
            await context.close();
            wiz.server.close();
        }
        console.log(
            "[setup-wizard-browser] PASS 4: 内置双依赖离线阻断与单按钮验证并继续",
        );
    }

    // =========================================================================
    // 场景 5：环境变量锁定 + 双标签忙碌互斥（无轮询）+ 写前取消恢复单终态
    // =========================================================================
    {
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        let statusHitsTab2 = 0;
        let cancelRestoreCalls = 0;

        const adapter = makeBaseAdapter({
            project: "wiz-s5",
            webPort,
            gwPort,
            giteaPort,
            lockedEnv: {
                DEPLOY_MODE: "local",
                GATEWAY_PORT: String(gwPort),
                SKIP_BUILD: "1",
            },
            onSpawn: () => makeMockStartChild({ hangInPrepare: true }),
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            maintenance: {
                active: true,
                originalReplicas: 1,
                originalWebPort: webPort,
            },
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            onCancel: async () => {
                cancelRestoreCalls += 1;
                return { restored: true };
            },
            onWizardExit: () => {},
        });
        await new Promise((r) => wiz.server.listen(webPort, "127.0.0.1", r));
        const context = await browser.newContext({
            viewport: { width: 1360, height: 950 },
        });
        const page1 = await context.newPage();
        const page2 = await context.newPage();
        page1.setDefaultTimeout(TEST_TIMEOUT);
        page2.setDefaultTimeout(TEST_TIMEOUT);
        page2.on("request", (req) => {
            if (req.url().includes("/api/status")) statusHitsTab2 += 1;
        });

        try {
            await page1.goto(`http://127.0.0.1:${webPort}/#${wiz.token}`);
            await page1.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );

            // 环境变量锁定项只读且展示标识
            assert.equal(await page1.locator("#radioLocal").isDisabled(), true);
            assert.equal(
                await page1.locator("#radioExternal").isDisabled(),
                true,
            );
            assert.equal(
                await page1.locator("#gatewayPort").isDisabled(),
                true,
            );
            assert.equal(await page1.locator("#skipBuild").isDisabled(), true);
            assert.equal(
                await page1.locator("#modeEnvBadge").isVisible(),
                true,
            );

            // Tab 1 进入确认页并开始安装（停在 prepare 写前阶段）
            await page1.locator("#btnChooseNext").click();
            await page1.locator("#stepConfirm").waitFor({ state: "visible" });
            await page1.waitForFunction(
                () => !document.getElementById("btnStartInstall")?.disabled,
            );
            assert.match(
                await page1.locator("#confirmSummaryBox").textContent(),
                /环境变量固定项/,
            );
            await page1.locator("#btnStartInstall").click();
            await page1
                .locator("#stepInstalling")
                .waitFor({ state: "visible" });
            await page1.waitForFunction(() =>
                (
                    document.getElementById("installCancelHint")?.textContent ||
                    ""
                ).includes("恢复原正式入口"),
            );

            // 写前准备阶段，右上角「取消安装并恢复入口」必须持续可见且可点击
            assert.equal(await page1.locator("#btnCancel").isVisible(), true);
            assert.equal(await page1.locator("#btnCancel").isDisabled(), false);

            // Tab 2 打开同链接：感知进行中并禁用安装，且绝不发起后台轮询
            await page2.goto(`http://127.0.0.1:${webPort}/#${wiz.token}`);
            await page2.locator("#busyBanner").waitFor({ state: "visible" });
            assert.equal(
                await page2.locator("#btnChooseNext").isDisabled(),
                true,
            );
            await page2.waitForTimeout(1000);
            assert.equal(statusHitsTab2, 1, "其他标签页不得新增进度轮询");

            // Tab 1 在准备阶段点击取消 → 仅显示一次取消终态，不因流关闭覆盖为错误页
            await page1.locator("#btnCancel").click();
            await page1.locator("#stepCancelled").waitFor({ state: "visible" });
            assert.match(
                await page1.locator("#cancelledMsg").textContent(),
                /恢复原有正式入口服务/,
            );
            assert.equal(cancelRestoreCalls, 1);
            await page1.waitForTimeout(200);
            assert.equal(
                await page1.locator("#stepCancelled").isVisible(),
                true,
            );
            assert.equal(
                await page1.locator("#stepInstalling").isVisible(),
                false,
            );
        } finally {
            await context.close();
            wiz.server.close();
        }
        console.log(
            "[setup-wizard-browser] PASS 5: 环境锁定、双标签零轮询与写前取消单终态",
        );
    }

    // =========================================================================
    // 场景 6：写入后取消竞争（409 保持进度）+ 可操作告警暂停自动跳转并支持手动进入
    // =========================================================================
    {
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        let enteredWrite;
        const enteredWriteP = new Promise((r) => {
            enteredWrite = r;
        });
        let releaseWrite;
        const writeGate = new Promise((r) => {
            releaseWrite = r;
        });
        let formalServer = null;

        const adapter = makeBaseAdapter({
            project: "wiz-s6",
            webPort,
            gwPort,
            giteaPort,
            mirrorConfigured: false, // 触发可操作 mirror 告警 → autoRedirect=false
            onSpawn: () =>
                makeMockStartChild({
                    delayMs: 10,
                    onBeforeHandoff: async () => {
                        enteredWrite();
                        await writeGate;
                    },
                    onHandoffAccepted: async () => {
                        formalServer = http.createServer((_req, res) => {
                            res.writeHead(200, {
                                "Content-Type": "text/html; charset=utf-8",
                            });
                            res.end(
                                "<!doctype html><html><body>Manual Continue OK</body></html>",
                            );
                        });
                        await new Promise((r) =>
                            formalServer.listen(webPort, "127.0.0.1", r),
                        );
                    },
                }),
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({
                ok: true,
                hostVersion: { version: "0.21.3", build: "b6" },
                authStatus: "open",
                ipv6: { conflict: false, checked: true },
            }),
            onWizardExit: () => {},
        });
        await new Promise((r) => wiz.server.listen(webPort, "127.0.0.1", r));
        const context = await browser.newContext({
            viewport: { width: 1360, height: 950 },
        });
        const page = await context.newPage();
        page.setDefaultTimeout(TEST_TIMEOUT);

        try {
            await page.goto(`http://127.0.0.1:${webPort}/#${wiz.token}`);
            await page.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );
            await page.locator("#btnChooseNext").click();
            await page.waitForFunction(
                () => !document.getElementById("btnStartInstall")?.disabled,
            );
            await page.locator("#btnStartInstall").click();
            await enteredWriteP;

            // 进入不可取消的写入阶段后，服务端推送 canCancel=false，页面隐藏取消按钮并提示等待完成
            await page.waitForFunction(
                () =>
                    Boolean(document.getElementById("btnCancel")?.hidden) &&
                    /已开始写入，请等待完成/.test(
                        document.getElementById("installCancelHint")
                            ?.textContent || "",
                    ),
            );
            // 同步核实若此时发来迟到的 /api/cancel，服务端返回 409 CANNOT_CANCEL_AFTER_WRITE
            const cancel409 = await page.evaluate(async (tok) => {
                const r = await fetch("/api/cancel", {
                    method: "POST",
                    headers: {
                        "Content-Type": "application/json",
                        "X-Setup-Token": tok,
                    },
                    body: "{}",
                });
                return { status: r.status, data: await r.json() };
            }, wiz.token);
            assert.equal(cancel409.status, 409);
            assert.equal(cancel409.data.code, "CANNOT_CANCEL_AFTER_WRITE");

            // 放行写入完成 → 因 mirror 告警暂停自动跳转，显示警告与手动继续按钮
            releaseWrite();
            await page
                .locator("#btnManualContinue")
                .waitFor({ state: "visible" });
            assert.match(
                await page.locator("#installWarningsBox").textContent(),
                /registries\.yaml/,
            );
            await page.waitForTimeout(300);
            assert.ok(
                page.url().startsWith(`http://127.0.0.1:${webPort}/`),
                "存在待处理告警时绝不得自动跳转",
            );
            await assertNoHorizontalOverflow(page, "告警暂停页");

            // 点击手动继续进入已验证的正式地址
            await page.locator("#btnManualContinue").click();
            await page.waitForURL(`http://localhost:${webPort}/`, {
                timeout: TEST_TIMEOUT,
            });
            assert.match(
                await page.locator("body").textContent(),
                /Manual Continue OK/,
            );
        } finally {
            await context.close();
            try {
                wiz.server.close();
            } catch {}
            if (formalServer) await new Promise((r) => formalServer.close(r));
        }
        console.log(
            "[setup-wizard-browser] PASS 6: 写入后取消竞争与告警暂停手动进入",
        );
    }

    // =========================================================================
    // 场景 7：真实 409 取消竞争（在点击瞬间进入写入）与进度流中断不重发不跳转
    // =========================================================================
    {
        // 7a. 通过可控响应验证点击「取消安装」遭遇 409 CANNOT_CANCEL_AFTER_WRITE 后隐藏按钮并继续接收进度完成
        const webPort = await allocateFreeIpv4Port();
        const gwPort = await allocateFreeIpv4Port();
        const giteaPort = await allocateFreeIpv4Port();
        let releasePrep;
        const prepGate = new Promise((r) => {
            releasePrep = r;
        });
        let spawnCount = 0;

        const adapter = makeBaseAdapter({
            project: "wiz-s7",
            webPort,
            gwPort,
            giteaPort,
            onSpawn: () => {
                spawnCount += 1;
                return makeMockStartChild({
                    onPrepare: () => prepGate,
                });
            },
        });
        const wiz = createWizardServer({
            adapter,
            port: webPort,
            probePort: async () => ({ free: true }),
            waitPortFree: async () => ({ free: true }),
            verifyFormalWeb: async () => ({
                ok: true,
                hostVersion: { version: "0.21.3", build: "b7" },
                authStatus: "open",
                ipv6: { conflict: false, checked: true },
            }),
            onWizardExit: () => {},
        });
        await new Promise((r) => wiz.server.listen(webPort, "127.0.0.1", r));
        const context = await browser.newContext({
            viewport: { width: 1360, height: 950 },
        });
        const page = await context.newPage();
        page.setDefaultTimeout(TEST_TIMEOUT);

        try {
            // 拦截 /api/cancel 模拟「点击发生在写前、服务端回复时恰好已进写入 (409)」的边界竞态
            await page.route("**/api/cancel", async (route) => {
                await route.fulfill({
                    status: 409,
                    contentType: "application/json",
                    body: JSON.stringify({
                        ok: false,
                        canCancel: false,
                        code: "CANNOT_CANCEL_AFTER_WRITE",
                        error: "已进入正式写入阶段，无法取消",
                    }),
                });
            });
            await page.goto(`http://127.0.0.1:${webPort}/#${wiz.token}`);
            await page.waitForFunction(
                () => !document.getElementById("btnChooseNext")?.disabled,
            );
            await page.locator("#btnChooseNext").click();
            await page.waitForFunction(
                () => !document.getElementById("btnStartInstall")?.disabled,
            );
            await page.locator("#btnStartInstall").click();
            await page.locator("#stepInstalling").waitFor({ state: "visible" });
            assert.equal(await page.locator("#btnCancel").isVisible(), true);

            // 点击取消收到 409 → 按钮隐藏、提示「已开始写入，请等待完成」、仍在安装进度页
            await page.locator("#btnCancel").click();
            await page.waitForFunction(
                () => document.getElementById("btnCancel")?.hidden === true,
            );
            assert.match(
                await page.locator("#installCancelHint").textContent(),
                /已开始写入，请等待完成/,
            );
            assert.equal(
                await page.locator("#stepInstalling").isVisible(),
                true,
            );

            // 模拟进度流在中途断开（不发 done）：提示查看终端、绝不自动重发安装、绝不跳转
            wiz.server.closeAllConnections();
            wiz.server.close();
            await page.waitForFunction(() =>
                (
                    document.getElementById("installResultBox")?.textContent ||
                    ""
                ).includes("查看启动向导的终端输出"),
            );
            await page.waitForTimeout(250);
            assert.equal(spawnCount, 1, "断流后绝不得自动重发安装");
            assert.ok(
                page.url().startsWith(`http://127.0.0.1:${webPort}/`),
                "断流后绝不得跳转",
            );
            releasePrep();
        } finally {
            await context.close();
            try {
                wiz.server.close();
            } catch {}
        }
        console.log(
            "[setup-wizard-browser] PASS 7: 409 取消竞争保进度与断流不重发不跳转",
        );
    }
} finally {
    await browser.close();
}

console.log("[setup-wizard-browser] ALL 7 BROWSER SCENARIOS PASSED");
