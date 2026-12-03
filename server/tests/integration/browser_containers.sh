#!/bin/sh
# 验证隔离 Playwright 浏览器容器：安全边界、项目本地预览、srcdoc iframe、Web 宿主桥接与回收。
set -eu
cd "$(dirname "$0")/../../.."

APP_PROJECT="skynet-test-browser-$(openssl rand -hex 5)"
AGENT_BUILD_IMAGE=${1:-"$APP_PROJECT-agent:test"}
BUILT_AGENT=0
if [ $# -lt 1 ]; then
    BUILT_AGENT=1
fi
WEB_CLIENT_PORT=$((25000 + ($(od -An -N2 -tu2 /dev/urandom) % 5000)))
export APP_PROJECT AGENT_BUILD_IMAGE WEB_CLIENT_PORT
app="$APP_PROJECT-app-agent"
volume="${APP_PROJECT}_agent-work"
tmp=$(mktemp -d)
fixture_pid=

compose() { docker compose -p "$app" -f server/deploy/agent/compose.yaml "$@"; }
owned() { docker ps -q --filter "label=io.skynet.project-executor=$APP_PROJECT" "$@"; }
cleanup() {
    result=$?
    trap - EXIT
    if [ "$result" -ne 0 ]; then
        compose logs --tail=25 project-executor >&2 || true
        docker exec "$app" cat /tmp/bridge.log /tmp/host_fixture.log >&2 2>/dev/null || true
    fi
    if [ -n "$fixture_pid" ]; then kill "$fixture_pid" >/dev/null 2>&1 || true; fi
    compose --profile browser --profile workspace down --volumes >/dev/null 2>&1 || true
    docker volume rm "$volume" >/dev/null 2>&1 || true
    docker image rm "$APP_PROJECT-project-executor:local" >/dev/null 2>&1 || true
    docker image rm "$APP_PROJECT-agent-browser:local" >/dev/null 2>&1 || true
    if [ "$BUILT_AGENT" -eq 1 ]; then
        docker image rm "$AGENT_BUILD_IMAGE" >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

client() { docker exec -i "$app" bin/lua deploy/project/client.lua /dev/stdin; }
task() {
    owner=$1
    jq -cn --arg dir "$owner/projects/demo" --arg name "demo" --argjson task "$2" \
        '{directory:$dir,project_id:"cloud/demo",project_name:$name,task:$task}' | client
}
browser_task() {
    owner=$1
    task "$owner" "$2"
}

printf '跨应用验收运行器 %s 测试项目 %s 子项目 %s\n' "${SKYNET_E2E_RUNNER:--}" "${COMPOSE_PROJECT_NAME:--}" "$APP_PROJECT" >&2
if [ "$BUILT_AGENT" -eq 1 ]; then
    docker build --provenance=false -f server/Dockerfile --target agent -t "$AGENT_BUILD_IMAGE" . >/dev/null
fi
docker volume create "$volume" >/dev/null
compose --profile browser build project-executor browser >/dev/null
jq -n '{services:{agent:{entrypoint:["sleep","infinity"]}}}' >"$tmp/fixture.json"
compose -f "$tmp/fixture.json" up -d --wait --no-build >/dev/null

# 在宿主侧启动一个轻量 HTTP + WebSocket 夹具模拟 web-client，验证浏览器通过 Unix Socket 桥接访问 Web 宿主。
docker exec -d "$app" sh -c "SKYNET_BRIDGE_WATCH_STDIN=0 bin/lua deploy/project/web_host_bridge.lua /run/skynet-web-host/web-host.sock $WEB_CLIENT_PORT >/tmp/bridge.log 2>&1"
docker exec -i "$app" sh -c 'cat > /tmp/host_fixture.py' <<'PY'
import base64, hashlib, socket, threading, sys

port = int(sys.argv[1])
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", port))
srv.listen(16)

HTML = b"""<!doctype html><html><head><title>Skynet Web Host Fixture</title></head><body>
<h1>Skynet Web Host</h1>
<button id="ws-btn">Connect WS</button>
<div id="ws-out">idle</div>
<script>
document.getElementById('ws-btn').addEventListener('click', () => {
    const ws = new WebSocket(`ws://${location.host}/agent`);
    ws.onopen = () => ws.send('hello-host');
    ws.onmessage = (e) => { document.getElementById('ws-out').textContent = 'ws:' + e.data; };
    ws.onerror = () => { document.getElementById('ws-out').textContent = 'ws:error'; };
});
</script></body></html>"""

def handle(conn):
    try:
        req = b""
        while b"\r\n\r\n" not in req:
            chunk = conn.recv(4096)
            if not chunk:
                return
            req += chunk
        head = req.decode("latin1")
        headers = {}
        for line in head.split("\r\n")[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        if headers.get("upgrade", "").lower() == "websocket":
            key = headers["sec-websocket-key"]
            accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
            conn.sendall(
                f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n".encode()
            )
            frame = conn.recv(4096)
            if len(frame) >= 6:
                length = frame[1] & 0x7F
                mask = frame[2:6]
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(frame[6:6 + length]))
                reply = b"echo:" + payload
                conn.sendall(bytes([0x81, len(reply)]) + reply)
        else:
            conn.sendall(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: "
                + str(len(HTML)).encode()
                + b"\r\nConnection: close\r\n\r\n"
                + HTML
            )
    finally:
        conn.close()

while True:
    c, _ = srv.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
PY
docker exec -d "$app" sh -c "python3 /tmp/host_fixture.py $WEB_CLIENT_PORT >/tmp/host_fixture.log 2>&1"

# 等待桥接 socket 就绪
for _ in $(seq 1 40); do
    if docker exec "$app" test -S /run/skynet-web-host/web-host.sock; then break; fi
    sleep 0.1
done
docker exec "$app" test -S /run/skynet-web-host/web-host.sock

docker exec "$app" mkdir -p /work/aa/projects/demo /work/bb/projects/demo
docker exec -i "$app" sh -c 'cat > /work/aa/projects/demo/index.html' <<'HTML'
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

# 先在账号 A 的工作容器中启动本地静态预览服务（后台运行在 workspace 容器内，监听 127.0.0.1:4173）。
ws_a=$(task aa '{"kind":"shell","argv":["/bin/bash","--noprofile","--norc","-c","echo ready"],"mode":"use_default","cwd":"/workspace","ports":"53,80,443","timeout":10000}')
test "$ws_a" = "ready"
ws_a_cid=$(docker ps -q --no-trunc --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "label=com.docker.compose.service=workspace")
test -n "$ws_a_cid"
docker exec -d "$ws_a_cid" python3 -m http.server 4173 --bind 127.0.0.1 --directory /workspace

# 1. 打开账号 A 工作容器内的本地预览服务，检查主文档与 srcdoc iframe 都能生成交互引用。
nav=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"http://127.0.0.1:4173/"}')
printf '%s\n' "$nav" | jq -e '.ok == true and .status == 200 and .title == "子应用预览页" and (.frames | length) >= 2' >/dev/null
printf '%s\n' "$nav" | jq -r '.snapshot' | grep -q 'title="SubApp"'

input_ref=$(printf '%s\n' "$nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) textbox "名称".*/\1/p')
submit_ref=$(printf '%s\n' "$nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "提交".*/\1/p')
inner_ref=$(printf '%s\n' "$nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "子应用按钮".*/\1/p')
test -n "$input_ref" && test -n "$submit_ref" && test -n "$inner_ref"

# 2. 在主文档填写并点击提交，再直接用 @ref 点击 srcdoc iframe 里的按钮。
browser_task aa "$(jq -cn --arg ref "$input_ref" '{kind:"browser",session_id:"s1",action:"fill",ref:$ref,value:"Skynet"}')" | jq -e '.ok == true' >/dev/null
after_click=$(browser_task aa "$(jq -cn --arg ref "$submit_ref" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')")
printf '%s\n' "$after_click" | jq -r '.snapshot' | grep -q '已提交:Skynet'
inner_ref2=$(printf '%s\n' "$after_click" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "子应用按钮".*/\1/p')
after_inner=$(browser_task aa "$(jq -cn --arg ref "$inner_ref2" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')")
printf '%s\n' "$after_inner" | jq -r '.snapshot' | grep -q 'clicked-1'

# 3. 控制台日志、evaluate（跨 iframe）、viewport 和截屏。
browser_task aa '{"kind":"browser","session_id":"s1","action":"console"}' | jq -e '.ok == true and (.console | map(.text) | any(. == "preview-warn"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","frame":"SubApp","script":"document.getElementById(\"inner-out\").textContent"}' | jq -e '.ok == true and .value == "clicked-1"' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"viewport","width":390,"height":844}' | jq -e '.ok == true and .viewport.width == 390 and .viewport.height == 844' >/dev/null
shot=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot"}')
printf '%s\n' "$shot" | jq -e '.ok == true and .mime_type == "image/jpeg" and .width == 390 and .height == 844 and .bytes > 1000 and (.image_base64 | length) > 1000' >/dev/null
shot_b64=$(printf '%s\n' "$shot" | jq -r '.image_base64')
task aa "$(jq -cn --arg b64 "$shot_b64" '{kind:"write_binary",path:"shots/mobile.jpg",data_base64:$b64}')" | jq -e '.ok == true and .path == "shots/mobile.jpg" and .bytes > 1000' >/dev/null
docker exec "$app" test -s /work/aa/projects/demo/shots/mobile.jpg
task aa '{"kind":"write_binary","path":"../escape.jpg","data_base64":"AQID"}' | jq -e '.ok == false' >/dev/null

# 4. 校验浏览器容器自身的安全加固与挂载边界（无 /workspace、只读根文件系统、降权、共享所属 workspace 网络）。
browser_cid=$(docker ps -q --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "label=com.docker.compose.service=browser")
test -n "$browser_cid"
docker inspect "$browser_cid" | jq -e --arg wcid "$ws_a_cid" '.[0] |
    .Config.User == "65532:65532" and
    .HostConfig.ReadonlyRootfs == true and
    .HostConfig.CapDrop == ["ALL"] and
    .HostConfig.NetworkMode == ("container:" + $wcid) and
    ([.Mounts[].Destination] == ["/run/skynet-web-host"]) and
    (.Mounts[0].RW == false) and
    all(.Config.Env[]; test("^(APP_DATABASE_CONFIG|APP_REGISTRATION_KEY)=") | not)' >/dev/null

# 5. 校验 SSRF 与协议阻止。
for blocked_url in "file:///etc/passwd" "http://169.254.169.254/latest/meta-data/" "http://127.0.0.1:18083/"; do
    browser_task aa "$(jq -cn --arg url "$blocked_url" '{kind:"browser",session_id:"s1",action:"navigate",url:$url}')" | jq -e '.ok == false' >/dev/null
done

# 6. 校验通过 web-host 快捷地址访问 Web 宿主及 WebSocket 握手升级。
host_nav=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"web-host"}')
printf '%s\n' "$host_nav" | jq -e '.ok == true and .status == 200 and .title == "Skynet Web Host Fixture"' >/dev/null
ws_btn=$(printf '%s\n' "$host_nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "Connect WS".*/\1/p')
browser_task aa "$(jq -cn --arg ref "$ws_btn" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')" | jq -e '.ok == true' >/dev/null
ws_wait=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"wait","text":"ws:echo:hello-host","timeout_ms":5000}')
printf '%s\n' "$ws_wait" | jq -r '.snapshot' | grep -q 'ws:echo:hello-host'

# 7. 校验跨账号隔离：账号 B 的浏览器无法访问账号 A 工作容器内的 127.0.0.1:4173。
bb_res=$(browser_task bb '{"kind":"browser","session_id":"s2","action":"navigate","url":"http://127.0.0.1:4173/","timeout_ms":4000}')
printf '%s\n' "$bb_res" | jq -e '.ok == false' >/dev/null

# 8. 校验会话关闭与项目 release 同步回收 browser + workspace 容器。
browser_task aa '{"kind":"browser","session_id":"s1","action":"close"}' | jq -e '.ok == true and .closed == true' >/dev/null
echo '{"release":true,"directory":"aa/projects/demo","project_id":"cloud/demo"}' | client
test -z "$(docker ps -aq --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "id=$browser_cid")"
test -z "$(docker ps -aq --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "id=$ws_a_cid")"

compose stop >/dev/null
test -z "$(owned -a)"
echo '隔离 Playwright 浏览器容器、iframe 交互、Web 宿主桥接、安全边界与回收验证通过'
