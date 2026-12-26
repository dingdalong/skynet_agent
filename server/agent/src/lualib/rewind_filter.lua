---纯 Lua 有效历史区间计算模块，供 .agent 与 .database 两服务共用，保持重放、定位、搜索、导出语义严格一致。
local RewindFilter = {}

---@param intervals { from: integer, to: integer|number }[]
---@param a integer
---@param b integer|number
local function push_segment(intervals, a, b)
    if a > b then return end
    local prev = intervals[#intervals]
    if prev and prev.to ~= math.huge and prev.to + 1 == a then
        prev.to = b
    else
        intervals[#intervals + 1] = { from = a, to = b }
    end
end

---@param ranges { from: integer, to: integer|number }[]
---@param seq integer
---@return boolean
function RewindFilter.is_effective(ranges, seq)
    if type(ranges) ~= "table" or #ranges == 0 or type(seq) ~= "number" then
        return false
    end
    local lo, hi = 1, #ranges
    while lo <= hi do
        local mid = (lo + hi) // 2
        local seg = ranges[mid]
        if seq < seg.from then
            hi = mid - 1
        elseif seq > seg.to then
            lo = mid + 1
        else
            return true
        end
    end
    return false
end

---根据会话的重发事件列表 `{ seq, rewind_to }` 与可选物理序号上界 `max_seq`，
---计算按升序排列、互不相交的有效物理序号闭区间列表 `{ { from = a, to = b }, ... }`。
---当 `max_seq == nil` 时最后一个区间右端为 `math.huge`（适合无上界的流式扫描或搜索过滤）。
---若存在非法 `seq`、`rewind_to` 越界、重复 `seq` 或 `rewind_to` 指向已作废序号，返回 `nil, err`。
---@param rewinds { seq: integer, rewind_to: integer }[]?
---@param max_seq integer?
---@return { from: integer, to: integer|number }[]? ranges
---@return string? err
function RewindFilter.compute_ranges(rewinds, max_seq)
    if max_seq ~= nil then
        local bound = math.tointeger(max_seq)
        if not bound or bound < 0 or bound ~= max_seq then
            return nil, "invalid max_seq"
        end
        max_seq = bound
        if max_seq == 0 then
            return {}, nil
        end
    end

    local entries = {}
    if type(rewinds) == "table" then
        for i = 1, #rewinds do
            local item = rewinds[i]
            if type(item) ~= "table" then
                return nil, "invalid rewind entry"
            end
            local s = math.tointeger(item.seq)
            local k = math.tointeger(item.rewind_to)
            if not s or s ~= item.seq or s < 1 then
                return nil, "invalid rewind seq"
            end
            if not k or k ~= item.rewind_to then
                return nil, "invalid rewind_to"
            end
            if max_seq == nil or s <= max_seq then
                entries[#entries + 1] = { seq = s, rewind_to = k }
            end
        end
    end

    if #entries == 0 then
        return { { from = 1, to = max_seq or math.huge } }, nil
    end

    table.sort(entries, function(a, b) return a.seq < b.seq end)

    local intervals = {}
    local cursor = 1
    for i = 1, #entries do
        local s = entries[i].seq
        local k = entries[i].rewind_to
        if i > 1 and s == entries[i - 1].seq then
            return nil, "duplicate rewind seq"
        end
        if k < 0 or k >= s then
            return nil, "rewind_to out of range"
        end
        if s > cursor then
            push_segment(intervals, cursor, s - 1)
        end
        if k == 0 then
            intervals = {}
        else
            if not RewindFilter.is_effective(intervals, k) then
                return nil, "rewind_to targets voided seq"
            end
            while #intervals > 0 and intervals[#intervals].from > k do
                intervals[#intervals] = nil
            end
            if #intervals > 0 and intervals[#intervals].to > k then
                intervals[#intervals].to = k
            end
        end
        cursor = s
    end

    if max_seq == nil then
        push_segment(intervals, cursor, math.huge)
    elseif cursor <= max_seq then
        push_segment(intervals, cursor, max_seq)
    end
    return intervals, nil
end

---在线性时间内计算首个损坏重发事件之前的可信有效区间前缀，供只读恢复与损坏会话分叉共用。
---若全部重发事件合法，返回值与 `compute_ranges` 一致且 `corrupted = false`；
---若存在非法、重复或指向已作废序号的重发事件，在首个损坏点前截断且不复活此前已作废的历史。
---@param rewinds { seq: integer, rewind_to: integer }[]?
---@param max_seq integer?
---@return { from: integer, to: integer|number }[] ranges
---@return boolean corrupted
---@return string? err
function RewindFilter.compute_valid_prefix(rewinds, max_seq)
    if max_seq ~= nil then
        local bound = math.tointeger(max_seq)
        if not bound or bound < 0 or bound ~= max_seq then
            return {}, true, "invalid max_seq"
        end
        max_seq = bound
        if max_seq == 0 then
            return {}, false, nil
        end
    end

    local entries = {}
    local earliest_invalid_seq = nil
    local first_err = nil

    if type(rewinds) == "table" then
        for i = 1, #rewinds do
            local item = rewinds[i]
            if type(item) ~= "table" then
                return {}, true, "invalid rewind entry"
            end
            local s = math.tointeger(item.seq)
            local k = math.tointeger(item.rewind_to)
            if not s or s ~= item.seq or s < 1 then
                return {}, true, "invalid rewind seq"
            end
            if max_seq == nil or s <= max_seq then
                if not k or k ~= item.rewind_to then
                    if not earliest_invalid_seq or s < earliest_invalid_seq then
                        earliest_invalid_seq = s
                        first_err = "invalid rewind_to"
                    end
                else
                    entries[#entries + 1] = { seq = s, rewind_to = k }
                end
            end
        end
    end

    table.sort(entries, function(a, b) return a.seq < b.seq end)

    local intervals = {}
    local cursor = 1
    local stop_bound = earliest_invalid_seq and (earliest_invalid_seq - 1) or max_seq
    local corrupted = earliest_invalid_seq ~= nil
    local err = first_err

    for i = 1, #entries do
        local s = entries[i].seq
        local k = entries[i].rewind_to
        if earliest_invalid_seq and s >= earliest_invalid_seq then
            break
        end
        local invalid_reason = nil
        if i < #entries and s == entries[i + 1].seq then
            invalid_reason = "duplicate rewind seq"
        elseif k < 0 or k >= s then
            invalid_reason = "rewind_to out of range"
        end
        if invalid_reason then
            corrupted = true
            err = invalid_reason
            stop_bound = s - 1
            break
        end
        if s > cursor then
            push_segment(intervals, cursor, s - 1)
        end
        if k == 0 then
            intervals = {}
        else
            if not RewindFilter.is_effective(intervals, k) then
                corrupted = true
                err = "rewind_to targets voided seq"
                stop_bound = s - 1
                cursor = s
                break
            end
            while #intervals > 0 and intervals[#intervals].from > k do
                intervals[#intervals] = nil
            end
            if #intervals > 0 and intervals[#intervals].to > k then
                intervals[#intervals].to = k
            end
        end
        cursor = s
    end

    if stop_bound == nil then
        push_segment(intervals, cursor, math.huge)
    elseif cursor <= stop_bound then
        push_segment(intervals, cursor, stop_bound)
    end
    return intervals, corrupted, err
end

---返回严格小于 `seq` 的最大有效物理序号；若此前无任何有效事件则返回 0。
---@param ranges { from: integer, to: integer|number }[]
---@param seq integer
---@return integer
function RewindFilter.prev_effective_seq(ranges, seq)
    if type(ranges) ~= "table" or #ranges == 0 or type(seq) ~= "number" or seq <= 1 then
        return 0
    end
    local best = 0
    local lo, hi = 1, #ranges
    while lo <= hi do
        local mid = (lo + hi) // 2
        local seg = ranges[mid]
        if seg.from < seq then
            if seg.to < seq then
                best = seg.to
            else
                return seq - 1
            end
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    return best
end

---将有效区间裁剪至 `<= bound`（返回新数组，不修改原区间）。
---@param ranges { from: integer, to: integer|number }[]
---@param bound integer
---@return { from: integer, to: integer }[]
function RewindFilter.clip_ranges(ranges, bound)
    local out = {}
    if type(ranges) ~= "table" or type(bound) ~= "number" or bound < 1 then
        return out
    end
    for i = 1, #ranges do
        local seg = ranges[i]
        if seg.from > bound then break end
        out[#out + 1] = { from = seg.from, to = math.min(seg.to, bound) }
    end
    return out
end

return RewindFilter
