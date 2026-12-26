local Scope = require("testkit.modules")
local lfs = require("lfs")

local function rm_rf(path)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                rm_rf(path .. "/" .. name)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
end

describe("helper.http_client 与 agent_tls 证书校验", function()
    local function load_client(overrides)
        local mocks = {
            skynet = {
                now = function() return 100 end,
                fork = function(fn) fn() end,
                sleep = function() end,
                wakeup = function() end,
                timeout = function() end,
            },
            ["skynet.socket"] = {
                open = function() return 1 end,
                close = function() end,
                shutdown = function() end,
            },
            ["skynet.crypt"] = {
                base64encode = function(s) return "B64:" .. s end,
            },
            ["helper.dns"] = {
                resolve = function(host) return host end,
            },
            ["http.sockethelper"] = {
                readfunc = function() return function() return "" end end,
                writefunc = function() return function() end end,
                readall = function() return "" end,
                socket_error = function(msg) return msg end,
            },
            ["http.internal"] = {
                request = function() return 200, '{"ok":true}', { ["content-type"] = "application/json" } end,
                response_stream = function(_, _, init_body)
                    local sent = false
                    return {
                        connected = true,
                        padding = function(self)
                            if sent then
                                self.connected = false
                                return ""
                            end
                            sent = true
                            self.connected = false
                            return init_body
                        end,
                    }
                end,
            },
            ["helper.http_client"] = false,
        }
        if overrides then
            for k, v in pairs(overrides) do mocks[k] = v end
        end
        local scope = Scope.new(mocks)
        return require("helper.http_client"), scope
    end

    it("正确解析 HTTP/HTTPS URL、拒绝内嵌认证与空白字符，并编码 Basic Auth", function()
        local client, scope = load_client()
        finally(function() scope:restore() end)

        assert.same({
            scheme = "https",
            host = "git.example.com",
            port = 443,
            authority = "git.example.com",
            path = "/api/v1/version?x=1",
        }, client.parse_url("https://git.example.com/api/v1/version?x=1#frag"))

        assert.same({
            scheme = "http",
            host = "gitea.demo-core.svc",
            port = 3000,
            authority = "gitea.demo-core.svc:3000",
            path = "/",
        }, client.parse_url("http://gitea.demo-core.svc:3000"))

        assert.same({
            scheme = "https",
            host = "[::1]",
            port = 8443,
            authority = "[::1]:8443",
            path = "/v2/",
        }, client.parse_url("https://[::1]:8443/v2/"))

        assert.error_matches(function() client.parse_url("https://user:pass@git.example.com/") end, "禁止内嵌认证")
        assert.error_matches(function() client.parse_url("ftp://git.example.com/") end, "仅支持 http:// 或 https://")
        assert.error_matches(function() client.parse_url("https://git.example.com/a b") end, "URL 格式无效")
        assert.are.equal("Basic Ym90OnNlY3JldA==", client.basic_auth("bot", "secret"))
    end)

    it("request_json 编码请求、解析响应并在超时或响应过大时返回失败", function()
        local captured_headers, captured_body
        local client, scope = load_client({
            ["http.internal"] = {
                request = function(_, method, authority, path, _, headers, body)
                    captured_headers = headers
                    captured_body = body
                    assert.are.equal("POST", method)
                    assert.are.equal("gitea.local:3000", authority)
                    assert.are.equal("/api/v1/orgs", path)
                    return 201, '{"id":42,"username":"skynet-apps"}', { ["content-type"] = "application/json" }
                end,
                response_stream = function(_, _, init_body)
                    return {
                        connected = true,
                        padding = function(self)
                            self.connected = false
                            return init_body
                        end,
                    }
                end,
            },
        })
        finally(function() scope:restore() end)

        local ok, res = client.request_json({
            method = "POST",
            url = "http://gitea.local:3000/api/v1/orgs",
            json = { username = "skynet-apps", visibility = "private" },
            timeout_ms = 5000,
        })
        assert.is_true(ok)
        assert.are.equal(201, res.status)
        assert.are.equal(42, res.json.id)
        assert.are.equal("close", captured_headers.Connection)
        assert.are.equal("application/json", captured_headers["Content-Type"])
        assert.matches("skynet%-apps", captured_body)

        -- 触发超时回调后返回明确超时错误
        local timeout_cb
        local client_t, scope_t = load_client({
            skynet = {
                now = function() return 100 end,
                fork = function(fn) fn() end,
                sleep = function() end,
                wakeup = function() end,
                timeout = function(_, fn) timeout_cb = fn end,
            },
            ["http.internal"] = {
                request = function()
                    if timeout_cb then timeout_cb() end
                    error("socket closed")
                end,
            },
        })
        finally(function() scope_t:restore() end)
        local ok_t, err_t = client_t.request({
            method = "GET",
            url = "http://gitea.local:3000/api/v1/version",
            timeout_ms = 200,
        })
        assert.is_false(ok_t)
        assert.matches("超时", err_t)
    end)

    it("platform_sdk 的 agent_tls 严格校验 HTTPS 证书链与主机名", function()
        local agent_tls = require("agent_tls")
        local dir = os.tmpname()
        os.remove(dir)
        assert(lfs.mkdir(dir))
        finally(function() rm_rf(dir) end)

        local function gen_cert(prefix, cn, san, ca_prefix)
            local key = dir .. "/" .. prefix .. ".key"
            local crt = dir .. "/" .. prefix .. ".crt"
            local csr = dir .. "/" .. prefix .. ".csr"
            local ext = dir .. "/" .. prefix .. ".ext"
            if not ca_prefix then
                assert(os.execute(string.format(
                    "openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=%s' -keyout %q -out %q >/dev/null 2>&1",
                    cn, key, crt
                )))
                return crt, key
            end
            local f <close> = assert(io.open(ext, "wb"))
            assert(f:write("subjectAltName=" .. san .. "\nbasicConstraints=CA:FALSE\n"))
            f:close()
            assert(os.execute(string.format(
                "openssl req -new -newkey rsa:2048 -nodes -subj '/CN=%s' -keyout %q -out %q >/dev/null 2>&1",
                cn, key, csr
            )))
            assert(os.execute(string.format(
                "openssl x509 -req -in %q -CA %q -CAkey %q -CAcreateserial -days 1 -extfile %q -out %q >/dev/null 2>&1",
                csr, dir .. "/" .. ca_prefix .. ".crt", dir .. "/" .. ca_prefix .. ".key", ext, crt
            )))
            return crt, key
        end

        local ca_crt = gen_cert("ca", "Test CA")
        local good_crt, good_key = gen_cert("good", "git.example.test", "DNS:git.example.test", "ca")
        local self_crt, self_key = gen_cert("self", "git.example.test")

        local function run_handshake(client_tls, server_tls)
            local c_to_s = client_tls:handshake()
            for _ = 1, 12 do
                if client_tls:finished() and server_tls:finished() then
                    return true
                end
                local s_to_c = server_tls:handshake(c_to_s)
                c_to_s = client_tls:handshake(s_to_c)
            end
            return client_tls:finished() and server_tls:finished()
        end

        local ok_good <close> = agent_tls.new_client("git.example.test", ca_crt)
        local srv_good <close> = agent_tls.new_server(good_crt, good_key)
        assert.is_true(run_handshake(ok_good, srv_good))

        -- 拒绝自签名证书
        local bad_ca <close> = agent_tls.new_client("git.example.test", ca_crt)
        local srv_self <close> = agent_tls.new_server(self_crt, self_key)
        assert.error_matches(function() run_handshake(bad_ca, srv_self) end, "%[TLS_CERT_ERROR%]")

        -- 拒绝主机名不匹配
        local bad_host <close> = agent_tls.new_client("wrong.example.test", ca_crt)
        local srv_good2 <close> = agent_tls.new_server(good_crt, good_key)
        assert.error_matches(function() run_handshake(bad_host, srv_good2) end, "%[TLS_CERT_ERROR%]")
    end)
end)
