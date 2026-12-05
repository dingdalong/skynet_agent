#!/bin/sh
set -eu
umask 077
action=$1
case "$action" in
    package)
        printf '{"value":{"image_id":"fixture"}}\n' > "$5"
        exit 0 ;;
    package-cleanup)
        printf '{"value":{}}\n' > "$5"
        exit 0 ;;
esac
app=$2
case "$app" in
    agent|echo) ;;
    *) echo "不支持的测试应用: $app" >&2; exit 2 ;;
esac
state="$FIXTURE_DIR/native-container-$app"
exit_file="$FIXTURE_DIR/exit-$app"
pid=
key=
if [ -f "$state" ]; then read -r pid key < "$state"; fi
running() { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; }
case "$action" in
    start)
        database=$(cat)
        if ! running; then
            key=$(openssl rand -hex 32)
            rm -f "$exit_file" "$state"
            if [ "$app" = agent ]; then
                app_dir="$FIXTURE_DIR/server/agent"
                schema="agent/schema.proto"
                log_file="$FIXTURE_DIR/app.log"
            else
                app_dir="$FIXTURE_DIR/server/echo"
                schema="echo.proto"
                log_file="$FIXTURE_DIR/echo.log"
            fi
            ctrl_dir="$FIXTURE_DIR/ctrl-$app"
            mkdir -p "$ctrl_dir"
            (
                cd "$app_dir"
                unset MONGO_ROOT_PASSWORD
                export NODE_CONTROL_DIR="$ctrl_dir" SKYNET_CFG_OVERRIDE="tests/fixtures/config.lua"
                export APP_DATABASE_CONFIG="$database" APP_ID="$app" APP_SCHEMA="$schema" APP_REGISTRATION_KEY="$key"
                status=0
                ../server_template/3rd/skynet/skynet etc/config </dev/null >>"$log_file" 2>&1 &
                child=$!
                printf '%s %s\n' "$child" "$key" > "$state.tmp"
                mv "$state.tmp" "$state"
                wait "$child" || status=$?
                printf '%s\n' "$status" > "$exit_file.tmp"
                mv "$exit_file.tmp" "$exit_file"
            ) </dev/null >/dev/null 2>&1 &
            attempt=0
            while [ ! -f "$state" ]; do
                attempt=$((attempt + 1))
                [ "$attempt" -lt 100 ] || { echo "等待应用启动状态超时 app=$app" >&2; exit 1; }
                sleep 0.05
            done
        fi
        exit 0 ;;
    wait|stop)
        if [ "$action" = stop ] && running; then kill -TERM "$pid"; fi
        attempt=0
        while running; do
            attempt=$((attempt + 1))
            [ "$attempt" -lt 200 ] || { echo "等待应用退出超时 app=$app pid=$pid" >&2; exit 1; }
            sleep 0.1
        done
        if [ "$action" = wait ]; then
            attempt=0
            while [ ! -f "$exit_file" ]; do
                attempt=$((attempt + 1))
                [ "$attempt" -lt 50 ] || { echo "等待应用退出码超时 app=$app" >&2; exit 1; }
                sleep 0.05
            done
            code=$(cat "$exit_file")
            if [ "$code" -ne 0 ]; then
                echo "应用未以退出码 0 退出 app=$app code=$code" >&2
                exit 1
            fi
        fi
        rm -f "$state" ;;
    inspect|retain|remove) ;;
    *) exit 2 ;;
esac
exit_code=0
if [ -f "$exit_file" ]; then exit_code=$(cat "$exit_file"); fi
if running; then
    printf '{"key":"%s","running":true,"exit_code":0,"image_id":"fixture"}\n' "$key"
else
    printf '{"running":false,"exit_code":%s,"image_id":"fixture"}\n' "$exit_code"
fi
