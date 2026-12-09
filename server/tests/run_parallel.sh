#!/bin/sh
set -eu

# 并发运行多个具名任务（参数格式：name=command），各自独立写日志，
# 避免并发输出交错，任一任务失败时完整输出对应日志并返回非零。

if [ "$#" -eq 0 ]; then
    echo "用法: run_parallel.sh 'name=command' ..." >&2
    exit 2
fi

tmp_dir=$(mktemp -d)
pids=""

kill_children() {
    for pid in $pids; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    for pid in $pids; do
        wait "$pid" 2>/dev/null || true
    done
}

cleanup() {
    rm -rf "$tmp_dir"
}
trap cleanup EXIT
trap 'kill_children; exit 130' INT
trap 'kill_children; exit 143' TERM

index=0
for spec in "$@"; do
    index=$((index + 1))
    name=${spec%%=*}
    cmd=${spec#*=}
    log_file="$tmp_dir/$index.log"
    printf '%s\n' "$name" >"$tmp_dir/$index.name"
    sh -ec "$cmd" >"$log_file" 2>&1 &
    pid=$!
    printf '%s\n' "$pid" >"$tmp_dir/$index.pid"
    pids="$pids $pid"
done

failed=0
i=1
while [ "$i" -le "$index" ]; do
    name=$(cat "$tmp_dir/$i.name")
    pid=$(cat "$tmp_dir/$i.pid")
    log_file="$tmp_dir/$i.log"
    status=0
    wait "$pid" || status=$?
    if [ "$status" -ne 0 ]; then
        failed=1
        printf '=== [FAIL] %s (exit=%d) ===\n' "$name" "$status" >&2
        cat "$log_file" >&2
    else
        printf '=== [PASS] %s ===\n' "$name"
        cat "$log_file"
    fi
    i=$((i + 1))
done

exit "$failed"
