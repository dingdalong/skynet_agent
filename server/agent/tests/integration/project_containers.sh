#!/bin/sh
# 验证真实 Compose 项目、账号子目录挂载、交互输入、回收及改名。
set -eu
cd "$(dirname "$0")/../../../.."
APP_PROJECT="skynet-test-work-$(openssl rand -hex 5)"
APP_IMAGE=${1:?需要 Agent 测试镜像}
export APP_PROJECT APP_IMAGE
app="$APP_PROJECT-app-agent"
volume="${APP_PROJECT}_agent-work"
tmp=$(mktemp -d)
blocker=
compose() { docker compose -p "$app" -f server/agent/deploy/compose.yaml "$@"; }
workers() { docker ps -q --filter "label=io.skynet.project-executor=$APP_PROJECT" "$@"; }
cleanup() {
    result=$?
    trap - EXIT
    if [ "$result" -ne 0 ]; then compose logs --tail=18 project-executor >&2 || true; fi
    if [ -n "$blocker" ]; then docker rm "$blocker" >/dev/null; fi
    compose down --volumes
    docker volume rm "$volume" >/dev/null
    docker image rm "$APP_PROJECT-project-executor:local" >/dev/null || true
    rm -rf "$tmp"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
client() { docker exec -i "$app" ../server_template/bin/lua deploy/project/client.lua /dev/stdin; }
display_aa=测试呀
task() {
    owner=$1
    display=测试呀
    if [ "$owner" = aa ]; then display=$display_aa; fi
    jq -cn --arg dir "$owner/projects/测试呀" --arg name "$display" --argjson task "$2" \
        '{directory:$dir,project_id:"cloud/测试呀",project_name:$name,task:$task}' | client
}
shell_task() {
    job=$(jq -cn --arg script "$2" --arg mode "${3:-use_default}" \
        '{kind:"shell",argv:["/bin/bash","--noprofile","--norc","-c",$script],mode:$mode,cwd:"/workspace",ports:"53,80,443",timeout:10000}')
    task "$1" "$job"
}

printf '跨应用验收运行器 %s 测试项目 %s 子项目 %s\n' "${SKYNET_E2E_RUNNER:--}" "${COMPOSE_PROJECT_NAME:--}" "$APP_PROJECT" >&2
docker volume create "$volume" >/dev/null
make -C server/agent APP_PROJECT="$APP_PROJECT" build-project-executor >/dev/null
jq -n --arg fixture "$PWD/server/agent/tests/integration/" \
    '{services:{agent:{entrypoint:["sleep","infinity"],volumes:[("tool_process.config","tool_process_probe.lua") as $f | $fixture+$f+":/opt/skynet/server/agent/tests/integration/"+$f+":ro"]}}}' \
    >"$tmp/fixture.json"
compose -f "$tmp/fixture.json" up -d --wait --no-build
compose exec -T project-executor timeout 20 ../server_template/bin/lua - <server/agent/tests/integration/docker_command_probe.lua
docker exec "$app" mkdir -p /work/aa/projects/测试呀 /work/bb/projects/测试呀
shell_task aa 'pwd && echo aa > marker' >"$tmp/a" & a=$!
shell_task bb 'pwd && echo bb > marker' >"$tmp/b" & b=$!
shell_task aa 'pwd && echo shared > peer-file' >"$tmp/peer" & peer=$!
wait "$a"; wait "$b"; wait "$peer"
for f in a b peer; do test "$(cat "$tmp/$f")" = /workspace; done
test "$(shell_task aa 'cat peer-file')" = shared
docker exec -e SKYNET_TEST_PROJECT_CONTAINER=1 "$app" ../server_template/3rd/skynet/skynet tests/integration/tool_process.config
test "$(shell_task aa 'test ! -e late && cat marker')" = aa
for mode in use_default require_escalated; do
    for account in aa bb; do
        test "$(shell_task "$account" 'cat marker && test ! -e /work/aa && test ! -e /work/bb && test ! -e /var/run/docker.sock' "$mode")" = "$account"
    done
done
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
jq -e --arg app "$app" 'all(.[]; .Config.Labels as $l | (.Name | split("-") | last) as $suffix |
    $l["com.docker.compose.project"] == $app and $l["com.docker.compose.service"] == "workspace" and
    $l["com.docker.compose.oneoff"] == "True" and $l["io.skynet.project-name"] == "测试呀" and
    (.Name | test("^/ce-shi-ya-[a-f0-9]{4,}$")) and
    ($l["io.skynet.workspace"] | startswith($suffix)) and
    .HostConfig.ReadonlyRootfs and .HostConfig.CapDrop == ["ALL"] and
    [.Mounts[].Destination] == ["/workspace"] and
    all(.Config.Env[]; test("^(APP_DATABASE_CONFIG|APP_REGISTRATION_KEY)=") | not))
    and ([.[].HostConfig.Mounts[0].VolumeOptions.Subpath] | sort) == ["aa/projects/测试呀","bb/projects/测试呀"]' "$tmp/workers" >/dev/null
test "$(compose --profile workspace ps -aq workspace | cut -c1-12 | sort)" = "$(workers | sort)"
docker stop "$1" >/dev/null
test "$(shell_task aa 'cat marker')" = aa
test "$(shell_task bb 'cat marker')" = bb
key=$(jq -r '.[] | select(.HostConfig.Mounts[0].VolumeOptions.Subpath == "aa/projects/测试呀") | .Config.Labels["io.skynet.workspace"]' "$tmp/workers")
original=$(workers --filter "label=io.skynet.workspace=$key")
display_aa="$APP_PROJECT "'${API}/测试呀'
test "$(shell_task aa 'cat marker')" = aa
test "$(workers --filter "label=io.skynet.workspace=$key")" = "$original"
echo '{"release":true,"directory":"aa/projects/测试呀","project_id":"cloud/测试呀"}' | client
test "$(workers | wc -w)" -eq 1
test "$(shell_task bb 'cat marker')" = bb
prefix="$APP_PROJECT-api-ce-shi-ya-"
blocker=$(docker create --label "io.skynet.test-project=$APP_PROJECT" --name "$prefix$(printf %.4s "$key")" "$APP_IMAGE")
test "$(shell_task aa 'cat marker')" = aa
docker inspect "$prefix$(printf %.8s "$key")" | jq -e --arg key "$key" --arg name "$display_aa" \
    '.[0].Config.Labels | .["io.skynet.project-name"] == $name and .["io.skynet.workspace"] == $key' >/dev/null
end=$(( $(date +%s) + 75 ))
while [ -n "$(compose --profile workspace ps -aq workspace)" ]; do
    test "$(date +%s)" -lt "$end" || exit 1
    sleep 1
done
test "$(shell_task aa 'cat marker')" = aa
compose stop
test -z "$(workers -a)"
echo '真实项目容器的并发、隔离、交互、取消、命名及回收均已通过'
