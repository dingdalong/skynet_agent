#!/bin/sh
# 验证隔离 Playwright 浏览器容器：大截图无截断、死循环重置与取消、Cookie 隔离、安全边界、srcdoc iframe、Web 宿主桥接与回收。
set -eu
cd "$(dirname "$0")/../../../.."

APP_PROJECT="skynet-test-browser-$(openssl rand -hex 5)"
APP_IMAGE=${1:-"$APP_PROJECT-agent:test"}
BUILT_AGENT=0
if [ $# -lt 1 ]; then
    BUILT_AGENT=1
fi
WEB_CLIENT_PORT=$((25000 + ($(od -An -N2 -tu2 /dev/urandom) % 5000)))
export APP_PROJECT APP_IMAGE WEB_CLIENT_PORT
app="$APP_PROJECT-app-agent"
volume="${APP_PROJECT}_agent-work"
tmp=$(mktemp -d)
fixture_pid=

compose() { docker compose -p "$app" -f server/agent/deploy/compose.yaml "$@"; }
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
        docker image rm "$APP_IMAGE" >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

client() { docker exec -i "$app" ../server_template/bin/lua deploy/project/client.lua /dev/stdin; }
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
    make -C server/agent AGENT_IMAGE="$APP_IMAGE" build-agent >/dev/null
fi
docker volume create "$volume" >/dev/null
make -C server/agent APP_PROJECT="$APP_PROJECT" build-project-executor build-agent-browser >/dev/null
jq -n '{services:{agent:{entrypoint:["sleep","infinity"]}}}' >"$tmp/fixture.json"
compose -f "$tmp/fixture.json" up -d --wait --no-build >/dev/null

# 在宿主侧启动一个轻量 HTTP + WebSocket 夹具模拟 web-client，验证 Web 宿主入口主机名 skynet-<端口>.localhost 与 Cookie 隔离。
docker exec -d "$app" sh -c "SKYNET_BRIDGE_WATCH_STDIN=0 ../server_template/bin/lua deploy/project/web_host_bridge.lua /run/skynet-web-host/web-host.sock $WEB_CLIENT_PORT >/tmp/bridge.log 2>&1"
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
        lines = head.split("\r\n")
        path = lines[0].split(" ")[1] if len(lines[0].split(" ")) >= 2 else "/"
        headers = {}
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        entry_host = f"skynet-{port}.localhost:{port}"
        if headers.get("host") != entry_host:
            # 与 web-client 的 nginx 一致：非入口主机名统一跳转到 skynet-<端口>.localhost。
            conn.sendall(f"HTTP/1.1 302 Found\r\nLocation: http://{entry_host}{path}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".encode())
            return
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
        elif path == "/cookie-echo":
            cookie_val = headers.get("cookie", "")
            body = f"<!doctype html><html><title>Host Cookie Echo</title><body><pre id='cookie'>{cookie_val}</pre></body></html>".encode("utf-8")
            conn.sendall(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: "
                + str(len(body)).encode()
                + b"\r\nConnection: close\r\n\r\n"
                + body
            )
        else:
            conn.sendall(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
                b"Set-Cookie: skynet_session=host-secret-token; Path=/; HttpOnly; SameSite=Strict\r\n"
                b"Content-Length: "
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

# 在账号 A 的工作容器中启动本地预览服务（127.0.0.1:4173），覆盖高信息量噪点页、死循环页、延迟按钮页与 Cookie 回显。
ws_a=$(task aa '{"kind":"shell","argv":["/bin/bash","--noprofile","--norc","-c","echo ready"],"mode":"use_default","cwd":"/workspace","ports":"53,80,443","timeout":10000}')
test "$ws_a" = "ready"
ws_a_cid=$(docker ps -q --no-trunc --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "label=com.docker.compose.service=workspace")
test -n "$ws_a_cid"
docker exec -i "$ws_a_cid" sh -c 'cat > /workspace/preview_server.py' <<'PY'
import http.server, os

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
        elif self.path == "/echo-cookie":
            cookie = self.headers.get("Cookie", "")
            body = f"<!doctype html><html><title>Preview Cookie</title><body><pre id='cookie'>{cookie}</pre></body></html>".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/set-localhost-cookie":
            body = b"<!doctype html><html><title>Set Localhost Cookie</title><body>ok</body></html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Set-Cookie", "skynet_session=evil-preview; Domain=localhost; Path=/")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            super().do_GET()

http.server.ThreadingHTTPServer(("127.0.0.1", 4173), Handler).serve_forever()
PY
docker exec -d "$ws_a_cid" /usr/local/libexec/workspace-sandbox /workspace -- python3 /workspace/preview_server.py

# 等待预览服务就绪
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

# 2. 在主文档填写后，验证单调递增引用编号（P2-12：旧引用被拒绝），再用新引用提交并点击 srcdoc iframe 按钮。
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

# 3. 控制台日志、evaluate（跨 iframe）、元素截图真实尺寸（P2-13）、以及超过 64 KB 的 1280×800 大图（P1-1）与超限 PNG 报错（P2-13）。
browser_task aa '{"kind":"browser","session_id":"s1","action":"console"}' | jq -e '.ok == true and (.console | map(.text) | any(. == "preview-warn"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"evaluate","frame":"SubApp","script":"document.getElementById(\"inner-out\").textContent"}' | jq -e '.ok == true and .value == "clicked-1"' >/dev/null

elem_shot=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot","selector":"#submit-btn"}')
printf '%s\n' "$elem_shot" | jq -e '.ok == true and .width > 0 and .width < 1280 and .height > 0 and .height < 800' >/dev/null

browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"http://127.0.0.1:4173/noise.html"}' | jq -e '.ok == true' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot"}' >"$tmp/big_shot.json"
jq -e '.ok == true and .mime_type == "image/jpeg" and .width == 1280 and .height == 800 and .bytes > 50000 and (.image_base64 | length) > 65536' "$tmp/big_shot.json" >/dev/null
big_bytes=$(jq -r '.bytes' "$tmp/big_shot.json")
jq -c '{directory:"aa/projects/demo",project_id:"cloud/demo",project_name:"demo",task:{kind:"write_binary",path:"shots/noise.jpg",data_base64:.image_base64}}' "$tmp/big_shot.json" | client | jq -e --argjson expected "$big_bytes" '.ok == true and .path == "shots/noise.jpg" and .bytes == $expected' >/dev/null
disk_bytes=$(docker exec "$app" stat -c '%s' /work/aa/projects/demo/shots/noise.jpg)
test "$disk_bytes" = "$big_bytes"

# .png 路径超 512 KiB 时必须报错，不能静默写 JPEG 进 .png
png_oversize=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"screenshot","path":"shots/too-big.png"}')
printf '%s\n' "$png_oversize" | jq -e '.ok == false and (.error | contains(".jpg"))' >/dev/null

# 路径穿越与符号链接拒绝（P2-4：工作区外和工作区内指向文件的符号链接均拒绝）
task aa '{"kind":"write_binary","path":"../escape.jpg","data_base64":"AQID"}' | jq -e '.ok == false' >/dev/null
docker exec "$app" ln -s /etc/passwd /work/aa/projects/demo/shots/symlink.jpg
task aa '{"kind":"write_binary","path":"shots/symlink.jpg","data_base64":"AQID"}' | jq -e '.ok == false and (.error | contains("符号链接"))' >/dev/null
docker exec "$app" ln -s /workspace/index.html /work/aa/projects/demo/shots/symlink-inside.jpg
task aa '{"kind":"write_binary","path":"shots/symlink-inside.jpg","data_base64":"AQID"}' | jq -e '.ok == false and (.error | contains("符号链接"))' >/dev/null

# 4. 校验浏览器容器自身的安全加固、限额（P2-1）与挂载边界。
browser_cid=$(docker ps -q --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "label=com.docker.compose.service=browser")
test -n "$browser_cid"
docker stats --no-stream --format 'browser 资源实测: mem={{.MemUsage}} pids={{.PIDs}}' "$browser_cid" >&2 || true
docker inspect "$browser_cid" | jq -e --arg wcid "$ws_a_cid" '.[0] |
    .Config.User == "65532:65532" and
    .HostConfig.ReadonlyRootfs == true and
    .HostConfig.CapDrop == ["ALL"] and
    .HostConfig.Memory == 1073741824 and
    .HostConfig.PidsLimit == 256 and
    .HostConfig.NetworkMode == ("container:" + $wcid) and
    ([.Mounts[].Destination] == ["/run/skynet-web-host"]) and
    (.Mounts[0].RW == false) and
    all(.Config.Env[]; test("^(APP_DATABASE_CONFIG|APP_REGISTRATION_KEY)=") | not)' >/dev/null

# 5. 校验 SSRF、协议阻止与禁止回环直连 Web 宿主端口（P1-4）。
for blocked_url in "file:///etc/passwd" "http://169.254.169.254/latest/meta-data/" "http://127.0.0.1:18083/" "http://127.0.0.1:${WEB_CLIENT_PORT}/" "http://skynet-${WEB_CLIENT_PORT}.localhost:4173/"; do
    browser_task aa "$(jq -cn --arg url "$blocked_url" '{kind:"browser",session_id:"s1",action:"navigate",url:$url}')" | jq -e '.ok == false' >/dev/null
done

# 6. 校验 web-host 走 Web 宿主入口主机名 skynet-<端口>.localhost、WebSocket 握手及 Cookie 与预览完全隔离（P1-4）。
host_nav=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"web-host"}')
printf '%s\n' "$host_nav" | jq -e --arg expected "http://skynet-${WEB_CLIENT_PORT}.localhost:${WEB_CLIENT_PORT}/" '.ok == true and .status == 200 and .url == $expected and .title == "Skynet Web Host Fixture"' >/dev/null
ws_btn=$(printf '%s\n' "$host_nav" | jq -r '.snapshot' | sed -n 's/^- @\(e[0-9]*\) button "Connect WS".*/\1/p')
browser_task aa "$(jq -cn --arg ref "$ws_btn" '{kind:"browser",session_id:"s1",action:"click",ref:$ref}')" | jq -e '.ok == true' >/dev/null
ws_wait=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"wait","text":"ws:echo:hello-host","timeout_ms":5000}')
printf '%s\n' "$ws_wait" | jq -r '.snapshot' | grep -q 'ws:echo:hello-host'

# 同会话打开 127.0.0.1 与 localhost 预览页，均不能收到宿主 skynet_session Cookie。
for preview_url in "http://127.0.0.1:4173/echo-cookie" "http://localhost:4173/echo-cookie"; do
    preview_cookie=$(browser_task aa "$(jq -cn --arg url "$preview_url" '{kind:"browser",session_id:"s1",action:"navigate",url:$url}')")
    printf '%s\n' "$preview_cookie" | jq -e '.ok == true' >/dev/null
    ! printf '%s\n' "$preview_cookie" | jq -r '.snapshot' | grep -q 'host-secret-token'
done

# 实测 Domain=localhost Cookie 不会污染 Web 宿主入口主机名。
browser_task aa '{"kind":"browser","session_id":"s1","action":"navigate","url":"http://localhost:4173/set-localhost-cookie"}' | jq -e '.ok == true' >/dev/null
host_cookie=$(browser_task aa "$(jq -cn --arg url "http://skynet-${WEB_CLIENT_PORT}.localhost:${WEB_CLIENT_PORT}/cookie-echo" '{kind:"browser",session_id:"s1",action:"navigate",url:$url}')")
printf '%s\n' "$host_cookie" | jq -e '.ok == true' >/dev/null
printf '%s\n' "$host_cookie" | jq -r '.snapshot' | grep -q 'host-secret-token'
! printf '%s\n' "$host_cookie" | jq -r '.snapshot' | grep -q 'evil-preview'

# 7. 校验死循环页面超时重置会话并恢复，以及执行中取消不会触发延迟点击（P1-3）。
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"navigate","url":"http://127.0.0.1:4173/hang.html"}' | jq -e '.ok == true' >/dev/null
sleep 0.4
hang_res=$(browser_task aa '{"kind":"browser","session_id":"s-hang","action":"snapshot","timeout_ms":1000}')
printf '%s\n' "$hang_res" | jq -e '.ok == false and (.error | contains("会话已重置"))' >/dev/null
browser_task aa '{"kind":"browser","session_id":"s-hang","action":"navigate","url":"http://127.0.0.1:4173/"}' | jq -e '.ok == true and .status == 200' >/dev/null

browser_task aa '{"kind":"browser","session_id":"s-cancel","action":"navigate","url":"http://127.0.0.1:4173/delayed.html"}' | jq -e '.ok == true' >/dev/null
jq -cn '{directory:"aa/projects/demo",project_id:"cloud/demo",project_name:"demo",task:{kind:"browser",session_id:"s-cancel",action:"click",selector:"#delayed-btn",timeout_ms:10000}}' | docker exec -i "$app" sh -c 'cat > /tmp/cancel.req'
cancel_pid=$(docker exec "$app" sh -c '../server_template/bin/lua deploy/project/client.lua /tmp/cancel.req >/tmp/cancel.out 2>&1 & echo $!')
test -n "$cancel_pid"
sleep 1
docker exec "$app" sh -c "kill $cancel_pid"
sleep 4
hits=$(docker exec "$ws_a_cid" python3 -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:4173/hit-count').read().decode())")
test "$hits" = "0"

# 8. 校验跨账号隔离：账号 B 的浏览器无法访问账号 A 工作容器内的 127.0.0.1:4173。
bb_res=$(browser_task bb '{"kind":"browser","session_id":"s2","action":"navigate","url":"http://127.0.0.1:4173/","timeout_ms":4000}')
printf '%s\n' "$bb_res" | jq -e '.ok == false' >/dev/null

# 9. 校验会话关闭、项目 release 回收，以及 existing_only 关闭不重建已回收容器（P2-6）。
browser_task aa '{"kind":"browser","session_id":"s1","action":"close"}' | jq -e '.ok == true and .closed == true' >/dev/null
echo '{"release":true,"directory":"aa/projects/demo","project_id":"cloud/demo"}' | client
test -z "$(docker ps -aq --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "id=$browser_cid")"
test -z "$(docker ps -aq --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "id=$ws_a_cid")"

before_cids=$(owned -a | sort)
existing_only_close=$(browser_task aa '{"kind":"browser","session_id":"s1","action":"close","existing_only":true}')
printf '%s\n' "$existing_only_close" | jq -e '.ok == true and .action == "close" and .closed == false' >/dev/null
after_cids=$(owned -a | sort)
test "$before_cids" = "$after_cids"

compose stop >/dev/null
test -z "$(owned -a)"
echo '隔离 Playwright 浏览器容器、大截图、超时取消、Cookie 隔离、安全边界与回收验证通过'
