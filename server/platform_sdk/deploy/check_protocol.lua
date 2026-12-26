local app, entry, directory = ...
assert(type(app) == "string" and app ~= "", "缺少应用 ID")
assert(type(entry) == "string" and entry ~= "", "缺少协议入口文件")
local script_dir = arg[0]:match("^(.*)/[^/]+$") or "."
local platform_dir = script_dir:gsub("/deploy$", "")
local export_path = dofile(platform_dir .. "/../skynet_base/etc/export_path.lua")
local cfg = export_path.load(platform_dir .. "/etc/config.path")
package.path = cfg.lua_path .. ";" .. package.path
package.cpath = cfg.lua_cpath .. ";" .. package.cpath
assert(require("network.frame").valid_app(app), "应用 ID 无效: " .. app)
require("helper.protobuf").load(directory or (cfg.common_root .. "proto"), entry)
local codec = require("network.protocol"):new()
codec:init(app)
codec:validate()
