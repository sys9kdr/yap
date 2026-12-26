--- Synchronous build runner. Installation and update happen in a temporary checkout, so the build must finish (and
--- succeed) before the directory is swapped into place; an asynchronous job could outlive the decision to keep or
--- discard it. Items of one plugin run in order.
local M = {}

--- Lua builds (functions and `*.lua` files) typically `require` the plugin itself; the checkout is only in a temporary
--- directory, so it must be made resolvable first (idempotent). A prepare failure is fatal: the build would misfire.
---@param plugin { name: string, dir: string, spec: table, prepare?: fun() }
---@return boolean ok
---@return string? err
local function prepare_plugin(plugin)
	if plugin.prepare then
		local prepared, prep_err = pcall(plugin.prepare)
		if not prepared then
			return false, ("could not prepare the plugin for its build: %s"):format(tostring(prep_err))
		end
	end
	return true
end

---@param build string|fun(plugin: table)|(string|fun(plugin: table))[]
---@param plugin { name: string, dir: string, spec: table, prepare?: fun() }
---@return boolean ok
---@return string? err
function M.run_sync(build, plugin)
	local items = type(build) == "table" and build or { build }
	for i = 1, #items do
		local item = items[i]
		if type(item) == "function" then
			local prepared, prep_err = prepare_plugin(plugin)
			if not prepared then
				return false, prep_err
			end
			local ok, err = pcall(item, plugin)
			if not ok then
				return false, tostring(err)
			end
		elseif type(item) == "string" and item:sub(1, 1) == ":" then
			local ok, err = pcall(vim.cmd, item)
			if not ok and plugin.prepare then
				local prepared, prep_err = pcall(plugin.prepare)
				plugin.prepare = nil
				if prepared then
					ok, err = pcall(vim.cmd, item)
				else
					err = ("%s (could not prepare the plugin: %s)"):format(tostring(err), tostring(prep_err))
				end
			end
			if not ok then
				return false, tostring(err)
			end
		elseif type(item) == "string" and item:match("%.lua$") then
			-- A Lua build file is resolved relative to the plugin checkout and receives the same plugin table context
			-- as a function build (including the prepared runtimepath).
			local prepared, prep_err = prepare_plugin(plugin)
			if not prepared then
				return false, prep_err
			end
			local chunk, load_err = loadfile(plugin.dir .. "/" .. item)
			if not chunk then
				return false, tostring(load_err)
			end
			local ok, err = pcall(chunk, plugin)
			if not ok then
				return false, tostring(err)
			end
		elseif type(item) == "string" then
			local ok, res = pcall(vim.system, { "sh", "-c", item }, { cwd = plugin.dir, text = true })
			if not ok then
				return false, tostring(res)
			end
			local res2 = res:wait()
			if res2.code ~= 0 then
				return false, ("%s (exit %d): %s"):format(item, res2.code or -1, (res2.stderr or ""):gsub("%s+$", ""))
			end
		else
			return false, ("build item %d has an unsupported type %s"):format(i, type(item))
		end
	end
	return true
end

return M
