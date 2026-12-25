import assert from "node:assert/strict";
import { createServer as createHttpServer } from "node:http";
import { connect as netConnect } from "node:net";
import test from "node:test";
import { gzipSync } from "node:zlib";
import { parseAllowedPorts } from "../../deploy/browser/net_guard.mjs";
import {
    fetchWebPage,
    htmlToMarkdown,
    MAX_RAW_BYTES,
} from "../../deploy/project/web_fetch.mjs";

test("web_fetch 拦截私网/回环/元数据/非 HTTP 协议/非法端口与凭据 URL", async () => {
    const allowedPorts = parseAllowedPorts("80,443");
    for (const bad of [
        "",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "data:text/html,<h1>x</h1>",
        "http://user:pass@example.com/",
        "http://127.0.0.1/",
        "http://localhost/admin",
        "http://foo.localhost/",
        "http://[::1]/",
        "http://10.0.0.1/",
        "http://172.16.0.5/",
        "http://192.168.1.1/",
        "http://169.254.169.254/latest/meta-data/",
        "https://example.com:8443/",
    ]) {
        const res = await fetchWebPage(bad, { allowedPorts });
        assert.equal(res.ok, false, `应拒绝 ${bad}`);
    }

    const rebindRes = await fetchWebPage("http://rebind.example/secret", {
        allowedPorts,
        lookup: async () => [{ address: "169.254.169.254", family: 4 }],
    });
    assert.equal(rebindRes.ok, false);
    assert.match(rebindRes.error, /受限地址/);
});

test("web_fetch 严格按已校验公网 IP 直连、设置 Host/SNI 并清洗 HTML 与解压 gzip", async () => {
    const seenHosts = [];
    const server = createHttpServer((req, res) => {
        seenHosts.push(req.headers.host);
        if (req.url === "/docs") {
            const html = `<!doctype html><html><head><title>Skynet 文档 &amp; 指南</title></head><body>
                <script>alert("xss")</script>
                <style>.hidden{display:none}</style>
                <svg><path d="M0 0"/></svg>
                <noscript>no js</noscript>
                <h1>快速开始</h1>
                <p>查看 <a href="/guide">完整指南</a> 或 <a href="javascript:alert(1)">危险链接</a>。</p>
                <pre><code>console.log(1)</code></pre>
            </body></html>`;
            res.writeHead(200, {
                "Content-Type": "text/html; charset=utf-8",
                "Content-Encoding": "gzip",
            });
            res.end(gzipSync(Buffer.from(html, "utf8")));
            return;
        }
        if (req.url === "/binary") {
            res.writeHead(200, { "Content-Type": "image/png" });
            res.end(Buffer.from([0x89, 0x50, 0x4e, 0x47]));
            return;
        }
        if (req.url === "/huge") {
            res.writeHead(200, { "Content-Type": "text/plain; charset=utf-8" });
            res.end("a".repeat(MAX_RAW_BYTES + 1024));
            return;
        }
        if (req.url === "/redirect-private") {
            res.writeHead(302, { Location: "http://169.254.169.254/latest/meta-data/" });
            res.end();
            return;
        }
        if (req.url === "/redirect-rebind") {
            res.writeHead(302, { Location: "http://evil-hop.example/internal" });
            res.end();
            return;
        }
        if (req.url === "/redirect-loop") {
            res.writeHead(302, { Location: "/redirect-loop" });
            res.end();
            return;
        }
        if (req.url === "/redirect-ok") {
            res.writeHead(302, { Location: "/docs" });
            res.end();
            return;
        }
        res.writeHead(404, { "Content-Type": "text/plain" });
        res.end("not found");
    });
    await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
    const localPort = server.address().port;

    const dialedTargets = [];
    const lookup = async (hostname) => {
        if (hostname === "docs.example") return [{ address: "93.184.216.34", family: 4 }];
        if (hostname === "evil-hop.example") return [{ address: "10.0.0.8", family: 4 }];
        throw new Error(`unexpected host ${hostname}`);
    };
    const connect = (opts) => {
        dialedTargets.push({ host: opts.host, port: opts.port });
        // 测试桩仅在验证已向校验后公网 IP 发起建连后，把连接转到本地测试服务器以完成端到端 HTTP 验证。
        assert.equal(opts.host, "93.184.216.34");
        assert.equal(opts.port, 80);
        return netConnect({ host: "127.0.0.1", port: localPort });
    };

    try {
        const okRes = await fetchWebPage("http://docs.example/docs", {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup,
            connect,
        });
        assert.equal(okRes.ok, true);
        assert.equal(okRes.status, 200);
        assert.equal(okRes.title, "Skynet 文档 & 指南");
        assert.match(okRes.content, /# 快速开始/);
        assert.match(okRes.content, /\[完整指南\]\(http:\/\/docs\.example\/guide\)/);
        assert.doesNotMatch(okRes.content, /alert\("xss"\)/);
        assert.doesNotMatch(okRes.content, /display:none/);
        assert.doesNotMatch(okRes.content, /javascript:/);
        assert.equal(seenHosts[0], "docs.example");
        assert.equal(dialedTargets.length, 1);

        // 合法重定向每跳均重新解析与校验
        const redirOk = await fetchWebPage("http://docs.example/redirect-ok", {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup,
            connect,
        });
        assert.equal(redirOk.ok, true);
        assert.equal(redirOk.final_url, "http://docs.example/docs");
        assert.equal(redirOk.redirects, 1);

        // 302 跳转内网元数据 IP 被拦截
        const redirPriv = await fetchWebPage("http://docs.example/redirect-private", {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup,
            connect,
        });
        assert.equal(redirPriv.ok, false);
        assert.match(redirPriv.error, /内网或保留/);

        // 302 跳转新域名但 DNS 解析到内网 IP 被拦截
        const redirRebind = await fetchWebPage("http://docs.example/redirect-rebind", {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup,
            connect,
        });
        assert.equal(redirRebind.ok, false);
        assert.match(redirRebind.error, /受限地址/);

        // 超过 5 次重定向被拒绝
        const redirLoop = await fetchWebPage("http://docs.example/redirect-loop", {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup,
            connect,
        });
        assert.equal(redirLoop.ok, false);
        assert.match(redirLoop.error, /重定向次数超过上限/);

        // 二进制 Content-Type 被拒绝
        const binRes = await fetchWebPage("http://docs.example/binary", {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup,
            connect,
        });
        assert.equal(binRes.ok, false);
        assert.match(binRes.error, /非文本|二进制/);

        // 超过 2 MiB 原始响应被拒绝
        const hugeRes = await fetchWebPage("http://docs.example/huge", {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup,
            connect,
        });
        assert.equal(hugeRes.ok, false);
        assert.match(hugeRes.error, /上限/);

        // 验证 HTTPS 建连正确透传 servername（SNI）与 checkServerIdentity，并直连已校验公网 IP
        let capturedTls = null;
        await fetchWebPage("https://docs.example/docs", {
            allowedPorts: parseAllowedPorts("80,443"),
            lookup,
            connect: (opts) => {
                assert.equal(opts.host, "93.184.216.34");
                assert.equal(opts.port, 443);
                return netConnect({ host: "127.0.0.1", port: localPort });
            },
            tlsConnect: (tlsOpts) => {
                capturedTls = tlsOpts;
                tlsOpts.socket.destroy(new Error("tls_probe_done"));
                return tlsOpts.socket;
            },
        });
        assert.ok(capturedTls);
        assert.equal(capturedTls.servername, "docs.example");
        assert.equal(typeof capturedTls.checkServerIdentity, "function");
    } finally {
        server.close();
    }
});

test("htmlToMarkdown 正确剥离噪声标签并保留结构化文本", () => {
    const md = htmlToMarkdown(
        "<script>bad()</script><h2>标题</h2><ul><li>第一项</li><li>第二项</li></ul>",
        "https://example.com/",
    );
    assert.match(md, /## 标题/);
    assert.match(md, /- 第一项/);
    assert.doesNotMatch(md, /bad\(\)/);
});
