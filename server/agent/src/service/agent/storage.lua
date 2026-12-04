local skynet = require("skynet")
local rpc = require("rpc")
local config = require("etc.cfg").agent
local error_code = require("error_code")
local fs = require("agent_filesystem")
local Storage = {}

function Storage.policy()
    local code, doc = rpc.call(".database", "find_one", "app_settings", { _id = "storage_limit" })
    assert(code == error_code.succ, "云端存储上限读取失败")
    local amount = doc and assert(math.tointeger(doc.limit_mib), "云端存储上限无效") or 0
    assert(amount >= 0 and amount <= 0xffffffff, "云端存储上限无效")
    return {
        default_limit_mib = config.storage_limit_mib,
        limit_mib = amount > 0 and amount or config.storage_limit_mib,
        overridden = amount > 0,
    }
end

function Storage.set_policy(args)
    local amount = args.limit_mib
    if args.use_default == true then
        amount = 0
    elseif math.type(amount) ~= "integer" or amount < 1 or amount > 0xffffffff then
        return false
    end
    local code, count = rpc.call(".database", "store_fields", "app_settings",
        { _id = "storage_limit" }, { limit_mib = amount })
    assert(code == error_code.succ and count == 1, "云端存储上限保存失败")
    return true
end

function Storage.limit()
    return Storage.policy().limit_mib
end

local function measure(projects, first, last, deadline)
    -- 只把参数数组传给固定脚本。du 不跟随符号链接，也不进入其他文件系统。
    local output <close> = setmetatable({ path = assert(fs.temporary_file("")) }, {
        __close = function(file) os.remove(file.path) end,
    })
    local argv = { "/bin/sh", "-c", 'output=$1; shift; exec /usr/bin/du -skx -- "$@" > "$output" 2>/dev/null',
        "project-storage", output.path }
    local rows = {}
    for index = first, last do
        local entry = projects[index]
        argv[#argv + 1] = entry.path
        rows[entry.path] = entry
    end
    local child = require("agent_process").spawn(assert(fs.realpath("../server_template/bin/process_launcher")),
        "/", argv, { LC_ALL = "C" }, false)
    local code = child:poll()
    while code == nil and skynet.now() < deadline do
        skynet.sleep(1)
        code = child:poll()
    end
    child:close()
    assert(code == 0, "云端项目用量统计未完成，请重试")
    local file <close> = assert(io.open(output.path, "r"))
    local total = 0
    for line in file:lines() do
        local size, path = line:match("^(%d+)\t(.*)$")
        local entry = assert(rows[path], "云端项目用量结果无效")
        entry.used_bytes = assert(math.tointeger(size)) * 1024
        total = total + entry.used_bytes
        rows[path] = nil
    end
    assert(not next(rows), "云端项目用量结果缺失")
    return total
end

function Storage.measure(projects)
    local total, deadline = 0, skynet.now() + 200
    for first = 1, #projects, 128 do
        total = total + measure(projects, first, math.min(first + 127, #projects), deadline)
    end
    return total
end

return Storage
