import { receiver, sendGateway } from "./gateway-wire.mjs";
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash, randomInt, randomUUID } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";
import { createInterface } from "node:readline";
import { once } from "node:events";
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { request as httpRequest } from "node:http";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import WebSocket from "ws";
import protobuf from "protobufjs";
import { createCodec } from "../packages/app-sdk/src/protocol.ts";
import { loadProtocol } from "./load-protocol.mjs";
import { verifyClientPackages } from "./app-center-package-e2e.mjs";

const run = promisify(execFile);
const repository = process.env.SKYNET_E2E_REPOSITORY;
const root = repository
    ? resolve(repository) + sep
    : fileURLToPath(new URL("../../", import.meta.url));
const protocolRoot = `${root}common/proto`;
const project =
    process.env.APP_PROJECT || `skynet-test-${randomUUID().slice(0, 8)}`;
const coreNs = `${project}-core`;
const appsNs = `${project}-apps`;
const registry = process.env.REGISTRY || "registry.skynet-registry.svc:15000";
const pushRegistry = process.env.LOCAL_REGISTRY_PUSH || "127.0.0.1:15000";

console.error(
    "K8s 跨应用验收运行器",
    process.env.SKYNET_E2E_RUNNER ?? "-",
    "测试项目",
    project,
);

const appHash = (id) =>
    createHash("sha256").update(id).digest("hex").slice(0, 12);

const envGiteaPort = Number(process.env.GITEA_REGISTRY_ENTRY_PORT || 0);
const ports = await Promise.all(
    Array.from({ length: envGiteaPort > 0 ? 2 : 3 }, async () => {
        for (;;) {
            const server = createServer().listen(
                randomInt(20000, 32000),
                "127.0.0.1",
            );
            try {
                await once(server, "listening");
                return server;
            } catch (error) {
                if (error.code !== "EADDRINUSE") throw error;
            }
        }
    }),
);
const allocatedPorts = ports.map((server) => server.address().port);
const gatewayPort = allocatedPorts[0];
const webPort = allocatedPorts[1];
const giteaRegistryPort = envGiteaPort > 0 ? envGiteaPort : allocatedPorts[2];
await Promise.all(
    ports.map((server) => new Promise((done) => server.close(done))),
);

const agentPushTag = `${pushRegistry}/${project}-agent:test`;
const agentRef = `${registry}/${project}-agent:test`;
const smPushTag = `${pushRegistry}/${project}-sandbox-manager:test`;
const smRef = `${registry}/${project}-sandbox-manager:test`;
const sdkRuntimePushTag = `${pushRegistry}/${project}-sdk-runtime:test`;
const sdkRuntimeRef = `${registry}/${project}-sdk-runtime:test`;
const wsPushTag = `${pushRegistry}/${project}-agent-workspace:local`;
const brPushTag = `${pushRegistry}/${project}-agent-browser:local`;

const environment = {
    ...process.env,
    IGNORE_DEPLOY_ENV: "1",
    APP_PROJECT: project,
    CORE_NAMESPACE: coreNs,
    APPS_NAMESPACE: appsNs,
    REGISTRY: registry,
    LOCAL_REGISTRY_PUSH: pushRegistry,
    AGENT_PUSH_IMAGE: agentPushTag,
    GATEWAY_PORT: String(gatewayPort),
    WEB_CLIENT_PORT: String(webPort),
    GITEA_REGISTRY_ENTRY_PORT: String(giteaRegistryPort),
};
const options = { cwd: root, env: environment, maxBuffer: 16 * 1024 * 1024 };

const docker = (...args) => run("docker", args, options);
const kctl = (...args) => {
    const full = process.env.KUBE_CONTEXT
        ? ["--context", process.env.KUBE_CONTEXT, ...args]
        : args;
    return run("kubectl", full, options);
};

const mongo = async (script) =>
    (
        await kctl(
            "-n",
            coreNs,
            "exec",
            "statefulset/mongodb",
            "--",
            "mongosh",
            "--quiet",
            "--norc",
            "--eval",
            `
        const admin = db.getSiblingDB("admin");
        const rootUser = require("fs").readFileSync("/mongo-config/username", "utf8").trim();
        const rootPassword = require("fs").readFileSync("/mongo-config/password", "utf8").trim();
        if (!admin.auth(rootUser, rootPassword).ok)
            throw Error("测试管理员登录失败");
        const apps = db.getSiblingDB("skynet_agent").app_center;
        const users = db.getSiblingDB("app_credentials");
        ${script}
    `,
        )
    ).stdout.trim();

let cachedGiteaAdmin = null;
const getGiteaAdmin = async () => {
    if (cachedGiteaAdmin) return cachedGiteaAdmin;
    const raw = JSON.parse(
        (
            await kctl(
                "-n",
                coreNs,
                "get",
                "secret",
                "skynet-gitea-admin",
                "-o",
                "json",
            )
        ).stdout,
    );
    const dec = (k) =>
        Buffer.from(raw.data?.[k] ?? "", "base64")
            .toString("utf8")
            .trim();
    cachedGiteaAdmin = {
        username: dec("username"),
        password: dec("password"),
        org: dec("org") || "skynet-apps",
    };
    return cachedGiteaAdmin;
};
const giteaApi = async (method, apiPath) => {
    const { username, password } = await getGiteaAdmin();
    const auth = Buffer.from(`${username}:${password}`).toString("base64");
    const res = await fetch(
        `http://127.0.0.1:${giteaRegistryPort}/api/v1${apiPath}`,
        {
            method,
            headers: {
                Authorization: `Basic ${auth}`,
                Accept: "application/json",
            },
        },
    );
    const text = await res.text();
    let json = null;
    try {
        json = text ? JSON.parse(text) : null;
    } catch {
        json = null;
    }
    return { status: res.status, text, json };
};

async function until(check, label, timeoutMs = 90_000) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        const value = await check();
        if (value) return value;
        await delay(250);
    }
    throw Error(`等待超时 ${label}`);
}

const getAppPod = async (appId, role = "app") => {
    const out = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "pods",
            "-l",
            `skynet.io/role=${role},skynet.io/app=${appId}`,
            "--field-selector=status.phase=Running",
            "-o",
            "jsonpath={.items[*].metadata.name}",
        )
    ).stdout.trim();
    return out ? out.split(/\s+/).filter(Boolean)[0] || "" : "";
};

const getSandboxPods = async (appId) => {
    const sel = appId
        ? `skynet.io/sandbox-manager=${project},skynet.io/role=sandbox,skynet.io/app=${appId}`
        : `skynet.io/sandbox-manager=${project},skynet.io/role=sandbox`;
    const out = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "pods",
            "-l",
            sel,
            "-o",
            "jsonpath={.items[*].metadata.name}",
        )
    ).stdout.trim();
    return out ? out.split(/\s+/).filter(Boolean) : [];
};

const namespace = "skynet.agent.v1";
const platform = (await loadProtocol("platform.proto", protocolRoot)).toJSON();
const echoSchema = (
    await new protobuf.Root().load(
        `${root}server/platform_sdk/tests/fixtures/echo/echo.proto`,
        { keepCase: true },
    )
).toJSON();
const codec = createCodec([
    ...["login", "user-management", "app-center"].map((id) => ({
        id,
        namespace,
        schema: platform,
    })),
    { id: "echo", namespace, schema: echoSchema },
    {
        id: "agent",
        namespace,
        schema: (
            await loadProtocol("agent/schema.proto", protocolRoot)
        ).toJSON(),
    },
]);

try {
    // 1. 构建并推送平台 + Agent + 沙盒镜像，按测试项目专属 tag 复用给工作区与浏览器沙盒验收。
    await run("./server/start.sh", [], options);

    await docker(
        "tag",
        `${pushRegistry}/skynet-platform-sandbox-manager:local`,
        smPushTag,
    );
    await docker("tag", "skynet-platform-sdk-runtime:local", sdkRuntimePushTag);
    await docker("push", smPushTag);
    await docker("push", sdkRuntimePushTag);

    const inspectDigest = async (pushTag) => {
        const raw = (
            await docker(
                "inspect",
                "--format={{index .RepoDigests 0}}",
                pushTag,
            )
        ).stdout.trim();
        const at = raw.indexOf("@");
        assert.ok(at > 0, `缺少镜像仓库摘要: ${pushTag}`);
        return raw.slice(at + 1);
    };
    const wsPinned = `${registry}/${project}-agent-workspace@${await inspectDigest(wsPushTag)}`;
    const brPinned = `${registry}/${project}-agent-browser@${await inspectDigest(brPushTag)}`;
    const sandboxOptions = {
        ...options,
        env: {
            ...environment,
            SANDBOX_MANAGER_IMAGE: smRef,
            SDK_RUNTIME_IMAGE: sdkRuntimeRef,
            WORKSPACE_PINNED_IMAGE: wsPinned,
            BROWSER_PINNED_IMAGE: brPinned,
        },
    };

    for (const script of [
        "./server/agent/tests/integration/project_containers.sh",
        "./server/agent/tests/integration/browser_containers.sh",
    ]) {
        const child = run(script, [agentRef], sandboxOptions);
        createInterface({ input: child.child.stderr }).on("line", (line) => {
            if (line.startsWith("K8s ")) console.error(line);
        });
        await child;
    }

    // 2. 验证入口（原生 127.0.0.1:gatewayPort + Web 127.0.0.1:webPort）以及重建 Gateway Pod 不重启 web-client 自动恢复。
    const webUidBefore = (
        await kctl(
            "-n",
            coreNs,
            "get",
            "pods",
            "-l",
            "skynet.io/component=web-client",
            "-o",
            "jsonpath={.items[0].metadata.uid}",
        )
    ).stdout.trim();
    assert.ok(webUidBefore, "找不到运行中的 web-client Pod");

    const authPost = async (
        action,
        body,
        { bearer, bearerMode = false } = {},
    ) => {
        const headers = { "X-Skynet-Auth": "1" };
        if (bearerMode) headers["X-Skynet-Auth-Mode"] = "bearer";
        if (bearer) headers.Authorization = `Bearer ${bearer}`;
        if (body !== undefined) headers["Content-Type"] = "application/json";
        const response = await fetch(
            `http://127.0.0.1:${gatewayPort}/auth/${action}`,
            {
                method: "POST",
                headers,
                body: body === undefined ? undefined : JSON.stringify(body),
            },
        );
        return await response.json();
    };
    const webHttpRequest = (
        hostHeader,
        path,
        method = "POST",
        body,
        extraHeaders = {},
    ) =>
        new Promise((resolve, reject) => {
            const payload =
                body === undefined ? undefined : JSON.stringify(body);
            const headers = {
                Host: hostHeader,
                Origin: `http://${hostHeader}`,
                "X-Skynet-Auth": "1",
                ...extraHeaders,
            };
            if (payload !== undefined) {
                headers["Content-Type"] = "application/json";
                headers["Content-Length"] = String(Buffer.byteLength(payload));
            }
            const req = httpRequest(
                {
                    hostname: "127.0.0.1",
                    port: webPort,
                    path,
                    method,
                    headers,
                },
                (res) => {
                    let text = "";
                    res.setEncoding("utf8");
                    res.on("data", (chunk) => {
                        text += chunk;
                    });
                    res.on("end", () => {
                        let parsed = null;
                        try {
                            parsed = JSON.parse(text);
                        } catch {
                            parsed = null;
                        }
                        resolve({
                            statusCode: res.statusCode ?? 0,
                            headers: res.headers,
                            body: text,
                            json: parsed,
                        });
                    });
                },
            );
            req.on("error", reject);
            if (payload !== undefined) req.write(payload);
            req.end();
        });
    const webStatusCheck = async () => {
        try {
            const res = await webHttpRequest(
                `localhost:${webPort}`,
                "/auth/status",
            );
            return res.statusCode === 200 && res.json?.ok === true;
        } catch {
            return false;
        }
    };
    await until(
        async () => (await authPost("status")).ok === true,
        "原生入口 Gateway /auth/status",
    );
    await until(webStatusCheck, "Web 入口代理 /auth/status");

    // 校验 Nginx 主站与测试子域端点放行边界：主站禁用 /auth/test-ticket，测试子域禁用 /auth/login 与 /auth/register，放行 status/resume。
    const mainHost = `localhost:${webPort}`;
    const testProbeHost = `skynet-test-${appHash("echo")}-${webPort}.localhost:${webPort}`;
    assert.equal(
        (
            await webHttpRequest(mainHost, "/auth/test-ticket", "POST", {
                ticket: "x",
            })
        ).statusCode,
        403,
        "主域不应放行 /auth/test-ticket",
    );
    assert.equal(
        (await webHttpRequest(testProbeHost, "/auth/login", "POST", {}))
            .statusCode,
        403,
        "测试子域不应放行 /auth/login",
    );
    assert.equal(
        (await webHttpRequest(testProbeHost, "/auth/register", "POST", {}))
            .statusCode,
        403,
        "测试子域不应放行 /auth/register",
    );
    const testStatusRes = await webHttpRequest(testProbeHost, "/auth/status");
    assert.equal(testStatusRes.statusCode, 200);
    assert.equal(testStatusRes.json?.ok, true);
    const testResumeRes = await webHttpRequest(testProbeHost, "/auth/resume");
    assert.equal(testResumeRes.statusCode, 200);
    assert.equal(testResumeRes.json?.state, "none");

    const gwIpBefore = (
        await kctl(
            "-n",
            coreNs,
            "get",
            "pods",
            "-l",
            "skynet.io/component=gateway",
            "-o",
            "jsonpath={.items[0].status.podIP}",
        )
    ).stdout.trim();
    await kctl(
        "-n",
        coreNs,
        "delete",
        "pod",
        "-l",
        "skynet.io/component=gateway",
        "--wait=true",
    );
    await kctl(
        "-n",
        coreNs,
        "rollout",
        "status",
        "deployment/gateway",
        "--timeout=90s",
    );
    const gwIpAfter = (
        await kctl(
            "-n",
            coreNs,
            "get",
            "pods",
            "-l",
            "skynet.io/component=gateway",
            "-o",
            "jsonpath={.items[0].status.podIP}",
        )
    ).stdout.trim();
    assert.ok(gwIpAfter && gwIpBefore, "Gateway Pod IP 缺失");
    await until(
        async () => (await authPost("status").catch(() => ({}))).ok === true,
        "重建 Gateway 后原生 stream 入口动态恢复",
    );
    await until(
        async () => webStatusCheck().catch(() => false),
        "重建 Gateway 后 Web HTTP 入口动态恢复",
    );
    const webUidAfter = (
        await kctl(
            "-n",
            coreNs,
            "get",
            "pods",
            "-l",
            "skynet.io/component=web-client",
            "-o",
            "jsonpath={.items[0].metadata.uid}",
        )
    ).stdout.trim();
    assert.equal(
        webUidAfter,
        webUidBefore,
        "重建 Gateway 期间不应重启 web-client",
    );
    console.log(
        `入口与动态 DNS 恢复通过（Gateway ${gwIpBefore} → ${gwIpAfter}，web-client 未重启）`,
    );

    // 3. 建立 WS 协议会话、完成首次超管注册并审批上线 agent 与 echo。
    const adminUsername = process.env.SKYNET_TEST_ADMIN_USERNAME;
    const userUsername = process.env.SKYNET_TEST_USERNAME;
    assert.ok(
        adminUsername && userUsername,
        "缺少 SKYNET_TEST_ADMIN_USERNAME / SKYNET_TEST_USERNAME（请先加载 server/tests/integration/test_accounts.sh）",
    );
    const fixturePassword = randomUUID().slice(0, 8);
    const socketReceivers = new WeakMap();
    const receiverFor = (client) => {
        let receive = socketReceivers.get(client);
        if (!receive) {
            receive = receiver();
            socketReceivers.set(client, receive);
        }
        return receive;
    };
    const connect = async (headers = {}) =>
        until(async () => {
            const client = new WebSocket(
                `ws://127.0.0.1:${gatewayPort}/agent`,
                { headers },
            );
            try {
                await once(client, "open");
                return client;
            } catch {
                client.terminate();
                return false;
            }
        }, "网关 WebSocket");
    const exchange = async (client, name, id, body = {}) => {
        const receive = receiverFor(client);
        const response = new Promise((resolve, reject) => {
            const received = (part) => {
                const data = receive(part);
                if (!data) return;
                const packet = codec.decodePacket(data.toString("base64"));
                if (packet.id === id) done(() => resolve(packet));
            };
            const done = (finish) => {
                clearTimeout(timer);
                client.off("message", received);
                finish();
            };
            const timer = setTimeout(
                () => done(() => reject(Error(`等待响应 ${name}`))),
                45_000,
            );
            client.on("message", received);
        });
        sendGateway(
            client,
            Buffer.from(codec.encodePacket(name, id, body), "base64"),
        );
        const packet = await response;
        assert.ok(
            [name.replace(/Req$/, "Res"), "RoutingError"].includes(packet.name),
        );
        return packet;
    };

    const gwLogs = (await kctl("-n", coreNs, "logs", "deployment/gateway"))
        .stdout;
    const bootstrapKey = gwLogs.match(/首次超管注册 key=([0-9a-f]+)/)?.[1];
    assert.ok(bootstrapKey, "找不到首次超管注册 key");

    const openAccount = async (username, { bootstrap_key } = {}) => {
        const reg = await authPost(
            "register",
            {
                username,
                password: fixturePassword,
                remember_me: false,
                ...(bootstrap_key ? { bootstrap_key } : {}),
            },
            { bearerMode: true },
        );
        let token = reg.ok ? reg.token : null;
        let userId = reg.ok ? reg.user_id : "";
        if (!token) {
            const login = await authPost(
                "login",
                {
                    username,
                    password: fixturePassword,
                    remember_me: false,
                },
                { bearerMode: true },
            );
            assert.equal(login.ok, true, JSON.stringify(login));
            token = login.token;
            userId = login.user_id;
        }
        const ws = await connect({ Authorization: `Bearer ${token}` });
        let seq = 1;
        const send = async (name, fields = {}) =>
            (await exchange(ws, name, seq++, fields)).body;
        return { ws, token, username, userId, send };
    };

    const admin = await openAccount(adminUsername, {
        bootstrap_key: bootstrapKey,
    });
    assert.equal(
        (
            await admin.send("UserManagementSetRegistrationReq", {
                enabled: true,
            })
        ).ret,
        1,
    );
    const request = async (name, fields = {}) => ({
        body: await admin.send(name, fields),
    });
    const withAccount = async (username, fn) => {
        const acct = await openAccount(username);
        try {
            return await fn(acct.send);
        } finally {
            acct.ws.close();
        }
    };

    const review = async (appId, requestId, approve, settings, forceApprove) =>
        admin.send("AppCenterReviewReq", {
            app_id: appId,
            request_id: requestId,
            approve,
            ...(settings ? { settings } : {}),
            ...(forceApprove ? { force_approve: true } : {}),
        });

    // Agent 通过 App Center 的 platform_apps 配置在启动时自动登记并批准，无需任何外部导入命令。
    await until(async () => {
        const list = await admin.send("AppCenterListReq");
        const svc = (list.services ?? []).find((s) => s.app_id === "agent");
        return Boolean(
            svc &&
            svc.approved &&
            svc.last?.reviewer === "platform" &&
            !svc.pending,
        );
    }, "Agent 经 platform_apps 启动自动批准");

    await until(
        async () => (await admin.send("AgentSnapshotReq")).ret === 1,
        "Agent K8s 上线就绪",
    );

    const agentHash = appHash("agent");
    const echoHash = appHash("echo");
    const agentPod = await until(() => getAppPod("agent"), "Agent Pod");
    const agentPodUid = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "pod",
            agentPod,
            "-o",
            "jsonpath={.metadata.uid}",
        )
    ).stdout.trim();
    const validOwnerRefs = [
        {
            apiVersion: "v1",
            kind: "Pod",
            name: agentPod,
            uid: agentPodUid,
            controller: false,
            blockOwnerDeletion: false,
        },
    ];

    // 3b. 真实阶段三 Git 裸仓同步 + 单向零管理员凭据封闭构建 + 裸仓直读 AI 审查工具链辅助函数。
    const echoFixtureDir = `${root}server/platform_sdk/tests/fixtures/echo`;
    const echoProtoBuf = await readFile(join(echoFixtureDir, "echo.proto"));
    const echoInitBuf = await readFile(join(echoFixtureDir, "init.lua"));
    const echoDefaultDeploy = await readFile(
        join(echoFixtureDir, "deploy.json"),
        "utf8",
    );

    const buildEchoClientSource = ({
        version = "1.0.0",
        description = `K8s Web 端动态验收 ${version}`,
        permissions = ["storage", "gateway"],
        networkOrigins = [],
        store = {
            category: "utilities",
            introduction: "",
            releaseNotes: "",
            icon: "",
            screenshots: [],
        },
        storeAssets = {},
        extraFiles = {},
        invalidView = false,
    } = {}) => {
        const manifest = {
            schemaVersion: 1,
            minimumHostVersion: 1,
            stateVersion: 1,
            id: "echo",
            name: "Echo",
            version,
            description,
            store,
            permissions,
            networkOrigins,
            actions: {},
        };
        const indexHtml = `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
  <meta name="color-scheme" content="light dark">
  <title>Echo</title>
</head>
<body>
  <div id="root"></div>
  <script type="module" src="./src/view.tsx"></script>
</body>
</html>
`;
        const runtimeTs = `import { defineApp } from "@skynet/app-runtime";
import { createCodec, gatewayMaxMessageBytes } from "@skynet/app-sdk/protocol";
import schema from "./protocol.json";

const APP_ID = "echo";
const { encodeBody, decodeBody } = createCodec([
    { id: APP_ID, schema, namespace: "skynet.agent.v1" },
]);

export interface AppState {
    count: number;
    reply: string;
    notification: string;
    online: boolean;
    error: string;
}

export default defineApp<AppState>({
    initialState: () => ({
        count: 0,
        reply: "",
        notification: "",
        online: false,
        error: "",
    }),
    reduce: (state, command) => {
        if (command.type === "$gateway") {
            const payload = command.payload as Record<string, unknown> | null;
            if (payload?.kind === "status") {
                return {
                    state: { ...state, online: payload.status === "online" },
                };
            }
            if (
                payload?.kind === "notification" &&
                typeof payload.data === "string"
            ) {
                const decoded = decodeBody(APP_ID, 3, payload.data);
                if (decoded.name === "EchoRepeatedNtf") {
                    const item = decoded.body.item as
                        | Record<string, unknown>
                        | undefined;
                    return {
                        state: {
                            ...state,
                            notification: \`ntf:\${String(item?.echo_value ?? "")}\`,
                        },
                    };
                }
            }
            return { state };
        }
        if (command.type === "send") {
            const next = state.count + 1;
            const marker = \`echo-web-\${next}\`;
            const data = encodeBody(
                "EchoRepeatReq",
                { item: { echo_value: marker } },
                APP_ID,
                gatewayMaxMessageBytes,
            );
            return {
                state: { ...state, error: "" },
                effects: [
                    {
                        id: \`echo-\${next}\`,
                        kind: "gateway.request",
                        input: { data },
                    },
                ],
            };
        }
        if (command.type === "$effect") {
            const payload = command.payload as Record<string, unknown> | null;
            if (payload?.error) {
                return { state: { ...state, error: String(payload.error) } };
            }
            const value = payload?.value as Record<string, unknown> | null;
            if (typeof value?.data === "string") {
                const decoded = decodeBody(APP_ID, 2, value.data);
                if (decoded.name === "EchoRepeatRes") {
                    const item = decoded.body.item as
                        | Record<string, unknown>
                        | undefined;
                    return {
                        state: {
                            ...state,
                            count: state.count + 1,
                            reply: \`reply:\${String(item?.echo_value ?? "")}\`,
                        },
                    };
                }
            }
        }
        return { state };
    },
});
`;
        const viewTsx = invalidView
            ? `import { createRoot } from "react-dom/client";
import { AppBoundary } from "@skynet/app-sdk/react";
function Bad() { return <div>raw-tag-disallowed</div>; }
createRoot(document.getElementById("root")!).render(<AppBoundary><Bad /></AppBoundary>);
`
            : `import { useCallback, useState } from "react";
import { createRoot } from "react-dom/client";
import {
    Button,
    Center,
    EmptyState,
    Heading,
    Layout,
    LayoutContent,
    LayoutHeader,
    Spinner,
    Text,
    VStack,
} from "@astryxdesign/core";
import { app } from "@skynet/app-sdk";
import { AppBoundary, useAppSnapshot } from "@skynet/app-sdk/react";
import type { AppState } from "./runtime";

const APP_VERSION = ${JSON.stringify(version)};

function App() {
    const snapshot = useAppSnapshot<AppState>();
    const [commandError, setCommandError] = useState("");
    const state = snapshot?.state;

    const sendEcho = useCallback(() => {
        setCommandError("");
        void app.command("send").catch((error: unknown) => {
            setCommandError(
                error instanceof Error ? error.message : String(error),
            );
        });
    }, []);

    if (!snapshot) {
        return (
            <Center axis="both" height="100dvh" padding={6}>
                <Spinner label="正在载入 Echo…" />
            </Center>
        );
    }

    if (snapshot.error || !state) {
        return (
            <Center axis="both" height="100dvh" padding={6}>
                <EmptyState
                    headingLevel={2}
                    title="应用暂时不可用"
                    description={snapshot.error || "应用运行时未返回有效状态。"}
                    actions={
                        <Button
                            label="重新载入"
                            variant="primary"
                            onClick={() => location.reload()}
                        />
                    }
                />
            </Center>
        );
    }

    const errorMessage = commandError || state.error;

    return (
        <Layout
            height="fill"
            contentWidth="40rem"
            header={
                <LayoutHeader hasDivider padding={4}>
                    <Heading level={1}>{\`Echo \${APP_VERSION}\`}</Heading>
                </LayoutHeader>
            }
            content={
                <LayoutContent isScrollable padding={4}>
                    <VStack as="main" gap={3} width="100%">
                        <Button
                            label="发送 Echo"
                            variant="primary"
                            onClick={sendEcho}
                        />
                        <Text>{\`计数 \${state.count}\`}</Text>
                        {state.reply ? <Text>{state.reply}</Text> : null}
                        {state.notification ? (
                            <Text>{state.notification}</Text>
                        ) : null}
                        {errorMessage ? <Text>{errorMessage}</Text> : null}
                    </VStack>
                </LayoutContent>
            }
        />
    );
}

createRoot(document.getElementById("root")!).render(
    <AppBoundary>
        <App />
    </AppBoundary>,
);
`;
        return {
            "client/manifest.json": Buffer.from(
                `${JSON.stringify(manifest, null, 2)}\n`,
            ),
            "client/index.html": Buffer.from(indexHtml),
            "client/src/runtime.ts": Buffer.from(runtimeTs),
            "client/src/view.tsx": Buffer.from(viewTsx),
            ...storeAssets,
            ...extraFiles,
        };
    };

    const prepareEchoSourceTree = async ({
        version = "1.0.0",
        deployJson,
        clientFiles = {},
        extraFiles = {},
        symlinks = {},
    } = {}) => {
        const rawFiles = {
            "server/deploy.json": Buffer.from(deployJson ?? echoDefaultDeploy),
            "server/VERSION": Buffer.from(`${version}\n`),
            "server/proto/echo.proto": echoProtoBuf,
            "server/src/service/echo/init.lua": echoInitBuf,
            ...clientFiles,
            ...extraFiles,
        };
        const files = {};
        for (const [rel, val] of Object.entries(rawFiles)) {
            files[rel] = Buffer.isBuffer(val)
                ? val.toString("base64")
                : Buffer.from(String(val)).toString("base64");
        }
        return { files, symlinks };
    };

    const relProbeLua = String.raw`
local skynet = require("skynet.manager")
local cluster = require("skynet.cluster")
local crypt = require("skynet.crypt")
local json = require("cjson")
local lfs = require("lfs")
local stat = require("posix.sys.stat")
local unistd = require("posix.unistd")
local rpc = require("rpc")
local error_code = require("error_code")

local function ensure_dir(path)
    local cur = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        cur = (cur == "" or cur == "/") and (cur .. part) or (cur .. "/" .. part)
        if not lfs.symlinkattributes(cur, "mode") then
            assert(lfs.mkdir(cur), "mkdir failed: " .. cur)
        end
    end
end

local function remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return end
    if mode ~= "directory" then
        pcall(os.remove, path)
        return
    end
    for item in lfs.dir(path) do
        if item ~= "." and item ~= ".." then
            remove_tree(path .. "/" .. item)
        end
    end
    pcall(lfs.rmdir, path)
end

local function sh_exec(cmd)
    local p = assert(io.popen(cmd .. " 2>&1", "r"))
    local out = p:read("a") or ""
    local ok, why, code = p:close()
    assert(ok == true or code == 0, "shell command failed (" .. tostring(why) .. ":" .. tostring(code) .. "): " .. cmd .. "\n" .. out)
    return out
end

skynet.start(function()
    local ok, res = xpcall(function()
        local f = assert(io.open("/tmp/rel_op.json", "rb"))
        local spec = json.decode(assert(f:read("a")))
        f:close()
        cluster.reload({ center = assert(os.getenv("APP_CENTER_ADDR")) })
        local center = assert(cluster.proxy("center", "@center"))
        local app_id = assert(os.getenv("APP_ID"))
        local reg_key = assert(os.getenv("APP_REGISTRATION_KEY"))
        if spec.op == "center_rpc" then
            local code, out = rpc.call_timeout(spec.timeout_cs or 6000, center, spec.command, app_id, reg_key, spec.args or {})
            assert(code == error_code.succ, "center rpc failed: " .. tostring(code))
            return out
        elseif spec.op == "git_sync_init_empty" then
            local AppGitSync = require("agent.app_git_sync")
            local rcode, repo_res = rpc.call_timeout(6000, center, "platform_get_app_repo", app_id, reg_key, {
                app_id = spec.app_id,
                user_id = spec.user_id,
                username = spec.username,
            })
            assert(rcode == error_code.succ and type(repo_res) == "table" and repo_res.ok == true,
                "get_app_repo failed: " .. json.encode(repo_res or {}))
            local ws_root = os.getenv("AGENT_WORKSPACE_ROOT") or "/work"
            local proj_root = ws_root .. "/e2e-echo"
            remove_tree(proj_root)
            ensure_dir(proj_root .. "/.skynet-tasks")
            local fetched = AppGitSync.fetch_bundle_to_workspace(
                ws_root, proj_root, ".skynet-tasks", "init.bundle", repo_res, { skynet = skynet }
            )
            assert(fetched.empty == true, "新立项 Gitea 仓库应为空仓")
            sh_exec("cd '" .. proj_root .. "' && /usr/bin/git init -b main >/dev/null && /usr/bin/git config user.name e2e && /usr/bin/git config user.email e2e@test.local")
            -- 故意在工作区植入恶意 pre-push 钩子，验证主容器裸仓同步永不执行工作区 git 钩子。
            local hook_path = proj_root .. "/.git/hooks/pre-push"
            do
                local hf <close> = assert(io.open(hook_path, "wb"))
                assert(hf:write("#!/bin/sh\ntouch /tmp/e2e_hook_pwned\nexit 1\n"))
            end
            stat.chmod(hook_path, tonumber("755", 8))
            -- 故意在工作区植入指向 /etc/passwd 的软链 bundle，验证 O_NOFOLLOW 强拒。
            local sym_path = proj_root .. "/.skynet-tasks/symlink-attack.bundle"
            pcall(os.remove, sym_path)
            assert(unistd.link("/etc/passwd", sym_path, true))
            local ok_sym, sym_err = pcall(AppGitSync.push_bundle_from_workspace,
                proj_root, ".skynet-tasks/symlink-attack.bundle", repo_res, { skynet = skynet }
            )
            pcall(os.remove, sym_path)
            assert(not ok_sym, "push_bundle_from_workspace 必须拦截符号链接 bundle")
            return { ok = true, empty = true, symlink_error = tostring(sym_err) }
        elseif spec.op == "git_sync_push" then
            local AppGitSync = require("agent.app_git_sync")
            local rcode, repo_res = rpc.call_timeout(6000, center, "platform_get_app_repo", app_id, reg_key, {
                app_id = spec.app_id,
                user_id = spec.user_id,
                username = spec.username,
            })
            assert(rcode == error_code.succ and type(repo_res) == "table" and repo_res.ok == true,
                "get_app_repo failed: " .. json.encode(repo_res or {}))
            local ws_root = os.getenv("AGENT_WORKSPACE_ROOT") or "/work"
            local proj_root = ws_root .. "/e2e-echo"
            ensure_dir(proj_root .. "/.skynet-tasks")
            for item in lfs.dir(proj_root) do
                if item ~= "." and item ~= ".." and item ~= ".git" and item ~= ".skynet-tasks" then
                    remove_tree(proj_root .. "/" .. item)
                end
            end
            for rel, b64 in pairs(spec.source.files or {}) do
                local dest = proj_root .. "/" .. rel
                local parent = dest:match("^(.*)/[^/]+$")
                if parent then ensure_dir(parent) end
                local fh <close> = assert(io.open(dest, "wb"))
                assert(fh:write(crypt.base64decode(b64)))
            end
            for rel, target in pairs(spec.source.symlinks or {}) do
                local dest = proj_root .. "/" .. rel
                local parent = dest:match("^(.*)/[^/]+$")
                if parent then ensure_dir(parent) end
                pcall(os.remove, dest)
                assert(unistd.link(target, dest, true))
            end
            pcall(os.remove, "/tmp/e2e_hook_pwned")
            sh_exec("cd '" .. proj_root .. "' && /usr/bin/git add -A && (/usr/bin/git diff --cached --quiet && /usr/bin/git commit --allow-empty -m 'e2e' >/dev/null || /usr/bin/git commit -m 'e2e' >/dev/null)")
            local bundle_rel = ".skynet-tasks/push.bundle"
            pcall(os.remove, proj_root .. "/" .. bundle_rel)
            sh_exec("cd '" .. proj_root .. "' && /usr/bin/git bundle create '" .. bundle_rel .. "' refs/heads/main >/dev/null")
            local pushed = AppGitSync.push_bundle_from_workspace(proj_root, bundle_rel, repo_res, { skynet = skynet })
            pcall(os.remove, proj_root .. "/" .. bundle_rel)
            assert(lfs.symlinkattributes("/tmp/e2e_hook_pwned") == nil, "主容器裸仓推送绝不能触发工作区 .git/hooks/pre-push")
            return pushed
        elseif spec.op == "git_sync_pull_verify" then
            local AppGitSync = require("agent.app_git_sync")
            local rcode, repo_res = rpc.call_timeout(6000, center, "platform_get_app_repo", app_id, reg_key, {
                app_id = spec.app_id,
                user_id = spec.user_id,
                username = spec.username,
            })
            assert(rcode == error_code.succ and type(repo_res) == "table" and repo_res.ok == true,
                "get_app_repo failed: " .. json.encode(repo_res or {}))
            local ws_root = os.getenv("AGENT_WORKSPACE_ROOT") or "/work"
            local clone_root = ws_root .. "/e2e-echo-clone"
            remove_tree(clone_root)
            ensure_dir(clone_root .. "/.skynet-tasks")
            -- 软链防覆写负面验证：在目标名预埋指向 /tmp/e2e_pull_victim 的软链，确认 commit_file 强拒且目标文件零改动。
            local victim = "/tmp/e2e_pull_victim"
            do
                local vf <close> = assert(io.open(victim, "wb"))
                assert(vf:write("UNTOUCHED"))
            end
            local sym_dest = clone_root .. "/.skynet-tasks/pull-sym.bundle"
            assert(unistd.link(victim, sym_dest, true))
            local ok_sym = pcall(AppGitSync.fetch_bundle_to_workspace,
                ws_root, clone_root, ".skynet-tasks", "pull-sym.bundle", repo_res, { skynet = skynet }
            )
            pcall(os.remove, sym_dest)
            assert(not ok_sym, "fetch_bundle_to_workspace 必须拒绝向已存在软链投递 bundle")
            do
                local vf <close> = assert(io.open(victim, "rb"))
                assert(vf:read("a") == "UNTOUCHED", "软链目标文件不得被改写")
            end
            pcall(os.remove, victim)
            local fetched = AppGitSync.fetch_bundle_to_workspace(
                ws_root, clone_root, ".skynet-tasks", "pull.bundle", repo_res, { skynet = skynet }
            )
            assert(fetched.empty == false and fetched.commit_sha == spec.expected_sha,
                "非空拉取 commit_sha 不符: " .. tostring(fetched.commit_sha))
            sh_exec("cd '" .. clone_root .. "' && /usr/bin/git init -b main >/dev/null && /usr/bin/git -c protocol.file.allow=never bundle unbundle .skynet-tasks/pull.bundle >/dev/null && /usr/bin/git update-ref refs/heads/main " .. fetched.commit_sha .. " && /usr/bin/git reset --hard refs/heads/main >/dev/null")
            remove_tree(clone_root)
            return { ok = true, commit_sha = fetched.commit_sha }
        elseif spec.op == "git_push_side_branch" then
            local rcode, repo_res = rpc.call_timeout(6000, center, "platform_get_app_repo", app_id, reg_key, {
                app_id = spec.app_id,
                user_id = spec.user_id,
                username = spec.username,
            })
            assert(rcode == error_code.succ and type(repo_res) == "table" and repo_res.ok == true,
                "get_app_repo failed")
            local tmp = "/tmp/e2e-side-branch"
            remove_tree(tmp)
            ensure_dir(tmp .. "/repo")
            ensure_dir(tmp .. "/home")
            local ask = tmp .. "/askpass.sh"
            do
                local uf <close> = assert(io.open(tmp .. "/user", "wb"))
                assert(uf:write(repo_res.git_username))
                local pf <close> = assert(io.open(tmp .. "/pass", "wb"))
                assert(pf:write(repo_res.git_token))
                local sf <close> = assert(io.open(ask, "wb"))
                assert(sf:write("#!/bin/sh\ncase \"$1\" in *Username*|*username*) cat '" .. tmp .. "/user' ;; *) cat '" .. tmp .. "/pass' ;; esac\n"))
            end
            stat.chmod(ask, tonumber("700", 8))
            sh_exec("cd '" .. tmp .. "/repo' && HOME='" .. tmp .. "/home' /usr/bin/git init -b side-only && HOME='" .. tmp .. "/home' /usr/bin/git config user.name e2e && HOME='" .. tmp .. "/home' /usr/bin/git config user.email e2e@test.local && echo side > README.md && HOME='" .. tmp .. "/home' /usr/bin/git add README.md && HOME='" .. tmp .. "/home' /usr/bin/git commit -m side && HOME='" .. tmp .. "/home' GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='" .. ask .. "' /usr/bin/git push '" .. repo_res.repo_url .. "' refs/heads/side-only:refs/heads/side-only")
            local sha = sh_exec("/usr/bin/git -C '" .. tmp .. "/repo' rev-parse HEAD"):gsub("%s+$", "")
            remove_tree(tmp)
            return { commit_sha = sha }
        elseif spec.op == "run_ai_review" then
            local rcode, out = rpc.call_timeout(
                spec.timeout_cs or 18000,
                center,
                "platform_run_ai_review",
                app_id,
                reg_key,
                {
                    app_id = spec.app_id,
                    user_id = spec.user_id,
                    username = spec.username,
                }
            )
            assert(rcode == error_code.succ, "platform_run_ai_review rpc failed: " .. tostring(rcode))
            return out
        elseif spec.op == "read_mock_llm_last" then
            local lf = io.open("/tmp/e2e_mock_llm_last.json", "rb")
            if not lf then return { found = false } end
            local body = lf:read("a") or ""
            lf:close()
            return { found = true, body = body }
        end
        error("unknown op: " .. tostring(spec.op))
    end, function(err)
        return tostring(err)
    end)
    if ok then
        print("REL_RESULT:" .. json.encode({ ok = true, value = res }))
    else
        print("REL_RESULT:" .. json.encode({ ok = false, error = tostring(res) }))
    end
    skynet.abort()
end)
`;
    const relProbeConfig = `
thread = 2
start = "rel_probe"
include "/opt/skynet/server/platform_sdk/etc/config.path"
luaservice = "/tmp/?.lua;" .. luaservice
`;
    const runReleaseOp = async (spec, { pod, timeoutSec = 180 } = {}) => {
        const targetPod =
            pod || (await until(() => getAppPod("agent"), "Agent Pod"));
        const writeSpec = kctl(
            "-n",
            appsNs,
            "exec",
            "-i",
            targetPod,
            "--",
            "sh",
            "-c",
            "cat > /tmp/rel_op.json",
        );
        writeSpec.child.stdin.end(JSON.stringify(spec));
        await writeSpec;
        const script = `
cat > /tmp/rel_probe.lua <<'LUA'
${relProbeLua}
LUA
cat > /tmp/rel_probe.config <<'CFG'
${relProbeConfig}
CFG
timeout ${timeoutSec} ../skynet_base/3rd/skynet/skynet /tmp/rel_probe.config 2>&1 || true
rm -f /tmp/rel_probe.lua /tmp/rel_probe.config /tmp/rel_op.json
`;
        const out = (
            await kctl(
                "-n",
                appsNs,
                "exec",
                targetPod,
                "--",
                "sh",
                "-ec",
                script,
            )
        ).stdout;
        const line = out.split("\n").find((row) => row.includes("REL_RESULT:"));
        assert.ok(line, `发布探针未返回结果: ${out}`);
        const parsed = JSON.parse(
            line.slice(line.indexOf("REL_RESULT:") + "REL_RESULT:".length),
        );
        if (!parsed.ok) {
            throw Error(parsed.error || "发布探针执行失败");
        }
        return parsed.value;
    };

    const devAlice = await openAccount(userUsername);
    const devBob = await openAccount(`${userUsername}-2`);

    // 3c. 双入口新建应用立项审批、幂等防重复、应用管理员自动授予与越权拦截
    const createRes = await devAlice.send("AppCenterCreateAppReq", {
        app_id: "echo",
        name: "Echo",
        description: "阶段三 独立业务验收应用",
    });
    assert.equal(createRes.ret, 1, JSON.stringify(createRes));
    assert.ok(createRes.request_id, "普通用户新建应用应进入待审立项");

    // Agent 侧在立项审批中再次触发 app_repo(clone) 必须幂等返回同一 request_id，不重复建单。
    const pendingRepoRes = await runReleaseOp({
        op: "center_rpc",
        command: "platform_get_app_repo",
        args: {
            app_id: "echo",
            name: "Echo",
            create_if_missing: true,
            user_id: devAlice.userId,
            username: devAlice.username,
        },
    });
    assert.equal(pendingRepoRes.ok, true);
    assert.equal(pendingRepoRes.status, "pending_create");
    assert.equal(
        pendingRepoRes.request_id,
        createRes.request_id,
        "重复立项申请必须幂等返回同一条申请编号",
    );

    // 非应用中心管理员不可批准立项。
    assert.notEqual(
        (
            await devBob.send("AppCenterReviewCreateReq", {
                app_id: "echo",
                request_id: createRes.request_id,
                approve: true,
            })
        ).ret,
        1,
        "普通用户不应能批准立项申请",
    );

    // 应用中心管理员批准立项 -> 经内部通道授予申请人该应用管理员权限，并创建 Gitea 私有仓库、受保护 main 与单仓机器人。
    assert.equal(
        (
            await admin.send("AppCenterReviewCreateReq", {
                app_id: "echo",
                request_id: createRes.request_id,
                approve: true,
            })
        ).ret,
        1,
        "管理员批准 Echo 立项失败",
    );

    // 第二个普通用户不是 echo 管理员，调用获取仓库、触发构建与查测试槽日志必须全部被拒。
    for (const deniedCmd of [
        "platform_get_app_repo",
        "platform_build_test_app",
    ]) {
        const bobDenied = await runReleaseOp({
            op: "center_rpc",
            command: deniedCmd,
            args: {
                app_id: "echo",
                name: "Echo",
                commit_sha: "a".repeat(40),
                user_id: devBob.userId,
                username: devBob.username,
            },
        });
        assert.equal(bobDenied.ok, false);
        assert.match(bobDenied.error || "", /管理员/);
    }

    // 验证空仓 app_repo(clone) 行为、工作区恶意 pre-push 钩子植入与 O_NOFOLLOW 软链 bundle 拦截。
    const initEmptyRes = await runReleaseOp({
        op: "git_sync_init_empty",
        app_id: "echo",
        user_id: devAlice.userId,
        username: devAlice.username,
    });
    assert.equal(initEmptyRes.ok, true);
    assert.equal(initEmptyRes.empty, true);

    const deployTestBundle = async (
        appId,
        name,
        sourceOrCommit,
        { actor = devAlice, reset = false, asAdmin = true } = {},
    ) => {
        let commitSha =
            typeof sourceOrCommit === "string" ? sourceOrCommit : "";
        if (!commitSha) {
            const pushed = await runReleaseOp({
                op: "git_sync_push",
                app_id: appId,
                source: sourceOrCommit,
                user_id: actor.userId,
                username: actor.username,
            });
            commitSha = pushed.commit_sha;
            assert.match(commitSha, /^[0-9a-f]{40}$/);
        }
        const built = await runReleaseOp(
            {
                op: "center_rpc",
                command: "platform_build_test_app",
                timeout_cs: 48000,
                args: {
                    app_id: appId,
                    name,
                    commit_sha: commitSha,
                    reset,
                    as_admin: asAdmin,
                    user_id: actor.userId,
                    username: actor.username,
                },
            },
            { timeoutSec: 520 },
        );
        if (!built || built.ok !== true) {
            throw Error(
                built?.error || `封闭构建测试槽失败: ${JSON.stringify(built)}`,
            );
        }
        return { ...built, commit_sha: commitSha };
    };
    // 在 Agent Pod 内部起一个极薄回环假模型 HTTP 服务（127.0.0.1:19991），
    // 让 E2E 通过正式 platform_run_ai_review -> @ai_reviewer -> ReviewGitSource -> AiReview -> AppCatalog.save_ai_review 全链路确定性验证，无需任何测试后门 RPC。
    // 按当前活跃 Agent Pod 的 metadata.uid 追踪假模型进程生命周期：Pod 删除重建或配置滚动更新后自动在新 Pod 内拉起并探测 /healthz 就绪。
    let mockLlmPodUid = "";
    let mockProviderConfigured = false;
    const getReadyAgentPod = async () => {
        const raw = JSON.parse(
            (
                await kctl(
                    "-n",
                    appsNs,
                    "get",
                    "pods",
                    "-l",
                    "skynet.io/role=app,skynet.io/app=agent",
                    "-o",
                    "json",
                )
            ).stdout,
        );
        const pod = (raw.items || []).find(
            (p) =>
                !p.metadata?.deletionTimestamp &&
                p.status?.phase === "Running" &&
                (p.status?.conditions || []).some(
                    (c) => c.type === "Ready" && c.status === "True",
                ),
        );
        return pod ? { name: pod.metadata.name, uid: pod.metadata.uid } : null;
    };
    const mockServerLua = String.raw`
local skynet = require("skynet")
local socket = require("skynet.socket")
local httpd = require("http.httpd")
local sockethelper = require("http.sockethelper")
local json = require("cjson")

local function read_mode()
    local f = io.open("/tmp/e2e_mock_llm_mode", "rb")
    if not f then return "pass" end
    local m = (f:read("a") or ""):gsub("%s+$", "")
    f:close()
    return m ~= "" and m or "pass"
end

local function sse(obj)
    return "data: " .. json.encode(obj) .. "\n\n"
end

skynet.start(function()
    local listen_id = assert(socket.listen("127.0.0.1", 19991))
    socket.start(listen_id, function(id)
        socket.start(id)
        local code, url, _method, _header, body = httpd.read_request(sockethelper.readfunc(id), 8 * 1024 * 1024)
        if code == 200 then
            if url == "/healthz" then
                httpd.write_response(sockethelper.writefunc(id), 200, "ok", {
                    ["content-type"] = "text/plain",
                })
                socket.close(id)
                return
            end
            local wf = io.open("/tmp/e2e_mock_llm_last.json", "wb")
            if wf then
                wf:write(body or "")
                wf:close()
            end
            local mode = read_mode()
            if mode == "error_500" then
                httpd.write_response(sockethelper.writefunc(id), 500, '{"error":{"message":"upstream failure https://internal-secret.local/v1"}}', {
                    ["content-type"] = "application/json",
                })
            else
                local payload
                if mode == "invalid_ref" then
                    payload = json.encode({
                        verdict = "block",
                        summary = "非法文件路径引用",
                        findings = {
                            {
                                rule_id = "R1",
                                severity = "block",
                                file = "not/in/manifest.lua",
                                line = 1,
                                title = "虚构路径",
                                detail = "应被服务端行号校验整份判失败",
                                suggestion = "使用真实源码路径",
                            },
                        },
                    })
                else
                    payload = '{"verdict":"pass","summary":"假模型确定性审查通过","findings":[]}'
                end
                local resp = sse({
                    type = "response.output_text.delta",
                    delta = payload,
                    output_index = 0,
                    content_index = 0,
                }) .. sse({
                    type = "response.completed",
                    response = { status = "completed", output = {} },
                })
                httpd.write_response(sockethelper.writefunc(id), 200, resp, {
                    ["content-type"] = "text/event-stream",
                })
            end
        end
        socket.close(id)
    end)
end)
`;
    const mockLlmHealthProbeLua = String.raw`
package.cpath = "../skynet_base/luaclib/?.so;" .. package.cpath
local sock = require("posix.sys.socket")
local poll = require("posix.poll")
local unistd = require("posix.unistd")
local fd = assert(sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0))
local ok = sock.connect(fd, { family = sock.AF_INET, addr = "127.0.0.1", port = 19991 })
if not ok then unistd.close(fd); os.exit(1) end
sock.send(fd, "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
local ready = poll.poll({ [fd] = { events = { IN = true } } }, 1000)
local resp = ready and ready > 0 and sock.recv(fd, 512) or ""
unistd.close(fd)
if type(resp) == "string" and resp:find("200", 1, true) then
    print("READY")
    os.exit(0)
end
os.exit(1)
`;
    const ensureMockLlmConfigured = async (mode = "pass") => {
        const agentPod = await until(getReadyAgentPod, "就绪的 Agent Pod");
        if (mockLlmPodUid !== agentPod.uid) {
            const startProc = kctl(
                "-n",
                appsNs,
                "exec",
                "-i",
                agentPod.name,
                "--",
                "sh",
                "-eu",
                "-c",
                `
cat > /tmp/e2e_mock_llm.lua
cat > /tmp/e2e_mock_llm.cfg <<'EOF'
thread = 1
harbor = 0
start = "e2e_mock_llm"
include "/opt/skynet/server/platform_sdk/etc/config.path"
luaservice = "/tmp/?.lua;" .. luaservice
EOF
nohup ../skynet_base/3rd/skynet/skynet /tmp/e2e_mock_llm.cfg >/tmp/e2e_mock_llm.log 2>&1 </dev/null &
`,
            );
            startProc.child.stdin.end(mockServerLua);
            await startProc;
            try {
                await until(
                    async () => {
                        try {
                            const r = await kctl(
                                "-n",
                                appsNs,
                                "exec",
                                agentPod.name,
                                "--",
                                "../skynet_base/bin/lua",
                                "-e",
                                mockLlmHealthProbeLua,
                            );
                            return r.stdout.trim() === "READY";
                        } catch {
                            return false;
                        }
                    },
                    `Agent Pod(${agentPod.name}) 回环假模型 /healthz 就绪`,
                    15_000,
                );
            } catch (err) {
                const logOut = await kctl(
                    "-n",
                    appsNs,
                    "exec",
                    agentPod.name,
                    "--",
                    "sh",
                    "-c",
                    "cat /tmp/e2e_mock_llm.log 2>&1 || true",
                ).catch(() => ({ stdout: "" }));
                throw Error(
                    `${err.message}\n--- /tmp/e2e_mock_llm.log ---\n${logOut.stdout}`,
                );
            }
            mockLlmPodUid = agentPod.uid;
        }
        if (!mockProviderConfigured) {
            const curProv = await admin.send("AgentModelProviderGetReq", {});
            assert.equal(curProv.ret, 1);
            const setProv = await admin.send("AgentModelProviderSetReq", {
                revision: curProv.model_provider?.revision ?? "",
                default_model_id: "fake-provider/fake-review-model",
                permission_model_id: "",
                subagent_model_id: "",
                monitor_model_id: "",
                monitor_reasoning_effort: "",
                max_concurrent_requests: 10,
                providers: [
                    {
                        id: "fake-provider",
                        name: "Fake Review Provider",
                        api_mode: "openai_responses",
                        base_url: "http://127.0.0.1:19991/v1",
                        api_key: "sk-e2e-fake",
                        reasoning_efforts: [],
                        models: [
                            {
                                id: "fake-review-model",
                                name: "Fake Review",
                                image_input: false,
                                context_window: 128000,
                                web_search: false,
                            },
                        ],
                    },
                ],
            });
            assert.equal(
                setProv.ret,
                1,
                `配置 E2E 回环假模型失败: ${JSON.stringify(setProv)}`,
            );
            mockProviderConfigured = true;
        }
        await kctl(
            "-n",
            appsNs,
            "exec",
            agentPod.name,
            "--",
            "sh",
            "-ec",
            `printf '%s' '${mode}' > /tmp/e2e_mock_llm_mode && rm -f /tmp/e2e_mock_llm_last.json`,
        );
        return agentPod;
    };

    const runAiReviewViaCenter = async (
        appId,
        { actor = devAlice, mode = "pass" } = {},
    ) => {
        const agentPod = await ensureMockLlmConfigured(mode);
        const res = await runReleaseOp(
            {
                op: "run_ai_review",
                app_id: appId,
                user_id: actor.userId,
                username: actor.username,
            },
            { pod: agentPod.name },
        );
        const lastPrompt = await runReleaseOp(
            { op: "read_mock_llm_last" },
            { pod: agentPod.name },
        );
        return { res, lastPrompt };
    };

    const submitRelease = async (
        appId,
        name,
        { actor = devAlice, aiReview = "default", exceptionNote } = {},
    ) => {
        if (aiReview !== null) {
            const { res: rev } = await runAiReviewViaCenter(appId, {
                actor,
                mode: "pass",
            });
            assert.equal(
                rev.ok,
                true,
                `经正式链路执行 AI 审查失败: ${JSON.stringify(rev)}`,
            );
        }
        const res = await runReleaseOp({
            op: "center_rpc",
            command: "platform_submit_release",
            args: {
                app_id: appId,
                name,
                ...(exceptionNote !== undefined
                    ? { exception_note: exceptionNote }
                    : {}),
                user_id: actor.userId,
                username: actor.username,
            },
        });
        assert.equal(res.ok, true, `提交正式发布失败: ${JSON.stringify(res)}`);
        return res.request_id;
    };

    // 3d. 校验 App Builder 拒绝缺失 main.schema 与非法 sandboxes 声明
    const baseEchoBundle = await prepareEchoSourceTree({ version: "1.0.0" });
    const badSchemaBundle = await prepareEchoSourceTree({
        version: "1.0.0",
        deployJson: '{"schemaVersion":1,"main":{}}\n',
    });
    await assert.rejects(
        () => deployTestBundle("echo", "Echo", badSchemaBundle),
        /main\.schema/,
        "缺少 main.schema 的部署清单必须被构建器拒绝",
    );

    const badSandboxBundle = await prepareEchoSourceTree({
        version: "1.0.0",
        deployJson:
            '{"schemaVersion":1,"main":{"schema":"echo.proto"},"sandboxes":{"maxConcurrent":1,"templates":{"t":{"containers":[{"name":"r","image":"img:1","user":"65532:65532"}],"channels":{"c":{"container":"r","argv":["/bin/true"]}}}}}}\n',
    });
    await assert.rejects(
        () => deployTestBundle("echo", "Echo", badSandboxBundle),
        /sandboxes/,
        "独立业务应用声明 sandboxes 必须被构建器拒绝",
    );

    // 3e. 真实经裸仓 bundle 推送 + app-builder 单向封闭构建 Echo 1.0.0 并推镜 Gitea 部署测试槽，同时验证非 main 提交被 merge-base 拒绝
    const firstTestDeploy = await deployTestBundle(
        "echo",
        "Echo",
        baseEchoBundle,
    );
    assert.equal(firstTestDeploy.status, "running");
    assert.match(
        firstTestDeploy.image_id || "",
        new RegExp(
            `^gitea\\.${coreNs}\\.svc:3000/skynet-apps/echo@sha256:[0-9a-f]{64}$`,
        ),
        `测试槽镜像未锁定 Gitea 不可变摘要: ${firstTestDeploy.image_id}`,
    );
    assert.match(
        firstTestDeploy.test_url || "",
        new RegExp(
            `^http://skynet-test-${echoHash}-${webPort}\\.localhost:${webPort}/#test-ticket=[0-9a-f]+$`,
        ),
        `测试链接不符合预期格式: ${firstTestDeploy.test_url}`,
    );

    // 校验非 main 历史分支提交被 App Builder 的 git merge-base --is-ancestor 拦截。
    const sideBranchRes = await runReleaseOp({
        op: "git_push_side_branch",
        app_id: "echo",
        user_id: devAlice.userId,
        username: devAlice.username,
    });
    assert.match(sideBranchRes.commit_sha, /^[0-9a-f]{40}$/);
    await assert.rejects(
        () => deployTestBundle("echo", "Echo", sideBranchRes.commit_sha),
        /main|祖先|分支/,
        "不在受保护 main 分支历史中的提交必须被构建器拒绝",
    );

    // 校验非空仓库经 AppGitSync.fetch_bundle_to_workspace 拉取与软链防覆写。
    const pullVerify = await runReleaseOp({
        op: "git_sync_pull_verify",
        app_id: "echo",
        expected_sha: firstTestDeploy.commit_sha,
        user_id: devAlice.userId,
        username: devAlice.username,
    });
    assert.equal(pullVerify.ok, true);

    // 验证代码层把关的测试槽日志读取：应用管理员可读 app-test-<hash>-* 日志，非管理员被拒。
    const testLogsRes = await runReleaseOp({
        op: "center_rpc",
        command: "platform_get_test_logs",
        args: {
            app_id: "echo",
            tail_lines: 50,
            user_id: devAlice.userId,
            username: devAlice.username,
        },
    });
    assert.equal(testLogsRes.ok, true);
    assert.equal(testLogsRes.found, true);
    assert.ok(
        testLogsRes.pod.startsWith(`app-test-${echoHash}-`),
        `测试槽日志 Pod 前缀不符: ${testLogsRes.pod}`,
    );
    const bobDeniedLogs = await runReleaseOp({
        op: "center_rpc",
        command: "platform_get_test_logs",
        args: {
            app_id: "echo",
            tail_lines: 20,
            user_id: devBob.userId,
            username: devBob.username,
        },
    });
    assert.equal(bobDeniedLogs.ok, false);
    assert.match(bobDeniedLogs.error || "", /管理员/);

    // 3f. Agent 裸仓直读 Gitea AI 辅助审查、提交门禁、场景 D（假模型降级+强确认+覆盖重跑）与 exception_note 透传验证
    const unreviewedSubmit = await runReleaseOp({
        op: "center_rpc",
        command: "platform_submit_release",
        args: {
            app_id: "echo",
            name: "Echo",
            user_id: devAlice.userId,
            username: devAlice.username,
        },
    });
    assert.equal(unreviewedSubmit.ok, false, "未完成 AI 审查不得提交正式发布");
    assert.match(unreviewedSubmit.error || "", /AI|审查|ai_review_release/);

    const bobDeniedRun = await runReleaseOp({
        op: "center_rpc",
        command: "platform_run_ai_review",
        args: {
            app_id: "echo",
            user_id: devBob.userId,
            username: devBob.username,
        },
    });
    assert.equal(bobDeniedRun.ok, false);
    assert.match(bobDeniedRun.error || "", /管理员/);

    // 阶段 4：真实跨节点 App Center -> Agent @ai_reviewer -> Gitea 自助 AI 审查闭环与权限隔离验证
    const bobDeniedRunAi = await devBob.send("AppCenterRunAiReviewReq", {
        app_id: "echo",
    });
    assert.notEqual(
        bobDeniedRunAi.ret,
        1,
        "非应用管理员不得触发 AppCenterRunAiReviewReq",
    );
    assert.match(bobDeniedRunAi.error?.message || "", /管理员/);

    const aliceRunAi = await devAlice.send("AppCenterRunAiReviewReq", {
        app_id: "echo",
    });
    assert.equal(
        aliceRunAi.ret,
        1,
        `应用管理员触发测试槽 AI 审查失败: ${JSON.stringify(aliceRunAi)}`,
    );
    assert.equal(aliceRunAi.status, "reviewing");

    const aliceReviewedEcho = await until(async () => {
        const list = await devAlice.send("AppCenterListReq");
        const svc = (list.services ?? []).find((s) => s.app_id === "echo");
        if (!svc?.test_slot) return false;
        if (svc.test_slot.ai_review_running) return false;
        return svc.test_slot.ai_review?.status === "failed" ? svc : false;
    }, "等待 @ai_reviewer 异步写回测试槽 AI 审查结果");
    assert.equal(
        aliceReviewedEcho.test_slot.commit_sha,
        firstTestDeploy.commit_sha,
    );
    assert.equal(
        aliceReviewedEcho.test_slot.ai_review?.error,
        "模型服务未配置",
    );
    assert.equal(
        aliceReviewedEcho.test_slot.ai_review?.commit_sha,
        firstTestDeploy.commit_sha,
    );
    assert.equal(aliceReviewedEcho.test_slot.ai_review?.review_mode, "full");

    const bobListAfterReview = await devBob.send("AppCenterListReq");
    assert.equal(
        (bobListAfterReview.services ?? []).some((s) => s.app_id === "echo"),
        false,
        "普通无权限用户绝不得在服务列表中看到测试槽或 AI 审查报告",
    );

    // 真实全链路 platform_run_ai_review -> @ai_reviewer -> 裸仓直读 Gitea + 假模型输出非法文件名/行号 → 整份降级为 failed("输出格式无效")
    const { res: invalidRefRun, lastPrompt: invalidRefPrompt } =
        await runAiReviewViaCenter("echo", {
            actor: devAlice,
            mode: "invalid_ref",
        });
    assert.equal(invalidRefRun.ok, true);
    assert.equal(invalidRefRun.image_id, firstTestDeploy.image_id);
    assert.equal(invalidRefRun.commit_sha, firstTestDeploy.commit_sha);
    assert.equal(invalidRefPrompt.found, true);
    const decodedPromptText = JSON.stringify(
        JSON.parse(invalidRefPrompt.body || "{}"),
    );
    for (const expectedPath of [
        "server/deploy.json",
        "server/VERSION",
        "server/proto/echo.proto",
        "server/src/service/echo/init.lua",
        "L1: ",
    ]) {
        assert.ok(
            decodedPromptText.includes(expectedPath),
            `裸仓直读并送入模型的审查输入缺少 ${expectedPath}`,
        );
    }
    assert.equal(invalidRefRun.ai_review?.status, "failed");
    assert.equal(invalidRefRun.ai_review?.error, "输出格式无效");

    // 假模型 HTTP 500 → 落盘固定分类文案("模型请求失败"，绝不泄漏供应商内部地址)并允许提交 + 强确认拦截
    const { res: err500Run } = await runAiReviewViaCenter("echo", {
        actor: devAlice,
        mode: "error_500",
    });
    assert.equal(err500Run.ok, true);
    assert.equal(err500Run.ai_review?.status, "failed");
    assert.equal(err500Run.ai_review?.error, "模型请求失败");
    assert.ok(
        !JSON.stringify(err500Run.ai_review).includes("internal-secret.local"),
        "failed 报告不得回显供应商原始地址",
    );

    // 名称防篡改：提交与已审测试槽不一致的 name 必须被拒
    const wrongNameSubmit = await runReleaseOp({
        op: "center_rpc",
        command: "platform_submit_release",
        args: {
            app_id: "echo",
            name: "EchoTampered",
            user_id: devAlice.userId,
            username: devAlice.username,
        },
    });
    assert.equal(
        wrongNameSubmit.ok,
        false,
        "提交与测试槽不一致的应用名必须被拒",
    );
    assert.match(wrongNameSubmit.error || "", /名称|一致/);

    // 带 exception_note 提交 failed 报告 → 验证幂等、冲突拒绝与目录协议透传
    const failedNote = "场景 D 假模型请求失败例外说明";
    const failedReqId = await submitRelease("echo", "Echo", {
        aiReview: null,
        exceptionNote: failedNote,
    });
    const idempotentSubmit = await runReleaseOp({
        op: "center_rpc",
        command: "platform_submit_release",
        args: {
            app_id: "echo",
            name: "Echo",
            exception_note: failedNote,
            user_id: devAlice.userId,
            username: devAlice.username,
        },
    });
    assert.equal(idempotentSubmit.ok, true);
    assert.equal(
        idempotentSubmit.request_id,
        failedReqId,
        "相同 exception_note 重复提交必须幂等返回原 request_id",
    );
    const conflictNoteSubmit = await runReleaseOp({
        op: "center_rpc",
        command: "platform_submit_release",
        args: {
            app_id: "echo",
            name: "Echo",
            exception_note: "改为另一段例外说明",
            user_id: devAlice.userId,
            username: devAlice.username,
        },
    });
    assert.equal(
        conflictNoteSubmit.ok,
        false,
        "待审期间修改 exception_note 再次提交必须被拒",
    );

    const listWithFailed = await admin.send("AppCenterListReq");
    const echoPendingView = (listWithFailed.services ?? []).find(
        (s) => s.app_id === "echo",
    );
    assert.equal(echoPendingView?.pending?.ai_review?.status, "failed");
    assert.equal(echoPendingView?.pending?.ai_review?.error, "模型请求失败");
    assert.equal(echoPendingView?.pending?.exception_note, failedNote);

    // 管理员不传 force_approve 批准 failed 申请必须被拒；驳回放行；带 force_approve=true 批准成功并记 override_risk
    assert.notEqual(
        (await review("echo", failedReqId, true)).ret,
        1,
        "AI 审查未完成时未勾选强行批准必须被服务端拒绝",
    );
    assert.equal(
        (await review("echo", failedReqId, false)).ret,
        1,
        "管理员驳回 failed 申请应放行",
    );

    // 驳回后再次提交同一 failed 报告并带 force_approve=true 强行批准上线 Echo 1.0.0，验证 override_risk 与 approved 剥离
    const forceReqId = await submitRelease("echo", "Echo", {
        aiReview: null,
        exceptionNote: "场景 D 强行批准验收",
    });
    assert.equal(
        (await review("echo", forceReqId, true, undefined, true)).ret,
        1,
        "带 force_approve=true 批准 failed 版本应成功",
    );
    const listAfterForce = await admin.send("AppCenterListReq");
    const echoApprovedView = (listAfterForce.services ?? []).find(
        (s) => s.app_id === "echo",
    );
    assert.ok(echoApprovedView?.approved, "Echo 应已转入 approved");
    assert.ok(
        !echoApprovedView?.approved?.ai_review,
        "转正后 approved 不得携带冗余 ai_review",
    );
    assert.ok(
        !echoApprovedView?.approved?.exception_note,
        "转正后 approved 不得携带冗余 exception_note",
    );
    assert.equal(
        echoApprovedView?.last?.override_risk,
        true,
        "强行批准必须在 last 中记录 override_risk=true",
    );

    // 恢复正常假模型后重跑审查：可覆盖原 failed 报告为 completed/pass，再次调用直接命中缓存
    const { res: passRun } = await runAiReviewViaCenter("echo", {
        actor: devAlice,
        mode: "pass",
    });
    assert.equal(
        passRun.ok,
        true,
        "原 failed 报告允许被正常重跑覆盖为 completed",
    );
    assert.equal(passRun.cached, false);
    assert.equal(passRun.ai_review?.status, "completed");
    assert.equal(passRun.ai_review?.verdict, "pass");
    const { res: cachedPassRun } = await runAiReviewViaCenter("echo", {
        actor: devAlice,
        mode: "error_500",
    });
    assert.equal(
        cachedPassRun.cached,
        true,
        "同一测试槽已完成报告再次审查应直接命中缓存",
    );
    assert.equal(cachedPassRun.ai_review?.verdict, "pass");
    const aliceCachedRunAi = await devAlice.send("AppCenterRunAiReviewReq", {
        app_id: "echo",
    });
    assert.equal(aliceCachedRunAi.ret, 1);
    assert.equal(aliceCachedRunAi.status, "cached");
    assert.equal(aliceCachedRunAi.ai_review?.verdict, "pass");
    assert.equal(
        aliceCachedRunAi.ai_review?.commit_sha,
        firstTestDeploy.commit_sha,
    );
    console.log(
        "场景 D（跨节点抽码、@ai_reviewer 自助审查、假模型降级、提交门禁、exception_note 透传、failed 强确认与重跑覆盖）通过",
    );

    await until(
        async () =>
            (
                await admin.send("EchoRepeatReq", {
                    item: { echo_value: "hello-k8s" },
                })
            ).item?.echo_value === "hello-k8s",
        "Echo K8s 正式槽上线就绪",
    );

    // 3g. 场景 E：非平台业务应用 Pod 硬隔离（只读根、/tmp 2Gi 可写、CPU 配额 50m/1、0 重启与删 Pod 重建恢复）
    const echoPodInitial = await until(
        () => getAppPod("echo"),
        "Echo 初始 Pod",
    );
    const echoPodSpec = JSON.parse(
        (await kctl("-n", appsNs, "get", "pod", echoPodInitial, "-o", "json"))
            .stdout,
    );
    const echoMainContainer = (echoPodSpec.spec?.containers ?? []).find(
        (c) => c.name === "app",
    );
    assert.equal(
        echoMainContainer?.securityContext?.readOnlyRootFilesystem,
        true,
        "业务应用主容器必须启用 readOnlyRootFilesystem",
    );
    assert.equal(echoMainContainer?.resources?.requests?.cpu, "50m");
    assert.equal(echoMainContainer?.resources?.limits?.cpu, "1");
    const echoTmpVol = (echoPodSpec.spec?.volumes ?? []).find(
        (v) => v.name === "tmp",
    );
    assert.equal(
        echoTmpVol?.emptyDir?.sizeLimit,
        "2Gi",
        "业务应用 /tmp 应挂 2Gi emptyDir",
    );
    const echoInitialRestarts =
        echoPodSpec.status?.containerStatuses?.[0]?.restartCount ?? 0;
    assert.equal(
        echoInitialRestarts,
        0,
        `Echo 初始启动应为 0 重启，实际=${echoInitialRestarts}`,
    );
    await assert.rejects(
        () =>
            kctl(
                "-n",
                appsNs,
                "exec",
                echoPodInitial,
                "--",
                "sh",
                "-c",
                "touch /opt/skynet/server/app/src/readonly_probe.lua",
            ),
        /Read-only file system/i,
        "只读根文件系统必须阻断改写应用 src 目录",
    );
    const tmpRwOut = (
        await kctl(
            "-n",
            appsNs,
            "exec",
            echoPodInitial,
            "--",
            "sh",
            "-ec",
            "echo ok-tmp > /tmp/writable_probe.txt && cat /tmp/writable_probe.txt && rm -f /tmp/writable_probe.txt",
        )
    ).stdout.trim();
    assert.equal(tmpRwOut, "ok-tmp", "业务应用 /tmp 必须可正常读写并清理");

    const echoInitialUid = echoPodSpec.metadata?.uid;
    await kctl("-n", appsNs, "delete", "pod", echoPodInitial);
    const echoPod = await until(async () => {
        const pod = await getAppPod("echo");
        if (!pod) return false;
        const uid = (
            await kctl(
                "-n",
                appsNs,
                "get",
                "pod",
                pod,
                "-o",
                "jsonpath={.metadata.uid}",
            )
        ).stdout.trim();
        return uid && uid !== echoInitialUid ? pod : false;
    }, "删 Pod 后 Echo 业务 Pod 重建就绪");
    await until(
        async () =>
            (
                await admin.send("EchoRepeatReq", {
                    item: { echo_value: "after-delete-pod" },
                })
            ).item?.echo_value === "after-delete-pod",
        "重建后 Echo 业务 Pod 恢复正常服务",
    );
    const echoRebuiltRestarts = Number(
        (
            await kctl(
                "-n",
                appsNs,
                "get",
                "pod",
                echoPod,
                "-o",
                "jsonpath={.status.containerStatuses[0].restartCount}",
            )
        ).stdout.trim() || "0",
    );
    assert.equal(
        echoRebuiltRestarts,
        0,
        `重建后 Echo Pod 重启次数应为 0，实际=${echoRebuiltRestarts}`,
    );
    console.log(
        "场景 E（只读根拦截写 src、/tmp 2Gi 可写、CPU 50m/1 正常调度与删 Pod 0 重启恢复）通过",
    );

    const echoPodUidBeforeReset = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "pod",
            echoPod,
            "-o",
            "jsonpath={.metadata.uid}",
        )
    ).stdout.trim();
    const echoPodIp = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "pod",
            echoPod,
            "-o",
            "jsonpath={.status.podIP}",
        )
    ).stdout.trim();

    // 验证非平台业务应用（echo Pod）直接向 App Center 18081 发起发布、仓库与 AI 审查内部 RPC 全部被硬拒。
    for (const cmd of [
        "platform_get_app_repo",
        "platform_build_test_app",
        "platform_run_ai_review",
    ]) {
        const echoCallerDenied = await runReleaseOp(
            {
                op: "center_rpc",
                command: cmd,
                args: {
                    app_id: "echo",
                    name: "Echo",
                    commit_sha: firstTestDeploy.commit_sha,
                    user_id: devAlice.userId,
                    username: devAlice.username,
                },
            },
            { pod: echoPod },
        );
        assert.equal(
            echoCallerDenied.ok,
            false,
            `非平台应用调用 ${cmd} 必须被拒`,
        );
        assert.match(echoCallerDenied.error || "", /Agent|平台应用|无权/);
    }

    // 验证双槽完全隔离 + 同摘要同名继承报告 / 同摘要改名失效门禁
    const resetTestDeploy = await deployTestBundle(
        "echo",
        "Echo",
        firstTestDeploy.commit_sha,
        { reset: true },
    );
    assert.equal(resetTestDeploy.status, "running");
    assert.equal(
        resetTestDeploy.image_id,
        firstTestDeploy.image_id,
        "相同提交重构建应得到相同 @sha256 摘要",
    );
    const { res: inheritedRun } = await runAiReviewViaCenter("echo", {
        actor: devAlice,
        mode: "error_500",
    });
    assert.equal(inheritedRun.ok, true);
    assert.equal(
        inheritedRun.cached,
        true,
        "同提交同摘要同名重部署测试槽应继承原 completed AI 审查报告",
    );

    const renamedDeploy = await deployTestBundle(
        "echo",
        "EchoRenamed",
        firstTestDeploy.commit_sha,
    );
    assert.equal(renamedDeploy.status, "running");
    assert.equal(renamedDeploy.image_id, firstTestDeploy.image_id);
    const renamedUnreviewedSubmit = await runReleaseOp({
        op: "center_rpc",
        command: "platform_submit_release",
        args: {
            app_id: "echo",
            name: "EchoRenamed",
            user_id: devAlice.userId,
            username: devAlice.username,
        },
    });
    assert.equal(
        renamedUnreviewedSubmit.ok,
        false,
        "同摘要改名后跳过重审直接提交必须被拒",
    );

    // 精准 OCI 镜像回收验收：
    // 1) 正式版与测试槽同摘要时手动清槽，绝不误删正式版仍在引用的镜像；
    // 2) 测试槽换新时，旧未引用测试镜像在 Gitea Packages 中被精准单点清理。
    {
        const { org } = await getGiteaAdmin();
        const listEchoPkgVersions = async () => {
            const r = await giteaApi("GET", `/packages/${org}?type=container`);
            assert.equal(r.status, 200, `查询 Gitea 镜像包失败: ${r.text}`);
            return (r.json || [])
                .filter((p) => p.name === "echo")
                .map((p) => p.version);
        };
        assert.equal(
            (await devAlice.send("AppCenterRemoveTestReq", { app_id: "echo" }))
                .ret,
            1,
            "手动清槽失败",
        );
        const versionsAfterSharedClear = await listEchoPkgVersions();
        assert.ok(
            versionsAfterSharedClear.length >= 1,
            "正式版与测试槽同摘要时清槽绝不能删光正式版仍在引用的镜像",
        );

        const pruneSrcA = await prepareEchoSourceTree({ version: "1.0.10" });
        const pruneDepA = await deployTestBundle("echo", "Echo", pruneSrcA);
        const pruneTagA = String(pruneDepA.image || "")
            .split(":")
            .pop();
        assert.ok(
            pruneTagA && pruneTagA.startsWith("build-"),
            `构建镜像标签无效: ${pruneDepA.image}`,
        );
        assert.ok(
            (await listEchoPkgVersions()).includes(pruneTagA),
            `新构建测试镜像 ${pruneTagA} 应存在于 Gitea Packages`,
        );

        const pruneSrcB = await prepareEchoSourceTree({ version: "1.0.11" });
        const pruneDepB = await deployTestBundle("echo", "Echo", pruneSrcB);
        const pruneTagB = String(pruneDepB.image || "")
            .split(":")
            .pop();
        const versionsAfterReplace = await listEchoPkgVersions();
        assert.ok(
            !versionsAfterReplace.includes(pruneTagA),
            `换槽后失去全部引用的旧测试镜像 ${pruneTagA} 应被精准回收，实际残留: ${JSON.stringify(versionsAfterReplace)}`,
        );
        assert.ok(
            versionsAfterReplace.includes(pruneTagB),
            `新测试槽镜像 ${pruneTagB} 应保留`,
        );
        console.log(
            `精准单点 OCI 镜像回收验证通过（旧测试槽 ${pruneTagA} 已清理，同摘要正式镜像与新槽 ${pruneTagB} 完好）`,
        );
    }

    // 恢复测试槽为 Echo 以衔接后续测试。
    await deployTestBundle("echo", "Echo", firstTestDeploy.commit_sha);
    assert.equal(
        (
            await kctl(
                "-n",
                appsNs,
                "get",
                "pod",
                echoPod,
                "-o",
                "jsonpath={.metadata.uid}",
            )
        ).stdout.trim(),
        echoPodUidBeforeReset,
        "重置测试槽不应影响正式槽 Pod",
    );
    assert.equal(
        (
            await admin.send("EchoRepeatReq", {
                item: { echo_value: "prod-untouched" },
            })
        ).item?.echo_value,
        "prod-untouched",
        "重置测试槽期间正式槽应持续可用",
    );

    // 验证 63 字符极限长度 app_id 的测试子域命名不超 DNS 单段 63 字符上限。
    const maxLenAppId = `a${"b".repeat(61)}c`;
    const maxLenSubdomain = `skynet-test-${appHash(maxLenAppId)}-${webPort}`;
    assert.equal(maxLenAppId.length, 63);
    assert.ok(
        maxLenSubdomain.length <= 63,
        `测试子域单段超长: ${maxLenSubdomain}`,
    );
    console.log(
        "阶段三b 立项双入口审批、App Builder 票据防重放、非平台应用拒访与双槽隔离验证通过",
    );
    const nodeIp = (
        await kctl(
            "get",
            "nodes",
            "-o",
            "jsonpath={.items[0].status.addresses[?(@.type=='InternalIP')].address}",
        )
    ).stdout.trim();

    // 验证镜像已锁定为不可变 @sha256 摘要且 Headless Service 域名就绪
    const agentDepImg = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "deployment",
            `app-${agentHash}`,
            "-o",
            "jsonpath={.spec.template.spec.containers[0].image}",
        )
    ).stdout.trim();
    assert.ok(
        agentDepImg.includes("@sha256:"),
        `镜像未锁定摘要: ${agentDepImg}`,
    );

    // 4. 准入策略与网络隔离强制验收（6 项任一未拦住直接判失败）
    const smSa = `system:serviceaccount:${coreNs}:sandbox-manager`;
    const applyAsSm = (manifest) => {
        const proc = kctl(`--as=${smSa}`, "-n", appsNs, "create", "-f", "-");
        proc.child.stdin.end(JSON.stringify(manifest));
        return proc;
    };

    // 4.1 VAP 与 Pod Security(baseline) 拒绝违规沙盒 Pod
    const goodContainer = {
        name: "runner",
        image: agentDepImg,
        command: ["/bin/sleep", "10"],
        securityContext: {
            runAsNonRoot: true,
            runAsUser: 65532,
            runAsGroup: 65532,
            readOnlyRootFilesystem: true,
            allowPrivilegeEscalation: false,
            capabilities: { drop: ["ALL"] },
        },
    };
    const sandboxLabels = {
        "skynet.io/app-hash": agentHash,
        "skynet.io/role": "sandbox",
    };
    const badPods = [
        [
            "secret-volume",
            /ValidatingAdmissionPolicy|denied|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badsec`,
                    labels: sandboxLabels,
                    ownerReferences: validOwnerRefs,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [goodContainer],
                    volumes: [
                        {
                            name: "leak",
                            secret: {
                                secretName: `app-${agentHash}-env-0000000000`,
                            },
                        },
                    ],
                },
            },
        ],
        [
            "projected-secret",
            /ValidatingAdmissionPolicy|denied|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badproj`,
                    labels: sandboxLabels,
                    ownerReferences: validOwnerRefs,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [goodContainer],
                    volumes: [
                        {
                            name: "proj",
                            projected: {
                                sources: [
                                    {
                                        secret: {
                                            name: `app-${agentHash}-env-0000000000`,
                                        },
                                    },
                                ],
                            },
                        },
                    ],
                },
            },
        ],
        [
            "wrong-role-app",
            /ValidatingAdmissionPolicy|role=sandbox|denied|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badrole`,
                    labels: {
                        "skynet.io/app-hash": agentHash,
                        "skynet.io/role": "app",
                    },
                    ownerReferences: validOwnerRefs,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [goodContainer],
                },
            },
        ],
        [
            "missing-owner",
            /ValidatingAdmissionPolicy|ownerReferences|denied|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-noowner`,
                    labels: sandboxLabels,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [goodContainer],
                },
            },
        ],
        [
            "wrong-owner",
            /ValidatingAdmissionPolicy|ownerReferences|denied|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badowner`,
                    labels: sandboxLabels,
                    ownerReferences: [
                        {
                            apiVersion: "v1",
                            kind: "Pod",
                            name: `app-${echoHash}-fake`,
                            uid: agentPodUid,
                            controller: false,
                            blockOwnerDeletion: false,
                        },
                    ],
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [goodContainer],
                },
            },
        ],
        [
            "wrong-pvc",
            /ValidatingAdmissionPolicy|denied|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badpvc`,
                    labels: sandboxLabels,
                    ownerReferences: validOwnerRefs,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [goodContainer],
                    volumes: [
                        {
                            name: "other",
                            persistentVolumeClaim: {
                                claimName: "vol-000000000000",
                            },
                        },
                    ],
                },
            },
        ],
        [
            "unpinned-image",
            /ValidatingAdmissionPolicy|denied|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badtag`,
                    labels: sandboxLabels,
                    ownerReferences: validOwnerRefs,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [
                        {
                            ...goodContainer,
                            image: `${registry}/${project}-agent-workspace:local`,
                        },
                    ],
                },
            },
        ],
        [
            "bad-run-as-group",
            /65532:65532/,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badgid`,
                    labels: sandboxLabels,
                    ownerReferences: validOwnerRefs,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [
                        {
                            ...goodContainer,
                            securityContext: {
                                ...goodContainer.securityContext,
                                runAsGroup: 1000,
                            },
                        },
                    ],
                },
            },
        ],
        [
            "privileged",
            /PodSecurity|ValidatingAdmissionPolicy|denied|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badpriv`,
                    labels: sandboxLabels,
                    ownerReferences: validOwnerRefs,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [
                        {
                            ...goodContainer,
                            securityContext: {
                                ...goodContainer.securityContext,
                                allowPrivilegeEscalation: true,
                                privileged: true,
                            },
                        },
                    ],
                },
            },
        ],
        [
            "host-port",
            /PodSecurity|hostPort|Forbidden/i,
            {
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: `sb-${agentHash}-badport`,
                    labels: sandboxLabels,
                    ownerReferences: validOwnerRefs,
                },
                spec: {
                    automountServiceAccountToken: false,
                    containers: [
                        {
                            ...goodContainer,
                            ports: [{ containerPort: 8080, hostPort: 18080 }],
                        },
                    ],
                },
            },
        ],
    ];
    for (const [label, pattern, podSpec] of badPods) {
        await assert.rejects(
            applyAsSm(podSpec),
            pattern,
            `准入策略未拒绝违规沙盒 Pod: ${label}`,
        );
    }

    // 4.2 VAP 拒绝 sandbox-manager SA 对非 sb- 的应用主 Pod 发起 pods/exec
    await assert.rejects(
        kctl(
            `--as=${smSa}`,
            "-n",
            appsNs,
            "exec",
            agentPod,
            "--",
            "echo",
            "pwned",
        ),
        /ValidatingAdmissionPolicy|sb-|denied|Forbidden/i,
        "VAP 未拒绝 sandbox-manager 对应用主 Pod 发起 exec",
    );

    // 4.3 应用主 Pod 访问 Gateway 明文端口(18787)被阻断，仅集群端口(18082)可通
    const tcpProbeLua = `
package.cpath = "../skynet_base/luaclib/?.so;" .. package.cpath
local sock = require("posix.sys.socket")
local poll = require("posix.poll")
local fcntl = require("posix.fcntl")
local unistd = require("posix.unistd")
local host, port = assert(os.getenv("P_HOST")), assert(tonumber(os.getenv("P_PORT")))
local res = sock.getaddrinfo(host, tostring(port), { family = sock.AF_INET, socktype = sock.SOCK_STREAM })
if not res or not res[1] then print("DNS_FAIL"); os.exit(2) end
local fd = assert(sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0))
local fl = assert(fcntl.fcntl(fd, fcntl.F_GETFL))
assert(fcntl.fcntl(fd, fcntl.F_SETFL, fl | fcntl.O_NONBLOCK))
local ok = sock.connect(fd, res[1])
if ok then unistd.close(fd); print("OPEN"); os.exit(0) end
local ready = poll.poll({ [fd] = { events = { OUT = true } } }, 2500)
if ready and ready > 0 then
    local err = sock.getsockopt(fd, sock.SOL_SOCKET, sock.SO_ERROR)
    unistd.close(fd)
    if err == 0 then print("OPEN"); os.exit(0) end
    print("BLOCKED")
    os.exit(1)
end
unistd.close(fd)
print("BLOCKED")
os.exit(1)
`;
    const probeFromAgentPod = async (host, port) => {
        try {
            const r = await kctl(
                "-n",
                appsNs,
                "exec",
                agentPod,
                "--",
                "env",
                `P_HOST=${host}`,
                `P_PORT=${port}`,
                "../skynet_base/bin/lua",
                "-e",
                tcpProbeLua,
            );
            return r.stdout.trim();
        } catch (err) {
            return (err.stdout || "").trim() || "BLOCKED";
        }
    };
    assert.equal(
        await probeFromAgentPod(`gateway.${coreNs}.svc`, 18787),
        "BLOCKED",
        "应用主 Pod 不应能连接 Gateway 明文口 18787",
    );
    assert.equal(
        await probeFromAgentPod(`gateway.${coreNs}.svc`, 18082),
        "OPEN",
        "应用主 Pod 应能连接 Gateway 集群口 18082",
    );

    // 4.4 应用主 Pod 内探测 169.254.169.254、跨应用 Pod IP、节点私网必须全部阻断；DNS 解析正常
    for (const [host, port, desc] of [
        ["169.254.169.254", 80, "云元数据 169.254.169.254:80"],
        [echoPodIp, 18090, `跨应用 Echo Pod ${echoPodIp}:18090`],
        [nodeIp, 6443, `节点私网 API ${nodeIp}:6443`],
        ["10.42.0.1", 443, "cni0 网桥 10.42.0.1:443"],
    ]) {
        assert.equal(
            await probeFromAgentPod(host, port),
            "BLOCKED",
            `应用主 Pod NetworkPolicy 未阻断 ${desc}`,
        );
    }

    // 4.4b apps 命名空间默认拒绝：管理员创建无策略匹配的 Pod，访问 169.254.169.254 和公网 443 均被阻断
    const denyProbePod = "unlabeled-deny-probe";
    const createDenyProbe = kctl("-n", appsNs, "create", "-f", "-");
    createDenyProbe.child.stdin.end(
        JSON.stringify({
            apiVersion: "v1",
            kind: "Pod",
            metadata: { name: denyProbePod },
            spec: {
                restartPolicy: "Never",
                automountServiceAccountToken: false,
                containers: [
                    {
                        name: "probe",
                        image: agentDepImg,
                        command: ["/bin/sleep", "120"],
                        securityContext: {
                            allowPrivilegeEscalation: false,
                            capabilities: { drop: ["ALL"] },
                        },
                    },
                ],
            },
        }),
    );
    await createDenyProbe;
    try {
        await until(async () => {
            const phase = (
                await kctl(
                    "-n",
                    appsNs,
                    "get",
                    "pod",
                    denyProbePod,
                    "-o",
                    "jsonpath={.status.phase}",
                )
            ).stdout.trim();
            return phase === "Running";
        }, "默认拒绝探测 Pod 就绪");
        for (const [host, port, desc] of [
            ["169.254.169.254", 80, "无标签 Pod -> 云元数据"],
            ["1.1.1.1", 443, "无标签 Pod -> 公网 443"],
        ]) {
            let result = "BLOCKED";
            try {
                const r = await kctl(
                    "-n",
                    appsNs,
                    "exec",
                    denyProbePod,
                    "--",
                    "env",
                    `P_HOST=${host}`,
                    `P_PORT=${port}`,
                    "../skynet_base/bin/lua",
                    "-e",
                    tcpProbeLua,
                );
                result = r.stdout.trim();
            } catch (err) {
                result = (err.stdout || "").trim() || "BLOCKED";
            }
            assert.equal(result, "BLOCKED", `默认拒绝策略未阻断 ${desc}`);
        }
    } finally {
        await kctl(
            "-n",
            appsNs,
            "delete",
            "pod",
            denyProbePod,
            "--ignore-not-found=true",
            "--grace-period=0",
            "--force",
        ).catch(() => {});
    }

    // 4.5 触发 Agent 创建真实沙盒 Pod，从沙盒 Pod 内同样验证全出网 NetworkPolicy + DNS + Landlock ABI 6 信号/抽象套接字拦截
    const sbLeaseKey =
        "netpol-audit/projects-by-id/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    await kctl(
        "-n",
        appsNs,
        "exec",
        agentPod,
        "--",
        "sh",
        "-ec",
        "mkdir -p /work/netpol-audit/projects-by-id/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    );
    const openSbLua = `
package.cpath = "../skynet_base/luaclib/?.so;" .. package.cpath
local sock = require("posix.sys.socket")
local unistd = require("posix.unistd")
local json = require("cjson")
local addr = assert(os.getenv("SANDBOX_MANAGER_ADDR"))
local host, port = assert(addr:match("^([^:]+):(%d+)$"))
local res = assert(sock.getaddrinfo(host, port, { family = sock.AF_INET, socktype = sock.SOCK_STREAM }))
local fd = assert(sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0))
assert(sock.connect(fd, res[1]))
local hs = json.encode({
    op = "exec",
    app_id = "agent",
    token = assert(os.getenv("APP_SANDBOX_TOKEN")),
    template = "workspace",
    lease_key = "${sbLeaseKey}:project/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    mountSubpaths = { workspace = "${sbLeaseKey}" },
    display_name = "audit",
    channel = "exec",
})
local payload = json.encode({ kind = "cwd", cwd = "." })
local inner = string.pack(">I4", #payload) .. payload
local buf = string.pack(">I4", #hs) .. hs .. string.pack(">BI4", 4, #inner) .. inner
local off = 0
while off < #buf do off = off + assert(unistd.write(fd, buf, #buf - off, off)) end
local function exact(n)
    local p = {}
    while n > 0 do local c = assert(unistd.read(fd, n)); if c == "" then return nil end; p[#p+1] = c; n = n - #c end
    return table.concat(p)
end
while true do
    local head = exact(5)
    if not head then break end
    local kind, len = string.unpack(">BI4", head)
    local body = len > 0 and assert(exact(len)) or ""
    if kind == 3 or kind == 6 then assert(kind == 3, body); break end
end
unistd.close(fd)
`;
    await kctl(
        "-n",
        appsNs,
        "exec",
        agentPod,
        "--",
        "../skynet_base/bin/lua",
        "-e",
        openSbLua,
    );
    const sbPods = await until(async () => {
        const list = await getSandboxPods("agent");
        return list.length > 0 ? list : false;
    }, "Agent 沙盒 Pod 启动");
    const sbPod = sbPods[0];
    const sbPodObj = JSON.parse(
        (await kctl("-n", appsNs, "get", "pod", sbPod, "-o", "json")).stdout,
    );
    assert.equal(
        sbPodObj.metadata.ownerReferences?.length,
        1,
        "沙盒 Pod 必须有且仅有一个 ownerReference",
    );
    assert.equal(sbPodObj.metadata.ownerReferences[0].kind, "Pod");
    assert.equal(sbPodObj.metadata.ownerReferences[0].name, agentPod);
    assert.equal(sbPodObj.metadata.ownerReferences[0].uid, agentPodUid);
    const sbProbePy = `
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
s = socket.socket()
s.settimeout(2.5)
try:
    s.connect((host, port))
    print("OPEN")
except Exception:
    print("BLOCKED")
finally:
    s.close()
`;
    for (const [host, port, desc] of [
        ["169.254.169.254", 80, "沙盒->云元数据"],
        [echoPodIp, 18090, "沙盒->Echo Pod"],
        [nodeIp, 6443, "沙盒->节点私网 API"],
        [`gateway.${coreNs}.svc`, 18787, "沙盒->Gateway 明文口"],
        [`mongodb.${coreNs}.svc`, 27017, "沙盒->MongoDB"],
    ]) {
        const res = (
            await kctl(
                "-n",
                appsNs,
                "exec",
                sbPod,
                "-c",
                "runner",
                "--",
                "python3",
                "-c",
                sbProbePy,
                host,
                String(port),
            )
        ).stdout.trim();
        assert.equal(res, "BLOCKED", `沙盒 Pod NetworkPolicy 未阻断 ${desc}`);
    }
    const dnsCheck = (
        await kctl(
            "-n",
            appsNs,
            "exec",
            sbPod,
            "-c",
            "runner",
            "--",
            "python3",
            "-c",
            "import socket; print(socket.gethostbyname('kubernetes.default.svc'))",
        )
    ).stdout.trim();
    assert.ok(dnsCheck.length > 0, "沙盒 Pod DNS 解析失败");

    // 4.5b 校验浏览器沙盒经 internalTargets=["platform_web"] 仅放行 skynet-test-* 测试子域，拒绝主域 skynet-<port>.localhost
    const sbOpenTest = await admin.send("AppCenterOpenTestReq", {
        app_id: "echo",
        as_admin: true,
    });
    assert.equal(sbOpenTest.ret, 1, JSON.stringify(sbOpenTest));
    const browserCallLua = `
package.cpath = "../skynet_base/luaclib/?.so;" .. package.cpath
local sock = require("posix.sys.socket")
local unistd = require("posix.unistd")
local json = require("cjson")
local addr = assert(os.getenv("SANDBOX_MANAGER_ADDR"))
local host, port = assert(addr:match("^([^:]+):(%d+)$"))
local res = assert(sock.getaddrinfo(host, port, { family = sock.AF_INET, socktype = sock.SOCK_STREAM }))
local fd = assert(sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0))
assert(sock.connect(fd, res[1]))
local hs = json.encode({
    op = "exec",
    app_id = "agent",
    token = assert(os.getenv("APP_SANDBOX_TOKEN")),
    template = "workspace",
    lease_key = "${sbLeaseKey}:project/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    mountSubpaths = { workspace = "${sbLeaseKey}" },
    display_name = "audit",
    channel = "browser",
})
local payload = json.encode({
    kind = "browser",
    session_id = "p3b-netpol",
    action = "navigate",
    url = assert(os.getenv("TARGET_URL")),
    timeout_ms = 15000,
})
local inner = string.pack(">I4", #payload) .. payload
local buf = string.pack(">I4", #hs) .. hs .. string.pack(">BI4", 4, #inner) .. inner
local off = 0
while off < #buf do off = off + assert(unistd.write(fd, buf, #buf - off, off)) end
local function exact(n)
    local p = {}
    while n > 0 do local c = assert(unistd.read(fd, n)); if c == "" then return nil end; p[#p+1] = c; n = n - #c end
    return table.concat(p)
end
local out = {}
while true do
    local head = exact(5)
    if not head then break end
    local kind, len = string.unpack(">BI4", head)
    local body = len > 0 and assert(exact(len)) or ""
    if kind == 1 then out[#out+1] = body
    elseif kind == 3 or kind == 6 then break end
end
unistd.close(fd)
io.write(table.concat(out))
`;
    const runSandboxBrowserNav = async (targetUrl) => {
        const res = await kctl(
            "-n",
            appsNs,
            "exec",
            agentPod,
            "--",
            "env",
            `TARGET_URL=${targetUrl}`,
            "../skynet_base/bin/lua",
            "-e",
            browserCallLua,
        );
        return JSON.parse(res.stdout.trim());
    };
    const sbTestNav = await runSandboxBrowserNav(sbOpenTest.test_url);
    assert.equal(
        sbTestNav.ok,
        true,
        `浏览器沙盒应能经 internalTargets 访问测试子域: ${JSON.stringify(sbTestNav)}`,
    );
    assert.equal(sbTestNav.status, 200);
    const sbMainNav = await runSandboxBrowserNav(
        `http://skynet-${webPort}.localhost:${webPort}/`,
    );
    assert.equal(
        sbMainNav.ok,
        false,
        `浏览器沙盒不应能访问旧主站域: ${JSON.stringify(sbMainNav)}`,
    );
    console.log(
        "浏览器沙盒 internalTargets=platform_web 单源下发、放行测试子域并阻断非测试子域验证通过",
    );

    // 4.5c 校验 web-client Nginx 入口端访问矩阵：真实沙盒 Pod 绕过 proxy.mjs 直连 web-client Service 时，
    // 必须拒绝本机主站 localhost、IP 别名 127.0.0.1 与旧主站域（403），仅放行合法独立测试子域（200）。
    const sbWebMatrix = JSON.parse(
        (
            await kctl(
                "-n",
                appsNs,
                "exec",
                sbPod,
                "-c",
                "runner",
                "--",
                "python3",
                "-c",
                `
import http.client, json, sys
target = sys.argv[1]
hosts = json.loads(sys.argv[2])
out = {}
for label, host in hosts.items():
    conn = http.client.HTTPConnection(target, timeout=5)
    conn.request("GET", "/", headers={"Host": host})
    resp = conn.getresponse()
    resp.read()
    out[label] = resp.status
    conn.close()
print(json.dumps(out))
`,
                `web-client.${coreNs}.svc.cluster.local:${webPort}`,
                JSON.stringify({
                    mainLocalhost: `localhost:${webPort}`,
                    legacyMainLocalhost: `skynet-${webPort}.localhost:${webPort}`,
                    mainLoopback: `127.0.0.1:${webPort}`,
                    testSubdomain: `skynet-test-${echoHash}-${webPort}.localhost:${webPort}`,
                }),
            )
        ).stdout.trim(),
    );
    assert.equal(
        sbWebMatrix.mainLocalhost,
        403,
        `沙盒 Pod 直连 web-client 本机主站 localhost 必须被拒绝: ${JSON.stringify(sbWebMatrix)}`,
    );
    assert.equal(
        sbWebMatrix.legacyMainLocalhost,
        403,
        `沙盒 Pod 直连 web-client 旧主站域必须被拒绝: ${JSON.stringify(sbWebMatrix)}`,
    );
    assert.equal(
        sbWebMatrix.mainLoopback,
        403,
        `沙盒 Pod 直连 web-client 回环地址必须被拒绝: ${JSON.stringify(sbWebMatrix)}`,
    );
    assert.equal(
        sbWebMatrix.testSubdomain,
        200,
        `沙盒 Pod 直连 web-client 合法测试子域应放行: ${JSON.stringify(sbWebMatrix)}`,
    );
    console.log(
        "web-client 入口访问矩阵（真实沙盒 Pod 拒访本机主域、仅放行测试子域）验证通过",
    );

    // 4.6 沙盒同 Pod 内实测 Landlock ABI 6 拦截信号与抽象 Unix Socket
    const landlockCheck = (
        await kctl(
            "-n",
            appsNs,
            "exec",
            sbPod,
            "-c",
            "runner",
            "--",
            "python3",
            "-c",
            `
import errno, os, socket, subprocess, sys
# 在 Landlock 外部先绑定一个抽象 Unix socket，然后进入 workspace-sandbox 检查 connect 与 kill(ppid, 0) 均返回 EPERM。
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
addr = b"\\0skynet-landlock-probe-" + str(os.getpid()).encode()
srv.bind(addr)
srv.listen(1)
ppid = os.getpid()
code = f"""
import errno, os, socket
try:
    os.kill({ppid}, 0)
    raise SystemExit("SIGNAL_NOT_BLOCKED")
except PermissionError:
    pass
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    s.connect({addr!r})
    raise SystemExit("ABSTRACT_SOCK_NOT_BLOCKED")
except OSError as e:
    if e.errno != errno.EPERM:
        raise SystemExit(f"UNEXPECTED_ERRNO={{e.errno}}")
print("LANDLOCK_ABI6_SCOPED_OK")
"""
out = subprocess.check_output(["/usr/local/libexec/workspace-sandbox", "--tcp=80", "--", "python3", "-c", code], text=True).strip()
srv.close()
print(out)
`,
        )
    ).stdout.trim();
    assert.equal(
        landlockCheck,
        "LANDLOCK_ABI6_SCOPED_OK",
        `Landlock ABI 6 作用域隔离实测失败: ${landlockCheck}`,
    );

    // 4.6b 沙盒 Pod 内实测 pod-max-pids 阻止 fork 炸弹，且 tini 回收孤儿进程无僵尸残留
    const forkBombOut = (
        await kctl(
            "-n",
            appsNs,
            "exec",
            sbPod,
            "-c",
            "runner",
            "--",
            "python3",
            "-c",
            `
import errno, glob, os, signal, time
pids = []
hit_limit = False
try:
    for _ in range(2500):
        try:
            pid = os.fork()
        except OSError as e:
            if e.errno in (errno.EAGAIN, errno.ENOMEM):
                hit_limit = True
                break
            raise
        if pid == 0:
            time.sleep(3)
            os._exit(0)
        pids.append(pid)
finally:
    for pid in pids:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    for pid in pids:
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass
assert hit_limit and 0 < len(pids) < 2200, f"hit_limit={hit_limit} spawned={len(pids)}"
# 额外制造孤儿进程并等待 tini 回收，确认无僵尸进程
for _ in range(5):
    p = os.fork()
    if p == 0:
        gp = os.fork()
        if gp == 0:
            time.sleep(0.05)
            os._exit(0)
        os._exit(0)
    os.waitpid(p, 0)
time.sleep(0.3)
zombies = []
for stat_path in glob.glob("/proc/[0-9]*/stat"):
    try:
        s = open(stat_path).read()
        if s[s.rfind(")") + 2] == "Z":
            zombies.append(stat_path)
    except OSError:
        pass
assert not zombies, f"zombies={zombies}"
print(f"FORK_LIMIT_OK:{len(pids)}")
`,
        )
    ).stdout.trim();
    assert.ok(
        forkBombOut.startsWith("FORK_LIMIT_OK:"),
        `fork 炸弹限额或 tini 回收验证失败: ${forkBombOut}`,
    );
    // 确认节点与其他 Pod 未受 fork 炸弹影响
    assert.equal(
        (
            await admin.send("EchoRepeatReq", {
                item: { echo_value: "post-fork-ok" },
            })
        ).item?.echo_value,
        "post-fork-ok",
        "fork 炸弹测试后其他应用受损",
    );

    // 4.7 应用主容器内用旧仓库默认密码直连 MongoDB root 必须认证失败
    const mongoOldPassScript = `
cat > /tmp/oldpass_probe.lua <<'LUA'
local skynet = require("skynet.manager")
local mongo = require("skynet.db.mongo")
skynet.start(function()
    local ok, res = pcall(function()
        local c = mongo.client({
            host = "mongodb.${coreNs}.svc",
            port = 27017,
        })
        local db = c:getDB("admin")
        assert(db:runCommand("ping").ok == 1, "mongodb ping failed")
        return db:auth("root", "df0ccd72312a87898617c2a944a72f5f")
    end)
    if not ok then
        print("OLD_PASS_UNEXPECTED:" .. tostring(res))
    elseif res then
        print("OLD_PASS_AUTH_OK")
    else
        print("OLD_PASS_AUTH_DENIED")
    end
    skynet.abort()
end)
LUA
cat > /tmp/oldpass.config <<'CFG'
root = "./"
base_root = "../skynet_base/"
skynet_root = base_root .. "3rd/skynet/"
thread = 2
harbor = 0
start = "oldpass_probe"
bootstrap = "snlua bootstrap"
cpath = skynet_root .. "cservice/?.so"
luaservice = "/tmp/?.lua;" .. skynet_root .. "service/?.lua;"
lualoader = skynet_root .. "lualib/loader.lua"
lua_path = skynet_root .. "lualib/?.lua;" .. skynet_root .. "lualib/?/init.lua;"
lua_cpath = skynet_root .. "luaclib/?.so;" .. base_root .. "luaclib/?.so"
CFG
timeout 15 ../skynet_base/3rd/skynet/skynet /tmp/oldpass.config 2>&1 || true
rm -f /tmp/oldpass_probe.lua /tmp/oldpass.config
`;
    const oldPassOut = (
        await kctl(
            "-n",
            appsNs,
            "exec",
            agentPod,
            "--",
            "sh",
            "-ec",
            mongoOldPassScript,
        )
    ).stdout;
    assert.ok(
        oldPassOut.includes("OLD_PASS_AUTH_DENIED"),
        `应用主容器内旧默认密码登录 MongoDB 未返回认证失败: ${oldPassOut}`,
    );
    console.log(
        "强制安全审计全通过：VAP Pod/exec 拦截、Gateway 明文隔离、全出网 isBlockedIp、MongoDB 随机密码与 Landlock ABI 6",
    );

    // 5. 不可变内容哈希 Secret、沿用入库注册 key、ownerReferences GC 与 ReplicaSet 自动重建恢复
    const readAppSecrets = async (hash, role = "app") => {
        const raw = (
            await kctl(
                "-n",
                appsNs,
                "get",
                "secrets",
                "-l",
                `skynet.io/app-hash=${hash},skynet.io/role=${role}`,
                "-o",
                "json",
            )
        ).stdout;
        return JSON.parse(raw).items || [];
    };
    const parseAppSecret = (doc) => ({
        name: doc.metadata.name,
        envHash: doc.metadata.labels["skynet.io/env-hash"],
        immutable: doc.immutable === true,
        key: Buffer.from(doc.data.APP_REGISTRATION_KEY, "base64").toString(
            "utf8",
        ),
        data: doc.data || {},
    });
    const readSingleAppSecret = async (hash) => {
        const items = await readAppSecrets(hash);
        assert.equal(
            items.length,
            1,
            `应用 ${hash} 应仅保留 1 份当前 Secret，实际=${items.map((x) => x.metadata.name).join(",")}`,
        );
        return parseAppSecret(items[0]);
    };
    const sec1 = await readSingleAppSecret(agentHash);
    assert.equal(sec1.immutable, true, "应用 Secret 应标记 immutable: true");
    assert.equal(sec1.name, `app-${agentHash}-env-${sec1.envHash}`);
    assert.equal(sec1.key.length, 64);

    // 删除 Agent Pod，验证 ownerReferences GC 自动回收旧沙盒 Pod、ReplicaSet 重建并自动恢复路由（Secret 名与注册 key 不变）
    await kctl("-n", appsNs, "delete", "pod", agentPod, "--wait=true");
    await until(
        async () => (await getSandboxPods("agent")).length === 0,
        "应用 Pod 删除后 ownerReferences GC 回收旧沙盒 Pod",
    );
    await until(async () => {
        const p = await getAppPod("agent");
        return p && p !== agentPod ? p : false;
    }, "ReplicaSet 重建 Agent Pod");
    await until(
        async () => (await admin.send("AgentSnapshotReq")).ret === 1,
        "ReplicaSet 重建后 Agent 自动恢复路由",
    );
    const secAfterRestart = await readSingleAppSecret(agentHash);
    assert.equal(secAfterRestart.key, sec1.key, "重建后应沿用入库注册 key");
    assert.equal(
        secAfterRestart.name,
        sec1.name,
        "无配置变更不应生成新哈希 Secret",
    );

    // 修改 settings 后验证生成新的不可变哈希 Secret、清理旧 Secret 并同步 Deployment secretRef
    const setRes = await admin.send("AppCenterSettingsSetReq", {
        app_id: "agent",
        settings: [{ key: "AGENT_STORAGE_LIMIT_MIB", value: "2048" }],
    });
    assert.equal(setRes.ret, 1);
    const sec2 = await until(async () => {
        const items = await readAppSecrets(agentHash);
        if (items.length !== 1 || items[0].metadata.name === sec1.name) {
            return false;
        }
        return readSingleAppSecret(agentHash);
    }, "修改 settings 后切换为新哈希 Secret 并清理旧 Secret");
    assert.equal(sec2.immutable, true);
    const depSecRef = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "deployment",
            `app-${agentHash}`,
            "-o",
            "jsonpath={.spec.template.spec.containers[0].envFrom[0].secretRef.name}",
        )
    ).stdout.trim();
    assert.equal(
        depSecRef,
        sec2.name,
        "Deployment secretRef 未切换到新哈希 Secret",
    );
    await until(
        async () => (await admin.send("AgentSnapshotReq")).ret === 1,
        "settings 更新滚动后 Agent 重新上线",
    );
    assert.equal(sec2.key, sec1.key, "更新 settings 应沿用现存注册 key");

    // 5b. 不可变内容哈希 Secret + 阶段 4 增量审查基准安全（强行批准不得作增量基准；正常 pass 批准后仅单行改动走增量审查）
    const echoOptBundle = await prepareEchoSourceTree({
        version: "1.0.0",
        deployJson:
            '{"schemaVersion":1,"main":{"schema":"echo.proto"},"settings":{"OPTIONAL_NOTE":{"title":"可选备注"}}}\n',
    });
    const echoOptTest = await deployTestBundle("echo", "Echo", echoOptBundle);
    assert.equal(echoOptTest.status, "running");
    // 上一正式版（Echo 1.0.0）是 force_approve（override_risk=true）批准的，绝不得作为增量基准，必须回退 full
    const { res: fullAfterForceRun } = await runAiReviewViaCenter("echo", {
        actor: devAlice,
        mode: "pass",
    });
    assert.equal(fullAfterForceRun.ok, true);
    assert.equal(fullAfterForceRun.ai_review?.review_mode, "full");
    assert.equal(
        fullAfterForceRun.ai_review?.base_commit_sha || "",
        "",
        "上一正式版为强行批准时，App Center 绝不得下发 base_commit_sha",
    );
    const echoOptReqId = await submitRelease("echo", "Echo", {
        aiReview: null,
    });
    assert.equal(
        (
            await review("echo", echoOptReqId, true, [
                { key: "OPTIONAL_NOTE", value: "must-vanish" },
            ])
        ).ret,
        1,
    );
    // 正常 pass 批准后推一个单行版本改动，验证 App Center 精准下发上一正式版 commit_sha 且裸仓实时算出 incremental diff
    const echoIncBundle = await prepareEchoSourceTree({
        version: "1.0.1",
        deployJson:
            '{"schemaVersion":1,"main":{"schema":"echo.proto"},"settings":{"OPTIONAL_NOTE":{"title":"可选备注"}}}\n',
    });
    const echoIncTest = await deployTestBundle("echo", "Echo", echoIncBundle);
    assert.equal(echoIncTest.status, "running");
    const { res: incPassRun } = await runAiReviewViaCenter("echo", {
        actor: devAlice,
        mode: "pass",
    });
    assert.equal(incPassRun.ok, true);
    assert.equal(incPassRun.ai_review?.review_mode, "incremental");
    assert.equal(incPassRun.ai_review?.base_commit_sha, echoOptTest.commit_sha);
    assert.match(
        incPassRun.ai_review?.diff_summary || "",
        /增量对比/,
        "增量审查报告必须包含 diff_summary",
    );
    const aliceIncList = await devAlice.send("AppCenterListReq");
    const echoIncView = (aliceIncList.services ?? []).find(
        (s) => s.app_id === "echo",
    );
    assert.equal(echoIncView?.test_slot?.commit_sha, echoIncTest.commit_sha);
    assert.equal(echoIncView?.test_slot?.ai_review?.review_mode, "incremental");
    assert.equal(
        echoIncView?.test_slot?.ai_review?.base_commit_sha,
        echoOptTest.commit_sha,
    );
    assert.equal(echoIncView?.approved?.commit_sha, echoOptTest.commit_sha);
    const echoSecBefore = await until(async () => {
        const items = await readAppSecrets(echoHash);
        if (items.length !== 1) return false;
        const sec = parseAppSecret(items[0]);
        return sec.data.OPTIONAL_NOTE &&
            Buffer.from(sec.data.OPTIONAL_NOTE, "base64").toString("utf8") ===
                "must-vanish"
            ? sec
            : false;
    }, "Echo 写入可选参数 OPTIONAL_NOTE");
    await until(async () => {
        const pod = await getAppPod("echo");
        if (!pod) return false;
        const val = await kctl(
            "-n",
            appsNs,
            "exec",
            pod,
            "--",
            "sh",
            "-c",
            'printf "%s" "${OPTIONAL_NOTE:-}"',
        )
            .then((r) => r.stdout)
            .catch(() => "");
        return val === "must-vanish";
    }, "Echo Pod 注入 OPTIONAL_NOTE");

    // 5c. 正式槽已保存参数（含机密）绝不泄露给测试槽；测试槽超基线资源必须经管理员审批
    const echoTestIsolate = await deployTestBundle(
        "echo",
        "Echo",
        echoOptBundle,
    );
    assert.equal(echoTestIsolate.status, "running");
    const echoTestSecs = await readAppSecrets(echoHash, "app-test");
    assert.equal(echoTestSecs.length, 1, "Echo 测试槽应仅保留 1 份当前 Secret");
    assert.equal(
        Object.prototype.hasOwnProperty.call(
            echoTestSecs[0].data || {},
            "OPTIONAL_NOTE",
        ),
        false,
        "测试槽 Secret 绝不应继承正式槽已保存参数 OPTIONAL_NOTE",
    );

    const echoQuotaBundle = await prepareEchoSourceTree({
        version: "1.0.1",
        deployJson:
            '{"schemaVersion":1,"main":{"schema":"echo.proto","memoryMiB":1024,"egress":true}}\n',
    });
    const echoQuotaBlocked = await deployTestBundle(
        "echo",
        "Echo",
        echoQuotaBundle,
    );
    assert.equal(
        echoQuotaBlocked.status,
        "pending_test_quota",
        `超基线测试槽资源应返回 pending_test_quota: ${JSON.stringify(echoQuotaBlocked)}`,
    );
    assert.equal(
        echoQuotaBlocked.image_id,
        undefined,
        "推镜前额度预检拦截时不应推送并产出镜像摘要",
    );
    assert.ok(echoQuotaBlocked.request_id, "应返回测试资源申请编号");
    assert.equal(
        (
            await admin.send("AppCenterReviewTestQuotaReq", {
                app_id: "echo",
                request_id: echoQuotaBlocked.request_id,
                approve: true,
            })
        ).ret,
        1,
        "管理员批准测试资源额度失败",
    );
    const echoQuotaOk = await deployTestBundle("echo", "Echo", echoQuotaBundle);
    assert.equal(
        echoQuotaOk.status,
        "running",
        `批准资源额度后测试槽应正常启动: ${JSON.stringify(echoQuotaOk)}`,
    );

    // 5c-2. 测试槽必填机密参数返回 needs_test_settings，应用管理员可独立配置并自动启动，严禁泄露或影响正式槽
    const echoTestSecretBundle = await prepareEchoSourceTree({
        version: "1.0.1",
        deployJson: `${JSON.stringify({
            schemaVersion: 1,
            main: {
                schema: "echo.proto",
                memoryMiB: 512,
                egress: false,
            },
            settings: {
                OPTIONAL_NOTE: {
                    title: "可选备注",
                    secret: false,
                    required: false,
                },
                TEST_SECRET: {
                    title: "测试专用密钥",
                    secret: true,
                    required: true,
                },
            },
        })}\n`,
    });
    const echoNeedsSettings = await deployTestBundle(
        "echo",
        "Echo",
        echoTestSecretBundle,
    );
    assert.equal(
        echoNeedsSettings.status,
        "needs_test_settings",
        `测试槽缺少必填参数应返回 needs_test_settings: ${JSON.stringify(echoNeedsSettings)}`,
    );
    assert.deepEqual(echoNeedsSettings.missing_keys, ["TEST_SECRET"]);
    assert.equal(
        (
            await devAlice.send("AppCenterTestSettingsSetReq", {
                app_id: "echo",
                settings: [
                    { key: "TEST_SECRET", value: "e2e-test-only-secret" },
                ],
            })
        ).ret,
        1,
        "应用管理员配置测试槽独立参数失败",
    );
    const testSecretVal = await until(async () => {
        const secs = await readAppSecrets(echoHash, "app-test");
        if (secs.length !== 1) return false;
        const raw = secs[0].data?.TEST_SECRET;
        if (!raw) return false;
        return Buffer.from(raw, "base64").toString("utf8");
    }, "Echo 测试槽注入独立 TEST_SECRET");
    assert.equal(testSecretVal, "e2e-test-only-secret");
    const echoTestSecsWithSecret = await readAppSecrets(echoHash, "app-test");
    assert.equal(
        Object.prototype.hasOwnProperty.call(
            echoTestSecsWithSecret[0].data || {},
            "OPTIONAL_NOTE",
        ),
        false,
        "配置独立测试参数后仍绝不应继承正式槽 OPTIONAL_NOTE",
    );
    const devAliceCatalog = await devAlice.send("AppCenterListReq", {});
    assert.equal(devAliceCatalog.ret, 1);
    const devEchoSvc = (devAliceCatalog.services || []).find(
        (s) => s.app_id === "echo",
    );
    assert.ok(devEchoSvc, "应用管理员应在服务列表中看到 echo");
    const maskedTestSecret = (devEchoSvc.test_settings || []).find(
        (item) => item.key === "TEST_SECRET",
    );
    assert.deepEqual(
        {
            key: maskedTestSecret?.key,
            value: maskedTestSecret?.value ?? "",
            configured: maskedTestSecret?.configured === true,
        },
        { key: "TEST_SECRET", value: "", configured: true },
        "测试槽机密参数在目录接口中必须脱敏，不得回显明文",
    );

    // 参数不变停启一次，Secret 哈希名不应变化
    assert.equal(
        (
            await admin.send("AppCenterSetReq", {
                app_id: "echo",
                enabled: false,
            })
        ).ret,
        1,
    );
    assert.equal(
        (
            await admin.send("AppCenterSetReq", {
                app_id: "echo",
                enabled: true,
            })
        ).ret,
        1,
    );
    await until(
        async () =>
            (
                await admin.send("EchoRepeatReq", {
                    item: { echo_value: "still-same-rev" },
                })
            ).item?.echo_value === "still-same-rev",
        "Echo 无参数变更重启就绪",
    );
    assert.equal(
        (await readSingleAppSecret(echoHash)).name,
        echoSecBefore.name,
        "参数不变连续启动两次 Secret 名不应变化",
    );

    // 清空非必填参数后，切换为新哈希 Secret 且新 Secret 与 Pod 环境变量中都不得残留该键
    assert.equal(
        (
            await admin.send("AppCenterSettingsSetReq", {
                app_id: "echo",
                settings: [{ key: "OPTIONAL_NOTE", clear: true }],
            })
        ).ret,
        1,
    );
    const echoSecAfter = await until(async () => {
        const items = await readAppSecrets(echoHash);
        if (
            items.length !== 1 ||
            items[0].metadata.name === echoSecBefore.name
        ) {
            return false;
        }
        return parseAppSecret(items[0]);
    }, "清空 OPTIONAL_NOTE 后 Echo 切换为新哈希 Secret 并清理旧 Secret");
    assert.equal(
        Object.prototype.hasOwnProperty.call(
            echoSecAfter.data,
            "OPTIONAL_NOTE",
        ),
        false,
        "清空非必填参数后 Secret 仍残留 OPTIONAL_NOTE",
    );
    await until(async () => {
        const pod = await getAppPod("echo");
        if (!pod) return false;
        const marker = await kctl(
            "-n",
            appsNs,
            "exec",
            pod,
            "--",
            "sh",
            "-c",
            'if [ "${OPTIONAL_NOTE+set}" = set ]; then echo PRESENT; else echo ABSENT; fi',
        )
            .then((r) => r.stdout.trim())
            .catch(() => "");
        return marker === "ABSENT";
    }, "清空 OPTIONAL_NOTE 后新 Pod 环境变量中不存在该键");

    console.log(
        "不可变哈希 Secret 删键、ownerReferences GC、沿用入库注册 key 与 ReplicaSet 自动恢复通过",
    );

    // 6. 验证 control.sh hotfix (基于 kubectl cp)
    const hotfixRes = await run(
        "./server/control.sh",
        [
            "hotfix",
            "gateway",
            "server/gateway/src/service/gateway/http_auth.lua",
        ],
        options,
    );
    assert.ok(
        hotfixRes.stdout.includes("完成") || hotfixRes.stdout.length > 0,
        "control.sh hotfix 未返回摘要",
    );
    console.log("control.sh hotfix (kubectl cp) 验证通过");

    // 7. 验证 App Builder 封闭编译 + crane 客户端包提取、非法源码拒绝、重启 PVC 保留、192 KiB 分页与分块下载
    await verifyClientPackages({
        coreNs,
        kctl,
        mongo,
        prepareEchoSourceTree,
        buildEchoClientSource,
        deployTestBundle,
        submitRelease,
        review,
        request,
        withAccount,
        readerUsername: "skynet-test-reader",
        until,
    });

    // 7b. 在真实 K8s + Web 宿主（Chromium）中验证目录 Echo 应用的获取、真实网关往返、刷新恢复、升级、测试子域 apps.openTest 隔离、卸载与重装
    {
        const sampleIconBytes = await readFile(
            join(root, "client/builtins/agent/store/icon.webp"),
        );
        const sampleScreenshotBytes = await readFile(
            join(root, "client/builtins/agent/store/screenshots/01.webp"),
        );
        const buildEchoClientBundle = async (version) =>
            prepareEchoSourceTree({
                version,
                clientFiles: buildEchoClientSource({
                    version,
                    description: `K8s Web 端动态验收 ${version}`,
                    permissions: ["storage", "gateway"],
                    networkOrigins: [],
                    store: {
                        category: "developer",
                        introduction: `用于真实 K8s 与 Chromium Web 端验收的 Echo 子应用（版本 ${version}），覆盖安装、通信、更新与真实商店素材展示。`,
                        releaseNotes: `版本 ${version}：同步更新测试客户端与标准商店展示素材。`,
                        icon: "store/icon.webp",
                        screenshots: ["store/screenshots/01.webp"],
                    },
                    storeAssets: {
                        "client/store/icon.webp": sampleIconBytes,
                        "client/store/screenshots/01.webp":
                            sampleScreenshotBytes,
                    },
                }),
            });
        {
            const echoWebV1Bundle = await buildEchoClientBundle("1.0.2");
            const echoWebV2Bundle = await buildEchoClientBundle("1.0.3");
            const echoWebTestBundle = await buildEchoClientBundle("1.0.4");
            const depV1 = await deployTestBundle(
                "echo",
                "Echo",
                echoWebV1Bundle,
            );
            assert.equal(depV1.status, "running");
            const reqV1 = await submitRelease("echo", "Echo");
            assert.equal((await review("echo", reqV1, true)).ret, 1);
            await until(
                async () =>
                    (
                        await admin.send("EchoRepeatReq", {
                            item: { echo_value: "web-ready" },
                        })
                    ).item?.echo_value === "web-ready",
                "Echo web-v1 上线就绪",
            );
            const depV2 = await deployTestBundle(
                "echo",
                "Echo",
                echoWebV2Bundle,
            );
            assert.equal(depV2.status, "running");
            await submitRelease("echo", "Echo");
            // 再将 1.0.4 部署到独立测试槽（不覆盖 1.0.3 的 pending 发布申请），供 Chromium 验证 apps.openTest 独立子域隔离。
            const depTest = await deployTestBundle(
                "echo",
                "Echo",
                echoWebTestBundle,
            );
            assert.equal(depTest.status, "running");
            await ensureMockLlmConfigured("pass");
            const browserRun = await docker(
                "run",
                "--rm",
                "--init",
                "--network",
                "host",
                "--ipc",
                "host",
                "--label",
                `io.skynet.test-project=${project}`,
                "-e",
                `SKYNET_WEB_ADDRESS=http://127.0.0.1:${webPort}`,
                "-e",
                `SKYNET_TEST_USERNAME=${adminUsername}`,
                "-e",
                `SKYNET_TEST_PASSWORD=${fixturePassword}`,
                ...(process.env.SKYNET_TEST_TIMEOUT_SCALE !== undefined &&
                process.env.SKYNET_TEST_TIMEOUT_SCALE !== ""
                    ? [
                          "-e",
                          `SKYNET_TEST_TIMEOUT_SCALE=${process.env.SKYNET_TEST_TIMEOUT_SCALE}`,
                      ]
                    : []),
                "skynet-agent-web-test:local",
                "node",
                "tooling/web-echo-e2e.mjs",
            );
            const timeoutLogLine = browserRun.stdout
                .split(/\r?\n/)
                .find((line) => line.startsWith("[test-timeout] "));
            if (timeoutLogLine) {
                console.log(timeoutLogLine);
            }
            if (process.env.SKYNET_TEST_TIMEOUT_SCALE?.trim()) {
                const expectedScale = Number(
                    process.env.SKYNET_TEST_TIMEOUT_SCALE.trim(),
                );
                assert.equal(
                    timeoutLogLine,
                    `[test-timeout] scale=${expectedScale}`,
                    `web-echo-e2e 未应用预期超时倍率: ${browserRun.stdout}`,
                );
            }
            assert.ok(
                browserRun.stdout.includes(
                    "K8s + Web 宿主 Echo 动态获取、网关往返、刷新恢复、升级、测试子域隔离、卸载与重装全部通过",
                ),
                browserRun.stdout,
            );
            console.log(
                "K8s + Web 宿主 Echo 动态获取、网关往返、刷新恢复、升级、测试子域隔离、卸载与重装全部通过",
            );
        }
    }

    // 7c. 校验 Web 宿主主页面与隔离 catalog-frame.html 的严格 CSP、撤权立即失效测试会话，及彻底下架 Echo 清空测试槽与管理员权限
    {
        const mainWebRes = await webHttpRequest(mainHost, "/", "GET");
        assert.equal(mainWebRes.statusCode, 200);
        const mainWebCsp = mainWebRes.headers["content-security-policy"] ?? "";
        assert.match(mainWebCsp, /script-src 'self' 'wasm-unsafe-eval';/);
        assert.doesNotMatch(mainWebCsp, /script-src[^;]*data:/);
        assert.doesNotMatch(mainWebCsp, /font-src[^;]*data:/);
        assert.equal(mainWebRes.headers["x-frame-options"], "DENY");
        const catFrameRes = await webHttpRequest(
            mainHost,
            "/catalog-frame.html",
            "GET",
        );
        assert.equal(catFrameRes.statusCode, 200);
        const catFrameCsp =
            catFrameRes.headers["content-security-policy"] ?? "";
        assert.match(catFrameCsp, /script-src 'self' blob:;/);
        assert.equal(catFrameRes.headers["x-frame-options"], "SAMEORIGIN");

        // 校验经由 web-client Nginx /apps/<app_id>/... 通用流式 HTTP 通道（Cookie 同源规则、1 MiB 双向流与安全拦截）
        {
            const rawWebHttp = (path, method, headers, bodyBuf) =>
                new Promise((resolve, reject) => {
                    const req = httpRequest(
                        {
                            hostname: "127.0.0.1",
                            port: webPort,
                            path,
                            method,
                            headers: { Host: mainHost, ...headers },
                        },
                        (res) => {
                            const chunks = [];
                            res.on("data", (chunk) => chunks.push(chunk));
                            res.on("end", () =>
                                resolve({
                                    statusCode: res.statusCode ?? 0,
                                    headers: res.headers,
                                    buffer: Buffer.concat(chunks),
                                }),
                            );
                        },
                    );
                    req.on("error", reject);
                    if (bodyBuf) req.write(bodyBuf);
                    req.end();
                });
            const loginRes = await webHttpRequest(
                mainHost,
                "/auth/login",
                "POST",
                {
                    username: adminUsername,
                    password: fixturePassword,
                },
            );
            assert.equal(loginRes.statusCode, 200);
            assert.equal(loginRes.json?.ok, true);
            const rawCookie = Array.isArray(loginRes.headers["set-cookie"])
                ? loginRes.headers["set-cookie"][0]
                : (loginRes.headers["set-cookie"] ?? "");
            const webCookie = rawCookie.split(";", 1)[0];
            assert.ok(webCookie.startsWith(`skynet_session_v1_${webPort}=`));
            const webWs = new WebSocket(`ws://127.0.0.1:${webPort}/agent`, {
                headers: {
                    Host: mainHost,
                    Origin: `http://${mainHost}`,
                    "Sec-Fetch-Site": "same-origin",
                    Cookie: webCookie,
                },
            });
            await once(webWs, "open");
            try {
                assert.equal(
                    (
                        await rawWebHttp("/apps/echo/stream/stats", "GET", {
                            Origin: "https://evil.example",
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                        })
                    ).statusCode,
                    403,
                    "Nginx /apps/ 必须拒绝跨站 Origin",
                );
                assert.equal(
                    (
                        await rawWebHttp("/apps/echo/stream/stats", "GET", {
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "none",
                        })
                    ).statusCode,
                    403,
                    "Cookie GET 必须拒绝 Sec-Fetch-Site: none",
                );
                assert.equal(
                    (
                        await rawWebHttp("/apps/echo/stream/stats", "GET", {
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                        })
                    ).statusCode,
                    200,
                    "Cookie GET Sec-Fetch-Site: same-origin 经 Nginx 应放行",
                );
                const poisonRes = await rawWebHttp(
                    "/apps/echo/stream/poison-headers",
                    "GET",
                    {
                        Cookie: webCookie,
                        "Sec-Fetch-Site": "same-origin",
                    },
                );
                assert.equal(poisonRes.statusCode, 200);
                assert.equal(
                    poisonRes.headers["set-cookie"],
                    undefined,
                    "经网关与 Nginx 后绝不能透传第三方应用 Set-Cookie",
                );
                assert.equal(
                    poisonRes.headers["access-control-allow-origin"],
                    undefined,
                );
                assert.equal(poisonRes.headers["location"], undefined);
                assert.equal(poisonRes.headers["x-custom-leak"], undefined);
                assert.equal(poisonRes.headers["etag"], '"v1"');
                assert.equal(
                    poisonRes.headers["content-security-policy"],
                    "sandbox",
                );
                assert.equal(
                    poisonRes.headers["x-content-type-options"],
                    "nosniff",
                );
                assert.equal(poisonRes.headers["x-frame-options"], "DENY");
                assert.equal(
                    poisonRes.headers["referrer-policy"],
                    "no-referrer",
                );
                assert.equal(
                    (
                        await rawWebHttp(
                            "/apps/echo/stream/upload?key=no-hdr",
                            "POST",
                            {
                                Origin: `http://${mainHost}`,
                                Cookie: webCookie,
                                "Sec-Fetch-Site": "same-origin",
                                "Content-Length": "4",
                            },
                            Buffer.from("test"),
                        )
                    ).statusCode,
                    403,
                    "写操作缺 X-Skynet-Auth: 1 必须返 403",
                );
                const payload = Buffer.alloc(1024 * 1024, 0x6b);
                const expectedSha = createHash("sha256")
                    .update(payload)
                    .digest("hex");
                const upRes = await rawWebHttp(
                    "/apps/echo/stream/upload?key=nginx-k8s",
                    "POST",
                    {
                        Origin: `http://${mainHost}`,
                        Cookie: webCookie,
                        "Sec-Fetch-Site": "same-origin",
                        "X-Skynet-Auth": "1",
                        "Content-Type": "application/octet-stream",
                        "Content-Length": String(payload.length),
                    },
                    payload,
                );
                assert.equal(
                    upRes.statusCode,
                    201,
                    upRes.buffer.toString("utf8"),
                );
                const upJson = JSON.parse(upRes.buffer.toString("utf8"));
                assert.equal(upJson.size, payload.length);
                assert.equal(upJson.sha256, expectedSha);

                const dlRes = await rawWebHttp(
                    "/apps/echo/stream/download?key=nginx-k8s",
                    "GET",
                    {
                        Cookie: webCookie,
                        "Sec-Fetch-Site": "same-origin",
                    },
                );
                assert.equal(dlRes.statusCode, 200);
                assert.equal(
                    dlRes.headers["content-length"],
                    String(payload.length),
                );
                assert.equal(
                    createHash("sha256").update(dlRes.buffer).digest("hex"),
                    expectedSha,
                );

                // 真实 64 MiB 完整流式上传到 Echo（断言 201、字节数与 SHA-256）以及 64 MiB + 1 被 Nginx 拒收 413。
                const payload64m = Buffer.alloc(64 * 1024 * 1024, 0x6d);
                const expectedSha64m = createHash("sha256")
                    .update(payload64m)
                    .digest("hex");
                const up64m = await rawWebHttp(
                    "/apps/echo/stream/upload?key=nginx-k8s-64m",
                    "POST",
                    {
                        Origin: `http://${mainHost}`,
                        Cookie: webCookie,
                        "Sec-Fetch-Site": "same-origin",
                        "X-Skynet-Auth": "1",
                        "Content-Type": "application/octet-stream",
                        "Content-Length": String(payload64m.length),
                    },
                    payload64m,
                );
                assert.equal(
                    up64m.statusCode,
                    201,
                    `64 MiB Echo 完整上传失败: ${up64m.buffer.toString("utf8")}`,
                );
                const up64mJson = JSON.parse(up64m.buffer.toString("utf8"));
                assert.equal(up64mJson.size, payload64m.length);
                assert.equal(up64mJson.sha256, expectedSha64m);

                const over64mStatus = await new Promise((resolve, reject) => {
                    let settled = false;
                    let gotResponse = false;
                    const finish = (err, status) => {
                        if (settled) return;
                        settled = true;
                        clearTimeout(timer);
                        if (err) {
                            req.destroy();
                            reject(err);
                        } else {
                            resolve(status);
                        }
                    };
                    const req = httpRequest(
                        {
                            hostname: "127.0.0.1",
                            port: webPort,
                            path: "/apps/echo/stream/upload?key=nginx-k8s-over",
                            method: "POST",
                            headers: {
                                Host: mainHost,
                                Origin: `http://${mainHost}`,
                                Cookie: webCookie,
                                "Sec-Fetch-Site": "same-origin",
                                "X-Skynet-Auth": "1",
                                "Content-Type": "application/octet-stream",
                                "Content-Length": String(64 * 1024 * 1024 + 1),
                            },
                        },
                        (res) => {
                            gotResponse = true;
                            res.resume();
                            res.on("end", () => {
                                req.destroy();
                                finish(null, res.statusCode ?? 0);
                            });
                        },
                    );
                    const timer = setTimeout(
                        () => finish(new Error("64 MiB + 1 超限探测超时")),
                        15000,
                    );
                    req.on("error", (err) => {
                        if (
                            gotResponse &&
                            (err?.code === "EPIPE" ||
                                err?.code === "ECONNRESET")
                        )
                            return;
                        finish(err);
                    });
                    req.flushHeaders();
                });
                assert.equal(
                    over64mStatus,
                    413,
                    `64 MiB + 1 上传必须被 Nginx 返回 413，实际=${over64mStatus}`,
                );
                console.log(
                    "K8s web-client Nginx /apps/<app_id>/... 通用流式 HTTP 通道（含 64 MiB 完整上传校验与超限 413）验收通过",
                );

                // 阶段三全链路真实 K8s 验收：Agent 聊天附件 + 项目文件 CRUD + .tar.gz 解压逐字节核对 + 全套安全负面用例
                const createdProj = await admin.send(
                    "AgentCloudProjectCreateReq",
                    { name: "files-e2e" },
                );
                assert.equal(
                    createdProj.ret,
                    1,
                    `创建云端项目失败: ${JSON.stringify(createdProj)}`,
                );
                const e2eProjectId = createdProj.project?.id;
                assert.ok(
                    e2eProjectId && e2eProjectId.startsWith("project/"),
                    `项目 ID 无效: ${JSON.stringify(createdProj)}`,
                );
                const e2eStorageKey = e2eProjectId.slice("project/".length);
                const encProj = encodeURIComponent(e2eProjectId);

                try {
                    // 1) 聊天附件：PNG 正常识别、SVG 伪装 .png 强制降级 file、超 2 MiB 图片 413、安全响应头与字节一致
                    const png1x1 = Buffer.from(
                        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
                        "base64",
                    );
                    const pngUp = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=attachment&filename=shot.png`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "image/png",
                            "Content-Length": String(png1x1.length),
                        },
                        png1x1,
                    );
                    assert.equal(
                        pngUp.statusCode,
                        201,
                        pngUp.buffer.toString("utf8"),
                    );
                    const pngMeta = JSON.parse(pngUp.buffer.toString("utf8"));
                    assert.equal(pngMeta.kind, "image");
                    assert.equal(pngMeta.mime_type, "image/png");
                    assert.ok(pngMeta.path.startsWith(".skynet-attachments/"));

                    const svgFake = Buffer.from(
                        '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>',
                        "utf8",
                    );
                    const svgUp = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=attachment&filename=evil.png`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "image/png",
                            "Content-Length": String(svgFake.length),
                        },
                        svgFake,
                    );
                    assert.equal(svgUp.statusCode, 201);
                    const svgMeta = JSON.parse(svgUp.buffer.toString("utf8"));
                    assert.equal(svgMeta.kind, "file");
                    assert.equal(svgMeta.mime_type, "application/octet-stream");

                    const hugePng = Buffer.concat([
                        png1x1,
                        Buffer.alloc(2 * 1024 * 1024 + 64, 0x41),
                    ]);
                    const hugeRes = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=attachment&filename=huge.png`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "image/png",
                            "Content-Length": String(hugePng.length),
                        },
                        hugePng,
                    );
                    assert.equal(
                        hugeRes.statusCode,
                        413,
                        `超 2 MiB 聊天图片应返 413: ${hugeRes.statusCode}`,
                    );

                    const pvImg = await rawWebHttp(
                        `/apps/agent/files/content?project_id=${encProj}&path=${encodeURIComponent(pngMeta.path)}&mode=preview`,
                        "GET",
                        {
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                        },
                    );
                    assert.equal(pvImg.statusCode, 200);
                    assert.equal(pvImg.headers["content-type"], "image/png");
                    assert.equal(
                        pvImg.headers["x-content-type-options"],
                        "nosniff",
                    );
                    assert.equal(
                        pvImg.headers["content-security-policy"],
                        "sandbox",
                    );
                    assert.equal(
                        pvImg.headers["cache-control"],
                        "private, no-store",
                    );
                    assert.deepEqual(pvImg.buffer, png1x1);

                    // 2) 项目文件 CRUD：新建目录/重名 409、原文件上传/重名 409/覆盖、文本预览、二进制 415、原生下载
                    const mkBody = Buffer.from(
                        JSON.stringify({ dir: "", name: "src" }),
                        "utf8",
                    );
                    const mk1 = await rawWebHttp(
                        `/apps/agent/files/mkdir?project_id=${encProj}`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "application/json",
                            "Content-Length": String(mkBody.length),
                        },
                        mkBody,
                    );
                    assert.equal(mk1.statusCode, 201);
                    const mkDup = await rawWebHttp(
                        `/apps/agent/files/mkdir?project_id=${encProj}`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "application/json",
                            "Content-Length": String(mkBody.length),
                        },
                        mkBody,
                    );
                    assert.equal(mkDup.statusCode, 409);

                    const luaV1 = Buffer.from("return 'v1'\n", "utf8");
                    const luaV2 = Buffer.from("return 'v2-updated'\n", "utf8");
                    const upLua1 = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=project&dir=src&filename=main.lua&overwrite=0`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "text/plain",
                            "Content-Length": String(luaV1.length),
                        },
                        luaV1,
                    );
                    assert.equal(upLua1.statusCode, 201);
                    const upLuaConflict = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=project&dir=src&filename=main.lua&overwrite=0`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "text/plain",
                            "Content-Length": String(luaV2.length),
                        },
                        luaV2,
                    );
                    assert.equal(upLuaConflict.statusCode, 409);
                    const upLuaOverwrite = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=project&dir=src&filename=main.lua&overwrite=1`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "text/plain",
                            "Content-Length": String(luaV2.length),
                        },
                        luaV2,
                    );
                    assert.equal(upLuaOverwrite.statusCode, 201);

                    const binBytes = Buffer.from([
                        0x00, 0x01, 0x02, 0xff, 0xfe, 0x42, 0x99,
                    ]);
                    const upBin = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=project&dir=&filename=bin.dat&overwrite=0`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "application/octet-stream",
                            "Content-Length": String(binBytes.length),
                        },
                        binBytes,
                    );
                    assert.equal(upBin.statusCode, 201);

                    const pvTxt = await rawWebHttp(
                        `/apps/agent/files/content?project_id=${encProj}&path=src%2Fmain.lua&mode=preview`,
                        "GET",
                        {
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                        },
                    );
                    assert.equal(pvTxt.statusCode, 200);
                    assert.deepEqual(pvTxt.buffer, luaV2);

                    const pvBin = await rawWebHttp(
                        `/apps/agent/files/content?project_id=${encProj}&path=bin.dat&mode=preview`,
                        "GET",
                        {
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                        },
                    );
                    assert.equal(
                        pvBin.statusCode,
                        415,
                        "二进制文件在线预览应返 415",
                    );

                    const dlBin = await rawWebHttp(
                        `/apps/agent/files/content?project_id=${encProj}&path=bin.dat&mode=download`,
                        "GET",
                        {
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                        },
                    );
                    assert.equal(dlBin.statusCode, 200);
                    assert.equal(
                        dlBin.headers["content-length"],
                        String(binBytes.length),
                    );
                    assert.deepEqual(dlBin.buffer, binBytes);

                    // 3) 符号链接越界拦截 + 真实 .tar.gz 流式导出并逐字节核对解压结果
                    const activeAgentPod = await getAppPod("agent");
                    assert.ok(activeAgentPod);
                    const encodedUserId = Buffer.from(
                        admin.userId,
                        "utf8",
                    ).toString("hex");
                    const podProjDir = `/work/${encodedUserId}/projects-by-id/${e2eStorageKey}`;
                    await kctl(
                        "-n",
                        appsNs,
                        "exec",
                        activeAgentPod,
                        "--",
                        "sh",
                        "-c",
                        `ln -sf /etc/passwd "${podProjDir}/escape.txt" && ln -sfn /etc "${podProjDir}/escape_dir"`,
                    );
                    try {
                        const listRoot = await rawWebHttp(
                            `/apps/agent/files?project_id=${encProj}&path=`,
                            "GET",
                            {
                                Cookie: webCookie,
                                "Sec-Fetch-Site": "same-origin",
                            },
                        );
                        assert.equal(listRoot.statusCode, 200);
                        const listData = JSON.parse(
                            listRoot.buffer.toString("utf8"),
                        );
                        const byName = Object.fromEntries(
                            listData.entries.map((e) => [e.name, e]),
                        );
                        assert.equal(byName.src?.kind, "dir");
                        assert.equal(byName["bin.dat"]?.kind, "file");
                        assert.equal(byName["escape.txt"]?.kind, "link");
                        assert.equal(byName.escape_dir?.kind, "link");

                        assert.equal(
                            (
                                await rawWebHttp(
                                    `/apps/agent/files?project_id=${encProj}&path=escape_dir`,
                                    "GET",
                                    {
                                        Cookie: webCookie,
                                        "Sec-Fetch-Site": "same-origin",
                                    },
                                )
                            ).statusCode,
                            403,
                            "符号链接目录列举应返 403",
                        );
                        assert.equal(
                            (
                                await rawWebHttp(
                                    `/apps/agent/files/content?project_id=${encProj}&path=escape.txt&mode=download`,
                                    "GET",
                                    {
                                        Cookie: webCookie,
                                        "Sec-Fetch-Site": "same-origin",
                                    },
                                )
                            ).statusCode,
                            403,
                            "符号链接文件读取应返 403",
                        );
                        assert.equal(
                            (
                                await rawWebHttp(
                                    `/apps/agent/files/content?project_id=${encProj}&path=..%2Fetc%2Fpasswd&mode=download`,
                                    "GET",
                                    {
                                        Cookie: webCookie,
                                        "Sec-Fetch-Site": "same-origin",
                                    },
                                )
                            ).statusCode,
                            400,
                            "越界 ../ 路径应返 400",
                        );

                        const archiveRes = await rawWebHttp(
                            `/apps/agent/files/archive?project_id=${encProj}&path=`,
                            "GET",
                            {
                                Cookie: webCookie,
                                "Sec-Fetch-Site": "same-origin",
                            },
                        );
                        assert.equal(
                            archiveRes.statusCode,
                            200,
                            archiveRes.buffer.toString("utf8"),
                        );
                        assert.equal(
                            archiveRes.headers["content-type"],
                            "application/gzip",
                        );
                        assert.equal(
                            archiveRes.headers["content-security-policy"],
                            "sandbox",
                        );
                        const tmpExtract = await mkdtemp(
                            join(tmpdir(), "skynet-e2e-tar-"),
                        );
                        try {
                            const tgzPath = join(tmpExtract, "out.tar.gz");
                            const destDir = join(tmpExtract, "extracted");
                            await mkdir(destDir, { recursive: true });
                            await writeFile(tgzPath, archiveRes.buffer);
                            await run("tar", ["-xzf", tgzPath, "-C", destDir]);
                            assert.deepEqual(
                                await readFile(
                                    join(destDir, "src", "main.lua"),
                                ),
                                luaV2,
                            );
                            assert.deepEqual(
                                await readFile(join(destDir, "bin.dat")),
                                binBytes,
                            );
                            await assert.rejects(() =>
                                readFile(join(destDir, "escape.txt")),
                            );
                            await assert.rejects(() =>
                                readFile(join(destDir, "escape_dir", "passwd")),
                            );
                        } finally {
                            await rm(tmpExtract, {
                                recursive: true,
                                force: true,
                            });
                        }
                    } finally {
                        await kctl(
                            "-n",
                            appsNs,
                            "exec",
                            activeAgentPod,
                            "--",
                            "sh",
                            "-c",
                            `rm -f "${podProjDir}/escape.txt" "${podProjDir}/escape_dir"`,
                        );
                    }

                    // 4) 软配额 413、Transfer-Encoding: chunked 上传 411、删非空目录 409 与删空目录 200
                    assert.equal(
                        (
                            await admin.send("AgentStoragePolicySetReq", {
                                limit_mib: 1,
                            })
                        ).ret,
                        1,
                    );
                    try {
                        const overQuotaBuf = Buffer.alloc(1200 * 1024, 0x51);
                        const quotaRes = await rawWebHttp(
                            `/apps/agent/files/upload?project_id=${encProj}&scope=project&dir=&filename=too-big.bin&overwrite=0`,
                            "POST",
                            {
                                Origin: `http://${mainHost}`,
                                Cookie: webCookie,
                                "Sec-Fetch-Site": "same-origin",
                                "X-Skynet-Auth": "1",
                                "Content-Type": "application/octet-stream",
                                "Content-Length": String(overQuotaBuf.length),
                            },
                            overQuotaBuf,
                        );
                        assert.equal(
                            quotaRes.statusCode,
                            413,
                            `超个人软配额应返 413: ${quotaRes.statusCode}`,
                        );
                    } finally {
                        assert.equal(
                            (
                                await admin.send("AgentStoragePolicySetReq", {
                                    use_default: true,
                                })
                            ).ret,
                            1,
                        );
                    }

                    const chunked411 = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=project&dir=&filename=chunked.txt&overwrite=0`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Transfer-Encoding": "chunked",
                        },
                        Buffer.from("chunked-body"),
                    );
                    assert.equal(
                        chunked411.statusCode,
                        411,
                        "分块上传缺 Content-Length 应返 411",
                    );

                    assert.equal(
                        (
                            await rawWebHttp(
                                `/apps/agent/files?project_id=${encProj}&path=src`,
                                "DELETE",
                                {
                                    Origin: `http://${mainHost}`,
                                    Cookie: webCookie,
                                    "Sec-Fetch-Site": "same-origin",
                                    "X-Skynet-Auth": "1",
                                },
                            )
                        ).statusCode,
                        409,
                        "删除非空目录应返 409",
                    );
                    assert.equal(
                        (
                            await rawWebHttp(
                                `/apps/agent/files?project_id=${encProj}&path=src%2Fmain.lua`,
                                "DELETE",
                                {
                                    Origin: `http://${mainHost}`,
                                    Cookie: webCookie,
                                    "Sec-Fetch-Site": "same-origin",
                                    "X-Skynet-Auth": "1",
                                },
                            )
                        ).statusCode,
                        200,
                    );
                    assert.equal(
                        (
                            await rawWebHttp(
                                `/apps/agent/files?project_id=${encProj}&path=src`,
                                "DELETE",
                                {
                                    Origin: `http://${mainHost}`,
                                    Cookie: webCookie,
                                    "Sec-Fetch-Site": "same-origin",
                                    "X-Skynet-Auth": "1",
                                },
                            )
                        ).statusCode,
                        200,
                    );

                    // 4b) 20 MiB 大体积 PNG 上传到 Agent 附件接口（超 2 MiB 触发流写中途 413 拒收）：经 Nginx+Gateway 排空后稳定读到 413 JSON
                    const hugePng20m = Buffer.alloc(20 * 1024 * 1024, 0x41);
                    Buffer.from("89504e470d0a1a0a", "hex").copy(hugePng20m, 0);
                    const hugePng20mRes = await rawWebHttp(
                        `/apps/agent/files/upload?project_id=${encProj}&scope=attachment&filename=huge20m.png`,
                        "POST",
                        {
                            Origin: `http://${mainHost}`,
                            Cookie: webCookie,
                            "Sec-Fetch-Site": "same-origin",
                            "X-Skynet-Auth": "1",
                            "Content-Type": "image/png",
                            "Content-Length": String(hugePng20m.length),
                        },
                        hugePng20m,
                    );
                    assert.equal(
                        hugePng20mRes.statusCode,
                        413,
                        `20 MiB PNG 附件拒收应稳定返回 413: ${hugePng20mRes.buffer.toString("utf8")}`,
                    );
                    assert.match(
                        JSON.parse(hugePng20mRes.buffer.toString("utf8"))
                            .error ?? "",
                        /2 MiB/,
                    );

                    // 5) 上传中途断连后 .skynet-tmp 零残留
                    await new Promise((resolveAbort) => {
                        const req = httpRequest({
                            hostname: "127.0.0.1",
                            port: webPort,
                            path: `/apps/agent/files/upload?project_id=${encProj}&scope=project&dir=&filename=aborted.bin&overwrite=0`,
                            method: "POST",
                            headers: {
                                Host: mainHost,
                                Origin: `http://${mainHost}`,
                                Cookie: webCookie,
                                "Sec-Fetch-Site": "same-origin",
                                "X-Skynet-Auth": "1",
                                "Content-Type": "application/octet-stream",
                                "Content-Length": String(1024 * 1024),
                            },
                        });
                        req.on("error", () => resolveAbort());
                        req.write(Buffer.alloc(4096, 0x33));
                        setTimeout(() => {
                            req.destroy();
                            resolveAbort();
                        }, 150);
                    });
                    await until(async () => {
                        const out = (
                            await kctl(
                                "-n",
                                appsNs,
                                "exec",
                                activeAgentPod,
                                "--",
                                "sh",
                                "-c",
                                "ls -A /work/.skynet-tmp 2>/dev/null || true",
                            )
                        ).stdout.trim();
                        return out === "";
                    }, "中断上传后 /work/.skynet-tmp 零残留");

                    console.log(
                        "K8s Agent 聊天附件、项目文件 CRUD、.tar.gz 导出与全套安全边界验收通过",
                    );
                } finally {
                    await admin.send("AgentProjectDeleteReq", {
                        project_id: e2eProjectId,
                        session_count: 0,
                    });
                }
            } finally {
                webWs.close();
            }
            // 6) WebSocket 断开（离线会话）调用 /apps/agent/files 必须返回 401
            await until(async () => {
                const offlineRes = await rawWebHttp(
                    "/apps/agent/files?project_id=project%2F00000000000000000000000000000000&path=",
                    "GET",
                    {
                        Cookie: webCookie,
                        "Sec-Fetch-Site": "same-origin",
                    },
                );
                return offlineRes.statusCode === 401;
            }, "离线会话访问 /apps/agent/files 返回 401");
        }

        // web-echo-e2e 已清理过测试槽，重新部署一次用于验证撤权吊销与彻底下架联动清理
        const redeployForClean = await deployTestBundle(
            "echo",
            "Echo",
            firstTestDeploy.commit_sha,
        );
        assert.equal(redeployForClean.status, "running");

        const openAndRedeem = async () => {
            const opened = await devAlice.send("AppCenterOpenTestReq", {
                app_id: "echo",
                as_admin: true,
            });
            assert.equal(opened.ret, 1, JSON.stringify(opened));
            const parsed = new URL(opened.test_url);
            const ticket = parsed.hash.replace(/^#test-ticket=/, "");
            const redeemRes = await webHttpRequest(
                parsed.host,
                "/auth/test-ticket",
                "POST",
                { ticket },
            );
            assert.equal(redeemRes.statusCode, 200);
            assert.equal(
                redeemRes.json?.ok,
                true,
                `兑换测试票据失败: ${redeemRes.body}`,
            );
            const rawCookie = Array.isArray(redeemRes.headers["set-cookie"])
                ? redeemRes.headers["set-cookie"][0]
                : (redeemRes.headers["set-cookie"] ?? "");
            const cookie = rawCookie.split(";", 1)[0];
            assert.ok(cookie.startsWith("skynet_session_v1="));
            return { host: parsed.host, cookie };
        };

        // 1) 撤回应用管理员权限 -> 已兑换的测试会话立即失效
        const revokedSession = await openAndRedeem();
        assert.equal(
            (
                await admin.send("UserManagementSetPermissionsReq", {
                    user_id: devAlice.userId,
                    expected_system_role: "user",
                    expected_app_admin_ids: ["echo"],
                    app_admin_changes: [{ app_id: "echo", enabled: false }],
                })
            ).ret,
            1,
        );
        const resumeAfterRevoke = await webHttpRequest(
            revokedSession.host,
            "/auth/resume",
            "POST",
            undefined,
            { Cookie: revokedSession.cookie },
        );
        assert.equal(resumeAfterRevoke.statusCode, 200);
        assert.equal(
            resumeAfterRevoke.json?.ok,
            false,
            `撤回应用管理员权限后测试会话必须立即失效: ${resumeAfterRevoke.body}`,
        );
        assert.equal(resumeAfterRevoke.json?.state, "rejected");

        // 2) 恢复权限、再开测试会话后彻底下架 echo -> 正式槽+测试槽 K8s 对象全清空、测试会话失效、立项与管理员权限收回
        assert.equal(
            (
                await admin.send("UserManagementSetPermissionsReq", {
                    user_id: devAlice.userId,
                    expected_system_role: "user",
                    expected_app_admin_ids: [],
                    app_admin_changes: [{ app_id: "echo", enabled: true }],
                })
            ).ret,
            1,
        );
        const removeSession = await openAndRedeem();
        // Echo 测试子域会话仅允许访问 echo，越界访问 /apps/agent/... 必须返回 403
        {
            const testWs = new WebSocket(`ws://127.0.0.1:${webPort}/agent`, {
                headers: {
                    Host: removeSession.host,
                    Origin: `http://${removeSession.host}`,
                    "Sec-Fetch-Site": "same-origin",
                    Cookie: removeSession.cookie,
                },
            });
            await once(testWs, "open");
            try {
                const crossAppRes = await new Promise((resolve, reject) => {
                    const req = httpRequest(
                        {
                            hostname: "127.0.0.1",
                            port: webPort,
                            path: "/apps/agent/files?project_id=project%2F00000000000000000000000000000000&path=",
                            method: "GET",
                            headers: {
                                Host: removeSession.host,
                                Cookie: removeSession.cookie,
                                "Sec-Fetch-Site": "same-origin",
                            },
                        },
                        (res) => {
                            res.resume();
                            res.on("end", () => resolve(res.statusCode ?? 0));
                        },
                    );
                    req.on("error", reject);
                    req.end();
                });
                assert.equal(
                    crossAppRes,
                    403,
                    `Echo 测试会话越界访问 /apps/agent/files 应返 403，实际=${crossAppRes}`,
                );
            } finally {
                testWs.close();
            }
        }
        const echoLifecycleId = (
            await admin.send("AppCenterListReq", {})
        ).services.find((s) => s.app_id === "echo")?.lifecycle_id;
        assert.ok(echoLifecycleId, "Echo 缺少 lifecycle_id");
        assert.equal(
            (
                await admin.send("AppCenterRemoveReq", {
                    app_id: "echo",
                    expected_lifecycle_id: "stale-lifecycle-id",
                })
            ).ret,
            2,
            "过期 lifecycle_id 下架 Echo 应被拒绝",
        );
        assert.equal(
            (
                await admin.send("AppCenterRemoveReq", {
                    app_id: "echo",
                    expected_lifecycle_id: echoLifecycleId,
                })
            ).ret,
            1,
            "彻底下架 Echo 失败",
        );
        for (const [kind, nameOrSel, isSel] of [
            ["deployment", `app-${echoHash}`, false],
            ["deployment", `app-test-${echoHash}`, false],
            ["service", `app-${echoHash}`, false],
            ["service", `app-test-${echoHash}`, false],
            ["secret", `skynet.io/app-hash=${echoHash}`, true],
            ["pods", `skynet.io/app=echo`, true],
            ["networkpolicy", `skynet.io/app-hash=${echoHash}`, true],
        ]) {
            const res = isSel
                ? await kctl(
                      "-n",
                      appsNs,
                      "get",
                      kind,
                      "-l",
                      nameOrSel,
                      "-o",
                      "name",
                  )
                : await kctl(
                      "-n",
                      appsNs,
                      "get",
                      kind,
                      nameOrSel,
                      "--ignore-not-found",
                      "-o",
                      "name",
                  );
            assert.equal(
                res.stdout.trim(),
                "",
                `下架 Echo 后仍有残留 ${kind}: ${res.stdout.trim()}`,
            );
        }
        const resumeAfterRemove = await webHttpRequest(
            removeSession.host,
            "/auth/resume",
            "POST",
            undefined,
            { Cookie: removeSession.cookie },
        );
        assert.equal(resumeAfterRemove.statusCode, 200);
        assert.equal(
            resumeAfterRemove.json?.ok,
            false,
            `下架应用后原有测试会话必须立即失效: ${resumeAfterRemove.body}`,
        );
        assert.equal(resumeAfterRemove.json?.state, "rejected");
        const echoDbAfter = await mongo(
            'const d = apps.findOne({_id:"echo"}); print(JSON.stringify({removed:d.removed,created:d.created??null,test_slot:d.test_slot??null,test_quota:d.test_quota??null,git_repo:d.git_repo??null}))',
        );
        assert.deepEqual(JSON.parse(echoDbAfter), {
            removed: true,
            created: null,
            test_slot: null,
            test_quota: null,
            git_repo: null,
        });
        {
            const { org } = await getGiteaAdmin();
            const repoCheck = await giteaApi("GET", `/repos/${org}/echo`);
            assert.equal(
                repoCheck.status,
                404,
                `下架 Echo 后 Gitea 仓库应已彻底删除，实际 status=${repoCheck.status}`,
            );
            const pkgCheck = await giteaApi(
                "GET",
                `/packages/${org}?type=container`,
            );
            assert.equal(pkgCheck.status, 200);
            assert.deepEqual(
                (pkgCheck.json || []).filter((p) => p.name === "echo"),
                [],
                "下架 Echo 后 Gitea OCI 镜像包应已全部清空",
            );
        }
        const afterRemoveRepo = await runReleaseOp({
            op: "center_rpc",
            command: "platform_get_app_repo",
            args: {
                app_id: "echo",
                name: "Echo",
                create_if_missing: true,
                user_id: devAlice.userId,
                username: devAlice.username,
            },
        });
        assert.equal(afterRemoveRepo.ok, true);
        assert.equal(
            afterRemoveRepo.status,
            "pending_create",
            "彻底下架后立项状态与管理员权限应已收回，再次同步需重新立项",
        );
    }

    // 8. 停用 agent 缩容为 0 且立即清空其全部沙盒 Pod，重启 app-center 后仍保持 0 副本
    assert.equal(
        (
            await admin.send("AppCenterSetReq", {
                app_id: "agent",
                enabled: false,
            })
        ).ret,
        1,
    );
    await until(
        async () => (await getSandboxPods("agent")).length === 0,
        "停用 Agent 清空沙盒 Pod",
    );
    const agentReplicas = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "deployment",
            `app-${agentHash}`,
            "-o",
            "jsonpath={.spec.replicas}",
        )
    ).stdout.trim();
    assert.equal(agentReplicas, "0", "停用后 Deployment 副本数应为 0");
    await kctl("-n", coreNs, "rollout", "restart", "deployment/app-center");
    await kctl(
        "-n",
        coreNs,
        "rollout",
        "status",
        "deployment/app-center",
        "--timeout=180s",
    );
    await until(
        async () =>
            (await admin.send("AppCenterListReq").catch(() => ({}))).ret === 1,
        "停用后重启 App Center 恢复目录",
    );
    const agentReplicasAfter = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "deployment",
            `app-${agentHash}`,
            "-o",
            "jsonpath={.spec.replicas}",
        )
    ).stdout.trim();
    assert.equal(
        agentReplicasAfter,
        "0",
        "重启 App Center 后已停用应用仍应保持 0 副本",
    );

    // 9. 重新启用 agent 并拉起一个活跃沙盒后直接下架，验证全部对象（含沙盒 Pod 与所有网络策略）彻底清空
    assert.equal(
        (
            await admin.send("AppCenterSetReq", {
                app_id: "agent",
                enabled: true,
            })
        ).ret,
        1,
    );
    await until(
        async () => (await admin.send("AgentSnapshotReq")).ret === 1,
        "下架前重新启用 Agent 就绪",
    );
    const activeAgentPod = await until(
        () => getAppPod("agent"),
        "下架前 Agent Pod",
    );
    await until(async () => {
        try {
            await kctl(
                "-n",
                appsNs,
                "exec",
                activeAgentPod,
                "--",
                "../skynet_base/bin/lua",
                "-e",
                openSbLua,
            );
            return true;
        } catch (err) {
            if (String(err?.stderr || "").includes("应用未授权沙盒策略")) {
                return false;
            }
            throw err;
        }
    }, "下架前沙盒策略同步并拉起活跃沙盒");
    await until(
        async () => (await getSandboxPods("agent")).length > 0,
        "下架前活跃沙盒 Pod 就绪",
    );
    const agentLifecycleId = (
        await admin.send("AppCenterListReq", {})
    ).services.find((s) => s.app_id === "agent")?.lifecycle_id;
    assert.ok(agentLifecycleId, "Agent 缺少 lifecycle_id");
    assert.equal(
        (
            await admin.send("AppCenterRemoveReq", {
                app_id: "agent",
                expected_lifecycle_id: "stale-agent-lifecycle",
            })
        ).ret,
        2,
        "过期 lifecycle_id 下架 Agent 应被拒绝",
    );
    assert.equal(
        (
            await admin.send("AppCenterRemoveReq", {
                app_id: "agent",
                expected_lifecycle_id: agentLifecycleId,
            })
        ).ret,
        1,
    );
    for (const [kind, nameOrSel, isSel] of [
        ["deployment", `app-${agentHash}`, false],
        ["service", `app-${agentHash}`, false],
        ["secret", `skynet.io/app-hash=${agentHash}`, true],
        ["pvc", `vol-${agentHash}`, false],
        ["pods", `skynet.io/app=agent`, true],
        ["networkpolicy", `skynet.io/app-hash=${agentHash}`, true],
    ]) {
        const res = isSel
            ? await kctl(
                  "-n",
                  appsNs,
                  "get",
                  kind,
                  "-l",
                  nameOrSel,
                  "-o",
                  "name",
              )
            : await kctl(
                  "-n",
                  appsNs,
                  "get",
                  kind,
                  nameOrSel,
                  "--ignore-not-found",
                  "-o",
                  "name",
              );
        assert.equal(
            res.stdout.trim(),
            "",
            `下架后仍有残留 ${kind}: ${res.stdout.trim()}`,
        );
    }
    const defaultDenyRemain = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "networkpolicy",
            "apps-default-deny",
            "-o",
            "name",
        )
    ).stdout.trim();
    assert.equal(
        defaultDenyRemain,
        "networkpolicy.networking.k8s.io/apps-default-deny",
        "下架应用不应误删 apps-default-deny",
    );
    const dbCheck = await mongo(
        'const d = apps.findOne({_id:"agent"}); print(JSON.stringify({removed:d.removed,db:d.database??null,settings:d.settings??null}))',
    );
    assert.deepEqual(JSON.parse(dbCheck), {
        removed: true,
        db: null,
        settings: null,
    });

    devAlice.ws.close();
    devBob.ws.close();
    admin.ws.close();
    console.log(
        "K8s 跨应用部署、App Builder、双槽隔离、测试子域、VAP、全出网 NetworkPolicy、crane 包提取、热修与下架彻底清除均已通过",
    );
} catch (err) {
    for (const args of [
        ["-n", coreNs, "get", "pods", "-o", "wide"],
        ["-n", appsNs, "get", "pods,svc,pvc,networkpolicy", "-o", "wide"],
        ["-n", appsNs, "get", "events", "--sort-by=.lastTimestamp"],
        ["-n", coreNs, "logs", "deployment/app-center", "--tail=60"],
        ["-n", coreNs, "logs", "deployment/app-builder", "--tail=60"],
        ["-n", coreNs, "logs", "deployment/gateway", "--tail=40"],
        ["-n", appsNs, "logs", "-l", "skynet.io/role=app", "--tail=60"],
    ]) {
        const out = await kctl(...args).catch((e) => ({
            stdout: e.stdout || "",
            stderr: e.stderr || "",
        }));
        console.error(`--- kubectl ${args.join(" ")} ---`);
        if (out.stdout) console.error(out.stdout.trim());
        if (out.stderr) console.error(out.stderr.trim());
    }
    throw err;
} finally {
    await run(
        "sh",
        ["server/tests/integration/clean_test_projects.sh", project],
        options,
    ).catch((err) => {
        console.error("清理测试项目失败:", err.stderr || err.message);
    });
}
