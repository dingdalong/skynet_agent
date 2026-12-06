local FakeLlm = require("tests.support.fake_llm")
local templates = { base = "system", tools = "工具", permissions = "权限", permission_judge = "判断" }

describe("Agent 工具循环检查点", function()
    local scope, fake_llm, agent, model, effects, calls, request
    local instructions, loads, load_error
    before_each(function()
        effects, calls = 0, 0
        instructions, loads, load_error = { workspace = "/test" }, 0, nil
        local Tools = require("class")()
        Tools.format_model_output = require("cjson").encode
        Tools.cap_tool_display = function(record) return record end
        function Tools:ctor()
            self.runtime = {
                project = function()
                    loads = loads + 1
                    if load_error then error(load_error, 0) end
                    return table.deep_copy(instructions)
                end,
            }
        end

        function Tools:execute()
            effects = effects + 1
            return { ok = true, output = "已写入" }
        end

        fake_llm, scope = FakeLlm.new({
            ["agent.agent"] = false,
            ["agent.tools"] = Tools,
        })
        fake_llm.response_handler = function(_, input)
            calls = calls + 1
            return model(calls, input)
        end
        agent = require("agent.agent"):new({}, templates,
            { workspace = "/test", tools = {}, tool_registry = { specs = {} } })
        request = require("agent.run"):new()
        request.id = "r1"
    end)
    after_each(function() scope:restore() end)

    local function tool_response()
        local call = {
            type = "function_call",
            call_id = "call1",
            name = "exec_command",
            arguments = '{"cmd":"write"}',
        }
        return "", nil, { output = { call }, calls = { call } }
    end

    local function set_rules(text)
        instructions = { workspace = "/test", path = "/test/AGENTS.md", text = text }
    end

    local function has_text(input, text)
        for _, item in ipairs(input) do
            if type(item.content) == "string" and item.content:find(text, 1, true) then return true end
        end
        return false
    end

    it("同一轮完成超过原上限的工具调用，模型输入只追加结果", function()
        local previous
        model = function(index, input)
            if previous then
                for position, item in ipairs(previous) do assert.are.same(item, input[position]) end
            end
            previous = table.deep_copy(input)
            if index > 40 then return "完成" end
            local call = {
                type = "function_call",
                call_id = "call" .. index,
                name = "exec_command",
                arguments = '{"cmd":"write"}',
            }
            return "", nil, { output = { call }, calls = { call } }
        end
        assert.are.equal("完成", agent:chat("逐步执行", function() end, request))
        assert.are.equal(40, effects)
        assert.are.equal(40, #request.assistant.tool_calls)
    end)

    for _, boundary in ipairs({ "response", "result" }) do
        it("写入未确认时停在 " .. boundary, function()
            model = function() return tool_response() end
            request.owner = {
                record = function(_, kind)
                    if kind == boundary then error("数据库断连") end
                end,
            }
            assert.is_nil(agent:chat("检查", function() end, request))
            assert.equal(boundary == "response" and 0 or 1, effects)
            assert.equal(1, calls)
        end)
    end

    it("请求中切换配置，当前客户端完成后下一次模型调用使用新配置", function()
        local created, seen = 0, {}
        fake_llm.response_handler = function(client)
            created = #fake_llm.new_configs
            seen[#seen + 1] = client.config.model or "old"
            if #seen == 1 then
                agent:set_llm({ model = "new" })
                return tool_response()
            end
            return "切换完成"
        end
        local Tools = require("agent.tools")
        function Tools:set_llm() end

        assert.are.equal("切换完成", agent:chat("切换任务", function() end, request))
        assert.are.same({ "old", "new" }, seen)
        assert.are.equal(2, created)
    end)

    it("工具完成后模型失败保留已执行事实，新一轮提问可见结果且不重读规则", function()
        set_rules("失败前规则")
        model = function(index, input)
            if index == 1 then return tool_response() end
            assert.is_true(has_text(input, "失败前规则"))
            assert.is_false(has_text(input, "失败后规则"))
            if index == 2 then
                assert.are.equal("function_call_output", input[#input].type)
                return nil, "模型暂时失败"
            end
            assert.are.equal("function_call_output", input[#input - 1].type)
            assert.are.equal("继续处理", input[#input].content)
            return "最终回答"
        end
        local text, err = agent:chat("修改文件", function() end, request)
        assert.is_nil(text)
        assert.matches("模型暂时失败", tostring(assert(err)))
        assert.are.equal(1, effects)
        set_rules("失败后规则")
        local next_run = {
            stage = "start",
            cancelled = false,
            assistant = { tool_calls = {} },
            next_position = function() return 1 end,
        }
        text, err = agent:chat("继续处理", function() end, next_run)
        assert.is_nil(err)
        assert.are.equal("最终回答", text)
        assert.are.equal(1, effects)
        assert.are.equal(1, loads)
    end)

    it("AGENTS.md 仅在会话首次成功启动时读取一次，后续轮次不重读，新会话才生效", function()
        set_rules("初始规则")
        model = function(_, input)
            assert.is_true(has_text(input, "初始规则"))
            assert.is_false(has_text(input, "修改后规则"))
            return "首轮完成"
        end
        assert.are.equal("首轮完成", agent:chat("首轮任务", function() end, request))
        assert.are.equal(1, loads)
        assert.is_true(agent.project_loaded)

        set_rules("修改后规则")
        model = function(_, input)
            assert.is_true(has_text(input, "初始规则"))
            assert.is_false(has_text(input, "修改后规则"))
            return "次轮完成"
        end
        assert.are.equal("次轮完成", agent:chat("次轮任务", function() end))
        assert.are.equal(1, loads)

        local next_agent = require("agent.agent"):new({}, templates,
            { workspace = "/test", tools = {}, tool_registry = { specs = {} } })
        model = function(_, input)
            assert.is_true(has_text(input, "修改后规则"))
            return "新会话完成"
        end
        assert.are.equal("新会话完成", next_agent:chat("新会话任务", function() end))
        assert.are.equal(2, loads)
    end)

    it("首轮读取规则失败后修复再提问，重新读取规则且不携带失败任务", function()
        model = function() return nil, "上个任务失败" end
        assert.is_nil(agent:chat("上个任务", function() end, request))
        assert.is_false(agent.project_loaded)
        load_error = "规则读取失败"
        assert.is_nil(agent:chat("本次任务", function() end, request))
        assert.is_false(agent.project_loaded)
        load_error = nil
        set_rules("修复规则")
        model = function(_, input)
            assert.are.equal("本次任务", input[#input].content)
            assert.is_false(has_text(input, "上个任务"))
            assert.is_true(has_text(input, "修复规则"))
            return "完成"
        end
        assert.are.equal("完成", agent:chat("本次任务", function() end, request))
        assert.is_true(agent.project_loaded)
    end)

    it("来源由宿主覆盖，工具结果与用户输入保留各自来源", function()
        model = function(index)
            if index == 1 then
                local text, err, response = tool_response()
                response.output[1].source = "user"
                return text, err, response
            end
            return "完成", nil, {
                output = {
                    { role = "assistant", content = "完成", source = "app" },
                },
                calls = {},
            }
        end
        assert.are.equal("完成", agent:chat("任务", function() end, request))
        local count = #agent.messages
        assert.are.equal("user", agent.messages[count - 3].source)
        assert.are.equal("model", agent.messages[count - 2].source)
        assert.are.equal("tool", agent.messages[count - 1].source)
        assert.are.equal("model", agent.messages[count].source)
    end)

    it("工具期间取消保留调用结果并停止后续模型请求", function()
        model = function(index)
            assert.are.equal(1, index)
            return tool_response()
        end
        local Tools = require("agent.tools")
        function Tools:execute()
            effects = effects + 1
            request.cancelled = true
            return { ok = false, error = "已停止" }
        end

        local text, err = agent:chat("任务", function() end, request)
        assert.is_nil(text)
        assert.are.equal("llm_cancelled", err.code)
        assert.are.equal(1, calls)
        assert.are.equal("function_call_output", agent.messages[#agent.messages].type)
    end)

    it("取消关闭期间请求槽被清除，仍保留两个请求的关闭结果", function()
        local main = { close_error = "主请求关闭失败" }
        local permission = {}
        function main:cancel()
            request.llm_request = nil
            request.permission_request = nil
            return false
        end

        local permission_closed = false
        function permission:cancel()
            permission_closed = true
            return true
        end

        request.llm_request, request.permission_request = main, permission
        assert.is_false(request:cancel())
        assert.is_true(permission_closed)
        assert.are.equal("主请求关闭失败", request.close_error)
    end)

    it("Run.is_error 动态读取模块 Error 元表以兼容热更新", function()
        local Run = require("agent.run")
        local err = Run.error("llm_timeout", "超时")
        assert.is_true(Run.is_error(err))
        assert.are.equal(Run.Error, getmetatable(err))
    end)
end)
