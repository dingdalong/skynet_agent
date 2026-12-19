local compiler = require("k8s_compiler")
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

        local hash = compiler.app_hash("agent")
        assert.are.equal("app-" .. hash .. ".skynet-agent-apps.svc", compiler.app_host("agent", "skynet-agent-apps"))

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
        local hash = compiler.app_hash("agent")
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
end)
