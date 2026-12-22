import { spawn } from "node:child_process";
import { build } from "esbuild";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { fixtureGateway } from "./fixture-gateway.mjs";

const clientRoot = fileURLToPath(new URL("../", import.meta.url));
const gateway = await fixtureGateway();
const altGateway = await fixtureGateway();
const temporary = await mkdtemp(`${tmpdir()}/skynet-agent-fixture-`);
const agentRuntime = `${temporary}/runtime.js`;
await build({
    stdin: {
        contents: `
            import {initialAgentState, startAgent, reduceAgent} from ${JSON.stringify(`${clientRoot}packages/agent-client/src/index.ts`)};
            export default {
                initialState: initialAgentState, start: startAgent,
                reduce: reduceAgent
            };
        `,
        resolveDir: clientRoot,
    },
    bundle: true,
    platform: "neutral",
    format: "iife",
    globalName: "SkynetRuntime",
    outfile: agentRuntime,
    target: "es2020",
    inject: [`${clientRoot}packages/app-runtime/src/text-codec.ts`],
    footer: { js: "globalThis.SkynetApp = SkynetRuntime.default;" },
});
const simulator = process.argv[2] === "--xcodebuild";
const child = spawn(
    simulator ? "xcodebuild" : "swift",
    simulator ? process.argv.slice(3) : ["test", ...process.argv.slice(2)],
    {
        env: {
            ...process.env,
            SKYNET_TEST_SOCKET: `ws://127.0.0.1:${gateway.port}`,
            TEST_RUNNER_SKYNET_TEST_SOCKET: `ws://127.0.0.1:${gateway.port}`,
            SKYNET_TEST_GATEWAY: `http://127.0.0.1:${gateway.port}`,
            SKYNET_TEST_GATEWAY_ALT: `http://127.0.0.1:${altGateway.port}`,
            TEST_RUNNER_SKYNET_TEST_GATEWAY: `http://127.0.0.1:${gateway.port}`,
            SKYNET_TEST_AGENT_RUNTIME: agentRuntime,
            ...(process.env.SKYNET_TEST_TIMEOUT_SCALE !== undefined &&
            process.env.SKYNET_TEST_TIMEOUT_SCALE !== ""
                ? {
                      TEST_RUNNER_SKYNET_TEST_TIMEOUT_SCALE:
                          process.env.SKYNET_TEST_TIMEOUT_SCALE,
                  }
                : {}),
        },
        stdio: "inherit",
    },
);
const code = await new Promise((resolve, reject) => {
    child.once("exit", resolve);
    child.once("error", reject);
});
await gateway.close();
await altGateway.close();
await rm(temporary, { recursive: true, force: true });
process.exit(code ?? 1);
