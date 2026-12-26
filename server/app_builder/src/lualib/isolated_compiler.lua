local ClientManifest = require("platform.client_manifest")
local SourceValidator = require("source_validator")
local lfs = require("lfs")
local process_runner = require("helper.process_runner")
local stat = require("posix.sys.stat")
local unistd = require("posix.unistd")

local M = {}

M.DEFAULT_TIMEOUT_MS = 120000
M.DEFAULT_GIT_SANDBOX_BIN = "/usr/local/libexec/git-sandbox"

local function copy_tree(src, dst)
    SourceValidator.ensure_dir(dst)
    for item in lfs.dir(src) do
        if item ~= "." and item ~= ".." then
            local src_full = src .. "/" .. item
            local dst_full = dst .. "/" .. item
            local mode = lfs.symlinkattributes(src_full, "mode")
            if mode == "directory" then
                copy_tree(src_full, dst_full)
            elseif mode == "file" then
                assert(not lfs.symlinkattributes(dst_full), "隔离编译目录存在冲突目标路径: " .. dst_full)
                local inf <close> = assert(io.open(src_full, "rb"))
                local outf <close> = assert(io.open(dst_full, "wb"))
                assert(outf:write(assert(inf:read("a"))))
                assert(outf:flush())
            end
        end
    end
end

local function copy_file(src, dst)
    local parent = dst:match("^(.+)/[^/]+$")
    if parent then SourceValidator.ensure_dir(parent) end
    local inf <close> = assert(io.open(src, "rb"))
    local outf <close> = assert(io.open(dst, "wb"))
    assert(outf:write(assert(inf:read("a"))))
    assert(outf:flush())
end

---构造彻底剥离敏感环境变量的隔离编译执行环境（零凭据 env）。
---@param compile_dir string
---@return table<string, string|boolean>
function M.sandbox_env(compile_dir)
    local tmp_dir = compile_dir .. "/tmp"
    local home_dir = compile_dir .. "/home"
    SourceValidator.ensure_dir(tmp_dir)
    SourceValidator.ensure_dir(home_dir)
    return {
        PATH = "/usr/local/bin:/usr/bin:/bin",
        HOME = home_dir,
        TMPDIR = tmp_dir,
        NODE_ENV = "production",
        DOCKER_CONFIG = false,
        KUBECONFIG = false,
        KUBERNETES_SERVICE_HOST = false,
        KUBERNETES_SERVICE_PORT = false,
        KUBERNETES_SERVICE_PORT_HTTPS = false,
        HTTP_PROXY = false,
        HTTPS_PROXY = false,
        NO_PROXY = false,
        http_proxy = false,
        https_proxy = false,
        no_proxy = false,
        SSL_CERT_FILE = false,
        SSL_CERT_DIR = false,
        GIT_ASKPASS = false,
    }
end

---在扩展 git-sandbox（Landlock ABI 6：0 TCP + 最小只读/可写路径白名单 + 零凭据 env）中运行不可信子进程。
---@param sandbox_bin string
---@param ro_paths string[]
---@param rw_paths string[]
---@param cmd string[]
---@param opts table
---@return boolean ok
---@return string stdout
---@return string stderr
function M.run_sandboxed(sandbox_bin, ro_paths, rw_paths, cmd, opts)
    local args = {}
    for _, p in ipairs(ro_paths) do
        if type(p) == "string" and p ~= "" and lfs.attributes(p, "mode") ~= nil then
            args[#args + 1] = "--ro=" .. p
        end
    end
    for _, p in ipairs(rw_paths) do
        args[#args + 1] = "--rw=" .. p
    end
    args[#args + 1] = "--"
    for i = 1, #cmd do
        args[#args + 1] = cmd[i]
    end
    return process_runner.exec_binary(sandbox_bin, args, opts)
end

---在完全隔离的 compile_dir 内通过扩展 git-sandbox 执行服务端协议/Lua 校验与前端封闭编译，
---产出可直接交给 LayerBuilder.build_layer 的干净 bundle_dir。
---@param src_dir string
---@param compile_dir string
---@param meta { app_id: string, version: string, schema: string, deploy: table, has_client: boolean }
---@param opts table?
---@return { bundle_dir: string, name: string? }
function M.compile(src_dir, compile_dir, meta, opts)
    opts = opts or {}
    local sandbox_bin = opts.git_sandbox_bin or M.DEFAULT_GIT_SANDBOX_BIN
    local sdk_app_root = assert(opts.sdk_app_root, "缺少 sdk_app_root")
    local client_root = opts.client_toolchain_root or "/opt/skynet/client"
    local client_bin = opts.client_toolchain_bin or "/usr/local/bin/skynet-client-toolchain"
    local timeout_ms = opts.compile_timeout_ms or M.DEFAULT_TIMEOUT_MS

    SourceValidator.ensure_dir(compile_dir)
    stat.chmod(compile_dir, tonumber("700", 8))

    local env = M.sandbox_env(compile_dir)
    local bundle_dir = compile_dir .. "/bundle"
    SourceValidator.ensure_dir(bundle_dir .. "/proto")
    SourceValidator.ensure_dir(bundle_dir .. "/src")

    copy_file(src_dir .. "/server/deploy.json", bundle_dir .. "/deploy.json")
    copy_file(src_dir .. "/server/VERSION", bundle_dir .. "/VERSION")
    copy_tree(src_dir .. "/server/proto", bundle_dir .. "/proto")
    copy_tree(src_dir .. "/server/src", bundle_dir .. "/src")

    local ro_paths = {
        sdk_app_root,
        client_root,
        "/opt/skynet/common/proto",
        "/proc/self",
    }

    -- 1. 在 git-sandbox 中对协议与 Lua 模块执行校验（与 skynet-platform-sdk-app 同一棵只读底座树）
    if not opts.skip_sdk_checks then
        local sdk_stage = compile_dir .. "/sdk-stage"
        local cleanup_stage <close> = setmetatable({}, {
            __close = function() SourceValidator.remove_tree(sdk_stage) end,
        })
        local _ = cleanup_stage
        SourceValidator.ensure_dir(sdk_stage .. "/common/proto")
        SourceValidator.ensure_dir(sdk_stage .. "/server/app")
        assert(unistd.link(sdk_app_root .. "/common/enum", sdk_stage .. "/common/enum", true))
        assert(unistd.link(sdk_app_root .. "/common/proto/wire.json", sdk_stage .. "/common/proto/wire.json", true))
        copy_tree(bundle_dir .. "/proto", sdk_stage .. "/common/proto")
        assert(unistd.link(sdk_app_root .. "/server/skynet_base", sdk_stage .. "/server/skynet_base", true))
        assert(unistd.link(sdk_app_root .. "/server/platform_sdk", sdk_stage .. "/server/platform_sdk", true))
        assert(unistd.link(sdk_app_root .. "/server/app/etc", sdk_stage .. "/server/app/etc", true))
        copy_tree(bundle_dir .. "/src", sdk_stage .. "/server/app/src")

        local lua_bin = sdk_app_root .. "/server/skynet_base/bin/lua"
        local exec_opts = {
            cwd = sdk_stage .. "/server/app",
            env = env,
            timeout_ms = math.min(timeout_ms, 30000),
            skynet = opts.skynet,
            launcher = opts.launcher,
        }

        local ok_proto, out_proto, err_proto = M.run_sandboxed(
            sandbox_bin, ro_paths, { compile_dir },
            { lua_bin, "../platform_sdk/deploy/check_protocol.lua", meta.app_id, meta.schema },
            exec_opts
        )
        assert(ok_proto, "协议校验失败: " .. (err_proto ~= "" and err_proto or out_proto))

        local ok_mod, out_mod, err_mod = M.run_sandboxed(
            sandbox_bin, ro_paths, { compile_dir },
            { lua_bin, "../skynet_base/deploy/check_modules.lua" },
            exec_opts
        )
        assert(ok_mod, "Lua 模块校验失败: " .. (err_mod ~= "" and err_mod or out_mod))
    end

    -- 2. 若包含前端源码，在 git-sandbox 内经平台加固工具链封闭编译（重生成 protocol.json、禁 postcss/env/public）
    local client_name = nil
    if meta.has_client then
        local client_src = compile_dir .. "/client-src"
        copy_tree(src_dir .. "/client", client_src)
        local client_out = bundle_dir .. "/client"
        if not opts.skip_client_build then
            local ok_build, out_build, err_build = M.run_sandboxed(
                sandbox_bin, ro_paths, { compile_dir },
                {
                    client_bin, "build",
                    client_src, client_out,
                    "--proto", bundle_dir .. "/proto", meta.schema,
                },
                {
                    cwd = compile_dir,
                    env = env,
                    timeout_ms = timeout_ms,
                    skynet = opts.skynet,
                    launcher = opts.launcher,
                }
            )
            assert(ok_build, "前端封闭编译失败: " .. (err_build ~= "" and err_build or out_build))
            client_name = ClientManifest.validate_directory(client_out, meta.app_id).name
        else
            -- 供无需真实 Vite 构建的纯流程单测注入已打包目录
            if type(opts.fake_client_builder) == "function" then
                client_name = opts.fake_client_builder(client_src, client_out, meta)
            end
        end
    end

    return {
        bundle_dir = bundle_dir,
        name = client_name,
    }
end

return M
