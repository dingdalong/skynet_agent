#!/bin/sh
set -eu
umask 077
FIXTURE_DIR=$(CDPATH= cd -P "$(dirname "$0")/../../.." && pwd)
req_file=$1
res_file=$2

parsed=$(../skynet_base/bin/lua - "$req_file" <<'LUA'
package.cpath = "./luaclib/?.so;../skynet_base/luaclib/?.so;" .. package.cpath
local json = require("cjson")
local path = arg[1]
local cleanup <close> = setmetatable({}, { __close = function() os.remove(path) end })
local file <close> = assert(io.open(path, "rb"))
local raw = assert(file:read("a"))
local req = json.decode(raw)
local function quote(value)
    return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end
print("action=" .. quote(req.action or ""))
print("app=" .. quote(req.app_id or ""))
print("wait_exit=" .. (req.wait_exit and "1" or "0"))
print("registration_key=" .. quote(req.registration_key or ""))
if type(req.deploy) == "table" and type(req.deploy.schema) == "string" then
    print("deploy_schema=" .. quote(req.deploy.schema))
else
    print("deploy_schema=''")
end
if type(req.database) == "table" then
    print("database=" .. quote(json.encode(req.database)))
else
    print("database=''")
end
if type(req.app_env) == "table" then
    for key, value in pairs(req.app_env) do
        assert(type(key) == "string" and key:match("^[A-Z_][A-Z0-9_]*$"))
        print("export " .. key .. "=" .. quote(value))
    end
end
LUA
)
eval "$parsed"

case "$action" in
    package)
        if [ "$app" = agent ]; then
            pkg_schema="agent/schema.proto"
        else
            pkg_schema="echo.proto"
        fi
        printf '{"value":{"image_id":"fixture","deploy":{"schema_version":1,"schema":"%s","memory_mib":512,"egress":false,"settings":[]}}}\n' "$pkg_schema" > "$res_file"
        exit 0 ;;
    package-cleanup)
        printf '{"value":{}}\n' > "$res_file"
        exit 0 ;;
esac

case "$app" in
    agent|echo) ;;
    *)
        printf '{"error":"不支持的测试应用"}\n' > "$res_file"
        exit 0 ;;
esac

state="$FIXTURE_DIR/native-container-$app"
exit_file="$FIXTURE_DIR/exit-$app"
pid=
if [ -f "$state" ]; then read -r pid _ < "$state"; fi
running() { [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; }
warning=

case "$action" in
    start)
        if ! running; then
            key=$registration_key
            rm -f "$exit_file" "$state"
            if [ "$app" = agent ]; then
                app_dir="$FIXTURE_DIR/server/agent"
                schema="${deploy_schema:-agent/schema.proto}"
                log_file="$FIXTURE_DIR/app.log"
                if [ -f "$FIXTURE_DIR/agent-override.lua" ]; then
                    cfg_override="$FIXTURE_DIR/agent-override.lua"
                else
                    cfg_override="tests/fixtures/config.lua"
                fi
            else
                app_dir="$FIXTURE_DIR/server/echo"
                schema="${deploy_schema:-echo.proto}"
                log_file="$FIXTURE_DIR/echo.log"
                cfg_override="tests/fixtures/config.lua"
            fi
            ctrl_dir="$FIXTURE_DIR/ctrl-$app"
            mkdir -p "$ctrl_dir"
            # 脱离 process_launcher 进程组，模拟容器在后台独立存活。
            setsid sh -c '
                cd "$1"
                unset MONGO_ROOT_PASSWORD MONGO_ROOT_PASSWORD_FILE MONGO_CONFIG_DIR
                export NODE_CONTROL_DIR="$2" SKYNET_CFG_OVERRIDE="${10}" CLUSTER_BIND_HOST=127.0.0.1
                export APP_DATABASE_CONFIG="$3" APP_ID="$4" APP_SCHEMA="$5" APP_REGISTRATION_KEY="$6"
                status=0
                ../skynet_base/3rd/skynet/skynet etc/config </dev/null >>"$7" 2>&1 &
                child=$!
                printf "%s\n" "$child" > "$8.tmp"
                mv "$8.tmp" "$8"
                wait "$child" || status=$?
                printf "%s\n" "$status" > "$9.tmp"
                mv "$9.tmp" "$9"
            ' _ "$app_dir" "$ctrl_dir" "$database" "$app" "$schema" "$key" "$log_file" "$state" "$exit_file" "$cfg_override" \
                </dev/null >/dev/null 2>&1 &
            attempt=0
            while [ ! -f "$state" ]; do
                attempt=$((attempt + 1))
                [ "$attempt" -lt 100 ] || { printf '{"error":"等待应用启动状态超时"}\n' > "$res_file"; exit 0; }
                sleep 0.05
            done
        fi
        printf '{"value":{"host":"127.0.0.1"}}\n' > "$res_file"
        exit 0 ;;
    stop|remove)
        if [ "$wait_exit" -eq 1 ]; then
            attempt=0
            while running && [ "$attempt" -lt 150 ]; do
                attempt=$((attempt + 1))
                sleep 0.1
            done
            if running; then
                warning="等待应用退出超时，改用强制停止"
                kill -TERM "$pid" 2>/dev/null || true
            fi
        elif running; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
        attempt=0
        while running; do
            attempt=$((attempt + 1))
            [ "$attempt" -lt 200 ] || { printf '{"error":"等待应用退出超时"}\n' > "$res_file"; exit 0; }
            sleep 0.1
        done
        if [ "$wait_exit" -eq 1 ]; then
            attempt=0
            while [ ! -f "$exit_file" ] && [ "$attempt" -lt 50 ]; do
                attempt=$((attempt + 1))
                sleep 0.05
            done
            if [ -f "$exit_file" ]; then
                code=$(cat "$exit_file")
                if [ "$code" -ne 0 ] && [ -z "$warning" ]; then
                    warning="应用非正常退出 code=$code"
                fi
            fi
        fi
        rm -f "$state"
        if [ -n "$warning" ]; then
            printf '{"value":{"exit_code":0},"warning":"%s"}\n' "$warning" > "$res_file"
        else
            printf '{"value":{"exit_code":0}}\n' > "$res_file"
        fi
        exit 0 ;;
    inspect)
        if running; then
            printf '{"value":{"running":true}}\n' > "$res_file"
        else
            printf '{"value":{"running":false}}\n' > "$res_file"
        fi
        exit 0 ;;
    retain)
        printf '{"value":{"exit_code":0}}\n' > "$res_file"
        exit 0 ;;
    *)
        printf '{"error":"未知容器操作"}\n' > "$res_file"
        exit 0 ;;
esac
