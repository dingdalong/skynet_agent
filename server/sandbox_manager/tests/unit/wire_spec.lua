local Wire = require("wire")

local function make_reader(bytes)
    local pos = 1
    return function(size)
        if pos > #bytes then return nil end
        local chunk = bytes:sub(pos, pos + size - 1)
        pos = pos + #chunk
        if #chunk < size then return nil end
        return chunk
    end
end

describe("sandbox_manager 自有帧编解码", function()
    it("正确编解码首包握手 JSON", function()
        local raw = Wire.encode_handshake({
            op = "exec",
            app_id = "agent",
            token = "abc",
            template = "workspace",
            lease_key = "k1",
            channel = "exec",
        })
        local decoded = Wire.read_handshake(make_reader(raw))
        assert.are.equal("agent", decoded.app_id)
        assert.are.equal("workspace", decoded.template)
        assert.are.equal("exec", decoded.channel)
    end)

    it("正确编解码 stdout/stderr/exit/stdin/meta/error 帧", function()
        assert.are.equal(5, Wire.KIND_META)
        assert.are.equal(6, Wire.KIND_ERROR)
        local stream = table.concat({
            Wire.encode_frame(Wire.KIND_STDIN, "hello"),
            Wire.encode_frame(Wire.KIND_STDOUT, "world"),
            Wire.encode_frame(Wire.KIND_STDERR, "warn"),
            Wire.encode_meta({
                lease_hash = "11223344",
                pod_name = "sb-agent-1122-aa",
                pod_uid = "uid-abc",
            }),
            Wire.encode_exit(42),
            Wire.encode_error("file.lua:12: 拒绝访问\nstack traceback"),
        })
        local reader = make_reader(stream)
        local k1, d1 = Wire.read_frame(reader)
        assert.are.equal(Wire.KIND_STDIN, k1)
        assert.are.equal("hello", d1)

        local k2, d2 = Wire.read_frame(reader)
        assert.are.equal(Wire.KIND_STDOUT, k2)
        assert.are.equal("world", d2)

        local k3, d3 = Wire.read_frame(reader)
        assert.are.equal(Wire.KIND_STDERR, k3)
        assert.are.equal("warn", d3)

        local k4, d4 = Wire.read_frame(reader)
        assert.are.equal(Wire.KIND_META, k4)
        assert.same({
            lease_hash = "11223344",
            pod_name = "sb-agent-1122-aa",
            pod_uid = "uid-abc",
        }, Wire.decode_meta(d4))

        local k5, d5 = Wire.read_frame(reader)
        assert.are.equal(Wire.KIND_EXIT, k5)
        assert.are.equal(42, d5:byte(1))

        local k6, d6 = Wire.read_frame(reader)
        assert.are.equal(Wire.KIND_ERROR, k6)
        assert.are.equal("拒绝访问", d6)

        local k7 = Wire.read_frame(reader)
        assert.is_nil(k7)
    end)

    it("拒绝超过帧上限或握手上限的畸形头部", function()
        local oversized_frame = string.pack(">BI4", Wire.KIND_STDIN, Wire.MAX_FRAME_BYTES + 1)
        assert.error_matches(function()
            Wire.read_frame(make_reader(oversized_frame))
        end, "帧长度超过上限")

        local zero_handshake = string.pack(">I4", 0)
        assert.error_matches(function()
            Wire.read_handshake(make_reader(zero_handshake))
        end, "握手长度无效")
    end)
end)
