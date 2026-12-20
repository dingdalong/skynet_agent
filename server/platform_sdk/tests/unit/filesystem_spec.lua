local filesystem = require("agent_filesystem")
local lfs = require("lfs")

describe("agent_filesystem 描述符级防 TOCTOU 文件操作", function()
    local root, proj, outside, tmp_dir

    before_each(function()
        local base = "/tmp/skynet-fs-spec-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
        assert(lfs.mkdir(base))
        root = assert(filesystem.realpath(base))
        proj = root .. "/proj"
        outside = root .. "/outside"
        tmp_dir = root .. "/tmp"
        assert(lfs.mkdir(proj))
        assert(lfs.mkdir(outside))
        assert(lfs.mkdir(tmp_dir))
    end)

    after_each(function()
        os.execute("rm -rf " .. string.format("%q", root))
    end)

    it("支持 mkdir_in_root(exist_ok)、原子提交 commit_file、安全流式 open_read(<close>) 与删除空目录", function()
        assert.is_true(filesystem.mkdir_in_root(proj, "", ".skynet-attachments", { exist_ok = true }))
        assert.is_true(filesystem.mkdir_in_root(proj, "", ".skynet-attachments", { exist_ok = true }))
        local ok_dup, _, dup_code = filesystem.mkdir_in_root(proj, "", ".skynet-attachments", { exist_ok = false })
        assert.is_nil(ok_dup)
        assert.are.equal("EEXIST", dup_code)

        local tmp_path = tmp_dir .. "/up-1.tmp"
        filesystem.atomic_write(tmp_path, "abcdef123456", true)
        assert.is_true(filesystem.commit_file(tmp_path, proj, ".skynet-attachments", "f1.txt", { create_only = true }))

        local tmp_path2 = tmp_dir .. "/up-2.tmp"
        filesystem.atomic_write(tmp_path2, "overwrite", true)
        local ok_c, _, code_c =
            filesystem.commit_file(tmp_path2, proj, ".skynet-attachments", "f1.txt", { create_only = true })
        assert.is_nil(ok_c)
        assert.are.equal("EEXIST", code_c)

        assert.is_true(filesystem.commit_file(tmp_path2, proj, ".skynet-attachments", "f1.txt", { create_only = false }))

        do
            local reader <close> = assert(filesystem.open_read(proj, ".skynet-attachments/f1.txt"))
            assert.are.equal(9, reader:size())
            assert.are.equal("over", reader:read(4))
            assert.are.equal("write", reader:read(10))
            assert.is_nil(reader:read(10))
        end

        -- 非空目录删除失败返 ENOTEMPTY；删文件后可删空目录
        local ok_rm, _, rm_code = filesystem.remove_in_root(proj, ".skynet-attachments")
        assert.is_nil(ok_rm)
        assert.is_true(rm_code == "ENOTEMPTY" or rm_code == "EEXIST")

        assert.is_true(filesystem.remove_in_root(proj, ".skynet-attachments/f1.txt"))
        assert.is_true(filesystem.remove_in_root(proj, ".skynet-attachments"))
    end)

    it("拦截符号链接目录、叶子符号链接、越界路径与同名文件 mkdir(exist_ok)", function()
        assert(lfs.link(outside, proj .. "/symdir", true))
        local ok_m, _, m_code = filesystem.mkdir_in_root(proj, "", "symdir", { exist_ok = true })
        assert.is_nil(ok_m)
        assert.are.equal("ELOOP", m_code)

        local tmp_path = tmp_dir .. "/evil.tmp"
        filesystem.atomic_write(tmp_path, "evil", true)
        local ok_cm = filesystem.commit_file(tmp_path, proj, "symdir", "pwn.txt", { create_only = false })
        assert.is_nil(ok_cm)

        local ok_rd = filesystem.open_read(proj, "../outside/secret.txt")
        assert.is_nil(ok_rd)

        local ok_rm_root = filesystem.remove_in_root(proj, "")
        assert.is_nil(ok_rm_root)

        assert.is_true(filesystem.commit_file(tmp_path, proj, "", "plain.txt", { create_only = true }))
        local ok_file_dir, _, fd_code = filesystem.mkdir_in_root(proj, "", "plain.txt", { exist_ok = true })
        assert.is_nil(ok_file_dir)
        assert.are.equal("ENOTDIR", fd_code)

        local listed = assert(filesystem.list_dir_in_root(proj, "", 10))
        assert.is_false(listed.truncated)
        local by_name = {}
        for _, entry in ipairs(listed.entries) do
            by_name[entry.name] = entry
        end
        assert.are.equal("link", by_name["symdir"].kind)
        assert.are.equal("file", by_name["plain.txt"].kind)
        assert.are.equal(4, by_name["plain.txt"].size_bytes)

        local truncated_list = assert(filesystem.list_dir_in_root(proj, "", 1))
        assert.is_true(truncated_list.truncated)
        assert.are.equal(1, #truncated_list.entries)

        local ok_sym_list, _, sym_code = filesystem.list_dir_in_root(proj, "symdir", 10)
        assert.is_nil(ok_sym_list)
        assert.is_true(sym_code == "ELOOP" or sym_code == "ENOTDIR")
    end)
end)
