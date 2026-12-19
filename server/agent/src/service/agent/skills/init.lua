local lfs = require("lfs")
local log = require("log")

local Skills = {}

local DEFAULT_DIR = "src/service/agent/skills"
local MAX_SKILLS = 32
local MAX_FILE_BYTES = 64 * 1024
local MAX_DESCRIPTION_CHARS = 256

local FRONTMATTER_KEYS = {
    name = true,
    description = true,
}

---@class agent.SkillEntry
---@field name string
---@field description string
---@field content string

---@class agent.SkillRegistry
---@field list agent.SkillEntry[]
---@field by_name table<string, agent.SkillEntry>

---@param name any
---@return boolean
local function valid_skill_name(name)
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

---@param raw string
---@param path string
---@return string name
---@return string description
---@return string content
local function parse_skill_markdown(raw, path)
    assert(utf8.len(raw) and not raw:find("%z"), "内置技能必须是有效的 UTF-8 文本: " .. path)
    local normalized = raw:gsub("\r\n", "\n")
    assert(normalized:sub(1, 4) == "---\n", "内置技能缺少 YAML frontmatter 起始标记: " .. path)

    local closing_start, closing_end = normalized:find("\n%-%-%-%s*\n", 4)
    local frontmatter, body
    if closing_start then
        frontmatter = normalized:sub(5, closing_start - 1)
        body = normalized:sub(closing_end + 1)
    elseif normalized:sub(-4) == "\n---" then
        frontmatter = normalized:sub(5, #normalized - 4)
        body = ""
    else
        error("内置技能缺少 YAML frontmatter 结束标记: " .. path)
    end

    local meta = {}
    for line in (frontmatter .. "\n"):gmatch("([^\n]*)\n") do
        local stripped = line:match("^%s*(.-)%s*$")
        if stripped ~= "" and stripped:sub(1, 1) ~= "#" then
            local key, val = stripped:match("^([a-zA-Z0-9_-]+)%s*:%s*(.*)$")
            assert(key and FRONTMATTER_KEYS[key], "内置技能 frontmatter 包含无效字段: " .. path .. " (" .. stripped .. ")")
            assert(meta[key] == nil, "内置技能 frontmatter 包含重复字段 " .. key .. ": " .. path)
            meta[key] = unquote(val)
        end
    end

    local name = meta.name
    local description = meta.description
    assert(valid_skill_name(name), "内置技能 name 无效: " .. path)
    local desc_len = type(description) == "string" and utf8.len(description)
    assert(desc_len and desc_len >= 1 and desc_len <= MAX_DESCRIPTION_CHARS and not description:find("%c"),
        "内置技能 description 无效: " .. path)
    body = body:gsub("^[\n]+", "")
    assert(body:match("%S"), "内置技能正文不能为空: " .. path)
    return name, description, body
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

        local name, description, content = parse_skill_markdown(raw, path)
        assert(name == folder, string.format("内置技能 name(%s) 与目录名(%s) 不一致", name, folder))
        assert(not by_name[name], "内置技能名称重复: " .. name)

        local item = {
            name = name,
            description = description,
            content = content,
        }
        list[#list + 1] = item
        by_name[name] = item
    end

    log.info("agent.skills", "load", "已加载内置技能数=%d", #list)
    return {
        list = list,
        by_name = by_name,
    }
end

---格式化注入静态系统前缀的极简技能目录摘要（名称 + 一句话简介）。
---@param registry agent.SkillRegistry?
---@return string?
function Skills.format_summary(registry)
    if type(registry) ~= "table" or type(registry.list) ~= "table" or #registry.list == 0 then
        return nil
    end
    local lines = {
        "<builtin_skills>",
        "遇到匹配任务时，先调用 read_skill(name) 按需读取对应完整开发规范：",
    }
    for _, item in ipairs(registry.list) do
        lines[#lines + 1] = "- " .. item.name .. ": " .. item.description
    end
    lines[#lines + 1] = "</builtin_skills>"
    return table.concat(lines, "\n")
end

return Skills
