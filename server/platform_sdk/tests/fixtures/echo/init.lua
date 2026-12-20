local skynet = require("skynet")
local config = require("etc.cfg")
local cjson = require("cjson")
local crypto = require("helper.crypto")
local Echo = require("class")()
local rpc = require("rpc")

local CHUNK_BYTES = 256 * 1024

Echo.commands = {
    handle_request = true,
    drain = true,
    handle_http_open = true,
    handle_http_write = true,
    handle_http_finish = true,
    handle_http_read = true,
    handle_http_abort = true,
}

local function parse_query(query)
    local out = {}
    if type(query) ~= "string" then return out end
    for pair in query:gmatch("[^&]+") do
        local key, value = pair:match("^([^=]+)=?(.*)$")
        if key and key ~= "" then
            out[key] = value or ""
        end
    end
    return out
end

local function json_response(status, payload)
    return {
        done = true,
        status = status,
        headers = { ["content-type"] = "application/json; charset=utf-8" },
        body = cjson.encode(payload),
    }
end

function Echo:ctor()
    self.drain_ticks = 0
    self.last_client = nil
    self.blobs = {}
    self.http_streams = {}
    self.aborted_count = 0
end

function Echo:init()
    self.drain_ticks = math.tointeger(config.echo and config.echo.drain_ticks or 0) or 0
end

function Echo:handle_request(context, identity, name, args)
    assert(name == "EchoRepeatReq")
    self.last_client = {
        router = context.source,
        username = identity.username,
    }
    rpc.send(context.source, "publish", identity.username, "EchoRepeatedNtf", args)
    return args
end

---处理测试用流式 HTTP 通道请求，供跨节点集成测试验证大文件双向流与中止清理。
---@param _ base.CommandContext
---@param identity table
---@param stream_id string
---@param meta table
---@return table
function Echo:handle_http_open(_, identity, stream_id, meta)
    local query = parse_query(meta.query)
    if meta.method == "GET" and meta.path == "/stream/stats" then
        local active = 0
        for _ in pairs(self.http_streams) do
            active = active + 1
        end
        return json_response(200, {
            active = active,
            aborted = self.aborted_count,
            username = identity.username,
        })
    end
    if meta.method == "GET" and meta.path == "/stream/poison-headers" then
        return {
            done = true,
            status = 200,
            headers = {
                ["content-type"] = "text/html; charset=utf-8",
                ["etag"] = '"v1"',
                ["cache-control"] = "private, max-age=60",
                ["set-cookie"] = "skynet_session_v1=evil; Path=/; HttpOnly",
                ["content-security-policy"] = "default-src *",
                ["access-control-allow-origin"] = "*",
                ["location"] = "https://evil.example/",
                ["x-custom-leak"] = "secret",
            },
            body = "<script>alert(1)</script>",
        }
    end
    if meta.method == "POST" and meta.path == "/stream/reject-early" then
        return json_response(413, { error = "测试提前拒收 413" })
    end
    if meta.method == "POST" and meta.path == "/stream/reject-mid" then
        self.http_streams[stream_id] = {
            kind = "upload",
            reject_mid = true,
            chunks = {},
            bytes = 0,
        }
        return { mode = "upload" }
    end
    if meta.method == "POST" and meta.path == "/stream/upload" then
        local key = query.key or "default"
        self.http_streams[stream_id] = {
            kind = "upload",
            blob_key = identity.username .. ":" .. key,
            key = key,
            chunks = {},
            bytes = 0,
        }
        return { mode = "upload" }
    end
    if meta.method == "GET" and meta.path == "/stream/download" then
        local data
        if query.bytes then
            local count = math.tointeger(query.bytes) or 0
            if count < 0 or count > 8 * 1024 * 1024 then
                return json_response(400, { error = "bytes 超出测试范围" })
            end
            data = string.rep("0123456789abcdef", math.floor(count / 16)) .. string.rep("x", count % 16)
        else
            local key = query.key or "default"
            data = self.blobs[identity.username .. ":" .. key]
            if not data then
                return json_response(404, { error = "未找到测试对象" })
            end
        end
        local chunked = query.chunked == "1"
        local fail_after = query.fail_after and math.tointeger(query.fail_after) or nil
        local delay_ticks = query.delay_ticks and math.tointeger(query.delay_ticks) or 0
        self.http_streams[stream_id] = {
            kind = "download",
            data = data,
            offset = 1,
            reads = 0,
            fail_after = fail_after,
            delay_ticks = delay_ticks,
        }
        local resp = {
            mode = "download",
            status = 200,
            headers = {
                ["content-type"] = "application/octet-stream",
                ["x-content-type-options"] = "nosniff",
            },
        }
        if not chunked then
            resp.content_length = #data
        end
        return resp
    end
    return json_response(404, { error = "未知测试路由" })
end

---@param _ base.CommandContext
---@param stream_id string
---@param chunk string
---@return table
function Echo:handle_http_write(_, stream_id, chunk)
    local stream = self.http_streams[stream_id]
    if not stream or stream.kind ~= "upload" then
        return json_response(404, { error = "上传流不存在" })
    end
    if stream.reject_mid then
        self.http_streams[stream_id] = nil
        return json_response(413, { error = "测试流写中途拒收 413" })
    end
    stream.chunks[#stream.chunks + 1] = chunk
    stream.bytes = stream.bytes + #chunk
    return { ok = true }
end

---@param _ base.CommandContext
---@param stream_id string
---@return table
function Echo:handle_http_finish(_, stream_id)
    local stream = self.http_streams[stream_id]
    self.http_streams[stream_id] = nil
    if not stream or stream.kind ~= "upload" then
        return json_response(404, { error = "上传流不存在" })
    end
    local full = table.concat(stream.chunks)
    self.blobs[stream.blob_key] = full
    return json_response(201, {
        key = stream.key,
        size = #full,
        sha256 = crypto.sha256_hex(full),
    })
end

---@param _ base.CommandContext
---@param stream_id string
---@return table
function Echo:handle_http_read(_, stream_id)
    local stream = self.http_streams[stream_id]
    if not stream or stream.kind ~= "download" then
        return { error = "下载流不存在" }
    end
    if stream.delay_ticks and stream.delay_ticks > 0 then
        skynet.sleep(stream.delay_ticks)
    end
    if not self.http_streams[stream_id] then
        return { error = "下载流已中止" }
    end
    if stream.fail_after ~= nil and stream.reads >= stream.fail_after then
        self.http_streams[stream_id] = nil
        return { error = "模拟下行流中途失败" }
    end
    stream.reads = stream.reads + 1
    local last = math.min(#stream.data, stream.offset + CHUNK_BYTES - 1)
    local piece = stream.offset <= #stream.data and stream.data:sub(stream.offset, last) or ""
    stream.offset = last + 1
    local eof = stream.offset > #stream.data
    if eof then
        self.http_streams[stream_id] = nil
    end
    return { chunk = piece, eof = eof }
end

---@param _ base.CommandContext
---@param stream_id string
---@return boolean
function Echo:handle_http_abort(_, stream_id)
    if self.http_streams[stream_id] then
        self.http_streams[stream_id] = nil
        self.aborted_count = self.aborted_count + 1
    end
    return true
end

function Echo:drain()
    if self.drain_ticks > 0 then
        skynet.sleep(self.drain_ticks)
        if self.last_client then
            rpc.send(
                self.last_client.router,
                "publish",
                self.last_client.username,
                "EchoRepeatedNtf",
                { item = { echo_value = "drain-final" } }
            )
        end
    end
    return true
end

return Echo
