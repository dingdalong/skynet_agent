import crypto from "node:crypto";
import { execFile, execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import {
    CHILD_START_PASSTHROUGH_KEYS,
    SENSITIVE_PASS_THROUGH_KEYS,
    buildMongoProbeScript,
    buildSyncGiteaCredsScript,
    checkK3sRegistryMirror,
    computeGiteaTargetFingerprint,
    computeMongoTargetFingerprint,
    computePortDiff,
    computeReviewedStateDigest,
    computeSubmittedInputDigest,
    computeTargetIdentity,
    evaluateRerunGuard,
    formatDeployEnvPrefix,
    generateMongoProbeName,
    parseDeployEnvResolveOutput,
    parseDeployTargetInspectOutput,
    parseMongoProbeOutput,
    renderDeployEnv,
    sanitizeCleanupWarnings,
    sanitizeDiagnosticText,
    shellQuoteArg,
    testExternalGitea,
    validateGiteaStepInput,
    validateMongoStepInput,
    validateSetupInput,
} from "./wizard-core.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../..");
const INDEX_HTML_PATH = path.join(__dirname, "index.html");
const HOST_PACKAGE_JSON_PATH = path.join(REPO_ROOT, "client/apps/host/package.json");
const MAX_BODY_BYTES = 128 * 1024;
const PROXY_FORWARDING_HEADERS = [
    "x-forwarded-for",
    "x-forwarded-proto",
    "x-forwarded-host",
    "forwarded",
    "cf-connecting-ip",
];
const VALID_AUTH_STATUSES = new Set(["setup_required", "open", "closed"]);

function execFileAsync(cmd, args, opts = {}) {
    return new Promise((resolve, reject) => {
        const child = execFile(
            cmd,
            args,
            {
                cwd: opts.cwd ?? REPO_ROOT,
                env: opts.env ?? process.env,
                timeout: opts.timeoutMs ?? 60_000,
                maxBuffer: 8 * 1024 * 1024,
            },
            (err, stdout, stderr) => {
                if (err) {
                    const e = new Error(
                        (stderr || stdout || err.message || "").trim() ||
                            `${cmd} 执行失败`,
                    );
                    e.code = err.code;
                    e.stdout = stdout;
                    e.stderr = stderr;
                    reject(e);
                    return;
                }
                resolve({ stdout: String(stdout ?? ""), stderr: String(stderr ?? "") });
            },
        );
        if (opts.input !== undefined && child.stdin) {
            child.stdin.end(opts.input);
        }
    });
}

function maskUser(val) {
    const s = String(val ?? "").trim();
    if (!s) return "";
    if (s.length <= 2) return `${s[0]}*`;
    if (s.length <= 4) return `${s[0]}***`;
    return `${s.slice(0, 2)}***${s.slice(-2)}`;
}

function decodeSecretData(secretObj) {
    const out = {};
    const data = secretObj?.data ?? {};
    for (const [k, v] of Object.entries(data)) {
        if (typeof v === "string") {
            out[k] = Buffer.from(v, "base64").toString("utf8").replace(/[\r\n]+$/, "");
        }
    }
    return out;
}

export function readExpectedHostVersion() {
    try {
        const raw = JSON.parse(fs.readFileSync(HOST_PACKAGE_JSON_PATH, "utf8"));
        return typeof raw.version === "string" ? raw.version.trim() : "";
    } catch {
        return "";
    }
}

export function formatCanonicalLocalhostUrl(port) {
    const p = Number(port);
    return p === 80 ? "http://localhost/" : `http://localhost:${p}/`;
}

export function formatManualRestoreCommand({ coreNs, kubeContext = "", replicas = 1 }) {
    const ctxPart = kubeContext ? `--context ${shellQuoteArg(kubeContext)} ` : "";
    return `kubectl ${ctxPart}-n ${shellQuoteArg(coreNs)} scale deploy/local-entry --replicas=${replicas}`;
}

export function formatFirstRunGuide({ coreNs, kubeContext = "" }) {
    const ctxPart = kubeContext ? `--context ${shellQuoteArg(kubeContext)} ` : "";
    const logsCmd = `kubectl ${ctxPart}-n ${shellQuoteArg(coreNs)} logs deploy/gateway`;
    return [
        "首次使用提示：系统尚未注册超级管理员。",
        "请在正式网页完成首个超级管理员注册，并在终端执行以下命令查看本次启动输出的「首次超管注册 key」：",
        `  ${logsCmd}`,
        "（说明：请仅使用本次启动日志中的注册 key；安装向导不会自动读取或传递该凭据。）",
    ].join("\n");
}

export function formatLifecycleCommands({ deployEnvFile = "server/.deploy.env" } = {}) {
    const prefix = formatDeployEnvPrefix(deployEnvFile);
    return {
        start: `${prefix}./server/start.sh`,
        status: `${prefix}./server/control.sh status`,
        stop: `${prefix}./server/control.sh stop`,
    };
}

function isCustomProjectIdentity({ project, coreNs, appsNs }) {
    return (
        project !== "skynet-agent" ||
        coreNs !== "skynet-agent-core" ||
        appsNs !== "skynet-agent-apps"
    );
}

function isDefaultDeployEnvFile(rawEnvFile, envFilePath) {
    const defaultPath = path.resolve(REPO_ROOT, "server/.deploy.env");
    return path.resolve(REPO_ROOT, rawEnvFile || "server/.deploy.env") === defaultPath &&
        path.resolve(envFilePath) === defaultPath;
}

function readFileHashOrMissing(filePath) {
    if (!fs.existsSync(filePath)) return "missing";
    if (!fs.statSync(filePath).isFile()) {
        throw new Error(`部署配置路径不是普通文件：${filePath}`);
    }
    return crypto.createHash("sha256").update(fs.readFileSync(filePath)).digest("hex");
}

export async function acquireHostDeployLock({
    project,
    coreNs,
    appsNs,
    kubeContext = "",
    webPort = "",
    owner = "setup-ui",
    lockDir = undefined,
    env = process.env,
}) {
    const childEnv = {
        ...env,
        SKYNET_DEPLOY_LOCK_OWNER_PID: String(process.pid),
    };
    delete childEnv.SKYNET_DEPLOY_LOCK_TOKEN;
    if (lockDir !== undefined) {
        childEnv.SKYNET_DEPLOY_LOCK_DIR = lockDir;
    }
    const { stdout } = await execFileAsync(
        "sh",
        [
            "server/deploy/deploy-lock.sh",
            "--acquire",
            String(project || ""),
            String(owner || "setup-ui"),
            String(coreNs || ""),
            String(appsNs || ""),
            String(kubeContext || ""),
            String(webPort || ""),
        ],
        { env: childEnv, timeoutMs: 15_000 },
    );
    let lockPath = "";
    let token = "";
    for (const line of stdout.split(/\r?\n/)) {
        if (line.startsWith("LOCK_PATH=")) lockPath = line.slice("LOCK_PATH=".length).trim();
        else if (line.startsWith("LOCK_TOKEN=")) token = line.slice("LOCK_TOKEN=".length).trim();
    }
    if (!lockPath || !token) {
        throw new Error("获取本机项目互斥锁返回格式异常");
    }
    return {
        lockPath,
        lockDir: path.dirname(lockPath),
        token,
    };
}

export async function releaseHostDeployLock(lockInfo, env = process.env) {
    if (!lockInfo?.lockPath || !lockInfo?.token) return;
    try {
        await execFileAsync(
            "sh",
            ["server/deploy/deploy-lock.sh", "--release", lockInfo.lockPath, lockInfo.token],
            { env, timeoutMs: 10_000 },
        );
    } catch {
        // 清理阶段不覆盖主退出结果
    }
}

export function probeIpv4PortFree(port) {
    const numericPort = Number(port);
    return new Promise((resolve) => {
        const tester = net.createServer();
        let settled = false;
        const done = (result) => {
            if (settled) return;
            settled = true;
            resolve(result);
        };
        tester.once("error", (err) => {
            done({
                free: false,
                code: err?.code || "ERR",
                error: err instanceof Error ? err.message : String(err),
            });
        });
        tester.listen({ host: "127.0.0.1", port: numericPort, exclusive: true }, () => {
            tester.close(() => done({ free: true }));
        });
    });
}

export async function waitIpv4PortFree(port, timeoutMs = 15_000, pollMs = 120, probeFn = probeIpv4PortFree) {
    const deadline = Date.now() + timeoutMs;
    let last = { free: false, code: "TIMEOUT", error: "等待端口释放超时" };
    while (Date.now() <= deadline) {
        last = await probeFn(port);
        if (last.free) return last;
        await new Promise((r) => setTimeout(r, pollMs));
    }
    return last;
}

export async function inspectHostPortConflicts({
    webPort,
    gatewayPort,
    giteaPort,
    lockedEnv = {},
    localEntry = null,
    ownListeningPort = null,
    probePort = probeIpv4PortFree,
}) {
    const ownEntryPorts = new Set();
    if (localEntry?.exists && Number(localEntry.replicas || 0) > 0) {
        for (const p of [localEntry.webPort, localEntry.gatewayPort, localEntry.giteaPort]) {
            if (Number.isInteger(Number(p)) && Number(p) > 0) ownEntryPorts.add(Number(p));
        }
    }
    const items = [
        { key: "WEB_CLIENT_PORT", field: "webClientPort", label: "Web 入口端口", port: Number(webPort) },
        { key: "GATEWAY_PORT", field: "gatewayPort", label: "Gateway 端口", port: Number(gatewayPort) },
        {
            key: "GITEA_REGISTRY_ENTRY_PORT",
            field: "giteaRegistryEntryPort",
            label: "镜像入口端口",
            port: Number(giteaPort),
        },
    ];
    let webConflict = null;
    const lockedConflicts = [];
    const editableConflicts = [];
    const allConflicts = [];

    for (const item of items) {
        if (!Number.isInteger(item.port) || item.port < 1 || item.port > 65535) continue;
        if (ownListeningPort && item.port === Number(ownListeningPort)) continue;
        if (ownEntryPorts.has(item.port)) continue;
        const probe = await probePort(item.port);
        if (probe.free) continue;
        const conflict = {
            ...item,
            code: probe.code || "EADDRINUSE",
            error: `${item.label}（127.0.0.1:${item.port}）已被宿主机其他进程占用`,
        };
        allConflicts.push(conflict);
        if (item.key === "WEB_CLIENT_PORT") {
            webConflict = conflict;
        } else if (lockedEnv[item.key]) {
            lockedConflicts.push(conflict);
        } else {
            editableConflicts.push(conflict);
        }
    }

    return {
        webConflict,
        lockedConflicts,
        editableConflicts,
        allConflicts,
    };
}

function httpRequestLoopback({ host, family, port, method, reqPath, headers = {}, body = null, timeoutMs = 4_000 }) {
    return new Promise((resolve, reject) => {
        const req = http.request(
            {
                host,
                family,
                port: Number(port),
                method,
                path: reqPath,
                headers,
                timeout: timeoutMs,
            },
            (res) => {
                const chunks = [];
                let total = 0;
                res.on("data", (chunk) => {
                    total += chunk.length;
                    if (total <= 256 * 1024) chunks.push(chunk);
                });
                res.on("end", () => {
                    resolve({
                        status: res.statusCode || 0,
                        headers: res.headers || {},
                        body: Buffer.concat(chunks).toString("utf8"),
                    });
                });
                res.on("error", reject);
            },
        );
        req.on("timeout", () => {
            const err = new Error(`请求 ${host}:${port}${reqPath} 超时`);
            err.code = "ETIMEDOUT";
            req.destroy(err);
        });
        req.on("error", reject);
        if (body !== null && body !== undefined) {
            req.end(body);
        } else {
            req.end();
        }
    });
}

export async function probeFormalWebOnce({
    port,
    expectedHostVersion = readExpectedHostVersion(),
    timeoutMs = 4_000,
}) {
    const p = Number(port);
    const canonicalHost = p === 80 ? "localhost" : `localhost:${p}`;
    const canonicalOrigin = p === 80 ? "http://localhost" : `http://localhost:${p}`;

    // 1. 验证正式首页（严格走 IPv4 127.0.0.1 并指定规范 localhost Host，绝不携带向导凭据或 Cookie）
    let rootRes;
    try {
        rootRes = await httpRequestLoopback({
            host: "127.0.0.1",
            family: 4,
            port: p,
            method: "GET",
            reqPath: "/",
            headers: {
                Host: canonicalHost,
                Accept: "text/html,*/*;q=0.8",
                Connection: "close",
            },
            timeoutMs,
        });
    } catch (err) {
        return {
            ok: false,
            step: "root",
            error: `访问正式首页失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
        };
    }
    const rootCt = String(rootRes.headers["content-type"] || "");
    if (rootRes.status !== 200 || !/text\/html/i.test(rootCt) || !rootRes.body.trim()) {
        return {
            ok: false,
            step: "root",
            status: rootRes.status,
            error: `正式首页返回异常（HTTP ${rootRes.status}，Content-Type=${rootCt || "空"}）`,
        };
    }

    // 2. 验证 /host-version.json 的版本与构建信息，拦截过期 Web 镜像
    let verRes;
    try {
        verRes = await httpRequestLoopback({
            host: "127.0.0.1",
            family: 4,
            port: p,
            method: "GET",
            reqPath: "/host-version.json",
            headers: {
                Host: canonicalHost,
                Accept: "application/json",
                Connection: "close",
            },
            timeoutMs,
        });
    } catch (err) {
        return {
            ok: false,
            step: "host_version",
            error: `访问 /host-version.json 失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
        };
    }
    if (verRes.status !== 200) {
        return {
            ok: false,
            step: "host_version",
            status: verRes.status,
            error: `/host-version.json 返回 HTTP ${verRes.status}`,
        };
    }
    let hostVersion;
    try {
        hostVersion = JSON.parse(verRes.body);
    } catch {
        return {
            ok: false,
            step: "host_version",
            error: "/host-version.json 不是合法 JSON",
        };
    }
    if (
        !hostVersion ||
        typeof hostVersion.version !== "string" ||
        !hostVersion.version.trim() ||
        typeof hostVersion.build !== "string" ||
        !hostVersion.build.trim()
    ) {
        return {
            ok: false,
            step: "host_version",
            error: "/host-version.json 缺少有效的 version 或 build 字段",
        };
    }
    if (expectedHostVersion && hostVersion.version.trim() !== expectedHostVersion) {
        return {
            ok: false,
            step: "host_version",
            staleVersion: true,
            expectedHostVersion,
            hostVersion: {
                version: hostVersion.version.trim(),
                build: hostVersion.build.trim(),
            },
            error: `检测到正式网页镜像版本过期（当前运行 ${hostVersion.version.trim()}，期望 ${expectedHostVersion}）；请取消「跳过镜像构建」重新构建部署后核查`,
        };
    }

    // 3. 按真实协议调用 POST /auth/status，仅接受 setup_required / open / closed
    let authRes;
    try {
        authRes = await httpRequestLoopback({
            host: "127.0.0.1",
            family: 4,
            port: p,
            method: "POST",
            reqPath: "/auth/status",
            headers: {
                Host: canonicalHost,
                Origin: canonicalOrigin,
                "X-Skynet-Auth": "1",
                "Content-Type": "application/json",
                "Content-Length": "2",
                Connection: "close",
            },
            body: "{}",
            timeoutMs,
        });
    } catch (err) {
        return {
            ok: false,
            step: "auth_status",
            error: `调用正式认证状态接口失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
        };
    }
    if (authRes.status !== 200) {
        return {
            ok: false,
            step: "auth_status",
            status: authRes.status,
            error: `正式认证状态接口 POST /auth/status 返回 HTTP ${authRes.status}`,
        };
    }
    let authJson;
    try {
        authJson = JSON.parse(authRes.body);
    } catch {
        return {
            ok: false,
            step: "auth_status",
            error: "正式认证状态接口返回非 JSON 内容",
        };
    }
    if (!authJson || authJson.ok !== true || !VALID_AUTH_STATUSES.has(authJson.status)) {
        return {
            ok: false,
            step: "auth_status",
            error: `正式认证状态异常（ok=${String(authJson?.ok)}，status=${String(authJson?.status || "未知")}）`,
        };
    }

    return {
        ok: true,
        hostVersion: {
            version: hostVersion.version.trim(),
            build: hostVersion.build.trim(),
        },
        authStatus: authJson.status,
    };
}

export async function checkIpv6LoopbackConflict({
    port,
    expectedHostVersion = null,
    timeoutMs = 1_500,
}) {
    const p = Number(port);
    const canonicalHost = p === 80 ? "localhost" : `localhost:${p}`;
    try {
        const res = await httpRequestLoopback({
            host: "::1",
            family: 6,
            port: p,
            method: "GET",
            reqPath: "/host-version.json",
            headers: {
                Host: canonicalHost,
                Accept: "application/json",
                Connection: "close",
            },
            timeoutMs,
        });
        if (res.status === 200 && expectedHostVersion?.version && expectedHostVersion?.build) {
            try {
                const json = JSON.parse(res.body);
                if (
                    json?.version === expectedHostVersion.version &&
                    json?.build === expectedHostVersion.build
                ) {
                    return { conflict: false, checked: true, dualStackSameService: true };
                }
            } catch {
                // 非同服务 JSON，视为冲突
            }
        }
        return {
            conflict: true,
            checked: true,
            status: res.status,
            error: `检测到 IPv6 回环 [::1]:${p} 上存在其他监听进程（HTTP ${res.status}），浏览器访问 http://localhost:${p}/ 时可能被劫持到错误服务；请排查并停止占用 [::1]:${p} 的进程后再访问。`,
        };
    } catch (err) {
        const code = err?.code || "";
        if (
            code === "ECONNREFUSED" ||
            code === "EHOSTUNREACH" ||
            code === "ENETUNREACH" ||
            code === "EADDRNOTAVAIL" ||
            code === "EAFNOSUPPORT"
        ) {
            return { conflict: false, checked: true };
        }
        return {
            conflict: true,
            checked: true,
            code,
            error: `检测 IPv6 回环 [::1]:${p} 时发现异常响应（${code || sanitizeDiagnosticText(err.message)}），浏览器访问 localhost:${p} 可能受影响，请核查本机 [::1]:${p} 监听进程。`,
        };
    }
}

export async function verifyFormalWebReady({
    port,
    expectedHostVersion = readExpectedHostVersion(),
    probeOnce = probeFormalWebOnce,
    checkIpv6 = checkIpv6LoopbackConflict,
    timeoutMs = 45_000,
    pollMs = 500,
}) {
    const deadline = Date.now() + timeoutMs;
    let last = { ok: false, step: "root", error: "等待正式网页就绪超时" };
    while (true) {
        last = await probeOnce({ port, expectedHostVersion });
        if (last.ok) {
            const ipv6 = await checkIpv6({
                port,
                expectedHostVersion: last.hostVersion,
            });
            return {
                ok: true,
                hostVersion: last.hostVersion,
                authStatus: last.authStatus,
                ipv6,
            };
        }
        if (last.staleVersion) {
            return last;
        }
        if (Date.now() >= deadline) {
            return last;
        }
        await new Promise((r) => setTimeout(r, pollMs));
    }
}

export function createK8sAdapter(options = {}) {
    const baseEnv = options.env ?? process.env;
    const rawEnvFile =
        options.deployEnvFile ??
        (Object.prototype.hasOwnProperty.call(baseEnv, "DEPLOY_ENV_FILE") &&
        baseEnv.DEPLOY_ENV_FILE !== undefined
            ? baseEnv.DEPLOY_ENV_FILE
            : "server/.deploy.env");
    if (!rawEnvFile) {
        throw new Error("DEPLOY_ENV_FILE 不能为空（来源：环境变量）");
    }
    const envFilePath = path.resolve(REPO_ROOT, rawEnvFile);
    let pinnedTarget = null;

    const buildResolveEnv = () => {
        const overrideEnv = { ...baseEnv };
        if (options.deployEnvFile !== undefined) {
            overrideEnv.DEPLOY_ENV_FILE = rawEnvFile;
        }
        if (options.appProject !== undefined) overrideEnv.APP_PROJECT = options.appProject;
        if (options.coreNamespace !== undefined) overrideEnv.CORE_NAMESPACE = options.coreNamespace;
        if (options.appsNamespace !== undefined) overrideEnv.APPS_NAMESPACE = options.appsNamespace;
        if (options.kubeContext !== undefined) overrideEnv.KUBE_CONTEXT = options.kubeContext;
        return overrideEnv;
    };

    const resolveEffectiveConfig = () => {
        const hashBefore = readFileHashOrMissing(envFilePath);
        const resolveEnv = buildResolveEnv();
        let stdout;
        try {
            stdout = execFileSync("sh", ["server/deploy/deploy-env.sh", "--resolve"], {
                cwd: REPO_ROOT,
                env: resolveEnv,
                encoding: "utf8",
                stdio: ["ignore", "pipe", "pipe"],
            });
        } catch (err) {
            const msg = String(err?.stderr || err?.stdout || err?.message || "解析部署配置失败").trim();
            throw new Error(msg);
        }
        const hashAfter = readFileHashOrMissing(envFilePath);
        if (hashBefore !== hashAfter) {
            throw new Error("部署配置文件在读取期间发生外部变更，请重新启动安装向导");
        }
        const resolved = parseDeployEnvResolveOutput(stdout);
        return { ...resolved, fileHash: hashAfter };
    };

    const getKubeContext = () => {
        if (pinnedTarget?.kubeContext) return pinnedTarget.kubeContext;
        if (options.kubeContext !== undefined) return options.kubeContext;
        try {
            return resolveEffectiveConfig().values.KUBE_CONTEXT || "";
        } catch {
            return baseEnv.KUBE_CONTEXT ?? "";
        }
    };

    const kctl =
        typeof options.kctl === "function"
            ? options.kctl
            : (args, opts = {}) => {
                  const ctx = getKubeContext();
                  const fullArgs = ctx ? ["--context", ctx, ...args] : args;
                  return execFileAsync("kubectl", fullArgs, {
                      ...opts,
                      env: opts.env ?? baseEnv,
                  });
              };

    const inspectTarget = async ({
        project,
        coreNs,
        appsNs,
        kubeContext = "",
        boundClusterUid = "",
        expected = null,
    }) => {
        if (typeof options.inspectTarget === "function") {
            return options.inspectTarget({
                project,
                coreNs,
                appsNs,
                kubeContext,
                boundClusterUid,
                expected,
            });
        }
        // 当单测注入假 kctl 时，直接通过 kctl 核对基础对象；真实环境统一走 server/deploy/deploy-target.sh。
        if (typeof options.kctl === "function") {
            const entry = await inspectLocalEntry(coreNs);
            return {
                kubeContext: kubeContext || "mock-ctx",
                contextExplicit: Boolean(kubeContext),
                clusterName: "mock-cluster",
                clusterServer: "https://127.0.0.1:6443",
                clusterUid: boundClusterUid || "mock-cluster-uid",
                coreNsExists: true,
                coreNsUid: "mock-core-uid",
                appsNsExists: true,
                appsNsUid: "mock-apps-uid",
                policiesState: "absent",
                localEntry: entry,
            };
        }
        const targetEnv = { ...baseEnv };
        if (expected?.kubeContext) targetEnv.SKYNET_EXPECTED_CONTEXT = expected.kubeContext;
        if (expected?.clusterName) targetEnv.SKYNET_EXPECTED_CLUSTER_NAME = expected.clusterName;
        if (expected?.clusterServer) targetEnv.SKYNET_EXPECTED_CLUSTER_SERVER = expected.clusterServer;
        if (expected?.clusterUid) targetEnv.SKYNET_EXPECTED_CLUSTER_UID = expected.clusterUid;
        const { stdout } = await execFileAsync(
            "sh",
            [
                "server/deploy/deploy-target.sh",
                "--inspect",
                String(project),
                String(coreNs),
                String(appsNs),
                String(kubeContext || ""),
                String(boundClusterUid || ""),
            ],
            { env: targetEnv, timeoutMs: 30_000 },
        );
        return parseDeployTargetInspectOutput(stdout);
    };

    const resolveProject = async ({ verifyTarget = true } = {}) => {
        const effective = resolveEffectiveConfig();
        const project = effective.values.APP_PROJECT;
        const coreNs = effective.values.CORE_NAMESPACE;
        const appsNs = effective.values.APPS_NAMESPACE;
        const reqCtx = effective.values.KUBE_CONTEXT || "";
        const boundClusterUid = effective.values.DEPLOY_CLUSTER_UID || "";
        let targetInfo = null;
        if (verifyTarget) {
            targetInfo = await inspectTarget({
                project,
                coreNs,
                appsNs,
                kubeContext: reqCtx,
                boundClusterUid,
                expected: pinnedTarget,
            });
            if (!pinnedTarget) {
                pinnedTarget = {
                    kubeContext: targetInfo.kubeContext,
                    contextExplicit: targetInfo.contextExplicit,
                    clusterName: targetInfo.clusterName,
                    clusterServer: targetInfo.clusterServer,
                    clusterUid: targetInfo.clusterUid,
                };
            }
        }
        return {
            project,
            coreNs,
            appsNs,
            kubeContext: targetInfo?.kubeContext || reqCtx,
            contextExplicit: targetInfo ? targetInfo.contextExplicit : Boolean(reqCtx),
            clusterName: targetInfo?.clusterName || "",
            clusterServer: targetInfo?.clusterServer || "",
            clusterUid: targetInfo?.clusterUid || boundClusterUid,
            coreNsExists: targetInfo ? targetInfo.coreNsExists : true,
            coreNsUid: targetInfo?.coreNsUid || "",
            appsNsExists: targetInfo ? targetInfo.appsNsExists : true,
            appsNsUid: targetInfo?.appsNsUid || "",
            policiesState: targetInfo?.policiesState || "absent",
            localEntry: targetInfo?.localEntry || null,
            effective,
        };
    };

    const checkNodePidsLimit = async () => {
        const { stdout } = await kctl([
            "get",
            "nodes",
            "-o",
            "jsonpath={.items[*].metadata.name}",
        ]);
        const nodeNames = stdout.trim().split(/\s+/).filter(Boolean);
        if (nodeNames.length === 0) {
            return { ok: false, nodes: [], error: "找不到可用的 Kubernetes 节点" };
        }
        const nodes = [];
        for (const name of nodeNames) {
            try {
                const raw = await kctl([
                    "get",
                    "--raw",
                    `/api/v1/nodes/${name}/proxy/configz`,
                ]);
                const m = /"podPidsLimit":(-?\d+)/.exec(raw.stdout);
                const limit = m ? Number(m[1]) : -1;
                nodes.push({ name, podPidsLimit: limit, ok: limit > 0 });
            } catch (err) {
                nodes.push({
                    name,
                    podPidsLimit: -1,
                    ok: false,
                    error: err instanceof Error ? err.message : String(err),
                });
            }
        }
        return {
            ok: nodes.every((n) => n.ok),
            nodes,
        };
    };

    const createCoreNamespaceFromManifest = async (project, coreNs) => {
        const nsYamlPath = path.join(REPO_ROOT, "deploy/k8s/base/namespaces.yaml");
        const raw = fs.readFileSync(nsYamlPath, "utf8");
        const docs = raw
            .split(/^---$/m)
            .map((d) => d.trim())
            .filter(Boolean);
        const coreTemplate = docs.find((d) => d.includes("name: skynet-agent-core"));
        if (!coreTemplate) {
            throw new Error("未在 deploy/k8s/base/namespaces.yaml 找到核心 Namespace 模板");
        }
        const manifest = coreTemplate
            .replace(/skynet-agent-core/g, coreNs)
            .replace(/skynet-agent/g, project);
        const { stdout } = await kctl(["create", "-f", "-", "-o", "json"], { input: manifest });
        const created = JSON.parse(stdout || "{}");
        const uid = String(created?.metadata?.uid || "");
        if (!uid) {
            throw new Error(`创建核心命名空间 ${coreNs} 后未返回有效 UID`);
        }
        return { uid };
    };

    const readSecret = async (ns, name) => {
        const { stdout } = await kctl([
            "-n",
            ns,
            "get",
            "secret",
            name,
            "--ignore-not-found",
            "-o",
            "json",
        ]);
        const trimmed = stdout.trim();
        if (!trimmed) {
            return null;
        }
        const parsed = JSON.parse(trimmed);
        return decodeSecretData(parsed);
    };

    const applySecret = async (ns, name, project, stringData, annotations = null) => {
        const metadata = {
            name,
            namespace: ns,
            labels: { "skynet.io/project": project },
        };
        if (annotations && Object.keys(annotations).length > 0) {
            metadata.annotations = annotations;
        }
        const manifest = JSON.stringify({
            apiVersion: "v1",
            kind: "Secret",
            metadata,
            type: "Opaque",
            stringData,
        });
        const { stdout } = await kctl(["apply", "-f", "-", "-o", "jsonpath={.metadata.resourceVersion}"], {
            input: manifest,
        });
        return { resourceVersion: String(stdout || "").trim() };
    };

    const deleteSecret = async (ns, name) => {
        await kctl(["-n", ns, "delete", "secret", name, "--ignore-not-found"]);
    };

    const inspectLocalEntry = async (coreNs) => {
        const { stdout } = await kctl([
            "-n",
            coreNs,
            "get",
            "deploy/local-entry",
            "--ignore-not-found",
            "-o",
            "json",
        ]);
        const trimmed = stdout.trim();
        if (!trimmed) {
            return {
                exists: false,
                uid: "",
                projectLabel: "",
                replicas: 0,
                readyReplicas: 0,
                webPort: null,
                gatewayPort: null,
                giteaPort: null,
            };
        }
        const obj = JSON.parse(trimmed);
        const envList = obj?.spec?.template?.spec?.containers?.[0]?.env ?? [];
        const envPort = (name) => {
            const found = envList.find((e) => e.name === name)?.value;
            const m = /:(\d+)$/.exec(String(found ?? ""));
            return m ? Number(m[1]) : null;
        };
        return {
            exists: true,
            uid: String(obj?.metadata?.uid ?? ""),
            projectLabel: String(obj?.metadata?.labels?.["skynet.io/project"] ?? ""),
            replicas: Number(obj?.spec?.replicas ?? 0),
            readyReplicas: Number(obj?.status?.readyReplicas ?? 0),
            webPort: envPort("LOCAL_WEB_LISTEN"),
            gatewayPort: envPort("LOCAL_GATEWAY_LISTEN"),
            giteaPort: envPort("LOCAL_GITEA_REGISTRY_LISTEN"),
        };
    };

    const scaleLocalEntry = async (coreNs, replicas) => {
        await kctl([
            "-n",
            coreNs,
            "scale",
            "deploy/local-entry",
            `--replicas=${replicas}`,
        ]);
        if (replicas === 0) {
            await kctl([
                "-n",
                coreNs,
                "wait",
                "--for=delete",
                "pod",
                "-l",
                "skynet.io/component=local-entry",
                "--timeout=45s",
            ]).catch(() => {});
        } else {
            await kctl([
                "-n",
                coreNs,
                "rollout",
                "status",
                "deploy/local-entry",
                "--timeout=60s",
            ]);
        }
    };

    const hasBuiltinMongoPvc = async (ns) => {
        const { stdout } = await kctl([
            "-n",
            ns,
            "get",
            "pvc",
            "-l",
            "skynet.io/component=mongodb",
            "--ignore-not-found",
            "-o",
            "name",
        ]);
        return stdout.trim().length > 0;
    };

    const runEphemeralMongoPod = async ({
        project,
        coreNs,
        coreNsExists = true,
        script,
        envMap,
        timeoutSec = 90,
    }) => {
        let probeNs = coreNs;
        let createdTempNs = false;
        let tempNsUid = "";
        const podCleanupWarnings = [];

        if (!coreNsExists) {
            probeNs = `skynet-setup-probe-${crypto.randomBytes(6).toString("hex")}`;
            const nsManifest = JSON.stringify({
                apiVersion: "v1",
                kind: "Namespace",
                metadata: {
                    name: probeNs,
                    labels: {
                        "skynet.io/project": project,
                        "skynet.io/setup-probe-ns": "true",
                    },
                },
            });
            const { stdout: nsOut } = await kctl(["create", "-f", "-", "-o", "json"], {
                input: nsManifest,
            });
            const nsObj = JSON.parse(nsOut || "{}");
            tempNsUid = String(nsObj?.metadata?.uid || "");
            if (!tempNsUid) {
                throw new Error(`创建临时探测命名空间 ${probeNs} 未返回有效 UID`);
            }
            createdTempNs = true;
        }

        const podName = `skynet-mongo-probe-${crypto.randomBytes(6).toString("hex")}`;
        const envList = Object.entries(envMap).map(([name, value]) => ({
            name,
            value: String(value ?? ""),
        }));
        const podManifest = JSON.stringify({
            apiVersion: "v1",
            kind: "Pod",
            metadata: {
                name: podName,
                namespace: probeNs,
                labels: {
                    "skynet.io/project": project,
                    "skynet.io/setup-probe": "true",
                },
            },
            spec: {
                restartPolicy: "Never",
                automountServiceAccountToken: false,
                securityContext: {
                    runAsNonRoot: true,
                    runAsUser: 999,
                    seccompProfile: { type: "RuntimeDefault" },
                },
                containers: [
                    {
                        name: "probe",
                        image: "mongo:8.0",
                        imagePullPolicy: "IfNotPresent",
                        command: ["mongosh", "--nodb", "--quiet", "--norc", "--eval", script],
                        env: [
                            { name: "HOME", value: "/tmp" },
                            ...envList,
                        ],
                        securityContext: {
                            allowPrivilegeEscalation: false,
                            capabilities: { drop: ["ALL"] },
                        },
                        resources: {
                            requests: { cpu: "50m", memory: "128Mi" },
                            limits: { cpu: "500m", memory: "512Mi" },
                        },
                    },
                ],
            },
        });

        try {
            await kctl(["create", "-f", "-"], { input: podManifest });
            const deadline = Date.now() + timeoutSec * 1000;
            let phase = "";
            while (Date.now() < deadline) {
                const { stdout } = await kctl([
                    "-n",
                    probeNs,
                    "get",
                    "pod",
                    podName,
                    "-o",
                    "jsonpath={.status.phase}",
                ]);
                phase = stdout.trim();
                if (phase === "Succeeded" || phase === "Failed") break;
                await new Promise((r) => setTimeout(r, 800));
            }
            if (phase !== "Succeeded" && phase !== "Failed") {
                throw new Error(`临时 MongoDB 探测 Pod 超时（阶段=${phase || "未知"}）`);
            }
            const { stdout: logs } = await kctl(["-n", probeNs, "logs", podName]).catch((err) => ({
                stdout: err.stdout || "",
            }));
            const parsed = parseMongoProbeOutput(logs);
            return { parsed, podCleanupWarnings };
        } finally {
            try {
                await kctl([
                    "-n",
                    probeNs,
                    "delete",
                    "pod",
                    podName,
                    "--ignore-not-found",
                    "--wait=true",
                    "--timeout=30s",
                ]);
            } catch (err) {
                podCleanupWarnings.push({
                    kind: "pod",
                    namespace: probeNs,
                    name: podName,
                    error: err instanceof Error ? err.message : String(err),
                });
            }
            if (createdTempNs) {
                try {
                    const { stdout: checkOut } = await kctl([
                        "get",
                        "namespace",
                        probeNs,
                        "-o",
                        'jsonpath={.metadata.uid}{"\\t"}{.metadata.labels.skynet\\.io/project}{"\\t"}{.metadata.labels.skynet\\.io/setup-probe-ns}',
                    ]);
                    const [curUid, curProj, curFlag] = checkOut.trim().split("\t");
                    if (curUid !== tempNsUid || curProj !== project || curFlag !== "true") {
                        throw new Error(
                            `临时探测命名空间 ${probeNs} 归属校验不一致（期望 UID=${tempNsUid}，实际=${curUid || "空"}），已停止自动删除`,
                        );
                    }
                    await kctl([
                        "delete",
                        "namespace",
                        probeNs,
                        "--wait=true",
                        "--timeout=45s",
                    ]);
                } catch (err) {
                    podCleanupWarnings.push({
                        kind: "namespace",
                        name: probeNs,
                        error: err instanceof Error ? err.message : String(err),
                    });
                }
            }
        }
    };

    const probeMongo = async ({ project, coreNs, coreNsExists = true, mongo, mode = "full" }) => {
        const probeName = generateMongoProbeName();
        const pwd1 = `SkynetProbe1_${crypto.randomBytes(12).toString("hex")}`;
        const pwd2 = `SkynetProbe2_${crypto.randomBytes(12).toString("hex")}`;
        const { parsed, podCleanupWarnings } = await runEphemeralMongoPod({
            project,
            coreNs,
            coreNsExists,
            script: buildMongoProbeScript(),
            envMap: {
                PROBE_HOST: mongo.host,
                PROBE_PORT: String(mongo.port || 27017),
                PROBE_AUTHDB: mongo.authdb || "admin",
                PROBE_DBNAME: mongo.name || "skynet_agent",
                PROBE_USER: mongo.username,
                PROBE_PASS: mongo.password,
                PROBE_USER_AUTHDB: "app_credentials",
                PROBE_NAME: probeName,
                PROBE_PWD1: pwd1,
                PROBE_PWD2: pwd2,
                PROBE_MODE: mode,
            },
        });
        parsed.cleanupWarnings = [
            ...(parsed.cleanupWarnings ?? []),
            ...podCleanupWarnings,
        ];
        return parsed;
    };

    const syncGiteaCredsToMongo = async ({ project, coreNs, coreNsExists = true, mongo, gitea }) => {
        const { parsed, podCleanupWarnings } = await runEphemeralMongoPod({
            project,
            coreNs,
            coreNsExists,
            script: buildSyncGiteaCredsScript(),
            envMap: {
                PROBE_HOST: mongo.host,
                PROBE_PORT: String(mongo.port || 27017),
                PROBE_AUTHDB: mongo.authdb || "admin",
                PROBE_DBNAME: mongo.name || "skynet_agent",
                PROBE_USER: mongo.username,
                PROBE_PASS: mongo.password,
                SYNC_GITEA_USER: gitea.username || "",
                SYNC_GITEA_PASS: gitea.password || "",
                SYNC_GITEA_TOKEN: gitea.token || "",
            },
        });
        if (!parsed.ok) {
            throw new Error(
                `向目标 MongoDB 同步外部 Gitea 管理员凭据失败：${parsed.error || "未知错误"}`,
            );
        }
        return { cleanupWarnings: podCleanupWarnings };
    };

    const readK3sMirrorConfig = async (registryHost, entryPort) => {
        const readFileSafe = (p) => {
            try {
                return fs.readFileSync(p, "utf8");
            } catch {
                return "";
            }
        };
        let registriesYaml = readFileSafe("/etc/rancher/k3s/registries.yaml");
        let certsHostsToml = readFileSafe(
            `/var/lib/rancher/k3s/agent/etc/containerd/certs.d/${registryHost}/hosts.toml`,
        );
        const kubeContext = getKubeContext();
        if (!registriesYaml && !certsHostsToml && process.platform === "darwin" && kubeContext) {
            try {
                const { stdout: ry } = await execFileAsync("orb", [
                    "-m",
                    kubeContext,
                    "-u",
                    "root",
                    "sh",
                    "-c",
                    "cat /etc/rancher/k3s/registries.yaml 2>/dev/null || true",
                ]);
                registriesYaml = ry;
                const { stdout: ct } = await execFileAsync("orb", [
                    "-m",
                    kubeContext,
                    "-u",
                    "root",
                    "sh",
                    "-c",
                    `cat /var/lib/rancher/k3s/agent/etc/containerd/certs.d/${registryHost}/hosts.toml 2>/dev/null || true`,
                ]);
                certsHostsToml = ct;
            } catch {
                // 忽略非 OrbStack 环境
            }
        }
        return checkK3sRegistryMirror({
            registriesYaml,
            certsHostsToml,
            registryHost,
            entryPort,
        });
    };

    const inspectExisting = async ({
        project,
        coreNs,
        coreNsExists = true,
        localEntry = null,
        effective,
    }) => {
        const eff = effective || resolveEffectiveConfig();
        const deployEnv = eff.fileValues || {};
        let mongoSec = null;
        let giteaSec = null;
        let builtinMongoBackup = null;
        let hasMongoPvc = false;
        let k8sReadFailed = false;
        let k8sReadError = "";
        if (coreNsExists) {
            try {
                mongoSec = await readSecret(coreNs, "skynet-mongo-config");
                giteaSec = await readSecret(coreNs, "skynet-gitea-admin");
                builtinMongoBackup = await readSecret(coreNs, "skynet-mongo-config-builtin-backup");
                hasMongoPvc = await hasBuiltinMongoPvc(coreNs);
            } catch (err) {
                k8sReadFailed = true;
                k8sReadError = sanitizeDiagnosticText(
                    err instanceof Error ? err.message : String(err),
                );
            }
        }
        const entryExists = Boolean(localEntry?.exists);
        const hasAnyConfig = Boolean(
            k8sReadFailed || mongoSec || giteaSec || builtinMongoBackup || hasMongoPvc || entryExists,
        );

        const deployMode =
            mongoSec && mongoSec.host !== `mongodb.${coreNs}.svc`
                ? "external-local"
                : mongoSec
                  ? "local"
                  : deployEnv.DEPLOY_MODE || "local";
        const existingGatewayPort = entryExists ? Number(localEntry.gatewayPort || 0) || null : null;
        const existingWebPort = entryExists ? Number(localEntry.webPort || 0) || null : null;
        const existingGiteaPort = entryExists ? Number(localEntry.giteaPort || 0) || null : null;

        let initialized = false;
        let hasBusinessApps = false;
        let businessAppCount = 0;
        let inspectWarning = "";
        let inspectFailed = false;
        let cleanupWarnings = [];

        if (k8sReadFailed) {
            inspectFailed = true;
            inspectWarning = `读取集群 Secret / PVC 状态失败，无法确认旧库状态：${k8sReadError}`;
        } else if (mongoSec && mongoSec.host && mongoSec.username && mongoSec.password) {
            try {
                const probe = await probeMongo({
                    project,
                    coreNs,
                    coreNsExists,
                    mongo: {
                        host: mongoSec.host,
                        port: Number(mongoSec.port || 27017),
                        authdb: mongoSec.authdb || "admin",
                        name: mongoSec.name || "skynet_agent",
                        username: mongoSec.username,
                        password: mongoSec.password,
                    },
                    mode: "inspect",
                });
                cleanupWarnings = sanitizeCleanupWarnings(probe.cleanupWarnings);
                if (probe.ok) {
                    initialized = Boolean(probe.hasBootstrap);
                    businessAppCount = Number(probe.businessAppCount || 0);
                    hasBusinessApps = Boolean(probe.hasBusinessApps || businessAppCount > 0);
                } else {
                    inspectFailed = true;
                    inspectWarning = sanitizeDiagnosticText(
                        probe.error || "未能探测现存数据库状态",
                    );
                }
            } catch (err) {
                inspectFailed = true;
                inspectWarning = sanitizeDiagnosticText(
                    err instanceof Error ? err.message : String(err),
                );
            }
        } else if (hasAnyConfig) {
            inspectFailed = true;
            inspectWarning = "检测到集群存在已有配置或内置 MongoDB 数据卷，但缺少完整 MongoDB Secret，无法确认旧库状态";
        }

        const splitCidrs = (raw) =>
            String(raw ?? "")
                .split(/[,\s]+/)
                .map((s) => s.trim())
                .filter(Boolean);

        return {
            hasAnyConfig,
            k8sReadFailed,
            localEntryExists: entryExists,
            deployMode,
            gatewayPort: existingGatewayPort,
            webClientPort: existingWebPort,
            giteaRegistryEntryPort: existingGiteaPort,
            initialized,
            inspectFailed,
            hasBusinessApps,
            businessAppCount,
            hasBuiltinMongoPvc: hasMongoPvc,
            builtinBackupAvailable: Boolean(builtinMongoBackup),
            builtinBackupInitialized: builtinMongoBackup?.was_initialized === "1",
            inspectWarning,
            cleanupWarnings,
            mongo: mongoSec
                ? {
                      host: mongoSec.host || "",
                      port: Number(mongoSec.port || 27017),
                      authdb: mongoSec.authdb || "admin",
                      name: mongoSec.name || "skynet_agent",
                      username: mongoSec.username || "",
                      usernameMasked: maskUser(mongoSec.username),
                      passwordConfigured: Boolean(mongoSec.password),
                      egressCidrs: splitCidrs(
                          mongoSec.egress_cidrs || deployEnv.MONGO_EGRESS_CIDRS,
                      ),
                  }
                : null,
            gitea: giteaSec
                ? {
                      url: giteaSec.url || "",
                      org: giteaSec.org || "skynet-apps",
                      registryHost: giteaSec.registry_host || "",
                      insecure:
                          giteaSec.insecure === "1" || giteaSec.insecure === "true",
                      username: giteaSec.username || "",
                      usernameMasked: maskUser(giteaSec.username),
                      passwordConfigured: Boolean(giteaSec.password),
                      tokenConfigured: Boolean(giteaSec.token),
                      egressCidrs: splitCidrs(
                          giteaSec.egress_cidrs || deployEnv.GITEA_EGRESS_CIDRS,
                      ),
                  }
                : null,
        };
    };

    const runLocalPullSelfTest = async ({ project, coreNs, appsNs, entryPort }) => {
        const registryHost = `gitea.${coreNs}.svc:3000`;
        const mirror = await readK3sMirrorConfig(registryHost, entryPort);
        const pullSec = await readSecret(appsNs, "skynet-apps-gitea-pull");
        if (!pullSec || !pullSec[".dockerconfigjson"]) {
            return {
                ok: false,
                mirror,
                message: `${appsNs}/skynet-apps-gitea-pull 拉镜 Secret 尚未就绪，请等待 App Center 初始化完成后重试`,
            };
        }
        if (!mirror.configured) {
            return {
                ok: false,
                mirror,
                message: `未检测到 k3s 节点配置 ${registryHost} -> 127.0.0.1:${entryPort} 镜像转发，请先按提示写入 /etc/rancher/k3s/registries.yaml 并重启 k3s`,
            };
        }

        const probeTag = `probe-${crypto.randomBytes(4).toString("hex")}`;
        const probeRepo = "setup-pull-probe";
        const giteaSec = await readSecret(coreNs, "skynet-gitea-admin");
        const org = giteaSec?.org || "skynet-apps";
        const probeImage = `${registryHost}/${org}/${probeRepo}:${probeTag}`;
        const podName = `skynet-pull-check-${crypto.randomBytes(4).toString("hex")}`;

        let pushed = false;
        const cleanupWarnings = [];
        try {
            const { stdout: acPod } = await kctl([
                "-n",
                coreNs,
                "get",
                "pod",
                "-l",
                "skynet.io/component=app-center",
                "-o",
                "jsonpath={.items[0].metadata.name}",
            ]);
            const appCenterPod = acPod.trim();
            if (!appCenterPod) {
                throw new Error("未找到运行中的 app-center Pod");
            }

            const pushScript = `
set -eu
AUTH_DIR=$(mktemp -d)
trap 'rm -rf "$AUTH_DIR"' EXIT
USER=$(cat /gitea-admin/username)
PASS=$(cat /gitea-admin/password)
dd if=/dev/zero of="$AUTH_DIR/empty.tar" bs=1024 count=1 2>/dev/null
DOCKER_CONFIG="$AUTH_DIR" crane auth login --insecure "${registryHost}" -u "$USER" -p "$PASS" >/dev/null
DOCKER_CONFIG="$AUTH_DIR" crane append --insecure --oci-empty-base --new_tag "${probeImage}" -f "$AUTH_DIR/empty.tar" >/dev/null
`;
            await kctl(["-n", coreNs, "exec", appCenterPod, "--", "sh", "-ec", pushScript]);
            pushed = true;

            const podManifest = JSON.stringify({
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: podName,
                    namespace: appsNs,
                    labels: {
                        "skynet.io/project": project,
                        "skynet.io/setup-probe": "true",
                    },
                },
                spec: {
                    restartPolicy: "Never",
                    automountServiceAccountToken: false,
                    imagePullSecrets: [{ name: "skynet-apps-gitea-pull" }],
                    containers: [
                        {
                            name: "probe",
                            image: probeImage,
                            imagePullPolicy: "Always",
                            command: ["/nonexistent"],
                        },
                    ],
                },
            });
            await kctl(["apply", "-f", "-"], { input: podManifest });

            const deadline = Date.now() + 45_000;
            let pulled = false;
            let lastReason = "";
            while (Date.now() < deadline) {
                const { stdout: evOut } = await kctl([
                    "-n",
                    appsNs,
                    "get",
                    "events",
                    "--field-selector",
                    `involvedObject.name=${podName}`,
                    "-o",
                    "json",
                ]);
                const events = JSON.parse(evOut).items ?? [];
                for (const ev of events) {
                    if (ev.reason === "Pulled") {
                        pulled = true;
                        break;
                    }
                    if (ev.reason === "Failed" && /pull/i.test(ev.message || "")) {
                        lastReason = ev.message;
                    }
                }
                if (pulled) break;
                await new Promise((r) => setTimeout(r, 1000));
            }
            if (!pulled) {
                throw new Error(
                    lastReason || "等待节点经 skynet-apps-gitea-pull 拉取内置 Gitea 镜像超时",
                );
            }
            return {
                ok: true,
                mirror,
                message: `带鉴权拉镜自检通过：k3s 节点已成功凭只读拉镜 Secret 从 ${probeImage} 拉取私有 OCI 镜像`,
                cleanupWarnings,
            };
        } catch (err) {
            return {
                ok: false,
                mirror,
                message: `带鉴权拉镜自检失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
                cleanupWarnings,
            };
        } finally {
            await kctl([
                "-n",
                appsNs,
                "delete",
                "pod",
                podName,
                "--ignore-not-found",
                "--wait=false",
            ]).catch((err) => {
                cleanupWarnings.push({
                    kind: "pod",
                    namespace: appsNs,
                    name: podName,
                    error: sanitizeDiagnosticText(
                        err instanceof Error ? err.message : String(err),
                    ),
                });
            });
            if (pushed && giteaSec?.url && giteaSec?.username && giteaSec?.password) {
                const cleanScript = `
set -eu
AUTH_DIR=$(mktemp -d)
trap 'rm -rf "$AUTH_DIR"' EXIT
USER=$(cat /gitea-admin/username)
PASS=$(cat /gitea-admin/password)
DOCKER_CONFIG="$AUTH_DIR" crane auth login --insecure "${registryHost}" -u "$USER" -p "$PASS" >/dev/null
DOCKER_CONFIG="$AUTH_DIR" crane delete --insecure "${probeImage}" >/dev/null
`;
                await kctl([
                    "-n",
                    coreNs,
                    "exec",
                    "deploy/app-center",
                    "--",
                    "sh",
                    "-ec",
                    cleanScript,
                ]).catch((err) => {
                    cleanupWarnings.push({
                        kind: "oci-image",
                        name: probeImage,
                        error: sanitizeDiagnosticText(
                            err instanceof Error ? err.message : String(err),
                        ),
                    });
                });
            }
        }
    };

    const writeDeployEnv = (target, writeOpts = {}) => {
        const eff = resolveEffectiveConfig();
        if (eff.ignoreDeployEnv) {
            throw new Error(
                "已设置 IGNORE_DEPLOY_ENV=1，向导不会覆盖已有部署文件；请改用独立的 DEPLOY_ENV_FILE 路径或取消 IGNORE_DEPLOY_ENV 后重开",
            );
        }
        const boundIdentity = writeOpts.boundIdentity || {
            project: eff.values.APP_PROJECT,
            coreNs: eff.values.CORE_NAMESPACE,
            appsNs: eff.values.APPS_NAMESPACE,
            kubeContext: pinnedTarget?.kubeContext || eff.values.KUBE_CONTEXT || "",
            clusterUid: pinnedTarget?.clusterUid || eff.values.DEPLOY_CLUSTER_UID || "",
        };
        if (
            isCustomProjectIdentity(boundIdentity) &&
            isDefaultDeployEnvFile(rawEnvFile, envFilePath)
        ) {
            throw new Error(
                `自定义项目（${boundIdentity.project}）禁止写入默认部署文件 server/.deploy.env；请使用独立的 DEPLOY_ENV_FILE 路径重新启动向导`,
            );
        }
        const expectedHash = writeOpts.expectedFileHash;
        if (expectedHash && eff.fileHash !== expectedHash) {
            throw new Error("部署配置文件在写入前发生外部变更，已中止保存；请重启安装向导");
        }
        const content = renderDeployEnv(target, eff.fileEntries || [], boundIdentity);
        const dir = path.dirname(envFilePath);
        fs.mkdirSync(dir, { recursive: true });
        const tmpPath = path.join(
            dir,
            `.${path.basename(envFilePath)}.tmp.${process.pid}.${crypto.randomBytes(6).toString("hex")}`,
        );
        let fd = null;
        try {
            fd = fs.openSync(tmpPath, "wx", 0o600);
            fs.writeFileSync(fd, content, "utf8");
            fs.fsyncSync(fd);
            fs.closeSync(fd);
            fd = null;
            fs.chmodSync(tmpPath, 0o600);
            const curHash = readFileHashOrMissing(envFilePath);
            if (expectedHash && curHash !== expectedHash) {
                throw new Error("部署配置文件在替换前发生外部变更，已中止保存");
            }
            if (curHash === "missing") {
                try {
                    fs.linkSync(tmpPath, envFilePath);
                    fs.unlinkSync(tmpPath);
                } catch (linkErr) {
                    if (linkErr?.code === "EEXIST") {
                        throw new Error(`部署配置文件 ${rawEnvFile} 已被其他进程抢先创建，拒绝覆盖`);
                    }
                    throw linkErr;
                }
            } else {
                fs.renameSync(tmpPath, envFilePath);
            }
        } catch (err) {
            if (fd !== null) {
                try {
                    fs.closeSync(fd);
                } catch {}
            }
            try {
                if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
            } catch {}
            throw err;
        }
        return envFilePath;
    };

    const spawnStartScript = ({
        project,
        coreNs,
        appsNs,
        kubeContext = "",
        skipBuild,
        target,
        effective,
        handshake = true,
        lockInfo = null,
    }) => {
        const eff = effective || resolveEffectiveConfig();
        const childEnv = { ...baseEnv };
        // 子进程显式接收父进程确认的完整启动参数并忽略旧文件，避免二次读文件或继承陈旧环境变量。
        delete childEnv.DEPLOY_CLUSTER_UID;
        delete childEnv.SKYNET_WIZARD_HANDSHAKE;
        delete childEnv.SKYNET_DEPLOY_LOCK_TOKEN;
        delete childEnv.SKYNET_DEPLOY_LOCK_DIR;
        for (const k of CHILD_START_PASSTHROUGH_KEYS) {
            delete childEnv[k];
        }
        delete childEnv.MONGO_EGRESS_CIDRS;
        delete childEnv.GITEA_EGRESS_CIDRS;

        childEnv.APP_PROJECT = project;
        childEnv.CORE_NAMESPACE = coreNs;
        childEnv.APPS_NAMESPACE = appsNs;
        childEnv.DEPLOY_ENV_FILE = envFilePath;
        childEnv.IGNORE_DEPLOY_ENV = "1";
        childEnv.SKIP_BUILD = skipBuild ? "1" : "0";
        childEnv.SKYNET_WIZARD_HANDSHAKE = handshake ? "1" : "0";

        const resolvedCtx = kubeContext || pinnedTarget?.kubeContext || eff.values.KUBE_CONTEXT || "";
        if (resolvedCtx) {
            childEnv.KUBE_CONTEXT = resolvedCtx;
        } else {
            delete childEnv.KUBE_CONTEXT;
        }

        for (const k of CHILD_START_PASSTHROUGH_KEYS) {
            const val = eff.values?.[k];
            const setFlag = eff.isSet ? Boolean(eff.isSet[k]) : Boolean(val);
            if (
                setFlag ||
                k === "REGISTRY" ||
                k === "LOCAL_REGISTRY_PUSH" ||
                k === "LOCAL_ENTRY_CIDR" ||
                k === "REAL_IP_HEADER"
            ) {
                if (val !== undefined) {
                    childEnv[k] = String(val);
                }
            }
        }

        if (lockInfo?.token) {
            childEnv.SKYNET_DEPLOY_LOCK_TOKEN = lockInfo.token;
            if (lockInfo.lockDir) {
                childEnv.SKYNET_DEPLOY_LOCK_DIR = lockInfo.lockDir;
            } else if (lockInfo.lockPath) {
                childEnv.SKYNET_DEPLOY_LOCK_DIR = path.dirname(lockInfo.lockPath);
            }
        }
        if (target) {
            childEnv.DEPLOY_MODE = target.deployMode;
            childEnv.GATEWAY_PORT = String(target.gatewayPort);
            childEnv.WEB_CLIENT_PORT = String(target.webClientPort);
            childEnv.GITEA_REGISTRY_ENTRY_PORT = String(target.giteaRegistryEntryPort);
            if (target.deployMode === "external-local") {
                childEnv.MONGO_EGRESS_CIDRS = target.mongo.egressCidrs.join(",");
                childEnv.GITEA_EGRESS_CIDRS = target.gitea.egressCidrs.join(",");
            }
        }
        return spawn("sh", ["server/start.sh"], {
            cwd: REPO_ROOT,
            env: childEnv,
            stdio: handshake
                ? ["ignore", "pipe", "pipe", "pipe", "pipe"]
                : ["ignore", "pipe", "pipe"],
        });
    };

    return {
        envFilePath,
        rawEnvFile,
        resolveEffectiveConfig,
        inspectTarget,
        resolveProject,
        checkNodePidsLimit,
        createCoreNamespaceFromManifest,
        readSecret,
        applySecret,
        deleteSecret,
        inspectLocalEntry,
        scaleLocalEntry,
        hasBuiltinMongoPvc,
        probeMongo,
        syncGiteaCredsToMongo,
        readK3sMirrorConfig,
        inspectExisting,
        runLocalPullSelfTest,
        writeDeployEnv,
        spawnStartScript,
    };
}

function readJsonBody(req) {
    return new Promise((resolve, reject) => {
        const chunks = [];
        let total = 0;
        req.on("data", (chunk) => {
            total += chunk.length;
            if (total > MAX_BODY_BYTES) {
                reject(new Error("请求体过大"));
                req.destroy();
                return;
            }
            chunks.push(chunk);
        });
        req.on("end", () => {
            const raw = Buffer.concat(chunks).toString("utf8").trim();
            if (!raw) {
                resolve({});
                return;
            }
            try {
                resolve(JSON.parse(raw));
            } catch {
                reject(new Error("请求体不是合法 JSON"));
            }
        });
        req.on("error", reject);
    });
}

function sendJson(res, status, data, extraHeaders = {}) {
    const body = JSON.stringify(data);
    res.writeHead(status, {
        "Content-Type": "application/json; charset=utf-8",
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
        ...extraHeaders,
    });
    res.end(body);
}

function sendGuidanceHtml(res, status, title, message) {
    const esc = (s) =>
        String(s ?? "")
            .replace(/&/g, "&amp;")
            .replace(/</g, "&lt;")
            .replace(/>/g, "&gt;");
    const html = `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>${esc(title)}</title>
  <style>
    body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background: #f5f7fb; color: #101828; }
    .box { max-width: 600px; margin: 56px auto; padding: 24px; background: #fff; border: 1px solid #dce3ee; border-radius: 12px; }
    h1 { font-size: 18px; margin: 0 0 10px; }
    p { font-size: 14px; color: #475467; line-height: 1.6; margin: 8px 0; }
    code { background: #f2f4f7; padding: 2px 6px; border-radius: 4px; }
  </style>
</head>
<body>
  <main class="box">
    <h1>${esc(title)}</h1>
    <p>${esc(message)}</p>
    <p>请在启动向导的终端复制完整的 <code>http://127.0.0.1:&lt;端口&gt;/#&lt;启动凭据&gt;</code> 链接并在本机浏览器打开。安装向导不支持通过 <code>localhost</code>、外网域名或反向代理访问。</p>
  </main>
</body>
</html>`;
    res.writeHead(status, {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "no-store",
        "Referrer-Policy": "no-referrer",
        "X-Frame-Options": "DENY",
        "X-Content-Type-Options": "nosniff",
        "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'",
        Connection: "close",
    });
    res.end(html);
}

function hasProxyForwardingHeaders(req) {
    for (const h of PROXY_FORWARDING_HEADERS) {
        if (req.headers[h] !== undefined && String(req.headers[h]).trim() !== "") {
            return true;
        }
    }
    return false;
}

function isExactWizardHost(hostHeader, boundPort) {
    const h = String(hostHeader ?? "").trim().toLowerCase();
    const p = Number(boundPort);
    if (!Number.isInteger(p) || p < 1 || p > 65535) return false;
    if (p === 80) return h === "127.0.0.1" || h === "127.0.0.1:80";
    return h === `127.0.0.1:${p}`;
}

function isExactWizardOrigin(originHeader, boundPort) {
    const o = String(originHeader ?? "").trim().toLowerCase();
    const p = Number(boundPort);
    if (!Number.isInteger(p) || p < 1 || p > 65535) return false;
    if (p === 80) return o === "http://127.0.0.1" || o === "http://127.0.0.1:80";
    return o === `http://127.0.0.1:${p}`;
}

function verifyToken(expected, provided) {
    const a = Buffer.from(String(expected ?? ""), "utf8");
    const b = Buffer.from(String(provided ?? ""), "utf8");
    return a.length === b.length && a.length > 0 && crypto.timingSafeEqual(a, b);
}

async function terminateChildProcess(child, timeoutMs = 5_000) {
    if (!child || child.exitCode !== null || child.signalCode !== null) return;
    try {
        if (child.stdio?.[4] && !child.stdio[4].destroyed) {
            child.stdio[4].end("ABORT\n");
        }
    } catch {}
    try {
        child.kill("SIGTERM");
    } catch {}
    await new Promise((resolve) => {
        let done = false;
        const finish = () => {
            if (done) return;
            done = true;
            clearTimeout(timer);
            resolve();
        };
        const timer = setTimeout(() => {
            try {
                child.kill("SIGKILL");
            } catch {}
            finish();
        }, timeoutMs);
        child.once("close", finish);
        child.once("exit", finish);
    });
}

export function createWizardServer(options = {}) {
    const token = options.token || crypto.randomBytes(32).toString("hex");
    const adapter = options.adapter || createK8sAdapter(options);
    const giteaTester = options.testGitea || testExternalGitea;
    const probePort = options.probePort || probeIpv4PortFree;
    const waitPortFree = options.waitPortFree || waitIpv4PortFree;
    const verifyFormalWeb = options.verifyFormalWeb || verifyFormalWebReady;
    const expectedHostVersion =
        options.expectedHostVersion !== undefined
            ? options.expectedHostVersion
            : readExpectedHostVersion();
    const lockInfo = options.lockInfo || null;
    const maintenance = options.maintenance || { active: false };
    const onCancel = options.onCancel || (async () => ({ restored: false }));
    const onDeployComplete = options.onDeployComplete || (() => {});
    const onWizardExit = options.onWizardExit || (() => {});
    const onTerminalLog = options.onTerminalLog || (() => {});

    let applying = false;
    let persistentWriteStarted = false;
    let handedOff = false;
    let cancelled = false;
    let currentPhase = "idle";
    let activeChild = null;
    let activeProbes = 0;
    const activeProbePromises = new Set();
    let cachedStatus = null;
    let inFlightStatus = null;
    const verifiedMongoProbes = new Map();
    const verifiedGiteaProbes = new Map();
    const reviewedSnapshots = new Map();

    const setBounded = (map, key, value, max = 16) => {
        if (map.has(key)) map.delete(key);
        map.set(key, value);
        while (map.size > max) {
            const firstKey = map.keys().next().value;
            map.delete(firstKey);
        }
    };

    const trackProbe = async (fn) => {
        activeProbes += 1;
        const p = (async () => fn())();
        activeProbePromises.add(p);
        try {
            return await p;
        } finally {
            activeProbePromises.delete(p);
            activeProbes -= 1;
        }
    };

    const waitActiveProbes = async () => {
        while (activeProbePromises.size > 0) {
            await Promise.allSettled([...activeProbePromises]);
        }
    };

    const getBoundPort = () => {
        const addr = server.address();
        if (addr && typeof addr === "object" && addr.port) {
            return Number(addr.port);
        }
        return Number(options.port || 0);
    };

    const stopListeningImmediate = () => {
        try {
            server.close();
        } catch {}
        if (typeof server.closeIdleConnections === "function") {
            try {
                server.closeIdleConnections();
            } catch {}
        }
    };

    const buildEffectiveFallback = (existing) => ({
        values: {
            DEPLOY_MODE: existing?.deployMode || "local",
            GATEWAY_PORT: String(existing?.gatewayPort || 18787),
            WEB_CLIENT_PORT: String(existing?.webClientPort || 18788),
            GITEA_REGISTRY_ENTRY_PORT: String(existing?.giteaRegistryEntryPort || 18790),
            PUBLIC_ORIGIN: "",
            REAL_IP_HEADER: "X-Forwarded-For",
            LOCAL_ENTRY_CIDR: "10.42.0.1/32",
            SKIP_BUILD: "0",
            MONGO_EGRESS_CIDRS: "",
            GITEA_EGRESS_CIDRS: "",
            OFFLINE: "",
        },
        sources: {},
        isSet: {},
        lockedEnv: {},
        fileEntries: [],
        ignoreDeployEnv: false,
        fileHash: "none",
    });

    const sanitizeSourcesForClient = (sources = {}) => {
        const out = {};
        for (const [k, v] of Object.entries(sources || {})) {
            if (SENSITIVE_PASS_THROUGH_KEYS.has(k)) continue;
            out[k] = v;
        }
        return out;
    };

    const sanitizeLockedKeysForClient = (lockedEnv = {}) =>
        Object.keys(lockedEnv || {}).filter((k) => !SENSITIVE_PASS_THROUGH_KEYS.has(k));

    const buildTargetIdentityFromInfo = (info, eff) => {
        const deployEnvFileRel = path.relative(REPO_ROOT, adapter.envFilePath);
        return computeTargetIdentity({
            project: info.project,
            coreNs: info.coreNs,
            appsNs: info.appsNs,
            kubeContext: info.kubeContext || "",
            contextExplicit: Boolean(info.contextExplicit),
            clusterName: info.clusterName || "",
            clusterServer: info.clusterServer || "",
            clusterUid: info.clusterUid || "",
            coreNsUid: info.coreNsUid || "",
            appsNsUid: info.appsNsUid || "",
            deployEnvFile: deployEnvFileRel,
            lockedEnv: eff.lockedEnv || {},
        });
    };

    const sanitizeExistingForClient = (existing) => {
        if (!existing) return null;
        const {
            businessAppIds: _dropIds,
            mongo,
            gitea,
            cleanupWarnings,
            inspectWarning,
            ...rest
        } = existing;
        const businessAppCount = Number(rest.businessAppCount || 0);
        return {
            ...rest,
            hasBusinessApps: Boolean(rest.hasBusinessApps || businessAppCount > 0),
            businessAppCount,
            inspectWarning: sanitizeDiagnosticText(inspectWarning || ""),
            cleanupWarnings: sanitizeCleanupWarnings(cleanupWarnings),
            mongo: mongo
                ? {
                      host: mongo.host || "",
                      port: Number(mongo.port || 27017),
                      authdb: mongo.authdb || "admin",
                      name: mongo.name || "skynet_agent",
                      username: mongo.usernameMasked ?? maskUser(mongo.username),
                      passwordConfigured: Boolean(mongo.passwordConfigured || mongo.password),
                      egressCidrs: mongo.egressCidrs || [],
                  }
                : null,
            gitea: gitea
                ? {
                      url: gitea.url || "",
                      org: gitea.org || "skynet-apps",
                      registryHost: gitea.registryHost || "",
                      insecure: Boolean(gitea.insecure),
                      username: gitea.usernameMasked ?? maskUser(gitea.username),
                      passwordConfigured: Boolean(gitea.passwordConfigured || gitea.password),
                      tokenConfigured: Boolean(gitea.tokenConfigured || gitea.token),
                      egressCidrs: gitea.egressCidrs || [],
                  }
                : null,
        };
    };

    const sanitizeTargetForClient = (target) => ({
        ...target,
        mongo: target.mongo ? { ...target.mongo, password: "***" } : null,
        gitea: target.gitea
            ? {
                  ...target.gitea,
                  password: target.gitea.password ? "***" : "",
                  token: target.gitea.token ? "***" : "",
              }
            : null,
    });

    const buildStatusPayload = (entry) => {
        const { info, eff, pids, existing, mirror, targetIdentity, portConflicts } = entry;
        const deployEnvRel = path.relative(REPO_ROOT, adapter.envFilePath);
        const suggestedMode =
            eff.sources?.DEPLOY_MODE === "env" || eff.sources?.DEPLOY_MODE === "file"
                ? eff.values.DEPLOY_MODE
                : existing?.hasAnyConfig && !existing?.k8sReadFailed && existing?.deployMode
                  ? existing.deployMode
                  : eff.values.DEPLOY_MODE || "local";
        return {
            project: info.project,
            coreNamespace: info.coreNs,
            appsNamespace: info.appsNs,
            kubeContext: info.kubeContext || "",
            contextExplicit: Boolean(info.contextExplicit),
            clusterName: info.clusterName || "",
            clusterServer: info.clusterServer || "",
            clusterUid: info.clusterUid || "",
            deployEnvFile: deployEnvRel,
            ignoreDeployEnv: Boolean(eff.ignoreDeployEnv),
            targetIdentity,
            webPortLocked: true,
            effectiveConfig: {
                deployMode: suggestedMode,
                gatewayPort: Number(eff.values.GATEWAY_PORT),
                webClientPort: Number(eff.values.WEB_CLIENT_PORT),
                giteaRegistryEntryPort: Number(eff.values.GITEA_REGISTRY_ENTRY_PORT),
                skipBuild: eff.values.SKIP_BUILD === "1",
                publicOrigin: eff.values.PUBLIC_ORIGIN || "",
                realIpHeader: eff.values.REAL_IP_HEADER || "X-Forwarded-For",
                localEntryCidr: eff.values.LOCAL_ENTRY_CIDR || "10.42.0.1/32",
                mongoEgressCidrs: eff.values.MONGO_EGRESS_CIDRS || "",
                giteaEgressCidrs: eff.values.GITEA_EGRESS_CIDRS || "",
                offline: eff.values.OFFLINE === "1",
            },
            configSources: sanitizeSourcesForClient(eff.sources),
            lockedEnvKeys: sanitizeLockedKeysForClient(eff.lockedEnv),
            pids,
            existing: sanitizeExistingForClient(existing),
            mirror,
            portConflicts: portConflicts || {
                webConflict: null,
                lockedConflicts: [],
                editableConflicts: [],
                allConflicts: [],
            },
            maintenance: {
                active: Boolean(maintenance.active),
                originalWebPort: maintenance.originalWebPort || null,
                originalGatewayPort: maintenance.originalGatewayPort || null,
                originalGiteaPort: maintenance.originalGiteaPort || null,
                originalReplicas: maintenance.originalReplicas || 0,
                manualRestoreCmd: maintenance.manualRestoreCmd || "",
            },
            cleanupWarnings: sanitizeCleanupWarnings(existing.cleanupWarnings),
            applying,
            persistentWriteStarted,
        };
    };

    const resolveEffectiveLocalEntryForExisting = (info) => {
        if (maintenance.active && maintenance.originalWebPort) {
            return {
                exists: true,
                uid: maintenance.originalUid || info.localEntry?.uid || "",
                replicas: maintenance.originalReplicas || 0,
                webPort: maintenance.originalWebPort,
                gatewayPort: maintenance.originalGatewayPort,
                giteaPort: maintenance.originalGiteaPort,
            };
        }
        return info.localEntry || options.initialLocalEntry || null;
    };

    const loadLiveStatus = async (forceRefresh = false) => {
        if (!forceRefresh && cachedStatus) return cachedStatus;
        if (inFlightStatus) return inFlightStatus;
        const promise = trackProbe(async () => {
            const info = await adapter.resolveProject();
            const pids =
                !forceRefresh && options.preflightPids
                    ? options.preflightPids
                    : await adapter.checkNodePidsLimit();
            const localEntry = resolveEffectiveLocalEntryForExisting(info);
            const existing = await adapter.inspectExisting({ ...info, localEntry });
            const eff = info.effective || buildEffectiveFallback(existing);
            const targetIdentity = buildTargetIdentityFromInfo(info, eff);
            const registryHost = `gitea.${info.coreNs}.svc:3000`;
            const mirror = await adapter.readK3sMirrorConfig(
                registryHost,
                Number(eff.values.GITEA_REGISTRY_ENTRY_PORT || existing.giteaRegistryEntryPort || 18790),
            );
            const portConflicts = await inspectHostPortConflicts({
                webPort: Number(eff.values.WEB_CLIENT_PORT || 18788),
                gatewayPort: Number(eff.values.GATEWAY_PORT || 18787),
                giteaPort: Number(eff.values.GITEA_REGISTRY_ENTRY_PORT || 18790),
                lockedEnv: eff.lockedEnv || {},
                localEntry: maintenance.active ? null : localEntry,
                ownListeningPort: getBoundPort() || Number(eff.values.WEB_CLIENT_PORT || 18788),
                probePort,
            });
            const entry = {
                info,
                eff,
                fileHash: eff.fileHash ?? "none",
                pids,
                existing,
                mirror,
                targetIdentity,
                portConflicts,
                fetchedAt: Date.now(),
            };
            cachedStatus = entry;
            if (forceRefresh) {
                reviewedSnapshots.clear();
            }
            return entry;
        });
        inFlightStatus = promise;
        try {
            return await promise;
        } finally {
            if (inFlightStatus === promise) inFlightStatus = null;
        }
    };

    const resolveBuiltinSwitchProbeLive = async (info, existing) => {
        if (!(existing.initialized || existing.inspectFailed) || existing.deployMode === "local") {
            return null;
        }
        const builtinBackup = await adapter.readSecret(
            info.coreNs,
            "skynet-mongo-config-builtin-backup",
        );
        const curMongo = await adapter.readSecret(info.coreNs, "skynet-mongo-config");
        const localMongoSec =
            builtinBackup ||
            (curMongo && curMongo.host === `mongodb.${info.coreNs}.svc` ? curMongo : null);
        if (!localMongoSec) return null;
        const liveProbe = await adapter
            .probeMongo({
                project: info.project,
                coreNs: info.coreNs,
                mongo: {
                    host: `mongodb.${info.coreNs}.svc`,
                    port: 27017,
                    authdb: "admin",
                    name: "skynet_agent",
                    username: localMongoSec.username || "root",
                    password: localMongoSec.password || "",
                },
                mode: "inspect",
            })
            .catch((err) => ({
                ok: false,
                error: sanitizeDiagnosticText(err instanceof Error ? err.message : String(err)),
                cleanupWarnings: [],
            }));
        if (liveProbe.ok) {
            return liveProbe;
        }
        if (
            builtinBackup?.was_initialized === "1" &&
            (await adapter.hasBuiltinMongoPvc(info.coreNs))
        ) {
            return {
                ok: true,
                hasBootstrap: true,
                hasSuperAdmin: true,
                restoredFromBackup: true,
                cleanupWarnings: sanitizeCleanupWarnings(liveProbe.cleanupWarnings),
            };
        }
        return liveProbe;
    };

    const writePersistentConfig = async ({
        liveInfo,
        expectedFileHash,
        existing,
        target,
        mongoProbe,
        emit,
        pushWarnings,
    }) => {
        let coreNsUid = liveInfo.coreNsUid || "";
        let coreNsExists = liveInfo.coreNsExists !== false;
        const ensureCoreForSecretWrite = async () => {
            if (coreNsExists) return;
            if (typeof adapter.createCoreNamespaceFromManifest === "function") {
                const created = await adapter.createCoreNamespaceFromManifest(
                    liveInfo.project,
                    liveInfo.coreNs,
                );
                coreNsUid = created?.uid || "";
                coreNsExists = true;
                emit({
                    type: "log",
                    line: `已按正式清单创建核心命名空间 ${liveInfo.coreNs}（UID=${coreNsUid || "未知"}）`,
                });
            } else if (typeof adapter.ensureCoreNamespace === "function") {
                await adapter.ensureCoreNamespace(liveInfo.project, liveInfo.coreNs);
                coreNsExists = true;
            }
        };

        let mongoRv = "";
        let giteaRv = "";
        let cleanupBuiltin = false;
        const builtinMongoHost = `mongodb.${liveInfo.coreNs}.svc`;
        const builtinGiteaUrl = `http://gitea.${liveInfo.coreNs}.svc:3000`;

        if (target.deployMode === "external-local") {
            await ensureCoreForSecretWrite();
            const curMongo = await adapter.readSecret(liveInfo.coreNs, "skynet-mongo-config");
            if (curMongo && curMongo.host === builtinMongoHost) {
                cleanupBuiltin = true;
                await adapter.applySecret(
                    liveInfo.coreNs,
                    "skynet-mongo-config-builtin-backup",
                    liveInfo.project,
                    {
                        ...curMongo,
                        was_initialized: existing.initialized ? "1" : "0",
                    },
                );
                emit({
                    type: "log",
                    line: "已备份原内置 MongoDB Secret（skynet-mongo-config-builtin-backup）",
                });
            }
            const curGitea = await adapter.readSecret(liveInfo.coreNs, "skynet-gitea-admin");
            if (curGitea && curGitea.url === builtinGiteaUrl) {
                cleanupBuiltin = true;
                await adapter.applySecret(
                    liveInfo.coreNs,
                    "skynet-gitea-admin-builtin-backup",
                    liveInfo.project,
                    curGitea,
                );
                emit({
                    type: "log",
                    line: "已备份原内置 Gitea Secret（skynet-gitea-admin-builtin-backup）",
                });
            }
            const mongoApplyRes = await adapter.applySecret(
                liveInfo.coreNs,
                "skynet-mongo-config",
                liveInfo.project,
                {
                    host: target.mongo.host,
                    port: String(target.mongo.port),
                    username: target.mongo.username,
                    password: target.mongo.password,
                    authdb: target.mongo.authdb,
                    name: target.mongo.name,
                    egress_cidrs: target.mongo.egressCidrs.join(","),
                },
            );
            mongoRv = mongoApplyRes?.resourceVersion || "";
            const giteaSecretData = {
                url: target.gitea.url,
                org: target.gitea.org,
                registry_host: target.gitea.registryHost,
                insecure: target.gitea.insecure ? "1" : "0",
                egress_cidrs: target.gitea.egressCidrs.join(","),
            };
            if (target.gitea.username) giteaSecretData.username = target.gitea.username;
            if (target.gitea.password) giteaSecretData.password = target.gitea.password;
            if (target.gitea.token) giteaSecretData.token = target.gitea.token;
            const giteaApplyRes = await adapter.applySecret(
                liveInfo.coreNs,
                "skynet-gitea-admin",
                liveInfo.project,
                giteaSecretData,
            );
            giteaRv = giteaApplyRes?.resourceVersion || "";
            emit({
                type: "log",
                line: "已更新 K8s Secret：skynet-mongo-config 与 skynet-gitea-admin",
            });
            if (mongoProbe?.hasBootstrap) {
                emit({
                    type: "log",
                    line: "正在将新外部 Gitea 管理员凭据同步写入 platform_settings…",
                });
                const syncRes = await adapter.syncGiteaCredsToMongo({
                    project: liveInfo.project,
                    coreNs: liveInfo.coreNs,
                    coreNsExists,
                    mongo: target.mongo,
                    gitea: target.gitea,
                });
                pushWarnings(syncRes?.cleanupWarnings);
                emit({
                    type: "log",
                    line: "已同步 platform_settings 外部 Gitea 凭据",
                });
            }
        } else if (coreNsExists) {
            const mongoBackup = await adapter.readSecret(
                liveInfo.coreNs,
                "skynet-mongo-config-builtin-backup",
            );
            const curMongo = await adapter.readSecret(liveInfo.coreNs, "skynet-mongo-config");
            if (mongoBackup) {
                const restoredMongo = { ...mongoBackup };
                delete restoredMongo.was_initialized;
                const mongoRes = await adapter.applySecret(
                    liveInfo.coreNs,
                    "skynet-mongo-config",
                    liveInfo.project,
                    restoredMongo,
                );
                mongoRv = mongoRes?.resourceVersion || "";
                emit({
                    type: "log",
                    line: "已从备份恢复内置 MongoDB Secret（skynet-mongo-config）",
                });
            } else if (curMongo && curMongo.host !== builtinMongoHost) {
                await adapter.deleteSecret(liveInfo.coreNs, "skynet-mongo-config");
                emit({
                    type: "log",
                    line: "已清理旧外部 MongoDB Secret，将由 start.sh 生成内置配置",
                });
            }
            const giteaBackup = await adapter.readSecret(
                liveInfo.coreNs,
                "skynet-gitea-admin-builtin-backup",
            );
            const curGitea = await adapter.readSecret(liveInfo.coreNs, "skynet-gitea-admin");
            if (giteaBackup) {
                const giteaRes = await adapter.applySecret(
                    liveInfo.coreNs,
                    "skynet-gitea-admin",
                    liveInfo.project,
                    giteaBackup,
                );
                giteaRv = giteaRes?.resourceVersion || "";
                emit({
                    type: "log",
                    line: "已从备份恢复内置 Gitea Secret（skynet-gitea-admin）",
                });
            } else if (curGitea && curGitea.url !== builtinGiteaUrl) {
                await adapter.deleteSecret(liveInfo.coreNs, "skynet-gitea-admin");
                emit({
                    type: "log",
                    line: "已清理旧外部 Gitea Secret，将由 start.sh 生成内置配置",
                });
            }
        }
        const boundIdentity = {
            project: liveInfo.project,
            coreNs: liveInfo.coreNs,
            appsNs: liveInfo.appsNs,
            kubeContext: liveInfo.kubeContext || "",
            clusterUid: liveInfo.clusterUid || "",
        };
        const writtenPath = adapter.writeDeployEnv(target, {
            boundIdentity,
            expectedFileHash,
        });
        emit({
            type: "log",
            line: `已写入部署配置：${path.relative(REPO_ROOT, writtenPath)}`,
        });
        return {
            coreNsUid,
            mongoRv,
            giteaRv,
            cleanupBuiltin,
            clusterUid: liveInfo.clusterUid || "",
        };
    };

    const server = http.createServer(async (req, res) => {
        try {
            if (handedOff || cancelled) {
                sendJson(
                    res,
                    503,
                    { error: "安装向导已结束或正在交接端口，管理接口不可用" },
                    { Connection: "close" },
                );
                return;
            }

            const boundPort = getBoundPort();
            const rawPath = (req.url || "/").split("?")[0];

            // 拒绝任何携带代理转发头的请求（防止反代误指向向导）
            if (hasProxyForwardingHeaders(req)) {
                if ((req.method === "GET" || req.method === "HEAD") && rawPath === "/") {
                    sendGuidanceHtml(
                        res,
                        403,
                        "禁止通过反向代理访问安装向导",
                        "检测到代理转发头。安装向导仅限本机直连访问，请回到运行向导的宿主机终端获取精确的 127.0.0.1 启动链接。",
                    );
                } else {
                    sendJson(
                        res,
                        403,
                        { error: "拒绝经反向代理或转发头访问安装向导" },
                        { Connection: "close" },
                    );
                }
                return;
            }

            if ((req.method === "GET" || req.method === "HEAD") && rawPath === "/") {
                if (!isExactWizardHost(req.headers.host, boundPort)) {
                    sendGuidanceHtml(
                        res,
                        403,
                        "请使用本机 IPv4 启动链接打开安装向导",
                        "当前访问地址的主机名或端口与安装向导不一致。向导阶段请直接使用终端打印的精确 127.0.0.1 启动链接。",
                    );
                    return;
                }
                const html = fs.readFileSync(INDEX_HTML_PATH, "utf8");
                res.writeHead(200, {
                    "Content-Type": "text/html; charset=utf-8",
                    "Cache-Control": "no-store",
                    "Referrer-Policy": "no-referrer",
                    "X-Frame-Options": "DENY",
                    "X-Content-Type-Options": "nosniff",
                    "Content-Security-Policy":
                        "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'",
                });
                if (req.method === "HEAD") {
                    res.end();
                } else {
                    res.end(html);
                }
                return;
            }

            if (!isExactWizardHost(req.headers.host, boundPort)) {
                sendJson(
                    res,
                    403,
                    { error: "仅允许使用精确本机 127.0.0.1 端口访问安装向导接口" },
                    { Connection: "close" },
                );
                return;
            }

            const parsedUrl = new URL(req.url || "/", `http://${req.headers.host}`);
            const pathname = parsedUrl.pathname;

            // 所有 /api/* 接口（含 GET /api/status 与所有 POST）均严格校验 Origin、Sec-Fetch-Site 与启动令牌
            if (pathname.startsWith("/api/")) {
                const secFetchSite = String(req.headers["sec-fetch-site"] ?? "").trim().toLowerCase();
                if (secFetchSite === "cross-site") {
                    sendJson(res, 403, { error: "拒绝跨站请求" }, { Connection: "close" });
                    return;
                }
                const origin = req.headers.origin;
                if (origin !== undefined && !isExactWizardOrigin(origin, boundPort)) {
                    sendJson(res, 403, { error: "拒绝非同源 Origin 请求" }, { Connection: "close" });
                    return;
                }
                if (!verifyToken(token, req.headers["x-setup-token"])) {
                    sendJson(
                        res,
                        403,
                        { error: "启动凭据无效或缺失，请从终端重新复制完整启动链接" },
                        { Connection: "close" },
                    );
                    return;
                }
            }

            if (req.method === "GET" && pathname === "/api/status") {
                const forceRefresh = parsedUrl.searchParams.get("refresh") === "1";
                if (forceRefresh && applying) {
                    sendJson(res, 409, { error: "正在执行部署，暂不允许刷新检查" });
                    return;
                }
                const entry = await loadLiveStatus(forceRefresh);
                sendJson(res, 200, buildStatusPayload(entry));
                return;
            }

            if (req.method === "POST" && pathname === "/api/test-mongo") {
                const body = await readJsonBody(req);
                if (applying) {
                    sendJson(res, 409, {
                        ok: false,
                        error: "已有部署任务正在运行，请等待完成",
                    });
                    return;
                }
                const statusInfo = cachedStatus?.info || (await adapter.resolveProject());
                const eff = statusInfo.effective || buildEffectiveFallback(null);
                let mongo;
                try {
                    mongo = validateMongoStepInput(body.mongo ?? body, {
                        lockedEnv: eff.lockedEnv,
                    });
                } catch (err) {
                    sendJson(res, 400, {
                        ok: false,
                        error: err instanceof Error ? err.message : String(err),
                        field: err?.field || "mongoHost",
                    });
                    return;
                }
                const probe = await trackProbe(async () => {
                    const info = await adapter.resolveProject();
                    return adapter.probeMongo({
                        project: info.project,
                        coreNs: info.coreNs,
                        coreNsExists: info.coreNsExists !== false,
                        mongo,
                        mode: "full",
                    });
                });
                const cleanWarnings = sanitizeCleanupWarnings(probe.cleanupWarnings);
                const cleanProbe = {
                    ok: Boolean(probe.ok),
                    latencyMs: Number(probe.latencyMs || 0),
                    probeName: String(probe.probeName || ""),
                    hasBootstrap: Boolean(probe.hasBootstrap),
                    hasSuperAdmin: Boolean(probe.hasSuperAdmin),
                    hasBusinessApps: Boolean(
                        probe.hasBusinessApps || Number(probe.businessAppCount || 0) > 0,
                    ),
                    businessAppCount: Number(probe.businessAppCount || 0),
                    steps: Array.isArray(probe.steps) ? probe.steps : [],
                    cleanupWarnings: cleanWarnings,
                    error: probe.ok
                        ? ""
                        : sanitizeDiagnosticText(probe.error || "MongoDB 探测失败"),
                };
                if (cleanProbe.ok) {
                    setBounded(
                        verifiedMongoProbes,
                        computeMongoTargetFingerprint(mongo),
                        { probe: cleanProbe, at: Date.now() },
                        8,
                    );
                }
                sendJson(res, 200, cleanProbe);
                return;
            }

            if (req.method === "POST" && pathname === "/api/test-gitea") {
                const body = await readJsonBody(req);
                if (applying) {
                    sendJson(res, 409, {
                        ok: false,
                        error: "已有部署任务正在运行，请等待完成",
                    });
                    return;
                }
                const statusInfo = cachedStatus?.info || (await adapter.resolveProject());
                const eff = statusInfo.effective || buildEffectiveFallback(null);
                let gitea;
                try {
                    gitea = validateGiteaStepInput(body.gitea ?? body, {
                        lockedEnv: eff.lockedEnv,
                    });
                } catch (err) {
                    sendJson(res, 400, {
                        ok: false,
                        error: err instanceof Error ? err.message : String(err),
                        field: err?.field || "giteaUrl",
                    });
                    return;
                }
                const result = await trackProbe(async () => giteaTester(gitea));
                const cleanResult = {
                    ok: Boolean(result.ok),
                    latencyMs: Number(result.latencyMs || 0),
                    basicChecked: Boolean(result.basicChecked),
                    orgExists: Boolean(result.orgExists),
                    message: sanitizeDiagnosticText(result.message || result.error || ""),
                };
                if (cleanResult.ok) {
                    setBounded(
                        verifiedGiteaProbes,
                        computeGiteaTargetFingerprint(gitea),
                        { result: cleanResult, at: Date.now() },
                        8,
                    );
                }
                sendJson(res, 200, cleanResult);
                return;
            }

            if (req.method === "POST" && pathname === "/api/check-apply") {
                const body = await readJsonBody(req);
                if (applying) {
                    sendJson(res, 409, { error: "已有部署任务正在运行，请等待完成" });
                    return;
                }
                const statusEntry = await loadLiveStatus(false);
                const { info, eff, existing, mirror, targetIdentity, fileHash } = statusEntry;
                const target = validateSetupInput(body, {
                    lockedEnv: eff.lockedEnv,
                    fixedWebPort: Number(eff.values.WEB_CLIENT_PORT) || boundPort,
                    defaultSkipBuild: eff.values.SKIP_BUILD === "1",
                });
                const skipBuild = target.skipBuild;
                const runLocalPullSelfTest =
                    target.deployMode === "local" && Boolean(body.runLocalPullSelfTest);

                const portConflicts = await inspectHostPortConflicts({
                    webPort: target.webClientPort,
                    gatewayPort: target.gatewayPort,
                    giteaPort: target.giteaRegistryEntryPort,
                    lockedEnv: eff.lockedEnv || {},
                    localEntry: maintenance.active ? null : options.initialLocalEntry || null,
                    ownListeningPort: boundPort || target.webClientPort,
                    probePort,
                });

                let previewMongoProbe = null;
                let missingStep = null;
                const previewWarnings = [...sanitizeCleanupWarnings(existing.cleanupWarnings)];

                if (portConflicts.allConflicts.length > 0) {
                    const first = portConflicts.allConflicts[0];
                    missingStep = {
                        step: "choose",
                        code: "PORT_CONFLICT",
                        field: first.field,
                        error: `${first.error}，请返回修改为空闲端口后再继续`,
                    };
                } else if (target.deployMode === "external-local") {
                    const mongoFp = computeMongoTargetFingerprint(target.mongo);
                    const giteaFp = computeGiteaTargetFingerprint(target.gitea);
                    const cachedMongo = verifiedMongoProbes.get(mongoFp);
                    const cachedGitea = verifiedGiteaProbes.get(giteaFp);
                    if (!cachedMongo) {
                        missingStep = {
                            step: "mongo",
                            code: "MONGO_PROBE_REQUIRED",
                            error: "请先完成当前外部 MongoDB 连接与权限实测后再进入确认页",
                        };
                    } else {
                        previewMongoProbe = cachedMongo.probe;
                        previewWarnings.push(...sanitizeCleanupWarnings(cachedMongo.probe.cleanupWarnings));
                        if (!cachedGitea) {
                            missingStep = {
                                step: "gitea",
                                code: "GITEA_PROBE_REQUIRED",
                                error: "请先完成当前外部 Gitea 与 OCI 镜像仓实测后再进入确认页",
                            };
                        }
                    }
                } else if (
                    (existing.initialized || existing.inspectFailed) &&
                    existing.deployMode !== "local"
                ) {
                    if (existing.builtinBackupInitialized && existing.hasBuiltinMongoPvc) {
                        previewMongoProbe = {
                            ok: true,
                            hasBootstrap: true,
                            hasSuperAdmin: true,
                            restoredFromBackup: true,
                            cleanupWarnings: [],
                        };
                    }
                }

                const baseGuard = missingStep
                    ? {
                          allowed: false,
                          needsConfirmation: false,
                          code: missingStep.code,
                          step: missingStep.step,
                          field: missingStep.field,
                          diff: evaluateRerunGuard({
                              existing,
                              target,
                              coreNs: info.coreNs,
                              mongoProbe: previewMongoProbe,
                              confirmManualMigration: false,
                          }).diff,
                          error: missingStep.error,
                      }
                    : evaluateRerunGuard({
                          existing,
                          target,
                          coreNs: info.coreNs,
                          mongoProbe: previewMongoProbe,
                          confirmManualMigration: false,
                      });
                const guard = missingStep
                    ? baseGuard
                    : evaluateRerunGuard({
                          existing,
                          target,
                          coreNs: info.coreNs,
                          mongoProbe: previewMongoProbe,
                          confirmManualMigration: Boolean(body.confirmManualMigration),
                      });
                const portDiff = computePortDiff(existing, target);
                const reviewToken = crypto.randomBytes(16).toString("hex");
                const inputDigest = computeSubmittedInputDigest({
                    target,
                    skipBuild,
                    runLocalPullSelfTest,
                });
                const stateDigest = computeReviewedStateDigest({
                    existing,
                    guard: baseGuard,
                    portDiff,
                });
                setBounded(
                    reviewedSnapshots,
                    reviewToken,
                    {
                        reviewToken,
                        targetIdentity,
                        fileHash,
                        inputDigest,
                        stateDigest,
                        baseGuard,
                        portDiff,
                        createdAt: Date.now(),
                    },
                    16,
                );

                sendJson(res, 200, {
                    reviewToken,
                    target: sanitizeTargetForClient(target),
                    targetIdentity,
                    webUrl: formatCanonicalLocalhostUrl(target.webClientPort),
                    firstRunNotice: !existing.initialized && !existing.inspectFailed,
                    ignoreDeployEnv: Boolean(eff.ignoreDeployEnv),
                    effectiveConfig: buildStatusPayload(statusEntry).effectiveConfig,
                    mirror: target.deployMode === "local" ? mirror : null,
                    guard,
                    requiresManualMigrationConfirm: Boolean(baseGuard.needsConfirmation),
                    portDiff,
                    portConflicts,
                    cleanupWarnings: sanitizeCleanupWarnings(previewWarnings),
                });
                return;
            }

            if (req.method === "POST" && pathname === "/api/cancel") {
                if (persistentWriteStarted || handedOff) {
                    sendJson(res, 409, {
                        ok: false,
                        code: "CANNOT_CANCEL_AFTER_WRITE",
                        error: "已进入正式写入或端口交接阶段，无法取消并自动恢复旧入口；请等待完成或查看终端排障指引",
                    });
                    return;
                }
                cancelled = true;
                if (activeChild) {
                    await terminateChildProcess(activeChild);
                    activeChild = null;
                }
                await waitActiveProbes();
                stopListeningImmediate();
                if (boundPort > 0) {
                    await waitPortFree(boundPort, 5_000, 80, probePort);
                }
                let restoreResult = { restored: false, message: "" };
                try {
                    restoreResult = (await onCancel()) || { restored: false };
                } catch (err) {
                    restoreResult = {
                        restored: false,
                        error: sanitizeDiagnosticText(
                            err instanceof Error ? err.message : String(err),
                        ),
                    };
                }
                const message = maintenance.active
                    ? restoreResult.restored
                        ? "已取消安装并恢复原有正式入口服务，您可以关闭此页面或重新打开正式网页。"
                        : `已取消安装，但恢复原入口未自动完成：${restoreResult.error || restoreResult.message || "请按终端提示核查并手动恢复"}`
                    : "已取消安装并关闭向导，您可以关闭此浏览器标签页。";
                res.once("finish", () => {
                    setImmediate(() => onWizardExit(0));
                });
                sendJson(
                    res,
                    200,
                    {
                        ok: true,
                        restored: Boolean(restoreResult.restored),
                        restoreError: restoreResult.error || "",
                        message,
                    },
                    { Connection: "close" },
                );
                return;
            }

            if (req.method === "POST" && pathname === "/api/apply") {
                const body = await readJsonBody(req);
                if (applying) {
                    sendJson(res, 409, {
                        error: "已有部署任务正在运行，请等待完成",
                        code: "ALREADY_APPLYING",
                    });
                    return;
                }
                if (activeProbes > 0) {
                    sendJson(res, 409, {
                        error: "仍有环境或外部服务探测在进行中，请等待探测完成后再开始安装",
                        code: "PROBE_IN_PROGRESS",
                    });
                    return;
                }
                applying = true;

                let streamStarted = false;
                let scheduleExitCode = null;
                const allCleanupWarnings = [];
                const pushWarnings = (list) => {
                    for (const w of sanitizeCleanupWarnings(list)) {
                        allCleanupWarnings.push(w);
                    }
                };
                const getCleanWarnings = () => sanitizeCleanupWarnings(allCleanupWarnings);

                try {
                    const reviewToken = String(body.reviewToken ?? "").trim();
                    const reviewed = reviewToken ? reviewedSnapshots.get(reviewToken) : null;
                    if (!reviewed) {
                        sendJson(res, 409, {
                            error: "请先在确认安装页核对目标配置与差异后再开始安装",
                            code: "REVIEW_REQUIRED",
                            mustRefreshPreview: true,
                        });
                        return;
                    }

                    const liveInfo = await adapter.resolveProject();
                    const liveEff = liveInfo.effective || buildEffectiveFallback(null);
                    const liveFileHash = liveEff.fileHash ?? "none";
                    const liveTargetIdentity = buildTargetIdentityFromInfo(liveInfo, liveEff);

                    if (liveTargetIdentity.idHash !== reviewed.targetIdentity.idHash) {
                        reviewedSnapshots.delete(reviewToken);
                        sendJson(res, 409, {
                            error: "目标项目、集群上下文、命名空间或环境变量锁定项已变化，请重启安装向导后再操作",
                            code: "TARGET_IDENTITY_CHANGED",
                            mustRestartWizard: true,
                        });
                        return;
                    }

                    if (liveEff.ignoreDeployEnv) {
                        sendJson(res, 400, {
                            error: "已设置 IGNORE_DEPLOY_ENV=1，向导不会覆盖已有部署文件；请改用独立 DEPLOY_ENV_FILE 路径或取消 IGNORE_DEPLOY_ENV 后重开",
                            code: "IGNORE_DEPLOY_ENV",
                        });
                        return;
                    }

                    const target = validateSetupInput(body, {
                        lockedEnv: liveEff.lockedEnv,
                        fixedWebPort: Number(liveEff.values.WEB_CLIENT_PORT) || boundPort,
                        defaultSkipBuild: liveEff.values.SKIP_BUILD === "1",
                    });
                    const skipBuild = target.skipBuild;
                    const runLocalPullSelfTest =
                        target.deployMode === "local" && Boolean(body.runLocalPullSelfTest);

                    const submittedInputDigest = computeSubmittedInputDigest({
                        target,
                        skipBuild,
                        runLocalPullSelfTest,
                    });
                    if (submittedInputDigest !== reviewed.inputDigest) {
                        sendJson(res, 409, {
                            error: "提交参数与确认页核对的内容不一致，请返回确认页重新核对后再安装",
                            code: "CONFIG_CHANGED_REPREVIEW",
                            mustRefreshPreview: true,
                        });
                        return;
                    }

                    if (liveFileHash !== reviewed.fileHash) {
                        reviewedSnapshots.delete(reviewToken);
                        cachedStatus = null;
                        sendJson(res, 409, {
                            error: "部署配置文件在确认页预览后发生外部变更，请刷新状态并重新核对",
                            code: "DEPLOY_FILE_CHANGED",
                            mustRefreshPreview: true,
                        });
                        return;
                    }

                    const prePortConflicts = await inspectHostPortConflicts({
                        webPort: target.webClientPort,
                        gatewayPort: target.gatewayPort,
                        giteaPort: target.giteaRegistryEntryPort,
                        lockedEnv: liveEff.lockedEnv || {},
                        localEntry: maintenance.active ? null : options.initialLocalEntry || null,
                        ownListeningPort: boundPort || target.webClientPort,
                        probePort,
                    });
                    if (prePortConflicts.allConflicts.length > 0) {
                        const first = prePortConflicts.allConflicts[0];
                        sendJson(res, 409, {
                            error: `${first.error}，请修改为空闲端口后重试`,
                            code: "PORT_CONFLICT",
                            field: first.field,
                            mustRefreshPreview: true,
                        });
                        return;
                    }

                    // 消耗 reviewToken，开启 NDJSON 流（Connection: close），在唯一一次 start.sh 中协调两阶段管道交接。
                    reviewedSnapshots.delete(reviewToken);
                    streamStarted = true;
                    res.writeHead(200, {
                        "Content-Type": "application/x-ndjson; charset=utf-8",
                        "Cache-Control": "no-store",
                        "X-Content-Type-Options": "nosniff",
                        Connection: "close",
                    });
                    const emit = (event) => {
                        if (!res.writableEnded) {
                            res.write(`${JSON.stringify(event)}\n`);
                        }
                        if (event.type === "phase" && event.message) {
                            onTerminalLog(`[${event.phase}:${event.status}] ${event.message}`);
                        }
                    };

                    currentPhase = "prepare";
                    let livePortDiff = reviewed.portDiff || [];
                    let sawWriteHandshake = false;
                    let sawHandoffHandshake = false;
                    let preWriteRejection = null;

                    try {
                        emit({
                            type: "phase",
                            phase: "prepare",
                            status: "running",
                            message: skipBuild
                                ? "正在渲染并校验 K8s 清单（已跳过镜像构建）…"
                                : "正在构建镜像并准备 K8s 清单（此阶段尚未修改持久化配置）…",
                        });
                        emit({
                            type: "log",
                            line: `开始执行部署准备（项目=${liveInfo.project}，模式=${target.deployMode}，SKIP_BUILD=${skipBuild ? "1" : "0"}）…`,
                        });

                        const child = adapter.spawnStartScript({
                            project: liveInfo.project,
                            coreNs: liveInfo.coreNs,
                            appsNs: liveInfo.appsNs,
                            kubeContext: liveInfo.kubeContext || "",
                            skipBuild,
                            target,
                            effective: liveEff,
                            handshake: true,
                            lockInfo,
                        });
                        activeChild = child;

                        const signalIn = child.stdio?.[3];
                        const signalOut = child.stdio?.[4];
                        if (!signalIn || !signalOut) {
                            await terminateChildProcess(child);
                            throw new Error("启动脚本缺少父子协调管道（fd 3 / fd 4）");
                        }
                        signalIn.on("error", () => {});
                        signalOut.on("error", () => {});
                        const sendChildSignal = (line) => {
                            try {
                                if (!signalOut.destroyed && !signalOut.writableEnded) {
                                    signalOut.write(`${line}\n`);
                                }
                            } catch {}
                        };

                        const performFinalReverifyAndWrite = async () => {
                            currentPhase = "write";
                            emit({
                                type: "phase",
                                phase: "prepare",
                                status: "done",
                                message: "镜像与清单准备完成",
                            });
                            emit({
                                type: "phase",
                                phase: "write",
                                status: "running",
                                message: "正在执行写入前最终复核（目标身份、旧库与外部服务）…",
                            });

                            const reInfo = await adapter.resolveProject();
                            const reEff = reInfo.effective || buildEffectiveFallback(null);
                            const reFileHash = reEff.fileHash ?? "none";
                            const reTargetIdentity = buildTargetIdentityFromInfo(reInfo, reEff);
                            if (reTargetIdentity.idHash !== reviewed.targetIdentity.idHash) {
                                preWriteRejection = {
                                    code: "TARGET_IDENTITY_CHANGED",
                                    mustRestartWizard: true,
                                    error: "目标项目、集群上下文、命名空间或环境变量锁定项已变化，已中止写入；请重启安装向导",
                                };
                                sendChildSignal("ABORT");
                                return;
                            }
                            if (reFileHash !== reviewed.fileHash) {
                                cachedStatus = null;
                                preWriteRejection = {
                                    code: "DEPLOY_FILE_CHANGED",
                                    mustRefreshPreview: true,
                                    error: "部署配置文件在准备阶段发生外部变更，已中止写入；请刷新确认页重新核对",
                                };
                                sendChildSignal("ABORT");
                                return;
                            }
                            const rePorts = await inspectHostPortConflicts({
                                webPort: target.webClientPort,
                                gatewayPort: target.gatewayPort,
                                giteaPort: target.giteaRegistryEntryPort,
                                lockedEnv: reEff.lockedEnv || {},
                                localEntry: maintenance.active ? null : resolveEffectiveLocalEntryForExisting(reInfo),
                                ownListeningPort: boundPort || target.webClientPort,
                                probePort,
                            });
                            if (rePorts.allConflicts.length > 0) {
                                const first = rePorts.allConflicts[0];
                                preWriteRejection = {
                                    code: "PORT_CONFLICT",
                                    field: first.field,
                                    mustRefreshPreview: true,
                                    error: `${first.error}，已中止写入；请修改为空闲端口后重试`,
                                };
                                sendChildSignal("ABORT");
                                return;
                            }

                            const reLocalEntry = resolveEffectiveLocalEntryForExisting(reInfo);
                            const existing = await adapter.inspectExisting({
                                ...reInfo,
                                localEntry: reLocalEntry,
                            });
                            pushWarnings(existing.cleanupWarnings);
                            if (cachedStatus) {
                                cachedStatus = {
                                    ...cachedStatus,
                                    info: reInfo,
                                    eff: reEff,
                                    fileHash: reFileHash,
                                    existing,
                                };
                            }

                            let mongoProbe = null;
                            if (target.deployMode === "external-local") {
                                mongoProbe = await adapter.probeMongo({
                                    project: reInfo.project,
                                    coreNs: reInfo.coreNs,
                                    coreNsExists: reInfo.coreNsExists !== false,
                                    mongo: target.mongo,
                                    mode: "full",
                                });
                                pushWarnings(mongoProbe.cleanupWarnings);
                                if (!mongoProbe.ok) {
                                    preWriteRejection = {
                                        code: "MONGO_PROBE_FAILED",
                                        error: `外部 MongoDB 写入前复核失败：${sanitizeDiagnosticText(mongoProbe.error)}`,
                                    };
                                    sendChildSignal("ABORT");
                                    return;
                                }
                                const giteaProbe = await giteaTester(target.gitea);
                                if (!giteaProbe.ok) {
                                    preWriteRejection = {
                                        code: "GITEA_PROBE_FAILED",
                                        error: `外部 Gitea 写入前复核失败：${sanitizeDiagnosticText(giteaProbe.message)}`,
                                    };
                                    sendChildSignal("ABORT");
                                    return;
                                }
                            } else if (
                                (existing.initialized || existing.inspectFailed) &&
                                existing.deployMode !== "local"
                            ) {
                                mongoProbe = await resolveBuiltinSwitchProbeLive(reInfo, existing);
                                if (mongoProbe?.cleanupWarnings) {
                                    pushWarnings(mongoProbe.cleanupWarnings);
                                }
                            }

                            const liveBaseGuard = evaluateRerunGuard({
                                existing,
                                target,
                                coreNs: reInfo.coreNs,
                                mongoProbe,
                                confirmManualMigration: false,
                            });
                            livePortDiff = computePortDiff(existing, target);
                            const liveStateDigest = computeReviewedStateDigest({
                                existing,
                                guard: liveBaseGuard,
                                portDiff: livePortDiff,
                            });
                            const guard = evaluateRerunGuard({
                                existing,
                                target,
                                coreNs: reInfo.coreNs,
                                mongoProbe,
                                confirmManualMigration: Boolean(body.confirmManualMigration),
                            });
                            if (!guard.allowed) {
                                preWriteRejection = {
                                    code: guard.code,
                                    error: guard.error,
                                    needsConfirmation: Boolean(guard.needsConfirmation),
                                    diff: guard.diff,
                                    portDiff: livePortDiff,
                                    mustRefreshPreview: true,
                                };
                                sendChildSignal("ABORT");
                                return;
                            }
                            if (liveStateDigest !== reviewed.stateDigest) {
                                preWriteRejection = {
                                    code: "PREVIEW_STALE",
                                    error: "集群现状或待确认差异在准备阶段发生变化，已中止写入；请刷新确认页重新核对",
                                    needsConfirmation: Boolean(liveBaseGuard.needsConfirmation),
                                    diff: liveBaseGuard.diff,
                                    portDiff: livePortDiff,
                                    mustRefreshPreview: true,
                                };
                                sendChildSignal("ABORT");
                                return;
                            }

                            // 复核全部通过，正式开始持久写入（此后不可自动恢复旧入口，不可假装回滚）
                            persistentWriteStarted = true;
                            emit({
                                type: "phase",
                                phase: "write",
                                status: "running",
                                message: "复核通过，正在写入 Secret 与部署配置…",
                            });
                            const writeReceipt = await writePersistentConfig({
                                liveInfo: reInfo,
                                expectedFileHash: reviewed.fileHash,
                                existing,
                                target,
                                mongoProbe,
                                emit,
                                pushWarnings,
                            });
                            emit({
                                type: "phase",
                                phase: "write",
                                status: "done",
                                message: "配置与凭据写入完成",
                            });
                            currentPhase = "deploy";
                            emit({
                                type: "phase",
                                phase: "deploy",
                                status: "running",
                                message: "正在应用核心清单并等待集群服务就绪…",
                            });
                            sendChildSignal(`PROCEED_WRITE ${JSON.stringify(writeReceipt)}`);
                        };

                        const performPortHandoff = async () => {
                            emit({
                                type: "phase",
                                phase: "deploy",
                                status: "done",
                                message: "核心服务已就绪",
                            });
                            currentPhase = "handoff";
                            emit({
                                type: "phase",
                                phase: "handoff",
                                status: "running",
                                message: `正在释放向导监听端口 127.0.0.1:${boundPort || target.webClientPort} 并移交正式入口…`,
                            });
                            handedOff = true;
                            stopListeningImmediate();
                            const portToRelease = boundPort || target.webClientPort;
                            const releaseRes = await waitPortFree(portToRelease, 10_000, 100, probePort);
                            if (!releaseRes.free) {
                                sendChildSignal("ABORT");
                                throw new Error(
                                    `停止向导监听后端口 127.0.0.1:${portToRelease} 仍未释放（可能被其他进程抢占）：${releaseRes.error || releaseRes.code}`,
                                );
                            }
                            emit({
                                type: "log",
                                line: `已释放向导监听端口 127.0.0.1:${portToRelease}，通知启动脚本拉起正式入口 local-entry…`,
                            });
                            sendChildSignal("PROCEED_HANDOFF");
                        };

                        await new Promise((resolve, reject) => {
                            let settled = false;
                            let signalChain = Promise.resolve();
                            const failOnce = (err) => {
                                if (settled) return;
                                settled = true;
                                reject(err);
                            };

                            const pump = (stream) => {
                                if (!stream) return;
                                let buf = "";
                                stream.on("data", (chunk) => {
                                    buf += chunk.toString("utf8");
                                    const lines = buf.split(/\r?\n/);
                                    buf = lines.pop() ?? "";
                                    for (const line of lines) {
                                        emit({ type: "log", line: sanitizeDiagnosticText(line) });
                                    }
                                });
                                stream.on("end", () => {
                                    if (buf) emit({ type: "log", line: sanitizeDiagnosticText(buf) });
                                });
                            };
                            pump(child.stdout);
                            pump(child.stderr);

                            let sigBuf = "";
                            signalIn.on("data", (chunk) => {
                                sigBuf += chunk.toString("utf8");
                                const lines = sigBuf.split(/\r?\n/);
                                sigBuf = lines.pop() ?? "";
                                for (const rawLine of lines) {
                                    const sig = rawLine.trim();
                                    if (!sig) continue;
                                    signalChain = signalChain.then(async () => {
                                        if (sig === "READY_FOR_WRITE") {
                                            if (sawWriteHandshake) {
                                                sendChildSignal("ABORT");
                                                throw new Error("收到重复的 READY_FOR_WRITE 阶段信号");
                                            }
                                            sawWriteHandshake = true;
                                            await performFinalReverifyAndWrite();
                                        } else if (sig === "READY_FOR_HANDOFF") {
                                            if (!sawWriteHandshake || !persistentWriteStarted || sawHandoffHandshake) {
                                                sendChildSignal("ABORT");
                                                throw new Error("收到非预期的 READY_FOR_HANDOFF 阶段信号");
                                            }
                                            sawHandoffHandshake = true;
                                            await performPortHandoff();
                                        } else {
                                            sendChildSignal("ABORT");
                                            throw new Error(`收到未知阶段信号：${sig}`);
                                        }
                                    }).catch((err) => {
                                        terminateChildProcess(child).finally(() => failOnce(err));
                                    });
                                }
                            });

                            child.on("error", (err) => failOnce(err));
                            child.on("close", (code, sig) => {
                                signalChain.finally(() => {
                                    if (settled) return;
                                    settled = true;
                                    if (preWriteRejection) {
                                        const e = new Error(preWriteRejection.error);
                                        e.preWriteRejection = preWriteRejection;
                                        reject(e);
                                    } else if (code === 0) {
                                        resolve();
                                    } else {
                                        reject(
                                            new Error(
                                                sig
                                                    ? `./server/start.sh 被信号 ${sig} 中止`
                                                    : `./server/start.sh 退出码 ${code}`,
                                            ),
                                        );
                                    }
                                });
                            });
                        });

                        activeChild = null;
                        if (!sawWriteHandshake || !sawHandoffHandshake) {
                            throw new Error("启动脚本未完成规定的两阶段协调信号即退出，无法确认部署状态");
                        }

                        emit({
                            type: "phase",
                            phase: "handoff",
                            status: "done",
                            message: "正式入口已启动并接管端口",
                        });

                        // 阶段 5：正式入口与网页就绪验证 + 可选诊断（在原进程与原 NDJSON 响应内完成）
                        currentPhase = "verify";
                        emit({
                            type: "phase",
                            phase: "verify",
                            status: "running",
                            message: "正在验证正式入口、首页、版本信息与认证状态…",
                        });

                        let entryCheckError = "";
                        if (typeof adapter.inspectLocalEntry === "function") {
                            try {
                                const curEntry = await adapter.inspectLocalEntry(liveInfo.coreNs);
                                if (!curEntry.exists || Number(curEntry.readyReplicas || 0) < 1) {
                                    entryCheckError = `目标项目 ${liveInfo.project} 的 local-entry 尚未就绪（readyReplicas=${curEntry.readyReplicas || 0}）`;
                                } else if (
                                    curEntry.projectLabel &&
                                    curEntry.projectLabel !== liveInfo.project
                                ) {
                                    entryCheckError = `local-entry 归属项目不匹配（期望 ${liveInfo.project}，实际 ${curEntry.projectLabel}）`;
                                } else if (
                                    curEntry.webPort &&
                                    Number(curEntry.webPort) !== Number(target.webClientPort)
                                ) {
                                    entryCheckError = `local-entry 监听端口不匹配（期望 ${target.webClientPort}，实际 ${curEntry.webPort}）`;
                                }
                            } catch (err) {
                                entryCheckError = `读取目标 local-entry 状态失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`;
                            }
                        }

                        const formalCheck = entryCheckError
                            ? { ok: false, step: "local_entry", error: entryCheckError }
                            : await verifyFormalWeb({
                                  port: target.webClientPort,
                                  expectedHostVersion,
                              });

                        const mirror =
                            target.deployMode === "local"
                                ? await adapter.readK3sMirrorConfig(
                                      `gitea.${liveInfo.coreNs}.svc:3000`,
                                      target.giteaRegistryEntryPort,
                                  )
                                : null;

                        let pullSelfTest = null;
                        if (
                            formalCheck.ok &&
                            runLocalPullSelfTest &&
                            typeof adapter.runLocalPullSelfTest === "function"
                        ) {
                            emit({
                                type: "log",
                                line: "正在执行可选内置 Gitea 带鉴权拉镜自检…",
                            });
                            pullSelfTest = await adapter.runLocalPullSelfTest({
                                project: liveInfo.project,
                                coreNs: liveInfo.coreNs,
                                appsNs: liveInfo.appsNs,
                                entryPort: target.giteaRegistryEntryPort,
                            });
                            pushWarnings(pullSelfTest?.cleanupWarnings);
                        }

                        const cleanWarnings = getCleanWarnings();
                        const actionableWarnings = [];
                        if (mirror && !mirror.configured) {
                            actionableWarnings.push({
                                kind: "mirror",
                                title: "未检测到 k3s 内置镜像转发配置",
                                impact: "平台网页可正常打开，但后续构建并部署子应用时节点将无法拉取内置 Gitea 镜像。",
                                remediation: "请按下方配置更新节点 /etc/rancher/k3s/registries.yaml 并重启 k3s。",
                                snippet: mirror.snippet,
                            });
                        }
                        if (pullSelfTest && !pullSelfTest.ok) {
                            actionableWarnings.push({
                                kind: "pull_self_test",
                                title: "可选内置拉镜自检未通过",
                                impact: "平台主界面可用，但子应用容器拉取内置 Gitea 私有镜像可能失败。",
                                remediation: pullSelfTest.message || "请核查 k3s registries.yaml 与 app-center 日志。",
                            });
                        }
                        if (cleanWarnings.length > 0) {
                            actionableWarnings.push({
                                kind: "cleanup",
                                title: `存在 ${cleanWarnings.length} 项临时探测资源清理告警`,
                                impact: "不影响平台正常运行，但集群或目标数据库中可能残留临时测试资源。",
                                remediation: "请按下方列出的资源标识核查并手动删除。",
                            });
                        }
                        if (formalCheck.ok && formalCheck.ipv6?.conflict) {
                            actionableWarnings.push({
                                kind: "ipv6_conflict",
                                title: `本机 IPv6 回环 [::1]:${target.webClientPort} 存在其他监听进程`,
                                impact: "浏览器访问 http://localhost 时可能优先连到 IPv6 的其他服务，导致无法进入本平台。",
                                remediation: formalCheck.ipv6.error,
                            });
                        }

                        const webUrl = formatCanonicalLocalhostUrl(target.webClientPort);
                        const webReady = Boolean(formalCheck.ok);
                        const autoRedirect = webReady && actionableWarnings.length === 0;
                        const firstRun = webReady && formalCheck.authStatus === "setup_required";

                        emit({
                            type: "phase",
                            phase: "verify",
                            status: webReady ? "done" : "error",
                            message: webReady
                                ? "正式网页与认证状态验证通过"
                                : `正式网页就绪验证未通过：${formalCheck.error || "请排查集群状态"}`,
                        });

                        cachedStatus = null;
                        const finalSummary = {
                            type: "done",
                            ok: webReady,
                            webReady,
                            autoRedirect,
                            phase: webReady ? "done" : "verify",
                            wrotePersistent: true,
                            handedOff: true,
                            project: liveInfo.project,
                            coreNamespace: liveInfo.coreNs,
                            kubeContext: liveInfo.kubeContext || "",
                            webUrl,
                            webPort: target.webClientPort,
                            authStatus: formalCheck.authStatus || "",
                            firstRun,
                            hostVersion: formalCheck.hostVersion || null,
                            staleVersion: Boolean(formalCheck.staleVersion),
                            ipv6Conflict: formalCheck.ipv6 || { conflict: false, checked: false },
                            portDiff: livePortDiff,
                            mirror,
                            pullSelfTest,
                            cleanupWarnings: cleanWarnings,
                            actionableWarnings,
                            message: webReady
                                ? autoRedirect
                                    ? "安装与就绪检查全部完成，正在进入正式页面…"
                                    : "正式网页已就绪，但存在需处理的告警，请查看后再决定是否继续进入。"
                                : undefined,
                            error: webReady
                                ? undefined
                                : formalCheck.error || "正式网页迟迟未就绪，请核查 local-entry、web-client 与 gateway 日志",
                        };

                        onDeployComplete(finalSummary);
                        emit(finalSummary);
                        scheduleExitCode = webReady ? 0 : 1;
                        res.once("finish", () => {
                            setImmediate(() => onWizardExit(scheduleExitCode));
                        });
                        res.end();
                    } catch (err) {
                        activeChild = null;
                        cachedStatus = null;
                        const rej = err?.preWriteRejection;
                        const errorMsg = sanitizeDiagnosticText(
                            rej?.error || (err instanceof Error ? err.message : String(err)),
                        );
                        emit({
                            type: "phase",
                            phase: currentPhase,
                            status: "error",
                            message: `阶段 ${currentPhase} 未通过`,
                        });
                        const failSummary = {
                            type: "done",
                            ok: false,
                            webReady: false,
                            autoRedirect: false,
                            phase: currentPhase,
                            code: rej?.code || "",
                            wrotePersistent: persistentWriteStarted,
                            handedOff,
                            buildMayHaveArtifacts: !skipBuild && !persistentWriteStarted,
                            mustRefreshPreview: Boolean(rej?.mustRefreshPreview),
                            mustRestartWizard: Boolean(rej?.mustRestartWizard),
                            needsConfirmation: Boolean(rej?.needsConfirmation),
                            diff: rej?.diff || [],
                            portDiff: rej?.portDiff || livePortDiff,
                            error: errorMsg,
                            cleanupWarnings: getCleanWarnings(),
                        };
                        onDeployComplete(failSummary);
                        emit(failSummary);
                        if (handedOff) {
                            res.once("finish", () => {
                                setImmediate(() => onWizardExit(1));
                            });
                        }
                        res.end();
                    }
                } catch (err) {
                    if (!streamStarted && !res.headersSent) {
                        sendJson(res, 400, {
                            error: sanitizeDiagnosticText(
                                err instanceof Error ? err.message : String(err),
                            ),
                            field: err?.field,
                            cleanupWarnings: getCleanWarnings(),
                        });
                    } else if (!res.writableEnded) {
                        res.end();
                    }
                } finally {
                    applying = false;
                }
                return;
            }

            sendJson(res, 404, { error: "未找到接口" });
        } catch (err) {
            if (!res.headersSent) {
                sendJson(res, 400, {
                    error: sanitizeDiagnosticText(
                        err instanceof Error ? err.message : String(err),
                    ),
                    field: err?.field,
                });
            } else if (!res.writableEnded) {
                res.end();
            }
        }
    });

    const abortForSignal = async () => {
        const snapshot = {
            persistentWriteStarted,
            handedOff,
            currentPhase,
            applying,
        };
        if (!persistentWriteStarted) {
            cancelled = true;
        }
        if (activeChild) {
            await terminateChildProcess(activeChild);
            activeChild = null;
        }
        await waitActiveProbes();
        stopListeningImmediate();
        const p = getBoundPort();
        if (p > 0) {
            await waitPortFree(p, 5_000, 80, probePort);
        }
        return snapshot;
    };

    const getState = () => ({
        applying,
        persistentWriteStarted,
        handedOff,
        cancelled,
        currentPhase,
    });

    return { server, token, waitActiveProbes, abortForSignal, getState };
}

async function promptInteractiveConfirm(question, stdin, stdout) {
    if (!stdin.isTTY) {
        return { confirmed: false, nonInteractive: true };
    }
    const rl = readline.createInterface({ input: stdin, output: stdout });
    try {
        const answer = await new Promise((resolve) => {
            rl.question(question, (ans) => resolve(ans));
            rl.once("close", () => resolve(""));
        });
        const norm = String(answer ?? "").trim().toLowerCase();
        return { confirmed: norm === "y" || norm === "yes", nonInteractive: false };
    } finally {
        rl.close();
    }
}

export async function runSetupWizardCli(options = {}) {
    const env = options.env ?? process.env;
    const stdin = options.stdin ?? process.stdin;
    const stdout = options.stdout ?? process.stdout;
    const stderr = options.stderr ?? process.stderr;
    const writeOut = (msg) => stdout.write(`${msg}\n`);
    const writeErr = (msg) => stderr.write(`${msg}\n`);
    const exitFn = options.exit ?? ((code) => process.exit(code));
    const acquireLock = options.acquireLock ?? acquireHostDeployLock;
    const releaseLock = options.releaseLock ?? releaseHostDeployLock;
    const probePort = options.probePort ?? probeIpv4PortFree;
    const waitPortFree = options.waitPortFree ?? waitIpv4PortFree;
    const verifyFormalWeb = options.verifyFormalWeb ?? verifyFormalWebReady;
    const confirmFn =
        options.confirmMaintenance ??
        ((prompt) => promptInteractiveConfirm(prompt, stdin, stdout));

    if (env.SETUP_UI_PORT && String(env.SETUP_UI_PORT).trim() !== "") {
        writeErr(
            "SETUP_UI_PORT 已移除；安装向导直接监听 Web 入口端口（默认 18788），如需自定义请使用 WEB_CLIENT_PORT=<端口> ./server/setup-ui.sh",
        );
        exitFn(2);
        return { exitCode: 2 };
    }

    const adapter = options.adapter || createK8sAdapter({ ...options, env });

    let info;
    try {
        info = await adapter.resolveProject({ verifyTarget: false });
    } catch (err) {
        writeErr(`部署配置校验失败：${err instanceof Error ? err.message : String(err)}`);
        exitFn(1);
        return { exitCode: 1 };
    }

    const eff = info.effective;
    if (eff.ignoreDeployEnv) {
        writeErr(
            "已设置 IGNORE_DEPLOY_ENV=1，安装向导不会覆盖已有部署文件；请改用独立的 DEPLOY_ENV_FILE 路径或取消 IGNORE_DEPLOY_ENV 后重新启动。",
        );
        exitFn(1);
        return { exitCode: 1 };
    }

    const deployEnvRel = path.relative(REPO_ROOT, adapter.envFilePath);
    if (
        isCustomProjectIdentity(info) &&
        isDefaultDeployEnvFile(adapter.rawEnvFile || deployEnvRel, adapter.envFilePath)
    ) {
        writeErr(
            `自定义项目（${info.project}）必须指定独立的 DEPLOY_ENV_FILE（例如 DEPLOY_ENV_FILE=server/.deploy-${info.project}.env），禁止覆盖日常默认文件 server/.deploy.env。`,
        );
        exitFn(1);
        return { exitCode: 1 };
    }

    const webPort = Number(eff.values.WEB_CLIENT_PORT);
    const gatewayPort = Number(eff.values.GATEWAY_PORT);
    const giteaPort = Number(eff.values.GITEA_REGISTRY_ENTRY_PORT);

    // 1. 取得同项目本机原子互斥锁（先于任何集群目标核查、维护操作或端口监听）
    let lockInfo = null;
    try {
        lockInfo = await acquireLock({
            project: info.project,
            coreNs: info.coreNs,
            appsNs: info.appsNs,
            kubeContext: info.kubeContext || "",
            webPort,
            owner: "setup-ui",
            lockDir: options.lockDir,
            env,
        });
    } catch (err) {
        writeErr(err instanceof Error ? err.message : String(err));
        exitFn(1);
        return { exitCode: 1 };
    }

    let lockReleased = false;
    const safeReleaseLock = async () => {
        if (lockReleased || !lockInfo) return;
        lockReleased = true;
        await releaseLock(lockInfo, env);
    };

    try {
        // 2. 终端预检（取得项目锁后核实集群目标、命名空间、准入策略、local-entry 真实端口、节点限制与端口占用）
        try {
            info = await adapter.resolveProject({ verifyTarget: true });
        } catch (err) {
            writeErr(
                `集群目标与归属预检失败（已停止操作）：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
            );
            await safeReleaseLock();
            exitFn(1);
            return { exitCode: 1 };
        }

        const pids = await adapter.checkNodePidsLimit();
        if (!pids.ok) {
            writeErr(
                `终端预检未通过：集群节点未启用 kubelet podPidsLimit（${pids.error || JSON.stringify(pids.nodes)}）。请在节点 /etc/rancher/k3s/config.yaml 添加 pod-max-pids=2048 并重启 k3s 后重试。`,
            );
            await safeReleaseLock();
            exitFn(1);
            return { exitCode: 1 };
        }

        let localEntry;
        try {
            localEntry = info.localEntry || (await adapter.inspectLocalEntry(info.coreNs));
            if (info.coreNsExists !== false) {
                // 同时验证 Secret / PVC 读取可达，集群读取失败绝不按空集群放行
                await adapter.readSecret(info.coreNs, "skynet-mongo-config");
                await adapter.hasBuiltinMongoPvc(info.coreNs);
            }
        } catch (err) {
            writeErr(
                `读取集群目标（context=${info.kubeContext || "默认"}，core=${info.coreNs}）失败，已中止启动（不按空集群处理）：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
            );
            await safeReleaseLock();
            exitFn(1);
            return { exitCode: 1 };
        }

        if (localEntry.exists && localEntry.projectLabel && localEntry.projectLabel !== info.project) {
            writeErr(
                `目标命名空间 ${info.coreNs} 中的 local-entry 归属项目为 ${localEntry.projectLabel}，与当前目标项目 ${info.project} 不一致，已停止操作。`,
            );
            await safeReleaseLock();
            exitFn(1);
            return { exitCode: 1 };
        }

        const conflicts = await inspectHostPortConflicts({
            webPort,
            gatewayPort,
            giteaPort,
            lockedEnv: eff.lockedEnv || {},
            localEntry,
            probePort,
        });
        if (conflicts.webConflict) {
            writeErr(
                `预检失败：${conflicts.webConflict.error}。请先停止占用端口 ${webPort} 的进程，或使用 WEB_CLIENT_PORT=<空闲端口> ./server/setup-ui.sh 重新启动。`,
            );
            await safeReleaseLock();
            exitFn(1);
            return { exitCode: 1 };
        }
        if (conflicts.lockedConflicts.length > 0) {
            for (const c of conflicts.lockedConflicts) {
                writeErr(`预检失败：${c.error}（且 ${c.key} 已由环境变量固定，无法在向导中修改）。`);
            }
            await safeReleaseLock();
            exitFn(1);
            return { exitCode: 1 };
        }

        // 3. 维护确认：若目标项目 local-entry 正在运行（哪怕在另一个端口），必须经终端明确确认后才暂停
        const maintenance = {
            active: false,
            originalUid: "",
            originalProjectLabel: "",
            originalReplicas: 0,
            originalWebPort: localEntry.webPort || null,
            originalGatewayPort: localEntry.gatewayPort || null,
            originalGiteaPort: localEntry.giteaPort || null,
            manualRestoreCmd: "",
        };

        const restoreLocalEntrySafely = async () => {
            if (!maintenance.active) return { restored: false };
            let cur;
            try {
                cur = await adapter.inspectLocalEntry(info.coreNs);
            } catch (err) {
                const msg = `读取原 local-entry 状态失败，已停止自动恢复：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`;
                writeErr(msg);
                writeErr(`请人工核查后手动恢复：${maintenance.manualRestoreCmd}`);
                return { restored: false, error: msg };
            }
            if (
                !cur.exists ||
                cur.uid !== maintenance.originalUid ||
                (cur.projectLabel && cur.projectLabel !== info.project)
            ) {
                const msg = `原 local-entry 身份已变化（原 UID=${maintenance.originalUid}，当前 UID=${cur.uid || "不存在"}，项目=${cur.projectLabel || "未知"}），已停止自动恢复`;
                writeErr(msg);
                writeErr(`请核对当前集群状态后决定是否执行：${maintenance.manualRestoreCmd}`);
                return { restored: false, reason: "IDENTITY_MISMATCH", error: msg };
            }
            try {
                await adapter.scaleLocalEntry(info.coreNs, maintenance.originalReplicas);
                writeOut(
                    `已按原副本数（${maintenance.originalReplicas}）恢复项目 ${info.project} 的正式入口 local-entry。`,
                );
                maintenance.active = false;
                return { restored: true };
            } catch (err) {
                const msg = `自动恢复 local-entry 失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`;
                writeErr(msg);
                writeErr(`请手动执行恢复命令：${maintenance.manualRestoreCmd}`);
                return { restored: false, error: msg };
            }
        };

        if (localEntry.exists && Number(localEntry.replicas || 0) > 0) {
            const origWebPort = localEntry.webPort || webPort;
            const manualRestoreCmd = formatManualRestoreCommand({
                coreNs: info.coreNs,
                kubeContext: info.kubeContext || "",
                replicas: localEntry.replicas,
            });
            writeOut("");
            writeOut("检测到当前项目的正式入口正在运行，进入安装向导将先暂停该项目入口：");
            writeOut(`  目标项目：${info.project}（core=${info.coreNs}，apps=${info.appsNs}${info.kubeContext ? `，context=${info.kubeContext}` : ""}）`);
            writeOut(`  原正式地址：${formatCanonicalLocalhostUrl(origWebPort)}`);
            writeOut(`  目标正式地址：${formatCanonicalLocalhostUrl(webPort)}`);
            writeOut("  暂停范围：本机网页入口、外网反代回源、原生 Gateway 直连与本机镜像转发将暂停，直到本次填写与部署结束（数据库及其他核心服务保持运行）。");
            writeOut(`  如遇异常中断，可手动恢复入口：${manualRestoreCmd}`);

            const decision = await confirmFn("确认暂停现有入口并进入安装向导？[y/N] ");
            if (decision.nonInteractive) {
                writeErr("当前为非交互终端，不能自动同意进入维护模式；现有服务保持运行，已退出。");
                await safeReleaseLock();
                exitFn(1);
                return { exitCode: 1 };
            }
            if (!decision.confirmed) {
                writeOut("已取消进入维护，现有服务保持运行。");
                await safeReleaseLock();
                exitFn(0);
                return { exitCode: 0 };
            }

            maintenance.active = true;
            maintenance.originalUid = localEntry.uid;
            maintenance.originalProjectLabel = localEntry.projectLabel || info.project;
            maintenance.originalReplicas = localEntry.replicas;
            maintenance.manualRestoreCmd = manualRestoreCmd;

            writeOut("正在暂停 local-entry 并等待原端口释放…");
            await adapter.scaleLocalEntry(info.coreNs, 0);
            const freeRes = await waitPortFree(webPort, 20_000, 150, probePort);
            if (!freeRes.free) {
                writeErr(`暂停 local-entry 后目标端口 127.0.0.1:${webPort} 仍未释放（${freeRes.error || freeRes.code}），正在尝试恢复原入口…`);
                await restoreLocalEntrySafely();
                await safeReleaseLock();
                exitFn(1);
                return { exitCode: 1 };
            }
        }

        // 4. 启动向导 HTTP 服务，直接绑定 127.0.0.1:<webPort>
        let shuttingDown = false;
        let cleanupSignalsFn = () => {};
        const finishAndExit = async (code) => {
            if (shuttingDown) return;
            shuttingDown = true;
            cleanupSignalsFn();
            await safeReleaseLock();
            exitFn(code);
        };

        const wizard = createWizardServer({
            adapter,
            token: options.token,
            testGitea: options.testGitea,
            port: webPort,
            preflightPids: pids,
            initialLocalEntry: localEntry,
            maintenance,
            lockInfo,
            expectedHostVersion: options.expectedHostVersion,
            probePort,
            waitPortFree,
            verifyFormalWeb,
            onTerminalLog: (line) => writeOut(line),
            onCancel: async () => restoreLocalEntrySafely(),
            onDeployComplete: (summary) => {
                writeOut("");
                if (summary.ok && summary.webReady) {
                    writeOut(`部署与正式网页验证通过：${summary.webUrl}`);
                    if (
                        Array.isArray(summary.portDiff) &&
                        summary.portDiff.some((d) => d.field === "webClientPort")
                    ) {
                        writeOut(
                            `提示：正式 Web 端口已变更，请同步更新外网反向代理上游、SSH 端口转发与浏览器书签（新地址：${summary.webUrl}）。`,
                        );
                    }
                    const cmds = formatLifecycleCommands({ deployEnvFile: deployEnvRel });
                    writeOut("后续常用管理命令（已绑定当前部署文件）：");
                    writeOut(`  重启：${cmds.start}`);
                    writeOut(`  状态：${cmds.status}`);
                    writeOut(`  停止：${cmds.stop}`);
                    if (summary.firstRun && summary.authStatus === "setup_required") {
                        writeOut("");
                        writeOut(
                            formatFirstRunGuide({
                                coreNs: summary.coreNamespace || info.coreNs,
                                kubeContext: summary.kubeContext || info.kubeContext || "",
                            }),
                        );
                    }
                    if (Array.isArray(summary.actionableWarnings) && summary.actionableWarnings.length > 0) {
                        writeOut("");
                        writeOut("存在以下需处理的告警（页面已暂停自动跳转，请按指引处理）：");
                        for (const w of summary.actionableWarnings) {
                            writeOut(`  - ${w.title}：${w.remediation}`);
                        }
                    }
                } else {
                    writeErr(
                        `部署未完成（阶段=${summary.phase || "未知"}，已开始持久写入=${summary.wrotePersistent ? "是" : "否"}）：${summary.error || "未知错误"}`,
                    );
                    if (summary.wrotePersistent) {
                        writeErr(
                            "注意：已开始持久化写入，系统不会假装回滚也不会自动恢复旧入口；请先核实当前集群 Secret、部署文件与 Pod 日志后再决定下一步。",
                        );
                    }
                }
            },
            onWizardExit: (code) => {
                void finishAndExit(code);
            },
        });

        try {
            await new Promise((resolve, reject) => {
                wizard.server.once("error", reject);
                wizard.server.listen(webPort, "127.0.0.1", () => {
                    wizard.server.off("error", reject);
                    resolve();
                });
            });
        } catch (err) {
            writeErr(
                `绑定安装向导端口 127.0.0.1:${webPort} 失败：${err instanceof Error ? err.message : String(err)}`,
            );
            if (maintenance.active) {
                await restoreLocalEntrySafely();
            }
            await safeReleaseLock();
            exitFn(1);
            return { exitCode: 1 };
        }

        const addr = wizard.server.address();
        const actualPort = typeof addr === "object" && addr ? addr.port : webPort;
        writeOut("");
        writeOut(`Skynet Agent 本地安装向导已启动（仅监听 127.0.0.1，项目=${info.project}）：`);
        writeOut(`  http://127.0.0.1:${actualPort}/#${wizard.token}`);
        writeOut("提示：");
        writeOut("  - 请在浏览器打开上方精确 127.0.0.1 链接（请勿改写为 localhost 或分享给他人）。");
        writeOut("  - 单纯关闭网页不会退出维护；如需取消，请点击页面「取消安装」或在终端按 Ctrl+C。");
        if (conflicts.editableConflicts.length > 0) {
            for (const c of conflicts.editableConflicts) {
                writeOut(`  - 告警：${c.error}，请在向导首屏「高级设置」中修改为空闲端口。`);
            }
        }

        const handleSignal = async (sig) => {
            if (shuttingDown) return;
            shuttingDown = true;
            writeOut("");
            writeOut(`收到中断信号 ${sig}，正在等待进行中的探测/子进程停止…`);
            const snap = await wizard.abortForSignal();
            if (!snap.persistentWriteStarted) {
                if (maintenance.active) {
                    await restoreLocalEntrySafely();
                } else {
                    writeOut("尚未写入正式配置，已停止向导并保持现状。");
                }
                await safeReleaseLock();
                exitFn(0);
            } else {
                writeErr(
                    `中断时部署已进入持久写入之后阶段（阶段=${snap.currentPhase}）；为避免混用新旧凭据，未自动恢复旧入口。请先核查集群与部署配置文件状态后再重新运行。`,
                );
                await safeReleaseLock();
                exitFn(1);
            }
        };

        const signalTarget = options.signalTarget ?? process;
        const onSigInt = () => void handleSignal("SIGINT");
        const onSigTerm = () => void handleSignal("SIGTERM");
        cleanupSignalsFn = () => {
            signalTarget.off("SIGINT", onSigInt);
            signalTarget.off("SIGTERM", onSigTerm);
        };
        signalTarget.once("SIGINT", onSigInt);
        signalTarget.once("SIGTERM", onSigTerm);

        return {
            wizard,
            actualPort,
            lockInfo,
            maintenance,
            handleSignal,
            cleanupSignals: cleanupSignalsFn,
        };
    } catch (err) {
        writeErr(`安装向导启动异常：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`);
        await safeReleaseLock();
        exitFn(1);
        return { exitCode: 1 };
    }
}

const isMain =
    process.argv[1] &&
    path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isMain) {
    void runSetupWizardCli();
}
