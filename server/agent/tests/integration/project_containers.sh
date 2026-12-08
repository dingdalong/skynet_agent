#!/bin/sh
# 经平台 Sandbox Manager 验证干净工作区镜像、账号子目录挂载、鉴权/subpath/并发限额、Landlock TCP 白名单、取消、命名及空闲回收。
set -eu
cd "$(dirname "$0")/../../../.."
APP_PROJECT="skynet-test-work-$(openssl rand -hex 5)"
APP_IMAGE=${1:?需要 Agent 测试镜像}
WS_IMAGE="$APP_PROJECT-agent-workspace:local"
SM_IMAGE="skynet-sandbox-manager:local"
TEMPLATE_IMAGE="skynet-server-template-runtime:local"
app="$APP_PROJECT-app-agent"
center_name="$APP_PROJECT-fake-center"
sm_name="$APP_PROJECT-sandbox-manager"
volume="${APP_PROJECT}_vol_agent"
fixture_vol="${APP_PROJECT}_fixture"
tmp=$(mktemp -d)
blocker=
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

workers() {
    docker ps -q --filter "label=io.skynet.sandbox-manager=$APP_PROJECT" --filter "label=io.skynet.sandbox-container=runner" "$@"
}

cleanup() {
    result=$?
    trap - EXIT
    if [ "$result" -ne 0 ]; then
        docker logs --tail=30 "$sm_name" >&2 || true
        docker logs --tail=20 "$center_name" >&2 || true
    fi
    if [ -n "$blocker" ]; then docker rm -f "$blocker" >/dev/null 2>&1 || true; fi
    docker rm -f "$app" "$sm_name" "$center_name" >/dev/null 2>&1 || true
    for cid in $(docker ps -aq --filter "label=io.skynet.sandbox-manager=$APP_PROJECT"); do
        docker rm -fv "$cid" >/dev/null 2>&1 || true
    done
    docker network rm "$APP_PROJECT-sandbox-exec" >/dev/null 2>&1 || true
    docker volume rm "$volume" "$fixture_vol" >/dev/null 2>&1 || true
    docker image rm "$WS_IMAGE" >/dev/null 2>&1 || true
    rm -rf "$tmp"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

write_policies() {
    rev=$1
    ports_json=$2
    idle_sec=${3:-6}
    ws_id=$(docker image inspect -f '{{.Id}}' "$WS_IMAGE")
    jq -n \
        --arg epoch "test-epoch" \
        --argjson rev "$rev" \
        --arg tok "$token" \
        --arg vol "$volume" \
        --arg ws_img "$WS_IMAGE" \
        --arg ws_id "$ws_id" \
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
                                        image_id: $ws_id,
                                        user: "65532:65532",
                                        workdir: "/workspace",
                                        command: ["/usr/bin/sleep", "infinity"],
                                        memory_mib: 2048,
                                        pids_limit: 512,
                                        tmpfs_mib: 512,
                                        mount_app_volume: {
                                            mount_path: "/workspace",
                                            subpath_required: true
                                        }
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
        }' | docker run --rm -i -v "$fixture_vol:/fixture-data" --entrypoint sh "$TEMPLATE_IMAGE" \
        -c 'cat > /fixture-data/policies.json.tmp && mv /fixture-data/policies.json.tmp /fixture-data/policies.json'
}

client_lua='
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
    hs_json=$1
    docker exec -i -e "SM_PORT=$SM_PORT" -e "SM_HS=$hs_json" "$app" ../server_template/bin/lua -e "$client_lua"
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
        '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,subpath:$sp,display_name:$dn,channel:"exec"}')
    printf '%s' "$2" | sm_call "$hs"
}

shell_task() {
    job=$(jq -cn --arg script "$2" \
        '{kind:"shell",argv:["/bin/bash","--noprofile","--norc","-c",$script],cwd:"/workspace",timeout:10000}')
    task "$1" "$job"
}

printf '跨应用验收运行器 %s 测试项目 %s 子项目 %s\n' "${SKYNET_E2E_RUNNER:--}" "${COMPOSE_PROJECT_NAME:--}" "$APP_PROJECT" >&2
docker volume create --label "io.skynet.project=$APP_PROJECT" --label "io.skynet.app=agent" "$volume" >/dev/null
docker volume create --label "io.skynet.test-project=$APP_PROJECT" "$fixture_vol" >/dev/null
make -C server/sandbox_manager build >/dev/null
make -C server/agent AGENT_WORKSPACE_IMAGE="$WS_IMAGE" build-agent-workspace >/dev/null
printf '%s' "$cluster_key" | docker run --rm -i -v "$fixture_vol:/fixture-data" --entrypoint sh "$TEMPLATE_IMAGE" \
    -c 'cat > /fixture-data/gateway.key'
write_policies 1 '[53,80,443]' 6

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
    -e "SANDBOX_MANAGER_REAP_INTERVAL_TICKS=100" \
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
    -v "$PWD/server/agent/tests/integration/tool_process.config:/opt/skynet/server/agent/tests/integration/tool_process.config:ro" \
    -v "$PWD/server/agent/tests/integration/tool_process_probe.lua:/opt/skynet/server/agent/tests/integration/tool_process_probe.lua:ro" \
    "$APP_IMAGE" infinity >/dev/null

docker exec "$app" mkdir -p "/work/$dir_aa" "/work/$dir_bb" "/work/$dir_cc"

# 1. 并发工作区隔离与同租约复用
shell_task aa 'pwd && echo aa > marker' >"$tmp/a" & a=$!
shell_task bb 'pwd && echo bb > marker' >"$tmp/b" & b=$!
shell_task aa 'pwd && echo shared > peer-file' >"$tmp/peer" & peer=$!
wait "$a"; wait "$b"; wait "$peer"
for f in a b peer; do test "$(cat "$tmp/$f")" = /workspace; done
test "$(shell_task aa 'cat peer-file')" = shared

# 2. 校验伪造令牌、非法 subpath 与超出 maxConcurrent=2 均被拒绝并返回 error 帧
bad_tok_hs=$(jq -cn --arg lk "$dir_aa:project/$key_aa" --arg sp "$dir_aa" \
    '{op:"exec",app_id:"agent",token:"forged",template:"workspace",lease_key:$lk,subpath:$sp,channel:"exec"}')
if printf '{"kind":"cwd","cwd":"."}' | sm_call "$bad_tok_hs" >/dev/null 2>"$tmp/err_tok"; then
    echo '伪造令牌未被拒绝' >&2; exit 1
fi
grep -q 'SANDBOX_ERR:' "$tmp/err_tok"

for bad_sp in "../escape" "/leading" "trailing/" "a//b" "Upper/Case"; do
    bad_sp_hs=$(jq -cn --arg tok "$token" --arg lk "bad:$bad_sp" --arg sp "$bad_sp" \
        '{op:"exec",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk,subpath:$sp,channel:"exec"}')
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
docker exec \
    -e SKYNET_TEST_PROJECT_CONTAINER=1 \
    -e SKYNET_TEST_PROJECT_DIR="$dir_aa" \
    -e SKYNET_TEST_PROJECT_ID="project/$key_aa" \
    -e "SANDBOX_MANAGER_ADDR=127.0.0.1:$SM_PORT" \
    -e "APP_SANDBOX_TOKEN=$token" \
    "$app" ../server_template/3rd/skynet/skynet tests/integration/tool_process.config
test "$(shell_task aa 'test ! -e late && cat marker')" = aa

# 4. 核对干净工作区镜像不含 /opt/skynet、/work/aa、/var/run/docker.sock 且根文件系统只读
for account in aa bb; do
    test "$(shell_task "$account" 'cat marker && test ! -e /opt/skynet && test ! -e /work/aa && test ! -e /work/bb && test ! -e /var/run/docker.sock')" = "$account"
done

# 5. 验证 setsid nohup 本地服务存活、Landlock TCP 白名单仅由 SKYNET_SANDBOX_TCP_PORTS 控制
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

# 6. 校验容器安全加固、标签与只挂载授权 subpath
set -- $(workers)
test "$#" -eq 2
docker inspect "$@" >"$tmp/workers"
jq -e --arg proj "$APP_PROJECT" --arg dir_aa "$dir_aa" --arg dir_bb "$dir_bb" '
    all(.[]; .Config.Labels as $l | (.Name | split("-") | last) as $suffix |
    $l["io.skynet.sandbox-manager"] == $proj and $l["io.skynet.app"] == "agent" and
    $l["io.skynet.sandbox-container"] == "runner" and
    $l["io.skynet.project-name"] == "测试呀" and
    (.Name | startswith("/" + $proj + "-sb-agent-runner-")) and
    ($suffix | test("^[a-f0-9]{8,}$")) and
    ($l["io.skynet.sandbox-lease"] | startswith($suffix)) and
    .Config.User == "65532:65532" and
    .HostConfig.ReadonlyRootfs and .HostConfig.CapDrop == ["ALL"] and
    [.Mounts[].Destination] == ["/workspace"] and
    any(.Config.Env[]; . == "SKYNET_SANDBOX_TCP_PORTS=53,80,443") and
    all(.Config.Env[]; test("^(APP_DATABASE_CONFIG|APP_REGISTRATION_KEY|APP_SANDBOX_TOKEN)=") | not))
    and ([.[].HostConfig.Mounts[0].VolumeOptions.Subpath] | sort) == ([$dir_aa, $dir_bb] | sort)' "$tmp/workers" >/dev/null

# 7. 容器停止后自动整组重建、显式 release、容器名冲突自动拉长后缀
docker stop "$1" >/dev/null
test "$(shell_task aa 'cat marker')" = aa
test "$(shell_task bb 'cat marker')" = bb

lease_aa=$(jq -r --arg dir "$dir_aa" '.[] | select(.HostConfig.Mounts[0].VolumeOptions.Subpath == $dir) | .Config.Labels["io.skynet.sandbox-lease"]' "$tmp/workers")
rel_hs=$(jq -cn --arg tok "$token" --arg lk "$dir_aa:project/$key_aa" \
    '{op:"release",app_id:"agent",token:$tok,template:"workspace",lease_key:$lk}')
printf '' | sm_call "$rel_hs"
test "$(workers | wc -w)" -eq 1
test "$(shell_task bb 'cat marker')" = bb

prefix="${APP_PROJECT}-sb-agent-runner-"
blocker=$(docker create --label "io.skynet.test-project=$APP_PROJECT" --name "$prefix$(printf %.8s "$lease_aa")" "$WS_IMAGE")
display_aa="$APP_PROJECT "'${API}/测试呀'
test "$(shell_task aa 'cat marker')" = aa
docker inspect "$prefix$(printf %.12s "$lease_aa")" | jq -e --arg key "$lease_aa" --arg name "$display_aa" \
    '.[0].Config.Labels | .["io.skynet.project-name"] == $name and .["io.skynet.sandbox-lease"] == $key' >/dev/null

# 8. 策略变更后（放行 14173 端口）Sandbox Manager 自动轮询同步并更新沙盒
write_policies 2 '[53,80,443,14173]' 6
sleep 2
shell_task aa 'setsid nohup python3 -m http.server 14173 --bind 127.0.0.1 </dev/null >/tmp/srv2.log 2>&1 &' >/dev/null
sleep 0.5
test "$(shell_task aa 'python3 -c "import socket; s=socket.create_connection((\"127.0.0.1\", 14173), 2); s.close(); print(\"ok\")"')" = ok

# 9. 空闲超时（6 秒）自动整组回收
end=$(( $(date +%s) + 20 ))
while [ -n "$(workers -a)" ]; do
    test "$(date +%s)" -lt "$end" || { echo '沙盒空闲回收超时' >&2; exit 1; }
    sleep 1
done

# 10. 优雅停服清空全部沙盒与执行网络
test "$(shell_task aa 'cat marker')" = aa
docker exec "$sm_name" sh -c 'touch /tmp/skynet-stop'
docker wait "$sm_name" >/dev/null
test -z "$(workers -a)"
echo 'Sandbox Manager 工作区隔离、鉴权/subpath/并发限额、SKYNET_SANDBOX_TCP_PORTS Landlock、取消、命名与回收均已通过'
