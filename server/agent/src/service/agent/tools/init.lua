local class = require("class")
local cjson = require("cjson")
local Arguments = require("agent.tools.arguments")
local Judge = require("agent.permission.llm_judge")
local log = require("log")

local TOOL_DISPLAY_BUDGET = 32 * 1024
local PATCH_DIFF_MAX_BYTES = 24 * 1024
local TRUNCATED_MARKER = "\n…（展示已截断）"

---首写前必须建立可用检查点的独占写入工具集合。
local CHECKPOINT_TOOLS = {
    apply_patch = true,
    exec_command = true,
    browser = true,
}

---内置工具静态注册列表（按名称排序，避免运行时扫描目录）。
local builtin_modules = {
    "agent.tools.buildin.ai_review_release",
    "agent.tools.buildin.app_repo",
    "agent.tools.buildin.apply_patch",
    "agent.tools.buildin.ask_user",
    "agent.tools.buildin.browser",
    "agent.tools.buildin.cancel_task",
    "agent.tools.buildin.deploy_test_app",
    "agent.tools.buildin.exec_command",
    "agent.tools.buildin.find_files",
    "agent.tools.buildin.get_test_logs",
    "agent.tools.buildin.grep_search",
    "agent.tools.buildin.inspect_video",
    "agent.tools.buildin.message_subagent",
    "agent.tools.buildin.read_file",
    "agent.tools.buildin.read_skill",
    "agent.tools.buildin.spawn_subagent",
    "agent.tools.buildin.submit_release",
    "agent.tools.buildin.update_plan",
    "agent.tools.buildin.wait_tasks",
    "agent.tools.buildin.web_fetch",
    "agent.tools.buildin.workflow_get_state",
    "agent.tools.buildin.workflow_propose_changes",
}

---只读子智能体允许使用的工具白名单（严禁写入、嵌套派发、串行过审 web_fetch 与 ffmpeg 视频抽帧）。
local READONLY_SUBAGENT_TOOLS = {
    "find_files",
    "get_test_logs",
    "grep_search",
    "read_file",
    "read_skill",
}

---工作台规划指挥官严格白名单：只读工具 + ask_user + 两把工作台工具（绝不包含任何代码写入/命令/发布工具）。
local WORKFLOW_COMMANDER_TOOLS = {
    "find_files",
    "get_test_logs",
    "grep_search",
    "read_file",
    "read_skill",
    "ask_user",
    "workflow_get_state",
    "workflow_propose_changes",
}

---仅限工作台规划指挥官使用的专属工具（普通对话与自动编排轮次自动剔除）。
local WORKFLOW_ONLY_TOOLS = {
    workflow_get_state = true,
    workflow_propose_changes = true,
}

---@class agent.ToolConfig
---@field sandbox_addr string?
---@field sandbox_token string?
---@field sandbox_template string?
---@field app_id string?
---@field workspace_root string
---@field timeout_ms integer
---@field max_processes integer
---@field max_output_bytes integer

---@class agent.PermissionConfig
---@field timeout_ticks integer

---@class agent.ToolCall
---@field id string
---@field name string
---@field arguments string
---@field status string
---@field output string
---@field run_id string
---@field position integer?
---@field permission_reason string?
---@field permission_allowed boolean? 权限最终判定是否允许；未判定时为 nil
---@field working_directory string?
---@field process_id string?
---@field exit_code integer?
---@field truncated boolean?
---@field changed_files string[]?
---@field image_paths string[]?
---@field patch_diffs agent.PatchFileDiff[]?
---@field patch_diff_omitted boolean?
---@field error string?

---@class agent.PatchFileDiff
---@field path string
---@field operation string
---@field move_to string?
---@field unified_diff string

---@class agent.ToolRegistry
---@field specs table[] 按静态注册顺序排列的模型描述
---@field by_name table<string, table> 工具名到模块表，热修后从表中取方法

---@class agent.Tools
---@field registry agent.ToolRegistry
---@field root string
---@field config agent.ToolConfig
---@field permission agent.PermissionConfig
---@field owner agent.session.AgentSession?
---@field session_id string
---@field runtime agent.tools.Runtime
---@field shared_runtime boolean
---@field judge agent.PermissionJudge
local Tools = class()

Tools.READONLY_SUBAGENT_TOOLS = READONLY_SUBAGENT_TOOLS
Tools.WORKFLOW_COMMANDER_TOOLS = WORKFLOW_COMMANDER_TOOLS
Tools.WORKFLOW_ONLY_TOOLS = WORKFLOW_ONLY_TOOLS

---@param options agent.Options
---@param llm_config llm.Config
function Tools:ctor(options, llm_config)
    self.registry = options.tool_registry
    self.root, self.config, self.permission = options.workspace, options.tools, options.permission
    self.owner, self.session_id = options.owner, options.session_id
    self.shared_runtime = options.shared_runtime == true
    self.runtime = options.runtime or require("agent.tools.runtime"):new(options)
    self.judge = Judge:new(llm_config, self.permission, options.prompt_templates)
end

function Tools:set_llm(llm_config)
    self.judge:set_llm(llm_config)
end

---按 UTF-8 字符边界切取不超过 max_bytes 的前缀并返回剩余部分。
---@param text string
---@param max_bytes integer
---@return string, string
function Tools.utf8_prefix(text, max_bytes)
    if type(text) ~= "string" then return "", "" end
    if #text <= max_bytes then return text, "" end
    if max_bytes <= 0 then return "", text end
    local cut = max_bytes
    while cut > 0 do
        local byte = text:byte(cut)
        if byte < 128 then
            break
        elseif byte >= 192 then
            local char_len = byte < 224 and 2 or byte < 240 and 3 or 4
            if cut + char_len - 1 <= max_bytes then
                cut = cut + char_len - 1
            else
                cut = cut - 1
            end
            break
        end
        cut = cut - 1
    end
    return text:sub(1, cut), text:sub(cut + 1)
end

---按 UTF-8 字符边界安全截断文本，确保总字节数不超过 max_bytes。
---@param text string?
---@param max_bytes integer
---@param marker string?
---@return string, boolean
function Tools.truncate_utf8(text, max_bytes, marker)
    if type(text) ~= "string" then return "", false end
    if #text <= max_bytes then return text, false end
    marker = marker or TRUNCATED_MARKER
    if max_bytes <= #marker then return "", true end
    local head = Tools.utf8_prefix(text, max_bytes - #marker)
    return head .. marker, true
end

---@param diffs agent.PatchFileDiff[]?
---@return integer
local function patch_diffs_size(diffs)
    if type(diffs) ~= "table" then return 0 end
    local bytes = 0
    for _, file in ipairs(diffs) do
        bytes = bytes + #(file.path or "") + #(file.operation or "")
            + #(file.move_to or "") + #(file.unified_diff or "") + 32
    end
    return bytes
end

---限制单条工具展示副本（参数、输出、diff 合计 ≤ 32 KiB），只作用于展示记录，不修改模型上下文。
---@param record agent.ToolCall
---@param budget integer?
---@return agent.ToolCall
function Tools.cap_tool_display(record, budget)
    local limit = budget or TOOL_DISPLAY_BUDGET
    local copy = table.deep_copy(record)
    if type(copy.permission_reason) == "string" and #copy.permission_reason > 2048 then
        copy.permission_reason = Tools.truncate_utf8(copy.permission_reason, 2048)
    end
    if type(copy.error) == "string" and #copy.error > 2048 then
        copy.error = Tools.truncate_utf8(copy.error, 2048)
    end
    local changed_bytes = 0
    if type(copy.changed_files) == "table" and #copy.changed_files > 0 then
        local kept = {}
        for _, path in ipairs(copy.changed_files) do
            local size = #(path or "") + 8
            if changed_bytes + size > 4096 then
                copy.truncated = true
                break
            end
            kept[#kept + 1] = path
            changed_bytes = changed_bytes + size
        end
        copy.changed_files = kept
    end
    local image_bytes = 0
    if type(copy.image_paths) == "table" and #copy.image_paths > 0 then
        local normalized = require("agent.media_image").normalize_image_paths(copy.image_paths)
        copy.image_paths = normalized
        if normalized then
            for _, path in ipairs(normalized) do
                image_bytes = image_bytes + #path + 8
            end
        end
    end
    local fixed = #(copy.id or "") + #(copy.name or "") + #(copy.status or "")
        + #(copy.permission_reason or "")
        + #(copy.error or "") + #(copy.process_id or "") + #(copy.run_id or "")
        + #(copy.working_directory or "") + changed_bytes + image_bytes + 256
    local remaining = math.max(512, limit - fixed)
    local args_len = type(copy.arguments) == "string" and #copy.arguments or 0
    local out_len = type(copy.output) == "string" and #copy.output or 0
    local diff_len = patch_diffs_size(copy.patch_diffs)
    if args_len + out_len + diff_len <= remaining then
        return copy
    end
    if type(copy.patch_diffs) == "table" and #copy.patch_diffs > 0 then
        local diff_budget = math.floor(remaining * 0.5)
        local kept, used = {}, 0
        for _, file in ipairs(copy.patch_diffs) do
            local size = #(file.path or "") + #(file.operation or "")
                + #(file.move_to or "") + #(file.unified_diff or "") + 32
            if used + size > diff_budget then
                copy.patch_diff_omitted = true
                break
            end
            kept[#kept + 1] = file
            used = used + size
        end
        if #kept == 0 then
            copy.patch_diffs = nil
            copy.patch_diff_omitted = true
        else
            copy.patch_diffs = kept
        end
        diff_len = used
    end
    local left = math.max(0, remaining - diff_len)
    if args_len + out_len > left then
        local half = math.floor(left / 2)
        local args_cap, out_cap
        if args_len <= half then
            args_cap = args_len
            out_cap = left - args_cap
        elseif out_len <= half then
            out_cap = out_len
            args_cap = left - out_cap
        else
            args_cap = half
            out_cap = left - half
        end
        if args_len > args_cap then
            copy.arguments = Tools.truncate_utf8(copy.arguments, args_cap)
            copy.truncated = true
        end
        if out_len > out_cap then
            copy.output = Tools.truncate_utf8(copy.output, out_cap)
            copy.truncated = true
        end
    end
    return copy
end

---静态加载内置工具列表并校验声明，构建服务内共享注册表。
---@param modules string[]?
---@return agent.ToolRegistry
function Tools.discover(modules)
    local list = modules or builtin_modules
    local registry = { specs = {}, by_name = {} }
    for _, module in ipairs(list) do
        local ok, tool = pcall(require, module)
        assert(ok, "工具加载失败 " .. module .. ": " .. tostring(tool))
        assert(type(tool) == "table" and type(tool.prepare) == "function" and type(tool.execute) == "function",
            "工具缺少 prepare 或 execute 方法: " .. module)
        assert(tool.supports_parallel == nil or type(tool.supports_parallel) == "boolean",
            "工具 supports_parallel 声明无效: " .. module)
        assert(tool.abort_batch_on_error == nil or type(tool.abort_batch_on_error) == "boolean",
            "工具 abort_batch_on_error 声明无效: " .. module)
        Arguments.check_spec(tool.spec, module)
        local name = tool.spec.name
        assert(not registry.by_name[name], "工具名重复: " .. name .. " (" .. module .. ")")
        registry.by_name[name] = tool
        registry.specs[#registry.specs + 1] = tool.spec
    end
    log.info("agent.tools", "discover", "已注册静态内置工具数=%d", #list)
    return registry
end

---按白名单构造受限子集工具注册表（供只读子智能体复用）。
---@param registry agent.ToolRegistry
---@param allowed_names string[]
---@return agent.ToolRegistry
function Tools.subset(registry, allowed_names)
    local allow = {}
    for _, name in ipairs(allowed_names or {}) do
        allow[name] = true
    end
    local filtered = { specs = {}, by_name = {} }
    for _, spec in ipairs(registry and registry.specs or {}) do
        if allow[spec.name] and registry.by_name[spec.name] then
            filtered.by_name[spec.name] = registry.by_name[spec.name]
            filtered.specs[#filtered.specs + 1] = spec
        end
    end
    return filtered
end

---从注册表中排除指定工具集合（供普通对话剔除工作台规划专属工具）。
---@param registry agent.ToolRegistry
---@param excluded_map table<string, boolean>
---@return agent.ToolRegistry
function Tools.without(registry, excluded_map)
    if type(registry) ~= "table" or type(excluded_map) ~= "table" then
        return registry
    end
    local has_excluded = false
    if type(registry.by_name) == "table" then
        for name, excluded in pairs(excluded_map) do
            if excluded and registry.by_name[name] ~= nil then
                has_excluded = true
                break
            end
        end
    end
    if not has_excluded then
        return registry
    end
    local filtered = { specs = {}, by_name = {} }
    for _, spec in ipairs(registry.specs or {}) do
        if not excluded_map[spec.name] and registry.by_name[spec.name] then
            filtered.by_name[spec.name] = registry.by_name[spec.name]
            filtered.specs[#filtered.specs + 1] = spec
        end
    end
    return filtered
end

---查询工具是否支持共享并发执行（未声明时默认独占串行）。
---@param name string?
---@return boolean
function Tools:supports_parallel(name)
    local tool = self.registry and self.registry.by_name and self.registry.by_name[name]
    return type(tool) == "table" and tool.supports_parallel == true
end

---查询独占工具失败时是否应阻断同轮后续其他工具执行（默认阻断，纯展示类工具可显式声明 false 豁免）。
---@param name string?
---@return boolean
function Tools:aborts_batch_on_error(name)
    local tool = self.registry and self.registry.by_name and self.registry.by_name[name]
    return not (type(tool) == "table" and tool.abort_batch_on_error == false)
end

function Tools:publish(run, record)
    if self.owner then self.owner:_on_tool_update(run.message_id, Tools.cap_tool_display(record)) end
end

local function patch_diffs(value)
    if type(value) ~= "table" or #value == 0 then return nil end
    local bytes = 0
    for _, file in ipairs(value) do
        if type(file) ~= "table" or type(file.path) ~= "string" or file.path == "" or not utf8.len(file.path)
            or (file.operation ~= "add" and file.operation ~= "delete" and file.operation ~= "update")
            or (file.move_to ~= nil and (type(file.move_to) ~= "string" or not utf8.len(file.move_to)))
            or type(file.unified_diff) ~= "string" or not utf8.len(file.unified_diff) then
            return nil
        end
        bytes = bytes + #file.path + #(file.move_to or "") + #file.unified_diff + 32
        if bytes > PATCH_DIFF_MAX_BYTES then return nil end
    end
    return value
end

---@param call llm.Message
---@param context table
---@param run agent.Run
---@param record agent.ToolCall
---@return table
function Tools:execute(call, context, run, record)
    local ok, result = xpcall(function()
        local args = cjson.decode(call.arguments)
        local tool = assert(self.registry.by_name[call.name], "未知工具: " .. tostring(call.name))
        local action = Arguments.prepare(tool, args, self.root, self.config)
        action = self.runtime:prepare(tool, action, run, record)
        action.call_id = call.call_id or call.id
        action.arguments = call.arguments
        record.working_directory = action.cwd or self.root
        if action.needs_permission ~= false then
            record.status = "judging"
            self:publish(run, record)
            local allowed, reason = self.judge:decide(action, context, run)
            -- 判定期间任务已停止：工具不会执行，不记录判定结果
            if run.cancelled then
                record.status = "cancelled"
                return { ok = false, error = "任务已停止" }
            end
            -- 记录权限最终判定结果与理由，供客户端展示
            record.permission_allowed, record.permission_reason = allowed, reason
            if not allowed then
                record.status = "denied"
                log.info("agent.permission", "denied", "session=%s tool=%s reason=%s",
                    self.session_id or "", call.name, reason)
                return { ok = false, error = reason }
            end
        elseif run.cancelled then
            record.status = "cancelled"
            return { ok = false, error = "任务已停止" }
        end
        if CHECKPOINT_TOOLS[call.name] and self.owner
            and type(self.owner.ensure_turn_checkpoint) == "function" then
            local prev_stage = run.stage
            run.stage = "checkpoint"
            local ok_cp, cp_err = self.owner:ensure_turn_checkpoint(run)
            run.stage = prev_stage
            if run.cancelled then
                record.status = "cancelled"
                return { ok = false, error = "任务已停止" }
            end
            if not ok_cp then
                record.status = "failed"
                record.error = type(cp_err) == "string" and cp_err ~= "" and cp_err
                    or "建立代码保护快照失败，已阻止修改文件；请稍后重试"
                return { ok = false, error = record.error }
            end
        end
        record.status = "running"
        self:publish(run, record)
        local execution = self.runtime:execute(tool, action, run, record)
        if tool.spec.name == "apply_patch" then
            record.patch_diffs = patch_diffs(execution.patch_diffs)
            record.patch_diff_omitted = execution.patch_diff_omitted == true
                or (execution.patch_diffs ~= nil and record.patch_diffs == nil) or nil
            -- 展示用 diff 单独保存在工具记录里，不增加模型输入或修改历史上下文。
            execution.patch_diffs, execution.patch_diff_omitted = nil, nil
        end
        return execution
    end, debug.traceback)
    if not ok then
        local Run = require("agent.run")
        if Run.is_error(result) and (result.code == "meta_persist_failed"
                or (self.runtime and self.runtime.two_step_barrier and result.code == "sandbox_capacity_full")) then
            record.status, record.error = "failed", result.message or result.code
            self:publish(run, record)
            error(result, 0)
        end
        local detail = tostring(result):match("^[^\n]+") or "未知错误"
        detail = detail:gsub("^.-:%d+:%s*", "")
        record.status, record.error = "failed", "工具执行失败: " .. detail
        log.failure("agent.tools", "execute name=" .. tostring(call.name), result)
        result = { ok = false, error = record.error }
    end
    self:publish(run, record)
    return result
end

---将工具执行结果转为 OpenAI Responses API 的 function_call_output.output 格式。
---统一经 media_image 按不可变副本路径水合多模态图片；无图片结果返回纯 JSON 字符串。
---@param result table
---@param project_root string?
---@return string|table[]
function Tools.format_model_output(result, project_root)
    if type(result) ~= "table" then return cjson.encode(result) end
    local MediaImage = require("agent.media_image")
    local clean = MediaImage.strip_result_for_persistence(result)
    local base_text = cjson.encode(clean)
    local image_paths = MediaImage.extract_result_image_paths(clean)
    if image_paths then
        local output = MediaImage.hydrate_tool_output(project_root, base_text, image_paths, false)
        return output
    end
    return base_text
end

function Tools:close()
    if not self.shared_runtime and self.runtime then
        self.runtime:close()
    end
end

return Tools
