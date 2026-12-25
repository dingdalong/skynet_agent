local Bash = {}

local MAX_WAIT_MS = 60000
local DEFAULT_FOREGROUND_TIMEOUT_MS = 300000
local DEFAULT_BACKGROUND_TIMEOUT_MS = 1800000

Bash.spec = {
    type = "function",
    name = "exec_command",
    description =
        "在项目隔离容器中非交互式运行 bash（只读根文件系统，仅 /workspace 与 /tmp 可写，TCP 出口受白名单端口限制），适用于构建、测试、运行脚本或 CLI 等命令行任务。"
        ..
        "读取文件、列文件或搜索代码（含 /workspace、/opt/skynet、/usr/local/share/skynet-testkit）请优先使用免权限审查且支持并发的 read_file、find_files、grep_search，不要用 cat/sed/grep/find 拼接读文件。"
        .. "超时会终止前台进程组并返回已有输出；不要在失败后盲目重复有副作用的命令。"
        ..
        "对于耗时较长但会自行结束的构建、编译、测试或脚本，可传 wait_ms（0=立即转后台，1–60000=先同步等待该毫秒数、未结束则无缝移交后台继续跑，日志边跑边写入 `.skynet-tasks/<session_id>/<task_id>.log`，未传 timeout_ms 默认 5 分钟、后台显式上限 30 分钟，完成后自动唤醒主对话）。"
        ..
        "严禁把常驻预览服务（dev server 等不会自己退出的进程）用 wait_ms 转后台；如需启动本地预览服务，请沿用 setsid nohup <命令> </dev/null >/tmp/preview.log 2>&1 & 脱离命令进程组，"
        .. "再用 browser 工具验收，不要在 bash 中直接 curl 非白名单端口。",
    parameters = {
        type = "object",
        properties = {
            cmd = { type = "string" },
            workdir = { type = "string" },
            timeout_ms = { type = "integer" },
            wait_ms = { type = "integer" },
            max_output_tokens = { type = "integer" },
            reason = { type = "string" },
        },
        required = { "cmd" },
        additionalProperties = false
    }
}

---@param args table?
---@param config agent.ToolConfig?
---@return integer
function Bash.max_timeout_ms(args, config)
    local fg = (type(config) == "table" and config.timeout_ms) or DEFAULT_FOREGROUND_TIMEOUT_MS
    if type(args) == "table" and args.wait_ms ~= nil then
        return (type(config) == "table" and config.background_timeout_ms) or DEFAULT_BACKGROUND_TIMEOUT_MS
    end
    return fg
end

function Bash.prepare(action, runtime, run)
    local args = action.args
    assert(args.cmd:match("%S") and #args.cmd <= 65536, "命令为空或过长")
    if args.wait_ms ~= nil then
        assert(args.wait_ms >= 0 and args.wait_ms <= MAX_WAIT_MS,
            "wait_ms 必须为 0 到 " .. MAX_WAIT_MS .. " 的整数")
    end
    action.cwd = runtime:project_result({ kind = "cwd", cwd = args.workdir or "." }, run).cwd
    action.needs_permission = true
end

function Bash.execute(action, runtime, run, record)
    if action.args.wait_ms ~= nil then
        return runtime:run_shell_background(action, run, record)
    end
    return runtime:run_shell(action, run, record)
end

return Bash
