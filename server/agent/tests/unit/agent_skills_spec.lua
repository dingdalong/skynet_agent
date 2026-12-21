local lfs = require("lfs")
local Scope = require("testkit.modules")
local Prompts = require("agent.prompts")

local function write_file(path, content)
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
    assert(f:flush())
end

local function remove_tree(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                remove_tree(path .. "/" .. name)
            end
        end
        assert(lfs.rmdir(path))
    else
        assert(os.remove(path))
    end
end

describe("内置只读 Skills 与 read_skill 工具", function()
    local tmp_dir, base_scope, Skills

    before_each(function()
        tmp_dir = os.tmpname()
        os.remove(tmp_dir)
        assert(lfs.mkdir(tmp_dir))
        base_scope = Scope.new({
            ["agent.skills"] = false,
            log = { info = function() end, failure = function() end },
        })
        Skills = require("agent.skills")
    end)

    after_each(function()
        base_scope:restore()
        remove_tree(tmp_dir)
    end)

    it("加载仓库内置的 3 份独立应用开发技能并按名称稳定排序", function()
        local registry = Skills.load()
        local names = {}
        for _, item in ipairs(registry.list) do
            names[#names + 1] = item.name
            assert.is_string(item.description)
            assert.is_true(#item.description > 0)
            assert.is_string(item.content)
            assert.is_true(#item.content > 0)
            assert.are.equal(item, registry.by_name[item.name])
        end
        assert.are.same({
            "skynet-app-client",
            "skynet-app-delivery",
            "skynet-app-server",
        }, names)

        local templates = Prompts.load_templates()
        local messages = Prompts.initial_messages(templates, {
            workspace = "/workspace",
            tools = { { name = "read_skill" } },
            skills = registry,
        })
        assert.are.equal(5, #messages)
        assert.are.equal("developer", messages[4].role)
        assert.are.equal("app", messages[4].source)
        assert.is_not_nil(messages[4].content:find("<builtin_skills>", 1, true))
        assert.is_not_nil(messages[4].content:find("- skynet-app-client:", 1, true))
        assert.is_not_nil(messages[4].content:find("- skynet-app-delivery:", 1, true))
        assert.is_not_nil(messages[4].content:find("- skynet-app-server:", 1, true))
        -- 正文不直接塞进静态系统前缀
        assert.is_nil(messages[4].content:find("rpc.call_timeout", 1, true))
        assert.is_not_nil(messages[5].content:find("<environment_context>", 1, true))
    end)

    it("拒绝非法 frontmatter、目录名与 name 不一致、缺少 SKILL.md、符号链接与空正文", function()
        -- 缺少 SKILL.md
        assert(lfs.mkdir(tmp_dir .. "/empty-skill"))
        assert.error_matches(function() Skills.load(tmp_dir) end, "缺少普通文件 SKILL.md")
        remove_tree(tmp_dir .. "/empty-skill")

        -- 缺少 frontmatter 起始标记
        assert(lfs.mkdir(tmp_dir .. "/bad-fm"))
        write_file(tmp_dir .. "/bad-fm/SKILL.md", "# no frontmatter\n")
        assert.error_matches(function() Skills.load(tmp_dir) end, "frontmatter 起始标记")
        remove_tree(tmp_dir .. "/bad-fm")

        -- 目录名与 name 不一致
        assert(lfs.mkdir(tmp_dir .. "/dir-a"))
        write_file(tmp_dir .. "/dir-a/SKILL.md", "---\nname: dir-b\ndescription: demo\n---\n\nbody\n")
        assert.error_matches(function() Skills.load(tmp_dir) end, "与目录名")
        remove_tree(tmp_dir .. "/dir-a")

        -- 未知 frontmatter 字段
        assert(lfs.mkdir(tmp_dir .. "/unknown-key"))
        write_file(tmp_dir .. "/unknown-key/SKILL.md", "---\nname: unknown-key\ndescription: d\nextra: 1\n---\n\nbody\n")
        assert.error_matches(function() Skills.load(tmp_dir) end, "无效字段")
        remove_tree(tmp_dir .. "/unknown-key")

        -- 空正文
        assert(lfs.mkdir(tmp_dir .. "/blank-body"))
        write_file(tmp_dir .. "/blank-body/SKILL.md", "---\nname: blank-body\ndescription: d\n---\n\n   \n")
        assert.error_matches(function() Skills.load(tmp_dir) end, "正文不能为空")
        remove_tree(tmp_dir .. "/blank-body")

        -- 非法 UTF-8
        assert(lfs.mkdir(tmp_dir .. "/bad-utf8"))
        write_file(tmp_dir .. "/bad-utf8/SKILL.md", "---\nname: bad-utf8\ndescription: d\n---\n\n\255\n")
        assert.error_matches(function() Skills.load(tmp_dir) end, "UTF%-8")
        remove_tree(tmp_dir .. "/bad-utf8")

        -- 符号链接目录
        local target = tmp_dir .. "/target.txt"
        write_file(target, "hi")
        assert(lfs.link(target, tmp_dir .. "/sym-skill", true))
        assert.error_matches(function() Skills.load(tmp_dir) end, "符号链接")
    end)

    it("read_skill 免审批并发读取已注册技能正文，未知技能返回可用清单与错误", function()
        local judged = 0
        local scope = Scope.new({
            ["agent.tools"] = false,
            ["agent.tools.runtime"] = false,
            skynet = {},
            ["skynet.socket"] = {},
            ["agent.permission.llm_judge"] = {
                new = function()
                    return {
                        decide = function()
                            judged = judged + 1
                            return true
                        end,
                    }
                end,
            },
            log = { info = function() end, failure = function() end },
        })
        finally(function() scope:restore() end)

        local Tools = require("agent.tools")
        local tool_registry = Tools.discover()
        local skill_registry = Skills.load()
        local tools = Tools:new({
            tool_registry = tool_registry,
            skill_registry = skill_registry,
            workspace = "/workspace",
            tools = {},
            permission = {},
        }, {})

        assert.is_true(tools:supports_parallel("read_skill"))

        local record = { id = "c1", name = "read_skill" }
        local res = tools:execute({
            id = "c1",
            name = "read_skill",
            arguments = '{"name":"skynet-app-server"}',
        }, {}, {}, record)
        assert.are.equal(0, judged)
        assert.is_true(res.ok)
        assert.are.equal("skynet-app-server", res.name)
        assert.is_not_nil(res.content:find("database.app", 1, true))
        assert.are.equal("completed", record.status)
        assert.are.equal(res.content, record.output)

        local client_rec = { id = "c1b", name = "read_skill" }
        local client_skill = tools:execute({
            id = "c1b",
            name = "read_skill",
            arguments = '{"name":"skynet-app-client"}',
        }, {}, {}, client_rec)
        assert.are.equal(0, judged)
        assert.is_true(client_skill.ok)
        assert.are.equal("skynet-app-client", client_skill.name)
        assert.is_not_nil(client_skill.content:find("AppBoundary", 1, true))
        assert.is_not_nil(client_skill.content:find("astryx --zh docs layout", 1, true))
        assert.is_not_nil(client_skill.content:find("astryx --zh template", 1, true))
        assert.is_not_nil(client_skill.content:find("defineTheme", 1, true))
        assert.are.equal("completed", client_rec.status)

        local missing_rec = { id = "c2", name = "read_skill" }
        local missing = tools:execute({
            id = "c2",
            name = "read_skill",
            arguments = '{"name":"not-exists"}',
        }, {}, {}, missing_rec)
        assert.are.equal(0, judged)
        assert.is_false(missing.ok)
        assert.matches("未找到内置技能: not%-exists", missing.error)
        assert.are.same({
            "skynet-app-client",
            "skynet-app-delivery",
            "skynet-app-server",
        }, missing.available)
        assert.are.equal("failed", missing_rec.status)

        local invalid_rec = { id = "c3", name = "read_skill" }
        local invalid = tools:execute({
            id = "c3",
            name = "read_skill",
            arguments = '{"name":"../etc/passwd"}',
        }, {}, {}, invalid_rec)
        assert.is_false(invalid.ok)
        assert.matches("技能名称无效", invalid.error)
    end)
end)
