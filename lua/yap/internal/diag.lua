--- Error and notification formatting. Kept out of the hot modules: call sites use an inline require, so it parses only
--- when a message fires.
local M = {}

---@param msg string
function M.warn(msg)
	vim.notify("yap: " .. msg, vim.log.levels.WARN)
end

---@param msg string
function M.info(msg)
	vim.notify("yap: " .. msg, vim.log.levels.INFO)
end

--- Emit the diagnostics returned by compile. The functional core collects them; the shell notifies.
---@param diagnostics table[]
function M.flush(diagnostics)
	for _, d in ipairs(diagnostics or {}) do
		if d.message then
			M.warn(d.message)
		elseif d.detail then
			M.warn(d.id and (d.id .. ": " .. d.detail) or d.detail)
		end
	end
end

function M.spec(idx, spec_id, msg)
	error(("spec [%d] (%s): %s"):format(idx, spec_id, msg), 0)
end

--- Error raised before the spec id is known.
function M.spec_at(idx, msg)
	error(("spec [%d]: %s"):format(idx, msg), 0)
end

function M.bad(idx, spec_id, field, msg)
	error(("spec [%d] (%s): %s %s"):format(idx, spec_id, field, msg), 0)
end

return M
