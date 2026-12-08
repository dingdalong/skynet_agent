#!../server_template/bin/lua
package.cpath = "../server_template/luaclib/?.so;" .. package.cpath
package.path = "./?.lua;./src/lualib/?.lua;./src/lualib/?/init.lua;"
    .. "../server_template/src/lualib/?.lua;../server_template/src/lualib/?/init.lua;"
    .. "../server_template/src/lualib/base/?.lua;" .. package.path

local engine = require("docker.engine")
local json = require("cjson")
local Frame = require("network.frame")

json.encode_escape_forward_slash(false)

local req_file = assert(arg[1], "缺少请求文件")
local result_file = assert(arg[2], "缺少结果文件")

local OWNER_LABEL = "io.skynet.sandbox-manager"
local PROJECT_LABEL = "io.skynet.project"
local APP_LABEL = "io.skynet.app"
local TEMPLATE_LABEL = "io.skynet.sandbox-template"
local LEASE_LABEL = "io.skynet.sandbox-lease"
local CONTAINER_LABEL = "io.skynet.sandbox-container"
local DISPLAY_LABEL = "io.skynet.project-name"

local function escape(value)
    return (value:gsub("[^%w._~-]", function(byte) return string.format("%%%02X", byte:byte()) end))
end

local function read_request(path)
    local cleanup <close> = setmetatable({}, {
        __close = function() os.remove(path) end,
    })
    local file <close> = assert(io.open(path, "rb"))
    local raw = assert(file:read("a"))
    return json.decode(raw)
end

local function network_name(project)
    return project .. "-sandbox-exec"
end

local function ensure_network(project)
    local name = network_name(project)
    local existing = engine.request("GET", "/networks/" .. escape(name), nil, true)
    if existing then
        return name
    end
    local _, conflict = engine.request("POST", "/networks/create", {
        Name = name,
        Driver = "bridge",
        Options = {
            ["com.docker.network.bridge.enable_icc"] = "false",
        },
        Labels = {
            [PROJECT_LABEL] = project,
            [OWNER_LABEL] = project,
        },
    }, "conflict")
    if conflict == 409 then
        assert(engine.request("GET", "/networks/" .. escape(name), nil, true), "沙盒执行网络不可用: " .. name)
    end
    return name
end

local function remove_network(project)
    local name = network_name(project)
    engine.request("DELETE", "/networks/" .. escape(name), nil, true)
end

local function create_and_start(prefix, lease_hash, spec)
    for length = 8, #lease_hash, 4 do
        local name = prefix .. lease_hash:sub(1, length)
        local created, conflict = engine.create(name, spec)
        if created and created.Id then
            local ok, err = pcall(engine.start, created.Id)
            if ok then
                return created.Id
            end
            pcall(engine.remove, created.Id, true, true, true)
            error(err)
        end
        assert(conflict == 409, "沙盒容器创建失败")
    end
    error("沙盒容器名称已被占用: " .. prefix)
end

local function remove_matching(labels)
    local list = engine.list(labels) or {}
    for index = #list, 1, -1 do
        local item = list[index]
        if item and item.Id then
            pcall(engine.remove, item.Id, true, true, true)
        end
    end
end

local function build_ports_env(template)
    if not template.egress then
        return ""
    end
    local ports = {}
    for _, port in ipairs(template.egress_ports or {}) do
        ports[#ports + 1] = tostring(port)
    end
    return table.concat(ports, ",")
end

local function operate()
    local req = read_request(req_file)
    assert(type(req) == "table", "无效沙盒控制请求")
    local action = assert(req.action, "缺少沙盒控制操作")
    local project = assert(os.getenv("APP_PROJECT"))
    assert(project:match("^[a-z0-9][a-z0-9_-]*$"), "项目名称无效")

    if action == "cleanup_orphans" then
        remove_matching({ [OWNER_LABEL] = project })
        if req.remove_network then
            pcall(remove_network, project)
        end
        return { ok = true }
    end

    if action == "cleanup_app" then
        local app_id = assert(req.app_id, "缺少应用 ID")
        assert(Frame.valid_app(app_id), "应用 ID 无效")
        remove_matching({ [OWNER_LABEL] = project, [APP_LABEL] = app_id })
        return { ok = true }
    end

    if action == "destroy_group" then
        if type(req.containers) == "table" then
            local ids = {}
            for _, cid in pairs(req.containers) do
                if type(cid) == "string" and cid ~= "" then
                    ids[#ids + 1] = cid
                end
            end
            for index = #ids, 1, -1 do
                pcall(engine.remove, ids[index], true, true, true)
            end
        end
        if type(req.lease_hash) == "string" and req.lease_hash ~= "" then
            remove_matching({ [OWNER_LABEL] = project, [LEASE_LABEL] = req.lease_hash })
        end
        return { ok = true }
    end

    if action == "check_group" then
        local containers = req.containers
        if type(containers) ~= "table" or not next(containers) then
            return { alive = false }
        end
        for _, cid in pairs(containers) do
            local detail = type(cid) == "string" and engine.inspect(cid, true) or nil
            if not detail or not detail.State or detail.State.Running ~= true then
                return { alive = false }
            end
        end
        return { alive = true }
    end

    if action == "create_group" then
        local app_id = assert(req.app_id, "缺少应用 ID")
        assert(Frame.valid_app(app_id), "应用 ID 无效")
        local template_name = assert(req.template_name, "缺少模板名")
        local lease_hash = assert(req.lease_hash, "缺少租约哈希")
        local template = assert(type(req.template) == "table" and req.template, "缺少模板定义")
        local definitions = assert(type(template.containers) == "table" and #template.containers >= 1
            and template.containers, "沙盒模板缺少容器定义")

        -- 幂等清理同租约残留容器，确保同生共死整组状态一致。
        remove_matching({ [OWNER_LABEL] = project, [LEASE_LABEL] = lease_hash })

        local exec_network = template.egress and ensure_network(project) or "none"
        local ports_env = build_ports_env(template)
        local created_list = {}
        local created_map = {}

        local ok, err = pcall(function()
            local primary_cid = nil
            for index, def in ipairs(definitions) do
                local labels = {
                    [OWNER_LABEL] = project,
                    [PROJECT_LABEL] = project,
                    [APP_LABEL] = app_id,
                    [TEMPLATE_LABEL] = template_name,
                    [LEASE_LABEL] = lease_hash,
                    [CONTAINER_LABEL] = def.name,
                }
                if type(req.display_name) == "string" and req.display_name ~= "" then
                    labels[DISPLAY_LABEL] = req.display_name
                end
                local host_config = {
                    Init = true,
                    ReadonlyRootfs = true,
                    CapDrop = { "ALL" },
                    SecurityOpt = { "no-new-privileges:true" },
                    Memory = (def.memory_mib or 512) * 1024 * 1024,
                    PidsLimit = def.pids_limit or 256,
                    NetworkMode = index == 1 and exec_network or ("container:" .. primary_cid),
                    Tmpfs = {
                        ["/tmp"] = string.format("rw,nosuid,nodev,mode=1777,size=%dm", def.tmpfs_mib or 256),
                    },
                }
                if def.shm_mib then
                    host_config.ShmSize = def.shm_mib * 1024 * 1024
                end
                if def.mount_app_volume then
                    assert(type(req.volume_name) == "string" and req.volume_name ~= "", "缺少应用私有卷名称")
                    assert(type(req.subpath) == "string" and req.subpath ~= "", "缺少沙盒挂载子路径")
                    host_config.Mounts = {
                        {
                            Type = "volume",
                            Source = req.volume_name,
                            Target = def.mount_app_volume.mount_path,
                            VolumeOptions = {
                                NoCopy = true,
                                Subpath = req.subpath,
                            },
                        },
                    }
                end
                local spec = {
                    Image = def.image_id or def.image,
                    User = def.user or "65532:65532",
                    Env = {
                        "SKYNET_SANDBOX_TCP_PORTS=" .. ports_env,
                    },
                    Labels = labels,
                    HostConfig = host_config,
                }
                if def.workdir then
                    spec.WorkingDir = def.workdir
                end
                if type(def.command) == "table" and #def.command >= 1 then
                    spec.Entrypoint = { def.command[1] }
                    local cmd = {}
                    for arg_index = 2, #def.command do
                        cmd[#cmd + 1] = def.command[arg_index]
                    end
                    if #cmd > 0 then
                        spec.Cmd = cmd
                    end
                end
                local prefix = string.format("%s-sb-%s-%s-", project, app_id, def.name)
                local cid = create_and_start(prefix, lease_hash, spec)
                created_list[#created_list + 1] = cid
                created_map[def.name] = cid
                if index == 1 then
                    primary_cid = cid
                end
            end
        end)
        if not ok then
            for index = #created_list, 1, -1 do
                pcall(engine.remove, created_list[index], true, true, true)
            end
            error(err)
        end
        return { containers = created_map }
    end

    error("未知沙盒控制操作: " .. tostring(action))
end

local ok, value = pcall(operate)
local output <close> = assert(io.open(result_file, "wb"))
local payload = ok and { value = value } or { error = tostring(value):sub(1, 1024) }
assert(output:write(json.encode(payload)))
