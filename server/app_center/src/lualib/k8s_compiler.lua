local crypto = require("helper.crypto")
local json = require("cjson")
local names = require("k8s.names")

local M = {}

M.APP_CLUSTER_PORT = 18090
-- 非平台独立业务应用初始资源与临时目录硬约束：
-- /tmp 上限参考网关全局并发流 32 × 单流上传上限 64 MiB = 2 GiB（按需占用磁盘，不预分配）；
-- CPU 显式设置较小 requests 避免 K8s 在仅设 limits 时默认 requests == limits 导致小节点 Pending。
M.BUSINESS_TMP_SIZE_LIMIT = "2Gi"
M.BUSINESS_CPU_REQUEST = "50m"
M.BUSINESS_CPU_LIMIT = "1"

-- 与 server/agent/deploy/browser/proxy.mjs 的 isBlockedIpv4 保持完全一致。
M.BLOCKED_IPV4_CIDRS = {
    "0.0.0.0/8",
    "10.0.0.0/8",
    "100.64.0.0/10",
    "127.0.0.0/8",
    "169.254.0.0/16",
    "172.16.0.0/12",
    "192.0.0.0/24",
    "192.0.2.0/24",
    "192.168.0.0/16",
    "198.18.0.0/15",
    "198.51.100.0/24",
    "203.0.113.0/24",
    "224.0.0.0/4",
    "240.0.0.0/4",
}

local function slot_labels(project, app_id, slot, extra)
    local norm = names.normalize_slot(slot)
    local role = names.slot_role(norm)
    local merged = {}
    if type(extra) == "table" then
        for k, v in pairs(extra) do
            merged[k] = v
        end
    end
    if norm == "test" then
        merged["skynet.io/slot"] = "test"
    end
    return names.base_labels(project, app_id, role, merged)
end

local function parse_endpoint_port(endpoint, fallback)
    if type(endpoint) ~= "string" then
        return fallback
    end
    local port = tonumber(endpoint:match(":(%d+)$"))
    assert(port and port % 1 == 0 and port >= 1 and port <= 65535, "无效的服务端口地址: " .. endpoint)
    return port
end

local function is_array(tbl)
    local count = 0
    local max_idx = 0
    for k in pairs(tbl) do
        if math.type(k) ~= "integer" or k < 1 then
            return false
        end
        count = count + 1
        if k > max_idx then
            max_idx = k
        end
    end
    return count > 0 and count == max_idx
end

---按不转义斜杠的规则编码 JSON 字符串，避免在模块顶层修改 cjson 全局配置。
---@param text string
---@return string
local function encode_json_string(text)
    local encoded = json.encode(text):gsub("\\.", function(seq)
        return seq == "\\/" and "/" or seq
    end)
    return encoded
end

---生成键排序的确定性 JSON，确保同内容对象始终算出一致哈希。
---@param value any
---@return string
function M.canonical_json(value)
    if value == nil or value == json.null then
        return "null"
    end
    local tv = type(value)
    if tv == "string" then
        return encode_json_string(value)
    end
    if tv == "number" or tv == "boolean" then
        return json.encode(value)
    end
    assert(tv == "table", "不支持的 canonical_json 值类型: " .. tv)
    if is_array(value) then
        local parts = {}
        for i = 1, #value do
            parts[i] = M.canonical_json(value[i])
        end
        return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = {}
    for k in pairs(value) do
        assert(type(k) == "string", "canonical_json 对象键必须是字符串")
        keys[#keys + 1] = k
    end
    table.sort(keys)
    local parts = {}
    for i = 1, #keys do
        local k = keys[i]
        parts[i] = encode_json_string(k) .. ":" .. M.canonical_json(value[k])
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

---计算运行时环境变量表的内容哈希（SHA-256 前 10 位）。
---@param env_map table<string, string>
---@return string
function M.env_hash(env_map)
    assert(type(env_map) == "table", "运行时环境变量必须是表")
    return crypto.sha256_hex(M.canonical_json(env_map)):sub(1, 10)
end

---构造应用运行时环境变量表（按 deploy.schema 统一注入 APP_SCHEMA，平台保留键最后写入不可被覆盖）。
---@param opts table
---@return table<string, string>
function M.runtime_env(opts)
    local deploy = assert(type(opts.deploy) == "table" and opts.deploy, "缺少部署清单")
    local schema = assert(type(deploy.schema) == "string" and deploy.schema ~= "" and deploy.schema,
        "缺少部署清单 main.schema")
    local database = assert(type(opts.database) == "table" and opts.database, "缺少应用数据库配置")
    local reg_key = assert(type(opts.registration_key) == "string" and #opts.registration_key == 64
        and opts.registration_key, "缺少应用注册凭据")
    local app_id = assert(type(opts.app_id) == "string" and opts.app_id ~= "" and opts.app_id, "缺少应用 ID")
    local center_addr = assert(type(opts.center_addr) == "string" and opts.center_addr ~= "" and opts.center_addr,
        "缺少 APP_CENTER_ADDR")

    local slot = names.normalize_slot(opts.slot)
    local env = {}
    if type(opts.app_env) == "table" then
        for key, value in pairs(opts.app_env) do
            env[key] = value
        end
    end
    env.APP_ID = app_id
    if slot == "test" then
        env.APP_SLOT = "test"
    end
    env.APP_SCHEMA = schema
    env.APP_REGISTRATION_KEY = reg_key
    env.APP_CENTER_ADDR = center_addr
    env.CLUSTER_BIND_HOST = "0.0.0.0"
    env.APP_CLUSTER_PORT = tostring(M.APP_CLUSTER_PORT)
    if slot == "prod" and type(opts.sandbox) == "table" then
        env.SANDBOX_MANAGER_ADDR = assert(opts.sandbox.addr, "缺少沙盒管理器地址")
        env.APP_SANDBOX_TOKEN = assert(opts.sandbox.token, "缺少沙盒鉴权令牌")
    end
    if slot == "prod" and type(opts.app_builder_addr) == "string" and opts.app_builder_addr ~= "" then
        env.APP_BUILDER_ADDR = opts.app_builder_addr
    end
    env.APP_DATABASE_CONFIG = M.canonical_json(database)
    return env
end

---@param opts table
---@return table
function M.app_service(opts)
    local slot = names.normalize_slot(opts.slot)
    local role = names.slot_role(slot)
    local labels = slot_labels(opts.project, opts.app_id, slot)
    return {
        apiVersion = "v1",
        kind = "Service",
        metadata = {
            name = names.slot_app_name(opts.app_id, slot),
            namespace = opts.apps_namespace,
            labels = labels,
        },
        spec = {
            -- 使用稳定 ClusterIP + publishNotReadyAddresses，避免 Headless Service 在 CoreDNS cache 30s 期间指向已销毁的旧 Pod IP。
            publishNotReadyAddresses = true,
            selector = {
                ["skynet.io/app"] = opts.app_id,
                ["skynet.io/role"] = role,
            },
            ports = {
                {
                    name = "cluster",
                    port = M.APP_CLUSTER_PORT,
                    targetPort = M.APP_CLUSTER_PORT,
                    protocol = "TCP",
                },
            },
        },
    }
end

---@param opts table
---@return table
function M.runtime_secret(opts)
    local slot = names.normalize_slot(opts.slot)
    local env = assert(type(opts.env) == "table" and opts.env, "缺少运行时环境变量")
    local env_hash = opts.env_hash or M.env_hash(env)
    local labels = slot_labels(opts.project, opts.app_id, slot, {
        ["skynet.io/env-hash"] = env_hash,
    })
    return {
        apiVersion = "v1",
        kind = "Secret",
        immutable = true,
        metadata = {
            name = names.env_secret_name(opts.app_id, env_hash, slot),
            namespace = opts.apps_namespace,
            labels = labels,
        },
        type = "Opaque",
        stringData = env,
    }
end

---@param opts table
---@return table?
function M.pvc(opts)
    local slot = names.normalize_slot(opts.slot)
    local deploy = type(opts.deploy) == "table" and opts.deploy or nil
    local mount_path = deploy and deploy.volume_mount_path or nil
    if type(mount_path) ~= "string" or mount_path == "" then
        return nil
    end
    local labels = slot_labels(opts.project, opts.app_id, slot)
    local spec = {
        accessModes = { opts.volume_access_mode or "ReadWriteOnce" },
        resources = {
            requests = {
                storage = opts.volume_size or "10Gi",
            },
        },
    }
    if type(opts.storage_class) == "string" and opts.storage_class ~= "" then
        spec.storageClassName = opts.storage_class
    end
    return {
        apiVersion = "v1",
        kind = "PersistentVolumeClaim",
        metadata = {
            name = names.pvc_name(opts.app_id, slot),
            namespace = opts.apps_namespace,
            labels = labels,
        },
        spec = spec,
    }
end

---@param opts table
---@return table
function M.deployment(opts)
    assert(type(opts.image) == "string" and opts.image:find("@sha256:", 1, true),
        "K8s 应用主镜像必须锁定 @sha256 摘要")
    local slot = names.normalize_slot(opts.slot)
    local role = names.slot_role(slot)
    local deploy = type(opts.deploy) == "table" and opts.deploy or {}
    local labels = slot_labels(opts.project, opts.app_id, slot)
    local name = names.slot_app_name(opts.app_id, slot)
    local env_secret_name = opts.env_secret_name
    if not env_secret_name then
        local env_hash = opts.env_hash or (type(opts.env) == "table" and M.env_hash(opts.env) or nil)
        env_secret_name = names.env_secret_name(opts.app_id, assert(env_hash, "缺少 env_hash 或 env_secret_name"), slot)
    end
    local memory_mib = math.tointeger(deploy.memory_mib) or 512
    local is_platform = opts.is_platform_app == true

    local container = {
        name = "app",
        image = opts.image,
        imagePullPolicy = "IfNotPresent",
        envFrom = {
            {
                secretRef = {
                    name = env_secret_name,
                },
            },
        },
        ports = {
            {
                name = "cluster",
                containerPort = M.APP_CLUSTER_PORT,
                protocol = "TCP",
            },
        },
        securityContext = {
            allowPrivilegeEscalation = false,
            capabilities = {
                drop = { "ALL" },
            },
        },
        resources = {
            limits = {
                memory = tostring(memory_mib) .. "Mi",
            },
        },
        readinessProbe = {
            exec = {
                command = { "test", "-f", "/tmp/skynet-ready" },
            },
            initialDelaySeconds = 1,
            periodSeconds = 2,
        },
    }

    local volumes = {}
    local volume_mounts = {}
    if type(deploy.volume_mount_path) == "string" and deploy.volume_mount_path ~= "" then
        volumes[#volumes + 1] = {
            name = "app-vol",
            persistentVolumeClaim = {
                claimName = names.pvc_name(opts.app_id, slot),
            },
        }
        volume_mounts[#volume_mounts + 1] = {
            name = "app-vol",
            mountPath = deploy.volume_mount_path,
        }
    end
    if not is_platform then
        -- 独立业务应用启用只读根文件系统（阻断运行期改写 src/*.lua 借 /tmp/skynet-hotfix 绕过代码审查），
        -- 单独挂载有界 /tmp emptyDir，并配置 CPU 申请/上限。
        container.securityContext.readOnlyRootFilesystem = true
        container.resources.requests = {
            cpu = M.BUSINESS_CPU_REQUEST,
        }
        container.resources.limits.cpu = M.BUSINESS_CPU_LIMIT
        volumes[#volumes + 1] = {
            name = "tmp",
            emptyDir = {
                sizeLimit = M.BUSINESS_TMP_SIZE_LIMIT,
            },
        }
        volume_mounts[#volume_mounts + 1] = {
            name = "tmp",
            mountPath = "/tmp",
        }
    end
    if #volume_mounts > 0 then
        container.volumeMounts = volume_mounts
    end

    local pod_spec = {
        automountServiceAccountToken = false,
        enableServiceLinks = false,
        terminationGracePeriodSeconds = 30,
        containers = { container },
    }
    if not is_platform and type(opts.image_pull_secret) == "string" and opts.image_pull_secret ~= "" then
        pod_spec.imagePullSecrets = {
            { name = opts.image_pull_secret },
        }
    end
    if #volumes > 0 then
        pod_spec.volumes = volumes
    end

    return {
        apiVersion = "apps/v1",
        kind = "Deployment",
        metadata = {
            name = name,
            namespace = opts.apps_namespace,
            labels = labels,
        },
        spec = {
            replicas = opts.replicas == nil and 1 or opts.replicas,
            strategy = {
                type = "Recreate",
            },
            selector = {
                matchLabels = {
                    ["skynet.io/app"] = opts.app_id,
                    ["skynet.io/role"] = role,
                },
            },
            template = {
                metadata = {
                    labels = labels,
                },
                spec = pod_spec,
            },
        },
    }
end

local function dns_egress_rule()
    return {
        to = {
            {
                namespaceSelector = {
                    matchLabels = {
                        ["kubernetes.io/metadata.name"] = "kube-system",
                    },
                },
                podSelector = {
                    matchLabels = {
                        ["k8s-app"] = "kube-dns",
                    },
                },
            },
        },
        ports = {
            { protocol = "UDP", port = 53 },
            { protocol = "TCP", port = 53 },
        },
    }
end

local function core_egress_rule(core_namespace, component, port)
    return {
        to = {
            {
                namespaceSelector = {
                    matchLabels = {
                        ["kubernetes.io/metadata.name"] = core_namespace,
                    },
                },
                podSelector = {
                    matchLabels = {
                        ["skynet.io/component"] = component,
                    },
                },
            },
        },
        ports = {
            { protocol = "TCP", port = port },
        },
    }
end

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(input)
    local out = {}
    local len = #input
    for i = 1, len, 3 do
        local b1, b2, b3 = input:byte(i, i + 2)
        local n = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
        local c1 = math.floor(n / 262144) % 64 + 1
        local c2 = math.floor(n / 4096) % 64 + 1
        local c3 = math.floor(n / 64) % 64 + 1
        local c4 = n % 64 + 1
        out[#out + 1] = B64_CHARS:sub(c1, c1)
            .. B64_CHARS:sub(c2, c2)
            .. (b2 and B64_CHARS:sub(c3, c3) or "=")
            .. (b3 and B64_CHARS:sub(c4, c4) or "=")
    end
    return table.concat(out)
end

---编译业务子应用命名空间的只读 OCI 拉镜 Secret（kubernetes.io/dockerconfigjson）。
---@param opts { project: string, apps_namespace: string, name?: string, server: string, username: string, password: string }
---@return table
function M.pull_secret(opts)
    assert(type(opts.project) == "string" and opts.project ~= "", "缺少 project")
    assert(type(opts.apps_namespace) == "string" and opts.apps_namespace ~= "", "缺少 apps_namespace")
    assert(type(opts.server) == "string" and opts.server ~= "", "缺少镜像仓库地址")
    assert(type(opts.username) == "string" and opts.username ~= "", "缺少拉镜账号")
    assert(type(opts.password) == "string" and opts.password ~= "", "缺少拉镜凭据")
    local auth_b64 = base64_encode(opts.username .. ":" .. opts.password)
    local docker_cfg = json.encode({
        auths = {
            [opts.server] = {
                username = opts.username,
                password = opts.password,
                auth = auth_b64,
            },
        },
    })
    return {
        apiVersion = "v1",
        kind = "Secret",
        type = "kubernetes.io/dockerconfigjson",
        metadata = {
            name = opts.name or "skynet-apps-gitea-pull",
            namespace = opts.apps_namespace,
            labels = {
                ["skynet.io/project"] = opts.project,
                ["skynet.io/component"] = "gitea-pull-secret",
            },
        },
        stringData = {
            [".dockerconfigjson"] = docker_cfg,
        },
    }
end

local function cidr_egress_rule(cidrs, port)
    local peers = {}
    for i = 1, #cidrs do
        peers[i] = { ipBlock = { cidr = cidrs[i] } }
    end
    return {
        to = peers,
        ports = {
            { protocol = "TCP", port = port },
        },
    }
end

local function public_internet_ipblock(extra_except_cidrs)
    local except = {}
    local seen = {}
    for i = 1, #M.BLOCKED_IPV4_CIDRS do
        local cidr = M.BLOCKED_IPV4_CIDRS[i]
        seen[cidr] = true
        except[#except + 1] = cidr
    end
    if type(extra_except_cidrs) == "table" then
        for i = 1, #extra_except_cidrs do
            local cidr = extra_except_cidrs[i]
            if type(cidr) == "string" and cidr ~= "" and not seen[cidr] then
                seen[cidr] = true
                except[#except + 1] = cidr
            end
        end
    end
    return {
        ipBlock = {
            cidr = "0.0.0.0/0",
            except = except,
        },
    }
end

M.DEFAULT_TEST_QUOTA = {
    max_memory_mib = 512,
    allow_egress = false,
    allow_volume = false,
}

---归一化测试槽资源额度（单一真源，供 AppCatalog / Deployment / k8s_deployer 共用）。
---未配置 max_memory_mib 时使用默认基线 512 MiB；若已显式存储了非法值（< 64 或非整数），
---归零以保持 fail-closed，绝不静默放宽回默认值。
---@param test_quota table?
---@return { max_memory_mib: integer, allow_egress: boolean, allow_volume: boolean }
function M.normalize_test_quota(test_quota)
    local q = type(test_quota) == "table" and test_quota or nil
    local max_mem = M.DEFAULT_TEST_QUOTA.max_memory_mib
    if q and q.max_memory_mib ~= nil then
        local parsed = math.tointeger(q.max_memory_mib)
        if parsed and parsed >= 64 then
            max_mem = parsed
        else
            max_mem = 0
        end
    end
    return {
        max_memory_mib = max_mem,
        allow_egress = q and q.allow_egress == true or false,
        allow_volume = q and q.allow_volume == true or false,
    }
end

---校验测试槽部署清单是否满足已批准额度，返回通过标记、超限原因与目标/已批额度。
---@param deploy table?
---@param test_quota table?
---@return boolean ok
---@return string? reason
---@return { max_memory_mib: integer, allow_egress: boolean, allow_volume: boolean } desired
---@return { max_memory_mib: integer, allow_egress: boolean, allow_volume: boolean } approved
function M.check_test_quota(deploy, test_quota)
    local approved = M.normalize_test_quota(test_quota)
    local d = type(deploy) == "table" and deploy or {}
    local req_mem = math.tointeger(d.memory_mib) or M.DEFAULT_TEST_QUOTA.max_memory_mib
    local req_egress = d.egress == true
    local req_vol = type(d.volume_mount_path) == "string" and d.volume_mount_path ~= ""
    local desired = {
        max_memory_mib = math.max(approved.max_memory_mib, req_mem),
        allow_egress = approved.allow_egress or req_egress,
        allow_volume = approved.allow_volume or req_vol,
    }
    if approved.max_memory_mib < 64 then
        return false, "测试槽资源额度配置异常（内存上限必须为不小于 64 MiB 的整数）", desired, approved
    end
    if req_mem > approved.max_memory_mib then
        return false, string.format("测试槽内存申请 %dMi 超出已批准额度 %dMi", req_mem, approved.max_memory_mib),
            desired, approved
    end
    if req_egress and not approved.allow_egress then
        return false, "测试槽出网权限尚未获得管理员批准", desired, approved
    end
    if req_vol and not approved.allow_volume then
        return false, "测试槽持久化存储卷尚未获得管理员批准", desired, approved
    end
    return true, nil, desired, approved
end

---测试槽编排兜底校验：禁止任何未经审批的超额内存、出网或持久化卷生效。
---@param deploy table?
---@param test_quota table?
function M.assert_test_quota(deploy, test_quota)
    local ok, reason = M.check_test_quota(deploy, test_quota)
    assert(ok, reason)
end

---@param opts table
---@return table
function M.app_network_policy(opts)
    local slot = names.normalize_slot(opts.slot)
    local role = names.slot_role(slot)
    local deploy = type(opts.deploy) == "table" and opts.deploy or {}
    local labels = slot_labels(opts.project, opts.app_id, slot)
    local core_ns = assert(opts.core_namespace, "缺少 core_namespace")
    local has_sandboxes = slot == "prod"
        and type(deploy.sandboxes) == "table" and type(deploy.sandboxes.templates) == "table"

    local deploy_mode = opts.deploy_mode or "local"
    local mongo_cidrs = type(opts.mongo_egress_cidrs) == "table" and opts.mongo_egress_cidrs or {}
    local gitea_cidrs = type(opts.gitea_egress_cidrs) == "table" and opts.gitea_egress_cidrs or {}
    local egress = {
        dns_egress_rule(),
        core_egress_rule(core_ns, "app-center", 18081),
        core_egress_rule(core_ns, "gateway", 18082),
    }
    if deploy_mode == "external-local" or #mongo_cidrs > 0 then
        assert(#mongo_cidrs > 0, "external-local 模式必须配置外部 MongoDB 稳定 IP/CIDR（mongo_egress_cidrs）")
        egress[#egress + 1] = cidr_egress_rule(mongo_cidrs, math.tointeger(opts.mongo_port) or 27017)
    else
        egress[#egress + 1] = core_egress_rule(core_ns, "mongodb", 27017)
    end
    if has_sandboxes then
        egress[#egress + 1] = core_egress_rule(core_ns, "sandbox-manager", 18091)
    end
    if slot == "prod" and opts.is_platform_app == true and opts.app_id == "agent" then
        if deploy_mode == "external-local" or #gitea_cidrs > 0 then
            assert(#gitea_cidrs > 0, "external-local 模式必须配置外部 Gitea 稳定 IP/CIDR（gitea_egress_cidrs）")
            egress[#egress + 1] = cidr_egress_rule(gitea_cidrs, math.tointeger(opts.gitea_port) or 443)
        else
            egress[#egress + 1] = core_egress_rule(core_ns, "gitea", 3000)
        end
    end
    if slot == "prod" and type(opts.app_builder_addr) == "string" and opts.app_builder_addr ~= "" then
        egress[#egress + 1] = core_egress_rule(core_ns, "app-builder", parse_endpoint_port(opts.app_builder_addr, 18095))
    end
    if deploy.egress == true then
        egress[#egress + 1] = {
            to = { public_internet_ipblock(opts.is_platform_app == true and opts.app_id == "agent" and nil or gitea_cidrs) },
        }
    end

    return {
        apiVersion = "networking.k8s.io/v1",
        kind = "NetworkPolicy",
        metadata = {
            name = names.slot_app_name(opts.app_id, slot),
            namespace = opts.apps_namespace,
            labels = labels,
        },
        spec = {
            podSelector = {
                matchLabels = {
                    ["skynet.io/app"] = opts.app_id,
                    ["skynet.io/role"] = role,
                },
            },
            policyTypes = { "Ingress", "Egress" },
            ingress = {
                {
                    from = {
                        {
                            namespaceSelector = {
                                matchLabels = {
                                    ["kubernetes.io/metadata.name"] = core_ns,
                                },
                            },
                            podSelector = {
                                matchExpressions = {
                                    {
                                        key = "skynet.io/component",
                                        operator = "In",
                                        values = { "gateway", "app-center" },
                                    },
                                },
                            },
                        },
                    },
                    ports = {
                        { protocol = "TCP", port = M.APP_CLUSTER_PORT },
                    },
                },
            },
            egress = egress,
        },
    }
end

---@param opts table
---@return table[]
function M.sandbox_network_policies(opts)
    local deploy = type(opts.deploy) == "table" and opts.deploy or nil
    if not deploy or type(deploy.sandboxes) ~= "table" or type(deploy.sandboxes.templates) ~= "table" then
        return {}
    end
    local tpl_names = {}
    for tpl_name in pairs(deploy.sandboxes.templates) do
        tpl_names[#tpl_names + 1] = tpl_name
    end
    table.sort(tpl_names)

    local app_hash = names.app_hash(opts.app_id)
    local policies = {}
    for _, tpl_name in ipairs(tpl_names) do
        local tpl = deploy.sandboxes.templates[tpl_name]
        local labels = names.base_labels(opts.project, opts.app_id, "sandbox", {
            ["skynet.io/sandbox-template"] = tpl_name,
        })
        local egress = { dns_egress_rule() }
        if type(tpl) == "table" and tpl.egress == true and type(tpl.egress_ports) == "table" then
            local port_set = {}
            for _, p in ipairs(tpl.egress_ports) do
                if math.type(p) == "integer" and p >= 1 and p <= 65535 then
                    port_set[p] = true
                end
            end
            local sorted_ports = {}
            for p in pairs(port_set) do sorted_ports[#sorted_ports + 1] = p end
            table.sort(sorted_ports)
            if #sorted_ports > 0 then
                local rules_ports = {}
                for _, p in ipairs(sorted_ports) do
                    rules_ports[#rules_ports + 1] = { protocol = "TCP", port = p }
                    if p == 53 then
                        rules_ports[#rules_ports + 1] = { protocol = "UDP", port = 53 }
                    end
                end
                egress[#egress + 1] = {
                    to = { public_internet_ipblock(opts.gitea_egress_cidrs) },
                    ports = rules_ports,
                }
            end
        end
        if type(tpl) == "table" and type(tpl.internal_targets) == "table" then
            for _, target_name in ipairs(tpl.internal_targets) do
                if target_name == "platform_web" then
                    local core_ns = assert(opts.core_namespace, "沙盒内部目标 platform_web 缺少 core_namespace")
                    local target_addr = type(opts.internal_targets) == "table" and opts.internal_targets.platform_web or
                        nil
                    local web_port = parse_endpoint_port(assert(target_addr, "缺少 platform_web 解析目标地址"))
                    egress[#egress + 1] = core_egress_rule(core_ns, "web-client", web_port)
                end
            end
        end

        policies[#policies + 1] = {
            apiVersion = "networking.k8s.io/v1",
            kind = "NetworkPolicy",
            metadata = {
                name = names.sandbox_policy_name(opts.app_id, tpl_name),
                namespace = opts.apps_namespace,
                labels = labels,
            },
            spec = {
                podSelector = {
                    matchLabels = {
                        ["skynet.io/app-hash"] = app_hash,
                        ["skynet.io/role"] = "sandbox",
                        ["skynet.io/sandbox-template"] = tpl_name,
                    },
                },
                policyTypes = { "Ingress", "Egress" },
                ingress = setmetatable({}, json.empty_array_mt),
                egress = egress,
            },
        }
    end
    return policies
end

return M
