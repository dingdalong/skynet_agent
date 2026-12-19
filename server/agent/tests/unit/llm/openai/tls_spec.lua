local luassert = require("luassert")
local Scope = require("testkit.modules")
local url = require("agent.llm.openai.url")

local function run_cmd(cmd)
    local ok, why, code = os.execute(cmd .. " >/dev/null 2>&1")
    if ok ~= true and ok ~= 0 then
        error(string.format("命令执行失败 (%s %s): %s", tostring(why), tostring(code), cmd))
    end
end

local function write_text(path, content)
    local f = assert(io.open(path, "wb"))
    f:write(content)
    f:close()
end

local function make_temp_dir()
    local pipe = assert(io.popen("mktemp -d", "r"))
    local dir = assert(pipe:read("*l"))
    pipe:close()
    assert(dir ~= "", "创建临时目录失败")
    return dir
end

local function drive_handshake(client, server)
    local to_server = client:handshake()
    local rounds = 0
    while not (client:finished() and server:finished()) do
        rounds = rounds + 1
        assert(rounds < 32, "TLS 握手轮次过多")
        local to_client
        if to_server or not server:finished() then
            to_client = server:handshake(to_server)
            to_server = nil
        end
        if to_client or not client:finished() then
            to_server = client:handshake(to_client)
        end
    end
    if to_server then
        server:handshake(to_server)
    end
end

describe("agent_tls 证书与主机名校验", function()
    local agent_tls = require("agent_tls")
    local temp_dir
    local ca_crt
    local good_crt, good_key
    local ip_crt, ip_key
    local self_crt, self_key

    setup(function()
        temp_dir = make_temp_dir()
        ca_crt = temp_dir .. "/ca.crt"
        local ca_key = temp_dir .. "/ca.key"

        run_cmd(string.format(
            "openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=Test-CA' "
            .. "-addext 'basicConstraints=critical,CA:TRUE' "
            .. "-addext 'keyUsage=critical,keyCertSign,cRLSign' "
            .. "-keyout '%s' -out '%s'",
            ca_key,
            ca_crt
        ))

        local function issue_cert(name, cn, san)
            local key = temp_dir .. "/" .. name .. ".key"
            local csr = temp_dir .. "/" .. name .. ".csr"
            local crt = temp_dir .. "/" .. name .. ".crt"
            local ext = temp_dir .. "/" .. name .. ".ext"
            write_text(
                ext,
                table.concat({
                    "basicConstraints=CA:FALSE",
                    "keyUsage=digitalSignature,keyEncipherment",
                    "extendedKeyUsage=serverAuth",
                    "subjectAltName=" .. san,
                }, "\n") .. "\n"
            )
            run_cmd(string.format(
                "openssl req -newkey rsa:2048 -nodes -subj '/CN=%s' -keyout '%s' -out '%s'",
                cn,
                key,
                csr
            ))
            run_cmd(string.format(
                "openssl x509 -req -in '%s' -CA '%s' -CAkey '%s' -CAcreateserial -out '%s' -days 2 -extfile '%s'",
                csr,
                ca_crt,
                ca_key,
                crt,
                ext
            ))
            return crt, key
        end

        good_crt, good_key = issue_cert("good", "api.example.test", "DNS:api.example.test")
        ip_crt, ip_key = issue_cert("ip", "127.0.0.1", "IP:127.0.0.1")

        self_crt = temp_dir .. "/self.crt"
        self_key = temp_dir .. "/self.key"
        run_cmd(string.format(
            "openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=api.example.test' "
            .. "-addext 'subjectAltName=DNS:api.example.test' "
            .. "-keyout '%s' -out '%s'",
            self_key,
            self_crt
        ))
    end)

    teardown(function()
        if temp_dir then
            os.execute(string.format("rm -rf '%s'", temp_dir))
        end
    end)

    it("受信任 CA 且域名匹配时握手成功并完成加密读写与干净关闭", function()
        local client <close> = agent_tls.new_client("api.example.test", ca_crt)
        local server <close> = agent_tls.new_server(good_crt, good_key)

        drive_handshake(client, server)
        luassert.is_true(client:finished())
        luassert.is_true(server:finished())

        local cipher_req = client:write("hello-llm")
        local plain_req, req_eof = server:read(cipher_req)
        luassert.are.equal("hello-llm", plain_req)
        luassert.is_false(req_eof)

        local cipher_res = server:write("stream-ok")
        local close_alert = server:shutdown()
        local plain_res, res_eof = client:read(cipher_res .. (close_alert or ""))
        luassert.are.equal("stream-ok", plain_res)
        luassert.is_true(res_eof)
    end)

    it("拒绝未受信任的自签名证书", function()
        local client <close> = agent_tls.new_client("api.example.test", ca_crt)
        local server <close> = agent_tls.new_server(self_crt, self_key)

        local ok, err = pcall(drive_handshake, client, server)
        luassert.is_false(ok)
        luassert.truthy(tostring(err):find("证书校验失败", 1, true))
    end)

    it("拒绝受信任 CA 但域名不匹配的证书", function()
        local client <close> = agent_tls.new_client("other.example.test", ca_crt)
        local server <close> = agent_tls.new_server(good_crt, good_key)

        local ok, err = pcall(drive_handshake, client, server)
        luassert.is_false(ok)
        luassert.truthy(tostring(err):find("证书校验失败", 1, true))
    end)

    it("支持 IP SAN 校验并拒绝不匹配的 IP", function()
        local ok_client <close> = agent_tls.new_client("127.0.0.1", ca_crt)
        local ok_server <close> = agent_tls.new_server(ip_crt, ip_key)
        drive_handshake(ok_client, ok_server)
        luassert.is_true(ok_client:finished())

        local bad_client <close> = agent_tls.new_client("127.0.0.2", ca_crt)
        local bad_server <close> = agent_tls.new_server(ip_crt, ip_key)
        local ok, err = pcall(drive_handshake, bad_client, bad_server)
        luassert.is_false(ok)
        luassert.truthy(tostring(err):find("证书校验失败", 1, true))
    end)

    it("默认系统根证书上下文在 VM 内复用于多次会话并拒绝未受信任自签名证书", function()
        for _ = 1, 3 do
            local client <close> = agent_tls.new_client("api.example.test")
            local server <close> = agent_tls.new_server(self_crt, self_key)
            local ok, err = pcall(drive_handshake, client, server)
            luassert.is_false(ok)
            luassert.truthy(tostring(err):find("证书校验失败", 1, true))
        end
    end)

    it("Transport.request_stream 走 HTTPS 校验有效证书并拦截域名不匹配", function()
        local function run_https_case(request_url, cert_file, key_file)
            local server <close> = agent_tls.new_server(cert_file, key_file)
            local server_to_client = {}
            local closed_fds = {}
            local opened_hosts = {}
            local tls_hosts = {}
            local responded = false

            local function push_reply(bytes)
                if bytes and #bytes > 0 then
                    server_to_client[#server_to_client + 1] = bytes
                end
            end

            local transport_scope = Scope.new({
                ["agent.llm.openai.transport"] = false,
                ["helper.dns"] = {
                    resolve = function()
                        return "127.0.0.1", nil
                    end,
                },
                agent_tls = {
                    new_client = function(host)
                        tls_hosts[#tls_hosts + 1] = host
                        return agent_tls.new_client(host, ca_crt)
                    end,
                },
                ["skynet.socket"] = {
                    open = function(host)
                        opened_hosts[#opened_hosts + 1] = host
                        return 42
                    end,
                    close = function(fd) closed_fds[#closed_fds + 1] = fd end,
                    shutdown = function() end,
                },
                ["http.sockethelper"] = {
                    socket_error = function(msg) return "[Socket Error] : " .. tostring(msg) end,
                    readfunc = function()
                        return function()
                            local chunk = table.remove(server_to_client, 1)
                            if not chunk then
                                error("[Socket Error] : eof")
                            end
                            return chunk
                        end
                    end,
                    writefunc = function()
                        return function(data)
                            if not server:finished() then
                                push_reply(server:handshake(data))
                                if server:finished() then
                                    local leftover = server:read("")
                                    if #leftover > 0 and not responded then
                                        responded = true
                                        push_reply(server:write(
                                            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"))
                                    end
                                end
                                return
                            end
                            local plain = server:read(data)
                            if #plain > 0 and not responded then
                                responded = true
                                push_reply(server:write(
                                    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"))
                            end
                        end
                    end,
                    readall = function()
                        local all = table.concat(server_to_client)
                        server_to_client = {}
                        return all
                    end,
                },
                skynet = {
                    now = function() return 100 end,
                    fork = function(fn) fn() end,
                    sleep = function() end,
                    wakeup = function() end,
                    timeout = function() end,
                },
            })

            local ok, res = pcall(function()
                local Transport = require("agent.llm.openai.transport")
                local parsed = assert(url.parse(request_url))
                local stream = Transport.request_stream(parsed, "POST", "/v1/responses", { Host = parsed.authority },
                    "{}", 500, nil)
                local chunks = {}
                for chunk in stream do
                    if #chunk > 0 then
                        chunks[#chunks + 1] = chunk
                    end
                end
                stream:close()
                return { status = stream.status, body = table.concat(chunks) }
            end)
            transport_scope:restore()
            return ok, res, closed_fds, opened_hosts, tls_hosts
        end

        local ok_good, res_good, closed_good, opened_good, tls_good = run_https_case(
            "https://api.example.test/v1/responses", good_crt, good_key)
        luassert.is_true(ok_good, tostring(res_good))
        luassert.are.same({ status = 200, body = "hello" }, res_good)
        luassert.are.same({ 42 }, closed_good)
        luassert.are.same({ "127.0.0.1" }, opened_good)
        luassert.are.same({ "api.example.test" }, tls_good)

        local ok_bad, err_bad, closed_bad, opened_bad, tls_bad = run_https_case(
            "https://wrong.example.test/v1/responses", good_crt, good_key)
        luassert.is_false(ok_bad)
        luassert.truthy(tostring(err_bad):find("证书校验失败", 1, true))
        luassert.are.same({ 42 }, closed_bad)
        luassert.are.same({ "127.0.0.1" }, opened_bad)
        luassert.are.same({ "wrong.example.test" }, tls_bad)
    end)
end)
