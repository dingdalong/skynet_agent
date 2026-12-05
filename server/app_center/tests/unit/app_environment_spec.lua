local lfs = require("lfs")
local Scope = require("testkit.modules")
local app_environment = require("app_environment")
local loader = require("config.loader")
local schema = require("etc.cfg.schema")

describe("app_environment 与部署清单路由", function()
    it("解析并校验应用环境变量 JSON，按应用隔离读取", function()
        assert.same({}, app_environment.parse(nil))
        assert.same({}, app_environment.parse(""))
        local parsed = app_environment.parse(
            '{"echo":{"APP_INSTANCES":"2","CUSTOM_FLAG":"yes"},"demo":{"PORT":"9000"}}'
        )
        assert.same({ APP_INSTANCES = "2", CUSTOM_FLAG = "yes" }, app_environment.for_app(parsed, "echo"))
        assert.same({ PORT = "9000" }, app_environment.for_app(parsed, "demo"))
        assert.same({}, app_environment.for_app(parsed, "missing"))
    end)

    it("拒绝无效 JSON、数组、非法应用 ID、非法键名、保留键和非法值", function()
        assert.has_error(function() app_environment.parse("{bad") end)
        assert.has_error(function() app_environment.parse("[]") end)
        assert.has_error(function() app_environment.parse('{"app-center":{"FOO":"1"}}') end)
        assert.has_error(function() app_environment.parse('{"login":{"FOO":"1"}}') end)
        assert.has_error(function() app_environment.parse('{"user-management":{"FOO":"1"}}') end)
        assert.has_error(function() app_environment.parse('{"Invalid":{"FOO":"1"}}') end)
        assert.has_error(function() app_environment.parse('{"echo":[]}') end)
        assert.has_error(function() app_environment.parse('{"echo":{"bad_key":"1"}}') end)
        assert.has_error(function() app_environment.parse('{"echo":{"FOO":123}}') end)
        assert.has_error(function() app_environment.validate({ echo = { FOO = "a\0b" } }) end)
        for reserved in pairs(app_environment.RESERVED) do
            assert.has_error(function()
                app_environment.validate({ echo = { [reserved] = "override" } })
            end, "服务器配置 app_center.app_environment 不能覆盖平台保留键: " .. reserved)
        end
        for _, reserved in ipairs({ "DOCKER_HOST", "DOCKER_CONFIG", "COMPOSE_PROFILES", "COMPOSE_FILE", "LD_PRELOAD" }) do
            assert.has_error(function()
                app_environment.validate({ echo = { [reserved] = "override" } })
            end, "服务器配置 app_center.app_environment 不能覆盖平台保留键: " .. reserved)
        end
        assert.same({ MY_DOCKER_HOST = "x", PATHS = "y" },
            app_environment.validate({ echo = { MY_DOCKER_HOST = "x", PATHS = "y" } }).echo)
    end)

    it("主服务覆盖层统一容器名、平台标签与主机网络，并转义环境变量中的 $", function()
        local labels = { ["io.skynet.project"] = "skynet-agent", ["io.skynet.app"] = "demo" }
        assert.same({
            services = {
                demo = {
                    image = "sha256:abc",
                    container_name = "skynet-agent-app-demo",
                    labels = labels,
                    network_mode = "host",
                    environment = { APP_ID = "demo", PASSWORD = "a$$b$${HOME}" },
                },
            },
        }, app_environment.main_service_overlay("demo", "skynet-agent-app-demo", labels, "sha256:abc",
            { APP_ID = "demo", PASSWORD = "a$b${HOME}" }))
    end)

    it("默认 Compose 定义在主服务覆盖层基础上补充容器安全约束", function()
        local labels = { ["io.skynet.project"] = "skynet-agent", ["io.skynet.app"] = "plain" }
        assert.same({
            services = {
                plain = {
                    image = "sha256:abc",
                    container_name = "skynet-agent-app-plain",
                    labels = labels,
                    network_mode = "host",
                    init = true,
                    cap_drop = { "ALL" },
                    security_opt = { "no-new-privileges:true" },
                    environment = { APP_ID = "plain", SECRET = "x$$y" },
                },
            },
        }, app_environment.default_compose("plain", "skynet-agent-app-plain", labels, "sha256:abc",
            { APP_ID = "plain", SECRET = "x$y" }))
    end)

    it("按部署清单目录是否存在决定外挂清单路径", function()
        local root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        assert(lfs.mkdir(root .. "/demo"))
        local handle <close> = assert(io.open(root .. "/demo/compose.yaml", "wb"))
        assert(handle:write("services: {}\n"))
        assert(handle:flush())
        finally(function()
            os.remove(root .. "/demo/compose.yaml")
            lfs.rmdir(root .. "/demo")
            lfs.rmdir(root)
        end)

        assert.are.equal(root .. "/demo/compose.yaml", app_environment.manifest_path(root, "demo"))
        assert.is_nil(app_environment.manifest_path(root, "plain"))
        assert.has_error(function() app_environment.manifest_path("relative", "demo") end)
        assert.has_error(function() app_environment.manifest_path("/a/../b", "demo") end)
        assert.has_error(function() app_environment.manifest_path(root, "Invalid") end)
    end)

    it("app_center 配置通过 schema 校验并拒绝非法 manifest_root", function()
        local scope = Scope.new({
            skynet = {
                getenv = function(key)
                    if key == "thread" then return "8" end
                    if key == "common_root" then return "../../common/" end
                end,
            },
            ["etc.cfg"] = false,
            ["etc.cfg.common"] = false,
        })
        finally(function() scope:restore() end)
        local common = require("etc.cfg.common")
        local cfg = loader.build(common, { runtime = { debug_console_port = 18004 } }, schema)
        assert.are.equal("database", cfg.database.service)
        assert.are.equal(18081, cfg.cluster.port)
        assert.are.equal("/manifests", cfg.app_center.manifest_root)
        assert.has_error(function()
            loader.build(common, { app_center = { manifest_root = "manifests" } }, schema)
        end)
    end)
end)
