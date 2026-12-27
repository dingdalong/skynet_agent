import assert from "node:assert/strict";
import { request as httpRequest } from "node:http";
import WebSocket from "ws";
import { fixtureGateway } from "./fixture-gateway.mjs";

const gwPort = Number(process.env.SKYNET_WEB_GATEWAY_PORT);
const xffPort = Number(process.env.SKYNET_EXT_XFF_PORT);
const cfPort = Number(process.env.SKYNET_EXT_CF_PORT);

assert.ok(
    Number.isInteger(gwPort) && gwPort > 0,
    "缺少 SKYNET_WEB_GATEWAY_PORT",
);
assert.ok(Number.isInteger(xffPort) && xffPort > 0, "缺少 SKYNET_EXT_XFF_PORT");
assert.ok(Number.isInteger(cfPort) && cfPort > 0, "缺少 SKYNET_EXT_CF_PORT");

function rawHttp({
    port,
    path,
    method = "GET",
    headers = {},
    body = "",
    localAddress = "127.0.0.1",
}) {
    return new Promise((resolve, reject) => {
        const finalHeaders = { ...headers };
        if (
            body &&
            finalHeaders["Content-Length"] === undefined &&
            finalHeaders["content-length"] === undefined
        ) {
            finalHeaders["Content-Length"] = String(Buffer.byteLength(body));
        }
        const req = httpRequest(
            {
                host: "127.0.0.1",
                port,
                path,
                method,
                headers: finalHeaders,
                localAddress,
            },
            (res) => {
                const chunks = [];
                res.on("data", (c) => chunks.push(c));
                res.on("end", () => {
                    const text = Buffer.concat(chunks).toString("utf8");
                    let json = null;
                    try {
                        json = text ? JSON.parse(text) : null;
                    } catch {
                        json = null;
                    }
                    resolve({
                        status: res.statusCode ?? 0,
                        headers: res.headers,
                        text,
                        json,
                    });
                });
            },
        );
        req.on("error", reject);
        if (body) req.write(body);
        req.end();
    });
}

function openWs({
    port,
    path = "/agent",
    headers = {},
    localAddress = "127.0.0.1",
}) {
    return new Promise((resolve, reject) => {
        const ws = new WebSocket(`ws://127.0.0.1:${port}${path}`, {
            headers,
            localAddress,
        });
        ws.once("open", () => resolve(ws));
        ws.once("unexpected-response", (_req, res) => {
            res.resume();
            reject(
                Object.assign(new Error(`WS HTTP ${res.statusCode}`), {
                    status: res.statusCode,
                }),
            );
        });
        ws.once("error", reject);
    });
}

const gateway = await fixtureGateway({ port: gwPort, persistChats: false });

try {
    const loginBody = JSON.stringify({
        username: "native-agent",
        password: "native-fixture-password",
    });

    // =========================================================================
    // 1. 非标端口（https://skynet.example.com:8443）+ REAL_IP_HEADER=X-Forwarded-For
    // =========================================================================

    // 1.1 首页返回 200 且 CSP 放行 wss://skynet.example.com:8443；同时兼容旧版 NPM 丢弃端口的 Host。
    const homeFull = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.1",
        },
    });
    assert.equal(homeFull.status, 200);
    assert.ok(
        String(homeFull.headers["content-security-policy"] ?? "").includes(
            "wss://skynet.example.com:8443",
        ),
        `CSP 应包含 wss://skynet.example.com:8443，实际=${homeFull.headers["content-security-policy"]}`,
    );

    const homeStrippedPort = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: "skynet.example.com",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.1",
        },
    });
    assert.equal(homeStrippedPort.status, 200);
    assert.ok(
        String(
            homeStrippedPort.headers["content-security-policy"] ?? "",
        ).includes("wss://skynet.example.com:8443"),
    );

    // 错误端口 Host 必须 403 拒绝。
    const badPort = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: "skynet.example.com:9999",
            "X-Forwarded-Proto": "https",
        },
    });
    assert.equal(badPort.status, 403);

    // 缺少 X-Forwarded-Proto 或末段为 http 必须 403 拒绝（防漏开 Force SSL 降级）。
    const missingProto = await rawHttp({
        port: xffPort,
        path: "/",
        headers: { Host: "skynet.example.com:8443" },
    });
    assert.equal(missingProto.status, 403);
    const downgradeProto = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https, http",
        },
    });
    assert.equal(downgradeProto.status, 403);

    // 1.2 Web 登录（含旧版反代丢端口 Host）校验转发至后端的规范 Host 与 X-Forwarded-Proto: https。
    const beforeFwd = gateway.forwardedRequests.length;
    const webLogin = await rawHttp({
        port: xffPort,
        path: "/auth/login",
        method: "POST",
        headers: {
            Host: "skynet.example.com",
            Origin: "https://skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.2",
            "X-Skynet-Auth": "1",
            "Content-Type": "application/json",
        },
        body: loginBody,
    });
    assert.equal(webLogin.status, 200);
    assert.equal(webLogin.json?.ok, true);
    const forwardedLogin = gateway.forwardedRequests[beforeFwd];
    assert.equal(forwardedLogin.host, "skynet.example.com:8443");
    assert.equal(forwardedLogin.xForwardedProto, "https");

    const homeIndex = await rawHttp({
        port: xffPort,
        path: "/index.html",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.1",
        },
    });
    assert.equal(
        homeIndex.status,
        200,
        "公网访问 /index.html 必须 200 返回正式页面，禁止跳向本机",
    );

    const webLoginSetCookie = String(
        (Array.isArray(webLogin.headers["set-cookie"])
            ? webLogin.headers["set-cookie"][0]
            : webLogin.headers["set-cookie"]) ?? "",
    );
    assert.ok(
        webLoginSetCookie.startsWith("skynet_session_v1=") &&
            webLoginSetCookie.includes("Secure"),
        `公网 HTTPS 登录应签发 skynet_session_v1 + Secure，实际=${webLoginSetCookie}`,
    );

    // 跨站 Origin 与外网 /auth/test-ticket 均 403。
    const badOrigin = await rawHttp({
        port: xffPort,
        path: "/auth/status",
        method: "POST",
        headers: {
            Host: "skynet.example.com:8443",
            Origin: "https://evil.example",
            "X-Forwarded-Proto": "https",
            "X-Skynet-Auth": "1",
        },
    });
    assert.equal(badOrigin.status, 403);

    const extTestTicket = await rawHttp({
        port: xffPort,
        path: "/auth/test-ticket",
        method: "POST",
        headers: {
            Host: "skynet.example.com:8443",
            Origin: "https://skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Skynet-Auth": "1",
        },
        body: "{}",
    });
    assert.equal(extTestTicket.status, 403);

    // 1.3 原生端无 Origin 同口透传：Bearer 登录 -> 无 Origin WS Upgrade -> /apps/ Bearer 上传与下载。
    const nativeLogin = await rawHttp({
        port: xffPort,
        path: "/auth/login",
        method: "POST",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.3",
            "X-Skynet-Auth": "1",
            "X-Skynet-Auth-Mode": "bearer",
            "Content-Type": "application/json",
        },
        body: loginBody,
    });
    assert.equal(nativeLogin.status, 200);
    assert.equal(typeof nativeLogin.json?.token, "string");
    const bearer = nativeLogin.json.token;

    const beforeWs = gateway.forwardedRequests.length;
    const ws = await openWs({
        port: xffPort,
        headers: {
            Host: "skynet.example.com",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.3",
            Authorization: `Bearer ${bearer}`,
        },
    });
    try {
        const forwardedWs = gateway.forwardedRequests[beforeWs];
        assert.equal(forwardedWs.isUpgrade, true);
        assert.equal(forwardedWs.host, "skynet.example.com:8443");
        assert.equal(forwardedWs.xForwardedProto, "https");

        const upload = await rawHttp({
            port: xffPort,
            path: "/apps/agent/http-fixture/upload?key=ext-native",
            method: "POST",
            headers: {
                Host: "skynet.example.com:8443",
                "X-Forwarded-Proto": "https",
                "X-Forwarded-For": "198.51.100.3",
                "X-Skynet-Auth": "1",
                Authorization: `Bearer ${bearer}`,
                "Content-Type": "application/octet-stream",
            },
            body: "hello-external-native",
        });
        assert.equal(upload.status, 201);
        assert.equal(upload.json?.size, 21);
    } finally {
        ws.close();
    }

    // 1.4 访问矩阵负测：非受信任源（127.0.0.2 ≠ LOCAL_ENTRY_CIDR=127.0.0.1/32）访问本机主域或外网域一律 403，
    // 仅合法独立测试子域返回 200。
    const untrustedPublic = await rawHttp({
        port: xffPort,
        path: "/",
        localAddress: "127.0.0.2",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.4",
        },
    });
    assert.equal(
        untrustedPublic.status,
        403,
        "非 LOCAL_ENTRY_CIDR 来源冒充外网域必须返 403",
    );

    const untrustedMain = await rawHttp({
        port: xffPort,
        path: "/",
        localAddress: "127.0.0.2",
        headers: {
            Host: `localhost:${xffPort}`,
        },
    });
    assert.equal(
        untrustedMain.status,
        403,
        "非 LOCAL_ENTRY_CIDR 来源访问本机主站必须返 403",
    );

    const untrustedIpAlias = await rawHttp({
        port: xffPort,
        path: "/",
        localAddress: "127.0.0.2",
        headers: {
            Host: `127.0.0.1:${xffPort}`,
        },
    });
    assert.equal(
        untrustedIpAlias.status,
        403,
        "非 LOCAL_ENTRY_CIDR 来源访问回环 IP 别名必须返 403",
    );

    const legacyMainRejected = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: `skynet-${xffPort}.localhost:${xffPort}`,
        },
    });
    assert.equal(
        legacyMainRejected.status,
        403,
        "旧主站域名 skynet-<port>.localhost 即使来自可信入口也必须返 403",
    );

    const untrustedTestSub = await rawHttp({
        port: xffPort,
        path: "/",
        localAddress: "127.0.0.2",
        headers: {
            Host: `skynet-test-0123456789ab-${xffPort}.localhost:${xffPort}`,
        },
    });
    assert.equal(
        untrustedTestSub.status,
        200,
        "非 LOCAL_ENTRY_CIDR 来源（沙盒）访问合法测试子域应放行 200",
    );

    // 1.4b 纵深防误配：即使来自可信 LOCAL_ENTRY_CIDR，只要携带反代转发头（X-Forwarded-* / Forwarded / CF-Connecting-IP）
    // 却访问本机主站、IP 别名或测试子域，一律 403 拒绝且绝不重定向到本机。
    const proxyToLocalMain = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: `localhost:${xffPort}`,
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.99",
        },
    });
    assert.equal(
        proxyToLocalMain.status,
        403,
        "携带公网反代转发头访问本机主站必须返 403",
    );

    const forwardedHostToLocal = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: `localhost:${xffPort}`,
            "X-Forwarded-Host": "skynet.example.com:8443",
        },
    });
    assert.equal(
        forwardedHostToLocal.status,
        403,
        "携带 X-Forwarded-Host 访问本机主站必须返 403",
    );

    const rfcForwardedToLocal = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: `127.0.0.1:${xffPort}`,
            Forwarded: "for=198.51.100.99;proto=https",
        },
    });
    assert.equal(
        rfcForwardedToLocal.status,
        403,
        "携带 Forwarded 访问本机 IP 别名必须返 403 且禁止 302",
    );

    const proxyToLocalTestSub = await rawHttp({
        port: xffPort,
        path: "/",
        headers: {
            Host: `skynet-test-0123456789ab-${xffPort}.localhost:${xffPort}`,
            "X-Forwarded-For": "198.51.100.99",
        },
    });
    assert.equal(
        proxyToLocalTestSub.status,
        403,
        "携带公网反代转发头访问本机测试子域必须返 403",
    );

    const cfToLocalLoopback = await rawHttp({
        port: cfPort,
        path: "/",
        headers: {
            Host: `127.0.0.1:${cfPort}`,
            "CF-Connecting-IP": "198.51.100.99",
        },
    });
    assert.equal(
        cfToLocalLoopback.status,
        403,
        "携带 CF-Connecting-IP 访问本机回环地址必须返 403",
    );

    // 1.5 畸形/缺失真实 IP 头与伪造 XFF 前缀 + IPv4 隔离限流 + IPv6 /64 归并限流。
    const malformedXff = await rawHttp({
        port: xffPort,
        path: "/auth/status",
        method: "POST",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "not-an-ip",
            "X-Skynet-Auth": "1",
        },
    });
    assert.equal(malformedXff.status, 200, "非法 XFF 头应安全回退而非崩溃");

    const missingXff = await rawHttp({
        port: xffPort,
        path: "/auth/status",
        method: "POST",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Skynet-Auth": "1",
        },
    });
    assert.equal(missingXff.status, 200);

    // 伪造不同 XFF 前缀但最右侧真实 IP 相同 -> 共享同一限流桶，第 8 次起必返 429。
    let ipv4Allowed = 0;
    let ipv4Blocked = 0;
    for (let i = 1; i <= 10; i++) {
        const res = await rawHttp({
            port: xffPort,
            path: "/auth/login",
            method: "POST",
            headers: {
                Host: "skynet.example.com:8443",
                "X-Forwarded-Proto": "https",
                "X-Forwarded-For": `203.0.113.${i}, 198.51.100.50`,
                "X-Skynet-Auth": "1",
                "X-Skynet-Auth-Mode": "bearer",
                "Content-Type": "application/json",
            },
            body: loginBody,
        });
        if (res.status === 200) ipv4Allowed += 1;
        else if (res.status === 429) {
            ipv4Blocked += 1;
            assert.match(
                String(res.headers["content-type"] ?? ""),
                /application\/json/i,
            );
            assert.equal(res.json?.ok, false);
            assert.equal(res.json?.state, "unavailable");
            assert.equal(res.json?.retryable, true);
            assert.equal(res.json?.message, "尝试过于频繁，请稍后再试");
        } else assert.fail(`预期 200 或 429，实际 ${res.status}`);
    }
    assert.ok(
        ipv4Allowed <= 7 && ipv4Blocked >= 3,
        `伪造前缀不应绕过限流: allowed=${ipv4Allowed} blocked=${ipv4Blocked}`,
    );

    // 另一独立 IPv4 不受连坐，仍可 200 登录；且被限流的 IP 调用 /auth/status 仍不受 12r/m 误伤。
    const otherIpv4 = await rawHttp({
        port: xffPort,
        path: "/auth/login",
        method: "POST",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.60",
            "X-Skynet-Auth": "1",
            "X-Skynet-Auth-Mode": "bearer",
            "Content-Type": "application/json",
        },
        body: loginBody,
    });
    assert.equal(otherIpv4.status, 200);

    const statusNotBlocked = await rawHttp({
        port: xffPort,
        path: "/auth/status",
        method: "POST",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "198.51.100.50",
            "X-Skynet-Auth": "1",
        },
    });
    assert.equal(statusNotBlocked.status, 200);

    // 本机回环主站登录与公网并存，且不受 12r/m 严限流误伤（连续 10 次均 200，签发按端口 Cookie 且不带 Secure）。
    for (let i = 1; i <= 10; i++) {
        const localLogin = await rawHttp({
            port: xffPort,
            path: "/auth/login",
            method: "POST",
            headers: {
                Host: `localhost:${xffPort}`,
                Origin: `http://localhost:${xffPort}`,
                "X-Skynet-Auth": "1",
                "Content-Type": "application/json",
            },
            body: loginBody,
        });
        assert.equal(
            localLogin.status,
            200,
            `本机模式第 ${i} 次登录不应触发 12r/m 限流`,
        );
        const localCookie = String(
            (Array.isArray(localLogin.headers["set-cookie"])
                ? localLogin.headers["set-cookie"][0]
                : localLogin.headers["set-cookie"]) ?? "",
        );
        assert.ok(
            localCookie.startsWith(`skynet_session_v1_${xffPort}=`) &&
                !localCookie.includes("Secure"),
            `本机登录应签发 skynet_session_v1_${xffPort} 且不带 Secure，实际=${localCookie}`,
        );
    }

    // IPv6 /64 归并限流：同一 /64 网段轮换 20 个不同地址，最多放行 7 次，其余返 429；另一 /64 仍 200。
    let v6Allowed = 0;
    let v6Blocked = 0;
    for (let i = 1; i <= 20; i++) {
        const res = await rawHttp({
            port: xffPort,
            path: "/auth/login",
            method: "POST",
            headers: {
                Host: "skynet.example.com:8443",
                "X-Forwarded-Proto": "https",
                "X-Forwarded-For": `2001:db8:abcd:1::${i.toString(16)}`,
                "X-Skynet-Auth": "1",
                "X-Skynet-Auth-Mode": "bearer",
                "Content-Type": "application/json",
            },
            body: loginBody,
        });
        if (res.status === 200) v6Allowed += 1;
        else if (res.status === 429) {
            v6Blocked += 1;
            assert.match(
                String(res.headers["content-type"] ?? ""),
                /application\/json/i,
            );
            assert.equal(res.json?.ok, false);
            assert.equal(res.json?.message, "尝试过于频繁，请稍后再试");
        } else assert.fail(`IPv6 预期 200 或 429，实际 ${res.status}`);
    }
    assert.ok(
        v6Allowed <= 7 && v6Blocked >= 13,
        `IPv6 /64 轮换应被限流: allowed=${v6Allowed} blocked=${v6Blocked}`,
    );

    const otherV6 = await rawHttp({
        port: xffPort,
        path: "/auth/login",
        method: "POST",
        headers: {
            Host: "skynet.example.com:8443",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-For": "2001:db8:abcd:2::1",
            "X-Skynet-Auth": "1",
            "X-Skynet-Auth-Mode": "bearer",
            "Content-Type": "application/json",
        },
        body: loginBody,
    });
    assert.equal(otherV6.status, 200);

    // =========================================================================
    // 2. 大小写 + 默认 :443 规范化（https://Example.com:443 -> https://example.com）
    //    + REAL_IP_HEADER=CF-Connecting-IP
    // =========================================================================
    const beforeCf = gateway.forwardedRequests.length;
    const cfLogin = await rawHttp({
        port: cfPort,
        path: "/auth/login",
        method: "POST",
        headers: {
            Host: "Example.COM:443",
            Origin: "https://example.com",
            "X-Forwarded-Proto": "https",
            "CF-Connecting-IP": "198.51.100.70",
            "X-Skynet-Auth": "1",
            "Content-Type": "application/json",
        },
        body: loginBody,
    });
    assert.equal(cfLogin.status, 200);
    assert.equal(gateway.forwardedRequests[beforeCf].host, "example.com");
    assert.equal(gateway.forwardedRequests[beforeCf].xForwardedProto, "https");

    const cfHome = await rawHttp({
        port: cfPort,
        path: "/",
        headers: {
            Host: "example.com",
            "X-Forwarded-Proto": "https",
            "CF-Connecting-IP": "198.51.100.70",
        },
    });
    assert.equal(cfHome.status, 200);
    assert.ok(
        String(cfHome.headers["content-security-policy"] ?? "").includes(
            "wss://example.com;",
        ),
        `规范化后 CSP 应为 wss://example.com，实际=${cfHome.headers["content-security-policy"]}`,
    );

    // CF-Connecting-IP 按真实 IP 限流隔离（IP A 满额后 429，IP B 仍 200）。
    let cfAllowed = 0;
    let cfBlocked = 0;
    for (let i = 1; i <= 10; i++) {
        const res = await rawHttp({
            port: cfPort,
            path: "/auth/register",
            method: "POST",
            headers: {
                Host: "example.com",
                "X-Forwarded-Proto": "https",
                "CF-Connecting-IP": "198.51.100.71",
                "X-Skynet-Auth": "1",
                "X-Skynet-Auth-Mode": "bearer",
                "Content-Type": "application/json",
            },
            body: loginBody,
        });
        if (res.status === 200) cfAllowed += 1;
        else if (res.status === 429) cfBlocked += 1;
        else assert.fail(`CF 预期 200 或 429，实际 ${res.status}`);
    }
    assert.ok(
        cfAllowed <= 7 && cfBlocked >= 3,
        `CF-Connecting-IP 应限流: allowed=${cfAllowed} blocked=${cfBlocked}`,
    );

    const cfOtherIp = await rawHttp({
        port: cfPort,
        path: "/auth/register",
        method: "POST",
        headers: {
            Host: "example.com",
            "X-Forwarded-Proto": "https",
            "CF-Connecting-IP": "198.51.100.72",
            "X-Skynet-Auth": "1",
            "X-Skynet-Auth-Mode": "bearer",
            "Content-Type": "application/json",
        },
        body: loginBody,
    });
    assert.equal(cfOtherIp.status, 200);

    console.log(
        "web-external-access-test 全部通过（规范化、旧版丢端口、原生透传、访问矩阵、IPv4 & IPv6 /64 限流）",
    );
} finally {
    await gateway.close();
}
