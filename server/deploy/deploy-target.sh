#!/bin/sh
# 共享部署目标解析与集群归属核查（供 server/start.sh、server/control.sh 与安装向导共用，不依赖 Node）。
# - 显式或默认上下文统一解析为固定上下文名、集群名、API 地址与 kube-system 集群 UID；
# - 严格区分 Kubernetes NotFound 与读取失败，任何读取失败均 fail-closed 中止；
# - 核查双命名空间归属、Pod 安全基线、项目级 ValidatingAdmissionPolicy 绑定、local-entry 真实端口，
#   以及直接运行 ./server/start.sh 时的模式/Secret/数据卷/infra-secret-rv 一致性。

skynet_target_fail() {
    printf '%s\n' "$1" >&2
    return 1
}

# 允许调用方（如 start.sh）预先定义 skynet_target_exec_kubectl 以关闭额外 fd；默认直接调用 kubectl。
skynet_target_run_kubectl() {
    if command -v skynet_target_exec_kubectl >/dev/null 2>&1; then
        skynet_target_exec_kubectl "$@"
    else
        kubectl "$@"
    fi
}

skynet_target_kctl() {
    if [ -n "${SKYNET_RESOLVED_CONTEXT:-}" ]; then
        skynet_target_run_kubectl --context "$SKYNET_RESOLVED_CONTEXT" "$@"
    else
        skynet_target_run_kubectl "$@"
    fi
}

# 读取单个集群对象并严格区分：0=存在（输出存入 SKYNET_LAST_OUT）、2=明确 NotFound、1=读取失败。
skynet_target_get_optional() {
    _err_file=$(mktemp "${TMPDIR:-/tmp}/skynet-kctl-err.XXXXXX")
    _out_file=$(mktemp "${TMPDIR:-/tmp}/skynet-kctl-out.XXXXXX")
    SKYNET_LAST_OUT=""
    SKYNET_LAST_ERR=""
    if skynet_target_kctl get "$@" >"$_out_file" 2>"$_err_file"; then
        SKYNET_LAST_OUT=$(cat "$_out_file")
        rm -f "$_err_file" "$_out_file"
        return 0
    fi
    SKYNET_LAST_ERR=$(cat "$_err_file")
    rm -f "$_err_file" "$_out_file"
    case "$SKYNET_LAST_ERR" in
        *"(NotFound)"*|*"not found"*|*"NotFound"*)
            return 2
            ;;
        *)
            return 1
            ;;
    esac
}

# 解析并核验目标集群上下文、集群名、API 地址与 kube-system UID。
# 参数：$1=kube_context（可空表示取默认），$2=bound_cluster_uid（可空）
skynet_target_resolve() {
    _req_ctx=${1:-}
    _bound_uid=${2:-}
    _exp_ctx=${SKYNET_EXPECTED_CONTEXT:-}
    _exp_cluster=${SKYNET_EXPECTED_CLUSTER_NAME:-}
    _exp_server=${SKYNET_EXPECTED_CLUSTER_SERVER:-}
    _exp_uid=${SKYNET_EXPECTED_CLUSTER_UID:-}

    if [ -n "$_req_ctx" ]; then
        SKYNET_RESOLVED_CONTEXT=$_req_ctx
        SKYNET_CONTEXT_EXPLICIT="1"
    else
        if ! _cur_ctx=$(skynet_target_run_kubectl config current-context 2>&1); then
            skynet_target_fail "无法读取当前默认 kubectl 上下文：${_cur_ctx}"
            return 1
        fi
        _cur_ctx=$(printf '%s' "$_cur_ctx" | tr -d '\r\n')
        if [ -z "$_cur_ctx" ]; then
            skynet_target_fail "未设置 KUBE_CONTEXT 且当前 kubeconfig 无默认上下文"
            return 1
        fi
        SKYNET_RESOLVED_CONTEXT=$_cur_ctx
        SKYNET_CONTEXT_EXPLICIT="0"
    fi

    if [ -n "$_exp_ctx" ] && [ "$SKYNET_RESOLVED_CONTEXT" != "$_exp_ctx" ]; then
        skynet_target_fail "目标 kubectl 上下文已从 ${_exp_ctx} 变更为 ${SKYNET_RESOLVED_CONTEXT}，已停止操作"
        return 1
    fi

    if ! _view_out=$(skynet_target_run_kubectl --context "$SKYNET_RESOLVED_CONTEXT" config view --minify -o 'jsonpath={.contexts[0].context.cluster}{"\t"}{.clusters[0].cluster.server}' 2>&1); then
        skynet_target_fail "读取上下文 ${SKYNET_RESOLVED_CONTEXT} 的集群配置失败：${_view_out}"
        return 1
    fi
    _tab=$(printf '\t')
    SKYNET_CLUSTER_NAME=${_view_out%%"$_tab"*}
    if [ "$_view_out" = "$SKYNET_CLUSTER_NAME" ]; then
        SKYNET_CLUSTER_SERVER=""
    else
        SKYNET_CLUSTER_SERVER=${_view_out#*"$_tab"}
    fi
    SKYNET_CLUSTER_NAME=$(printf '%s' "$SKYNET_CLUSTER_NAME" | tr -d '\r\n')
    SKYNET_CLUSTER_SERVER=$(printf '%s' "$SKYNET_CLUSTER_SERVER" | tr -d '\r\n')
    if [ -z "$SKYNET_CLUSTER_NAME" ] || [ -z "$SKYNET_CLUSTER_SERVER" ]; then
        skynet_target_fail "上下文 ${SKYNET_RESOLVED_CONTEXT} 缺少有效的集群名称或 API 地址"
        return 1
    fi

    if [ -n "$_exp_cluster" ] && [ "$SKYNET_CLUSTER_NAME" != "$_exp_cluster" ]; then
        skynet_target_fail "上下文 ${SKYNET_RESOLVED_CONTEXT} 指向的集群已从 ${_exp_cluster} 变更为 ${SKYNET_CLUSTER_NAME}，已停止操作"
        return 1
    fi
    if [ -n "$_exp_server" ] && [ "$SKYNET_CLUSTER_SERVER" != "$_exp_server" ]; then
        skynet_target_fail "上下文 ${SKYNET_RESOLVED_CONTEXT} 的 API 地址已变更（原=${_exp_server}，现=${SKYNET_CLUSTER_SERVER}），已停止操作"
        return 1
    fi

    if ! _ks_uid=$(skynet_target_kctl get namespace kube-system -o 'jsonpath={.metadata.uid}' 2>&1); then
        skynet_target_fail "无法读取上下文 ${SKYNET_RESOLVED_CONTEXT} 的集群标识（kube-system UID）：${_ks_uid}"
        return 1
    fi
    SKYNET_CLUSTER_UID=$(printf '%s' "$_ks_uid" | tr -d '\r\n')
    if [ -z "$SKYNET_CLUSTER_UID" ]; then
        skynet_target_fail "上下文 ${SKYNET_RESOLVED_CONTEXT} 返回空的 kube-system 集群 UID"
        return 1
    fi

    if [ -n "$_bound_uid" ] && [ "$SKYNET_CLUSTER_UID" != "$_bound_uid" ]; then
        skynet_target_fail "部署文件绑定的集群 UID（${_bound_uid}）与当前上下文 ${SKYNET_RESOLVED_CONTEXT} 实际集群 UID（${SKYNET_CLUSTER_UID}）不一致，已拒绝操作"
        return 1
    fi
    if [ -n "$_exp_uid" ] && [ "$SKYNET_CLUSTER_UID" != "$_exp_uid" ]; then
        skynet_target_fail "目标集群 UID 已从 ${_exp_uid} 变更为 ${SKYNET_CLUSTER_UID}，已停止操作"
        return 1
    fi

    export SKYNET_RESOLVED_CONTEXT SKYNET_CONTEXT_EXPLICIT SKYNET_CLUSTER_NAME SKYNET_CLUSTER_SERVER SKYNET_CLUSTER_UID
    return 0
}

# 核查双命名空间归属、状态与 Apps Pod 安全基线。
# 参数：$1=project, $2=core_ns, $3=apps_ns, $4=expected_core_uid（可选，ABSENT 表示预期不存在）, $5=expected_apps_uid（可选）
skynet_target_check_namespaces() {
    _proj=$1
    _core_ns=$2
    _apps_ns=$3
    _exp_core_uid=${4:-}
    _exp_apps_uid=${5:-}

    if [ "$_core_ns" = "$_apps_ns" ]; then
        skynet_target_fail "核心命名空间与应用命名空间不能相同：${_core_ns}"
        return 1
    fi

    _tab=$(printf '\t')
    SKYNET_CORE_NS_EXISTS="0"
    SKYNET_CORE_NS_UID=""
    _rc=0
    skynet_target_get_optional namespace "$_core_ns" -o 'jsonpath={.metadata.uid}{"\t"}{.metadata.deletionTimestamp}{"\t"}{.metadata.labels.skynet\.io/project}{"\t"}{.metadata.labels.skynet\.io/plane}' || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        skynet_target_fail "读取核心命名空间 ${_core_ns} 失败：${SKYNET_LAST_ERR}"
        return 1
    elif [ "$_rc" -eq 0 ]; then
        SKYNET_CORE_NS_EXISTS="1"
        _c_uid=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $1}')
        _c_del=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $2}')
        _c_proj=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $3}')
        _c_plane=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $4}')
        if [ -n "$_c_del" ]; then
            skynet_target_fail "核心命名空间 ${_core_ns} 正在删除中（deletionTimestamp=${_c_del}），请等待清理完成后重试"
            return 1
        fi
        if [ "$_c_proj" != "$_proj" ]; then
            skynet_target_fail "核心命名空间 ${_core_ns} 的归属标签 skynet.io/project=${_c_proj:-（缺失）} 与目标项目 ${_proj} 不匹配，拒绝接管"
            return 1
        fi
        if [ "$_c_plane" != "core" ]; then
            skynet_target_fail "核心命名空间 ${_core_ns} 的平面标签 skynet.io/plane=${_c_plane:-（缺失）} 必须为 core，拒绝接管"
            return 1
        fi
        if [ -z "$_c_uid" ]; then
            skynet_target_fail "核心命名空间 ${_core_ns} 缺少有效的 metadata.uid"
            return 1
        fi
        SKYNET_CORE_NS_UID=$_c_uid
    fi

    if [ "$_exp_core_uid" = "ABSENT" ] && [ "$SKYNET_CORE_NS_EXISTS" = "1" ]; then
        skynet_target_fail "核心命名空间 ${_core_ns} 原先不存在，现突然出现（UID=${SKYNET_CORE_NS_UID}），拒绝接管"
        return 1
    elif [ -n "$_exp_core_uid" ] && [ "$_exp_core_uid" != "ABSENT" ] && [ "$SKYNET_CORE_NS_UID" != "$_exp_core_uid" ]; then
        skynet_target_fail "核心命名空间 ${_core_ns} UID 不匹配（期望=${_exp_core_uid}，实际=${SKYNET_CORE_NS_UID:-不存在}）"
        return 1
    fi

    SKYNET_APPS_NS_EXISTS="0"
    SKYNET_APPS_NS_UID=""
    _rc=0
    skynet_target_get_optional namespace "$_apps_ns" -o 'jsonpath={.metadata.uid}{"\t"}{.metadata.deletionTimestamp}{"\t"}{.metadata.labels.skynet\.io/project}{"\t"}{.metadata.labels.skynet\.io/plane}{"\t"}{.metadata.labels.pod-security\.kubernetes\.io/enforce}' || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        skynet_target_fail "读取应用命名空间 ${_apps_ns} 失败：${SKYNET_LAST_ERR}"
        return 1
    elif [ "$_rc" -eq 0 ]; then
        SKYNET_APPS_NS_EXISTS="1"
        _a_uid=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $1}')
        _a_del=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $2}')
        _a_proj=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $3}')
        _a_plane=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $4}')
        _a_psa=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $5}')
        if [ -n "$_a_del" ]; then
            skynet_target_fail "应用命名空间 ${_apps_ns} 正在删除中（deletionTimestamp=${_a_del}），请等待清理完成后重试"
            return 1
        fi
        if [ "$_a_proj" != "$_proj" ]; then
            skynet_target_fail "应用命名空间 ${_apps_ns} 的归属标签 skynet.io/project=${_a_proj:-（缺失）} 与目标项目 ${_proj} 不匹配，拒绝接管"
            return 1
        fi
        if [ "$_a_plane" != "apps" ]; then
            skynet_target_fail "应用命名空间 ${_apps_ns} 的平面标签 skynet.io/plane=${_a_plane:-（缺失）} 必须为 apps，拒绝接管"
            return 1
        fi
        if [ "$_a_psa" != "baseline" ]; then
            skynet_target_fail "应用命名空间 ${_apps_ns} 缺少必需的 Pod 安全基线标签 pod-security.kubernetes.io/enforce=baseline（当前=${_a_psa:-缺失}），请先修复后重试"
            return 1
        fi
        if [ -z "$_a_uid" ]; then
            skynet_target_fail "应用命名空间 ${_apps_ns} 缺少有效的 metadata.uid"
            return 1
        fi
        SKYNET_APPS_NS_UID=$_a_uid
    fi

    if [ "$_exp_apps_uid" = "ABSENT" ] && [ "$SKYNET_APPS_NS_EXISTS" = "1" ]; then
        skynet_target_fail "应用命名空间 ${_apps_ns} 原先不存在，现突然出现（UID=${SKYNET_APPS_NS_UID}），拒绝接管"
        return 1
    elif [ -n "$_exp_apps_uid" ] && [ "$_exp_apps_uid" != "ABSENT" ] && [ "$SKYNET_APPS_NS_UID" != "$_exp_apps_uid" ]; then
        skynet_target_fail "应用命名空间 ${_apps_ns} UID 不匹配（期望=${_exp_apps_uid}，实际=${SKYNET_APPS_NS_UID:-不存在}）"
        return 1
    fi

    export SKYNET_CORE_NS_EXISTS SKYNET_CORE_NS_UID SKYNET_APPS_NS_EXISTS SKYNET_APPS_NS_UID
    return 0
}

# 按已知名称核查项目的两组集群级 ValidatingAdmissionPolicy 与 Binding，防止同名项目覆盖另一组命名空间策略。
skynet_target_check_policies() {
    _proj=$1
    _core_ns=$2
    _apps_ns=$3
    _expected_sa="system:serviceaccount:${_core_ns}:sandbox-manager"
    _found=0
    _detail_err=""

    for _suffix in sandbox-guard sandbox-exec-guard; do
        _pname="${_proj}-${_suffix}"

        _rc=0
        skynet_target_get_optional validatingadmissionpolicy "$_pname" -o 'jsonpath={.metadata.uid}{"\t"}{.metadata.labels.skynet\.io/project}{"\t"}{.spec.matchConditions[*].expression}' || _rc=$?
        if [ "$_rc" -eq 1 ]; then
            skynet_target_fail "读取集群级准入策略 validatingadmissionpolicy/${_pname} 失败：${SKYNET_LAST_ERR}"
            return 1
        elif [ "$_rc" -eq 0 ]; then
            _found=$((_found + 1))
            _p_proj=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $2}')
            _p_expr=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $3}')
            if [ "$_p_proj" != "$_proj" ]; then
                _detail_err="validatingadmissionpolicy/${_pname} 归属标签不匹配（期望=${_proj}，实际=${_p_proj:-缺失}）"
            else
                case "$_p_expr" in
                    *"$_expected_sa"*) ;;
                    *)
                        _detail_err="validatingadmissionpolicy/${_pname} 已绑定到其他核心命名空间的服务账号（期望包含 ${_expected_sa}），禁止同名项目重绑覆盖"
                        ;;
                esac
            fi
        fi

        _rc=0
        skynet_target_get_optional validatingadmissionpolicybinding "$_pname" -o 'jsonpath={.metadata.uid}{"\t"}{.metadata.labels.skynet\.io/project}{"\t"}{.spec.policyName}{"\t"}{.spec.matchResources.namespaceSelector.matchLabels.kubernetes\.io/metadata\.name}' || _rc=$?
        if [ "$_rc" -eq 1 ]; then
            skynet_target_fail "读取集群级准入绑定 validatingadmissionpolicybinding/${_pname} 失败：${SKYNET_LAST_ERR}"
            return 1
        elif [ "$_rc" -eq 0 ]; then
            _found=$((_found + 1))
            _b_proj=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $2}')
            _b_ref=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $3}')
            _b_apps=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $4}')
            if [ "$_b_proj" != "$_proj" ]; then
                _detail_err="validatingadmissionpolicybinding/${_pname} 归属标签不匹配（期望=${_proj}，实际=${_b_proj:-缺失}）"
            elif [ "$_b_ref" != "$_pname" ]; then
                _detail_err="validatingadmissionpolicybinding/${_pname} 策略引用不匹配（期望=${_pname}，实际=${_b_ref:-缺失}）"
            elif [ "$_b_apps" != "$_apps_ns" ]; then
                _detail_err="validatingadmissionpolicybinding/${_pname} 已绑定到应用命名空间 ${_b_apps:-缺失}（当前目标=${_apps_ns}），禁止同名项目跨命名空间覆盖"
            fi
        fi
    done

    if [ "$_found" -eq 0 ]; then
        SKYNET_POLICIES_STATE="absent"
        return 0
    fi
    if [ "$_found" -ne 4 ]; then
        skynet_target_fail "项目 ${_proj} 的集群级准入策略不完整（仅存在 ${_found}/4 项），请先人工核查并修复后再操作"
        return 1
    fi
    if [ -n "$_detail_err" ]; then
        skynet_target_fail "项目 ${_proj} 准入策略归属核查失败：${_detail_err}"
        return 1
    fi
    SKYNET_POLICIES_STATE="present"
    return 0
}

skynet_target_parse_env_port() {
    _envs_str=$1
    _key_name=$2
    _port=$(printf '%s' "$_envs_str" | tr ';' '\n' | awk -F '=' -v key="$_key_name" '$1 == key { sub(/^.*:/, "", $2); print $2; exit }')
    case "$_port" in
        ''|0*|*[!0-9]*) return 0 ;;
    esac
    if [ "$_port" -ge 1 ] && [ "$_port" -le 65535 ] 2>/dev/null; then
        printf '%s' "$_port"
    fi
}

# 读取 local-entry Deployment 与 local-entry-nginx ConfigMap 的真实端口（即使已停服也保留）；
# 缺少归属标签、缺少必需端口或两者端口矛盾时立即报错；无入口时返回空值不编造。
skynet_target_inspect_local_entry() {
    _proj=$1
    _core_ns=$2
    SKYNET_ENTRY_EXISTS="0"
    SKYNET_ENTRY_UID=""
    SKYNET_ENTRY_RV=""
    SKYNET_ENTRY_GENERATION=""
    SKYNET_ENTRY_IMAGE=""
    SKYNET_ENTRY_PROJECT_LABEL=""
    SKYNET_ENTRY_REPLICAS="0"
    SKYNET_ENTRY_READY_REPLICAS="0"
    SKYNET_ENTRY_WEB_PORT=""
    SKYNET_ENTRY_GATEWAY_PORT=""
    SKYNET_ENTRY_GITEA_PORT=""
    SKYNET_ENTRY_CM_RV=""

    _rc=0
    skynet_target_get_optional -n "$_core_ns" deployment local-entry -o 'jsonpath={.metadata.uid}{"\t"}{.metadata.resourceVersion}{"\t"}{.metadata.generation}{"\t"}{.metadata.labels.skynet\.io/project}{"\t"}{.spec.replicas}{"\t"}{.status.readyReplicas}{"\t"}{.spec.template.spec.containers[0].image}{"\t"}{range .spec.template.spec.containers[0].env[*]}{.name}{"="}{.value}{";"}{end}' || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        skynet_target_fail "读取 ${_core_ns}/deployment/local-entry 失败：${SKYNET_LAST_ERR}"
        return 1
    elif [ "$_rc" -eq 2 ]; then
        return 0
    fi

    SKYNET_ENTRY_EXISTS="1"
    SKYNET_ENTRY_UID=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $1}')
    SKYNET_ENTRY_RV=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $2}')
    SKYNET_ENTRY_GENERATION=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $3}')
    SKYNET_ENTRY_PROJECT_LABEL=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $4}')
    _reps=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $5}')
    _ready=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $6}')
    SKYNET_ENTRY_IMAGE=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $7}')
    _envs=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $8}')
    SKYNET_ENTRY_REPLICAS=${_reps:-0}
    SKYNET_ENTRY_READY_REPLICAS=${_ready:-0}

    if [ "$SKYNET_ENTRY_PROJECT_LABEL" != "$_proj" ]; then
        skynet_target_fail "${_core_ns}/deployment/local-entry 缺少或错配归属标签 skynet.io/project（期望=${_proj}，实际=${SKYNET_ENTRY_PROJECT_LABEL:-缺失}）"
        return 1
    fi

    _env_web=$(skynet_target_parse_env_port "$_envs" LOCAL_WEB_LISTEN)
    _env_gw=$(skynet_target_parse_env_port "$_envs" LOCAL_GATEWAY_LISTEN)
    _env_gitea=$(skynet_target_parse_env_port "$_envs" LOCAL_GITEA_REGISTRY_LISTEN)
    if [ -z "$_env_web" ] || [ -z "$_env_gw" ] || [ -z "$_env_gitea" ]; then
        skynet_target_fail "${_core_ns}/deployment/local-entry 缺少完整的监听端口环境变量（web=${_env_web:-缺失}, gateway=${_env_gw:-缺失}, gitea=${_env_gitea:-缺失}）"
        return 1
    fi

    _rc=0
    skynet_target_get_optional -n "$_core_ns" configmap local-entry-nginx -o 'jsonpath={.metadata.resourceVersion}{"\n"}{.data.nginx\.conf}' || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        skynet_target_fail "读取 ${_core_ns}/configmap/local-entry-nginx 失败：${SKYNET_LAST_ERR}"
        return 1
    elif [ "$_rc" -eq 2 ]; then
        skynet_target_fail "${_core_ns} 存在 deployment/local-entry 但缺少配套 configmap/local-entry-nginx，无法确认真实旧端口"
        return 1
    fi

    SKYNET_ENTRY_CM_RV=$(printf '%s\n' "$SKYNET_LAST_OUT" | sed -n '1p')
    _nginx_conf=$(printf '%s\n' "$SKYNET_LAST_OUT" | sed '1d')
    _cm_ports=$(printf '%s\n' "$_nginx_conf" | awk '
        /server[[:space:]]*\{/ { in_s = 1; p = ""; target = "" }
        in_s && /listen[[:space:]]+127\.0\.0\.1:[0-9]+;/ {
            s = $0
            sub(/^.*127\.0\.0\.1:/, "", s)
            sub(/;.*$/, "", s)
            p = s
        }
        in_s && /web-client\./ { target = "web" }
        in_s && /gateway\./ { target = "gw" }
        in_s && /gitea\./ { target = "gitea" }
        in_s && /\}/ {
            if (target == "web") web_p = p
            else if (target == "gw") gw_p = p
            else if (target == "gitea") gitea_p = p
            in_s = 0
        }
        END { printf "%s\t%s\t%s", web_p, gw_p, gitea_p }
    ')
    _cm_web=$(printf '%s' "$_cm_ports" | awk -F '\t' '{print $1}')
    _cm_gw=$(printf '%s' "$_cm_ports" | awk -F '\t' '{print $2}')
    _cm_gitea=$(printf '%s' "$_cm_ports" | awk -F '\t' '{print $3}')
    if [ -z "$_cm_web" ] || [ -z "$_cm_gw" ] || [ -z "$_cm_gitea" ]; then
        skynet_target_fail "${_core_ns}/configmap/local-entry-nginx 缺少完整的三端口转发配置（web=${_cm_web:-缺失}, gateway=${_cm_gw:-缺失}, gitea=${_cm_gitea:-缺失}）"
        return 1
    fi
    if [ "$_env_web" != "$_cm_web" ] || [ "$_env_gw" != "$_cm_gw" ] || [ "$_env_gitea" != "$_cm_gitea" ]; then
        skynet_target_fail "${_core_ns} 中 local-entry 环境变量端口（${_env_web}/${_env_gw}/${_env_gitea}）与 local-entry-nginx ConfigMap 端口（${_cm_web}/${_cm_gw}/${_cm_gitea}）矛盾，已停止操作"
        return 1
    fi

    SKYNET_ENTRY_WEB_PORT=$_env_web
    SKYNET_ENTRY_GATEWAY_PORT=$_env_gw
    SKYNET_ENTRY_GITEA_PORT=$_env_gitea
    return 0
}

# 直接启动（非向导）前核对集群现场与目标模式/Secret/版本一致性。
# 参数：$1=project, $2=core_ns, $3=deploy_mode
skynet_target_check_direct_start() {
    _proj=$1
    _core_ns=$2
    _target_mode=$3

    if [ "${SKYNET_CORE_NS_EXISTS:-0}" != "1" ]; then
        if [ "$_target_mode" = "external-local" ]; then
            skynet_target_fail "首次外部依赖安装（external-local）必须通过 ./server/setup-ui.sh 完成连通性与权限实测，不支持直接启动"
            return 1
        fi
        return 0
    fi

    _read_sec_meta() {
        _sname=$1
        _rc=0
        skynet_target_get_optional -n "$_core_ns" secret "$_sname" -o 'jsonpath={.metadata.resourceVersion}{"\t"}{.data.host}{"\t"}{.data.port}{"\t"}{.data.username}{"\t"}{.data.password}{"\t"}{.data.authdb}{"\t"}{.data.name}{"\t"}{.data.egress_cidrs}{"\t"}{.data.url}{"\t"}{.data.org}{"\t"}{.data.registry_host}{"\t"}{.data.token}' || _rc=$?
        return "$_rc"
    }
    _b64d() {
        [ -n "$1" ] || return 0
        printf '%s' "$1" | base64 -d 2>/dev/null | tr -d '\r\n'
    }

    _has_mongo_sec=0; _mongo_rv=""; _mongo_host=""; _mongo_port=""; _mongo_user=""; _mongo_pass=""; _mongo_authdb=""; _mongo_name=""; _mongo_cidrs=""
    _rc=0
    _read_sec_meta skynet-mongo-config || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        skynet_target_fail "读取 ${_core_ns}/secret/skynet-mongo-config 失败：${SKYNET_LAST_ERR}"
        return 1
    elif [ "$_rc" -eq 0 ]; then
        _has_mongo_sec=1
        _mongo_rv=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $1}')
        _mongo_host=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $2}')")
        _mongo_port=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $3}')")
        _mongo_user=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $4}')")
        _mongo_pass=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $5}')")
        _mongo_authdb=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $6}')")
        _mongo_name=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $7}')")
        _mongo_cidrs=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $8}')")
    fi

    _has_gitea_sec=0; _gitea_rv=""; _gitea_user=""; _gitea_pass=""; _gitea_url=""; _gitea_org=""; _gitea_reg=""; _gitea_tok=""; _gitea_cidrs=""
    _rc=0
    _read_sec_meta skynet-gitea-admin || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        skynet_target_fail "读取 ${_core_ns}/secret/skynet-gitea-admin 失败：${SKYNET_LAST_ERR}"
        return 1
    elif [ "$_rc" -eq 0 ]; then
        _has_gitea_sec=1
        _gitea_rv=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $1}')
        _gitea_user=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $4}')")
        _gitea_pass=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $5}')")
        _gitea_cidrs=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $8}')")
        _gitea_url=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $9}')")
        _gitea_org=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $10}')")
        _gitea_reg=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $11}')")
        _gitea_tok=$(_b64d "$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $12}')")
    fi

    _has_mongo_bak=0; _has_gitea_bak=0
    _rc=0; skynet_target_get_optional -n "$_core_ns" secret skynet-mongo-config-builtin-backup -o name || _rc=$?
    [ "$_rc" -eq 1 ] && { skynet_target_fail "读取 ${_core_ns}/secret/skynet-mongo-config-builtin-backup 失败：${SKYNET_LAST_ERR}"; return 1; }
    [ "$_rc" -eq 0 ] && _has_mongo_bak=1
    _rc=0; skynet_target_get_optional -n "$_core_ns" secret skynet-gitea-admin-builtin-backup -o name || _rc=$?
    [ "$_rc" -eq 1 ] && { skynet_target_fail "读取 ${_core_ns}/secret/skynet-gitea-admin-builtin-backup 失败：${SKYNET_LAST_ERR}"; return 1; }
    [ "$_rc" -eq 0 ] && _has_gitea_bak=1

    skynet_target_list_pvcs() {
        _label_sel=$1
        _p_err=$(mktemp "${TMPDIR:-/tmp}/skynet-pvc-err.XXXXXX")
        _p_out=$(mktemp "${TMPDIR:-/tmp}/skynet-pvc-out.XXXXXX")
        SKYNET_LAST_OUT=""
        SKYNET_LAST_ERR=""
        if skynet_target_kctl -n "$_core_ns" get pvc -l "$_label_sel" -o name >"$_p_out" 2>"$_p_err"; then
            SKYNET_LAST_OUT=$(cat "$_p_out")
            rm -f "$_p_out" "$_p_err"
            return 0
        fi
        SKYNET_LAST_ERR=$(cat "$_p_err")
        rm -f "$_p_out" "$_p_err"
        return 1
    }
    if ! skynet_target_list_pvcs skynet.io/component=mongodb; then
        skynet_target_fail "读取 ${_core_ns} MongoDB PVC 失败：${SKYNET_LAST_ERR}"
        return 1
    fi
    _mongo_pvc=$SKYNET_LAST_OUT
    if ! skynet_target_list_pvcs skynet.io/component=gitea; then
        skynet_target_fail "读取 ${_core_ns} Gitea PVC 失败：${SKYNET_LAST_ERR}"
        return 1
    fi
    _gitea_pvc=$SKYNET_LAST_OUT

    _has_ac=0; _ac_mode=""; _ac_rv=""
    _rc=0
    skynet_target_get_optional -n "$_core_ns" deployment app-center -o 'jsonpath={.spec.template.metadata.annotations.skynet\.io/infra-secret-rv}{"\t"}{range .spec.template.spec.containers[0].env[*]}{.name}{"="}{.value}{";"}{end}' || _rc=$?
    if [ "$_rc" -eq 1 ]; then
        skynet_target_fail "读取 ${_core_ns}/deployment/app-center 失败：${SKYNET_LAST_ERR}"
        return 1
    elif [ "$_rc" -eq 0 ]; then
        _has_ac=1
        _ac_rv=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $1}')
        _ac_envs=$(printf '%s' "$SKYNET_LAST_OUT" | awk -F '\t' '{print $2}')
        _ac_mode=$(printf '%s' "$_ac_envs" | tr ';' '\n' | awk -F '=' '$1 == "DEPLOY_MODE" { print $2; exit }')
    fi

    _has_ab=0; _ab_rv=""
    _rc=0
    skynet_target_get_optional -n "$_core_ns" deployment app-builder -o 'jsonpath={.spec.template.metadata.annotations.skynet\.io/infra-secret-rv}' || _rc=$?
    [ "$_rc" -eq 1 ] && { skynet_target_fail "读取 ${_core_ns}/deployment/app-builder 失败：${SKYNET_LAST_ERR}"; return 1; }
    [ "$_rc" -eq 0 ] && { _has_ab=1; _ab_rv="$SKYNET_LAST_OUT"; }

    _has_gw=0; _gw_rv=""
    _rc=0
    skynet_target_get_optional -n "$_core_ns" deployment gateway -o 'jsonpath={.spec.template.metadata.annotations.skynet\.io/infra-secret-rv}' || _rc=$?
    [ "$_rc" -eq 1 ] && { skynet_target_fail "读取 ${_core_ns}/deployment/gateway 失败：${SKYNET_LAST_ERR}"; return 1; }
    [ "$_rc" -eq 0 ] && { _has_gw=1; _gw_rv="$SKYNET_LAST_OUT"; }

    _has_sts_mongo=0; _has_sts_gitea=0
    _rc=0; skynet_target_get_optional -n "$_core_ns" statefulset mongodb -o name || _rc=$?
    [ "$_rc" -eq 1 ] && { skynet_target_fail "读取 ${_core_ns}/statefulset/mongodb 失败：${SKYNET_LAST_ERR}"; return 1; }
    [ "$_rc" -eq 0 ] && _has_sts_mongo=1
    _rc=0; skynet_target_get_optional -n "$_core_ns" statefulset gitea -o name || _rc=$?
    [ "$_rc" -eq 1 ] && { skynet_target_fail "读取 ${_core_ns}/statefulset/gitea 失败：${SKYNET_LAST_ERR}"; return 1; }
    [ "$_rc" -eq 0 ] && _has_sts_gitea=1

    # 1. 全新内置安装：确认无旧 Secret、无备份、无内置 PVC、无已有核心工作负载。
    if [ "$_has_ac" -eq 0 ] && [ "$_has_ab" -eq 0 ] && [ "$_has_gw" -eq 0 ] && \
       [ "$_has_mongo_sec" -eq 0 ] && [ "$_has_gitea_sec" -eq 0 ] && \
       [ "$_has_mongo_bak" -eq 0 ] && [ "$_has_gitea_bak" -eq 0 ] && \
       [ -z "$_mongo_pvc" ] && [ -z "$_gitea_pvc" ] && \
       [ "$_has_sts_mongo" -eq 0 ] && [ "$_has_sts_gitea" -eq 0 ]; then
        if [ "$_target_mode" = "external-local" ]; then
            skynet_target_fail "首次外部依赖安装（external-local）必须通过 ./server/setup-ui.sh 完成连通性与权限实测，不支持直接启动"
            return 1
        fi
        return 0
    fi

    # 2. 若核心服务不完整但已有 Secret、备份、数据卷或部分工作负载，视为混杂或半写入状态，禁止直接启动。
    if [ "$_has_ac" -eq 0 ] || [ "$_has_ab" -eq 0 ] || [ "$_has_gw" -eq 0 ]; then
        skynet_target_fail "检测到 ${_core_ns} 存在残留配置、备份、数据卷或未完整部署的工作负载（app-center=${_has_ac}, app-builder=${_has_ab}, gateway=${_has_gw}），禁止直接启动；请核查现状或运行 ./server/setup-ui.sh"
        return 1
    fi

    # 3. 已有部署直启：禁止切换部署模式。
    if [ "$_ac_mode" != "$_target_mode" ]; then
        skynet_target_fail "当前集群已部署模式为 ${_ac_mode:-未知}，与本次目标 DEPLOY_MODE=${_target_mode} 不一致；切换依赖模式必须运行 ./server/setup-ui.sh"
        return 1
    fi

    # 4. 校验两份活动 Secret 齐全且目标与模式一致。
    if [ "$_has_mongo_sec" -eq 0 ] || [ "$_has_gitea_sec" -eq 0 ]; then
        skynet_target_fail "${_core_ns} 缺少必需的活动 Secret（skynet-mongo-config=${_has_mongo_sec}, skynet-gitea-admin=${_has_gitea_sec}），禁止直接启动"
        return 1
    fi

    _builtin_mongo="mongodb.${_core_ns}.svc"
    _builtin_gitea="http://gitea.${_core_ns}.svc:3000"
    if [ "$_target_mode" = "local" ]; then
        if [ "$_mongo_host" != "$_builtin_mongo" ] || [ -z "$_mongo_user" ] || [ -z "$_mongo_pass" ]; then
            skynet_target_fail "local 模式下 skynet-mongo-config 目标与内置 MongoDB 不一致或字段不完整（host=${_mongo_host:-空}），请核查或运行 ./server/setup-ui.sh"
            return 1
        fi
        if [ "$_gitea_url" != "$_builtin_gitea" ] || [ -z "$_gitea_user" ] || [ -z "$_gitea_pass" ] || [ -z "$_gitea_org" ] || [ -z "$_gitea_reg" ]; then
            skynet_target_fail "local 模式下 skynet-gitea-admin 目标与内置 Gitea 不一致或字段不完整（url=${_gitea_url:-空}），请核查或运行 ./server/setup-ui.sh"
            return 1
        fi
    else
        if [ -z "$_mongo_host" ] || [ "$_mongo_host" = "$_builtin_mongo" ] || [ -z "$_mongo_user" ] || [ -z "$_mongo_pass" ] || [ -z "$_mongo_authdb" ] || [ -z "$_mongo_name" ]; then
            skynet_target_fail "external-local 模式下 skynet-mongo-config 指向内置库或缺少必要字段（host=${_mongo_host:-空}），请运行 ./server/setup-ui.sh 核验"
            return 1
        fi
        if [ -z "$_gitea_url" ] || [ "$_gitea_url" = "$_builtin_gitea" ] || [ -z "$_gitea_org" ] || [ -z "$_gitea_reg" ]; then
            skynet_target_fail "external-local 模式下 skynet-gitea-admin 指向内置服务或缺少必要字段（url=${_gitea_url:-空}），请运行 ./server/setup-ui.sh 核验"
            return 1
        fi
        if [ -z "$_gitea_tok" ] && { [ -z "$_gitea_user" ] || [ -z "$_gitea_pass" ]; }; then
            skynet_target_fail "external-local 模式下 skynet-gitea-admin 缺少有效的管理员凭据（账号密码或令牌），请运行 ./server/setup-ui.sh 核验"
            return 1
        fi
        if [ -z "$_gitea_cidrs" ] && [ -z "${GITEA_EGRESS_CIDRS:-}" ]; then
            skynet_target_fail "external-local 模式缺少外部 Gitea 出网网段，请运行 ./server/setup-ui.sh 核验"
            return 1
        fi
    fi

    # 5. 对照 app-center、app-builder、gateway 记录的 infra-secret-rv 注解与两份活动 Secret 实际版本。
    _expected_rv="${_mongo_rv}-${_gitea_rv}"
    if [ -z "$_mongo_rv" ] || [ -z "$_gitea_rv" ]; then
        skynet_target_fail "无法读取活动 Secret resourceVersion（mongo=${_mongo_rv:-空}, gitea=${_gitea_rv:-空}）"
        return 1
    fi
    if [ "$_ac_rv" != "$_expected_rv" ] || [ "$_ab_rv" != "$_expected_rv" ] || [ "$_gw_rv" != "$_expected_rv" ]; then
        skynet_target_fail "核心服务记录的 infra-secret-rv（app-center=${_ac_rv:-缺失}, app-builder=${_ab_rv:-缺失}, gateway=${_gw_rv:-缺失}）与当前 Secret 版本（${_expected_rv}）不一致，疑似配置部分写入或已被外部修改；请先核查并通过 ./server/setup-ui.sh 重新验证"
        return 1
    fi

    return 0
}

# 独立 CLI 模式（供安装向导复用）：
#   sh server/deploy/deploy-target.sh --inspect <project> <core_ns> <apps_ns> [kube_context] [bound_cluster_uid]
if [ "${1:-}" = "--inspect" ]; then
    set -eu
    shift
    _proj=${1:-}
    _core_ns=${2:-}
    _apps_ns=${3:-}
    _req_ctx=${4:-}
    _bound_uid=${5:-}
    skynet_target_resolve "$_req_ctx" "$_bound_uid"
    skynet_target_check_namespaces "$_proj" "$_core_ns" "$_apps_ns"
    skynet_target_check_policies "$_proj" "$_core_ns" "$_apps_ns"
    if [ "$SKYNET_CORE_NS_EXISTS" = "1" ]; then
        skynet_target_inspect_local_entry "$_proj" "$_core_ns"
    else
        SKYNET_ENTRY_EXISTS="0"
        SKYNET_ENTRY_UID=""
        SKYNET_ENTRY_RV=""
        SKYNET_ENTRY_GENERATION=""
        SKYNET_ENTRY_IMAGE=""
        SKYNET_ENTRY_PROJECT_LABEL=""
        SKYNET_ENTRY_REPLICAS="0"
        SKYNET_ENTRY_READY_REPLICAS="0"
        SKYNET_ENTRY_WEB_PORT=""
        SKYNET_ENTRY_GATEWAY_PORT=""
        SKYNET_ENTRY_GITEA_PORT=""
        SKYNET_ENTRY_CM_RV=""
    fi
    printf 'RESOLVED_CONTEXT\t%s\n' "$SKYNET_RESOLVED_CONTEXT"
    printf 'CONTEXT_EXPLICIT\t%s\n' "$SKYNET_CONTEXT_EXPLICIT"
    printf 'CLUSTER_NAME\t%s\n' "$SKYNET_CLUSTER_NAME"
    printf 'CLUSTER_SERVER\t%s\n' "$SKYNET_CLUSTER_SERVER"
    printf 'CLUSTER_UID\t%s\n' "$SKYNET_CLUSTER_UID"
    printf 'CORE_NS_EXISTS\t%s\n' "$SKYNET_CORE_NS_EXISTS"
    printf 'CORE_NS_UID\t%s\n' "$SKYNET_CORE_NS_UID"
    printf 'APPS_NS_EXISTS\t%s\n' "$SKYNET_APPS_NS_EXISTS"
    printf 'APPS_NS_UID\t%s\n' "$SKYNET_APPS_NS_UID"
    printf 'POLICIES_STATE\t%s\n' "$SKYNET_POLICIES_STATE"
    printf 'ENTRY_EXISTS\t%s\n' "$SKYNET_ENTRY_EXISTS"
    printf 'ENTRY_UID\t%s\n' "$SKYNET_ENTRY_UID"
    printf 'ENTRY_RV\t%s\n' "$SKYNET_ENTRY_RV"
    printf 'ENTRY_GENERATION\t%s\n' "$SKYNET_ENTRY_GENERATION"
    printf 'ENTRY_IMAGE\t%s\n' "$SKYNET_ENTRY_IMAGE"
    printf 'ENTRY_PROJECT_LABEL\t%s\n' "$SKYNET_ENTRY_PROJECT_LABEL"
    printf 'ENTRY_REPLICAS\t%s\n' "$SKYNET_ENTRY_REPLICAS"
    printf 'ENTRY_READY_REPLICAS\t%s\n' "$SKYNET_ENTRY_READY_REPLICAS"
    printf 'ENTRY_WEB_PORT\t%s\n' "$SKYNET_ENTRY_WEB_PORT"
    printf 'ENTRY_GATEWAY_PORT\t%s\n' "$SKYNET_ENTRY_GATEWAY_PORT"
    printf 'ENTRY_GITEA_PORT\t%s\n' "$SKYNET_ENTRY_GITEA_PORT"
    printf 'ENTRY_CM_RV\t%s\n' "$SKYNET_ENTRY_CM_RV"
fi
