local Scope = require("testkit.modules")
local protobuf = require("helper.protobuf")
local Protocol = require("network.protocol")
local error_code = require("error_code")

describe("任务 2.3：AgentWorkflow* 与 session.proto 协议校验及处理器全量映射", function()
    it("加载 agent/schema.proto 通过严格前缀校验并可编解码全部工作台协议与 scope/project_id 字段", function()
        local scope = Scope.new({
            skynet = { now = function() return 100 end },
            log = { info = function() end, failure = function() end },
            ["agent.handler"] = false,
            ["agent.model_provider"] = {},
        })
        local ok_run, run_err = pcall(function()
            local handler = require("agent.handler")
            protobuf.load("../../common/proto", "agent/schema.proto")
            local codec = Protocol:new()
            codec:init("agent")
            codec:validate()

            -- 1. 核对 handler.REQUEST 已覆盖全部 25 个 AgentWorkflow*Req
            local expected_reqs = {
                "AgentWorkflowProjectListReq",
                "AgentWorkflowProjectDetailReq",
                "AgentWorkflowProjectCreateReq",
                "AgentWorkflowProjectUpdateReq",
                "AgentWorkflowProjectApproveProposalReq",
                "AgentWorkflowProjectArchiveReq",
                "AgentWorkflowProjectDeleteReq",
                "AgentWorkflowPlannerOpenReq",
                "AgentWorkflowMilestoneCreateReq",
                "AgentWorkflowMilestoneUpdateReq",
                "AgentWorkflowTaskCreateReq",
                "AgentWorkflowTaskUpdateReq",
                "AgentWorkflowTaskApproveReq",
                "AgentWorkflowTaskPauseReq",
                "AgentWorkflowTaskResumeReq",
                "AgentWorkflowTaskConfirmStartReq",
                "AgentWorkflowTaskAcceptReq",
                "AgentWorkflowTaskRejectAcceptanceReq",
                "AgentWorkflowTaskRequestChangeReq",
                "AgentWorkflowTaskRecoverNeedsHumanReq",
                "AgentWorkflowTaskRetryDestroyReq",
                "AgentWorkflowTaskSplitReq",
                "AgentWorkflowTaskDropReq",
                "AgentWorkflowProposalApproveReq",
                "AgentWorkflowProposalRejectReq",
            }
            for _, name in ipairs(expected_reqs) do
                assert.is_function(handler.REQUEST[name], "handler 缺少处理器: " .. name)
            end

            -- 2. 验证 AgentProject.scope / SessionState.scope / ChatSession.project_id / AgentSessionSearchReq.scope 编解码
            local enc_proj = protobuf.encode("skynet.agent.v1.AgentProject", {
                id = "project/abc",
                cloud_project = "游戏开发",
                display_name = "游戏开发",
                scope = "workbench",
            })
            local dec_proj = protobuf.decode("skynet.agent.v1.AgentProject", enc_proj)
            assert.are.equal("workbench", dec_proj.scope)
            assert.are.equal("project/abc", dec_proj.id)

            local enc_sess = protobuf.encode("skynet.agent.v1.ChatSession", {
                project_id = "project/abc",
                cloud_project = "游戏开发",
                session = {
                    id = "s-1",
                    title = "规划指挥官",
                    scope = "workbench",
                    workflow_role = "planner",
                    workflow_project_id = "wp-1",
                    workflow_task_id = "",
                },
            })
            local dec_sess = protobuf.decode("skynet.agent.v1.ChatSession", enc_sess)
            assert.are.equal("project/abc", dec_sess.project_id)
            assert.are.equal("workbench", dec_sess.session.scope)
            assert.are.equal("planner", dec_sess.session.workflow_role)
            assert.are.equal("wp-1", dec_sess.session.workflow_project_id)

            local enc_search = protobuf.encode("skynet.agent.v1.AgentSessionSearchReq", {
                query = "像素",
                limit = 10,
                scope = "workbench",
            })
            local dec_search = protobuf.decode("skynet.agent.v1.AgentSessionSearchReq", enc_search)
            assert.are.equal("workbench", dec_search.scope)

            local enc_hit = protobuf.encode("skynet.agent.v1.SessionSearchHit", {
                session_id = "s-1",
                title = "规划",
                cloud_project = "游戏开发",
                project_id = "project/abc",
                snippet = "像素",
                matched_at = 1700000000000,
            })
            local dec_hit = protobuf.decode("skynet.agent.v1.SessionSearchHit", enc_hit)
            assert.are.equal("project/abc", dec_hit.project_id)

            -- 3. 验证核心工作台请求/响应/推送消息双向编解码
            local enc_create = protobuf.encode("skynet.agent.v1.AgentWorkflowProjectCreateReq", {
                name = "2D RPG",
                proposal_doc = "# 立项书",
                confirm_before_implement = true,
                role_bindings = {
                    { role = "drafter",  kernel_type = "agy",   model_id = "gemini-neon", reasoning_effort = "high" },
                    { role = "reviewer", kernel_type = "codex", model_id = "gpt-5.4",     fast_mode = true },
                },
            })
            local dec_create = protobuf.decode("skynet.agent.v1.AgentWorkflowProjectCreateReq", enc_create)
            assert.are.equal("2D RPG", dec_create.name)
            assert.is_true(dec_create.confirm_before_implement)
            assert.are.equal(2, #dec_create.role_bindings)
            assert.is_true(dec_create.role_bindings[2].fast_mode)

            local enc_ntf = protobuf.encode("skynet.agent.v1.AgentWorkflowTaskUpdatedNtf", {
                project_id = "wp-1",
                task = {
                    id = "t-0123456789abcdef",
                    project_id = "wp-1",
                    title = "战斗系统",
                    stage = "implement",
                    status = "running",
                    plan_version = 2,
                    base_checkpoint_id = "wf-t-0123456789abcdef-base",
                    active_exec = {
                        exec_id = "wexec-1",
                        state = "running",
                        template_name = "codex-rw",
                        lease_key = "workflow:wp-1:t-0123456789abcdef",
                        pod_name = "pod-1",
                        pod_uid = "uid-1",
                        started_at = 1700000000000,
                    },
                },
                runs = {
                    {
                        id = "wrun-1",
                        task_id = "t-0123456789abcdef",
                        stage = "review_loop",
                        verdict = "approve",
                        result_committed = true,
                    },
                },
            })
            local dec_ntf = protobuf.decode("skynet.agent.v1.AgentWorkflowTaskUpdatedNtf", enc_ntf)
            assert.are.equal("wp-1", dec_ntf.project_id)
            assert.are.equal("wf-t-0123456789abcdef-base", dec_ntf.task.base_checkpoint_id)
            assert.are.equal("uid-1", dec_ntf.task.active_exec.pod_uid)
            assert.are.equal("approve", dec_ntf.runs[1].verdict)

            -- 4. 验证 handler 委托与 repeated role_bindings -> map 转换
            local captured = nil
            local fake_app = {
                workflow = {
                    create_project = function(_, payload)
                        captured = payload
                        return { ret = error_code.succ, proto_project = { id = "wp-9", name = payload.name } }
                    end,
                },
            }
            local res = handler.REQUEST.AgentWorkflowProjectCreateReq(fake_app, dec_create)
            assert.are.equal(error_code.succ, res.ret)
            assert.are.equal("wp-9", res.project.id)
            assert.are.equal("agy", captured.role_bindings.drafter.kernel_type)
            assert.is_true(captured.role_bindings.reviewer.fast_mode)
        end)
        scope:restore()
        assert.is_true(ok_run, tostring(run_err))
    end)
end)
