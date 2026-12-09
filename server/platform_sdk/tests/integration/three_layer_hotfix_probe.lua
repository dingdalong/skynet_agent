local skynet = require("skynet")
local support = require("testkit.support")
local stdlib = require("posix.stdlib")

local function replace(source, needle, value)
    local first, last = source:find(needle, 1, true)
    assert(first, "找不到测试修改入口: " .. needle)
    return source:sub(1, first - 1) .. value .. source:sub(last + 1)
end

skynet.start(function()
    local ok, failure = xpcall(function()
        local platform_root = assert(os.getenv("THREE_LAYER_PLATFORM_ROOT"))
        local control_dir = assert(os.getenv("THREE_LAYER_CONTROL_DIR"))
        local port = assert(tonumber(os.getenv("THREE_LAYER_CONTROL_PORT")))
        assert(stdlib.realpath(platform_root) ~= stdlib.realpath("."),
            "三层热修测试只能修改隔离副本")

        local function send_hotfix(rel_paths)
            local token = "three-layer-1"
            local result_path = control_dir .. "/skynet-hotfix-result"
            os.remove(result_path)
            local lines = { token }
            for _, rel in ipairs(rel_paths) do lines[#lines + 1] = rel end
            support.write(control_dir .. "/skynet-hotfix.tmp", table.concat(lines, "\n") .. "\n")
            assert(os.rename(control_dir .. "/skynet-hotfix.tmp", control_dir .. "/skynet-hotfix"))
            local content
            support.until_true(function()
                local handle = io.open(result_path, "rb")
                if not handle then return false end
                local body = handle:read("a") or ""
                handle:close()
                if body:match("^([^\r\n]+)") == token then
                    content = body
                    return true
                end
                return false
            end, "等待三层热修结果文件超时")
            os.remove(result_path)
            local _, status, summary = content:match("^([^\r\n]+)\n([^\r\n]+)\n([^\r\n]*)")
            return status, summary
        end

        support.contains(support.console(port, 'call .layer_worker_1 "tag"'), "PLAT_V1")
        local mod_abs = platform_root .. "/src/lualib/platform/test_tag.lua"
        local mod_rel = "../platform_sdk/src/lualib/platform/test_tag.lua"
        local src = support.read(mod_abs)
        support.write(mod_abs, replace(src, "PLAT_V1", "PLAT_V2"))

        local status, summary = send_hotfix({ mod_rel })
        support.equal(status, "ok", "平台层热修失败: " .. tostring(summary))
        support.contains(summary, mod_rel)
        support.contains(support.console(port, 'call .layer_worker_1 "tag"'), "PLAT_V2")

        io.stderr:write("THREE_LAYER_HOTFIX_OK\n")
        io.stderr:flush()
    end, debug.traceback)
    if not ok then
        io.stderr:write(tostring(failure) .. "\n")
        io.stderr:flush()
    end
    os.exit(ok and 0 or 1)
end)
