--- Opt-in LuaRocks/rockspec build integration for yap.
---
--- This module is intentionally outside yap's startup/hot graph and is never required by core. Wire it
--- explicitly on a managed plugin:
---
---   build = function(plugin)
---     require("yap.extras.rockspec").build(plugin)
---   end
---
--- Contract:
---   * Discovers top-level `*.rockspec` files in `plugin.dir` in sorted order. One file is selected
---     automatically; when several exist, pass `{ rockspec = "<basename>" }` as the second argument.
---   * Runs `luarocks make <rockspec> --tree .yap-rocks --deps-mode=<mode>` via `vim.system` with an argv
---     list (never a shell string) and `cwd = plugin.dir`. `deps_mode` defaults to `"none"` so builds do not
---     resolve dependencies from the network; `plugin.offline` (yap's offline option) always forces `"none"`.
---   * Installs into `<plugin.dir>/.yap-rocks`, then copies modules from its `share/lua/<ver>` and
---     `lib/lua/<ver>` trees into `<plugin.dir>/lua` so Neovim's runtime loader can require them. Existing
---     files in `lua/` are never overwritten.
---   * Intended for yap's managed temporary checkout during `sync()`/`update()`. Failure raises, yap discards
---     the checkout, and the previous installation remains intact. Cwd and 'runtimepath' are never modified.
local uv = vim.uv

local M = {}

local TREE_DIR = ".yap-rocks"
local VALID_DEPS_MODES = {
	none = true,
	one = true,
	order = true,
	all = true,
}

---@param fmt string
---@return nil
local function fail(fmt, ...)
	error("yap.extras.rockspec: " .. fmt:format(...), 0)
end

---@param path string
local function rm_tree(path)
	local st = uv.fs_lstat(path)
	if not st then
		return
	end
	if st.type == "directory" then
		local handle = uv.fs_scandir(path)
		if handle then
			while true do
				local name = uv.fs_scandir_next(handle)
				if not name then
					break
				end
				rm_tree(path .. "/" .. name)
			end
		end
		local ok, err = uv.fs_rmdir(path)
		if not ok then
			fail("could not remove %s: %s", path, tostring(err))
		end
	else
		local ok, err = uv.fs_unlink(path)
		if not ok then
			fail("could not remove %s: %s", path, tostring(err))
		end
	end
end

---@param path string
local function mkdir_p(path)
	local st = uv.fs_stat(path)
	if st then
		if st.type ~= "directory" then
			fail("path is not a directory: %s", path)
		end
		return
	end
	local parent = path:match("^(.*)/[^/]+$")
	if parent and parent ~= "" and parent ~= path then
		mkdir_p(parent)
	end
	local ok, err = uv.fs_mkdir(path, 493)
	if not ok and not tostring(err):find("EEXIST", 1, true) then
		fail("could not create directory %s: %s", path, tostring(err))
	end
end

---@param dir string
---@return string[]
local function discover_rockspecs(dir)
	local handle = uv.fs_scandir(dir)
	if not handle then
		fail("could not read plugin directory %s", dir)
	end
	local names = {}
	while true do
		local name = uv.fs_scandir_next(handle)
		if not name then
			break
		end
		if name:sub(-9) == ".rockspec" then
			local st = uv.fs_stat(dir .. "/" .. name)
			if st and st.type == "file" then
				names[#names + 1] = name
			end
		end
	end
	table.sort(names)
	return names
end

---@param names string[]
---@param dir string
---@param opts table
---@return string
local function select_rockspec(names, dir, opts)
	if #names == 0 then
		fail("no *.rockspec file found in %s", dir)
	end
	local chosen = opts.rockspec
	if chosen ~= nil then
		if type(chosen) ~= "string" or chosen == "" or chosen:find("[/\\]") or chosen == "." or chosen == ".." then
			fail("rockspec must be a top-level filename in plugin.dir")
		end
		for _, name in ipairs(names) do
			if name == chosen then
				return chosen
			end
		end
		fail("rockspec %q not found in %s (found: %s)", chosen, dir, table.concat(names, ", "))
	end
	if #names > 1 then
		fail(
			"multiple rockspec files found in %s: %s; select one with require('yap.extras.rockspec').build(plugin, { rockspec = '<name>' })",
			dir,
			table.concat(names, ", ")
		)
	end
	return names[1]
end

---@param root string
---@param prefix string
---@param out { src: string, rel: string }[]
local function collect_files(root, prefix, out)
	local handle = uv.fs_scandir(root)
	if not handle then
		return
	end
	local entries = {}
	while true do
		local name, kind = uv.fs_scandir_next(handle)
		if not name then
			break
		end
		if kind == nil then
			local st = uv.fs_stat(root .. "/" .. name)
			kind = st and st.type or nil
		end
		entries[#entries + 1] = { name = name, kind = kind }
	end
	table.sort(entries, function(a, b)
		return a.name < b.name
	end)
	for _, entry in ipairs(entries) do
		local full = root .. "/" .. entry.name
		local rel = prefix == "" and entry.name or (prefix .. "/" .. entry.name)
		if entry.kind == "directory" then
			collect_files(full, rel, out)
		elseif entry.kind == "file" then
			out[#out + 1] = { src = full, rel = rel }
		elseif entry.kind == "link" then
			local st = uv.fs_stat(full)
			if st and st.type == "file" then
				out[#out + 1] = { src = full, rel = rel }
			end
		end
	end
end

---@param tree string
---@return { src: string, rel: string }[]
local function collect_modules(tree)
	local files, seen = {}, {}
	for _, base in ipairs({ "share/lua", "lib/lua" }) do
		local root = tree .. "/" .. base
		local handle = uv.fs_scandir(root)
		if handle then
			local versions = {}
			while true do
				local name, kind = uv.fs_scandir_next(handle)
				if not name then
					break
				end
				if kind == nil then
					local st = uv.fs_stat(root .. "/" .. name)
					kind = st and st.type or nil
				end
				if kind == "directory" then
					versions[#versions + 1] = name
				end
			end
			table.sort(versions)
			for _, version in ipairs(versions) do
				local list = {}
				collect_files(root .. "/" .. version, "", list)
				for _, file in ipairs(list) do
					if seen[file.rel] then
						fail("rockspec installed duplicate module path %q in %s", file.rel, tree)
					end
					seen[file.rel] = true
					files[#files + 1] = file
				end
			end
		end
	end
	table.sort(files, function(a, b)
		return a.rel < b.rel
	end)
	return files
end

---@param dir string
---@param tree string
local function export_modules(dir, tree)
	local files = collect_modules(tree)
	if #files == 0 then
		return
	end
	local lua_root = dir .. "/lua"
	for _, file in ipairs(files) do
		local dest = lua_root .. "/" .. file.rel
		if uv.fs_lstat(dest) ~= nil then
			fail("rockspec build would overwrite existing plugin file %s", dest)
		end
	end
	local copied = {}
	local ok, err = pcall(function()
		mkdir_p(lua_root)
		for _, file in ipairs(files) do
			local dest = lua_root .. "/" .. file.rel
			local parent = dest:match("^(.*)/[^/]+$")
			if parent and parent ~= "" then
				mkdir_p(parent)
			end
			local copied_ok, copy_err = uv.fs_copyfile(file.src, dest)
			if not copied_ok then
				fail("could not copy rockspec module %s to %s: %s", file.src, dest, tostring(copy_err))
			end
			copied[#copied + 1] = dest
		end
	end)
	if not ok then
		for i = #copied, 1, -1 do
			pcall(uv.fs_unlink, copied[i])
		end
		error(err, 0)
	end
end

---@param dir string
---@param rockspec string
---@param deps_mode string
local function run_luarocks(dir, rockspec, deps_mode)
	local argv = {
		"luarocks",
		"make",
		rockspec,
		"--tree",
		TREE_DIR,
		"--deps-mode=" .. deps_mode,
	}
	local started, proc = pcall(vim.system, argv, { cwd = dir, text = true })
	if not started then
		local msg = tostring(proc)
		if msg:find("ENOENT", 1, true) then
			fail("luarocks executable not found on PATH (install LuaRocks or remove the opt-in rockspec build): %s", msg)
		end
		fail("could not start luarocks: %s", msg)
	end
	local waited, res = pcall(function()
		return proc:wait()
	end)
	if not waited then
		fail("luarocks invocation failed: %s", tostring(res))
	end
	if res.code ~= 0 or (res.signal or 0) ~= 0 then
		local signal = res.signal or 0
		local code = res.code or -1
		local detail = (res.stderr or ""):gsub("%s+$", "")
		if detail == "" then
			detail = (res.stdout or ""):gsub("%s+$", "")
		end
		if detail == "" then
			detail = "(no output)"
		end
		local status = signal ~= 0 and ("signal " .. signal) or ("exit " .. code)
		fail("luarocks make failed for %s (%s): %s", rockspec, status, detail)
	end
end

--- Build a managed plugin with LuaRocks. Raises on any failure so yap aborts the checkout swap.
---@param plugin table Plugin view passed to a yap build function (uses `dir`, `offline` and optional `name`).
---@param opts? { rockspec?: string, deps_mode?: "none"|"one"|"order"|"all", offline?: boolean }
---@return boolean
function M.build(plugin, opts)
	opts = opts or {}
	if type(opts) ~= "table" then
		fail("opts must be a table")
	end
	if type(plugin) ~= "table" then
		fail("plugin must be a table with a dir field")
	end
	local raw_dir = plugin.dir
	if type(raw_dir) ~= "string" or raw_dir == "" then
		fail("plugin.dir must be a non-empty string")
	end
	local dir = uv.fs_realpath(raw_dir)
	if not dir then
		fail("plugin.dir does not exist: %s", raw_dir)
	end
	local dir_stat = uv.fs_stat(dir)
	if not dir_stat or dir_stat.type ~= "directory" then
		fail("plugin.dir is not a directory: %s", raw_dir)
	end

	local deps_mode = opts.deps_mode
	if deps_mode == nil then
		deps_mode = "none"
	end
	if type(deps_mode) ~= "string" or not VALID_DEPS_MODES[deps_mode] then
		fail("deps_mode must be one of none, one, order, all")
	end
	-- yap's offline option always wins over an explicit dependency mode: no network dependency resolution.
	if opts.offline == true or plugin.offline == true then
		deps_mode = "none"
	end

	local names = discover_rockspecs(dir)
	local rockspec = select_rockspec(names, dir, opts)
	local tree = dir .. "/" .. TREE_DIR
	local tree_stat = uv.fs_lstat(tree)
	if tree_stat then
		if tree_stat.type ~= "directory" then
			fail("refusing to replace non-directory %s", tree)
		end
		rm_tree(tree)
	end

	local ran, run_err = pcall(run_luarocks, dir, rockspec, deps_mode)
	if not ran then
		pcall(rm_tree, tree)
		error(run_err, 0)
	end
	local exported, export_err = pcall(export_modules, dir, tree)
	if not exported then
		pcall(rm_tree, tree)
		error(export_err, 0)
	end
	return true
end

return M
