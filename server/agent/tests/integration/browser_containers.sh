#!/bin/sh
# 经平台 Sandbox Manager 验证同生共死 runner + browser 沙盒：bridge.mjs、setsid 预览、大截图、死循环重置、stdin EOF 取消与回收。
set -eu
cd "$(dirname "$0")/../../../.."

APP_PROJECT="skynet-test-browser-$(openssl rand -hex 5)"
APP_IMAGE=${1:-"$APP_PROJECT-agent:test"}
WS_IMAGE="$APP_PROJECT-agent-workspace:local"
BR_IMAGE="$APP_PROJECT-agent-browser:local"
SM_IMAGE="skynet-sandbox-manager:local"
TEMPLATE_IMAGE="skynet-server-template-runtime:local"
BUILT_AGENT=0
if [ $# -lt 1 ]; then
    BUILT_AGENT=1
fi
app="$APP_PROJECT-app-agent"
center_name="$APP_PROJECT-fake-center"
sm_name="$APP_PROJECT-sandbox-manager"
volume="${APP_PROJECT}_vol_agent"
fixture_vol="${APP_PROJECT}_fixture"
tmp=$(mktemp -d)
token=$(openssl rand -hex 32)
cluster_key=$(openssl rand -hex 32)

pick_port() {
    if command -v node >/dev/null 2>&1; then
        node -e 'const net=require("node:net");const s=net.createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close();});'
    else
        python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
    fi
}
CENTER_PORT=$(pick_port)
SM_PORT=$(pick_port)
SM_CLUSTER_PORT=$(pick_port)

owned() {
    docker ps -q --filter "label=io.skynet.sandbox-manager=$APP_PROJECT" "$@"
}

cleanup() {
    result=$?
    trap - EXIT
    if [ "$result" -ne 0 ]; then
        docker logs --tail=30 "$sm_name" >&2 || true
        docker logs --tail=20 "$center_name" >&2 || true
    fi
    docker rm -f "$app" "$sm_name" "$center_name" >/dev/null 2>&1 || true
    for cid in $(owned -a); do docker rm -fv "$cid" >/dev/null 2>&1 || true; done
    docker network rm "$APP_PROJECT-sandbox-exec" >/dev/null 2>&1 || true
    docker volume rm "$volume" "$fixture_vol" >/dev/null 2>&1 || true
    docker image rm "$WS_IMAGE" "$BR_IMAGE" >/dev/null 2>&1 || true
    if [ "$BUILT_AGENT" -eq 1 ]; then
        docker image rm "$APP_IMAGE" >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

client_script='
package.cpath = "../server_template/luaclib/?.so;" .. package.cpath
local sock = require("posix.sys.socket")
local unistd = require("posix.unistd")
local port = assert(tonumber(os.getenv("SM_PORT")))
local hs = assert(os.getenv("SM_HS"))
local payload = io.read("a")
local fd = assert(sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0))
assert(sock.connect(fd, { family = sock.AF_INET, addr = "127.0.0.1", port = port }))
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
    docker exec -i -e "SM_PORT=$SM_PORT" -e "SM_HS=$1" "$app" ../server_template/bin/lua -e "$client_script"
}

key_aa="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
key_bb="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
dir_aa="aa/projects-by-id/$key_aa"
dir_bb="bb/projects-by-id/$key_bb"

run_channel() {
    owner=$1
    channel=$2
    payload=$3
    existing_only=${4:-false}
    if [ "$owner" = aa ]; then
        dir=$dir_aa; pid="project/$key_aa"
    else
        dir=$dir_bb; pid="project/$key_bb"
    fi
    hs=$(jq -cn \
        --arg tok "$token" --arg lk "$dir:$pid" --arg sp "$dir" --arg ch "$channel" --argjson eo "$existing_only" \
        '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,subpath:$sp,display_name:"demo",channel:$ch,existing_only:$eo}')
    printf '%s' "$payload" | sm_call "$hs"
}

task() {
    run_channel "$1" "exec" "$2" false
}

browser_task() {
    run_channel "$1" "browser" "$2" "${3:-false}"
}

printf '跨应用验收运行器 %s 测试项目 %s 子项目 %s\n' "${SKYNET_E2E_RUNNER:--}" "${COMPOSE_PROJECT_NAME:--}" "$APP_PROJECT" >&2
if [ "$BUILT_AGENT" -eq 1 ]; then
    make -C server/agent AGENT_IMAGE="$APP_IMAGE" AGENT_WORKSPACE_IMAGE="$WS_IMAGE" AGENT_BROWSER_IMAGE="$BR_IMAGE" build-agent >/dev/null
fi
docker volume create --label "io.skynet.project=$APP_PROJECT" --label "io.skynet.app=agent" "$volume" >/dev/null
docker volume create --label "io.skynet.test-project=$APP_PROJECT" "$fixture_vol" >/dev/null
make -C server/sandbox_manager build >/dev/null
make -C server/agent AGENT_WORKSPACE_IMAGE="$WS_IMAGE" AGENT_BROWSER_IMAGE="$BR_IMAGE" build-agent-workspace build-agent-browser >/dev/null
printf '%s' "$cluster_key" | docker run --rm -i -v "$fixture_vol:/fixture-data" --entrypoint sh "$TEMPLATE_IMAGE" \
    -c 'cat > /fixture-data/gateway.key'

ws_id=$(docker image inspect -f '{{.Id}}' "$WS_IMAGE")
br_id=$(docker image inspect -f '{{.Id}}' "$BR_IMAGE")
jq -n \
    --arg tok "$token" \
    --arg vol "$volume" \
    --arg ws_img "$WS_IMAGE" --arg ws_id "$ws_id" \
    --arg br_img "$BR_IMAGE" --arg br_id "$br_id" \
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
                                    image_id: $ws_id,
                                    user: "65532:65532",
                                    workdir: "/workspace",
                                    command: ["/usr/bin/sleep", "infinity"],
                                    memory_mib: 2048,
                                    pids_limit: 512,
                                    tmpfs_mib: 512,
                                    mount_app_volume: { mount_path: "/workspace", subpath_required: true }
                                },
                                {
                                    name: "browser",
                                    image: $br_img,
                                    image_id: $br_id,
                                    user: "65532:65532",
                                    memory_mib: 1024,
                                    pids_limit: 256,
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
    }' | docker run --rm -i -v "$fixture_vol:/fixture-data" --entrypoint sh "$TEMPLATE_IMAGE" \
    -c 'cat > /fixture-data/policies.json'

docker run -d --name "$center_name" --network host --init \
    --label "io.skynet.test-project=$APP_PROJECT" \
    -e "FAKE_CENTER_PORT=$CENTER_PORT" \
    -e "CLUSTER_KEY_FILE=/fixture-data/gateway.key" \
    -e "FAKE_POLICIES_FILE=/fixture-data/policies.json" \
    -v "$fixture_vol:/fixture-data:ro" \
    -v "$PWD/server/agent/tests/integration/fake_center:/fixture/fake_center:ro" \
    "$TEMPLATE_IMAGE" /fixture/fake_center/config >/dev/null

for _ in $(seq 1 50); do
    if docker exec "$center_name" test -f /tmp/fake-center-ready 2>/dev/null; then break; fi
    sleep 0.1
done
docker exec "$center_name" test -f /tmp/fake-center-ready

docker run -d --name "$sm_name" --network host --init \
    --label "io.skynet.test-project=$APP_PROJECT" \
    -e "APP_PROJECT=$APP_PROJECT" \
    -e "APP_CENTER_PORT=$CENTER_PORT" \
    -e "SANDBOX_MANAGER_PORT=$SM_PORT" \
    -e "SANDBOX_MANAGER_CLUSTER_PORT=$SM_CLUSTER_PORT" \
    -v "/var/run/docker.sock:/var/run/docker.sock" \
    -v "$fixture_vol:/cluster:ro" \
    "$SM_IMAGE" >/dev/null

for _ in $(seq 1 80); do
    if docker exec "$sm_name" test -f /tmp/skynet-ready 2>/dev/null; then break; fi
    sleep 0.1
done
docker exec "$sm_name" test -f /tmp/skynet-ready

docker run -d --name "$app" --network host --init \
    --label "io.skynet.test-project=$APP_PROJECT" \
    --entrypoint sleep \
    -v "$volume:/work" \
    "$APP_IMAGE" infinity >/dev/null

docker exec "$app" mkdir -p "/work/$dir_aa" "/work/$dir_bb"
docker exec -i "$app" sh -c "cat > /work/$dir_aa/index.html" <<'HTML'
<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><title>子应用预览页</title></head>
<body>
  <h1>工作区预览</h1>
  <label for="name-input">名称</label>
  <input id="name-input" type="text" placeholder="输入名称" />
  <button id="submit-btn">提交</button>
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

docker exec -i "$app" sh -c "cat > /work/$dir_aa/preview_server.py" <<'PY'
import http.server

hit_count = 0

NOISE_HTML = b"""<!doctype html><html><head><meta charset="utf-8"><title>Noise Canvas</title>
<style>html,body{margin:0;padding:0;overflow:hidden;}</style></head><body>
<canvas id="c" width="1280" height="800"></canvas>
<script>
const c = document.getElementById('c');
const ctx = c.getContext('2d');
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
</script></body></html>"""

HANG_HTML = b"""<!doctype html><html><head><meta charset="utf-8"><title>Hang Page</title></head><body>
<p>hang</p>
<script>setTimeout(() => { while (true) {} }, 150);</script>
</body></html>"""

DELAYED_HTML = b"""<!doctype html><html><head><meta charset="utf-8"><title>Delayed Click</title></head><body>
<div id="mount">waiting</div>
<script>
setTimeout(() => {
  const b = document.createElement('button');
  b.id = 'delayed-btn';
  b.textContent = 'Delayed Trigger';
  b.onclick = () => fetch('/hit');
  document.getElementById('mount').appendChild(b);
}, 3000);
</script></body></html>"""

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory="/workspace", **kwargs)
    def log_message(self, format, *args):
        pass
    def do_GET(self):
        global hit_count
        if self.path == "/noise.html":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(NOISE_HTML)))
            self.end_headers()
            self.wfile.write(NOISE_HTML)
        elif self.path == "/hang.html":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(HANG_HTML)))
            self.end_headers()
            self.wfile.write(HANG_HTML)
        elif self.path == "/delayed.html":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(DELAYED_HTML)))
            self.end_headers()
            self.wfile.write(DELAYED_HTML)
        elif self.path == "/hit":
            hit_count += 1
            body = str(hit_count).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/hit-count":
            body = str(hit_count).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            super().do_GET()

http.server.ThreadingHTTPServer(("127.0.0.1", 4173), Handler).serve_forever()
PY

# 经正常 shell 任务启动预览服务，同时验证同生共死 runner + browser 已一起启动。
ws_a=$(task aa '{"kind":"shell","argv":["/bin/bash","--noprofile","--norc","-c","setsid nohup python3 /workspace/preview_server.py </dev/null >/tmp/preview.log 2>&1 & echo ready"],"cwd":"/workspace","timeout":10000}')
test "$ws_a" = "ready"
ws_a_cid=$(docker ps -q --no-trunc --filter "label=io.skynet.sandbox-manager=$APP_PROJECT" --filter "label=io.skynet.sandbox-container=runner")
browser_cid=$(docker ps -q --no-trunc --filter "label=io.skynet.sandbox-manager=$APP_PROJECT" --filter "label=io.skynet.sandbox-container=browser")
test -n "$ws_a_cid" && test -n "$browser_cid"

for _ in $(seq 1 30); do
    if docker exec "$ws_a_cid" python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:4173/hit-count')" >/dev/null 2>&1; then
        break
    fi
    sleep 0.1
done

# 1. 打开账号 A 工作容器内的本地预览服务，检查主文档与 srcdoc iframe 都能生成交互引用。
nav=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"http://127.0.0.1:4173/"}')
printf '%s\n' "$nav" | jq -e '.ok == true and .status == 200 and .title == "子应用预览页" and (.frames | length) >= 2' >/dev/null
printf '%s\n' "$nav" | jq -r '.snapshot' | grep -q 'title="SubApp"'

input_ref=$(printf '%s\n' "$nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) textbox "名称".*/\1/p')
submit_ref=$(printf '%s\n' "$nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "提交".*/\1/p')
inner_ref=$(printf '%s\n' "$nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "子应用按钮".*/\1/p')
test -n "$input_ref" && test -n "$submit_ref" && test -n "$inner_ref"

# 2. 在主文档填写后，验证单调递增引用编号（旧引用被拒绝），再用新引用提交并点击 srcdoc iframe 按钮。
after_fill=$(browser_task aa "$(jq -cn --arg ref "$input_ref" '{kind:"browser",session_id:"s1",action:"fill",ref:$ref,value:"Skynet"}')")
printf '%s\n' "$after_fill" | jq -e '.ok == true' >/dev/null
stale_click=$(browser_task aa "$(jq -cn --arg ref "$submit_ref" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')")
printf '%s\n' "$stale_click" | jq -e '.ok == false and (.error | contains("找不到元素引用"))' >/dev/null

submit_ref2=$(printf '%s\n' "$after_fill" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "提交".*/\1/p')
test -n "$submit_ref2" && test "$submit_ref2" != "$submit_ref"
after_click=$(browser_task aa "$(jq -cn --arg ref "$submit_ref2" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')")
printf '%s\n' "$after_click" | jq -r '.snapshot' | grep -q '已提交:Skynet'
inner_ref2=$(printf '%s\n' "$after_click" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "子应用按钮".*/\1/p')
after_inner=$(browser_task aa "$(jq -cn --arg ref "$inner_ref2" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')")
printf '%s\n' "$after_inner" | jq -r '.snapshot' | grep -q 'clicked-1'

# 3. 控制台日志、evaluate（跨 iframe）、元素截图真实尺寸、大于 64 KiB 大图与超限 PNG 报错。
browser_task aa '{"kind":"browser","session_id":"s1","action":"console"}' | jq -e '.ok == true and (.console | map(.text) | any(. == "preview-warn"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","frame":"SubApp","script":"document.getElementById(\"inner-out\").textContent"}' | jq -e '.ok == true and .value == "clicked-1"' >/dev/null

elem_shot=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot","selector":"#submit-btn"}')
printf '%s\n' "$elem_shot" | jq -e '.ok == true and .width > 0 and .width < 1280 and .height > 0 and .height < 800' >/dev/null

browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"http://127.0.0.1:4173/noise.html"}' | jq -e '.ok == true' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot"}' >"$tmp/big_shot.json"
jq -e '.ok == true and .mime_type == "image/jpeg" and .width == 1280 and .height == 800 and .bytes > 50000 and (.image_base64 | length) > 65536' "$tmp/big_shot.json" >/dev/null
big_bytes=$(jq -r '.bytes' "$tmp/big_shot.json")
write_bin_hs=$(jq -cn --arg tok "$token" --arg lk "$dir_aa:project/$key_aa" --arg sp "$dir_aa" \
    '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,subpath:$sp,display_name:"demo",channel:"exec"}')
jq -c '{kind:"write_binary",path:"shots/noise.jpg",data_base64:.image_base64}' "$tmp/big_shot.json" \
    | sm_call "$write_bin_hs" \
    | jq -e --argjson expected "$big_bytes" '.ok == true and .path == "shots/noise.jpg" and .bytes == $expected' >/dev/null
disk_bytes=$(docker exec "$app" stat -c '%s' "/work/$dir_aa/shots/noise.jpg")
test "$disk_bytes" = "$big_bytes"

png_oversize=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot","path":"shots/too-big.png"}')
printf '%s\n' "$png_oversize" | jq -e '.ok == false and (.error | contains(".jpg"))' >/dev/null

task aa '{"kind":"write_binary","path":"../escape.jpg","data_base64":"AQID"}' | jq -e '.ok == false' >/dev/null
docker exec "$app" ln -s /etc/passwd "/work/$dir_aa/shots/symlink.jpg"
task aa '{"kind":"write_binary","path":"shots/symlink.jpg","data_base64":"AQID"}' | jq -e '.ok == false and (.error | contains("符号链接"))' >/dev/null
docker exec "$app" ln -s /workspace/index.html "/work/$dir_aa/shots/symlink-inside.jpg"
task aa '{"kind":"write_binary","path":"shots/symlink-inside.jpg","data_base64":"AQID"}' | jq -e '.ok == false and (.error | contains("符号链接"))' >/dev/null

# 4. 校验浏览器容器安全加固、资源限额、无外挂卷与 SKYNET_SANDBOX_TCP_PORTS 注入。
docker stats --no-stream --format 'browser 资源实测: mem={{.MemUsage}} pids={{.PIDs}}' "$browser_cid" >&2 || true
docker inspect "$browser_cid" | jq -e --arg wcid "$ws_a_cid" --arg proj "$APP_PROJECT" '.[0] |
    (.Name | startswith("/" + $proj + "-sb-agent-browser-")) and
    .Config.User == "65532:65532" and
    .HostConfig.ReadonlyRootfs == true and
    .HostConfig.CapDrop == ["ALL"] and
    .HostConfig.Memory == 1073741824 and
    .HostConfig.PidsLimit == 256 and
    .HostConfig.NetworkMode == ("container:" + $wcid) and
    (.Mounts | length) == 0 and
    any(.Config.Env[]; . == "SKYNET_SANDBOX_TCP_PORTS=53,80,443") and
    all(.Config.Env[]; test("^(APP_DATABASE_CONFIG|APP_REGISTRATION_KEY|APP_SANDBOX_TOKEN)=") | not)' >/dev/null
docker exec "$browser_cid" test -S "/tmp/skynet-browser-daemon.sock"

# 5. 校验 SSRF、协议阻止、非白名单公网端口与 web-host 彻底移除。
for blocked_url in "web-host" "file:///etc/passwd" "http://169.254.169.254/latest/meta-data/" "https://example.com:8443/"; do
    browser_task aa "$(jq -cn --arg url "$blocked_url" '{kind:"browser",session_id:"s1",action:"navigate",url:$url}')" | jq -e '.ok == false' >/dev/null
done

# 6. 校验死循环页面超时重置会话并恢复，以及执行中断连经 stdin EOF -> bridge.mjs 立即重置会话。
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"navigate","url":"http://127.0.0.1:4173/hang.html"}' | jq -e '.ok == true' >/dev/null
sleep 0.4
hang_res=$(browser_task aa '{"kind":"browser","session_id":"s-hang","action":"snapshot","timeout_ms":1000}')
printf '%s\n' "$hang_res" | jq -e '.ok == false and (.error | contains("会话已重置"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"navigate","url":"http://127.0.0.1:4173/"}' | jq -e '.ok == true and .status == 200' >/dev/null

browser_task aa '{"kind":"browser","session_id":"s-cancel","action":"navigate","url":"http://127.0.0.1:4173/delayed.html"}' | jq -e '.ok == true' >/dev/null
cancel_hs=$(jq -cn --arg tok "$token" --arg lk "$dir_aa:project/$key_aa" --arg sp "$dir_aa" \
    '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,subpath:$sp,display_name:"demo",channel:"browser"}')
printf '%s' '{"kind":"browser","session_id":"s-cancel","action":"click","selector":"#delayed-btn","timeout_ms":10000}' | docker exec -i "$app" sh -c 'cat > /tmp/cancel.req'
printf '%s' "$cancel_hs" | docker exec -i "$app" sh -c 'cat > /tmp/cancel.hs'
printf '%s\n' "$client_script" | docker exec -i "$app" sh -c 'cat > /tmp/cancel_client.lua'
cancel_pid=$(docker exec -e "SM_PORT=$SM_PORT" -e "SM_HS=$cancel_hs" "$app" sh -c "../server_template/bin/lua /tmp/cancel_client.lua </tmp/cancel.req >/tmp/cancel.out 2>&1 & echo \$!")
test -n "$cancel_pid"
sleep 1
docker exec "$app" sh -c "kill $cancel_pid"
sleep 4
hits=$(docker exec "$ws_a_cid" python3 -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:4173/hit-count').read().decode())")
test "$hits" = "0"

# 7. 校验跨账号隔离：账号 B 的浏览器无法访问账号 A 工作容器内的 127.0.0.1:4173。
bb_res=$(browser_task bb '{"kind":"browser","session_id":"s2","action":"navigate","url":"http://127.0.0.1:4173/","timeout_ms":4000}')
printf '%s\n' "$bb_res" | jq -e '.ok == false' >/dev/null

# 8. 校验会话关闭、项目 release 整组回收，以及 existing_only 关闭不重建容器。
browser_task aa '{"kind":"browser","session_id":"s1","action":"close"}' | jq -e '.ok == true and .closed == true' >/dev/null
rel_hs=$(jq -cn --arg tok "$token" --arg lk "$dir_aa:project/$key_aa" \
    '{op:"release",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk}')
printf '' | sm_call "$rel_hs"
test -z "$(docker ps -aq --filter "label=io.skynet.sandbox-manager=$APP_PROJECT" --filter "id=$browser_cid")"
test -z "$(docker ps -aq --filter "label=io.skynet.sandbox-manager=$APP_PROJECT" --filter "id=$ws_a_cid")"

before_cids=$(owned -a | sort)
existing_out=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"close","existing_only":true}' true)
test -z "$existing_out"
after_cids=$(owned -a | sort)
test "$before_cids" = "$after_cids"

docker exec "$sm_name" sh -c 'touch /tmp/skynet-stop'
docker wait "$sm_name" >/dev/null
test -z "$(owned -a)"
echo 'Sandbox Manager 同生共死浏览器容器、bridge.mjs、setsid 预览、大截图、死循环重置、stdin EOF 取消与回收验证通过'
