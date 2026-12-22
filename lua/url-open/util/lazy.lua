local require, type = require, type
local setmetatable, getmetatable = setmetatable, getmetatable

--- Lazy module proxy utilities.
---
--- Supported formats:
---   Module name string passed to `require()` (e.g. "witch-colors.util.net")
---
--- API:
---   require(name, on_load?) -> proxy
---   get(name) -> proxy|nil
---   is_loaded(name) -> boolean
---
--- @module 'witch-colors.util.lazy'
--- @author Tran Vo Son Tung
--- @license Apache-2.0

---@type table<string, table>
local proxies = {}

local M = {}

local function load(proxy)
	local mt = getmetatable(proxy)
	local mod = require(mt.name)
	local on_load = mt.on_load
	mt.name, mt.on_load = nil, nil
	if on_load then
		if type(on_load) == "function" then
			on_load(mod)
		else
			for i = 1, #on_load do
				on_load[i](mod)
			end
		end
	end
	mt.loaded = mod
	mt.__index = type(mod) == "table" and mod or nil
	mt.__call = function(_, ...)
		return mod(...)
	end
	return mod
end

local function index_unloaded(proxy, key)
	return load(proxy)[key]
end

local function call_unloaded(proxy, ...)
	return load(proxy)(...)
end

---Create (or reuse) a lazy proxy for a module.
---The real module is required on first field access or call.
---
---If the module name was already registered, returns the existing proxy.
---If `on_load` is provided after the module is loaded, it runs immediately.
---
---LuaLS can't infer a module type from a custom wrapper argument, so annotate
---the call site with the module name:
---
---  ---@module "witch-colors.util.net"
---  local net = lazy.require("witch-colors.util.net")
---@generic T
---@param name string Module name passed to `require()`
---@param on_load? fun(mod: T) Callback run once after the module is loaded
---@return T proxy Lazy proxy/module (type comes from the call-site `---@module`)
function M.require(name, on_load)
	local proxy = proxies[name]
	if proxy then
		if on_load == nil then return proxy end
		local mt = getmetatable(proxy)
		local loaded = mt.loaded
		if loaded then
			on_load(loaded)
			return proxy
		end
		local prev = mt.on_load
		if prev == nil then
			mt.on_load = on_load
		elseif type(prev) == "function" then
			mt.on_load = { prev, on_load }
		else
			prev[#prev + 1] = on_load
		end
		return proxy
	end

	proxy = setmetatable({}, {
		name = name,
		on_load = on_load,
		__index = index_unloaded,
		__call = call_unloaded,
	})
	proxies[name] = proxy
	return proxy
end

---Get an existing lazy proxy by module name.
---@param name string
---@return table|nil proxy
function M.get(name)
	return proxies[name]
end

---Check whether a lazy module has been loaded.
---@param name string
---@return boolean
function M.is_loaded(name)
	local proxy = proxies[name]
	return proxy ~= nil and getmetatable(proxy).loaded ~= nil
end

return setmetatable(M, {
	__call = function(_, name, on_load)
		return M.require(name, on_load)
	end,
})
