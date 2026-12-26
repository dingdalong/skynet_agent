local agent_archive = require("agent_archive")
local crypto = require("helper.crypto")
local error_code = require("error_code")
local json = require("cjson")
local lfs = require("lfs")
local mkdtemp = require("posix.stdlib").mkdtemp
local unistd = require("posix.unistd")
local Scope = require("testkit.modules")
local Wire = require("platform.builder_wire")
local LayerBuilder = require("layer_builder")
local ArchiveValidator = require("archive_validator")

local function write_file(path, content)
    local parent = path:match("^(.+)/[^/]+$")
    if parent then
        local cur = parent:sub(1, 1) == "/" and "/" or ""
        for part in parent:gmatch("[^/]+") do
            cur = (cur == "" or cur == "/") and (cur .. part) or (cur .. "/" .. part)
            if not lfs.symlinkattributes(cur, "mode") then
                assert(lfs.mkdir(cur))
            end
        end
    end
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
end

local function build_tar_from_entries(out_path, items)
    local tmp = assert(mkdtemp("/tmp/skynet-builder-spec-src-XXXXXX"))
    local guard <close> = setmetatable({}, {
        __close = function() ArchiveValidator.remove_tree(tmp) end,
    })
    -- 用 POSIX ustar 直接写任意测试条目（便于构造越界路径、非法文件等负面样本）。
    local BLOCK = 512
    local function pad(s, n) return #s >= n and s:sub(1, n) or (s .. string.rep("\0", n - #s)) end
    local function oct(v, n) return string.format("%0" .. tostring(n - 1) .. "o\0", v) end
    local f <close> = assert(io.open(out_path, "wb"))
    for _, item in ipairs(items) do
        local body = item.content or ""
        local tflag = item.typeflag or "0"
        local raw = table.concat({
            pad(item.path, 100), oct(tonumber("644", 8), 8), oct(0, 8), oct(0, 8),
            oct(#body, 12), oct(0, 12), "        ", tflag,
            pad(item.linkname or "", 100), "ustar\0", "00",
            pad("root", 32), pad("root", 32), oct(0, 8), oct(0, 8), pad("", 155), string.rep("\0", 12),
        })
        local sum = 0
        for i = 1, BLOCK do sum = sum + raw:byte(i) end
        local hdr = raw:sub(1, 148) .. string.format("%06o\0 ", sum) .. raw:sub(157)
        assert(f:write(hdr))
        if #body > 0 then
            assert(f:write(body))
            local rem = #body % BLOCK
            if rem ~= 0 then assert(f:write(string.rep("\0", BLOCK - rem))) end
        end
    end
    assert(f:write(string.rep("\0", BLOCK * 2)))
end

local function sample_entries(overrides)
    overrides = overrides or {}
    local html = "<!doctype html><html><body>ok</body></html>"
    local runtime = "globalThis.SkynetApp={initialState:()=>({}),reduce:(s)=>({state:s})};\n"
    local manifest = {
        schemaVersion = 1,
        minimumHostVersion = 1,
        stateVersion = 1,
        id = overrides.app_id or "notes",
        name = overrides.name or "便签",
        version = overrides.version or "0.1.0",
        description = overrides.description or "测试便签",
        store = overrides.store,
        permissions = overrides.permissions or { "storage", "gateway" },
        networkOrigins = json.empty_array,
        actions = {},
        files = {
            ["ui/index.html"] = overrides.html_hash or crypto.sha256_hex(html),
            ["runtime.js"] = crypto.sha256_hex(runtime),
        },
    }
    if overrides.client_files then
        for rel, body in pairs(overrides.client_files) do
            manifest.files[rel] = crypto.sha256_hex(body)
        end
    end
    local deploy = overrides.deploy or {
        schemaVersion = 1,
        main = {
            schema = "notes/schema.proto",
            memoryMiB = 256,
            egress = false,
        },
    }
    local proto = [[syntax = "proto3";
package skynet.agent.v1;
message NotesPingReq { string text = 1; }
message NotesPingRes { int32 ret = 1; string text = 2; }
]]
    local svc = [[local class = require("class")
local error_code = require("error_code")
local Service = class()
Service.commands = { handle_request = true, drain = true }
function Service:ctor() end
function Service:init() end
function Service:handle_request(_c, _id, name) return { ret = error_code.succ, text = name } end
function Service:drain() return true end
return Service
]]
    local entries = {
        { path = "./",                         typeflag = "5" },
        { path = "./proto/",                   typeflag = "5" },
        { path = "./src/",                     typeflag = "5" },
        { path = "./client/",                  typeflag = "5" },
        { path = "VERSION",                    content = (overrides.version or "0.1.0") .. "\n" },
        { path = "deploy.json",                content = json.encode(deploy) },
        { path = "proto/notes/schema.proto",   content = proto },
        { path = "src/service/notes/init.lua", content = svc },
        { path = "client/manifest.json",       content = json.encode(manifest) },
        { path = "client/ui/index.html",       content = html },
        { path = "client/runtime.js",          content = runtime },
    }
    if overrides.client_files then
        for rel, body in pairs(overrides.client_files) do
            entries[#entries + 1] = { path = "client/" .. rel, content = body }
        end
    end
    if overrides.extra then
        for _, item in ipairs(overrides.extra) do
            entries[#entries + 1] = item
        end
    end
    return entries
end

describe("App Builder 独立构建器", function()
    it("正确编解码构建握手与结果帧", function()
        local hs_bytes = Wire.encode_handshake({
            build_ticket = string.rep("a", 64),
            app_id = "notes",
            archive_bytes = 123,
        })
        local pos = 1
        local decoded = Wire.read_handshake(function(n)
            local chunk = hs_bytes:sub(pos, pos + n - 1)
            pos = pos + n
            return chunk
        end)
        assert.are.equal("notes", decoded.app_id)
        assert.are.equal(123, decoded.archive_bytes)
    end)

    it("LayerBuilder 生成可被 libarchive 完整回读的叠层 tar（含超长路径）", function()
        local tmp = assert(mkdtemp("/tmp/skynet-layer-test-XXXXXX"))
        local guard <close> = setmetatable({}, {
            __close = function() ArchiveValidator.remove_tree(tmp) end,
        })
        local bundle = tmp .. "/bundle"
        local long_sub = "assets/" .. string.rep("segment_", 14) .. "file.txt"
        write_file(bundle .. "/deploy.json", '{"schemaVersion":1,"main":{"schema":"notes/schema.proto"}}')
        write_file(bundle .. "/VERSION", "0.1.0\n")
        write_file(bundle .. "/proto/notes/schema.proto", 'syntax = "proto3";\n')
        write_file(bundle .. "/src/service/notes/init.lua", "return {}\n")
        write_file(bundle .. "/client/" .. long_sub, "hello-long-path")

        local tar_path = tmp .. "/layer.tar"
        local stats = LayerBuilder.build_layer(bundle, tar_path)
        assert.are.equal(5, stats.files)

        local found = {}
        local reader <close> = agent_archive.open_file(tar_path)
        while true do
            local p, kind, size = reader:next()
            if not p then break end
            if kind == "file" then
                found[p] = reader:read(size)
            else
                reader:skip()
            end
        end
        assert.are.equal("0.1.0\n", found["opt/skynet/server/app/VERSION"])
        assert.are.equal("hello-long-path", found["opt/skynet/client/" .. long_sub])
    end)

    it("拒绝路径越界、符号链接、sandboxes 声明与被篡改的 .skapp 文件摘要", function()
        local tmp = assert(mkdtemp("/tmp/skynet-val-test-XXXXXX"))
        local guard <close> = setmetatable({}, {
            __close = function() ArchiveValidator.remove_tree(tmp) end,
        })

        local cases = {
            {
                name = "路径越界",
                entries = sample_entries({ extra = { { path = "../escape.txt", content = "bad" } } }),
            },
            {
                name = "符号链接",
                entries = sample_entries({
                    extra = { { path = "src/link.lua", typeflag = "2", linkname = "/etc/passwd" } },
                }),
            },
            {
                name = "非法声明 sandboxes",
                entries = sample_entries({
                    deploy = {
                        schemaVersion = 1,
                        main = { schema = "notes/schema.proto" },
                        sandboxes = { maxConcurrent = 1, templates = {} },
                    },
                }),
            },
            {
                name = "被篡改的客户端文件摘要",
                entries = sample_entries({ html_hash = string.rep("0", 64) }),
            },
            {
                name = "禁止的 host.apps 权限",
                entries = sample_entries({ permissions = { "host.apps" } }),
            },
            {
                name = "proto 目录夹带非 .proto 文件（wire.json 覆盖尝试）",
                entries = sample_entries({
                    extra = { { path = "proto/wire.json", content = '{"max_frame_bytes":1}' } },
                }),
            },
            {
                name = "src 顶层入口劫持（app_main.lua）",
                entries = sample_entries({
                    extra = { { path = "src/app_main.lua", content = "return {}" } },
                }),
            },
        }

        for idx, case in ipairs(cases) do
            local tar_path = tmp .. "/bad-" .. idx .. ".tar"
            build_tar_from_entries(tar_path, case.entries)
            local ok = pcall(ArchiveValidator.validate_archive, tar_path, tmp .. "/out-" .. idx,
                "notes", "/opt/skynet-sdk-app", { skip_sdk_checks = true })
            assert.is_false(ok, "未拒绝非法归档: " .. case.name)
        end
    end)

    it("测试槽放行合法商店素材，并拦截伪装图标或尺寸不合规范的展示图", function()
        local tmp = assert(mkdtemp("/tmp/skynet-store-val-XXXXXX"))
        local guard <close> = setmetatable({}, {
            __close = function() ArchiveValidator.remove_tree(tmp) end,
        })
        local function make_png(w, h)
            return "\137PNG\r\n\26\n"
                .. string.pack(">I4", 13)
                .. "IHDR"
                .. string.pack(">I4I4", w, h)
                .. string.rep("\0", 5)
        end

        -- 合法带完整 store 素材归档通过
        local good_tar = tmp .. "/good-store.tar"
        build_tar_from_entries(good_tar, sample_entries({
            description = "轻量云端便签，支持多端同步。",
            store = {
                category = "productivity",
                introduction = "随时记录灵感与待办事项，支持标签管理与多端实时同步。",
                releaseNotes = "首次发布：支持创建、编辑和检索便签。",
                icon = "store/icon.png",
                screenshots = { "store/screenshots/01.png" },
            },
            client_files = {
                ["store/icon.png"] = make_png(512, 512),
                ["store/screenshots/01.png"] = make_png(1280, 800),
            },
        }))
        local validated = ArchiveValidator.validate_archive(good_tar, tmp .. "/out-good",
            "notes", "/opt/skynet-sdk-app", { skip_sdk_checks = true })
        assert.are.equal("便签", validated.name)

        -- 伪装 SVG 图标被拦截
        local bad_icon_tar = tmp .. "/bad-icon.tar"
        build_tar_from_entries(bad_icon_tar, sample_entries({
            store = { icon = "store/icon.png" },
            client_files = { ["store/icon.png"] = "<svg></svg>" },
        }))
        local ok_bad_icon = pcall(ArchiveValidator.validate_archive, bad_icon_tar, tmp .. "/out-bad-icon",
            "notes", "/opt/skynet-sdk-app", { skip_sdk_checks = true })
        assert.is_false(ok_bad_icon)

        -- 非正方形图标被拦截
        local rect_icon_tar = tmp .. "/rect-icon.tar"
        build_tar_from_entries(rect_icon_tar, sample_entries({
            store = { icon = "store/icon.png" },
            client_files = { ["store/icon.png"] = make_png(512, 256) },
        }))
        local ok_rect = pcall(ArchiveValidator.validate_archive, rect_icon_tar, tmp .. "/out-rect",
            "notes", "/opt/skynet-sdk-app", { skip_sdk_checks = true })
        assert.is_false(ok_rect)
    end)

    it("先回查 App Center 校验票据，拒绝无效/重放票据；有效票据用同一底座树校验、crane append 并直报摘要", function()
        local scope = Scope.new({
            skynet = { now = function() return 100 end, fork = function(fn) fn() end, timeout = function() end },
            ["skynet.socket"] = {},
            ["skynet.cluster"] = {},
            ["platform.nodes"] = {},
            ["k8s.crane"] = {},
            ["etc.cfg"] = { app_builder = {} },
            log = { info = function() end, failure = function() end },
            rpc = {},
            app_builder = false,
        })
        finally(function() scope:restore() end)
        local AppBuilder = require("app_builder")
        local tmp = assert(mkdtemp("/tmp/skynet-proc-test-XXXXXX"))
        local guard <close> = setmetatable({}, {
            __close = function() ArchiveValidator.remove_tree(tmp) end,
        })
        local tar_path = tmp .. "/good.tar"
        build_tar_from_entries(tar_path, sample_entries())
        local attr = assert(lfs.attributes(tar_path))

        local valid_ticket = string.rep("b", 64)
        local quota_ticket = string.rep("c", 64)
        local redeemed = false
        local reported_artifact = nil
        local crane_called = false
        local precheck_calls = 0

        local builder = AppBuilder:new({
            key = string.rep("k", 64),
            crane_append = function(base, layer, new_tag)
                crane_called = true
                assert.are.equal("registry.local/skynet-platform-sdk-app:local", base)
                assert.is_truthy(lfs.attributes(layer, "size") > 0)
                assert.are.equal("registry.local/skynet-agent-notes:build-b1", new_tag)
                return "registry.local/skynet-agent-notes@sha256:" .. string.rep("9", 64),
                    "sha256:" .. string.rep("9", 64)
            end,
            center_call = function(_, cmd, ticket, arg2, arg3)
                if cmd == "verify_build_ticket" then
                    if ticket == quota_ticket and arg2 == "notes" then
                        return error_code.succ, { ok = true, build_id = "b2", app_id = "notes", user_id = "u1" }
                    end
                    if ticket ~= valid_ticket or redeemed or arg2 ~= "notes" then
                        return error_code.succ, { ok = false, error = "构建票据无效或已使用" }
                    end
                    return error_code.succ, { ok = true, build_id = "b1", app_id = "notes", user_id = "u1" }
                end
                if cmd == "precheck_build" then
                    precheck_calls = precheck_calls + 1
                    assert.are.equal("notes", arg2)
                    assert.are.equal("notes/schema.proto", arg3.schema)
                    if ticket == quota_ticket then
                        assert.are.equal(1024, arg3.memory_mib)
                        assert.is_true(arg3.egress)
                        return error_code.succ, {
                            ok = true,
                            status = "pending_test_quota",
                            request_id = "quota-pre-1",
                            message = "超出测试槽资源基线",
                            requested = { max_memory_mib = 1024, allow_egress = true, allow_volume = false },
                        }
                    end
                    return error_code.succ, { ok = true, status = "allowed" }
                end
                if cmd == "complete_build" then
                    if ticket ~= valid_ticket or redeemed then
                        return error_code.succ, { ok = false, error = "构建票据已核销" }
                    end
                    redeemed = true
                    reported_artifact = arg2
                    return error_code.succ, {
                        ok = true,
                        app_id = arg2.app_id,
                        image = arg2.image,
                        image_id = arg2.image_id,
                        test_url = "http://skynet-test-1234567890ab-18788.localhost:18788/#test-ticket=t1",
                    }
                end
                error("unexpected command: " .. tostring(cmd))
            end,
        })

        local test_cfg = {
            project = "skynet-agent",
            base_image = "registry.local/skynet-platform-sdk-app:local",
            target_registry = "registry.local",
            sdk_app_root = "/opt/skynet-sdk-app",
            crane_insecure = true,
            max_archive_bytes = 64 * 1024 * 1024,
            build_timeout_ticks = 6000,
        }
        local function copy_archive(dest)
            local inf <close> = assert(io.open(tar_path, "rb"))
            local content = assert(inf:read("a"))
            local outf <close> = assert(io.open(dest, "wb"))
            assert(outf:write(content))
        end

        -- 1. 无效票据在接收归档前即被拒绝，绝不调用 crane。
        local received_on_bad = false
        local ok_bad = pcall(builder.process_build, builder, {
            build_ticket = string.rep("f", 64),
            app_id = "notes",
            archive_bytes = attr.size,
        }, function() received_on_bad = true end, { config = test_cfg })
        assert.is_false(ok_bad)
        assert.is_false(received_on_bad)
        assert.is_false(crane_called)

        -- 2. 有效票据在真实底座树校验、叠层推镜并直报 App Center。
        local res = builder:process_build({
            build_ticket = valid_ticket,
            app_id = "notes",
            archive_bytes = attr.size,
        }, copy_archive, {
            config = test_cfg,
            skip_sdk_checks = lfs.attributes("/opt/skynet-sdk-app/server/skynet_base/bin/lua", "mode") ~= "file",
        })
        assert.is_true(crane_called)
        assert.is_true(redeemed)
        assert.are.equal("notes", reported_artifact.app_id)
        assert.are.equal("registry.local/skynet-agent-notes@sha256:" .. string.rep("9", 64), reported_artifact.image_id)
        assert.are.equal("http://skynet-test-1234567890ab-18788.localhost:18788/#test-ticket=t1", res.test_url)

        -- 3. 重放同一票据必须被拒。
        local ok_replay = pcall(builder.process_build, builder, {
            build_ticket = valid_ticket,
            app_id = "notes",
            archive_bytes = attr.size,
        }, copy_archive, { config = test_cfg })
        assert.is_false(ok_replay)
        assert.are.equal(1, precheck_calls)

        -- 4. 推镜前 precheck_build 拦截超基线资源时直接返回 pending_test_quota，绝不调用 crane_append 白推镜像。
        local quota_tar = tmp .. "/quota.tar"
        build_tar_from_entries(quota_tar, sample_entries({
            deploy = {
                schemaVersion = 1,
                main = {
                    schema = "notes/schema.proto",
                    memoryMiB = 1024,
                    egress = true,
                },
            },
        }))
        local quota_attr = assert(lfs.attributes(quota_tar))
        crane_called = false
        local quota_res = builder:process_build({
            build_ticket = quota_ticket,
            app_id = "notes",
            archive_bytes = quota_attr.size,
        }, function(dest)
            local inf <close> = assert(io.open(quota_tar, "rb"))
            local content = assert(inf:read("a"))
            local outf <close> = assert(io.open(dest, "wb"))
            assert(outf:write(content))
        end, {
            config = test_cfg,
            skip_sdk_checks = lfs.attributes("/opt/skynet-sdk-app/server/skynet_base/bin/lua", "mode") ~= "file",
        })
        assert.is_true(quota_res.ok)
        assert.are.equal("pending_test_quota", quota_res.status)
        assert.are.equal("quota-pre-1", quota_res.request_id)
        assert.is_false(crane_called)
        assert.are.equal(2, precheck_calls)
    end)

    it("启动期校验 listen_host，拒绝非法客户端包 schema/UTF-8，热修 crane.append 生效且 close 有界等待 20s", function()
        -- 1. schema.validate 拒绝非法 listen_host
        local loader = require("platform.config")
        local schema = require("etc.cfg.schema")
        local cfg_scope = Scope.new({
            skynet = {
                getenv = function(key)
                    if key == "thread" then return "8" end
                    if key == "common_root" then return "../../common/" end
                end,
            },
            ["etc.cfg"] = false,
            ["etc.cfg.common"] = false,
        })
        local common = require("etc.cfg.common")
        cfg_scope:restore()
        assert.error_matches(function()
            loader.build(common, { app_builder = { listen_host = "192.168.1.9" } }, schema)
        end, "监听地址无效")

        -- 2. archive_validator 前置拦截非法 networkOrigins、非对象 actions / sessionDefaults 与非法 UTF-8 default
        local tmp = assert(mkdtemp("/tmp/skynet-val-extra-XXXXXX"))
        local guard <close> = setmetatable({}, {
            __close = function() ArchiveValidator.remove_tree(tmp) end,
        })
        local html = "<!doctype html><html><body>ok</body></html>"
        local runtime = "globalThis.SkynetApp={initialState:()=>({}),reduce:(s)=>({state:s})};\n"
        local function make_manifest_tar(name, patch_manifest, patch_deploy)
            local entries = sample_entries({ deploy = patch_deploy })
            for _, item in ipairs(entries) do
                if item.path == "client/manifest.json" and patch_manifest then
                    local m = json.decode(item.content)
                    patch_manifest(m)
                    item.content = json.encode(m)
                end
            end
            local p = tmp .. "/" .. name .. ".tar"
            build_tar_from_entries(p, entries)
            return p
        end
        local bad_origin = make_manifest_tar("bad-origin", function(m)
            m.networkOrigins = { "ws://evil.example:8080" }
        end)
        assert.is_false(pcall(ArchiveValidator.validate_archive, bad_origin, tmp .. "/o1", "notes",
            "/opt/skynet-sdk-app", { skip_sdk_checks = true }))

        local bad_actions = make_manifest_tar("bad-actions", function(m)
            m.actions = json.empty_array
        end)
        assert.is_false(pcall(ArchiveValidator.validate_archive, bad_actions, tmp .. "/o2", "notes",
            "/opt/skynet-sdk-app", { skip_sdk_checks = true }))

        local bad_session_defaults = make_manifest_tar("bad-sd", function(m)
            m.sessionDefaults = json.empty_array
        end)
        assert.is_false(pcall(ArchiveValidator.validate_archive, bad_session_defaults, tmp .. "/o3", "notes",
            "/opt/skynet-sdk-app", { skip_sdk_checks = true }))

        local bad_utf8_default = make_manifest_tar("bad-utf8", nil, {
            schemaVersion = 1,
            main = { schema = "notes/schema.proto" },
            settings = { NOTE = { title = "备注", default = "bad-\255" } },
        })
        assert.is_false(pcall(ArchiveValidator.validate_archive, bad_utf8_default, tmp .. "/o4", "notes",
            "/opt/skynet-sdk-app", { skip_sdk_checks = true }))
        assert.is_string(html)
        assert.is_string(runtime)

        -- 3. close() 等待在途构建完成，并在 20s 超时后记录告警安全退出（同时验证不缓存 crane.append）
        local timers, wait_co, failure_logs, crane_v = {}, nil, {}, 1
        local mock_crane = {
            append = function()
                return "registry.local/skynet-agent-notes@sha256:" .. string.rep(tostring(crane_v), 64)
            end,
        }
        local close_scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                fork = function(fn) fn() end,
                timeout = function(ticks, fn) timers[#timers + 1] = { ticks = ticks, fn = fn } end,
                wait = function(co)
                    wait_co = co
                    coroutine.yield("wait_close")
                end,
                wakeup = function(co)
                    if wait_co == co then
                        wait_co = nil
                        coroutine.resume(co)
                    end
                end,
            },
            ["skynet.socket"] = { close = function() end, shutdown = function() end },
            ["skynet.cluster"] = {},
            ["platform.nodes"] = {},
            ["k8s.crane"] = mock_crane,
            ["etc.cfg"] = { app_builder = {} },
            log = {
                info = function() end,
                failure = function(tag, action, detail)
                    failure_logs[#failure_logs + 1] = { tag = tag, action = action, detail = detail }
                end,
            },
            rpc = {},
            app_builder = false,
        })
        finally(function() close_scope:restore() end)

        local AppBuilder = require("app_builder")
        local b = AppBuilder:new({ key = string.rep("k", 64) })
        assert.is_nil(b.crane_append) -- 未在 ctor 缓存 crane.append

        -- 3a. 在途构建在 close 等待期间完成 -> 立即唤醒返回
        b.active_builds = 1
        local close_res
        local closer1 = coroutine.create(function() close_res = b:close() end)
        local ok1, y1 = coroutine.resume(closer1)
        assert.is_true(ok1)
        assert.are.equal("wait_close", y1)
        assert.are.equal(2000, timers[#timers].ticks)
        b.active_builds = 0
        local w = b.close_waiter
        b.close_waiter = nil
        package.loaded.skynet.wakeup(w)
        assert.are.equal("dead", coroutine.status(closer1))
        assert.is_true(close_res)
        assert.are.equal(0, #failure_logs)

        -- 3b. 在途构建超时 20s -> 触发定时兜底告警并安全返回
        timers, failure_logs = {}, {}
        b.active_builds = 1
        local closer2 = coroutine.create(function() close_res = b:close() end)
        local ok2, y2 = coroutine.resume(closer2)
        assert.is_true(ok2)
        assert.are.equal("wait_close", y2)
        timers[#timers].fn()
        assert.are.equal("dead", coroutine.status(closer2))
        assert.is_true(close_res)
        assert.are.equal(1, #failure_logs)
        assert.matches("20s", failure_logs[1].detail)
    end)
end)
