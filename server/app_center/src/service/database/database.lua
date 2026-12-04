local skynet = require("skynet")
local class = require("class")
local mongo = require("skynet.db.mongo")
local crypt = require("skynet.crypt")
local config = require("etc.cfg")
local Base = require("database.base")

---@class app_center.Database: database.Base
local Database = setmetatable(class(), { __index = Base })

Database.initial_collection = "app_center"

Database.commands = setmetatable({
    provision = "provision",
    revoke = "revoke",
}, { __index = Base.commands })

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
    assert(context.source == skynet.localname(".app_center"), "仅本机应用中心可管理数据库账号")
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
        authdb = config.app_center.user_authdb,
    })
    local ok = pcall(self.ensure_collection, self, connection:getDB(account.name), Base.initial_collection)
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

return Database
