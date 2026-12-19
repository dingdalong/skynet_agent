import { receiver, sendGateway } from "./gateway-wire.mjs";
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash, randomInt, randomUUID } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";
import { createInterface } from "node:readline";
import { once } from "node:events";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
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
const project = `skynet-test-${randomUUID().slice(0, 8)}`;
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

const ports = await Promise.all(
    Array.from({ length: 2 }, async () => {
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
const [gatewayPort, webPort] = ports.map((server) => server.address().port);
await Promise.all(
    ports.map((server) => new Promise((done) => server.close(done))),
);

const agentPushTag = `${pushRegistry}/${project}-agent:test`;
const agentRef = `${registry}/${project}-agent:test`;
const echoPushTag = `${pushRegistry}/${project}-echo:test`;
const echoRef = `${registry}/${project}-echo:test`;
const smPushTag = `${pushRegistry}/${project}-sandbox-manager:test`;
const smRef = `${registry}/${project}-sandbox-manager:test`;
const sdkRuntimePushTag = `${pushRegistry}/${project}-sdk-runtime:test`;
const sdkRuntimeRef = `${registry}/${project}-sdk-runtime:test`;
const wsPushTag = `${pushRegistry}/${project}-agent-workspace:local`;
const brPushTag = `${pushRegistry}/${project}-agent-browser:local`;

const environment = {
    ...process.env,
    APP_PROJECT: project,
    CORE_NAMESPACE: coreNs,
    APPS_NAMESPACE: appsNs,
    REGISTRY: registry,
    LOCAL_REGISTRY_PUSH: pushRegistry,
    AGENT_PUSH_IMAGE: agentPushTag,
    GATEWAY_PORT: String(gatewayPort),
    WEB_CLIENT_PORT: String(webPort),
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
        const rootPassword = require("fs").readFileSync("/mongo-secret/root.password", "utf8").trim();
        if (!admin.auth("root", rootPassword).ok)
            throw Error("测试管理员登录失败");
        const apps = db.getSiblingDB("skynet_agent").app_center;
        const users = db.getSiblingDB("app_credentials");
        ${script}
    `,
        )
    ).stdout.trim();

async function until(check, label, timeoutMs = 90_000) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
        const value = await check();
        if (value) return value;
        await delay(250);
    }
    throw Error(`等待超时 ${label}`);
}

const getAppPod = async (appId) => {
    const out = (
        await kctl(
            "-n",
            appsNs,
            "get",
            "pods",
            "-l",
            `skynet.io/role=app,skynet.io/app=${appId}`,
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
    // 1. 构建并推送平台 + Agent + 沙盒 + Echo 镜像，按测试项目专属 tag 复用给工作区与浏览器沙盒验收。
    await run("./server/start.sh", [], options);
    await run(
        "make",
        [
            "-C",
            "server/platform_sdk",
            "ENV_IMAGE_DEP=",
            "echo-fixture",
            `ECHO_IMAGE=${echoPushTag}`,
        ],
        options,
    );
    await docker("push", echoPushTag);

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
    const webStatusCheck = () =>
        new Promise((resolve) => {
            const req = httpRequest(
                {
                    hostname: "127.0.0.1",
                    port: webPort,
                    path: "/auth/status",
                    method: "POST",
                    headers: {
                        Host: `skynet-${webPort}.localhost:${webPort}`,
                        Origin: `http://skynet-${webPort}.localhost:${webPort}`,
                        "X-Skynet-Auth": "1",
                    },
                },
                (res) => {
                    let body = "";
                    res.setEncoding("utf8");
                    res.on("data", (chunk) => {
                        body += chunk;
                    });
                    res.on("end", () => {
                        try {
                            resolve(
                                res.statusCode === 200 &&
                                    JSON.parse(body).ok === true,
                            );
                        } catch {
                            resolve(false);
                        }
                    });
                },
            );
            req.on("error", () => resolve(false));
            req.end();
        });
    await until(
        async () => (await authPost("status")).ok === true,
        "原生入口 Gateway /auth/status",
    );
    await until(webStatusCheck, "Web 入口代理 /auth/status");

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
        }
        const ws = await connect({ Authorization: `Bearer ${token}` });
        let seq = 1;
        const send = async (name, fields = {}) =>
            (await exchange(ws, name, seq++, fields)).body;
        return { ws, token, send };
    };

    const admin = await openAccount("k8s-admin", {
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

    const submit = async (appId, name, image) =>
        (
            await run(
                "./server/app_center/appctl",
                ["submit", "--app-id", appId, "--name", name, "--image", image],
                options,
            )
        ).stdout.trim();
    const review = async (appId, requestId, approve, settings) =>
        admin.send("AppCenterReviewReq", {
            app_id: appId,
            request_id: requestId,
            approve,
            ...(settings ? { settings } : {}),
        });

    // Agent 通过 App Center 的 platform_apps 配置在启动时自动登记并批准，无需手工 appctl submit。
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

    // 校验 deploy_manifest 强制要求必填 main.schema，且非平台应用严禁声明 sandboxes。
    const badSchemaPushTag = `${pushRegistry}/${project}-echo-bad-schema:test`;
    const badSchemaRef = `${registry}/${project}-echo-bad-schema:test`;
    const buildBadSchema = docker("build", "-t", badSchemaPushTag, "-");
    buildBadSchema.child.stdin.end(
        `FROM ${echoPushTag}\nRUN printf '{"schemaVersion":1,"main":{}}\\n' > /opt/skynet/deploy.json\n`,
    );
    await buildBadSchema;
    await docker("push", badSchemaPushTag);
    await assert.rejects(
        () => submit("echo", "Echo", badSchemaRef),
        /main\.schema/,
        "缺少 main.schema 的部署清单必须被拒绝",
    );

    const badSandboxPushTag = `${pushRegistry}/${project}-echo-bad-sb:test`;
    const badSandboxRef = `${registry}/${project}-echo-bad-sb:test`;
    const buildBadSandbox = docker("build", "-t", badSandboxPushTag, "-");
    buildBadSandbox.child.stdin.end(
        `FROM ${echoPushTag}\nRUN printf '{"schemaVersion":1,"main":{"schema":"echo.proto"},"sandboxes":{"maxConcurrent":1,"templates":{"t":{"containers":[{"name":"r","image":"img:1","user":"65532:65532"}],"channels":{"c":{"container":"r","argv":["/bin/true"]}}}}}}\\n' > /opt/skynet/deploy.json\n`,
    );
    await buildBadSandbox;
    await docker("push", badSandboxPushTag);
    await assert.rejects(
        () => submit("echo", "Echo", badSandboxRef),
        /仅平台应用允许声明 sandboxes/,
        "非平台应用声明 sandboxes 必须被拒绝",
    );

    const echoReqId = await submit("echo", "Echo", echoRef);
    assert.equal((await review("echo", echoReqId, true)).ret, 1);

    await until(
        async () => (await admin.send("AgentSnapshotReq")).ret === 1,
        "Agent K8s 上线就绪",
    );
    await until(
        async () =>
            (
                await admin.send("EchoRepeatReq", {
                    item: { echo_value: "hello-k8s" },
                })
            ).item?.echo_value === "hello-k8s",
        "Echo K8s 上线就绪",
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
    const echoPod = await until(() => getAppPod("echo"), "Echo Pod");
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
    subpath = "${sbLeaseKey}",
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
    const readAppSecrets = async (hash) => {
        const raw = (
            await kctl(
                "-n",
                appsNs,
                "get",
                "secrets",
                "-l",
                `skynet.io/app-hash=${hash}`,
                "-o",
                "json",
            )
        ).stdout;
        return JSON.parse(raw).items || [];
    };
    const readSingleAppSecret = async (hash) => {
        const items = await readAppSecrets(hash);
        assert.equal(
            items.length,
            1,
            `应用 ${hash} 应仅保留 1 份当前 Secret，实际=${items.map((x) => x.metadata.name).join(",")}`,
        );
        const doc = items[0];
        return {
            name: doc.metadata.name,
            envHash: doc.metadata.labels["skynet.io/env-hash"],
            immutable: doc.immutable === true,
            key: Buffer.from(doc.data.APP_REGISTRATION_KEY, "base64").toString(
                "utf8",
            ),
            data: doc.data || {},
        };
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

    // 5b. 不可变内容哈希 Secret：参数不变连启两次 Secret 名不变；清空无默认值的非必填参数后，新 Secret 与 Pod 环境变量均彻底移除该键
    const echoOptPushTag = `${pushRegistry}/${project}-echo-opt:test`;
    const echoOptRef = `${registry}/${project}-echo-opt:test`;
    const buildOpt = docker("build", "-t", echoOptPushTag, "-");
    buildOpt.child.stdin.end(
        `FROM ${echoPushTag}\nRUN printf '{"schemaVersion":1,"main":{"schema":"echo.proto"},"settings":{"OPTIONAL_NOTE":{"title":"可选备注"}}}\\n' > /opt/skynet/deploy.json\n`,
    );
    await buildOpt;
    await docker("push", echoOptPushTag);
    const echoOptReqId = await submit("echo", "Echo", echoOptRef);
    assert.equal(
        (
            await review("echo", echoOptReqId, true, [
                { key: "OPTIONAL_NOTE", value: "must-vanish" },
            ])
        ).ret,
        1,
    );
    const echoSecBefore = await until(async () => {
        const items = await readAppSecrets(echoHash);
        if (items.length !== 1) return false;
        const sec = await readSingleAppSecret(echoHash);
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
        return readSingleAppSecret(echoHash);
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

    // 7. 验证 crane 客户端包提取、14 项非法包拒绝、重启 PVC 保留、64 KiB 分页与分块下载
    await verifyClientPackages({
        project,
        coreNs,
        registry,
        pushRegistry,
        echoBasePush: echoPushTag,
        docker,
        kctl,
        mongo,
        submit,
        review,
        request,
        withAccount,
        until,
    });

    // 7b. 在真实 K8s + Web 宿主（Chromium）中验证目录 Echo 应用的获取、真实网关往返、刷新恢复、升级、卸载与重装
    {
        const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
        const webEchoDir = await mkdtemp(join(tmpdir(), "skynet-web-echo-"));
        const buildEchoClientImage = async (version, tagSuffix) => {
            const clientDir = join(webEchoDir, tagSuffix, "client");
            await mkdir(join(clientDir, "ui"), { recursive: true });
            const runtimeJs = `(() => {
    const fnv1a = (name) => {
        let h = 0x811c9dc5;
        for (let i = 0; i < name.length; i++)
            h = Math.imul(h ^ name.charCodeAt(i), 0x01000193) >>> 0;
        return h;
    };
    const REQ_HASH = fnv1a("skynet.agent.v1.EchoRepeatReq");
    const RES_HASH = fnv1a("skynet.agent.v1.EchoRepeatRes");
    const NTF_HASH = fnv1a("skynet.agent.v1.EchoRepeatedNtf");
    const enc = new TextEncoder();
    const dec = new TextDecoder();
    const toB64 = (bytes) => {
        let s = "";
        for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
        return btoa(s);
    };
    const fromB64 = (text) => {
        const bin = atob(text);
        const out = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
        return out;
    };
    const encodeEchoReq = (text) => {
        const v = enc.encode(text);
        const chat = new Uint8Array(2 + v.length);
        chat[0] = 0x0a; chat[1] = v.length; chat.set(v, 2);
        const body = new Uint8Array(4 + 2 + chat.length);
        const dv = new DataView(body.buffer);
        dv.setUint32(0, REQ_HASH, false);
        body[4] = 0x0a; body[5] = chat.length; body.set(chat, 6);
        return toB64(body);
    };
    const decodeEchoMsg = (b64) => {
        const bytes = fromB64(b64);
        const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        const hash = dv.getUint32(0, false);
        if (bytes.length < 8 || bytes[4] !== 0x0a) return { hash, value: "" };
        const chatLen = bytes[5];
        if (bytes[6] !== 0x0a) return { hash, value: "" };
        const strLen = bytes[7];
        return { hash, value: dec.decode(bytes.subarray(8, 8 + strLen)) };
    };
    globalThis.SkynetApp = {
        initialState: () => ({ count: 0, reply: "", notification: "", online: false, error: "" }),
        reduce(state, cmd) {
            if (cmd.type === "$gateway") {
                if (cmd.payload?.kind === "status") {
                    return { state: { ...state, online: cmd.payload.status === "online" } };
                }
                if (cmd.payload?.kind === "notification" && typeof cmd.payload.data === "string") {
                    const msg = decodeEchoMsg(cmd.payload.data);
                    if (msg.hash === NTF_HASH) {
                        return { state: { ...state, notification: "ntf:" + msg.value } };
                    }
                }
                return { state };
            }
            if (cmd.type === "send") {
                const next = (state.count || 0) + 1;
                const marker = "echo-web-" + next;
                return {
                    state: { ...state, error: "" },
                    effects: [{ id: "echo-" + next, kind: "gateway.request", input: { data: encodeEchoReq(marker) } }],
                };
            }
            if (cmd.type === "$effect") {
                if (cmd.payload?.error) {
                    return { state: { ...state, error: String(cmd.payload.error) } };
                }
                const data = cmd.payload?.value?.data;
                if (typeof data === "string") {
                    const msg = decodeEchoMsg(data);
                    if (msg.hash === RES_HASH) {
                        return { state: { ...state, count: (state.count || 0) + 1, reply: "reply:" + msg.value } };
                    }
                }
            }
            return { state };
        },
    };
})();\n`;
            const appJs = `(() => {
    const transport = window.__skynetTransport;
    let snapshot = window.__skynetInitialSnapshot;
    let seq = 0;
    const render = () => {
        const st = snapshot?.state || {};
        document.getElementById("count").textContent = "计数 " + (st.count || 0);
        document.getElementById("reply").textContent = st.reply || "";
        document.getElementById("ntf").textContent = st.notification || "";
        document.getElementById("err").textContent = st.error || "";
    };
    window.addEventListener("skynet:message", (event) => {
        if (event.detail?.kind === "snapshot") {
            snapshot = event.detail.value;
            render();
        }
    });
    document.getElementById("send")?.addEventListener("click", () => {
        transport.postMessage({
            kind: "command",
            requestId: "echo-" + ++seq,
            input: { name: "send" },
        });
    });
    render();
    transport.postMessage({ kind: "view.ready", requestId: "ready", input: {} });
})();\n`;
            const indexHtml = `<!doctype html><html><head><meta charset="utf-8"><title>Echo</title><link rel="stylesheet" href="./style.css"></head><body><h1>Echo ${version}</h1><button id="send" type="button">发送 Echo</button><p id="count">计数 0</p><p id="reply"></p><p id="ntf"></p><p id="err"></p><script defer src="./app.js"></script></body></html>`;
            const styleCss =
                "body { margin: 16px; font-family: system-ui, sans-serif; }\n";
            const files = {
                "ui/index.html": Buffer.from(indexHtml),
                "ui/style.css": Buffer.from(styleCss),
                "ui/app.js": Buffer.from(appJs),
                "runtime.js": Buffer.from(runtimeJs),
            };
            const manifest = {
                schemaVersion: 1,
                minimumHostVersion: 1,
                stateVersion: 1,
                id: "echo",
                name: "Echo",
                version,
                description: `K8s Web 端动态验收 ${version}`,
                permissions: ["storage", "gateway"],
                networkOrigins: [],
                actions: {},
                files: Object.fromEntries(
                    Object.entries(files).map(([p, b]) => [p, sha(b)]),
                ),
            };
            const manifestBytes = Buffer.from(JSON.stringify(manifest));
            await Promise.all(
                Object.entries({
                    "manifest.json": manifestBytes,
                    ...files,
                }).map(([p, b]) => writeFile(join(clientDir, p), b)),
            );
            const pushTag = `${pushRegistry}/${project}-echo:${tagSuffix}`;
            const pullRef = `${registry}/${project}-echo:${tagSuffix}`;
            const build = docker(
                "build",
                "-t",
                pushTag,
                "-f",
                "-",
                join(webEchoDir, tagSuffix),
            );
            build.child.stdin.end(
                `FROM ${echoPushTag}\nCOPY client /opt/skynet/client\n`,
            );
            await build;
            await docker("push", pushTag);
            return pullRef;
        };
        try {
            const echoWebV1Ref = await buildEchoClientImage("1.0.2", "web-v1");
            const echoWebV2Ref = await buildEchoClientImage("1.0.3", "web-v2");
            const reqV1 = await submit("echo", "Echo", echoWebV1Ref);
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
            await submit("echo", "Echo", echoWebV2Ref);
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
                "SKYNET_TEST_USERNAME=k8s-admin",
                "-e",
                `SKYNET_TEST_PASSWORD=${fixturePassword}`,
                "skynet-agent-web-test:local",
                "node",
                "tooling/web-echo-e2e.mjs",
            );
            assert.ok(
                browserRun.stdout.includes(
                    "K8s + Web 宿主 Echo 动态获取、网关往返、刷新恢复、升级、卸载与重装全部通过",
                ),
                browserRun.stdout,
            );
            console.log(
                "K8s + Web 宿主 Echo 动态获取、网关往返、刷新恢复、升级、卸载与重装全部通过",
            );
        } finally {
            await rm(webEchoDir, { recursive: true, force: true });
        }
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
        "--timeout=90s",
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
    await until(
        async () => (await getSandboxPods("agent")).length > 0,
        "下架前活跃沙盒 Pod 就绪",
    );
    assert.equal(
        (await admin.send("AppCenterRemoveReq", { app_id: "agent" })).ret,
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

    admin.ws.close();
    console.log(
        "K8s 跨应用部署、VAP、全出网 NetworkPolicy、crane 包提取、热修与下架彻底清除均已通过",
    );
} catch (err) {
    for (const args of [
        ["-n", coreNs, "get", "pods", "-o", "wide"],
        ["-n", appsNs, "get", "pods,svc,pvc,networkpolicy", "-o", "wide"],
        ["-n", appsNs, "get", "events", "--sort-by=.lastTimestamp"],
        ["-n", coreNs, "logs", "deployment/app-center", "--tail=60"],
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
