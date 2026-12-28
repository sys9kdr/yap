-- Sourced by Neovim's after/plugin round: every startup `plugin/` and `after/plugin/` script is sourced by now, and
-- the first startup buffer has not been entered yet. Eager startup `config` hooks already ran synchronously inside
-- `setup()`; yap finalizes remaining pending lazy/special loads, hooks and trigger replays here so their handlers still
-- see the startup buffer (`nvim .`, `nvim file`).
--
-- `package.loaded` keeps this free when yap sits on 'runtimepath' but `setup()` was never called: no `require` runs. The
-- VimEnter finalizer covers startup sequences that never source this file (`loadplugins` disabled after setup(), or
-- the hook directory missing from 'runtimepath') so pending loads still complete without running eager config twice.
local plan = package.loaded["yap.plan"]
if plan and plan.run_startup_hooks then
	plan.run_startup_hooks()
end
