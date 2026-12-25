local cjson = require("cjson")
local crypto = require("helper.crypto")

local ATTACHMENTS_DIR = ".skynet-attachments"
local MAX_IMAGE_BYTES = 2 * 1024 * 1024
local READ_CHUNK_BYTES = 256 * 1024
local MAX_SAFE_NAME_BYTES = 120
local MAX_TOOL_IMAGES = 8

local MediaImage = {
    ATTACHMENTS_DIR = ATTACHMENTS_DIR,
    MAX_IMAGE_BYTES = MAX_IMAGE_BYTES,
    MAX_TOOL_IMAGES = MAX_TOOL_IMAGES,
}

---@param bytes string
---@return string
local function encode_base64(bytes)
    return crypto.base64_encode(bytes)
end

---@return string
local function random_hex16()
    return crypto.random_hex(8)
end

---@param raw string?
---@return string?
local function normalize_rel_path(raw)
    if type(raw) ~= "string" or raw == "" or raw:find("%z") or raw:find("\\", 1, true)
        or raw:sub(1, 1) == "/" or raw:sub(-1) == "/" or not utf8.len(raw) then
        return nil
    end
    local parts = {}
    local start = 1
    while true do
        local slash = raw:find("/", start, true)
        local segment = slash and raw:sub(start, slash - 1) or raw:sub(start)
        if segment == "" or segment == "." or segment == ".." or segment:find("%c") then
            return nil
        end
        parts[#parts + 1] = segment
        if not slash then break end
        start = slash + 1
    end
    return table.concat(parts, "/")
end

---按文件头魔数识别图片类型：仅 PNG/JPEG/WebP/GIF 视为合法光栅图片，其余（含 SVG）一律按普通文件处理。
---@param head string?
---@return string mime_type
---@return "image"|"file" kind
function MediaImage.sniff_head(head)
    if type(head) ~= "string" then
        return "application/octet-stream", "file"
    end
    if #head >= 8 and head:sub(1, 8) == "\137PNG\r\n\026\n" then
        return "image/png", "image"
    end
    if #head >= 3 and head:sub(1, 3) == "\255\216\255" then
        return "image/jpeg", "image"
    end
    if #head >= 6 and (head:sub(1, 6) == "GIF87a" or head:sub(1, 6) == "GIF89a") then
        return "image/gif", "image"
    end
    if #head >= 12 and head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then
        return "image/webp", "image"
    end
    return "application/octet-stream", "file"
end

---@param mime_type string?
---@return string
function MediaImage.extension_for_mime(mime_type)
    if mime_type == "image/png" then return "png" end
    if mime_type == "image/jpeg" then return "jpg" end
    if mime_type == "image/webp" then return "webp" end
    if mime_type == "image/gif" then return "gif" end
    return "bin"
end

---从光栅图片字节流解析宽高（仅读头部元数据，畸形数据安全返回 nil, nil）。
---@param data string?
---@param mime_type string?
---@return integer? width
---@return integer? height
function MediaImage.parse_dimensions(data, mime_type)
    if type(data) ~= "string" or #data < 10 then return nil, nil end
    local mime = mime_type
    if not mime then
        local detected, kind = MediaImage.sniff_head(data:sub(1, 16))
        if kind ~= "image" then return nil, nil end
        mime = detected
    end

    if mime == "image/png" then
        if #data >= 24 and data:sub(13, 16) == "IHDR" then
            local w, h = string.unpack(">I4I4", data, 17)
            if w > 0 and h > 0 then return w, h end
        end
        return nil, nil
    end

    if mime == "image/gif" then
        if #data >= 10 then
            local w, h = string.unpack("<I2I2", data, 7)
            if w > 0 and h > 0 then return w, h end
        end
        return nil, nil
    end

    if mime == "image/webp" then
        if #data < 30 then return nil, nil end
        local chunk = data:sub(13, 16)
        if chunk == "VP8X" and #data >= 30 then
            local b1, b2, b3, b4, b5, b6 = data:byte(25, 30)
            local w = (b1 + b2 * 256 + b3 * 65536) + 1
            local h = (b4 + b5 * 256 + b6 * 65536) + 1
            if w > 0 and h > 0 then return w, h end
        elseif chunk == "VP8 " and #data >= 30 and data:byte(24) == 0x9d and data:byte(25) == 0x01
            and data:byte(26) == 0x2a then
            local raw_w, raw_h = string.unpack("<I2I2", data, 27)
            local w = raw_w & 0x3FFF
            local h = raw_h & 0x3FFF
            if w > 0 and h > 0 then return w, h end
        elseif chunk == "VP8L" and #data >= 25 and data:byte(21) == 0x2f then
            local bits = string.unpack("<I4", data, 22)
            local w = (bits & 0x3FFF) + 1
            local h = ((bits >> 14) & 0x3FFF) + 1
            if w > 0 and h > 0 then return w, h end
        end
        return nil, nil
    end

    if mime == "image/jpeg" then
        local pos, len = 3, #data
        while pos + 3 <= len do
            while pos <= len and data:byte(pos) ~= 0xFF do pos = pos + 1 end
            while pos <= len and data:byte(pos) == 0xFF do pos = pos + 1 end
            if pos > len then break end
            local marker = data:byte(pos)
            pos = pos + 1
            if marker == 0xD9 or marker == 0xDA then break end
            if marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) then
                -- 无长度字段的独立标记
            else
                if pos + 1 > len then break end
                local seg_len = string.unpack(">I2", data, pos)
                if seg_len < 2 or pos + seg_len - 1 > len then break end
                local is_sof = (marker >= 0xC0 and marker <= 0xC3)
                    or (marker >= 0xC5 and marker <= 0xC7)
                    or (marker >= 0xC9 and marker <= 0xCB)
                    or (marker >= 0xCD and marker <= 0xCF)
                if is_sof and seg_len >= 7 then
                    local h, w = string.unpack(">I2I2", data, pos + 3)
                    if w > 0 and h > 0 then return w, h end
                    return nil, nil
                end
                pos = pos + seg_len
            end
        end
    end

    return nil, nil
end

---清洗单段附件文件名（拒绝路径分隔符、控制字符及过长名称）。
---@param raw string?
---@param fallback string?
---@return string
function MediaImage.sanitize_name(raw, fallback)
    local default_name = fallback or "image"
    if type(raw) ~= "string" then return default_name end
    local basename = raw:match("([^/\\]+)$") or raw
    local trimmed = basename:gsub("[/\\\r\n%z%c]", "_"):match("^%s*(.-)%s*$") or ""
    if trimmed == "" or trimmed == "." or trimmed == ".." or not utf8.len(trimmed) then
        return default_name
    end
    if #trimmed > MAX_SAFE_NAME_BYTES then
        local Tools = require("agent.tools")
        local ext = trimmed:match("(%.[^%.]+)$")
        if ext and #ext <= 16 and #ext < MAX_SAFE_NAME_BYTES then
            local base = Tools.utf8_prefix(trimmed:sub(1, #trimmed - #ext), MAX_SAFE_NAME_BYTES - #ext)
            trimmed = (base ~= "" and base or default_name) .. ext
        else
            trimmed = Tools.utf8_prefix(trimmed, MAX_SAFE_NAME_BYTES)
        end
    end
    if trimmed == "" or trimmed == "." or trimmed == ".." then
        return default_name
    end
    return trimmed
end

---判断路径是否已是 `.skynet-attachments/` 下系统生成的不可变随机副本路径（避免重复拷贝）。
---@param rel_path string?
---@return boolean
function MediaImage.is_immutable_snapshot_path(rel_path)
    if type(rel_path) ~= "string" then return false end
    local file = rel_path:match("^%.skynet%-attachments/([^/]+)$")
    if not file then return false end
    -- 聊天附件：<32hex>-<name>
    local hex32 = file:match("^(%x+)%-.+$")
    if hex32 and #hex32 >= 32 then return true end
    -- 工具副本：read/browser/frame/video-<16hex>-<name>
    if file:match("^read%-%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%-.+$") then return true end
    if file:match("^browser%-%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%-.+$") then return true end
    if file:match("^frame%-%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%-.+$") then return true end
    if file:match("^video%-%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%-.+$") then return true end
    return false
end

---经 O_NOFOLLOW 描述符从项目工作区内安全读取不超过 2 MiB 的合法光栅图片。
---@param project_root string?
---@param rel_path string?
---@return string? bytes
---@return string? mime_type
---@return string? err_message
function MediaImage.read_workspace_image(project_root, rel_path)
    if type(project_root) ~= "string" or project_root == "" then
        return nil, nil, "项目目录不可用"
    end
    local normalized = normalize_rel_path(rel_path)
    if not normalized then
        return nil, nil, "图片路径无效"
    end
    local filesystem = require("agent_filesystem")
    local reader <close>, _, fs_code = filesystem.open_read(project_root, normalized)
    if not reader then
        if fs_code == "ENOENT" then
            return nil, nil, "图片文件不存在"
        end
        return nil, nil, "图片文件不可读取或包含符号链接"
    end
    local size = reader:size()
    if size <= 0 then
        return nil, nil, "图片文件为空"
    end
    if size > MAX_IMAGE_BYTES then
        return nil, nil, "图片超过 2 MiB 上限"
    end
    local chunks = {}
    local remaining = size
    while remaining > 0 do
        local piece, err = reader:read(math.min(READ_CHUNK_BYTES, remaining))
        if err or not piece then
            return nil, nil, "读取图片文件失败"
        end
        chunks[#chunks + 1] = piece
        remaining = remaining - #piece
    end
    local data = table.concat(chunks)
    local mime, kind = MediaImage.sniff_head(data:sub(1, 16))
    if kind ~= "image" then
        return nil, nil, "文件不是受支持的光栅图片格式（PNG/JPEG/WebP/GIF）"
    end
    return data, mime, nil
end

---仅允许从 `.skynet-attachments/` 读取不可变图片副本用于模型水合。
---@param project_root string?
---@param rel_path string?
---@return string? bytes
---@return string? mime_type
function MediaImage.read_snapshot_image(project_root, rel_path)
    local normalized = normalize_rel_path(rel_path)
    if not normalized or not normalized:match("^%.skynet%-attachments/[^/]+$") then
        return nil, nil
    end
    local data, mime = MediaImage.read_workspace_image(project_root, normalized)
    return data, mime
end

---将原始图片字节流原子写入 `.skynet-attachments/<prefix>-<16hex>-<safe_name>` 不可变副本。
---@param project_root string
---@param workspace_root string?
---@param prefix "read"|"browser"|"frame"
---@param raw_name string?
---@param bytes string
---@return table? snapshot
---@return string? err_message
function MediaImage.save_bytes_snapshot(project_root, workspace_root, prefix, raw_name, bytes)
    if type(project_root) ~= "string" or project_root == "" then
        return nil, "项目目录不可用"
    end
    if type(bytes) ~= "string" or #bytes == 0 then
        return nil, "图片内容为空"
    end
    if #bytes > MAX_IMAGE_BYTES then
        return nil, "图片超过 2 MiB 上限"
    end
    local mime, kind = MediaImage.sniff_head(bytes:sub(1, 16))
    if kind ~= "image" then
        return nil, "内容不是受支持的光栅图片格式（PNG/JPEG/WebP/GIF）"
    end
    local filesystem = require("agent_filesystem")
    local ok_dir, _, dir_code = filesystem.mkdir_in_root(project_root, "", ATTACHMENTS_DIR, { exist_ok = true })
    if not ok_dir then
        return nil, "无法准备附件目录: " .. tostring(dir_code)
    end
    local Workspace = require("agent.workspace")
    local tmp_dir
    if type(workspace_root) == "string" and workspace_root ~= "" then
        tmp_dir = Workspace.tmp_dir(workspace_root)
        pcall(Workspace.mkdir, tmp_dir)
    else
        tmp_dir = project_root .. "/" .. ATTACHMENTS_DIR
    end
    local token = random_hex16()
    local ext = MediaImage.extension_for_mime(mime)
    local safe_name = MediaImage.sanitize_name(raw_name, prefix .. "." .. ext)
    local target_name = string.format("%s-%s-%s", prefix, token, safe_name)
    local tmp_path = tmp_dir .. "/img-" .. token .. ".tmp"
    local file, open_err = io.open(tmp_path, "wb")
    if not file then
        return nil, "无法创建临时图片文件: " .. tostring(open_err)
    end
    local ok_write = pcall(function()
        assert(file:write(bytes))
        assert(file:close())
    end)
    if not ok_write then
        pcall(file.close, file)
        pcall(os.remove, tmp_path)
        return nil, "写入临时图片文件失败"
    end
    local ok_commit, _, fs_code = filesystem.commit_file(
        tmp_path,
        project_root,
        ATTACHMENTS_DIR,
        target_name,
        { create_only = true }
    )
    if not ok_commit then
        pcall(os.remove, tmp_path)
        return nil, "提交图片副本失败: " .. tostring(fs_code)
    end
    local width, height = MediaImage.parse_dimensions(bytes, mime)
    return {
        path = ATTACHMENTS_DIR .. "/" .. target_name,
        mime_type = mime,
        size_bytes = #bytes,
        width = width,
        height = height,
    }, nil
end

---读取项目工作区图片并原子落盘为不可变副本（若原路径本身已是不可变副本则直接复用，避免重复复制）。
---@param project_root string
---@param workspace_root string?
---@param source_rel_path string
---@param prefix "read"|"browser"|"frame"?
---@return table? snapshot
---@return string? err_message
function MediaImage.snapshot_workspace_image(project_root, workspace_root, source_rel_path, prefix)
    local normalized = normalize_rel_path(source_rel_path)
    if not normalized then
        return nil, "图片路径无效"
    end
    local bytes, mime, read_err = MediaImage.read_workspace_image(project_root, normalized)
    if not bytes or not mime then
        return nil, read_err or "读取图片失败"
    end
    if MediaImage.is_immutable_snapshot_path(normalized) then
        local width, height = MediaImage.parse_dimensions(bytes, mime)
        return {
            path = normalized,
            source_path = normalized,
            mime_type = mime,
            size_bytes = #bytes,
            width = width,
            height = height,
        }, nil
    end
    local snap, save_err = MediaImage.save_bytes_snapshot(
        project_root, workspace_root, prefix or "read", normalized, bytes
    )
    if not snap then
        return nil, save_err
    end
    snap.source_path = normalized
    return snap, nil
end

---规范化工具记录或结果中的图片副本路径数组（严格限定在 .skynet-attachments/ 下）。
---@param paths any
---@return string[]?
function MediaImage.normalize_image_paths(paths)
    if type(paths) ~= "table" or #paths == 0 then return nil end
    local out, seen = {}, {}
    for _, raw in ipairs(paths) do
        local normalized = normalize_rel_path(raw)
        if normalized and normalized:match("^%.skynet%-attachments/[^/]+$") and not seen[normalized] then
            seen[normalized] = true
            out[#out + 1] = normalized
            if #out >= MAX_TOOL_IMAGES then break end
        end
    end
    return #out > 0 and out or nil
end

---剥离工具结果中的一切 `_` 开头内部字段与 Base64 字节字段，保证落库 100% 零 Base64。
---@param result any
---@return any
function MediaImage.strip_result_for_persistence(result)
    if type(result) ~= "table" then return result end
    local copy = table.deep_copy(result)
    for key in pairs(copy) do
        if type(key) == "string" and (key:sub(1, 1) == "_" or key == "image_base64") then
            copy[key] = nil
        end
    end
    return copy
end

---从工具结果中提取不可变图片副本路径列表。
---@param result table?
---@return string[]?
function MediaImage.extract_result_image_paths(result)
    if type(result) ~= "table" then return nil end
    if type(result.image_paths) == "table" and #result.image_paths > 0 then
        return MediaImage.normalize_image_paths(result.image_paths)
    end
    if result.kind == "image" and type(result.path) == "string" then
        return MediaImage.normalize_image_paths({ result.path })
    end
    if type(result.snapshot_path) == "string" then
        return MediaImage.normalize_image_paths({ result.snapshot_path })
    end
    return nil
end

---@param rel_path string
---@return integer? frame_index
---@return string? timestamp_label
local function parse_video_frame_meta(rel_path)
    local idx, ts = rel_path:match(
    "^%.skynet%-attachments/video%-%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%-(%d+)_t([%d%.]+)s%.jpe?g$")
    if not idx or not ts then return nil, nil end
    return tonumber(idx), ts
end

---从工具结果文本与副本路径按需水合模型 `function_call_output.output` 与原始图片字节估算。
---@param project_root string?
---@param base_text string
---@param image_paths string[]?
---@param compacted boolean?
---@return string|table[] output
---@return integer total_image_bytes
function MediaImage.hydrate_tool_output(project_root, base_text, image_paths, compacted)
    local paths = MediaImage.normalize_image_paths(image_paths)
    if not paths then
        return base_text, 0
    end
    if compacted == true then
        local notes = { base_text }
        for _, rel_path in ipairs(paths) do
            local frame_idx, ts = parse_video_frame_meta(rel_path)
            if frame_idx and ts then
                notes[#notes + 1] = string.format(
                    "[历史视频关键帧（上下文压缩后已省略图像）: #%d @ %ss, /workspace/%s]",
                    frame_idx, ts, rel_path
                )
            else
                notes[#notes + 1] = string.format("[历史工具图片（上下文压缩后已省略图像）: /workspace/%s]", rel_path)
            end
        end
        return table.concat(notes, "\n"), 0
    end
    local parts = { { type = "input_text", text = base_text } }
    local total_bytes = 0
    local hydrated_any = false
    for _, rel_path in ipairs(paths) do
        local frame_idx, ts = parse_video_frame_meta(rel_path)
        local data, mime = MediaImage.read_snapshot_image(project_root, rel_path)
        if data and mime then
            if frame_idx and ts then
                parts[#parts + 1] = {
                    type = "input_text",
                    text = string.format("[视频关键帧 #%d @ %ss: /workspace/%s]", frame_idx, ts, rel_path),
                }
            end
            parts[#parts + 1] = {
                type = "input_image",
                image_url = "data:" .. mime .. ";base64," .. encode_base64(data),
            }
            total_bytes = total_bytes + #data
            hydrated_any = true
        else
            parts[#parts + 1] = {
                type = "input_text",
                text = string.format("[工具图片副本已移除: /workspace/%s]", rel_path),
            }
        end
    end
    if not hydrated_any and #parts == 2 and parts[2].type == "input_text" then
        return base_text .. "\n" .. parts[2].text, 0
    end
    return parts, total_bytes
end

---为工具结果构造完整的上下文 `function_call_output` 条目（含副本路径、原始字节估算与轮次标记）。
---@param project_root string?
---@param call_id string
---@param result any
---@param opts { run_id?: string, compacted?: boolean, keep_images?: boolean, skip_hydrate?: boolean }?
---@return llm.Message
function MediaImage.build_tool_output_item(project_root, call_id, result, opts)
    local clean = MediaImage.strip_result_for_persistence(result)
    local base_text = cjson.encode(clean)
    local image_paths = MediaImage.extract_result_image_paths(clean)
    if not image_paths then
        return {
            type = "function_call_output",
            call_id = call_id,
            output = base_text,
            source = "tool",
        }
    end
    local compacted = opts and opts.compacted == true
    if opts and opts.skip_hydrate == true then
        return {
            type = "function_call_output",
            call_id = call_id,
            output = base_text,
            source = "tool",
            image_paths = image_paths,
            images_compacted = compacted or nil,
            keep_images = (opts and opts.keep_images == true) or nil,
        }
    end
    local output, total_bytes = MediaImage.hydrate_tool_output(project_root, base_text, image_paths, compacted)
    return {
        type = "function_call_output",
        call_id = call_id,
        output = output,
        source = "tool",
        image_paths = image_paths,
        images_compacted = compacted or nil,
        keep_images = (opts and opts.keep_images == true) or nil,
        _base_text = base_text,
        _image_bytes = total_bytes,
        _images_compacted = compacted or nil,
        _keep_images = (opts and opts.keep_images == true) or nil,
        _turn_run_id = opts and opts.run_id or nil,
    }
end

---在上下文压缩时将旧轮次工具图片输出降级为纯文本占位（内存与持久化重启恢复一致）。
---@param item llm.Message
---@return llm.Message
function MediaImage.compact_tool_output_item(item)
    if type(item) ~= "table" or item.type ~= "function_call_output" then
        return table.deep_copy(item)
    end
    local base_text = type(item._base_text) == "string" and item._base_text
        or (type(item.output) == "string" and item.output)
        or (type(item.output) == "table" and type(item.output[1]) == "table"
            and type(item.output[1].text) == "string" and item.output[1].text)
        or ""
    local image_paths = MediaImage.normalize_image_paths(item.image_paths)
    if image_paths then
        local output = MediaImage.hydrate_tool_output(nil, base_text, image_paths, true)
        return {
            type = "function_call_output",
            call_id = item.call_id,
            output = output,
            source = item.source or "tool",
            image_paths = image_paths,
            images_compacted = true,
            _base_text = base_text,
            _image_bytes = 0,
            _images_compacted = true,
        }
    end
    local copy = table.deep_copy(item)
    if type(copy.output) == "table" then
        local parts = {}
        for _, part in ipairs(copy.output) do
            if type(part) == "table" and part.type == "input_image" then
                parts[#parts + 1] = { type = "input_text", text = "[历史工具图片（上下文压缩后已省略图像）]" }
            else
                parts[#parts + 1] = part
            end
        end
        copy.output = parts
    end
    copy._image_bytes = 0
    copy._images_compacted = true
    copy.images_compacted = true
    copy._keep_images = nil
    copy.keep_images = nil
    copy._turn_run_id = nil
    return copy
end

---统一持久化剥离：确保用户多模态消息与工具图片输出写进 MongoDB 彻底零 Base64、零 `_` 字段。
---@param item llm.Message
---@return table
function MediaImage.strip_context_item(item)
    if type(item) ~= "table" then return item end
    if item.type == "function_call_output" then
        local image_paths = MediaImage.normalize_image_paths(item.image_paths)
        local base_text = type(item._base_text) == "string" and item._base_text
            or (type(item.output) == "string" and item.output)
            or nil
        if not base_text and type(item.output) == "table" then
            local texts = {}
            for _, part in ipairs(item.output) do
                if type(part) == "table" and part.type == "input_text" and type(part.text) == "string" then
                    texts[#texts + 1] = part.text
                end
            end
            base_text = table.concat(texts, "\n")
        end
        if image_paths then
            return {
                type = "function_call_output",
                call_id = item.call_id,
                output = base_text or "",
                source = item.source or "tool",
                image_paths = image_paths,
                keep_images = (item._keep_images == true or item.keep_images == true) or nil,
                images_compacted = (item._images_compacted == true or item.images_compacted == true) or nil,
            }
        end
        if type(item.output) == "table" then
            local stripped_parts = {}
            for _, part in ipairs(item.output) do
                if type(part) == "table" and part.type == "input_image" then
                    stripped_parts[#stripped_parts + 1] = { type = "input_text", text = "[已省略工具图片]" }
                else
                    stripped_parts[#stripped_parts + 1] = table.deep_copy(part)
                end
            end
            return {
                type = "function_call_output",
                call_id = item.call_id,
                output = stripped_parts,
                source = item.source or "tool",
            }
        end
    end
    return require("agent.files_http").strip_for_persistence(item)
end

---从持久化记录恢复进 Agent 内存上下文时统一水合用户多模态消息与工具不可变图片副本。
---@param project_root string?
---@param item table
---@return llm.Message
function MediaImage.hydrate_context_item(project_root, item)
    if type(item) ~= "table" then return item end
    if item.type == "function_call_output" then
        local image_paths = MediaImage.normalize_image_paths(item.image_paths)
        if image_paths then
            local base_text = type(item.output) == "string" and item.output or ""
            local compacted = item.images_compacted == true or item._images_compacted == true
            local output, total_bytes = MediaImage.hydrate_tool_output(project_root, base_text, image_paths, compacted)
            return {
                type = "function_call_output",
                call_id = item.call_id,
                output = output,
                source = item.source or "tool",
                image_paths = image_paths,
                images_compacted = compacted or nil,
                keep_images = (item.keep_images == true or item._keep_images == true) or nil,
                _base_text = base_text,
                _image_bytes = total_bytes,
                _images_compacted = compacted or nil,
                _keep_images = (item.keep_images == true or item._keep_images == true) or nil,
            }
        end
    end
    return require("agent.files_http").hydrate_context_item(project_root, item)
end

---统一判断上下文中某条目是否仍携带真实图片数据（用于调试或断言检查）。
---@param item any
---@return boolean
function MediaImage.has_inline_image(item)
    if type(item) ~= "table" then return false end
    local list = item.type == "function_call_output" and item.output or item.content
    if type(list) ~= "table" then return false end
    for _, part in ipairs(list) do
        if type(part) == "table" and part.type == "input_image" then
            return true
        end
    end
    return false
end

return MediaImage
