local Scope = require("testkit.modules")
local loader = require("config.loader")
local schema = require("etc.cfg.schema")

describe("agent 配置校验", function()
    local scope, common

    before_each(function()
        scope = Scope.new({
            skynet = {
                getenv = function(key)
                    if key == "thread" then return "8" end
                    if key == "common_root" then return "../../common/" end
                    if key == "start" then return "test" end
                end,
            },
            ["etc.cfg"] = false,
            ["etc.cfg.common"] = false,
        })
        common = require("etc.cfg.common")
    end)

    after_each(function()
        scope:restore()
    end)

    it("默认配置加载并通过 schema 校验", function()
        local cfg = loader.build(common, { runtime = { control_port = 18005 } }, "test", schema)
        assert.is_true(cfg.agent.tools.project_containers)
        assert.are.equal(10240, cfg.agent.storage_limit_mib)
        assert.are.equal("bubblewrap", cfg.agent.tools.sandbox_backend)
    end)

    it("工作目录沙盒只接受 bubblewrap 或 landlock", function()
        local cfg = loader.build(common, { agent = { tools = { sandbox_backend = "landlock" } } }, "test", schema)
        assert.are.equal("landlock", cfg.agent.tools.sandbox_backend)
        for _, backend in ipairs({ "native", "" }) do
            assert.has_error(function()
                loader.build(common, { agent = { tools = { sandbox_backend = backend } } }, "test", schema)
            end, "服务器配置 agent.tools.sandbox_backend 必须是 bubblewrap 或 landlock")
        end
    end)

    it("拒绝无效存储上限和无效正则规则", function()
        assert.has_error(function()
            loader.build(common, { agent = { storage_limit_mib = 0 } }, "test", schema)
        end)
        assert.has_error(function()
            loader.build(common, { agent = { permission = { deny_patterns = { "[unclosed" } } } }, "test", schema)
        end, "权限规则必须是有效的 Lua pattern")
    end)
end)
