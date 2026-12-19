import { randomBytes } from "node:crypto";
import { lookup } from "node:dns/promises";
import { createServer, request as httpRequest } from "node:http";
import { connect, isIP } from "node:net";

const ALLOWED_SCHEMES = new Set(["http:", "https:"]);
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

function ipv4ToInt(ip) {
    const parts = ip.split(".");
    if (parts.length !== 4) return null;
    let value = 0;
    for (const part of parts) {
        if (!/^\d+$/.test(part)) return null;
        const octet = Number(part);
        if (octet < 0 || octet > 255) return null;
        value = (value << 8) | octet;
    }
    return value >>> 0;
}

function isBlockedIpv4(ip) {
    const num = ipv4ToInt(ip);
    if (num === null) return true;
    const a = (num >>> 24) & 0xff;
    const b = (num >>> 16) & 0xff;
    const c = (num >>> 8) & 0xff;
    if (a === 0 || a === 10 || a === 127) return true;
    if (a === 100 && b >= 64 && b <= 127) return true;
    if (a === 169 && b === 254) return true;
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 0 && (c === 0 || c === 2)) return true;
    if (a === 192 && b === 168) return true;
    if (a === 198 && (b === 18 || b === 19)) return true;
    if (a === 198 && b === 51 && c === 100) return true;
    if (a === 203 && b === 0 && c === 113) return true;
    if (a >= 224) return true;
    return false;
}

function expandIpv6(ip) {
    const normalized = ip.toLowerCase().split("%")[0];
    let body = normalized;
    const lastColon = body.lastIndexOf(":");
    if (lastColon !== -1 && body.slice(lastColon + 1).includes(".")) {
        const ipv4 = ipv4ToInt(body.slice(lastColon + 1));
        if (ipv4 === null) return null;
        const hi = ((ipv4 >>> 16) & 0xffff).toString(16);
        const lo = (ipv4 & 0xffff).toString(16);
        body = `${body.slice(0, lastColon)}:${hi}:${lo}`;
    }
    const halves = body.split("::");
    if (halves.length > 2) return null;
    const left = halves[0] ? halves[0].split(":") : [];
    const right = halves.length === 2 && halves[1] ? halves[1].split(":") : [];
    const missing = 8 - (left.length + right.length);
    if (halves.length === 1 && missing !== 0) return null;
    if (halves.length === 2 && missing < 0) return null;
    const groups = [...left, ...Array(Math.max(0, missing)).fill("0"), ...right];
    if (groups.length !== 8) return null;
    const words = [];
    for (const group of groups) {
        if (!/^[0-9a-f]{1,4}$/.test(group)) return null;
        words.push(parseInt(group, 16));
    }
    return words;
}

export function isBlockedIp(rawIp) {
    const ip = String(rawIp ?? "").replace(/^\[|\]$/g, "").trim();
    const version = isIP(ip);
    if (version === 4) return isBlockedIpv4(ip);
    if (version !== 6) return true;
    const words = expandIpv6(ip);
    if (!words) return true;
    const isZeroPrefix = words.slice(0, 5).every((word) => word === 0);
    // IPv4-mapped (::ffff:a.b.c.d) or IPv4-compatible (::a.b.c.d)
    if (isZeroPrefix && (words[5] === 0xffff || words[5] === 0)) {
        const isUnspecifiedOrLoopback =
            words[5] === 0 && words[6] === 0 && (words[7] === 0 || words[7] === 1);
        if (isUnspecifiedOrLoopback) return true;
        const v4 = `${words[6] >>> 8}.${words[6] & 0xff}.${words[7] >>> 8}.${words[7] & 0xff}`;
        return isBlockedIpv4(v4);
    }
    // 64:ff9b::/96 NAT64 well-known prefix
    if (words[0] === 0x0064 && words[1] === 0xff9b && words.slice(2, 6).every((w) => w === 0)) {
        const v4 = `${words[6] >>> 8}.${words[6] & 0xff}.${words[7] >>> 8}.${words[7] & 0xff}`;
        return isBlockedIpv4(v4);
    }
    if (words[0] === 0x0064 && words[1] === 0xff9b && words[2] === 0x0001) return true; // 64:ff9b:1::/48 local-use NAT64
    if (words[0] === 0x2002) return true; // 2002::/16 6to4
    if (words[0] === 0x2001 && words[1] === 0x0000) return true; // 2001::/32 Teredo
    if (words[0] === 0x0100 && words[1] === 0 && words[2] === 0 && words[3] === 0) return true; // 100::/64 discard-only
    const first = words[0];
    if ((first & 0xfe00) === 0xfc00) return true; // fc00::/7 ULA
    if ((first & 0xffc0) === 0xfe80) return true; // fe80::/10 link-local
    if ((first & 0xff00) === 0xff00) return true; // ff00::/8 multicast
    if (first === 0x2001 && words[1] === 0x0db8) return true; // documentation
    return false;
}

export function parseAllowedPorts(raw = process.env.SKYNET_SANDBOX_TCP_PORTS) {
    const value = raw === undefined ? "80,443" : String(raw).trim();
    const ports = new Set();
    for (const part of value.split(",")) {
        const trimmed = part.trim();
        if (!trimmed) continue;
        if (!/^\d+$/.test(trimmed)) continue;
        const port = Number(trimmed);
        if (port >= 1 && port <= 65535 && port !== 53) {
            ports.add(port);
        }
    }
    return ports;
}

export function isLoopbackHostname(hostname) {
    const normalized = String(hostname ?? "").replace(/^\[|\]$/g, "").toLowerCase();
    return normalized === "127.0.0.1" || normalized === "localhost" || normalized === "::1";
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
    if (!value) return null;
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
