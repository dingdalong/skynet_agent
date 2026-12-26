local filesystem = require("agent_filesystem")
local Frame = require("network.frame")
local Workspace = require("agent.workspace")

local DeployTestApp = {}

DeployTestApp.supports_parallel = false

DeployTestApp.spec = {
    type = "function",
    name = "deploy_test_app",
    description =
        "将当前工作区中的独立 Skynet 应用打包并部署到隔离测试槽（绝不影响正式槽）。"
        .. "若 app_id 尚未立项，会幂等提交新建应用立项申请并提示等待管理员批准；"
        .. "已立项且当前用户为该应用管理员时，自动执行 skynet-app pack、向 App Center 申领一次性 build_ticket、"
        .. "流式上传给独立 App Builder 叠层推镜并启动隔离测试槽，返回测试槽不可变摘要与一次性测试子域链接。"
        .. "默认不传 reset（保留测试库与测试卷数据），仅在需要彻底清库重测时才显式传 reset=true；支持 as_admin=true/false 切换管理员或普通用户验收视角。",
    parameters = {
        type = "object",
        properties = {
            app_id = { type = "string" },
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

function DeployTestApp.prepare(action)
    local args = action.args
    assert(Frame.valid_app(args.app_id) and not Frame.is_reserved_app(args.app_id), "应用 ID 无效")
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

    local release = runtime:release_client()
    local ticket_res = release.issue_build_ticket(actor, {
        app_id = args.app_id,
        name = args.name,
        description = args.description,
        reset = args.reset == true,
        as_admin = args.as_admin ~= false,
    })
    if type(ticket_res) ~= "table" or ticket_res.ok ~= true then
        local msg = type(ticket_res) == "table" and ticket_res.error or "签发构建票据失败"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    if ticket_res.status == "pending_create" then
        local message = "应用尚未完成立项审批，已提交新建应用立项申请（同一申请不会重复创建），请等待应用中心管理员批准后再调用 deploy_test_app 部署测试槽。"
        record.status = "completed"
        record.output = message .. "\nrequest_id=" .. tostring(ticket_res.request_id)
        return {
            ok = true,
            status = "pending_create",
            app_id = args.app_id,
            name = ticket_res.name,
            request_id = ticket_res.request_id,
            message = message,
        }
    end

    assert(ticket_res.status == "ticket_issued" and type(ticket_res.build_ticket) == "string",
        "应用中心未返回有效构建票据")
    local builder_addr = runtime.config and runtime.config.app_builder_addr
    assert(type(builder_addr) == "string" and builder_addr ~= "", "当前环境未配置 APP_BUILDER_ADDR，无法上传构建")
    assert(runtime.binding and runtime.binding.directory, "云端执行缺少项目绑定")

    local cwd = runtime:project_result({ kind = "cwd", cwd = action.app_dir }, run).cwd
    local archive_name = ".skynet-tasks/.skynet-pack-" .. tostring(ticket_res.build_id) .. ".tar.gz"
    local project_root = Workspace.resolve(runtime.config.workspace_root) .. "/" .. runtime.binding.directory
    local app_rel_dir = action.app_dir == "." and "" or action.app_dir
    local archive_rel_path = app_rel_dir == "" and archive_name or (app_rel_dir .. "/" .. archive_name)
    local ok_mkdir, mkdir_err = filesystem.mkdir_in_root(project_root, app_rel_dir, ".skynet-tasks", { exist_ok = true })
    assert(ok_mkdir, "无法准备应用打包目录: " .. tostring(mkdir_err or ""))
    local archive_path = project_root .. "/" .. archive_rel_path
    local cleanup_archive <close> = setmetatable({}, {
        __close = function()
            pcall(filesystem.remove_in_root, project_root, archive_rel_path)
        end,
    })
    local _ = cleanup_archive

    local pack_res = runtime:run_argv(
        { "skynet-app", "pack", "--out", archive_name, "." },
        cwd,
        runtime.config.timeout_ms or 300000,
        run
    )
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end

    if pack_res.exit_code ~= 0 then
        local detail = pack_res.output ~= "" and pack_res.output or (pack_res.error or "打包失败")
        record.status = "failed"
        record.output = detail
        record.error = "skynet-app pack 失败"
        return {
            ok = false,
            status = "pack_failed",
            exit_code = pack_res.exit_code,
            error = "skynet-app pack 失败，请先修复校验错误后再部署测试槽",
            output = detail,
        }
    end

    local reader <close>, open_err = filesystem.open_read(project_root, archive_rel_path)
    assert(reader, "未找到打包生成的归档文件: " .. tostring(open_err or ""))
    local built = release.upload_to_builder(
        builder_addr,
        ticket_res.build_ticket,
        args.app_id,
        archive_path,
        nil,
        reader
    )
    if type(built) ~= "table" or built.ok ~= true then
        local msg = type(built) == "table" and built.error or "应用构建或部署测试槽失败"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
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
        record.output = message .. "\nimage_id=" .. tostring(built.image_id or "")
        return {
            ok = true,
            status = "needs_test_settings",
            app_id = args.app_id,
            build_id = built.build_id,
            name = built.name,
            version = built.version,
            image = built.image,
            image_id = built.image_id,
            missing_keys = built.missing_keys,
            message = message,
        }
    end

    if built.status == "start_failed" then
        local msg = built.error or "测试槽启动未就绪"
        record.status = "failed"
        record.error = msg
        record.output = "测试镜像已推送: " .. tostring(built.image_id) .. "\n" .. msg
        return {
            ok = false,
            status = "start_failed",
            app_id = args.app_id,
            build_id = built.build_id,
            image = built.image,
            image_id = built.image_id,
            version = built.version,
            error = msg,
            hint = "请调用 get_test_logs 查看测试槽 Pod 日志排查启动报错。",
        }
    end

    record.status = "completed"
    record.error = nil
    record.output = string.format(
        "测试槽已就绪：%s %s\n镜像摘要：%s\n测试链接：%s",
        tostring(built.name or args.app_id),
        tostring(built.version or ""),
        tostring(built.image_id or ""),
        tostring(built.test_url or "")
    )
    return {
        ok = true,
        status = "running",
        app_id = args.app_id,
        build_id = built.build_id,
        name = built.name,
        version = built.version,
        image = built.image,
        image_id = built.image_id,
        test_url = built.test_url,
        as_admin = built.as_admin == true,
    }
end

return DeployTestApp
