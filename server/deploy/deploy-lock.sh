#!/bin/sh
# 同宿主机按规范项目名共享的原子部署互斥锁（供 setup-ui.sh 与 start.sh 共用）。
# - 使用 POSIX 原子 mkdir 创建锁目录，并在目录内写入 owner.info 记录所有者、目标与随机令牌；
# - 冲突时输出持有者与人工核查命令后立即失败，绝不自动抢锁；
# - 向导拉起的子进程 start.sh 通过校验匹配令牌复用父进程所有权，且退出时不释放父锁。

skynet_deploy_lock_dir() {
    _proj=$1
    if [ -n "${SKYNET_DEPLOY_LOCK_DIR:-}" ]; then
        _base="${SKYNET_DEPLOY_LOCK_DIR%/}"
    else
        _uid=$(id -u 2>/dev/null || echo 0)
        _base="/tmp/skynet-deploy-locks-${_uid}"
    fi
    printf '%s/skynet-deploy-lock-%s.lock' "$_base" "$_proj"
}

skynet_deploy_lock_read_field() {
    _file=$1
    _key=$2
    [ -f "$_file" ] || return 0
    awk -v k="$_key" '
        index($0, k "=") == 1 {
            print substr($0, length(k) + 2)
            exit
        }
    ' "$_file" 2>/dev/null || true
}

skynet_deploy_lock_acquire() {
    _proj=$1
    _owner=${2:-start.sh}
    _core_ns=${3:-${_proj}-core}
    _apps_ns=${4:-${_proj}-apps}
    _ctx=${5:-}
    _web_port=${6:-}

    if [ -z "$_proj" ]; then
        echo "获取部署互斥锁失败：缺少规范项目名" >&2
        return 1
    fi

    _lock_dir=$(skynet_deploy_lock_dir "$_proj")
    _info_file="${_lock_dir}/owner.info"
    _token_file="${_lock_dir}/owner.token"
    SKYNET_LOCK_OWNED=0
    SKYNET_LOCK_REUSED=0
    SKYNET_LOCK_PATH="$_lock_dir"

    # 若由向导拉起并传入所有权令牌，必须核对锁目录存在且令牌与项目精确匹配，绝不允许伪造跳过。
    if [ -n "${SKYNET_DEPLOY_LOCK_TOKEN:-}" ]; then
        if [ ! -d "$_lock_dir" ] || [ ! -f "$_info_file" ] || [ ! -f "$_token_file" ]; then
            echo "部署互斥锁校验失败：父进程声明的锁目录不存在或元数据不完整（${_lock_dir}）" >&2
            return 1
        fi
        _stored_token=$(cat "$_token_file" 2>/dev/null | tr -d '\r\n' || true)
        _stored_proj=$(skynet_deploy_lock_read_field "$_info_file" "PROJECT")
        if [ -z "$_stored_token" ] || [ "$_stored_token" != "$SKYNET_DEPLOY_LOCK_TOKEN" ] || [ "$_stored_proj" != "$_proj" ]; then
            echo "部署互斥锁所有权校验失败：项目 ${_proj} 的互斥锁令牌不匹配（${_lock_dir}）" >&2
            return 1
        fi
        SKYNET_LOCK_REUSED=1
        export SKYNET_LOCK_OWNED SKYNET_LOCK_REUSED SKYNET_LOCK_PATH
        return 0
    fi

    _lock_parent=$(dirname "$_lock_dir")
    if ! mkdir -p "$_lock_parent" 2>/dev/null; then
        echo "无法创建部署互斥锁目录父路径：${_lock_parent}" >&2
        return 1
    fi
    chmod 700 "$_lock_parent" 2>/dev/null || true

    if mkdir "$_lock_dir" 2>/dev/null; then
        chmod 700 "$_lock_dir" 2>/dev/null || true
        if command -v openssl >/dev/null 2>&1; then
            _tok=$(openssl rand -hex 16)
        elif command -v node >/dev/null 2>&1; then
            _tok=$(node -e 'console.log(require("node:crypto").randomBytes(16).toString("hex"))')
        else
            _tok="pid-$$-$(date +%s)"
        fi
        _owner_pid="${SKYNET_DEPLOY_LOCK_OWNER_PID:-$$}"
        _started=$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date)
        _tok_tmp="${_token_file}.tmp.$$"
        printf '%s\n' "$_tok" >"$_tok_tmp"
        chmod 600 "$_tok_tmp" 2>/dev/null || true
        mv "$_tok_tmp" "$_token_file"
        _tmp="${_info_file}.tmp.$$"
        {
            printf 'PID=%s\n' "$_owner_pid"
            printf 'OWNER=%s\n' "$_owner"
            printf 'PROJECT=%s\n' "$_proj"
            printf 'CORE_NS=%s\n' "$_core_ns"
            printf 'APPS_NS=%s\n' "$_apps_ns"
            printf 'KUBE_CONTEXT=%s\n' "$_ctx"
            printf 'WEB_PORT=%s\n' "$_web_port"
            printf 'STARTED_AT=%s\n' "$_started"
        } >"$_tmp"
        chmod 600 "$_tmp" 2>/dev/null || true
        mv "$_tmp" "$_info_file"
        SKYNET_LOCK_OWNED=1
        SKYNET_LOCK_TOKEN="$_tok"
        export SKYNET_LOCK_OWNED SKYNET_LOCK_REUSED SKYNET_LOCK_PATH SKYNET_LOCK_TOKEN
        return 0
    fi

    # 锁已被占用：输出持有者与核查步骤，不自动抢锁。
    _holder_pid=$(skynet_deploy_lock_read_field "$_info_file" "PID")
    _holder_owner=$(skynet_deploy_lock_read_field "$_info_file" "OWNER")
    _holder_core=$(skynet_deploy_lock_read_field "$_info_file" "CORE_NS")
    _holder_ctx=$(skynet_deploy_lock_read_field "$_info_file" "KUBE_CONTEXT")
    _holder_port=$(skynet_deploy_lock_read_field "$_info_file" "WEB_PORT")
    _holder_at=$(skynet_deploy_lock_read_field "$_info_file" "STARTED_AT")
    cat >&2 <<MSG
项目 ${_proj} 当前已有部署或安装向导正在运行，已拒绝并发启动（不会自动抢锁）。
  锁目录：${_lock_dir}
  持有者：${_holder_owner:-未知}（PID=${_holder_pid:-未知}，启动时间=${_holder_at:-未知}）
  目标：core=${_holder_core:-未知} context=${_holder_ctx:-默认} web_port=${_holder_port:-未知}
如需核实进程是否仍在运行，请执行：
  ps -p "${_holder_pid:-0}" -o pid,ppid,command 2>/dev/null || true
  cat "${_info_file}" 2>/dev/null || true
若确认原进程已异常中止且无残留任务，可手动清理锁目录后重试：
  rm -rf "${_lock_dir}"
MSG
    return 1
}

skynet_deploy_lock_release() {
    if [ "${SKYNET_LOCK_OWNED:-0}" != "1" ]; then
        return 0
    fi
    _lock_dir="${SKYNET_LOCK_PATH:-}"
    _tok="${SKYNET_LOCK_TOKEN:-}"
    if [ -z "$_lock_dir" ] || [ -z "$_tok" ]; then
        SKYNET_LOCK_OWNED=0
        return 0
    fi
    if [ ! -d "$_lock_dir" ]; then
        SKYNET_LOCK_OWNED=0
        return 0
    fi
    _info_file="${_lock_dir}/owner.info"
    _token_file="${_lock_dir}/owner.token"
    _stored_token=$(cat "$_token_file" 2>/dev/null | tr -d '\r\n' || true)
    if [ "$_stored_token" != "$_tok" ]; then
        echo "警告：部署互斥锁（${_lock_dir}）令牌与当前持有者不匹配，已拒绝释放他人锁" >&2
        SKYNET_LOCK_OWNED=0
        return 1
    fi
    rm -f "$_info_file" "$_token_file" "${_info_file}".tmp.* "${_token_file}".tmp.* 2>/dev/null || true
    if ! rmdir "$_lock_dir" 2>/dev/null; then
        if ! rm -rf "$_lock_dir" 2>/dev/null || [ -d "$_lock_dir" ]; then
            echo "警告：释放部署互斥锁目录失败（${_lock_dir}），请人工核查权限后手动清理" >&2
            return 1
        fi
    fi
    SKYNET_LOCK_OWNED=0
    return 0
}

if [ "${1:-}" = "--acquire" ] || [ "${1:-}" = "--release" ]; then
    set -eu
    _cmd=$1
    shift
    case "$_cmd" in
        --acquire)
            skynet_deploy_lock_acquire "$@"
            printf 'LOCK_PATH=%s\nLOCK_TOKEN=%s\n' "$SKYNET_LOCK_PATH" "$SKYNET_LOCK_TOKEN"
            ;;
        --release)
            SKYNET_LOCK_OWNED=1
            SKYNET_LOCK_PATH=${1:-}
            SKYNET_LOCK_TOKEN=${2:-}
            skynet_deploy_lock_release
            ;;
    esac
fi
