#!/bin/sh
# 盘点只读。显式指定项目后按依赖顺序回收 K8s 命名空间、集群级 VAP 及本地测试镜像，绝不触碰日常部署。
set -eu
cd "$(dirname "$0")/../../.."
export LC_ALL=C

kctl() {
    if [ -n "${KUBE_CONTEXT:-}" ]; then
        kubectl --context "$KUBE_CONTEXT" "$@"
    else
        kubectl "$@"
    fi
}

project=${1:-}
case "$project" in
    '') ;;
    skynet-test-?*) case "$project" in *[!a-z0-9-]*) echo '测试项目名无效' >&2; exit 2 ;; esac ;;
    *) echo '只允许回收 skynet-test- 开头的测试项目' >&2; exit 2 ;;
esac

daily=$(APP_PROJECT= SKYNET_PROJECT= sh server/deploy/project-name.sh)
if [ -n "$project" ] && [ "$project" = "$daily" ]; then
    echo '与日常部署重叠，拒绝回收' >&2
    exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

inventory() {
    : > "$tmp/raw"
    # 1. K8s 命名空间与集群级 VAP / Binding
    if command -v kubectl >/dev/null 2>&1; then
        kctl get namespaces -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.labels.skynet\.io/project}{"\n"}{end}' 2>/dev/null \
            | awk -F '\t' '$1 ~ /^skynet-test-.*-(core|apps)$/ || $2 ~ /^skynet-test-/ {
                owner = ($2 != "" ? $2 : $1); sub(/-(core|apps)$/, "", owner);
                print owner "\tk8s-ns\t" $1
            }' >> "$tmp/raw" || true
        kctl get validatingadmissionpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.labels.skynet\.io/project}{"\n"}{end}' 2>/dev/null \
            | awk -F '\t' '$1 ~ /^skynet-test-/ || $2 ~ /^skynet-test-/ {
                owner = ($2 != "" ? $2 : $1); sub(/-sandbox-(exec-)?guard$/, "", owner);
                print owner "\tk8s-vap\t" $1
            }' >> "$tmp/raw" || true
        kctl get validatingadmissionpolicybinding -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.labels.skynet\.io/project}{"\n"}{end}' 2>/dev/null \
            | awk -F '\t' '$1 ~ /^skynet-test-/ || $2 ~ /^skynet-test-/ {
                owner = ($2 != "" ? $2 : $1); sub(/-sandbox-(exec-)?guard$/, "", owner);
                print owner "\tk8s-vapb\t" $1
            }' >> "$tmp/raw" || true
    fi
    # 2. Docker 测试容器、卷与本地构建测试镜像标签
    if command -v docker >/dev/null 2>&1; then
        docker ps -a --no-trunc --format '{{printf "%s\t%s\t%s" .ID (.Label "io.skynet.test-project") (.Label "io.skynet.project")}}' 2>/dev/null \
            | awk -F '\t' '{
                owner = ($2 ~ /^skynet-test-/ ? $2 : ($3 ~ /^skynet-test-/ ? $3 : ""));
                if (owner != "") print owner "\tdocker-container\t" $1
            }' >> "$tmp/raw" || true
        docker volume ls --format '{{printf "%s\t%s\t%s" .Name (.Label "io.skynet.test-project") (.Label "io.skynet.project")}}' 2>/dev/null \
            | awk -F '\t' '{
                owner = ($2 ~ /^skynet-test-/ ? $2 : ($3 ~ /^skynet-test-/ ? $3 : ""));
                if (owner != "") print owner "\tdocker-volume\t" $1
            }' >> "$tmp/raw" || true
        docker image ls --format '{{printf "%s:%s" .Repository .Tag}}' 2>/dev/null \
            | awk '{
                ref = $0;
                base = ref;
                slash = index(base, "/");
                if (slash > 0) base = substr(base, slash + 1);
                if (base ~ /^skynet-test-/) {
                    owner = base;
                    sub(/-(agent|agent-workspace|agent-browser|echo|echo-opt|sandbox-manager|sdk-runtime):.*$/, "", owner);
                    if (owner ~ /^skynet-test-[a-z0-9-]+$/) print owner "\tdocker-image\t" ref;
                }
            }' >> "$tmp/raw" || true
    fi
    sort -u "$tmp/raw" > "$tmp/inventory"
}

inventory
if [ -z "$project" ]; then
    if [ ! -s "$tmp/inventory" ]; then echo '没有测试残留'; exit 0; fi
    awk -F '\t' -v daily="$daily" '{
        seen[$1]=1
        count[$1,$2]++
    } END {
        for (p in seen) printf "%s k8s_ns=%d k8s_vap=%d docker_ctr=%d docker_vol=%d docker_img=%d%s\n",
            p, count[p,"k8s-ns"]+0, count[p,"k8s-vap"]+count[p,"k8s-vapb"]+0,
            count[p,"docker-container"]+0, count[p,"docker-volume"]+0, count[p,"docker-image"]+0,
            (p == daily ? " 日常部署，不可回收" : "")
    }' "$tmp/inventory" | sort
    exit 0
fi

if ! awk -F '\t' -v owner="$project" '$1 == owner {found=1} END {exit !found}' "$tmp/inventory"; then
    echo "没有属于 $project 的资源"
    exit 0
fi

awk -F '\t' -v owner="$project" '$1 == owner && $2 == "k8s-vapb" {print $3}' "$tmp/inventory" \
    | while IFS= read -r name; do kctl delete validatingadmissionpolicybinding "$name" --ignore-not-found >/dev/null; done
awk -F '\t' -v owner="$project" '$1 == owner && $2 == "k8s-vap" {print $3}' "$tmp/inventory" \
    | while IFS= read -r name; do kctl delete validatingadmissionpolicy "$name" --ignore-not-found >/dev/null; done
awk -F '\t' -v owner="$project" '$1 == owner && $2 == "k8s-ns" {print $3}' "$tmp/inventory" \
    | while IFS= read -r ns; do kctl delete namespace "$ns" --ignore-not-found --wait=true >/dev/null; done
awk -F '\t' -v owner="$project" '$1 == owner && $2 == "docker-container" {print $3}' "$tmp/inventory" \
    | while IFS= read -r id; do docker rm -fv "$id" >/dev/null 2>&1 || true; done
awk -F '\t' -v owner="$project" '$1 == owner && $2 == "docker-volume" {print $3}' "$tmp/inventory" \
    | while IFS= read -r v; do docker volume rm "$v" >/dev/null 2>&1 || true; done
awk -F '\t' -v owner="$project" '$1 == owner && $2 == "docker-image" {print $3}' "$tmp/inventory" \
    | while IFS= read -r img; do docker image rm "$img" >/dev/null 2>&1 || true; done

inventory
awk -F '\t' -v owner="$project" '$1 == owner {print "仍有测试资源", $2, $3; failed=1} END {exit failed}' "$tmp/inventory" >&2
