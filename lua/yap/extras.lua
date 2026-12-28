--- Optional conveniences on top of the Lua API.
---
--- `require("yap").setup()` registers no user commands by design: the Lua API is the real interface. Call
--- `require("yap.extras").setup()` right after setup() to opt in to optional conveniences; extras features default
--- to enabled when this module is set up.
local M = {}

--- Register the `:YapStatus`, `:YapSync`, `:YapUpdate`, `:YapClean` and `:YapReload` user commands. Idempotent;
--- safe on every startup and after `:YapReload`. Requires setup() to have run for the commands to do anything useful.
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
