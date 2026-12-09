local Scope = require("testkit.modules")
local names = require("k8s.names")

describe("sandbox_manager.driver_k8s", function()
    local scope, K8sDriver

    before_each(function()
        scope = Scope.new({
            skynet = { now = function() return 100 end, sleep = function() end },
            ["sandbox_manager.driver_k8s"] = false,
        })
        K8sDriver = require("sandbox_manager.driver_k8s")
    end)

    after_each(function()
        scope:restore()
    end)

    it("编译同生共死沙盒 Pod 清单：满足 VAP 全部约束（精确 PVC、无 Secret、@sha256、非 root 只读）", function()
        local digest_a = "registry.local:15000/ws@sha256:" .. string.rep("1", 64)
        local digest_b = "registry.local:15000/br@sha256:" .. string.rep("2", 64)
        local app_hash = names.app_hash("agent")
        local pod_name = "sb-" .. app_hash .. "-11223344-abcdef"
        local pod = K8sDriver.build_pod("skynet-agent", "skynet-agent-apps", {
            app_id = "agent",
            template_name = "workspace",
            lease_hash = "1122334455667788",
            subpath = "u1/projects-by-id/p1",
            display_name = "示例项目",
            template = {
                egress_ports = { 53, 80, 443 },
                containers = {
                    {
                        name = "runner",
                        image_id = digest_a,
                        user = "65532:65532",
                        workdir = "/workspace",
                        command = { "/usr/bin/sleep", "infinity" },
                        memory_mib = 2048,
                        tmpfs_mib = 512,
                        mount_app_volume = { mount_path = "/workspace", subpath_required = true },
                    },
                    {
                        name = "browser",
                        image_id = digest_b,
                        user = "65532:65532",
                        memory_mib = 1024,
                        shm_mib = 256,
                        tmpfs_mib = 256,
                    },
                },
            },
        }, pod_name)

        assert.are.equal("Pod", pod.kind)
        assert.are.equal("skynet-agent-apps", pod.metadata.namespace)
        assert.are.equal(pod_name, pod.metadata.name)
        assert.are.equal("sandbox", pod.metadata.labels["skynet.io/role"])
        assert.are.equal(app_hash, pod.metadata.labels["skynet.io/app-hash"])
        assert.are.equal("Never", pod.spec.restartPolicy)
        assert.is_false(pod.spec.automountServiceAccountToken)
        assert.is_false(pod.spec.enableServiceLinks)
        assert.are.equal(2, #pod.spec.containers)

        local runner, browser = pod.spec.containers[1], pod.spec.containers[2]
        assert.are.equal(digest_a, runner.image)
        assert.are.equal("53,80,443", runner.env[1].value)
        assert.is_true(runner.securityContext.readOnlyRootFilesystem)
        assert.is_true(runner.securityContext.runAsNonRoot)
        assert.are.equal(65532, runner.securityContext.runAsUser)
        assert.is_false(runner.securityContext.allowPrivilegeEscalation)
        assert.same({ "ALL" }, runner.securityContext.capabilities.drop)
        assert.are.equal("2048Mi", runner.resources.limits.memory)
        assert.is_nil(runner.pidsLimit)
        assert.is_nil(runner.resources.limits.pids)

        local saw_pvc = false
        for _, v in ipairs(pod.spec.volumes) do
            assert.is_nil(v.secret)
            if v.persistentVolumeClaim then
                assert.are.equal("vol-" .. app_hash, v.persistentVolumeClaim.claimName)
                saw_pvc = true
            end
        end
        assert.is_true(saw_pvc)

        assert.are.equal(digest_b, browser.image)
        assert.are.equal("1024Mi", browser.resources.limits.memory)
    end)

    it("拒绝未锁定 @sha256 摘要的沙盒镜像", function()
        assert.error_matches(function()
            K8sDriver.build_pod("skynet-agent", "skynet-agent-apps", {
                app_id = "agent",
                template_name = "workspace",
                lease_hash = "11223344",
                template = {
                    egress_ports = { 80 },
                    containers = {
                        { name = "runner", image_id = "agent-workspace:local" },
                    },
                },
            }, "sb-123456789012-11223344-abcdef")
        end, "@sha256")
    end)

    it("check_group 返回 alive/dead/unknown 三态，destroy_group 按租约标签删除并透出结果", function()
        local get_reply, get_err, del_calls, del_ok, del_err = nil, nil, {}, true, ""
        local driver_scope = Scope.new({
            skynet = { now = function() return 100 end, sleep = function() end },
            ["k8s.kubectl"] = {
                get_json = function() return get_reply, get_err end,
                delete = function(ns, resource, target, opts)
                    del_calls[#del_calls + 1] = { ns = ns, resource = resource, target = target, opts = opts }
                    return del_ok, del_err
                end,
            },
            ["sandbox_manager.driver_k8s"] = false,
        })
        local ok_test, test_err = pcall(function()
            local Driver = require("sandbox_manager.driver_k8s")
            local drv = Driver:new("skynet-agent", "skynet-agent-apps", 600)
            local handle = {
                pod_name = "sb-123456789012-11223344-abcdef",
                lease_hash = "1122334455667788",
                expected = { runner = true },
            }

            get_reply, get_err = {
                metadata = {},
                status = {
                    phase = "Running",
                    containerStatuses = {
                        { name = "runner", ready = true, state = { running = {} } },
                    },
                },
            }, nil
            assert.are.equal("alive", drv:check_group(handle))

            get_reply, get_err = nil, "not_found"
            assert.are.equal("dead", drv:check_group(handle))

            get_reply, get_err = {
                metadata = {},
                status = {
                    phase = "Running",
                    containerStatuses = {
                        { name = "runner", ready = false, state = { terminated = { reason = "Error" } } },
                    },
                },
            }, nil
            assert.are.equal("dead", drv:check_group(handle))

            get_reply, get_err = nil, "context deadline exceeded"
            assert.are.equal("unknown", drv:check_group(handle))

            get_reply, get_err = {
                metadata = {},
                status = { phase = "Unknown", containerStatuses = {} },
            }, nil
            assert.are.equal("unknown", drv:check_group(handle))

            local ok1 = drv:destroy_group("1122334455667788")
            assert.is_true(ok1)
            assert.are.equal(1, #del_calls)
            assert.are.equal("pod", del_calls[1].resource)
            assert.is_nil(del_calls[1].target)
            assert.are.equal(
                "skynet.io/sandbox-manager=skynet-agent,skynet.io/sandbox-lease=1122334455667788",
                del_calls[1].opts.selector
            )

            del_ok, del_err = false, "apiserver unavailable"
            local ok2, err2 = drv:destroy_group("1122334455667788")
            assert.is_false(ok2)
            assert.are.equal("apiserver unavailable", err2)
        end)
        driver_scope:restore()
        assert.is_true(ok_test, tostring(test_err))
    end)
end)
