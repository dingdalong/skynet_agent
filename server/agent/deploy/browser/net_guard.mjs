import { lookup } from "node:dns/promises";
import { isIP } from "node:net";

export const ALLOWED_SCHEMES = new Set(["http:", "https:"]);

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

/**
 * 严格解析并校验纯公网目标 IP，供 web_fetch 按解析后 IP 直连建连，防 DNS Rebinding 与私网/回环 SSRF。
 */
export async function resolvePublicTarget(hostname, port, options = {}) {
    const cleanHost = String(hostname ?? "").replace(/^\[|\]$/g, "").trim().toLowerCase();
    if (!cleanHost) throw new Error("缺少目标主机名");
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
        throw new Error("目标端口无效");
    }
    if (isLoopbackHostname(cleanHost) || cleanHost.endsWith(".localhost")) {
        throw new Error("禁止访问本地回环或 localhost 地址");
    }
    const allowedPorts = options.allowedPorts ?? parseAllowedPorts(process.env.SKYNET_SANDBOX_TCP_PORTS);
    if (!allowedPorts.has(port)) {
        throw new Error(`禁止访问外部端口: ${port}`);
    }
    if (isIP(cleanHost)) {
        if (isBlockedIp(cleanHost)) throw new Error("禁止访问内网或保留 IP");
        return { host: cleanHost, port, family: isIP(cleanHost), servername: undefined };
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
    // 全部记录校验通过后优先选 IPv4，避免仅配 IPv4 出网的容器误连不可达 IPv6 地址。
    const chosen = (records.find((record) => isIP(record.address) === 4) ?? records[0]).address;
    return { host: chosen, port, family: isIP(chosen), servername: cleanHost };
}
