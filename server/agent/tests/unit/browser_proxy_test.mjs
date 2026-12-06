import assert from "node:assert/strict";
import { createServer as createHttpServer, request as httpRequest } from "node:http";
import { connect } from "node:net";
import test from "node:test";
import {
    isBlockedIp,
    parseAllowedPorts,
    parseBlockedPorts,
    resolveProxyTarget,
    startBrowserProxy,
    validateNavigationUrl,
} from "../../deploy/browser/proxy.mjs";

test("isBlockedIp 阻止内网、回环、元数据与映射地址并放行公网地址", () => {
    for (const ip of [
        "0.0.0.0",
        "10.0.0.1",
        "100.64.0.1",
        "127.0.0.1",
        "169.254.169.254",
        "172.16.0.1",
        "172.31.255.254",
        "192.168.1.1",
        "224.0.0.1",
        "::1",
        "::",
        "fc00::1",
        "fd12::1",
        "fe80::1",
        "::ffff:127.0.0.1",
        "::ffff:169.254.169.254",
        "::ffff:a9fe:a9fe",
        "64:ff9b::127.0.0.1",
        "64:ff9b:1::1",
        "2002:7f00:0001::1",
        "2001::1",
        "100::1",
    ]) {
        assert.equal(isBlockedIp(ip), true, `应阻止 ${ip}`);
    }
    for (const ip of ["1.1.1.1", "8.8.8.8", "93.184.216.34", "2606:4700:4700::1111"]) {
        assert.equal(isBlockedIp(ip), false, `应放行 ${ip}`);
    }
});

test("validateNavigationUrl 校验协议、端口与内网/元数据地址", () => {
    const opts = {
        allowedPorts: parseAllowedPorts("53,80,443"),
    };
    assert.equal(validateNavigationUrl("http://127.0.0.1:5173/app", opts), "http://127.0.0.1:5173/app");
    assert.equal(validateNavigationUrl("https://example.com/docs", opts), "https://example.com/docs");

    for (const bad of [
        "",
        "web-host",
        "skynet://web-host",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "chrome://settings",
        "data:text/html,<h1>hi</h1>",
        "http://127.0.0.1:18083/",
        "http://127.0.0.1:18081/",
        "http://169.254.169.254/latest/meta-data/",
        "http://10.0.0.2/",
        "https://example.com:8443/",
    ]) {
        assert.throws(() => validateNavigationUrl(bad, opts), `应拒绝 ${bad}`);
    }

    const customBlocked = parseBlockedPorts("18000,28081,28082,28083");
    const customOpts = {
        allowedPorts: parseAllowedPorts("53,80,443,28083", customBlocked),
        blockedPorts: customBlocked,
    };
    assert.equal(customOpts.allowedPorts.has(28083), false);
    assert.throws(() => validateNavigationUrl("http://127.0.0.1:28083/", customOpts));
    assert.equal(validateNavigationUrl("http://127.0.0.1:18083/", customOpts), "http://127.0.0.1:18083/");
});

test("resolveProxyTarget 阻止非白名单端口和 DNS 解析到内网地址", async () => {
    const loopback = await resolveProxyTarget("127.0.0.1", 5173, {
        allowedPorts: parseAllowedPorts("80,443"),
    });
    assert.deepEqual(loopback, {
        mode: "tcp",
        host: "127.0.0.1",
        port: 5173,
        label: "workspace-loopback",
    });

    const loopbackV6 = await resolveProxyTarget("::1", 5173, {
        allowedPorts: parseAllowedPorts("80,443"),
    });
    assert.deepEqual(loopbackV6, {
        mode: "tcp",
        host: "::1",
        port: 5173,
        label: "workspace-loopback",
    });

    await assert.rejects(
        resolveProxyTarget("127.0.0.1", 18083, {
            allowedPorts: parseAllowedPorts("80,443"),
        }),
        /内部服务端口/,
    );
    await assert.rejects(
        resolveProxyTarget("example.com", 8443, {
            allowedPorts: parseAllowedPorts("80,443"),
        }),
        /外部端口/,
    );
    await assert.rejects(
        resolveProxyTarget("rebind.example", 80, {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup: async () => [{ address: "169.254.169.254", family: 4 }],
        }),
        /受限地址/,
    );
    const resolved = await resolveProxyTarget("public.example", 443, {
        allowedPorts: parseAllowedPorts("80,443"),
        lookup: async () => [{ address: "93.184.216.34", family: 4 }],
    });
    assert.equal(resolved.host, "93.184.216.34");
    assert.equal(resolved.port, 443);
});

test("startBrowserProxy 校验代理鉴权、路由项目回环端口与 CONNECT 隧道", async () => {
    const devServer = createHttpServer((req, res) => {
        if (req.url === "/reset-mid-stream") {
            res.writeHead(200, { "Content-Type": "text/plain", "Content-Length": "100" });
            res.write("partial");
            setTimeout(() => req.socket.destroy(), 10);
            return;
        }
        const headers = { "Content-Type": "text/plain" };
        if (req.url === "/spoof-proxy-error") {
            headers["X-Skynet-Proxy-Error"] = "spoofed";
        }
        res.writeHead(200, headers);
        res.end(`dev:${req.url}`);
    });
    devServer.on("upgrade", (_req, socket) => {
        socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: echo\r\nConnection: Upgrade\r\n\r\n");
        socket.pipe(socket);
    });
    await new Promise((resolve) => devServer.listen(0, "127.0.0.1", resolve));
    const devPort = devServer.address().port;

    const proxy = await startBrowserProxy({
        allowedPorts: parseAllowedPorts("80,443"),
        lookup: async () => [{ address: "169.254.169.254", family: 4 }],
    });

    const authHeader = `Basic ${Buffer.from(`${proxy.username}:${proxy.password}`).toString("base64")}`;
    const proxyGet = (targetUrl, headers = {}) =>
        new Promise((resolve, reject) => {
            const req = httpRequest(
                {
                    host: "127.0.0.1",
                    port: proxy.port,
                    method: "GET",
                    path: targetUrl,
                    headers,
                },
                (res) => {
                    const chunks = [];
                    res.on("error", reject);
                    res.on("aborted", () => reject(new Error("response aborted")));
                    res.on("close", () => {
                        if (!res.complete) reject(new Error("response closed prematurely"));
                    });
                    res.on("data", (chunk) => chunks.push(chunk));
                    res.on("end", () =>
                        resolve({
                            status: res.statusCode,
                            headers: res.headers,
                            body: Buffer.concat(chunks).toString("utf8"),
                        }),
                    );
                },
            );
            req.on("error", reject);
            req.end();
        });

    try {
        const unauth = await proxyGet(`http://127.0.0.1:${devPort}/hello`);
        assert.equal(unauth.status, 407);

        const devRes = await proxyGet(`http://127.0.0.1:${devPort}/hello`, {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(devRes.status, 200);
        assert.equal(devRes.body, "dev:/hello");

        const spoofRes = await proxyGet(`http://127.0.0.1:${devPort}/spoof-proxy-error`, {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(spoofRes.status, 200);
        assert.equal(spoofRes.headers["x-skynet-proxy-error"], undefined);

        const internal = await proxyGet("http://127.0.0.1:18083/", {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(internal.status, 403);

        const ssrf = await proxyGet("http://rebind.example/", {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(ssrf.status, 403);

        const tunnelReply = await new Promise((resolve, reject) => {
            const sock = connect({ host: "127.0.0.1", port: proxy.port });
            let stage = "connect";
            let buffer = "";
            sock.on("connect", () => {
                sock.write(
                    `CONNECT 127.0.0.1:${devPort} HTTP/1.1\r\n` +
                        `Host: 127.0.0.1:${devPort}\r\n` +
                        `Proxy-Authorization: ${authHeader}\r\n\r\n`,
                );
            });
            sock.on("data", (chunk) => {
                buffer += chunk.toString("utf8");
                if (stage === "connect" && buffer.includes("\r\n\r\n")) {
                    assert.match(buffer, /^HTTP\/1\.1 200 /);
                    stage = "upgrade";
                    buffer = "";
                    sock.write(
                        `GET /ws HTTP/1.1\r\nHost: 127.0.0.1:${devPort}\r\nUpgrade: echo\r\nConnection: Upgrade\r\n\r\n`,
                    );
                } else if (stage === "upgrade" && buffer.includes("\r\n\r\n")) {
                    assert.match(buffer, /^HTTP\/1\.1 101 /);
                    stage = "echo";
                    buffer = "";
                    sock.write("ping-ws");
                } else if (stage === "echo" && buffer.includes("ping-ws")) {
                    sock.destroy();
                    resolve(buffer);
                }
            });
            sock.on("error", reject);
        });
        assert.equal(tunnelReply, "ping-ws");

        // 上游响应流中途断连不应导致代理进程未捕获异常崩溃，后续请求仍正常服务。
        await assert.rejects(
            proxyGet(`http://127.0.0.1:${devPort}/reset-mid-stream`, {
                "Proxy-Authorization": authHeader,
            }),
        );
        const afterReset = await proxyGet(`http://127.0.0.1:${devPort}/after-reset`, {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(afterReset.status, 200);
        assert.equal(afterReset.body, "dev:/after-reset");
    } finally {
        await proxy.close();
        await new Promise((resolve) => devServer.close(resolve));
    }
});
