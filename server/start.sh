#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

# 复用共享配置解析器、互斥锁与目标归属核查（不依赖 Node）。
. server/deploy/deploy-env.sh
skynet_load_deploy_env
. server/deploy/deploy-lock.sh
. server/deploy/deploy-target.sh

deploy_mode="$SKYNET_DEPLOY_MODE"
project="$SKYNET_PROJECT"
core_ns="$SKYNET_CORE_NAMESPACE"
apps_ns="$SKYNET_APPS_NAMESPACE"
registry="$SKYNET_REGISTRY"
push_registry="$SKYNET_LOCAL_REGISTRY_PUSH"
gateway_port="$SKYNET_GATEWAY_PORT"
web_port="$SKYNET_WEB_CLIENT_PORT"
gitea_registry_port="$SKYNET_GITEA_REGISTRY_ENTRY_PORT"
entry_cidr="$SKYNET_LOCAL_ENTRY_CIDR"
public_origin="$SKYNET_PUBLIC_ORIGIN"
real_ip_header="$SKYNET_REAL_IP_HEADER"
skip_build="$SKYNET_SKIP_BUILD"
agent_push="${AGENT_PUSH_IMAGE:-${push_registry}/${project}-agent:local}"
agent_ref="${AGENT_REF:-${registry}/${agent_push#${push_registry}/}}"
overlay_dir="deploy/k8s/overlays/${deploy_mode}"
wizard_handshake_enabled="${SKYNET_WIZARD_HANDSHAKE:-0}"

SKYNET_LOCK_OWNED=0
cleanup_start_lock() {
    _rc=$?
    trap - EXIT
    if ! skynet_deploy_lock_release; then
        [ "$_rc" -eq 0 ] && _rc=1
    fi
    exit "$_rc"
}
trap cleanup_start_lock EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
skynet_deploy_lock_acquire "$project" "start.sh" "$core_ns" "$apps_ns" "${KUBE_CONTEXT:-}" "$web_port"

# 仅在由安装向导拉起（SKYNET_WIZARD_HANDSHAKE=1）时通过专用父子管道 fd 3 / fd 4 协调阶段；
# 普通直接运行 ./server/start.sh 不等待任何向导信号，也不依赖 Node。
SKYNET_HANDSHAKE_CORE_NS_UID=""
SKYNET_HANDSHAKE_MONGO_RV=""
SKYNET_HANDSHAKE_GITEA_RV=""
SKYNET_HANDSHAKE_CLEANUP_BUILTIN="0"
SKYNET_HANDSHAKE_CLUSTER_UID=""

wizard_handshake() {
    [ "$wizard_handshake_enabled" = "1" ] || return 0
    _signal=$1
    _expect=$2
    _timeout_sec="${SKYNET_WIZARD_HANDSHAKE_TIMEOUT_SEC:-${3:-180}}"
    _payload_file=$(mktemp "${TMPDIR:-/tmp}/skynet-handshake-payload.XXXXXX")
    if ! node -e '
const fs = require("node:fs");
const net = require("node:net");
const [signal, expected, timeoutSecStr, payloadFile] = process.argv.slice(1);
const timeoutMs = Number(timeoutSecStr) * 1000;
const timer = setTimeout(() => {
    process.stderr.write(`等待向导阶段确认超时（信号=${signal}，期望=${expected}，超时=${timeoutSecStr}s）\n`);
    process.exit(1);
}, timeoutMs);
try {
    fs.writeSync(3, signal + "\n");
} catch (err) {
    clearTimeout(timer);
    process.stderr.write(`向导管道写入失败（信号=${signal}）：${err.message}\n`);
    process.exit(1);
}
function handleLine(rawLine) {
    const line = String(rawLine || "").trim();
    if (line === expected) {
        fs.writeFileSync(payloadFile, "", "utf8");
        process.exit(0);
    }
    if (line.startsWith(expected + " ")) {
        const rest = line.slice(expected.length + 1).trim();
        let parsed;
        try {
            parsed = JSON.parse(rest);
        } catch (err) {
            process.stderr.write(`向导阶段确认附带载荷不是合法 JSON（阶段=${signal}）：${err.message}\n`);
            process.exit(1);
        }
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
            process.stderr.write(`向导阶段确认载荷格式无效（阶段=${signal}）\n`);
            process.exit(1);
        }
        const safeStr = (v) => String(v ?? "").replace(/[\t\r\n]/g, "");
        const lines = [
            `CORE_NS_UID\t${safeStr(parsed.coreNsUid)}`,
            `MONGO_RV\t${safeStr(parsed.mongoRv)}`,
            `GITEA_RV\t${safeStr(parsed.giteaRv)}`,
            `CLEANUP_BUILTIN\t${parsed.cleanupBuiltin ? "1" : "0"}`,
            `CLUSTER_UID\t${safeStr(parsed.clusterUid)}`,
        ];
        fs.writeFileSync(payloadFile, lines.join("\n") + "\n", "utf8");
        process.exit(0);
    }
    process.stderr.write(`向导阶段确认中止或信号无效（阶段=${signal}，收到=${line || "空"}，期望=${expected}）\n`);
    process.exit(1);
}
const input = new net.Socket({ fd: 4, readable: true, writable: false });
let buf = "";
input.on("data", (chunk) => {
    buf += chunk.toString("utf8");
    const nl = buf.indexOf("\n");
    if (nl !== -1) {
        clearTimeout(timer);
        const line = buf.slice(0, nl);
        input.pause();
        handleLine(line);
    }
});
input.on("end", () => {
    clearTimeout(timer);
    if (!buf.trim()) {
        process.stderr.write(`向导父进程已断开，中止后续阶段（阶段=${signal}）\n`);
        process.exit(1);
    }
    handleLine(buf);
});
input.on("error", (err) => {
    clearTimeout(timer);
    process.stderr.write(`读取向导阶段确认异常（阶段=${signal}）：${err.message}\n`);
    process.exit(1);
});
' "$_signal" "$_expect" "$_timeout_sec" "$_payload_file"; then
        rm -f "$_payload_file"
        exit 1
    fi
    if [ -s "$_payload_file" ]; then
        SKYNET_HANDSHAKE_CORE_NS_UID=$(awk -F '\t' '$1 == "CORE_NS_UID" { print $2; exit }' "$_payload_file")
        SKYNET_HANDSHAKE_MONGO_RV=$(awk -F '\t' '$1 == "MONGO_RV" { print $2; exit }' "$_payload_file")
        SKYNET_HANDSHAKE_GITEA_RV=$(awk -F '\t' '$1 == "GITEA_RV" { print $2; exit }' "$_payload_file")
        SKYNET_HANDSHAKE_CLEANUP_BUILTIN=$(awk -F '\t' '$1 == "CLEANUP_BUILTIN" { print $2; exit }' "$_payload_file")
        SKYNET_HANDSHAKE_CLUSTER_UID=$(awk -F '\t' '$1 == "CLUSTER_UID" { print $2; exit }' "$_payload_file")
    fi
    rm -f "$_payload_file"
}

run_clean_fds() {
    if [ "$wizard_handshake_enabled" = "1" ]; then
        "$@" 3>&- 4<&-
    else
        "$@"
    fi
}

# POSIX sh 中「VAR=val shell_func」会把变量泄漏到后续命令；用子 shell 隔离 BUILD_NETWORK=none。
run_clean_fds_offline() {
    (
        export BUILD_NETWORK=none
        run_clean_fds "$@"
    )
}

skynet_target_exec_kubectl() {
    run_clean_fds kubectl "$@"
}

# 取得项目锁后立即固定目标上下文、集群 UID、命名空间与准入策略归属，并在直接启动时校验部署一致性。
skynet_target_resolve "${KUBE_CONTEXT:-}" "${SKYNET_BOUND_CLUSTER_UID:-}"
SKYNET_PINNED_CONTEXT="$SKYNET_RESOLVED_CONTEXT"
SKYNET_PINNED_CLUSTER_NAME="$SKYNET_CLUSTER_NAME"
SKYNET_PINNED_CLUSTER_SERVER="$SKYNET_CLUSTER_SERVER"
SKYNET_PINNED_CLUSTER_UID="$SKYNET_CLUSTER_UID"

skynet_target_check_namespaces "$project" "$core_ns" "$apps_ns"
SKYNET_INITIAL_CORE_NS_EXISTS="$SKYNET_CORE_NS_EXISTS"
SKYNET_INITIAL_CORE_NS_UID="$SKYNET_CORE_NS_UID"
SKYNET_INITIAL_APPS_NS_EXISTS="$SKYNET_APPS_NS_EXISTS"
SKYNET_INITIAL_APPS_NS_UID="$SKYNET_APPS_NS_UID"

skynet_target_check_policies "$project" "$core_ns" "$apps_ns"
if [ "$wizard_handshake_enabled" != "1" ]; then
    skynet_target_check_direct_start "$project" "$core_ns" "$deploy_mode"
fi

kctl() {
    run_clean_fds kubectl --context "$SKYNET_PINNED_CONTEXT" "$@"
}

# 校验每个集群节点已启用 kubelet podPidsLimit，防止沙盒内 fork 炸弹拖垮节点。
check_node_pids_limit() {
    nodes=$(kctl get nodes -o jsonpath='{.items[*].metadata.name}')
    if [ -z "$nodes" ]; then
        echo "找不到可用的 Kubernetes 节点" >&2
        exit 1
    fi
    for node in $nodes; do
        limit=$(kctl get --raw "/api/v1/nodes/${node}/proxy/configz" \
            | sed -n 's/.*"podPidsLimit":\(-\{0,1\}[0-9][0-9]*\).*/\1/p')
        if [ -z "$limit" ] || [ "$limit" -le 0 ] 2>/dev/null; then
            cat >&2 <<MSG
节点 ${node} 未启用 kubelet podPidsLimit（当前=${limit:-未知}）。
请在节点 /etc/rancher/k3s/config.yaml 中添加：
  kubelet-arg:
    - "pod-max-pids=2048"
然后重启 k3s 服务（例如 systemctl restart k3s）。
MSG
            exit 1
        fi
    done
}
check_node_pids_limit

if [ "$skip_build" != "1" ]; then
    run_clean_fds make -C server env-images
    run_clean_fds make -C server/platform_sdk ENV_IMAGE_DEP= images
    run_clean_fds make -C server/platform_sdk ENV_IMAGE_DEP= ENV_DEV_DEP= dev-image
    k8s_tools_image=$(run_clean_fds sh server/env/env-images.sh image k8s-tools)
    run_clean_fds sh deploy/docker-build.sh --load --provenance=false -f client/Dockerfile --target app-toolchain \
        -t skynet-client-app-toolchain:local .
    run_clean_fds_offline sh deploy/docker-build.sh --load \
        --build-arg "PLATFORM_ENV_K8S_TOOLS_IMAGE=${k8s_tools_image}" \
        -f server/app_center/Dockerfile --target app-center \
        -t "${push_registry}/skynet-platform-app-center:local" .
    run_clean_fds_offline sh deploy/docker-build.sh --load \
        --build-arg "PLATFORM_ENV_K8S_TOOLS_IMAGE=${k8s_tools_image}" \
        --build-arg "CLIENT_APP_TOOLCHAIN_IMAGE=skynet-client-app-toolchain:local" \
        -f server/app_builder/Dockerfile --target app-builder \
        -t "${push_registry}/skynet-platform-app-builder:local" .
    run_clean_fds_offline sh deploy/docker-build.sh --load \
        --build-arg "PLATFORM_ENV_K8S_TOOLS_IMAGE=${k8s_tools_image}" \
        -f server/sandbox_manager/Dockerfile --target sandbox-manager \
        -t "${push_registry}/skynet-platform-sandbox-manager:local" .
    run_clean_fds_offline sh deploy/docker-build.sh --load \
        -f server/gateway/Dockerfile --target gateway \
        -t "${push_registry}/skynet-platform-gateway:local" .
    run_clean_fds sh deploy/docker-build.sh --load -f client/Dockerfile --target web \
        -t "${push_registry}/skynet-platform-web-client:local" .

    ws_push="${push_registry}/${project}-agent-workspace:local"
    br_push="${push_registry}/${project}-agent-browser:local"
    ws_ref="${registry}/${project}-agent-workspace:local"
    br_ref="${registry}/${project}-agent-browser:local"
    sdk_app_push="${push_registry}/skynet-platform-sdk-app:local"
    run_clean_fds docker tag skynet-platform-sdk-app:local "$sdk_app_push"

    run_clean_fds make -C server/agent \
        AGENT_IMAGE="$agent_push" \
        AGENT_WORKSPACE_IMAGE="$ws_ref" \
        AGENT_BROWSER_IMAGE="$br_ref" \
        build-agent
    run_clean_fds make -C server/agent \
        AGENT_WORKSPACE_IMAGE="$ws_push" \
        CLIENT_APP_TOOLCHAIN_DEP= \
        build-agent-workspace
    run_clean_fds make -C server/agent AGENT_BROWSER_IMAGE="$br_push" build-agent-browser

    for img in \
        "${push_registry}/skynet-platform-sdk-app:local" \
        "${push_registry}/skynet-platform-app-center:local" \
        "${push_registry}/skynet-platform-app-builder:local" \
        "${push_registry}/skynet-platform-sandbox-manager:local" \
        "${push_registry}/skynet-platform-gateway:local" \
        "${push_registry}/skynet-platform-web-client:local" \
        "$ws_push" "$br_push" "$agent_push"; do
        run_clean_fds docker push "$img" >/dev/null
    done
fi

dns_resolver="${DNS_RESOLVER:-$(kctl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo 10.43.0.10)}"

# 在任何持久写入集群之前完成 Kustomize 清单离线渲染、精确端口映射与必需字段校验，
# 确保清单渲染或镜像构建失败时不会提前改动集群 Secret 或部署文件。
raw_kustomize=$(run_clean_fds kubectl kustomize "$overlay_dir")
rendered=$(printf '%s\n' "$raw_kustomize" | awk \
    -v registry="$registry" \
    -v core_ns="$core_ns" \
    -v apps_ns="$apps_ns" \
    -v project="$project" \
    -v agent_ref="$agent_ref" \
    -v gateway_port="$gateway_port" \
    -v web_port="$web_port" \
    -v gitea_port="$gitea_registry_port" \
    -v dns_resolver="$dns_resolver" \
    -v entry_cidr="$entry_cidr" \
    -v public_origin="$public_origin" \
    -v real_ip_header="$real_ip_header" '
function replace_lit(s, from, to,    pos, out, flen) {
    flen = length(from)
    if (flen == 0) return s
    out = ""
    while ((pos = index(s, from)) > 0) {
        out = out substr(s, 1, pos - 1) to
        s = substr(s, pos + flen)
    }
    return out s
}
function replace_tokens(s,    out, best_pos, best_len, best_to, p, i) {
    out = ""
    while (length(s) > 0) {
        best_pos = 0
        best_len = 0
        best_to = ""
        for (i = 1; i <= n_tok; i++) {
            p = index(s, tok_from[i])
            if (p > 0 && (best_pos == 0 || p < best_pos || (p == best_pos && tok_len[i] > best_len))) {
                best_pos = p
                best_len = tok_len[i]
                best_to = tok_to[i]
            }
        }
        if (best_pos == 0) {
            out = out s
            break
        }
        out = out substr(s, 1, best_pos - 1) best_to
        s = substr(s, best_pos + best_len)
    }
    return out
}
function process_doc(    idx, line, handled, prev_env, env_name) {
    prev_env = ""
    for (idx = 1; idx <= doc_n; idx++) {
        line = doc_lines[idx]
        handled = 0

        # 1. 精确环境变量值映射（基于上一行 - name: <ENV_NAME>）
        if (prev_env != "") {
            if (kind == "Deployment" && name == "web-client" && prev_env == "PUBLIC_ORIGIN") {
                if (index(line, "value: \"\"") > 0) {
                    line = replace_lit(line, "value: \"\"", "value: \"" public_origin "\"")
                    c_public_origin++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "web-client" && prev_env == "REAL_IP_HEADER") {
                if (index(line, "value: X-Forwarded-For") > 0) {
                    line = replace_lit(line, "value: X-Forwarded-For", "value: \"" real_ip_header "\"")
                    c_real_ip++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "web-client" && prev_env == "WEB_CLIENT_PORT") {
                if (index(line, "value: \"18788\"") > 0) {
                    line = replace_lit(line, "value: \"18788\"", "value: \"" web_port "\"")
                    c_web_env++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "web-client" && prev_env == "GATEWAY_UPSTREAM") {
                if (index(line, "gateway.skynet-agent-core.svc.cluster.local:18787") > 0) {
                    line = replace_lit(line, "gateway.skynet-agent-core.svc.cluster.local:18787", "gateway." core_ns ".svc.cluster.local:18787")
                    c_web_gw_up++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "local-entry" && prev_env == "LOCAL_WEB_LISTEN") {
                if (index(line, "value: 127.0.0.1:18788") > 0) {
                    line = replace_lit(line, "value: 127.0.0.1:18788", "value: 127.0.0.1:" web_port)
                    c_le_web_env++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "local-entry" && prev_env == "LOCAL_GATEWAY_LISTEN") {
                if (index(line, "value: 127.0.0.1:18787") > 0) {
                    line = replace_lit(line, "value: 127.0.0.1:18787", "value: 127.0.0.1:" gateway_port)
                    c_le_gw_env++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "local-entry" && prev_env == "LOCAL_GITEA_REGISTRY_LISTEN") {
                if (index(line, "value: 127.0.0.1:18790") > 0) {
                    line = replace_lit(line, "value: 127.0.0.1:18790", "value: 127.0.0.1:" gitea_port)
                    c_le_gitea_env++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "app-center" && prev_env == "PLATFORM_WEB_TARGET") {
                if (index(line, "web-client.skynet-agent-core.svc.cluster.local:18788") > 0) {
                    line = replace_lit(line, "web-client.skynet-agent-core.svc.cluster.local:18788", "web-client." core_ns ".svc.cluster.local:" web_port)
                    c_ac_web_target++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "app-center" && prev_env == "WEB_ENTRY_PORT") {
                if (index(line, "value: \"18788\"") > 0) {
                    line = replace_lit(line, "value: \"18788\"", "value: \"" web_port "\"")
                    c_ac_web_entry++
                    handled = 1
                }
            } else if (kind == "Deployment" && name == "app-center" && prev_env == "APP_CENTER_PLATFORM_APPS") {
                if (index(line, "registry.skynet-registry.svc:15000/skynet-agent-agent:local") > 0) {
                    line = replace_lit(line, "registry.skynet-registry.svc:15000/skynet-agent-agent:local", agent_ref)
                    c_agent_ref++
                    handled = 1
                }
            }
            prev_env = ""
            if (handled) {
                print line
                continue
            }
        }

        if (line ~ /- name: [A-Z0-9_]+$/) {
            env_name = line
            sub(/^.*- name: /, "", env_name)
            prev_env = env_name
        }

        # 2. 精确资源端口与流转发配置映射
        if (kind == "ConfigMap" && name == "local-entry-nginx") {
            if (index(line, "listen 127.0.0.1:18788;") > 0) {
                line = replace_lit(line, "listen 127.0.0.1:18788;", "listen 127.0.0.1:" web_port ";")
                c_le_web_listen++
                print line; continue
            }
            if (index(line, "listen 127.0.0.1:18787;") > 0) {
                line = replace_lit(line, "listen 127.0.0.1:18787;", "listen 127.0.0.1:" gateway_port ";")
                c_le_gw_listen++
                print line; continue
            }
            if (index(line, "listen 127.0.0.1:18790;") > 0) {
                line = replace_lit(line, "listen 127.0.0.1:18790;", "listen 127.0.0.1:" gitea_port ";")
                c_le_gitea_listen++
                print line; continue
            }
            if (index(line, "web-client.skynet-agent-core.svc.cluster.local:18788") > 0) {
                line = replace_lit(line, "web-client.skynet-agent-core.svc.cluster.local:18788", "web-client." core_ns ".svc.cluster.local:" web_port)
                c_le_web_up++
                print line; continue
            }
            if (index(line, "gateway.skynet-agent-core.svc.cluster.local:18787") > 0) {
                line = replace_lit(line, "gateway.skynet-agent-core.svc.cluster.local:18787", "gateway." core_ns ".svc.cluster.local:18787")
                c_le_gw_up++
                print line; continue
            }
            if (index(line, "gitea.skynet-agent-core.svc.cluster.local:3000") > 0) {
                line = replace_lit(line, "gitea.skynet-agent-core.svc.cluster.local:3000", "gitea." core_ns ".svc.cluster.local:3000")
                c_le_gitea_up++
                print line; continue
            }
        } else if (kind == "Service" && name == "web-client") {
            if (line ~ /^    port: 18788$/) {
                line = replace_lit(line, "18788", web_port)
                c_web_svc_port++
                print line; continue
            }
            if (line ~ /^    targetPort: 18788$/) {
                line = replace_lit(line, "18788", web_port)
                c_web_svc_target++
                print line; continue
            }
        } else if (kind == "Deployment" && name == "web-client") {
            if (line ~ /containerPort: 18788$/) {
                line = replace_lit(line, "18788", web_port)
                c_web_cport++
                print line; continue
            }
        } else if (kind == "NetworkPolicy" && name == "web-client-ingress") {
            if (line ~ /port: 18788$/) {
                line = replace_lit(line, "18788", web_port)
                c_web_np_port++
                print line; continue
            }
        }

        print replace_tokens(line)
    }
    doc_n = 0
    kind = ""
    name = ""
    in_meta = 0
}
BEGIN {
    doc_n = 0; kind = ""; name = ""; in_meta = 0
    n_tok = 6
    tok_from[1] = "registry.skynet-registry.svc:15000"; tok_to[1] = registry;     tok_len[1] = length(tok_from[1])
    tok_from[2] = "skynet-agent-core";                  tok_to[2] = core_ns;      tok_len[2] = length(tok_from[2])
    tok_from[3] = "skynet-agent-apps";                  tok_to[3] = apps_ns;      tok_len[3] = length(tok_from[3])
    tok_from[4] = "skynet-agent";                       tok_to[4] = project;      tok_len[4] = length(tok_from[4])
    tok_from[5] = "10.43.0.10";                         tok_to[5] = dns_resolver; tok_len[5] = length(tok_from[5])
    tok_from[6] = "10.42.0.1/32";                       tok_to[6] = entry_cidr;   tok_len[6] = length(tok_from[6])
}
/^---$/ {
    process_doc()
    print "---"
    next
}
{
    doc_lines[++doc_n] = $0
    if ($0 ~ /^kind: /) {
        kind = substr($0, 7)
        in_meta = 0
    } else if ($0 == "metadata:") {
        in_meta = 1
    } else if (in_meta && $0 ~ /^  name: /) {
        name = substr($0, 9)
    } else if (in_meta && $0 ~ /^[^ ]/) {
        in_meta = 0
    }
}
END {
    process_doc()
    err = ""
    if (c_le_web_listen != 1) err = err " local-entry-nginx.web_listen(" c_le_web_listen+0 ")"
    if (c_le_gw_listen != 1) err = err " local-entry-nginx.gateway_listen(" c_le_gw_listen+0 ")"
    if (c_le_gitea_listen != 1) err = err " local-entry-nginx.gitea_listen(" c_le_gitea_listen+0 ")"
    if (c_le_web_up != 1) err = err " local-entry-nginx.web_upstream(" c_le_web_up+0 ")"
    if (c_le_gw_up != 1) err = err " local-entry-nginx.gateway_upstream(" c_le_gw_up+0 ")"
    if (c_le_gitea_up != 1) err = err " local-entry-nginx.gitea_upstream(" c_le_gitea_up+0 ")"
    if (c_le_web_env != 1) err = err " local-entry.LOCAL_WEB_LISTEN(" c_le_web_env+0 ")"
    if (c_le_gw_env != 1) err = err " local-entry.LOCAL_GATEWAY_LISTEN(" c_le_gw_env+0 ")"
    if (c_le_gitea_env != 1) err = err " local-entry.LOCAL_GITEA_REGISTRY_LISTEN(" c_le_gitea_env+0 ")"
    if (c_web_svc_port != 1) err = err " svc/web-client.port(" c_web_svc_port+0 ")"
    if (c_web_svc_target != 1) err = err " svc/web-client.targetPort(" c_web_svc_target+0 ")"
    if (c_web_cport != 1) err = err " deploy/web-client.containerPort(" c_web_cport+0 ")"
    if (c_web_env != 1) err = err " deploy/web-client.WEB_CLIENT_PORT(" c_web_env+0 ")"
    if (c_web_gw_up != 1) err = err " deploy/web-client.GATEWAY_UPSTREAM(" c_web_gw_up+0 ")"
    if (c_web_np_port != 1) err = err " np/web-client-ingress.port(" c_web_np_port+0 ")"
    if (c_ac_web_target != 1) err = err " deploy/app-center.PLATFORM_WEB_TARGET(" c_ac_web_target+0 ")"
    if (c_ac_web_entry != 1) err = err " deploy/app-center.WEB_ENTRY_PORT(" c_ac_web_entry+0 ")"
    if (c_agent_ref != 1) err = err " deploy/app-center.APP_CENTER_PLATFORM_APPS(" c_agent_ref+0 ")"
    if (c_public_origin != 1) err = err " deploy/web-client.PUBLIC_ORIGIN(" c_public_origin+0 ")"
    if (c_real_ip != 1) err = err " deploy/web-client.REAL_IP_HEADER(" c_real_ip+0 ")"
    if (err != "") {
        print "K8s 清单渲染失败：以下必需字段未精确匹配:" err > "/dev/stderr"
        exit 1
    }
}')

# 拆分已渲染清单：Namespace 仅在明确不存在时通过 create 创建，绝不对已有 Namespace 执行 apply 覆盖；
# 其余资源按需进一步拆分 local-entry 供向导同端口交接。
extract_rendered_docs() {
    _mode=$1
    printf '%s\n' "$rendered" | awk -v mode="$_mode" -v core_ns="$core_ns" -v apps_ns="$apps_ns" '
    function flush_doc(    i, keep) {
        if (doc_n == 0) return
        keep = 0
        if (mode == "ns_core") {
            keep = (kind == "Namespace" && name == core_ns)
        } else if (mode == "ns_apps") {
            keep = (kind == "Namespace" && name == apps_ns)
        } else if (mode == "workloads") {
            keep = (kind != "Namespace")
        } else if (mode == "core_no_entry") {
            is_entry = (kind == "Deployment" && name == "local-entry") || (kind == "ConfigMap" && name == "local-entry-nginx")
            keep = (kind != "Namespace" && !is_entry)
        } else if (mode == "entry") {
            keep = (kind == "Deployment" && name == "local-entry") || (kind == "ConfigMap" && name == "local-entry-nginx")
        }
        if (keep) {
            if (emitted++) print "---"
            for (i = 1; i <= doc_n; i++) print doc_lines[i]
        }
        doc_n = 0; kind = ""; name = ""; in_meta = 0
    }
    /^---$/ { flush_doc(); next }
    {
        doc_lines[++doc_n] = $0
        if ($0 ~ /^kind: /) { kind = substr($0, 7); in_meta = 0 }
        else if ($0 == "metadata:") { in_meta = 1 }
        else if (in_meta && $0 ~ /^  name: /) { name = substr($0, 9) }
        else if (in_meta && $0 ~ /^[^ ]/) { in_meta = 0 }
    }
    END { flush_doc() }'
}

rendered_ns_core=$(extract_rendered_docs ns_core)
rendered_ns_apps=$(extract_rendered_docs ns_apps)
if [ -z "$rendered_ns_core" ] || [ -z "$rendered_ns_apps" ]; then
    echo "K8s 清单拆分失败：缺少核心或应用 Namespace 文档" >&2
    exit 1
fi

# 阶段信号 1：镜像构建、推送与清单渲染全部就绪，向导在收到此信号后完成最终复核并写入 Secret 与部署文件。
_write_timeout_sec="${SKYNET_WIZARD_WRITE_HANDSHAKE_TIMEOUT_SEC:-360}"
wizard_handshake "READY_FOR_WRITE" "PROCEED_WRITE" "$_write_timeout_sec"

# 写入前再次核验目标集群、命名空间与准入策略归属未发生漂移。
SKYNET_EXPECTED_CONTEXT="$SKYNET_PINNED_CONTEXT"
SKYNET_EXPECTED_CLUSTER_NAME="$SKYNET_PINNED_CLUSTER_NAME"
SKYNET_EXPECTED_CLUSTER_SERVER="$SKYNET_PINNED_CLUSTER_SERVER"
SKYNET_EXPECTED_CLUSTER_UID="${SKYNET_HANDSHAKE_CLUSTER_UID:-$SKYNET_PINNED_CLUSTER_UID}"
skynet_target_resolve "$SKYNET_PINNED_CONTEXT" "${SKYNET_BOUND_CLUSTER_UID:-}"
skynet_target_check_policies "$project" "$core_ns" "$apps_ns"

_exp_core_uid="$SKYNET_INITIAL_CORE_NS_UID"
if [ "$wizard_handshake_enabled" = "1" ] && [ -n "$SKYNET_HANDSHAKE_CORE_NS_UID" ]; then
    _exp_core_uid="$SKYNET_HANDSHAKE_CORE_NS_UID"
elif [ "$SKYNET_INITIAL_CORE_NS_EXISTS" = "0" ]; then
    _exp_core_uid="ABSENT"
fi
_exp_apps_uid="$SKYNET_INITIAL_APPS_NS_UID"
if [ "$SKYNET_INITIAL_APPS_NS_EXISTS" = "0" ]; then
    _exp_apps_uid="ABSENT"
fi
skynet_target_check_namespaces "$project" "$core_ns" "$apps_ns" "$_exp_core_uid" "$_exp_apps_uid"

# 仅对明确不存在的正式 Namespace 使用原清单 create，冲突立即失败，绝不接管突发同名空间。
if [ "$SKYNET_CORE_NS_EXISTS" = "0" ]; then
    printf '%s\n' "$rendered_ns_core" | kctl create -f - >/dev/null
    skynet_target_check_namespaces "$project" "$core_ns" "$apps_ns" "" "$_exp_apps_uid"
fi
if [ "$SKYNET_APPS_NS_EXISTS" = "0" ]; then
    printf '%s\n' "$rendered_ns_apps" | kctl create -f - >/dev/null
    skynet_target_check_namespaces "$project" "$core_ns" "$apps_ns" "$SKYNET_CORE_NS_UID" ""
fi

_rc=0
skynet_target_get_optional -n "$core_ns" secret skynet-cluster-key -o name || _rc=$?
if [ "$_rc" -eq 1 ]; then
    echo "读取 ${core_ns}/secret/skynet-cluster-key 失败：${SKYNET_LAST_ERR}" >&2
    exit 1
elif [ "$_rc" -eq 2 ]; then
    cluster_key=$(run_clean_fds openssl rand -hex 32)
    kctl -n "$core_ns" create secret generic skynet-cluster-key \
        --from-literal="gateway.key=${cluster_key}" >/dev/null
fi

if [ "$deploy_mode" = "local" ]; then
    _rc=0
    skynet_target_get_optional -n "$core_ns" secret skynet-mongo-config -o name || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        echo "读取 ${core_ns}/secret/skynet-mongo-config 失败：${SKYNET_LAST_ERR}" >&2
        exit 1
    elif [ "$_rc" -eq 2 ]; then
        _p_err=$(mktemp "${TMPDIR:-/tmp}/skynet-pvc-err.XXXXXX")
        _p_out=$(mktemp "${TMPDIR:-/tmp}/skynet-pvc-out.XXXXXX")
        if ! kctl -n "$core_ns" get pvc -l skynet.io/component=mongodb -o name >"$_p_out" 2>"$_p_err"; then
            echo "读取 ${core_ns} MongoDB PVC 失败：$(cat "$_p_err")" >&2
            rm -f "$_p_out" "$_p_err"
            exit 1
        fi
        existing_mongo_pvc=$(cat "$_p_out")
        rm -f "$_p_out" "$_p_err"
        if [ -n "$existing_mongo_pvc" ]; then
            echo "检测到 ${core_ns} 已存在内置 MongoDB 数据卷（${existing_mongo_pvc}）但缺少 skynet-mongo-config Secret；为避免随机生成不匹配的新密码导致连库失败，已中止启动。请恢复原 skynet-mongo-config Secret，或确认清理旧数据卷后再重新初始化。" >&2
            exit 1
        fi
        _brc=0
        skynet_target_get_optional -n "$core_ns" secret skynet-mongo-config-builtin-backup -o name || _brc=$?
        if [ "$_brc" -eq 1 ]; then
            echo "读取 ${core_ns}/secret/skynet-mongo-config-builtin-backup 失败：${SKYNET_LAST_ERR}" >&2
            exit 1
        elif [ "$_brc" -eq 0 ]; then
            echo "检测到 ${core_ns} 已存在 skynet-mongo-config-builtin-backup 备份但缺少活动 skynet-mongo-config Secret；禁止自动生成新密码，请核查后通过 ./server/setup-ui.sh 处理。" >&2
            exit 1
        fi
        mongo_pass=$(run_clean_fds openssl rand -hex 32)
        kctl -n "$core_ns" create secret generic skynet-mongo-config \
            --from-literal="host=mongodb.${core_ns}.svc" \
            --from-literal="port=27017" \
            --from-literal="username=root" \
            --from-literal="authdb=admin" \
            --from-literal="name=skynet_agent" \
            --from-literal="password=${mongo_pass}" >/dev/null
    fi

    _rc=0
    skynet_target_get_optional -n "$core_ns" secret skynet-gitea-admin -o name || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        echo "读取 ${core_ns}/secret/skynet-gitea-admin 失败：${SKYNET_LAST_ERR}" >&2
        exit 1
    elif [ "$_rc" -eq 2 ]; then
        _p_err=$(mktemp "${TMPDIR:-/tmp}/skynet-pvc-err.XXXXXX")
        _p_out=$(mktemp "${TMPDIR:-/tmp}/skynet-pvc-out.XXXXXX")
        if ! kctl -n "$core_ns" get pvc -l skynet.io/component=gitea -o name >"$_p_out" 2>"$_p_err"; then
            echo "读取 ${core_ns} Gitea PVC 失败：$(cat "$_p_err")" >&2
            rm -f "$_p_out" "$_p_err"
            exit 1
        fi
        existing_gitea_pvc=$(cat "$_p_out")
        rm -f "$_p_out" "$_p_err"
        if [ -n "$existing_gitea_pvc" ]; then
            echo "检测到 ${core_ns} 已存在内置 Gitea 数据卷（${existing_gitea_pvc}）但缺少 skynet-gitea-admin Secret；为避免随机生成不匹配的新密码导致 Gitea 管理员认证失败，已中止启动。请恢复原 skynet-gitea-admin Secret，或确认清理旧数据卷后再重新初始化。" >&2
            exit 1
        fi
        _brc=0
        skynet_target_get_optional -n "$core_ns" secret skynet-gitea-admin-builtin-backup -o name || _brc=$?
        if [ "$_brc" -eq 1 ]; then
            echo "读取 ${core_ns}/secret/skynet-gitea-admin-builtin-backup 失败：${SKYNET_LAST_ERR}" >&2
            exit 1
        elif [ "$_brc" -eq 0 ]; then
            echo "检测到 ${core_ns} 已存在 skynet-gitea-admin-builtin-backup 备份但缺少活动 skynet-gitea-admin Secret；禁止自动生成新密码，请核查后通过 ./server/setup-ui.sh 处理。" >&2
            exit 1
        fi
        gitea_pass=$(run_clean_fds openssl rand -hex 32)
        kctl -n "$core_ns" create secret generic skynet-gitea-admin \
            --from-literal="url=http://gitea.${core_ns}.svc:3000" \
            --from-literal="org=skynet-apps" \
            --from-literal="registry_host=gitea.${core_ns}.svc:3000" \
            --from-literal="insecure=1" \
            --from-literal="username=skynet-admin" \
            --from-literal="password=${gitea_pass}" >/dev/null
    fi
else
    _rc=0
    skynet_target_get_optional -n "$core_ns" secret skynet-mongo-config -o name || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        echo "读取 ${core_ns}/secret/skynet-mongo-config 失败：${SKYNET_LAST_ERR}" >&2
        exit 1
    elif [ "$_rc" -eq 2 ]; then
        echo "external-local 模式缺少 ${core_ns}/skynet-mongo-config Secret，请先运行 ./server/setup-ui.sh" >&2
        exit 1
    fi
    _rc=0
    skynet_target_get_optional -n "$core_ns" secret skynet-gitea-admin -o name || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        echo "读取 ${core_ns}/secret/skynet-gitea-admin 失败：${SKYNET_LAST_ERR}" >&2
        exit 1
    elif [ "$_rc" -eq 2 ]; then
        echo "external-local 模式缺少 ${core_ns}/skynet-gitea-admin Secret，请先运行 ./server/setup-ui.sh" >&2
        exit 1
    fi
fi

# 若向导在 PROCEED_WRITE 中传入已写入的 Secret 版本号，核对集群结果与刚写入版本一致再继续。
if [ "$wizard_handshake_enabled" = "1" ]; then
    if [ -n "$SKYNET_HANDSHAKE_MONGO_RV" ]; then
        _cur_m_rv=$(kctl -n "$core_ns" get secret skynet-mongo-config -o jsonpath='{.metadata.resourceVersion}')
        if [ "$_cur_m_rv" != "$SKYNET_HANDSHAKE_MONGO_RV" ]; then
            echo "skynet-mongo-config 版本与向导写入回执不一致（期望=${SKYNET_HANDSHAKE_MONGO_RV}，实际=${_cur_m_rv:-空}），已中止继续应用清单" >&2
            exit 1
        fi
    fi
    if [ -n "$SKYNET_HANDSHAKE_GITEA_RV" ]; then
        _cur_g_rv=$(kctl -n "$core_ns" get secret skynet-gitea-admin -o jsonpath='{.metadata.resourceVersion}')
        if [ "$_cur_g_rv" != "$SKYNET_HANDSHAKE_GITEA_RV" ]; then
            echo "skynet-gitea-admin 版本与向导写入回执不一致（期望=${SKYNET_HANDSHAKE_GITEA_RV}，实际=${_cur_g_rv:-空}），已中止继续应用清单" >&2
            exit 1
        fi
    fi
fi

# 仅在向导明确确认由内置切向外部（cleanupBuiltin=1）时停用并删除旧内置工作负载（默认保留原 PVC）；
# 外部模式普通重启绝不清理管理员可能临时恢复的内置服务，且删除失败必须报出不吞错。
cleanup_builtin_workloads() {
    for sts in gitea mongodb; do
        _rc=0
        skynet_target_get_optional -n "$core_ns" statefulset "$sts" -o name || _rc=$?
        if [ "$_rc" -eq 1 ]; then
            echo "查询待停用的内置 StatefulSet/${sts} 失败：${SKYNET_LAST_ERR}" >&2
            exit 1
        elif [ "$_rc" -eq 0 ]; then
            kctl -n "$core_ns" scale "statefulset/${sts}" --replicas=0 >/dev/null
            kctl -n "$core_ns" wait --for=delete "pod/${sts}-0" --timeout=60s >/dev/null
        fi
    done
    kctl -n "$core_ns" delete --ignore-not-found \
        statefulset/gitea service/gitea networkpolicy/gitea-ingress \
        statefulset/mongodb service/mongodb networkpolicy/mongodb-ingress >/dev/null
    leftover_pvcs=$(kctl -n "$core_ns" get pvc -l 'skynet.io/component in (mongodb,gitea)' -o name 2>/dev/null || true)
    if [ -n "$leftover_pvcs" ]; then
        echo "提示：已切换至 external-local 并停用旧内置工作负载；保留以下原有 PVC（确认不再需要后可手动删除）：" >&2
        printf '%s\n' "$leftover_pvcs" >&2
    fi
}

if [ "$deploy_mode" = "external-local" ] && [ "$wizard_handshake_enabled" = "1" ] && [ "$SKYNET_HANDSHAKE_CLEANUP_BUILTIN" = "1" ]; then
    cleanup_builtin_workloads
fi

# 向导模式下将 local-entry 拆分到端口交接之后再首次应用，确保交接发生在包含 local-entry 的清单应用之前；
# 普通直接运行 ./server/start.sh 一次应用除 Namespace 外的全部清单。
if [ "$wizard_handshake_enabled" = "1" ]; then
    rendered_core=$(extract_rendered_docs core_no_entry)
    rendered_entry=$(extract_rendered_docs entry)
    printf '%s\n' "$rendered_core" | kctl apply -f - >/dev/null
else
    rendered_workloads=$(extract_rendered_docs workloads)
    printf '%s\n' "$rendered_workloads" | kctl apply -f - >/dev/null
fi

# 外部模式为 app-builder 补充仅指向外部 Gitea CIDR 与端口的附加 Egress NetworkPolicy；内置模式清理该附加策略。
sync_app_builder_external_egress() {
    if [ "$deploy_mode" != "external-local" ]; then
        kctl -n "$core_ns" delete --ignore-not-found networkpolicy/app-builder-external-gitea-egress >/dev/null 2>&1 || true
        return 0
    fi
    gitea_url=$(kctl -n "$core_ns" get secret skynet-gitea-admin -o jsonpath='{.data.url}' 2>/dev/null | base64 -d | tr -d '\r\n' || true)
    raw_cidrs=$(kctl -n "$core_ns" get secret skynet-gitea-admin -o jsonpath='{.data.egress_cidrs}' 2>/dev/null | base64 -d | tr -d '\r\n' || true)
    if [ -z "$raw_cidrs" ]; then
        raw_cidrs="${GITEA_EGRESS_CIDRS:-}"
    fi
    if [ -z "$raw_cidrs" ]; then
        echo "external-local 模式缺少外部 Gitea 稳定 IP/CIDR（skynet-gitea-admin/egress_cidrs 或 GITEA_EGRESS_CIDRS）" >&2
        exit 1
    fi
    gitea_port=$(printf '%s' "$gitea_url" | sed -n 's#^https\{0,1\}://[^/:]*:\([0-9][0-9]*\).*#\1#p')
    if [ -z "$gitea_port" ]; then
        case "$gitea_url" in
            https://*) gitea_port=443 ;;
            *) gitea_port=80 ;;
        esac
    fi
    to_yaml=""
    for entry in $(printf '%s' "$raw_cidrs" | tr ',' ' '); do
        case "$entry" in
            */*) cidr="$entry" ;;
            *) cidr="${entry}/32" ;;
        esac
        to_yaml="${to_yaml}        - ipBlock:
            cidr: ${cidr}
"
    done
    kctl apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: app-builder-external-gitea-egress
  namespace: ${core_ns}
  labels:
    skynet.io/project: ${project}
spec:
  podSelector:
    matchLabels:
      skynet.io/component: app-builder
  policyTypes: [Egress]
  egress:
    - to:
${to_yaml}      ports:
        - protocol: TCP
          port: ${gitea_port}
EOF
}
sync_app_builder_external_egress

# 平台基础镜像仓（例如本机 k3s hostNetwork registry）的 Pod IP 可能是宿主机 IP，namespaceSelector 无法匹配；
# 按实际 Service Endpoints / ClusterIP（或显式 REGISTRY_EGRESS_CIDRS）精确放行单端口 TCP 出网。
sync_app_builder_registry_egress() {
    reg_host="${registry%%:*}"
    reg_port="${registry##*:}"
    if [ "$reg_port" = "$registry" ] || [ -z "$reg_port" ]; then
        reg_port=443
    fi
    reg_cidrs="${REGISTRY_EGRESS_CIDRS:-}"
    if [ -z "$reg_cidrs" ]; then
        case "$reg_host" in
            *.svc|*.svc.cluster.local)
                reg_svc="${reg_host%%.*}"
                reg_rest="${reg_host#*.}"
                reg_ns="${reg_rest%%.*}"
                ep_ips=$(kctl -n "$reg_ns" get endpoints "$reg_svc" -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)
                svc_ip=$(kctl -n "$reg_ns" get service "$reg_svc" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
                for ip in $ep_ips $svc_ip; do
                    case "$ip" in
                        ""|None) ;;
                        *) reg_cidrs="${reg_cidrs} ${ip}/32" ;;
                    esac
                done
                ;;
        esac
    fi
    if [ -z "$(printf '%s' "$reg_cidrs" | tr -d ' \t\r\n')" ]; then
        kctl -n "$core_ns" delete --ignore-not-found networkpolicy/app-builder-registry-egress >/dev/null 2>&1 || true
        return 0
    fi
    reg_to_yaml=""
    for entry in $(printf '%s' "$reg_cidrs" | tr ',' ' '); do
        case "$entry" in
            */*) cidr="$entry" ;;
            *) cidr="${entry}/32" ;;
        esac
        reg_to_yaml="${reg_to_yaml}        - ipBlock:
            cidr: ${cidr}
"
    done
    kctl apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: app-builder-registry-egress
  namespace: ${core_ns}
  labels:
    skynet.io/project: ${project}
spec:
  podSelector:
    matchLabels:
      skynet.io/component: app-builder
  policyTypes: [Egress]
  egress:
    - to:
${reg_to_yaml}      ports:
        - protocol: TCP
          port: ${reg_port}
EOF
}
sync_app_builder_registry_egress

# 若此前通过 control.sh stop 缩容为 0，启动时恢复副本数；内置模式先确保 MongoDB 与 Gitea 就绪。
if [ "$deploy_mode" = "local" ]; then
    kctl -n "$core_ns" scale statefulset/mongodb --replicas=1 >/dev/null
    kctl -n "$core_ns" rollout status statefulset/mongodb --timeout=120s >/dev/null
    kctl -n "$core_ns" scale statefulset/gitea --replicas=1 >/dev/null
    kctl -n "$core_ns" rollout status statefulset/gitea --timeout=180s >/dev/null
fi

# 绑定 MongoDB/Gitea Secret 版本号到核心 Pod 模板注解，首次安装也必须成功读取并记录两份版本，禁止忽略失败。
mongo_rv=$(kctl -n "$core_ns" get secret skynet-mongo-config -o jsonpath='{.metadata.resourceVersion}')
gitea_rv=$(kctl -n "$core_ns" get secret skynet-gitea-admin -o jsonpath='{.metadata.resourceVersion}')
if [ -z "$mongo_rv" ] || [ -z "$gitea_rv" ]; then
    echo "无法读取活动基础设施 Secret 的 resourceVersion（mongo=${mongo_rv:-空}, gitea=${gitea_rv:-空}），已中止启动" >&2
    exit 1
fi
infra_secret_rv="${mongo_rv}-${gitea_rv}"

# 按依赖顺序启动并就绪：先 App Center，再 Sandbox Manager 与 Gateway，避免启动期争抢未就绪集群端。
kctl -n "$core_ns" patch deployment/app-center --type=merge \
    -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"skynet.io/infra-secret-rv\":\"${infra_secret_rv}\"}}}}}" >/dev/null
kctl -n "$core_ns" scale deployment/app-center --replicas=1 >/dev/null
if [ "$skip_build" != "1" ]; then
    kctl -n "$core_ns" rollout restart deployment/app-center >/dev/null
fi
kctl -n "$core_ns" rollout status deployment/app-center --timeout=180s >/dev/null

for dep in app-builder sandbox-manager gateway; do
    if [ "$dep" != "sandbox-manager" ]; then
        kctl -n "$core_ns" patch "deployment/${dep}" --type=merge \
            -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"skynet.io/infra-secret-rv\":\"${infra_secret_rv}\"}}}}}" >/dev/null
    fi
    kctl -n "$core_ns" scale "deployment/${dep}" --replicas=1 >/dev/null
    if [ "$skip_build" != "1" ]; then
        kctl -n "$core_ns" rollout restart "deployment/${dep}" >/dev/null
    fi
done
kctl -n "$core_ns" rollout status deployment/app-builder --timeout=120s >/dev/null
kctl -n "$core_ns" rollout status deployment/sandbox-manager --timeout=120s >/dev/null
kctl -n "$core_ns" rollout status deployment/gateway --timeout=120s >/dev/null

# 先确保普通 Pod web-client 就绪（升级旧集群时先释放宿主机端口），再启动本机回环转发 local-entry。
kctl -n "$core_ns" scale deployment/web-client --replicas=1 >/dev/null
if [ "$skip_build" != "1" ]; then
    kctl -n "$core_ns" rollout restart deployment/web-client >/dev/null
fi
if ! kctl -n "$core_ns" rollout status deployment/web-client --timeout=120s >/dev/null; then
    echo "Web 客户端启动失败；Gateway 已运行，可用 kubectl --context ${SKYNET_PINNED_CONTEXT} -n ${core_ns} logs deploy/web-client 排查" >&2
    exit 1
fi

# 阶段信号 2：所有非入口工作负载就绪，即将首次应用并拉起包含 local-entry 的清单；
# 向导在此信号后关闭监听套接字（保留进度响应与项目互斥）再回复 PROCEED_HANDOFF。
wizard_handshake "READY_FOR_HANDOFF" "PROCEED_HANDOFF" 60
if [ "$wizard_handshake_enabled" = "1" ]; then
    printf '%s\n' "$rendered_entry" | kctl apply -f - >/dev/null
fi
entry_cm_rv=$(kctl -n "$core_ns" get configmap local-entry-nginx -o jsonpath='{.metadata.resourceVersion}')
if [ -z "$entry_cm_rv" ]; then
    echo "无法读取 ${core_ns}/configmap/local-entry-nginx 的 resourceVersion" >&2
    exit 1
fi
kctl -n "$core_ns" patch deployment/local-entry --type=merge \
    -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"skynet.io/config-rv\":\"${entry_cm_rv}\"}}}}}" >/dev/null
kctl -n "$core_ns" scale deployment/local-entry --replicas=1 >/dev/null
if [ "$skip_build" != "1" ]; then
    kctl -n "$core_ns" rollout restart deployment/local-entry >/dev/null
fi
if ! kctl -n "$core_ns" rollout status deployment/local-entry --timeout=120s >/dev/null; then
    echo "本机入口转发 local-entry 启动失败，可用 kubectl --context ${SKYNET_PINNED_CONTEXT} -n ${core_ns} logs deploy/local-entry 排查" >&2
    exit 1
fi
