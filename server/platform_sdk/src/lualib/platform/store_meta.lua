---子应用上架展示资料与图片素材共享校验模块（app_builder / app_center / skynet-app 共用单一真源）。
local M = {}

M.CATEGORY_LIST = {
    "productivity",
    "developer",
    "utilities",
    "media",
    "collaboration",
    "information",
    "lifestyle",
}

M.CATEGORIES = {}
for _, id in ipairs(M.CATEGORY_LIST) do
    M.CATEGORIES[id] = true
end

M.STORE_KEYS = {
    category = true,
    introduction = true,
    releaseNotes = true,
    icon = true,
    screenshots = true,
}

M.MIN_DESCRIPTION_CHARS = 4
M.MAX_DESCRIPTION_CHARS = 120
M.MIN_INTRODUCTION_CHARS = 10
M.MAX_INTRODUCTION_CHARS = 2000
M.MIN_RELEASE_NOTES_CHARS = 4
M.MAX_RELEASE_NOTES_CHARS = 500

M.ICON_MIN_PX = 256
M.ICON_MAX_PX = 1024
M.ICON_MAX_BYTES = 512 * 1024

M.SCREENSHOT_MIN_COUNT = 1
M.SCREENSHOT_MAX_COUNT = 5
M.SCREENSHOT_MAX_BYTES = 2 * 1024 * 1024
M.SCREENSHOT_MIN_SHORT_PX = 480
M.SCREENSHOT_MIN_LONG_PX = 640
M.SCREENSHOT_MAX_LONG_PX = 3840
M.SCREENSHOT_MIN_RATIO = 0.45
M.SCREENSHOT_MAX_RATIO = 2.2

local PNG_SIG = "\137PNG\r\n\26\n"

local JPEG_SOF_MARKERS = {
    [0xC0] = true,
    [0xC1] = true,
    [0xC2] = true,
    [0xC3] = true,
    [0xC5] = true,
    [0xC6] = true,
    [0xC7] = true,
    [0xC9] = true,
    [0xCA] = true,
    [0xCB] = true,
    [0xCD] = true,
    [0xCE] = true,
    [0xCF] = true,
}

---去除首尾空白，仅用于必填非空长度判定。
---@param value string
---@return string
local function trim(value)
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

---校验单行 UTF-8 文本（禁止任意控制字符）。
---@param value any
---@param min_chars integer
---@param max_chars integer
---@return boolean
function M.valid_single_line(value, min_chars, max_chars)
    if type(value) ~= "string" then return false end
    local len = utf8.len(value)
    return len ~= nil and len >= min_chars and len <= max_chars and not value:find("%c")
end

---校验多行 UTF-8 文本（允许 LF 换行，禁止 NUL 与其余控制字符）。
---@param value any
---@param min_chars integer
---@param max_chars integer
---@return boolean
function M.valid_multi_line(value, min_chars, max_chars)
    if type(value) ~= "string" then return false end
    local len = utf8.len(value)
    if not len or len < min_chars or len > max_chars then return false end
    if value:find("[%z\1-\8\11\12\14-\31\127]") then return false end
    return true
end

---校验应用分类是否在固定白名单内。
---@param value any
---@return boolean
function M.valid_category(value)
    return type(value) == "string" and M.CATEGORIES[value] == true
end

---校验商店素材相对路径（固定位于 store/ 下，仅允许安全可移植 ASCII 字符）。
---@param path any
---@return boolean
function M.valid_store_path(path)
    if type(path) ~= "string" or #path <= 6 or #path > 256 or not utf8.len(path) then
        return false
    end
    if path:sub(1, 6) ~= "store/" or path:sub(-1) == "/" or path:find("//", 1, true)
        or path:find("[\\%c]") then
        return false
    end
    for seg in path:gmatch("[^/]+") do
        if seg == "." or seg == ".." or not seg:match("^[%w._@+~-]+$") then
            return false
        end
    end
    return true
end

---解析 PNG 文件头获取像素宽高，并扫描 IDAT 之前的块拒绝 APNG 动图（acTL）。
---@param bytes string
---@return { format: string, mime: string, width: integer, height: integer }?
---@return string?
local function inspect_png(bytes)
    local total = #bytes
    if total < 24 then
        return nil, "PNG 文件不完整"
    end
    local chunk_len = string.unpack(">I4", bytes, 9)
    local chunk_type = bytes:sub(13, 16)
    if chunk_len ~= 13 or chunk_type ~= "IHDR" then
        return nil, "PNG 头部缺少有效 IHDR 块"
    end
    local width, height = string.unpack(">I4I4", bytes, 17)
    if width <= 0 or height <= 0 then
        return nil, "PNG 像素尺寸无效"
    end
    -- IHDR 完整块占 9..33（含 4 字节 CRC），后续块从第 34 字节开始；APNG 的 acTL 必须位于首个 IDAT 之前。
    local pos = 34
    while pos + 7 <= total do
        local clen = string.unpack(">I4", bytes, pos)
        local ctype = bytes:sub(pos + 4, pos + 7)
        if ctype == "acTL" then
            return nil, "不支持动态 PNG（APNG）动画图片，请使用静态图片"
        end
        if ctype == "IDAT" or ctype == "IEND" then
            break
        end
        if clen > 0x7FFFFFFF or pos + 12 + clen > total + 1 then
            break
        end
        pos = pos + 12 + clen
    end
    return { format = "png", mime = "image/png", width = width, height = height }
end

---解析 WebP（VP8 / VP8L / VP8X）文件头获取像素宽高，拒绝动图。
---@param bytes string
---@return { format: string, mime: string, width: integer, height: integer }?
---@return string?
local function inspect_webp(bytes)
    if #bytes < 30 then
        return nil, "WebP 文件不完整"
    end
    local chunk = bytes:sub(13, 16)
    if chunk == "VP8 " then
        local frame_tag0 = bytes:byte(21)
        if (frame_tag0 & 0x01) ~= 0 then
            return nil, "WebP VP8 不是有效关键帧"
        end
        if bytes:byte(24) ~= 0x9D or bytes:byte(25) ~= 0x01 or bytes:byte(26) ~= 0x2A then
            return nil, "WebP VP8 帧头魔数无效"
        end
        local raw_w, raw_h = string.unpack("<I2I2", bytes, 27)
        local width = raw_w & 0x3FFF
        local height = raw_h & 0x3FFF
        if width <= 0 or height <= 0 then
            return nil, "WebP 像素尺寸无效"
        end
        return { format = "webp", mime = "image/webp", width = width, height = height }
    end
    if chunk == "VP8L" then
        if bytes:byte(21) ~= 0x2F then
            return nil, "WebP VP8L 帧头魔数无效"
        end
        local bits = string.unpack("<I4", bytes, 22)
        local width = (bits & 0x3FFF) + 1
        local height = ((bits >> 14) & 0x3FFF) + 1
        return { format = "webp", mime = "image/webp", width = width, height = height }
    end
    if chunk == "VP8X" then
        local flags = bytes:byte(21)
        if (flags & 0x02) ~= 0 then
            return nil, "不支持动态 WebP 动画图片，请使用静态图片"
        end
        local w0, w1, w2 = bytes:byte(25, 27)
        local h0, h1, h2 = bytes:byte(28, 30)
        local width = (w0 | (w1 << 8) | (w2 << 16)) + 1
        local height = (h0 | (h1 << 8) | (h2 << 16)) + 1
        if width <= 0 or height <= 0 then
            return nil, "WebP 像素尺寸无效"
        end
        return { format = "webp", mime = "image/webp", width = width, height = height }
    end
    return nil, "不支持的 WebP 子格式"
end

---解析 JPEG 文件头（扫描 SOF 段）获取像素宽高。
---@param bytes string
---@return { format: string, mime: string, width: integer, height: integer }?
---@return string?
local function inspect_jpeg(bytes)
    local total = #bytes
    if total < 4 then
        return nil, "JPEG 文件不完整"
    end
    local pos = 3
    while pos <= total do
        while pos <= total and bytes:byte(pos) ~= 0xFF do
            pos = pos + 1
        end
        while pos <= total and bytes:byte(pos) == 0xFF do
            pos = pos + 1
        end
        if pos > total then break end
        local marker = bytes:byte(pos)
        pos = pos + 1
        if marker == 0xD9 or marker == 0xDA then
            break
        end
        if marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
            -- 无负载长度的独立标记，继续向后扫描。
            goto continue
        end
        if pos + 1 > total then
            return nil, "JPEG 段头不完整"
        end
        local seg_len = string.unpack(">I2", bytes, pos)
        if seg_len < 2 or pos + seg_len - 1 > total then
            return nil, "JPEG 段长度无效"
        end
        if JPEG_SOF_MARKERS[marker] then
            if seg_len < 7 then
                return nil, "JPEG SOF 段不完整"
            end
            local height, width = string.unpack(">I2I2", bytes, pos + 3)
            if width <= 0 or height <= 0 then
                return nil, "JPEG 像素尺寸无效"
            end
            return { format = "jpeg", mime = "image/jpeg", width = width, height = height }
        end
        pos = pos + seg_len
        ::continue::
    end
    return nil, "无法读取 JPEG 像素尺寸"
end

---按文件头魔数解析光栅图片格式与像素尺寸（不轻信文件扩展名）。
---@param bytes string
---@return { format: string, mime: string, width: integer, height: integer }?
---@return string?
function M.inspect_image(bytes)
    if type(bytes) ~= "string" or #bytes < 12 then
        return nil, "图片文件内容过短或无效"
    end
    if bytes:sub(1, 8) == PNG_SIG then
        return inspect_png(bytes)
    end
    if bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
        return inspect_webp(bytes)
    end
    if bytes:byte(1) == 0xFF and bytes:byte(2) == 0xD8 then
        return inspect_jpeg(bytes)
    end
    return nil, "不支持的图片格式（仅支持真实 PNG、WebP 或 JPEG 文件）"
end

---校验应用图标字节内容（PNG/WebP、正方形 256–1024 px、≤ 512 KiB）。
---@param bytes string
---@param path string?
---@return { format: string, mime: string, width: integer, height: integer }
function M.validate_icon_bytes(bytes, path)
    local label = path and ("应用图标 " .. path) or "应用图标"
    assert(type(bytes) == "string" and #bytes > 0, label .. " 为空")
    assert(#bytes <= M.ICON_MAX_BYTES, string.format("%s 体积超过 512 KiB 上限", label))
    local info, err = M.inspect_image(bytes)
    assert(info, label .. " 无效: " .. tostring(err))
    assert(info.format == "png" or info.format == "webp",
        label .. " 仅支持 PNG 或 WebP 格式（检测到 " .. info.format .. "）")
    assert(info.width == info.height,
        string.format("%s 必须为正方形（当前 %dx%d）", label, info.width, info.height))
    assert(info.width >= M.ICON_MIN_PX and info.width <= M.ICON_MAX_PX,
        string.format("%s 尺寸须为 %d–%d px 正方形（当前 %dx%d）",
            label, M.ICON_MIN_PX, M.ICON_MAX_PX, info.width, info.height))
    return info
end

---校验应用展示图字节内容（PNG/WebP/JPEG、短边 ≥ 480、长边 640–3840、宽高比 0.45–2.2、≤ 2 MiB）。
---@param bytes string
---@param path string?
---@return { format: string, mime: string, width: integer, height: integer }
function M.validate_screenshot_bytes(bytes, path)
    local label = path and ("应用展示图 " .. path) or "应用展示图"
    assert(type(bytes) == "string" and #bytes > 0, label .. " 为空")
    assert(#bytes <= M.SCREENSHOT_MAX_BYTES, string.format("%s 体积超过 2 MiB 上限", label))
    local info, err = M.inspect_image(bytes)
    assert(info, label .. " 无效: " .. tostring(err))
    assert(info.format == "png" or info.format == "webp" or info.format == "jpeg",
        label .. " 仅支持 PNG、WebP 或 JPEG 格式")
    local short_side = math.min(info.width, info.height)
    local long_side = math.max(info.width, info.height)
    local ratio = info.width / info.height
    assert(short_side >= M.SCREENSHOT_MIN_SHORT_PX
        and long_side >= M.SCREENSHOT_MIN_LONG_PX
        and long_side <= M.SCREENSHOT_MAX_LONG_PX,
        string.format("%s 尺寸无效（需短边 ≥ %dpx 且长边 %d–%dpx，当前 %dx%d）",
            label, M.SCREENSHOT_MIN_SHORT_PX, M.SCREENSHOT_MIN_LONG_PX, M.SCREENSHOT_MAX_LONG_PX,
            info.width, info.height))
    assert(ratio >= M.SCREENSHOT_MIN_RATIO and ratio <= M.SCREENSHOT_MAX_RATIO,
        string.format("%s 宽高比超出 %.2f–%.2f 允许范围（当前 %dx%d）",
            label, M.SCREENSHOT_MIN_RATIO, M.SCREENSHOT_MAX_RATIO, info.width, info.height))
    return info
end

local function default_is_object(v)
    return type(v) == "table"
end

local function default_is_array(v)
    return type(v) == "table"
end

---校验并提取 client/manifest.json 中的 store 字段与图片素材。
---opts.strict == false（默认，用于测试槽/打包）时仅强校验已填写项的格式与图片真实性；
---opts.strict == true（用于正式提审）时强制要求 6 项完整上架资料全部齐备。
---@param manifest table
---@param read_file fun(rel_path: string): string?
---@param opts { strict?: boolean, is_object?: fun(any): boolean, is_array?: fun(any): boolean }?
---@return { category?: string, introduction?: string, release_notes?: string, icon?: string, screenshots?: string[] }
function M.validate_manifest_store(manifest, read_file, opts)
    opts = opts or {}
    local is_object = opts.is_object or default_is_object
    local is_array = opts.is_array or default_is_array
    local strict = opts.strict == true

    local store_raw = manifest.store
    local out = {}
    if store_raw ~= nil then
        assert(is_object(store_raw), "client/manifest.json.store 必须是 JSON 对象")
        for key in pairs(store_raw) do
            assert(M.STORE_KEYS[key], "client/manifest.json.store 包含不支持的字段: " .. tostring(key))
        end

        if store_raw.category ~= nil and store_raw.category ~= "" then
            assert(M.valid_category(store_raw.category),
                "client/manifest.json.store.category 无效（允许值：" .. table.concat(M.CATEGORY_LIST, ", ") .. "）")
            out.category = store_raw.category
        end

        if store_raw.introduction ~= nil and store_raw.introduction ~= "" then
            assert(M.valid_multi_line(store_raw.introduction, 1, M.MAX_INTRODUCTION_CHARS),
                "client/manifest.json.store.introduction 无效（最多 2000 字符且不含非法控制字符）")
            out.introduction = store_raw.introduction
        end

        if store_raw.releaseNotes ~= nil and store_raw.releaseNotes ~= "" then
            assert(M.valid_multi_line(store_raw.releaseNotes, 1, M.MAX_RELEASE_NOTES_CHARS),
                "client/manifest.json.store.releaseNotes 无效（最多 500 字符且不含非法控制字符）")
            out.release_notes = store_raw.releaseNotes
        end

        if store_raw.icon ~= nil and store_raw.icon ~= "" then
            assert(M.valid_store_path(store_raw.icon),
                "client/manifest.json.store.icon 路径无效（须位于 store/ 目录下的安全相对路径）")
            local bytes = assert(read_file(store_raw.icon),
                "缺少清单声明的应用图标文件: " .. store_raw.icon)
            M.validate_icon_bytes(bytes, store_raw.icon)
            out.icon = store_raw.icon
        end

        if store_raw.screenshots ~= nil then
            assert(is_array(store_raw.screenshots) and #store_raw.screenshots <= M.SCREENSHOT_MAX_COUNT,
                "client/manifest.json.store.screenshots 必须是最多 5 项的路径数组")
            local seen = {}
            local list = {}
            local count = 0
            for index, rel in pairs(store_raw.screenshots) do
                assert(math.type(index) == "integer" and index >= 1 and index <= #store_raw.screenshots,
                    "client/manifest.json.store.screenshots 数组索引无效")
                assert(M.valid_store_path(rel),
                    "client/manifest.json.store.screenshots 包含无效路径: " .. tostring(rel))
                assert(not seen[rel], "client/manifest.json.store.screenshots 包含重复路径: " .. rel)
                seen[rel] = true
                local bytes = assert(read_file(rel), "缺少清单声明的应用展示图文件: " .. rel)
                M.validate_screenshot_bytes(bytes, rel)
                list[index] = rel
                count = count + 1
            end
            assert(count == #store_raw.screenshots, "client/manifest.json.store.screenshots 数组不能包含空洞")
            if #list > 0 then
                out.screenshots = list
            end
        end
    end

    if strict then
        M.assert_release_ready({
            description = manifest.description,
            category = out.category,
            introduction = out.introduction,
            release_notes = out.release_notes,
            icon = out.icon,
            screenshots = out.screenshots,
        })
    end

    return out
end

---检查含客户端包的子应用是否满足正式上架的 6 项必填资料。
---@param client_meta table?
---@return boolean ready
---@return string[] missing
function M.check_release_ready(client_meta)
    if client_meta == nil then
        return true, {}
    end
    if type(client_meta) ~= "table" then
        return false, { "客户端包元信息格式无效" }
    end
    local missing = {}
    local desc = type(client_meta.description) == "string" and trim(client_meta.description) or ""
    local desc_len = utf8.len(desc) or 0
    if desc_len < M.MIN_DESCRIPTION_CHARS or desc_len > M.MAX_DESCRIPTION_CHARS
        or not M.valid_single_line(client_meta.description, 1, M.MAX_DESCRIPTION_CHARS) then
        missing[#missing + 1] = "一句话简介（description，4–120 字）"
    end
    if not M.valid_category(client_meta.category) then
        missing[#missing + 1] = "应用分类（store.category）"
    end
    local intro = type(client_meta.introduction) == "string" and trim(client_meta.introduction) or ""
    local intro_len = utf8.len(intro) or 0
    if intro_len < M.MIN_INTRODUCTION_CHARS or intro_len > M.MAX_INTRODUCTION_CHARS
        or not M.valid_multi_line(client_meta.introduction, 1, M.MAX_INTRODUCTION_CHARS) then
        missing[#missing + 1] = "详细介绍（store.introduction，10–2000 字）"
    end
    local notes = type(client_meta.release_notes) == "string" and trim(client_meta.release_notes) or ""
    local notes_len = utf8.len(notes) or 0
    if notes_len < M.MIN_RELEASE_NOTES_CHARS or notes_len > M.MAX_RELEASE_NOTES_CHARS
        or not M.valid_multi_line(client_meta.release_notes, 1, M.MAX_RELEASE_NOTES_CHARS) then
        missing[#missing + 1] = "版本更新说明（store.releaseNotes，4–500 字）"
    end
    if not M.valid_store_path(client_meta.icon) then
        missing[#missing + 1] = "应用图标（store.icon，256–1024px 正方形 PNG/WebP）"
    end
    local shots = client_meta.screenshots
    if type(shots) ~= "table" or #shots < M.SCREENSHOT_MIN_COUNT or #shots > M.SCREENSHOT_MAX_COUNT then
        missing[#missing + 1] = "应用展示图（store.screenshots，1–5 张 PNG/WebP/JPEG）"
    else
        for i = 1, #shots do
            if not M.valid_store_path(shots[i]) then
                missing[#missing + 1] = "应用展示图路径无效（store.screenshots）"
                break
            end
        end
    end
    return #missing == 0, missing
end

---断言含客户端包的子应用已齐备全部正式上架必填资料，缺失时给出完整中文提示。
---@param client_meta table?
function M.assert_release_ready(client_meta)
    local ready, missing = M.check_release_ready(client_meta)
    if not ready then
        error("正式上架资料不完整，请先补齐以下必填项后重新构建测试槽：" .. table.concat(missing, "、"), 0)
    end
end

---收集客户端包声明的商店图片路径集合（用于待审/测试槽素材读取白名单鉴权）。
---@param client_meta table?
---@return table<string, boolean>
function M.declared_asset_paths(client_meta)
    local allowed = {}
    if type(client_meta) ~= "table" then return allowed end
    if M.valid_store_path(client_meta.icon) then
        allowed[client_meta.icon] = true
    end
    if type(client_meta.screenshots) == "table" then
        for _, rel in ipairs(client_meta.screenshots) do
            if M.valid_store_path(rel) then
                allowed[rel] = true
            end
        end
    end
    return allowed
end

return M
