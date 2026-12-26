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

local function make_png(width, height)
    return "\137PNG\r\n\26\n" .. string.pack(">I4", 13) .. "IHDR" .. string.pack(">I4I4", width, height)
        .. "\8\6\0\0\0"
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
        end, "客户端包仅允许普通文件或目录")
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

        for _, bad_origin in ipairs({ "wss://a.com:", "wss://[::1]8080" }) do
            local bad_origin_manifest = default_manifest(files)
            bad_origin_manifest.networkOrigins = { bad_origin }
            assert.error_matches(function()
                run_package({ files = files, manifest = bad_origin_manifest })
            end, "应用网络来源无效")
            assert.same({}, temp_leftovers(root))
        end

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

    it("提取合法 store 上架资料与素材路径，拒绝伪装图片、非正方形图标与未入清单素材", function()
        local files = default_files()
        files["store/icon.png"] = make_png(512, 512)
        files["store/screenshots/01.png"] = make_png(1280, 800)
        local manifest = default_manifest(files)
        manifest.store = {
            category = "utilities",
            introduction = "这是一个面向测试验证的回声工具，支持基础连通检查。",
            releaseNotes = "首个测试版本，补齐展示资料。",
            icon = "store/icon.png",
            screenshots = { "store/screenshots/01.png" },
        }
        local result = run_package({ files = files, manifest = manifest, extract_id = "2222333344445555" })
        assert.are.equal("utilities", result.client.category)
        assert.are.equal("store/icon.png", result.client.icon)
        assert.same({ "store/screenshots/01.png" }, result.client.screenshots)
        assert.are.equal(manifest.store.introduction, result.client.introduction)
        assert.are.equal(manifest.store.releaseNotes, result.client.release_notes)
        extract.cleanup("skynet-test", "echo", root, "2222333344445555")
        assert.same({}, temp_leftovers(root))

        -- 伪装成 PNG 的 SVG 图标必须被拒且无残留
        local fake_files = default_files()
        fake_files["store/icon.png"] = "<svg xmlns='http://www.w3.org/2000/svg'/>"
        local fake_manifest = default_manifest(fake_files)
        fake_manifest.store = { icon = "store/icon.png" }
        assert.error_matches(function()
            run_package({ files = fake_files, manifest = fake_manifest })
        end, "不支持的图片格式")
        assert.same({}, temp_leftovers(root))

        -- 展示图宽高比超限必须被拒且无残留
        local bad_ratio_files = default_files()
        bad_ratio_files["store/screenshots/wide.png"] = make_png(3000, 500)
        local bad_ratio_manifest = default_manifest(bad_ratio_files)
        bad_ratio_manifest.store = { screenshots = { "store/screenshots/wide.png" } }
        assert.error_matches(function()
            run_package({ files = bad_ratio_files, manifest = bad_ratio_manifest })
        end, "宽高比超出")
        assert.same({}, temp_leftovers(root))

        -- manifest.store 引用了不在 manifest.files 里的素材必须被拒
        local missing_files = default_files()
        local missing_manifest = default_manifest(missing_files)
        missing_manifest.store = { icon = "store/missing.png" }
        assert.error_matches(function()
            run_package({ files = missing_files, manifest = missing_manifest })
        end, "缺少清单声明的应用图标文件")
        assert.same({}, temp_leftovers(root))
    end)

    it("按镜像所属仓库独立写入 0600 临时 DOCKER_CONFIG 与独立 insecure 并在返回后清理", function()
        local captured_opts = {}
        local files = default_files()
        local manifest = default_manifest(files)
        local orig_digest = package.loaded["k8s.crane"].digest
        local orig_export = package.loaded["k8s.crane"].export_paths
        package.loaded["k8s.crane"].digest = function(img, opts)
            local auth_cfg
            if type(opts.env) == "table" and opts.env.DOCKER_CONFIG then
                local f <close> = assert(io.open(opts.env.DOCKER_CONFIG .. "/config.json", "rb"))
                auth_cfg = f:read("a")
            end
            captured_opts[#captured_opts + 1] = {
                img = img,
                insecure = opts.insecure,
                docker_config = opts.env and opts.env.DOCKER_CONFIG or nil,
                auth_cfg = auth_cfg,
            }
            return orig_digest(img, opts)
        end
        package.loaded["k8s.crane"].export_paths = function(img, out_dir, opts)
            captured_opts[#captured_opts + 1] = {
                export_img = img,
                insecure = opts.insecure,
                docker_config = opts.env and opts.env.DOCKER_CONFIG or nil,
            }
            return orig_export(img, out_dir, opts)
        end
        finally(function()
            package.loaded["k8s.crane"].digest = orig_digest
            package.loaded["k8s.crane"].export_paths = orig_export
        end)

        local result = run_package({
            files = files,
            manifest = manifest,
            package_opts = {
                insecure = false,
                registry_auth = {
                    server = "git.example.com",
                    username = "bot-pull-12345678",
                    password = "secret-pull-token",
                },
            },
        })
        assert.is_table(result.client)
        assert.is_false(captured_opts[1].insecure)
        assert.is_string(captured_opts[1].docker_config)
        assert.matches("git.example.com", captured_opts[1].auth_cfg, 1, true)
        assert.is_false(captured_opts[2].insecure)
        assert.are.equal(captured_opts[1].docker_config, captured_opts[2].docker_config)
        -- 临时凭据目录返回后必须自动清除
        assert.is_nil(lfs.attributes(captured_opts[1].docker_config))
        extract.cleanup("skynet-test", "echo", root, result.stage:match("%.stage%-(.+)$"))
        assert.same({}, temp_leftovers(root))
    end)
end)

describe("AI 审查不可变镜像抽码（review_source_extract）", function()
    local root, scope, review_extract, export_review_fn
    local real_crane = require("k8s.crane")
    local pinned_image = "registry.local:15000/calc@sha256:" .. string.rep("b", 64)

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        export_review_fn = nil
        scope = Scope.new({
            ["deploy.review_source_extract"] = false,
            ["k8s.crane"] = {
                truncate_path = real_crane.truncate_path,
                export_review_sources = function(img, out_dir, opts)
                    return assert(export_review_fn)(img, out_dir, opts)
                end,
            },
        })
        review_extract = require("deploy.review_source_extract")
    end)

    after_each(function()
        scope:restore()
        Store.remove_tree(root)
    end)

    it("按优先级打包带 L<n>: 行号的源码、跳过非 UTF-8 并在退出后清理临时目录", function()
        export_review_fn = function(_, out_dir)
            write_bytes(out_dir .. "/src/lualib/b.lua", "return 2\n")
            write_bytes(out_dir .. "/src/service/calc/init.lua", "local a = 1\r\nlocal b = 2\r\n")
            write_bytes(out_dir .. "/proto/calc/schema.proto", "syntax = \"proto3\";\nmessage CalcReq {}\n")
            write_bytes(out_dir .. "/client/manifest.json", '{"id":"calc"}\n')
            write_bytes(out_dir .. "/VERSION", "0.1.0\n")
            write_bytes(out_dir .. "/deploy.json", '{"schemaVersion":1}\n')
            write_bytes(out_dir .. "/src/lualib/bad_utf8.lua", "\255\254\0binary")
            return {
                files = 7,
                bytes = 128,
                paths = {},
                skipped_file_count = 0,
                skipped_files = {},
            }
        end

        local res = review_extract.inspect(pinned_image, { tmp_root = root })
        assert.are.equal(6, #res.files)
        assert.are.equal("deploy.json", res.files[1].path)
        assert.are.equal("VERSION", res.files[2].path)
        assert.are.equal("client/manifest.json", res.files[3].path)
        assert.are.equal("proto/calc/schema.proto", res.files[4].path)
        assert.are.equal("src/service/calc/init.lua", res.files[5].path)
        assert.are.equal(2, res.files[5].line_count)
        assert.are.equal("L1: local a = 1\nL2: local b = 2", res.files[5].content)
        assert.are.equal("src/lualib/b.lua", res.files[6].path)
        assert.are.equal(1, res.skipped_file_count)
        assert.same({ "src/lualib/bad_utf8.lua" }, res.skipped_files)

        -- 临时导出目录必须在 inspect 返回后自动清理干净
        local leftovers = {}
        for name in lfs.dir(root) do
            if name ~= "." and name ~= ".." then leftovers[#leftovers + 1] = name end
        end
        assert.same({}, leftovers)
    end)

    it("按实际 JSON 编码字节严控 200 KiB 预算（含大量转义字符），20 个超限文件准确计数并保留 10 条样例", function()
        -- 每个文件含大量引号/反斜杠/换行（JSON 转义后膨胀近 2 倍）
        local escaped_line = string.rep('\\"\n', 4000) -- 12 KiB 原文，JSON 编码后 > 24 KiB
        export_review_fn = function(_, out_dir)
            write_bytes(out_dir .. "/deploy.json", '{"schemaVersion":1}\n')
            for i = 1, 20 do
                write_bytes(string.format("%s/src/lualib/m_%02d.lua", out_dir, i), escaped_line)
            end
            return {
                files = 21,
                bytes = 20 * #escaped_line,
                paths = {},
                skipped_file_count = 0,
                skipped_files = {},
            }
        end

        local res = review_extract.inspect(pinned_image, { tmp_root = root })
        local encoded = json.encode({ value = res })
        assert.is_true(#encoded <= review_extract.MAX_JSON_BYTES,
            "实际 JSON 编码大小不得超过 200 KiB: " .. tostring(#encoded))
        assert.is_true(#encoded < 256 * 1024)
        assert.are.equal("deploy.json", res.files[1].path)
        assert.is_true(res.skipped_file_count > 10)
        assert.are.equal(10, #res.skipped_files)
    end)

    it("合并 crane 阶段预跳过计数与样例且总数 20 时保留 10 条样例", function()
        local pre_skipped = {}
        for i = 1, 10 do
            pre_skipped[i] = string.format("src/lualib/pre_%02d.lua", i)
        end
        export_review_fn = function(_, out_dir)
            write_bytes(out_dir .. "/deploy.json", '{"schemaVersion":1}\n')
            for i = 1, 5 do
                write_bytes(string.format("%s/src/lualib/post_%02d.lua", out_dir, i), string.rep("a", 5000))
            end
            return {
                files = 6,
                bytes = 25000,
                paths = {},
                skipped_file_count = 15,
                skipped_files = pre_skipped,
            }
        end

        local res = review_extract.inspect(pinned_image, { tmp_root = root, max_json_bytes = 2048 })
        assert.are.equal(20, res.skipped_file_count)
        assert.are.equal(10, #res.skipped_files)
        assert.are.equal("src/lualib/pre_01.lua", res.skipped_files[1])
    end)

    it("跳过超长中文路径时按 UTF-8 字符边界截断，确保样例路径合法", function()
        local cn_rel = "src/lualib/" .. string.rep("测试中文路径", 8) .. ".lua"
        assert.is_true(#cn_rel > 128)
        export_review_fn = function(_, out_dir)
            write_bytes(out_dir .. "/deploy.json", '{"schemaVersion":1}\n')
            write_bytes(out_dir .. "/" .. cn_rel, string.rep("a", 5000))
            return {
                files = 2,
                bytes = 5020,
                paths = {},
                skipped_file_count = 0,
                skipped_files = {},
            }
        end
        local res = review_extract.inspect(pinned_image, { tmp_root = root, max_json_bytes = 2048 })
        assert.are.equal(1, res.skipped_file_count)
        assert.are.equal(1, #res.skipped_files)
        assert.is_true(#res.skipped_files[1] <= 128)
        assert.is_truthy(utf8.len(res.skipped_files[1]))
    end)
end)
