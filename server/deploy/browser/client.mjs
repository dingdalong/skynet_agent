import { connect } from "node:net";

const SOCKET_PATH = process.env.SKYNET_BROWSER_SOCKET || "/tmp/browser.sock";
const LIMIT = 2 * 1024 * 1024;
const TIMEOUT_MS = 120_000;

function readFramedStdin() {
    return new Promise((resolve, reject) => {
        const chunks = [];
        let total = 0;
        let expected = null;
        let finished = false;

        const finish = (fn, value) => {
            if (finished) return;
            finished = true;
            process.stdin.off("data", onData);
            process.stdin.off("end", onEnd);
            process.stdin.off("error", onError);
            fn(value);
        };

        const onData = (chunk) => {
            chunks.push(chunk);
            total += chunk.length;
            if (expected === null && total >= 4) {
                const combined = Buffer.concat(chunks, total);
                expected = combined.readUInt32BE(0);
                if (expected <= 0 || expected > LIMIT) {
                    finish(reject, new Error("浏览器请求过长或无效"));
                    return;
                }
                chunks.length = 0;
                chunks.push(combined.subarray(4));
                total -= 4;
            }
            if (expected !== null && total >= expected) {
                const payload = Buffer.concat(chunks, total).subarray(0, expected);
                finish(resolve, payload);
            }
        };

        const onEnd = () => {
            finish(reject, new Error("浏览器请求输入不完整"));
        };

        const onError = (error) => finish(reject, error);

        process.stdin.on("data", onData);
        process.stdin.on("end", onEnd);
        process.stdin.on("error", onError);
        process.stdin.resume();
    });
}

function connectWithRetry(deadline) {
    return new Promise((resolve, reject) => {
        const attempt = () => {
            const socket = connect({ path: SOCKET_PATH });
            socket.once("connect", () => resolve(socket));
            socket.once("error", (error) => {
                socket.destroy();
                if (Date.now() < deadline && (error.code === "ENOENT" || error.code === "ECONNREFUSED")) {
                    setTimeout(attempt, 50);
                    return;
                }
                reject(error);
            });
        };
        attempt();
    });
}

try {
    const payload = await readFramedStdin();
    const socket = await connectWithRetry(Date.now() + 15_000);
    const timer = setTimeout(() => {
        socket.destroy(new Error("浏览器操作超时"));
    }, TIMEOUT_MS);

    // Abort in-flight browser work immediately if the broker cancels stdin.
    process.stdin.once("end", () => socket.destroy());
    process.stdin.once("close", () => socket.destroy());

    const header = Buffer.allocUnsafe(4);
    header.writeUInt32BE(payload.length, 0);
    socket.write(Buffer.concat([header, payload]));

    const responseChunks = [];
    let responseTotal = 0;
    let responseExpected = null;

    await new Promise((resolve, reject) => {
        socket.on("data", (chunk) => {
            responseChunks.push(chunk);
            responseTotal += chunk.length;
            if (responseExpected === null && responseTotal >= 4) {
                const combined = Buffer.concat(responseChunks, responseTotal);
                responseExpected = combined.readUInt32BE(0);
                if (responseExpected <= 0 || responseExpected > 8 * 1024 * 1024) {
                    reject(new Error("浏览器响应过大或无效"));
                    socket.destroy();
                    return;
                }
                responseChunks.length = 0;
                responseChunks.push(combined.subarray(4));
                responseTotal -= 4;
            }
            if (responseExpected !== null && responseTotal >= responseExpected) {
                const body = Buffer.concat(responseChunks, responseTotal).subarray(0, responseExpected);
                clearTimeout(timer);
                process.stdout.write(body);
                socket.end();
                resolve();
            }
        });
        socket.on("error", (error) => {
            clearTimeout(timer);
            reject(error);
        });
        socket.on("end", () => {
            clearTimeout(timer);
            if (responseExpected === null || responseTotal < responseExpected) {
                reject(new Error("浏览器守护进程连接中断"));
            }
        });
    });
    process.exit(0);
} catch (error) {
    process.stdout.write(JSON.stringify({ ok: false, error: error?.message || String(error) }));
    process.exit(0);
}
