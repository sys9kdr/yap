--- Load-state owner: the single record of what this process has activated and sourced. Load state is never
--- inferred from 'runtimepath' membership: rtp is writable by anyone, and `:packadd` re-sources a dir that is
--- already in it. Plans keep their startup-deferral queue here. setup() uses the shared instance, so load state
--- survives a `:Yap reload` plan rebuild; callers that build a plan directly get a fresh instance per plan.
---@class YapLoadPending
---@field entry YapEntry
---@field dir? string
---@field start? number
---@field hooks_ran boolean
---@field source_later boolean
---@field after_via_phase boolean -- the startup after/plugin round will source after/ (skip it in the finalizer)
---@field plugin_sourced? boolean -- plugin/ and ftdetect/ were already sourced early (colorscheme during init.lua)
---@field native_start? boolean -- managed start/ package left to Neovim's native startup scan

---@class YapLoadRecord
---@field processed? boolean -- a load ran or is running for this id (the former `loaded` truthiness gate)
---@field activated? boolean -- the plugin dir is on 'runtimepath'
---@field sourced? boolean -- plugin/, ftdetect/ and after/plugin sourced (or Neovim's startup phase will source)
---@field rtp_added? string[] -- directories this process added to 'runtimepath' for a pending load
---@field hooks? boolean -- init/config ran; a config failure still counts as run (warn-only parity)
---@field config_failed? boolean -- the last config run threw (warn-only, so hooks still count); cleared by a forced reload
---@field failed? boolean -- a require/load error terminated the load (terminal until a forced reload)
---@field native_start_pending? boolean -- fast-path eager start/ package whose files Neovim's packloadall has not sourced yet
---@field pending? YapLoadPending -- startup deferral: sourcing and hooks wait for the startup finalizer

---@class YapLoader
---@field by_id table<string, YapLoadRecord>
---@field pending_order string[] -- startup-finalizer queue; lives here so a plan rebuild cannot lose it
---@field pending_replays fun()[] -- trigger replays waiting for startup pending loads to finish
---@field pre_sourced_rtp table<string, boolean> -- plugin dirs sourced early during init.lua whose main rtp entry is temporarily hidden
---@field finalizer_installed boolean
local M = {}

local Loader = {}
Loader.__index = Loader

---@return YapLoader
function M.new()
	return setmetatable({
		by_id = {},
		pending_order = {},
		pending_replays = {},
		pre_sourced_rtp = {},
		finalizer_installed = false,
	}, Loader)
end

---@param id string
---@return YapLoadRecord
function Loader:record(id)
	local r = self.by_id[id]
	if not r then
		r = {}
		self.by_id[id] = r
	end
	return r
end

local shared ---@type YapLoader?

--- The loader setup() wires into its plans: one owner of load state per process, not one per plan. That is what
--- makes `:Yap reload` keep plugins loaded instead of re-running their sourcing.
---@return YapLoader
function M.shared()
	if not shared then
		shared = M.new()
	end
	return shared
end

return M
