--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
---------------------------------------------------------------------------
-- Spec validation / compatibility regressions
---------------------------------------------------------------------------

test("compile: validates unsafe names/paths, sparse arrays and cyclic specs", function()
	local spec_lib = require("yap.spec")
	local function fails(specs, needle, opts)
		local ok, err = pcall(spec_lib.compile, specs, opts)
		assert(not ok, "expected failure containing " .. needle)
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end

	-- NUL/control bytes in names and path-like fields must be rejected before any path is built.
	fails({ { "author/a", name = "foo\0bar" } }, "NUL")
	fails({ { "author/a", name = "foo\1bar" } }, "control")
	fails({ { src = "/tmp/foo\0bar", name = "a" } }, "NUL")
	fails({ { dir = "/tmp/foo\0bar", name = "a" } }, "NUL")
	fails({ { url = "file:///tmp/foo\0bar", name = "a" } }, "NUL")
	fails({ { "author/a", dev = "/tmp/foo\0bar" } }, "NUL")
	fails({ { "author/a", dev_path = "/tmp/foo\0bar" } }, "NUL")
	fails({ { "author/a", branch = "main\0x" } }, "NUL")

	-- dev_path type/non-empty validation.
	fails({ { "author/a", dev_path = 42 } }, "dev_path")
	fails({ { "author/a", dev_path = {} } }, "dev_path")
	fails({ { "author/a", dev_path = "" } }, "dev_path")
	fails({ { "author/a", dev = 42 } }, "dev must be")

	-- Revision expressions are not exact branch/tag names or commit ids.
	fails({ { "author/a", branch = "main~1" } }, "revision expressions")
	fails({ { "author/a", branch = "main..other" } }, "revision expressions")
	fails({ { "author/a", branch = "main@{0}" } }, "revision expressions")
	fails({ { "author/a", tag = "v1.0.0^{}" } }, "revision expressions")
	fails({ { "author/a", tag = "v1.0.0~1" } }, "revision expressions")
	fails({ { "author/a", commit = "HEAD~1" } }, "revision expressions")
	fails({ { "author/a", commit = "main^{/one}" } }, "revision expressions")
	fails({ { "author/a", commit = ".." } }, "revision expressions")
	local valid_refs = spec_lib.compile({
		{ "author/refs-ok", name = "refs-ok", branch = "feature/x", tag = "v1.2.3", commit = "abcdef123456" },
	})
	assert(valid_refs.registry["refs-ok"], "valid exact branch/tag/commit were rejected")

	-- keys entry desc type and empty keys[].ft arrays.
	fails({ { "author/a", keys = { { "<F5>", desc = 42 } } } }, "desc")
	fails({ { "author/a", keys = { { "<F5>", ft = {} } } } }, "empty array")
	fails({ { "author/a", keys = { { "<F5>", ft = { [1] = "lua", [3] = "python" } } } } }, "sparse")
	fails({ { "author/a", keys = { { "<F5>", ft = { lua = true } } } } }, "sparse")

	-- Empty event patterns/pattern arrays.
	fails({ { "author/a", event = { { event = "BufRead", pattern = "" } } } }, "pattern")
	fails({ { "author/a", event = { { event = "BufRead", pattern = {} } } } }, "pattern array must not be empty")
	fails({ { "author/a", event = { { event = "BufRead", pattern = { "*.rs", "" } } } } }, "pattern must not be empty")
	fails({ { "author/a", event = { { event = {} } } } }, "event must not be empty")
	fails({ { "author/a", event = { pattern = "*.rs" } } }, "event must be specified")

	-- Empty module string/array and sparse arrays in trigger/install fields.
	fails({ { "author/a", module = "" } }, "module must be a non-empty string")
	fails({ { "author/a", module = { [1] = "a", [3] = "b" } } }, "sparse")
	fails({ { "author/a", ft = { [1] = "lua", [3] = "python" } } }, "sparse")
	fails({ { "author/a", cmd = { [2] = "Foo" } } }, "sparse")
	fails({ { "author/a", after = { [1] = "x", [3] = "y" } } }, "sparse")
	fails({ { "author/a", build = { [1] = "echo one", [3] = "echo two" } } }, "sparse")
	fails({ { "author/a", dependencies = { [1] = "dep-a", [3] = "dep-b" } } }, "sparse")
	fails({ { "author/a" } }, "sparse", { dev = { patterns = { [1] = "author/", [3] = "other/" } } })
	fails({ { "author/a" } }, "sparse", { dev = { patterns = { ["author/"] = true } } })

	-- Cyclic and sparse spec tables must fail with an actionable error, never recurse/crash.
	local cyclic = {}
	cyclic[1] = cyclic
	fails({ cyclic }, "cyclic")
	fails({ { [1] = "author/a", [3] = "author/b" } }, "sparse")
	fails({ { [1] = "author/a", [3] = "author/b", name = "x" } }, "sparse")

	local ok_spec = yap.compile({ { "author/ok", name = "ok", keys = { { "<F5>", desc = "valid desc" } } } })
	assert(ok_spec.registry.ok, "valid keys desc was rejected")
end)

test("compile: reserved temp/backup ids, src alias, map-shaped fields and dev_root", function()
	local spec_lib = require("yap.spec")
	local function fails(specs, needle, opts)
		local ok, err = pcall(spec_lib.compile, specs, opts)
		assert(not ok, "expected failure containing " .. needle)
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end

	-- Generated temp/backup suffixes are reserved even as substrings; valid dotted/hyphenated/digit ids still work.
	fails({ { "author/a", name = "foo.yap-tmp-1-2" } }, "reserved")
	fails({ { "author/a", name = "foo.yap-old-1-2" } }, "reserved")
	fails({ { "author/a", name = "foo.yap-tmp-extra" } }, "reserved")
	fails({ { "author/a", name = "foo.yap-old-extra" } }, "reserved")
	fails({ { "author/foo.yap-tmp-1-2" } }, "reserved")
	fails({ { dir = "/tmp/foo.yap-old-1-2" } }, "reserved")
	local valid = spec_lib.compile({
		{ "author/my.plugin-2.vim", name = "my.plugin-2.vim" },
		{ "author/dotted.name-9" },
		{ "author/foo-yap-tmp-1-2" },
		{ "author/foo.yap-tmp" },
		{ "author/foo.yap-oldish-1" },
	})
	assert(
		valid.registry["my.plugin-2.vim"] and valid.registry["dotted.name-9"],
		"valid dotted/hyphenated/digit names rejected"
	)
	assert(
		valid.registry["foo-yap-tmp-1-2"] and valid.registry["foo.yap-tmp"] and valid.registry["foo.yap-oldish-1"],
		"reserved-marker lookalikes rejected"
	)

	-- .src is validated even when [1] is present and shadows it.
	fails({ { "author/a", src = 42 } }, "src must be a non-empty string")
	fails({ { "author/a", src = "" } }, "src must be a non-empty string")
	fails({ { "author/a", src = "bad\0src" } }, "src")
	fails({ { src = 42, name = "a" } }, "src must be a non-empty string")

	-- Map-shaped after/build are rejected instead of silently iterated as empty.
	fails({ { "author/a", after = { dep = true } } }, "map-shaped")
	fails({ { "author/a", after = { [1] = "dep", extra = true } } }, "map-shaped")
	fails({ { "author/a", build = { cmd = "echo hi" } } }, "map-shaped")
	fails({ { "author/a", build = { [1] = "echo hi", extra = true } } }, "map-shaped")

	-- opts.dev_root must be a usable path string.
	fails({ { "author/a", dev = true } }, "dev_root", { dev_root = 42 })
	fails({ { "author/a" } }, "dev_root", { dev_root = "" })
	fails({ { "author/a" } }, "dev_root", { dev_root = {} })
	fails({ { "author/a" } }, "NUL", { dev_root = "/tmp/dev\0root" })
	local dev_root = new_dir("spec-dev-root")
	local dev_compiled = spec_lib.compile({ { "author/devplugin", dev = true } }, { dev_root = dev_root })
	assert(
		dev_compiled.registry.devplugin.local_plugin == true
			and dev_compiled.registry.devplugin.dir == vim.fs.joinpath(dev_root, "devplugin"),
		"valid opts.dev_root rejected: " .. vim.inspect(dev_compiled.registry.devplugin)
	)

	-- Dot-relative sources are local checkouts (never managed or GitHub-prefixed), including hidden directories.
	local hidden = spec_lib.compile({
		{ ".hidden/repo", name = "hidden-repo" },
		{ src = ".hidden/repo2", name = "hidden-repo2" },
	})
	local entry = hidden.registry["hidden-repo"]
	assert(entry and entry.local_plugin == true, "hidden relative source stayed managed: " .. vim.inspect(entry))
	assert(
		entry.src == ".hidden/repo" and entry.dir:sub(-#"/.hidden/repo") == "/.hidden/repo",
		"hidden relative source path: " .. vim.inspect(entry)
	)
	local alias = hidden.registry["hidden-repo2"]
	assert(
		alias and alias.local_plugin == true and alias.src == ".hidden/repo2",
		"hidden relative .src stayed managed: " .. vim.inspect(alias)
	)
end)

test("compile: local/dev source precedence, root path, url preservation and schemes", function()
	local dev_root = new_dir("semantics-dev-root")
	local local_dir = new_dir("semantics-local-dir")
	local dev_dir = new_dir("semantics-dev-dir")
	vim.fn.mkdir(vim.fs.joinpath(dev_root, "dirwins"), "p")
	local seen
	local compiled = yap.compile({
		{ "author/dirwins", name = "dirwins", dir = local_dir, dev = dev_dir },
		{ "author/devpathwins", name = "devpathwins", dir = local_dir, dev_path = dev_dir },
		{ "author/fallback", name = "fallback", dev = true },
		{ dir = "/", name = "rootdir" },
		{ src = "/", name = "rootsrc" },
		{ "file:///tmp/yap-repo", name = "file-src" },
		{ "ssh://git@example.invalid/x.git", name = "ssh-src" },
		{ "git://example.invalid/x.git", name = "git-src" },
		{ "ext::git-upload-pack /tmp/yap-repo", name = "ext-src" },
		{
			"author/urlcheck",
			name = "urlcheck",
			dir = local_dir,
			event = function(plugin)
				seen = plugin
				return "User YapUrlCheck"
			end,
		},
	}, { dev = { path = dev_root, fallback = true } })

	local dirwins = compiled.registry.dirwins
	assert(dirwins.local_plugin == true and dirwins.dir == local_dir, "dir did not win: " .. vim.inspect(dirwins))
	assert(dirwins.src == "https://github.com/author/dirwins", "remote src lost: " .. tostring(dirwins.src))
	local devpathwins = compiled.registry.devpathwins
	assert(
		devpathwins.local_plugin == true and devpathwins.dir == local_dir,
		"dir did not win over dev_path: " .. vim.inspect(devpathwins)
	)
	local fallback = compiled.registry.fallback
	assert(fallback.local_plugin == false, "missing dev fallback stayed local")
	assert(fallback.dev == nil and fallback.dev_path == nil, "fallback did not clear dev: " .. vim.inspect(fallback))
	assert(fallback.src == "https://github.com/author/fallback", "fallback src: " .. tostring(fallback.src))
	assert(compiled.registry.rootdir.dir == "/", "root dir became " .. vim.inspect(compiled.registry.rootdir.dir))
	assert(compiled.registry.rootdir.src == "/", "root src became " .. vim.inspect(compiled.registry.rootdir.src))
	assert(compiled.registry.rootsrc.dir == "/", "root src dir became " .. vim.inspect(compiled.registry.rootsrc.dir))
	assert(compiled.registry["file-src"].src == "file:///tmp/yap-repo", "file:// src mangled")
	assert(compiled.registry["ssh-src"].src == "ssh://git@example.invalid/x.git", "ssh:// src mangled")
	assert(compiled.registry["git-src"].src == "git://example.invalid/x.git", "git:// src mangled")
	assert(compiled.registry["ext-src"].src == "ext::git-upload-pack /tmp/yap-repo", "ext:: src mangled")
	assert(
		compiled.registry.urlcheck.src == "https://github.com/author/urlcheck"
			and compiled.registry.urlcheck.dir == local_dir,
		"local plugin lost remote url: " .. vim.inspect(compiled.registry.urlcheck)
	)
	assert(seen and seen.dir == local_dir and seen.url == "https://github.com/author/urlcheck", vim.inspect(seen))

	-- Version ranges are validated even for local dir/dev specs (but never lowered/applied to local checkouts).
	local function fails_version(spec, opts)
		local ok, err = pcall(yap.compile, { spec }, opts)
		assert(not ok and tostring(err):find("semver range"), tostring(err))
	end
	fails_version({ dir = local_dir, name = "v-dir", version = "not-a-range" })
	fails_version({ "author/v-dev", name = "v-dev", dev = true, version = "not-a-range" }, { dev = { path = dev_root } })
	fails_version({ "author/v-devpath", name = "v-devpath", dev_path = dev_dir, version = "not-a-range" })
	local good = yap.compile({ { dir = local_dir, name = "v-good", version = "^1.0.0" } })
	assert(good.registry["v-good"].version == "^1.0.0", "local version metadata missing")
end)

test("compile: dependencies single spec-table forms and unsupported-only specs", function()
	local local_dir = new_dir("dep-single-local")
	local compiled = yap.compile({
		{
			"author/parent",
			name = "parent",
			dependencies = { "author/dep", name = "dep-renamed", opts = { x = 7 }, lazy = true },
		},
		{
			"author/parent2",
			name = "parent2",
			dependencies = {
				dir = local_dir,
				name = "dep-local",
				opts = { y = 9 },
				config = function() end,
			},
		},
	})
	local dep = compiled.registry["dep-renamed"]
	assert(dep and dep.opts and dep.opts.x == 7 and dep.lazy == true, "single dep fields dropped: " .. vim.inspect(dep))
	assert(
		vim.tbl_contains(compiled.registry.parent.after, "dep-renamed"),
		"single dep not wired into after: " .. vim.inspect(compiled.registry.parent.after)
	)
	local local_dep = compiled.registry["dep-local"]
	assert(
		local_dep and local_dep.local_plugin == true and local_dep.dir == local_dir and local_dep.opts.y == 9,
		"map-only dep dropped fields: " .. vim.inspect(local_dep)
	)
	assert(
		vim.tbl_contains(compiled.registry.parent2.after, "dep-local"),
		"map-only dep not wired into after: " .. vim.inspect(compiled.registry.parent2.after)
	)

	local spec_lib = require("yap.spec")
	local unsupported = spec_lib.compile({
		{ import = "my.plugins" },
		{ specs = { { "author/x" } } },
	})
	assert(vim.tbl_count(unsupported.registry) == 0, "unsupported-only specs registered plugins")
	local ids = {}
	for _, d in ipairs(unsupported.diagnostics) do
		if d.id == "yap-020" then
			ids[d.id] = (ids[d.id] or 0) + 1
		end
	end
	assert((ids["yap-020"] or 0) == 2, "missing yap-020 diagnostics: " .. vim.inspect(unsupported.diagnostics))
	local with_source = spec_lib.compile({ { "author/x", name = "x", import = "my.plugins" } })
	assert(with_source.registry.x, "sourced spec with import was dropped")
	assert(
		#with_source.diagnostics == 1 and with_source.diagnostics[1].id == "yap-020",
		"import diagnostic missing: " .. vim.inspect(with_source.diagnostics)
	)
end)

test("compile: disabled/throwing function triggers and key route cancellation", function()
	local calls = 0
	local compiled = yap.compile({
		{
			"author/disabled-event",
			name = "disabled-event",
			enabled = false,
			event = function()
				calls = calls + 1
				return "User YapDisabledFn"
			end,
		},
		{
			"author/disabled-cmd",
			name = "disabled-cmd",
			cond = false,
			cmd = function()
				calls = calls + 1
				return "YapDisabledFnCmd"
			end,
		},
		{
			"author/enabled-cmd",
			name = "enabled-cmd",
			cmd = function()
				return "YapEnabledFnCmd"
			end,
		},
	})
	assert(calls == 0, "statically disabled trigger functions executed")
	assert(compiled.routes.events.User == nil, "disabled event route registered")
	assert(compiled.routes.cmds.YapDisabledFnCmd == nil, "disabled cmd route registered")
	assert(vim.tbl_contains(compiled.routes.cmds.YapEnabledFnCmd or {}, "enabled-cmd"), "valid cmd route missing")
	assert(compiled.registry["disabled-event"].pack_kind == "opt", "disabled function trigger must stay lazy")

	local ok, thrown = pcall(yap.compile, {
		{
			"author/throwfn",
			name = "throwfn",
			cmd = function()
				error("boom")
			end,
			ft = function()
				return "throwft"
			end,
		},
		{
			"author/goodfn",
			name = "goodfn",
			cmd = function()
				return "YapGoodFnCmd"
			end,
		},
	})
	assert(ok, tostring(thrown))
	local msg = table.concat(
		vim.tbl_map(function(d)
			return d.message or d.detail or ""
		end, thrown.diagnostics),
		"\n"
	)
	assert(msg:find("cmd trigger function failed:") and msg:find("boom"), "throw warning missing: " .. msg)
	assert(vim.tbl_contains(thrown.routes.fts.throwft or {}, "throwfn"), "sibling valid trigger lost")
	assert(vim.tbl_contains(thrown.routes.cmds.YapGoodFnCmd or {}, "goodfn"), "other plugin trigger lost")

	-- Equivalent lhs cancellation: <C-h> and <c-H> address the same key.
	local cancelled = yap.compile({
		{
			"author/key-equiv",
			name = "key-equiv",
			keys = { { "<C-h>", rhs = "x" }, { "<c-H>", rhs = false } },
		},
	})
	assert(cancelled.routes.keys["<C-h>"] == nil and cancelled.routes.keys["<c-H>"] == nil, "equivalent lhs not canceled")

	-- rhs=false cancels only this plugin's own binding (lazy.nvim resolves keys per plugin), not another plugin's.
	local fn_not_canceled = yap.compile({
		{
			"author/fn-key",
			name = "fn-key",
			keys = function()
				return "<F5>"
			end,
		},
		{ "author/static-false", name = "static-false", keys = { { "<F5>", rhs = false } } },
	})
	assert(
		vim.tbl_contains((fn_not_canceled.routes.keys["<F5>"] or {})[1].ids or {}, "fn-key"),
		"other plugin's false canceled a function key"
	)
	local static_not_canceled = yap.compile({
		{ "author/static-key", name = "static-key", keys = { "<F5>" } },
		{ "author/static-false", name = "static-false", keys = { { "<F5>", rhs = false } } },
	})
	assert(
		vim.tbl_contains((static_not_canceled.routes.keys["<F5>"] or {})[1].ids or {}, "static-key"),
		"other plugin's false canceled a static key"
	)

	-- Mixed function/static declaration order within one plugin's key list for rhs=false cancellation.
	local canceled_mixed = yap.compile({
		{
			"author/mixed-fn-false",
			name = "mixed-fn-false",
			keys = {
				{ "<F9>", rhs = function() end },
				{ "<F9>", rhs = false },
			},
		},
	})
	assert(canceled_mixed.routes.keys["<F9>"] == nil, "later false did not cancel function rhs binding")
	local readded_mixed = yap.compile({
		{
			"author/mixed-false-fn",
			name = "mixed-false-fn",
			keys = {
				{ "<F9>", rhs = false },
				{ "<F9>", rhs = function() end },
			},
		},
	})
	assert(
		vim.tbl_contains((readded_mixed.routes.keys["<F9>"] or {})[1].ids or {}, "mixed-false-fn"),
		"later function rhs binding did not re-add canceled key"
	)
	local canceled_fn_list = yap.compile({
		{
			"author/mixed-list",
			name = "mixed-list",
			keys = function()
				return {
					{ "<F9>", rhs = function() end },
					{ "<F9>", rhs = false },
				}
			end,
		},
	})
	assert(canceled_fn_list.routes.keys["<F9>"] == nil, "later false did not cancel function trigger list entry")

	-- Statically disabled plugin options/rhs must not leak onto an active shared key.
	local shared = yap.compile({
		{
			"author/disabled-key",
			name = "disabled-key",
			enabled = false,
			keys = { { "<F6>", rhs = "BAD", desc = "BAD" } },
		},
		{ "author/active-key", name = "active-key", keys = { { "<F6>", rhs = "GOOD", desc = "GOOD" } } },
	})
	local variants = shared.routes.keys["<F6>"] or {}
	assert(#variants == 1, "disabled key variant leaked: " .. vim.inspect(variants))
	assert(
		variants[1].rhs == "GOOD" and variants[1].desc == "GOOD" and vim.deep_equal(variants[1].ids, { "active-key" }),
		"disabled key options leaked: " .. vim.inspect(variants)
	)
	local not_canceled = yap.compile({
		{ "author/active-key2", name = "active-key2", keys = { "<F7>" } },
		{ "author/disabled-false", name = "disabled-false", enabled = false, keys = { { "<F7>", rhs = false } } },
	})
	assert(not_canceled.routes.keys["<F7>"] ~= nil, "disabled plugin false canceled active key")

	-- Dynamic (function verdict) disabled plugin options/rhs must not leak in plan grouping either.
	local disabled_dir = new_dir("keys-dyn-disabled")
	local active_dir = new_dir("keys-dyn-active")
	write(vim.fs.joinpath(disabled_dir, "plugin/plugin.lua"), "vim.g.keys_dyn_disabled = true\n")
	write(vim.fs.joinpath(active_dir, "plugin/plugin.lua"), "vim.g.keys_dyn_active = (vim.g.keys_dyn_active or 0) + 1\n")
	run_child(
		"keys-dynamic-disabled-options",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'dyn-disabled', cond = function() return false end, keys = { { '<F8>', rhs = function() vim.g.keys_dyn_bad = true end, desc = 'BAD' } } },"):format(
				disabled_dir
			),
			("  { dir = %q, name = 'dyn-active', keys = { { '<F8>', rhs = function() vim.g.keys_dyn_rhs = true end, desc = 'GOOD' } } },"):format(
				active_dir
			),
			"})",
		}, "\n"),
		table.concat({
			"local map = vim.fn.maparg('<F8>', 'n', false, true)",
			"assert(map.desc == 'GOOD', 'disabled desc leaked: ' .. tostring(map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F8>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_dyn_active == 1, 'active plugin did not load')",
			"assert(vim.g.keys_dyn_rhs == true, 'active rhs did not run')",
			"assert(vim.g.keys_dyn_bad == nil, 'disabled rhs ran')",
		}, "\n")
	)
end)

test("semver: wildcard hyphen ranges, prerelease upper bounds and strict string candidates", function()
	local semver = require("yap.internal.semver")
	local function range(spec)
		return semver.to_semver_range(spec)
	end

	local one_star = range("1 - *")
	assert(one_star:has("1.0.0") and one_star:has("2.5.0"), "1 - * lower/unbounded failed")
	assert(not one_star:has("0.9.9"), "1 - * included below lower bound")
	assert(not one_star:has("1.0.0-alpha"), "1 - * included prerelease without lower prerelease")

	local star_one = range("* - 1")
	assert(star_one:has("0.9.9") and star_one:has("1.9.9"), "* - 1 range failed")
	assert(not star_one:has("2.0.0"), "* - 1 included partial upper major")

	local partial_star = range("1.2 - *")
	assert(partial_star:has("1.2.0") and partial_star:has("2.0.0"), "1.2 - * failed")
	assert(not partial_star:has("1.1.9"), "1.2 - * included below lower bound")
	assert(range("1 - x"):has("2.0.0"), "1 - x failed")
	assert(range("* - *"):has("0.0.0") and range("* - *"):has("5.0.0"), "* - * failed")

	-- Both lazy.nvim and Neovim treat the hyphen upper bound as exclusive (`to`).
	local hyphen_upper = range("1.2.3 - 2.0.0")
	assert(hyphen_upper:has("1.2.3") and hyphen_upper:has("1.2.4"), "hyphen range missing lower versions")
	assert(not hyphen_upper:has("2.0.0"), "exclusive hyphen upper bound was included")
	assert(not hyphen_upper:has("2.0.1"), "hyphen range included above upper bound")
	local partial_upper = range("1.2 - 2")
	assert(partial_upper:has("2.9.9"), "partial hyphen upper excluded 2.x")
	assert(not partial_upper:has("3.0.0"), "partial hyphen upper included next major")

	-- lazy.nvim parity: candidate prerelease must equal the lower bound's prerelease tag; the upper bound is exclusive.
	local prerelease = range("1.2.3-alpha - 2.0.0-alpha")
	assert(prerelease:has("1.2.3-alpha"), "prerelease hyphen lower bound failed")
	assert(not prerelease:has("2.0.0-alpha"), "exclusive prerelease hyphen upper bound was included")
	assert(not prerelease:has("2.0.0-beta") and not prerelease:has("2.0.0"), "prerelease parity mismatch")
	local stable_lower = range("1.2.3 - 2.0.0-alpha")
	assert(stable_lower:has("1.2.3"), "stable lower bound missing")
	assert(not stable_lower:has("2.0.0-alpha") and not stable_lower:has("2.0.0"), "stable lower accepted prerelease")

	-- Neovim intentionally clears the prerelease tag on computed ^/~ upper bounds (`~1.2.3-rc` => <1.3.0), while
	-- lazy.nvim retains it on the upper bound; the exact upper prerelease therefore matches here but not in lazy.nvim.
	local tilde_pre = range("~1.2.3-alpha")
	assert(tilde_pre:has("1.2.9-alpha"), "tilde prerelease lower range failed")
	assert(tilde_pre:has("1.3.0-alpha"), "Neovim clears prerelease on ~ upper bound")
	assert(not tilde_pre:has("1.3.0"), "tilde upper accepted stable release with prerelease lower")
	local caret_pre = range("^1.2.3-alpha")
	assert(caret_pre:has("1.2.9-alpha"), "caret prerelease lower range failed")
	assert(caret_pre:has("2.0.0-alpha"), "Neovim clears prerelease on ^ upper bound")
	assert(not caret_pre:has("2.0.0"), "caret upper accepted stable release with prerelease lower")

	-- String candidates use strict full-semver parsing; only an optional v/V prefix is accepted.
	local caret = range("^1.2.3")
	assert(caret:has("1.2.3") and caret:has("v1.2.3") and caret:has("V1.2.3"), "valid string candidates rejected")
	for _, bad in ipairs({
		"1.2.3junk",
		"1.2.3.4",
		"1.2",
		" 1.2.3",
		"1.02.3",
		"abc123",
		"1.2.4-alpha",
	}) do
		assert(not caret:has(bad), "non-strict string candidate accepted: " .. bad)
	end
	assert(not caret:has(42) and not caret:has(nil), "non-version candidates should be false")
	assert(caret:has(vim.version.parse("1.2.3")), "Version object candidate rejected")

	-- Version tokens have at most three components, even when wildcards are involved.
	for _, bad in ipairs({ "1.2.3.*", "1.2.*.*", "*.*.*.*" }) do
		local ok = pcall(range, bad)
		assert(not ok, "over-long wildcard range accepted: " .. bad)
	end

	-- "<" / "<=" have no lower-bound prerelease, so stable candidates below the bound match.
	local strict_lt = range("<1.2.3-alpha")
	assert(strict_lt:has("1.2.2"), "strict upper bound rejected stable version")
	assert(
		not strict_lt:has("1.2.3-alpha") and not strict_lt:has("1.2.2-alpha"),
		"strict upper bound accepted prerelease"
	)
	local inclusive_le = range("<=1.2.3-alpha")
	assert(inclusive_le:has("1.2.2"), "inclusive upper bound rejected stable version")
	assert(inclusive_le:has("1.2.3-alpha"), "inclusive upper bound rejected its own prerelease")
	assert(not inclusive_le:has("1.2.3-beta"), "inclusive upper bound accepted another prerelease")
end)

---------------------------------------------------------------------------
test("compile: function cond and enabled treat nil as disabled", function()
	local a = new_dir("verdict-cond-nil")
	local b = new_dir("verdict-enabled-nil")
	local c = new_dir("verdict-truthy")
	local compiled = yap.compile({
		{
			dir = a,
			name = "verdict-cond-nil",
			cond = function()
				return nil
			end,
		},
		{
			dir = b,
			name = "verdict-enabled-nil",
			enabled = function()
				return nil
			end,
		},
		{
			dir = c,
			name = "verdict-truthy",
			cond = function()
				return 1
			end,
			enabled = function()
				return "yes"
			end,
		},
	})
	local enabled_ok, cond_ok = require("yap.plan").resolve_verdicts(compiled.registry, "/tmp/yap-unused")
	assert(cond_ok["verdict-cond-nil"] == false, "cond returning nil stayed enabled")
	assert(enabled_ok["verdict-enabled-nil"] == false, "enabled returning nil stayed enabled")
	assert(enabled_ok["verdict-truthy"] == true and cond_ok["verdict-truthy"] == true, "truthy verdict lost")
end)

test("startup: eager managed start package with keys restores declared rhs", function()
	local repo = make_repo("start-keys-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-start-keys"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	yap.sync()
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/demo")) == 1, "not installed under start/")

	run_child(
		"start-keys",
		("yap.setup({ { url = 'file://%s', name = 'demo', lazy = false, keys = { { '<F6>', rhs = function() vim.g.start_key_rhs = (vim.g.start_key_rhs or 0) + 1 end } } } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"local map = vim.fn.maparg('<F6>', 'n', false, true)",
			"assert(map.callback ~= nil or map.rhs ~= nil, 'declared key mapping missing: ' .. vim.inspect(map))",
			"assert(map.desc ~= 'yap: load on key', 'trigger map stayed installed: ' .. tostring(map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.start_key_rhs == 1, 'rhs count ' .. tostring(vim.g.start_key_rhs))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"assert(vim.g.start_key_rhs == 2, 'declared rhs did not stay mapped')",
			"assert(vim.g.demo_plugin == 1, 'second press reloaded plugin')",
		}, "\n"),
		nil,
		15000
	)
end)

test("startup: lazy=false module triggers run config exactly once", function()
	local single = new_dir("module-single")
	local array = new_dir("module-array")
	write(vim.fs.joinpath(single, "plugin/plugin.lua"), "vim.g.mod_single_plugin = (vim.g.mod_single_plugin or 0) + 1\n")
	write(vim.fs.joinpath(single, "lua/modone.lua"), "return { value = 'one' }\n")
	write(vim.fs.joinpath(array, "plugin/plugin.lua"), "vim.g.mod_array_plugin = (vim.g.mod_array_plugin or 0) + 1\n")
	write(vim.fs.joinpath(array, "lua/modtwo.lua"), "return { value = 'two' }\n")
	write(vim.fs.joinpath(array, "lua/modthree.lua"), "return { value = 'three' }\n")
	run_child(
		"module-config-once",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'mod-single', lazy = false, module = 'modone', config = function() vim.g.mod_single_config = (vim.g.mod_single_config or 0) + 1 end },"):format(
				single
			),
			("  { dir = %q, name = 'mod-array', lazy = false, module = { 'modtwo', 'modthree' }, config = function() vim.g.mod_array_config = (vim.g.mod_array_config or 0) + 1 end },"):format(
				array
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.mod_single_plugin == 1, 'single plugin count ' .. tostring(vim.g.mod_single_plugin))",
			"assert(vim.g.mod_single_config == 1, 'single config count ' .. tostring(vim.g.mod_single_config))",
			"assert(vim.g.mod_array_plugin == 1, 'array plugin count ' .. tostring(vim.g.mod_array_plugin))",
			"assert(vim.g.mod_array_config == 1, 'array config count ' .. tostring(vim.g.mod_array_config))",
		}, "\n")
	)
end)

test("startup: event fired during init replays to the plugin handler", function()
	local dir = new_dir("init-event")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_event_plugin = (vim.g.init_event_plugin or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapInitEventGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('User', { group = g, pattern = 'YapInitEvent', callback = function(ev)",
			"  vim.g.init_event_handler = (vim.g.init_event_handler or 0) + 1",
			"  vim.g.init_event_data = ev.data",
			"end })",
		}, "\n")
	)
	run_child(
		"init-event",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-event', event = 'User YapInitEvent' } })"):format(dir),
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapInitEvent', data = { k = 1 } })",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_event_plugin == 1, 'plugin count ' .. tostring(vim.g.init_event_plugin))",
			"assert(vim.g.init_event_handler == 1, 'handler count ' .. tostring(vim.g.init_event_handler))",
			"assert(vim.g.init_event_data and vim.g.init_event_data.k == 1, 'replay data lost')",
		}, "\n")
	)
end)

test("startup: key fired during init replays after plugin files exist", function()
	local dir = new_dir("init-key")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_key_plugin = (vim.g.init_key_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapInitKeyPluginCmd', function() vim.g.init_key_cmd_ran = true end, { force = true })",
		}, "\n")
	)
	run_child(
		"init-key",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-key', keys = { { '<F6>', rhs = function()"):format(dir),
			"  vim.g.init_key_rhs = (vim.g.init_key_rhs or 0) + 1",
			"  vim.g.init_key_saw_plugin = vim.g.init_key_plugin",
			"  vim.g.init_key_saw_cmd = vim.fn.exists(':YapInitKeyPluginCmd')",
			"end } } } })",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_key_plugin == 1, 'plugin count ' .. tostring(vim.g.init_key_plugin))",
			"assert(vim.g.init_key_rhs == 1, 'rhs count ' .. tostring(vim.g.init_key_rhs))",
			"assert(vim.g.init_key_saw_plugin == 1, 'rhs ran before plugin files: ' .. tostring(vim.g.init_key_saw_plugin))",
			"assert(vim.g.init_key_saw_cmd == 2, 'rhs ran before plugin command existed: ' .. tostring(vim.g.init_key_saw_cmd))",
		}, "\n"),
		nil,
		15000
	)
end)

test("startup: colorscheme during init sources plugin files before colors file", function()
	local dir = new_dir("init-colorscheme")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_color_plugin = (vim.g.init_color_plugin or 0) + 1",
			"vim.g.init_color_order = (vim.g.init_color_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "colors/initcolor.lua"),
		table.concat({
			"vim.g.init_color_file = (vim.g.init_color_file or 0) + 1",
			"vim.g.init_color_order = (vim.g.init_color_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.init_color_after = (vim.g.init_color_after or 0) + 1",
			"vim.g.init_color_order = (vim.g.init_color_order or '') .. 'A'",
		}, "\n")
	)
	run_child(
		"init-colorscheme",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-color', lazy = true, config = function()"):format(dir),
			"  vim.g.init_color_config = (vim.g.init_color_config or 0) + 1",
			"  vim.g.init_color_order = (vim.g.init_color_order or '') .. 'c'",
			"end } })",
			"local ok, err = pcall(vim.cmd, 'colorscheme initcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_color_plugin == 1, 'plugin count ' .. tostring(vim.g.init_color_plugin))",
			"assert(vim.g.init_color_file == 1, 'colors file count ' .. tostring(vim.g.init_color_file))",
			"assert(vim.g.init_color_after == 1, 'after count ' .. tostring(vim.g.init_color_after))",
			"assert(vim.g.init_color_config == 1, 'config count ' .. tostring(vim.g.init_color_config))",
			"local order = vim.g.init_color_order or ''",
			"assert(order == 'PCAc', 'order ' .. order)",
		}, "\n")
	)
end)

test("startup: colorscheme during init loads managed opt plugin before colors file", function()
	local repo = new_dir("init-color-managed-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(
		vim.fs.joinpath(repo, "plugin/plugin.lua"),
		table.concat({
			"vim.g.managed_init_color_plugin = (vim.g.managed_init_color_plugin or 0) + 1",
			"vim.g.managed_init_color_order = (vim.g.managed_init_color_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(repo, "colors/managedinitcolor.lua"),
		table.concat({
			"vim.g.managed_init_color_file = (vim.g.managed_init_color_file or 0) + 1",
			"vim.g.managed_init_color_order = (vim.g.managed_init_color_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(repo, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.managed_init_color_after = (vim.g.managed_init_color_after or 0) + 1",
			"vim.g.managed_init_color_order = (vim.g.managed_init_color_order or '') .. 'A'",
		}, "\n")
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "initial" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-init-color-managed"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "managed-color", lazy = true } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))

	run_child(
		"init-color-managed",
		table.concat({
			("yap.setup({ { url = 'file://%s', name = 'managed-color', lazy = true, config = function()"):format(repo),
			"  vim.g.managed_init_color_config = (vim.g.managed_init_color_config or 0) + 1",
			"  vim.g.managed_init_color_order = (vim.g.managed_init_color_order or '') .. 'c'",
			("end } }, { pack_dir = %q })"):format(pack_dir),
			"local ok, err = pcall(vim.cmd, 'colorscheme managedinitcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.managed_init_color_plugin == 1, 'plugin count ' .. tostring(vim.g.managed_init_color_plugin))",
			"assert(vim.g.managed_init_color_file == 1, 'colors count ' .. tostring(vim.g.managed_init_color_file))",
			"assert(vim.g.managed_init_color_after == 1, 'after count ' .. tostring(vim.g.managed_init_color_after))",
			"assert(vim.g.managed_init_color_config == 1, 'config count ' .. tostring(vim.g.managed_init_color_config))",
			"local order = vim.g.managed_init_color_order or ''",
			"assert(order == 'PCAc', 'order ' .. order)",
		}, "\n")
	)
end)

test("startup: missing managed plugin recovers after sync and reload", function()
	local repo = make_repo("reload-recover", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-reload-recover"), "pack", "yap")
	run_child(
		"reload-recover",
		table.concat({
			"vim.g.reload_recover_notes = ''",
			"vim.notify = function(msg) vim.g.reload_recover_notes = vim.g.reload_recover_notes .. tostring(msg) .. '\\n' end",
			("yap.setup({ { url = 'file://%s', name = 'demo', config = function() vim.g.reload_recover_config = (vim.g.reload_recover_config or 0) + 1 end } }, { pack_dir = %q })"):format(
				repo,
				pack_dir
			),
		}, "\n"),
		table.concat({
			"assert(vim.g.reload_recover_config == nil, 'missing plugin config ran')",
			"assert((vim.g.reload_recover_notes or ''):find('not installed'), 'missing warning absent: ' .. tostring(vim.g.reload_recover_notes))",
			"local report = yap.sync()",
			"assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))",
			"yap.reload()",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.reload_recover_config == 1, 'config count ' .. tostring(vim.g.reload_recover_config))",
		}, "\n")
	)
end)

test("startup: reload preserves plugin mapping when yap mapping had desc=nil", function()
	local dir = new_dir("reload-key-desc")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.reload_key_plugin = (vim.g.reload_key_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapReloadKeyLoad', function() vim.g.reload_key_cmd = true end, { force = true })",
			"vim.keymap.set('n', '<F5>', function() vim.g.reload_key_plugin_map = (vim.g.reload_key_plugin_map or 0) + 1 end)",
		}, "\n")
	)
	run_child(
		"reload-key-desc",
		("yap.setup({ { dir = %q, name = 'reload-key-desc', cmd = 'YapReloadKeyLoad', keys = { { '<F5>', rhs = 'ihi' } } } })"):format(
			dir
		),
		table.concat({
			"vim.cmd('YapReloadKeyLoad')",
			"assert(vim.g.reload_key_plugin == 1, 'plugin did not load')",
			("yap.reload({ { dir = %q, name = 'reload-key-desc', cmd = 'YapReloadKeyLoad' } })"):format(dir),
			"local map = vim.fn.maparg('<F5>', 'n', false, true)",
			"assert(map.callback ~= nil, 'reload deleted plugin mapping: ' .. vim.inspect(map))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.reload_key_plugin_map == 1, 'plugin mapping did not run')",
		}, "\n")
	)
end)

test("startup: reload does not rerun init or re-emit VeryLazy", function()
	local dir = new_dir("reload-once")
	run_child(
		"reload-once",
		"",
		table.concat({
			"vim.g.reload_init_count = 0",
			"vim.g.reload_vl_count = 0",
			"vim.api.nvim_create_autocmd('User', { pattern = 'VeryLazy', callback = function() vim.g.reload_vl_count = vim.g.reload_vl_count + 1 end })",
			("yap.setup({ { dir = %q, name = 'reload-once', lazy = true, init = function() vim.g.reload_init_count = vim.g.reload_init_count + 1 end } })"):format(
				dir
			),
			"yap.reload()",
			"assert(vim.g.reload_init_count == 1, 'init count ' .. tostring(vim.g.reload_init_count))",
			"assert(vim.g.reload_vl_count == 1, 'VeryLazy count ' .. tostring(vim.g.reload_vl_count))",
		}, "\n")
	)
end)

test("startup: startup reload cancels disabled pending config", function()
	local dir = new_dir("reload-pending-disabled")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.reload_pending_plugin = (vim.g.reload_pending_plugin or 0) + 1\n"
	)
	run_child(
		"reload-pending-disabled",
		table.concat({
			"yap_pending = nil",
			"vim.g.reload_pending_old = 0",
			"vim.g.reload_pending_new = 0",
			("yap.setup({ { dir = %q, name = 'reload-pending', config = function() vim.g.reload_pending_old = vim.g.reload_pending_old + 1 end } })"):format(
				dir
			),
			("yap.reload({ { dir = %q, name = 'reload-pending', cond = false, config = function() vim.g.reload_pending_new = vim.g.reload_pending_new + 1 end } })"):format(
				dir
			),
		}, "\n"),
		table.concat({
			"assert(vim.g.reload_pending_old == 0, 'old pending config ran')",
			"assert(vim.g.reload_pending_new == 0, 'new disabled config ran')",
		}, "\n")
	)
end)

test("startup: local plugin sharing id with managed package skips managed manifest after/plugin", function()
	local repo = new_dir("local-same-id-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(
		vim.fs.joinpath(repo, "plugin/plugin.lua"),
		"vim.g.managed_same_plugin = (vim.g.managed_same_plugin or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(repo, "after/plugin/managed.lua"),
		"vim.g.managed_same_after = (vim.g.managed_same_after or 0) + 1\n"
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "initial" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-local-same-id"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "same-id", lazy = true } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))

	local local_dir = new_dir("local-same-id")
	write(
		vim.fs.joinpath(local_dir, "plugin/plugin.lua"),
		"vim.g.local_same_plugin = (vim.g.local_same_plugin or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(local_dir, "after/plugin/local.lua"),
		"vim.g.local_same_after = (vim.g.local_same_after or 0) + 1\n"
	)
	run_child(
		"local-same-id",
		("yap.setup({ { dir = %q, name = 'same-id', event = 'User LocalSameId' } }, { pack_dir = %q })"):format(
			local_dir,
			pack_dir
		),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'LocalSameId' })",
			"assert(vim.g.local_same_plugin == 1, 'local plugin count ' .. tostring(vim.g.local_same_plugin))",
			"assert(vim.g.local_same_after == 1, 'local after count ' .. tostring(vim.g.local_same_after))",
			"assert(vim.g.managed_same_after == nil, 'managed manifest after file was used')",
		}, "\n")
	)
end)

test("startup: missing local plugin warns, fails and recovers on reload", function()
	local missing_dir = vim.fs.joinpath(new_dir("local-missing"), "gone")
	run_child(
		"local-missing",
		"",
		table.concat({
			"vim.g.local_missing_notes = ''",
			"vim.notify = function(msg) vim.g.local_missing_notes = vim.g.local_missing_notes .. tostring(msg) .. '\\n' end",
			("yap.setup({ { dir = %q, name = 'local-missing', config = function() vim.g.local_missing_config = (vim.g.local_missing_config or 0) + 1 end } })"):format(
				missing_dir
			),
			"assert(vim.g.local_missing_config == nil, 'missing local config ran')",
			"assert((vim.g.local_missing_notes or ''):find('not installed'), 'missing local warning absent: ' .. tostring(vim.g.local_missing_notes))",
			("vim.fn.mkdir(%q .. '/plugin', 'p')"):format(missing_dir),
			("vim.fn.writefile({ 'vim.g.local_missing_plugin = (vim.g.local_missing_plugin or 0) + 1' }, %q .. '/plugin/plugin.lua')"):format(
				missing_dir
			),
			"yap.reload()",
			"assert(vim.g.local_missing_plugin == 1, 'recovered plugin count ' .. tostring(vim.g.local_missing_plugin))",
			"assert(vim.g.local_missing_config == 1, 'recovered config count ' .. tostring(vim.g.local_missing_config))",
		}, "\n")
	)
end)

test("startup: local ft dependency sources before eager dependent", function()
	local dep = new_dir("local-ft-dep-order")
	local parent = new_dir("local-ft-parent-order")
	write(vim.fs.joinpath(dep, "plugin/plugin.lua"), "vim.g.local_ft_order = (vim.g.local_ft_order or '') .. 'D'\n")
	write(vim.fs.joinpath(parent, "plugin/plugin.lua"), "vim.g.local_ft_order = (vim.g.local_ft_order or '') .. 'P'\n")
	run_child(
		"local-ft-dep-order",
		table.concat({
			"vim.cmd('enew | setfiletype yapftdeporder')",
			"yap.setup({",
			("  { dir = %q, name = 'ft-order-parent', dependencies = { 'ft-order-dep' }, config = function() vim.g.local_ft_config = (vim.g.local_ft_config or '') .. 'P' end },"):format(
				parent
			),
			("  { dir = %q, name = 'ft-order-dep', ft = 'yapftdeporder', config = function() vim.g.local_ft_config = (vim.g.local_ft_config or '') .. 'D' end },"):format(
				dep
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.local_ft_order == 'DP', 'source order ' .. tostring(vim.g.local_ft_order))",
			"assert(vim.g.local_ft_config == 'DP', 'config order ' .. tostring(vim.g.local_ft_config))",
		}, "\n")
	)
end)

test("startup: ft trigger patterns support comma lists and globs", function()
	local comma = new_dir("ft-pattern-comma")
	local glob = new_dir("ft-pattern-glob")
	local other = new_dir("ft-pattern-other")
	write(vim.fs.joinpath(comma, "plugin/plugin.lua"), "vim.g.ft_comma_loaded = (vim.g.ft_comma_loaded or 0) + 1\n")
	write(vim.fs.joinpath(glob, "plugin/plugin.lua"), "vim.g.ft_glob_loaded = (vim.g.ft_glob_loaded or 0) + 1\n")
	write(vim.fs.joinpath(other, "plugin/plugin.lua"), "vim.g.ft_other_loaded = (vim.g.ft_other_loaded or 0) + 1\n")
	run_child(
		"ft-patterns",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'ft-comma', ft = 'lua,vim' },"):format(comma),
			("  { dir = %q, name = 'ft-glob', ft = 'lua*' },"):format(glob),
			("  { dir = %q, name = 'ft-other', ft = 'python*' },"):format(other),
			"})",
		}, "\n"),
		table.concat({
			"vim.bo.filetype = 'lua'",
			"assert(vim.g.ft_comma_loaded == 1, 'comma ft list did not match: ' .. tostring(vim.g.ft_comma_loaded))",
			"assert(vim.g.ft_glob_loaded == 1, 'glob ft did not match: ' .. tostring(vim.g.ft_glob_loaded))",
			"assert(vim.g.ft_other_loaded == nil, 'unrelated glob matched')",
		}, "\n")
	)
end)

test("startup: event replay attaches data to the triggering event", function()
	local dir = new_dir("event-replay-data")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.replay_data_plugin = (vim.g.replay_data_plugin or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapReplayDataGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('BufReadPost', { group = g, pattern = '*', callback = function(ev)",
			"  vim.g.replay_data_seen = ev.data",
			"end })",
		}, "\n")
	)
	run_child(
		"event-replay-data",
		("yap.setup({ { dir = %q, name = 'event-replay-data', event = 'BufReadPost' } })"):format(dir),
		table.concat({
			"vim.api.nvim_exec_autocmds('BufReadPost', { pattern = '*', data = { k = 42 }, modeline = false })",
			"assert(vim.g.replay_data_plugin == 1, 'plugin count ' .. tostring(vim.g.replay_data_plugin))",
			"local data = vim.g.replay_data_seen",
			"assert(type(data) == 'table' and data.k == 42, 'triggering event data lost: ' .. vim.inspect(data))",
		}, "\n")
	)
end)

test("startup: local plugin path with glob and source magic characters loads files", function()
	local dir = new_dir("path-$HOME#hash%pct,comma[1]{a}")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.special_plugin = (vim.g.special_plugin or 0) + 1\n")
	write(vim.fs.joinpath(dir, "ftdetect/plugin.lua"), "vim.g.special_ftdetect = (vim.g.special_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.special_after = (vim.g.special_after or 0) + 1\n")
	run_child(
		"special-path",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'special-path', event = 'User YapSpecialPath', config = function() vim.g.special_config = (vim.g.special_config or 0) + 1 end },"):format(
				dir
			),
			"})",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapSpecialPath' })",
			"assert(vim.g.special_plugin == 1, 'plugin count ' .. tostring(vim.g.special_plugin))",
			"assert(vim.g.special_ftdetect == 1, 'ftdetect count ' .. tostring(vim.g.special_ftdetect))",
			"assert(vim.g.special_after == 1, 'after/plugin count ' .. tostring(vim.g.special_after))",
			"assert(vim.g.special_config == 1, 'config count ' .. tostring(vim.g.special_config))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal dir missing from runtimepath')"):format(
				dir
			),
		}, "\n")
	)
end)

test("startup: lazy ft trigger sources ftdetect from a special-character path", function()
	local dir = new_dir("ftdetect-special-$HOME#h%p,comma[1]{a}")
	write(
		vim.fs.joinpath(dir, "ftdetect/plugin.lua"),
		"vim.filetype.add({ extension = { yapftspecial = 'yapftspecial' } })\n"
	)
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.special_ft_plugin = (vim.g.special_ft_plugin or 0) + 1\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.special_ft_after = (vim.g.special_ft_after or 0) + 1\n")
	local target = vim.fs.joinpath(TMP, "ftdetect-special-target.yapftspecial")
	write(target, "x")
	run_child(
		"ftdetect-special",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'ftdetect-special', ft = 'yapftspecial', config = function() vim.g.special_ft_config = (vim.g.special_ft_config or 0) + 1 end },"):format(
				dir
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.bo.filetype == 'yapftspecial', 'filetype ' .. tostring(vim.bo.filetype))",
			"assert(vim.g.special_ft_plugin == 1, 'plugin count ' .. tostring(vim.g.special_ft_plugin))",
			"assert(vim.g.special_ft_after == 1, 'after count ' .. tostring(vim.g.special_ft_after))",
			"assert(vim.g.special_ft_config == 1, 'config count ' .. tostring(vim.g.special_ft_config))",
		}, "\n"),
		{ target }
	)
end)

test("startup: deferred local rtp batching escapes comma and env paths", function()
	local special = new_dir("batch-special-$HOME#h%p,comma[1]{a}")
	local plain = new_dir("batch-plain")
	vim.fn.mkdir(vim.fs.joinpath(special, "after"), "p")
	local function rtp_escape(path)
		return (path:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$])", "\\%1"))
	end
	local expected_prefix = table.concat({
		rtp_escape(special),
		rtp_escape(special .. "/after"),
		rtp_escape(plain),
	}, ",")
	run_child(
		"batch-special-rtp",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'batch-special', priority = 100 },"):format(special),
			("  { dir = %q, name = 'batch-plain', priority = 10 },"):format(plain),
			"})",
			"vim.g.rtp_after_setup = vim.o.runtimepath",
		}, "\n"),
		table.concat({
			("local expected = %q"):format(expected_prefix),
			"assert(",
			"  vim.g.rtp_after_setup:sub(1, #expected) == expected,",
			"  'escaped rtp prefix ' .. vim.g.rtp_after_setup",
			")",
			"local paths = vim.api.nvim_list_runtime_paths()",
			("assert(vim.tbl_contains(paths, %q), 'literal special dir missing')"):format(special),
			("assert(vim.tbl_contains(paths, %q), 'literal special after dir missing')"):format(special .. "/after"),
			("assert(vim.tbl_contains(paths, %q), 'literal plain dir missing')"):format(plain),
		}, "\n")
	)
end)

test("startup: colorscheme during init sources plugin files from a comma/source-magic path", function()
	local dir = new_dir("init-color-special-#h%p,comma")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_special_color_plugin = (vim.g.init_special_color_plugin or 0) + 1",
			"vim.g.init_special_color_order = (vim.g.init_special_color_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "colors/specialcolor.lua"),
		table.concat({
			"vim.g.init_special_color_file = (vim.g.init_special_color_file or 0) + 1",
			"vim.g.init_special_color_order = (vim.g.init_special_color_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.init_special_color_after = (vim.g.init_special_color_after or 0) + 1",
			"vim.g.init_special_color_order = (vim.g.init_special_color_order or '') .. 'A'",
		}, "\n")
	)
	run_child(
		"init-color-special",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-color-special', lazy = true, config = function()"):format(dir),
			"  vim.g.init_special_color_config = (vim.g.init_special_color_config or 0) + 1",
			"  vim.g.init_special_color_order = (vim.g.init_special_color_order or '') .. 'c'",
			"end } })",
			"local ok, err = pcall(vim.cmd, 'colorscheme specialcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_special_color_plugin == 1, 'plugin count ' .. tostring(vim.g.init_special_color_plugin))",
			"assert(vim.g.init_special_color_file == 1, 'colors file count ' .. tostring(vim.g.init_special_color_file))",
			"assert(vim.g.init_special_color_after == 1, 'after count ' .. tostring(vim.g.init_special_color_after))",
			"assert(vim.g.init_special_color_config == 1, 'config count ' .. tostring(vim.g.init_special_color_config))",
			"local order = vim.g.init_special_color_order or ''",
			"assert(order == 'PCAc', 'order ' .. order)",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'dir missing after colorscheme restore')"):format(
				dir
			),
		}, "\n")
	)
end)

test("startup: silent suppresses init, config, enabled and cond warnings", function()
	local quiet = new_dir("silent-hooks")
	local loud = new_dir("loud-hooks")
	write(vim.fs.joinpath(quiet, "plugin/plugin.lua"), "vim.g.silent_hooks_plugin = true\n")
	write(vim.fs.joinpath(loud, "plugin/plugin.lua"), "vim.g.loud_hooks_plugin = true\n")
	run_child(
		"silent-hooks",
		table.concat({
			"vim.g.silent_hook_notes = ''",
			"vim.notify = function(msg) vim.g.silent_hook_notes = vim.g.silent_hook_notes .. tostring(msg) .. '\\n' end",
			"yap.setup({",
			("  { dir = %q, name = 'silent-hooks', silent = true, init = function() error('init boom') end, config = function() error('config boom') end },"):format(
				quiet
			),
			("  { dir = %q, name = 'silent-enabled', silent = true, lazy = true, enabled = function() error('enabled boom') end },"):format(
				quiet
			),
			("  { dir = %q, name = 'silent-cond', silent = true, lazy = true, cond = function() error('cond boom') end },"):format(
				quiet
			),
			("  { dir = %q, name = 'loud-enabled', lazy = true, enabled = function() error('enabled boom') end },"):format(
				loud
			),
			("  { dir = %q, name = 'loud-cond', lazy = true, cond = function() error('cond boom') end },"):format(loud),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.silent_hooks_plugin == true, 'silent plugin files did not load')",
			"local notes = vim.g.silent_hook_notes or ''",
			"assert(not notes:find('failed for silent%-hooks'), 'silent plugin warned: ' .. notes)",
			"assert(not notes:find('failed for silent%-enabled'), 'silent enabled warned: ' .. notes)",
			"assert(not notes:find('failed for silent%-cond'), 'silent cond warned: ' .. notes)",
			"assert(notes:find('enabled hook failed for loud%-enabled'), 'loud enabled warning missing: ' .. notes)",
			"assert(notes:find('cond hook failed for loud%-cond'), 'loud cond warning missing: ' .. notes)",
		}, "\n")
	)
end)

test("startup: module=false auto-require reports an explicit error", function()
	local dir = new_dir("auto-require-disabled")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.auto_require_disabled_loaded = (vim.g.auto_require_disabled_loaded or 0) + 1\n"
	)
	write(vim.fs.joinpath(dir, "lua/disabledmod.lua"), "return { value = 'disabled' }\n")
	run_child(
		"auto-require-disabled",
		("yap.setup({ { dir = %q, name = 'auto-require-disabled', lazy = true, module = false } })"):format(dir),
		table.concat({
			"local ok, err = pcall(require, 'disabledmod')",
			"assert(not ok, 'module=false plugin module loaded')",
			"assert(tostring(err):find('module = false', 1, true), 'explicit error missing: ' .. tostring(err))",
			"assert(tostring(err):find('auto-require-disabled', 1, true), 'plugin id missing: ' .. tostring(err))",
			"assert(vim.g.auto_require_disabled_loaded == nil, 'module=false plugin files were sourced')",
		}, "\n")
	)
end)

test("startup: auto-require discovers C modules under lua/", function()
	local so_dir = new_dir("auto-require-so")
	write(
		vim.fs.joinpath(so_dir, "plugin/plugin.lua"),
		"vim.g.auto_require_so_loaded = (vim.g.auto_require_so_loaded or 0) + 1\n"
	)
	write(vim.fs.joinpath(so_dir, "lua/cmodule.so"), "not a real shared object\n")
	local dll_dir = new_dir("auto-require-dll")
	write(
		vim.fs.joinpath(dll_dir, "plugin/plugin.lua"),
		"vim.g.auto_require_dll_loaded = (vim.g.auto_require_dll_loaded or 0) + 1\n"
	)
	write(vim.fs.joinpath(dll_dir, "lua/dllmodule.dll"), "not a real shared object\n")
	run_child(
		"auto-require-c",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'auto-require-so', lazy = true },"):format(so_dir),
			("  { dir = %q, name = 'auto-require-dll', lazy = true },"):format(dll_dir),
			"})",
		}, "\n"),
		table.concat({
			"local ok_so, err_so = pcall(require, 'cmodule')",
			"assert(not ok_so, 'fake C module unexpectedly loaded')",
			"assert(vim.g.auto_require_so_loaded == 1, 'require of .so module did not load plugin: ' .. tostring(err_so))",
			"local ok_dll, err_dll = pcall(require, 'dllmodule')",
			"assert(not ok_dll, 'fake DLL module unexpectedly loaded')",
			"assert(vim.g.auto_require_dll_loaded == 1, 'require of .dll module did not load plugin: ' .. tostring(err_dll))",
		}, "\n")
	)
end)

test("startup: init callback sees event, command, filetype, key and colorscheme triggers", function()
	local event_dir = new_dir("init-cb-event")
	write(
		vim.fs.joinpath(event_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_event_plugin = (vim.g.init_cb_event_plugin or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapInitCbEventGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('User', { group = g, pattern = 'YapInitCbEvent', callback = function(ev)",
			"  vim.g.init_cb_event_handler = (vim.g.init_cb_event_handler or 0) + 1",
			"  vim.g.init_cb_event_data = ev.data",
			"end })",
		}, "\n")
	)
	local ft_dir = new_dir("init-cb-ft")
	write(
		vim.fs.joinpath(ft_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_ft_plugin = (vim.g.init_cb_ft_plugin or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapInitCbFtGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('FileType', { group = g, pattern = 'yapinitcbft', callback = function()",
			"  vim.g.init_cb_ft_handler = (vim.g.init_cb_ft_handler or 0) + 1",
			"end })",
		}, "\n")
	)
	local key_dir = new_dir("init-cb-key")
	write(
		vim.fs.joinpath(key_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_key_plugin = (vim.g.init_cb_key_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapInitCbKeyPluginCmd', function() end, { force = true })",
		}, "\n")
	)
	local color_dir = new_dir("init-cb-color")
	write(
		vim.fs.joinpath(color_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_color_plugin = (vim.g.init_cb_color_plugin or 0) + 1",
			"vim.g.init_cb_color_order = (vim.g.init_cb_color_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(color_dir, "colors/initcbcolor.lua"),
		table.concat({
			"vim.g.init_cb_color_file = (vim.g.init_cb_color_file or 0) + 1",
			"vim.g.init_cb_color_order = (vim.g.init_cb_color_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(color_dir, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_color_after = (vim.g.init_cb_color_after or 0) + 1",
			"vim.g.init_cb_color_order = (vim.g.init_cb_color_order or '') .. 'A'",
		}, "\n")
	)
	write(vim.fs.joinpath(color_dir, "lua/initcbmod.lua"), "return { value = 'ok' }\n")
	run_child(
		"init-cb-triggers",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'init-cb-event', event = 'User YapInitCbEvent', config = function() vim.g.init_cb_event_config = (vim.g.init_cb_event_config or 0) + 1 end, init = function()"):format(
				event_dir
			),
			"    vim.api.nvim_exec_autocmds('User', { pattern = 'YapInitCbEvent', data = { k = 5 } })",
			"  end },",
			("  { dir = %q, name = 'init-cb-ft', ft = 'yapinitcbft', config = function() vim.g.init_cb_ft_config = (vim.g.init_cb_ft_config or 0) + 1 end, init = function()"):format(
				ft_dir
			),
			"    vim.bo.filetype = 'yapinitcbft'",
			"  end },",
			("  { dir = %q, name = 'init-cb-key', keys = { { '<F6>', rhs = function()"):format(key_dir),
			"    vim.g.init_cb_key_rhs = (vim.g.init_cb_key_rhs or 0) + 1",
			"    vim.g.init_cb_key_saw_plugin = vim.g.init_cb_key_plugin",
			"    vim.g.init_cb_key_saw_cmd = vim.fn.exists(':YapInitCbKeyPluginCmd')",
			"  end } }, config = function() vim.g.init_cb_key_config = (vim.g.init_cb_key_config or 0) + 1 end, init = function()",
			"    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"  end },",
			("  { dir = %q, name = 'init-cb-color', lazy = false, config = function()"):format(color_dir),
			"    vim.g.init_cb_color_config = (vim.g.init_cb_color_config or 0) + 1",
			"    vim.g.init_cb_color_order = (vim.g.init_cb_color_order or '') .. 'c'",
			"  end, init = function()",
			"    vim.cmd('colorscheme initcbcolor')",
			"    vim.g.init_cb_color_module = require('initcbmod').value",
			"  end },",
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_cb_event_plugin == 1, 'event plugin ' .. tostring(vim.g.init_cb_event_plugin))",
			"assert(vim.g.init_cb_event_handler == 1, 'event handler ' .. tostring(vim.g.init_cb_event_handler))",
			"assert(vim.g.init_cb_event_data and vim.g.init_cb_event_data.k == 5, 'event data lost')",
			"assert(vim.g.init_cb_event_config == 1, 'event config ' .. tostring(vim.g.init_cb_event_config))",
			"assert(vim.g.init_cb_ft_plugin == 1, 'ft plugin ' .. tostring(vim.g.init_cb_ft_plugin))",
			"assert(vim.g.init_cb_ft_handler == 1, 'ft handler replayed twice: ' .. tostring(vim.g.init_cb_ft_handler))",
			"assert(vim.g.init_cb_ft_config == 1, 'ft config ' .. tostring(vim.g.init_cb_ft_config))",
			"assert(vim.g.init_cb_key_plugin == 1, 'key plugin ' .. tostring(vim.g.init_cb_key_plugin))",
			"assert(vim.g.init_cb_key_rhs == 1, 'key rhs ' .. tostring(vim.g.init_cb_key_rhs))",
			"assert(vim.g.init_cb_key_saw_plugin == 1, 'key rhs before plugin files')",
			"assert(vim.g.init_cb_key_saw_cmd == 2, 'key rhs before plugin command')",
			"assert(vim.g.init_cb_key_config == 1, 'key config ' .. tostring(vim.g.init_cb_key_config))",
			"assert(vim.g.init_cb_color_plugin == 1, 'color plugin ' .. tostring(vim.g.init_cb_color_plugin))",
			"assert(vim.g.init_cb_color_file == 1, 'color file ' .. tostring(vim.g.init_cb_color_file))",
			"assert(vim.g.init_cb_color_after == 1, 'color after ' .. tostring(vim.g.init_cb_color_after))",
			"assert(vim.g.init_cb_color_config == 1, 'color config ' .. tostring(vim.g.init_cb_color_config))",
			"assert(vim.g.init_cb_color_module == 'ok', 'color module require ' .. tostring(vim.g.init_cb_color_module))",
			"assert(vim.g.init_cb_color_order == 'PCAc', 'color order ' .. tostring(vim.g.init_cb_color_order))",
		}, "\n")
	)
end)

test("startup: init-time colorscheme prefers an active start package and sources it once", function()
	local repo = new_dir("start-color-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "plugin/plugin.lua"), "vim.g.start_color_plugin = (vim.g.start_color_plugin or 0) + 1\n")
	write(
		vim.fs.joinpath(repo, "colors/sharedstartcolor.lua"),
		"vim.g.start_color_file = (vim.g.start_color_file or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(repo, "after/plugin/plugin.lua"),
		"vim.g.start_color_after = (vim.g.start_color_after or 0) + 1\n"
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "initial" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-start-color-active"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "start-color", lazy = false } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))

	local lazy = new_dir("aa-lazy-color-dup")
	write(vim.fs.joinpath(lazy, "plugin/plugin.lua"), "vim.g.lazy_dup_loaded = true\n")
	write(vim.fs.joinpath(lazy, "colors/sharedstartcolor.lua"), "vim.g.lazy_dup_color = true\n")
	run_child(
		"start-color-active",
		table.concat({
			("yap.setup({ { url = 'file://%s', name = 'start-color', lazy = false }, { dir = %q, name = 'aa-lazy-color-dup', lazy = true } }, { pack_dir = %q })"):format(
				repo,
				lazy,
				pack_dir
			),
			"local ok, err = pcall(vim.cmd, 'colorscheme sharedstartcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.start_color_plugin == 1, 'start plugin count ' .. tostring(vim.g.start_color_plugin))",
			"assert(vim.g.start_color_file == 1, 'start color count ' .. tostring(vim.g.start_color_file))",
			"assert(vim.g.start_color_after == 1, 'start after count ' .. tostring(vim.g.start_color_after))",
			"assert(vim.g.lazy_dup_loaded == nil, 'lazy duplicate plugin loaded')",
			"assert(vim.g.lazy_dup_color == nil, 'lazy duplicate color won')",
		}, "\n")
	)
end)

test("startup: startup require during init sources plugin/ and runs dependency config first", function()
	local dep = new_dir("init-require-dep")
	write(
		vim.fs.joinpath(dep, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_req_seq = (vim.g.init_req_seq or '') .. 'dp'",
			"vim.g.init_req_dep_plugin = (vim.g.init_req_dep_plugin or 0) + 1",
		}, "\n")
	)
	local root = new_dir("init-require-root")
	write(
		vim.fs.joinpath(root, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_req_seq = (vim.g.init_req_seq or '') .. 'rp'",
			"vim.g.init_req_root_plugin = (vim.g.init_req_root_plugin or 0) + 1",
		}, "\n")
	)
	write(vim.fs.joinpath(root, "lua/initreqmod.lua"), "return { value = 'root' }\n")
	write(vim.fs.joinpath(root, "lua/initreqother.lua"), "return { value = 'other' }\n")
	run_child(
		"init-require-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'init-req-dep', lazy = true, config = function()"):format(dep),
			"    vim.g.init_req_seq = (vim.g.init_req_seq or '') .. 'dc'",
			"    vim.g.init_req_dep_config = (vim.g.init_req_dep_config or 0) + 1",
			"  end },",
			("  { dir = %q, name = 'init-req-root', lazy = true, module = 'initreqmod', dependencies = { 'init-req-dep' }, config = function()"):format(
				root
			),
			"    vim.g.init_req_seq = (vim.g.init_req_seq or '') .. 'rc'",
			"    vim.g.init_req_root_config = (vim.g.init_req_root_config or 0) + 1",
			"  end, init = function()",
			"    vim.g.init_req_mod = require('initreqmod').value",
			"    vim.g.init_req_other = require('initreqother').value",
			"  end },",
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_req_mod == 'root', 'module value ' .. tostring(vim.g.init_req_mod))",
			"assert(vim.g.init_req_other == 'other', 'hidden module value ' .. tostring(vim.g.init_req_other))",
			"assert(vim.g.init_req_dep_plugin == 1, 'dep plugin ' .. tostring(vim.g.init_req_dep_plugin))",
			"assert(vim.g.init_req_root_plugin == 1, 'root plugin ' .. tostring(vim.g.init_req_root_plugin))",
			"assert(vim.g.init_req_dep_config == 1, 'dep config ' .. tostring(vim.g.init_req_dep_config))",
			"assert(vim.g.init_req_root_config == 1, 'root config ' .. tostring(vim.g.init_req_root_config))",
			"assert(vim.g.init_req_seq == 'dpdcrprc', 'order ' .. tostring(vim.g.init_req_seq))",
		}, "\n")
	)
end)

test("startup: startup command proxy works with exists guards and :command without bang", function()
	local dir = new_dir("cmd-proxy-guards")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cb_proxy_plugin = (vim.g.cb_proxy_plugin or 0) + 1",
			"if vim.fn.exists(':YapCbProxyGuard') == 0 then",
			"  vim.api.nvim_create_user_command('YapCbProxyGuard', function(c)",
			"    local calls = vim.g.cb_proxy_calls or {}",
			"    table.insert(calls, c.args)",
			"    vim.g.cb_proxy_calls = calls",
			"  end, { nargs = '*' })",
			"end",
			"if vim.fn.exists(':YapCbProxyPlain') == 0 then",
			"  vim.cmd([[command YapCbProxyPlain let g:cb_proxy_plain = get(g:, 'cb_proxy_plain', 0) + 1]])",
			"end",
		}, "\n")
	)
	run_child(
		"cmd-proxy-guards",
		table.concat({
			("yap.setup({ { dir = %q, name = 'cb-proxy', cmd = { 'YapCbProxyGuard', 'YapCbProxyPlain' }, init = function()"):format(
				dir
			),
			"  vim.cmd('YapCbProxyGuard one')",
			"end } })",
			"vim.cmd('YapCbProxyGuard two')",
			"vim.cmd('YapCbProxyPlain')",
		}, "\n"),
		table.concat({
			"assert(vim.g.cb_proxy_plugin == 1, 'plugin count ' .. tostring(vim.g.cb_proxy_plugin))",
			"local calls = vim.g.cb_proxy_calls or {}",
			"assert(#calls == 2 and calls[1] == 'one' and calls[2] == 'two', 'calls ' .. vim.inspect(calls))",
			"assert(vim.g.cb_proxy_plain == 1, 'plain command count ' .. tostring(vim.g.cb_proxy_plain))",
		}, "\n")
	)
end)

test("startup: deferred command failures warn at VimEnter", function()
	local dir = new_dir("cmd-proxy-fail")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.cb_proxy_fail_plugin = (vim.g.cb_proxy_fail_plugin or 0) + 1\n"
	)
	run_child(
		"cmd-proxy-fail",
		table.concat({
			"_G.__yap_cmdproxy_warnings = {}",
			"vim.notify = function(msg, level) table.insert(_G.__yap_cmdproxy_warnings, { msg = msg, level = level }) end",
			("yap.setup({ { dir = %q, name = 'cb-proxy-fail', cmd = 'YapCbProxyFailMissing' } })"):format(dir),
			"vim.cmd('YapCbProxyFailMissing arg')",
		}, "\n"),
		table.concat({
			"assert(vim.g.cb_proxy_fail_plugin == 1, 'plugin count ' .. tostring(vim.g.cb_proxy_fail_plugin))",
			"local found = false",
			"for _, w in ipairs(_G.__yap_cmdproxy_warnings or {}) do",
			"  if w.msg:find('deferred command failed', 1, true) and w.msg:find('YapCbProxyFailMissing', 1, true) and w.level == vim.log.levels.WARN then",
			"    found = true",
			"  end",
			"end",
			"assert(found, 'missing deferred command warning: ' .. vim.inspect(_G.__yap_cmdproxy_warnings))",
		}, "\n")
	)
end)

test("startup: shared command stub is removed before any route plugin sources files", function()
	local a = new_dir("shared-stub-a")
	write(
		vim.fs.joinpath(a, "plugin/plugin.lua"),
		table.concat({
			"vim.g.shared_stub_existed_at_source = vim.fn.exists(':YapSharedStubCmd')",
			"if vim.fn.exists(':YapSharedStubCmd') == 0 then",
			"  vim.api.nvim_create_user_command('YapSharedStubCmd', function() vim.g.shared_stub_source = 'A' end, {})",
			"end",
		}, "\n")
	)
	local b = new_dir("shared-stub-b")
	write(vim.fs.joinpath(b, "plugin/plugin.lua"), "vim.g.shared_stub_b_loaded = true\n")
	run_child(
		"shared-stub",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'shared-stub-a', cmd = 'YapSharedStubCmd', event = 'User YapSharedStubLoad' },"):format(a),
			("  { dir = %q, name = 'shared-stub-b', cmd = 'YapSharedStubCmd' },"):format(b),
			"})",
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapSharedStubCmd') == 2, 'shared stub not installed')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapSharedStubLoad' })",
		}, "\n"),
		table.concat({
			"assert(vim.g.shared_stub_existed_at_source == 0, 'stub existed at plugin source')",
			"vim.cmd('YapSharedStubCmd')",
			"assert(vim.g.shared_stub_source == 'A', 'plugin command not defined')",
			"assert(vim.g.shared_stub_b_loaded == nil, 'other route plugin loaded unexpectedly')",
		}, "\n")
	)
end)

test("startup: reload cleans disabled/removed pending loads and allows re-enable", function()
	local a = new_dir("pending-reload-a")
	local b = new_dir("pending-reload-b")
	local function write_plugin(dir, tag)
		write(
			vim.fs.joinpath(dir, "plugin/plugin.lua"),
			table.concat({
				("vim.g.pr_%s_plugin = (vim.g.pr_%s_plugin or 0) + 1"):format(tag, tag),
				("local g = vim.api.nvim_create_augroup('YapPr%sGroup', { clear = true })"):format(tag),
				("vim.api.nvim_create_autocmd('User', { group = g, pattern = 'YapPr%s', callback = function()"):format(
					tag:upper()
				),
				("  vim.g.pr_%s_handler = (vim.g.pr_%s_handler or 0) + 1"):format(tag, tag),
				"end })",
			}, "\n")
		)
	end
	write_plugin(a, "a")
	write_plugin(b, "b")
	run_child(
		"pending-reload",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'pr-a', event = 'User YapPrA', config = function() vim.g.pr_a_old = (vim.g.pr_a_old or 0) + 1 end },"):format(
				a
			),
			("  { dir = %q, name = 'pr-b', event = 'User YapPrB', config = function() vim.g.pr_b_old = (vim.g.pr_b_old or 0) + 1 end },"):format(
				b
			),
			"})",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPrA' })",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPrB' })",
			("yap.reload({ { dir = %q, name = 'pr-a', cond = false } })"):format(a),
			("vim.g.pr_a_rtp_after_disable = vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q)"):format(a),
			("vim.g.pr_b_rtp_after_remove = vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q)"):format(b),
			"yap.reload({",
			("  { dir = %q, name = 'pr-a', event = 'User YapPrA', config = function() vim.g.pr_a_new = (vim.g.pr_a_new or 0) + 1 end },"):format(
				a
			),
			("  { dir = %q, name = 'pr-b', event = 'User YapPrB', config = function() vim.g.pr_b_new = (vim.g.pr_b_new or 0) + 1 end },"):format(
				b
			),
			"})",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPrA' })",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPrB' })",
			("vim.g.pr_a_rtp_after_reenable = vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q)"):format(a),
		}, "\n"),
		table.concat({
			"assert(vim.g.pr_a_rtp_after_disable == false, 'disabled pending plugin rtp remained')",
			"assert(vim.g.pr_b_rtp_after_remove == false, 'removed pending plugin rtp remained')",
			"assert(vim.g.pr_a_rtp_after_reenable == true, 're-enabled plugin rtp missing')",
			"assert(vim.g.pr_a_old == nil and vim.g.pr_b_old == nil, 'old pending config ran')",
			"assert(vim.g.pr_a_new == 1, 'a config count ' .. tostring(vim.g.pr_a_new))",
			"assert(vim.g.pr_b_new == 1, 'b config count ' .. tostring(vim.g.pr_b_new))",
			"assert(vim.g.pr_a_plugin == 1, 'a plugin count ' .. tostring(vim.g.pr_a_plugin))",
			"assert(vim.g.pr_b_plugin == 1, 'b plugin count ' .. tostring(vim.g.pr_b_plugin))",
			"assert(vim.g.pr_a_handler == 1, 'a handler count ' .. tostring(vim.g.pr_a_handler))",
			"assert(vim.g.pr_b_handler == 1, 'b handler count ' .. tostring(vim.g.pr_b_handler))",
		}, "\n")
	)
end)

test("startup: reload removes normalized static key rhs maps", function()
	local dir = new_dir("key-reload-normalize")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.key_reload_norm_plugin = true\n")
	run_child(
		"key-reload-normalize",
		table.concat({
			("yap.setup({ { dir = %q, name = 'key-norm', event = 'User YapKeyNorm', keys = {"):format(dir),
			"  { '<F5>', rhs = '<Nop>' },",
			"  { '<F6>', rhs = '<C-h>' },",
			"} } })",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapKeyNorm' })",
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'nop map missing before reload')",
			"assert(vim.fn.maparg('<F6>', 'n') ~= '', 'ctrl-h map missing before reload')",
			("yap.reload({ { dir = %q, name = 'key-norm' } })"):format(dir),
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F5>', 'n') == '', 'normalized <Nop> map survived reload')",
			"assert(vim.fn.maparg('<F6>', 'n') == '', 'normalized <C-h> map survived reload')",
		}, "\n")
	)
end)

test("startup: disabled intermediate dependency does not load lazy descendants", function()
	local parent = new_dir("dep-skip-parent")
	local mid = new_dir("dep-skip-mid")
	local desc = new_dir("dep-skip-desc")
	write(vim.fs.joinpath(parent, "plugin/plugin.lua"), "vim.g.dep_skip_parent_plugin = true\n")
	write(vim.fs.joinpath(mid, "plugin/plugin.lua"), "vim.g.dep_skip_mid_plugin = true\n")
	write(vim.fs.joinpath(desc, "plugin/plugin.lua"), "vim.g.dep_skip_desc_plugin = true\n")
	run_child(
		"dep-skip-disabled-mid",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'dep-skip-parent', dependencies = { 'dep-skip-mid' }, config = function() vim.g.dep_skip_parent_config = true end },"):format(
				parent
			),
			("  { dir = %q, name = 'dep-skip-mid', cond = function() return false end, dependencies = { 'dep-skip-desc' } },"):format(
				mid
			),
			("  { dir = %q, name = 'dep-skip-desc', event = 'User YapDepSkipDesc', config = function() vim.g.dep_skip_desc_config = true end },"):format(
				desc
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.dep_skip_parent_plugin == true, 'parent plugin missing')",
			"assert(vim.g.dep_skip_parent_config == true, 'parent config missing')",
			"assert(vim.g.dep_skip_mid_plugin == nil, 'disabled intermediate plugin loaded')",
			"assert(vim.g.dep_skip_desc_plugin == nil, 'lazy descendant plugin loaded')",
			"assert(vim.g.dep_skip_desc_config == nil, 'lazy descendant config ran')",
		}, "\n")
	)
end)

test("startup: silent suppresses command dispatch warnings", function()
	local quiet = new_dir("silent-cmd-dispatch")
	local loud = new_dir("loud-cmd-dispatch")
	write(vim.fs.joinpath(quiet, "plugin/plugin.lua"), "vim.g.silent_cmd_plugin = true\n")
	write(vim.fs.joinpath(loud, "plugin/plugin.lua"), "vim.g.loud_cmd_plugin = true\n")
	run_child(
		"silent-cmd-dispatch",
		table.concat({
			"vim.g.cmd_dispatch_notes = ''",
			"vim.notify = function(msg) vim.g.cmd_dispatch_notes = vim.g.cmd_dispatch_notes .. tostring(msg) .. '\\n' end",
			"yap.setup({",
			("  { dir = %q, name = 'silent-cmd', cmd = 'YapSilentMissing', silent = true },"):format(quiet),
			("  { dir = %q, name = 'loud-cmd', cmd = 'YapLoudMissing' },"):format(loud),
			"})",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"vim.cmd('YapSilentMissing')",
			"vim.cmd('YapLoudMissing')",
			"assert(vim.g.silent_cmd_plugin == true and vim.g.loud_cmd_plugin == true, 'plugins not loaded')",
			"local notes = vim.g.cmd_dispatch_notes or ''",
			"assert(not notes:find('YapSilentMissing', 1, true), 'silent command warned: ' .. notes)",
			"assert(notes:find('YapLoudMissing', 1, true), 'loud command warning missing: ' .. notes)",
		}, "\n")
	)
end)

test("startup: duplicate key bindings within one plugin are last-win", function()
	local dir = new_dir("key-dup-last-win")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.key_dup_plugin = (vim.g.key_dup_plugin or 0) + 1\n")
	run_child(
		"key-dup-last-win",
		table.concat({
			"vim.g.key_dup_notes = ''",
			"vim.notify = function(msg) vim.g.key_dup_notes = vim.g.key_dup_notes .. tostring(msg) .. '\\n' end",
			("yap.setup({ { dir = %q, name = 'key-dup', keys = {"):format(dir),
			"  { '<F5>', rhs = function() vim.g.key_dup_first = (vim.g.key_dup_first or 0) + 1 end, desc = 'first' },",
			"  { '<F5>', rhs = function() vim.g.key_dup_second = (vim.g.key_dup_second or 0) + 1 end, desc = 'second' },",
			"} } })",
		}, "\n"),
		table.concat({
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.key_dup_plugin == 1, 'plugin count ' .. tostring(vim.g.key_dup_plugin))",
			"assert(vim.g.key_dup_first == nil, 'first duplicate rhs ran')",
			"assert(vim.g.key_dup_second == 1, 'last duplicate rhs count ' .. tostring(vim.g.key_dup_second))",
			"assert(not (vim.g.key_dup_notes or ''):find('shared by multiple plugins', 1, true), 'unexpected warning')",
		}, "\n")
	)
end)

test("startup: eager local plugin with special path sources explicitly during init", function()
	local dir = new_dir("eager-special-$HOME#h%p,comma[1]{a}")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.eager_special_plugin = (vim.g.eager_special_plugin or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		"vim.g.eager_special_after = (vim.g.eager_special_after or 0) + 1\n"
	)
	run_child(
		"eager-special-path",
		("yap.setup({ { dir = %q, name = 'eager-special', init = function() vim.g.eager_special_init = true end, config = function() vim.g.eager_special_config = (vim.g.eager_special_config or 0) + 1 end } })"):format(
			dir
		),
		table.concat({
			"assert(vim.g.eager_special_init == true, 'init did not run')",
			"assert(vim.g.eager_special_plugin == 1, 'plugin count ' .. tostring(vim.g.eager_special_plugin))",
			"assert(vim.g.eager_special_after == 1, 'after count ' .. tostring(vim.g.eager_special_after))",
			"assert(vim.g.eager_special_config == 1, 'config count ' .. tostring(vim.g.eager_special_config))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal dir missing from runtimepath')"):format(
				dir
			),
		}, "\n")
	)
end)

test("startup: eager managed package under special-character pack_dir sources once", function()
	local base = new_dir("eager-managed-special")
	local pack_dir = vim.fs.joinpath(base, "we,ird$HOME#%[]{}*?`tick", "pack", "yap")
	local pkg = vim.fs.joinpath(pack_dir, "start/demo")
	write(
		vim.fs.joinpath(pkg, "plugin/plugin.lua"),
		table.concat({
			"vim.g.ems_plugin = (vim.g.ems_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'emsmod')",
			"vim.g.ems_req = ok and mod.v or tostring(mod)",
			"vim.g.ems_order = (vim.g.ems_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(pkg, "ftdetect/plugin.lua"),
		table.concat({
			"vim.g.ems_ftdetect = (vim.g.ems_ftdetect or 0) + 1",
			"vim.g.ems_order = (vim.g.ems_order or '') .. 'F'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(pkg, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.ems_after = (vim.g.ems_after or 0) + 1",
			"vim.g.ems_order = (vim.g.ems_order or '') .. 'A'",
		}, "\n")
	)
	write(vim.fs.joinpath(pkg, "lua/emsmod.lua"), "return { v = 'ok' }\n")
	-- No-config eager package under the same special pack_dir exercises the native fast-path guard too.
	local nocfg = vim.fs.joinpath(pack_dir, "start/nocfg")
	write(vim.fs.joinpath(nocfg, "plugin/plugin.lua"), "vim.g.ems_nocfg_plugin = (vim.g.ems_nocfg_plugin or 0) + 1\n")
	write(
		vim.fs.joinpath(nocfg, "ftdetect/plugin.lua"),
		"vim.g.ems_nocfg_ftdetect = (vim.g.ems_nocfg_ftdetect or 0) + 1\n"
	)
	write(vim.fs.joinpath(nocfg, "after/plugin/plugin.lua"), "vim.g.ems_nocfg_after = (vim.g.ems_nocfg_after or 0) + 1\n")
	run_child(
		"eager-managed-special",
		table.concat({
			"yap.setup({",
			"  { url = 'https://example.invalid/demo', name = 'demo', lazy = false, config = function()",
			"    vim.g.ems_config = (vim.g.ems_config or 0) + 1",
			"    vim.g.ems_config_saw = vim.g.ems_plugin .. ':' .. vim.g.ems_after",
			"    vim.g.ems_order = (vim.g.ems_order or '') .. 'c'",
			"  end },",
			"  { url = 'https://example.invalid/nocfg', name = 'nocfg', lazy = false },",
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"assert(vim.g.ems_plugin == 1, 'plugin count ' .. tostring(vim.g.ems_plugin))",
			"assert(vim.g.ems_ftdetect == 1, 'ftdetect count ' .. tostring(vim.g.ems_ftdetect))",
			"assert(vim.g.ems_after == 1, 'after count ' .. tostring(vim.g.ems_after))",
			"assert(vim.g.ems_config == 1, 'config count ' .. tostring(vim.g.ems_config))",
			"assert(vim.g.ems_req == 'ok', 'plugin module require ' .. tostring(vim.g.ems_req))",
			"assert(vim.g.ems_config_saw == '1:1', 'config saw ' .. tostring(vim.g.ems_config_saw))",
			"assert(vim.g.ems_order == 'PFAc', 'order ' .. tostring(vim.g.ems_order))",
			"assert(vim.g.ems_nocfg_plugin == 1, 'nocfg plugin count ' .. tostring(vim.g.ems_nocfg_plugin))",
			"assert(vim.g.ems_nocfg_ftdetect == 1, 'nocfg ftdetect count ' .. tostring(vim.g.ems_nocfg_ftdetect))",
			"assert(vim.g.ems_nocfg_after == 1, 'nocfg after count ' .. tostring(vim.g.ems_nocfg_after))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal demo dir missing from runtimepath')"):format(
				pkg
			),
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal nocfg dir missing from runtimepath')"):format(
				nocfg
			),
		}, "\n")
	)
end)

test("startup: comma pack_dir managed packages source each file once", function()
	local base = new_dir("comma-pack-managed")
	local pack_dir = vim.fs.joinpath(base, "comma,root", "pack", "yap")
	local eager = vim.fs.joinpath(pack_dir, "start/eager")
	write(
		vim.fs.joinpath(eager, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cpm_eager_plugin = (vim.g.cpm_eager_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'cpmeager')",
			"vim.g.cpm_eager_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(
		vim.fs.joinpath(eager, "ftdetect/plugin.lua"),
		"vim.g.cpm_eager_ftdetect = (vim.g.cpm_eager_ftdetect or 0) + 1\n"
	)
	write(vim.fs.joinpath(eager, "after/plugin/plugin.lua"), "vim.g.cpm_eager_after = (vim.g.cpm_eager_after or 0) + 1\n")
	write(vim.fs.joinpath(eager, "lua/cpmeager.lua"), "return { v = 'ok' }\n")
	local lazy = vim.fs.joinpath(pack_dir, "opt/lazy")
	write(
		vim.fs.joinpath(lazy, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cpm_lazy_plugin = (vim.g.cpm_lazy_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'cpmlazy')",
			"vim.g.cpm_lazy_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(vim.fs.joinpath(lazy, "ftdetect/plugin.lua"), "vim.g.cpm_lazy_ftdetect = (vim.g.cpm_lazy_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(lazy, "after/plugin/plugin.lua"), "vim.g.cpm_lazy_after = (vim.g.cpm_lazy_after or 0) + 1\n")
	write(vim.fs.joinpath(lazy, "lua/cpmlazy.lua"), "return { v = 'ok' }\n")
	run_child(
		"comma-pack-managed",
		table.concat({
			"yap.setup({",
			"  { url = 'https://example.invalid/eager', name = 'eager', lazy = false, config = function()",
			"    vim.g.cpm_eager_config = (vim.g.cpm_eager_config or 0) + 1",
			"  end },",
			"  { url = 'https://example.invalid/lazy', name = 'lazy', event = 'User YapCPMLazy', config = function()",
			"    vim.g.cpm_lazy_config = (vim.g.cpm_lazy_config or 0) + 1",
			"  end },",
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"assert(vim.g.cpm_eager_plugin == 1, 'eager plugin count ' .. tostring(vim.g.cpm_eager_plugin))",
			"assert(vim.g.cpm_eager_ftdetect == 1, 'eager ftdetect count ' .. tostring(vim.g.cpm_eager_ftdetect))",
			"assert(vim.g.cpm_eager_after == 1, 'eager after count ' .. tostring(vim.g.cpm_eager_after))",
			"assert(vim.g.cpm_eager_config == 1, 'eager config count ' .. tostring(vim.g.cpm_eager_config))",
			"assert(vim.g.cpm_eager_req == 'ok', 'eager module require ' .. tostring(vim.g.cpm_eager_req))",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapCPMLazy' })",
			"assert(vim.g.cpm_lazy_plugin == 1, 'lazy plugin count ' .. tostring(vim.g.cpm_lazy_plugin))",
			"assert(vim.g.cpm_lazy_ftdetect == 1, 'lazy ftdetect count ' .. tostring(vim.g.cpm_lazy_ftdetect))",
			"assert(vim.g.cpm_lazy_after == 1, 'lazy after count ' .. tostring(vim.g.cpm_lazy_after))",
			"assert(vim.g.cpm_lazy_config == 1, 'lazy config count ' .. tostring(vim.g.cpm_lazy_config))",
			"assert(vim.g.cpm_lazy_req == 'ok', 'lazy module require ' .. tostring(vim.g.cpm_lazy_req))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal eager dir missing from runtimepath')"):format(
				eager
			),
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal lazy dir missing from runtimepath')"):format(
				lazy
			),
		}, "\n")
	)
end)

test("startup: init require handles special-character local and managed packages once", function()
	local local_dir = new_dir("init-req-local-$HOME#h%p,comma[1]{a}*?`tick")
	write(
		vim.fs.joinpath(local_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.irl_plugin = (vim.g.irl_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'irlmod')",
			"vim.g.irl_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(vim.fs.joinpath(local_dir, "ftdetect/plugin.lua"), "vim.g.irl_ftdetect = (vim.g.irl_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(local_dir, "after/plugin/plugin.lua"), "vim.g.irl_after = (vim.g.irl_after or 0) + 1\n")
	write(vim.fs.joinpath(local_dir, "lua/irlmod.lua"), "return { v = 'local' }\n")

	local base = new_dir("init-req-managed-special")
	local pack_dir = vim.fs.joinpath(base, "we,ird$HOME#%[]{}*?`tick", "pack", "yap")
	local opt_dir = vim.fs.joinpath(pack_dir, "opt/managed-opt")
	write(
		vim.fs.joinpath(opt_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.irm_opt_plugin = (vim.g.irm_opt_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'irmopt')",
			"vim.g.irm_opt_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(vim.fs.joinpath(opt_dir, "ftdetect/plugin.lua"), "vim.g.irm_opt_ftdetect = (vim.g.irm_opt_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(opt_dir, "after/plugin/plugin.lua"), "vim.g.irm_opt_after = (vim.g.irm_opt_after or 0) + 1\n")
	write(vim.fs.joinpath(opt_dir, "lua/irmopt.lua"), "return { v = 'opt' }\n")
	local start_dir = vim.fs.joinpath(pack_dir, "start/managed-start")
	write(
		vim.fs.joinpath(start_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.irm_start_plugin = (vim.g.irm_start_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'irmstart')",
			"vim.g.irm_start_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(
		vim.fs.joinpath(start_dir, "ftdetect/plugin.lua"),
		"vim.g.irm_start_ftdetect = (vim.g.irm_start_ftdetect or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(start_dir, "after/plugin/plugin.lua"),
		"vim.g.irm_start_after = (vim.g.irm_start_after or 0) + 1\n"
	)
	write(vim.fs.joinpath(start_dir, "lua/irmstart.lua"), "return { v = 'start' }\n")

	run_child(
		"init-require-special",
		table.concat({
			"yap.setup({",
			"  { dir = " .. string.format("%q", local_dir) .. ", name = 'local-req', lazy = true, module = 'irlmod',",
			"    init = function() vim.g.irl_initmod = require('irlmod').v end,",
			"    config = function() vim.g.irl_config = (vim.g.irl_config or 0) + 1 end },",
			"  { url = 'https://example.invalid/managed-opt', name = 'managed-opt', lazy = true, module = 'irmopt',",
			"    init = function() vim.g.irm_opt_initmod = require('irmopt').v end,",
			"    config = function() vim.g.irm_opt_config = (vim.g.irm_opt_config or 0) + 1 end },",
			"  { url = 'https://example.invalid/managed-start', name = 'managed-start', lazy = false, module = 'irmstart',",
			"    init = function() vim.g.irm_start_initmod = require('irmstart').v end,",
			"    config = function() vim.g.irm_start_config = (vim.g.irm_start_config or 0) + 1 end },",
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"assert(vim.g.irl_initmod == 'local', 'local init module ' .. tostring(vim.g.irl_initmod))",
			"assert(vim.g.irl_plugin == 1, 'local plugin count ' .. tostring(vim.g.irl_plugin))",
			"assert(vim.g.irl_ftdetect == 1, 'local ftdetect count ' .. tostring(vim.g.irl_ftdetect))",
			"assert(vim.g.irl_after == 1, 'local after count ' .. tostring(vim.g.irl_after))",
			"assert(vim.g.irl_req == 'local', 'local plugin require ' .. tostring(vim.g.irl_req))",
			"assert(vim.g.irl_config == 1, 'local config count ' .. tostring(vim.g.irl_config))",
			"assert(vim.g.irm_opt_initmod == 'opt', 'opt init module ' .. tostring(vim.g.irm_opt_initmod))",
			"assert(vim.g.irm_opt_plugin == 1, 'opt plugin count ' .. tostring(vim.g.irm_opt_plugin))",
			"assert(vim.g.irm_opt_ftdetect == 1, 'opt ftdetect count ' .. tostring(vim.g.irm_opt_ftdetect))",
			"assert(vim.g.irm_opt_after == 1, 'opt after count ' .. tostring(vim.g.irm_opt_after))",
			"assert(vim.g.irm_opt_req == 'opt', 'opt plugin require ' .. tostring(vim.g.irm_opt_req))",
			"assert(vim.g.irm_opt_config == 1, 'opt config count ' .. tostring(vim.g.irm_opt_config))",
			"assert(vim.g.irm_start_initmod == 'start', 'start init module ' .. tostring(vim.g.irm_start_initmod))",
			"assert(vim.g.irm_start_plugin == 1, 'start plugin count ' .. tostring(vim.g.irm_start_plugin))",
			"assert(vim.g.irm_start_ftdetect == 1, 'start ftdetect count ' .. tostring(vim.g.irm_start_ftdetect))",
			"assert(vim.g.irm_start_after == 1, 'start after count ' .. tostring(vim.g.irm_start_after))",
			"assert(vim.g.irm_start_req == 'start', 'start plugin require ' .. tostring(vim.g.irm_start_req))",
			"assert(vim.g.irm_start_config == 1, 'start config count ' .. tostring(vim.g.irm_start_config))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal local dir missing from runtimepath')"):format(
				local_dir
			),
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal opt dir missing from runtimepath')"):format(
				opt_dir
			),
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal start dir missing from runtimepath')"):format(
				start_dir
			),
		}, "\n")
	)
end)

test("startup: init colorscheme for special-character managed and local plugins", function()
	local base = new_dir("init-color-managed-special")
	local pack_dir = vim.fs.joinpath(base, "we,ird,pack", "pack", "yap")
	local managed = vim.fs.joinpath(pack_dir, "opt/demo")
	write(
		vim.fs.joinpath(managed, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cms_plugin = (vim.g.cms_plugin or 0) + 1",
			"vim.g.cms_order = (vim.g.cms_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(managed, "colors/cmcolor.lua"),
		table.concat({
			"vim.g.cms_color = (vim.g.cms_color or 0) + 1",
			"vim.g.cms_order = (vim.g.cms_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(managed, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.cms_after = (vim.g.cms_after or 0) + 1",
			"vim.g.cms_order = (vim.g.cms_order or '') .. 'A'",
		}, "\n")
	)
	run_child(
		"init-color-managed-special",
		table.concat({
			"yap.setup({ { url = 'https://example.invalid/demo', name = 'demo', lazy = true, config = function()",
			"  vim.g.cms_config = (vim.g.cms_config or 0) + 1",
			"  vim.g.cms_order = (vim.g.cms_order or '') .. 'c'",
			"end } }, { pack_dir = " .. string.format("%q", pack_dir) .. " })",
			"local ok, err = pcall(vim.cmd, 'colorscheme cmcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.cms_plugin == 1, 'plugin count ' .. tostring(vim.g.cms_plugin))",
			"assert(vim.g.cms_color == 1, 'color count ' .. tostring(vim.g.cms_color))",
			"assert(vim.g.cms_after == 1, 'after count ' .. tostring(vim.g.cms_after))",
			"assert(vim.g.cms_config == 1, 'config count ' .. tostring(vim.g.cms_config))",
			"assert(vim.g.cms_order == 'PCAc', 'order ' .. tostring(vim.g.cms_order))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal managed dir missing from runtimepath')"):format(
				managed
			),
		}, "\n")
	)

	-- A colorscheme whose native lookup fails for bracket/brace paths must still source plugin/ once and configure.
	local local_dir = new_dir("init-color-local-[1]{a},comma")
	write(vim.fs.joinpath(local_dir, "plugin/plugin.lua"), "vim.g.clf_plugin = (vim.g.clf_plugin or 0) + 1\n")
	write(vim.fs.joinpath(local_dir, "colors/clfailcolor.lua"), "vim.g.clf_color = (vim.g.clf_color or 0) + 1\n")
	write(vim.fs.joinpath(local_dir, "after/plugin/plugin.lua"), "vim.g.clf_after = (vim.g.clf_after or 0) + 1\n")
	run_child(
		"init-color-local-failing-special",
		table.concat({
			"yap.setup({ { dir = " .. string.format("%q", local_dir) .. ", name = 'clf', lazy = true, config = function()",
			"  vim.g.clf_config = (vim.g.clf_config or 0) + 1",
			"end } })",
			"local ok, err = pcall(vim.cmd, 'colorscheme clfailcolor')",
			"vim.g.clf_color_ok = ok and 1 or 0",
			"vim.g.clf_color_err = tostring(err)",
		}, "\n"),
		table.concat({
			"assert(vim.g.clf_plugin == 1, 'plugin count ' .. tostring(vim.g.clf_plugin))",
			"assert(vim.g.clf_after == 1, 'after count ' .. tostring(vim.g.clf_after))",
			"assert(vim.g.clf_config == 1, 'config count ' .. tostring(vim.g.clf_config))",
			"assert((vim.g.clf_color or 0) <= 1, 'color count ' .. tostring(vim.g.clf_color))",
			"assert(vim.g.clf_color_ok == 1 or tostring(vim.g.clf_color_err):find('E185', 1, true), 'unexpected colorscheme error: ' .. tostring(vim.g.clf_color_err))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal local dir missing from runtimepath')"):format(
				local_dir
			),
		}, "\n")
	)
end)

test("startup: eager local special path plugin requires its module and sources once", function()
	local dir = new_dir("eager-local-special-[1]{a},comma`tick")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.els_plugin = (vim.g.els_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'elsmod')",
			"vim.g.els_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(vim.fs.joinpath(dir, "ftdetect/plugin.lua"), "vim.g.els_ftdetect = (vim.g.els_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.els_after = (vim.g.els_after or 0) + 1\n")
	write(vim.fs.joinpath(dir, "lua/elsmod.lua"), "return { v = 'ok' }\n")
	run_child(
		"eager-local-special",
		("yap.setup({ { dir = %q, name = 'els', lazy = false, config = function() vim.g.els_config = (vim.g.els_config or 0) + 1; vim.g.els_saw = vim.g.els_plugin .. ':' .. vim.g.els_after end } })"):format(
			dir
		),
		table.concat({
			"assert(vim.g.els_plugin == 1, 'plugin count ' .. tostring(vim.g.els_plugin))",
			"assert(vim.g.els_ftdetect == 1, 'ftdetect count ' .. tostring(vim.g.els_ftdetect))",
			"assert(vim.g.els_after == 1, 'after count ' .. tostring(vim.g.els_after))",
			"assert(vim.g.els_config == 1, 'config count ' .. tostring(vim.g.els_config))",
			"assert(vim.g.els_req == 'ok', 'plugin require ' .. tostring(vim.g.els_req))",
			"assert(vim.g.els_saw == '1:1', 'config saw ' .. tostring(vim.g.els_saw))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal dir missing from runtimepath')"):format(
				dir
			),
		}, "\n")
	)
end)

test("mainmod: get_main drains scandir handle on early match and detects C modules", function()
	local mainmod = require("yap.internal.mainmod")
	local dir = new_dir("mainmod-drain")
	write(vim.fs.joinpath(dir, "lua/alpha.lua"), "return {}\n")
	write(vim.fs.joinpath(dir, "lua/zeta.lua"), "return {}\n")
	write(vim.fs.joinpath(dir, "lua/cmain.so"), "x")
	write(vim.fs.joinpath(dir, "lua/dmain.dll"), "x")
	local uv = vim.uv
	local original = uv.fs_scandir_next
	local saw_nil = false
	uv.fs_scandir_next = function(handle)
		local name, t = original(handle)
		if name == nil then
			saw_nil = true
		end
		return name, t
	end
	local ok, res = pcall(mainmod.get_main, dir, "alpha")
	uv.fs_scandir_next = original
	assert(ok, tostring(res))
	assert(res == "alpha", "main result " .. tostring(res))
	assert(saw_nil, "scandir handle was not drained after early match")
	assert(mainmod.get_main(dir, "cmain") == "cmain", "C .so module not detected")
	assert(mainmod.get_main(dir, "dmain") == "dmain", "C .dll module not detected")

	-- A hidden file named ".lua" yields an empty topname; it must not be treated as a module or hide a real one.
	local empty_name = new_dir("mainmod-empty-name")
	write(vim.fs.joinpath(empty_name, "lua/.lua"), "return {}\n")
	write(vim.fs.joinpath(empty_name, "lua/foo.lua"), "return {}\n")
	assert(mainmod.get_main(empty_name, "demo") == "foo", "empty topname hid the only real module")
	local only_empty = new_dir("mainmod-only-empty")
	write(vim.fs.joinpath(only_empty, "lua/.lua"), "return {}\n")
	assert(mainmod.get_main(only_empty, "123") == nil, "empty topname returned as module name")
end)

test("compile: optional=false does not warn or consume the optional dedup slot", function()
	local spec_lib = require("yap.spec")
	local only_false = spec_lib.compile({ { "author/only-false", name = "only-false", optional = false } })
	assert(#only_false.diagnostics == 0, "optional=false warned: " .. vim.inspect(only_false.diagnostics))

	local compiled = spec_lib.compile({
		{ "author/opt-false", name = "opt-false", optional = false },
		{ "author/opt-true", name = "opt-true", optional = true },
		{ "author/opt-true2", name = "opt-true2", optional = true },
	})
	local warnings = {}
	for _, d in ipairs(compiled.diagnostics) do
		if d.id == "yap-020" and d.detail and d.detail:find("'optional'", 1, true) then
			warnings[#warnings + 1] = d
		end
	end
	assert(#warnings == 1, "expected exactly one optional warning: " .. vim.inspect(compiled.diagnostics))
	assert(warnings[1].detail:find("author/opt-true", 1, true), warnings[1].detail)
end)

test("compile: duplicate trigger declarations register each plugin once", function()
	local compiled = yap.compile({
		{
			"author/dup-routes",
			name = "dup-routes",
			event = { "User YapDupEvent", "User YapDupEvent" },
			ft = { "lua", "lua" },
			cmd = { "YapDupCmd", "YapDupCmd" },
			module = { "yapdupmod", "yapdupmod" },
		},
	})
	assert(vim.deep_equal(compiled.routes.cmds.YapDupCmd, { "dup-routes" }), vim.inspect(compiled.routes.cmds))
	assert(vim.deep_equal(compiled.routes.fts.lua, { "dup-routes" }), vim.inspect(compiled.routes.fts))
	assert(vim.deep_equal(compiled.routes.modules.yapdupmod, { "dup-routes" }), vim.inspect(compiled.routes.modules))
	local variants = compiled.routes.events.User or {}
	assert(#variants == 1 and vim.deep_equal(variants[1].ids, { "dup-routes" }), vim.inspect(variants))
end)

test("compile: unsupported-only specs with dependencies drop cleanly without dangling deps", function()
	local spec_lib = require("yap.spec")
	local compiled = spec_lib.compile({
		{ import = "my.plugins", dependencies = { "author/dep" } },
		{ specs = { { "author/x" } }, name = "ghost", dependencies = { { "author/dep2" } } },
		{ "author/keep", name = "keep" },
	})
	assert(vim.tbl_count(compiled.registry) == 1 and compiled.registry.keep, vim.inspect(compiled.registry))
	assert(
		compiled.registry.dep == nil and compiled.registry["dep2"] == nil and compiled.registry.ghost == nil,
		"dropped spec left dependency or ghost ids: " .. vim.inspect(vim.tbl_keys(compiled.registry))
	)
	local count = 0
	for _, d in ipairs(compiled.diagnostics) do
		if d.id == "yap-020" then
			count = count + 1
		end
	end
	assert(count == 2, "expected two yap-020 diagnostics: " .. vim.inspect(compiled.diagnostics))

	-- A source-less import/specs entry used as an inline dependency is skipped the same way.
	local nested = spec_lib.compile({
		{
			"author/parent",
			name = "parent",
			dependencies = { { import = "my.plugins" }, "author/real" },
		},
		{ "author/real", name = "real" },
	})
	assert(nested.registry.parent and nested.registry.real, vim.inspect(nested.registry))
	assert(vim.deep_equal(nested.registry.parent.after, { "real" }), vim.inspect(nested.registry.parent.after))
	assert(vim.tbl_count(nested.registry) == 2, "unsupported dependency registered a plugin")
	assert(#nested.diagnostics == 1 and nested.diagnostics[1].id == "yap-020", vim.inspect(nested.diagnostics))
end)

test("compile: local paths preserve literal env/glob characters and reject NUL before expansion", function()
	local spec_lib = require("yap.spec")
	local weird = "$HOME/$YAP_TEST_VAR#h%p[1]{a}*?x"
	local compiled = spec_lib.compile({
		{ src = "./" .. weird, name = "dot-rel" },
		{ src = "../" .. weird, name = "dotdot-rel" },
		{ dir = "./" .. weird, name = "dot-dir" },
		{ "author/devliteral", name = "devliteral", dev = "./" .. weird },
		{ "author/devpathliteral", name = "devpathliteral", dev_path = "../" .. weird },
	})
	for _, name in ipairs({ "dot-rel", "dotdot-rel", "dot-dir", "devliteral", "devpathliteral" }) do
		local entry = compiled.registry[name]
		assert(entry and entry.local_plugin == true, name .. " was not local: " .. vim.inspect(entry))
		assert(entry.dir:sub(-#weird) == weird, name .. " path expanded magic chars: " .. tostring(entry.dir))
		assert(not entry.dir:find("expanded", 1, true), name .. " expanded $YAP_TEST_VAR: " .. tostring(entry.dir))
	end

	local home = new_dir("local-path-home")
	with_env({ HOME = home, YAP_TEST_VAR = "expanded" }, function()
		local home_compiled = spec_lib.compile({
			{ src = "~/" .. weird, name = "home-rel" },
			{ "author/homedev", name = "homedev", dev = "~/" .. weird },
		})
		for _, name in ipairs({ "home-rel", "homedev" }) do
			local entry = home_compiled.registry[name]
			assert(
				entry and entry.dir == home .. "/" .. weird,
				name .. " home path mismatch: " .. tostring(entry and entry.dir)
			)
		end
	end)

	local function fails(spec)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected NUL path rejection")
		local msg = tostring(err)
		assert(msg:find("NUL or control", 1, true), "unexpected diagnostic: " .. msg)
		assert(not msg:find("E976", 1, true), "raw Vim expansion error: " .. msg)
	end
	fails({ "~/foo\0bar", name = "nul-src" })
	fails({ dir = "~/foo\0bar", name = "nul-dir" })
	fails({ "author/nuldev", name = "nuldev", dev = "~/foo\0bar" })
end)

test("semver: prerelease .x identifiers and strict git tag selection", function()
	local semver = require("yap.internal.semver")
	local git = require("yap.git")
	local exact = semver.to_semver_range("1.2.3-alpha.x")
	assert(exact:has("1.2.3-alpha.x"), "prerelease .x did not match itself")
	assert(not exact:has("1.2.3-alpha"), "prerelease .x collapsed to alpha")
	local upper_x = semver.to_semver_range("1.2.3-alpha.X")
	assert(upper_x:has("1.2.3-alpha.x"), "uppercase bound .X did not match lowercase candidate")
	assert(not upper_x:has("1.2.3-alpha.X"), "uppercase candidate should not match lowercased bound")
	assert(semver.to_semver_range("1.2.x"):has("1.2.9"), "numeric wildcard core stopped working")

	local stable = semver.to_semver_range("^1.0.0")
	assert(
		git.best_tag({ "1.2.3junk", "01.0.0", "abc123", "release-2.0.0", "v1.0.0rc1", "v1.2.3" }, stable) == "v1.2.3",
		"strict best_tag did not choose the valid tag"
	)
	assert(
		git.best_tag({ "1.2.3junk", "01.0.0", "abc123", "release-2.0.0", "v1.0.0rc1" }, stable) == nil,
		"lenient tag accepted by best_tag"
	)
	assert(
		git.best_tag({ "1.2.3-alpha", "1.2.3-alpha.x" }, exact) == "1.2.3-alpha.x",
		"best_tag prerelease .x selection failed"
	)
end)

test("compile: rejects control bytes in trigger fields and setup fails without hanging", function()
	local spec_lib = require("yap.spec")
	local function fails(spec, needle)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected failure for " .. vim.inspect(spec))
		local msg = tostring(err)
		assert(msg:find(needle, 1, true), ("%s not in %s"):format(needle, msg))
	end
	fails({ "author/a", event = "User Bad\0Ev" }, "NUL")
	fails({ "author/a", event = { "BufRead", "User Bad\1Ev" } }, "control")
	fails({ "author/a", event = { { event = "BufRead", pattern = "*.rs\0" } } }, "NUL")
	fails({ "author/a", event = { { event = "BufRead\0", pattern = "*.rs" } } }, "NUL")
	fails({ "author/a", event = { { event = { "BufRead", "BufNew\0File" } } } }, "NUL")
	fails({ "author/a", ft = "lua\0" }, "NUL")
	fails({ "author/a", ft = { "lua", "python\1" } }, "control")
	fails({ "author/a", cmd = "Bad\0Cmd" }, "NUL")
	fails({ "author/a", cmd = { "Good", "Bad\nCmd" } }, "control")
	fails({ "author/a", keys = "<F5>\0" }, "NUL")
	fails({ "author/a", keys = { { "<F5>", rhs = "x\0y" } } }, "NUL")
	fails({ "author/a", keys = { { "<F5>", desc = "bad\0desc" } } }, "NUL")
	fails({ "author/a", keys = { { "<F5>\0", rhs = "x" } } }, "NUL")
	fails({ "author/a", keys = { { "<F5>", mode = "n\0" } } }, "NUL")
	fails({ "author/a", keys = { { "<F5>", mode = { "n", "v\1" } } } }, "control")
	fails({ "author/a", keys = { { "<F5>", ft = "lua\0" } } }, "NUL")
	local ok_fn, err_fn = pcall(yap.compile, {
		{
			"author/fn",
			name = "fn",
			cmd = function()
				return "Bad\0Cmd"
			end,
		},
	})
	assert(not ok_fn and tostring(err_fn):find("NUL", 1, true), tostring(err_fn))

	run_child(
		"control-trigger-timeout",
		"",
		table.concat({
			"local ok, err = pcall(yap.setup, { { 'author/ctrl', name = 'ctrl', event = 'User Bad' .. string.char(0) .. 'Ev', keys = { { '<F5>' .. string.char(0), rhs = 'x' } } } })",
			"assert(not ok, 'setup accepted control trigger')",
			"assert(tostring(err):find('NUL', 1, true), tostring(err))",
		}, "\n"),
		nil,
		15000
	)
end)

test("compile: typed contract valid shapes and relaxed fast-path scalar types", function()
	local spec_lib = require("yap.spec")
	local compiled = spec_lib.compile({
		{
			"author/typed",
			name = "typed",
			lazy = true,
			priority = 10,
			silent = true,
			enabled = true,
			cond = function()
				return true
			end,
			event = {
				{ event = { "BufReadPost", "BufNewFile" }, pattern = { "*.rs", "*.toml" } },
				"User TypedEvent",
				"VeryLazy",
			},
			ft = { "lua", "python" },
			cmd = { "TypedCmdA", "TypedCmdB" },
			keys = {
				{
					lhs = "<F5>",
					rhs = "ihi",
					mode = { "n", "v" },
					desc = "typed",
					silent = true,
					nowait = false,
					noremap = true,
					remap = false,
					expr = false,
					script = false,
					replace_keycodes = false,
					unique = false,
					ft = { "lua" },
				},
				{ "<F6>", rhs = false },
				{ "<F7>", mode = "" },
				{ "<F8>", mode = {} },
			},
			dependencies = { "author/dep" },
			after = { "dep" },
			module = { "typed", "typed.sub" },
			init = function() end,
			opts = { x = 1 },
			config = true,
			main = "typed",
			build = { "echo one", function() end },
			branch = "main",
			tag = "v1.0.0",
			commit = "abcdef123456",
			version = "^1.0.0",
			data = { k = 1 },
		},
		{ "author/dep", name = "dep" },
	})
	local typed = compiled.registry.typed
	assert(typed and typed.pack_kind == "opt", "typed lazy spec missing")
	assert(type(typed.config) == "function" and typed.auto_main == true, "config=true did not desugar")
	assert(vim.tbl_contains(compiled.routes.fts.lua or {}, "typed"), "typed ft route missing")
	assert(vim.tbl_contains(compiled.routes.cmds.TypedCmdB or {}, "typed"), "typed cmd route missing")
	local has_verylazy = false
	for _, variant in ipairs(compiled.routes.events.VeryLazy or {}) do
		if variant.pattern == nil and vim.tbl_contains(variant.ids, "typed") then
			has_verylazy = true
		end
	end
	assert(has_verylazy, "VeryLazy route missing")
	local key_modes = {}
	for _, variant in ipairs(compiled.routes.keys["<F5>"] or {}) do
		key_modes[variant.mode] = variant
	end
	assert(
		key_modes.n and key_modes.v and key_modes.n.rhs == "ihi" and key_modes.n.desc == "typed",
		"typed key route wrong"
	)
	assert(compiled.routes.keys["<F6>"] == nil, "rhs=false key declaration registered a route")
	assert(
		#(compiled.routes.keys["<F7>"] or {}) == 1 and compiled.routes.keys["<F7>"][1].mode == "",
		"mode='' route wrong"
	)
	assert(compiled.routes.keys["<F8>"] == nil, "mode={} route should have no handler")

	local relaxed = spec_lib.compile({
		{
			"author/relaxed-options",
			name = "relaxed-options",
			init = 42,
			opts = 42,
			cond = "yes",
			enabled = 0,
			lazy = "no",
			submodules = "yes",
			priority = "high",
			main = 42,
			event = 42,
			ft = 42,
			cmd = 42,
			keys = 42,
		},
	})
	assert(relaxed.registry["relaxed-options"].priority == 50, "malformed priority did not fall back to 50")
	assert(relaxed.registry["relaxed-options"].pack_kind == "opt", "relaxed trigger fields must stay lazy")
	assert(next(relaxed.routes.events) == nil, "relaxed event types registered a route")
	assert(next(relaxed.routes.fts) == nil, "relaxed ft types registered a route")
	assert(next(relaxed.routes.cmds) == nil, "relaxed cmd types registered a route")
	assert(next(relaxed.routes.keys) == nil, "relaxed key types registered a route")

	-- Retained security/shape checks still fail after the fast-path relaxation.
	local function still_fails(spec, needle)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected retained failure for " .. needle)
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end
	still_fails({ "author/a", name = "bad*name" }, "glob")
	still_fails({ "author/a", name = "foo.yap-tmp-1-2" }, "reserved")
	still_fails({ "author/a", keys = { { "<F5>", mode = "n\0" } } }, "NUL")
	still_fails({ "author/a", keys = { { "<F5>", mode = "z" } } }, "invalid mode")
	still_fails({ "author/a", event = "NotAnEvent" }, "known Neovim event")
	still_fails({ "author/a", ft = { [1] = "lua", [3] = "python" } }, "sparse")
	still_fails({ "author/a", build = { cmd = "echo hi" } }, "map-shaped")
	still_fails({ "author/a", branch = "main~1" }, "revision expressions")
	still_fails({ "author/a", commit = "HEAD~1" }, "revision expressions")
	still_fails({ "author/a", version = "^1.0.0 || ^2.0.0" }, "semver range")
end)

test("compile: malformed function-trigger returns fail deterministically for every trigger field", function()
	local spec_lib = require("yap.spec")
	local expected = {
		event = {
			"event[1] must be a string, event list, or { event, pattern } table",
			"event[1] must not be empty",
		},
		ft = { "ft[1] must be a string", "ft[1] must not be empty" },
		cmd = { "cmd[1] must be a string", "cmd[1] must not be empty" },
		keys = { "keys[1] must be a string or an entry table", "keys[1] must not be empty" },
	}
	local malformed_values = { { 42, 1 }, { true, 1 }, { "", 2 } }
	for field, needles in pairs(expected) do
		for _, entry in ipairs(malformed_values) do
			local value, needle = entry[1], needles[entry[2]]
			local spec = { "author/" .. field .. "-fn", name = field .. "-fn" }
			spec[field] = function()
				return value
			end
			local ok, err = pcall(spec_lib.compile, { spec })
			assert(not ok, ("malformed %s function return %s was accepted"):format(field, tostring(value)))
			assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
		end
	end

	-- Map-shaped returns are rejected by the retained shape checks for every field.
	local map_needles = {
		event = "must be a dense array of event specs",
		ft = "must be a string or array",
		cmd = "must be a string or array",
		keys = "must be a string or dense array of key entries",
	}
	for field, needle in pairs(map_needles) do
		local spec = { "author/" .. field .. "-map", name = field .. "-map" }
		spec[field] = function()
			return { foo = "bar" }
		end
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, ("map-shaped %s function return was accepted"):format(field))
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end

	-- nil/false/empty table mean "no trigger" and stay lazy, matching lazy.nvim.
	local empty = yap.compile({
		{
			"author/fn-empty-all",
			name = "fn-empty-all",
			event = function()
				return nil
			end,
			ft = function()
				return false
			end,
			cmd = function()
				return {}
			end,
			keys = function()
				return nil
			end,
		},
	})
	assert(empty.registry["fn-empty-all"].pack_kind == "opt", "empty function triggers must stay lazy")
	assert(next(empty.routes.events) == nil, "nil event function registered a route")
	assert(next(empty.routes.fts) == nil, "false ft function registered a route")
	assert(next(empty.routes.cmds) == nil, "empty cmd function registered a route")
	assert(next(empty.routes.keys) == nil, "nil keys function registered a route")

	-- Direct setup surfaces the same deterministic compile diagnostic and rolls back options.
	local pack_dir = vim.fs.joinpath(new_dir("relaxed-fn-setup"), "pack", "yap")
	local rtp_before, packpath_before = vim.o.runtimepath, vim.o.packpath
	local ok_setup, err_setup = pcall(yap.setup, {
		{
			"author/fn-setup-bad",
			name = "fn-setup-bad",
			cmd = function()
				return 42
			end,
		},
	}, { pack_dir = pack_dir })
	assert(not ok_setup, "setup accepted malformed cmd function return")
	assert(tostring(err_setup):find("cmd[1] must be a string", 1, true), tostring(err_setup))
	assert(vim.o.runtimepath == rtp_before, "failed setup changed runtimepath")
	assert(vim.o.packpath == packpath_before, "failed setup changed packpath")
end)

test("startup: malformed relaxed fast-path fields are ignored safely at runtime", function()
	local function make_plugin(label, plugin_script, module_script)
		local dir = new_dir(label)
		write(vim.fs.joinpath(dir, "plugin/plugin.lua"), plugin_script)
		if module_script then
			write(vim.fs.joinpath(dir, "lua/probe.lua"), module_script)
		end
		return dir
	end
	local init_dir = make_plugin("relaxed-init", "vim.g.relaxed_init_plugin = true\n")
	local opts_dir = make_plugin(
		"relaxed-opts",
		"vim.g.relaxed_opts_plugin = true\n",
		"return { setup = function() vim.g.relaxed_opts_auto_setup = true end }\n"
	)
	local opts_config_dir = make_plugin("relaxed-opts-config", "vim.g.relaxed_opts_config_plugin = true\n")
	local main_dir = make_plugin(
		"relaxed-main",
		"vim.g.relaxed_main_plugin = true\n",
		"return { setup = function(o) vim.g.relaxed_main_setup = o and o.x end }\n"
	)
	local cond_dir = make_plugin("relaxed-cond", "vim.g.relaxed_cond_plugin = true\n")
	local lazy_dir = make_plugin(
		"relaxed-lazy",
		"vim.g.relaxed_lazy_plugin = true\nvim.api.nvim_create_user_command('RelaxedLazyCmd', function() vim.g.relaxed_lazy_cmd_ran = true end, { force = true })\n"
	)
	local submodules_dir = make_plugin("relaxed-submodules", "vim.g.relaxed_submodules_plugin = true\n")
	local priority_dir = make_plugin("relaxed-priority", "vim.g.relaxed_priority_plugin = true\n")
	local triggers_dir = make_plugin("relaxed-triggers", "vim.g.relaxed_triggers_plugin = true\n")
	local mixed_dir = make_plugin(
		"relaxed-mixed",
		"vim.g.relaxed_mixed_plugin = true\nvim.api.nvim_create_user_command('RelaxedMixedCmd', function() vim.g.relaxed_mixed_cmd_ran = true end, { force = true })\n"
	)
	local pack_dir = vim.fs.joinpath(new_dir("relaxed-runtime-pack"), "pack", "yap")

	local pre = table.concat({
		"vim.g.relaxed_notes = ''",
		"vim.notify = function(msg) vim.g.relaxed_notes = vim.g.relaxed_notes .. tostring(msg) .. '\\n' end",
		"yap.setup({",
		("  { dir = %q, name = 'init-bad', lazy = false, init = 42, config = function() vim.g.relaxed_init_config = true end },"):format(
			init_dir
		),
		("  { dir = %q, name = 'opts-bad', lazy = false, opts = 42, main = 'optsbad' },"):format(opts_dir),
		("  { dir = %q, name = 'opts-config-bad', lazy = false, opts = 42, config = function(p, o) vim.g.relaxed_opts_config_arg = type(o) == 'table' and next(o) == nil end },"):format(
			opts_config_dir
		),
		("  { dir = %q, name = 'main-bad', lazy = false, opts = { x = 7 }, main = 42 },"):format(main_dir),
		("  { dir = %q, name = 'cond-bad', lazy = false, cond = 'yes', enabled = {}, config = function() vim.g.relaxed_cond_config = true end },"):format(
			cond_dir
		),
		("  { dir = %q, name = 'lazy-bad', lazy = 'no', cmd = 'RelaxedLazyCmd' },"):format(lazy_dir),
		("  { dir = %q, name = 'submodules-bad', lazy = false, submodules = 'yes' },"):format(submodules_dir),
		("  { dir = %q, name = 'priority-bad', lazy = false, priority = 'high', init = function(p) vim.g.relaxed_priority_init = p.priority end, config = function(p) vim.g.relaxed_priority_config = p.priority end },"):format(
			priority_dir
		),
		("  { dir = %q, name = 'triggers-bad', lazy = false, event = 42, ft = true, cmd = 42, keys = 42, init = function() vim.g.relaxed_triggers_init = true end, config = function() vim.g.relaxed_triggers_config = true end },"):format(
			triggers_dir
		),
		("  { dir = %q, name = 'mixed-bad', event = 42, ft = 42, cmd = 'RelaxedMixedCmd', keys = 42 },"):format(mixed_dir),
		("}, { pack_dir = %q })"):format(pack_dir),
	}, "\n")
	local body = table.concat({
		"local notes = vim.g.relaxed_notes or ''",
		"assert(notes == '', 'malformed relaxed fields emitted warnings: ' .. notes)",
		"assert(vim.g.relaxed_init_plugin == true and vim.g.relaxed_init_config == true, 'malformed init broke plugin/config')",
		"assert(vim.g.relaxed_opts_plugin == true and vim.g.relaxed_opts_auto_setup == nil, 'malformed opts triggered implicit config')",
		"assert(vim.g.relaxed_opts_config_plugin == true and vim.g.relaxed_opts_config_arg == true, 'config did not receive empty opts table')",
		"assert(vim.g.relaxed_main_plugin == true and vim.g.relaxed_main_setup == 7, 'malformed main did not fall back to auto main: ' .. tostring(vim.g.relaxed_main_setup))",
		"assert(vim.g.relaxed_cond_plugin == true and vim.g.relaxed_cond_config == true, 'malformed cond/enabled disabled plugin')",
		"assert(vim.g.relaxed_submodules_plugin == true, 'malformed submodules broke load')",
		"assert(vim.g.relaxed_priority_plugin == true and vim.g.relaxed_priority_init == 50 and vim.g.relaxed_priority_config == 50, 'malformed priority did not normalize to 50')",
		"assert(vim.g.relaxed_triggers_plugin == true and vim.g.relaxed_triggers_init == true and vim.g.relaxed_triggers_config == true, 'malformed triggers broke eager plugin/hooks')",
		"assert(vim.g.relaxed_lazy_plugin == nil, 'malformed lazy plugin loaded eagerly despite cmd trigger')",
		"assert(vim.g.relaxed_mixed_plugin == nil, 'malformed trigger sibling loaded eagerly despite cmd route')",
		"vim.cmd('RelaxedLazyCmd')",
		"assert(vim.g.relaxed_lazy_plugin == true and vim.g.relaxed_lazy_cmd_ran == true, 'cmd trigger on malformed lazy spec failed')",
		"vim.cmd('RelaxedMixedCmd')",
		"assert(vim.g.relaxed_mixed_plugin == true and vim.g.relaxed_mixed_cmd_ran == true, 'valid sibling cmd route lost after malformed scalar fields')",
	}, "\n")
	run_child("relaxed-fastpath-runtime", pre, body)
end)

test("compile: early key mode validation and lazy.nvim mode edge shapes", function()
	local spec_lib = require("yap.spec")
	local function fails(spec, needle)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected mode failure: " .. vim.inspect(spec))
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end
	fails({ "author/a", keys = { { "<F5>", mode = "z" } } }, "invalid mode")
	fails({ "author/a", keys = { { "<F5>", mode = "nv" } } }, "invalid mode")
	fails({ "author/a", keys = { { "<F5>", mode = " " } } }, "invalid mode")
	fails({ "author/a", keys = { { "<F5>", mode = { "n", "z" } } } }, "invalid mode")
	fails({ "author/a", keys = { { "<F5>", mode = { "n", 1 } } } }, "mode must be a string or string[]")
	fails({ "author/a", keys = { { "<F5>", mode = { [1] = "n", [3] = "v" } } } }, "mode must be a string or string[]")
	fails({ "author/a", keys = { { "<F5>", mode = 42 } } }, "mode must be a string or string[]")
	fails({ "author/a", keys = { { "<F5>", mode = true } } }, "mode must be a string or string[]")

	local allowed = spec_lib.compile({
		{
			"author/modes",
			name = "modes",
			keys = {
				{ "<F5>", mode = "" },
				{ "<F6>", mode = {} },
				{ "<F7>", mode = { "n", "v", "n" } },
				{ "<F8>", mode = "!" },
			},
		},
	})
	local f5 = allowed.routes.keys["<F5>"] or {}
	assert(#f5 == 1 and f5[1].mode == "", "mode='' route missing")
	assert(allowed.routes.keys["<F6>"] == nil, "mode={} must register no handler")
	assert(allowed.registry.modes.pack_kind == "opt", "mode={} plugin must stay lazy")
	local f7_modes = {}
	for _, variant in ipairs(allowed.routes.keys["<F7>"] or {}) do
		f7_modes[variant.mode] = true
	end
	assert(f7_modes.n and f7_modes.v, "mode array did not expand")
	local f7_count = 0
	for _ in pairs(f7_modes) do
		f7_count = f7_count + 1
	end
	assert(f7_count == 2, "duplicate mode array entries were not deduplicated")
	local f8 = allowed.routes.keys["<F8>"] or {}
	assert(#f8 == 1 and f8[1].mode == "!", "mode='!' route missing")
end)

test("startup: key mode = '' maps multi-mode and mode = {} installs no handler", function()
	local dir = new_dir("mode-edge")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.mode_edge_loaded = (vim.g.mode_edge_loaded or 0) + 1\n")
	run_child(
		"mode-edge",
		table.concat({
			("yap.setup({ { dir = %q, name = 'mode-edge', keys = { { '<F5>', mode = '' }, { '<F6>', mode = {} } } } })"):format(
				dir
			),
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'mode=\"\" did not map normal')",
			"assert(vim.fn.maparg('<F5>', 'v') ~= '', 'mode=\"\" did not map visual')",
			"assert(vim.fn.maparg('<F5>', 'i') == '', 'mode=\"\" unexpectedly mapped insert')",
			"assert(vim.fn.maparg('<F6>', 'n') == '', 'mode={} installed a mapping')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.mode_edge_loaded == 1, 'mode=\"\" trigger did not load plugin')",
		}, "\n")
	)
end)

test("compile: early event validation accepts aliases, User patterns and VeryLazy; rejects unknown events", function()
	local spec_lib = require("yap.spec")
	local function fails(spec)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected unknown event rejection: " .. vim.inspect(spec))
		assert(tostring(err):find("known Neovim event", 1, true), tostring(err))
	end
	fails({ "author/a", event = "NotAnEvent" })
	fails({ "author/a", event = "NotAnEvent *.rs" })
	fails({ "author/a", event = "bufreadpost" })
	fails({ "author/a", event = "Bufreadpost" })
	fails({ "author/a", event = { "BufReadPost", "NotAnEvent" } })
	fails({ "author/a", event = { { event = "NotAnEvent", pattern = "*.rs" } } })
	fails({ "author/a", event = { { event = { "BufReadPost", "NotAnEvent" } } } })
	fails({ "author/a", event = { { "NotAnEvent" } } })
	local compiled = spec_lib.compile({
		{
			"author/events",
			name = "events",
			event = {
				"BufRead",
				"BufCreate",
				"BufWrite",
				"VeryLazy",
				"User CustomEvent",
				"BufReadPre *.rs",
				{ event = { "BufReadPost", "User Inline" }, pattern = { "*.rs", "*.toml" } },
				{ "BufNewFile", "User Nested" },
			},
		},
	})
	local function has_event(event, pattern)
		for _, variant in ipairs(compiled.routes.events[event] or {}) do
			if variant.pattern == pattern and vim.tbl_contains(variant.ids, "events") then
				return true
			end
		end
		return false
	end
	assert(has_event("BufReadPost", nil), "BufRead alias not normalized")
	assert(has_event("BufAdd", nil), "BufCreate alias not normalized")
	assert(has_event("BufWritePre", nil), "BufWrite alias not normalized")
	assert(has_event("VeryLazy", nil), "VeryLazy synthetic event missing")
	assert(has_event("User", "CustomEvent"), "User custom pattern missing")
	assert(has_event("User", "Nested"), "nested User pattern missing")
	assert(has_event("User", "*.rs"), "inline User event with explicit pattern missing")
	assert(has_event("BufReadPre", "*.rs"), "event string pattern missing")
end)

test("compile: event validation is skipped when Neovim event APIs are unavailable", function()
	run_child(
		"event-validation-unavailable",
		"",
		table.concat({
			"local spec = require('yap.spec')",
			"local saved_api, saved_fn = vim.api, vim.fn",
			"vim.api, vim.fn = nil, nil",
			"local ok, compiled = pcall(spec.compile, { { 'author/custom', name = 'custom', event = 'NotAnEvent' } })",
			"vim.api, vim.fn = saved_api, saved_fn",
			"assert(ok, tostring(compiled))",
			"assert(compiled.registry.custom, 'compile failed without event APIs')",
		}, "\n")
	)
end)

test("compile: event fast path stays compatible with older Neovim event lists", function()
	run_child(
		"event-older-runtime",
		"",
		table.concat({
			"local spec = require('yap.spec')",
			"local saved_api, saved_fn = vim.api, vim.fn",
			"local calls = 0",
			"vim.api = setmetatable({ nvim_get_events = false }, { __index = saved_api })",
			"vim.fn = setmetatable({ getcompletion = function(_, kind) calls = calls + 1; return { 'BufModifiedSet' } end }, { __index = saved_fn })",
			"local function compile(event)",
			"  return pcall(spec.compile, { { 'author/a', name = 'a', event = event } })",
			"end",
			"local ok_common, err_common = compile('BufReadPost')",
			"assert(ok_common, tostring(err_common))",
			"assert(calls == 0, 'common event queried the runtime event list')",
			"local ok_missing, err_missing = compile('CmdAtom')",
			"assert(not ok_missing, 'event missing from older runtime was accepted')",
			"assert(tostring(err_missing):find('known Neovim event', 1, true), tostring(err_missing))",
			"assert(calls == 1, 'runtime event fallback call count: ' .. calls)",
			"local ok_old, err_old = compile('BufModifiedSet')",
			"assert(ok_old, tostring(err_old))",
			"assert(calls == 1, 'runtime event list was not cached: ' .. calls)",
			"vim.api, vim.fn = saved_api, saved_fn",
		}, "\n")
	)
end)

test("compile: dev root slashes, dev='' patterns, pack_dir views, SCP remotes and silent diagnostics", function()
	local spec_lib = require("yap.spec")
	local dev_root = new_dir("dev-root-slash")
	local slashed = spec_lib.compile({ { "author/foo", dev = true } }, { dev_root = dev_root .. "///" })
	assert(slashed.registry.foo.dir == dev_root .. "/foo", "dev_root trailing slash: " .. slashed.registry.foo.dir)
	local rooted = spec_lib.compile({ { "author/foo", dev = true } }, { dev_root = "/" })
	assert(rooted.registry.foo.dir == "/foo", "dev_root root: " .. rooted.registry.foo.dir)

	local pattern_root = new_dir("dev-empty-pattern")
	local empty_dev = spec_lib.compile(
		{ { "author/patterned", dev = "" } },
		{ dev = { path = pattern_root, patterns = { "author/" } } }
	)
	local patterned = empty_dev.registry.patterned
	assert(
		patterned.local_plugin == true and patterned.dir == pattern_root .. "/patterned",
		"dev='' blocked pattern match: " .. vim.inspect(patterned)
	)
	assert(patterned.dev == nil, "dev='' must normalize entry.dev to nil: " .. vim.inspect(patterned.dev))
	local absent_dev = spec_lib.compile({ { "author/plain", dev = "" } })
	assert(
		absent_dev.registry.plain.local_plugin == false and absent_dev.registry.plain.dev == nil,
		"dev='' did not behave as absent: " .. vim.inspect(absent_dev.registry.plain)
	)

	local pack_base = new_dir("packdir-function-trigger")
	local pack_dir = vim.fs.joinpath(pack_base, "pack", "yap")
	local seen_setup
	yap.setup({
		{
			"author/demo",
			name = "demo",
			lazy = false,
			event = function(plugin)
				seen_setup = plugin.dir
				return "User PackDirSetup"
			end,
		},
	}, { pack_dir = pack_dir .. "///" })
	assert(seen_setup == pack_dir .. "/start/demo", "setup function view pack_dir: " .. tostring(seen_setup))
	local seen_compile
	spec_lib.compile({
		{
			"author/demo2",
			name = "demo2",
			lazy = true,
			cmd = function(plugin)
				seen_compile = plugin.dir
				return "PackDirCompileCmd"
			end,
		},
	}, { pack_dir = pack_dir .. "/" })
	assert(seen_compile == pack_dir .. "/opt/demo2", "compile function view pack_dir: " .. tostring(seen_compile))
	local home = new_dir("packdir-home")
	with_env({ HOME = home }, function()
		local seen_home
		spec_lib.compile({
			{
				"author/demo3",
				name = "demo3",
				lazy = true,
				cmd = function(plugin)
					seen_home = plugin.dir
					return "PackDirHomeCmd"
				end,
			},
		}, { pack_dir = "~/custom/pack/yap/" })
		assert(seen_home == home .. "/custom/pack/yap/opt/demo3", "tilde pack_dir: " .. tostring(seen_home))
	end)

	local scp = spec_lib.compile({
		{ "git@github.com:author/repo.git", name = "scp-git" },
		{ "user@example.com:author/repo.git", name = "scp-user" },
		{ "example.com:author/repo.git", name = "scp-host" },
		{ "author/repo", name = "github-short" },
	})
	assert(scp.registry["scp-git"].src == "git@github.com:author/repo.git", scp.registry["scp-git"].src)
	assert(scp.registry["scp-user"].src == "user@example.com:author/repo.git", scp.registry["scp-user"].src)
	assert(scp.registry["scp-host"].src == "example.com:author/repo.git", scp.registry["scp-host"].src)
	assert(scp.registry["github-short"].src == "https://github.com/author/repo", scp.registry["github-short"].src)

	local quiet = spec_lib.compile({
		{ "author/quiet", name = "quiet", silent = true, import = "my.plugins" },
		{ import = "my.plugins2", silent = true },
		{ "author/quiet2", name = "quiet2", silent = true, optional = true },
		{ "author/quiet3", name = "quiet3", silent = true, keys = { { "<F5>", desc = "x", foo = 1 } } },
		{ "author/quiet4", name = "quiet4", silent = true, dir = "/tmp/x", build = "echo hi" },
		{ "author/quiet5", name = "quiet5", silent = true, after = { "nope" } },
		{ "author/quiet6", name = "quiet6", silent = true, dev = "" },
		{
			"author/quiet7",
			name = "quiet7",
			silent = true,
			cmd = function()
				error("boom")
			end,
		},
	})
	assert(#quiet.diagnostics == 0, "silent plugin emitted compile diagnostics: " .. vim.inspect(quiet.diagnostics))
	local loud = spec_lib.compile({ { "author/loud", name = "loud", optional = true } })
	assert(#loud.diagnostics == 1 and loud.diagnostics[1].id == "yap-020", vim.inspect(loud.diagnostics))
	local ok_err, err_msg = pcall(spec_lib.compile, {
		{ "author/bad", name = "bad", silent = true, cmd = "Bad\0Cmd" },
	})
	assert(not ok_err and tostring(err_msg):find("NUL", 1, true), tostring(err_msg))
end)

test("compile: duplicate key bindings within one plugin use the last declaration", function()
	local compiled = yap.compile({
		{
			"author/dup",
			name = "dup",
			keys = {
				{ "<F5>", rhs = "first", desc = "first" },
				{ "<F5>", rhs = "second", desc = "second" },
			},
		},
	})
	local variants = compiled.routes.keys["<F5>"] or {}
	assert(#variants == 1, "duplicate key left multiple variants: " .. vim.inspect(variants))
	assert(
		variants[1].rhs == "second" and variants[1].desc == "second" and vim.deep_equal(variants[1].ids, { "dup" }),
		"last duplicate declaration did not win: " .. vim.inspect(variants)
	)
	assert(#compiled.diagnostics == 0, "same-plugin duplicate warned: " .. vim.inspect(compiled.diagnostics))

	local equiv = yap.compile({
		{
			"author/dup2",
			name = "dup2",
			keys = {
				{ "<C-h>", rhs = "first" },
				{ "<c-H>", rhs = "second" },
			},
		},
	})
	local found = 0
	for _, list in pairs(equiv.routes.keys) do
		for _, variant in ipairs(list) do
			if vim.tbl_contains(variant.ids, "dup2") then
				found = found + 1
				assert(variant.rhs == "second", "equivalent lhs duplicate not last: " .. vim.inspect(variant))
			end
		end
	end
	assert(found == 1, "equivalent lhs duplicate left " .. found .. " variants")

	local dir = new_dir("dup-key-child")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.dup_key_plugin = true\n")
	run_child(
		"dup-key-child",
		table.concat({
			"yap.setup({ { dir = " .. ("%q"):format(dir) .. ", name = 'dup-key', keys = {",
			"  { '<F5>', rhs = 'first', desc = 'first' },",
			"  { '<F5>', rhs = 'second', desc = 'second' },",
			"} } })",
		}, "\n"),
		table.concat({
			"local map = vim.fn.maparg('<F5>', 'n', false, true)",
			"assert(map.desc == 'second', 'plan kept first duplicate mapping: ' .. tostring(map.desc))",
		}, "\n")
	)
end)
