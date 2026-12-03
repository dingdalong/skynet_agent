local Rules = {}

local blocked_browser_ports = {
    [18000] = true,
    [18081] = true,
    [18082] = true,
    [18083] = true,
}

function Rules.check(action, config)
    if not config.rules_enabled then return true end
    if action.name == "exec_command" then
        local command = action.args.cmd
        for _, pattern in ipairs(config.deny_patterns or { "rm%s+%-[^\n]*r[^\n]*%s+/%s*$",
            "mkfs[%s%.]", "shutdown%s", "reboot%s" }) do
            if command:match(pattern) then return false, "命中服务端禁止命令规则" end
        end
    elseif action.name == "browser" and type(action.args.url) == "string" then
        local url = action.args.url:match("^%s*(.-)%s*$")
        if url ~= "web-host" and url ~= "skynet://web-host" then
            local scheme = url:match("^([%a][%w%+%-%.]*):")
            if scheme then
                local lower_scheme = scheme:lower()
                if lower_scheme ~= "http" and lower_scheme ~= "https" then
                    return false, "命中服务端禁止浏览器协议规则"
                end
                local authority = url:match("^[%a][%w%+%-%.]*://([^/%?#]+)")
                if authority then
                    local host, port_text = authority:match("^%[([^%]]+)%]:?(%d*)$")
                    if not host then host, port_text = authority:match("^([^:]+):?(%d*)$") end
                    local lower_host = host and host:lower() or ""
                    local port = port_text ~= "" and math.tointeger(port_text)
                        or (lower_scheme == "https" and 443 or 80)
                    if (lower_host == "127.0.0.1" or lower_host == "localhost" or lower_host == "::1")
                        and blocked_browser_ports[port] then
                        return false, "命中服务端禁止访问内部端口规则"
                    end
                end
            end
        end
    end
    return true
end

return Rules
