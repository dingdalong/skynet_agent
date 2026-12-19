local json = require("cjson")
local lfs = require("lfs")
local unistd = require("posix.unistd")
local Scope = require("testkit.modules")
local crypto = require("helper.crypto")
local Store = require("app_center.client_package_store")

local function write_bytes(path, content)
    local parent = path:match("^(.+)/[^/]+$")
    if parent then Store.ensure_directory(parent) end
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
    assert(f:flush())
end

local function write_sparse(path, size)
    local parent = path:match("^(.+)/[^/]+$")
    if parent then Store.ensure_directory(parent) end
    local f <close> = assert(io.open(path, "wb"))
    if size > 0 then
        assert(f:seek("set", size - 1))
        assert(f:write("\0"))
    end
    assert(f:flush())
end

local function temp_leftovers(root)
    local found = {}
    local tmp = Store.temp_root(root)
    if lfs.attributes(tmp, "mode") ~= "directory" then return found end
    for name in lfs.dir(tmp) do
        if name:match("^%.stage%-") or name:match("^%.export%-") or name:match("^%.archive%-") then
            found[#found + 1] = name
        end
    end
    table.sort(found)
    return found
end

describe("客户端包提取与校验", function()
    local root, scope, extract, AppCatalog, export_fn
    local pinned_image = "registry.local:15000/echo@sha256:" .. string.rep("a", 64)

    local function default_files()
        return {
            ["ui/index.html"] = "<!doctype html><title>Echo</title>",
            ["runtime.js"] = "globalThis.SkynetApp = {};",
            ["sample.bin"] = "hello-sample",
        }
    end

    local function default_manifest(files)
        local digests = {}
        for rel, body in pairs(files) do
            digests[rel] = crypto.sha256_hex(body)
        end
        return {
            id = "echo",
            name = "Echo",
            version = "1.0.1",
            description = "客户端包校验测试",
            schemaVersion = 1,
            stateVersion = 1,
            minimumHostVersion = 1,
            permissions = { "storage", "network" },
            networkOrigins = { "wss://echo.example.test" },
            actions = {},
            files = digests,
        }
    end

    local function run_package(opts)
        opts = opts or {}
        local files = opts.files or default_files()
        local manifest = opts.manifest or default_manifest(files)
        local manifest_raw = opts.manifest_raw or json.encode(manifest)
        export_fn = function(_, out_dir)
            local deploy_path
            if opts.deploy_raw ~= false then
                deploy_path = out_dir .. "/deploy.json"
                write_bytes(deploy_path, opts.deploy_raw or '{"schemaVersion":1,"main":{"schema":"echo.proto"}}')
            end
            local client_dir = out_dir .. "/client"
            Store.ensure_directory(client_dir)
            if manifest_raw ~= false then
                write_bytes(client_dir .. "/manifest.json", manifest_raw)
            end
            for rel, body in pairs(files) do
                write_bytes(client_dir .. "/" .. rel, body)
            end
            if opts.mutate then opts.mutate(client_dir) end
            return { client_dir = client_dir, deploy_json = deploy_path }
        end
        return extract.package("skynet-test", opts.app_id or "echo", "registry.local:15000/echo:test",
            root, opts.extract_id or "0123456789abcdef", opts.package_opts)
    end

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        export_fn = nil
        scope = Scope.new({
            skynet = {},
            ["deploy.client_package_extract"] = false,
            ["app_center.app_catalog"] = false,
            ["k8s.crane"] = {
                digest = function() return pinned_image end,
                export_paths = function(img, out_dir)
                    return assert(export_fn)(img, out_dir)
                end,
            },
            ["etc.cfg"] = { app_center = { client_package_root = root } },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "abcdef0123456789" end,
            },
            rpc = { call = function() return 1, 1 end },
            error_code = { succ = 1 },
            ["app_center.deployment"] = {},
            log = { info = function() end, failure = function() end },
        })
        extract = require("deploy.client_package_extract")
        AppCatalog = require("app_center.app_catalog")
    end)

    after_each(function()
        scope:restore()
        Store.remove_tree(root)
    end)

    it("合法客户端包通过校验、落盘暂存目录并清理导出目录", function()
        local result = run_package()
        assert.are.equal(pinned_image, result.image_id)
        assert.are.equal("echo.proto", result.deploy.schema)
        assert.are.equal("Echo", result.client.name)
        assert.are.equal("1.0.1", result.client.version)
        assert.are.equal(result.client.digest:sub(1, 12), result.client.build)
        assert.are.equal("directory", lfs.attributes(result.stage, "mode"))
        assert.same({ ".stage-0123456789abcdef" }, temp_leftovers(root))

        extract.cleanup("skynet-test", "echo", root, "0123456789abcdef")
        assert.same({}, temp_leftovers(root))
    end)

    it("拒绝缺少 deploy.json 或非平台应用声明 sandboxes 且无残留", function()
        assert.error_matches(function()
            run_package({ deploy_raw = false })
        end, "缺少必填的 /opt/skynet/deploy.json")
        assert.same({}, temp_leftovers(root))

        local sandbox_deploy = [[{
            "schemaVersion": 1,
            "main": { "schema": "echo.proto" },
            "sandboxes": {
                "maxConcurrent": 1,
                "templates": {
                    "t": {
                        "containers": [{"name":"r","image":"img:1","user":"65532:65532"}],
                        "channels": {"c":{"container":"r","argv":["/bin/true"]}}
                    }
                }
            }
        }]]
        assert.error_matches(function()
            run_package({ deploy_raw = sandbox_deploy })
        end, "仅平台应用允许声明 sandboxes")
        assert.same({}, temp_leftovers(root))

        local allowed = run_package({
            deploy_raw = sandbox_deploy,
            package_opts = { allow_sandboxes = true },
        })
        assert.is_table(allowed.deploy.sandboxes)
        extract.cleanup("skynet-test", "echo", root, "0123456789abcdef")
        assert.same({}, temp_leftovers(root))
    end)

    it("拒绝篡改摘要、符号链接、单文件超限与清单外文件且无残留暂存目录", function()
        assert.error_matches(function()
            run_package({
                mutate = function(dir)
                    write_bytes(dir .. "/runtime.js", "tampered")
                end,
            })
        end, "应用文件摘要不匹配")
        assert.same({}, temp_leftovers(root))

        assert.error_matches(function()
            run_package({
                mutate = function(dir)
                    assert(unistd.link("runtime.js", dir .. "/link.js", true))
                end,
            })
        end, "镜像内客户端包仅允许普通文件或目录")
        assert.same({}, temp_leftovers(root))

        assert.error_matches(function()
            run_package({
                mutate = function(dir)
                    write_sparse(dir .. "/sample.bin", Store.max_file + 1)
                end,
            })
        end, "应用文件或应用包过大")
        assert.same({}, temp_leftovers(root))

        assert.error_matches(function()
            run_package({
                mutate = function(dir)
                    write_bytes(dir .. "/extra", "x")
                end,
            })
        end, "应用包包含清单外文件")
        assert.same({}, temp_leftovers(root))
    end)

    it("拒绝清单标识、宿主权限、缺失入口与清单超限且无残留", function()
        local files = default_files()
        local wrong_id = default_manifest(files)
        wrong_id.id = "other"
        assert.error_matches(function()
            run_package({ files = files, manifest = wrong_id })
        end, "应用清单标识或版本无效")
        assert.same({}, temp_leftovers(root))

        local host_perm = default_manifest(files)
        host_perm.permissions = { "storage", "host.apps" }
        assert.error_matches(function()
            run_package({ files = files, manifest = host_perm })
        end, "应用权限无效")
        assert.same({}, temp_leftovers(root))

        local no_entry_files = { ["ui/index.html"] = "<!doctype html>" }
        assert.error_matches(function()
            run_package({ files = no_entry_files, manifest = default_manifest(no_entry_files) })
        end, "应用包缺少入口文件")
        assert.same({}, temp_leftovers(root))

        local oversized_manifest = default_manifest(files)
        oversized_manifest.sessionDefaults = { padding = string.rep("x", 70 * 1024) }
        assert.error_matches(function()
            run_package({ files = files, manifest = oversized_manifest })
        end, "应用文件或应用包过大")
        assert.same({}, temp_leftovers(root))
    end)

    it("应用包名称与测试构建声明不一致时由 AppCatalog.apply_test_build 拒绝", function()
        local files = default_files()
        local wrong_name = default_manifest(files)
        wrong_name.name = "Other"
        local packaged = run_package({ files = files, manifest = wrong_name, extract_id = "1111222233334444" })
        assert.error_matches(function()
            AppCatalog.apply_test_build(
                { documents = { echo = { _id = "echo", created = true, name = "Echo" } } },
                "echo",
                { build_id = string.rep("1", 32), name = "Echo", image = pinned_image, image_id = pinned_image },
                packaged
            )
        end, "应用包名称与应用名称不一致")
    end)

    it("拒绝条目过多、非法 actions、大小写路径冲突与总包超限且无残留", function()
        local many_files = default_files()
        for i = 0, 519 do
            many_files["ui/many-" .. i] = "x"
        end
        assert.error_matches(function()
            run_package({ files = many_files, manifest = default_manifest(many_files) })
        end, "应用包条目过多")
        assert.same({}, temp_leftovers(root))

        local files = default_files()
        local actions_array_raw = json.encode(default_manifest(files)):gsub('"actions":{}', '"actions":[]')
        assert.error_matches(function()
            run_package({ files = files, manifest_raw = actions_array_raw })
        end, "应用动作声明必须是对象")
        assert.same({}, temp_leftovers(root))

        local bad_schema = default_manifest(files)
        bad_schema.actions = {
            run = {
                title = "运行",
                input = { type = "object" },
                output = { type = "null" },
            },
        }
        assert.error_matches(function()
            run_package({ files = files, manifest = bad_schema })
        end, "动作 schema 对象必须禁止额外字段")
        assert.same({}, temp_leftovers(root))

        local case_manifest = default_manifest(files)
        case_manifest.files["RUNTIME.js"] = case_manifest.files["runtime.js"]
        assert.error_matches(function()
            run_package({
                files = files,
                manifest = case_manifest,
                mutate = function(dir)
                    write_bytes(dir .. "/RUNTIME.js", files["runtime.js"])
                end,
            })
        end, "应用包路径仅大小写不同或文件与目录同名")
        assert.same({}, temp_leftovers(root))

        assert.error_matches(function()
            run_package({
                files = files,
                mutate = function(dir)
                    for i = 1, 5 do
                        write_sparse(dir .. "/big-" .. i, 15728640)
                    end
                end,
            })
        end, "应用文件或应用包过大")
        assert.same({}, temp_leftovers(root))
    end)
end)
