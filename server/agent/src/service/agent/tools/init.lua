local _, module_file = ...
local class = require("class")
local cjson = require("cjson")
local Arguments = require("agent.tools.arguments")
local lfs = require("lfs")
local Runtime = require("agent.tools.runtime")
local Judge = require("agent.permission.llm_judge")
local rules = require("agent.permission.rules")
local log = require("log")

---@class agent.ToolConfig
---@field sandbox_backend ("bubblewrap"|"landlock")?
---@field tcp_ports string?
---@field web_host_port integer?
---@field browser_handler (fun(task: table, run: agent.Run, record: agent.ToolCall): table)?
---@field workspace_root string
---@field timeout_ms integer
---@field max_processes integer
---@field max_output_bytes integer

---@class agent.PermissionConfig
---@field rules_enabled boolean
---@field timeout_ticks integer
---@field deny_patterns string[]?

---@class agent.ToolCall
---@field id string
---@field name string
---@field arguments string
---@field status string
---@field output string
---@field run_id string
---@field position integer?
---@field permission_reason string?
---@field permission_mode string?
---@field permission_allowed boolean? 权限最终判定是否允许；未判定时为 nil
---@field working_directory string?
---@field process_id string?
---@field exit_code integer?
---@field truncated boolean?
---@field changed_files string[]?
---@field patch_diffs agent.PatchFileDiff[]?
---@field patch_diff_omitted boolean?
---@field error string?

---@class agent.PatchFileDiff
---@field path string
---@field operation string
---@field move_to string?
---@field unified_diff string

---@class agent.ToolRegistry
---@field specs table[] 按模块文件名排序的模型描述
---@field by_name table<string, table> 工具名到模块表，热修后从表中取方法

---@class agent.Tools
---@field registry agent.ToolRegistry
---@field root string
---@field config agent.ToolConfig
---@field permission agent.PermissionConfig
---@field owner agent.session.AgentSession?
---@field session_id string
---@field runtime agent.ToolRuntime
---@field judge agent.PermissionJudge
local Tools = class()

---@param options agent.Options
---@param llm_config llm.Config
function Tools:ctor(options, llm_config)
    self.registry = options.tool_registry
    self.root, self.config, self.permission = options.workspace, options.tools, options.permission
    self.owner, self.session_id = options.owner, options.session_id
    self.runtime = Runtime.new(options)
    self.judge = Judge:new(llm_config, self.permission, options.prompt_templates)
end

function Tools:set_llm(llm_config)
    self.judge:set_llm(llm_config)
end

---按文件名排序，每个服务实例首次使用时构建完整注册表。
---@return agent.ToolRegistry
function Tools.discover()
    local directory = module_file:match("^(.*/)") .. "buildin"
    local files = {}
    for file in lfs.dir(directory) do
        if file:match("%.lua$") and lfs.symlinkattributes(directory .. "/" .. file, "mode") == "file" then
            files[#files + 1] = file
        end
    end
    table.sort(files)
    local registry = { specs = {}, by_name = {} }
    for _, file in ipairs(files) do
        local path = directory .. "/" .. file
        local module = "agent.tools.buildin." .. assert(file:match("^([%w_]+)%.lua$"), "工具模块文件名无效: " .. path)
        local ok, tool = pcall(require, module)
        assert(ok, "工具加载失败 " .. path .. ": " .. tostring(tool))
        assert(type(tool) == "table" and type(tool.prepare) == "function" and type(tool.execute) == "function",
            "工具缺少 prepare 或 execute 方法: " .. path)
        Arguments.check_spec(tool.spec, path)
        local name = tool.spec.name
        assert(not registry.by_name[name], "工具名重复: " .. name .. " (" .. path .. ")")
        registry.by_name[name] = tool
        registry.specs[#registry.specs + 1] = tool.spec
    end
    log.info("agent.tools", "discover", "内置工具目录=%s 工具数=%d", directory, #files)
    return registry
end

function Tools:publish(run, record)
    if self.owner then self.owner:_on_tool_update(run.message_id, record) end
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
        if bytes > 60 * 1024 then return nil end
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
        action.arguments = call.arguments
        record.working_directory = action.cwd or self.root
        record.permission_mode = action.mode
        record.status = "judging"
        self:publish(run, record)
        local allowed, reason = rules.check(action, self.permission)
        if allowed then allowed, reason = self.judge:decide(action, context, run) end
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
        record.permission_mode = action.mode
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
        local detail = tostring(result):match("^[^\n]+") or "未知错误"
        detail = detail:gsub("^.-:%d+:%s*", "")
        record.status, record.error = "failed", "工具执行失败: " .. detail
        log.failure("agent.tools", "execute name=" .. tostring(call.name), result)
        result = { ok = false, error = record.error }
    end
    self:publish(run, record)
    return result
end

local MAX_IMAGE_DATA_URL_BYTES = 768 * 1024

---将工具执行结果转为 OpenAI Responses API 的 function_call_output.output 格式。
---带合法截图数据时返回多模态数组，普通结果返回 JSON 字符串，实时执行与历史恢复保持一致。
---@param result table
---@return string|table[]
function Tools.format_model_output(result)
    if type(result) ~= "table" then return cjson.encode(result) end
    local image_url = result._image_url
    if type(image_url) == "string" and #image_url <= MAX_IMAGE_DATA_URL_BYTES
        and image_url:match("^data:image/[%w%+%-]+;base64,[A-Za-z0-9+/=]+$") then
        local payload = table.copy(result)
        payload._image_url = nil
        return {
            { type = "input_text",  text = cjson.encode(payload) },
            { type = "input_image", image_url = image_url }
        }
    end
    if image_url ~= nil then
        local payload = table.copy(result)
        payload._image_url = nil
        return cjson.encode(payload)
    end
    return cjson.encode(result)
end

function Tools:close()
    self.runtime:close()
end

return Tools
