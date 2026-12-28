import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { parseDeployEnvResolveOutput, parseDeployTargetInspectOutput } from "./wizard-core.mjs";
import { createK8sAdapter, releaseHostDeployLock, terminateChildProcess } from "./server.mjs";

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
 * 构造可编程状态文件的假 kubectl（kustomize 透传真实 kubectl kustomize；
 * 其余集群读写读取 state.json 并精确模拟 NotFound / Forbidden / AlreadyExists / UID / RV / 策略 / 入口）。
 */
function createStatefulKubectlFixture(tmpDir, initialState = {}) {
    const binDir = path.join(tmpDir, "bin");
    const logDir = path.join(tmpDir, "logs");
    const statePath = path.join(tmpDir, "cluster-state.json");
    fs.mkdirSync(binDir, { recursive: true });
    fs.mkdirSync(logDir, { recursive: true });

    const defaultState = {
        currentContext: "ctx-default",
        contexts: {
            "ctx-default": {
                cluster: "cluster-default",
                server: "https://127.0.0.1:6443",
                clusterUid: "uid-cluster-default",
            },
            "ctx-demo": {
                cluster: "cluster-demo",
                server: "https://127.0.0.1:7443",
                clusterUid: "uid-cluster-demo",
            },
            "ctx-b": {
                cluster: "cluster-b",
                server: "https://127.0.0.1:8443",
                clusterUid: "uid-cluster-b",
            },
        },
        namespaces: {},
        policies: {},
        bindings: {},
        deployments: {},
        configmaps: {},
        secrets: {},
        statefulsets: {},
        pvcs: {},
        forbidden: [],
        createConflict: [],
        ...initialState,
    };
    fs.writeFileSync(statePath, JSON.stringify(defaultState, null, 2), "utf8");

    const helperJs = path.join(binDir, "fake-kubectl-core.mjs");
    fs.writeFileSync(
        helperJs,
        `import fs from "node:fs";
import path from "node:path";

const statePath = process.argv[2];
const logDir = process.argv[3];
const rawArgs = process.argv.slice(4);
fs.appendFileSync(path.join(logDir, "calls.log"), rawArgs.join(" ") + "\\n");

const state = JSON.parse(fs.readFileSync(statePath, "utf8"));
const saveState = () => fs.writeFileSync(statePath, JSON.stringify(state, null, 2), "utf8");

let ctx = "";
let ns = "";
const rest = [];
for (let i = 0; i < rawArgs.length; i += 1) {
    const a = rawArgs[i];
    if (a === "--context") {
        ctx = rawArgs[++i] || "";
    } else if (a === "-n" || a === "--namespace") {
        ns = rawArgs[++i] || "";
    } else {
        rest.push(a);
    }
}
const activeCtx = ctx || state.currentContext || "";
const ctxInfo = state.contexts?.[activeCtx];
const cmd = rest[0] || "";

function fail(msg, code = 1) {
    process.stderr.write(msg + "\\n");
    process.exit(code);
}
function isForbidden(key) {
    return Array.isArray(state.forbidden) && state.forbidden.includes(key);
}
function nsKey(n, name) {
    return n + "/" + name;
}

if (cmd === "config") {
    const sub = rest[1] || "";
    if (sub === "current-context") {
        if (!state.currentContext) fail("error: current-context is not set");
        process.stdout.write(state.currentContext + "\\n");
        process.exit(0);
    }
    if (sub === "view") {
        if (!ctxInfo) fail(\`error: context "\${activeCtx}" does not exist\`);
        process.stdout.write(\`\${ctxInfo.cluster}\\t\${ctxInfo.server}\`);
        process.exit(0);
    }
    process.exit(0);
}

if (!ctxInfo) {
    fail(\`error: context "\${activeCtx}" does not exist\`);
}

function getJsonPathArg(args) {
    for (let i = 0; i < args.length; i += 1) {
        if (args[i] === "-o" && args[i + 1]?.startsWith("jsonpath=")) return args[i + 1].slice(9);
        if (args[i].startsWith("-ojsonpath=")) return args[i].slice(11);
    }
    return "";
}
function hasFlag(args, flag) {
    return args.includes(flag);
}

if (cmd === "get") {
    const sub = rest[1] || "";
    const nameArg = rest[2] && !rest[2].startsWith("-") ? rest[2] : "";
    const jp = getJsonPathArg(rest);
    const ignoreNotFound = hasFlag(rest, "--ignore-not-found");

    if (sub === "nodes") {
        process.stdout.write("fake-node-1\\n");
        process.exit(0);
    }
    if (sub === "--raw") {
        process.stdout.write('{"kubeletconfig":{"podPidsLimit":2048}}');
        process.exit(0);
    }
    if (sub === "svc" && nameArg === "kube-dns") {
        process.stdout.write("10.43.0.10");
        process.exit(0);
    }
    if (sub === "namespace" || sub === "ns") {
        if (isForbidden(\`namespace/\${nameArg}\`)) fail(\`Error from server (Forbidden): namespaces "\${nameArg}" is forbidden\`);
        if (nameArg === "kube-system") {
            process.stdout.write(ctxInfo.clusterUid || "");
            process.exit(0);
        }
        const obj = state.namespaces?.[nameArg];
        if (!obj) {
            if (ignoreNotFound) process.exit(0);
            fail(\`Error from server (NotFound): namespaces "\${nameArg}" not found\`);
        }
        if (jp.includes("deletionTimestamp")) {
            const labels = obj.labels || {};
            const fields = [
                obj.uid || "",
                obj.deletionTimestamp || "",
                labels["skynet.io/project"] || "",
                labels["skynet.io/plane"] || "",
            ];
            if (jp.includes("pod-security")) {
                fields.push(labels["pod-security.kubernetes.io/enforce"] || "");
            }
            process.stdout.write(fields.join("\\t"));
            process.exit(0);
        }
        process.stdout.write(JSON.stringify(obj));
        process.exit(0);
    }
    if (sub === "validatingadmissionpolicy") {
        if (isForbidden(\`validatingadmissionpolicy/\${nameArg}\`)) fail(\`Error from server (Forbidden): validatingadmissionpolicies "\${nameArg}" is forbidden\`);
        const obj = state.policies?.[nameArg];
        if (!obj) fail(\`Error from server (NotFound): validatingadmissionpolicies "\${nameArg}" not found\`);
        process.stdout.write([obj.uid || "pol-uid", obj.project || "", obj.expression || ""].join("\\t"));
        process.exit(0);
    }
    if (sub === "validatingadmissionpolicybinding") {
        if (isForbidden(\`validatingadmissionpolicybinding/\${nameArg}\`)) fail(\`Error from server (Forbidden): validatingadmissionpolicybindings "\${nameArg}" is forbidden\`);
        const obj = state.bindings?.[nameArg];
        if (!obj) fail(\`Error from server (NotFound): validatingadmissionpolicybindings "\${nameArg}" not found\`);
        process.stdout.write([obj.uid || "bnd-uid", obj.project || "", obj.policyName || "", obj.appsNs || ""].join("\\t"));
        process.exit(0);
    }
    if (sub === "deployment" || sub.startsWith("deployment/")) {
        const dname = sub.includes("/") ? sub.split("/")[1] : nameArg;
        if (isForbidden(\`deployment/\${dname}\`)) fail(\`Error from server (Forbidden): deployments "\${dname}" is forbidden\`);
        const obj = state.deployments?.[nsKey(ns, dname)];
        if (!obj) {
            if (ignoreNotFound) process.exit(0);
            fail(\`Error from server (NotFound): deployments.apps "\${dname}" not found\`);
        }
        if (jp.includes("LOCAL_WEB_LISTEN") || jp.includes("containers[0].env")) {
            const envPairs = Object.entries(obj.env || {}).map(([k, v]) => \`\${k}=\${v};\`).join("");
            if (jp.includes("infra-secret-rv")) {
                process.stdout.write(\`\${obj.infraSecretRv || ""}\\t\${envPairs}\`);
            } else if (jp.includes("generation")) {
                process.stdout.write([
                    obj.uid || "dep-uid",
                    obj.rv || "1",
                    String(obj.generation ?? 1),
                    obj.project || "",
                    String(obj.replicas ?? 1),
                    String(obj.readyReplicas ?? 1),
                    obj.image || "nginx:1.27-alpine",
                    envPairs,
                ].join("\\t"));
            } else {
                process.stdout.write([
                    obj.uid || "dep-uid",
                    obj.rv || "1",
                    obj.project || "",
                    String(obj.replicas ?? 1),
                    String(obj.readyReplicas ?? 1),
                    envPairs,
                ].join("\\t"));
            }
            process.exit(0);
        }
        if (jp.includes("infra-secret-rv")) {
            process.stdout.write(obj.infraSecretRv || "");
            process.exit(0);
        }
        process.stdout.write("deployment.apps/" + dname + "\\n");
        process.exit(0);
    }
    if (sub === "configmap" || sub.startsWith("configmap/")) {
        const cname = sub.includes("/") ? sub.split("/")[1] : nameArg;
        const obj = state.configmaps?.[nsKey(ns, cname)];
        if (!obj) {
            if (ignoreNotFound) process.exit(0);
            fail(\`Error from server (NotFound): configmaps "\${cname}" not found\`);
        }
        if (jp.includes("nginx")) {
            process.stdout.write(\`\${obj.rv || "77"}\\n\${obj.nginxConf || ""}\`);
            process.exit(0);
        }
        if (jp.includes("resourceVersion")) {
            process.stdout.write(obj.rv || "77");
            process.exit(0);
        }
        process.stdout.write("configmap/" + cname + "\\n");
        process.exit(0);
    }
    if (sub === "secret" || sub.startsWith("secret/")) {
        const sname = sub.includes("/") ? sub.split("/")[1] : nameArg;
        if (isForbidden(\`secret/\${sname}\`)) fail(\`Error from server (Forbidden): secrets "\${sname}" is forbidden\`);
        const obj = state.secrets?.[nsKey(ns, sname)];
        if (!obj) {
            if (ignoreNotFound) process.exit(0);
            fail(\`Error from server (NotFound): secrets "\${sname}" not found\`);
        }
        const b64 = (v) => (v !== undefined && v !== null ? Buffer.from(String(v), "utf8").toString("base64") : "");
        const d = obj.data || {};
        if (jp.includes(".data.host")) {
            process.stdout.write([
                obj.rv || "42",
                b64(d.host), b64(d.port), b64(d.username), b64(d.password),
                b64(d.authdb), b64(d.name), b64(d.egress_cidrs),
                b64(d.url), b64(d.org), b64(d.registry_host), b64(d.token),
            ].join("\\t"));
            process.exit(0);
        }
        if (jp === "{.data.url}") { process.stdout.write(b64(d.url)); process.exit(0); }
        if (jp === "{.data.egress_cidrs}") { process.stdout.write(b64(d.egress_cidrs)); process.exit(0); }
        if (jp.includes("resourceVersion")) { process.stdout.write(obj.rv || "42"); process.exit(0); }
        process.stdout.write("secret/" + sname + "\\n");
        process.exit(0);
    }
    if (sub === "statefulset" || sub.startsWith("statefulset/")) {
        const sname = sub.includes("/") ? sub.split("/")[1] : nameArg;
        const obj = state.statefulsets?.[nsKey(ns, sname)];
        if (!obj) {
            if (ignoreNotFound) process.exit(0);
            fail(\`Error from server (NotFound): statefulsets.apps "\${sname}" not found\`);
        }
        process.stdout.write("statefulset.apps/" + sname + "\\n");
        process.exit(0);
    }
    if (sub === "pvc") {
        let sel = "";
        const lIdx = rest.indexOf("-l");
        if (lIdx !== -1) sel = rest[lIdx + 1] || "";
        const matching = Object.entries(state.pvcs || {})
            .filter(([k, v]) => {
                if (!k.startsWith(ns + "/")) return false;
                if (sel === "skynet.io/component=mongodb") return v.component === "mongodb";
                if (sel === "skynet.io/component=gitea") return v.component === "gitea";
                if (sel.includes("mongodb") && sel.includes("gitea")) return v.component === "mongodb" || v.component === "gitea";
                return true;
            })
            .map(([k]) => "persistentvolumeclaim/" + k.split("/")[1]);
        if (matching.length === 0) {
            process.stderr.write(\`No resources found in \${ns} namespace.\\n\`);
        } else {
            process.stdout.write(matching.join("\\n") + "\\n");
        }
        process.exit(0);
    }
    if (sub === "pods,svc,deploy,sts" || sub === "pods,svc,deploy,pvc") {
        process.stdout.write(\`STATUS_TARGET ctx=\${activeCtx} ns=\${ns} sub=\${sub}\\n\`);
        process.exit(0);
    }
    process.exit(0);
}

if (cmd === "create") {
    const sub = rest[1] || "";
    if (sub === "secret" && rest[2] === "generic") {
        const sname = rest[3];
        const data = {};
        for (const a of rest) {
            if (a.startsWith("--from-literal=")) {
                const kv = a.slice("--from-literal=".length);
                const eq = kv.indexOf("=");
                data[kv.slice(0, eq)] = kv.slice(eq + 1);
            }
        }
        const k = nsKey(ns, sname);
        if (state.secrets[k]) fail(\`Error from server (AlreadyExists): secrets "\${sname}" already exists\`);
        state.secrets[k] = { rv: String(50 + Object.keys(state.secrets).length), data };
        saveState();
        process.exit(0);
    }
    if (hasFlag(rest, "-f")) {
        const body = fs.readFileSync(0, "utf8");
        const idxFile = path.join(logDir, "create_count");
        const n = (fs.existsSync(idxFile) ? Number(fs.readFileSync(idxFile, "utf8")) : 0) + 1;
        fs.writeFileSync(idxFile, String(n));
        fs.writeFileSync(path.join(logDir, \`create_\${n}.yaml\`), body);
        const kindMatch = /^kind:\\s*(.+)$/m.exec(body);
        const nameMatch = /^  name:\\s*(.+)$/m.exec(body);
        const kind = kindMatch?.[1]?.trim() || "";
        const objName = nameMatch?.[1]?.trim() || "";
        if (kind === "Namespace" && objName) {
            if (state.namespaces[objName] || (state.createConflict || []).includes(\`namespace/\${objName}\`)) {
                fail(\`Error from server (AlreadyExists): namespaces "\${objName}" already exists\`);
            }
            const projMatch = /skynet\\.io\\/project:\\s*(.+)$/m.exec(body);
            const planeMatch = /skynet\\.io\\/plane:\\s*(.+)$/m.exec(body);
            const psaMatch = /pod-security\\.kubernetes\\.io\\/enforce:\\s*(.+)$/m.exec(body);
            const labels = {};
            if (projMatch) labels["skynet.io/project"] = projMatch[1].trim();
            if (planeMatch) labels["skynet.io/plane"] = planeMatch[1].trim();
            if (psaMatch) labels["pod-security.kubernetes.io/enforce"] = psaMatch[1].trim();
            const uid = \`uid-ns-\${objName}-\${n}\`;
            state.namespaces[objName] = { uid, labels };
            saveState();
            if (rest.includes("json")) {
                process.stdout.write(JSON.stringify({ metadata: { name: objName, uid, labels } }));
            }
        }
        process.exit(0);
    }
    process.exit(0);
}

if (cmd === "apply") {
    const body = fs.readFileSync(0, "utf8");
    const idxFile = path.join(logDir, "apply_count");
    const n = (fs.existsSync(idxFile) ? Number(fs.readFileSync(idxFile, "utf8")) : 0) + 1;
    fs.writeFileSync(idxFile, String(n));
    fs.writeFileSync(path.join(logDir, \`apply_\${n}.yaml\`), body);
    // 记录已应用的 configmap/local-entry-nginx 供后续读取 rv
    if (body.includes("name: local-entry-nginx")) {
        const nsMatch = /^  namespace:\\s*(.+)$/m.exec(body);
        const targetNs = nsMatch?.[1]?.trim() || ns || "skynet-agent-core";
        state.configmaps[nsKey(targetNs, "local-entry-nginx")] = { rv: String(70 + n), nginxConf: body };
        saveState();
    }
    process.exit(0);
}

if (cmd === "patch") {
    const target = rest[1] || "";
    const pIdx = rest.indexOf("-p");
    const patchBody = pIdx !== -1 ? rest[pIdx + 1] : "";
    const rvMatch = /"skynet\\.io\\/infra-secret-rv":"([^"]+)"/.exec(patchBody);
    if (target.startsWith("deployment/") && rvMatch) {
        const dname = target.split("/")[1];
        const k = nsKey(ns, dname);
        state.deployments[k] = { ...(state.deployments[k] || {}), infraSecretRv: rvMatch[1] };
        saveState();
    }
    process.exit(0);
}

if (cmd === "delete") {
    for (const tok of rest.slice(1)) {
        if (tok.startsWith("statefulset/")) {
            delete state.statefulsets[nsKey(ns, tok.split("/")[1])];
        }
    }
    saveState();
    process.exit(0);
}

process.exit(0);
`,
        "utf8",
    );

    const fakeKubectl = path.join(binDir, "kubectl");
    fs.writeFileSync(
        fakeKubectl,
        `#!/bin/sh
set -eu
for arg in "$@"; do
    if [ "$arg" = "kustomize" ]; then
        exec ${JSON.stringify(REAL_KUBECTL)} "$@"
    fi
done
exec ${JSON.stringify(process.execPath)} ${JSON.stringify(helperJs)} ${JSON.stringify(statePath)} ${JSON.stringify(logDir)} "$@"
`,
        { mode: 0o755 },
    );

    return {
        binDir,
        logDir,
        statePath,
        readState: () => JSON.parse(fs.readFileSync(statePath, "utf8")),
        writeState: (next) => fs.writeFileSync(statePath, JSON.stringify(next, null, 2), "utf8"),
        readCalls: () =>
            fs.existsSync(path.join(logDir, "calls.log"))
                ? fs.readFileSync(path.join(logDir, "calls.log"), "utf8").trim().split("\n").filter(Boolean)
                : [],
    };
}

function makeConsistentDeployedState({
    project = "skynet-agent",
    coreNs = `${project}-core`,
    appsNs = `${project}-apps`,
    deployMode = "local",
    webPort = 18788,
    gatewayPort = 18787,
    giteaPort = 18790,
    replicas = 1,
    mongoRv = "101",
    giteaRv = "202",
    extraState = {},
} = {}) {
    const infraRv = `${mongoRv}-${giteaRv}`;
    const nginxConf = [
        `server { listen 127.0.0.1:${webPort}; proxy_pass web-client.${coreNs}.svc.cluster.local:${webPort}; }`,
        `server { listen 127.0.0.1:${gatewayPort}; proxy_pass gateway.${coreNs}.svc.cluster.local:18787; }`,
        `server { listen 127.0.0.1:${giteaPort}; proxy_pass gitea.${coreNs}.svc.cluster.local:3000; }`,
    ].join("\n");
    const mongoData =
        deployMode === "local"
            ? {
                  host: `mongodb.${coreNs}.svc`,
                  port: "27017",
                  username: "root",
                  password: "pw",
                  authdb: "admin",
                  name: "skynet_agent",
              }
            : {
                  host: "10.0.0.10",
                  port: "27017",
                  username: "root",
                  password: "pw",
                  authdb: "admin",
                  name: "skynet_agent",
                  egress_cidrs: "10.0.0.10/32",
              };
    const giteaData =
        deployMode === "local"
            ? {
                  url: `http://gitea.${coreNs}.svc:3000`,
                  org: "skynet-apps",
                  registry_host: `gitea.${coreNs}.svc:3000`,
                  insecure: "1",
                  username: "skynet-admin",
                  password: "pw",
              }
            : {
                  url: "https://git.example.com:8443",
                  org: "skynet-apps",
                  registry_host: "git.example.com:8443",
                  insecure: "0",
                  username: "admin",
                  password: "pw",
                  egress_cidrs: "10.0.0.20/32",
              };
    return {
        namespaces: {
            [coreNs]: {
                uid: `uid-${coreNs}`,
                labels: { "skynet.io/project": project, "skynet.io/plane": "core" },
            },
            [appsNs]: {
                uid: `uid-${appsNs}`,
                labels: {
                    "skynet.io/project": project,
                    "skynet.io/plane": "apps",
                    "pod-security.kubernetes.io/enforce": "baseline",
                },
            },
        },
        policies: {
            [`${project}-sandbox-guard`]: {
                uid: "pol-1",
                project,
                expression: `request.userInfo.username == 'system:serviceaccount:${coreNs}:sandbox-manager'`,
            },
            [`${project}-sandbox-exec-guard`]: {
                uid: "pol-2",
                project,
                expression: `request.userInfo.username == 'system:serviceaccount:${coreNs}:sandbox-manager'`,
            },
        },
        bindings: {
            [`${project}-sandbox-guard`]: {
                uid: "bnd-1",
                project,
                policyName: `${project}-sandbox-guard`,
                appsNs,
            },
            [`${project}-sandbox-exec-guard`]: {
                uid: "bnd-2",
                project,
                policyName: `${project}-sandbox-exec-guard`,
                appsNs,
            },
        },
        deployments: {
            [`${coreNs}/app-center`]: {
                uid: "uid-ac",
                project,
                env: { DEPLOY_MODE: deployMode },
                infraSecretRv: infraRv,
            },
            [`${coreNs}/app-builder`]: { uid: "uid-ab", project, infraSecretRv: infraRv },
            [`${coreNs}/gateway`]: { uid: "uid-gw", project, infraSecretRv: infraRv },
            [`${coreNs}/local-entry`]: {
                uid: "uid-le",
                rv: "9",
                project,
                replicas,
                readyReplicas: replicas,
                env: {
                    LOCAL_WEB_LISTEN: `127.0.0.1:${webPort}`,
                    LOCAL_GATEWAY_LISTEN: `127.0.0.1:${gatewayPort}`,
                    LOCAL_GITEA_REGISTRY_LISTEN: `127.0.0.1:${giteaPort}`,
                },
            },
        },
        configmaps: {
            [`${coreNs}/local-entry-nginx`]: { rv: "77", nginxConf },
        },
        secrets: {
            [`${coreNs}/skynet-cluster-key`]: { rv: "10", data: { "gateway.key": "k" } },
            [`${coreNs}/skynet-mongo-config`]: { rv: mongoRv, data: mongoData },
            [`${coreNs}/skynet-gitea-admin`]: { rv: giteaRv, data: giteaData },
        },
        statefulsets:
            deployMode === "local"
                ? {
                      [`${coreNs}/mongodb`]: { replicas: 1 },
                      [`${coreNs}/gitea`]: { replicas: 1 },
                  }
                : {},
        ...extraState,
    };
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
    return {
        PATH: process.env.PATH,
        HOME: process.env.HOME,
        TMPDIR: process.env.TMPDIR || os.tmpdir(),
        ...extra,
    };
}

function runDeployEnvResolve(env) {
    const stdout = execFileSync("sh", ["server/deploy/deploy-env.sh", "--resolve"], {
        cwd: REPO_ROOT,
        env: cleanEnv(env),
        encoding: "utf8",
    });
    return parseDeployEnvResolveOutput(stdout);
}

test("deploy-env.sh --resolve 唯一配置解析、白名单拦截、控制字符拒绝、文件身份冲突检测与真实父子传参", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-deploy-env-single-"));
    const pwnedMarker = path.join(tmpDir, "pwned");
    const envFile = path.join(tmpDir, "custom.env");
    try {
        // 1. 合法文件解析 + 环境变量优先级 + 单 IP 自动转 /32 + 构建项保留 + 禁用命令替换
        fs.writeFileSync(
            envFile,
            [
                "# 部署配置样例",
                "DEPLOY_MODE=external-local",
                "APP_PROJECT=demo_proj",
                "KUBE_CONTEXT=ctx-demo",
                "DEPLOY_CLUSTER_UID=uid-cluster-demo",
                "GATEWAY_PORT=28787",
                "WEB_CLIENT_PORT=28788",
                "GITEA_REGISTRY_ENTRY_PORT=28790",
                "PUBLIC_ORIGIN=https://skynet-agent.example.com:18788",
                "REAL_IP_HEADER=CF-Connecting-IP",
                "LOCAL_ENTRY_CIDR=10.42.0.9/32",
                "MONGO_EGRESS_CIDRS=10.0.0.10",
                "GITEA_EGRESS_CIDRS=10.0.0.20,10.0.0.20/32",
                "OFFLINE=1",
                "BASE_IMAGE_MODE=prebuilt",
                "BASE_IMAGE_REGISTRY=reg.internal/base",
                "ENV_IMAGE_MODE=local",
                "SKIP_BUILD=1",
                "",
            ].join("\n"),
            "utf8",
        );

        const resolved = runDeployEnvResolve({
            DEPLOY_ENV_FILE: envFile,
            WEB_CLIENT_PORT: "29788",
            SKIP_BUILD: "0",
            BUILD_PROXY: "http://proxy.internal:8080",
        });
        assert.equal(resolved.values.APP_PROJECT, "demo-proj");
        assert.equal(resolved.values.CORE_NAMESPACE, "demo-proj-core");
        assert.equal(resolved.values.APPS_NAMESPACE, "demo-proj-apps");
        assert.equal(resolved.values.DEPLOY_CLUSTER_UID, "uid-cluster-demo");
        assert.equal(resolved.values.WEB_CLIENT_PORT, "29788");
        assert.equal(resolved.values.SKIP_BUILD, "0");
        assert.equal(resolved.values.MONGO_EGRESS_CIDRS, "10.0.0.10/32");
        assert.equal(resolved.values.GITEA_EGRESS_CIDRS, "10.0.0.20/32");
        assert.equal(resolved.values.OFFLINE, "1");
        assert.equal(resolved.values.BASE_IMAGE_MODE, "prebuilt");
        assert.equal(resolved.values.BUILD_PROXY, "http://proxy.internal:8080");
        assert.equal(resolved.sources.WEB_CLIENT_PORT, "env");
        assert.equal(resolved.sources.SKIP_BUILD, "env");
        assert.equal(resolved.sources.BUILD_PROXY, "env");
        assert.equal(resolved.sources.GATEWAY_PORT, "file");
        assert.equal(resolved.sources.OFFLINE, "file");
        assert.equal(resolved.isSet.BUILD_PROXY, true);
        assert.equal(resolved.isSet.DNS_RESOLVER, false);

        // 2. 拒绝未知键、拒绝协调变量、拒绝环境变量覆盖 DEPLOY_CLUSTER_UID、拒绝控制字符、拒绝身份冲突、拒绝双空间同名
        const rejectCases = [
            {
                name: "文件中包含未知键或命令注入键",
                content: `DEPLOY_MODE=local\nSAFE_LITERAL=$(touch ${pwnedMarker})\n`,
                env: {},
                expect: /不支持的配置项/,
            },
            {
                name: "文件中包含协调变量 SKYNET_WIZARD_HANDSHAKE",
                content: "DEPLOY_MODE=local\nSKYNET_WIZARD_HANDSHAKE=1\n",
                env: {},
                expect: /不支持的配置项/,
            },
            {
                name: "环境变量试图设置 DEPLOY_CLUSTER_UID",
                content: "DEPLOY_MODE=local\n",
                env: { DEPLOY_CLUSTER_UID: "forged" },
                expect: /DEPLOY_CLUSTER_UID.*不支持通过环境变量/,
            },
            {
                name: "环境变量包含制表符破坏记录边界",
                content: "DEPLOY_MODE=local\n",
                env: { KUBE_CONTEXT: "ctx\tbad" },
                expect: /非法控制字符/,
            },
            {
                name: "文件绑定项目与环境变量 APP_PROJECT 冲突",
                content: "DEPLOY_MODE=local\nAPP_PROJECT=proj-a\n",
                env: { APP_PROJECT: "proj-b" },
                expect: /已绑定项目 proj-a.*冲突/,
            },
            {
                name: "CORE_NAMESPACE 与 APPS_NAMESPACE 相同",
                content: "DEPLOY_MODE=local\nCORE_NAMESPACE=same-ns\nAPPS_NAMESPACE=same-ns\n",
                env: {},
                expect: /不能相同/,
            },
            {
                name: "显式空 MONGO_EGRESS_CIDRS",
                content: "DEPLOY_MODE=external-local\n",
                env: { MONGO_EGRESS_CIDRS: "" },
                expect: /MONGO_EGRESS_CIDRS 不能为空/,
            },
            {
                name: "非法 OFFLINE 值",
                content: "DEPLOY_MODE=local\nOFFLINE=yes\n",
                env: {},
                expect: /OFFLINE 仅支持 0 或 1/,
            },
        ];
        for (const rc of rejectCases) {
            const badFile = path.join(tmpDir, `bad-${Math.random().toString(16).slice(2)}.env`);
            fs.writeFileSync(badFile, rc.content, "utf8");
            assert.throws(
                () => runDeployEnvResolve({ DEPLOY_ENV_FILE: badFile, ...rc.env }),
                rc.expect,
                `${rc.name} 必须被拒绝`,
            );
        }
        assert.equal(fs.existsSync(pwnedMarker), false);

        // 3. 验证真实父子传参：向导 spawnStartScript 以 IGNORE_DEPLOY_ENV=1 显式传递确认后的完整构建与部署参数，
        //    并通过拦截子进程真实接收的环境变量核对 BUILD_PROXY/OFFLINE/BASE_IMAGE_MODE 及内置模式清理外部网段。
        const captureDir = path.join(tmpDir, "capture-bin");
        fs.mkdirSync(captureDir, { recursive: true });
        const envDumpPath = path.join(tmpDir, "child-env.json");
        fs.writeFileSync(
            path.join(captureDir, "sh"),
            `#!${process.execPath}\nconst fs = require("node:fs");\nfs.writeFileSync(${JSON.stringify(envDumpPath)}, JSON.stringify({ argv: process.argv.slice(2), env: process.env }));\nprocess.exit(0);\n`,
            { mode: 0o755 },
        );
        const adapter = createK8sAdapter({
            deployEnvFile: envFile,
            env: cleanEnv({
                DEPLOY_ENV_FILE: envFile,
                BUILD_PROXY: "http://proxy.internal:8080",
            }),
        });
        const eff = adapter.resolveEffectiveConfig();
        const childAdapter = createK8sAdapter({
            deployEnvFile: envFile,
            env: cleanEnv({
                PATH: `${captureDir}:${process.env.PATH}`,
                DEPLOY_ENV_FILE: envFile,
                BUILD_PROXY: "http://proxy.internal:8080",
            }),
        });
        const child = childAdapter.spawnStartScript({
            project: eff.values.APP_PROJECT,
            coreNs: eff.values.CORE_NAMESPACE,
            appsNs: eff.values.APPS_NAMESPACE,
            kubeContext: "ctx-demo",
            skipBuild: false,
            target: {
                deployMode: "local",
                gatewayPort: 28787,
                webClientPort: 28788,
                giteaRegistryEntryPort: 28790,
                mongo: null,
                gitea: null,
            },
            effective: eff,
            handshake: false,
        });
        const exitCode = await new Promise((r) => child.once("close", r));
        assert.equal(exitCode, 0);
        const dumped = JSON.parse(fs.readFileSync(envDumpPath, "utf8"));
        assert.deepEqual(dumped.argv, ["server/start.sh"]);
        assert.equal(dumped.env.IGNORE_DEPLOY_ENV, "1");
        assert.equal(dumped.env.APP_PROJECT, "demo-proj");
        assert.equal(dumped.env.KUBE_CONTEXT, "ctx-demo");
        assert.equal(dumped.env.DEPLOY_MODE, "local");
        assert.equal(dumped.env.SKIP_BUILD, "0");
        assert.equal(dumped.env.OFFLINE, "1");
        assert.equal(dumped.env.BASE_IMAGE_MODE, "prebuilt");
        assert.equal(dumped.env.BASE_IMAGE_REGISTRY, "reg.internal/base");
        assert.equal(dumped.env.BUILD_PROXY, "http://proxy.internal:8080");
        assert.equal(dumped.env.MONGO_EGRESS_CIDRS, undefined, "切回内置模式绝不透传外部 Mongo 网段");
        assert.equal(dumped.env.GITEA_EGRESS_CIDRS, undefined, "切回内置模式绝不透传外部 Gitea 网段");
        assert.equal(dumped.env.DEPLOY_CLUSTER_UID, undefined, "不把 DEPLOY_CLUSTER_UID 经环境变量传入子进程");
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("deploy-target.sh 与 start.sh / control.sh 目标归属核查：上下文漂移、UID 变化、策略重绑、缺安全基线、创建冲突与停用入口旧端口", () => {
    // 1. 完整场景集合（均应阻断且零集群写入）
    const blockedScenarios = [
        {
            name: "默认上下文 A 切到 B（文件绑定 cluster-default UID）",
            state: { currentContext: "ctx-b" },
            fileLines: ["DEPLOY_MODE=local", "DEPLOY_CLUSTER_UID=uid-cluster-default"],
            env: {},
            expect: /集群 UID.*不一致/,
        },
        {
            name: "同名上下文改指不同 API 地址",
            state: {
                contexts: {
                    "ctx-default": {
                        cluster: "cluster-default",
                        server: "https://127.0.0.1:9999",
                        clusterUid: "uid-cluster-default",
                    },
                },
            },
            fileLines: ["DEPLOY_MODE=local"],
            env: { SKYNET_EXPECTED_CLUSTER_SERVER: "https://127.0.0.1:6443" },
            expect: /API 地址已变更/,
        },
        {
            name: "核心命名空间缺少 RBAC 权限（Forbidden 绝不当作不存在）",
            state: { forbidden: ["namespace/skynet-agent-core"] },
            fileLines: ["DEPLOY_MODE=local"],
            env: {},
            expect: /读取核心命名空间.*失败/,
        },
        {
            name: "已有核心命名空间归属标签不匹配",
            state: {
                namespaces: {
                    "skynet-agent-core": {
                        uid: "u1",
                        labels: { "skynet.io/project": "other-proj", "skynet.io/plane": "core" },
                    },
                },
            },
            fileLines: ["DEPLOY_MODE=local"],
            env: {},
            expect: /归属标签.*不匹配/,
        },
        {
            name: "已有应用命名空间缺少 Pod 安全基线 pod-security.kubernetes.io/enforce=baseline",
            state: {
                namespaces: {
                    "skynet-agent-apps": {
                        uid: "u2",
                        labels: { "skynet.io/project": "skynet-agent", "skynet.io/plane": "apps" },
                    },
                },
            },
            fileLines: ["DEPLOY_MODE=local"],
            env: {},
            expect: /Pod 安全基线/,
        },
        {
            name: "同名项目已绑定另一组命名空间的集群级准入策略（即使新命名空间为空也必须阻断）",
            state: {
                policies: {
                    "demo-sandbox-guard": {
                        uid: "p1",
                        project: "demo",
                        expression: "request.userInfo.username == 'system:serviceaccount:old-core:sandbox-manager'",
                    },
                    "demo-sandbox-exec-guard": {
                        uid: "p2",
                        project: "demo",
                        expression: "request.userInfo.username == 'system:serviceaccount:old-core:sandbox-manager'",
                    },
                },
                bindings: {
                    "demo-sandbox-guard": { uid: "b1", project: "demo", policyName: "demo-sandbox-guard", appsNs: "old-apps" },
                    "demo-sandbox-exec-guard": { uid: "b2", project: "demo", policyName: "demo-sandbox-exec-guard", appsNs: "old-apps" },
                },
            },
            fileLines: ["DEPLOY_MODE=local", "APP_PROJECT=demo", "CORE_NAMESPACE=new-core", "APPS_NAMESPACE=new-apps"],
            env: {},
            expect: /禁止同名项目/,
        },
        {
            name: "既有准入策略不完整（2/4）",
            state: {
                policies: {
                    "demo-sandbox-guard": {
                        uid: "p1",
                        project: "demo",
                        expression: "request.userInfo.username == 'system:serviceaccount:demo-core:sandbox-manager'",
                    },
                },
                bindings: {
                    "demo-sandbox-guard": { uid: "b1", project: "demo", policyName: "demo-sandbox-guard", appsNs: "demo-apps" },
                },
            },
            fileLines: ["DEPLOY_MODE=local", "APP_PROJECT=demo"],
            env: {},
            expect: /准入策略不完整/,
        },
        {
            name: "创建 Namespace 时突发 AlreadyExists 冲突立即停止不接管",
            state: { createConflict: ["namespace/skynet-agent-core"] },
            fileLines: ["DEPLOY_MODE=local"],
            env: {},
            expect: /AlreadyExists/,
        },
    ];

    for (const sc of blockedScenarios) {
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-target-block-"));
        try {
            const fx = createStatefulKubectlFixture(tmpDir, sc.state);
            const envFile = path.join(tmpDir, ".deploy.env");
            fs.writeFileSync(envFile, `${sc.fileLines.join("\n")}\n`, "utf8");
            let err = null;
            try {
                execFileSync("sh", ["server/start.sh"], {
                    cwd: REPO_ROOT,
                    env: cleanEnv({
                        PATH: `${fx.binDir}:${process.env.PATH}`,
                        DEPLOY_ENV_FILE: envFile,
                        SKYNET_DEPLOY_LOCK_DIR: path.join(tmpDir, "locks"),
                        SKIP_BUILD: "1",
                        ...sc.env,
                    }),
                    encoding: "utf8",
                    stdio: "pipe",
                });
            } catch (e) {
                err = e;
            }
            assert.ok(err, `${sc.name} 必须被拦截`);
            assert.match(String(err.stderr || ""), sc.expect, `${sc.name} 报错不符`);
            assert.equal(fs.existsSync(path.join(fx.logDir, "apply_count")), false, `${sc.name} 不得写入集群`);
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    }

    // 2. 停用状态的 local-entry（replicas=0）仍保留真实旧端口；无旧入口不编造；端口矛盾即阻断
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-entry-inspect-"));
    try {
        const stoppedState = makeConsistentDeployedState({
            project: "skynet-agent",
            webPort: 18788,
            gatewayPort: 18787,
            giteaPort: 18790,
            replicas: 0,
        });
        const fx = createStatefulKubectlFixture(tmpDir, stoppedState);
        const out = execFileSync(
            "sh",
            ["server/deploy/deploy-target.sh", "--inspect", "skynet-agent", "skynet-agent-core", "skynet-agent-apps", "ctx-default", "uid-cluster-default"],
            {
                cwd: REPO_ROOT,
                env: cleanEnv({ PATH: `${fx.binDir}:${process.env.PATH}` }),
                encoding: "utf8",
            },
        );
        const parsed = parseDeployTargetInspectOutput(out);
        assert.equal(parsed.localEntry.exists, true);
        assert.equal(parsed.localEntry.replicas, 0);
        assert.equal(parsed.localEntry.webPort, 18788);
        assert.equal(parsed.localEntry.gatewayPort, 18787);
        assert.equal(parsed.localEntry.giteaPort, 18790);

        // 删除 local-entry -> 无旧入口不编造端口
        const noEntryState = fx.readState();
        delete noEntryState.deployments["skynet-agent-core/local-entry"];
        fx.writeState(noEntryState);
        const outNoEntry = execFileSync(
            "sh",
            ["server/deploy/deploy-target.sh", "--inspect", "skynet-agent", "skynet-agent-core", "skynet-agent-apps", "ctx-default", "uid-cluster-default"],
            {
                cwd: REPO_ROOT,
                env: cleanEnv({ PATH: `${fx.binDir}:${process.env.PATH}` }),
                encoding: "utf8",
            },
        );
        const parsedNoEntry = parseDeployTargetInspectOutput(outNoEntry);
        assert.equal(parsedNoEntry.localEntry.exists, false);
        assert.equal(parsedNoEntry.localEntry.webPort, null);

        // 构造 Deployment 与 ConfigMap 端口矛盾 -> 必须阻断
        const mismatchState = {
            ...fx.readState(),
            ...makeConsistentDeployedState({ webPort: 18788 }),
        };
        mismatchState.configmaps["skynet-agent-core/local-entry-nginx"].nginxConf =
            mismatchState.configmaps["skynet-agent-core/local-entry-nginx"].nginxConf.replace("127.0.0.1:18788", "127.0.0.1:28788");
        fx.writeState(mismatchState);
        assert.throws(
            () =>
                execFileSync(
                    "sh",
                    ["server/deploy/deploy-target.sh", "--inspect", "skynet-agent", "skynet-agent-core", "skynet-agent-apps", "ctx-default"],
                    {
                        cwd: REPO_ROOT,
                        env: cleanEnv({ PATH: `${fx.binDir}:${process.env.PATH}` }),
                        encoding: "utf8",
                        stdio: "pipe",
                    },
                ),
            /端口.*矛盾/,
        );
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("直接启动 server/start.sh 保护：允许新装和一致重启动，拒绝首次外部/手改模式/半写 Secret/版本不一致，且不误删外部模式临时内置服务", () => {
    // 1. 首次内置直启成功，并写入全部三个核心 Deployment 的 infra-secret-rv，随后正常停服后重启仍可通过
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-direct-start-"));
    try {
        const fx = createStatefulKubectlFixture(tmpDir, {});
        const envFile = path.join(tmpDir, "daily.env");
        fs.writeFileSync(
            envFile,
            "APP_PROJECT=skynet-agent\nCORE_NAMESPACE=skynet-agent-core\nAPPS_NAMESPACE=skynet-agent-apps\nKUBE_CONTEXT=ctx-demo\nDEPLOY_CLUSTER_UID=uid-cluster-demo\nDEPLOY_MODE=local\nGATEWAY_PORT=18787\nWEB_CLIENT_PORT=18788\nGITEA_REGISTRY_ENTRY_PORT=18790\n",
            "utf8",
        );
        execFileSync("sh", ["server/start.sh"], {
            cwd: REPO_ROOT,
            env: cleanEnv({
                PATH: `${fx.binDir}:${process.env.PATH}`,
                DEPLOY_ENV_FILE: envFile,
                SKYNET_DEPLOY_LOCK_DIR: path.join(tmpDir, "locks"),
                SKIP_BUILD: "1",
            }),
            encoding: "utf8",
        });
        const afterFirst = fx.readState();
        const mRv = afterFirst.secrets["skynet-agent-core/skynet-mongo-config"]?.rv;
        const gRv = afterFirst.secrets["skynet-agent-core/skynet-gitea-admin"]?.rv;
        assert.ok(mRv && gRv);
        assert.equal(afterFirst.deployments["skynet-agent-core/app-center"]?.infraSecretRv, `${mRv}-${gRv}`);
        assert.equal(afterFirst.deployments["skynet-agent-core/app-builder"]?.infraSecretRv, `${mRv}-${gRv}`);
        assert.equal(afterFirst.deployments["skynet-agent-core/gateway"]?.infraSecretRv, `${mRv}-${gRv}`);

        // 模拟正常停服后（部署清单已存在且 DEPLOY_MODE=local 一致）直接重启，清空环境只指定同一 DEPLOY_ENV_FILE
        afterFirst.deployments["skynet-agent-core/app-center"].env = { DEPLOY_MODE: "local" };
        afterFirst.deployments["skynet-agent-core/local-entry"] = {
            uid: "le-1",
            rv: "2",
            project: "skynet-agent",
            replicas: 0,
            readyReplicas: 0,
            env: {
                LOCAL_WEB_LISTEN: "127.0.0.1:18788",
                LOCAL_GATEWAY_LISTEN: "127.0.0.1:18787",
                LOCAL_GITEA_REGISTRY_LISTEN: "127.0.0.1:18790",
            },
        };
        fx.writeState(afterFirst);
        execFileSync("sh", ["server/start.sh"], {
            cwd: REPO_ROOT,
            env: cleanEnv({
                PATH: `${fx.binDir}:${process.env.PATH}`,
                DEPLOY_ENV_FILE: envFile,
                SKYNET_DEPLOY_LOCK_DIR: path.join(tmpDir, "locks"),
                SKIP_BUILD: "1",
            }),
            encoding: "utf8",
        });
        // 新终端只传 DEPLOY_ENV_FILE，control.sh status 命中同一 ctx-demo 目标
        const ctrlOut = execFileSync("sh", ["server/control.sh", "status"], {
            cwd: REPO_ROOT,
            env: cleanEnv({
                PATH: `${fx.binDir}:${process.env.PATH}`,
                DEPLOY_ENV_FILE: envFile,
            }),
            encoding: "utf8",
        });
        assert.ok(ctrlOut.includes("ctx=ctx-demo ns=skynet-agent-core"));

        // 2. 外部模式普通直启（完整一致现场），即使集群中存在管理员临时恢复的 statefulset/mongodb，也不得清理它
        const extState = makeConsistentDeployedState({
            project: "ext-keep",
            deployMode: "external-local",
            webPort: 28788,
            gatewayPort: 28787,
            giteaPort: 28790,
            extraState: {
                statefulsets: { "ext-keep-core/mongodb": { replicas: 1 } },
            },
        });
        const extDir = path.join(tmpDir, "ext-ok");
        const fxExt = createStatefulKubectlFixture(extDir, extState);
        const extEnv = path.join(extDir, "ext.env");
        fs.writeFileSync(
            extEnv,
            "APP_PROJECT=ext-keep\nDEPLOY_MODE=external-local\nGATEWAY_PORT=28787\nWEB_CLIENT_PORT=28788\nGITEA_REGISTRY_ENTRY_PORT=28790\n",
            "utf8",
        );
        execFileSync("sh", ["server/start.sh"], {
            cwd: REPO_ROOT,
            env: cleanEnv({
                PATH: `${fxExt.binDir}:${process.env.PATH}`,
                DEPLOY_ENV_FILE: extEnv,
                SKYNET_DEPLOY_LOCK_DIR: path.join(extDir, "locks"),
                SKIP_BUILD: "1",
            }),
            encoding: "utf8",
        });
        assert.ok(
            fxExt.readState().statefulsets["ext-keep-core/mongodb"],
            "外部模式普通直启绝不得删除管理员临时恢复的内置 StatefulSet",
        );

        // 3. 各种非法直启场景均在首次变更前被拦截
        const badDirectCases = [
            {
                name: "首次外部模式仅预置两份 Secret（无完整部署）",
                mode: "external-local",
                state: {
                    namespaces: {
                        "ext-new-core": { uid: "u1", labels: { "skynet.io/project": "ext-new", "skynet.io/plane": "core" } },
                    },
                    secrets: {
                        "ext-new-core/skynet-mongo-config": { rv: "1", data: { host: "10.0.0.10", username: "root", password: "pw", authdb: "admin", name: "skynet_agent" } },
                        "ext-new-core/skynet-gitea-admin": { rv: "2", data: { url: "https://git.example.com", org: "skynet-apps", registry_host: "git.example.com", token: "tok", egress_cidrs: "10.0.0.20/32" } },
                    },
                },
                project: "ext-new",
                expect: /残留配置|未完整部署/,
            },
            {
                name: "手改 DEPLOY_MODE 从 local 切 external-local",
                mode: "external-local",
                state: makeConsistentDeployedState({ project: "sw-proj", deployMode: "local" }),
                project: "sw-proj",
                expect: /切换依赖模式必须运行/,
            },
            {
                name: "仅写了一半 Secret（缺少 skynet-gitea-admin）",
                mode: "local",
                state: (() => {
                    const s = makeConsistentDeployedState({ project: "half-sec", deployMode: "local" });
                    delete s.secrets["half-sec-core/skynet-gitea-admin"];
                    return s;
                })(),
                project: "half-sec",
                expect: /缺少必需的活动 Secret/,
            },
            {
                name: "gateway 记录的 infra-secret-rv 与当前 Secret 版本不一致",
                mode: "local",
                state: (() => {
                    const s = makeConsistentDeployedState({ project: "rv-drift", deployMode: "local" });
                    s.deployments["rv-drift-core/gateway"].infraSecretRv = "999-888";
                    return s;
                })(),
                project: "rv-drift",
                expect: /infra-secret-rv.*不一致/,
            },
            {
                name: "全新空集群直接启动 external-local",
                mode: "external-local",
                state: {},
                project: "brand-ext",
                expect: /首次外部依赖安装.*setup-ui\.sh/,
            },
        ];

        for (const bc of badDirectCases) {
            const d = path.join(tmpDir, `bad-${bc.project}`);
            const fxb = createStatefulKubectlFixture(d, bc.state);
            const ef = path.join(d, ".env");
            fs.writeFileSync(ef, `APP_PROJECT=${bc.project}\nDEPLOY_MODE=${bc.mode}\n`, "utf8");
            let err = null;
            try {
                execFileSync("sh", ["server/start.sh"], {
                    cwd: REPO_ROOT,
                    env: cleanEnv({
                        PATH: `${fxb.binDir}:${process.env.PATH}`,
                        DEPLOY_ENV_FILE: ef,
                        SKYNET_DEPLOY_LOCK_DIR: path.join(d, "locks"),
                        SKIP_BUILD: "1",
                    }),
                    encoding: "utf8",
                    stdio: "pipe",
                });
            } catch (e) {
                err = e;
            }
            assert.ok(err, `${bc.name} 必须被拒绝`);
            assert.match(String(err.stderr || ""), bc.expect, `${bc.name} 错误信息不匹配`);
            assert.equal(fs.existsSync(path.join(fxb.logDir, "apply_count")), false, `${bc.name} 不得写入集群`);
        }
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("真实 server/start.sh 精确端口渲染：防 18788/28788 串台、支持三默认端口互换、保护外网域名且覆盖两套 Kustomize overlay", () => {
    const cases = [
        {
            name: "local 模式：Web=28788、Gateway=18788、镜像入口=28790 且 PUBLIC_ORIGIN 含项目名和 18788",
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
            name: "external-local 模式（完整一致已部署现场）：自定义镜像入口端口 28790 与外网入口精确渲染且无内置 StatefulSet",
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
            initialState: makeConsistentDeployedState({
                project: "ext-alpha",
                deployMode: "external-local",
                webPort: 28788,
                gatewayPort: 28787,
                giteaPort: 28790,
            }),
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
            const fx = createStatefulKubectlFixture(tmpDir, tc.initialState || {});
            const envFile = path.join(tmpDir, ".deploy.env");
            fs.writeFileSync(envFile, `${tc.fileLines.join("\n")}\n`, "utf8");

            execFileSync("sh", ["server/start.sh"], {
                cwd: REPO_ROOT,
                env: cleanEnv({
                    PATH: `${fx.binDir}:${process.env.PATH}`,
                    DEPLOY_ENV_FILE: envFile,
                    SKYNET_DEPLOY_LOCK_DIR: path.join(tmpDir, "locks"),
                    SKIP_BUILD: "1",
                }),
                encoding: "utf8",
            });

            const manifest = findMainRenderedManifest(fx.logDir);
            const docs = splitYamlDocs(manifest);
            // 清单 apply 中绝不应重复覆盖 Namespace
            assert.equal(
                docs.some((d) => d.kind === "Namespace"),
                false,
                `${tc.name}: apply 主清单不得包含 Namespace（仅允许首次 create）`,
            );

            const byKey = (kind, name) => {
                const found = docs.find((d) => d.kind === kind && d.name === name);
                assert.ok(found, `${tc.name}: 缺少清单对象 ${kind}/${name}`);
                return found;
            };

            const leCm = byKey("ConfigMap", "local-entry-nginx");
            assert.ok(leCm.raw.includes(`listen 127.0.0.1:${tc.expected.webPort};`));
            assert.ok(leCm.raw.includes(`listen 127.0.0.1:${tc.expected.gatewayPort};`));
            assert.ok(leCm.raw.includes(`listen 127.0.0.1:${tc.expected.giteaPort};`));
            assert.ok(leCm.raw.includes(`web-client.${tc.expected.coreNs}.svc.cluster.local:${tc.expected.webPort}`));
            assert.ok(leCm.raw.includes(`gateway.${tc.expected.coreNs}.svc.cluster.local:18787`));
            assert.ok(leCm.raw.includes(`gitea.${tc.expected.coreNs}.svc.cluster.local:3000`));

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
                new RegExp(`- name: PUBLIC_ORIGIN\\n\\s+value: "${tc.expected.publicOrigin.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}"`),
            );
            assert.match(webDeploy.raw, new RegExp(`- name: REAL_IP_HEADER\\n\\s+value: "${tc.expected.realIpHeader}"`));

            const gwSvc = byKey("Service", "gateway");
            assert.match(gwSvc.raw, /port: 18787\b/);
            const acDeploy = byKey("Deployment", "app-center");
            assert.match(acDeploy.raw, new RegExp(`- name: WEB_ENTRY_PORT\\n\\s+value: "${tc.expected.webPort}"`));

            assert.equal(docs.some((d) => d.kind === "StatefulSet" && d.name === "mongodb"), tc.deployMode === "local");
            assert.equal(docs.some((d) => d.kind === "StatefulSet" && d.name === "gitea"), tc.deployMode === "local");

            const ctrlOut = execFileSync("sh", ["server/control.sh", "status"], {
                cwd: REPO_ROOT,
                env: cleanEnv({
                    PATH: `${fx.binDir}:${process.env.PATH}`,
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
            const fx = createStatefulKubectlFixture(tmpDir);
            const envFile = path.join(tmpDir, ".deploy.env");
            fs.writeFileSync(envFile, tc.fileText, "utf8");

            for (const script of ["server/start.sh", "server/control.sh", "server/setup-ui.sh"]) {
                let err = null;
                try {
                    execFileSync("sh", [script], {
                        cwd: REPO_ROOT,
                        env: cleanEnv({
                            PATH: `${fx.binDir}:${process.env.PATH}`,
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
            assert.equal(fs.existsSync(path.join(fx.logDir, "apply_count")), false, `${tc.name} 不得写入集群`);
        } finally {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        }
    }
});

test("本机项目互斥锁：拒绝同项目重复启动、允许不同项目并行、子进程校验令牌复用且拒绝伪造，setup-ui.sh 拒绝旧 SETUP_UI_PORT", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-deploy-lock-"));
    const lockDir = path.join(tmpDir, "locks");
    try {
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

        const acqA = execFileSync(
            "sh",
            ["server/deploy/deploy-lock.sh", "--acquire", "proj-a", "setup-ui", "proj-a-core", "proj-a-apps", "ctx-default", "28788"],
            {
                cwd: REPO_ROOT,
                env: cleanEnv({ SKYNET_DEPLOY_LOCK_DIR: lockDir, SKYNET_DEPLOY_LOCK_OWNER_PID: String(process.pid) }),
                encoding: "utf8",
            },
        );
        const lockPathA = /LOCK_PATH=(.+)/.exec(acqA)?.[1]?.trim();
        const lockTokenA = /LOCK_TOKEN=(.+)/.exec(acqA)?.[1]?.trim();
        assert.ok(lockPathA && lockTokenA);

        const ownerInfo = fs.readFileSync(path.join(lockPathA, "owner.info"), "utf8");
        assert.ok(!ownerInfo.includes(lockTokenA));
        assert.ok(ownerInfo.includes(`PID=${process.pid}`));

        let dupErr = null;
        try {
            execFileSync(
                "sh",
                ["server/deploy/deploy-lock.sh", "--acquire", "proj-a", "start.sh", "proj-a-core", "proj-a-apps", "ctx-default", "28788"],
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
        assert.ok(dupErr);
        assert.match(String(dupErr.stderr || ""), /正在运行.*不会自动抢锁/);
        assert.ok(!String(dupErr.stderr || "").includes(lockTokenA));

        const acqB = execFileSync(
            "sh",
            ["server/deploy/deploy-lock.sh", "--acquire", "proj-b", "setup-ui", "proj-b-core", "proj-b-apps", "ctx-default", "29788"],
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

        const fx = createStatefulKubectlFixture(tmpDir);
        const envFile = path.join(tmpDir, "proj-a.env");
        fs.writeFileSync(envFile, "DEPLOY_MODE=local\nAPP_PROJECT=proj-a\nWEB_CLIENT_PORT=28788\nGATEWAY_PORT=28787\nGITEA_REGISTRY_ENTRY_PORT=28790\n", "utf8");
        let forgedErr = null;
        try {
            execFileSync("sh", ["server/start.sh"], {
                cwd: REPO_ROOT,
                env: cleanEnv({
                    PATH: `${fx.binDir}:${process.env.PATH}`,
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
        assert.ok(forgedErr);
        assert.match(String(forgedErr.stderr || ""), /令牌不匹配/);
        assert.equal(fs.existsSync(path.join(fx.logDir, "apply_count")), false);

        execFileSync("sh", ["server/start.sh"], {
            cwd: REPO_ROOT,
            env: cleanEnv({
                PATH: `${fx.binDir}:${process.env.PATH}`,
                DEPLOY_ENV_FILE: envFile,
                SKYNET_DEPLOY_LOCK_DIR: lockDir,
                SKYNET_DEPLOY_LOCK_TOKEN: lockTokenA,
                SKIP_BUILD: "1",
            }),
            encoding: "utf8",
        });
        assert.equal(fs.existsSync(lockPathA), true);

        execFileSync("sh", ["server/deploy/deploy-lock.sh", "--release", lockPathA, lockTokenA], {
            cwd: REPO_ROOT,
            env: cleanEnv({ SKYNET_DEPLOY_LOCK_DIR: lockDir }),
        });
        assert.equal(fs.existsSync(lockPathA), false);
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("真实 server/start.sh 双阶段父子管道协调：先准备清单再写入、核对 PROCEED_WRITE 回执、先交接端口再应用 local-entry", async () => {
    const runStartWithHandshake = async ({ onSignal, timeoutSec = "15", initialState = {} }) => {
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-handshake-"));
        try {
            const fx = createStatefulKubectlFixture(tmpDir, initialState);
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
                    PATH: `${fx.binDir}:${process.env.PATH}`,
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
                    const applyCountNow = fs.existsSync(path.join(fx.logDir, "apply_count"))
                        ? Number(fs.readFileSync(path.join(fx.logDir, "apply_count"), "utf8").trim())
                        : 0;
                    let appliedText = "";
                    for (let i = 1; i <= applyCountNow; i += 1) {
                        appliedText += fs.readFileSync(path.join(fx.logDir, `apply_${i}.yaml`), "utf8");
                    }
                    signals.push({ sig, applyCountNow, hasLocalEntry: appliedText.includes("name: local-entry") });
                    onSignal(sig, child, { applyCountNow, appliedText, fx });
                }
            });
            const code = await new Promise((resolve) => child.on("close", resolve));
            const finalApplyCount = fs.existsSync(path.join(fx.logDir, "apply_count"))
                ? Number(fs.readFileSync(path.join(fx.logDir, "apply_count"), "utf8").trim())
                : 0;
            let finalAppliedText = "";
            for (let i = 1; i <= finalApplyCount; i += 1) {
                finalAppliedText += fs.readFileSync(path.join(fx.logDir, `apply_${i}.yaml`), "utf8");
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

    const okRes = await runStartWithHandshake({
        onSignal: (sig, child) => {
            if (sig === "READY_FOR_WRITE") {
                child.stdio[4].write(`PROCEED_WRITE ${JSON.stringify({ clusterUid: "uid-cluster-default", cleanupBuiltin: false })}\n`);
            }
            if (sig === "READY_FOR_HANDOFF") child.stdio[4].write("PROCEED_HANDOFF\n");
        },
    });
    assert.equal(okRes.code, 0, okRes.stderr);
    assert.deepEqual(
        okRes.signals.map((s) => s.sig),
        ["READY_FOR_WRITE", "READY_FOR_HANDOFF"],
    );
    assert.equal(okRes.signals[0].applyCountNow, 0);
    assert.equal(okRes.signals[1].hasLocalEntry, false);
    assert.equal(okRes.finalHasLocalEntry, true);

    const eofRes = await runStartWithHandshake({
        onSignal: (sig, child) => {
            if (sig === "READY_FOR_WRITE") child.stdio[4].end();
        },
    });
    assert.notEqual(eofRes.code, 0);
    assert.equal(eofRes.finalApplyCount, 0);
    assert.match(eofRes.stderr, /父进程已断开/);

    const abortRes = await runStartWithHandshake({
        onSignal: (sig, child) => {
            if (sig === "READY_FOR_WRITE") child.stdio[4].write("PROCEED_WRITE\n");
            if (sig === "READY_FOR_HANDOFF") child.stdio[4].write("ABORT\n");
        },
    });
    assert.notEqual(abortRes.code, 0);
    assert.equal(abortRes.finalHasLocalEntry, false);
    assert.match(abortRes.stderr, /中止或信号无效/);

    const timeoutRes = await runStartWithHandshake({
        timeoutSec: "1",
        onSignal: () => {},
    });
    assert.notEqual(timeoutRes.code, 0);
    assert.equal(timeoutRes.finalApplyCount, 0);
    assert.match(timeoutRes.stderr, /超时/);

    const startSrc = fs.readFileSync(path.join(REPO_ROOT, "server/start.sh"), "utf8");
    assert.equal(/BUILD_NETWORK=none[ \t]+run_clean_fds\b/.test(startSrc), false);
});

test("任务2（修复）：跨 TMPDIR 锁路径稳定、control.sh 变更命令共享互斥锁而 status 只读可用、锁释放失败报错与真实进程组清理", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-task2-lock-"));
    const uniqueProj = `t2-${Math.random().toString(16).slice(2, 10)}`;
    let defaultLockPath = "";
    let defaultLockToken = "";
    try {
        // 1. 不设 SKYNET_DEPLOY_LOCK_DIR 时，不同 TMPDIR 的两个终端命中同一 /tmp/skynet-deploy-locks-<uid> 锁目录
        const tmpA = path.join(tmpDir, "tmp-a");
        const tmpB = path.join(tmpDir, "tmp-b");
        fs.mkdirSync(tmpA, { recursive: true });
        fs.mkdirSync(tmpB, { recursive: true });
        const acqDefault = execFileSync(
            "sh",
            ["server/deploy/deploy-lock.sh", "--acquire", uniqueProj, "setup-ui", `${uniqueProj}-core`, `${uniqueProj}-apps`, "ctx-default", "28788"],
            { cwd: REPO_ROOT, env: cleanEnv({ TMPDIR: tmpA }), encoding: "utf8" },
        );
        defaultLockPath = /LOCK_PATH=(.+)/.exec(acqDefault)?.[1]?.trim() || "";
        defaultLockToken = /LOCK_TOKEN=(.+)/.exec(acqDefault)?.[1]?.trim() || "";
        assert.ok(defaultLockPath.startsWith("/tmp/skynet-deploy-locks-"), `默认锁应位于 /tmp/skynet-deploy-locks-<uid>：${defaultLockPath}`);
        assert.throws(
            () =>
                execFileSync(
                    "sh",
                    ["server/deploy/deploy-lock.sh", "--acquire", uniqueProj, "start.sh"],
                    { cwd: REPO_ROOT, env: cleanEnv({ TMPDIR: tmpB }), encoding: "utf8", stdio: "pipe" },
                ),
            /已有部署或安装向导正在运行/,
        );

        // 2. 错误令牌释放必须报错返回非零，且绝不删除他人持有的锁
        const badRelease = await releaseHostDeployLock(
            { lockPath: defaultLockPath, token: "wrong-token-1234" },
            cleanEnv({ TMPDIR: tmpB }),
        );
        assert.equal(badRelease.ok, false);
        assert.match(badRelease.error, /令牌与当前持有者不匹配/);
        assert.equal(fs.existsSync(defaultLockPath), true, "错误令牌不得删除已有锁");

        // 3. control.sh stop / force-stop / hotfix 与向导共享互斥锁且忽略环境伪造令牌，而 status 保持只读可用
        const fx = createStatefulKubectlFixture(
            tmpDir,
            makeConsistentDeployedState({ project: uniqueProj }),
        );
        const envFile = path.join(tmpDir, `${uniqueProj}.env`);
        fs.writeFileSync(
            envFile,
            `DEPLOY_MODE=local\nAPP_PROJECT=${uniqueProj}\nKUBE_CONTEXT=ctx-default\nDEPLOY_CLUSTER_UID=uid-cluster-default\n`,
            "utf8",
        );
        for (const action of ["stop", "force-stop", "hotfix"]) {
            assert.throws(
                () =>
                    execFileSync("sh", ["server/control.sh", action], {
                        cwd: REPO_ROOT,
                        env: cleanEnv({
                            PATH: `${fx.binDir}:${process.env.PATH}`,
                            TMPDIR: tmpB,
                            DEPLOY_ENV_FILE: envFile,
                            // 即使故意传入正确令牌，control.sh 也绝不复用向导锁
                            SKYNET_DEPLOY_LOCK_TOKEN: defaultLockToken,
                        }),
                        encoding: "utf8",
                        stdio: "pipe",
                    }),
                /已有部署或安装向导正在运行/,
                `control.sh ${action} 必须与运行中向导互斥`,
            );
        }
        const statusOut = execFileSync("sh", ["server/control.sh", "status"], {
            cwd: REPO_ROOT,
            env: cleanEnv({
                PATH: `${fx.binDir}:${process.env.PATH}`,
                TMPDIR: tmpB,
                DEPLOY_ENV_FILE: envFile,
            }),
            encoding: "utf8",
        });
        assert.match(statusOut, /STATUS_TARGET/, "持锁期间 control.sh status 必须保持只读可用");

        // 释放默认锁后，control.sh stop 可正常获得并在退出时自动释放锁
        const okRelease = await releaseHostDeployLock(
            { lockPath: defaultLockPath, token: defaultLockToken },
            cleanEnv({ TMPDIR: tmpA }),
        );
        assert.equal(okRelease.ok, true);
        assert.equal(fs.existsSync(defaultLockPath), false);
        defaultLockPath = "";

        execFileSync("sh", ["server/control.sh", "stop"], {
            cwd: REPO_ROOT,
            env: cleanEnv({
                PATH: `${fx.binDir}:${process.env.PATH}`,
                TMPDIR: tmpB,
                DEPLOY_ENV_FILE: envFile,
            }),
            encoding: "utf8",
        });
        const expectedLock = path.join(
            `/tmp/skynet-deploy-locks-${process.getuid()}`,
            `skynet-deploy-lock-${uniqueProj}.lock`,
        );
        assert.equal(fs.existsSync(expectedLock), false, "control.sh stop 结束后必须释放项目锁");

        // 4. 真实独立进程组（detached: true）下，terminateChildProcess 同时终止父脚本与派生孙进程并核实退出
        const grandPidFile = path.join(tmpDir, "grandchild.pid");
        const detachedChild = spawn(
            "sh",
            [
                "-c",
                `trap '' TERM; sleep 60 & echo $! > ${JSON.stringify(grandPidFile)}; wait`,
            ],
            {
                cwd: REPO_ROOT,
                detached: true,
                stdio: ["ignore", "pipe", "pipe"],
            },
        );
        const waitStart = Date.now();
        while (!fs.existsSync(grandPidFile) || !fs.readFileSync(grandPidFile, "utf8").trim()) {
            if (Date.now() - waitStart > 5_000) throw new Error("等待孙进程 PID 写入超时");
            await new Promise((r) => setTimeout(r, 30));
        }
        const grandPid = Number(fs.readFileSync(grandPidFile, "utf8").trim());
        assert.ok(Number.isInteger(grandPid) && grandPid > 0);
        // 确认孙进程正在运行
        process.kill(grandPid, 0);

        // 父脚本忽略了 SIGTERM，terminateChildProcess 应在短暂等待后升级 SIGKILL 杀掉整组并核实退出
        const termRes = await terminateChildProcess(detachedChild, {
            termTimeoutMs: 250,
            killTimeoutMs: 2_000,
        });
        assert.equal(termRes.stopped, true, `整组应已确认停止：${termRes.error}`);
        assert.throws(() => process.kill(detachedChild.pid, 0), { code: "ESRCH" });
        assert.throws(() => process.kill(grandPid, 0), { code: "ESRCH" }, "派生孙进程必须随进程组一并终止");
    } finally {
        if (defaultLockPath && defaultLockToken) {
            await releaseHostDeployLock({ lockPath: defaultLockPath, token: defaultLockToken }).catch(() => {});
        }
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});

test("任务3（修复）：start.sh 存在孤立内置备份或孤立 Gitea 卷但缺活动 Secret 时绝不自动生成新密码", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skynet-task3-start-"));
    try {
        // 1. 存在孤立 Gitea 备份 Secret（无活动 skynet-gitea-admin）→ 禁止自动生成新密码
        const stateWithBackup = {
            namespaces: {
                "t3-core": { uid: "uid-c", labels: { "skynet.io/project": "t3", "skynet.io/plane": "core" } },
                "t3-apps": { uid: "uid-a", labels: { "skynet.io/project": "t3", "skynet.io/plane": "apps", "pod-security.kubernetes.io/enforce": "baseline" } },
            },
            secrets: {
                "t3-core/skynet-gitea-admin-builtin-backup": { rv: "5", data: { url: "http://gitea.t3-core.svc:3000", password: "old" } },
            },
        };
        const fx = createStatefulKubectlFixture(tmpDir, stateWithBackup);
        const envFile = path.join(tmpDir, "t3.env");
        fs.writeFileSync(envFile, "DEPLOY_MODE=local\nAPP_PROJECT=t3\nKUBE_CONTEXT=ctx-default\nDEPLOY_CLUSTER_UID=uid-cluster-default\n", "utf8");
        assert.throws(
            () =>
                execFileSync("sh", ["server/start.sh"], {
                    cwd: REPO_ROOT,
                    env: cleanEnv({
                        PATH: `${fx.binDir}:${process.env.PATH}`,
                        DEPLOY_ENV_FILE: envFile,
                        SKYNET_DEPLOY_LOCK_DIR: path.join(tmpDir, "locks"),
                        SKIP_BUILD: "1",
                    }),
                    encoding: "utf8",
                    stdio: "pipe",
                }),
            /存在.*backup|历史痕迹|半写|setup-ui/,
            "存在孤立备份 Secret 时直启必须拦截",
        );
        const afterState = fx.readState();
        assert.equal(afterState.secrets["t3-core/skynet-gitea-admin"], undefined, "拦截时绝不得生成新 Gitea Secret");
        assert.equal(afterState.secrets["t3-core/skynet-mongo-config"], undefined, "拦截时绝不得生成新 Mongo Secret");
    } finally {
        fs.rmSync(tmpDir, { recursive: true, force: true });
    }
});
