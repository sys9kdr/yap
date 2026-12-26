--- Optional conveniences on top of the Lua API.
---
--- `require("yap").setup()` registers no user commands by design: the Lua API is the real interface. Call
--- `require("yap.extras").setup()` right after setup() to opt in to optional conveniences; extras features default
--- to enabled when this module is set up.
local M = {}

---@class YapExtrasOpts
---@field use_command? boolean Register the `:Yap` user command (default true).

--- Register the `:Yap` user command (status/sync/update/clean/reload). Idempotent; safe on every startup and after
--- `:Yap reload`. Requires setup() to have run for the command to do anything useful.
---@param opts? YapExtrasOpts
function M.setup(opts)
	if opts ~= nil and type(opts) ~= "table" then
		error("yap.extras.setup: opts must be a table", 3)
	end
	opts = opts or {}
	if opts.use_command ~= nil and type(opts.use_command) ~= "boolean" then
		error("yap.extras.setup: opts.use_command must be a boolean", 3)
	end
	if opts.use_command ~= false then
		require("yap.commands").register()
	end
end

return M
