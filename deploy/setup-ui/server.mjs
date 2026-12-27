import crypto from "node:crypto";
import { execFile, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
    buildMongoProbeScript,
    buildSyncGiteaCredsScript,
    checkK3sRegistryMirror,
    computeGiteaTargetFingerprint,
    computeMongoTargetFingerprint,
    computePortDiff,
    computeReviewedStateDigest,
    computeSubmittedInputDigest,
    computeTargetIdentity,
    evaluateRerunGuard,
    generateMongoProbeName,
    parseDeployEnvStrict,
    parseMongoProbeOutput,
    renderDeployEnv,
    resolveEffectiveDeployConfig,
    sanitizeCleanupWarnings,
    sanitizeDiagnosticText,
    testExternalGitea,
    validateGiteaStepInput,
    validateMongoStepInput,
    validateSetupInput,
} from "./wizard-core.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../..");
const INDEX_HTML_PATH = path.join(__dirname, "index.html");
const MAX_BODY_BYTES = 128 * 1024;

function execFileAsync(cmd, args, opts = {}) {
    return new Promise((resolve, reject) => {
        const child = execFile(
            cmd,
            args,
            {
                cwd: opts.cwd ?? REPO_ROOT,
                env: opts.env ?? process.env,
                timeout: opts.timeoutMs ?? 60_000,
                maxBuffer: 8 * 1024 * 1024,
            },
            (err, stdout, stderr) => {
                if (err) {
                    const e = new Error(
                        (stderr || stdout || err.message || "").trim() ||
                            `${cmd} 执行失败`,
                    );
                    e.code = err.code;
                    e.stdout = stdout;
                    e.stderr = stderr;
                    reject(e);
                    return;
                }
                resolve({ stdout: String(stdout ?? ""), stderr: String(stderr ?? "") });
            },
        );
        if (opts.input !== undefined && child.stdin) {
            child.stdin.end(opts.input);
        }
    });
}

function maskUser(val) {
    const s = String(val ?? "").trim();
    if (!s) return "";
    if (s.length <= 2) return `${s[0]}*`;
    if (s.length <= 4) return `${s[0]}***`;
    return `${s.slice(0, 2)}***${s.slice(-2)}`;
}

function decodeSecretData(secretObj) {
    const out = {};
    const data = secretObj?.data ?? {};
    for (const [k, v] of Object.entries(data)) {
        if (typeof v === "string") {
            out[k] = Buffer.from(v, "base64").toString("utf8").replace(/[\r\n]+$/, "");
        }
    }
    return out;
}

export function createK8sAdapter(options = {}) {
    const baseEnv = options.env ?? process.env;
    const rawEnvFile =
        options.deployEnvFile ??
        (Object.prototype.hasOwnProperty.call(baseEnv, "DEPLOY_ENV_FILE") &&
        baseEnv.DEPLOY_ENV_FILE !== undefined
            ? baseEnv.DEPLOY_ENV_FILE
            : "server/.deploy.env");
    if (!rawEnvFile) {
        throw new Error("DEPLOY_ENV_FILE 不能为空（来源：环境变量）");
    }
    const envFilePath = path.resolve(REPO_ROOT, rawEnvFile);

    const resolveEffectiveConfig = () => {
        const exists = fs.existsSync(envFilePath);
        if (exists && !fs.statSync(envFilePath).isFile()) {
            throw new Error(`部署配置路径不是普通文件：${rawEnvFile}`);
        }
        const fileText = exists ? fs.readFileSync(envFilePath, "utf8") : "";
        const fileHash = exists
            ? crypto.createHash("sha256").update(fileText).digest("hex")
            : "missing";
        const overrideEnv = { ...baseEnv };
        if (options.appProject !== undefined) overrideEnv.APP_PROJECT = options.appProject;
        if (options.coreNamespace !== undefined) overrideEnv.CORE_NAMESPACE = options.coreNamespace;
        if (options.appsNamespace !== undefined) overrideEnv.APPS_NAMESPACE = options.appsNamespace;
        if (options.kubeContext !== undefined) overrideEnv.KUBE_CONTEXT = options.kubeContext;
        const resolved = resolveEffectiveDeployConfig({
            env: overrideEnv,
            filePath: rawEnvFile,
            fileText,
            fileExists: exists,
        });
        return { ...resolved, fileHash };
    };

    const getKubeContext = () => {
        if (options.kubeContext !== undefined) return options.kubeContext;
        try {
            return resolveEffectiveConfig().values.KUBE_CONTEXT || "";
        } catch {
            return baseEnv.KUBE_CONTEXT ?? "";
        }
    };

    const kctl =
        typeof options.kctl === "function"
            ? options.kctl
            : (args, opts = {}) => {
                  const ctx = getKubeContext();
                  const fullArgs = ctx ? ["--context", ctx, ...args] : args;
                  return execFileAsync("kubectl", fullArgs, opts);
              };

    const resolveProject = async () => {
        const effective = resolveEffectiveConfig();
        return {
            project: effective.values.APP_PROJECT,
            coreNs: effective.values.CORE_NAMESPACE,
            appsNs: effective.values.APPS_NAMESPACE,
            kubeContext: effective.values.KUBE_CONTEXT,
            effective,
        };
    };

    const checkNodePidsLimit = async () => {
        const { stdout } = await kctl([
            "get",
            "nodes",
            "-o",
            "jsonpath={.items[*].metadata.name}",
        ]);
        const nodeNames = stdout.trim().split(/\s+/).filter(Boolean);
        if (nodeNames.length === 0) {
            return { ok: false, nodes: [], error: "找不到可用的 Kubernetes 节点" };
        }
        const nodes = [];
        for (const name of nodeNames) {
            try {
                const raw = await kctl([
                    "get",
                    "--raw",
                    `/api/v1/nodes/${name}/proxy/configz`,
                ]);
                const m = /"podPidsLimit":(-?\d+)/.exec(raw.stdout);
                const limit = m ? Number(m[1]) : -1;
                nodes.push({ name, podPidsLimit: limit, ok: limit > 0 });
            } catch (err) {
                nodes.push({
                    name,
                    podPidsLimit: -1,
                    ok: false,
                    error: err instanceof Error ? err.message : String(err),
                });
            }
        }
        return {
            ok: nodes.every((n) => n.ok),
            nodes,
        };
    };

    const ensureCoreNamespace = async (project, coreNs) => {
        const manifest = JSON.stringify({
            apiVersion: "v1",
            kind: "Namespace",
            metadata: {
                name: coreNs,
                labels: {
                    "skynet.io/project": project,
                    "skynet.io/plane": "core",
                },
            },
        });
        await kctl(["apply", "-f", "-"], { input: manifest });
    };

    const readSecret = async (ns, name) => {
        const { stdout } = await kctl([
            "-n",
            ns,
            "get",
            "secret",
            name,
            "--ignore-not-found",
            "-o",
            "json",
        ]);
        const trimmed = stdout.trim();
        if (!trimmed) {
            return null;
        }
        return decodeSecretData(JSON.parse(trimmed));
    };

    const applySecret = async (ns, name, project, stringData) => {
        const manifest = JSON.stringify({
            apiVersion: "v1",
            kind: "Secret",
            metadata: {
                name,
                namespace: ns,
                labels: { "skynet.io/project": project },
            },
            type: "Opaque",
            stringData,
        });
        await kctl(["apply", "-f", "-"], { input: manifest });
    };

    const deleteSecret = async (ns, name) => {
        await kctl(["-n", ns, "delete", "secret", name, "--ignore-not-found"]);
    };

    const hasBuiltinMongoPvc = async (ns) => {
        const { stdout } = await kctl([
            "-n",
            ns,
            "get",
            "pvc",
            "-l",
            "skynet.io/component=mongodb",
            "--ignore-not-found",
            "-o",
            "name",
        ]);
        return stdout.trim().length > 0;
    };

    const runEphemeralMongoPod = async ({ project, coreNs, script, envMap, timeoutSec = 90 }) => {
        await ensureCoreNamespace(project, coreNs);
        const podName = `skynet-mongo-probe-${crypto.randomBytes(6).toString("hex")}`;
        const envList = Object.entries(envMap).map(([name, value]) => ({
            name,
            value: String(value ?? ""),
        }));
        const podManifest = JSON.stringify({
            apiVersion: "v1",
            kind: "Pod",
            metadata: {
                name: podName,
                namespace: coreNs,
                labels: {
                    "skynet.io/project": project,
                    "skynet.io/setup-probe": "true",
                },
            },
            spec: {
                restartPolicy: "Never",
                automountServiceAccountToken: false,
                securityContext: {
                    runAsNonRoot: true,
                    runAsUser: 999,
                    seccompProfile: { type: "RuntimeDefault" },
                },
                containers: [
                    {
                        name: "probe",
                        image: "mongo:8.0",
                        imagePullPolicy: "IfNotPresent",
                        command: ["mongosh", "--nodb", "--quiet", "--norc", "--eval", script],
                        env: [
                            { name: "HOME", value: "/tmp" },
                            ...envList,
                        ],
                        securityContext: {
                            allowPrivilegeEscalation: false,
                            capabilities: { drop: ["ALL"] },
                        },
                        resources: {
                            requests: { cpu: "50m", memory: "128Mi" },
                            limits: { cpu: "500m", memory: "512Mi" },
                        },
                    },
                ],
            },
        });

        const podCleanupWarnings = [];
        try {
            await kctl(["apply", "-f", "-"], { input: podManifest });
            const deadline = Date.now() + timeoutSec * 1000;
            let phase = "";
            while (Date.now() < deadline) {
                const { stdout } = await kctl([
                    "-n",
                    coreNs,
                    "get",
                    "pod",
                    podName,
                    "-o",
                    "jsonpath={.status.phase}",
                ]);
                phase = stdout.trim();
                if (phase === "Succeeded" || phase === "Failed") break;
                await new Promise((r) => setTimeout(r, 800));
            }
            if (phase !== "Succeeded" && phase !== "Failed") {
                throw new Error(`临时 MongoDB 探测 Pod 超时（阶段=${phase || "未知"}）`);
            }
            const { stdout: logs } = await kctl(["-n", coreNs, "logs", podName]).catch((err) => ({
                stdout: err.stdout || "",
            }));
            const parsed = parseMongoProbeOutput(logs);
            return { parsed, podCleanupWarnings };
        } finally {
            try {
                await kctl([
                    "-n",
                    coreNs,
                    "delete",
                    "pod",
                    podName,
                    "--ignore-not-found",
                    "--wait=true",
                    "--timeout=30s",
                ]);
            } catch (err) {
                podCleanupWarnings.push({
                    kind: "pod",
                    namespace: coreNs,
                    name: podName,
                    error: err instanceof Error ? err.message : String(err),
                });
            }
        }
    };

    const probeMongo = async ({ project, coreNs, mongo, mode = "full" }) => {
        const probeName = generateMongoProbeName();
        const pwd1 = `SkynetProbe1_${crypto.randomBytes(12).toString("hex")}`;
        const pwd2 = `SkynetProbe2_${crypto.randomBytes(12).toString("hex")}`;
        const { parsed, podCleanupWarnings } = await runEphemeralMongoPod({
            project,
            coreNs,
            script: buildMongoProbeScript(),
            envMap: {
                PROBE_HOST: mongo.host,
                PROBE_PORT: String(mongo.port || 27017),
                PROBE_AUTHDB: mongo.authdb || "admin",
                PROBE_DBNAME: mongo.name || "skynet_agent",
                PROBE_USER: mongo.username,
                PROBE_PASS: mongo.password,
                PROBE_USER_AUTHDB: "app_credentials",
                PROBE_NAME: probeName,
                PROBE_PWD1: pwd1,
                PROBE_PWD2: pwd2,
                PROBE_MODE: mode,
            },
        });
        parsed.cleanupWarnings = [
            ...(parsed.cleanupWarnings ?? []),
            ...podCleanupWarnings,
        ];
        return parsed;
    };

    const syncGiteaCredsToMongo = async ({ project, coreNs, mongo, gitea }) => {
        const { parsed, podCleanupWarnings } = await runEphemeralMongoPod({
            project,
            coreNs,
            script: buildSyncGiteaCredsScript(),
            envMap: {
                PROBE_HOST: mongo.host,
                PROBE_PORT: String(mongo.port || 27017),
                PROBE_AUTHDB: mongo.authdb || "admin",
                PROBE_DBNAME: mongo.name || "skynet_agent",
                PROBE_USER: mongo.username,
                PROBE_PASS: mongo.password,
                SYNC_GITEA_USER: gitea.username || "",
                SYNC_GITEA_PASS: gitea.password || "",
                SYNC_GITEA_TOKEN: gitea.token || "",
            },
        });
        if (!parsed.ok) {
            throw new Error(
                `向目标 MongoDB 同步外部 Gitea 管理员凭据失败：${parsed.error || "未知错误"}`,
            );
        }
        return { cleanupWarnings: podCleanupWarnings };
    };

    const readK3sMirrorConfig = async (registryHost, entryPort) => {
        const readFileSafe = (p) => {
            try {
                return fs.readFileSync(p, "utf8");
            } catch {
                return "";
            }
        };
        let registriesYaml = readFileSafe("/etc/rancher/k3s/registries.yaml");
        let certsHostsToml = readFileSafe(
            `/var/lib/rancher/k3s/agent/etc/containerd/certs.d/${registryHost}/hosts.toml`,
        );
        // macOS OrbStack 本机 k3s VM 兜底只读检测
        const kubeContext = getKubeContext();
        if (!registriesYaml && !certsHostsToml && process.platform === "darwin" && kubeContext) {
            try {
                const { stdout: ry } = await execFileAsync("orb", [
                    "-m",
                    kubeContext,
                    "-u",
                    "root",
                    "sh",
                    "-c",
                    "cat /etc/rancher/k3s/registries.yaml 2>/dev/null || true",
                ]);
                registriesYaml = ry;
                const { stdout: ct } = await execFileAsync("orb", [
                    "-m",
                    kubeContext,
                    "-u",
                    "root",
                    "sh",
                    "-c",
                    `cat /var/lib/rancher/k3s/agent/etc/containerd/certs.d/${registryHost}/hosts.toml 2>/dev/null || true`,
                ]);
                certsHostsToml = ct;
            } catch {
                // 忽略非 OrbStack 环境
            }
        }
        return checkK3sRegistryMirror({
            registriesYaml,
            certsHostsToml,
            registryHost,
            entryPort,
        });
    };

    const inspectExisting = async ({ project, coreNs, effective }) => {
        const eff = effective || resolveEffectiveConfig();
        const deployEnv = eff.fileValues || {};
        let mongoSec = null;
        let giteaSec = null;
        let builtinMongoBackup = null;
        let hasMongoPvc = false;
        let k8sReadFailed = false;
        let k8sReadError = "";
        try {
            mongoSec = await readSecret(coreNs, "skynet-mongo-config");
            giteaSec = await readSecret(coreNs, "skynet-gitea-admin");
            builtinMongoBackup = await readSecret(coreNs, "skynet-mongo-config-builtin-backup");
            hasMongoPvc = await hasBuiltinMongoPvc(coreNs);
        } catch (err) {
            k8sReadFailed = true;
            k8sReadError = sanitizeDiagnosticText(
                err instanceof Error ? err.message : String(err),
            );
        }
        // 仅依据集群真实存在的 Secret/PVC（或读取失败时的保守假设）判断是否存在既有部署；
        // 若集群确认无 Secret 且无内置 MongoDB 数据卷，即使上次首次安装中途失败遗留了 .deploy.env，仍按首次安装放行。
        const hasAnyConfig = Boolean(k8sReadFailed || mongoSec || giteaSec || hasMongoPvc);

        // 现状判定仅依据集群真实 Secret 与已有文件，不让环境变量指定的目标模式或端口冒充现状。
        const deployMode =
            mongoSec && mongoSec.host !== `mongodb.${coreNs}.svc`
                ? "external-local"
                : mongoSec
                  ? "local"
                  : deployEnv.DEPLOY_MODE || "local";
        const existingGatewayPort = Number(deployEnv.GATEWAY_PORT || 18787);
        const existingWebPort = Number(deployEnv.WEB_CLIENT_PORT || 18788);
        const existingGiteaPort = Number(deployEnv.GITEA_REGISTRY_ENTRY_PORT || 18790);

        let initialized = false;
        let hasBusinessApps = false;
        let businessAppCount = 0;
        let inspectWarning = "";
        let inspectFailed = false;
        let cleanupWarnings = [];

        if (k8sReadFailed) {
            inspectFailed = true;
            inspectWarning = `读取集群 Secret / PVC 状态失败，无法确认旧库状态：${k8sReadError}`;
        } else if (mongoSec && mongoSec.host && mongoSec.username && mongoSec.password) {
            try {
                const probe = await probeMongo({
                    project,
                    coreNs,
                    mongo: {
                        host: mongoSec.host,
                        port: Number(mongoSec.port || 27017),
                        authdb: mongoSec.authdb || "admin",
                        name: mongoSec.name || "skynet_agent",
                        username: mongoSec.username,
                        password: mongoSec.password,
                    },
                    mode: "inspect",
                });
                cleanupWarnings = sanitizeCleanupWarnings(probe.cleanupWarnings);
                if (probe.ok) {
                    initialized = Boolean(probe.hasBootstrap);
                    businessAppCount = Number(probe.businessAppCount || 0);
                    hasBusinessApps = Boolean(probe.hasBusinessApps || businessAppCount > 0);
                } else {
                    inspectFailed = true;
                    inspectWarning = sanitizeDiagnosticText(
                        probe.error || "未能探测现存数据库状态",
                    );
                }
            } catch (err) {
                inspectFailed = true;
                inspectWarning = sanitizeDiagnosticText(
                    err instanceof Error ? err.message : String(err),
                );
            }
        } else if (hasAnyConfig) {
            inspectFailed = true;
            inspectWarning = "检测到集群存在已有配置或内置 MongoDB 数据卷，但缺少完整 MongoDB Secret，无法确认旧库状态";
        }

        const splitCidrs = (raw) =>
            String(raw ?? "")
                .split(/[,\s]+/)
                .map((s) => s.trim())
                .filter(Boolean);

        return {
            hasAnyConfig,
            k8sReadFailed,
            deployMode,
            gatewayPort: existingGatewayPort,
            webClientPort: existingWebPort,
            giteaRegistryEntryPort: existingGiteaPort,
            initialized,
            inspectFailed,
            hasBusinessApps,
            businessAppCount,
            hasBuiltinMongoPvc: hasMongoPvc,
            builtinBackupAvailable: Boolean(builtinMongoBackup),
            builtinBackupInitialized: builtinMongoBackup?.was_initialized === "1",
            inspectWarning,
            cleanupWarnings,
            mongo: mongoSec
                ? {
                      host: mongoSec.host || "",
                      port: Number(mongoSec.port || 27017),
                      authdb: mongoSec.authdb || "admin",
                      name: mongoSec.name || "skynet_agent",
                      username: mongoSec.username || "",
                      usernameMasked: maskUser(mongoSec.username),
                      passwordConfigured: Boolean(mongoSec.password),
                      egressCidrs: splitCidrs(
                          mongoSec.egress_cidrs || deployEnv.MONGO_EGRESS_CIDRS,
                      ),
                  }
                : null,
            gitea: giteaSec
                ? {
                      url: giteaSec.url || "",
                      org: giteaSec.org || "skynet-apps",
                      registryHost: giteaSec.registry_host || "",
                      insecure:
                          giteaSec.insecure === "1" || giteaSec.insecure === "true",
                      username: giteaSec.username || "",
                      usernameMasked: maskUser(giteaSec.username),
                      passwordConfigured: Boolean(giteaSec.password),
                      tokenConfigured: Boolean(giteaSec.token),
                      egressCidrs: splitCidrs(
                          giteaSec.egress_cidrs || deployEnv.GITEA_EGRESS_CIDRS,
                      ),
                  }
                : null,
        };
    };

    const runLocalPullSelfTest = async ({ project, coreNs, appsNs, entryPort }) => {
        const registryHost = `gitea.${coreNs}.svc:3000`;
        const mirror = await readK3sMirrorConfig(registryHost, entryPort);
        const pullSec = await readSecret(appsNs, "skynet-apps-gitea-pull");
        if (!pullSec || !pullSec[".dockerconfigjson"]) {
            return {
                ok: false,
                mirror,
                message: `${appsNs}/skynet-apps-gitea-pull 拉镜 Secret 尚未就绪，请等待 App Center 初始化完成后重试`,
            };
        }
        if (!mirror.configured) {
            return {
                ok: false,
                mirror,
                message: `未检测到 k3s 节点配置 ${registryHost} -> 127.0.0.1:${entryPort} 镜像转发，请先按提示写入 /etc/rancher/k3s/registries.yaml 并重启 k3s`,
            };
        }

        // 在内置 Gitea 中推送一次性微小探测镜像并经 k3s + skynet-apps-gitea-pull 真实带鉴权拉起 Pod，测完立即清理。
        const probeTag = `probe-${crypto.randomBytes(4).toString("hex")}`;
        const probeRepo = "setup-pull-probe";
        const giteaSec = await readSecret(coreNs, "skynet-gitea-admin");
        const org = giteaSec?.org || "skynet-apps";
        const probeImage = `${registryHost}/${org}/${probeRepo}:${probeTag}`;
        const podName = `skynet-pull-check-${crypto.randomBytes(4).toString("hex")}`;

        let pushed = false;
        const cleanupWarnings = [];
        try {
            const { stdout: acPod } = await kctl([
                "-n",
                coreNs,
                "get",
                "pod",
                "-l",
                "skynet.io/component=app-center",
                "-o",
                "jsonpath={.items[0].metadata.name}",
            ]);
            const appCenterPod = acPod.trim();
            if (!appCenterPod) {
                throw new Error("未找到运行中的 app-center Pod");
            }

            // 用 app-center 内置 crane 推送一个极小空层测试镜像到内置 Gitea，验证完整带鉴权拉取链路。
            const pushScript = `
set -eu
AUTH_DIR=$(mktemp -d)
trap 'rm -rf "$AUTH_DIR"' EXIT
USER=$(cat /gitea-admin/username)
PASS=$(cat /gitea-admin/password)
dd if=/dev/zero of="$AUTH_DIR/empty.tar" bs=1024 count=1 2>/dev/null
DOCKER_CONFIG="$AUTH_DIR" crane auth login --insecure "${registryHost}" -u "$USER" -p "$PASS" >/dev/null
DOCKER_CONFIG="$AUTH_DIR" crane append --insecure --oci-empty-base --new_tag "${probeImage}" -f "$AUTH_DIR/empty.tar" >/dev/null
`;
            await kctl(["-n", coreNs, "exec", appCenterPod, "--", "sh", "-ec", pushScript]);
            pushed = true;

            const podManifest = JSON.stringify({
                apiVersion: "v1",
                kind: "Pod",
                metadata: {
                    name: podName,
                    namespace: appsNs,
                    labels: {
                        "skynet.io/project": project,
                        "skynet.io/setup-probe": "true",
                    },
                },
                spec: {
                    restartPolicy: "Never",
                    automountServiceAccountToken: false,
                    imagePullSecrets: [{ name: "skynet-apps-gitea-pull" }],
                    containers: [
                        {
                            name: "probe",
                            image: probeImage,
                            imagePullPolicy: "Always",
                            command: ["/nonexistent"],
                        },
                    ],
                },
            });
            await kctl(["apply", "-f", "-"], { input: podManifest });

            const deadline = Date.now() + 45_000;
            let pulled = false;
            let lastReason = "";
            while (Date.now() < deadline) {
                const { stdout: evOut } = await kctl([
                    "-n",
                    appsNs,
                    "get",
                    "events",
                    "--field-selector",
                    `involvedObject.name=${podName}`,
                    "-o",
                    "json",
                ]);
                const events = JSON.parse(evOut).items ?? [];
                for (const ev of events) {
                    if (ev.reason === "Pulled") {
                        pulled = true;
                        break;
                    }
                    if (ev.reason === "Failed" && /pull/i.test(ev.message || "")) {
                        lastReason = ev.message;
                    }
                }
                if (pulled) break;
                await new Promise((r) => setTimeout(r, 1000));
            }
            if (!pulled) {
                throw new Error(
                    lastReason || "等待节点经 skynet-apps-gitea-pull 拉取内置 Gitea 镜像超时",
                );
            }
            return {
                ok: true,
                mirror,
                message: `带鉴权拉镜自检通过：k3s 节点已成功凭只读拉镜 Secret 从 ${probeImage} 拉取私有 OCI 镜像`,
                cleanupWarnings,
            };
        } catch (err) {
            return {
                ok: false,
                mirror,
                message: `带鉴权拉镜自检失败：${sanitizeDiagnosticText(err instanceof Error ? err.message : String(err))}`,
                cleanupWarnings,
            };
        } finally {
            await kctl([
                "-n",
                appsNs,
                "delete",
                "pod",
                podName,
                "--ignore-not-found",
                "--wait=false",
            ]).catch((err) => {
                cleanupWarnings.push({
                    kind: "pod",
                    namespace: appsNs,
                    name: podName,
                    error: sanitizeDiagnosticText(
                        err instanceof Error ? err.message : String(err),
                    ),
                });
            });
            if (pushed && giteaSec?.url && giteaSec?.username && giteaSec?.password) {
                // 清理一次性探测 OCI 包，避免残留垃圾包。
                const cleanScript = `
set -eu
AUTH_DIR=$(mktemp -d)
trap 'rm -rf "$AUTH_DIR"' EXIT
USER=$(cat /gitea-admin/username)
PASS=$(cat /gitea-admin/password)
DOCKER_CONFIG="$AUTH_DIR" crane auth login --insecure "${registryHost}" -u "$USER" -p "$PASS" >/dev/null
DOCKER_CONFIG="$AUTH_DIR" crane delete --insecure "${probeImage}" >/dev/null
`;
                await kctl([
                    "-n",
                    coreNs,
                    "exec",
                    "deploy/app-center",
                    "--",
                    "sh",
                    "-ec",
                    cleanScript,
                ]).catch((err) => {
                    cleanupWarnings.push({
                        kind: "oci-image",
                        name: probeImage,
                        error: sanitizeDiagnosticText(
                            err instanceof Error ? err.message : String(err),
                        ),
                    });
                });
            }
        }
    };

    const writeDeployEnv = (target) => {
        const eff = resolveEffectiveConfig();
        if (eff.ignoreDeployEnv) {
            throw new Error(
                "已设置 IGNORE_DEPLOY_ENV=1，向导不会覆盖已有部署文件；请改用独立的 DEPLOY_ENV_FILE 路径或取消 IGNORE_DEPLOY_ENV 后重开",
            );
        }
        const existingEntries = fs.existsSync(envFilePath)
            ? parseDeployEnvStrict(fs.readFileSync(envFilePath, "utf8"), rawEnvFile).entries
            : [];
        const content = renderDeployEnv(target, existingEntries);
        const dir = path.dirname(envFilePath);
        fs.mkdirSync(dir, { recursive: true });
        const tmpPath = path.join(
            dir,
            `.${path.basename(envFilePath)}.tmp.${process.pid}.${crypto.randomBytes(6).toString("hex")}`,
        );
        let fd = null;
        try {
            fd = fs.openSync(tmpPath, "wx", 0o600);
            fs.writeFileSync(fd, content, "utf8");
            fs.fsyncSync(fd);
            fs.closeSync(fd);
            fd = null;
            fs.chmodSync(tmpPath, 0o600);
            fs.renameSync(tmpPath, envFilePath);
        } catch (err) {
            if (fd !== null) {
                try {
                    fs.closeSync(fd);
                } catch {}
            }
            try {
                if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
            } catch {}
            throw err;
        }
        return envFilePath;
    };

    const spawnStartScript = ({ project, coreNs, appsNs, skipBuild, target, effective }) => {
        const eff = effective || resolveEffectiveConfig();
        const childEnv = {
            ...baseEnv,
            APP_PROJECT: project,
            CORE_NAMESPACE: coreNs,
            APPS_NAMESPACE: appsNs,
            DEPLOY_ENV_FILE: envFilePath,
            IGNORE_DEPLOY_ENV: "0",
            SKIP_BUILD: skipBuild ? "1" : "0",
            LOCAL_ENTRY_CIDR: eff.values.LOCAL_ENTRY_CIDR,
            PUBLIC_ORIGIN: eff.values.PUBLIC_ORIGIN,
            REAL_IP_HEADER: eff.values.REAL_IP_HEADER,
            REGISTRY: eff.values.REGISTRY,
            LOCAL_REGISTRY_PUSH: eff.values.LOCAL_REGISTRY_PUSH,
        };
        if (eff.values.KUBE_CONTEXT) {
            childEnv.KUBE_CONTEXT = eff.values.KUBE_CONTEXT;
        }
        if (target) {
            childEnv.DEPLOY_MODE = target.deployMode;
            childEnv.GATEWAY_PORT = String(target.gatewayPort);
            childEnv.WEB_CLIENT_PORT = String(target.webClientPort);
            childEnv.GITEA_REGISTRY_ENTRY_PORT = String(target.giteaRegistryEntryPort);
            if (target.deployMode === "external-local") {
                childEnv.MONGO_EGRESS_CIDRS = target.mongo.egressCidrs.join(",");
                childEnv.GITEA_EGRESS_CIDRS = target.gitea.egressCidrs.join(",");
            } else {
                delete childEnv.MONGO_EGRESS_CIDRS;
                delete childEnv.GITEA_EGRESS_CIDRS;
            }
        }
        return spawn("sh", ["server/start.sh"], {
            cwd: REPO_ROOT,
            env: childEnv,
        });
    };

    return {
        envFilePath,
        resolveEffectiveConfig,
        resolveProject,
        checkNodePidsLimit,
        ensureCoreNamespace,
        readSecret,
        applySecret,
        deleteSecret,
        hasBuiltinMongoPvc,
        probeMongo,
        syncGiteaCredsToMongo,
        readK3sMirrorConfig,
        inspectExisting,
        runLocalPullSelfTest,
        writeDeployEnv,
        spawnStartScript,
    };
}

function readJsonBody(req) {
    return new Promise((resolve, reject) => {
        const chunks = [];
        let total = 0;
        req.on("data", (chunk) => {
            total += chunk.length;
            if (total > MAX_BODY_BYTES) {
                reject(new Error("请求体过大"));
                req.destroy();
                return;
            }
            chunks.push(chunk);
        });
        req.on("end", () => {
            const raw = Buffer.concat(chunks).toString("utf8").trim();
            if (!raw) {
                resolve({});
                return;
            }
            try {
                resolve(JSON.parse(raw));
            } catch {
                reject(new Error("请求体不是合法 JSON"));
            }
        });
        req.on("error", reject);
    });
}

function sendJson(res, status, data) {
    const body = JSON.stringify(data);
    res.writeHead(status, {
        "Content-Type": "application/json; charset=utf-8",
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
    });
    res.end(body);
}

function isLoopbackHost(hostHeader) {
    return /^(127\.0\.0\.1|localhost)(:\d+)?$/i.test(String(hostHeader ?? "").trim());
}

function verifyToken(expected, provided) {
    const a = Buffer.from(String(expected ?? ""), "utf8");
    const b = Buffer.from(String(provided ?? ""), "utf8");
    return a.length === b.length && a.length > 0 && crypto.timingSafeEqual(a, b);
}

export function createWizardServer(options = {}) {
    const token = options.token || crypto.randomBytes(32).toString("hex");
    const adapter = options.adapter || createK8sAdapter(options);
    const giteaTester = options.testGitea || testExternalGitea;
    const onShutdown = options.onShutdown || (() => {});
    let applying = false;
    let activeProbes = 0;
    const activeProbePromises = new Set();
    let cachedStatus = null;
    let inFlightStatus = null;
    const verifiedMongoProbes = new Map();
    const verifiedGiteaProbes = new Map();
    const reviewedSnapshots = new Map();

    const setBounded = (map, key, value, max = 16) => {
        if (map.has(key)) map.delete(key);
        map.set(key, value);
        while (map.size > max) {
            const firstKey = map.keys().next().value;
            map.delete(firstKey);
        }
    };

    const trackProbe = async (fn) => {
        activeProbes += 1;
        const p = (async () => fn())();
        activeProbePromises.add(p);
        try {
            return await p;
        } finally {
            activeProbePromises.delete(p);
            activeProbes -= 1;
        }
    };

    const waitActiveProbes = async () => {
        while (activeProbePromises.size > 0) {
            await Promise.allSettled([...activeProbePromises]);
        }
    };

    const buildEffectiveFallback = (existing) => ({
        values: {
            DEPLOY_MODE: existing?.deployMode || "local",
            GATEWAY_PORT: String(existing?.gatewayPort || 18787),
            WEB_CLIENT_PORT: String(existing?.webClientPort || 18788),
            GITEA_REGISTRY_ENTRY_PORT: String(existing?.giteaRegistryEntryPort || 18790),
            PUBLIC_ORIGIN: "",
            REAL_IP_HEADER: "X-Forwarded-For",
            LOCAL_ENTRY_CIDR: "10.42.0.1/32",
        },
        sources: {},
        lockedEnv: {},
        ignoreDeployEnv: false,
        fileHash: "none",
    });

    const sanitizeExistingForClient = (existing) => {
        if (!existing) return null;
        const {
            businessAppIds: _dropIds,
            mongo,
            gitea,
            cleanupWarnings,
            inspectWarning,
            ...rest
        } = existing;
        const businessAppCount = Number(rest.businessAppCount || 0);
        return {
            ...rest,
            hasBusinessApps: Boolean(rest.hasBusinessApps || businessAppCount > 0),
            businessAppCount,
            inspectWarning: sanitizeDiagnosticText(inspectWarning || ""),
            cleanupWarnings: sanitizeCleanupWarnings(cleanupWarnings),
            mongo: mongo
                ? {
                      host: mongo.host || "",
                      port: Number(mongo.port || 27017),
                      authdb: mongo.authdb || "admin",
                      name: mongo.name || "skynet_agent",
                      username: mongo.usernameMasked ?? maskUser(mongo.username),
                      passwordConfigured: Boolean(mongo.passwordConfigured || mongo.password),
                      egressCidrs: mongo.egressCidrs || [],
                  }
                : null,
            gitea: gitea
                ? {
                      url: gitea.url || "",
                      org: gitea.org || "skynet-apps",
                      registryHost: gitea.registryHost || "",
                      insecure: Boolean(gitea.insecure),
                      username: gitea.usernameMasked ?? maskUser(gitea.username),
                      passwordConfigured: Boolean(gitea.passwordConfigured || gitea.password),
                      tokenConfigured: Boolean(gitea.tokenConfigured || gitea.token),
                      egressCidrs: gitea.egressCidrs || [],
                  }
                : null,
        };
    };

    const sanitizeTargetForClient = (target) => ({
        ...target,
        mongo: target.mongo ? { ...target.mongo, password: "***" } : null,
        gitea: target.gitea
            ? {
                  ...target.gitea,
                  password: target.gitea.password ? "***" : "",
                  token: target.gitea.token ? "***" : "",
              }
            : null,
    });

    const buildStatusPayload = (entry) => {
        const { info, eff, pids, existing, mirror, targetIdentity } = entry;
        return {
            project: info.project,
            coreNamespace: info.coreNs,
            appsNamespace: info.appsNs,
            kubeContext: info.kubeContext || "",
            deployEnvFile: path.relative(REPO_ROOT, adapter.envFilePath),
            ignoreDeployEnv: Boolean(eff.ignoreDeployEnv),
            targetIdentity,
            webPortLocked: true,
            effectiveConfig: {
                deployMode: eff.values.DEPLOY_MODE,
                gatewayPort: Number(eff.values.GATEWAY_PORT),
                webClientPort: Number(eff.values.WEB_CLIENT_PORT),
                giteaRegistryEntryPort: Number(eff.values.GITEA_REGISTRY_ENTRY_PORT),
                publicOrigin: eff.values.PUBLIC_ORIGIN || "",
                realIpHeader: eff.values.REAL_IP_HEADER || "X-Forwarded-For",
                localEntryCidr: eff.values.LOCAL_ENTRY_CIDR || "10.42.0.1/32",
            },
            configSources: eff.sources,
            lockedEnvKeys: Object.keys(eff.lockedEnv || {}),
            pids,
            existing: sanitizeExistingForClient(existing),
            mirror,
            cleanupWarnings: sanitizeCleanupWarnings(existing.cleanupWarnings),
            applying,
        };
    };

    const loadLiveStatus = async (forceRefresh = false) => {
        if (!forceRefresh && cachedStatus) return cachedStatus;
        if (inFlightStatus) return inFlightStatus;
        const promise = trackProbe(async () => {
            const info = await adapter.resolveProject();
            const pids = await adapter.checkNodePidsLimit();
            const existing = await adapter.inspectExisting(info);
            const eff = info.effective || buildEffectiveFallback(existing);
            const deployEnvFileRel = path.relative(REPO_ROOT, adapter.envFilePath);
            const targetIdentity = computeTargetIdentity({
                project: info.project,
                coreNs: info.coreNs,
                appsNs: info.appsNs,
                kubeContext: info.kubeContext || "",
                deployEnvFile: deployEnvFileRel,
                lockedEnv: eff.lockedEnv || {},
            });
            const registryHost = `gitea.${info.coreNs}.svc:3000`;
            const mirror = await adapter.readK3sMirrorConfig(
                registryHost,
                Number(eff.values.GITEA_REGISTRY_ENTRY_PORT || existing.giteaRegistryEntryPort || 18790),
            );
            const entry = {
                info,
                eff,
                fileHash: eff.fileHash ?? "none",
                pids,
                existing,
                mirror,
                targetIdentity,
                fetchedAt: Date.now(),
            };
            cachedStatus = entry;
            if (forceRefresh) {
                reviewedSnapshots.clear();
            }
            return entry;
        });
        inFlightStatus = promise;
        try {
            return await promise;
        } finally {
            if (inFlightStatus === promise) inFlightStatus = null;
        }
    };

    const resolveBuiltinSwitchProbeLive = async (info, existing) => {
        if (!(existing.initialized || existing.inspectFailed) || existing.deployMode === "local") {
            return null;
        }
        const builtinBackup = await adapter.readSecret(
            info.coreNs,
            "skynet-mongo-config-builtin-backup",
        );
        const curMongo = await adapter.readSecret(info.coreNs, "skynet-mongo-config");
        const localMongoSec =
            builtinBackup ||
            (curMongo && curMongo.host === `mongodb.${info.coreNs}.svc` ? curMongo : null);
        if (!localMongoSec) return null;
        const liveProbe = await adapter
            .probeMongo({
                project: info.project,
                coreNs: info.coreNs,
                mongo: {
                    host: `mongodb.${info.coreNs}.svc`,
                    port: 27017,
                    authdb: "admin",
                    name: "skynet_agent",
                    username: localMongoSec.username || "root",
                    password: localMongoSec.password || "",
                },
                mode: "inspect",
            })
            .catch((err) => ({
                ok: false,
                error: sanitizeDiagnosticText(err instanceof Error ? err.message : String(err)),
                cleanupWarnings: [],
            }));
        if (liveProbe.ok) {
            return liveProbe;
        }
        if (
            builtinBackup?.was_initialized === "1" &&
            (await adapter.hasBuiltinMongoPvc(info.coreNs))
        ) {
            return {
                ok: true,
                hasBootstrap: true,
                hasSuperAdmin: true,
                restoredFromBackup: true,
                cleanupWarnings: sanitizeCleanupWarnings(liveProbe.cleanupWarnings),
            };
        }
        return liveProbe;
    };

    const server = http.createServer(async (req, res) => {
        try {
            if (!isLoopbackHost(req.headers.host)) {
                sendJson(res, 403, { error: "仅允许本机回环地址访问安装向导" });
                return;
            }
            const parsedUrl = new URL(req.url || "/", `http://${req.headers.host}`);
            const pathname = parsedUrl.pathname;

            if (req.method === "GET" && pathname === "/") {
                const html = fs
                    .readFileSync(INDEX_HTML_PATH, "utf8")
                    .replace("__SKYNET_SETUP_TOKEN__", token);
                res.writeHead(200, {
                    "Content-Type": "text/html; charset=utf-8",
                    "Cache-Control": "no-store",
                    "Referrer-Policy": "no-referrer",
                    "X-Frame-Options": "DENY",
                    "X-Content-Type-Options": "nosniff",
                    "Content-Security-Policy":
                        "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'",
                });
                res.end(html);
                return;
            }

            if (req.method === "POST") {
                const origin = req.headers.origin;
                if (origin) {
                    try {
                        const origUrl = new URL(origin);
                        if (!isLoopbackHost(origUrl.host)) {
                            sendJson(res, 403, { error: "拒绝跨源请求" });
                            return;
                        }
                    } catch {
                        sendJson(res, 403, { error: "无效的 Origin 头" });
                        return;
                    }
                }
                if (!verifyToken(token, req.headers["x-setup-token"])) {
                    sendJson(res, 403, { error: "CSRF 令牌无效或缺失" });
                    return;
                }
            }

            if (req.method === "GET" && pathname === "/api/status") {
                const forceRefresh = parsedUrl.searchParams.get("refresh") === "1";
                if (forceRefresh && applying) {
                    sendJson(res, 409, { error: "正在执行部署，暂不允许刷新检查" });
                    return;
                }
                const entry = await loadLiveStatus(forceRefresh);
                sendJson(res, 200, buildStatusPayload(entry));
                return;
            }

            if (req.method === "POST" && pathname === "/api/test-mongo") {
                const body = await readJsonBody(req);
                if (applying) {
                    sendJson(res, 409, {
                        ok: false,
                        error: "已有部署任务正在运行，请等待完成",
                    });
                    return;
                }
                let mongo;
                try {
                    mongo = validateMongoStepInput(body.mongo ?? body);
                } catch (err) {
                    sendJson(res, 400, {
                        ok: false,
                        error: err instanceof Error ? err.message : String(err),
                        field: err?.field || "mongoHost",
                    });
                    return;
                }
                const probe = await trackProbe(async () => {
                    const info = cachedStatus?.info || (await adapter.resolveProject());
                    return adapter.probeMongo({
                        project: info.project,
                        coreNs: info.coreNs,
                        mongo,
                        mode: "full",
                    });
                });
                const cleanWarnings = sanitizeCleanupWarnings(probe.cleanupWarnings);
                const cleanProbe = {
                    ok: Boolean(probe.ok),
                    latencyMs: Number(probe.latencyMs || 0),
                    probeName: String(probe.probeName || ""),
                    hasBootstrap: Boolean(probe.hasBootstrap),
                    hasSuperAdmin: Boolean(probe.hasSuperAdmin),
                    hasBusinessApps: Boolean(
                        probe.hasBusinessApps || Number(probe.businessAppCount || 0) > 0,
                    ),
                    businessAppCount: Number(probe.businessAppCount || 0),
                    steps: Array.isArray(probe.steps) ? probe.steps : [],
                    cleanupWarnings: cleanWarnings,
                    error: probe.ok
                        ? ""
                        : sanitizeDiagnosticText(probe.error || "MongoDB 探测失败"),
                };
                if (cleanProbe.ok) {
                    setBounded(
                        verifiedMongoProbes,
                        computeMongoTargetFingerprint(mongo),
                        { probe: cleanProbe, at: Date.now() },
                        8,
                    );
                }
                sendJson(res, 200, cleanProbe);
                return;
            }

            if (req.method === "POST" && pathname === "/api/test-gitea") {
                const body = await readJsonBody(req);
                if (applying) {
                    sendJson(res, 409, {
                        ok: false,
                        error: "已有部署任务正在运行，请等待完成",
                    });
                    return;
                }
                let gitea;
                try {
                    gitea = validateGiteaStepInput(body.gitea ?? body);
                } catch (err) {
                    sendJson(res, 400, {
                        ok: false,
                        error: err instanceof Error ? err.message : String(err),
                        field: err?.field || "giteaUrl",
                    });
                    return;
                }
                const result = await trackProbe(async () => giteaTester(gitea));
                const cleanResult = {
                    ok: Boolean(result.ok),
                    latencyMs: Number(result.latencyMs || 0),
                    basicChecked: Boolean(result.basicChecked),
                    orgExists: Boolean(result.orgExists),
                    message: sanitizeDiagnosticText(result.message || result.error || ""),
                };
                if (cleanResult.ok) {
                    setBounded(
                        verifiedGiteaProbes,
                        computeGiteaTargetFingerprint(gitea),
                        { result: cleanResult, at: Date.now() },
                        8,
                    );
                }
                sendJson(res, 200, cleanResult);
                return;
            }

            if (req.method === "POST" && pathname === "/api/check-apply") {
                const body = await readJsonBody(req);
                if (applying) {
                    sendJson(res, 409, { error: "已有部署任务正在运行，请等待完成" });
                    return;
                }
                // 自动预览严格复用首屏缓存状态，纯计算、绝不新增探测 Pod。
                const statusEntry = await loadLiveStatus(false);
                const { info, eff, existing, mirror, targetIdentity, fileHash } = statusEntry;
                const target = validateSetupInput(body, {
                    lockedEnv: eff.lockedEnv,
                });
                const skipBuild = Boolean(body.skipBuild);
                const runLocalPullSelfTest =
                    target.deployMode === "local" && Boolean(body.runLocalPullSelfTest);

                let previewMongoProbe = null;
                let missingStep = null;
                const previewWarnings = [...sanitizeCleanupWarnings(existing.cleanupWarnings)];

                if (target.deployMode === "external-local") {
                    const mongoFp = computeMongoTargetFingerprint(target.mongo);
                    const giteaFp = computeGiteaTargetFingerprint(target.gitea);
                    const cachedMongo = verifiedMongoProbes.get(mongoFp);
                    const cachedGitea = verifiedGiteaProbes.get(giteaFp);
                    if (!cachedMongo) {
                        missingStep = {
                            step: "mongo",
                            code: "MONGO_PROBE_REQUIRED",
                            error: "请先完成当前外部 MongoDB 连接与权限实测后再进入确认页",
                        };
                    } else {
                        previewMongoProbe = cachedMongo.probe;
                        previewWarnings.push(...sanitizeCleanupWarnings(cachedMongo.probe.cleanupWarnings));
                        if (!cachedGitea) {
                            missingStep = {
                                step: "gitea",
                                code: "GITEA_PROBE_REQUIRED",
                                error: "请先完成当前外部 Gitea 与 OCI 镜像仓实测后再进入确认页",
                            };
                        }
                    }
                } else if (
                    (existing.initialized || existing.inspectFailed) &&
                    existing.deployMode !== "local"
                ) {
                    // 外部切回内置预览纯计算：复用首屏已读到的内置备份与 PVC 判定，绝不新增探测 Pod。
                    if (existing.builtinBackupInitialized && existing.hasBuiltinMongoPvc) {
                        previewMongoProbe = {
                            ok: true,
                            hasBootstrap: true,
                            hasSuperAdmin: true,
                            restoredFromBackup: true,
                            cleanupWarnings: [],
                        };
                    }
                }

                // 预览中按未勾选迁移确认计算 guard，以获取稳定的 needsConfirmation 与差异清单；
                // 返回给前端的 guard 则结合本次 body.confirmManualMigration 给出 allowed 状态。
                const baseGuard = missingStep
                    ? {
                          allowed: false,
                          needsConfirmation: false,
                          code: missingStep.code,
                          step: missingStep.step,
                          diff: evaluateRerunGuard({
                              existing,
                              target,
                              coreNs: info.coreNs,
                              mongoProbe: previewMongoProbe,
                              confirmManualMigration: false,
                          }).diff,
                          error: missingStep.error,
                      }
                    : evaluateRerunGuard({
                          existing,
                          target,
                          coreNs: info.coreNs,
                          mongoProbe: previewMongoProbe,
                          confirmManualMigration: false,
                      });
                const guard = missingStep
                    ? baseGuard
                    : evaluateRerunGuard({
                          existing,
                          target,
                          coreNs: info.coreNs,
                          mongoProbe: previewMongoProbe,
                          confirmManualMigration: Boolean(body.confirmManualMigration),
                      });
                const portDiff = computePortDiff(existing, target);
                const reviewToken = crypto.randomBytes(16).toString("hex");
                const inputDigest = computeSubmittedInputDigest({
                    target,
                    skipBuild,
                    runLocalPullSelfTest,
                });
                const stateDigest = computeReviewedStateDigest({
                    existing,
                    guard: baseGuard,
                    portDiff,
                });
                setBounded(
                    reviewedSnapshots,
                    reviewToken,
                    {
                        reviewToken,
                        targetIdentity,
                        fileHash,
                        inputDigest,
                        stateDigest,
                        baseGuard,
                        portDiff,
                        createdAt: Date.now(),
                    },
                    16,
                );

                sendJson(res, 200, {
                    reviewToken,
                    target: sanitizeTargetForClient(target),
                    targetIdentity,
                    webUrl: `http://localhost:${target.webClientPort}/`,
                    firstRunNotice: !existing.initialized && !existing.inspectFailed,
                    ignoreDeployEnv: Boolean(eff.ignoreDeployEnv),
                    effectiveConfig: buildStatusPayload(statusEntry).effectiveConfig,
                    mirror: target.deployMode === "local" ? mirror : null,
                    guard,
                    requiresManualMigrationConfirm: Boolean(baseGuard.needsConfirmation),
                    portDiff,
                    cleanupWarnings: sanitizeCleanupWarnings(previewWarnings),
                });
                return;
            }

            if (req.method === "POST" && pathname === "/api/apply") {
                const body = await readJsonBody(req);
                // 在读取有界请求体后、任何异步提交操作前同步检查并占位，彻底杜绝并发重复提交与探测重叠。
                if (applying) {
                    sendJson(res, 409, {
                        error: "已有部署任务正在运行，请等待完成",
                        code: "ALREADY_APPLYING",
                    });
                    return;
                }
                if (activeProbes > 0) {
                    sendJson(res, 409, {
                        error: "仍有环境或外部服务探测在进行中，请等待探测完成后再开始安装",
                        code: "PROBE_IN_PROGRESS",
                    });
                    return;
                }
                applying = true;

                let streamStarted = false;
                const allCleanupWarnings = [];
                const pushWarnings = (list) => {
                    for (const w of sanitizeCleanupWarnings(list)) {
                        allCleanupWarnings.push(w);
                    }
                };
                const getCleanWarnings = () => sanitizeCleanupWarnings(allCleanupWarnings);

                try {
                    const reviewToken = String(body.reviewToken ?? "").trim();
                    const reviewed = reviewToken ? reviewedSnapshots.get(reviewToken) : null;
                    if (!reviewed) {
                        sendJson(res, 409, {
                            error: "请先在确认安装页核对目标配置与差异后再开始安装",
                            code: "REVIEW_REQUIRED",
                            mustRefreshPreview: true,
                        });
                        return;
                    }

                    const liveInfo = await adapter.resolveProject();
                    const liveEff = liveInfo.effective || buildEffectiveFallback(null);
                    const liveFileHash = liveEff.fileHash ?? "none";
                    const liveDeployEnvRel = path.relative(REPO_ROOT, adapter.envFilePath);
                    const liveTargetIdentity = computeTargetIdentity({
                        project: liveInfo.project,
                        coreNs: liveInfo.coreNs,
                        appsNs: liveInfo.appsNs,
                        kubeContext: liveInfo.kubeContext || "",
                        deployEnvFile: liveDeployEnvRel,
                        lockedEnv: liveEff.lockedEnv || {},
                    });

                    if (liveTargetIdentity.idHash !== reviewed.targetIdentity.idHash) {
                        reviewedSnapshots.delete(reviewToken);
                        sendJson(res, 409, {
                            error: "目标项目、集群上下文、命名空间或环境变量锁定项已变化，请重启安装向导后再操作",
                            code: "TARGET_IDENTITY_CHANGED",
                            mustRestartWizard: true,
                        });
                        return;
                    }

                    if (liveEff.ignoreDeployEnv) {
                        sendJson(res, 400, {
                            error: "已设置 IGNORE_DEPLOY_ENV=1，向导不会覆盖已有部署文件；请改用独立 DEPLOY_ENV_FILE 路径或取消 IGNORE_DEPLOY_ENV 后重开",
                            code: "IGNORE_DEPLOY_ENV",
                        });
                        return;
                    }

                    const target = validateSetupInput(body, {
                        lockedEnv: liveEff.lockedEnv,
                    });
                    const skipBuild = Boolean(body.skipBuild);
                    const runLocalPullSelfTest =
                        target.deployMode === "local" && Boolean(body.runLocalPullSelfTest);

                    const submittedInputDigest = computeSubmittedInputDigest({
                        target,
                        skipBuild,
                        runLocalPullSelfTest,
                    });
                    if (submittedInputDigest !== reviewed.inputDigest) {
                        sendJson(res, 409, {
                            error: "提交参数与确认页核对的内容不一致，请返回确认页重新核对后再安装",
                            code: "CONFIG_CHANGED_REPREVIEW",
                            mustRefreshPreview: true,
                        });
                        return;
                    }

                    if (liveFileHash !== reviewed.fileHash) {
                        reviewedSnapshots.delete(reviewToken);
                        cachedStatus = null;
                        sendJson(res, 409, {
                            error: "部署配置文件在确认页预览后发生外部变更，请刷新状态并重新核对",
                            code: "DEPLOY_FILE_CHANGED",
                            mustRefreshPreview: true,
                        });
                        return;
                    }

                    // 正式提交按服务端真实状态复核旧库、目标权限、迁移条件与镜像仓身份（节点 podPidsLimit 复用 start.sh 检查，不重复跑一遍）。
                    const existing = await adapter.inspectExisting(liveInfo);
                    pushWarnings(existing.cleanupWarnings);
                    if (cachedStatus) {
                        cachedStatus = { ...cachedStatus, info: liveInfo, eff: liveEff, fileHash: liveFileHash, existing };
                    }

                    let mongoProbe = null;
                    let giteaProbe = null;
                    if (target.deployMode === "external-local") {
                        mongoProbe = await adapter.probeMongo({
                            project: liveInfo.project,
                            coreNs: liveInfo.coreNs,
                            mongo: target.mongo,
                            mode: "full",
                        });
                        pushWarnings(mongoProbe.cleanupWarnings);
                        if (!mongoProbe.ok) {
                            sendJson(res, 400, {
                                error: `外部 MongoDB 提交复核失败：${sanitizeDiagnosticText(mongoProbe.error)}`,
                                code: "MONGO_PROBE_FAILED",
                                cleanupWarnings: getCleanWarnings(),
                            });
                            return;
                        }
                        giteaProbe = await giteaTester(target.gitea);
                        if (!giteaProbe.ok) {
                            sendJson(res, 400, {
                                error: `外部 Gitea 提交复核失败：${sanitizeDiagnosticText(giteaProbe.message)}`,
                                code: "GITEA_PROBE_FAILED",
                                cleanupWarnings: getCleanWarnings(),
                            });
                            return;
                        }
                    } else if (
                        (existing.initialized || existing.inspectFailed) &&
                        existing.deployMode !== "local"
                    ) {
                        mongoProbe = await resolveBuiltinSwitchProbeLive(liveInfo, existing);
                        if (mongoProbe?.cleanupWarnings) {
                            pushWarnings(mongoProbe.cleanupWarnings);
                        }
                    }

                    const liveBaseGuard = evaluateRerunGuard({
                        existing,
                        target,
                        coreNs: liveInfo.coreNs,
                        mongoProbe,
                        confirmManualMigration: false,
                    });
                    const livePortDiff = computePortDiff(existing, target);
                    const liveStateDigest = computeReviewedStateDigest({
                        existing,
                        guard: liveBaseGuard,
                        portDiff: livePortDiff,
                    });

                    const guard = evaluateRerunGuard({
                        existing,
                        target,
                        coreNs: liveInfo.coreNs,
                        mongoProbe,
                        confirmManualMigration: Boolean(body.confirmManualMigration),
                    });
                    if (!guard.allowed) {
                        reviewedSnapshots.delete(reviewToken);
                        sendJson(res, 409, {
                            error: guard.error,
                            code: guard.code,
                            needsConfirmation: Boolean(guard.needsConfirmation),
                            diff: guard.diff,
                            portDiff: livePortDiff,
                            mustRefreshPreview: true,
                            cleanupWarnings: getCleanWarnings(),
                        });
                        return;
                    }
                    if (liveStateDigest !== reviewed.stateDigest) {
                        reviewedSnapshots.delete(reviewToken);
                        sendJson(res, 409, {
                            error: "集群现状或待确认差异在确认页之后发生变化，请刷新确认页重新核对后再安装",
                            code: "PREVIEW_STALE",
                            diff: liveBaseGuard.diff,
                            portDiff: livePortDiff,
                            needsConfirmation: Boolean(liveBaseGuard.needsConfirmation),
                            mustRefreshPreview: true,
                            cleanupWarnings: getCleanWarnings(),
                        });
                        return;
                    }

                    // 消耗本次 reviewToken，进入正式流式部署阶段。
                    reviewedSnapshots.delete(reviewToken);
                    streamStarted = true;
                    res.writeHead(200, {
                        "Content-Type": "application/x-ndjson; charset=utf-8",
                        "Cache-Control": "no-store",
                        "X-Content-Type-Options": "nosniff",
                        Connection: "close",
                    });
                    const emit = (event) => {
                        if (!res.writableEnded) {
                            res.write(`${JSON.stringify(event)}\n`);
                        }
                    };

                    let currentPhase = "write";
                    try {
                        emit({
                            type: "phase",
                            phase: "write",
                            status: "running",
                            message: `复核通过，正在写入配置与凭据（模式=${target.deployMode}，项目=${liveInfo.project}）…`,
                        });
                        emit({
                            type: "log",
                            line: `开始写入配置（模式=${target.deployMode}，项目=${liveInfo.project}）…`,
                        });
                        await adapter.ensureCoreNamespace(liveInfo.project, liveInfo.coreNs);
                        const builtinMongoHost = `mongodb.${liveInfo.coreNs}.svc`;
                        const builtinGiteaUrl = `http://gitea.${liveInfo.coreNs}.svc:3000`;
                        if (target.deployMode === "external-local") {
                            const curMongo = await adapter.readSecret(liveInfo.coreNs, "skynet-mongo-config");
                            if (curMongo && curMongo.host === builtinMongoHost) {
                                await adapter.applySecret(
                                    liveInfo.coreNs,
                                    "skynet-mongo-config-builtin-backup",
                                    liveInfo.project,
                                    {
                                        ...curMongo,
                                        was_initialized: existing.initialized ? "1" : "0",
                                    },
                                );
                                emit({
                                    type: "log",
                                    line: "已备份原内置 MongoDB Secret（skynet-mongo-config-builtin-backup）",
                                });
                            }
                            const curGitea = await adapter.readSecret(liveInfo.coreNs, "skynet-gitea-admin");
                            if (curGitea && curGitea.url === builtinGiteaUrl) {
                                await adapter.applySecret(
                                    liveInfo.coreNs,
                                    "skynet-gitea-admin-builtin-backup",
                                    liveInfo.project,
                                    curGitea,
                                );
                                emit({
                                    type: "log",
                                    line: "已备份原内置 Gitea Secret（skynet-gitea-admin-builtin-backup）",
                                });
                            }
                            await adapter.applySecret(
                                liveInfo.coreNs,
                                "skynet-mongo-config",
                                liveInfo.project,
                                {
                                    host: target.mongo.host,
                                    port: String(target.mongo.port),
                                    username: target.mongo.username,
                                    password: target.mongo.password,
                                    authdb: target.mongo.authdb,
                                    name: target.mongo.name,
                                    egress_cidrs: target.mongo.egressCidrs.join(","),
                                },
                            );
                            const giteaSecretData = {
                                url: target.gitea.url,
                                org: target.gitea.org,
                                registry_host: target.gitea.registryHost,
                                insecure: target.gitea.insecure ? "1" : "0",
                                egress_cidrs: target.gitea.egressCidrs.join(","),
                            };
                            if (target.gitea.username) giteaSecretData.username = target.gitea.username;
                            if (target.gitea.password) giteaSecretData.password = target.gitea.password;
                            if (target.gitea.token) giteaSecretData.token = target.gitea.token;
                            await adapter.applySecret(
                                liveInfo.coreNs,
                                "skynet-gitea-admin",
                                liveInfo.project,
                                giteaSecretData,
                            );
                            emit({
                                type: "log",
                                line: "已更新 K8s Secret：skynet-mongo-config 与 skynet-gitea-admin",
                            });
                            if (mongoProbe?.hasBootstrap) {
                                emit({
                                    type: "log",
                                    line: "正在将新外部 Gitea 管理员凭据同步写入 platform_settings…",
                                });
                                const syncRes = await adapter.syncGiteaCredsToMongo({
                                    project: liveInfo.project,
                                    coreNs: liveInfo.coreNs,
                                    mongo: target.mongo,
                                    gitea: target.gitea,
                                });
                                pushWarnings(syncRes?.cleanupWarnings);
                                emit({
                                    type: "log",
                                    line: "已同步 platform_settings 外部 Gitea 凭据",
                                });
                            }
                        } else {
                            const mongoBackup = await adapter.readSecret(
                                liveInfo.coreNs,
                                "skynet-mongo-config-builtin-backup",
                            );
                            const curMongo = await adapter.readSecret(liveInfo.coreNs, "skynet-mongo-config");
                            if (mongoBackup) {
                                const restoredMongo = { ...mongoBackup };
                                delete restoredMongo.was_initialized;
                                await adapter.applySecret(
                                    liveInfo.coreNs,
                                    "skynet-mongo-config",
                                    liveInfo.project,
                                    restoredMongo,
                                );
                                emit({
                                    type: "log",
                                    line: "已从备份恢复内置 MongoDB Secret（skynet-mongo-config）",
                                });
                            } else if (curMongo && curMongo.host !== builtinMongoHost) {
                                await adapter.deleteSecret(liveInfo.coreNs, "skynet-mongo-config");
                                emit({
                                    type: "log",
                                    line: "已清理旧外部 MongoDB Secret，将由 start.sh 生成内置配置",
                                });
                            }
                            const giteaBackup = await adapter.readSecret(
                                liveInfo.coreNs,
                                "skynet-gitea-admin-builtin-backup",
                            );
                            const curGitea = await adapter.readSecret(liveInfo.coreNs, "skynet-gitea-admin");
                            if (giteaBackup) {
                                await adapter.applySecret(
                                    liveInfo.coreNs,
                                    "skynet-gitea-admin",
                                    liveInfo.project,
                                    giteaBackup,
                                );
                                emit({
                                    type: "log",
                                    line: "已从备份恢复内置 Gitea Secret（skynet-gitea-admin）",
                                });
                            } else if (curGitea && curGitea.url !== builtinGiteaUrl) {
                                await adapter.deleteSecret(liveInfo.coreNs, "skynet-gitea-admin");
                                emit({
                                    type: "log",
                                    line: "已清理旧外部 Gitea Secret，将由 start.sh 生成内置配置",
                                });
                            }
                        }

                        const writtenPath = adapter.writeDeployEnv(target);
                        emit({
                            type: "log",
                            line: `已写入部署配置：${path.relative(REPO_ROOT, writtenPath)}`,
                        });
                        emit({
                            type: "phase",
                            phase: "write",
                            status: "done",
                            message: "配置与凭据写入完成",
                        });

                        currentPhase = "deploy";
                        emit({
                            type: "phase",
                            phase: "deploy",
                            status: "running",
                            message: skipBuild
                                ? "正在应用集群清单并启动服务（已跳过镜像构建）…"
                                : "正在准备镜像、应用清单并启动服务…",
                        });
                        emit({ type: "log", line: "正在执行 ./server/start.sh 部署与就绪检查…" });
                        await new Promise((resolve, reject) => {
                            const child = adapter.spawnStartScript({
                                project: liveInfo.project,
                                coreNs: liveInfo.coreNs,
                                appsNs: liveInfo.appsNs,
                                skipBuild,
                                target,
                                effective: liveEff,
                            });
                            const pump = (stream) => {
                                if (!stream) return;
                                let buf = "";
                                stream.on("data", (chunk) => {
                                    buf += chunk.toString("utf8");
                                    const lines = buf.split(/\r?\n/);
                                    buf = lines.pop() ?? "";
                                    for (const line of lines) {
                                        emit({ type: "log", line });
                                    }
                                });
                                stream.on("end", () => {
                                    if (buf) emit({ type: "log", line: buf });
                                });
                            };
                            pump(child.stdout);
                            pump(child.stderr);
                            child.on("error", reject);
                            child.on("close", (code) => {
                                if (code === 0) resolve();
                                else reject(new Error(`./server/start.sh 退出码 ${code}`));
                            });
                        });
                        emit({
                            type: "phase",
                            phase: "deploy",
                            status: "done",
                            message: "集群服务部署完成",
                        });

                        currentPhase = "verify";
                        emit({
                            type: "phase",
                            phase: "verify",
                            status: "running",
                            message: runLocalPullSelfTest
                                ? "正在核查镜像转发并执行可选内置拉镜自检…"
                                : "正在完成部署后核查…",
                        });
                        const mirror =
                            target.deployMode === "local"
                                ? await adapter.readK3sMirrorConfig(
                                      `gitea.${liveInfo.coreNs}.svc:3000`,
                                      target.giteaRegistryEntryPort,
                                  )
                                : null;
                        let pullSelfTest = null;
                        if (runLocalPullSelfTest && typeof adapter.runLocalPullSelfTest === "function") {
                            pullSelfTest = await adapter.runLocalPullSelfTest({
                                project: liveInfo.project,
                                coreNs: liveInfo.coreNs,
                                appsNs: liveInfo.appsNs,
                                entryPort: target.giteaRegistryEntryPort,
                            });
                            pushWarnings(pullSelfTest?.cleanupWarnings);
                        }
                        emit({
                            type: "phase",
                            phase: "verify",
                            status: "done",
                            message: "核查完成",
                        });
                        cachedStatus = null;
                        emit({
                            type: "done",
                            ok: true,
                            phase: "done",
                            message: "部署与就绪检查全部完成",
                            webUrl: `http://localhost:${target.webClientPort}/`,
                            mirror,
                            pullSelfTest,
                            cleanupWarnings: getCleanWarnings(),
                        });
                        res.end();
                    } catch (err) {
                        cachedStatus = null;
                        emit({
                            type: "done",
                            ok: false,
                            phase: currentPhase,
                            error: sanitizeDiagnosticText(
                                err instanceof Error ? err.message : String(err),
                            ),
                            cleanupWarnings: getCleanWarnings(),
                        });
                        res.end();
                    }
                } catch (err) {
                    if (!streamStarted && !res.headersSent) {
                        sendJson(res, 400, {
                            error: sanitizeDiagnosticText(
                                err instanceof Error ? err.message : String(err),
                            ),
                            field: err?.field,
                            cleanupWarnings: getCleanWarnings(),
                        });
                    } else if (!res.writableEnded) {
                        res.end();
                    }
                } finally {
                    applying = false;
                }
                return;
            }

            if (req.method === "POST" && pathname === "/api/test-local-pull") {
                const body = await readJsonBody(req);
                const info = await adapter.resolveProject();
                const entryPort = Number(body.giteaRegistryEntryPort || 18790);
                const result = await adapter.runLocalPullSelfTest({
                    project: info.project,
                    coreNs: info.coreNs,
                    appsNs: info.appsNs,
                    entryPort,
                });
                sendJson(res, 200, {
                    ...result,
                    cleanupWarnings: sanitizeCleanupWarnings(result?.cleanupWarnings),
                });
                return;
            }

            if (req.method === "POST" && pathname === "/api/shutdown") {
                await waitActiveProbes();
                sendJson(res, 200, { ok: true, message: "安装向导即将关闭" });
                setTimeout(() => {
                    server.close(() => onShutdown());
                }, 150);
                return;
            }

            sendJson(res, 404, { error: "未找到接口" });
        } catch (err) {
            if (!res.headersSent) {
                sendJson(res, 400, {
                    error: sanitizeDiagnosticText(
                        err instanceof Error ? err.message : String(err),
                    ),
                    field: err?.field,
                });
            } else if (!res.writableEnded) {
                res.end();
            }
        }
    });

    return { server, token, waitActiveProbes };
}

const isMain =
    process.argv[1] &&
    path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isMain) {
    const port = Number(process.env.SETUP_UI_PORT || 18799);
    const { server } = createWizardServer({
        onShutdown: () => process.exit(0),
    });
    server.listen(port, "127.0.0.1", () => {
        const addr = server.address();
        const actualPort = typeof addr === "object" && addr ? addr.port : port;
        console.log(`Skynet Agent 本地安装向导已启动（仅监听 127.0.0.1）：`);
        console.log(`  http://127.0.0.1:${actualPort}/`);
        console.log("部署完成后点击页面「完成并退出」或按 Ctrl+C 关闭向导。");
    });
    process.on("SIGINT", () => {
        server.close(() => process.exit(0));
    });
    process.on("SIGTERM", () => {
        server.close(() => process.exit(0));
    });
}
