--- `:checkhealth yap` integration. Read-only and offline: it reuses `yap.status()` and renders the same diagnostics in
--- Neovim's standard health report. This module is only loaded when the health check runs, never during startup.
local uv = vim.uv

local M = {}

---@param rev any
---@return string
local function short_rev(rev)
	if type(rev) ~= "string" or rev == "" then
		return "-"
	end
	return rev:sub(1, 8)
end

---@param plugin table
---@return string
local function plugin_line(plugin)
	local line = ("%s (%s): %s"):format(
		tostring(plugin.id),
		tostring(plugin.kind or "plugin"),
		tostring(plugin.state or "unknown")
	)
	if plugin.error then
		line = line .. " — " .. tostring(plugin.error)
	end
	if plugin.dir then
		line = line .. " (" .. tostring(plugin.dir) .. ")"
	end
	return line
end

---@param warning table
---@return string
local function warning_line(warning)
	local line = ("[%s]"):format(tostring(warning.kind or "warning"))
	local subject = warning.id or warning.path
	if subject then
		line = line .. " " .. tostring(subject)
	end
	if warning.message then
		line = line .. ": " .. tostring(warning.message)
	end
	if warning.id and warning.path then
		line = line .. " (" .. tostring(warning.path) .. ")"
	end
	return line
end

---@param kind string?
---@return string[]?
local function warning_advice(kind)
	if kind == "manifest-missing" then
		return { "Run :YapSync (or require('yap').sync()) to rebuild the manifest." }
	elseif kind == "temp-leftover" or kind == "backup-leftover" then
		return { "Run :YapSync or :YapUpdate to clean up abandoned temporary/backup directories." }
	end
	return nil
end

---@param health table
---@param status table
local function report_plugins(health, status)
	local plugins = status.plugins or {}
	local summary = status.summary or {}
	local total = summary.total or #plugins
	local installed = summary.installed or 0
	local missing = summary.missing or #(status.missing or {})
	local mismatch = summary.mismatch or #(status.mismatch or {})
	local errors = summary.errors or #(status.errors or {})
	local stale = summary.stale or #(status.stale or {})
	local unmanaged = summary.unmanaged or #(status.unmanaged or {})
	local problem_count = 0

	for _, plugin in ipairs(plugins) do
		local state = plugin.state
		if state == "error" then
			problem_count = problem_count + 1
			health.error(plugin_line(plugin), {
				"Inspect the checkout; move or repair it before re-running :YapSync.",
			})
		elseif state == "missing" then
			problem_count = problem_count + 1
			local advice = plugin.kind == "local" and "Restore the local plugin directory or remove its spec."
				or "Run :YapSync (or require('yap').sync()) to install missing plugins."
			health.warn(plugin_line(plugin), { advice })
		elseif state == "mismatch" then
			problem_count = problem_count + 1
			health.warn(plugin_line(plugin), {
				"Run :YapSync for changed sources, or :YapUpdate to advance checkouts and update the lockfile.",
			})
		elseif state == "unmanaged" or state == "unlocked" then
			problem_count = problem_count + 1
			health.warn(plugin_line(plugin), { "Run :YapSync to adopt and lock the checkout." })
		elseif state ~= "ok" and state ~= "local" then
			problem_count = problem_count + 1
			health.warn(plugin_line(plugin))
		end
	end

	if problem_count == 0 then
		if total == 0 then
			health.ok("no plugins declared")
		else
			health.ok(("all %d declared plugin(s) are installed and consistent"):format(total))
		end
		return
	end

	local parts = {
		("%d declared"):format(total),
		("%d installed"):format(installed),
		("%d missing"):format(missing),
		("%d mismatch"):format(mismatch),
	}
	if unmanaged > 0 then
		parts[#parts + 1] = ("%d unmanaged"):format(unmanaged)
	end
	if errors > 0 then
		parts[#parts + 1] = ("%d errors"):format(errors)
	end
	if stale > 0 then
		parts[#parts + 1] = ("%d stale lock entries"):format(stale)
	end
	health.info("plugins: " .. table.concat(parts, ", "))
end

---@param health table
---@param status table
local function report_stale(health, status)
	for _, item in ipairs(status.stale or {}) do
		local line = ("stale lock entry: %s"):format(tostring(item.id))
		local details = {}
		if item.src then
			details[#details + 1] = "source " .. tostring(item.src)
		end
		if item.rev then
			details[#details + 1] = "rev " .. short_rev(item.rev)
		end
		if #details > 0 then
			line = line .. " (" .. table.concat(details, ", ") .. ")"
		end
		health.warn(line, {
			"Run :YapClean to preview removal, then :YapClean! (or clean()) to delete undeclared checkouts and lock entries.",
		})
	end
end

---@param health table
---@param status table
local function report_warnings(health, status)
	local warnings = status.warnings or {}
	if #warnings == 0 then
		health.ok("manifest and package directories are healthy")
		return
	end
	for _, warning in ipairs(warnings) do
		local advice = warning_advice(warning.kind)
		if advice then
			health.warn(warning_line(warning), advice)
		else
			health.warn(warning_line(warning))
		end
	end
end

---@param health table
---@param self_info table?
local function report_self(health, self_info)
	if self_info == nil then
		health.info("yap self-update: not detected (not a git checkout or self tracking disabled)")
		return
	end
	local state = tostring(self_info.state or "unknown")
	local details = {}
	if self_info.branch then
		details[#details + 1] = "branch " .. tostring(self_info.branch)
	end
	if self_info.rev then
		details[#details + 1] = "head " .. short_rev(self_info.rev)
	end
	if self_info.remote_rev then
		details[#details + 1] = "remote " .. short_rev(self_info.remote_rev)
	end
	local line = ("yap self-update: %s"):format(state)
	if #details > 0 then
		line = line .. " (" .. table.concat(details, ", ") .. ")"
	end
	if self_info.error then
		line = line .. " — " .. tostring(self_info.error)
	end
	if state == "up-to-date" then
		health.ok(line)
	elseif state == "behind" then
		health.warn(line, {
			"Self-update is opt-in: set self = true in setup() and run :YapUpdate, or call require('yap').update(nil, { self = true }).",
		})
	elseif state == "error" then
		health.error(line)
	else
		health.info(line)
	end
end

--- `:checkhealth yap` entry point. `api` is injectable for tests; normal calls use the public `yap` module.
---@param api? table
function M.check(api)
	local health = vim.health
	health.start("yap")
	if api == nil then
		local ok, loaded = pcall(require, "yap")
		if not ok then
			health.error("could not load yap: " .. tostring(loaded))
			return
		end
		api = loaded
	end
	local ok_compiled, compiled = pcall(api.get_compiled)
	if not ok_compiled then
		health.error("yap.get_compiled() failed: " .. tostring(compiled))
		return
	end
	if not compiled then
		health.warn("yap.setup() has not been called in this Neovim process", {
			"Call require('yap').setup({ ... }) before checking or using yap.",
		})
		return
	end
	local ok_status, status = pcall(api.status)
	if not ok_status then
		health.error("yap.status() failed: " .. tostring(status), {
			"Fix or restore the lockfile or package root before running yap operations.",
		})
		return
	end

	local total = (status.summary or {}).total or #(status.plugins or {})
	health.ok(("yap.setup() has been called (%d declared plugin(s))"):format(total))
	if status.pack_dir then
		health.info("package root: " .. tostring(status.pack_dir))
	end
	if status.lock_path then
		local present = uv.fs_stat(status.lock_path) ~= nil
		health.info(("lockfile: %s (%s)"):format(tostring(status.lock_path), present and "present" or "not created yet"))
	end
	report_plugins(health, status)
	report_stale(health, status)
	report_warnings(health, status)
	report_self(health, status.self)
end

return M
