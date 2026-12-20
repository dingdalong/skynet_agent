local skynet = require("skynet")
local config = require("integration.config")

local probes = {
    allocate_ports = { isolated_only = false },
    agent_gateway_probe = { isolated_only = true },
    local_agent_probe = { isolated_only = false },
    fake_llm_server = { isolated_only = false },
    service_control_probe = { isolated_only = true },
    http_stream_probe = { isolated_only = true },
}

local function assert_isolated_probe_env(probe_name)
    local project = config.app_project or ""
    assert(project:match("^skynet%-test%-[a-z0-9%-]+$"),
        string.format("探针 %s 仅允许在 skynet-test-* 隔离测试环境中运行（当前 APP_PROJECT=%q），禁止直连日常部署",
            probe_name, project))
    assert(type(config.admin_username) == "string" and config.admin_username ~= "",
        "缺少 SKYNET_TEST_ADMIN_USERNAME（请先加载 server/tests/integration/test_accounts.sh）")
    assert(type(config.admin_password) == "string" and config.admin_password ~= "",
        "缺少 SKYNET_TEST_ADMIN_PASSWORD（请先加载 server/tests/integration/test_accounts.sh）")
    assert(type(config.user_username) == "string" and config.user_username ~= "",
        "缺少 SKYNET_TEST_USERNAME（请先加载 server/tests/integration/test_accounts.sh）")
    assert(type(config.user_password) == "string" and config.user_password ~= "",
        "缺少 SKYNET_TEST_PASSWORD（请先加载 server/tests/integration/test_accounts.sh）")
end

skynet.start(function()
    if config.probe ~= "fake_llm_server" then
        skynet.timeout(18000, function()
            io.stderr:write("集成测试总超时 probe=", config.probe, " mode=", config.mode, "\n")
            os.exit(1)
        end)
    end
    local ok, failure = xpcall(function()
        local meta = assert(probes[config.probe], "未知测试探针: " .. config.probe)
        if meta.isolated_only then
            assert_isolated_probe_env(config.probe)
        end
        if config.probe ~= "fake_llm_server" and config.probe ~= "allocate_ports" then
            require("helper.protobuf").load("../../common/proto")
            require("pb").option("enum_as_value")
        end
        require("integration." .. config.probe).run(config)
    end, debug.traceback)
    if not ok then io.stderr:write(tostring(failure), "\n") end
    os.exit(ok and 0 or 1)
end)
