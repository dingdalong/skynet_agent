local class = require("class")
local skynet = require("skynet")
local cluster = require("skynet.cluster")
local mkdtemp = require("posix.stdlib").mkdtemp
local stat = require("posix.sys.stat")
local nodes = require("platform.nodes")
local crypto = require("helper.crypto")
local crane = require("k8s.crane")
local Frame = require("network.frame")
local log = require("log")
local config = require("etc.cfg").app_builder
local SourceValidator = require("source_validator")
local IsolatedCompiler = require("isolated_compiler")
local LayerBuilder = require("layer_builder")

local CLOSE_WAIT_TICKS = 2000

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(data)
    local out = {}
    local len = #data
    local i = 1
    while i <= len do
        local b1 = data:byte(i) or 0
        local b2 = data:byte(i + 1) or 0
        local b3 = data:byte(i + 2) or 0
        local n = (b1 << 16) | (b2 << 8) | b3
        local rem = len - i + 1
        out[#out + 1] = B64:sub(((n >> 18) & 63) + 1, ((n >> 18) & 63) + 1)
        out[#out + 1] = B64:sub(((n >> 12) & 63) + 1, ((n >> 12) & 63) + 1)
        out[#out + 1] = rem >= 2 and B64:sub(((n >> 6) & 63) + 1, ((n >> 6) & 63) + 1) or "="
        out[#out + 1] = rem >= 3 and B64:sub((n & 63) + 1, (n & 63) + 1) or "="
        i = i + 3
    end
    return table.concat(out)
end

local function write_docker_config(dir, server, username, password)
    SourceValidator.ensure_dir(dir)
    stat.chmod(dir, tonumber("700", 8))
    local cfg_path = dir .. "/config.json"
    local auth_b64 = base64_encode(username .. ":" .. password)
    local payload = string.format('{"auths":{%q:{"auth":%q}}}\n', server, auth_b64)
    local f <close> = assert(io.open(cfg_path, "wb"))
    assert(f:write(payload))
    assert(f:flush())
    stat.chmod(cfg_path, tonumber("600", 8))
    return dir
end

local function extract_error_message(err, fallback)
    if type(err) == "table" and type(err.message) == "string" then
        return err.message
    end
    local msg = (tostring(err):match("([^\n]+)") or fallback or "构建失败"):gsub("^.-:%d+: ", "")
    return msg
end

---@class app_builder.Service
---@field new fun(self: app_builder.Service, options?: table): app_builder.Service
---@field key string? 集群共享凭据（仅核心控制面节点持有）
---@field active_builds integer
---@field active_apps table<string, boolean>
---@field close_waiter thread?
---@field closing boolean
---@field fetch_fn function?
---@field compile_fn function?
---@field crane_append_to_file function?
---@field crane_push function?
local AppBuilder = class()

AppBuilder.commands = {
    build_from_git = true,
}

function AppBuilder:ctor(options)
    local opts = type(options) == "table" and options or {}
    self.key = opts.key
    self.active_builds = 0
    self.active_apps = {}
    self.close_waiter = nil
    self.closing = false
    self.fetch_fn = opts.fetch_fn
    self.compile_fn = opts.compile_fn
    self.crane_append_to_file = opts.crane_append_to_file
    self.crane_push = opts.crane_push
end

function AppBuilder:init()
    self.key = nodes.key()
    cluster.register("app_builder")
    log.info("app_builder", "init", "base=%s max_concurrent=%d",
        config.base_image, config.max_concurrent_builds)
end

local function assert_cluster_key(expected, actual)
    assert(type(expected) == "string" and expected ~= ""
        and type(actual) == "string" and crypto.equals(actual, expected),
        "无效的集群构建凭据")
end

---单向受控集群 RPC（仅 App Center 经集群 18096 调用，绝不回连 18081，全程无需 Gitea 管理员凭据）。
---@param _context table
---@param key string
---@param req table
---@param opts table?
---@return table
function AppBuilder:build_from_git(_context, key, req, opts)
    local ok_key, key_err = pcall(assert_cluster_key, self.key, key)
    if not ok_key then
        return { ok = false, error = extract_error_message(key_err, "集群凭据无效") }
    end
    if self.closing then
        return { ok = false, busy = true, error = "构建器正在关闭，请稍后重试" }
    end
    if type(req) ~= "table" then
        return { ok = false, error = "构建请求无效" }
    end
    local app_id = req.app_id
    if not Frame.valid_app(app_id) or Frame.is_reserved_app(app_id) then
        return { ok = false, error = "应用 ID 无效" }
    end
    local build_id = req.build_id
    if type(build_id) ~= "string" or not build_id:match("^[0-9a-zA-Z_-]+$") or #build_id > 64 then
        return { ok = false, error = "构建 ID 无效" }
    end

    opts = opts or {}
    local cfg = opts.config or config
    local max_concurrent = cfg.max_concurrent_builds or 2
    if self.active_apps[app_id] then
        return { ok = false, busy = true, error = "该应用已有构建正在进行中，请稍后重试" }
    end
    if self.active_builds >= max_concurrent then
        return { ok = false, busy = true, error = "构建器正忙，请稍后重试" }
    end

    self.active_apps[app_id] = true
    self.active_builds = self.active_builds + 1
    local _slot_guard <close> = setmetatable({}, {
        __close = function()
            self.active_apps[app_id] = nil
            self.active_builds = math.max(0, self.active_builds - 1)
            if self.active_builds == 0 and self.close_waiter then
                local waiter = self.close_waiter
                self.close_waiter = nil
                skynet.wakeup(waiter)
            end
        end,
    })
    local _ = _slot_guard

    local ok, result = pcall(self._execute_build, self, req, cfg, opts)
    if not ok then
        local msg = extract_error_message(result, "应用封闭构建失败")
        log.failure("app_builder", "build_from_git app=" .. tostring(app_id) .. " build=" .. tostring(build_id), msg)
        return { ok = false, error = msg }
    end
    return result
end

function AppBuilder:_execute_build(req, cfg, opts)
    local app_id = req.app_id
    local build_id = req.build_id
    local commit_sha = req.commit_sha
    assert(type(commit_sha) == "string" and #commit_sha == 40 and commit_sha:match("^[0-9a-f]+$"),
        "commit_sha 必须是 40 位小写十六进制提交哈希")
    local registry_host = req.registry_host
    assert(type(registry_host) == "string" and registry_host ~= "" and not registry_host:find("[%s%c/]"),
        "目标镜像仓库地址无效")
    local org = req.org
    assert(type(org) == "string" and org ~= "" and org:match("^[A-Za-z0-9._-]+$"),
        "目标组织名无效")
    assert(type(req.push_username) == "string" and req.push_username ~= "", "缺少推镜机器人用户名")
    assert(type(req.push_token) == "string" and req.push_token ~= "", "缺少推镜机器人令牌")

    local work_dir = assert(mkdtemp("/tmp/skynet-builder-XXXXXX"))
    stat.chmod(work_dir, tonumber("700", 8))
    local work_guard <close> = setmetatable({}, {
        __close = function() SourceValidator.remove_tree(work_dir) end,
    })
    local _ = work_guard

    local use_skynet = opts.skynet
    if use_skynet == nil then
        use_skynet = skynet
    end
    local now_ms = opts.now_ms or function()
        if type(use_skynet) == "table" and type(use_skynet.now) == "function" then
            return math.floor(use_skynet.now() * 10)
        end
        return math.floor(os.clock() * 1000)
    end
    -- 全链路统一构建总预算（默认 180s，严格小于 App Center 210s RPC 超时），各阶段共享剩余预算并在推镜前硬停，防止超时后产生孤儿镜像。
    local total_budget_ms = math.tointeger(cfg.build_timeout_ms) or 180000
    local deadline_ms = now_ms() + total_budget_ms
    local function remaining_ms(stage_cap_ms, stage_label)
        local left = deadline_ms - now_ms()
        if left < 1000 then
            error(string.format("构建总耗时已达上限（%ds），中止后续阶段：%s",
                math.floor(total_budget_ms / 1000), tostring(stage_label or "")), 0)
        end
        if stage_cap_ms and stage_cap_ms > 0 then
            return math.min(stage_cap_ms, left)
        end
        return left
    end

    -- 1. 持单仓机器人凭据拉取 main、核验 commit_sha 为 main 祖先，并按共享白名单提取原始 Git blob。
    local fetch_fn = self.fetch_fn or SourceValidator.fetch_and_extract
    local extracted = fetch_fn(work_dir, req, {
        git_timeout_ms = remaining_ms(cfg.git_timeout_ms, "拉取源码"),
        skynet = use_skynet,
        launcher = opts.launcher,
    })

    -- 2. 校验 server/VERSION、server/deploy.json、协议文件与服务入口。
    local meta = SourceValidator.validate_metadata(extracted.src_dir, app_id)

    -- 3. 预检测试槽资源额度：超额直接返回 deploy，不编译、不推镜，由 App Center 统一在短锁内复检并建额度单。
    if SourceValidator.exceeds_test_quota(meta.deploy, req.test_quota) then
        return {
            ok = true,
            status = "quota_exceeded",
            app_id = app_id,
            build_id = build_id,
            commit_sha = commit_sha,
            deploy = meta.deploy,
        }
    end

    -- 4. 在扩展 git-sandbox（0 TCP + 文件白名单 + 零凭据 env）中校验 Lua/Proto 并封闭编译前端。
    local compile_dir = work_dir .. "/compile"
    local compile_fn = self.compile_fn or IsolatedCompiler.compile
    local compiled = compile_fn(extracted.src_dir, compile_dir, meta, {
        sdk_app_root = cfg.sdk_app_root,
        client_toolchain_root = cfg.client_toolchain_root,
        client_toolchain_bin = cfg.client_toolchain_bin,
        git_sandbox_bin = cfg.git_sandbox_bin,
        compile_timeout_ms = remaining_ms(cfg.compile_timeout_ms, "隔离编译"),
        skip_sdk_checks = opts.skip_sdk_checks,
        skip_client_build = opts.skip_client_build,
        fake_client_builder = opts.fake_client_builder,
        skynet = use_skynet,
        launcher = opts.launcher,
    })

    -- 5. 打包无特权 OCI 叠层 tar，并执行两步独立 crane（平台仓叠层 → Gitea bot-push 推镜）。
    local layer_tar = work_dir .. "/layer.tar"
    LayerBuilder.build_layer(compiled.bundle_dir, layer_tar)

    local new_tag = string.format("%s/%s/%s:build-%s", registry_host, org, app_id, build_id)
    local out_tar = work_dir .. "/image.tar"
    local append_fn = self.crane_append_to_file or crane.append_to_file
    local push_fn = self.crane_push or crane.push

    append_fn(cfg.base_image, layer_tar, new_tag, out_tar, {
        insecure = cfg.crane_insecure == true,
        platform = cfg.crane_platform,
        env = { DOCKER_CONFIG = "/registry-auth" },
        timeout_ms = remaining_ms(total_budget_ms, "基础镜像叠层"),
        skynet = use_skynet,
        launcher = opts.launcher,
    })

    local push_auth_dir = write_docker_config(
        work_dir .. "/creds/push-auth",
        registry_host,
        req.push_username,
        req.push_token
    )
    local push_insecure = req.gitea_insecure == true
    if type(req.repo_url) == "string" and req.repo_url:sub(1, 8) == "https://" then
        assert(not push_insecure, "HTTPS Gitea 禁止跳过 TLS 校验")
    end
    local pinned_image = push_fn(out_tar, new_tag, {
        insecure = push_insecure,
        env = { DOCKER_CONFIG = push_auth_dir },
        timeout_ms = remaining_ms(total_budget_ms, "推送 Gitea 镜像"),
        skynet = use_skynet,
        launcher = opts.launcher,
    })

    log.info("app_builder", "built", "app=%s build=%s commit=%s image_id=%s",
        app_id, build_id, commit_sha:sub(1, 12), tostring(pinned_image))

    return {
        ok = true,
        status = "built",
        app_id = app_id,
        build_id = build_id,
        commit_sha = commit_sha,
        image = new_tag,
        image_id = pinned_image,
        version = meta.version,
        name = compiled.name,
        deploy = meta.deploy,
    }
end

function AppBuilder:begin_close()
    self.closing = true
end

function AppBuilder:close()
    self.closing = true
    if self.active_builds > 0 then
        self.close_waiter = coroutine.running()
        skynet.timeout(CLOSE_WAIT_TICKS, function()
            if self.close_waiter then
                local waiter = self.close_waiter
                self.close_waiter = nil
                skynet.wakeup(waiter)
            end
        end)
        skynet.wait(self.close_waiter)
    end
    return self.active_builds == 0
end

return AppBuilder
