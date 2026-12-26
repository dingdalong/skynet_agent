local crypto = require("helper.crypto")
local json = require("cjson")
local lfs = require("lfs")
local mkdtemp = require("posix.stdlib").mkdtemp
local unistd = require("posix.unistd")
local ClientManifest = require("platform.client_manifest")

local function remove_tree(path)
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then
        return
    end
    if mode ~= "directory" then
        os.remove(path)
        return
    end
    for item in lfs.dir(path) do
        if item ~= "." and item ~= ".." then
            remove_tree(path .. "/" .. item)
        end
    end
    lfs.rmdir(path)
end

local function write_bytes(path, content)
    local cur = path:sub(1, 1) == "/" and "/" or ""
    local parent = path:match("^(.+)/[^/]+$")
    if parent then
        for seg in parent:gmatch("[^/]+") do
            cur = (cur == "" or cur == "/") and (cur .. seg) or (cur .. "/" .. seg)
            if not lfs.symlinkattributes(cur, "mode") then
                assert(lfs.mkdir(cur))
            end
        end
    end
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
end

local function make_png(w, h)
    return "\137PNG\r\n\26\n" .. string.pack(">I4", 13) .. "IHDR" .. string.pack(">I4I4", w, h)
        .. "\8\6\0\0\0"
end

describe("platform.client_manifest 客户端包共享校验", function()
    it("严格校验网络来源（拒绝缺失端口冒号、空端口与非回环明文 ws）", function()
        for _, good in ipairs({
            "wss://echo.example.test",
            "wss://echo.example.test:8443",
            "wss://echo.example.test/",
            "wss://[::1]:8443",
            "wss://[::1]",
            "ws://localhost",
            "ws://localhost:3000",
            "ws://127.0.0.1:8080",
            "ws://[::1]:8080",
        }) do
            assert.is_true(ClientManifest.valid_origin(good), "应放行合法来源: " .. good)
        end

        for _, bad in ipairs({
            "wss://a.com:",
            "wss://[::1]8080",
            "wss://[::1]:",
            "wss://a.com:0",
            "wss://a.com:65536",
            "ws://evil.example:8080",
            "ws://10.0.0.1:8080",
            "http://localhost:8080",
            "wss://a.com/path",
            "wss://user@a.com:443",
            "wss://a.com\n",
            "",
        }) do
            assert.is_false(ClientManifest.valid_origin(bad), "应拒绝非法来源: " .. bad)
        end
    end)

    it("校验目录清单、摘要与商店素材并拦截非法来源、符号链接、多余文件与大小写冲突", function()
        local tmp = assert(mkdtemp("/tmp/skynet-client-manifest-XXXXXX"))
        local guard <close> = setmetatable({}, {
            __close = function() remove_tree(tmp) end,
        })

        local function build_dir(name, opts)
            opts = opts or {}
            local dir = tmp .. "/" .. name
            assert(lfs.mkdir(dir))
            local files = opts.files or {
                ["ui/index.html"] = "<!doctype html><title>Notes</title>",
                ["runtime.js"] = "globalThis.SkynetApp={};",
                ["store/icon.png"] = make_png(512, 512),
            }
            local digests = {}
            for rel, body in pairs(files) do
                write_bytes(dir .. "/" .. rel, body)
                digests[rel] = crypto.sha256_hex(body)
            end
            local manifest = opts.manifest or {
                id = "notes",
                name = "便签",
                version = "0.1.0",
                description = "测试客户端包",
                schemaVersion = 1,
                stateVersion = 1,
                minimumHostVersion = 1,
                permissions = { "storage", "gateway", "apps.call:other:ping" },
                networkOrigins = opts.origins or { "wss://notes.example.test:8443" },
                actions = {
                    ping = {
                        title = "测试动作",
                        input = {
                            type = "object",
                            additionalProperties = false,
                            properties = { kind = { type = "string", enum = { "a", "b" } } },
                            required = { "kind" },
                        },
                        output = { type = "null" },
                    },
                },
                store = { icon = "store/icon.png" },
                files = digests,
            }
            write_bytes(dir .. "/manifest.json", json.encode(manifest))
            if opts.mutate then
                opts.mutate(dir)
            end
            return dir
        end

        local ok_dir = build_dir("ok")
        local meta = ClientManifest.validate_directory(ok_dir, "notes")
        assert.are.equal("便签", meta.name)
        assert.are.equal("0.1.0", meta.version)
        assert.are.equal(64, #meta.digest)
        assert.are.equal(meta.digest:sub(1, 12), meta.build)
        assert.are.equal("store/icon.png", meta.icon)

        assert.error_matches(function()
            ClientManifest.validate_directory(build_dir("bad-port-colon", { origins = { "wss://a.com:" } }), "notes")
        end, "应用网络来源无效")

        assert.error_matches(function()
            ClientManifest.validate_directory(build_dir("bad-ipv6-port", { origins = { "wss://[::1]8080" } }), "notes")
        end, "应用网络来源无效")

        assert.error_matches(function()
            ClientManifest.validate_directory(build_dir("symlink", {
                mutate = function(d) assert(unistd.link("runtime.js", d .. "/link.js", true)) end,
            }), "notes")
        end, "客户端包仅允许普通文件或目录")

        assert.error_matches(function()
            ClientManifest.validate_directory(build_dir("extra", {
                mutate = function(d) write_bytes(d .. "/extra.txt", "x") end,
            }), "notes")
        end, "应用包包含清单外文件")

        assert.error_matches(function()
            ClientManifest.validate_directory(build_dir("case-collision", {
                mutate = function(d) write_bytes(d .. "/RUNTIME.js", "x") end,
            }), "notes")
        end, "应用包路径仅大小写不同或文件与目录同名")
    end)
end)
