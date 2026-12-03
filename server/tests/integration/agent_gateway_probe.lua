local gateway = require("integration.gateway_socket")
local support = require("integration.support")
local enum = require("enum")
local crypt = require("skynet.crypt")
local httpc = require("http.httpc")
local cjson = require("cjson")

local M = {}

local function last(session)
    return session.messages[#session.messages]
end

local function check_failure_log(path, session, stage, reason)
    local file <close> = assert(io.open(path))
    local id = last(session).run_id
    local expected = "[agent.session] run session=" .. session.id .. " run=" .. id ..
        " stage=" .. stage .. " reason=" .. reason
    for line in file:lines() do
        local start = line:find(expected, 1, true)
        if start then
            support.equal(line:sub(start), expected)
            return
        end
    end
    error("找不到任务失败日志 " .. id)
end

local function chat_flow(login, app_log)
    local client, snapshot, username = login()
    support.equal(#snapshot.chat_sessions, 0)
    local first = client:send_message(nil, "[e2e:success]")
    local session_id = first.id
    support.equal(last(first).content, "E2E 成功")
    support.equal(last(first).ret, 0, "成功消息不应携带错误码")
    client:send_message(session_id, "[e2e:history-set]")
    client:close()
    local restored, restored_snapshot = login(username)
    support.equal(restored_snapshot.user_id, snapshot.user_id)
    support.equal(#restored_snapshot.chat_sessions[1].session.messages, 0)
    support.equal(#restored:history(session_id).messages, 4)
    support.equal(last(restored:send_message(session_id, "[e2e:history-check]")).content, "E2E 历史通过")
    local failed = restored:send_message(session_id, "[e2e:error]")
    support.equal(last(failed).status, enum.message_status.failed)
    support.equal(last(failed).ret, 17)
    check_failure_log(app_log, failed, "request_model", "LLM 响应失败 server_error")
    local retry = restored:request("AgentChatReq", { session_id = session_id, retry_run_id = last(failed).run_id })
    support.equal(#retry.chat_session.session.messages, #failed.messages)
    support.equal(last(retry.chat_session.session).id, last(failed).id)
    local retried = restored:wait_run(retry.chat_session.session.run_id)
    support.equal(last(retried).status, enum.message_status.failed)
    check_failure_log(app_log, retried, "request_model", "LLM 响应失败 server_error")
    support.equal(last(restored:send_message(session_id, "[e2e:stall]", 1000)).status, enum.message_status.failed)
    support.equal(last(restored:send_message(session_id, "[e2e:success]")).content, "E2E 成功")
    restored:close()
end

local function multi_user_flow(login)
    local a, snapshot, username = login()
    local b, b_snapshot = login(username)
    local other = login()
    support.equal(#snapshot.chat_sessions, 0)
    support.equal(#b_snapshot.chat_sessions, 0)
    local project = a:cloud_project()
    support.equal(other:request("AgentChatReq", { text = "跨账号", cloud_project = project }).ret, 12)
    support.equal(b:request("AgentSnapshotReq").snapshot.cloud_projects[1], project)
    local ack = a:request("AgentChatReq", { cloud_project = project, text = "[e2e:slow]" })
    local session_id, run_id = ack.chat_session.session.id, ack.chat_session.session.run_id
    local started = b:wait_for(function(event)
        return event.name == "AgentSessionUpdatedNtf" and event.payload.chat_session.session.run_id == run_id
    end)
    support.equal(started.payload.chat_session.session.id, session_id)
    support.equal(b:request("AgentChatReq", { session_id = session_id, text = "竞争" }).ret, 4)
    support.equal(other:request("AgentMessageCancelReq", { session_id = session_id, run_id = run_id }).ret, 2)
    support.equal(last(b:send_message(nil, "[e2e:success]")).status, enum.message_status.completed)
    support.equal(b:request("AgentMessageCancelReq", { session_id = session_id, run_id = run_id }).ret, 1)
    support.equal(last(a:wait_run(run_id)).status, enum.message_status.cancelled)
    support.equal(last(b:wait_run(run_id)).status, enum.message_status.cancelled)
    local offline = a:request("AgentChatReq", { session_id = session_id, text = "[e2e:slow]" })
    a:close()
    b:close()
    local restored, restored_snapshot = login(username)
    local state
    for _, item in ipairs(restored_snapshot.chat_sessions) do
        if item.session.id == session_id then state = item.session end
    end
    assert(state, "重连后会话丢失")
    local complete = state.run_id ~= "" and restored:wait_run(offline.chat_session.session.run_id)
        or restored:history(session_id)
    support.equal(last(complete).status, enum.message_status.completed)
    support.equal(last(complete).content, "E2E 慢速完成")
    restored:close()
    support.equal(#other:request("AgentSnapshotReq").snapshot.chat_sessions, 0)
    other:close()
end

local function app_center_flow(login, config)
    local admin = login("fixture-reviewer")
    local reader = login("app-center-reader")
    local peer = login("app-center-peer")
    local observer = login("app-center-observer")
    local function agent_addresses()
        return support.console(18003, 'call .main "status"')
    end
    assert(agent_addresses():find(".agent_2", 1, true))
    local public = reader:request("AppCenterListReq")
    support.equal(#public.catalog, 2)
    support.equal(public.catalog[1].app_id, "agent")
    support.equal(public.catalog[1].online, true)
    assert(reader:request("AppCenterClientPackageFileReq", {
        app_id = "agent", path = "manifest.json", max_bytes = 4096,
    }).ret ~= 1)
    support.equal(#(public.services or {}), 0)
    local change = { app_id = "agent", enabled = false }
    assert(reader:request("AppCenterSetReq", change).ret ~= 1)
    support.equal(#admin:request("AppCenterListReq").services, 2)
    assert(peer:request("AppCenterSetReq", change).ret ~= 1)
    local active = reader:request("AgentChatReq", { cloud_project = reader:cloud_project(), text = "[e2e:header-stall]" })
        .chat_session.session
    support.equal(observer:request("AgentDesktopRegisterReq", {
        device_id = "desktop", name = "Desktop", authorization_id = "app-center-auth",
    }).ret, 1)
    local target = { device_id = "desktop", workspace_id = "workspace", directory = "/project", platform = "macos" }
    support.equal(observer:request("AgentChatReq", { execution_target = target, text = "[e2e:success]" }).ret, 1)
    local action = observer:wait_for(function(event) return event.name == "AgentExecutionActionNtf" end).payload
    local stopping = admin:allocate_message_id()
    admin:send_request(stopping, "AppCenterSetReq", change)
    observer:wait_for(function(event)
        return event.name == "AppCenterChangedNtf" and event.payload.app_id == "agent" and not event.payload.enabled
    end)
    local repeated = admin:allocate_message_id()
    admin:send_request(repeated, "AppCenterSetReq", change)
    assert(observer:request("AgentSnapshotReq").ret ~= 1)
    local receipt = { request_id = action.request_id, result = '{"ok":true,"project":{"workspace":"/project"}}' }
    support.equal(observer:request("AgentExecutionResultReq", receipt).ret, 1)
    for _, id in ipairs({ stopping, repeated }) do
        support.equal(admin:wait_for(function(event) return event.message_id == id end).payload.ret, 1)
    end
    assert(observer:request("AgentExecutionResultReq", receipt).ret ~= 1)
    support.equal(last(reader:wait_run(active.run_id)).status, enum.message_status.cancelled)
    support.equal(reader:request("AppCenterListReq").catalog[1].online or false, false)
    assert(peer:request("AgentSnapshotReq").ret ~= 1)
    assert(reader:request("AgentChatReq", { text = "已下线" }).ret ~= 1)
    support.equal(admin:request("AppCenterSetReq", change).ret, 1)
    assert(not pcall(agent_addresses))
    support.equal(admin:request("AppCenterListReq").services[1].instances, 0)
    change.enabled = true
    support.equal(admin:request("AppCenterSetReq", change).ret, 1)
    local current = agent_addresses()
    assert(current:find(".agent_2", 1, true))
    support.equal(admin:request("AppCenterSetReq", change).ret, 1)
    support.same(agent_addresses(), current)
    local restored = reader:request("AgentSnapshotReq").snapshot.chat_sessions[1]
    support.equal(restored.cloud_project, "验收项目")
    support.equal(restored.session.id, active.id)
    support.equal(last(reader:history(active.id)).status, enum.message_status.cancelled)
    support.equal(last(reader:send_message(active.id, "[e2e:success]")).status, enum.message_status.completed)
    support.equal(last(reader:send_message(nil, "[e2e:success]")).status, enum.message_status.completed)
    change.enabled = false
    support.equal(admin:request("AppCenterSetReq", change).ret, 1)
    support.control(config, "stop")
end

local function persistent_auth_flow(connect, gateway_url)
    local host = assert(gateway_url:match("^ws://([^/]+)"))
    local username = "persist-" .. crypt.hexencode(crypt.randomkey())

    -- 1. 原生客户端路径：注册 + remember_me -> resume_token 自动重连并轮换 -> 退出吊销。
    local first = connect()
    local reg = first:request("LoginReq", {
        username = username,
        registration = { password = gateway.fixture_password },
        remember_me = true,
    })
    support.equal(reg.ret, 1)
    assert(type(reg.resume_token) == "string" and #reg.resume_token == 64)
    first:close()

    local second = connect()
    local resumed = second:request("LoginReq", { username = username, resume_token = reg.resume_token })
    support.equal(resumed.ret, 1)
    assert(type(resumed.resume_token) == "string" and #resumed.resume_token == 64)
    assert(resumed.resume_token ~= reg.resume_token, "恢复登录后应轮换新令牌")
    support.equal(second:request("LoginLogoutReq").ret, 1)
    second:wait_for_close()

    local revoked = connect()
    assert(revoked:request("LoginReq", { username = username, resume_token = resumed.resume_token }).ret ~= 1)
    revoked:wait_for_close()

    -- 2. Web HttpOnly Cookie 路径：POST /auth/login -> session_ticket 建连 -> /auth/resume 轮换 -> /auth/logout。
    local function post_auth(path, payload, cookie)
        local recv = {}
        local headers = {
            ["content-type"] = "application/json",
            ["x-skynet-auth"] = "1",
        }
        if cookie then headers.cookie = cookie end
        local status, body = httpc.request("POST", host, path, recv, headers,
            payload and cjson.encode(payload) or "")
        return status, cjson.decode(body), recv["set-cookie"]
    end

    local login_status, login_body, login_cookie = post_auth("/auth/login", {
        username = username,
        password = gateway.fixture_password,
        remember_me = true,
    })
    support.equal(login_status, 200)
    assert(login_body.ok == true and type(login_body.ticket) == "string" and #login_body.ticket == 64)
    assert(type(login_cookie) == "string" and login_cookie:find("HttpOnly", 1, true))
    assert(login_cookie:find("SameSite=Strict", 1, true))
    local first_cookie = assert(login_cookie:match("(skynet_session=%x+)"))

    local web_socket = connect()
    local ticket_res = web_socket:request("LoginReq", { username = username, session_ticket = login_body.ticket })
    support.equal(ticket_res.ret, 1)
    assert((ticket_res.resume_token or "") == "", "Web 票据登录不得向脚本回传持久令牌")
    web_socket:close()

    local resume_status, resume_body, resume_cookie = post_auth("/auth/resume", nil, first_cookie)
    support.equal(resume_status, 200)
    assert(resume_body.ok == true and resume_body.username == username)
    local rotated_cookie = assert(resume_cookie:match("(skynet_session=%x+)"))
    assert(rotated_cookie ~= first_cookie, "HTTP 恢复应轮换 HttpOnly Cookie")

    local logout_status, logout_body, cleared_cookie = post_auth("/auth/logout", nil, rotated_cookie)
    support.equal(logout_status, 200)
    assert(logout_body.ok == true)
    assert(type(cleared_cookie) == "string" and cleared_cookie:find("Max-Age=0", 1, true))

    local dead_status, dead_body, dead_cookie = post_auth("/auth/resume", nil, rotated_cookie)
    support.equal(dead_status, 200)
    support.equal(dead_body.state, "rejected")
    assert(type(dead_cookie) == "string" and dead_cookie:find("Max-Age=0", 1, true))
end

local function protocol_flow(connect)
    local function rejected(payload, code, format)
        local client = connect()
        client:send_frame(payload, format)
        support.equal(client:wait_for_close(), code)
    end
    rejected("invalid", 1003, "text")
    rejected("\0\1", 1007)
    local temporary = connect()
    local compressed = temporary.protocol:encode_msg(1, "LoginReq", { username = "alice" })
    temporary:close()
    rejected("\255" .. compressed:sub(2), 1007)
    local oversized = connect()
    -- Linux 可能在发送方写完之前断开，仍应检测到异常关闭。
    local sent, failure = pcall(oversized.send_frame, oversized, string.rep("\0", 256 * 1024 + 1))
    assert(sent or failure == require("http.sockethelper").socket_error, failure)
    support.equal(oversized:wait_for_close(), 1006)
    local empty = connect()
    support.equal(empty:request("LoginReq", { username = "" }).ret, 12)
    support.equal(empty:wait_for_close(), 1008)
    local prelogin = connect()
    prelogin:send_request(1, "AgentChatReq")
    support.equal(prelogin:wait_for(function(event) return event.name == "RoutingError" end).payload.ret, 12)
    support.equal(prelogin:wait_for_close(), 1008)
    local ordered = connect()
    ordered:send_request(1, "LoginReq", {
        username = "ordered-" .. crypt.hexencode(crypt.randomkey()), registration = { password = gateway.fixture_password },
    })
    ordered:send_request(2, "AgentCloudProjectCreateReq", { name = "有序请求" })
    support.equal(ordered:wait_for(function(event) return event.message_id == 1 end).payload.ret, 1)
    support.equal(ordered:wait_for(function(event) return event.message_id == 2 end).payload.ret, 1)
    ordered:send_request(3, "LoginReq", { username = "second" })
    support.equal(ordered:wait_for_close(), 1008)
end

local function project_flow(login)
    local mac, _, username = login()
    local phone = login(username)
    local name = mac:cloud_project()
    local function cloud(client)
        for _, project in ipairs(client:request("AgentSnapshotReq").snapshot.projects) do
            if project.cloud_project == name and not project.removed then return project end
        end
    end
    local project = assert(cloud(mac))
    support.equal(mac:request("AgentProjectUpdateReq", { project_id = project.id, display_name = "展示名" }).ret, 1)
    support.equal(phone:request("AgentProjectUpdateReq", { project_id = project.id, pinned = true }).ret, 1)
    support.equal(cloud(mac).display_name, "展示名")
    assert(cloud(mac).pinned)
    support.equal(phone:request("AgentProjectUpdateReq", { project_id = project.id, pinned = false }).ret, 1)
    assert(not cloud(mac).pinned)
    local started = mac:request("AgentChatReq", { cloud_project = name, text = "[e2e:slow]" }).chat_session.session
    local remove = { project_id = project.id, session_count = 1 }
    assert(phone:request("AgentProjectDeleteReq", remove).ret ~= 1)
    assert(phone:request("AgentSessionDeleteReq", { session_id = started.id }).ret ~= 1)
    mac:wait_run(started.run_id)
    support.equal(phone:request("AgentSessionDeleteReq", { session_id = started.id }).ret, 1)
    support.equal(#mac:request("AgentSnapshotReq").snapshot.chat_sessions, 0)
    support.equal(cloud(mac).id, project.id)
    mac:send_message(nil, "[e2e:success]")
    assert(phone:request("AgentProjectDeleteReq", { project_id = project.id, session_count = 0 }).ret ~= 1)
    support.equal(phone:request("AgentProjectDeleteReq", remove).ret, 1)
    assert(not cloud(mac))
    mac:cloud_project()
    assert(cloud(mac).id ~= project.id)
    support.equal(mac:request("AgentChatReq", { cloud_project = name, project_id = project.id, text = "旧项目" }).ret, 12)
    assert(phone:request("AgentProjectDeleteReq", remove).ret ~= 1)
    local target = { device_id = "mac", workspace_id = "one", directory = "/local/demo", platform = "macos" }
    local registration = { device_id = "mac", name = "Mac", authorization_id = "token", workspaces = { target } }
    support.equal(mac:request("AgentDesktopRegisterReq", registration).ret, 1)
    local catalog = phone:request("AgentSnapshotReq").snapshot.projects
    local local_id
    for _, item in ipairs(catalog) do if item.target then local_id = item.id end end
    mac:close()
    support.equal(phone:request("AgentProjectDeleteReq", { project_id = assert(local_id) }).ret, 1)
    local reconnect = login(username)
    support.equal(reconnect:request("AgentDesktopRegisterReq", registration).ret, 1)
    for _, item in ipairs(reconnect:request("AgentSnapshotReq").snapshot.projects) do
        if item.id == local_id then assert(item.removed) end
    end
    assert(reconnect:request("AgentChatReq", { execution_target = target, text = "已撤销" }).ret ~= 1)
    reconnect:close()
    phone:close()
end

local function storage_flow(login)
    local user, snapshot = login()
    local other = login("fixture-reviewer")
    local default = user:request("AgentStorageUsageReq")
    support.equal(default.ret, 1)
    support.equal(default.used_bytes, 0)
    assert(not user:request("AgentStoragePolicyGetReq").storage_limit)
    assert(user:request("AgentStoragePolicySetReq", { limit_mib = 1 }).ret ~= 1)
    support.equal(other:request("AgentStoragePolicySetReq", { limit_mib = 1 }).ret, 1)
    local name = user:cloud_project()
    local project = assert(user:request("AgentSnapshotReq").snapshot.projects[1])
    local storage = assert(project.id:match("^project/(%x+)$"))
    local root = assert(os.getenv("AGENT_WORKSPACE_ROOT")) .. "/" .. crypt.hexencode(snapshot.user_id)
        .. "/projects-by-id/" .. storage
    support.equal(user:request("AgentCloudProjectCreateReq", { name = "小项目" }).ret, 1)
    do
        local file <close> = assert(io.open(root .. "/output", "wb"))
        assert(file:write(string.rep("x", 1024 * 1024)))
    end
    local full = user:request("AgentStorageUsageReq")
    support.equal(full.limit_mib, 1)
    support.equal(#full.projects, 2)
    support.equal(full.projects[1].project_id, project.id)
    support.equal(full.projects[2].name, "小项目")
    support.equal(full.used_bytes, full.projects[1].used_bytes + full.projects[2].used_bytes)
    assert(full.used_bytes >= 1024 * 1024)
    support.equal(other:request("AgentStorageUsageReq").used_bytes, 0)
    support.equal(user:request("AgentCloudProjectCreateReq", { name = name }).ret, 1)
    support.equal(other:request("AgentCloudProjectCreateReq", { name = name }).ret, 1)
    local denied = user:request("AgentCloudProjectCreateReq", { name = "超额项目" })
    assert(denied.ret ~= 1 and denied.error.message:find("达到个人云端存储上限", 1, true))
    local existing = user:request("AgentChatReq",
        { cloud_project = name, project_id = project.id, text = "[e2e:success]" })
    support.equal(existing.ret, 1)
    user:wait_run(existing.chat_session.session.run_id)
    support.equal(user:request("AgentProjectDeleteReq", { project_id = project.id, session_count = 1 }).ret, 1)
    support.equal(user:request("AgentStorageUsageReq").used_bytes, full.projects[2].used_bytes)
    assert(not require("lfs").symlinkattributes(root))
    support.equal(user:request("AgentCloudProjectCreateReq", { name = "超额项目" }).ret, 1)
    support.equal(other:request("AgentStoragePolicySetReq", { use_default = true }).ret, 1)
    support.equal(user:request("AgentStorageUsageReq").limit_mib, default.limit_mib)
end

local function desktop_flow(login, app_log)
    local desktop, _, username = login()
    local phone = login(username)
    support.equal(desktop:request("AgentDesktopRegisterReq", {
        device_id = "desktop", name = "Desktop", authorization_id = "desktop-auth",
    }).ret, 1)
    local target = { device_id = "desktop", workspace_id = "workspace", directory = "/project", platform = "macos" }
    local args = { execution_target = target, text = "[e2e:success]" }
    support.equal(phone:request("AgentChatReq", args).ret, 12)
    local accepted = desktop:request("AgentChatReq", args)
    support.equal(accepted.ret, 1)
    local action = desktop:wait_for(function(event) return event.name == "AgentExecutionActionNtf" end).payload
    support.equal(action.operation, "project")
    support.equal(action.authorization_id, "desktop-auth")
    local result = { request_id = action.request_id, result = '{"ok":true,"project":{"workspace":"/project"}}' }
    support.equal(phone:request("AgentExecutionResultReq", result).ret, 2)
    support.equal(desktop:request("AgentExecutionResultReq", result).ret, 1)
    local complete = phone:wait_run(accepted.chat_session.session.run_id)
    support.equal(last(complete).content, "E2E 成功")
    for _, event in ipairs(phone.events) do assert(event.name ~= "AgentExecutionActionNtf") end
    local next_run = desktop:request("AgentChatReq", { session_id = complete.id, text = "检查项目" })
    local project = desktop:wait_for(function(event) return event.name == "AgentExecutionActionNtf" end).payload
    support.equal(desktop:request("AgentExecutionResultReq", {
        request_id = project.request_id,
        result = '{"ok":false,"error":"项目规则读取失败或超出上限: /private/secret-path"}'
    }).ret, 1)
    local failed = desktop:wait_run(next_run.chat_session.session.run_id)
    support.equal(last(failed).error.message, "对话请求失败，请稍后重试")
    check_failure_log(app_log, failed, "load_project", "项目规则读取失败或超出上限")
    desktop:close()
    phone:wait_for(function(event)
        return event.name == "AgentDesktopUpdatedNtf" and not event.payload.device.online
    end)
    phone:close()
end

local function configure_fixture(admin, login, config)
    local get, set = "AgentModelProviderGetReq", "AgentModelProviderSetReq"
    local empty = admin:request(get).model_provider
    support.equal(empty.revision or "", "")
    assert(not empty.api_key_configured)
    local user, snapshot = login("provider-history")
    support.equal(#(snapshot.models or {}), 0)
    assert(not user:request(get).model_provider)
    support.equal(user:request("AgentChatReq", { text = "问题" }).error.message, "Agent 管理员尚未配置模型服务")
    local create = {
        base_url = config.model_url,
        api_key = "first-fixture-key",
        models = {
            { id = "e2e-test-model", name = "测试 Flash" }, { id = "e2e-second-model", name = "测试 Pro" },
        },
        default_model_id = "e2e-test-model"
    }
    local function rejected(client, args, message)
        local response = client:request(set, args)
        assert(response.ret ~= 1)
        support.equal(response.error.message, message)
    end
    rejected(user, create, "需要 Agent 管理员权限")
    rejected(admin, {}, "请输入有效的 HTTP 或 HTTPS 基础地址，不含用户信息、查询或片段")
    rejected(admin, { base_url = create.base_url, models = create.models, default_model_id = create.default_model_id },
        "首次配置时请输入 API Key")
    support.equal(admin:request(set, create).ret, 1)
    local first = user:send_message(nil, "[e2e:before-rotation]")
    support.equal(last(first).content, "E2E 成功")
    local peer, identity = login("provider-admin")
    support.equal(admin:request("UserManagementSetAppAdminReq", {
        user_id = identity.user_id, app_id = "agent", enabled = true }).ret, 1)
    local view = peer:request(get).model_provider
    assert(view.api_key_configured and not view.api_key)
    local rotated = { base_url = create.base_url, models = create.models, default_model_id = create.default_model_id }
    rotated.revision, rotated.api_key = view.revision, "rotated-fixture-key"
    support.equal(admin:request(set, rotated).ret, 1)
    rotated.api_key = ""
    rejected(peer, rotated, "模型服务配置已被修改，请重新加载")
    rotated.revision = peer:request(get).model_provider.revision
    rotated.base_url = config.model_url .. "/other"
    rejected(peer, rotated, "服务地址已变更，请重新输入 API Key")
    rotated.base_url = config.model_url
    support.equal(peer:request(set, rotated).ret, 1)
    support.equal(last(user:send_message(first.id, "[e2e:success]")).content, "E2E 成功")
    support.equal(user:request("AgentPreferenceSetReq", { model_id = "e2e-second-model" }).ret, 1)
    local removed = user:send_message(nil, "[e2e:success]")
    support.equal(last(removed).content, "E2E 成功")
    rotated.revision = admin:request(get).model_provider.revision
    rotated.models = { create.models[1] }
    support.equal(admin:request(set, rotated).ret, 1)
    support.equal(user:request("AgentSnapshotReq").snapshot.default_model_id, "e2e-test-model")
    support.equal(last(user:send_message(nil, "[e2e:success]")).content, "E2E 成功")
end

function M.run(config)
    local clients = {}
    local function connect()
        local client = gateway.AgentSocket:new(config.gateway_url)
        clients[#clients + 1] = client
        return client:connect()
    end
    local function login(username)
        local client, snapshot, name = gateway.login(config.gateway_url, username)
        clients[#clients + 1] = client
        return client, snapshot, name
    end
    local function fixture_admin()
        local admin = gateway.open_account(config.gateway_url, "fixture-reviewer", gateway.fixture_password)
        clients[#clients + 1] = admin
        return admin
    end
    local ok, failure = xpcall(function()
        if config.mode == "configure_fixture" then
            configure_fixture(fixture_admin(), login, config)
            return
        end
        if config.mode == "configure_models" then
            local admin = fixture_admin()
            local args = assert(require("cjson").decode(io.read("a")))
            args.revision = admin:request("AgentModelProviderGetReq").model_provider.revision
            support.equal(admin:request("AgentModelProviderSetReq", args).ret, 1)
            return
        end
        if config.mode == "enable_agent" or config.mode == "disable_agent" then
            local admin = fixture_admin()
            local enabled = config.mode == "enable_agent"
            support.equal(admin:request("AppCenterSetReq", { app_id = "agent", enabled = enabled }).ret, 1)
            support.equal(admin:request("AgentSnapshotReq").ret == 1, enabled)
            print(enabled and "Agent 已启用，Gateway 可读取快照" or "Agent 已停用，Gateway 已撤下路由")
            return
        end
        if config.mode == "approve_agent" then
            local admin = connect()
            local status = admin:request("LoginRegistrationStatusReq").status
            if status == "setup_required" then
                local key = os.getenv("AGENT_TEST_BOOTSTRAP_KEY")
                if not key and config.server_log then
                    local file <close> = assert(io.open(config.server_log))
                    key = file:read("a"):match("首次超管注册 key=(%x+)")
                end
                support.equal(admin:request("LoginReq", {
                    username = "fixture-reviewer", registration = { password = gateway.fixture_password, bootstrap_key = assert(key) },
                }).ret, 1)
                support.equal(admin:request("UserManagementSetRegistrationReq", { enabled = true }).ret, 1)
            else
                admin:close()
                admin = fixture_admin()
            end
            local request_id = assert(os.getenv("AGENT_TEST_REQUEST_ID"))
            support.equal(admin:request("AppCenterReviewReq", {
                app_id = "agent", request_id = request_id, approve = true,
            }).ret, 1)
            return
        end
        if config.mode == "ready" or config.mode == "directory_ready" then
            local ready = fixture_admin()
            if config.mode == "ready" then
                support.equal(ready:request("AgentSnapshotReq").ret, 1)
            else
                support.equal(#ready:request("AppCenterListReq").services, 2)
            end
            return
        end
        if config.mode == "offline_restart" then
            local admin = fixture_admin()
            support.equal(admin:request("AppCenterListReq").catalog[1].online or false, false)
            assert(admin:request("AgentSnapshotReq").ret ~= 1)
            local file <close> = assert(io.open(config.server_log))
            assert(not file:read("a"):find("LAUNCH snlua agent", 1, true), "已下线的 Agent 在重启时被创建")
            support.equal(admin:request("AppCenterListReq").services[1].instances, 0)
            support.equal(admin:request("AppCenterSetReq", { app_id = "agent", enabled = true }).ret, 1)
            support.equal(admin:request("AppCenterListReq").services[1].instances, 2)
            support.equal(#admin:request("AgentSnapshotReq").snapshot.chat_sessions, 0)
            local provider = admin:request("AgentModelProviderGetReq").model_provider
            assert(provider.api_key_configured and provider.models[1].id == "e2e-test-model")
            local user, snapshot = login("provider-history")
            local removed, retained = false, false
            for _, summary in ipairs(snapshot.chat_sessions) do
                assert((summary.recovery_notice or "") == "")
                local chat = user:request("AgentSessionHistoryReq", { session_id = summary.session.id }).chat_session
                if chat.model_id == "e2e-second-model" then
                    support.equal(chat.recovery_notice, "原模型不可用，请重新选择")
                    support.equal(user:request("AgentSessionModelSetReq", {
                        session_id = chat.session.id, model_id = "e2e-test-model" }).ret, 1)
                    removed = true
                else
                    assert((chat.recovery_notice or "") == "")
                    retained = true
                end
                support.equal(last(user:send_message(chat.session.id, "[e2e:success]")).content, "E2E 成功")
            end
            assert(removed and retained)
            print("真实节点重启后保持零实例，重新上线按配置注册成功")
            return
        end
        if config.mode == "live_tools" then
            local admin = fixture_admin()
            local provider = admin:request("AgentModelProviderGetReq").model_provider
            local original = provider.permission_model_id or ""
            local function permission_model(id)
                local settings = admin:request("AgentModelProviderGetReq").model_provider
                settings.permission_model_id = id
                support.equal(admin:request("AgentModelProviderSetReq", settings).ret, 1)
            end
            local alternate
            for _, option in ipairs(provider.models) do
                if option.id ~= provider.default_model_id then
                    alternate = option.id; break
                end
            end
            if alternate then permission_model(alternate) end
            local client = login()
            local prompt = "请按顺序在此会话目录实际调用三个工具。先用 apply_patch 新建 probe.txt，正文为 dispatch-ok。" ..
                "再用 exec_command 启动 cat probe.txt && read -r line && echo got-$line，设置 tty=true、yield_time_ms=1。" ..
                "最后用 write_stdin 向该 session_id 输入 done 及换行，等到进程退出。"
            local session = client:send_message(nil, prompt, 16000)
            local result = last(session)
            support.equal(result.status, enum.message_status.completed)
            local calls = {}
            for _, call in ipairs(result.tool_calls) do
                assert(call.status == "completed", call.name .. " " .. call.status .. " " .. (call.error or ""))
                assert(call.permission_allowed, "缺少工具的权限判断")
                calls[call.name] = call
            end
            if alternate then
                local history = client:request("AgentSessionHistoryReq", { session_id = session.id }).chat_session
                support.equal(history.model_id, provider.default_model_id)
                support.equal(history.permission_model_id, alternate)
                permission_model(original)
                print("独立权限模型运行 " .. result.run_id)
            end
            local patch = assert(calls.apply_patch, "缺少补丁记录")
            assert(table.concat(patch.changed_files, "\n"):find("probe.txt", 1, true), "缺少实际修改的文件")
            local diff = assert(patch.patch_diffs and patch.patch_diffs[1], "缺少执行差异")
            support.equal(diff.operation, "add")
            assert(diff.unified_diff:find("@@ -0,0 +1,1 @@\n+dispatch-ok\n", 1, true), "缺少新增行号与内容")
            local command = assert(calls.exec_command, "缺少启动记录")
            local input = assert(calls.write_stdin, "缺少终端输入记录")
            assert(command.process_id ~= "" and input.process_id == command.process_id, "未续用同一个进程")
            assert((command.output .. input.output):find("dispatch-ok", 1, true), "未读到补丁内容")
            assert(input.output:find("got-done", 1, true), "进程未收到输入")
            support.equal(input.exit_code, 0)
            print("真实模型已通过网关完成补丁、命令和终端续写")
            return
        end
        if config.mode == "live" then
            local client, snapshot, username = login()
            local marker = crypt.hexencode(crypt.randomkey())
            local prompt = config.live_prompt .. "\n请记住本轮验收代号 " .. marker
            local session = client:send_message(nil, prompt, 12000)
            local result = last(session)
            support.equal(result.status, enum.message_status.completed, "真实模型未成功完成")
            support.equal(result.ret, 0, "成功消息不应携带错误码")
            assert(result.content ~= "", "真实模型未返回内容")
            local admin = fixture_admin()
            support.equal(admin:request("AppCenterSetReq", { app_id = "agent", enabled = false }).ret, 1)
            support.equal(admin:request("AppCenterSetReq", { app_id = "agent", enabled = true }).ret, 1)
            client:close()
            local next_client, restored = login(username)
            support.equal(restored.user_id, snapshot.user_id)
            support.equal(restored.chat_sessions[1].session.id, session.id)
            support.equal(last(next_client:history(session.id)).content, result.content)
            local recall = "请只回复我上一轮给出的验收代号。"
            local follow = next_client:send_message(session.id, recall, 12000)
            support.equal(last(follow).status, enum.message_status.completed)
            assert(last(follow).content:find(marker, 1, true), "原会话模型上下文没有恢复")
            local other, independent = login()
            support.equal(#independent.chat_sessions, 0)
            support.equal(other:request("AgentMessageCancelReq", {
                session_id = session.id, run_id = result.run_id,
            }).ret, 2)
            print("真实模型通过 Agent 重启前后两轮上下文验证")
            return
        end
        protocol_flow(connect)
        persistent_auth_flow(connect, config.gateway_url)
        chat_flow(login, config.app_log)
        multi_user_flow(login)
        project_flow(login)
        storage_flow(login)
        desktop_flow(login, config.app_log)
        app_center_flow(login, config)
        print("网关测试通过：用户路由、离线恢复、多端同步、并发、" ..
            "上下文、取消、重试与协议边界")
    end, debug.traceback)
    for _, client in ipairs(clients) do client:close() end
    assert(ok, failure)
end

return M
