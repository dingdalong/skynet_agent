local class = require("class")
---@class agent.Run
---@field new fun(self: agent.Run): agent.Run
---@field cancelled boolean
---@field llm_request llm.Request?
---@field permission_request llm.Request?
---@field executions table<string, agent.ToolRuntime> 按运行或进程 ID 取消调用
---@field id string
---@field session_id string?
---@field owner agent.session.AgentSession?
---@field message_id string
---@field assistant agent.session.Message
---@field retry boolean?
---@field close_error string?
---@field source_device string?
---@field stage string 当前执行阶段，只用于服务端诊断
---@field message_position integer
local Run = class()

function Run:ctor()
    self.stage = "start"
    self.cancelled, self.executions = false, {}
    self.llm_request = nil
    self.permission_request = nil
    self.close_error = nil
    self.id = nil
    self.session_id = nil
    self.message_id = nil
    self.assistant = { reasoning = {}, tool_calls = {}, replies = {} }
    self.retry = nil
    self.owner = nil
    self.source_device = nil
    self.message_position = 0
end

-- 原始异常可能拼入项目路径、模型响应体和工具参数。只输出已知的诊断词与数字状态码。
local reasons = {
    "数据库写入未确认", "数据库操作未确认", "会话不可写",
    "项目执行环境不可用", "目标桌面离线", "目标桌面未开启远程执行", "桌面执行请求发送失败",
    "桌面执行中断", "项目授权已撤销", "会话运行进程数量已达上限", "工具执行器已经关闭",
    "项目工作目录无效", "项目工作目录必须是目录", "无法解析项目工作目录", "无法检查项目规则",
    "无法解析项目规则", "项目规则超出当前会话目录", "项目规则必须是普通文件", "无法读取项目规则",
    "项目规则超过字节上限", "项目规则必须是 UTF-8 文本", "项目规则超出工作目录",
    "项目规则读取失败或超出上限", "项目规则必须为 UTF-8 文本",
    "模型工具调用不完整", "模型工具参数过长", "模型工具参数不完整", "工具调用 ID 被不同参数复用",
    "流式响应中没有文本内容", "SSE 流在 response.completed 前结束", "SSE data 不是合法 JSON",
    "SSE data 必须是 JSON 对象", "LLM 请求超时", "timeout", "Connection refused", "Connection reset",
    "LLM API Key 不能为空", "LLM base_url 不能为空", "LLM model 不能为空", "创建 LLM 客户端失败",
    "LLM 客户端已有请求正在执行", "Skynet HTTP 请求失败", "Skynet HTTP 没有返回响应流",
    "读取 Skynet HTTP 响应失败", "关闭 HTTP 响应流失败", "SSE 流读取失败"
}

local provider_codes = {
    invalid_api_key = true,
    authentication_error = true,
    insufficient_quota = true,
    insufficient_balance = true,
    invalid_request_error = true,
    invalid_request = true,
    model_not_found = true,
    context_length_exceeded = true,
    rate_limit_exceeded = true,
    server_error = true,
    internal_error = true,
    server_overloaded = true,
    max_output_tokens = true,
    content_filter = true
}

---供应商可自由填写错误码，未知值和自由文本一样可能含有敏感内容。
function Run.provider_code(value)
    return provider_codes[value] and value or nil
end

---@param err any
---@return string
local function failure_reason(err)
    if type(err) ~= "string" then return "缺少错误详情" end
    local line = err:match("^[^\r\n]*")
    local prefix, detail = line:match("^([^:]+): (.*)$")
    if prefix and (prefix:match("^LLM HTTP [1-5]%d%d$") or prefix == "LLM 响应未完成"
            or prefix == "LLM 响应失败" or prefix == "LLM 返回错误事件") then
        local code = detail:match("^([%w_]+):") or detail
        return Run.provider_code(code) and (prefix .. " " .. code) or prefix
    end
    for _, reason in ipairs(reasons) do
        if line:find(reason, 1, true) then return reason end
    end
    -- 未分类异常也保留可核查的服务端源码位置。只接受当前 VM 已加载的 Agent 模块名。
    local module, number = line:match("src/service/app/agent/([%w_/]+)%.lua:(%d+):")
    if module and #number <= 6 and package.loaded["agent." .. module:gsub("/", ".")] then
        return "内部异常 " .. module .. ".lua:" .. number
    end
    return "未分类错误，原始详情已隐藏"
end

---@param stage string
---@param err any
function Run:log_failure(stage, err)
    require("log").info("agent.session", "run", "session=%s run=%s stage=%s reason=%s",
        self.session_id, self.id, stage, failure_reason(err))
end

function Run:next_position()
    self.message_position = self.message_position + 1
    return self.message_position
end

function Run:on_reasoning(block, delta)
    if self.owner then self.owner:_on_reasoning(self, block, delta) end
end

function Run:cancel()
    self.cancelled = true
    local main, permission = self.llm_request, self.permission_request
    local ok = not main or main:cancel()
    if permission and not permission:cancel() then ok = false end
    for id, runtime in pairs(self.executions) do runtime:terminate(id) end
    self.close_error = main and main.close_error or permission and permission.close_error
    return ok
end

return Run
