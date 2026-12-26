local StoreMeta = require("platform.store_meta")

local function make_png(width, height, extra_chunks)
    local ihdr_body = string.pack(">I4I4", width, height) .. string.rep("\0", 5)
    local base = "\137PNG\r\n\26\n" .. string.pack(">I4", 13) .. "IHDR" .. ihdr_body
    if not extra_chunks then
        return base
    end
    local parts = { base, string.rep("\0", 4) } -- 4 字节 IHDR CRC 占位
    for _, chunk in ipairs(extra_chunks) do
        local body = chunk.body or ""
        parts[#parts + 1] = string.pack(">I4", #body) .. chunk.type .. body .. string.rep("\0", 4)
    end
    return table.concat(parts)
end

local function make_webp_vp8(width, height)
    return "RIFF"
        .. string.pack("<I4", 22)
        .. "WEBP"
        .. "VP8 "
        .. string.pack("<I4", 10)
        .. string.char(0x00, 0x00, 0x00, 0x9D, 0x01, 0x2A)
        .. string.pack("<I2I2", width, height)
end

local function make_webp_vp8l(width, height)
    local bits = ((width - 1) & 0x3FFF) | (((height - 1) & 0x3FFF) << 14)
    return "RIFF"
        .. string.pack("<I4", 22)
        .. "WEBP"
        .. "VP8L"
        .. string.pack("<I4", 5)
        .. string.char(0x2F)
        .. string.pack("<I4", bits)
        .. string.rep("\0", 5)
end

local function make_webp_vp8x(width, height, flags)
    local w = width - 1
    local h = height - 1
    return "RIFF"
        .. string.pack("<I4", 22)
        .. "WEBP"
        .. "VP8X"
        .. string.pack("<I4", 10)
        .. string.char(flags or 0, 0, 0, 0)
        .. string.char(w & 0xFF, (w >> 8) & 0xFF, (w >> 16) & 0xFF)
        .. string.char(h & 0xFF, (h >> 8) & 0xFF, (h >> 16) & 0xFF)
end

local function make_jpeg(width, height, marker)
    return string.char(0xFF, 0xD8)
        .. string.char(0xFF, 0xE0)
        .. string.pack(">I2", 6)
        .. "JFIF"
        .. string.char(0xFF, marker or 0xC0)
        .. string.pack(">I2BI2I2B", 11, 8, height, width, 3)
        .. string.rep("\0", 3)
        .. string.char(0xFF, 0xD9)
end

describe("platform.store_meta 上架展示资料与图片魔数校验", function()
    it("解析真实 PNG、WebP（VP8/VP8L/VP8X）与 JPEG 尺寸，并拒绝动图与伪装文件", function()
        local png = assert(StoreMeta.inspect_image(make_png(512, 512)))
        assert.are.same({ format = "png", mime = "image/png", width = 512, height = 512 }, png)

        local vp8 = assert(StoreMeta.inspect_image(make_webp_vp8(1080, 720)))
        assert.are.same({ format = "webp", mime = "image/webp", width = 1080, height = 720 }, vp8)

        local vp8l = assert(StoreMeta.inspect_image(make_webp_vp8l(256, 256)))
        assert.are.same({ format = "webp", mime = "image/webp", width = 256, height = 256 }, vp8l)

        local vp8x = assert(StoreMeta.inspect_image(make_webp_vp8x(1280, 800, 0x10)))
        assert.are.same({ format = "webp", mime = "image/webp", width = 1280, height = 800 }, vp8x)

        local jpg = assert(StoreMeta.inspect_image(make_jpeg(1440, 900, 0xC2)))
        assert.are.same({ format = "jpeg", mime = "image/jpeg", width = 1440, height = 900 }, jpg)

        local anim, anim_err = StoreMeta.inspect_image(make_webp_vp8x(512, 512, 0x02))
        assert.is_nil(anim)
        assert.matches("动态 WebP", anim_err)

        local static_png_chunks = assert(StoreMeta.inspect_image(make_png(512, 512, {
            { type = "pHYs", body = string.rep("\0", 9) },
            { type = "IDAT", body = "data" },
        })))
        assert.are.same({ format = "png", mime = "image/png", width = 512, height = 512 }, static_png_chunks)

        local apng, apng_err = StoreMeta.inspect_image(make_png(512, 512, {
            { type = "acTL", body = string.pack(">I4I4", 2, 0) },
            { type = "IDAT", body = "data" },
        }))
        assert.is_nil(apng)
        assert.matches("APNG", apng_err)

        local svg, svg_err = StoreMeta.inspect_image("<svg xmlns='http://www.w3.org/2000/svg'></svg>")
        assert.is_nil(svg)
        assert.matches("不支持的图片格式", svg_err)
    end)

    it("校验图标必须为 256–1024 正方形 PNG/WebP 且体积不超过 512 KiB", function()
        assert.has_no.errors(function()
            StoreMeta.validate_icon_bytes(make_png(256, 256), "store/icon.png")
            StoreMeta.validate_icon_bytes(make_webp_vp8(1024, 1024), "store/icon.webp")
        end)
        assert.has.error(function()
            StoreMeta.validate_icon_bytes(make_jpeg(512, 512), "store/icon.jpg")
        end)
        assert.has.error(function()
            StoreMeta.validate_icon_bytes(make_png(512, 256), "store/icon.png")
        end)
        assert.has.error(function()
            StoreMeta.validate_icon_bytes(make_png(128, 128), "store/icon.png")
        end)
        assert.has.error(function()
            StoreMeta.validate_icon_bytes(make_png(2048, 2048), "store/icon.png")
        end)
        assert.has.error(function()
            StoreMeta.validate_icon_bytes(make_png(512, 512) .. string.rep("x", StoreMeta.ICON_MAX_BYTES),
                "store/icon.png")
        end)
    end)

    it("校验展示图格式、分辨率与宽高比范围（含横屏与竖屏）", function()
        assert.has_no.errors(function()
            StoreMeta.validate_screenshot_bytes(make_png(1280, 800), "store/screenshots/01.png")
            StoreMeta.validate_screenshot_bytes(make_jpeg(720, 1280), "store/screenshots/02.jpg")
            StoreMeta.validate_screenshot_bytes(make_webp_vp8(1080, 720), "store/screenshots/03.webp")
        end)
        assert.has.error(function()
            StoreMeta.validate_screenshot_bytes(make_png(400, 300), "store/screenshots/small.png")
        end)
        assert.has.error(function()
            StoreMeta.validate_screenshot_bytes(make_png(2400, 500), "store/screenshots/wide.png")
        end)
        assert.has.error(function()
            StoreMeta.validate_screenshot_bytes(make_png(500, 1400), "store/screenshots/tall.png")
        end)
    end)

    it("宽松模式允许测试槽暂缺展示资料，但仍拒绝非法字段与坏图；严格模式强卡 6 项齐备", function()
        local files = {
            ["store/icon.png"] = make_png(512, 512),
            ["store/screenshots/01.png"] = make_png(1280, 800),
            ["store/bad.png"] = "<svg></svg>",
        }
        local function reader(rel) return files[rel] end

        -- 测试槽宽松模式：无 store 字段正常放行
        local empty_out = StoreMeta.validate_manifest_store({ description = "测试" }, reader, { strict = false })
        assert.are.same({}, empty_out)

        -- 宽松模式下坏图仍直接拒绝
        assert.has.error(function()
            StoreMeta.validate_manifest_store({
                store = { icon = "store/bad.png" },
            }, reader, { strict = false })
        end)

        -- 严格模式拦截缺项并列出清晰缺失提示
        local ok_missing, err_missing = pcall(StoreMeta.validate_manifest_store, {
            description = "短",
            store = { category = "productivity" },
        }, reader, { strict = true })
        assert.is_false(ok_missing)
        assert.matches("一句话简介", err_missing)
        assert.matches("详细介绍", err_missing)
        assert.matches("版本更新说明", err_missing)
        assert.matches("应用图标", err_missing)
        assert.matches("应用展示图", err_missing)

        -- 完整 6 项在严格模式通过并规范输出字段
        local full = StoreMeta.validate_manifest_store({
            description = "轻量云端便签应用，支持多端同步。",
            store = {
                category = "productivity",
                introduction = "随时记录灵感与待办事项。\n\n支持标签检索与多端实时同步。",
                releaseNotes = "首次正式发布：支持新建、编辑与检索便签。",
                icon = "store/icon.png",
                screenshots = { "store/screenshots/01.png" },
            },
        }, reader, { strict = true })
        assert.are.equal("productivity", full.category)
        assert.are.equal("store/icon.png", full.icon)
        assert.are.same({ "store/screenshots/01.png" }, full.screenshots)
        assert.are.same({
            ["store/icon.png"] = true,
            ["store/screenshots/01.png"] = true,
        }, StoreMeta.declared_asset_paths(full))
    end)

    it("拒绝未知分类、未知 store 字段、重复展示图路径和越界路径", function()
        local files = { ["store/screenshots/01.png"] = make_png(1280, 800) }
        local function reader(rel) return files[rel] end

        assert.has.error(function()
            StoreMeta.validate_manifest_store({ store = { category = "games" } }, reader)
        end)
        assert.has.error(function()
            StoreMeta.validate_manifest_store({ store = { extraField = true } }, reader)
        end)
        assert.has.error(function()
            StoreMeta.validate_manifest_store({
                store = { screenshots = { "store/screenshots/01.png", "store/screenshots/01.png" } },
            }, reader)
        end)
        assert.has.error(function()
            StoreMeta.validate_manifest_store({
                store = { icon = "../etc/passwd" },
            }, reader)
        end)
        assert.is_false(StoreMeta.valid_store_path("ui/icon.png"))
        assert.is_false(StoreMeta.valid_store_path("store/../icon.png"))
        assert.is_true(StoreMeta.valid_store_path("store/icon.webp"))
    end)

    it("check_release_ready 拒绝非 table 错类型、含首尾换行的 description 及超长首尾空白", function()
        local nil_ok, nil_missing = StoreMeta.check_release_ready(nil)
        assert.is_true(nil_ok)
        assert.are.same({}, nil_missing)

        for _, bad_meta in ipairs({ false, "invalid", 123 }) do
            local ok, missing = StoreMeta.check_release_ready(bad_meta)
            assert.is_false(ok)
            assert.is_true(#missing >= 1)
        end

        local base = {
            description = "轻量云端便签应用，支持多端同步。",
            category = "productivity",
            introduction = "随时记录灵感与待办事项，支持标签检索与多端同步。",
            release_notes = "首次正式发布。",
            icon = "store/icon.png",
            screenshots = { "store/screenshots/01.png" },
        }
        assert.is_true(StoreMeta.check_release_ready(base))

        local nl_meta = {}
        for k, v in pairs(base) do nl_meta[k] = v end
        nl_meta.description = "\n合法一句话简介\n"
        local nl_ok, nl_missing = StoreMeta.check_release_ready(nl_meta)
        assert.is_false(nl_ok)
        assert.matches("一句话简介", nl_missing[1])

        local pad_meta = {}
        for k, v in pairs(base) do pad_meta[k] = v end
        pad_meta.description = string.rep(" ", 110) .. "合法一句话简介" .. string.rep(" ", 10)
        local pad_ok, pad_missing = StoreMeta.check_release_ready(pad_meta)
        assert.is_false(pad_ok)
        assert.matches("一句话简介", pad_missing[1])
    end)
end)
