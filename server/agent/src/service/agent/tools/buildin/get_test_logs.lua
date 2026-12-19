local Frame = require("network.frame")

local GetTestLogs = {}

GetTestLogs.supports_parallel = true

GetTestLogs.spec = {
    type = "function",
    name = "get_test_logs",
    description =
    "只读获取指定应用隔离测试槽（app-test-*）Pod 的最近尾部日志，用于排查测试槽启动或运行期报错（免权限审查，支持并发调用）。",
    parameters = {
        type = "object",
        properties = {
            app_id = { type = "string" },
            tail_lines = { type = "integer" },
        },
        required = { "app_id" },
        additionalProperties = false,
    },
}

function GetTestLogs.prepare(action)
    local args = action.args
    assert(Frame.valid_app(args.app_id) and not Frame.is_reserved_app(args.app_id), "应用 ID 无效")
    if args.tail_lines ~= nil then
        assert(args.tail_lines >= 1 and args.tail_lines <= 500, "tail_lines 必须是 1 到 500 的整数")
    end
    action.cwd = action.workspace
    action.needs_permission = false
end

function GetTestLogs.execute(action, runtime, run, record)
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    local args = action.args
    local actor = runtime:actor()
    assert(actor and actor.user_id and actor.username, "缺少当前用户身份，无法查看测试槽日志")
    local res = runtime:release_client().get_test_logs(actor, {
        app_id = args.app_id,
        tail_lines = args.tail_lines or 100,
    })
    if type(res) ~= "table" or res.ok ~= true then
        local msg = type(res) == "table" and res.error or "读取测试槽日志失败"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end
    record.status = "completed"
    record.error = nil
    record.output = res.found and (res.logs or "") or "当前没有运行中的测试槽 Pod"
    return {
        ok = true,
        app_id = args.app_id,
        found = res.found == true,
        pod = res.pod or "",
        logs = res.logs or "",
    }
end

return GetTestLogs
