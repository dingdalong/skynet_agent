local skynet = require("skynet")
local cjson = require("cjson")
local log = require("log")

local MAX_UPLOAD_BYTES = 50 * 1024 * 1024
local MAX_ATTACHMENT_IMAGE_BYTES = 2 * 1024 * 1024
local MAX_MESSAGE_IMAGE_BYTES = 4 * 1024 * 1024
local MAX_CHAT_ATTACHMENTS = 6
local MAX_CHAT_IMAGES = 4
local MAX_CHAT_VIDEOS = 1
local SNIFF_HEAD_BYTES = 64
local MAX_PREVIEW_IMAGE_BYTES = 5 * 1024 * 1024
local MAX_PREVIEW_TEXT_BYTES = 256 * 1024
local MAX_LIST_ENTRIES = 1000
local MAX_JSON_BODY_BYTES = 16 * 1024
local MAX_ARCHIVE_FILES = 10000
local MAX_ARCHIVE_BYTES = 256 * 1024 * 1024
local ARCHIVE_SCAN_STEP_ENTRIES = 64
local ARCHIVE_READ_MAX_OUTPUT_BYTES = 256 * 1024
local ARCHIVE_READ_MAX_INPUT_BYTES = 512 * 1024
local ARCHIVE_READ_MAX_ENTRIES = 64
local READ_CHUNK_BYTES = 256 * 1024
-- 活跃连接与 30s 无进展断连由网关负责；此处仅作网关异常崩溃后的孤儿流防泄漏兜底（30 分钟）。
local IDLE_TIMEOUT_TICKS = 180000
local IDLE_CHECK_INTERVAL_TICKS = 3000
local ATTACHMENTS_DIR = ".skynet-attachments"
local MAX_ATTACHMENT_SAFE_NAME_BYTES = 120

local FilesHttp = {
    MAX_UPLOAD_BYTES = MAX_UPLOAD_BYTES,
    MAX_ATTACHMENT_IMAGE_BYTES = MAX_ATTACHMENT_IMAGE_BYTES,
    MAX_MESSAGE_IMAGE_BYTES = MAX_MESSAGE_IMAGE_BYTES,
    MAX_CHAT_ATTACHMENTS = MAX_CHAT_ATTACHMENTS,
    MAX_CHAT_IMAGES = MAX_CHAT_IMAGES,
    MAX_CHAT_VIDEOS = MAX_CHAT_VIDEOS,
    SNIFF_HEAD_BYTES = SNIFF_HEAD_BYTES,
    MAX_PREVIEW_IMAGE_BYTES = MAX_PREVIEW_IMAGE_BYTES,
    MAX_PREVIEW_TEXT_BYTES = MAX_PREVIEW_TEXT_BYTES,
    MAX_LIST_ENTRIES = MAX_LIST_ENTRIES,
    MAX_ARCHIVE_FILES = MAX_ARCHIVE_FILES,
    MAX_ARCHIVE_BYTES = MAX_ARCHIVE_BYTES,
    READ_CHUNK_BYTES = READ_CHUNK_BYTES,
    IDLE_TIMEOUT_TICKS = IDLE_TIMEOUT_TICKS,
    ATTACHMENTS_DIR = ATTACHMENTS_DIR,
}

---@param bytes string
---@return string
local function encode_base64(bytes)
    local crypt = require("skynet.crypt")
    return crypt.base64encode(bytes)
end

---@return string
local function random_hex16()
    local crypt = require("skynet.crypt")
    return crypt.hexencode(crypt.randomkey() .. crypt.randomkey())
end

---@param status integer
---@param payload table
---@return table
local function json_response(status, payload)
    return {
        done = true,
        status = status,
        headers = {
            ["content-type"] = "application/json; charset=utf-8",
            ["cache-control"] = "no-store",
            ["x-content-type-options"] = "nosniff",
        },
        body = cjson.encode(payload),
    }
end

---@param status integer
---@param message string
---@return table
local function json_error(status, message)
    return json_response(status, { error = message })
end

---@param raw string
---@return string?
local function url_decode(raw)
    if type(raw) ~= "string" then return nil end
    local replaced = raw:gsub("+", " ")
    local invalid = false
    local decoded = replaced:gsub("%%(..)", function(hex)
        if not hex:match("^%x%x$") then
            invalid = true
            return ""
        end
        return string.char(tonumber(hex, 16))
    end)
    -- 拦截尾部残缺的 % 或 %X 序列。
    if invalid or replaced:gsub("%%%x%x", ""):find("%%", 1, true) then
        return nil
    end
    if decoded:find("%z") or not utf8.len(decoded) then
        return nil
    end
    return decoded
end

---@param query string?
---@return table<string, string>?
local function parse_query(query)
    local out = {}
    if type(query) ~= "string" or query == "" then return out end
    for pair in query:gmatch("[^&]+") do
        local raw_key, raw_value = pair:match("^([^=]+)=?(.*)$")
        if raw_key and raw_key ~= "" then
            local key = url_decode(raw_key)
            local value = url_decode(raw_value or "")
            if not key or not value then
                return nil
            end
            out[key] = value
        end
    end
    return out
end

---按文件头魔数识别图片与视频类型：PNG/JPEG/WebP/GIF 为 image，MP4/WebM/MOV 为 video，其余（含 SVG）为 file。
---@param head string?
---@return string mime_type
---@return "image"|"video"|"file" kind
function FilesHttp.sniff_head(head)
    local img_mime, img_kind = require("agent.media_image").sniff_head(head)
    if img_kind == "image" then
        return img_mime, "image"
    end
    local vid_mime, vid_kind = require("agent.media_video").sniff_head(head)
    if vid_kind == "video" then
        return vid_mime, "video"
    end
    return "application/octet-stream", "file"
end

---校验项目内相对路径（用于 dir/path 参数），拒绝绝对路径、反斜杠、空字节、. 与 ..。
---@param raw string?
---@param allow_empty boolean
---@return string?
local function normalize_rel_path(raw, allow_empty)
    if raw == nil or raw == "" then
        return allow_empty and "" or nil
    end
    if type(raw) ~= "string" or raw:find("%z") or raw:find("\\", 1, true)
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

---将客户端附件原始文件名清洗为可安全落盘的单段文件名。
---@param raw string?
---@return string
local function sanitize_attachment_name(raw)
    if type(raw) ~= "string" then return "attachment" end
    local trimmed = raw:gsub("[/\\\r\n%z%c]", "_"):match("^%s*(.-)%s*$") or ""
    if trimmed == "" or trimmed == "." or trimmed == ".." then
        return "attachment"
    end
    if not utf8.len(trimmed) then
        return "attachment"
    end
    if #trimmed > MAX_ATTACHMENT_SAFE_NAME_BYTES then
        local Tools = require("agent.tools")
        local ext = trimmed:match("(%.[^%.]+)$")
        if ext and #ext <= 16 and #ext < MAX_ATTACHMENT_SAFE_NAME_BYTES then
            local base = Tools.utf8_prefix(trimmed:sub(1, #trimmed - #ext), MAX_ATTACHMENT_SAFE_NAME_BYTES - #ext)
            trimmed = (base ~= "" and base or "attachment") .. ext
        else
            trimmed = Tools.utf8_prefix(trimmed, MAX_ATTACHMENT_SAFE_NAME_BYTES)
        end
    end
    if trimmed == "" or trimmed == "." or trimmed == ".." then
        return "attachment"
    end
    return trimmed
end

---@param value string
---@return string
local function rfc5987_encode(value)
    return (value:gsub("([^A-Za-z0-9!#$&+%-%.^_`|~])", function(ch)
        return string.format("%%%02X", ch:byte())
    end))
end

---@param filename string
---@return string
local function build_content_disposition(filename)
    local ascii = filename:gsub("[^A-Za-z0-9._%-]", "_")
    if ascii == "" or ascii == "." or ascii == ".." then
        ascii = "download"
    end
    return string.format('attachment; filename="%s"; filename*=UTF-8\'\'%s', ascii, rfc5987_encode(filename))
end

---@param code string?
---@return integer, string
local function map_fs_error(code)
    if code == "ENOENT" then
        return 404, "目标文件或目录不存在"
    end
    if code == "EEXIST" then
        return 409, "目标文件已存在"
    end
    if code == "ENOTEMPTY" then
        return 409, "目录非空，请先删除目录内文件"
    end
    if code == "ELOOP" then
        return 403, "不允许访问或修改符号链接"
    end
    if code == "EISDIR" then
        return 400, "目标路径是目录，无法按文件读取"
    end
    if code == "ENOTDIR" or code == "EINVAL" then
        return 400, "文件路径无效"
    end
    if code == "EACCES" then
        return 403, "没有权限访问目标路径"
    end
    if code == "ENOSPC" then
        return 507, "存储空间不足"
    end
    return 500, "文件操作失败"
end

---@param stream table
local function cleanup_stream_resources(stream)
    stream.aborted = true
    if stream.file then
        pcall(stream.file.close, stream.file)
        stream.file = nil
    end
    if stream.tmp_path then
        pcall(os.remove, stream.tmp_path)
        stream.tmp_path = nil
    end
    if stream.reader then
        pcall(stream.reader.close, stream.reader)
        stream.reader = nil
    end
    if stream.writer then
        pcall(stream.writer.close, stream.writer)
        stream.writer = nil
    end
end

---@param service agent.Service
---@param stream table
local function unregister_stream(service, stream)
    if service and service.http_streams and service.http_streams[stream.id] == stream then
        service.http_streams[stream.id] = nil
    end
    if stream.app and stream.app.active_streams and stream.app.active_streams[stream.id] == stream then
        stream.app.active_streams[stream.id] = nil
    end
end

---@param service agent.Service
---@param stream table
local function abort_stream(service, stream)
    unregister_stream(service, stream)
    cleanup_stream_resources(stream)
end

---@param service agent.Service
---@param stream table
local function watch_stream_idle(service, stream)
    local function tick()
        if stream.aborted or service.http_streams[stream.id] ~= stream then return end
        if skynet.now() - stream.last_active >= FilesHttp.IDLE_TIMEOUT_TICKS then
            log.info("agent.files_http", "idle_timeout", "stream=%s kind=%s", tostring(stream.id), tostring(stream.kind))
            abort_stream(service, stream)
            return
        end
        skynet.timeout(IDLE_CHECK_INTERVAL_TICKS, tick)
    end
    skynet.timeout(IDLE_CHECK_INTERVAL_TICKS, tick)
end

---@param service agent.Service
---@param app agent.App
---@param stream table
local function register_stream(service, app, stream)
    if service.http_streams[stream.id] then
        abort_stream(service, service.http_streams[stream.id])
    end
    stream.service = service
    stream.app = app
    stream.aborted = false
    stream.last_active = skynet.now()
    service.http_streams[stream.id] = stream
    app.active_streams[stream.id] = stream
    watch_stream_idle(service, stream)
end

---中止指定项目的全部在途上传/下载流并清理未提交临时文件（供删除项目前调用）。
---@param app agent.App
---@param project_id string
function FilesHttp.abort_project_streams(app, project_id)
    if not app or type(app.active_streams) ~= "table" then return end
    local targets = {}
    for _, stream in pairs(app.active_streams) do
        if stream.project_id == project_id then
            targets[#targets + 1] = stream
        end
    end
    for _, stream in ipairs(targets) do
        abort_stream(stream.service, stream)
    end
end

---中止指定用户或服务下的全部在途流。
---@param service agent.Service?
---@param app agent.App?
function FilesHttp.abort_all_streams(service, app)
    local targets = {}
    if app and type(app.active_streams) == "table" then
        for _, stream in pairs(app.active_streams) do
            targets[#targets + 1] = stream
        end
    elseif service and type(service.http_streams) == "table" then
        for _, stream in pairs(service.http_streams) do
            targets[#targets + 1] = stream
        end
    end
    for _, stream in ipairs(targets) do
        abort_stream(stream.service or service, stream)
    end
end

---校验工作台项目写/删门禁（fail-closed：工作台项目存在占用任务或无法核实时一律拒绝 HTTP 写与删）。
---@param app agent.App
---@param item table
---@return table? err_response
local function guard_workbench_write(app, item)
    if type(item) ~= "table" or (item.scope or "chat") ~= "workbench" then
        return nil
    end
    if not app or not app.workflow then
        return json_error(409, "工作台写保护未就绪，已拒绝修改工作区")
    end
    local locked, reason = app.workflow:is_cloud_project_write_locked(item.id)
    if locked then
        return json_error(409, reason or "当前工作台项目存在进行中或待确认任务，已锁定工作区写入")
    end
    return nil
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param stream_id string
---@param meta table
---@param query table<string, string>
---@return table
local function open_upload(service, context, identity, stream_id, meta, query)
    local Workspace = require("agent.workspace")
    local Projects = require("agent.projects")
    local Storage = require("agent.storage")
    local config = require("etc.cfg").agent
    local project_id = query.project_id or ""
    if project_id == "" then
        return json_error(400, "缺少 project_id 参数")
    end
    local scope = query.scope or "project"
    if scope ~= "attachment" and scope ~= "project" then
        return json_error(400, "无效的上传范围 scope")
    end
    local overwrite = query.overwrite == "1"
    local expected_length = math.tointeger(meta.content_length) or 0
    if expected_length < 0 then
        return json_error(400, "无效的上传大小")
    end
    if expected_length > FilesHttp.MAX_UPLOAD_BYTES then
        return json_error(413, "单文件上传不能超过 50 MiB")
    end

    -- 阶段 1（短锁）：校验项目归属、解析目标路径、快照全部项目路径列表用于锁外 du（不提前写盘产生副作用）。
    local prep = service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return { err = json_error(err_status or 503, err_msg or "应用服务暂不可用") }
        end
        local ok_proj, _, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj then
            return { err = json_error(404, "项目不存在或已删除") }
        end
        local wb_err = guard_workbench_write(app, item)
        if wb_err then
            return { err = wb_err }
        end

        local target_dir, target_name, display_name, create_only
        if scope == "attachment" then
            local safe_name = sanitize_attachment_name(query.filename)
            local prefix = random_hex16()
            target_dir = ATTACHMENTS_DIR
            target_name = prefix .. "-" .. safe_name
            display_name = safe_name
            create_only = true
        else
            local rel_dir = normalize_rel_path(query.dir or "", true)
            if not rel_dir then
                return { err = json_error(400, "上传目标目录无效") }
            end
            local filename = query.filename or ""
            if not Workspace.valid_name(filename) then
                return { err = json_error(400, "上传文件名无效") }
            end
            target_dir = rel_dir
            target_name = filename
            display_name = filename
            create_only = not overwrite
        end

        local storage_entries = Projects.storage_projects(app)
        return {
            project_id = item.id,
            storage_key = item.storage_key,
            target_dir = target_dir,
            target_name = target_name,
            display_name = display_name,
            create_only = create_only,
            storage_entries = storage_entries,
        }
    end)
    if prep.err then
        return prep.err
    end

    -- 阶段 2（完全锁外）：执行个人软配额检查，不阻塞该用户对话。
    -- 配额本为软限制：du 超时或偶发统计失败时记日志放行，避免大项目用户被误伤为完全无法上传。
    local ok_quota, quota_or_err = pcall(function()
        local limit_mib = Storage.limit()
        local used_bytes = Storage.measure(prep.storage_entries)
        return used_bytes + expected_length <= limit_mib * 1024 * 1024
    end)
    if not ok_quota then
        log.failure("agent.files_http", "quota_skip user=" .. tostring(identity.user_id), quota_or_err)
    elseif not quota_or_err then
        return json_error(413, "上传后将超出个人云端存储上限")
    end

    -- 阶段 3（短锁）：复核项目仍未删除、打开临时文件并登记在途流。
    return service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return json_error(err_status or 503, err_msg or "应用服务暂不可用")
        end
        local ok_proj, _, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj or item.storage_key ~= prep.storage_key then
            return json_error(404, "项目已删除，上传已取消")
        end
        local wb_err = guard_workbench_write(app, item)
        if wb_err then
            return wb_err
        end

        local tmp_dir = Workspace.tmp_dir(config.tools.workspace_root)
        local ok_mk, mk_err = pcall(Workspace.mkdir, tmp_dir)
        if not ok_mk then
            log.failure("agent.files_http", "mkdir tmp_dir", mk_err)
            return json_error(500, "无法准备上传临时目录")
        end
        local token = random_hex16()
        local tmp_path = tmp_dir .. "/up-" .. token .. ".tmp"
        local file, open_err = io.open(tmp_path, "wb")
        if not file then
            log.failure("agent.files_http", "open tmp_file", open_err)
            return json_error(500, "无法创建上传临时文件")
        end

        register_stream(service, app, {
            id = stream_id,
            kind = "upload",
            user_id = identity.user_id,
            username = identity.username,
            project_id = item.id,
            storage_key = item.storage_key,
            scope = scope,
            target_dir = prep.target_dir,
            target_name = prep.target_name,
            display_name = prep.display_name,
            create_only = prep.create_only,
            expected_length = expected_length,
            tmp_path = tmp_path,
            file = file,
            bytes = 0,
            head = "",
        })
        return { mode = "upload" }
    end)
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param stream_id string
---@param query table<string, string>
---@return table
local function open_content(service, context, identity, stream_id, query)
    local filesystem = require("agent_filesystem")
    local Projects = require("agent.projects")
    local project_id = query.project_id or ""
    if project_id == "" then
        return json_error(400, "缺少 project_id 参数")
    end
    local rel_path = normalize_rel_path(query.path, false)
    if not rel_path then
        return json_error(400, "文件路径无效")
    end
    local mode = query.mode or "download"
    if mode ~= "preview" and mode ~= "download" then
        return json_error(400, "无效的读取模式 mode")
    end

    return service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return json_error(err_status or 503, err_msg or "应用服务暂不可用")
        end
        local ok_proj, project_root, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj then
            return json_error(404, "项目不存在或已删除")
        end
        local reader, _, fs_code = filesystem.open_read(project_root, rel_path)
        if not reader then
            local st, msg = map_fs_error(fs_code)
            return json_error(st, msg)
        end
        local size = reader:size()
        local headers = {
            ["x-content-type-options"] = "nosniff",
            ["cache-control"] = "private, no-store",
            ["content-security-policy"] = "sandbox",
        }

        if mode == "preview" then
            local head, read_err = reader:read(SNIFF_HEAD_BYTES)
            if read_err then
                pcall(reader.close, reader)
                return json_error(500, "读取文件失败")
            end
            head = head or ""
            local mime, kind = FilesHttp.sniff_head(head)
            if kind == "video" then
                pcall(reader.close, reader)
                return json_error(415, "视频文件暂不支持在线预览，请下载查看")
            end
            if kind == "image" then
                if size > FilesHttp.MAX_PREVIEW_IMAGE_BYTES then
                    pcall(reader.close, reader)
                    return json_error(415, "图片超过 5 MiB 预览上限，请下载查看")
                end
                headers["content-type"] = mime
                register_stream(service, app, {
                    id = stream_id,
                    kind = "download",
                    user_id = identity.user_id,
                    username = identity.username,
                    project_id = item.id,
                    reader = reader,
                    prefetched = head,
                    total_size = size,
                    sent_bytes = 0,
                })
                return {
                    mode = "download",
                    status = 200,
                    content_length = size,
                    headers = headers,
                }
            end
            if size > FilesHttp.MAX_PREVIEW_TEXT_BYTES then
                pcall(reader.close, reader)
                return json_error(415, "文件超过 256 KiB 在线预览上限，请下载完整文件查看。")
            end
            local chunks = { head }
            local remaining = size - #head
            while remaining > 0 do
                local piece, piece_err = reader:read(math.min(READ_CHUNK_BYTES, remaining))
                if piece_err then
                    pcall(reader.close, reader)
                    return json_error(500, "读取文件失败")
                end
                if not piece then break end
                chunks[#chunks + 1] = piece
                remaining = remaining - #piece
            end
            pcall(reader.close, reader)
            local body = table.concat(chunks)
            if body:find("%z") or not utf8.len(body) then
                return json_error(415, "二进制文件不支持在线预览，请下载查看")
            end
            headers["content-type"] = "text/plain; charset=utf-8"
            return {
                done = true,
                status = 200,
                headers = headers,
                body = body,
            }
        end

        local basename = rel_path:match("([^/]+)$") or "download"
        headers["content-type"] = "application/octet-stream"
        headers["content-disposition"] = build_content_disposition(basename)
        register_stream(service, app, {
            id = stream_id,
            kind = "download",
            user_id = identity.user_id,
            username = identity.username,
            project_id = item.id,
            reader = reader,
            prefetched = nil,
            total_size = size,
            sent_bytes = 0,
        })
        return {
            mode = "download",
            status = 200,
            content_length = size,
            headers = headers,
        }
    end)
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param query table<string, string>
---@return table
local function handle_delete(service, context, identity, query)
    local filesystem = require("agent_filesystem")
    local Projects = require("agent.projects")
    local project_id = query.project_id or ""
    if project_id == "" then
        return json_error(400, "缺少 project_id 参数")
    end
    local rel_path = normalize_rel_path(query.path, false)
    if not rel_path then
        return json_error(400, "待删除路径无效")
    end
    return service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return json_error(err_status or 503, err_msg or "应用服务暂不可用")
        end
        local ok_proj, project_root, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj then
            return json_error(404, "项目不存在或已删除")
        end
        local wb_err = guard_workbench_write(app, item)
        if wb_err then
            return wb_err
        end
        local ok_rm, _, fs_code = filesystem.remove_in_root(project_root, rel_path)
        if not ok_rm then
            local st, msg = map_fs_error(fs_code)
            return json_error(st, msg)
        end
        return json_response(200, { deleted = true, path = rel_path })
    end)
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param query table<string, string>
---@return table
local function handle_list(service, context, identity, query)
    local filesystem = require("agent_filesystem")
    local Projects = require("agent.projects")
    local project_id = query.project_id or ""
    if project_id == "" then
        return json_error(400, "缺少 project_id 参数")
    end
    local rel_dir = normalize_rel_path(query.path or "", true)
    if not rel_dir then
        return json_error(400, "目录路径无效")
    end
    return service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return json_error(err_status or 503, err_msg or "应用服务暂不可用")
        end
        local ok_proj, project_root, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj then
            return json_error(404, "项目不存在或已删除")
        end
        local listed, _, fs_code = filesystem.list_dir_in_root(project_root, rel_dir, FilesHttp.MAX_LIST_ENTRIES)
        if not listed then
            local st, msg = map_fs_error(fs_code)
            return json_error(st, msg)
        end
        local entries = {}
        for _, raw in ipairs(listed.entries or {}) do
            local entry_path = rel_dir ~= "" and (rel_dir .. "/" .. raw.name) or raw.name
            entries[#entries + 1] = {
                name = raw.name,
                path = entry_path,
                kind = raw.kind,
                size_bytes = raw.size_bytes or 0,
                mtime = raw.mtime or 0,
            }
        end
        table.sort(entries, function(a, b)
            local a_dir = a.kind == "dir"
            local b_dir = b.kind == "dir"
            if a_dir ~= b_dir then
                return a_dir
            end
            local al, bl = a.name:lower(), b.name:lower()
            if al ~= bl then
                return al < bl
            end
            return a.name < b.name
        end)
        return json_response(200, {
            project_id = item.id,
            path = rel_dir,
            entries = entries,
            truncated = listed.truncated == true,
        })
    end)
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param stream_id string
---@param meta table
---@param query table<string, string>
---@return table
local function open_mkdir(service, context, identity, stream_id, meta, query)
    local Projects = require("agent.projects")
    local project_id = query.project_id or ""
    if project_id == "" then
        return json_error(400, "缺少 project_id 参数")
    end
    local expected_length = math.tointeger(meta.content_length) or 0
    if expected_length < 0 then
        return json_error(400, "无效的请求大小")
    end
    if expected_length > MAX_JSON_BODY_BYTES then
        return json_error(413, "新建目录请求体过大")
    end
    return service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return json_error(err_status or 503, err_msg or "应用服务暂不可用")
        end
        local ok_proj, _, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj then
            return json_error(404, "项目不存在或已删除")
        end
        local wb_err = guard_workbench_write(app, item)
        if wb_err then
            return wb_err
        end
        register_stream(service, app, {
            id = stream_id,
            kind = "json_mkdir",
            user_id = identity.user_id,
            username = identity.username,
            project_id = item.id,
            storage_key = item.storage_key,
            chunks = {},
            bytes = 0,
        })
        return { mode = "upload" }
    end)
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param stream_id string
---@param query table<string, string>
---@return table
local function open_archive(service, context, identity, stream_id, query)
    local archive = require("agent_archive")
    local Projects = require("agent.projects")
    local project_id = query.project_id or ""
    if project_id == "" then
        return json_error(400, "缺少 project_id 参数")
    end
    local rel_dir = normalize_rel_path(query.path or "", true)
    if not rel_dir then
        return json_error(400, "导出目录路径无效")
    end

    -- 阶段 1（短锁）：校验项目并拿到目录快照。
    local prep = service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return { err = json_error(err_status or 503, err_msg or "应用服务暂不可用") }
        end
        local ok_proj, project_root, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj then
            return { err = json_error(404, "项目不存在或已删除") }
        end
        return {
            project_id = item.id,
            storage_key = item.storage_key,
            project_root = project_root,
            display_name = item.display_name,
        }
    end)
    if prep.err then
        return prep.err
    end

    -- 阶段 2（完全锁外）：按每批 64 项增量扫描并步间 yield，超限直接返回 413。
    local scanner, _, open_code = archive.open_tree_scanner(
        prep.project_root,
        rel_dir,
        FilesHttp.MAX_ARCHIVE_FILES,
        FilesHttp.MAX_ARCHIVE_BYTES
    )
    if not scanner then
        local st, msg = map_fs_error(open_code)
        return json_error(st, msg)
    end
    while true do
        if not service.available then
            pcall(scanner.close, scanner)
            return json_error(503, "应用服务已下线")
        end
        local state, _, step_code = scanner:step(ARCHIVE_SCAN_STEP_ENTRIES)
        if not state then
            pcall(scanner.close, scanner)
            if step_code == "TOO_MANY_FILES" then
                return json_error(413, "导出目录文件数量超过上限（最多 10000 个文件）")
            end
            if step_code == "TOO_LARGE" then
                return json_error(413, "导出目录总大小超过上限（最大 256 MiB）")
            end
            local st, msg = map_fs_error(step_code)
            return json_error(st, msg)
        end
        if state.done then
            break
        end
        skynet.yield()
    end
    pcall(scanner.close, scanner)

    -- 阶段 3（短锁）：复核项目仍存在并打开增量 .tar.gz 写入器登记在途流。
    return service:_run_locked(identity.user_id, function()
        if not service.available then
            return json_error(503, "应用服务已下线")
        end
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return json_error(err_status or 503, err_msg or "应用服务暂不可用")
        end
        local ok_proj, project_root, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj or item.storage_key ~= prep.storage_key then
            return json_error(404, "项目已删除，导出已取消")
        end
        local writer, _, writer_code = archive.open_tar_gz_writer(project_root, rel_dir, {
            max_files = FilesHttp.MAX_ARCHIVE_FILES,
            max_total_bytes = FilesHttp.MAX_ARCHIVE_BYTES,
        })
        if not writer then
            local st, msg = map_fs_error(writer_code)
            return json_error(st, msg)
        end
        local base_name
        if rel_dir ~= "" then
            base_name = rel_dir:match("([^/]+)$") or "archive"
        else
            base_name = sanitize_attachment_name(item.display_name or item.cloud_project or "project")
        end
        local archive_filename = base_name .. ".tar.gz"
        register_stream(service, app, {
            id = stream_id,
            kind = "archive",
            user_id = identity.user_id,
            username = identity.username,
            project_id = item.id,
            writer = writer,
        })
        return {
            mode = "download",
            status = 200,
            headers = {
                ["content-type"] = "application/gzip",
                ["content-disposition"] = build_content_disposition(archive_filename),
                ["x-content-type-options"] = "nosniff",
                ["cache-control"] = "private, no-store",
                ["content-security-policy"] = "sandbox",
            },
        }
    end)
end

local function format_export_time(ms)
    local sec = math.floor((tonumber(ms) or 0) / 1000)
    if sec <= 0 then return "" end
    return os.date("%Y-%m-%d %H:%M:%S", sec)
end

local EXPORT_TOOL_OUTPUT_MAX_BYTES = 2048

---@param stream table
---@param row table
---@param out string[]
local function append_export_row(stream, row, out)
    local ok_dec, d = pcall(cjson.decode, row.payload)
    if not ok_dec or type(d) ~= "table" then return end
    local enum = require("enum")
    local kind = row.kind
    if kind == "ask" then
        stream.assistant_opened = false
        local ts = format_export_time(d.time or row.created_at)
        out[#out + 1] = ts ~= "" and ("## 用户（" .. ts .. "）\n\n") or "## 用户\n\n"
        if type(d.text) == "string" and d.text ~= "" then
            out[#out + 1] = d.text .. "\n\n"
        end
        if type(d.attachments) == "table" and #d.attachments > 0 then
            for _, att in ipairs(d.attachments) do
                if type(att) == "table" then
                    local label = att.kind == "image" and "图片附件"
                        or (att.kind == "video" and "视频附件" or "文件附件")
                    out[#out + 1] = string.format("- %s：`%s`\n", label, tostring(att.name or att.path or "attachment"))
                end
            end
            out[#out + 1] = "\n"
        end
    elseif kind == "steer" then
        if type(d.text) == "string" and d.text ~= "" then
            out[#out + 1] = "> **中途补充**：" .. d.text:gsub("\r?\n", "\n> ") .. "\n\n"
        end
    elseif kind == "response" then
        if not stream.assistant_opened then
            stream.assistant_opened = true
            out[#out + 1] = "## 助手\n\n"
        end
        if type(d.text) == "string" and d.text ~= "" then
            out[#out + 1] = d.text .. "\n\n"
        end
        if type(d.calls) == "table" and #d.calls > 0 then
            for _, call in ipairs(d.calls) do
                if type(call) == "table" and type(call.name) == "string" then
                    out[#out + 1] = string.format("- 调用工具：`%s`\n", call.name)
                end
            end
            out[#out + 1] = "\n"
        end
    elseif kind == "result" or kind == "external_tool_result" then
        if not stream.assistant_opened then
            stream.assistant_opened = true
            out[#out + 1] = "## 助手\n\n"
        end
        local tool = type(d.tool) == "table" and d.tool or nil
        local result = type(d.result) == "table" and d.result or nil
        local name = tool and tostring(tool.name or "") or ""
        local status = tool and tostring(tool.status or "") or
            (result and result.ok == false and "failed" or "completed")
        if name ~= "" then
            out[#out + 1] = string.format("- 工具结果（`%s`）：%s\n", name, status)
        end
        local detail = result and (result.error or result.output) or nil
        if type(detail) == "string" and detail:match("%S") then
            local truncated = detail
            if #truncated > EXPORT_TOOL_OUTPUT_MAX_BYTES then
                truncated = require("agent.tools").truncate_utf8(truncated, EXPORT_TOOL_OUTPUT_MAX_BYTES) .. "\n…（已截断）"
            end
            out[#out + 1] = "\n```text\n" .. truncated:gsub("```", "'''") .. "\n```\n\n"
        elseif name ~= "" then
            out[#out + 1] = "\n"
        end
    elseif kind == "external_tool_start" then
        if not stream.assistant_opened then
            stream.assistant_opened = true
            out[#out + 1] = "## 助手\n\n"
        end
        local tool = type(d.tool) == "table" and d.tool or nil
        local name = tool and type(tool.name) == "string" and tool.name ~= "" and tool.name or ""
        if name ~= "" then
            out[#out + 1] = string.format("- 调用工具：`%s`\n\n", name)
        end
    elseif kind == "compaction" then
        if d.status == "completed" then
            out[#out + 1] = "> *已自动压缩上下文*\n\n"
        end
    elseif kind == "finish" then
        if not stream.assistant_opened and type(d.content) == "string" and d.content ~= "" then
            stream.assistant_opened = true
            out[#out + 1] = "## 助手\n\n" .. d.content .. "\n\n"
        end
        if d.status == enum.message_status.cancelled then
            out[#out + 1] = "*（本轮任务已停止）*\n\n"
        elseif d.status == enum.message_status.failed then
            local msg = type(d.error) == "table" and tostring(d.error.message or "请求失败") or "请求失败"
            out[#out + 1] = "*（本轮任务失败：" .. msg .. "）*\n\n"
        end
        out[#out + 1] = "---\n\n"
        stream.assistant_opened = false
    end
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param stream_id string
---@param query table<string, string>
---@return table
local function open_session_export(service, context, identity, stream_id, query)
    local session_id = query.session_id
    if type(session_id) ~= "string" or session_id == "" or #session_id > 128 or not session_id:match("^[%w_-]+$") then
        return json_error(400, "会话标识无效")
    end
    return service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return json_error(err_status or 503, err_msg or "应用服务暂不可用")
        end
        local session = app.sessions[session_id]
        if not session then
            return json_error(404, "会话不存在")
        end
        local title = type(session.title) == "string" and session.title ~= "" and session.title or "会话"
        local cloud_project = type(session.cloud_project) == "string" and session.cloud_project or ""
        local filename = sanitize_attachment_name(title) .. ".md"
        register_stream(service, app, {
            id = stream_id,
            kind = "session_export",
            user_id = identity.user_id,
            username = identity.username,
            session_id = session_id,
            title = title,
            cloud_project = cloud_project,
            after_seq = 0,
            header_sent = false,
            assistant_opened = false,
        })
        return {
            mode = "download",
            status = 200,
            headers = {
                ["content-type"] = "text/markdown; charset=utf-8",
                ["content-disposition"] = build_content_disposition(filename),
                ["x-content-type-options"] = "nosniff",
                ["cache-control"] = "private, no-store",
                ["content-security-policy"] = "sandbox",
            },
        }
    end)
end

local function json_array(list)
    return setmetatable(list or {}, cjson.array_mt)
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param query table<string, string>
---@return table
local function handle_changes(service, context, identity, query)
    local config = require("etc.cfg").agent
    local Projects = require("agent.projects")
    local Workspace = require("agent.workspace")
    local GitCheckpoint = require("agent.git_checkpoint")
    local project_id = query.project_id or ""
    if project_id == "" then
        return json_error(400, "缺少 project_id 参数")
    end
    local base_id = query.base or ""
    if base_id ~= "" and base_id ~= "baseline" and not GitCheckpoint.valid_id(base_id) then
        return json_error(400, "检查点标识无效")
    end

    -- 阶段 1（短锁）：校验项目归属并获取物理目录，随后在锁外执行 git diff，避免阻塞对话与停止操作。
    local prep = service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return { err = json_error(err_status or 503, err_msg or "应用服务暂不可用") }
        end
        local ok_proj, project_root, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj or not item or not item.storage_key then
            return { err = json_error(404, "项目不存在或已删除") }
        end
        return {
            project_id = item.id,
            project_root = project_root,
            repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, identity.user_id, item.storage_key),
        }
    end)
    if prep.err then
        return prep.err
    end

    local ok_diff, res = pcall(GitCheckpoint.list_changes, prep.project_root, prep.repo_dir, base_id)
    if not ok_diff then
        log.failure("agent.files_http", "changes project=" .. project_id, res)
        return json_error(500, "读取项目改动汇总失败")
    end
    if res.ok == false and res.not_found then
        return json_error(404, res.error or "目标检查点不存在或已过期")
    end
    return json_response(200, {
        project_id = prep.project_id,
        has_baseline = res.has_baseline == true,
        base_checkpoint_id = res.base_checkpoint_id or "",
        checkpoints = json_array(res.checkpoints),
        files = json_array(res.files),
        total_additions = res.total_additions or 0,
        total_deletions = res.total_deletions or 0,
        restored_count = res.restored_count or 0,
        deleted_count = res.deleted_count or 0,
        tree_id = res.tree_id or "",
        skipped_paths = json_array(res.skipped_paths),
        skipped_total = res.skipped_total or 0,
        skipped_truncated = res.skipped_truncated == true,
        truncated = res.truncated == true,
    })
end

---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param query table<string, string>
---@return table
local function handle_change_diff(service, context, identity, query)
    local config = require("etc.cfg").agent
    local Projects = require("agent.projects")
    local Workspace = require("agent.workspace")
    local GitCheckpoint = require("agent.git_checkpoint")
    local project_id = query.project_id or ""
    if project_id == "" then
        return json_error(400, "缺少 project_id 参数")
    end
    local rel_path = normalize_rel_path(query.path or "", false)
    if not rel_path then
        return json_error(400, "文件路径无效")
    end
    local old_path = nil
    if query.old_path ~= nil and query.old_path ~= "" then
        old_path = normalize_rel_path(query.old_path, false)
        if not old_path then
            return json_error(400, "原文件路径无效")
        end
    end
    local base_id = query.base or ""
    if base_id ~= "" and base_id ~= "baseline" and not GitCheckpoint.valid_id(base_id) then
        return json_error(400, "检查点标识无效")
    end
    local tree_id = query.tree_id or ""
    if #tree_id ~= 40 or not tree_id:match("^[0-9a-f]+$") then
        return json_error(400, "缺少或无效的 tree_id 参数")
    end

    local prep = service:_run_locked(identity.user_id, function()
        local app, err_status, err_msg = service:_ensure_app(context, identity)
        if not app then
            return { err = json_error(err_status or 503, err_msg or "应用服务暂不可用") }
        end
        local ok_proj, project_root, item = pcall(Projects.by_id, app, project_id)
        if not ok_proj or not item or not item.storage_key then
            return { err = json_error(404, "项目不存在或已删除") }
        end
        return {
            project_id = item.id,
            project_root = project_root,
            repo_dir = Workspace.checkpoint_repo(config.tools.workspace_root, identity.user_id, item.storage_key),
        }
    end)
    if prep.err then
        return prep.err
    end

    local ok_diff, res = pcall(GitCheckpoint.file_diff, prep.project_root, prep.repo_dir, rel_path, base_id, {
        tree_id = tree_id,
        old_path = old_path,
    })
    if not ok_diff then
        log.failure("agent.files_http", "change_diff project=" .. project_id .. " path=" .. rel_path, res)
        return json_error(500, "生成文件差异失败")
    end
    if res.ok == false and res.not_found then
        return json_error(404, res.error or "目标检查点不存在或已过期")
    end
    if res.ok == false and res.conflict then
        return json_error(409, res.error or "当前改动视图已过期，请刷新改动汇总")
    end
    return json_response(200, {
        project_id = prep.project_id,
        base_checkpoint_id = res.base_checkpoint_id or "",
        tree_id = res.tree_id or tree_id,
        path = res.path,
        operation = res.operation or "update",
        additions = res.additions or 0,
        deletions = res.deletions or 0,
        binary = res.binary == true,
        truncated = res.truncated == true,
        unified_diff = res.unified_diff or "",
    })
end

---处理 Gateway 转发的统一文件 HTTP 开启请求。
---@param service agent.Service
---@param context base.CommandContext
---@param identity table
---@param stream_id string
---@param meta table
---@return table
function FilesHttp.open(service, context, identity, stream_id, meta)
    if not service.available then
        return json_error(503, "应用服务已下线")
    end
    local query = parse_query(meta.query)
    if not query then
        return json_error(400, "请求查询参数编码无效")
    end
    local method, path = meta.method, meta.path
    if method == "GET" and path == "/files" then
        return handle_list(service, context, identity, query)
    end
    if method == "GET" and path == "/files/changes" then
        return handle_changes(service, context, identity, query)
    end
    if method == "GET" and path == "/files/change-diff" then
        return handle_change_diff(service, context, identity, query)
    end
    if method == "POST" and path == "/files/mkdir" then
        return open_mkdir(service, context, identity, stream_id, meta, query)
    end
    if method == "POST" and path == "/files/upload" then
        return open_upload(service, context, identity, stream_id, meta, query)
    end
    if method == "GET" and path == "/files/content" then
        return open_content(service, context, identity, stream_id, query)
    end
    if method == "GET" and path == "/files/archive" then
        return open_archive(service, context, identity, stream_id, query)
    end
    if method == "GET" and path == "/sessions/export" then
        return open_session_export(service, context, identity, stream_id, query)
    end
    if method == "DELETE" and path == "/files" then
        return handle_delete(service, context, identity, query)
    end
    return json_error(404, "未知文件接口路径")
end

---处理上传分块写入（完全在用户锁外执行，不阻塞该用户对话）。
---@param service agent.Service
---@param stream_id string
---@param chunk string
---@return table
function FilesHttp.write(service, stream_id, chunk)
    local stream = service.http_streams[stream_id]
    if not stream or (stream.kind ~= "upload" and stream.kind ~= "json_mkdir") or stream.aborted or not service.available then
        if stream then abort_stream(service, stream) end
        return json_error(404, "上传任务已中止或不存在")
    end
    stream.last_active = skynet.now()
    if stream.kind == "json_mkdir" then
        stream.bytes = stream.bytes + #chunk
        if stream.bytes > MAX_JSON_BODY_BYTES then
            abort_stream(service, stream)
            return json_error(413, "新建目录请求体过大")
        end
        stream.chunks[#stream.chunks + 1] = chunk
        return { ok = true }
    end
    stream.bytes = stream.bytes + #chunk
    if stream.bytes > FilesHttp.MAX_UPLOAD_BYTES then
        abort_stream(service, stream)
        return json_error(413, "单文件上传不能超过 50 MiB")
    end
    if #stream.head < SNIFF_HEAD_BYTES and #chunk > 0 then
        local need = SNIFF_HEAD_BYTES - #stream.head
        stream.head = stream.head .. chunk:sub(1, need)
    end
    if stream.scope == "attachment" and #stream.head >= 12 then
        local _, kind = FilesHttp.sniff_head(stream.head)
        if kind == "image" and stream.bytes > FilesHttp.MAX_ATTACHMENT_IMAGE_BYTES then
            abort_stream(service, stream)
            return json_error(413, "单张聊天图片不能超过 2 MiB")
        end
    end
    local ok_write = stream.file and stream.file:write(chunk)
    if not ok_write then
        abort_stream(service, stream)
        return json_error(500, "写入上传临时文件失败")
    end
    return { ok = true }
end

---处理上传完成并原子提交到项目目录（短锁内执行，防删项目后重建僵尸目录）。
---@param service agent.Service
---@param stream_id string
---@return table
function FilesHttp.finish(service, stream_id)
    local filesystem = require("agent_filesystem")
    local Projects = require("agent.projects")
    local Workspace = require("agent.workspace")
    local stream = service.http_streams[stream_id]
    if not stream or (stream.kind ~= "upload" and stream.kind ~= "json_mkdir") then
        return json_error(404, "上传任务已中止或不存在")
    end
    if stream.kind == "json_mkdir" then
        return service:_run_locked(stream.user_id, function()
            if service.http_streams[stream_id] ~= stream or stream.aborted or not service.available or stream.app.closed then
                abort_stream(service, stream)
                return json_error(404, "目标项目已删除或请求已中止")
            end
            unregister_stream(service, stream)
            stream.aborted = true
            local body = table.concat(stream.chunks)
            local ok_json, payload = pcall(cjson.decode, body)
            if not ok_json or type(payload) ~= "table" then
                return json_error(400, "新建目录参数不是合法 JSON")
            end
            local rel_dir = normalize_rel_path(payload.dir or "", true)
            if not rel_dir then
                return json_error(400, "父目录路径无效")
            end
            local name = payload.name
            if not Workspace.valid_name(name) then
                return json_error(400, "目录名无效")
            end
            local ok_proj, project_root, item = pcall(Projects.by_id, stream.app, stream.project_id)
            if not ok_proj or item.storage_key ~= stream.storage_key then
                return json_error(404, "目标项目已删除")
            end
            local wb_err = guard_workbench_write(stream.app, item)
            if wb_err then
                return wb_err
            end
            local ok_mk, _, fs_code = filesystem.mkdir_in_root(project_root, rel_dir, name, { exist_ok = false })
            if not ok_mk then
                if fs_code == "EEXIST" then
                    return json_error(409, "目标目录或文件已存在")
                end
                local st, msg = map_fs_error(fs_code)
                return json_error(st, msg)
            end
            local created_path = rel_dir ~= "" and (rel_dir .. "/" .. name) or name
            return json_response(201, {
                created = true,
                name = name,
                path = created_path,
            })
        end)
    end
    return service:_run_locked(stream.user_id, function()
        if service.http_streams[stream_id] ~= stream or stream.aborted or not service.available or stream.app.closed then
            abort_stream(service, stream)
            return json_error(404, "目标项目已删除或上传已中止")
        end
        if stream.file then
            local ok_call, closed = pcall(stream.file.close, stream.file)
            stream.file = nil
            if not ok_call or not closed then
                abort_stream(service, stream)
                return json_error(500, "提交上传文件失败")
            end
        end
        local ok_proj, project_root, item = pcall(Projects.by_id, stream.app, stream.project_id)
        if not ok_proj or item.storage_key ~= stream.storage_key then
            abort_stream(service, stream)
            return json_error(404, "目标项目已删除，上传未提交")
        end
        local wb_err = guard_workbench_write(stream.app, item)
        if wb_err then
            abort_stream(service, stream)
            return wb_err
        end
        local mime_type, kind = FilesHttp.sniff_head(stream.head)
        if stream.scope == "attachment" and kind == "image" and stream.bytes > FilesHttp.MAX_ATTACHMENT_IMAGE_BYTES then
            abort_stream(service, stream)
            return json_error(413, "单张聊天图片不能超过 2 MiB")
        end
        if stream.scope == "attachment" then
            local ok_dir, _, dir_code = filesystem.mkdir_in_root(project_root, "", ATTACHMENTS_DIR, { exist_ok = true })
            if not ok_dir then
                abort_stream(service, stream)
                local st, msg = map_fs_error(dir_code)
                return json_error(st, msg)
            end
        end
        local ok_commit, _, fs_code = filesystem.commit_file(
            stream.tmp_path,
            project_root,
            stream.target_dir,
            stream.target_name,
            { create_only = stream.create_only }
        )
        if not ok_commit then
            abort_stream(service, stream)
            local st, msg = map_fs_error(fs_code)
            return json_error(st, msg)
        end
        -- 提交成功后临时文件已被原子 renameat 移走，仅注销流记录不再删原路径。
        stream.tmp_path = nil
        stream.aborted = true
        unregister_stream(service, stream)
        local rel_path = stream.target_dir ~= ""
            and (stream.target_dir .. "/" .. stream.target_name)
            or stream.target_name
        return json_response(201, {
            name = stream.display_name,
            path = rel_path,
            kind = kind,
            mime_type = mime_type,
            size_bytes = stream.bytes,
        })
    end)
end

---处理下行文件与增量归档分块读取（完全在用户锁外执行）。
---@param service agent.Service
---@param stream_id string
---@return table
function FilesHttp.read(service, stream_id)
    local stream = service.http_streams[stream_id]
    if not stream
        or (stream.kind ~= "download" and stream.kind ~= "archive" and stream.kind ~= "session_export")
        or stream.aborted or not service.available then
        if stream then abort_stream(service, stream) end
        return { error = "下载任务已中止或不存在" }
    end
    if stream.kind == "session_export" then
        local Store = require("agent.persistence")
        local RewindFilter = require("rewind_filter")
        local out = {}
        if not stream.header_sent then
            stream.header_sent = true
            out[#out + 1] = "# " .. stream.title .. "\n\n"
            if stream.cloud_project ~= "" then
                out[#out + 1] = "- 项目：" .. stream.cloud_project .. "\n"
            end
            out[#out + 1] = "- 会话 ID：" .. stream.session_id .. "\n\n---\n\n"
        end
        if stream.export_ranges == nil then
            -- 先锁定当前最大物理序号 max_seq，再读重发记录并按 max_seq 裁剪，保证与并发重发无锁一致。
            local ok_max, max_seq = pcall(Store.find_session_max_seq, stream.user_id, stream.session_id)
            if not ok_max or type(max_seq) ~= "number" then
                abort_stream(service, stream)
                return { error = "读取会话历史失败" }
            end
            local ok_rw, rewinds = pcall(Store.find_session_rewinds, stream.user_id, stream.session_id)
            if not ok_rw or type(rewinds) ~= "table" then
                abort_stream(service, stream)
                return { error = "读取会话历史失败" }
            end
            local ranges, rw_err = RewindFilter.compute_ranges(rewinds, max_seq)
            if not ranges then
                log.failure("agent.files_http", "session_export_rewind session=" .. stream.session_id, rw_err)
                abort_stream(service, stream)
                return { error = "会话历史重发记录损坏，无法导出" }
            end
            stream.export_ranges = ranges
            stream.range_index = 1
            stream.after_seq = ranges[1] and (ranges[1].from - 1) or 0
        end
        while true do
            if stream.aborted or not service.available then
                abort_stream(service, stream)
                return { error = "导出任务已中止" }
            end
            local seg = stream.export_ranges[stream.range_index]
            if not seg then
                abort_stream(service, stream)
                return { chunk = table.concat(out), eof = true }
            end
            stream.last_active = skynet.now()
            local ok_rows, rows = pcall(Store.find_history_seq_page, stream.user_id, stream.session_id,
                stream.after_seq, 64, seg.to)
            if not ok_rows or type(rows) ~= "table" then
                abort_stream(service, stream)
                return { error = "读取会话历史失败" }
            end
            for _, row in ipairs(rows) do
                if math.type(row.seq) == "integer" and row.seq > stream.after_seq then
                    stream.after_seq = row.seq
                end
                append_export_row(stream, row, out)
            end
            if #rows < 64 or stream.after_seq >= seg.to then
                stream.range_index = stream.range_index + 1
                local next_seg = stream.export_ranges[stream.range_index]
                if next_seg then
                    stream.after_seq = next_seg.from - 1
                end
            end
            if not stream.export_ranges[stream.range_index] then
                abort_stream(service, stream)
                return { chunk = table.concat(out), eof = true }
            end
            local chunk = table.concat(out)
            if #chunk > 0 then
                return { chunk = chunk, eof = false }
            end
            skynet.yield()
        end
    end
    if stream.kind == "archive" then
        while true do
            if stream.aborted or not service.available then
                abort_stream(service, stream)
                return { error = "导出任务已中止" }
            end
            stream.last_active = skynet.now()
            local chunk, eof_or_err, code = stream.writer:read_chunk(
                ARCHIVE_READ_MAX_OUTPUT_BYTES,
                ARCHIVE_READ_MAX_INPUT_BYTES,
                ARCHIVE_READ_MAX_ENTRIES
            )
            if chunk == nil then
                abort_stream(service, stream)
                return { error = tostring(eof_or_err or code or "归档导出失败") }
            end
            if eof_or_err == true then
                abort_stream(service, stream)
                return { chunk = chunk, eof = true }
            end
            if #chunk > 0 then
                return { chunk = chunk, eof = false }
            end
            skynet.yield()
        end
    end
    stream.last_active = skynet.now()
    local prefix = stream.prefetched
    stream.prefetched = nil
    local prefix_len = prefix and #prefix or 0
    local remaining = math.max(0, stream.total_size - stream.sent_bytes - prefix_len)
    local need = math.min(READ_CHUNK_BYTES - prefix_len, remaining)
    local piece, read_err
    if need > 0 then
        piece, read_err = stream.reader:read(need)
        if read_err then
            abort_stream(service, stream)
            return { error = "读取文件失败" }
        end
    end
    local chunk = (prefix or "") .. (piece or "")
    stream.sent_bytes = stream.sent_bytes + #chunk
    local eof = (piece == nil and need > 0) or (stream.sent_bytes >= stream.total_size)
    if eof then
        abort_stream(service, stream)
    end
    return { chunk = chunk, eof = eof }
end

---处理 Gateway 发来的流中止清理。
---@param service agent.Service
---@param stream_id string
---@return boolean
function FilesHttp.abort(service, stream_id)
    local stream = service.http_streams[stream_id]
    if stream then
        abort_stream(service, stream)
    end
    return true
end

-- ============================================================================
-- 聊天附件服务端校验、多模态组装与持久化清洗
-- ============================================================================

---@param path string
---@return string
local function attachment_display_name(path)
    local file = path:match("^%.skynet%-attachments/([^/]+)$") or path
    local stripped = file:match("^%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%-(.+)$")
    return stripped or file
end

---发送聊天消息前校验附件路径列表并由服务端通过 O_NOFOLLOW 描述符重新派生真实类型、MIME 与字节数。
---@param project_root string
---@param attachment_paths string[]
---@return table[]? attachments
---@return integer|string image_count_or_err
---@return integer? video_count
function FilesHttp.inspect_chat_attachments(project_root, attachment_paths)
    local filesystem = require("agent_filesystem")
    if type(attachment_paths) ~= "table" then
        return nil, "附件列表格式无效"
    end
    if #attachment_paths > MAX_CHAT_ATTACHMENTS then
        return nil, string.format("单条消息最多附带 %d 个附件", MAX_CHAT_ATTACHMENTS)
    end
    local seen = {}
    local attachments = {}
    local image_count = 0
    local video_count = 0
    local total_image_bytes = 0
    for _, raw_path in ipairs(attachment_paths) do
        local rel_path = normalize_rel_path(raw_path, false)
        if not rel_path or not rel_path:match("^%.skynet%-attachments/[^/]+$") then
            return nil, "聊天附件路径必须位于项目 .skynet-attachments 目录下"
        end
        if seen[rel_path] then
            return nil, "附件列表包含重复路径"
        end
        seen[rel_path] = true
        local reader <close>, _, fs_code = filesystem.open_read(project_root, rel_path)
        if not reader then
            if fs_code == "ENOENT" then
                return nil, "附件文件不存在或已被删除，请重新上传"
            end
            return nil, "附件文件不可读取或包含非法符号链接"
        end
        local size_bytes = reader:size()
        local head, read_err = reader:read(SNIFF_HEAD_BYTES)
        if read_err then
            return nil, "读取附件文件头失败"
        end
        local mime_type, kind = FilesHttp.sniff_head(head or "")
        if kind == "image" then
            image_count = image_count + 1
            if image_count > MAX_CHAT_IMAGES then
                return nil, string.format("单条消息最多附带 %d 张图片", MAX_CHAT_IMAGES)
            end
            if size_bytes > MAX_ATTACHMENT_IMAGE_BYTES then
                return nil, "单张图片附件不能超过 2 MiB"
            end
            total_image_bytes = total_image_bytes + size_bytes
            if total_image_bytes > MAX_MESSAGE_IMAGE_BYTES then
                return nil, "单条消息图片总大小不能超过 4 MiB"
            end
        elseif kind == "video" then
            video_count = video_count + 1
            if video_count > MAX_CHAT_VIDEOS then
                return nil, string.format("单条消息最多附带 %d 个视频", MAX_CHAT_VIDEOS)
            end
            if size_bytes > MAX_UPLOAD_BYTES then
                return nil, "单个视频附件不能超过 50 MiB"
            end
        end
        attachments[#attachments + 1] = {
            name = attachment_display_name(rel_path),
            mime_type = mime_type,
            size_bytes = size_bytes,
            kind = kind,
            path = rel_path,
        }
    end
    return attachments, image_count, video_count
end

---@param project_root string?
---@param rel_path string
---@return string? bytes
---@return string? mime_type
local function read_attachment_image(project_root, rel_path)
    return require("agent.media_image").read_snapshot_image(project_root, rel_path)
end

---一次性组装稳定的用户多模态消息对象，发送后多轮工具循环复用内存副本，不重复读盘或改写前缀。
---@param project_root string?
---@param text string
---@param attachments table[]?
---@param opts { compacted?: boolean, keep_images?: boolean }?
---@return llm.Message
function FilesHttp.build_user_message(project_root, text, attachments, opts)
    text = type(text) == "string" and text or ""
    if type(attachments) ~= "table" or #attachments == 0 then
        return { role = "user", content = text, source = "user" }
    end
    local compacted = opts and opts.compacted == true
    local parts = {}
    local total_image_bytes = 0
    if text ~= "" then
        parts[#parts + 1] = { type = "input_text", text = text }
    end
    for _, att in ipairs(attachments) do
        local name = tostring(att.name or "attachment")
        local path = tostring(att.path or "")
        if att.kind == "image" then
            if compacted then
                parts[#parts + 1] = {
                    type = "input_text",
                    text = string.format("[历史图片附件（上下文压缩后已省略图像）: %s, 路径: /workspace/%s]", name, path),
                }
            else
                local data, mime = read_attachment_image(project_root, path)
                if data and mime then
                    parts[#parts + 1] = {
                        type = "input_text",
                        text = string.format("[图片附件: %s, 路径: /workspace/%s]", name, path),
                    }
                    parts[#parts + 1] = {
                        type = "input_image",
                        image_url = "data:" .. mime .. ";base64," .. encode_base64(data),
                    }
                    total_image_bytes = total_image_bytes + #data
                else
                    parts[#parts + 1] = {
                        type = "input_text",
                        text = string.format("[图片附件（原文件已删除）: %s, 路径: /workspace/%s]", name, path),
                    }
                end
            end
        elseif att.kind == "video" then
            parts[#parts + 1] = {
                type = "input_text",
                text = string.format(
                    "[视频附件: %s (%s, %d 字节), 路径: /workspace/%s — 请使用 inspect_video 先查看视频元信息，再按需抽帧查看画面]",
                    name, tostring(att.mime_type or "video/*"), math.tointeger(att.size_bytes) or 0, path
                ),
            }
        else
            parts[#parts + 1] = {
                type = "input_text",
                text = string.format("[文件附件: %s (%d 字节), 路径: /workspace/%s]",
                    name, math.tointeger(att.size_bytes) or 0, path),
            }
        end
    end
    return {
        role = "user",
        source = "user",
        content = parts,
        attachments = table.deep_copy(attachments),
        _text = text,
        _image_bytes = total_image_bytes,
        _images_compacted = compacted or nil,
        _keep_images = (opts and opts.keep_images == true) or nil,
    }
end

---在上下文压缩时将历史用户消息中的图片统一转为文字占位，保证内存与落库重启恢复一致。
---@param item llm.Message
---@return llm.Message
function FilesHttp.compact_user_message(item)
    if type(item) ~= "table" or item.role ~= "user" or item.source ~= "user" then
        return table.deep_copy(item)
    end
    if type(item.attachments) == "table" and #item.attachments > 0 then
        local text = type(item._text) == "string" and item._text or
            (type(item.content) == "string" and item.content or "")
        return FilesHttp.build_user_message(nil, text, item.attachments, { compacted = true })
    end
    local copy = table.deep_copy(item)
    if type(copy.content) == "table" then
        local parts = {}
        for _, part in ipairs(copy.content) do
            if type(part) == "table" and part.type == "input_image" then
                parts[#parts + 1] = { type = "input_text", text = "[历史图片附件（上下文压缩后已省略图像）]" }
            else
                parts[#parts + 1] = part
            end
        end
        copy.content = parts
    end
    copy._image_bytes = 0
    copy._images_compacted = true
    copy._keep_images = nil
    copy._turn_run_id = nil
    return copy
end

---剥离用户多模态消息里的 Base64 图片与所有 `_` 开头运行期内部字段，仅落库纯文本与 ChatAttachment[] 元数据（数据库零 Base64）。
---@param item llm.Message
---@return table
---深拷贝 JSON 兼容结构并保留 cjson.array_mt（防止空数组如 reasoning.summary=[] 退化为 {}）。
---@param value any
---@param seen table?
---@return any
local function deep_copy_json(value, seen)
    if type(value) ~= "table" then return value end
    seen = seen or {}
    if seen[value] then return seen[value] end
    local result = {}
    local mt = getmetatable(value)
    if type(mt) == "table" and (mt == cjson.array_mt or mt.__jsontype == "array") then
        setmetatable(result, mt)
    end
    seen[value] = result
    for k, v in pairs(value) do
        result[k] = deep_copy_json(v, seen)
    end
    return result
end

function FilesHttp.strip_for_persistence(item)
    if type(item) == "table" and item.role == "user" and item.source == "user"
        and type(item.attachments) == "table" and #item.attachments > 0 then
        local text = type(item._text) == "string" and item._text or
            (type(item.content) == "string" and item.content or "")
        return {
            role = "user",
            source = "user",
            content = text,
            attachments = table.deep_copy(item.attachments),
            keep_images = (item._keep_images == true or item.keep_images == true) or nil,
            images_compacted = (item._images_compacted == true or item.images_compacted == true) or nil,
        }
    end
    local copy = deep_copy_json(item)
    if type(copy) == "table" then
        for key in pairs(copy) do
            if type(key) == "string" and key:sub(1, 1) == "_" then
                copy[key] = nil
            end
        end
    end
    return copy
end

---从持久化记录恢复进 Agent 内存上下文时重建稳定的多模态用户消息（与内存压缩语义完全一致）。
---@param project_root string?
---@param item table
---@return llm.Message
function FilesHttp.hydrate_context_item(project_root, item)
    if type(item) == "table" and item.role == "user" and item.source == "user"
        and type(item.attachments) == "table" and #item.attachments > 0 then
        local text = type(item.content) == "string" and item.content or
            (type(item._text) == "string" and item._text or "")
        return FilesHttp.build_user_message(project_root, text, item.attachments, {
            compacted = item.images_compacted == true or item._images_compacted == true,
            keep_images = item.keep_images == true or item._keep_images == true,
        })
    end
    return deep_copy_json(item)
end

---为纯附件消息生成可读摘要文本（供权限裁判上下文与会话默认标题使用）。
---@param text string?
---@param attachments table[]?
---@return string
function FilesHttp.summarize_attachments_text(text, attachments)
    if type(text) == "string" and text:match("%S") then
        return text
    end
    if type(attachments) ~= "table" or #attachments == 0 then
        return type(text) == "string" and text or ""
    end
    local first = tostring(attachments[1].name or "附件")
    if #attachments == 1 then
        local prefix = attachments[1].kind == "image" and "图片："
            or (attachments[1].kind == "video" and "视频：" or "附件：")
        return prefix .. first
    end
    return string.format("%s 等 %d 个附件", first, #attachments)
end

return FilesHttp
