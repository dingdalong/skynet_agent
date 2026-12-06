local skynet = require("skynet")
local rpc = require("rpc")
local config = require("etc.cfg").agent
local error_code = require("error_code")
local Storage = {}

local MAX_DU_OUTPUT_BYTES = 4 * 1024 * 1024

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
    local socket = require("skynet.socket")
    local unistd = require("posix.unistd")
    -- 直接执行 /usr/bin/du 并读 stdout 管道，不经过 /bin/sh 或临时文件；du 不跟随符号链接，也不跨文件系统。
    local argv = { "/usr/bin/du", "-skx", "--" }
    local rows = {}
    for index = first, last do
        local entry = projects[index]
        argv[#argv + 1] = entry.path
        rows[entry.path] = entry
    end
    local child = require("agent_process").spawn("../server_template/bin/process_launcher",
        "/", argv, { "LC_ALL=C" })
    local child_guard <close> = setmetatable({ child = child }, {
        __close = function(holder)
            if holder.child then
                if holder.child.terminate then pcall(holder.child.terminate, holder.child) end
                pcall(holder.child.close, holder.child)
                holder.child = nil
            end
        end,
    })
    local out_fd, err_fd = child:fds()
    local chunks, bytes, readers, ids = {}, 0, 0, {}
    local function attach(fd, collect)
        if not fd or fd < 0 then return end
        local ok_bind, id = pcall(socket.bind, fd)
        if not ok_bind or not id then
            pcall(unistd.close, fd)
            return
        end
        ids[#ids + 1] = id
        readers = readers + 1
        skynet.fork(function()
            pcall(function()
                while true do
                    local data = socket.read(id)
                    if not data then break end
                    if collect and bytes + #data <= MAX_DU_OUTPUT_BYTES then
                        chunks[#chunks + 1] = data
                        bytes = bytes + #data
                    end
                end
            end)
            pcall(socket.close, id)
            pcall(unistd.close, fd)
            readers = readers - 1
        end)
    end
    attach(out_fd, true)
    attach(err_fd, false)
    local code = child:poll()
    while code == nil and skynet.now() < deadline do
        skynet.sleep(1)
        code = child:poll()
    end
    local timed_out = code == nil
    if timed_out then
        child:terminate()
        for _, id in ipairs(ids) do
            if not socket.invalid(id) then pcall(socket.shutdown, id) end
        end
        -- 异步等待 launcher 退出，避免 child:close() 在工作线程同步阻塞 waitpid。
        local reap_deadline = skynet.now() + 50
        while code == nil and skynet.now() < reap_deadline do
            skynet.sleep(1)
            code = child:poll()
        end
    end
    local drain_deadline = skynet.now() + 20
    while readers > 0 and skynet.now() < drain_deadline do skynet.sleep(1) end
    -- 等全部 socket.close 完成后再关闭子进程底层 fd。
    child_guard.child = nil
    child:close()
    assert(not timed_out and code == 0, "云端项目用量统计未完成，请重试")
    local output = table.concat(chunks)
    local total = 0
    for line in output:gmatch("[^\n]+") do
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
