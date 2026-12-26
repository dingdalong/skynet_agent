local crypto = require("helper.crypto")
local MediaImage = require("agent.media_image")
local workspace = require("agent.workspace")

local Browser = {}

local valid_actions = {
    navigate = true,
    reload = true,
    snapshot = true,
    click = true,
    fill = true,
    press = true,
    select = true,
    hover = true,
    scroll = true,
    wait = true,
    screenshot = true,
    console = true,
    evaluate = true,
    viewport = true,
    close = true,
}

local MAX_BATCH_CLICK_REFS = 20

Browser.spec = {
    type = "function",
    name = "browser",
    description =
        "在服务端隔离浏览器容器（Playwright Chromium）中打开、操作和验收网页。"
        .. "可访问本项目内启动的本地预览服务（http://127.0.0.1:<端口>）以及允许的公网网页。"
        .. "navigate/reload/snapshot 会返回主文档与子 iframe 的交互元素引用（@e1、@e2…），"
        .. "可直接用于 click/fill/select/hover/scroll/screenshot；"
        .. "reload 免权限审查，在当前已授权页面上同源刷新并保留 Cookie 与测试会话；"
        .. "click 支持单目标 ref/selector，或用 refs 数组按顺序批量点击 1–20 个引用（允许重复引用，免权限审查，末尾统一快照，中途失败保留会话并返回失败步骤与最新快照）；"
        .. "evaluate 支持自动等待异步 Promise：单表达式自动返回值，多语句脚本须自行写 return；"
        .. "screenshot 会截取页面图像并传回视觉上下文，指定 path 时同时保存到项目工作区。"
        .. "操作超时或被取消后，当前浏览器会话会被自动重置，后续需重新 navigate。",
    parameters = {
        type = "object",
        properties = {
            action = {
                type = "string",
                enum = {
                    "navigate", "reload", "snapshot", "click", "fill", "press", "select",
                    "hover", "scroll", "wait", "screenshot", "console",
                    "evaluate", "viewport", "close"
                }
            },
            url = { type = "string" },
            ref = { type = "string" },
            refs = {
                type = "array",
                items = { type = "string" },
            },
            selector = { type = "string" },
            frame = { type = "string" },
            value = { type = "string" },
            key = { type = "string" },
            text = { type = "string" },
            script = { type = "string" },
            path = { type = "string" },
            format = { type = "string", enum = { "jpeg", "png" } },
            full_page = { type = "boolean" },
            include_image = { type = "boolean" },
            button = { type = "string", enum = { "left", "right", "middle" } },
            double_click = { type = "boolean" },
            submit = { type = "boolean" },
            delta_x = { type = "integer" },
            delta_y = { type = "integer" },
            width = { type = "integer" },
            height = { type = "integer" },
            wait_until = { type = "string", enum = { "load", "domcontentloaded", "networkidle" } },
            wait_ms = { type = "integer" },
            timeout_ms = { type = "integer" },
            max_elements = { type = "integer" },
            clear = { type = "boolean" },
            reason = { type = "string" },
        },
        required = { "action" },
        additionalProperties = false
    }
}

---@param raw string
---@return string
local function validate_url(raw)
    assert(type(raw) == "string" and raw:match("%S") and #raw <= 4096, "网址不能为空或过长")
    local trimmed = raw:match("^%s*(.-)%s*$")
    local scheme = trimmed:match("^([%a][%w%+%-%.]*):")
    assert(scheme, "网址格式无效")
    scheme = scheme:lower()
    assert(scheme == "http" or scheme == "https", "仅支持 http 或 https 网址")
    local authority = trimmed:match("^[%a][%w%+%-%.]*://([^/%?#]+)")
    assert(authority, "网址格式无效")
    assert(not authority:find("@", 1, true), "网址不允许携带用户名或密码")
    local host, port_text
    if authority:sub(1, 1) == "[" then
        host, port_text = authority:match("^%[([^%]]+)%]:(%d+)$")
        if not host then
            host = authority:match("^%[([^%]]+)%]$")
            port_text = ""
        end
    else
        host, port_text = authority:match("^([^:]+):(%d+)$")
        if not host then
            assert(not authority:find(":", 1, true), "网址端口格式无效")
            host, port_text = authority, ""
        end
    end
    assert(host and host ~= "", "网址缺少主机名")
    local port = port_text ~= "" and math.tointeger(port_text) or (scheme == "https" and 443 or 80)
    assert(port and port >= 1 and port <= 65535, "网址端口无效")
    return trimmed
end

---@param raw string
---@param root string
---@return string
local function validate_save_path(raw, root)
    assert(type(raw) == "string" and raw:match("%S") and #raw <= 512, "截图保存路径无效")
    assert(raw:sub(1, 1) ~= "/" and not raw:find("\\", 1, true), "截图保存路径必须为工作区相对路径")
    local resolved = workspace.resolve(raw, root)
    assert(workspace.inside(resolved, root) and resolved ~= root, "截图保存路径超出当前项目")
    return raw
end

local function has_target(args)
    return (type(args.ref) == "string" and args.ref:match("%S") ~= nil)
        or (type(args.selector) == "string" and args.selector:match("%S") ~= nil)
end

function Browser.prepare(action, runtime)
    local args = action.args
    local op = args.action
    assert(valid_actions[op], "不支持的浏览器操作: " .. tostring(op))
    action.cwd = action.workspace
    action.needs_permission = (op == "navigate" or op == "evaluate")
    if op == "navigate" then
        action.browser_url = validate_url(args.url)
    elseif op == "click" then
        if args.refs ~= nil then
            assert(not has_target(args), "click 批量模式 refs 不能与 ref 或 selector 同时使用")
            assert(#args.refs >= 1 and #args.refs <= MAX_BATCH_CLICK_REFS,
                "refs 必须包含 1 到 " .. tostring(MAX_BATCH_CLICK_REFS) .. " 个元素引用")
            for i = 1, #args.refs do
                assert(type(args.refs[i]) == "string" and args.refs[i]:match("%S"),
                    "refs[" .. tostring(i) .. "] 必须为非空元素引用")
            end
        else
            assert(has_target(args), "click 操作需要提供 ref、selector 或 refs")
        end
    elseif op == "hover" then
        assert(has_target(args), op .. " 操作需要提供 ref 或 selector")
    elseif op == "fill" or op == "select" then
        assert(has_target(args), op .. " 操作需要提供 ref 或 selector")
        assert(type(args.value) == "string", op .. " 操作缺少参数 value")
    elseif op == "press" then
        assert(type(args.key) == "string" and args.key:match("%S"), "press 操作缺少参数 key")
    elseif op == "evaluate" then
        assert(type(args.script) == "string" and args.script:match("%S") and #args.script <= 16384,
            "evaluate 操作缺少脚本或脚本过长")
        action.browser_url = runtime and runtime.browser_url or nil
    elseif op == "viewport" then
        assert(math.type(args.width) == "integer" and args.width >= 320 and args.width <= 2560
            and math.type(args.height) == "integer" and args.height >= 320 and args.height <= 2560,
            "viewport 宽高必须为 320 到 2560 的整数")
    elseif op == "screenshot" and args.path ~= nil then
        local save_path = validate_save_path(args.path, action.workspace)
        action.paths = { save_path }
    end
    if op ~= "click" then
        assert(args.refs == nil, "仅 click 操作支持 refs 参数")
    end
    if args.wait_ms ~= nil then
        assert(math.type(args.wait_ms) == "integer" and args.wait_ms >= 50 and args.wait_ms <= 15000,
            "wait_ms 必须为 50 到 15000 的整数")
    end
    if args.max_elements ~= nil then
        assert(math.type(args.max_elements) == "integer" and args.max_elements >= 1 and args.max_elements <= 200,
            "max_elements 必须为 1 到 200 的整数")
    end
end

local function format_record_output(result)
    local lines = {}
    if type(result.url) == "string" and result.url ~= "" then
        local status = result.status and (" [" .. tostring(result.status) .. "]") or ""
        local title = (type(result.title) == "string" and result.title ~= "") and (" · " .. result.title) or ""
        lines[#lines + 1] = result.url .. status .. title
    end
    if result.path then
        lines[#lines + 1] = string.format("截图已保存: %s (%dx%d, %d B)",
            tostring(result.path), result.width or 0, result.height or 0, result.bytes or 0)
    elseif result.mime_type then
        lines[#lines + 1] = string.format("页面截图: %s (%dx%d, %d B)",
            tostring(result.mime_type), result.width or 0, result.height or 0, result.bytes or 0)
    end
    if result.viewport then
        lines[#lines + 1] = string.format("视口尺寸: %dx%d", result.viewport.width or 0, result.viewport.height or 0)
    end
    if result.closed ~= nil then
        lines[#lines + 1] = result.closed and "浏览器会话已关闭" or "当前无活动浏览器会话"
    end
    if type(result.value) == "string" then
        lines[#lines + 1] = "脚本返回值:\n" .. result.value
    end
    if type(result.console) == "table" and #result.console > 0 then
        lines[#lines + 1] = "控制台日志:"
        for _, entry in ipairs(result.console) do
            lines[#lines + 1] = string.format("[%s] %s", tostring(entry.type or "log"), tostring(entry.text or ""))
        end
    end
    if type(result.page_errors) == "table" and #result.page_errors > 0 then
        lines[#lines + 1] = "页面异常:"
        for _, entry in ipairs(result.page_errors) do
            lines[#lines + 1] = tostring(entry.message or "")
        end
    end
    if type(result.failed_requests) == "table" and #result.failed_requests > 0 then
        lines[#lines + 1] = "请求失败:"
        for _, entry in ipairs(result.failed_requests) do
            local detail = entry.status and ("HTTP " .. tostring(entry.status)) or tostring(entry.failure or "failed")
            lines[#lines + 1] = string.format("%s %s (%s)", tostring(entry.method or "GET"), tostring(entry.url or ""),
                detail)
        end
    end
    if type(result.snapshot) == "string" and result.snapshot ~= "" then
        lines[#lines + 1] = result.snapshot
    end
    local text = table.concat(lines, "\n")
    text = require("agent.tools").truncate_utf8(text, 16384, "\n… 输出已截断")
    return text
end

function Browser.execute(action, processes, run, record)
    local args = action.args
    local task = {
        kind = "browser",
        session_id = processes.session_id or "default",
        action = args.action,
        url = args.url,
        ref = args.ref,
        refs = args.refs,
        selector = args.selector,
        frame = args.frame,
        value = args.value,
        key = args.key,
        text = args.text,
        script = args.script,
        path = args.path,
        format = args.format,
        full_page = args.full_page,
        button = args.button,
        double_click = args.double_click,
        submit = args.submit,
        delta_x = args.delta_x,
        delta_y = args.delta_y,
        width = args.width,
        height = args.height,
        wait_until = args.wait_until,
        wait_ms = args.wait_ms,
        timeout_ms = action.timeout or args.timeout_ms,
        max_elements = args.max_elements,
        clear = args.clear,
    }
    local result = processes:browser(task, run, record)
    if args.action == "close" then
        processes.browser_url = nil
    elseif type(result.url) == "string" and result.url ~= "" then
        processes.browser_url = result.url
    end
    if result.ok and args.action == "screenshot" and type(result.image_base64) == "string" then
        local image_base64 = result.image_base64
        local mime_type = result.mime_type == "image/png" and "image/png" or "image/jpeg"
        result.image_base64 = nil
        if type(args.path) == "string" and args.path ~= "" then
            local saved = processes:write_workspace_binary(args.path, image_base64, run)
            result.path = saved.path
            record.changed_files = { saved.path }
        end
        local ok_dec, raw_bytes = pcall(crypto.base64_decode, image_base64)
        local project_root = processes.project_root or (processes.root ~= "/workspace" and processes.root or nil)
        if ok_dec and type(raw_bytes) == "string" and #raw_bytes > 0 and project_root then
            local ext = MediaImage.extension_for_mime(mime_type)
            local snap, snap_err = MediaImage.save_bytes_snapshot(
                project_root,
                processes.config and processes.config.workspace_root or nil,
                "browser",
                "screenshot." .. ext,
                raw_bytes
            )
            if snap then
                record.image_paths = { snap.path }
                if args.include_image ~= false then
                    result.snapshot_path = snap.path
                    result.image_paths = { snap.path }
                end
            elseif args.include_image ~= false then
                result.image_error = snap_err
            end
        end
    end
    record.output = format_record_output(result)
    if result.ok == false then
        record.status = run.cancelled and "cancelled" or "failed"
        record.error = result.error or "浏览器操作失败"
    else
        record.status = "completed"
    end
    return result
end

return Browser
