import { createConnection } from "node:net";

const SOCKET_PATH = process.env.SKYNET_BROWSER_SOCKET || "/tmp/skynet-browser-daemon.sock";
const REQUEST_LIMIT = 2 * 1024 * 1024;
const CONNECT_TIMEOUT_MS = 15_000;
const RETRY_INTERVAL_MS = 50;

let stdinEnded = false;
let activeSocket = null;
let finished = false;

function abortAndExit(code, message) {
    if (finished) return;
    finished = true;
    if (activeSocket && !activeSocket.destroyed) {
        activeSocket.destroy();
    }
    if (message) {
        process.stderr.write(`${message}\n`);
    }
    process.exit(code);
}

function readRequestFrame() {
    return new Promise((resolve, reject) => {
        const chunks = [];
        let total = 0;
        let expected = null;
        let settled = false;

        const onData = (chunk) => {
            if (settled) return;
            chunks.push(chunk);
            total += chunk.length;
            if (expected === null && total >= 4) {
                const combined = Buffer.concat(chunks, total);
                expected = combined.readUInt32BE(0);
                if (expected <= 0 || expected > REQUEST_LIMIT) {
                    settled = true;
                    cleanup();
                    reject(new Error("浏览器桥接请求长度无效"));
                    return;
                }
                chunks.length = 0;
                chunks.push(combined.subarray(4));
                total -= 4;
            }
            if (expected !== null && total >= expected) {
                settled = true;
                cleanup();
                const payload = Buffer.concat(chunks, total).subarray(0, expected);
                resolve(payload);
            }
        };

        const onEnd = () => {
            stdinEnded = true;
            if (!settled) {
                settled = true;
                cleanup();
                reject(new Error("浏览器桥接请求在读取完成前关闭"));
            }
        };

        const onError = (err) => {
            if (!settled) {
                settled = true;
                cleanup();
                reject(err);
            }
        };

        const cleanup = () => {
            process.stdin.off("data", onData);
            process.stdin.off("end", onEnd);
            process.stdin.off("close", onEnd);
            process.stdin.off("error", onError);
        };

        process.stdin.on("data", onData);
        process.stdin.on("end", onEnd);
        process.stdin.on("close", onEnd);
        process.stdin.on("error", onError);
    });
}

function connectDaemon() {
    const deadline = Date.now() + CONNECT_TIMEOUT_MS;
    return new Promise((resolve, reject) => {
        const attempt = () => {
            if (stdinEnded) {
                reject(new Error("浏览器请求已取消"));
                return;
            }
            const sock = createConnection(SOCKET_PATH);
            const onConnect = () => {
                sock.off("error", onError);
                resolve(sock);
            };
            const onError = (err) => {
                sock.destroy();
                if (stdinEnded) {
                    reject(new Error("浏览器请求已取消"));
                    return;
                }
                if (Date.now() < deadline && (err.code === "ENOENT" || err.code === "ECONNREFUSED" || err.code === "EAGAIN")) {
                    setTimeout(attempt, RETRY_INTERVAL_MS);
                    return;
                }
                reject(new Error(`连接浏览器守护进程失败: ${err.message}`));
            };
            sock.once("connect", onConnect);
            sock.once("error", onError);
        };
        attempt();
    });
}

async function main() {
    const payload = await readRequestFrame();

    // 读完首包请求后继续监听 stdin EOF：客户端取消时立即断连 daemon.sock 触发浏览器会话重置。
    const onCancel = () => {
        stdinEnded = true;
        abortAndExit(125);
    };
    process.stdin.on("end", onCancel);
    process.stdin.on("close", onCancel);
    process.stdin.resume();

    const sock = await connectDaemon();
    activeSocket = sock;
    if (stdinEnded) {
        abortAndExit(125);
        return;
    }

    const header = Buffer.allocUnsafe(4);
    header.writeUInt32BE(payload.length, 0);
    sock.write(Buffer.concat([header, payload]));

    const chunks = [];
    let total = 0;
    let expected = null;

    await new Promise((resolve, reject) => {
        sock.on("data", (chunk) => {
            if (finished) return;
            chunks.push(chunk);
            total += chunk.length;
            if (expected === null && total >= 4) {
                const combined = Buffer.concat(chunks, total);
                expected = combined.readUInt32BE(0);
                if (expected <= 0 || expected > REQUEST_LIMIT) {
                    reject(new Error("浏览器响应长度无效"));
                    return;
                }
                chunks.length = 0;
                chunks.push(combined.subarray(4));
                total -= 4;
            }
            if (expected !== null && total >= expected) {
                const body = Buffer.concat(chunks, total).subarray(0, expected);
                resolve(body);
            }
        });
        sock.on("error", (err) => reject(err));
        sock.on("close", () => {
            if (!finished) {
                reject(new Error("浏览器守护进程连接提前断开"));
            }
        });
    }).then((body) => {
        finished = true;
        process.stdin.off("end", onCancel);
        process.stdin.off("close", onCancel);
        sock.destroy();
        process.stdout.write(body, () => {
            process.exit(0);
        });
    });
}

main().catch((err) => {
    abortAndExit(125, err?.message || String(err));
});
