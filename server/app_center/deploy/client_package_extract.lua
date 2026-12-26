local ClientManifest = require("platform.client_manifest")
local crane = require("k8s.crane")
local deploy_manifest = require("deploy.deploy_manifest")
local store = require("app_center.client_package_store")
local mkdtemp = require("posix.stdlib").mkdtemp
local lfs = require("lfs")
local M = {}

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

local function crane_options(opts)
    opts = opts or {}
    local insecure = opts.insecure
    if insecure == nil then
        local env_val = os.getenv("CRANE_INSECURE")
        insecure = env_val == "1" or env_val == "true" or env_val == "yes"
    end
    local platform = opts.platform or os.getenv("CRANE_PLATFORM")
    if platform == "" then platform = nil end
    return {
        bin = opts.crane_bin,
        insecure = insecure,
        platform = platform,
        timeout_ms = opts.timeout_ms,
        max_files = 512 + 2,
        max_bytes = store.max_package + deploy_manifest.MAX_BYTES + 1024 * 1024,
    }
end

function M.package(_, id, image, root, extract_id, opts)
    local c_opts = crane_options(opts)
    local pinned_image = crane.digest(image, c_opts)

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

    local keep_stage = false
    local work <close> = setmetatable({}, {
        __close = function()
            store.remove_tree(export_dir)
            if not keep_stage then store.remove_tree(stage) end
        end,
    })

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
        for _, tpl in pairs(deploy.sandboxes.templates) do
            for _, c in ipairs(tpl.containers or {}) do
                c.image_id = crane.digest(c.image, c_opts)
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
