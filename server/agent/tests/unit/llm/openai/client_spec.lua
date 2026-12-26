local cjson = require("cjson")
local FakeHttp = require("tests.support.fake_http")
local sse = require("agent.llm.openai.sse")
local url = require("agent.llm.openai.url")
local Run = require("agent.run")
local Scope = require("testkit.modules")
---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

describe("agent.llm.openai.client", function()
    local scope, Client, timers, now_ticks

    local function load_client(transport_mock)
        if scope then scope:restore() end
        timers = {}
        now_ticks = 0
        scope = Scope.new({
            ["agent.llm.openai.client"] = false,
            ["agent.llm.adapters.openai_responses"] = false,
            ["agent.llm.openai.transport"] = transport_mock or {
                request_stream = function()
                    error("测试未配置 Skynet HTTP 客户端")
                end,
            },
            skynet = {
                now = function() return now_ticks end,
                timeout = function(_, fn) timers[#timers + 1] = fn end,
            },
        })
        Client = require("agent.llm.openai.client")
    end

    before_each(function()
        load_client()
    end)

    after_each(function()
        if scope then
            scope:restore()
            scope = nil
        end
    end)

    describe("URL 解析", function()
        it("解析默认 HTTP 和 HTTPS 端口", function()
            luassert.are.same({
                scheme = "https",
                host = "llm.example.com",
                port = 443,
                path = "/responses",
                query = nil,
                authority = "llm.example.com",
            }, url.parse("https://llm.example.com/responses"))

            luassert.are.same({
                scheme = "http",
                host = "127.0.0.1",
                port = 80,
                path = "/",
                query = nil,
                authority = "127.0.0.1",
            }, url.parse("http://127.0.0.1"))
        end)

        it("保留显式端口、路径和查询串", function()
            luassert.are.same({
                scheme = "http",
                host = "localhost",
                port = 8188,
                path = "/v1/responses",
                query = "q=1&lang=zh",
                authority = "localhost:8188",
            }, url.parse("http://localhost:8188/v1/responses?q=1&lang=zh"))
        end)

        it("解析带方括号的 IPv6 host", function()
            local parsed = assert(url.parse("https://[::1]:8443/responses"))
            luassert.are.equal("::1", parsed.host)
            luassert.are.equal(8443, parsed.port)
            luassert.are.equal("[::1]:8443", parsed.authority)

            local default_v6 = assert(url.parse("http://[::1]/v1"))
            luassert.are.equal("::1", default_v6.host)
            luassert.are.equal(80, default_v6.port)
            luassert.are.equal("[::1]", default_v6.authority)
        end)

        it("拒绝无效 URL", function()
            local parsed, err = url.parse("ftp://example.com")
            luassert.is_nil(parsed)
            luassert.matches("不支持的协议", assert(err))

            parsed, err = url.parse("https://::1/responses")
            luassert.is_nil(parsed)
            luassert.matches("IPv6", assert(err))

            parsed, err = url.parse("http://[::1]80/v1")
            luassert.is_nil(parsed)
            luassert.matches("IPv6", assert(err))

            parsed, err = url.parse("http://[::1]:/v1")
            luassert.is_nil(parsed)
            luassert.matches("IPv6", assert(err))
        end)
    end)

    describe("SSE 解析器", function()
        it("使用可热更新的共享 Parser 类表", function()
            local parser = sse.Parser:new(function() end)
            luassert.are.equal(sse.Parser, getmetatable(parser))
            luassert.are.equal(sse.Parser.feed, parser.feed)
        end)

        it("处理跨 chunk、CRLF 和连续事件", function()
            local events = {}
            local parser = sse.Parser:new(function(event)
                events[#events + 1] = event
            end)

            parser:feed(": keep-alive\r\ndata: " .. cjson.encode({ type = "first", value = "你" }):sub(1, 12))
            parser:feed(cjson.encode({ type = "first", value = "你" }):sub(13) .. "\r\n\r")
            parser:feed("\ndata: " .. cjson.encode({ type = "second" }) .. "\r\n\r\n")
            parser:feed(nil)

            luassert.are.same({
                { type = "first", value = "你" },
                { type = "second" },
            }, events)
        end)

        it("拼接多行 data 并在 EOF 派发未闭合事件", function()
            local events = {}
            local parser = sse.Parser:new(function(event)
                events[#events + 1] = event
            end)

            parser:feed('data: {"type":"delta",\ndata: "delta":"A"}')
            parser:feed(nil)

            luassert.are.same({
                { type = "delta", delta = "A" },
            }, events)
        end)

        it("使用 event 字段补全缺失的事件类型", function()
            local event
            local parser = sse.Parser:new(function(value)
                event = value
            end)

            parser:feed("event: response.completed\ndata: {}\n\n")
            luassert.are.same({ type = "response.completed" }, event)
        end)

        it("忽略注释、未知字段和 [DONE]", function()
            local events = {}
            local parser = sse.Parser:new(function(event)
                events[#events + 1] = event
            end)

            parser:feed(": comment\nid: 1\ndata: [DONE]\n\n")
            parser:feed(nil)

            luassert.are.same({}, events)
        end)

        it("非法 JSON 抛出结构化错误并终止解析", function()
            local parser = sse.Parser:new(function() end)
            local ok, err = pcall(parser.feed, parser, "data: {invalid}\n\n")
            luassert.is_false(ok)
            luassert.is_true(Run.is_error(err))
            luassert.are.equal("llm_sse_invalid_json", err.code)
        end)

        it("读取错误或超长 SSE 缓冲/事件抛出结构化错误", function()
            local parser = sse.Parser:new(function() end)
            local ok, err = pcall(parser.feed, parser, nil, "read failed")
            luassert.is_false(ok)
            luassert.is_true(Run.is_error(err))
            luassert.are.equal("llm_sse_read_failed", err.code)

            local huge_line = sse.Parser:new(function() end)
            local line_ok, line_err = pcall(huge_line.feed, huge_line, string.rep("x", 1024 * 1024 + 1))
            luassert.is_false(line_ok)
            luassert.are.equal("llm_sse_too_large", line_err.code)

            local huge_event = sse.Parser:new(function() end)
            local chunk = "data: " .. string.rep("a", 256 * 1024 - 1) .. "\n"
            for _ = 1, 4 do huge_event:feed(chunk) end
            local event_ok, event_err = pcall(huge_event.feed, huge_event, chunk)
            luassert.is_false(event_ok)
            luassert.are.equal("llm_sse_too_large", event_err.code)
        end)
    end)

    describe("直连 Responses API 请求与超时隔离", function()
        it("直连 POST /responses 并边读边解析 SSE 事件", function()
            local fake = FakeHttp.new({
                chunks = {
                    "data: " .. cjson.encode({ type = "response.output_text.delta", delta = "你" }) .. "\n\n",
                    "data: " .. cjson.encode({
                        type = "response.completed",
                        response = { id = "resp_1", status = "completed" },
                    }) .. "\n\n",
                },
            })
            load_client(fake:as_transport())
            local client = Client:new({
                api_key = "secret",
                base_url = "https://api.example.com/v1/",
                model = "example-model",
                request_timeout_ticks = 6000,
            })
            local events = {}
            local status, body = client:create_response(
                { { role = "user", content = "hello" } },
                { stream = true },
                function(ev) events[#events + 1] = ev end
            )

            luassert.are.equal(200, status)
            luassert.is_nil(body)
            luassert.are.equal("你", events[1].delta)
            luassert.are.equal("response.completed", events[2].type)
            local req = fake.requests[1]
            luassert.are.equal("POST", req.method)
            luassert.are.equal("https://api.example.com", req.target)
            luassert.are.equal("/v1/responses", req.path)
            luassert.are.equal("api.example.com", req.headers.Host)
            luassert.are.equal("text/event-stream, application/json", req.headers.Accept)
            luassert.are.equal("Bearer secret", req.headers.Authorization)
            luassert.are.equal(6000, req.timeout)
            luassert.is_nil(req.headers["Content-Length"])
            local payload = cjson.decode(req.body)
            luassert.are.equal("example-model", payload.model)
            luassert.is_true(payload.stream)
            luassert.is_true(fake.closed)
        end)

        it("L-056: 编码请求体保留空数组、空对象和 null", function()
            local fake = FakeHttp.new({
                chunks = {
                    "data: " .. cjson.encode({ type = "response.completed", response = {} }) .. "\n\n",
                },
            })
            load_client(fake:as_transport())
            local client = Client:new({
                api_key = "secret",
                base_url = "https://api.example.com",
                model = "example-model",
            })
            local decoder = cjson.new()
            decoder.decode_array_with_array_mt(true)
            local item = decoder.decode('{"role":"assistant","content":[],"meta":{},"extra":null}')
            local status = client:create_response({ item }, { stream = true }, function() end)
            luassert.are.equal(200, status)
            local raw = fake.requests[1].body
            luassert.is_not_nil(raw:find('"content":[]', 1, true))
            luassert.is_not_nil(raw:find('"meta":{}', 1, true))
            luassert.is_not_nil(raw:find('"extra":null', 1, true))
        end)

        it("L-049: 主模型与权限模型交错发起请求时各自独立传递 deadline 且互不干扰", function()
            local captured_deadlines = {}
            local streams = {}
            for i = 1, 2 do
                streams[i] = setmetatable({
                    status = 200,
                    close = function() end,
                    sent = false,
                }, {
                    __call = function(self)
                        if self.sent then return nil end
                        self.sent = true
                        return "data: " .. cjson.encode({ type = "response.completed", response = {} }) .. "\n\n"
                    end,
                })
            end
            local index = 0
            local transport_mock = {
                request_stream = function(_, _, _, _, _, deadline)
                    index = index + 1
                    captured_deadlines[index] = deadline
                    coroutine.yield("connecting-" .. index)
                    return streams[index]
                end,
            }
            load_client(transport_mock)
            local main = Client:new({
                api_key = "k",
                base_url = "https://llm.example.com",
                model = "main",
                request_timeout_ticks = 12000,
            })
            local judge = Client:new({
                api_key = "k",
                base_url = "https://llm.example.com",
                model = "judge",
                request_timeout_ticks = 3000,
            })

            local co1 = coroutine.create(function()
                return main:create_response({}, { stream = true }, function() end)
            end)
            local co2 = coroutine.create(function()
                return judge:create_response({}, { stream = true }, function() end)
            end)
            luassert.are.same({ true, "connecting-1" }, { coroutine.resume(co1) })
            luassert.are.same({ true, "connecting-2" }, { coroutine.resume(co2) })
            luassert.are.same({ 12000, 3000 }, captured_deadlines)
            local ok1, s1 = coroutine.resume(co1)
            local ok2, s2 = coroutine.resume(co2)
            luassert.is_true(ok1)
            luassert.is_true(ok2)
            luassert.are.equal(200, s1)
            luassert.are.equal(200, s2)
        end)

        it("L-021: 停滞的响应流超时后只关闭一次并返回 llm_timeout", function()
            local closes = 0
            local stream = setmetatable({
                status = 200,
                close = function() closes = closes + 1 end,
            }, {
                __call = function()
                    coroutine.yield("reading")
                    return nil
                end,
            })
            load_client({ request_stream = function() return stream end })
            local client = Client:new({
                api_key = "k",
                base_url = "https://llm.example.com",
                model = "m",
                request_timeout_ticks = 10,
            })
            local result
            local reader = coroutine.create(function()
                result = table.pack(client:create_response({}, { stream = true }, function() end))
            end)
            luassert.are.same({ true, "reading" }, { coroutine.resume(reader) })
            timers[1]()
            timers[1]()
            luassert.is_true(coroutine.resume(reader))
            luassert.is_nil(result[1])
            luassert.are.equal("llm_timeout", result[2].code)
            luassert.are.equal(1, closes)
        end)

        it("响应经 _onclose EOF 正常结束后，超时回调不再误判 llm_timeout", function()
            local closes = 0
            local stream = setmetatable({
                status = 200,
                _onclose = function() closes = closes + 1 end,
                close = function(self)
                    if self._onclose then
                        self._onclose(self)
                        self._onclose = nil
                    end
                end,
            }, {
                __call = function(current)
                    -- 模拟 Skynet http/internal.lua EOF 直接调用 _onclose。
                    if current._onclose then
                        current._onclose(current)
                        current._onclose = nil
                    end
                    return nil
                end,
            })
            load_client({ request_stream = function() return stream end })
            local client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            local status, err = client:create_response({}, { stream = true }, function() end)
            luassert.are.equal(200, status)
            luassert.is_nil(err)
            timers[1]()
            luassert.are.equal(1, closes)
        end)

        it("非 200 响应收集并解码错误体，流读取或回调异常时关闭流", function()
            local fake_err = FakeHttp.new({
                status = 429,
                chunks = { cjson.encode({ error = { code = "rate_limit_exceeded", message = "too many" } }) },
            })
            load_client(fake_err:as_transport())
            local client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            local status, body = client:create_response({}, { stream = true }, function() end)
            luassert.are.equal(429, status)
            luassert.are.equal("rate_limit_exceeded", body.error.code)
            luassert.is_true(fake_err.closed)

            local fake_read_err = FakeHttp.new({ read_error = "stream failed" })
            load_client(fake_read_err:as_transport())
            client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            local s, err = client:create_response({}, { stream = true }, function() end)
            luassert.is_nil(s)
            luassert.are.equal("llm_http_read_failed", err.code)
            luassert.is_true(fake_read_err.closed)
        end)

        it("拒绝非 HTTP/HTTPS URL", function()
            local fake = FakeHttp.new({})
            load_client(fake:as_transport())
            local client = Client:new({ api_key = "k", base_url = "ftp://example.com", model = "m" })
            local status, err = client:create_response({}, { stream = true }, function() end)
            luassert.is_nil(status)
            luassert.are.equal("llm_invalid_url", err.code)
            luassert.are.equal(0, #fake.requests)
        end)

        it("list_models 发送 GET /models 并解析列表、拒绝超限响应体", function()
            local fake = FakeHttp.new({
                status = 200,
                chunks = {
                    cjson.encode({
                        object = "list",
                        data = {
                            { id = "zeta", display_name = "Zeta", context_length = 256000, vision = true },
                            { id = "alpha" },
                            { id = "alpha" },
                            { id = "   " },
                        },
                    }),
                },
            })
            load_client(fake:as_transport())
            local Adapter = require("agent.llm.adapters.openai_responses")
            local models, err = Adapter.list_models({
                api_key = "secret-key",
                base_url = "https://api.example.com/v1/",
            }, 500)
            luassert.is_nil(err)
            luassert.are.equal("GET", fake.requests[1].method)
            luassert.are.equal("/v1/models", fake.requests[1].path)
            luassert.are.equal("Bearer secret-key", fake.requests[1].headers.Authorization)
            luassert.are.same({
                { id = "alpha", name = "alpha", context_window = 0,      image_input = false, web_search = false },
                { id = "zeta",  name = "Zeta",  context_window = 256000, image_input = true,  web_search = false },
            }, models)

            local huge = FakeHttp.new({
                status = 200,
                chunks = { string.rep("a", 2 * 1024 * 1024 + 10) },
            })
            load_client(huge:as_transport())
            Adapter = require("agent.llm.adapters.openai_responses")
            local oversized, oversized_err = Adapter.list_models({
                api_key = "secret-key",
                base_url = "https://api.example.com/v1",
            }, 500)
            luassert.is_nil(oversized)
            luassert.are.equal("llm_models_too_large", oversized_err.code)
            luassert.is_true(huge.closed)
        end)
    end)

    describe("HTTP 请求主动取消", function()
        it("流读取停滞时取消并与超时并发，只释放一次", function()
            local request = require("agent.llm.base").Request:new()
            local closes = 0
            local stream = setmetatable({
                status = 200,
                close = function() closes = closes + 1 end,
            }, {
                __call = function()
                    coroutine.yield("reading")
                    return nil
                end,
            })
            load_client({ request_stream = function() return stream end })
            local client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            local result
            local reader = coroutine.create(function()
                result = table.pack(client:create_response({}, { stream = true }, function() end, request))
            end)
            luassert.are.same({ true, "reading" }, { coroutine.resume(reader) })
            luassert.is_true(request:cancel())
            luassert.is_true(request:cancel())
            timers[1]()
            luassert.is_true(coroutine.resume(reader))
            luassert.is_nil(result[1])
            luassert.are.equal("llm_cancelled", result[2].code)
            luassert.are.equal(1, closes)
            luassert.is_nil(request.stream)
        end)

        it("响应头等待期间先标记取消，流创建后立即释放", function()
            local request = require("agent.llm.base").Request:new()
            local closes, reads = 0, 0
            local stream = setmetatable({
                status = 200,
                close = function() closes = closes + 1 end,
            }, {
                __call = function()
                    reads = reads + 1
                    return nil
                end,
            })
            load_client({
                request_stream = function()
                    request:cancel()
                    return stream
                end,
            })
            local client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            local status, err = client:create_response({}, { stream = true }, function() end, request)
            luassert.is_nil(status)
            luassert.are.equal("llm_cancelled", err.code)
            luassert.are.equal(1, closes)
            luassert.are.equal(0, reads)
            luassert.is_nil(request.stream)
        end)

        it("请求开始前取消不建立网络连接", function()
            local request = require("agent.llm.base").Request:new()
            request:cancel()
            local client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            local status, err = client:create_response({}, { stream = true }, function() end, request)
            luassert.is_nil(status)
            luassert.are.equal("llm_cancelled", err.code)
            luassert.are.equal(0, #timers)
        end)

        it("传输层在 TCP 建连与响应头等待期间支持立即取消，并共享单一截止时间预算", function()
            local closed_fds, shutdown_fds, forked, slept_ticks = {}, {}, {}, {}
            local now_t = 100
            local sleeping_co
            local transport_scope = Scope.new({
                ["agent.llm.openai.transport"] = false,
                ["skynet.socket"] = {
                    open = function()
                        coroutine.yield("opening")
                        return 77
                    end,
                    close = function(fd) closed_fds[#closed_fds + 1] = fd end,
                    shutdown = function(fd) shutdown_fds[#shutdown_fds + 1] = fd end,
                },
                ["http.sockethelper"] = {
                    readfunc = function() return function() end end,
                    writefunc = function() return function() end end,
                    readall = function() return "" end,
                },
                ["http.internal"] = {
                    request = function()
                        coroutine.yield("headers")
                        return 200, "", {}
                    end,
                    response_stream = function() return { status = 200 } end,
                },
                skynet = {
                    now = function() return now_t end,
                    fork = function(fn)
                        local co = coroutine.create(fn)
                        forked[#forked + 1] = co
                        coroutine.resume(co)
                    end,
                    sleep = function(ticks)
                        slept_ticks[#slept_ticks + 1] = ticks
                        sleeping_co = coroutine.running()
                        coroutine.yield("sleeping")
                    end,
                    wakeup = function(co)
                        if co == sleeping_co then
                            sleeping_co = nil
                            coroutine.resume(co)
                        end
                    end,
                    timeout = function(ticks, fn)
                        slept_ticks[#slept_ticks + 1] = ticks
                        timers[#timers + 1] = fn
                    end,
                },
            })
            local Transport = require("agent.llm.openai.transport")
            local parsed = assert(url.parse("http://127.0.0.1:8080/responses"))

            -- 1. TCP 建连期间立即取消，延迟返回的 fd 自动关闭。
            local req1 = require("agent.llm.base").Request:new()
            local res_ok, res_err
            local runner1 = coroutine.create(function()
                res_ok, res_err = pcall(Transport.request_stream, parsed, "POST", "/responses", {}, "{}", 500, req1)
            end)
            luassert.are.same({ true, "sleeping" }, { coroutine.resume(runner1) })
            luassert.is_true(req1:cancel())
            luassert.is_false(res_ok)
            luassert.are.equal("cancelled", res_err)
            -- 迟到的 socket.open 完成时自动关闭 fd=77。
            luassert.is_true(coroutine.resume(forked[1]))
            luassert.are.same({ 77 }, closed_fds)

            -- 2. 响应头等待期间取消触发 socket.shutdown 并按剩余预算计时。
            closed_fds, shutdown_fds, forked, slept_ticks, timers = {}, {}, {}, {}, {}
            local req2 = require("agent.llm.base").Request:new()
            local runner2 = coroutine.create(function()
                res_ok, res_err = pcall(Transport.request_stream, parsed, "POST", "/responses", {}, "{}", 500, req2)
            end)
            luassert.are.same({ true, "sleeping" }, { coroutine.resume(runner2) })
            now_t = 350 -- 建连耗时 250 ticks，剩余预算应为 150 ticks（非整段 400）。
            luassert.is_true(coroutine.resume(forked[1]))
            luassert.are.equal(150, slept_ticks[#slept_ticks])
            luassert.is_true(req2:cancel())
            luassert.are.same({ 77 }, shutdown_fds)
            luassert.is_true(coroutine.resume(runner2))
            luassert.is_false(res_ok)
            luassert.are.same({ 77 }, closed_fds)

            transport_scope:restore()
        end)
    end)
end)
