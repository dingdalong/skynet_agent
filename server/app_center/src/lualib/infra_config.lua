local HttpClient = require("helper.http_client")

local InfraConfig = {}

InfraConfig.GITEA_CREDS_DOC_ID = "gitea_admin_credentials"
InfraConfig.DEFAULT_TIMEOUT_MS = 15000

local FORBIDDEN_ROTATION_FIELDS = {
    "url",
    "org",
    "registry_host",
    "egress_cidrs",
    "insecure",
    "mode",
    "deploy_mode",
}

local function trim(value)
    if type(value) ~= "string" then return "" end
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function trim_slash(url)
    return (trim(url):gsub("/+$", ""))
end

local function url_encode(value)
    return (tostring(value):gsub("([^%w%-_%.~])", function(ch)
        return string.format("%%%02X", ch:byte())
    end))
end

local function copy_list(items)
    local out = {}
    if type(items) == "table" then
        for i = 1, #items do
            if type(items[i]) == "string" and items[i] ~= "" then
                out[#out + 1] = items[i]
            end
        end
    end
    return out
end

---脱敏用户名，避免明文完整回显（同时保留足够辨识度）。
---@param value string?
---@return string
function InfraConfig.mask_username(value)
    local s = trim(value)
    if s == "" then return "" end
    if #s <= 2 then return s:sub(1, 1) .. "*" end
    if #s <= 4 then return s:sub(1, 1) .. "***" end
    return s:sub(1, 2) .. "***" .. s:sub(-2)
end

---合并静态 Secret 基础设施配置与平台库中热更新的外部 Gitea 管理员凭据。
---仅允许覆盖 username/password/token，严禁覆盖 url/org/registry_host/insecure/egress_cidrs。
---@param base_gitea table?
---@param deploy_mode string?
---@param db_creds table?
---@return table? effective, string source
function InfraConfig.merge_gitea_credentials(base_gitea, deploy_mode, db_creds)
    if type(base_gitea) ~= "table" or trim(base_gitea.url) == "" then
        return nil, "secret"
    end
    local merged = {
        url = base_gitea.url,
        org = base_gitea.org,
        registry_host = base_gitea.registry_host,
        insecure = base_gitea.insecure == true,
        ca_file = base_gitea.ca_file,
        username = base_gitea.username,
        password = base_gitea.password,
        token = base_gitea.token,
    }
    if deploy_mode ~= "external-local" or type(db_creds) ~= "table" then
        return merged, "secret"
    end
    local u = trim(db_creds.username)
    local p = type(db_creds.password) == "string" and db_creds.password or ""
    local t = trim(db_creds.token)
    if (u ~= "" and p ~= "") or t ~= "" then
        merged.username = u ~= "" and u or nil
        merged.password = p ~= "" and p or nil
        merged.token = t ~= "" and t or nil
        return merged, "database"
    end
    return merged, "secret"
end

---构造给超级管理员「设置 → 基础设施」展示的脱敏只读摘要。
---@param cfg table
---@param effective_gitea table?
---@param credential_source string?
---@return table
function InfraConfig.summary(cfg, effective_gitea, credential_source)
    local center_cfg = type(cfg) == "table" and cfg.app_center or {}
    local db_cfg = type(cfg) == "table" and cfg.database or {}
    local deploy_mode = center_cfg.deploy_mode == "external-local" and "external-local" or "local"
    local infra_mode = deploy_mode == "external-local" and "external" or "builtin"
    local gitea = effective_gitea or center_cfg.gitea

    local mongo_summary = {
        mode = infra_mode,
        host = tostring(db_cfg.host or ""),
        port = math.tointeger(db_cfg.port) or 27017,
        authdb = tostring(db_cfg.authdb or ""),
        name = tostring(db_cfg.name or ""),
        username = InfraConfig.mask_username(db_cfg.username),
        password_configured = type(db_cfg.password) == "string" and db_cfg.password ~= "",
        egress_cidrs = copy_list(center_cfg.mongo_egress_cidrs),
    }

    local gitea_summary = {
        mode = infra_mode,
        url = type(gitea) == "table" and tostring(gitea.url or "") or "",
        org = type(gitea) == "table" and tostring(gitea.org or "") or "",
        registry_host = type(gitea) == "table" and tostring(gitea.registry_host or "") or "",
        insecure = type(gitea) == "table" and gitea.insecure == true or false,
        username = type(gitea) == "table" and InfraConfig.mask_username(gitea.username) or "",
        password_configured = type(gitea) == "table" and type(gitea.password) == "string" and gitea.password ~= "",
        token_configured = type(gitea) == "table" and type(gitea.token) == "string" and gitea.token ~= "",
        egress_cidrs = copy_list(center_cfg.gitea_egress_cidrs),
        credential_source = credential_source == "database" and "database" or "secret",
    }

    return {
        deploy_mode = deploy_mode,
        mongo = mongo_summary,
        gitea = gitea_summary,
    }
end

---校验外部 Gitea 凭据轮换入参：严格禁止修改地址/组织/镜像仓/网段，仅接受管理员凭据。
---@param args table?
---@return table? normalized, string? err
function InfraConfig.validate_gitea_rotation_input(args)
    if type(args) ~= "table" then
        return nil, "请提供待保存的外部 Gitea 管理员凭据"
    end
    for _, key in ipairs(FORBIDDEN_ROTATION_FIELDS) do
        if args[key] ~= nil and args[key] ~= "" then
            return nil, "设置页仅允许轮换外部 Gitea 管理员凭据；修改地址、组织、镜像仓或网段请运行宿主机安装向导 ./server/setup-ui.sh"
        end
    end
    local username = trim(args.username)
    local password = type(args.password) == "string" and args.password or ""
    local token = trim(args.token)
    if username:find("[\r\n%c]") or password:find("[\r\n]") or token:find("[\r\n%c]") then
        return nil, "Gitea 凭据包含非法控制字符"
    end
    local has_basic = username ~= "" or password ~= ""
    if has_basic and (username == "" or password == "") then
        return nil, "使用管理员账号密码时，用户名与密码必须同时填写"
    end
    if not has_basic and token == "" then
        return nil, "请填写外部 Gitea 管理员账号密码或管理员令牌"
    end
    return {
        username = username ~= "" and username or nil,
        password = password ~= "" and password or nil,
        token = token ~= "" and token or nil,
    }, nil
end

local function admin_auth_header(cfg)
    if type(cfg.token) == "string" and cfg.token ~= "" then
        return "token " .. cfg.token
    end
    if type(cfg.username) == "string" and cfg.username ~= ""
        and type(cfg.password) == "string" and cfg.password ~= "" then
        return HttpClient.basic_auth(cfg.username, cfg.password)
    end
    return nil
end

local function header_ci(headers, target)
    if type(headers) ~= "table" then return nil end
    local want = target:lower()
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == want then
            return tostring(v)
        end
    end
    return nil
end

---实测 Gitea 管理员权限、专用私有组织属性、本地 Basic Auth 令牌接口与 OCI Registry 连通性。
---@param base_cfg table?
---@param candidate table? 可选待测凭据（仅 username/password/token）
---@param opts { http?: table, now_ms?: fun(): integer, timeout_ms?: integer }?
---@return { target: string, ok: boolean, latency_ms: integer, message: string }
function InfraConfig.test_gitea(base_cfg, candidate, opts)
    opts = opts or {}
    local http = opts.http or HttpClient
    local now_ms = opts.now_ms or function() return math.floor(os.clock() * 1000) end
    local started = now_ms()
    local function finish(ok, message)
        local elapsed = math.max(0, math.floor(now_ms() - started))
        return {
            target = "gitea",
            ok = ok,
            latency_ms = elapsed,
            message = message,
        }
    end

    if type(base_cfg) ~= "table" or trim(base_cfg.url) == "" then
        return finish(false, "当前未配置 Gitea 连接地址")
    end

    local cfg = {
        url = base_cfg.url,
        org = base_cfg.org,
        registry_host = base_cfg.registry_host,
        insecure = base_cfg.insecure == true,
        ca_file = base_cfg.ca_file,
        username = base_cfg.username,
        password = base_cfg.password,
        token = base_cfg.token,
        timeout_ms = opts.timeout_ms or InfraConfig.DEFAULT_TIMEOUT_MS,
    }
    if type(candidate) == "table" then
        for _, key in ipairs(FORBIDDEN_ROTATION_FIELDS) do
            if candidate[key] ~= nil and candidate[key] ~= "" then
                return finish(false, "设置页测试不允许修改 Gitea 地址、组织、镜像仓或网段")
            end
        end
        local u = trim(candidate.username)
        local p = type(candidate.password) == "string" and candidate.password or ""
        local t = trim(candidate.token)
        if u ~= "" or p ~= "" or t ~= "" then
            if (u ~= "" or p ~= "") and (u == "" or p == "") then
                return finish(false, "使用管理员账号密码时，用户名与密码必须同时填写")
            end
            cfg.username = u ~= "" and u or nil
            cfg.password = p ~= "" and p or nil
            cfg.token = t ~= "" and t or nil
        end
    end

    local auth = admin_auth_header(cfg)
    if not auth then
        return finish(false, "缺少有效的 Gitea 管理员凭据")
    end
    local base_url = trim_slash(cfg.url)
    local is_https = base_url:sub(1, 8) == "https://"
    if is_https and cfg.insecure then
        return finish(false, "HTTPS Gitea 禁止关闭 TLS 证书校验")
    end

    local function req_json(method, path, auth_override)
        return http.request_json({
            method = method,
            url = base_url .. path,
            headers = { Authorization = auth_override or auth },
            timeout_ms = cfg.timeout_ms,
            ca_file = cfg.ca_file,
        })
    end

    -- 1. 校验管理员身份与权限
    local ok_user, user_res = req_json("GET", "/api/v1/user")
    if not ok_user then
        return finish(false, "连接 Gitea 失败: " .. tostring(user_res))
    end
    if user_res.status ~= 200 or type(user_res.json) ~= "table" then
        return finish(false, string.format("Gitea 管理员鉴权失败（HTTP %d）", tonumber(user_res.status) or 0))
    end
    if user_res.json.is_admin ~= true then
        return finish(false, "当前 Gitea 账号不是站点管理员（is_admin != true），无法管理子应用仓库与机器人")
    end

    -- 2. 校验管理员用户管理接口（建机器人所需）
    local ok_admin, admin_res = req_json("GET", "/api/v1/admin/users?limit=1")
    if not ok_admin then
        return finish(false, "访问 Gitea 管理员接口失败: " .. tostring(admin_res))
    end
    if admin_res.status ~= 200 then
        return finish(false, string.format("Gitea 管理员接口不可用（HTTP %d）", tonumber(admin_res.status) or 0))
    end

    -- 3. 校验专用私有组织属性
    local org = trim(cfg.org)
    if org == "" then
        return finish(false, "缺少 Gitea 专属组织配置")
    end
    local ok_org, org_res = req_json("GET", "/api/v1/orgs/" .. url_encode(org))
    if not ok_org then
        return finish(false, "查询 Gitea 专属组织失败: " .. tostring(org_res))
    end
    if org_res.status == 200 then
        if type(org_res.json) ~= "table" or org_res.json.visibility ~= "private" then
            return finish(false, "Gitea 平台专属组织必须是私有组织（visibility=private），当前="
                .. tostring(type(org_res.json) == "table" and org_res.json.visibility or "未知"))
        end
    elseif org_res.status ~= 404 then
        return finish(false, string.format("查询 Gitea 组织失败（HTTP %d）", tonumber(org_res.status) or 0))
    end

    -- 4. 若提供了本地账号密码，实测 Basic Auth 令牌管理接口（确保未禁用 Basic Auth 签发机器人令牌）
    local basic_checked = false
    if type(cfg.username) == "string" and cfg.username ~= ""
        and type(cfg.password) == "string" and cfg.password ~= "" then
        local basic_auth = HttpClient.basic_auth(cfg.username, cfg.password)
        local ok_tok, tok_res = req_json(
            "GET",
            "/api/v1/users/" .. url_encode(cfg.username) .. "/tokens",
            basic_auth
        )
        if not ok_tok then
            return finish(false, "验证 Gitea 本地账号 Basic Auth 令牌接口失败: " .. tostring(tok_res))
        end
        if tok_res.status ~= 200 then
            return finish(false, string.format(
                "Gitea 本地账号 Basic Auth 令牌接口校验失败（HTTP %d），请确认凭据正确且未关闭 Basic Auth",
                tonumber(tok_res.status) or 0
            ))
        end
        basic_checked = true
    end

    -- 5. 校验 OCI Container Registry /v2/ 连通性
    local reg_host = trim(cfg.registry_host)
    if reg_host == "" then
        return finish(false, "缺少 Gitea OCI 镜像仓地址")
    end
    local reg_scheme = is_https and "https" or "http"
    local reg_url = reg_scheme .. "://" .. reg_host .. "/v2/"
    local ok_reg, reg_res = http.request({
        method = "GET",
        url = reg_url,
        timeout_ms = cfg.timeout_ms,
        ca_file = cfg.ca_file,
    })
    if not ok_reg then
        return finish(false, "连接 Gitea OCI 镜像仓失败（" .. reg_host .. "）: " .. tostring(reg_res))
    end
    local has_oci_hdr = header_ci(reg_res.headers, "docker-distribution-api-version") ~= nil
        or header_ci(reg_res.headers, "www-authenticate") ~= nil
    if (reg_res.status ~= 200 and reg_res.status ~= 401) or (reg_res.status == 401 and not has_oci_hdr) then
        return finish(false, string.format(
            "Gitea OCI 镜像仓响应异常（%s HTTP %d），请确认已启用 Container Packages",
            reg_host,
            tonumber(reg_res.status) or 0
        ))
    end

    local msg = basic_checked
        and "Gitea 管理员权限、私有组织、Basic Auth 令牌接口与 OCI 镜像仓连通性校验通过"
        or "Gitea 管理员权限、私有组织与 OCI 镜像仓连通性校验通过（仅凭令牌模式，未测试 Basic Auth）"
    return finish(true, msg)
end

return InfraConfig
