-- Sourced by Neovim's after/plugin round: every startup `plugin/` and `after/plugin/` script is sourced by now, and
-- the first startup buffer has not been entered yet. yap runs the `config` hooks it deferred from `setup()` here, so
-- handlers they register still see the startup buffer (`nvim .`, `nvim file`) and `config` stays load-relative (it
-- never runs before the plugin's own files).
--
-- `package.loaded` keeps this free when yap sits on 'runtimepath' but `setup()` was never called: no `require` runs. The
-- VimEnter finalizer covers startup sequences that never source this file (`loadplugins` disabled after setup(), or
-- the hook directory missing from 'runtimepath'); it still runs config once, though native start packages are never
-- sourced when 'loadplugins' is off.
local plan = package.loaded["yap.plan"]
if plan and plan.run_startup_hooks then
	plan.run_startup_hooks()
end
