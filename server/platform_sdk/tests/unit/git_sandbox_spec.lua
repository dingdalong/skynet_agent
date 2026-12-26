local lfs = require("lfs")
local process_runner = require("helper.process_runner")

local SANDBOX_BIN = "/usr/local/libexec/git-sandbox"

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

local function write_file(path, content)
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
end

describe("platform_sdk 扩展 git-sandbox（Landlock 文件白名单与 TCP 隔离）", function()
    local root

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
    end)

    after_each(function()
        rm_rf(root)
    end)

    it("支持 --ro 与 --rw 规则：允许读 ro、读写 rw，拒绝写 ro、访问白名单外目录与 TCP 出网", function()
        local ro_dir = root .. "/ro"
        local rw_dir = root .. "/rw"
        local secret_dir = root .. "/secret"
        assert(lfs.mkdir(ro_dir))
        assert(lfs.mkdir(rw_dir))
        assert(lfs.mkdir(secret_dir))
        write_file(ro_dir .. "/input.txt", "hello-ro\n")
        write_file(secret_dir .. "/token.txt", "top-secret\n")

        -- 1. 允许读取 ro_dir 并写入 rw_dir
        local ok_rw, out_rw, err_rw = process_runner.exec_binary(SANDBOX_BIN, {
            "--ro=" .. ro_dir,
            "--rw=" .. rw_dir,
            "--",
            "/bin/sh",
            "-ec",
            'cat "$1/input.txt" > "$2/output.txt" && cat "$2/output.txt"',
            "sh",
            ro_dir,
            rw_dir,
        })
        assert.is_true(ok_rw, err_rw)
        assert.are.equal("hello-ro\n", out_rw)

        -- 2. 禁止写入 --ro 目录
        local ok_ro_write = process_runner.exec_binary(SANDBOX_BIN, {
            "--ro=" .. ro_dir,
            "--rw=" .. rw_dir,
            "--",
            "/bin/sh",
            "-ec",
            'echo evil > "$1/evil.txt"',
            "sh",
            ro_dir,
        })
        assert.is_false(ok_ro_write)

        -- 3. 禁止读取白名单外的同级目录
        local ok_secret = process_runner.exec_binary(SANDBOX_BIN, {
            "--ro=" .. ro_dir,
            "--rw=" .. rw_dir,
            "--",
            "/bin/cat",
            secret_dir .. "/token.txt",
        })
        assert.is_false(ok_secret)

        -- 4. 禁止绑定/连接 TCP（验证 Landlock 网络拦截生效）
        local ok_tcp = process_runner.exec_binary(SANDBOX_BIN, {
            "--rw=" .. rw_dir,
            "--",
            "/usr/local/bin/node",
            "-e",
            'const net = require("node:net"); const s = net.createServer(); s.listen(0, "127.0.0.1", () => process.exit(0)); s.on("error", () => process.exit(1));',
        })
        assert.is_false(ok_tcp)
    end)

    it("保持对既有 --project 与 --repo 参数的完全兼容", function()
        local proj = root .. "/proj"
        local repo = root .. "/repo"
        assert(lfs.mkdir(proj))
        assert(lfs.mkdir(repo))
        write_file(proj .. "/a.txt", "ok")

        local ok, out, err = process_runner.exec_binary(SANDBOX_BIN, {
            "--project=" .. proj,
            "--repo=" .. repo,
            "--",
            "/bin/sh",
            "-ec",
            'cp "$1/a.txt" "$2/b.txt" && cat "$2/b.txt"',
            "sh",
            proj,
            repo,
        })
        assert.is_true(ok, err)
        assert.are.equal("ok", out)

        -- 仅传 --project 缺少 --repo 必须报错退出
        local ok_half = process_runner.exec_binary(SANDBOX_BIN, {
            "--project=" .. proj,
            "--",
            "/bin/true",
        })
        assert.is_false(ok_half)
    end)
end)
