local luassert = require("luassert")
local lfs = require("lfs")
local cjson = require("cjson")
local crypto = require("helper.crypto")
local Scope = require("testkit.modules")
local MediaImage = require("agent.media_image")
local Readonly = require("deploy.project.readonly")
local ReadFile = require("agent.tools.buildin.read_file")

local function make_png(w, h, marker)
    return "\137PNG\r\n\026\n"
        .. string.pack(">I4", 13)
        .. "IHDR"
        .. string.pack(">I4I4", w, h)
        .. "\8\6\0\0\0"
        .. (marker or "v1")
end

local function make_gif(w, h)
    return "GIF89a" .. string.pack("<I2I2", w, h) .. "\0\0\0;"
end

local function make_jpeg(w, h)
    return "\255\216\255\224\0\16JFIF\0\1\1\0\0\1\0\1\0\0"
        .. "\255\192\0\11\8" .. string.pack(">I2I2", h, w) .. "\1\1\17\0"
        .. "\255\217"
end

local function make_webp_vp8x(w, h)
    local wm1, hm1 = w - 1, h - 1
    local payload = "VP8X"
        .. string.pack("<I4", 10)
        .. "\0\0\0\0"
        .. string.char(wm1 & 0xFF, (wm1 >> 8) & 0xFF, (wm1 >> 16) & 0xFF)
        .. string.char(hm1 & 0xFF, (hm1 >> 8) & 0xFF, (hm1 >> 16) & 0xFF)
    return "RIFF" .. string.pack("<I4", 4 + #payload) .. "WEBP" .. payload
end

local function write_bytes(path, content)
    local f = assert(io.open(path, "wb"))
    assert(f:write(content))
    assert(f:close())
end

local function rm_rf(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".." then
                rm_rf(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

describe("agent.media_image 与 read_file 读图管线", function()
    local tmp_root
    local project_root
    local extra_root

    before_each(function()
        tmp_root = "/tmp/skynet-media-image-" .. crypto.random_hex(6)
        project_root = tmp_root .. "/proj"
        extra_root = tmp_root .. "/ref"
        assert(lfs.mkdir(tmp_root))
        assert(lfs.mkdir(project_root))
        assert(lfs.mkdir(project_root .. "/design"))
        assert(lfs.mkdir(extra_root))
    end)

    after_each(function()
        rm_rf(tmp_root)
    end)

    it("正确识别 PNG/JPEG/WebP/GIF 魔数与宽高，并拒绝 SVG 与普通二进制", function()
        local png = make_png(320, 180)
        local mime, kind = MediaImage.sniff_head(png)
        luassert.are.equal("image/png", mime)
        luassert.are.equal("image", kind)
        local pw, ph = MediaImage.parse_dimensions(png, mime)
        luassert.are.equal(320, pw)
        luassert.are.equal(180, ph)

        local jpg = make_jpeg(640, 480)
        local jmime, jkind = MediaImage.sniff_head(jpg)
        luassert.are.equal("image/jpeg", jmime)
        luassert.are.equal("image", jkind)
        local jw, jh = MediaImage.parse_dimensions(jpg, jmime)
        luassert.are.equal(640, jw)
        luassert.are.equal(480, jh)

        local webp = make_webp_vp8x(800, 600)
        local wmime, wkind = MediaImage.sniff_head(webp)
        luassert.are.equal("image/webp", wmime)
        luassert.are.equal("image", wkind)
        local ww, wh = MediaImage.parse_dimensions(webp, wmime)
        luassert.are.equal(800, ww)
        luassert.are.equal(600, wh)

        local gif = make_gif(120, 90)
        local gmime, gkind = MediaImage.sniff_head(gif)
        luassert.are.equal("image/gif", gmime)
        luassert.are.equal("image", gkind)
        local gw, gh = MediaImage.parse_dimensions(gif, gmime)
        luassert.are.equal(120, gw)
        luassert.are.equal(90, gh)

        local svg_mime, svg_kind = MediaImage.sniff_head("<svg xmlns='http://www.w3.org/2000/svg'></svg>")
        luassert.are.equal("application/octet-stream", svg_mime)
        luassert.are.equal("file", svg_kind)
    end)

    it("read_file 读取项目图片生成不可变副本，原图覆写后历史水合仍保留第一版内容", function()
        local v1 = make_png(200, 100, "VERSION-ONE")
        local v2 = make_png(400, 300, "VERSION-TWO-OVERWRITTEN")
        write_bytes(project_root .. "/design/mockup.png", v1)

        local fake_runtime = {
            root = "/workspace",
            project_root = project_root,
            config = { workspace_root = tmp_root },
            read_only_tool = function(_, task)
                return Readonly.read_file(project_root, task, { extra_roots = { extra_root } })
            end,
        }
        local action = { args = { path = "design/mockup.png" }, workspace = "/workspace" }
        ReadFile.prepare(action)
        luassert.is_false(action.needs_permission)
        luassert.is_true(ReadFile.supports_parallel)

        local record = {}
        local res = ReadFile.execute(action, fake_runtime, {}, record)
        luassert.is_true(res.ok)
        luassert.are.equal("image", res.kind)
        luassert.are.equal("design/mockup.png", res.source_path)
        luassert.matches("^%.skynet%-attachments/read%-%x+%-mockup%.png$", res.path)
        luassert.are.same({ res.path }, res.image_paths)
        luassert.are.same({ res.path }, record.image_paths)
        luassert.are.equal(200, res.width)
        luassert.are.equal(100, res.height)
        luassert.are.equal("completed", record.status)

        -- 检查落库结果零 Base64
        local persisted_res = MediaImage.strip_result_for_persistence(res)
        local persisted_json = cjson.encode(persisted_res)
        luassert.is_nil(persisted_json:find("data:image/", 1, true))
        luassert.is_nil(persisted_json:find("image_base64", 1, true))

        -- 覆写原设计稿为第二版内容
        write_bytes(project_root .. "/design/mockup.png", v2)

        -- 模拟重启后从持久化的无 Base64 上下文条目恢复
        local saved_item = MediaImage.build_tool_output_item(nil, "call-1", persisted_res, { skip_hydrate = true })
        luassert.is_string(saved_item.output)
        luassert.is_nil(saved_item.output:find("data:image/", 1, true))

        local hydrated = MediaImage.hydrate_context_item(project_root, saved_item)
        luassert.are.equal("table", type(hydrated.output))
        luassert.are.equal("input_image", hydrated.output[2].type)
        luassert.are.equal("data:image/png;base64," .. crypto.base64_encode(v1), hydrated.output[2].image_url)
        luassert.are.equal(#v1, hydrated._image_bytes)

        -- 二次读取已是不可变副本的路径时直接复用，不重复生成新文件
        local reread_record = {}
        local reread = ReadFile.execute({ args = { path = res.path }, workspace = "/workspace" }, fake_runtime, {},
            reread_record)
        luassert.is_true(reread.ok)
        luassert.are.equal(res.path, reread.path)

        -- 副本文件被删除后重启水合平稳降级为文字占位不报错
        os.remove(project_root .. "/" .. res.path)
        local missing = MediaImage.hydrate_context_item(project_root, saved_item)
        luassert.is_false(MediaImage.has_inline_image(missing))
        luassert.matches("已移除", type(missing.output) == "string" and missing.output or cjson.encode(missing.output))
    end)

    it("拒绝超过 2 MiB 的图片、普通二进制文件以及只读参考目录中的图片", function()
        -- 超 2 MiB 图片
        local big_png = make_png(100, 100, string.rep("A", 2 * 1024 * 1024 + 64))
        write_bytes(project_root .. "/design/huge.png", big_png)
        local r_big = Readonly.read_file(project_root, { path = "design/huge.png" })
        luassert.is_false(r_big.ok)
        luassert.matches("2 MiB", r_big.error)

        -- 普通二进制文件
        write_bytes(project_root .. "/design/raw.bin", "\0\1\2\3\4\5\6\7\8\9")
        local r_bin = Readonly.read_file(project_root, { path = "design/raw.bin" })
        luassert.is_false(r_bin.ok)
        luassert.matches("二进制", r_bin.error)

        -- 只读参考目录里的图片拒绝直读
        write_bytes(extra_root .. "/icon.png", make_png(16, 16))
        local r_ref = Readonly.read_file(project_root, { path = extra_root .. "/icon.png" },
            { extra_roots = { extra_root } })
        luassert.is_false(r_ref.ok)
        luassert.matches("只读参考目录", r_ref.error)
    end)

    it("上下文压缩计入工具图片预算、保留本轮工具图、降级旧轮工具图且落库零 Base64", function()
        local scope = Scope.new({
            skynet = { now = function() return 100 end },
            log = { info = function() end, failure = function() end },
        })
        local ok, err = pcall(function()
            local Compaction = require("agent.compaction")
            local v1 = make_png(64, 64, "RUN-1-IMG")
            local v2 = make_png(64, 64, "RUN-2-IMG")
            local s1 = assert(MediaImage.save_bytes_snapshot(project_root, tmp_root, "read", "old.png", v1))
            local s2 = assert(MediaImage.save_bytes_snapshot(project_root, tmp_root, "read", "cur.png", v2))

            local old_item = MediaImage.build_tool_output_item(project_root, "c1", {
                ok = true, kind = "image", path = s1.path, image_paths = { s1.path },
            }, { run_id = "run-1" })
            local cur_item = MediaImage.build_tool_output_item(project_root, "c2", {
                ok = true, kind = "image", path = s2.path, image_paths = { s2.path },
            }, { run_id = "run-2" })

            luassert.are.equal(#v1 + #v2, Compaction.estimate_context_image_bytes({ old_item, cur_item }))

            -- 模拟压缩降级旧轮工具输出，并校验 strip_context_item 彻底零 Base64
            local compacted_old = MediaImage.compact_tool_output_item(old_item)
            luassert.is_false(MediaImage.has_inline_image(compacted_old))
            luassert.is_true(compacted_old.images_compacted)
            luassert.are.equal(0, Compaction.estimate_item_image_bytes(compacted_old))

            local saved = Compaction.saved_context({
                { role = "system", source = "app", content = "sys" },
                compacted_old,
                cur_item,
            })
            local encoded = cjson.encode(saved)
            luassert.is_nil(encoded:find("data:image/", 1, true))
            luassert.is_nil(encoded:find("base64", 1, true))

            -- 恢复后：compacted_old 保持占位，cur_item 从不可变副本还原原图
            local restored_old = MediaImage.hydrate_context_item(project_root, saved[1])
            local restored_cur = MediaImage.hydrate_context_item(project_root, saved[2])
            luassert.is_false(MediaImage.has_inline_image(restored_old))
            luassert.is_true(MediaImage.has_inline_image(restored_cur))
            luassert.are.equal("data:image/png;base64," .. crypto.base64_encode(v2), restored_cur.output[2].image_url)
        end)
        scope:restore()
        assert(ok, err)
    end)

    it("切换到纯文本模型时自动剥离 image_paths 并将工具图片降级为纯文本占位", function()
        local scope = Scope.new({
            skynet = { now = function() return 100 end },
            log = { info = function() end, failure = function() end },
            ["agent.llm.openai.client"] = {},
            ["agent.llm.adapters.openai_responses"] = false,
        })
        local ok, err = pcall(function()
            local Adapter = require("agent.llm.adapters.openai_responses")
            local v1 = make_png(32, 32, "TEXT-ONLY")
            local s1 = assert(MediaImage.save_bytes_snapshot(project_root, tmp_root, "read", "shot.png", v1))
            local tool_item = MediaImage.build_tool_output_item(project_root, "c-img", {
                ok = true, kind = "image", path = s1.path, image_paths = { s1.path },
            }, { run_id = "run-1" })

            local sent_input
            local fake_client = {
                create_response = function(_, input, _, on_event)
                    sent_input = input
                    on_event({ type = "response.output_text.delta", delta = "ok", output_index = 0, content_index = 0 })
                    on_event({
                        type = "response.completed",
                        response = { id = "r1", status = "completed", output = {} },
                    })
                    return 200, nil
                end,
            }

            local reply, stream_err = Adapter.stream(fake_client, { tool_item }, function() end, { cancelled = false },
                nil, nil, false)
            luassert.is_nil(stream_err)
            luassert.are.equal("ok", reply)
            luassert.is_nil(sent_input[1].image_paths)
            luassert.is_nil(sent_input[1]._image_bytes)
            luassert.is_false(MediaImage.has_inline_image(sent_input[1]))
        end)
        scope:restore()
        assert(ok, err)
    end)
end)
