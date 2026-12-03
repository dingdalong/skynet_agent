import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import {
    agentDocument,
    browserTest,
    login,
    openAgent,
} from "./web-test-support.mjs";

const project = process.env.SKYNET_WEB_RECOVERY_PROJECT;
assert(/^skynet-test-live-\d+-\d+$/.test(project ?? ""), "禁止重启日常服务");
const run = promisify(execFile);
const docker = (args) =>
    run("docker", args, { timeout: 45_000 }).then(({ stdout }) =>
        stdout.trim(),
    );
const gateway = project + "-gateway-1",
    agent = project + "-app-agent";
async function checkLabel(container, key, expected) {
    const label = await docker([
        "inspect",
        "-f",
        `{{ index .Config.Labels "${key}" }}`,
        container,
    ]);
    assert.equal(label, expected, "目标容器不属于当前独立验收项目");
}
await checkLabel(gateway, "com.docker.compose.project", project);
await checkLabel(gateway, "com.docker.compose.service", "gateway");
await checkLabel(agent, "io.skynet.project", project);
await checkLabel(agent, "com.docker.compose.service", "agent");

const { SKYNET_TEST_USERNAME: username, SKYNET_TEST_PASSWORD: password } =
    process.env;
assert(username && password);
await browserTest(async ({ page, url }) => {
    await login(page, url, username, password);
    await openAgent(page);
    const session = await (
        await agentDocument(page)
    )
        .waitForFunction(
            () =>
                window.__webTestSnapshot?.state?.connection?.status ===
                    "online" &&
                Object.keys(window.__webTestSnapshot.state.sessions).find(
                    Boolean,
                ),
        )
        .then((handle) => handle.jsonValue());
    assert(session);
    await docker(["restart", "--timeout", "15", agent]);
    await page.getByRole("button", { name: "关闭Agent", exact: true }).click();
    await openAgent(page);
    await (
        await agentDocument(page)
    ).waitForFunction(
        (id) =>
            window.__webTestSnapshot?.state?.connection?.status === "online" &&
            window.__webTestSnapshot.state.sessions[id] &&
            !window.__webTestSnapshot.state.sessions[id].session.run_id,
        session,
        { timeout: 45_000 },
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
    console.log("Agent 独立重启后保持登录、恢复历史且不续跑任务");

    await docker(["restart", "--timeout", "15", gateway]);
    await page
        .getByRole("button", { name: "重试自动登录", exact: true })
        .or(page.getByRole("button", { name: "登录", exact: true }))
        .first()
        .waitFor({ timeout: 45_000 });
    await page.waitForFunction(
        () =>
            new Promise((resolve) => {
                const socket = new WebSocket(
                    "ws://" + location.host + "/agent",
                );
                socket.onopen = () => {
                    socket.close();
                    resolve(true);
                };
                socket.onerror = () => resolve(false);
            }),
        null,
        { timeout: 45_000, polling: 300 },
    );
    await page.reload();
    await page
        .getByRole("button", { name: "Agent", exact: true })
        .first()
        .waitFor({ timeout: 45_000 });
    console.log(
        "Gateway 独立重启后通过持久会话与 HttpOnly Cookie 自动免登录恢复",
    );
});
