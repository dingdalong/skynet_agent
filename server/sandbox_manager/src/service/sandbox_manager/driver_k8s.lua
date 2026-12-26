local class = require("class")
local crypto = require("helper.crypto")
local skynet = require("skynet")
local json = require("cjson")
local kubectl = require("k8s.kubectl")
local names = require("k8s.names")
local log = require("log")

local READY_POLL_TICKS = 20
local FATAL_WAIT_REASONS = {
    ImagePullBackOff = true,
    ErrImagePull = true,
    InvalidImageName = true,
    CreateContainerConfigError = true,
    CreateContainerError = true,
    RunContainerError = true,
}

---@class sandbox_manager.K8sDriver
---@field project string
---@field apps_namespace string
---@field timeout_ticks integer
local K8sDriver = class()

---@param project string
---@param apps_namespace string
---@param timeout_ticks integer?
function K8sDriver:ctor(project, apps_namespace, timeout_ticks)
    self.project = assert(project, "缺少项目名称")
    self.apps_namespace = assert(apps_namespace, "缺少应用命名空间")
    self.timeout_ticks = timeout_ticks or 6000
end

---@param spec table
---@return string
local function format_egress_ports(spec)
    local ports = {}
    if type(spec.template) == "table" and type(spec.template.egress_ports) == "table" then
        for _, p in ipairs(spec.template.egress_ports) do
            ports[#ports + 1] = tostring(p)
        end
    end
    return table.concat(ports, ",")
end

---@param user_str string?
---@return integer uid, integer gid
local function parse_uid_gid(user_str)
    if type(user_str) == "string" then
        local u, g = user_str:match("^(%d+):(%d+)$")
        if u and g then
            return math.tointeger(u), math.tointeger(g)
        end
    end
    return 65532, 65532
end

---根据沙盒策略编译同生共死 Pod 清单（纯函数，便于单测验证安全基线与 VAP 约束）。
---@param project string
---@param apps_namespace string
---@param spec table
---@param pod_name string
---@return table manifest
function K8sDriver.build_pod(project, apps_namespace, spec, pod_name)
    local app_id = assert(spec.app_id, "缺少 app_id")
    local owner = assert(type(spec.owner) == "table" and spec.owner, "缺少归属应用 Pod 信息")
    local owner_prefix = names.app_name(app_id) .. "-"
    assert(type(owner.name) == "string" and owner.name:sub(1, #owner_prefix) == owner_prefix,
        "沙盒归属应用 Pod 名称无效: " .. tostring(owner.name))
    assert(type(owner.uid) == "string" and owner.uid ~= "", "沙盒归属应用 Pod UID 无效")
    local pvc_name = names.pvc_name(app_id)
    local ports_csv = format_egress_ports(spec)

    local containers = {}
    local volumes = {}
    local has_app_vol = false

    for _, c in ipairs(spec.template.containers) do
        local image = assert(c.image_id or c.image, "沙盒容器缺少镜像")
        assert(type(image) == "string" and image:find("@sha256:", 1, true),
            "K8s 沙盒镜像必须锁定 @sha256 摘要: " .. tostring(image))
        local uid, gid = parse_uid_gid(c.user)
        local tmp_vol = "tmp-" .. c.name
        volumes[#volumes + 1] = {
            name = tmp_vol,
            emptyDir = {
                sizeLimit = tostring(c.tmpfs_mib or 256) .. "Mi",
            },
        }
        local mounts = {
            { name = tmp_vol, mountPath = "/tmp" },
        }
        if c.shm_mib and c.shm_mib > 0 then
            local shm_vol = "shm-" .. c.name
            volumes[#volumes + 1] = {
                name = shm_vol,
                emptyDir = {
                    medium = "Memory",
                    sizeLimit = tostring(c.shm_mib) .. "Mi",
                },
            }
            mounts[#mounts + 1] = { name = shm_vol, mountPath = "/dev/shm" }
        end
        if type(c.mount_app_volume) == "table" then
            assert(type(spec.subpath) == "string" and spec.subpath ~= "", "沙盒容器要求提供合法 subpath")
            if not has_app_vol then
                has_app_vol = true
                volumes[#volumes + 1] = {
                    name = "app-vol",
                    persistentVolumeClaim = {
                        claimName = pvc_name,
                    },
                }
            end
            mounts[#mounts + 1] = {
                name = "app-vol",
                mountPath = assert(c.mount_app_volume.mount_path, "缺少卷挂载路径"),
                subPath = spec.subpath,
            }
        end

        local container_env = {
            { name = "SKYNET_SANDBOX_TCP_PORTS", value = ports_csv },
        }
        local internal_targets = spec.resolved_internal_targets
            or (type(spec.template) == "table" and spec.template.resolved_internal_targets or nil)
        if type(internal_targets) == "table" and type(internal_targets.platform_web) == "string"
            and internal_targets.platform_web ~= "" then
            container_env[#container_env + 1] = {
                name = "SKYNET_BROWSER_PLATFORM_WEB_TARGET",
                value = internal_targets.platform_web,
            }
            if type(internal_targets.platform_web_entry_port) == "string"
                and internal_targets.platform_web_entry_port ~= "" then
                container_env[#container_env + 1] = {
                    name = "SKYNET_BROWSER_PLATFORM_WEB_ENTRY_PORT",
                    value = internal_targets.platform_web_entry_port,
                }
            end
        end

        local mem_limit = c.memory_mib or 512
        local mem_request = math.min(mem_limit, 128)
        local container_spec = {
            name = c.name,
            image = image,
            imagePullPolicy = "IfNotPresent",
            env = container_env,
            securityContext = {
                allowPrivilegeEscalation = false,
                readOnlyRootFilesystem = true,
                runAsNonRoot = true,
                runAsUser = uid,
                runAsGroup = gid,
                capabilities = {
                    drop = { "ALL" },
                },
            },
            resources = {
                requests = {
                    memory = tostring(mem_request) .. "Mi",
                },
                limits = {
                    memory = tostring(mem_limit) .. "Mi",
                },
            },
            volumeMounts = mounts,
        }
        if type(c.command) == "table" and #c.command > 0 then
            container_spec.command = c.command
        end
        if type(c.workdir) == "string" and c.workdir ~= "" then
            container_spec.workingDir = c.workdir
        end
        containers[#containers + 1] = container_spec
    end

    local labels = names.base_labels(project, app_id, "sandbox", {
        ["skynet.io/sandbox-manager"] = project,
        ["skynet.io/sandbox-template"] = tostring(spec.template_name or "workspace"),
        ["skynet.io/sandbox-lease"] = tostring(spec.lease_hash or ""),
        ["skynet.io/owner-uid"] = owner.uid,
    })

    return {
        apiVersion = "v1",
        kind = "Pod",
        metadata = {
            name = pod_name,
            namespace = apps_namespace,
            labels = labels,
            annotations = {
                ["skynet.io/project-name"] = tostring(spec.display_name or ""),
            },
            ownerReferences = {
                {
                    apiVersion = "v1",
                    kind = "Pod",
                    name = owner.name,
                    uid = owner.uid,
                    controller = false,
                    blockOwnerDeletion = false,
                },
            },
        },
        spec = {
            restartPolicy = "Never",
            terminationGracePeriodSeconds = 2,
            automountServiceAccountToken = false,
            enableServiceLinks = false,
            securityContext = {
                runAsNonRoot = true,
                runAsUser = 65532,
                runAsGroup = 65532,
                fsGroup = 65532,
            },
            containers = containers,
            volumes = volumes,
        },
    }
end

function K8sDriver:_kubectl_opts(extra)
    local opts = {
        skynet = skynet,
        timeout_ms = self.timeout_ticks * 10,
    }
    if type(extra) == "table" then
        for k, v in pairs(extra) do opts[k] = v end
    end
    return opts
end

---@param pod table
---@param expected_names table<string, boolean>
---@return boolean alive, string? fatal_reason
local function pod_status(pod, expected_names)
    if type(pod) ~= "table" or type(pod.metadata) ~= "table" or type(pod.status) ~= "table" then
        return false, "invalid pod status"
    end
    if pod.metadata.deletionTimestamp then
        return false, "terminating"
    end
    local phase = pod.status.phase
    if phase == "Failed" or phase == "Succeeded" then
        return false, "phase=" .. tostring(phase)
    end
    local statuses = {}
    for _, st in ipairs(pod.status.containerStatuses or {}) do
        if type(st) == "table" and st.name then
            statuses[st.name] = st
            if st.state and st.state.terminated then
                return false, "container " .. st.name .. " terminated: " .. tostring(st.state.terminated.reason)
            end
            if st.state and st.state.waiting and FATAL_WAIT_REASONS[st.state.waiting.reason] then
                return false, "container " .. st.name .. " waiting: " .. tostring(st.state.waiting.reason)
            end
        end
    end
    if phase ~= "Running" then
        return false, nil
    end
    for name in pairs(expected_names) do
        local st = statuses[name]
        if not st or not st.ready or not (st.state and st.state.running) then
            return false, nil
        end
    end
    return true, nil
end

function K8sDriver:cleanup_orphans()
    local selector = "skynet.io/sandbox-manager=" .. self.project
    local ok, err = kubectl.delete(self.apps_namespace, "pod", nil, self:_kubectl_opts({
        selector = selector,
        grace_period = 2,
        wait = false,
    }))
    if not ok then
        log.failure("sandbox_manager", "cleanup_orphans", err)
    end
end

---查找应用当前运行中的主 Pod（作为沙盒 Pod 的 ownerReference 归属对象）。
---@param app_id string
---@return { name: string, uid: string }? owner, "ok" | "missing" | "unknown" state
function K8sDriver:resolve_app_owner(app_id)
    local selector = "skynet.io/role=app,skynet.io/app=" .. app_id
    local list, err = kubectl.get_json(self.apps_namespace, "pods", nil, self:_kubectl_opts({
        selector = selector,
        timeout_ms = 10000,
    }))
    if not list then
        if err == "not_found" then
            return nil, "missing"
        end
        return nil, "unknown"
    end
    local prefix = names.app_name(app_id) .. "-"
    for _, pod in ipairs(list.items or {}) do
        local meta = type(pod) == "table" and pod.metadata or nil
        local status = type(pod) == "table" and pod.status or nil
        if type(meta) == "table"
            and not meta.deletionTimestamp
            and type(meta.name) == "string"
            and meta.name:sub(1, #prefix) == prefix
            and type(meta.uid) == "string"
            and meta.uid ~= ""
            and type(status) == "table"
            and status.phase == "Running" then
            return { name = meta.name, uid = meta.uid }, "ok"
        end
    end
    return nil, "missing"
end

---@param spec table
---@return { pod_name: string, lease_hash: string, owner_uid: string, containers: table<string, string>, expected: table<string, boolean> }
function K8sDriver:create_group(spec)
    local owner = assert(type(spec.owner) == "table" and spec.owner, "缺少归属应用 Pod 信息")
    local pod_name = names.sandbox_pod_name(spec.app_id, spec.lease_hash, crypto.random_hex(3))
    local manifest = K8sDriver.build_pod(self.project, self.apps_namespace, spec, pod_name)

    local ok, _, stderr = kubectl.apply(self.apps_namespace, json.encode(manifest), self:_kubectl_opts({
        field_manager = "skynet-sandbox-manager",
    }))
    assert(ok, "创建沙盒 Pod 失败: " .. tostring(stderr))

    local expected, containers = {}, {}
    for _, c in ipairs(spec.template.containers) do
        expected[c.name] = true
        containers[c.name] = c.name
    end

    local deadline = skynet.now() + self.timeout_ticks
    while true do
        local pod, err = kubectl.get_json(self.apps_namespace, "pod", pod_name, self:_kubectl_opts())
        if pod then
            local ready, fatal = pod_status(pod, expected)
            if ready then
                return {
                    pod_name = pod_name,
                    lease_hash = spec.lease_hash,
                    owner_uid = owner.uid,
                    containers = containers,
                    expected = expected,
                }
            end
            if fatal then
                self:destroy_group({ pod_name = pod_name, lease_hash = spec.lease_hash })
                error("沙盒 Pod 启动失败: " .. fatal)
            end
        elseif err == "not_found" then
            error("沙盒 Pod 已消失: " .. pod_name)
        end
        if skynet.now() >= deadline then
            self:destroy_group({ pod_name = pod_name, lease_hash = spec.lease_hash })
            error("等待沙盒 Pod 就绪超时: " .. pod_name)
        end
        skynet.sleep(READY_POLL_TICKS)
    end
end

---@param handle { pod_name: string, expected: table<string, boolean> }
---@return "alive" | "dead" | "unknown"
function K8sDriver:check_group(handle)
    if type(handle) ~= "table" or type(handle.pod_name) ~= "string" then
        return "dead"
    end
    local pod, err = kubectl.get_json(self.apps_namespace, "pod", handle.pod_name, self:_kubectl_opts({
        timeout_ms = 10000,
    }))
    if not pod then
        if err == "not_found" then
            return "dead"
        end
        return "unknown"
    end
    local alive, fatal = pod_status(pod, handle.expected or {})
    if alive then
        return "alive"
    end
    if fatal then
        return "dead"
    end
    if type(pod.status) == "table" and pod.status.phase == "Unknown" then
        return "unknown"
    end
    return "dead"
end

---@param handle { lease_hash: string?, pod_name: string? } | string
---@return boolean ok, string? err
function K8sDriver:destroy_group(handle)
    local lease_hash = type(handle) == "string" and handle
        or (type(handle) == "table" and handle.lease_hash or nil)
    if type(lease_hash) == "string" and lease_hash ~= "" then
        local selector = "skynet.io/sandbox-manager=" .. self.project
            .. ",skynet.io/sandbox-lease=" .. lease_hash
        return kubectl.delete(self.apps_namespace, "pod", nil, self:_kubectl_opts({
            selector = selector,
            grace_period = 2,
            wait = false,
        }))
    end
    if type(handle) == "table" and type(handle.pod_name) == "string" and handle.pod_name ~= "" then
        return kubectl.delete(self.apps_namespace, "pod", handle.pod_name, self:_kubectl_opts({
            grace_period = 2,
            wait = false,
        }))
    end
    return true, nil
end

---@param handle { pod_name: string, containers: table<string, string> }
---@param container_name string
---@param argv string[]
---@return userdata child
function K8sDriver:spawn_exec(handle, container_name, argv)
    assert(type(handle) == "table" and type(handle.pod_name) == "string", "缺少沙盒 Pod 句柄")
    assert(handle.containers and handle.containers[container_name],
        "找不到沙盒容器: " .. tostring(container_name))
    return kubectl.spawn_exec(self.apps_namespace, handle.pod_name, container_name, argv)
end

return K8sDriver
