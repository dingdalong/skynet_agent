local Scope = require("testkit.modules")
local loader = require("config.loader")
local schema = require("etc.cfg.schema")

describe("sandbox_manager 配置校验", function()
    local scope, common

    before_each(function()
        scope = Scope.new({
            skynet = {
                getenv = function(key)
                    if key == "thread" then return "8" end
                    if key == "common_root" then return "../../common/" end
                    if key == "template_root" then return "../server_template/" end
                    if key == "skynet_root" then return "../server_template/3rd/skynet/" end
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

    it("默认配置加载并通过校验，且仅允许回环监听", function()
        local cfg = loader.build(common, {}, schema)
        assert.are.equal("127.0.0.1", cfg.sandbox_manager.listen_host)
        assert.are.equal(18091, cfg.sandbox_manager.port)
        assert.are.equal(18092, cfg.cluster.port)
        assert.are.equal("127.0.0.1:18081", cfg.cluster.peers.center)
        assert.are.equal("skynet-agent", cfg.sandbox_manager.project)
    end)

    it("拒绝非回环监听地址、非法端口和非法项目名", function()
        assert.error_matches(function()
            loader.build(common, { sandbox_manager = { listen_host = "0.0.0.0" } }, schema)
        end, "只允许监听回环地址")
        assert.has_error(function()
            loader.build(common, { sandbox_manager = { port = 0 } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, { sandbox_manager = { project = "../bad" } }, schema)
        end)
    end)
end)
