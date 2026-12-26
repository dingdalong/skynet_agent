local Scope = require("testkit.modules")
local error_code = require("error_code")

describe("app_endpoint 流式 HTTP 转发与未实现应用 404", function()
    local scope, endpoint, worker_calls, worker_mode

    before_each(function()
        worker_calls = {}
        worker_mode = "ok"
        scope = Scope.new({
            ["app_endpoint"] = false,
            log = { info = function() end, failure = function() end },
            ["etc.cfg"] = {
                application = { key = "app-secret" },
            },
            ["helper.node_version"] = { read = function() return "1.0.0" end },
            ["network.protocol"] = {
                new = function()
                    return {
                        init = function() end,
                        validate = function() end,
                    }
                end,
            },
            ["helper.crypto"] = {
                random_hex = function() return "gen-1" end,
                equals = function(left, right)
                    return type(left) == "string" and type(right) == "string" and left == right
                end,
            },
            ["skynet.cluster"] = {
                register = function() end,
                reload = function() end,
                proxy = function() return 70 end,
            },
            skynet = {
                now = function() return 100 end,
                sleep = function() end,
                fork = function() end,
                wait = function() end,
                wakeup = function() end,
            },
            rpc = {
                call = function() return error_code.succ end,
                call_timeout = function() return error_code.succ, true end,
                call_no_timeout = function(address, command, ...)
                    worker_calls[#worker_calls + 1] = {
                        address = address,
                        command = command,
                        args = { ... },
                    }
                    if worker_mode == "unsupported" then
                        return error_code.invalid_command
                    end
                    if command == "handle_http_open" then
                        return error_code.succ, { mode = "upload" }
                    end
                    if command == "handle_http_write" then
                        return error_code.succ, { ok = true }
                    end
                    if command == "handle_http_finish" then
                        return error_code.succ, { done = true, status = 201, headers = {}, body = '{"ok":true}' }
                    end
                    if command == "handle_http_read" then
                        return error_code.succ, { chunk = "hello", eof = true }
                    end
                    if command == "handle_http_abort" then
                        return error_code.succ, true
                    end
                    return error_code.succ, true
                end,
                send = function() return error_code.succ end,
            },
        })
        endpoint = require("app_endpoint"):new()
        endpoint:init({ app = "echo", port = 20001, workers = { 10, 20 } })
    end)

    after_each(function()
        endpoint:close()
        scope:restore()
    end)

    it("完整转发 http_open/write/finish/read/abort 到同一用户所属工作服务", function()
        local identity = { username = "alice", user_id = "u-alice", administrator = false }
        local open_res = endpoint:http_open({}, "app-secret", "gen-1", identity, "s-1", {
            method = "POST",
            path = "/files/upload",
            query = "",
            headers = {},
            content_length = 5,
        })
        assert.same({ mode = "upload" }, open_res)

        local write_res = endpoint:http_write({}, "app-secret", "gen-1", "alice", "s-1", "hello")
        assert.same({ ok = true }, write_res)

        local finish_res = endpoint:http_finish({}, "app-secret", "gen-1", "alice", "s-1")
        assert.are.equal(201, finish_res.status)

        local read_res = endpoint:http_read({}, "app-secret", "gen-1", "alice", "s-1")
        assert.same({ chunk = "hello", eof = true }, read_res)

        assert.is_true(endpoint:http_abort({}, "app-secret", "gen-1", "alice", "s-1"))

        assert.are.equal(5, #worker_calls)
        local expected_addr = worker_calls[1].address
        for _, item in ipairs(worker_calls) do
            assert.are.equal(expected_addr, item.address)
        end
    end)

    it("工作服务未实现 handle_http_* 时直接返回 404 JSON 或读取错误，不抛异常", function()
        worker_mode = "unsupported"
        local identity = { username = "bob", user_id = "u-bob" }
        local open_res = endpoint:http_open({}, "app-secret", "gen-1", identity, "s-2", {
            method = "GET",
            path = "/anything",
            query = "",
            headers = {},
            content_length = 0,
        })
        assert.is_true(open_res.done)
        assert.are.equal(404, open_res.status)
        assert.is_truthy(open_res.body:find("未启用", 1, true))

        local read_res = endpoint:http_read({}, "app-secret", "gen-1", "bob", "s-2")
        assert.is_string(read_res.error)
        assert.is_false(endpoint:http_abort({}, "app-secret", "gen-1", "bob", "s-2"))
    end)

    it("校验凭据、代次和排空状态；排空期间仍放行 http_abort 以便及时回收资源", function()
        local identity = { username = "alice", user_id = "u-alice" }
        assert.has_error(function()
            endpoint:http_open({}, "wrong-key", "gen-1", identity, "s-3", { method = "GET", path = "/" })
        end)

        local stale, stale_err = endpoint:http_open({}, "app-secret", "gen-old", identity, "s-3", {
            method = "GET",
            path = "/",
        })
        assert.is_nil(stale)
        assert.are.equal(error_code.server_busy, stale_err)

        endpoint.draining = true
        local drained, drain_err = endpoint:http_open({}, "app-secret", "gen-1", identity, "s-3", {
            method = "GET",
            path = "/",
        })
        assert.is_nil(drained)
        assert.are.equal(error_code.server_busy, drain_err)

        assert.is_true(endpoint:http_abort({}, "app-secret", "gen-1", "alice", "s-3"))
    end)
end)
