local uv = vim.uv

-- Load-state owner kept in this hot module instead of a separate tiny module: avoiding one extra startup require
-- saves parse/lookup overhead. setup() shares one instance so :Yap reload preserves load state; direct build_plan
-- callers get a fresh instance per plan.
local Loader = {}
Loader.__index = Loader

---@return YapLoader
local function new_loader()
	return setmetatable({
		by_id = {},
		pending_order = {},
		pending_replays = {},
		pre_sourced_rtp = {},
		finalizer_installed = false,
	}, Loader)
end

---@param id string
---@return YapLoadRecord
function Loader:record(id)
	local r = self.by_id[id]
	if not r then
		r = {}
		self.by_id[id] = r
	end
	return r
end

local shared_loader
---@return YapLoader
local function shared_loader_instance()
	if not shared_loader then
		shared_loader = new_loader()
	end
	return shared_loader
end

-- 'runtimepath' is a comma-separated option: a path containing a comma needs `\,`, and Neovim expands environment
-- variables and wildcards in option entries, so literal `$` and glob metacharacters need a backslash as well.
local function has_rtp_special(path)
	return path:find("\\", 1, true)
		or path:find(",", 1, true)
		or path:find("[", 1, true)
		or path:find("]", 1, true)
		or path:find("{", 1, true)
		or path:find("}", 1, true)
		or path:find("*", 1, true)
		or path:find("?", 1, true)
		or path:find("$", 1, true)
		or path:find("`", 1, true)
end

---@param path string
---@return string
local function rtp_escape(path)
	if not has_rtp_special(path) then
		return path
	end
	return (path:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$`])", "\\%1"))
end

-- Split a raw 'runtimepath' option value on unescaped commas, keeping each entry's original escaping so entries we do
-- not touch round-trip unchanged (including trailing empty entries).
---@param rtp string
---@return string[]
local function rtp_split(rtp)
	if rtp == "" then
		return {}
	end
	local entries = {}
	local start = 1
	if not rtp:find("\\", 1, true) then
		-- Common case: no escaped commas/backslashes. Plain C `find` per entry beats walking every byte in Lua.
		while true do
			local comma = rtp:find(",", start, true)
			if not comma then
				entries[#entries + 1] = rtp:sub(start)
				return entries
			end
			entries[#entries + 1] = rtp:sub(start, comma - 1)
			start = comma + 1
		end
	end
	local i = 1
	local len = #rtp
	while i <= len do
		local ch = rtp:sub(i, i)
		if ch == "\\" and i < len then
			i = i + 2
		elseif ch == "," then
			entries[#entries + 1] = rtp:sub(start, i - 1)
			start = i + 1
			i = i + 1
		else
			i = i + 1
		end
	end
	entries[#entries + 1] = rtp:sub(start)
	return entries
end

---@param raw string
---@return string
local function rtp_unescape(raw)
	if not raw:find("\\", 1, true) then
		return raw
	end
	local out = {}
	local i = 1
	local len = #raw
	while i <= len do
		local ch = raw:sub(i, i)
		if ch == "\\" and i < len then
			out[#out + 1] = raw:sub(i + 1, i + 1)
			i = i + 2
		else
			out[#out + 1] = ch
			i = i + 1
		end
	end
	return table.concat(out)
end

-- Option rollback transaction for setup(): yap records only the option entries it adds or removes, so a failed
-- setup/reload can undo its own changes without erasing 'runtimepath'/'packpath' edits made by user init/config hooks
-- during the failed attempt. Kept nil outside setup() so normal runtime option mutations stay zero-overhead.
local option_txn

---@param option "runtimepath"|"packpath"
---@param path string
local function record_option_add(option, path)
	local state = option_txn and option_txn[option]
	if state then
		local added = state.added
		if not added then
			added = {}
			state.added = added
		end
		added[path] = true
	end
end

---@param option "runtimepath"|"packpath"
---@param path string
---@param raw string
---@param index integer
local function record_option_remove(option, path, raw, index)
	local state = option_txn and option_txn[option]
	if state then
		local removed = state.removed
		if not removed then
			removed = {}
			state.removed = removed
		end
		removed[path] = { raw = raw, index = index }
	end
end

--- Prepend `path` to 'runtimepath' without materializing the option through `vim.opt.rtp` when it is not present yet
--- (the startup case); a cold `vim.opt` get/prepend costs tens of microseconds. Escapes commas, `$` and wildcard
--- metacharacters because Neovim expands them in option values, and leaves an already-present entry in place.
---@param path string
local function prepend_rtp(path)
	local rtp = vim.o.runtimepath
	if rtp == "" then
		vim.o.runtimepath = rtp_escape(path)
		record_option_add("runtimepath", path)
		return true
	end
	for _, raw in ipairs(rtp_split(rtp)) do
		if rtp_unescape(raw) == path then
			return false
		end
	end
	vim.o.runtimepath = rtp_escape(path) .. "," .. rtp
	record_option_add("runtimepath", path)
	return true
end

--- Remove every exact `path` entry from 'runtimepath' without expanding wildcard entries.
---@param path string
local function remove_rtp(path)
	local rtp = vim.o.runtimepath
	local out = {}
	local removed = false
	local index = 0
	for _, raw in ipairs(rtp_split(rtp)) do
		index = index + 1
		if rtp_unescape(raw) ~= path then
			out[#out + 1] = raw
		else
			removed = true
			record_option_remove("runtimepath", path, raw, index)
		end
	end
	if removed then
		vim.o.runtimepath = table.concat(out, ",")
	end
end

--- Add a package directory and its existing `after/` sibling to 'runtimepath' in native `:packadd` order (main
--- directory first, then `after/`). `prepend_rtp` deduplicates entries already on 'runtimepath', so calling it for
--- `after/` first and the main directory second also repairs a reversed pair left by older yap when the entries are
--- new.
---@param dir string
local function prepend_plugin_rtp(dir)
	local after_dir = dir .. "/after"
	local after_added = false
	if uv.fs_stat(after_dir) then
		after_added = prepend_rtp(after_dir)
	end
	local main_added = prepend_rtp(dir)
	return main_added, after_added
end

--- Batch form of `prepend_plugin_rtp` for deferred eager local dirs. Applies the same reverse activation order,
--- dir-before-`after/` order and existing-entry deduplication as calling `prepend_plugin_rtp` per directory, but
--- reads and writes 'runtimepath' once instead of rescanning and copying it for every directory. `dirs` is in
--- activation order, so the resulting prefix is too (dependencies before dependents, higher priority first).
---@param dirs string[]
local function prepend_plugin_rtp_batch(dirs)
	local n = #dirs
	local added_set = {}
	if n == 0 then
		return added_set
	end
	local rtp = vim.o.runtimepath
	local present = {}
	if rtp ~= "" then
		for _, raw in ipairs(rtp_split(rtp)) do
			present[rtp_unescape(raw)] = true
		end
	end
	local added = {}
	for i = n, 1, -1 do
		local dir = dirs[i]
		local after_dir = dir .. "/after"
		if not present[after_dir] and uv.fs_stat(after_dir) then
			present[after_dir] = true
			added[#added + 1] = after_dir
		end
		if not present[dir] then
			present[dir] = true
			added[#added + 1] = dir
		end
	end
	if #added == 0 then
		return added_set
	end
	local parts = {}
	for i = #added, 1, -1 do
		parts[#parts + 1] = rtp_escape(added[i])
	end
	local prefix = table.concat(parts, ",")
	vim.o.runtimepath = rtp == "" and prefix or (prefix .. "," .. rtp)
	for _, dir in ipairs(added) do
		added_set[dir] = true
		record_option_add("runtimepath", dir)
	end
	return added_set
end

-- Module-level so a rebuilt plan clears the previous plan's preload entries instead of stacking stale trigger closures.
local installed_preloads = {}

-- Declared module -> loader for its submodules (`codediff` covers `codediff.config`, which lazy.nvim also loads on).
-- Replaced wholesale by every plan.
---@type table<string, fun(modname: string): any>
local submodule_triggers = {}

-- The latest plan's after/plugin entry point (see `early_startup_hooks`). Module-level so `after/plugin/yap.lua`, which
-- Neovim sources without knowing any plan, can reach it through `require("yap.plan").run_startup_hooks()`.
---@type (fun())?
local startup_hooks_runner

-- Latest plan's lazy-module lookup for unloaded plugins (lazy.nvim auto-require parity). Replaced on every plan build.
---@type (fun(modname: string): fun()?)|nil
local auto_module_loader

-- Appended to package.loaders, so it runs only after every other loader missed: requires that resolve stay untouched.
local function submodule_searcher(modname)
	local prefix = modname
	while true do
		prefix = prefix:match("^(.+)%.[^.]+$")
		if not prefix then
			break
		end
		local trigger = submodule_triggers[prefix]
		if trigger then
			return trigger
		end
	end
	if auto_module_loader then
		return auto_module_loader(modname)
	end
	return nil
end

-- { { mode, lhs, desc, buf? } }. Module-level for the same reason; ownership-guarded deletion lets a plugin map
-- that took over the lhs survive a rebuild.
local installed_keys = {}

-- `init` runs once per plugin per process; a reload refreshes triggers without re-running startup-only init hooks.
local ran_inits = {}

-- `User VeryLazy` is emitted once per process; reloading after startup must not emit it a second time.
local verylazy_fired = false

-- Module-level flag so dispatch is never required at cold startup just to clear uninstalled stubs.
local has_run_plan = false

-- Generation-scoped augroups keep the previous plan's autocmds intact until the new plan has fully applied, so a
-- failed setup()/reload() can discard only the new groups. `active_plan_groups` tracks the committed generation.
local plan_generation = 0
local active_plan_groups = {}

-- During plan application, keymap changes record the pre-apply map for each touched (mode, lhs, buffer) so a failure
-- can restore old triggers instead of leaving a partially installed plan.
local active_key_txn

-- Paths whose ftdetect files were pre-sourced for a lazy `ft` trigger. Shared across plan rebuilds like lazy.nvim's
-- Loader.did_ftdetect so reloading a plan does not run the same detection scripts again.
local sourced_ftdetect = {}

--- Neovim's runtime-file lookup expands `$VAR` and treats some glob bracket/brace characters specially even when
--- 'runtimepath' entries are escaped, so plugin/ and after/plugin/ files in such a local directory are not resolved by
--- Neovim's startup passes and must be sourced explicitly by yap.
---@param dir string
---@return boolean
local function local_dir_native_runtime_ok(dir)
	return not (
		dir:find("$", 1, true)
		or dir:find("[", 1, true)
		or dir:find("]", 1, true)
		or dir:find("{", 1, true)
		or dir:find("}", 1, true)
		or dir:find("`", 1, true)
	)
end

--- Managed packages are activated through `:packadd`/packpath, where Neovim inserts the package path into
--- 'runtimepath' unescaped; a comma there splits the entry even though yap itself escapes its own runtimepath edits.
---@param dir string
---@return boolean
local function managed_dir_native_start_ok(dir)
	return local_dir_native_runtime_ok(dir) and not dir:find(",", 1, true)
end

--- Neovim's startup plugin pass can still resolve `plugin/` files through the packpath wildcard when the only
--- special character is a comma, but it misses `ftdetect/` and `after/plugin/` (and the wildcard path does not
--- resolve modules). Other special characters make the wildcard lookup fail too.
---@param dir string
---@return boolean
local function managed_start_native_plugin_ok(dir)
	return local_dir_native_runtime_ok(dir)
end

--- Compiled local entries carry their special-path verdict from spec.compile; annotated managed entries carry theirs
--- from init.lua annotate(). Direct build_plan callers with manually built entries fall back to the runtime scans.
---@param entry table
---@param dir string
---@return boolean
local function entry_local_native_runtime_ok(entry, dir)
	local precomputed = entry.local_native_runtime_ok
	if precomputed ~= nil then
		return precomputed
	end
	return local_dir_native_runtime_ok(dir)
end

---@param entry table
---@param dir string
---@return boolean
local function entry_managed_native_start_ok(entry, dir)
	local precomputed = entry.managed_native_start_ok
	if precomputed ~= nil then
		return precomputed
	end
	return managed_dir_native_start_ok(dir)
end

---@param entry table
---@param dir string
---@return boolean
local function entry_managed_start_native_plugin_ok(entry, dir)
	local precomputed = entry.managed_start_native_plugin_ok
	if precomputed ~= nil then
		return precomputed
	end
	return managed_start_native_plugin_ok(dir)
end

---@param path string
---@return boolean
local function in_rtp(path)
	local paths = vim.api.nvim_list_runtime_paths()
	for i = 1, #paths do
		if paths[i] == path then
			return true
		end
	end
	return false
end

--- Source a lazy ft plugin's ftdetect files so its own filetype detection runs before activation.
---@param dir string
local function source_ftdetect(dir)
	if sourced_ftdetect[dir] or not uv.fs_stat(dir .. "/ftdetect") then
		return
	end
	if
		dir:find("\\", 1, true)
		or dir:find("[", 1, true)
		or dir:find("]", 1, true)
		or dir:find("{", 1, true)
		or dir:find("}", 1, true)
		or dir:find("*", 1, true)
		or dir:find("?", 1, true)
		or dir:find("$", 1, true)
		or dir:find("`", 1, true)
	then
		require("yap.internal.plan_cold").source_ftdetect(dir, sourced_ftdetect)
		return
	end
	-- Plain paths skip the cold helper module requires: the glob needs no escaping and the source path needs no `$`
	-- rewrite, while structured `:source` keeps `#`, `%`, wildcards and `|` literal.
	local files = vim.fn.glob(dir .. "/ftdetect/**/*.{lua,vim}", true, true)
	if #files == 0 then
		return
	end
	sourced_ftdetect[dir] = true
	table.sort(files)
	pcall(vim.cmd, "augroup filetypedetect")
	for _, file in ipairs(files) do
		local ok, err = pcall(vim.cmd.source, { file, magic = { file = false, bar = false } })
		if not ok then
			error(err, 0)
		end
	end
	pcall(vim.cmd, "augroup END")
end

---@param id string
---@param entry YapEntry
---@param pack_dir string
---@param overrides? { dir?: string, manifest_main?: string }
---@return YapPluginView
local function plugin_view(id, entry, pack_dir, overrides)
	local lazy = entry.view_lazy
	if lazy == nil then
		lazy = entry.lazy
		if lazy == nil then
			-- An inline dependency defaults to lazy in lazy.nvim even when its eager parent activates it at startup.
			lazy = entry.inline_dep == true or not entry.eager
		end
	end
	local spec = entry.spec
	return {
		name = id,
		dir = (overrides and overrides.dir)
			or entry.dir
			or entry.install_dir
			or (entry.pkg and (pack_dir .. "/" .. entry.pack_kind .. "/" .. entry.pkg)),
		url = entry.src,
		lazy = lazy,
		opts = entry.opts,
		main = entry.main,
		manifest_main = overrides and overrides.manifest_main or nil,
		pkg = entry.pkg,
		dev = entry.dev,
		dev_path = entry.dev_path,
		priority = entry.priority,
		branch = entry.branch,
		tag = entry.tag,
		commit = entry.commit,
		version = entry.version,
		pin = entry.pin,
		enabled = entry.enabled,
		cond = entry.cond,
		silent = entry.silent,
		after = entry.after,
		build = entry.build,
		module = entry.module,
		data = entry.data,
		config = spec and spec.config,
		init = entry.init,
		event = spec and spec.event,
		cmd = spec and spec.cmd,
		ft = spec and spec.ft,
		keys = spec and spec.keys,
		dependencies = entry.dependencies,
	}
end

--- Resolve `enabled`/`cond` once per session, like lazy.nvim. setup() resolves them once and hands the verdicts to
--- both the plan and the installer, so a false verdict also skips fetching.
---@param registry table<string, YapEntry>
---@param pack_dir string
---@return table<string, boolean> enabled_ok
---@return table<string, boolean> cond_ok
local function resolve_verdicts(registry, pack_dir)
	-- A throwing hook is contained as a warning and treated as false. Only `cond` receives the plugin argument.
	local function verdict(value, hook, id, entry)
		if type(value) ~= "function" then
			return value ~= false
		end
		local ok, res
		if entry and hook == "cond" then
			ok, res = pcall(value, plugin_view(id, entry, pack_dir))
		else
			ok, res = pcall(value)
		end
		if not ok then
			if not (entry and entry.silent) then
				require("yap.internal.diag").warn(("%s hook failed for %s: %s"):format(hook, id, tostring(res)))
			end
			return false
		end
		-- lazy.nvim treats a function-valued enabled/cond as a boolean predicate: nil/false disable the plugin.
		return res ~= nil and res ~= false
	end

	local enabled_ok, cond_ok = {}, {}
	local inline_ids
	local all_active = true
	for id, entry in pairs(registry) do
		local en = entry.enabled
		local en_ok
		if type(en) == "function" then
			en_ok = verdict(en, "enabled", id, entry)
		else
			en_ok = en ~= false
		end
		enabled_ok[id] = en_ok
		local cd = entry.cond
		local cd_ok
		if type(cd) == "function" then
			cd_ok = verdict(cd, "cond", id, entry)
		else
			cd_ok = cd ~= false
		end
		cond_ok[id] = cd_ok
		if not en_ok or not cd_ok then
			all_active = false
		end
		if entry.inline_dep then
			inline_ids = inline_ids or {}
			inline_ids[#inline_ids + 1] = id
		end
	end

	-- Inline dependencies are declared only through their parents. If every parent is disabled, drop the dep too,
	-- cascading to its own inline deps; lazy.nvim removes the disabled plugin's dependency fragments. Demoted deps
	-- move to opt/ so Neovim's native start scan cannot source them behind the plan's back. When nothing is disabled
	-- every parent is active, so the cascade is a no-op and can be skipped entirely.
	if inline_ids and not all_active then
		local active_cache = {}
		local function active(id)
			if not (enabled_ok[id] and cond_ok[id]) then
				return false
			end
			local entry = registry[id]
			if not entry.inline_dep then
				return true
			end
			local cached = active_cache[id]
			if cached ~= nil then
				return cached
			end
			active_cache[id] = false -- cycle guard; compile already rejects dependency cycles
			local parents = entry.dep_parents
			local reachable = parents == nil or #parents == 0
			if not reachable then
				for _, parent_id in ipairs(parents) do
					if active(parent_id) then
						reachable = true
						break
					end
				end
			end
			active_cache[id] = reachable
			return reachable
		end
		for _, id in ipairs(inline_ids) do
			if not active(id) then
				enabled_ok[id] = false
				local entry = registry[id]
				entry.eager = false
				entry.pack_kind = "opt"
			end
		end
	end
	return enabled_ok, cond_ok
end

---@param entry YapEntry
---@return string[]?
local function modules_array(entry)
	local modules = entry.modules
	if modules ~= nil then
		return modules
	end
	-- Fallback for direct build_plan callers whose entries were not produced by spec.compile.
	local m = entry.module
	if type(m) == "string" then
		return { m }
	end
	return type(m) == "table" and m or nil
end

---@param mode string
---@param lhs string
---@param buf? integer
---@return table?
local function find_keymap(mode, lhs, buf, want)
	if not buf then
		-- maparg does an exact C-side lookup; scanning every map in the mode cost ~10x more per startup trigger.
		-- Without the dict flag it returns "" only when no mapping exists (callbacks return "<Lua ...>" and empty
		-- rhs/<Nop> mappings return "<Nop>"), so skip the dictionary allocation on the common no-existing-map path.
		if vim.fn.maparg(lhs, mode) == "" then
			return nil
		end
		local map = vim.fn.maparg(lhs, mode, false, true)
		if type(map) == "table" and map.lhs then
			return map
		end
		return nil
	end
	if not vim.api.nvim_buf_is_valid(buf) then
		return nil
	end
	want = want or vim.api.nvim_replace_termcodes(lhs, true, true, true)
	for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
		if vim.api.nvim_replace_termcodes(km.lhs, true, true, true) == want then
			return km
		end
	end
	return nil
end

---@param mode string
---@param lhs string
---@param buf? integer
local function snapshot_keymap(mode, lhs, buf)
	if not active_key_txn then
		return
	end
	-- Only `<...>` key notation changes under termcode expansion; plain lhs values are already canonical.
	local want = lhs:find("<", 1, true) and vim.api.nvim_replace_termcodes(lhs, true, true, true) or lhs
	local id = mode .. "\0" .. tostring(buf or 0) .. "\0" .. want
	if active_key_txn.seen[id] then
		return
	end
	active_key_txn.seen[id] = true
	active_key_txn.entries[#active_key_txn.entries + 1] = {
		mode = mode,
		lhs = lhs,
		buf = buf,
		map = find_keymap(mode, lhs, buf, want),
	}
end

---@param txn table
local function restore_keymaps(txn)
	for i = #txn.entries, 1, -1 do
		local entry = txn.entries[i]
		local map = entry.map
		if map then
			local opts = {
				noremap = map.noremap ~= 0,
			}
			if map.silent and map.silent ~= 0 then
				opts.silent = true
			end
			if map.nowait and map.nowait ~= 0 then
				opts.nowait = true
			end
			if map.expr and map.expr ~= 0 then
				opts.expr = true
			end
			if map.script and map.script ~= 0 then
				opts.script = true
			end
			if map.replace_keycodes and map.replace_keycodes ~= 0 then
				opts.replace_keycodes = true
			end
			if map.desc and map.desc ~= "" then
				opts.desc = map.desc
			end
			if map.callback then
				opts.callback = map.callback
			end
			local rhs = map.callback and "" or (map.rhs or "")
			local lhs = map.lhs or entry.lhs
			if entry.buf then
				if vim.api.nvim_buf_is_valid(entry.buf) then
					pcall(vim.api.nvim_buf_set_keymap, entry.buf, entry.mode, lhs, rhs, opts)
				end
			else
				pcall(vim.api.nvim_set_keymap, entry.mode, lhs, rhs, opts)
			end
		elseif entry.buf then
			if vim.api.nvim_buf_is_valid(entry.buf) then
				pcall(vim.keymap.del, entry.mode, entry.lhs, { buffer = entry.buf })
			end
		else
			pcall(vim.keymap.del, entry.mode, entry.lhs)
		end
	end
end

--- Fast mapping setter equivalent to vim.keymap.set for the single-mode/string-lhs maps used by the loader.
--- nvim_set_keymap avoids vim.keymap.set's Lua option-normalization overhead on every startup trigger map.
---@param mode string
---@param lhs string
---@param rhs string|fun()|nil
---@param callback fun()?
---@param opts table
local function set_keymap(mode, lhs, rhs, callback, opts)
	-- opts is always freshly built by key_map_opts/record cleanup, so normalize it in place instead of allocating a
	-- second API option table for every startup trigger map.
	local noremap = opts.noremap
	if opts.remap ~= nil then
		noremap = not opts.remap
		opts.remap = nil
	end
	if noremap == nil then
		noremap = true
	end
	opts.noremap = noremap
	if opts.replace_keycodes == nil and opts.expr then
		opts.replace_keycodes = true
	end
	local buf = opts.buffer
	opts.buffer = nil
	if callback ~= nil then
		opts.callback = callback
		rhs = ""
	elseif type(rhs) == "function" then
		opts.callback = rhs
		rhs = ""
	else
		rhs = rhs or ""
	end
	snapshot_keymap(mode, lhs, buf)
	if buf then
		vim.api.nvim_buf_set_keymap(buf, mode, lhs, rhs, opts)
	else
		vim.api.nvim_set_keymap(mode, lhs, rhs, opts)
	end
end

--- Build the immutable option table for one key route group. Loader trigger maps only honor desc/silent/nowait
--- (lazy.nvim likewise ignores noremap/remap/expr on the loader wrapper); declared rhs maps get every spec option.
---@param group_entry table
---@param declared boolean
---@return table
local function build_key_opts(group_entry, declared)
	local map_options = {}
	local desc = group_entry.desc
	if not declared and desc == nil then
		desc = "yap: load on key"
	end
	if desc ~= nil then
		map_options.desc = desc
	end
	if group_entry.silent ~= nil then
		map_options.silent = group_entry.silent
	end
	if group_entry.nowait ~= nil then
		map_options.nowait = group_entry.nowait
	end
	if not declared then
		-- lazy.nvim's loader wrapper is an expr mapping (it returns nothing) so operator-pending mappings
		-- still work; the replay itself is queued with feedkeys.
		map_options.expr = true
	else
		if group_entry.noremap ~= nil then
			map_options.noremap = group_entry.noremap
		end
		if group_entry.remap ~= nil then
			map_options.remap = group_entry.remap
		end
		if group_entry.expr ~= nil then
			map_options.expr = group_entry.expr
		end
		if group_entry.script ~= nil then
			map_options.script = group_entry.script
		end
		if group_entry.replace_keycodes ~= nil then
			map_options.replace_keycodes = group_entry.replace_keycodes
		end
		if group_entry.unique ~= nil then
			map_options.unique = group_entry.unique
		end
	end
	return map_options
end

--- Copy a precomputed key option table for one install. set_keymap normalizes its input in place, so every map gets
--- a fresh table; the immutable base is computed once per key group at plan build.
---@param base table
---@param buf? integer
---@return table
local function copy_key_opts(base, buf)
	local opts = {}
	for k, v in pairs(base) do
		opts[k] = v
	end
	if buf then
		opts.buffer = buf
	end
	return opts
end

local function copy_array(t)
	local out = {}
	for i = 1, #t do
		out[i] = t[i]
	end
	return out
end

local function copy_map(t)
	local out = {}
	for k, v in pairs(t) do
		out[k] = v
	end
	return out
end

local function restore_array_in_place(dst, src)
	for i = #dst, 1, -1 do
		dst[i] = nil
	end
	if src then
		for i = 1, #src do
			dst[i] = src[i]
		end
	end
end

local function restore_map_in_place(dst, src)
	for k in pairs(dst) do
		dst[k] = nil
	end
	if src then
		for k, v in pairs(src) do
			dst[k] = v
		end
	end
end

local function copy_record(rec)
	local rcopy = {}
	for k, v in pairs(rec) do
		if k == "pending" and type(v) == "table" then
			local pending = {}
			for pk, pv in pairs(v) do
				pending[pk] = pv
			end
			rcopy[k] = pending
		elseif k == "rtp_added" and type(v) == "table" then
			rcopy[k] = copy_array(v)
		else
			rcopy[k] = v
		end
	end
	return rcopy
end

---@param compiled YapCompiled
---@param opts? { pack_dir?: string, on_load?: fun(id: string, time_ms: number), on_fail?: fun(id: string, err: string), enabled_ok?: table<string, boolean>, cond_ok?: table<string, boolean>, loader?: YapLoader, packloadall_ran?: boolean, startup_takeover?: boolean }
---@return YapPlan
local function build_plan(compiled, opts)
	opts = opts or {}
	local on_load = opts.on_load
	local on_fail = opts.on_fail
	-- EXPERIMENTAL opt-in (setup({ startup_takeover = true })): source eager plugins synchronously in per-plugin
	-- order instead of relying on Neovim's native plugin/ and after/plugin/ pass. Default plans leave this false.
	if opts.startup_takeover == true then
		-- run_plan sources Neovim's runtime/filetype.lua before any takeover plugin dir joins 'runtimepath' (or it
		-- already ran before a post-startup reload), so directories present on 'runtimepath' now get their ftdetect/
		-- sourced there. Mark them so per-plugin loading does not source their ftdetect/ a second time.
		for _, raw in ipairs(rtp_split(vim.o.runtimepath)) do
			sourced_ftdetect[rtp_unescape(raw)] = true
		end
	end
	local registry = compiled.registry
	local routes = compiled.routes
	local pack_dir = opts.pack_dir or (vim.fn.stdpath("data") .. "/site/pack/yap")
	-- Load state lives in the loader, not in this closure: setup() passes the shared instance so a plan rebuild
	-- (:Yap reload) keeps sourced plugins sourced; direct build_plan callers get a fresh one per plan.
	local loader = opts.loader or new_loader()
	local rtp_index = nil
	local startup_cmd_calls = {}
	local new_stub_names = {}
	-- Assigned once key/command/module trigger groups are built: detaches triggers whose plugins have all loaded.
	-- Declared before load_plugin so every load path (trigger, command, event, eager, module require) can call it
	-- before sourcing.
	local disable_keys_for_id
	local disable_cmds_for_id
	local disable_modules_for_id
	local pending_replays = {}
	-- Set when a FileType dispatch queued its own replay; the finalizer's fallback FileType refire must not fire a
	-- second time for the same init-time trigger.
	local pending_ft_replay = false
	local restore_rtp = {}
	-- Queue a trigger replay to run once startup-pending plugins have been sourced and configured.
	---@param fn fun()
	---@param ids? string[]
	local function defer_replay(fn, ids)
		pending_replays[#pending_replays + 1] = { fn = fn, ids = ids or {} }
	end
	-- Inside a startup plugin.load(), a dependency loads with its dependent instead of deferring to VimEnter: lazy.nvim
	-- recurses into deps within load(), so a non-lazy dep is configured before the eager plugin (measured at 306a055).
	local eager_depth = 0
	-- Local dirs loaded during the pre-plugin phase are put on 'runtimepath' only after the eager pass, in reverse
	-- activation order. Prepend is LIFO, so reversing here makes Neovim source dependencies before dependents and
	-- higher-priority locals before lower-priority ones.
	local deferred_local_rtp
	-- Special-character local dirs queued in deferred_local_rtp cannot rely on Neovim's native startup plugin pass;
	-- their plugin/ and ftdetect/ files are sourced after the runtimepath batch is applied so modules are resolvable
	-- and priority/dependency order is preserved.
	local deferred_explicit_source

	local manifest_cache
	local manifest_loaded = false
	local function get_manifest_entry(id)
		if not manifest_loaded then
			manifest_loaded = true
			manifest_cache = require("yap.internal.manifest").read(pack_dir)
		end
		return manifest_cache and manifest_cache.plugins and manifest_cache.plugins[id] or nil
	end
	-- Manifest module/color arrays are optional (old manifests and local plugins fall back to filesystem checks).
	-- Returns nil when the field is absent so callers can distinguish "unknown" from an authoritative empty list.
	local manifest_field_sets = {}
	local function manifest_entry_has(id, field, value)
		local entry = get_manifest_entry(id)
		if not entry then
			return nil
		end
		local list = entry[field]
		if type(list) ~= "table" then
			return nil
		end
		local key = id .. "\0" .. field
		local set = manifest_field_sets[key]
		if not set then
			set = {}
			for i = 1, #list do
				local item = list[i]
				if type(item) == "string" then
					set[item] = true
				end
			end
			manifest_field_sets[key] = set
		end
		return set[value] == true
	end

	-- Startup phase tracking:
	--   1. `vim.v.vim_did_init == 0`: inside init.lua (before load_plugins()).
	--   2. `vim.v.vim_did_init ~= 0` and `vim.v.vim_did_enter == 0`: either inside load_plugins() (`plugin_depth > 0`
	--      or `after_depth > 0`) or after load_plugins() finished (e.g. CLI file BufRead/FileType, `-c`). Once neither
	--      plugin/ nor after/plugin/ is currently sourcing, load_plugins() is guaranteed finished (`load_plugins_done`),
	--      avoiding the bug where missing after/plugin/ files leave an "after started" flag false until VimEnter.
	local load_plugins_done = vim.v.vim_did_enter ~= 0 or not vim.go.loadplugins
	local plugin_depth = 0
	local after_depth = 0
	local after_started = false
	local phase_group = nil
	local current_gen = 0
	local new_plan_groups = {}

	local function clear_phase_autocmds()
		if phase_group then
			pcall(vim.api.nvim_del_augroup_by_id, phase_group)
			phase_group = nil
		end
	end

	local function ensure_phase_autocmds()
		if phase_group or load_plugins_done or vim.v.vim_did_enter ~= 0 or not vim.go.loadplugins then
			return
		end
		phase_group = vim.api.nvim_create_augroup("yap_startup_phase_" .. current_gen, { clear = true })
		new_plan_groups.phase = phase_group
		-- Plain finds keep this out of trace aborts: 286 -> 37 ns per event.
		local function is_after(m)
			return m:find("/after/plugin/", 1, true) ~= nil or m:find("\\after\\plugin\\", 1, true) ~= nil
		end
		local function is_plugin(m)
			return m:find("/plugin/", 1, true) ~= nil or m:find("\\plugin\\", 1, true) ~= nil
		end
		vim.api.nvim_create_autocmd("SourcePre", {
			group = phase_group,
			callback = function(ev)
				if vim.v.vim_did_init == 0 or load_plugins_done then
					return
				end
				local m = ev.match
				if is_after(m) then
					after_started = true
					after_depth = after_depth + 1
				elseif is_plugin(m) then
					plugin_depth = plugin_depth + 1
				end
			end,
		})
		vim.api.nvim_create_autocmd("SourcePost", {
			group = phase_group,
			callback = function(ev)
				if vim.v.vim_did_init == 0 or load_plugins_done then
					return
				end
				local m = ev.match
				if is_after(m) then
					if after_depth > 0 then
						after_depth = after_depth - 1
					end
				elseif is_plugin(m) then
					if plugin_depth > 0 then
						plugin_depth = plugin_depth - 1
					end
				end
			end,
		})
		vim.api.nvim_create_autocmd("VimEnter", {
			group = phase_group,
			once = true,
			callback = function()
				load_plugins_done = true
				clear_phase_autocmds()
			end,
		})
	end

	---@return "before"|"plugin_round"|"after_round"|"post"
	local function current_phase()
		if load_plugins_done or vim.v.vim_did_enter ~= 0 or not vim.go.loadplugins then
			load_plugins_done = true
			clear_phase_autocmds()
			return "post"
		end
		if vim.v.vim_did_init == 0 then
			return "before"
		end
		if after_started or after_depth > 0 then
			return "after_round"
		end
		if plugin_depth > 0 then
			return "plugin_round"
		end
		load_plugins_done = true
		clear_phase_autocmds()
		return "post"
	end

	-- Unresolved here for direct build_plan callers; setup() pre-resolves (see resolve_verdicts).
	local enabled_ok, cond_ok = opts.enabled_ok, opts.cond_ok
	if not (enabled_ok and cond_ok) then
		local e, c = resolve_verdicts(registry, pack_dir)
		enabled_ok = enabled_ok or e
		cond_ok = cond_ok or c
	end

	-- A disabled plugin must contribute no route at all: command stubs, autocmds, module preloads and key maps are
	-- as absent as they are in lazy.nvim, not merely inert when the trigger fires (#103).
	---@param ids string[]
	---@param force_copy? boolean
	---@return string[]
	local function allowed_ids(ids, force_copy)
		local out
		for i = 1, #ids do
			local id = ids[i]
			if enabled_ok[id] and cond_ok[id] then
				if out then
					out[#out + 1] = id
				end
			elseif not out then
				out = {}
				for j = 1, i - 1 do
					out[j] = ids[j]
				end
			end
		end
		if not out then
			if not force_copy then
				return ids
			end
			out = {}
			for i = 1, #ids do
				out[i] = ids[i]
			end
		end
		return out
	end

	local event_routes = {}
	for event, variants in pairs(routes.events) do
		local kept = {}
		for _, variant in ipairs(variants) do
			local ids = allowed_ids(variant.ids)
			if #ids > 0 then
				kept[#kept + 1] = ids == variant.ids and variant or { pattern = variant.pattern, ids = ids }
			end
		end
		if #kept > 0 then
			event_routes[event] = kept
		end
	end
	local ft_routes = {}
	for ft, ids in pairs(routes.fts) do
		local live = allowed_ids(ids)
		if #live > 0 then
			ft_routes[ft] = live
		end
	end
	local cmd_routes = {}
	local cmd_by_id = {}
	for cmd, ids in pairs(routes.cmds) do
		local live = allowed_ids(ids)
		if #live > 0 then
			cmd_routes[cmd] = live
			for _, id in ipairs(live) do
				local list = cmd_by_id[id]
				if not list then
					list = {}
					cmd_by_id[id] = list
				end
				list[#list + 1] = cmd
			end
		end
	end
	if next(cmd_by_id) then
		disable_cmds_for_id = function(id)
			local cmds = cmd_by_id[id]
			if not cmds then
				return
			end
			local dispatch
			for _, cmd in ipairs(cmds) do
				-- Remove the stub as soon as any route plugin loads, before its plugin/ files are sourced. A shared
				-- stub must not shadow exists(':Cmd')==0 guards or :command definitions in that plugin; the
				-- CmdUndefined route still loads the remaining plugins if the command is invoked later.
				dispatch = dispatch or require("yap.internal.dispatch")
				dispatch.remove_cmd_stub(cmd)
			end
		end
	end
	local module_routes = {}
	for modname, ids in pairs(routes.modules or {}) do
		-- Module routes are mutated as plugins load, so they always own a fresh id list.
		local live = allowed_ids(ids, true)
		if #live > 0 then
			module_routes[modname] = live
		end
	end

	-- Precompute key trigger groups once at plan build. Grouping by canonical key/mode/ft (and filtering disabled
	-- plugins) is static for this plan; only per-run state (trigger maps/cleaned flags) is reset in run_plan. The
	-- static rhs verdict and declared/loader map option bases are computed here so a FileType map install does not
	-- repeat them per buffer.
	local key_groups, key_order = {}, {}
	do
		local lhs_names = {}
		for lhs in pairs(routes.keys) do
			lhs_names[#lhs_names + 1] = lhs
		end
		table.sort(lhs_names)
		for _, lhs in ipairs(lhs_names) do
			local canon
			for _, entry in ipairs(routes.keys[lhs]) do
				-- Only entries with at least one active plugin may choose the shared map's rhs/options; otherwise a
				-- disabled plugin's declaration would leak onto the active plugin sharing the key.
				local active_ids = allowed_ids(entry.ids)
				if #active_ids > 0 then
					if canon == nil then
						canon = lhs:find("[<>]") and vim.api.nvim_replace_termcodes(lhs, true, true, true) or lhs
					end
					local ft_key = entry.ft and table.concat(entry.ft, "\0") or ""
					-- No ft (the common case) keys directly by mode; ft entries get a NUL-separated namespace so a
					-- filetype name can never collide with a mode shortname.
					local lookup = ft_key == "" and entry.mode or (entry.mode .. "\0" .. ft_key)
					local by_canon = key_groups[canon]
					if not by_canon then
						by_canon = {}
						key_groups[canon] = by_canon
					end
					local group_entry = by_canon[lookup]
					if not group_entry then
						local rhs = entry.rhs
						local is_static = type(rhs) == "string" and (rhs == "" or rhs:lower() == "<nop>")
						local desc = entry.desc
						if is_static and desc == nil then
							-- Default desc even for the static map: a nil desc would make dispatch.clear match any
							-- desc-less map on this lhs with the same rhs.
							desc = "yap: load on key"
						end
						group_entry = {
							lhs = lhs,
							mode = entry.mode,
							rhs = rhs,
							is_static = is_static,
							rhs_is_function = type(rhs) == "function",
							desc = desc,
							silent = entry.silent,
							nowait = entry.nowait,
							noremap = entry.noremap,
							remap = entry.remap,
							expr = entry.expr,
							script = entry.script,
							replace_keycodes = entry.replace_keycodes,
							unique = entry.unique,
							ft = entry.ft,
							ids = {},
						}
						-- A static no-op map only installs declared opts; a plain trigger map (rhs nil) only installs
						-- loader opts. Build only the bases that path can actually use.
						if is_static then
							group_entry.declared_opts = build_key_opts(group_entry, true)
						else
							group_entry.loader_opts = build_key_opts(group_entry, false)
							if rhs ~= nil then
								group_entry.declared_opts = build_key_opts(group_entry, true)
							end
						end
						by_canon[lookup] = group_entry
						key_order[#key_order + 1] = group_entry
					end
					local ids = group_entry.ids
					for _, id in ipairs(active_ids) do
						local seen = false
						for j = 1, #ids do
							if ids[j] == id then
								seen = true
								break
							end
						end
						if not seen then
							ids[#ids + 1] = id
						end
					end
				end
			end
		end
	end
	local key_groups_by_id = {}
	for _, group_entry in ipairs(key_order) do
		local ids = group_entry.ids
		if #ids > 0 and group_entry.rhs ~= false then
			for _, id in ipairs(ids) do
				local list = key_groups_by_id[id]
				if not list then
					list = {}
					key_groups_by_id[id] = list
				end
				list[#list + 1] = group_entry
			end
		end
	end

	-- `ft` follows Neovim's FileType autocmd pattern semantics: comma-separated alternatives and glob patterns such as
	-- "lua,vim" or "lua*". Exact names keep the O(1) lookup; pattern routes are compiled once at plan build.
	local ft_pattern_routes = {}
	do
		local pattern_names = {}
		for ft in pairs(ft_routes) do
			if ft:find("[,*?%[%]{}]") then
				pattern_names[#pattern_names + 1] = ft
			end
		end
		table.sort(pattern_names)
		local function compile_pattern(pattern)
			local alternatives = {}
			local current = {}
			local depth = 0
			local i = 1
			while i <= #pattern do
				local ch = pattern:sub(i, i)
				if ch == "\\" and i < #pattern then
					current[#current + 1] = ch .. pattern:sub(i + 1, i + 1)
					i = i + 2
				else
					if ch == "{" then
						depth = depth + 1
					elseif ch == "}" and depth > 0 then
						depth = depth - 1
					end
					if ch == "," and depth == 0 then
						alternatives[#alternatives + 1] = table.concat(current)
						current = {}
					else
						current[#current + 1] = ch
					end
					i = i + 1
				end
			end
			alternatives[#alternatives + 1] = table.concat(current)
			local regexes = {}
			for _, alt in ipairs(alternatives) do
				if alt ~= "" then
					local ok, regex = pcall(vim.fn.glob2regpat, alt)
					if ok and type(regex) == "string" and regex ~= "" then
						regexes[#regexes + 1] = regex
					end
				end
			end
			return regexes
		end
		for _, ft in ipairs(pattern_names) do
			ft_pattern_routes[#ft_pattern_routes + 1] = {
				regexes = compile_pattern(ft),
				ids = ft_routes[ft],
			}
		end
	end
	local function ft_ids_for(ft)
		if type(ft) ~= "string" or ft == "" then
			return nil
		end
		local exact = ft_routes[ft]
		if #ft_pattern_routes == 0 then
			return exact
		end
		local out, seen
		local function add(ids)
			for _, id in ipairs(ids) do
				if not out then
					out, seen = {}, {}
				end
				if not seen[id] then
					seen[id] = true
					out[#out + 1] = id
				end
			end
		end
		if exact then
			add(exact)
		end
		for _, route in ipairs(ft_pattern_routes) do
			for _, regex in ipairs(route.regexes) do
				if vim.fn.match(ft, regex) == 0 then
					add(route.ids)
					break
				end
			end
		end
		return out
	end

	-- Pin it: plugin code or another manager may replace _G.require later.
	local original_require = require

	-- Exact install path for a managed plugin. The installer keeps a plugin in start/ or opt/ according to the eager
	-- flag; checking both makes a plugin that moved (eager flag changed) still resolvable before the next sync.
	---@param entry YapEntry
	---@return string?
	local function find_plugin_dir(entry)
		if entry.dir then
			return entry.dir
		end
		-- `annotate()` derives install_dir from pack_kind, so the current kind is the only path worth probing first and
		-- the other kind is the only fallback: probing both kinds again after a miss re-stat'ed the same path.
		if entry.install_dir then
			if uv.fs_stat(entry.install_dir) then
				return entry.install_dir
			end
			if not entry.pkg then
				return nil
			end
			local other = entry.pack_kind == "start" and "opt" or "start"
			local path = pack_dir .. "/" .. other .. "/" .. entry.pkg
			return uv.fs_stat(path) and path or nil
		end
		if not entry.pkg then
			return nil
		end
		for _, kind in ipairs({ "start", "opt" }) do
			local path = pack_dir .. "/" .. kind .. "/" .. entry.pkg
			if uv.fs_stat(path) then
				return path
			end
		end
		return nil
	end

	-- Colorscheme lookup needs the same directory choice as `find_plugin_dir`, but only when that directory actually
	-- contains the requested color file. Managed plugins use the manifest's precomputed color index when present;
	-- old manifests and local/dev plugins fall back to probing the color file. Probing the color file first avoids
	-- the separate directory stat on a hit and avoids probing both file extensions after a missing install.
	---@param entry YapEntry
	---@param id string?
	---@param name string
	---@return string?
	local function find_color_dir(entry, id, name)
		if id and entry and not entry.local_plugin then
			local has = manifest_entry_has(id, "colors", name)
			if has ~= nil then
				if not has then
					return nil
				end
				return find_plugin_dir(entry)
			end
		end
		local suffix = "/colors/" .. name
		local function has_color(dir)
			return uv.fs_stat(dir .. suffix .. ".lua") or uv.fs_stat(dir .. suffix .. ".vim")
		end
		if entry.dir then
			return has_color(entry.dir) and entry.dir or nil
		end
		if entry.install_dir then
			if has_color(entry.install_dir) then
				return entry.install_dir
			end
			if uv.fs_stat(entry.install_dir) or not entry.pkg then
				return nil
			end
			local other = entry.pack_kind == "start" and "opt" or "start"
			local path = pack_dir .. "/" .. other .. "/" .. entry.pkg
			return has_color(path) and path or nil
		end
		if not entry.pkg then
			return nil
		end
		for _, kind in ipairs({ "start", "opt" }) do
			local path = pack_dir .. "/" .. kind .. "/" .. entry.pkg
			if has_color(path) then
				return path
			end
			-- Preserve find_plugin_dir's first-existing-kind choice: a color in the other kind must not win when
			-- this kind exists but lacks it.
			if uv.fs_stat(path) then
				return nil
			end
		end
		return nil
	end

	-- `:packadd` sources plugin/ and ftdetect/ but not after/plugin (startup only), so post-startup loads need this.
	-- Uses the install-time manifest when available, falling back to an existence guard before glob().
	local function source_after_plugin(dir, id)
		local entry = id and registry[id] or nil
		-- A local/dev checkout sharing an id with a managed package must use its own files, not the managed manifest.
		if id and not (entry and entry.local_plugin) then
			local m = get_manifest_entry(id)
			if m then
				if not m.after_files then
					return
				end
				local path = require("yap.internal.path")
				for i = 1, #m.after_files do
					path.safe_source(dir .. "/" .. m.after_files[i])
				end
				return
			end
		end
		if not uv.fs_stat(dir .. "/after/plugin") then
			return
		end
		local path = require("yap.internal.path")
		local files = vim.fn.glob(path.glob_escape(dir) .. "/after/plugin/**/*.{lua,vim}", true, true)
		table.sort(files)
		for _, file in ipairs(files) do
			path.safe_source(file)
		end
	end

	local function source_glob(dir, subdir, pattern)
		if not uv.fs_stat(dir .. subdir) then
			return
		end
		local path = require("yap.internal.path")
		for _, file in ipairs(vim.fn.glob(path.glob_escape(dir) .. pattern, true, true)) do
			path.safe_source(file)
		end
	end

	-- Post-startup sourcing when `:packadd` did not source anything: all three runtime dirs by hand.
	local function source_plugin_files(dir, id)
		source_glob(dir, "/plugin", "/plugin/**/*.{lua,vim}")
		source_glob(dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
		source_after_plugin(dir, id)
	end

	--- Remember a 'runtimepath' entry yap added for `r` so a pending load can be undone on reload.
	---@param r YapLoadRecord?
	---@param dir string
	local function record_rtp_added(r, dir)
		if not r then
			return
		end
		local added = r.rtp_added
		if not added then
			added = {}
			r.rtp_added = added
		end
		if not vim.list_contains(added, dir) then
			added[#added + 1] = dir
		end
	end

	---@param r YapLoadRecord?
	---@param dir string
	local function prepend_plugin_rtp_tracked(r, dir)
		local main_added, after_added = prepend_plugin_rtp(dir)
		if main_added then
			record_rtp_added(r, dir)
		end
		if after_added then
			record_rtp_added(r, dir .. "/after")
		end
	end

	--- lazy.nvim opts resolution at load time: a function gets the plugin and a mutable base; a table return replaces it,
	--- a non-table return is wrapped, nil keeps the base.
	---@param entry YapEntry
	---@param plugin table
	---@return table
	local function resolve_opts(entry, plugin)
		local entry_opts = entry.opts
		local is_function = entry.opts_is_function
		if is_function == nil then
			is_function = type(entry_opts) == "function"
		end
		if is_function then
			local base = {}
			local res = entry_opts(plugin, base)
			if type(res) == "table" then
				return res
			elseif res then
				return { res }
			end
			return base
		end
		local is_table = entry.opts_is_table
		if is_table == nil then
			is_table = type(entry_opts) == "table"
		end
		return is_table and entry_opts or {}
	end

	-- Build the plugin view lazily only when a config hook needs it; most loaded plugins have no config hook.
	local function plugin_for_hooks(id, entry, plugin_dir)
		local manifest_main
		local needs_manifest_main = entry.needs_manifest_main
		if needs_manifest_main == nil then
			needs_manifest_main = entry.config ~= nil
				and entry.auto_main == true
				and type(entry.main) ~= "string"
				and not entry.local_plugin
		end
		if needs_manifest_main then
			local m = get_manifest_entry(id)
			if m and type(m.main) == "string" then
				manifest_main = m.main
			end
		end
		return plugin_view(id, entry, pack_dir, { dir = plugin_dir, manifest_main = manifest_main })
	end

	-- `partial` runs the hooks but keeps the plugin pending for the startup finalizer, for a startup require() that needs
	-- a configured plugin now. Hooks run once; the finalizer then only sources and marks it done.
	-- Former `loaded[id] == "pending_startup"` predicate: sourcing and hooks wait for the startup finalizer.
	local function waits_for_finalizer(r)
		return r ~= nil and r.pending ~= nil and not r.hooks and not r.failed
	end

	-- Terminal for the deferral too (the former `loaded[id] = "failed"` overwrote pending_startup): the finalizer must
	-- not re-run a load that already threw. processed already blocks re-entry.
	local function mark_failed(r, id, entry, err)
		r.failed = true
		if not entry.silent then
			require("yap.internal.diag").warn("failed to load " .. id .. ": " .. tostring(err))
		end
	end

	local function run_hooks(id, entry, start, plugin_dir, hook_opts)
		local r = loader:record(id)
		local pending = r.pending
		if pending and pending.hooks_ran then
			if not (hook_opts and hook_opts.partial) then
				r.hooks = true
				if on_load and start then
					on_load(id, (vim.uv.hrtime() - start) / 1e6)
				end
			end
			return
		end
		if pending and hook_opts and hook_opts.partial then
			local plugin_modules = modules_array(entry)
			-- A module that cannot be required is terminal, but a config error is warn-only parity (like the full path)
			-- and must not block the finalizer from sourcing the plugin.
			if plugin_modules then
				local ok_req, err_req = pcall(function()
					for _, mod in ipairs(plugin_modules) do
						original_require(mod)
					end
				end)
				if not ok_req then
					mark_failed(r, id, entry, err_req)
					return
				end
			end
			if entry.config then
				local plugin = plugin_for_hooks(id, entry, plugin_dir)
				local ok_cfg, err_cfg = pcall(function()
					entry.config(plugin, resolve_opts(entry, plugin))
				end)
				if not ok_cfg then
					r.config_failed = true
					if not entry.silent then
						require("yap.internal.diag").warn("config failed for " .. id .. ": " .. tostring(err_cfg))
					end
				end
			end
			pending.hooks_ran = true
			return
		end
		local plugin_modules = modules_array(entry)
		if plugin_modules then
			local ok_req, err_req = pcall(function()
				for _, mod in ipairs(plugin_modules) do
					original_require(mod)
				end
			end)
			if not ok_req then
				mark_failed(r, id, entry, err_req)
				if on_fail then
					on_fail(id, tostring(err_req))
				end
				return
			end
		end
		if entry.config then
			local plugin = plugin_for_hooks(id, entry, plugin_dir)
			local ok_cfg, err_cfg = pcall(function()
				entry.config(plugin, resolve_opts(entry, plugin))
			end)
			if not ok_cfg then
				-- Warn-only parity: hooks still count as run, but health reports the failure instead of losing it.
				r.config_failed = true
				if not entry.silent then
					require("yap.internal.diag").warn("config failed for " .. id .. ": " .. tostring(err_cfg))
				end
			end
		end
		if pending then
			pending.hooks_ran = true
		end
		r.hooks = true
		if on_load and start then
			on_load(id, (vim.uv.hrtime() - start) / 1e6)
		end
	end

	--- Source a pending plugin's plugin/ and ftdetect/ early during init.lua/plugin_round and mark its main rtp entry
	--- for temporary hiding so Neovim's later plugin phase does not source them a second time.
	---@param pending YapLoadPending
	local function source_pending_plugin_files(pending)
		if not pending.dir or pending.plugin_sourced or pending.native_start then
			return
		end
		source_glob(pending.dir, "/plugin", "/plugin/**/*.{lua,vim}")
		source_glob(pending.dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
		pending.plugin_sourced = true
		restore_rtp[pending.dir] = true
		rtp_index = nil
	end

	--- The main rtp entry of a pending, already-sourced plugin is hidden until the startup hook restores it.
	---@param id string
	---@return string?
	local function hidden_pending_dir(id)
		local r = loader.by_id[id]
		if not (r and r.processed and r.pending and r.pending.dir) then
			return nil
		end
		local dir = r.pending.dir
		if restore_rtp[dir] and not in_rtp(dir) then
			return dir
		end
		return nil
	end

	--- Temporarily restore a hidden pending plugin's main rtp entry around a require/config call, then hide it again.
	---@param dir string
	---@param fn fun(): any
	---@return any
	local function with_hidden_rtp(dir, fn)
		prepend_rtp(dir)
		rtp_index = nil
		local ok, res = pcall(fn)
		remove_rtp(dir)
		rtp_index = nil
		if not ok then
			error(res, 0)
		end
		return res
	end

	-- A startup require() needs the plugin's files sourced and its dependency config hooks run before its own config.
	-- Local/opt plugin/ and ftdetect/ are sourced early and their main rtp entry hidden so Neovim's plugin phase does
	-- not source them twice. A managed start/ package cannot be hidden from packloadall, so its tree stays deferred to
	-- the startup finalizer (exactly-once native source and load-relative config order win over eager config).
	---@param id string
	local function partial_hooks(id)
		local seen = {}
		local nodes = {}
		local function collect(cur)
			if seen[cur] then
				return
			end
			seen[cur] = true
			local r = loader.by_id[cur]
			if not waits_for_finalizer(r) then
				return
			end
			local entry = r.pending.entry
			for _, dep in ipairs(entry.after or {}) do
				if enabled_ok[dep] and cond_ok[dep] then
					collect(dep)
				end
			end
			nodes[#nodes + 1] = { id = cur, r = r }
		end
		collect(id)
		if #nodes == 0 then
			return
		end
		for _, node in ipairs(nodes) do
			if node.r.pending.native_start then
				return
			end
		end
		for _, node in ipairs(nodes) do
			local pending = node.r.pending
			local dir = pending.dir
			if dir and restore_rtp[dir] and not in_rtp(dir) then
				prepend_rtp(dir)
				rtp_index = nil
			end
		end
		for _, node in ipairs(nodes) do
			local pending = node.r.pending
			source_pending_plugin_files(pending)
			run_hooks(node.id, pending.entry, pending.start, pending.dir, { partial = true })
		end
		for _, node in ipairs(nodes) do
			local pending = node.r.pending
			local dir = pending.dir
			if dir and restore_rtp[dir] then
				remove_rtp(dir)
				rtp_index = nil
			end
		end
	end

	-- A shared `after` dependency may have been deferred by an earlier startup load (the current-ft pass runs before
	-- the eager loop). An eager load must configure that dependency before itself, so run its hooks now and leave only
	-- the finalizer's sourcing behind (#105).
	---@param id string
	---@param seen? table<string, boolean>
	local function finalize_pending_tree(id, seen)
		seen = seen or {}
		if seen[id] then
			return
		end
		seen[id] = true
		local r = loader.by_id[id]
		if not waits_for_finalizer(r) then
			return
		end
		local entry = r.pending.entry
		for _, dep in ipairs(entry.after or {}) do
			if enabled_ok[dep] and cond_ok[dep] then
				finalize_pending_tree(dep, seen)
			end
		end
		run_hooks(id, entry, r.pending.start, r.pending.dir, { partial = true })
	end

	local function restore_pre_sourced_rtp()
		local restored = false
		for dir in pairs(restore_rtp) do
			-- Include the package's after/ sibling too: special managed packages defer it until finalization so
			-- Neovim's native after/plugin pass cannot source it a second time.
			prepend_plugin_rtp(dir)
			restore_rtp[dir] = nil
			restored = true
		end
		if restored then
			rtp_index = nil
		end
	end

	--- Hide main runtimepath entries that were early-sourced until the startup finalizer restores them, so
	--- Neovim's native plugin pass cannot source plugin/ files a second time.
	local function hide_restored_rtp()
		for dir in pairs(restore_rtp) do
			-- A literal `$` entry is not resolved by Neovim's native plugin pass at all, so leaving it on
			-- 'runtimepath' is safe and keeps the expected path visible during init.lua.
			if not dir:find("$", 1, true) and in_rtp(dir) then
				remove_rtp(dir)
				rtp_index = nil
			end
		end
	end

	--- Undo a pending startup load whose plugin was disabled or removed by a reload: remove any rtp entries yap
	--- added, forget its hidden-rtp flag and clear its record so a later reload can enable/load it again.
	---@param id string
	---@param rec YapLoadRecord
	local function cleanup_pending_record(id, rec)
		local pending = rec.pending
		if pending and pending.dir and restore_rtp[pending.dir] then
			restore_rtp[pending.dir] = nil
			remove_rtp(pending.dir)
			rtp_index = nil
		end
		if rec.rtp_added then
			for _, dir in ipairs(rec.rtp_added) do
				remove_rtp(dir)
				rtp_index = nil
			end
			rec.rtp_added = nil
		end
		loader.by_id[id] = nil
	end

	local function finalize_startup_pending()
		restore_pre_sourced_rtp()
		local ft_ids = ft_ids_for(vim.bo.filetype)
		local finalized_ft = false
		for _, id in ipairs(loader.pending_order) do
			local r = loader.by_id[id]
			if waits_for_finalizer(r) then
				local pending = r.pending
				if pending.dir and pending.source_later then
					source_glob(pending.dir, "/plugin", "/plugin/**/*.{lua,vim}")
					source_glob(pending.dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
					if not pending.after_via_phase then
						source_after_plugin(pending.dir, id)
					end
					r.sourced = true
				elseif pending.dir and pending.after_later and not pending.after_via_phase then
					source_after_plugin(pending.dir, id)
				end
				run_hooks(id, pending.entry, pending.start, pending.dir)
				if ft_ids then
					for _, ft_id in ipairs(ft_ids) do
						if ft_id == id then
							finalized_ft = true
						end
					end
				end
			end
		end
		for _, rec in pairs(loader.by_id) do
			rec.native_start_pending = nil
		end
		-- Finalized ft plugins registered their autocmds during finalization; re-fire FileType so they see the current
		-- buffer. Only when one was actually finalized: otherwise its handlers already saw this event. If an
		-- init-time FileType dispatch already queued its replay below, that replay performs the FileType refire.
		if finalized_ft and not pending_ft_replay then
			require("yap.internal.dispatch").refire("FileType", { buffer = vim.api.nvim_get_current_buf() })
		end
		pending_ft_replay = false
		-- Replays queued by triggers that fired during init.lua / plugin_round: the plugin's files are sourced and
		-- its hooks ran by now, so its handlers/mappings/commands exist.
		while #pending_replays > 0 do
			local replays = pending_replays
			pending_replays = {}
			loader.pending_replays = pending_replays
			for _, replay in ipairs(replays) do
				pcall(replay.fn or replay)
			end
		end
	end

	local routes_finalizer_installed = false
	local function ensure_finalizer()
		if not routes_finalizer_installed and vim.v.vim_did_enter == 0 then
			routes_finalizer_installed = true
			local finalizer_group = vim.api.nvim_create_augroup("yap_startup_finalizer_" .. current_gen, { clear = true })
			new_plan_groups.finalizer = finalizer_group
			vim.api.nvim_create_autocmd("VimEnter", {
				group = finalizer_group,
				once = true,
				callback = finalize_startup_pending,
			})
		end
	end

	-- The after/plugin round is the last point before the first startup buffer is entered, so deferred `config` hooks
	-- run there: every startup `plugin/` and `after/plugin/` script is sourced already, and a handler the config
	-- registers (`BufEnter`, `WinEnter`, ...) still sees the buffer `:edit`/`nvim <file|dir>` is about to open. The
	-- contract stays load-relative even when the hook never runs: `loadplugins` off before setup() loads and
	-- configures immediately; when turned off after setup(), native start packages are never sourced and this
	-- VimEnter finalizer still runs config once. `after/plugin/yap.lua` calls this.
	local startup_hooks_ran = false
	local function early_startup_hooks()
		if startup_hooks_ran or vim.v.vim_did_enter ~= 0 then
			return
		end
		startup_hooks_ran = true
		finalize_startup_pending()
	end

	---@param pkg string
	---@param bang boolean
	local function exec_packadd(pkg, bang)
		local arg = pkg:find(" ", 1, true) and vim.fn.escape(pkg, " ") or pkg
		pcall(vim.cmd.packadd, { arg, bang = bang, magic = { file = false } })
	end

	---@param r YapLoadRecord?
	---@param pkg string
	---@param bang boolean
	---@param plugin_dir string
	local function exec_packadd_tracked(r, pkg, bang, plugin_dir)
		local after_dir = plugin_dir .. "/after"
		local had_main = in_rtp(plugin_dir)
		local had_after = in_rtp(after_dir)
		exec_packadd(pkg, bang)
		if not had_main and in_rtp(plugin_dir) then
			record_rtp_added(r, plugin_dir)
			record_option_add("runtimepath", plugin_dir)
		end
		if not had_after and in_rtp(after_dir) then
			record_rtp_added(r, after_dir)
			record_option_add("runtimepath", after_dir)
		end
	end

	local takeover_ctx
	local function load_plugin_takeover(id, entry, r, start)
		if not takeover_ctx then
			takeover_ctx = {
				find_dir = find_plugin_dir,
				native_packadd = entry_managed_native_start_ok,
				packadd_bang = function(rec, pkg, dir)
					exec_packadd_tracked(rec, pkg, true, dir)
				end,
				prepend_rtp = prepend_plugin_rtp_tracked,
				source_glob = source_glob,
				source_ftdetect = source_ftdetect,
				run_hooks = run_hooks,
				source_after = source_after_plugin,
				in_rtp = in_rtp,
				reset_rtp_index = function()
					rtp_index = nil
				end,
			}
		end
		return require("yap.internal.startup_takeover").load(id, entry, r, start, takeover_ctx)
	end

	---@param activate_only? boolean Pass 1 of a post-startup tree load: activate the dir, defer sourcing and hooks (see load_with_deps).
	---@param immediate? boolean Source plugin/ now during init.lua (colorscheme trigger) instead of waiting for Neovim's plugin phase.
	---@return boolean ok, { start: number?, dir: string? }? ctx
	local function load_plugin(id, activate_only, immediate)
		local r = loader.by_id[id]
		if r and r.processed then
			return false, waits_for_finalizer(r) or r.native_start_pending == true
		end

		-- load_with_deps verifies the root/dependency entry and its enabled/cond verdicts before calling here.
		local entry = registry[id]

		local start = on_load and vim.uv.hrtime() or nil
		r = loader:record(id)
		r.processed = true
		if disable_keys_for_id then
			disable_keys_for_id(id)
		end
		if disable_cmds_for_id then
			disable_cmds_for_id(id)
		end
		if disable_modules_for_id then
			disable_modules_for_id(id)
		end

		if opts.startup_takeover == true then
			return load_plugin_takeover(id, entry, r, start)
		end

		local phase = current_phase()
		local defer_hooks = (phase == "before" or phase == "plugin_round")
		local plugin_dir
		local force_source_later = false
		local packadd_failed = false
		local sourced_now = false
		local files_sourced = false
		local native_start = false
		local defer_native_plugin = false

		if entry.dir then
			-- Add local dirs by exact path. Never `:packadd`: it resolves by basename across 'packpath', so a stale install
			-- sharing the name wins and the user's dir is silently skipped. The `after/` sibling goes on 'runtimepath' too,
			-- as it would through `:packadd`, so after/ftplugin and other `after/` runtime files work after a lazy load.
			local st = uv.fs_stat(entry.dir)
			if not st or st.type ~= "directory" then
				if not entry.silent then
					require("yap.internal.diag").warn(("plugin %s is not installed; run require('yap').sync()"):format(id))
				end
				r.failed = true
				return false
			end
			local defer_explicit_source = false
			if phase == "before" and immediate then
				prepend_plugin_rtp_tracked(r, entry.dir)
				rtp_index = nil
				restore_rtp[entry.dir] = true
				source_glob(entry.dir, "/plugin", "/plugin/**/*.{lua,vim}")
				source_glob(entry.dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
				sourced_now = true
				files_sourced = true
			elseif phase == "before" and deferred_local_rtp then
				deferred_local_rtp[#deferred_local_rtp + 1] = { dir = entry.dir, id = id }
				defer_explicit_source = not entry_local_native_runtime_ok(entry, entry.dir)
			else
				prepend_plugin_rtp_tracked(r, entry.dir)
				rtp_index = nil
			end
			if
				not activate_only
				and (phase ~= "before" or (not sourced_now and not entry_local_native_runtime_ok(entry, entry.dir)))
			then
				-- Neovim's startup plugin/ and after/plugin/ passes cannot resolve literal paths containing `$` or
				-- glob bracket/brace characters; source plugin/ now and let the finalizer handle after/plugin/
				-- (after_via_phase is false below).
				if defer_explicit_source then
					-- Wait for the deferred runtimepath batch so modules are resolvable during sourcing and the
					-- priority/dependency order of mixed plain/special dirs is preserved.
					deferred_explicit_source[#deferred_explicit_source + 1] = { dir = entry.dir, id = id }
				else
					source_glob(entry.dir, "/plugin", "/plugin/**/*.{lua,vim}")
					source_glob(entry.dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
				end
				sourced_now = true
				files_sourced = true
				if phase == "before" then
					restore_rtp[entry.dir] = true
				end
			end
			plugin_dir = entry.dir
		else
			local prefound_dir
			native_start = (phase == "before") and not immediate and entry.pack_kind == "start" and not opts.packloadall_ran
			if native_start then
				-- `start/` belongs to Neovim: packloadall scans 'packpath' before the plugin round, adds the dir and its
				-- after sibling to 'runtimepath', and sources plugin/ and after/plugin/.
				plugin_dir = find_plugin_dir(entry)
				if plugin_dir then
					-- A package whose declared kind changed but has not been synced yet can still be found in the other
					-- kind directory. Neovim's start scan will not see an opt package, so activate it through :packadd!
					-- instead of assuming native loading.
					local expected = entry.install_dir or (pack_dir .. "/" .. entry.pack_kind .. "/" .. (entry.pkg or ""))
					if plugin_dir ~= expected or not entry_managed_native_start_ok(entry, plugin_dir) then
						-- A moved package is not part of Neovim's start scan, and a path with `$`/glob characters or a
						-- comma is not reliably resolvable by the native pack/start scan; handle it explicitly below.
						native_start = false
						prefound_dir = plugin_dir
						plugin_dir = nil
					end
				end
			end
			if not native_start then
				if phase == "before" and immediate then
					-- Colorscheme selected during init.lua needs the plugin's plugin/ files before colors/<name> is sourced.
					-- Source now and hide the main rtp entry until after the colorscheme command, so Neovim's plugin phase does
					-- not source plugin/ a second time.
					plugin_dir = find_plugin_dir(entry)
					if plugin_dir then
						if not entry_managed_native_start_ok(entry, plugin_dir) then
							-- Special managed paths cannot rely on `:packadd`: it inserts the package path unescaped.
							-- Add the literal escaped main entry for colorscheme/module lookup and source explicitly,
							-- except when the native start wildcard will source plugin/ itself (comma-only paths).
							local wildcard_plugin = entry_managed_start_native_plugin_ok(entry, plugin_dir)
								and entry.pkg
								and plugin_dir == (pack_dir .. "/start/" .. entry.pkg)
								and not opts.packloadall_ran
							if not in_rtp(plugin_dir) then
								prepend_rtp(plugin_dir)
								rtp_index = nil
							end
							if wildcard_plugin then
								source_glob(plugin_dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
								defer_native_plugin = true
							else
								source_glob(plugin_dir, "/plugin", "/plugin/**/*.{lua,vim}")
								source_glob(plugin_dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
							end
							sourced_now = true
							files_sourced = true
							restore_rtp[plugin_dir] = true
						elseif not in_rtp(plugin_dir) then
							exec_packadd_tracked(r, entry.pkg, false, plugin_dir)
							rtp_index = nil
							if not in_rtp(plugin_dir) then
								packadd_failed = true
							else
								sourced_now = true
							end
						else
							source_glob(plugin_dir, "/plugin", "/plugin/**/*.{lua,vim}")
							source_glob(plugin_dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
							local after_dir = plugin_dir .. "/after"
							if uv.fs_stat(after_dir) and not in_rtp(after_dir) then
								prepend_rtp(after_dir)
								record_rtp_added(r, after_dir)
							end
							sourced_now = true
							files_sourced = true
						end
						if not packadd_failed and entry_managed_native_start_ok(entry, plugin_dir) then
							restore_rtp[plugin_dir] = true
						end
					end
				else
					if (phase == "before" or phase == "plugin_round") and not prefound_dir then
						if not rtp_index then
							rtp_index = {}
							for _, p in ipairs(vim.api.nvim_list_runtime_paths()) do
								local _pn, _k, dir_pkg = p:match("^.-/site/pack/([^/]+)/(start|opt)/(.+)$")
								if dir_pkg and (not rtp_index[dir_pkg] or p < rtp_index[dir_pkg]) then
									rtp_index[dir_pkg] = p
								end
							end
						end
						plugin_dir = rtp_index[entry.pkg]
					end
					if not plugin_dir then
						plugin_dir = prefound_dir or find_plugin_dir(entry)
						if plugin_dir then
							if prefound_dir and phase == "before" then
								-- A package found in the other kind directory is not part of Neovim's start scan. Put it on
								-- 'runtimepath' directly so the native startup plugin/after passes still source it once,
								-- avoiding the cost of :packadd! scanning the whole packpath. Defer to the eager-pass batch
								-- when possible so mixed local/moved packages share one runtimepath rewrite in activation
								-- order; literal `$`/glob/comma paths must be on rtp before their files are sourced
								-- explicitly and their after/ directory is deferred to the finalizer.
								if deferred_local_rtp and entry_managed_native_start_ok(entry, plugin_dir) then
									deferred_local_rtp[#deferred_local_rtp + 1] = { dir = plugin_dir, id = id }
								elseif entry_managed_native_start_ok(entry, plugin_dir) then
									prepend_plugin_rtp_tracked(r, plugin_dir)
								else
									if not in_rtp(plugin_dir) then
										prepend_rtp(plugin_dir)
									end
								end
								rtp_index = nil
							elseif not entry_managed_native_start_ok(entry, plugin_dir) then
								-- Special managed paths: bypass :packadd, which inserts the package path unescaped and can
								-- source plugin/ files while still leaving the directory off the literal runtimepath.
								if phase ~= "before" then
									prepend_plugin_rtp_tracked(r, plugin_dir)
									rtp_index = nil
								end
							else
								-- During `before` (init.lua), use `:packadd!` so load_plugins() sources plugin/ and after/plugin/
								-- natively. During `plugin_round` or post-load_plugins(), use full `:packadd` so plugin/ runs now.
								local full_packadd = (not activate_only) and (phase ~= "before")
								exec_packadd_tracked(r, entry.pkg, not full_packadd, plugin_dir)
								rtp_index = nil
								if not in_rtp(plugin_dir) then
									packadd_failed = true
								elseif full_packadd then
									sourced_now = true
								end
							end
						end
					end
					if packadd_failed and plugin_dir then
						if phase == "before" and not entry_managed_native_start_ok(entry, plugin_dir) then
							prepend_rtp(plugin_dir)
						else
							prepend_plugin_rtp_tracked(r, plugin_dir)
						end
						rtp_index = nil
						if phase == "before" then
							r.sourced = true
						elseif not activate_only then
							source_glob(plugin_dir, "/plugin", "/plugin/**/*.{lua,vim}")
							source_glob(plugin_dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
							sourced_now = true
							files_sourced = true
						end
					end
					if plugin_dir and not entry_managed_native_start_ok(entry, plugin_dir) then
						-- `:packadd`/native startup lookup cannot reliably resolve literal `$`/glob/comma paths in a
						-- package directory. Ensure the escaped directory is on rtp for module lookup and source
						-- plugin/ftdetect explicitly; the finalizer/post-load path handles after/plugin via safe_source.
						if not in_rtp(plugin_dir) then
							if phase == "before" then
								prepend_rtp(plugin_dir)
							else
								prepend_plugin_rtp_tracked(r, plugin_dir)
							end
							rtp_index = nil
						end
						if not activate_only and not files_sourced then
							local wildcard_plugin = phase == "before"
								and not opts.packloadall_ran
								and entry.pkg
								and plugin_dir == (pack_dir .. "/start/" .. entry.pkg)
								and entry_managed_start_native_plugin_ok(entry, plugin_dir)
							if wildcard_plugin then
								-- Comma-only start packages are still picked up by Neovim's packpath wildcard plugin
								-- pass; only ftdetect/ is missed there. Defer config so plugin/ stays load-relative.
								source_glob(plugin_dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
								defer_native_plugin = true
							else
								source_glob(plugin_dir, "/plugin", "/plugin/**/*.{lua,vim}")
								source_glob(plugin_dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
							end
							sourced_now = true
							files_sourced = true
						end
						if phase == "before" then
							restore_rtp[plugin_dir] = true
						end
					end
				end
			end
		end
		r.activated = plugin_dir ~= nil

		if not plugin_dir then
			-- Not installed. setup() deliberately does no network work; `require('yap').sync()` is the explicit install step.
			if not entry.silent then
				require("yap.internal.diag").warn(("plugin %s is not installed; run require('yap').sync()"):format(id))
			end
			r.failed = true
			return false
		end

		if activate_only then
			-- Pass 1 of a post-startup tree load: return the sourcing data and let finish_plugin run
			-- once every directory of the tree is on 'runtimepath'.
			return true, { start = start, dir = plugin_dir }
		end

		if phase == "before" and not packadd_failed then
			r.sourced = true
		end

		-- Only `before` (init.lua) and `plugin_round` still have Neovim's startup phase(s) ahead; defer hooks to the
		-- after/plugin hook so config() runs only after the plugin's own files have been sourced (at startup, after
		-- the whole plugin/ and after/plugin/ pass).
		if defer_hooks then
			local source_later = (phase ~= "before") and not sourced_now and force_source_later
			local native_runtime
			if entry.dir then
				native_runtime = entry_local_native_runtime_ok(entry, plugin_dir)
			else
				native_runtime = entry_managed_native_start_ok(entry, plugin_dir)
			end
			local after_via_phase = (phase == "before" and native_runtime)
				or (phase == "plugin_round" and native_runtime and in_rtp(plugin_dir .. "/after"))
			r.pending = {
				entry = entry,
				dir = plugin_dir,
				start = start,
				hooks_ran = false,
				source_later = source_later,
				after_later = sourced_now and not after_via_phase,
				after_via_phase = after_via_phase,
				plugin_sourced = sourced_now,
				native_start = native_start or defer_native_plugin,
			}
			table.insert(loader.pending_order, id)
			ensure_finalizer()
			return false, true
		end

		-- Post-load_plugins() (including `after_round`, `--noplugin`, CLI FileType/BufRead, `-c`, and post-VimEnter):
		-- source after/plugin/ and run hooks immediately. plugin_dir was checked non-nil above.
		source_after_plugin(plugin_dir, id)
		r.sourced = true

		run_hooks(id, entry, start, plugin_dir)
		return r.hooks == true
	end

	-- Pass 2 of a post-startup tree load: source the runtime files and run hooks for a plugin that
	-- activate_only left on 'runtimepath' but untouched (see load_with_deps). load_plugin returns ctx only after
	-- verifying the plugin directory, so ctx.dir is always set here.
	local function finish_plugin(id, entry, ctx)
		source_plugin_files(ctx.dir, id)
		loader.by_id[id].sourced = true
		run_hooks(id, entry, ctx.start, ctx.dir)
		return loader.by_id[id].hooks == true
	end

	local function load_with_deps(id, load_opts)
		local immediate = load_opts and load_opts.immediate
		-- Any processed record means already loaded or deferred.
		local r = loader.by_id[id]
		if r and r.processed then
			return false, waits_for_finalizer(r) or r.native_start_pending == true
		end

		local root_entry = registry[id]
		if not (root_entry and enabled_ok[id] and cond_ok[id]) then
			return false
		end
		if not (root_entry.after and root_entry.after[1]) then
			return load_plugin(id, nil, immediate)
		end

		-- Post-load_plugins() invariant: every directory of the dependency tree is on 'runtimepath' before any of it
		-- sources after/plugin (or runs plugin/ when activate_only). During `before`/`plugin_round`, sourcing is
		-- handled by Neovim's startup phases.
		local phase = current_phase()
		local activate = (phase == "post" or phase == "after_round") and not opts.startup_takeover
		local finish_queue
		local deferred_any = false

		-- Iterative DFS; each level tracks a dependency cursor. A node is popped only after load_plugin runs, so
		-- backtracking always reaches unprocessed nodes. Cycle detection scans the current path.
		local stack = { id }
		local cursor = { 1 }
		local depth = 1

		while depth > 0 do
			local current = stack[depth]
			local entry = registry[current]
			local deps = entry and entry.after or {}
			local i = cursor[depth]
			if i <= #deps then
				cursor[depth] = i + 1
				local dep = deps[i]
				if registry[dep] and enabled_ok[dep] and cond_ok[dep] then
					local dep_r = loader.by_id[dep]
					if dep_r and dep_r.processed and eager_depth > 0 then
						-- Only queued for the startup hook so far; an eager dependent needs its config first.
						finalize_pending_tree(dep)
					end
					if not (dep_r and dep_r.processed) then
						local has_cycle = false
						for j = 1, depth do
							if stack[j] == dep then
								require("yap.internal.diag").warn(("cycle in after deps (%s)"):format(dep))
								has_cycle = true
								break
							end
						end
						-- Skip only the cyclic dep (the cursor already advanced), so sibling deps still load.
						if not has_cycle then
							depth = depth + 1
							stack[depth] = dep
							cursor[depth] = 1
						end
					end
				end
			else
				local ok, ctx = load_plugin(current, activate, immediate)
				if activate then
					if ok then
						finish_queue = finish_queue or {}
						finish_queue[#finish_queue + 1] = { id = current, entry = entry, ctx = ctx }
					end
				elseif ctx == true then
					deferred_any = true
				end
				depth = depth - 1
			end
		end

		if finish_queue then
			-- Dep-first: the DFS pops leaves before parents, so parents' config hooks see configured deps.
			for _, node in ipairs(finish_queue) do
				finish_plugin(node.id, node.entry, node.ctx)
			end
		end
		r = loader.by_id[id]
		return r ~= nil and r.hooks == true, deferred_any
	end

	-- `init` runs once for every enabled plugin before any load.
	local run_inits

	-- Module triggers are package.preload entries, not a _G.require wrapper:
	-- unrelated requires are untouched, nothing global is mutated, and each
	-- entry consumes itself on first require. It must remove the entry before
	-- load_with_deps, because load_plugin re-requires the declared modules
	-- through original_require and would otherwise hit the entry again.
	local function require_through(name, ids)
		-- Snapshot the ids: loading a plugin detaches its module routes, which mutates `ids`.
		local targets = {}
		for i = 1, #ids do
			targets[i] = ids[i]
		end
		-- require holds an in-flight sentinel in package.loaded while this runs; load_plugin's re-require would hit it.
		-- Clear it so the real module loads from rtp.
		package.loaded[name] = nil
		for _, id in ipairs(targets) do
			load_with_deps(id)
		end
		local mod = original_require(name)
		for _, id in ipairs(targets) do
			partial_hooks(id)
		end
		return mod
	end
	-- Lazy plugin modules are discoverable without an explicit `module` field, like lazy.nvim. The candidate list is
	-- built lazily on the first missed require so an ordinary startup pays nothing for this search.
	local auto_candidates, blocked_candidates
	local function new_auto_module_loader(modname)
		if type(modname) ~= "string" or modname == "" then
			return nil
		end
		if not auto_candidates then
			auto_candidates = {}
			blocked_candidates = {}
			for id, entry in pairs(registry) do
				if enabled_ok[id] and cond_ok[id] then
					if entry.module == false then
						blocked_candidates[#blocked_candidates + 1] = id
					else
						auto_candidates[#auto_candidates + 1] = id
					end
				end
			end
			table.sort(auto_candidates)
			table.sort(blocked_candidates)
		end
		local rel = modname:gsub("%.", "/")
		local is_windows = vim.fn.has("win32") == 1
		-- Lower rank wins: Lua files before C libraries, native platform library extension first.
		local function module_rank(dir)
			local lua = dir .. "/lua/" .. rel
			if uv.fs_stat(lua .. ".lua") or uv.fs_stat(lua .. "/init.lua") then
				return 1
			end
			if uv.fs_stat(lua .. (is_windows and ".dll" or ".so")) then
				return 2
			end
			if uv.fs_stat(lua .. (is_windows and ".so" or ".dll")) then
				return 3
			end
			return nil
		end
		local function provides(id)
			local entry = registry[id]
			local r = loader.by_id[id]
			local dir
			if r and r.processed then
				dir = hidden_pending_dir(id)
				if not dir then
					return nil
				end
			end
			local from_manifest
			if entry and not entry.local_plugin then
				from_manifest = manifest_entry_has(id, "modules", modname)
				if from_manifest == false then
					return nil
				end
			end
			if not dir then
				dir = find_plugin_dir(entry)
				if not dir then
					return nil
				end
			end
			if from_manifest == nil or from_manifest == true then
				return module_rank(dir)
			end
			return nil
		end
		-- lazy.nvim searches plugins whose normalized name matches the module's top-level name first. Keep that
		-- preference (with a deterministic id tie-breaker) while also matching native Lua-before-C searcher order.
		local topmod = modname:match("^[^./]+") or modname
		local function normname(name)
			return name:lower():gsub("^n?vim%-", ""):gsub("%.n?vim$", ""):gsub("[%.%-]lua", ""):gsub("[^a-z]+", "")
		end
		local want_norm = normname(topmod)
		local matches = {}
		for _, id in ipairs(auto_candidates) do
			local rank = provides(id)
			if rank then
				matches[#matches + 1] = {
					id = id,
					rank = rank,
					named = normname(id) == want_norm,
				}
			end
		end
		if #matches > 1 then
			table.sort(matches, function(a, b)
				if a.rank ~= b.rank then
					return a.rank < b.rank
				end
				if a.named ~= b.named then
					return a.named
				end
				return a.id < b.id
			end)
		end
		local match = matches[1]
		if match then
			local id = match.id
			return function()
				-- require holds an in-flight sentinel in package.loaded while this runs; clear it so a config
				-- that requires the same module (or load_with_deps' own requires) sees the real file.
				package.loaded[modname] = nil
				local hidden_dir = hidden_pending_dir(id)
				if hidden_dir then
					-- Already sourced early (colorscheme/earlier require); restore its main rtp entry just for the
					-- module lookup, keeping hooks in their existing lifecycle (finalizer for colorscheme loads).
					return with_hidden_rtp(hidden_dir, function()
						return original_require(modname)
					end)
				end
				load_with_deps(id)
				local mod = original_require(modname)
				partial_hooks(id)
				return mod
			end
		end
		local blocked = {}
		for _, id in ipairs(blocked_candidates) do
			if provides(id) then
				blocked[#blocked + 1] = id
			end
		end
		if #blocked > 1 then
			table.sort(blocked, function(a, b)
				local an, bn = normname(a) == want_norm, normname(b) == want_norm
				if an ~= bn then
					return an
				end
				return a < b
			end)
		end
		if blocked[1] then
			local id = blocked[1]
			return function()
				error(("module '%s' is provided by plugin '%s', which sets module = false"):format(modname, id), 0)
			end
		end
		return nil
	end

	-- Captured so a stale plan's trigger cannot consume an entry of the plan that replaced it.
	local triggers = {}
	local new_preload_functions = {}
	local module_names_by_id = {}
	for modname, ids in pairs(module_routes) do
		for _, id in ipairs(ids) do
			local names = module_names_by_id[id]
			if not names then
				names = {}
				module_names_by_id[id] = names
			end
			names[#names + 1] = modname
		end
		local function consume()
			package.preload[modname] = nil
			installed_preloads[modname] = nil
			triggers[modname] = nil
		end
		new_preload_functions[modname] = function()
			consume()
			return require_through(modname, ids)
		end
		-- Consumed before loading for the same reason: a submodule the plugin lacks must fall through to require's
		-- not-found error instead of recursing into this trigger.
		triggers[modname] = function(name)
			consume()
			return require_through(name, ids)
		end
	end
	disable_modules_for_id = function(id)
		local names = module_names_by_id[id]
		if not names then
			return
		end
		module_names_by_id[id] = nil
		for _, modname in ipairs(names) do
			local ids = module_routes[modname]
			if ids then
				for i = #ids, 1, -1 do
					if ids[i] == id then
						table.remove(ids, i)
					end
				end
				if #ids == 0 then
					module_routes[modname] = nil
					if installed_preloads[modname] then
						package.preload[modname] = nil
						installed_preloads[modname] = nil
					end
					triggers[modname] = nil
				end
			end
		end
	end
	local searcher_added_by_plan = false
	local function apply_module_triggers()
		for name in pairs(installed_preloads) do
			package.preload[name] = nil
		end
		installed_preloads = {}
		for modname, fn in pairs(new_preload_functions) do
			installed_preloads[modname] = true
			package.preload[modname] = fn
		end
		submodule_triggers = triggers
		auto_module_loader = new_auto_module_loader
		if not vim.list_contains(package.loaders, submodule_searcher) then
			table.insert(package.loaders, submodule_searcher)
			searcher_added_by_plan = true
		end
	end

	run_inits = function()
		-- lazy.nvim parity: `init` runs once at startup for every enabled plugin whose `cond` passes, before any load.
		-- lazy.nvim's own order is unspecified; sorting by id keeps recompiles deterministic. A reload rebuilds the
		-- plan closure but must not re-run init hooks that already ran for an id in this process.
		local init_ids = {}
		for id, entry in pairs(registry) do
			-- Fast-path policy: only function-valued init hooks run; malformed non-function values are ignored instead of
			-- reporting a caught "attempt to call" runtime error.
			if type(entry.init) == "function" and enabled_ok[id] and cond_ok[id] and not ran_inits[id] then
				table.insert(init_ids, id)
			end
		end
		if #init_ids == 0 then
			return
		end
		table.sort(init_ids)
		for _, id in ipairs(init_ids) do
			ran_inits[id] = true
			local entry = registry[id]
			local ok_init, err_init = pcall(entry.init, plugin_view(id, entry, pack_dir))
			if not ok_init and not entry.silent then
				require("yap.internal.diag").warn(("init failed for %s: %s"):format(id, tostring(err_init)))
			end
		end
	end

	local function run_plan()
		if opts.startup_takeover and not vim.g.did_load_filetypes then
			-- Source runtime/filetype.lua before any plugin dir joins 'runtimepath', matching lazy.nvim. Its
			-- did_load_filetypes guard then keeps Neovim's later startup pass from re-sourcing ftdetect/ files that
			-- takeover already sourced per plugin (and keeps ftdetect/ files of pre-existing rtp dirs single-source).
			vim.cmd.source(vim.env.VIMRUNTIME .. "/filetype.lua")
		end
		current_gen = plan_generation + 1
		plan_generation = current_gen
		new_plan_groups = {}
		pending_replays = loader.pending_replays or {}
		loader.pending_replays = pending_replays
		restore_rtp = loader.pre_sourced_rtp or {}
		loader.pre_sourced_rtp = restore_rtp
		deferred_local_rtp = nil
		deferred_explicit_source = nil

		-- A rebuilt plan gets one fresh chance at plugins that previously failed or were missing, so sync+reload can
		-- recover. Loaded/sourced records stay untouched.
		for _, rec in pairs(loader.by_id) do
			if rec.failed then
				rec.failed = nil
				rec.processed = nil
				rec.activated = nil
				rec.sourced = nil
				rec.hooks = nil
				rec.config_failed = nil
				rec.pending = nil
			end
		end
		-- Drop pending startup loads that this plan disabled or removed: their old config must not run at the finalizer,
		-- their runtimepath additions and queued trigger replays are cleaned up, and their record is cleared so a
		-- later reload can enable and load them again.
		local kept_pending = {}
		local dropped_pending = {}
		for _, id in ipairs(loader.pending_order) do
			local rec = loader.by_id[id]
			if rec and rec.pending then
				local entry = registry[id]
				if entry and enabled_ok[id] and cond_ok[id] then
					rec.pending.entry = entry
					kept_pending[#kept_pending + 1] = id
				else
					dropped_pending[id] = true
					cleanup_pending_record(id, rec)
				end
			end
		end
		loader.pending_order = kept_pending
		if next(dropped_pending) then
			local kept_replays = {}
			for _, replay in ipairs(pending_replays) do
				local ids = replay.ids or {}
				local live = #ids == 0
				for _, id in ipairs(ids) do
					if not dropped_pending[id] then
						live = true
						break
					end
				end
				if live then
					kept_replays[#kept_replays + 1] = replay
				end
			end
			pending_replays = kept_replays
			loader.pending_replays = pending_replays
		end

		-- Keymaps and command stubs have no group to clear. The sweep bodies parse only on a rebuild, when a previous plan left stubs.
		if #installed_keys > 0 then
			require("yap.internal.dispatch").clear(installed_keys)
		end
		installed_keys = {}

		-- One generation-scoped group for every route autocmd. The previous plan's groups stay intact until this plan
		-- commits, so a failed setup()/reload() can delete only the new groups and keep the old triggers working.
		local routes_group = vim.api.nvim_create_augroup("yap_routes_" .. current_gen, { clear = true })
		new_plan_groups.routes = routes_group

		-- Ensure a pending plugin's plugin/ files are sourced before colors/<name> is read during init.lua. Normally
		-- plugin/ waits for Neovim's native plugin phase; this path sources it early and hides the main rtp entry until
		-- after the colorscheme command so that phase does not source it twice.
		local function source_for_colorscheme(id)
			local r = loader.by_id[id]
			if r and r.processed then
				if r.native_start_pending then
					-- A managed start/ package is already visible through packpath/nvim_list_runtime_paths; sourcing its
					-- plugin/ here would make Neovim's native packloadall source it a second time.
					return
				end
				if not waits_for_finalizer(r) then
					return
				end
				local pending = r.pending
				if not pending or not pending.dir then
					return
				end
				if pending.plugin_sourced then
					if restore_rtp[pending.dir] then
						prepend_rtp(pending.dir)
						rtp_index = nil
					end
					return
				end
				if pending.native_start then
					return
				end
				source_pending_plugin_files(pending)
				prepend_plugin_rtp_tracked(r, pending.dir)
				rtp_index = nil
				return
			end
			load_with_deps(id, { immediate = true })
		end

		-- lazy.nvim parity: selecting a colorscheme that exists only in an unloaded plugin loads that plugin before
		-- Neovim tries to source colors/<name>.{lua,vim}. Skip when an active runtimepath already provides the name,
		-- except during init.lua where an early-sourced pending plugin may have its main rtp entry temporarily hidden.
		vim.api.nvim_create_autocmd("ColorSchemePre", {
			group = routes_group,
			callback = function(ev)
				local name = ev.match
				if type(name) ~= "string" or name == "" then
					return
				end
				local before = current_phase() == "before"
				-- Direct active-runtimepath colorschemes win over lazy plugins in every phase; pending init-time plugins
				-- whose main rtp entry is temporarily hidden are not visible here and still fall through to the scan.
				if
					not name:find("/", 1, true)
					and not name:find("\\", 1, true)
					and require("yap.internal.plan_cold").active_color_exists(name)
				then
					return
				end
				local best_id, best_dir
				for id, entry in pairs(registry) do
					if enabled_ok[id] and cond_ok[id] then
						local r = loader.by_id[id]
						local candidate = not (r and r.processed) or (before and (waits_for_finalizer(r) or r.native_start_pending))
						if candidate then
							local dir = find_color_dir(entry, id, name)
							if dir and (best_id == nil or id < best_id) then
								best_id, best_dir = id, dir
							end
						end
					end
				end
				if best_id and best_dir then
					if before then
						source_for_colorscheme(best_id)
						local best_entry = registry[best_id]
						if
							best_entry
							and best_entry.dir
							and not entry_local_native_runtime_ok(best_entry, best_dir)
							and not best_dir:find("$", 1, true)
						then
							-- Neovim's own colorscheme lookup cannot resolve bracket/brace paths, so no ColorScheme
							-- event may fire to hide the early-sourced main entry; hide it now to avoid double sourcing.
							local r = loader.by_id[best_id]
							if r and r.pending and restore_rtp[best_dir] and in_rtp(best_dir) then
								remove_rtp(best_dir)
								rtp_index = nil
							end
						end
					else
						load_with_deps(best_id)
					end
				end
			end,
		})
		-- After the colorscheme command finishes, hide early-sourced main rtp entries until startup hooks restore them,
		-- so Neovim's plugin phase does not source plugin/ a second time.
		vim.api.nvim_create_autocmd("ColorScheme", {
			group = routes_group,
			callback = function()
				if next(restore_rtp) then
					for dir in pairs(restore_rtp) do
						remove_rtp(dir)
					end
					rtp_index = nil
				end
			end,
		})

		-- Register the VimEnter finalizer before any trigger/user VimEnter autocmds so deferred hooks run first. When
		-- the after/plugin hook below gets there first, this one finds nothing left to do.
		ensure_finalizer()
		startup_hooks_runner = early_startup_hooks

		local has_lazy = next(event_routes) ~= nil
			or next(ft_routes) ~= nil
			or next(cmd_routes) ~= nil
			or next(module_routes) ~= nil
			or next(routes.keys) ~= nil
		if has_lazy then
			ensure_phase_autocmds()
		end

		-- `User VeryLazy` fires unconditionally (lazy.nvim parity), so user autocmds keyed on it run even with no spec
		-- declaring it — and exactly once per process: an emission that skipped UIEnter must not let a later UI or
		-- reload re-fire it.
		local function emit_verylazy()
			verylazy_fired = true
			vim.api.nvim_exec_autocmds("User", { pattern = "VeryLazy" })
		end
		vim.api.nvim_create_autocmd("UIEnter", {
			group = routes_group,
			once = true,
			callback = function()
				if not verylazy_fired then
					emit_verylazy()
				end
			end,
		})

		if next(event_routes) then
			local group = routes_group
			-- One autocmd per bucket of (event, pattern) variants, keyed by pattern: one API call per bucket instead of per
			-- event (~1.3 us each). `once` self-deletes per row, so the callback filters on ev.event to load only that
			-- event's ids.
			local buckets = {} ---@type table<string, { pattern?: string, names: string[], routes: {event: string, ids: string[]}[] }>
			local border = {}
			for event, variants in pairs(event_routes) do
				if event == "VeryLazy" then
					-- Synthetic event: lazy.nvim maps VeryLazy to User VeryLazy, emitted by the UIEnter handler above.
					local verylazy_ids = {}
					for _, variant in ipairs(variants) do
						for _, id in ipairs(variant.ids) do
							table.insert(verylazy_ids, id)
						end
					end
					vim.api.nvim_create_autocmd("User", {
						group = group,
						pattern = "VeryLazy",
						once = true,
						callback = function()
							for _, id in ipairs(verylazy_ids) do
								load_with_deps(id)
							end
						end,
					})
				else
					for _, variant in ipairs(variants) do
						local key = variant.pattern or ""
						local b = buckets[key]
						if not b then
							b = { pattern = variant.pattern, names = {}, routes = {} }
							buckets[key] = b
							table.insert(border, b)
						end
						table.insert(b.names, event)
						table.insert(b.routes, { event = event, ids = variant.ids })
					end
				end
			end
			for _, b in ipairs(border) do
				vim.api.nvim_create_autocmd(b.names, {
					group = group,
					pattern = b.pattern,
					once = true,
					callback = function(ev)
						require("yap.internal.dispatch").event(ev, b.routes, load_with_deps, defer_replay)
					end,
				})
			end
		end

		local ft_presourced
		local load_current_ft
		if next(ft_routes) then
			local group = routes_group
			-- One FileType autocmd for all triggers (per-ft autocmds cost ~15 us each at startup).
			local function defer_ft_replay(fn, ids)
				pending_ft_replay = true
				defer_replay(fn, ids)
			end
			vim.api.nvim_create_autocmd("FileType", {
				group = group,
				pattern = "*",
				callback = function(ev)
					local ids = ft_ids_for(ev.match)
					if ids then
						require("yap.internal.dispatch").ft(ev, ids, load_with_deps, defer_ft_replay)
					end
				end,
			})

			-- A lazy plugin whose `ft` trigger depends on its own ftdetect would otherwise never load: its files are
			-- not on 'runtimepath' before activation. Pre-source ftdetect only for enabled lazy ft-route plugins still
			-- pending; eager start plugins are sourced natively, and already-loaded plugins already ran it. Deferred
			-- until after init callbacks so init runs before any plugin files.
			ft_presourced = function()
				local seen_ftdetect = {}
				for _, ids in pairs(ft_routes) do
					for _, id in ipairs(ids) do
						if not seen_ftdetect[id] then
							seen_ftdetect[id] = true
							local entry = registry[id]
							local r = loader.by_id[id]
							if entry and not entry.eager and not (r and r.processed) then
								local dir = find_plugin_dir(entry)
								if dir then
									source_ftdetect(dir)
								end
							end
						end
					end
				end
			end

			-- A command-line file can get its FileType before init.lua reaches setup(); the FileType autocmd then exists but
			-- the one event it needed already passed. Catch up the current buffer after registering routes. During startup
			-- this stays `:packadd!` only, so Neovim's plugin/ phase keeps its exactly-once sourcing.
			load_current_ft = function()
				local current_ids = ft_ids_for(vim.bo.filetype)
				if current_ids then
					local loaded_any = false
					for _, id in ipairs(current_ids) do
						if load_with_deps(id) then
							loaded_any = true
						end
					end
					if loaded_any then
						require("yap.internal.dispatch").refire("FileType", { buffer = vim.api.nvim_get_current_buf() })
					end
				end
			end
			if vim.v.vim_did_enter == 0 then
				-- The buffer can still have no filetype while init.lua runs and receive it late in startup without a usable
				-- FileType callback. Check again once startup completes.
				vim.api.nvim_create_autocmd("VimEnter", {
					group = group,
					once = true,
					callback = function()
						if load_current_ft then
							load_current_ft()
						end
					end,
				})
			end
		end

		local function is_silent_id(id)
			local entry = registry[id]
			return entry ~= nil and entry.silent == true
		end
		if next(cmd_routes) then
			local group = routes_group
			-- One CmdUndefined autocmd for all triggers (per-cmd autocmds cost ~12 us each at startup). Misfires are rare, so
			-- the O(1) lookup is free.
			vim.api.nvim_create_autocmd("CmdUndefined", {
				group = group,
				pattern = "*",
				callback = function(ev)
					local ids = cmd_routes[ev.match]
					if ids then
						require("yap.internal.dispatch").cmd(ev, ids, startup_cmd_calls, load_with_deps)
					end
				end,
			})
			-- Install the interactive command stubs on the first CmdlineEnter: names complete, and argument completion
			-- loads the plugin. One one-shot autocmd (~2.7 us) at plan build; a session that never opens the cmdline
			-- registers no commands at all (lazy.nvim registers every cmd stub at startup).
			vim.api.nvim_create_autocmd("CmdlineEnter", {
				group = group,
				once = true,
				callback = function()
					local pending = {}
					for cmd, ids in pairs(cmd_routes) do
						local live = {}
						for _, id in ipairs(ids) do
							local r = loader.by_id[id]
							if not (r and r.processed) then
								live[#live + 1] = id
							end
						end
						if #live > 0 then
							pending[cmd] = live
						end
					end
					if next(pending) then
						require("yap.internal.dispatch").install_cmd_stubs(
							pending,
							startup_cmd_calls,
							load_with_deps,
							is_silent_id,
							new_stub_names
						)
					end
				end,
			})
		end

		-- Key groups, their static rhs verdicts and the option bases each install path needs were precomputed in
		-- build_plan; build_key_opts covers a skipped base if a later cleanup/install path asks for it.
		local function key_map_opts(group_entry, buf, declared)
			local base = declared and group_entry.declared_opts or group_entry.loader_opts
			if not base then
				base = build_key_opts(group_entry, declared)
			end
			return copy_key_opts(base, buf)
		end

		-- compile already expands a `mode` array, so a takeover below touches only its own mode.
		local function install_key(group_entry, buf)
			local lhs = group_entry.lhs
			local mode = group_entry.mode
			local rhs = group_entry.rhs
			local ids = group_entry.ids
			if group_entry.is_static then
				-- lazy.nvim: an empty rhs / <nop> is a static no-op mapping, not a load trigger.
				local key_opts = key_map_opts(group_entry, buf, true)
				set_keymap(mode, lhs, rhs, nil, key_opts)
				table.insert(installed_keys, {
					mode = mode,
					lhs = lhs,
					desc = group_entry.desc,
					buf = buf,
					rhs = rhs,
				})
				return
			end
			-- A takeover map only exists to load the plugin. Once every plugin behind it is loaded, expose the
			-- declared rhs as a normal mapping (or nothing when there is no rhs), matching lazy.nvim's handler
			-- removal; otherwise a new buffer would overwrite the plugin's own ftplugin mapping (issue #100).
			local processed = true
			for _, id in ipairs(ids) do
				local r = loader.by_id[id]
				if not (r and r.processed) then
					processed = false
					break
				end
			end
			if processed then
				if rhs == nil then
					return
				end
				set_keymap(mode, lhs, rhs, nil, key_map_opts(group_entry, buf, true))
				table.insert(installed_keys, {
					mode = mode,
					lhs = lhs,
					desc = group_entry.desc,
					buf = buf,
					rhs = rhs,
					callback = group_entry.rhs_is_function and rhs or nil,
				})
				return
			end
			local key_opts = key_map_opts(group_entry, buf, false)
			local function trigger()
				require("yap.internal.dispatch").keys(load_with_deps, mode, lhs, ids, rhs, buf, defer_replay)
			end
			local record = {
				mode = mode,
				lhs = lhs,
				desc = key_opts.desc,
				buf = buf,
				rhs = rhs,
				callback = trigger,
				silent = group_entry.silent,
			}
			table.insert(installed_keys, record)
			table.insert(group_entry.trigger_maps, record)
			set_keymap(mode, lhs, nil, trigger, key_opts)
		end

		for _, group_entry in ipairs(key_order) do
			if #group_entry.ids > 0 and group_entry.rhs ~= false then
				group_entry.trigger_maps = {}
				group_entry.cleaned = nil
				if group_entry.ft then
					-- lazy.nvim installs the buffer-local map only in buffers of the declared filetype(s), and does not
					-- retrofit buffers that already had it.
					vim.api.nvim_create_autocmd("FileType", {
						group = routes_group,
						pattern = group_entry.ft,
						callback = function(ev)
							install_key(group_entry, ev.buf)
						end,
					})
				else
					install_key(group_entry, nil)
				end
			end
		end
		disable_keys_for_id = function(id)
			local groups = key_groups_by_id[id]
			if not groups then
				return
			end
			local dispatch
			for _, group_entry in ipairs(groups) do
				if not group_entry.cleaned then
					local done = true
					for _, other in ipairs(group_entry.ids) do
						local r = loader.by_id[other]
						if not (r and r.processed) then
							done = false
							break
						end
					end
					if done then
						group_entry.cleaned = true
						for _, record in ipairs(group_entry.trigger_maps) do
							dispatch = dispatch or require("yap.internal.dispatch")
							if dispatch.clear({ record }) > 0 then
								if record.rhs ~= nil then
									record.desc = group_entry.desc
									record.callback = group_entry.rhs_is_function and record.rhs or nil
									set_keymap(record.mode, record.lhs, record.rhs, nil, key_map_opts(group_entry, record.buf, true))
								else
									-- Trigger is gone; make the stale record match nothing on a later reload sweep.
									record.callback = nil
									record.rhs = false
								end
							end
						end
					end
				end
			end
		end

		-- Apply module preload/searcher state only after the rest of the plan's triggers installed successfully.
		apply_module_triggers()

		-- `init` runs after all triggers/handlers are registered (so events, commands, filetypes, keys and
		-- colorscheme fired from init are seen) and before any plugin is loaded or sourced.
		run_inits()

		-- From here through the eager loop, local dirs loaded during the pre-plugin phase are deferred so the flush after
		-- the eager pass can order dependencies before dependents on 'runtimepath'.
		deferred_local_rtp = {}
		deferred_explicit_source = {}
		if ft_presourced then
			ft_presourced()
		end
		if load_current_ft then
			load_current_ft()
		end

		-- Eager plugins load by `priority` (higher first, default 50), ties by id; spec order is not preserved.
		-- Installed `start/` packages with no hooks or opt deps are owned entirely by Neovim's packloadall. The scan is
		-- deferred until an eager entry asks for it: an all-lazy config never pays for it, and the answer cannot change
		-- between the first ask and the eager loop below (same tick, same vim state).
		local native_start_ready
		local function native_start_set()
			if native_start_ready == nil then
				if vim.v.vim_did_init == 0 and vim.go.loadplugins and not opts.packloadall_ran then
					native_start_ready = require("yap.internal.plan_cold").scan_dir_names(pack_dir .. "/start")
				else
					native_start_ready = false
				end
			end
			return native_start_ready
		end

		-- Per-id result cache: compile rejects dependency cycles, so an entry's answer (including its whole `after`
		-- subtree) is stable for this plan run; without it every eager entry re-walked shared chains (O(N²)).
		local runtime_load_cache = {}
		local function needs_runtime_load(entry, seen)
			local id = entry.id
			local cached = id and runtime_load_cache[id]
			if cached ~= nil then
				return cached
			end
			local result
			-- Hooks/measurement callbacks force a runtime load regardless of the native scan result, so answer before
			-- scanning pack_dir/start (the common eager start plugin has config = true from opts/config). A managed
			-- package under a special pack_dir cannot rely on Neovim's native start scan either.
			local install_dir = entry.install_dir
				or (entry.pkg and (pack_dir .. "/start/" .. entry.pkg))
				or (pack_dir .. "/start/")
			if
				entry.dir
				or entry.pack_kind ~= "start"
				or entry.config ~= nil
				or entry.module ~= nil
				or on_load ~= nil
				or not entry_managed_native_start_ok(entry, install_dir)
			then
				result = true
			else
				local ready = native_start_set()
				if not ready or not ready[entry.pkg] then
					result = true
				else
					result = false
					local after = entry.after
					if after and after[1] then
						seen = seen or {}
						if seen[id] then
							-- Cycle guard: compile rejects cycles; never memoize a traversal-dependent false.
							return false
						end
						seen[id] = true
						for i = 1, #after do
							local dep = registry[after[i]]
							if dep and enabled_ok[dep.id] and cond_ok[dep.id] and needs_runtime_load(dep, seen) then
								result = true
								break
							end
						end
					end
				end
			end
			if id then
				runtime_load_cache[id] = result
			end
			return result
		end

		local eager = {}
		for _, entry in pairs(registry) do
			if enabled_ok[entry.id] and cond_ok[entry.id] and entry.eager then
				if needs_runtime_load(entry) then
					eager[#eager + 1] = entry
				else
					local r = loader:record(entry.id)
					r.processed = true
					r.activated = true
					r.sourced = true
					r.hooks = true
					r.native_start_pending = true
					-- Detach any key/command/module trigger for this eagerly native-loaded package and restore a declared
					-- key rhs; otherwise the trigger map stays installed and a key press can replay into itself.
					if disable_keys_for_id then
						disable_keys_for_id(entry.id)
					end
					if disable_cmds_for_id then
						disable_cmds_for_id(entry.id)
					end
					if disable_modules_for_id then
						disable_modules_for_id(entry.id)
					end
				end
			end
		end
		if #eager > 1 then
			table.sort(eager, function(a, b)
				local pa = a.priority or 50
				local pb = b.priority or 50
				if pa ~= pb then
					return pa > pb
				end
				return a.id < b.id
			end)
		end
		for _, entry in ipairs(eager) do
			-- Deps reached here load synchronously with their parent (see the eager_depth note above), matching lazy.nvim's
			-- dep-before-parent config order.
			eager_depth = eager_depth + 1
			local ok, err = pcall(load_with_deps, entry.id)
			eager_depth = eager_depth - 1
			if not ok and not entry.silent then
				require("yap.internal.diag").warn(("failed to load %s: %s"):format(entry.id, tostring(err)))
			end
		end
		if deferred_local_rtp then
			if #deferred_local_rtp > 0 then
				local dirs = {}
				for _, item in ipairs(deferred_local_rtp) do
					dirs[#dirs + 1] = item.dir
				end
				local added = prepend_plugin_rtp_batch(dirs)
				rtp_index = nil
				for _, item in ipairs(deferred_local_rtp) do
					local r = loader.by_id[item.id]
					if added[item.dir] then
						record_rtp_added(r, item.dir)
					end
					local after_dir = item.dir .. "/after"
					if added[after_dir] then
						record_rtp_added(r, after_dir)
					end
				end
			end
			deferred_local_rtp = nil
		end
		if deferred_explicit_source then
			for _, item in ipairs(deferred_explicit_source) do
				source_glob(item.dir, "/plugin", "/plugin/**/*.{lua,vim}")
				source_glob(item.dir, "/ftdetect", "/ftdetect/*.{lua,vim}")
			end
			deferred_explicit_source = nil
		end
		-- Early-sourced startup plugins must be hidden from Neovim's native plugin pass until the finalizer restores
		-- their main runtimepath entry, otherwise escaped bracket/brace paths are sourced a second time.
		hide_restored_rtp()

		-- Normally VeryLazy fires through the one-shot UIEnter autocmd. A plan built after startup fires now: UIEnter
		-- already passed and that one-shot is dead. A plan built during startup without a UI (--headless, or --embed /
		-- --listen whose UI attaches late) cannot know yet whether UIEnter will come, so fire one tick after startup
		-- unless a UI got there first. A real TUI has its UI up at setup and never reaches either branch.
		if vim.v.vim_did_enter ~= 0 then
			if not verylazy_fired then
				emit_verylazy()
			end
		elseif #vim.api.nvim_list_uis() == 0 then
			vim.api.nvim_create_autocmd("VimEnter", {
				group = routes_group,
				once = true,
				callback = function()
					vim.schedule(function()
						if not verylazy_fired then
							emit_verylazy()
						end
					end)
				end,
			})
		end
	end

	return function()
		local old_installed_keys = installed_keys
		local old_has_run_plan = has_run_plan
		local old_startup_hooks_runner = startup_hooks_runner
		local old_verylazy_fired = verylazy_fired
		local old_submodule_triggers = submodule_triggers
		local old_auto_module_loader = auto_module_loader
		local old_installed_preloads = installed_preloads
		local old_preload_present, old_preload_values
		if next(old_installed_preloads) ~= nil or next(new_preload_functions) ~= nil then
			old_preload_present, old_preload_values = {}, {}
			for name in pairs(old_installed_preloads) do
				old_preload_present[name] = true
				old_preload_values[name] = package.preload[name]
			end
			for name in pairs(new_preload_functions) do
				if not old_preload_present[name] then
					old_preload_present[name] = true
					old_preload_values[name] = package.preload[name]
				end
			end
		end
		-- `searcher_added_by_plan` is set only when apply_module_triggers had to append the searcher this run; a
		-- searcher left by an earlier plan makes that flag false, so no pre-run package.loaders scan is needed.
		searcher_added_by_plan = false
		-- Lazy snapshots: first setup has empty init/ftdetect/pending/replay/rtp/loader maps, so avoid copying empty
		-- tables on the common startup path. In-place restore still clears anything the failed plan added.
		local old_ran_inits_ref = ran_inits
		local old_ran_inits = next(ran_inits) ~= nil and copy_map(ran_inits) or nil
		local old_sourced_ftdetect_ref = sourced_ftdetect
		local old_sourced_ftdetect = next(sourced_ftdetect) ~= nil and copy_map(sourced_ftdetect) or nil
		local old_pending_order_ref = loader.pending_order or {}
		local old_pending_order = #old_pending_order_ref > 0 and copy_array(old_pending_order_ref) or nil
		local old_by_id
		if next(loader.by_id) ~= nil then
			old_by_id = {}
			for id, rec in pairs(loader.by_id) do
				-- Only records run_plan can mutate need a copy: failed records are reset, pending records get
				-- progress/rtp updates, unprocessed records may become processed, and an enabled eager entry can
				-- re-enter the native-start bookkeeping branch. Other loaded records are immutable during a plan
				-- run, so keep their reference instead of deep-copying every record on reload.
				local entry = registry[id]
				local eager_native = entry ~= nil and entry.eager and enabled_ok[id] and cond_ok[id]
				if not rec.processed or rec.failed or rec.pending or eager_native then
					old_by_id[id] = copy_record(rec)
				else
					old_by_id[id] = rec
				end
			end
		end
		local old_pending_replays_ref = loader.pending_replays
		local old_pending_replays = old_pending_replays_ref
				and next(old_pending_replays_ref) ~= nil
				and copy_array(old_pending_replays_ref)
			or nil
		local old_pre_sourced_ref = loader.pre_sourced_rtp
		local old_pre_sourced = old_pre_sourced_ref and next(old_pre_sourced_ref) ~= nil and copy_map(old_pre_sourced_ref)
			or nil
		local old_finalizer_installed = loader.finalizer_installed
		local old_groups = active_plan_groups
		local loaded_dispatch = package.loaded["yap.internal.dispatch"]
		local old_cmd_stubs = loaded_dispatch and loaded_dispatch.snapshot_cmd_stubs()
		local key_txn = { seen = {}, entries = {} }
		active_key_txn = key_txn
		for _, rec in ipairs(old_installed_keys) do
			snapshot_keymap(rec.mode, rec.lhs, rec.buf)
		end

		local ok, err = xpcall(run_plan, function(e)
			return e
		end)
		if not ok then
			active_key_txn = nil
			restore_keymaps(key_txn)
			installed_keys = old_installed_keys
			has_run_plan = old_has_run_plan
			startup_hooks_runner = old_startup_hooks_runner
			verylazy_fired = old_verylazy_fired
			submodule_triggers = old_submodule_triggers
			auto_module_loader = old_auto_module_loader
			installed_preloads = old_installed_preloads
			if old_preload_present then
				for name in pairs(old_preload_present) do
					package.preload[name] = old_preload_values[name]
				end
			end
			if searcher_added_by_plan then
				for i = #package.loaders, 1, -1 do
					if package.loaders[i] == submodule_searcher then
						table.remove(package.loaders, i)
					end
				end
			end
			restore_map_in_place(old_ran_inits_ref, old_ran_inits)
			ran_inits = old_ran_inits_ref
			restore_map_in_place(old_sourced_ftdetect_ref, old_sourced_ftdetect)
			sourced_ftdetect = old_sourced_ftdetect_ref
			-- A failed plan may have partially run hooks or early-sourced plugin/ files for a plugin that was already
			-- pending in the old plan (for example an init hook required its module). Keep that progress on the old
			-- pending record so the old plan's finalizer neither runs config twice nor lets the native plugin phase
			-- source plugin/ files a second time. New plan hook side effects themselves are still not reverted.
			if old_by_id then
				for id, old_rec in pairs(old_by_id) do
					local old_pending = old_rec.pending
					local live = loader.by_id[id]
					local live_pending = live and live.pending
					if old_pending and live_pending then
						if live_pending.hooks_ran and not old_pending.hooks_ran then
							old_pending.hooks_ran = true
							if live.config_failed then
								old_rec.config_failed = true
							end
						end
						if live_pending.plugin_sourced and not old_pending.plugin_sourced then
							old_pending.plugin_sourced = true
							local dir = old_pending.dir
							if dir then
								if old_pre_sourced_ref then
									old_pre_sourced = old_pre_sourced or {}
									old_pre_sourced[dir] = true
								end
								-- The old plan now hides this main rtp entry until its finalizer restores it. Keep the hide after
								-- option rollback restores the pre-setup baseline.
								local state = option_txn and option_txn.runtimepath
								if state then
									local hidden = state.hide_after
									if not hidden then
										hidden = {}
										state.hide_after = hidden
									end
									hidden[dir] = true
								end
							end
						end
					end
				end
				loader.by_id = old_by_id
			else
				for id in pairs(loader.by_id) do
					loader.by_id[id] = nil
				end
			end
			restore_array_in_place(old_pending_order_ref, old_pending_order)
			loader.pending_order = old_pending_order_ref
			if old_pending_replays_ref then
				restore_array_in_place(old_pending_replays_ref, old_pending_replays)
				loader.pending_replays = old_pending_replays_ref
			else
				loader.pending_replays = nil
			end
			if old_pre_sourced_ref then
				restore_map_in_place(old_pre_sourced_ref, old_pre_sourced)
				loader.pre_sourced_rtp = old_pre_sourced_ref
			else
				loader.pre_sourced_rtp = nil
			end
			loader.finalizer_installed = old_finalizer_installed
			if old_cmd_stubs then
				if next(old_cmd_stubs) or next(new_stub_names) then
					require("yap.internal.dispatch").restore_cmd_stubs(old_cmd_stubs)
				end
			elseif next(new_stub_names) then
				require("yap.internal.dispatch").restore_cmd_stubs({})
			end
			if next(startup_cmd_calls) ~= nil then
				-- Failure path only: never require cmdproxy on a normal startup (it is already loaded when a command
				-- was deferred). Remove proxies/autocmds and queued calls created by this failed plan.
				local cmdproxy = package.loaded["yap.internal.cmdproxy"]
				if cmdproxy then
					cmdproxy.rollback(startup_cmd_calls)
				else
					for cmd in pairs(startup_cmd_calls) do
						startup_cmd_calls[cmd] = nil
					end
				end
			end
			for _, id in pairs(new_plan_groups) do
				if id then
					pcall(vim.api.nvim_del_augroup_by_id, id)
				end
			end
			new_plan_groups = {}
			active_plan_groups = old_groups
			error(err, 0)
		end

		active_key_txn = nil
		has_run_plan = true
		if old_has_run_plan then
			require("yap.internal.dispatch").clear_cmd_stubs(new_stub_names)
		end
		for _, id in pairs(old_groups) do
			if id then
				pcall(vim.api.nvim_del_augroup_by_id, id)
			end
		end
		active_plan_groups = new_plan_groups
	end
end

--- Begin tracking yap-owned 'runtimepath'/'packpath' mutations for setup() rollback.
local function begin_option_txn()
	option_txn = {
		runtimepath = { baseline = vim.o.runtimepath },
		packpath = { baseline = vim.o.packpath },
	}
end

--- Commit the current setup() option transaction; subsequent mutations are permanent.
local function commit_option_txn()
	option_txn = nil
end

--- Restore a single option by undoing yap-owned additions/removals on top of the current value, preserving entries
--- added or removed by user hooks during the failed setup.
---@param option "runtimepath"|"packpath"
---@param state table
local function rollback_option(option, state)
	local current_raw = rtp_split(vim.o[option])
	local baseline_raw = rtp_split(state.baseline)
	local added = state.added or {}
	local removed = state.removed or {}
	local baseline_paths = {}
	for _, raw in ipairs(baseline_raw) do
		baseline_paths[rtp_unescape(raw)] = true
	end
	-- Drop entries yap added. User entries and untouched baseline entries keep their current order.
	local result = {}
	local present = {}
	for _, raw in ipairs(current_raw) do
		local path = rtp_unescape(raw)
		if not added[path] then
			result[#result + 1] = raw
			present[path] = true
		end
	end
	-- Restore entries yap removed (baseline entries, or user entries added after baseline and then removed by yap),
	-- skipping entries that were only yap's temporary additions.
	local function restore(raw, index)
		local path = rtp_unescape(raw)
		if present[path] or added[path] then
			return
		end
		table.insert(result, math.min(index, #result + 1), raw)
		present[path] = true
	end
	for i, raw in ipairs(baseline_raw) do
		local path = rtp_unescape(raw)
		if removed[path] and not present[path] then
			-- Insert relative to the nearest surviving baseline neighbor so an untouched option round-trips exactly.
			local inserted = false
			for j = i - 1, 1, -1 do
				local prev = rtp_unescape(baseline_raw[j])
				for k = #result, 1, -1 do
					if rtp_unescape(result[k]) == prev then
						table.insert(result, k + 1, raw)
						present[path] = true
						inserted = true
						break
					end
				end
				if inserted then
					break
				end
			end
			if not inserted then
				for j = i + 1, #baseline_raw do
					local nxt = rtp_unescape(baseline_raw[j])
					for k = 1, #result do
						if rtp_unescape(result[k]) == nxt then
							table.insert(result, k, raw)
							present[path] = true
							inserted = true
							break
						end
					end
					if inserted then
						break
					end
				end
			end
			if not inserted then
				table.insert(result, 1, raw)
				present[path] = true
			end
		end
	end
	for path, info in pairs(removed) do
		if not baseline_paths[path] and not added[path] then
			restore(info.raw, info.index)
		end
	end
	local value = table.concat(result, ",")
	if value ~= vim.o[option] then
		vim.o[option] = value
	end
end

--- Roll back yap-owned option changes made since begin_option_txn(), preserving user hook changes.
local function rollback_option_txn()
	local txn = option_txn
	option_txn = nil
	if not txn then
		return
	end
	rollback_option("runtimepath", txn.runtimepath)
	if txn.runtimepath.hide_after then
		for path in pairs(txn.runtimepath.hide_after) do
			remove_rtp(path)
		end
	end
	rollback_option("packpath", txn.packpath)
end

local M = {
	build_plan = build_plan,
	resolve_verdicts = resolve_verdicts,
	shared_loader = shared_loader_instance,
	rtp_escape = rtp_escape,
	rtp_split = rtp_split,
	rtp_unescape = rtp_unescape,
	begin_option_txn = begin_option_txn,
	commit_option_txn = commit_option_txn,
	rollback_option_txn = rollback_option_txn,
	record_option_add = record_option_add,
}

--- Run the plan's deferred startup hooks from Neovim's after/plugin round (called by `after/plugin/yap.lua`).
--- No-op when no plan is registered yet or when the hooks already ran.
function M.run_startup_hooks()
	local run = startup_hooks_runner
	if run then
		run()
	end
end

return M
