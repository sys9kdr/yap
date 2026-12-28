--- Experimental opt-in startup sourcing takeover (`setup({ startup_takeover = true })`).
---
--- Loaded lazily only when that option is enabled, so the default startup require graph and parse cost stay
--- unchanged. The planner owns activation, rtp bookkeeping, hooks and trigger routes; this module implements the
--- per-plugin sourcing sequence: plugin/ -> ftdetect/ -> config -> after/plugin/ (the same phase order as lazy.nvim's
--- Loader.packadd + Loader.config, and as Neovim's :packadd before its deferred after/plugin pass).
local M = {}

local function warn_missing(id, entry)
	if not entry.silent then
		require("yap.internal.diag").warn(("plugin %s is not installed; run require('yap').sync()"):format(id))
	end
end

--- Load one plugin fully in per-plugin order. `ctx` is built by yap.plan and exposes its local helpers so this
--- module does not duplicate activation, manifest, special-path or hook logic.
---@param id string
---@param entry YapEntry
---@param rec YapLoadRecord
---@param start number?
---@param ctx table
---@return boolean ok
function M.load(id, entry, rec, start, ctx)
	local plugin_dir
	if entry.dir then
		local st = vim.uv.fs_stat(entry.dir)
		if not st or st.type ~= "directory" then
			warn_missing(id, entry)
			rec.failed = true
			return false
		end
		plugin_dir = entry.dir
	else
		plugin_dir = ctx.find_dir(entry)
	end
	if not plugin_dir then
		warn_missing(id, entry)
		rec.failed = true
		return false
	end
	rec.activated = true

	-- Managed packages keep native package semantics through `:packadd!` (adds the package dir and its after/
	-- sibling to 'runtimepath' without sourcing plugin/ files). Local checkouts and literal special-character paths
	-- use direct escaped runtimepath edits so they never resolve a stale package by basename.
	if not entry.dir and entry.pkg and ctx.native_packadd(entry, plugin_dir) then
		ctx.packadd_bang(rec, entry.pkg, plugin_dir)
		if not ctx.in_rtp(plugin_dir) then
			ctx.prepend_rtp(rec, plugin_dir)
		end
	else
		ctx.prepend_rtp(rec, plugin_dir)
	end
	ctx.reset_rtp_index()

	-- lazy.nvim-compatible per-plugin order: plugin/, ftdetect/, config, then after/plugin/.
	ctx.source_glob(plugin_dir, "/plugin", "/plugin/**/*.{lua,vim}")
	ctx.source_ftdetect(plugin_dir)
	ctx.run_hooks(id, entry, start, plugin_dir)
	ctx.source_after(plugin_dir, id)
	rec.sourced = true
	return rec.hooks == true
end

return M
