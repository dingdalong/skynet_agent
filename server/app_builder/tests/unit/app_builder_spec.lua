local Scope = require("testkit.modules")
local lfs = require("lfs")
local mkdtemp = require("posix.stdlib").mkdtemp
local stat = require("posix.sys.stat")
local process_runner = require("helper.process_runner")

local SourceValidator = require("source_validator")
local IsolatedCompiler = require("isolated_compiler")
local LayerBuilder = require("layer_builder")

local function write_file(path, content)
    local parent = path:match("^(.+)/[^/]+$")
    if parent then SourceValidator.ensure_dir(parent) end
    local f <close> = assert(io.open(path, "wb"))
    assert(f:write(content))
    assert(f:flush())
end

local function git(cwd, args, extra_env)
    local env = {
        GIT_AUTHOR_NAME = "Dev",
        GIT_AUTHOR_EMAIL = "dev@skynet.local",
        GIT_COMMITTER_NAME = "Dev",
        GIT_COMMITTER_EMAIL = "dev@skynet.local",
        GIT_CONFIG_NOSYSTEM = "1",
        GIT_CONFIG_GLOBAL = "/dev/null",
    }
    if extra_env then
        for k, v in pairs(extra_env) do env[k] = v end
    end
    local ok, out, err = process_runner.exec_binary("/usr/bin/git", args, {
        cwd = cwd,
        env = env,
        timeout_ms = 30000,
    })
    assert(ok, "git " .. table.concat(args, " ") .. " failed: " .. tostring(err) .. " " .. tostring(out))
    return (out:gsub("%s+$", ""))
end

local function create_valid_app_files(dir, opts)
    opts = opts or {}
    local mem = opts.memory_mib or 256
    local egress = opts.egress == true
    local volume = opts.volume_mount_path
    local deploy_json = string.format([[{
  "schemaVersion": 1,
  "main": {
    "schema": "notes/schema.proto",
    "memoryMiB": %d,
    "egress": %s%s
  }
}
]], mem, tostring(egress), volume and string.format(',\n    "volume": { "mountPath": %q }', volume) or "")
    write_file(dir .. "/server/VERSION", "0.1.0\n")
    write_file(dir .. "/server/deploy.json", deploy_json)
    write_file(dir .. "/server/proto/notes/schema.proto", [[syntax = "proto3";
package skynet.agent.v1;
message NotesPingReq { string text = 1; }
message NotesPingRes { int32 ret = 1; string text = 2; }
]])
    write_file(dir .. "/server/src/service/notes/init.lua", [[local class = require("class")
local error_code = require("error_code")
local Service = class()
Service.commands = { handle_request = true, drain = true }
function Service:ctor() end
function Service:init() end
function Service:handle_request(_, _, name, args)
    if name == "NotesPingReq" then return { ret = error_code.succ, text = args.text or "pong" } end
    return { ret = error_code.invalid_param }
end
function Service:drain() return true end
return Service
]])
    write_file(dir .. "/server/tests/unit/notes_spec.lua", "return true\n")
    write_file(dir .. "/.gitignore", ".skynet-tasks/\n")
    write_file(dir .. "/README.md", "# Notes\n")
    if opts.with_client then
        write_file(dir .. "/client/manifest.json", [[{
  "schemaVersion": 1,
  "minimumHostVersion": 1,
  "stateVersion": 1,
  "id": "notes",
  "name": "云笔记",
  "version": "0.1.0",
  "description": "轻量云笔记测试应用",
  "store": {
    "category": "utilities",
    "introduction": "",
    "releaseNotes": "",
    "icon": "",
    "screenshots": []
  },
  "permissions": ["gateway"],
  "networkOrigins": [],
  "actions": {}
}
]])
        write_file(dir .. "/client/index.html", [[<!doctype html>
<html lang="zh-CN"><head><meta charset="UTF-8"><title>云笔记</title></head>
<body><div id="root"></div><script type="module" src="./src/view.tsx"></script></body></html>
]])
        write_file(dir .. "/client/src/runtime.ts", [[import { defineApp } from "@skynet/app-runtime";
import schema from "./protocol.json";
export default defineApp<{ ok: boolean; schemaKeys: number }>({
    initialState: () => ({ ok: true, schemaKeys: Object.keys(schema).length }),
    reduce: (state) => ({ state }),
});
]])
        write_file(dir .. "/client/src/view.tsx", [[import { createRoot } from "react-dom/client";
import { Text } from "@astryxdesign/core";
import { AppBoundary } from "@skynet/app-sdk/react";
function App() { return <Text>云笔记</Text>; }
createRoot(document.getElementById("root")!).render(<AppBoundary><App /></AppBoundary>);
]])
        -- 刻意放入被篡改的 tsconfig.json 与 protocol.json，验证平台忽略仓库副本并重生成
        write_file(dir .. "/client/tsconfig.json", '{"tampered":true}\n')
        write_file(dir .. "/client/src/protocol.json", '{"tampered":true,"nested":{}}\n')
    end
end

describe("App Builder 封闭构建器与共享源码白名单", function()
    local root
    before_each(function()
        root = assert(mkdtemp("/tmp/app-builder-spec-XXXXXX"))
    end)
    after_each(function()
        SourceValidator.remove_tree(root)
    end)

    it("强制校验 main 祖先关系：拒绝其他分支与悬空提交，放行 main 历史提交", function()
        local work = root .. "/repo-work"
        local bare = root .. "/remote.git"
        SourceValidator.ensure_dir(work)
        git(root, { "init", "--bare", bare })
        git(work, { "init", "-b", "main" })
        create_valid_app_files(work)
        git(work, { "add", "." })
        git(work, { "commit", "-m", "main c1" })
        local main_sha = git(work, { "rev-parse", "HEAD" })
        git(work, { "remote", "add", "origin", bare })
        git(work, { "push", "origin", "main" })

        -- 在另一分支构造额外提交并推到 refs/heads/evil（不在 main 祖先中）
        git(work, { "checkout", "-b", "evil" })
        write_file(work .. "/server/VERSION", "0.2.0\n")
        git(work, { "add", "." })
        git(work, { "commit", "-m", "evil branch commit" })
        local evil_sha = git(work, { "rev-parse", "HEAD" })
        git(work, { "push", "origin", "evil" })

        -- 模拟仅拉取 refs/heads/main 的本地裸仓校验
        local fetched = root .. "/fetched.git"
        git(root, { "init", "--bare", fetched })
        git(root, { "--git-dir=" .. fetched, "fetch", "--no-tags", bare, "+refs/heads/main:refs/remotes/origin/main" })
        local ok_main = process_runner.exec_binary("/usr/bin/git", {
            "--git-dir=" .. fetched, "merge-base", "--is-ancestor", main_sha, "refs/remotes/origin/main",
        })
        assert.is_true(ok_main)

        -- 即使把 evil 对象也导入对象库（模拟悬空提交/其他分支对象同在 Gitea 仓对象库），merge-base 仍必须拒绝！
        git(root, { "--git-dir=" .. fetched, "fetch", "--no-tags", bare, "+refs/heads/evil:refs/remotes/origin/evil" })
        local ok_evil = process_runner.exec_binary("/usr/bin/git", {
            "--git-dir=" .. fetched, "merge-base", "--is-ancestor", evil_sha, "refs/remotes/origin/main",
        })
        assert.is_false(ok_evil)
    end)

    it("extract_from_bare_repo 拦截白名单外夹带、软链(120000)与非法挂载路径(/mongo-config, /gitea-admin)", function()
        local work = root .. "/bad-work"
        SourceValidator.ensure_dir(work)
        git(work, { "init", "-b", "main" })
        create_valid_app_files(work)
        write_file(work .. "/client/package.json", '{"scripts":{"postinstall":"evil"}}\n')
        git(work, { "add", "." })
        git(work, { "commit", "-m", "smuggle package.json" })
        local sha1 = git(work, { "rev-parse", "HEAD" })

        assert.error_matches(function()
            SourceValidator.extract_from_bare_repo(work .. "/.git", sha1, root .. "/out1")
        end, "白名单外的文件路径")

        -- 移除 package.json，添加符号链接（Git mode 120000）
        os.remove(work .. "/client/package.json")
        SourceValidator.ensure_dir(work .. "/server/src/lualib")
        assert(process_runner.exec_binary("/bin/ln", { "-s", "/etc/passwd", work .. "/server/src/lualib/leak.lua" }))
        git(work, { "add", "-A" })
        git(work, { "commit", "-m", "smuggle symlink" })
        local sha2 = git(work, { "rev-parse", "HEAD" })

        assert.error_matches(function()
            SourceValidator.extract_from_bare_repo(work .. "/.git", sha2, root .. "/out2")
        end, "符号链接")

        -- deploy.json 禁止挂载 /mongo-config 与 /gitea-admin
        assert.error_matches(function()
            SourceValidator.validate_deploy_json(
                '{"schemaVersion":1,"main":{"schema":"notes/schema.proto","volume":{"mountPath":"/mongo-config"}}}'
            )
        end, "不允许挂载系统或平台目录")
        assert.error_matches(function()
            SourceValidator.validate_deploy_json(
                '{"schemaVersion":1,"main":{"schema":"notes/schema.proto","volume":{"mountPath":"/gitea-admin/sub"}}}'
            )
        end, "不允许挂载系统或平台目录")
    end)

    it("在真实扩展 git-sandbox 中编译全栈应用（重生成 protocol.json 覆盖篡改副本，并阻断读取凭据目录）", function()
        local work = root .. "/fullstack-work"
        SourceValidator.ensure_dir(work)
        git(work, { "init", "-b", "main" })
        create_valid_app_files(work, { with_client = true })
        git(work, { "add", "." })
        git(work, { "commit", "-m", "valid fullstack" })
        local sha = git(work, { "rev-parse", "HEAD" })

        local src_dir = root .. "/extracted-src"
        local extracted = SourceValidator.extract_from_bare_repo(work .. "/.git", sha, src_dir)
        -- 篡改的 client/tsconfig.json 与 client/src/protocol.json 必须留在 ignored，不进入 src_dir！
        assert.is_nil(lfs.attributes(src_dir .. "/client/tsconfig.json"))
        assert.is_nil(lfs.attributes(src_dir .. "/client/src/protocol.json"))
        assert.is_nil(lfs.attributes(src_dir .. "/server/tests"))
        assert.is_true(#extracted.ignored_files >= 4)

        -- 准备独立凭据目录，验证 git-sandbox 彻底阻断子进程读取该凭据文件与发起 TCP 外连
        local secret_dir = root .. "/creds"
        write_file(secret_dir .. "/push.token", "SUPER_SECRET_BOT_TOKEN")
        local compile_dir = root .. "/compile"
        SourceValidator.ensure_dir(compile_dir)
        local env = IsolatedCompiler.sandbox_env(compile_dir)
        local ok_read_secret = IsolatedCompiler.run_sandboxed(
            "/usr/local/libexec/git-sandbox",
            { "/opt/skynet-sdk-app", "/opt/skynet/client" },
            { compile_dir },
            { "/bin/cat", secret_dir .. "/push.token" },
            { cwd = compile_dir, env = env, timeout_ms = 5000 }
        )
        assert.is_false(ok_read_secret)

        -- 运行真实服务端协议/模块校验 + 前端 Vite/Astryx 封闭编译（都在 git-sandbox 内完成）
        local meta = SourceValidator.validate_metadata(src_dir, "notes")
        local compiled = IsolatedCompiler.compile(src_dir, compile_dir, meta, {
            sdk_app_root = "/opt/skynet-sdk-app",
            client_toolchain_root = "/opt/skynet/client",
            client_toolchain_bin = "/usr/local/bin/skynet-client-toolchain",
            git_sandbox_bin = "/usr/local/libexec/git-sandbox",
            compile_timeout_ms = 120000,
        })
        assert.are.equal("云笔记", compiled.name)
        assert.are.equal("file", lfs.attributes(compiled.bundle_dir .. "/client/runtime.js", "mode"))
        assert.are.equal("file", lfs.attributes(compiled.bundle_dir .. "/client/ui/index.html", "mode"))
        -- 校验打包出的 runtime.js 包含真实生成的 NotesPingReq，绝无篡改标记 "tampered"
        local rt_file <close> = assert(io.open(compiled.bundle_dir .. "/client/runtime.js", "rb"))
        local rt_code = assert(rt_file:read("a"))
        assert.is_truthy(rt_code:find("NotesPingReq", 1, true))
        assert.is_nil(rt_code:find("tampered", 1, true))

        -- 叠层 tar 构建正常
        local layer_tar = root .. "/layer.tar"
        local layer_stats = LayerBuilder.build_layer(compiled.bundle_dir, layer_tar)
        assert.is_true(layer_stats.files >= 6)
    end)

    it("AppBuilder:build_from_git 单向 RPC：超额直返不编译不推镜、两步独立 crane 凭据隔离、并发满返回繁忙", function()
        local scope = Scope.new({
            skynet = {
                now = function() return 100 end,
                timeout = function() end,
                wait = function() end,
                wakeup = function() end,
            },
            ["skynet.cluster"] = { register = function() end },
            ["platform.nodes"] = { key = function() return "cluster-secret" end },
            log = { info = function() end, failure = function() end },
            ["app_builder"] = false,
            ["etc.cfg"] = {
                app_builder = {
                    project = "skynet-agent",
                    base_image = "registry.skynet-registry.svc:15000/skynet-platform-sdk-app:local",
                    sdk_app_root = "/opt/skynet-sdk-app",
                    client_toolchain_root = "/opt/skynet/client",
                    client_toolchain_bin = "/usr/local/bin/skynet-client-toolchain",
                    git_sandbox_bin = "/usr/local/libexec/git-sandbox",
                    crane_insecure = true,
                    max_concurrent_builds = 1,
                    build_timeout_ms = 180000,
                    git_timeout_ms = 60000,
                    compile_timeout_ms = 120000,
                },
            },
        })
        finally(function() scope:restore() end)

        local AppBuilder = require("app_builder")
        assert.is_true(AppBuilder.commands and AppBuilder.commands.build_from_git)
        local compile_called = 0
        local append_calls = {}
        local push_calls = {}
        local src_mem = 256
        local builder = AppBuilder:new({
            key = "cluster-secret",
            fetch_fn = function(work_dir)
                local src_dir = work_dir .. "/src"
                create_valid_app_files(src_dir, { memory_mib = src_mem })
                return { src_dir = src_dir, build_files = {}, ignored_files = {}, total_bytes = 100 }
            end,
            compile_fn = function(src_dir, compile_dir)
                compile_called = compile_called + 1
                local bundle = compile_dir .. "/bundle"
                SourceValidator.ensure_dir(bundle .. "/proto/notes")
                SourceValidator.ensure_dir(bundle .. "/src/service/notes")
                write_file(bundle .. "/deploy.json", io.open(src_dir .. "/server/deploy.json", "rb"):read("a"))
                write_file(bundle .. "/VERSION", "0.1.0\n")
                write_file(bundle .. "/proto/notes/schema.proto", "syntax = \"proto3\";\n")
                write_file(bundle .. "/src/service/notes/init.lua", "return {}\n")
                return { bundle_dir = bundle, name = "云笔记" }
            end,
            crane_append_to_file = function(base, layer, new_tag, out_tar, opts)
                append_calls[#append_calls + 1] = {
                    base = base,
                    new_tag = new_tag,
                    insecure = opts.insecure,
                    docker_config = opts.env and opts.env.DOCKER_CONFIG,
                }
                write_file(out_tar, "fake-oci-tar")
                return out_tar
            end,
            crane_push = function(_, new_tag, opts)
                local auth_file = opts.env and opts.env.DOCKER_CONFIG and (opts.env.DOCKER_CONFIG .. "/config.json")
                local raw_auth = auth_file and assert(io.open(auth_file, "rb")):read("a") or ""
                push_calls[#push_calls + 1] = {
                    new_tag = new_tag,
                    insecure = opts.insecure,
                    docker_config = opts.env and opts.env.DOCKER_CONFIG,
                    raw_auth = raw_auth,
                }
                return "gitea.example.com/skynet-apps/notes@sha256:" .. string.rep("d", 64)
            end,
        })

        local base_req = {
            app_id = "notes",
            build_id = "b1",
            commit_sha = string.rep("a", 40),
            repo_url = "https://gitea.example.com/skynet-apps/notes.git",
            registry_host = "gitea.example.com",
            org = "skynet-apps",
            git_username = "bot-11223344-notes",
            git_token = "git-tok",
            push_username = "bot-push-11223344",
            push_token = "push-tok",
            gitea_insecure = false,
            test_quota = { max_memory_mib = 512, allow_egress = false, allow_volume = false },
        }

        -- 1. 错误集群凭据直接拒绝
        local bad_key = builder:build_from_git({}, "wrong-key", base_req, { skynet = false })
        assert.is_false(bad_key.ok)

        -- 2. 超出 test_quota 直返 quota_exceeded，绝不编译、绝不推镜
        src_mem = 1024
        local over_res = builder:build_from_git({}, "cluster-secret", base_req, { skynet = false })
        assert.is_true(over_res.ok)
        assert.are.equal("quota_exceeded", over_res.status)
        assert.are.equal(1024, over_res.deploy.memory_mib)
        assert.are.equal(0, compile_called)
        assert.are.equal(0, #append_calls)
        assert.are.equal(0, #push_calls)

        -- 3. 额度充足：平台仓 append_to_file(insecure=true, /registry-auth) 与 Gitea push(insecure=false, bot-push 临时 auth) 彻底隔离
        src_mem = 256
        local ok_res = builder:build_from_git({}, "cluster-secret", base_req, { skynet = false })
        assert.is_true(ok_res.ok)
        assert.are.equal("built", ok_res.status)
        assert.are.equal("notes", ok_res.app_id)
        assert.are.equal("b1", ok_res.build_id)
        assert.are.equal(string.rep("a", 40), ok_res.commit_sha)
        assert.are.equal("云笔记", ok_res.name)
        assert.are.equal(1, #append_calls)
        assert.are.equal("/registry-auth", append_calls[1].docker_config)
        assert.is_true(append_calls[1].insecure)
        assert.are.equal(1, #push_calls)
        assert.is_false(push_calls[1].insecure)
        assert.are.not_equal("/registry-auth", push_calls[1].docker_config)
        assert.matches("gitea.example.com", push_calls[1].raw_auth, 1, true)
        -- 临时推镜凭据目录构建结束后立即销毁
        assert.is_nil(lfs.attributes(push_calls[1].docker_config))

        -- 4. HTTPS Gitea 严禁开启 gitea_insecure=true
        local bad_tls_req = table.deep_copy(base_req)
        bad_tls_req.gitea_insecure = true
        local bad_tls = builder:build_from_git({}, "cluster-secret", bad_tls_req, { skynet = false })
        assert.is_false(bad_tls.ok)
        assert.matches("禁止跳过 TLS", bad_tls.error)

        -- 5. 达到并发上限直接返回繁忙
        builder.active_builds = 1
        local busy_res = builder:build_from_git({}, "cluster-secret", base_req, { skynet = false })
        assert.is_false(busy_res.ok)
        assert.is_true(busy_res.busy)

        -- 6. 总时长预算耗尽时在推镜前中止，绝不推送孤儿镜像
        builder.active_builds = 0
        local fake_clock = 0
        local orig_compile = builder.compile_fn
        local push_before = #push_calls
        builder.compile_fn = function(...)
            fake_clock = 185000
            return orig_compile(...)
        end
        local timeout_res = builder:build_from_git({}, "cluster-secret", base_req, {
            skynet = false,
            now_ms = function() return fake_clock end,
        })
        assert.is_false(timeout_res.ok)
        assert.matches("构建总耗时已达上限", timeout_res.error, 1, true)
        assert.are.equal(push_before, #push_calls)
    end)

    it("source_validator 使用正确 max_bytes(+1) 拦截截断的 ls-tree 输出并拒绝缺末尾 NUL 记录", function()
        -- 1. 缺少末尾 NUL 分隔符的不完整记录必须报错拒绝
        assert.error_matches(function()
            SourceValidator.parse_ls_tree_z(
                "100644 blob " .. string.rep("a", 40) .. " 10\tserver/VERSION"
            )
        end, "缺少末尾 NUL")

        -- 2. ls_tree_max_bytes 通过 max_bytes = limit + 1 实际生效，超限时直接报错拒绝截断解析
        local repo_work = root .. "/lstree-limit-repo"
        SourceValidator.ensure_dir(repo_work)
        git(repo_work, { "init", "-b", "main" })
        write_file(repo_work .. "/server/VERSION", "0.1.0\n")
        write_file(repo_work .. "/server/deploy.json", '{"schemaVersion":1,"main":{"schema":"demo/schema.proto"}}\n')
        git(repo_work, { "add", "." })
        git(repo_work, { "commit", "-m", "init" })
        local sha = git(repo_work, { "rev-parse", "HEAD" })

        local out_dir = root .. "/lstree-limit-out"
        assert.error_matches(function()
            SourceValidator.extract_from_bare_repo(repo_work .. "/.git", sha, out_dir, {
                skynet = false,
                ls_tree_max_bytes = 32,
            })
        end, "文件树输出超出大小上限")
    end)
end)
