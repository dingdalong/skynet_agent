#!/bin/sh
set -eu

# 独立隔离测试项目外网回源冒烟验收（明文回环模拟反代回源，真实公网 TLS/WSS 留待上线交付验证）：
# 1) 验证 server/start.sh 对非法 LOCAL_ENTRY_CIDR / PUBLIC_ORIGIN / REAL_IP_HEADER 启动期 fail-closed；
# 2) 使用带 skynet-agent 字样的外网域名（防项目名替换误改）在独立测试项目部署真实集群；
# 3) 验证经 local-entry -> web-client -> 真实 Gateway 的模拟 HTTPS 回源登录返回 HttpOnly; SameSite=Strict; Secure Cookie、
#    原生 Bearer 无 Origin 透传 + 明文 WS Upgrade（HTTP 101）及真实帧双向收发（Ping/Pong + UserManagementSelfReq/Res）、
#    Nginx /apps/ 64 MiB 请求体放行至 Gateway 鉴权路由（精确 404）与 64 MiB+1 返 413 边界（完整 64 MiB Echo 流式上传与 SHA-256 由 k8s-apps-e2e.mjs 覆盖）、
#    以及真实沙盒 Pod 访问外网域与主域返 403。

server_root=$(CDPATH= cd -P "$(dirname "$0")/../.." && pwd)
repo_root=$(CDPATH= cd -P "$server_root/.." && pwd)
cd "$repo_root"

kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
}

# 1. start.sh 启动期参数校验负测（无需触碰集群）。
assert_start_rejected() {
    label=$1
    shift
    if env IGNORE_DEPLOY_ENV=1 "$@" sh "$server_root/start.sh" >/dev/null 2>&1; then
        echo "预期 start.sh 拒绝非法配置（${label}），但实际未失败" >&2
        exit 1
    fi
}
assert_start_rejected "wide LOCAL_ENTRY_CIDR" LOCAL_ENTRY_CIDR="10.42.0.0/16"
assert_start_rejected "http PUBLIC_ORIGIN" PUBLIC_ORIGIN="http://skynet.example.com"
assert_start_rejected "path PUBLIC_ORIGIN" PUBLIC_ORIGIN="https://skynet.example.com/bad"
assert_start_rejected "unsupported REAL_IP_HEADER" PUBLIC_ORIGIN="https://skynet.example.com" REAL_IP_HEADER="X-Real-IP"
echo "[PASS] start.sh 外网参数 fail-closed 校验通过"

# 2. 分配独立测试项目与空闲端口。
export IGNORE_DEPLOY_ENV=1
export APP_PROJECT="skynet-test-ext-$(date +%s)-$$"
export CORE_NAMESPACE="${APP_PROJECT}-core"
export APPS_NAMESPACE="${APP_PROJECT}-apps"
export REGISTRY="${REGISTRY:-registry.skynet-registry.svc:15000}"
export LOCAL_REGISTRY_PUSH="${LOCAL_REGISTRY_PUSH:-127.0.0.1:15000}"
export AGENT_PUSH_IMAGE="${LOCAL_REGISTRY_PUSH}/${APP_PROJECT}-agent:test"
export PUBLIC_ORIGIN="https://skynet-agent.example.com"
export REAL_IP_HEADER="CF-Connecting-IP"

cleanup() {
    result=$?
    trap - EXIT
    sh "$server_root/tests/integration/clean_test_projects.sh" "$APP_PROJECT" >/dev/null 2>&1 || true
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ports=$(node -e '
const { createServer } = require("node:net");
const servers = [createServer(), createServer(), createServer()];
Promise.all(servers.map((s) => new Promise((r) => s.listen(0, "127.0.0.1", () => r(s.address().port)))))
    .then((ps) => { console.log(ps.join(" ")); servers.forEach((s) => s.close()); });
')
set -- $ports
export GATEWAY_PORT=$1
export WEB_CLIENT_PORT=$2
export GITEA_REGISTRY_ENTRY_PORT=$3

sh "$server_root/start.sh"

# 确认 PUBLIC_ORIGIN 未被通用 skynet-agent -> APP_PROJECT 替换误改。
actual_po=$(kctl -n "$CORE_NAMESPACE" get deploy/web-client -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="PUBLIC_ORIGIN")].value}')
if [ "$actual_po" != "$PUBLIC_ORIGIN" ]; then
    echo "PUBLIC_ORIGIN 被误改: expected=${PUBLIC_ORIGIN} actual=${actual_po}" >&2
    exit 1
fi
echo "[PASS] PUBLIC_ORIGIN 在改名测试项目中保持完整（${actual_po}）"

bootstrap_key=$(kctl -n "$CORE_NAMESPACE" logs deploy/gateway | sed -n 's/.*首次超管注册 key=\([0-9a-f]*\).*/\1/p' | tail -n 1)
if [ -z "$bootstrap_key" ]; then
    echo "未在 gateway 日志中找到首次超管注册 key" >&2
    exit 1
fi

# 3. 经 local-entry (127.0.0.1:WEB_CLIENT_PORT) -> web-client -> 真实 Gateway 执行模拟 HTTPS 回源冒烟（不含公网 TLS）：
#    - Web 首次超管注册与登录：校验 Set-Cookie 含 HttpOnly、SameSite=Strict、Secure；
#    - 原生无 Origin Bearer 登录 + 明文 WS Upgrade（HTTP 101）+ Ping/Pong 与 UserManagementSelfReq/Res 真实帧双向收发；
#    - Nginx /apps/ 64 MiB 请求体穿透至 Gateway 路由（精确返 404 JSON，非 401/403/413/5xx）与 64 MiB+1 返 413 边界；
#    - 真实沙盒 Pod 直连 web-client Service：访问外网域与本机主域均返回 403、合法测试子域返 200。
admin_pass=$(openssl rand -hex 16)
EXT_WEB_PORT="$WEB_CLIENT_PORT" \
EXT_BOOTSTRAP_KEY="$bootstrap_key" \
EXT_ADMIN_PASS="$admin_pass" \
EXT_CORE_NS="$CORE_NAMESPACE" \
EXT_APPS_NS="$APPS_NAMESPACE" \
EXT_PUBLIC_HOST="skynet-agent.example.com" \
node --input-type=module - <<'NODE'
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import http from "node:http";

const webPort = Number(process.env.EXT_WEB_PORT);
const bootstrapKey = process.env.EXT_BOOTSTRAP_KEY;
const adminPass = process.env.EXT_ADMIN_PASS;
const coreNs = process.env.EXT_CORE_NS;
const appsNs = process.env.EXT_APPS_NS;
const publicHost = process.env.EXT_PUBLIC_HOST;

const kctlRun = (args, input) => {
    const full = process.env.KUBE_CONTEXT ? ["--context", process.env.KUBE_CONTEXT, ...args] : args;
    return execFileSync("kubectl", full, { input, encoding: "utf8" });
};

function req({ path, method = "GET", headers = {}, body = "" }) {
    return new Promise((resolve, reject) => {
        const h = { ...headers };
        if (body && !h["Content-Length"]) h["Content-Length"] = String(Buffer.byteLength(body));
        const r = http.request({ host: "127.0.0.1", port: webPort, path, method, headers: h }, (res) => {
            const chunks = [];
            res.on("data", (c) => chunks.push(c));
            res.on("end", () => {
                const text = Buffer.concat(chunks).toString("utf8");
                let json = null;
                try { json = text ? JSON.parse(text) : null; } catch {}
                resolve({ status: res.statusCode ?? 0, headers: res.headers, text, json });
            });
        });
        r.on("error", reject);
        if (body) r.write(body);
        r.end();
    });
}

// (a) Web 首次超管注册 -> 校验真实 Gateway 返回的 Secure Cookie。
const reg = await req({
    path: "/auth/register",
    method: "POST",
    headers: {
        Host: publicHost,
        Origin: `https://${publicHost}`,
        "X-Forwarded-Proto": "https",
        "CF-Connecting-IP": "198.51.100.88",
        "X-Skynet-Auth": "1",
        "Content-Type": "application/json",
    },
    body: JSON.stringify({
        username: "ext-admin",
        password: adminPass,
        bootstrap_key: bootstrapKey,
        remember_me: true,
    }),
});
assert.equal(reg.status, 200, `注册失败: ${reg.text}`);
assert.equal(reg.json?.ok, true, `注册未通过: ${reg.text}`);
const setCookie = String((Array.isArray(reg.headers["set-cookie"]) ? reg.headers["set-cookie"][0] : reg.headers["set-cookie"]) ?? "");
assert.ok(setCookie.includes("skynet_session_v1="), `缺少会话 Cookie: ${setCookie}`);
assert.ok(setCookie.includes("HttpOnly"), `缺少 HttpOnly: ${setCookie}`);
assert.ok(setCookie.includes("SameSite=Strict"), `缺少 SameSite=Strict: ${setCookie}`);
assert.ok(setCookie.includes("Secure"), `外网 HTTPS 必须签发 Secure Cookie: ${setCookie}`);
console.log("[PASS] 真实 Gateway 外网 HTTPS 登录签发 HttpOnly; SameSite=Strict; Secure Cookie");

// (a2) 同一部署同时支持本机 localhost:<port> 登录（签发按端口后缀 Cookie 且不带 Secure）与 127.0.0.1 别名跳转。
const localAlias = await req({
    path: "/?k=1",
    method: "GET",
    headers: { Host: `127.0.0.1:${webPort}` },
});
assert.equal(localAlias.status, 302, `127.0.0.1 别名应 302，实际=${localAlias.status}`);
assert.equal(localAlias.headers.location, `http://localhost:${webPort}/?k=1`);

const localLogin = await req({
    path: "/auth/login",
    method: "POST",
    headers: {
        Host: `localhost:${webPort}`,
        Origin: `http://localhost:${webPort}`,
        "X-Skynet-Auth": "1",
        "Content-Type": "application/json",
    },
    body: JSON.stringify({ username: "ext-admin", password: adminPass, remember_me: false }),
});
assert.equal(localLogin.status, 200, `本机 localhost 登录失败: ${localLogin.text}`);
assert.equal(localLogin.json?.ok, true, `本机 localhost 登录未通过: ${localLogin.text}`);
const localSetCookie = String((Array.isArray(localLogin.headers["set-cookie"]) ? localLogin.headers["set-cookie"][0] : localLogin.headers["set-cookie"]) ?? "");
assert.ok(localSetCookie.startsWith(`skynet_session_v1_${webPort}=`), `本机登录应签发按端口 Cookie: ${localSetCookie}`);
assert.ok(!localSetCookie.includes("Secure"), `本机 HTTP 登录不应带 Secure: ${localSetCookie}`);
console.log("[PASS] 同一部署并存本机 localhost 按端口 Cookie 登录与 127.0.0.1 别名跳转通过");

// (b) 原生无 Origin Bearer 登录 + WS Upgrade 建连。
const nativeLogin = await req({
    path: "/auth/login",
    method: "POST",
    headers: {
        Host: publicHost,
        "X-Forwarded-Proto": "https",
        "CF-Connecting-IP": "198.51.100.89",
        "X-Skynet-Auth": "1",
        "X-Skynet-Auth-Mode": "bearer",
        "Content-Type": "application/json",
    },
    body: JSON.stringify({ username: "ext-admin", password: adminPass, remember_me: true }),
});
assert.equal(nativeLogin.status, 200, `原生登录失败: ${nativeLogin.text}`);
assert.equal(typeof nativeLogin.json?.token, "string");
const bearer = nativeLogin.json.token;

const { socket: wsSocket, head: wsHead } = await new Promise((resolve, reject) => {
    const upgradeReq = http.request({
        host: "127.0.0.1",
        port: webPort,
        path: "/agent",
        method: "GET",
        headers: {
            Host: publicHost,
            "X-Forwarded-Proto": "https",
            "CF-Connecting-IP": "198.51.100.89",
            Authorization: `Bearer ${bearer}`,
            Upgrade: "websocket",
            Connection: "Upgrade",
            "Sec-WebSocket-Key": randomBytes(16).toString("base64"),
            "Sec-WebSocket-Version": "13",
        },
    });
    upgradeReq.once("upgrade", (res, socket, head) => {
        assert.equal(res.statusCode, 101);
        resolve({ socket, head: head ?? Buffer.alloc(0) });
    });
    upgradeReq.once("response", (res) => {
        res.resume();
        reject(new Error(`WS Upgrade 失败: HTTP ${res.statusCode}`));
    });
    upgradeReq.once("error", reject);
    upgradeReq.end();
});

// RFC 6455 帧编码/解码工具（验证经 local-entry -> web-client -> 真实 Gateway 的双向帧收发）。
const fnv1a32 = (str) => {
    let h = 0x811c9dc5;
    for (const byte of Buffer.from(str, "utf8")) {
        h ^= byte;
        h = Math.imul(h, 0x01000193) >>> 0;
    }
    return h >>> 0;
};
const encodeMaskedWsFrame = (opcode, payload) => {
    const len = payload.length;
    const mask = randomBytes(4);
    let header;
    if (len < 126) {
        header = Buffer.from([0x80 | opcode, 0x80 | len]);
    } else if (len < 65536) {
        header = Buffer.alloc(4);
        header[0] = 0x80 | opcode;
        header[1] = 0x80 | 126;
        header.writeUInt16BE(len, 2);
    } else {
        throw new Error(`测试帧过长: ${len}`);
    }
    const masked = Buffer.allocUnsafe(len);
    for (let i = 0; i < len; i++) masked[i] = payload[i] ^ mask[i & 3];
    return Buffer.concat([header, mask, masked]);
};
let wsBuf = Buffer.from(wsHead);
const tryReadWsFrame = () => {
    if (wsBuf.length < 2) return null;
    const opcode = wsBuf[0] & 0x0f;
    const masked = (wsBuf[1] & 0x80) !== 0;
    let len = wsBuf[1] & 0x7f;
    let off = 2;
    if (len === 126) {
        if (wsBuf.length < 4) return null;
        len = wsBuf.readUInt16BE(2);
        off = 4;
    } else if (len === 127) {
        if (wsBuf.length < 10) return null;
        len = Number(wsBuf.readBigUInt64BE(2));
        off = 10;
    }
    const total = off + (masked ? 4 : 0) + len;
    if (wsBuf.length < total) return null;
    let payload = wsBuf.subarray(off + (masked ? 4 : 0), total);
    if (masked) {
        const m = wsBuf.subarray(off, off + 4);
        payload = Buffer.from(payload);
        for (let i = 0; i < payload.length; i++) payload[i] ^= m[i & 3];
    } else {
        payload = Buffer.from(payload);
    }
    wsBuf = wsBuf.subarray(total);
    return { opcode, payload };
};
const readWsFrame = (timeoutMs = 10000) =>
    new Promise((resolve, reject) => {
        const immediate = tryReadWsFrame();
        if (immediate) return resolve(immediate);
        const timer = setTimeout(() => {
            cleanup();
            reject(new Error("等待 Gateway WebSocket 帧超时"));
        }, timeoutMs);
        const onData = (chunk) => {
            wsBuf = Buffer.concat([wsBuf, chunk]);
            const frame = tryReadWsFrame();
            if (frame) {
                cleanup();
                resolve(frame);
            }
        };
        const onError = (err) => {
            cleanup();
            reject(err);
        };
        const onClose = () => {
            cleanup();
            reject(new Error("等待 WebSocket 帧期间连接意外关闭"));
        };
        const cleanup = () => {
            clearTimeout(timer);
            wsSocket.off("data", onData);
            wsSocket.off("error", onError);
            wsSocket.off("close", onClose);
        };
        wsSocket.on("data", onData);
        wsSocket.once("error", onError);
        wsSocket.once("close", onClose);
    });

// 1) 协议层 Ping -> Pong 往返。
const pingBody = Buffer.from("ext-ws-ping", "utf8");
wsSocket.write(encodeMaskedWsFrame(0x9, pingBody));
const pongFrame = await readWsFrame();
assert.equal(pongFrame.opcode, 0xA, `预期 Pong 帧(0xA)，实际 opcode=0x${pongFrame.opcode.toString(16)}`);
assert.equal(pongFrame.payload.toString("utf8"), "ext-ws-ping");

// 2) 业务层二进制帧 UserManagementSelfReq -> UserManagementSelfRes 往返。
const appIdBuf = Buffer.from("user-management", "utf8");
const reqWire = Buffer.alloc(1 + 4 + 1 + appIdBuf.length + 4);
reqWire.writeUInt8(1, 0); // Frame.request
reqWire.writeUInt32BE(1, 1); // message_id = 1
reqWire.writeUInt8(appIdBuf.length, 5);
appIdBuf.copy(reqWire, 6);
reqWire.writeUInt32BE(fnv1a32("skynet.agent.v1.UserManagementSelfReq"), 6 + appIdBuf.length);
wsSocket.write(encodeMaskedWsFrame(0x2, reqWire));
const resFrame = await readWsFrame();
assert.equal(resFrame.opcode, 0x2, `预期二进制响应帧(0x2)，实际 opcode=0x${resFrame.opcode.toString(16)}`);
assert.equal(resFrame.payload.readUInt8(0), 2, "响应帧类别应为 Frame.response(2)");
assert.equal(resFrame.payload.readUInt32BE(1), 1, "响应消息 ID 应匹配 1");
const resAppLen = resFrame.payload.readUInt8(5);
const resAppId = resFrame.payload.subarray(6, 6 + resAppLen).toString("utf8");
assert.equal(resAppId, "user-management");
const resTypeHash = resFrame.payload.readUInt32BE(6 + resAppLen);
assert.equal(resTypeHash, fnv1a32("skynet.agent.v1.UserManagementSelfRes"));
const resProto = resFrame.payload.subarray(10 + resAppLen).toString("utf8");
assert.ok(resProto.includes("super_admin"), `UserManagementSelfRes 应返回 super_admin 角色，实际=${resProto}`);
console.log("[PASS] 模拟 HTTPS 回源下原生端 Bearer 登录、明文 WS Upgrade(101)与双向帧收发（Ping/Pong + UserManagementSelfReq/Res）通过");

// (c) 验证外网 Nginx /apps/ 通道请求体大小边界（不安装 Echo，完整 64 MiB Echo 上传与 SHA-256 校验在 k8s-apps-e2e.mjs）：
//     - 精确 64 MiB 必须穿透 web-client Nginx 与 Gateway 鉴权并到达未安装应用查找，精确返回 Gateway JSON 404（绝不能误过 401/403/413/5xx）；
//     - 64 MiB + 1 字节被 web-client Nginx 立即返回 413。
const sendSizedProbe = (size, timeoutMs = 15000) =>
    new Promise((resolve, reject) => {
        const chunk = Buffer.alloc(64 * 1024, 0x61);
        let remaining = size;
        let settled = false;
        let gotResponse = false;
        let pumpTimer = null;
        const finish = (err, value) => {
            if (settled) return;
            settled = true;
            clearTimeout(deadlineTimer);
            if (pumpTimer) clearTimeout(pumpTimer);
            if (err) {
                r.destroy();
                reject(err);
            } else {
                resolve(value);
            }
        };
        const r = http.request(
            {
                host: "127.0.0.1",
                port: webPort,
                path: "/apps/echo/upload-probe",
                method: "POST",
                headers: {
                    Host: publicHost,
                    "X-Forwarded-Proto": "https",
                    "CF-Connecting-IP": "198.51.100.89",
                    "X-Skynet-Auth": "1",
                    Authorization: `Bearer ${bearer}`,
                    "Content-Type": "application/octet-stream",
                    "Content-Length": String(size),
                },
            },
            (res) => {
                gotResponse = true;
                if (pumpTimer) clearTimeout(pumpTimer);
                const chunks = [];
                res.on("data", (c) => chunks.push(c));
                res.on("end", () => {
                    const out = { status: res.statusCode ?? 0, text: Buffer.concat(chunks).toString("utf8") };
                    r.destroy();
                    finish(null, out);
                });
            },
        );
        const deadlineTimer = setTimeout(() => {
            finish(new Error(`请求体边界探测超时（size=${size}, timeoutMs=${timeoutMs}）`));
        }, timeoutMs);
        r.on("error", (err) => {
            if (gotResponse && (err?.code === "EPIPE" || err?.code === "ECONNRESET")) return;
            finish(err);
        });
        const pump = () => {
            if (settled || gotResponse) return;
            if (remaining <= 0) {
                r.end();
                return;
            }
            const piece = remaining >= chunk.length ? chunk : chunk.subarray(0, remaining);
            remaining -= piece.length;
            if (r.write(piece)) {
                setImmediate(pump);
            } else {
                r.once("drain", pump);
            }
        };
        r.flushHeaders();
        pumpTimer = setTimeout(pump, 20);
    });
const probe64m = await sendSizedProbe(64 * 1024 * 1024);
assert.equal(probe64m.status, 404, `64 MiB 必须穿过 Nginx 与 Gateway 鉴权到达未安装应用路由并精确返 404，实际=${probe64m.status} body=${probe64m.text}`);
const probe64mJson = JSON.parse(probe64m.text);
assert.equal(typeof probe64mJson.error, "string", `预期 Gateway JSON 错误体，实际=${probe64m.text}`);
const probeOver64m = await sendSizedProbe(64 * 1024 * 1024 + 1);
assert.equal(probeOver64m.status, 413, `超过 64 MiB 必须被 Nginx 拒收 413，实际=${probeOver64m.status}`);
console.log("[PASS] 外网 /apps/ 通道 64 MiB 边界验收通过（64 MiB 穿透 Nginx 到达 Gateway 路由返精确 404 JSON，64 MiB + 1 被 Nginx 拒收 413）");

// (d) 等待平台自动编排的 Agent 沙盒 NetworkPolicy 就绪，使用真实沙盒标签 Pod 直连 web-client Service：
//     验证访问外网域（带伪造 X-Forwarded-Proto: https）与本机主域均返回 403，仅合法测试子域返回 200。
let sbLabels = null;
for (let i = 0; i < 60; i++) {
    try {
        const list = JSON.parse(kctlRun(["-n", appsNs, "get", "networkpolicy", "-o", "json"]));
        const match = (list.items ?? []).find(
            (np) =>
                np.spec?.podSelector?.matchLabels?.["skynet.io/role"] === "sandbox" &&
                (np.spec?.egress ?? []).some((rule) =>
                    (rule.ports ?? []).some((p) => Number(p.port) === webPort),
                ),
        );
        if (match?.spec?.podSelector?.matchLabels) {
            sbLabels = match.spec.podSelector.matchLabels;
            break;
        }
    } catch {}
    await new Promise((r) => setTimeout(r, 1000));
}
assert.ok(sbLabels, "等待 Agent 沙盒 NetworkPolicy 就绪超时");
const webClientImg = kctlRun([
    "-n",
    coreNs,
    "get",
    "deploy/web-client",
    "-o",
    "jsonpath={.spec.template.spec.containers[0].image}",
]).trim();
assert.ok(webClientImg, "找不到 web-client 镜像用于沙盒矩阵探针");
const probePod = "sb-ext-matrix-probe";
try {
    kctlRun(
        ["-n", appsNs, "apply", "-f", "-"],
        JSON.stringify({
            apiVersion: "v1",
            kind: "Pod",
            metadata: { name: probePod, labels: sbLabels },
            spec: {
                restartPolicy: "Never",
                automountServiceAccountToken: false,
                securityContext: { runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532 },
                containers: [
                    {
                        name: "probe",
                        image: webClientImg,
                        command: ["/bin/sh", "-c", "sleep 60"],
                        securityContext: {
                            readOnlyRootFilesystem: true,
                            allowPrivilegeEscalation: false,
                            capabilities: { drop: ["ALL"] },
                        },
                    },
                ],
            },
        }),
    );
    kctlRun(["-n", appsNs, "wait", "--for=condition=Ready", `pod/${probePod}`, "--timeout=60s"]);
    const probeStatus = (host, extraHeaders = []) => {
        const out = kctlRun([
            "-n",
            appsNs,
            "exec",
            probePod,
            "--",
            "curl",
            "-sS",
            "-o",
            "/dev/null",
            "-w",
            "%{http_code}",
            "--max-time",
            "10",
            "-H",
            `Host: ${host}`,
            ...extraHeaders.flatMap((h) => ["-H", h]),
            `http://web-client.${coreNs}.svc.cluster.local:${webPort}/`,
        ]).trim();
        assert.match(out, /^\d{3}$/, `无法解析 HTTP 状态码（host=${host}）: ${out}`);
        return Number(out);
    };
    const publicStatus = probeStatus(publicHost, ["X-Forwarded-Proto: https", "CF-Connecting-IP: 198.51.100.9"]);
    const localhostStatus = probeStatus(`localhost:${webPort}`);
    const loopbackIpStatus = probeStatus(`127.0.0.1:${webPort}`);
    const legacyMainStatus = probeStatus(`skynet-${webPort}.localhost:${webPort}`);
    const testStatus = probeStatus(`skynet-test-0123456789ab-${webPort}.localhost:${webPort}`);
    assert.equal(publicStatus, 403, `沙盒 Pod 冒充外网域必须返 403，实际=${publicStatus}`);
    assert.equal(localhostStatus, 403, `沙盒 Pod 访问本机主站 localhost 必须返 403，实际=${localhostStatus}`);
    assert.equal(loopbackIpStatus, 403, `沙盒 Pod 访问本机 IP 别名必须返 403，实际=${loopbackIpStatus}`);
    assert.equal(legacyMainStatus, 403, `沙盒 Pod 访问旧主站域必须返 403，实际=${legacyMainStatus}`);
    assert.equal(testStatus, 200, `沙盒 Pod 访问测试子域应返 200，实际=${testStatus}`);
    console.log("[PASS] 真实 K8s 沙盒 Pod 访问矩阵验证通过（外网域/localhost/127.0.0.1/旧主站域均 403，测试子域 200）");
} finally {
    try {
        kctlRun(["-n", appsNs, "delete", "pod", probePod, "--ignore-not-found", "--wait=false"]);
    } catch {}
    wsSocket.destroy();
}
NODE

echo "external_access_smoke 全部通过"
