#!/bin/sh
# 验证干净工作区镜像、账号子目录挂载、Landlock TCP 白名单、setsid 后台进程、取消、命名及回收。
set -eu
cd "$(dirname "$0")/../../../.."
APP_PROJECT="skynet-test-work-$(openssl rand -hex 5)"
APP_IMAGE=${1:?需要 Agent 测试镜像}
export APP_PROJECT APP_IMAGE
app="$APP_PROJECT-app-agent"
volume="${APP_PROJECT}_vol_agent"
tmp=$(mktemp -d)
blocker=
compose() { docker compose -p "$app" -f server/agent/deploy/compose.yaml "$@"; }
workers() { docker ps -q --filter "label=io.skynet.project-executor=$APP_PROJECT" --filter "label=com.docker.compose.service=workspace" "$@"; }
cleanup() {
    result=$?
    trap - EXIT
    if [ "$result" -ne 0 ]; then compose logs --tail=25 project-executor >&2 || true; fi
    if [ -n "$blocker" ]; then docker rm "$blocker" >/dev/null 2>&1 || true; fi
    compose down --volumes --remove-orphans
    docker volume rm "$volume" >/dev/null 2>&1 || true
    docker image rm "$APP_PROJECT-agent-workspace:local" >/dev/null 2>&1 || true
    docker image rm "$APP_PROJECT-project-executor:local" >/dev/null 2>&1 || true
    rm -rf "$tmp"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 直接经 broker.sock 发送长度前缀 JSON 并转发 stdout/stderr 帧，不依赖已删除的 client.lua。
client() {
    docker exec -i "$app" ../server_template/bin/lua -e '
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
}

key_aa="11111111111111111111111111111111"
key_bb="22222222222222222222222222222222"
dir_aa="aa/projects-by-id/$key_aa"
dir_bb="bb/projects-by-id/$key_bb"
display_aa=测试呀
task() {
    owner=$1
    if [ "$owner" = aa ]; then
        dir=$dir_aa; pid="project/$key_aa"; display=$display_aa
    else
        dir=$dir_bb; pid="project/$key_bb"; display=测试呀
    fi
    jq -cn --arg dir "$dir" --arg pid "$pid" --arg name "$display" --argjson task "$2" \
        '{directory:$dir,project_id:$pid,project_name:$name,task:$task}' | client
}
shell_task() {
    job=$(jq -cn --arg script "$2" --arg ports "${3:-53,80,443}" \
        '{kind:"shell",argv:["/bin/bash","--noprofile","--norc","-c",$script],cwd:"/workspace",ports:$ports,timeout:10000}')
    task "$1" "$job"
}

printf '跨应用验收运行器 %s 测试项目 %s 子项目 %s\n' "${SKYNET_E2E_RUNNER:--}" "${COMPOSE_PROJECT_NAME:--}" "$APP_PROJECT" >&2
docker volume create --label "io.skynet.project=$APP_PROJECT" --label "io.skynet.app=agent" "$volume" >/dev/null
make -C server/agent APP_PROJECT="$APP_PROJECT" build-agent-workspace build-project-executor >/dev/null
jq -n --arg fixture "$PWD/server/agent/tests/integration/" --arg vol "$volume" \
    '{services:{agent:{entrypoint:["sleep","infinity"],volumes:[($vol+":/work"), (("tool_process.config","tool_process_probe.lua") as $f | $fixture+$f+":/opt/skynet/server/agent/tests/integration/"+$f+":ro")]}},volumes:{($vol):{external:true}}}' \
    >"$tmp/fixture.json"
compose -f "$tmp/fixture.json" up -d --wait --no-build

# 核对 project-executor 镜像不再携带 curl、docker CLI 或 uconv。
compose exec -T project-executor sh -eu -c 'test ! -x /usr/bin/curl && test ! -x /usr/local/bin/docker && test ! -x /usr/bin/uconv'

docker exec "$app" mkdir -p "/work/$dir_aa" "/work/$dir_bb"
shell_task aa 'pwd && echo aa > marker' >"$tmp/a" & a=$!
shell_task bb 'pwd && echo bb > marker' >"$tmp/b" & b=$!
shell_task aa 'pwd && echo shared > peer-file' >"$tmp/peer" & peer=$!
wait "$a"; wait "$b"; wait "$peer"
for f in a b peer; do test "$(cat "$tmp/$f")" = /workspace; done
test "$(shell_task aa 'cat peer-file')" = shared

# 验证 Skynet Runtime 直连 broker.sock 与取消行为。
docker exec -e SKYNET_TEST_PROJECT_CONTAINER=1 -e SKYNET_TEST_PROJECT_DIR="$dir_aa" -e SKYNET_TEST_PROJECT_ID="project/$key_aa" \
    "$app" ../server_template/3rd/skynet/skynet tests/integration/tool_process.config
test "$(shell_task aa 'test ! -e late && cat marker')" = aa

# 核对干净工作区镜像不含 /opt/skynet、/work/aa、/var/run/docker.sock 且根文件系统只读。
for account in aa bb; do
    test "$(shell_task "$account" 'cat marker && test ! -e /opt/skynet && test ! -e /work/aa && test ! -e /work/bb && test ! -e /var/run/docker.sock')" = "$account"
done

# 验证 setsid nohup 启动的本地服务在命令结束后仍存活，且 bash 内直连非白名单端口被 Landlock 拒绝。
shell_task aa 'setsid nohup python3 -m http.server 14173 --bind 127.0.0.1 </dev/null >/tmp/srv.log 2>&1 &' >/dev/null
sleep 0.5
if shell_task aa 'python3 -c "import socket; s=socket.create_connection((\"127.0.0.1\", 14173), 2)"' >/dev/null 2>&1; then
    echo 'Landlock 未阻止非白名单端口 14173 的 TCP 连接' >&2
    exit 1
fi
test "$(shell_task aa 'python3 -c "import socket; s=socket.create_connection((\"127.0.0.1\", 14173), 2); s.close(); print(\"ok\")"' '53,80,443,14173')" = ok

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

set -- $(workers)
test "$#" -eq 2
docker inspect "$@" >"$tmp/workers"
jq -e --arg app "$app" --arg proj "$APP_PROJECT" --arg dir_aa "$dir_aa" --arg dir_bb "$dir_bb" '
    all(.[]; .Config.Labels as $l | (.Name | split("-") | last) as $suffix |
    $l["com.docker.compose.project"] == $app and $l["com.docker.compose.service"] == "workspace" and
    $l["io.skynet.project-name"] == "测试呀" and
    (.Name | startswith("/" + $proj + "-ws-")) and
    ($suffix | test("^[a-f0-9]{8,}$")) and
    ($l["io.skynet.workspace"] | startswith($suffix)) and
    .HostConfig.ReadonlyRootfs and .HostConfig.CapDrop == ["ALL"] and
    [.Mounts[].Destination] == ["/workspace"] and
    all(.Config.Env[]; test("^(APP_DATABASE_CONFIG|APP_REGISTRATION_KEY)=") | not))
    and ([.[].HostConfig.Mounts[0].VolumeOptions.Subpath] | sort) == ([$dir_aa, $dir_bb] | sort)' "$tmp/workers" >/dev/null

docker stop "$1" >/dev/null
test "$(shell_task aa 'cat marker')" = aa
test "$(shell_task bb 'cat marker')" = bb

key=$(jq -r --arg dir "$dir_aa" '.[] | select(.HostConfig.Mounts[0].VolumeOptions.Subpath == $dir) | .Config.Labels["io.skynet.workspace"]' "$tmp/workers")
original=$(workers --filter "label=io.skynet.workspace=$key")
display_aa="$APP_PROJECT "'${API}/测试呀'
test "$(shell_task aa 'cat marker')" = aa
test "$(workers --filter "label=io.skynet.workspace=$key")" = "$original"

jq -cn --arg dir "$dir_aa" --arg pid "project/$key_aa" '{release:true,directory:$dir,project_id:$pid}' | client
test "$(workers | wc -w)" -eq 1
test "$(shell_task bb 'cat marker')" = bb

# 容器名冲突时自动拉长后缀，不破坏其他容器。
prefix="${APP_PROJECT}-ws-"
blocker=$(docker create --label "io.skynet.test-project=$APP_PROJECT" --name "$prefix$(printf %.8s "$key")" "$APP_PROJECT-agent-workspace:local")
test "$(shell_task aa 'cat marker')" = aa
docker inspect "$prefix$(printf %.12s "$key")" | jq -e --arg key "$key" --arg name "$display_aa" \
    '.[0].Config.Labels | .["io.skynet.project-name"] == $name and .["io.skynet.workspace"] == $key' >/dev/null

# 空闲 60 秒后自动回收工作区容器。
end=$(( $(date +%s) + 75 ))
while [ -n "$(workers -a)" ]; do
    test "$(date +%s)" -lt "$end" || exit 1
    sleep 1
done
test "$(shell_task aa 'cat marker')" = aa
compose stop
test -z "$(workers -a)"
echo '干净工作区镜像、并发隔离、Landlock TCP 白名单、setsid 后台服务、取消、命名及回收均已通过'
