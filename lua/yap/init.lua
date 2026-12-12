--- yap: a small declarative layer over Neovim's native package mechanism.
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
---@field pack_dir? string Package root; defaults to stdpath('data')/site/pack/yap
---@field lock_path? string Lockfile; defaults to stdpath('config')/yap-lock.json
---@field confirm? boolean Ask before replacing installations (needs a UI)
---@field offline? boolean Never touch the network
---@field force? boolean Update even when the resolved revision is unchanged
---@field commands? boolean Register the optional :Yap command (default true)
---@field dev_root? string
---@field dev? { path?: string, patterns?: string[], fallback?: boolean }
---@field known_differences? boolean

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
	return (opts and opts.pack_dir) or vim.fs.joinpath(vim.fn.stdpath("data"), "site", "pack", "yap")
end

---@param opts? YapSetupOpts
---@return string
local function resolve_lock_path(opts)
	return (opts and opts.lock_path) or vim.fs.joinpath(vim.fn.stdpath("config"), "yap-lock.json")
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

--- A package manager's own pack root must be reachable by `:packadd`, which searches `pack/*/opt/<name>` across
--- 'packpath'. The default root already sits under stdpath('data')/site, but a custom `pack_dir` does not; add its
--- `site` directory before the startup package scan. Duplicate-free so a reload cannot grow 'packpath'.
---@param pack_dir string
---@return boolean added
local function ensure_packpath(pack_dir)
	local site = vim.fs.dirname(vim.fs.dirname(pack_dir))
	if vim.fs.basename(vim.fs.dirname(pack_dir)) ~= "pack" then
		-- Unusual layout: adding the wrong directory would make every `:packadd` miss. Let the explicit error surface
		-- instead of mutating 'packpath' with a guess.
		return false
	end
	if not vim.tbl_contains(vim.opt.packpath:get(), site) then
		vim.opt.packpath:prepend(site)
		return true
	end
	return false
end

--- Attach the exact desired install path to every managed entry. The planner needs it for `cond`/`init` plugin views
--- and for activation; keeping it on the entry avoids recomputing the layout in three modules.
---@param compiled table
---@param pack_dir string
local function annotate(compiled, pack_dir)
	for _, entry in pairs(compiled.registry) do
		if not entry.local_plugin and entry.pkg then
			entry.install_dir = vim.fs.joinpath(pack_dir, entry.pack_kind, entry.pkg)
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
--- network. Eager `start` packages are only placed on 'runtimepath' here; Neovim sources their files and yap runs the
--- declared `init`/`config` at VimEnter, after those files exist.
---@param specs any
---@param opts? YapSetupOpts
---@return table compiled
function M.setup(specs, opts)
	opts = opts or {}
	if type(opts) ~= "table" then
		error("yap.setup: opts must be a table", 3)
	end
	local pack_dir = resolve_pack_dir(opts)
	local lock_path = resolve_lock_path(opts)
	local added_packpath = ensure_packpath(pack_dir)
	-- If user ran `:packloadall` before setup() and setup() added a new packpath, Neovim's load_plugins() will not
	-- re-run pack_load_all() automatically; let the planner activate start/ packages via `:packadd!` in that case.
	local packloadall_ran = added_packpath
		and vim.v.vim_did_init == 0
		and vim.o.runtimepath:find("/pack/", 1, true) ~= nil
	local compiled = M.compile(specs, opts)
	annotate(compiled, pack_dir)

	-- Resolve enabled/cond once, before anything can load or install. The plan reuses the verdicts, so a hook is never
	-- evaluated twice with different filesystem state in one session.
	local enabled_ok, cond_ok = plan_lib.resolve_verdicts(compiled.registry, pack_dir)
	-- Installation uses the same verdicts as loading: a disabled plugin is not fetched, and its existing install is
	-- left alone (clean only removes plugins that are no longer declared at all).
	compiled.enabled_ok = enabled_ok
	compiled.cond_ok = cond_ok
	local loader = require("yap.internal.loader").shared()
	local plan_fn = plan_lib.build_plan(compiled, {
		pack_dir = pack_dir,
		loader = loader,
		enabled_ok = enabled_ok,
		cond_ok = cond_ok,
		packloadall_ran = packloadall_ran,
	})
	local ok, err = pcall(plan_fn)
	if not ok then
		error("yap.setup: could not build the load plan: " .. tostring(err), 0)
	end

	last = {
		specs = specs,
		opts = opts,
		compiled = compiled,
		pack_dir = pack_dir,
		lock_path = lock_path,
	}
	M._install_opts = install_opts(opts, pack_dir, lock_path)

	if opts.commands ~= false then
		vim.api.nvim_create_user_command("Yap", function(cmd)
			require("yap.commands").dispatch(M, cmd)
		end, {
			nargs = "*",
			bang = true,
			complete = function(arglead, cmdline)
				return require("yap.commands").complete(arglead, cmdline)
			end,
			desc = "yap: native package manager (status/sync/update/clean/reload)",
		})
	end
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
