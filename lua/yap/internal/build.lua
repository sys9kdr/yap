--- Synchronous build runner. Installation and update happen in a temporary checkout, so the build must finish (and
--- succeed) before the directory is swapped into place; an asynchronous job could outlive the decision to keep or
--- discard it. Items of one plugin run in order.
local M = {}

--- Run one build item with the checkout as cwd, restoring the previous directory even if the item fails.
---@param dir string
---@param fn fun(): any
---@return boolean ok
---@return any result
local function with_cwd(dir, fn)
	local uv = vim.uv
	local previous = uv.cwd()
	if dir ~= "" and dir ~= previous then
		uv.chdir(dir)
	end
	local ok, result = pcall(fn)
	if uv.cwd() ~= previous then
		pcall(uv.chdir, previous)
	end
	return ok, result
end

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

--- Was the Ex command invoked by `item` already defined before the build started? A missing command is retried only
--- after preparation; an existing command whose callback raises an E492-like error must not be run twice.
---@param item string
---@return boolean
local function command_defined(item)
	local ok, parsed = pcall(vim.api.nvim_parse_cmd, item, {})
	local name = ok and type(parsed) == "table" and parsed.cmd or nil
	if type(name) ~= "string" or name == "" then
		local missing = tostring(parsed):match("Not an editor command: ([^\n]+)")
		if missing then
			missing = missing:gsub("^%s*:?%s*", "")
			missing = missing:gsub("^[%d%,%.%$%%'<>%-]+", "")
			missing = missing:gsub("!.*$", "")
			name = missing:match("^([%a_][%w_]*)")
		end
	end
	if type(name) ~= "string" or name == "" then
		local rest = item:gsub("^%s*:?%s*", "")
		name = rest:match("^([%a_][%w_]*)")
	end
	if type(name) ~= "string" or name == "" then
		-- Cannot prove the command was absent: be conservative and never retry.
		return true
	end
	return vim.fn.exists(":" .. name) ~= 0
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
			local ok, err = with_cwd(plugin.dir, function()
				local prepared, prep_err = prepare_plugin(plugin)
				if not prepared then
					error(prep_err, 0)
				end
				return item(plugin)
			end)
			if not ok then
				return false, tostring(err)
			end
		elseif type(item) == "string" and item:sub(1, 1) == ":" then
			local defined_before = command_defined(item)
			local ok, err = with_cwd(plugin.dir, function()
				return vim.cmd(item)
			end)
			if not ok and not defined_before and plugin.prepare and tostring(err):find("Not an editor command", 1, true) then
				local prepared, prep_err = with_cwd(plugin.dir, function()
					local ok_prep, err_prep = pcall(plugin.prepare)
					if not ok_prep then
						error(err_prep, 0)
					end
					return true
				end)
				plugin.prepare = nil
				if prepared then
					ok, err = with_cwd(plugin.dir, function()
						return vim.cmd(item)
					end)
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
			local ok, err = with_cwd(plugin.dir, function()
				local prepared, prep_err = prepare_plugin(plugin)
				if not prepared then
					error(prep_err, 0)
				end
				local chunk, load_err = loadfile(plugin.dir .. "/" .. item)
				if not chunk then
					error(load_err, 0)
				end
				return chunk(plugin)
			end)
			if not ok then
				return false, tostring(err)
			end
		elseif type(item) == "string" then
			-- Match lazy.nvim: honor the user's shell ($SHELL, falling back to 'shell'), with /c for cmd.exe.
			local shell = vim.env.SHELL
			if not shell or shell == "" then
				shell = vim.o.shell
			end
			if not shell or shell == "" then
				shell = "sh"
			end
			local shell_args = shell:lower():find("cmd.exe", 1, true) and "/c" or "-c"
			local ok, res = pcall(vim.system, { shell, shell_args, item }, { cwd = plugin.dir, text = true })
			if not ok then
				return false, tostring(res)
			end
			local res2 = res:wait()
			if res2.code ~= 0 or (res2.signal or 0) ~= 0 then
				return false,
					("%s (exit %d, signal %d): %s"):format(
						item,
						res2.code or -1,
						res2.signal or 0,
						(res2.stderr or ""):gsub("%s+$", "")
					)
			end
		else
			return false, ("build item %d has an unsupported type %s"):format(i, type(item))
		end
	end
	return true
end

return M
