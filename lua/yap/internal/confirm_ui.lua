--- Optional buffer-based confirmation UI, inspired by `vim.pack.update`.
---
--- Only loaded when `confirm_ui = true` asks for a confirmation and a UI is attached, so it never adds to startup
--- cost or the default confirmation path. Pending changes are shown in an `acwrite` buffer in a separate tabpage:
--- `:write` accepts, `:quit` (or closing the window) cancels. `]]`/`[[` jump between pending items.
local M = {}

local api = vim.api

---@param lines string[]
---@param text any
local function add_text(lines, text)
	for _, line in ipairs(vim.split(tostring(text), "\n", { plain = true })) do
		lines[#lines + 1] = "  " .. line
	end
end

---@param lines string[]
---@param item table
local function add_item(lines, item)
	lines[#lines + 1] = "## " .. tostring(item.id)
	if item.relocate then
		lines[#lines + 1] = "Move from: " .. tostring(item.relocate.from)
		lines[#lines + 1] = "Move to:   " .. tostring(item.relocate.to)
	elseif item.old_rev and item.new_rev then
		lines[#lines + 1] = "Revision before: " .. tostring(item.old_rev):sub(1, 8)
		local after = tostring(item.new_rev):sub(1, 8)
		if item.label and tostring(item.label) ~= "" then
			after = after .. " (" .. tostring(item.label) .. ")"
		end
		lines[#lines + 1] = "Revision after:  " .. after
	elseif item.new_rev then
		local after = tostring(item.new_rev):sub(1, 8)
		if item.label and tostring(item.label) ~= "" then
			after = after .. " (" .. tostring(item.label) .. ")"
		end
		lines[#lines + 1] = "New revision: " .. after
		if item.src then
			lines[#lines + 1] = "Source:       " .. tostring(item.src)
		end
	elseif item.src then
		lines[#lines + 1] = "Source: " .. tostring(item.src)
	else
		lines[#lines + 1] = "(no revision details)"
	end
end

--- Render confirmation buffer lines. Pure and exported so headless tests can verify content without opening a window.
---@param items table[] Pending items (`id`, optional `old_rev`/`new_rev`/`label`/`src`/`relocate`).
---@param action string Summary action such as `"Update 1 plugin(s)"`.
---@param failures? table[] Failed items (`id`, `err`) to display alongside pending changes.
---@return string[]
function M.render_lines(items, action, failures)
	local lines = { ("yap: %s"):format(tostring(action or "Update")), "" }
	if items and #items > 0 then
		lines[#lines + 1] = "# Pending changes"
		for _, item in ipairs(items) do
			add_item(lines, item)
		end
	else
		lines[#lines + 1] = "No pending changes."
	end
	if failures and #failures > 0 then
		lines[#lines + 1] = ""
		lines[#lines + 1] = "# Failed"
		for _, failure in ipairs(failures) do
			lines[#lines + 1] = "## " .. tostring(failure.id or "unknown")
			add_text(lines, tostring(failure.err or "unknown error"))
		end
	end
	lines[#lines + 1] = ""
	lines[#lines + 1] = "# Confirm"
	lines[#lines + 1] = "Write (:write) to apply these changes."
	lines[#lines + 1] = "Quit (:quit) to cancel."
	return lines
end

---@param bufnr integer
---@param direction integer
local function jump_section(bufnr, direction)
	local win_id = api.nvim_get_current_win()
	local cur = api.nvim_win_get_cursor(win_id)[1]
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local i = cur + direction
	while i >= 1 and i <= #lines do
		if lines[i]:match("^## ") then
			api.nvim_win_set_cursor(win_id, { i, 0 })
			return
		end
		i = i + direction
	end
end

--- Open the confirmation buffer. Returns a handle with `bufnr`, `win_id`, `accepted`, `cleaned`, `accept()`,
--- `cancel()` and `cleanup()` so tests can drive accept/cancel directly or through `:write`/`:quit`.
---@param lines string[]
---@param on_finish? fun(accepted: boolean)
---@return table
function M.open(lines, on_finish)
	local bufnr = api.nvim_create_buf(true, true)
	pcall(api.nvim_buf_set_name, bufnr, "yap://confirm#" .. bufnr)
	api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
	vim.cmd.sbuffer({ bufnr, mods = { tab = vim.fn.tabpagenr() } })
	local win_id = api.nvim_get_current_win()
	local handle = { bufnr = bufnr, win_id = win_id, finished = false, cleaned = false }
	local cleaning = false

	local function cleanup()
		if handle.cleaned or cleaning then
			return
		end
		cleaning = true
		if handle.write_au then
			pcall(api.nvim_del_autocmd, handle.write_au)
		end
		if handle.cancel_au then
			pcall(api.nvim_del_autocmd, handle.cancel_au)
		end
		if handle.wipe_au then
			pcall(api.nvim_del_autocmd, handle.wipe_au)
		end
		pcall(api.nvim_win_close, win_id, true)
		pcall(api.nvim_buf_delete, bufnr, { force = true })
		pcall(vim.cmd.redraw)
		cleaning = false
		handle.cleaned = true
	end
	handle.cleanup = cleanup

	local function finish(accepted)
		if handle.finished then
			return
		end
		handle.finished = true
		handle.accepted = accepted
		if on_finish then
			on_finish(accepted)
		end
		-- Deleting the current window/buffer is deferred like vim.pack's confirmation buffer does.
		vim.schedule(cleanup)
	end
	handle.accept = function()
		finish(true)
	end
	handle.cancel = function()
		finish(false)
	end

	handle.write_au = api.nvim_create_autocmd("BufWriteCmd", {
		buffer = bufnr,
		nested = true,
		callback = function()
			finish(true)
		end,
	})
	handle.cancel_au = api.nvim_create_autocmd("WinClosed", {
		nested = true,
		callback = function(ev)
			if tonumber(ev.match) == win_id then
				finish(false)
			end
		end,
	})
	handle.wipe_au = api.nvim_create_autocmd("BufWipeout", {
		buffer = bufnr,
		nested = true,
		callback = function()
			finish(false)
		end,
	})

	-- Set buffer-local options last so user autocmds can override them.
	vim.bo[bufnr].modified = false
	vim.bo[bufnr].modifiable = false
	vim.bo[bufnr].buftype = "acwrite"
	vim.bo[bufnr].filetype = "yap-confirm"

	vim.keymap.set("n", "]]", function()
		jump_section(bufnr, 1)
	end, { buffer = bufnr, silent = true, desc = "yap: next pending item" })
	vim.keymap.set("n", "[[", function()
		jump_section(bufnr, -1)
	end, { buffer = bufnr, silent = true, desc = "yap: previous pending item" })

	return handle
end

--- Show the buffer and wait synchronously for accept/cancel. Headless/no-UI callers fall back to the default
--- auto-accept behavior used by the legacy confirmation path.
---@param action string
---@param items table[]
---@param failures? table[]
---@return boolean accepted
function M.confirm(action, items, failures)
	if not items or #items == 0 then
		return true
	end
	if #api.nvim_list_uis() == 0 then
		return true
	end
	local lines = M.render_lines(items, action, failures)
	local done = false
	local accepted = false
	local handle = M.open(lines, function(ok)
		done = true
		accepted = ok
	end)
	local ok, wait_ok = pcall(vim.wait, math.huge, function()
		return done and handle.cleaned
	end, 50)
	if not ok then
		handle.cancel()
		handle.cleanup()
		error(wait_ok, 0)
	end
	if not wait_ok then
		-- Interrupted (CTRL-C): treat as cancellation.
		handle.cancel()
		handle.cleanup()
		return false
	end
	return accepted == true
end

return M
