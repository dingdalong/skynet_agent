local cjson = require("cjson")
local lfs = require("lfs")
local Scope = require("testkit.modules")
local FakeLlm = require("tests.support.fake_llm")
local Prompts = require("agent.prompts")
local error_code = require("error_code")
local enum = require("enum")
local protobuf = require("helper.protobuf")
local filesystem = require("agent_filesystem")

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function test_base64_encode(bytes)
    local out = {}
    local len = #bytes
    for i = 1, len, 3 do
        local b1, b2, b3 = bytes:byte(i, i + 2)
        local n = (b1 << 16) | ((b2 or 0) << 8) | (b3 or 0)
        local c1 = ((n >> 18) & 0x3f) + 1
        local c2 = ((n >> 12) & 0x3f) + 1
        local c3 = ((n >> 6) & 0x3f) + 1
        local c4 = (n & 0x3f) + 1
        out[#out + 1] = B64_ALPHABET:sub(c1, c1)
        out[#out + 1] = B64_ALPHABET:sub(c2, c2)
        out[#out + 1] = b2 and B64_ALPHABET:sub(c3, c3) or "="
        out[#out + 1] = b3 and B64_ALPHABET:sub(c4, c4) or "="
    end
    return table.concat(out)
end

protobuf.load("../../common/proto", "agent/schema.proto")

local PNG_BYTES = "\137PNG\r\n\026\n" .. string.rep("P", 64)
local JPEG_BYTES = "\255\216\255\224" .. string.rep("J", 64)
local WEBP_BYTES = "RIFF\024\000\000\000WEBP" .. string.rep("W", 32)
local GIF_BYTES = "GIF89a" .. string.rep("G", 32)
local SVG_BYTES = '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>'

local VALID_SUMMARY = table.concat({
    "## 用户目标与要求",
    "核对历史图片并继续实现当前功能",
    "## 进度",
    "已完成前面轮次的图片分析",
    "## 下一步",
    "结合当前轮刚发的新图片给出结论",
}, "\n")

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

local function read_all_download(service, endpoint_ctx, stream_id)
    local chunks = {}
    while true do
        local res = service:handle_http_read(endpoint_ctx, stream_id)
        assert.is_nil(res.error)
        if res.chunk and #res.chunk > 0 then
            chunks[#chunks + 1] = res.chunk
        end
        if res.eof then break end
    end
    return table.concat(chunks)
end

describe("Agent 统一文件 HTTP 接口与锁外配额", function()
    local scope, service, root, endpoint_ctx, identity, project_id, project_root
    local measure_hook, storage_limit_mib, random_seq

    before_each(function()
        root = make_temp_dir("skynet-agent-files")
        random_seq = 0
        storage_limit_mib = 64
        measure_hook = nil
        local storage_key = string.rep("b", 32)
        project_id = "project/" .. storage_key
        identity = { user_id = "u1", username = "alice", administrator = false }
        endpoint_ctx = { source = 9001 }

        local db = {
            settings = {},
            sessions = {},
            history = {},
        }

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
                limit = function() return storage_limit_mib end,
                measure = function(entries)
                    if measure_hook then return measure_hook(entries) end
                    return 0
                end,
            },
            ["agent.tools.runtime"] = {
                release = function() end,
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
                    return nil
                end,
                now = function() return 100 end,
                timeout = function() end,
                fork = function(fn) fn() end,
                genid = function()
                    random_seq = random_seq + 1
                    return random_seq
                end,
                sleep = function() end,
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
                hexencode = function(value)
                    return (value:gsub(".", function(ch) return string.format("%02x", ch:byte()) end))
                end,
                base64encode = test_base64_encode,
            },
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
            ["helper.protobuf"] = { attach = function() end, encode = protobuf.encode },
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
        scope:restore()
        rm_rf(root)
    end)

    it("上传附件按魔数识别类型、扁平存储且 SVG 拒当图片，下载与预览附带安全头，删除不留空目录", function()
        -- 1. 上传真实 PNG 附件
        local opened = service:handle_http_open(endpoint_ctx, identity, "s-png", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&scope=attachment&filename=shot.png",
            content_length = #PNG_BYTES,
        })
        assert.are.equal("upload", opened.mode)
        assert.is_true(service:handle_http_write(endpoint_ctx, "s-png", PNG_BYTES).ok)
        local finished = service:handle_http_finish(endpoint_ctx, "s-png")
        assert.are.equal(201, finished.status)
        local body = cjson.decode(finished.body)
        assert.are.equal("shot.png", body.name)
        assert.are.equal("image", body.kind)
        assert.are.equal("image/png", body.mime_type)
        assert.are.equal(#PNG_BYTES, body.size_bytes)
        assert.truthy(body.path:match("^%.skynet%-attachments/%x+%-shot%.png$"))

        -- 2. SVG 伪装 .png 必须识别为普通 file
        local opened_svg = service:handle_http_open(endpoint_ctx, identity, "s-svg", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&scope=attachment&filename=fake.png",
            content_length = #SVG_BYTES,
        })
        assert.are.equal("upload", opened_svg.mode)
        assert.is_true(service:handle_http_write(endpoint_ctx, "s-svg", SVG_BYTES).ok)
        local fin_svg = service:handle_http_finish(endpoint_ctx, "s-svg")
        assert.are.equal(201, fin_svg.status)
        local svg_meta = cjson.decode(fin_svg.body)
        assert.are.equal("file", svg_meta.kind)
        assert.are.equal("application/octet-stream", svg_meta.mime_type)

        -- 3. 预览 PNG 返回 image/png + 三项安全头 + 精确字节
        local prev = service:handle_http_open(endpoint_ctx, identity, "s-prev", {
            method = "GET",
            path = "/files/content",
            query = "project_id=" .. project_id:gsub("/", "%%2F")
                .. "&path=" .. body.path:gsub("/", "%%2F") .. "&mode=preview",
            content_length = 0,
        })
        assert.are.equal("download", prev.mode)
        assert.are.equal("image/png", prev.headers["content-type"])
        assert.are.equal("nosniff", prev.headers["x-content-type-options"])
        assert.are.equal("private, no-store", prev.headers["cache-control"])
        assert.are.equal("sandbox", prev.headers["content-security-policy"])
        assert.are.equal(#PNG_BYTES, prev.content_length)
        assert.are.equal(PNG_BYTES, read_all_download(service, endpoint_ctx, "s-prev"))

        -- 4. 预览 SVG 文本返 text/plain; charset=utf-8 + sandbox（绝不返 image/svg+xml）
        local prev_svg = service:handle_http_open(endpoint_ctx, identity, "s-prev-svg", {
            method = "GET",
            path = "/files/content",
            query = "project_id=" .. project_id:gsub("/", "%%2F")
                .. "&path=" .. svg_meta.path:gsub("/", "%%2F") .. "&mode=preview",
            content_length = 0,
        })
        assert.is_true(prev_svg.done)
        assert.are.equal(200, prev_svg.status)
        assert.are.equal("text/plain; charset=utf-8", prev_svg.headers["content-type"])
        assert.are.equal("sandbox", prev_svg.headers["content-security-policy"])
        assert.are.equal(SVG_BYTES, prev_svg.body)

        -- 5. 二进制含 \0 文件预览返 415，但 mode=download 返 application/octet-stream + attachment
        local bin = "\0\1\2\3binary"
        local up_bin = service:handle_http_open(endpoint_ctx, identity, "s-bin", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&scope=project&dir=&filename=data.bin&overwrite=0",
            content_length = #bin,
        })
        assert.are.equal("upload", up_bin.mode)
        service:handle_http_write(endpoint_ctx, "s-bin", bin)
        assert.are.equal(201, service:handle_http_finish(endpoint_ctx, "s-bin").status)

        -- 重名 overwrite=0 返 409
        local dup = service:handle_http_open(endpoint_ctx, identity, "s-dup", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&scope=project&dir=&filename=data.bin&overwrite=0",
            content_length = #bin,
        })
        assert.are.equal("upload", dup.mode)
        service:handle_http_write(endpoint_ctx, "s-dup", bin)
        assert.are.equal(409, service:handle_http_finish(endpoint_ctx, "s-dup").status)

        local prev_bin = service:handle_http_open(endpoint_ctx, identity, "s-prev-bin", {
            method = "GET",
            path = "/files/content",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&path=data.bin&mode=preview",
            content_length = 0,
        })
        assert.is_true(prev_bin.done)
        assert.are.equal(415, prev_bin.status)

        local dl_bin = service:handle_http_open(endpoint_ctx, identity, "s-dl-bin", {
            method = "GET",
            path = "/files/content",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&path=data.bin&mode=download",
            content_length = 0,
        })
        assert.are.equal("download", dl_bin.mode)
        assert.are.equal("application/octet-stream", dl_bin.headers["content-type"])
        assert.truthy(dl_bin.headers["content-disposition"]:find("attachment;", 1, true))
        assert.are.equal(#bin, dl_bin.content_length)
        assert.are.equal(bin, read_all_download(service, endpoint_ctx, "s-dl-bin"))

        -- 6. 删除扁平附件文件不残留子目录，删除非空目录返 409
        local del_nonempty = service:handle_http_open(endpoint_ctx, identity, "s-del-ne", {
            method = "DELETE",
            path = "/files",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&path=.skynet-attachments",
            content_length = 0,
        })
        assert.are.equal(409, del_nonempty.status)

        local del_png = service:handle_http_open(endpoint_ctx, identity, "s-del-1", {
            method = "DELETE",
            path = "/files",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&path=" .. body.path:gsub("/", "%%2F"),
            content_length = 0,
        })
        assert.are.equal(200, del_png.status)
        assert.is_nil(lfs.symlinkattributes(project_root .. "/" .. body.path))
    end)

    it("附件图片超 2 MiB 在流写期立即中止并删临时文件；锁外跑 du 不阻塞同用户请求；删项目中止上传不建僵尸目录", function()
        -- 1. 附件图片 > 2 MiB 流写期直接返 413 且清空临时文件
        local big_png_head = PNG_BYTES .. string.rep("A", 1024 * 1024)
        local big_png_tail = string.rep("B", 1024 * 1024 + 1024)
        local up_big = service:handle_http_open(endpoint_ctx, identity, "s-bigimg", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&scope=attachment&filename=huge.png",
            content_length = #big_png_head + #big_png_tail,
        })
        assert.are.equal("upload", up_big.mode)
        assert.is_true(service:handle_http_write(endpoint_ctx, "s-bigimg", big_png_head).ok)
        local reject = service:handle_http_write(endpoint_ctx, "s-bigimg", big_png_tail)
        assert.is_true(reject.done)
        assert.are.equal(413, reject.status)
        assert.is_nil(service.http_streams["s-bigimg"])

        -- 2. 锁外跑 du 验证：如果 measure_hook 在用户锁内执行，内部重入 _run_locked 会触发 assert 报错；
        -- 锁外执行则可安全获取同用户锁（不阻塞对话）。
        local ran_outside_lock = false
        measure_hook = function()
            service:_run_locked("u1", function()
                ran_outside_lock = true
            end)
            return 0
        end
        local up_ok = service:handle_http_open(endpoint_ctx, identity, "s-lockfree", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. project_id:gsub("/", "%%2F") .. "&scope=attachment&filename=ok.jpg",
            content_length = #JPEG_BYTES,
        })
        assert.is_true(ran_outside_lock)
        assert.are.equal("upload", up_ok.mode)
        service:handle_http_write(endpoint_ctx, "s-lockfree", JPEG_BYTES)

        -- 3. 上传进行中删除项目：中止在途流、清理临时文件、后续 finish 返 404 且绝不重建已删项目目录
        measure_hook = nil
        local del_res = service:handle_request(endpoint_ctx, identity, "AgentProjectDeleteReq", {
            project_id = project_id,
            session_count = 0,
        })
        assert.are.equal(error_code.succ, del_res.ret)
        assert.is_nil(service.http_streams["s-lockfree"])
        assert.is_nil(lfs.symlinkattributes(project_root))

        local fin_after_del = service:handle_http_finish(endpoint_ctx, "s-lockfree")
        assert.are.equal(404, fin_after_del.status)
        assert.is_nil(lfs.symlinkattributes(project_root))

        -- 4. Workspace.clean_tmp 清理残留临时文件
        local Workspace = require("agent.workspace")
        local tmp_dir = Workspace.tmp_dir(root)
        Workspace.mkdir(tmp_dir)
        filesystem.atomic_write(tmp_dir .. "/stale.tmp", "stale", true)
        Workspace.clean_tmp(root)
        assert.is_nil(lfs.symlinkattributes(tmp_dir .. "/stale.tmp"))
    end)

    it("软配额 du 超时或失败时记日志降级放行，真实超限时仍返 413", function()
        -- 1. Storage.measure 抛错/超时 -> 软配额放行并成功落盘
        measure_hook = function()
            error("du 超时")
        end
        local opened_ok = service:handle_http_open(endpoint_ctx, identity, "s-qskip", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. project_id:gsub("/", "%%2F")
                .. "&scope=project&dir=&filename=after-timeout.txt&overwrite=1",
            content_length = 5,
        })
        assert.are.equal("upload", opened_ok.mode)
        assert.is_true(service:handle_http_write(endpoint_ctx, "s-qskip", "hello").ok)
        local fin_ok = service:handle_http_finish(endpoint_ctx, "s-qskip")
        assert.are.equal(201, fin_ok.status)

        -- 2. Storage.measure 返回真实超限 -> 仍返 413
        storage_limit_mib = 1
        measure_hook = function()
            return 1024 * 1024
        end
        local opened_full = service:handle_http_open(endpoint_ctx, identity, "s-qfull", {
            method = "POST",
            path = "/files/upload",
            query = "project_id=" .. project_id:gsub("/", "%%2F")
                .. "&scope=project&dir=&filename=overflow.txt&overwrite=1",
            content_length = 10,
        })
        assert.is_true(opened_full.done)
        assert.are.equal(413, opened_full.status)
        assert.matches("上限", cjson.decode(opened_full.body).error)
    end)
end)

describe("Agent 聊天多模态、16 MiB 压缩触发、缓存稳定与重启一致", function()
    local scope, fake_llm, root, project_root, FilesHttp, Compaction, Agent, Base

    before_each(function()
        root = make_temp_dir("skynet-agent-mm")
        project_root = root .. "/proj"
        assert(lfs.mkdir(project_root))
        assert(filesystem.mkdir_in_root(project_root, "", ".skynet-attachments", { exist_ok = true }))

        fake_llm, scope = FakeLlm.new({
            ["agent.agent"] = false,
            ["agent.compaction"] = false,
            ["agent.files_http"] = false,
            ["agent.llm.base"] = false,
            ["agent.session"] = false,
            ["agent.tools"] = false,
            ["agent.tools.runtime"] = {
                new = function() return { project = function() return nil end, close = function() end } end,
            },
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function(v)
                    return (v:gsub(".", function(c) return string.format("%02x", c:byte()) end))
                end,
                base64encode = test_base64_encode,
            },
            ["etc.cfg"] = {
                agent = {
                    storage_limit_mib = 64,
                    llm = { request_timeout_ticks = 100, default_context_window = 128000 },
                    project_instructions_max_bytes = 32768,
                    tools = { workspace_root = root },
                    permission = { timeout_ticks = 100 },
                    max_message_length = 20000,
                    session_title_length = 24,
                },
            },
        })
        FilesHttp = require("agent.files_http")
        Compaction = require("agent.compaction")
        Agent = require("agent.agent")
        Base = require("agent.llm.base")
    end)

    after_each(function()
        scope:restore()
        rm_rf(root)
    end)

    local function write_att(filename, bytes)
        local tmp = root .. "/tmp-" .. tostring(math.random(100000, 999999))
        filesystem.atomic_write(tmp, bytes, true)
        assert(filesystem.commit_file(tmp, project_root, ".skynet-attachments", filename, { create_only = false }))
        return ".skynet-attachments/" .. filename
    end

    it("服务端重算魔数/大小、支持纯图消息、拒绝超限/非附件路径与 SVG 伪图", function()
        local p1 = write_att(string.rep("1", 32) .. "-a.png", PNG_BYTES)
        local p2 = write_att(string.rep("2", 32) .. "-b.webp", WEBP_BYTES)
        local p3 = write_att(string.rep("3", 32) .. "-c.gif", GIF_BYTES)
        local p4 = write_att(string.rep("4", 32) .. "-fake.png", SVG_BYTES)

        local atts, img_count = FilesHttp.inspect_chat_attachments(project_root, { p1, p2, p3, p4 })
        assert.are.equal(4, #atts)
        assert.are.equal(3, img_count)
        assert.are.equal("a.png", atts[1].name)
        assert.are.equal("image/png", atts[1].mime_type)
        assert.are.equal("image", atts[1].kind)
        assert.are.equal("image/webp", atts[2].mime_type)
        assert.are.equal("image/gif", atts[3].mime_type)
        assert.are.equal("file", atts[4].kind)
        assert.are.equal("application/octet-stream", atts[4].mime_type)

        -- 拒绝目录外路径与重路径
        assert.is_nil(FilesHttp.inspect_chat_attachments(project_root, { "README.md" }))
        assert.is_nil(FilesHttp.inspect_chat_attachments(project_root, { p1, p1 }))
        -- 拒绝超过 4 张图
        local p5 = write_att(string.rep("5", 32) .. "-d.jpg", JPEG_BYTES)
        local p6 = write_att(string.rep("6", 32) .. "-e.jpg", JPEG_BYTES)
        assert.is_nil(FilesHttp.inspect_chat_attachments(project_root, { p1, p2, p3, p5, p6 }))
        -- 拒绝单条图片总计 > 4 MiB（3 张 1.5 MiB = 4.5 MiB）
        local big15 = PNG_BYTES .. string.rep("X", 1536 * 1024)
        local b1 = write_att(string.rep("a", 32) .. "-1.png", big15)
        local b2 = write_att(string.rep("b", 32) .. "-2.png", big15)
        local b3 = write_att(string.rep("c", 32) .. "-3.png", big15)
        local ok_4m, err_4m = FilesHttp.inspect_chat_attachments(project_root, { b1, b2, b3 })
        assert.is_nil(ok_4m)
        assert.matches("4 MiB", err_4m)
    end)

    it("累计图片未超 16 MiB 不改写历史前缀；超 16 MiB 触发主动压缩保留当前轮新图、历史图转占位且内存与重启恢复一致（零 Base64 落库）", function()
        -- 构造 1.8 MiB 的合法 PNG（单张 ≤ 2 MiB，2 张 = 3.6 MiB ≤ 4 MiB）
        local one_img = PNG_BYTES .. string.rep("Z", 1800 * 1024)
        local paths = {}
        for i = 1, 10 do
            paths[i] = write_att(string.format("%032x-img%d.png", i, i), one_img)
        end

        local recorded = {}
        local owner = {
            record = function(_, kind, payload)
                recorded[#recorded + 1] = { kind = kind, payload = payload }
            end,
            begin_compaction = function(_, run_obj, before_tokens)
                return {
                    position = run_obj:next_position(),
                    status = "running",
                    before_tokens = before_tokens,
                    after_tokens = 0,
                }
            end,
            finish_compaction = function(_, run_obj, block, status, after_tokens, saved_context)
                recorded[#recorded + 1] = {
                    kind = "compaction",
                    payload = {
                        run = run_obj.id,
                        status = status,
                        before_tokens = block.before_tokens,
                        after_tokens = after_tokens,
                        context = saved_context,
                    },
                }
            end,
        }

        local templates = Prompts.load_templates()
        local agent = Agent:new({
            api_key = "k",
            base_url = "http://localhost",
            model = "vision-pro",
            image_input = true,
            context_window = 200000, -- 极大窗口，确保压缩完全是由 16 MiB 图片预算而非 token 触发
        }, templates, {
            workspace = "/workspace",
            project_root = project_root,
            tools = { workspace_root = root },
            tool_registry = { specs = {}, by_name = {} },
            permission = { timeout_ticks = 100 },
            owner = owner,
            session_id = "sess-img",
        })
        agent.project_loaded = true

        -- 前 4 轮，每轮 2 张 1.8 MiB 图片（累计 14.4 MiB < 16 MiB）：绝不触发压缩且历史前缀完全不变
        local queued_replies = {}
        fake_llm.response_handler = function()
            return assert(table.remove(queued_replies, 1), "缺少预期模拟回复")
        end

        local turn1_user_snapshot
        for turn = 1, 4 do
            local atts = assert(FilesHttp.inspect_chat_attachments(project_root, {
                paths[(turn - 1) * 2 + 1],
                paths[(turn - 1) * 2 + 2],
            }))
            queued_replies[#queued_replies + 1] = "第 " .. turn .. " 轮收到"
            local run = require("agent.run"):new()
            run.id = "run-" .. turn
            run.owner = owner
            run.assistant = { id = "a-" .. turn }
            local reply = assert(agent:chat("看图 " .. turn, function() end, run, nil, atts))
            assert.are.equal("第 " .. turn .. " 轮收到", reply)
            if turn == 1 then
                turn1_user_snapshot = table.deep_copy(agent.messages[#agent.messages - 1].content)
            else
                -- 历史第 1 轮用户消息的 content 纹丝不动（保护提示词缓存）
                local first_user
                for _, m in ipairs(agent.messages) do
                    if m.role == "user" and m.source == "user" then
                        first_user = m
                        break
                    end
                end
                assert.same(turn1_user_snapshot, first_user.content)
            end
        end

        -- 验证落库 response.items 零 Base64
        local encoded_records = cjson.encode(recorded)
        assert.is_nil(encoded_records:find("data:image/", 1, true))

        -- 第 5 轮再发 2 张 1.8 MiB（累计 18 MiB > 16 MiB）：触发主动压缩（保留当前第 5 轮原图，更早历史全部转占位）
        local turn5_atts = assert(FilesHttp.inspect_chat_attachments(project_root, { paths[9], paths[10] }))
        queued_replies[#queued_replies + 1] = VALID_SUMMARY
        queued_replies[#queued_replies + 1] = "第 5 轮已读到最新图片"
        local run5 = require("agent.run"):new()
        run5.id = "run-5"
        run5.owner = owner
        run5.assistant = { id = "a-5" }
        local reply5 = assert(agent:chat("", function() end, run5, nil, turn5_atts))
        assert.are.equal("第 5 轮已读到最新图片", reply5)

        -- 查找到 compaction 事件：确认落库零 Base64
        local comp_event
        for _, rec in ipairs(recorded) do
            if rec.kind == "compaction" then comp_event = rec.payload end
        end
        assert.is_table(comp_event)
        assert.are.equal("completed", comp_event.status)
        assert.is_nil(cjson.encode(comp_event.context):find("data:image/", 1, true))

        -- 核对压缩后内存上下文：旧用户消息已转文字占位（无 input_image），当前第 5 轮仍完整带 2 张原图
        local history_user_msgs = {}
        for _, m in ipairs(agent.messages) do
            if m.role == "user" and m.source == "user" then
                history_user_msgs[#history_user_msgs + 1] = m
            end
        end
        assert.is_true(#history_user_msgs >= 2)
        local latest = history_user_msgs[#history_user_msgs]
        local latest_images = 0
        for _, part in ipairs(latest.content) do
            if part.type == "input_image" then latest_images = latest_images + 1 end
        end
        assert.are.equal(2, latest_images)

        for i = 1, #history_user_msgs - 1 do
            local older = history_user_msgs[i]
            assert.are.equal(0, older._image_bytes or 0)
            local text_joined = ""
            for _, part in ipairs(older.content) do
                assert.are_not.equal("input_image", part.type)
                text_joined = text_joined .. (part.text or "")
            end
            assert.truthy(text_joined:find("上下文压缩后已省略图像", 1, true))
        end

        -- 模拟重启恢复：从 compaction.context + 第 5 轮 response.items 水合，与内存上下文完全一致
        local last_resp = recorded[#recorded].payload
        local restored_raw = {}
        for _, item in ipairs(comp_event.context) do restored_raw[#restored_raw + 1] = item end
        for _, item in ipairs(last_resp.items) do restored_raw[#restored_raw + 1] = item end
        local hydrated = {}
        for _, item in ipairs(restored_raw) do
            hydrated[#hydrated + 1] = FilesHttp.hydrate_context_item(project_root, item)
        end
        local hydrated_users = {}
        for _, m in ipairs(hydrated) do
            if m.role == "user" and m.source == "user" then
                hydrated_users[#hydrated_users + 1] = m
            end
        end
        assert.are.equal(#history_user_msgs, #hydrated_users)
        for i = 1, #history_user_msgs do
            assert.same(history_user_msgs[i].content, hydrated_users[i].content)
        end

        -- 删除第 5 轮原图后再恢复：固定降级为“原文件已删除”占位
        assert(filesystem.remove_in_root(project_root, paths[9]))
        local after_del = FilesHttp.hydrate_context_item(project_root, last_resp.items[1])
        local has_deleted_note = false
        for _, part in ipairs(after_del.content) do
            if part.type == "input_text" and part.text:find("原文件已删除", 1, true) then
                has_deleted_note = true
            end
        end
        assert.is_true(has_deleted_note)
    end)

    it("llm/base 集中剥离内部字段并在切换纯文本模型时将用户图片降级为纯文本占位", function()
        local FakeHttp = require("tests.support.fake_http")
        local http_scope, captured_http
        local transport_proxy = {
            request_stream = function(...) return captured_http.request_stream(...) end,
        }
        http_scope = Scope.new({
            ["agent.llm.base"] = false,
            ["agent.llm.openai.client"] = false,
            ["agent.llm.openai.transport"] = transport_proxy,
            ["agent.llm.limiter"] = {
                acquire = function()
                    return setmetatable({}, {
                        __index = { release = function() end },
                        __close = function() end,
                    }), nil
                end,
            },
            skynet = { now = function() return 0 end, timeout = function() end },
            log = { info = function() end, failure = function() end },
        })
        local ok_test, err_test = pcall(function()
            local LlmBase = require("agent.llm.base")
            local fake = FakeHttp.new({
                chunks = {
                    'data: {"type":"response.output_text.delta","delta":"好"}\n\n',
                    'data: {"type":"response.completed","response":{"id":"r1","status":"completed","output":[]}}\n\n',
                },
            })
            captured_http = fake:as_transport()
            local text_only_model = LlmBase:new({
                api_key = "k",
                base_url = "https://example.com",
                model = "text-only",
                image_input = false,
            }, "main")
            local user_msg = {
                role = "user",
                source = "user",
                attachments = { { name = "a.png", path = ".skynet-attachments/a.png", kind = "image", mime_type = "image/png", size_bytes = 10 } },
                _text = "看图",
                _image_bytes = 10,
                _keep_images = true,
                _turn_run_id = "run-abc",
                _future_internal = "must-strip",
                content = {
                    { type = "input_text", text = "看图" },
                    { type = "input_image", image_url = "data:image/png;base64,AAAA" },
                },
            }
            assert.are.equal("好", text_only_model:stream({ user_msg }, function() end, require("agent.run"):new()))
            local sent = cjson.decode(fake.requests[1].body)
            local m = sent.input[1]
            for key in pairs(m) do
                assert.is_false(type(key) == "string" and key:sub(1, 1) == "_", "模型请求泄露内部字段: " .. tostring(key))
            end
            assert.is_nil(m.source)
            assert.is_nil(m.attachments)
            assert.are.equal("input_text", m.content[2].type)
            assert.are.equal("[已省略图片]", m.content[2].text)

            -- strip_for_persistence 同样统一剥离所有 `_` 开头内部字段（普通消息与多模态消息均不泄露）
            local stripped_plain = FilesHttp.strip_for_persistence({
                role = "user",
                source = "user",
                content = "插话",
                _turn_run_id = "run-abc",
                _future_internal = 123,
            })
            assert.are.equal("插话", stripped_plain.content)
            for key in pairs(stripped_plain) do
                assert.is_false(type(key) == "string" and key:sub(1, 1) == "_", "落库泄露内部字段: " .. tostring(key))
            end
        end)
        http_scope:restore()
        assert(ok_test, err_test)
    end)

    it("运行中插话后发生轮中压缩（含同轮二次压缩）保留本轮截图且更早轮次旧图转占位，落库与请求零 _* 泄露", function()
        local p_old = write_att(string.rep("1", 32) .. "-old.png", PNG_BYTES)
        local p_cur = write_att(string.rep("2", 32) .. "-cur.png", PNG_BYTES)
        local old_atts = assert(FilesHttp.inspect_chat_attachments(project_root, { p_old }))
        local cur_atts = assert(FilesHttp.inspect_chat_attachments(project_root, { p_cur }))

        local recorded = {}
        local committed_steers = {}
        local owner = {
            record = function(_, kind, payload)
                recorded[#recorded + 1] = { kind = kind, payload = payload }
            end,
            _on_tool_update = function() end,
            commit_steer = function(_, _, steer)
                committed_steers[#committed_steers + 1] = steer
            end,
            begin_compaction = function(_, run_obj, before_tokens)
                return {
                    position = run_obj:next_position(),
                    status = "running",
                    before_tokens = before_tokens,
                    after_tokens = 0,
                }
            end,
            finish_compaction = function(_, run_obj, block, status, after_tokens, saved_context)
                recorded[#recorded + 1] = {
                    kind = "compaction",
                    payload = {
                        run = run_obj.id,
                        status = status,
                        before_tokens = block.before_tokens,
                        after_tokens = after_tokens,
                        context = saved_context,
                    },
                }
            end,
        }

        local fake_tool_registry = {
            specs = {},
            by_name = {
                dummy = {
                    needs_permission = false,
                    parallel = false,
                    execute = function()
                        return { ok = true, output = "ok" }
                    end,
                },
            },
        }
        local templates = Prompts.load_templates()
        local agent = Agent:new({
            api_key = "k",
            base_url = "http://localhost",
            model = "vision-pro",
            image_input = true,
            context_window = 20000,
        }, templates, {
            workspace = "/workspace",
            project_root = project_root,
            tools = { workspace_root = root },
            tool_registry = fake_tool_registry,
            permission = { timeout_ticks = 100 },
            owner = owner,
            session_id = "sess-steer-compact",
        })
        agent.project_loaded = true

        -- 先完成第 1 轮带图对话
        fake_llm.response_handler = function() return "首轮完成" end
        local run1 = require("agent.run"):new()
        run1.id = "run-1"
        run1.owner = owner
        run1.assistant = { id = "a-1" }
        assert.are.equal("首轮完成", assert(agent:chat("首轮图", function() end, run1, nil, old_atts)))

        -- 第 2 轮带图提问 -> 调工具 1（上报高 usage 触线）-> 注入插话 -> 第 1 次轮中压缩 -> 调工具 2 -> 第 2 次轮中压缩 -> 最终回复
        local run2 = require("agent.run"):new()
        run2.id = "run-2"
        run2.owner = owner
        run2.assistant = { id = "a-2" }
        local steer_enqueued = false
        local main_step = 0
        local inspected_after_compact_inputs = {}
        fake_llm.response_handler = function(_, input)
            -- 任何发往模型的消息都不能携带 `_` 开头内部字段
            for _, item in ipairs(input) do
                for key in pairs(item) do
                    assert.is_false(type(key) == "string" and key:sub(1, 1) == "_", "LLM 输入泄露内部字段: " .. tostring(key))
                end
            end
            local last_item = input[#input]
            if type(last_item) == "table" and last_item.role == "user"
                and type(last_item.content) == "string"
                and last_item.content:sub(1, 22) ~= "<conversation_summary>"
                and last_item.content:find("用户目标与要求", 1, true) then
                return VALID_SUMMARY
            end
            main_step = main_step + 1
            if main_step == 1 then
                if not steer_enqueued then
                    steer_enqueued = true
                    run2:enqueue_steer({ id = "st-1", text = "顺便检查右上角图标" })
                end
                local call = { type = "function_call", call_id = "c1", name = "dummy", arguments = "{}" }
                return "", nil, {
                    output = { call },
                    calls = { call },
                    usage = { input_tokens = 18000 },
                }
            elseif main_step == 2 then
                inspected_after_compact_inputs[#inspected_after_compact_inputs + 1] = table.deep_copy(input)
                local call = { type = "function_call", call_id = "c2", name = "dummy", arguments = "{}" }
                return "", nil, {
                    output = { call },
                    calls = { call },
                    usage = { input_tokens = 18000 },
                }
            else
                inspected_after_compact_inputs[#inspected_after_compact_inputs + 1] = table.deep_copy(input)
                return "两轮压缩后依然看得到本轮截图"
            end
        end

        local reply2 = assert(agent:chat("看这张本轮图", function() end, run2, nil, cur_atts))
        assert.are.equal("两轮压缩后依然看得到本轮截图", reply2)
        assert.are.equal(1, #committed_steers)
        assert.are.equal(2, #inspected_after_compact_inputs)

        -- 检查两次轮中压缩后的模型输入：均保留第 2 轮原图与插话，同时第 1 轮旧图已被压为文字占位
        for idx, captured in ipairs(inspected_after_compact_inputs) do
            local saw_cur_image = false
            local saw_steer = false
            local saw_old_compacted = false
            for _, item in ipairs(captured) do
                if item.role == "user" then
                    if type(item.content) == "string" and item.content:find("顺便检查右上角图标", 1, true) then
                        saw_steer = true
                    elseif type(item.content) == "table" then
                        local has_img = false
                        local joined = ""
                        for _, part in ipairs(item.content) do
                            if part.type == "input_image" then has_img = true end
                            if part.type == "input_text" then joined = joined .. (part.text or "") end
                        end
                        if joined:find("看这张本轮图", 1, true) then
                            assert.is_true(has_img, "第 " .. idx .. " 次压缩后本轮截图被误转文字")
                            saw_cur_image = true
                        elseif joined:find("首轮图", 1, true) then
                            assert.is_false(has_img, "更早轮次旧图应当在压缩后转为文字占位")
                            assert.truthy(joined:find("上下文压缩后已省略图像", 1, true))
                            saw_old_compacted = true
                        end
                    end
                end
            end
            assert.is_true(saw_cur_image, "第 " .. idx .. " 次压缩后未保留当前轮截图")
            assert.is_true(saw_steer, "第 " .. idx .. " 次压缩后未保留当前轮插话")
            assert.is_true(saw_old_compacted, "第 " .. idx .. " 次压缩未将第 1 轮旧图转为文字占位")
        end

        -- 检查所有落库 compaction.context 与 response.items 均不含任何 `_` 开头字段
        local comp_count = 0
        for _, rec in ipairs(recorded) do
            local items = rec.kind == "compaction" and rec.payload.context
                or (rec.payload and rec.payload.items)
            if rec.kind == "compaction" then comp_count = comp_count + 1 end
            if type(items) == "table" then
                for _, item in ipairs(items) do
                    for key in pairs(item) do
                        assert.is_false(type(key) == "string" and key:sub(1, 1) == "_",
                            "落库记录泄露内部字段: " .. tostring(key))
                    end
                end
            end
        end
        assert.is_true(comp_count >= 2, "预期至少触发 2 次轮中压缩")
    end)

    it("运行中插话携带附件显式报错拒绝，纯文本模型发送图片拒绝", function()
        local p1 = write_att(string.rep("f", 32) .. "-pic.png", PNG_BYTES)
        local Session = require("agent.session")
        local fake_app = {
            identity = { user_id = "u1", username = "alice" },
            pending_runs = {},
            model_provider = {
                revision = "r1",
                schema_version = 2,
                default_model_id = "p1/text-only",
                permission_model_id = "",
                providers = {
                    {
                        id = "p1",
                        name = "默认供应商",
                        api_mode = "openai_responses",
                        base_url = "http://localhost",
                        api_key = "k",
                        reasoning_efforts = {},
                        models = {
                            { id = "text-only", name = "TextOnly", image_input = false, context_window = 64000 },
                        },
                    },
                },
            },
            publish = function() end,
        }
        local sess = Session:new(fake_app, "p1/text-only", "sess-1", "demo")
        sess.project_id = "project/" .. string.rep("b", 32)
        -- 1. 运行中插话带附件显式拒绝
        sess.run = {
            id = "run-1",
            cancelled = false,
            finalizing = false,
            pending_question = nil,
            pending_steers = {},
        }
        local steer_res = sess:send_message({ text = "插话", attachment_paths = { p1 } })
        assert.are.equal(error_code.invalid_param, steer_res.ret)
        assert.matches("插话暂不支持", steer_res.error.message)

        -- 2. 非运行中用纯文本模型发图显式拒绝
        sess.run = nil
        sess.agent = { set_llm = function() end }
        sess.provider_revision = "r1"
        local prev_projects = package.loaded["agent.projects"]
        package.loaded["agent.projects"] = {
            cloud = function() return project_root, { id = sess.project_id, storage_key = string.rep("b", 32) } end,
        }
        local ok_send, res_send = pcall(sess.send_message, sess, { text = "", attachment_paths = { p1 } })
        package.loaded["agent.projects"] = prev_projects
        assert.is_true(ok_send)
        assert.are.equal(error_code.invalid_param, res_send.ret)
        assert.matches("不支持图片输入", res_send.error.message)
    end)
end)
