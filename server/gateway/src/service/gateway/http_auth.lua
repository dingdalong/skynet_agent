local httpd = require("http.httpd")
local sockethelper = require("http.sockethelper")
local cjson = require("cjson")
local error_code = require("error_code")

-- Cookie 名称带版本后缀；后续如变更 Path/Domain 等作用域须递增版本号，避免与浏览器残留旧路径 Cookie 冲突。
-- 本机 localhost 主站按规范入口端口附加后缀（skynet_session_v1_<port>，默认 80），
-- 公网 HTTPS 域名与独立测试子域（skynet-test-<hash>-<port>.localhost）维持基础名 skynet_session_v1。
local COOKIE_NAME = "skynet_session_v1"
local AUTH_ROUTES = {
    ["/auth/status"] = "status",
    ["/auth/login"] = "login",
    ["/auth/register"] = "register",
    ["/auth/resume"] = "resume",
    ["/auth/logout"] = "logout",
    ["/auth/test-ticket"] = "test_ticket",
}

local HttpAuth = {
    max_body_bytes = 8192,
}

---解析独立测试子域（skynet-test-<12位app-hash>-<端口>.localhost），返回 12 位应用哈希；非测试子域返回 nil。
---@param host any
---@return string?
function HttpAuth.parse_test_app_hash(host)
    if type(host) ~= "string" or host == "" then return nil end
    local clean = host:lower():gsub(":%d+$", "")
    local hash, raw_port = clean:match("^skynet%-test%-([0-9a-f]+)%-(%d+)%.localhost$")
    if not hash or #hash ~= 12 then return nil end
    local port = math.tointeger(raw_port)
    if not port or port < 1 or port > 65535 then return nil end
    return hash
end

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

---依据入口转发的规范 Host 集中决定本次请求选用的 Cookie 名（方案 B）。
---仅本机 localhost 主站按十进制端口（1-65535，省略时为 80）返回 skynet_session_v1_<port>；
---畸形本机 localhost Host 直接报错，绝不回退至无后缀基础名；公网域名、测试子域与其他既有直连维持 skynet_session_v1。
---@param host any
---@return string? cookie_name
---@return string? err_message
function HttpAuth.resolve_cookie_name(host)
    if type(host) == "table" then
        return nil, "无效的 Host 请求头"
    end
    if type(host) ~= "string" then
        return COOKIE_NAME, nil
    end
    local trimmed = host:match("^%s*(.-)%s*$")
    if trimmed == "" then
        return COOKIE_NAME, nil
    end
    local lower = trimmed:lower()
    if lower == "localhost" then
        return COOKIE_NAME .. "_80", nil
    end
    if lower:sub(1, 10) == "localhost:" then
        local raw_port = lower:sub(11)
        if not raw_port:match("^[1-9]%d*$") then
            return nil, "无效的本机 Host 端口"
        end
        local port = math.tointeger(raw_port)
        if not port or port < 1 or port > 65535 then
            return nil, "无效的本机 Host 端口"
        end
        return COOKIE_NAME .. "_" .. tostring(port), nil
    end
    if lower:match("^localhost[^%a%d%.%-]") then
        return nil, "无效的 Host 请求头"
    end
    return COOKIE_NAME, nil
end

---Cookie 作用域覆盖同源 /auth/* 与 WebSocket Upgrade，同时保留 HttpOnly 与 SameSite=Strict 防护。
local function build_cookie(cookie_name, value, max_age, secure)
    local parts = {
        (cookie_name or COOKIE_NAME) .. "=" .. (value or ""),
        "Path=/",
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

---@param fd integer
---@param status integer
---@param payload table
---@param set_cookie string?
function HttpAuth.write_json(fd, status, payload, set_cookie)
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

local function check_same_origin(header)
    local fetch_site = header["sec-fetch-site"]
    local fetch_dest = header["sec-fetch-dest"]
    local origin = header["origin"]
    if fetch_site ~= nil and (type(fetch_site) ~= "string" or (fetch_site ~= "same-origin" and fetch_site ~= "none")) then
        return false, "拒绝跨站认证请求", true
    end
    if origin ~= nil and not origin_matches_host(origin, header["host"]) then
        return false, "拒绝跨站认证请求", true
    end
    -- 浏览器请求必带 Origin（安全上下文还带 Sec-Fetch-Site/Dest）；Node.js fetch 会单独带 Sec-Fetch-Mode，不能据此误拦非浏览器客户端。
    local is_browser = fetch_site ~= nil or fetch_dest ~= nil or origin ~= nil
    return true, nil, is_browser
end

---在 WebSocket HTTP Upgrade 阶段直接校验同源策略并提取会话令牌（Web 用 Cookie，原生用 Bearer）。
---@param header table<string, any>
---@return boolean ok
---@return string|integer token_or_status
---@return string? message
---@return string? test_app_hash
function HttpAuth.authenticate_upgrade(header)
    header = type(header) == "table" and header or {}
    local cookie_name, host_err = HttpAuth.resolve_cookie_name(header["host"])
    if not cookie_name then
        return false, 400, host_err
    end
    local same_origin, origin_err, is_browser = check_same_origin(header)
    if not same_origin then
        return false, 403, origin_err
    end
    local test_app_hash = HttpAuth.parse_test_app_hash(header["host"])
    local bearer_token = extract_bearer(header["authorization"])
    if bearer_token ~= nil and (is_browser or test_app_hash ~= nil) then
        return false, 403, "浏览器及测试子域请求必须使用 Cookie 认证"
    end
    local token = bearer_token or extract_cookie(header["cookie"], cookie_name)
    if type(token) ~= "string" or token == "" then
        return false, 401, "缺少登录凭证"
    end
    return true, token, nil, test_app_hash
end

---通用应用 HTTP 通道（/apps/<app_id>/...）鉴权规则（零具体应用判断）：
---写操作强制 X-Skynet-Auth: 1 + 同源校验；Cookie 认证 GET 仅放行 Sec-Fetch-Site: same-origin；浏览器及测试子域禁用 Bearer。
---@param method string
---@param header table<string, any>
---@return boolean ok
---@return string|integer token_or_status
---@return string? message
---@return string? test_app_hash
function HttpAuth.authenticate_http(method, header)
    header = type(header) == "table" and header or {}
    local cookie_name, host_err = HttpAuth.resolve_cookie_name(header["host"])
    if not cookie_name then
        return false, 400, host_err
    end
    local same_origin, origin_err, is_browser = check_same_origin(header)
    if not same_origin then
        return false, 403, origin_err
    end
    local test_app_hash = HttpAuth.parse_test_app_hash(header["host"])
    local bearer_token = extract_bearer(header["authorization"])
    if bearer_token ~= nil and (is_browser or test_app_hash ~= nil) then
        return false, 403, "浏览器及测试子域请求必须使用 Cookie 认证"
    end
    local is_mutating = method == "POST" or method == "PUT" or method == "DELETE"
    if is_mutating and header["x-skynet-auth"] ~= "1" then
        return false, 403, "缺少认证请求头"
    end
    if type(bearer_token) == "string" and bearer_token ~= "" then
        return true, bearer_token, nil, test_app_hash
    end
    local cookie_token = extract_cookie(header["cookie"], cookie_name)
    if type(cookie_token) == "string" and cookie_token ~= "" then
        if method == "GET" and header["sec-fetch-site"] ~= "same-origin" then
            return false, 403, "拒绝非同源的 Cookie GET 请求"
        end
        return true, cookie_token, nil, test_app_hash
    end
    return false, 401, "缺少登录凭证"
end

---@param gateway gateway.Gateway
---@param fd integer
---@param method string
---@param path string
---@param header table<string, any>
---@param body string
function HttpAuth.handle(gateway, fd, method, path, header, body)
    header = type(header) == "table" and header or {}
    local action = AUTH_ROUTES[path]
    if method ~= "POST" then
        HttpAuth.write_json(fd, 405, { ok = false, state = "rejected", message = "仅支持 POST 请求" })
        return
    end
    local cookie_name, host_err = HttpAuth.resolve_cookie_name(header["host"])
    if not cookie_name then
        HttpAuth.write_json(fd, 400, { ok = false, state = "rejected", message = host_err })
        return
    end
    local content_length = header["content-length"]
    if content_length ~= nil then
        if type(content_length) ~= "string" or not content_length:match("^%d+$") then
            HttpAuth.write_json(fd, 400, { ok = false, state = "rejected", message = "无效的 Content-Length 请求头" })
            return
        end
        local declared = tonumber(content_length)
        if not declared or declared > HttpAuth.max_body_bytes then
            HttpAuth.write_json(fd, 413, { ok = false, state = "rejected", message = "请求体超过上限" })
            return
        end
    end
    if type(body) == "string" and #body > HttpAuth.max_body_bytes then
        HttpAuth.write_json(fd, 413, { ok = false, state = "rejected", message = "请求体超过上限" })
        return
    end
    if header["x-skynet-auth"] ~= "1" then
        HttpAuth.write_json(fd, 403, { ok = false, state = "rejected", message = "缺少认证请求头" })
        return
    end
    local same_origin, origin_err, is_browser = check_same_origin(header)
    if not same_origin then
        HttpAuth.write_json(fd, 403, { ok = false, state = "rejected", message = origin_err })
        return
    end
    local test_app_hash = HttpAuth.parse_test_app_hash(header["host"])
    local bearer_header = header["x-skynet-auth-mode"] == "bearer"
    local bearer_token = extract_bearer(header["authorization"])
    local is_bearer = bearer_header or bearer_token ~= nil
    if is_bearer and (is_browser or test_app_hash ~= nil) then
        HttpAuth.write_json(fd, 403, { ok = false, state = "rejected", message = "浏览器及测试子域请求必须使用 Cookie 认证" })
        return
    end
    if test_app_hash and (action == "login" or action == "register") then
        HttpAuth.write_json(fd, 403, { ok = false, state = "rejected", message = "测试子域禁止常规登录或注册" })
        return
    end
    if not test_app_hash and action == "test_ticket" then
        HttpAuth.write_json(fd, 403, { ok = false, state = "rejected", message = "测试票据仅限在测试子域兑换" })
        return
    end
    local auth_store = gateway.auth_store
    if action == "status" then
        if test_app_hash then
            HttpAuth.write_json(fd, 200, { ok = true, status = "closed", test_mode = true })
            return
        end
        local ok, result = pcall(auth_store.http_auth, auth_store, "status")
        if not ok or not result or result.ret ~= error_code.succ then
            HttpAuth.write_json(fd, 200, {
                ok = false,
                state = "unavailable",
                retryable = true,
                message = "暂时无法读取注册状态",
            })
            return
        end
        HttpAuth.write_json(fd, 200, { ok = true, status = result.status })
        return
    end
    local secure = is_secure_request(header)
    local token
    if is_bearer then
        token = bearer_token
    else
        token = extract_cookie(header["cookie"], cookie_name)
    end
    if action == "resume" then
        if not token or token == "" then
            HttpAuth.write_json(fd, 200, { ok = false, state = "none" })
            return
        end
        local ok, result = pcall(auth_store.http_auth, auth_store, "resume", {
            token = token,
            test_app_hash = test_app_hash,
        })
        if not ok or not result then
            HttpAuth.write_json(fd, 200, {
                ok = false,
                state = "unavailable",
                retryable = true,
                message = "暂时无法确认登录状态",
            })
            return
        end
        if result.ret ~= error_code.succ then
            local retryable = result.error and result.error.retryable == true
            local clear_cookie = (not is_bearer and not retryable)
                and build_cookie(cookie_name, "", 0, secure) or nil
            HttpAuth.write_json(fd, 200, {
                ok = false,
                state = retryable and "unavailable" or "rejected",
                retryable = retryable,
                message = result.error and result.error.message or "登录会话已过期，请重新登录",
            }, clear_cookie)
            return
        end
        local response = {
            ok = true,
            username = result.identity.username,
            user_id = result.identity.user_id,
            gateway_version = gateway.version,
        }
        if result.test_scope then
            response.test_scope = result.test_scope
        end
        HttpAuth.write_json(fd, 200, response)
        return
    end
    if action == "logout" then
        local ok, result = pcall(auth_store.http_auth, auth_store, "logout", {
            token = token,
            test_app_hash = test_app_hash,
        })
        if not ok or not result or result.ret ~= error_code.succ then
            HttpAuth.write_json(fd, 503,
                { ok = false, state = "unavailable", retryable = true, message = "退出未确认，请重试" })
            return
        end
        HttpAuth.write_json(fd, 200, { ok = true },
            not is_bearer and build_cookie(cookie_name, "", 0, secure) or nil)
        return
    end
    local parsed_ok, parsed = pcall(cjson.decode, body or "")
    if not parsed_ok or type(parsed) ~= "table" then
        HttpAuth.write_json(fd, 400, { ok = false, state = "rejected", message = "请求格式无效" })
        return
    end
    if action == "test_ticket" then
        parsed.test_app_hash = test_app_hash
    end
    local ok, result = pcall(auth_store.http_auth, auth_store, action, parsed)
    if not ok or not result then
        HttpAuth.write_json(fd, 200, {
            ok = false,
            state = "unavailable",
            retryable = true,
            message = "暂时无法确认用户身份",
        })
        return
    end
    if result.ret ~= error_code.succ then
        local retryable = result.error and result.error.retryable == true
        HttpAuth.write_json(fd, 200, {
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
        gateway_version = gateway.version,
    }
    if result.test_scope then
        response.test_scope = result.test_scope
    end
    local set_cookie
    if is_bearer then
        response.token = result.token
    else
        set_cookie = build_cookie(
            cookie_name,
            result.token,
            (result.persistent or result.test_scope) and result.max_age or nil,
            secure
        )
    end
    HttpAuth.write_json(fd, 200, response, set_cookie)
end

return HttpAuth
