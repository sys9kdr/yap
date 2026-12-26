--- Cold-path helpers for the runtime planner: ftdetect pre-sourcing, colorscheme existence checks and start-package
--- scanning. Kept out of `yap.plan` so ordinary startup does not parse or create closures for paths that only run when
--- a lazy ftdetect/colorscheme trigger fires or a managed eager start package needs a scan.
local M = {}

--- Source a plugin's ftdetect files so a lazy `ft` trigger can see filetypes the plugin itself defines. Mirrors
--- lazy.nvim's handler setup: ftdetect scripts run in the `filetypedetect` augroup. Native `:packadd` runs them again
--- when the plugin activates, so detection scripts must tolerate a second execution (most use vim.filetype.add or
--- idempotent autocmds; yap does not claim exactly-once execution of plugin scripts).
---@param dir string
---@param sourced table<string, boolean>
function M.source_ftdetect(dir, sourced)
	local path = require("yap.internal.path")
	local files = vim.fn.glob(path.glob_escape(dir) .. "/ftdetect/**/*.{lua,vim}", true, true)
	if #files == 0 then
		return
	end
	sourced[dir] = true
	table.sort(files)
	pcall(vim.cmd, "augroup filetypedetect")
	for _, file in ipairs(files) do
		path.safe_source(file)
	end
	pcall(vim.cmd, "augroup END")
end

--- True when an active 'runtimepath' entry provides `name` as `colors/<name>.{vim,lua}`. Equivalent to the
--- direct-name part of `getcompletion("", "color")` (which scans the same runtime dirs and returns basenames only)
--- without the Vimscript completion machinery: ~20us vs ~400us per ColorSchemePre invocation.
---@param name string
---@return boolean
function M.active_color_exists(name)
	-- nvim_list_runtime_paths includes active pack/*/start directories even before packloadall adds them to the
	-- 'runtimepath' option, so an installed start package's colorscheme wins over a lazy duplicate during init.lua.
	local uv = vim.uv
	local paths = vim.api.nvim_list_runtime_paths()
	local suffix = "/colors/" .. name
	for i = 1, #paths do
		local dir = paths[i]
		if dir == "" then
			dir = "."
		end
		if uv.fs_stat(dir .. suffix .. ".vim") or uv.fs_stat(dir .. suffix .. ".lua") then
			return true
		end
	end
	return false
end

---@param dir string
---@return table<string, boolean>
function M.scan_dir_names(dir)
	local uv = vim.uv
	local set = {}
	local handle = uv.fs_scandir(dir)
	if not handle then
		return set
	end
	while true do
		local name, t = uv.fs_scandir_next(handle)
		if not name then
			break
		end
		local generated_temp = name:match("^.+%.yap%-tmp%-%d+%-%d+$") or name:match("^.+%.yap%-old%-%d+%-%d+$")
		if (t == "directory" or t == "link" or t == nil) and not generated_temp then
			set[name] = true
		end
	end
	return set
end

return M
