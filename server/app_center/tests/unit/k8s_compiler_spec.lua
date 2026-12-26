local compiler = require("k8s_compiler")
local names = require("k8s.names")
local json = require("cjson")

describe("k8s_compiler", function()
    local digest_img = "registry.skynet-registry.svc:15000/agent@sha256:" .. string.rep("a", 64)

    it("编译 App Service、Recreate Deployment、不可变内容哈希 Secret 与单 PVC", function()
        local db_a = {
            host = "mongodb.skynet-agent-core.svc",
            port = 27017,
            name = "app_agent",
            username = "app_agent",
            password = "p/w",
            authdb = "app_credentials",
        }
        local db_b = {
            authdb = "app_credentials",
            password = "p/w",
            username = "app_agent",
            name = "app_agent",
            port = 27017,
            host = "mongodb.skynet-agent-core.svc",
        }
        assert.are.equal(compiler.canonical_json(db_a), compiler.canonical_json(db_b))
        assert.is_truthy(compiler.canonical_json(db_a):find('"password":"p/w"', 1, true))
        assert.are.equal('"a\\\\/b"', compiler.canonical_json("a\\/b"))

        local env_a = {
            APP_ID = "agent",
            APP_REGISTRATION_KEY = string.rep("f", 64),
            APP_DATABASE_CONFIG = compiler.canonical_json(db_a),
            CLUSTER_BIND_HOST = "0.0.0.0",
            APP_CLUSTER_PORT = "18090",
        }
        local env_b = {
            APP_CLUSTER_PORT = "18090",
            CLUSTER_BIND_HOST = "0.0.0.0",
            APP_DATABASE_CONFIG = compiler.canonical_json(db_b),
            APP_REGISTRATION_KEY = string.rep("f", 64),
            APP_ID = "agent",
        }
        local env_hash = compiler.env_hash(env_a)
        assert.are.equal(10, #env_hash)
        assert.are.equal(env_hash, compiler.env_hash(env_b))
        local env_changed = {
            APP_ID = "agent",
            APP_REGISTRATION_KEY = string.rep("f", 64),
            APP_DATABASE_CONFIG = compiler.canonical_json(db_a),
            CLUSTER_BIND_HOST = "0.0.0.0",
            APP_CLUSTER_PORT = "18090",
            EXTRA = "1",
        }
        assert.are_not.equal(env_hash, compiler.env_hash(env_changed))

        local opts = {
            project = "skynet-agent",
            app_id = "agent",
            is_platform_app = true,
            image = digest_img,
            core_namespace = "skynet-agent-core",
            apps_namespace = "skynet-agent-apps",
            env = env_a,
            env_hash = env_hash,
            deploy = {
                memory_mib = 1024,
                egress = true,
                volume_mount_path = "/work",
                sandboxes = {
                    max_concurrent = 20,
                    templates = {
                        workspace = {
                            egress = true,
                            egress_ports = { 53, 80, 443 },
                        },
                    },
                },
            },
        }

        assert.is_nil(compiler.app_hash)
        local hash = names.app_hash("agent")
        assert.are.equal("app-" .. hash .. ".skynet-agent-apps.svc", names.app_host("agent", "skynet-agent-apps"))

        local svc = compiler.app_service(opts)
        assert.is_nil(svc.spec.clusterIP)
        assert.is_true(svc.spec.publishNotReadyAddresses)
        assert.are.equal(18090, svc.spec.ports[1].port)

        local sec = compiler.runtime_secret(opts)
        assert.is_true(sec.immutable)
        assert.are.equal("app-" .. hash .. "-env-" .. env_hash, sec.metadata.name)
        assert.are.equal(env_hash, sec.metadata.labels["skynet.io/env-hash"])

        local pvc = compiler.pvc(opts)
        assert.are.equal("vol-" .. hash, pvc.metadata.name)
        assert.same({ "ReadWriteOnce" }, pvc.spec.accessModes)

        local dep = compiler.deployment(opts)
        assert.are.equal("Recreate", dep.spec.strategy.type)
        assert.are.equal(sec.metadata.name, dep.spec.template.spec.containers[1].envFrom[1].secretRef.name)
        assert.is_false(dep.spec.template.spec.automountServiceAccountToken)
        assert.are.equal(digest_img, dep.spec.template.spec.containers[1].image)
        assert.are.equal("1024Mi", dep.spec.template.spec.containers[1].resources.limits.memory)
        assert.is_nil(dep.spec.template.spec.containers[1].securityContext.readOnlyRootFilesystem)
        assert.is_nil(dep.spec.template.spec.containers[1].resources.requests)
        assert.is_nil(dep.spec.template.spec.containers[1].resources.limits.cpu)
        assert.are.equal(1, #dep.spec.template.spec.containers[1].volumeMounts)
        assert.are.equal("/work", dep.spec.template.spec.containers[1].volumeMounts[1].mountPath)

        local runtime_env = compiler.runtime_env({
            app_id = "agent",
            deploy = { schema = "agent/schema.proto" },
            database = db_a,
            registration_key = string.rep("f", 64),
            center_addr = "app-center.skynet-agent-core.svc:18081",
            app_env = { APP_INSTANCES = "2", APP_SCHEMA = "hijacked.proto" },
        })
        assert.are.equal("agent/schema.proto", runtime_env.APP_SCHEMA)
        assert.are.equal("2", runtime_env.APP_INSTANCES)
        assert.error_matches(function()
            compiler.runtime_env({
                app_id = "agent",
                deploy = {},
                database = db_a,
                registration_key = string.rep("f", 64),
                center_addr = "app-center.skynet-agent-core.svc:18081",
            })
        end, "main.schema")
    end)

    it("全出网 Pod NetworkPolicy 统一套用 isBlockedIp 封禁网段、放行 DNS，并严禁应用连接 Gateway 明文口", function()
        local opts = {
            project = "skynet-agent",
            app_id = "agent",
            is_platform_app = true,
            image = digest_img,
            core_namespace = "skynet-agent-core",
            apps_namespace = "skynet-agent-apps",
            deploy = {
                egress = true,
                sandboxes = {
                    max_concurrent = 4,
                    templates = {
                        workspace = { egress = true, egress_ports = { 53, 80, 443 } },
                        isolated = { egress = false, egress_ports = {} },
                    },
                },
            },
        }
        local app_np = compiler.app_network_policy(opts)
        local saw_dns, saw_gw_cluster, saw_gw_ws, saw_public_blocked = false, false, false, false
        for _, rule in ipairs(app_np.spec.egress) do
            local to = rule.to[1]
            if to.namespaceSelector and to.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "kube-system" then
                saw_dns = true
            elseif to.podSelector and to.podSelector.matchLabels["skynet.io/component"] == "gateway" then
                for _, p in ipairs(rule.ports) do
                    if p.port == 18082 then saw_gw_cluster = true end
                    if p.port == 18787 then saw_gw_ws = true end
                end
            elseif to.ipBlock and to.ipBlock.cidr == "0.0.0.0/0" then
                local has_meta, has_rfc1918 = false, false
                for _, ex in ipairs(to.ipBlock.except) do
                    if ex == "169.254.0.0/16" then has_meta = true end
                    if ex == "10.0.0.0/8" then has_rfc1918 = true end
                end
                saw_public_blocked = has_meta and has_rfc1918
            end
        end
        assert.is_true(saw_dns)
        assert.is_true(saw_gw_cluster)
        assert.is_false(saw_gw_ws)
        assert.is_true(saw_public_blocked)

        local sb_policies = compiler.sandbox_network_policies(opts)
        assert.are.equal(2, #sb_policies)
        local hash = names.app_hash("agent")
        local iso_np, ws_np = sb_policies[1], sb_policies[2]

        assert.are.equal("sb-" .. hash .. "-isolated", iso_np.metadata.name)
        assert.are.equal("isolated", iso_np.metadata.labels["skynet.io/sandbox-template"])
        assert.same({
            ["skynet.io/app-hash"] = hash,
            ["skynet.io/role"] = "sandbox",
            ["skynet.io/sandbox-template"] = "isolated",
        }, iso_np.spec.podSelector.matchLabels)
        assert.same({}, iso_np.spec.ingress)
        assert.is_truthy(require("cjson").encode(iso_np):find('"ingress":[]', 1, true))
        assert.are.equal(1, #iso_np.spec.egress) -- 仅放行 DNS

        assert.are.equal("sb-" .. hash .. "-workspace", ws_np.metadata.name)
        assert.are.equal("workspace", ws_np.metadata.labels["skynet.io/sandbox-template"])
        assert.same({
            ["skynet.io/app-hash"] = hash,
            ["skynet.io/role"] = "sandbox",
            ["skynet.io/sandbox-template"] = "workspace",
        }, ws_np.spec.podSelector.matchLabels)
        assert.are.equal(2, #ws_np.spec.egress)
        assert.are.equal("0.0.0.0/0", ws_np.spec.egress[2].to[1].ipBlock.cidr)
        assert.are.equal(4, #ws_np.spec.egress[2].ports) -- 53/TCP, 53/UDP, 80/TCP, 443/TCP
    end)

    it("编译测试槽隔离资源、平台应用 app-builder 出网与沙盒 platform_web 内部目标", function()
        local long_app_id = "a" .. string.rep("-b", 31) -- 63 字符上限
        assert.are.equal(63, #long_app_id)
        local sub = names.test_subdomain(long_app_id, 18788)
        assert.is_true(#sub <= 63)
        assert.is_truthy(sub:match("^skynet%-test%-[0-9a-f]+%-18788%.localhost$"))

        local test_env = compiler.runtime_env({
            app_id = "notes",
            slot = "test",
            deploy = { schema = "notes/schema.proto" },
            database = { host = "mongodb", port = 27017, name = "app_test_1", username = "app_test_1", password = "pw", authdb = "app_credentials" },
            registration_key = string.rep("c", 64),
            center_addr = "app-center.skynet-agent-core.svc:18081",
            app_builder_addr = "app-builder.skynet-agent-core.svc:18095",
        })
        assert.are.equal("test", test_env.APP_SLOT)
        assert.is_nil(test_env.APP_BUILDER_ADDR)

        local test_opts = {
            project = "skynet-agent",
            app_id = "notes",
            slot = "test",
            image = digest_img,
            core_namespace = "skynet-agent-core",
            apps_namespace = "skynet-agent-apps",
            env = test_env,
            deploy = { schema = "notes/schema.proto", volume_mount_path = "/data" },
        }
        local hash = names.app_hash("notes")
        local test_dep = compiler.deployment(test_opts)
        assert.are.equal("app-test-" .. hash, test_dep.metadata.name)
        assert.are.equal("app-test", test_dep.spec.selector.matchLabels["skynet.io/role"])
        assert.are.equal("test", test_dep.metadata.labels["skynet.io/slot"])
        assert.are.equal("vol-test-" .. hash, compiler.pvc(test_opts).metadata.name)
        local test_container = test_dep.spec.template.spec.containers[1]
        assert.is_true(test_container.securityContext.readOnlyRootFilesystem)
        assert.are.equal("50m", test_container.resources.requests.cpu)
        assert.are.equal("1", test_container.resources.limits.cpu)
        assert.are.equal(2, #test_container.volumeMounts)
        assert.are.equal("/data", test_container.volumeMounts[1].mountPath)
        assert.are.equal("/tmp", test_container.volumeMounts[2].mountPath)
        assert.are.equal("2Gi", test_dep.spec.template.spec.volumes[2].emptyDir.sizeLimit)

        -- 无 PVC 的非平台业务正式槽同样默认启用只读根、/tmp 2Gi 与 CPU 配额
        local prod_business_dep = compiler.deployment({
            project = "skynet-agent",
            app_id = "calc",
            is_platform_app = false,
            image = digest_img,
            core_namespace = "skynet-agent-core",
            apps_namespace = "skynet-agent-apps",
            env = test_env,
            deploy = { schema = "calc/schema.proto", memory_mib = 256 },
        })
        local prod_c = prod_business_dep.spec.template.spec.containers[1]
        assert.is_true(prod_c.securityContext.readOnlyRootFilesystem)
        assert.are.equal("256Mi", prod_c.resources.limits.memory)
        assert.are.equal("50m", prod_c.resources.requests.cpu)
        assert.are.equal("1", prod_c.resources.limits.cpu)
        assert.same({ { name = "tmp", mountPath = "/tmp" } }, prod_c.volumeMounts)
        assert.same({ { name = "tmp", emptyDir = { sizeLimit = "2Gi" } } }, prod_business_dep.spec.template.spec.volumes)

        local agent_opts = {
            project = "skynet-agent",
            app_id = "agent",
            image = digest_img,
            core_namespace = "skynet-agent-core",
            apps_namespace = "skynet-agent-apps",
            app_builder_addr = "app-builder.skynet-agent-core.svc:18095",
            internal_targets = { platform_web = "web-client.skynet-agent-core.svc.cluster.local:18788" },
            deploy = {
                schema = "agent/schema.proto",
                sandboxes = {
                    max_concurrent = 4,
                    templates = {
                        workspace = {
                            egress = false,
                            internal_targets = { "platform_web" },
                        },
                    },
                },
            },
        }
        local agent_np = compiler.app_network_policy(agent_opts)
        local saw_builder = false
        for _, rule in ipairs(agent_np.spec.egress) do
            local pod_sel = rule.to[1].podSelector
            if pod_sel and pod_sel.matchLabels["skynet.io/component"] == "app-builder" then
                saw_builder = rule.ports[1].port == 18095
            end
        end
        assert.is_true(saw_builder)

        local sb_policies = compiler.sandbox_network_policies(agent_opts)
        assert.are.equal(1, #sb_policies)
        local saw_web = false
        for _, rule in ipairs(sb_policies[1].spec.egress) do
            local pod_sel = rule.to[1].podSelector
            if pod_sel and pod_sel.matchLabels["skynet.io/component"] == "web-client" then
                saw_web = rule.ports[1].port == 18788
            end
        end
        assert.is_true(saw_web)
    end)

    it("normalize_test_quota / check_test_quota / assert_test_quota 统一基线、异常拒绝与拦截", function()
        assert.same({ max_memory_mib = 512, allow_egress = false, allow_volume = false },
            compiler.normalize_test_quota(nil))
        assert.same({ max_memory_mib = 0, allow_egress = true, allow_volume = false },
            compiler.normalize_test_quota({ max_memory_mib = 32, allow_egress = true }))
        local bad_ok, bad_reason = compiler.check_test_quota(
            { memory_mib = 256, egress = false },
            { max_memory_mib = 32, allow_egress = false, allow_volume = false }
        )
        assert.is_false(bad_ok)
        assert.is_truthy(type(bad_reason) == "string" and bad_reason:find("配置异常", 1, true))
        assert.error_matches(function()
            compiler.assert_test_quota(
                { memory_mib = 256, egress = false },
                { max_memory_mib = 32, allow_egress = false, allow_volume = false }
            )
        end, "配置异常")

        local ok_check, reason, requested, current = compiler.check_test_quota(
            { memory_mib = 1024, egress = true, volume_mount_path = "/data" }, nil
        )
        assert.is_false(ok_check)
        assert.is_truthy(type(reason) == "string" and reason:find("内存", 1, true))
        assert.same({ max_memory_mib = 1024, allow_egress = true, allow_volume = true }, requested)
        assert.same({ max_memory_mib = 512, allow_egress = false, allow_volume = false }, current)

        local base_quota = { max_memory_mib = 512, allow_egress = false, allow_volume = false }
        assert.has_no.errors(function()
            compiler.assert_test_quota({ memory_mib = 512, egress = false }, base_quota)
        end)
        assert.error_matches(function()
            compiler.assert_test_quota({ memory_mib = 1024, egress = false }, base_quota)
        end, "内存")
        assert.error_matches(function()
            compiler.assert_test_quota({ memory_mib = 512, egress = true }, base_quota)
        end, "出网")
        assert.error_matches(function()
            compiler.assert_test_quota({ memory_mib = 512, egress = false, volume_mount_path = "/data" }, base_quota)
        end, "存储卷")
        assert.has_no.errors(function()
            compiler.assert_test_quota(
                { memory_mib = 1024, egress = true, volume_mount_path = "/data" },
                { max_memory_mib = 1024, allow_egress = true, allow_volume = true }
            )
        end)
    end)

    it("业务子应用挂只读 imagePullSecrets，external-local 编译外部 Mongo/Gitea CIDR 并在沙盒公网排除 Gitea CIDR", function()
        local pull_sec = compiler.pull_secret({
            project = "skynet-agent",
            apps_namespace = "skynet-agent-apps",
            server = "git.example.com",
            username = "bot-pull-12345678",
            password = "tok-pull",
        })
        assert.are.equal("kubernetes.io/dockerconfigjson", pull_sec.type)
        assert.are.equal("skynet-apps-gitea-pull", pull_sec.metadata.name)
        assert.matches("git.example.com", pull_sec.stringData[".dockerconfigjson"], 1, true)

        local pinned = "git.example.com/skynet-apps/demo@sha256:" .. string.rep("1", 64)
        local biz_dep = compiler.deployment({
            project = "skynet-agent",
            app_id = "demo",
            slot = "prod",
            is_platform_app = false,
            image = pinned,
            apps_namespace = "skynet-agent-apps",
            env_hash = "0123456789",
            image_pull_secret = "skynet-apps-gitea-pull",
        })
        assert.same({ { name = "skynet-apps-gitea-pull" } }, biz_dep.spec.template.spec.imagePullSecrets)

        local plat_dep = compiler.deployment({
            project = "skynet-agent",
            app_id = "agent",
            slot = "prod",
            is_platform_app = true,
            image = pinned,
            apps_namespace = "skynet-agent-apps",
            env_hash = "0123456789",
            image_pull_secret = "skynet-apps-gitea-pull",
        })
        assert.is_nil(plat_dep.spec.template.spec.imagePullSecrets)

        -- external-local 缺少外部 CIDR 时 fail-closed 报错
        assert.error_matches(function()
            compiler.app_network_policy({
                project = "skynet-agent",
                app_id = "demo",
                core_namespace = "skynet-agent-core",
                apps_namespace = "skynet-agent-apps",
                deploy_mode = "external-local",
            })
        end, "mongo_egress_cidrs")

        -- external-local：Agent 主容器放行外部 MongoDB 与外部 Gitea CIDR；沙盒公网放行排除外部 Gitea CIDR
        local agent_deploy = {
            egress = true,
            sandboxes = {
                max_concurrent = 4,
                templates = {
                    workspace = {
                        egress = true,
                        egress_ports = { 53, 80, 443 },
                        containers = { { name = "runner", image = "ws:1", user = "65532:65532" } },
                        channels = { exec = { container = "runner", argv = { "/bin/true" } } },
                    },
                },
            },
        }
        local agent_np = compiler.app_network_policy({
            project = "skynet-agent",
            app_id = "agent",
            is_platform_app = true,
            core_namespace = "skynet-agent-core",
            apps_namespace = "skynet-agent-apps",
            deploy = agent_deploy,
            deploy_mode = "external-local",
            mongo_port = 27018,
            mongo_egress_cidrs = { "198.51.100.10/32" },
            gitea_port = 443,
            gitea_egress_cidrs = { "203.0.113.20/32" },
        })
        local saw_mongo_cidr, saw_gitea_cidr = false, false
        for _, rule in ipairs(agent_np.spec.egress) do
            if type(rule.to) == "table" and rule.to[1] and rule.to[1].ipBlock then
                if rule.to[1].ipBlock.cidr == "198.51.100.10/32" and rule.ports[1].port == 27018 then
                    saw_mongo_cidr = true
                elseif rule.to[1].ipBlock.cidr == "203.0.113.20/32" and rule.ports[1].port == 443 then
                    saw_gitea_cidr = true
                end
            end
        end
        assert.is_true(saw_mongo_cidr)
        assert.is_true(saw_gitea_cidr)

        local sb_nps = compiler.sandbox_network_policies({
            project = "skynet-agent",
            app_id = "agent",
            core_namespace = "skynet-agent-core",
            apps_namespace = "skynet-agent-apps",
            deploy = agent_deploy,
            gitea_egress_cidrs = { "203.0.113.20/32" },
        })
        local found_except = false
        for _, rule in ipairs(sb_nps[1].spec.egress) do
            if type(rule.to) == "table" and rule.to[1] and rule.to[1].ipBlock and rule.to[1].ipBlock.cidr == "0.0.0.0/0" then
                for _, cidr in ipairs(rule.to[1].ipBlock.except or {}) do
                    if cidr == "203.0.113.20/32" then found_except = true end
                end
            end
        end
        assert.is_true(found_except)
    end)
end)
