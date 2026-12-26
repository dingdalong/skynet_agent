#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

# 仅在调用方未通过环境变量覆盖时加载本地部署状态 server/.deploy.env（gitignored）。
deploy_env_file="${DEPLOY_ENV_FILE:-server/.deploy.env}"
if [ "${IGNORE_DEPLOY_ENV:-0}" != "1" ] && [ -f "$deploy_env_file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ""|\#*) continue ;;
        esac
        key=${line%%=*}
        val=${line#*=}
        case "$key" in
            *[!A-Za-z0-9_]*|"") continue ;;
        esac
        eval "cur=\${$key+set}"
        if [ -z "$cur" ]; then
            eval "export $key=\$val"
        fi
    done < "$deploy_env_file"
fi

deploy_mode="${DEPLOY_MODE:-local}"
case "$deploy_mode" in
    local|external-local) ;;
    *)
        echo "不支持的 DEPLOY_MODE: ${deploy_mode}（仅支持 local 或 external-local）" >&2
        exit 1
        ;;
esac

project=$(sh server/deploy/project-name.sh)
core_ns="${CORE_NAMESPACE:-${project}-core}"
apps_ns="${APPS_NAMESPACE:-${project}-apps}"
registry="${REGISTRY:-registry.skynet-registry.svc:15000}"
push_registry="${LOCAL_REGISTRY_PUSH:-127.0.0.1:15000}"
gateway_port="${GATEWAY_PORT:-18787}"
web_port="${WEB_CLIENT_PORT:-18788}"
gitea_registry_port="${GITEA_REGISTRY_ENTRY_PORT:-18790}"
entry_cidr="${LOCAL_ENTRY_CIDR:-10.42.0.1/32}"
skip_build="${SKIP_BUILD:-0}"
agent_push="${AGENT_PUSH_IMAGE:-${push_registry}/${project}-agent:local}"
agent_ref="${AGENT_REF:-${registry}/${agent_push#${push_registry}/}}"
overlay_dir="deploy/k8s/overlays/${deploy_mode}"

kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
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
    make -C server env-images
    make -C server/platform_sdk ENV_IMAGE_DEP= images
    make -C server/platform_sdk ENV_IMAGE_DEP= ENV_DEV_DEP= dev-image
    k8s_tools_image=$(sh server/env/env-images.sh image k8s-tools)
    sh deploy/docker-build.sh --load --provenance=false -f client/Dockerfile --target app-toolchain \
        -t skynet-client-app-toolchain:local .
    BUILD_NETWORK=none sh deploy/docker-build.sh --load \
        --build-arg "PLATFORM_ENV_K8S_TOOLS_IMAGE=${k8s_tools_image}" \
        -f server/app_center/Dockerfile --target app-center \
        -t "${push_registry}/skynet-platform-app-center:local" .
    BUILD_NETWORK=none sh deploy/docker-build.sh --load \
        --build-arg "PLATFORM_ENV_K8S_TOOLS_IMAGE=${k8s_tools_image}" \
        -f server/app_builder/Dockerfile --target app-builder \
        -t "${push_registry}/skynet-platform-app-builder:local" .
    BUILD_NETWORK=none sh deploy/docker-build.sh --load \
        --build-arg "PLATFORM_ENV_K8S_TOOLS_IMAGE=${k8s_tools_image}" \
        -f server/sandbox_manager/Dockerfile --target sandbox-manager \
        -t "${push_registry}/skynet-platform-sandbox-manager:local" .
    BUILD_NETWORK=none sh deploy/docker-build.sh --load \
        -f server/gateway/Dockerfile --target gateway \
        -t "${push_registry}/skynet-platform-gateway:local" .
    sh deploy/docker-build.sh --load -f client/Dockerfile --target web \
        -t "${push_registry}/skynet-platform-web-client:local" .

    ws_push="${push_registry}/${project}-agent-workspace:local"
    br_push="${push_registry}/${project}-agent-browser:local"
    ws_ref="${registry}/${project}-agent-workspace:local"
    br_ref="${registry}/${project}-agent-browser:local"
    sdk_app_push="${push_registry}/skynet-platform-sdk-app:local"
    docker tag skynet-platform-sdk-app:local "$sdk_app_push"

    make -C server/agent \
        AGENT_IMAGE="$agent_push" \
        AGENT_WORKSPACE_IMAGE="$ws_ref" \
        AGENT_BROWSER_IMAGE="$br_ref" \
        build-agent
    make -C server/agent \
        AGENT_WORKSPACE_IMAGE="$ws_push" \
        CLIENT_APP_TOOLCHAIN_DEP= \
        build-agent-workspace
    make -C server/agent AGENT_BROWSER_IMAGE="$br_push" build-agent-browser

    for img in \
        "${push_registry}/skynet-platform-sdk-app:local" \
        "${push_registry}/skynet-platform-app-center:local" \
        "${push_registry}/skynet-platform-app-builder:local" \
        "${push_registry}/skynet-platform-sandbox-manager:local" \
        "${push_registry}/skynet-platform-gateway:local" \
        "${push_registry}/skynet-platform-web-client:local" \
        "$ws_push" "$br_push" "$agent_push"; do
        docker push "$img" >/dev/null
    done
fi

dns_resolver="${DNS_RESOLVER:-$(kctl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo 10.43.0.10)}"

# 先确保双 Namespace 存在，再按“已存在则不覆盖”初始化随机密钥与基础设施配置 Secret。
kctl apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${core_ns}
  labels:
    skynet.io/project: ${project}
    skynet.io/plane: core
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${apps_ns}
  labels:
    skynet.io/project: ${project}
    skynet.io/plane: apps
    pod-security.kubernetes.io/enforce: baseline
EOF

if ! kctl -n "$core_ns" get secret skynet-cluster-key >/dev/null 2>&1; then
    cluster_key=$(openssl rand -hex 32)
    kctl -n "$core_ns" create secret generic skynet-cluster-key \
        --from-literal="gateway.key=${cluster_key}" >/dev/null
fi

if [ "$deploy_mode" = "local" ]; then
    if ! kctl -n "$core_ns" get secret skynet-mongo-config >/dev/null 2>&1; then
        mongo_pass=$(openssl rand -hex 32)
        kctl -n "$core_ns" create secret generic skynet-mongo-config \
            --from-literal="host=mongodb.${core_ns}.svc" \
            --from-literal="port=27017" \
            --from-literal="username=root" \
            --from-literal="authdb=admin" \
            --from-literal="name=skynet_agent" \
            --from-literal="password=${mongo_pass}" >/dev/null
    fi
    if ! kctl -n "$core_ns" get secret skynet-gitea-admin >/dev/null 2>&1; then
        gitea_pass=$(openssl rand -hex 32)
        kctl -n "$core_ns" create secret generic skynet-gitea-admin \
            --from-literal="url=http://gitea.${core_ns}.svc:3000" \
            --from-literal="org=skynet-apps" \
            --from-literal="registry_host=gitea.${core_ns}.svc:3000" \
            --from-literal="insecure=1" \
            --from-literal="username=skynet-admin" \
            --from-literal="password=${gitea_pass}" >/dev/null
    fi
else
    if ! kctl -n "$core_ns" get secret skynet-mongo-config >/dev/null 2>&1; then
        echo "external-local 模式缺少 ${core_ns}/skynet-mongo-config Secret，请先运行 ./server/setup-ui.sh 或手动创建" >&2
        exit 1
    fi
    if ! kctl -n "$core_ns" get secret skynet-gitea-admin >/dev/null 2>&1; then
        echo "external-local 模式缺少 ${core_ns}/skynet-gitea-admin Secret，请先运行 ./server/setup-ui.sh 或手动创建" >&2
        exit 1
    fi
fi

# 从 local 切换至 external-local 时，有序停掉并删除旧内置 MongoDB/Gitea 工作负载（默认保留旧 PVC 不误删数据）。
cleanup_builtin_workloads() {
    for sts in gitea mongodb; do
        if kctl -n "$core_ns" get "statefulset/${sts}" >/dev/null 2>&1; then
            kctl -n "$core_ns" scale "statefulset/${sts}" --replicas=0 >/dev/null 2>&1 || true
            kctl -n "$core_ns" wait --for=delete "pod/${sts}-0" --timeout=60s >/dev/null 2>&1 || true
        fi
    done
    kctl -n "$core_ns" delete --ignore-not-found \
        statefulset/gitea service/gitea networkpolicy/gitea-ingress \
        statefulset/mongodb service/mongodb networkpolicy/mongodb-ingress >/dev/null 2>&1 || true
    leftover_pvcs=$(kctl -n "$core_ns" get pvc -l 'skynet.io/component in (mongodb,gitea)' -o name 2>/dev/null || true)
    if [ -n "$leftover_pvcs" ]; then
        echo "提示：已切换至 external-local 并清理旧内置工作负载；保留以下原有 PVC（确认不再需要后可手动删除）：" >&2
        printf '%s\n' "$leftover_pvcs" >&2
    fi
}

if [ "$deploy_mode" = "external-local" ]; then
    cleanup_builtin_workloads
fi

rendered=$(kubectl kustomize "$overlay_dir" | sed \
    -e "s#registry\.skynet-registry\.svc:15000#${registry}#g" \
    -e "s#skynet-agent-core#${core_ns}#g" \
    -e "s#skynet-agent-apps#${apps_ns}#g" \
    -e "s#skynet-agent#${project}#g" \
    -e "s#${registry}/${project}-agent:local#${agent_ref}#g" \
    -e "s#127\.0\.0\.1:18787#127.0.0.1:${gateway_port}#g" \
    -e "s#127\.0\.0\.1:18790#127.0.0.1:${gitea_registry_port}#g" \
    -e "s#18788#${web_port}#g" \
    -e "s#10\.43\.0\.10#${dns_resolver}#g" \
    -e "s#10\.42\.0\.1/32#${entry_cidr}#g")

printf '%s\n' "$rendered" | kctl apply -f - >/dev/null

# 若此前通过 control.sh stop 缩容为 0，启动时恢复副本数；内置模式先确保 MongoDB 与 Gitea 就绪。
if [ "$deploy_mode" = "local" ]; then
    kctl -n "$core_ns" scale statefulset/mongodb --replicas=1 >/dev/null
    kctl -n "$core_ns" rollout status statefulset/mongodb --timeout=120s >/dev/null
    kctl -n "$core_ns" scale statefulset/gitea --replicas=1 >/dev/null
    kctl -n "$core_ns" rollout status statefulset/gitea --timeout=180s >/dev/null
fi

# 按依赖顺序启动并就绪：先 App Center，再 Sandbox Manager 与 Gateway，避免启动期争抢未就绪集群端。
kctl -n "$core_ns" scale deployment/app-center --replicas=1 >/dev/null
if [ "$skip_build" != "1" ]; then
    kctl -n "$core_ns" rollout restart deployment/app-center >/dev/null
fi
kctl -n "$core_ns" rollout status deployment/app-center --timeout=180s >/dev/null

for dep in app-builder sandbox-manager gateway; do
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
    echo "Web 客户端启动失败；Gateway 已运行，可用 kubectl -n ${core_ns} logs deploy/web-client 排查" >&2
    exit 1
fi
kctl -n "$core_ns" scale deployment/local-entry --replicas=1 >/dev/null
if [ "$skip_build" != "1" ]; then
    kctl -n "$core_ns" rollout restart deployment/local-entry >/dev/null
fi
if ! kctl -n "$core_ns" rollout status deployment/local-entry --timeout=120s >/dev/null; then
    echo "本机入口转发 local-entry 启动失败，可用 kubectl -n ${core_ns} logs deploy/local-entry 排查" >&2
    exit 1
fi
