local loader_lib = require("yap.internal.loader")

-- Module-level so a rebuilt plan clears the previous plan's preload entries instead of stacking stale trigger closures.
local installed_preloads = {}

-- Declared module -> loader for its submodules (`codediff` covers `codediff.config`, which lazy.nvim also loads on).
-- Replaced wholesale by every plan.
---@type table<string, fun(modname: string): any>
local submodule_triggers = {}

-- Appended to package.loaders, so it runs only after every other loader missed: requires that resolve stay untouched.
local function submodule_searcher(modname)
	local prefix = modname
	while true do
		prefix = prefix:match("^(.+)%.[^.]+$")
		if not prefix then
			return nil
		end
		local trigger = submodule_triggers[prefix]
		if trigger then
			return trigger
		end
	end
end

-- { { mode, lhs, desc, buf? } }. Module-level for the same reason; desc-guarded deletion lets a plugin map
-- that took over the lhs survive a rebuild.
local installed_keys = {}

-- Module-level flag so dispatch is never required at cold startup just to clear uninstalled stubs.
local has_run_plan = false

-- Vim's glob magic for one literal path segment. Neovim has no globescape(): prefix every metacharacter (and the
-- backslash itself) so a pkg dir containing e.g. brackets still matches by name instead of being read as a pattern.
---@param segment string
---@return string
local function glob_escape(segment)
	return (segment:gsub("[\\%[%]{}*?]", "\\%0"))
end

---@param data_dir string
---@return table<string, string>
local function build_rtp_index(data_dir)
	local index = {}
	local entries = vim.api.nvim_list_runtime_paths()
	local suffix = "/site/pack/"
	for i = 1, #entries do
		local p = entries[i]
		if p:sub(1, #data_dir) == data_dir then
			local _pack_name, _kind, dir_pkg = p:match("^([^/]+)/(start|opt)/(.+)$", #data_dir + #suffix + 1)
			if dir_pkg and (not index[dir_pkg] or p < index[dir_pkg]) then
				index[dir_pkg] = p
			end
		end
	end
	return index
end

--- The plugin table handed to `init` and `cond` (lazy.nvim passes its
--- LazyPlugin). Only pre-install fields are meaningful.
---@param id string
---@param entry YapEntry
---@param pack_dir string
---@return table
local function plugin_view(id, entry, pack_dir)
	return {
		name = id,
		dir = entry.dir or entry.install_dir or (entry.pkg and (pack_dir .. "/" .. entry.pack_kind .. "/" .. entry.pkg)),
		url = entry.src,
		lazy = not entry.eager,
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
		if entry then
			ok, res = pcall(value, plugin_view(id, entry, pack_dir))
		else
			ok, res = pcall(value)
		end
		if not ok then
			require("yap.internal.diag").warn(("%s hook failed for %s: %s"):format(hook, id, tostring(res)))
			return false
		end
		return res ~= false
	end

	local enabled_ok, cond_ok = {}, {}
	for id, entry in pairs(registry) do
		enabled_ok[id] = verdict(entry.enabled, "enabled", id)
		cond_ok[id] = verdict(entry.cond, "cond", id, entry)
	end
	return enabled_ok, cond_ok
end

---@param entry YapEntry
---@return string[]?
local function modules_array(entry)
	local m = entry.module
	if type(m) == "string" then
		return { m }
	end
	return type(m) == "table" and m or nil
end

---@param compiled YapCompiled
---@param opts? { on_load?: fun(id: string, time_ms: number), on_fail?: fun(id: string, err: string), enabled_ok?: table<string, boolean>, cond_ok?: table<string, boolean>, loader?: YapLoader }
---@return YapPlan
local function build_plan(compiled, opts)
	opts = opts or {}
	local on_load = opts.on_load
	local on_fail = opts.on_fail
	local registry = compiled.registry
	local routes = compiled.routes
	local data_dir = vim.fn.stdpath("data")
	local pack_dir = opts.pack_dir or (data_dir .. "/site/pack/yap")
	-- Load state lives in the loader, not in this closure: setup() passes the shared instance so a plan rebuild
	-- (:Yap reload) keeps sourced plugins sourced; direct build_plan callers get a fresh one per plan.
	local loader = opts.loader or loader_lib.new()
	-- Lazy pkg -> opt dir cache. Invalidated by this plan's only 'runtimepath' mutations (the dir prepend and the
	-- `:packadd!` fallback). A miss is always safe; closure-local because reload_all() rebuilds it.
	local rtp_index = nil
	local startup_cmd_calls = {}
	-- Inside a startup plugin.load(), a dependency loads with its dependent instead of deferring to VimEnter: lazy.nvim
	-- recurses into deps within load(), so a non-lazy dep is configured before the eager plugin (measured at 306a055).
	local eager_depth = 0

	-- Neovim sources every 'runtimepath' plugin/ dir when its startup phase begins. Packs activated before that are
	-- sourced by Neovim; later ones by the VimEnter finalizer. The two rounds are `plugin/` then `after/plugin/`, so
	-- track both plus whether a source is *currently* running: a load requested from inside the first round knows the
	-- after round has not started yet (issue #96).
	local startup_plugin_phase_started = false
	local startup_after_phase_started = false
	local plugin_round_depth = 0
	if vim.v.vim_did_enter == 0 then
		local group = vim.api.nvim_create_augroup("yap_startup_phase", { clear = true })
		-- Plain finds keep this out of trace aborts: 286 -> 37 ns per
		-- event (tests/benchmarks/jit_ab.lua WORKLOAD=probe).
		local function is_after(m)
			return m:find("/after/plugin/", 1, true) or m:find("\\after\\plugin\\", 1, true)
		end
		local function is_plugin(m)
			return m:find("/plugin/", 1, true) or m:find("\\plugin\\", 1, true)
		end
		vim.api.nvim_create_autocmd("SourcePre", {
			group = group,
			callback = function(ev)
				local m = ev.match
				if is_after(m) then
					startup_after_phase_started = true
				elseif is_plugin(m) then
					plugin_round_depth = plugin_round_depth + 1
					startup_plugin_phase_started = true
				end
			end,
		})
		vim.api.nvim_create_autocmd("SourcePost", {
			group = group,
			callback = function(ev)
				local m = ev.match
				if is_plugin(m) and not is_after(m) then
					plugin_round_depth = plugin_round_depth - 1
				end
			end,
		})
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
	---@return string[]
	local function allowed_ids(ids)
		local out = {}
		for _, id in ipairs(ids) do
			if enabled_ok[id] and cond_ok[id] then
				out[#out + 1] = id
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
				kept[#kept + 1] = { pattern = variant.pattern, ids = ids }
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
	for cmd, ids in pairs(routes.cmds) do
		local live = allowed_ids(ids)
		if #live > 0 then
			cmd_routes[cmd] = live
		end
	end
	local module_routes = {}
	for modname, ids in pairs(routes.modules or {}) do
		local live = allowed_ids(ids)
		if #live > 0 then
			module_routes[modname] = live
		end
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
		if entry.install_dir and (vim.uv or vim.loop).fs_stat(entry.install_dir) then
			return entry.install_dir
		end
		if not entry.pkg then
			return nil
		end
		for _, kind in ipairs({ "start", "opt" }) do
			local path = pack_dir .. "/" .. kind .. "/" .. entry.pkg
			if (vim.uv or vim.loop).fs_stat(path) then
				return path
			end
		end
		return nil
	end

	-- `:packadd` sources plugin/ and ftdetect/ but not after/plugin (startup only), so post-startup loads need this.
	-- Sorted to match the startup after/plugin phase. The dir is escaped: plugin dirs may contain glob magic.
	-- `nosuf = true`: 'wildignore' and 'suffixes' must not hide a plugin's own files.
	local function source_after_plugin(dir)
		local files = vim.fn.glob(glob_escape(dir) .. "/after/plugin/**/*.{lua,vim}", true, true)
		table.sort(files)
		for _, file in ipairs(files) do
			pcall(vim.cmd.source, file)
		end
	end

	local function source_glob(dir, pattern)
		for _, file in ipairs(vim.fn.glob(glob_escape(dir) .. pattern, true, true)) do
			pcall(vim.cmd.source, file)
		end
	end

	-- Post-startup sourcing when `:packadd` did not source anything: all three runtime dirs by hand,
	-- matching the shapes `:packadd` and the dir branch of load_plugin use.
	local function source_plugin_files(dir)
		source_glob(dir, "/plugin/**/*.{lua,vim}")
		source_glob(dir, "/ftdetect/*.{lua,vim}")
		source_after_plugin(dir)
	end

	--- lazy.nvim opts resolution at load time: a function gets the plugin and a mutable base; a table return replaces it,
	--- a non-table return is wrapped, nil keeps the base.
	---@param entry YapEntry
	---@param plugin table
	---@return table
	local function resolve_opts(entry, plugin)
		local entry_opts = entry.opts
		if type(entry_opts) == "function" then
			local base = {}
			local res = entry_opts(plugin, base)
			if type(res) == "table" then
				return res
			elseif res then
				return { res }
			end
			return base
		end
		return type(entry_opts) == "table" and entry_opts or {}
	end

	-- `partial` runs the hooks but keeps the plugin pending for the finalizer, for a startup require() that needs a
	-- configured plugin now. Hooks run once; the VimEnter finalizer then only sources and marks it done.
	-- Former `loaded[id] == "pending_startup"` predicate: sourcing and hooks wait for the VimEnter finalizer.
	local function waits_for_finalizer(r)
		return r ~= nil and r.pending ~= nil and not r.hooks and not r.failed
	end

	local function run_hooks(id, entry, start, plugin_dir, hook_opts)
		local r = loader:record(id)
		local function mark_failed(err)
			-- Terminal for the deferral too (the former `loaded[id] = "failed"` overwrote pending_startup): the
			-- finalizer must not re-run a load that already threw. processed already blocks re-entry.
			r.failed = true
			if not entry.silent then
				require("yap.internal.diag").warn("failed to load " .. id .. ": " .. tostring(err))
			end
		end
		local plugin = {
			name = id,
			dir = plugin_dir or entry.dir,
			url = entry.src,
			pkg = entry.pkg,
			main = entry.main,
			opts = entry.opts,
			lazy = not entry.eager,
		}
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
					mark_failed(err_req)
					return
				end
			end
			if entry.config then
				local ok_cfg, err_cfg = pcall(function()
					entry.config(plugin, resolve_opts(entry, plugin))
				end)
				if not ok_cfg then
					r.config_failed = true
					require("yap.internal.diag").warn("config failed for " .. id .. ": " .. tostring(err_cfg))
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
				mark_failed(err_req)
				if on_fail then
					on_fail(id, tostring(err_req))
				end
				return
			end
		end
		if entry.config then
			local ok_cfg, err_cfg = pcall(function()
				entry.config(plugin, resolve_opts(entry, plugin))
			end)
			if not ok_cfg then
				-- Warn-only parity: hooks still count as run, but health reports the failure instead of losing it.
				r.config_failed = true
				require("yap.internal.diag").warn("config failed for " .. id .. ": " .. tostring(err_cfg))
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

	-- The preload path's hooks-only entry. A startup require() needs a configured plugin before it returns; sourcing
	-- stays with the startup phase / VimEnter finalizer, preserving source-exactly-once. Stale `pending_startup`
	-- state stays in this closure.
	---@param id string
	local function partial_hooks(id)
		local r = loader.by_id[id]
		if waits_for_finalizer(r) then
			run_hooks(id, r.pending.entry, r.pending.start, r.pending.dir, { partial = true })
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
			finalize_pending_tree(dep, seen)
		end
		run_hooks(id, entry, r.pending.start, r.pending.dir, { partial = true })
	end

	local function finalize_startup_pending()
		local ft_ids = ft_routes[vim.bo.filetype]
		local finalized_ft = false
		for _, id in ipairs(loader.pending_order) do
			local r = loader.by_id[id]
			if waits_for_finalizer(r) then
				local pending = r.pending
				-- `:packadd!` left these unsourced. Packs present before Neovim's startup plugin/ phase are sourced by it; only
				-- late additions need manual sourcing.
				if pending.dir and pending.source_later then
					source_glob(pending.dir, "/plugin/**/*.{lua,vim}")
					source_glob(pending.dir, "/ftdetect/*.{lua,vim}")
					-- The first round cannot see a dir added while it runs, but the after round starts afterwards and
					-- does: a pack added mid-round had its after sibling on 'runtimepath' before that round began.
					if not pending.after_via_phase then
						source_after_plugin(pending.dir)
					end
					r.sourced = true
				elseif pending.dir and pending.after_later and not pending.after_via_phase then
					-- plugin/ was sourced by the fallback above; after/plugin still needs its turn.
					source_after_plugin(pending.dir)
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
		-- Finalized ft plugins registered their autocmds during finalization; re-fire FileType so they see the current
		-- buffer. Only when one was actually finalized: otherwise its handlers already saw this event.
		if finalized_ft then
			require("yap.internal.dispatch").refire("FileType", { buffer = vim.api.nvim_get_current_buf() })
		end
	end

	---@param activate_only? boolean Pass 1 of a post-startup tree load: activate the dir, defer sourcing and hooks (see load_with_deps).
	---@return boolean ok, { start: number?, dir: string? }? ctx
	local function load_plugin(id, activate_only)
		local r = loader.by_id[id]
		if r and r.processed then
			return false
		end

		local entry = registry[id]
		if not entry then
			return false
		end
		if not enabled_ok[id] then
			return false
		end
		if not cond_ok[id] then
			return false
		end

		local start = on_load and vim.uv.hrtime() or nil
		r = loader:record(id)
		r.processed = true

		-- Activation: make plugin/, ftdetect/ and after/plugin/ reachable. During startup, Neovim's own phases source them,
		-- so only add the dir to 'runtimepath' (`:packadd!`); a full `:packadd` would source plugin/ a second time. After
		-- startup `:packadd` sources plugin/ and ftdetect/; after/plugin/ is sourced manually.
		local during_startup = vim.v.vim_did_enter == 0
		local plugin_dir
		local force_source_later
		local packadd_failed
		local sourced_now = false
		if entry.dir then
			-- Add local dirs by exact path. Never `:packadd`: it resolves by basename across 'packpath', so a stale install
			-- sharing the name wins and the user's dir is silently skipped (issue: module not found with no hint).
			vim.opt.rtp:prepend(entry.dir)
			-- The startup after/plugin round only visits 'runtimepath' entries that are themselves `*/after` dirs
			-- (`DIP_AFTER`, runtime.c), which `:packadd!` adds as a sibling for pack dirs. A bare prepend does not, so
			-- after/plugin would never be sourced at startup (measured: plugins from `dir` specs). Add the sibling while
			-- the phase can still see it; a dir added after the phase started is sourced by the VimEnter finalizer.
			if during_startup and not startup_plugin_phase_started and vim.fn.isdirectory(entry.dir .. "/after") == 1 then
				vim.opt.rtp:prepend(entry.dir .. "/after")
			end
			rtp_index = nil -- rtp mutated: rebuild the fast-path index on next use
			if not during_startup and not activate_only then
				-- Nothing else sources these post-startup, so commands, maps and filetype detection would never exist.
				source_glob(entry.dir, "/plugin/**/*.{lua,vim}")
				source_glob(entry.dir, "/ftdetect/*.{lua,vim}")
			end
			plugin_dir = entry.dir
		else
			-- Managed packs live in pack/yap/{start,opt}/<name>; `:packadd` addresses the directory name (entry.pkg).
			local native_start = during_startup and entry.pack_kind == "start" and not startup_plugin_phase_started
			if native_start then
				-- `start/` belongs to Neovim: packloadall scans 'packpath' before the plugin round, adds the dir and its
				-- after sibling to 'runtimepath', and sources plugin/. Calling `:packadd!` here would make that same scan
				-- source plugin/ a second time (measured on 0.12.6 with a dynamically added packpath).
				plugin_dir = find_plugin_dir(entry)
			else
				if during_startup then
					rtp_index = rtp_index or build_rtp_index(data_dir)
					plugin_dir = rtp_index[entry.pkg]
				end
				if not plugin_dir then
					plugin_dir = find_plugin_dir(entry)
					if plugin_dir then
						-- `packadd!` for startup (Neovim's own phases source) and for the tree-load activation pass
						-- (sourcing waits for finish_plugin); plain `:packadd` sources plugin/ right away. A `start`
						-- package reached after packloadall already scanned 'packpath' was loaded then; if it is not on
						-- 'runtimepath' (custom packpath added late), plain `:packadd` is the only way to source it.
						local late_start = during_startup and entry.pack_kind == "start" and not activate_only
						local full_packadd = (not activate_only) and (late_start or not during_startup)
						local cmd = (full_packadd and "packadd ") or "packadd! "
						-- LuaLS sees `vim.cmd` as a callable table, not a function.
						---@diagnostic disable-next-line: param-type-mismatch
						pcall(vim.cmd, cmd .. vim.fn.fnameescape(entry.pkg))
						rtp_index = nil
						-- Activation must be verified by the resolved directory: vim._core.packadd resolves through a
						-- vim.glob pattern that silently skips a pkg dir containing glob magic (the shell fallback only
						-- turns that into a visible E919 for `:packadd`, not `:packadd!`). Miss it and the plugin "loads"
						-- with nothing on 'runtimepath'.
						local activated = false
						for _, p in ipairs(vim.opt.rtp:get()) do
							if p == plugin_dir then
								activated = true
								break
							end
						end
						if not activated then
							-- Fall back to the local-dir activation below: prepend the exact path.
							packadd_failed = true
						elseif full_packadd and during_startup then
							-- Plain `:packadd` already sourced plugin/ and ftdetect/; the finalizer must not repeat it.
							sourced_now = true
						end
					end
				end
				if packadd_failed and plugin_dir then
					vim.opt.rtp:prepend(plugin_dir)
					rtp_index = nil
					if during_startup then
						if not startup_plugin_phase_started then
							-- The dir is now on 'runtimepath' before Neovim's plugin round begins, so that round sources
							-- plugin/ and ftdetect/. A bare prepend has no after sibling (the after round only visits
							-- `*/after` entries), so add it as well while the phase can still see it.
							if vim.fn.isdirectory(plugin_dir .. "/after") == 1 then
								vim.opt.rtp:prepend(plugin_dir .. "/after")
							end
							r.sourced = true
						elseif eager_depth > 0 or entry.eager then
							-- The round is already running: nothing will revisit this dir, so source it now. after/plugin
							-- is handled by the VimEnter finalizer (after_later).
							source_glob(plugin_dir, "/plugin/**/*.{lua,vim}")
							source_glob(plugin_dir, "/ftdetect/*.{lua,vim}")
							sourced_now = true
						else
							-- A late lazy addition: Neovim's plugin/ phases will never see it, the VimEnter finalizer must
							-- source it.
							force_source_later = true
						end
					elseif not activate_only then
						-- Nothing else sourced these: `:packadd` failed, so plain `:packadd` semantics have to be done by hand.
						source_glob(plugin_dir, "/plugin/**/*.{lua,vim}")
						source_glob(plugin_dir, "/ftdetect/*.{lua,vim}")
					end
				end
			end
		end
		r.activated = plugin_dir ~= nil

		if not plugin_dir then
			-- Not installed. setup() deliberately does no network work; `:Yap sync` is the explicit install step.
			if not entry.silent then
				require("yap.internal.diag").warn(("plugin %s is not installed; run :Yap sync"):format(id))
			end
			r.failed = true
			return false
		end

		if activate_only then
			-- Pass 1 of a post-startup tree load: return the sourcing data and let finish_plugin run
			-- once every directory of the tree is on 'runtimepath'.
			return true, { start = start, dir = plugin_dir }
		end

		-- Neovim's own startup phases source plugin/, ftdetect/ and after/plugin/ for dirs that are on 'runtimepath'
		-- when a round begins. A dir added after that round started never gets picked up: the finalizer below sources it.
		-- The pack fallback below prepends an exact path without its after sibling, so the phase misses that one file set.
		if during_startup and plugin_dir and not startup_plugin_phase_started and not packadd_failed then
			r.sourced = true
		end

		-- Every startup load defers its hooks to VimEnter. During startup yap only puts the package on
		-- 'runtimepath' (`:packadd!` or a prepend); Neovim's own plugin/ and after/plugin rounds source the files
		-- afterwards. Running config before those files exist breaks plugins whose API lives in plugin/ — the one
		-- place where native package semantics force yap to wait instead of configuring at setup time.
		-- Dependencies are queued before their dependents, so the finalizer still runs config dep-first.
		if during_startup then
			-- r.sourced was set above when Neovim's plugin/ round will definitely source this dir. Otherwise either
			-- the round already started (late addition) or a manual fallback sourced plugin/ now.
			local source_later = (not sourced_now) and (force_source_later or startup_plugin_phase_started)
			if source_later then
				r.sourced = nil -- the finalizer sources it and sets this
			end
			-- Inside the first round the file list is already expanded, but the after round starts later and re-reads
			-- 'runtimepath'. If the package's after sibling is already there (`:packadd!` adds it), that round sources
			-- after/plugin/; sourcing it in the finalizer too would execute it twice (issue #96, measured on v0.12.6).
			local after_via_phase = false
			if (source_later or sourced_now) and plugin_dir and not startup_after_phase_started then
				local after_dir = plugin_dir .. "/after"
				for _, p in ipairs(vim.opt.rtp:get()) do
					if p == after_dir then
						after_via_phase = true
						break
					end
				end
			end
			r.pending = {
				entry = entry,
				dir = plugin_dir,
				start = start,
				hooks_ran = false,
				source_later = source_later,
				after_later = sourced_now and not source_later,
				after_via_phase = after_via_phase,
			}
			table.insert(loader.pending_order, id)
			if not loader.finalizer_installed then
				loader.finalizer_installed = true
				vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = finalize_startup_pending })
			end
			return false
		end

		-- after/plugin/ never runs on `:packadd`: post-startup loads source it manually; startup loads get it from the
		-- startup phase (sourcing it twice would double-execute).
		if not during_startup and plugin_dir then
			source_after_plugin(plugin_dir)
			r.sourced = true
		end

		run_hooks(id, entry, start, plugin_dir)
		return r.hooks == true
	end

	-- Pass 2 of a post-startup tree load: source the runtime files and run hooks for a plugin that
	-- activate_only left on 'runtimepath' but untouched (see load_with_deps).
	local function finish_plugin(id, entry, ctx)
		if ctx.dir then
			source_plugin_files(ctx.dir)
			loader.by_id[id].sourced = true
		end
		run_hooks(id, entry, ctx.start, ctx.dir)
		return loader.by_id[id].hooks == true
	end

	local function load_with_deps(id)
		-- Any processed record means already loaded or deferred.
		local r = loader.by_id[id]
		if r and r.processed then
			return false
		end

		local root_entry = registry[id]
		if not (root_entry and root_entry.after and root_entry.after[1]) then
			return load_plugin(id)
		end

		-- Post-startup invariant (lazy.nvim's loader, and Neovim's own startup phases): every directory of the
		-- dependency tree is on 'runtimepath' before any of it sources after/plugin. Deps whose after/plugin does
		-- `require('cmp')`-style setup need the parent loaded first, and the source pcall would swallow that error.
		-- So: pass 1 activates the whole tree (`packadd!` / rtp prepend only), pass 2 sources and runs hooks in the
		-- same dep-first order the old single-pass DFS had. Startup keeps the single pass: sourcing is deferred to
		-- Neovim's phases / the VimEnter finalizer anyway, which already respects the invariant.
		local activate = vim.v.vim_did_enter ~= 0
		local finish_queue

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
				local dep_r = loader.by_id[dep]
				if dep_r and dep_r.processed and eager_depth > 0 then
					-- Only queued for VimEnter so far; an eager dependent needs its config first.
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
			else
				local ok, ctx = load_plugin(current, activate)
				if activate and ok then
					finish_queue = finish_queue or {}
					finish_queue[#finish_queue + 1] = { id = current, entry = entry, ctx = ctx }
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
		return r ~= nil and r.hooks == true
	end

	-- `init` runs once for every enabled plugin before any load.
	local init_ran = false
	local run_inits

	-- Module triggers are package.preload entries, not a _G.require wrapper:
	-- unrelated requires are untouched, nothing global is mutated, and each
	-- entry consumes itself on first require. It must remove the entry before
	-- load_with_deps, because load_plugin re-requires the declared modules
	-- through original_require and would otherwise hit the entry again.
	for name in pairs(installed_preloads) do
		package.preload[name] = nil
		installed_preloads[name] = nil
	end
	local function require_through(name, ids)
		-- require holds an in-flight sentinel in package.loaded while this runs; load_plugin's re-require would hit it.
		-- Clear it so the real module loads from rtp.
		package.loaded[name] = nil
		for _, id in ipairs(ids) do
			load_with_deps(id)
		end
		local mod = original_require(name)
		for _, id in ipairs(ids) do
			partial_hooks(id)
		end
		return mod
	end
	-- Captured so a stale plan's trigger cannot consume an entry of the plan that replaced it.
	local triggers = {}
	submodule_triggers = triggers
	for modname, ids in pairs(module_routes) do
		installed_preloads[modname] = true
		local function consume()
			package.preload[modname] = nil
			installed_preloads[modname] = nil
			triggers[modname] = nil
		end
		package.preload[modname] = function()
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
	if next(triggers) and not vim.list_contains(package.loaders, submodule_searcher) then
		table.insert(package.loaders, submodule_searcher)
	end

	run_inits = function()
		-- lazy.nvim parity: `init` runs once at startup for every enabled plugin whose `cond` passes, before any load.
		-- lazy.nvim's own order is unspecified; sorting by id keeps recompiles deterministic. The plan closure can be
		-- invoked repeatedly, so this pass is one-shot.
		if init_ran then
			return
		end
		init_ran = true
		local init_ids = {}
		for id, entry in pairs(registry) do
			if entry.init and enabled_ok[id] and cond_ok[id] then
				table.insert(init_ids, id)
			end
		end
		table.sort(init_ids)
		for _, id in ipairs(init_ids) do
			local entry = registry[id]
			local ok_init, err_init = pcall(entry.init, plugin_view(id, entry, pack_dir))
			if not ok_init then
				require("yap.internal.diag").warn(("init failed for %s: %s"):format(id, tostring(err_init)))
			end
		end
	end

	return function()
		run_inits()

		-- Keymaps and command stubs have no group to clear. The sweep bodies parse only on a rebuild, when a previous plan left stubs.
		if #installed_keys > 0 then
			require("yap.internal.dispatch").clear(installed_keys)
		end
		installed_keys = {}
		if has_run_plan then
			require("yap.internal.dispatch").clear_cmd_stubs()
		end
		has_run_plan = true

		-- One group for every route autocmd, recreated unconditionally (clear = true) so a rebuilt plan with fewer
		-- routes drops the predecessor's stale closures. `yap_build` (init.lua) and `yap_startup_phase` keep their
		-- own groups: they are registered earlier and must outlive this clear.
		local routes_group = vim.api.nvim_create_augroup("yap_routes", { clear = true })

		-- `User VeryLazy` fires unconditionally (lazy.nvim parity), so user autocmds keyed on it run even with no spec
		-- declaring it — and exactly once: an emission that skipped UIEnter must not let a later UI re-fire it.
		local verylazy_fired = false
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
						require("yap.internal.dispatch").event(ev, b.routes, load_with_deps)
					end,
				})
			end
		end

		if next(ft_routes) then
			local group = routes_group
			-- One FileType autocmd for all triggers (per-ft autocmds cost ~15 us each at startup).
			vim.api.nvim_create_autocmd("FileType", {
				group = group,
				pattern = "*",
				callback = function(ev)
					local ids = ft_routes[ev.match]
					if ids then
						require("yap.internal.dispatch").ft(ev, ids, load_with_deps)
					end
				end,
			})

			-- A command-line file can get its FileType before init.lua reaches setup(); the FileType autocmd then exists but
			-- the one event it needed already passed. Catch up the current buffer after registering routes. During startup
			-- this stays `:packadd!` only, so Neovim's plugin/ phase keeps its exactly-once sourcing.
			local function load_current_ft()
				local current_ids = ft_routes[vim.bo.filetype]
				if current_ids then
					for _, id in ipairs(current_ids) do
						load_with_deps(id)
					end
				end
			end
			load_current_ft()
			if vim.v.vim_did_enter == 0 then
				-- The buffer can still have no filetype while init.lua runs and receive it late in startup without a usable
				-- FileType callback. Check again once startup completes.
				vim.api.nvim_create_autocmd("VimEnter", {
					group = group,
					once = true,
					callback = load_current_ft,
				})
			end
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
					require("yap.internal.dispatch").install_cmd_stubs(cmd_routes, startup_cmd_calls, load_with_deps)
				end,
			})
		end

		-- One map per effective key. compile keys routes by the raw lhs, but Neovim stores one mapping per (mode, key):
		-- `<C-h>` and `<c-H>` (or `<Tab>` and `<C-i>`) are the same key, so two spellings would leave only the last map and
		-- silently drop the other plugin's trigger. lazy.nvim keys its handlers by the expanded lhs; group the same way,
		-- keeping one spelling (sorted, so rebuilds are deterministic) and unioning the ids.
		local key_groups, key_order = {}, {}
		local lhs_names = {}
		for lhs in pairs(routes.keys) do
			table.insert(lhs_names, lhs)
		end
		table.sort(lhs_names)
		for _, lhs in ipairs(lhs_names) do
			for _, entry in ipairs(routes.keys[lhs]) do
				local group_id = table.concat({
					lhs:find("[<>]") and vim.api.nvim_replace_termcodes(lhs, true, true, true) or lhs,
					entry.mode,
					entry.ft and table.concat(entry.ft, "\0") or "",
				}, "\0")
				local group_entry = key_groups[group_id]
				if not group_entry then
					group_entry = {
						lhs = lhs,
						mode = entry.mode,
						rhs = entry.rhs,
						desc = entry.desc,
						silent = entry.silent,
						ft = entry.ft,
						ids = {},
					}
					key_groups[group_id] = group_entry
					table.insert(key_order, group_entry)
				end
				for _, id in ipairs(entry.ids) do
					if not vim.list_contains(group_entry.ids, id) then
						table.insert(group_entry.ids, id)
					end
				end
			end
		end

		-- compile already expands a `mode` array, so a takeover below touches only its own mode.
		for _, group_entry in ipairs(key_order) do
			local lhs = group_entry.lhs
			local mode = group_entry.mode
			local rhs = group_entry.rhs
			-- A variant whose plugins are all disabled gets no map at all, not even the trigger: lazy.nvim never enables
			-- handlers for a disabled plugin (parity, #30).
			local ids = {}
			for _, id in ipairs(group_entry.ids) do
				if enabled_ok[id] and cond_ok[id] then
					table.insert(ids, id)
				end
			end
			if #ids > 0 and rhs ~= false then
				local function all_processed()
					for _, id in ipairs(ids) do
						local r = loader.by_id[id]
						if not (r and r.processed) then
							return false
						end
					end
					return true
				end
				local function install(buf)
					-- A takeover map only exists to load the plugin. Once every plugin behind it is loaded, installing it
					-- in a new buffer would overwrite the plugin's own ftplugin mapping (issue #100).
					if buf and rhs == nil and all_processed() then
						return
					end
					local function map_opts(desc)
						local map_options = { desc = desc }
						if group_entry.silent ~= nil then
							map_options.silent = group_entry.silent
						end
						if buf then
							map_options.buffer = buf
						end
						return map_options
					end
					if type(rhs) == "string" and (rhs == "" or rhs:lower() == "<nop>") then
						-- lazy.nvim: an empty rhs / <nop> is a static no-op mapping, not a load trigger.
						local key_opts = map_opts(group_entry.desc)
						vim.keymap.set(mode, lhs, rhs, key_opts)
						table.insert(installed_keys, { mode = mode, lhs = lhs, desc = key_opts.desc, buf = buf })
					else
						local key_opts = map_opts(group_entry.desc or "yap: load on key")
						table.insert(installed_keys, { mode = mode, lhs = lhs, desc = key_opts.desc, buf = buf })
						vim.keymap.set(mode, lhs, function()
							require("yap.internal.dispatch").keys(load_with_deps, mode, lhs, ids, rhs, buf)
						end, key_opts)
					end
				end
				if group_entry.ft then
					-- lazy.nvim installs the buffer-local map only in buffers of the declared filetype(s), and does not
					-- retrofit buffers that already had it.
					vim.api.nvim_create_autocmd("FileType", {
						group = routes_group,
						pattern = group_entry.ft,
						callback = function(ev)
							install(ev.buf)
						end,
					})
				else
					install(nil)
				end
			end
		end

		-- Eager plugins load by `priority` (higher first, default 50), ties by id; spec order is not preserved.
		local eager = {}
		for _, entry in pairs(registry) do
			if enabled_ok[entry.id] and entry.eager then
				table.insert(eager, entry)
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
			if not ok then
				require("yap.internal.diag").warn(("failed to load %s: %s"):format(entry.id, tostring(err)))
			end
		end

		-- Normally VeryLazy fires through the one-shot UIEnter autocmd. A plan built after startup fires now: UIEnter
		-- already passed and that one-shot is dead. A plan built during startup without a UI (--headless, or --embed /
		-- --listen whose UI attaches late) cannot know yet whether UIEnter will come, so fire one tick after startup
		-- unless a UI got there first. A real TUI has its UI up at setup and never reaches either branch.
		if vim.v.vim_did_enter ~= 0 then
			emit_verylazy()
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
end

return { build_plan = build_plan, resolve_verdicts = resolve_verdicts }
