import { execFileSync, spawn } from "node:child_process";
import { cp, mkdir, rm } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = fileURLToPath(new URL("../", import.meta.url));
const repository = path.dirname(root.replace(/\/$/, ""));
const host = `${root}apps/host`;
const native = `${root}native`;
const command = process.argv[2] ?? "build";
const configuration = command === "test" ? "Debug" : "Release";
const testApp = command === "test-app";
const productName = testApp ? "skynet agent test" : "Skynet Agent";
const derivedData = testApp
    ? "DerivedData/TestClient"
    : "DerivedData/Workspace";
const products = testApp
    ? `${root}test-artifacts/macos`
    : `${host}/${derivedData}/Build/Products/${configuration}`;
const environment = {
    ...process.env,
    DEVELOPER_DIR:
        process.env.DEVELOPER_DIR ??
        "/Applications/Xcode.app/Contents/Developer",
    MACOSX_DEPLOYMENT_TARGET: "14.0",
};

function detectAppleTeam() {
    if (process.env.SKYNET_APPLE_TEAM) {
        return process.env.SKYNET_APPLE_TEAM === "none"
            ? null
            : process.env.SKYNET_APPLE_TEAM;
    }
    try {
        const identities = execFileSync(
            "security",
            ["find-identity", "-v", "-p", "codesigning"],
            { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] },
        );
        const matches = [
            ...identities.matchAll(
                /^\s*\d+\)\s+[0-9A-F]{40}\s+"(Apple Development:[^"]+)"$/gm,
            ),
        ];
        if (matches.length !== 1) return null;
        const pem = execFileSync(
            "security",
            ["find-certificate", "-c", matches[0][1], "-p"],
            { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] },
        );
        const subject = execFileSync(
            "openssl",
            ["x509", "-noout", "-subject"],
            {
                input: pem,
                encoding: "utf8",
                stdio: ["pipe", "pipe", "ignore"],
            },
        );
        return subject.match(/\bOU=([A-Z0-9]{10})\b/)?.[1] ?? null;
    } catch {
        return null;
    }
}

async function run(executable, args, cwd = root, env = environment) {
    await new Promise((resolve, reject) => {
        const child = spawn(executable, args, { cwd, env, stdio: "inherit" });
        child.once("error", reject);
        child.once("exit", (code) =>
            code === 0
                ? resolve()
                : reject(new Error(`${executable} exited ${code}`)),
        );
    });
}

if (command !== "install") {
    const cBuild = `${native}/.build/c-core`;
    const cSource = `${repository}/common/native/agent_runtime`;
    await run("make", [
        "-C",
        cSource,
        `BUILD_DIR=${path.relative(cSource, cBuild)}`,
        "CFLAGS=-O2 -g -DNDEBUG -mmacosx-version-min=14.0",
        "all",
        ...(command === "test" ? ["test"] : []),
    ]);
    const swiftArgs = ["--package-path", native, "-Xlinker", `-L${cBuild}`];
    if (command === "test") {
        await run("node", [`${root}tooling/test-native.mjs`, ...swiftArgs]);
    } else {
        const team = detectAppleTeam();
        await run("node", [`${root}tooling/host-version.mjs`]);
        await run("swift", [
            "build",
            "-c",
            configuration.toLowerCase(),
            ...swiftArgs,
        ]);
        const signingArgs = team
            ? [
                  "CODE_SIGN_STYLE=Automatic",
                  `DEVELOPMENT_TEAM=${team}`,
                  "CODE_SIGN_IDENTITY=Apple Development",
                  "CODE_SIGN_ENTITLEMENTS=SkynetHost-macOS/SkynetHost.entitlements",
                  "-allowProvisioningUpdates",
              ]
            : ["CODE_SIGNING_ALLOWED=NO"];
        if (team) {
            console.log(`macOS 使用 Apple Development 签名 (Team ${team})`);
        } else {
            console.warn(
                "未检测到 Apple Development 签名团队，使用 ad-hoc 签名（Data Protection Keychain 不可用）",
            );
        }
        await run(
            "xcodebuild",
            [
                "-project",
                "macos/SkynetHost.xcodeproj",
                "-scheme",
                "SkynetHost-macOS",
                "-configuration",
                configuration,
                "-derivedDataPath",
                derivedData,
                ...(testApp
                    ? [
                          `PRODUCT_NAME=${productName}`,
                          "PRODUCT_BUNDLE_IDENTIFIER=app.skynet.agent.test",
                          `CONFIGURATION_BUILD_DIR=${products}`,
                      ]
                    : []),
                `ARCHS=${process.arch === "arm64" ? "arm64" : "x86_64"}`,
                "ONLY_ACTIVE_ARCH=YES",
                ...signingArgs,
                "build",
            ],
            host,
        );
        const app = `${products}/${productName}.app`;
        if (!team) {
            // Local fallback when no Apple Development certificate is available.
            await run("codesign", [
                "--force",
                "--sign",
                "-",
                `${app}/Contents/Helpers/SkynetAppRuntime`,
            ]);
            await run("codesign", [
                "--force",
                "--sign",
                "-",
                `${app}/Contents/Helpers/process_launcher`,
            ]);
            await run("codesign", [
                "--force",
                "--sign",
                "-",
                `${app}/Contents/Helpers/agent_worker`,
            ]);
            await run("codesign", ["--force", "--deep", "--sign", "-", app]);
        }
        await run("codesign", ["--verify", "--deep", "--strict", app]);
        if (testApp) console.log(app);
        else if (command === "dev") await run("open", ["-n", app]);
        else {
            await mkdir(`${root}dist/macos`, { recursive: true });
            const destination = `${root}dist/macos/Skynet Agent.app`;
            await rm(destination, { recursive: true, force: true });
            await cp(app, destination, {
                recursive: true,
                verbatimSymlinks: true,
            });
        }
    }
}
