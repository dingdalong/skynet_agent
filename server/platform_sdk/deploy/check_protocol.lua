local app, entry, directory = ...
local script_dir = arg[0]:match("^(.*)/[^/]+$") or "."
local platform_dir = script_dir:gsub("/deploy$", "")
local export_path = dofile(platform_dir .. "/../server_template/etc/export_path.lua")
local cfg = export_path.load(platform_dir .. "/etc/config.path")
package.path = cfg.lua_path .. ";" .. package.path
package.cpath = cfg.lua_cpath .. ";" .. package.cpath
require("helper.protobuf").load(directory or (cfg.common_root .. "proto"), entry)
local codec = require("network.protocol"):new()
codec:init(app)
codec:validate()
