#!/bin/sh
# 共享部署配置解析器（供 server/start.sh、server/control.sh、server/setup-ui.sh 与安装向导共用）。
# - 使用唯一字段白名单驱动加载、来源标记与 --resolve 输出（禁止未知键或任意 shell 执行）；
# - 严格区分来源（env / file / default）与是否显式设置（区分显式空值与缺省值）；
# - 拒绝破坏记录边界的控制字符，禁止通过环境变量覆盖文件专属绑定项 DEPLOY_CLUSTER_UID；
# - 复用 server/deploy/project-name.sh 规范化目标项目，并拦截文件已绑定身份与环境变量冲突。

SKYNET_DEPLOY_ENV_KEYS="DEPLOY_MODE APP_PROJECT CORE_NAMESPACE APPS_NAMESPACE KUBE_CONTEXT DEPLOY_CLUSTER_UID REGISTRY LOCAL_REGISTRY_PUSH GATEWAY_PORT WEB_CLIENT_PORT GITEA_REGISTRY_ENTRY_PORT LOCAL_ENTRY_CIDR PUBLIC_ORIGIN REAL_IP_HEADER SKIP_BUILD AGENT_PUSH_IMAGE AGENT_REF DNS_RESOLVER MONGO_EGRESS_CIDRS GITEA_EGRESS_CIDRS REGISTRY_EGRESS_CIDRS OFFLINE BUILD_PROXY BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS ENV_IMAGE_MODE ENV_IMAGE_REGISTRY ENV_IMAGE_TAG ENV_IMAGE_PULL_ALWAYS"

skynet_env_fail() {
    printf '%s\n' "$1" >&2
    return 1
}

skynet_trim() {
    printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

skynet_has_record_break() {
    _v=$1
    _tab=$(printf '\t')
    _cr=$(printf '\r')
    case "$_v" in
        *"$_tab"*|*"$_cr"*) return 0 ;;
    esac
    _line_count=$(printf '%s\n' "$_v" | wc -l | tr -d ' ')
    [ "$_line_count" -gt 1 ]
}

skynet_is_known_deploy_key() {
    _needle=$1
    for _cand in $SKYNET_DEPLOY_ENV_KEYS; do
        if [ "$_cand" = "$_needle" ]; then
            return 0
        fi
    done
    return 1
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

skynet_is_valid_uid_token() {
    _val=$1
    case "$_val" in
        ''|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ "${#_val}" -le 128 ]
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

skynet_normalize_ipv4_cidr_list() {
    _raw=$1
    _label=$2
    _src_desc=$3
    _out=""
    _seen="|"
    _tokens=$(printf '%s' "$_raw" | tr ',' ' ')
    for _tok in $_tokens; do
        [ -n "$_tok" ] || continue
        case "$_tok" in
            */*)
                _ip=${_tok%/*}
                _mask=${_tok#*/}
                ;;
            *)
                _ip=$_tok
                _mask="32"
                ;;
        esac
        case "$_ip" in
            *[!0-9.]*|""|.*|*.|*..*)
                skynet_env_fail "${_label} 包含无效 IPv4 地址或 CIDR：${_tok}（来源：${_src_desc}）"
                return 1
                ;;
        esac
        case "$_mask" in
            ''|*[!0-9]*|0[0-9]*)
                skynet_env_fail "${_label} 包含无效掩码：${_tok}（来源：${_src_desc}）"
                return 1
                ;;
        esac
        if [ "$_mask" -lt 0 ] || [ "$_mask" -gt 32 ] 2>/dev/null; then
            skynet_env_fail "${_label} 掩码越界：${_tok}（来源：${_src_desc}）"
            return 1
        fi
        _old_ifs=$IFS
        IFS=.
        set -- $_ip
        IFS=$_old_ifs
        if [ "$#" -ne 4 ]; then
            skynet_env_fail "${_label} 包含无效 IPv4 地址：${_tok}（来源：${_src_desc}）"
            return 1
        fi
        _norm_ip=""
        for _oct in "$@"; do
            case "$_oct" in
                ""|0[0-9]*)
                    skynet_env_fail "${_label} 包含无效 IPv4 八位段：${_tok}（来源：${_src_desc}）"
                    return 1
                    ;;
            esac
            if [ "$_oct" -lt 0 ] || [ "$_oct" -gt 255 ] 2>/dev/null; then
                skynet_env_fail "${_label} 包含越界 IPv4 地址：${_tok}（来源：${_src_desc}）"
                return 1
            fi
            _norm_ip="${_norm_ip:+${_norm_ip}.}${_oct}"
        done
        _norm="${_norm_ip}/${_mask}"
        case "$_seen" in
            *"|${_norm}|"*) ;;
            *)
                _seen="${_seen}${_norm}|"
                _out="${_out:+${_out},}${_norm}"
                ;;
        esac
    done
    printf '%s' "$_out"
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

skynet_validate_image_mode() {
    case "$1" in
        auto|local|pull|prebuilt) return 0 ;;
        *) return 1 ;;
    esac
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

skynet_record_is_set() {
    _k=$1
    _flag=$2
    eval "SKYNET_ENV_IS_SET_${_k}=\${_flag}"
}

skynet_get_is_set() {
    eval "printf '%s' \"\${SKYNET_ENV_IS_SET_$1:-0}\""
}

skynet_record_file_val() {
    _k=$1
    _v=$2
    eval "SKYNET_FILE_PRESENT_${_k}=1"
    eval "SKYNET_FILE_VALUE_${_k}=\${_v}"
}

skynet_get_file_present() {
    eval "printf '%s' \"\${SKYNET_FILE_PRESENT_$1:-0}\""
}

skynet_get_file_val() {
    eval "printf '%s' \"\${SKYNET_FILE_VALUE_$1:-}\""
}

skynet_load_deploy_env() {
    if [ "${DEPLOY_ENV_FILE+set}" = "set" ]; then
        if [ -z "$DEPLOY_ENV_FILE" ]; then
            skynet_env_fail "DEPLOY_ENV_FILE 不能为空（来源：环境变量）"
            return 1
        fi
        if skynet_has_record_break "$DEPLOY_ENV_FILE"; then
            skynet_env_fail "DEPLOY_ENV_FILE 包含非法控制字符（来源：环境变量）"
            return 1
        fi
        SKYNET_DEPLOY_ENV_FILE=$DEPLOY_ENV_FILE
        skynet_record_source DEPLOY_ENV_FILE env
        skynet_record_is_set DEPLOY_ENV_FILE 1
    else
        SKYNET_DEPLOY_ENV_FILE="server/.deploy.env"
        skynet_record_source DEPLOY_ENV_FILE default
        skynet_record_is_set DEPLOY_ENV_FILE 0
    fi

    if [ "${IGNORE_DEPLOY_ENV+set}" = "set" ]; then
        if skynet_has_record_break "$IGNORE_DEPLOY_ENV"; then
            skynet_env_fail "IGNORE_DEPLOY_ENV 包含非法控制字符（来源：环境变量）"
            return 1
        fi
        case "$IGNORE_DEPLOY_ENV" in
            0|1) ;;
            *)
                skynet_env_fail "IGNORE_DEPLOY_ENV 仅支持 0 或 1（当前=${IGNORE_DEPLOY_ENV}，来源：环境变量）"
                return 1
                ;;
        esac
        SKYNET_IGNORE_DEPLOY_ENV=$IGNORE_DEPLOY_ENV
        skynet_record_source IGNORE_DEPLOY_ENV env
        skynet_record_is_set IGNORE_DEPLOY_ENV 1
    else
        SKYNET_IGNORE_DEPLOY_ENV="0"
        skynet_record_source IGNORE_DEPLOY_ENV default
        skynet_record_is_set IGNORE_DEPLOY_ENV 0
    fi

    # 文件专属集群绑定键禁止通过环境变量覆盖。
    if [ "${DEPLOY_CLUSTER_UID+set}" = "set" ]; then
        skynet_env_fail "DEPLOY_CLUSTER_UID 仅允许由部署文件记录，不支持通过环境变量设置或覆盖"
        return 1
    fi

    for _k in $SKYNET_DEPLOY_ENV_KEYS; do
        eval "SKYNET_FILE_PRESENT_${_k}=0"
        eval "SKYNET_FILE_VALUE_${_k}="
        if eval "[ \"\${${_k}+set}\" = 'set' ]"; then
            eval "_env_v=\${${_k}}"
            if skynet_has_record_break "$_env_v"; then
                skynet_env_fail "${_k} 包含非法控制字符（制表符或换行符，来源：环境变量）"
                return 1
            fi
            skynet_record_source "$_k" env
            skynet_record_is_set "$_k" 1
        else
            skynet_record_source "$_k" default
            skynet_record_is_set "$_k" 0
        fi
    done

    SKYNET_DEPLOY_FILE_EXISTS="0"
    if [ "$SKYNET_IGNORE_DEPLOY_ENV" != "1" ] && [ -e "$SKYNET_DEPLOY_ENV_FILE" ]; then
        if [ ! -f "$SKYNET_DEPLOY_ENV_FILE" ]; then
            skynet_env_fail "部署配置路径不是普通文件：${SKYNET_DEPLOY_ENV_FILE}"
            return 1
        fi
        SKYNET_DEPLOY_FILE_EXISTS="1"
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
            if ! skynet_is_known_deploy_key "$_key"; then
                skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 第 ${_line_no} 行包含不支持的配置项：${_key}"
                return 1
            fi
            case "$_seen_keys" in
                *"|${_key}|"*)
                    skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 第 ${_line_no} 行存在重复键：${_key}"
                    return 1
                    ;;
            esac
            if skynet_has_record_break "$_val"; then
                skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 第 ${_line_no} 行 ${_key} 包含非法控制字符"
                return 1
            fi
            _seen_keys="${_seen_keys}${_key}|"
            skynet_record_file_val "$_key" "$_val"

            # 显式环境变量优先；仅对未在进程环境中设置的已知键加载文件项并标记来源为 file。
            if ! eval "[ \"\${${_key}+set}\" = 'set' ]"; then
                export "${_key}=${_val}"
                skynet_record_source "$_key" file
                skynet_record_is_set "$_key" 1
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

    # 若部署文件已绑定项目、双命名空间或上下文，禁止使用不匹配的环境变量指向同一部署文件。
    if [ "$SKYNET_DEPLOY_FILE_EXISTS" = "1" ]; then
        if [ "$(skynet_get_file_present APP_PROJECT)" = "1" ]; then
            _file_proj_raw=$(skynet_get_file_val APP_PROJECT)
            if [ -z "$_file_proj_raw" ]; then
                skynet_env_fail "APP_PROJECT 不能为空（来源：$(skynet_source_label file)）"
                return 1
            fi
            if ! _file_proj_norm=$(APP_PROJECT="$_file_proj_raw" sh server/deploy/project-name.sh); then
                skynet_env_fail "APP_PROJECT 无效（来源：$(skynet_source_label file)）"
                return 1
            fi
            if [ "$_file_proj_norm" != "$SKYNET_PROJECT" ]; then
                skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 已绑定项目 ${_file_proj_norm}，与当前目标 APP_PROJECT=${SKYNET_PROJECT}（来源：$(skynet_source_label "$_proj_src")）冲突；请改用独立的 DEPLOY_ENV_FILE 或显式设置 IGNORE_DEPLOY_ENV=1"
                return 1
            fi
        fi
    fi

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

    if [ "$SKYNET_CORE_NAMESPACE" = "$SKYNET_APPS_NAMESPACE" ]; then
        skynet_env_fail "CORE_NAMESPACE 与 APPS_NAMESPACE 不能相同：${SKYNET_CORE_NAMESPACE}"
        return 1
    fi

    if [ "$SKYNET_DEPLOY_FILE_EXISTS" = "1" ]; then
        if [ "$(skynet_get_file_present CORE_NAMESPACE)" = "1" ]; then
            _file_core=$(skynet_get_file_val CORE_NAMESPACE)
            if [ -n "$_file_core" ] && [ "$_file_core" != "$SKYNET_CORE_NAMESPACE" ]; then
                skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 已绑定核心命名空间 ${_file_core}，与当前 CORE_NAMESPACE=${SKYNET_CORE_NAMESPACE} 冲突"
                return 1
            fi
        fi
        if [ "$(skynet_get_file_present APPS_NAMESPACE)" = "1" ]; then
            _file_apps=$(skynet_get_file_val APPS_NAMESPACE)
            if [ -n "$_file_apps" ] && [ "$_file_apps" != "$SKYNET_APPS_NAMESPACE" ]; then
                skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 已绑定应用命名空间 ${_file_apps}，与当前 APPS_NAMESPACE=${SKYNET_APPS_NAMESPACE} 冲突"
                return 1
            fi
        fi
        if [ "$(skynet_get_file_present KUBE_CONTEXT)" = "1" ]; then
            _file_ctx=$(skynet_get_file_val KUBE_CONTEXT)
            if [ -n "$_file_ctx" ] && [ "${KUBE_CONTEXT:-}" != "$_file_ctx" ]; then
                skynet_env_fail "部署文件 ${SKYNET_DEPLOY_ENV_FILE} 已绑定上下文 ${_file_ctx}，与当前 KUBE_CONTEXT=${KUBE_CONTEXT:-（空）} 冲突"
                return 1
            fi
        fi
    fi

    # 校验文件绑定的集群 UID（如有）
    _cuid_src=$(skynet_get_source DEPLOY_CLUSTER_UID)
    if [ "$_cuid_src" != "default" ]; then
        if ! skynet_is_valid_uid_token "${DEPLOY_CLUSTER_UID:-}"; then
            skynet_env_fail "DEPLOY_CLUSTER_UID 无效：${DEPLOY_CLUSTER_UID:-（空）}（来源：$(skynet_source_label "$_cuid_src")）"
            return 1
        fi
        SKYNET_BOUND_CLUSTER_UID=$DEPLOY_CLUSTER_UID
    else
        SKYNET_BOUND_CLUSTER_UID=""
    fi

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

    # 校验镜像仓库地址（省略时取默认；显式空值拒绝）。
    _reg_src=$(skynet_get_source REGISTRY)
    if [ "$_reg_src" = "default" ]; then
        SKYNET_REGISTRY="registry.skynet-registry.svc:15000"
    else
        SKYNET_REGISTRY=${REGISTRY:-}
        if [ -z "$SKYNET_REGISTRY" ]; then
            skynet_env_fail "REGISTRY 不能为空（来源：$(skynet_source_label "$_reg_src")）"
            return 1
        fi
    fi
    export REGISTRY="$SKYNET_REGISTRY"

    _push_src=$(skynet_get_source LOCAL_REGISTRY_PUSH)
    if [ "$_push_src" = "default" ]; then
        SKYNET_LOCAL_REGISTRY_PUSH="127.0.0.1:15000"
    else
        SKYNET_LOCAL_REGISTRY_PUSH=${LOCAL_REGISTRY_PUSH:-}
        if [ -z "$SKYNET_LOCAL_REGISTRY_PUSH" ]; then
            skynet_env_fail "LOCAL_REGISTRY_PUSH 不能为空（来源：$(skynet_source_label "$_push_src")）"
            return 1
        fi
    fi
    export LOCAL_REGISTRY_PUSH="$SKYNET_LOCAL_REGISTRY_PUSH"

    # 校验外部出网网段（设置时规范化单 IP -> /32，并校验合法性）。
    for _ck in MONGO_EGRESS_CIDRS GITEA_EGRESS_CIDRS REGISTRY_EGRESS_CIDRS; do
        _csrc=$(skynet_get_source "$_ck")
        if [ "$_csrc" != "default" ]; then
            eval "_cval=\${${_ck}:-}"
            if [ -n "$_cval" ]; then
                _cnorm=$(skynet_normalize_ipv4_cidr_list "$_cval" "$_ck" "$(skynet_source_label "$_csrc")") || return 1
                if [ -z "$_cnorm" ]; then
                    skynet_env_fail "${_ck} 不能为空（来源：$(skynet_source_label "$_csrc")）"
                    return 1
                fi
                export "${_ck}=${_cnorm}"
            elif [ "$_csrc" = "env" ] && [ "$_ck" != "REGISTRY_EGRESS_CIDRS" ]; then
                skynet_env_fail "${_ck} 不能为空（来源：$(skynet_source_label "$_csrc")）"
                return 1
            fi
        fi
    done

    # 校验构建选项（SKIP_BUILD / OFFLINE / BASE_IMAGE_* / ENV_IMAGE_*）。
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

    _off_src=$(skynet_get_source OFFLINE)
    if [ "$_off_src" != "default" ]; then
        case "${OFFLINE:-}" in
            0|1) ;;
            *)
                skynet_env_fail "OFFLINE 仅支持 0 或 1（当前=${OFFLINE:-（空）}，来源：$(skynet_source_label "$_off_src")）"
                return 1
                ;;
        esac
    fi

    for _mk in BASE_IMAGE_MODE ENV_IMAGE_MODE; do
        _msrc=$(skynet_get_source "$_mk")
        if [ "$_msrc" != "default" ]; then
            eval "_mval=\${${_mk}:-}"
            if ! skynet_validate_image_mode "$_mval"; then
                skynet_env_fail "${_mk} 仅支持 auto、local、pull 或 prebuilt（当前=${_mval:-（空）}，来源：$(skynet_source_label "$_msrc")）"
                return 1
            fi
        fi
    done

    for _pk in BASE_IMAGE_PULL_ALWAYS ENV_IMAGE_PULL_ALWAYS; do
        _psrc=$(skynet_get_source "$_pk")
        if [ "$_psrc" != "default" ]; then
            eval "_pval=\${${_pk}:-}"
            case "$_pval" in
                0|1) ;;
                *)
                    skynet_env_fail "${_pk} 仅支持 0 或 1（当前=${_pval:-（空）}，来源：$(skynet_source_label "$_psrc")）"
                    return 1
                    ;;
            esac
        fi
    done

    return 0
}

# 支持独立调用：sh server/deploy/deploy-env.sh --resolve
# 输出格式（以制表符分隔，值已拒绝控制字符，无损区分空值与未设置）：
#   VAR <KEY> <SOURCE> <IS_SET> <VALUE>
#   FILE <KEY> <RAW_FILE_VALUE>
#   META FILE_EXISTS <0|1>
if [ "${1:-}" = "--resolve" ]; then
    set -eu
    skynet_load_deploy_env
    printf 'META\tFILE_EXISTS\t%s\n' "$SKYNET_DEPLOY_FILE_EXISTS"
    printf 'VAR\tDEPLOY_ENV_FILE\t%s\t%s\t%s\n' "$(skynet_get_source DEPLOY_ENV_FILE)" "$(skynet_get_is_set DEPLOY_ENV_FILE)" "$SKYNET_DEPLOY_ENV_FILE"
    printf 'VAR\tIGNORE_DEPLOY_ENV\t%s\t%s\t%s\n' "$(skynet_get_source IGNORE_DEPLOY_ENV)" "$(skynet_get_is_set IGNORE_DEPLOY_ENV)" "$SKYNET_IGNORE_DEPLOY_ENV"
    for _k in $SKYNET_DEPLOY_ENV_KEYS; do
        _src=$(skynet_get_source "$_k")
        _set=$(skynet_get_is_set "$_k")
        eval "_val=\${${_k}:-}"
        printf 'VAR\t%s\t%s\t%s\t%s\n' "$_k" "$_src" "$_set" "$_val"
        if [ "$(skynet_get_file_present "$_k")" = "1" ]; then
            printf 'FILE\t%s\t%s\n' "$_k" "$(skynet_get_file_val "$_k")"
        fi
    done
fi
