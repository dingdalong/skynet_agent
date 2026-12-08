#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."

test_image=skynet-agent-web-test:local
web_image=skynet-platform-web-client:local
artifacts="$PWD/client/test-artifacts/web"
project=$(sh server/deploy/project-name.sh)
core_ns="${CORE_NAMESPACE:-${project}-core}"

kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
}

test_image_build() {
    sh deploy/docker-build.sh --load -f client/Dockerfile --target web-test -t "$test_image" .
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
    WEB_CLIENT_PORT_ACTUAL=$(kctl -n "$core_ns" exec deploy/web-client -- printenv WEB_CLIENT_PORT)
    GATEWAY_PORT_ACTUAL=$(kctl -n "$core_ns" exec deploy/web-client -- sh -c 'printf "%s" "${GATEWAY_STREAM_LISTEN##*:}"')
    export SKYNET_WEB_ADDRESS="http://127.0.0.1:$WEB_CLIENT_PORT_ACTUAL"
    export SKYNET_WEB_GATEWAY_PORT="$GATEWAY_PORT_ACTUAL"
}

build_web() { sh client/tooling/export-assets.sh web; }

update_web() {
    push_reg="${LOCAL_REGISTRY_PUSH:-127.0.0.1:15000}"
    sh deploy/docker-build.sh --load -f client/Dockerfile --target web -t "${push_reg}/${web_image}" .
    docker push "${push_reg}/${web_image}" >/dev/null
    kctl -n "$core_ns" rollout restart deploy/web-client >/dev/null
    kctl -n "$core_ns" rollout status deploy/web-client --timeout=90s >/dev/null
    running_addresses
}

verify_web_version() {
    online=$(kctl -n "$core_ns" exec deploy/web-client -- wget -qO- "$SKYNET_WEB_ADDRESS/host-version.json") || return
    expected=$(cat client/dist/web/host-version.json) || return
    if [ "$online" != "$expected" ]; then
        echo '在线 Web 版本与本次构建不一致' >&2
        return 1
    fi
    printf '%s\n' "$online"
}

print_addresses() {
    printf 'Web 客户端：%s\n' "$SKYNET_WEB_ADDRESS"
    printf 'Gateway：http://127.0.0.1:%s%s\n' "$SKYNET_WEB_GATEWAY_PORT" "${1:-}"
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
        ctr="${test_project}-web-client"
        cleanup() {
            result=$?
            trap - EXIT
            docker rm -fv "$ctr" >/dev/null 2>&1 || true
            exit "$result"
        }
        trap cleanup EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        sh deploy/docker-build.sh --load -f client/Dockerfile --target web -t "$web_image" . >/dev/null
        ports=$(docker run --rm --label "io.skynet.test-project=$test_project" --network host "$test_image" node -e '
          const {createServer}=require("node:net");
          const servers=[createServer(),createServer(),createServer()];
          Promise.all(servers.map(s=>new Promise(resolve=>s.listen(0,"127.0.0.1",()=>resolve(s.address().port)))))
            .then(ports=>{console.log(ports.join(" "));servers.forEach(s=>s.close());});
        ')
        set -- $ports
        web_port=$1; gw_port=$2; stream_port=$3
        docker run -d --name "$ctr" --label "io.skynet.test-project=$test_project" --network host \
            -e "WEB_LISTEN_HOST=127.0.0.1" \
            -e "WEB_CLIENT_PORT=$web_port" \
            -e "GATEWAY_STREAM_LISTEN=127.0.0.1:$stream_port" \
            -e "GATEWAY_UPSTREAM=127.0.0.1:$gw_port" \
            -e "DNS_RESOLVER=127.0.0.11" \
            -e 'NGINX_ENVSUBST_FILTER=^(WEB_LISTEN_HOST|WEB_CLIENT_PORT|GATEWAY_UPSTREAM|DNS_RESOLVER|GATEWAY_STREAM_LISTEN)$' \
            "$web_image" >/dev/null
        for _ in $(seq 1 40); do
            if docker exec "$ctr" nc -z 127.0.0.1 "$web_port" 2>/dev/null; then break; fi
            sleep 0.1
        done
        export SKYNET_WEB_ADDRESS="http://127.0.0.1:$web_port"
        export SKYNET_WEB_GATEWAY_PORT="$gw_port"
        run_browser web-browser-test.mjs --label "io.skynet.test-project=$test_project"
        ;;
    test-live)
        make -C server dev-image
        . server/tests/integration/test_accounts.sh
        build_web
        update_web
        online=$(verify_web_version) || exit
        test_image_build
        run_browser web-live-test.mjs
        printf '已验证 Web 版本：%s\n' "$online"
        print_addresses
        ;;
    test-first)
        : "${SKYNET_WEB_BOOTSTRAP_KEY:?需要独立项目的首次注册 key}"
        : "${SKYNET_WEB_REQUEST_ID:?需要独立项目的 Agent 待审申请编号}"
        recovery_project="${APP_PROJECT:?需要隔离的恢复测试项目}"
        case "$recovery_project" in skynet-test-live-*) ;; *) echo '恢复测试只允许独立测试项目' >&2; exit 2 ;; esac
        label="io.skynet.test-project=$recovery_project"
        running_addresses </dev/null
        test_image_build </dev/null
        run_browser web-first-run-test.mjs -i --label "$label" -e SKYNET_WEB_BOOTSTRAP_KEY -e SKYNET_WEB_REQUEST_ID \
            -e SKYNET_TEST_ADMIN_USERNAME -e SKYNET_TEST_ADMIN_PASSWORD
        export SKYNET_WEB_RECOVERY_PROJECT="$recovery_project"
        run_browser web-live-test.mjs --label "$label" -e SKYNET_WEB_RECOVERY_PROJECT
        kubeconfig_file="${KUBECONFIG:-$HOME/.kube/config}"
        run_browser web-recovery-test.mjs --label "$label" \
            -e SKYNET_WEB_RECOVERY_PROJECT -e KUBE_CONTEXT -e KUBECONFIG=/tmp/kubeconfig \
            --mount "type=bind,src=$kubeconfig_file,dst=/tmp/kubeconfig,readonly"
        ;;
    *) echo '用法：web.sh install|build|dev|test|test-live|test-first' >&2; exit 2 ;;
esac
