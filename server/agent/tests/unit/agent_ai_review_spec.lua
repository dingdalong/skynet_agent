local Scope = require("testkit.modules")
local cjson = require("cjson")
local enum = require("enum")

describe("Agent 上架前无状态 AI 审查引擎（agent.ai_review）", function()
    local scope, AiReview, Prompts, logged_failures
    local pinned = "registry.local/calc@sha256:" .. string.rep("a", 64)

    local function default_provider(window)
        return {
            revision = "rev-review",
            schema_version = 2,
            default_model_id = "review-provider/review-default",
            permission_model_id = "",
            providers = {
                {
                    id = "review-provider",
                    name = "审查供应商",
                    api_mode = "openai_responses",
                    base_url = "https://llm.internal.example/v1",
                    api_key = "sk-secret-provider-key-123456",
                    reasoning_efforts = {},
                    models = {
                        { id = "review-default", name = "Default", image_input = false, context_window = window or 128000 },
                    },
                },
            },
        }
    end

    local function default_prepared(extra)
        local base = {
            app_id = "calc",
            image_id = pinned,
            reviewed_name = "计算器",
            app_meta = {
                app_id = "calc",
                name = "计算器",
                description = "云端服务端计算器",
                category = "utilities",
                introduction = "面向日常计算的轻量服务端计算器。",
                release_notes = "首个版本发布。",
            },
            files = {
                { path = "deploy.json",               line_count = 1, content = 'L1: {"schemaVersion":1}' },
                { path = "src/service/calc/init.lua", line_count = 3, content = "L1: local S = {}\nL2: function S:run()\nL3: end" },
            },
            skipped_file_count = 0,
            skipped_files = {},
        }
        if extra then
            for k, v in pairs(extra) do base[k] = v end
        end
        return base
    end

    before_each(function()
        logged_failures = {}
        scope = Scope.new({
            ["agent.ai_review"] = false,
            ["agent.prompts"] = false,
            ["agent.model_provider"] = false,
            ["agent.llm.base"] = {
                new = function(_, cfg, role)
                    return { config = cfg, role = role }
                end,
            },
            ["agent.persistence"] = {
                model_provider = function() return default_provider() end,
            },
            ["agent.tools"] = {
                truncate_utf8 = function(text, max_bytes, marker)
                    if type(text) ~= "string" then return "", false end
                    if #text <= max_bytes then return text, false end
                    marker = marker or "…"
                    return text:sub(1, math.max(0, max_bytes - #marker)) .. marker, true
                end,
            },
            ["etc.cfg"] = {
                agent = {
                    llm = {
                        request_timeout_ticks = 12000,
                        default_context_window = 128000,
                    },
                },
            },
            ["skynet.crypt"] = {
                randomkey = function() return "12345678" end,
                hexencode = function() return "0123456789abcdef" end,
            },
            log = {
                info = function() end,
                failure = function(tag, corr, detail)
                    logged_failures[#logged_failures + 1] = { tag = tag, corr = corr, detail = detail }
                end,
            },
        })
        Prompts = require("agent.prompts")
        AiReview = require("agent.ai_review")
    end)

    after_each(function()
        if scope then scope:restore() end
    end)

    it("复用 request_timeout_ticks、使用随机边界包裹 6 行虚拟文件 app_meta 与源码，且允许引用 app_meta:1..6", function()
        local captured_cfg, captured_messages, captured_opts
        local templates = Prompts.load_templates()
        local report = AiReview.run(default_prepared(), {
            templates = templates,
            provider = default_provider(128000),
            llm_factory = function(cfg)
                captured_cfg = cfg
                return {
                    stream = function(_, messages, _, _, opts)
                        captured_messages = messages
                        captured_opts = opts
                        return cjson.encode({
                            verdict = "block",
                            summary = "应用介绍与实际行为不符",
                            findings = {
                                {
                                    rule_id = "R5",
                                    severity = "block",
                                    file = "app_meta",
                                    line = 5,
                                    title = "应用介绍存在误导",
                                    detail = "声称计算器但代码另有用途",
                                    suggestion = "如实描述应用功能",
                                },
                            },
                        })
                    end,
                }
            end,
        })

        assert.are.equal(12000, captured_cfg.request_timeout_ticks)
        assert.are.equal(2, #captured_messages)
        assert.are.equal("system", captured_messages[1].role)
        assert.are.equal("user", captured_messages[2].role)
        assert.matches("<untrusted_app_evidence_0123456789abcdef>", captured_messages[2].content, 1, true)
        assert.matches("</untrusted_app_evidence_0123456789abcdef>", captured_messages[2].content, 1, true)
        assert.matches("===== FILE: app_meta %(lines: 6%) =====", captured_messages[2].content)
        assert.matches("L2: name: 计算器", captured_messages[2].content, 1, true)
        assert.matches("L4: category: utilities", captured_messages[2].content, 1, true)
        assert.matches("L5: introduction: 面向日常计算的轻量服务端计算器。", captured_messages[2].content, 1, true)
        assert.matches("L6: release_notes: 首个版本发布。", captured_messages[2].content, 1, true)
        assert.are.equal("json_schema", captured_opts.text.format.type)
        assert.is_true(captured_opts.text.format.strict)

        assert.are.equal(enum.ai_review_status.completed, report.status)
        assert.are.equal(enum.ai_review_verdict.block, report.verdict)
        assert.are.equal("app_meta", report.findings[1].file)
        assert.are.equal(5, report.findings[1].line)
    end)

    it("模型引用非法文件名或越界行号（含 app_meta:7）时整份判 failed，绝不降级为 pass", function()
        local templates = Prompts.load_templates()
        local cases = {
            -- 非法文件
            cjson.encode({
                verdict = "block",
                summary = "发现问题",
                findings = {
                    {
                        rule_id = "R1",
                        severity = "block",
                        file = "src/service/calc/ghost.lua",
                        line = 1,
                        title = "越权",
                        detail = "未隔离",
                        suggestion = "加过滤",
                    },
                },
            }),
            -- 行号越界（init.lua 只有 3 行）
            cjson.encode({
                verdict = "block",
                summary = "发现问题",
                findings = {
                    {
                        rule_id = "R1",
                        severity = "block",
                        file = "src/service/calc/init.lua",
                        line = 99,
                        title = "越权",
                        detail = "未隔离",
                        suggestion = "加过滤",
                    },
                },
            }),
            -- app_meta 行号越界（仅有 6 行）
            cjson.encode({
                verdict = "block",
                summary = "元数据问题",
                findings = {
                    {
                        rule_id = "R5",
                        severity = "block",
                        file = "app_meta",
                        line = 7,
                        title = "元数据错误",
                        detail = "越界行号",
                        suggestion = "修正",
                    },
                },
            }),
            -- 空 findings 但声称 block（防洗白）
            cjson.encode({
                verdict = "block",
                summary = "无发现却阻断",
                findings = {},
            }),
        }

        for _, payload in ipairs(cases) do
            local report = AiReview.run(default_prepared(), {
                templates = templates,
                provider = default_provider(128000),
                llm_factory = function()
                    return { stream = function() return payload end }
                end,
            })
            assert.are.equal(enum.ai_review_status.failed, report.status)
            assert.is_nil(report.verdict)
            assert.are.equal(AiReview.ERR_INVALID_OUTPUT, report.error)
        end
    end)

    it("小 context_window 装不下源码或 skipped_file_count > 0 时不发外部请求直接返回 failed", function()
        local templates = Prompts.load_templates()
        local called = 0
        local factory = function()
            return {
                stream = function()
                    called = called + 1
                    return cjson.encode({ verdict = "pass", summary = "ok", findings = {} })
                end,
            }
        end

        local ctx_report = AiReview.run(default_prepared(), {
            templates = templates,
            provider = default_provider(4096), -- 小于 OUTPUT_RESERVE_TOKENS(8192)
            llm_factory = factory,
        })
        assert.are.equal(0, called)
        assert.are.equal(enum.ai_review_status.failed, ctx_report.status)
        assert.are.equal(AiReview.ERR_CONTEXT_LIMIT, ctx_report.error)

        local skip_report = AiReview.run(default_prepared({
            skipped_file_count = 2,
            skipped_files = { "src/lualib/big.lua", "src/lualib/bad.lua" },
        }), {
            templates = templates,
            provider = default_provider(128000),
            llm_factory = factory,
        })
        assert.are.equal(0, called)
        assert.are.equal(enum.ai_review_status.failed, skip_report.status)
        assert.are.equal(AiReview.ERR_INCOMPLETE, skip_report.error)
        assert.are.equal(2, skip_report.skipped_file_count)
        assert.same({ "src/lualib/big.lua", "src/lualib/bad.lua" }, skip_report.skipped_files)
    end)

    it("模型超时与请求异常返回脱敏固定分类文案，服务端日志不泄露敏感 URL 或密钥", function()
        local templates = Prompts.load_templates()

        local timeout_report = AiReview.run(default_prepared(), {
            templates = templates,
            provider = default_provider(128000),
            llm_factory = function()
                return {
                    stream = function()
                        return nil, { code = "timeout", message = "请求超时 https://internal.llm/v1 Bearer sk-secret-999" }
                    end,
                }
            end,
        })
        assert.are.equal(enum.ai_review_status.failed, timeout_report.status)
        assert.are.equal(AiReview.ERR_TIMEOUT, timeout_report.error)
        assert.is_nil(timeout_report.error:find("http", 1, true))
        assert.is_nil(timeout_report.error:find("sk-", 1, true))

        local err_report = AiReview.run(default_prepared(), {
            templates = templates,
            provider = default_provider(128000),
            llm_factory = function()
                return {
                    stream = function()
                        return nil,
                            "HTTP 502 from https://10.0.0.8:8443/v1/responses Authorization: Bearer sk-live-secret123456"
                    end,
                }
            end,
        })
        assert.are.equal(enum.ai_review_status.failed, err_report.status)
        assert.are.equal(AiReview.ERR_REQUEST, err_report.error)

        assert.is_true(#logged_failures >= 2)
        for _, entry in ipairs(logged_failures) do
            assert.is_nil(entry.detail:find("https://", 1, true))
            assert.is_nil(entry.detail:find("sk-live-secret", 1, true))
            assert.is_nil(entry.detail:find("sk-secret-999", 1, true))
        end
        assert.matches("http_status=502", logged_failures[#logged_failures].detail, 1, true)
    end)

    it("严格拒绝 JSON 对象冒充 findings 数组，并预留 reviewed_at 字节确保落盘不超 6 KiB", function()
        local valid_files = { ["app_meta"] = 6, ["src/service/calc/init.lua"] = 3 }

        -- JSON 对象冒充 findings（即便含 block 键）与空对象 {} 都必须判输出格式无效，绝不判 pass
        local obj_findings = '{"verdict":"pass","summary":"ok","findings":{"risk":{"severity":"block"}}}'
        local rep1, err1 = AiReview.validate_output(obj_findings, valid_files, "m1", pinned)
        assert.is_nil(rep1)
        assert.are.equal(AiReview.ERR_INVALID_OUTPUT, err1)

        local empty_obj_findings = '{"verdict":"pass","summary":"ok","findings":{}}'
        local rep2, err2 = AiReview.validate_output(empty_obj_findings, valid_files, "m1", pinned)
        assert.is_nil(rep2)
        assert.are.equal(AiReview.ERR_INVALID_OUTPUT, err2)

        local root_array = '[{"verdict":"pass","summary":"ok","findings":[]}]'
        local rep3, err3 = AiReview.validate_output(root_array, valid_files, "m1", pinned)
        assert.is_nil(rep3)
        assert.are.equal(AiReview.ERR_INVALID_OUTPUT, err3)

        -- 构造不含 reviewed_at 精确为 6136 字节（<= 6144 但加上 reviewed_at 会超限）的临界报告，验证必须触发裁剪且落盘不超 6 KiB
        local findings = {}
        for i = 1, 6 do
            findings[i] = {
                rule_id = "R1",
                severity = "block",
                file = "src/service/calc/init.lua",
                line = 2,
                title = "t" .. i .. string.rep("a", 80),
                detail = string.rep("b", 580),
                suggestion = string.rep("c", 140),
            }
        end
        local model_256 = "provider/" .. string.rep("m", 247)
        assert.are.equal(256, #model_256)
        local probe_report = {
            status = enum.ai_review_status.completed,
            verdict = "block",
            summary = "s",
            findings = findings,
            reviewer_model = model_256,
            image_id = pinned,
        }
        local pad = (AiReview.MAX_REPORT_BYTES - 8) - #cjson.encode(probe_report)
        assert.is_true(pad >= 1 and pad <= 1020)
        local exact_summary = string.rep("s", 1 + pad)
        probe_report.summary = exact_summary
        assert.are.equal(AiReview.MAX_REPORT_BYTES - 8, #cjson.encode(probe_report))
        probe_report.reviewed_at = 9999999999
        assert.is_true(#cjson.encode(probe_report) > AiReview.MAX_REPORT_BYTES)

        local boundary_raw = cjson.encode({
            verdict = "block",
            summary = exact_summary,
            findings = findings,
        })
        local rep_ok, err_ok = AiReview.validate_output(boundary_raw, valid_files, model_256, pinned)
        assert.is_nil(err_ok)
        assert.is_table(rep_ok)
        assert.is_nil(rep_ok.reviewed_at)
        rep_ok.reviewed_at = os.time()
        assert.is_true(#cjson.encode(rep_ok) <= AiReview.MAX_REPORT_BYTES,
            "加上 reviewed_at 后报告仍不得超过 6 KiB: " .. tostring(#cjson.encode(rep_ok)))
    end)

    it("规则编号一致性：ai_review.md 与 3 份应用开发 Skill 中的 R\\d+ 编号完全一致", function()
        local function read_text(path)
            local f <close> = assert(io.open(path, "rb"), "无法读取文件: " .. path)
            return assert(f:read("a"))
        end
        local function extract_rule_ids(text)
            local set = {}
            for id in text:gmatch("R(%d+)") do
                set["R" .. id] = true
            end
            return set
        end

        local truth = extract_rule_ids(read_text("src/service/agent/prompts/templates/ai_review.md"))
        assert.same({ R1 = true, R2 = true, R3 = true, R4 = true, R5 = true, R6 = true, R7 = true }, truth)

        local skill_files = {
            "src/service/agent/skills/skynet-app-delivery/SKILL.md",
            "src/service/agent/skills/skynet-app-server/SKILL.md",
            "src/service/agent/skills/skynet-app-client/SKILL.md",
        }
        local union_in_skills = {}
        for _, path in ipairs(skill_files) do
            local ids = extract_rule_ids(read_text(path))
            for id in pairs(ids) do
                assert.is_true(truth[id] == true, path .. " 引用了未在 ai_review.md 定义的规则编号: " .. id)
                union_in_skills[id] = true
            end
        end
        -- 确保全部 R1-R7 至少在应用开发 Skill 中被覆盖提及
        assert.same(truth, union_in_skills)
    end)
end)
