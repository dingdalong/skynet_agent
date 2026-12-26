local platform = require("platform.config")

local function common_config()
    return {
        worker_thread = 4,
        runtime = {
            control_dir = "/tmp",
            base_root = "../skynet_base/",
            skynet_root = "../skynet_base/3rd/skynet/",
        },
        protocol = {
            agent_gateway_schema_dir = "../../common/proto",
        },
        cluster = platform.app_cluster(),
    }
end

describe("platform.config", function()
    it("继承底座 loader 校验器并提供共享 app_cluster 与 app_cluster_env", function()
        local app_common = common_config()
        app_common.cluster.peers.v6 = "[::1]:18081"
        local built = platform.build(app_common, {})
        assert.are.equal("127.0.0.1", built.cluster.bind_host)
        assert.are.equal(0, built.cluster.port)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.hello)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.finish)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.http_open)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.http_write)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.http_finish)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.http_read)
        assert.is_true(built.cluster.exposed[".app_endpoint"].commands.http_abort)
        assert.are.equal(12, platform.integer_field(12, "demo", 1, 100))

        local saved_getenv = os.getenv
        finally(function() os.getenv = saved_getenv end)
        os.getenv = function(name)
            if name == "CLUSTER_BIND_HOST" then return "0.0.0.0" end
            if name == "APP_CLUSTER_PORT" then return "18090" end
            if name == "APP_CENTER_ADDR" then return "app-center.demo-core.svc:18081" end
            if name == "APP_CENTER_PORT" then return "19999" end
            return nil
        end
        assert.same({
            bind_host = "0.0.0.0",
            port = 18090,
            peers = { center = "app-center.demo-core.svc:18081" },
        }, platform.app_cluster_env())
    end)

    it("平台 config.path 提供 common_root 与三层 layer_roots", function()
        local export_path = dofile("../skynet_base/etc/export_path.lua")
        local env = export_path.load("etc/config.path")
        assert.are.equal("../../common/", env.common_root)
        assert.are.equal("../skynet_base/", env.base_root)
        assert.are.equal("./;../platform_sdk/;../skynet_base/", env.layer_roots)
        assert.is_truthy(env.lua_path:find("../../common/enum/?.lua", 1, true))
    end)

    it("load 包装器将 platform.config 传入 schema 并执行应用配置校验", function()
        local saved_common = package.loaded["etc.cfg.common"]
        local saved_getenv = os.getenv
        finally(function()
            package.loaded["etc.cfg.common"] = saved_common
            os.getenv = saved_getenv
        end)
        os.getenv = function(name)
            if name == "APP_ID" then return "echo" end
            if name == "APP_INSTANCES" then return "2" end
            return nil
        end
        package.loaded["etc.cfg.common"] = common_config()
        local built = platform.load({
            env = function(cfg)
                return { application = cfg.application_env() }
            end,
            normalize = function(config, cfg)
                cfg.normalize_application(config)
            end,
            validate = function(config, cfg)
                cfg.validate_application(config)
            end,
        })
        assert.are.equal("echo", built.application.id)
        assert.are.equal(2, built.application.instances)
    end)

    it("应用环境变量指定的实例数优先于覆盖文件，未指定时回退工作线程数", function()
        local common = common_config()
        common.application = {}
        local schema = {
            normalize = platform.normalize_application,
            validate = platform.validate_application,
        }
        local overridden = platform.build(common, { application = { instances = 2 } }, schema,
            { application = { instances = 3 } })
        assert.are.equal(3, overridden.application.instances)
        local defaulted = platform.build(common, {}, schema)
        assert.are.equal(4, defaulted.application.instances)

        -- 显式传入 false 错参绝不能被 or 吞掉回落默认值
        assert.has.error(function()
            platform.build(common_config(), { application = false }, schema)
        end)
        assert.has.error(function()
            platform.build(common, { application = { instances = false } }, schema)
        end)
        assert.has.error(function()
            platform.build(common, { application = { slot = false } }, schema)
        end)
    end)

    it("强制拒绝 cluster.auth=none 并校验 key_file 与 protocol，database.app 持有默认应用集合", function()
        local none_cfg = common_config()
        none_cfg.cluster = { auth = "none", port = 18082 }
        assert.error_matches(function() platform.build(none_cfg, {}) end, "cluster.auth 必须为 allowlist")

        local bad_key = common_config()
        bad_key.cluster.key_file = ""
        assert.error_matches(function() platform.build(bad_key, {}) end, "cluster.key_file")

        local no_proto = common_config()
        no_proto.protocol = nil
        assert.is_nil(platform.build(no_proto, {}).protocol)

        local bad_proto = common_config()
        bad_proto.protocol = { agent_gateway_schema_dir = "" }
        assert.error_matches(function() platform.build(bad_proto, {}) end, "protocol.agent_gateway_schema_dir")

        local Scope = require("testkit.modules")
        local scope = Scope.new({
            skynet = {},
            ["skynet.db.mongo"] = {},
            bson = {},
            log = {},
            ["database.base"] = false,
            ["database.app"] = false,
        })
        finally(function() scope:restore() end)
        assert.is_nil(require("database.base").initial_collection)
        assert.are.equal("_app_center", require("database.app").initial_collection)
    end)

    it("mongo_config_env 优先从 MONGO_CONFIG_DIR 读取统一配置并兼容测试环境变量回退", function()
        local lfs = require("lfs")
        local dir = os.tmpname()
        os.remove(dir)
        assert(lfs.mkdir(dir))
        local saved_getenv = os.getenv
        finally(function()
            os.getenv = saved_getenv
            for name in lfs.dir(dir) do
                if name ~= "." and name ~= ".." then os.remove(dir .. "/" .. name) end
            end
            lfs.rmdir(dir)
        end)

        local function write_file(name, content)
            local f <close> = assert(io.open(dir .. "/" .. name, "wb"))
            assert(f:write(content))
        end
        write_file("host", "mongo.ext.local\n")
        write_file("port", "27018\r\n")
        write_file("username", "admin_user\n")
        write_file("password", "s3cr3t!\n")
        write_file("authdb", "custom_auth\n")
        write_file("name", "custom_db\n")

        os.getenv = function(name)
            if name == "MONGO_CONFIG_DIR" then return dir end
            if name == "MONGO_HOST" then return "should-be-ignored" end
            return nil
        end
        assert.same({
            host = "mongo.ext.local",
            port = 27018,
            username = "admin_user",
            password = "s3cr3t!",
            authdb = "custom_auth",
            name = "custom_db",
        }, platform.mongo_config_env())

        -- 缺少必填 password 文件时立即报错
        os.remove(dir .. "/password")
        assert.error_matches(function()
            platform.mongo_config_env()
        end, "database.password")

        -- 未设置 MONGO_CONFIG_DIR 时兼容环境变量回退
        write_file("legacy.pass", "legacy-pass\n")
        os.getenv = function(name)
            if name == "MONGO_HOST" then return "127.0.0.1" end
            if name == "MONGO_PORT" then return "27017" end
            if name == "MONGO_ROOT_PASSWORD_FILE" then return dir .. "/legacy.pass" end
            if name == "MONGO_AUTHDB" then return "admin" end
            if name == "MONGO_DB_NAME" then return "skynet_agent" end
            return nil
        end
        assert.same({
            host = "127.0.0.1",
            port = 27017,
            password = "legacy-pass",
            authdb = "admin",
            name = "skynet_agent",
        }, platform.mongo_config_env())
    end)
end)
