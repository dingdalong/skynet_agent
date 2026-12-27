import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { resolveEffectiveDeployConfig } from "./wizard-core.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../..");

function findRealBin(name) {
    const out = execFileSync("sh", ["-c", `command -v ${name}`], {
        encoding: "utf8",
    }).trim();
    assert.ok(out, `缺少测试必需命令: ${name}`);
    return out;
}

const REAL_KUBECTL = findRealBin("kubectl");

/**
 * 构造临时假 kubectl（kustomize 透传真实 kubectl kustomize；apply -f - 完整捕获渲染清单；
 * 其余集群读写返回可控模拟输出），用于在不触碰真实集群的前提下直接调用真实 server/start.sh 与 server/control.sh。
 */
function createFakeKubectlFixture(tmpDir) {
    const binDir = path.join(tmpDir, "bin");
    const logDir = path.join(tmpDir, "logs");
    fs.mkdirSync(binDir, { recursive: true });
    fs.mkdirSync(logDir, { recursive: true });

    const fakeKubectl = path.join(binDir, "kubectl");
    const script = `#!/bin/sh
set -eu
LOG_DIR=${JSON.stringify(logDir)}
REAL_KUBECTL=${JSON.stringify(REAL_KUBECTL)}

# 记录完整调用参数（含 --context / -n），用于核对 start.sh 与 control.sh 选中同一目标。
printf '%s\\n' "$*" >> "$LOG_DIR/calls.log"

# 透传真实 kubectl kustomize（离线渲染真实 K8s 清单，不访问任何集群）。
for arg in "$@"; do
    if [ "$arg" = "kustomize" ]; then
        exec "$REAL_KUBECTL" "$@"
    fi
done

# 跳过 --context <ctx> / -n <ns> 前缀解析子命令
ctx=""
ns=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --context) ctx=$2; shift 2 ;;
        -n) ns=$2; shift 2 ;;
        *) break ;;
    esac
done
cmd=\${1:-}
shift || true

case "$cmd" in
    get)
        case "\${1:-}" in
            nodes)
                echo "fake-node-1"
                exit 0
                ;;
            --raw)
                echo '{"kubeletconfig":{"podPidsLimit":2048}}'
                exit 0
                ;;
            svc)
                if [ "\${2:-}" = "kube-dns" ]; then
                    echo "10.43.0.10"
                    exit 0
                fi
                exit 0
                ;;
            secret)
                sec=\${2:-}
                if [ "\${FAKE_EXTERNAL_SECRETS:-0}" = "1" ] && { [ "$sec" = "skynet-mongo-config" ] || [ "$sec" = "skynet-gitea-admin" ]; }; then
                    case "$*" in
                        *jsonpath=*url*) printf '%s' "aHR0cHM6Ly9naXQuZXhhbXBsZS5jb206ODQ0Mw==" ;;
                        *jsonpath=*egress_cidrs*) printf '%s' "MTAuMC4wLjIwLzMy" ;;
                        *resourceVersion*) printf '100' ;;
                        *-o*name*) echo "secret/$sec" ;;
                        *) echo "secret/$sec" ;;
                    esac
                    exit 0
                fi
                case "$*" in
                    *resourceVersion*) printf '42' ; exit 0 ;;
                    *--ignore-not-found*) exit 0 ;;
                esac
                exit 1
                ;;
            pvc)
                exit 0
                ;;
            configmap)
                printf '77'
                exit 0
                ;;
            endpoints|service|pods,svc,deploy,sts|pods,svc,deploy,pvc)
                echo "STATUS_TARGET ctx=$ctx ns=$ns sub=\${1:-}"
                exit 0
                ;;
            statefulset/*|deployment/*)
                exit 1
                ;;
            *)
                exit 0
                ;;
        esac
        ;;
    create|patch|scale|rollout|delete|wait)
        exit 0
        ;;
    apply)
        idx_file="$LOG_DIR/apply_count"
        n=0
        [ -f "$idx_file" ] && n=$(cat "$idx_file")
        n=$((n + 1))
        printf '%s' "$n" > "$idx_file"
        cat > "$LOG_DIR/apply_\${n}.yaml"
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
`;
    fs.writeFileSync(fakeKubectl, script, { mode: 0o755 });
    return { binDir, logDir };
}

function splitYamlDocs(yamlText) {
    return yamlText
        .split(/^---$/m)
        .map((chunk) => chunk.trim())
        .filter(Boolean)
        .map((chunk) => {
            const kindMatch = /^kind:\s*(.+)$/m.exec(chunk);
            const metaBlock = /^metadata:\n((?:  .*\n?)*)/m.exec(chunk);
            const nameMatch = metaBlock ? /^  name:\s*(.+)$/m.exec(metaBlock[1]) : null;
            const nsMatch = metaBlock ? /^  namespace:\s*(.+)$/m.exec(metaBlock[1]) : null;
            return {
                kind: kindMatch ? kindMatch[1].trim() : "",
                name: nameMatch ? nameMatch[1].trim() : "",
                namespace: nsMatch ? nsMatch[1].trim() : "",
                raw: chunk,
            };
        });
}

function findMainRenderedManifest(logDir) {
    const count = Number(fs.readFileSync(path.join(logDir, "apply_count"), "utf8").trim());
    for (let i = 1; i <= count; i += 1) {
        const content = fs.readFileSync(path.join(logDir, `apply_${i}.yaml`), "utf8");
        if (content.includes("name: local-entry-nginx")) {
            return content;
        }
    }
    throw new Error("未找到 start.sh 渲染的主 K8s 清单");
}

function cleanEnv(extra = {}) {
    const base = {
        PATH: process.env.PATH,
        HOME: process.env.HOME,
        TMPDIR: process.env.TMPDIR || os.tmpdir(),
    };
    return { ...base, ...extra };
}

function runDeployEnvResolve(env) {
    const stdout = execFileSync("sh", ["server/deploy/deploy-env.sh", "--resolve"], {
        cwd: REPO_ROOT,
        env: cleanEnv(env),
        encoding: "utf8",
    });
    const values = {};
    const sources = {};
    for (const line of stdout.trim().split("\n")) {
        const [key, src, ...rest] = line.split("\t");
        values[key] = rest.join("\t");
        sources[key] = src;
    }
    return { values, sources };
}

test("server/deploy/deploy-env.sh 与 Node resolveEffectiveDeployConfig 在相同样例上逐字段一致，并禁用任意 shell 执行", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-deploy-env-parity-"));
    const pwnedMarker = path.join(tmpDir, "pwned");
    const envFile = path.join(tmpDir, "custom.env");
    try {
        const fileText = [
            "# 部署配置样例",
            "DEPLOY_MODE=external-local",
            "APP_PROJECT=demo_proj",
            "KUBE_CONTEXT=ctx-from-file",
            "GATEWAY_PORT=28787",
            "WEB_CLIENT_PORT=28788",
            "GITEA_REGISTRY_ENTRY_PORT=28790",
            "PUBLIC_ORIGIN=https://skynet-agent.example.com:18788",
            "REAL_IP_HEADER=CF-Connecting-IP",
            "LOCAL_ENTRY_CIDR=10.42.0.9/32",
            `SAFE_LITERAL=$(touch ${pwnedMarker})`,
            "",
        ].join("\n");
        fs.writeFileSync(envFile, fileText, "utf8");

        const envOverrides = {
            DEPLOY_ENV_FILE: envFile,
            WEB_CLIENT_PORT: "29788",
        };
        const shRes = runDeployEnvResolve(envOverrides);
        const jsRes = resolveEffectiveDeployConfig({
            env: envOverrides,
            filePath: envFile,
            fileText,
            fileExists: true,
        });

        assert.equal(fs.existsSync(pwnedMarker), false, "部署文件按纯数据解析，绝不得执行 $(...) 命令替换");
        for (const key of [
            "DEPLOY_MODE",
            "APP_PROJECT",
            "CORE_NAMESPACE",
            "APPS_NAMESPACE",
            "KUBE_CONTEXT",
            "GATEWAY_PORT",
            "WEB_CLIENT_PORT",
            "GITEA_REGISTRY_ENTRY_PORT",
            "LOCAL_ENTRY_CIDR",
            "PUBLIC_ORIGIN",
            "REAL_IP_HEADER",
            "SKIP_BUILD",
        ]) {
            assert.equal(shRes.values[key], jsRes.values[key], `字段值不一致: ${key}`);
            assert.equal(shRes.sources[key], jsRes.sources[key], `字段来源不一致: ${key}`);
        }
        assert.equal(shRes.sources.WEB_CLIENT_PORT, "env");
        assert.equal(shRes.sources.GATEWAY_PORT, "file");
        assert.equal(shRes.sources.GITEA_REGISTRY_ENTRY_PORT, "file");
        assert.equal(shRes.sources.SKIP_BUILD, "default");

        // IGNORE_DEPLOY_ENV=1 忽略已有部署文件，回退默认值与显式环境变量
        const ignored = runDeployEnvResolve({
            DEPLOY_ENV_FILE: envFile,
            IGNORE_DEPLOY_ENV: "1",
            APP_PROJECT: "fresh-inst",
        });
        assert.equal(ignored.values.APP_PROJECT, "fresh-inst");
        assert.equal(ignored.values.DEPLOY_MODE, "local");
        assert.equal(ignored.values.WEB_CLIENT_PORT, "18788");
        assert.equal(ignored.sources.DEPLOY_MODE, "default");
        assert.equal(ignored.sources.WEB_CLIENT_PORT, "default");
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("真实 server/start.sh 精确端口渲染：防 18788/28788 串台、支持三默认端口互换、保护外网域名且覆盖两套 Kustomize overlay", () => {
    const cases = [
        {
            name: "local 模式：Web=28788、Gateway=18788（旧 sed 会串台）、镜像入口=28790 且 PUBLIC_ORIGIN 含项目名和 18788",
            deployMode: "local",
            fileLines: [
                "DEPLOY_MODE=local",
                "APP_PROJECT=my-skynet-agent-2",
                "KUBE_CONTEXT=ctx-demo",
                "GATEWAY_PORT=18788",
                "WEB_CLIENT_PORT=28788",
                "GITEA_REGISTRY_ENTRY_PORT=28790",
                "PUBLIC_ORIGIN=https://skynet-agent.example.com:18788",
                "REAL_IP_HEADER=CF-Connecting-IP",
                "LOCAL_ENTRY_CIDR=10.42.0.9/32",
            ],
            expected: {
                project: "my-skynet-agent-2",
                coreNs: "my-skynet-agent-2-core",
                appsNs: "my-skynet-agent-2-apps",
                gatewayPort: "18788",
                webPort: "28788",
                giteaPort: "28790",
                publicOrigin: "https://skynet-agent.example.com:18788",
                realIpHeader: "CF-Connecting-IP",
                entryCidr: "10.42.0.9/32",
            },
        },
        {
            name: "local 模式：三个默认端口全循环互换（Web=18787、Gateway=18790、镜像入口=18788）",
            deployMode: "local",
            fileLines: [
                "DEPLOY_MODE=local",
                "GATEWAY_PORT=18790",
                "WEB_CLIENT_PORT=18787",
                "GITEA_REGISTRY_ENTRY_PORT=18788",
            ],
            expected: {
                project: "skynet-agent",
                coreNs: "skynet-agent-core",
                appsNs: "skynet-agent-apps",
                gatewayPort: "18790",
                webPort: "18787",
                giteaPort: "18788",
                publicOrigin: "",
                realIpHeader: "X-Forwarded-For",
                entryCidr: "10.42.0.1/32",
            },
        },
        {
            name: "external-local 模式：自定义镜像入口端口 28790 与外网入口精确渲染且无内置 StatefulSet",
            deployMode: "external-local",
            fileLines: [
                "DEPLOY_MODE=external-local",
                "APP_PROJECT=ext-alpha",
                "GATEWAY_PORT=28787",
                "WEB_CLIENT_PORT=28788",
                "GITEA_REGISTRY_ENTRY_PORT=28790",
                "PUBLIC_ORIGIN=https://ext.example.com",
                "REAL_IP_HEADER=X-Forwarded-For",
                "LOCAL_ENTRY_CIDR=10.42.0.5/32",
            ],
            expected: {
                project: "ext-alpha",
                coreNs: "ext-alpha-core",
                appsNs: "ext-alpha-apps",
                gatewayPort: "28787",
                webPort: "28788",
                giteaPort: "28790",
                publicOrigin: "https://ext.example.com",
                realIpHeader: "X-Forwarded-For",
                entryCidr: "10.42.0.5/32",
            },
        },
    ];

    for (const tc of cases) {
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-render-case-"));
        try {
            const { binDir, logDir } = createFakeKubectlFixture(tmpDir);
            const envFile = path.join(tmpDir, ".deploy.env");
            fs.writeFileSync(envFile, `${tc.fileLines.join("\n")}\n`, "utf8");

            execFileSync("sh", ["server/start.sh"], {
                cwd: REPO_ROOT,
                env: cleanEnv({
                    PATH: `${binDir}:${process.env.PATH}`,
                    DEPLOY_ENV_FILE: envFile,
                    SKYNET_DEPLOY_LOCK_DIR: path.join(tmpDir, "locks"),
                    SKIP_BUILD: "1",
                    FAKE_EXTERNAL_SECRETS: tc.deployMode === "external-local" ? "1" : "0",
                }),
                encoding: "utf8",
            });

            const manifest = findMainRenderedManifest(logDir);
            const docs = splitYamlDocs(manifest);
            const byKey = (kind, name) => {
                const found = docs.find((d) => d.kind === kind && d.name === name);
                assert.ok(found, `${tc.name}: 缺少清单对象 ${kind}/${name}`);
                return found;
            };

            const leCm = byKey("ConfigMap", "local-entry-nginx");
            assert.ok(leCm.raw.includes(`listen 127.0.0.1:${tc.expected.webPort};`), `${tc.name}: local-entry web 监听错误`);
            assert.ok(leCm.raw.includes(`listen 127.0.0.1:${tc.expected.gatewayPort};`), `${tc.name}: local-entry gateway 监听错误`);
            assert.ok(leCm.raw.includes(`listen 127.0.0.1:${tc.expected.giteaPort};`), `${tc.name}: local-entry gitea 监听错误`);
            assert.ok(
                leCm.raw.includes(`web-client.${tc.expected.coreNs}.svc.cluster.local:${tc.expected.webPort}`),
                `${tc.name}: local-entry web 上游错误`,
            );
            assert.ok(
                leCm.raw.includes(`gateway.${tc.expected.coreNs}.svc.cluster.local:18787`),
                `${tc.name}: local-entry gateway 集群内部上游端口必须固定 18787`,
            );
            assert.ok(
                leCm.raw.includes(`gitea.${tc.expected.coreNs}.svc.cluster.local:3000`),
                `${tc.name}: local-entry gitea 集群内部上游端口必须固定 3000`,
            );

            const leDeploy = byKey("Deployment", "local-entry");
            assert.match(leDeploy.raw, new RegExp(`- name: LOCAL_WEB_LISTEN\\n\\s+value: 127\\.0\\.0\\.1:${tc.expected.webPort}\\b`));
            assert.match(leDeploy.raw, new RegExp(`- name: LOCAL_GATEWAY_LISTEN\\n\\s+value: 127\\.0\\.0\\.1:${tc.expected.gatewayPort}\\b`));
            assert.match(leDeploy.raw, new RegExp(`- name: LOCAL_GITEA_REGISTRY_LISTEN\\n\\s+value: 127\\.0\\.0\\.1:${tc.expected.giteaPort}\\b`));

            const webSvc = byKey("Service", "web-client");
            assert.match(webSvc.raw, new RegExp(`port: ${tc.expected.webPort}\\b`));
            assert.match(webSvc.raw, new RegExp(`targetPort: ${tc.expected.webPort}\\b`));

            const webDeploy = byKey("Deployment", "web-client");
            assert.match(webDeploy.raw, new RegExp(`containerPort: ${tc.expected.webPort}\\b`));
            assert.match(webDeploy.raw, new RegExp(`- name: WEB_CLIENT_PORT\\n\\s+value: "${tc.expected.webPort}"`));
            assert.match(
                webDeploy.raw,
                new RegExp(`- name: GATEWAY_UPSTREAM\\n\\s+value: gateway\\.${tc.expected.coreNs}\\.svc\\.cluster\\.local:18787`),
            );
            assert.match(
                webDeploy.raw,
                new RegExp(`- name: PUBLIC_ORIGIN\\n\\s+value: "${tc.expected.publicOrigin.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}"`),
            );
            assert.match(webDeploy.raw, new RegExp(`- name: REAL_IP_HEADER\\n\\s+value: "${tc.expected.realIpHeader}"`));
            assert.match(webDeploy.raw, new RegExp(`- name: LOCAL_ENTRY_CIDR\\n\\s+value: ${tc.expected.entryCidr.replace(/[./]/g, "\\$&")}`));

            const webNp = byKey("NetworkPolicy", "web-client-ingress");
            assert.match(webNp.raw, new RegExp(`port: ${tc.expected.webPort}\\b`));
            assert.ok(webNp.raw.includes(`cidr: ${tc.expected.entryCidr}`));

            // Gateway 集群内部端口必须始终保持 18787 不变
            const gwSvc = byKey("Service", "gateway");
            assert.match(gwSvc.raw, /port: 18787\b/);
            assert.match(gwSvc.raw, /targetPort: 18787\b/);
            const gwDeploy = byKey("Deployment", "gateway");
            assert.match(gwDeploy.raw, /containerPort: 18787\b/);
            assert.match(gwDeploy.raw, /- name: GATEWAY_PORT\n\s+value: "18787"/);
            const gwNp = byKey("NetworkPolicy", "gateway-ingress");
            assert.match(gwNp.raw, /port: 18787\b/);

            const acDeploy = byKey("Deployment", "app-center");
            assert.match(
                acDeploy.raw,
                new RegExp(`- name: PLATFORM_WEB_TARGET\\n\\s+value: web-client\\.${tc.expected.coreNs}\\.svc\\.cluster\\.local:${tc.expected.webPort}`),
            );
            assert.match(acDeploy.raw, new RegExp(`- name: WEB_ENTRY_PORT\\n\\s+value: "${tc.expected.webPort}"`));
            assert.ok(
                acDeploy.raw.includes(`registry.skynet-registry.svc:15000/${tc.expected.project}-agent:local`),
                `${tc.name}: app-center agent 镜像引用未按规范项目名渲染`,
            );

            const hasBuiltinMongo = docs.some((d) => d.kind === "StatefulSet" && d.name === "mongodb");
            const hasBuiltinGitea = docs.some((d) => d.kind === "StatefulSet" && d.name === "gitea");
            if (tc.deployMode === "local") {
                assert.equal(hasBuiltinMongo, true);
                assert.equal(hasBuiltinGitea, true);
            } else {
                assert.equal(hasBuiltinMongo, false);
                assert.equal(hasBuiltinGitea, false);
            }

            // 核对 control.sh 与 start.sh 选中完全一致的目标（project / core_ns / apps_ns / kube_context）
            const ctrlOut = execFileSync("sh", ["server/control.sh", "status"], {
                cwd: REPO_ROOT,
                env: cleanEnv({
                    PATH: `${binDir}:${process.env.PATH}`,
                    DEPLOY_ENV_FILE: envFile,
                }),
                encoding: "utf8",
            });
            assert.ok(ctrlOut.includes(`Core Namespace: ${tc.expected.coreNs}`));
            assert.ok(ctrlOut.includes(`Apps Namespace: ${tc.expected.appsNs}`));
            if (tc.fileLines.some((l) => l.startsWith("KUBE_CONTEXT="))) {
                assert.ok(ctrlOut.includes("ctx=ctx-demo"));
            }
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    }
});

test("非法部署配置（重复键、显式空端口、前导零端口、端口冲突、非法行）在修改集群前即中止", () => {
    const badCases = [
        {
            name: "重复键",
            fileText: "DEPLOY_MODE=local\nGATEWAY_PORT=18787\nGATEWAY_PORT=18799\n",
            env: {},
            expectErr: /重复键：GATEWAY_PORT/,
        },
        {
            name: "缺少等号的脏行",
            fileText: "DEPLOY_MODE=local\nBROKEN_LINE\n",
            env: {},
            expectErr: /第 2 行格式无效/,
        },
        {
            name: "环境变量显式空端口",
            fileText: "DEPLOY_MODE=local\n",
            env: { WEB_CLIENT_PORT: "" },
            expectErr: /WEB_CLIENT_PORT.*环境变量/,
        },
        {
            name: "前导零端口",
            fileText: "DEPLOY_MODE=local\nGATEWAY_PORT=018787\n",
            env: {},
            expectErr: /GATEWAY_PORT.*部署文件/,
        },
        {
            name: "两端口冲突（文件与环境变量冲突）",
            fileText: "DEPLOY_MODE=local\nGATEWAY_PORT=28788\n",
            env: { WEB_CLIENT_PORT: "28788" },
            expectErr: /端口冲突.*GATEWAY_PORT.*WEB_CLIENT_PORT/,
        },
        {
            name: "external-local 下镜像入口端口与 Web 端口冲突",
            fileText: "DEPLOY_MODE=external-local\nWEB_CLIENT_PORT=28790\nGITEA_REGISTRY_ENTRY_PORT=28790\n",
            env: {},
            expectErr: /端口冲突.*WEB_CLIENT_PORT.*GITEA_REGISTRY_ENTRY_PORT/,
        },
    ];

    for (const tc of badCases) {
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-bad-cfg-"));
        try {
            const { binDir, logDir } = createFakeKubectlFixture(tmpDir);
            const envFile = path.join(tmpDir, ".deploy.env");
            fs.writeFileSync(envFile, tc.fileText, "utf8");

            for (const script of ["server/start.sh", "server/control.sh", "server/setup-ui.sh"]) {
                let err = null;
                try {
                    execFileSync("sh", [script], {
                        cwd: REPO_ROOT,
                        env: cleanEnv({
                            PATH: `${binDir}:${process.env.PATH}`,
                            DEPLOY_ENV_FILE: envFile,
                            SKIP_BUILD: "1",
                            ...tc.env,
                        }),
                        encoding: "utf8",
                        stdio: "pipe",
                    });
                } catch (e) {
                    err = e;
                }
                assert.ok(err, `${tc.name} (${script}) 必须失败退出`);
                assert.match(String(err.stderr || ""), tc.expectErr, `${tc.name} (${script}) 错误信息不匹配`);
            }
            // 任何非法配置绝不允许触达 kubectl apply
            assert.equal(fs.existsSync(path.join(logDir, "apply_count")), false, `${tc.name} 不得写入集群`);
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    }
});

test("本机项目互斥锁：拒绝同项目重复启动、允许不同项目并行、子进程校验令牌复用且拒绝伪造，setup-ui.sh 拒绝旧 SETUP_UI_PORT", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-deploy-lock-"));
    const lockDir = path.join(tmpDir, "locks");
    try {
        // 1. setup-ui.sh 明确拒绝已移除的 SETUP_UI_PORT
        let setupErr = null;
        try {
            execFileSync("sh", ["server/setup-ui.sh"], {
                cwd: REPO_ROOT,
                env: cleanEnv({ SETUP_UI_PORT: "19999" }),
                encoding: "utf8",
                stdio: "pipe",
            });
        } catch (e) {
            setupErr = e;
        }
        assert.ok(setupErr);
        assert.equal(setupErr.status, 2);
        assert.match(String(setupErr.stderr || ""), /SETUP_UI_PORT 已移除.*WEB_CLIENT_PORT/);

        // 2. 获取项目 A 锁
        const acqA = execFileSync(
            "sh",
            ["server/deploy/deploy-lock.sh", "--acquire", "proj-a", "setup-ui", "proj-a-core", "proj-a-apps", "ctx1", "28788"],
            {
                cwd: REPO_ROOT,
                env: cleanEnv({ SKYNET_DEPLOY_LOCK_DIR: lockDir, SKYNET_DEPLOY_LOCK_OWNER_PID: String(process.pid) }),
                encoding: "utf8",
            },
        );
        const lockPathA = /LOCK_PATH=(.+)/.exec(acqA)?.[1]?.trim();
        const lockTokenA = /LOCK_TOKEN=(.+)/.exec(acqA)?.[1]?.trim();
        assert.ok(lockPathA && lockTokenA);

        // owner.info 不得包含令牌明文，且记录了调用方 PID
        const ownerInfo = fs.readFileSync(path.join(lockPathA, "owner.info"), "utf8");
        assert.ok(!ownerInfo.includes(lockTokenA), "owner.info 不得暴露互斥锁令牌");
        assert.ok(ownerInfo.includes(`PID=${process.pid}`));

        // 3. 同项目再次加锁必须立即失败（不自动抢锁），报错给出核查方法
        let dupErr = null;
        try {
            execFileSync(
                "sh",
                ["server/deploy/deploy-lock.sh", "--acquire", "proj-a", "start.sh", "proj-a-core", "proj-a-apps", "ctx1", "28788"],
                {
                    cwd: REPO_ROOT,
                    env: cleanEnv({ SKYNET_DEPLOY_LOCK_DIR: lockDir }),
                    encoding: "utf8",
                    stdio: "pipe",
                },
            );
        } catch (e) {
            dupErr = e;
        }
        assert.ok(dupErr, "同项目重复加锁必须失败");
        assert.match(String(dupErr.stderr || ""), /正在运行.*不会自动抢锁/);
        assert.ok(!String(dupErr.stderr || "").includes(lockTokenA), "冲突报错不得泄露令牌");

        // 4. 不同项目（proj-b）可并行加锁释放
        const acqB = execFileSync(
            "sh",
            ["server/deploy/deploy-lock.sh", "--acquire", "proj-b", "setup-ui", "proj-b-core", "proj-b-apps", "ctx1", "29788"],
            {
                cwd: REPO_ROOT,
                env: cleanEnv({ SKYNET_DEPLOY_LOCK_DIR: lockDir }),
                encoding: "utf8",
            },
        );
        const lockPathB = /LOCK_PATH=(.+)/.exec(acqB)?.[1]?.trim();
        const lockTokenB = /LOCK_TOKEN=(.+)/.exec(acqB)?.[1]?.trim();
        assert.ok(lockPathB && lockTokenB);
        execFileSync("sh", ["server/deploy/deploy-lock.sh", "--release", lockPathB, lockTokenB], {
            cwd: REPO_ROOT,
            env: cleanEnv({ SKYNET_DEPLOY_LOCK_DIR: lockDir }),
        });
        assert.equal(fs.existsSync(lockPathB), false);

        // 5. 伪造令牌或跨项目令牌调用 start.sh 均被拒绝且不触达集群
        const { binDir, logDir } = createFakeKubectlFixture(tmpDir);
        const envFile = path.join(tmpDir, "proj-a.env");
        fs.writeFileSync(envFile, "DEPLOY_MODE=local\nAPP_PROJECT=proj-a\nWEB_CLIENT_PORT=28788\nGATEWAY_PORT=28787\nGITEA_REGISTRY_ENTRY_PORT=28790\n", "utf8");
        let forgedErr = null;
        try {
            execFileSync("sh", ["server/start.sh"], {
                cwd: REPO_ROOT,
                env: cleanEnv({
                    PATH: `${binDir}:${process.env.PATH}`,
                    DEPLOY_ENV_FILE: envFile,
                    SKYNET_DEPLOY_LOCK_DIR: lockDir,
                    SKYNET_DEPLOY_LOCK_TOKEN: "forged-token-000",
                    SKIP_BUILD: "1",
                }),
                encoding: "utf8",
                stdio: "pipe",
            });
        } catch (e) {
            forgedErr = e;
        }
        assert.ok(forgedErr, "伪造锁令牌必须被拒绝");
        assert.match(String(forgedErr.stderr || ""), /令牌不匹配/);
        assert.equal(fs.existsSync(path.join(logDir, "apply_count")), false);

        // 6. 合法子进程传入匹配令牌可正常执行 start.sh，且子进程退出后父锁依然保持
        execFileSync("sh", ["server/start.sh"], {
            cwd: REPO_ROOT,
            env: cleanEnv({
                PATH: `${binDir}:${process.env.PATH}`,
                DEPLOY_ENV_FILE: envFile,
                SKYNET_DEPLOY_LOCK_DIR: lockDir,
                SKYNET_DEPLOY_LOCK_TOKEN: lockTokenA,
                SKIP_BUILD: "1",
            }),
            encoding: "utf8",
        });
        assert.equal(fs.existsSync(lockPathA), true, "子进程复用父锁退出时不得释放父锁");

        // 7. 父进程主动释放锁
        execFileSync("sh", ["server/deploy/deploy-lock.sh", "--release", lockPathA, lockTokenA], {
            cwd: REPO_ROOT,
            env: cleanEnv({ SKYNET_DEPLOY_LOCK_DIR: lockDir }),
        });
        assert.equal(fs.existsSync(lockPathA), false);
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("真实 server/start.sh 双阶段父子管道协调：先准备清单再写入、先交接端口再应用 local-entry，管道断连/中止/超时均安全停机", async () => {
    const runStartWithHandshake = async ({ onSignal, timeoutSec = "15" }) => {
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-handshake-"));
        try {
            const { binDir, logDir } = createFakeKubectlFixture(tmpDir);
            const envFile = path.join(tmpDir, ".deploy.env");
            fs.writeFileSync(
                envFile,
                "DEPLOY_MODE=local\nAPP_PROJECT=hs-demo\nGATEWAY_PORT=28787\nWEB_CLIENT_PORT=28788\nGITEA_REGISTRY_ENTRY_PORT=28790\n",
                "utf8",
            );
            const signals = [];
            const stderrChunks = [];
            const child = spawn("sh", ["server/start.sh"], {
                cwd: REPO_ROOT,
                env: cleanEnv({
                    PATH: `${binDir}:${process.env.PATH}`,
                    DEPLOY_ENV_FILE: envFile,
                    SKYNET_DEPLOY_LOCK_DIR: path.join(tmpDir, "locks"),
                    SKYNET_WIZARD_HANDSHAKE: "1",
                    SKYNET_WIZARD_HANDSHAKE_TIMEOUT_SEC: timeoutSec,
                    SKIP_BUILD: "1",
                }),
                stdio: ["ignore", "pipe", "pipe", "pipe", "pipe"],
            });
            child.stderr.on("data", (d) => stderrChunks.push(d.toString("utf8")));
            let sbuf = "";
            child.stdio[3].on("data", (d) => {
                sbuf += d.toString("utf8");
                const lines = sbuf.split("\n");
                sbuf = lines.pop() ?? "";
                for (const raw of lines) {
                    const sig = raw.trim();
                    if (!sig) continue;
                    const applyCountNow = fs.existsSync(path.join(logDir, "apply_count"))
                        ? Number(fs.readFileSync(path.join(logDir, "apply_count"), "utf8").trim())
                        : 0;
                    let appliedText = "";
                    for (let i = 1; i <= applyCountNow; i += 1) {
                        appliedText += fs.readFileSync(path.join(logDir, `apply_${i}.yaml`), "utf8");
                    }
                    signals.push({ sig, applyCountNow, hasLocalEntry: appliedText.includes("name: local-entry") });
                    onSignal(sig, child, { applyCountNow, appliedText });
                }
            });
            const code = await new Promise((resolve) => child.on("close", resolve));
            const finalApplyCount = fs.existsSync(path.join(logDir, "apply_count"))
                ? Number(fs.readFileSync(path.join(logDir, "apply_count"), "utf8").trim())
                : 0;
            let finalAppliedText = "";
            for (let i = 1; i <= finalApplyCount; i += 1) {
                finalAppliedText += fs.readFileSync(path.join(logDir, `apply_${i}.yaml`), "utf8");
            }
            return {
                code,
                signals,
                finalApplyCount,
                finalHasLocalEntry: finalAppliedText.includes("name: local-entry"),
                stderr: stderrChunks.join(""),
            };
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    };

    // 1. 完整两阶段协调成功：READY_FOR_WRITE 前零写入；READY_FOR_HANDOFF 前不含 local-entry；PROCEED_HANDOFF 后才应用 local-entry
    const okRes = await runStartWithHandshake({
        onSignal: (sig, child) => {
            if (sig === "READY_FOR_WRITE") child.stdio[4].write("PROCEED_WRITE\n");
            if (sig === "READY_FOR_HANDOFF") child.stdio[4].write("PROCEED_HANDOFF\n");
        },
    });
    assert.equal(okRes.code, 0, okRes.stderr);
    assert.deepEqual(
        okRes.signals.map((s) => s.sig),
        ["READY_FOR_WRITE", "READY_FOR_HANDOFF"],
    );
    assert.equal(okRes.signals[0].applyCountNow, 0, "READY_FOR_WRITE 信号到达前不得有任何集群 apply 写入");
    assert.equal(okRes.signals[1].hasLocalEntry, false, "READY_FOR_HANDOFF 信号到达前绝不得提前应用 local-entry");
    assert.equal(okRes.finalHasLocalEntry, true, "收到 PROCEED_HANDOFF 后应应用 local-entry");

    // 2. 父进程在 READY_FOR_WRITE 时断开管道（EOF）→ 非零中止，零集群写入
    const eofRes = await runStartWithHandshake({
        onSignal: (sig, child) => {
            if (sig === "READY_FOR_WRITE") child.stdio[4].end();
        },
    });
    assert.notEqual(eofRes.code, 0);
    assert.equal(eofRes.finalApplyCount, 0, "管道断开后绝不得执行集群写入");
    assert.match(eofRes.stderr, /父进程已断开/);

    // 3. 父进程在 READY_FOR_HANDOFF 时发 ABORT → 非零中止，绝不应用 local-entry
    const abortRes = await runStartWithHandshake({
        onSignal: (sig, child) => {
            if (sig === "READY_FOR_WRITE") child.stdio[4].write("PROCEED_WRITE\n");
            if (sig === "READY_FOR_HANDOFF") child.stdio[4].write("ABORT\n");
        },
    });
    assert.notEqual(abortRes.code, 0);
    assert.equal(abortRes.finalHasLocalEntry, false, "交接被中止后绝不得应用 local-entry");
    assert.match(abortRes.stderr, /中止或信号无效/);

    // 4. 父进程不回复 → 超时非零中止
    const timeoutRes = await runStartWithHandshake({
        timeoutSec: "1",
        onSignal: () => {},
    });
    assert.notEqual(timeoutRes.code, 0);
    assert.equal(timeoutRes.finalApplyCount, 0);
    assert.match(timeoutRes.stderr, /超时/);

    // 5. POSIX sh 回归：run_clean_fds_offline 绝不把 BUILD_NETWORK=none 泄漏给后续 client/Dockerfile 构建
    const startSrc = fs.readFileSync(path.join(REPO_ROOT, "server/start.sh"), "utf8");
    assert.equal(
        /BUILD_NETWORK=none[ \t]+run_clean_fds\b/.test(startSrc),
        false,
        "禁止在 POSIX sh 函数调用前直接写 BUILD_NETWORK=none（会污染后续命令环境）",
    );
    const leakCheck = execFileSync(
        "sh",
        [
            "-ec",
            'run_clean_fds() { "$@"; }; run_clean_fds_offline() { ( export BUILD_NETWORK=none; run_clean_fds "$@" ); }; run_clean_fds_offline sh -c \'printf "inner=%s " "$BUILD_NETWORK"\'; printf "outer=%s" "${BUILD_NETWORK:-unset}"',
        ],
        { encoding: "utf8" },
    );
    assert.equal(leakCheck, "inner=none outer=unset");
});
