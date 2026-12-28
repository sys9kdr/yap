--- Startup command bridge: a command typed before its plugin defined it. Required on first CmdUndefined hit during
--- startup, never at plan build (cold code).
---
--- During startup load_plugin uses `:packadd!`, which adds rtp but does not source plugin/ (Neovim's own startup phases
--- do, exactly once); a full `:packadd` would source plugin/ twice. So the retried command may still be undefined. This
--- proxy records the invocation and replays it at VimEnter, after the startup plugin phase, by which point the plugin's
--- `:command!` has usually replaced the proxy. Post-startup routes stay stateless.
local M = {}

local PROXY_DESC = "yap: defer command until VimEnter"

-- Per-plan tracking keyed by the plan's `startup_cmd_calls` table. Weak keys let an abandoned plan's state be
-- collected without keeping the calls table alive; values only hold autocmd ids and command names, never calls.
local tracked = setmetatable({}, { __mode = "k" })

---@param calls table<string, string[]>
---@return { autocmds: integer[], commands: table<string, boolean> }
local function state_for(calls)
	local state = tracked[calls]
	if not state then
		state = { autocmds = {}, commands = {} }
		tracked[calls] = state
	end
	return state
end

--- A user command's `desc`. Up to 0.12 `nvim_get_commands` reports it as `definition`; newer nightlies moved it to its
--- own `desc` field (`definition` becomes ""). Accept both so sentinel detection is version-independent.
---@param def table?
---@return string?
function M.command_desc(def)
	if not def then
		return nil
	end
	if def.desc and def.desc ~= "" then
		return def.desc
	end
	return def.definition
end

---@param calls table<string, string[]> per-plan replay queue
---@param cmd string
function M.defer(calls, cmd)
	local state = state_for(calls)
	local first = calls[cmd] == nil
	if first then
		calls[cmd] = {}
	end
	local current = vim.api.nvim_get_commands({ builtin = false })[cmd]
	if current and M.command_desc(current) ~= PROXY_DESC then
		-- The real command already exists; there is nothing to proxy.
		return
	end
	if not current then
		local function proxy(command)
			local queued = calls[cmd]
			if queued then
				local range = ""
				if command.range == 2 then
					range = ("%d,%d"):format(command.line1, command.line2)
				elseif command.range == 1 then
					range = tostring(command.line1)
				end
				local modifiers = command.mods ~= "" and (command.mods .. " ") or ""
				local args = command.args ~= "" and (" " .. command.args) or ""
				table.insert(queued, modifiers .. range .. cmd .. (command.bang and "!" or "") .. args)
			end
			-- Remove the proxy as soon as the invocation is captured. Plugin files sourced later must see the
			-- command as undefined so `exists(':Cmd') == 0` guards and `:command` without `!` work; the captured
			-- call replays at VimEnter. A later invocation before plugin files are sourced re-creates the proxy.
			local def = vim.api.nvim_get_commands({ builtin = false })[cmd]
			if M.command_desc(def) == PROXY_DESC then
				pcall(vim.api.nvim_del_user_command, cmd)
			end
		end
		local ok, err = pcall(vim.api.nvim_create_user_command, cmd, proxy, {
			nargs = "*",
			bang = true,
			range = true,
			bar = true,
			desc = PROXY_DESC,
		})
		if ok then
			state.commands[cmd] = true
		else
			require("yap.internal.diag").warn(("command '%s' could not be deferred: %s"):format(cmd, tostring(err)))
		end
	end
	if first then
		local autocmd_id = vim.api.nvim_create_autocmd("VimEnter", {
			once = true,
			callback = function()
				local queued = calls[cmd]
				calls[cmd] = nil
				-- Remove a leftover proxy (e.g. created but never invoked) before replaying, or the replay
				-- re-queues itself forever and masks the real "not an editor command" error.
				local def = vim.api.nvim_get_commands({ builtin = false })[cmd]
				if M.command_desc(def) == PROXY_DESC then
					pcall(vim.api.nvim_del_user_command, cmd)
				end
				for _, call in ipairs(queued or {}) do
					-- LuaLS sees `vim.cmd` as a callable table, not a function.
					---@diagnostic disable-next-line: param-type-mismatch
					local ok, err = pcall(vim.cmd, call)
					if not ok then
						require("yap.internal.diag").warn(("deferred command failed: %s"):format(tostring(err)))
					end
				end
			end,
		})
		state.autocmds[#state.autocmds + 1] = autocmd_id
	end
end

--- Undo deferred resources created by a failed plan's `calls` table: delete its tracked VimEnter autocmds, remove
--- proxy commands still owned by yap (a plugin/user command that replaced a proxy is preserved), and clear the calls
--- table. State is per `calls` table, so proxies and queued calls belonging to the previously committed plan stay
--- untouched.
---@param calls table<string, string[]>
function M.rollback(calls)
	local state = tracked[calls]
	tracked[calls] = nil
	if state then
		for _, id in ipairs(state.autocmds) do
			pcall(vim.api.nvim_del_autocmd, id)
		end
		local commands = vim.api.nvim_get_commands({ builtin = false })
		for cmd in pairs(state.commands) do
			local def = commands[cmd]
			if def and M.command_desc(def) == PROXY_DESC then
				pcall(vim.api.nvim_del_user_command, cmd)
			end
		end
	end
	for cmd in pairs(calls) do
		calls[cmd] = nil
	end
end

return M
