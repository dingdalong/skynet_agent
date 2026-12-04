local lfs = require("lfs")
local json = require("cjson")
local Scope = require("testkit.modules")

describe("应用容器操作", function()
    it("按配置把本应用部署清单路径和附加环境变量作为参数交给部署脚本", function()
        local root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        assert(lfs.mkdir(root .. "/demo"))
        local handle <close> = assert(io.open(root .. "/demo/compose.yaml", "wb"))
        assert(handle:write("services: {}\n"))
        assert(handle:flush())
        local scope = Scope.new({
            skynet = {},
            rpc = {},
            log = {},
            ["etc.cfg"] = {
                app_center = {
                    manifest_root = root,
                    app_environment = { demo = { NOTE = "it's $HOME" }, other = { OTHER = "1" } },
                },
            },
            ["app_center.deployment"] = false,
        })
        local popen = io.popen
        local commands = {}
        io.popen = function(command)
            commands[#commands + 1] = command
            return {
                read = function() return '{"running":false}' end,
                close = function() return true end,
            }
        end
        finally(function()
            io.popen = popen
            scope:restore()
            os.remove(root .. "/demo/compose.yaml")
            lfs.rmdir(root .. "/demo")
            lfs.rmdir(root)
        end)

        local Deployment = require("app_center.deployment")
        assert.same({ running = false }, Deployment.manage({ app_id = "demo", image = "sha256:abc" }, "inspect"))
        assert.same({ running = false }, Deployment.manage({ app_id = "plain", image = "sha256:abc" }, "stop"))

        -- 用 printf 代替部署脚本，按 shell 的实际解析结果核对参数。
        local function arguments(command)
            local shell = assert(popen((command:gsub("^%./deploy/container%.lua", "printf '%%s\\n'"))))
            local lines = {}
            for line in shell:lines() do lines[#lines + 1] = line end
            assert(shell:close())
            return lines
        end
        local demo = arguments(commands[1])
        assert.same({ "inspect", "demo", "sha256:abc", root .. "/demo/compose.yaml" }, { table.unpack(demo, 1, 4) })
        assert.same({ NOTE = "it's $HOME" }, json.decode(demo[5]))
        assert.same({ "stop", "plain", "sha256:abc", "", "{}" }, arguments(commands[2]))
    end)
end)
