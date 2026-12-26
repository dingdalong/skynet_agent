local skynet = require("skynet")
local class = require("class")
local bson = require("bson")
local Base = require("database.base")

local WRITE_CONCERN = { w = "majority", j = true, wtimeout = 10000 }
local MAX_BSON_DATE_SECONDS = 0xFFFFFFFF

---@class gateway.Database: database.Base
---@field new fun(self: gateway.Database): gateway.Database
local Database = setmetatable(class(), { __index = Base })

Database.initial_collection = "user_accounts"

Database.commands = setmetatable({
    insert_user_account = true,
    touch_user_session = true,
    insert_user_session = true,
    delete_user_session = true,
}, { __index = Base.commands })

function Database:init()
    Base.init(self)
    self:ensure_indexes("user_accounts", {
        { key = { user_id = 1 }, name = "user_id", unique = true },
        {
            key = { bootstrap = 1 },
            name = "first_super_admin",
            unique = true,
            partialFilterExpression = { bootstrap = true },
        },
    })
    self:ensure_collection(self.db, "user_sessions")
    self:ensure_indexes("user_sessions", {
        { key = { user_id = 1 },         name = "user_id" },
        { key = { expires_at_date = 1 }, name = "expires_at_date", expireAfterSeconds = 0 },
    })
end

local function assert_gateway(context)
    assert(context.source == skynet.localname(".gateway"), "账号与会话写入来源无效")
end

---首次超管与账号在同一次写入中确认，唯一索引冲突作为正常业务结果。
function Database:insert_user_account(context, document)
    assert_gateway(context)
    local reply = self.db:runCommand("insert", "user_accounts", "documents", { bson.encode(document) },
        "writeConcern", WRITE_CONCERN)
    local failure = reply.writeErrors and reply.writeErrors[1]
    if reply.ok == 1 and not reply.writeConcernError and failure and failure.code == 11000 then return false end
    assert(reply.ok == 1 and not reply.writeConcernError and not failure and reply.n == 1, "账号写入未确认")
    return true
end

---TTL 索引绑定绝对过期上限，确保连续在线超过滑动窗口的持久化会话不会被 MongoDB 提前回收。
local function with_session_ttl(document)
    local raw_ttl = document.absolute_expires_at
    if raw_ttl == nil then
        raw_ttl = document.expires_at
    end
    local ttl_at = type(raw_ttl) == "number" and math.tointeger(raw_ttl) or nil
    assert(ttl_at and ttl_at >= 0 and ttl_at <= MAX_BSON_DATE_SECONDS, "登录会话过期时间超出 32 位秒级范围")
    local copy = table.copy(document)
    copy.expires_at_date = bson.date(ttl_at)
    return copy
end

function Database:insert_user_session(context, document)
    assert_gateway(context)
    return self:write("insert", "user_sessions", "documents", with_session_ttl(document))
end

function Database:touch_user_session(context, id, last_used_at, expires_at)
    assert_gateway(context)
    assert(type(id) == "string" and id ~= "", "无效登录会话标识")
    local now = type(last_used_at) == "number" and math.tointeger(last_used_at) or nil
    assert(now and now >= 0, "无效会话活跃时间")
    local expires = type(expires_at) == "number" and math.tointeger(expires_at) or nil
    assert(expires and expires >= 0, "无效会话过期时间")
    local reply = self.db:runCommand("update", "user_sessions", "updates", {
        bson.encode({
            q = { _id = id, absolute_expires_at = { ["$gt"] = now } },
            u = { ["$max"] = { last_used_at = now, expires_at = expires } },
            multi = false,
        }),
    }, "writeConcern", WRITE_CONCERN)
    local failure = reply.writeErrors and reply.writeErrors[1] or reply.writeConcernError
    assert(reply.ok == 1 and not failure, "续期会话失败 code=" .. tostring((failure or reply).code))
    return reply.n or 0
end

function Database:delete_user_session(context, filter)
    assert_gateway(context)
    assert(type(filter) == "table" and next(filter) ~= nil, "登录会话删除条件无效")
    return self:write("delete", "user_sessions", "deletes", { q = filter, limit = 0 })
end

return Database
