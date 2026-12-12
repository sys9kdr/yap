--- Optional conveniences on top of the Lua API.
---
--- `require("yap").setup()` registers no user commands by design: the Lua API is the real interface. Call
--- `require("yap.extras").setup()` right after setup() to opt in to the `:Yap` command.
local M = {}

--- Register the `:Yap` user command (status/sync/update/clean/reload). Idempotent; safe on every startup and after
--- `:Yap reload`. Requires setup() to have run for the command to do anything useful.
function M.setup()
	require("yap.commands").register()
end

return M
