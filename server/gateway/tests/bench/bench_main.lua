local skynet = require("skynet")
require("skynet.manager")
local cluster = require("skynet.cluster")
local websocket = require("http.websocket")
local crypt = require("skynet.crypt")
local protobuf = require("helper.protobuf")
local nodes = require("platform.nodes")
local Frame = require("network.frame")
local rpc = require("rpc")
local error_code = require("error_code")

local PORT = 19982
local WS_URL = "ws://127.0.0.1:19987/agent"
local ENDPOINT = "127.0.0.1:" .. PORT
local USERS = 100

local function stat_service(addr)
    return skynet.call(addr, "debug", "STAT")
end

skynet.start(function()
    local cfg = require("etc.cfg")
    protobuf.load(cfg.protocol.agent_gateway_schema_dir, "gateway.proto")
    local key_path = assert(cfg.cluster and cfg.cluster.key_file, "缺少压测集群密钥文件路径")
    do
        local key_file <close> = assert(io.open(key_path, "w"))
        assert(key_file:write(require("helper.crypto").random_hex(32)))
    end
    nodes.key()
    nodes.open(PORT)
    cluster.reload({ center = ENDPOINT, gw_self = ENDPOINT })

    skynet.newservice("mock_db")
    skynet.newservice("mock_center", ENDPOINT)
    local mock_app = skynet.newservice("mock_app")

    local scrypt = skynet.newservice("scrypt")
    skynet.name(".scrypt", scrypt)
    assert(rpc.call_no_timeout(scrypt, "init") == error_code.succ)

    local gateway = skynet.newservice("gateway")
    skynet.name(".gateway", gateway)
    assert(rpc.call_no_timeout(gateway, "init") == error_code.succ, "gateway init failed")

    local gw_proxy = cluster.proxy("gw_self", "@gateway")
    local clients = {}
    local total_res, total_ntf, total_err = 0, 0, 0
    local usernames = {}

    for i = 1, USERS do
        usernames[i] = "bench_u" .. i
        local token = string.format("%064x", i)
        local ws_id = websocket.connect(WS_URL, { Authorization = "Bearer " .. token }, 500)
        local client = { id = ws_id, seq = 0 }
        clients[i] = client
        skynet.fork(function()
            while true do
                local data = websocket.read(ws_id)
                if not data then break end
                local kind = Frame.unpack(data)
                if kind == Frame.response then
                    total_res = total_res + 1
                elseif kind == Frame.notification then
                    total_ntf = total_ntf + 1
                else
                    total_err = total_err + 1
                end
            end
        end)
        -- 绑定 agent 应用以接收推送。
        client.seq = 1
        local mask = string.unpack(">I4", crypt.randomkey())
        websocket.write(ws_id, Frame.pack(Frame.request, 1, "agent", "init"), "binary", mask)
    end
    skynet.sleep(20)

    local function measure_phase(label, run_fn)
        total_res, total_ntf, total_err = 0, 0, 0
        local sampling = true
        local max_mq, mq_sum, mq_samples = 0, 0, 0
        skynet.fork(function()
            while sampling do
                local st = stat_service(gateway)
                local mq = st.mqlen or 0
                if mq > max_mq then max_mq = mq end
                mq_sum = mq_sum + mq
                mq_samples = mq_samples + 1
                skynet.sleep(5)
            end
        end)
        local s0 = stat_service(gateway)
        local t0 = skynet.now()
        run_fn()
        local t1 = skynet.now()
        sampling = false
        skynet.sleep(10)
        local s1 = stat_service(gateway)
        local wall_sec = math.max(0.01, (t1 - t0) / 100)
        local delta_cpu = (s1.cpu or 0) - (s0.cpu or 0)
        local delta_msg = (s1.message or 0) - (s0.message or 0)
        assert(total_err == 0, "benchmark saw routing errors: " .. tostring(total_err))
        local avg_mq = mq_samples > 0 and (mq_sum / mq_samples) or 0
        print(string.format(
            "[BENCH] %s | wall=%.2fs | req_s=%.0f | ntf_s=%.0f | gw_msg_s=%.0f | gw_cpu=%.3f core | mqlen_avg=%.1f | mqlen_max=%d | total_res=%d | total_ntf=%d",
            label, wall_sec, total_res / wall_sec, total_ntf / wall_sec,
            delta_msg / wall_sec, delta_cpu / wall_sec, avg_mq, max_mq, total_res, total_ntf
        ))
    end

    local req_payload = string.rep("q", 512)
    local ntf_payload = string.rep("d", 256)

    measure_phase("realistic_100u_mixed", function()
        local stop = false
        for i = 1, USERS do
            local c = clients[i]
            skynet.fork(function()
                while not stop do
                    c.seq = c.seq + 1
                    local mask = string.unpack(">I4", crypt.randomkey())
                    websocket.write(c.id, Frame.pack(Frame.request, c.seq, "agent", req_payload), "binary", mask)
                    skynet.sleep(10)
                end
            end)
        end
        for _ = 1, 50 do
            skynet.call(mock_app, "lua", "push_batches", gw_proxy, "agent", "g1", "bench-app-key", usernames, 32, 16,
                ntf_payload)
            skynet.sleep(10)
        end
        stop = true
        skynet.sleep(20)
    end)

    measure_phase("peak_publish_batch_32", function()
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

    for _, c in ipairs(clients) do
        websocket.close(c.id)
    end
    os.exit(0)
end)
