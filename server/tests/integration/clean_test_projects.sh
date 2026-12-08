#!/bin/sh
# 盘点只读。显式指定项目后按依赖顺序回收，所有阶段共用同一份归属规则。
set -eu
cd "$(dirname "$0")/../../.."
export LC_ALL=C
project=${1:-}
case "$project" in
    '') ;;
    skynet-test-?*) case "$project" in *[!a-z0-9-]*) echo '测试项目名无效' >&2; exit 2 ;; esac ;;
    *) echo '只允许回收 skynet-test- 开头的测试项目' >&2; exit 2 ;;
esac

# 只输出 name，不把包含连接凭据的配置写入临时文件。
daily=$(docker compose config --format json | sed -n 's/^  "name": "\([a-z0-9_-]*\)",*$/\1/p')
[ -n "$daily" ] || { echo '无法确定日常 Compose 项目' >&2; exit 1; }
if [ "$project" = "$daily" ] || [ "$project" = "$daily-app-agent" ] || [ "$project-app-agent" = "$daily" ]; then
    echo '与日常部署重叠，拒绝回收' >&2
    exit 2
fi

tmp=$(mktemp -d)
trap 'rm -f "$tmp/raw" "$tmp/inventory" "$tmp/targets"; rmdir "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

inventory() {
    # 收集命令独立运行，Docker 查询失败时不能把空输出当作清理成功。
    docker ps -a --no-trunc --format '{{printf "container\t%s\t%s\t%s\t%s\t%s\t%s\t%s" .ID .State (.Label "com.docker.compose.project") (.Label "com.docker.compose.oneoff") (.Label "io.skynet.project") (.Label "io.skynet.sandbox-manager") (.Label "io.skynet.test-project")}}' > "$tmp/raw"
    docker network ls --no-trunc --format '{{printf "network\t%s\t%s\t%s" .ID (.Label "com.docker.compose.project") (.Label "io.skynet.project")}}' >> "$tmp/raw"
    docker volume ls --format '{{printf "volume\t%s\t%s\t%s" .Name (.Label "com.docker.compose.project") (.Label "io.skynet.project")}}' >> "$tmp/raw"
    docker image ls --format '{{printf "image\t%s:%s" .Repository .Tag}}' >> "$tmp/raw"

    awk -F '\t' '
        function emit(owner, phase) {
            # 同一容器的多个归属标签指向同一项目时只记一次。
            if (owner ~ /^skynet-test-[a-z0-9-]+$/ && !seen[owner, $2]++)
                print owner, phase, $2, ($1 == "container" && $3 == "running" ? 1 : 0)
        }
        function compose_owner(name) { sub(/-app-agent$/, "", name); return name }
        $1 == "container" {
            emit(compose_owner($4), ($4 ~ /-app-agent$/ ? (tolower($5) == "true" ? "business" : "stack") : "platform"))
            # 工作容器、业务容器和夹具也可能由 Docker 直接创建。
            for (i = 6; i <= 8; i++) if ($i != compose_owner($4)) emit($i, "business")
        }
        $1 == "network" || $1 == "volume" {
            if ($3 != "") emit(compose_owner($3), $1)
            if ($4 != "") emit($4, $1)
            else if ($3 == "" && $1 == "volume" && ($2 ~ /_agent-work$/ || $2 ~ /_vol_[a-z0-9-]+$/)) {
                owner = $2
                sub(/(_agent-work|_vol_[a-z0-9-]+)$/, "", owner)
                emit(owner, "volume")
            }
        }
        $1 == "image" {
            # Compose 服务、构建脚本与客户端包夹具、App Center 的批准引用（含沙盒镜像）。
            owner = $2
            if (sub(/-(app-center|gateway|sandbox-manager|web-client):latest$/, "", owner) ||
                sub(/-(agent-workspace|agent-browser):local$/, "", owner) ||
                sub(/-app-[a-z0-9-]+-sb-[a-z0-9_-]+:approved$/, "", owner) ||
                sub(/-app-(agent|echo):approved$/, "", owner) ||
                sub(/-(agent|echo):test$/, "", owner) ||
                sub(/-echo:(previous|client-[A-Za-z0-9_.-]+)$/, "", owner)) emit(owner, "image")
        }
    ' "$tmp/raw" > "$tmp/inventory"
}

inventory
if [ -z "$project" ]; then
    if [ ! -s "$tmp/inventory" ]; then echo '没有测试残留'; exit 0; fi
    awk -v daily="$daily" '{
        seen[$1]=1
        if ($2 == "platform" || $2 == "stack" || $2 == "business") { containers[$1]++; running[$1]+=$4 }
        else count[$1,$2]++
    } END {
        for (p in seen) printf "%s 容器=%d 运行中=%d 网络=%d 卷=%d 镜像引用=%d%s\n",
            p, containers[p], running[p], count[p,"network"], count[p,"volume"], count[p,"image"],
            (p == daily || p == daily "-app-agent" || p "-app-agent" == daily ? " 日常部署，不可回收" : "")
    }' "$tmp/inventory" | sort
    exit 0
fi

targets() { awk -v owner="$project" -v phase="$1" '$1 == owner && $2 == phase {print $3}' "$tmp/inventory" > "$tmp/targets"; }
remove_phase() {
    targets "$1"
    while IFS= read -r id; do
        case "$1" in
            platform|stack|business) docker rm -fv "$id" ;;
            network) docker network rm "$id" ;;
            volume) docker volume rm "$id" ;;
            image) docker image rm "$id" ;;
        esac
    done < "$tmp/targets"
}
if ! awk -v owner="$project" '$1 == owner {found=1} END {exit !found}' "$tmp/inventory"; then
    echo "没有属于 $project 的资源"
    exit 0
fi
for phase in platform stack business; do
    remove_phase "$phase"
    inventory
done
for phase in platform stack business; do remove_phase "$phase"; done
inventory
awk -v owner="$project" '$1 == owner && $2 ~ /^(platform|stack|business)$/ {print "仍有容器", $3; failed=1} END {exit failed}' "$tmp/inventory" >&2
for phase in network volume image; do remove_phase "$phase"; done
inventory
awk -v owner="$project" '$1 == owner {print "仍有测试资源", $2, $3; failed=1} END {exit failed}' "$tmp/inventory" >&2
