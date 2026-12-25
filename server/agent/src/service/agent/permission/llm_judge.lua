local class = require("class")
local Base = require("agent.llm.base")
local cjson = require("cjson")
local log = require("log")
local Prompts = require("agent.prompts")

local MAX_USER_MESSAGES = 3
local MAX_USER_MESSAGE_BYTES = 4096
local MAX_RECENT_TOOLS = 5
local MAX_TOOL_SUMMARY_BYTES = 240
local MAX_REASON_BYTES = 512

local DECISION_FORMAT = {
    format = {
        type = "json_schema",
        name = "permission_decision",
        strict = true,
        schema = {
            type = "object",
            properties = {
                allowed = { type = "boolean" },
                reason = { type = "string" },
            },
            required = { "allowed", "reason" },
            additionalProperties = false,
        },
    },
}

---@class agent.PermissionJudge
---@field config agent.PermissionConfig
---@field llm llm.Base
---@field templates agent.PromptTemplates
local Judge = class()

---@param llm_config llm.Config
---@param config agent.PermissionConfig
---@param templates agent.PromptTemplates
function Judge:ctor(llm_config, config, templates)
    self.config = table.deep_copy(config)
    self.templates = templates
    self.llm = Base:new(self:llm_config(llm_config), "permission")
end

---@param config llm.Config
function Judge:llm_config(config)
    local resolved = table.deep_copy(config)
    resolved.request_timeout_ticks = self.config.timeout_ticks
    return resolved
end

function Judge:set_llm(config)
    self.llm:set_config(self:llm_config(config))
end

local function truncate_utf8(text, max_bytes)
    return (require("agent.tools").truncate_utf8(text, max_bytes, "…"))
end

local function append_field(parts, name, value)
    if value ~= nil then parts[#parts + 1] = name .. ":\n" .. tostring(value) .. "\n" end
end

local function extract_user_text(content)
    if type(content) == "string" then return content end
    if type(content) ~= "table" then return "" end
    local chunks = {}
    for _, part in ipairs(content) do
        if type(part) == "table" and part.type ~= "input_image" and type(part.text) == "string" then
            chunks[#chunks + 1] = part.text
        end
    end
    return table.concat(chunks, "\n")
end

local function collect_recent_users(context)
    local all = {}
    for _, item in ipairs(context.history or {}) do
        if item.role == "user" and item.source == "user" then
            local text = extract_user_text(item.content)
            if text ~= "" then all[#all + 1] = text end
        end
    end
    if type(context.user_input) == "string" and context.user_input ~= "" and all[#all] ~= context.user_input then
        all[#all + 1] = context.user_input
    end
    local recent = {}
    local start = math.max(1, #all - MAX_USER_MESSAGES + 1)
    for i = start, #all do
        recent[#recent + 1] = truncate_utf8(all[i], MAX_USER_MESSAGE_BYTES)
    end
    return recent
end

local function is_skipped_output(output)
    if type(output) ~= "string" or not output:find('"skipped":true', 1, true) then
        return false
    end
    local ok, decoded = pcall(cjson.decode, output)
    return ok and type(decoded) == "table" and decoded.skipped == true and decoded.ok == false
end

local function collect_recent_tools(context, current_call_id)
    local history = context.history or {}
    -- 同轮并发响应会先把本轮所有 function_call 写入历史，只有已有 function_call_output 且未被跳过的调用才是已执行过的事实；
    -- 避免把尚未执行或因前序失败被跳过的调用误当成“最近做过的事”喂给权限审查模型。
    local completed = {}
    for _, item in ipairs(history) do
        if item.type == "function_call_output"
            and type(item.call_id) == "string"
            and item.call_id ~= ""
            and not is_skipped_output(item.output) then
            completed[item.call_id] = true
        end
    end
    local all = {}
    for _, item in ipairs(history) do
        if item.type == "function_call"
            and type(item.call_id) == "string"
            and completed[item.call_id]
            and (current_call_id == nil or item.call_id ~= current_call_id) then
            all[#all + 1] = item
        end
    end
    local recent = {}
    local start = math.max(1, #all - MAX_RECENT_TOOLS + 1)
    for i = start, #all do
        local item = all[i]
        local summary = type(item.arguments) == "string"
            and item.arguments:gsub("[\r\n]+", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
        summary = truncate_utf8(summary, MAX_TOOL_SUMMARY_BYTES)
        recent[#recent + 1] = "- " .. tostring(item.name or "") .. (summary ~= "" and (" " .. summary) or "")
    end
    return recent
end

local function permission_input(action, context)
    local parts = { "最近真实用户请求\n" }
    local users = collect_recent_users(context or {})
    if #users == 0 then
        parts[#parts + 1] = "(无)\n"
    else
        for index, text in ipairs(users) do
            parts[#parts + 1] = string.format("[%d]\n%s\n", index, text)
        end
    end

    local tools = collect_recent_tools(context or {}, action.call_id)
    if #tools > 0 then
        parts[#parts + 1] = "\n最近工具调用摘要（不含工具输出）\n"
        for _, line in ipairs(tools) do
            parts[#parts + 1] = line .. "\n"
        end
    end

    parts[#parts + 1] = "\n本次动作\n"
    append_field(parts, "工具", action.name)
    if type(action.reason) == "string" and action.reason ~= "" then
        append_field(parts, "执行意图", truncate_utf8(action.reason, MAX_REASON_BYTES))
    end
    append_field(parts, "工作区", action.workspace)
    append_field(parts, "实际工作目录", action.cwd)
    append_field(parts, "目标网址", action.target_url or action.browser_url)
    for _, path in ipairs(action.paths or {}) do append_field(parts, "目标路径", path) end
    append_field(parts, "执行超时毫秒", action.timeout)
    append_field(parts, "输出 token 上限", action.max_tokens)
    -- 原始参数已经过执行器校验，直接保留模型给出的文本，不再重新编码。
    append_field(parts, "原始参数", action.arguments)
    return table.concat(parts)
end

---@param action table
---@param context table
---@param run agent.Run
---@return boolean
---@return string
function Judge:decide(action, context, run)
    if run.cancelled then return false, "任务已停止" end
    local input = permission_input(action, context)
    local owner = run.owner
    local callbacks = {
        on_text = function() end,
        on_rollback_partial = function() end,
        on_retry_notice = (owner and type(owner.set_status_notice) == "function")
            and function(notice) owner:set_status_notice(run, notice) end or nil,
        refresh_attempt = (owner and type(owner.refresh_llm_for_retry) == "function")
            and function()
                local refreshed_cfg, fatal_err = owner:refresh_llm_for_retry(nil, "permission")
                if fatal_err then return nil, nil, fatal_err end
                if type(refreshed_cfg) == "table" then
                    return self:llm_config(refreshed_cfg), { text = DECISION_FORMAT }, nil
                end
                return nil, { text = DECISION_FORMAT }, nil
            end or nil,
    }
    local ok, result, err = pcall(function()
        return self.llm:stream(Prompts.permission_messages(self.templates, input),
            callbacks, run, { text = DECISION_FORMAT })
    end)
    if run.cancelled then return false, "任务已停止" end
    if not ok or not result then
        log.failure("agent.permission", "decide", require("agent.run").reason(ok and err or result))
        return false, "权限模型请求失败，已阻止执行"
    end
    local decoded_ok, decision = pcall(cjson.decode, result)
    if not decoded_ok or type(decision) ~= "table"
        or type(decision.allowed) ~= "boolean"
        or type(decision.reason) ~= "string"
        or not decision.reason:match("%S")
        or not utf8.len(decision.reason)
        or #decision.reason > 4096 then
        log.failure("agent.permission", "decide", "权限模型响应格式无效")
        return false, "权限模型响应无效，已阻止执行"
    end
    return decision.allowed, decision.reason
end

return Judge
