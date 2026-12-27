import { receiver, sendGateway } from "./gateway-wire.mjs";
import { createServer } from "node:http";
import { WebSocketServer } from "ws";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { loadProtocol } from "./load-protocol.mjs";

const schema = await loadProtocol();
const messageHash = (name) => {
    let hash = 0x811c9dc5;
    for (const value of `skynet.agent.v1.${name}`)
        hash = Math.imul(hash ^ value.charCodeAt(0), 0x1000193) >>> 0;
    return hash;
};
const names = [
    "AppCenterListReq",
    "AppCenterClientPackageFileReq",
    "AppCenterReviewReq",
    "AppCenterOpenTestReq",
    "UserManagementSelfReq",
    "UserManagementListReq",
    "UserManagementRegistrationReq",
    "UserManagementSetRegistrationReq",
    "UserManagementCreateReq",
    "UserManagementSetPermissionsReq",
    "AppCenterSetReq",
    "AgentSnapshotReq",
    "AgentModelProviderGetReq",
    "AgentModelProviderSetReq",
    "AgentModelProviderFetchModelsReq",
    "AgentStorageUsageReq",
    "AgentStoragePolicyGetReq",
    "AgentStoragePolicySetReq",
    "AgentUsageSummaryReq",
    "AgentCustomSkillsListReq",
    "AgentCliAuthStatusReq",
    "AgentWorkflowProjectListReq",
    "AgentSessionHistoryReq",
    "AgentCloudProjectCreateReq",
    "AgentChatReq",
    "AgentMessageCancelReq",
    "AgentSessionModelSetReq",
    "AgentPreferenceSetReq",
];
const sha = (data) => createHash("sha256").update(data).digest("hex");
function clientPackage(
    id,
    version,
    origins,
    broken = false,
    startupDelayMs = 0,
) {
    const title = id === "calendar" ? "日历" : "损坏的包";
    const startupDelay =
        startupDelayMs > 0
            ? `const __skynetStart = Date.now(); while (Date.now() - __skynetStart < ${startupDelayMs}) {}\n`
            : "";
    const files = {
        "ui/index.html": Buffer.from(
            `<!doctype html><html class="cal-theme" data-cal="1" style="--cal-accent: rgb(18, 52, 86)"><head><meta charset="utf-8"><title>${title}</title><link rel="stylesheet" href="./style.css"><style>html.cal-theme h1 { color: var(--cal-accent); }</style></head><body style="padding-top: 12px"><h1>${title} ${version}</h1><button id="inc" type="button">计数 0</button><script defer src="./app.js"></script></body></html>`,
        ),
        "ui/style.css": Buffer.from(
            "body { margin: 16px; font-family: system-ui, sans-serif; }\n",
        ),
        "ui/app.js": Buffer.from(
            `(() => {
    window.addEventListener("load", () => {
        document.body.dataset.loaded = "yes";
    });
    document.addEventListener("DOMContentLoaded", () => {
        const transport = window.__skynetTransport;
        let snapshot = window.__skynetInitialSnapshot;
        let seq = 0;
        const render = () => {
            const count = snapshot?.state?.count ?? 0;
            const btn = document.getElementById("inc");
            if (btn) btn.textContent = "计数 " + count;
        };
        window.addEventListener("skynet:message", (event) => {
            if (event.detail?.kind === "snapshot") {
                snapshot = event.detail.value;
                render();
            }
        });
        document.getElementById("inc")?.addEventListener("click", () => {
            transport.postMessage({
                kind: "command",
                requestId: "r-" + ++seq,
                input: { name: "increment" },
            });
        });
        render();
        transport.postMessage({ kind: "view.ready", requestId: "ready", input: {} });
    });
})();\n`,
        ),
        "runtime.js": Buffer.from(
            startupDelay +
                "globalThis.SkynetApp = {initialState: () => ({count:0}), reduce: (s, c) => ({state:{count:s.count+1}, result:s.count+1})};",
        ),
        "large.bin": Buffer.alloc(525001, 42),
    };
    const permissions = ["storage", "network"];
    const manifest = {
        id,
        name: id === "calendar" ? "日历" : "损坏的包",
        version,
        schemaVersion: 1,
        stateVersion: 1,
        minimumHostVersion: 1,
        permissions,
        networkOrigins: origins,
        actions: {},
        files: Object.fromEntries(
            Object.entries(files).map(([path, data]) => [path, sha(data)]),
        ),
    };
    if (broken) manifest.files["runtime.js"] = "0".repeat(64);
    files["manifest.json"] = Buffer.from(JSON.stringify(manifest));
    const digest = sha(files["manifest.json"]);
    return {
        files,
        client: {
            version,
            build: digest.slice(0, 12),
            digest,
            permissions,
            network_origins: origins,
            description: "离线日历",
            size: Object.values(files).reduce((n, item) => n + item.length, 0),
        },
    };
}
const calendar = [
    clientPackage("calendar", "1.0.0", ["wss://calendar.example.test"]),
    clientPackage(
        "calendar",
        "1.0.1",
        ["wss://calendar.example.test", "wss://calendar-new.example.test"],
        false,
        350,
    ),
];
const broken = clientPackage("broken", "1.0.0", [], true);
const send = (socket, name, id, body) => {
    const type = schema.lookupType(`skynet.agent.v1.${name}`);
    const payload = type.encode(type.create(body)).finish();
    const app = name.startsWith("AppCenter")
        ? "app-center"
        : name.startsWith("UserManagement")
          ? "user-management"
          : "agent";
    const offset = 6 + app.length;
    const packet = Buffer.alloc(payload.length + offset + 4);
    packet[0] = id === 0 ? 3 : 2;
    packet[5] = app.length;
    packet.write(app, 6);
    packet.writeUInt32BE(id, 1);
    packet.writeUInt32BE(messageHash(name), offset);
    packet.set(payload, offset + 4);
    sendGateway(socket, packet);
};

export async function fixtureGateway({ port = 0, persistChats = false } = {}) {
    const httpServer = createServer();
    const server = new WebSocketServer({ noServer: true });
    const sessions = new Map();
    const savedChats = new Map();
    const requests = [];
    const forwardedRequests = [];
    let sharedCalendarVersion = 0;
    const webkitSteps = [];
    let storagePolicy = {
        limit_mib: 1024,
        default_limit_mib: 1024,
        overridden: false,
    };
    const FIXTURE_EFFORTS = ["low", "medium", "high", "xhigh", "max"];
    const fixtureTriggerTokens = (windowSize) => {
        const safe = windowSize > 0 ? windowSize : 128000;
        const reserve = Math.min(24000, Math.floor(safe * 0.3));
        return Math.max(1, Math.min(Math.floor(safe * 0.85), safe - reserve));
    };
    const publicFixtureModels = () =>
        (provider.providers ?? []).flatMap((entry) =>
            (entry.models ?? []).map((model) => ({
                id: `${entry.id}/${model.id}`,
                name: model.name,
                image_input: Boolean(model.image_input),
                context_window: model.context_window ?? 0,
                reasoning_efforts: [...(entry.reasoning_efforts ?? [])],
                provider_id: entry.id,
                provider_name: entry.name,
                model_id: model.id,
            })),
        );
    const resolveFixtureEffort = (modelId, preferred) => {
        const target = publicFixtureModels().find(
            (item) => item.id === modelId || item.model_id === modelId,
        );
        const supported = target?.reasoning_efforts ?? [];
        if (!supported.length) return "";
        if (preferred && supported.includes(preferred)) return preferred;
        const rank = (e) => FIXTURE_EFFORTS.indexOf(e);
        const targetRank =
            preferred && rank(preferred) >= 0 ? rank(preferred) : 1;
        return supported.reduce((best, item) =>
            Math.abs(rank(item) - targetRank) <
            Math.abs(rank(best) - targetRank)
                ? item
                : best,
        );
    };
    let defaultReasoningEffort = "medium";
    const supportedApiModes = [
        {
            id: "openai_responses",
            label: "OpenAI Responses",
            default_reasoning_efforts: [...FIXTURE_EFFORTS],
            url_hint:
                "支持 Responses API 的基础地址，请求时追加 /responses 与 /models。",
        },
    ];
    let provider = {
        revision: "fixture",
        providers: [
            {
                id: "fixture-provider",
                name: "Fixture 供应商",
                api_mode: "openai_responses",
                base_url: "http://localhost",
                api_key_configured: true,
                reasoning_efforts: [...FIXTURE_EFFORTS],
                models: [
                    {
                        id: "fixture",
                        name: "Fixture",
                        image_input: true,
                        context_window: 128000,
                    },
                    {
                        id: "fixture2",
                        name: "Fixture 2",
                        image_input: false,
                        context_window: 128000,
                    },
                ],
            },
        ],
        default_model_id: "fixture-provider/fixture",
        permission_model_id: "",
        supported_api_modes: supportedApiModes,
    };
    const activeSockets = new Map();
    const closeTokenSockets = (tokenValue) => {
        const list = activeSockets.get(tokenValue);
        if (!list) return;
        activeSockets.delete(tokenValue);
        for (const ws of list) ws.close(1008, "登录会话已过期，请重新登录");
    };
    const randomToken = () => randomBytes(32).toString("hex");
    const parseCookie = (header, name) => {
        if (!header) return undefined;
        for (const part of header.split(";")) {
            const index = part.indexOf("=");
            if (index <= 0) continue;
            if (part.slice(0, index).trim() === name)
                return part.slice(index + 1).trim();
        }
        return undefined;
    };
    const resolveCookieName = (hostHeader) => {
        if (typeof hostHeader !== "string" || !hostHeader.trim()) {
            return { ok: true, name: "skynet_session_v1" };
        }
        const trimmed = hostHeader.trim().toLowerCase();
        if (trimmed === "localhost") {
            return { ok: true, name: "skynet_session_v1_80" };
        }
        if (trimmed.startsWith("localhost:")) {
            const rawPort = trimmed.slice("localhost:".length);
            if (!/^[1-9][0-9]{0,4}$/.test(rawPort)) {
                return { ok: false, error: "请求 Host 端口无效" };
            }
            const portNum = Number(rawPort);
            if (!Number.isInteger(portNum) || portNum < 1 || portNum > 65535) {
                return { ok: false, error: "请求 Host 端口无效" };
            }
            return { ok: true, name: `skynet_session_v1_${portNum}` };
        }
        return { ok: true, name: "skynet_session_v1" };
    };
    const isHttpsRequest = (req) => {
        const raw = req.headers["x-forwarded-proto"];
        const value = Array.isArray(raw) ? raw.join(",") : String(raw ?? "");
        return /(?:^|[,\s])https\s*$/i.test(value);
    };
    const buildCookie = (name, value, maxAge, secure) => {
        const parts = [
            `${name}=${value}`,
            "Path=/",
            "HttpOnly",
            "SameSite=Strict",
        ];
        if (secure) parts.push("Secure");
        if (maxAge !== undefined) parts.push(`Max-Age=${maxAge}`);
        return parts.join("; ");
    };
    const readJson = async (req) => {
        const chunks = [];
        for await (const chunk of req) chunks.push(chunk);
        if (!chunks.length) return {};
        return JSON.parse(Buffer.concat(chunks).toString("utf8"));
    };
    const sendJson = (res, status, payload, setCookie) => {
        const headers = {
            "content-type": "application/json; charset=utf-8",
            "cache-control": "no-store",
        };
        if (setCookie) headers["set-cookie"] = setCookie;
        res.writeHead(status, headers);
        res.end(JSON.stringify(payload));
    };

    const fixtureBlobs = new Map();
    const agentFiles = new Map();
    const agentDirs = new Set();
    const agentHttpLog = {
        uploads: [],
        downloads: [],
        deletes: [],
        archives: [],
    };
    let appHttpActive = 0;
    let appHttpPeak = 0;
    let failNextPreviewStatus = null;

    const sniffImageMime = (buf) => {
        if (
            buf.length >= 8 &&
            buf[0] === 0x89 &&
            buf[1] === 0x50 &&
            buf[2] === 0x4e &&
            buf[3] === 0x47
        )
            return "image/png";
        if (
            buf.length >= 3 &&
            buf[0] === 0xff &&
            buf[1] === 0xd8 &&
            buf[2] === 0xff
        )
            return "image/jpeg";
        if (
            buf.length >= 6 &&
            (buf.subarray(0, 6).toString("ascii") === "GIF87a" ||
                buf.subarray(0, 6).toString("ascii") === "GIF89a")
        )
            return "image/gif";
        if (
            buf.length >= 12 &&
            buf.subarray(0, 4).toString("ascii") === "RIFF" &&
            buf.subarray(8, 12).toString("ascii") === "WEBP"
        )
            return "image/webp";
        return null;
    };

    httpServer.on("request", async (req, res) => {
        const parsedUrl = new URL(req.url ?? "/", "http://127.0.0.1");
        const path = parsedUrl.pathname;
        if (!path.startsWith("/fixture/")) {
            forwardedRequests.push({
                method: req.method ?? "GET",
                path,
                host: req.headers.host ?? "",
                xForwardedProto: req.headers["x-forwarded-proto"] ?? "",
                origin: req.headers.origin ?? "",
                isUpgrade: false,
                hasAuthorization: typeof req.headers.authorization === "string",
            });
        }
        if (path === "/fixture/forwarded" && req.method === "GET") {
            sendJson(res, 200, {
                count: forwardedRequests.length,
                items: forwardedRequests,
            });
            return;
        }
        if (path === "/fixture/advance" && req.method === "POST") {
            const step = webkitSteps.shift();
            if (!step) {
                sendJson(res, 409, { ok: false, message: "No pending step" });
                return;
            }
            step();
            sendJson(res, 200, { ok: true });
            return;
        }
        if (path === "/fixture/requests" && req.method === "GET") {
            const filterName = parsedUrl.searchParams.get("name");
            const items = filterName
                ? requests.filter((entry) => entry.name === filterName)
                : requests;
            sendJson(res, 200, { count: items.length, items });
            return;
        }
        if (
            path === "/fixture/push-permissions-changed" &&
            req.method === "POST"
        ) {
            let sent = 0;
            for (const client of server.clients) {
                if (client.readyState !== client.OPEN) continue;
                const role = client._skynetFixtureRole ?? "user";
                send(client, "UserManagementChangedNtf", 0, {
                    system_role: role,
                });
                sent += 1;
            }
            sendJson(res, 200, { ok: true, sent });
            return;
        }
        if (path.startsWith("/apps/")) {
            const parts = path.match(/^\/apps\/([^/]+)(\/.*)$/);
            if (!parts) {
                sendJson(res, 404, { error: "无效路径" });
                return;
            }
            const method = req.method ?? "GET";
            const mutating =
                method === "POST" || method === "PUT" || method === "DELETE";
            if (mutating && req.headers["x-skynet-auth"] !== "1") {
                sendJson(res, 403, { error: "缺少认证请求头" });
                return;
            }
            const bearerMatch =
                typeof req.headers.authorization === "string"
                    ? req.headers.authorization.match(/^\s*Bearer\s+(\S+)\s*$/i)
                    : null;
            let tokenValue = bearerMatch?.[1];
            if (!bearerMatch) {
                const resolvedCookie = resolveCookieName(req.headers.host);
                if (!resolvedCookie.ok) {
                    sendJson(res, 400, { error: resolvedCookie.error });
                    return;
                }
                tokenValue = parseCookie(
                    req.headers.cookie,
                    resolvedCookie.name,
                );
            }
            if (
                !tokenValue ||
                !sessions.has(tokenValue) ||
                !activeSockets.get(tokenValue)?.size
            ) {
                sendJson(res, 401, { error: "登录会话已过期，请重新登录" });
                return;
            }
            if (!bearerMatch && method === "GET") {
                if (req.headers["sec-fetch-site"] !== "same-origin") {
                    sendJson(res, 403, {
                        error: "拒绝非同源的 Cookie GET 请求",
                    });
                    return;
                }
            }
            const subpath = parts[2];
            appHttpActive += 1;
            appHttpPeak = Math.max(appHttpPeak, appHttpActive);
            try {
                if (subpath === "/http-fixture/slow" && method === "GET") {
                    const delay = Math.min(
                        500,
                        Number(parsedUrl.searchParams.get("ms") ?? 80),
                    );
                    await new Promise((r) => setTimeout(r, delay));
                    sendJson(res, 200, {
                        ok: true,
                        peak: appHttpPeak,
                        active: appHttpActive,
                    });
                    return;
                }
                if (subpath === "/http-fixture/upload" && method === "POST") {
                    const chunks = [];
                    for await (const chunk of req) chunks.push(chunk);
                    const data = Buffer.concat(chunks);
                    const key = parsedUrl.searchParams.get("key") ?? "default";
                    fixtureBlobs.set(key, data);
                    sendJson(res, 201, {
                        key,
                        size: data.length,
                        sha256: sha(data),
                        contentType: req.headers["content-type"] ?? "",
                    });
                    return;
                }
                if (subpath === "/http-fixture/download" && method === "GET") {
                    const key = parsedUrl.searchParams.get("key") ?? "default";
                    const data = fixtureBlobs.get(key);
                    if (!data) {
                        sendJson(res, 404, { error: "文件不存在" });
                        return;
                    }
                    res.writeHead(200, {
                        "content-type": "application/octet-stream",
                        "content-length": String(data.length),
                        "x-content-type-options": "nosniff",
                    });
                    res.end(data);
                    return;
                }
                if (subpath === "/http-fixture/asset" && method === "GET") {
                    const kind = parsedUrl.searchParams.get("kind") ?? "png";
                    if (kind === "svg") {
                        const svg = Buffer.from(
                            "<svg xmlns='http://www.w3.org/2000/svg'/>",
                        );
                        res.writeHead(200, {
                            "content-type": "image/svg+xml",
                            "content-length": String(svg.length),
                        });
                        res.end(svg);
                        return;
                    }
                    const png = Buffer.from(
                        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
                        "base64",
                    );
                    res.writeHead(200, {
                        "content-type": "image/png",
                        "content-length": String(png.length),
                    });
                    res.end(png);
                    return;
                }
                if (subpath === "/files" && method === "GET") {
                    const projectId =
                        parsedUrl.searchParams.get("project_id") ?? "";
                    const relDir = (
                        parsedUrl.searchParams.get("path") ?? ""
                    ).replace(/^\/+|\/+$/g, "");
                    const prefix = `${projectId}::`;
                    const byName = new Map();
                    for (const key of agentDirs) {
                        if (!key.startsWith(prefix)) continue;
                        const p = key.slice(prefix.length);
                        const parent = p.includes("/")
                            ? p.slice(0, p.lastIndexOf("/"))
                            : "";
                        if (parent !== relDir) continue;
                        const name = p.includes("/")
                            ? p.slice(p.lastIndexOf("/") + 1)
                            : p;
                        byName.set(name, {
                            name,
                            path: p,
                            kind: "dir",
                            size_bytes: 0,
                            mtime: Math.floor(Date.now() / 1000),
                        });
                    }
                    for (const [key, entry] of agentFiles.entries()) {
                        if (!key.startsWith(prefix)) continue;
                        const p = entry.path;
                        const parent = p.includes("/")
                            ? p.slice(0, p.lastIndexOf("/"))
                            : "";
                        if (parent !== relDir) {
                            if (
                                relDir === "" &&
                                p.includes("/") &&
                                !byName.has(p.split("/")[0])
                            ) {
                                const top = p.split("/")[0];
                                byName.set(top, {
                                    name: top,
                                    path: top,
                                    kind: "dir",
                                    size_bytes: 0,
                                    mtime: Math.floor(Date.now() / 1000),
                                });
                            }
                            continue;
                        }
                        byName.set(entry.name, {
                            name: entry.name,
                            path: entry.path,
                            kind: "file",
                            size_bytes: entry.size_bytes,
                            mtime: Math.floor(Date.now() / 1000),
                        });
                    }
                    const entries = [...byName.values()].sort((a, b) => {
                        if ((a.kind === "dir") !== (b.kind === "dir")) {
                            return a.kind === "dir" ? -1 : 1;
                        }
                        return a.name.localeCompare(b.name);
                    });
                    sendJson(res, 200, {
                        project_id: projectId,
                        path: relDir,
                        entries,
                        truncated: false,
                    });
                    return;
                }
                if (subpath === "/files/mkdir" && method === "POST") {
                    const chunks = [];
                    for await (const chunk of req) chunks.push(chunk);
                    const projectId =
                        parsedUrl.searchParams.get("project_id") ?? "";
                    let payload = {};
                    try {
                        payload = JSON.parse(
                            Buffer.concat(chunks).toString("utf8"),
                        );
                    } catch {
                        sendJson(res, 400, { error: "无效 JSON" });
                        return;
                    }
                    const dir = String(payload.dir ?? "").replace(
                        /^\/+|\/+$/g,
                        "",
                    );
                    const name = String(payload.name ?? "").trim();
                    if (!name || name.includes("/") || name === "..") {
                        sendJson(res, 400, { error: "目录名无效" });
                        return;
                    }
                    const relPath = dir ? `${dir}/${name}` : name;
                    const key = `${projectId}::${relPath}`;
                    if (agentDirs.has(key) || agentFiles.has(key)) {
                        sendJson(res, 409, { error: "目标目录或文件已存在" });
                        return;
                    }
                    agentDirs.add(key);
                    sendJson(res, 201, {
                        created: true,
                        name,
                        path: relPath,
                    });
                    return;
                }
                if (subpath === "/files/upload" && method === "POST") {
                    const chunks = [];
                    for await (const chunk of req) chunks.push(chunk);
                    const data = Buffer.concat(chunks);
                    const projectId =
                        parsedUrl.searchParams.get("project_id") ?? "";
                    const scope =
                        parsedUrl.searchParams.get("scope") ?? "project";
                    const filename =
                        parsedUrl.searchParams.get("filename") || "attachment";
                    const dir = parsedUrl.searchParams.get("dir") || "";
                    const overwrite =
                        parsedUrl.searchParams.get("overwrite") === "1";
                    const imgMime = sniffImageMime(data);
                    const kind = imgMime ? "image" : "file";
                    const mimeType = imgMime ?? "application/octet-stream";
                    const relPath =
                        scope === "attachment"
                            ? `.skynet-attachments/${randomBytes(16).toString("hex")}-${filename}`
                            : dir
                              ? `${dir}/${filename}`
                              : filename;
                    const fileKey = `${projectId}::${relPath}`;
                    if (
                        scope === "project" &&
                        !overwrite &&
                        agentFiles.has(fileKey)
                    ) {
                        sendJson(res, 409, { error: "目标文件已存在" });
                        return;
                    }
                    const entry = {
                        name: filename,
                        path: relPath,
                        kind,
                        mime_type: mimeType,
                        size_bytes: data.length,
                        data,
                    };
                    agentFiles.set(fileKey, entry);
                    agentHttpLog.uploads.push({
                        projectId,
                        scope,
                        overwrite,
                        name: filename,
                        path: relPath,
                        kind,
                        mime_type: mimeType,
                        size_bytes: data.length,
                    });
                    sendJson(res, 201, {
                        name: entry.name,
                        path: entry.path,
                        kind: entry.kind,
                        mime_type: entry.mime_type,
                        size_bytes: entry.size_bytes,
                    });
                    return;
                }
                if (subpath === "/files/archive" && method === "GET") {
                    const projectId =
                        parsedUrl.searchParams.get("project_id") ?? "";
                    const relDir = (
                        parsedUrl.searchParams.get("path") ?? ""
                    ).replace(/^\/+|\/+$/g, "");
                    const base = relDir
                        ? relDir.split("/").pop() || "archive"
                        : "project";
                    const payload = Buffer.from(
                        "1f8b080000000000000303000000000000000000",
                        "hex",
                    );
                    agentHttpLog.archives.push({ projectId, path: relDir });
                    res.writeHead(200, {
                        "content-type": "application/gzip",
                        "content-disposition": `attachment; filename="${base.replace(/[^A-Za-z0-9._-]/g, "_")}.tar.gz"`,
                        "x-content-type-options": "nosniff",
                        "cache-control": "private, no-store",
                        "content-security-policy": "sandbox",
                    });
                    res.end(payload);
                    return;
                }
                if (subpath === "/files/content" && method === "GET") {
                    const projectId =
                        parsedUrl.searchParams.get("project_id") ?? "";
                    const relPath = parsedUrl.searchParams.get("path") ?? "";
                    const mode =
                        parsedUrl.searchParams.get("mode") ?? "download";
                    if (mode === "preview" && failNextPreviewStatus !== null) {
                        const failCode = failNextPreviewStatus;
                        failNextPreviewStatus = null;
                        sendJson(res, failCode, {
                            error:
                                failCode === 429
                                    ? "并发文件传输数已达上限，请稍后重试"
                                    : "资源暂时不可用",
                        });
                        return;
                    }
                    const entry = agentFiles.get(`${projectId}::${relPath}`);
                    if (!entry) {
                        sendJson(res, 404, { error: "目标文件或目录不存在" });
                        return;
                    }
                    const headers = {
                        "x-content-type-options": "nosniff",
                        "cache-control": "private, no-store",
                        "content-security-policy": "sandbox",
                        "content-length": String(entry.data.length),
                    };
                    if (mode === "preview") {
                        headers["content-type"] =
                            entry.kind === "image"
                                ? entry.mime_type
                                : "text/plain; charset=utf-8";
                    } else {
                        headers["content-type"] = "application/octet-stream";
                        headers["content-disposition"] =
                            `attachment; filename="${entry.name.replace(/[^A-Za-z0-9._-]/g, "_")}"`;
                        agentHttpLog.downloads.push({
                            projectId,
                            path: relPath,
                            name: entry.name,
                        });
                    }
                    res.writeHead(200, headers);
                    res.end(entry.data);
                    return;
                }
                if (subpath === "/files" && method === "DELETE") {
                    const projectId =
                        parsedUrl.searchParams.get("project_id") ?? "";
                    const relPath = parsedUrl.searchParams.get("path") ?? "";
                    const key = `${projectId}::${relPath}`;
                    if (agentDirs.has(key)) {
                        const childPrefix = `${projectId}::${relPath}/`;
                        const hasChild =
                            [...agentFiles.keys()].some((k) =>
                                k.startsWith(childPrefix),
                            ) ||
                            [...agentDirs].some((k) =>
                                k.startsWith(childPrefix),
                            );
                        if (hasChild) {
                            sendJson(res, 409, {
                                error: "目录非空，请先删除目录内文件",
                            });
                            return;
                        }
                        agentDirs.delete(key);
                        agentHttpLog.deletes.push({ projectId, path: relPath });
                        sendJson(res, 200, { deleted: true, path: relPath });
                        return;
                    }
                    agentFiles.delete(key);
                    agentHttpLog.deletes.push({ projectId, path: relPath });
                    sendJson(res, 200, { deleted: true, path: relPath });
                    return;
                }
                sendJson(res, 404, { error: "未知路由" });
            } finally {
                appHttpActive -= 1;
            }
            return;
        }
        if (
            ![
                "/auth/status",
                "/auth/login",
                "/auth/register",
                "/auth/resume",
                "/auth/logout",
            ].includes(path)
        ) {
            res.writeHead(404);
            res.end();
            return;
        }
        if (req.method !== "POST") {
            sendJson(res, 405, {
                ok: false,
                state: "rejected",
                message: "仅支持 POST 请求",
            });
            return;
        }
        if (req.headers["x-skynet-auth"] !== "1") {
            sendJson(res, 403, {
                ok: false,
                state: "rejected",
                message: "缺少认证请求头",
            });
            return;
        }
        const bearerMatch =
            typeof req.headers.authorization === "string"
                ? req.headers.authorization.match(/^\s*Bearer\s+(\S+)\s*$/i)
                : null;
        const bearerToken = bearerMatch?.[1];
        const isBearer =
            req.headers["x-skynet-auth-mode"] === "bearer" ||
            bearerToken !== undefined;
        if (path === "/auth/status") {
            sendJson(res, 200, { ok: true, status: "open" });
            return;
        }
        let cookieName = "skynet_session_v1";
        if (!isBearer) {
            const resolvedCookie = resolveCookieName(req.headers.host);
            if (!resolvedCookie.ok) {
                sendJson(res, 400, {
                    ok: false,
                    state: "rejected",
                    message: resolvedCookie.error,
                });
                return;
            }
            cookieName = resolvedCookie.name;
        }
        const secureCookie = isHttpsRequest(req);
        const tokenValue = isBearer
            ? bearerToken
            : parseCookie(req.headers.cookie, cookieName);
        if (path === "/auth/logout") {
            if (tokenValue) {
                sessions.delete(tokenValue);
                closeTokenSockets(tokenValue);
            }
            sendJson(
                res,
                200,
                { ok: true },
                isBearer
                    ? undefined
                    : buildCookie(cookieName, "", 0, secureCookie),
            );
            return;
        }
        if (path === "/auth/resume") {
            if (!tokenValue) {
                sendJson(res, 200, { ok: false, state: "none" });
                return;
            }
            const existing = sessions.get(tokenValue);
            if (!existing) {
                sendJson(
                    res,
                    200,
                    {
                        ok: false,
                        state: "rejected",
                        message: "登录会话已过期，请重新登录",
                    },
                    isBearer
                        ? undefined
                        : buildCookie(cookieName, "", 0, secureCookie),
                );
                return;
            }
            existing.resumed = true;
            sendJson(res, 200, {
                ok: true,
                username: existing.username,
                user_id: existing.userId,
                gateway_version: "1.5.0",
            });
            return;
        }
        let body;
        try {
            body = await readJson(req);
        } catch {
            sendJson(res, 400, {
                ok: false,
                state: "rejected",
                message: "请求格式无效",
            });
            return;
        }
        const username =
            typeof body.username === "string" ? body.username.trim() : "";
        const password = body.password;
        if (!username || password !== "native-fixture-password") {
            sendJson(res, 200, {
                ok: false,
                state: "rejected",
                message: "用户名或密码不正确",
            });
            return;
        }
        const userId =
            username === "native-agent" ? "native" : "user-" + username;
        const persistent = body.remember_me === true;
        const nextToken = randomToken();
        sessions.set(nextToken, {
            username,
            userId,
            persistent,
            resumed: false,
        });
        const payload = {
            ok: true,
            username,
            user_id: userId,
            gateway_version: "1.5.0",
        };
        if (isBearer) payload.token = nextToken;
        sendJson(
            res,
            200,
            payload,
            isBearer
                ? undefined
                : buildCookie(
                      cookieName,
                      nextToken,
                      persistent ? 604800 : undefined,
                      secureCookie,
                  ),
        );
    });

    httpServer.on("upgrade", (request, socket, head) => {
        const path = (request.url ?? "").split("?")[0];
        forwardedRequests.push({
            method: request.method ?? "GET",
            path,
            host: request.headers.host ?? "",
            xForwardedProto: request.headers["x-forwarded-proto"] ?? "",
            origin: request.headers.origin ?? "",
            isUpgrade: true,
            hasAuthorization: typeof request.headers.authorization === "string",
        });
        if (path === "/agent") {
            const bearerMatch =
                typeof request.headers.authorization === "string"
                    ? request.headers.authorization.match(
                          /^\s*Bearer\s+(\S+)\s*$/i,
                      )
                    : null;
            let tokenValue = bearerMatch?.[1];
            if (!bearerMatch) {
                const resolvedCookie = resolveCookieName(request.headers.host);
                if (!resolvedCookie.ok) {
                    socket.write(
                        "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                    socket.destroy();
                    return;
                }
                tokenValue = parseCookie(
                    request.headers.cookie,
                    resolvedCookie.name,
                );
            }
            const session = tokenValue ? sessions.get(tokenValue) : undefined;
            if (!session) {
                socket.write(
                    "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                );
                socket.destroy();
                return;
            }
            server.handleUpgrade(request, socket, head, (ws) => {
                server.emit("connection", ws, request, {
                    token: tokenValue,
                    session,
                });
            });
            return;
        }
        server.handleUpgrade(request, socket, head, (ws) => {
            server.emit("connection", ws, request, null);
        });
    });

    await new Promise((resolve, reject) => {
        httpServer.once("listening", resolve);
        httpServer.once("error", reject);
        httpServer.listen(port, "127.0.0.1");
    });
    server.on("connection", (socket, _request, auth) => {
        const receive = receiver();
        let administrator = false;
        let agentEnabled = true;
        let calendarVersion = 0;
        let viewerRole = "user";
        let registrationOpen = true;
        let conflictInjected = false;
        let uncertainInjected = false;
        const fixtureAccounts = [
            {
                user_id: "user-permissions-super",
                username: "permissions-super",
                system_role: "super_admin",
                app_admin_ids: ["app-center"],
            },
            {
                user_id: "u-target",
                username: "skynet-test-user",
                system_role: "user",
                app_admin_ids: ["app-center"],
            },
            {
                user_id: "u-ops",
                username: "ops-admin",
                system_role: "admin",
                app_admin_ids: ["agent"],
            },
            {
                user_id: "u-conflict",
                username: "conflict-user",
                system_role: "user",
                app_admin_ids: ["app-center"],
            },
            {
                user_id: "u-uncertain",
                username: "uncertain-user",
                system_role: "user",
                app_admin_ids: [],
            },
        ];
        const normalizeIds = (ids) =>
            [
                ...new Set(
                    (ids ?? []).map((id) => String(id).trim()).filter(Boolean),
                ),
            ].sort();
        const sameIdSet = (left, right) => {
            const a = normalizeIds(left);
            const b = normalizeIds(right);
            return a.length === b.length && a.every((v, idx) => v === b[idx]);
        };
        const id = randomUUID();
        const snapshot = {
            username: "native-agent",
            user_id: "native",
            chat_sessions: [],
            projects: [
                {
                    id: "project/native-fixture",
                    cloud_project: "原生验收项目",
                    display_name: "原生验收项目",
                    pinned: false,
                    removed: false,
                },
            ],
        };
        if (auth) {
            let group = activeSockets.get(auth.token);
            if (!group) {
                group = new Set();
                activeSockets.set(auth.token, group);
            }
            group.add(socket);
            socket.once("close", () => group.delete(socket));
            administrator =
                auth.session.username === "app-center-test" ||
                auth.session.username === "app-center-polish";
            if (auth.session.username === "permissions-super") {
                viewerRole = "super_admin";
            } else if (auth.session.username === "permissions-admin") {
                viewerRole = "admin";
            }
            socket._skynetFixtureRole = viewerRole;
            snapshot.username = auth.session.username;
            snapshot.user_id = auth.session.userId;
            if (persistChats)
                snapshot.chat_sessions =
                    savedChats.get(auth.session.username) ?? [];
            if (auth.session.username === "fragment-history") {
                snapshot.chat_sessions.push({
                    model_id: "fixture-provider/fixture",
                    cloud_project: "原生验收项目",
                    session: {
                        id: "wire-history-fixture",
                        title: "大消息验收",
                        revision: 1,
                        messages: [
                            ...Array.from({ length: 29 }, (_, i) => ({
                                id: "history-" + i,
                                role: 1,
                                status: 2,
                                content: "历史记录 " + i,
                            })),
                            {
                                id: "a",
                                role: 2,
                                status: 2,
                                content: "已记住代号青舟17。",
                                reasoning: [
                                    {
                                        id: "block",
                                        status: "completed",
                                        text: "x".repeat(180_000),
                                    },
                                ],
                            },
                        ],
                    },
                });
            }
            requests.push({
                name: "Upgrade",
                connectionId: id,
                resumed: auth.session.resumed === true,
            });
        }
        socket.on("message", (data, binary) => {
            if (!binary) {
                socket.send(id);
                return;
            }
            data = receive(data);
            if (!data) return;
            const name =
                data.length >= 10 + data[5] &&
                names.find(
                    (name) =>
                        data.readUInt32BE(6 + data[5]) === messageHash(name),
                );
            if (!name) {
                socket.send(data);
                return;
            }
            const requestId = data.readUInt32BE(1);
            const request = schema
                .lookupType(`skynet.agent.v1.${name}`)
                .decode(data.subarray(10 + data[5]));
            requests.push({
                name,
                connectionId: id,
                resumed: auth?.session?.resumed === true,
                ...(name === "UserManagementSetPermissionsReq"
                    ? {
                          user_id: request.user_id,
                          system_role: request.system_role,
                          app_admin_changes: (
                              request.app_admin_changes ?? []
                          ).map((item) => ({
                              app_id: item.app_id,
                              enabled: item.enabled,
                          })),
                      }
                    : {}),
            });
            if (name === "UserManagementSelfReq") {
                send(socket, "UserManagementSelfRes", requestId, {
                    ret: 1,
                    system_role: viewerRole,
                });
                return;
            }
            if (name === "UserManagementRegistrationReq") {
                if (viewerRole !== "super_admin") {
                    send(socket, "UserManagementRegistrationRes", requestId, {
                        ret: 2,
                        error: { message: "需要超级管理员权限" },
                    });
                    return;
                }
                send(socket, "UserManagementRegistrationRes", requestId, {
                    ret: 1,
                    enabled: registrationOpen,
                });
                return;
            }
            if (name === "UserManagementSetRegistrationReq") {
                if (viewerRole !== "super_admin") {
                    send(
                        socket,
                        "UserManagementSetRegistrationRes",
                        requestId,
                        {
                            ret: 2,
                            error: { message: "需要超级管理员权限" },
                        },
                    );
                    return;
                }
                registrationOpen = request.enabled === true;
                send(socket, "UserManagementSetRegistrationRes", requestId, {
                    ret: 1,
                    enabled: registrationOpen,
                });
                return;
            }
            if (name === "UserManagementListReq") {
                if (viewerRole !== "super_admin" && viewerRole !== "admin") {
                    send(socket, "UserManagementListRes", requestId, {
                        ret: 2,
                        error: { message: "需要系统管理员权限" },
                    });
                    return;
                }
                const visible =
                    viewerRole === "super_admin"
                        ? fixtureAccounts
                        : fixtureAccounts.filter(
                              (acc) => acc.system_role === "user",
                          );
                send(socket, "UserManagementListRes", requestId, {
                    ret: 1,
                    accounts: visible.map((acc) => ({
                        user_id: acc.user_id,
                        username: acc.username,
                        system_role: acc.system_role,
                        app_admin_ids: normalizeIds(acc.app_admin_ids),
                    })),
                    after: "",
                });
                return;
            }
            if (name === "UserManagementCreateReq") {
                if (viewerRole !== "super_admin" && viewerRole !== "admin") {
                    send(socket, "UserManagementCreateRes", requestId, {
                        ret: 2,
                        error: { message: "需要系统管理员权限" },
                    });
                    return;
                }
                const created = {
                    user_id: "u-" + randomUUID().slice(0, 8),
                    username: String(request.username ?? "").trim(),
                    system_role: "user",
                    app_admin_ids: [],
                };
                fixtureAccounts.push(created);
                send(socket, "UserManagementCreateRes", requestId, {
                    ret: 1,
                    account: created,
                });
                return;
            }
            if (name === "UserManagementSetPermissionsReq") {
                if (viewerRole !== "super_admin" && viewerRole !== "admin") {
                    send(socket, "UserManagementSetPermissionsRes", requestId, {
                        ret: 2,
                        error: { message: "需要系统管理员权限" },
                    });
                    return;
                }
                const target = fixtureAccounts.find(
                    (acc) => acc.user_id === request.user_id,
                );
                if (!target) {
                    send(socket, "UserManagementSetPermissionsRes", requestId, {
                        ret: 2,
                        error: { message: "目标账号不存在" },
                    });
                    return;
                }
                if (viewerRole === "admin") {
                    if (request.role_change === "system_role") {
                        send(
                            socket,
                            "UserManagementSetPermissionsRes",
                            requestId,
                            {
                                ret: 2,
                                error: { message: "需要超级管理员权限" },
                            },
                        );
                        return;
                    }
                    if (target.system_role !== "user") {
                        send(
                            socket,
                            "UserManagementSetPermissionsRes",
                            requestId,
                            {
                                ret: 2,
                                error: { message: "账号不可管理" },
                            },
                        );
                        return;
                    }
                }
                if (target.user_id === "u-conflict" && !conflictInjected) {
                    conflictInjected = true;
                    target.app_admin_ids = ["app-center", "agent"];
                    send(socket, "UserManagementSetPermissionsRes", requestId, {
                        ret: 2,
                        error: {
                            message:
                                "权限已被他人更新，请先加载最新权限后再核对保存",
                        },
                    });
                    return;
                }
                if (
                    target.system_role !== request.expected_system_role ||
                    !sameIdSet(
                        target.app_admin_ids,
                        request.expected_app_admin_ids,
                    )
                ) {
                    send(socket, "UserManagementSetPermissionsRes", requestId, {
                        ret: 2,
                        error: {
                            message:
                                "权限已被他人更新，请先加载最新权限后再核对保存",
                        },
                    });
                    return;
                }
                const nextRole =
                    request.role_change === "system_role"
                        ? request.system_role
                        : target.system_role;
                if (
                    target.system_role === "super_admin" &&
                    nextRole !== "super_admin" &&
                    fixtureAccounts.filter(
                        (acc) => acc.system_role === "super_admin",
                    ).length <= 1
                ) {
                    send(socket, "UserManagementSetPermissionsRes", requestId, {
                        ret: 2,
                        error: { message: "系统至少需要保留一名超级管理员" },
                    });
                    return;
                }
                const nextApps = new Set(normalizeIds(target.app_admin_ids));
                for (const change of request.app_admin_changes ?? []) {
                    if (change.enabled) nextApps.add(change.app_id);
                    else nextApps.delete(change.app_id);
                }
                target.system_role = nextRole;
                target.app_admin_ids = normalizeIds([...nextApps]);
                if (target.user_id === "u-uncertain" && !uncertainInjected) {
                    uncertainInjected = true;
                    send(socket, "UserManagementSetPermissionsRes", requestId, {
                        ret: 2,
                        error: {
                            message:
                                "权限保存结果待确认，请刷新核对最新权限后再试",
                        },
                    });
                    return;
                }
                send(socket, "UserManagementSetPermissionsRes", requestId, {
                    ret: 1,
                    account: {
                        user_id: target.user_id,
                        username: target.username,
                        system_role: target.system_role,
                        app_admin_ids: [...target.app_admin_ids],
                    },
                });
                return;
            }
            if (name === "AppCenterListReq") {
                if (snapshot.username === "app-center-polish") {
                    const catalog = Array.from({ length: 26 }, (_, idx) => {
                        const n = idx + 1;
                        const id = `app-${String(n).padStart(2, "0")}`;
                        return {
                            app_id: id,
                            name: `扩展应用 ${n}`,
                            online: true,
                            version: "1.2.0",
                            client: {
                                version: "1.2.0",
                                build: `b${n}`,
                                digest: `sha256:${id}`,
                                size: 42_000 + n * 100,
                                description: `用于验证扩展应用 ${n} 的单次简介展示与分页返回。`,
                                permissions: ["storage"],
                                network_origins: [],
                            },
                        };
                    });
                    const services = Array.from({ length: 26 }, (_, idx) => {
                        const n = idx + 1;
                        const id = `svc-${String(n).padStart(2, "0")}`;
                        return {
                            app_id: id,
                            name: `服务 ${n}`,
                            approved: {
                                request_id: `req-${n}`,
                                name: `服务 ${n}`,
                                image: `skynet/${id}:1.0.0`,
                                image_id: `sha256:${id}`,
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
                                            secret: false,
                                            required: false,
                                        },
                                    ],
                                },
                            },
                            settings: [
                                {
                                    key: "APP_INSTANCES",
                                    value: "2",
                                    configured: true,
                                },
                            ],
                            can_set_enabled: true,
                            enabled: true,
                            desired: true,
                            instances: 2,
                        };
                    });
                    send(socket, "AppCenterListRes", requestId, {
                        ret: 1,
                        catalog,
                        administrator: true,
                        services,
                    });
                    return;
                }
                send(socket, "AppCenterListRes", requestId, {
                    ret: 1,
                    catalog: [
                        {
                            app_id: "agent",
                            name: "Agent",
                            online: agentEnabled,
                            version: agentEnabled ? "1.0.0" : "",
                        },
                        {
                            app_id: "app-center",
                            name: "应用中心",
                            online: true,
                            version: "1.3.0",
                        },
                        {
                            app_id: "calendar",
                            name: "日历",
                            online: false,
                            client: calendar[
                                Math.max(calendarVersion, sharedCalendarVersion)
                            ].client,
                        },
                        ...(snapshot.username === "catalog-fixture"
                            ? [
                                  {
                                      app_id: "broken",
                                      name: "损坏的包",
                                      client: broken.client,
                                  },
                              ]
                            : []),
                    ],
                    administrator,
                    services: administrator
                        ? [
                              { app_id: "app-center", name: "应用中心" },
                              {
                                  app_id: "agent",
                                  name: "Agent",
                                  approved: { name: "Agent" },
                                  can_set_enabled: true,
                                  enabled: agentEnabled,
                                  instances: agentEnabled ? 1 : 0,
                              },
                              {
                                  app_id: "pending",
                                  pending: {
                                      name: "待审",
                                      ai_review: {
                                          status: "completed",
                                          verdict: "pass",
                                          summary: "夹具审查通过",
                                      },
                                  },
                              },
                              { app_id: "rejected", last: { accepted: false } },
                              { app_id: "removed", can_set_enabled: false },
                              {
                                  app_id: "update",
                                  approved: { name: "已上架" },
                                  pending: {
                                      name: "待更新",
                                      ai_review: {
                                          status: "completed",
                                          verdict: "pass",
                                          summary: "夹具审查通过",
                                      },
                                  },
                                  can_set_enabled: true,
                              },
                          ]
                        : [],
                });
                return;
            }
            if (name === "AppCenterReviewReq") {
                const allowed =
                    snapshot.username.startsWith("catalog-") &&
                    request.app_id === "calendar";
                if (allowed) calendarVersion = 1;
                send(socket, "AppCenterReviewRes", requestId, {
                    ret: allowed ? 1 : 2,
                });
                return;
            }
            if (name === "AppCenterClientPackageFileReq") {
                const activeCal = Math.max(
                    calendarVersion,
                    sharedCalendarVersion,
                );
                const pkg =
                    request.app_id === "calendar"
                        ? calendar[activeCal]
                        : request.app_id === "broken"
                          ? broken
                          : null;
                const file =
                    pkg?.client.digest === request.digest &&
                    Object.hasOwn(pkg.files, request.path)
                        ? pkg.files[request.path]
                        : null;
                const offset = Number(request.offset);
                const size = Math.min(request.max_bytes, 192 * 1024);
                // catalog-slow 的新版本文件分块迟到，用于验证宿主超时与中途退出不会提交。
                const stalled =
                    snapshot.username === "catalog-slow" &&
                    request.app_id === "calendar" &&
                    calendarVersion === 1 &&
                    request.path !== "manifest.json";
                const respond = () => {
                    if (socket.readyState !== socket.OPEN) return;
                    send(
                        socket,
                        "AppCenterClientPackageFileRes",
                        requestId,
                        file && offset <= file.length && size >= 1024
                            ? {
                                  ret: 1,
                                  size: file.length,
                                  data: file.subarray(offset, offset + size),
                              }
                            : {
                                  ret: 2,
                                  error: { message: "包已变更或读取范围无效" },
                              },
                    );
                };
                if (stalled) setTimeout(respond, 800);
                else respond();
                return;
            }
            if (name === "AppCenterSetReq") {
                const allowed = administrator && request.app_id === "agent";
                if (allowed) agentEnabled = request.enabled;
                send(socket, "AppCenterSetRes", requestId, {
                    ret: allowed ? 1 : 0,
                });
                return;
            }
            if (name === "AppCenterOpenTestReq") {
                const appId = request.app_id || "";
                const asAdmin = request.as_admin !== false;
                if (appId === "invalid-url") {
                    send(socket, "AppCenterOpenTestRes", requestId, {
                        ret: 1,
                        test_url: "https://evil.example.com/#test-ticket=bad",
                    });
                    return;
                }
                const hash = sha(Buffer.from(appId, "utf8")).slice(0, 12);
                const role = asAdmin ? "admin" : "user";
                send(socket, "AppCenterOpenTestRes", requestId, {
                    ret: 1,
                    test_url: `http://skynet-test-${hash}-18788.localhost:18788/#test-ticket=fixture-${role}`,
                });
                return;
            }
            if (name === "AgentModelProviderGetReq") {
                send(socket, "AgentModelProviderGetRes", requestId, {
                    ret: 1,
                    model_provider: administrator ? provider : undefined,
                });
                return;
            }
            if (name === "AgentModelProviderSetReq") {
                const allowed =
                    administrator && provider.revision === request.revision;
                if (allowed)
                    provider = {
                        revision: randomUUID(),
                        providers: (request.providers ?? []).map((entry) => ({
                            id: entry.id,
                            name: entry.name,
                            api_mode: entry.api_mode,
                            base_url: entry.base_url,
                            api_key_configured: true,
                            reasoning_efforts: entry.reasoning_efforts ?? [],
                            models: entry.models ?? [],
                        })),
                        default_model_id: request.default_model_id,
                        permission_model_id: request.permission_model_id,
                        supported_api_modes: supportedApiModes,
                    };
                send(socket, "AgentModelProviderSetRes", requestId, {
                    ret: allowed ? 1 : 2,
                });
                return;
            }
            if (name === "AgentModelProviderFetchModelsReq") {
                if (!administrator) {
                    send(
                        socket,
                        "AgentModelProviderFetchModelsRes",
                        requestId,
                        {
                            ret: 2,
                            error: { message: "需要 Agent 管理员权限" },
                        },
                    );
                    return;
                }
                send(socket, "AgentModelProviderFetchModelsRes", requestId, {
                    ret: 1,
                    models: [
                        {
                            id: "fixture",
                            name: "Fixture",
                            context_window: 128000,
                            image_input: true,
                        },
                        {
                            id: "fixture2",
                            name: "Fixture 2",
                            context_window: 128000,
                            image_input: false,
                        },
                    ],
                });
                return;
            }
            if (name === "AgentStorageUsageReq") {
                const projects = snapshot.projects
                    .filter((item) => !item.removed)
                    .map((item) => ({
                        project_id: item.id,
                        name:
                            item.display_name || item.cloud_project || item.id,
                        used_bytes: 1024,
                    }));
                send(socket, "AgentStorageUsageRes", requestId, {
                    ret: 1,
                    used_bytes: projects.reduce(
                        (sum, item) => sum + item.used_bytes,
                        0,
                    ),
                    limit_mib: storagePolicy.limit_mib,
                    projects,
                });
                return;
            }
            if (name === "AgentStoragePolicyGetReq") {
                send(socket, "AgentStoragePolicyGetRes", requestId, {
                    ret: 1,
                    storage_limit: administrator ? storagePolicy : undefined,
                });
                return;
            }
            if (name === "AgentStoragePolicySetReq") {
                if (!administrator) {
                    send(socket, "AgentStoragePolicySetRes", requestId, {
                        ret: 2,
                        error: {
                            code: "forbidden",
                            message: "需要 Agent 管理员权限",
                        },
                    });
                    return;
                }
                if (request.use_default) {
                    storagePolicy = {
                        ...storagePolicy,
                        limit_mib: storagePolicy.default_limit_mib,
                        overridden: false,
                    };
                } else if (
                    Number.isInteger(request.limit_mib) &&
                    request.limit_mib > 0
                ) {
                    storagePolicy = {
                        ...storagePolicy,
                        limit_mib: request.limit_mib,
                        overridden:
                            request.limit_mib !==
                            storagePolicy.default_limit_mib,
                    };
                }
                send(socket, "AgentStoragePolicySetRes", requestId, { ret: 1 });
                return;
            }
            if (name === "AgentUsageSummaryReq") {
                send(socket, "AgentUsageSummaryRes", requestId, {
                    ret: 1,
                    total: {
                        input_tokens: 0,
                        output_tokens: 0,
                        cached_tokens: 0,
                        requests: 0,
                    },
                    by_model: [],
                    by_purpose: [],
                    by_user: [],
                });
                return;
            }
            if (name === "AgentCustomSkillsListReq") {
                send(socket, "AgentCustomSkillsListRes", requestId, {
                    ret: 1,
                    skills: [],
                    builtin_skills: [],
                });
                return;
            }
            if (name === "AgentCliAuthStatusReq") {
                send(socket, "AgentCliAuthStatusRes", requestId, {
                    ret: 1,
                    kernels: [],
                });
                return;
            }
            if (name === "AgentWorkflowProjectListReq") {
                send(socket, "AgentWorkflowProjectListRes", requestId, {
                    ret: 1,
                    projects: [],
                });
                return;
            }
            if (name === "AgentSnapshotReq") {
                const publicModels = publicFixtureModels();
                const summaries = snapshot.chat_sessions.map((chat) => {
                    const model = publicModels.find(
                        (item) => item.id === chat.model_id,
                    );
                    const win = model?.context_window || 128000;
                    return {
                        ...chat,
                        reasoning_effort: resolveFixtureEffort(
                            chat.model_id,
                            chat.reasoning_effort,
                        ),
                        context_window: chat.context_window || win,
                        context_compaction_tokens:
                            chat.context_compaction_tokens ||
                            fixtureTriggerTokens(win),
                        session: { ...chat.session, messages: [] },
                    };
                });
                send(socket, "AgentSnapshotRes", requestId, {
                    ret: 1,
                    snapshot: {
                        ...snapshot,
                        models: publicModels,
                        default_model_id: provider.default_model_id,
                        default_reasoning_effort: resolveFixtureEffort(
                            provider.default_model_id,
                            defaultReasoningEffort,
                        ),
                        default_context_window: 128000,
                        chat_sessions: summaries,
                    },
                });
                return;
            }
            if (name === "AgentPreferenceSetReq") {
                const targetModel =
                    request.model_id || provider.default_model_id;
                const resolved = resolveFixtureEffort(
                    targetModel,
                    request.reasoning_effort || defaultReasoningEffort,
                );
                provider.default_model_id = targetModel;
                defaultReasoningEffort = resolved;
                send(socket, "AgentPreferenceSetRes", requestId, {
                    ret: 1,
                    model_id: targetModel,
                    reasoning_effort: resolved,
                });
                return;
            }
            if (name === "AgentCloudProjectCreateReq") {
                let project = snapshot.projects.find(
                    (item) => item.cloud_project === request.name,
                );
                if (!project) {
                    project = {
                        id: "project/" + randomUUID(),
                        cloud_project: request.name,
                        display_name: request.name,
                        pinned: false,
                        removed: false,
                    };
                    snapshot.projects.push(project);
                } else {
                    project.removed = false;
                }
                send(socket, "AgentProjectsChangedNtf", 0, {});
                send(socket, "AgentCloudProjectCreatedNtf", 0, {
                    name: request.name,
                    project,
                });
                send(socket, "AgentCloudProjectCreateRes", requestId, {
                    ret: 1,
                    name: request.name,
                    project,
                });
                return;
            }
            if (name === "AgentSessionHistoryReq") {
                const chat = snapshot.chat_sessions.find(
                    (item) => item.session.id === request.session_id,
                );
                const end = request.before || chat.session.messages.length;
                const start = Math.max(0, end - 20);
                send(socket, "AgentSessionHistoryRes", requestId, {
                    ret: 1,
                    chat_session: {
                        ...chat,
                        session: {
                            ...chat.session,
                            message_start: start,
                            messages: chat.session.messages.slice(start, end),
                        },
                    },
                });
                return;
            }
            if (name === "AgentSessionModelSetReq") {
                const session =
                    snapshot.chat_sessions.find(
                        (item) => item.session.id === request.session_id,
                    ) ?? snapshot.chat_sessions[0];
                const targetModel = request.model_id || session.model_id;
                session.model_id = targetModel;
                session.reasoning_effort = resolveFixtureEffort(
                    targetModel,
                    request.reasoning_effort || session.reasoning_effort,
                );
                const model = publicFixtureModels().find(
                    (item) => item.id === targetModel,
                );
                const win = model?.context_window || 128000;
                session.context_window = win;
                session.context_compaction_tokens = fixtureTriggerTokens(win);
                session.session.revision++;
                send(socket, "AgentSessionUpdatedNtf", 0, {
                    chat_session: session,
                });
                send(socket, "AgentSessionModelSetRes", requestId, {
                    ret: 1,
                    chat_session: session,
                });
                return;
            }
            if (
                name === "AgentChatReq" &&
                snapshot.username === "fragment-history"
            ) {
                const chat = snapshot.chat_sessions.find(
                    (item) => item.session.id === request.session_id,
                );
                chat.session.messages.push({
                    id: "followup",
                    role: 2,
                    status: 2,
                    content: "青舟17",
                });
                chat.session.revision++;
                send(socket, "AgentChatRes", requestId, {
                    ret: 1,
                    chat_session: chat,
                });
                return;
            }
            if (name === "AgentMessageCancelReq") {
                const chat = snapshot.chat_sessions.find(
                    (item) => item.session.id === request.session_id,
                );
                const active = chat?.session;
                if (!active || active.run_id !== request.run_id)
                    throw Error("Unexpected fixture cancellation");
                active.messages.at(-1).status = 3;
                active.messages.at(-1).reasoning[0].status = "cancelled";
                active.run_id = "";
                active.revision++;
                send(socket, "AgentSessionUpdatedNtf", 0, {
                    chat_session: chat,
                });
                send(socket, "AgentMessageCancelRes", requestId, { ret: 1 });
                return;
            }
            if (name === "AgentChatReq" && request.text === "流式交互验收") {
                const chat = snapshot.chat_sessions[0];
                const active = chat.session;
                active.run_id = "interactive";
                const thought = {
                    id: "interactive-thought",
                    run_id: active.run_id,
                    position: 1,
                    status: "streaming",
                    text: "",
                };
                const reply = {
                    id: "interactive-reply",
                    reasoning: [thought],
                    run_id: active.run_id,
                    role: 2,
                    status: 1,
                    content: "",
                };
                active.messages.push(reply);
                active.revision++;
                send(socket, "AgentChatRes", requestId, {
                    ret: 1,
                    chat_session: chat,
                });
                const stream = setInterval(() => {
                    if (socket.readyState !== socket.OPEN || !active.run_id) {
                        clearInterval(stream);
                        return;
                    }
                    const delta = "继续。";
                    thought.text += delta;
                    send(socket, "AgentReasoningDeltaNtf", 0, {
                        session_id: active.id,
                        message_id: reply.id,
                        block: { ...thought, text: delta },
                        revision: ++active.revision,
                    });
                }, 50);
                return;
            }
            if (name !== "AgentChatReq") {
                send(socket, name.replace("Req", "Res"), requestId, {
                    ret: 1,
                    snapshot,
                });
                return;
            }
            const attachmentPaths = Array.isArray(request.attachment_paths)
                ? request.attachment_paths
                : [];
            const activeProjectId =
                request.project_id ||
                snapshot.projects.find(
                    (item) =>
                        item.cloud_project ===
                        (request.cloud_project ||
                            snapshot.chat_sessions[0]?.cloud_project),
                )?.id ||
                "";
            const resolvedAttachments = attachmentPaths
                .map((relPath) =>
                    agentFiles.get(`${activeProjectId}::${relPath}`),
                )
                .filter(Boolean)
                .map(
                    ({
                        name: fileName,
                        mime_type,
                        size_bytes,
                        kind,
                        path,
                    }) => ({
                        name: fileName,
                        mime_type,
                        size_bytes,
                        kind,
                        path,
                    }),
                );
            const existingSession = request.session_id
                ? snapshot.chat_sessions.find(
                      (item) => item.session.id === request.session_id,
                  )
                : null;
            if (existingSession && resolvedAttachments.length > 0) {
                const userMsg = {
                    id: "user-" + randomUUID().slice(0, 8),
                    role: 1,
                    content: request.text || "",
                    status: 2,
                    created_at: Date.now(),
                    attachments: resolvedAttachments,
                };
                const replyMsg = {
                    id: "assistant-" + randomUUID().slice(0, 8),
                    role: 2,
                    content: `收到 ${resolvedAttachments.length} 个附件`,
                    status: 2,
                    run_id: "run-att-" + randomUUID().slice(0, 8),
                    created_at: Date.now(),
                    reasoning: [],
                    tool_calls: [],
                    replies: [
                        {
                            position: 1,
                            text: `收到 ${resolvedAttachments.length} 个附件`,
                        },
                    ],
                };
                existingSession.session.messages.push(userMsg, replyMsg);
                existingSession.session.revision++;
                send(socket, "AgentChatRes", requestId, {
                    ret: 1,
                    chat_session: existingSession,
                });
                return;
            }
            const message = {
                id: "assistant",
                role: 2,
                content: "",
                status: 1,
                run_id: "run",
                created_at: 1,
                reasoning: [],
                tool_calls: [],
                replies: [],
            };
            const session = {
                session: {
                    id: "session",
                    title: "Native Agent",
                    revision: 1,
                    updated_at: 1,
                    run_id: "run",
                    messages:
                        snapshot.username === "webkit-agent"
                            ? [
                                  {
                                      id: "user-previous",
                                      role: 1,
                                      content: "之前的用户消息",
                                      status: 2,
                                  },
                                  {
                                      id: "answer-previous",
                                      role: 2,
                                      content: "历史回答。\n\n".repeat(60),
                                      status: 2,
                                  },
                                  {
                                      id: "user-current",
                                      role: 1,
                                      content: "当前用户消息",
                                      status: 2,
                                  },
                                  message,
                              ]
                            : [message],
                },
                model_id: "fixture-provider/fixture",
            };
            session.cloud_project = request.cloud_project;
            snapshot.chat_sessions = [session];
            if (persistChats)
                savedChats.set(snapshot.username, snapshot.chat_sessions);
            const accepted = structuredClone(session);
            send(socket, "AgentSessionUpdatedNtf", 0, {
                chat_session: session,
            });
            const webkit = snapshot.username === "webkit-agent";
            const reasoning = {
                id: "plan",
                position: 1,
                run_id: "run",
                status: "streaming",
                text: "",
            };
            const tool = {
                id: "background",
                position: 2,
                name: "exec_command",
                arguments: JSON.stringify({ cmd: "pwd" }),
                status: "judging",
                run_id: "run",
                output: "",
                working_directory: "/workspace",
            };
            function updateTool(updated = tool) {
                if (!message.tool_calls.includes(updated))
                    message.tool_calls.push(updated);
                send(socket, "AgentToolUpdatedNtf", 0, {
                    session_id: "session",
                    message_id: "assistant",
                    revision: ++session.session.revision,
                    tool: updated,
                });
            }
            function reasoningDelta(block, text) {
                block.text += text;
                send(socket, "AgentReasoningDeltaNtf", 0, {
                    session_id: "session",
                    message_id: "assistant",
                    block: { ...block, text },
                    revision: ++session.session.revision,
                });
            }
            function replyDelta() {
                const reply = { position: 5, text: "binary✓" };
                message.replies.push(reply);
                message.content += reply.text;
                send(socket, "AgentMessageDeltaNtf", 0, {
                    session_id: "session",
                    message_id: "assistant",
                    run_id: "run",
                    position: reply.position,
                    delta: reply.text,
                    revision: ++session.session.revision,
                });
            }
            if (webkit) {
                webkitSteps.length = 0;
                message.reasoning.push(reasoning);
                reasoningDelta(reasoning, "先检查");
                reasoningDelta(reasoning, "会话目录。");
                updateTool({
                    ...tool,
                    id: "denied",
                    arguments: JSON.stringify({ cmd: "printf denied" }),
                    status: "denied",
                    permission_allowed: false,
                    permission_reason: "没有本次操作的授权",
                });
                updateTool();
                webkitSteps.push(
                    () => {
                        if (socket.readyState !== socket.OPEN) return;
                        tool.status = "running";
                        tool.permission_allowed = true;
                        tool.permission_reason = "符合当前工作目录的操作范围";
                        updateTool();
                        const verify = {
                            ...reasoning,
                            id: "verify",
                            position: 3,
                            status: "completed",
                            text: "",
                        };
                        message.reasoning.push(verify);
                        reasoningDelta(verify, "下一轮核对结果。");
                        updateTool({
                            ...tool,
                            id: "verify-tool",
                            position: 4,
                            arguments: JSON.stringify({ cmd: "printf verify" }),
                            status: "completed",
                        });
                        replyDelta();
                    },
                    () => {
                        if (socket.readyState !== socket.OPEN) return;
                        reasoning.status = "completed";
                        reasoningDelta(reasoning, "");
                        message.content +=
                            "\n\n" +
                            "历史内容，用于验证模型切换时保留阅读位置。\n\n".repeat(
                                70,
                            );
                        message.replies[0].text = message.content;
                        message.status = 2;
                        session.session.run_id = "";
                        session.session.revision++;
                        send(socket, "AgentSessionUpdatedNtf", 0, {
                            chat_session: session,
                        });
                        tool.status = "completed";
                        tool.output = "background✓";
                        updateTool();
                    },
                );
                send(socket, "AgentChatRes", requestId, {
                    ret: 1,
                    chat_session: accepted,
                });
                return;
            }
            replyDelta();
            send(socket, "AgentChatRes", requestId, {
                ret: 1,
                chat_session: accepted,
            });
            setTimeout(() => {
                message.status = 2;
                session.session.run_id = "";
                session.session.revision++;
                if (socket.readyState !== socket.OPEN) return;
                send(socket, "AgentSessionUpdatedNtf", 0, {
                    chat_session: session,
                });
                tool.status = "completed";
                tool.output = "background✓";
                updateTool();
            }, 600);
        });
    });
    return {
        port: httpServer.address().port,
        requests,
        forwardedRequests,
        agentHttpLog,
        advanceCalendar: () => {
            sharedCalendarVersion = 1;
        },
        failNextPreviewOnce: (status) => {
            failNextPreviewStatus = status;
        },
        deleteAgentFile: (projectId, relPath) => {
            agentFiles.delete(`${projectId}::${relPath}`);
        },
        expireSessions: () => sessions.clear(),
        close: async () => {
            for (const client of server.clients) client.terminate();
            await new Promise((resolve) => server.close(resolve));
            await new Promise((resolve) => httpServer.close(resolve));
        },
    };
}
