--- yap: a small declarative layer over Neovim's native package mechanism.
---
--- EXPERIMENTAL: the public API and the spec format are not stable yet and may change between commits without a
--- deprecation cycle. Pin a revision if you depend on one.
---
--- Runtime contract (design.md):
---   * `start` packages belong to Neovim; yap never sources their files by hand.
---   * `opt` packages are activated with `:packadd`.
---   * `after/plugin` for an activated `opt` package is the only manual sourcing step.
---   * Installation, git and the lockfile are explicit operations, never startup work.
---
--- This module is the shell around three pure-ish parts: `spec` (normalization/planning), `plan` (trigger and load
--- machinery) and `installer` (git + lockfile). It deliberately keeps no process-wide runtime cache beyond the last
--- `setup()` call, which maintenance functions need to know what "declared" means.
local spec_lib = require("yap.spec")
local plan_lib = require("yap.plan")

local M = {}

---@class YapSetupOpts
---@field pack_dir? string Package root; defaults to stdpath('data')/site/pack/yap. The lockfile lives inside it.
---@field confirm? boolean Ask before replacing installations (needs a UI)
---@field offline? boolean Never touch the network
---@field force? boolean Update even when the resolved revision is unchanged
---@field dev_root? string
---@field dev? { path?: string, patterns?: string[], fallback?: boolean }

---@class YapLastSetup
---@field specs any
---@field opts YapSetupOpts
---@field compiled table
---@field pack_dir string
---@field lock_path string

---@type YapLastSetup?
local last

---@param opts? YapSetupOpts
---@return string
local function resolve_pack_dir(opts)
	local pack_dir = opts and opts.pack_dir
	if pack_dir == nil then
		return vim.fs.joinpath(vim.fn.stdpath("data"), "site", "pack", "yap")
	end
	return spec_lib.normalize_pack_dir(pack_dir, "yap.setup: ")
end

--- Installer options are a strict subset: runtime/planner configuration (dev probing, diagnostics) is irrelevant to git.
---@param opts YapSetupOpts
---@param pack_dir string
---@param lock_path string
---@return table
local function install_opts(opts, pack_dir, lock_path)
	return {
		pack_dir = pack_dir,
		lock_path = lock_path,
		confirm = opts.confirm == true,
		offline = opts.offline == true,
		force = opts.force == true,
		force_pin = opts.force_pin == true,
		target = opts.target,
		self = opts.self,
	}
end

--- True when `path` is one entry of a comma-separated option such as 'runtimepath'/'packpath'. A plain entry scan
--- avoids materializing the option list through `vim.opt.*:get()`, whose cold-start overhead is a large share of
--- setup()'s shell. Escaped entries are split/unescaped so literal commas, `$` and glob characters compare correctly.
---@param value string
---@param path string
---@return boolean
local function option_has(value, path)
	if value == "" then
		return false
	end
	if not path:find("[\\,%[%]{}*?$]") and not value:find("\\", 1, true) then
		local n = #value
		local plen = #path
		local pos = 1
		while pos <= n do
			local comma = value:find(",", pos, true)
			local stop = comma and comma - 1 or n
			if stop - pos + 1 == plen and value:sub(pos, stop) == path then
				return true
			end
			if not comma then
				break
			end
			pos = comma + 1
		end
		return false
	end
	for _, raw in ipairs(plan_lib.rtp_split(value)) do
		if plan_lib.rtp_unescape(raw) == path then
			return true
		end
	end
	return false
end

--- A package manager's own pack root must be reachable by `:packadd`, which searches `pack/*/opt/<name>` across
--- 'packpath'. The default root already sits under stdpath('data')/site, but a custom `pack_dir` does not; add its
--- `site` directory before the startup package scan. Duplicate-free so a reload cannot grow 'packpath'.
---@param pack_dir string
---@return boolean added
local function ensure_packpath(pack_dir)
	local site = vim.fs.dirname(vim.fs.dirname(pack_dir))
	if vim.fs.basename(vim.fs.dirname(pack_dir)) ~= "pack" then
		-- Unusual layout: adding the wrong directory would make every `:packadd` miss.
		error("yap.setup: pack_dir must have a .../pack/<name> layout", 0)
	end
	local packpath = vim.o.packpath
	if not option_has(packpath, site) then
		local escaped = plan_lib.rtp_escape(site)
		vim.o.packpath = packpath == "" and escaped or (escaped .. "," .. packpath)
		plan_lib.record_option_add("packpath", site)
		return true
	end
	return false
end

--- Deferred startup `config` hooks run from `after/plugin/yap.lua`. In normal startup that lands after the whole
--- native `plugin/` and `after/plugin/` pass, so `config` is load-relative: never before its own files are sourced,
--- and still before the first startup buffer. That directory has to be on 'runtimepath'; appending it keeps it at
--- the end of the after scan (`:packadd` inserts a package's dirs before the first existing after entry). Best-effort:
--- 'runtimepath' edits or a `:packadd` after the pass can still source later scripts.
local function ensure_after_plugin_hook()
	local info = debug.getinfo(1, "S")
	local source = info and info.source
	if type(source) ~= "string" or not vim.startswith(source, "@") then
		return
	end
	local root = source:sub(2):match("^(.*)[/\\]lua[/\\]yap[/\\][^/\\]+%.lua$")
	if not root then
		return
	end
	local after = root .. "/after"
	if vim.uv.fs_stat(after) then
		local rtp = vim.o.runtimepath
		if not option_has(rtp, after) then
			local escaped = plan_lib.rtp_escape(after)
			vim.o.runtimepath = rtp == "" and escaped or (rtp .. "," .. escaped)
			plan_lib.record_option_add("runtimepath", after)
		end
	end
end

--- Attach the exact desired install path to every managed entry. The planner needs it for `cond`/`init` plugin views
--- and for activation; keeping it on the entry avoids recomputing the layout in three modules.
---@param compiled table
---@param pack_dir string
local function annotate(compiled, pack_dir)
	-- Fast path: a normal pack_dir has no duplicate or trailing separators, so joining is plain concatenation. The
	-- fallback keeps vim.fs.joinpath's normalization for unusual custom roots.
	if #pack_dir > 0 and not pack_dir:find("//", 1, true) and not pack_dir:find("\\", 1, true) then
		local last_byte = pack_dir:byte(-1)
		if last_byte ~= 47 then -- "/"
			local base = pack_dir .. "/"
			for _, entry in pairs(compiled.registry) do
				if not entry.local_plugin and entry.pkg then
					local install_dir = base .. entry.pack_kind .. "/" .. entry.pkg
					entry.install_dir = install_dir
					local special = install_dir:find("[%$%[%]{}]")
					entry.managed_native_start_ok = not special and not install_dir:find(",", 1, true)
					entry.managed_start_native_plugin_ok = not special
				end
			end
			return
		end
	end
	for _, entry in pairs(compiled.registry) do
		if not entry.local_plugin and entry.pkg then
			local install_dir = vim.fs.joinpath(pack_dir, entry.pack_kind, entry.pkg)
			entry.install_dir = install_dir
			local special = install_dir:find("[%$%[%]{}]")
			entry.managed_native_start_ok = not special and not install_dir:find(",", 1, true)
			entry.managed_start_native_plugin_ok = not special
		end
	end
end

--- Compile specifications and emit their diagnostics. Pure: no filesystem or network access beyond `dev` probing,
--- which is part of normalization.
---@param specs any
---@param opts? YapSetupOpts
---@return table
function M.compile(specs, opts)
	local compiled = spec_lib.compile(specs, opts or {})
	if #compiled.diagnostics > 0 then
		require("yap.internal.diag").flush(compiled.diagnostics)
	end
	return compiled
end

--- Register plugin specifications and the lazy-loading triggers. Safe during startup: no git, no lockfile writes and no
--- network. Eager `start` packages are only placed on 'runtimepath' here; `init` functions run now (synchronously,
--- before Neovim's plugin phase), Neovim sources the plugin files, and yap runs the declared `config` from its own
--- after/plugin hook: after the plugin's own `plugin/` and `after/plugin/` files, and at startup after the whole native
--- pass, before the first buffer is entered, so startup handlers registered there still see that buffer. With
--- `loadplugins` off before `setup()`, eager plugins load and configure immediately in the same order. If it is turned
--- off after `setup()`, the VimEnter finalizer still runs `config` once even though native start packages are never
--- sourced.
---@param specs any
---@param opts? YapSetupOpts
---@return table compiled
function M.setup(specs, opts)
	opts = opts or {}
	if type(opts) ~= "table" then
		error("yap.setup: opts must be a table", 3)
	end
	local pack_dir = resolve_pack_dir(opts)
	-- One location for everything yap owns: the lockfile sits in the pack root (Neovim only reads `<root>/start` and
	-- `<root>/opt` there), so a custom pack_dir moves installations and lock together and no option can desync them.
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	plan_lib.begin_option_txn()
	local ok, result = pcall(function()
		local added_packpath = ensure_packpath(pack_dir)
		if vim.v.vim_did_enter == 0 then
			ensure_after_plugin_hook()
		end
		-- If user ran `:packloadall` before setup() and setup() added a new packpath, Neovim's load_plugins() will not
		-- re-run pack_load_all() automatically; let the planner activate start/ packages via `:packadd!` in that case.
		local packloadall_ran = added_packpath
			and vim.v.vim_did_init == 0
			and vim.o.runtimepath:find("/pack/", 1, true) ~= nil
		local compiled = M.compile(specs, vim.tbl_extend("force", opts, { pack_dir = pack_dir }))

		-- Resolve enabled/cond once, before anything can load or install. The plan reuses the verdicts, so a hook is never
		-- evaluated twice with different filesystem state in one session. Inline dependencies of disabled plugins are
		-- demoted here, before paths are annotated from pack_kind.
		local enabled_ok, cond_ok = plan_lib.resolve_verdicts(compiled.registry, pack_dir)
		annotate(compiled, pack_dir)
		-- Installation uses the same verdicts as loading: a disabled plugin is not fetched, and its existing install is
		-- left alone (clean only removes plugins that are no longer declared at all).
		compiled.enabled_ok = enabled_ok
		compiled.cond_ok = cond_ok
		local loader = plan_lib.shared_loader()
		local plan_fn = plan_lib.build_plan(compiled, {
			pack_dir = pack_dir,
			loader = loader,
			enabled_ok = enabled_ok,
			cond_ok = cond_ok,
			packloadall_ran = packloadall_ran,
		})
		local ok_plan, err = pcall(plan_fn)
		if not ok_plan then
			error("yap.setup: could not build the load plan: " .. tostring(err), 0)
		end
		return compiled
	end)
	if not ok then
		plan_lib.rollback_option_txn()
		error(result, 0)
	end
	plan_lib.commit_option_txn()
	local compiled = result

	local stored_opts = opts
	if opts.pack_dir ~= nil then
		-- Keep reload() anchored to the normalized root even when setup() was called with a relative path and the
		-- working directory later changes.
		stored_opts = vim.tbl_extend("force", opts, { pack_dir = pack_dir })
	end
	last = {
		specs = specs,
		opts = stored_opts,
		compiled = compiled,
		pack_dir = pack_dir,
		lock_path = lock_path,
	}
	M._install_opts = install_opts(opts, pack_dir, lock_path)
	-- No user command is registered here on purpose; require("yap.extras").setup() opts in to `:Yap`.
	return compiled
end

--- Last compiled plan, or nil before setup(). Do not mutate.
---@return table?
function M.get_compiled()
	return last and last.compiled
end

---@param action string
---@return table
local function require_setup(action)
	if not last then
		error(("yap.%s: call require('yap').setup({...}) first"):format(action), 0)
	end
	return last
end

--- Synchronize installed plugins with the declared specifications. Installs missing plugins, repairs lock metadata,
--- moves packages between start/ and opt/ when their eager flag changed, and removes abandoned temporary directories.
--- This is the explicit network-capable step (`update` advances revisions; `sync` installs at the locked revision when
--- one exists).
---@param opts? { confirm?: boolean, offline?: boolean }
---@return table report
function M.sync(opts)
	local state = require_setup("sync")
	local o = install_opts(vim.tbl_extend("force", state.opts, opts or {}), state.pack_dir, state.lock_path)
	return require("yap.installer").sync(state.compiled, o)
end

--- Update installed plugins, keeping the previous installation when checkout/build/replacement fails.
---@param names? string[] Restrict to these plugin ids.
---@param opts? { confirm?: boolean, offline?: boolean, force?: boolean, target?: "lockfile", force_pin?: boolean }
---@return table report
function M.update(names, opts)
	if type(names) == "table" and opts == nil then
		-- update(opts) convenience: a table without an array part is options.
		if #names == 0 then
			opts, names = names, nil
		end
	end
	local state = require_setup("update")
	local o = install_opts(vim.tbl_extend("force", state.opts, opts or {}), state.pack_dir, state.lock_path)
	return require("yap.installer").update(state.compiled, names, o)
end

--- Remove yap-managed installations that are no longer declared. Directories not recorded in yap's own lockfile are
--- never eligible, so another package manager's tree is untouched even under a shared pack root.
---@return table report
function M.clean()
	local state = require_setup("clean")
	return require("yap.installer").clean(state.compiled, M._install_opts)
end

--- Structured installation state. No network and no fetch: only filesystem metadata and local git HEADs.
---@return table
function M.status()
	local state = require_setup("status")
	return require("yap.installer").status(state.compiled, M._install_opts)
end

--- Re-run the last setup (specs and options) to refresh triggers. Loaded plugins stay loaded; a spec removed here is not
--- unloaded. Mostly useful after changing specs in a development loop.
---@param specs? any
---@return table?
function M.reload(specs)
	if not last and not specs then
		require("yap.internal.diag").warn("reload: no setup has run yet")
		return nil
	end
	if specs then
		return M.setup(specs, last and last.opts or nil)
	end
	return M.setup(last.specs, last.opts)
end

return M
