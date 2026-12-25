local luassert = require("luassert")
local lfs = require("lfs")
local cjson = require("cjson")
local crypto = require("helper.crypto")
local process_runner = require("helper.process_runner")
local Scope = require("testkit.modules")
local MediaVideo = require("agent.media_video")
local MediaImage = require("agent.media_image")
local VideoSlice = require("deploy.project.video_slice")
local InspectVideo = require("agent.tools.buildin.inspect_video")

local LAUNCHER = "/opt/skynet/server/platform_sdk/bin/process_launcher"
local SANDBOX = "/usr/local/libexec/workspace-sandbox"

local function write_bytes(path, content)
    local f = assert(io.open(path, "wb"))
    assert(f:write(content))
    assert(f:close())
end

local function rm_rf(path)
    if type(path) ~= "string" or path == "" then return end
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                rm_rf(path .. "/" .. entry)
            end
        end
        pcall(lfs.rmdir, path)
    else
        pcall(os.remove, path)
    end
end

local function make_webm_header(doctype)
    -- 构造典型 EBML 头部，使 DocType 落在第 24 字节之后（验证 64 字节嗅探窗口）。
    local ebml_ver = "\066\134\129\001" .. "\066\247\129\001" .. "\066\242\129\004" .. "\066\243\129\008"
    local dt = "\066\130" .. string.char(0x80 | #doctype) .. doctype
    return "\026\069\223\163\159" .. ebml_ver .. dt .. "\066\135\129\004"
end

local function generate_test_video(output_path, format)
    local argv
    if format == "webm" then
        argv = {
            "-y",
            "-v", "error",
            "-f", "lavfi",
            "-i", "testsrc2=size=640x360:rate=5:duration=2",
            "-c:v", "libvpx",
            "-b:v", "200k",
            output_path,
        }
    else
        argv = {
            "-y",
            "-v", "error",
            "-f", "lavfi",
            "-i", "testsrc2=size=1280x720:rate=10:duration=3",
            "-pix_fmt", "yuv420p",
            "-c:v", "mpeg4",
            output_path,
        }
    end
    local ok, _, stderr, exit_code = process_runner.exec_binary("/usr/bin/ffmpeg", argv, { timeout_ms = 15000 })
    luassert.is_true(ok, "ffmpeg 生成测试视频失败: " .. tostring(stderr))
    luassert.are.equal(0, exit_code, "ffmpeg 退出码非零: " .. tostring(stderr))
end

describe("agent.media_video 与通用 inspect_video 抽帧管线", function()
    local tmp_root
    local project_root
    local outside_root

    before_each(function()
        tmp_root = "/tmp/skynet-media-video-" .. crypto.random_hex(6)
        project_root = tmp_root .. "/proj"
        outside_root = tmp_root .. "/outside"
        assert(lfs.mkdir(tmp_root))
        assert(lfs.mkdir(project_root))
        assert(lfs.mkdir(project_root .. "/videos"))
        assert(lfs.mkdir(outside_root))
    end)

    after_each(function()
        rm_rf(tmp_root)
    end)

    it("严格识别 MP4/MOV/WebM 魔数并拒绝 MKV/AVIF/HEIC/M4A/伪造扩展名", function()
        local mp4 = string.pack(">I4", 20) .. "ftypisom\0\0\2\0isommp41"
        local m1, k1 = MediaVideo.sniff_head(mp4)
        luassert.are.equal("video/mp4", m1)
        luassert.are.equal("video", k1)

        local mov = string.pack(">I4", 20) .. "ftypqt  \0\0\2\0qt  "
        local m2, k2 = MediaVideo.sniff_head(mov)
        luassert.are.equal("video/quicktime", m2)
        luassert.are.equal("video", k2)

        local webm = make_webm_header("webm")
        luassert.is_true(#webm > 24)
        local m3, k3 = MediaVideo.sniff_head(webm)
        luassert.are.equal("video/webm", m3)
        luassert.are.equal("video", k3)

        -- 拒绝普通 MKV、AVIF、HEIC、M4A、文本与 PNG
        local _, mkv_k = MediaVideo.sniff_head(make_webm_header("matroska"))
        luassert.are.equal("file", mkv_k)
        local _, avif_k = MediaVideo.sniff_head(string.pack(">I4", 24) .. "ftypavif\0\0\0\0mif1isom")
        luassert.are.equal("file", avif_k)
        local _, heic_k = MediaVideo.sniff_head(string.pack(">I4", 20) .. "ftypheic\0\0\0\0mif1")
        luassert.are.equal("file", heic_k)
        local _, m4a_k = MediaVideo.sniff_head(string.pack(">I4", 20) .. "ftypM4A \0\0\0\0isom")
        luassert.are.equal("file", m4a_k)
        local _, txt_k = MediaVideo.sniff_head("fake mp4 content not a real video")
        luassert.are.equal("file", txt_k)
    end)

    it("严格校验 inspect_video 参数：拒绝负数、倒置时间段、超限 max_frames 与非法 fps", function()
        local p1, e1 = MediaVideo.validate_slice_args({ path = "demo.mp4" })
        luassert.is_nil(e1)
        luassert.are.equal("metadata", p1.action)

        local p2, e2 = MediaVideo.validate_slice_args({ path = "demo.mp4", start_seconds = 1, end_seconds = 5 })
        luassert.is_nil(e2)
        luassert.are.equal("frames", p2.action)
        luassert.are.equal(4, p2.max_frames)

        local _, err_neg = MediaVideo.validate_slice_args({ path = "demo.mp4", start_seconds = -1 })
        luassert.is_truthy(err_neg)

        local _, err_inv = MediaVideo.validate_slice_args({ path = "demo.mp4", start_seconds = 5, end_seconds = 3 })
        luassert.is_truthy(err_inv)

        local _, err_eq = MediaVideo.validate_slice_args({ path = "demo.mp4", start_seconds = 2, end_seconds = 2 })
        luassert.is_truthy(err_eq)

        local _, err_max = MediaVideo.validate_slice_args({ path = "demo.mp4", action = "frames", max_frames = 9 })
        luassert.is_truthy(err_max)

        local _, err_float = MediaVideo.validate_slice_args({ path = "demo.mp4", action = "frames", max_frames = 2.5 })
        luassert.is_truthy(err_float)

        local _, err_fps = MediaVideo.validate_slice_args({ path = "demo.mp4", action = "frames", fps = 0 })
        luassert.is_truthy(err_fps)

        local _, err_fps_hi = MediaVideo.validate_slice_args({ path = "demo.mp4", action = "frames", fps = 10 })
        luassert.is_truthy(err_fps_hi)

        local _, err_act = MediaVideo.validate_slice_args({ path = "demo.mp4", action = "audio" })
        luassert.is_truthy(err_act)
    end)

    it("真实 ffprobe/ffmpeg 探元、抽帧直写 .skynet-attachments/、绕开 2 MiB 上限并走统一图片水合与压缩降级", function()
        local video_path = project_root .. "/videos/demo.mp4"
        generate_test_video(video_path, "mp4")

        local slice_opts = {
            launcher = LAUNCHER,
            sandbox = lfs.attributes(SANDBOX, "mode") == "file" and SANDBOX or nil,
            watch_stdin = false,
        }

        -- 1. 元信息探测
        local meta = VideoSlice.run(project_root, { path = "videos/demo.mp4", action = "metadata" }, slice_opts)
        luassert.is_true(meta.ok, tostring(meta.error))
        luassert.are.equal("metadata", meta.action)
        luassert.are.equal("video/mp4", meta.mime_type)
        luassert.are.equal(1280, meta.width)
        luassert.are.equal(720, meta.height)
        luassert.is_true(meta.duration_seconds >= 2.5 and meta.duration_seconds <= 3.5)
        luassert.is_false(meta.has_audio)

        -- 2. inspect_video 抽帧执行（长边 1280 -> 缩放至 <= 1024）
        local fake_runtime = {
            root = "/workspace",
            project_root = project_root,
            config = { workspace_root = tmp_root },
            video_slice = function(_, task)
                return VideoSlice.run(project_root, task, slice_opts)
            end,
        }
        local action = {
            args = { path = "videos/demo.mp4", action = "frames", start_seconds = 0.2, end_seconds = 2.8, max_frames = 4 },
            workspace = "/workspace",
        }
        InspectVideo.prepare(action)
        luassert.is_false(action.needs_permission)
        luassert.is_true(InspectVideo.supports_parallel)

        local record = {}
        local res = InspectVideo.execute(action, fake_runtime, {}, record)
        luassert.is_true(res.ok, tostring(res.error))
        luassert.are.equal("frames", res.action)
        luassert.are.equal("completed", record.status)
        luassert.is_true(#res.frames >= 1 and #res.frames <= 4)
        luassert.are.same(res.image_paths, record.image_paths)

        -- 校验 stdout JSON 远小于 2 MiB 通道上限且零 Base64
        local stdout_json = cjson.encode(res)
        luassert.is_true(#stdout_json < 8192)
        luassert.is_nil(stdout_json:find("data:image/", 1, true))

        -- 校验每帧落盘在 .skynet-attachments/video-<16hex>-... 且长边 <= 1024px
        for _, frame in ipairs(res.frames) do
            luassert.matches("^%.skynet%-attachments/video%-%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%-%d+_t[%d%.]+s%.jpg$",
                frame.path)
            luassert.is_true(MediaImage.is_immutable_snapshot_path(frame.path))
            luassert.is_true(frame.width <= 1024 and frame.height <= 1024)
            luassert.are.equal("file", lfs.attributes(project_root .. "/" .. frame.path, "mode"))
        end

        -- 3. 统一图片水合 + 压缩降级 + 持久化零 Base64
        local ctx_item = MediaImage.build_tool_output_item(project_root, "call_vid_1", res, { run_id = "run_1" })
        luassert.is_true(type(ctx_item.output) == "table")
        luassert.is_true(ctx_item._image_bytes > 0)
        luassert.is_true(MediaImage.has_inline_image(ctx_item))
        -- 包含带时间戳的文本标签
        local has_ts_label = false
        for _, part in ipairs(ctx_item.output) do
            if type(part) == "table" and part.type == "input_text" and part.text:find("视频关键帧 #1 @", 1, true) then
                has_ts_label = true
            end
        end
        luassert.is_true(has_ts_label)

        -- 持久化剥离后零 Base64
        local stripped = MediaImage.strip_context_item(ctx_item)
        local stripped_json = cjson.encode(stripped)
        luassert.is_nil(stripped_json:find("data:image/", 1, true))
        luassert.are.same(res.image_paths, stripped.image_paths)

        -- 压缩降级为纯文本时间段占位
        local compacted = MediaImage.compact_tool_output_item(ctx_item)
        luassert.is_false(MediaImage.has_inline_image(compacted))
        luassert.are.equal(0, compacted._image_bytes)
        luassert.is_true(type(compacted.output) == "string")
        luassert.is_truthy(compacted.output:find("历史视频关键帧", 1, true))

        -- 4. 拒绝伪造扩展名、符号链接、目录穿越与越界 start_seconds
        write_bytes(project_root .. "/videos/fake.mp4", "this is plain text pretending to be mp4")
        local fake_res = VideoSlice.run(project_root, { path = "videos/fake.mp4", action = "metadata" }, slice_opts)
        luassert.is_false(fake_res.ok)
        luassert.matches("受支持的视频格式", fake_res.error)

        local outside_vid = outside_root .. "/secret.mp4"
        generate_test_video(outside_vid, "mp4")
        assert(lfs.link(outside_vid, project_root .. "/videos/link.mp4", true))
        local sym_res = VideoSlice.run(project_root, { path = "videos/link.mp4", action = "metadata" }, slice_opts)
        luassert.is_false(sym_res.ok)
        luassert.matches("符号链接", sym_res.error)

        local trav_res = VideoSlice.run(project_root, { path = "../outside/secret.mp4", action = "metadata" }, slice_opts)
        luassert.is_false(trav_res.ok)
        luassert.matches("超出当前项目", trav_res.error)

        local oob_res = VideoSlice.run(project_root, {
            path = "videos/demo.mp4", action = "frames", start_seconds = 99
        }, slice_opts)
        luassert.is_false(oob_res.ok)
        luassert.matches("超出视频总时长", oob_res.error)
    end)

    it("聊天视频附件：FilesHttp 识别 MP4/WebM、限制单条最多 1 个视频且零视频字节入库", function()
        local scope = Scope.new({
            skynet = { now = function() return 100 end },
            log = { info = function() end, failure = function() end },
            ["agent.files_http"] = false,
        })
        local ok_test, err = pcall(function()
            local FilesHttp = require("agent.files_http")
            assert(lfs.mkdir(project_root .. "/.skynet-attachments"))
            local mp4_rel = ".skynet-attachments/" .. string.rep("1", 32) .. "-demo.mp4"
            local webm_rel = ".skynet-attachments/" .. string.rep("2", 32) .. "-clip.webm"
            write_bytes(project_root .. "/" .. mp4_rel,
                string.pack(">I4", 20) .. "ftypisom\0\0\2\0isommp41" .. string.rep("V", 64))
            write_bytes(project_root .. "/" .. webm_rel, make_webm_header("webm") .. string.rep("W", 64))

            local atts, img_cnt, vid_cnt = FilesHttp.inspect_chat_attachments(project_root, { mp4_rel })
            luassert.is_table(atts)
            luassert.are.equal(0, img_cnt)
            luassert.are.equal(1, vid_cnt)
            luassert.are.equal("video", atts[1].kind)
            luassert.are.equal("video/mp4", atts[1].mime_type)
            luassert.are.equal("demo.mp4", atts[1].name)

            local atts_w, _, vid_cnt_w = FilesHttp.inspect_chat_attachments(project_root, { webm_rel })
            luassert.is_table(atts_w)
            luassert.are.equal(1, vid_cnt_w)
            luassert.are.equal("video", atts_w[1].kind)
            luassert.are.equal("video/webm", atts_w[1].mime_type)

            -- 超过 1 个视频附件直接拒绝
            local dup_atts, dup_err = FilesHttp.inspect_chat_attachments(project_root, { mp4_rel, webm_rel })
            luassert.is_nil(dup_atts)
            luassert.matches("最多附带 1 个视频", dup_err)

            -- 用户消息仅含文本元数据与 inspect_video 提示，零视频字节
            local user_msg = FilesHttp.build_user_message(project_root, "看看这段录屏", atts)
            luassert.are.equal(0, user_msg._image_bytes)
            local encoded_user = cjson.encode(FilesHttp.strip_for_persistence(user_msg))
            luassert.is_nil(encoded_user:find("data:video/", 1, true))
            luassert.is_truthy(user_msg.content[2].text:find("inspect_video", 1, true))
            luassert.are.equal("视频：demo.mp4", FilesHttp.summarize_attachments_text("", atts))
        end)
        scope:restore()
        assert(ok_test, err)
    end)
end)
