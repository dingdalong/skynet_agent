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

export function parsePort(raw, label, fallback) {
    if (raw === undefined || raw === null || String(raw).trim() === "") {
        if (fallback !== undefined) return fallback;
        throw new Error(`${label} 不能为空`);
    }
    const num = Number(String(raw).trim());
    if (!Number.isInteger(num) || num < 1 || num > 65535) {
        throw new Error(`${label} 必须是 1-65535 的整数`);
    }
    return num;
}

/**
 * 校验向导提交的部署配置。
 */
export function validateSetupInput(raw) {
    if (!raw || typeof raw !== "object") {
        throw new Error("缺少配置参数");
    }
    const deployMode = String(raw.deployMode ?? "local").trim();
    if (deployMode !== "local" && deployMode !== "external-local") {
        throw new Error(`不支持的部署模式：${deployMode}`);
    }
    const gatewayPort = parsePort(raw.gatewayPort, "Gateway 端口", 18787);
    const webClientPort = parsePort(raw.webClientPort, "Web 入口端口", 18788);
    const giteaRegistryEntryPort = parsePort(
        raw.giteaRegistryEntryPort,
        "内置 Gitea 镜像入口端口",
        18790,
    );
    const ports = new Set([gatewayPort, webClientPort]);
    if (ports.size !== 2) {
        throw new Error("Gateway 端口与 Web 入口端口不能相同");
    }
    if (deployMode === "local") {
        if (ports.has(giteaRegistryEntryPort)) {
            throw new Error("内置 Gitea 镜像入口端口不能与 Gateway/Web 端口冲突");
        }
        return {
            deployMode,
            gatewayPort,
            webClientPort,
            giteaRegistryEntryPort,
            mongo: null,
            gitea: null,
        };
    }

    const m = raw.mongo ?? {};
    const mongoHost = String(m.host ?? "").trim();
    if (!mongoHost) throw new Error("请填写外部 MongoDB 主机地址");
    if (/^mongodb\+srv:\/\//i.test(mongoHost) || /[\s\r\n]/.test(mongoHost)) {
        throw new Error(
            "第一层暂不支持 mongodb+srv:// 或含空白的连接串，请填写外部 MongoDB 主机名或 IP",
        );
    }
    const mongoPort = parsePort(m.port, "MongoDB 端口", 27017);
    const mongoAuthdb = String(m.authdb ?? "admin").trim() || "admin";
    const mongoName = String(m.name ?? "skynet_agent").trim() || "skynet_agent";
    const mongoUser = String(m.username ?? "").trim();
    const mongoPass = typeof m.password === "string" ? m.password : "";
    if (!mongoUser || !mongoPass) {
        throw new Error("外部 MongoDB 管理员用户名与密码均不能为空");
    }
    const mongoEgressCidrs = normalizeIpv4CidrList(
        m.egressCidrs,
        "外部 MongoDB 稳定 IP/CIDR",
    );

    const g = raw.gitea ?? {};
    const giteaUrl = String(g.url ?? "")
        .trim()
        .replace(/\/+$/, "");
    if (!/^https?:\/\/[^\s]+$/.test(giteaUrl)) {
        throw new Error("外部 Gitea 地址必须是合法的 https:// 或 http:// URL");
    }
    const isHttps = giteaUrl.startsWith("https://");
    const allowInsecureHttp = Boolean(g.allowInsecureHttp);
    if (!isHttps && !allowInsecureHttp) {
        throw new Error(
            "外部 Gitea 默认要求使用 HTTPS；若确属本地测试环境使用 HTTP，请显式勾选允许内网 HTTP 选项",
        );
    }
    const giteaInsecure = isHttps ? false : true;
    const giteaOrg = String(g.org ?? "").trim();
    if (!/^[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}$/.test(giteaOrg)) {
        throw new Error("Gitea 专属私有组织名无效");
    }
    let parsedUrl;
    try {
        parsedUrl = new URL(giteaUrl);
    } catch {
        throw new Error("外部 Gitea URL 解析失败");
    }
    const giteaRegistryHost = normalizeRegistryHost(
        g.registryHost || parsedUrl.host,
    );
    if (!giteaRegistryHost || /[\s/]/.test(giteaRegistryHost)) {
        throw new Error("Gitea OCI 镜像仓地址无效");
    }
    const giteaUser = String(g.username ?? "").trim();
    const giteaPass = typeof g.password === "string" ? g.password : "";
    const giteaToken = String(g.token ?? "").trim();
    const hasBasic = giteaUser.length > 0 || giteaPass.length > 0;
    if (hasBasic && (!giteaUser || !giteaPass)) {
        throw new Error("外部 Gitea 使用账号密码时，用户名与密码必须同时填写");
    }
    if (!hasBasic && !giteaToken) {
        throw new Error("请填写外部 Gitea 管理员账号密码或管理员 API 令牌");
    }
    const giteaEgressCidrs = normalizeIpv4CidrList(
        g.egressCidrs,
        "外部 Gitea 稳定 IP/CIDR",
    );

    return {
        deployMode,
        gatewayPort,
        webClientPort,
        giteaRegistryEntryPort,
        mongo: {
            host: mongoHost,
            port: mongoPort,
            authdb: mongoAuthdb,
            name: mongoName,
            username: mongoUser,
            password: mongoPass,
            egressCidrs: mongoEgressCidrs,
        },
        gitea: {
            url: giteaUrl,
            org: giteaOrg,
            registryHost: giteaRegistryHost,
            insecure: giteaInsecure,
            username: giteaUser,
            password: giteaPass,
            token: giteaToken,
            egressCidrs: giteaEgressCidrs,
        },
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
  businessAppCount: 0,
  businessAppIds: [],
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
  const appDocs = platDb.getCollection("app_center").find(
    { removed: { $ne: true }, _id: { $ne: "agent" } },
    { _id: 1 }
  ).toArray();
  out.businessAppIds = appDocs.map((d) => String(d._id));
  out.businessAppCount = out.businessAppIds.length;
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

export function parseDeployEnv(text) {
    const out = {};
    for (const line of String(text ?? "").split(/\r?\n/)) {
        const trimmed = line.trim();
        if (!trimmed || trimmed.startsWith("#")) continue;
        const eq = trimmed.indexOf("=");
        if (eq <= 0) continue;
        const key = trimmed.slice(0, eq).trim();
        const val = trimmed.slice(eq + 1).trim();
        if (/^[A-Za-z0-9_]+$/.test(key)) out[key] = val;
    }
    return out;
}

export const PRESERVED_EXTERNAL_ENV_KEYS = [
    "PUBLIC_ORIGIN",
    "REAL_IP_HEADER",
    "LOCAL_ENTRY_CIDR",
];

/**
 * 渲染 server/.deploy.env（仅存非机密部署拓扑与端口，绝不落盘密码或 Token）。
 * 重跑向导时无损保留已有的外网入口参数（PUBLIC_ORIGIN / REAL_IP_HEADER / LOCAL_ENTRY_CIDR）。
 */
export function renderDeployEnv(target, preservedEnv = {}) {
    const lines = [
        "# 由 ./server/setup-ui.sh 自动生成（请勿提交至 Git；机密凭据仅存入 K8s Secret）",
        `DEPLOY_MODE=${target.deployMode}`,
        `GATEWAY_PORT=${target.gatewayPort}`,
        `WEB_CLIENT_PORT=${target.webClientPort}`,
    ];
    if (target.deployMode === "local") {
        lines.push(`GITEA_REGISTRY_ENTRY_PORT=${target.giteaRegistryEntryPort}`);
    } else {
        lines.push(`MONGO_EGRESS_CIDRS=${target.mongo.egressCidrs.join(",")}`);
        lines.push(`GITEA_EGRESS_CIDRS=${target.gitea.egressCidrs.join(",")}`);
    }
    if (preservedEnv && typeof preservedEnv === "object") {
        for (const key of PRESERVED_EXTERNAL_ENV_KEYS) {
            const raw = preservedEnv[key];
            if (typeof raw === "string") {
                const value = raw.trim();
                if (value && !/[\r\n]/.test(value)) {
                    lines.push(`${key}=${value}`);
                }
            }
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
