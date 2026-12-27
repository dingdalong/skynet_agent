require("platform.app_host").start(function(node, workers)
    local skynet = require("skynet")
    local rpc = require("rpc")
    local error_code = require("error_code")
    local Pool = require("helper.service_pool")
    local config = require("etc.cfg").agent
    local Workspace = require("agent.workspace")
    local log = require("log")
    if config and config.tools and config.tools.workspace_root then
        local ok, err = pcall(Workspace.clean_tmp, config.tools.workspace_root)
        if not ok then
            log.failure("agent", "clean_tmp", err)
        end
    end
    node:launch("llm_limiter", 1, nil, ".llm_limiter")
    node:launch("ai_reviewer", 1, nil, ".ai_reviewer")

    -- 在独立协程内异步等待 `.app_endpoint` 就绪，按批执行 4 来源去重扫描并按 Pool.slot 分派到对应工作服务恢复。
    if type(workers) == "table" and #workers > 0 then
        skynet.fork(function()
            local endpoint
            for _ = 1, 300 do
                endpoint = skynet.localname(".app_endpoint")
                if endpoint then break end
                skynet.sleep(10)
            end
            if not endpoint then
                log.failure("agent", "workflow_boot_recovery", ".app_endpoint 等待就绪超时")
                return
            end
            local batch_size = (config and config.workflow and config.workflow.recovery_batch_size) or 100
            local cursor = nil
            local total_users = 0
            while true do
                local code, batch = rpc.call_timeout(300, ".database", "scan_workflow_recovery_batch", cursor, batch_size)
                if code ~= error_code.succ or type(batch) ~= "table" then
                    log.failure("agent", "workflow_boot_recovery_scan", tostring(code))
                    return
                end
                local users = type(batch.users) == "table" and batch.users or {}
                if #users > 0 then
                    local buckets = {}
                    for _, item in ipairs(users) do
                        if type(item.username) == "string" and item.username ~= "" then
                            local slot = Pool.slot(item.username, #workers)
                            buckets[slot] = buckets[slot] or {}
                            buckets[slot][#buckets[slot] + 1] = item
                        end
                    end
                    for slot, group in pairs(buckets) do
                        local rcode, res = rpc.call_timeout(600, workers[slot], "recover_workflows", endpoint, group)
                        if rcode ~= error_code.succ then
                            log.failure("agent", "workflow_boot_recovery_dispatch slot=" .. tostring(slot),
                                tostring(rcode))
                        elseif type(res) == "table" and res.stopped then
                            return
                        end
                    end
                    total_users = total_users + #users
                end
                if not batch.next_cursor or batch.next_cursor == "" then
                    break
                end
                cursor = batch.next_cursor
            end
            if total_users > 0 then
                log.info("agent", "workflow_boot_recovery", "已完成工作台开机恢复 users=%d", total_users)
            end
        end)
    end
end)
