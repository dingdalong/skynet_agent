---@type luassert
---@diagnostic disable-next-line: assign-type-mismatch
local luassert = assert

local FakeLlm = require("tests.support.fake_llm")
local Agent
local templates = { base = "保持简洁", tools = "工具", permissions = "权限", permission_judge = "判断" }
local fake_llm
local scope

local function no_text_delta()
end

before_each(function()
    fake_llm, scope = FakeLlm.new({ ["agent.agent"] = false })
    Agent = require("agent.agent")
end)

after_each(function() scope:restore() end)

describe("agent", function()
    it("延迟创建 LLM 客户端并发送 system 消息和首轮用户消息", function()
        local deltas = {}
        fake_llm.response_handler = function(_, _, on_text_delta)
            on_text_delta("你")
            on_text_delta("好")
            return "你好"
        end
        local llm_config = {
            api_key = "secret",
            base_url = "https://api.deepseek.com",
            model = "deepseek-flash",
            context_window = 128000,
        }
        local agent = Agent:new(llm_config, templates)

        luassert.are.equal(Agent, getmetatable(agent))
        luassert.are.equal(0, #fake_llm.new_configs)

        local text, err = agent:chat("介绍自己", function(delta)
            deltas[#deltas + 1] = delta
        end)

        luassert.is_nil(err)
        luassert.are.equal("你好", text)
        luassert.are.same({ "你", "好" }, deltas)
        luassert.are.equal(1, #fake_llm.new_configs)
        luassert.are.equal("secret", fake_llm.new_configs[1].api_key)
        luassert.are.same({
            { role = "system", content = "保持简洁" },
            { role = "user", content = "介绍自己" },
        }, fake_llm.requests[1].input)
        luassert.are.same({
            { role = "system", content = "保持简洁", source = "app" },
            { role = "user", content = "介绍自己", source = "user" },
            { role = "assistant", content = "你好", source = "model" },
        }, agent.messages)
    end)

    it("连续对话携带完整的本地历史", function()
        fake_llm.response_handler = function()
            return "回答" .. tostring(#fake_llm.requests)
        end
        local agent = Agent:new({
            api_key = "secret",
            base_url = "https://api.deepseek.com",
            model = "deepseek-flash",
            context_window = 128000,
        }, templates)

        local first_text, first_error = agent:chat("第一问", no_text_delta)
        luassert.is_nil(first_error)
        luassert.are.equal("回答1", first_text)

        local second_text, second_error = agent:chat("第二问", no_text_delta)
        luassert.is_nil(second_error)
        luassert.are.equal("回答2", second_text)

        luassert.are.equal(1, #fake_llm.new_configs)
        luassert.are.same({
            { role = "system", content = "保持简洁" },
            { role = "user", content = "第一问" },
            { role = "assistant", content = "回答1" },
            { role = "user", content = "第二问" },
        }, fake_llm.requests[2].input)
    end)

    it("切换 LLM 配置后重建客户端并保留历史", function()
        fake_llm.response_handler = function()
            return "回答" .. tostring(#fake_llm.requests)
        end
        local agent = Agent:new({
            api_key = "first-secret",
            base_url = "https://first.example.com",
            model = "first-model",
            context_window = 128000,
        }, templates)
        local first_text, first_error = agent:chat("第一问", no_text_delta)
        luassert.is_nil(first_error)
        luassert.are.equal("回答1", first_text)

        local next_config = {
            api_key = "second-secret",
            base_url = "https://second.example.com",
            model = "second-model",
            context_window = 128000,
        }
        agent:set_llm(next_config)
        next_config.model = "mutated-model"

        luassert.are.equal(1, #fake_llm.new_configs)
        local second_text, second_error = agent:chat("第二问", no_text_delta)
        luassert.is_nil(second_error)
        luassert.are.equal("回答2", second_text)
        luassert.are.equal(2, #fake_llm.new_configs)
        luassert.are.equal("second-secret", fake_llm.new_configs[2].api_key)
        luassert.are.equal("second-model", fake_llm.new_configs[2].model)
        luassert.are.same({
            { role = "system", content = "保持简洁" },
            { role = "user", content = "第一问" },
            { role = "assistant", content = "回答1" },
            { role = "user", content = "第二问" },
        }, fake_llm.requests[2].input)
    end)

    it("客户端创建失败时保留历史并允许重试", function()
        fake_llm.new_error = "无效配置"
        fake_llm.response_handler = function()
            return "重试成功"
        end
        local agent = Agent:new({
            api_key = "secret",
            base_url = "https://api.deepseek.com",
            model = "deepseek-flash",
            context_window = 128000,
        }, templates)

        local text, err = agent:chat("第一问", no_text_delta)
        luassert.is_nil(text)
        luassert.are.equal("llm_invalid_config", err.code)
        luassert.matches("创建 LLM 客户端失败", tostring(err))
        luassert.are.same({
            { role = "system", content = "保持简洁", source = "app" },
        }, agent.messages)

        fake_llm.new_error = nil
        text, err = agent:chat("第一问", no_text_delta)
        luassert.is_nil(err)
        luassert.are.equal("重试成功", text)
        luassert.are.same({
            { role = "system", content = "保持简洁", source = "app" },
            { role = "user", content = "第一问", source = "user" },
            { role = "assistant", content = "重试成功", source = "model" },
        }, agent.messages)
    end)

    it("流式请求失败时整轮回滚并允许原样重试", function()
        fake_llm.response_handler = function()
            return nil, "网络错误"
        end
        local agent = Agent:new({
            api_key = "secret",
            base_url = "https://api.deepseek.com",
            model = "deepseek-flash",
            context_window = 128000,
        }, templates)

        local text, err = agent:chat("第一问", no_text_delta)
        luassert.is_nil(text)
        luassert.matches("网络错误", tostring(assert(err)))
        luassert.are.same({
            { role = "system", content = "保持简洁", source = "app" },
        }, agent.messages)

        fake_llm.response_handler = function()
            return "重试成功"
        end
        text, err = agent:chat("第一问", no_text_delta)
        luassert.is_nil(err)
        luassert.are.equal("重试成功", text)
        luassert.are.same({
            { role = "system", content = "保持简洁", source = "app" },
            { role = "user", content = "第一问", source = "user" },
            { role = "assistant", content = "重试成功", source = "model" },
        }, agent.messages)
    end)

    it("轮开始压缩落盘后后续主请求失败，保留压缩结果不回滚并允许原样重试", function()
        local full_templates = {
            base = "保持简洁",
            compaction = "请总结对话历史。",
        }
        local valid_summary = table.concat({
            "## 用户目标与要求",
            "完成配置迁移",
            "## 进度（已完成／进行中／卡住）",
            "已完成第一轮检查",
            "## 下一步",
            "执行后续验证",
        }, "\n")
        local call_index = 0
        fake_llm.response_handler = function()
            call_index = call_index + 1
            if call_index == 1 then
                return "第一轮回答"
            elseif call_index == 2 then
                return valid_summary
            elseif call_index == 3 then
                return nil, "网络错误"
            end
            return "重试成功"
        end
        local agent = Agent:new({
            api_key = "secret",
            base_url = "https://api.deepseek.com",
            model = "deepseek-flash",
            context_window = 200,
        }, full_templates)

        luassert.are.equal("第一轮回答", agent:chat(string.rep("历史上下文", 60), no_text_delta))
        local text, err = agent:chat("第二问", no_text_delta)
        luassert.is_nil(text)
        luassert.matches("网络错误", tostring(assert(err)))

        local has_summary, has_second = false, false
        for _, item in ipairs(agent.messages) do
            if item.source == "compaction" then has_summary = true end
            if item.source == "user" and item.content == "第二问" then has_second = true end
        end
        luassert.is_true(has_summary)
        luassert.is_false(has_second)

        text, err = agent:chat("第二问", no_text_delta)
        luassert.is_nil(err)
        luassert.are.equal("重试成功", text)
        local second_count = 0
        for _, item in ipairs(agent.messages) do
            if item.source == "user" and item.content == "第二问" then second_count = second_count + 1 end
        end
        luassert.are.equal(1, second_count)
    end)

    it("最后一个增量后取消也不会提交模型历史，并允许下一轮发送", function()
        local request = require("agent.run"):new()
        fake_llm.response_handler = function(_, _, on_text_delta)
            on_text_delta("未完成回答")
            request.cancelled = true
            return "完整但已取消的回答"
        end
        local agent = Agent:new({ context_window = 128000 }, templates)
        local text, err = agent:chat("取消这一轮", no_text_delta, request)
        luassert.is_nil(text)
        luassert.are.equal("llm_cancelled", err.code)
        luassert.are.same({ { role = "system", content = "保持简洁", source = "app" } }, agent.messages)

        fake_llm.response_handler = function() return "下一轮成功" end
        text, err = agent:chat("新问题", no_text_delta)
        luassert.is_nil(err)
        luassert.are.equal("下一轮成功", text)
        luassert.are.equal(3, #agent.messages)
        luassert.are.equal("新问题", agent.messages[2].content)
    end)

    it("无效构造参数和调用参数返回明确错误", function()
        local ok, err = pcall(Agent.new, Agent, "invalid", templates)
        luassert.is_false(ok)
        luassert.matches("LLM 配置必须是 table", tostring(err))

        ok, err = pcall(Agent.new, Agent, {}, templates)
        luassert.is_false(ok)
        luassert.matches("context_window", tostring(err))

        ok, err = pcall(Agent.new, Agent, { context_window = 128000 }, "")
        luassert.is_false(ok)
        luassert.matches("提示词", tostring(err))

        local agent = Agent:new({
            api_key = "secret",
            base_url = "https://api.deepseek.com",
            model = "deepseek-flash",
            context_window = 128000,
        }, templates)
        ok, err = pcall(agent.set_llm, agent, "invalid")
        luassert.is_false(ok)
        luassert.matches("LLM 配置必须是 table", tostring(err))

        ok, err = pcall(agent.set_llm, agent, { model = "missing-window" })
        luassert.is_false(ok)
        luassert.matches("context_window", tostring(err))

        ok, err = pcall(agent.chat, agent, "", no_text_delta)
        luassert.is_false(ok)
        luassert.matches("用户消息不能为空", tostring(err))

        ok, err = pcall(agent.chat, agent, "问题", nil)
        luassert.is_false(ok)
        luassert.matches("文本回调必须是函数", tostring(err))
    end)

    it("主对话按配置经适配器传递 reasoning.effort，空值不传，仅调思考深度保留输入 token 基线", function()
        fake_llm.response_handler = function()
            return "回复", nil, { usage = { input_tokens = 1234 } }
        end
        local agent = Agent:new({
            api_mode = "openai_responses",
            api_key = "secret",
            base_url = "https://api.example.com",
            model = "reasoning-model",
            context_window = 128000,
            reasoning_effort = "high",
        }, templates)

        local run1 = require("agent.run"):new()
        luassert.are.equal("回复", agent:chat("第一问", no_text_delta, run1))
        luassert.are.same({ effort = "high" }, fake_llm.requests[1].options.reasoning)
        luassert.is_nil(fake_llm.requests[1].options.reasoning_effort)
        luassert.are.equal(1234, agent.last_input_tokens)
        luassert.is_true(run1.context_tokens >= 1234)

        -- 仅切换同模型的思考深度：保留 last_input_tokens 并在下一次请求生效。
        agent:set_llm({
            api_mode = "openai_responses",
            api_key = "secret",
            base_url = "https://api.example.com",
            model = "reasoning-model",
            context_window = 128000,
            reasoning_effort = "max",
        })
        luassert.are.equal(1234, agent.last_input_tokens)
        luassert.are.equal("回复", agent:chat("第二问", no_text_delta))
        luassert.are.same({ effort = "max" }, fake_llm.requests[2].options.reasoning)
        luassert.is_nil(fake_llm.requests[2].options.reasoning_effort)

        -- 切换到不支持思考深度的模型：清空 last_input_tokens 且请求不附带 reasoning 字段。
        agent:set_llm({
            api_mode = "openai_responses",
            api_key = "secret",
            base_url = "https://api.example.com",
            model = "plain-model",
            context_window = 64000,
            reasoning_effort = "",
        })
        luassert.is_nil(agent.last_input_tokens)
        luassert.are.equal("回复", agent:chat("第三问", no_text_delta))
        luassert.is_nil(fake_llm.requests[3].options.reasoning)
        luassert.is_nil(fake_llm.requests[3].options.reasoning_effort)
    end)
end)
