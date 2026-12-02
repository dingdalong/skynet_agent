#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."

test_image=skynet-agent-web-test:local
env_file=${SKYNET_ENV_FILE:-server/.env}
artifacts="$PWD/client/test-artifacts/web"
compose() { docker compose --env-file "$env_file" "$@"; }
test_image_build() {
    docker buildx build --load -f client/Dockerfile --target web-test -t "$test_image" .
}
run_browser() {
    script=$1
    shift
    mkdir -p "$artifacts"
    docker run --rm --init --network host --ipc host --user "$(id -u):$(id -g)" \
        -e HOME=/tmp -e SKYNET_TEST_USERNAME -e SKYNET_TEST_PASSWORD \
        -e SKYNET_WEB_ADDRESS -e SKYNET_WEB_GATEWAY_PORT \
        "$@" \
        --mount "type=bind,src=$artifacts,dst=/artifacts" \
        "$test_image" node "tooling/$script"
}
running_addresses() {
    WEB_CLIENT_PORT_ACTUAL=$(compose exec -T web-client printenv WEB_CLIENT_PORT)
    GATEWAY_PORT_ACTUAL=$(compose exec -T web-client printenv GATEWAY_PORT)
    export SKYNET_WEB_ADDRESS="http://127.0.0.1:$WEB_CLIENT_PORT_ACTUAL"
    export SKYNET_WEB_GATEWAY_PORT="$GATEWAY_PORT_ACTUAL"
}
build_web() { sh client/tooling/export-assets.sh web; }
update_web() {
    compose up --build -d --wait web-client
    running_addresses
}
verify_web_version() {
    online=$(compose exec -T web-client wget -qO- "$SKYNET_WEB_ADDRESS/host-version.json") || return
    expected=$(cat client/dist/web/host-version.json) || return
    if [ "$online" != "$expected" ]; then
        echo '在线 Web 版本与本次构建不一致' >&2
        return 1
    fi
    printf '%s\n' "$online"
}
print_addresses() {
    printf 'Web 客户端：%s\n' "$SKYNET_WEB_ADDRESS"
    printf 'Gateway：ws://127.0.0.1:%s/agent%s\n' "$SKYNET_WEB_GATEWAY_PORT" "${1:-}"
}
case "${1:-}" in
    install) test_image_build ;;
    build) build_web ;;
    dev)
        update_web
        print_addresses '（Agent 必须已批准并运行）'
        ;;
    test)
        test_image_build
        test_project="skynet-test-web-$(date +%s)-$$"
        env_file=$(mktemp)
        test_compose() { docker compose --env-file "$env_file" -p "$test_project" "$@"; }
        cleanup() {
            result=$?
            trap - EXIT
            test_compose down --volumes --rmi local || result=1
            rm -f "$env_file"
            exit "$result"
        }
        trap cleanup EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        # Keep allocation and the browser on the host loopback network used by nginx.
        ports=$(docker run --rm --label "io.skynet.test-project=$test_project" --network host "$test_image" node -e '
          const {createServer}=require("node:net");
          const servers=[createServer(),createServer()];
          Promise.all(servers.map(s=>new Promise(resolve=>s.listen(0,"127.0.0.1",()=>resolve(s.address().port)))))
            .then(ports=>{console.log(ports.join(" "));servers.forEach(s=>s.close());});
        ')
        set -- $ports
        unset WEB_CLIENT_PORT GATEWAY_PORT
        printf 'WEB_CLIENT_PORT=%s\nGATEWAY_PORT=%s\n' "$1" "$2" > "$env_file"
        test_compose up --build -d --wait web-client
        export SKYNET_WEB_ADDRESS="http://127.0.0.1:$(test_compose exec -T web-client printenv WEB_CLIENT_PORT)"
        export SKYNET_WEB_GATEWAY_PORT="$(test_compose exec -T web-client printenv GATEWAY_PORT)"
        run_browser web-browser-test.mjs --label "io.skynet.test-project=$test_project"
        ;;
    test-live)
        make -C server dev-image
        accounts=$(sh server/tests/integration/test_accounts.sh "$env_file") || exit
        eval "$accounts"
        : "${SKYNET_TEST_USERNAME:?请设置 Web 验收账号 SKYNET_TEST_USERNAME}"
        : "${SKYNET_TEST_PASSWORD:?请设置 Web 验收密码 SKYNET_TEST_PASSWORD}"
        build_web
        update_web
        online=$(verify_web_version) || exit
        gateway=$(compose exec -T gateway printenv GATEWAY_PORT)
        test "$gateway" = "$SKYNET_WEB_GATEWAY_PORT" || { echo 'Web 与 Gateway 端口配置不一致' >&2; exit 1; }
        test_image_build
        run_browser web-live-test.mjs
        printf '已验证 Web 版本：%s\n' "$online"
        print_addresses
        ;;
    test-first)
        : "${SKYNET_WEB_BOOTSTRAP_KEY:?需要独立项目的首次注册 key}"
        : "${SKYNET_WEB_REQUEST_ID:?需要独立项目的 Agent 待审申请编号}"
        recovery_project="${COMPOSE_PROJECT_NAME:?需要隔离的恢复测试项目}"
        case "$recovery_project" in skynet-test-live-*) ;; *) echo '恢复测试只允许独立测试项目' >&2; exit 2 ;; esac
        label="io.skynet.test-project=$recovery_project"
        running_addresses
        test_image_build
        run_browser web-first-run-test.mjs --label "$label" -e SKYNET_WEB_BOOTSTRAP_KEY -e SKYNET_WEB_REQUEST_ID \
            -e SKYNET_TEST_ADMIN_USERNAME -e SKYNET_TEST_ADMIN_PASSWORD
        export SKYNET_WEB_RECOVERY_PROJECT="$recovery_project"
        run_browser web-live-test.mjs --label "$label" -e SKYNET_WEB_RECOVERY_PROJECT
        socket=/var/run/docker.sock
        socket_gid=$(docker run --rm --label "$label" --network none --mount "type=bind,src=$socket,dst=$socket,readonly" \
            "$test_image" stat -c %g "$socket")
        run_browser web-recovery-test.mjs --label "$label" -e SKYNET_WEB_RECOVERY_PROJECT \
            --group-add "$socket_gid" --mount "type=bind,src=$socket,dst=$socket"
        ;;
    *) echo '用法：web.sh install|build|dev|test|test-live|test-first' >&2; exit 2 ;;
esac
