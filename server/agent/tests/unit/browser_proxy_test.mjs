import assert from "node:assert/strict";
import { createServer as createHttpServer, request as httpRequest } from "node:http";
import { connect } from "node:net";
import test from "node:test";
import {
    isBlockedIp,
    isPlatformTestSubdomain,
    parseAllowedPorts,
    parsePlatformWebTarget,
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

test("parseAllowedPorts 统一解析 SKYNET_SANDBOX_TCP_PORTS（排除 53，空串放行零外部端口）", () => {
    assert.deepEqual([...parseAllowedPorts("53,80,443")], [80, 443]);
    assert.deepEqual([...parseAllowedPorts("")], []);
    assert.deepEqual([...parseAllowedPorts(undefined)], [80, 443]);
    assert.deepEqual([...parseAllowedPorts("80,443,8080")], [80, 443, 8080]);
});

test("validateNavigationUrl 校验协议、外部白名单端口、沙盒回环与内网/元数据地址", () => {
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
        "http://169.254.169.254/latest/meta-data/",
        "http://10.0.0.2/",
        "https://example.com:8443/",
        "http://user:pass@127.0.0.1:5173/",
        "http://@example.com/",
    ]) {
        assert.throws(() => validateNavigationUrl(bad, opts), `应拒绝 ${bad}`);
    }
});

test("resolveProxyTarget 阻止非白名单外部端口、代理自身端口与 DNS 解析到内网地址", async () => {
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
        resolveProxyTarget("127.0.0.1", 9999, {
            proxyPort: 9999,
            allowedPorts: parseAllowedPorts("80,443"),
        }),
        /浏览器代理端口/,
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

test("startBrowserProxy 校验代理鉴权、路由沙盒回环端口与 CONNECT 隧道", async () => {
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

        const selfLoop = await proxyGet(`http://127.0.0.1:${proxy.port}/`, {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(selfLoop.status, 403);

        const ssrf = await proxyGet("http://rebind.example/", {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(ssrf.status, 403);

        const userinfoHttp = await proxyGet(`http://user:pass@127.0.0.1:${devPort}/hello`, {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(userinfoHttp.status, 400);

        const userinfoConnect = await new Promise((resolve, reject) => {
            const sock = connect({ host: "127.0.0.1", port: proxy.port });
            let buf = "";
            sock.on("connect", () => {
                sock.write(
                    `CONNECT user@127.0.0.1:${devPort} HTTP/1.1\r\n` +
                        `Host: 127.0.0.1:${devPort}\r\n` +
                        `Proxy-Authorization: ${authHeader}\r\n\r\n`,
                );
            });
            sock.on("data", (chunk) => {
                buf += chunk.toString("utf8");
            });
            sock.on("end", () => resolve(buf));
            sock.on("error", reject);
        });
        assert.match(userinfoConnect, /^HTTP\/1\.1 400 /);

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

test("proxy 仅将 skynet-test-<hash>-<port>.localhost 转发至平台 Web 目标，拒绝主域与错端口", async () => {
    assert.deepEqual(parsePlatformWebTarget("web-client.skynet-agent-core.svc.cluster.local:18788"), {
        host: "web-client.skynet-agent-core.svc.cluster.local",
        port: 18788,
        entryPort: 18788,
    });
    assert.deepEqual(parsePlatformWebTarget("web-client.skynet-agent-core.svc.cluster.local:18788", "28788"), {
        host: "web-client.skynet-agent-core.svc.cluster.local",
        port: 18788,
        entryPort: 28788,
    });
    assert.equal(parsePlatformWebTarget(""), null);
    assert.equal(isPlatformTestSubdomain("skynet-test-0123456789ab-18788.localhost", 18788), true);
    assert.equal(isPlatformTestSubdomain("skynet-test-0123456789ab-18788.localhost", 18789), false);
    assert.equal(isPlatformTestSubdomain("skynet-18788.localhost", 18788), false);

    const webServer = createHttpServer((req, res) => {
        res.writeHead(200, { "Content-Type": "text/plain" });
        res.end(`web-host:${req.headers.host}:${req.url}`);
    });
    await new Promise((resolve) => webServer.listen(0, "127.0.0.1", resolve));
    const webPort = webServer.address().port;

    const previewServer = createHttpServer((req, res) => {
        res.writeHead(200, { "Content-Type": "text/plain" });
        res.end(`sandbox-preview:${req.headers.host}:${req.url}`);
    });
    await new Promise((resolve) => previewServer.listen(0, "127.0.0.1", resolve));
    const previewPort = previewServer.address().port;

    const target = { host: "127.0.0.1", port: webPort, entryPort: webPort };
    const validTestUrl = `http://skynet-test-0123456789ab-${webPort}.localhost:${webPort}/#test-ticket=abc`;
    assert.equal(
        validateNavigationUrl(validTestUrl, {
            allowedPorts: parseAllowedPorts("80,443"),
            platformWebTarget: target,
        }),
        validTestUrl,
    );
    assert.equal(
        validateNavigationUrl(`http://localhost:${previewPort}/preview`, {
            allowedPorts: parseAllowedPorts("80,443"),
            platformWebTarget: target,
        }),
        `http://localhost:${previewPort}/preview`,
    );
    assert.deepEqual(
        await resolveProxyTarget("localhost", previewPort, {
            allowedPorts: parseAllowedPorts("80,443"),
            platformWebTarget: { host: "web-client.core.svc.cluster.local", port: webPort, entryPort: previewPort },
        }),
        {
            mode: "tcp",
            host: "127.0.0.1",
            port: previewPort,
            label: "workspace-loopback",
        },
    );
    assert.throws(
        () =>
            validateNavigationUrl(`http://skynet-${webPort}.localhost:${webPort}/`, {
                allowedPorts: parseAllowedPorts("80,443"),
                platformWebTarget: target,
            }),
        /非测试子域/,
    );
    assert.throws(
        () =>
            validateNavigationUrl("http://skynet-test-0123456789ab-9999.localhost:9999/", {
                allowedPorts: parseAllowedPorts("80,443"),
                platformWebTarget: target,
            }),
        /端口与平台测试 Web 入口不一致/,
    );
    assert.throws(
        () =>
            validateNavigationUrl(validTestUrl, {
                allowedPorts: parseAllowedPorts("80,443"),
                platformWebTarget: null,
            }),
        /平台测试 Web 入口/,
    );

    const proxy = await startBrowserProxy({
        allowedPorts: parseAllowedPorts("80,443"),
        platformWebTarget: target,
    });
    const authHeader = `Basic ${Buffer.from(`${proxy.username}:${proxy.password}`).toString("base64")}`;
    const proxyGet = (targetUrl) =>
        new Promise((resolve, reject) => {
            const req = httpRequest(
                {
                    host: "127.0.0.1",
                    port: proxy.port,
                    method: "GET",
                    path: targetUrl,
                    headers: { "Proxy-Authorization": authHeader },
                },
                (res) => {
                    const chunks = [];
                    res.on("data", (chunk) => chunks.push(chunk));
                    res.on("end", () =>
                        resolve({ status: res.statusCode, body: Buffer.concat(chunks).toString("utf8") }),
                    );
                },
            );
            req.on("error", reject);
            req.end();
        });

    try {
        const okRes = await proxyGet(`http://skynet-test-0123456789ab-${webPort}.localhost:${webPort}/index.html`);
        assert.equal(okRes.status, 200);
        assert.equal(okRes.body, `web-host:skynet-test-0123456789ab-${webPort}.localhost:${webPort}:/index.html`);

        // 沙盒内访问 localhost 必须命中沙盒自身预览服务，而不是平台 Web 主站。
        const previewRes = await proxyGet(`http://localhost:${previewPort}/preview`);
        assert.equal(previewRes.status, 200);
        assert.equal(previewRes.body, `sandbox-preview:localhost:${previewPort}:/preview`);

        const mainDenied = await proxyGet(`http://skynet-${webPort}.localhost:${webPort}/auth/login`);
        assert.equal(mainDenied.status, 403);

        const wrongPort = await proxyGet(`http://skynet-test-0123456789ab-18788.localhost:${webPort}/`);
        assert.equal(wrongPort.status, 403);

        const arbitraryPort = await proxyGet("http://skynet-test-0123456789ab-9999.localhost:9999/");
        assert.equal(arbitraryPort.status, 403);
    } finally {
        await proxy.close();
        await new Promise((resolve) => previewServer.close(resolve));
        await new Promise((resolve) => webServer.close(resolve));
    }
});
