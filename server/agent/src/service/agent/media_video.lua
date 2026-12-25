-- 通用视频魔数识别与抽帧参数校验（纯 Lua，可在主进程与工作区沙盒同时复用）。
local MediaVideo = {
    MAX_VIDEO_BYTES = 50 * 1024 * 1024,
    MAX_CHAT_VIDEOS = 1,
    MAX_FRAMES = 8,
    DEFAULT_FRAMES = 4,
    MAX_FRAME_EDGE = 1024,
    MAX_TOTAL_FRAME_BYTES = 3 * 1024 * 1024,
    MAX_SINGLE_FRAME_BYTES = 2 * 1024 * 1024,
    MAX_FPS = 5,
    TIMEOUT_MS = 20000,
    SNIFF_HEAD_BYTES = 64,
}

-- 明确排除虽采用 ISO-BMFF ftyp 盒但并非 MP4/MOV 视频的图片或纯音频格式。
local REJECTED_FTYP_BRANDS = {
    ["avif"] = true,
    ["avis"] = true,
    ["heic"] = true,
    ["heix"] = true,
    ["hevc"] = true,
    ["hevx"] = true,
    ["mif1"] = true,
    ["msf1"] = true,
    ["M4A "] = true,
    ["m4a "] = true,
    ["M4B "] = true,
    ["m4b "] = true,
    ["M4P "] = true,
}

local MP4_FTYP_BRANDS = {
    ["isom"] = true,
    ["iso2"] = true,
    ["iso3"] = true,
    ["iso4"] = true,
    ["iso5"] = true,
    ["iso6"] = true,
    ["mp41"] = true,
    ["mp42"] = true,
    ["avc1"] = true,
    ["M4V "] = true,
    ["m4v "] = true,
    ["f4v "] = true,
    ["dash"] = true,
    ["msdh"] = true,
    ["msix"] = true,
    ["mp71"] = true,
    ["3gp4"] = true,
    ["3gp5"] = true,
    ["3gp6"] = true,
}

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---检查 EBML 头部是否声明 DocType == "webm"（拒绝非 WebM 的普通 MKV/Matroska）。
---@param head string
---@return boolean
local function is_webm_ebml(head)
    if #head < 12 or head:sub(1, 4) ~= "\026\069\223\163" then
        return false
    end
    local pos = head:find("\066\130", 5, true)
    if not pos then
        return false
    end
    local len_byte = head:byte(pos + 2)
    if not len_byte then
        return false
    end
    -- 1 字节 VINT：最高位为 1，低 7 位为长度（"webm" 对应 0x84）；兼容 2 字节 VINT (0x40 0x04)。
    local data_start, data_len
    if (len_byte & 0x80) ~= 0 then
        data_len = len_byte & 0x7F
        data_start = pos + 3
    elseif (len_byte & 0xC0) == 0x40 then
        local b2 = head:byte(pos + 3)
        if not b2 then return false end
        data_len = ((len_byte & 0x3F) << 8) | b2
        data_start = pos + 4
    else
        return false
    end
    if data_len < 4 or data_start + 3 > #head then
        return false
    end
    return head:sub(data_start, data_start + 3):lower() == "webm"
end

---按文件头魔数严格识别合法视频格式：仅放行 MP4 / MOV / WebM，其余按普通文件处理。
---@param head string?
---@return string mime_type
---@return "video"|"file" kind
function MediaVideo.sniff_head(head)
    if type(head) ~= "string" or #head < 12 then
        return "application/octet-stream", "file"
    end
    -- ISO Base Media File Format (MP4 / QuickTime MOV)
    if head:sub(5, 8) == "ftyp" then
        local box_size = string.unpack(">I4", head, 1)
        if box_size == 0 or box_size >= 12 then
            local major = head:sub(9, 12)
            if REJECTED_FTYP_BRANDS[major] then
                return "application/octet-stream", "file"
            end
            if major == "qt  " then
                return "video/quicktime", "video"
            end
            if MP4_FTYP_BRANDS[major] then
                return "video/mp4", "video"
            end
            local limit = box_size > 0 and math.min(box_size, #head) or #head
            for offset = 17, limit - 3, 4 do
                local brand = head:sub(offset, offset + 3)
                if brand == "qt  " then
                    return "video/quicktime", "video"
                end
                if MP4_FTYP_BRANDS[brand] then
                    return "video/mp4", "video"
                end
            end
        end
        return "application/octet-stream", "file"
    end
    -- WebM (EBML + DocType=webm)
    if is_webm_ebml(head) then
        return "video/webm", "video"
    end
    return "application/octet-stream", "file"
end

---校验并规范化 `inspect_video` 参数，统一在主进程 prepare 与沙盒执行入口复用。
---@param args table
---@return table? normalized
---@return string? err_message
function MediaVideo.validate_slice_args(args)
    if type(args) ~= "table" then
        return nil, "参数必须是对象"
    end
    if type(args.path) ~= "string" or not args.path:match("%S") or #args.path > 4096 then
        return nil, "视频文件路径无效"
    end
    local has_frame_params = args.start_seconds ~= nil
        or args.end_seconds ~= nil
        or args.fps ~= nil
        or args.max_frames ~= nil

    local action = args.action
    if action == nil or action == "" then
        action = has_frame_params and "frames" or "metadata"
    elseif action ~= "metadata" and action ~= "frames" then
        return nil, "action 仅支持 metadata 或 frames"
    end

    local start_seconds = args.start_seconds
    local end_seconds = args.end_seconds
    local fps = args.fps
    local max_frames = args.max_frames

    if start_seconds ~= nil then
        if not is_finite_number(start_seconds) or start_seconds < 0 then
            return nil, "start_seconds 必须为大于等于 0 的有限数字"
        end
    end
    if end_seconds ~= nil then
        if not is_finite_number(end_seconds) or end_seconds < 0 then
            return nil, "end_seconds 必须为大于等于 0 的有限数字"
        end
    end
    if start_seconds ~= nil and end_seconds ~= nil and end_seconds <= start_seconds then
        return nil, "end_seconds 必须严格大于 start_seconds"
    end
    if end_seconds ~= nil and start_seconds == nil and end_seconds <= 0 then
        return nil, "end_seconds 必须大于 0"
    end
    if fps ~= nil then
        if not is_finite_number(fps) or fps <= 0 or fps > MediaVideo.MAX_FPS then
            return nil, string.format("fps 必须在 (0, %d] 范围内", MediaVideo.MAX_FPS)
        end
    end
    if max_frames ~= nil then
        if not is_finite_number(max_frames) or math.floor(max_frames) ~= max_frames
            or max_frames < 1 or max_frames > MediaVideo.MAX_FRAMES then
            return nil, string.format("max_frames 必须为 1 到 %d 之间的整数", MediaVideo.MAX_FRAMES)
        end
    end

    return {
        path = args.path,
        action = action,
        start_seconds = start_seconds,
        end_seconds = end_seconds,
        fps = fps,
        max_frames = action == "frames" and (max_frames or MediaVideo.DEFAULT_FRAMES) or nil,
    }, nil
end

return MediaVideo
