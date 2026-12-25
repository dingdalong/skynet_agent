local Scope = require("testkit.modules")
local url = require("agent.llm.openai.url")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

describe("agent.llm.openai.transport", function()
    local scope

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    ---构造可控的 Transport 测试环境。
    ---@param opts table?
    local function setup(opts)
        opts = opts or {}
        if scope then scope:restore() end
        local state = {
            now = opts.now or 100,
            opened = {},
            closed = {},
            dns_calls = {},
            tls_hosts = {},
            http_authorities = {},
            timeouts = {},
            forked = {},
            sleeping = {},
        }

        local fake_skynet = {
            now = function() return state.now end,
            fork = function(fn)
                if opts.async_fork then
                    local co = coroutine.create(fn)
                    state.forked[#state.forked + 1] = co
                    local ok, err = coroutine.resume(co)
                    assert(ok, tostring(err))
                else
                    fn()
                end
            end,
            sleep = function(ticks)
                if opts.async_fork then
                    local co = coroutine.running()
                    state.sleeping[co] = ticks
                    coroutine.yield("sleep:" .. tostring(ticks))
                else
                    state.now = state.now + (ticks or 0)
                end
            end,
            wakeup = function(co)
                if state.sleeping[co] ~= nil then
                    state.sleeping[co] = nil
                    local ok, err = coroutine.resume(co)
                    assert(ok, tostring(err))
                end
            end,
            timeout = function(ticks, fn)
                state.timeouts[#state.timeouts + 1] = { ticks = ticks, fn = fn }
            end,
        }

        local fake_socket = {
            open = function(host, port)
                state.opened[#state.opened + 1] = { host = host, port = port }
                if opts.socket_open then
                    return opts.socket_open(host, port, state)
                end
                return 42, nil
            end,
            close = function(fd)
                state.closed[#state.closed + 1] = fd
            end,
            shutdown = function(fd)
                state.closed[#state.closed + 1] = "shutdown:" .. tostring(fd)
            end,
        }

        local fake_tls = {
            new_client = function(host)
                state.tls_hosts[#state.tls_hosts + 1] = host
                return {
                    handshake = function()
                        if opts.tls_handshake then
                            return opts.tls_handshake(host, state)
                        end
                        return nil
                    end,
                    finished = function() return true end,
                    read = function() return "", true, nil end,
                    write = function(_, data) return data end,
                    close = function() end,
                }
            end,
        }

        local fake_internal = {
            request = function(interface, _method, authority)
                if interface.init then interface.init() end
                state.http_authorities[#state.http_authorities + 1] = authority
                return 200, "", {}
            end,
            response_stream = function(_interface, status, body, header)
                return { status = status, body = body, header = header }
            end,
        }

        local fake_sockethelper = {
            readfunc = function() return function() return "" end end,
            writefunc = function() return function() end end,
            readall = function() return "" end,
            socket_error = "socket_error",
        }

        local mocks = {
            ["agent.llm.openai.transport"] = false,
            skynet = fake_skynet,
            ["skynet.socket"] = fake_socket,
            ["http.sockethelper"] = fake_sockethelper,
            ["http.internal"] = fake_internal,
            agent_tls = fake_tls,
        }
        if opts.real_dns then
            mocks["helper.dns"] = false
            mocks["skynet.dns"] = {
                resolve = function()
                    error("IP 直通不应调用 skynet.dns.resolve")
                end,
                server = function() end,
                flush = function() end,
            }
        else
            mocks["helper.dns"] = {
                resolve = function(host, resolve_opts)
                    state.dns_calls[#state.dns_calls + 1] = {
                        host = host,
                        timeout_ticks = resolve_opts and resolve_opts.timeout_ticks or nil,
                    }
                    if opts.dns_resolve then
                        return opts.dns_resolve(host, resolve_opts, state)
                    end
                    return "203.0.113.10", nil
                end,
            }
        end

        scope = Scope.new(mocks)
        return require("agent.llm.openai.transport"), state
    end

    it("IPv4 与 IPv6 字面量直通不触发远端 DNS 查询", function()
        local Transport, state = setup({ real_dns = true })

        local v4 = assert(url.parse("http://127.0.0.1:8080/v1/responses"))
        local s1 = Transport.request_stream(v4, "POST", "/v1/responses", {}, "{}", 300)
        luassert.are.equal(200, s1.status)

        local v6 = assert(url.parse("https://[::1]:8443/v1/responses"))
        local s2 = Transport.request_stream(v6, "POST", "/v1/responses", {}, "{}", 300)
        luassert.are.equal(200, s2.status)

        luassert.are.same({
            { host = "127.0.0.1", port = 8080 },
            { host = "::1",       port = 8443 },
        }, state.opened)
        luassert.are.same({ "::1" }, state.tls_hosts)
        luassert.are.same({ "127.0.0.1:8080", "[::1]:8443" }, state.http_authorities)
    end)

    it("域名先经 helper.dns 解析再建连，TLS 校验与 Host 仍使用原域名", function()
        local Transport, state = setup({
            now = 100,
            dns_resolve = function()
                return "198.51.100.7", nil
            end,
        })

        local parsed = assert(url.parse("https://api.example.com:8443/v1/responses"))
        local stream = Transport.request_stream(parsed, "POST", "/v1/responses", {}, "{}", 250)
        luassert.are.equal(200, stream.status)
        luassert.are.same({
            { host = "api.example.com", timeout_ticks = 150 },
        }, state.dns_calls)
        luassert.are.same({
            { host = "198.51.100.7", port = 8443 },
        }, state.opened)
        luassert.are.same({ "api.example.com" }, state.tls_hosts)
        luassert.are.same({ "api.example.com:8443" }, state.http_authorities)
    end)

    it("DNS 解析失败时返回包含域名的结构化 llm_dns_error 且不建连", function()
        local Transport, state = setup({
            now = 100,
            dns_resolve = function(host)
                return nil, "DNS 解析失败: " .. host .. ": nxdomain"
            end,
        })

        local parsed = assert(url.parse("https://nonexistent.invalid/v1/responses"))
        local ok, err = pcall(Transport.request_stream, parsed, "POST", "/v1/responses", {}, "{}", 500)
        luassert.is_false(ok)
        luassert.is_table(err)
        luassert.are.equal("llm_dns_error", err.code)
        luassert.matches("nonexistent%.invalid", tostring(err.message))
        luassert.are.same({}, state.opened)
    end)

    it("DNS 耗时计入总超时预算，超时后返回 llm_connect_failed 且不再建连", function()
        -- 1. DNS 消耗 60 ticks 后成功，剩余握手与读头超时自动扣减为 40 ticks。
        local Transport, state = setup({
            now = 100,
            dns_resolve = function(_, _, st)
                st.now = st.now + 60
                return "198.51.100.8", nil
            end,
        })
        local parsed = assert(url.parse("https://slow-dns.example.com/v1/responses"))
        local stream = Transport.request_stream(parsed, "POST", "/v1/responses", {}, "{}", 200)
        luassert.are.equal(200, stream.status)
        luassert.are.equal(100, state.dns_calls[1].timeout_ticks)
        luassert.are.equal(40, state.timeouts[1].ticks)

        -- 2. DNS 挂起超过总预算时主协程超时返回，后续解析返回 IP 也不再调用 socket.open。
        local Transport2, state2 = setup({
            now = 100,
            async_fork = true,
            dns_resolve = function()
                coroutine.yield("dns_slow")
                return "198.51.100.9", nil
            end,
        })
        local ok, err
        local caller = coroutine.create(function()
            ok, err = pcall(Transport2.request_stream, parsed, "POST", "/v1/responses", {}, "{}", 200)
        end)
        local started, tag = coroutine.resume(caller)
        luassert.is_true(started, tostring(tag))
        luassert.are.equal("sleep:100", tag)

        -- 模拟主协程 skynet.sleep(100) 到期返回。
        state2.now = 200
        local timed_out, timeout_err = coroutine.resume(caller)
        luassert.is_true(timed_out, tostring(timeout_err))
        luassert.is_false(ok)
        luassert.is_table(err)
        luassert.are.equal("llm_connect_failed", err.code)
        luassert.are.same({}, state2.opened)

        -- 挂起的 DNS 子协程随后返回 IP，因已中止绝不再建连。
        local resumed, resume_err = coroutine.resume(state2.forked[1])
        luassert.is_true(resumed, tostring(resume_err))
        luassert.are.same({}, state2.opened)
    end)

    it("DNS 解析期间取消请求立即退出，解析返回后不再建连", function()
        local Transport, state = setup({
            now = 100,
            async_fork = true,
            dns_resolve = function()
                coroutine.yield("dns_pending")
                return "198.51.100.20", nil
            end,
        })

        local request = { cancelled = false, stream = nil }
        local parsed = assert(url.parse("https://cancel.example.com/v1/responses"))
        local ok_res, err_res
        local caller = coroutine.create(function()
            ok_res, err_res = pcall(Transport.request_stream, parsed, "POST", "/v1/responses", {}, "{}", 500, request)
        end)

        local started, tag = coroutine.resume(caller)
        luassert.is_true(started, tostring(tag))
        luassert.are.equal("sleep:400", tag)
        luassert.is_table(request.stream)
        luassert.are.same({}, state.opened)

        -- 在 DNS 仍挂起时取消请求，主协程立刻收到 cancelled 退出。
        request.cancelled = true
        request.stream.close()
        luassert.are.equal("dead", coroutine.status(caller))
        luassert.is_false(ok_res)
        luassert.are.equal("cancelled", err_res)
        luassert.are.same({}, state.opened)

        -- 挂起的 DNS 子协程随后返回 IP，因已中止绝不再建连。
        local resumed, resume_err = coroutine.resume(state.forked[1])
        luassert.is_true(resumed, tostring(resume_err))
        luassert.are.same({}, state.opened)
    end)

    it("区分 TLS 证书校验失败（llm_tls_cert_error）与 TLS 握手断网（llm_connect_failed）", function()
        local parsed = assert(url.parse("https://tls.example.com/v1/responses"))

        -- 1. 证书校验失败返回结构化 llm_tls_cert_error（第 1 类不重试）
        local TransportCert = setup({
            now = 100,
            tls_handshake = function()
                error("[TLS_CERT_ERROR] TLS 握手失败: certificate verify failed", 0)
            end,
        })
        local ok1, err1 = pcall(TransportCert.request_stream, parsed, "POST", "/v1/responses", {}, "{}", 500)
        luassert.is_false(ok1)
        luassert.is_table(err1)
        luassert.are.equal("llm_tls_cert_error", err1.code)

        -- 2. 握手期间网络断开返回结构化 llm_connect_failed（第 3 类可一直重试）
        local TransportDrop = setup({
            now = 100,
            tls_handshake = function()
                error("socket_error", 0)
            end,
        })
        local ok2, err2 = pcall(TransportDrop.request_stream, parsed, "POST", "/v1/responses", {}, "{}", 500)
        luassert.is_false(ok2)
        luassert.is_table(err2)
        luassert.are.equal("llm_connect_failed", err2.code)
    end)
end)
