local lfs = require("lfs")
local Scope = require("testkit.modules")
local app_environment = require("app_environment")
local deploy_manifest = require("deploy.deploy_manifest")
local loader = require("platform.config")
local schema = require("etc.cfg.schema")

describe("deploy_manifest、app_environment 与部署清单路由", function()
    it("严格白名单解析 deploy.json（含必填 main.schema 与仅平台应用允许的 sandboxes 模板）并返回规范化摘要", function()
        assert.is_nil(deploy_manifest.default)

        local raw_with_sandboxes = [[{
            "schemaVersion": 1,
            "main": {
                "schema": "agent/schema.proto",
                "memoryMiB": 1024,
                "egress": true,
                "volume": { "mountPath": "/work" }
            },
            "settings": {
                "UPSTREAM_API_KEY": { "title": "上游密钥", "secret": true, "required": true },
                "APP_INSTANCES": { "title": "实例数", "default": "2" }
            },
            "sandboxes": {
                "maxConcurrent": 20,
                "templates": {
                    "workspace": {
                        "idleTimeoutSeconds": 300,
                        "egress": true,
                        "egressPorts": [53, 80, 443],
                        "containers": [
                            {
                                "name": "runner",
                                "image": "skynet-agent-workspace:local",
                                "user": "65532:65532",
                                "workdir": "/workspace",
                                "command": ["/usr/bin/tini", "--", "/usr/bin/sleep", "infinity"],
                                "memoryMiB": 2048,
                                "tmpfsMiB": 512,
                                "mountAppVolumes": [
                                    {
                                        "name": "workspace",
                                        "mountPath": "/workspace",
                                        "subpathRequired": true,
                                        "readOnly": false
                                    }
                                ]
                            },
                            {
                                "name": "browser",
                                "image": "skynet-agent-browser:local",
                                "user": "65532:65532",
                                "memoryMiB": 1024,
                                "shmMiB": 256,
                                "tmpfsMiB": 256
                            }
                        ],
                        "channels": {
                            "exec": {
                                "container": "runner",
                                "argv": ["/usr/local/libexec/skynet/lua", "task.lua"]
                            },
                            "browser": {
                                "container": "browser",
                                "argv": ["node", "/opt/skynet/browser/bridge.mjs"]
                            }
                        }
                    }
                }
            }
        }]]

        -- 默认（非平台应用）禁止声明 sandboxes
        assert.error_matches(function()
            deploy_manifest.parse(raw_with_sandboxes)
        end, "仅平台应用允许声明 sandboxes")

        local parsed = deploy_manifest.parse(raw_with_sandboxes, { allow_sandboxes = true })
        assert.are.equal("agent/schema.proto", parsed.schema)
        assert.are.equal(1024, parsed.memory_mib)
        assert.are.equal("/work", parsed.volume_mount_path)
        assert.are.equal(20, parsed.sandboxes.max_concurrent)
        assert.are.equal(300, parsed.sandboxes.templates.workspace.idle_timeout_seconds)
        assert.same({ 53, 80, 443 }, parsed.sandboxes.templates.workspace.egress_ports)
        assert.are.equal("runner", parsed.sandboxes.templates.workspace.containers[1].name)
        assert.same({
            { name = "workspace", mount_path = "/workspace", subpath_required = true, read_only = false },
        }, parsed.sandboxes.templates.workspace.containers[1].mount_app_volumes)
        assert.are.equal("browser", parsed.sandboxes.templates.workspace.containers[2].name)
        assert.are.equal(2, #deploy_manifest.sandbox_images(parsed))

        -- 多挂载（含只读与项目级状态挂点）及合法连字符模板名
        local multi = deploy_manifest.parse([[{
            "schemaVersion": 1,
            "main": { "schema": "agent/schema.proto", "volume": { "mountPath": "/work" } },
            "sandboxes": {
                "maxConcurrent": 20,
                "templates": {
                    "codex-ro": {
                        "egress": true,
                        "egressPorts": [53, 80, 443],
                        "containers": [{
                            "name": "runner",
                            "image": "ws:local",
                            "user": "65532:65532",
                            "mountAppVolumes": [
                                { "name": "workspace", "mountPath": "/workspace", "subpathRequired": true, "readOnly": true },
                                { "name": "cli-state", "mountPath": "/cli-state", "subpathRequired": true },
                                { "name": "proj-state", "mountPath": "/proj-state", "subpathRequired": true, "readOnly": false }
                            ]
                        }],
                        "channels": { "kernel": { "container": "runner", "argv": ["/bin/true"] } }
                    }
                }
            }
        }]], { allow_sandboxes = true })
        assert.same({
            { name = "workspace",  mount_path = "/workspace",  subpath_required = true, read_only = true },
            { name = "cli-state",  mount_path = "/cli-state",  subpath_required = true, read_only = false },
            { name = "proj-state", mount_path = "/proj-state", subpath_required = true, read_only = false },
        }, multi.sandboxes.templates["codex-ro"].containers[1].mount_app_volumes)
    end)

    it("拒绝非法 sandboxes 配置（非 65532 用户、无主卷挂应用卷、subpathRequired 非 true、未知通道容器）", function()
        local platform_opts = { allow_sandboxes = true }
        -- 禁止 root 用户
        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto" },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{"name":"r","image":"img:1","user":"0:0"}],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "65532:65532")

        -- mountAppVolumes 需要 main.volume
        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto" },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{
                                "name":"r","image":"img:1","user":"65532:65532",
                                "mountAppVolumes":[{"name":"workspace","mountPath":"/workspace","subpathRequired":true}]
                            }],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "需要主容器声明 main.volume")

        -- 拒绝已废弃的旧 mountAppVolume 单挂点写法
        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto", "volume": { "mountPath": "/work" } },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{
                                "name":"r","image":"img:1","user":"65532:65532",
                                "mountAppVolume":{"mountPath":"/workspace","subpathRequired":true}
                            }],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "不支持的字段")

        -- 拒绝非法挂载名、重复挂点名、重复 mountPath、超过 4 个挂载及非布尔 readOnly
        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto", "volume": { "mountPath": "/work" } },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{
                                "name":"r","image":"img:1","user":"65532:65532",
                                "mountAppVolumes":[{"name":"cli_state","mountPath":"/cli-state","subpathRequired":true}]
                            }],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "name 无效")

        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto", "volume": { "mountPath": "/work" } },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{
                                "name":"r","image":"img:1","user":"65532:65532",
                                "mountAppVolumes":[
                                    {"name":"a","mountPath":"/a","subpathRequired":true},
                                    {"name":"a","mountPath":"/b","subpathRequired":true}
                                ]
                            }],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "name 重复")

        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto", "volume": { "mountPath": "/work" } },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{
                                "name":"r","image":"img:1","user":"65532:65532",
                                "mountAppVolumes":[
                                    {"name":"a","mountPath":"/same","subpathRequired":true},
                                    {"name":"b","mountPath":"/same","subpathRequired":true}
                                ]
                            }],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "mountPath 重复")

        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto", "volume": { "mountPath": "/work" } },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{
                                "name":"r","image":"img:1","user":"65532:65532",
                                "mountAppVolumes":[{"name":"a","mountPath":"/a","subpathRequired":true,"readOnly":"yes"}]
                            }],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "readOnly 必须是布尔值")

        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto", "volume": { "mountPath": "/work" } },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{
                                "name":"r","image":"img:1","user":"65532:65532",
                                "mountAppVolumes":[
                                    {"name":"a","mountPath":"/a","subpathRequired":true},
                                    {"name":"b","mountPath":"/b","subpathRequired":true},
                                    {"name":"c","mountPath":"/c","subpathRequired":true},
                                    {"name":"d","mountPath":"/d","subpathRequired":true},
                                    {"name":"e","mountPath":"/e","subpathRequired":true}
                                ]
                            }],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "必须包含 1 到 4 个卷挂载")

        -- 禁止 optional 字段（同生共死模型）
        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto" },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{"name":"r","image":"img:1","user":"65532:65532","optional":true}],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "不支持的字段")

        -- 禁止 pidsLimit（进程限额由节点 kubelet pod-max-pids 统一控制）
        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto" },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{"name":"r","image":"img:1","user":"65532:65532","pidsLimit":256}],
                            "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "不支持的字段")

        -- 模板、容器、通道名称按 RFC 1123 校验：拒绝下划线与首尾连字符，接受 ws-2
        for _, bad_name in ipairs({ "my_runner", "ws-", "-ws" }) do
            assert.error_matches(function()
                deploy_manifest.parse(string.format([[{
                    "schemaVersion": 1,
                    "main": { "schema": "agent/schema.proto" },
                    "sandboxes": {
                        "maxConcurrent": 2,
                        "templates": {
                            "%s": {
                                "containers": [{"name":"r","image":"img:1","user":"65532:65532"}],
                                "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                            }
                        }
                    }
                }]], bad_name), platform_opts)
            end, "模板名无效")
            assert.error_matches(function()
                deploy_manifest.parse(string.format([[{
                    "schemaVersion": 1,
                    "main": { "schema": "agent/schema.proto" },
                    "sandboxes": {
                        "maxConcurrent": 2,
                        "templates": {
                            "ws-2": {
                                "containers": [{"name":"%s","image":"img:1","user":"65532:65532"}],
                                "channels": {"c":{"container":"%s","argv":["/bin/true"]}}
                            }
                        }
                    }
                }]], bad_name, bad_name), platform_opts)
            end, "name 无效")
            assert.error_matches(function()
                deploy_manifest.parse(string.format([[{
                    "schemaVersion": 1,
                    "main": { "schema": "agent/schema.proto" },
                    "sandboxes": {
                        "maxConcurrent": 2,
                        "templates": {
                            "ws-2": {
                                "containers": [{"name":"r","image":"img:1","user":"65532:65532"}],
                                "channels": {"%s":{"container":"r","argv":["/bin/true"]}}
                            }
                        }
                    }
                }]], bad_name), platform_opts)
            end, "名称无效")
        end
        local ok_rfc = deploy_manifest.parse([[{
            "schemaVersion": 1,
            "main": { "schema": "agent/schema.proto" },
            "sandboxes": {
                "maxConcurrent": 2,
                "templates": {
                    "ws-2": {
                        "containers": [{"name":"ws-2","image":"img:1","user":"65532:65532"}],
                        "channels": {"ws-2":{"container":"ws-2","argv":["/bin/true"]}}
                    }
                }
            }
        }]], platform_opts)
        assert.is_table(ok_rfc.sandboxes.templates["ws-2"])

        -- 通道必须指向已声明容器
        assert.error_matches(function()
            deploy_manifest.parse([[{
                "schemaVersion": 1,
                "main": { "schema": "agent/schema.proto" },
                "sandboxes": {
                    "maxConcurrent": 2,
                    "templates": {
                        "t": {
                            "containers": [{"name":"r","image":"img:1","user":"65532:65532"}],
                            "channels": {"c":{"container":"missing","argv":["/bin/true"]}}
                        }
                    }
                }
            }]], platform_opts)
        end, "已声明容器")
    end)

    it("拒绝缺失或非法 main.schema、未知字段、危险挂载路径、保留环境变量与机密参数默认值", function()
        assert.has_error(function() deploy_manifest.parse("{bad") end)
        assert.has_error(function() deploy_manifest.parse("[]") end)
        assert.has_error(function() deploy_manifest.parse('{"schemaVersion":2,"main":{"schema":"echo.proto"}}') end)
        assert.error_matches(function()
            deploy_manifest.parse('{"schemaVersion":1}')
        end, "缺少必填的 main")
        for _, bad_schema in ipairs({ "", "/echo.proto", "echo.proto/", "../echo.proto", "a//b.proto", "echo.txt", "a/../b.proto" }) do
            assert.error_matches(function()
                deploy_manifest.parse('{"schemaVersion":1,"main":{"schema":"' .. bad_schema .. '"}}')
            end, "main.schema")
        end
        assert.has_error(function()
            deploy_manifest.parse('{"schemaVersion":1,"main":{"schema":"echo.proto"},"privileged":true}')
        end)
        assert.has_error(function()
            deploy_manifest.parse('{"schemaVersion":1,"main":{"schema":"echo.proto"},"sidecars":[]}')
        end)
        assert.has_error(function()
            deploy_manifest.parse('{"schemaVersion":1,"main":{"schema":"echo.proto","memoryMiB":16}}')
        end)
        assert.has_error(function()
            deploy_manifest.parse('{"schemaVersion":1,"main":{"schema":"echo.proto","cap_add":["NET_ADMIN"]}}')
        end)
        for _, bad_path in ipairs({
            "/", "relative", "/work/", "/a/../b", "/etc", "/etc/ssl", "/opt/skynet", "/opt/skynet/data",
            "/var/run", "/mongo-secret", "/mongo-config", "/mongo-config/password", "/gitea-admin", "/gitea-admin/token",
        }) do
            assert.has_error(function()
                deploy_manifest.parse(
                    '{"schemaVersion":1,"main":{"schema":"echo.proto","volume":{"mountPath":"' .. bad_path .. '"}}}')
            end)
        end
        assert.is_true(app_environment.RESERVED.APP_SCHEMA)
        for reserved in pairs(app_environment.RESERVED) do
            assert.error_matches(function()
                deploy_manifest.parse(
                    '{"schemaVersion":1,"main":{"schema":"echo.proto"},"settings":{"' .. reserved .. '":{"title":"x"}}}')
            end, "不能覆盖平台保留键")
        end
        assert.error_matches(function()
            deploy_manifest.parse(
                '{"schemaVersion":1,"main":{"schema":"echo.proto"},"settings":{"LD_PRELOAD":{"title":"x"}}}')
        end, "不能覆盖平台保留键")
        assert.error_matches(function()
            deploy_manifest.parse(
                '{"schemaVersion":1,"main":{"schema":"echo.proto"},"settings":{"API_KEY":{"title":"密钥","secret":true,"default":"abc"}}}')
        end, "机密参数不能声明默认值")
        assert.same("APP_INSTANCES",
            deploy_manifest.parse(
                '{"schemaVersion":1,"main":{"schema":"echo.proto"},"settings":{"APP_INSTANCES":{"title":"实例数"}}}')
            .settings[1].key)
    end)

    it("校验字符串 settings、审批必填项、secret 掩码与保留/清除语义", function()
        local deploy = deploy_manifest.parse([[{
            "schemaVersion": 1,
            "main": { "schema": "demo/schema.proto" },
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
        -- 拒绝非法 UTF-8 字节
        assert.error_matches(function()
            app_environment.apply_settings(deploy, values, secrets, {
                { key = "NOTE", value = "bad-\255\254" },
            })
        end, "UTF%-8")
        assert.has_error(function()
            deploy_manifest.parse(
                '{"schemaVersion":1,"main":{"schema":"echo.proto"},"settings":{"NOTE":{"title":"备注","default":"bad-\255"}}}')
        end)
    end)

    it("app_center 配置加载并校验 K8s 编排与 sandbox_manager_addr", function()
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
        local cfg = loader.build(common, {
            runtime = { debug_console_port = 18004 },
            app_center = {
                platform_apps = {
                    { app_id = "agent", name = "Agent", image = "registry.local:15000/agent:local" },
                },
            },
        }, schema)
        assert.are.equal("database", cfg.database.service)
        assert.are.equal(18081, cfg.cluster.port)
        assert.are.equal("127.0.0.1:18091", cfg.app_center.sandbox_manager_addr)
        assert.are.equal("127.0.0.1:18092", cfg.cluster.peers.sandbox_manager)
        assert.are.equal(1, #cfg.app_center.platform_apps)
        assert.are.equal("agent", cfg.app_center.platform_apps[1].app_id)
        assert.has_error(function()
            loader.build(common, { app_center = { sandbox_manager_addr = "bad-addr" } }, schema)
        end)
        assert.has_error(function()
            loader.build(common, {
                app_center = {
                    platform_apps = {
                        { app_id = "app-center", name = "Bad", image = "img:1" },
                    },
                },
            }, schema)
        end)
        assert.has_error(function()
            loader.build(common, {
                app_center = {
                    platform_apps = {
                        { app_id = "agent", name = "A", image = "img:1" },
                        { app_id = "agent", name = "B", image = "img:2" },
                    },
                },
            }, schema)
        end)

        -- 校验 deploy_mode、CIDR 自动补 /32 与 HTTPS Gitea 禁止 insecure=true
        local ext_cfg = loader.build(common, {
            app_center = {
                deploy_mode = "external-local",
                mongo_egress_cidrs = { "10.20.30.40", "192.168.1.0/24" },
                gitea_egress_cidrs = { "203.0.113.10" },
                gitea = {
                    url = "https://git.example.com",
                    org = "skynet-apps",
                    registry_host = "git.example.com",
                },
            },
        }, schema)
        assert.are.equal("external-local", ext_cfg.app_center.deploy_mode)
        assert.same({ "10.20.30.40/32", "192.168.1.0/24" }, ext_cfg.app_center.mongo_egress_cidrs)
        assert.same({ "203.0.113.10/32" }, ext_cfg.app_center.gitea_egress_cidrs)
        assert.is_false(ext_cfg.app_center.gitea.insecure)

        assert.error_matches(function()
            loader.build(common, { app_center = { deploy_mode = "invalid" } }, schema)
        end, "deploy_mode")
        assert.error_matches(function()
            loader.build(common, { app_center = { mongo_egress_cidrs = { "not-an-ip" } } }, schema)
        end, "mongo_egress_cidrs")
        assert.error_matches(function()
            loader.build(common, {
                app_center = {
                    gitea = {
                        url = "https://git.example.com",
                        org = "skynet-apps",
                        registry_host = "git.example.com",
                        insecure = true,
                    },
                },
            }, schema)
        end, "HTTPS Gitea 禁止开启 insecure")
    end)
end)
