--- Optional `:Yap` command. The Lua API is the real interface (design.md); this is a thin, discoverable shell around it.
--- Nothing registers the command implicitly; call `require("yap.extras").setup()`, which runs `M.register()` below.
local M = {}

--- Register the `:Yap` user command. Idempotent.
---@param api table? The public `yap` module (resolved at dispatch time if omitted).
function M.register(api)
	if vim.fn.exists(":Yap") ~= 0 then
		return
	end
	vim.api.nvim_create_user_command("Yap", function(cmd)
		require("yap.commands").dispatch(api or require("yap"), cmd)
	end, {
		nargs = "*",
		bang = true,
		complete = function(arglead, cmdline)
			return M.complete(arglead, cmdline)
		end,
		desc = "yap: native package manager (status/sync/update/clean/reload)",
	})
end

local SUBCOMMANDS = { "status", "sync", "update", "clean", "reload" }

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
---@param cmdline string
---@return string[]
function M.complete(arglead, cmdline)
	local args = vim.split(cmdline, "%s+", { trimempty = true })
	-- Strip command modifiers (`silent Yap re`, `vertical Yap update x`): completion is anchored
	-- at the Yap token, not at the start of the command line.
	local at
	for i, arg in ipairs(args) do
		if arg == "Yap" or arg == "Yap!" then
			at = i
			break
		end
	end
	if not at then
		return {}
	end
	local rest = {}
	for i = at + 1, #args do
		rest[#rest + 1] = args[i]
	end
	local trailing = cmdline:match("%s$") ~= nil
	if #rest < 1 or (not trailing and #rest == 1) then
		return filter_prefix(SUBCOMMANDS, arglead)
	end
	if rest[1] == "update" then
		return filter_prefix(plugin_ids(), arglead)
	end
	return {}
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
	for _, failure in ipairs(report.failed or {}) do
		lines[#lines + 1] = ("failed %s: %s"):format(failure.id, failure.err)
		level = vim.log.levels.WARN
	end
	if #lines == 0 then
		lines[1] = "nothing to do"
	end
	vim.notify("yap: " .. table.concat(lines, "\n"), level)
end

---@param status table
local function notify_status(status)
	local lines = {}
	for _, plugin in ipairs(status.plugins or {}) do
		local rev = plugin.rev and plugin.rev:sub(1, 8) or "-"
		local locked = plugin.locked_rev and plugin.locked_rev:sub(1, 8) or "-"
		lines[#lines + 1] = ("%-24s %-8s %s (head %s, lock %s) %s"):format(
			plugin.id,
			plugin.kind,
			plugin.state,
			rev,
			locked,
			plugin.dir or ""
		)
	end
	for _, item in ipairs(status.stale or {}) do
		lines[#lines + 1] = ("%-24s %-8s stale (not declared)"):format(item.id, "lock")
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
		if self_info.state == "behind" then
			extra = extra .. " — run :Yap update"
		end
		lines[#lines + 1] = ("%-24s %-8s %s%s"):format("yap (itself)", "self", self_info.state, extra)
	end
	local summary = status.summary or {}
	lines[#lines + 1] = ("total %d, installed %d, missing %d, mismatch %d, stale %d"):format(
		summary.total or 0,
		summary.installed or 0,
		summary.missing or 0,
		summary.mismatch or 0,
		summary.stale or 0
	)
	vim.notify("yap status\n" .. table.concat(lines, "\n"), vim.log.levels.INFO)
end

---@param api table
---@param cmd table
function M.dispatch(api, cmd)
	local function run(fn, ...)
		local ok, err = pcall(fn, ...)
		if not ok then
			vim.notify("yap: " .. tostring(err), vim.log.levels.ERROR)
		end
	end

	local sub = cmd.fargs[1]
	if sub == nil then
		vim.notify("yap: expected one of: " .. table.concat(SUBCOMMANDS, " "), vim.log.levels.WARN)
		return
	end
	if sub == "status" then
		run(function()
			notify_status(api.status())
		end)
	elseif sub == "sync" then
		run(function()
			local report = api.sync({ confirm = true })
			notify_report(report, vim.log.levels.INFO)
		end)
	elseif sub == "update" then
		run(function()
			local names = vim.list_slice(cmd.fargs, 2)
			local report = api.update(#names > 0 and names or nil, {
				confirm = not cmd.bang,
				force = cmd.bang,
			})
			notify_report(report, vim.log.levels.INFO)
		end)
	elseif sub == "clean" then
		run(function()
			local report = api.clean()
			notify_report(report, vim.log.levels.INFO)
		end)
	elseif sub == "reload" then
		run(function()
			local report = api.reload()
			if report then
				vim.notify("yap: reloaded the plan", vim.log.levels.INFO)
			end
		end)
	else
		vim.notify("yap: unknown subcommand '" .. sub .. "'", vim.log.levels.WARN)
	end
end

return M
