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

    local function load_client(httpc_mock)
        if scope then scope:restore() end
        timers = {}
        now_ticks = 0
        scope = Scope.new({
            ["agent.llm.openai.client"] = false,
            ["http.httpc"] = httpc_mock or {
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
        end)

        it("拒绝无效 URL", function()
            local parsed, err = url.parse("ftp://example.com")
            luassert.is_nil(parsed)
            luassert.matches("不支持的协议", assert(err))

            parsed, err = url.parse("https://::1/responses")
            luassert.is_nil(parsed)
            luassert.matches("IPv6", assert(err))
        end)

        it("按 RFC 3986 规则转义", function()
            luassert.are.equal("a%20b%2F%E4%BD%A0", url.escape("a b/你"))
            luassert.are.equal("AZaz09-_.~", url.escape("AZaz09-_.~"))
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

        it("读取错误抛出结构化错误", function()
            local parser = sse.Parser:new(function() end)
            local ok, err = pcall(parser.feed, parser, nil, "read failed")
            luassert.is_false(ok)
            luassert.is_true(Run.is_error(err))
            luassert.are.equal("llm_sse_read_failed", err.code)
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
            load_client(fake:as_httpc())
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
            load_client(fake:as_httpc())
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

        it("L-049: 主模型与权限模型交错发起请求时各自独立设置 httpc.timeout 且互不干扰", function()
            local captured_timeouts = {}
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
            local httpc_mock = {}
            httpc_mock.request_stream = function()
                index = index + 1
                -- 模拟 Skynet connect() 在首次让出前按值捕获 httpc.timeout。
                captured_timeouts[index] = httpc_mock.timeout
                coroutine.yield("connecting-" .. index)
                return streams[index]
            end
            load_client(httpc_mock)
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
            luassert.are.same({ 12000, 3000 }, captured_timeouts)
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

        it("响应正常结束后的超时回调不再关闭流", function()
            local closes = 0
            local stream = setmetatable({
                status = 200,
                close = function() closes = closes + 1 end,
            }, {
                __call = function(current)
                    current:close()
                    return nil
                end,
            })
            load_client({ request_stream = function() return stream end })
            local client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            luassert.are.equal(200, client:create_response({}, { stream = true }, function() end))
            timers[1]()
            luassert.are.equal(1, closes)
        end)

        it("非 200 响应收集并解码错误体，流读取或回调异常时关闭流", function()
            local fake_err = FakeHttp.new({
                status = 429,
                chunks = { cjson.encode({ error = { code = "rate_limit_exceeded", message = "too many" } }) },
            })
            load_client(fake_err:as_httpc())
            local client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            local status, body = client:create_response({}, { stream = true }, function() end)
            luassert.are.equal(429, status)
            luassert.are.equal("rate_limit_exceeded", body.error.code)
            luassert.is_true(fake_err.closed)

            local fake_read_err = FakeHttp.new({ read_error = "stream failed" })
            load_client(fake_read_err:as_httpc())
            client = Client:new({ api_key = "k", base_url = "https://llm.example.com", model = "m" })
            local s, err = client:create_response({}, { stream = true }, function() end)
            luassert.is_nil(s)
            luassert.are.equal("llm_http_read_failed", err.code)
            luassert.is_true(fake_read_err.closed)
        end)

        it("拒绝非 HTTP/HTTPS URL", function()
            local fake = FakeHttp.new({})
            load_client(fake:as_httpc())
            local client = Client:new({ api_key = "k", base_url = "ftp://example.com", model = "m" })
            local status, err = client:create_response({}, { stream = true }, function() end)
            luassert.is_nil(status)
            luassert.are.equal("llm_invalid_url", err.code)
            luassert.are.equal(0, #fake.requests)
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
    end)
end)
