local Filter = require("platform.app_source_filter")

describe("共享子应用源码过滤规则（platform.app_source_filter）", function()
    it("三类白名单分类正确：入构建、留仓忽略（含脚手架生成文件）与一律拒收", function()
        -- 入构建白名单
        local build_paths = {
            "server/deploy.json",
            "server/VERSION",
            "server/proto/notes/schema.proto",
            "server/src/service/notes/init.lua",
            "server/src/lualib/notes/store.lua",
            "client/manifest.json",
            "client/index.html",
            "client/src/runtime.ts",
            "client/src/view.tsx",
            "client/src/styles.css",
            "client/src/data.json",
            "client/store/icon.png",
            "client/store/screenshots/01.webp",
        }
        for _, path in ipairs(build_paths) do
            local category = Filter.classify(path)
            assert.are.equal("build", category, "expected build: " .. path)
        end
        assert.is_true(Filter.is_reviewable_text("server/deploy.json"))
        assert.is_true(Filter.is_reviewable_text("client/src/view.tsx"))
        assert.is_false(Filter.is_reviewable_text("client/store/icon.png"))

        -- 留仓忽略白名单（脚手架生成的 tsconfig.json 与 protocol.json 必须被忽略而非拒收）
        local ignored_paths = {
            "client/tsconfig.json",
            "client/src/protocol.json",
            "README.md",
            "AGENTS.md",
            ".gitignore",
            "server/tests/unit/notes_spec.lua",
        }
        for _, path in ipairs(ignored_paths) do
            local category = Filter.classify(path)
            assert.are.equal("ignored", category, "expected ignored: " .. path)
            assert.is_false(Filter.is_reviewable_text(path))
        end

        -- 夹带配置、脚本、环境变量、预编译产物与非法扩展名一律拒收
        local rejected_paths = {
            "client/package.json",
            "client/vite.config.ts",
            "client/postcss.config.js",
            "client/tailwind.config.js",
            "client/.env",
            "client/.env.production",
            "client/public/evil.js",
            "client/runtime.js",
            "client/ui/index.html",
            "client/src/hack.js",
            "client/src/hack.mjs",
            "client/store/hack.svg",
            "server/src/service/notes/hack.sh",
            "server/proto/notes/hack.lua",
            "server/Dockerfile",
            ".github/workflows/ci.yml",
            "../escape.lua",
            "/abs/path.lua",
        }
        for _, path in ipairs(rejected_paths) do
            local category = Filter.classify(path)
            assert.are.equal("reject", category, "expected reject: " .. path)
        end
    end)

    it("filter_git_tree 拒绝符号链接（120000）、子模块（160000）与大小写冲突，保证编译与审查清单一致", function()
        assert.error_matches(function()
            Filter.filter_git_tree({
                { mode = "120000", oid = string.rep("a", 40), path = "server/src/lualib/link.lua" },
            })
        end, "符号链接")

        assert.error_matches(function()
            Filter.filter_git_tree({
                { mode = "160000", oid = string.rep("b", 40), path = "client/src/sub" },
            })
        end, "子模块")

        assert.error_matches(function()
            Filter.filter_git_tree({
                { mode = "100644", oid = string.rep("1", 40), path = "client/src/App.tsx" },
                { mode = "100644", oid = string.rep("2", 40), path = "client/src/app.tsx" },
            })
        end, "大小写冲突")

        local filtered = Filter.filter_git_tree({
            { mode = "100644", oid = "1", path = "client/tsconfig.json" },
            { mode = "100644", oid = "2", path = "client/src/protocol.json" },
            { mode = "100644", oid = "3", path = "client/src/view.tsx" },
            { mode = "100644", oid = "4", path = "client/store/icon.png" },
            { mode = "100644", oid = "5", path = "server/deploy.json" },
            { mode = "100644", oid = "6", path = "server/VERSION" },
            { mode = "100644", oid = "7", path = "server/src/service/demo/init.lua" },
            { mode = "100644", oid = "8", path = "server/tests/unit/demo_spec.lua" },
        })

        assert.are.equal(5, #filtered.build)
        assert.are.equal(4, #filtered.reviewable)
        assert.are.equal(3, #filtered.ignored)
        -- 审查顺序：deploy.json → VERSION → service → client/src
        assert.are.equal("server/deploy.json", filtered.reviewable[1].path)
        assert.are.equal("server/VERSION", filtered.reviewable[2].path)
        assert.are.equal("server/src/service/demo/init.lua", filtered.reviewable[3].path)
        assert.are.equal("client/src/view.tsx", filtered.reviewable[4].path)
    end)

    it("truncate_path 按 UTF-8 字符边界安全截断超长中文路径", function()
        local long_cn = "server/src/lualib/" .. string.rep("中文模块", 11) .. ".lua"
        assert.is_true(#long_cn > 128)
        local truncated = Filter.truncate_path(long_cn, 128)
        assert.is_true(#truncated <= 128)
        assert.is_truthy(utf8.len(truncated))
        assert.are.equal("...", truncated:sub(-3))
    end)
end)
