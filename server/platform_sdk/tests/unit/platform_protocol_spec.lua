local hash = require("helper.hash")
local cjson = require("cjson")
local enum = require("enum")
local pb = require("pb")
local protobuf = require("helper.protobuf")
local protoc = require("protoc")
local protocol = require("testkit.wire_protocol"):new()

local AGENT_PROTO_DIR = "../../common/proto"
local PROTOCOL_VECTORS_PATH = "../../common/proto/testdata/protocol_vectors.json"

---@param value string
---@return string
local function decode_hex(value)
    return (value:gsub("%x%x", function(byte)
        return string.char(tonumber(byte, 16))
    end))
end

---@return table
local function load_protocol_vectors()
    local file = assert(io.open(PROTOCOL_VECTORS_PATH, "rb"))
    local content = assert(file:read("*a"))
    file:close()
    return cjson.decode(content)
end

---@param type_name string
---@param data table
---@param expected table
local function assert_round_trip(type_name, data, expected)
    local encoded = protobuf.encode(type_name, data)
    local decoded = protobuf.decode(type_name, encoded)
    assert.same(expected, decoded)
end

describe("客户端包二进制响应", function()
    it("保留零和非 UTF-8 字节", function()
        pb.clear()
        protoc.reload()
        assert.is_true(protobuf.load(AGENT_PROTO_DIR))
        protocol:init()
        local frame = decode_hex(load_protocol_vectors().frames.client_package_bytes)
        local id, name, payload = protocol:decode_msg(frame)
        assert.are.equal(7, id)
        assert.are.equal("AppCenterClientPackageFileRes", name)
        assert.are.equal(string.char(0, 255, 0, 65), payload.data)
        assert.are.equal(4, payload.size)
    end)
end)

describe("平台 protobuf 与公共帧协议", function()
    before_each(function()
        pb.clear()
        protoc.reload()
    end)

    it("从统一入口加载共享协议并注册消息名与哈希", function()
        assert.is_true(protobuf.load(AGENT_PROTO_DIR))
        protocol:init()

        assert_round_trip("skynet.agent.v1.UserManagementSelfReq", {}, {})
        assert_round_trip("skynet.agent.v1.AgentChatReq", {
            session_id = "session-1",
            text = "你好",
            model_id = "",
            project_id = "",
            cloud_project = "",
            attachment_paths = {},
            reasoning_effort = "high",
        }, {
            session_id = "session-1",
            text = "你好",
            model_id = "",
            project_id = "",
            cloud_project = "",
            attachment_paths = {},
            reasoning_effort = "high",
        })

        local self_hash = hash.fnv1a32("skynet.agent.v1.UserManagementSelfReq")
        assert.are.equal("skynet.agent.v1.UserManagementSelfReq", protocol.hash_to_entry[self_hash].full_name)
        assert.are.equal(
            "skynet.agent.v1.UserManagementSelfReq",
            protocol.short_name_to_entry.UserManagementSelfReq.full_name
        )
        local statuses = {}
        for name, value in pb.fields("skynet.agent.v1.MessageStatus") do
            statuses[name:match("^MESSAGE_STATUS_(.+)$"):lower()] = value
        end
        assert.same(statuses, enum.message_status)
    end)

    it("编码和解码含应用 ID 的二进制消息头", function()
        assert.is_true(protobuf.load(AGENT_PROTO_DIR))
        protocol:init()

        local frame = protocol:encode_msg(42, "AgentChatReq", {
            session_id = "session-1",
            text = "你好",
            model_id = "",
            project_id = "",
            cloud_project = "",
        })
        local kind, message_id, app, body = require("network.frame").unpack(frame)
        local type_hash = string.unpack(">I4", body)
        assert.are.equal("agent", app)
        assert.are.equal(1, kind)
        assert.are.equal(42, message_id)
        assert.are.equal(hash.fnv1a32("skynet.agent.v1.AgentChatReq"), type_hash)

        local decoded_id, name, args = protocol:decode_msg(frame)
        assert.are.equal(42, decoded_id)
        assert.are.equal("AgentChatReq", name)
        assert.same({
            session_id = "session-1",
            text = "你好",
            model_id = "",
            project_id = "",
            cloud_project = "",
            attachment_paths = {},
            reasoning_effort = "",
        }, args)
    end)

    it("与客户端共享完整二进制帧向量", function()
        assert.is_true(protobuf.load(AGENT_PROTO_DIR))
        protocol:init()
        local vectors = load_protocol_vectors()
        assert.are.equal(hash.fnv1a32("skynet.agent.v1.AgentChatReq"), vectors.hashes.chat_req)

        local expectations = {
            chat_request = "AgentChatReq",
            chat_first_request = "AgentChatReq",
            message_accepted = "AgentChatRes",
            message_streaming = "AgentMessageDeltaNtf",
            message_completed = "AgentSessionUpdatedNtf",
            message_cancelled = "AgentSessionUpdatedNtf",
            message_failed = "AgentSessionUpdatedNtf",
        }
        for key, expected in pairs(expectations) do
            local id, decoded_name, payload = protocol:decode_msg(decode_hex(vectors.frames[key]))
            assert.are.equal(expected, decoded_name)
            if expected:match("Ntf$") then assert.are.equal(0, id) end
            if key == "chat_first_request" then
                assert.are.equal("", payload.session_id)
                assert.are.equal("model-1", payload.model_id)
                assert.are.equal("demo", payload.cloud_project)
            end
            if key == "message_streaming" then assert.are.equal("你好", payload.delta) end
            if key == "message_failed" then
                assert.are.equal("上游失败", payload.chat_session.session.messages[1].error.message)
                assert.are.equal("MESSAGE_STATUS_FAILED", payload.chat_session.session.messages[1].status)
            end
        end
    end)

    it("拒绝未知类别、未知哈希和过短消息", function()
        assert.is_true(protobuf.load(AGENT_PROTO_DIR))
        protocol:init()

        local args = protobuf.encode("skynet.agent.v1.UserManagementSelfReq", {})
        local invalid = string.pack(">BI4s1", 5, 1, "user-management") .. args
        local ok, err = pcall(protocol.decode_msg, protocol, invalid)
        assert.is_false(ok)
        assert.matches("无效帧类别", tostring(err))
        local unknown = require("network.frame").pack(1, 1, "user-management", string.pack(">I4", 123) .. args)
        ok, err = pcall(protocol.decode_msg, protocol, unknown)
        assert.is_false(ok)
        assert.matches("未知 protobuf 消息哈希", tostring(err))

        ok, err = pcall(protocol.decode_msg, protocol, "\0\0")
        assert.is_false(ok)
    end)

    it("源码入口能收发平台管理、聊天和项目消息", function()
        local vectors = load_protocol_vectors().frames
        local requests = {
            UserManagementSelfReq = {},
            AgentPreferenceSetReq = { model_id = "p1/model-1", reasoning_effort = "high" },
            AgentSessionModelSetReq = { session_id = "session-1", model_id = "p1/model-1", reasoning_effort = "xhigh" },
            AgentModelProviderFetchModelsReq = {
                provider_id = "p1",
                api_mode = "openai_responses",
                base_url = "https://api.example.com/v1",
                api_key = "sk-test",
            },
            AgentToolUpdatedNtf = { session_id = "session-1", message_id = "msg-1", revision = 2, context_tokens = 42000 },
            AgentCloudProjectCreateReq = { name = "demo" },
            AgentCloudProjectCreatedNtf = { name = "demo" },
        }
        assert.is_true(protobuf.load(AGENT_PROTO_DIR))
        protocol:init()
        for _, sample in ipairs({
            { vectors.chat_request, 2, "AgentChatReq", { session_id = "session-1", text = "你好" } },
        }) do
            local frame = decode_hex(sample[1])
            local id, decoded, args = protocol:decode_msg(frame)
            assert.are.equal(sample[2], id)
            assert.are.equal(sample[3], decoded)
            for field, value in pairs(sample[4]) do assert.are.equal(value, args[field]) end
            local encoded = protocol:encode_msg(id, decoded, sample[4])
            local header_length = 6 + frame:byte(6) + 4
            assert.are.equal(frame:sub(1, header_length), encoded:sub(1, header_length))
            local _, _, round_trip = protocol:decode_msg(encoded)
            assert.same(args, round_trip)
        end
        for name, fields in pairs(requests) do
            local id = name:match("Ntf$") and 0 or 1
            local decoded_id, decoded, args = protocol:decode_msg(protocol:encode_msg(id, name, fields))
            assert.are.equal(id, decoded_id)
            assert.are.equal(name, decoded)
            for field, value in pairs(fields) do assert.are.equal(value, args[field]) end
        end
    end)

    it("network.protocol:init 冲突失败时不破坏既有映射表，builder_wire.encode_frame 拒绝错参", function()
        local Protocol = require("network.protocol")
        local Scope = require("testkit.modules")
        local codec = Protocol:new()
        assert.is_true(protobuf.load(AGENT_PROTO_DIR))
        codec:init("agent")
        local prev_app_id = codec.app_id
        local prev_hashes = codec.hash_to_entry
        local prev_shorts = codec.short_name_to_entry

        local scope = Scope.new({
            ["network.protocol"] = false,
            ["helper.protobuf"] = { attach = function() end },
            pb = {
                types = function()
                    local items = {
                        { ".a.DupMsg", "DupMsg", "message" },
                        { ".b.DupMsg", "DupMsg", "message" },
                    }
                    local i = 0
                    return function()
                        i = i + 1
                        local item = items[i]
                        if item then return item[1], item[2], item[3] end
                    end
                end,
            },
        })
        finally(function() scope:restore() end)
        local fresh_proto = require("network.protocol")
        -- 复用 codec 实例测试冲突失败后原状态保持完整
        assert.error_matches(function()
            fresh_proto.init(codec, "other")
        end, "短消息名冲突")
        assert.are.equal(prev_app_id, codec.app_id)
        assert.are.equal(prev_hashes, codec.hash_to_entry)
        assert.are.equal(prev_shorts, codec.short_name_to_entry)

        local wire = require("platform.builder_wire")
        assert.error_matches(function() wire.encode_frame(1, false) end, "字符串或 nil")
        assert.error_matches(function() wire.encode_frame(1.5, "ok") end, "无效构建帧类型")
        assert.are.equal(string.pack(">BI4", 2, 0), wire.encode_frame(2, nil))
    end)
end)
