local Bash = {}

Bash.spec = {
    type = "function",
    name = "exec_command",
    description =
        "在项目隔离容器中非交互式运行 bash（只读根文件系统，仅 /workspace 与 /tmp 可写，TCP 出口受白名单端口限制）。"
        .. "超时会终止前台进程组并返回已有输出；不要在失败后盲目重复有副作用的命令。"
        .. "如需启动本地预览服务，请使用 setsid nohup <命令> </dev/null >/tmp/preview.log 2>&1 & 脱离命令进程组，"
        .. "再用 browser 工具验收，不要在 bash 中直接 curl 非白名单端口。",
    parameters = {
        type = "object",
        properties = {
            cmd = { type = "string" },
            workdir = { type = "string" },
            timeout_ms = { type = "integer" },
            max_output_tokens = { type = "integer" },
            reason = { type = "string" },
        },
        required = { "cmd" },
        additionalProperties = false
    }
}

function Bash.prepare(action, runtime, run)
    local args = action.args
    assert(args.cmd:match("%S") and #args.cmd <= 65536, "命令为空或过长")
    action.cwd = runtime:project_result({ kind = "cwd", cwd = args.workdir or "." }, run).cwd
    action.needs_permission = true
end

function Bash.execute(action, runtime, run, record)
    return runtime:run_shell(action, run, record)
end

return Bash
