--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
---------------------------------------------------------------------------
-- Yap* command completion and report rendering
---------------------------------------------------------------------------

local function contains(haystack, needle)
	return haystack:find(needle, 1, true) ~= nil
end

local function capture_notify(fn)
	local calls = {}
	local original = vim.notify
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(fn)
	vim.notify = original
	if not ok then
		error(err, 0)
	end
	return calls
end

test("commands: update completion lists plugin names", function()
	local commands = require("yap.commands")
	local pack_dir = vim.fs.joinpath(new_dir("pack-commands-complete"), "pack", "yap")
	yap.setup({ { "author/alpha" }, { "author/beta" } }, { pack_dir = pack_dir })
	local plugins = { "alpha", "beta" }

	local function expect(actual, expected, label)
		assert(vim.deep_equal(actual, expected), label .. ": " .. vim.inspect(actual))
	end

	expect(commands.complete_update(""), plugins, "all update names")
	expect(commands.complete_update("a"), { "alpha" }, "update name prefix")
	expect(commands.complete_update("z"), {}, "no update name match")
end)

test("commands: update report renders self states and avoids contradictory output", function()
	local commands = require("yap.commands")
	local function dispatch_update(report, bang)
		bang = bang == true
		local calls = capture_notify(function()
			commands.run("YapUpdate", {
				update = function(names, opts)
					assert(names == nil, "unexpected names: " .. vim.inspect(names))
					assert(opts.confirm == not bang and opts.force == bang, "update opts: " .. vim.inspect(opts))
					return report
				end,
			}, { fargs = {}, bang = bang })
		end)
		assert(#calls == 1, "expected one notification: " .. vim.inspect(calls))
		return calls[1]
	end

	local function empty_report(self)
		return { updated = {}, unchanged = {}, failed = {}, installed = {}, self = self }
	end

	local updated = dispatch_update(empty_report({ state = "updated", old = "aaaaaaaa1111", new = "bbbbbbbb2222" }))
	assert(contains(updated.msg, "yap self-update: updated"), updated.msg)
	assert(contains(updated.msg, "aaaaaaaa..bbbbbbbb"), updated.msg)
	assert(contains(updated.msg, "restart Neovim"), updated.msg)
	assert(not contains(updated.msg, "nothing to do"), updated.msg)
	assert(updated.level == vim.log.levels.INFO, tostring(updated.level))

	local current = dispatch_update(empty_report({ state = "up-to-date", rev = "1234567890abcdef" }))
	assert(contains(current.msg, "yap self-update: up-to-date"), current.msg)
	assert(contains(current.msg, "head 12345678"), current.msg)
	assert(not contains(current.msg, "nothing to do"), current.msg)

	for _, state in ipairs({
		"skipped-dirty",
		"skipped-off-branch",
		"skipped-diverged",
		"skipped-offline",
		"skipped-no-remote-ref",
		"cancelled",
	}) do
		local call = dispatch_update(empty_report({ state = state }))
		assert(contains(call.msg, state), state .. ": " .. call.msg)
		assert(not contains(call.msg, "nothing to do"), state .. ": " .. call.msg)
		assert(call.level == vim.log.levels.INFO, state .. " level: " .. tostring(call.level))
	end

	local skipped_error = dispatch_update(empty_report({ state = "skipped-error", reason = "unreadable HEAD" }))
	assert(contains(skipped_error.msg, "skipped-error"), skipped_error.msg)
	assert(contains(skipped_error.msg, "unreadable HEAD"), skipped_error.msg)
	assert(skipped_error.level == vim.log.levels.WARN, tostring(skipped_error.level))

	local failed = dispatch_update(empty_report({ state = "failed", err = "merge failed" }))
	assert(contains(failed.msg, "yap self-update: failed"), failed.msg)
	assert(contains(failed.msg, "merge failed"), failed.msg)
	assert(not contains(failed.msg, "nothing to do"), failed.msg)
	assert(failed.level == vim.log.levels.WARN, tostring(failed.level))

	local errored = dispatch_update(empty_report({ state = "error", error = "bad HEAD" }))
	assert(contains(errored.msg, "yap self-update: error"), errored.msg)
	assert(contains(errored.msg, "bad HEAD"), errored.msg)
	assert(errored.level == vim.log.levels.WARN, tostring(errored.level))

	local combined = dispatch_update({
		installed = { "fresh" },
		updated = { { id = "demo", rev = "1234567890", label = "v1.2.0" } },
		unchanged = { "other" },
		failed = {},
		self = { state = "updated", old = "11111111", new = "22222222" },
	}, true)
	assert(contains(combined.msg, "installed 1: fresh"), combined.msg)
	assert(contains(combined.msg, "updated 1: demo v1.2.0"), combined.msg)
	assert(contains(combined.msg, "up to date: 1"), combined.msg)
	assert(contains(combined.msg, "yap self-update: updated"), combined.msg)
	assert(not contains(combined.msg, "nothing to do"), combined.msg)

	local cancelled = dispatch_update({
		cancelled = true,
		failed = { { id = "bad", err = "boom" } },
		self = { state = "cancelled" },
	})
	assert(contains(cancelled.msg, "cancelled"), cancelled.msg)
	assert(contains(cancelled.msg, "failed bad: boom"), cancelled.msg)
	local _, cancel_count = cancelled.msg:gsub("cancelled", "")
	assert(cancel_count == 1, "cancelled self state duplicated: " .. cancelled.msg)
	assert(cancelled.level == vim.log.levels.WARN, tostring(cancelled.level))
end)

test("commands: status summary includes errors, unmanaged and error detail", function()
	local commands = require("yap.commands")
	local status = {
		plugins = {
			{
				id = "broken",
				kind = "start",
				state = "error",
				dir = "/tmp/broken",
				locked_rev = "abcdef123456",
				error = "fatal: not a git repository",
			},
			{
				id = "ok",
				kind = "opt",
				state = "ok",
				rev = "1234567890ab",
				locked_rev = "1234567890ab",
				dir = "/tmp/ok",
			},
		},
		stale = {},
		unmanaged = { "extra" },
		errors = { "broken" },
		warnings = {
			{ kind = "manifest-missing", path = "/tmp/manifest", message = "manifest is missing" },
			{
				kind = "orphan-dir",
				id = "stray",
				path = "/tmp/stray",
				message = "package directory stray is neither declared nor recorded in the lockfile",
			},
		},
		self = { state = "error", rev = "fedcba987654", error = "could not read HEAD" },
		summary = { total = 2, installed = 2, missing = 0, mismatch = 0, errors = 1, stale = 0, warnings = 2 },
	}
	local calls = capture_notify(function()
		commands.run("YapStatus", {
			status = function()
				return status
			end,
		}, {})
	end)
	assert(#calls == 1, "expected one notification: " .. vim.inspect(calls))
	local msg = calls[1].msg
	assert(calls[1].level == vim.log.levels.INFO, tostring(calls[1].level))
	assert(contains(msg, "total 2, installed 2, missing 0, mismatch 0, stale 0"), msg)
	assert(contains(msg, "errors 1"), msg)
	assert(contains(msg, "unmanaged 1"), msg)
	assert(contains(msg, "broken"), msg)
	assert(contains(msg, "fatal: not a git repository"), msg)
	assert(contains(msg, "could not read HEAD"), msg)
	assert(contains(msg, "warning [manifest-missing]"), msg)
	assert(contains(msg, "manifest is missing"), msg)
	assert(contains(msg, "warning [orphan-dir] stray"), msg)
	assert(contains(msg, "package directory stray is neither declared nor recorded in the lockfile"), msg)
	assert(contains(msg, "warnings 2"), msg)

	local fallback_calls = capture_notify(function()
		commands.run("YapStatus", {
			status = function()
				return {
					plugins = {},
					stale = {},
					errors = { "broken" },
					summary = { total = 0, installed = 0, missing = 0, mismatch = 0, stale = 0 },
				}
			end,
		}, {})
	end)
	assert(contains(fallback_calls[1].msg, "errors 1"), fallback_calls[1].msg)
end)

test("commands: clean previews unless bang and sync! skips confirmation", function()
	local commands = require("yap.commands")
	local sync_opts = {}
	for _, bang in ipairs({ false, true }) do
		local calls = capture_notify(function()
			commands.run("YapSync", {
				sync = function(opts)
					sync_opts[bang and "bang" or "plain"] = opts
					return { installed = {} }
				end,
			}, { fargs = {}, bang = bang })
		end)
		assert(#calls == 1, "expected one notification: " .. vim.inspect(calls))
	end
	assert(sync_opts.plain.confirm == true and sync_opts.plain.force == false, vim.inspect(sync_opts.plain))
	assert(sync_opts.bang.confirm == false and sync_opts.bang.force == true, vim.inspect(sync_opts.bang))

	local repo = make_repo("commands-clean", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-commands-clean"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. repo, name = "alpha" },
		{ url = "file://" .. repo, name = "beta" },
	}, opts)
	assert(#yap.sync().installed == 2, "initial install failed")
	yap.setup({ { url = "file://" .. repo, name = "alpha" } }, opts)
	local beta_dir = vim.fs.joinpath(pack_dir, "start/beta")

	local preview_calls = capture_notify(function()
		commands.run("YapClean", yap, { fargs = {}, bang = false })
	end)
	assert(#preview_calls == 1, vim.inspect(preview_calls))
	assert(contains(preview_calls[1].msg, "would remove 1: beta"), preview_calls[1].msg)
	assert(vim.fn.isdirectory(beta_dir) == 1, ":YapClean deleted instead of previewing")

	local clean_calls = capture_notify(function()
		commands.run("YapClean", yap, { fargs = {}, bang = true })
	end)
	assert(#clean_calls == 1, vim.inspect(clean_calls))
	assert(contains(clean_calls[1].msg, "removed 1: beta"), clean_calls[1].msg)
	assert(vim.fn.isdirectory(beta_dir) == 0, ":YapClean! did not delete")
end)
