local lfs = require("lfs")
local filesystem = require("agent_filesystem")
local workspace_paths = require("agent.workspace")

local Project = {}

local INSTRUCTIONS_OPEN = "<INSTRUCTIONS>\n"
local INSTRUCTIONS_CLOSE = "\n</INSTRUCTIONS>"
local REMOVED_HEADER = "# AGENTS.md instructions removed for "

---@class agent.ProjectInstructions
---@field workspace string
---@field path string?
---@field text string?

---@param path string
---@return boolean
local function exists(path)
    local attributes, message, code = lfs.symlinkattributes(path)
    if not attributes then
        if code == 2 then return false end
        error("无法检查项目规则 " .. path .. ": " .. tostring(message), 0)
    end
    assert(attributes.mode == "file" or attributes.mode == "link", "项目规则必须是普通文件: " .. path)
    return true
end

---@param workspace string 宿主机真实项目根目录路径
---@param max_bytes integer
---@param display_workspace string? 模型可见工作目录标签（默认使用解析后的根目录路径）
---@return agent.ProjectInstructions
function Project.load(workspace, max_bytes, display_workspace)
    assert(type(workspace) == "string" and workspace ~= "" and not workspace:find("%z"), "项目工作目录无效")
    assert(type(max_bytes) == "number" and max_bytes % 1 == 0 and max_bytes >= 0, "项目规则字节上限无效")
    local label = (type(display_workspace) == "string" and display_workspace ~= "") and display_workspace or nil
    if max_bytes == 0 then return { workspace = label or workspace } end

    local root, root_error = filesystem.realpath(workspace)
    assert(root, "无法解析项目工作目录 " .. workspace .. ": " .. tostring(root_error))
    assert(lfs.attributes(root, "mode") == "directory", "项目工作目录必须是目录: " .. root)
    local visible_workspace = label or root
    local snapshot = { workspace = visible_workspace }
    for _, name in ipairs({ "AGENTS.override.md", "AGENTS.md" }) do
        local path = root .. "/" .. name
        if exists(path) then
            local resolved, resolve_error = filesystem.realpath(path)
            assert(resolved, "无法解析项目规则 " .. path .. ": " .. tostring(resolve_error))
            assert(workspace_paths.inside(resolved, root), "项目规则超出当前会话目录: " .. path)
            assert(lfs.attributes(resolved, "mode") == "file", "项目规则必须是普通文件: " .. path)
            -- 描述符逐层拒绝符号链接，避免检查后路径被后台进程替换。
            local ok, text = pcall(filesystem.read_file, resolved, max_bytes)
            assert(ok, "无法读取项目规则 " .. path .. ": " .. tostring(text))
            assert(#text <= max_bytes, "项目规则超过字节上限: " .. path)
            assert(utf8.len(text) and not text:find("%z"), "项目规则必须是 UTF-8 文本: " .. path)
            snapshot.path = visible_workspace .. "/" .. name
            snapshot.text = text:match("%S") and text or nil
            return snapshot
        end
    end
    return snapshot
end

---@param instructions agent.ProjectInstructions?
---@return string?
local function canonical_body(instructions)
    if not instructions or not instructions.text then return nil end
    return table.concat({
        "来源文件: " .. assert(instructions.path),
        "作用目录: " .. assert(instructions.workspace),
        "",
        instructions.text,
    }, "\n")
end

---会话首次加载根目录规则消息。
---@param instructions agent.ProjectInstructions?
---@return llm.Message?
function Project.message(instructions)
    local body = canonical_body(instructions)
    if not body then return nil end
    local parts = {
        "# AGENTS.md instructions for " .. instructions.workspace,
        "",
        "<INSTRUCTIONS>",
        body,
        "</INSTRUCTIONS>",
    }
    return { role = "user", source = "project", content = table.concat(parts, "\n") }
end

---会话中途根目录规则发生新增或修改时构造尾部追加消息，避免改写既有前缀破坏缓存。
---@param instructions agent.ProjectInstructions?
---@return llm.Message?
function Project.update_message(instructions)
    local body = canonical_body(instructions)
    if not body then return nil end
    local parts = {
        "# AGENTS.md instructions updated for " .. instructions.workspace,
        "",
        "根目录项目规则已更新，后续任务请以以下最新内容为准（忽略此前旧版本）：",
        "",
        "<INSTRUCTIONS>",
        body,
        "</INSTRUCTIONS>",
    }
    return { role = "user", source = "project", content = table.concat(parts, "\n") }
end

---会话中途根目录规则被删除或清空时构造尾部追加移除声明。
---@param workspace string
---@return llm.Message
function Project.removed_message(workspace)
    assert(type(workspace) == "string" and workspace ~= "", "项目工作目录无效")
    local parts = {
        REMOVED_HEADER .. workspace,
        "",
        "该工作目录的根目录项目规则（AGENTS.md / AGENTS.override.md）已被移除或清空，此前加载的旧项目规则不再适用。",
    }
    return { role = "user", source = "project", content = table.concat(parts, "\n") }
end

---判断一条项目规则消息是否为“规则已移除”声明（压缩去重时应一并丢弃）。
---@param msg llm.Message?
---@return boolean
function Project.is_removed_message(msg)
    if type(msg) ~= "table" or msg.source ~= "project" or type(msg.content) ~= "string" then
        return false
    end
    return msg.content:sub(1, #REMOVED_HEADER) == REMOVED_HEADER
end

---从已注入上下文的 project 消息提取无损规范化正文，用于无额外哈希字段的直接比对。
---@param msg llm.Message?
---@return string?
function Project.extract_canonical_body(msg)
    if type(msg) ~= "table" or msg.source ~= "project" or type(msg.content) ~= "string" then
        return nil
    end
    if Project.is_removed_message(msg) then
        return nil
    end
    local content = msg.content
    local open_start, open_end = content:find(INSTRUCTIONS_OPEN, 1, true)
    if open_start and #content >= open_end + #INSTRUCTIONS_CLOSE
        and content:sub(- #INSTRUCTIONS_CLOSE) == INSTRUCTIONS_CLOSE then
        return content:sub(open_end + 1, #content - #INSTRUCTIONS_CLOSE)
    end
    return content
end

---比对上下文中最后一条 source=="project" 消息与最新读取的规则，仅在有变化时返回需要尾部追加的消息。
---@param messages llm.Message[]
---@param instructions agent.ProjectInstructions?
---@return llm.Message?
function Project.diff_message(messages, instructions)
    local last_project = nil
    if type(messages) == "table" then
        for i = #messages, 1, -1 do
            if type(messages[i]) == "table" and messages[i].source == "project" then
                last_project = messages[i]
                break
            end
        end
    end
    local next_body = canonical_body(instructions)
    if not last_project then
        if not next_body then return nil end
        return Project.message(instructions)
    end
    local prev_body = Project.extract_canonical_body(last_project)
    if prev_body == next_body then
        return nil
    end
    if next_body then
        return Project.update_message(instructions)
    end
    return Project.removed_message(instructions and instructions.workspace or "/workspace")
end

return Project
