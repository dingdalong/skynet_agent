import crypto from "node:crypto";
import http from "node:http";
import https from "node:https";

export const PROBE_JSON_MARKER = "__SKYNET_PROBE_JSON__:";
export const GITEA_CREDS_DOC_ID = "gitea_admin_credentials";

/**
 * 规范化 IPv4 地址或 CIDR 列表；单 IP 自动转为 /32。
 * @param {string | string[]} raw
 * @param {string} label
 * @returns {string[]}
 */
export function normalizeIpv4CidrList(raw, label = "CIDR") {
    const tokens = Array.isArray(raw)
        ? raw.flatMap((v) => String(v ?? "").split(/[,\s]+/))
        : String(raw ?? "").split(/[,\s]+/);
    const out = [];
    const seen = new Set();
    for (const token of tokens) {
        const trimmed = token.trim();
        if (!trimmed) continue;
        let ip = trimmed;
        let maskStr = "32";
        const slash = trimmed.indexOf("/");
        if (slash !== -1) {
            ip = trimmed.slice(0, slash);
            maskStr = trimmed.slice(slash + 1);
        }
        const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(ip);
        if (!m || !/^\d{1,2}$/.test(maskStr)) {
            throw new Error(
                `${label} 必须是合法 IPv4 地址或 CIDR（单 IP 将自动转为 /32）：${trimmed}`,
            );
        }
        const octets = [Number(m[1]), Number(m[2]), Number(m[3]), Number(m[4])];
        const mask = Number(maskStr);
        if (octets.some((n) => n < 0 || n > 255) || mask < 0 || mask > 32) {
            throw new Error(`${label} 包含越界 IPv4 地址或掩码：${trimmed}`);
        }
        const normalized = `${octets.join(".")}/${mask}`;
        if (!seen.has(normalized)) {
            seen.add(normalized);
            out.push(normalized);
        }
    }
    if (out.length === 0) {
        throw new Error(`${label} 不能为空，请至少填写一个稳定 IPv4 地址或 CIDR`);
    }
    return out;
}

export function normalizeRegistryHost(raw) {
    return String(raw ?? "")
        .trim()
        .replace(/^https?:\/\//i, "")
        .replace(/\/+$/, "")
        .toLowerCase();
}

export function parsePort(raw, label, fallback, sourceLabel = "") {
    const suffix = sourceLabel ? `（来源：${sourceLabel}）` : "";
    if (raw === undefined || raw === null) {
        if (fallback !== undefined) return fallback;
        throw new Error(`${label} 不能为空${suffix}`);
    }
    const text = String(raw).trim();
    if (text === "") {
        if (fallback !== undefined && !sourceLabel) return fallback;
        throw new Error(`${label} 不能为空${suffix}`);
    }
    if (!/^[1-9][0-9]*$/.test(text)) {
        throw new Error(`${label} 必须是 1-65535 的十进制整数（当前=${text}）${suffix}`);
    }
    const num = Number(text);
    if (!Number.isInteger(num) || num < 1 || num > 65535) {
        throw new Error(`${label} 必须是 1-65535 的十进制整数（当前=${text}）${suffix}`);
    }
    return num;
}

export function normalizeProjectName(raw, sourceLabel = "") {
    const suffix = sourceLabel ? `（来源：${sourceLabel}）` : "";
    const text = raw === undefined || raw === null ? "skynet-agent" : String(raw);
    const project = text.replace(/_/g, "-");
    if (
        !project ||
        project.length > 40 ||
        !/^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/.test(project)
    ) {
        throw new Error(`无效的 K8s 项目前缀：${text || "（空）"}${suffix}`);
    }
    return project;
}

export function validateDnsLabel(raw, label, sourceLabel = "") {
    const suffix = sourceLabel ? `（来源：${sourceLabel}）` : "";
    const text = String(raw ?? "");
    if (
        !text ||
        text.length > 63 ||
        !/^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/.test(text)
    ) {
        throw new Error(`${label} 无效：${text || "（空）"}${suffix}`);
    }
    return text;
}

export function validateIpv4HostCidr(raw, label = "LOCAL_ENTRY_CIDR", sourceLabel = "") {
    const suffix = sourceLabel ? `（来源：${sourceLabel}）` : "";
    const text = String(raw ?? "");
    const parts = text.split("/");
    if (parts.length !== 2 || parts[1] !== "32") {
        throw new Error(`${label} 必须为精确 IPv4 /32（当前=${text || "（空）"}）${suffix}`);
    }
    const octets = parts[0].split(".");
    if (
        octets.length !== 4 ||
        octets.some((o) => !/^(0|[1-9][0-9]*)$/.test(o) || Number(o) < 0 || Number(o) > 255)
    ) {
        throw new Error(`${label} 必须为精确 IPv4 /32（当前=${text || "（空）"}）${suffix}`);
    }
    return text;
}

export function validatePublicOrigin(raw, sourceLabel = "") {
    const suffix = sourceLabel ? `（来源：${sourceLabel}）` : "";
    const text = String(raw ?? "");
    if (!text.startsWith("https://")) {
        throw new Error(`PUBLIC_ORIGIN 必须为精确 https://<host>[:<port>] 且不可为回环域名（当前=${text}）${suffix}`);
    }
    const auth = text.slice("https://".length);
    if (!auth || /[\s/?#@*\[\]]/.test(auth) || auth.split(":").length > 2) {
        throw new Error(`PUBLIC_ORIGIN 必须为精确 https://<host>[:<port>] 且不可为回环域名（当前=${text}）${suffix}`);
    }
    let host = auth;
    if (auth.includes(":")) {
        const idx = auth.indexOf(":");
        host = auth.slice(0, idx);
        const portStr = auth.slice(idx + 1);
        parsePort(portStr, "PUBLIC_ORIGIN 端口", undefined, sourceLabel);
    }
    const labels = host.split(".");
    if (
        !host ||
        host.length > 253 ||
        !/^[A-Za-z0-9.-]+$/.test(host) ||
        labels.some((l) => !l || l.length > 63 || l.startsWith("-") || l.endsWith("-"))
    ) {
        throw new Error(`PUBLIC_ORIGIN 主机名无效（当前=${text}）${suffix}`);
    }
    const lower = host.toLowerCase();
    if (lower === "localhost" || lower.endsWith(".localhost") || lower === "127.0.0.1") {
        throw new Error(`PUBLIC_ORIGIN 不能使用本机回环域名（当前=${text}）${suffix}`);
    }
    return text;
}

export function assertDistinctPorts(
    { gatewayPort, webClientPort, giteaRegistryEntryPort },
    sources = {},
) {
    const srcOf = (key) => (sources[key] ? `（${sources[key]}）` : "");
    if (gatewayPort === webClientPort) {
        throw new Error(
            `端口冲突：GATEWAY_PORT${srcOf("GATEWAY_PORT")} 与 WEB_CLIENT_PORT${srcOf("WEB_CLIENT_PORT")} 不能同为 ${webClientPort}`,
        );
    }
    if (gatewayPort === giteaRegistryEntryPort) {
        throw new Error(
            `端口冲突：GATEWAY_PORT${srcOf("GATEWAY_PORT")} 与 GITEA_REGISTRY_ENTRY_PORT${srcOf("GITEA_REGISTRY_ENTRY_PORT")} 不能同为 ${gatewayPort}`,
        );
    }
    if (webClientPort === giteaRegistryEntryPort) {
        throw new Error(
            `端口冲突：WEB_CLIENT_PORT${srcOf("WEB_CLIENT_PORT")} 与 GITEA_REGISTRY_ENTRY_PORT${srcOf("GITEA_REGISTRY_ENTRY_PORT")} 不能同为 ${webClientPort}`,
        );
    }
}

export function sanitizeDiagnosticText(raw) {
    return String(raw ?? "")
        .replace(/mongodb:\/\/[^@\s/]+@/gi, "mongodb://***@")
        .replace(/https?:\/\/[^@\s/]+@/gi, (m) =>
            m.toLowerCase().startsWith("https://") ? "https://***@" : "http://***@",
        )
        .replace(/\bBasic\s+[A-Za-z0-9+/=]+/gi, "Basic ***")
        .replace(/\bBearer\s+\S+/gi, "Bearer ***")
        .replace(/\btoken\s+[A-Za-z0-9._-]+/gi, "token ***")
        .replace(/(password|passwd|pwd|token|secret)\s*[:=]\s*[^\s,;'"}\]]+/gi, "$1=***");
}

export function sanitizeCleanupWarnings(list) {
    if (!Array.isArray(list)) return [];
    const out = [];
    const seen = new Set();
    for (const item of list) {
        if (!item || typeof item !== "object") continue;
        const kind = String(item.kind ?? "resource").trim() || "resource";
        const name = String(item.name ?? "").trim();
        const db = item.db ? String(item.db).trim() : undefined;
        const namespace = item.namespace ? String(item.namespace).trim() : undefined;
        const error = sanitizeDiagnosticText(item.error ?? "清理失败");
        const key = `${kind}|${namespace ?? ""}|${db ?? ""}|${name}|${error}`;
        if (seen.has(key)) continue;
        seen.add(key);
        const clean = { kind, name, error };
        if (db) clean.db = db;
        if (namespace) clean.namespace = namespace;
        out.push(clean);
    }
    return out;
}

function makeFieldError(field, message) {
    const err = new Error(message);
    err.field = field;
    return err;
}

export function validateMongoStepInput(rawMongo) {
    const m = rawMongo && typeof rawMongo === "object" ? rawMongo : {};
    const mongoHost = String(m.host ?? "").trim();
    if (!mongoHost) throw makeFieldError("mongoHost", "请填写外部 MongoDB 主机地址");
    if (/^mongodb\+srv:\/\//i.test(mongoHost) || /[\s\r\n]/.test(mongoHost)) {
        throw makeFieldError(
            "mongoHost",
            "第一层暂不支持 mongodb+srv:// 或含空白的连接串，请填写外部 MongoDB 主机名或 IP",
        );
    }
    let mongoPort;
    try {
        mongoPort = parsePort(m.port, "MongoDB 端口", 27017);
    } catch (err) {
        throw makeFieldError("mongoPort", err.message);
    }
    const mongoAuthdb = String(m.authdb ?? "admin").trim() || "admin";
    const mongoName = String(m.name ?? "skynet_agent").trim() || "skynet_agent";
    const mongoUser = String(m.username ?? "").trim();
    const mongoPass = typeof m.password === "string" ? m.password : "";
    if (!mongoUser) {
        throw makeFieldError("mongoUser", "外部 MongoDB 管理员用户名与密码均不能为空");
    }
    if (!mongoPass) {
        throw makeFieldError("mongoPass", "外部 MongoDB 管理员用户名与密码均不能为空");
    }
    let mongoEgressCidrs;
    try {
        mongoEgressCidrs = normalizeIpv4CidrList(
            m.egressCidrs,
            "外部 MongoDB 稳定 IP/CIDR",
        );
    } catch (err) {
        throw makeFieldError("mongoCidrs", err.message);
    }
    return {
        host: mongoHost,
        port: mongoPort,
        authdb: mongoAuthdb,
        name: mongoName,
        username: mongoUser,
        password: mongoPass,
        egressCidrs: mongoEgressCidrs,
    };
}

export function validateGiteaStepInput(rawGitea) {
    const g = rawGitea && typeof rawGitea === "object" ? rawGitea : {};
    const giteaUrl = String(g.url ?? "")
        .trim()
        .replace(/\/+$/, "");
    if (!/^https?:\/\/[^\s]+$/.test(giteaUrl)) {
        throw makeFieldError("giteaUrl", "外部 Gitea 地址必须是合法的 https:// 或 http:// URL");
    }
    const isHttps = giteaUrl.startsWith("https://");
    const allowInsecureHttp = Boolean(g.allowInsecureHttp);
    if (!isHttps && !allowInsecureHttp) {
        throw makeFieldError(
            "allowInsecureHttp",
            "外部 Gitea 默认要求使用 HTTPS；若确属本地测试环境使用 HTTP，请显式勾选允许内网 HTTP 选项",
        );
    }
    const giteaInsecure = isHttps ? false : true;
    const giteaOrg = String(g.org ?? "").trim();
    if (!/^[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}$/.test(giteaOrg)) {
        throw makeFieldError("giteaOrg", "Gitea 专属私有组织名无效");
    }
    let parsedUrl;
    try {
        parsedUrl = new URL(giteaUrl);
    } catch {
        throw makeFieldError("giteaUrl", "外部 Gitea URL 解析失败");
    }
    const giteaRegistryHost = normalizeRegistryHost(
        g.registryHost || parsedUrl.host,
    );
    if (!giteaRegistryHost || /[\s/]/.test(giteaRegistryHost)) {
        throw makeFieldError("giteaReg", "Gitea OCI 镜像仓地址无效");
    }
    const giteaUser = String(g.username ?? "").trim();
    const giteaPass = typeof g.password === "string" ? g.password : "";
    const giteaToken = String(g.token ?? "").trim();
    const hasBasic = giteaUser.length > 0 || giteaPass.length > 0;
    if (hasBasic && (!giteaUser || !giteaPass)) {
        throw makeFieldError(
            giteaUser ? "giteaPass" : "giteaUser",
            "外部 Gitea 使用账号密码时，用户名与密码必须同时填写",
        );
    }
    if (!hasBasic && !giteaToken) {
        throw makeFieldError("giteaUser", "请填写外部 Gitea 管理员账号密码或管理员 API 令牌");
    }
    let giteaEgressCidrs;
    try {
        giteaEgressCidrs = normalizeIpv4CidrList(
            g.egressCidrs,
            "外部 Gitea 稳定 IP/CIDR",
        );
    } catch (err) {
        throw makeFieldError("giteaCidrs", err.message);
    }
    return {
        url: giteaUrl,
        org: giteaOrg,
        registryHost: giteaRegistryHost,
        insecure: giteaInsecure,
        username: giteaUser,
        password: giteaPass,
        token: giteaToken,
        egressCidrs: giteaEgressCidrs,
    };
}

function sha256Json(obj) {
    return crypto.createHash("sha256").update(JSON.stringify(obj)).digest("hex");
}

export function computeMongoTargetFingerprint(mongo) {
    if (!mongo) return "";
    return sha256Json({
        host: mongo.host,
        port: Number(mongo.port),
        authdb: mongo.authdb,
        name: mongo.name,
        username: mongo.username,
        password: mongo.password,
        egressCidrs: [...(mongo.egressCidrs ?? [])].sort(),
    });
}

export function computeGiteaTargetFingerprint(gitea) {
    if (!gitea) return "";
    return sha256Json({
        url: gitea.url,
        org: gitea.org,
        registryHost: normalizeRegistryHost(gitea.registryHost),
        insecure: Boolean(gitea.insecure),
        username: gitea.username || "",
        password: gitea.password || "",
        token: gitea.token || "",
        egressCidrs: [...(gitea.egressCidrs ?? [])].sort(),
    });
}

export function computeTargetIdentity({
    project,
    coreNs,
    appsNs,
    kubeContext = "",
    deployEnvFile = "",
    lockedEnv = {},
}) {
    const sortedLocked = Object.keys(lockedEnv || {})
        .sort()
        .reduce((acc, k) => {
            acc[k] = String(lockedEnv[k]);
            return acc;
        }, {});
    const identity = {
        project: String(project ?? ""),
        coreNs: String(coreNs ?? ""),
        appsNs: String(appsNs ?? ""),
        kubeContext: String(kubeContext ?? ""),
        deployEnvFile: String(deployEnvFile ?? ""),
        lockedEnv: sortedLocked,
    };
    return {
        ...identity,
        idHash: sha256Json(identity),
    };
}

export function computeSubmittedInputDigest({
    target,
    skipBuild = false,
    runLocalPullSelfTest = false,
}) {
    return sha256Json({
        deployMode: target.deployMode,
        gatewayPort: target.gatewayPort,
        webClientPort: target.webClientPort,
        giteaRegistryEntryPort: target.giteaRegistryEntryPort,
        skipBuild: Boolean(skipBuild),
        runLocalPullSelfTest: Boolean(runLocalPullSelfTest),
        mongoFp: target.mongo ? computeMongoTargetFingerprint(target.mongo) : "",
        giteaFp: target.gitea ? computeGiteaTargetFingerprint(target.gitea) : "",
    });
}

export function computeReviewedStateDigest({ existing, guard, portDiff }) {
    return sha256Json({
        hasAnyConfig: Boolean(existing?.hasAnyConfig),
        k8sReadFailed: Boolean(existing?.k8sReadFailed),
        deployMode: existing?.deployMode ?? "local",
        initialized: Boolean(existing?.initialized),
        inspectFailed: Boolean(existing?.inspectFailed),
        hasBusinessApps: Boolean(existing?.hasBusinessApps || (existing?.businessAppCount ?? 0) > 0),
        businessAppCount: Number(existing?.businessAppCount ?? 0),
        mongoHost: existing?.mongo?.host ?? "",
        giteaRegistryHost: normalizeRegistryHost(existing?.gitea?.registryHost),
        giteaOrg: existing?.gitea?.org ?? "",
        diff: (guard?.diff ?? []).map((d) => [d.field, d.oldValue, d.newValue]),
        needsConfirmation: Boolean(guard?.needsConfirmation),
        portDiff: (portDiff ?? []).map((d) => [d.field, d.oldValue, d.newValue]),
    });
}

/**
 * 校验向导提交的部署配置。
 * @param {Record<string, any>} raw
 * @param {{ lockedEnv?: Record<string, string> }} [opts]
 */
export function validateSetupInput(raw, opts = {}) {
    if (!raw || typeof raw !== "object") {
        throw new Error("缺少配置参数");
    }
    const deployMode = String(raw.deployMode ?? "local").trim();
    if (deployMode !== "local" && deployMode !== "external-local") {
        throw makeFieldError("deployMode", `不支持的部署模式：${deployMode}`);
    }
    let gatewayPort;
    let webClientPort;
    let giteaRegistryEntryPort;
    try {
        gatewayPort = parsePort(raw.gatewayPort, "Gateway 端口", 18787);
    } catch (err) {
        throw makeFieldError("gatewayPort", err.message);
    }
    try {
        webClientPort = parsePort(raw.webClientPort, "Web 入口端口", 18788);
    } catch (err) {
        throw makeFieldError("webClientPort", err.message);
    }
    try {
        giteaRegistryEntryPort = parsePort(
            raw.giteaRegistryEntryPort,
            "镜像入口端口",
            18790,
        );
    } catch (err) {
        throw makeFieldError("giteaRegistryEntryPort", err.message);
    }
    try {
        assertDistinctPorts({ gatewayPort, webClientPort, giteaRegistryEntryPort });
    } catch (err) {
        throw makeFieldError("gatewayPort", err.message);
    }

    const lockedEnv = opts?.lockedEnv;
    if (lockedEnv && typeof lockedEnv === "object") {
        const checkLocked = (envKey, field, label, submitted) => {
            if (Object.prototype.hasOwnProperty.call(lockedEnv, envKey)) {
                if (String(submitted) !== String(lockedEnv[envKey])) {
                    throw makeFieldError(
                        field,
                        `${label}（${envKey}=${lockedEnv[envKey]}）已由环境变量固定，禁止页面改写为 ${submitted}`,
                    );
                }
            }
        };
        checkLocked("DEPLOY_MODE", "deployMode", "部署模式", deployMode);
        checkLocked("GATEWAY_PORT", "gatewayPort", "Gateway 端口", gatewayPort);
        checkLocked("WEB_CLIENT_PORT", "webClientPort", "Web 入口端口", webClientPort);
        checkLocked(
            "GITEA_REGISTRY_ENTRY_PORT",
            "giteaRegistryEntryPort",
            "镜像入口端口",
            giteaRegistryEntryPort,
        );
    }

    if (deployMode === "local") {
        return {
            deployMode,
            gatewayPort,
            webClientPort,
            giteaRegistryEntryPort,
            mongo: null,
            gitea: null,
        };
    }

    const mongo = validateMongoStepInput(raw.mongo);
    const gitea = validateGiteaStepInput(raw.gitea);

    return {
        deployMode,
        gatewayPort,
        webClientPort,
        giteaRegistryEntryPort,
        mongo,
        gitea,
    };
}

/**
 * 生成随机唯一的 MongoDB 权限探测账号/库名（app_probe_<24-hex>）。
 */
export function generateMongoProbeName() {
    return `app_probe_${crypto.randomBytes(12).toString("hex")}`;
}

/**
 * 构造在临时 mongo:8.0 Pod 内执行的真实权限探测脚本（与 server/app_center/src/service/database/init.lua 保持一致）。
 * 严格跟踪确认创建成功的探测资源，仅清理已创建资源；清理失败记录告警，绝不谎报清理成功。
 */
export function buildMongoProbeScript() {
    return `
const MARKER = ${JSON.stringify(PROBE_JSON_MARKER)};
const host = process.env.PROBE_HOST;
const port = process.env.PROBE_PORT || "27017";
const authdb = process.env.PROBE_AUTHDB || "admin";
const dbname = process.env.PROBE_DBNAME || "skynet_agent";
const user = process.env.PROBE_USER;
const pass = process.env.PROBE_PASS;
const userAuthdb = process.env.PROBE_USER_AUTHDB || "app_credentials";
const probeName = process.env.PROBE_NAME;
const pwd1 = process.env.PROBE_PWD1;
const pwd2 = process.env.PROBE_PWD2;
const mode = process.env.PROBE_MODE || "full";

function mkUri(u, p, db, authSource) {
  return "mongodb://" + encodeURIComponent(u) + ":" + encodeURIComponent(p) +
    "@" + host + ":" + port + "/" + encodeURIComponent(db) +
    "?authSource=" + encodeURIComponent(authSource) +
    "&directConnection=true&serverSelectionTimeoutMS=8000&connectTimeoutMS=8000";
}

const out = {
  ok: false,
  latencyMs: 0,
  probeName,
  hasBootstrap: false,
  hasSuperAdmin: false,
  hasBusinessApps: false,
  businessAppCount: 0,
  steps: [],
  cleanupWarnings: [],
  error: "",
};

let adminConn = null;
let createdUser = false;
let createdDb = false;

try {
  const t0 = Date.now();
  adminConn = new Mongo(mkUri(user, pass, authdb, authdb));
  const pingRes = adminConn.getDB("admin").runCommand({ ping: 1 });
  out.latencyMs = Math.max(0, Date.now() - t0);
  if (!pingRes || pingRes.ok !== 1) throw new Error("MongoDB ping 失败");
  out.steps.push("ping");

  const platDb = adminConn.getDB(dbname);
  const bootDoc = platDb.getCollection("user_accounts").findOne({ bootstrap: true }, { _id: 1 });
  const superDoc = platDb.getCollection("user_accounts").findOne({ system_role: "super_admin" }, { _id: 1 });
  out.hasBootstrap = Boolean(bootDoc);
  out.hasSuperAdmin = Boolean(superDoc);
  const appFilter = { removed: { $ne: true }, _id: { $ne: "agent" } };
  out.businessAppCount = platDb.getCollection("app_center").countDocuments(appFilter);
  out.hasBusinessApps = out.businessAppCount > 0;
  out.steps.push("inspect_state");

  if (mode === "inspect") {
    out.ok = true;
  } else {
    const credDb = adminConn.getDB(userAuthdb);
    const createRes = credDb.runCommand({
      createUser: probeName,
      pwd: pwd1,
      roles: [{ role: "readWrite", db: probeName }],
      writeConcern: { w: 1, j: true },
    });
    if (!createRes || createRes.ok !== 1 || createRes.writeConcernError) {
      throw new Error("createUser 失败（缺少 app_credentials.createUser/grantRole 权限）");
    }
    createdUser = true;
    out.steps.push("createUser");

    const infoRes = credDb.runCommand({ usersInfo: probeName });
    if (!infoRes || infoRes.ok !== 1 || !Array.isArray(infoRes.users) || infoRes.users.length !== 1) {
      throw new Error("usersInfo 校验失败（缺少 app_credentials.viewUser 权限）");
    }
    out.steps.push("usersInfo");

    const updRes = credDb.runCommand({
      updateUser: probeName,
      pwd: pwd2,
      writeConcern: { w: 1, j: true },
    });
    if (!updRes || updRes.ok !== 1 || updRes.writeConcernError) {
      throw new Error("updateUser 改密失败（缺少 app_credentials.changePassword 权限）");
    }
    out.steps.push("updateUser");

    const probeConn = new Mongo(mkUri(probeName, pwd2, probeName, userAuthdb));
    const probeDb = probeConn.getDB(probeName);
    const collRes = probeDb.createCollection("_app_center");
    if (!collRes || collRes.ok !== 1) {
      throw new Error("新业务账号建库建集合失败");
    }
    createdDb = true;
    out.steps.push("probeConnectCreateCollection");

    const dropUserRes = credDb.runCommand({ dropUser: probeName, writeConcern: { w: 1, j: true } });
    if (!dropUserRes || dropUserRes.ok !== 1 || dropUserRes.writeConcernError) {
      throw new Error("dropUser 失败（缺少 app_credentials.dropUser 权限）");
    }
    createdUser = false;
    out.steps.push("dropUser");

    const dropDbRes = adminConn.getDB(probeName).runCommand({ dropDatabase: 1, writeConcern: { w: 1, j: true } });
    if (!dropDbRes || dropDbRes.ok !== 1 || dropDbRes.writeConcernError) {
      throw new Error("dropDatabase 失败（缺少 dropDatabase 权限）");
    }
    createdDb = false;
    out.steps.push("dropDatabase");

    out.ok = true;
  }
} catch (err) {
  out.ok = false;
  out.error = err && err.message ? String(err.message) : String(err);
} finally {
  if (adminConn && createdUser) {
    try {
      const r = adminConn.getDB(userAuthdb).runCommand({ dropUser: probeName, writeConcern: { w: 1, j: true } });
      if (!r || r.ok !== 1) throw new Error("dropUser 返回 ok!=1");
      createdUser = false;
    } catch (ce) {
      out.cleanupWarnings.push({
        kind: "user",
        db: userAuthdb,
        name: probeName,
        error: ce && ce.message ? String(ce.message) : String(ce),
      });
    }
  }
  if (adminConn && createdDb) {
    try {
      const r = adminConn.getDB(probeName).runCommand({ dropDatabase: 1, writeConcern: { w: 1, j: true } });
      if (!r || r.ok !== 1) throw new Error("dropDatabase 返回 ok!=1");
      createdDb = false;
    } catch (ce) {
      out.cleanupWarnings.push({
        kind: "database",
        name: probeName,
        error: ce && ce.message ? String(ce.message) : String(ce),
      });
    }
  }
  print(MARKER + JSON.stringify(out));
}
`.trim();
}

/**
 * 构造将新外部 Gitea 管理员凭据写入目标 MongoDB platform_settings 的脚本。
 */
export function buildSyncGiteaCredsScript() {
    return `
const MARKER = ${JSON.stringify(PROBE_JSON_MARKER)};
const host = process.env.PROBE_HOST;
const port = process.env.PROBE_PORT || "27017";
const authdb = process.env.PROBE_AUTHDB || "admin";
const dbname = process.env.PROBE_DBNAME || "skynet_agent";
const user = process.env.PROBE_USER;
const pass = process.env.PROBE_PASS;
const giteaUser = process.env.SYNC_GITEA_USER || "";
const giteaPass = process.env.SYNC_GITEA_PASS || "";
const giteaToken = process.env.SYNC_GITEA_TOKEN || "";

const uri = "mongodb://" + encodeURIComponent(user) + ":" + encodeURIComponent(pass) +
  "@" + host + ":" + port + "/" + encodeURIComponent(authdb) +
  "?authSource=" + encodeURIComponent(authdb) +
  "&directConnection=true&serverSelectionTimeoutMS=8000&connectTimeoutMS=8000";

const out = { ok: false, error: "" };
try {
  const conn = new Mongo(uri);
  const doc = {
    _id: ${JSON.stringify(GITEA_CREDS_DOC_ID)},
    updated_at: Math.floor(Date.now() / 1000),
    updated_by: "setup-ui",
  };
  if (giteaUser) doc.username = giteaUser;
  if (giteaPass) doc.password = giteaPass;
  if (giteaToken) doc.token = giteaToken;
  const coll = conn.getDB(dbname).getCollection("platform_settings");
  coll.replaceOne({ _id: ${JSON.stringify(GITEA_CREDS_DOC_ID)} }, doc, { upsert: true });
  out.ok = true;
} catch (err) {
  out.error = err && err.message ? String(err.message) : String(err);
}
print(MARKER + JSON.stringify(out));
`.trim();
}

export function parseMongoProbeOutput(stdout) {
    const lines = String(stdout ?? "").split(/\r?\n/);
    for (let i = lines.length - 1; i >= 0; i -= 1) {
        const idx = lines[i].indexOf(PROBE_JSON_MARKER);
        if (idx !== -1) {
            const rawJson = lines[i].slice(idx + PROBE_JSON_MARKER.length);
            return JSON.parse(rawJson);
        }
    }
    throw new Error("未收到 MongoDB 探测脚本的结构化输出");
}

function sameStringList(a, b) {
    const left = [...(a ?? [])].map((s) => String(s).trim()).filter(Boolean).sort();
    const right = [...(b ?? [])].map((s) => String(s).trim()).filter(Boolean).sort();
    return left.length === right.length && left.every((v, i) => v === right[i]);
}

/**
 * 计算新旧基础设施配置差异，供向导重跑确认页展示。
 */
export function computeConfigDiff(existing, target, coreNs) {
    if (!existing || !existing.hasAnyConfig) return [];
    const diff = [];
    const pushIfDiff = (field, label, oldVal, newVal) => {
        const o = String(oldVal ?? "");
        const n = String(newVal ?? "");
        if (o !== n) diff.push({ field, label, oldValue: o || "（空）", newValue: n || "（空）" });
    };
    pushIfDiff("deployMode", "部署模式", existing.deployMode, target.deployMode);

    const newMongo =
        target.deployMode === "local"
            ? {
                  host: `mongodb.${coreNs}.svc`,
                  port: 27017,
                  authdb: "admin",
                  name: "skynet_agent",
                  username: "root",
                  egressCidrs: [],
              }
            : target.mongo;
    const oldMongo = existing.mongo ?? {};
    pushIfDiff("mongo.host", "MongoDB 主机", oldMongo.host, newMongo.host);
    pushIfDiff("mongo.port", "MongoDB 端口", oldMongo.port, newMongo.port);
    pushIfDiff("mongo.authdb", "MongoDB 认证库", oldMongo.authdb, newMongo.authdb);
    pushIfDiff("mongo.name", "MongoDB 平台库", oldMongo.name, newMongo.name);
    pushIfDiff("mongo.username", "MongoDB 账号", oldMongo.username, newMongo.username);
    if (!sameStringList(oldMongo.egressCidrs, newMongo.egressCidrs)) {
        diff.push({
            field: "mongo.egressCidrs",
            label: "MongoDB 出网网段",
            oldValue: (oldMongo.egressCidrs ?? []).join(", ") || "（无）",
            newValue: (newMongo.egressCidrs ?? []).join(", ") || "（无）",
        });
    }

    const newGitea =
        target.deployMode === "local"
            ? {
                  url: `http://gitea.${coreNs}.svc:3000`,
                  org: "skynet-apps",
                  registryHost: `gitea.${coreNs}.svc:3000`,
                  egressCidrs: [],
              }
            : target.gitea;
    const oldGitea = existing.gitea ?? {};
    pushIfDiff("gitea.url", "Gitea 地址", oldGitea.url, newGitea.url);
    pushIfDiff("gitea.org", "Gitea 专属组织", oldGitea.org, newGitea.org);
    pushIfDiff(
        "gitea.registryHost",
        "Gitea OCI 镜像仓地址",
        normalizeRegistryHost(oldGitea.registryHost),
        normalizeRegistryHost(newGitea.registryHost),
    );
    if (!sameStringList(oldGitea.egressCidrs, newGitea.egressCidrs)) {
        diff.push({
            field: "gitea.egressCidrs",
            label: "Gitea 出网网段",
            oldValue: (oldGitea.egressCidrs ?? []).join(", ") || "（无）",
            newValue: (newGitea.egressCidrs ?? []).join(", ") || "（无）",
        });
    }
    return diff;
}

/**
 * 重跑最低限度防误操作校验：
 * 1. 首次空库安装直接放行；
 * 2. 已初始化平台重跑，目标 MongoDB 必须保留 bootstrap=true 且存在有效 super_admin；
 * 3. 已有未下架业务应用时，Gitea Registry 完整逻辑地址（含端口）与组织名必须不变；
 * 4. 存在任何连接/模式差异时，必须经管理员显式勾选确认数据由管理员自行迁移。
 */
export function evaluateRerunGuard({
    existing,
    target,
    coreNs,
    mongoProbe,
    confirmManualMigration = false,
}) {
    const diff = computeConfigDiff(existing, target, coreNs);
    if (existing?.k8sReadFailed) {
        return {
            allowed: false,
            code: "CLUSTER_INSPECT_FAILED",
            diff,
            error:
                existing.inspectWarning ||
                "读取集群现有 Secret / PVC 状态失败，无法确认当前部署与镜像仓归属，已停止操作；请检查集群连接后刷新重试",
        };
    }
    const inspectUncertain = Boolean(
        existing?.hasAnyConfig && existing?.inspectFailed,
    );
    const effectiveInitialized = Boolean(
        existing?.initialized || inspectUncertain,
    );
    const effectiveBusinessAppCount = inspectUncertain
        ? Math.max(1, Number(existing?.businessAppCount ?? 0))
        : existing?.hasBusinessApps && Number(existing?.businessAppCount ?? 0) === 0
          ? 1
          : Number(existing?.businessAppCount ?? 0);

    if (!existing || !effectiveInitialized) {
        return { allowed: true, needsConfirmation: false, diff };
    }

    // 规则 1：目标 MongoDB 必须保留 bootstrap=true 且存在有效 super_admin
    const mongoChanged = diff.some(
        (d) =>
            d.field === "deployMode" ||
            d.field.startsWith("mongo."),
    );
    if (target.deployMode === "external-local" || mongoChanged) {
        if (!mongoProbe || !mongoProbe.ok) {
            return {
                allowed: false,
                code: "MONGO_PROBE_REQUIRED",
                diff,
                error: inspectUncertain
                    ? "检测到集群存在既有配置但无法连上旧数据库核对现状（已按已初始化保守拦截），请先通过目标 MongoDB 连接与权限探测"
                    : "已初始化平台变更配置前，必须先通过目标 MongoDB 连接与权限探测",
            };
        }
        if (!mongoProbe.hasBootstrap || !mongoProbe.hasSuperAdmin) {
            return {
                allowed: false,
                code: "TARGET_MONGO_UNINITIALIZED",
                diff,
                error: "目标 MongoDB 缺少平台初始化标记（user_accounts.bootstrap=true）或有效超级管理员账号，禁止切换以免原平台被重置为未初始化状态",
            };
        }
    }

    // 规则 2：已有未下架业务应用（或无法探测旧库现状时保守假定存在）时，保持 Gitea Registry 完整逻辑地址（含端口）与组织名不变
    if (effectiveBusinessAppCount > 0) {
        const targetReg = normalizeRegistryHost(
            target.deployMode === "local"
                ? `gitea.${coreNs}.svc:3000`
                : target.gitea.registryHost,
        );
        const targetOrg =
            target.deployMode === "local" ? "skynet-apps" : target.gitea.org;
        const oldReg = normalizeRegistryHost(existing.gitea?.registryHost);
        const oldOrg = String(existing.gitea?.org ?? "");
        if (
            (inspectUncertain && (!oldReg || !oldOrg)) ||
            (oldReg && targetReg !== oldReg) ||
            (oldOrg && targetOrg !== oldOrg)
        ) {
            return {
                allowed: false,
                code: "GITEA_IDENTITY_LOCKED",
                diff,
                error: inspectUncertain
                    ? `存在既有配置但无法确认旧数据库中的业务应用状态（保守按已有应用拦截），禁止修改或跳过核对 Gitea OCI 镜像仓完整逻辑地址（当前：${oldReg || "未知"}，目标：${targetReg}）与专属组织名（当前：${oldOrg || "未知"}，目标：${targetOrg}）`
                    : `当前集群存在 ${effectiveBusinessAppCount} 个未下架业务应用，禁止修改 Gitea OCI 镜像仓完整逻辑地址（当前：${oldReg}，目标：${targetReg}）或专属组织名（当前：${oldOrg}，目标：${targetOrg}）`,
            };
        }
    }

    // 规则 3：连接或模式变更需管理员明确确认自行迁移数据
    if (diff.length > 0 && confirmManualMigration !== true) {
        return {
            allowed: false,
            needsConfirmation: true,
            code: "MIGRATION_CONFIRM_REQUIRED",
            diff,
            error: "检测到基础设施连接或部署模式发生变化，请核对新旧配置差异并明确勾选确认数据由管理员自行迁移",
        };
    }

    return { allowed: true, needsConfirmation: false, diff };
}

/**
 * 计算新旧部署端口差异（与基础设施迁移差异分开展示，单改端口不要求勾选自行迁库）。
 */
export function computePortDiff(existing, target) {
    if (!existing || !existing.hasAnyConfig) return [];
    const diff = [];
    const pushIfDiff = (field, label, oldVal, newVal, hint) => {
        const o = Number(oldVal);
        const n = Number(newVal);
        if (Number.isInteger(o) && Number.isInteger(n) && o !== n) {
            diff.push({ field, label, oldValue: String(o), newValue: String(n), hint });
        }
    };
    pushIfDiff(
        "webClientPort",
        "Web 入口端口",
        existing.webClientPort,
        target.webClientPort,
        "变更后需同步更新本机书签、SSH 端口转发及外网反向代理上游端口",
    );
    pushIfDiff(
        "gatewayPort",
        "Gateway 原生直连端口",
        existing.gatewayPort,
        target.gatewayPort,
        "变更后原生客户端需更新连接的 Gateway 端口",
    );
    pushIfDiff(
        "giteaRegistryEntryPort",
        "镜像入口端口",
        existing.giteaRegistryEntryPort,
        target.giteaRegistryEntryPort,
        "变更后需同步更新 k3s 节点 /etc/rancher/k3s/registries.yaml 镜像转发端口",
    );
    return diff;
}

export function parseDeployEnvStrict(text, filePath = "server/.deploy.env") {
    const values = {};
    const entries = [];
    const seen = new Set();
    const lines = String(text ?? "").split(/\r?\n/);
    for (let idx = 0; idx < lines.length; idx += 1) {
        const rawLine = lines[idx];
        const trimmed = rawLine.trim();
        if (!trimmed || trimmed.startsWith("#")) continue;
        const eq = rawLine.indexOf("=");
        if (eq <= 0) {
            throw new Error(`部署文件 ${filePath} 第 ${idx + 1} 行格式无效（缺少 '='）`);
        }
        const key = rawLine.slice(0, eq).trim();
        const val = rawLine.slice(eq + 1).trim();
        if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) {
            throw new Error(`部署文件 ${filePath} 第 ${idx + 1} 行字段名无效：${key}`);
        }
        if (seen.has(key)) {
            throw new Error(`部署文件 ${filePath} 第 ${idx + 1} 行存在重复键：${key}`);
        }
        seen.add(key);
        values[key] = val;
        entries.push({ key, value: val, line: idx + 1 });
    }
    return { values, entries };
}

export function parseDeployEnv(text, filePath = "server/.deploy.env") {
    return parseDeployEnvStrict(text, filePath).values;
}

const KNOWN_DEPLOY_KEYS = [
    "DEPLOY_MODE",
    "APP_PROJECT",
    "CORE_NAMESPACE",
    "APPS_NAMESPACE",
    "KUBE_CONTEXT",
    "REGISTRY",
    "LOCAL_REGISTRY_PUSH",
    "GATEWAY_PORT",
    "WEB_CLIENT_PORT",
    "GITEA_REGISTRY_ENTRY_PORT",
    "LOCAL_ENTRY_CIDR",
    "PUBLIC_ORIGIN",
    "REAL_IP_HEADER",
    "SKIP_BUILD",
    "AGENT_PUSH_IMAGE",
    "AGENT_REF",
    "DNS_RESOLVER",
    "MONGO_EGRESS_CIDRS",
    "GITEA_EGRESS_CIDRS",
    "REGISTRY_EGRESS_CIDRS",
];

/**
 * 与 server/deploy/deploy-env.sh 保持完全一致的配置优先级与校验规则：
 * 显式环境变量（env） > 启用的部署文件（file） > 默认值（default）。
 */
export function resolveEffectiveDeployConfig({
    env = {},
    filePath,
    fileText = "",
    fileExists = false,
} = {}) {
    const hasEnv = (key) => Object.prototype.hasOwnProperty.call(env, key) && env[key] !== undefined;

    let deployEnvFile = filePath ?? "server/.deploy.env";
    let deployEnvFileSource = "default";
    if (filePath === undefined && hasEnv("DEPLOY_ENV_FILE")) {
        if (String(env.DEPLOY_ENV_FILE) === "") {
            throw new Error("DEPLOY_ENV_FILE 不能为空（来源：环境变量）");
        }
        deployEnvFile = String(env.DEPLOY_ENV_FILE);
        deployEnvFileSource = "env";
    }

    let ignoreDeployEnv = false;
    if (hasEnv("IGNORE_DEPLOY_ENV")) {
        const rawIgnore = String(env.IGNORE_DEPLOY_ENV);
        if (rawIgnore !== "0" && rawIgnore !== "1") {
            throw new Error(`IGNORE_DEPLOY_ENV 仅支持 0 或 1（当前=${rawIgnore}，来源：环境变量）`);
        }
        ignoreDeployEnv = rawIgnore === "1";
    }

    const parsedFile =
        !ignoreDeployEnv && fileExists
            ? parseDeployEnvStrict(fileText, deployEnvFile)
            : { values: {}, entries: [] };
    const fileValues = parsedFile.values;

    const sources = { DEPLOY_ENV_FILE: deployEnvFileSource };
    const rawValues = {};
    const lockedEnv = {};
    for (const key of KNOWN_DEPLOY_KEYS) {
        if (hasEnv(key)) {
            sources[key] = "env";
            rawValues[key] = String(env[key]);
            lockedEnv[key] = String(env[key]);
        } else if (Object.prototype.hasOwnProperty.call(fileValues, key)) {
            sources[key] = "file";
            rawValues[key] = fileValues[key];
        } else {
            sources[key] = "default";
            rawValues[key] = undefined;
        }
    }

    const srcLabel = (key) => {
        if (sources[key] === "env") return "环境变量";
        if (sources[key] === "file") return `部署文件 ${deployEnvFile}`;
        return "默认值";
    };

    if (sources.APP_PROJECT !== "default" && rawValues.APP_PROJECT === "") {
        throw new Error(`APP_PROJECT 不能为空（来源：${srcLabel("APP_PROJECT")}）`);
    }
    const project = normalizeProjectName(
        sources.APP_PROJECT === "default" ? "skynet-agent" : rawValues.APP_PROJECT,
        srcLabel("APP_PROJECT"),
    );

    const coreNamespace =
        sources.CORE_NAMESPACE === "default"
            ? `${project}-core`
            : validateDnsLabel(rawValues.CORE_NAMESPACE, "CORE_NAMESPACE", srcLabel("CORE_NAMESPACE"));

    const appsNamespace =
        sources.APPS_NAMESPACE === "default"
            ? `${project}-apps`
            : validateDnsLabel(rawValues.APPS_NAMESPACE, "APPS_NAMESPACE", srcLabel("APPS_NAMESPACE"));

    const deployMode =
        sources.DEPLOY_MODE === "default" ? "local" : rawValues.DEPLOY_MODE;
    if (deployMode !== "local" && deployMode !== "external-local") {
        throw new Error(
            `不支持的 DEPLOY_MODE：${deployMode || "（空）"}（仅支持 local 或 external-local，来源：${srcLabel("DEPLOY_MODE")}）`,
        );
    }

    const gatewayPort =
        sources.GATEWAY_PORT === "default"
            ? 18787
            : parsePort(rawValues.GATEWAY_PORT, "GATEWAY_PORT", undefined, srcLabel("GATEWAY_PORT"));
    const webClientPort =
        sources.WEB_CLIENT_PORT === "default"
            ? 18788
            : parsePort(rawValues.WEB_CLIENT_PORT, "WEB_CLIENT_PORT", undefined, srcLabel("WEB_CLIENT_PORT"));
    const giteaRegistryEntryPort =
        sources.GITEA_REGISTRY_ENTRY_PORT === "default"
            ? 18790
            : parsePort(
                  rawValues.GITEA_REGISTRY_ENTRY_PORT,
                  "GITEA_REGISTRY_ENTRY_PORT",
                  undefined,
                  srcLabel("GITEA_REGISTRY_ENTRY_PORT"),
              );
    assertDistinctPorts(
        { gatewayPort, webClientPort, giteaRegistryEntryPort },
        {
            GATEWAY_PORT: srcLabel("GATEWAY_PORT"),
            WEB_CLIENT_PORT: srcLabel("WEB_CLIENT_PORT"),
            GITEA_REGISTRY_ENTRY_PORT: srcLabel("GITEA_REGISTRY_ENTRY_PORT"),
        },
    );

    const localEntryCidr =
        sources.LOCAL_ENTRY_CIDR === "default"
            ? "10.42.0.1/32"
            : validateIpv4HostCidr(
                  rawValues.LOCAL_ENTRY_CIDR,
                  "LOCAL_ENTRY_CIDR",
                  srcLabel("LOCAL_ENTRY_CIDR"),
              );

    const publicOrigin =
        sources.PUBLIC_ORIGIN === "default" ? "" : rawValues.PUBLIC_ORIGIN;
    const realIpHeader =
        sources.REAL_IP_HEADER === "default" ? "X-Forwarded-For" : rawValues.REAL_IP_HEADER;
    if (publicOrigin !== "") {
        validatePublicOrigin(publicOrigin, srcLabel("PUBLIC_ORIGIN"));
        if (realIpHeader !== "X-Forwarded-For" && realIpHeader !== "CF-Connecting-IP") {
            throw new Error(
                `REAL_IP_HEADER 仅支持 X-Forwarded-For 或 CF-Connecting-IP（当前=${realIpHeader || "（空）"}，来源：${srcLabel("REAL_IP_HEADER")}）`,
            );
        }
    } else if (
        sources.REAL_IP_HEADER !== "default" &&
        realIpHeader !== "X-Forwarded-For" &&
        realIpHeader !== "CF-Connecting-IP"
    ) {
        throw new Error(
            `REAL_IP_HEADER 仅支持 X-Forwarded-For 或 CF-Connecting-IP（当前=${realIpHeader || "（空）"}，来源：${srcLabel("REAL_IP_HEADER")}）`,
        );
    }

    const skipBuildRaw = sources.SKIP_BUILD === "default" ? "0" : rawValues.SKIP_BUILD;
    if (skipBuildRaw !== "0" && skipBuildRaw !== "1") {
        throw new Error(
            `SKIP_BUILD 仅支持 0 或 1（当前=${skipBuildRaw || "（空）"}，来源：${srcLabel("SKIP_BUILD")}）`,
        );
    }

    const values = {
        DEPLOY_ENV_FILE: deployEnvFile,
        DEPLOY_MODE: deployMode,
        APP_PROJECT: project,
        CORE_NAMESPACE: coreNamespace,
        APPS_NAMESPACE: appsNamespace,
        KUBE_CONTEXT: rawValues.KUBE_CONTEXT ?? "",
        REGISTRY: rawValues.REGISTRY || "registry.skynet-registry.svc:15000",
        LOCAL_REGISTRY_PUSH: rawValues.LOCAL_REGISTRY_PUSH || "127.0.0.1:15000",
        GATEWAY_PORT: String(gatewayPort),
        WEB_CLIENT_PORT: String(webClientPort),
        GITEA_REGISTRY_ENTRY_PORT: String(giteaRegistryEntryPort),
        LOCAL_ENTRY_CIDR: localEntryCidr,
        PUBLIC_ORIGIN: publicOrigin,
        REAL_IP_HEADER: realIpHeader,
        SKIP_BUILD: skipBuildRaw,
        MONGO_EGRESS_CIDRS: rawValues.MONGO_EGRESS_CIDRS ?? "",
        GITEA_EGRESS_CIDRS: rawValues.GITEA_EGRESS_CIDRS ?? "",
    };

    // 将数值化后的有效端口和规范项目同步进 lockedEnv，确保页面锁定校验与规范值一致。
    if (sources.DEPLOY_MODE === "env") lockedEnv.DEPLOY_MODE = deployMode;
    if (sources.GATEWAY_PORT === "env") lockedEnv.GATEWAY_PORT = String(gatewayPort);
    if (sources.WEB_CLIENT_PORT === "env") lockedEnv.WEB_CLIENT_PORT = String(webClientPort);
    if (sources.GITEA_REGISTRY_ENTRY_PORT === "env") {
        lockedEnv.GITEA_REGISTRY_ENTRY_PORT = String(giteaRegistryEntryPort);
    }

    return {
        deployEnvFile,
        ignoreDeployEnv,
        values,
        sources,
        lockedEnv,
        fileValues,
        fileEntries: parsedFile.entries,
        ports: { gatewayPort, webClientPort, giteaRegistryEntryPort },
    };
}

export const PRESERVED_EXTERNAL_ENV_KEYS = [
    "PUBLIC_ORIGIN",
    "REAL_IP_HEADER",
    "LOCAL_ENTRY_CIDR",
];

const WIZARD_MANAGED_DEPLOY_KEYS = new Set([
    "DEPLOY_MODE",
    "GATEWAY_PORT",
    "WEB_CLIENT_PORT",
    "GITEA_REGISTRY_ENTRY_PORT",
    "MONGO_EGRESS_CIDRS",
    "GITEA_EGRESS_CIDRS",
]);

function isSensitiveEnvKey(key) {
    return /(SECRET|PASSWORD|PASSWD|TOKEN|API_KEY|PRIVATE_KEY|_KEY$)/i.test(key);
}

/**
 * 渲染部署配置文件（仅更新向导负责的非机密字段，按模式清理失效专属字段，
 * 保留文件中已有的项目、命名空间、上下文、镜像仓、外网配置及其他未托管非机密项，
 * 绝不落盘密码、令牌或机密键，也绝不把进程环境整体写回）。
 */
export function renderDeployEnv(target, preservedEnv = {}) {
    const lines = [
        "# 由 ./server/setup-ui.sh 自动生成（请勿提交至 Git；机密凭据仅存入 K8s Secret）",
        `DEPLOY_MODE=${target.deployMode}`,
        `GATEWAY_PORT=${target.gatewayPort}`,
        `WEB_CLIENT_PORT=${target.webClientPort}`,
        `GITEA_REGISTRY_ENTRY_PORT=${target.giteaRegistryEntryPort}`,
    ];
    if (target.deployMode === "external-local") {
        lines.push(`MONGO_EGRESS_CIDRS=${target.mongo.egressCidrs.join(",")}`);
        lines.push(`GITEA_EGRESS_CIDRS=${target.gitea.egressCidrs.join(",")}`);
    }
    const entries = Array.isArray(preservedEnv)
        ? preservedEnv
        : preservedEnv && typeof preservedEnv === "object"
          ? Object.entries(preservedEnv).map(([key, value]) => ({ key, value }))
          : [];
    const seen = new Set(WIZARD_MANAGED_DEPLOY_KEYS);
    for (const item of entries) {
        if (!item || typeof item.key !== "string") continue;
        const key = item.key.trim();
        if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) continue;
        if (seen.has(key) || isSensitiveEnvKey(key)) continue;
        if (typeof item.value !== "string") continue;
        const value = item.value.trim();
        if (value && !/[\r\n]/.test(value)) {
            seen.add(key);
            lines.push(`${key}=${value}`);
        }
    }
    return `${lines.join("\n")}\n`;
}

/**
 * 简易内置 HTTP/HTTPS 请求（HTTPS 严格校验证书，绝不设置 rejectUnauthorized: false）。
 */
export function simpleHttpRequest({ method = "GET", url, headers = {}, timeoutMs = 15000 }) {
    return new Promise((resolve, reject) => {
        const parsed = new URL(url);
        const mod = parsed.protocol === "https:" ? https : http;
        const req = mod.request(
            parsed,
            {
                method,
                headers,
                timeout: timeoutMs,
                rejectUnauthorized: true,
            },
            (res) => {
                const chunks = [];
                res.on("data", (chunk) => chunks.push(chunk));
                res.on("end", () => {
                    const body = Buffer.concat(chunks).toString("utf8");
                    let json = null;
                    try {
                        json = body ? JSON.parse(body) : null;
                    } catch {
                        json = null;
                    }
                    resolve({
                        status: res.statusCode ?? 0,
                        headers: res.headers ?? {},
                        body,
                        json,
                    });
                });
            },
        );
        req.on("timeout", () => req.destroy(new Error(`请求超时（${timeoutMs}ms）`)));
        req.on("error", reject);
        req.end();
    });
}

/**
 * 实测外部 Gitea：HTTPS 证书校验、管理员权限、私有组织属性、本地 Basic Auth 令牌接口与 OCI Registry 连通性。
 */
export async function testExternalGitea(gitea, requestFn = simpleHttpRequest) {
    const started = Date.now();
    const finish = (ok, message, extra = {}) => ({
        ok,
        latencyMs: Math.max(0, Date.now() - started),
        message,
        ...extra,
    });

    const url = String(gitea.url ?? "")
        .trim()
        .replace(/\/+$/, "");
    if (!/^https?:\/\/[^\s]+$/.test(url)) {
        return finish(false, "Gitea 地址格式无效");
    }
    const isHttps = url.startsWith("https://");
    const authHeader = gitea.token
        ? `token ${gitea.token}`
        : `Basic ${Buffer.from(`${gitea.username}:${gitea.password}`).toString("base64")}`;

    try {
        const userRes = await requestFn({
            url: `${url}/api/v1/user`,
            headers: { Authorization: authHeader },
        });
        if (userRes.status !== 200 || !userRes.json) {
            return finish(false, `Gitea 管理员鉴权失败（HTTP ${userRes.status}）`);
        }
        if (userRes.json.is_admin !== true) {
            return finish(
                false,
                "提供的 Gitea 账号不是站点管理员（is_admin != true），无法管理应用仓库与机器人",
            );
        }

        const adminRes = await requestFn({
            url: `${url}/api/v1/admin/users?limit=1`,
            headers: { Authorization: authHeader },
        });
        if (adminRes.status !== 200) {
            return finish(
                false,
                `Gitea 管理员接口不可用（HTTP ${adminRes.status}）`,
            );
        }

        const orgRes = await requestFn({
            url: `${url}/api/v1/orgs/${encodeURIComponent(gitea.org)}`,
            headers: { Authorization: authHeader },
        });
        if (orgRes.status === 200) {
            if (!orgRes.json || orgRes.json.visibility !== "private") {
                return finish(
                    false,
                    `Gitea 平台专属组织 ${gitea.org} 必须是私有组织（visibility=private），当前=${orgRes.json?.visibility ?? "未知"}`,
                );
            }
        } else if (orgRes.status !== 404) {
            return finish(false, `查询 Gitea 专属组织失败（HTTP ${orgRes.status}）`);
        }

        let basicChecked = false;
        if (gitea.username && gitea.password) {
            const basicAuth = `Basic ${Buffer.from(`${gitea.username}:${gitea.password}`).toString("base64")}`;
            const tokRes = await requestFn({
                url: `${url}/api/v1/users/${encodeURIComponent(gitea.username)}/tokens`,
                headers: { Authorization: basicAuth },
            });
            if (tokRes.status !== 200) {
                return finish(
                    false,
                    `Gitea 本地账号 Basic Auth 令牌接口校验失败（HTTP ${tokRes.status}），请确认凭据正确且未关闭 Basic Auth`,
                );
            }
            basicChecked = true;
        }

        const regHost = normalizeRegistryHost(gitea.registryHost || new URL(url).host);
        const regScheme = isHttps ? "https" : "http";
        const ociRes = await requestFn({
            url: `${regScheme}://${regHost}/v2/`,
        });
        const ociHeaders = ociRes.headers ?? {};
        const hasOciHeader = Boolean(
            ociHeaders["docker-distribution-api-version"] ||
                ociHeaders["www-authenticate"],
        );
        if (
            (ociRes.status !== 200 && ociRes.status !== 401) ||
            (ociRes.status === 401 && !hasOciHeader)
        ) {
            return finish(
                false,
                `Gitea OCI 镜像仓 ${regHost} 响应异常（HTTP ${ociRes.status}），请确认已启用 Container Packages`,
            );
        }

        return finish(
            true,
            basicChecked
                ? `外部 Gitea 校验通过（${isHttps ? "严格 HTTPS 证书" : "内网 HTTP"}、管理员权限、私有组织、Basic Auth 令牌接口与 OCI 镜像仓均就绪）`
                : `外部 Gitea 校验通过（${isHttps ? "严格 HTTPS 证书" : "内网 HTTP"}、管理员权限、私有组织与 OCI 镜像仓均就绪）`,
            { basicChecked, orgExists: orgRes.status === 200 },
        );
    } catch (err) {
        return finish(
            false,
            `连接外部 Gitea 失败：${err instanceof Error ? err.message : String(err)}`,
        );
    }
}

/**
 * 核查 k3s registries.yaml 或 containerd certs.d 是否配置了内置 Gitea 镜像仓转发。
 */
export function checkK3sRegistryMirror({
    registriesYaml = "",
    certsHostsToml = "",
    registryHost,
    entryPort = 18790,
}) {
    const hostEsc = registryHost.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const inRegistriesYaml =
        new RegExp(`["']?${hostEsc}["']?\\s*:`, "m").test(registriesYaml) &&
        registriesYaml.includes(`127.0.0.1:${entryPort}`);
    const inCertsD = certsHostsToml.includes(`127.0.0.1:${entryPort}`);
    const configured = inRegistriesYaml || inCertsD;
    const snippet = `mirrors:\n  "${registryHost}":\n    endpoint:\n      - "http://127.0.0.1:${entryPort}"`;
    return {
        configured,
        inRegistriesYaml,
        inCertsD,
        registryHost,
        entryPort,
        snippet,
    };
}
