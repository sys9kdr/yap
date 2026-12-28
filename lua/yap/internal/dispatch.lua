--- Trigger-time behavior, required at the first fire rather than at plan build: none of this runs on a startup that
--- never hits a trigger. Everything these bodies need is an explicit argument, so the plan's
--- loader state stays in its closure.
local M = {}

---@param mode string
---@param lhs string
---@param buf? integer
local function del_map(mode, lhs, buf)
	if buf then
		pcall(vim.keymap.del, mode, lhs, { buffer = buf })
	else
		pcall(vim.keymap.del, mode, lhs)
	end
end

-- Re-fire the triggering event after a load so autocmds the plugin registers while loading see it (an ft plugin's
-- FileType handler would otherwise miss the buffer). Guarded against dispatcher re-entry.
local refiring = {}
---@param event string
---@param exec_opts table
function M.refire(event, exec_opts)
	if refiring[event] then
		return
	end
	refiring[event] = true
	exec_opts.modeline = false
	pcall(vim.api.nvim_exec_autocmds, event, exec_opts)
	refiring[event] = nil
end

-- Event dependencies: loading on FileType also replays BufReadPost/BufReadPre, and BufReadPost replays BufReadPre
-- (lazy.nvim/core/handler/event.lua M.triggers). A plugin loaded by FileType may register BufReadPost handlers that
-- must still see the current buffer, even though the real BufReadPost already passed.
local TRIGGERS = {
	FileType = "BufReadPost",
	BufReadPost = "BufReadPre",
}

-- Groups that already handle `event`, captured before the load. lazy.nvim excludes them from the replay so a
-- pre-existing handler does not see the event twice. FileType is exempt: its replay exists to hand the current buffer
-- to freshly loaded ft handlers.
---@param event string
---@return table<string, boolean>
local function snapshot_groups(event)
	local groups = {}
	if event == "FileType" then
		return groups
	end
	for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = event })) do
		if autocmd.group_name then
			groups[autocmd.group_name] = true
		end
	end
	return groups
end

-- Replay for what the load added, one exec per augroup. Ungrouped autocmds are skipped: they cannot be told apart
-- from pre-existing ones (lazy.nvim does the same).
---@param event string
---@param ev table
---@param exclude table<string, boolean>
local function replay_groups(event, ev, exclude)
	local done = {}
	local is_user = event == "User"
	for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = event })) do
		local name = autocmd.group_name
		if name and not exclude[name] and not done[name] then
			done[name] = true
			if is_user then
				M.refire(event, { group = name, pattern = ev.match, data = ev.data })
			else
				M.refire(event, { group = name, buffer = ev.buf, data = ev.data })
			end
		end
	end
end

-- Replay state for `event` and its dependencies, captured before the load: root first (BufReadPre), then the
-- triggering event. Only the triggering event gets the event data, matching lazy.nvim's get_state.
---@param event string
---@param ev table
---@return table[]
local function snapshot_chain(event, ev)
	local chain = {}
	local cursor = event
	while cursor do
		table.insert(chain, 1, cursor)
		cursor = TRIGGERS[cursor]
	end
	local state = {}
	for i, name in ipairs(chain) do
		state[i] = {
			event = name,
			exclude = name ~= "FileType" and snapshot_groups(name) or nil,
			buf = ev.buf,
			match = ev.match,
			data = name == event and ev.data or nil,
		}
	end
	return state
end

---@param state table[]
local function replay_state(state)
	for _, s in ipairs(state) do
		if s.event == "FileType" then
			M.refire("FileType", { buffer = s.buf, data = s.data })
		else
			-- User goes through replay_groups too: refiring it globally would run pre-existing handlers twice and
			-- ignore the snapshot taken before the load (#99).
			replay_groups(s.event, s, s.exclude)
		end
	end
end

--- One bucket of `(event, pattern)` variants; only this event's routes load.
---@param ev table
---@param bucket_routes { event: string, ids: string[] }[]
---@param load fun(id: string): boolean, boolean
---@param defer? fun(fn: fun(), ids: string[])
function M.event(ev, bucket_routes, load, defer)
	local state = snapshot_chain(ev.event, ev)
	local loaded_any = false
	local deferred_any = false
	local replay_ids = {}
	for _, route in ipairs(bucket_routes) do
		if route.event == ev.event then
			for _, id in ipairs(route.ids) do
				local loaded, deferred = load(id)
				if loaded then
					loaded_any = true
					replay_ids[#replay_ids + 1] = id
				end
				if deferred then
					deferred_any = true
					if not loaded then
						replay_ids[#replay_ids + 1] = id
					end
				end
			end
		end
	end
	-- Re-fire only if this dispatch loaded something; the buffer is forwarded so buffer-local handlers see the
	-- original ev.buf. FileType replays globally (lazy.nvim exempts it from augroup exclusion); the rest replay
	-- per fresh augroup so pre-existing handlers stay single-fire. A load deferred to the startup finalizer has not
	-- registered its handlers yet, so its replay waits for that finalizer too.
	local function replay()
		replay_state(state)
	end
	if deferred_any then
		if defer then
			defer(replay, replay_ids)
		else
			replay()
		end
	elseif loaded_any then
		replay()
	end
end

---@param ev table
---@param ids string[]
---@param load fun(id: string): boolean, boolean
---@param defer? fun(fn: fun(), ids: string[])
function M.ft(ev, ids, load, defer)
	local state = snapshot_chain("FileType", ev)
	local loaded_any = false
	local deferred_any = false
	local replay_ids = {}
	for _, id in ipairs(ids) do
		local loaded, deferred = load(id)
		if loaded then
			loaded_any = true
			replay_ids[#replay_ids + 1] = id
		end
		if deferred then
			deferred_any = true
			if not loaded then
				replay_ids[#replay_ids + 1] = id
			end
		end
	end
	-- Re-fire only if something loaded: its handlers missed the natural pass. Otherwise every matching handler
	-- already saw this FileType.
	local function replay()
		replay_state(state)
	end
	if deferred_any then
		if defer then
			defer(replay, replay_ids)
		else
			replay()
		end
	elseif loaded_any then
		replay()
	end
end

---@param ev table
---@param ids string[]
---@param startup_cmd_calls table<string, string[]>
---@param load fun(id: string): boolean
function M.cmd(ev, ids, startup_cmd_calls, load)
	for _, id in ipairs(ids) do
		load(id)
	end
	if vim.v.vim_did_enter == 0 and vim.fn.exists(":" .. ev.match) == 0 then
		-- Cold: the proxy body is parsed only when a startup command was deferred until VimEnter.
		require("yap.internal.cmdproxy").defer(startup_cmd_calls, ev.match)
	end
end

local STUB_DESC = "yap: lazy command trigger"

--- Rebuild the command line a stub invocation replays after the load. Raw `args` (not `fargs`) keeps quoting and `|`
--- verbatim, so the plugin's own command parses exactly what was typed.
---@param cmd string
---@param command table `nvim_create_user_command` callback arg
---@return string
local function replay_line(cmd, command)
	local range = ""
	if command.range == 2 then
		range = ("%d,%d"):format(command.line1, command.line2)
	elseif command.range == 1 then
		range = tostring(command.line1)
	end
	local modifiers = command.mods ~= "" and (command.mods .. " ") or ""
	local args = command.args ~= "" and (" " .. command.args) or ""
	return modifiers .. range .. cmd .. (command.bang and "!" or "") .. args
end

-- Metadata for every yap command stub currently installed in this process. Used to recreate old stubs after a failed
-- plan application that already replaced them (for example when CmdlineEnter fires from an init hook).
local active_cmd_stubs = {}

---@param ids string[]
---@return string[]
local function copy_ids(ids)
	local out = {}
	for i = 1, #ids do
		out[i] = ids[i]
	end
	return out
end

---@param cmd string
---@param ids string[]
---@param startup_cmd_calls table<string, string[]>
---@param load fun(id: string): boolean
---@param silent boolean
---@return boolean ok
---@return any err
---@return table? meta
local function create_cmd_stub(cmd, ids, startup_cmd_calls, load, silent)
	local stub_ids = copy_ids(ids)
	local ok, err = pcall(vim.api.nvim_create_user_command, cmd, function(command)
		-- Delete first: after the load this would remove the plugin's own command instead of the stub.
		pcall(vim.api.nvim_del_user_command, cmd)
		for _, id in ipairs(stub_ids) do
			load(id)
		end
		local line = replay_line(cmd, command)
		if vim.fn.exists(":" .. cmd) == 0 then
			if vim.v.vim_did_enter == 0 then
				-- A cmdline opened before load_plugins() ran: plugin/ is not sourced yet, so replay at VimEnter.
				require("yap.internal.cmdproxy").defer(startup_cmd_calls, cmd)
				vim.cmd(line)
				return
			end
			if not silent then
				require("yap.internal.diag").warn(("command '%s' is not defined by the plugin(s) it loads"):format(cmd))
			end
			return
		end
		vim.cmd(line)
	end, {
		nargs = "*",
		bang = true,
		range = true,
		desc = STUB_DESC,
		complete = function(_, line)
			pcall(vim.api.nvim_del_user_command, cmd)
			for _, id in ipairs(stub_ids) do
				load(id)
			end
			return vim.fn.getcompletion(line, "cmdline")
		end,
	})
	if not ok then
		return false, err
	end
	return true,
		nil,
		{
			cmd = cmd,
			ids = stub_ids,
			startup_cmd_calls = startup_cmd_calls,
			load = load,
			silent = silent,
		}
end

--- Install user command stubs for Tab completion and command dispatch: the names complete, and argument completion
--- loads the plugin and defers to its own `complete` (Neovim never fires `CmdUndefined` while completing).
--- Called on the first CmdlineEnter, so a session that never opens the cmdline registers nothing.
---@param cmds table<string, string[]>
---@param startup_cmd_calls table<string, string[]>
---@param load fun(id: string): boolean
---@param is_silent? fun(id: string): boolean
---@param installed? table<string, boolean>
function M.install_cmd_stubs(cmds, startup_cmd_calls, load, is_silent, installed)
	local function all_silent(ids)
		if not is_silent then
			return false
		end
		for _, id in ipairs(ids) do
			if not is_silent(id) then
				return false
			end
		end
		return true
	end
	local command_desc = require("yap.internal.cmdproxy").command_desc
	local existing_cmds = vim.api.nvim_get_commands({ builtin = false })
	for cmd, ids in pairs(cmds) do
		local existing = existing_cmds[cmd]
		local old_meta
		if existing and command_desc(existing) == STUB_DESC then
			-- Replace a stub left by a previous plan so a reloaded route dispatches through the new plan.
			old_meta = active_cmd_stubs[cmd]
			pcall(vim.api.nvim_del_user_command, cmd)
			existing = nil
		end
		if not existing then
			-- A name Neovim will not accept (lowercase, `-`, `_`) can never be a command either; one bad spec must not
			-- break every other stub, so register them one by one.
			local silent = all_silent(ids)
			local ok, err, meta = create_cmd_stub(cmd, ids, startup_cmd_calls, load, silent)
			if ok then
				active_cmd_stubs[cmd] = meta
				if installed then
					installed[cmd] = true
				end
			else
				active_cmd_stubs[cmd] = nil
				if old_meta then
					local restored =
						create_cmd_stub(old_meta.cmd, old_meta.ids, old_meta.startup_cmd_calls, old_meta.load, old_meta.silent)
					if restored then
						active_cmd_stubs[cmd] = old_meta
					end
				end
				if not silent then
					require("yap.internal.diag").warn(("command '%s' was not registered: %s"):format(cmd, tostring(err)))
				end
			end
		end
	end
end

--- Snapshot currently installed yap command stubs so a failed plan can restore their callbacks.
---@return table<string, table>
function M.snapshot_cmd_stubs()
	local snapshot = {}
	local command_desc = require("yap.internal.cmdproxy").command_desc
	for name, def in pairs(vim.api.nvim_get_commands({ builtin = false })) do
		if command_desc(def) == STUB_DESC then
			local meta = active_cmd_stubs[name]
			if meta then
				snapshot[name] = meta
			end
		end
	end
	return snapshot
end

--- Restore command stubs to a snapshot: remove stubs installed after it and recreate replaced old callbacks. A
--- plugin/user command that took over a name is left alone.
---@param snapshot table<string, table>
function M.restore_cmd_stubs(snapshot)
	local command_desc = require("yap.internal.cmdproxy").command_desc
	local commands = vim.api.nvim_get_commands({ builtin = false })
	for name, def in pairs(commands) do
		if command_desc(def) == STUB_DESC and not snapshot[name] then
			pcall(vim.api.nvim_del_user_command, name)
			active_cmd_stubs[name] = nil
		end
	end
	for name, meta in pairs(snapshot) do
		local def = commands[name]
		if not def or command_desc(def) == STUB_DESC then
			if def then
				pcall(vim.api.nvim_del_user_command, name)
			end
			local ok = create_cmd_stub(meta.cmd, meta.ids, meta.startup_cmd_calls, meta.load, meta.silent)
			if ok then
				active_cmd_stubs[name] = meta
			else
				active_cmd_stubs[name] = nil
			end
		else
			-- A plugin or user command replaced the old stub; do not overwrite it.
			active_cmd_stubs[name] = nil
		end
	end
end

--- Remove a single command stub if it is still ours (a plugin or user command that replaced it survives).
---@param cmd string
function M.remove_cmd_stub(cmd)
	local def = vim.api.nvim_get_commands({ builtin = false })[cmd]
	if def and require("yap.internal.cmdproxy").command_desc(def) == STUB_DESC then
		pcall(vim.api.nvim_del_user_command, cmd)
	end
	active_cmd_stubs[cmd] = nil
end

--- Clear command stubs on rebuild, optionally keeping names installed by the new plan.
---@param keep? table<string, boolean>
function M.clear_cmd_stubs(keep)
	local command_desc = require("yap.internal.cmdproxy").command_desc
	local commands = vim.api.nvim_get_commands({ builtin = false })
	for name, def in pairs(commands) do
		if command_desc(def) == STUB_DESC and not (keep and keep[name]) then
			pcall(vim.api.nvim_del_user_command, name)
			active_cmd_stubs[name] = nil
		end
	end
	for name in pairs(active_cmd_stubs) do
		local def = commands[name]
		if not def or command_desc(def) ~= STUB_DESC then
			active_cmd_stubs[name] = nil
		end
	end
end

---@param load fun(id: string): boolean, boolean
---@param mode string
---@param lhs string
---@param ids string[]
---@param rhs string|fun()|nil
---@param buf? integer
---@param defer? fun(fn: fun(), ids: string[])
function M.keys(load, mode, lhs, ids, rhs, buf, defer)
	if rhs == false then
		-- false means "never load" (compile/plan already filter it out; this keeps a direct call from feeding false).
		return
	end
	-- Capture before the load: config code may clobber v:count/v:register, and a deferred replay runs after the
	-- pending operator/count/register state is gone.
	local count = vim.v.count
	local register = vim.v.register
	local operator = vim.v.operator
	local actual_mode = vim.api.nvim_get_mode().mode
	if rhs == nil then
		-- Delete the trigger before loading: after the load it would also delete the plugin's fresh map
		-- (vim.keymap.del removes every map for this lhs in the mode). Other mode variants are separate maps
		-- and stay.
		del_map(mode, lhs, buf)
	end
	local deferred_any = false
	local replay_ids = {}
	for _, id in ipairs(ids) do
		local loaded, deferred = load(id)
		if loaded or deferred then
			replay_ids[#replay_ids + 1] = id
		end
		if deferred then
			deferred_any = true
		end
	end
	-- Replay the key rather than calling the declared rhs directly. Loading removes the trigger and restores the
	-- declared mapping before plugin files are sourced, so this runs whatever mapping is active afterwards: the
	-- declared rhs (honoring expr/remap/plugin overrides) or the plugin's own map. Queue it BEFORE keys already
	-- behind the trigger ('i'): with append, `gcA` would run `A` first and then insert `gc` literally instead of
	-- firing `gcA`.
	if mode:sub(-1) == "a" then
		lhs = lhs .. "<C-]>"
	end
	-- A deferred replay runs outside the mapping callback, after the pending operator/count/register state is gone.
	-- Prefix what the user typed before lhs: operator-pending needs register+count+operator; normal/visual need
	-- register+count so the plugin's own map or declared rhs sees them. Insert/cmdline modes take no prefix.
	local prefix = ""
	if deferred_any and defer then
		if actual_mode:sub(1, 2) == "no" then
			if register ~= '"' then
				prefix = '"' .. register
			end
			if count > 0 then
				prefix = prefix .. count
			end
			prefix = prefix .. operator
		elseif actual_mode:match("^[nvV\22]") then
			if register ~= '"' then
				prefix = '"' .. register
			end
			if count > 0 then
				prefix = prefix .. count
			end
		end
	end
	local feed = vim.api.nvim_replace_termcodes("<Ignore>" .. prefix .. lhs, true, true, true)
	-- During init.lua the plugin's files are sourced by Neovim's plugin phase after setup() returns; replaying the
	-- key now would run the declared rhs before those files and their commands exist. Deferred replays run from the
	-- startup hook outside a mapping callback, so execute them immediately instead of leaving them in typeahead past
	-- VimEnter.
	if deferred_any and defer then
		defer(function()
			vim.api.nvim_feedkeys(feed, "ix", false)
		end, replay_ids)
	else
		vim.api.nvim_feedkeys(feed, "i", false)
	end
end

-- Keymaps have no group to clear. A map only goes when it is still the exact map yap installed: a plugin map that
-- took over the lhs, or a user map sharing it, must survive a rebuild. Callback identity distinguishes Lua maps;
-- for string maps compare rhs and desc (desc=nil must not match every nil-desc map on the lhs).
--- Neovim normalizes some rhs spellings when storing a mapping (`<Nop>` becomes "", `<C-h>` becomes `<C-H>`).
--- Compare the effective key bytes so ownership detection still finds yap's own static maps after a reload.
---@param rhs any
---@return any
local function normalize_rhs(rhs)
	if type(rhs) ~= "string" then
		return rhs
	end
	if rhs == "" or rhs:lower() == "<nop>" then
		return ""
	end
	return vim.api.nvim_replace_termcodes(rhs, true, true, true)
end

---@param k table
---@param km table
---@param want string
---@return boolean
local function owns_map(k, km, want)
	if vim.api.nvim_replace_termcodes(km.lhs, true, true, true) ~= want then
		return false
	end
	if k.callback ~= nil then
		return km.callback == k.callback
	end
	if k.rhs ~= nil then
		return km.callback == nil and normalize_rhs(km.rhs) == normalize_rhs(k.rhs) and km.desc == k.desc
	end
	-- A nil desc must never match every desc-less user/plugin map on this lhs.
	return k.desc ~= nil and km.desc == k.desc
end

---@param installed table[]
---@return integer removed
function M.clear(installed)
	local removed = 0
	for _, k in ipairs(installed) do
		-- get_keymap reports the notation form (`<C-H>`, `<lt>`) for special keys, so compare termcoded bytes, not
		-- spellings; otherwise a trigger on `<C-h>` survives a rebuild and keeps loading the old plan's plugin.
		local want = vim.api.nvim_replace_termcodes(k.lhs, true, true, true)
		local maps
		if not k.buf then
			maps = vim.api.nvim_get_keymap(k.mode)
		elseif vim.api.nvim_buf_is_valid(k.buf) then
			maps = vim.api.nvim_buf_get_keymap(k.buf, k.mode)
		else
			maps = {}
		end
		for _, km in ipairs(maps) do
			if owns_map(k, km, want) then
				del_map(k.mode, k.lhs, k.buf)
				removed = removed + 1
				break
			end
		end
	end
	return removed
end

return M
