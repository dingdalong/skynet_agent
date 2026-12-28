import crypto from "node:crypto";
import { execFile, execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import {
    BACKUP_ANNOTATION_KEYS,
    CHILD_START_PASSTHROUGH_KEYS,
    SENSITIVE_PASS_THROUGH_KEYS,
    buildBuiltinGiteaProbeScript,
    buildMongoProbeScript,
    buildSyncGiteaCredsScript,
    checkK3sRegistryMirror,
    computeBuiltinGiteaVerifyKey,
    computeBuiltinMongoVerifyKey,
    computeGiteaTargetFingerprint,
    computeMongoTargetFingerprint,
    computePortDiff,
    computeReviewedStateDigest,
    computeSubmittedInputDigest,
    computeTargetIdentity,
    detectDbContradiction,
    evaluateBuiltinSwitchbackReadiness,
    evaluateBuiltinSwitchoutReadiness,
    evaluateRerunGuard,
    formatDeployEnvPrefix,
    generateMongoProbeName,
    parseBuiltinGiteaProbeOutput,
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
    if (!lockInfo?.lockPath || !lockInfo?.token) return { ok: true };
    try {
        await execFileAsync(
            "sh",
            ["server/deploy/deploy-lock.sh", "--release", lockInfo.lockPath, lockInfo.token],
            { env, timeoutMs: 10_000 },
        );
        return { ok: true };
    } catch (err) {
        return {
            ok: false,
            error: sanitizeDiagnosticText(err instanceof Error ? err.message : String(err)),
        };
    }
}

export function computeWriteHandshakeBudget({
    deployMode = "local",
    needsSwitchback = false,
    overrideTotalMs = null,
    overrideMinReserveMs = null,
} = {}) {
    if (overrideTotalMs !== null && overrideTotalMs !== undefined) {
        const totalMs = Math.max(50, Number(overrideTotalMs));
        const minWriteReserveMs =
            overrideMinReserveMs !== null && overrideMinReserveMs !== undefined
                ? Math.max(0, Number(overrideMinReserveMs))
                : Math.min(Math.floor(totalMs * 0.25), 15_000);
        return {
            totalMs,
            minWriteReserveMs,
            childTimeoutSec: Math.max(5, Math.ceil(totalMs / 1000) + 5),
        };
    }
    // 单步上限：目标+端口复核 30s，现状 Mongo 探测 90s，外部 Mongo/Gitea 探测 90s+30s，
    // 写入 Secret/同步 platform_settings/写文件 120s（外部）或 30s（内置），再留 45s 管道余量。
    let totalMs = 240_000;
    let minWriteReserveMs = 15_000;
    if (deployMode === "external-local") {
        totalMs = 420_000;
        minWriteReserveMs = 45_000;
    } else if (needsSwitchback) {
        totalMs = 330_000;
        minWriteReserveMs = 20_000;
    }
    return {
        totalMs,
        minWriteReserveMs,
        childTimeoutSec: Math.ceil(totalMs / 1000) + 15,
    };
}

function withDeadline(promise, remainingMs, label) {
    const ms = Number(remainingMs);
    if (!Number.isFinite(ms) || ms <= 0) {
        const err = new Error(`${label} 未启动：写入前握手剩余时间不足`);
        err.code = "WRITE_BUDGET_EXHAUSTED";
        return Promise.reject(err);
    }
    return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
            const err = new Error(`${label} 超时（写入前握手预算耗尽）`);
            err.code = "WRITE_BUDGET_EXHAUSTED";
            reject(err);
        }, ms);
        if (typeof timer.unref === "function") timer.unref();
        Promise.resolve(promise).then(
            (val) => {
                clearTimeout(timer);
                resolve(val);
            },
            (err) => {
                clearTimeout(timer);
                reject(err);
            },
        );
    });
}

function waitResponseFlushOrClose(res, timeoutMs = 1_500) {
    if (!res) return Promise.resolve();
    if (
        res.writableFinished ||
        res.destroyed ||
        res.closed ||
        (res.socket && res.socket.destroyed)
    ) {
        return Promise.resolve();
    }
    return new Promise((resolve) => {
        let settled = false;
        const done = () => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            res.off("finish", done);
            res.off("close", done);
            res.off("error", done);
            resolve();
        };
        const timer = setTimeout(done, Math.max(20, Number(timeoutMs) || 1_500));
        if (typeof timer.unref === "function") timer.unref();
        res.once("finish", done);
        res.once("close", done);
        res.once("error", done);
    });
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

    const readSecretFull = async (ns, name) => {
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
        return {
            exists: true,
            name: String(parsed?.metadata?.name || name),
            uid: String(parsed?.metadata?.uid || ""),
            resourceVersion: String(parsed?.metadata?.resourceVersion || ""),
            labels: parsed?.metadata?.labels ? { ...parsed.metadata.labels } : {},
            annotations: parsed?.metadata?.annotations ? { ...parsed.metadata.annotations } : {},
            data: decodeSecretData(parsed),
        };
    };

    const readSecret = async (ns, name) => {
        const full = await readSecretFull(ns, name);
        return full ? full.data : null;
    };

    const writeSecretConditional = async ({
        ns,
        name,
        project,
        stringData,
        expectedMeta = null,
        annotations = null,
        stripBackupAnnotations = false,
    }) => {
        const mergedLabels = {
            ...(expectedMeta?.labels || {}),
            "skynet.io/project": project,
        };
        const mergedAnnotations = { ...(expectedMeta?.annotations || {}) };
        if (stripBackupAnnotations) {
            for (const k of Object.keys(mergedAnnotations)) {
                if (k.startsWith("skynet.io/backup-")) {
                    delete mergedAnnotations[k];
                }
            }
        }
        if (annotations && typeof annotations === "object") {
            for (const [k, v] of Object.entries(annotations)) {
                if (v === undefined || v === null) delete mergedAnnotations[k];
                else mergedAnnotations[k] = String(v);
            }
        }
        const metadata = {
            name,
            namespace: ns,
            labels: mergedLabels,
        };
        if (Object.keys(mergedAnnotations).length > 0) {
            metadata.annotations = mergedAnnotations;
        }
        const isUpdate = Boolean(expectedMeta?.exists && expectedMeta.uid && expectedMeta.resourceVersion);
        if (isUpdate) {
            metadata.uid = expectedMeta.uid;
            metadata.resourceVersion = expectedMeta.resourceVersion;
        }
        const manifest = JSON.stringify({
            apiVersion: "v1",
            kind: "Secret",
            metadata,
            type: "Opaque",
            stringData,
        });
        const verb = isUpdate ? "replace" : "create";
        const { stdout } = await kctl([verb, "-f", "-", "-o", "json"], { input: manifest });
        const parsed = JSON.parse(stdout || "{}");
        return {
            uid: String(parsed?.metadata?.uid || ""),
            resourceVersion: String(parsed?.metadata?.resourceVersion || ""),
            annotations: parsed?.metadata?.annotations ? { ...parsed.metadata.annotations } : {},
        };
    };

    const applySecret = async (ns, name, project, stringData, annotations = null) => {
        const existingMeta = await readSecretFull(ns, name);
        return writeSecretConditional({
            ns,
            name,
            project,
            stringData,
            expectedMeta: existingMeta,
            annotations,
            stripBackupAnnotations: !name.endsWith("-builtin-backup"),
        });
    };

    const deleteSecret = async (ns, name, expectedMeta = null) => {
        const args = ["-n", ns, "delete", "secret", name];
        if (!expectedMeta) {
            args.push("--ignore-not-found");
        }
        await kctl(args);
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
                resourceVersion: "",
                generation: null,
                image: "",
                specFingerprint: "",
                projectLabel: "",
                replicas: 0,
                readyReplicas: 0,
                webPort: null,
                gatewayPort: null,
                giteaPort: null,
            };
        }
        const obj = JSON.parse(trimmed);
        const container0 = obj?.spec?.template?.spec?.containers?.[0] ?? {};
        const envList = container0.env ?? [];
        const envPort = (name) => {
            const found = envList.find((e) => e.name === name)?.value;
            const m = /:(\d+)$/.exec(String(found ?? ""));
            return m ? Number(m[1]) : null;
        };
        const image = String(container0.image ?? "");
        const webPort = envPort("LOCAL_WEB_LISTEN");
        const gatewayPort = envPort("LOCAL_GATEWAY_LISTEN");
        const giteaPort = envPort("LOCAL_GITEA_REGISTRY_LISTEN");
        return {
            exists: true,
            uid: String(obj?.metadata?.uid ?? ""),
            resourceVersion: String(obj?.metadata?.resourceVersion ?? ""),
            generation:
                obj?.metadata?.generation !== undefined && obj?.metadata?.generation !== null
                    ? Number(obj.metadata.generation)
                    : null,
            image,
            specFingerprint: `${image}|${webPort || ""}|${gatewayPort || ""}|${giteaPort || ""}`,
            projectLabel: String(obj?.metadata?.labels?.["skynet.io/project"] ?? ""),
            replicas: Number(obj?.spec?.replicas ?? 0),
            readyReplicas: Number(obj?.status?.readyReplicas ?? 0),
            webPort,
            gatewayPort,
            giteaPort,
        };
    };

    const scaleLocalEntry = async (coreNs, replicas, opts = {}) => {
        const args = [
            "-n",
            coreNs,
            "scale",
            "deploy/local-entry",
            `--replicas=${replicas}`,
        ];
        if (opts.currentReplicas !== undefined && opts.currentReplicas !== null) {
            args.push(`--current-replicas=${opts.currentReplicas}`);
        }
        if (opts.resourceVersion) {
            args.push(`--resource-version=${opts.resourceVersion}`);
        }
        args.push("-o", "json");
        const { stdout } = await kctl(args);
        let parsed = null;
        try {
            if (stdout && stdout.trim()) parsed = JSON.parse(stdout);
        } catch {
            parsed = null;
        }
        if (!parsed || !parsed.metadata?.uid) {
            const err = new Error("缩放 deploy/local-entry 未返回可核实的回执（JSON 缺失或异常）");
            err.receiptLost = true;
            throw err;
        }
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
        const after = await inspectLocalEntry(coreNs).catch(() => null);
        return {
            ok: true,
            receiptVerified: true,
            uid: String(after?.uid || parsed.metadata.uid || ""),
            resourceVersion: String(after?.resourceVersion || parsed.metadata.resourceVersion || ""),
            generation:
                after?.generation ??
                (parsed.metadata?.generation !== undefined ? Number(parsed.metadata.generation) : null),
            replicas: after ? after.replicas : replicas,
            specFingerprint: after?.specFingerprint || "",
        };
    };

    const inspectOptionalJson = async (ns, resourceType, name) => {
        const { stdout } = await kctl([
            "-n",
            ns,
            "get",
            resourceType,
            name,
            "--ignore-not-found",
            "-o",
            "json",
        ]);
        const trimmed = stdout.trim();
        if (!trimmed) return null;
        return JSON.parse(trimmed);
    };

    const listPvcsByComponent = async (ns, component) => {
        const { stdout } = await kctl([
            "-n",
            ns,
            "get",
            "pvc",
            "-l",
            `skynet.io/component=${component}`,
            "--ignore-not-found",
            "-o",
            "name",
        ]);
        return stdout
            .trim()
            .split(/\r?\n/)
            .map((s) => s.trim())
            .filter(Boolean);
    };

    const hasBuiltinMongoPvc = async (ns) => (await listPvcsByComponent(ns, "mongodb")).length > 0;

    const inspectAppCenterMode = async (coreNs) => {
        const obj = await inspectOptionalJson(coreNs, "deployment", "app-center");
        if (!obj) {
            return { exists: false, deployMode: "", infraSecretRv: "" };
        }
        const envs = obj?.spec?.template?.spec?.containers?.[0]?.env ?? [];
        const deployMode = String(envs.find((e) => e.name === "DEPLOY_MODE")?.value ?? "").trim();
        const infraSecretRv = String(
            obj?.spec?.template?.metadata?.annotations?.["skynet.io/infra-secret-rv"] ?? "",
        ).trim();
        return { exists: true, deployMode, infraSecretRv };
    };

    const inspectBuiltinDependency = async (coreNs, kind) => {
        const isMongo = kind === "mongodb";
        const stsName = isMongo ? "mongodb" : "gitea";
        const podName = isMongo ? "mongodb-0" : "gitea-0";
        const svcName = isMongo ? "mongodb" : "gitea";
        const pvcName = isMongo ? "mongo-data-mongodb-0" : "gitea-data-gitea-0";
        const pvcVolName = isMongo ? "mongo-data" : "gitea-data";

        const [pvcObj, labeledPvcs, stsObj, podObj, svcObj, epObj] = await Promise.all([
            inspectOptionalJson(coreNs, "pvc", pvcName),
            listPvcsByComponent(coreNs, kind),
            inspectOptionalJson(coreNs, "statefulset", stsName),
            inspectOptionalJson(coreNs, "pod", podName),
            inspectOptionalJson(coreNs, "service", svcName),
            inspectOptionalJson(coreNs, "endpoints", svcName),
        ]);

        const pvc = pvcObj
            ? {
                  exists: true,
                  name: String(pvcObj?.metadata?.name || pvcName),
                  uid: String(pvcObj?.metadata?.uid || ""),
                  resourceVersion: String(pvcObj?.metadata?.resourceVersion || ""),
                  phase: String(pvcObj?.status?.phase || ""),
                  volumeName: String(pvcObj?.spec?.volumeName || ""),
              }
            : { exists: false, name: pvcName, uid: "", resourceVersion: "", phase: "", volumeName: "" };

        const sts = stsObj
            ? {
                  exists: true,
                  uid: String(stsObj?.metadata?.uid || ""),
                  replicas: Number(stsObj?.spec?.replicas ?? 0),
                  readyReplicas: Number(stsObj?.status?.readyReplicas ?? 0),
                  pvcTemplateName: String(stsObj?.spec?.volumeClaimTemplates?.[0]?.metadata?.name || ""),
              }
            : { exists: false, uid: "", replicas: 0, readyReplicas: 0, pvcTemplateName: "" };

        let pod = { exists: false, name: podName, uid: "", phase: "", ready: false, mountedPvcName: "" };
        if (podObj) {
            const conds = Array.isArray(podObj?.status?.conditions) ? podObj.status.conditions : [];
            const readyCond = conds.find((c) => c.type === "Ready");
            const vols = Array.isArray(podObj?.spec?.volumes) ? podObj.spec.volumes : [];
            const dataVol =
                vols.find((v) => v.name === pvcVolName) ||
                vols.find((v) => v?.persistentVolumeClaim?.claimName);
            pod = {
                exists: true,
                name: String(podObj?.metadata?.name || podName),
                uid: String(podObj?.metadata?.uid || ""),
                phase: String(podObj?.status?.phase || ""),
                ready: podObj?.status?.phase === "Running" && readyCond?.status === "True",
                mountedPvcName: String(dataVol?.persistentVolumeClaim?.claimName || ""),
            };
        }

        const endpointPodUids = [];
        const endpointPodNames = [];
        if (epObj && Array.isArray(epObj.subsets)) {
            for (const sub of epObj.subsets) {
                for (const addr of sub.addresses ?? []) {
                    if (addr?.targetRef?.kind === "Pod") {
                        if (addr.targetRef.uid) endpointPodUids.push(String(addr.targetRef.uid));
                        if (addr.targetRef.name) endpointPodNames.push(String(addr.targetRef.name));
                    }
                }
            }
        }
        const svc = {
            exists: Boolean(svcObj),
            uid: String(svcObj?.metadata?.uid || ""),
            endpointPodUids,
            endpointPodNames,
        };

        return {
            pvc,
            anyPvc: pvc.exists || labeledPvcs.length > 0,
            labeledPvcs,
            sts,
            pod,
            svc,
        };
    };

    const probeBuiltinGitea = async ({ coreNs, podName = "gitea-0", giteaSec }) => {
        const started = Date.now();
        const script = buildBuiltinGiteaProbeScript();
        // 凭据仅经 stdin 逐行传入，命令参数不包含任何明文密码或令牌
        const stdinPayload = [
            String(giteaSec?.org || "skynet-apps"),
            String(giteaSec?.username || ""),
            String(giteaSec?.password || ""),
            String(giteaSec?.token || ""),
            "",
        ].join("\n");
        try {
            const { stdout } = await kctl(
                ["-n", coreNs, "exec", "-i", podName, "--", "/bin/sh", "-c", script],
                { input: stdinPayload, timeoutMs: 30_000 },
            );
            const parsed = parseBuiltinGiteaProbeOutput(stdout);
            return {
                ok: Boolean(parsed.ok),
                latencyMs: Math.max(0, Date.now() - started),
                basicChecked: Boolean(parsed.basicChecked),
                orgExists: Boolean(parsed.orgExists),
                orgPrivate: parsed.orgPrivate !== false,
                hasRepos: Boolean(parsed.hasRepos),
                ociOk: Boolean(parsed.ociOk),
                message: parsed.ok
                    ? "内置 Gitea 只读核验通过（管理员认证、组织属性与 OCI 镜像仓均就绪）"
                    : sanitizeDiagnosticText(parsed.error || "内置 Gitea 只读核验失败"),
            };
        } catch (err) {
            return {
                ok: false,
                latencyMs: Math.max(0, Date.now() - started),
                basicChecked: false,
                orgExists: false,
                orgPrivate: true,
                hasRepos: false,
                ociOk: false,
                message: `内置 Gitea 只读核验失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
            };
        }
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
        let mongoSecFull = null;
        let giteaSecFull = null;
        let builtinMongoBackupFull = null;
        let builtinGiteaBackupFull = null;
        let appCenterInfo = { exists: false, deployMode: "", infraSecretRv: "" };
        let mongoDep = null;
        let giteaDep = null;
        let k8sReadFailed = false;
        let k8sReadError = "";

        if (coreNsExists) {
            try {
                [
                    mongoSecFull,
                    giteaSecFull,
                    builtinMongoBackupFull,
                    builtinGiteaBackupFull,
                    appCenterInfo,
                    mongoDep,
                    giteaDep,
                ] = await Promise.all([
                    readSecretFull(coreNs, "skynet-mongo-config"),
                    readSecretFull(coreNs, "skynet-gitea-admin"),
                    readSecretFull(coreNs, "skynet-mongo-config-builtin-backup"),
                    readSecretFull(coreNs, "skynet-gitea-admin-builtin-backup"),
                    inspectAppCenterMode(coreNs),
                    inspectBuiltinDependency(coreNs, "mongodb"),
                    inspectBuiltinDependency(coreNs, "gitea"),
                ]);
            } catch (err) {
                k8sReadFailed = true;
                k8sReadError = sanitizeDiagnosticText(
                    err instanceof Error ? err.message : String(err),
                );
            }
        }

        const mongoSec = mongoSecFull?.data || null;
        const giteaSec = giteaSecFull?.data || null;
        const builtinMongoBackup = builtinMongoBackupFull?.data || null;
        const builtinGiteaBackup = builtinGiteaBackupFull?.data || null;
        const hasMongoPvc = Boolean(mongoDep?.anyPvc);
        const hasGiteaPvc = Boolean(giteaDep?.anyPvc);
        const entryExists = Boolean(localEntry?.exists);
        const hasAnyConfig = Boolean(
            k8sReadFailed ||
                mongoSec ||
                giteaSec ||
                builtinMongoBackup ||
                builtinGiteaBackup ||
                hasMongoPvc ||
                hasGiteaPvc ||
                mongoDep?.sts?.exists ||
                giteaDep?.sts?.exists ||
                appCenterInfo.exists ||
                entryExists,
        );

        const builtinMongoHost = `mongodb.${coreNs}.svc`;
        const builtinGiteaUrl = `http://gitea.${coreNs}.svc:3000`;
        const mongoPointsBuiltin = Boolean(mongoSec && mongoSec.host === builtinMongoHost);
        const giteaPointsBuiltin = Boolean(giteaSec && giteaSec.url === builtinGiteaUrl);

        // 严格核对 App Center 模式、两份活动 Secret 与历史痕迹一致性，禁止单凭 MongoDB 主机或 .deploy.env 猜模式
        const contradictions = [];
        if (!k8sReadFailed && hasAnyConfig) {
            if (Boolean(mongoSec) !== Boolean(giteaSec)) {
                contradictions.push(
                    mongoSec
                        ? "集群存在 skynet-mongo-config 但缺少 skynet-gitea-admin Secret（疑似半写入状态）"
                        : "集群存在 skynet-gitea-admin 但缺少 skynet-mongo-config Secret（疑似半写入状态）",
                );
            } else if (mongoSec && giteaSec) {
                if (mongoPointsBuiltin !== giteaPointsBuiltin) {
                    contradictions.push(
                        `skynet-mongo-config（${mongoPointsBuiltin ? "内置" : "外部"}）与 skynet-gitea-admin（${giteaPointsBuiltin ? "内置" : "外部"}）指向模式不一致`,
                    );
                }
                const secMode = mongoPointsBuiltin ? "local" : "external-local";
                if (
                    appCenterInfo.exists &&
                    appCenterInfo.deployMode &&
                    appCenterInfo.deployMode !== secMode
                ) {
                    contradictions.push(
                        `app-center 当前 DEPLOY_MODE=${appCenterInfo.deployMode} 与活动 Secret 指向的模式（${secMode}）不一致`,
                    );
                }
            } else {
                const traces = [];
                if (hasMongoPvc) traces.push("内置 MongoDB PVC");
                if (hasGiteaPvc) traces.push("内置 Gitea PVC");
                if (builtinMongoBackup) traces.push("skynet-mongo-config-builtin-backup");
                if (builtinGiteaBackup) traces.push("skynet-gitea-admin-builtin-backup");
                if (mongoDep?.sts?.exists) traces.push("statefulset/mongodb");
                if (giteaDep?.sts?.exists) traces.push("statefulset/gitea");
                if (appCenterInfo.exists) traces.push("deployment/app-center");
                if (entryExists) traces.push("deployment/local-entry");
                contradictions.push(
                    `集群存在历史残留资源（${traces.join("、")}），但缺少完整的活动 MongoDB/Gitea Secret，不能按全新安装处理`,
                );
            }
        }

        const mixedState = contradictions.length > 0;
        const mixedStateError = contradictions.join("；");
        const deployMode =
            appCenterInfo.exists && appCenterInfo.deployMode
                ? appCenterInfo.deployMode
                : mongoSec
                  ? mongoPointsBuiltin
                      ? "local"
                      : "external-local"
                  : giteaSec
                    ? giteaPointsBuiltin
                        ? "local"
                        : "external-local"
                    : deployEnv.DEPLOY_MODE || "local";

        const existingGatewayPort = entryExists ? Number(localEntry.gatewayPort || 0) || null : null;
        const existingWebPort = entryExists ? Number(localEntry.webPort || 0) || null : null;
        const existingGiteaPort = entryExists ? Number(localEntry.giteaPort || 0) || null : null;

        let initialized = false;
        let hasSuperAdmin = false;
        let accountCount = 0;
        let hasAccounts = false;
        let hasBusinessApps = false;
        let businessAppCount = 0;
        let dbContradiction = "";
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
                    hasSuperAdmin = Boolean(probe.hasSuperAdmin);
                    accountCount = Number(probe.accountCount || 0);
                    hasAccounts = Boolean(probe.hasAccounts || accountCount > 0);
                    businessAppCount = Number(probe.businessAppCount || 0);
                    hasBusinessApps = Boolean(probe.hasBusinessApps || businessAppCount > 0);
                    dbContradiction = detectDbContradiction(probe);
                    if (dbContradiction) {
                        inspectWarning = dbContradiction;
                    }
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
            inspectWarning =
                mixedStateError ||
                "检测到集群存在已有配置或内置数据卷，但缺少完整 MongoDB Secret，无法确认旧库状态";
        }

        const splitCidrs = (raw) =>
            String(raw ?? "")
                .split(/[,\s]+/)
                .map((s) => s.trim())
                .filter(Boolean);

        const stripSecretMeta = (full) =>
            full
                ? {
                      exists: true,
                      uid: full.uid || "",
                      resourceVersion: full.resourceVersion || "",
                      labels: full.labels || {},
                      annotations: full.annotations || {},
                  }
                : { exists: false, uid: "", resourceVersion: "", labels: {}, annotations: {} };

        const builtinState = {
            activeMongoMeta: stripSecretMeta(mongoSecFull),
            activeGiteaMeta: stripSecretMeta(giteaSecFull),
            mongoBackupMeta: stripSecretMeta(builtinMongoBackupFull),
            giteaBackupMeta: stripSecretMeta(builtinGiteaBackupFull),
            mongoBackupData: builtinMongoBackup ? { ...builtinMongoBackup } : null,
            giteaBackupData: builtinGiteaBackup ? { ...builtinGiteaBackup } : null,
            mongoPvc: mongoDep?.pvc || { exists: false, name: "mongo-data-mongodb-0", uid: "", resourceVersion: "", phase: "", volumeName: "" },
            giteaPvc: giteaDep?.pvc || { exists: false, name: "gitea-data-gitea-0", uid: "", resourceVersion: "", phase: "", volumeName: "" },
            anyMongoPvc: hasMongoPvc,
            anyGiteaPvc: hasGiteaPvc,
            mongoSts: mongoDep?.sts || { exists: false, uid: "", replicas: 0, readyReplicas: 0, pvcTemplateName: "" },
            giteaSts: giteaDep?.sts || { exists: false, uid: "", replicas: 0, readyReplicas: 0, pvcTemplateName: "" },
            mongoPod: mongoDep?.pod || { exists: false, name: "mongodb-0", uid: "", phase: "", ready: false, mountedPvcName: "" },
            giteaPod: giteaDep?.pod || { exists: false, name: "gitea-0", uid: "", phase: "", ready: false, mountedPvcName: "" },
            mongoSvc: mongoDep?.svc || { exists: false, uid: "", endpointPodUids: [], endpointPodNames: [] },
            giteaSvc: giteaDep?.svc || { exists: false, uid: "", endpointPodUids: [], endpointPodNames: [] },
        };

        const result = {
            hasAnyConfig,
            k8sReadFailed,
            mixedState,
            mixedStateError,
            dbContradiction,
            appCenterMode: appCenterInfo.deployMode || "",
            appCenterExists: appCenterInfo.exists,
            localEntryExists: entryExists,
            deployMode,
            gatewayPort: existingGatewayPort,
            webClientPort: existingWebPort,
            giteaRegistryEntryPort: existingGiteaPort,
            initialized,
            hasSuperAdmin,
            accountCount,
            hasAccounts,
            inspectFailed,
            hasBusinessApps,
            businessAppCount,
            hasBuiltinMongoPvc: hasMongoPvc,
            hasBuiltinGiteaPvc: hasGiteaPvc,
            builtinBackupAvailable: Boolean(builtinMongoBackup),
            builtinGiteaBackupAvailable: Boolean(builtinGiteaBackup),
            builtinBackupInitialized:
                builtinMongoBackupFull?.annotations?.[BACKUP_ANNOTATION_KEYS.initialized] === "1" ||
                builtinMongoBackup?.was_initialized === "1",
            builtinState,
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
        result.builtinSwitchback = evaluateBuiltinSwitchbackReadiness({
            existing: result,
            project,
            coreNs,
        });
        result.builtinSwitchout = evaluateBuiltinSwitchoutReadiness({
            existing: result,
            project,
            coreNs,
        });
        return result;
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
        writeHandshakeTimeoutSec = null,
    }) => {
        const eff = effective || resolveEffectiveConfig();
        const childEnv = { ...baseEnv };
        // 子进程显式接收父进程确认的完整启动参数并忽略旧文件，避免二次读文件或继承陈旧环境变量。
        delete childEnv.DEPLOY_CLUSTER_UID;
        delete childEnv.SKYNET_WIZARD_HANDSHAKE;
        delete childEnv.SKYNET_WIZARD_WRITE_HANDSHAKE_TIMEOUT_SEC;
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
        if (writeHandshakeTimeoutSec && Number(writeHandshakeTimeoutSec) > 0) {
            childEnv.SKYNET_WIZARD_WRITE_HANDSHAKE_TIMEOUT_SEC = String(
                Math.ceil(Number(writeHandshakeTimeoutSec)),
            );
        }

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
            // 独立进程组：终端 Ctrl+C 只发给向导父进程，不直接打断已进入写入阶段的启动脚本；
            // 写前取消时父进程按进程组整体终止 start.sh 及构建派生子进程。
            detached: process.platform !== "win32",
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
        readSecretFull,
        readSecret,
        writeSecretConditional,
        applySecret,
        deleteSecret,
        inspectLocalEntry,
        scaleLocalEntry,
        hasBuiltinMongoPvc,
        inspectAppCenterMode,
        inspectBuiltinDependency,
        probeMongo,
        probeBuiltinGitea,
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

function isProcessGroupAlive(pid) {
    if (process.platform === "win32" || !Number.isInteger(pid) || pid <= 0) return false;
    try {
        process.kill(-pid, 0);
        return true;
    } catch (err) {
        return err?.code !== "ESRCH";
    }
}

export async function terminateChildProcess(child, opts = {}) {
    if (!child) return { stopped: true, pid: null, pgid: null, error: "" };
    const timeoutOpts =
        typeof opts === "number" ? { termTimeoutMs: opts, killTimeoutMs: 2_000 } : opts;
    const termTimeoutMs = Number(timeoutOpts.termTimeoutMs ?? 3_000);
    const killTimeoutMs = Number(timeoutOpts.killTimeoutMs ?? 2_000);
    const pid = Number.isInteger(child.pid) && child.pid > 0 ? child.pid : null;
    // 只有真实 OS 子进程（具有 spawnfile/spawnargs 或显式标记 realProcessGroup）才使用 -pid 进程组信号
    const useProcessGroup =
        process.platform !== "win32" &&
        pid !== null &&
        Boolean(child.spawnfile || child.realProcessGroup);

    const isChildEnded = () => child.exitCode !== null || child.signalCode !== null;
    const isAllDead = () => isChildEnded() && (!useProcessGroup || !isProcessGroupAlive(pid));

    if (isAllDead()) {
        return { stopped: true, pid, pgid: useProcessGroup ? pid : null, error: "" };
    }

    const sendSig = (sig) => {
        if (useProcessGroup) {
            try {
                process.kill(-pid, sig);
            } catch {}
        }
        try {
            if (typeof child.kill === "function") child.kill(sig);
        } catch {}
    };

    try {
        if (child.stdio?.[4] && !child.stdio[4].destroyed && !child.stdio[4].writableEnded) {
            child.stdio[4].end("ABORT\n");
        }
    } catch {}

    const waitUntilDead = (limitMs) =>
        new Promise((resolve) => {
            if (isAllDead()) {
                resolve(true);
                return;
            }
            let settled = false;
            const finish = (ok) => {
                if (settled) return;
                settled = true;
                clearTimeout(timer);
                clearInterval(poller);
                if (typeof child.off === "function") {
                    child.off("close", onEvent);
                    child.off("exit", onEvent);
                }
                resolve(ok);
            };
            const onEvent = () => {
                if (isAllDead()) finish(true);
            };
            const poller = setInterval(() => {
                if (isAllDead()) finish(true);
            }, 40);
            if (typeof poller.unref === "function") poller.unref();
            const timer = setTimeout(() => finish(isAllDead()), Math.max(20, limitMs));
            if (typeof timer.unref === "function") timer.unref();
            if (typeof child.on === "function") {
                child.on("close", onEvent);
                child.on("exit", onEvent);
            }
        });

    sendSig("SIGTERM");
    if (await waitUntilDead(termTimeoutMs)) {
        return { stopped: true, pid, pgid: useProcessGroup ? pid : null, error: "" };
    }

    sendSig("SIGKILL");
    if (await waitUntilDead(killTimeoutMs)) {
        return { stopped: true, pid, pgid: useProcessGroup ? pid : null, error: "" };
    }

    return {
        stopped: false,
        pid,
        pgid: useProcessGroup ? pid : null,
        error: `在 SIGTERM/SIGKILL 后仍无法确认启动脚本或派生进程组已停止（pid=${pid ?? "未知"}）`,
    };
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
    const childTermOpts =
        options.childTerminateTimeoutMs !== undefined
            ? {
                  termTimeoutMs: options.childTerminateTimeoutMs,
                  killTimeoutMs: options.childTerminateTimeoutMs,
              }
            : { termTimeoutMs: 3_000, killTimeoutMs: 2_000 };
    const responseFlushTimeoutMs = Number(options.responseFlushTimeoutMs ?? 1_500);

    let applying = false;
    let activeTaskPromise = null;
    let lastTaskExitCode = null;
    let persistentWriteStarted = false;
    let handedOff = false;
    let cancelRequested = false;
    let cancelled = false;
    let fatalShutdownRequested = false;
    let childStopUnverified = false;
    let unverifiedChildInfo = null;
    let currentPhase = "idle";
    let activeChild = null;
    let abortActiveChildWait = null;
    let cancelPromise = null;
    let exitCalled = false;
    let activeProbes = 0;
    const activeProbePromises = new Set();
    let cachedStatus = null;
    let inFlightStatus = null;
    let statusGeneration = 0;
    const checkedPortCache = new Map();
    const verifiedMongoProbes = new Map();
    const verifiedGiteaProbes = new Map();
    const verifiedBuiltinMongoProbes = new Map();
    const verifiedBuiltinGiteaProbes = new Map();
    const reviewedSnapshots = new Map();

    const invalidateStatusCaches = () => {
        statusGeneration += 1;
        cachedStatus = null;
        checkedPortCache.clear();
        reviewedSnapshots.clear();
        verifiedMongoProbes.clear();
        verifiedGiteaProbes.clear();
        verifiedBuiltinMongoProbes.clear();
        verifiedBuiltinGiteaProbes.clear();
    };

    const getCanCancel = () =>
        !persistentWriteStarted &&
        !handedOff &&
        !cancelRequested &&
        !cancelled &&
        !fatalShutdownRequested &&
        !childStopUnverified &&
        !exitCalled;

    const triggerWizardExitOnce = (code, opts = {}) => {
        if (exitCalled) return;
        exitCalled = true;
        onWizardExit(code, opts);
    };

    const isUnavailableForMutation = () =>
        handedOff ||
        cancelled ||
        cancelRequested ||
        fatalShutdownRequested ||
        childStopUnverified ||
        exitCalled;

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
            builtinState: _dropBuiltinRaw,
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
            mixedState: Boolean(rest.mixedState),
            mixedStateError: sanitizeDiagnosticText(rest.mixedStateError || ""),
            dbContradiction: sanitizeDiagnosticText(rest.dbContradiction || ""),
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
            builtinSwitchback:
                existing.builtinSwitchback ||
                evaluateBuiltinSwitchbackReadiness({
                    existing,
                    project: info.project,
                    coreNs: info.coreNs,
                }),
            builtinSwitchout:
                existing.builtinSwitchout ||
                evaluateBuiltinSwitchoutReadiness({
                    existing,
                    project: info.project,
                    coreNs: info.coreNs,
                }),
            applying,
            statusGeneration,
            phase: currentPhase,
            canCancel: getCanCancel(),
            persistentWriteStarted,
            handedOff,
            cancelled,
            childStopUnverified,
        };
    };

    const recordPortCheckResults = (gen, { webPort, gatewayPort, giteaPort, portConflicts }) => {
        if (gen !== statusGeneration) return;
        const conflictByPort = new Map();
        for (const c of portConflicts?.allConflicts || []) {
            conflictByPort.set(Number(c.port), c);
        }
        for (const [key, field, label, p] of [
            ["WEB_CLIENT_PORT", "webClientPort", "Web 入口端口", Number(webPort)],
            ["GATEWAY_PORT", "gatewayPort", "Gateway 端口", Number(gatewayPort)],
            ["GITEA_REGISTRY_ENTRY_PORT", "giteaRegistryEntryPort", "镜像入口端口", Number(giteaPort)],
        ]) {
            if (!Number.isInteger(p) || p < 1 || p > 65535) continue;
            const c = conflictByPort.get(p) || null;
            checkedPortCache.set(p, {
                port: p,
                key,
                field,
                label,
                free: !c,
                code: c?.code || "",
                error: c?.error || "",
                generation: gen,
                at: Date.now(),
            });
        }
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
        if (!forceRefresh && inFlightStatus) return inFlightStatus;
        // 主动重检开始即同步作废旧结果、验证缓存和确认凭据，重检失败绝不再用上次缓存发放许可。
        if (forceRefresh) {
            invalidateStatusCaches();
        }
        const myGen = statusGeneration;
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
            const webPort = Number(eff.values.WEB_CLIENT_PORT || 18788);
            const gatewayPort = Number(eff.values.GATEWAY_PORT || 18787);
            const giteaPort = Number(eff.values.GITEA_REGISTRY_ENTRY_PORT || existing.giteaRegistryEntryPort || 18790);
            const mirror = await adapter.readK3sMirrorConfig(registryHost, giteaPort);
            const portConflicts = await inspectHostPortConflicts({
                webPort,
                gatewayPort,
                giteaPort,
                lockedEnv: eff.lockedEnv || {},
                localEntry: maintenance.active ? null : localEntry,
                ownListeningPort: getBoundPort() || webPort,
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
                statusGeneration: myGen,
                fetchedAt: Date.now(),
            };
            if (myGen === statusGeneration && !applying && !isUnavailableForMutation()) {
                cachedStatus = entry;
                recordPortCheckResults(myGen, { webPort, gatewayPort, giteaPort, portConflicts });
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

    const probeBuiltinMongoLive = async (info, existing) => {
        const sb =
            existing.builtinSwitchback ||
            evaluateBuiltinSwitchbackReadiness({
                existing,
                project: info.project,
                coreNs: info.coreNs,
            });
        if (sb.blocked || sb.mode !== "restore_ready") {
            return {
                ok: false,
                code: sb.code || "BUILTIN_NOT_READY",
                error: sb.reason || "内置 MongoDB 当前不可核验",
                cleanupWarnings: [],
            };
        }
        const backupMongo =
            existing.builtinState?.mongoBackupData ||
            (await adapter.readSecret(info.coreNs, "skynet-mongo-config-builtin-backup"));
        if (!backupMongo || !backupMongo.username || !backupMongo.password) {
            return {
                ok: false,
                code: "BUILTIN_BACKUP_MISSING",
                error: "缺少 skynet-mongo-config-builtin-backup 凭据",
                cleanupWarnings: [],
            };
        }
        return adapter
            .probeMongo({
                project: info.project,
                coreNs: info.coreNs,
                coreNsExists: info.coreNsExists !== false,
                mongo: {
                    host: `mongodb.${info.coreNs}.svc`,
                    port: Number(backupMongo.port || 27017),
                    authdb: backupMongo.authdb || "admin",
                    name: backupMongo.name || "skynet_agent",
                    username: backupMongo.username,
                    password: backupMongo.password,
                },
                mode: "inspect",
            })
            .catch((err) => ({
                ok: false,
                error: sanitizeDiagnosticText(err instanceof Error ? err.message : String(err)),
                cleanupWarnings: [],
            }));
    };

    const probeBuiltinGiteaLive = async (info, existing) => {
        const sb =
            existing.builtinSwitchback ||
            evaluateBuiltinSwitchbackReadiness({
                existing,
                project: info.project,
                coreNs: info.coreNs,
            });
        if (sb.blocked || sb.mode !== "restore_ready") {
            return {
                ok: false,
                code: sb.code || "BUILTIN_NOT_READY",
                message: sb.reason || "内置 Gitea 当前不可核验",
            };
        }
        const backupGitea =
            existing.builtinState?.giteaBackupData ||
            (await adapter.readSecret(info.coreNs, "skynet-gitea-admin-builtin-backup"));
        if (!backupGitea || !backupGitea.username || !backupGitea.password) {
            return {
                ok: false,
                code: "BUILTIN_BACKUP_MISSING",
                message: "缺少 skynet-gitea-admin-builtin-backup 凭据",
            };
        }
        if (typeof adapter.probeBuiltinGitea === "function") {
            return adapter.probeBuiltinGitea({
                coreNs: info.coreNs,
                podName: existing.builtinState?.giteaPod?.name || "gitea-0",
                giteaSec: backupGitea,
            });
        }
        return giteaTester({
            url: backupGitea.url || `http://gitea.${info.coreNs}.svc:3000`,
            org: backupGitea.org || "skynet-apps",
            registryHost: backupGitea.registry_host || `gitea.${info.coreNs}.svc:3000`,
            insecure: true,
            username: backupGitea.username || "",
            password: backupGitea.password || "",
            token: backupGitea.token || "",
        });
    };

    const writePersistentConfig = async ({
        liveInfo,
        expectedFileHash,
        existing,
        target,
        mongoProbe,
        emit,
        pushWarnings,
        checkCanContinueWrite = () => {},
        stepTracker = null,
    }) => {
        const tracker = stepTracker || { completed: [], pending: [] };
        const markPending = (steps) => {
            tracker.pending.length = 0;
            tracker.pending.push(...steps);
        };
        const runWriteStep = async (label, fn) => {
            if (tracker.completed.length > 0) {
                checkCanContinueWrite(label);
            }
            const res = await fn();
            const idx = tracker.pending.indexOf(label);
            if (idx !== -1) tracker.pending.splice(idx, 1);
            tracker.completed.push(label);
            return res;
        };

        const writeSecretChecked = async ({
            name,
            stringData,
            expectedMeta = null,
            annotations = null,
            stripBackupAnnotations = false,
        }) => {
            if (typeof adapter.writeSecretConditional === "function") {
                return adapter.writeSecretConditional({
                    ns: liveInfo.coreNs,
                    name,
                    project: liveInfo.project,
                    stringData,
                    expectedMeta,
                    annotations,
                    stripBackupAnnotations,
                });
            }
            return adapter.applySecret(
                liveInfo.coreNs,
                name,
                liveInfo.project,
                stringData,
                annotations,
            );
        };

        let coreNsUid = liveInfo.coreNsUid || "";
        let coreNsExists = liveInfo.coreNsExists !== false;
        const builtinMongoHost = `mongodb.${liveInfo.coreNs}.svc`;
        const builtinGiteaUrl = `http://gitea.${liveInfo.coreNs}.svc:3000`;
        const bs = existing?.builtinState || null;
        const isSwitchingOutFromBuiltin =
            target.deployMode === "external-local" &&
            existing?.hasAnyConfig &&
            existing?.deployMode === "local";
        const isSwitchingBackToBuiltin =
            target.deployMode === "local" &&
            existing?.hasAnyConfig &&
            existing?.deployMode === "external-local";
        const switchback = isSwitchingBackToBuiltin
            ? existing.builtinSwitchback ||
              evaluateBuiltinSwitchbackReadiness({
                  existing,
                  project: liveInfo.project,
                  coreNs: liveInfo.coreNs,
              })
            : null;

        if (target.deployMode === "external-local") {
            const planned = [];
            if (!coreNsExists) planned.push("创建核心命名空间");
            if (isSwitchingOutFromBuiltin) planned.push("备份并核实原内置双凭据");
            planned.push("写入 skynet-mongo-config Secret");
            planned.push("写入 skynet-gitea-admin Secret");
            if (mongoProbe?.hasBootstrap) planned.push("同步 platform_settings 外部 Gitea 凭据");
            planned.push("保存部署配置文件");
            markPending(planned);
        } else {
            const planned = [];
            if (coreNsExists && isSwitchingBackToBuiltin) {
                planned.push("核对并更新 skynet-mongo-config Secret");
                planned.push("核对并更新 skynet-gitea-admin Secret");
            }
            planned.push("保存部署配置文件");
            markPending(planned);
        }

        const ensureCoreForSecretWrite = async () => {
            if (coreNsExists) return;
            await runWriteStep("创建核心命名空间", async () => {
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
            });
        };

        let mongoRv = "";
        let giteaRv = "";
        let cleanupBuiltin = false;

        try {
            if (target.deployMode === "external-local") {
                await ensureCoreForSecretWrite();
                if (isSwitchingOutFromBuiltin) {
                    await runWriteStep("备份并核实原内置双凭据", async () => {
                        // 先读齐两端活动凭据，再保存并核实两份备份（带原 PVC 名与 UID 注解），全部成功后再替换活动 Secret。
                        const curMongoFull =
                            typeof adapter.readSecretFull === "function"
                                ? await adapter.readSecretFull(liveInfo.coreNs, "skynet-mongo-config")
                                : null;
                        const curGiteaFull =
                            typeof adapter.readSecretFull === "function"
                                ? await adapter.readSecretFull(liveInfo.coreNs, "skynet-gitea-admin")
                                : null;
                        const curMongo =
                            curMongoFull?.data ||
                            (await adapter.readSecret(liveInfo.coreNs, "skynet-mongo-config"));
                        const curGitea =
                            curGiteaFull?.data ||
                            (await adapter.readSecret(liveInfo.coreNs, "skynet-gitea-admin"));
                        if (!curMongo || curMongo.host !== builtinMongoHost) {
                            throw new Error("切出前读取 skynet-mongo-config 不符合内置模式，已中止备份与写入");
                        }
                        if (!curGitea || curGitea.url !== builtinGiteaUrl) {
                            throw new Error("切出前读取 skynet-gitea-admin 不符合内置模式，已中止备份与写入");
                        }
                        const mongoPvcName = bs?.mongoPvc?.name || "mongo-data-mongodb-0";
                        const mongoPvcUid = bs?.mongoPvc?.uid || "";
                        const giteaPvcName = bs?.giteaPvc?.name || "gitea-data-gitea-0";
                        const giteaPvcUid = bs?.giteaPvc?.uid || "";
                        if (bs && (!mongoPvcUid || !giteaPvcUid)) {
                            throw new Error("缺少内置 MongoDB 或 Gitea 卷 UID，禁止写入无卷身份证据的备份");
                        }

                        const mongoBackupData = {
                            host: curMongo.host,
                            port: String(curMongo.port || "27017"),
                            username: curMongo.username || "",
                            password: curMongo.password || "",
                            authdb: curMongo.authdb || "admin",
                            name: curMongo.name || "skynet_agent",
                            was_initialized: existing.initialized ? "1" : "0",
                        };
                        const giteaBackupData = {
                            url: curGitea.url,
                            org: curGitea.org || "skynet-apps",
                            registry_host: curGitea.registry_host || `gitea.${liveInfo.coreNs}.svc:3000`,
                            insecure: curGitea.insecure || "1",
                            username: curGitea.username || "",
                            password: curGitea.password || "",
                        };
                        if (curGitea.token) giteaBackupData.token = curGitea.token;

                        const mongoBackupAnn = {
                            [BACKUP_ANNOTATION_KEYS.project]: liveInfo.project,
                            [BACKUP_ANNOTATION_KEYS.pvcName]: mongoPvcName,
                            [BACKUP_ANNOTATION_KEYS.pvcUid]: mongoPvcUid,
                            [BACKUP_ANNOTATION_KEYS.initialized]: existing.initialized ? "1" : "0",
                        };
                        const giteaBackupAnn = {
                            [BACKUP_ANNOTATION_KEYS.project]: liveInfo.project,
                            [BACKUP_ANNOTATION_KEYS.pvcName]: giteaPvcName,
                            [BACKUP_ANNOTATION_KEYS.pvcUid]: giteaPvcUid,
                            [BACKUP_ANNOTATION_KEYS.initialized]: existing.initialized ? "1" : "0",
                        };

                        await writeSecretChecked({
                            name: "skynet-mongo-config-builtin-backup",
                            stringData: mongoBackupData,
                            expectedMeta: bs?.mongoBackupMeta?.exists ? bs.mongoBackupMeta : null,
                            annotations: mongoBackupAnn,
                        });
                        await writeSecretChecked({
                            name: "skynet-gitea-admin-builtin-backup",
                            stringData: giteaBackupData,
                            expectedMeta: bs?.giteaBackupMeta?.exists ? bs.giteaBackupMeta : null,
                            annotations: giteaBackupAnn,
                        });

                        // 核实两份备份均已落盘且凭据与卷 UID 注解完整，再允许替换活动 Secret 与停用内置工作负载
                        if (typeof adapter.readSecretFull === "function") {
                            const [verifyM, verifyG] = await Promise.all([
                                adapter.readSecretFull(liveInfo.coreNs, "skynet-mongo-config-builtin-backup"),
                                adapter.readSecretFull(liveInfo.coreNs, "skynet-gitea-admin-builtin-backup"),
                            ]);
                            if (
                                !verifyM?.exists ||
                                verifyM.data?.host !== builtinMongoHost ||
                                !verifyM.data?.password ||
                                (mongoPvcUid &&
                                    verifyM.annotations?.[BACKUP_ANNOTATION_KEYS.pvcUid] !== mongoPvcUid)
                            ) {
                                throw new Error("核实 skynet-mongo-config-builtin-backup 落盘结果失败，已中止替换活动配置");
                            }
                            if (
                                !verifyG?.exists ||
                                verifyG.data?.url !== builtinGiteaUrl ||
                                !verifyG.data?.password ||
                                (giteaPvcUid &&
                                    verifyG.annotations?.[BACKUP_ANNOTATION_KEYS.pvcUid] !== giteaPvcUid)
                            ) {
                                throw new Error("核实 skynet-gitea-admin-builtin-backup 落盘结果失败，已中止替换活动配置");
                            }
                        }

                        cleanupBuiltin = true;
                        emit({
                            type: "log",
                            line: "已备份并核实原内置 MongoDB 与 Gitea Secret 及原卷 UID 注解",
                        });
                    });
                }

                await runWriteStep("写入 skynet-mongo-config Secret", async () => {
                    const mongoApplyRes = await writeSecretChecked({
                        name: "skynet-mongo-config",
                        stringData: {
                            host: target.mongo.host,
                            port: String(target.mongo.port),
                            username: target.mongo.username,
                            password: target.mongo.password,
                            authdb: target.mongo.authdb,
                            name: target.mongo.name,
                            egress_cidrs: target.mongo.egressCidrs.join(","),
                        },
                        expectedMeta: bs?.activeMongoMeta?.exists ? bs.activeMongoMeta : null,
                        stripBackupAnnotations: true,
                    });
                    mongoRv = mongoApplyRes?.resourceVersion || "";
                });

                await runWriteStep("写入 skynet-gitea-admin Secret", async () => {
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
                    const giteaApplyRes = await writeSecretChecked({
                        name: "skynet-gitea-admin",
                        stringData: giteaSecretData,
                        expectedMeta: bs?.activeGiteaMeta?.exists ? bs.activeGiteaMeta : null,
                        stripBackupAnnotations: true,
                    });
                    giteaRv = giteaApplyRes?.resourceVersion || "";
                    emit({
                        type: "log",
                        line: "已按版本前提替换 K8s Secret：skynet-mongo-config 与 skynet-gitea-admin",
                    });
                });

                if (mongoProbe?.hasBootstrap) {
                    await runWriteStep("同步 platform_settings 外部 Gitea 凭据", async () => {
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
                    });
                }
            } else if (coreNsExists && isSwitchingBackToBuiltin) {
                // 仅使用已核实的切回分支与复核期捕获的备份快照，绝不临写入重选备份
                await runWriteStep("核对并更新 skynet-mongo-config Secret", async () => {
                    if (switchback?.mode === "restore_ready") {
                        const src = bs?.mongoBackupData;
                        if (!src || src.host !== builtinMongoHost || !src.password) {
                            throw new Error("待恢复的内置 MongoDB 备份快照缺失，已中止写入");
                        }
                        // 精确替换受管字段，清除 egress_cidrs / was_initialized 及备份注解
                        const cleanMongoData = {
                            host: src.host,
                            port: String(src.port || "27017"),
                            username: src.username || "root",
                            password: src.password,
                            authdb: src.authdb || "admin",
                            name: src.name || "skynet_agent",
                        };
                        const mongoRes = await writeSecretChecked({
                            name: "skynet-mongo-config",
                            stringData: cleanMongoData,
                            expectedMeta: bs?.activeMongoMeta?.exists ? bs.activeMongoMeta : null,
                            stripBackupAnnotations: true,
                        });
                        mongoRv = mongoRes?.resourceVersion || "";
                        emit({
                            type: "log",
                            line: "已按核实版本从备份恢复内置 MongoDB Secret（skynet-mongo-config）",
                        });
                    } else if (switchback?.mode === "fresh") {
                        await adapter.deleteSecret(liveInfo.coreNs, "skynet-mongo-config");
                        emit({
                            type: "log",
                            line: "已清理旧外部 MongoDB Secret，将由 start.sh 生成全新内置配置",
                        });
                    } else {
                        throw new Error(switchback?.reason || "当前状态不允许切回内置 MongoDB");
                    }
                });
                await runWriteStep("核对并更新 skynet-gitea-admin Secret", async () => {
                    if (switchback?.mode === "restore_ready") {
                        const src = bs?.giteaBackupData;
                        if (!src || src.url !== builtinGiteaUrl || !src.password) {
                            throw new Error("待恢复的内置 Gitea 备份快照缺失，已中止写入");
                        }
                        // 精确替换受管字段，清除过期外部 token、egress_cidrs 及备份注解
                        const cleanGiteaData = {
                            url: src.url,
                            org: src.org || "skynet-apps",
                            registry_host: src.registry_host || `gitea.${liveInfo.coreNs}.svc:3000`,
                            insecure: src.insecure || "1",
                            username: src.username || "skynet-admin",
                            password: src.password,
                        };
                        if (src.token) cleanGiteaData.token = src.token;
                        const giteaRes = await writeSecretChecked({
                            name: "skynet-gitea-admin",
                            stringData: cleanGiteaData,
                            expectedMeta: bs?.activeGiteaMeta?.exists ? bs.activeGiteaMeta : null,
                            stripBackupAnnotations: true,
                        });
                        giteaRv = giteaRes?.resourceVersion || "";
                        emit({
                            type: "log",
                            line: "已按核实版本从备份恢复内置 Gitea Secret（skynet-gitea-admin）",
                        });
                    } else if (switchback?.mode === "fresh") {
                        await adapter.deleteSecret(liveInfo.coreNs, "skynet-gitea-admin");
                        emit({
                            type: "log",
                            line: "已清理旧外部 Gitea Secret，将由 start.sh 生成全新内置配置",
                        });
                    } else {
                        throw new Error(switchback?.reason || "当前状态不允许切回内置 Gitea");
                    }
                });
            } else if (coreNsExists && existing?.deployMode === "local") {
                // 原本内置、依赖未变（例如单纯改端口）：保留活动凭据与当前 RV，不套用历史备份
                mongoRv = bs?.activeMongoMeta?.resourceVersion || "";
                giteaRv = bs?.activeGiteaMeta?.resourceVersion || "";
            }
            const boundIdentity = {
                project: liveInfo.project,
                coreNs: liveInfo.coreNs,
                appsNs: liveInfo.appsNs,
                kubeContext: liveInfo.kubeContext || "",
                clusterUid: liveInfo.clusterUid || "",
            };
            await runWriteStep("保存部署配置文件", async () => {
                const writtenPath = adapter.writeDeployEnv(target, {
                    boundIdentity,
                    expectedFileHash,
                });
                emit({
                    type: "log",
                    line: `已写入部署配置：${path.relative(REPO_ROOT, writtenPath)}`,
                });
            });
            return {
                coreNsUid,
                mongoRv,
                giteaRv,
                cleanupBuiltin,
                clusterUid: liveInfo.clusterUid || "",
            };
        } catch (err) {
            if (err && typeof err === "object") {
                err.completedSteps = [...tracker.completed];
                err.pendingSteps = [...tracker.pending];
            }
            throw err;
        }
    };

    const performPreWriteShutdown = ({
        reason = "USER_CANCEL",
        exitCode = 0,
        fromActiveTask = false,
    } = {}) => {
        if (persistentWriteStarted || handedOff) {
            return Promise.resolve({
                ok: false,
                blockedByWrite: true,
                persistentWriteStarted,
                handedOff,
                childStopUnverified,
                unverifiedChildInfo,
                retainLock: childStopUnverified,
                exitCode: lastTaskExitCode ?? 1,
            });
        }
        cancelRequested = true;
        if (reason === "USER_CANCEL" || reason.startsWith("SIGNAL_")) {
            cancelled = true;
        } else {
            fatalShutdownRequested = true;
        }
        currentPhase = "cancelling";
        reviewedSnapshots.clear();

        if (cancelPromise) return cancelPromise;

        cancelPromise = (async () => {
            if (activeChild) {
                const termRes = await terminateChildProcess(activeChild, childTermOpts);
                if (!termRes.stopped) {
                    childStopUnverified = true;
                    unverifiedChildInfo = termRes;
                    if (typeof abortActiveChildWait === "function") {
                        const abortErr = new Error(termRes.error);
                        abortErr.code = "CHILD_STOP_UNVERIFIED";
                        abortActiveChildWait(abortErr);
                    }
                } else {
                    activeChild = null;
                }
            }

            if (!fromActiveTask && activeTaskPromise) {
                await Promise.allSettled([activeTaskPromise]);
            }

            if (activeChild && !childStopUnverified) {
                const termRes2 = await terminateChildProcess(activeChild, childTermOpts);
                if (!termRes2.stopped) {
                    childStopUnverified = true;
                    unverifiedChildInfo = termRes2;
                } else {
                    activeChild = null;
                }
            }

            await waitActiveProbes();
            stopListeningImmediate();
            const p = getBoundPort();
            if (p > 0) {
                await waitPortFree(p, 5_000, 80, probePort);
            }

            let restoreResult = { restored: false, message: "" };
            let retainLock = false;
            let finalExitCode = exitCode;

            if (childStopUnverified) {
                retainLock = true;
                finalExitCode = 1;
                restoreResult = {
                    restored: false,
                    reason: "CHILD_STOP_UNVERIFIED",
                    error:
                        unverifiedChildInfo?.error ||
                        "仍无法确认启动脚本或派生进程已停止，已阻止自动恢复并保留项目互斥锁",
                };
            } else {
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
                if (maintenance.active && !restoreResult.restored) {
                    finalExitCode = 1;
                }
            }

            currentPhase =
                reason === "USER_CANCEL" || reason.startsWith("SIGNAL_") ? "cancelled" : "failed";
            return {
                ok: !childStopUnverified && (!maintenance.active || Boolean(restoreResult.restored)),
                blockedByWrite: false,
                persistentWriteStarted: false,
                childStopUnverified,
                unverifiedChildInfo,
                restoreResult,
                retainLock,
                exitCode: finalExitCode,
            };
        })();
        return cancelPromise;
    };

    const server = http.createServer(async (req, res) => {
        try {
            const rawPath = (req.url || "/").split("?")[0];
            const isCancelEndpoint = req.method === "POST" && rawPath === "/api/cancel";
            if (
                handedOff ||
                exitCalled ||
                fatalShutdownRequested ||
                childStopUnverified ||
                ((cancelled || cancelRequested) && !isCancelEndpoint)
            ) {
                sendJson(
                    res,
                    503,
                    { error: "安装向导已结束或正在交接端口，管理接口不可用" },
                    { Connection: "close" },
                );
                return;
            }

            const boundPort = getBoundPort();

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
                const checkPortsOnly = parsedUrl.searchParams.get("checkPorts") === "1";
                if (applying || activeTaskPromise) {
                    if (forceRefresh || checkPortsOnly) {
                        sendJson(res, 409, { error: "正在执行部署，暂不允许刷新或重检端口" });
                        return;
                    }
                    if (cachedStatus) {
                        sendJson(res, 200, buildStatusPayload(cachedStatus));
                    } else {
                        sendJson(res, 200, {
                            applying: true,
                            statusGeneration,
                            phase: currentPhase,
                            canCancel: getCanCancel(),
                            persistentWriteStarted,
                            handedOff,
                            cancelled,
                            childStopUnverified,
                        });
                    }
                    return;
                }
                if (isUnavailableForMutation()) {
                    sendJson(
                        res,
                        503,
                        { error: "安装向导已结束或正在取消，请查看终端输出" },
                        { Connection: "close" },
                    );
                    return;
                }
                // 仅检测变动的可编辑端口（Gateway / 镜像入口端口），不重跑整套集群环境检查。
                if (checkPortsOnly) {
                    if (!cachedStatus) {
                        sendJson(res, 409, {
                            ok: false,
                            code: "STATUS_REQUIRED",
                            error: "尚未完成环境检查，请先刷新环境状态",
                        });
                        return;
                    }
                    const myGen = statusGeneration;
                    const { info, eff } = cachedStatus;
                    const fixedWeb = Number(eff.values.WEB_CLIENT_PORT) || boundPort;
                    const rawGw = parsedUrl.searchParams.get("gatewayPort");
                    const rawGitea = parsedUrl.searchParams.get("giteaRegistryEntryPort");
                    let validated;
                    try {
                        validated = validateSetupInput(
                            {
                                deployMode: "local",
                                webClientPort: fixedWeb,
                                gatewayPort: rawGw !== null ? rawGw : Number(eff.values.GATEWAY_PORT),
                                giteaRegistryEntryPort:
                                    rawGitea !== null
                                        ? rawGitea
                                        : Number(eff.values.GITEA_REGISTRY_ENTRY_PORT),
                                skipBuild: eff.values.SKIP_BUILD === "1",
                            },
                            {
                                lockedEnv: {
                                    ...(eff.lockedEnv || {}),
                                    DEPLOY_MODE: "local",
                                    SKIP_BUILD: eff.values.SKIP_BUILD === "1" ? "1" : "0",
                                },
                                fixedWebPort: fixedWeb,
                                defaultSkipBuild: eff.values.SKIP_BUILD === "1",
                            },
                        );
                    } catch (err) {
                        sendJson(res, 400, {
                            ok: false,
                            error: sanitizeDiagnosticText(err instanceof Error ? err.message : String(err)),
                            field: err?.field || "gatewayPort",
                        });
                        return;
                    }
                    const localEntry = maintenance.active
                        ? null
                        : resolveEffectiveLocalEntryForExisting(info);
                    const ownEntryPorts = new Set();
                    if (localEntry?.exists && Number(localEntry.replicas || 0) > 0) {
                        for (const p of [localEntry.webPort, localEntry.gatewayPort, localEntry.giteaPort]) {
                            if (Number.isInteger(Number(p)) && Number(p) > 0) ownEntryPorts.add(Number(p));
                        }
                    }
                    const editableConflicts = [];
                    const lockedConflicts = [];
                    const allConflicts = [];
                    const checkOneEditable = async (key, field, label, portNum) => {
                        const existingCached = checkedPortCache.get(portNum);
                        if (existingCached && existingCached.generation === myGen && existingCached.free) {
                            return;
                        }
                        if (ownEntryPorts.has(portNum)) {
                            if (myGen === statusGeneration) {
                                checkedPortCache.set(portNum, {
                                    port: portNum,
                                    key,
                                    field,
                                    label,
                                    free: true,
                                    code: "",
                                    error: "",
                                    generation: myGen,
                                    at: Date.now(),
                                });
                            }
                            return;
                        }
                        const resProbe = await trackProbe(() => probePort(portNum));
                        if (myGen !== statusGeneration) return;
                        if (resProbe.free) {
                            checkedPortCache.set(portNum, {
                                port: portNum,
                                key,
                                field,
                                label,
                                free: true,
                                code: "",
                                error: "",
                                generation: myGen,
                                at: Date.now(),
                            });
                            return;
                        }
                        const conflict = {
                            key,
                            field,
                            label,
                            port: portNum,
                            code: resProbe.code || "EADDRINUSE",
                            error: `${label}（127.0.0.1:${portNum}）已被宿主机其他进程占用`,
                        };
                        checkedPortCache.set(portNum, {
                            ...conflict,
                            free: false,
                            generation: myGen,
                            at: Date.now(),
                        });
                        allConflicts.push(conflict);
                        if (eff.lockedEnv?.[key]) lockedConflicts.push(conflict);
                        else editableConflicts.push(conflict);
                    };
                    await checkOneEditable("GATEWAY_PORT", "gatewayPort", "Gateway 端口", validated.gatewayPort);
                    await checkOneEditable(
                        "GITEA_REGISTRY_ENTRY_PORT",
                        "giteaRegistryEntryPort",
                        "镜像入口端口",
                        validated.giteaRegistryEntryPort,
                    );
                    sendJson(res, 200, {
                        ok: allConflicts.length === 0,
                        statusGeneration: myGen,
                        gatewayPort: validated.gatewayPort,
                        giteaRegistryEntryPort: validated.giteaRegistryEntryPort,
                        portConflicts: {
                            webConflict: null,
                            lockedConflicts,
                            editableConflicts,
                            allConflicts,
                        },
                    });
                    return;
                }
                const entry = await loadLiveStatus(forceRefresh);
                sendJson(res, 200, buildStatusPayload(entry));
                return;
            }

            if (req.method === "POST" && pathname === "/api/test-mongo") {
                const body = await readJsonBody(req);
                if (applying || activeTaskPromise || isUnavailableForMutation()) {
                    sendJson(res, 409, {
                        ok: false,
                        error: "已有部署任务正在运行或向导正在退出，请等待完成",
                    });
                    return;
                }
                const probeGen = statusGeneration;
                const isBuiltinTarget = body.targetKind === "builtin" || body.builtin === true;
                if (isBuiltinTarget) {
                    if (!cachedStatus) {
                        sendJson(res, 409, {
                            ok: false,
                            targetKind: "builtin",
                            code: "STATUS_REQUIRED",
                            error: "尚未完成环境检查或上次检查失败，请先刷新环境状态",
                        });
                        return;
                    }
                    const { info, existing } = cachedStatus;
                    const sb =
                        existing.builtinSwitchback ||
                        evaluateBuiltinSwitchbackReadiness({
                            existing,
                            project: info.project,
                            coreNs: info.coreNs,
                        });
                    if (sb.blocked || sb.mode !== "restore_ready") {
                        sendJson(res, 200, {
                            ok: false,
                            targetKind: "builtin",
                            code: sb.code || "BUILTIN_NOT_READY",
                            error: sb.reason || "当前内置 MongoDB 不可执行切回只读核验",
                            cleanupWarnings: [],
                        });
                        return;
                    }
                    const probe = await trackProbe(async () => probeBuiltinMongoLive(info, existing));
                    const cleanWarnings = sanitizeCleanupWarnings(probe.cleanupWarnings);
                    const cleanProbe = {
                        ok: Boolean(probe.ok),
                        targetKind: "builtin",
                        latencyMs: Number(probe.latencyMs || 0),
                        hasBootstrap: Boolean(probe.hasBootstrap),
                        hasSuperAdmin: Boolean(probe.hasSuperAdmin),
                        accountCount: Number(probe.accountCount || 0),
                        hasAccounts: Boolean(probe.hasAccounts || Number(probe.accountCount || 0) > 0),
                        hasBusinessApps: Boolean(
                            probe.hasBusinessApps || Number(probe.businessAppCount || 0) > 0,
                        ),
                        businessAppCount: Number(probe.businessAppCount || 0),
                        steps: Array.isArray(probe.steps) ? probe.steps : [],
                        cleanupWarnings: cleanWarnings,
                        error: probe.ok
                            ? ""
                            : sanitizeDiagnosticText(probe.error || "内置 MongoDB 只读核验失败"),
                    };
                    const verifyKey = computeBuiltinMongoVerifyKey(existing);
                    if (
                        cleanProbe.ok &&
                        verifyKey &&
                        probeGen === statusGeneration &&
                        !applying &&
                        !isUnavailableForMutation()
                    ) {
                        setBounded(
                            verifiedBuiltinMongoProbes,
                            verifyKey,
                            { probe: cleanProbe, generation: probeGen, at: Date.now() },
                            8,
                        );
                    }
                    sendJson(res, 200, cleanProbe);
                    return;
                }

                const statusInfo = cachedStatus?.info || (await adapter.resolveProject());
                if (applying || activeTaskPromise || isUnavailableForMutation()) {
                    sendJson(res, 409, {
                        ok: false,
                        error: "已有部署任务正在运行或向导正在退出，请等待完成",
                    });
                    return;
                }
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
                    targetKind: "external",
                    latencyMs: Number(probe.latencyMs || 0),
                    probeName: String(probe.probeName || ""),
                    hasBootstrap: Boolean(probe.hasBootstrap),
                    hasSuperAdmin: Boolean(probe.hasSuperAdmin),
                    accountCount: Number(probe.accountCount || 0),
                    hasAccounts: Boolean(probe.hasAccounts || Number(probe.accountCount || 0) > 0),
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
                if (
                    cleanProbe.ok &&
                    probeGen === statusGeneration &&
                    !applying &&
                    !isUnavailableForMutation()
                ) {
                    setBounded(
                        verifiedMongoProbes,
                        computeMongoTargetFingerprint(mongo),
                        { probe: cleanProbe, generation: probeGen, at: Date.now() },
                        8,
                    );
                }
                sendJson(res, 200, cleanProbe);
                return;
            }

            if (req.method === "POST" && pathname === "/api/test-gitea") {
                const body = await readJsonBody(req);
                if (applying || activeTaskPromise || isUnavailableForMutation()) {
                    sendJson(res, 409, {
                        ok: false,
                        error: "已有部署任务正在运行或向导正在退出，请等待完成",
                    });
                    return;
                }
                const probeGen = statusGeneration;
                const isBuiltinTarget = body.targetKind === "builtin" || body.builtin === true;
                if (isBuiltinTarget) {
                    if (!cachedStatus) {
                        sendJson(res, 409, {
                            ok: false,
                            targetKind: "builtin",
                            code: "STATUS_REQUIRED",
                            message: "尚未完成环境检查或上次检查失败，请先刷新环境状态",
                        });
                        return;
                    }
                    const { info, existing } = cachedStatus;
                    const sb =
                        existing.builtinSwitchback ||
                        evaluateBuiltinSwitchbackReadiness({
                            existing,
                            project: info.project,
                            coreNs: info.coreNs,
                        });
                    if (sb.blocked || sb.mode !== "restore_ready") {
                        sendJson(res, 200, {
                            ok: false,
                            targetKind: "builtin",
                            code: sb.code || "BUILTIN_NOT_READY",
                            message: sb.reason || "当前内置 Gitea 不可执行切回只读核验",
                        });
                        return;
                    }
                    const result = await trackProbe(async () => probeBuiltinGiteaLive(info, existing));
                    const cleanResult = {
                        ok: Boolean(result.ok),
                        targetKind: "builtin",
                        latencyMs: Number(result.latencyMs || 0),
                        basicChecked: Boolean(result.basicChecked),
                        orgExists: Boolean(result.orgExists),
                        orgPrivate: result.orgPrivate !== false,
                        hasRepos: Boolean(result.hasRepos),
                        ociOk: Boolean(result.ociOk),
                        message: sanitizeDiagnosticText(result.message || result.error || ""),
                    };
                    const verifyKey = computeBuiltinGiteaVerifyKey(existing);
                    if (
                        cleanResult.ok &&
                        verifyKey &&
                        probeGen === statusGeneration &&
                        !applying &&
                        !isUnavailableForMutation()
                    ) {
                        setBounded(
                            verifiedBuiltinGiteaProbes,
                            verifyKey,
                            { result: cleanResult, generation: probeGen, at: Date.now() },
                            8,
                        );
                    }
                    sendJson(res, 200, cleanResult);
                    return;
                }

                const statusInfo = cachedStatus?.info || (await adapter.resolveProject());
                if (applying || activeTaskPromise || isUnavailableForMutation()) {
                    sendJson(res, 409, {
                        ok: false,
                        error: "已有部署任务正在运行或向导正在退出，请等待完成",
                    });
                    return;
                }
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
                    targetKind: "external",
                    latencyMs: Number(result.latencyMs || 0),
                    basicChecked: Boolean(result.basicChecked),
                    orgExists: Boolean(result.orgExists),
                    message: sanitizeDiagnosticText(result.message || result.error || ""),
                };
                if (
                    cleanResult.ok &&
                    probeGen === statusGeneration &&
                    !applying &&
                    !isUnavailableForMutation()
                ) {
                    setBounded(
                        verifiedGiteaProbes,
                        computeGiteaTargetFingerprint(gitea),
                        { result: cleanResult, generation: probeGen, at: Date.now() },
                        8,
                    );
                }
                sendJson(res, 200, cleanResult);
                return;
            }

            if (req.method === "POST" && pathname === "/api/check-apply") {
                const body = await readJsonBody(req);
                if (applying || activeTaskPromise || isUnavailableForMutation()) {
                    sendJson(res, 409, { error: "已有部署任务正在运行或向导正在退出，请等待完成" });
                    return;
                }
                // 纯计算：绝不隐式刷新、不调用 kubectl、不建 Pod、不绑定端口；未完成环境检查或重检失败时直接拒发许可。
                if (!cachedStatus) {
                    sendJson(res, 409, {
                        code: "STATUS_REQUIRED",
                        mustRefreshStatus: true,
                        error: "尚未完成环境检查或上次重检未通过，请先刷新环境检查后再进入确认页",
                    });
                    return;
                }
                const statusEntry = cachedStatus;
                const { info, eff, existing, mirror, targetIdentity, fileHash } = statusEntry;
                const target = validateSetupInput(body, {
                    lockedEnv: eff.lockedEnv,
                    fixedWebPort: Number(eff.values.WEB_CLIENT_PORT) || boundPort,
                    defaultSkipBuild: eff.values.SKIP_BUILD === "1",
                });
                const skipBuild = target.skipBuild;
                const runLocalPullSelfTest =
                    target.deployMode === "local" && Boolean(body.runLocalPullSelfTest);

                // 从本批次已完成端口检测缓存纯计算端口结论，绝不复用其他端口的检测结果，也不在预览阶段重新绑定端口。
                const cachedPortConflicts = {
                    webConflict: null,
                    lockedConflicts: [],
                    editableConflicts: [],
                    allConflicts: [],
                };
                let uncheckedPort = null;
                for (const [key, field, label, p] of [
                    ["WEB_CLIENT_PORT", "webClientPort", "Web 入口端口", Number(target.webClientPort)],
                    ["GATEWAY_PORT", "gatewayPort", "Gateway 端口", Number(target.gatewayPort)],
                    ["GITEA_REGISTRY_ENTRY_PORT", "giteaRegistryEntryPort", "镜像入口端口", Number(target.giteaRegistryEntryPort)],
                ]) {
                    const rec = checkedPortCache.get(p);
                    if (!rec || rec.generation !== statusGeneration) {
                        if (!uncheckedPort && key !== "WEB_CLIENT_PORT") {
                            uncheckedPort = { key, field, label, port: p };
                        }
                        continue;
                    }
                    if (!rec.free) {
                        const conflict = {
                            key,
                            field,
                            label,
                            port: p,
                            code: rec.code || "EADDRINUSE",
                            error: rec.error || `${label}（127.0.0.1:${p}）已被宿主机其他进程占用`,
                        };
                        cachedPortConflicts.allConflicts.push(conflict);
                        if (key === "WEB_CLIENT_PORT") cachedPortConflicts.webConflict = conflict;
                        else if (eff.lockedEnv?.[key]) cachedPortConflicts.lockedConflicts.push(conflict);
                        else cachedPortConflicts.editableConflicts.push(conflict);
                    }
                }
                const portConflicts = cachedPortConflicts;

                let previewMongoProbe = null;
                let previewGiteaProbe = null;
                let missingStep = null;
                const previewWarnings = [...sanitizeCleanupWarnings(existing.cleanupWarnings)];

                // 优先返回与目标探测无关的确定性阻断原因（现场故障/混杂状态/DB矛盾/应用仓库锁定）
                const preCheckGuard = evaluateRerunGuard({
                    existing,
                    target,
                    coreNs: info.coreNs,
                    project: info.project,
                    mongoProbe: null,
                    giteaProbe: null,
                    confirmManualMigration: false,
                });
                const hardPreCodes = new Set([
                    "CLUSTER_INSPECT_FAILED",
                    "MIXED_CLUSTER_STATE",
                    "DB_STATE_CONTRADICTION",
                    "GITEA_IDENTITY_LOCKED",
                    "BUILTIN_SWITCHOUT_PVC_NOT_READY",
                    "BUILTIN_SWITCHOUT_MOUNT_MISMATCH",
                ]);

                if (!statusEntry.pids?.ok) {
                    missingStep = {
                        step: "choose",
                        code: "NODE_PIDS_LIMIT_MISSING",
                        error: "节点未启用 kubelet podPidsLimit，请先配置 pod-max-pids=2048 并重启 k3s 后点击重新检查",
                    };
                } else if (portConflicts.allConflicts.length > 0) {
                    const first = portConflicts.allConflicts[0];
                    missingStep = {
                        step: "choose",
                        code: "PORT_CONFLICT",
                        field: first.field,
                        error: `${first.error}，请返回修改为空闲端口后再继续`,
                    };
                } else if (uncheckedPort) {
                    missingStep = {
                        step: "choose",
                        code: "PORT_CHECK_REQUIRED",
                        field: uncheckedPort.field,
                        error: `${uncheckedPort.label}（${uncheckedPort.port}）已修改但尚未完成端口占用检测，请先在选择页校验后再继续`,
                    };
                } else if (!preCheckGuard.allowed && hardPreCodes.has(preCheckGuard.code)) {
                    // 直接交由下方 evaluateRerunGuard 返回确定性阻断
                } else if (target.deployMode === "external-local") {
                    const mongoFp = computeMongoTargetFingerprint(target.mongo);
                    const giteaFp = computeGiteaTargetFingerprint(target.gitea);
                    const cachedMongo = verifiedMongoProbes.get(mongoFp);
                    const cachedGitea = verifiedGiteaProbes.get(giteaFp);
                    if (!cachedMongo || cachedMongo.generation !== statusGeneration) {
                        missingStep = {
                            step: "mongo",
                            code: "MONGO_PROBE_REQUIRED",
                            error: "请先完成当前外部 MongoDB 连接与权限实测后再进入确认页",
                        };
                    } else {
                        previewMongoProbe = cachedMongo.probe;
                        previewWarnings.push(...sanitizeCleanupWarnings(cachedMongo.probe.cleanupWarnings));
                        if (!cachedGitea || cachedGitea.generation !== statusGeneration) {
                            missingStep = {
                                step: "gitea",
                                code: "GITEA_PROBE_REQUIRED",
                                error: "请先完成当前外部 Gitea 与 OCI 镜像仓实测后再进入确认页",
                            };
                        } else {
                            previewGiteaProbe = cachedGitea.result;
                        }
                    }
                } else if (existing.hasAnyConfig && existing.deployMode === "external-local") {
                    const sb =
                        existing.builtinSwitchback ||
                        evaluateBuiltinSwitchbackReadiness({
                            existing,
                            project: info.project,
                            coreNs: info.coreNs,
                        });
                    if (sb.mode === "restore_ready") {
                        const mKey = computeBuiltinMongoVerifyKey(existing);
                        const gKey = computeBuiltinGiteaVerifyKey(existing);
                        const cachedBm = mKey ? verifiedBuiltinMongoProbes.get(mKey) : null;
                        const cachedBg = gKey ? verifiedBuiltinGiteaProbes.get(gKey) : null;
                        if (cachedBm && cachedBm.generation === statusGeneration) {
                            previewMongoProbe = cachedBm.probe;
                            previewWarnings.push(...sanitizeCleanupWarnings(cachedBm.probe.cleanupWarnings));
                        }
                        if (cachedBg && cachedBg.generation === statusGeneration) {
                            previewGiteaProbe = cachedBg.result;
                        }
                    }
                }

                const baseGuard = missingStep
                    ? {
                          allowed: false,
                          needsConfirmation: false,
                          code: missingStep.code,
                          step: missingStep.step,
                          field: missingStep.field,
                          diff: preCheckGuard.diff,
                          error: missingStep.error,
                      }
                    : evaluateRerunGuard({
                          existing,
                          target,
                          coreNs: info.coreNs,
                          project: info.project,
                          mongoProbe: previewMongoProbe,
                          giteaProbe: previewGiteaProbe,
                          confirmManualMigration: false,
                      });
                const guard = missingStep
                    ? baseGuard
                    : evaluateRerunGuard({
                          existing,
                          target,
                          coreNs: info.coreNs,
                          project: info.project,
                          mongoProbe: previewMongoProbe,
                          giteaProbe: previewGiteaProbe,
                          confirmManualMigration: Boolean(body.confirmManualMigration),
                      });
                const portDiff = computePortDiff(existing, target);
                // 硬性阻断绝不发放提交许可；仅通过或待勾选迁移确认时才发放 reviewToken。
                const canIssueReviewToken =
                    !eff.ignoreDeployEnv &&
                    (Boolean(guard.allowed) || Boolean(baseGuard.needsConfirmation));
                const reviewToken = canIssueReviewToken ? crypto.randomBytes(16).toString("hex") : "";
                if (canIssueReviewToken) {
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
                            statusGeneration,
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
                }

                sendJson(res, 200, {
                    reviewToken,
                    statusGeneration,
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
                await readJsonBody(req).catch(() => ({}));
                if (persistentWriteStarted || handedOff) {
                    sendJson(res, 409, {
                        ok: false,
                        canCancel: false,
                        code: "CANNOT_CANCEL_AFTER_WRITE",
                        error: "已进入正式写入或端口交接阶段，无法取消并自动恢复旧入口；请等待完成或查看终端排障指引",
                    });
                    return;
                }
                const wasMaintenance = Boolean(maintenance.active);
                const shutdownRes = await performPreWriteShutdown({
                    reason: "USER_CANCEL",
                    exitCode: 0,
                    fromActiveTask: false,
                });
                if (shutdownRes.blockedByWrite) {
                    sendJson(res, 409, {
                        ok: false,
                        canCancel: false,
                        code: "CANNOT_CANCEL_AFTER_WRITE",
                        error: "已进入正式写入或端口交接阶段，无法取消并自动恢复旧入口；请等待完成或查看终端排障指引",
                    });
                    return;
                }
                const restoreResult = shutdownRes.restoreResult || { restored: false };
                const message = shutdownRes.childStopUnverified
                    ? `无法确认启动脚本或派生进程已停止，已阻止自动恢复并保留项目互斥锁：${restoreResult.error || "请按终端提示人工核查"}`
                    : wasMaintenance || restoreResult.restored || Boolean(restoreResult.error)
                      ? restoreResult.restored
                          ? "已取消安装并恢复原有正式入口服务，您可以关闭此页面或重新打开正式网页。"
                          : `已取消安装，但恢复原入口未自动完成：${restoreResult.error || restoreResult.message || "请按终端提示核查并手动恢复"}`
                      : "已取消安装并关闭向导，您可以关闭此浏览器标签页。";
                const flushPromise = waitResponseFlushOrClose(res, responseFlushTimeoutMs);
                if (!res.writableEnded && !res.destroyed) {
                    sendJson(
                        res,
                        shutdownRes.childStopUnverified ? 500 : 200,
                        {
                            ok: !shutdownRes.childStopUnverified,
                            canCancel: false,
                            restored: Boolean(restoreResult.restored),
                            restoreError: restoreResult.error || "",
                            childStopUnverified: Boolean(shutdownRes.childStopUnverified),
                            unverifiedPid: shutdownRes.unverifiedChildInfo?.pid ?? null,
                            message,
                        },
                        { Connection: "close" },
                    );
                }
                await flushPromise;
                triggerWizardExitOnce(shutdownRes.exitCode, {
                    retainLock: shutdownRes.retainLock,
                });
                return;
            }

            if (req.method === "POST" && pathname === "/api/apply") {
                const body = await readJsonBody(req);
                // 读完请求体后再同步检查阶段、在途探测与确认凭据，提交立即占用执行权并作废其他确认。
                if (isUnavailableForMutation()) {
                    sendJson(
                        res,
                        503,
                        {
                            error: "安装向导已结束、正在取消或交接端口，无法开始新安装",
                            code: "WIZARD_UNAVAILABLE",
                        },
                        { Connection: "close" },
                    );
                    return;
                }
                if (applying || activeTaskPromise) {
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
                const reviewToken = String(body.reviewToken ?? "").trim();
                const reviewed = reviewToken ? reviewedSnapshots.get(reviewToken) : null;
                if (!reviewed || reviewed.statusGeneration !== statusGeneration) {
                    sendJson(res, 409, {
                        error: "请先在确认安装页核对目标配置与差异后再开始安装",
                        code: "REVIEW_REQUIRED",
                        mustRefreshPreview: true,
                    });
                    return;
                }

                // 同步占用执行权并作废其他未使用的确认凭据
                applying = true;
                currentPhase = "prepare";
                reviewedSnapshots.clear();

                let streamStarted = false;
                let keepAliveRetryable = false;
                const allCleanupWarnings = [];
                const pushWarnings = (list) => {
                    for (const w of sanitizeCleanupWarnings(list)) {
                        allCleanupWarnings.push(w);
                    }
                };
                const getCleanWarnings = () => sanitizeCleanupWarnings(allCleanupWarnings);
                const safeWriteEvent = (event) => {
                    if (!res.writableEnded && !res.destroyed) {
                        try {
                            res.write(`${JSON.stringify(event)}\n`);
                        } catch {}
                    }
                };

                const taskPromise = (async () => {
                    try {
                        const liveInfo = await adapter.resolveProject();
                        if (cancelRequested) {
                            if (!res.headersSent && !res.destroyed) {
                                sendJson(
                                    res,
                                    409,
                                    { ok: false, cancelled: true, code: "CANCELLED", error: "已取消安装" },
                                    { Connection: "close" },
                                );
                            }
                            return;
                        }
                        const liveEff = liveInfo.effective || buildEffectiveFallback(null);
                        const liveFileHash = liveEff.fileHash ?? "none";
                        const liveTargetIdentity = buildTargetIdentityFromInfo(liveInfo, liveEff);

                        if (liveTargetIdentity.idHash !== reviewed.targetIdentity.idHash) {
                            const sd = await performPreWriteShutdown({
                                reason: "TARGET_IDENTITY_CHANGED",
                                exitCode: 1,
                                fromActiveTask: true,
                            });
                            const flushPromise = waitResponseFlushOrClose(res, responseFlushTimeoutMs);
                            if (!res.headersSent && !res.destroyed) {
                                sendJson(
                                    res,
                                    409,
                                    {
                                        error: "目标项目、集群上下文、命名空间或环境变量锁定项已变化，已中止向导；请重启安装向导后再操作",
                                        code: "TARGET_IDENTITY_CHANGED",
                                        mustRestartWizard: true,
                                        restored: Boolean(sd.restoreResult?.restored),
                                        restoreError: sd.restoreResult?.error || "",
                                        childStopUnverified: Boolean(sd.childStopUnverified),
                                    },
                                    { Connection: "close" },
                                );
                            }
                            await flushPromise;
                            lastTaskExitCode = sd.exitCode;
                            triggerWizardExitOnce(sd.exitCode, { retainLock: sd.retainLock });
                            return;
                        }

                        if (liveEff.ignoreDeployEnv) {
                            keepAliveRetryable = true;
                            sendJson(res, 400, {
                                error: "已设置 IGNORE_DEPLOY_ENV=1，向导不会覆盖已有部署文件；请改用独立 DEPLOY_ENV_FILE 路径或取消 IGNORE_DEPLOY_ENV 后重开",
                                code: "IGNORE_DEPLOY_ENV",
                            });
                            return;
                        }

                        if (liveFileHash !== reviewed.fileHash) {
                            cachedStatus = null;
                            const sd = await performPreWriteShutdown({
                                reason: "DEPLOY_FILE_CHANGED",
                                exitCode: 1,
                                fromActiveTask: true,
                            });
                            const flushPromise = waitResponseFlushOrClose(res, responseFlushTimeoutMs);
                            if (!res.headersSent && !res.destroyed) {
                                sendJson(
                                    res,
                                    409,
                                    {
                                        error: "部署配置文件发生外部变更，已中止本次向导；请重启安装向导重新核对",
                                        code: "DEPLOY_FILE_CHANGED",
                                        mustRestartWizard: true,
                                        restored: Boolean(sd.restoreResult?.restored),
                                        restoreError: sd.restoreResult?.error || "",
                                        childStopUnverified: Boolean(sd.childStopUnverified),
                                    },
                                    { Connection: "close" },
                                );
                            }
                            await flushPromise;
                            lastTaskExitCode = sd.exitCode;
                            triggerWizardExitOnce(sd.exitCode, { retainLock: sd.retainLock });
                            return;
                        }

                        let target;
                        try {
                            target = validateSetupInput(body, {
                                lockedEnv: liveEff.lockedEnv,
                                fixedWebPort: Number(liveEff.values.WEB_CLIENT_PORT) || boundPort,
                                defaultSkipBuild: liveEff.values.SKIP_BUILD === "1",
                            });
                        } catch (valErr) {
                            keepAliveRetryable = true;
                            sendJson(res, 400, {
                                error: sanitizeDiagnosticText(
                                    valErr instanceof Error ? valErr.message : String(valErr),
                                ),
                                field: valErr?.field,
                            });
                            return;
                        }
                        const skipBuild = target.skipBuild;
                        const runLocalPullSelfTest =
                            target.deployMode === "local" && Boolean(body.runLocalPullSelfTest);

                        const submittedInputDigest = computeSubmittedInputDigest({
                            target,
                            skipBuild,
                            runLocalPullSelfTest,
                        });
                        if (submittedInputDigest !== reviewed.inputDigest) {
                            keepAliveRetryable = true;
                            sendJson(res, 409, {
                                error: "提交参数与确认页核对的内容不一致，请返回确认页重新核对后再安装",
                                code: "CONFIG_CHANGED_REPREVIEW",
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
                        if (cancelRequested) {
                            if (!res.headersSent && !res.destroyed) {
                                sendJson(
                                    res,
                                    409,
                                    { ok: false, cancelled: true, code: "CANCELLED", error: "已取消安装" },
                                    { Connection: "close" },
                                );
                            }
                            return;
                        }
                        if (prePortConflicts.allConflicts.length > 0) {
                            keepAliveRetryable = true;
                            const first = prePortConflicts.allConflicts[0];
                            sendJson(res, 409, {
                                error: `${first.error}，请修改为空闲端口后重试`,
                                code: "PORT_CONFLICT",
                                field: first.field,
                                mustRefreshPreview: true,
                            });
                            return;
                        }

                        // 开启 NDJSON 流（Connection: close），浏览器断开仅停止写入本连接，绝不中断已提交部署任务。
                        streamStarted = true;
                        if (!res.headersSent && !res.destroyed) {
                            res.writeHead(200, {
                                "Content-Type": "application/x-ndjson; charset=utf-8",
                                "Cache-Control": "no-store",
                                "X-Content-Type-Options": "nosniff",
                                Connection: "close",
                            });
                        }
                        const emit = (event) => {
                            const enriched =
                                event && event.type === "phase" && event.canCancel === undefined
                                    ? { ...event, canCancel: getCanCancel() }
                                    : event;
                            safeWriteEvent(enriched);
                            if (enriched?.type === "phase" && enriched.message) {
                                onTerminalLog(`[${enriched.phase}:${enriched.status}] ${enriched.message}`);
                            }
                        };

                        const writeBudget = computeWriteHandshakeBudget({
                            deployMode: target.deployMode,
                            needsSwitchback:
                                target.deployMode === "local" &&
                                Boolean(cachedStatus?.existing?.deployMode) &&
                                cachedStatus.existing.deployMode !== "local",
                            overrideTotalMs: options.writeHandshakeBudgetMs,
                            overrideMinReserveMs: options.minWriteReserveMs,
                        });

                        let livePortDiff = reviewed.portDiff || [];
                        let sawWriteHandshake = false;
                        let sawHandoffHandshake = false;
                        let preWriteRejection = null;
                        const writeStepTracker = { completed: [], pending: [] };

                        try {
                            emit({
                                type: "phase",
                                phase: "prepare",
                                status: "running",
                                canCancel: getCanCancel(),
                                message: skipBuild
                                    ? "正在渲染并校验 K8s 清单（已跳过镜像构建）…"
                                    : "正在构建镜像并准备 K8s 清单（此阶段尚未修改持久化配置）…",
                            });
                            emit({
                                type: "log",
                                line: `开始执行部署准备（项目=${liveInfo.project}，模式=${target.deployMode}，SKIP_BUILD=${skipBuild ? "1" : "0"}）…`,
                            });

                            if (cancelRequested) {
                                throw Object.assign(new Error("已取消安装"), { isCancelled: true });
                            }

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
                                writeHandshakeTimeoutSec: writeBudget.childTimeoutSec,
                            });
                            activeChild = child;

                            const signalIn = child.stdio?.[3];
                            const signalOut = child.stdio?.[4];
                            if (!signalIn || !signalOut) {
                                const termRes = await terminateChildProcess(child, childTermOpts);
                                if (!termRes.stopped) {
                                    childStopUnverified = true;
                                    unverifiedChildInfo = termRes;
                                } else {
                                    activeChild = null;
                                }
                                throw new Error("启动脚本缺少父子协调管道（fd 3 / fd 4）");
                            }

                            let childExited = false;
                            let pipeBroken = false;
                            const markChildDead = () => {
                                childExited = true;
                            };
                            const markPipeBroken = () => {
                                pipeBroken = true;
                            };
                            child.once("exit", markChildDead);
                            child.once("close", markChildDead);
                            child.once("error", markChildDead);
                            signalIn.on("error", markPipeBroken);
                            signalIn.once("close", markPipeBroken);
                            signalIn.once("end", markPipeBroken);
                            signalOut.on("error", markPipeBroken);
                            signalOut.once("close", markPipeBroken);

                            const isChildPipeHealthy = () =>
                                !childExited &&
                                !pipeBroken &&
                                child.exitCode === null &&
                                child.signalCode === null &&
                                !signalOut.destroyed &&
                                !signalOut.writableEnded;

                            const sendChildSignal = (line) => {
                                try {
                                    if (!signalOut.destroyed && !signalOut.writableEnded) {
                                        signalOut.write(`${line}\n`);
                                    }
                                } catch {
                                    pipeBroken = true;
                                }
                            };

                            const performFinalReverifyAndWrite = async () => {
                                const writePhaseDeadline = Date.now() + writeBudget.totalMs;
                                const remainingBudgetMs = () => writePhaseDeadline - Date.now();
                                const checkPreWriteAbort = (stepName) => {
                                    if (cancelRequested || fatalShutdownRequested) {
                                        sendChildSignal("ABORT");
                                        return true;
                                    }
                                    if (!isChildPipeHealthy()) {
                                        preWriteRejection = {
                                            code: "CHILD_EXITED_BEFORE_WRITE",
                                            error: `${stepName} 前检测到启动脚本已退出或协调管道断开，已中止写入`,
                                        };
                                        return true;
                                    }
                                    if (remainingBudgetMs() <= 0) {
                                        preWriteRejection = {
                                            code: "WRITE_BUDGET_EXHAUSTED",
                                            error: `${stepName} 前写入握手时间预算已耗尽，已中止写入`,
                                        };
                                        sendChildSignal("ABORT");
                                        return true;
                                    }
                                    return false;
                                };

                                if (checkPreWriteAbort("写入前复核")) return;
                                currentPhase = "write";
                                emit({
                                    type: "phase",
                                    phase: "prepare",
                                    status: "done",
                                    canCancel: getCanCancel(),
                                    message: "镜像与清单准备完成",
                                });
                                emit({
                                    type: "phase",
                                    phase: "write",
                                    status: "running",
                                    canCancel: getCanCancel(),
                                    message: "正在执行写入前最终复核（目标身份、旧库与外部服务）…",
                                });

                                let reInfo;
                                try {
                                    reInfo = await withDeadline(
                                        adapter.resolveProject(),
                                        Math.min(30_000, remainingBudgetMs()),
                                        "复核集群目标",
                                    );
                                } catch (err) {
                                    if (err?.code === "WRITE_BUDGET_EXHAUSTED") {
                                        preWriteRejection = { code: "WRITE_BUDGET_EXHAUSTED", error: err.message };
                                        sendChildSignal("ABORT");
                                        return;
                                    }
                                    throw err;
                                }
                                if (checkPreWriteAbort("核对目标身份")) return;

                                const reEff = reInfo.effective || buildEffectiveFallback(null);
                                const reFileHash = reEff.fileHash ?? "none";
                                const reTargetIdentity = buildTargetIdentityFromInfo(reInfo, reEff);
                                if (reTargetIdentity.idHash !== reviewed.targetIdentity.idHash) {
                                    preWriteRejection = {
                                        code: "TARGET_IDENTITY_CHANGED",
                                        fatal: true,
                                        mustRestartWizard: true,
                                        error: "目标项目、集群上下文、命名空间或环境变量锁定项已变化，已中止写入并退出向导；请重启安装向导",
                                    };
                                    sendChildSignal("ABORT");
                                    return;
                                }
                                if (reFileHash !== reviewed.fileHash) {
                                    cachedStatus = null;
                                    preWriteRejection = {
                                        code: "DEPLOY_FILE_CHANGED",
                                        fatal: true,
                                        mustRestartWizard: true,
                                        error: "部署配置文件在准备阶段发生外部变更，已中止写入并退出向导；请重启安装向导重新核对",
                                    };
                                    sendChildSignal("ABORT");
                                    return;
                                }

                                const rePorts = await withDeadline(
                                    inspectHostPortConflicts({
                                        webPort: target.webClientPort,
                                        gatewayPort: target.gatewayPort,
                                        giteaPort: target.giteaRegistryEntryPort,
                                        lockedEnv: reEff.lockedEnv || {},
                                        localEntry: maintenance.active
                                            ? null
                                            : resolveEffectiveLocalEntryForExisting(reInfo),
                                        ownListeningPort: boundPort || target.webClientPort,
                                        probePort,
                                    }),
                                    Math.min(15_000, remainingBudgetMs()),
                                    "复核本机端口",
                                ).catch((err) => {
                                    if (err?.code === "WRITE_BUDGET_EXHAUSTED") {
                                        preWriteRejection = { code: "WRITE_BUDGET_EXHAUSTED", error: err.message };
                                        sendChildSignal("ABORT");
                                        return null;
                                    }
                                    throw err;
                                });
                                if (!rePorts || checkPreWriteAbort("复核端口冲突")) return;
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
                                const existing = await withDeadline(
                                    adapter.inspectExisting({
                                        ...reInfo,
                                        localEntry: reLocalEntry,
                                    }),
                                    Math.min(90_000, remainingBudgetMs()),
                                    "复核集群现状",
                                ).catch((err) => {
                                    if (err?.code === "WRITE_BUDGET_EXHAUSTED") {
                                        preWriteRejection = { code: "WRITE_BUDGET_EXHAUSTED", error: err.message };
                                        sendChildSignal("ABORT");
                                        return null;
                                    }
                                    throw err;
                                });
                                if (!existing) return;
                                pushWarnings(existing.cleanupWarnings);
                                if (checkPreWriteAbort("外部服务复核")) return;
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
                                let giteaProbe = null;
                                if (target.deployMode === "external-local") {
                                    // 先判断确定性现场/应用阻断，避免在明确阻断时做无用目标探测
                                    const earlyGuard = evaluateRerunGuard({
                                        existing,
                                        target,
                                        coreNs: reInfo.coreNs,
                                        project: reInfo.project,
                                        mongoProbe: null,
                                        giteaProbe: null,
                                        confirmManualMigration: false,
                                    });
                                    if (
                                        !earlyGuard.allowed &&
                                        [
                                            "CLUSTER_INSPECT_FAILED",
                                            "MIXED_CLUSTER_STATE",
                                            "DB_STATE_CONTRADICTION",
                                            "GITEA_IDENTITY_LOCKED",
                                            "BUILTIN_SWITCHOUT_PVC_NOT_READY",
                                            "BUILTIN_SWITCHOUT_MOUNT_MISMATCH",
                                        ].includes(earlyGuard.code)
                                    ) {
                                        preWriteRejection = {
                                            code: earlyGuard.code,
                                            error: earlyGuard.error,
                                            diff: earlyGuard.diff,
                                            portDiff: computePortDiff(existing, target),
                                            mustRefreshPreview: true,
                                        };
                                        sendChildSignal("ABORT");
                                        return;
                                    }
                                    mongoProbe = await withDeadline(
                                        adapter.probeMongo({
                                            project: reInfo.project,
                                            coreNs: reInfo.coreNs,
                                            coreNsExists: reInfo.coreNsExists !== false,
                                            mongo: target.mongo,
                                            mode: "full",
                                        }),
                                        Math.min(90_000, remainingBudgetMs()),
                                        "外部 MongoDB 复核",
                                    ).catch((err) => {
                                        if (err?.code === "WRITE_BUDGET_EXHAUSTED") {
                                            preWriteRejection = { code: "WRITE_BUDGET_EXHAUSTED", error: err.message };
                                            sendChildSignal("ABORT");
                                            return null;
                                        }
                                        throw err;
                                    });
                                    if (!mongoProbe) return;
                                    pushWarnings(mongoProbe.cleanupWarnings);
                                    if (checkPreWriteAbort("外部 MongoDB 结果核对")) return;
                                    if (!mongoProbe.ok) {
                                        preWriteRejection = {
                                            code: "MONGO_PROBE_FAILED",
                                            error: `外部 MongoDB 写入前复核失败：${sanitizeDiagnosticText(mongoProbe.error)}`,
                                        };
                                        sendChildSignal("ABORT");
                                        return;
                                    }
                                    giteaProbe = await withDeadline(
                                        giteaTester(target.gitea),
                                        Math.min(30_000, remainingBudgetMs()),
                                        "外部 Gitea 复核",
                                    ).catch((err) => {
                                        if (err?.code === "WRITE_BUDGET_EXHAUSTED") {
                                            preWriteRejection = { code: "WRITE_BUDGET_EXHAUSTED", error: err.message };
                                            sendChildSignal("ABORT");
                                            return null;
                                        }
                                        throw err;
                                    });
                                    if (!giteaProbe || checkPreWriteAbort("外部 Gitea 结果核对")) return;
                                    if (!giteaProbe.ok) {
                                        preWriteRejection = {
                                            code: "GITEA_PROBE_FAILED",
                                            error: `外部 Gitea 写入前复核失败：${sanitizeDiagnosticText(giteaProbe.message)}`,
                                        };
                                        sendChildSignal("ABORT");
                                        return;
                                    }
                                } else if (
                                    existing.hasAnyConfig &&
                                    existing.deployMode === "external-local"
                                ) {
                                    const sb =
                                        existing.builtinSwitchback ||
                                        evaluateBuiltinSwitchbackReadiness({
                                            existing,
                                            project: reInfo.project,
                                            coreNs: reInfo.coreNs,
                                        });
                                    if (sb.mode === "restore_ready") {
                                        mongoProbe = await withDeadline(
                                            probeBuiltinMongoLive(reInfo, existing),
                                            Math.min(90_000, remainingBudgetMs()),
                                            "内置 MongoDB 切回复核",
                                        ).catch((err) => {
                                            if (err?.code === "WRITE_BUDGET_EXHAUSTED") {
                                                preWriteRejection = { code: "WRITE_BUDGET_EXHAUSTED", error: err.message };
                                                sendChildSignal("ABORT");
                                                return null;
                                            }
                                            throw err;
                                        });
                                        if (!mongoProbe) return;
                                        if (mongoProbe.cleanupWarnings) {
                                            pushWarnings(mongoProbe.cleanupWarnings);
                                        }
                                        if (checkPreWriteAbort("内置 MongoDB 切回结果核对")) return;
                                        if (!mongoProbe.ok) {
                                            preWriteRejection = {
                                                code: "BUILTIN_MONGO_VERIFY_FAILED",
                                                error: `内置 MongoDB 写入前复核失败：${sanitizeDiagnosticText(mongoProbe.error)}`,
                                            };
                                            sendChildSignal("ABORT");
                                            return;
                                        }
                                        giteaProbe = await withDeadline(
                                            probeBuiltinGiteaLive(reInfo, existing),
                                            Math.min(30_000, remainingBudgetMs()),
                                            "内置 Gitea 切回复核",
                                        ).catch((err) => {
                                            if (err?.code === "WRITE_BUDGET_EXHAUSTED") {
                                                preWriteRejection = { code: "WRITE_BUDGET_EXHAUSTED", error: err.message };
                                                sendChildSignal("ABORT");
                                                return null;
                                            }
                                            throw err;
                                        });
                                        if (!giteaProbe || checkPreWriteAbort("内置 Gitea 切回结果核对")) return;
                                        if (!giteaProbe.ok) {
                                            preWriteRejection = {
                                                code: "BUILTIN_GITEA_VERIFY_FAILED",
                                                error: `内置 Gitea 写入前复核失败：${sanitizeDiagnosticText(giteaProbe.message)}`,
                                            };
                                            sendChildSignal("ABORT");
                                            return;
                                        }
                                    }
                                }

                                const liveBaseGuard = evaluateRerunGuard({
                                    existing,
                                    target,
                                    coreNs: reInfo.coreNs,
                                    project: reInfo.project,
                                    mongoProbe,
                                    giteaProbe,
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
                                    project: reInfo.project,
                                    mongoProbe,
                                    giteaProbe,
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

                                // ---- 集中同步写入决定（以下判断到锁定写入之间不插入任何 await）----
                                if (cancelRequested || fatalShutdownRequested) {
                                    sendChildSignal("ABORT");
                                    return;
                                }
                                if (!isChildPipeHealthy()) {
                                    preWriteRejection = {
                                        code: "CHILD_EXITED_BEFORE_WRITE",
                                        error: "启动脚本在写入决定前已退出或协调管道已断开，已中止正式写入",
                                    };
                                    return;
                                }
                                if (remainingBudgetMs() < writeBudget.minWriteReserveMs) {
                                    preWriteRejection = {
                                        code: "WRITE_BUDGET_EXHAUSTED",
                                        error: `写入握手剩余时间不足（剩余 ${Math.max(0, Math.round(remainingBudgetMs() / 1000))} 秒），已中止正式写入；请检查集群或外部服务延迟后重试`,
                                    };
                                    sendChildSignal("ABORT");
                                    return;
                                }
                                // 同步进入不可取消写入阶段（自此不再接受取消，不再自动恢复旧入口）
                                persistentWriteStarted = true;
                                currentPhase = "write";
                                // ---- 同步写入决定结束 ----

                                emit({
                                    type: "phase",
                                    phase: "write",
                                    status: "running",
                                    canCancel: false,
                                    message: "复核通过，已开始正式写入 Secret 与部署配置（此阶段不可取消）…",
                                });
                                const checkCanContinueWrite = (nextStepLabel) => {
                                    if (!isChildPipeHealthy()) {
                                        throw new Error(
                                            `在执行「${nextStepLabel}」前检测到启动脚本退出或协调管道断开，已停止后续写入步骤`,
                                        );
                                    }
                                    if (remainingBudgetMs() <= 0) {
                                        throw new Error(
                                            `在执行「${nextStepLabel}」前写入握手时间预算已耗尽，已停止后续写入步骤`,
                                        );
                                    }
                                };
                                const writeReceipt = await writePersistentConfig({
                                    liveInfo: reInfo,
                                    expectedFileHash: reviewed.fileHash,
                                    existing,
                                    target,
                                    mongoProbe,
                                    emit,
                                    pushWarnings,
                                    checkCanContinueWrite,
                                    stepTracker: writeStepTracker,
                                });
                                if (!isChildPipeHealthy()) {
                                    throw Object.assign(
                                        new Error("全部配置写入完成后检测到启动脚本已退出或协调管道断开，无法继续推进部署"),
                                        {
                                            completedSteps: [...writeStepTracker.completed],
                                            pendingSteps: ["向启动脚本发送 PROCEED_WRITE 并应用集群清单"],
                                        },
                                    );
                                }
                                emit({
                                    type: "phase",
                                    phase: "write",
                                    status: "done",
                                    canCancel: false,
                                    message: "配置与凭据写入完成",
                                });
                                currentPhase = "deploy";
                                emit({
                                    type: "phase",
                                    phase: "deploy",
                                    status: "running",
                                    canCancel: false,
                                    message: "正在应用核心清单并等待集群服务就绪…",
                                });
                                sendChildSignal(`PROCEED_WRITE ${JSON.stringify(writeReceipt)}`);
                            };

                            const performPortHandoff = async () => {
                                emit({
                                    type: "phase",
                                    phase: "deploy",
                                    status: "done",
                                    canCancel: false,
                                    message: "核心服务已就绪",
                                });
                                currentPhase = "handoff";
                                emit({
                                    type: "phase",
                                    phase: "handoff",
                                    status: "running",
                                    canCancel: false,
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
                                    abortActiveChildWait = null;
                                    reject(err);
                                };
                                abortActiveChildWait = failOnce;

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
                                        signalChain = signalChain
                                            .then(async () => {
                                                if (sig === "READY_FOR_WRITE") {
                                                    if (sawWriteHandshake) {
                                                        sendChildSignal("ABORT");
                                                        throw new Error("收到重复的 READY_FOR_WRITE 阶段信号");
                                                    }
                                                    sawWriteHandshake = true;
                                                    await performFinalReverifyAndWrite();
                                                } else if (sig === "READY_FOR_HANDOFF") {
                                                    if (
                                                        !sawWriteHandshake ||
                                                        !persistentWriteStarted ||
                                                        sawHandoffHandshake
                                                    ) {
                                                        sendChildSignal("ABORT");
                                                        throw new Error("收到非预期的 READY_FOR_HANDOFF 阶段信号");
                                                    }
                                                    sawHandoffHandshake = true;
                                                    await performPortHandoff();
                                                } else {
                                                    sendChildSignal("ABORT");
                                                    throw new Error(`收到未知阶段信号：${sig}`);
                                                }
                                            })
                                            .catch(async (err) => {
                                                const termRes = await terminateChildProcess(child, childTermOpts);
                                                if (!termRes.stopped) {
                                                    childStopUnverified = true;
                                                    unverifiedChildInfo = termRes;
                                                }
                                                failOnce(err);
                                            });
                                    }
                                });

                                child.on("error", (err) => failOnce(err));
                                child.on("close", (code, sig) => {
                                    signalChain.finally(() => {
                                        if (settled) return;
                                        settled = true;
                                        abortActiveChildWait = null;
                                        if (cancelRequested && !persistentWriteStarted) {
                                            reject(Object.assign(new Error("已取消安装"), { isCancelled: true }));
                                        } else if (preWriteRejection) {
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
                                canCancel: false,
                                message: "正式入口已启动并接管端口",
                            });

                            // 阶段 5：正式入口与网页就绪验证 + 可选诊断
                            currentPhase = "verify";
                            emit({
                                type: "phase",
                                phase: "verify",
                                status: "running",
                                canCancel: false,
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
                                canCancel: false,
                                message: webReady
                                    ? "正式网页与认证状态验证通过"
                                    : `正式网页就绪验证未通过：${formalCheck.error || "请排查集群状态"}`,
                            });

                            cachedStatus = null;
                            currentPhase = webReady ? "done" : "failed";
                            const finalSummary = {
                                type: "done",
                                ok: webReady,
                                webReady,
                                autoRedirect,
                                phase: webReady ? "done" : "verify",
                                wrotePersistent: true,
                                handedOff: true,
                                completedSteps: [...writeStepTracker.completed],
                                pendingSteps: webReady ? [] : ["正式网页就绪验证"],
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

                            // 终端先输出脱敏结果，再向仍连接的页面发送最终事件并有限等待，绝不依赖 HTTP finish 回调释放锁。
                            onDeployComplete(finalSummary);
                            emit(finalSummary);
                            const flushPromise = waitResponseFlushOrClose(res, responseFlushTimeoutMs);
                            if (!res.writableEnded && !res.destroyed) {
                                res.end();
                            }
                            await flushPromise;
                            lastTaskExitCode = webReady ? 0 : 1;
                            triggerWizardExitOnce(lastTaskExitCode, { retainLock: false });
                        } catch (err) {
                            cachedStatus = null;
                            if (activeChild && !childStopUnverified) {
                                const termRes = await terminateChildProcess(activeChild, childTermOpts);
                                if (!termRes.stopped) {
                                    childStopUnverified = true;
                                    unverifiedChildInfo = termRes;
                                } else {
                                    activeChild = null;
                                }
                            } else if (!childStopUnverified) {
                                activeChild = null;
                            }

                            // 若由外部取消或信号在写前中止，由共享的 performPreWriteShutdown 负责恢复与退出
                            if (cancelRequested && !persistentWriteStarted && !fatalShutdownRequested) {
                                emit({
                                    type: "done",
                                    ok: false,
                                    cancelled: true,
                                    wrotePersistent: false,
                                    handedOff: false,
                                    error: "已取消安装",
                                    cleanupWarnings: getCleanWarnings(),
                                });
                                if (!res.writableEnded && !res.destroyed) res.end();
                                return;
                            }

                            const rej = err?.preWriteRejection;
                            const completedSteps = Array.isArray(err?.completedSteps)
                                ? err.completedSteps
                                : [...writeStepTracker.completed];
                            const pendingSteps = Array.isArray(err?.pendingSteps)
                                ? err.pendingSteps
                                : [...writeStepTracker.pending];
                            const errorMsg = sanitizeDiagnosticText(
                                childStopUnverified
                                    ? `${unverifiedChildInfo?.error || "子进程未确认停止"}；原始错误：${rej?.error || (err instanceof Error ? err.message : String(err))}`
                                    : rej?.error || (err instanceof Error ? err.message : String(err)),
                            );

                            emit({
                                type: "phase",
                                phase: currentPhase === "cancelling" ? "write" : currentPhase,
                                status: "error",
                                canCancel: false,
                                message: `阶段 ${currentPhase} 未通过`,
                            });

                            // 规则 9（最高优先级）：仍无法确认子进程停止 → 禁止重试和自动恢复、保留互斥锁、非零退出
                            if (childStopUnverified) {
                                stopListeningImmediate();
                                const failSummary = {
                                    type: "done",
                                    ok: false,
                                    webReady: false,
                                    autoRedirect: false,
                                    phase: currentPhase,
                                    code: "CHILD_STOP_UNVERIFIED",
                                    wrotePersistent: persistentWriteStarted,
                                    handedOff,
                                    childStopUnverified: true,
                                    unverifiedPid: unverifiedChildInfo?.pid ?? null,
                                    completedSteps,
                                    pendingSteps,
                                    error: errorMsg,
                                    cleanupWarnings: getCleanWarnings(),
                                };
                                onDeployComplete(failSummary);
                                emit(failSummary);
                                const flushPromise = waitResponseFlushOrClose(res, responseFlushTimeoutMs);
                                if (!res.writableEnded && !res.destroyed) res.end();
                                await flushPromise;
                                lastTaskExitCode = 1;
                                triggerWizardExitOnce(1, { retainLock: true });
                                return;
                            }

                            // 规则 2：写前目标失效或配置文件被外部改动 → 停止推进、按条件恢复原入口、非零退出并释放锁
                            if (!persistentWriteStarted && rej?.fatal) {
                                const sd = await performPreWriteShutdown({
                                    reason: rej.code || "FATAL_DRIFT",
                                    exitCode: 1,
                                    fromActiveTask: true,
                                });
                                const failSummary = {
                                    type: "done",
                                    ok: false,
                                    webReady: false,
                                    autoRedirect: false,
                                    phase: currentPhase,
                                    code: rej.code || "",
                                    wrotePersistent: false,
                                    handedOff: false,
                                    mustRestartWizard: true,
                                    restored: Boolean(sd.restoreResult?.restored),
                                    restoreError: sd.restoreResult?.error || "",
                                    childStopUnverified: Boolean(sd.childStopUnverified),
                                    error: errorMsg,
                                    cleanupWarnings: getCleanWarnings(),
                                };
                                onDeployComplete(failSummary);
                                emit(failSummary);
                                const flushPromise = waitResponseFlushOrClose(res, responseFlushTimeoutMs);
                                if (!res.writableEnded && !res.destroyed) res.end();
                                await flushPromise;
                                lastTaskExitCode = sd.exitCode;
                                triggerWizardExitOnce(sd.exitCode, { retainLock: sd.retainLock });
                                return;
                            }

                            // 规则 6：写入后失败 → 绝不重试、绝不自动恢复，报告已完成与未完成阶段，非零退出并释放锁
                            if (persistentWriteStarted) {
                                stopListeningImmediate();
                                const failSummary = {
                                    type: "done",
                                    ok: false,
                                    webReady: false,
                                    autoRedirect: false,
                                    phase: currentPhase,
                                    code: rej?.code || "",
                                    wrotePersistent: true,
                                    handedOff,
                                    completedSteps,
                                    pendingSteps,
                                    portDiff: rej?.portDiff || livePortDiff,
                                    error: errorMsg,
                                    cleanupWarnings: getCleanWarnings(),
                                };
                                onDeployComplete(failSummary);
                                emit(failSummary);
                                const flushPromise = waitResponseFlushOrClose(res, responseFlushTimeoutMs);
                                if (!res.writableEnded && !res.destroyed) res.end();
                                await flushPromise;
                                lastTaskExitCode = 1;
                                triggerWizardExitOnce(1, { retainLock: false });
                                return;
                            }

                            // 规则 3：写前可修复失败且子进程已确认停止、原目标仍有效 → 回到可编辑步骤，保持维护与锁
                            keepAliveRetryable = true;
                            const failSummary = {
                                type: "done",
                                ok: false,
                                webReady: false,
                                autoRedirect: false,
                                retryable: true,
                                phase: currentPhase,
                                code: rej?.code || "",
                                wrotePersistent: false,
                                handedOff: false,
                                buildMayHaveArtifacts: !skipBuild,
                                mustRefreshPreview: Boolean(rej?.mustRefreshPreview),
                                mustRestartWizard: false,
                                needsConfirmation: Boolean(rej?.needsConfirmation),
                                diff: rej?.diff || [],
                                portDiff: rej?.portDiff || livePortDiff,
                                error: errorMsg,
                                cleanupWarnings: getCleanWarnings(),
                            };
                            onDeployComplete(failSummary);
                            emit(failSummary);
                            if (!res.writableEnded && !res.destroyed) res.end();
                        }
                    } catch (err) {
                        if (!streamStarted && !res.headersSent && !res.destroyed) {
                            keepAliveRetryable = !persistentWriteStarted && !fatalShutdownRequested && !childStopUnverified;
                            sendJson(res, 400, {
                                error: sanitizeDiagnosticText(
                                    err instanceof Error ? err.message : String(err),
                                ),
                                field: err?.field,
                                cleanupWarnings: getCleanWarnings(),
                            });
                        } else if (!res.writableEnded && !res.destroyed) {
                            res.end();
                        }
                    } finally {
                        activeTaskPromise = null;
                        applying = false;
                        if (keepAliveRetryable && !cancelRequested && !fatalShutdownRequested && !persistentWriteStarted) {
                            currentPhase = "idle";
                        }
                    }
                })();

                activeTaskPromise = taskPromise;
                await taskPromise;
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

    const handleProcessSignal = async (sig = "SIGTERM") => {
        if (persistentWriteStarted || handedOff) {
            // 规则 5：已进入正式写入后收到终端信号，不打断独立进程组的启动脚本，也不自动恢复旧入口，等待在途任务安全结束。
            if (activeTaskPromise) {
                await Promise.allSettled([activeTaskPromise]);
            }
            return {
                persistentWriteStarted: true,
                handedOff,
                currentPhase,
                applying,
                childStopUnverified,
                unverifiedChildInfo,
                retainLock: childStopUnverified,
                exitCode: lastTaskExitCode ?? 1,
            };
        }
        const sd = await performPreWriteShutdown({
            reason: `SIGNAL_${sig}`,
            exitCode: 0,
            fromActiveTask: false,
        });
        if (sd.blockedByWrite) {
            if (activeTaskPromise) {
                await Promise.allSettled([activeTaskPromise]);
            }
            return {
                persistentWriteStarted: true,
                handedOff,
                currentPhase,
                applying,
                childStopUnverified,
                unverifiedChildInfo,
                retainLock: childStopUnverified,
                exitCode: lastTaskExitCode ?? 1,
            };
        }
        return {
            persistentWriteStarted: false,
            handedOff: false,
            currentPhase,
            applying: false,
            restored: Boolean(sd.restoreResult?.restored),
            restoreError: sd.restoreResult?.error || "",
            childStopUnverified: Boolean(sd.childStopUnverified),
            unverifiedChildInfo: sd.unverifiedChildInfo || null,
            retainLock: Boolean(sd.retainLock),
            exitCode: sd.exitCode,
        };
    };

    const abortForSignal = async (sig = "SIGTERM") => handleProcessSignal(sig);

    const getState = () => ({
        applying,
        persistentWriteStarted,
        handedOff,
        cancelled,
        cancelRequested,
        childStopUnverified,
        canCancel: getCanCancel(),
        currentPhase,
    });

    return {
        server,
        token,
        waitActiveProbes,
        handleProcessSignal,
        abortForSignal,
        getState,
    };
}

async function promptInteractiveConfirm(question, stdin, stdout, onRegisterAbort = null) {
    if (!stdin.isTTY) {
        return { confirmed: false, nonInteractive: true, abortedBySignal: false };
    }
    const rl = readline.createInterface({ input: stdin, output: stdout });
    let aborted = false;
    try {
        const answer = await new Promise((resolve) => {
            let settled = false;
            const done = (val) => {
                if (settled) return;
                settled = true;
                resolve(val);
            };
            if (typeof onRegisterAbort === "function") {
                onRegisterAbort(() => {
                    aborted = true;
                    try {
                        rl.close();
                    } catch {}
                    done("");
                });
            }
            rl.question(question, (ans) => done(ans));
            rl.once("close", () => done(""));
        });
        const norm = String(answer ?? "").trim().toLowerCase();
        return {
            confirmed: !aborted && (norm === "y" || norm === "yes"),
            nonInteractive: false,
            abortedBySignal: aborted,
        };
    } finally {
        if (typeof onRegisterAbort === "function") onRegisterAbort(null);
        try {
            rl.close();
        } catch {}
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
    const signalTarget = options.signalTarget ?? process;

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

    // 0. 锁获取前接管信号，覆盖锁获取、预检、维护确认、缩容、等待端口、监听和运行全周期
    let lockInfo = null;
    let lockReleased = false;
    let retainLock = false;
    let exitPromise = null;
    let signalReceived = null;
    let signalPromise = null;
    let inFlightAcquire = null;
    let inFlightPause = null;
    let abortConfirmPrompt = null;
    let wizard = null;
    let restorePromise = null;

    const maintenance = {
        active: false,
        pausedByThisRun: false,
        receiptVerified: false,
        receiptLost: false,
        clusterUid: "",
        originalUid: "",
        originalProjectLabel: "",
        originalReplicas: 0,
        originalSpecFingerprint: "",
        pausedGeneration: null,
        pausedResourceVersion: "",
        originalWebPort: null,
        originalGatewayPort: null,
        originalGiteaPort: null,
        manualRestoreCmd: "",
    };

    const safeReleaseLock = async () => {
        if (retainLock) {
            if (lockInfo?.lockPath) {
                writeErr(
                    `警告：存在未确认停止的子进程，已保留项目互斥锁（${lockInfo.lockPath}），未自动释放。请先人工核查进程并确认停止后再手动清理。`,
                );
            }
            return { ok: true, retained: true };
        }
        if (lockReleased || !lockInfo) return { ok: true };
        lockReleased = true;
        const res = await releaseLock(lockInfo, env);
        if (res && res.ok === false) {
            writeErr(
                `警告：释放项目互斥锁失败（${lockInfo.lockPath}）：${sanitizeDiagnosticText(res.error || "未知错误")}。请核查目录权限后手动清理该锁目录。`,
            );
            return { ok: false, error: res.error || "释放锁失败" };
        }
        return { ok: true };
    };

    let cleanupSignalsFn = () => {};
    const finishAndExit = (code, opts = {}) => {
        if (opts.retainLock) retainLock = true;
        if (exitPromise) return exitPromise;
        exitPromise = (async () => {
            cleanupSignalsFn();
            const lockRes = await safeReleaseLock();
            const finalCode =
                opts.retainLock || retainLock || (lockRes && lockRes.ok === false)
                    ? code === 0
                        ? 1
                        : code
                    : code;
            exitFn(finalCode);
            return { exitCode: finalCode, retainLock };
        })();
        return exitPromise;
    };

    const restoreLocalEntrySafely = () => {
        if (restorePromise) return restorePromise;
        restorePromise = (async () => {
            if (maintenance.receiptLost) {
                const msg =
                    "暂停原入口时未收到可核实回执，单凭副本为零不能证明由本次暂停，已禁止自动恢复。";
                writeErr(msg);
                if (maintenance.manualRestoreCmd) {
                    writeErr(`请人工核查后决定是否执行：${maintenance.manualRestoreCmd}`);
                }
                return { restored: false, reason: "RECEIPT_LOST", error: msg };
            }
            if (!maintenance.active || !maintenance.pausedByThisRun || !maintenance.receiptVerified) {
                return { restored: false, skipped: true };
            }
            if (Number(maintenance.originalReplicas || 0) <= 0) {
                // 原先已停则保持停止
                maintenance.active = false;
                maintenance.pausedByThisRun = false;
                return { restored: false, skipped: true };
            }

            // 恢复前必须重新核对集群目标，绝不改用另一集群恢复
            let reTarget;
            try {
                reTarget = await adapter.resolveProject({ verifyTarget: true });
            } catch (err) {
                const msg = `恢复前核查集群目标失败，已停止自动恢复：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`;
                writeErr(msg);
                writeErr(`请人工核查后手动恢复：${maintenance.manualRestoreCmd}`);
                return { restored: false, reason: "TARGET_VERIFY_FAILED", error: msg };
            }
            if (
                maintenance.clusterUid &&
                reTarget.clusterUid &&
                reTarget.clusterUid !== maintenance.clusterUid
            ) {
                const msg = `目标集群 UID 已变化（原=${maintenance.clusterUid}，当前=${reTarget.clusterUid}），已禁止自动恢复`;
                writeErr(msg);
                writeErr(`请人工核查后手动恢复：${maintenance.manualRestoreCmd}`);
                return { restored: false, reason: "CLUSTER_CHANGED", error: msg };
            }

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
            if (Number(cur.replicas) !== 0) {
                const msg = `原 local-entry 当前副本数已变为 ${cur.replicas}（预期为 0），已停止自动恢复以免覆盖外部修改`;
                writeErr(msg);
                writeErr(`请人工核查当前状态：${maintenance.manualRestoreCmd}`);
                return { restored: false, reason: "REPLICAS_CHANGED", error: msg };
            }
            if (
                maintenance.pausedGeneration !== null &&
                cur.generation !== null &&
                cur.generation !== undefined &&
                Number(cur.generation) !== Number(maintenance.pausedGeneration)
            ) {
                const msg = `检测到原 local-entry 规格代次发生外部变更（暂停后 generation=${maintenance.pausedGeneration}，当前=${cur.generation}），已停止自动恢复`;
                writeErr(msg);
                writeErr(`请人工核查后决定是否执行：${maintenance.manualRestoreCmd}`);
                return { restored: false, reason: "SPEC_CHANGED", error: msg };
            }
            if (
                maintenance.originalSpecFingerprint &&
                cur.specFingerprint &&
                cur.specFingerprint !== maintenance.originalSpecFingerprint
            ) {
                const msg = "检测到原 local-entry 镜像或端口规格发生外部变更，已停止自动恢复";
                writeErr(msg);
                writeErr(`请人工核查后决定是否执行：${maintenance.manualRestoreCmd}`);
                return { restored: false, reason: "SPEC_CHANGED", error: msg };
            }

            try {
                await adapter.scaleLocalEntry(info.coreNs, maintenance.originalReplicas, {
                    currentReplicas: 0,
                    resourceVersion: cur.resourceVersion || undefined,
                });
                writeOut(
                    `已按原副本数（${maintenance.originalReplicas}）恢复项目 ${info.project} 的正式入口 local-entry。`,
                );
                maintenance.active = false;
                maintenance.pausedByThisRun = false;
                return { restored: true };
            } catch (err) {
                const msg = `自动恢复 local-entry 失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`;
                writeErr(msg);
                writeErr(`请手动执行恢复命令：${maintenance.manualRestoreCmd}`);
                return { restored: false, error: msg };
            }
        })();
        return restorePromise;
    };

    const handleSignal = (sig) => {
        if (!signalReceived) signalReceived = sig;
        if (signalPromise) return signalPromise;
        signalPromise = (async () => {
            writeOut("");
            writeOut(`收到中断信号 ${sig}，正在安全收尾…`);
            if (typeof abortConfirmPrompt === "function") {
                abortConfirmPrompt();
            }
            if (inFlightAcquire) {
                await Promise.allSettled([inFlightAcquire]);
            }
            if (inFlightPause) {
                await Promise.allSettled([inFlightPause]);
            }
            if (wizard) {
                const snap = await wizard.handleProcessSignal(sig);
                if (snap.persistentWriteStarted) {
                    writeErr(
                        `中断时部署已进入持久写入之后阶段（阶段=${snap.currentPhase}）；已等待在途部署结束且未自动恢复旧入口。请核查集群与部署配置文件状态。`,
                    );
                    await finishAndExit(snap.exitCode ?? 1, { retainLock: Boolean(snap.retainLock) });
                    return snap;
                }
                if (snap.childStopUnverified) {
                    writeErr(
                        `无法确认启动脚本或派生进程已停止（PID=${snap.unverifiedChildInfo?.pid ?? "未知"}），已阻止自动恢复并保留项目互斥锁。请执行 ps 核查进程后再人工处理。`,
                    );
                } else if (!maintenance.active && !maintenance.pausedByThisRun) {
                    writeOut("尚未写入正式配置，已停止向导并保持现状。");
                }
                await finishAndExit(snap.exitCode ?? 0, { retainLock: Boolean(snap.retainLock) });
                return snap;
            }
            // 启动向导服务前的阶段（预检、确认维护、缩容、等待端口、监听前）
            let exitCode = 1;
            if (maintenance.pausedByThisRun && maintenance.receiptVerified) {
                const rr = await restoreLocalEntrySafely();
                exitCode = rr.restored ? 1 : 1;
            }
            await finishAndExit(exitCode);
            return { persistentWriteStarted: false, exitCode };
        })();
        return signalPromise;
    };

    const onSigInt = () => void handleSignal("SIGINT");
    const onSigTerm = () => void handleSignal("SIGTERM");
    cleanupSignalsFn = () => {
        signalTarget.off("SIGINT", onSigInt);
        signalTarget.off("SIGTERM", onSigTerm);
    };
    signalTarget.on("SIGINT", onSigInt);
    signalTarget.on("SIGTERM", onSigTerm);

    // 1. 取得同项目本机原子互斥锁（先于任何集群目标核查、维护操作或端口监听）
    try {
        inFlightAcquire = acquireLock({
            project: info.project,
            coreNs: info.coreNs,
            appsNs: info.appsNs,
            kubeContext: info.kubeContext || "",
            webPort,
            owner: "setup-ui",
            lockDir: options.lockDir,
            env,
        });
        lockInfo = await inFlightAcquire;
        inFlightAcquire = null;
    } catch (err) {
        inFlightAcquire = null;
        writeErr(err instanceof Error ? err.message : String(err));
        return finishAndExit(1);
    }

    if (signalReceived) {
        await signalPromise;
        return finishAndExit(1);
    }

    try {
        // 2. 终端预检（取得项目锁后核实集群目标、命名空间、准入策略、local-entry 真实端口、节点限制与端口占用）
        try {
            info = await adapter.resolveProject({ verifyTarget: true });
        } catch (err) {
            writeErr(
                `集群目标与归属预检失败（已停止操作）：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
            );
            return finishAndExit(1);
        }
        if (signalReceived) {
            await signalPromise;
            return finishAndExit(1);
        }

        const pids = await adapter.checkNodePidsLimit();
        if (signalReceived) {
            await signalPromise;
            return finishAndExit(1);
        }
        if (!pids.ok) {
            writeErr(
                `终端预检未通过：集群节点未启用 kubelet podPidsLimit（${pids.error || JSON.stringify(pids.nodes)}）。请在节点 /etc/rancher/k3s/config.yaml 添加 pod-max-pids=2048 并重启 k3s 后重试。`,
            );
            return finishAndExit(1);
        }

        let localEntry;
        try {
            localEntry = info.localEntry || (await adapter.inspectLocalEntry(info.coreNs));
            if (info.coreNsExists !== false) {
                await adapter.readSecret(info.coreNs, "skynet-mongo-config");
                await adapter.hasBuiltinMongoPvc(info.coreNs);
            }
        } catch (err) {
            writeErr(
                `读取集群目标（context=${info.kubeContext || "默认"}，core=${info.coreNs}）失败，已中止启动（不按空集群处理）：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
            );
            return finishAndExit(1);
        }
        if (signalReceived) {
            await signalPromise;
            return finishAndExit(1);
        }

        if (localEntry.exists && localEntry.projectLabel && localEntry.projectLabel !== info.project) {
            writeErr(
                `目标命名空间 ${info.coreNs} 中的 local-entry 归属项目为 ${localEntry.projectLabel}，与当前目标项目 ${info.project} 不一致，已停止操作。`,
            );
            return finishAndExit(1);
        }

        maintenance.originalWebPort = localEntry.webPort || null;
        maintenance.originalGatewayPort = localEntry.gatewayPort || null;
        maintenance.originalGiteaPort = localEntry.giteaPort || null;

        const conflicts = await inspectHostPortConflicts({
            webPort,
            gatewayPort,
            giteaPort,
            lockedEnv: eff.lockedEnv || {},
            localEntry,
            probePort,
        });
        if (signalReceived) {
            await signalPromise;
            return finishAndExit(1);
        }
        if (conflicts.webConflict) {
            writeErr(
                `预检失败：${conflicts.webConflict.error}。请先停止占用端口 ${webPort} 的进程，或使用 WEB_CLIENT_PORT=<空闲端口> ./server/setup-ui.sh 重新启动。`,
            );
            return finishAndExit(1);
        }
        if (conflicts.lockedConflicts.length > 0) {
            for (const c of conflicts.lockedConflicts) {
                writeErr(`预检失败：${c.error}（且 ${c.key} 已由环境变量固定，无法在向导中修改）。`);
            }
            return finishAndExit(1);
        }

        // 3. 维护确认：仅当目标项目 local-entry 当前存在且 replicas > 0 时经终端明确确认并带前提暂停
        const confirmFn =
            options.confirmMaintenance ??
            ((prompt) =>
                promptInteractiveConfirm(prompt, stdin, stdout, (fn) => {
                    abortConfirmPrompt = fn;
                }));

        if (localEntry.exists && Number(localEntry.replicas || 0) > 0) {
            const origWebPort = localEntry.webPort || webPort;
            const manualRestoreCmd = formatManualRestoreCommand({
                coreNs: info.coreNs,
                kubeContext: info.kubeContext || "",
                replicas: localEntry.replicas,
            });
            writeOut("");
            writeOut("检测到当前项目的正式入口正在运行，进入安装向导将先暂停该项目入口：");
            writeOut(
                `  目标项目：${info.project}（core=${info.coreNs}，apps=${info.appsNs}${info.kubeContext ? `，context=${info.kubeContext}` : ""}）`,
            );
            writeOut(`  原正式地址：${formatCanonicalLocalhostUrl(origWebPort)}`);
            writeOut(`  目标正式地址：${formatCanonicalLocalhostUrl(webPort)}`);
            writeOut(
                "  暂停范围：本机网页入口、外网反代回源、原生 Gateway 直连与本机镜像转发将暂停，直到本次填写与部署结束（数据库及其他核心服务保持运行）。",
            );
            writeOut(`  如遇异常中断，可手动恢复入口：${manualRestoreCmd}`);

            const decision = await confirmFn("确认暂停现有入口并进入安装向导？[y/N] ");
            if (signalReceived || decision.abortedBySignal) {
                if (signalPromise) await signalPromise;
                return finishAndExit(1);
            }
            if (decision.nonInteractive) {
                writeErr("当前为非交互终端，不能自动同意进入维护模式；现有服务保持运行，已退出。");
                return finishAndExit(1);
            }
            if (!decision.confirmed) {
                writeOut("已取消进入维护，现有服务保持运行。");
                return finishAndExit(0);
            }

            // 用户确认后再核对原集群、入口 UID、项目、原副本数和资源版本，带前提缩容并保存回执
            let confirmedTarget;
            let freshEntry;
            try {
                confirmedTarget = await adapter.resolveProject({ verifyTarget: true });
                freshEntry = await adapter.inspectLocalEntry(info.coreNs);
            } catch (err) {
                writeErr(
                    `维护确认后复核目标入口失败，已取消暂停：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
                );
                return finishAndExit(1);
            }
            if (signalReceived) {
                if (signalPromise) await signalPromise;
                return finishAndExit(1);
            }
            if (
                (info.clusterUid && confirmedTarget.clusterUid && confirmedTarget.clusterUid !== info.clusterUid) ||
                !freshEntry.exists ||
                freshEntry.uid !== localEntry.uid ||
                (freshEntry.projectLabel && freshEntry.projectLabel !== info.project) ||
                Number(freshEntry.replicas) !== Number(localEntry.replicas) ||
                (localEntry.specFingerprint &&
                    freshEntry.specFingerprint &&
                    freshEntry.specFingerprint !== localEntry.specFingerprint)
            ) {
                writeErr(
                    "等待确认期间目标集群或 local-entry 身份、副本数或规格已发生变化，已中止进入维护（未执行缩容）。",
                );
                return finishAndExit(1);
            }

            maintenance.clusterUid = confirmedTarget.clusterUid || info.clusterUid || "";
            maintenance.originalUid = freshEntry.uid;
            maintenance.originalProjectLabel = freshEntry.projectLabel || info.project;
            maintenance.originalReplicas = Number(freshEntry.replicas);
            maintenance.originalSpecFingerprint = freshEntry.specFingerprint || "";
            maintenance.manualRestoreCmd = manualRestoreCmd;

            writeOut("正在暂停 local-entry 并等待原端口释放…");
            let pauseResult = null;
            inFlightPause = (async () => {
                try {
                    const receipt = await adapter.scaleLocalEntry(info.coreNs, 0, {
                        currentReplicas: Number(freshEntry.replicas),
                        resourceVersion: freshEntry.resourceVersion || undefined,
                    });
                    if (receipt && (receipt.receiptLost === true || receipt.ok === false)) {
                        const err = new Error("暂停 local-entry 未收到可核实回执");
                        err.receiptLost = true;
                        throw err;
                    }
                    maintenance.active = true;
                    maintenance.pausedByThisRun = true;
                    maintenance.receiptVerified = true;
                    maintenance.pausedGeneration =
                        receipt && receipt.generation !== undefined
                            ? receipt.generation
                            : freshEntry.generation !== undefined && freshEntry.generation !== null
                              ? Number(freshEntry.generation) + 1
                              : null;
                    maintenance.pausedResourceVersion = receipt?.resourceVersion || "";
                    return { ok: true };
                } catch (err) {
                    // 回执丢失或缩放出错：先读回现状，绝不单凭副本为零认定由本次暂停
                    const readback = await adapter.inspectLocalEntry(info.coreNs).catch(() => null);
                    const stillUntouched =
                        readback &&
                        readback.exists &&
                        readback.uid === freshEntry.uid &&
                        Number(readback.replicas) === Number(freshEntry.replicas) &&
                        (freshEntry.generation === null ||
                            freshEntry.generation === undefined ||
                            readback.generation === freshEntry.generation);
                    if (stillUntouched) {
                        return {
                            ok: false,
                            receiptLost: false,
                            error: `暂停 local-entry 失败（原入口仍在运行，未受影响）：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
                        };
                    }
                    maintenance.receiptLost = true;
                    maintenance.pausedByThisRun = false;
                    maintenance.receiptVerified = false;
                    const rbDesc = readback
                        ? `当前读回 replicas=${readback.replicas}、uid=${readback.uid || "无"}`
                        : "读回当前状态失败";
                    return {
                        ok: false,
                        receiptLost: true,
                        error: `暂停 local-entry 回执丢失或结果不明（${rbDesc}），单凭副本为零不能证明由本次暂停，已禁止自动恢复：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
                    };
                }
            })();
            pauseResult = await inFlightPause;
            inFlightPause = null;

            if (!pauseResult.ok) {
                writeErr(pauseResult.error);
                if (pauseResult.receiptLost) {
                    writeErr(`请人工核查后决定是否恢复：${manualRestoreCmd}`);
                }
                return finishAndExit(1);
            }
            if (signalReceived) {
                if (signalPromise) await signalPromise;
                return finishAndExit(1);
            }

            const freeRes = await waitPortFree(webPort, 20_000, 150, probePort);
            if (signalReceived) {
                if (signalPromise) await signalPromise;
                return finishAndExit(1);
            }
            if (!freeRes.free) {
                writeErr(
                    `暂停 local-entry 后目标端口 127.0.0.1:${webPort} 仍未释放（${freeRes.error || freeRes.code}），正在核实并尝试恢复原入口…`,
                );
                await restoreLocalEntrySafely();
                return finishAndExit(1);
            }
        }

        // 4. 启动向导 HTTP 服务，直接绑定 127.0.0.1:<webPort>
        wizard = createWizardServer({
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
            writeHandshakeBudgetMs: options.writeHandshakeBudgetMs,
            minWriteReserveMs: options.minWriteReserveMs,
            childTerminateTimeoutMs: options.childTerminateTimeoutMs,
            responseFlushTimeoutMs: options.responseFlushTimeoutMs,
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
                            if (w.snippet) writeOut(w.snippet);
                        }
                    }
                    if (Array.isArray(summary.cleanupWarnings) && summary.cleanupWarnings.length > 0) {
                        writeOut("临时资源清理告警明细（请手动核查以下残留资源）：");
                        for (const cw of summary.cleanupWarnings) {
                            const scope = cw.namespace ? `${cw.namespace}/` : cw.db ? `${cw.db}.` : "";
                            writeOut(`  - [${cw.kind}] ${scope}${cw.name}：${cw.error}`);
                        }
                    }
                } else {
                    writeErr(
                        `部署未完成（阶段=${summary.phase || "未知"}，已开始持久写入=${summary.wrotePersistent ? "是" : "否"}）：${summary.error || "未知错误"}`,
                    );
                    if (summary.childStopUnverified) {
                        writeErr(
                            `警告：无法确认启动脚本或派生进程组已停止（PID=${summary.unverifiedPid ?? "未知"}），已保留互斥锁并禁止自动恢复。请使用 ps 核查进程并确认退出后再人工清理。`,
                        );
                    } else if (summary.wrotePersistent) {
                        if (Array.isArray(summary.completedSteps) && summary.completedSteps.length > 0) {
                            writeErr(`已完成步骤：${summary.completedSteps.join("、")}`);
                        }
                        if (Array.isArray(summary.pendingSteps) && summary.pendingSteps.length > 0) {
                            writeErr(`未完成步骤：${summary.pendingSteps.join("、")}`);
                        }
                        writeErr(
                            "注意：已开始持久化写入，系统不会假装回滚也不会自动恢复旧入口；请先核实当前集群 Secret、部署文件与 Pod 日志后再决定下一步。",
                        );
                    } else if (summary.retryable) {
                        writeOut(
                            "未修改持久化配置，当前向导仍保持运行（维护状态与互斥锁保留）。请返回原启动链接修改重试，或在终端按 Ctrl+C 取消安装。",
                        );
                    }
                    if (Array.isArray(summary.cleanupWarnings) && summary.cleanupWarnings.length > 0) {
                        writeErr("临时资源清理告警明细（请手动核查以下残留资源）：");
                        for (const cw of summary.cleanupWarnings) {
                            const scope = cw.namespace ? `${cw.namespace}/` : cw.db ? `${cw.db}.` : "";
                            writeErr(`  - [${cw.kind}] ${scope}${cw.name}：${cw.error}`);
                        }
                    }
                }
            },
            onWizardExit: (code, opts = {}) => {
                void finishAndExit(code, opts);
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
            if (maintenance.pausedByThisRun && maintenance.receiptVerified) {
                await restoreLocalEntrySafely();
            }
            return finishAndExit(1);
        }

        if (signalReceived) {
            if (signalPromise) await signalPromise;
            return finishAndExit(1);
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
        if (maintenance.pausedByThisRun && maintenance.receiptVerified) {
            await restoreLocalEntrySafely();
        }
        return finishAndExit(1);
    }
}

const isMain =
    process.argv[1] &&
    path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isMain) {
    void runSetupWizardCli();
}
