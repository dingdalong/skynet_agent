local cjson = require("cjson")
local lfs = require("lfs")
local Scope = require("testkit.modules")
local Prompts = require("agent.prompts")
local error_code = require("error_code")
local archive = require("agent_archive")
local filesystem = require("agent_filesystem")

local function rm_rf(path)
    if type(path) ~= "string" or path == "" then return end
    local info = lfs.symlinkattributes(path)
    if not info then return end
    if info.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                rm_rf(path .. "/" .. name)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

local function make_temp_dir(prefix)
    local path = "/tmp/" .. prefix .. "-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
    assert(lfs.mkdir(path))
    return assert(filesystem.realpath(path))
end

local function write_file(path, data)
    local fh = assert(io.open(path, "wb"))
    fh:write(data)
    fh:close()
end

local function extract_tar_gz(tmp_root, gz_bytes)
    local out = tmp_root .. "/exported.tar.gz"
    write_file(out, gz_bytes)
    local entries = {}
    local reader <close> = assert(archive.open_file(out))
    while true do
        local name, kind, size = reader:next()
        if not name then break end
        if kind == "file" then
            local parts = {}
            local remaining = size
            while remaining > 0 do
                local piece = reader:read(math.min(remaining, 65536))
                parts[#parts + 1] = piece
                remaining = remaining - #piece
            end
            entries[name] = { kind = kind, size = size, data = table.concat(parts) }
        else
            entries[name] = { kind = kind, size = size }
            reader:skip()
        end
    end
    return entries
end

describe("Agent 项目文件管理与增量 .tar.gz 导出", function()
    local scope, service, root, outside, endpoint_ctx, identity, project_id, project_root
    local yield_count, random_seq

    before_each(function()
        root = make_temp_dir("skynet-agent-projfiles")
        outside = make_temp_dir("skynet-agent-outside")
        yield_count = 0
        random_seq = 0
        local storage_key = string.rep("c", 32)
        project_id = "project/" .. storage_key
        identity = { user_id = "u1", username = "alice", administrator = false }
        endpoint_ctx = { source = 9001 }

        local db = { settings = {}, sessions = {}, history = {} }
        scope = Scope.new({
            ["agent.init"] = false,
            ["agent.app"] = false,
            ["agent.session"] = false,
            ["agent.projects"] = false,
            ["agent.workspace"] = false,
            ["agent.files_http"] = false,
            ["agent.persistence"] = false,
            ["agent.handler"] = false,
            ["agent.storage"] = {
                limit = function() return 64 end,
                measure = function() return 0 end,
            },
            ["agent.tools.runtime"] = {
                release = function() end,
                release_all = function() end,
            },
            ["agent.prompts"] = {
                load_templates = function() return Prompts.load_templates() end,
            },
            ["agent.skills"] = {
                load = function() return {} end,
            },
            ["skynet"] = {
                localname = function(name)
                    if name == ".app_endpoint" then return 9001 end
                    if name == ".database" then return 9002 end
                    return nil
                end,
                now = function() return 1000 end,
                timeout = function() end,
                fork = function(fn) fn() end,
                genid = function()
                    random_seq = random_seq + 1
                    return random_seq
                end,
                sleep = function() end,
                yield = function()
                    yield_count = yield_count + 1
                end,
                error = function() end,
            },
            ["skynet.queue"] = function()
                local busy = false
                return function(fn, ...)
                    assert(not busy, "不应在持有用户锁时重入")
                    busy = true
                    local ok, r1, r2, r3, r4 = pcall(fn, ...)
                    busy = false
                    if not ok then error(r1, 0) end
                    return r1, r2, r3, r4
                end
            end,
            ["skynet.crypt"] = {
                randomkey = function()
                    random_seq = random_seq + 1
                    return string.format("%08x", random_seq)
                end,
                hexencode = function(s)
                    return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
                end,
            },
            ["etc.cfg"] = {
                agent = {
                    storage_limit_mib = 64,
                    llm = { request_timeout_ticks = 100, default_context_window = 128000 },
                    project_instructions_max_bytes = 32768,
                    tools = { workspace_root = root },
                    permission = {},
                    max_message_length = 20000,
                    session_title_length = 24,
                },
            },
            ["helper.protobuf"] = { attach = function() end },
            ["rpc"] = {
                send = function() return error_code.succ end,
                call_timeout = function(_, _, cmd, coll, arg1, arg2)
                    if cmd == "find" and coll == "settings" then
                        return error_code.succ, db.settings
                    elseif cmd == "find" and coll == "sessions" then
                        return error_code.succ, db.sessions
                    elseif cmd == "store_fields" and coll == "settings" then
                        db.settings = {
                            {
                                _id = arg1._id,
                                user_id = arg1.user_id,
                                schema_version = 1,
                                catalog = arg2.catalog,
                            },
                        }
                        return error_code.succ, 1
                    elseif cmd == "find_one" and coll == "app_settings" then
                        return error_code.succ, nil
                    end
                    return error_code.succ, {}
                end,
            },
            log = { info = function() end, failure = function() end },
        })

        local Workspace = require("agent.workspace")
        project_root = Workspace.create(root, "u1", storage_key)
        db.settings = {
            {
                _id = "u1/projects",
                user_id = "u1",
                schema_version = 1,
                catalog = cjson.encode({
                    records = {
                        ["cloud/demo"] = {
                            id = project_id,
                            cloud_project = "demo",
                            storage_key = storage_key,
                            display_name = "演示项目",
                        },
                    },
                }),
            },
        }
        local Service = require("agent.init")
        service = Service:new()
        service:init()
    end)

    after_each(function()
        if service then pcall(service.close, service) end
        if scope then scope:restore() end
        rm_rf(root)
        rm_rf(outside)
    end)

    local function http_json_post(stream_id, path, query, body_tbl)
        local body = cjson.encode(body_tbl)
        local opened = service:handle_http_open(endpoint_ctx, identity, stream_id, {
            method = "POST",
            path = path,
            query = query,
            content_length = #body,
        })
        if opened.done then return opened end
        assert.are.equal("upload", opened.mode)
        if #body > 0 then
            local w = service:handle_http_write(endpoint_ctx, stream_id, body)
            if w.done then return w end
        end
        return service:handle_http_finish(endpoint_ctx, stream_id)
    end

    local function http_upload_project(stream_id, dir, filename, data, overwrite)
        local q = string.format(
            "project_id=%s&scope=project&dir=%s&filename=%s&overwrite=%s",
            project_id,
            dir,
            filename,
            overwrite and "1" or "0"
        )
        local opened = service:handle_http_open(endpoint_ctx, identity, stream_id, {
            method = "POST",
            path = "/files/upload",
            query = q,
            content_length = #data,
        })
        if opened.done then return opened end
        if #data > 0 then
            local w = service:handle_http_write(endpoint_ctx, stream_id, data)
            if w.done then return w end
        end
        return service:handle_http_finish(endpoint_ctx, stream_id)
    end

    it("支持新建目录、列目录排序、符号链接识别、重名 409 与覆盖、预览 415 及删除空目录", function()
        -- 1. POST /files/mkdir 创建目录与重名 409
        local mk1 = http_json_post("mk-1", "/files/mkdir", "project_id=" .. project_id, {
            dir = "",
            name = "src",
        })
        assert.are.equal(201, mk1.status)
        local mk_dup = http_json_post("mk-2", "/files/mkdir", "project_id=" .. project_id, {
            dir = "",
            name = "src",
        })
        assert.are.equal(409, mk_dup.status)

        -- 2. 上传项目文件（原样保存、重名 409、overwrite=1 覆盖）
        local up1 = http_upload_project("up-1", "src", "main.lua", "print('v1')\n", false)
        assert.are.equal(201, up1.status)
        local up_dup = http_upload_project("up-2", "src", "main.lua", "print('v2')\n", false)
        assert.are.equal(409, up_dup.status)
        local up_ow = http_upload_project("up-3", "src", "main.lua", "print('v2')\n", true)
        assert.are.equal(201, up_ow.status)

        -- 3. 写入二进制文件与外部符号链接
        write_file(project_root .. "/app.bin", "\0\1\2\3\4\255")
        write_file(outside .. "/secret.txt", "SECRET")
        assert(lfs.link(outside, project_root .. "/sym_escape", true))

        -- 4. GET /files 文件夹在前、字母排序，符号链接标 link；打开符号链接目录返 403
        local listed = service:handle_http_open(endpoint_ctx, identity, "ls-1", {
            method = "GET",
            path = "/files",
            query = "project_id=" .. project_id .. "&path=",
            content_length = 0,
        })
        assert.is_true(listed.done)
        assert.are.equal(200, listed.status)
        local payload = cjson.decode(listed.body)
        assert.are.equal("src", payload.entries[1].name)
        assert.are.equal("dir", payload.entries[1].kind)
        local kinds = {}
        for _, e in ipairs(payload.entries) do
            kinds[e.name] = e.kind
        end
        assert.are.equal("file", kinds["app.bin"])
        assert.are.equal("link", kinds["sym_escape"])

        local sym_ls = service:handle_http_open(endpoint_ctx, identity, "ls-sym", {
            method = "GET",
            path = "/files",
            query = "project_id=" .. project_id .. "&path=sym_escape",
            content_length = 0,
        })
        assert.is_true(sym_ls.done)
        assert.is_true(sym_ls.status == 403 or sym_ls.status == 400)

        -- 5. 文本预览返回 UTF-8 + sandbox CSP；二进制预览返回 415
        local txt_preview = service:handle_http_open(endpoint_ctx, identity, "pv-txt", {
            method = "GET",
            path = "/files/content",
            query = "project_id=" .. project_id .. "&path=src/main.lua&mode=preview",
            content_length = 0,
        })
        assert.are.equal(200, txt_preview.status)
        assert.are.equal("print('v2')\n", txt_preview.body)
        assert.are.equal("sandbox", txt_preview.headers["content-security-policy"])

        local bin_preview = service:handle_http_open(endpoint_ctx, identity, "pv-bin", {
            method = "GET",
            path = "/files/content",
            query = "project_id=" .. project_id .. "&path=app.bin&mode=preview",
            content_length = 0,
        })
        assert.are.equal(415, bin_preview.status)

        -- 6. 删除非空目录返 409；先删文件后可删空目录
        local rm_nonempty = service:handle_http_open(endpoint_ctx, identity, "rm-1", {
            method = "DELETE",
            path = "/files",
            query = "project_id=" .. project_id .. "&path=src",
            content_length = 0,
        })
        assert.are.equal(409, rm_nonempty.status)

        local rm_file = service:handle_http_open(endpoint_ctx, identity, "rm-2", {
            method = "DELETE",
            path = "/files",
            query = "project_id=" .. project_id .. "&path=src/main.lua",
            content_length = 0,
        })
        assert.are.equal(200, rm_file.status)
        local rm_dir = service:handle_http_open(endpoint_ctx, identity, "rm-3", {
            method = "DELETE",
            path = "/files",
            query = "project_id=" .. project_id .. "&path=src",
            content_length = 0,
        })
        assert.are.equal(200, rm_dir.status)
    end)

    it("GET /files/archive 锁外分步预检超限返回 413，正常导出跳过符号链接且删项目时立即中止", function()
        local FilesHttp = require("agent.files_http")
        assert(lfs.mkdir(project_root .. "/pkg"))
        for i = 1, 70 do
            write_file(string.format("%s/pkg/f-%03d.txt", project_root, i), "line-" .. tostring(i) .. "\n")
        end
        write_file(outside .. "/secret.txt", "DO_NOT_EXPORT")
        assert(lfs.link(outside .. "/secret.txt", project_root .. "/pkg/leak.txt", true))

        -- 1. 预检超文件数直接返回 413（不发 200）
        local orig_max_files = FilesHttp.MAX_ARCHIVE_FILES
        FilesHttp.MAX_ARCHIVE_FILES = 50
        local too_many = service:handle_http_open(endpoint_ctx, identity, "ar-413-f", {
            method = "GET",
            path = "/files/archive",
            query = "project_id=" .. project_id .. "&path=pkg",
            content_length = 0,
        })
        FilesHttp.MAX_ARCHIVE_FILES = orig_max_files
        assert.is_true(too_many.done)
        assert.are.equal(413, too_many.status)

        -- 2. 预检超总字节数直接返回 413
        local orig_max_bytes = FilesHttp.MAX_ARCHIVE_BYTES
        FilesHttp.MAX_ARCHIVE_BYTES = 100
        local too_big = service:handle_http_open(endpoint_ctx, identity, "ar-413-b", {
            method = "GET",
            path = "/files/archive",
            query = "project_id=" .. project_id .. "&path=pkg",
            content_length = 0,
        })
        FilesHttp.MAX_ARCHIVE_BYTES = orig_max_bytes
        assert.is_true(too_big.done)
        assert.are.equal(413, too_big.status)

        -- 3. 正常导出：预扫描 70 个文件跨 64 项批次触发 skynet.yield，回读逐字节一致且无符号链接
        yield_count = 0
        local opened = service:handle_http_open(endpoint_ctx, identity, "ar-ok", {
            method = "GET",
            path = "/files/archive",
            query = "project_id=" .. project_id .. "&path=pkg",
            content_length = 0,
        })
        assert.are.equal("download", opened.mode)
        assert.are.equal(200, opened.status)
        assert.is_nil(opened.content_length)
        assert.are.equal("application/gzip", opened.headers["content-type"])
        assert.are.equal("sandbox", opened.headers["content-security-policy"])
        assert.is_true(yield_count >= 1)

        local chunks = {}
        while true do
            local r = service:handle_http_read(endpoint_ctx, "ar-ok")
            assert.is_nil(r.error)
            if r.chunk and #r.chunk > 0 then
                chunks[#chunks + 1] = r.chunk
            end
            if r.eof then break end
        end
        local entries = extract_tar_gz(outside, table.concat(chunks))
        assert.are.equal("line-1\n", entries["f-001.txt"].data)
        assert.are.equal("line-70\n", entries["f-070.txt"].data)
        assert.is_nil(entries["leak.txt"])

        -- 4. 导出中途删除项目，在途流立即中止返回 error（通知 Gateway 直接断连不写 0\r\n\r\n）
        local opened2 = service:handle_http_open(endpoint_ctx, identity, "ar-abort", {
            method = "GET",
            path = "/files/archive",
            query = "project_id=" .. project_id .. "&path=pkg",
            content_length = 0,
        })
        assert.are.equal("download", opened2.mode)
        local app = service.users["alice"]
        assert.is_not_nil(app)
        FilesHttp.abort_project_streams(app, project_id)
        local after_abort = service:handle_http_read(endpoint_ctx, "ar-abort")
        assert.is_not_nil(after_abort.error)
    end)

    it("回滚落库未确认时如实返回失败、备份检查点 ID 与只读状态，部分失败亦保留备份 ID", function()
        local error_code = require("error_code")
        local Run = require("agent.run")
        local rb_mode = "ok"
        local record_fail = false
        local published = 0

        local rb_scope = Scope.new({
            skynet = { now = function() return 100 end, fork = function(fn) fn() end },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "0123456789abcdef" end,
            },
            ["etc.cfg"] = { agent = { tools = { workspace_root = "/tmp/ws" } } },
            ["agent.session"] = false,
            ["agent.projects"] = {
                cloud = function()
                    return "/tmp/ws/proj", { id = "p-rb", cloud_project = "demo", storage_key = string.rep("a", 32) }
                end,
                by_id = function()
                    return "/tmp/ws/proj", { id = "p-rb", cloud_project = "demo", storage_key = string.rep("a", 32) }
                end,
            },
            ["agent.git_checkpoint"] = {
                valid_id = function() return true end,
                rollback = function()
                    if rb_mode == "partial" then
                        return {
                            ok = false,
                            partial = true,
                            backup_checkpoint_id = "bak-partial-1",
                            error = "回滚被未备份文件冲突阻止或执行中断",
                        }
                    end
                    return {
                        ok = true,
                        backup_checkpoint_id = "bak-ok-1",
                        restored_count = 3,
                        deleted_count = 1,
                    }
                end,
            },
            log = { info = function() end, failure = function() end },
        })
        local ok_test, test_err = pcall(function()
            local Session = require("agent.session")
            local recorded = {}
            local function make_sess()
                recorded = {}
                return setmetatable({
                    id = "s-rb",
                    read_only = false,
                    storage_failed = false,
                    needs_workspace = false,
                    cloud_project = "demo",
                    project_id = "p-rb",
                    saved_context = {},
                    agent = { messages = {} },
                    owner = { identity = { user_id = "alice" }, sessions = {} },
                    record = function(self_s, kind, data)
                        if record_fail then
                            self_s.storage_failed = true
                            self_s.recovery_notice = "数据库写入未确认，请重新同步"
                            error(Run.error("db_write_unconfirmed", "数据库写入未确认"), 0)
                        end
                        recorded[#recorded + 1] = { kind = kind, data = data }
                    end,
                    snapshot = function(self_s)
                        return { read_only = self_s.storage_failed, recovery_notice = self_s.recovery_notice }
                    end,
                    _publish = function()
                        published = published + 1
                    end,
                }, { __index = Session })
            end

            -- 1. checkout 部分失败时写入部分回滚环境说明、发布更新并返回 chat_session 与 backup_checkpoint_id
            rb_mode = "partial"
            local s1 = make_sess()
            local prev_published = published
            local r1 = s1:rollback_workspace("cp-1")
            assert.are.equal(error_code.fail, r1.ret)
            assert.are.equal("bak-partial-1", r1.backup_checkpoint_id)
            assert.is_table(r1.chat_session)
            assert.are.equal(prev_published + 1, published)
            assert.are.equal(1, #recorded)
            assert.are.equal("rollback", recorded[1].kind)
            assert.is_true(recorded[1].data.partial)
            assert.are.equal("bak-partial-1", recorded[1].data.backup_checkpoint_id)
            assert.are.equal(1, #s1.saved_context)
            assert.is_truthy(s1.saved_context[1].content:find("可能已部分变更", 1, true))
            assert.is_truthy(s1.saved_context[1].content:find("bak-partial-1", 1, true))
            assert.are.equal(1, #s1.agent.messages)
            assert.is_truthy(s1.agent.messages[1].content:find("重新核对当前工作区实际文件", 1, true))

            -- 2. 文件已恢复但回滚事件落库未确认：返回 call_fail + backup_checkpoint_id + 计数 + 只读快照
            rb_mode = "ok"
            record_fail = true
            local s2 = make_sess()
            local r2 = s2:rollback_workspace("cp-1")
            assert.are.equal(error_code.call_fail, r2.ret)
            assert.are.equal("bak-ok-1", r2.backup_checkpoint_id)
            assert.are.equal(3, r2.restored_count)
            assert.are.equal(1, r2.deleted_count)
            assert.is_true(s2.storage_failed)
            assert.is_true(r2.chat_session.read_only)
            assert.is_true(published >= 1)

            -- 3. 启用 require_expected_tree 时缺少或非法 expected_tree_id 必须直接拒绝
            record_fail = false
            local s3 = make_sess()
            local r3 = s3:rollback_workspace("cp-1", "", { require_expected_tree = true })
            assert.are.equal(error_code.invalid_param, r3.ret)
            local r4 = s3:rollback_workspace("cp-1", "HEAD~1", { require_expected_tree = true })
            assert.are.equal(error_code.invalid_param, r4.ret)
            local r5 = s3:rollback_workspace("cp-1", string.rep("a", 40), { require_expected_tree = true })
            assert.are.equal(error_code.succ, r5.ret)
        end)
        rb_scope:restore()
        assert(ok_test, test_err)
    end)
end)
