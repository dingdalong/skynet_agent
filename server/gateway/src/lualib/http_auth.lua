local httpd = require("http.httpd")
local sockethelper = require("http.sockethelper")
local cjson = require("cjson")
local rpc = require("rpc")
local error_code = require("error_code")

local COOKIE_NAME = "skynet_session"
local AUTH_ROUTES = {
    ["/auth/status"] = "status",
    ["/auth/login"] = "login",
    ["/auth/register"] = "register",
    ["/auth/resume"] = "resume",
    ["/auth/logout"] = "logout",
}

local HttpAuth = {
    max_body_bytes = 8192,
}

---@param path string?
---@return boolean
function HttpAuth.is_route(path)
    return path ~= nil and AUTH_ROUTES[path] ~= nil
end

local function extract_cookie(cookie_header, name)
    local headers
    if type(cookie_header) == "string" then
        headers = { cookie_header }
    elseif type(cookie_header) == "table" then
        headers = cookie_header
    else
        return nil
    end
    for _, line in ipairs(headers) do
        if type(line) == "string" then
            for part in line:gmatch("[^;]+") do
                local key, value = part:match("^%s*([^=%s]+)%s*=%s*(.-)%s*$")
                if key == name then return value end
            end
        end
    end
    return nil
end

local function extract_bearer(auth_header)
    if type(auth_header) ~= "string" then return nil end
    local scheme, token = auth_header:match("^%s*([%a]+)%s+(%S+)%s*$")
    if scheme and scheme:lower() == "bearer" then return token end
    return nil
end

local function is_secure_request(header)
    local proto = header and header["x-forwarded-proto"]
    if type(proto) == "table" then
        proto = proto[#proto]
    end
    if type(proto) ~= "string" then return false end
    local last = proto:match("([^,%s]+)%s*$")
    return last ~= nil and last:lower() == "https"
end

local function origin_matches_host(origin, host)
    if type(origin) ~= "string" or type(host) ~= "string" or host == "" then return false end
    local scheme, origin_authority = origin:match("^(https?)://([^/]+)$")
    if not scheme or not origin_authority then return false end
    local default_port = scheme == "https" and ":443" or ":80"
    local normalized_origin = origin_authority:lower():gsub(default_port .. "$", "")
    local normalized_host = host:lower():gsub(default_port .. "$", "")
    return normalized_origin == normalized_host
end

local function build_cookie(value, max_age, secure)
    local parts = {
        COOKIE_NAME .. "=" .. (value or ""),
        "Path=/auth/",
        "HttpOnly",
        "SameSite=Strict",
    }
    if max_age ~= nil then
        parts[#parts + 1] = "Max-Age=" .. tostring(max_age)
    end
    if secure then
        parts[#parts + 1] = "Secure"
    end
    return table.concat(parts, "; ")
end

local function write_json(fd, status, payload, set_cookie)
    local headers = {
        ["content-type"] = "application/json; charset=utf-8",
        ["cache-control"] = "no-store",
        ["pragma"] = "no-cache",
        ["connection"] = "close",
    }
    if set_cookie then
        headers["set-cookie"] = set_cookie
    end
    httpd.write_response(sockethelper.writefunc(fd), status, cjson.encode(payload), headers)
end

---@param fd integer
---@param method string
---@param path string
---@param header table<string, string>
---@param body string
function HttpAuth.handle(fd, method, path, header, body)
    header = type(header) == "table" and header or {}
    local action = AUTH_ROUTES[path]
    if method ~= "POST" then
        write_json(fd, 405, { ok = false, state = "rejected", message = "仅支持 POST 请求" })
        return
    end
    local content_length = header["content-length"]
    if content_length ~= nil then
        if type(content_length) ~= "string" or not content_length:match("^%d+$") then
            write_json(fd, 400, { ok = false, state = "rejected", message = "无效的 Content-Length 请求头" })
            return
        end
        local declared = tonumber(content_length)
        if not declared or declared > HttpAuth.max_body_bytes then
            write_json(fd, 413, { ok = false, state = "rejected", message = "请求体超过上限" })
            return
        end
    end
    if type(body) == "string" and #body > HttpAuth.max_body_bytes then
        write_json(fd, 413, { ok = false, state = "rejected", message = "请求体超过上限" })
        return
    end
    if header["x-skynet-auth"] ~= "1" then
        write_json(fd, 403, { ok = false, state = "rejected", message = "缺少认证请求头" })
        return
    end
    local fetch_site = header["sec-fetch-site"]
    local fetch_dest = header["sec-fetch-dest"]
    local origin = header["origin"]
    if fetch_site ~= nil and (type(fetch_site) ~= "string" or (fetch_site ~= "same-origin" and fetch_site ~= "none")) then
        write_json(fd, 403, { ok = false, state = "rejected", message = "拒绝跨站认证请求" })
        return
    end
    if origin ~= nil and not origin_matches_host(origin, header["host"]) then
        write_json(fd, 403, { ok = false, state = "rejected", message = "拒绝跨站认证请求" })
        return
    end
    -- 浏览器 POST 必带 Origin（安全上下文还带 Sec-Fetch-Site/Dest）；Node.js fetch 会单独带 Sec-Fetch-Mode，不能据此误拦非浏览器客户端。
    local is_browser = fetch_site ~= nil or fetch_dest ~= nil or origin ~= nil
    local bearer_header = header["x-skynet-auth-mode"] == "bearer"
    local bearer_token = extract_bearer(header["authorization"])
    local is_bearer = bearer_header or bearer_token ~= nil
    if is_bearer and is_browser then
        write_json(fd, 403, { ok = false, state = "rejected", message = "浏览器请求必须使用 Cookie 认证" })
        return
    end
    if action == "status" then
        local code, result = rpc.call(".user_manager", "http_auth", "status")
        if code ~= error_code.succ or not result or result.ret ~= error_code.succ then
            write_json(fd, 200, {
                ok = false,
                state = "unavailable",
                retryable = true,
                message = "暂时无法读取注册状态",
            })
            return
        end
        write_json(fd, 200, { ok = true, status = result.status })
        return
    end
    local secure = is_secure_request(header)
    local token = is_bearer and bearer_token or extract_cookie(header["cookie"], COOKIE_NAME)
    if action == "resume" then
        if not token or token == "" then
            write_json(fd, 200, { ok = false, state = "none" })
            return
        end
        local code, result = rpc.call(".user_manager", "http_auth", "resume", { token = token })
        if code ~= error_code.succ or not result then
            write_json(fd, 200, {
                ok = false,
                state = "unavailable",
                retryable = true,
                message = "暂时无法确认登录状态",
            })
            return
        end
        if result.ret ~= error_code.succ then
            local retryable = result.error and result.error.retryable == true
            local clear_cookie = (not is_bearer and not retryable) and build_cookie("", 0, secure) or nil
            write_json(fd, 200, {
                ok = false,
                state = retryable and "unavailable" or "rejected",
                retryable = retryable,
                message = result.error and result.error.message or "登录会话已过期，请重新登录",
            }, clear_cookie)
            return
        end
        -- 不透明令牌不轮换，续期只签发一次性 WS 连接票据，不覆写 Cookie 或令牌。
        write_json(fd, 200, {
            ok = true,
            username = result.identity.username,
            user_id = result.identity.user_id,
            ticket = result.ticket,
        })
        return
    end
    if action == "logout" then
        local code, result = rpc.call(".user_manager", "http_auth", "logout", { token = token })
        if code ~= error_code.succ or not result or result.ret ~= error_code.succ then
            write_json(fd, 503, { ok = false, state = "unavailable", retryable = true, message = "退出未确认，请重试" })
            return
        end
        write_json(fd, 200, { ok = true }, not is_bearer and build_cookie("", 0, secure) or nil)
        return
    end
    local ok, parsed = pcall(cjson.decode, body or "")
    if not ok or type(parsed) ~= "table" then
        write_json(fd, 400, { ok = false, state = "rejected", message = "请求格式无效" })
        return
    end
    local code, result = rpc.call(".user_manager", "http_auth", action, parsed)
    if code ~= error_code.succ or not result then
        write_json(fd, 200, {
            ok = false,
            state = "unavailable",
            retryable = true,
            message = "暂时无法确认用户身份",
        })
        return
    end
    if result.ret ~= error_code.succ then
        local retryable = result.error and result.error.retryable == true
        write_json(fd, 200, {
            ok = false,
            state = retryable and "unavailable" or "rejected",
            retryable = retryable,
            message = result.error and result.error.message or "账号操作未完成",
        })
        return
    end
    local response = {
        ok = true,
        username = result.identity.username,
        user_id = result.identity.user_id,
        ticket = result.ticket,
    }
    local set_cookie
    if is_bearer then
        response.token = result.token
    else
        set_cookie = build_cookie(result.token, result.persistent and result.max_age or nil, secure)
    end
    write_json(fd, 200, response, set_cookie)
end

return HttpAuth
