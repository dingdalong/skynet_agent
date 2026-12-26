---业务子应用源码白名单、文件类型与 Git 对象模式共享校验模块。
---供 App Builder（封闭编译输入筛选）与 Agent（裸仓直读 Gitea AI 审查）共同使用，
---确保编译输入与审查输入完全一致，消除漂移与夹带风险。
local M = {}

M.MAX_PATH_BYTES = 1024

---仅允许普通文件 Git 模式（拒绝符号链接 120000、子模块 160000 等非常规对象）。
local ALLOWED_GIT_MODES = {
    ["100644"] = true,
    ["100755"] = true,
}

---允许保留在子应用 Git 仓库中、但构建时忽略（或由平台在隔离目录重新生成）的固定路径。
local IGNORED_EXACT_PATHS = {
    ["client/tsconfig.json"] = true,
    ["client/src/protocol.json"] = true,
    ["README.md"] = true,
    ["AGENTS.md"] = true,
    [".gitignore"] = true,
}

---允许进入前端构建的源码文本后缀。
local CLIENT_SOURCE_EXTS = {
    [".ts"] = true,
    [".tsx"] = true,
    [".css"] = true,
    [".json"] = true,
}

---允许进入前端商店素材目录的二进制图片后缀（入构建，但不作明文文本审查）。
local STORE_IMAGE_EXTS = {
    [".png"] = true,
    [".jpg"] = true,
    [".jpeg"] = true,
    [".webp"] = true,
}

---@param path string
---@return string?
local function lowercase_ext(path)
    local ext = path:match("(%.[^/%.]+)$")
    return ext and ext:lower() or nil
end

---规范化并严格校验仓库相对路径（禁止绝对路径、反斜杠、控制字符、空段与 . / .. 穿越）。
---@param raw any
---@return string? path
---@return string? err
function M.normalize_path(raw)
    if type(raw) ~= "string" or raw == "" or #raw > M.MAX_PATH_BYTES or not utf8.len(raw) then
        return nil, "路径为空、超长或包含非法 UTF-8"
    end
    if raw:find("[\\%c]") then
        return nil, "路径包含非法字符"
    end
    if raw:sub(1, 1) == "/" or raw:sub(-1) == "/" or raw:find("//", 1, true) then
        return nil, "路径必须是规范的相对文件路径"
    end
    for seg in raw:gmatch("[^/]+") do
        if seg == "." or seg == ".." then
            return nil, "路径包含目录穿越段"
        end
    end
    return raw, nil
end

---校验 Git ls-tree 对象模式，仅放行普通文件（100644/100755），拒绝软链（120000）与子模块（160000）。
---@param mode any
---@return boolean ok
---@return string? err
function M.validate_git_mode(mode)
    if type(mode) ~= "string" then
        return false, "Git 对象模式无效"
    end
    if mode == "120000" then
        return false, "禁止提交符号链接（Git mode 120000）"
    end
    if mode == "160000" then
        return false, "禁止提交 Git 子模块（Git mode 160000）"
    end
    if not ALLOWED_GIT_MODES[mode] then
        return false, "不支持的 Git 对象模式: " .. mode
    end
    return true, nil
end

---判定仓库内某个文件路径的归类：
---  - "build"   : 进入封闭编译与（文本文件）AI 审查的白名单源码/清单/商店图片
---  - "ignored" : 允许留仓但构建与审查均忽略的文件（tsconfig/protocol.json 由平台独立重生成）
---  - "reject"  : 不在白名单内，一律拒收（防夹带构建脚本、环境变量、隐藏配置或预编译产物）
---@param raw_path string
---@return "build"|"ignored"|"reject" category
---@return string? detail
function M.classify(raw_path)
    local path, norm_err = M.normalize_path(raw_path)
    if not path then
        return "reject", norm_err
    end

    if IGNORED_EXACT_PATHS[path] then
        return "ignored", "repo_ignored"
    end
    if path:sub(1, 13) == "server/tests/" and path:sub(-4) == ".lua" then
        return "ignored", "server_unit_test"
    end

    if path == "server/deploy.json" or path == "server/VERSION" then
        return "build", "server_meta"
    end
    if path:sub(1, 13) == "server/proto/" and path:sub(-6) == ".proto" then
        return "build", "server_proto"
    end
    if (path:sub(1, 18) == "server/src/lualib/" or path:sub(1, 19) == "server/src/service/")
        and path:sub(-4) == ".lua" then
        return "build", "server_lua"
    end

    if path == "client/manifest.json" or path == "client/index.html" then
        return "build", "client_meta"
    end
    if path:sub(1, 11) == "client/src/" then
        local ext = lowercase_ext(path)
        if ext and CLIENT_SOURCE_EXTS[ext] then
            return "build", "client_source"
        end
        return "reject", "client/src 仅允许 .ts/.tsx/.css/.json 文件: " .. path
    end
    if path:sub(1, 13) == "client/store/" then
        local ext = lowercase_ext(path)
        if ext and STORE_IMAGE_EXTS[ext] then
            return "build", "store_asset"
        end
        return "reject", "client/store 仅允许 .png/.jpg/.jpeg/.webp 图片文件: " .. path
    end

    return "reject", "仓库包含白名单外的文件路径: " .. path
end

---判断一个已分类为 "build" 的路径是否属于需要进入 AI 审查的明文源码/清单文件（排除二进制图片）。
---@param path string
---@return boolean
function M.is_reviewable_text(path)
    local category, detail = M.classify(path)
    return category == "build" and detail ~= "store_asset"
end

---同时校验单条 Git ls-tree 记录（mode + path）并做大小写冲突检查。
---@param entries { mode: string, oid?: string, path: string }[]
---@return { build: table[], reviewable: table[], ignored: table[] }
function M.filter_git_tree(entries)
    assert(type(entries) == "table", "Git 文件树列表无效")
    local build_entries = {}
    local reviewable_entries = {}
    local ignored_entries = {}
    local seen_lower = {}

    for i = 1, #entries do
        local item = entries[i]
        assert(type(item) == "table", "Git 文件树条目无效")
        local ok_mode, mode_err = M.validate_git_mode(item.mode)
        assert(ok_mode, string.format("%s: %s", tostring(mode_err), tostring(item.path)))
        local norm_path, norm_err = M.normalize_path(item.path)
        assert(norm_path, string.format("%s: %s", tostring(norm_err), tostring(item.path)))
        local key = norm_path:lower()
        assert(not seen_lower[key], "仓库内存在大小写冲突或重复路径: " .. norm_path)
        seen_lower[key] = norm_path

        local category, detail = M.classify(norm_path)
        if category == "reject" then
            error(detail or ("仓库包含不允许的文件: " .. norm_path), 0)
        elseif category == "ignored" then
            ignored_entries[#ignored_entries + 1] = {
                path = norm_path,
                mode = item.mode,
                oid = item.oid,
                detail = detail,
            }
        else
            local copy = {
                path = norm_path,
                mode = item.mode,
                oid = item.oid,
                detail = detail,
            }
            build_entries[#build_entries + 1] = copy
            if detail ~= "store_asset" then
                reviewable_entries[#reviewable_entries + 1] = copy
            end
        end
    end

    table.sort(build_entries, function(a, b) return a.path < b.path end)
    table.sort(reviewable_entries, function(a, b)
        local pa, pb = M.review_priority(a.path), M.review_priority(b.path)
        if pa ~= pb then return pa < pb end
        return a.path < b.path
    end)
    table.sort(ignored_entries, function(a, b) return a.path < b.path end)

    return {
        build = build_entries,
        reviewable = reviewable_entries,
        ignored = ignored_entries,
    }
end

---AI 审查文件确定性排序优先级（核心配置与服务端在前，前端源码在后）。
---@param path string
---@return integer
function M.review_priority(path)
    if path == "server/deploy.json" then return 1 end
    if path == "server/VERSION" then return 2 end
    if path == "client/manifest.json" then return 3 end
    if path:sub(1, 13) == "server/proto/" then return 4 end
    if path:sub(1, 19) == "server/src/service/" then return 5 end
    if path:sub(1, 18) == "server/src/lualib/" then return 6 end
    if path == "client/index.html" then return 7 end
    if path == "client/src/runtime.ts" then return 8 end
    if path:sub(1, 11) == "client/src/" then return 9 end
    return 10
end

---按 UTF-8 字符边界安全截断路径，避免把多字节字符（如中文文件名）拦腰截断成非法 UTF-8。
---@param path string
---@param limit integer
---@return string
function M.truncate_path(path, limit)
    if type(path) ~= "string" then return "" end
    if #path <= limit then return path end
    if limit <= 3 then return "" end
    local max_head = limit - 3
    local cut = max_head
    while cut > 0 do
        local b = path:byte(cut)
        if b < 128 then
            break
        elseif b >= 192 then
            local char_len = b < 224 and 2 or b < 240 and 3 or 4
            if cut + char_len - 1 <= max_head then
                cut = cut + char_len - 1
            else
                cut = cut - 1
            end
            break
        end
        cut = cut - 1
    end
    return path:sub(1, cut) .. "..."
end

return M
