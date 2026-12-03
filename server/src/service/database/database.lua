local skynet = require("skynet")
local class = require("class")
local mongo = require("skynet.db.mongo")
local crypt = require("skynet.crypt")
local bson = require("bson")
local config = require("etc.cfg")
local log = require("log")

---@class database.Service
---@field client table? 节点独占的 MongoDB 客户端
---@field db table? 当前业务库
local Database = class()

Database.commands = {
    delete_session = "delete_session",
    aggregate = "aggregate",
    find = "find",
    find_one = "find_one",
    insert = "insert",
    find_page = "find_page",
    replace_one = "replace_one",
    store_fields = "store_fields",
    append_once = "append_once",
    insert_user_account = "insert_user_account",
    touch_user_session = "touch_user_session",
    insert_user_session = "insert_user_session",
    replace_user_session = "replace_user_session",
    delete_user_session = "delete_user_session",
    provision = "provision",
    revoke = "revoke"
}

function Database:ctor()
    self.client = nil
    self.db = nil
end

-- 已有集合可能配置了校验器；同名视图不能作为可写集合使用。
local function ensure_collection(db, name)
    local reply = db:runCommand("create", name, "writeConcern", { w = 1, j = true })
    if reply.code == 48 then
        local info = db:runCommand("listCollections", 1, "filter", { name = name, type = "collection" })
        assert(info.ok == 1 and info.cursor.firstBatch[1], "已有命名空间不是可写集合 " .. name)
        return
    end
    assert(reply.ok == 1 and not reply.writeConcernError, "无法创建数据库集合 " .. name)
end

function Database:init()
    local database = config.database
    assert(database.password and database.password ~= "", "数据库密码未配置")
    self.client = mongo.client(database)
    self.db = self.client:getDB(database.name)
    ensure_collection(self.db, database.platform_collection or "_app_center")
    if database.platform_collection == "user_accounts" then
        local reply = self.db:runCommand("createIndexes", "user_accounts", "indexes", {
            { key = { user_id = 1 }, name = "user_id", unique = true },
            {
                key = { bootstrap = 1 },
                name = "first_super_admin",
                unique = true,
                partialFilterExpression = { bootstrap = true }
            },
        }, "writeConcern", { w = 1, j = true })
        assert(reply.ok == 1 and not reply.writeConcernError, "无法创建用户账号唯一索引")
        ensure_collection(self.db, "user_sessions")
        local sessions = self.db:runCommand("createIndexes", "user_sessions", "indexes", {
            { key = { user_id = 1 },         name = "user_id" },
            { key = { expires_at_date = 1 }, name = "expires_at_date", expireAfterSeconds = 0 },
        }, "writeConcern", { w = 1, j = true })
        assert(sessions.ok == 1 and not sessions.writeConcernError, "无法创建登录会话索引")
    end
    log.info("database", "init", "已连接 host=%s port=%d database=%s", database.host, database.port, database.name)
end

function Database:close()
    if self.client then self.client:disconnect() end
    self.client, self.db = nil, nil
end

---首次超管与账号在同一次写入中确认，唯一索引冲突作为正常业务结果。
function Database:insert_user_account(context, document)
    assert(config.database.platform_collection == "user_accounts"
        and context.source == skynet.localname(".user_manager"), "账号写入来源无效")
    local reply = self.db:runCommand("insert", "user_accounts", "documents", { bson.encode(document) },
        "writeConcern", { w = 1, j = true })
    local failure = reply.writeErrors and reply.writeErrors[1]
    if reply.ok == 1 and not reply.writeConcernError and failure and failure.code == 11000 then return false end
    assert(reply.ok == 1 and not reply.writeConcernError and not failure and reply.n == 1, "账号写入未确认")
    return true
end

local function user_info(db, username)
    local reply = db:runCommand("usersInfo", username)
    assert(reply.ok == 1 and reply.users, "无法读取数据库账号")
    return reply.users[1]
end

local function check_role(user, database)
    local roles = user.roles
    assert(#roles == 1 and roles[1].db == database and roles[1].role == "readWrite", "数据库账号授权不符")
end

local function app_users(self, context, account)
    assert(config.database.platform_collection == "app_center" and context.source == skynet.localname(".app_center"),
        "仅本机应用中心可管理数据库账号")
    assert(account.name:match("^app_%x+$") and #account.name == 36 and account.username == account.name,
        "应用数据库标识无效")
    return self.client:getDB(config.app_center.user_authdb)
end

function Database:provision(context, seed)
    local name = "app_" .. crypt.hexencode(crypt.hmac_sha1(seed, "database")):sub(1, 32)
    local account = { name = name, username = name, password = crypt.hexencode(crypt.hmac_sha1(seed, "password")) }
    local users = app_users(self, context, account)
    local user = user_info(users, account.username)
    if not user then
        local result = users:runCommand("createUser", account.username, "pwd", account.password,
            "roles", { { role = "readWrite", db = account.name } }, "writeConcern", { w = 1, j = true })
        assert(result.ok == 1 and not result.writeConcernError, "创建应用数据库账号失败")
        user = assert(user_info(users, account.username), "应用数据库账号未就绪")
    end
    check_role(user, account.name)
    local connection = mongo.client({
        host = config.database.host,
        port = config.database.port,
        username = account.username,
        password = account.password,
        authdb = config.app_center.user_authdb
    })
    local ok = pcall(ensure_collection, connection:getDB(account.name), "_app_center")
    connection:disconnect()
    assert(ok, "未能创建应用数据库")
    return account
end

function Database:revoke(context, account)
    local users = app_users(self, context, account)
    local user = user_info(users, account.username)
    if user then
        check_role(user, account.name)
        local result = users:runCommand("dropUser", account.username, "writeConcern", { w = 1, j = true })
        assert(result.ok == 1 and not result.writeConcernError, "撤销数据库账号失败")
    end
    return true
end

-- 驱动会用集合名回写 db。同名集合（例如 name）不能覆盖共享连接的字段。
local function get_collection(db, name)
    local previous = rawget(db, name)
    local collection = db:getCollection(name)
    db[name] = previous
    return collection
end

local function collect(cursor)
    local documents = {}
    while cursor:hasNext() do documents[#documents + 1] = cursor:next() end
    return documents
end

function Database:find(_, collection, filter)
    return collect(get_collection(self.db, collection):find(filter))
end

function Database:aggregate(_, collection, pipeline)
    return collect(get_collection(self.db, collection):aggregate(pipeline))
end

---按 _id 续读，限制一次节点 RPC 携带的文档数量和大小。
function Database:find_page(_, collection, filter, after)
    if after ~= nil then filter["$expr"] = { ["$gt"] = { "$_id", { ["$literal"] = after } } } end
    local cursor = get_collection(self.db, collection):find(filter):sort({ _id = 1 }):limit(64)
    local rows, bytes = {}, 0
    while cursor:hasNext() do
        local row = cursor:next()
        local size = #bson.encode(row)
        if #rows > 0 and bytes + size > 1024 * 1024 then
            cursor:close()
            return { rows = rows, after = rows[#rows]._id }
        end
        rows[#rows + 1], bytes = row, bytes + size
    end
    if #rows == 64 then return { rows = rows, after = rows[#rows]._id } end
    return { rows = rows }
end

function Database:find_one(_, collection, filter)
    return get_collection(self.db, collection):findOne(filter)
end

---仅在服务端确认写入日志后返回影响条数。命令错误和写入错误都交给 RPC 报告。
local function write(db, command, collection, field, entry)
    local reply = db:runCommand(command, collection, field, { bson.encode(entry) }, "writeConcern", { w = 1, j = true })
    local failure = reply.writeErrors and reply.writeErrors[1] or reply.writeConcernError
    -- MongoDB 的错误详情可能含有文档原文，日志只记录错误码。
    assert(reply.ok == 1 and not failure, "数据库写入失败 code=" .. tostring((failure or reply).code))
    return reply.n
end

function Database:delete_session(_, collection, user, session)
    assert(collection == "history" and type(user) == "string" and user ~= "" and type(session) == "string"
        and session ~= "", "会话归属无效")
    return write(self.db, "delete", collection, "deletes", { q = { user_id = user, session_id = session }, limit = 0 })
end

local function assert_user_manager(context)
    assert(config.database.platform_collection == "user_accounts"
        and context.source == skynet.localname(".user_manager"), "登录会话写入来源无效")
end

local function with_session_ttl(document)
    local expires = assert(math.tointeger(document.expires_at), "登录会话缺少过期时间")
    local copy = table.copy(document)
    copy.expires_at_date = bson.date(expires)
    return copy
end

function Database:insert_user_session(context, document)
    assert_user_manager(context)
    return write(self.db, "insert", "user_sessions", "documents", with_session_ttl(document))
end

function Database:replace_user_session(context, filter, document)
    assert_user_manager(context)
    return write(self.db, "update", "user_sessions", "updates",
        { q = filter, u = with_session_ttl(document), multi = false })
end

function Database:touch_user_session(context, id, now, expires)
    assert_user_manager(context)
    return write(self.db, "update", "user_sessions", "updates", {
        q = { _id = id, expires_at = { ["$gt"] = now } },
        u = { ["$max"] = { last_used_at = now, expires_at = expires, expires_at_date = bson.date(expires) } },
        multi = false,
    })
end

function Database:delete_user_session(context, filter)
    assert_user_manager(context)
    assert(type(filter) == "table" and next(filter) ~= nil, "登录会话删除条件无效")
    return write(self.db, "delete", "user_sessions", "deletes", { q = filter, limit = 0 })
end

function Database:insert(_, collection, document)
    return write(self.db, "insert", collection, "documents", document)
end

function Database:replace_one(_, collection, filter, document)
    return write(self.db, "update", collection, "updates", { q = filter, u = document, multi = false })
end

---更新已知版本的字段。版本或归属不符时唯一主键会拒绝插入。
function Database:store_fields(_, collection, key, fields)
    return write(self.db, "update", collection, "updates",
        { q = key, u = { ["$set"] = fields }, upsert = true })
end

---同一条记录可以重试，内容冲突由唯一主键拒绝。
function Database:append_once(_, collection, document)
    return write(self.db, "update", collection, "updates",
        { q = document, u = { ["$setOnInsert"] = { schema_version = document.schema_version } }, upsert = true })
end

return Database
