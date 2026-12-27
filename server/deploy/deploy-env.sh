#!/bin/sh
# 共享部署配置解析器（供 server/start.sh、server/control.sh、server/setup-ui.sh 共用）。
# 按纯数据解析部署文件（禁止任意 shell 执行），严格区分来源（env / file / default），
# 复用 server/deploy/project-name.sh 规范化目标项目，并统一校验模式与三端口。

skynet_env_fail() {
    printf '%s\n' "$1" >&2
    return 1
}

skynet_trim() {
    printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

skynet_is_valid_port() {
    case "$1" in
        ''|0*|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ] 2>/dev/null
}

skynet_is_valid_dns_label() {
    _val=$1
    case "$_val" in
        ''|*[!a-z0-9-]*|-*|*-) return 1 ;;
    esac
    [ "${#_val}" -le 63 ]
}

skynet_validate_ipv4_host_cidr() {
    _val=$1
    case "$_val" in
        */*) ;;
        *) return 1 ;;
    esac
    [ "${_val#*/}" = "32" ] || return 1
    _ip=${_val%/*}
    case "$_ip" in
        *[!0-9.]*|""|.*|*.|*..*) return 1 ;;
    esac
    _old_ifs=$IFS
    IFS=.
    set -- $_ip
    IFS=$_old_ifs
    [ "$#" -eq 4 ] || return 1
    for _oct in "$@"; do
        case "$_oct" in
            ""|0[0-9]*) return 1 ;;
        esac
        [ "$_oct" -ge 0 ] && [ "$_oct" -le 255 ] || return 1
    done
    return 0
}

skynet_validate_public_origin() {
    _val=$1
    case "$_val" in
        https://*) ;;
        *) return 1 ;;
    esac
    _auth=${_val#https://}
    case "$_auth" in
        ""|*[[:space:]]*|*/*|*\?*|*\#*|*@*|*\**|*\[*|*\]*|*:*:*) return 1 ;;
    esac
    case "$_auth" in
        *:*)
            _host=${_auth%:*}
            _port=${_auth#*:}
            skynet_is_valid_port "$_port" || return 1
            ;;
        *)
            _host=$_auth
            ;;
    esac
    [ -n "$_host" ] && [ "${#_host}" -le 253 ] || return 1
    case "$_host" in
        *[!A-Za-z0-9.-]*|.*|*.|*..*) return 1 ;;
    esac
    _old_ifs=$IFS
    IFS=.
    set -- $_host
    IFS=$_old_ifs
    for _label in "$@"; do
        [ -n "$_label" ] && [ "${#_label}" -le 63 ] || return 1
        case "$_label" in
            -*|*-) return 1 ;;
        esac
    done
    _lower_host=$(printf '%s' "$_host" | tr 'A-Z' 'a-z')
    case "$_lower_host" in
        localhost|*.localhost|127.0.0.1) return 1 ;;
    esac
    return 0
}

skynet_source_label() {
    case "$1" in
        env) printf '环境变量' ;;
        file) printf '部署文件 %s' "$SKYNET_DEPLOY_ENV_FILE" ;;
        default) printf '默认值' ;;
        *) printf '%s' "$1" ;;
    esac
}

skynet_record_source() {
    _k=$1
    _s=$2
    eval "SKYNET_ENV_SOURCE_${_k}=\${_s}"
}

skynet_get_source() {
    eval "printf '%s' \"\${SKYNET_ENV_SOURCE_$1:-default}\""
}

skynet_load_deploy_env() {
    if [ "${DEPLOY_ENV_FILE+set}" = "set" ]; then
        if [ -z "$DEPLOY_ENV_FILE" ]; then
            skynet_env_fail "DEPLOY_ENV_FILE 不能为空（来源：环境变量）"
            return 1
        fi
        SKYNET_DEPLOY_ENV_FILE=$DEPLOY_ENV_FILE
        skynet_record_source DEPLOY_ENV_FILE env
    else
        SKYNET_DEPLOY_ENV_FILE="server/.deploy.env"
        skynet_record_source DEPLOY_ENV_FILE default
    fi

    if [ "${IGNORE_DEPLOY_ENV+set}" = "set" ]; then
        case "$IGNORE_DEPLOY_ENV" in
            0|1) ;;
            *)
                skynet_env_fail "IGNORE_DEPLOY_ENV 仅支持 0 或 1（当前=${IGNORE_DEPLOY_ENV}，来源：环境变量）"
                return 1
                ;;
        esac
        SKYNET_IGNORE_DEPLOY_ENV=$IGNORE_DEPLOY_ENV
    else
        SKYNET_IGNORE_DEPLOY_ENV="0"
    fi

    SKYNET_KNOWN_KEYS="DEPLOY_MODE APP_PROJECT CORE_NAMESPACE APPS_NAMESPACE KUBE_CONTEXT REGISTRY LOCAL_REGISTRY_PUSH GATEWAY_PORT WEB_CLIENT_PORT GITEA_REGISTRY_ENTRY_PORT LOCAL_ENTRY_CIDR PUBLIC_ORIGIN REAL_IP_HEADER SKIP_BUILD AGENT_PUSH_IMAGE AGENT_REF DNS_RESOLVER MONGO_EGRESS_CIDRS GITEA_EGRESS_CIDRS REGISTRY_EGRESS_CIDRS"
    for _k in $SKYNET_KNOWN_KEYS; do
        if eval "[ \"\${${_k}+set}\" = 'set' ]"; then
            skynet_record_source "$_k" env
        else
            skynet_record_source "$_k" default
        fi
    done

    if [ "$SKYNET_IGNORE_DEPLOY_ENV" != "1" ] && [ -e "$SKYNET_DEPLOY_ENV_FILE" ]; then
        if [ ! -f "$SKYNET_DEPLOY_ENV_FILE" ]; then
            skynet_env_fail "部署配置路径不是普通文件：${SKYNET_DEPLOY_ENV_FILE}"
            return 1
        fi
        _line_no=0
        _seen_keys="|"
        while IFS= read -r _raw_line || [ -n "$_raw_line" ]; do
            _line_no=$((_line_no + 1))
            _line=$(printf '%s' "$_raw_line" | tr -d '\r')
            _trimmed=$(skynet_trim "$_line")
            case "$_trimmed" in
                ""|\#*) continue ;;
            esac
            case "$_line" in
                *=*) ;;
                *)
                    skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 第 ${_line_no} 行格式无效（缺少 '='）"
                    return 1
                    ;;
            esac
            _key=$(skynet_trim "${_line%%=*}")
            _val=$(skynet_trim "${_line#*=}")
            case "$_key" in
                [A-Za-z_]*) ;;
                *)
                    skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 第 ${_line_no} 行字段名无效：${_key}"
                    return 1
                    ;;
            esac
            case "$_key" in
                *[!A-Za-z0-9_]*)
                    skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 第 ${_line_no} 行字段名无效：${_key}"
                    return 1
                    ;;
            esac
            case "$_seen_keys" in
                *"|${_key}|"*)
                    skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 第 ${_line_no} 行存在重复键：${_key}"
                    return 1
                    ;;
            esac
            _seen_keys="${_seen_keys}${_key}|"

            # 显式环境变量优先；仅对未在进程环境中设置的键加载文件项并标记来源为 file。
            if ! eval "[ \"\${${_key}+set}\" = 'set' ]"; then
                export "${_key}=${_val}"
                skynet_record_source "$_key" file
            fi
        done < "$SKYNET_DEPLOY_ENV_FILE"
    fi

    # 校验并规范目标项目与双命名空间（复用 server/deploy/project-name.sh）。
    _proj_src=$(skynet_get_source APP_PROJECT)
    if [ "$_proj_src" != "default" ] && [ -z "${APP_PROJECT:-}" ]; then
        skynet_env_fail "APP_PROJECT 不能为空（来源：$(skynet_source_label "$_proj_src")）"
        return 1
    fi
    if ! _resolved_project=$(sh server/deploy/project-name.sh); then
        skynet_env_fail "APP_PROJECT 无效（来源：$(skynet_source_label "$_proj_src")）"
        return 1
    fi
    SKYNET_PROJECT=$_resolved_project
    export APP_PROJECT="$SKYNET_PROJECT"

    _core_src=$(skynet_get_source CORE_NAMESPACE)
    if [ "$_core_src" = "default" ]; then
        SKYNET_CORE_NAMESPACE="${SKYNET_PROJECT}-core"
    else
        SKYNET_CORE_NAMESPACE=${CORE_NAMESPACE:-}
        if ! skynet_is_valid_dns_label "$SKYNET_CORE_NAMESPACE"; then
            skynet_env_fail "CORE_NAMESPACE 无效：${SKYNET_CORE_NAMESPACE}（来源：$(skynet_source_label "$_core_src")）"
            return 1
        fi
    fi
    export CORE_NAMESPACE="$SKYNET_CORE_NAMESPACE"

    _apps_src=$(skynet_get_source APPS_NAMESPACE)
    if [ "$_apps_src" = "default" ]; then
        SKYNET_APPS_NAMESPACE="${SKYNET_PROJECT}-apps"
    else
        SKYNET_APPS_NAMESPACE=${APPS_NAMESPACE:-}
        if ! skynet_is_valid_dns_label "$SKYNET_APPS_NAMESPACE"; then
            skynet_env_fail "APPS_NAMESPACE 无效：${SKYNET_APPS_NAMESPACE}（来源：$(skynet_source_label "$_apps_src")）"
            return 1
        fi
    fi
    export APPS_NAMESPACE="$SKYNET_APPS_NAMESPACE"

    # 校验 DEPLOY_MODE：仅省略时取默认 local；显式空值或未知值立即报错。
    _mode_src=$(skynet_get_source DEPLOY_MODE)
    if [ "$_mode_src" = "default" ]; then
        SKYNET_DEPLOY_MODE="local"
    else
        SKYNET_DEPLOY_MODE=${DEPLOY_MODE:-}
    fi
    case "$SKYNET_DEPLOY_MODE" in
        local|external-local) ;;
        *)
            skynet_env_fail "不支持的 DEPLOY_MODE：${SKYNET_DEPLOY_MODE:-（空）}（仅支持 local 或 external-local，来源：$(skynet_source_label "$_mode_src")）"
            return 1
            ;;
    esac
    export DEPLOY_MODE="$SKYNET_DEPLOY_MODE"

    # 校验三个端口：仅省略时取默认值，显式空值、前导零、越界或两两重复均报错并指出来源。
    _gw_src=$(skynet_get_source GATEWAY_PORT)
    if [ "$_gw_src" = "default" ]; then
        SKYNET_GATEWAY_PORT="18787"
    else
        SKYNET_GATEWAY_PORT=${GATEWAY_PORT:-}
    fi
    if ! skynet_is_valid_port "$SKYNET_GATEWAY_PORT"; then
        skynet_env_fail "GATEWAY_PORT 必须为 1-65535 的十进制端口（当前=${SKYNET_GATEWAY_PORT:-（空）}，来源：$(skynet_source_label "$_gw_src")）"
        return 1
    fi
    export GATEWAY_PORT="$SKYNET_GATEWAY_PORT"

    _web_src=$(skynet_get_source WEB_CLIENT_PORT)
    if [ "$_web_src" = "default" ]; then
        SKYNET_WEB_CLIENT_PORT="18788"
    else
        SKYNET_WEB_CLIENT_PORT=${WEB_CLIENT_PORT:-}
    fi
    if ! skynet_is_valid_port "$SKYNET_WEB_CLIENT_PORT"; then
        skynet_env_fail "WEB_CLIENT_PORT 必须为 1-65535 的十进制端口（当前=${SKYNET_WEB_CLIENT_PORT:-（空）}，来源：$(skynet_source_label "$_web_src")）"
        return 1
    fi
    export WEB_CLIENT_PORT="$SKYNET_WEB_CLIENT_PORT"

    _gitea_src=$(skynet_get_source GITEA_REGISTRY_ENTRY_PORT)
    if [ "$_gitea_src" = "default" ]; then
        SKYNET_GITEA_REGISTRY_ENTRY_PORT="18790"
    else
        SKYNET_GITEA_REGISTRY_ENTRY_PORT=${GITEA_REGISTRY_ENTRY_PORT:-}
    fi
    if ! skynet_is_valid_port "$SKYNET_GITEA_REGISTRY_ENTRY_PORT"; then
        skynet_env_fail "GITEA_REGISTRY_ENTRY_PORT 必须为 1-65535 的十进制端口（当前=${SKYNET_GITEA_REGISTRY_ENTRY_PORT:-（空）}，来源：$(skynet_source_label "$_gitea_src")）"
        return 1
    fi
    export GITEA_REGISTRY_ENTRY_PORT="$SKYNET_GITEA_REGISTRY_ENTRY_PORT"

    if [ "$SKYNET_GATEWAY_PORT" = "$SKYNET_WEB_CLIENT_PORT" ]; then
        skynet_env_fail "端口冲突：GATEWAY_PORT（$(skynet_source_label "$_gw_src")）与 WEB_CLIENT_PORT（$(skynet_source_label "$_web_src")）不能同为 ${SKYNET_WEB_CLIENT_PORT}"
        return 1
    fi
    if [ "$SKYNET_GATEWAY_PORT" = "$SKYNET_GITEA_REGISTRY_ENTRY_PORT" ]; then
        skynet_env_fail "端口冲突：GATEWAY_PORT（$(skynet_source_label "$_gw_src")）与 GITEA_REGISTRY_ENTRY_PORT（$(skynet_source_label "$_gitea_src")）不能同为 ${SKYNET_GATEWAY_PORT}"
        return 1
    fi
    if [ "$SKYNET_WEB_CLIENT_PORT" = "$SKYNET_GITEA_REGISTRY_ENTRY_PORT" ]; then
        skynet_env_fail "端口冲突：WEB_CLIENT_PORT（$(skynet_source_label "$_web_src")）与 GITEA_REGISTRY_ENTRY_PORT（$(skynet_source_label "$_gitea_src")）不能同为 ${SKYNET_WEB_CLIENT_PORT}"
        return 1
    fi

    _cidr_src=$(skynet_get_source LOCAL_ENTRY_CIDR)
    if [ "$_cidr_src" = "default" ]; then
        SKYNET_LOCAL_ENTRY_CIDR="10.42.0.1/32"
    else
        SKYNET_LOCAL_ENTRY_CIDR=${LOCAL_ENTRY_CIDR:-}
    fi
    if ! skynet_validate_ipv4_host_cidr "$SKYNET_LOCAL_ENTRY_CIDR"; then
        skynet_env_fail "LOCAL_ENTRY_CIDR 必须为精确 IPv4 /32（当前=${SKYNET_LOCAL_ENTRY_CIDR:-（空）}，来源：$(skynet_source_label "$_cidr_src")）"
        return 1
    fi
    export LOCAL_ENTRY_CIDR="$SKYNET_LOCAL_ENTRY_CIDR"

    _pub_src=$(skynet_get_source PUBLIC_ORIGIN)
    SKYNET_PUBLIC_ORIGIN=${PUBLIC_ORIGIN:-}
    _rip_src=$(skynet_get_source REAL_IP_HEADER)
    if [ "$_rip_src" = "default" ]; then
        SKYNET_REAL_IP_HEADER="X-Forwarded-For"
    else
        SKYNET_REAL_IP_HEADER=${REAL_IP_HEADER:-}
    fi
    if [ -n "$SKYNET_PUBLIC_ORIGIN" ]; then
        if ! skynet_validate_public_origin "$SKYNET_PUBLIC_ORIGIN"; then
            skynet_env_fail "PUBLIC_ORIGIN 必须为精确 https://<host>[:<port>] 且不可为回环域名（当前=${SKYNET_PUBLIC_ORIGIN}，来源：$(skynet_source_label "$_pub_src")）"
            return 1
        fi
        case "$SKYNET_REAL_IP_HEADER" in
            X-Forwarded-For|CF-Connecting-IP) ;;
            *)
                skynet_env_fail "REAL_IP_HEADER 仅支持 X-Forwarded-For 或 CF-Connecting-IP（当前=${SKYNET_REAL_IP_HEADER:-（空）}，来源：$(skynet_source_label "$_rip_src")）"
                return 1
                ;;
        esac
    elif [ "$_rip_src" != "default" ]; then
        case "$SKYNET_REAL_IP_HEADER" in
            X-Forwarded-For|CF-Connecting-IP) ;;
            *)
                skynet_env_fail "REAL_IP_HEADER 仅支持 X-Forwarded-For 或 CF-Connecting-IP（当前=${SKYNET_REAL_IP_HEADER:-（空）}，来源：$(skynet_source_label "$_rip_src")）"
                return 1
                ;;
        esac
    fi
    export PUBLIC_ORIGIN="$SKYNET_PUBLIC_ORIGIN"
    export REAL_IP_HEADER="$SKYNET_REAL_IP_HEADER"

    _skip_src=$(skynet_get_source SKIP_BUILD)
    if [ "$_skip_src" = "default" ]; then
        SKYNET_SKIP_BUILD="0"
    else
        SKYNET_SKIP_BUILD=${SKIP_BUILD:-}
    fi
    case "$SKYNET_SKIP_BUILD" in
        0|1) ;;
        *)
            skynet_env_fail "SKIP_BUILD 仅支持 0 或 1（当前=${SKYNET_SKIP_BUILD:-（空）}，来源：$(skynet_source_label "$_skip_src")）"
            return 1
            ;;
    esac
    export SKIP_BUILD="$SKYNET_SKIP_BUILD"

    return 0
}

# 支持独立调用：sh server/deploy/deploy-env.sh --resolve
if [ "${1:-}" = "--resolve" ]; then
    set -eu
    skynet_load_deploy_env
    for _k in DEPLOY_ENV_FILE DEPLOY_MODE APP_PROJECT CORE_NAMESPACE APPS_NAMESPACE KUBE_CONTEXT REGISTRY LOCAL_REGISTRY_PUSH GATEWAY_PORT WEB_CLIENT_PORT GITEA_REGISTRY_ENTRY_PORT LOCAL_ENTRY_CIDR PUBLIC_ORIGIN REAL_IP_HEADER SKIP_BUILD MONGO_EGRESS_CIDRS GITEA_EGRESS_CIDRS; do
        _src=$(skynet_get_source "$_k")
        if [ "$_k" = "DEPLOY_ENV_FILE" ]; then
            _val=$SKYNET_DEPLOY_ENV_FILE
        else
            eval "_val=\${${_k}:-}"
        fi
        printf '%s\t%s\t%s\n' "$_k" "$_src" "$_val"
    done
fi
