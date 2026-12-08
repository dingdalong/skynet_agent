local lfs = require("lfs")
local Scope = require("testkit.modules")
local app_environment = require("app_environment")
local deploy_manifest = require("deploy.deploy_manifest")
local loader = require("config.loader")
local schema = require("etc.cfg.schema")

describe("deploy_manifest、app_environment 与部署清单路由", function()
    it("严格白名单解析 deploy.json 并返回规范化摘要", function()
        assert.same({
            schema_version = 1,
            memory_mib = 512,
            egress = false,
            settings = {},
        }, deploy_manifest.default())

        local parsed = deploy_manifest.parse([[{
            "schemaVersion": 1,
            "main": {
                "memoryMiB": 1024,
                "egress": true,
                "volume": { "mountPath": "/work" }
            },
            "settings": {
                "UPSTREAM_API_KEY": { "title": "上游密钥", "secret": true, "required": true },
                "APP_INSTANCES": { "title": "实例数", "default": "2" }
            }
        }]])
        assert.same({
            schema_version = 1,
            memory_mib = 1024,
            egress = true,
            volume_mount_path = "/work",
            settings = {
                { key = "APP_INSTANCES", title = "实例数", default_value = "2", secret = false, required = false },
                { key = "UPSTREAM_API_KEY", title = "上游密钥", secret = true, required = true },
            },
        }, parsed)
    end)

    it("拒绝未知字段、危险挂载路径、保留环境变量与机密参数默认值", function()
        assert.has_error(function() deploy_manifest.parse("{bad") end)
        assert.has_error(function() deploy_manifest.parse("[]") end)
        assert.has_error(function() deploy_manifest.parse('{"schemaVersion":2}') end)
        assert.has_error(function() deploy_manifest.parse('{"schemaVersion":1,"privileged":true}') end)
        assert.has_error(function() deploy_manifest.parse('{"schemaVersion":1,"sidecars":[]}') end)
        assert.has_error(function() deploy_manifest.parse('{"schemaVersion":1,"main":{"memoryMiB":16}}') end)
        assert.has_error(function() deploy_manifest.parse('{"schemaVersion":1,"main":{"cap_add":["NET_ADMIN"]}}') end)
        for _, bad_path in ipairs({ "/", "relative", "/work/", "/a/../b", "/etc", "/etc/ssl", "/opt/skynet", "/opt/skynet/data", "/var/run", "/mongo-secret" }) do
            assert.has_error(function()
                deploy_manifest.parse('{"schemaVersion":1,"main":{"volume":{"mountPath":"' .. bad_path .. '"}}}')
            end)
        end
        for reserved in pairs(app_environment.RESERVED) do
            assert.error_matches(function()
                deploy_manifest.parse('{"schemaVersion":1,"settings":{"' .. reserved .. '":{"title":"x"}}}')
            end, "不能覆盖平台保留键")
        end
        for _, reserved in ipairs({ "DOCKER_HOST", "DOCKER_CONFIG", "COMPOSE_PROFILES", "COMPOSE_FILE", "LD_PRELOAD" }) do
            assert.error_matches(function()
                deploy_manifest.parse('{"schemaVersion":1,"settings":{"' .. reserved .. '":{"title":"x"}}}')
            end, "不能覆盖平台保留键")
        end
        assert.error_matches(function()
            deploy_manifest.parse(
                '{"schemaVersion":1,"settings":{"API_KEY":{"title":"密钥","secret":true,"default":"abc"}}}')
        end, "机密参数不能声明默认值")
        assert.same("APP_INSTANCES",
            deploy_manifest.parse('{"schemaVersion":1,"settings":{"APP_INSTANCES":{"title":"实例数"}}}')
            .settings[1].key)
    end)

    it("校验字符串 settings、审批必填项、secret 掩码与保留/清除语义", function()
        local deploy = deploy_manifest.parse([[{
            "schemaVersion": 1,
            "settings": {
                "APP_INSTANCES": { "title": "实例数", "default": "2" },
                "NOTE": { "title": "备注" },
                "API_KEY": { "title": "上游密钥", "secret": true, "required": true },
                "OPTIONAL_TOKEN": { "title": "可选令牌", "secret": true }
            }
        }]])

        -- 缺少必填项直接失败
        assert.error_matches(function()
            app_environment.apply_settings(deploy, {}, {}, {})
        end, "缺少必填参数: API_KEY")

        -- 审批填齐必填项
        local values, secrets, changed = app_environment.apply_settings(deploy, {}, {}, {
            { key = "API_KEY",        value = "sk-top-secret" },
            { key = "NOTE",           value = "hello" },
            { key = "OPTIONAL_TOKEN", value = "tok-1" },
        })
        assert.is_true(changed)
        assert.same({ API_KEY = "sk-top-secret", NOTE = "hello", OPTIONAL_TOKEN = "tok-1" }, values)
        assert.same({ API_KEY = true, OPTIONAL_TOKEN = true }, secrets)

        -- 环境变量解析回退默认值
        assert.same({
            APP_INSTANCES = "2",
            NOTE = "hello",
            API_KEY = "sk-top-secret",
            OPTIONAL_TOKEN = "tok-1",
        }, app_environment.resolve_env(deploy, values))

        -- secret 永不回显明文
        assert.same({
            { key = "API_KEY",        value = "",      configured = true },
            { key = "APP_INSTANCES",  value = "",      configured = false },
            { key = "NOTE",           value = "hello", configured = true },
            { key = "OPTIONAL_TOKEN", value = "",      configured = true },
        }, app_environment.mask_settings(deploy, nil, values, secrets))

        -- 传空串不覆盖已有 secret，也不触发无意义的 changed
        local kept, kept_secrets, kept_changed = app_environment.apply_settings(deploy, values, secrets, {
            { key = "API_KEY", value = "" },
        })
        assert.is_false(kept_changed)
        assert.are.equal("sk-top-secret", kept.API_KEY)
        assert.is_true(kept_secrets.API_KEY)

        -- 清除非必填 secret 成功；清除必填 secret 失败
        local cleared, cleared_secrets, cleared_changed = app_environment.apply_settings(deploy, values, secrets, {
            { key = "OPTIONAL_TOKEN", clear = true },
        })
        assert.is_true(cleared_changed)
        assert.is_nil(cleared.OPTIONAL_TOKEN)
        assert.is_nil(cleared_secrets.OPTIONAL_TOKEN)

        assert.error_matches(function()
            app_environment.apply_settings(deploy, values, secrets, {
                { key = "API_KEY", clear = true },
            })
        end, "缺少必填参数: API_KEY")

        -- 拒绝未声明键与重复键
        assert.error_matches(function()
            app_environment.apply_settings(deploy, values, secrets, { { key = "UNKNOWN", value = "1" } })
        end, "未在部署清单中声明")
        assert.error_matches(function()
            app_environment.apply_settings(deploy, values, secrets, {
                { key = "NOTE", value = "a" },
                { key = "NOTE", value = "b" },
            })
        end, "重复键")
    end)

    it("主服务覆盖层与默认 Compose 统一单卷、内存上限与 $ 转义", function()
        local labels = { ["io.skynet.project"] = "skynet-agent", ["io.skynet.app"] = "demo" }
        assert.same({
            services = {
                demo = {
                    image = "sha256:abc",
                    container_name = "skynet-agent-app-demo",
                    labels = labels,
                    network_mode = "host",
                    mem_limit = "512m",
                    volumes = { "skynet-agent_vol_demo:/work" },
                    environment = { APP_ID = "demo", PASSWORD = "a$$b$${HOME}" },
                },
            },
            volumes = {
                ["skynet-agent_vol_demo"] = { external = true },
            },
        }, app_environment.main_service_overlay(
            "demo", "skynet-agent-app-demo", labels, "sha256:abc",
            { APP_ID = "demo", PASSWORD = "a$b${HOME}" },
            { memory_mib = 512, volume = { name = "skynet-agent_vol_demo", mount_path = "/work" } }
        ))

        local plain_labels = { ["io.skynet.project"] = "skynet-agent", ["io.skynet.app"] = "plain" }
        assert.same({
            services = {
                plain = {
                    image = "sha256:abc",
                    container_name = "skynet-agent-app-plain",
                    labels = plain_labels,
                    network_mode = "host",
                    init = true,
                    cap_drop = { "ALL" },
                    security_opt = { "no-new-privileges:true" },
                    mem_limit = "256m",
                    environment = { APP_ID = "plain", SECRET = "x$$y" },
                },
            },
        }, app_environment.default_compose(
            "plain", "skynet-agent-app-plain", plain_labels, "sha256:abc",
            { APP_ID = "plain", SECRET = "x$y" },
            { memory_mib = 256 }
        ))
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

    it("app_center 配置不再包含 app_environment 并拒绝非法 manifest_root", function()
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
        assert.is_nil(cfg.app_center.app_environment)
        assert.has_error(function()
            loader.build(common, { app_center = { manifest_root = "manifests" } }, schema)
        end)
    end)
end)
