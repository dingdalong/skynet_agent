local json = require("cjson")
local kubectl = require("k8s.kubectl")

local M = {}

M.APP_CLUSTER_PORT = 18090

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

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_DEC = {}
for i = 1, #B64_ALPHABET do
    B64_DEC[B64_ALPHABET:byte(i)] = i - 1
end

---@param input string
---@return string
function M.base64_decode(input)
    local cleaned = input:gsub("%s+", "")
    local out = {}
    local i = 1
    local len = #cleaned
    while i <= len do
        local c1, c2, c3, c4 = cleaned:byte(i, i + 3)
        i = i + 4
        local v1 = B64_DEC[c1]
        local v2 = B64_DEC[c2]
        if not v1 or not v2 then break end
        local b1 = (v1 << 2) | (v2 >> 4)
        out[#out + 1] = string.char(b1 & 0xff)
        if c3 and c3 ~= 61 then -- '='
            local v3 = B64_DEC[c3]
            if not v3 then break end
            local b2 = ((v2 & 0x0f) << 4) | (v3 >> 2)
            out[#out + 1] = string.char(b2 & 0xff)
            if c4 and c4 ~= 61 then
                local v4 = B64_DEC[c4]
                if not v4 then break end
                local b3 = ((v3 & 0x03) << 6) | v4
                out[#out + 1] = string.char(b3 & 0xff)
            end
        end
    end
    return table.concat(out)
end

---@param app_id string
---@return string
function M.app_hash(app_id)
    return kubectl.app_hash(app_id)
end

---@param app_id string
---@return string
function M.app_name(app_id)
    return "app-" .. M.app_hash(app_id)
end

---@param app_id string
---@return string
function M.secret_name(app_id)
    return M.app_name(app_id) .. "-runtime"
end

---@param app_id string
---@return string
function M.pvc_name(app_id)
    return "vol-" .. M.app_hash(app_id)
end

---@param app_id string
---@return string
function M.sandbox_policy_name(app_id)
    return "sb-" .. M.app_hash(app_id)
end

---@param app_id string
---@param apps_namespace string
---@return string
function M.headless_host(app_id, apps_namespace)
    return string.format("%s.%s.svc", M.app_name(app_id), apps_namespace)
end

local function base_labels(project, app_id, role)
    return {
        ["skynet.io/project"] = project,
        ["skynet.io/app"] = app_id,
        ["skynet.io/app-hash"] = M.app_hash(app_id),
        ["skynet.io/role"] = role or "app",
    }
end

---从现有 K8s Secret 解码所有环境变量与当前 runtime-revision 注解。
---@param existing table?
---@return table<string, string> env_map, integer revision
function M.decode_secret(existing)
    local env_map = {}
    local revision = 0
    if type(existing) ~= "table" then
        return env_map, revision
    end
    local annotations = type(existing.metadata) == "table" and existing.metadata.annotations or nil
    if type(annotations) == "table" and annotations["skynet.io/runtime-revision"] then
        revision = math.tointeger(annotations["skynet.io/runtime-revision"]) or 0
    end
    if type(existing.data) == "table" then
        for key, b64 in pairs(existing.data) do
            if type(b64) == "string" then
                env_map[key] = M.base64_decode(b64)
            end
        end
    end
    return env_map, revision
end

local function same_database_json(left_raw, right_table)
    if type(left_raw) ~= "string" then return false end
    local ok, decoded = pcall(json.decode, left_raw)
    if not ok or type(decoded) ~= "table" then return false end
    for k, v in pairs(right_table) do
        if decoded[k] ~= v then return false end
    end
    for k in pairs(decoded) do
        if right_table[k] == nil then return false end
    end
    return true
end

---比对现有 Secret 内容与目标运行时变量（含结构化比对 APP_DATABASE_CONFIG）。
---@param current_env table<string, string>
---@param desired_env table<string, string>
---@param database table
---@return boolean changed
function M.secret_changed(current_env, desired_env, database)
    for key, value in pairs(desired_env) do
        if key == "APP_DATABASE_CONFIG" then
            if not same_database_json(current_env[key], database) then
                return true
            end
        elseif current_env[key] ~= value then
            return true
        end
    end
    for key in pairs(current_env) do
        if desired_env[key] == nil then
            return true
        end
    end
    return false
end

---@param opts table
---@return table
function M.headless_service(opts)
    local labels = base_labels(opts.project, opts.app_id, "app")
    return {
        apiVersion = "v1",
        kind = "Service",
        metadata = {
            name = M.app_name(opts.app_id),
            namespace = opts.apps_namespace,
            labels = labels,
        },
        spec = {
            -- 使用稳定 ClusterIP + publishNotReadyAddresses，避免 Headless Service 在 CoreDNS cache 30s 期间指向已销毁的旧 Pod IP。
            publishNotReadyAddresses = true,
            selector = {
                ["skynet.io/app"] = opts.app_id,
                ["skynet.io/role"] = "app",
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
    local labels = base_labels(opts.project, opts.app_id, "app")
    local revision = assert(math.tointeger(opts.runtime_revision), "缺少 runtime_revision")
    return {
        apiVersion = "v1",
        kind = "Secret",
        metadata = {
            name = M.secret_name(opts.app_id),
            namespace = opts.apps_namespace,
            labels = labels,
            annotations = {
                ["skynet.io/runtime-revision"] = tostring(revision),
            },
        },
        type = "Opaque",
        stringData = opts.env,
    }
end

---@param opts table
---@return table?
function M.pvc(opts)
    local deploy = type(opts.deploy) == "table" and opts.deploy or nil
    local mount_path = deploy and deploy.volume_mount_path or nil
    if type(mount_path) ~= "string" or mount_path == "" then
        return nil
    end
    local labels = base_labels(opts.project, opts.app_id, "app")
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
            name = M.pvc_name(opts.app_id),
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
    local deploy = type(opts.deploy) == "table" and opts.deploy or {}
    local labels = base_labels(opts.project, opts.app_id, "app")
    local name = M.app_name(opts.app_id)
    local revision = assert(math.tointeger(opts.runtime_revision), "缺少 runtime_revision")
    local memory_mib = math.tointeger(deploy.memory_mib) or 512

    local container = {
        name = "app",
        image = opts.image,
        imagePullPolicy = "IfNotPresent",
        envFrom = {
            {
                secretRef = {
                    name = M.secret_name(opts.app_id),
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
        lifecycle = {
            preStop = {
                exec = {
                    command = {
                        "/bin/sh",
                        "-c",
                        "touch /tmp/skynet-stop && i=0; while [ $i -lt 30 ] && [ -f /tmp/skynet-ready ]; do sleep 0.5; i=$((i+1)); done",
                    },
                },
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
    if type(deploy.volume_mount_path) == "string" and deploy.volume_mount_path ~= "" then
        volumes[#volumes + 1] = {
            name = "app-vol",
            persistentVolumeClaim = {
                claimName = M.pvc_name(opts.app_id),
            },
        }
        container.volumeMounts = {
            {
                name = "app-vol",
                mountPath = deploy.volume_mount_path,
            },
        }
    end

    local pod_spec = {
        automountServiceAccountToken = false,
        enableServiceLinks = false,
        terminationGracePeriodSeconds = 30,
        containers = { container },
    }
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
                    ["skynet.io/role"] = "app",
                },
            },
            template = {
                metadata = {
                    labels = labels,
                    annotations = {
                        ["skynet.io/runtime-revision"] = tostring(revision),
                    },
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

local function public_internet_ipblock()
    local except = {}
    for i = 1, #M.BLOCKED_IPV4_CIDRS do
        except[i] = M.BLOCKED_IPV4_CIDRS[i]
    end
    return {
        ipBlock = {
            cidr = "0.0.0.0/0",
            except = except,
        },
    }
end

---@param opts table
---@return table
function M.app_network_policy(opts)
    local deploy = type(opts.deploy) == "table" and opts.deploy or {}
    local labels = base_labels(opts.project, opts.app_id, "app")
    local core_ns = assert(opts.core_namespace, "缺少 core_namespace")
    local has_sandboxes = type(deploy.sandboxes) == "table" and type(deploy.sandboxes.templates) == "table"

    local egress = {
        dns_egress_rule(),
        core_egress_rule(core_ns, "app-center", 18081),
        core_egress_rule(core_ns, "gateway", 18082),
        core_egress_rule(core_ns, "mongodb", 27017),
    }
    if has_sandboxes then
        egress[#egress + 1] = core_egress_rule(core_ns, "sandbox-manager", 18091)
    end
    if deploy.egress == true then
        egress[#egress + 1] = {
            to = { public_internet_ipblock() },
        }
    end

    return {
        apiVersion = "networking.k8s.io/v1",
        kind = "NetworkPolicy",
        metadata = {
            name = M.app_name(opts.app_id),
            namespace = opts.apps_namespace,
            labels = labels,
        },
        spec = {
            podSelector = {
                matchLabels = {
                    ["skynet.io/app"] = opts.app_id,
                    ["skynet.io/role"] = "app",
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
---@return table?
function M.sandbox_network_policy(opts)
    local deploy = type(opts.deploy) == "table" and opts.deploy or nil
    if not deploy or type(deploy.sandboxes) ~= "table" or type(deploy.sandboxes.templates) ~= "table" then
        return nil
    end
    local labels = base_labels(opts.project, opts.app_id, "sandbox")
    local port_set = {}
    local any_egress = false
    for _, tpl in pairs(deploy.sandboxes.templates) do
        if type(tpl) == "table" and tpl.egress == true and type(tpl.egress_ports) == "table" then
            any_egress = true
            for _, p in ipairs(tpl.egress_ports) do
                if math.type(p) == "integer" and p >= 1 and p <= 65535 then
                    port_set[p] = true
                end
            end
        end
    end

    local egress = { dns_egress_rule() }
    if any_egress then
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
                to = { public_internet_ipblock() },
                ports = rules_ports,
            }
        end
    end

    return {
        apiVersion = "networking.k8s.io/v1",
        kind = "NetworkPolicy",
        metadata = {
            name = M.sandbox_policy_name(opts.app_id),
            namespace = opts.apps_namespace,
            labels = labels,
        },
        spec = {
            podSelector = {
                matchLabels = {
                    ["skynet.io/app"] = opts.app_id,
                    ["skynet.io/role"] = "sandbox",
                },
            },
            policyTypes = { "Ingress", "Egress" },
            ingress = setmetatable({}, json.empty_array_mt),
            egress = egress,
        },
    }
end

return M
