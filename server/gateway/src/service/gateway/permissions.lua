local M = {}

---@param permissions table?
---@param app_id string?
---@return boolean
function M.is_app_admin(permissions, app_id)
    if type(permissions) ~= "table" then return false end
    if permissions.system_role == "super_admin" then return true end
    for _, granted in ipairs(permissions.app_admin_ids or {}) do
        if granted == app_id then return true end
    end
    return false
end

---@param permissions table?
---@param app_id string?
---@return boolean
function M.can_access_test_slot(permissions, app_id)
    return M.is_app_admin(permissions, app_id) or M.is_app_admin(permissions, "app-center")
end

return M
