local Policy = require("policy")

describe("sandbox_manager 鉴权与 mountSubpaths / release_confirm 校验", function()
    local policies

    before_each(function()
        policies = {
            agent = {
                app_id = "agent",
                token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                volume_name = "skynet-agent_vol_agent",
                sandboxes = {
                    max_concurrent = 4,
                    templates = {
                        workspace = {
                            idle_timeout_seconds = 300,
                            egress = true,
                            egress_ports = { 53, 80, 443 },
                            containers = {
                                {
                                    name = "runner",
                                    image = "agent-workspace:local",
                                    image_id = "sha256:1111",
                                    user = "65532:65532",
                                    mount_app_volumes = {
                                        {
                                            name = "workspace",
                                            mount_path = "/workspace",
                                            subpath_required = true,
                                            read_only = false,
                                        },
                                    },
                                },
                                {
                                    name = "browser",
                                    image = "agent-browser:local",
                                    image_id = "sha256:2222",
                                    user = "65532:65532",
                                },
                            },
                            channels = {
                                exec = { container = "runner", argv = { "/bin/true" } },
                                browser = { container = "browser", argv = { "node", "/opt/skynet/browser/bridge.mjs" } },
                            },
                        },
                        ["codex-ro"] = {
                            idle_timeout_seconds = 300,
                            egress = true,
                            egress_ports = { 53, 80, 443 },
                            containers = {
                                {
                                    name = "runner",
                                    image = "agent-workspace:local",
                                    image_id = "sha256:1111",
                                    user = "65532:65532",
                                    mount_app_volumes = {
                                        { name = "workspace",  mount_path = "/workspace",  subpath_required = true, read_only = true },
                                        { name = "cli-state",  mount_path = "/cli-state",  subpath_required = true, read_only = false },
                                        { name = "proj-state", mount_path = "/proj-state", subpath_required = true, read_only = false },
                                    },
                                },
                            },
                            channels = {
                                kernel = { container = "runner", argv = { "/bin/true" } },
                            },
                        },
                    },
                },
            },
        }
    end)

    it("严格校验 subpath 字符集与路径边界", function()
        assert.is_true(Policy.valid_subpath("aa/projects-by-id/1111_2222"))
        assert.is_true(Policy.valid_subpath("aa/project-cli-state/1111/codex"))
        assert.is_true(Policy.valid_subpath("proj-1"))
        for _, bad in ipairs({
            "",
            "/",
            "/leading",
            "trailing/",
            "a//b",
            "../escape",
            "a/../b",
            "Upper/Case",
            "has space",
            "has.dot",
            string.rep("a", 257),
        }) do
            assert.is_false(Policy.valid_subpath(bad), "应拒绝 subpath: " .. bad)
        end
    end)

    it("通过合法 mountSubpaths 鉴权并拒绝旧 subpath、缺失/越权挂点、伪造令牌、未知模板、未知通道与非法路径", function()
        local auth = Policy.authorize(policies, {
            app_id = "agent",
            token = policies.agent.token,
            template = "workspace",
            lease_key = "aa/projects-by-id/1111:project/1111",
            mountSubpaths = { workspace = "aa/projects-by-id/1111" },
            channel = "exec",
            display_name = "测试项目\n",
        })
        assert.are.equal("exec", auth.op)
        assert.are.equal("agent", auth.app_id)
        assert.are.equal("测试项目", auth.display_name)
        assert.same({ workspace = "aa/projects-by-id/1111" }, auth.mount_subpaths)
        assert.is_string(auth.lease_hash)

        local multi_auth = Policy.authorize(policies, {
            app_id = "agent",
            token = policies.agent.token,
            template = "codex-ro",
            lease_key = "aa/projects-by-id/1111:project/1111",
            mountSubpaths = {
                workspace = "aa/projects-by-id/1111",
                ["cli-state"] = "aa/cli-state/codex",
                ["proj-state"] = "aa/project-cli-state/1111/codex",
            },
            channel = "kernel",
        })
        assert.same({
            workspace = "aa/projects-by-id/1111",
            ["cli-state"] = "aa/cli-state/codex",
            ["proj-state"] = "aa/project-cli-state/1111/codex",
        }, multi_auth.mount_subpaths)

        -- 拒绝旧 subpath 字段
        assert.error_matches(function()
            Policy.authorize(policies, {
                app_id = "agent",
                token = policies.agent.token,
                template = "workspace",
                lease_key = "k1",
                subpath = "aa/p1",
                channel = "exec",
            })
        end, "mountSubpaths")

        -- 拒绝缺少必填挂点
        assert.error_matches(function()
            Policy.authorize(policies, {
                app_id = "agent",
                token = policies.agent.token,
                template = "codex-ro",
                lease_key = "k1",
                mountSubpaths = { workspace = "aa/p1", ["cli-state"] = "aa/cli-state/codex" },
                channel = "kernel",
            })
        end, "缺少必填沙盒挂载子路径")

        -- 拒绝未在白名单中声明的额外挂点
        assert.error_matches(function()
            Policy.authorize(policies, {
                app_id = "agent",
                token = policies.agent.token,
                template = "workspace",
                lease_key = "k1",
                mountSubpaths = { workspace = "aa/p1", extra = "aa/p2" },
                channel = "exec",
            })
        end, "白名单")

        assert.error_matches(function()
            Policy.authorize(policies, {
                app_id = "agent",
                token = "forged-token",
                template = "workspace",
                lease_key = "k1",
                mountSubpaths = { workspace = "aa/p1" },
                channel = "exec",
            })
        end, "令牌无效")

        assert.error_matches(function()
            Policy.authorize(policies, {
                app_id = "agent",
                token = policies.agent.token,
                template = "unknown",
                lease_key = "k1",
                mountSubpaths = { workspace = "aa/p1" },
                channel = "exec",
            })
        end, "模板未授权")

        assert.error_matches(function()
            Policy.authorize(policies, {
                app_id = "agent",
                token = policies.agent.token,
                template = "workspace",
                lease_key = "k1",
                mountSubpaths = { workspace = "aa/p1" },
                channel = "shell_root",
            })
        end, "通道未授权")

        assert.error_matches(function()
            Policy.authorize(policies, {
                app_id = "agent",
                token = policies.agent.token,
                template = "workspace",
                lease_key = "k1",
                mountSubpaths = { workspace = "../etc" },
                channel = "exec",
            })
        end, "子路径非法")
    end)

    it("严检 release_confirm 的 pod_name 与 pod_uid", function()
        local auth = Policy.authorize(policies, {
            op = "release_confirm",
            app_id = "agent",
            token = policies.agent.token,
            template = "codex-ro",
            lease_key = "k1",
            pod_name = "sb-d4f0bc5a29de-11223344-a1b2c3",
            pod_uid = "550e8400-e29b-41d4-a716-446655440000",
        })
        assert.are.equal("release_confirm", auth.op)
        assert.are.equal("sb-d4f0bc5a29de-11223344-a1b2c3", auth.pod_name)
        assert.are.equal("550e8400-e29b-41d4-a716-446655440000", auth.pod_uid)

        assert.error_matches(function()
            Policy.authorize(policies, {
                op = "release_confirm",
                app_id = "agent",
                token = policies.agent.token,
                template = "codex-ro",
                lease_key = "k1",
                pod_name = "app-d4f0bc5a29de-1",
                pod_uid = "uid-1",
            })
        end, "pod_name")

        assert.error_matches(function()
            Policy.authorize(policies, {
                op = "release_confirm",
                app_id = "agent",
                token = policies.agent.token,
                template = "codex-ro",
                lease_key = "k1",
                pod_name = "sb-d4f0bc5a29de-11223344-a1b2c3",
                pod_uid = "",
            })
        end, "pod_uid")
    end)

    it("中文 display_name 按 UTF-8 字符边界截断保持合法编码，op 仅在 nil 时默认 exec（拒绝 false）", function()
        -- 50 个中文字符共 150 字节 -> 截断至 <= 128 字节且仍为合法 UTF-8（42 字 = 126 字节）
        local long_cn = string.rep("中", 50)
        local sanitized = Policy.sanitize_display_name(long_cn)
        assert.is_string(sanitized)
        assert.is_true(#sanitized <= 128)
        assert.are.equal(42, utf8.len(sanitized))

        assert.error_matches(function()
            Policy.authorize(policies, {
                op = false,
                app_id = "agent",
                token = policies.agent.token,
                template = "workspace",
                lease_key = "k1",
                mountSubpaths = { workspace = "aa/p1" },
                channel = "exec",
            })
        end, "不支持的沙盒操作")
    end)
end)
