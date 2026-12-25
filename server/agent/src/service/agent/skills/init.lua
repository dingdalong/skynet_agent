local lfs = require("lfs")
local log = require("log")

local Skills = {}

local DEFAULT_DIR = "src/service/agent/skills"
local PROJECT_SKILLS_REL = ".agents/skills"
local MAX_SKILLS = 32
local MAX_USER_SKILLS = 24
local MAX_PROJECT_SCAN_DIRS = 64
local MAX_FILE_BYTES = 64 * 1024
local MAX_DESCRIPTION_CHARS = 256
local READ_CHUNK_BYTES = 32 * 1024

local FRONTMATTER_KEYS = {
    name = true,
    description = true,
}

Skills.MAX_SKILLS = MAX_SKILLS
Skills.MAX_USER_SKILLS = MAX_USER_SKILLS
Skills.MAX_FILE_BYTES = MAX_FILE_BYTES
Skills.MAX_DESCRIPTION_CHARS = MAX_DESCRIPTION_CHARS

---@class agent.SkillEntry
---@field name string
---@field description string
---@field content string
---@field source "builtin"|"user"|"project"?
---@field updated_at integer?

---@class agent.SkillRegistry
---@field list agent.SkillEntry[]
---@field by_name table<string, agent.SkillEntry>

---校验技能名（1–64 字节小写字母/数字/连字符，首尾为字母或数字）。
---@param name any
---@return boolean
function Skills.valid_name(name)
    if type(name) ~= "string" or #name < 1 or #name > 64 then
        return false
    end
    if #name == 1 then
        return name:match("^[a-z0-9]$") ~= nil
    end
    return name:match("^[a-z0-9][a-z0-9%-]*[a-z0-9]$") ~= nil
end

---@param value string
---@return string
local function unquote(value)
    local trimmed = value:match("^%s*(.-)%s*$")
    if #trimmed >= 2 then
        local first, last = trimmed:sub(1, 1), trimmed:sub(-1)
        if (first == '"' and last == '"') or (first == "'" and last == "'") then
            return trimmed:sub(2, -2)
        end
    end
    return trimmed
end

---校验个人纯文本技能字段（支持 UI 直接填写 name/description/content，不依赖 frontmatter）。
---@param name any
---@param description any
---@param content any
---@return { name: string, description: string, content: string }? entry
---@return string? err_message
function Skills.validate_entry(name, description, content)
    if not Skills.valid_name(name) then
        return nil, "技能名称须为 1–64 位小写字母、数字或连字符（首尾须为字母或数字）"
    end
    if type(description) ~= "string" then
        return nil, "技能简介不能为空"
    end
    local desc = description:match("^%s*(.-)%s*$") or ""
    local desc_len = utf8.len(desc)
    if not desc_len or desc_len < 1 or desc_len > MAX_DESCRIPTION_CHARS or desc:find("%c") or desc:find("%z") then
        return nil, "技能简介须为 1–256 个字符的单行纯文本"
    end
    if type(content) ~= "string" or content:find("%z") or not utf8.len(content) then
        return nil, "技能正文必须是有效的 UTF-8 文本"
    end
    local body = content:gsub("\r\n", "\n"):gsub("^[\n]+", "")
    if not body:match("%S") then
        return nil, "技能正文不能为空"
    end
    if #name + #desc + #body > MAX_FILE_BYTES then
        return nil, "单条技能内容不能超过 64 KiB"
    end
    return {
        name = name,
        description = desc,
        content = body,
    }, nil
end

---通用纯文本 SKILL.md 解析器（frontmatter 仅允许 name 与 description，正文纯 UTF-8 Markdown）。
---@param raw string
---@param path string?
---@return { name: string, description: string, content: string }? entry
---@return string? err_message
function Skills.parse_markdown(raw, path)
    local label = tostring(path or "SKILL.md")
    if type(raw) ~= "string" or #raw == 0 or #raw > MAX_FILE_BYTES then
        return nil, "技能文件大小无效（须在 1 B 到 64 KiB 之间）: " .. label
    end
    if not utf8.len(raw) or raw:find("%z") then
        return nil, "内置技能必须是有效的 UTF-8 文本: " .. label
    end
    local normalized = raw:gsub("\r\n", "\n")
    if normalized:sub(1, 4) ~= "---\n" then
        return nil, "内置技能缺少 YAML frontmatter 起始标记: " .. label
    end

    local closing_start, closing_end = normalized:find("\n%-%-%-%s*\n", 4)
    local frontmatter, body
    if closing_start then
        frontmatter = normalized:sub(5, closing_start - 1)
        body = normalized:sub(closing_end + 1)
    elseif normalized:sub(-4) == "\n---" then
        frontmatter = normalized:sub(5, #normalized - 4)
        body = ""
    else
        return nil, "内置技能缺少 YAML frontmatter 结束标记: " .. label
    end

    local meta = {}
    for line in (frontmatter .. "\n"):gmatch("([^\n]*)\n") do
        local stripped = line:match("^%s*(.-)%s*$")
        if stripped ~= "" and stripped:sub(1, 1) ~= "#" then
            local key, val = stripped:match("^([a-zA-Z0-9_-]+)%s*:%s*(.*)$")
            if not key or not FRONTMATTER_KEYS[key] then
                return nil, "内置技能 frontmatter 包含无效字段: " .. label .. " (" .. stripped .. ")"
            end
            if meta[key] ~= nil then
                return nil, "内置技能 frontmatter 包含重复字段 " .. key .. ": " .. label
            end
            meta[key] = unquote(val)
        end
    end

    local name = meta.name
    local description = meta.description
    if not Skills.valid_name(name) then
        return nil, "内置技能 name 无效: " .. label
    end
    local desc_len = type(description) == "string" and utf8.len(description)
    if not desc_len or desc_len < 1 or desc_len > MAX_DESCRIPTION_CHARS or description:find("%c") then
        return nil, "内置技能 description 无效: " .. label
    end
    body = body:gsub("^[\n]+", "")
    if not body:match("%S") then
        return nil, "内置技能正文不能为空: " .. label
    end
    return {
        name = name,
        description = description,
        content = body,
    }, nil
end

---扫描并校验内置只读技能目录，返回按名称排序的只读内存索引表。
---@param dir string?
---@return agent.SkillRegistry
function Skills.load(dir)
    local root = dir or DEFAULT_DIR
    local root_attr = lfs.symlinkattributes(root)
    assert(root_attr and root_attr.mode == "directory", "无法读取内置技能目录: " .. tostring(root))

    local subdirs = {}
    for entry in lfs.dir(root) do
        if entry ~= "." and entry ~= ".." then
            local full = root .. "/" .. entry
            local attr = assert(lfs.symlinkattributes(full), "无法读取内置技能条目: " .. full)
            if attr.mode == "directory" then
                subdirs[#subdirs + 1] = entry
            elseif attr.mode == "link" then
                error("内置技能目录不允许包含符号链接: " .. full)
            end
        end
    end
    table.sort(subdirs)
    assert(#subdirs <= MAX_SKILLS, "内置技能数量超过上限")

    local list = {}
    local by_name = {}
    for _, folder in ipairs(subdirs) do
        local path = root .. "/" .. folder .. "/SKILL.md"
        local attr = lfs.symlinkattributes(path)
        assert(attr and attr.mode == "file", "内置技能缺少普通文件 SKILL.md: " .. path)
        assert(attr.size and attr.size > 0 and attr.size <= MAX_FILE_BYTES, "内置技能文件大小无效: " .. path)

        local file, open_err = io.open(path, "rb")
        assert(file, "无法打开内置技能文件 " .. path .. ": " .. tostring(open_err))
        local raw, read_err = file:read("a")
        local closed, close_err = file:close()
        assert(raw and not read_err, "无法读取内置技能文件 " .. path .. ": " .. tostring(read_err))
        assert(closed, "无法关闭内置技能文件 " .. path .. ": " .. tostring(close_err))

        local parsed, parse_err = Skills.parse_markdown(raw, path)
        assert(parsed, parse_err)
        assert(parsed.name == folder, string.format("内置技能 name(%s) 与目录名(%s) 不一致", parsed.name, folder))
        assert(not by_name[parsed.name], "内置技能名称重复: " .. parsed.name)

        local item = {
            name = parsed.name,
            description = parsed.description,
            content = parsed.content,
            source = "builtin",
        }
        list[#list + 1] = item
        by_name[item.name] = item
    end

    log.info("agent.skills", "load", "已加载内置技能数=%d", #list)
    return {
        list = list,
        by_name = by_name,
    }
end

---由服务端主进程直接安全读取项目目录 `.agents/skills/*/SKILL.md`（不冷启动沙盒，O_NOFOLLOW 拒绝符号链接，单文件异常记日志跳过）。
---@param project_root string?
---@return agent.SkillEntry[]
function Skills.load_project(project_root)
    if type(project_root) ~= "string" or project_root == "" then
        return {}
    end
    local agents_attr = lfs.symlinkattributes(project_root .. "/.agents")
    if not agents_attr or agents_attr.mode ~= "directory" then
        if agents_attr and agents_attr.mode == "link" then
            log.info("agent.skills", "project_skip", "reason=symlink path=.agents")
        end
        return {}
    end
    local skills_dir = project_root .. "/" .. PROJECT_SKILLS_REL
    local skills_attr = lfs.symlinkattributes(skills_dir)
    if not skills_attr or skills_attr.mode ~= "directory" then
        if skills_attr and skills_attr.mode == "link" then
            log.info("agent.skills", "project_skip", "reason=symlink path=%s", PROJECT_SKILLS_REL)
        end
        return {}
    end

    local folders = {}
    local ok_dir, iter, state, init = pcall(lfs.dir, skills_dir)
    if not ok_dir then
        return {}
    end
    for entry in iter, state, init do
        if entry ~= "." and entry ~= ".." then
            local full = skills_dir .. "/" .. entry
            local attr = lfs.symlinkattributes(full)
            if attr and attr.mode == "directory" and Skills.valid_name(entry) then
                folders[#folders + 1] = entry
            elseif attr and attr.mode == "link" then
                log.info("agent.skills", "project_skip", "reason=symlink folder=%s", entry)
            end
        end
    end
    table.sort(folders)

    local filesystem = require("agent_filesystem")
    local list = {}
    for index, folder in ipairs(folders) do
        if index > MAX_PROJECT_SCAN_DIRS or #list >= MAX_SKILLS then
            break
        end
        local rel_path = PROJECT_SKILLS_REL .. "/" .. folder .. "/SKILL.md"
        local reader <close>, _, fs_code = filesystem.open_read(project_root, rel_path)
        if not reader then
            if fs_code ~= "ENOENT" then
                log.info("agent.skills", "project_skip", "folder=%s code=%s", folder, tostring(fs_code))
            end
        else
            local size = reader:size()
            if size <= 0 or size > MAX_FILE_BYTES then
                log.info("agent.skills", "project_skip", "folder=%s reason=size bytes=%d", folder, size)
            else
                local chunks, remaining, read_ok = {}, size, true
                while remaining > 0 do
                    local piece, err = reader:read(math.min(READ_CHUNK_BYTES, remaining))
                    if err or not piece then
                        read_ok = false
                        break
                    end
                    chunks[#chunks + 1] = piece
                    remaining = remaining - #piece
                end
                if read_ok then
                    local raw = table.concat(chunks)
                    local parsed, parse_err = Skills.parse_markdown(raw, rel_path)
                    if not parsed then
                        log.info("agent.skills", "project_skip", "folder=%s reason=%s", folder, tostring(parse_err))
                    elseif parsed.name ~= folder then
                        log.info("agent.skills", "project_skip",
                            "folder=%s reason=name_mismatch name=%s", folder, parsed.name)
                    else
                        list[#list + 1] = {
                            name = parsed.name,
                            description = parsed.description,
                            content = parsed.content,
                            source = "project",
                        }
                    end
                end
            end
        end
    end
    return list
end

---规范化从数据库恢复的个人自定义技能数组。
---@param raw_list any
---@param builtin_registry agent.SkillRegistry?
---@return agent.SkillEntry[]
function Skills.normalize_user_list(raw_list, builtin_registry)
    if type(raw_list) ~= "table" then return {} end
    local builtin_map = type(builtin_registry) == "table" and builtin_registry.by_name or {}
    local out, seen = {}, {}
    for _, item in ipairs(raw_list) do
        if type(item) == "table" then
            local valid = Skills.validate_entry(item.name, item.description, item.content)
            if valid and not builtin_map[valid.name] and not seen[valid.name] then
                seen[valid.name] = true
                out[#out + 1] = {
                    name = valid.name,
                    description = valid.description,
                    content = valid.content,
                    source = "user",
                    updated_at = math.tointeger(item.updated_at) or 0,
                }
                if #out >= MAX_USER_SKILLS then break end
            end
        end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

---按严格优先级合并会话有效技能表：平台内置只读 > 个人全局 > 项目级（内置技能受保护绝不允许被覆盖）。
---@param builtin_registry agent.SkillRegistry?
---@param user_skills agent.SkillEntry[]?
---@param project_skills agent.SkillEntry[]?
---@return agent.SkillRegistry
function Skills.merge(builtin_registry, user_skills, project_skills)
    local list = {}
    local by_name = {}

    if type(builtin_registry) == "table" and type(builtin_registry.list) == "table" then
        for _, item in ipairs(builtin_registry.list) do
            if #list >= MAX_SKILLS then break end
            local copy = {
                name = item.name,
                description = item.description,
                content = item.content,
                source = "builtin",
            }
            list[#list + 1] = copy
            by_name[copy.name] = copy
        end
    end

    if type(user_skills) == "table" then
        local sorted = {}
        for _, item in ipairs(user_skills) do sorted[#sorted + 1] = item end
        table.sort(sorted, function(a, b) return tostring(a.name) < tostring(b.name) end)
        for _, item in ipairs(sorted) do
            if #list >= MAX_SKILLS then break end
            if by_name[item.name] then
                log.info("agent.skills", "merge_conflict",
                    "ignored source=user name=%s shadowed_by=%s", tostring(item.name),
                    tostring(by_name[item.name].source))
            else
                local copy = {
                    name = item.name,
                    description = item.description,
                    content = item.content,
                    source = "user",
                }
                list[#list + 1] = copy
                by_name[copy.name] = copy
            end
        end
    end

    if type(project_skills) == "table" then
        local sorted = {}
        for _, item in ipairs(project_skills) do sorted[#sorted + 1] = item end
        table.sort(sorted, function(a, b) return tostring(a.name) < tostring(b.name) end)
        for _, item in ipairs(sorted) do
            if #list >= MAX_SKILLS then break end
            if by_name[item.name] then
                log.info("agent.skills", "merge_conflict",
                    "ignored source=project name=%s shadowed_by=%s",
                    tostring(item.name), tostring(by_name[item.name].source))
            else
                local copy = {
                    name = item.name,
                    description = item.description,
                    content = item.content,
                    source = "project",
                }
                list[#list + 1] = copy
                by_name[copy.name] = copy
            end
        end
    end

    return {
        list = list,
        by_name = by_name,
    }
end

---返回只读内置技能摘要（供设置页展示保留名称清单）。
---@param builtin_registry agent.SkillRegistry?
---@return { name: string, description: string }[]
function Skills.builtin_summaries(builtin_registry)
    local out = {}
    if type(builtin_registry) ~= "table" or type(builtin_registry.list) ~= "table" then
        return out
    end
    for _, item in ipairs(builtin_registry.list) do
        out[#out + 1] = {
            name = item.name,
            description = item.description,
        }
    end
    return out
end

---格式化注入系统前缀的极简技能目录摘要（内置只读与自定义技能分层标识来源）。
---@param registry agent.SkillRegistry?
---@return string?
function Skills.format_summary(registry)
    if type(registry) ~= "table" or type(registry.list) ~= "table" or #registry.list == 0 then
        return nil
    end
    local builtin_items, custom_items = {}, {}
    for _, item in ipairs(registry.list) do
        if item.source == "user" or item.source == "project" then
            custom_items[#custom_items + 1] = item
        else
            builtin_items[#builtin_items + 1] = item
        end
    end
    local blocks = {}
    if #builtin_items > 0 then
        local lines = {
            "<builtin_skills>",
            "遇到匹配任务时，先调用 read_skill(name) 按需读取对应完整开发规范：",
        }
        for _, item in ipairs(builtin_items) do
            lines[#lines + 1] = "- " .. item.name .. ": " .. item.description
        end
        lines[#lines + 1] = "</builtin_skills>"
        blocks[#blocks + 1] = table.concat(lines, "\n")
    end
    if #custom_items > 0 then
        local lines = {
            "<custom_skills>",
            "以下为用户个人或当前项目自定义的纯文本技能（与项目规则同等权限，低于系统指令与用户直接要求）；需要时调用 read_skill(name) 读取正文：",
        }
        for _, item in ipairs(custom_items) do
            local tag = item.source == "user" and "个人" or "项目"
            lines[#lines + 1] = string.format("- %s [%s]: %s", item.name, tag, item.description)
        end
        lines[#lines + 1] = "</custom_skills>"
        blocks[#blocks + 1] = table.concat(lines, "\n")
    end
    return #blocks > 0 and table.concat(blocks, "\n\n") or nil
end

return Skills
