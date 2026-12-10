#!/bin/sh
set -eu

# 管理 skynet_agent 服务端第 2 层领域预制环境镜像（继承 skynet_base 并冻结全部外部下载）：
# - platform-build / platform-runtime / platform-dev：随 skynet_base tag + Dockerfile 哈希打标签；
# - k8s-tools / agent-workspace-base / agent-browser-base：仅随 Dockerfile 哈希打标签，底座升级免重建；
# - 支持 ENV_IMAGE_MODE（auto / local / pull / prebuilt）、ENV_IMAGE_REGISTRY 与 OFFLINE=1。

ENV_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -P "$ENV_DIR/../.." && pwd)
BASE_ENV_SCRIPT="$REPO_ROOT/server/skynet_base/deploy/env-images.sh"
DOCKER_BUILD_SCRIPT="$REPO_ROOT/deploy/docker-build.sh"
ALL_TARGETS="platform-build platform-runtime platform-dev k8s-tools agent-workspace-base agent-browser-base"

is_truthy() {
    case "${1:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

trim_trailing_slash() {
    printf '%s' "$1" | sed 's#/*$##'
}

sha256_prefix8() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print substr($1, 1, 8)}'
    else
        shasum -a 256 "$1" | awk '{print substr($1, 1, 8)}'
    fi
}

resolve_state() {
    RAW_MODE="${ENV_IMAGE_MODE:-auto}"
    if is_truthy "${OFFLINE:-0}"; then
        case "$RAW_MODE" in
            ""|auto|prebuilt) RAW_MODE="prebuilt" ;;
            *)
                printf 'OFFLINE=1 与 ENV_IMAGE_MODE=%s 冲突；离线模式仅支持 prebuilt（或留空/auto）\n' "$RAW_MODE" >&2
                exit 2
                ;;
        esac
    fi

    BASE_MODE=$(sh "$BASE_ENV_SCRIPT" mode)
    BASE_TAG=$(sh "$BASE_ENV_SCRIPT" tag)
    BASE_BUILD_IMAGE=$(sh "$BASE_ENV_SCRIPT" image build)
    BASE_RUNTIME_IMAGE=$(sh "$BASE_ENV_SCRIPT" image runtime)
    BASE_DEV_IMAGE=$(sh "$BASE_ENV_SCRIPT" image dev)

    ENV_HASH=$(sha256_prefix8 "$ENV_DIR/Dockerfile")
    ENV_REG=$(trim_trailing_slash "${ENV_IMAGE_REGISTRY:-}")

    case "$RAW_MODE" in
        local)
            ENV_MODE="local"
            ;;
        auto)
            ENV_MODE="auto-cached"
            ;;
        pull)
            if [ -z "$ENV_REG" ]; then
                printf '%s\n' "ENV_IMAGE_MODE=pull 需要同时配置 ENV_IMAGE_REGISTRY" >&2
                exit 2
            fi
            ENV_MODE="pull"
            ;;
        prebuilt)
            ENV_MODE="prebuilt"
            ;;
        *)
            printf '无效的 ENV_IMAGE_MODE：%s（支持 auto / local / pull / prebuilt）\n' "$RAW_MODE" >&2
            exit 2
            ;;
    esac

    if [ -n "$ENV_REG" ]; then
        ENV_PREFIX="${ENV_REG}/"
    else
        ENV_PREFIX=""
    fi
}

target_tag() {
    target=$1
    if [ -n "${ENV_IMAGE_TAG:-}" ]; then
        printf '%s' "$ENV_IMAGE_TAG"
        return 0
    fi
    case "$target" in
        platform-build|platform-runtime|platform-dev)
            if [ "$BASE_MODE" = "local" ]; then
                printf 'local-%s' "$ENV_HASH"
            else
                printf '%s-%s' "$BASE_TAG" "$ENV_HASH"
            fi
            ;;
        k8s-tools|agent-workspace-base|agent-browser-base)
            printf '%s' "$ENV_HASH"
            ;;
        *)
            printf '未知领域环境镜像目标：%s\n' "$target" >&2
            exit 2
            ;;
    esac
}

image_ref() {
    target=$1
    tag=$(target_tag "$target")
    printf '%sskynet-agent-env-%s:%s' "$ENV_PREFIX" "$target" "$tag"
}

image_platform() {
    docker image inspect --format '{{.Os}}/{{.Architecture}}' "$1" 2>/dev/null || true
}

build_target() {
    target=$1
    ref=$2
    case "$target" in
        platform-build)
            sh "$BASE_ENV_SCRIPT" ensure build
            BUILD_NETWORK="" sh "$DOCKER_BUILD_SCRIPT" --load \
                --build-arg "BASE_BUILD_IMAGE=$BASE_BUILD_IMAGE" \
                -f "$ENV_DIR/Dockerfile" --target "$target" -t "$ref" "$ENV_DIR"
            ;;
        platform-runtime)
            sh "$BASE_ENV_SCRIPT" ensure runtime
            BUILD_NETWORK="" sh "$DOCKER_BUILD_SCRIPT" --load \
                --build-arg "BASE_RUNTIME_IMAGE=$BASE_RUNTIME_IMAGE" \
                -f "$ENV_DIR/Dockerfile" --target "$target" -t "$ref" "$ENV_DIR"
            ;;
        platform-dev)
            sh "$BASE_ENV_SCRIPT" ensure dev
            BUILD_NETWORK="" sh "$DOCKER_BUILD_SCRIPT" --load \
                --build-arg "BASE_DEV_IMAGE=$BASE_DEV_IMAGE" \
                -f "$ENV_DIR/Dockerfile" --target "$target" -t "$ref" "$ENV_DIR"
            ;;
        k8s-tools|agent-workspace-base|agent-browser-base)
            BUILD_NETWORK="" sh "$DOCKER_BUILD_SCRIPT" --load \
                -f "$ENV_DIR/Dockerfile" --target "$target" -t "$ref" "$ENV_DIR"
            ;;
        *)
            printf '未知领域环境镜像目标：%s\n' "$target" >&2
            exit 2
            ;;
    esac
}

ensure_target() {
    target=$1
    ref=$(image_ref "$target")
    want_platform="${BUILD_PLATFORM:-}"

    effective_mode="$ENV_MODE"
    case "$target" in
        platform-build|platform-runtime|platform-dev)
            if [ "$ENV_MODE" = "auto-cached" ] && [ "$BASE_MODE" = "local" ]; then
                effective_mode="local"
            fi
            ;;
    esac

    case "$effective_mode" in
        local)
            build_target "$target" "$ref"
            ;;
        auto-cached)
            if docker image inspect "$ref" >/dev/null 2>&1; then
                if [ -z "$want_platform" ] || [ "$(image_platform "$ref")" = "$want_platform" ]; then
                    return 0
                fi
            fi
            if [ -n "$ENV_REG" ]; then
                if [ -n "$want_platform" ]; then
                    docker pull --platform "$want_platform" "$ref"
                else
                    docker pull "$ref"
                fi
            else
                build_target "$target" "$ref"
            fi
            ;;
        pull)
            if ! is_truthy "${ENV_IMAGE_PULL_ALWAYS:-0}" && docker image inspect "$ref" >/dev/null 2>&1; then
                if [ -z "$want_platform" ] || [ "$(image_platform "$ref")" = "$want_platform" ]; then
                    return 0
                fi
            fi
            if [ -n "$want_platform" ]; then
                docker pull --platform "$want_platform" "$ref"
            else
                docker pull "$ref"
            fi
            ;;
        prebuilt)
            if ! docker image inspect "$ref" >/dev/null 2>&1; then
                printf '缺少离线领域环境镜像：%s\n' "$ref" >&2
                printf '%s\n' "请在有网环境执行 make -C server export-env 导出，再在本机执行 make -C server import-env 导入。" >&2
                exit 1
            fi
            if [ -n "$want_platform" ] && [ "$(image_platform "$ref")" != "$want_platform" ]; then
                printf '离线领域环境镜像架构不匹配：%s（需要 %s，当前 %s）\n' \
                    "$ref" "$want_platform" "$(image_platform "$ref")" >&2
                exit 1
            fi
            ;;
    esac
}

subcmd="${1:-}"
[ -n "$subcmd" ] || {
    printf '%s\n' "用法：env-images.sh <resolve|hash|image|all-images|ensure> [...]" >&2
    exit 2
}
shift

case "$subcmd" in
    resolve)
        resolve_state
        printf 'ENV_MODE=%s\n' "$ENV_MODE"
        printf 'ENV_HASH=%s\n' "$ENV_HASH"
        printf 'PLATFORM_ENV_BUILD_IMAGE=%s\n' "$(image_ref platform-build)"
        printf 'PLATFORM_ENV_RUNTIME_IMAGE=%s\n' "$(image_ref platform-runtime)"
        printf 'PLATFORM_ENV_DEV_IMAGE=%s\n' "$(image_ref platform-dev)"
        printf 'PLATFORM_ENV_K8S_TOOLS_IMAGE=%s\n' "$(image_ref k8s-tools)"
        printf 'AGENT_ENV_WORKSPACE_IMAGE=%s\n' "$(image_ref agent-workspace-base)"
        printf 'AGENT_ENV_BROWSER_IMAGE=%s\n' "$(image_ref agent-browser-base)"
        ;;
    hash)
        resolve_state
        printf '%s\n' "$ENV_HASH"
        ;;
    image)
        [ $# -eq 1 ] || { printf '%s\n' "用法：env-images.sh image <target>" >&2; exit 2; }
        resolve_state
        printf '%s\n' "$(image_ref "$1")"
        ;;
    all-images)
        resolve_state
        for target in $ALL_TARGETS; do
            printf '%s\n' "$(image_ref "$target")"
        done
        ;;
    ensure)
        [ $# -ge 1 ] || set -- $ALL_TARGETS
        resolve_state
        for target in "$@"; do
            ensure_target "$target"
        done
        ;;
    *)
        printf '未知子命令：%s\n' "$subcmd" >&2
        exit 2
        ;;
esac
