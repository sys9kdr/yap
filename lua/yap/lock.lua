--- Lockfile persistence. The lockfile is intentionally small: identity, source, resolved revision, and the revision
--- constraint that produced it. It never records runtime state.
local atomic = require("yap.internal.atomic")
local uv = vim.uv

local M = {}

---@return table
function M.empty()
	return { version = 1, plugins = {} }
end

--- Plugin ids become path components under the package root, so a lockfile must never be able to escape it.
---@param id any
---@return boolean
function M.valid_id(id)
	if type(id) ~= "string" or id == "" or id == "." or id == ".." then
		return false
	end
	if id:find(".yap-tmp-", 1, true) or id:find(".yap-old-", 1, true) then
		return false
	end
	for i = 1, #id do
		local b = id:byte(i)
		if
			b <= 32
			or b == 127
			or b == 47 -- /
			or b == 92 -- \
			or b == 42 -- *
			or b == 63 -- ?
			or b == 91 -- [
			or b == 93 -- ]
			or b == 123 -- {
			or b == 125 -- }
		then
			return false
		end
	end
	return true
end

---@param value any
---@return boolean
local function is_nil(value)
	return value == nil or (vim.NIL ~= nil and value == vim.NIL)
end

---@param path string
---@param id any
---@param field string
local function invalid_entry(path, id, field)
	error(("invalid lockfile %s: plugin %q has invalid %s"):format(path, tostring(id), field), 0)
end

---@param path string
---@param id any
---@param data any
---@return table
local function normalize_entry(path, id, data)
	if not M.valid_id(id) then
		error(("invalid lockfile %s: unsafe plugin id %q"):format(path, tostring(id)), 0)
	end
	if type(data) ~= "table" then
		error(("invalid lockfile %s: plugin %q entry must be a table"):format(path, tostring(id)), 0)
	end
	local clean = {}
	for _, field in ipairs({ "src", "rev", "version", "branch", "tag", "commit" }) do
		local value = data[field]
		if is_nil(value) then
			clean[field] = nil
		elseif type(value) == "string" then
			clean[field] = value
		else
			invalid_entry(path, id, field)
		end
	end
	local pin = data.pin
	if is_nil(pin) then
		clean.pin = nil
	elseif type(pin) == "boolean" then
		clean.pin = pin
	else
		invalid_entry(path, id, "pin")
	end
	return clean
end

---@param path string
---@return table
function M.read(path)
	local raw = atomic.read_all(path)
	if raw == nil then
		if not uv.fs_stat(path) then
			return M.empty()
		end
		error(("invalid lockfile %s: cannot read"):format(path), 0)
	end
	if raw == "" then
		return M.empty()
	end
	local ok, decoded = pcall(vim.json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		error(("invalid lockfile %s: %s"):format(path, tostring(decoded)), 0)
	end
	local plugins = decoded.plugins
	if type(plugins) ~= "table" then
		plugins = {}
	end
	local clean_plugins = {}
	for id, data in pairs(plugins) do
		clean_plugins[id] = normalize_entry(path, id, data)
	end
	decoded.plugins = clean_plugins
	decoded.version = type(decoded.version) == "number" and decoded.version or 1
	return decoded
end

--- Write atomically: a crash or full disk must not truncate the previous lockfile.
---@param path string
---@param lock table
function M.write(path, lock)
	local data = vim.json.encode(lock, { indent = "  ", sort_keys = true }) .. "\n"
	local ok, err = atomic.write(path, data)
	if not ok then
		error(("could not write lockfile %s: %s"):format(path, tostring(err)), 0)
	end
end

return M
