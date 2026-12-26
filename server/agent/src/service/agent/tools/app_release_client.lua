local cluster = require("skynet.cluster")
local rpc = require("rpc")
local error_code = require("error_code")
local nodes = require("platform.nodes")
local config = require("etc.cfg")

local CENTER_RPC_TIMEOUT_TICKS = 6000
-- 平台构建 + 抽包 + 换槽启动的用户等待上限 480s（超时提示刷新测试槽状态核对结果）。
local BUILD_TEST_TIMEOUT_TICKS = 48000
-- 与 App Center 调度 @ai_reviewer（480s）对齐，允许单飞等待已有或新建审查完成。
local RUN_REVIEW_TIMEOUT_TICKS = 50000
local PREPARE_REVIEW_TIMEOUT_TICKS = 3000
local SAVE_REVIEW_TIMEOUT_TICKS = 3000

local Client = {}

Client.BUILD_TEST_TIMEOUT_TICKS = BUILD_TEST_TIMEOUT_TICKS
Client.RUN_REVIEW_TIMEOUT_TICKS = RUN_REVIEW_TIMEOUT_TICKS
Client.PREPARE_REVIEW_TIMEOUT_TICKS = PREPARE_REVIEW_TIMEOUT_TICKS
Client.SAVE_REVIEW_TIMEOUT_TICKS = SAVE_REVIEW_TIMEOUT_TICKS

local function call_center(command, args, timeout_ticks)
    local app_cfg = config.application or {}
    local caller_app_id = assert(app_cfg.id, "缺少当前应用 ID")
    local caller_key = assert(app_cfg.key, "缺少当前应用注册凭据")
    local ok_proxy, center = pcall(cluster.proxy, "center", "@center")
    if not ok_proxy or not center then
        return { ok = false, error = "无法连接应用中心" }
    end
    local code, result = rpc.call_timeout(
        timeout_ticks or CENTER_RPC_TIMEOUT_TICKS,
        center,
        command,
        caller_app_id,
        caller_key,
        args
    )
    if code ~= error_code.succ then
        if nodes.reconnect then nodes.reconnect("center") end
        if code == error_code.timeout then
            return { ok = false, timeout = true, error = "等待应用中心响应超时" }
        end
        return { ok = false, error = "应用中心控制面调用失败" }
    end
    if type(result) ~= "table" then
        return { ok = false, error = "应用中心返回结果无效" }
    end
    return result
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.get_app_repo(actor, args)
    return call_center("platform_get_app_repo", {
        app_id = args.app_id,
        name = args.name,
        description = args.description,
        create_if_missing = args.create_if_missing == true,
        user_id = actor.user_id,
        username = actor.username,
    })
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.build_test_app(actor, args)
    return call_center("platform_build_test_app", {
        app_id = args.app_id,
        commit_sha = args.commit_sha,
        name = args.name,
        description = args.description,
        reset = args.reset == true,
        as_admin = args.as_admin ~= false,
        user_id = actor.user_id,
        username = actor.username,
    }, BUILD_TEST_TIMEOUT_TICKS)
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.get_test_logs(actor, args)
    return call_center("platform_get_test_logs", {
        app_id = args.app_id,
        tail_lines = args.tail_lines,
        user_id = actor.user_id,
        username = actor.username,
    })
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.run_ai_review(actor, args)
    return call_center("platform_run_ai_review", {
        app_id = args.app_id,
        user_id = actor.user_id,
        username = actor.username,
    }, RUN_REVIEW_TIMEOUT_TICKS)
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.prepare_ai_review(actor, args)
    return call_center("platform_prepare_ai_review", {
        app_id = args.app_id,
        user_id = actor.user_id,
        username = actor.username,
    }, PREPARE_REVIEW_TIMEOUT_TICKS)
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.save_ai_review(actor, args)
    return call_center("platform_save_ai_review", {
        app_id = args.app_id,
        image_id = args.image_id,
        commit_sha = args.commit_sha,
        reviewed_name = args.reviewed_name,
        ai_review = args.ai_review,
        user_id = actor.user_id,
        username = actor.username,
    }, SAVE_REVIEW_TIMEOUT_TICKS)
end

---@param actor { user_id: string, username: string }
---@param args table
---@return table
function Client.submit_release(actor, args)
    return call_center("platform_submit_release", {
        app_id = args.app_id,
        name = args.name,
        exception_note = args.exception_note,
        user_id = actor.user_id,
        username = actor.username,
    })
end

return Client
