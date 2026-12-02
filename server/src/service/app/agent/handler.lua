local error_code = require("error_code")
local log = require("log")
local Client = require("agent.tools.runtime.client")
local Provider = require("agent.model_provider")
local REQUEST = {}

function REQUEST:AgentSnapshotReq()
    -- A timed-out first write may have created no session. Confirm it before listing it again.
    for _, session in pairs(self.chat.sessions) do
        if session.storage_failed and not session.run then require("agent.persistence").reload(self, session) end
    end
    return { ret = error_code.succ, snapshot = self:snapshot() }
end

function REQUEST:AgentSessionHistoryReq(args)
    local session = self.chat.sessions[args.session_id]
    if not session then return { ret = error_code.fail, error = { message = "会话不存在" } } end
    return session:history(args.before or 0)
end

function REQUEST:AgentChatReq(args, connection)
    return self.chat:chat(args, connection)
end

function REQUEST:AgentMessageCancelReq(args)
    return self.chat:cancel_message(args)
end

function REQUEST:AgentSessionModelSetReq(args)
    return self.chat:set_session_model(args)
end

function REQUEST:AgentPreferenceSetReq(args)
    local store = require("agent.persistence")
    if not Provider.contains(self.model_provider, args.model_id) then
        return { ret = error_code.invalid_param, error = { message = "模型不可用" } }
    end
    store.settings(self, "model", { model_id = args.model_id })
    self.default_model = args.model_id
    return { ret = error_code.succ, model_id = args.model_id }
end

function REQUEST:AgentModelProviderGetReq(_, _, administrator)
    return { ret = error_code.succ, model_provider = administrator and Provider.admin_view(self.model_provider) or nil }
end

-- 日志只记录账号、版本和清单规模，不记录地址与密钥。
function REQUEST:AgentModelProviderSetReq(args, _, administrator)
    local user = self.identity.user_id
    if not administrator then return { ret = error_code.fail, error = { message = "需要 Agent 管理员权限" } } end
    local base = args.revision or ""
    local conflict = { ret = error_code.fail, error = { message = "模型服务配置已被修改，请重新加载" } }
    if base ~= (self.model_provider and self.model_provider.revision or "") then
        log.info("agent.model_provider", "set", "版本冲突 user=%s base=%s", user, base)
        return conflict
    end
    local doc, err = Provider.validate(args, self.model_provider)
    if not doc then
        log.info("agent.model_provider", "set", "配置无效 user=%s reason=%s", user, err)
        return { ret = error_code.invalid_param, error = { message = err } }
    end
    if not require("agent.persistence").save_model_provider(base, doc) then
        log.info("agent.model_provider", "set", "写入时版本冲突 user=%s base=%s", user, base)
        return conflict
    end
    self.model_provider = doc
    log.info("agent.model_provider", "set", "已更新 user=%s revision=%s models=%d", user, doc.revision, #doc.models)
    return { ret = error_code.succ }
end

local function attempt(method, owner, args, connection)
    local ok, result = pcall(method, owner, args, connection)
    if ok then return result end
    log.failure("execution", "request", result)
    return { ret = error_code.invalid_param, error = { message = tostring(result):match("[^\n]+$"), retryable = false } }
end
function REQUEST:AgentDesktopRegisterReq(args, connection)
    return attempt(self.register_desktop, self, args, connection)
end

function REQUEST:AgentExecutionResultReq(args, connection)
    return attempt(Client.receive_result, self.pending_client_requests, args, connection)
end

function REQUEST:AgentCloudProjectCreateReq(args)
    local workspace = require("agent.workspace")
    if not workspace.valid_name(args.name) then
        return { ret = error_code.invalid_param, error = { message = "请输入有效的单个项目名称" } }
    end
    local ok, created = pcall(require("agent.projects").create_cloud, self, args.name)
    if not ok then
        log.failure("agent.workspace", "create", created)
        return { ret = error_code.call_fail, error = { message = "无法确认云端存储用量或创建项目目录，请重试" } }
    end
    if not created then
        return { ret = error_code.fail, error = { message = "已达到个人云端存储上限，无法新建云端项目" } }
    end
    self:publish("AgentCloudProjectCreatedNtf", { name = args.name })
    return { ret = error_code.succ, name = args.name }
end

function REQUEST:AgentProjectUpdateReq(args)
    return attempt(require("agent.projects").update, self, args)
end

function REQUEST:AgentStorageUsageReq()
    local ok, usage = pcall(require("agent.projects").storage_usage, self)
    if ok then return usage end
    log.failure("agent.storage", "usage", usage)
    return { ret = error_code.call_fail, error = { message = "云端项目用量统计未完成，请重试", retryable = true } }
end

function REQUEST:AgentStoragePolicyGetReq(_, _, administrator)
    if not administrator then return { ret = error_code.succ } end
    return { ret = error_code.succ, storage_limit = require("agent.storage").policy() }
end

function REQUEST:AgentStoragePolicySetReq(args, _, administrator)
    if not administrator then
        return { ret = error_code.fail, error = { message = "需要 Agent 管理员权限" } }
    end
    if not require("agent.storage").set_policy(args) then
        return { ret = error_code.invalid_param, error = { message = "请输入有效的个人云端存储上限" } }
    end
    return { ret = error_code.succ }
end

function REQUEST:AgentProjectDeleteReq(args)
    return attempt(require("agent.projects").delete, self, args)
end

function REQUEST:AgentSessionDeleteReq(args)
    return attempt(require("agent.projects").delete_session, self, args)
end

return { REQUEST = REQUEST }
