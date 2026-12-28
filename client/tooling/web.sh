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
        -e SKYNET_TEST_TIMEOUT_SCALE \
        "$@" \
        --mount "type=bind,src=$artifacts,dst=/artifacts" \
        "$test_image" node "tooling/$script"
}

running_addresses() {
    WEB_CLIENT_PORT_ACTUAL=$(kctl -n "$core_ns" exec deploy/local-entry -- sh -c 'printf "%s" "${LOCAL_WEB_LISTEN##*:}"')
    GATEWAY_PORT_ACTUAL=$(kctl -n "$core_ns" exec deploy/local-entry -- sh -c 'printf "%s" "${LOCAL_GATEWAY_LISTEN##*:}"')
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
    online=$(kctl -n "$core_ns" exec deploy/web-client -- sh -c 'wget -qO- "http://127.0.0.1:${WEB_CLIENT_PORT}/host-version.json"') || return
    expected=$(cat client/dist/web/host-version.json) || return
    if [ "$online" != "$expected" ]; then
        echo '在线 Web 版本与本次构建不一致' >&2
        return 1
    fi
    printf '%s\n' "$online"
}

print_addresses() {
    printf 'Web 客户端：http://localhost:%s/\n' "${WEB_CLIENT_PORT_ACTUAL:-18788}"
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
        ctr_2="${test_project}-web-client-2"
        ctr_xff="${test_project}-web-ext-xff"
        ctr_cf="${test_project}-web-ext-cf"
        cleanup() {
            result=$?
            trap - EXIT
            docker rm -fv "$ctr" "$ctr_2" "$ctr_xff" "$ctr_cf" >/dev/null 2>&1 || true
            exit "$result"
        }
        trap cleanup EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        sh deploy/docker-build.sh --load -f client/Dockerfile --target web -t "$web_image" . >/dev/null

        # 校验 web-client 外网参数启动期 fail-closed：非法 PUBLIC_ORIGIN / REAL_IP_HEADER / 非 /32 LOCAL_ENTRY_CIDR 均须非零退出。
        assert_web_config_rejected() {
            label=$1
            shift
            if docker run --rm --label "io.skynet.test-project=$test_project" \
                -e "WEB_LISTEN_HOST=127.0.0.1" \
                -e "WEB_CLIENT_PORT=18788" \
                -e "GATEWAY_UPSTREAM=127.0.0.1:18787" \
                -e "DNS_RESOLVER=127.0.0.11" \
                -e 'NGINX_ENVSUBST_FILTER=^(WEB_LISTEN_HOST|WEB_CLIENT_PORT|GATEWAY_UPSTREAM|DNS_RESOLVER)$' \
                "$@" \
                "$web_image" nginx -t >/dev/null 2>&1; then
                echo "预期 web-client 拒绝非法配置（${label}），但实际启动成功" >&2
                exit 1
            fi
        }
        assert_web_config_rejected "http scheme" -e "PUBLIC_ORIGIN=http://skynet.example.com"
        assert_web_config_rejected "path in origin" -e "PUBLIC_ORIGIN=https://skynet.example.com/sub"
        assert_web_config_rejected "wildcard host" -e "PUBLIC_ORIGIN=https://*.example.com"
        assert_web_config_rejected "loopback origin" -e "PUBLIC_ORIGIN=https://localhost:8443"
        assert_web_config_rejected "unsupported REAL_IP_HEADER" -e "PUBLIC_ORIGIN=https://skynet.example.com" -e "REAL_IP_HEADER=X-Real-IP"
        assert_web_config_rejected "wide LOCAL_ENTRY_CIDR" -e "LOCAL_ENTRY_CIDR=10.42.0.0/16"
        # 校验最长 253 字符合法外网域名（含端口后缀）能通过 Nginx map_hash_bucket_size 配置检查。
        if ! docker run --rm --label "io.skynet.test-project=$test_project" \
            -e "WEB_LISTEN_HOST=127.0.0.1" \
            -e "WEB_CLIENT_PORT=18788" \
            -e "GATEWAY_UPSTREAM=127.0.0.1:18787" \
            -e "DNS_RESOLVER=127.0.0.11" \
            -e "PUBLIC_ORIGIN=https://a1234567890123456789012345678901234567890123456789012345678901.b1234567890123456789012345678901234567890123456789012345678901.c1234567890123456789012345678901234567890123456789012345678901.d123456789012345678901234567890123456789012345678901234567.com:65535" \
            -e 'NGINX_ENVSUBST_FILTER=^(WEB_LISTEN_HOST|WEB_CLIENT_PORT|GATEWAY_UPSTREAM|DNS_RESOLVER)$' \
            "$web_image" nginx -t >/dev/null 2>&1; then
            echo "预期 web-client 允许 253 字符合法外网域名通过 nginx -t，但实际失败" >&2
            exit 1
        fi

        ports=$(docker run --rm --label "io.skynet.test-project=$test_project" --network host "$test_image" node -e '
          const {createServer}=require("node:net");
          const servers=Array.from({length:6},()=>createServer());
          Promise.all(servers.map(s=>new Promise(resolve=>s.listen(0,"127.0.0.1",()=>resolve(s.address().port)))))
            .then(ports=>{console.log(ports.join(" "));servers.forEach(s=>s.close());});
        ')
        set -- $ports
        web_port=$1; gw_port=$2; web_port_2=$3; gw_port_2=$4; ext_xff_port=$5; ext_cf_port=$6
        docker run -d --name "$ctr" --label "io.skynet.test-project=$test_project" --network host \
            -e "WEB_LISTEN_HOST=127.0.0.1" \
            -e "WEB_CLIENT_PORT=$web_port" \
            -e "GATEWAY_UPSTREAM=127.0.0.1:$gw_port" \
            -e "DNS_RESOLVER=127.0.0.11" \
            -e 'NGINX_ENVSUBST_FILTER=^(WEB_LISTEN_HOST|WEB_CLIENT_PORT|GATEWAY_UPSTREAM|DNS_RESOLVER)$' \
            "$web_image" >/dev/null
        docker run -d --name "$ctr_2" --label "io.skynet.test-project=$test_project" --network host \
            -e "WEB_LISTEN_HOST=127.0.0.1" \
            -e "WEB_CLIENT_PORT=$web_port_2" \
            -e "GATEWAY_UPSTREAM=127.0.0.1:$gw_port_2" \
            -e "DNS_RESOLVER=127.0.0.11" \
            -e 'NGINX_ENVSUBST_FILTER=^(WEB_LISTEN_HOST|WEB_CLIENT_PORT|GATEWAY_UPSTREAM|DNS_RESOLVER)$' \
            "$web_image" >/dev/null
        for c_pair in "${ctr}:${web_port}" "${ctr_2}:${web_port_2}"; do
            c_name=${c_pair%:*}
            c_port=${c_pair#*:}
            for _ in $(seq 1 40); do
                if docker exec "$c_name" nc -z 127.0.0.1 "$c_port" 2>/dev/null; then break; fi
                sleep 0.1
            done
        done
        export SKYNET_WEB_ADDRESS="http://127.0.0.1:$web_port"
        export SKYNET_WEB_GATEWAY_PORT="$gw_port"
        run_browser web-browser-test.mjs --label "io.skynet.test-project=$test_project" \
            -e "SKYNET_WEB_ADDRESS_2=http://127.0.0.1:$web_port_2" \
            -e "SKYNET_WEB_GATEWAY_PORT_2=$gw_port_2"

        # 启动两套外网模式容器（仅监听回环 127.0.0.1，分别测试 XFF + 非标端口 :8443 与 CF-Connecting-IP + 大小写/:443 规范化）。
        docker run -d --name "$ctr_xff" --label "io.skynet.test-project=$test_project" --network host \
            -e "WEB_LISTEN_HOST=127.0.0.1" \
            -e "WEB_CLIENT_PORT=$ext_xff_port" \
            -e "GATEWAY_UPSTREAM=127.0.0.1:$gw_port" \
            -e "DNS_RESOLVER=127.0.0.11" \
            -e "LOCAL_ENTRY_CIDR=127.0.0.1/32" \
            -e "PUBLIC_ORIGIN=https://skynet.example.com:8443" \
            -e "REAL_IP_HEADER=X-Forwarded-For" \
            -e 'NGINX_ENVSUBST_FILTER=^(WEB_LISTEN_HOST|WEB_CLIENT_PORT|GATEWAY_UPSTREAM|DNS_RESOLVER)$' \
            "$web_image" >/dev/null
        docker run -d --name "$ctr_cf" --label "io.skynet.test-project=$test_project" --network host \
            -e "WEB_LISTEN_HOST=127.0.0.1" \
            -e "WEB_CLIENT_PORT=$ext_cf_port" \
            -e "GATEWAY_UPSTREAM=127.0.0.1:$gw_port" \
            -e "DNS_RESOLVER=127.0.0.11" \
            -e "LOCAL_ENTRY_CIDR=127.0.0.1/32" \
            -e "PUBLIC_ORIGIN=https://Example.com:443" \
            -e "REAL_IP_HEADER=CF-Connecting-IP" \
            -e 'NGINX_ENVSUBST_FILTER=^(WEB_LISTEN_HOST|WEB_CLIENT_PORT|GATEWAY_UPSTREAM|DNS_RESOLVER)$' \
            "$web_image" >/dev/null
        for c_pair in "${ctr_xff}:${ext_xff_port}" "${ctr_cf}:${ext_cf_port}"; do
            c_name=${c_pair%:*}
            c_port=${c_pair#*:}
            for _ in $(seq 1 40); do
                if docker exec "$c_name" nc -z 127.0.0.1 "$c_port" 2>/dev/null; then break; fi
                sleep 0.1
            done
        done
        run_browser web-external-access-test.mjs --label "io.skynet.test-project=$test_project" \
            -e "SKYNET_EXT_XFF_PORT=$ext_xff_port" \
            -e "SKYNET_EXT_CF_PORT=$ext_cf_port"

        run_browser setup-wizard-browser-test.mjs --label "io.skynet.test-project=$test_project" \
            --mount "type=bind,src=$PWD/deploy/setup-ui,dst=/opt/skynet/deploy/setup-ui,readonly"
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
        recovery_project="${APP_PROJECT:?需要隔离的恢复测试项目}"
        case "$recovery_project" in skynet-test-live-*) ;; *) echo '恢复测试只允许独立测试项目' >&2; exit 2 ;; esac
        label="io.skynet.test-project=$recovery_project"
        running_addresses </dev/null
        test_image_build </dev/null
        run_browser web-first-run-test.mjs -i --label "$label" -e SKYNET_WEB_BOOTSTRAP_KEY \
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
