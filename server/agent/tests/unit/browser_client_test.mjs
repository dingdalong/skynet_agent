import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const CLIENT_SCRIPT = resolve(dirname(fileURLToPath(import.meta.url)), "../../deploy/browser/client.mjs");

function frame(payload) {
    const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload, "utf8");
    const header = Buffer.allocUnsafe(4);
    header.writeUInt32BE(body.length, 0);
    return Buffer.concat([header, body]);
}

test("client.mjs 在通过管道输出约 900 KB 响应时完整写出后再退出", async () => {
    const dir = mkdtempSync(join(tmpdir(), "skynet-browser-client-"));
    const socketPath = join(dir, "browser.sock");
    const largePayload = JSON.stringify({
        ok: true,
        action: "screenshot",
        bytes: 675_000,
        image_base64: "A".repeat(900_000),
    });
    const expectedBuffer = Buffer.from(largePayload, "utf8");
    assert.ok(expectedBuffer.length > 900_000);

    const server = createServer((socket) => {
        const chunks = [];
        let total = 0;
        let expected = null;
        socket.on("data", (chunk) => {
            chunks.push(chunk);
            total += chunk.length;
            if (expected === null && total >= 4) {
                const combined = Buffer.concat(chunks, total);
                expected = combined.readUInt32BE(0);
                chunks.length = 0;
                chunks.push(combined.subarray(4));
                total -= 4;
            }
            if (expected !== null && total >= expected) {
                socket.end(frame(expectedBuffer));
            }
        });
    });

    await new Promise((resolveListen, rejectListen) => {
        server.once("error", rejectListen);
        server.listen(socketPath, resolveListen);
    });

    try {
        const child = spawn(process.execPath, [CLIENT_SCRIPT], {
            env: { ...process.env, SKYNET_BROWSER_SOCKET: socketPath },
            stdio: ["pipe", "pipe", "pipe"],
        });

        const stdoutChunks = [];
        const stderrChunks = [];
        child.stdout.on("data", (chunk) => stdoutChunks.push(chunk));
        child.stderr.on("data", (chunk) => stderrChunks.push(chunk));

        // 保持 stdin 打开直到子进程正常退出，模拟 broker 正常执行路径。
        child.stdin.write(frame(JSON.stringify({ action: "screenshot", session_id: "s-large" })));

        const exitCode = await new Promise((resolveExit, rejectExit) => {
            child.once("error", rejectExit);
            child.once("close", (code) => resolveExit(code));
        });

        assert.equal(exitCode, 0, `stderr: ${Buffer.concat(stderrChunks).toString("utf8")}`);
        const output = Buffer.concat(stdoutChunks);
        assert.equal(output.length, expectedBuffer.length);
        assert.deepEqual(output, expectedBuffer);
        const parsed = JSON.parse(output.toString("utf8"));
        assert.equal(parsed.ok, true);
        assert.equal(parsed.image_base64.length, 900_000);
    } finally {
        await new Promise((resolveClose) => server.close(resolveClose));
        rmSync(dir, { recursive: true, force: true });
    }
});

test("client.mjs 在等待响应期间收到 stdin EOF 时立即断开与守护进程的连接", async () => {
    const dir = mkdtempSync(join(tmpdir(), "skynet-browser-client-cancel-"));
    const socketPath = join(dir, "browser.sock");
    let daemonSocketClosed = false;
    let resolveDaemonClosed;
    const daemonClosedPromise = new Promise((resolveClosed) => {
        resolveDaemonClosed = resolveClosed;
    });

    const server = createServer((socket) => {
        socket.on("close", () => {
            daemonSocketClosed = true;
            resolveDaemonClosed();
        });
        socket.on("data", () => {
            // 故意挂起不响应，模拟长耗时浏览器动作。
        });
    });

    await new Promise((resolveListen, rejectListen) => {
        server.once("error", rejectListen);
        server.listen(socketPath, resolveListen);
    });

    try {
        const child = spawn(process.execPath, [CLIENT_SCRIPT], {
            env: { ...process.env, SKYNET_BROWSER_SOCKET: socketPath },
            stdio: ["pipe", "pipe", "pipe"],
        });

        child.stdin.write(frame(JSON.stringify({ action: "click", session_id: "s-cancel" })));
        await new Promise((r) => setTimeout(r, 120));
        assert.equal(daemonSocketClosed, false);

        // 关闭 stdin 模拟 broker 取消操作。
        child.stdin.end();

        await Promise.race([
            daemonClosedPromise,
            new Promise((_, reject) => setTimeout(() => reject(new Error("等待守护进程连接关闭超时")), 2000)),
        ]);
        assert.equal(daemonSocketClosed, true);

        const exitCode = await new Promise((resolveExit, rejectExit) => {
            child.once("error", rejectExit);
            child.once("close", (code) => resolveExit(code));
        });
        assert.equal(exitCode, 0);
    } finally {
        await new Promise((resolveClose) => server.close(resolveClose));
        rmSync(dir, { recursive: true, force: true });
    }
});
