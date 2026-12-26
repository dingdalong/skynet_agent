local class = require("class")
local Scope = require("testkit.modules")
local TestConfig = require("tests.support.test_config")

local FakeLlm = {}

---@param overrides table?
---@return table, table
function FakeLlm.new(overrides)
    overrides = table.copy(overrides or {})
    overrides["agent.llm.base"] = false
    overrides["agent.llm.registry"] = false
    overrides["agent.llm.adapters.openai_responses"] = false
    if overrides["etc.cfg"] == nil then
        overrides["etc.cfg"] = TestConfig.build()
    end
    if overrides["skynet.crypt"] == nil then
        overrides["skynet.crypt"] = TestConfig.crypt("fl")
    end
    if overrides["skynet.queue"] == nil then
        overrides["skynet.queue"] = TestConfig.queue()
    end
    if overrides["agent.llm.limiter"] == nil then
        overrides["agent.llm.limiter"] = {
            acquire = function()
                return setmetatable({ released = false }, {
                    __index = {
                        release = function(self) self.released = true end,
                    },
                    __close = function(self) self:release() end,
                }), nil
            end,
            release = function() end,
            cancel = function() end,
            set_limit = function() return true end,
        }
    end
    overrides.log = { info = function() end, failure = function() end }
    if overrides.skynet == nil then
        overrides.skynet = {
            fork = function(fn) fn() end,
            wait = function() end,
            wakeup = function() end,
        }
    end

    local fake = { new_configs = {}, requests = {}, new_error = nil, response_handler = nil }
    local MockClient = class()

    function MockClient:ctor(config)
        if fake.new_error then error(fake.new_error, 0) end
        fake.new_configs[#fake.new_configs + 1] = table.deep_copy(config)
        self.client_index = #fake.new_configs
        self.config = table.deep_copy(config)
        self.current_request = nil
    end

    function MockClient:create_response(input, options, on_event)
        fake.requests[#fake.requests + 1] = { client = self, input = input, options = options }
        local streamed = false
        local text, err, response = fake.response_handler(self, input, function(delta)
            streamed = true
            on_event({ type = "response.output_text.delta", delta = delta })
        end, options)
        if text == nil then
            if type(err) == "table" then
                return err.status or 400, { error = { code = err.code, message = err.message or "error" } }
            end
            return 400, { error = { message = err } }
        end
        if not streamed and text ~= "" then on_event({ type = "response.output_text.delta", delta = text }) end
        on_event({ type = "response.completed", response = response or {} })
        return 200
    end

    overrides["agent.llm.openai.client"] = MockClient
    local scope = Scope.new(overrides)
    return fake, scope
end

return FakeLlm
