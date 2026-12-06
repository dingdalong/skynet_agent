local FakeHttp = {}
FakeHttp.__index = FakeHttp

function FakeHttp.new(config)
    return setmetatable({
        status = config.status or 200,
        headers = config.headers or {},
        chunks = config.chunks or {},
        read_error = config.read_error,
        requests = {},
        closed = false,
    }, FakeHttp)
end

function FakeHttp:as_transport()
    return {
        request_stream = function(parsed, method, path, headers, body, deadline)
            local target = parsed.scheme .. "://" .. parsed.authority
            return self:request_stream(deadline, method, target, path, nil, headers, body)
        end,
    }
end

function FakeHttp:request_stream(timeout, method, target, path, recv_headers, headers, body)
    self.requests[#self.requests + 1] = {
        timeout = timeout,
        method = method,
        target = target,
        path = path,
        recv_headers = recv_headers,
        headers = headers,
        body = body,
    }

    local index = 1
    local stream = {
        status = self.status,
        header = self.headers,
    }

    function stream:close()
        self.closed = true
        self.owner.closed = true
    end

    stream.owner = self
    setmetatable(stream, {
        __call = function(current_stream)
            if current_stream.closed then
                return nil
            end
            if self.read_error then
                error(self.read_error)
            end

            local chunk = self.chunks[index]
            index = index + 1
            if chunk == nil then
                return nil
            end
            return chunk, current_stream
        end,
    })

    return stream
end

return FakeHttp
