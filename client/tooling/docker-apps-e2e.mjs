import {
    fragmentChunkBytes,
    maxFrameBytes,
    maxMessageBytes,
    receiver,
    sendGateway,
} from "./gateway-wire.mjs";
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomInt, randomUUID } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";
import { createInterface } from "node:readline";
import { once } from "node:events";
import { createServer } from "node:net";
import { resolve, sep } from "node:path";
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
console.error(
    "跨应用验收运行器",
    process.env.SKYNET_E2E_RUNNER ?? "-",
    "测试项目",
    project,
);
const ports = await Promise.all(
    Array.from({ length: 7 }, async () => {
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
const [
    gatewayPort,
    centerPort,
    clusterPort,
    mongoPort,
    sandboxPort,
    sandboxClusterPort,
    webPort,
] = ports.map((server) => server.address().port);
await Promise.all(
    ports.map((server) => new Promise((done) => server.close(done))),
);
const environment = {
    ...process.env,
    COMPOSE_PROJECT_NAME: project,
    GATEWAY_PORT: String(gatewayPort),
    APP_CENTER_PORT: String(centerPort),
    MONGO_PORT: String(mongoPort),
    GATEWAY_CLUSTER_PORT: String(clusterPort),
    SANDBOX_MANAGER_PORT: String(sandboxPort),
    SANDBOX_MANAGER_CLUSTER_PORT: String(sandboxClusterPort),
    WEB_CLIENT_PORT: String(webPort),
};
const options = { cwd: root, env: environment, maxBuffer: 16 * 1024 * 1024 };
const compose = (...args) =>
    run(
        "docker",
        ["compose", "-p", project, "-f", "compose.yaml", ...args],
        options,
    );
const docker = (...args) => run("docker", args, options);
const container = (id) => `${project}-app-${id}`;
const sandboxContainers = async (extraFilter = []) =>
    (
        await docker(
            "ps",
            "-aq",
            "--filter",
            `label=io.skynet.sandbox-manager=${project}`,
            ...extraFilter,
        )
    ).stdout
        .trim()
        .split(/\s+/)
        .filter(Boolean);
const mongo = async (script) =>
    (
        await compose(
            "exec",
            "-T",
            "mongodb",
            "mongosh",
            "--quiet",
            "--eval",
            `
        const admin = db.getSiblingDB("admin");
        const rootPassword = require("fs").readFileSync("/mongo-secret/root.password", "utf8").trim();
        if (!admin.auth("root", rootPassword).ok)
            throw Error("测试管理员登录失败");
        const apps = db.getSiblingDB("skynet_agent").app_center;
        const users = db.getSiblingDB("app_credentials");
        const fixture = db.getSiblingDB("isolation_fixture");
        ${script}
    `,
        )
    ).stdout.trim();
async function probeDatabase(id, other, action) {
    for (const file of [
        "app_database_probe.lua",
        "app_database_probe.config",
    ]) {
        await docker(
            "cp",
            `server/tests/integration/${file}`,
            `${container(id)}:/tmp/${file}`,
        );
    }
    await docker(
        "exec",
        "-e",
        `PROBE_OTHER_DB=${other}`,
        "-e",
        `PROBE_ACTION=${action}`,
        container(id),
        "../server_template/3rd/skynet/skynet",
        "/tmp/app_database_probe.config",
    );
}
const appRunning = async (id) =>
    (
        await docker("inspect", "-f", "{{.State.Running}}", container(id))
    ).stdout.trim() === "true";
const approvedImage = async (id) =>
    (
        await docker(
            "image",
            "inspect",
            "-f",
            "{{.Id}}",
            `${container(id)}:approved`,
        )
    ).stdout.trim();
const submit = async (id, name, image = `${project}-${id}:test`) =>
    (
        await run(
            "./server/app_center/appctl",
            ["submit", "--app-id", id, "--name", name, "--image", image],
            options,
        )
    ).stdout.trim();
const namespace = "skynet.agent.v1";
const platform = (await loadProtocol("platform.proto", protocolRoot)).toJSON();
const echo = (
    await new protobuf.Root().load(
        `${root}server/server_template/tests/fixtures/echo/echo.proto`,
        { keepCase: true },
    )
).toJSON();
const codec = createCodec([
    ...["login", "user-management", "app-center"].map((id) => ({
        id,
        namespace,
        schema: platform,
    })),
    { id: "echo", namespace, schema: echo },
    {
        id: "agent",
        namespace,
        schema: (
            await loadProtocol("agent/schema.proto", protocolRoot)
        ).toJSON(),
    },
]);
async function until(check, label) {
    const end = Date.now() + 45_000;
    while (Date.now() < end) {
        const value = await check();
        if (value) return value;
        await delay(150);
    }
    throw Error(`等待超时 ${label}`);
}
let socket;
let orphanCid;
try {
    await run("make", ["-C", "server/server_template", "images"], options);
    await compose("build", "gateway", "app-center", "sandbox-manager");
    await run(
        "make",
        [
            "-C",
            "server/agent",
            `APP_PROJECT=${project}`,
            `AGENT_IMAGE=${project}-agent:test`,
            "build",
        ],
        options,
    );
    await docker(
        "build",
        "-f",
        "server/server_template/Dockerfile",
        "--target",
        "echo-fixture",
        "-t",
        `${project}-echo:test`,
        ".",
    );
    const workspaceTest = run(
        "./server/agent/tests/integration/project_containers.sh",
        [`${project}-agent:test`],
        options,
    );
    createInterface({ input: workspaceTest.child.stderr }).on(
        "line",
        (line) => {
            if (line.startsWith("跨应用验收运行器 ")) console.error(line);
        },
    );
    await workspaceTest;
    const browserTest = run(
        "./server/agent/tests/integration/browser_containers.sh",
        [`${project}-agent:test`],
        options,
    );
    createInterface({ input: browserTest.child.stderr }).on("line", (line) => {
        if (line.startsWith("跨应用验收运行器 ")) console.error(line);
    });
    await browserTest;
    await compose("up", "-d", "--wait", "mongodb");
    await mongo(`
        db.getSiblingDB("skynet_agent").user.insertMany([
            {_id: "docker-probe", user_id: "legacy-docker-id"},
            {_id: "docker-racer", user_id: "legacy-racer-id"},
        ]);
    `);
    await compose("up", "-d", "--wait", "gateway", "sandbox-manager");
    await assert.rejects(
        compose(
            "run",
            "--rm",
            "--no-deps",
            "-T",
            "-e",
            "MONGO_ROOT_PASSWORD_FILE=/etc/hostname",
            "app-center",
        ),
        (error) =>
            /初始化服务失败: \.database/.test(error.stdout + error.stderr),
    );
    const connect = async (headers = {}) => {
        const origin = `127.0.0.1:${gatewayPort}`;
        return until(async () => {
            const client = new WebSocket(`ws://${origin}/agent`, { headers });
            try {
                await once(client, "open");
                return client;
            } catch {
                client.terminate();
                return false;
            }
        }, "网关");
    };
    const tryConnect = async (headers = {}) => {
        const origin = `127.0.0.1:${gatewayPort}`;
        const client = new WebSocket(`ws://${origin}/agent`, { headers });
        try {
            await once(client, "open");
            return client;
        } catch {
            client.terminate();
            return null;
        }
    };
    const fixturePassword = randomUUID().slice(0, 6);
    const socketReceivers = new WeakMap();
    const receiverFor = (client) => {
        let receive = socketReceivers.get(client);
        if (!receive) {
            receive = receiver();
            socketReceivers.set(client, receive);
        }
        return receive;
    };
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
                12_000,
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
    const registrationStatus = async () => {
        const result = await until(async () => {
            try {
                const payload = await authPost("status");
                return payload.ok ? payload : false;
            } catch {
                return false;
            }
        }, "网关认证接口");
        return result.status;
    };
    const authAction = async (
        username,
        credential = { password: fixturePassword },
    ) => {
        if (credential.registration) {
            return authPost(
                "register",
                {
                    username,
                    password: credential.registration.password,
                    bootstrap_key: credential.registration.bootstrap_key,
                    remember_me: credential.remember_me === true,
                },
                { bearerMode: true },
            );
        }
        if (credential.token) {
            return authPost("resume", undefined, {
                bearer: credential.token,
            });
        }
        return authPost(
            "login",
            {
                username,
                password: credential.password,
                remember_me: credential.remember_me === true,
            },
            { bearerMode: true },
        );
    };
    const loginOnce = async (
        username,
        credential = { password: fixturePassword },
    ) => {
        const auth = await authAction(username, credential);
        if (!auth.ok) {
            return {
                ret: 2,
                error: {
                    message: auth.message || "",
                    retryable: auth.retryable === true,
                },
            };
        }
        const token = auth.token ?? credential.token;
        const client = await tryConnect({
            Authorization: `Bearer ${token}`,
        });
        if (!client) {
            return { ret: 2, error: { message: "WS Upgrade 被拒绝" } };
        }
        try {
            const self = (await exchange(client, "UserManagementSelfReq", 1))
                .body;
            return {
                ret: self.ret,
                identity: { username: auth.username, user_id: auth.user_id },
                gateway_version: auth.gateway_version,
                token,
            };
        } finally {
            client.close();
        }
    };
    const bootstrapKey = () =>
        until(async () => {
            const { stdout } = await compose("logs", "--no-color", "gateway");
            return [...stdout.matchAll(/首次超管注册 key=([0-9a-f]{64})/g)].at(
                -1,
            )?.[1];
        }, "首次注册 key");

    assert.equal(await registrationStatus(), "setup_required");
    const initialKey = await bootstrapKey();
    assert.notEqual((await loginOnce("docker-probe")).ret, 1);
    assert.notEqual(
        (
            await loginOnce("docker-probe", {
                registration: { password: fixturePassword },
            })
        ).ret,
        1,
    );
    await compose("restart", "--no-deps", "gateway");
    const key = await until(async () => {
        const current = await bootstrapKey();
        return current !== initialKey && current;
    }, "重启轮换首次注册 key");
    assert.notEqual(
        (
            await loginOnce("docker-probe", {
                registration: {
                    password: fixturePassword,
                    bootstrap_key: initialKey,
                },
            })
        ).ret,
        1,
    );
    const simultaneous = await Promise.all(
        [" docker-probe ", "docker-racer"].map((username) =>
            loginOnce(username, {
                registration: { password: fixturePassword, bootstrap_key: key },
            }),
        ),
    );
    assert.equal(simultaneous.filter(({ ret }) => ret === 1).length, 1);
    const bootstrapAccount = simultaneous.find(({ ret }) => ret === 1);
    const ownerName = bootstrapAccount.identity.username;
    assert.ok(
        !["legacy-docker-id", "legacy-racer-id"].includes(
            bootstrapAccount.identity.user_id,
        ),
    );
    assert.notEqual(
        (
            await loginOnce("second-super", {
                registration: {
                    password: fixturePassword,
                    bootstrap_key: key,
                },
            })
        ).ret,
        1,
    );
    assert.equal(await registrationStatus(), "closed");
    assert.notEqual(
        (await loginOnce(ownerName, { password: randomUUID() })).ret,
        1,
    );
    assert.equal(
        await mongo(`
            const records = db.getSiblingDB("skynet_agent").user_accounts.find({bootstrap: true}).toArray();
            if (records.length !== 1 || records[0].system_role !== "super_admin") throw Error("首次超管记录错误");
            print(records[0].user_id);
        `),
        bootstrapAccount.identity.user_id,
    );
    const withAccount = async (
        username,
        run,
        credential = { password: fixturePassword },
    ) => {
        const auth = await authAction(username, credential);
        assert.equal(auth.ok, true, JSON.stringify(auth));
        const token = auth.token ?? credential.token;
        const client = await connect({ Authorization: `Bearer ${token}` });
        let id = 0;
        const ask = async (name, body = {}) =>
            (await exchange(client, name, ++id, body)).body;
        try {
            return await run(
                ask,
                {
                    ret: 1,
                    identity: {
                        username: auth.username,
                        user_id: auth.user_id,
                    },
                    gateway_version: auth.gateway_version,
                    token,
                },
                client,
            );
        } finally {
            client.close();
        }
    };
    const messages = [];
    const directoryFrames = new WeakMap();
    let sequence = 0;
    const listen = async (token) => {
        const receive = receiver();
        socket = await connect({ Authorization: `Bearer ${token}` });
        socket.on("message", (part) => {
            const data = receive(part);
            if (!data) return;
            const packet = codec.decodePacket(data.toString("base64"));
            if (packet.name === "AppCenterListRes")
                directoryFrames.set(packet, data);
            messages.push(packet);
        });
    };
    const request = async (name, body = {}) => {
        const id = ++sequence;
        sendGateway(
            socket,
            Buffer.from(codec.encodePacket(name, id, body), "base64"),
        );
        return until(() => messages.find((packet) => packet.id === id), name);
    };
    const packagedGateway = (
        await compose("exec", "-T", "gateway", "cat", "VERSION")
    ).stdout.trim();
    let loginId;
    let adminToken;
    const loginAdmin = async () => {
        const auth = await authAction(ownerName, {
            password: fixturePassword,
            remember_me: true,
        });
        assert.equal(auth.ok, true, JSON.stringify(auth));
        assert.match(auth.gateway_version, /^\d+\.\d+\.\d+\+[0-9a-f]{12}$/);
        assert.equal(auth.gateway_version, packagedGateway);
        loginId ??= auth.user_id;
        assert.equal(auth.user_id, loginId);
        adminToken = auth.token;
        await listen(auth.token);
        await until(
            async () =>
                (await request("AppCenterListReq")).body.administrator === true,
            "应用中心就绪",
        );
    };
    await loginAdmin();
    const manage = async (name, args) =>
        (await request(`UserManagement${name}Req`, args)).body;
    assert.equal(
        (
            await manage("Create", {
                username: "short-password",
                password: fixturePassword.slice(1),
            })
        ).ret,
        12,
    );
    const create = async (username) => {
        const result = await manage("Create", {
            username,
            password: fixturePassword,
        });
        assert.equal(result.ret, 1);
        return result.account;
    };
    const reader = await create("docker-reader");
    const deputy = await create("docker-deputy");
    assert.equal((await manage("Self")).system_role, "super_admin");
    assert.notEqual(
        (
            await manage("SetSystemRole", {
                user_id: loginId,
                system_role: "user",
            })
        ).ret,
        1,
    );
    assert.equal(
        (
            await manage("SetSystemRole", {
                user_id: deputy.user_id,
                system_role: "admin",
            })
        ).ret,
        1,
    );
    await withAccount("docker-deputy", async (ask) => {
        assert.equal((await ask("UserManagementSelfReq")).system_role, "admin");
        assert.equal((await ask("UserManagementListReq")).accounts.length, 1);
        assert.equal(
            (await ask("AppCenterListReq")).administrator ?? false,
            false,
        );
        assert.notEqual(
            (await ask("UserManagementSetRegistrationReq", { enabled: true }))
                .ret,
            1,
        );
        assert.notEqual(
            (
                await ask("UserManagementSetSystemRoleReq", {
                    user_id: deputy.user_id,
                    system_role: "super_admin",
                })
            ).ret,
            1,
        );
        assert.notEqual(
            (
                await ask("UserManagementSetAppAdminReq", {
                    user_id: deputy.user_id,
                    app_id: "app-center",
                    enabled: true,
                })
            ).ret,
            1,
        );
        await withAccount("docker-reader", async (readerRequest) => {
            assert.equal(
                (await readerRequest("UserManagementSelfReq")).system_role,
                "user",
            );
            assert.notEqual(
                (await readerRequest("UserManagementListReq")).ret,
                1,
            );
            assert.equal(
                (await readerRequest("AppCenterListReq")).administrator ??
                    false,
                false,
            );
            assert.equal(
                (
                    await ask("UserManagementSetAppAdminReq", {
                        user_id: reader.user_id,
                        app_id: "app-center",
                        enabled: true,
                    })
                ).ret,
                1,
            );
            assert.equal(
                (await readerRequest("AppCenterListReq")).administrator,
                true,
            );
            assert.notEqual(
                (
                    await readerRequest("AgentStoragePolicySetReq", {
                        limit_mib: 2,
                    })
                ).ret,
                1,
            );
            assert.equal(
                (
                    await ask("UserManagementSetAppAdminReq", {
                        user_id: reader.user_id,
                        app_id: "app-center",
                        enabled: false,
                    })
                ).ret,
                1,
            );
            assert.equal(
                (await readerRequest("AppCenterListReq")).administrator ??
                    false,
                false,
            );
            assert.notEqual(
                (
                    await readerRequest("AppCenterSetReq", {
                        app_id: "agent",
                        enabled: true,
                    })
                ).ret,
                1,
            );
        });
    });
    assert.equal(
        (
            await manage("SetSystemRole", {
                user_id: deputy.user_id,
                system_role: "super_admin",
            })
        ).ret,
        1,
    );
    await withAccount("docker-deputy", async (ask) => {
        const outcomes = await Promise.all([
            manage("SetSystemRole", {
                user_id: deputy.user_id,
                system_role: "admin",
            }),
            ask("UserManagementSetSystemRoleReq", {
                user_id: loginId,
                system_role: "user",
            }),
        ]);
        assert.equal(outcomes.filter(({ ret }) => ret === 1).length, 1);
        // If the deputy wins first it restores the fixture owner before continuing.
        if (outcomes[1].ret === 1) {
            assert.equal(
                (
                    await ask("UserManagementSetSystemRoleReq", {
                        user_id: loginId,
                        system_role: "super_admin",
                    })
                ).ret,
                1,
            );
            assert.equal(
                (
                    await ask("UserManagementSetSystemRoleReq", {
                        user_id: deputy.user_id,
                        system_role: "admin",
                    })
                ).ret,
                1,
            );
        }
    });
    assert.notEqual(
        (
            await loginOnce("public-account", {
                registration: { password: fixturePassword },
            })
        ).ret,
        1,
    );
    assert.equal((await manage("SetRegistration", { enabled: true })).ret, 1);
    assert.equal(await registrationStatus(), "open");
    assert.notEqual(
        (
            await loginOnce("public-account", {
                registration: { password: fixturePassword.slice(1) },
            })
        ).ret,
        1,
    );
    assert.equal(
        (
            await loginOnce("public-account", {
                registration: { password: fixturePassword },
            })
        ).ret,
        1,
    );
    await withAccount("public-account", async (ask) =>
        assert.equal((await ask("UserManagementSelfReq")).system_role, "user"),
    );

    const restartStack = async () => {
        const closed = once(socket, "close");
        socket.close();
        await closed;
        await run("./server/control.sh", ["stop"], options);
        await compose("up", "-d", "--wait", "gateway", "sandbox-manager");
        await registrationStatus();
        await loginAdmin();
    };
    const list = async () => (await request("AppCenterListReq")).body.services;
    const enabled = async (id) =>
        (await list()).find((app) => app.app_id === id)?.enabled;
    const set = async (app_id, enabled) =>
        assert.equal(
            (await request("AppCenterSetReq", { app_id, enabled })).body.ret,
            1,
        );
    const review = async (app_id, request_id, approve, settings) =>
        (
            await request("AppCenterReviewReq", {
                app_id,
                request_id,
                approve,
                ...(settings ? { settings } : {}),
            })
        ).body;
    const assertAgentAbsent = async () => {
        const result = await docker(
            "ps",
            "-aq",
            "--filter",
            `name=^/${container("agent")}$`,
        );
        assert.equal(result.stdout.trim(), "");
        assert.deepEqual(await sandboxContainers(), []);
        assert.equal((await request("AgentSnapshotReq")).name, "RoutingError");
    };
    assert.deepEqual(
        (await list()).map((app) => [app.app_id, app.can_set_enabled]),
        [["app-center", false]],
    );
    assert.equal(
        (await compose("ps", "-q")).stdout.trim().split("\n").length,
        4,
    );
    await assertAgentAbsent();
    const agentRequest = await submit("agent", "Agent");
    const pendingAgent = (await list()).find((app) => app.app_id === "agent");
    assert.equal(pendingAgent.pending.request_id, agentRequest);
    assert.equal(pendingAgent.pending.deploy.memory_mib, 512);
    assert.equal(pendingAgent.pending.deploy.egress, true);
    assert.equal(pendingAgent.pending.deploy.volume_mount_path, "/work");
    assert.deepEqual(
        pendingAgent.pending.deploy.settings.map((item) => item.key),
        ["AGENT_STORAGE_LIMIT_MIB", "APP_INSTANCES"],
    );
    assert.equal(pendingAgent.can_set_enabled, false);
    await assertAgentAbsent();
    assert.equal((await review("agent", agentRequest, false)).ret, 1);
    await assertAgentAbsent();
    const resubmission = await submit("agent", "Agent");
    assert.notEqual(resubmission, agentRequest);
    assert.equal(
        (
            await review("agent", resubmission, true, [
                { key: "AGENT_STORAGE_LIMIT_MIB", value: "64" },
            ])
        ).ret,
        1,
    );
    const agentReady = async () =>
        (await request("AgentSnapshotReq")).body.ret === 1;
    await until(agentReady, "Agent 批准后就绪");
    assert.equal(await appRunning("agent"), true);
    // 零特权审计：Agent 及其沙盒镜像已锁定，且 Agent 无任何 docker.sock 挂载。
    for (const sbTag of [
        `${container("agent")}-sb-workspace-runner:approved`,
        `${container("agent")}-sb-workspace-browser:approved`,
    ]) {
        assert.ok(
            (
                await docker("image", "inspect", "-f", "{{.Id}}", sbTag)
            ).stdout.trim(),
        );
    }
    const agentMounts = JSON.parse(
        (await docker("inspect", "-f", "{{json .Mounts}}", container("agent")))
            .stdout,
    );
    assert.ok(
        agentMounts.every(
            (m) =>
                !String(m.Source).includes("docker.sock") &&
                !String(m.Destination).includes("docker.sock"),
        ),
        "Agent 不应挂载 docker.sock",
    );
    await docker(
        "exec",
        container("agent"),
        "sh",
        "-ec",
        "test ! -e /var/run/docker.sock",
    );
    await compose("restart", "--no-deps", "gateway");
    await registrationStatus();
    await loginAdmin();
    await until(agentReady, "单独重启网关后以原用户 ID 访问运行中的 Agent");
    assert.equal(await registrationStatus(), "open");
    assert.equal((await manage("SetRegistration", { enabled: false })).ret, 1);
    assert.equal(await registrationStatus(), "closed");
    await withAccount(
        "docker-reader",
        async (ask, login, readerSocket) => {
            assert.equal(
                (
                    await loginOnce("docker-reader", {
                        token: login.token,
                    })
                ).ret,
                1,
            );
            assert.equal(
                (await ask("AgentStoragePolicyGetReq")).storage_limit,
                null,
            );
            assert.equal(
                (
                    await manage("SetAppAdmin", {
                        user_id: reader.user_id,
                        app_id: "agent",
                        enabled: true,
                    })
                ).ret,
                1,
            );
            assert.equal(
                (await ask("AgentStoragePolicyGetReq")).storage_limit.limit_mib,
                64,
            );
            assert.equal(
                (
                    await ask("AgentStoragePolicySetReq", {
                        use_default: true,
                    })
                ).ret,
                1,
            );
            assert.equal(
                (await ask("AppCenterListReq")).administrator ?? false,
                false,
            );
            assert.equal(
                (
                    await manage("SetAppAdmin", {
                        user_id: reader.user_id,
                        app_id: "agent",
                        enabled: false,
                    })
                ).ret,
                1,
            );
            assert.notEqual(
                (
                    await ask("AgentStoragePolicySetReq", {
                        limit_mib: 1,
                    })
                ).ret,
                1,
            );
            const closed = once(readerSocket, "close", {
                signal: AbortSignal.timeout(5000),
            });
            assert.equal(
                (
                    await authPost("logout", undefined, {
                        bearer: login.token,
                    })
                ).ok,
                true,
            );
            await closed;
            assert.equal(
                await tryConnect({ Authorization: `Bearer ${login.token}` }),
                null,
            );
            assert.notEqual(
                (
                    await loginOnce("docker-reader", {
                        token: login.token,
                    })
                ).ret,
                1,
            );
        },
        { password: fixturePassword, remember_me: true },
    );
    console.log("账号、首次注册、系统角色、在线授权及单连接复用通过");
    const emptySnapshot = (await request("AgentSnapshotReq")).body.snapshot;
    assert.deepEqual(emptySnapshot.models, []);
    assert.equal(
        (await request("AgentChatReq", { text: "尚未配置" })).body.error
            .message,
        "Agent 管理员尚未配置模型服务",
    );
    const fixtureProvider = {
        base_url: "http://127.0.0.1:1",
        api_key: "docker-fixture",
        models: [
            { id: "fixture", name: "测试模型", image_input: false },
            { id: "second", name: "第二模型", image_input: true },
        ],
        default_model_id: "fixture",
    };
    assert.equal(
        (await request("AgentModelProviderSetReq", fixtureProvider)).body.ret,
        1,
    );
    const initialSnapshot = (await request("AgentSnapshotReq")).body.snapshot;
    const initialUsage = (await request("AgentStorageUsageReq")).body;
    assert.equal(initialUsage.ret, 1, JSON.stringify(initialUsage.error));
    assert.equal(initialUsage.limit_mib, 64);
    assert.equal(initialUsage.used_bytes, 0);
    assert.deepEqual(initialUsage.projects, []);
    assert.equal(
        (await request("AgentStoragePolicySetReq", { limit_mib: 0 })).body.ret,
        12,
    );
    assert.equal(
        (await request("AgentStoragePolicySetReq", { limit_mib: 1 })).body.ret,
        1,
    );
    assert.deepEqual(
        (await request("AgentStoragePolicyGetReq")).body.storage_limit,
        {
            limit_mib: 1,
            default_limit_mib: 64,
            overridden: true,
        },
    );
    const quotaProjectName = "云端空间验收";
    assert.equal(
        (
            await request("AgentCloudProjectCreateReq", {
                name: quotaProjectName,
            })
        ).body.ret,
        1,
    );
    const quotaProject = (
        await request("AgentSnapshotReq")
    ).body.snapshot.projects.find(
        (item) => item.cloud_project === quotaProjectName,
    );
    const quotaPath = `/work/${Buffer.from(loginId).toString("hex")}/projects-by-id/${quotaProject.id.slice("project/".length)}`;
    const workspaceContainers = async () =>
        (
            await sandboxContainers([
                "--filter",
                `label=io.skynet.project-name=${quotaProjectName}`,
            ])
        ).join("\n");
    const runAgentSandboxShell = async (
        subpath,
        projectId,
        projectName,
        script,
    ) => {
        const taskPayload = JSON.stringify({
            kind: "shell",
            cwd: "/workspace",
            timeout: 10000,
            argv: ["/bin/sh", "-ec", script],
        });
        return docker(
            "exec",
            "-e",
            `SB_SUBPATH=${subpath}`,
            "-e",
            `SB_LEASE=${subpath}:${projectId}`,
            "-e",
            `SB_DISPLAY=${projectName}`,
            "-e",
            `SB_TASK=${taskPayload}`,
            container("agent"),
            "../server_template/bin/lua",
            "-e",
            `
                package.cpath = "../server_template/luaclib/?.so;" .. package.cpath
                local sock = require("posix.sys.socket")
                local unistd = require("posix.unistd")
                local json = require("cjson")
                local addr = assert(os.getenv("SANDBOX_MANAGER_ADDR"))
                local host, raw_port = assert(addr:match("^([^:]+):(%d+)$"))
                local fd = assert(sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0))
                assert(sock.connect(fd, { family = sock.AF_INET, addr = host, port = tonumber(raw_port) }))
                local function write_all(buf)
                    local off = 0
                    while off < #buf do
                        off = off + assert(unistd.write(fd, buf, #buf - off, off))
                    end
                end
                local hs = json.encode({
                    op = "exec",
                    app_id = "agent",
                    token = assert(os.getenv("APP_SANDBOX_TOKEN")),
                    template = "workspace",
                    lease_key = assert(os.getenv("SB_LEASE")),
                    subpath = assert(os.getenv("SB_SUBPATH")),
                    display_name = assert(os.getenv("SB_DISPLAY")),
                    channel = "exec",
                })
                local task = assert(os.getenv("SB_TASK"))
                local inner = string.pack(">I4", #task) .. task
                write_all(string.pack(">I4", #hs) .. hs .. string.pack(">BI4", 4, #inner) .. inner)
                local function exact(n)
                    local parts = {}
                    while n > 0 do
                        local chunk = assert(unistd.read(fd, n))
                        if chunk == "" then return nil end
                        parts[#parts + 1] = chunk
                        n = n - #chunk
                    end
                    return table.concat(parts)
                end
                local code = 125
                while true do
                    local head = exact(5)
                    if not head then break end
                    local kind, len = string.unpack(">BI4", head)
                    local body = len > 0 and assert(exact(len)) or ""
                    if kind == 1 then io.stdout:write(body); io.stdout:flush()
                    elseif kind == 2 then io.stderr:write(body); io.stderr:flush()
                    elseif kind == 6 then io.stderr:write("SANDBOX_ERR:" .. body .. "\\n"); code = 6; break
                    elseif kind == 3 then code = body:byte(1) or 125; break end
                end
                unistd.close(fd)
                os.exit(code)
            `,
        );
    };
    await runAgentSandboxShell(
        quotaPath.slice("/work/".length),
        quotaProject.id,
        quotaProjectName,
        `
            mkdir -p build/nested .tool-cache
            printf source > source.txt
            python3 -c 'from pathlib import Path; Path("build/nested/output").write_bytes(b"x" * 1048576)'
            ln -s /usr .tool-cache/external-link
        `,
    );
    // 阶段 2 网络边界审计：沙盒容器内经桥接网关尝试访问全部平台端口与 Agent 随机集群端口必须全部连不上。
    {
        const runnerCid = (
            await sandboxContainers([
                "--filter",
                "label=io.skynet.sandbox-container=runner",
            ])
        )[0];
        assert.ok(runnerCid, "应存在运行中的 runner 沙盒容器");
        const bridgeGw = (
            await docker(
                "network",
                "inspect",
                "-f",
                "{{(index .IPAM.Config 0).Gateway}}",
                `${project}-sandbox-exec`,
            )
        ).stdout.trim();
        assert.ok(bridgeGw, "未获取到沙盒执行网桥接网关地址");
        const { stdout: agentLogs, stderr: agentErr } = await docker(
            "logs",
            container("agent"),
        );
        const liveAgentPort = Number(
            [
                ...(agentLogs + agentErr).matchAll(
                    /endpoint=127\.0\.0\.1:(\d+)/g,
                ),
            ].at(-1)?.[1],
        );
        assert.ok(liveAgentPort > 0, "未获取到 Agent 实际集群端口");
        const webProbe = createServer().listen(webPort, "127.0.0.1");
        await once(webProbe, "listening");
        try {
            const targetPorts = [
                centerPort,
                clusterPort,
                gatewayPort,
                webPort,
                mongoPort,
                sandboxPort,
                sandboxClusterPort,
                liveAgentPort,
            ];
            await docker(
                "exec",
                runnerCid,
                "python3",
                "-c",
                `
import socket, sys
gw = sys.argv[1]
ports = [int(p) for p in sys.argv[2:]]
for p in ports:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(0.8)
    try:
        s.connect((gw, p))
        s.close()
        raise SystemExit(f"沙盒居然经桥接网关 {gw}:{p} 连上了平台端口")
    except OSError:
        s.close()
print("ALL_BLOCKED")
`,
                bridgeGw,
                ...targetPorts.map(String),
            );
        } finally {
            await new Promise((done) => webProbe.close(done));
        }
        // Sandbox Manager 重启必须自动清孤儿并按 epoch+revision 恢复策略，后续沙盒执行照常可用。
        const beforeRestartCids = await sandboxContainers();
        assert.ok(
            beforeRestartCids.length >= 2,
            "同生共死沙盒应至少包含 runner 与 browser",
        );
        await compose("restart", "sandbox-manager");
        await until(async () => {
            const ready = await compose(
                "exec",
                "-T",
                "sandbox-manager",
                "test",
                "-f",
                "/tmp/skynet-ready",
            ).then(
                () => true,
                () => false,
            );
            return ready;
        }, "Sandbox Manager 重启就绪");
        assert.deepEqual(
            await sandboxContainers(),
            [],
            "Sandbox Manager 重启后必须清空旧孤儿沙盒",
        );
        const afterRestart = await runAgentSandboxShell(
            quotaPath.slice("/work/".length),
            quotaProject.id,
            quotaProjectName,
            "cat source.txt",
        );
        assert.equal(afterRestart.stdout.trim(), "source");
    }
    assert.ok(await workspaceContainers());
    const fullUsage = (await request("AgentStorageUsageReq")).body;
    assert.equal(fullUsage.ret, 1, JSON.stringify(fullUsage.error));
    assert.equal(fullUsage.limit_mib, 1);
    assert.ok(
        fullUsage.used_bytes >= 1048576 && fullUsage.used_bytes < 2 * 1048576,
    );
    assert.deepEqual(fullUsage.projects, [
        {
            project_id: quotaProject.id,
            name: quotaProjectName,
            used_bytes: fullUsage.used_bytes,
        },
    ]);
    const denied = (
        await request("AgentCloudProjectCreateReq", { name: "达到上限后新建" })
    ).body;
    assert.notEqual(denied.ret, 1);
    assert.match(denied.error.message, /达到个人云端存储上限/);
    assert.equal(
        (
            await request("AgentCloudProjectCreateReq", {
                name: quotaProjectName,
            })
        ).body.ret,
        1,
    );
    await docker(
        "exec",
        container("agent"),
        "sh",
        "-ec",
        `
        printf more > "$1/.tool-cache/new-file"
        chmod 000 "$1/build/nested"
    `,
        "probe",
        quotaPath,
    );
    assert.equal(
        (
            await request("AgentProjectDeleteReq", {
                project_id: quotaProject.id,
                session_count: 0,
            })
        ).body.ret,
        1,
    );
    await docker("exec", container("agent"), "test", "!", "-e", quotaPath);
    assert.equal(await workspaceContainers(), "");
    assert.equal((await request("AgentStorageUsageReq")).body.used_bytes, 0);
    assert.equal(
        (
            await request("AgentCloudProjectCreateReq", {
                name: quotaProjectName,
            })
        ).body.ret,
        1,
    );
    const recreated = (
        await request("AgentSnapshotReq")
    ).body.snapshot.projects.find(
        (item) => item.cloud_project === quotaProjectName && !item.removed,
    );
    assert.notEqual(recreated.id, quotaProject.id);
    assert.equal(
        (
            await request("AgentProjectDeleteReq", {
                project_id: recreated.id,
                session_count: 0,
            })
        ).body.ret,
        1,
    );
    assert.equal(
        (await request("AgentStoragePolicySetReq", { use_default: true })).body
            .ret,
        1,
    );
    assert.deepEqual(
        (await request("AgentStoragePolicyGetReq")).body.storage_limit,
        {
            limit_mib: 64,
            default_limit_mib: 64,
            overridden: false,
        },
    );
    console.log("云端存储验证通过：账号用量、管理员上限、新建拦截和同步删除");
    const preferred = initialSnapshot.models.at(-1).id;
    assert.equal(
        (await request("AgentPreferenceSetReq", { model_id: preferred })).body
            .ret,
        1,
    );
    const projectName = "恢复验收";
    const createProject = (name) =>
        request("AgentCloudProjectCreateReq", { name });
    const createdProjects = await Promise.all([
        createProject(projectName),
        createProject(projectName),
    ]);
    assert.ok(
        createdProjects.every((packet) => packet.body.name === projectName),
    );
    const createdProject = (
        await request("AgentSnapshotReq", {})
    ).body.snapshot.projects.find((item) => item.cloud_project === projectName);
    assert.match(createdProject.id, /^project\/[a-f0-9]{32}$/);
    const projectFile = [
        "/work",
        Buffer.from(loginId).toString("hex"),
        "projects-by-id",
        createdProject.id.slice("project/".length),
        "resume.txt",
    ].join("/");
    await docker(
        "exec",
        container("agent"),
        "sh",
        "-ec",
        'printf kept > "$1"',
        "probe",
        projectFile,
    );
    const agentDbExpr =
        'db.getSiblingDB(apps.findOne({_id:"agent"}).database.name)';
    const fixtureSource = `const agentDb = ${agentDbExpr}; const history = agentDb.history; const sessionsCol = agentDb.sessions;`;
    await mongo(`${fixtureSource}
        const user = ${JSON.stringify(loginId)};
        const other = ${JSON.stringify(reader.user_id)};
        const model_id = ${JSON.stringify(preferred)};
        function add(id, seq, kind, data, version = 1, owner = user) {
            const doc = {_id: owner+"/"+id+"/"+seq, user_id:owner, session_id:id, seq:NumberInt(seq),
                kind, payload:JSON.stringify(data)};
            if (version !== null) doc.schema_version = version;
            history.insertOne(doc);
            if (kind === "ask") {
                sessionsCol.updateOne(
                    {_id: owner+"/"+id},
                    {$set: {user_id:owner, session_id:id, schema_version:NumberInt(1),
                        title:data.title || data.text, updated_at:data.time || 1000,
                        cloud_project:data.cloud_project, project_id:data.project_id || null,
                        model_id:data.model_id}},
                    {upsert: true}
                );
            }
        }
        const ask = {run:"r", message:"m", user_message:"q", text:"恢复检查", model_id, time:1000, cloud_project:"恢复验收"};
        add("missing-project",1,"ask",{...ask,cloud_project:"待恢复项目"});
        const call = {type:"function_call", call_id:"tool", name:"exec_command", arguments:"{}"};
        const response = {run:"r", text:"", items:[{role:"user",content:ask.text}, call], calls:[call]};
        for (const id of ["unknown","gap","no-result","has-result","conflict","corrupt"]) {
            add(id, 1, "ask", ask);
        }
        for (let i = 1; i <= 72; i++) {
            add("pages", i, "ask", {...ask, run:"r"+i, message:"m"+i, user_message:"q"+i});
        }
        for (let i = 0; i < 2; i++) {
            add("sized", i*2+1, "ask", {...ask, run:"size"+i, user_message:"user"+i, message:"reply"+i});
            add("sized", i*2+2, "finish", {run:"size"+i, status:3, content:"x".repeat(140*1024)});
        }
        add("foreign", 1, "ask", ask, 1, other);
        add("unknown", 2, "future", {}, 20);
        add("gap", 3, "finish", {run:"r", status:3, content:"缺口后的正文"});
        for (const id of ["no-result","has-result","conflict","corrupt"]) add(id, 2, "response", response);
        const result = {run:"r", id:"tool", result:{ok:true,output:"已完成"},
            tool:{id:"tool", name:call.name, arguments:"{}", output:"已完成",status:"completed"}};
        add("has-result", 3, "result", result);
        add("conflict", 3, "result", result);
        add("conflict", 4, "result", {...result, result:{ok:false,error:"冲突"}});
        add("corrupt", 3, "result", {id:"tool", run:"r", result:{}});
    `);
    const originalHistory = () =>
        mongo(
            `${fixtureSource} print(EJSON.stringify(history.find().sort({_id:1}).toArray()))`,
        );
    const originalRows = await originalHistory();
    await restartStack();
    await until(agentReady, "整套服务重启后恢复已启用的 Agent");
    const restoredSnapshot = (await request("AgentSnapshotReq")).body.snapshot;
    assert.equal(restoredSnapshot.default_model_id, preferred);
    const restoredProvider = (await request("AgentModelProviderGetReq")).body
        .model_provider;
    assert.equal(restoredProvider.api_key_configured, true);
    assert.equal(restoredProvider.api_key, undefined);
    assert.deepEqual(restoredProvider.models, fixtureProvider.models);
    assert.equal(
        (await docker("exec", container("agent"), "cat", projectFile)).stdout,
        "kept",
    );
    const sessions = Object.fromEntries(
        restoredSnapshot.chat_sessions.map((item) => [item.session.id, item]),
    );
    assert.ok(!sessions.foreign);
    for (const [id, summary] of Object.entries(sessions)) {
        assert.deepEqual(summary.session.messages, []);
        const response = await request("AgentSessionHistoryReq", {
            session_id: id,
        });
        assert.equal(response.body.ret, 1);
        sessions[id] = response.body.chat_session;
    }
    assert.notEqual(
        (await request("AgentSessionHistoryReq", { session_id: "foreign" }))
            .body.ret,
        1,
    );
    assert.deepEqual(
        sessions.sized.session.messages.map((m) => m.id),
        ["user1", "reply1"],
    );
    assert.equal(sessions.sized.session.message_start, 2);
    const messageIds = [];
    let page = sessions.pages.session;
    for (;;) {
        messageIds.unshift(...page.messages.map((item) => item.id));
        assert.ok(page.messages.length <= 20);
        if (!page.message_start) break;
        const end = page.message_start;
        page = (
            await request("AgentSessionHistoryReq", {
                session_id: "pages",
                before: end,
            })
        ).body.chat_session.session;
        assert.equal(page.message_start + page.messages.length, end);
    }
    assert.deepEqual(
        messageIds,
        Array.from({ length: 72 }, (_, i) => [
            "q" + (i + 1),
            "m" + (i + 1),
        ]).flat(),
    );
    assert.equal(sessions["has-result"].session.title, "恢复检查");
    assert.ok(!sessions["has-result"].read_only);
    assert.equal(sessions["has-result"].cloud_project, projectName);
    assert.deepEqual(
        restoredSnapshot.projects
            .filter((item) => !item.removed)
            .map((item) => item.cloud_project),
        [projectName],
    );
    assert.equal(
        restoredSnapshot.chat_sessions.find(
            (item) => item.session.id === "has-result",
        ).cloud_project,
        projectName,
    );
    assert.ok(sessions.unknown.read_only && sessions.gap.read_only);
    assert.match(
        sessions.gap.session.messages.map((item) => item.content).join(""),
        /缺口后的正文/,
    );
    const tool = (id) =>
        sessions[id].session.messages.find(
            (message) => message.tool_calls.length,
        ).tool_calls[0];
    assert.equal(tool("no-result").status, "interrupted");
    assert.equal(tool("has-result").output, "已完成");
    for (const id of ["conflict", "corrupt"]) {
        assert.equal(tool(id).status, "interrupted");
        assert.ok(sessions[id].read_only);
    }
    for (const [id, session] of Object.entries(sessions)) {
        assert.deepEqual(
            (await request("AgentSessionHistoryReq", { session_id: id })).body
                .chat_session,
            session,
        );
    }
    assert.notEqual(
        (await request("AgentChatReq", { session_id: "unknown", text: "续聊" }))
            .body.ret,
        1,
    );
    assert.equal(await originalHistory(), originalRows);
    assert.equal(sessions["missing-project"].needs_workspace, true);
    assert.equal((await createProject("待恢复项目")).body.ret, 1);
    const repaired = (
        await request("AgentSnapshotReq")
    ).body.snapshot.chat_sessions.find(
        (chat) => chat.session.id === "missing-project",
    );
    assert.equal(repaired.needs_workspace, false);
    assert.equal(repaired.cloud_project, "待恢复项目");
    const restoredAgent = (await list()).find((app) => app.app_id === "agent");
    assert.equal(restoredAgent.approved.request_id, resubmission);
    assert.equal(restoredAgent.desired, true);
    const gatewayId = (await compose("ps", "-q", "gateway")).stdout.trim();
    const boot = () =>
        run(
            "docker",
            ["inspect", "-f", "{{.State.StartedAt}}", gatewayId],
            options,
        ).then((result) => result.stdout);
    const started = await boot();
    assert.equal((await request("EchoRepeatReq")).name, "RoutingError");
    await compose(
        "exec",
        "-T",
        "gateway",
        "sh",
        "-ec",
        "test ! -e ../../common/proto/echo.proto && test ! -d ../../common/proto/agent && test ! -d ../../common/proto/app_center && test ! -e /var/run/docker.sock",
    );
    await compose(
        "exec",
        "-T",
        "app-center",
        "sh",
        "-ec",
        "test ! -e deploy/agent/compose.yaml && test ! -d ../../common/proto/agent && test ! -e /manifests",
    );
    const agentEnv = JSON.parse(
        (
            await docker(
                "inspect",
                "-f",
                "{{json .Config.Env}}",
                container("agent"),
            )
        ).stdout,
    );
    assert.ok(agentEnv.includes("AGENT_STORAGE_LIMIT_MIB=64"));
    assert.ok(
        agentEnv.includes(`SANDBOX_MANAGER_ADDR=127.0.0.1:${sandboxPort}`),
    );
    assert.ok(
        agentEnv.some((entry) =>
            /^APP_SANDBOX_TOKEN=[0-9a-f]{64}$/.test(entry),
        ),
    );
    assert.ok(
        !agentEnv.some((entry) => entry.startsWith("AGENT_TOOL_TCP_PORTS=")),
    );
    assert.ok(
        !agentEnv.some((entry) => entry.startsWith("AGENT_BLOCKED_TCP_PORTS=")),
    );
    const agentVolLabels = JSON.parse(
        (
            await docker(
                "volume",
                "inspect",
                "-f",
                "{{json .Labels}}",
                `${project}_vol_agent`,
            )
        ).stdout,
    );
    assert.equal(agentVolLabels["io.skynet.project"], project);
    assert.equal(agentVolLabels["io.skynet.app"], "agent");
    // 在应用主容器内用旧仓库默认密码登录 MongoDB root 必须失败。
    await docker(
        "exec",
        container("agent"),
        "../server_template/bin/lua",
        "-e",
        `
        package.cpath = "../server_template/luaclib/?.so;" .. package.cpath
        package.path = "../server_template/src/lualib/?.lua;../server_template/3rd/skynet/lualib/?.lua;" .. package.path
        local json = require("cjson")
        local cfg = json.decode(assert(os.getenv("APP_DATABASE_CONFIG")))
        assert(cfg.host == "127.0.0.1" and cfg.port == ${mongoPort})
        `,
    );
    await mongo(`
        const legacy = new Mongo("mongodb://127.0.0.1:27017").getDB("admin");
        let denied = false;
        try {
            denied = legacy.auth("root", "df0ccd7295651ac94c1a9e01c1388abce77d7fe62257fa73404cd4dd340179ea").ok !== 1;
        } catch (err) {
            denied = err.code === 18;
        }
        if (!denied) throw Error("旧仓库默认 root 密码居然登录成功");
    `);
    const firstRequest = await submit("echo", "Echo");
    assert.match(firstRequest, /^[0-9a-f]{32}$/);
    const publicDirectory = await withAccount("docker-reader", (ask) =>
        ask("AppCenterListReq"),
    );
    assert.deepEqual(publicDirectory.services, []);
    assert.ok(!publicDirectory.catalog.some((node) => node.app_id === "echo"));
    const packagedCenter = await compose(
        "exec",
        "-T",
        "app-center",
        "cat",
        "VERSION",
    );
    const packagedAgent = await docker(
        "exec",
        container("agent"),
        "cat",
        "VERSION",
    );
    for (const [id, packaged] of [
        ["app-center", packagedCenter],
        ["agent", packagedAgent],
    ]) {
        const node = publicDirectory.catalog.find((node) => node.app_id === id);
        assert.equal(node.version, packaged.stdout.trim());
        assert.match(node.version, /^\d+\.\d+\.\d+\+[0-9a-f]{12}$/);
        assert.equal(node.client, null);
        assert.deepEqual(Object.keys(node).sort(), [
            "app_id",
            "client",
            "name",
            "online",
            "version",
        ]);
    }
    assert.ok(!publicDirectory.catalog.some(({ name }) => name === "Echo"));
    await withAccount("docker-reader", async (ask) => {
        assert.notEqual(
            (
                await ask("AppCenterReviewReq", {
                    app_id: "echo",
                    request_id: firstRequest,
                    approve: true,
                })
            ).ret,
            1,
        );
        assert.notEqual(
            (await ask("AppCenterRemoveReq", { app_id: "agent" })).ret,
            1,
        );
    });
    assert.equal(await submit("echo", "Echo"), firstRequest);
    const echoService = async () =>
        (await list()).find((app) => app.app_id === "echo");
    const pendingEcho = await echoService();
    assert.equal(pendingEcho.pending.request_id, firstRequest);
    assert.equal(pendingEcho.can_set_enabled, false);
    assert.equal((await request("EchoRepeatReq")).name, "RoutingError");
    assert.equal((await review("echo", firstRequest, false)).ret, 1);
    assert.equal((await echoService()).can_set_enabled, false);
    const missingBuild = docker("build", "-t", `${project}-echo:missing`, "-");
    missingBuild.child.stdin.end(
        `FROM ${project}-echo:test\nLABEL test.missing=1\n`,
    );
    await missingBuild;
    const missingRequest = await submit(
        "echo",
        "Echo",
        `${project}-echo:missing`,
    );
    await docker("image", "rm", "-f", `${project}-echo:missing`);
    const missingReview = await review("echo", missingRequest, true);
    assert.notEqual(missingReview.ret, 1);
    await mongo(`
        if (users.getUser("app_${missingRequest}"))
            throw Error("镜像已删时不应提前创建应用数据库账号");
    `);
    assert.equal((await review("echo", missingRequest, false)).ret, 1);
    const approvedRequest = await submit("echo", "Echo");
    assert.notEqual(approvedRequest, firstRequest);
    assert.notEqual(approvedRequest, missingRequest);
    await docker(
        "create",
        "--label",
        `io.skynet.test-project=${project}`,
        "--name",
        container("echo"),
        `${project}-echo:test`,
    );
    await mongo(`
        const res = apps.getDB().runCommand({collMod: "app_center", validator: {
            $or: [{_id: {$ne: "echo"}}, {database: {$exists: false}}]
        }});
        if (!res.ok) throw Error("未能设置审批写入校验器");
    `);
    const interrupted = await review("echo", approvedRequest, true);
    assert.notEqual(interrupted.ret, 1);
    assert.ok(interrupted.error.retryable);
    assert.equal((await echoService()).can_set_enabled, false);
    await mongo(`
        const doc = apps.findOne({_id: "echo"});
        if ("database" in doc || doc.approved ||
            doc.pending?.request_id !== "${approvedRequest}")
            throw Error("审批写回失败后应只保留待审申请且不写入正式记录");
    `);
    await compose("kill", "app-center");
    await mongo(`
        const doc = apps.findOne({_id: "echo"});
        const user = users.getUser("app_${approvedRequest}");
        if (doc.database || doc.approved || !user) throw Error("建库成功后写回失败的状态错误");
        const business = db.getSiblingDB(user.roles[0].db);
        if (business.getName() !== "app_${approvedRequest}" ||
            !business.getCollectionInfos({name: "_app_center", type: "collection"}).length)
            throw Error("审批写回前应已按 request_id 确定性建库");
        fixture.accounts.insertOne({_id: "echo", name: business.getName(), username: user.user, userId: user.userId});
        // 临时把测试空集合替换为同名视图，使重启后的建库命令失败。
        business.getCollection("_app_center").drop();
        business.createView("_app_center", "fixture_source", []);
        if (!apps.getDB().runCommand({collMod: "app_center", validator: {}}).ok) throw Error("恢复校验器失败");
    `);
    await compose("start", "app-center");
    await until(
        async () =>
            (await request("AppCenterListReq")).body.administrator === true,
        "恢复审批记录",
    );
    const failedCreate = await review("echo", approvedRequest, true);
    assert.notEqual(failedCreate.ret, 1);
    assert.ok(failedCreate.error.retryable);
    assert.equal(await appRunning("echo"), false);
    await mongo(`
        const doc = apps.findOne({_id: "echo"});
        if ("database" in doc || doc.approved || !doc.pending) throw Error("建库失败却写入了正式记录");
        const business = db.getSiblingDB(fixture.accounts.findOne({_id: "echo"}).name);
        business.getCollection("_app_center").drop();
        business.createCollection("_app_center");
    `);
    assert.equal((await review("echo", approvedRequest, true)).ret, 1);
    assert.equal((await echoService()).can_set_enabled, true);
    assert.notEqual((await review("echo", firstRequest, true)).ret, 1);
    await docker("rm", container("echo"));
    await until(() => enabled("echo"), "Echo 自动启动");
    // 零特权审计：Echo 同样无 /var/run/docker.sock 挂载。
    await docker(
        "exec",
        container("echo"),
        "sh",
        "-ec",
        "test ! -e /var/run/docker.sock",
    );
    const accounts = JSON.parse(
        await mongo(`
        const doc = apps.findOne({_id: "echo"});
        const echo = doc.database;
        const saved = fixture.accounts.findOne({_id: "echo"});
        const user = users.getUser(echo.username);
        if (doc.pending || !doc.approved ||
            echo.name !== saved.name || !user.userId.equals(saved.userId))
            throw Error("恢复后的分配与首次审批不符");
        fixture.accounts.updateOne({_id: "echo"}, {$set: {password: echo.password}});
        print(JSON.stringify([apps.findOne({_id: "agent"}).database, echo]));
    `),
    );
    const [agentDb, echoDb] = accounts;
    assert.notEqual(agentDb.name, echoDb.name);
    await probeDatabase("agent", echoDb.name, "insert");
    await probeDatabase("echo", agentDb.name, "insert");
    const directory = await request("AppCenterListReq");
    const ordinaryList = await withAccount("docker-reader", (ask) =>
        ask("AppCenterListReq"),
    );
    assert.equal(ordinaryList.administrator ?? false, false);
    assert.equal(directory.body.administrator, true);
    for (const frame of [
        directoryFrames.get(directory),
        Buffer.from(JSON.stringify(ordinaryList)),
    ])
        for (const account of accounts)
            for (const field of ["name", "username", "password"])
                assert.ok(
                    !frame.includes(account[field]),
                    "目录响应包含私有数据库信息",
                );
    for (const [messages, expected] of [
        ["message Item {} message Item {}", /already defined/],
        ["message Xptdms6 {} message X1hls4ac {}", /消息哈希冲突/],
        ["message WrongReq {} message WrongRes {}", /协议缺少应用前缀/],
        ["message EchoMissingReq {}", /协议缺少配对消息/],
    ]) {
        await assert.rejects(
            docker(
                "exec",
                container("echo"),
                "sh",
                "-ec",
                'dir=$(mktemp -d); printf "%s\\n" "$1" > "$dir/check.proto"; ../server_template/bin/lua ../server_template/deploy/check_protocol.lua echo check.proto "$dir"',
                "check",
                `syntax = "proto3"; package sample; ${messages}`,
            ),
            (error) => expected.test(error.stderr),
        );
    }
    const payload = { item: { echo_value: "独立协议" } };
    assert.deepEqual((await request("EchoRepeatReq", payload)).body, payload);
    const makeEchoBody = (targetBytes) => {
        let value = "x".repeat(targetBytes - 24);
        const body = () => ({ item: { echo_value: value } });
        const encoded = () =>
            Buffer.from(
                codec.encodePacket("EchoRepeatReq", 1, body()),
                "base64",
            );
        const difference = targetBytes - encoded().length;
        value =
            difference < 0
                ? value.slice(0, difference)
                : value + "x".repeat(difference);
        assert.equal(encoded().length, targetBytes);
        return { value, body: body() };
    };
    for (const size of [
        65_536,
        fragmentChunkBytes,
        fragmentChunkBytes + 1,
        512 * 1024,
        3_500_000,
        maxMessageBytes,
        maxMessageBytes + 1,
    ]) {
        const { value, body } = makeEchoBody(size);
        if (size > maxMessageBytes) {
            await assert.rejects(
                request("EchoRepeatReq", body),
                /packet exceeds message limit/,
            );
            // 1. 声明总长 > 4 MiB 的分片帧触发 1009 关闭
            const badFrag = await connect({
                Authorization: `Bearer ${adminToken}`,
            });
            badFrag.on("error", () => {});
            try {
                const closed = once(badFrag, "close");
                const frame = Buffer.alloc(9 + fragmentChunkBytes, 0x41);
                frame[0] = 5;
                frame.writeUInt32BE(maxMessageBytes + 1, 1);
                frame.writeUInt32BE(0, 5);
                badFrag.send(frame);
                const [code] = await Promise.race([
                    closed,
                    delay(5000).then(() => {
                        throw Error("网关未断开超过 4 MiB 整包上限的分片连接");
                    }),
                ]);
                assert.equal(code, 1009);
            } finally {
                badFrag.terminate();
            }
            // 2. 单帧超过 256 KiB 触发断开
            const probe = await connect({
                Authorization: `Bearer ${adminToken}`,
            });
            probe.on("error", () => {});
            try {
                const closed = once(probe, "close");
                probe.send(Buffer.alloc(maxFrameBytes + 1, 0x41));
                await Promise.race([
                    closed,
                    delay(5000).then(() => {
                        throw Error("网关未断开超过 256 KiB 的单帧连接");
                    }),
                ]);
            } finally {
                probe.terminate();
            }
        } else {
            const result = await request("EchoRepeatReq", body);
            assert.deepEqual(result.body, body);
            await until(
                () =>
                    messages.find(
                        (p) =>
                            p.name === "EchoRepeatedNtf" &&
                            p.body.item.echo_value === value,
                    ),
                `完整的大消息通知 (${size}B)`,
            );
            assert.equal(messages.filter((p) => p.id === result.id).length, 1);
        }
    }
    // 大包（3.5 MiB）与紧随其后的小包并发发送：Cluster 与 WS 均不得穿插或乱序。
    {
        const beforeOrder = messages.length;
        const { value: bigValue, body: bigBody } = makeEchoBody(3_500_000);
        const smallBody = { item: { echo_value: "order-after-big" } };
        const [bigRes, smallRes] = await Promise.all([
            request("EchoRepeatReq", bigBody),
            request("EchoRepeatReq", smallBody),
        ]);
        assert.deepEqual(bigRes.body, bigBody);
        assert.deepEqual(smallRes.body, smallBody);
        await until(() => {
            const tail = messages
                .slice(beforeOrder)
                .filter((p) => p.name === "EchoRepeatedNtf");
            return (
                tail.some((p) => p.body.item.echo_value === bigValue) &&
                tail.some((p) => p.body.item.echo_value === "order-after-big")
            );
        }, "大包与小包并发通知完整到达");
        const orderNtfs = messages
            .slice(beforeOrder)
            .filter((p) => p.name === "EchoRepeatedNtf");
        const bigIdx = orderNtfs.findIndex(
            (p) => p.body.item.echo_value === bigValue,
        );
        const smallIdx = orderNtfs.findIndex(
            (p) => p.body.item.echo_value === "order-after-big",
        );
        assert.ok(
            bigIdx >= 0 && smallIdx > bigIdx,
            `大包通知应先于紧随其后的小包通知到达 (big=${bigIdx}, small=${smallIdx})`,
        );
    }
    await compose("pause", "mongodb");
    try {
        const unconfirmed = request("AgentPreferenceSetReq", {
            model_id: preferred,
        });
        const failedLogin = await loginOnce(ownerName);
        assert.notEqual(failedLogin.ret, 1);
        assert.equal(failedLogin.error.retryable, true);
        const unavailable = request("AppCenterSetReq", {
            app_id: "echo",
            enabled: false,
        });
        assert.deepEqual(
            (await request("EchoRepeatReq", payload)).body,
            payload,
        );
        const settings = (await unconfirmed).body;
        assert.notEqual(settings.ret, 1);
        assert.equal(settings.error.retryable, true);
        const result = (await unavailable).body;
        assert.notEqual(result.ret, 1);
        assert.equal(result.error.retryable, true);
    } finally {
        await compose("unpause", "mongodb");
    }
    await until(
        () =>
            messages.some(
                (packet) =>
                    packet.name === "EchoRepeatedNtf" &&
                    packet.body.item.echo_value === "独立协议",
            ),
        "回程通知",
    );
    const retried = await request("AgentPreferenceSetReq", {
        model_id: preferred,
    });
    assert.equal(retried.body.ret, 1);
    assert.equal(retried.body.model_id, preferred);
    // 写入超时后数据库仍可能提交。重试同一个请求确认期望状态，再恢复运行。
    await set("echo", false);
    assert.equal(await enabled("echo"), false);
    await set("echo", true);
    const agentBoot = () =>
        docker(
            "inspect",
            "-f",
            "{{.State.StartedAt}}",
            container("agent"),
        ).then((r) => r.stdout);
    const initialAgentBoot = await agentBoot();
    const endpoint = async (app) => {
        const { stdout, stderr } = await docker("logs", container(app));
        return [
            ...(stdout + stderr).matchAll(/endpoint=127\.0\.0\.1:(\d+)/g),
        ].at(-1)?.[1];
    };
    const agentPort = await endpoint("agent");
    const echoPort = await endpoint("echo");
    assert.ok(
        Number(agentPort) > 0 && Number(echoPort) > 0 && agentPort !== echoPort,
    );
    await compose("restart", "app-center");
    await until(async () => {
        const answer = await request("AppCenterListReq");
        return (
            answer.body.administrator === true &&
            (await enabled("agent")) &&
            (await enabled("echo"))
        );
    }, "应用中心重启并接管现有节点");
    assert.equal(await agentBoot(), initialAgentBoot);
    assert.equal(await endpoint("agent"), agentPort);
    assert.deepEqual((await request("EchoRepeatReq", payload)).body, payload);
    await docker(
        "exec",
        container("agent"),
        "sh",
        "-ec",
        "test ! -e /usr/local/libexec/workspace-sandbox && mkdir -p /work/check && echo kept > /work/check/probe",
    );
    // 先在 Agent 内跑一次沙盒任务，再验证停用 Agent 立即通过 cleanup_app 销毁其全部沙盒。
    await runAgentSandboxShell(
        `${Buffer.from(loginId).toString("hex")}/projects-by-id/${createdProject.id.slice("project/".length)}`,
        createdProject.id,
        projectName,
        "cat resume.txt",
    );
    assert.ok(
        (await sandboxContainers()).length >= 2,
        "停用前应存在活跃沙盒组",
    );
    const first = messages.length;
    const stopping = request("AppCenterSetReq", {
        app_id: "agent",
        enabled: false,
    });
    await until(
        () =>
            messages
                .slice(first)
                .some(
                    (packet) =>
                        packet.name === "AppCenterChangedNtf" &&
                        packet.body.app_id === "agent" &&
                        !packet.body.enabled,
                ),
        "等待收尾",
    );
    assert.notEqual((await request("AgentSnapshotReq")).body.ret, 1);
    assert.equal((await stopping).body.ret, 1);
    assert.equal(
        (
            await docker(
                "inspect",
                "-f",
                "{{.State.ExitCode}}",
                container("agent"),
            )
        ).stdout.trim(),
        "0",
    );
    assert.equal((await request("AgentSnapshotReq")).name, "RoutingError");
    assert.equal(await appRunning("agent"), false);
    assert.deepEqual(
        await sandboxContainers(),
        [],
        "停用 Agent 后必须立即清空其全部沙盒",
    );
    await set("agent", true);
    assert.equal(await appRunning("agent"), true);
    assert.equal((await request("AgentSnapshotReq")).body.ret, 1);
    await docker(
        "exec",
        container("agent"),
        "grep",
        "-qx",
        "kept",
        "/work/check/probe",
    );
    const enabledBoot = await agentBoot();
    const previousPort = await endpoint("agent");
    await docker("kill", "-s", "SIGKILL", container("agent"));
    await until(
        async () => (await request("AgentSnapshotReq")).body.ret === 1,
        "意外退出恢复",
    );
    assert.notEqual(await agentBoot(), enabledBoot);
    assert.ok(Number(await endpoint("agent")) > 0);
    console.log(
        `Agent 故障恢复后重新注册 ${previousPort} → ${await endpoint("agent")}`,
    );
    assert.equal(await boot(), started);
    await set("agent", false);
    await restartStack();
    await until(
        async () => (await list()).length === 3 && (await enabled("echo")),
        "整套服务重启后恢复已登记应用",
    );
    assert.equal(await enabled("agent"), false);
    assert.equal(
        (await list()).find((app) => app.app_id === "agent").desired,
        false,
    );
    assert.equal((await request("AgentSnapshotReq")).name, "RoutingError");
    assert.equal(await appRunning("agent"), false);
    assert.deepEqual((await request("EchoRepeatReq", payload)).body, payload);
    await set("echo", false);
    await docker(
        "build",
        "-f",
        "server/server_template/Dockerfile",
        "--target",
        "echo-fixture",
        "--label",
        "test.release=2",
        "-t",
        `${project}-echo:test`,
        ".",
    );
    const oldImage = (
        await docker("inspect", "-f", "{{.Image}}", container("echo"))
    ).stdout.trim();
    // 重建同名镜像后，已批准的旧版本由应用专用标签保留。
    assert.equal(await approvedImage("echo"), oldImage);
    // 开发者自行保留旧版本，下面回滚时重新提交。
    await docker("tag", oldImage, `${project}-echo:previous`);
    const update = await submit("echo", "Echo 2");
    await set("echo", true);
    assert.equal(
        (
            await docker("inspect", "-f", "{{.Image}}", container("echo"))
        ).stdout.trim(),
        oldImage,
    );
    assert.deepEqual((await request("EchoRepeatReq", payload)).body, payload);
    assert.equal((await review("echo", update, false)).ret, 1);
    const nextUpdate = await submit("echo", "Echo 2");
    await set("echo", false);
    assert.equal((await review("echo", nextUpdate, true)).ret, 1);
    assert.notEqual(await approvedImage("echo"), oldImage);
    assert.equal(await appRunning("echo"), false);
    await set("echo", true);
    assert.notEqual(
        (
            await docker("inspect", "-f", "{{.Image}}", container("echo"))
        ).stdout.trim(),
        oldImage,
    );
    assert.deepEqual((await request("EchoRepeatReq", payload)).body, payload);
    await probeDatabase("echo", agentDb.name, "read");
    await docker("tag", oldImage, `${project}-echo:test`);
    const rollback = await submit("echo", "Echo");
    assert.deepEqual((await request("EchoRepeatReq", payload)).body, payload);
    assert.equal((await review("echo", rollback, true)).ret, 1);
    await until(async () => {
        const image = await docker(
            "inspect",
            "-f",
            "{{.Image}}",
            container("echo"),
        ).catch(() => null);
        return image?.stdout.trim() === oldImage && (await enabled("echo"));
    }, "批准后更新运行中的镜像");
    assert.equal(await approvedImage("echo"), oldImage);
    assert.deepEqual((await request("EchoRepeatReq", payload)).body, payload);
    await probeDatabase("echo", agentDb.name, "read");
    for (const id of ["mongodb", "app-center", "gateway", "agent", "echo"]) {
        const { stdout, stderr } = ["agent", "echo"].includes(id)
            ? await docker("logs", container(id))
            : await compose("logs", id);
        assert.ok(
            accounts.every(
                (account) => !(stdout + stderr).includes(account.password),
            ),
            "日志包含数据库密码",
        );
    }
    // 非 0 退出后停用与下架均不能卡死在 disable_failed。
    await docker("kill", "-s", "SIGKILL", container("echo"));
    await set("echo", false);
    await set("echo", true);
    await until(() => enabled("echo"), "非 0 退出停用后再启用 Echo");
    await docker("kill", "-s", "SIGKILL", container("echo"));
    assert.equal(
        (await request("AppCenterRemoveReq", { app_id: "echo" })).body.ret,
        1,
    );
    await compose("restart", "app-center");
    await until(async () => {
        if (!(await request("AppCenterListReq")).body.administrator)
            return false;
        const services = await list();
        return (
            services?.length === 2 &&
            services.some((app) => app.app_id === "agent" && !app.enabled)
        );
    }, "应用中心从数据库恢复停用状态和下架结果");
    assert.deepEqual(
        (await request("AppCenterListReq")).body.catalog
            .filter((node) => node.online)
            .map((node) => node.app_id),
        ["app-center"],
    );
    const remaining = await docker(
        "ps",
        "-a",
        "-q",
        "--filter",
        `name=^/${container("echo")}$`,
    );
    assert.equal(remaining.stdout.trim(), "");
    await mongo(`
        const doc = apps.findOne({_id: "echo"});
        const old = fixture.accounts.findOne({_id: "echo"});
        if (doc.database || doc.approved || doc.settings || users.getUser(old.username))
            throw Error("下架后账号、批准状态或运行参数未清理");
        const dbNames = db.adminCommand({ listDatabases: 1 }).databases.map((item) => item.name);
        if (dbNames.includes(old.name))
            throw Error("下架后未删除应用数据库");
        const auth = new Mongo("mongodb://127.0.0.1:27017").getDB("app_credentials");
        let denied;
        try {
            denied = auth.auth(old.username, old.password).code === 18;
        } catch (err) {
            if (err.code !== 18) throw err;
            denied = true;
        }
        if (!denied) throw Error("旧账号未返回预期认证失败");
    `);
    const relisted = await submit("echo", "Echo 新名称");
    const pendingRelist = await echoService();
    assert.equal(pendingRelist.name, "Echo 新名称");
    assert.equal(pendingRelist.pending.request_id, relisted);
    assert.ok(!pendingRelist.approved);
    assert.equal(pendingRelist.can_set_enabled, false);
    assert.ok(
        !(await request("AppCenterListReq")).body.catalog.some(
            ({ name }) => name === "Echo 新名称",
        ),
    );
    assert.equal((await request("EchoRepeatReq")).name, "RoutingError");
    assert.equal((await review("echo", relisted, true)).ret, 1);
    await until(() => enabled("echo"), "重新上架后的路由就绪");
    assert.notEqual(
        await mongo('print(apps.findOne({_id: "echo"}).database.name)'),
        echoDb.name,
    );
    await probeDatabase("echo", agentDb.name, "insert");
    assert.ok(
        (await request("AppCenterListReq")).body.catalog.some(
            ({ name }) => name === "Echo 新名称",
        ),
    );
    assert.deepEqual((await request("EchoRepeatReq", payload)).body, payload);
    await verifyClientPackages({
        project,
        docker,
        compose,
        mongo,
        submit,
        review,
        request,
        withAccount,
        until,
    });
    // 验证 deploy.json 白名单拦截、审批必填参数、secret 掩码、修改参数自动重启及下架彻底删卷删库删孤儿。
    const badDeployBuild = docker(
        "build",
        "-t",
        `${project}-echo:deploy-bad`,
        "-",
    );
    badDeployBuild.child.stdin.end(
        `FROM ${project}-echo:test\nRUN printf '%s\\n' '{"schemaVersion":1,"privileged":true}' >/opt/skynet/deploy.json\n`,
    );
    await badDeployBuild;
    await assert.rejects(
        submit("echo", "Echo Bad", `${project}-echo:deploy-bad`),
        /不支持的字段|privileged/,
    );
    const settingsDeploy = JSON.stringify({
        schemaVersion: 1,
        main: {
            memoryMiB: 256,
            egress: false,
            volume: { mountPath: "/data" },
        },
        settings: {
            API_SECRET: { title: "上游密钥", secret: true, required: true },
            ECHO_TAG: { title: "标签", default: "v1" },
        },
    });
    const goodDeployBuild = docker(
        "build",
        "-t",
        `${project}-echo:deploy-good`,
        "-",
    );
    goodDeployBuild.child.stdin.end(
        `FROM ${project}-echo:test\nRUN printf '%s\\n' '${settingsDeploy}' >/opt/skynet/deploy.json\n`,
    );
    await goodDeployBuild;
    assert.equal(
        (await request("AppCenterRemoveReq", { app_id: "echo" })).body.ret,
        1,
    );
    const deployReq = await submit(
        "echo",
        "Echo Deploy",
        `${project}-echo:deploy-good`,
    );
    const missingRequiredRes = await review("echo", deployReq, true);
    assert.notEqual(missingRequiredRes.ret, 1);
    assert.match(missingRequiredRes.error.message, /缺少必填参数: API_SECRET/);
    assert.equal(
        (
            await review("echo", deployReq, true, [
                { key: "API_SECRET", value: "s3cr3t-v1" },
            ])
        ).ret,
        1,
    );
    await until(() => enabled("echo"), "带 deploy.json 与必填参数的 Echo 就绪");
    const deployedEchoSvc = await echoService();
    assert.deepEqual(deployedEchoSvc.settings, [
        { key: "API_SECRET", value: "", configured: true },
        { key: "ECHO_TAG", value: "", configured: false },
    ]);
    const echoEnvBefore = JSON.parse(
        (
            await docker(
                "inspect",
                "-f",
                "{{json .Config.Env}}",
                container("echo"),
            )
        ).stdout,
    );
    assert.ok(echoEnvBefore.includes("API_SECRET=s3cr3t-v1"));
    assert.ok(echoEnvBefore.includes("ECHO_TAG=v1"));
    await docker(
        "exec",
        container("echo"),
        "sh",
        "-c",
        "echo persist-check >/data/marker.txt",
    );
    const echoCidBefore = (
        await docker("inspect", "-f", "{{.Id}}", container("echo"))
    ).stdout.trim();
    assert.equal(
        (
            await request("AppCenterSettingsSetReq", {
                app_id: "echo",
                settings: [{ key: "ECHO_TAG", value: "v2" }],
            })
        ).body.ret,
        1,
    );
    await until(async () => {
        const cid = await docker("inspect", "-f", "{{.Id}}", container("echo"))
            .then((r) => r.stdout.trim())
            .catch(() => "");
        return cid && cid !== echoCidBefore && (await enabled("echo"));
    }, "修改运行参数后重启 Echo");
    const echoEnvAfter = JSON.parse(
        (
            await docker(
                "inspect",
                "-f",
                "{{json .Config.Env}}",
                container("echo"),
            )
        ).stdout,
    );
    assert.ok(echoEnvAfter.includes("API_SECRET=s3cr3t-v1"));
    assert.ok(echoEnvAfter.includes("ECHO_TAG=v2"));
    assert.equal(
        (
            await docker("exec", container("echo"), "cat", "/data/marker.txt")
        ).stdout.trim(),
        "persist-check",
    );
    // 停用再启用保留卷与参数（含 secret）。
    await set("echo", false);
    await set("echo", true);
    await until(() => enabled("echo"), "停用再启用 Echo");
    assert.equal(
        (
            await docker("exec", container("echo"), "cat", "/data/marker.txt")
        ).stdout.trim(),
        "persist-check",
    );
    assert.equal(
        (await request("AppCenterRemoveReq", { app_id: "echo" })).body.ret,
        1,
    );
    await assert.rejects(
        docker("volume", "inspect", `${project}_vol_echo`),
        /no such volume/i,
    );
    // 下架 Agent 时即使存在挂载私有卷的孤儿沙盒容器，也经 --remove-orphans 一并清理并删除私有卷。
    orphanCid = (
        await docker(
            "run",
            "-d",
            "--label",
            `com.docker.compose.project=${container("agent")}`,
            "--label",
            "com.docker.compose.service=workspace",
            "--label",
            `io.skynet.test-project=${project}`,
            "-v",
            `${project}_vol_agent:/workspace`,
            `${project}-agent-workspace:local`,
        )
    ).stdout.trim();
    assert.ok(orphanCid);
    assert.equal(
        (await request("AppCenterRemoveReq", { app_id: "agent" })).body.ret,
        1,
    );
    await assert.rejects(docker("inspect", orphanCid), /no such/i);
    await assert.rejects(
        docker("volume", "inspect", `${project}_vol_agent`),
        /no such volume/i,
    );
    await mongo(`
        const agentDoc = apps.findOne({_id: "agent"});
        if (agentDoc.database || agentDoc.approved || agentDoc.settings)
            throw Error("下架 Agent 后未彻底清除记录");
        const dbNames = db.adminCommand({ listDatabases: 1 }).databases.map((item) => item.name);
        if (dbNames.includes("${agentDb.name}"))
            throw Error("下架 Agent 后未删除其专属数据库");
    `);
    console.log(
        "Docker 应用接入、零特权沙盒调度、防越权审计、deploy.json 与下架彻底清除均已通过",
    );
} catch (error) {
    console.error(
        (
            await compose(
                "logs",
                "--tail=35",
                "gateway",
                "app-center",
                "sandbox-manager",
            )
        ).stdout,
    );
    throw error;
} finally {
    socket?.terminate();
    if (orphanCid) await docker("rm", "-fv", orphanCid).catch(() => {});
    // 停止平台的自动恢复，再回收业务容器与沙盒，避免边回收边被应用中心重建。
    await compose("down", "--volumes", "--rmi", "local");
    for (const cid of await sandboxContainers().catch(() => [])) {
        await docker("rm", "-fv", cid).catch(() => {});
    }
    await docker("network", "rm", `${project}-sandbox-exec`).catch(() => {});
    for (const id of ["agent", "echo"]) {
        await docker(
            "compose",
            "-p",
            container(id),
            "down",
            "--volumes",
            "--remove-orphans",
        ).catch(() => {});
        await docker("rm", "-fv", container(id)).catch(() => {});
        await docker("image", "rm", `${project}-${id}:test`).catch(() => {});
        await docker("image", "rm", `${container(id)}:approved`).catch(
            () => {},
        );
        await docker("volume", "rm", `${project}_vol_${id}`).catch(() => {});
    }
    await docker("image", "rm", `${project}-echo:missing`).catch(() => {});
    await docker("image", "rm", `${project}-echo:previous`).catch(() => {});
    await docker("image", "rm", `${project}-echo:deploy-bad`).catch(() => {});
    await docker("image", "rm", `${project}-echo:deploy-good`).catch(() => {});
    await docker(
        "image",
        "rm",
        `${container("agent")}-sb-workspace-runner:approved`,
    ).catch(() => {});
    await docker(
        "image",
        "rm",
        `${container("agent")}-sb-workspace-browser:approved`,
    ).catch(() => {});
    await docker("image", "rm", `${project}-agent-workspace:local`).catch(
        () => {},
    );
    await docker("image", "rm", `${project}-agent-browser:local`).catch(
        () => {},
    );
}
