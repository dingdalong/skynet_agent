local archive = require("agent_archive")
local filesystem = require("agent_filesystem")
local lfs = require("lfs")

describe("agent_archive 增量预扫描与非阻塞 .tar.gz 写入器", function()
    local root, proj, outside

    before_each(function()
        local base = "/tmp/skynet-archive-spec-" .. tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
        assert(lfs.mkdir(base))
        root = assert(filesystem.realpath(base))
        proj = root .. "/proj"
        outside = root .. "/outside"
        assert(lfs.mkdir(proj))
        assert(lfs.mkdir(outside))
    end)

    after_each(function()
        os.execute("rm -rf " .. string.format("%q", root))
    end)

    local function write_raw(path, data)
        local fh = assert(io.open(path, "wb"))
        fh:write(data)
        fh:close()
    end

    local function read_tar_gz_bytes(gz_bytes)
        local out_path = root .. "/verify.tar.gz"
        write_raw(out_path, gz_bytes)
        local entries = {}
        local reader <close> = assert(archive.open_file(out_path))
        while true do
            local name, kind, size = reader:next()
            if not name then
                break
            end
            if kind == "file" then
                local chunks = {}
                local remaining = size
                while remaining > 0 do
                    local take = math.min(remaining, 65536)
                    local part = reader:read(take)
                    chunks[#chunks + 1] = part
                    remaining = remaining - #part
                end
                entries[name] = { kind = kind, size = size, data = table.concat(chunks) }
            else
                entries[name] = { kind = kind, size = size }
                reader:skip()
            end
        end
        return entries
    end

    it("open_tree_scanner 按 64 项分步统计、跳过符号链接并在超文件数/超字节数时早停", function()
        assert(lfs.mkdir(proj .. "/many"))
        for i = 1, 140 do
            write_raw(string.format("%s/many/f-%03d.txt", proj, i), "0123456789")
        end
        write_raw(outside .. "/secret.txt", string.rep("X", 4096))
        assert(lfs.link(outside .. "/secret.txt", proj .. "/escape-file", true))
        assert(lfs.link(outside, proj .. "/escape-dir", true))

        local steps = 0
        local final_res
        do
            local scanner <close> = assert(archive.open_tree_scanner(proj, "", 1000, 1024 * 1024))
            while true do
                local st = assert(scanner:step(64))
                steps = steps + 1
                if st.done then
                    final_res = st
                    break
                end
            end
        end
        assert.is_true(steps >= 3)
        -- 140 个普通文件 + 1 个 many 目录 = 141 个有效归档条目（符号链接不计入归档条目但受访问上限约束）
        assert.are.equal(141, final_res.files)
        assert.are.equal(1400, final_res.bytes)

        -- 空目录风暴同样受 max_files 约束早停，防止绕过上限
        local empty_flood = proj .. "/empty_flood"
        assert(lfs.mkdir(empty_flood))
        for i = 1, 20 do
            assert(lfs.mkdir(string.format("%s/d-%02d", empty_flood, i)))
        end
        do
            local scanner <close> = assert(archive.open_tree_scanner(proj, "empty_flood", 10, 1024 * 1024))
            local hit_code
            while true do
                local st, _, code = scanner:step(64)
                if not st then
                    hit_code = code
                    break
                end
                assert.is_false(st.done)
            end
            assert.are.equal("TOO_MANY_FILES", hit_code)
        end

        -- 文件数超限早停
        do
            local scanner <close> = assert(archive.open_tree_scanner(proj, "", 100, 1024 * 1024))
            local hit_code
            while true do
                local st, _, code = scanner:step(64)
                if not st then
                    hit_code = code
                    break
                end
                assert.is_false(st.done)
            end
            assert.are.equal("TOO_MANY_FILES", hit_code)
        end

        -- 字节数超限早停
        do
            local scanner <close> = assert(archive.open_tree_scanner(proj, "", 1000, 500))
            local hit_code
            while true do
                local st, _, code = scanner:step(64)
                if not st then
                    hit_code = code
                    break
                end
                assert.is_false(st.done)
            end
            assert.are.equal("TOO_LARGE", hit_code)
        end

        -- 拒绝符号链接子路径与越界路径
        local bad_sym, _, sym_code = archive.open_tree_scanner(proj, "escape-dir", 100, 1024)
        assert.is_nil(bad_sym)
        assert.is_true(sym_code == "ELOOP" or sym_code == "ENOTDIR")
        local bad_rel = archive.open_tree_scanner(proj, "../outside", 100, 1024)
        assert.is_nil(bad_rel)
    end)

    it("open_tar_gz_writer 跳过符号链接、保留空目录且回读内容逐字节一致，且不留临时归档文件", function()
        assert(lfs.mkdir(proj .. "/src"))
        assert(lfs.mkdir(proj .. "/empty_dir"))
        local bin_payload = "\0\1\2\255hello\r\n中文内容"
        write_raw(proj .. "/README.md", "# Demo\n")
        write_raw(proj .. "/src/bin.dat", bin_payload)
        write_raw(outside .. "/secret.txt", "TOP_SECRET")
        assert(lfs.link(outside .. "/secret.txt", proj .. "/src/leak.txt", true))
        assert(lfs.link(outside, proj .. "/leak_dir", true))

        local parts = {}
        do
            local writer <close> = assert(archive.open_tar_gz_writer(proj, "", {
                max_files = 100,
                max_total_bytes = 1024 * 1024,
            }))
            while true do
                local chunk, eof, code = writer:read_chunk(262144, 524288)
                assert.is_not_nil(chunk, tostring(eof) .. ":" .. tostring(code))
                if #chunk > 0 then
                    parts[#parts + 1] = chunk
                end
                if eof then
                    break
                end
            end
        end

        local entries = read_tar_gz_bytes(table.concat(parts))
        assert.are.equal("# Demo\n", entries["README.md"].data)
        assert.are.equal(bin_payload, entries["src/bin.dat"].data)
        local empty_entry = entries["empty_dir/"] or entries["empty_dir"]
        assert.is_not_nil(empty_entry)
        assert.are.equal("dir", empty_entry.kind)
        assert.is_nil(entries["src/leak.txt"])
        assert.is_nil(entries["leak_dir"])
        assert.is_nil(entries["leak_dir/secret.txt"])

        -- 确认项目目录与父目录无临时 .tar.gz 残留（仅验证前检查）
        local listed = assert(filesystem.list_dir_in_root(proj, "", 100))
        for _, item in ipairs(listed.entries) do
            assert.is_nil(item.name:match("%.tar%.gz$"))
        end
    end)

    it("对高压缩比大文本严格按输入字节上限（512 KiB）分步让出并完整压缩回读", function()
        local big_text = string.rep("A", 3 * 1024 * 1024) -- 3 MiB 高压缩比文本
        write_raw(proj .. "/big.log", big_text)

        local calls = 0
        local parts = {}
        do
            local writer <close> = assert(archive.open_tar_gz_writer(proj, "", {
                max_files = 10,
                max_total_bytes = 10 * 1024 * 1024,
            }))
            while true do
                local chunk, eof = assert(writer:read_chunk(262144, 524288))
                calls = calls + 1
                if #chunk > 0 then
                    parts[#parts + 1] = chunk
                end
                if eof then
                    break
                end
            end
        end
        -- 3 MiB / 512 KiB = 6，即使压缩后只有几 KiB 也必须分 >= 6 次调用让出
        assert.is_true(calls >= 6)
        local entries = read_tar_gz_bytes(table.concat(parts))
        assert.are.equal(big_text, entries["big.log"].data)
    end)

    it("导出期间超限立即报错中止，不会继续写出正常结束块", function()
        write_raw(proj .. "/a.txt", string.rep("Z", 1024))
        write_raw(proj .. "/b.txt", string.rep("Z", 1024))
        local writer <close> = assert(archive.open_tar_gz_writer(proj, "", {
            max_files = 1,
            max_total_bytes = 10 * 1024,
        }))
        local err_code
        while true do
            local chunk, eof_or_err, code = writer:read_chunk(262144, 524288)
            if not chunk then
                err_code = code
                break
            end
            assert.is_false(eof_or_err)
        end
        assert.are.equal("TOO_MANY_FILES", err_code)
    end)

    it("open_tar_gz_writer 拒绝含内嵌 NUL、斜杠、点目录或父目录的 prefix", function()
        for _, bad_prefix in ipairs({ ".", "..", "a/b", "good\0/evil", "good\0tail" }) do
            local w, _, code = archive.open_tar_gz_writer(proj, "", { prefix = bad_prefix })
            assert.is_nil(w)
            assert.are.equal("EINVAL", code)
        end
    end)
end)
