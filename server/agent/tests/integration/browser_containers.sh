#!/bin/sh
# 在 K8s (k3s) 上经平台 Sandbox Manager 验证同生共死 runner + browser 沙盒 Pod：bridge.mjs、setsid 预览、大截图、死循环重置、stdin EOF 取消与回收。
set -eu
cd "$(dirname "$0")/../../../.."

APP_PROJECT="skynet-test-browser-$(openssl rand -hex 4)"
CORE_NS="${APP_PROJECT}-core"
APPS_NS="${APP_PROJECT}-apps"
APP_IMAGE=${1:?需要 Agent 仓库锁定镜像或推送引用}
SANDBOX_MANAGER_IMAGE=${SANDBOX_MANAGER_IMAGE:?需要外部传入 Sandbox Manager 测试镜像引用}
SDK_RUNTIME_IMAGE=${SDK_RUNTIME_IMAGE:?需要外部传入 platform_sdk runtime 测试镜像引用}
WS_PINNED=${WORKSPACE_PINNED_IMAGE:?需要外部传入带摘要的工作区镜像引用}
BR_PINNED=${BROWSER_PINNED_IMAGE:?需要外部传入带摘要的浏览器镜像引用}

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

printf 'K8s 同生共死浏览器沙盒验收子项目 %s (core=%s apps=%s)\n' "$APP_PROJECT" "$CORE_NS" "$APPS_NS" >&2

jq -n \
    --arg tok "$token" \
    --arg vol "$PVC_NAME" \
    --arg ws_img "$WS_PINNED" \
    --arg br_img "$BR_PINNED" \
    '{
        epoch: "browser-test-epoch",
        revision: 1,
        apps: {
            agent: {
                app_id: "agent",
                token: $tok,
                volume_name: $vol,
                sandboxes: {
                    max_concurrent: 8,
                    templates: {
                        workspace: {
                            idle_timeout_seconds: 300,
                            egress: true,
                            egress_ports: [53, 80, 443],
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
                                    mount_app_volumes: [{ name: "workspace", mount_path: "/workspace", subpath_required: true, read_only: false }]
                                },
                                {
                                    name: "browser",
                                    image: $br_img,
                                    image_id: $br_img,
                                    user: "65532:65532",
                                    memory_mib: 1024,
                                    shm_mib: 256,
                                    tmpfs_mib: 256
                                }
                            ],
                            channels: {
                                exec: {
                                    container: "runner",
                                    argv: ["/usr/local/libexec/skynet/lua", "/usr/local/libexec/skynet/lua_lib/deploy/project/task.lua"]
                                },
                                browser: {
                                    container: "browser",
                                    argv: ["node", "/opt/skynet/browser/bridge.mjs"]
                                }
                            }
                        }
                    }
                }
            }
        }
    }' >"$tmp/policies.json"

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

sed -e "s#skynet-agent-core#${CORE_NS}#g" -e "s#skynet-agent-apps#${APPS_NS}#g" -e "s#skynet-agent#${APP_PROJECT}#g" \
    deploy/k8s/base/rbac.yaml | kctl apply -f - >/dev/null
sed -e "s#skynet-agent-core#${CORE_NS}#g" -e "s#skynet-agent-apps#${APPS_NS}#g" -e "s#skynet-agent#${APP_PROJECT}#g" \
    deploy/k8s/base/admission-policy.yaml | kctl apply -f - >/dev/null

kctl -n "$CORE_NS" create secret generic skynet-cluster-key --from-literal="gateway.key=${cluster_key}" >/dev/null
kctl -n "$CORE_NS" create configmap fake-center-code \
    --from-file=config=server/agent/tests/integration/fake_center/config \
    --from-file=main.lua=server/agent/tests/integration/fake_center/main.lua >/dev/null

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
---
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
  securityContext:
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
  containers:
    - name: app
      image: ${APP_IMAGE}
      imagePullPolicy: Always
      command: ["/bin/sleep", "infinity"]
      volumeMounts:
        - name: app-vol
          mountPath: /work
  volumes:
    - name: app-vol
      persistentVolumeClaim:
        claimName: ${PVC_NAME}
YAML

kctl -n "$CORE_NS" wait --for=condition=Ready pod/sandbox-manager --timeout=60s >/dev/null
kctl -n "$APPS_NS" wait --for=condition=Ready pod/${APP_POD} --timeout=60s >/dev/null

SM_HOST="sandbox-manager.${CORE_NS}.svc"
SM_PORT=18091

client_script='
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
    kctl -n "$APPS_NS" exec -i pod/${APP_POD} -- env "SM_HOST=$SM_HOST" "SM_PORT=$SM_PORT" "SM_HS=$hs_json" \
        ../skynet_base/bin/lua -e "$client_script"
}

owned() {
    kctl -n "$APPS_NS" get pods -l "skynet.io/sandbox-manager=${APP_PROJECT},skynet.io/role=sandbox" \
        -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true
}

key_aa="11111111111111111111111111111111"
key_bb="22222222222222222222222222222222"
dir_aa="aa/projects-by-id/$key_aa"
dir_bb="bb/projects-by-id/$key_bb"

run_channel() {
    owner=$1; channel=$2; payload=$3; existing_only=${4:-false}
    if [ "$owner" = aa ]; then dir=$dir_aa; pid="project/$key_aa"
    else dir=$dir_bb; pid="project/$key_bb"; fi
    hs=$(jq -cn \
        --arg tok "$token" --arg lk "$dir:$pid" --arg sp "$dir" --arg ch "$channel" --argjson eo "$existing_only" \
        '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,mountSubpaths:{workspace:$sp},display_name:"demo",channel:$ch,existing_only:$eo}')
    printf '%s' "$payload" | sm_call "$hs"
}

task() { run_channel "$1" "exec" "$2" false; }
browser_task() { run_channel "$1" "browser" "$2" "${3:-false}"; }

kctl -n "$APPS_NS" exec pod/${APP_POD} -- sh -ec \
    "mkdir -p '/work/$dir_aa' '/work/$dir_bb'"

kctl -n "$APPS_NS" exec -i pod/${APP_POD} -- sh -c "cat > /work/$dir_aa/index.html" <<'HTML'
<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><title>子应用预览页</title></head>
<body>
  <h1>工作区预览</h1>
  <label for="name-input">名称</label>
  <input id="name-input" type="text" placeholder="输入名称" />
  <button id="submit-btn">提交</button>
  <button id="disabled-btn" disabled>禁用按钮</button>
  <div id="result">尚未提交</div>
  <iframe title="SubApp" srcdoc="<!doctype html><html><body><button id='inner-btn'>子应用按钮</button><span id='inner-out'>0</span><script>let n=0;document.getElementById('inner-btn').onclick=()=>{n++;document.getElementById('inner-out').textContent='clicked-'+n;};</script></body></html>"></iframe>
  <script>
    console.warn("preview-warn");
    document.getElementById("submit-btn").addEventListener("click", () => {
      document.getElementById("result").textContent = "已提交:" + document.getElementById("name-input").value;
    });
  </script>
</body>
</html>
HTML

kctl -n "$APPS_NS" exec -i pod/${APP_POD} -- sh -c "cat > /work/$dir_aa/big.html" <<'HTML'
<!doctype html>
<html>
<body style="margin:0;overflow:hidden">
<canvas id="c" width="1280" height="800"></canvas>
<script>
const ctx = document.getElementById("c").getContext("2d");
const img = ctx.createImageData(1280, 800);
let s = 1234567;
for (let i = 0; i < img.data.length; i += 4) {
  s = (s * 1664525 + 1013904223) >>> 0;
  img.data[i] = s & 255;
  img.data[i + 1] = (s >>> 8) & 255;
  img.data[i + 2] = (s >>> 16) & 255;
  img.data[i + 3] = 255;
}
ctx.putImageData(img, 0, 0);
</script>
</body>
</html>
HTML

kctl -n "$APPS_NS" exec -i pod/${APP_POD} -- sh -c "cat > /work/$dir_aa/hang.html" <<'HTML'
<!doctype html>
<html><body><script>setTimeout(() => { while (true) {} }, 50);</script></body></html>
HTML

kctl -n "$APPS_NS" exec -i pod/${APP_POD} -- sh -c "cat > /work/$dir_aa/delayed.html" <<'HTML'
<!doctype html>
<html><body><script>
setTimeout(() => {
  const btn = document.createElement("button");
  btn.id = "delayed-btn";
  btn.textContent = "延迟按钮";
  btn.onclick = () => fetch("/hit");
  document.body.appendChild(btn);
}, 3000);
</script></body></html>
HTML

kctl -n "$APPS_NS" exec -i pod/${APP_POD} -- sh -c "cat > /work/$dir_aa/preview_server.py" <<'PY'
import http.server
import socketserver

HITS = 0

class Handler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        global HITS
        if self.path == "/hit":
            HITS += 1
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok")
            return
        if self.path == "/hit-count":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(str(HITS).encode())
            return
        super().do_GET()

    def log_message(self, format, *args):
        pass

socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(("127.0.0.1", 4173), Handler) as httpd:
    httpd.serve_forever()
PY

# 1. 启动同生共死 Pod (runner + browser)，在 runner 中启动预览服务
task aa '{"kind":"shell","argv":["/bin/bash","--noprofile","--norc","-c","setsid nohup python3 /workspace/preview_server.py </dev/null >/tmp/preview.log 2>&1 & echo ready"],"cwd":"/workspace","timeout":10000}' >/dev/null
sb_pod=$(owned | awk '{print $1}')
test -n "$sb_pod"
for _ in $(seq 1 40); do
    if kctl -n "$APPS_NS" exec "$sb_pod" -c runner -- python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:4173/hit-count')" >/dev/null 2>&1; then
        break
    fi
    sleep 0.2
done

# 2. 经 Sandbox Manager -> kubectl exec -i -> bridge.mjs -> daemon.sock 校验核心浏览器交互
nav=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"http://127.0.0.1:4173/"}')
printf '%s\n' "$nav" | jq -e '.ok == true and .status == 200 and .title == "子应用预览页" and (.frames | length) >= 2' >/dev/null
printf '%s\n' "$nav" | jq -r '.snapshot' | grep -q 'title="SubApp"'

input_ref=$(printf '%s\n' "$nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) textbox "名称".*/\1/p')
submit_ref=$(printf '%s\n' "$nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "提交".*/\1/p')
test -n "$input_ref" && test -n "$submit_ref"

after_fill=$(browser_task aa "$(jq -cn --arg ref "$input_ref" '{kind:"browser",session_id:"s1",action:"fill",ref:$ref,value:"Skynet"}')")
printf '%s\n' "$after_fill" | jq -e '.ok == true' >/dev/null
stale_click=$(browser_task aa "$(jq -cn --arg ref "$submit_ref" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')")
printf '%s\n' "$stale_click" | jq -e '.ok == false and (.error | contains("找不到元素引用"))' >/dev/null

submit_ref2=$(printf '%s\n' "$after_fill" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "提交".*/\1/p')
after_click=$(browser_task aa "$(jq -cn --arg ref "$submit_ref2" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')")
printf '%s\n' "$after_click" | jq -r '.snapshot' | grep -q '已提交:Skynet'
inner_ref2=$(printf '%s\n' "$after_click" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "子应用按钮".*/\1/p')
after_inner=$(browser_task aa "$(jq -cn --arg ref "$inner_ref2" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')")
printf '%s\n' "$after_inner" | jq -r '.snapshot' | grep -q 'clicked-1'

browser_task aa '{"kind":"browser","session_id":"s1","action":"console"}' | jq -e '.ok == true and (.console | map(.text) | any(. == "preview-warn"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","frame":"SubApp","script":"document.getElementById(\"inner-out\").textContent"}' | jq -e '.ok == true and .value == "clicked-1"' >/dev/null

# 2b. 验证 reload（未导航报错、已导航保留 Cookie）、批量 click（重复引用与卡死不重置会话）及 evaluate 边界
browser_task aa '{"kind":"browser","session_id":"s-fresh","action":"reload"}' | jq -e '.ok == false' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s-fresh","action":"close"}' >/dev/null

browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"document.title;"}' | jq -e '.ok == true and .value == "子应用预览页"' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"1 + 2 // 行尾注释"}' | jq -e '.ok == true and .value == "3"' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"const a = 4; const b = 5; return a * b;"}' | jq -e '.ok == true and .value == "20"' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"new Promise((resolve) => setTimeout(() => resolve(\"async-ok\"), 20))"}' | jq -e '.ok == true and .value == "async-ok"' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"(() => { window.__evalRuns = (window.__evalRuns || 0) + 1; throw new Error(\"runtime-boom\"); })()"}' | jq -e '.ok == false and (.error | contains("runtime-boom"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"window.__evalRuns"}' | jq -e '.ok == true and .value == "1"' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"document.cookie = \"test_sid=alive; path=/\"; return document.cookie;"}' | jq -e '.ok == true and (.value | contains("test_sid=alive"))' >/dev/null

reloaded=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"reload"}')
printf '%s\n' "$reloaded" | jq -e '.ok == true and .status == 200 and .title == "子应用预览页"' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"document.cookie"}' | jq -e '.ok == true and (.value | contains("test_sid=alive"))' >/dev/null

inner_batch_ref=$(printf '%s\n' "$reloaded" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "子应用按钮".*/\1/p')
submit_batch_ref=$(printf '%s\n' "$reloaded" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "提交".*/\1/p')
disabled_batch_ref=$(printf '%s\n' "$reloaded" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "禁用按钮".*/\1/p')
test -n "$inner_batch_ref" && test -n "$submit_batch_ref" && test -n "$disabled_batch_ref"

batch_dup=$(browser_task aa "$(jq -cn --arg r "$inner_batch_ref" '{kind:"browser",session_id:"s1",action:"click",refs:[$r,$r]}')")
printf '%s\n' "$batch_dup" | jq -e '.ok == true and .clicked == 2' >/dev/null
printf '%s\n' "$batch_dup" | jq -r '.snapshot' | grep -q 'clicked-2'

submit_stuck_ref=$(printf '%s\n' "$batch_dup" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "提交".*/\1/p')
disabled_stuck_ref=$(printf '%s\n' "$batch_dup" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "禁用按钮".*/\1/p')
test -n "$submit_stuck_ref" && test -n "$disabled_stuck_ref"

batch_fail=$(browser_task aa "$(jq -cn --arg r1 "$submit_stuck_ref" --arg r2 "$disabled_stuck_ref" '{kind:"browser",session_id:"s1",action:"click",refs:[$r1,$r2],timeout_ms:5000}')")
printf '%s\n' "$batch_fail" | jq -e '.ok == false and .failed_step == 2 and .total_steps == 2 and (.error | contains("第 2 步失败")) and (.snapshot | type == "string" and length > 0)' >/dev/null
# 验证中途单步超时未重置会话，Cookie 与快照仍存活，无需重新 navigate。
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","script":"document.cookie"}' | jq -e '.ok == true and (.value | contains("test_sid=alive"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"snapshot"}' | jq -e '.ok == true and .title == "子应用预览页"' >/dev/null

# 3. 校验 >64 KiB 大截图与 write_binary、符号链接拒绝
browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"http://127.0.0.1:4173/big.html"}' | jq -e '.ok == true' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot"}' >"$tmp/big_shot.json"
if ! jq -e '.ok == true and .mime_type == "image/jpeg" and .width == 1280 and .height == 800 and .bytes > 50000 and (.image_base64 | length) > 65536' "$tmp/big_shot.json" >/dev/null; then
    printf 'big_shot.json 断言失败 (len=%s): ' "$(wc -c < "$tmp/big_shot.json")" >&2
    jq -c 'del(.image_base64) + {b64_len: ((.image_base64 // "") | length)}' "$tmp/big_shot.json" >&2 || head -c 300 "$tmp/big_shot.json" >&2
    exit 1
fi
big_bytes=$(jq -r '.bytes' "$tmp/big_shot.json")
write_bin_hs=$(jq -cn --arg tok "$token" --arg lk "$dir_aa:project/$key_aa" --arg sp "$dir_aa" \
    '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,mountSubpaths:{workspace:$sp},display_name:"demo",channel:"exec"}')
jq -c '{kind:"write_binary",path:"shots/noise.jpg",data_base64:.image_base64}' "$tmp/big_shot.json" \
    | sm_call "$write_bin_hs" \
    | jq -e --argjson expected "$big_bytes" '.ok == true and .path == "shots/noise.jpg" and .bytes == $expected' >/dev/null
disk_bytes=$(kctl -n "$APPS_NS" exec pod/${APP_POD} -- stat -c '%s' "/work/$dir_aa/shots/noise.jpg")
test "$disk_bytes" = "$big_bytes"

browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot","path":"shots/too-big.png"}' | jq -e '.ok == false and (.error | contains(".jpg"))' >/dev/null
task aa '{"kind":"write_binary","path":"../escape.jpg","data_base64":"AQID"}' | jq -e '.ok == false' >/dev/null
kctl -n "$APPS_NS" exec pod/${APP_POD} -- ln -s /etc/passwd "/work/$dir_aa/shots/symlink.jpg"
task aa '{"kind":"write_binary","path":"shots/symlink.jpg","data_base64":"AQID"}' | jq -e '.ok == false and (.error | contains("符号链接"))' >/dev/null

# 4. 校验同 Pod browser 容器安全加固、ownerReferences 归属、无 PVC 挂载与 daemon.sock
app_uid=$(kctl -n "$APPS_NS" get pod "$APP_POD" -o jsonpath='{.metadata.uid}')
kctl -n "$APPS_NS" get pod "$sb_pod" -o json | jq -e --arg hash "$APP_HASH" --arg app_pod "$APP_POD" --arg app_uid "$app_uid" '
    (.metadata.name | startswith("sb-" + $hash + "-")) and
    (.metadata.ownerReferences | length) == 1 and
    .metadata.ownerReferences[0].kind == "Pod" and
    .metadata.ownerReferences[0].name == $app_pod and
    .metadata.ownerReferences[0].uid == $app_uid and
    .spec.automountServiceAccountToken == false and
    (.spec.containers | map(.name) | sort) == ["browser", "runner"] and
    (.spec.containers[] | select(.name == "browser") |
        (.image | contains("@sha256:")) and
        .securityContext.runAsNonRoot == true and
        .securityContext.runAsUser == 65532 and
        .securityContext.readOnlyRootFilesystem == true and
        .securityContext.allowPrivilegeEscalation == false and
        .securityContext.capabilities.drop == ["ALL"] and
        all(.volumeMounts[]; .name != "app-vol") and
        any(.env[]; .name == "SKYNET_SANDBOX_TCP_PORTS" and .value == "53,80,443"))
' >/dev/null
kctl -n "$APPS_NS" exec "$sb_pod" -c browser -- test -S "/tmp/skynet-browser-daemon.sock"

# 5. 校验 SSRF、协议阻止与非白名单公网端口
for blocked_url in "web-host" "file:///etc/passwd" "http://169.254.169.254/latest/meta-data/" "https://example.com:8443/"; do
    browser_task aa "$(jq -cn --arg url "$blocked_url" '{kind:"browser",session_id:"s1",action:"navigate",url:$url}')" | jq -e '.ok == false' >/dev/null
done

# 6. 校验死循环页面超时重置及执行中断连经 stdin EOF -> bridge.mjs 立即重置会话
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"navigate","url":"http://127.0.0.1:4173/hang.html"}' | jq -e '.ok == true' >/dev/null
sleep 0.4
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"snapshot","timeout_ms":1000}' | jq -e '.ok == false and (.error | contains("会话已重置"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"navigate","url":"http://127.0.0.1:4173/"}' | jq -e '.ok == true and .status == 200' >/dev/null

browser_task aa '{"kind":"browser","session_id":"s-cancel","action":"navigate","url":"http://127.0.0.1:4173/delayed.html"}' | jq -e '.ok == true' >/dev/null
cancel_hs=$(jq -cn --arg tok "$token" --arg lk "$dir_aa:project/$key_aa" --arg sp "$dir_aa" \
    '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,mountSubpaths:{workspace:$sp},display_name:"demo",channel:"browser"}')
printf '%s' '{"kind":"browser","session_id":"s-cancel","action":"click","selector":"#delayed-btn","timeout_ms":10000}' | kctl -n "$APPS_NS" exec -i pod/${APP_POD} -- sh -c 'cat > /tmp/cancel.req'
printf '%s\n' "$client_script" | kctl -n "$APPS_NS" exec -i pod/${APP_POD} -- sh -c 'cat > /tmp/cancel_client.lua'
cancel_pid=$(kctl -n "$APPS_NS" exec pod/${APP_POD} -- env "SM_HOST=$SM_HOST" "SM_PORT=$SM_PORT" "SM_HS=$cancel_hs" sh -c "../skynet_base/bin/lua /tmp/cancel_client.lua </tmp/cancel.req >/tmp/cancel.out 2>&1 & echo \$!")
test -n "$cancel_pid"
sleep 1
kctl -n "$APPS_NS" exec pod/${APP_POD} -- sh -c "kill $cancel_pid"
sleep 4
hits=$(kctl -n "$APPS_NS" exec "$sb_pod" -c runner -- python3 -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:4173/hit-count').read().decode())")
test "$hits" = "0"

# 7. 跨账号隔离：账号 B 的浏览器 Pod 无法访问账号 A 沙盒 Pod 内的 127.0.0.1:4173
browser_task bb '{"kind":"browser","session_id":"s2","action":"navigate","url":"http://127.0.0.1:4173/","timeout_ms":4000}' | jq -e '.ok == false' >/dev/null

# 8. 会话关闭、release 整组删 Pod、existing_only 不重建、优雅停服清空
browser_task aa '{"kind":"browser","session_id":"s1","action":"close"}' | jq -e '.ok == true and .closed == true' >/dev/null
rel_hs=$(jq -cn --arg tok "$token" --arg lk "$dir_aa:project/$key_aa" \
    '{op:"release",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk}')
printf '' | sm_call "$rel_hs"
end=$(( $(date +%s) + 30 ))
while kctl -n "$APPS_NS" get pod "$sb_pod" >/dev/null 2>&1; do
    test "$(date +%s)" -lt "$end" || { echo 'release 未删除同生共死 Pod' >&2; exit 1; }
    sleep 1
done

before_pods=$(owned)
existing_out=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"close","existing_only":true}' true)
test -z "$existing_out"
after_pods=$(owned)
test "$before_pods" = "$after_pods"

kctl -n "$CORE_NS" exec pod/sandbox-manager -- sh -c 'touch /tmp/skynet-stop'
end=$(( $(date +%s) + 30 ))
while [ -n "$(owned)" ]; do
    test "$(date +%s)" -lt "$end" || { echo '停服未清空沙盒 Pod' >&2; exit 1; }
    sleep 1
done
echo 'K8s Sandbox Manager 同生共死浏览器 Pod、bridge.mjs、setsid 预览、大截图、死循环重置、stdin EOF 取消与回收验证通过'
