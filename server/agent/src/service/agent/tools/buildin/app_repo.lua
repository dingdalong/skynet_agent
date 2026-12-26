local filesystem = require("agent_filesystem")
local AppGitSync = require("agent.app_git_sync")
local Frame = require("network.frame")
local Workspace = require("agent.workspace")

local AppRepo = {}

AppRepo.supports_parallel = false

AppRepo.spec = {
    type = "function",
    name = "app_repo",
    description =
        "在当前云端项目工作区与平台托管的 Gitea 私有子应用仓库之间安全同步受保护主分支 main（支持 clone / pull / push）。"
        .. "沙盒不持有任何 Gitea 凭据，所有传输由 Agent 主容器通过 git bundle 在隔离裸仓中完成并自动校验。"
        .. "若远端尚为空仓库，clone 会在工作区直接执行 git init -b main；本地提交后调用 push 将 main 推送至平台仓库并获取 commit_sha，随后再调用 deploy_test_app 触发平台封闭构建。",
    parameters = {
        type = "object",
        properties = {
            action = { type = "string", enum = { "clone", "pull", "push" } },
            app_id = { type = "string" },
            app_dir = { type = "string" },
            name = { type = "string" },
            description = { type = "string" },
            reason = { type = "string" },
        },
        required = { "action", "app_id" },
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

function AppRepo.prepare(action)
    local args = action.args
    assert(args.action == "clone" or args.action == "pull" or args.action == "push",
        "app_repo.action 必须是 clone、pull 或 push")
    assert(Frame.valid_app(args.app_id) and not Frame.is_reserved_app(args.app_id), "应用 ID 无效")
    action.app_dir = validate_relative_dir(args.app_dir)
    action.cwd = action.workspace
    -- 涉及同步远端受控仓库（拉取/推送），统一经独立权限模型审查。
    action.needs_permission = true
end

local function trim(text)
    return type(text) == "string" and (text:gsub("^%s+", ""):gsub("%s+$", "")) or ""
end

function AppRepo.execute(action, runtime, run, record)
    if run and run.cancelled then
        record.status = "cancelled"
        return { ok = false, error = "任务已停止" }
    end
    local args = action.args
    local actor = runtime:actor()
    assert(actor and actor.user_id and actor.username, "缺少当前用户身份，无法同步应用仓库")
    assert(runtime.binding and runtime.binding.directory, "云端执行缺少项目绑定")

    local release = runtime:release_client()
    local repo_res = release.get_app_repo(actor, {
        app_id = args.app_id,
        name = args.name,
        description = args.description,
        create_if_missing = args.action == "clone",
    })
    if type(repo_res) ~= "table" or repo_res.ok ~= true then
        local msg = type(repo_res) == "table" and repo_res.error or "获取应用仓库凭据失败"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end
    if repo_res.status == "pending_create" then
        local message = "应用尚未完成立项审批，已提交新建应用立项申请，请等待应用中心管理员批准后再调用 app_repo 同步仓库。"
        record.status = "completed"
        record.output = message .. "\nrequest_id=" .. tostring(repo_res.request_id)
        return {
            ok = true,
            status = "pending_create",
            app_id = args.app_id,
            request_id = repo_res.request_id,
            message = message,
        }
    end

    local workspace_root = Workspace.resolve(runtime.config.workspace_root)
    local project_root = workspace_root .. "/" .. runtime.binding.directory
    local app_rel_dir = action.app_dir == "." and "" or action.app_dir
    local tasks_rel_dir = app_rel_dir == "" and ".skynet-tasks" or (app_rel_dir .. "/.skynet-tasks")
    local cwd = runtime:project_result({ kind = "cwd", cwd = action.app_dir }, run).cwd
    local timeout_ms = runtime.config.timeout_ms or 300000
    local sync_mod = runtime.git_sync or AppGitSync
    local token = string.format("%d-%06d", os.time(), math.random(0, 999999))
    local bundle_filename = ".repo-sync-" .. token .. ".bundle"
    local bundle_sandbox_rel = ".skynet-tasks/" .. bundle_filename
    local bundle_project_rel = tasks_rel_dir .. "/" .. bundle_filename

    if args.action == "pull" then
        -- 必须在向工作区写入 .skynet-tasks 临时 bundle 之前校验工作区干净，否则未忽略 .skynet-tasks/ 的仓库必判脏。
        local status_res = runtime:run_argv({ "git", "status", "--porcelain" }, cwd, timeout_ms, run)
        if status_res.exit_code ~= 0 or trim(status_res.output) ~= "" then
            local msg = "拉取前工作区存在未提交改动或非 Git 目录，请先提交或清理工作区后再执行 pull"
            record.status = "failed"
            record.error = msg
            return { ok = false, error = msg }
        end
    end

    local ok_mkdir, mkdir_err = filesystem.mkdir_in_root(project_root, app_rel_dir, ".skynet-tasks", { exist_ok = true })
    assert(ok_mkdir, "无法准备仓库同步临时目录: " .. tostring(mkdir_err or ""))
    local bundle_cleanup <close> = setmetatable({}, {
        __close = function()
            pcall(filesystem.remove_in_root, project_root, bundle_project_rel)
        end,
    })
    local _ = bundle_cleanup

    if args.action == "clone" or args.action == "pull" then
        local fetched = sync_mod.fetch_bundle_to_workspace(
            workspace_root, project_root, tasks_rel_dir, bundle_filename, repo_res,
            { skynet = runtime.skynet_override }
        )
        if fetched.empty then
            if args.action == "clone" then
                local init_res = runtime:run_argv({ "git", "init", "-b", "main" }, cwd, timeout_ms, run)
                if init_res.exit_code ~= 0 then
                    local msg = "空仓本地 git init -b main 失败: " .. trim(init_res.output or init_res.error or "")
                    record.status = "failed"
                    record.error = msg
                    return { ok = false, error = msg }
                end
                local message = "远端 Gitea 仓库为空，已在工作区初始化本地 main 分支；开发完成并本地 git commit 后调用 app_repo(push) 推送。"
                record.status = "completed"
                record.output = message
                return {
                    ok = true,
                    action = "clone",
                    app_id = args.app_id,
                    branch = "main",
                    empty = true,
                    commit_sha = "",
                    message = message,
                }
            end
            local message = "远端 main 分支尚无提交，无需拉取。"
            record.status = "completed"
            record.output = message
            return {
                ok = true,
                action = "pull",
                app_id = args.app_id,
                branch = "main",
                empty = true,
                commit_sha = "",
                message = message,
            }
        end

        if args.action == "clone" then
            local script = table.concat({
                "set -eu",
                "git init -b main >/dev/null",
                "git -c protocol.file.allow=never bundle unbundle " .. bundle_sandbox_rel .. " >/dev/null",
                "git update-ref refs/heads/main " .. fetched.commit_sha,
                "git symbolic-ref HEAD refs/heads/main",
                "git reset --hard refs/heads/main >/dev/null",
            }, " && ")
            local sb_res = runtime:run_argv({ "sh", "-c", script }, cwd, timeout_ms, run)
            if sb_res.exit_code ~= 0 then
                local msg = "沙盒导入远端仓库失败: " .. trim(sb_res.output or sb_res.error or "")
                record.status = "failed"
                record.error = msg
                return { ok = false, error = msg }
            end
        else
            local script = table.concat({
                "set -eu",
                "git -c protocol.file.allow=never bundle unbundle " .. bundle_sandbox_rel .. " >/dev/null",
                "git update-ref refs/remotes/origin/main " .. fetched.commit_sha,
                "git merge --ff-only " .. fetched.commit_sha,
            }, " && ")
            local sb_res = runtime:run_argv({ "sh", "-c", script }, cwd, timeout_ms, run)
            if sb_res.exit_code ~= 0 then
                local msg = "沙盒快进合并远端 main 失败: " .. trim(sb_res.output or sb_res.error or "")
                record.status = "failed"
                record.error = msg
                return { ok = false, error = msg }
            end
        end

        local message = string.format("已安全同步 %s 的 main 分支（commit=%s）。", args.app_id, fetched.commit_sha)
        record.status = "completed"
        record.output = message
        return {
            ok = true,
            action = args.action,
            app_id = args.app_id,
            branch = "main",
            empty = false,
            commit_sha = fetched.commit_sha,
            message = message,
        }
    end

    -- push: 校验工作区位于 main 分支且有有效提交 -> 沙盒生成全量 HEAD bundle -> 主容器防软链裸仓验包并推送 main
    local branch_res = runtime:run_argv({ "git", "rev-parse", "--abbrev-ref", "HEAD" }, cwd, timeout_ms, run)
    if branch_res.exit_code ~= 0 or trim(branch_res.output) ~= "main" then
        local msg = "仅允许从 main 分支执行推送（当前分支=" .. trim(branch_res.output or "未知") .. "）"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end
    local head_res = runtime:run_argv({ "git", "rev-parse", "--verify", "refs/heads/main" }, cwd, timeout_ms, run)
    local local_sha = trim(head_res.output)
    if head_res.exit_code ~= 0 or #local_sha ~= 40 or not local_sha:match("^[0-9a-f]+$") then
        local msg = "当前 main 分支尚无提交，请先执行 git add 与 git commit 后再推送"
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    local create_res = runtime:run_argv(
        { "git", "bundle", "create", bundle_sandbox_rel, "refs/heads/main" },
        cwd, timeout_ms, run
    )
    if create_res.exit_code ~= 0 then
        local msg = "沙盒打包 git bundle 失败: " .. trim(create_res.output or create_res.error or "")
        record.status = "failed"
        record.error = msg
        return { ok = false, error = msg }
    end

    local pushed = sync_mod.push_bundle_from_workspace(
        project_root, bundle_project_rel, repo_res,
        { skynet = runtime.skynet_override }
    )
    assert(pushed.commit_sha == local_sha, "推送提交哈希与本地 main HEAD 不一致")
    local message = string.format("已将 %s 的 main 分支推送至平台 Gitea 仓库（commit=%s）。", args.app_id, pushed.commit_sha)
    record.status = "completed"
    record.output = message
    return {
        ok = true,
        action = "push",
        app_id = args.app_id,
        branch = "main",
        commit_sha = pushed.commit_sha,
        bundle_bytes = pushed.bundle_bytes,
        message = message,
    }
end

return AppRepo
