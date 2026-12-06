local skynet = require("skynet")
require("skynet.manager")
local cluster = require("skynet.cluster")
local protobuf = require("helper.protobuf")
local nodes = require("network.nodes")
local rpc = require("rpc")
local error_code = require("error_code")

local PORT = 19982
local ENDPOINT = "127.0.0.1:" .. PORT
local USERS = 100
local WS_COUNT = 4

local function stat_router(router)
    return skynet.call(router, "debug", "STAT")
end

local function sum_ws(ws_list)
    local total_res, total_ntf, total_err = 0, 0, 0
    for _, ws in ipairs(ws_list) do
        local r, n, e = skynet.call(ws, "lua", "get_stats")
        total_res = total_res + r
        total_ntf = total_ntf + n
        total_err = total_err + e
    end
    return total_res, total_ntf, total_err
end

local function reset_ws(ws_list)
    for _, ws in ipairs(ws_list) do
        skynet.call(ws, "lua", "reset_stats")
    end
end

local function measure_phase(label, router, ws_list, run_fn)
    reset_ws(ws_list)
    local sampling = true
    local max_mq, mq_sum, mq_samples = 0, 0, 0
    skynet.fork(function()
        while sampling do
            local st = stat_router(router)
            local mq = st.mqlen or 0
            if mq > max_mq then max_mq = mq end
            mq_sum = mq_sum + mq
            mq_samples = mq_samples + 1
            skynet.sleep(5)
        end
    end)

    local s0 = stat_router(router)
    local t0 = skynet.now()
    run_fn()
    local t1 = skynet.now()
    sampling = false
    skynet.sleep(10)
    local s1 = stat_router(router)
    local wall_sec = math.max(0.01, (t1 - t0) / 100)
    local delta_cpu = (s1.cpu or 0) - (s0.cpu or 0)
    local delta_msg = (s1.message or 0) - (s0.message or 0)
    local res, ntf, errs = sum_ws(ws_list)
    assert(errs == 0, "benchmark saw routing errors: " .. tostring(errs))
    local avg_mq = mq_samples > 0 and (mq_sum / mq_samples) or 0
    print(string.format(
        "[BENCH] %s | wall=%.2fs | req_s=%.0f | ntf_s=%.0f | router_msg_s=%.0f | router_cpu=%.3f core | mqlen_avg=%.1f | mqlen_max=%d | total_res=%d | total_ntf=%d",
        label,
        wall_sec,
        res / wall_sec,
        ntf / wall_sec,
        delta_msg / wall_sec,
        delta_cpu / wall_sec,
        avg_mq,
        max_mq,
        res,
        ntf
    ))
end

skynet.start(function()
    local cfg = require("etc.cfg")
    protobuf.load(cfg.protocol.agent_gateway_schema_dir, "gateway.proto")
    nodes.key(true)
    nodes.open(PORT)
    cluster.reload({ center = ENDPOINT, gw_self = ENDPOINT })

    skynet.newservice("mock_user_manager")
    skynet.newservice("mock_center", ENDPOINT)
    local mock_app = skynet.newservice("mock_app")

    local router = skynet.newservice("router")
    skynet.name(".router", router)
    local code = rpc.call_no_timeout(router, "init")
    assert(code == error_code.succ, "router init failed")

    local gw_proxy = cluster.proxy("gw_self", "@gateway")
    local ws_list = {}
    local per_ws = USERS // WS_COUNT
    for w = 1, WS_COUNT do
        local ws = skynet.newservice("mock_ws", tostring(router))
        ws_list[w] = ws
        local first = (w - 1) * per_ws + 1
        local last = w * per_ws
        skynet.call(ws, "lua", "open_users", first, last)
    end

    local usernames = {}
    for i = 1, USERS do
        usernames[i] = "bench_u" .. i
    end
    local req_payload = string.rep("q", 512)
    local ntf_payload = string.rep("d", 256)

    -- 场景 1：100 在线用户混合负载（持续请求转发 + 32 条合批流式推送）。
    measure_phase("realistic_100u_mixed", router, ws_list, function()
        for w = 1, WS_COUNT do
            local first = (w - 1) * per_ws + 1
            local last = w * per_ws
            skynet.call(ws_list[w], "lua", "start_req_load", first, last, req_payload, 10)
        end
        local stop_ntf = false
        local done_co = coroutine.running()
        skynet.fork(function()
            for _ = 1, 50 do
                if stop_ntf then break end
                skynet.call(mock_app, "lua", "push_batches", gw_proxy, "agent", "g1", "bench-app-key", usernames, 32, 16,
                    ntf_payload)
                skynet.sleep(10)
            end
            skynet.wakeup(done_co)
        end)
        skynet.wait(done_co)
        stop_ntf = true
        for w = 1, WS_COUNT do
            skynet.call(ws_list[w], "lua", "stop_req_load")
        end
        skynet.sleep(20)
    end)

    -- 场景 2：publish_batch 32 条合批推送峰值。
    measure_phase("peak_publish_batch_32", router, ws_list, function()
        local done = 0
        local main_co = coroutine.running()
        local stop = false
        for _ = 1, 4 do
            skynet.fork(function()
                while not stop do
                    skynet.call(mock_app, "lua", "push_batches", gw_proxy, "agent", "g1", "bench-app-key", usernames, 32,
                        20, ntf_payload)
                end
                done = done + 1
                if done == 4 then skynet.wakeup(main_co) end
            end)
        end
        skynet.sleep(500)
        stop = true
        skynet.wait(main_co)
    end)

    -- 场景 3：100 用户无停顿连续请求转发饱和压测。
    measure_phase("peak_handle_request_100u", router, ws_list, function()
        for w = 1, WS_COUNT do
            local first = (w - 1) * per_ws + 1
            local last = w * per_ws
            skynet.call(ws_list[w], "lua", "start_req_load", first, last, req_payload, 0)
        end
        skynet.sleep(500)
        for w = 1, WS_COUNT do
            skynet.call(ws_list[w], "lua", "stop_req_load")
        end
        skynet.sleep(20)
    end)

    os.exit(0)
end)
