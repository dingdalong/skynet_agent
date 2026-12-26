local Frame = require("network.frame")

local DeployTestApp = {}

DeployTestApp.supports_parallel = false

DeployTestApp.spec = {
    type = "function",
    name = "deploy_test_app",
    description =
        "将已推送至平台 Gitea 受保护 main 分支的指定提交（commit_sha）交由平台独立构建器全权封闭编译并部署到隔离测试槽（绝不影响正式槽）。"
        .. "若 app_id 尚未立项，会幂等提交新建应用立项申请并提示等待管理员批准；"
        .. "已立项时默认要求当前工作区干净且位于 main 分支（自动读取当前 HEAD 作为 commit_sha，也可显式传入已推送的 40 位 commit_sha），"
        .. "构建超时上限为 480 秒；超时请刷新应用中心测试槽状态核对 build_id/commit_sha。"
        .. "默认不传 reset（保留测试库与测试卷数据），仅在需要彻底清库重测时才显式传 reset=true；支持 as_admin=true/false 切换管理员或普通用户验收视角。",
    parameters = {
        type = "object",
        properties = {
            app_id = { type = "string" },
            commit_sha = { type = "string" },
            name = { type = "string" },
            description = { type = "string" },
            app_dir = { type = "string" },
            reset = { type = "boolean" },
            as_admin = { type = "boolean" },
            reason = { type = "string" },
        },
        required = { "app_id" },
        additionalProperties = false,
    },
}

local function validate_relative_dir(dir)
    if dir == nil or dir == "" or dir == "." then
        return "."
    end
    assert(type(dir) == "string" and #dir <= 256 and dir:sub(1, 1) ~= "/" and not dir:find("\\", 1, true)
        and not dir:find("%z"), "app_dir 必须是工作区内相对路径")
    local parts = {}
    for seg in dir:gmatch("[^/]+") do
        assert(seg ~= ".." and seg ~= "", "app_dir 不能越出工作区根目录")
        if seg ~= "." then
            parts[#parts + 1] = seg
        end
    end
    if #parts == 0 then
        return "."
    end
    return table.concat(parts, "/")
end

local function trim(text)
    return type(text) == "string" and (text:gsub("^%s+", ""):gsub("%s+$", "")) or ""
end

function DeployTestApp.prepare(action)
    local args = action.args
    assert(Frame.valid_app(args.app_id) and not Frame.is_reserved_app(args.app_id), "应用 ID 无效")
    if args.commit_sha ~= nil and args.commit_sha ~= "" then
        assert(type(args.commit_sha) == "string" and #args.commit_sha == 40
            and args.commit_sha:match("^[0-9a-f]+$"),
            "commit_sha 必须是 40 位小写十六进制提交哈希")
    end
    if args.name ~= nil then
        local len = utf8.len(args.name)
        assert(len and len >= 1 and len <= 128 and not args.name:find("%c"), "应用名称无效")
    end
    if args.description ~= nil then
        local len = utf8.len(args.description)
        assert(len and len <= 256 and not args.description:find("%c"), "应用简介无效")
    end
    action.app_dir = validate_relative_dir(args.app_dir)
    action.cwd = action.workspace
    -- 涉及新建应用立项、测试槽部署或清库重置（reset=true），统一经独立权限模型审查。
    action.needs_permission = true
end

function DeployTestApp.execute(action, runtime, run, record)
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    local args = action.args
    local actor = runtime:actor()
    assert(actor and actor.user_id and actor.username, "缺少当前用户身份，无法部署测试槽")

    local commit_sha = (type(args.commit_sha) == "string" and args.commit_sha ~= "") and args.commit_sha or nil
    if not commit_sha and runtime.binding and runtime.binding.directory then
        local cwd = runtime:project_result({ kind = "cwd", cwd = action.app_dir }, run).cwd
        local timeout_ms = math.min(runtime.config and runtime.config.timeout_ms or 30000, 30000)
        local inside = runtime:run_argv({ "git", "rev-parse", "--is-inside-work-tree" }, cwd, timeout_ms, run)
        if inside.exit_code == 0 and trim(inside.output) == "true" then
            local status_res = runtime:run_argv({ "git", "status", "--porcelain" }, cwd, timeout_ms, run)
            if status_res.exit_code ~= 0 or trim(status_res.output) ~= "" then
                local msg = "工作区存在未提交改动，请先运行 skynet-app check、git commit 并通过 app_repo(push) 推送到 main 后再部署测试槽"
                record.status = "failed"
                record.error = msg
                return { ok = false, error = msg }
            end
            local branch_res = runtime:run_argv({ "git", "rev-parse", "--abbrev-ref", "HEAD" }, cwd, timeout_ms, run)
            if branch_res.exit_code ~= 0 or trim(branch_res.output) ~= "main" then
                local msg = "部署测试槽必须基于受保护主分支 main（当前分支=" .. trim(branch_res.output or "未知") .. "）"
                record.status = "failed"
                record.error = msg
                return { ok = false, error = msg }
            end
            local head_res = runtime:run_argv({ "git", "rev-parse", "--verify", "HEAD" }, cwd, timeout_ms, run)
            local sha = trim(head_res.output)
            if head_res.exit_code == 0 and #sha == 40 and sha:match("^[0-9a-f]+$") then
                commit_sha = sha
            end
        end
    end

    local release = runtime:release_client()
    local built = release.build_test_app(actor, {
        app_id = args.app_id,
        commit_sha = commit_sha,
        name = args.name,
        description = args.description,
        reset = args.reset == true,
        as_admin = args.as_admin ~= false,
    })
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    if type(built) ~= "table" or built.ok ~= true then
        local msg
        if type(built) == "table" and built.timeout then
            msg = "等待平台构建与启动测试槽超过 480 秒上限；后台可能仍在收尾，请前往应用中心刷新测试槽状态核对 build_id 与 commit_sha 后再决定是否重试。"
        else
            msg = type(built) == "table" and built.error or "应用封闭构建或部署测试槽失败"
        end
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    if built.status == "pending_create" then
        local message = "应用尚未完成立项审批，已提交新建应用立项申请（同一申请不会重复创建），请等待应用中心管理员批准后再调用 app_repo 与 deploy_test_app。"
        record.status = "completed"
        record.output = message .. "\nrequest_id=" .. tostring(built.request_id)
        return {
            ok = true,
            status = "pending_create",
            app_id = args.app_id,
            name = built.name,
            request_id = built.request_id,
            message = message,
        }
    end

    if built.status == "pending_test_quota" then
        local req_q = type(built.requested) == "table" and built.requested or {}
        local message = string.format(
            "测试槽申请的资源超出已批准额度（申请内存 %sMi，出网=%s，持久化卷=%s），已自动提交测试资源额度审批申请，请等待应用中心管理员批准后再调用 deploy_test_app 部署测试槽。",
            tostring(req_q.max_memory_mib or 512),
            tostring(req_q.allow_egress == true),
            tostring(req_q.allow_volume == true)
        )
        record.status = "completed"
        record.error = nil
        record.output = message .. "\nrequest_id=" .. tostring(built.request_id)
        return {
            ok = true,
            status = "pending_test_quota",
            app_id = args.app_id,
            request_id = built.request_id,
            requested = built.requested,
            approved = built.approved,
            message = message,
        }
    end

    if built.status == "needs_test_settings" then
        local keys = type(built.missing_keys) == "table" and table.concat(built.missing_keys, "、") or ""
        local message = string.format(
            "测试槽镜像已登记，但存在尚未配置的必填测试运行参数（%s）。请前往「应用中心 → 服务管理 → %s 详情 → 隔离测试槽」填写并保存测试参数（与正式版完全隔离），保存后测试槽将自动启动。",
            keys,
            tostring(built.name or args.app_id)
        )
        record.status = "completed"
        record.error = nil
        record.output = message
        return {
            ok = true,
            status = "needs_test_settings",
            app_id = args.app_id,
            build_id = built.build_id,
            commit_sha = built.commit_sha,
            image = built.image,
            image_id = built.image_id,
            version = built.version,
            name = built.name,
            missing_keys = built.missing_keys,
            message = message,
        }
    end

    if built.status == "start_failed" then
        local msg = built.error or "测试槽镜像已登记但启动未就绪，请调用 get_test_logs 查看测试槽日志定位问题"
        record.status = "failed"
        record.error = msg
        return {
            ok = false,
            status = "start_failed",
            app_id = args.app_id,
            build_id = built.build_id,
            commit_sha = built.commit_sha,
            image = built.image,
            image_id = built.image_id,
            error = msg,
        }
    end

    local message = string.format(
        "测试槽已部署就绪：%s（commit=%s，image_id=%s），请使用 browser 工具 navigate 打开 test_url 验收。",
        tostring(built.name or args.app_id),
        tostring(built.commit_sha or ""),
        tostring(built.image_id or "")
    )
    record.status = "completed"
    record.error = nil
    record.output = message .. "\ntest_url=" .. tostring(built.test_url or "")
    return {
        ok = true,
        status = "running",
        app_id = args.app_id,
        build_id = built.build_id,
        commit_sha = built.commit_sha,
        image = built.image,
        image_id = built.image_id,
        version = built.version,
        name = built.name,
        test_url = built.test_url,
        as_admin = built.as_admin == true,
        message = message,
    }
end

return DeployTestApp
