--- Optional commands. The Lua API is the real interface (design.md); these are thin, discoverable shells around it.
--- Nothing registers them implicitly; call `require("yap.extras").setup()` (default `use_command = true`),
--- which runs `M.register()` below.
local M = {}

---@param candidates string[]
---@param prefix string
---@return string[]
local function filter_prefix(candidates, prefix)
	local out = {}
	for _, candidate in ipairs(candidates) do
		if candidate:sub(1, #prefix) == prefix then
			out[#out + 1] = candidate
		end
	end
	return out
end

---@return string[]
local function plugin_ids()
	local compiled = require("yap").get_compiled()
	if not compiled then
		return {}
	end
	local ids = {}
	for id in pairs(compiled.registry) do
		ids[#ids + 1] = id
	end
	table.sort(ids)
	return ids
end

---@param arglead string
---@return string[]
function M.complete_update(arglead)
	return filter_prefix(plugin_ids(), arglead)
end

---@param self_info table
---@return string
local function format_self_update(self_info)
	local state = self_info.state or "unknown"
	local details = {}
	if self_info.old and self_info.new then
		details[#details + 1] = ("%s..%s"):format(tostring(self_info.old):sub(1, 8), tostring(self_info.new):sub(1, 8))
	else
		if self_info.rev then
			details[#details + 1] = ("head %s"):format(tostring(self_info.rev):sub(1, 8))
		end
		if self_info.remote_rev then
			details[#details + 1] = ("remote %s"):format(tostring(self_info.remote_rev):sub(1, 8))
		end
	end
	local line = ("yap self-update: %s"):format(state)
	if #details > 0 then
		line = line .. " (" .. table.concat(details, ", ") .. ")"
	end
	local err = self_info.err or self_info.reason or self_info.error
	if state == "updated" then
		line = line .. "; restart Neovim to apply"
	elseif err and (state == "failed" or state == "error" or state:match("^skipped%-")) then
		line = line .. ": " .. tostring(err)
	end
	return line
end

---@param state string
---@return boolean
local function self_update_failed(state)
	return state == "failed" or state == "error" or state == "skipped-error" or state == "skipped-failed"
end

---@param report table
---@param level integer
local function notify_report(report, level)
	local lines = {}
	if report.cancelled then
		lines[#lines + 1] = "cancelled"
	else
		if report.installed and #report.installed > 0 then
			lines[#lines + 1] = ("installed %d: %s"):format(#report.installed, table.concat(report.installed, ", "))
		end
		if report.repaired and #report.repaired > 0 then
			lines[#lines + 1] = ("repaired lock metadata for %d plugin(s)"):format(#report.repaired)
		end
		if report.removed and #report.removed > 0 then
			lines[#lines + 1] = ("removed %d: %s"):format(#report.removed, table.concat(report.removed, ", "))
		end
		if report.would_remove and #report.would_remove > 0 then
			lines[#lines + 1] = ("would remove %d: %s"):format(#report.would_remove, table.concat(report.would_remove, ", "))
		end
		if report.updated and #report.updated > 0 then
			local changed = {}
			for _, item in ipairs(report.updated) do
				changed[#changed + 1] = ("%s %s"):format(item.id, item.label or (item.rev or ""):sub(1, 8))
			end
			lines[#lines + 1] = ("updated %d: %s"):format(#report.updated, table.concat(changed, ", "))
		end
		if report.unchanged and #report.unchanged > 0 then
			lines[#lines + 1] = ("up to date: %d"):format(#report.unchanged)
		end
	end
	if report.self then
		local state = report.self.state or "unknown"
		-- A cancelled update already reports "cancelled"; avoid repeating it for yap itself.
		if not (report.cancelled and state == "cancelled") then
			lines[#lines + 1] = format_self_update(report.self)
		end
		if self_update_failed(state) then
			level = vim.log.levels.WARN
		end
	end
	for _, failure in ipairs(report.failed or {}) do
		lines[#lines + 1] = ("failed %s: %s"):format(failure.id, failure.err)
		level = vim.log.levels.WARN
	end
	if #lines == 0 then
		lines[1] = report.dry_run and "dry run: nothing to remove" or "nothing to do"
	end
	vim.notify("yap: " .. table.concat(lines, "\n"), level)
end

---@param status table
local function notify_status(status)
	local lines = {}
	for _, plugin in ipairs(status.plugins or {}) do
		local rev = plugin.rev and plugin.rev:sub(1, 8) or "-"
		local locked = plugin.locked_rev and plugin.locked_rev:sub(1, 8) or "-"
		local detail = plugin.error and (" — error: " .. tostring(plugin.error)) or ""
		lines[#lines + 1] = ("%-24s %-8s %s (head %s, lock %s) %s%s"):format(
			plugin.id,
			plugin.kind,
			plugin.state,
			rev,
			locked,
			plugin.dir or "",
			detail
		)
	end
	for _, item in ipairs(status.stale or {}) do
		lines[#lines + 1] = ("%-24s %-8s stale (not declared)"):format(item.id, "lock")
	end
	local warnings = status.warnings or {}
	for _, warning in ipairs(warnings) do
		local line = ("warning [%s]"):format(tostring(warning.kind or "warning"))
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
		lines[#lines + 1] = line
	end
	local self_info = status.self
	if self_info then
		local extra = ""
		if self_info.rev or self_info.remote_rev then
			extra = (" (head %s, remote %s)"):format(
				self_info.rev and self_info.rev:sub(1, 8) or "-",
				self_info.remote_rev and self_info.remote_rev:sub(1, 8) or "-"
			)
		end
		if self_info.error then
			extra = extra .. (" — error: %s"):format(tostring(self_info.error))
		end
		if self_info.state == "behind" then
			extra = extra .. " — run :YapUpdate"
		end
		lines[#lines + 1] = ("%-24s %-8s %s%s"):format("yap (itself)", "self", self_info.state, extra)
	end
	local summary = status.summary or {}
	local errors = summary.errors or #(status.errors or {})
	local unmanaged = summary.unmanaged or #(status.unmanaged or {})
	local summary_line = ("total %d, installed %d, missing %d, mismatch %d, stale %d, errors %d"):format(
		summary.total or 0,
		summary.installed or 0,
		summary.missing or 0,
		summary.mismatch or 0,
		summary.stale or 0,
		errors
	)
	if unmanaged > 0 then
		summary_line = summary_line .. (", unmanaged %d"):format(unmanaged)
	end
	local warning_count = summary.warnings or #warnings
	if warning_count > 0 then
		summary_line = summary_line .. (", warnings %d"):format(warning_count)
	end
	lines[#lines + 1] = summary_line
	vim.notify("yap status\n" .. table.concat(lines, "\n"), vim.log.levels.INFO)
end

---@param api table
---@param cmd table
local function run_status(api, _)
	notify_status(api.status())
end

---@param api table
---@param cmd table
local function run_sync(api, cmd)
	notify_report(api.sync({ confirm = not cmd.bang, force = cmd.bang }), vim.log.levels.INFO)
end

---@param api table
---@param cmd table
local function run_update(api, cmd)
	local names = cmd.fargs or {}
	notify_report(
		api.update(#names > 0 and names or nil, {
			confirm = not cmd.bang,
			force = cmd.bang,
		}),
		vim.log.levels.INFO
	)
end

---@param api table
---@param cmd table
local function run_clean(api, cmd)
	notify_report(api.clean({ dry_run = not cmd.bang }), vim.log.levels.INFO)
end

---@param api table
---@param cmd table
local function run_reload(api, _)
	local report = api.reload()
	if report then
		vim.notify("yap: reloaded the plan", vim.log.levels.INFO)
	end
end

local COMMANDS = {
	YapStatus = {
		nargs = 0,
		bang = false,
		desc = "yap: print package status",
		run = run_status,
	},
	YapSync = {
		nargs = 0,
		bang = true,
		desc = "yap: install missing plugins (bang skips confirmation)",
		run = run_sync,
	},
	YapUpdate = {
		nargs = "*",
		bang = true,
		desc = "yap: update plugins (bang skips confirmation)",
		complete = function(arglead, _, _)
			return M.complete_update(arglead)
		end,
		run = run_update,
	},
	YapClean = {
		nargs = 0,
		bang = true,
		desc = "yap: preview undeclared managed plugins (bang removes them)",
		run = run_clean,
	},
	YapReload = {
		nargs = 0,
		bang = false,
		desc = "yap: rebuild the load plan from the last setup()",
		run = run_reload,
	},
}

--- Run one registered command by name. Exposed so tests and user wrappers can dispatch without registering commands.
---@param name string
---@param api? table
---@param cmd? table
function M.run(name, api, cmd)
	local def = COMMANDS[name]
	if not def then
		error(("unknown yap command %q"):format(tostring(name)), 0)
	end
	cmd = cmd or {}
	local ok, err = pcall(def.run, api or require("yap"), cmd)
	if not ok then
		vim.notify("yap: " .. tostring(err), vim.log.levels.ERROR)
	end
end

--- Register the `:YapStatus`, `:YapSync`, `:YapUpdate`, `:YapClean` and `:YapReload` user commands. Idempotent.
---@param api? table The public `yap` module; defaults to requiring it at invocation time (no require cycle).
function M.register(api)
	for name, def in pairs(COMMANDS) do
		if vim.fn.exists(":" .. name) == 0 then
			vim.api.nvim_create_user_command(name, function(cmd)
				M.run(name, api, cmd)
			end, {
				nargs = def.nargs,
				bang = def.bang,
				complete = def.complete,
				desc = def.desc,
			})
		end
	end
end

return M
