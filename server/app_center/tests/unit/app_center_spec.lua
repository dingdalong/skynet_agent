local Scope = require("testkit.modules")
local error_code = require("error_code")
local pb = require("pb")
local protoc = require("protoc")
local protobuf = require("helper.protobuf")
local Frame = require("network.frame")
local lfs = require("lfs")
local Packages = require("app_center.client_package_store")
local config = { app_center = { client_package_root = "/unused" } }

describe("应用中心公开目录", function()
    local scope, center
    before_each(function()
        scope = Scope.new({
            skynet = { now = function() return 100 end },
            ["skynet.crypt"] = {},
            ["skynet.cluster"] = {},
            ["skynet.queue"] = function() return function(fn, ...) return fn(...) end end,
            ["network.nodes"] = {},
            ["app_center.deployment"] = {},
            ["etc.cfg"] = config,
            log = { info = function() end, failure = function() end },
            rpc = {},
            ["app_center"] = false,
            ["app_center.app_catalog"] = false,
        })
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load("../../common/proto", "app_center/schema.proto"))
        center = require("app_center"):new()
        center.codec:init("app-center")
        center.apps["app-center"] = { enabled = true, version = "1.3.0" }
    end)
    after_each(function() scope:restore() end)

    it("离线获批应用仍可发现，待审应用只出现在管理员列表", function()
        center.documents.echo = { approved = { name = "Echo" } }
        center.documents.pending = { pending = { name = "待审" } }
        local page = center:handle_request({}, "AppCenterListReq", {})
        assert.are.equal(2, #page.catalog)
        assert.are.equal("echo", page.catalog[2].app_id)
        assert.is_false(page.catalog[2].online)
        assert.same({}, page.services)
        page = center:handle_request({ administrator = true }, "AppCenterListReq", {})
        assert.are.equal(3, #page.services)
        assert.are.equal("pending", page.services[3].app_id)
    end)

    it("客户端包按批准摘要分块读取，清单解析一次后复用", function()
        local root = os.tmpname()
        os.remove(root)
        local digest = string.rep("c", 64)
        local folder = root .. "/echo/" .. digest
        Packages.ensure_directory(folder)
        config.app_center.client_package_root = root
        finally(function()
            config.app_center.client_package_root = "/unused"
            Packages.remove_tree(root)
        end)
        local manifest <close> = assert(io.open(folder .. "/manifest.json", "wb"))
        assert(manifest:write('{"files":{"runtime.js":"x"}}'))
        assert(manifest:flush())
        local runtime <close> = assert(io.open(folder .. "/runtime.js", "wb"))
        assert(runtime:write("abcdef"))
        assert(runtime:flush())
        center.documents.echo = { approved = { name = "Echo", client = { digest = digest } } }
        local function read(path, offset, requested)
            return center:handle_request({}, "AppCenterClientPackageFileReq",
                { app_id = "echo", digest = requested or digest, path = path, offset = offset, max_bytes = 1024 })
        end
        local first = read("runtime.js", 2)
        assert.are.equal(1, first.ret)
        assert.are.equal("cdef", first.data)
        assert.are.equal(6, first.size)
        -- 删除清单后仍能读取，说明后续分块复用了缓存的文件表。
        assert(os.remove(folder .. "/manifest.json"))
        assert.are.equal("abcdef", read("runtime.js", 0).data)
        assert.are_not.equal(1, read("other.js", 0).ret)
        assert.are_not.equal(1, read("runtime.js", 7).ret)
        assert.are_not.equal(1, read("runtime.js", 0, string.rep("d", 64)).ret)
    end)

    it("按实际 64 KiB 帧预算分页，不丢失上架记录", function()
        local client = { description = string.rep("应用", 120), permissions = {}, network_origins = {} }
        for index = 1, 50 do client.permissions[index] = "apps.call:example:" .. string.rep("a", 140) end
        for index = 1, 12 do
            local id = string.format("test-%02d", index)
            local version = { name = id, client = client }
            center.documents[id] = { pending = version, approved = version, last = version }
        end
        local ids, after, pages = {}, "", 0
        repeat
            local page = center:handle_request({ administrator = true }, "AppCenterListReq", { after_app_id = after })
            assert.are.equal(1, page.ret)
            pages = pages + 1
            local frame = Frame.pack(Frame.response, 1, "app-center", center.codec:encode_body("AppCenterListRes", page))
            assert.is_true(#frame <= 65536)
            for _, item in ipairs(page.catalog) do
                assert.is_nil(ids[item.app_id])
                ids[item.app_id] = true
            end
            after = page.next_app_id or ""
        until after == ""
        assert.is_true(pages > 1)
        for index = 1, 12 do assert.is_true(ids[string.format("test-%02d", index)]) end
    end)

    it("网关重连取得完整路由，同代次相同版本无需重传", function()
        center.key, center.epoch, center.gateway = "key", "epoch", 81
        assert.are.equal("epoch", center:directory({}, "key", "boot").epoch)
        assert.is_nil(center:directory({}, "key", "boot", "epoch", 0))
        assert.is_table(center:directory({}, "key", "next"))
        assert.are.equal("next", center.boot)
    end)

    it("拒绝未知、停用和启动凭据不匹配的实例注册", function()
        assert.is_false(center:register({}, "echo", "wrong", 21234, "g"))
        center.apps.echo = { app_id = "echo", key = "owned" }
        assert.is_false(center:register({}, "echo", "wrong", 21234, "g"))
        center.documents.echo = { approved = {}, desired = false }
        assert.is_false(center:register({}, "echo", "owned", 21234, "g"))
    end)

    it("申请入口拒绝无效或平台保留的应用 ID", function()
        center.key = "deployment-key"
        for _, id in ipairs({ "login", "app-center", "Invalid" }) do
            local response = center:submit({}, center.key, { app_id = id })
            assert.are.equal(error_code.fail, response.ret)
            assert.are.equal("应用 ID 无效", response.error.message)
        end
        assert.same({}, center.documents)
    end)

    it("关服期间冻结运维写操作并保持目录可读", function()
        center.key, center.epoch, center.gateway = "key", "epoch", 81
        assert.is_true(center.closing_commands.directory)
        assert.is_true(center.closing_commands.register)
        assert.is_true(center:close())
        assert.is_true(center.freezing)
        assert.is_true(center.closed)
        assert.are.equal("epoch", center:directory({}, "key", "boot").epoch)
        local denied = center:submit({}, center.key, { app_id = "echo" })
        assert.are.equal(error_code.fail, denied.ret)
        assert.are.equal("节点正在关闭", denied.error.message)
    end)
end)

describe("应用中心申请包的写入边界", function()
    it("写入成功但回执超时时，重新读取记录前不删除包", function()
        local root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        local digest = string.rep("a", 64)
        local folder = root .. "/echo/" .. digest
        Packages.ensure_directory(folder)
        local persisted
        local scope = Scope.new({
            ["app_center.app_catalog"] = false,
            ["app_center.deployment"] = {
                package = function()
                    return { image_id = "image", client = { name = "Echo", digest = digest } }
                end
            },
            ["skynet.queue"] = {},
            ["skynet.crypt"] = {
                randomkey = function() return "fixture" end,
                hexencode = function() return "request-id" end,
            },
            ["etc.cfg"] = { app_center = { client_package_root = root } },
            log = { failure = function() end },
            rpc = {
                call_timeout = function(_, _, command, _, payload)
                    if command == "insert" then
                        persisted = payload
                        return require("error_code").timeout
                    end
                    assert(command == "find_one")
                    return require("error_code").succ, persisted
                end
            },
        })
        local cleanup <close> = setmetatable({}, {
            __close = function()
                scope:restore()
                Packages.remove_tree(root)
            end
        })
        local catalog = require("app_center.app_catalog")
        local center = { documents = {}, uncertain = {} }
        assert.has_error(function()
            catalog.submit(center, "echo", { app_id = "echo", image = "echo:test", name = "Echo" })
        end)
        assert.is_true(center.uncertain.echo)
        catalog.prune_packages(center, "echo")
        assert.are.equal("directory", lfs.attributes(folder, "mode"))
        catalog.refresh(center, "echo")
        assert.is_nil(center.uncertain.echo)
        assert.are.equal(digest, center.documents.echo.pending.client.digest)
        assert.are.equal("directory", lfs.attributes(folder, "mode"))
    end)
end)
