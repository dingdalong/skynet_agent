import assert from "node:assert/strict";
import { createServer as createHttpServer, request as httpRequest } from "node:http";
import { createServer as createNetServer, connect } from "node:net";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import {
    isBlockedIp,
    parseAllowedPorts,
    resolveProxyTarget,
    startBrowserProxy,
    validateNavigationUrl,
    webHostName,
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

test("validateNavigationUrl 校验协议、端口与 Web 宿主入口主机名", () => {
    const webHost = webHostName(18788);
    assert.equal(webHost, "skynet-18788.localhost");
    const opts = {
        webHostPort: 18788,
        webHostSocket: "/run/skynet-web-host/web-host.sock",
        allowedPorts: parseAllowedPorts("53,80,443"),
    };
    assert.equal(validateNavigationUrl("web-host", opts), `http://${webHost}:18788/`);
    assert.equal(validateNavigationUrl("skynet://web-host", opts), `http://${webHost}:18788/`);
    assert.equal(validateNavigationUrl(`http://${webHost}:18788/login`, opts), `http://${webHost}:18788/login`);
    assert.equal(validateNavigationUrl("http://127.0.0.1:5173/app", opts), "http://127.0.0.1:5173/app");
    assert.equal(validateNavigationUrl("https://example.com/docs", opts), "https://example.com/docs");

    for (const bad of [
        "",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "chrome://settings",
        "data:text/html,<h1>hi</h1>",
        "http://127.0.0.1:18788/",
        "http://localhost:18788/",
        "http://[::1]:18788/",
        `http://${webHost}:5173/`,
        "http://skynet-18789.localhost:18789/",
        "http://127.0.0.1:18083/",
        "http://127.0.0.1:18081/",
        "http://169.254.169.254/latest/meta-data/",
        "http://10.0.0.2/",
        "https://example.com:8443/",
    ]) {
        assert.throws(() => validateNavigationUrl(bad, opts), `应拒绝 ${bad}`);
    }
});

test("resolveProxyTarget 按 Web 宿主入口主机名分流并阻止 DNS 解析到内网地址", async () => {
    const webHostTarget = await resolveProxyTarget(webHostName(18788), 18788, {
        webHostPort: 18788,
        webHostSocket: "/run/skynet-web-host/web-host.sock",
        allowedPorts: parseAllowedPorts("80,443"),
    });
    assert.deepEqual(webHostTarget, {
        mode: "unix",
        path: "/run/skynet-web-host/web-host.sock",
        label: "web-host",
    });

    await assert.rejects(
        resolveProxyTarget("127.0.0.1", 18788, {
            webHostPort: 18788,
            webHostSocket: "/run/skynet-web-host/web-host.sock",
            allowedPorts: parseAllowedPorts("80,443"),
        }),
        /web-host/,
    );
    await assert.rejects(
        resolveProxyTarget(webHostName(18788), 5173, {
            webHostPort: 18788,
            webHostSocket: "/run/skynet-web-host/web-host.sock",
            allowedPorts: parseAllowedPorts("80,443"),
        }),
        /非宿主端口/,
    );
    // 其他部署的入口主机名不是本机 Web 宿主，按普通外部地址处理，不能进入宿主桥接。
    await assert.rejects(
        resolveProxyTarget(webHostName(18789), 18789, {
            webHostPort: 18788,
            webHostSocket: "/run/skynet-web-host/web-host.sock",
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

test("startBrowserProxy 校验代理鉴权、路由项目回环端口、Web 宿主 Unix Socket 与 CONNECT 隧道", async () => {
    const dir = mkdtempSync(join(tmpdir(), "skynet-browser-proxy-"));
    const webHostSock = join(dir, "web-host.sock");

    const devServer = createHttpServer((req, res) => {
        const headers = { "Content-Type": "text/plain" };
        if (req.url === "/spoof-proxy-error") {
            headers["X-Skynet-Proxy-Error"] = "spoofed";
        }
        res.writeHead(200, headers);
        res.end(`dev:${req.url}`);
    });
    await new Promise((resolve) => devServer.listen(0, "127.0.0.1", resolve));
    const devPort = devServer.address().port;

    const webHostServer = createHttpServer((req, res) => {
        res.writeHead(200, { "Content-Type": "text/plain" });
        res.end(`webhost:${req.headers.host}:${req.url}`);
    });
    webHostServer.on("upgrade", (req, socket) => {
        socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: echo\r\nConnection: Upgrade\r\n\r\n");
        socket.pipe(socket);
    });
    await new Promise((resolve) => webHostServer.listen(webHostSock, resolve));

    const fakeWebHostPort = 29788;
    const proxy = await startBrowserProxy({
        webHostPort: fakeWebHostPort,
        webHostSocket: webHostSock,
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
        // 1. 未带鉴权头的请求必须返回 407（防止共享网络命名空间的 workspace 容器滥用代理）。
        const unauth = await proxyGet(`http://127.0.0.1:${devPort}/hello`);
        assert.equal(unauth.status, 407);

        // 2. 带鉴权访问项目本地开发端口成功，且剥离上游伪造的 X-Skynet-Proxy-Error 头。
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

        // 3. 访问 skynet-<宿主端口>.localhost:<宿主端口> 走 Unix Socket 桥接并保留 Host 头；回环地址直接访问宿主端口被拒绝。
        const webHost = webHostName(fakeWebHostPort);
        const hostRes = await proxyGet(`http://${webHost}:${fakeWebHostPort}/index.html`, {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(hostRes.status, 200);
        assert.equal(hostRes.body, `webhost:${webHost}:${fakeWebHostPort}:/index.html`);

        const loopbackHostRes = await proxyGet(`http://127.0.0.1:${fakeWebHostPort}/index.html`, {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(loopbackHostRes.status, 403);

        // 4. 阻止平台内部端口与解析到元数据 IP 的外部域名。
        const internal = await proxyGet("http://127.0.0.1:18083/", {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(internal.status, 403);

        const ssrf = await proxyGet("http://rebind.example/", {
            "Proxy-Authorization": authHeader,
        });
        assert.equal(ssrf.status, 403);

        // 5. CONNECT 隧道访问 Web 宿主入口主机名走 Unix Socket（用于 WebSocket / HTTPS）。
        const tunnelReply = await new Promise((resolve, reject) => {
            const sock = connect({ host: "127.0.0.1", port: proxy.port });
            let stage = "connect";
            let buffer = "";
            sock.on("connect", () => {
                sock.write(
                    `CONNECT ${webHost}:${fakeWebHostPort} HTTP/1.1\r\n` +
                        `Host: ${webHost}:${fakeWebHostPort}\r\n` +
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
                        `GET /agent HTTP/1.1\r\nHost: ${webHost}:${fakeWebHostPort}\r\nUpgrade: echo\r\nConnection: Upgrade\r\n\r\n`,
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
    } finally {
        await proxy.close();
        await new Promise((resolve) => devServer.close(resolve));
        await new Promise((resolve) => webHostServer.close(resolve));
        rmSync(dir, { recursive: true, force: true });
    }
});
