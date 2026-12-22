import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import {
    TEST_TIMEOUTS,
    browserTest,
    login,
    openAgent,
    waitAppSnapshot,
    waitOrSurfaceError,
} from "./web-test-support.mjs";

const project = process.env.SKYNET_WEB_RECOVERY_PROJECT;
assert(/^skynet-test-live-\d+-\d+$/.test(project ?? ""), "禁止重启日常服务");
const coreNs = `${project}-core`;
const appsNs = `${project}-apps`;
const run = promisify(execFile);
const kctl = (args) => {
    const full = process.env.KUBE_CONTEXT
        ? ["--context", process.env.KUBE_CONTEXT, ...args]
        : args;
    return run("kubectl", full, { timeout: TEST_TIMEOUTS.rollout }).then(
        ({ stdout }) => stdout.trim(),
    );
};

const webUidBefore = await kctl([
    "-n",
    coreNs,
    "get",
    "pods",
    "-l",
    "skynet.io/component=web-client",
    "-o",
    "jsonpath={.items[0].metadata.uid}",
]);
assert(webUidBefore, "找不到运行中的 web-client Pod");

const { SKYNET_TEST_USERNAME: username, SKYNET_TEST_PASSWORD: password } =
    process.env;
assert(username && password);
await browserTest(async ({ page, url }) => {
    await login(page, url, username, password);
    await openAgent(page);
    const session = await waitOrSurfaceError(
        page,
        "agent",
        waitAppSnapshot(
            page,
            "Agent",
            (snapshot) =>
                snapshot?.state?.connection?.status === "online" &&
                Object.keys(snapshot.state.sessions ?? {}).find(Boolean),
            "等待 Agent 在线并恢复已有会话",
        ),
        "等待 Agent 在线并恢复已有会话",
    );
    assert(session);

    // 删除 Agent Pod 由 ReplicaSet 重建，验证保持登录、恢复历史且不续跑任务。
    const agentUidBefore = await kctl([
        "-n",
        appsNs,
        "get",
        "pods",
        "-l",
        "skynet.io/role=app,skynet.io/app=agent",
        "-o",
        "jsonpath={.items[0].metadata.uid}",
    ]);
    assert(agentUidBefore, "找不到运行中的 Agent Pod");
    await kctl([
        "-n",
        appsNs,
        "delete",
        "pod",
        "-l",
        "skynet.io/role=app,skynet.io/app=agent",
        "--wait=true",
    ]);
    const podReadyDeadline = Date.now() + TEST_TIMEOUTS.rollout;
    while (true) {
        const line = await kctl([
            "-n",
            appsNs,
            "get",
            "pods",
            "-l",
            "skynet.io/role=app,skynet.io/app=agent",
            "-o",
            'jsonpath={range .items[*]}{.metadata.uid}:{.status.conditions[?(@.type=="Ready")].status}{"\\n"}{end}',
        ]).catch(() => "");
        const ready = line.split("\n").some((entry) => {
            const [uid, status] = entry.split(":");
            return uid && uid !== agentUidBefore && status === "True";
        });
        if (ready) break;
        if (Date.now() >= podReadyDeadline) {
            throw new Error("ReplicaSet 重建 Agent Pod 未就绪");
        }
        // 轮询新 Agent Pod Ready 状态，截止时间受 TEST_TIMEOUTS.rollout 约束。
        await new Promise((resolve) => setTimeout(resolve, 1_000));
    }
    await page.getByRole("button", { name: "关闭Agent", exact: true }).click();
    await openAgent(page);
    await waitOrSurfaceError(
        page,
        "agent",
        waitAppSnapshot(
            page,
            "Agent",
            (snapshot) =>
                snapshot?.state?.connection?.status === "online" &&
                snapshot.state.sessions?.[session] &&
                !snapshot.state.sessions[session].session.run_id,
            "Agent Pod 重建后恢复会话历史",
            { timeout: TEST_TIMEOUTS.rollout },
        ),
        "Agent Pod 重建后恢复会话历史",
    );
    assert.equal(
        await page
            .evaluate(() => ({
                cookie: document.cookie,
                session: sessionStorage.getItem("skynet-host.resume"),
            }))
            .then((v) => v.cookie === "" && v.session === null),
        true,
    );
    console.log("Agent Pod 重建后保持登录、恢复历史且不续跑任务");

    // 删除 Gateway Pod 由 ReplicaSet 重建且不重启 web-client，验证 Nginx 动态 DNS 解析与单 WS 原地重连恢复。
    await kctl([
        "-n",
        coreNs,
        "delete",
        "pod",
        "-l",
        "skynet.io/component=gateway",
        "--wait=true",
    ]);
    await waitOrSurfaceError(
        page,
        "agent",
        waitAppSnapshot(
            page,
            "Agent",
            (snapshot) =>
                snapshot?.state?.connection?.status === "online" &&
                snapshot.state.sessions?.[session],
            "Gateway Pod 重建后单 WS 原地重连恢复",
            { timeout: TEST_TIMEOUTS.rollout },
        ),
        "Gateway Pod 重建后单 WS 原地重连恢复",
    );
    const webUidAfter = await kctl([
        "-n",
        coreNs,
        "get",
        "pods",
        "-l",
        "skynet.io/component=web-client",
        "-o",
        "jsonpath={.items[0].metadata.uid}",
    ]);
    assert.equal(
        webUidAfter,
        webUidBefore,
        "Gateway 重建期间不应重启 web-client",
    );
    await page.reload();
    await page
        .getByRole("button", { name: "Agent", exact: true })
        .first()
        .waitFor({ timeout: TEST_TIMEOUTS.rollout });
    console.log(
        "Gateway Pod 重建且不重启 web-client 后，宿主单 WS 原地重连与 HttpOnly Cookie 免登录恢复通过",
    );
});
