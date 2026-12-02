local Store = require("app_center.client_package_store")
local lfs = require("lfs")

describe("客户端包存储", function()
    local root, digest, folder
    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        digest = string.rep("a", 64)
        folder = root .. "/echo/" .. digest
        Store.ensure_directory(folder .. "/ui")
        local manifest <close> = assert(io.open(folder .. "/manifest.json", "wb"))
        assert(manifest:write('{"files":{"ui/index.html":"x","empty":"x"}}'))
        local file <close> = assert(io.open(folder .. "/ui/index.html", "wb"))
        assert(file:write("123456"))
        local empty <close> = assert(io.open(folder .. "/empty", "wb"))
    end)

    after_each(function() Store.remove_tree(root) end)

    it("按清单、偏移和协商上限读取，允许空文件", function()
        local files = Store.files(root, "echo", digest)
        local bytes, size = Store.read(root, "echo", digest, "ui/index.html", 2, 2, files)
        assert.are.equal("34", bytes)
        assert.are.equal(6, size)
        assert.are.equal("", Store.read(root, "echo", digest, "empty", 0, 2, files))
        assert.has_error(function() Store.read(root, "echo", digest, "ui/index.html", 7, 2, files) end)
        assert.has_error(function() Store.read(root, "echo", digest, "../echo", 0, 2, files) end)
    end)

    it("只读取清单登记的文件，清单本身始终可读", function()
        local files = Store.files(root, "echo", digest)
        local extra <close> = assert(io.open(folder .. "/extra", "wb"))
        assert(extra:write("x"))
        assert.has_error(function() Store.read(root, "echo", digest, "extra", 0, 2, files) end)
        local manifest, size = Store.read(root, "echo", digest, "manifest.json", 0, 1024, files)
        assert.are.equal(size, #manifest)
    end)

    it("下架后再提交保留待审包，不保留旧批准包", function()
        local next_digest = string.rep("b", 64)
        Store.ensure_directory(root .. "/echo/" .. next_digest)
        Store.ensure_directory(root .. "/unknown/.stage-abandoned")
        local documents = {
            echo = {
                removed = true,
                approved = { client = { digest = digest } },
                pending = { client = { digest = next_digest } }
            },
        }
        Store.prune_all(root, documents)
        Store.prune_all(root, documents)
        assert.is_nil(lfs.attributes(folder))
        assert.is_nil(lfs.attributes(root .. "/unknown/.stage-abandoned"))
        assert.are.equal("directory", lfs.attributes(root .. "/echo/" .. next_digest, "mode"))
    end)
end)
