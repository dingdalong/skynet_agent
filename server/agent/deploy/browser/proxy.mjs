import { randomBytes } from "node:crypto";
import { lookup } from "node:dns/promises";
import { createServer, request as httpRequest } from "node:http";
import { connect, isIP } from "node:net";
import {
    ALLOWED_SCHEMES,
    isBlockedIp,
    isLoopbackHostname,
    parseAllowedPorts,
} from "./net_guard.mjs";

export { isBlockedIp, isLoopbackHostname, parseAllowedPorts };

const UPSTREAM_TIMEOUT_MS = 30_000;
const TEST_SUBDOMAIN_PATTERN = /^skynet-test-[0-9a-f]{12}-([0-9]+)\.localhost$/;

export function parsePlatformWebTarget(
    raw = process.env.SKYNET_BROWSER_PLATFORM_WEB_TARGET,
    rawEntryPort = process.env.SKYNET_BROWSER_PLATFORM_WEB_ENTRY_PORT,
) {
    const value = String(raw ?? "").trim();
    if (!value) return null;
    const match = value.match(/^([a-zA-Z0-9.-]+):([0-9]+)$/);
    if (!match) return null;
    const port = Number(match[2]);
    if (!Number.isInteger(port) || port < 1 || port > 65535) return null;
    const entryText = String(rawEntryPort ?? "").trim();
    let entryPort = port;
    if (entryText) {
        if (!/^[0-9]+$/.test(entryText)) return null;
        entryPort = Number(entryText);
        if (!Number.isInteger(entryPort) || entryPort < 1 || entryPort > 65535) return null;
    }
    return { host: match[1], port, entryPort };
}

export function isPlatformTestSubdomain(hostname, port) {
    const cleanHost = String(hostname ?? "").replace(/^\[|\]$/g, "").trim().toLowerCase();
    const match = cleanHost.match(TEST_SUBDOMAIN_PATTERN);
    if (!match) return false;
    return Number(match[1]) === port;
}

export function validateNavigationUrl(rawUrl, options = {}) {
    const text = String(rawUrl ?? "").trim();
    if (!text) throw new Error("网址不能为空");
    let parsed;
    try {
        parsed = new URL(text);
    } catch {
        throw new Error(`无效的网址: ${text}`);
    }
    if (!ALLOWED_SCHEMES.has(parsed.protocol)) {
        throw new Error(`不支持的网址协议: ${parsed.protocol}`);
    }
    const rawAuthority = text.match(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/([^/?#]*)/)?.[1] ?? "";
    if (parsed.username || parsed.password || rawAuthority.includes("@")) {
        throw new Error("网址不允许携带用户名或密码");
    }
    if (!parsed.hostname) throw new Error("网址缺少主机名");
    const port = parsed.port ? Number(parsed.port) : parsed.protocol === "https:" ? 443 : 80;
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
        throw new Error("网址端口无效");
    }
    const cleanHost = parsed.hostname.replace(/^\[|\]$/g, "").toLowerCase();
    if (isPlatformTestSubdomain(cleanHost, port)) {
        const platformWebTarget = options.platformWebTarget ?? parsePlatformWebTarget();
        if (!platformWebTarget) {
            throw new Error("未配置平台测试 Web 入口，无法访问测试子域");
        }
        const expectedPort = platformWebTarget.entryPort ?? platformWebTarget.port;
        if (port !== expectedPort) {
            throw new Error(`测试子域端口与平台测试 Web 入口不一致: ${port}`);
        }
        return parsed.toString();
    }
    if (cleanHost.endsWith(".localhost")) {
        throw new Error("禁止访问非测试子域的 localhost 地址");
    }
    if (isLoopbackHostname(cleanHost)) {
        return parsed.toString();
    }
    if (isIP(cleanHost) && isBlockedIp(cleanHost)) {
        throw new Error("禁止访问内网或保留地址");
    }
    const allowedPorts = options.allowedPorts ?? parseAllowedPorts(process.env.SKYNET_SANDBOX_TCP_PORTS);
    if (!allowedPorts.has(port)) {
        throw new Error(`目标端口不在允许范围: ${port}`);
    }
    return parsed.toString();
}

export async function resolveProxyTarget(hostname, port, options = {}) {
    const cleanHost = String(hostname ?? "").replace(/^\[|\]$/g, "").trim().toLowerCase();
    if (!cleanHost) throw new Error("缺少目标主机名");
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
        throw new Error("目标端口无效");
    }
    if (isPlatformTestSubdomain(cleanHost, port)) {
        const platformWebTarget = options.platformWebTarget ?? parsePlatformWebTarget();
        if (!platformWebTarget) {
            throw new Error("未配置平台测试 Web 入口，无法转发测试子域");
        }
        const expectedPort = platformWebTarget.entryPort ?? platformWebTarget.port;
        if (port !== expectedPort) {
            throw new Error(`测试子域端口与平台测试 Web 入口不一致: ${port}`);
        }
        return {
            mode: "tcp",
            host: platformWebTarget.host,
            port: platformWebTarget.port,
            label: "platform-web-test",
        };
    }
    if (cleanHost.endsWith(".localhost")) {
        throw new Error("禁止访问非测试子域的 localhost 地址");
    }
    if (isLoopbackHostname(cleanHost)) {
        if (options.proxyPort && port === options.proxyPort) {
            throw new Error("禁止回环访问浏览器代理端口");
        }
        const loopbackHost = cleanHost === "::1" ? "::1" : "127.0.0.1";
        return { mode: "tcp", host: loopbackHost, port, label: "workspace-loopback" };
    }
    const allowedPorts = options.allowedPorts ?? parseAllowedPorts(process.env.SKYNET_SANDBOX_TCP_PORTS);
    if (!allowedPorts.has(port)) {
        throw new Error(`禁止访问外部端口: ${port}`);
    }
    if (isIP(cleanHost)) {
        if (isBlockedIp(cleanHost)) throw new Error("禁止访问内网或保留 IP");
        return { mode: "tcp", host: cleanHost, port, label: "external" };
    }
    const resolver = options.lookup ?? lookup;
    const records = await resolver(cleanHost, { all: true, verbatim: true });
    if (!Array.isArray(records) || records.length === 0) {
        throw new Error(`无法解析域名: ${cleanHost}`);
    }
    for (const record of records) {
        if (isBlockedIp(record.address)) {
            throw new Error(`域名解析到受限地址: ${cleanHost}`);
        }
    }
    return { mode: "tcp", host: records[0].address, port, label: "external" };
}

function parseAuthority(authority) {
    const value = String(authority ?? "").trim();
    if (!value || value.includes("@")) return null;
    if (value.startsWith("[")) {
        const end = value.indexOf("]");
        if (end === -1) return null;
        const host = value.slice(1, end);
        const rest = value.slice(end + 1);
        if (!rest.startsWith(":")) return null;
        const port = Number(rest.slice(1));
        return Number.isInteger(port) ? { host, port } : null;
    }
    const colon = value.lastIndexOf(":");
    if (colon === -1) return null;
    const host = value.slice(0, colon);
    const port = Number(value.slice(colon + 1));
    return host && Number.isInteger(port) ? { host, port } : null;
}

function checkProxyAuth(headers, expectedAuth) {
    const header = headers["proxy-authorization"];
    return typeof header === "string" && header === expectedAuth;
}

function openTargetSocket(target) {
    return connect({ host: target.host, port: target.port });
}

function stripRawHeader(rawHeaders, targetName) {
    const lowerTarget = targetName.toLowerCase();
    const filtered = [];
    for (let index = 0; index < rawHeaders.length; index += 2) {
        if (rawHeaders[index].toLowerCase() === lowerTarget) continue;
        filtered.push(rawHeaders[index], rawHeaders[index + 1]);
    }
    return filtered;
}

function buildForwardHeadersMap(headers, defaultHost) {
    const out = {};
    for (const [key, value] of Object.entries(headers)) {
        const lower = key.toLowerCase();
        if (lower === "proxy-authorization" || lower === "proxy-connection" || lower === "host" || value === undefined) {
            continue;
        }
        out[key] = value;
    }
    if (defaultHost) out.host = defaultHost;
    return out;
}

export async function startBrowserProxy(options = {}) {
    const username = "skynet";
    const password = randomBytes(24).toString("hex");
    const expectedAuth = `Basic ${Buffer.from(`${username}:${password}`).toString("base64")}`;
    const allowedPorts = options.allowedPorts ?? parseAllowedPorts(process.env.SKYNET_SANDBOX_TCP_PORTS);
    const platformWebTarget = options.platformWebTarget ?? parsePlatformWebTarget();
    const customLookup = options.lookup;

    let proxyPort = 0;
    const server = createServer((req, res) => {
        if (!checkProxyAuth(req.headers, expectedAuth)) {
            res.writeHead(407, { "Proxy-Authenticate": 'Basic realm="skynet-browser"' });
            res.end("Proxy Authentication Required");
            return;
        }
        let parsed;
        try {
            parsed = new URL(req.url);
        } catch {
            res.writeHead(400);
            res.end("Bad Proxy Request");
            return;
        }
        if (parsed.protocol !== "http:") {
            res.writeHead(403);
            res.end("Unsupported Scheme");
            return;
        }
        const rawAuthority = String(req.url ?? "").match(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/([^/?#]*)/)?.[1] ?? "";
        if (parsed.username || parsed.password || rawAuthority.includes("@")) {
            res.writeHead(400);
            res.end("Userinfo Not Allowed");
            return;
        }
        const port = parsed.port ? Number(parsed.port) : 80;
        resolveProxyTarget(parsed.hostname, port, {
            proxyPort,
            allowedPorts,
            platformWebTarget,
            lookup: customLookup,
        })
            .then((target) => {
                const upstreamReq = httpRequest(
                    {
                        method: req.method,
                        path: `${parsed.pathname}${parsed.search}`,
                        headers: buildForwardHeadersMap(req.headers, parsed.host),
                        timeout: options.upstreamTimeoutMs ?? UPSTREAM_TIMEOUT_MS,
                        createConnection: () => openTargetSocket(target),
                    },
                    (upstreamRes) => {
                        upstreamRes.on("error", () => {
                            if (!res.destroyed) res.destroy();
                        });
                        upstreamRes.on("aborted", () => {
                            if (!res.destroyed) res.destroy();
                        });
                        upstreamRes.on("close", () => {
                            if (!upstreamRes.complete && !res.destroyed) res.destroy();
                        });
                        res.on("error", () => {
                            if (!upstreamRes.destroyed) upstreamRes.destroy();
                            upstreamReq.destroy();
                        });
                        res.writeHead(
                            upstreamRes.statusCode ?? 502,
                            upstreamRes.statusMessage,
                            stripRawHeader(upstreamRes.rawHeaders, "x-skynet-proxy-error"),
                        );
                        upstreamRes.pipe(res);
                    },
                );
                upstreamReq.on("timeout", () => {
                    upstreamReq.destroy(new Error("上游响应超时"));
                });
                upstreamReq.on("error", (error) => {
                    if (!res.headersSent) {
                        res.writeHead(502, {
                            "Content-Type": "text/plain; charset=utf-8",
                            "X-Skynet-Proxy-Error": "connect_failed",
                        });
                        res.end(`无法连接目标服务: ${error.message}`);
                    } else if (!res.destroyed) {
                        res.destroy();
                    }
                });
                req.on("error", () => upstreamReq.destroy());
                res.on("error", () => upstreamReq.destroy());
                res.on("close", () => {
                    if (!res.writableEnded) upstreamReq.destroy();
                });
                req.pipe(upstreamReq);
            })
            .catch((error) => {
                res.writeHead(403, {
                    "Content-Type": "text/plain; charset=utf-8",
                    "X-Skynet-Proxy-Error": "blocked",
                });
                res.end(error.message);
            });
    });

    server.on("connect", (req, clientSocket, head) => {
        if (!checkProxyAuth(req.headers, expectedAuth)) {
            clientSocket.write(
                'HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm="skynet-browser"\r\n\r\n',
            );
            clientSocket.destroy();
            return;
        }
        const authority = parseAuthority(req.url);
        if (!authority) {
            clientSocket.write("HTTP/1.1 400 Bad Request\r\n\r\n");
            clientSocket.destroy();
            return;
        }
        resolveProxyTarget(authority.host, authority.port, {
            proxyPort,
            allowedPorts,
            platformWebTarget,
            lookup: customLookup,
        })
            .then((target) => {
                const upstream = openTargetSocket(target);
                const tunnelTimeoutMs = options.upstreamTimeoutMs ?? UPSTREAM_TIMEOUT_MS;
                let established = false;
                upstream.setTimeout(tunnelTimeoutMs, () => {
                    upstream.destroy(new Error("上游连接超时"));
                });
                upstream.on("connect", () => {
                    established = true;
                    clientSocket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
                    if (head?.length) upstream.write(head);
                    upstream.pipe(clientSocket);
                    clientSocket.pipe(upstream);
                });
                upstream.on("error", (error) => {
                    if (!established && !clientSocket.destroyed) {
                        clientSocket.write(`HTTP/1.1 502 Bad Gateway\r\n\r\n${error.message}`);
                    }
                    clientSocket.destroy();
                });
                upstream.on("close", () => {
                    if (!clientSocket.destroyed) clientSocket.destroy();
                });
                clientSocket.on("error", () => upstream.destroy());
                clientSocket.on("close", () => upstream.destroy());
            })
            .catch((error) => {
                if (!clientSocket.destroyed) {
                    clientSocket.write(`HTTP/1.1 403 Forbidden\r\n\r\n${error.message}`);
                }
                clientSocket.destroy();
            });
    });

    await new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(0, "127.0.0.1", () => {
            server.off("error", reject);
            proxyPort = server.address().port;
            resolve();
        });
    });

    return {
        port: proxyPort,
        username,
        password,
        serverUrl: `http://127.0.0.1:${proxyPort}`,
        allowedPorts,
        platformWebTarget,
        close: () =>
            new Promise((resolve) => {
                server.close(() => resolve());
                server.closeIdleConnections?.();
            }),
    };
}
