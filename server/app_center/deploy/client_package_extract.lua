local ClientManifest = require("platform.client_manifest")
local crane = require("k8s.crane")
local deploy_manifest = require("deploy.deploy_manifest")
local store = require("app_center.client_package_store")
local mkdtemp = require("posix.stdlib").mkdtemp
local stat = require("posix.sys.stat")
local lfs = require("lfs")
local json = require("cjson")
local M = {}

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

local function write_docker_config(dir, registry_auth)
    assert(type(registry_auth.server) == "string" and registry_auth.server ~= "", "缺少仓库地址")
    assert(type(registry_auth.username) == "string" and registry_auth.username ~= "", "缺少仓库账号")
    assert(type(registry_auth.password) == "string" and registry_auth.password ~= "", "缺少仓库令牌")
    assert(lfs.mkdir(dir))
    pcall(stat.chmod, dir, tonumber("700", 8))
    local cfg_path = dir .. "/config.json"
    local f <close> = assert(io.open(cfg_path, "wb"))
    assert(f:write(json.encode({
        auths = {
            [registry_auth.server] = {
                auth = base64_encode(registry_auth.username .. ":" .. registry_auth.password),
            },
        },
    }), "\n"))
    assert(f:flush())
    pcall(stat.chmod, cfg_path, tonumber("600", 8))
    return dir
end

local function valid_extract_id(extract_id)
    return type(extract_id) == "string" and extract_id ~= "" and #extract_id <= 64 and
        extract_id:match("^[0-9a-f]+$") ~= nil
end

function M.cleanup(_, _, root, extract_id)
    if type(root) == "string" and root ~= "" and extract_id ~= nil then
        assert(valid_extract_id(extract_id), "提取标识无效")
        local tmp = store.temp_root(root)
        store.remove_tree(tmp .. "/.stage-" .. extract_id)
        store.remove_tree(tmp .. "/.export-" .. extract_id)
    end
end

local function crane_options(opts, auth_dir)
    opts = opts or {}
    local insecure = opts.insecure
    if insecure == nil then
        local env_val = os.getenv("CRANE_INSECURE")
        insecure = env_val == "1" or env_val == "true" or env_val == "yes"
    end
    local platform = opts.platform or os.getenv("CRANE_PLATFORM")
    if platform == "" then platform = nil end
    local env = nil
    if auth_dir then
        env = { DOCKER_CONFIG = auth_dir }
    end
    return {
        bin = opts.crane_bin,
        insecure = insecure,
        platform = platform,
        env = env,
        timeout_ms = opts.timeout_ms,
        max_files = 512 + 2,
        max_bytes = store.max_package + deploy_manifest.MAX_BYTES + 1024 * 1024,
    }
end

function M.package(_, id, image, root, extract_id, opts)
    opts = opts or {}
    local tmp = store.temp_root(root)
    store.ensure_directory(tmp)
    local export_dir, stage
    if extract_id ~= nil then
        assert(valid_extract_id(extract_id), "提取标识无效")
        export_dir = tmp .. "/.export-" .. extract_id
        stage = tmp .. "/.stage-" .. extract_id
        store.remove_tree(export_dir)
        store.remove_tree(stage)
        assert(lfs.mkdir(export_dir))
    else
        export_dir = assert(mkdtemp(tmp .. "/.export-XXXXXX"))
        stage = export_dir:gsub("/%.export%-", "/.stage-", 1)
    end

    local auth_dir
    local keep_stage = false
    local work <close> = setmetatable({}, {
        __close = function()
            if auth_dir then store.remove_tree(auth_dir) end
            store.remove_tree(export_dir)
            if not keep_stage then store.remove_tree(stage) end
        end,
    })

    if type(opts.registry_auth) == "table" then
        auth_dir = export_dir .. ".docker-auth"
        store.remove_tree(auth_dir)
        write_docker_config(auth_dir, opts.registry_auth)
    end
    local c_opts = crane_options(opts, auth_dir)
    local pinned_image = crane.digest(image, c_opts)

    local exported = crane.export_paths(pinned_image, export_dir, c_opts)
    assert(exported.deploy_json, "应用镜像缺少必填的 /opt/skynet/deploy.json")
    local attr = assert(lfs.symlinkattributes(exported.deploy_json))
    assert(attr.mode == "file" and attr.size > 0 and attr.size <= deploy_manifest.MAX_BYTES,
        "部署清单大小无效")
    local f <close> = assert(io.open(exported.deploy_json, "rb"))
    local deploy = deploy_manifest.parse(assert(f:read("a")), {
        allow_sandboxes = type(opts) == "table" and opts.allow_sandboxes == true,
    })

    if type(deploy.sandboxes) == "table" and type(deploy.sandboxes.templates) == "table" then
        -- 沙盒镜像始终来自平台基础镜像仓库，沿用平台默认凭据与 CRANE_INSECURE。
        local platform_opts = crane_options({
            crane_bin = opts.crane_bin,
            platform = opts.platform,
            timeout_ms = opts.timeout_ms,
        })
        for _, tpl in pairs(deploy.sandboxes.templates) do
            for _, c in ipairs(tpl.containers or {}) do
                c.image_id = crane.digest(c.image, platform_opts)
            end
        end
    end

    if not exported.client_dir then
        return { image_id = pinned_image, deploy = deploy }
    end

    local client = ClientManifest.validate_directory(exported.client_dir, id)
    assert(os.rename(exported.client_dir, stage), "移动客户端包暂存目录失败")
    keep_stage = true
    return { image_id = pinned_image, client = client, deploy = deploy, stage = stage }
end

return M
