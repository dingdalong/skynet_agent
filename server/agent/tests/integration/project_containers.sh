#!/bin/sh
# 在 K8s (k3s) 上经平台 Sandbox Manager 验证干净工作区镜像、账号 subPath 挂载、鉴权/subpath/并发限额、Landlock TCP 白名单、取消与空闲回收。
set -eu
cd "$(dirname "$0")/../../../.."

APP_PROJECT="skynet-test-work-$(openssl rand -hex 4)"
CORE_NS="${APP_PROJECT}-core"
APPS_NS="${APP_PROJECT}-apps"
APP_IMAGE=${1:?需要 Agent 仓库锁定镜像或推送引用}
SANDBOX_MANAGER_IMAGE=${SANDBOX_MANAGER_IMAGE:?需要外部传入 Sandbox Manager 测试镜像引用}
SDK_RUNTIME_IMAGE=${SDK_RUNTIME_IMAGE:?需要外部传入 platform_sdk runtime 测试镜像引用}
WS_PINNED=${WORKSPACE_PINNED_IMAGE:?需要外部传入带摘要的工作区镜像引用}

kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
}

sha256_str() {
    printf '%s' "$1" | openssl dgst -sha256 -r | awk '{print $1}'
}

APP_HASH=$(sha256_str "agent" | cut -c1-12)
APP_POD="app-${APP_HASH}-fake"
PVC_NAME="vol-${APP_HASH}"
tmp=$(mktemp -d)
token=$(openssl rand -hex 32)
cluster_key=$(openssl rand -hex 32)

cleanup() {
    result=$?
    trap - EXIT
    if [ "$result" -ne 0 ]; then
        kctl -n "$CORE_NS" logs pod/sandbox-manager --tail=40 >&2 2>/dev/null || true
        kctl -n "$CORE_NS" logs pod/fake-center --tail=30 >&2 2>/dev/null || true
        kctl -n "$APPS_NS" get pods -o wide >&2 2>/dev/null || true
    fi
    kctl delete validatingadmissionpolicybinding "${APP_PROJECT}-sandbox-guard" "${APP_PROJECT}-sandbox-exec-guard" --ignore-not-found >/dev/null 2>&1 || true
    kctl delete validatingadmissionpolicy "${APP_PROJECT}-sandbox-guard" "${APP_PROJECT}-sandbox-exec-guard" --ignore-not-found >/dev/null 2>&1 || true
    kctl delete namespace "$APPS_NS" "$CORE_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    rm -rf "$tmp"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf 'K8s 沙盒工作区验收子项目 %s (core=%s apps=%s)\n' "$APP_PROJECT" "$CORE_NS" "$APPS_NS" >&2

write_policies() {
    rev=$1
    ports_json=$2
    idle_sec=${3:-6}
    jq -n \
        --arg epoch "test-epoch" \
        --argjson rev "$rev" \
        --arg tok "$token" \
        --arg vol "$PVC_NAME" \
        --arg ws_img "$WS_PINNED" \
        --argjson ports "$ports_json" \
        --argjson idle "$idle_sec" \
        '{
            epoch: $epoch,
            revision: $rev,
            apps: {
                agent: {
                    app_id: "agent",
                    token: $tok,
                    volume_name: $vol,
                    sandboxes: {
                        max_concurrent: 2,
                        templates: {
                            workspace: {
                                idle_timeout_seconds: $idle,
                                egress: true,
                                egress_ports: $ports,
                                containers: [
                                    {
                                        name: "runner",
                                        image: $ws_img,
                                        image_id: $ws_img,
                                        user: "65532:65532",
                                        workdir: "/workspace",
                                        command: ["/usr/bin/tini", "--", "/usr/bin/sleep", "infinity"],
                                        memory_mib: 2048,
                                        tmpfs_mib: 512,
                                        mount_app_volumes: [
                                            {
                                                name: "workspace",
                                                mount_path: "/workspace",
                                                subpath_required: true,
                                                read_only: false
                                            }
                                        ]
                                    }
                                ],
                                channels: {
                                    exec: {
                                        container: "runner",
                                        argv: [
                                            "/usr/local/libexec/skynet/lua",
                                            "/usr/local/libexec/skynet/lua_lib/deploy/project/task.lua"
                                        ]
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }' >"$tmp/policies.json"
}

kctl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: ${CORE_NS}
  labels:
    skynet.io/project: ${APP_PROJECT}
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${APPS_NS}
  labels:
    skynet.io/project: ${APP_PROJECT}
YAML

# 应用 RBAC 与真实集群 VAP（分开渲染避免缺少 YAML 文档分隔符）
sed -e "s#skynet-agent-core#${CORE_NS}#g" -e "s#skynet-agent-apps#${APPS_NS}#g" -e "s#skynet-agent#${APP_PROJECT}#g" \
    deploy/k8s/base/rbac.yaml | kctl apply -f - >/dev/null
sed -e "s#skynet-agent-core#${CORE_NS}#g" -e "s#skynet-agent-apps#${APPS_NS}#g" -e "s#skynet-agent#${APP_PROJECT}#g" \
    deploy/k8s/base/admission-policy.yaml | kctl apply -f - >/dev/null

kctl -n "$CORE_NS" create secret generic skynet-cluster-key --from-literal="gateway.key=${cluster_key}" >/dev/null
kctl -n "$CORE_NS" create configmap fake-center-code \
    --from-file=config=server/agent/tests/integration/fake_center/config \
    --from-file=main.lua=server/agent/tests/integration/fake_center/main.lua >/dev/null
kctl -n "$APPS_NS" create configmap tool-probe-code \
    --from-file=tool_process.config=server/agent/tests/integration/tool_process.config \
    --from-file=tool_process_probe.lua=server/agent/tests/integration/tool_process_probe.lua >/dev/null

write_policies 1 '[53,80,443]' 6

kctl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${PVC_NAME}
  namespace: ${APPS_NS}
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Service
metadata:
  name: fake-center
  namespace: ${CORE_NS}
spec:
  selector:
    app: fake-center
  ports:
    - port: 18081
      targetPort: 18081
---
apiVersion: v1
kind: Pod
metadata:
  name: fake-center
  namespace: ${CORE_NS}
  labels:
    app: fake-center
spec:
  containers:
    - name: fake-center
      image: ${SDK_RUNTIME_IMAGE}
      imagePullPolicy: Always
      args: ["/fixture/fake_center/config"]
      env:
        - name: FAKE_CENTER_PORT
          value: "18081"
        - name: FAKE_CENTER_BIND
          value: "0.0.0.0"
        - name: CLUSTER_KEY_FILE
          value: /cluster/gateway.key
        - name: FAKE_POLICIES_FILE
          value: /tmp/policies.json
      volumeMounts:
        - name: cluster-key
          mountPath: /cluster
          readOnly: true
        - name: code
          mountPath: /fixture/fake_center
          readOnly: true
      readinessProbe:
        exec:
          command: ["test", "-f", "/tmp/fake-center-ready"]
        initialDelaySeconds: 1
        periodSeconds: 1
  volumes:
    - name: cluster-key
      secret:
        secretName: skynet-cluster-key
    - name: code
      configMap:
        name: fake-center-code
YAML

kctl -n "$CORE_NS" wait --for=condition=Ready pod/fake-center --timeout=60s >/dev/null
kctl -n "$CORE_NS" cp "$tmp/policies.json" fake-center:/tmp/policies.json >/dev/null

kctl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Service
metadata:
  name: sandbox-manager
  namespace: ${CORE_NS}
spec:
  selector:
    app: sandbox-manager
  ports:
    - name: tcp
      port: 18091
      targetPort: 18091
    - name: cluster
      port: 18092
      targetPort: 18092
---
apiVersion: v1
kind: Pod
metadata:
  name: sandbox-manager
  namespace: ${CORE_NS}
  labels:
    app: sandbox-manager
spec:
  serviceAccountName: sandbox-manager
  containers:
    - name: sandbox-manager
      image: ${SANDBOX_MANAGER_IMAGE}
      imagePullPolicy: Always
      env:
        - name: APP_PROJECT
          value: ${APP_PROJECT}
        - name: APPS_NAMESPACE
          value: ${APPS_NS}
        - name: CLUSTER_BIND_HOST
          value: 0.0.0.0
        - name: SANDBOX_MANAGER_LISTEN_HOST
          value: 0.0.0.0
        - name: SANDBOX_MANAGER_PORT
          value: "18091"
        - name: SANDBOX_MANAGER_CLUSTER_PORT
          value: "18092"
        - name: APP_CENTER_ADDR
          value: fake-center.${CORE_NS}.svc:18081
        - name: SANDBOX_MANAGER_REAP_INTERVAL_TICKS
          value: "100"
        - name: CLUSTER_KEY_FILE
          value: /cluster/gateway.key
      volumeMounts:
        - name: cluster-key
          mountPath: /cluster
          readOnly: true
      readinessProbe:
        exec:
          command: ["test", "-f", "/tmp/skynet-ready"]
        initialDelaySeconds: 1
        periodSeconds: 1
  volumes:
    - name: cluster-key
      secret:
        secretName: skynet-cluster-key
YAML

apply_app_pod() {
    kctl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ${APP_POD}
  namespace: ${APPS_NS}
  labels:
    skynet.io/role: app
    skynet.io/app: agent
    skynet.io/app-hash: ${APP_HASH}
spec:
  automountServiceAccountToken: false
  containers:
    - name: app
      image: ${APP_IMAGE}
      imagePullPolicy: Always
      command: ["/bin/sleep", "infinity"]
      volumeMounts:
        - name: app-vol
          mountPath: /work
        - name: probe
          mountPath: /opt/skynet/server/agent/tests/integration
          readOnly: true
  volumes:
    - name: app-vol
      persistentVolumeClaim:
        claimName: ${PVC_NAME}
    - name: probe
      configMap:
        name: tool-probe-code
YAML
}

apply_app_pod

kctl -n "$CORE_NS" wait --for=condition=Ready pod/sandbox-manager --timeout=60s >/dev/null
kctl -n "$APPS_NS" wait --for=condition=Ready "pod/${APP_POD}" --timeout=60s >/dev/null

SM_HOST="sandbox-manager.${CORE_NS}.svc"
SM_PORT=18091

client_lua='
package.cpath = "../skynet_base/luaclib/?.so;" .. package.cpath
local sock = require("posix.sys.socket")
local unistd = require("posix.unistd")
local host = assert(os.getenv("SM_HOST"))
local port = assert(tonumber(os.getenv("SM_PORT")))
local hs = assert(os.getenv("SM_HS"))
local payload = io.read("a")
local res = assert(sock.getaddrinfo(host, tostring(port), { family = sock.AF_INET, socktype = sock.SOCK_STREAM }))
local fd = assert(sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0))
assert(sock.connect(fd, res[1]))
local function write_all(buf)
    local off = 0
    while off < #buf do
        local n = assert(unistd.write(fd, buf, #buf - off, off))
        off = off + n
    end
end
write_all(string.pack(">I4", #hs) .. hs)
if #payload > 0 then
    local inner = string.pack(">I4", #payload) .. payload
    write_all(string.pack(">BI4", 4, #inner) .. inner)
end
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
    elseif kind == 6 then io.stderr:write("SANDBOX_ERR:" .. body .. "\n"); io.stderr:flush(); code = 6; break
    elseif kind == 3 then code = body:byte(1) or 125; break end
end
unistd.close(fd)
os.exit(code)
'

sm_call() {
    hs_json=$1
    kctl -n "$APPS_NS" exec -i "pod/${APP_POD}" -- env "SM_HOST=$SM_HOST" "SM_PORT=$SM_PORT" "SM_HS=$hs_json" \
        ../skynet_base/bin/lua -e "$client_lua"
}

workers() {
    kctl -n "$APPS_NS" get pods -l "skynet.io/sandbox-manager=${APP_PROJECT},skynet.io/role=sandbox" \
        --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true
}

key_aa="11111111111111111111111111111111"
key_bb="22222222222222222222222222222222"
key_cc="33333333333333333333333333333333"
dir_aa="aa/projects-by-id/$key_aa"
dir_bb="bb/projects-by-id/$key_bb"
dir_cc="cc/projects-by-id/$key_cc"
display_aa=测试呀

task() {
    owner=$1
    if [ "$owner" = aa ]; then
        dir=$dir_aa; pid="project/$key_aa"; display=$display_aa
    elif [ "$owner" = bb ]; then
        dir=$dir_bb; pid="project/$key_bb"; display=测试呀
    else
        dir=$dir_cc; pid="project/$key_cc"; display=测试呀
    fi
    hs=$(jq -cn \
        --arg tok "$token" --arg lk "$dir:$pid" --arg sp "$dir" --arg dn "$display" \
        '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,mountSubpaths:{workspace:$sp},display_name:$dn,channel:"exec"}')
    printf '%s' "$2" | sm_call "$hs"
}

shell_task() {
    job=$(jq -cn --arg script "$2" \
        '{kind:"shell",argv:["/bin/bash","--noprofile","--norc","-c",$script],cwd:"/workspace",timeout:10000}')
    task "$1" "$job"
}

kctl -n "$APPS_NS" exec "pod/${APP_POD}" -- sh -ec \
    "mkdir -p '/work/$dir_aa' '/work/$dir_bb' '/work/$dir_cc'"

# 1. 并发工作区隔离与同租约复用
shell_task aa 'pwd && echo aa > marker' >"$tmp/a" & a=$!
shell_task bb 'pwd && echo bb > marker' >"$tmp/b" & b=$!
shell_task aa 'pwd && echo shared > peer-file' >"$tmp/peer" & peer=$!
wait "$a"; wait "$b"; wait "$peer"
for f in a b peer; do test "$(cat "$tmp/$f")" = /workspace; done
test "$(shell_task aa 'cat peer-file')" = shared

# 2. 校验伪造令牌、非法 subpath 与超出 maxConcurrent=2 均被拒绝
bad_tok_hs=$(jq -cn --arg lk "$dir_aa:project/$key_aa" --arg sp "$dir_aa" \
    '{op:"exec",app_id:"agent",token:"forged",template:"workspace",lease_key:$lk,mountSubpaths:{workspace:$sp},channel:"exec"}')
if printf '{"kind":"cwd","cwd":"."}' | sm_call "$bad_tok_hs" >/dev/null 2>"$tmp/err_tok"; then
    echo '伪造令牌未被拒绝' >&2; exit 1
fi
grep -q 'SANDBOX_ERR:' "$tmp/err_tok"

for bad_sp in "../escape" "/leading" "trailing/" "a//b" "Upper/Case"; do
    bad_sp_hs=$(jq -cn --arg tok "$token" --arg lk "bad:$bad_sp" --arg sp "$bad_sp" \
        '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,mountSubpaths:{workspace:$sp},channel:"exec"}')
    if printf '{"kind":"cwd","cwd":"."}' | sm_call "$bad_sp_hs" >/dev/null 2>"$tmp/err_sp"; then
        echo "非法 subpath 未被拒绝: $bad_sp" >&2; exit 1
    fi
    grep -q 'SANDBOX_ERR:' "$tmp/err_sp"
done

if shell_task cc 'echo should-fail' >/dev/null 2>"$tmp/err_max"; then
    echo '超出 maxConcurrent=2 未被拒绝' >&2; exit 1
fi
grep -q '并发数量已达上限' "$tmp/err_max"

# 3. 验证 Skynet Runtime TCP 直连 Sandbox Manager 与 stdin EOF 取消行为
kctl -n "$APPS_NS" exec "pod/${APP_POD}" -- env \
    SKYNET_TEST_PROJECT_CONTAINER=1 \
    SKYNET_TEST_PROJECT_DIR="$dir_aa" \
    SKYNET_TEST_PROJECT_ID="project/$key_aa" \
    "SANDBOX_MANAGER_ADDR=${SM_HOST}:${SM_PORT}" \
    "APP_SANDBOX_TOKEN=$token" \
    ../skynet_base/3rd/skynet/skynet tests/integration/tool_process.config
test "$(shell_task aa 'test ! -e late && cat marker')" = aa

# 4. 核对干净工作区镜像不含 /opt/skynet、/work/aa、/var/run/docker.sock
for account in aa bb; do
    test "$(shell_task "$account" 'cat marker && test ! -e /opt/skynet && test ! -e /work/aa && test ! -e /work/bb && test ! -e /var/run/docker.sock')" = "$account"
done

# 5. 验证 setsid nohup 本地服务与 Landlock ABI 6 TCP 白名单（仅由 SKYNET_SANDBOX_TCP_PORTS 控制）
shell_task aa 'setsid nohup python3 -m http.server 14173 --bind 127.0.0.1 </dev/null >/tmp/srv.log 2>&1 &' >/dev/null
sleep 0.5
if shell_task aa 'python3 -c "import socket; s=socket.create_connection((\"127.0.0.1\", 14173), 2)"' >/dev/null 2>&1; then
    echo 'Landlock 未阻止非白名单端口 14173 的 TCP 连接' >&2
    exit 1
fi

test "$(task aa '{"kind":"cwd","cwd":"."}' | jq -r .cwd)" = /workspace
patch='*** Begin Patch
*** Add File: AGENTS.md
+only project A
*** End Patch'
for op in prepare_patch patch; do
    task aa "$(jq -cn --arg op "$op" --arg patch "$patch" '{kind:$op,patch:$patch}')" | jq -e '.ok' >/dev/null
done
test "$(task aa '{"kind":"project","max_bytes":8192}' | jq -r .text)" = 'only project A'
task bb '{"kind":"project","max_bytes":8192}' | jq -e '.text == null' >/dev/null

# 5a. 验证容器内 rg 与只读工具（read_file / find_files / grep_search），以及 .gitignore、glob、局部无权限目录、二进制与符号链接拦截
shell_task aa 'mkdir -p .git node_modules/pkg docs/sub locked; printf "ignored.tmp\n.env\nnode_modules/\n" > .gitignore; printf "needle-ignored\n" > ignored.tmp; printf "needle-env\n" > .env; printf "needle-git\n" > .git/HEAD; printf "needle-mod\n" > node_modules/pkg/index.js; printf "alpha\nneedle-hit\n" > sample.txt; printf "needle-sub\n" > docs/sub/a.txt; printf "needle-locked\n" > locked/x.txt; printf "a\0b" > bin.dat; ln -s /etc/passwd escape.link; chmod 000 locked' >/dev/null
task aa '{"kind":"read_file","path":"sample.txt","start_line":2,"end_line":2}' | jq -e '.ok == true and .content == "2: needle-hit" and .total_lines == 2' >/dev/null
task aa '{"kind":"find_files","glob":"*.txt"}' | jq -e '.ok == true and .partial == true and .files == ["docs/sub/a.txt","sample.txt"]' >/dev/null
task aa '{"kind":"find_files","glob":"*"}' | jq -e '.ok == true and .partial == true and (.files | index(".env") == null and index(".git/HEAD") == null and index("node_modules/pkg/index.js") == null and index("ignored.tmp") == null)' >/dev/null
task aa '{"kind":"find_files","path":"docs","glob":"**/*.txt"}' | jq -e '.ok == true and .files == ["docs/sub/a.txt"]' >/dev/null
task aa '{"kind":"find_files","path":"docs/sub","glob":"*.txt"}' | jq -e '.ok == true and .files == ["docs/sub/a.txt"]' >/dev/null
task aa '{"kind":"find_files","path":"docs","glob":"sub/*.txt"}' | jq -e '.ok == false and (.error | contains("目录请用 path"))' >/dev/null
task aa '{"kind":"grep_search","pattern":"needle","glob":"**/*"}' | jq -e '.ok == true and .partial == true and .matches == ["docs/sub/a.txt:1:needle-sub","sample.txt:2:needle-hit"]' >/dev/null
task aa '{"kind":"find_files","path":"locked"}' | jq -e '.ok == false' >/dev/null
task aa '{"kind":"read_file","path":"bin.dat"}' | jq -e '.ok == false' >/dev/null
task aa '{"kind":"read_file","path":"escape.link"}' | jq -e '.ok == false' >/dev/null
task aa '{"kind":"read_file","path":"/opt/skynet/common/enum/error_code.lua","start_line":1,"end_line":20}' | jq -e '.ok == true and .path == "/opt/skynet/common/enum/error_code.lua" and (.content | contains("succ"))' >/dev/null
task aa '{"kind":"find_files","path":"/opt/skynet/common/enum"}' | jq -e '.ok == true and (.files | index("/opt/skynet/common/enum/error_code.lua") != null)' >/dev/null
task aa '{"kind":"read_file","path":"/etc/passwd"}' | jq -e '.ok == false' >/dev/null
shell_task aa 'chmod 700 locked' >/dev/null

# 5b. 反复制造孤儿进程后验证 tini 正常回收，容器内无僵尸进程
shell_task aa 'for i in 1 2 3 4 5; do (sh -c "sleep 0.05 &" &); done; sleep 0.3' >/dev/null
test "$(shell_task aa 'python3 -c "
import glob
z = []
for p in glob.glob(\"/proc/[0-9]*/stat\"):
    try:
        s = open(p).read()
        if s[s.rfind(\")\") + 2] == \"Z\":
            z.append(p)
    except OSError:
        pass
assert not z, f\"zombies={z}\"
print(\"NO_ZOMBIES\")
"')" = NO_ZOMBIES

# 6. 校验 K8s 沙盒 Pod 安全加固、ownerReferences 归属、标签、无 Secret 挂载且 PVC 精确等于 vol-<app-hash>
app_uid=$(kctl -n "$APPS_NS" get pod "$APP_POD" -o jsonpath='{.metadata.uid}')
kctl -n "$APPS_NS" get pods -l "skynet.io/sandbox-manager=${APP_PROJECT},skynet.io/role=sandbox" -o json >"$tmp/pods.json"
jq -e --arg proj "$APP_PROJECT" --arg hash "$APP_HASH" --arg pvc "$PVC_NAME" \
    --arg app_pod "$APP_POD" --arg app_uid "$app_uid" --arg dir_aa "$dir_aa" --arg dir_bb "$dir_bb" '
    (.items | length) == 2 and
    all(.items[];
        (.metadata.name | startswith("sb-" + $hash + "-")) and
        (.metadata.ownerReferences | length) == 1 and
        .metadata.ownerReferences[0].kind == "Pod" and
        .metadata.ownerReferences[0].name == $app_pod and
        .metadata.ownerReferences[0].uid == $app_uid and
        .metadata.labels["skynet.io/owner-uid"] == $app_uid and
        .metadata.labels["skynet.io/sandbox-manager"] == $proj and
        .metadata.labels["skynet.io/app"] == "agent" and
        .metadata.labels["skynet.io/app-hash"] == $hash and
        .spec.automountServiceAccountToken == false and
        .spec.restartPolicy == "Never" and
        all(.spec.volumes[]; .secret == null and .hostPath == null and (.persistentVolumeClaim == null or .persistentVolumeClaim.claimName == $pvc)) and
        (.spec.containers[0] |
            (.image | contains("@sha256:")) and
            .securityContext.runAsNonRoot == true and
            .securityContext.runAsUser == 65532 and
            .securityContext.readOnlyRootFilesystem == true and
            .securityContext.allowPrivilegeEscalation == false and
            .securityContext.capabilities.drop == ["ALL"] and
            any(.env[]; .name == "SKYNET_SANDBOX_TCP_PORTS" and .value == "53,80,443"))) and
    ([.items[].spec.containers[0].volumeMounts[] | select(.mountPath == "/workspace") | .subPath] | sort) == ([$dir_aa, $dir_bb] | sort)
' "$tmp/pods.json" >/dev/null

# 7. Pod 被删后自动重建，显式 release 立即清理 Pod
first_pod=$(jq -r '.items[0].metadata.name' "$tmp/pods.json")
kctl -n "$APPS_NS" delete pod "$first_pod" --grace-period=1 --wait=true >/dev/null
test "$(shell_task aa 'cat marker')" = aa
test "$(shell_task bb 'cat marker')" = bb

rel_hs=$(jq -cn --arg tok "$token" --arg lk "$dir_aa:project/$key_aa" \
    '{op:"release",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk}')
printf '' | sm_call "$rel_hs"
end=$(( $(date +%s) + 30 ))
while [ "$(workers | wc -w | tr -d ' ')" -ne 1 ]; do
    test "$(date +%s)" -lt "$end" || { echo 'release 未回收目标沙盒 Pod' >&2; exit 1; }
    sleep 1
done
test "$(shell_task bb 'cat marker')" = bb

# 8. 策略变更后模拟应用 Pod 更替：K8s GC 经 ownerReferences 自动回收旧沙盒，重建应用 Pod 后生效新端口 14173
write_policies 2 '[53,80,443,14173]' 6
kctl -n "$CORE_NS" cp "$tmp/policies.json" fake-center:/tmp/policies.json >/dev/null
sleep 2
kctl -n "$APPS_NS" delete "pod/${APP_POD}" --grace-period=1 --wait=true >/dev/null
end=$(( $(date +%s) + 30 ))
while [ -n "$(workers)" ]; do
    test "$(date +%s)" -lt "$end" || { echo '应用 Pod 删除后 ownerReferences GC 未回收沙盒 Pod' >&2; exit 1; }
    sleep 1
done
apply_app_pod
kctl -n "$APPS_NS" wait --for=condition=Ready "pod/${APP_POD}" --timeout=60s >/dev/null
shell_task aa 'setsid nohup python3 -m http.server 14173 --bind 127.0.0.1 </dev/null >/tmp/srv2.log 2>&1 &' >/dev/null
sleep 0.5
test "$(shell_task aa 'python3 -c "import socket; s=socket.create_connection((\"127.0.0.1\", 14173), 2); s.close(); print(\"ok\")"')" = ok

# 9. 空闲超时（6 秒）自动回收沙盒 Pod
end=$(( $(date +%s) + 30 ))
while [ -n "$(workers)" ]; do
    test "$(date +%s)" -lt "$end" || { echo 'K8s 沙盒空闲回收超时' >&2; exit 1; }
    sleep 1
done

# 10. 优雅停服清空全部沙盒 Pod
test "$(shell_task aa 'cat marker')" = aa
kctl -n "$CORE_NS" exec pod/sandbox-manager -- sh -c 'touch /tmp/skynet-stop'
end=$(( $(date +%s) + 30 ))
while [ -n "$(workers)" ]; do
    test "$(date +%s)" -lt "$end" || { echo 'K8s 沙盒停服清理超时' >&2; exit 1; }
    sleep 1
done
echo 'K8s Sandbox Manager 工作区隔离、VAP 加固、鉴权/subpath/并发限额、Landlock TCP 白名单、取消与回收均已通过'
