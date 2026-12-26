local skynet = require("skynet")
local gateway = require("testkit.gateway_socket")
local support = require("testkit.platform_support")
local enum = require("enum")
local crypt = require("skynet.crypt")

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
    check_failure_log(app_log, failed, "request_model", "llm_response_failed invalid_request_error")
    local failed_total = (failed.message_start or 0) + #failed.messages
    local retry = restored:request("AgentChatReq", { session_id = session_id, text = "[e2e:error]" })
    support.equal(retry.chat_session.session.message_start, failed_total)
    assert(last(retry.chat_session.session).id ~= last(failed).id, "重试应生成新一轮助手消息")
    local retried = restored:wait_run(retry.chat_session.session.run_id)
    support.equal(last(retried).status, enum.message_status.failed)
    support.equal(#restored:history(session_id).messages, failed_total + 2)
    check_failure_log(app_log, retried, "request_model", "llm_response_failed invalid_request_error")
    support.equal(last(restored:send_message(session_id, "[e2e:stall]", 1500)).status, enum.message_status.failed)
    support.equal(last(restored:send_message(session_id, "[e2e:success]")).content, "E2E 成功")
    restored:close()
end

local function phase1_flow(login, fixture_admin)
    local user, _, username = login()
    local admin = fixture_admin()

    -- 1.1 第 3 类瞬态失败自动退避重试 + 状态提示下发与恢复清空
    local ack = user:request("AgentChatReq", {
        cloud_project = user:cloud_project(),
        text = "[e2e:retry-recover]",
    })
    support.equal(ack.ret, 1)
    local session_id = ack.chat_session.session.id
    local run_id = ack.chat_session.session.run_id
    local notice_ev = user:wait_for(function(event)
        if event.name ~= "AgentSessionUpdatedNtf" then return false end
        local s = event.payload and event.payload.chat_session and event.payload.chat_session.session
        return s and s.id == session_id and type(s.status_notice) == "string" and s.status_notice ~= ""
    end, 1000)
    assert(notice_ev.payload.chat_session.session.status_notice:find("重试", 1, true), "退避期间应下发重试状态提示")
    local recovered = user:wait_run(run_id, 1500)
    support.equal(last(recovered).status, enum.message_status.completed)
    support.equal(last(recovered).content, "E2E 退避恢复成功")
    support.equal(recovered.status_notice or "", "", "恢复完成后应清空状态提示")
    local msg_usage = last(recovered).usage
    assert(msg_usage and msg_usage.input_tokens == 2048 and msg_usage.cached_tokens == 1024
        and msg_usage.output_tokens == 20 and msg_usage.requests == 1, "助手消息应携带单轮用量")

    -- 1.2 首轮异步自动标题总结 -> 手动重命名并置顶 -> 重连保留且新轮不覆盖 -> 正文搜索命中
    local function find_session_meta(client)
        for _, item in ipairs(client:request("AgentSnapshotReq").snapshot.chat_sessions or {}) do
            if item.session.id == session_id then return item.session end
        end
    end
    support.until_true(function()
        local meta = find_session_meta(user)
        return meta and meta.title == "自动总结测试标题"
    end, "首轮完成后应异步更新 LLM 总结标题", 500)

    local renamed = user:request("AgentSessionUpdateReq", {
        session_id = session_id,
        title = "手动锁定标题",
    })
    support.equal(renamed.ret, 1)
    support.equal(renamed.chat_session.session.title, "手动锁定标题")
    support.equal(renamed.chat_session.session.title_locked, true)

    local pinned = user:request("AgentSessionUpdateReq", {
        session_id = session_id,
        pinned = true,
    })
    support.equal(pinned.ret, 1)
    support.equal(pinned.chat_session.session.pinned, true)
    support.equal(pinned.chat_session.session.title, "手动锁定标题")

    local second = user:send_message(session_id, "[e2e:success]")
    support.equal(second.title, "手动锁定标题")
    user:close()

    local restored, snapshot = login(username)
    local restored_meta
    for _, item in ipairs(snapshot.chat_sessions or {}) do
        if item.session.id == session_id then restored_meta = item.session end
    end
    assert(restored_meta, "重连后会话缺失")
    support.equal(restored_meta.title, "手动锁定标题")
    support.equal(restored_meta.pinned, true)
    support.equal(restored_meta.title_locked, true)

    local searched = restored:request("AgentSessionSearchReq", { query = "退避恢复" })
    support.equal(searched.ret, 1)
    local matched = false
    for _, hit in ipairs(searched.hits or {}) do
        if hit.session_id == session_id and (hit.snippet or ""):find("退避恢复", 1, true) then
            matched = true
        end
    end
    assert(matched, "正文搜索应命中退避恢复内容")

    -- 1.2b 追加式重发（带顶层 rewind_to）：重发第 2 轮后，作废内容不再被真实 Mongo 搜索命中，且分叉保留有效历史
    local full_hist = restored:history(session_id)
    assert(#full_hist.messages >= 4, "重发前应有至少 2 轮共 4 条消息")
    local turn2_user_id = full_hist.messages[3].id
    local rewound = restored:request("AgentSessionRewindReq", {
        session_id = session_id,
        anchor_message_id = turn2_user_id,
        mode = "edit",
        text = "[e2e:success] 追加重发关键词XYZ",
    })
    support.equal(rewound.ret, 1)
    local rewound_done = restored:wait_run(rewound.chat_session.session.run_id)
    support.equal(last(rewound_done).status, enum.message_status.completed)
    local search_new = restored:request("AgentSessionSearchReq", { query = "追加重发关键词XYZ" })
    support.equal(search_new.ret, 1)
    local matched_new = false
    for _, hit in ipairs(search_new.hits or {}) do
        if hit.session_id == session_id then matched_new = true end
    end
    assert(matched_new, "真实 Mongo 搜索应命中追加重发后的有效记录")
    local forked_after_rw = restored:request("AgentSessionForkReq", {
        session_id = session_id,
        anchor_message_id = last(rewound_done).id,
        mode = "after",
    })
    support.equal(forked_after_rw.ret, 1)
    local forked_hist = restored:history(forked_after_rw.chat_session.session.id)
    support.equal(#forked_hist.messages, 4)
    assert((forked_hist.messages[3].content or ""):find("追加重发关键词XYZ", 1, true), "分叉会话应透传 rewind_to 并仅保留有效轮次")

    -- 1.3 用量统计：普通用户可查本人、禁止查全站（fail-closed）；管理员可查全站与用户排行
    local me_usage
    support.until_true(function()
        me_usage = restored:request("AgentUsageSummaryReq", { scope = "me", range = "7d" })
        return me_usage.ret == 1 and me_usage.total and (me_usage.total.input_tokens or 0) >= 2048
    end, "个人用量汇总未在预期时间内落库", 500)
    local has_main = false
    for _, item in ipairs(me_usage.by_purpose or {}) do
        if item.key == "main" and item.usage and (item.usage.input_tokens or 0) >= 2048 then
            has_main = true
        end
    end
    assert(has_main, "按用途汇总缺少 main 统计")
    assert(restored:request("AgentUsageSummaryReq", { scope = "all", range = "7d" }).ret ~= 1, "普通用户不得查询全站用量")

    local all_usage = admin:request("AgentUsageSummaryReq", { scope = "all", range = "7d" })
    support.equal(all_usage.ret, 1)
    assert(all_usage.total and (all_usage.total.input_tokens or 0) >= 2048, "全站用量汇总缺少 token 计数")
    local saw_user = false
    for _, item in ipairs(all_usage.by_user or {}) do
        if item.username == username and item.usage and (item.usage.input_tokens or 0) >= 2048 then
            saw_user = true
        end
    end
    assert(saw_user, "全站按用户排行应包含真实用户名与用量")
    restored:close()
    admin:close()
end

local function task_events_flow(login)
    local client, _, username = login()
    local other = login()
    local project = client:cloud_project()
    local ack = client:request("AgentChatReq", {
        cloud_project = project,
        text = "[e2e:task-flow]",
    })
    support.equal(ack.ret, 1)
    local session_id = ack.chat_session.session.id
    local main_run_id = ack.chat_session.session.run_id
    assert(main_run_id ~= "", "缺少主轮次 run_id")

    local cancel_tid, ok_tid
    local saw_waiting = false
    client:wait_for(function(event)
        if event.name == "AgentTaskUpdatedNtf" and event.payload.session_id == session_id then
            local task = event.payload.task
            assert(task and task.run_id == main_run_id,
                "任务通知必须携带主 Run ID，实际=" .. tostring(task and task.run_id))
            if task.title == "待取消子任务" and task.status == "running" then
                cancel_tid = task.id
            elseif task.title == "正常子任务" and task.status == "running" then
                ok_tid = task.id
            end
        elseif event.name == "AgentSessionUpdatedNtf"
            and event.payload.chat_session
            and event.payload.chat_session.session.id == session_id then
            local ws = event.payload.chat_session.session.waiting_summary or ""
            if ws:find("等待", 1, true) then
                saw_waiting = true
            end
        end
        return cancel_tid ~= nil and ok_tid ~= nil and saw_waiting
    end, 1500)

    -- 跨用户隔离：其他用户不得取消此任务
    assert(other:request("AgentTaskCancelReq", {
        session_id = session_id,
        run_id = main_run_id,
        task_id = cancel_tid,
    }).ret ~= 1, "其他用户不得取消他人协作任务")

    -- 单任务精准取消：仅取消待取消子任务，不影响正常子任务与后续追问
    support.equal(client:request("AgentTaskCancelReq", {
        session_id = session_id,
        run_id = main_run_id,
        task_id = cancel_tid,
    }).ret, 1)

    local final_session = client:wait_run(main_run_id, 2000)
    support.equal(last(final_session).status, enum.message_status.completed)
    assert(
        (last(final_session).content or ""):find("全链路协作任务完成", 1, true) ~= nil,
        "最终回答缺少汇总文本，实际=" .. tostring(last(final_session).content)
    )
    support.equal(final_session.waiting_summary or "", "", "主轮次完成后应清空 waiting_summary")

    -- 确认另一用户快照隔离，不包含当前用户的协作会话
    local other_snap = other:request("AgentSnapshotReq", {}).snapshot
    for _, peer_chat in ipairs((other_snap and other_snap.chat_sessions) or {}) do
        assert(peer_chat.session.id ~= session_id, "其他用户快照不得泄漏协作会话")
    end

    local hist = client:history(session_id)
    local cards = last(hist).tasks or {}
    assert(#cards == 3, "应包含 3 张任务卡片（正常 t1、取消 t1、追问 t2），实际=" .. tostring(#cards))
    local saw_ok_t1, saw_cancel_t1, saw_ok_t2 = false, false, false
    for _, card in ipairs(cards) do
        support.equal(card.run_id, main_run_id)
        if card.id == ok_tid and card.turn_count == 1 then
            support.equal(card.status, "completed")
            support.equal(card.resumable, true)
            saw_ok_t1 = true
        elseif card.id == cancel_tid and card.turn_count == 1 then
            support.equal(card.status, "cancelled")
            saw_cancel_t1 = true
        elseif card.id == ok_tid and card.turn_count == 2 then
            support.equal(card.status, "completed")
            support.equal(card.resumable, true)
            saw_ok_t2 = true
        end
    end
    assert(saw_ok_t1 and saw_cancel_t1 and saw_ok_t2, "任务卡片状态或轮次不完整")

    -- 断连重连恢复验证：重启连接后历史卡片依然归一主 Run ID
    client:close()
    local restored = login(username)
    local restored_hist = restored:history(session_id)
    support.equal(#(last(restored_hist).tasks or {}), 3)
    for _, card in ipairs(last(restored_hist).tasks or {}) do
        support.equal(card.run_id, main_run_id)
    end
    restored:close()
    other:close()
end

local function multi_user_flow(login)
    local a, snapshot, username = login()
    local b, b_snapshot = login(username)
    local other = login()
    support.equal(#snapshot.chat_sessions, 0)
    support.equal(#b_snapshot.chat_sessions, 0)
    local project = a:cloud_project()
    support.equal(other:request("AgentChatReq", { text = "跨账号", cloud_project = project }).ret, 12)
    support.equal(b:request("AgentSnapshotReq").snapshot.projects[1].cloud_project, project)
    local ack = a:request("AgentChatReq", { cloud_project = project, text = "[e2e:stall]" })
    local session_id, run_id = ack.chat_session.session.id, ack.chat_session.session.run_id
    local started = b:wait_for(function(event)
        return event.name == "AgentSessionUpdatedNtf" and event.payload.chat_session.session.run_id == run_id
    end)
    support.equal(started.payload.chat_session.session.id, session_id)
    local steered = b:request("AgentChatReq", { session_id = session_id, text = "插话1" })
    support.equal(steered.ret, 1)
    support.equal(steered.chat_session.session.run_id, run_id)
    support.equal(#steered.chat_session.session.pending_steers, 1)
    for i = 2, 5 do
        support.equal(b:request("AgentChatReq", { session_id = session_id, text = "插话" .. i }).ret, 1)
    end
    support.equal(b:request("AgentChatReq", { session_id = session_id, text = "插话6" }).ret, 4)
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

local function app_center_flow(login, fixture_admin, config)
    local admin = fixture_admin()
    local reader = login("skynet-test-reader")
    local peer = login("skynet-test-peer")
    local observer = login("skynet-test-observer")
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
    local stopping = admin:allocate_message_id()
    admin:send_request(stopping, "AppCenterSetReq", change)
    observer:wait_for(function(event)
        return event.name == "AppCenterChangedNtf" and event.payload.app_id == "agent" and not event.payload.enabled
    end)
    local repeated = admin:allocate_message_id()
    admin:send_request(repeated, "AppCenterSetReq", change)
    assert(observer:request("AgentSnapshotReq").ret ~= 1)
    for _, id in ipairs({ stopping, repeated }) do
        support.equal(admin:wait_for(function(event) return event.message_id == id end).payload.ret, 1)
    end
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

local function persistent_auth_flow(connect, gateway_url, user_password)
    local username = "skynet-test-auth-" .. crypt.hexencode(crypt.randomkey()):sub(1, 8)
    local host = assert(gateway_url:match("^ws://([^/]+)"))

    -- 0. 未鉴权与浏览器携带 Bearer 的 WS Upgrade 均在握手前直接被拒绝。
    assert(not pcall(connect))
    assert(not pcall(connect, { Authorization = "Bearer " .. string.rep("0", 64) }))

    -- 1. 原生 Bearer 路径：POST /auth/register (bearer) -> WS Upgrade 带 Bearer 直连 -> /auth/resume -> /auth/logout 同步踢出。
    local reg_status, reg_body, reg_cookie = gateway.auth_post(gateway_url, "register", {
        username = username,
        password = user_password,
        remember_me = true,
    }, { bearer_mode = true })
    support.equal(reg_status, 200)
    assert(reg_body.ok == true)
    assert(type(reg_body.gateway_version) == "string" and #reg_body.gateway_version > 0)
    assert(type(reg_body.token) == "string" and #reg_body.token == 64)
    assert(reg_cookie == nil, "Bearer 模式不应设置 Cookie")
    assert(not pcall(connect, {
        Origin = "http://" .. host,
        Authorization = "Bearer " .. reg_body.token,
    }))
    local first = connect({ Authorization = "Bearer " .. reg_body.token })
    support.equal(first:request("UserManagementSelfReq").ret, 1)
    first:close()

    local resume_st, resume_b, resume_ck = gateway.auth_post(gateway_url, "resume", nil, { bearer = reg_body.token })
    support.equal(resume_st, 200)
    assert(resume_b.ok == true and resume_b.username == username and resume_b.token == nil)
    assert(type(resume_b.gateway_version) == "string" and #resume_b.gateway_version > 0)
    assert(resume_ck == nil)
    local second = connect({ Authorization = "Bearer " .. reg_body.token })
    support.equal(second:request("UserManagementSelfReq").ret, 1)
    local logout_st, logout_b = gateway.auth_post(gateway_url, "logout", nil, { bearer = reg_body.token })
    support.equal(logout_st, 200)
    assert(logout_b.ok == true)
    second:wait_for_close()

    local dead_st, dead_b = gateway.auth_post(gateway_url, "resume", nil, { bearer = reg_body.token })
    support.equal(dead_st, 200)
    support.equal(dead_b.state, "rejected")
    assert(not pcall(connect, { Authorization = "Bearer " .. reg_body.token }))

    -- 2. Web HttpOnly Cookie 路径：POST /auth/login (Path=/) -> WS Upgrade 带同源 Cookie -> 统一 32 条配额池优先淘汰离线会话。
    local login_status, login_body, login_cookie = gateway.auth_post(gateway_url, "login", {
        username = username,
        password = user_password,
        remember_me = true,
    })
    support.equal(login_status, 200)
    assert(login_body.ok == true)
    assert(login_body.token == nil, "Web Cookie 模式不得在响应体返回持久令牌")
    assert(type(login_cookie) == "string" and login_cookie:find("Path=/;", 1, true))
    assert(login_cookie:find("HttpOnly", 1, true))
    assert(login_cookie:find("SameSite=Strict", 1, true))
    local first_cookie = assert(login_cookie:match("(skynet_session_v1=%x+)"))

    -- 跨站 Origin 携带 Cookie 被 403 拦截，同源 Origin 放行。
    assert(not pcall(connect, { Origin = "http://evil.example", Cookie = first_cookie }))
    local web_socket = connect({ Origin = "http://" .. host, Cookie = first_cookie })
    support.equal(web_socket:request("UserManagementSelfReq").ret, 1)

    local resume_status, resume_body, resume_cookie = gateway.auth_post(gateway_url, "resume", nil,
        { cookie = first_cookie })
    support.equal(resume_status, 200)
    assert(resume_body.ok == true and resume_body.username == username)
    assert(resume_cookie == nil, "不透明令牌不轮换，/auth/resume 不应覆写 Cookie")

    -- 连续再登录 32 次（均为离线会话），应优先淘汰最老离线会话，保持当前在线 web_socket 不被误踢。
    local offline_tokens = {}
    for index = 1, 32 do
        local st, body = gateway.auth_post(gateway_url, "login", {
            username = username,
            password = user_password,
            remember_me = false,
        }, { bearer_mode = true })
        support.equal(st, 200)
        assert(body.ok == true)
        offline_tokens[index] = body.token
    end
    support.equal(web_socket:request("UserManagementSelfReq").ret, 1)
    local evicted_off_st, evicted_off_body = gateway.auth_post(gateway_url, "resume", nil,
        { bearer = offline_tokens[1] })
    support.equal(evicted_off_st, 200)
    support.equal(evicted_off_body.state, "rejected")

    -- 将剩余 31 条会话全部上线，再新增 1 次登录触发全在线淘汰，最老的 web_socket 同步被踢出。
    local extra_sockets = {}
    for index = 2, 32 do
        extra_sockets[#extra_sockets + 1] = connect({ Authorization = "Bearer " .. offline_tokens[index] })
    end
    local overflow_st, overflow_body = gateway.auth_post(gateway_url, "login", {
        username = username,
        password = user_password,
        remember_me = false,
    }, { bearer_mode = true })
    support.equal(overflow_st, 200)
    assert(overflow_body.ok == true)
    web_socket:wait_for_close()
    local evicted_st, evicted_body, evicted_cookie = gateway.auth_post(gateway_url, "resume", nil,
        { cookie = first_cookie })
    support.equal(evicted_st, 200)
    support.equal(evicted_body.state, "rejected")
    assert(type(evicted_cookie) == "string" and evicted_cookie:find("Max-Age=0", 1, true))
    for _, sock in ipairs(extra_sockets) do sock:close() end

    -- 退出最新会话成功。
    local logout_status, logout_body = gateway.auth_post(gateway_url, "logout", nil,
        { bearer = overflow_body.token })
    support.equal(logout_status, 200)
    assert(logout_body.ok == true)
end

local function protocol_flow(connect, gateway_url, user_password)
    local st, auth = gateway.auth_post(gateway_url, "register", {
        username = "skynet-test-proto-" .. crypt.hexencode(crypt.randomkey()):sub(1, 8),
        password = user_password,
    }, { bearer_mode = true })
    support.equal(st, 200)
    assert(auth.ok == true)
    local headers = { Authorization = "Bearer " .. auth.token }

    local function rejected(payload, code, format)
        local client = connect(headers)
        client:send_frame(payload, format)
        support.equal(client:wait_for_close(), code)
    end
    rejected("invalid", 1003, "text")
    rejected("\0\1", 1007)
    local temporary = connect(headers)
    local sample = temporary.protocol:encode_msg(1, "UserManagementSelfReq", {})
    temporary:close()
    rejected("\255" .. sample:sub(2), 1007)
    -- 畸形分片帧：总长超 4 MiB 返回 1009，首片非 0 偏移返回 1007。
    rejected(string.pack(">BI4I4", 5, 4 * 1024 * 1024 + 1, 0) .. string.rep("a", 192 * 1024), 1009)
    rejected(string.pack(">BI4I4", 5, 200 * 1024, 1) .. string.rep("a", 192 * 1024), 1007)
    local oversized = connect(headers)
    -- Linux 可能在发送方写完之前断开，仍应检测到异常关闭。
    local sent, failure = pcall(oversized.send_frame, oversized, string.rep("\0", 256 * 1024 + 1))
    assert(sent or failure == require("http.sockethelper").socket_error, failure)
    support.equal(oversized:wait_for_close(), 1006)

    local ordered = connect(headers)
    ordered:send_request(1, "UserManagementSelfReq", {})
    ordered:send_request(2, "AgentCloudProjectCreateReq", { name = "有序请求" })
    support.equal(ordered:wait_for(function(event) return event.message_id == 1 end).payload.ret, 1)
    support.equal(ordered:wait_for(function(event) return event.message_id == 2 end).payload.ret, 1)
    ordered:close()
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
    mac:close()
    phone:close()
end

local function storage_flow(login, fixture_admin)
    local user, snapshot = login()
    local other = fixture_admin()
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

local function configure_fixture(admin, login, config)
    local get, set, fetch = "AgentModelProviderGetReq", "AgentModelProviderSetReq", "AgentModelProviderFetchModelsReq"
    local empty = admin:request(get).model_provider
    support.equal(empty.revision or "", "")
    support.equal(#(empty.providers or {}), 0)
    support.equal(#(empty.supported_api_modes or {}), 1)
    support.equal(empty.supported_api_modes[1].id, "openai_responses")
    local user, snapshot = login("skynet-test-history")
    support.equal(#(snapshot.models or {}), 0)
    assert(not user:request(get).model_provider)
    support.equal(user:request("AgentChatReq", { text = "问题" }).error.message, "Agent 管理员尚未配置模型服务")

    -- 非管理员拒绝拉取模型列表；管理员传入地址与密钥可成功拉取。
    assert(user:request(fetch, {
        api_mode = "openai_responses",
        base_url = config.model_url,
        api_key = "first-fixture-key",
    }).ret ~= 1)
    local fetched = admin:request(fetch, {
        api_mode = "openai_responses",
        base_url = config.model_url,
        api_key = "first-fixture-key",
    })
    support.equal(fetched.ret, 1)
    support.equal(#(fetched.models or {}), 2)
    support.equal(fetched.models[1].id, "e2e-second-model")
    support.equal(fetched.models[2].id, "e2e-test-model")

    local create = {
        providers = {
            {
                id = "fixture",
                name = "测试供应商",
                api_mode = "openai_responses",
                base_url = config.model_url,
                api_key = "first-fixture-key",
                reasoning_efforts = { "low", "medium", "high" },
                models = {
                    { id = "e2e-test-model", name = "测试 Flash" },
                    { id = "e2e-second-model", name = "测试 Pro" },
                },
            },
        },
        default_model_id = "fixture/e2e-test-model",
    }
    local function rejected(client, args, message)
        local response = client:request(set, args)
        assert(response.ret ~= 1)
        support.equal(response.error.message, message)
    end
    rejected(user, create, "需要 Agent 管理员权限")
    rejected(admin, {}, "请配置 1–16 个模型供应商")
    rejected(admin, {
        providers = {
            {
                id = "fixture",
                name = "测试供应商",
                api_mode = "openai_responses",
                base_url = config.model_url,
                models = create.providers[1].models,
            },
        },
        default_model_id = create.default_model_id,
    }, "新增供应商时请输入 API Key")
    support.equal(admin:request(set, create).ret, 1)
    local first = user:send_message(nil, "[e2e:before-rotation]")
    support.equal(last(first).content, "E2E 成功")
    local peer, identity = login("skynet-test-app-admin")
    -- 1. 一次保存权限：末项无效整批原子拒绝（无部分写入）
    local invalid_batch = admin:request("UserManagementSetPermissionsReq", {
        user_id = identity.user_id,
        expected_system_role = "user",
        expected_app_admin_ids = {},
        app_admin_changes = {
            { app_id = "agent",           enabled = true },
            { app_id = "user-management", enabled = true },
        },
    })
    assert(invalid_batch.ret ~= 1)
    assert(not peer:request(get).model_provider)
    -- 2. 正确基线一次提交多个授权
    local granted_peer = admin:request("UserManagementSetPermissionsReq", {
        user_id = identity.user_id,
        expected_system_role = "user",
        expected_app_admin_ids = {},
        app_admin_changes = {
            { app_id = "agent",      enabled = true },
            { app_id = "app-center", enabled = true },
        },
    })
    support.equal(granted_peer.ret, 1)
    support.equal(granted_peer.account.system_role, "user")
    -- 3. 过期基线触发并发冲突，不覆盖已有授权
    local conflict_res = admin:request("UserManagementSetPermissionsReq", {
        user_id = identity.user_id,
        expected_system_role = "user",
        expected_app_admin_ids = {},
        app_admin_changes = { { app_id = "agent", enabled = false } },
    })
    assert(conflict_res.ret ~= 1)
    assert(conflict_res.error and conflict_res.error.message:find("权限已被他人更新", 1, true))
    -- 4. 明确收回 app-center 同时保留 agent
    local revoked_center = admin:request("UserManagementSetPermissionsReq", {
        user_id = identity.user_id,
        expected_system_role = "user",
        expected_app_admin_ids = { "app-center", "agent" },
        app_admin_changes = { { app_id = "app-center", enabled = false } },
    })
    support.equal(revoked_center.ret, 1)
    support.equal(#(revoked_center.account.app_admin_ids or {}), 1)
    support.equal(revoked_center.account.app_admin_ids[1], "agent")
    local view = peer:request(get).model_provider
    assert(view.providers[1].api_key_configured and not view.providers[1].api_key)
    local rotated = {
        revision = view.revision,
        providers = {
            {
                id = "fixture",
                name = "测试供应商",
                api_mode = "openai_responses",
                base_url = config.model_url,
                api_key = "rotated-fixture-key",
                reasoning_efforts = { "low", "medium", "high" },
                models = create.providers[1].models,
            },
        },
        default_model_id = create.default_model_id,
    }
    support.equal(admin:request(set, rotated).ret, 1)
    -- 已保存供应商地址未变时可留空密钥拉取模型列表。
    local fetched_saved = peer:request(fetch, {
        provider_id = "fixture",
        api_mode = "openai_responses",
        base_url = config.model_url,
        api_key = "",
    })
    support.equal(fetched_saved.ret, 1)
    support.equal(#(fetched_saved.models or {}), 2)

    rotated.providers[1].api_key = ""
    rejected(peer, rotated, "模型服务配置已被修改，请重新加载")
    rotated.revision = peer:request(get).model_provider.revision
    rotated.providers[1].base_url = config.model_url .. "/other"
    rejected(peer, rotated, "服务地址已变更，请重新输入 API Key")
    rotated.providers[1].base_url = config.model_url
    support.equal(peer:request(set, rotated).ret, 1)
    support.equal(last(user:send_message(first.id, "[e2e:success]")).content, "E2E 成功")
    support.equal(user:request("AgentPreferenceSetReq", { model_id = "fixture/e2e-second-model" }).ret, 1)
    local removed = user:send_message(nil, "[e2e:success]")
    support.equal(last(removed).content, "E2E 成功")
    rotated.revision = admin:request(get).model_provider.revision
    rotated.providers[1].models = { create.providers[1].models[1] }
    support.equal(admin:request(set, rotated).ret, 1)
    support.equal(user:request("AgentSnapshotReq").snapshot.default_model_id, "fixture/e2e-test-model")
    support.equal(last(user:send_message(nil, "[e2e:success]")).content, "E2E 成功")
end

function M.run(config)
    local clients = {}
    local function connect(headers)
        local client = gateway.AgentSocket:new(config.gateway_url)
        clients[#clients + 1] = client
        return client:connect(headers)
    end
    local function login(username)
        username = username or ("skynet-test-u-" .. crypt.hexencode(crypt.randomkey()):sub(1, 8))
        local client, snapshot, name = gateway.login(config.gateway_url, username, config.user_password, true)
        clients[#clients + 1] = client
        return client, snapshot, name
    end
    local function fixture_admin()
        local admin = gateway.open_account(config.gateway_url, config.admin_username, config.admin_password)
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
        if config.mode == "bootstrap_admin" then
            local status_code, status_body = gateway.auth_post(config.gateway_url, "status")
            support.equal(status_code, 200)
            assert(status_body and status_body.ok == true)
            local admin
            if status_body.status == "setup_required" then
                local key = os.getenv("AGENT_TEST_BOOTSTRAP_KEY")
                if (not key or key == "") and config.server_log then
                    local file <close> = assert(io.open(config.server_log))
                    key = file:read("a"):match("首次超管注册 key=(%x+)")
                end
                admin = gateway.open_account(config.gateway_url, config.admin_username, config.admin_password, true,
                    { bootstrap_key = assert(key) })
                clients[#clients + 1] = admin
                support.equal(admin:request("UserManagementSetRegistrationReq", { enabled = true }).ret, 1)
            else
                admin = fixture_admin()
            end
            local list = admin:request("AppCenterListReq")
            support.equal(list.ret, 1)
            local found
            for _, svc in ipairs(list.services or {}) do
                if svc.app_id == "agent" then found = svc end
            end
            assert(found and found.approved and found.last and found.last.reviewer == "platform",
                "Agent 尚未经 platform_apps 启动自动批准")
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
            assert(provider.providers[1].api_key_configured and provider.providers[1].models[1].id == "e2e-test-model")
            local user, snapshot = login("skynet-test-history")
            local removed, retained = false, false
            for _, summary in ipairs(snapshot.chat_sessions) do
                assert((summary.recovery_notice or "") == "")
                local chat = user:request("AgentSessionHistoryReq", { session_id = summary.session.id }).chat_session
                if chat.model_id == "fixture/e2e-second-model" then
                    support.equal(chat.recovery_notice, "原模型不可用，请重新选择")
                    support.equal(user:request("AgentSessionModelSetReq", {
                        session_id = chat.session.id, model_id = "fixture/e2e-test-model" }).ret, 1)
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
            for _, entry in ipairs(provider.providers or {}) do
                for _, option in ipairs(entry.models or {}) do
                    local composite = entry.id .. "/" .. option.id
                    if composite ~= provider.default_model_id then
                        alternate = composite; break
                    end
                end
                if alternate then break end
            end
            if alternate then permission_model(alternate) end
            local client = login()
            local prompt = "请按顺序在此会话目录实际调用两个工具。先用 apply_patch 新建 probe.txt，正文为 dispatch-ok。" ..
                "再用 exec_command 运行 cat probe.txt && echo got-done 并返回结果。"
            local session = client:send_message(nil, prompt, 16000)
            local result = last(session)
            support.equal(result.status, enum.message_status.completed)
            local exempt_tools = {
                apply_patch = true,
                read_file = true,
                find_files = true,
                grep_search = true,
            }
            local calls, exempt_count, judged_count = {}, 0, 0
            for _, call in ipairs(result.tool_calls) do
                assert(call.status == "completed", call.name .. " " .. call.status .. " " .. (call.error or ""))
                if exempt_tools[call.name] then
                    assert(call.permission_allowed == nil, call.name .. " 在工作区内应直接免检放行")
                    exempt_count = exempt_count + 1
                else
                    assert(call.permission_allowed == true, "受审工具缺少权限允许结果")
                    assert(type(call.permission_reason) == "string" and call.permission_reason ~= "",
                        "受审工具缺少权限判定理由")
                    judged_count = judged_count + 1
                end
                calls[call.name] = call
            end
            assert(exempt_count >= 1 and judged_count >= 1, "应同时覆盖免检与受审工具")
            if alternate then
                local history = client:request("AgentSessionHistoryReq", { session_id = session.id }).chat_session
                support.equal(history.model_id, provider.default_model_id)
                support.equal(history.permission_model_id, alternate)
                permission_model(original)
                print(string.format("独立权限模型运行 %s exempt=%d judged=%d", result.run_id, exempt_count,
                    judged_count))
            end
            local patch = assert(calls.apply_patch, "缺少补丁记录")
            assert(table.concat(patch.changed_files, "\n"):find("probe.txt", 1, true), "缺少实际修改的文件")
            local diff = assert(patch.patch_diffs and patch.patch_diffs[1], "缺少执行差异")
            support.equal(diff.operation, "add")
            assert(diff.unified_diff:find("@@ -0,0 +1,1 @@\n+dispatch-ok\n", 1, true), "缺少新增行号与内容")
            local command = assert(calls.exec_command, "缺少命令执行记录")
            assert(command.output:find("dispatch-ok", 1, true), "未读到补丁内容")
            assert(command.output:find("got-done", 1, true), "未收到命令输出")
            support.equal(command.exit_code, 0)

            -- 第二轮：验证只读专用工具（find_files / grep_search / read_file）在真实沙盒中免审并发工作。
            local ro_prompt =
                "不要使用 exec_command。先用 apply_patch 一次性创建 docs/a.txt（正文 alpha-needle）与 docs/b.txt（正文 beta-marker）；"
                .. "完成后，在同一轮里同时并发调用 find_files（path 为 docs）、grep_search（搜索 alpha-needle）和 read_file（分别读取 docs/a.txt 与 docs/b.txt），"
                .. "最后把读到的两个标记原样回复给我。"
            local ro_session = client:send_message(session.id, ro_prompt, 16000)
            local ro_result = last(ro_session)
            support.equal(ro_result.status, enum.message_status.completed)
            local ro_counts, ro_positions = {}, {}
            local max_shared_group = 0
            for _, call in ipairs(ro_result.tool_calls) do
                assert(call.status == "completed", call.name .. " " .. call.status .. " " .. (call.error or ""))
                assert(call.name ~= "exec_command", "只读探查不应回退到 exec_command")
                assert(call.permission_allowed == nil, call.name .. " 只读或无删补丁应直接免检放行")
                ro_counts[call.name] = (ro_counts[call.name] or 0) + 1
                if call.name == "read_file" or call.name == "find_files" or call.name == "grep_search" then
                    local pos = call.position or 0
                    ro_positions[pos] = (ro_positions[pos] or 0) + 1
                    if ro_positions[pos] > max_shared_group then max_shared_group = ro_positions[pos] end
                end
            end
            assert((ro_counts.find_files or 0) >= 1, "缺少 find_files 调用记录")
            assert((ro_counts.grep_search or 0) >= 1, "缺少 grep_search 调用记录")
            assert((ro_counts.read_file or 0) >= 2, "缺少多次 read_file 调用记录")
            assert(max_shared_group >= 2, "未观察到同轮并发只读工具调用")
            assert(ro_result.content:find("alpha-needle", 1, true), "回复缺少 alpha-needle")
            assert(ro_result.content:find("beta-marker", 1, true), "回复缺少 beta-marker")
            print(string.format("真实模型已通过网关完成补丁、命令与并发只读工具执行 (max_parallel_group=%d)",
                max_shared_group))
            return
        end
        if config.mode == "dns_failure" then
            local admin = fixture_admin()
            local current = admin:request("AgentModelProviderGetReq").model_provider
            local broken_providers = {}
            for index, entry in ipairs(current.providers or {}) do
                broken_providers[index] = {
                    id = entry.id,
                    name = entry.name,
                    api_mode = entry.api_mode,
                    base_url = "https://nonexistent.invalid",
                    api_key = "dns-failure-probe-key",
                    reasoning_efforts = entry.reasoning_efforts,
                    models = entry.models,
                }
            end
            support.equal(admin:request("AgentModelProviderSetReq", {
                providers = broken_providers,
                default_model_id = current.default_model_id,
                permission_model_id = current.permission_model_id,
                revision = current.revision,
            }).ret, 1)
            local client = login()
            local started = skynet.now()
            local ack = client:request("AgentChatReq", {
                cloud_project = client:cloud_project(),
                text = "DNS 失败退避重试与取消探针",
            })
            support.equal(ack.ret, 1)
            local session_id = ack.chat_session.session.id
            local run_id = ack.chat_session.session.run_id
            local notice_ev = client:wait_for(function(event)
                if event.name ~= "AgentSessionUpdatedNtf" then return false end
                local s = event.payload and event.payload.chat_session and event.payload.chat_session.session
                return s and s.id == session_id and type(s.status_notice) == "string" and s.status_notice ~= ""
            end, 1000)
            local elapsed = skynet.now() - started
            local notice = notice_ev.payload.chat_session.session.status_notice
            assert(notice:find("域名解析失败", 1, true), "DNS 失败状态提示缺少原因: " .. tostring(notice))
            assert(notice:find("重试", 1, true), "DNS 失败状态提示缺少重试说明: " .. tostring(notice))
            assert(elapsed < 1000, "无效域名未在 10 秒内识别并进入退避重试，实际 ticks=" .. tostring(elapsed))
            support.equal(client:request("AgentMessageCancelReq", {
                session_id = session_id,
                run_id = run_id,
            }).ret, 1)
            local cancelled = client:wait_run(run_id, 500)
            support.equal(last(cancelled).status, enum.message_status.cancelled, "DNS 退避重试应支持立即取消")
            support.equal(cancelled.status_notice or "", "", "取消后应清空状态提示")
            print(string.format("DNS 失败验证通过 run=%s elapsed_ticks=%d", tostring(run_id), elapsed))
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
            support.equal(admin:request("AppCenterSetReq", { app_id = "agent", enabled = false }, 6000).ret, 1)
            support.equal(admin:request("AppCenterSetReq", { app_id = "agent", enabled = true }, 6000).ret, 1)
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
        protocol_flow(connect, config.gateway_url, config.user_password)
        persistent_auth_flow(connect, config.gateway_url, config.user_password)
        chat_flow(login, config.app_log)
        phase1_flow(login, fixture_admin)
        task_events_flow(login)
        multi_user_flow(login)
        project_flow(login)
        storage_flow(login, fixture_admin)
        app_center_flow(login, fixture_admin, config)
        print("网关测试通过：用户路由、离线恢复、多端同步、并发、" ..
            "上下文、取消、重试与协议边界")
    end, debug.traceback)
    for _, client in ipairs(clients) do client:close() end
    assert(ok, failure)
end

return M
