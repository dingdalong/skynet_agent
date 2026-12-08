#!/bin/sh
# 验证隔离 Playwright 浏览器容器：setsid 预览服务、大截图无截断、死循环重置与取消、browser-control 子目录清理与回收。
set -eu
cd "$(dirname "$0")/../../../.."

APP_PROJECT="skynet-test-browser-$(openssl rand -hex 5)"
APP_IMAGE=${1:-"$APP_PROJECT-agent:test"}
BUILT_AGENT=0
if [ $# -lt 1 ]; then
    BUILT_AGENT=1
fi
export APP_PROJECT APP_IMAGE
app="$APP_PROJECT-app-agent"
volume="${APP_PROJECT}_vol_agent"
tmp=$(mktemp -d)

compose() { docker compose -p "$app" -f server/agent/deploy/compose.yaml "$@"; }
owned() { docker ps -q --filter "label=io.skynet.project-executor=$APP_PROJECT" "$@"; }
cleanup() {
    result=$?
    trap - EXIT
    if [ "$result" -ne 0 ]; then
        compose logs --tail=25 project-executor >&2 || true
    fi
    compose down --volumes --remove-orphans >/dev/null 2>&1 || true
    for cid in $(owned -a); do docker rm -fv "$cid" >/dev/null 2>&1 || true; done
    docker volume rm "$volume" >/dev/null 2>&1 || true
    docker image rm "$APP_PROJECT-agent-workspace:local" >/dev/null 2>&1 || true
    docker image rm "$APP_PROJECT-project-executor:local" >/dev/null 2>&1 || true
    docker image rm "$APP_PROJECT-agent-browser:local" >/dev/null 2>&1 || true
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
local payload = io.read("a")
local fd = assert(sock.socket(sock.AF_UNIX, sock.SOCK_STREAM, 0))
assert(sock.connect(fd, { family = sock.AF_UNIX, path = "/run/skynet-project/broker.sock" }))
local req = string.pack(">I4", #payload) .. payload
local off = 0
while off < #req do
    local n = assert(unistd.write(fd, req, #req - off, off))
    off = off + n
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
    local head = exact(8)
    if not head then break end
    local kind, len = string.unpack(">BxxxI4", head)
    local body = len > 0 and assert(exact(len)) or ""
    if kind == 1 then io.stdout:write(body); io.stdout:flush()
    elseif kind == 2 then io.stderr:write(body); io.stderr:flush()
    elseif kind == 3 then code = body:byte(1) or 125; break end
end
unistd.close(fd)
os.exit(code)
'
client() { docker exec -i "$app" ../server_template/bin/lua -e "$client_script"; }

key_aa="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
key_bb="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
dir_aa="aa/projects-by-id/$key_aa"
dir_bb="bb/projects-by-id/$key_bb"
task() {
    owner=$1
    if [ "$owner" = aa ]; then
        dir=$dir_aa; pid="project/$key_aa"
    else
        dir=$dir_bb; pid="project/$key_bb"
    fi
    jq -cn --arg dir "$dir" --arg pid "$pid" --argjson task "$2" \
        '{directory:$dir,project_id:$pid,project_name:"demo",task:$task}' | client
}
browser_task() {
    task "$1" "$2"
}

printf '跨应用验收运行器 %s 测试项目 %s 子项目 %s\n' "${SKYNET_E2E_RUNNER:--}" "${COMPOSE_PROJECT_NAME:--}" "$APP_PROJECT" >&2
if [ "$BUILT_AGENT" -eq 1 ]; then
    make -C server/agent AGENT_IMAGE="$APP_IMAGE" build-agent >/dev/null
fi
docker volume create --label "io.skynet.project=$APP_PROJECT" --label "io.skynet.app=agent" "$volume" >/dev/null
make -C server/agent APP_PROJECT="$APP_PROJECT" build-agent-workspace build-project-executor build-agent-browser >/dev/null
jq -n --arg vol "$volume" \
    '{services:{agent:{entrypoint:["sleep","infinity"],volumes:[($vol+":/work")]}},volumes:{($vol):{external:true}}}' \
    >"$tmp/fixture.json"
compose -f "$tmp/fixture.json" up -d --wait --no-build >/dev/null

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

# 经正常 shell 任务用 setsid nohup 启动本地预览服务，确认命令结束后服务仍在工作区容器内运行。
ws_a=$(task aa '{"kind":"shell","argv":["/bin/bash","--noprofile","--norc","-c","setsid nohup python3 /workspace/preview_server.py </dev/null >/tmp/preview.log 2>&1 & echo ready"],"cwd":"/workspace","ports":"53,80,443","timeout":10000}')
test "$ws_a" = "ready"
ws_a_cid=$(docker ps -q --no-trunc --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "label=com.docker.compose.service=workspace")
test -n "$ws_a_cid"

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

# 3. 控制台日志、evaluate（跨 iframe）、元素截图真实尺寸、大于 64 KiB 的 1280x800 大图与超限 PNG 报错。
browser_task aa '{"kind":"browser","session_id":"s1","action":"console"}' | jq -e '.ok == true and (.console | map(.text) | any(. == "preview-warn"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","frame":"SubApp","script":"document.getElementById(\"inner-out\").textContent"}' | jq -e '.ok == true and .value == "clicked-1"' >/dev/null

elem_shot=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot","selector":"#submit-btn"}')
printf '%s\n' "$elem_shot" | jq -e '.ok == true and .width > 0 and .width < 1280 and .height > 0 and .height < 800' >/dev/null

browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"http://127.0.0.1:4173/noise.html"}' | jq -e '.ok == true' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot"}' >"$tmp/big_shot.json"
jq -e '.ok == true and .mime_type == "image/jpeg" and .width == 1280 and .height == 800 and .bytes > 50000 and (.image_base64 | length) > 65536' "$tmp/big_shot.json" >/dev/null
big_bytes=$(jq -r '.bytes' "$tmp/big_shot.json")
jq -c --arg dir "$dir_aa" --arg pid "project/$key_aa" '{directory:$dir,project_id:$pid,project_name:"demo",task:{kind:"write_binary",path:"shots/noise.jpg",data_base64:.image_base64}}' "$tmp/big_shot.json" | client | jq -e --argjson expected "$big_bytes" '.ok == true and .path == "shots/noise.jpg" and .bytes == $expected' >/dev/null
disk_bytes=$(docker exec "$app" stat -c '%s' "/work/$dir_aa/shots/noise.jpg")
test "$disk_bytes" = "$big_bytes"

png_oversize=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot","path":"shots/too-big.png"}')
printf '%s\n' "$png_oversize" | jq -e '.ok == false and (.error | contains(".jpg"))' >/dev/null

task aa '{"kind":"write_binary","path":"../escape.jpg","data_base64":"AQID"}' | jq -e '.ok == false' >/dev/null
docker exec "$app" ln -s /etc/passwd "/work/$dir_aa/shots/symlink.jpg"
task aa '{"kind":"write_binary","path":"shots/symlink.jpg","data_base64":"AQID"}' | jq -e '.ok == false and (.error | contains("符号链接"))' >/dev/null
docker exec "$app" ln -s /workspace/index.html "/work/$dir_aa/shots/symlink-inside.jpg"
task aa '{"kind":"write_binary","path":"shots/symlink-inside.jpg","data_base64":"AQID"}' | jq -e '.ok == false and (.error | contains("符号链接"))' >/dev/null

# 4. 校验浏览器容器安全加固、资源限额与独立 browser-control 子目录挂载边界。
browser_cid=$(docker ps -q --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "label=com.docker.compose.service=browser")
test -n "$browser_cid"
docker stats --no-stream --format 'browser 资源实测: mem={{.MemUsage}} pids={{.PIDs}}' "$browser_cid" >&2 || true
browser_key=$(docker inspect -f '{{index .Config.Labels "io.skynet.workspace"}}' "$browser_cid")
test -n "$browser_key"
docker inspect "$browser_cid" | jq -e --arg wcid "$ws_a_cid" --arg proj "$APP_PROJECT" --arg key "$browser_key" '.[0] |
    (.Name | startswith("/" + $proj + "-browser-")) and
    .Config.User == "65532:65532" and
    .HostConfig.ReadonlyRootfs == true and
    .HostConfig.CapDrop == ["ALL"] and
    .HostConfig.Memory == 1073741824 and
    .HostConfig.PidsLimit == 256 and
    .HostConfig.NetworkMode == ("container:" + $wcid) and
    ([.Mounts[].Destination] == ["/run/skynet-browser"]) and
    (.HostConfig.Mounts[0].VolumeOptions.Subpath == $key) and
    all(.Config.Env[]; test("^(APP_DATABASE_CONFIG|APP_REGISTRATION_KEY)=") | not)' >/dev/null
compose exec -T project-executor test -S "/run/skynet-browser-control/$browser_key/daemon.sock"

# 5. 校验 SSRF、协议阻止与 web-host 彻底移除。
for blocked_url in "web-host" "file:///etc/passwd" "http://169.254.169.254/latest/meta-data/" "http://127.0.0.1:18083/"; do
    browser_task aa "$(jq -cn --arg url "$blocked_url" '{kind:"browser",session_id:"s1",action:"navigate",url:$url}')" | jq -e '.ok == false' >/dev/null
done

# 6. 校验死循环页面超时重置会话并恢复，以及执行中取消不会触发延迟点击。
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"navigate","url":"http://127.0.0.1:4173/hang.html"}' | jq -e '.ok == true' >/dev/null
sleep 0.4
hang_res=$(browser_task aa '{"kind":"browser","session_id":"s-hang","action":"snapshot","timeout_ms":1000}')
printf '%s\n' "$hang_res" | jq -e '.ok == false and (.error | contains("会话已重置"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"navigate","url":"http://127.0.0.1:4173/"}' | jq -e '.ok == true and .status == 200' >/dev/null

browser_task aa '{"kind":"browser","session_id":"s-cancel","action":"navigate","url":"http://127.0.0.1:4173/delayed.html"}' | jq -e '.ok == true' >/dev/null
jq -cn --arg dir "$dir_aa" --arg pid "project/$key_aa" '{directory:$dir,project_id:$pid,project_name:"demo",task:{kind:"browser",session_id:"s-cancel",action:"click",selector:"#delayed-btn",timeout_ms:10000}}' | docker exec -i "$app" sh -c 'cat > /tmp/cancel.req'
printf '%s\n' "$client_script" | docker exec -i "$app" sh -c 'cat > /tmp/cancel_client.lua'
cancel_pid=$(docker exec "$app" sh -c '../server_template/bin/lua /tmp/cancel_client.lua </tmp/cancel.req >/tmp/cancel.out 2>&1 & echo $!')
test -n "$cancel_pid"
sleep 1
docker exec "$app" sh -c "kill $cancel_pid"
sleep 4
hits=$(docker exec "$ws_a_cid" python3 -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:4173/hit-count').read().decode())")
test "$hits" = "0"

# 7. 校验跨账号隔离：账号 B 的浏览器无法访问账号 A 工作容器内的 127.0.0.1:4173。
bb_res=$(browser_task bb '{"kind":"browser","session_id":"s2","action":"navigate","url":"http://127.0.0.1:4173/","timeout_ms":4000}')
printf '%s\n' "$bb_res" | jq -e '.ok == false' >/dev/null

# 8. 校验会话关闭、项目 release 回收、browser-control 子目录同步清理，以及 existing_only 关闭不重建容器。
browser_task aa '{"kind":"browser","session_id":"s1","action":"close"}' | jq -e '.ok == true and .closed == true' >/dev/null
jq -cn --arg dir "$dir_aa" --arg pid "project/$key_aa" '{release:true,directory:$dir,project_id:$pid}' | client
test -z "$(docker ps -aq --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "id=$browser_cid")"
test -z "$(docker ps -aq --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "id=$ws_a_cid")"
compose exec -T project-executor test ! -e "/run/skynet-browser-control/$browser_key"

before_cids=$(owned -a | sort)
existing_only_close=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"close","existing_only":true}')
printf '%s\n' "$existing_only_close" | jq -e '.ok == true and .action == "close" and .closed == false' >/dev/null
after_cids=$(owned -a | sort)
test "$before_cids" = "$after_cids"

compose stop >/dev/null
test -z "$(owned -a)"
echo '隔离 Playwright 浏览器容器、setsid 预览、大截图、超时取消、browser-control 清理与回收验证通过'
