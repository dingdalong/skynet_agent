local Scope = require("testkit.modules")
local error_code = require("error_code")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

describe("全局 LLM 并发叫号机（.llm_limiter 与 agent.llm.limiter）", function()
    local scope

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    ---构建可在单线程 Busted 下精确驱动协程挂起/唤醒的本地调度夹具。
    ---@param db_handler fun(cmd: string, collection: string, query: table): integer, any
    ---@param cfg_limit integer?
    local function create_harness(db_handler, cfg_limit)
        local waiting = {}
        local wakeup_queue = {}
        local svc
        local rpc_calls = {}

        local function pump()
            while #wakeup_queue > 0 do
                local co = table.remove(wakeup_queue, 1)
                if waiting[co] then
                    waiting[co] = nil
                    local ok, err = coroutine.resume(co)
                    assert(ok, tostring(err))
                end
            end
        end

        local function dispatch_service(cmd, ...)
            return error_code.succ, svc[cmd](svc, { source = 1, session = 0 }, ...)
        end

        scope = Scope.new({
            llm_limiter = false,
            ["agent.llm.limiter"] = false,
            ["agent.llm.base"] = false,
            ["etc.cfg"] = {
                agent = {
                    llm = {
                        max_concurrent_requests = cfg_limit or 10,
                    },
                },
            },
            skynet = {
                self = function() return 0x100 end,
                wait = function(co)
                    co = co or coroutine.running()
                    waiting[co] = true
                    coroutine.yield("skynet_wait")
                end,
                wakeup = function(co)
                    if waiting[co] then
                        wakeup_queue[#wakeup_queue + 1] = co
                    end
                end,
            },
            rpc = {
                call_timeout = function(_ticks, addr, cmd, ...)
                    rpc_calls[#rpc_calls + 1] = { mode = "call_timeout", addr = addr, cmd = cmd }
                    if addr == ".database" then
                        return db_handler(cmd, ...)
                    end
                    error("意外的 call_timeout 目标: " .. tostring(addr))
                end,
                call_no_timeout = function(addr, cmd, ...)
                    rpc_calls[#rpc_calls + 1] = { mode = "call_no_timeout", addr = addr, cmd = cmd, args = { ... } }
                    assert(addr == ".llm_limiter", "期望调用 .llm_limiter")
                    return dispatch_service(cmd, ...)
                end,
                call = function(addr, cmd, ...)
                    rpc_calls[#rpc_calls + 1] = { mode = "call", addr = addr, cmd = cmd, args = { ... } }
                    assert(addr == ".llm_limiter", "期望调用 .llm_limiter")
                    return dispatch_service(cmd, ...)
                end,
                send = function(addr, cmd, ...)
                    rpc_calls[#rpc_calls + 1] = { mode = "send", addr = addr, cmd = cmd, args = { ... } }
                    assert(addr == ".llm_limiter", "期望发送至 .llm_limiter")
                    svc[cmd](svc, { source = 1, session = 0 }, ...)
                    return error_code.succ
                end,
            },
            log = {
                info = function() end,
                failure = function() end,
                warn = function() end,
            },
        })

        local LlmLimiter = require("llm_limiter")
        local Limiter = require("agent.llm.limiter")
        local Base = require("agent.llm.base")
        local Run = require("agent.run")
        svc = LlmLimiter:new()
        return {
            svc = svc,
            Limiter = Limiter,
            Base = Base,
            Run = Run,
            pump = pump,
            rpc_calls = rpc_calls,
            spawn = function(fn)
                local co = coroutine.create(fn)
                local ok, err = coroutine.resume(co)
                assert(ok, tostring(err))
                pump()
                return co
            end,
        }
    end

    it("启动时从数据库读取并发上限：DB 失败直接启动失败（fail-closed），已保存值重启保留，空值回退默认 10", function()
        -- 1. 数据库超时或失败必须直接抛错退出，绝不静默回退 10
        local h_fail = create_harness(function()
            return error_code.timeout, nil
        end)
        luassert.has_error(function()
            h_fail.svc:init()
        end)
        scope:restore()
        scope = nil

        -- 2. 数据库中保存了异常配置值同样 fail-closed
        local h_bad = create_harness(function()
            return error_code.succ, { _id = "model_provider", max_concurrent_requests = 999 }
        end)
        luassert.has_error(function()
            h_bad.svc:init()
        end)
        scope:restore()
        scope = nil

        -- 3. 数据库已有保存的并发上限 2，重启后直接恢复为 2
        local h_saved = create_harness(function()
            return error_code.succ, { _id = "model_provider", max_concurrent_requests = 2 }
        end)
        h_saved.svc:init()
        luassert.are.equal(2, h_saved.svc:stats().limit)
        scope:restore()
        scope = nil

        -- 4. 无配置文档或字段为 0 时回退默认 10
        local h_nil = create_harness(function()
            return error_code.succ, nil
        end)
        h_nil.svc:init()
        luassert.are.equal(10, h_nil.svc:stats().limit)
    end)

    it("上限 2 时 5 个并发请求仅放行 2 个、其余不限时排队等待且释放后全部完成不泄漏槽位", function()
        local h = create_harness(function()
            return error_code.succ, { _id = "model_provider", max_concurrent_requests = 2 }
        end)
        h.svc:init()

        local leases, order = {}, {}
        for index = 1, 5 do
            h.spawn(function()
                local lease, err = h.Limiter.acquire("main", nil, h.Run:new())
                luassert.is_nil(err)
                leases[index] = lease
                order[#order + 1] = index
            end)
        end

        -- 前 2 个立即获号，后 3 个挂起排队；全部领号调用走 rpc.call_no_timeout（绝不走 3 秒 call_timeout）
        luassert.are.same({ 1, 2 }, order)
        luassert.are.equal(2, h.svc:stats().active)
        luassert.are.equal(3, h.svc:stats().high_waiting)
        local acquire_calls = 0
        for _, call in ipairs(h.rpc_calls) do
            if call.cmd == "acquire" then
                acquire_calls = acquire_calls + 1
                luassert.are.equal("call_no_timeout", call.mode)
                -- 领号请求只传 priority 和 ticket_id，绝不携带配置上限
                luassert.are.equal(2, #call.args)
            end
        end
        luassert.are.equal(5, acquire_calls)

        -- 依次释放槽位，排队请求按 FIFO 唤醒完成
        leases[1]:release()
        h.pump()
        luassert.are.same({ 1, 2, 3 }, order)
        luassert.are.equal(2, h.svc:stats().active)

        -- 幂等重复 release 不多减计数
        leases[1]:release()
        luassert.are.equal(2, h.svc:stats().active)

        leases[2]:release()
        leases[3]:release()
        h.pump()
        luassert.are.same({ 1, 2, 3, 4, 5 }, order)
        luassert.are.equal(2, h.svc:stats().active)

        leases[4]:release()
        leases[5]:release()
        h.pump()
        luassert.are.equal(0, h.svc:stats().active)
        luassert.are.equal(0, h.svc:stats().high_waiting)
    end)

    it("管理员调低并发上限后，后续长任务领号绝不会把上限改回旧值；调大上限立即放行排队请求", function()
        local h = create_harness(function()
            return error_code.succ, { _id = "model_provider", max_concurrent_requests = 10 }
        end)
        h.svc:init()
        luassert.are.equal(10, h.svc:stats().limit)

        -- 管理员将上限下调为 2
        luassert.is_true(h.Limiter.set_limit(2))
        luassert.are.equal(2, h.svc:stats().limit)

        local leases = {}
        for i = 1, 4 do
            h.spawn(function()
                leases[i] = assert(h.Limiter.acquire("main", nil, h.Run:new()))
            end)
        end
        luassert.are.equal(2, h.svc:stats().limit)
        luassert.are.equal(2, h.svc:stats().active)
        luassert.are.equal(2, h.svc:stats().high_waiting)

        -- 管理员将上限调大至 4，2 个排队请求立刻获号
        luassert.is_true(h.Limiter.set_limit(4))
        h.pump()
        luassert.are.equal(4, h.svc:stats().limit)
        luassert.are.equal(4, h.svc:stats().active)
        luassert.are.equal(0, h.svc:stats().high_waiting)

        for i = 1, 4 do
            leases[i]:release()
        end
        luassert.are.equal(0, h.svc:stats().active)
    end)

    it("高优先级（main/permission/compaction）插队优先于普通优先级（subagent/monitor/workflow），同级保持 FIFO", function()
        local h = create_harness(function()
            return error_code.succ, { _id = "model_provider", max_concurrent_requests = 1 }
        end)
        h.svc:init()

        luassert.are.equal("high", h.Limiter.priority_for_purpose("main"))
        luassert.are.equal("high", h.Limiter.priority_for_purpose("permission"))
        luassert.are.equal("normal", h.Limiter.priority_for_purpose("subagent"))
        luassert.are.equal("normal", h.Limiter.priority_for_purpose("monitor"))
        luassert.are.equal("normal", h.Limiter.priority_for_purpose("workflow"))

        local holder = assert(h.Limiter.acquire("main", nil, h.Run:new()))
        local granted = {}
        local held = {}

        local function queue_one(label, purpose)
            h.spawn(function()
                local lease = assert(h.Limiter.acquire(purpose, nil, h.Run:new()))
                granted[#granted + 1] = label
                held[label] = lease
            end)
        end

        queue_one("sub-1", "subagent")
        queue_one("wf-1", "workflow")
        queue_one("main-1", "main")
        queue_one("perm-1", "permission")

        luassert.are.equal(2, h.svc:stats().high_waiting)
        luassert.are.equal(2, h.svc:stats().normal_waiting)

        holder:release()
        h.pump()
        luassert.are.same({ "main-1" }, granted)

        held["main-1"]:release()
        h.pump()
        luassert.are.same({ "main-1", "perm-1" }, granted)

        held["perm-1"]:release()
        h.pump()
        luassert.are.same({ "main-1", "perm-1", "sub-1" }, granted)

        held["sub-1"]:release()
        h.pump()
        luassert.are.same({ "main-1", "perm-1", "sub-1", "wf-1" }, granted)

        held["wf-1"]:release()
        luassert.are.equal(0, h.svc:stats().active)
    end)

    it("排队中被取消立即退出并归还零槽位；刚获号瞬间取消也会自动归还槽位无泄漏", function()
        local h = create_harness(function()
            return error_code.succ, { _id = "model_provider", max_concurrent_requests = 1 }
        end)
        h.svc:init()

        -- 1. 排队中被取消
        local holder = assert(h.Limiter.acquire("main", nil, h.Run:new()))
        local run_q = h.Run:new()
        local req_q = h.Base.Request:new()
        run_q.llm_request = req_q
        local q_lease, q_err
        h.spawn(function()
            q_lease, q_err = h.Limiter.acquire("subagent", req_q, run_q)
        end)
        luassert.are.equal(1, h.svc:stats().normal_waiting)

        run_q:cancel()
        h.pump()
        luassert.is_nil(q_lease)
        luassert.are.equal("llm_cancelled", q_err.code)
        luassert.are.equal(0, h.svc:stats().normal_waiting)
        luassert.are.equal(1, h.svc:stats().active)

        -- 2. 刚发号瞬间取消竞态：holder 释放把槽位交给 run_race，但尚未恢复执行前 run_race 被取消
        local run_race = h.Run:new()
        local req_race = h.Base.Request:new()
        run_race.llm_request = req_race
        local r_lease, r_err
        h.spawn(function()
            r_lease, r_err = h.Limiter.acquire("subagent", req_race, run_race)
        end)
        luassert.are.equal(1, h.svc:stats().normal_waiting)

        -- holder 释放 -> 叫号机直接把槽位发给 run_race（已入 wakeup_queue，尚未 resume）
        holder:release()
        luassert.are.equal(1, h.svc:stats().active)
        luassert.are.equal(0, h.svc:stats().normal_waiting)
        -- 此时在协程恢复前用户点击取消
        run_race:cancel()
        h.pump()
        -- 协程恢复后复查 cancelled，自动幂等 release，不泄漏任何槽位
        luassert.is_nil(r_lease)
        luassert.are.equal("llm_cancelled", r_err.code)
        luassert.are.equal(0, h.svc:stats().active)
    end)

    it("服务关闭 begin_close 立即唤醒全部排队协程并导出指标", function()
        local h = create_harness(function()
            return error_code.succ, { _id = "model_provider", max_concurrent_requests = 1 }
        end)
        h.svc:init()

        local holder = assert(h.Limiter.acquire("main", nil, h.Run:new()))
        local w1_err, w2_err
        h.spawn(function()
            local _, err = h.Limiter.acquire("main", nil, h.Run:new())
            w1_err = err
        end)
        h.spawn(function()
            local _, err = h.Limiter.acquire("subagent", nil, h.Run:new())
            w2_err = err
        end)

        local families = h.svc:metrics(".llm_limiter")
        luassert.is_table(families)
        local by_name = {}
        for _, f in ipairs(families) do
            by_name[f.name] = f
        end
        luassert.is_table(by_name.agent_llm_limiter_limit)
        luassert.is_table(by_name.agent_llm_limiter_active)
        luassert.is_table(by_name.agent_llm_limiter_waiting)

        -- 优雅关闭唤醒排队协程，同时仍放行已持槽位的 release
        h.svc:begin_close()
        h.pump()
        luassert.are.equal("llm_cancelled", w1_err.code)
        luassert.are.equal("llm_cancelled", w2_err.code)
        luassert.are.equal(0, h.svc:stats().high_waiting)
        luassert.are.equal(0, h.svc:stats().normal_waiting)
        luassert.is_true(h.svc:stats().closing)

        -- 关闭后新领号直接返回 closed，不挂起
        local new_lease, new_err = h.Limiter.acquire("main", nil, h.Run:new())
        luassert.is_nil(new_lease)
        luassert.are.equal("llm_cancelled", new_err.code)

        -- 在途 holder 仍可通过 closing_commands 正常 release
        luassert.is_true(h.svc.closing_commands.release)
        luassert.is_true(h.svc.closing_commands.cancel)
        holder:release()
        luassert.are.equal(0, h.svc:stats().active)
    end)
end)
