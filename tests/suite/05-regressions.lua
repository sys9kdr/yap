--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
---------------------------------------------------------------------------
-- Additional regression coverage
---------------------------------------------------------------------------

test("compile: nested spec lists flatten and malformed triggers are rejected", function()
	local compiled = yap.compile({
		"author/one",
		{ "author/two", cmd = "TwoCmd" },
		{ { { "author/three", name = "three" } } },
	})
	assert(compiled.registry.one and compiled.registry.two and compiled.registry.three, "nested specs did not flatten")
	assert(compiled.registry.two.eager == false, "cmd trigger must stay lazy")
	assert(vim.tbl_contains(compiled.routes.cmds.TwoCmd, "two"), "cmd route missing")
	local ok, err = pcall(yap.compile, { { "author/bad", keys = { { lhs = "" } } } })
	assert(not ok and tostring(err):find("non%-empty lhs"), tostring(err))
	local ok2, err2 = pcall(yap.compile, { { "author/badver", version = "^1.0.0 || ^2.0.0" } })
	assert(not ok2 and tostring(err2):find("semver range"), tostring(err2))
end)

test("compile: top-level plugin stays eager when named by a lazy dependency", function()
	local compiled = yap.compile({
		{ "author/lazy-parent", name = "lazy-parent", event = "User LazyParent", dependencies = { "top-dep" } },
		{ "author/top-dep", name = "top-dep" },
	})
	assert(compiled.registry["lazy-parent"].pack_kind == "opt", "lazy parent must stay opt")
	assert(compiled.registry["top-dep"].pack_kind == "start", "top-level dependency was demoted to opt")
end)

test("compile: dependencies merge with explicit after and missing after warns", function()
	local compiled = yap.compile({
		{ "author/parent", name = "parent", dependencies = { "dep" }, after = { "other" } },
		{ "author/dep", name = "dep" },
		{ "author/other", name = "other" },
	})
	local parent = compiled.registry.parent
	assert(vim.deep_equal(parent.after, { "other", "dep" }), "merged after: " .. vim.inspect(parent.after))
	assert(vim.deep_equal(parent.dependencies, { "dep" }), "dependencies: " .. vim.inspect(parent.dependencies))
	local missing = yap.compile({ { "author/p", name = "p", after = { "nope" } } })
	local msg = table.concat(
		vim.tbl_map(function(d)
			return d.message or d.detail or ""
		end, missing.diagnostics),
		"\n"
	)
	assert(msg:find("after dependency on 'nope'"), "missing after warning: " .. msg)
end)

test("compile: dev paths, patterns and fallback select local or managed sources", function()
	local dev_root = new_dir("dev-root")
	local dev_plugin = vim.fs.joinpath(dev_root, "devplugin")
	vim.fn.mkdir(dev_plugin, "p")
	vim.fn.mkdir(vim.fs.joinpath(dev_root, "patterned"), "p")
	local explicit = new_dir("dev-explicit")
	local compiled = yap.compile({
		{ "author/devplugin", dev = true },
		{ "author/other", dev_path = explicit },
		{ "author/patterned" },
		{ "author/missingdev", dev = true },
		{ ".hidden/devpattern", name = "local-patterned" },
	}, {
		dev = { path = dev_root, patterns = { "author/patterned", "devpattern" }, fallback = true },
	})
	local dev = compiled.registry.devplugin
	assert(dev.local_plugin == true and dev.dir == dev_plugin, "dev root: " .. vim.inspect(dev.dir))
	assert(dev.pkg == nil, "dev checkout must not be managed")
	local other = compiled.registry.other
	assert(other.local_plugin == true and other.dir == explicit, "dev_path: " .. vim.inspect(other.dir))
	local patterned = compiled.registry.patterned
	assert(
		patterned.local_plugin == true and patterned.dir == vim.fs.joinpath(dev_root, "patterned"),
		"dev pattern: " .. vim.inspect(patterned.dir)
	)
	local missing = compiled.registry.missingdev
	assert(missing.local_plugin == false, "missing dev with fallback must stay managed")
	assert(missing.src == "https://github.com/author/missingdev", "fallback src: " .. tostring(missing.src))
	local local_patterned = compiled.registry["local-patterned"]
	assert(
		local_patterned.local_plugin == true
			and local_patterned.src == ".hidden/devpattern"
			and local_patterned.dir:sub(-#"/.hidden/devpattern") == "/.hidden/devpattern",
		"dev.patterns rewrote a local source: " .. vim.inspect(local_patterned)
	)
end)

test("installer: disabled verdicts skip sync/update and cond receives the plugin", function()
	local repo = make_repo("disabled-verdict", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-disabled-verdict"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{
			url = "file://" .. repo,
			name = "disabled-demo",
			opts = { x = 3 },
			enabled = function()
				return false
			end,
		},
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 0 and #report.failed == 0, vim.inspect(report))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt/disabled-demo")) == 0, "disabled plugin was installed")

	local seen
	yap.setup({
		{
			url = "file://" .. repo,
			name = "disabled-demo",
			lazy = true,
			opts = { x = 4 },
			cond = function(plugin)
				seen = plugin
				return false
			end,
		},
	}, opts)
	report = yap.update(nil, { force = true, self = false })
	assert(#report.updated == 0 and #report.installed == 0, vim.inspect(report))
	assert(seen and seen.name == "disabled-demo" and seen.opts.x == 4, "cond plugin view: " .. vim.inspect(seen))

	yap.setup({ { url = "file://" .. repo, name = "disabled-demo", lazy = true } }, opts)
	assert(yap.sync().installed[1] == "disabled-demo", "enabled plugin was not installed")
end)

test("installer: version ranges choose matching tags, pin blocks updates and tag wins", function()
	local repo = make_repo("semver-range", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
		{ tag = "v2.0.0", value = "three" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-semver-range"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local dir = vim.fs.joinpath(pack_dir, "start/semver-demo")
	yap.setup({ { url = "file://" .. repo, name = "semver-demo", version = "^1.0.0", pin = true } }, opts)
	assert(yap.sync().installed[1] == "semver-demo", "semver install failed")
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("two"), "range did not pick v1.1.0")

	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { v = 'four' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "v1.2.0" }, repo)
	sh({ "git", "tag", "v1.2.0" }, repo)

	yap.setup({ { url = "file://" .. repo, name = "semver-demo", version = "^1.0.0", pin = true } }, opts)
	local pinned = yap.update(nil, { force = true, self = false })
	assert(vim.tbl_contains(pinned.unchanged, "semver-demo"), "pin was not reported unchanged: " .. vim.inspect(pinned))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("two"), "pinned plugin moved")
	local forced = yap.update(nil, { force = true, force_pin = true, self = false })
	assert(#forced.updated == 1, "force_pin did not update: " .. vim.inspect(forced))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("four"), "range did not pick v1.2.0")

	yap.setup({
		{ url = "file://" .. repo, name = "semver-demo", tag = "v1.0.0", version = "^1.0.0" },
	}, opts)
	local tagged = yap.update(nil, { force = true, self = false })
	assert(#tagged.updated == 1, "tag override did not update: " .. vim.inspect(tagged))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "tag did not win over version")

	local ok, err = pcall(yap.update, { "not-declared" }, { force = true, self = false })
	assert(not ok and tostring(err):find("unknown plugin"), tostring(err))
end)

test("installer: build list runs shell steps and functions in order in the checkout", function()
	local repo = make_repo("build-list", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-list"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{
			url = "file://" .. repo,
			name = "build-list",
			lazy = true,
			build = {
				"echo one > first.txt",
				function(plugin)
					vim.g.build_list_plugin = { name = plugin.name, dir = plugin.dir }
					vim.fn.writefile({ "two" }, plugin.dir .. "/second.txt")
				end,
				"cat first.txt second.txt > combined.txt",
			},
		},
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	local dir = vim.fs.joinpath(pack_dir, "opt/build-list")
	assert(read(vim.fs.joinpath(dir, "combined.txt")) == "one\ntwo", "build step order/output mismatch")
	assert(vim.g.build_list_plugin and vim.g.build_list_plugin.name == "build-list", vim.inspect(vim.g.build_list_plugin))
end)

test("installer: build command killed by signal fails the install", function()
	local repo = make_repo("build-signal", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-signal"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "build-signal", lazy = true, build = "kill -TERM $$" } }, opts)
	local report = yap.sync()
	assert(#report.failed == 1 and report.failed[1].id == "build-signal", vim.inspect(report))
	local err = tostring(report.failed[1].err)
	assert(err:find("signal 15", 1, true), "signal not reported: " .. err)
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt/build-signal")) == 0, "signal-killed build was installed")
	assert(
		#vim.fn.glob(vim.fs.joinpath(pack_dir, "opt/build-signal.yap-tmp-*"), false, true) == 0,
		"signal-killed build left a temporary checkout"
	)
end)

test("installer: build functions see spec plugin fields and shell builds honor $SHELL", function()
	local repo = make_repo("build-view", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-view"), "pack", "yap")
	local wrapper_dir = new_dir("build-shell-wrapper")
	local wrapper = vim.fs.joinpath(wrapper_dir, "fake-shell")
	write(
		wrapper,
		table.concat({
			"#!/bin/sh",
			"printf '%s' \"$1\" > shell_arg.txt",
			'exec /bin/sh "$@"',
		}, "\n")
	)
	assert(vim.uv.fs_chmod(wrapper, 493), "could not make fake shell executable")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	local seen
	with_env({ SHELL = wrapper }, function()
		yap.setup({
			{
				url = url,
				name = "build-view",
				lazy = true,
				opts = { x = 1 },
				module = "buildviewmod",
				data = { key = "value" },
				build = {
					function(plugin)
						seen = {
							name = plugin.name,
							dir = plugin.dir,
							url = plugin.url,
							lazy = plugin.lazy,
							opts = plugin.opts and plugin.opts.x,
							module = plugin.module,
							data = plugin.data and plugin.data.key,
							priority = plugin.priority,
							build_type = type(plugin.build),
							spec_name = plugin.spec and plugin.spec.id,
						}
						vim.fn.writefile({ "view" }, plugin.dir .. "/view.txt")
					end,
					"echo shell > shell.txt",
				},
			},
		}, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	end)
	local dir = vim.fs.joinpath(pack_dir, "opt/build-view")
	assert(
		seen and seen.name == "build-view" and seen.dir ~= dir and seen.dir:find("build-view.yap-tmp-", 1, true),
		"build plugin dir mismatch: " .. vim.inspect(seen)
	)
	assert(seen.url == url, "build plugin url mismatch: " .. vim.inspect(seen))
	assert(seen.lazy == true, "build plugin lazy mismatch: " .. vim.inspect(seen))
	assert(seen.opts == 1, "build plugin opts mismatch: " .. vim.inspect(seen))
	assert(seen.module == "buildviewmod", "build plugin module mismatch: " .. vim.inspect(seen))
	assert(seen.data == "value", "build plugin data mismatch: " .. vim.inspect(seen))
	assert(seen.priority == 50, "build plugin priority mismatch: " .. vim.inspect(seen))
	assert(seen.build_type == "table", "build plugin build field mismatch: " .. vim.inspect(seen))
	assert(seen.spec_name == "build-view", "build plugin spec field mismatch: " .. vim.inspect(seen))
	assert(read(vim.fs.joinpath(dir, "view.txt")) == "view", "build function output missing")
	assert(read(vim.fs.joinpath(dir, "shell.txt")) == "shell", "shell build output missing")
	assert(read(vim.fs.joinpath(dir, "shell_arg.txt")) == "-c", "shell did not receive -c")
end)

test("compile: function triggers evaluate with plugin table for event/cmd/ft/keys", function()
	local dir = new_dir("function-triggers")
	local seen = {}
	local compiled = yap.compile({
		{
			dir = dir,
			name = "fn-triggers",
			opts = { x = 7 },
			event = function(plugin, base)
				seen.event = {
					name = plugin.name,
					dir = plugin.dir,
					url = plugin.url,
					lazy = plugin.lazy,
					opts = plugin.opts and plugin.opts.x,
					base_type = type(base),
					base_len = #base,
					raw_event = type(plugin.event),
				}
				base[1] = "User FnTrigger"
				return base
			end,
			cmd = function(plugin)
				seen.cmd = plugin.name
				return { "FnCmdOne", "FnCmdTwo" }
			end,
			ft = function(plugin)
				seen.ft = plugin.name
				return "fntrigger"
			end,
			keys = function(plugin)
				seen.keys = plugin.name
				return "<F4>"
			end,
		},
		{
			dir = new_dir("function-trigger-nil"),
			name = "fn-nil",
			event = function(plugin, base)
				seen.nil_plugin = plugin
				assert(type(base) == "table", "trigger base must be a table")
				return nil
			end,
		},
		{
			dir = new_dir("function-trigger-eager"),
			name = "fn-eager",
			lazy = false,
			cmd = function(plugin)
				seen.eager_lazy = plugin.lazy
				return "FnEagerCmd"
			end,
		},
	})
	local entry = compiled.registry["fn-triggers"]
	assert(entry.eager == false and entry.pack_kind == "opt", "function trigger must make the plugin lazy")
	assert(seen.event.name == "fn-triggers", vim.inspect(seen.event))
	assert(seen.event.dir == dir, "plugin dir mismatch: " .. tostring(seen.event.dir))
	assert(seen.event.url == dir, "plugin url mismatch: " .. tostring(seen.event.url))
	assert(seen.event.lazy == true, "plugin.lazy " .. tostring(seen.event.lazy))
	assert(seen.event.opts == 7, "plugin.opts.x " .. tostring(seen.event.opts))
	assert(seen.event.base_type == "table" and seen.event.base_len == 0, vim.inspect(seen.event))
	assert(seen.event.raw_event == "function", "plugin.event should stay the raw field")
	assert(
		seen.cmd == "fn-triggers" and seen.ft == "fn-triggers" and seen.keys == "fn-triggers",
		"plugin table mismatch in trigger callbacks: " .. vim.inspect(seen)
	)

	local event_found = false
	for _, variant in ipairs(compiled.routes.events.User or {}) do
		if variant.pattern == "FnTrigger" and vim.tbl_contains(variant.ids, "fn-triggers") then
			event_found = true
		end
	end
	assert(event_found, "function event route missing: " .. vim.inspect(compiled.routes.events))
	assert(vim.tbl_contains(compiled.routes.cmds.FnCmdOne or {}, "fn-triggers"), "first function cmd route missing")
	assert(vim.tbl_contains(compiled.routes.cmds.FnCmdTwo or {}, "fn-triggers"), "second function cmd route missing")
	assert(vim.tbl_contains(compiled.routes.fts.fntrigger or {}, "fn-triggers"), "function ft route missing")
	local key_found = false
	for _, variant in ipairs(compiled.routes.keys["<F4>"] or {}) do
		if vim.tbl_contains(variant.ids, "fn-triggers") then
			key_found = true
		end
	end
	assert(key_found, "function key route missing: " .. vim.inspect(compiled.routes.keys))

	local nil_entry = compiled.registry["fn-nil"]
	assert(nil_entry.eager == false and nil_entry.pack_kind == "opt", "nil-returning function trigger must stay lazy")
	assert(seen.nil_plugin.name == "fn-nil" and seen.nil_plugin.lazy == true, "nil trigger plugin view")
	assert(seen.eager_lazy == false, "lazy=false must expose plugin.lazy=false")
	assert(compiled.registry["fn-eager"].eager == true, "lazy=false must force eager despite function trigger")
	assert(vim.tbl_contains(compiled.routes.cmds.FnEagerCmd or {}, "fn-eager"), "eager function cmd route missing")

	local ok, err =
		pcall(yap.compile, { {
			"author/badfn",
			name = "badfn",
			event = function()
				return 42
			end,
		} })
	assert(not ok and tostring(err):find("event%[1%] must be a string"), tostring(err))
	local ok2, err2 = pcall(yap.compile, {
		{
			"author/badkeysfn",
			name = "badkeysfn",
			keys = function()
				return { { lhs = "" } }
			end,
		},
	})
	assert(not ok2 and tostring(err2):find("non%-empty lhs"), tostring(err2))
	local ok3, compiled3 = pcall(yap.compile, {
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
	})
	assert(ok3, tostring(compiled3))
	local throw_msg = table.concat(
		vim.tbl_map(function(d)
			return d.message or d.detail or ""
		end, compiled3.diagnostics),
		"\n"
	)
	assert(
		throw_msg:find("cmd trigger function failed:") and throw_msg:find("boom"),
		"throwing trigger warning missing: " .. throw_msg
	)
	assert(
		vim.tbl_contains(compiled3.routes.fts.throwft or {}, "throwfn"),
		"valid trigger field lost after throwing sibling: " .. vim.inspect(compiled3.routes.fts)
	)
end)

test("startup: function triggers activate plugins through event/cmd/ft/keys", function()
	local event_dir = new_dir("fn-event")
	local cmd_dir = new_dir("fn-cmd")
	local ft_dir = new_dir("fn-ft")
	local key_dir = new_dir("fn-keys")
	write(vim.fs.joinpath(event_dir, "plugin/plugin.lua"), "vim.g.fn_event_loaded = true\n")
	write(
		vim.fs.joinpath(cmd_dir, "plugin/plugin.lua"),
		"vim.g.fn_cmd_loaded = true\nvim.api.nvim_create_user_command('FnLoadedCmd', function() vim.g.fn_cmd_ran = true end, { force = true })\n"
	)
	write(vim.fs.joinpath(ft_dir, "plugin/plugin.lua"), "vim.g.fn_ft_loaded = true\n")
	write(vim.fs.joinpath(key_dir, "plugin/plugin.lua"), "vim.g.fn_key_loaded = true\n")
	run_child(
		"function-triggers",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'fn-event', event = function(p) return 'User FnEvent' end },"):format(event_dir),
			("  { dir = %q, name = 'fn-cmd', cmd = function(p) return 'FnLoadedCmd' end },"):format(cmd_dir),
			("  { dir = %q, name = 'fn-ft', ft = function(p) return 'fnloadedft' end },"):format(ft_dir),
			("  { dir = %q, name = 'fn-keys', keys = function(p) return '<F8>' end },"):format(key_dir),
			"})",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'FnEvent' })",
			"assert(vim.g.fn_event_loaded == true, 'function event did not load plugin')",
			"vim.cmd('FnLoadedCmd')",
			"assert(vim.g.fn_cmd_loaded == true, 'function cmd did not load plugin')",
			"assert(vim.g.fn_cmd_ran == true, 'function cmd did not replay the command')",
			"vim.bo.filetype = 'fnloadedft'",
			"assert(vim.g.fn_ft_loaded == true, 'function ft did not load plugin')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F8>', true, false, true), 'mx', false)",
			"assert(vim.g.fn_key_loaded == true, 'function key did not load plugin')",
		}, "\n")
	)
end)

test("installer: explicit build.lua runs in checkout with plugin context", function()
	local repo = make_repo("build-lua-explicit", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(repo, "build.lua"),
		table.concat({
			"local plugin = ...",
			"assert(type(plugin) == 'table' and plugin.name == 'build-lua-explicit', 'missing plugin context')",
			"assert(require('demo').v == 'one', 'plugin module not resolvable')",
			"vim.g.build_lua_context = { name = plugin.name, dir = plugin.dir }",
			"vim.fn.writefile({ 'built' }, plugin.dir .. '/built.txt')",
		}, "\n")
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "add build.lua" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-lua-explicit"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. repo, name = "build-lua-explicit", lazy = true, build = "build.lua" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	local dir = vim.fs.joinpath(pack_dir, "opt/build-lua-explicit")
	assert(read(vim.fs.joinpath(dir, "built.txt")) == "built", "explicit build.lua did not run in checkout")
	assert(
		vim.g.build_lua_context and vim.g.build_lua_context.name == "build-lua-explicit",
		vim.inspect(vim.g.build_lua_context)
	)
	assert(
		not table.concat(vim.api.nvim_list_runtime_paths(), "\n"):find("yap%-tmp"),
		"the temporary checkout stayed on runtimepath"
	)
	package.loaded["demo"] = nil
end)

test("installer: build.lua and build/init.lua auto-detect, build=false disables it", function()
	local root_repo = make_repo("build-auto-root", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(root_repo, "build.lua"),
		"local plugin = ...\nvim.fn.writefile({ 'root' }, plugin.dir .. '/built.txt')\n"
	)
	write(vim.fs.joinpath(root_repo, "build/init.lua"), "error('build/init.lua must not win over build.lua')\n")
	sh({ "git", "add", "-A" }, root_repo)
	sh({ "git", "commit", "-qm", "add build.lua" }, root_repo)

	local init_repo = make_repo("build-auto-init", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(init_repo, "build/init.lua"),
		"local plugin = ...\nvim.fn.writefile({ 'init' }, plugin.dir .. '/built.txt')\n"
	)
	sh({ "git", "add", "-A" }, init_repo)
	sh({ "git", "commit", "-qm", "add build/init.lua" }, init_repo)

	local off_repo = make_repo("build-auto-off", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(off_repo, "build.lua"), "error('build=false must disable auto-detection')\n")
	sh({ "git", "add", "-A" }, off_repo)
	sh({ "git", "commit", "-qm", "add failing build.lua" }, off_repo)

	local pack_dir = vim.fs.joinpath(new_dir("pack-build-auto"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. root_repo, name = "build-auto-root", lazy = true },
		{ url = "file://" .. init_repo, name = "build-auto-init", lazy = true },
		{ url = "file://" .. off_repo, name = "build-auto-off", lazy = true, build = false },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 3 and #report.failed == 0, vim.inspect(report))
	assert(
		read(vim.fs.joinpath(pack_dir, "opt/build-auto-root/built.txt")) == "root",
		"auto-detected build.lua did not run"
	)
	assert(
		read(vim.fs.joinpath(pack_dir, "opt/build-auto-init/built.txt")) == "init",
		"auto-detected build/init.lua did not run"
	)
	assert(
		vim.fn.filereadable(vim.fs.joinpath(pack_dir, "opt/build-auto-off/built.txt")) == 0,
		"build=false still ran auto-detected build.lua"
	)
end)

test("installer: failing Lua build file aborts install and preserves old checkout", function()
	local repo = make_repo("build-lua-fail", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(repo, "build.lua"),
		"local plugin = ...\nvim.fn.writefile({ 'one' }, plugin.dir .. '/built.txt')\n"
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "add build.lua" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-lua-fail"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "build-lua-fail", lazy = true } }, opts)
	assert(yap.sync().installed[1] == "build-lua-fail", "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "opt/build-lua-fail")
	assert(read(vim.fs.joinpath(dir, "built.txt")) == "one", "initial build.lua did not run")

	write(vim.fs.joinpath(repo, "build.lua"), "error('lua build boom')\n")
	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { v = 'two' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "break build" }, repo)
	local failed = yap.update(nil, { force = true, self = false })
	assert(#failed.failed == 1 and #failed.updated == 0, vim.inspect(failed))
	assert(tostring(failed.failed[1].err):find("lua build boom"), tostring(failed.failed[1].err))
	assert(read(vim.fs.joinpath(dir, "built.txt")) == "one", "failed Lua build replaced the old checkout")
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "failed Lua build advanced the old checkout")

	local pack2 = vim.fs.joinpath(new_dir("pack-build-lua-fail-fresh"), "pack", "yap")
	yap.setup({ { url = "file://" .. repo, name = "build-lua-fail", lazy = true } }, setup_opts(pack2))
	local fresh = yap.sync()
	assert(#fresh.failed == 1 and #fresh.installed == 0, vim.inspect(fresh))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack2, "opt/build-lua-fail")) == 0, "failed fresh build swapped in")
end)

test("installer: build preparation and cleanup handle special-character paths and escaped runtimepath", function()
	local repo = make_repo("build-special-path", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(repo, "ftdetect/special.lua"),
		"vim.g.build_special_ftdetect = (vim.g.build_special_ftdetect or 0) + 1\n"
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "add ftdetect" }, repo)
	local root = new_dir("pack-build-special")
	local pack_dir = vim.fs.joinpath(root, "we`ird,pack$HOME#%[]{}*?", "pack", "yap")
	local opts = setup_opts(pack_dir)
	local original_rtp = vim.o.runtimepath
	local custom_entry = vim.fs.joinpath(root, "escaped,dir$HOME#%`x")
	local escaped_entry = custom_entry:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$`])", "\\%1")
	local custom_rtp = escaped_entry .. "," .. original_rtp
	vim.o.runtimepath = custom_rtp
	package.loaded["demo"] = nil
	vim.g.demo_plugin = 0
	local ok, err = pcall(function()
		vim.g.build_special_ftdetect = 0
		vim.g.build_special_ok = false
		yap.setup({
			{
				url = "file://" .. repo,
				name = "build-special",
				lazy = true,
				build = function(plugin)
					assert(require("demo").v == "one", "plugin module not resolvable from special path")
					assert(vim.g.demo_plugin == 1, "plugin file not sourced from special path")
					assert(vim.g.build_special_ftdetect == 1, "ftdetect file not sourced from special path")
					local escaped_temp = plugin.dir:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$`])", "\\%1")
					assert(vim.o.runtimepath:find(escaped_temp, 1, true), "escaped temporary runtimepath entry missing")
					vim.g.build_special_ok = true
				end,
			},
		}, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
		assert(vim.g.build_special_ok, "special-path build did not run")
		assert(vim.o.runtimepath == custom_rtp, "build cleanup did not restore exact runtimepath")
	end)
	vim.o.runtimepath = original_rtp
	package.loaded["demo"] = nil
	if not ok then
		error(err, 0)
	end
end)

test("installer: build command retry only runs missing commands", function()
	local repo = make_repo("build-retry-src", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(repo, "plugin/prepared.lua"),
		table.concat({
			"vim.api.nvim_create_user_command('YapBuildPrepared', function()",
			"  vim.g.build_prepared_ran = (vim.g.build_prepared_ran or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "prepared command" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-retry"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo

	vim.g.build_prepared_ran = 0
	pcall(vim.api.nvim_del_user_command, "YapBuildPrepared")
	yap.setup({ { url = url, name = "build-retry", lazy = true, build = ":YapBuildPrepared" } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(
		vim.g.build_prepared_ran == 1,
		"missing build command was not retried after preparation: " .. tostring(vim.g.build_prepared_ran)
	)
	pcall(vim.api.nvim_del_user_command, "YapBuildPrepared")

	vim.g.build_e492_count = 0
	vim.api.nvim_create_user_command("YapBuildE492", function()
		vim.g.build_e492_count = vim.g.build_e492_count + 1
		error("E492: Not an editor command: YapBuildE492")
	end, { force = true })
	yap.setup({ { url = url, name = "build-e492", lazy = true, build = ":YapBuildE492" } }, opts)
	local failed = yap.sync()
	assert(#failed.failed == 1 and #failed.installed == 0, vim.inspect(failed))
	assert(
		vim.g.build_e492_count == 1,
		"existing E492 command callback was retried: " .. tostring(vim.g.build_e492_count)
	)
	pcall(vim.api.nvim_del_user_command, "YapBuildE492")
end)

test("installer: build module cleanup restores preloaded modules and handles C and slash names", function()
	local repo = make_repo("build-module-edge", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(repo, "lua/demo/sub.lua"), "return { v = 'sub' }\n")
	write(vim.fs.joinpath(repo, "lua/ns/sub.lua"), "return { v = 'slash' }\n")
	write(vim.fs.joinpath(repo, "lua/cmod.so"), "fake\n")
	write(vim.fs.joinpath(repo, "lua/dmod.dll"), "fake\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "module edge fixtures" }, repo)
	local url = "file://" .. repo

	local old_demo = { v = "preloaded" }
	package.loaded["demo"] = old_demo
	package.loaded["demo.sub"] = nil
	package.loaded["ns/sub"] = nil
	package.loaded["cmod"] = nil
	package.loaded["dmod"] = nil
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-module-edge"), "pack", "yap")
	yap.setup({
		{
			url = url,
			name = "module-edge",
			lazy = true,
			build = function()
				package.loaded["demo"] = nil
				assert(require("demo").v == "one", "temporary demo module did not load")
				package.loaded["demo.sub"] = require("demo.sub")
				package.loaded["ns/sub"] = require("ns.sub")
				package.loaded["cmod"] = {}
				package.loaded["dmod"] = {}
			end,
		},
	}, setup_opts(pack_dir))
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(package.loaded["demo"] == old_demo, "pre-existing package.loaded value not restored")
	assert(package.loaded["demo.sub"] == nil, "temporary submodule leaked")
	assert(package.loaded["ns/sub"] == nil, "slash-named temporary module leaked")
	assert(package.loaded["cmod"] == nil, "temporary .so module leaked")
	assert(package.loaded["dmod"] == nil, "temporary .dll module leaked")

	local old_fail = { v = "old-fail" }
	package.loaded["demo"] = old_fail
	local pack_fail = vim.fs.joinpath(new_dir("pack-build-module-edge-fail"), "pack", "yap")
	yap.setup({
		{
			url = url,
			name = "module-edge-fail",
			lazy = true,
			build = function()
				package.loaded["demo"] = nil
				require("demo")
				error("build boom")
			end,
		},
	}, setup_opts(pack_fail))
	local failed = yap.sync()
	assert(#failed.failed == 1 and #failed.installed == 0, vim.inspect(failed))
	assert(package.loaded["demo"] == old_fail, "failed build did not restore pre-existing package.loaded value")
	package.loaded["demo"] = nil
end)

test("installer: build modules loaded from the temporary checkout are cleared", function()
	local repo = make_repo("build-module-clean", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(repo, "lua/demo/sub.lua"), "return { v = 'sub' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "add submodule" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-module-clean"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	package.loaded["demo"] = nil
	package.loaded["demo.sub"] = nil

	yap.setup({
		{
			url = url,
			name = "demo",
			lazy = true,
			build = function()
				assert(require("demo").v == "one", "root module not loadable from temp checkout")
				assert(require("demo.sub").v == "sub", "submodule not loadable from temp checkout")
			end,
		},
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(package.loaded["demo"] == nil, "root module from temporary checkout leaked into package.loaded")
	assert(package.loaded["demo.sub"] == nil, "submodule from temporary checkout leaked into package.loaded")

	local pack2 = vim.fs.joinpath(new_dir("pack-build-module-fail"), "pack", "yap")
	yap.setup({
		{
			url = url,
			name = "demo",
			lazy = true,
			build = function()
				require("demo")
				require("demo.sub")
				error("build fails after require")
			end,
		},
	}, setup_opts(pack2))
	local failed = yap.sync()
	assert(#failed.failed == 1 and #failed.installed == 0, vim.inspect(failed))
	assert(package.loaded["demo"] == nil, "failed build left root module from temporary checkout loaded")
	assert(package.loaded["demo.sub"] == nil, "failed build left submodule from temporary checkout loaded")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack2, "opt", "demo")) == 0, "failed build swapped in checkout")
end)

test("status: reports managed and local states and counts missing locals", function()
	local repo = make_repo("status-demo", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-status"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "status-demo", lazy = true } }, opts)
	yap.sync()
	local dir = vim.fs.joinpath(pack_dir, "opt/status-demo")

	local function plugin_state(id)
		for _, plugin in ipairs(yap.status().plugins) do
			if plugin.id == id then
				return plugin
			end
		end
	end
	assert(plugin_state("status-demo").state == "ok", "fresh status not ok")

	local lock = vim.json.decode(read(lock_path))
	lock.plugins["status-demo"].rev = string.rep("0", 40)
	write(lock_path, vim.json.encode(lock))
	local status = yap.status()
	assert(plugin_state("status-demo").state == "mismatch", "mismatch state missing")
	assert(vim.tbl_contains(status.mismatch, "status-demo"), "mismatch list missing id")

	write(lock_path, vim.json.encode({ version = 1, plugins = {} }))
	status = yap.status()
	assert(plugin_state("status-demo").state == "unmanaged", "unmanaged state missing")
	assert(vim.tbl_contains(status.unmanaged, "status-demo"), "unmanaged list missing id")

	vim.fn.delete(vim.fs.joinpath(dir, ".git"), "rf")
	status = yap.status()
	assert(plugin_state("status-demo").state == "error", "error state missing")
	assert(vim.tbl_contains(status.errors, "status-demo"), "errors list missing id")

	vim.fn.delete(dir, "rf")
	status = yap.status()
	assert(plugin_state("status-demo").state == "missing", "missing state missing")
	assert(vim.tbl_contains(status.missing, "status-demo"), "missing list missing id")

	local local_dir = new_dir("status-local")
	local missing_local = vim.fs.joinpath(TMP, "status-local-missing")
	yap.setup({
		{ dir = local_dir, name = "status-local" },
		{ dir = missing_local, name = "status-local-missing" },
	}, opts)
	status = yap.status()
	assert(plugin_state("status-local").state == "local", "local state missing")
	assert(plugin_state("status-local-missing").state == "missing", "missing local state missing")
	assert(vim.tbl_contains(status.missing, "status-local-missing"), "missing local not counted")
	assert(status.summary.missing == #status.missing, "summary missing mismatch")
end)

test("startup: opts function feeds config=true with auto-detected main", function()
	local dir = new_dir("config-true-auto")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.cfg_true_loaded = (vim.g.cfg_true_loaded or 0) + 1\n")
	write(
		vim.fs.joinpath(dir, "lua/cfgtrue.lua"),
		"return { setup = function(opts) vim.g.cfg_true_setup = { x = opts.x, plugin = vim.g.cfg_true_loaded } end }\n"
	)
	run_child(
		"config-true-auto",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'cfg-true.nvim', opts = function(plugin, base) assert(plugin.name == 'cfg-true.nvim', 'opts plugin name'); base.x = 13; return base end },"):format(
				dir
			),
			"})",
		}, "\n"),
		table.concat({
			"local v = vim.g.cfg_true_setup or {}",
			"assert(v.x == 13, 'opts x ' .. tostring(v.x))",
			"assert(v.plugin == 1, 'setup ran before plugin files: ' .. tostring(v.plugin))",
		}, "\n")
	)
end)

test("startup: explicit module trigger loads root and submodule", function()
	local dir = new_dir("explicit-module")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.explicit_module_loaded = (vim.g.explicit_module_loaded or 0) + 1\n"
	)
	write(vim.fs.joinpath(dir, "lua/explicitmod/init.lua"), "return { value = 'root' }\n")
	write(vim.fs.joinpath(dir, "lua/explicitmod/sub.lua"), "return { value = 'sub' }\n")
	run_child(
		"explicit-module",
		("yap.setup({ { dir = %q, name = 'explicit-module', module = 'explicitmod' } })"):format(dir),
		table.concat({
			"local sub = require('explicitmod.sub')",
			"assert(sub.value == 'sub', 'submodule value ' .. tostring(sub.value))",
			"assert(vim.g.explicit_module_loaded == 1, 'plugin count ' .. tostring(vim.g.explicit_module_loaded))",
			"local root = require('explicitmod')",
			"assert(root.value == 'root', 'root value ' .. tostring(root.value))",
			"assert(vim.g.explicit_module_loaded == 1, 'plugin reloaded')",
		}, "\n")
	)
end)

test("startup: direct build_plan guards unknown/disabled/cond ids and falls back for entry.module", function()
	local mod_dir = new_dir("direct-plan-mod")
	write(
		vim.fs.joinpath(mod_dir, "plugin/plugin.lua"),
		"vim.g.direct_plan_mod_plugin = (vim.g.direct_plan_mod_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(mod_dir, "lua/directplanmod.lua"), "return { value = 'direct' }\n")
	local disabled_dir = new_dir("direct-plan-disabled")
	write(vim.fs.joinpath(disabled_dir, "plugin/plugin.lua"), "vim.g.direct_plan_disabled = true\n")
	local cond_dir = new_dir("direct-plan-cond")
	write(vim.fs.joinpath(cond_dir, "plugin/plugin.lua"), "vim.g.direct_plan_cond = true\n")
	local pack_dir = vim.fs.joinpath(new_dir("pack-direct-plan"), "pack", "yap")
	run_child(
		"direct-plan",
		table.concat({
			"local spec_lib = require('yap.spec')",
			"local plan_lib = require('yap.plan')",
			("local compiled = spec_lib.compile({ { dir = %q, name = 'direct-mod', lazy = true, module = 'directplanmod' }, { dir = %q, name = 'direct-disabled', event = 'User DirectDisabled', enabled = false }, { dir = %q, name = 'direct-cond', event = 'User DirectCond', cond = false } })"):format(
				mod_dir,
				disabled_dir,
				cond_dir
			),
			"-- Simulate direct build_plan callers whose entries lack the precomputed metadata.",
			"for _, entry in pairs(compiled.registry) do",
			"  entry.modules = nil",
			"  entry.local_native_runtime_ok = nil",
			"end",
			"table.insert(compiled.routes.events.User, { pattern = 'DirectUnknown', ids = { 'direct-disabled', 'direct-cond', 'direct-unknown' } })",
			("local enabled_ok, cond_ok = plan_lib.resolve_verdicts(compiled.registry, %q)"):format(pack_dir),
			"enabled_ok['direct-unknown'] = true",
			"cond_ok['direct-unknown'] = true",
			("local plan = plan_lib.build_plan(compiled, { pack_dir = %q, enabled_ok = enabled_ok, cond_ok = cond_ok })"):format(
				pack_dir
			),
			"plan()",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DirectUnknown' })",
			"assert(vim.g.direct_plan_disabled == nil and vim.g.direct_plan_cond == nil, 'disabled/cond/unknown route loaded')",
			"local mod = require('directplanmod')",
			"assert(mod.value == 'direct', 'module fallback value: ' .. tostring(mod and mod.value))",
			"assert(vim.g.direct_plan_mod_plugin == 1, 'fallback module load did not source plugin: ' .. tostring(vim.g.direct_plan_mod_plugin))",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DirectDisabled' })",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DirectCond' })",
			"assert(vim.g.direct_plan_disabled == nil and vim.g.direct_plan_cond == nil, 'disabled/cond event loaded')",
		}, "\n")
	)
end)

test("startup: direct build_plan falls back for precomputed entry/key metadata", function()
	local opts_dir = new_dir("direct-meta-opts")
	write(
		vim.fs.joinpath(opts_dir, "plugin/plugin.lua"),
		"vim.g.direct_meta_opts_plugin = (vim.g.direct_meta_opts_plugin or 0) + 1\n"
	)
	local keys_dir = new_dir("direct-meta-keys")
	write(
		vim.fs.joinpath(keys_dir, "plugin/plugin.lua"),
		"vim.g.direct_meta_keys_plugin = (vim.g.direct_meta_keys_plugin or 0) + 1\n"
	)
	local pack_dir = vim.fs.joinpath(new_dir("pack-direct-meta"), "pack", "yap")
	run_child(
		"direct-meta",
		table.concat({
			"local spec_lib = require('yap.spec')",
			"local plan_lib = require('yap.plan')",
			("local compiled = spec_lib.compile({ { dir = %q, name = 'direct-meta-opts', lazy = true, event = 'User DirectMetaOpts', opts = function(plugin, base) base.via = 'fn'; base.name = plugin.name; return base end, config = function(plugin, opts) vim.g.direct_meta_opts = opts.via .. ':' .. opts.name .. ':' .. tostring(plugin.lazy) end }, { dir = %q, name = 'direct-meta-static', lazy = true, keys = { { '<F7>', rhs = '' }, { '<F8>', rhs = '<Nop>' } } }, { dir = %q, name = 'direct-meta-declared', lazy = true, keys = { { '<F10>', rhs = '<cmd>let g:direct_meta_rhs = 1<cr>', desc = 'direct', silent = true, nowait = true } } } })"):format(
				opts_dir,
				keys_dir,
				keys_dir
			),
			"-- Simulate direct build_plan callers whose entries lack annotate()/compile() metadata.",
			"for _, entry in pairs(compiled.registry) do",
			"  entry.view_lazy = nil",
			"  entry.needs_manifest_main = nil",
			"  entry.opts_is_function = nil",
			"  entry.opts_is_table = nil",
			"  entry.modules = nil",
			"  entry.local_native_runtime_ok = nil",
			"end",
			("local enabled_ok, cond_ok = plan_lib.resolve_verdicts(compiled.registry, %q)"):format(pack_dir),
			("local plan = plan_lib.build_plan(compiled, { pack_dir = %q, enabled_ok = enabled_ok, cond_ok = cond_ok })"):format(
				pack_dir
			),
			"plan()",
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F7>', 'n') ~= '' and vim.fn.maparg('<F8>', 'n') ~= '', 'static key maps missing')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F7>', true, false, true), 'mx', false)",
			"assert(vim.g.direct_meta_keys_plugin == nil, 'static nop loaded the direct plugin')",
			"local declared = vim.fn.maparg('<F10>', 'n', false, true)",
			"assert(",
			"  declared and declared.desc == 'direct' and declared.silent == 1 and declared.nowait == 1,",
			"  'declared key opts lost: ' .. vim.inspect(declared)",
			")",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DirectMetaOpts' })",
			"assert(vim.g.direct_meta_opts_plugin == 1, 'direct opts plugin did not load')",
			"assert(",
			"  vim.g.direct_meta_opts == 'fn:direct-meta-opts:true',",
			"  'opts/lazy fallback failed: ' .. tostring(vim.g.direct_meta_opts)",
			")",
		}, "\n")
	)
end)

test("startup: static nop and false key entries do not load the plugin", function()
	local dir = new_dir("keys-static")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.keys_static_loaded = (vim.g.keys_static_loaded or 0) + 1\n")
	run_child(
		"keys-static",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-static', keys = {"):format(dir),
			"  { '<F7>', '' },",
			"  { '<F8>', false },",
			"} } })",
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F7>', 'n') ~= '', 'static nop mapping missing')",
			"assert(vim.fn.maparg('<F8>', 'n') == '', 'false key entry installed a map')",
			"local static_map = vim.fn.maparg('<F7>', 'n', false, true)",
			"assert(static_map.desc == 'yap: load on key', 'static nop desc ' .. tostring(static_map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F7>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_static_loaded == nil, 'static nop loaded the plugin')",
			"vim.api.nvim_set_keymap('n', '<F7>', '', { noremap = true })",
			("yap.reload({ { dir = %q, name = 'keys-static' } })"):format(dir),
			"assert(vim.fn.maparg('<F7>', 'n') ~= '', 'reload deleted a user map matching static nop')",
		}, "\n")
	)
end)

test("dispatch: clear ignores nil desc and keys ignores false rhs", function()
	local dispatch = require("yap.internal.dispatch")
	vim.api.nvim_set_keymap("n", "<F10>", "", { noremap = true })
	local removed = dispatch.clear({ { mode = "n", lhs = "<F10>" } })
	assert(removed == 0, "clear matched a nil-desc user map")
	assert(vim.fn.maparg("<F10>", "n") ~= "", "clear deleted a nil-desc user map")
	pcall(vim.keymap.del, "n", "<F10>")
	local ok, err = pcall(dispatch.keys, function()
		return false
	end, "n", "<F11>", {}, false)
	assert(ok, "dispatch.keys(false) errored: " .. tostring(err))
end)

test("startup: deferred key replay preserves count, register and operator", function()
	local normal_dir = new_dir("deferred-key-normal")
	write(
		vim.fs.joinpath(normal_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.deferred_key_plugin = (vim.g.deferred_key_plugin or 0) + 1",
			"vim.keymap.set('n', '<F9>', function() vim.g.deferred_key_count = vim.v.count; vim.g.deferred_key_reg = vim.v.register end)",
		}, "\n")
	)
	local operator_dir = new_dir("deferred-key-operator")
	write(
		vim.fs.joinpath(operator_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.deferred_key_op_plugin = (vim.g.deferred_key_op_plugin or 0) + 1",
			"vim.keymap.set('o', 'gc', 'iw')",
		}, "\n")
	)
	local immediate_dir = new_dir("immediate-key-operator")
	write(
		vim.fs.joinpath(immediate_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.immediate_key_op_plugin = (vim.g.immediate_key_op_plugin or 0) + 1",
			"vim.keymap.set('o', 'gx', 'iw')",
		}, "\n")
	)
	run_child(
		"deferred-key-state",
		table.concat({
			("yap.setup({ { dir = %q, name = 'deferred-key-normal', keys = { '<F9>' } },"):format(normal_dir),
			("  { dir = %q, name = 'deferred-key-operator', keys = { { 'gc', mode = 'o' } } },"):format(operator_dir),
			("  { dir = %q, name = 'immediate-key-operator', keys = { { 'gx', mode = 'o' } } } } )"):format(immediate_dir),
			"vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'hello world' })",
			"vim.api.nvim_win_set_cursor(0, { 1, 0 })",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('\"a3<F9>', true, false, true), 'mx', false)",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('dgc', true, false, true), 'mx', false)",
		}, "\n"),
		table.concat({
			"assert(vim.g.deferred_key_count == 3 and vim.g.deferred_key_reg == 'a', 'deferred count/register: ' .. tostring(vim.g.deferred_key_count) .. '/' .. tostring(vim.g.deferred_key_reg))",
			"assert(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { ' world' }), 'deferred operator: ' .. vim.inspect(vim.api.nvim_buf_get_lines(0, 0, -1, false)))",
			"vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'alpha beta' })",
			"vim.api.nvim_win_set_cursor(0, { 1, 0 })",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('dgx', true, false, true), 'mx', false)",
			"assert(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { ' beta' }), 'immediate operator: ' .. vim.inspect(vim.api.nvim_buf_get_lines(0, 0, -1, false)))",
		}, "\n")
	)
end)

test("startup: shared key triggers load all plugins once and mode variants detach", function()
	local a = new_dir("keys-shared-a")
	local b = new_dir("keys-shared-b")
	write(vim.fs.joinpath(a, "plugin/plugin.lua"), "vim.g.keys_shared_a = (vim.g.keys_shared_a or 0) + 1\n")
	write(vim.fs.joinpath(b, "plugin/plugin.lua"), "vim.g.keys_shared_b = (vim.g.keys_shared_b or 0) + 1\n")
	run_child(
		"keys-shared",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-shared-a', keys = { '<F5>', { '<F6>', mode = { 'n', 'v' } } } },"):format(
				a
			),
			("  { dir = %q, name = 'keys-shared-b', keys = { '<F5>' } } })"):format(b),
		}, "\n"),
		table.concat({
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_shared_a == 1 and vim.g.keys_shared_b == 1, 'shared key did not load both')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_shared_a == 1 and vim.g.keys_shared_b == 1, 'shared key reloaded plugins')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_shared_a == 1, 'mode key reloaded plugin')",
			"assert(vim.fn.maparg('<F6>', 'n') == '' and vim.fn.maparg('<F6>', 'v') == '', 'mode variants stayed mapped')",
		}, "\n")
	)
end)

test("startup: command stub completion loads and replays args, bang and range", function()
	local dir = new_dir("cmd-replay")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cmd_replay_loaded = (vim.g.cmd_replay_loaded or 0) + 1",
			"vim.api.nvim_create_user_command('YapReplayArgs', function(c)",
			"  vim.g.cmd_replay_args = { args = c.args, bang = c.bang, range = c.range, line1 = c.line1, line2 = c.line2, mods = c.mods }",
			"end, { nargs = '*', bang = true, range = true, force = true })",
			"vim.api.nvim_create_user_command('YapReplayComplete', function() end, {",
			"  nargs = '*',",
			"  force = true,",
			"  complete = function() return { 'alpha', 'beta' } end,",
			"})",
		}, "\n")
	)
	run_child(
		"cmd-replay",
		("yap.setup({ { dir = %q, name = 'cmd-replay', cmd = { 'YapReplayArgs', 'YapReplayComplete' } } })"):format(dir),
		table.concat({
			"vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'one', 'two', 'three' })",
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapReplayArgs') == 2, 'command stub missing')",
			'vim.cmd([[silent 1,2YapReplayArgs! foo "bar baz"]])',
			"assert(vim.g.cmd_replay_loaded == 1, 'command did not load plugin')",
			"local a = vim.g.cmd_replay_args or {}",
			"assert(a.args == 'foo \"bar baz\"', 'args: ' .. vim.inspect(a.args))",
			"assert(a.bang == true and a.range == 2 and a.line1 == 1 and a.line2 == 2, 'range/bang: ' .. vim.inspect(a))",
			"assert(a.mods == 'silent', 'mods: ' .. tostring(a.mods))",
		}, "\n")
	)
	run_child(
		"cmd-complete",
		("yap.setup({ { dir = %q, name = 'cmd-complete', cmd = 'YapReplayComplete' } })"):format(dir),
		table.concat({
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"local comp = vim.fn.getcompletion('YapReplayComplete al', 'cmdline')",
			"assert(vim.g.cmd_replay_loaded == 1, 'completion did not load plugin')",
			"assert(vim.tbl_contains(comp, 'alpha'), 'completion missing alpha: ' .. vim.inspect(comp))",
		}, "\n")
	)
end)

test("startup: reload replaces triggers and keeps loaded plugins loaded", function()
	local dir = new_dir("reload-triggers")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.reload_trigger_loaded = (vim.g.reload_trigger_loaded or 0) + 1",
			"vim.api.nvim_create_user_command('YapReloadNew', function() vim.g.reload_trigger_ran = true end, { force = true })",
		}, "\n")
	)
	run_child(
		"reload-triggers",
		table.concat({
			("yap.setup({ { dir = %q, name = 'reload-triggers', cmd = 'YapReloadOld', keys = { '<F5>' } } })"):format(dir),
			("yap.reload({ { dir = %q, name = 'reload-triggers', cmd = 'YapReloadNew', keys = { '<F6>' } } })"):format(dir),
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F5>', 'n') == '', 'old key trigger survived reload')",
			"assert(vim.fn.maparg('<F6>', 'n') ~= '', 'new key trigger missing after reload')",
			"assert(not pcall(vim.cmd, 'YapReloadOld'), 'old command route survived reload')",
			"assert(vim.g.reload_trigger_loaded == nil, 'old command loaded plugin')",
			"vim.cmd('YapReloadNew')",
			"assert(vim.g.reload_trigger_loaded == 1, 'new command did not load plugin')",
			"assert(vim.g.reload_trigger_ran == true, 'new command did not run')",
		}, "\n")
	)
end)

test("startup: failed setup/reload rolls back triggers, preloads, loader state and options", function()
	local old_dir = new_dir("rollback-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_old_plugin = (vim.g.rollback_old_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackOldCmd', function()",
			"  vim.g.rollback_old_cmd = (vim.g.rollback_old_cmd or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(old_dir, "lua/rollbackoldmod.lua"), "return { value = 'old' }\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-rollback-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-rollback-new"), "pack", "yap")
	run_child(
		"rollback-reload",
		table.concat({
			("yap.setup({ { dir = %q, name = 'rollback-old', cmd = 'YapRollbackOldCmd', keys = { '<F5>' }, event = 'User YapRollbackOldEvent', module = 'rollbackoldmod', config = function() vim.g.rollback_old_config = (vim.g.rollback_old_config or 0) + 1 end } }, { pack_dir = %q })"):format(
				old_dir,
				old_pack
			),
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapRollbackOldCmd') == 2, 'old command stub missing before reload')",
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap missing before reload')",
			"assert(package.preload.rollbackoldmod ~= nil, 'old preload missing before reload')",
			"local old_compiled = yap.get_compiled()",
			"local old_packpath = vim.o.packpath",
			"local old_rtp = vim.o.runtimepath",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-new', module = 'rollbacknewmod', event = 'User YapRollbackNewEvent', keys = { { '<F6>', rhs = '<Nop>', replace_keycodes = true } } },"):format(
				old_dir
			),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok, 'late plan failure accepted')",
			"assert(tostring(err):find('load plan', 1, true), tostring(err))",
			"assert(vim.o.packpath == old_packpath, 'failed reload changed packpath')",
			"assert(vim.o.runtimepath == old_rtp, 'failed reload changed runtimepath')",
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap lost on failed reload')",
			"assert(vim.fn.maparg('<F6>', 'n') == '', 'new keymap leaked after failed reload')",
			"assert(package.preload.rollbackoldmod ~= nil, 'old module preload lost on failed reload')",
			"assert(package.preload.rollbacknewmod == nil, 'new module preload leaked after failed reload')",
			"assert(vim.fn.exists(':YapRollbackOldCmd') == 2, 'old command stub lost on failed reload')",
			"assert(yap.get_compiled() == old_compiled, 'last plan replaced on failed reload')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapRollbackOldEvent' })",
			"assert(vim.g.rollback_old_plugin == 1, 'old event trigger lost: ' .. tostring(vim.g.rollback_old_plugin))",
			"assert(vim.g.rollback_old_config == 1, 'old config did not run: ' .. tostring(vim.g.rollback_old_config))",
			"vim.cmd('YapRollbackOldCmd')",
			"assert(vim.g.rollback_old_cmd == 1, 'old command route lost: ' .. tostring(vim.g.rollback_old_cmd))",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapRollbackNewEvent' })",
			"assert(vim.g.rollback_old_plugin == 1, 'new event trigger leaked')",
			"local packpath_before_compile = vim.o.packpath",
			"local rtp_before_compile = vim.o.runtimepath",
			"local ok_compile, err_compile = pcall(yap.setup, { { 'author/bad', event = 'User Bad' .. string.char(0) .. 'Event' } }, { pack_dir = new_pack })",
			"assert(not ok_compile and tostring(err_compile):find('control', 1, true), tostring(err_compile))",
			"assert(vim.o.packpath == packpath_before_compile, 'compile failure changed packpath')",
			"assert(vim.o.runtimepath == rtp_before_compile, 'compile failure changed runtimepath')",
			"assert(yap.get_compiled() == old_compiled, 'compile failure replaced last plan')",
		}, "\n")
	)
end)

test("startup: failed setup restores pre-existing callback, empty, <Nop> and buffer keymaps", function()
	local dir = new_dir("rollback-user-maps")
	local pack = vim.fs.joinpath(new_dir("pack-rollback-user-maps"), "pack", "yap")
	run_child(
		"rollback-user-maps",
		"",
		table.concat({
			"local buf = vim.api.nvim_get_current_buf()",
			"vim.keymap.set('n', '<F5>', function() vim.g.user_cb = (vim.g.user_cb or 0) + 1 end, { desc = 'user cb', silent = true })",
			"vim.api.nvim_set_keymap('n', '<F6>', '', { noremap = true, silent = true, desc = 'user empty' })",
			"vim.api.nvim_set_keymap('n', '<F7>', '<Nop>', { noremap = true, desc = 'user nop' })",
			"vim.keymap.set('n', '<F8>', function() vim.g.user_buf_cb = true end, { buffer = buf, desc = 'user buf cb' })",
			"local before5 = vim.fn.maparg('<F5>', 'n', false, true)",
			"local before6 = vim.fn.maparg('<F6>', 'n', false, true)",
			"local before7 = vim.fn.maparg('<F7>', 'n', false, true)",
			"local before8",
			"for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do",
			"  if km.lhs == '<F8>' then before8 = km end",
			"end",
			"assert(before5.callback and before6.rhs == '' and before7.rhs == '<Nop>' and before8 and before8.callback, 'fixture maps missing')",
			("local ok, err = pcall(yap.setup, { { dir = %q, name = 'rollback-user-maps', keys = { '<F5>', '<F6>', '<F7>', '<F8>', { '<F9>', rhs = '<Nop>', replace_keycodes = true } } } }, { pack_dir = %q })"):format(
				dir,
				pack
			),
			"assert(not ok, 'late plan failure accepted')",
			"assert(tostring(err):find('load plan', 1, true), tostring(err))",
			"assert(yap.get_compiled() == nil, 'failed initial setup installed last plan')",
			"local after5 = vim.fn.maparg('<F5>', 'n', false, true)",
			"local after6 = vim.fn.maparg('<F6>', 'n', false, true)",
			"local after7 = vim.fn.maparg('<F7>', 'n', false, true)",
			"assert(after5.callback == before5.callback and after5.desc == 'user cb' and after5.silent == 1, 'callback map not restored: ' .. vim.inspect(after5))",
			"assert(after6.rhs == '' and after6.desc == 'user empty' and after6.silent == 1, 'empty rhs map not restored: ' .. vim.inspect(after6))",
			"assert(after7.rhs == '<Nop>' and after7.desc == 'user nop', '<Nop> map not restored: ' .. vim.inspect(after7))",
			"local after8",
			"for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do",
			"  if km.lhs == '<F8>' then after8 = km end",
			"end",
			"assert(after8 and after8.callback == before8.callback and after8.desc == 'user buf cb', 'buffer map not restored: ' .. vim.inspect(after8))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, true, true), 'x', false)",
			"assert(vim.g.user_cb == 1, 'restored callback map did not run: ' .. tostring(vim.g.user_cb))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F8>', true, true, true), 'x', false)",
			"assert(vim.g.user_buf_cb == true, 'restored buffer callback map did not run')",
		}, "\n")
	)
end)

test("startup: failed initial setup leaves no trigger groups or keymaps", function()
	local dir = new_dir("rollback-initial")
	local pack = vim.fs.joinpath(new_dir("pack-rollback-initial"), "pack", "yap")
	run_child(
		"rollback-initial",
		"",
		table.concat({
			"local old_packpath = vim.o.packpath",
			"local old_rtp = vim.o.runtimepath",
			("local ok, err = pcall(yap.setup, { { dir = %q, name = 'rollback-initial', keys = { { '<F6>', rhs = '<Nop>', replace_keycodes = true } } } }, { pack_dir = %q })"):format(
				dir,
				pack
			),
			"assert(not ok, 'late plan failure accepted')",
			"assert(tostring(err):find('load plan', 1, true), tostring(err))",
			"assert(yap.get_compiled() == nil, 'failed initial setup installed last plan')",
			"assert(vim.o.packpath == old_packpath, 'failed initial setup changed packpath')",
			"assert(vim.o.runtimepath == old_rtp, 'failed initial setup changed runtimepath')",
			"assert(vim.fn.maparg('<F6>', 'n') == '', 'failed initial setup leaked keymap')",
			"for _, autocmd in ipairs(vim.api.nvim_get_autocmds({})) do",
			"  assert(not (autocmd.group_name or ''):match('^yap_'), 'failed initial setup leaked augroup: ' .. tostring(autocmd.group_name))",
			"end",
		}, "\n")
	)
end)

test("startup: failed reload after module/key application rolls back partial plan", function()
	local old_dir = new_dir("rollback-late-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		"vim.g.rollback_late_old_plugin = (vim.g.rollback_late_old_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_dir, "lua/rollbacklatemod.lua"), "return { value = 'old' }\n")
	local bad_dir = new_dir("rollback-late-bad")
	write(vim.fs.joinpath(bad_dir, "plugin/plugin.lua"), "error('rollback late plugin boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-rollback-late-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-rollback-late-new"), "pack", "yap")
	run_child(
		"rollback-late",
		("yap.setup({ { dir = %q, name = 'rollback-late-old', cmd = 'YapRollbackLateOld', keys = { '<F5>' }, event = 'User YapRollbackLateOld', module = 'rollbacklatemod' } }, { pack_dir = %q })"):format(
			old_dir,
			old_pack
		),
		table.concat({
			"local old_compiled = yap.get_compiled()",
			"local old_packpath = vim.o.packpath",
			"local old_rtp = vim.o.runtimepath",
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-late-bad', ft = 'lua', module = 'rollbacklatemod', keys = { '<F7>' } },"):format(
				bad_dir
			),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('rollback late plugin boom', 1, true), tostring(err))",
			"assert(vim.o.packpath == old_packpath, 'late failure changed packpath')",
			"assert(vim.o.runtimepath == old_rtp, 'late failure changed runtimepath')",
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap lost after late failure')",
			"assert(vim.fn.maparg('<F7>', 'n') == '', 'new keymap leaked after late failure')",
			"assert(package.preload.rollbacklatemod ~= nil, 'old module preload lost after late failure')",
			"assert(yap.get_compiled() == old_compiled, 'last plan replaced after late failure')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapRollbackLateOld' })",
			"assert(vim.g.rollback_late_old_plugin == 1, 'old event lost after late failure')",
		}, "\n")
	)
end)

test("startup: successful reload clears old command stubs and installs new ones", function()
	local dir = new_dir("reload-stub")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.reload_stub_plugin = true\n")
	run_child(
		"reload-stub",
		("yap.setup({ { dir = %q, name = 'reload-stub', cmd = 'YapReloadStubOld' } })"):format(dir),
		table.concat({
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapReloadStubOld') == 2, 'old stub not installed')",
			("yap.reload({ { dir = %q, name = 'reload-stub', cmd = 'YapReloadStubNew' } })"):format(dir),
			"assert(vim.fn.exists(':YapReloadStubOld') == 0, 'old stub survived reload')",
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapReloadStubNew') == 2, 'new stub not installed')",
			"assert(vim.fn.exists(':YapReloadStubOld') == 0, 'old stub returned after reload')",
		}, "\n")
	)
end)

test("startup: failed plan rolls back command stubs replaced during init", function()
	local old_dir = new_dir("rollback-stub-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_stub_old_loaded = (vim.g.rollback_stub_old_loaded or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackStubOld', function() vim.g.rollback_stub_old_cmd = true end, { force = true })",
		}, "\n")
	)
	local new_dir_path = new_dir("rollback-stub-new")
	write(
		vim.fs.joinpath(new_dir_path, "plugin/plugin.lua"),
		"vim.g.rollback_stub_new_loaded = (vim.g.rollback_stub_new_loaded or 0) + 1\n"
	)
	local bad_dir = new_dir("rollback-stub-bad")
	write(vim.fs.joinpath(bad_dir, "plugin/plugin.lua"), "error('stub reload boom')\n")
	run_child(
		"rollback-stub-reload",
		table.concat({
			("yap.setup({ { dir = %q, name = 'rollback-stub-old', cmd = 'YapRollbackStubOld' } })"):format(old_dir),
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapRollbackStubOld') == 2, 'old stub missing before reload')",
		}, "\n"),
		table.concat({
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-stub-new', cmd = { 'YapRollbackStubOld', 'YapRollbackStubNew' }, init = function() vim.api.nvim_exec_autocmds('CmdlineEnter', {}) end },"):format(
				new_dir_path
			),
			("  { dir = %q, name = 'rollback-stub-bad', ft = 'lua' },"):format(bad_dir),
			"})",
			"assert(not ok and tostring(err):find('stub reload boom', 1, true), tostring(err))",
			"assert(vim.fn.exists(':YapRollbackStubOld') == 2, 'old stub lost after failed reload')",
			"assert(vim.fn.exists(':YapRollbackStubNew') == 0, 'new stub leaked after failed reload')",
			"vim.cmd('YapRollbackStubOld')",
			"assert(vim.g.rollback_stub_old_loaded == 1, 'old stub callback lost: ' .. tostring(vim.g.rollback_stub_old_loaded))",
			"assert(vim.g.rollback_stub_old_cmd == true, 'old command did not replay after rollback')",
			"assert(vim.g.rollback_stub_new_loaded == nil, 'new stub callback leaked: ' .. tostring(vim.g.rollback_stub_new_loaded))",
		}, "\n")
	)

	local init_new = new_dir("rollback-stub-init-new")
	local bad_ft = new_dir("rollback-stub-init-bad")
	write(vim.fs.joinpath(bad_ft, "ftdetect/bad.lua"), "error('stub init boom')\n")
	run_child(
		"rollback-stub-initial",
		"",
		table.concat({
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-stub-init-new', cmd = 'YapRollbackStubInitNew', init = function() vim.api.nvim_exec_autocmds('CmdlineEnter', {}) end },"):format(
				init_new
			),
			("  { dir = %q, name = 'rollback-stub-init-bad', ft = 'lua' },"):format(bad_ft),
			"})",
			"assert(not ok and tostring(err):find('stub init boom', 1, true), tostring(err))",
			"assert(vim.fn.exists(':YapRollbackStubInitNew') == 0, 'failed initial setup leaked new stub')",
			"assert(yap.get_compiled() == nil, 'failed initial setup installed plan')",
		}, "\n")
	)
end)

test("startup: failed setup rollback preserves user runtimepath and packpath edits", function()
	local initial_pack = vim.fs.joinpath(new_dir("pack-opt-initial"), "pack", "yap")
	local user_rtp = new_dir("opt-user-rtp-initial")
	local user_pack = new_dir("opt-user-pack-initial")
	local hook_dir = new_dir("opt-init-hook")
	local bad_ft = new_dir("opt-bad-ft")
	write(vim.fs.joinpath(bad_ft, "ftdetect/bad.lua"), "error('option rollback boom')\n")
	run_child(
		"rollback-option-initial",
		table.concat({
			"local old_rtp = vim.o.runtimepath",
			"local old_pack = vim.o.packpath",
			("local user_rtp = %q"):format(user_rtp),
			("local user_pack = %q"):format(user_pack),
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'opt-init-hook', init = function() vim.o.runtimepath = user_rtp .. ',' .. vim.o.runtimepath; vim.o.packpath = user_pack .. ',' .. vim.o.packpath end, ft = 'lua' },"):format(
				hook_dir
			),
			("  { dir = %q, name = 'opt-bad-ft', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(initial_pack),
			"assert(not ok and tostring(err):find('option rollback boom', 1, true), tostring(err))",
			"assert(vim.o.runtimepath == user_rtp .. ',' .. old_rtp, 'rtp rollback erased user edit: ' .. vim.o.runtimepath)",
			"assert(vim.o.packpath == user_pack .. ',' .. old_pack, 'packpath rollback erased user edit: ' .. vim.o.packpath)",
			"assert(yap.get_compiled() == nil, 'failed initial setup installed plan')",
		}, "\n"),
		"assert(yap.get_compiled() == nil, 'failed initial setup installed plan after startup')"
	)

	local old_dir = new_dir("opt-old")
	write(vim.fs.joinpath(old_dir, "plugin/plugin.lua"), "vim.g.opt_old_plugin = (vim.g.opt_old_plugin or 0) + 1\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-opt-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-opt-new"), "pack", "yap")
	local user_rtp_reload = new_dir("opt-user-rtp-reload")
	local user_pack_reload = new_dir("opt-user-pack-reload")
	local hook_reload = new_dir("opt-hook-reload")
	local new_bad = new_dir("opt-reload-bad")
	write(vim.fs.joinpath(new_bad, "plugin/plugin.lua"), "error('option reload boom')\n")
	run_child(
		"rollback-option-reload",
		("yap.setup({ { dir = %q, name = 'opt-old' } }, { pack_dir = %q })"):format(old_dir, old_pack),
		table.concat({
			"local old_rtp = vim.o.runtimepath",
			"local old_pack = vim.o.packpath",
			("assert(old_rtp:find(%q, 1, true), 'old plugin dir missing from rtp: ' .. old_rtp)"):format(old_dir),
			("local user_rtp = %q"):format(user_rtp_reload),
			("local user_pack = %q"):format(user_pack_reload),
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'opt-hook-reload', init = function() vim.o.runtimepath = user_rtp .. ',' .. vim.o.runtimepath; vim.o.packpath = user_pack .. ',' .. vim.o.packpath end },"):format(
				hook_reload
			),
			("  { dir = %q, name = 'opt-new-bad', ft = 'lua' },"):format(new_bad),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('option reload boom', 1, true), tostring(err))",
			"assert(vim.o.runtimepath == user_rtp .. ',' .. old_rtp, 'reload rtp rollback wrong: ' .. vim.o.runtimepath)",
			"assert(vim.o.packpath == user_pack .. ',' .. old_pack, 'reload packpath rollback wrong: ' .. vim.o.packpath)",
			("assert(not vim.o.runtimepath:find(%q, 1, true), 'new bad dir leaked on rtp')"):format(new_bad),
		}, "\n")
	)
end)

test("startup: failed reload preserves loaded plugins and failed/missing loader state", function()
	local loaded_dir = new_dir("rollback-loader-loaded")
	write(
		vim.fs.joinpath(loaded_dir, "plugin/plugin.lua"),
		"vim.g.rollback_loaded_plugin = (vim.g.rollback_loaded_plugin or 0) + 1\n"
	)
	local failed_dir = new_dir("rollback-loader-failed")
	write(
		vim.fs.joinpath(failed_dir, "plugin/plugin.lua"),
		"vim.g.rollback_failed_attempts = (vim.g.rollback_failed_attempts or 0) + 1\n"
	)
	local missing_dir = vim.fs.joinpath(new_dir("rollback-loader-missing"), "gone")
	local bad_ft = new_dir("rollback-loader-bad")
	write(vim.fs.joinpath(bad_ft, "plugin/plugin.lua"), "error('loader reload boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-loader-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-loader-new"), "pack", "yap")
	run_child(
		"rollback-loader",
		table.concat({
			"vim.notify = function() end",
			"yap.setup({",
			("  { dir = %q, name = 'rollback-loaded', config = function() vim.g.rollback_loaded_config = (vim.g.rollback_loaded_config or 0) + 1 end },"):format(
				loaded_dir
			),
			("  { dir = %q, name = 'rollback-failed', event = 'User YapRollbackFailed', module = 'missing_rollback_module' },"):format(
				failed_dir
			),
			("  { dir = %q, name = 'rollback-missing', event = 'User YapRollbackMissing' },"):format(missing_dir),
			("}, { pack_dir = %q })"):format(old_pack),
		}, "\n"),
		table.concat({
			"assert(vim.g.rollback_loaded_plugin == 1, 'old loaded plugin count: ' .. tostring(vim.g.rollback_loaded_plugin))",
			"assert(vim.g.rollback_loaded_config == 1, 'old loaded config count: ' .. tostring(vim.g.rollback_loaded_config))",
			"pcall(vim.api.nvim_exec_autocmds, 'User', { pattern = 'YapRollbackFailed' })",
			"pcall(vim.api.nvim_exec_autocmds, 'User', { pattern = 'YapRollbackMissing' })",
			"local loader = require('yap.plan').shared_loader()",
			"assert(loader.by_id['rollback-failed'].failed == true, 'failed fixture missing')",
			"assert(loader.by_id['rollback-missing'].failed == true, 'missing fixture missing')",
			"assert(vim.g.rollback_failed_attempts == 1, 'failed fixture attempt count: ' .. tostring(vim.g.rollback_failed_attempts))",
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-loaded', config = function() vim.g.rollback_loaded_config = (vim.g.rollback_loaded_config or 0) + 1 end },"):format(
				loaded_dir
			),
			("  { dir = %q, name = 'rollback-failed', event = 'User YapRollbackFailed', module = 'missing_rollback_module' },"):format(
				failed_dir
			),
			("  { dir = %q, name = 'rollback-missing', event = 'User YapRollbackMissing' },"):format(missing_dir),
			("  { dir = %q, name = 'rollback-bad', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('loader reload boom', 1, true), tostring(err))",
			"assert(vim.g.rollback_loaded_plugin == 1, 'failed reload re-sourced loaded plugin: ' .. tostring(vim.g.rollback_loaded_plugin))",
			"assert(vim.g.rollback_loaded_config == 1, 'failed reload reconfigured loaded plugin: ' .. tostring(vim.g.rollback_loaded_config))",
			"assert(vim.g.rollback_failed_attempts == 1, 'failed reload retried failed plugin: ' .. tostring(vim.g.rollback_failed_attempts))",
			"local after = require('yap.plan').shared_loader()",
			"assert(after.by_id['rollback-failed'].failed == true and after.by_id['rollback-failed'].processed == true, 'failed recovery state lost')",
			"assert(after.by_id['rollback-missing'].failed == true and after.by_id['rollback-missing'].processed == true, 'missing recovery state lost')",
		}, "\n")
	)
end)

test("startup: failed reload restores pending startup load records and runtimepath", function()
	local old_dir = new_dir("rollback-pending-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_pending_plugin = (vim.g.rollback_pending_plugin or 0) + 1",
			"local group = vim.api.nvim_create_augroup('YapRollbackPendingFT', { clear = true })",
			"vim.api.nvim_create_autocmd('FileType', { group = group, pattern = 'lua', callback = function()",
			"  vim.g.rollback_pending_ft_replay = (vim.g.rollback_pending_ft_replay or 0) + 1",
			"end })",
		}, "\n")
	)
	write(
		vim.fs.joinpath(old_dir, "after/plugin/plugin.lua"),
		"vim.g.rollback_pending_after = (vim.g.rollback_pending_after or 0) + 1\n"
	)
	local bad_ft = new_dir("rollback-pending-bad")
	write(vim.fs.joinpath(bad_ft, "ftdetect/bad.lua"), "error('pending rollback boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-pending-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-pending-new"), "pack", "yap")
	run_child(
		"rollback-pending",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'rollback-pending', ft = 'lua', config = function() vim.g.rollback_pending_config = (vim.g.rollback_pending_config or 0) + 1 end },"):format(
				old_dir
			),
			("}, { pack_dir = %q })"):format(old_pack),
			"vim.bo.filetype = 'lua'",
			"local before = require('yap.plan').shared_loader()",
			"assert(before.by_id['rollback-pending'] and before.by_id['rollback-pending'].pending, 'fixture pending record missing')",
			"assert(not before.by_id['rollback-pending'].pending.hooks_ran, 'fixture pending hooks already ran')",
			("assert(vim.o.runtimepath:find(%q, 1, true), 'fixture old rtp missing')"):format(old_dir),
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-pending-bad', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('pending rollback boom', 1, true), tostring(err))",
			"local after = require('yap.plan').shared_loader()",
			"assert(after.by_id['rollback-pending'] and after.by_id['rollback-pending'].pending, 'failed reload lost pending record')",
			"assert(not after.by_id['rollback-pending'].pending.hooks_ran, 'failed reload ran pending hooks')",
			"local in_order = false",
			"for _, id in ipairs(after.pending_order) do if id == 'rollback-pending' then in_order = true end end",
			"assert(in_order, 'failed reload lost pending_order entry')",
			("assert(vim.o.runtimepath:find(%q, 1, true), 'failed reload removed old pending rtp')"):format(old_dir),
			"assert(yap.get_compiled() ~= nil, 'failed reload lost compiled plan')",
		}, "\n"),
		table.concat({
			"assert(vim.g.rollback_pending_plugin == 1, 'pending plugin count: ' .. tostring(vim.g.rollback_pending_plugin))",
			"assert(vim.g.rollback_pending_after == 1, 'pending after count: ' .. tostring(vim.g.rollback_pending_after))",
			"assert(vim.g.rollback_pending_config == 1, 'pending config count: ' .. tostring(vim.g.rollback_pending_config))",
			"assert(vim.g.rollback_pending_ft_replay == 1, 'pending replay lost: ' .. tostring(vim.g.rollback_pending_ft_replay))",
		}, "\n")
	)
end)

test("startup: failed reload removes deferred command proxies without disturbing old plan proxies", function()
	local old_dir = new_dir("rollback-proxy-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_proxy_old_plugin = (vim.g.rollback_proxy_old_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackProxyOldCmd', function()",
			"  vim.g.rollback_proxy_old_cmd = (vim.g.rollback_proxy_old_cmd or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(old_dir, "lua/rollbackproxyoldmod.lua"), "return { value = 'old' }\n")
	local old_trigger_dir = new_dir("rollback-proxy-old-trigger")
	write(
		vim.fs.joinpath(old_trigger_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_proxy_old_trigger_plugin = (vim.g.rollback_proxy_old_trigger_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackProxyOldTriggerCmd', function()",
			"  vim.g.rollback_proxy_old_trigger_cmd = (vim.g.rollback_proxy_old_trigger_cmd or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(old_trigger_dir, "lua/rollbackproxyoldtriggermod.lua"), "return { value = 'old-trigger' }\n")
	local new_dir_path = new_dir("rollback-proxy-new")
	write(
		vim.fs.joinpath(new_dir_path, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_proxy_new_plugin = (vim.g.rollback_proxy_new_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackProxyNewCmd', function() vim.g.rollback_proxy_new_cmd = true end, { force = true })",
			"vim.api.nvim_create_user_command('YapRollbackProxyNewLoose', function() vim.g.rollback_proxy_new_loose = true end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(new_dir_path, "lua/rollbackproxynewmod.lua"), "return { value = 'new' }\n")
	local bad_dir = new_dir("rollback-proxy-bad")
	write(vim.fs.joinpath(bad_dir, "ftdetect/bad.lua"), "error('proxy rollback boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-proxy-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-proxy-new"), "pack", "yap")
	run_child(
		"rollback-proxy",
		table.concat({
			("yap.setup({ { dir = %q, name = 'rollback-proxy-old', cmd = 'YapRollbackProxyOldCmd', module = 'rollbackproxyoldmod', config = function() vim.g.rollback_proxy_old_config = (vim.g.rollback_proxy_old_config or 0) + 1 end }, { dir = %q, name = 'rollback-proxy-old-trigger', event = 'User YapRollbackProxyOldEvent', keys = { '<F5>' }, module = 'rollbackproxyoldtriggermod', config = function() vim.g.rollback_proxy_old_trigger_config = (vim.g.rollback_proxy_old_trigger_config or 0) + 1 end } }, { pack_dir = %q })"):format(
				old_dir,
				old_trigger_dir,
				old_pack
			),
			"vim.cmd('YapRollbackProxyOldCmd')",
			"local old_vimenter_ids = {}",
			"for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = 'VimEnter' })) do old_vimenter_ids[autocmd.id] = true end",
			"local old_compiled = yap.get_compiled()",
			"local ok_bad, err_bad = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-proxy-new', cmd = { 'YapRollbackProxyNewCmd', 'YapRollbackProxyNewLoose' }, module = 'rollbackproxynewmod', init = function()"):format(
				new_dir_path
			),
			"    vim.cmd('YapRollbackProxyNewCmd')",
			"    vim.api.nvim_exec_autocmds('CmdUndefined', { pattern = 'YapRollbackProxyNewLoose' })",
			"  end },",
			("  { dir = %q, name = 'rollback-proxy-bad', ft = 'lua' },"):format(bad_dir),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok_bad and tostring(err_bad):find('proxy rollback boom', 1, true), tostring(err_bad))",
			"assert(yap.get_compiled() == old_compiled, 'failed reload replaced plan')",
			"assert(vim.fn.exists(':YapRollbackProxyNewCmd') == 0, 'new queued proxy leaked')",
			"assert(vim.fn.exists(':YapRollbackProxyNewLoose') == 0, 'new loose proxy leaked')",
			"for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = 'VimEnter' })) do",
			"  assert(old_vimenter_ids[autocmd.id], 'failed reload leaked VimEnter autocmd ' .. tostring(autocmd.id))",
			"end",
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap lost')",
			"assert(package.preload.rollbackproxyoldtriggermod ~= nil, 'old preload lost')",
			"assert(package.preload.rollbackproxynewmod == nil, 'new preload leaked')",
		}, "\n"),
		table.concat({
			"assert(vim.g.rollback_proxy_old_plugin == 1, 'old plugin count: ' .. tostring(vim.g.rollback_proxy_old_plugin))",
			"assert(vim.g.rollback_proxy_old_cmd == 1, 'old deferred command replay lost: ' .. tostring(vim.g.rollback_proxy_old_cmd))",
			"assert(vim.g.rollback_proxy_old_config == 1, 'old config count: ' .. tostring(vim.g.rollback_proxy_old_config))",
			"assert(vim.g.rollback_proxy_new_plugin == nil, 'new plugin leaked: ' .. tostring(vim.g.rollback_proxy_new_plugin))",
			"assert(vim.g.rollback_proxy_new_cmd == nil and vim.g.rollback_proxy_new_loose == nil, 'new command replayed')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapRollbackProxyOldEvent' })",
			"assert(vim.g.rollback_proxy_old_trigger_plugin == 1, 'old event trigger lost: ' .. tostring(vim.g.rollback_proxy_old_trigger_plugin))",
			"assert(vim.g.rollback_proxy_old_trigger_config == 1, 'old trigger config lost: ' .. tostring(vim.g.rollback_proxy_old_trigger_config))",
			"vim.cmd('YapRollbackProxyOldTriggerCmd')",
			"assert(vim.g.rollback_proxy_old_trigger_cmd == 1, 'old trigger command lost')",
		}, "\n")
	)
end)

test("startup: failed reload preserves partial pending hook and early-source progress", function()
	local old_dir = new_dir("rollback-partial-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_partial_plugin = (vim.g.rollback_partial_plugin or 0) + 1",
			"local group = vim.api.nvim_create_augroup('YapRollbackPartialFT', { clear = true })",
			"vim.api.nvim_create_autocmd('FileType', { group = group, pattern = 'lua', callback = function()",
			"  vim.g.rollback_partial_ft_replay = (vim.g.rollback_partial_ft_replay or 0) + 1",
			"end })",
		}, "\n")
	)
	write(
		vim.fs.joinpath(old_dir, "after/plugin/plugin.lua"),
		"vim.g.rollback_partial_after = (vim.g.rollback_partial_after or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_dir, "lua/rollbackpartialmod.lua"), "return { value = 'old' }\n")
	local bad_ft = new_dir("rollback-partial-bad")
	write(vim.fs.joinpath(bad_ft, "ftdetect/bad.lua"), "error('partial pending rollback boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-partial-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-partial-new"), "pack", "yap")
	local old_spec = ("  { dir = %q, name = 'rollback-partial-old', ft = 'lua', module = 'rollbackpartialmod', config = function() vim.g.rollback_partial_config = (vim.g.rollback_partial_config or 0) + 1 end },"):format(
		old_dir
	)
	run_child(
		"rollback-partial-pending",
		table.concat({
			"yap.setup({",
			old_spec,
			("}, { pack_dir = %q })"):format(old_pack),
			"vim.bo.filetype = 'lua'",
			"local before = require('yap.plan').shared_loader()",
			"assert(before.by_id['rollback-partial-old'] and before.by_id['rollback-partial-old'].pending, 'fixture pending missing')",
			"assert(not before.by_id['rollback-partial-old'].pending.hooks_ran, 'fixture hooks already ran')",
			"local old_compiled = yap.get_compiled()",
			"local ok, err = pcall(yap.setup, {",
			old_spec,
			("  { dir = %q, name = 'rollback-partial-bad', ft = 'lua', init = function()"):format(bad_ft),
			"    vim.g.rollback_partial_new_init = (vim.g.rollback_partial_new_init or 0) + 1",
			"    assert(require('rollbackpartialmod').value == 'old', 'old module not loaded')",
			"  end },",
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('partial pending rollback boom', 1, true), tostring(err))",
			"assert(yap.get_compiled() == old_compiled, 'failed reload replaced plan')",
			"local after = require('yap.plan').shared_loader()",
			"local rec = after.by_id['rollback-partial-old']",
			"assert(rec and rec.pending, 'old pending record lost')",
			"assert(rec.pending.hooks_ran == true, 'partial hook progress lost')",
			"assert(rec.pending.plugin_sourced == true, 'early plugin source progress lost')",
			("assert(after.pre_sourced_rtp[%q] == true, 'pre_sourced_rtp flag missing')"):format(old_dir),
			("assert(not vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'early-sourced pending dir not hidden until finalizer')"):format(
				old_dir
			),
			"assert(vim.g.rollback_partial_new_init == 1, 'new init did not run')",
			"assert(vim.g.rollback_partial_config == 1, 'partial config count: ' .. tostring(vim.g.rollback_partial_config))",
		}, "\n"),
		table.concat({
			"assert(vim.g.rollback_partial_plugin == 1, 'pending plugin sourced twice: ' .. tostring(vim.g.rollback_partial_plugin))",
			"assert(vim.g.rollback_partial_after == 1, 'pending after count: ' .. tostring(vim.g.rollback_partial_after))",
			"assert(vim.g.rollback_partial_config == 1, 'pending config ran again at finalization: ' .. tostring(vim.g.rollback_partial_config))",
			"assert(vim.g.rollback_partial_ft_replay == 1, 'pending ft replay lost: ' .. tostring(vim.g.rollback_partial_ft_replay))",
			"assert(vim.g.rollback_partial_new_init == 1, 'new init side effect changed')",
		}, "\n")
	)
end)

test("startup: failed reload restores module triggers, submodule searcher and auto-module loader", function()
	local old_mod = new_dir("rollback-mod-old")
	write(
		vim.fs.joinpath(old_mod, "plugin/plugin.lua"),
		"vim.g.rollback_oldmod_plugin = (vim.g.rollback_oldmod_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_mod, "lua/rollbackoldmod/init.lua"), "return { value = 'old-root' }\n")
	write(vim.fs.joinpath(old_mod, "lua/rollbackoldmod/sub.lua"), "return { value = 'old-sub' }\n")
	local old_pre = new_dir("rollback-mod-old-pre")
	write(
		vim.fs.joinpath(old_pre, "plugin/plugin.lua"),
		"vim.g.rollback_oldpre_plugin = (vim.g.rollback_oldpre_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_pre, "lua/rollbackoldpre.lua"), "return { value = 'old-pre' }\n")
	local old_auto = new_dir("rollback-auto-old")
	write(
		vim.fs.joinpath(old_auto, "plugin/plugin.lua"),
		"vim.g.rollback_oldauto_plugin = (vim.g.rollback_oldauto_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_auto, "lua/rollbackoldauto.lua"), "return { value = 'old-auto' }\n")
	local new_shared = new_dir("rollback-mod-new-shared")
	write(
		vim.fs.joinpath(new_shared, "plugin/plugin.lua"),
		"vim.g.rollback_newshared_plugin = (vim.g.rollback_newshared_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(new_shared, "lua/rollbackoldpre.lua"), "return { value = 'new-pre' }\n")
	local new_only = new_dir("rollback-mod-new-only")
	write(
		vim.fs.joinpath(new_only, "plugin/plugin.lua"),
		"vim.g.rollback_newonly_plugin = (vim.g.rollback_newonly_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(new_only, "lua/rollbacknewonlymod.lua"), "return { value = 'new-only' }\n")
	local new_auto = new_dir("rollback-auto-new")
	write(
		vim.fs.joinpath(new_auto, "plugin/plugin.lua"),
		"vim.g.rollback_newauto_plugin = (vim.g.rollback_newauto_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(new_auto, "lua/rollbacknewauto.lua"), "return { value = 'new-auto' }\n")
	local bad_ft = new_dir("rollback-mod-bad")
	write(vim.fs.joinpath(bad_ft, "plugin/plugin.lua"), "error('module reload boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-mod-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-mod-new"), "pack", "yap")
	run_child(
		"rollback-modules-reload",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'rollback-oldmod', module = 'rollbackoldmod' },"):format(old_mod),
			("  { dir = %q, name = 'rollback-oldpre', module = 'rollbackoldpre' },"):format(old_pre),
			("  { dir = %q, name = 'rollback-oldauto', lazy = true },"):format(old_auto),
			("}, { pack_dir = %q })"):format(old_pack),
		}, "\n"),
		table.concat({
			"local loader_count = #package.loaders",
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-newshared', module = 'rollbackoldpre' },"):format(new_shared),
			("  { dir = %q, name = 'rollback-newonly', module = 'rollbacknewonlymod' },"):format(new_only),
			("  { dir = %q, name = 'rollback-newauto', lazy = true },"):format(new_auto),
			("  { dir = %q, name = 'rollback-mod-bad', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('module reload boom', 1, true), tostring(err))",
			"assert(#package.loaders == loader_count, 'searcher count changed: ' .. #package.loaders .. ' vs ' .. loader_count)",
			"assert(package.preload.rollbackoldmod ~= nil, 'old preload lost after failed reload')",
			"assert(package.preload.rollbackoldpre ~= nil, 'old same-name preload lost after failed reload')",
			"assert(package.preload.rollbacknewonlymod == nil, 'new preload leaked after failed reload')",
			"local pre = require('rollbackoldpre')",
			"assert(pre.value == 'old-pre', 'old preload callback wrong: ' .. tostring(pre.value))",
			"assert(vim.g.rollback_oldpre_plugin == 1, 'old preload plugin count: ' .. tostring(vim.g.rollback_oldpre_plugin))",
			"assert(vim.g.rollback_newshared_plugin == nil, 'new shared preload plugin leaked')",
			"local sub = require('rollbackoldmod.sub')",
			"assert(sub.value == 'old-sub', 'submodule trigger wrong: ' .. tostring(sub.value))",
			"assert(vim.g.rollback_oldmod_plugin == 1, 'old module plugin count: ' .. tostring(vim.g.rollback_oldmod_plugin))",
			"assert(vim.g.rollback_newshared_plugin == nil, 'new shared preload plugin leaked')",
			"local auto = require('rollbackoldauto')",
			"assert(auto.value == 'old-auto', 'old auto module wrong: ' .. tostring(auto.value))",
			"assert(vim.g.rollback_oldauto_plugin == 1, 'old auto plugin count: ' .. tostring(vim.g.rollback_oldauto_plugin))",
			"assert(not pcall(require, 'rollbacknewonlymod'), 'new only module still loadable')",
			"assert(vim.g.rollback_newonly_plugin == nil, 'new only plugin leaked')",
			"assert(not pcall(require, 'rollbacknewauto'), 'new auto module still loadable')",
			"assert(vim.g.rollback_newauto_plugin == nil, 'new auto plugin leaked')",
		}, "\n")
	)
end)

test("startup: failed initial setup restores module preloads, searcher and auto-module loader", function()
	local new_shared = new_dir("rollback-init-shared")
	write(
		vim.fs.joinpath(new_shared, "plugin/plugin.lua"),
		"vim.g.rollback_init_shared_plugin = (vim.g.rollback_init_shared_plugin or 0) + 1\n"
	)
	local new_only = new_dir("rollback-init-only")
	write(
		vim.fs.joinpath(new_only, "plugin/plugin.lua"),
		"vim.g.rollback_init_only_plugin = (vim.g.rollback_init_only_plugin or 0) + 1\n"
	)
	local new_auto = new_dir("rollback-init-auto")
	write(
		vim.fs.joinpath(new_auto, "plugin/plugin.lua"),
		"vim.g.rollback_init_auto_plugin = (vim.g.rollback_init_auto_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(new_auto, "lua/rollbackinitauto.lua"), "return { value = 'auto' }\n")
	local bad_ft = new_dir("rollback-init-bad")
	write(vim.fs.joinpath(bad_ft, "plugin/plugin.lua"), "error('module init boom')\n")
	local pack = vim.fs.joinpath(new_dir("pack-mod-init"), "pack", "yap")
	run_child(
		"rollback-modules-initial",
		"",
		table.concat({
			"package.preload.rollbackshared = function() return { user = 'keep' } end",
			"local loader_count = #package.loaders",
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-init-shared', module = 'rollbackshared' },"):format(new_shared),
			("  { dir = %q, name = 'rollback-init-only', module = 'rollbackinitonly' },"):format(new_only),
			("  { dir = %q, name = 'rollback-init-auto', lazy = true },"):format(new_auto),
			("  { dir = %q, name = 'rollback-init-bad', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(pack),
			"assert(not ok and tostring(err):find('module init boom', 1, true), tostring(err))",
			"assert(#package.loaders == loader_count, 'initial rollback leaked searcher')",
			"assert(package.preload.rollbackshared ~= nil, 'user preload lost')",
			"assert(package.preload.rollbackinitonly == nil, 'new preload leaked')",
			"local shared = require('rollbackshared')",
			"assert(shared.user == 'keep', 'user preload overwritten: ' .. vim.inspect(shared))",
			"assert(vim.g.rollback_init_shared_plugin == nil, 'new shared plugin loaded through leaked preload')",
			"assert(not pcall(require, 'rollbackinitonly'), 'new only module still loadable')",
			"assert(vim.g.rollback_init_only_plugin == nil, 'new only plugin leaked')",
			"assert(not pcall(require, 'rollbackinitauto'), 'new auto module still loadable')",
			"assert(vim.g.rollback_init_auto_plugin == nil, 'new auto plugin leaked')",
			("assert(not vim.o.runtimepath:find(%q, 1, true), 'failed initial setup leaked bad dir rtp')"):format(bad_ft),
		}, "\n")
	)
end)

test("startup: init and config failures warn but do not abort other plugins", function()
	local bad = new_dir("failing-hooks")
	local good = new_dir("good-hooks")
	write(vim.fs.joinpath(bad, "plugin/plugin.lua"), "vim.g.failing_hooks_plugin = true\n")
	write(vim.fs.joinpath(good, "plugin/plugin.lua"), "vim.g.good_hooks_plugin = true\n")
	run_child(
		"failing-hooks",
		table.concat({
			"vim.g.failing_hook_notes = ''",
			"vim.notify = function(msg) vim.g.failing_hook_notes = vim.g.failing_hook_notes .. tostring(msg) .. '\\n' end",
			"yap.setup({",
			("  { dir = %q, name = 'failing-hooks', init = function() error('init boom') end, config = function() error('config boom') end },"):format(
				bad
			),
			("  { dir = %q, name = 'good-hooks', config = function() vim.g.good_hooks_config = true end },"):format(good),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.failing_hooks_plugin == true, 'plugin files did not load after init failure')",
			"assert(vim.g.good_hooks_plugin == true and vim.g.good_hooks_config == true, 'other plugin aborted')",
			"local notes = vim.g.failing_hook_notes or ''",
			"assert(notes:find('init failed for failing%-hooks'), 'init warning missing: ' .. notes)",
			"assert(notes:find('config failed for failing%-hooks'), 'config warning missing: ' .. notes)",
		}, "\n")
	)
end)

test("manifest: inspect indexes modules and colors and read rejects unsafe entries", function()
	local dir = new_dir("manifest-index")
	write(vim.fs.joinpath(dir, "lua/root.lua"), "return 1\n")
	write(vim.fs.joinpath(dir, "lua/root/init.lua"), "return 2\n")
	write(vim.fs.joinpath(dir, "lua/pkg/init.lua"), "return 3\n")
	write(vim.fs.joinpath(dir, "lua/pkg/sub.lua"), "return 4\n")
	write(vim.fs.joinpath(dir, "lua/cmod.so"), "")
	write(vim.fs.joinpath(dir, "lua/other.dll"), "")
	write(vim.fs.joinpath(dir, "lua/.hidden.lua"), "return 5\n")
	write(vim.fs.joinpath(dir, "colors/foo.lua"), "")
	write(vim.fs.joinpath(dir, "colors/bar.vim"), "")
	write(vim.fs.joinpath(dir, "colors/nested/baz.lua"), "")

	local manifestlib = require("yap.internal.manifest")
	local meta = manifestlib.inspect("demo", dir, "opt")
	assert(
		vim.deep_equal(meta.modules, { "cmod", "other", "pkg", "pkg.sub", "root" }),
		"modules index mismatch: " .. vim.inspect(meta.modules)
	)
	assert(
		vim.deep_equal(meta.colors, { "bar", "foo", "nested/baz" }),
		"colors index mismatch: " .. vim.inspect(meta.colors)
	)

	local pack_dir = new_dir("manifest-index-pack")
	local manifest_path = manifestlib.path(pack_dir)
	local ok, err = manifestlib.write(pack_dir, { version = 1, plugins = { demo = meta } })
	assert(ok, tostring(err))
	local loaded = manifestlib.read(pack_dir)
	assert(loaded and vim.deep_equal(loaded.plugins.demo.modules, meta.modules), "modules did not round-trip")
	assert(loaded and vim.deep_equal(loaded.plugins.demo.colors, meta.colors), "colors did not round-trip")

	-- Old manifests without the optional fields remain valid.
	write(
		manifest_path,
		vim.json.encode({ version = 1, plugins = { demo = { kind = "opt", main = false, has_after_dir = false } } })
	)
	assert(manifestlib.read(pack_dir) ~= nil, "old manifest without modules/colors was rejected")

	local base = { kind = "opt", main = false, has_after_dir = false }
	local function rejects(field, value, label)
		local entry = vim.deepcopy(base)
		entry[field] = value
		write(manifest_path, vim.json.encode({ version = 1, plugins = { demo = entry } }))
		assert(manifestlib.read(pack_dir) == nil, label or ("unsafe manifest was accepted: " .. vim.inspect(entry)))
	end
	for _, value in ipairs({
		"not-a-list",
		{ "foo/bar" },
		{ "foo\\bar" },
		{ "foo..bar" },
		{ ".foo" },
		{ "foo." },
		{ "" },
		{ ".." },
		{ "bad\nname" },
	}) do
		rejects("modules", value)
	end
	for _, value in ipairs({
		"not-a-list",
		{ "../evil" },
		{ "/abs" },
		{ "./foo" },
		{ "foo//bar" },
		{ "foo/" },
		{ "foo\\bar" },
		{ "C:evil" },
		{ "" },
		{ "bad\nname" },
	}) do
		rejects("colors", value)
	end
	write(
		manifest_path,
		'{"version":1,"plugins":{"demo":{"kind":"opt","main":false,"has_after_dir":false,"modules":{"2":"foo"}}}}'
	)
	assert(manifestlib.read(pack_dir) == nil, "non-dense modules array was accepted")
	write(
		manifest_path,
		'{"version":1,"plugins":{"demo":{"kind":"opt","main":false,"has_after_dir":false,"colors":{"1":"foo","3":"bar"}}}}'
	)
	assert(manifestlib.read(pack_dir) == nil, "non-dense colors array was accepted")
	write(
		manifest_path,
		vim.json.encode({
			version = 1,
			plugins = {
				demo = { kind = "opt", main = false, has_after_dir = false, modules = vim.NIL, colors = vim.NIL },
			},
		})
	)
	assert(manifestlib.read(pack_dir) == nil, "null modules/colors were accepted")
end)

test("manifest: corrupt and invalid manifests fall back to runtime main and after/plugin discovery", function()
	local repo = new_dir("manifest-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { setup = function(opts) vim.g.manifest_setup = opts.x end }\n")
	write(vim.fs.joinpath(repo, "plugin/demo.lua"), "vim.g.manifest_plugin = (vim.g.manifest_plugin or 0) + 1\n")
	write(vim.fs.joinpath(repo, "after/plugin/demo.lua"), "vim.g.manifest_after = (vim.g.manifest_after or 0) + 1\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "v1.0.0" }, repo)
	sh({ "git", "tag", "v1.0.0" }, repo)

	local pack_dir = vim.fs.joinpath(new_dir("manifest-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(pack_dir)
	local url = "file://" .. repo

	yap.setup({
		{ url = url, name = "demo", event = "User ManifestLoad", opts = { x = 7 } },
	}, opts)
	local synced = yap.sync()
	assert(#synced.installed == 1 and #synced.failed == 0, vim.inspect(synced))
	local manifest = vim.json.decode(read(manifest_path))
	assert(manifest.plugins.demo and manifest.plugins.demo.main == "demo", vim.inspect(manifest))

	local child_setup = ("yap.setup({ { url = %q, name = 'demo', event = 'User ManifestLoad', opts = { x = 7 } } }, { pack_dir = %q })"):format(
		url,
		pack_dir
	)
	local child_body = table.concat({
		"vim.api.nvim_exec_autocmds('User', { pattern = 'ManifestLoad' })",
		"assert(vim.g.manifest_plugin == 1, 'plugin files: ' .. tostring(vim.g.manifest_plugin))",
		"assert(vim.g.manifest_after == 1, 'after/plugin fallback failed: ' .. tostring(vim.g.manifest_after))",
		"assert(vim.g.manifest_setup == 7, 'main module fallback failed: ' .. tostring(vim.g.manifest_setup))",
	}, "\n")

	write(manifest_path, "{ not valid json")
	assert(manifestlib.read(pack_dir) == nil, "corrupt manifest was accepted")
	run_child("manifest-corrupt", child_setup, child_body)

	write(
		manifest_path,
		vim.json.encode({
			version = 99,
			plugins = { demo = { main = "wrong", after_files = { "after/plugin/wrong.lua" } } },
		})
	)
	assert(manifestlib.read(pack_dir) == nil, "manifest with wrong version was accepted")
	run_child("manifest-bad-version", child_setup, child_body)

	write(manifest_path, '{"version":1,"plugins":"not-a-table"}')
	assert(manifestlib.read(pack_dir) == nil, "manifest with invalid plugins shape was accepted")

	write(manifest_path, vim.json.encode({ version = 1, plugins = { demo = 123 } }))
	assert(manifestlib.read(pack_dir) == nil, "manifest with malformed plugin entry was accepted")
	run_child("manifest-bad-entry", child_setup, child_body)

	write(
		manifest_path,
		vim.json.encode({
			version = 1,
			plugins = { demo = { kind = "opt", main = false, has_after_dir = true, after_files = vim.NIL } },
		})
	)
	assert(manifestlib.read(pack_dir) == nil, "manifest with null after_files was accepted")
	run_child("manifest-null-after", child_setup, child_body)

	write(
		manifest_path,
		vim.json.encode({
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = "demo",
					has_after_dir = true,
					after_files = { "after/plugin/demo.lua" },
				},
			},
		})
	)
	assert(manifestlib.read(pack_dir) ~= nil, "valid manifest was rejected")

	for _, bad in ipairs({
		{
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = false,
					has_after_dir = true,
					after_files = { "after/plugin/../evil.lua" },
				},
			},
		},
		{
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = false,
					has_after_dir = true,
					after_files = { "after/plugin/../../evil.lua" },
				},
			},
		},
		{
			version = 1,
			plugins = {
				demo = { kind = "opt", main = false, has_after_dir = true, after_files = { "/after/plugin/abs.lua" } },
			},
		},
		{
			version = 1,
			plugins = {
				demo = { kind = "opt", main = false, has_after_dir = true, after_files = { "plugin/demo.lua" } },
			},
		},
		{
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = false,
					has_after_dir = true,
					after_files = { "after/plugin/bad\n.lua" },
				},
			},
		},
		{
			version = 1,
			plugins = {
				demo = { kind = "opt", main = false, has_after_dir = true, after_files = { "after/plugin/./demo.lua" } },
			},
		},
		{
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = false,
					has_after_dir = true,
					after_files = { "after/plugin/demo.lua", "after/plugin/../evil.lua" },
				},
			},
		},
		{
			version = 1,
			plugins = { demo = { kind = "opt", main = "../../evil", has_after_dir = false } },
		},
		{ version = 1, plugins = { demo = { kind = "opt", main = "/abs", has_after_dir = false } } },
		{ version = 1, plugins = { demo = { kind = "opt", main = "bad\nname", has_after_dir = false } } },
		{ version = 1, plugins = { demo = { kind = "opt", main = "a/b", has_after_dir = false } } },
	}) do
		write(manifest_path, vim.json.encode(bad))
		assert(manifestlib.read(pack_dir) == nil, "unsafe manifest was accepted: " .. vim.inspect(bad))
	end
	write(
		manifest_path,
		'{"version":1,"plugins":{"demo":{"kind":"opt","main":false,"has_after_dir":true,"after_files":{"1":"after/plugin/a.lua","3":"after/plugin/b.lua"}}}}'
	)
	assert(manifestlib.read(pack_dir) == nil, "non-dense after_files was accepted")
end)

test("lockfile: corrupt or non-object lockfiles fail loudly without mutating installs", function()
	local repo = make_repo("lock-corrupt", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-lock-corrupt"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local locklib = require("yap.lock")
	local opts = setup_opts(pack_dir)

	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local install_dir = vim.fs.joinpath(pack_dir, "start/demo")

	for _, raw in ipairs({ "{ broken", '"not-an-object"' }) do
		write(lock_path, raw)
		local ok, err = pcall(locklib.read, lock_path)
		assert(not ok and tostring(err):find("invalid lockfile"), tostring(err))
	end

	write(lock_path, "{ broken")
	local actions = {
		function()
			return yap.status()
		end,
		function()
			return yap.sync()
		end,
		function()
			return yap.update(nil, { force = true, self = false })
		end,
		function()
			return yap.clean()
		end,
	}
	for _, action in ipairs(actions) do
		local ok, err = pcall(action)
		assert(not ok and tostring(err):find("invalid lockfile"), tostring(err))
	end
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("one"), "corrupt lockfile mutated checkout")
	assert(read(lock_path) == "{ broken", "corrupt lockfile was overwritten")
end)

test("lockfile: directory lock path errors before mutating installs", function()
	local repo = make_repo("lock-dir", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-lock-dir"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	vim.fn.mkdir(lock_path, "p")
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	local actions = {
		function()
			return yap.status()
		end,
		function()
			return yap.sync()
		end,
		function()
			return yap.update(nil, { force = true, self = false })
		end,
		function()
			return yap.clean()
		end,
	}
	for _, action in ipairs(actions) do
		local ok, err = pcall(action)
		assert(not ok and tostring(err):find("invalid lockfile"), tostring(err))
	end
	assert(
		vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start", "demo")) == 0,
		"directory lock path mutated installs before failing"
	)
end)

test("installer: requires a non-empty lock_path option", function()
	local inst = require("yap.installer")
	local compiled = { registry = {}, order = {} }
	local cases = {
		function()
			return inst.status(compiled, { pack_dir = new_dir("lock-path-status") })
		end,
		function()
			return inst.clean(compiled, { pack_dir = new_dir("lock-path-clean") })
		end,
		function()
			return inst.sync(compiled, { pack_dir = new_dir("lock-path-sync") })
		end,
		function()
			return inst.update(compiled, nil, { pack_dir = new_dir("lock-path-update") })
		end,
	}
	for _, fn in ipairs(cases) do
		local ok, err = pcall(fn)
		assert(not ok and tostring(err):find("lock_path", 1, true), tostring(err))
	end
end)

test("lockfile: missing version or plugins shape is normalized and sync repairs it", function()
	local repo = make_repo("lock-shape", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-lock-shape"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local locklib = require("yap.lock")
	local opts = setup_opts(pack_dir)

	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "start/demo")

	write(lock_path, '{"plugins":{}}')
	local parsed = locklib.read(lock_path)
	assert(parsed.version == 1 and type(parsed.plugins) == "table", vim.inspect(parsed))
	local status = yap.status()
	local state
	for _, plugin in ipairs(status.plugins) do
		if plugin.id == "demo" then
			state = plugin.state
		end
	end
	assert(state == "unmanaged", "missing lock entry state: " .. tostring(state))

	write(lock_path, '{"version":1}')
	parsed = locklib.read(lock_path)
	assert(parsed.version == 1 and next(parsed.plugins) == nil, vim.inspect(parsed))

	write(lock_path, '{"version":1,"plugins":"bad"}')
	parsed = locklib.read(lock_path)
	assert(parsed.version == 1 and next(parsed.plugins) == nil, vim.inspect(parsed))

	write(lock_path, " \n\t\n")
	parsed = locklib.read(lock_path)
	assert(parsed.version == 1 and next(parsed.plugins) == nil, "whitespace-only lockfile: " .. vim.inspect(parsed))

	-- sync repairs lock metadata for an existing checkout and writes a valid version/plugins shape.
	write(lock_path, '{"version":1}')
	local report = yap.sync()
	assert(vim.tbl_contains(report.repaired, "demo"), vim.inspect(report))
	local repaired = vim.json.decode(read(lock_path))
	assert(repaired.version == 1 and repaired.plugins.demo and repaired.plugins.demo.rev, vim.inspect(repaired))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "sync changed existing checkout")
end)

test("lockfile: write rejects stale concurrent overwrite and reports write errors", function()
	local dir = new_dir("lock-concurrent")
	local path = vim.fs.joinpath(dir, "yap-lock.json")
	local locklib = require("yap.lock")
	write(path, vim.json.encode({ version = 1, plugins = { demo = { src = "a", rev = "111" } } }))
	local a = locklib.read(path)
	local b = locklib.read(path)
	a.plugins.demo.rev = "222"
	locklib.write(path, a)
	b.plugins.demo.rev = "333"
	local ok, err = pcall(locklib.write, path, b)
	assert(not ok and tostring(err):find("changed on disk"), tostring(err))
	assert(vim.json.decode(read(path)).plugins.demo.rev == "222", "stale write overwrote newer lock entry")
	-- The writer that just wrote can write again; its snapshot was refreshed.
	a.plugins.other = { src = "b", rev = "444" }
	locklib.write(path, a)
	assert(vim.json.decode(read(path)).plugins.other.rev == "444", "updated lock entry missing")

	local missing_path = vim.fs.joinpath(dir, "missing-lock.json")
	local c = locklib.read(missing_path)
	write(missing_path, '{"version":1,"plugins":{}}')
	local ok2, err2 = pcall(locklib.write, missing_path, c)
	assert(not ok2 and tostring(err2):find("changed on disk"), tostring(err2))

	local blocker = vim.fs.joinpath(dir, "blocker")
	write(blocker, "not a dir")
	local ok3, err3 = pcall(locklib.write, vim.fs.joinpath(blocker, "lock.json"), locklib.empty())
	assert(not ok3 and tostring(err3):find("could not write lockfile"), tostring(err3))
end)

test("manifest: write failures are reported by rebuild and surfaced by sync", function()
	local repo = make_repo("manifest-fail", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-manifest-fail"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(pack_dir)
	local url = "file://" .. repo

	local blocker = vim.fs.joinpath(new_dir("manifest-fail-blocker"), "blocker")
	write(blocker, "not a dir")
	local ok, err = pcall(manifestlib.rebuild, blocker)
	assert(not ok and tostring(err):find("could not write manifest"), tostring(err))
	local okw, errw = manifestlib.write(blocker, { version = 1, plugins = {} })
	assert(not okw and errw ~= nil, tostring(errw))

	yap.setup({ { url = url, name = "demo", version = "1.0.0", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	vim.fn.delete(manifest_path, "rf")
	vim.fn.mkdir(manifest_path, "p")
	yap.setup({
		{ url = url, name = "demo", version = "1.0.0", lazy = true },
		{ url = url, name = "fresh", lazy = true },
	}, opts)
	local report = yap.sync()
	assert(vim.tbl_contains(report.installed, "fresh"), vim.inspect(report))
	local manifest_failure
	for _, f in ipairs(report.failed) do
		if f.id == "manifest" then
			manifest_failure = f
		end
	end
	assert(manifest_failure and tostring(manifest_failure.err):find("could not write manifest"), vim.inspect(report))
end)

test("installer: sync surfaces lockfile write failure in report", function()
	local repo = make_repo("lock-write-fail", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-lock-write-fail"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", version = "1.0.0", lazy = true } }, opts)
	local locklib = require("yap.lock")
	local original = locklib.write
	local ok, err = pcall(function()
		locklib.write = function()
			error("simulated lock write failure", 0)
		end
		local report = yap.sync()
		assert(#report.installed == 1, vim.inspect(report))
		assert(#report.failed == 1 and report.failed[1].id == "lockfile", vim.inspect(report))
		assert(tostring(report.failed[1].err):find("simulated lock write failure"), tostring(report.failed[1].err))
	end)
	locklib.write = original
	if not ok then
		error(err, 0)
	end
end)

test("installer: offline sync and update preserve installs and fail without network", function()
	local f = make_partial_install("offline-edge")
	-- A legacy partial checkout cannot be repaired offline: sync must fail without cloning or moving HEAD.
	yap.setup({ { url = f.url, name = "demo", version = "1.0.0" } }, f.opts)
	local partial_sync = yap.sync({ offline = true })
	assert(#partial_sync.installed == 0 and #partial_sync.failed == 1, vim.inspect(partial_sync))
	assert(tostring(partial_sync.failed[1].err):find("offline"), partial_sync.failed[1].err)
	assert(read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("one"), "offline sync altered partial checkout")
	assert(git_rev(f.install_dir, "HEAD") == f.v10, "offline sync moved HEAD")
	assert(read(f.lock_path) == f.lock_v1, "offline sync rewrote lockfile")
	assert(
		#vim.fn.glob(vim.fs.joinpath(f.pack_dir, "start/demo.yap-tmp-*"), false, true) == 0,
		"offline sync left a temporary checkout"
	)

	-- Source switch offline: both sync and update fail and preserve the old checkout and lock entry.
	local other = make_repo("offline-other", { { tag = "v1.0.0", value = "other" } })
	local other_url = "file://" .. other
	yap.setup({ { url = other_url, name = "demo" } }, f.opts)
	local switched_sync = yap.sync({ offline = true })
	assert(#switched_sync.installed == 0 and #switched_sync.failed == 1, vim.inspect(switched_sync))
	assert(tostring(switched_sync.failed[1].err):find("offline"), switched_sync.failed[1].err)
	assert(
		read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("one"),
		"offline source-switch sync replaced checkout"
	)
	assert(git_rev(f.install_dir, "HEAD") == f.v10, "offline source-switch sync moved HEAD")
	assert(read(f.lock_path) == f.lock_v1, "offline source-switch sync rewrote lockfile")

	local switched_update = yap.update(nil, { force = true, offline = true, self = false })
	assert(#switched_update.updated == 0 and #switched_update.failed == 1, vim.inspect(switched_update))
	assert(
		read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("one"),
		"offline source-switch update replaced checkout"
	)
	assert(git_rev(f.install_dir, "HEAD") == f.v10, "offline source-switch update moved HEAD")
	assert(read(f.lock_path) == f.lock_v1, "offline source-switch update rewrote lockfile")

	-- Missing plugin offline: sync, update and locked restore fail without creating a checkout.
	vim.fn.delete(f.install_dir, "rf")
	yap.setup({ { url = other_url, name = "demo" } }, f.opts)
	local missing_sync = yap.sync({ offline = true })
	assert(#missing_sync.installed == 0 and #missing_sync.failed == 1, vim.inspect(missing_sync))
	assert(tostring(missing_sync.failed[1].err):find("offline"), missing_sync.failed[1].err)
	assert(vim.fn.isdirectory(f.install_dir) == 0, "offline sync installed a missing plugin")
	assert(read(f.lock_path) == f.lock_v1, "offline missing sync rewrote lockfile")

	local missing_update = yap.update(nil, { force = true, offline = true, self = false })
	assert(
		#missing_update.installed == 0 and #missing_update.updated == 0 and #missing_update.failed == 1,
		vim.inspect(missing_update)
	)
	assert(vim.fn.isdirectory(f.install_dir) == 0, "offline update installed a missing plugin")

	yap.setup({ { url = f.url, name = "demo" } }, f.opts)
	local locked_update = yap.update(nil, { target = "lockfile", force = true, offline = true, self = false })
	assert(
		#locked_update.installed == 0 and #locked_update.updated == 0 and #locked_update.failed == 1,
		vim.inspect(locked_update)
	)
	assert(vim.fn.isdirectory(f.install_dir) == 0, "offline locked restore installed a missing plugin")
	assert(read(f.lock_path) == f.lock_v1, "offline locked restore rewrote lockfile")
end)

test("status/clean: disabled plugins, stale lock entries, unmanaged and local directories", function()
	local repo = make_repo("status-clean", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-status-clean"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. repo, name = "alpha" },
		{ url = "file://" .. repo, name = "beta" },
		{ url = "file://" .. repo, name = "switch" },
	}, opts)
	local synced = yap.sync()
	assert(#synced.installed == 3 and #synced.failed == 0, vim.inspect(synced))
	local switch_dir = vim.fs.joinpath(pack_dir, "start/switch")
	assert(vim.fn.isdirectory(switch_dir) == 1, "managed switch install missing")
	local local_dir = make_local_plugin("status-clean-local", "L")

	-- Disable alpha and switch `switch` to a local directory. sync leaves alpha's existing install alone.
	yap.setup({
		{
			url = "file://" .. repo,
			name = "alpha",
			enabled = function()
				return false
			end,
		},
		{ url = "file://" .. repo, name = "beta" },
		{ dir = local_dir, name = "switch" },
	}, opts)
	local resync = yap.sync()
	assert(#resync.installed == 0 and #resync.failed == 0, vim.inspect(resync))
	assert(read(vim.fs.joinpath(pack_dir, "start/alpha/lua/demo.lua")):find("one"), "disabled existing install changed")

	-- Add stale lock entries, an unmanaged directory, and a declared checkout with no lock entry.
	local lock = vim.json.decode(read(lock_path))
	lock.plugins.ghost = { src = "https://example.invalid/ghost", rev = string.rep("1", 40) }
	lock.plugins.zombie = { src = "https://example.invalid/zombie", rev = string.rep("2", 40) }
	write(lock_path, vim.json.encode(lock))
	write(vim.fs.joinpath(pack_dir, "start/ghost/marker"), "stale")
	local foreign = vim.fs.joinpath(pack_dir, "start/foreign")
	write(vim.fs.joinpath(foreign, "marker"), "keep me")
	local orphan = vim.fs.joinpath(pack_dir, "start/orphan")
	sh({ "git", "clone", "-q", repo, orphan })
	yap.setup({
		{
			url = "file://" .. repo,
			name = "alpha",
			enabled = function()
				return false
			end,
		},
		{ url = "file://" .. repo, name = "beta" },
		{ url = "file://" .. repo, name = "orphan" },
		{ dir = local_dir, name = "switch" },
	}, opts)

	local status = yap.status()
	local by_id = {}
	for _, plugin in ipairs(status.plugins) do
		by_id[plugin.id] = plugin
	end
	assert(by_id.alpha.state == "ok", "disabled installed plugin state: " .. tostring(by_id.alpha.state))
	assert(by_id.beta.state == "ok", "beta state: " .. tostring(by_id.beta.state))
	assert(
		by_id.switch.kind == "local" and by_id.switch.state == "local",
		"local switch state: " .. vim.inspect(by_id.switch)
	)
	assert(by_id.orphan.state == "unmanaged", "unmanaged declared state: " .. tostring(by_id.orphan.state))
	assert(vim.tbl_contains(status.unmanaged, "orphan"), "unmanaged list missing orphan")
	assert(#status.stale == 3, "stale entries: " .. vim.inspect(status.stale))
	assert(
		status.stale[1].id == "ghost" and status.stale[2].id == "switch" and status.stale[3].id == "zombie",
		vim.inspect(status.stale)
	)
	assert(status.stale[1].src == "https://example.invalid/ghost", "stale metadata lost")
	assert(status.summary.stale == 3, "summary stale: " .. tostring(status.summary.stale))

	local cleaned = yap.clean()
	for _, id in ipairs({ "ghost", "switch", "zombie" }) do
		assert(vim.tbl_contains(cleaned.removed, id), "clean did not remove " .. id .. ": " .. vim.inspect(cleaned))
	end
	assert(vim.fn.isdirectory(switch_dir) == 0, "clean kept stale managed checkout after local switch")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/ghost")) == 0, "clean kept stale ghost checkout")
	assert(vim.fn.isdirectory(orphan) == 1, "clean removed unmanaged declared checkout")
	assert(read(vim.fs.joinpath(foreign, "marker")) == "keep me", "clean removed foreign directory")
	assert(vim.fn.isdirectory(local_dir) == 1, "clean touched local plugin dir")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/alpha")) == 1, "clean removed disabled declared plugin")
	local after = vim.json.decode(read(lock_path))
	assert(
		not after.plugins.ghost and not after.plugins.switch and not after.plugins.zombie,
		"stale lock entries survived clean"
	)
	assert(after.plugins.alpha and after.plugins.beta, "declared lock entries removed by clean")
	local after_status = yap.status()
	assert(#after_status.stale == 0, "stale remained after clean")
	assert(vim.tbl_contains(after_status.unmanaged, "orphan"), "orphan should remain unmanaged")
end)

test("clean: dry_run previews without mutating and default clean removes", function()
	local repo = make_repo("clean-dry-run", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-clean-dry-run"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(pack_dir)
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. repo, name = "alpha" },
		{ url = "file://" .. repo, name = "beta" },
		{ url = "file://" .. repo, name = "gamma" },
	}, opts)
	assert(#yap.sync().installed == 3, "initial install failed")
	yap.setup({ { url = "file://" .. repo, name = "alpha" } }, opts)

	local lock_before = read(lock_path)
	local manifest_before = read(manifest_path)
	local preview = yap.clean({ dry_run = true })
	assert(preview.dry_run == true, "dry_run flag missing: " .. vim.inspect(preview))
	assert(#preview.removed == 0, "dry_run reported removals: " .. vim.inspect(preview))
	assert(#preview.failed == 0, "dry_run failed: " .. vim.inspect(preview))
	assert(vim.deep_equal(preview.would_remove, { "beta", "gamma" }), vim.inspect(preview.would_remove))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/beta")) == 1, "dry_run removed beta")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/gamma")) == 1, "dry_run removed gamma")
	assert(read(lock_path) == lock_before, "dry_run modified lockfile")
	assert(read(manifest_path) == manifest_before, "dry_run modified manifest")

	local cleaned = yap.clean()
	assert(#cleaned.failed == 0, vim.inspect(cleaned))
	assert(vim.deep_equal(cleaned.removed, { "beta", "gamma" }), vim.inspect(cleaned.removed))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/beta")) == 0, "clean kept beta")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/gamma")) == 0, "clean kept gamma")
	local lock_after = vim.json.decode(read(lock_path))
	assert(lock_after.plugins.alpha and not lock_after.plugins.beta and not lock_after.plugins.gamma, "lock not updated")
	local manifest_after = vim.json.decode(read(manifest_path))
	assert(manifest_after.plugins.alpha and not manifest_after.plugins.beta, "manifest not rebuilt")
end)

test("status: reports manifest, leftover and orphan warnings", function()
	local repo = make_repo("status-warnings", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-status-warnings"), "pack", "yap")
	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(pack_dir)
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "alpha" } }, opts)
	assert(yap.sync().installed[1] == "alpha", "initial install failed")

	local function warnings_of(status, kind)
		return vim.tbl_filter(function(w)
			return w.kind == kind
		end, status.warnings or {})
	end
	local function has_warning(status, kind, id)
		for _, w in ipairs(warnings_of(status, kind)) do
			if id == nil or w.id == id then
				return w
			end
		end
		return nil
	end

	vim.fn.delete(manifest_path)
	local missing = yap.status()
	assert(has_warning(missing, "manifest-missing"), "missing manifest not reported: " .. vim.inspect(missing.warnings))
	assert(missing.summary.warnings == #missing.warnings, "summary warnings mismatch")

	write(manifest_path, "{broken")
	local invalid = yap.status()
	assert(has_warning(invalid, "manifest-invalid"), "invalid manifest not reported: " .. vim.inspect(invalid.warnings))

	manifestlib.rebuild(pack_dir)
	local start_dir = vim.fs.joinpath(pack_dir, "start")
	write(vim.fs.joinpath(start_dir, "extra/marker"), "x")
	local manifest = vim.json.decode(read(manifest_path))
	manifest.plugins.ghost = { kind = "start", main = false, has_after_dir = false }
	write(manifest_path, vim.json.encode(manifest))
	write(vim.fs.joinpath(start_dir, "orphan/marker"), "x")
	local dead = dead_pid()
	local temp_path = vim.fs.joinpath(start_dir, ("alpha.yap-tmp-%d-1"):format(dead))
	local backup_path = vim.fs.joinpath(start_dir, ("alpha.yap-old-%d-1"):format(dead))
	write(vim.fs.joinpath(temp_path, "marker"), "x")
	write(vim.fs.joinpath(backup_path, "marker"), "x")

	local status = yap.status()
	assert(
		has_warning(status, "manifest-stale", "extra"),
		"missing manifest entry not reported: " .. vim.inspect(status.warnings)
	)
	assert(
		has_warning(status, "manifest-stale", "ghost"),
		"absent manifest entry not reported: " .. vim.inspect(status.warnings)
	)
	local temp = has_warning(status, "temp-leftover", "alpha")
	assert(temp and temp.path == temp_path, "temp leftover not reported: " .. vim.inspect(status.warnings))
	local backup = has_warning(status, "backup-leftover", "alpha")
	assert(backup and backup.path == backup_path, "backup leftover not reported: " .. vim.inspect(status.warnings))
	local orphan = has_warning(status, "orphan-dir", "orphan")
	assert(
		orphan and orphan.path == vim.fs.joinpath(start_dir, "orphan"),
		"orphan dir not reported: " .. vim.inspect(status.warnings)
	)
	for _, w in ipairs(warnings_of(status, "orphan-dir")) do
		assert(w.id ~= "alpha", "temp/backup reported as orphan: " .. vim.inspect(status.warnings))
	end
end)

test("status: reports a lock source that differs from the declared source as mismatch", function()
	local repo_a = make_repo("status-src-a", { { tag = "v1.0.0", value = "one" } })
	local repo_b = make_repo("status-src-b", { { tag = "v1.0.0", value = "two" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-status-src-mismatch"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	local url_a = "file://" .. repo_a
	yap.setup({ { url = url_a, name = "demo", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local lock = vim.json.decode(read(lock_path))
	lock.plugins.demo.src = "file://" .. repo_b
	write(lock_path, vim.json.encode(lock))
	yap.setup({ { url = url_a, name = "demo", lazy = true } }, opts)
	local status = yap.status()
	local demo
	for _, plugin in ipairs(status.plugins) do
		if plugin.id == "demo" then
			demo = plugin
		end
	end
	assert(demo and demo.state == "mismatch", "lock source mismatch state: " .. vim.inspect(demo))
	assert(vim.tbl_contains(status.mismatch, "demo"), "lock source mismatch not listed: " .. vim.inspect(status.mismatch))
end)

test("self: status reports up-to-date, behind, dirty, off-branch and no remote ref", function()
	local upstream = new_dir("self-status-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(new_dir("self-status-clone"), "checkout")
	sh({ "git", "clone", "-q", upstream, clone })
	sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
	sh({ "git", "config", "user.name", "yap tests" }, clone)
	local initial = git_rev(clone, "HEAD")

	local inst = require("yap.installer")
	local selfmod = require("yap.internal.self")
	local pack = new_dir("self-status-pack")
	local base = { pack_dir = pack, lock_path = vim.fs.joinpath(pack, "yap-lock.json") }
	local compiled = { registry = {}, order = {} }
	local function self_state(dir)
		local opts = vim.tbl_extend("force", base, { self_dir = dir })
		return inst.status(compiled, opts).self
	end

	local st = self_state(clone)
	assert(st and st.state == "up-to-date", vim.inspect(st))
	assert(
		inst.status(compiled, vim.tbl_extend("force", base, { self_dir = clone, self = false })).self == nil,
		"status self=false did not skip self"
	)
	assert(st.branch == "main" and st.default_branch == "main", vim.inspect(st))
	assert(st.rev == initial and st.remote_rev == initial, vim.inspect(st))
	local detected_empty = selfmod.detect({ self_dir = clone, self_src = "" })
	local detected = selfmod.detect({ self_dir = clone })
	assert(
		detected_empty and detected and detected_empty.src == detected.src and detected_empty.src ~= "",
		"empty self_src did not fall back to origin: " .. vim.inspect(detected_empty)
	)

	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	local tip = git_rev(upstream, "HEAD")
	assert(self_state(clone).state == "up-to-date", "status fetched or ignored the local remote ref")
	sh({ "git", "fetch", "-q", "origin" }, clone)
	st = self_state(clone)
	assert(st.state == "behind", vim.inspect(st))
	assert(st.rev == initial and st.remote_rev == tip, vim.inspect(st))

	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { dirty = true }\n")
	assert(self_state(clone).state == "dirty", "dirty state missing")
	sh({ "git", "checkout", "-q", "--", "lua/yap/init.lua" }, clone)

	sh({ "git", "checkout", "-qb", "feature" }, clone)
	st = self_state(clone)
	assert(st.state == "off-branch", vim.inspect(st))
	assert(st.branch == "feature" and st.default_branch == "main", vim.inspect(st))
	sh({ "git", "checkout", "-q", "main" }, clone)

	-- Local commits ahead of origin report "ahead"; diverged history reports "diverged".
	sh({ "git", "reset", "-q", "--hard", "origin/main" }, clone)
	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { local = true }\n")
	sh({ "git", "commit", "-qam", "local" }, clone)
	local ahead_head = git_rev(clone, "HEAD")
	st = self_state(clone)
	assert(st.state == "ahead", "ahead state: " .. vim.inspect(st))
	local ahead_update =
		inst.update(compiled, nil, vim.tbl_extend("force", base, { self_dir = clone, force = true, self = true }))
	assert(ahead_update.self and ahead_update.self.state == "skipped-ahead", vim.inspect(ahead_update.self))
	assert(git_rev(clone, "HEAD") == ahead_head, "ahead update moved HEAD")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { three = true }\n")
	sh({ "git", "commit", "-qam", "three" }, upstream)
	sh({ "git", "fetch", "-q", "origin" }, clone)
	st = self_state(clone)
	assert(st.state == "diverged", "diverged state: " .. vim.inspect(st))

	-- An origin with no fetched remote-tracking ref cannot be compared and is never fetched by status/update.
	local noref = new_dir("self-status-noref")
	sh({ "git", "init", "-q", "-b", "main" }, noref)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, noref)
	sh({ "git", "config", "user.name", "yap tests" }, noref)
	write(vim.fs.joinpath(noref, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, noref)
	sh({ "git", "commit", "-qm", "one" }, noref)
	sh({ "git", "remote", "add", "origin", "file://" .. upstream }, noref)
	local noref_head = git_rev(noref, "HEAD")
	st = self_state(noref)
	assert(st and st.state == "no-remote-ref", vim.inspect(st))
	assert(st.branch == "main" and st.default_branch == "main", vim.inspect(st))
	local noref_opts = vim.tbl_extend("force", base, { self_dir = noref, force = true, self = true })
	local report = inst.update(compiled, nil, noref_opts)
	assert(report.self and report.self.state == "skipped-no-remote-ref", vim.inspect(report.self))
	assert(git_rev(noref, "HEAD") == noref_head, "no-remote-ref update moved HEAD")
	local remote_ref = vim
		.system({ "git", "-C", noref, "rev-parse", "--verify", "--quiet", "origin/main" }, { text = true })
		:wait()
	assert(remote_ref.code ~= 0, "no-remote-ref update fetched unexpectedly")

	-- No origin at all: self-update detection is absent, not an error.
	local noorigin = new_dir("self-status-noorigin")
	sh({ "git", "init", "-q", "-b", "main" }, noorigin)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, noorigin)
	sh({ "git", "config", "user.name", "yap tests" }, noorigin)
	write(vim.fs.joinpath(noorigin, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, noorigin)
	sh({ "git", "commit", "-qm", "one" }, noorigin)
	assert(selfmod.detect({ self_dir = noorigin }) == nil, "no-origin checkout was detected")
	local noorigin_opts = vim.tbl_extend("force", base, { self_dir = noorigin, force = true, self = true })
	assert(inst.status(compiled, noorigin_opts).self == nil, "no-origin status self not nil")
	assert(inst.update(compiled, nil, noorigin_opts).self == nil, "no-origin update self not nil")
end)

test("update: validates names/opts tables and update({}) is a no-op", function()
	local repo = make_repo("update-args", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-update-args"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "start/demo")
	local v1 = git_rev(dir, "HEAD")
	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { v = 'two' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "two" }, repo)
	local v2 = git_rev(repo, "HEAD")

	local function fails(fn, needle)
		local ok, err = pcall(fn)
		assert(not ok and tostring(err):find(needle, 1, true), tostring(err))
	end
	fails(function()
		return yap.update("demo")
	end, "names must be")
	fails(function()
		return yap.update({ "demo", 2 })
	end, "names must be")
	fails(function()
		return yap.update({ "demo", confirm = true })
	end, "pass plugin names as an array")
	fails(function()
		return yap.update({ confirm = true }, { force = true })
	end, "pass plugin names as an array")

	local noop = yap.update({})
	assert(#(noop.updated or {}) == 0 and #(noop.installed or {}) == 0, vim.inspect(noop))
	assert(git_rev(dir, "HEAD") == v1, "update({}) advanced a plugin")

	local updated = yap.update({ force = true, self = false })
	assert(#updated.updated == 1 and updated.updated[1].id == "demo", vim.inspect(updated))
	assert(git_rev(dir, "HEAD") == v2, "update(opts) did not update")
end)

test("update: self-update respects filters, offline mode and lockfile target", function()
	local upstream = new_dir("self-filter-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(new_dir("self-filter-clone"), "checkout")
	sh({ "git", "clone", "-q", upstream, clone })
	local initial = git_rev(clone, "HEAD")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	local tip = git_rev(upstream, "HEAD")

	local inst = require("yap.installer")
	local pack = new_dir("self-filter-pack")
	local base = { pack_dir = pack, lock_path = vim.fs.joinpath(pack, "yap-lock.json"), force = true }
	local local_dir = new_dir("self-filter-local")
	local compiled = {
		registry = { ["local"] = { id = "local", local_plugin = true, dir = local_dir } },
		order = {},
	}
	local function run(extra, names)
		return inst.update(compiled, names, vim.tbl_extend("force", base, extra or {}))
	end

	-- Default update() leaves yap's own checkout alone even when it is a clean default-branch clone.
	local report = run({ self_dir = clone })
	assert(report.self == nil, "default update checked self: " .. vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == initial, "default update moved self")

	-- A plugin-name filter excludes yap itself even when self-update is enabled.
	report = run({ self_dir = clone, self = true }, { "local" })
	assert(report.self == nil, "filtered plugin update touched self: " .. vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == initial, "filtered plugin update advanced self")
	assert(report.updated and #report.updated == 0 and #report.failed == 0, vim.inspect(report))

	-- Offline self-check skips without fetching or moving.
	report = run({ self_dir = clone, offline = true, self = true }, { "yap" })
	assert(report.self and report.self.state == "skipped-offline", vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == initial, "offline self-update moved HEAD")

	-- target = "lockfile" never advances yap itself, even when opted in.
	report = run({ self_dir = clone, target = "lockfile", self = true })
	assert(report.self == nil, "lockfile target touched self: " .. vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == initial, "lockfile target advanced self")

	-- `yap` is only a known filter target when self-update is enabled/detected.
	local ok, err = pcall(run, { self_dir = clone }, { "yap" })
	assert(not ok and tostring(err):find("unknown plugin"), tostring(err))
	ok, err = pcall(run, { self_dir = clone, self = false }, { "yap" })
	assert(not ok and tostring(err):find("unknown plugin"), tostring(err))

	-- With self = true and no filter, the clean default-branch clone fast-forwards.
	report = run({ self_dir = clone, self = true })
	assert(report.self and report.self.state == "updated", vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == tip, "self-update did not fast-forward")
end)

test("installer: update failure is isolated per plugin and preserves failed installs", function()
	local repo_good = make_repo("atomic-good", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local repo_bad = make_repo("atomic-bad", {
		{ tag = "v1.0.0", value = "alpha" },
		{ tag = "v1.1.0", value = "beta" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-atomic-update"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. repo_good, name = "good", version = "1.0.0" },
		{ url = "file://" .. repo_bad, name = "bad", version = "1.0.0" },
	}, opts)
	assert(#yap.sync().installed == 2, "initial install failed")
	local good_dir = vim.fs.joinpath(pack_dir, "start/good")
	local bad_dir = vim.fs.joinpath(pack_dir, "start/bad")
	local lock_before = vim.json.decode(read(lock_path))

	-- bad's build fails while good updates: bad keeps its old checkout and lock entry; good advances.
	yap.setup({
		{ url = "file://" .. repo_good, name = "good" },
		{ url = "file://" .. repo_bad, name = "bad", build = "exit 9" },
	}, opts)
	local report = yap.update(nil, { force = true, self = false })
	assert(#report.updated == 1 and report.updated[1].id == "good", vim.inspect(report))
	assert(#report.failed == 1 and report.failed[1].id == "bad", vim.inspect(report))
	assert(read(vim.fs.joinpath(good_dir, "lua/demo.lua")):find("two"), "good did not update")
	assert(read(vim.fs.joinpath(bad_dir, "lua/demo.lua")):find("alpha"), "failed bad update replaced checkout")
	local lock_after = vim.json.decode(read(lock_path))
	assert(lock_after.plugins.good.rev ~= lock_before.plugins.good.rev, "good lock entry not updated")
	assert(lock_after.plugins.bad.rev == lock_before.plugins.bad.rev, "failed bad lock entry changed")
	assert(lock_after.plugins.bad.src == lock_before.plugins.bad.src, "failed bad lock src changed")
	assert(#vim.fn.glob(vim.fs.joinpath(pack_dir, "start/*.yap-tmp-*"), false, true) == 0, "failed update left temp")
	assert(#vim.fn.glob(vim.fs.joinpath(pack_dir, "start/*.yap-old-*"), false, true) == 0, "failed update left backup")
end)

test("installer: sync source-switch failure is isolated and preserves the old checkout", function()
	local repo_a = make_repo("atomic-sync-a", { { tag = "v1.0.0", value = "alpha" } })
	local repo_b = make_repo("atomic-sync-b", { { tag = "v1.0.0", value = "beta" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-atomic-sync"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo_a, name = "flip" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "start/flip")
	local lock_before = read(lock_path)
	local missing_src = "file://" .. repo_a .. "-missing"

	-- flip switches to an unreachable source; fresh installs successfully in the same sync.
	yap.setup({
		{ url = missing_src, name = "flip" },
		{ url = "file://" .. repo_b, name = "fresh" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and report.installed[1] == "fresh", vim.inspect(report))
	assert(#report.failed == 1 and report.failed[1].id == "flip", vim.inspect(report))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("alpha"), "failed source switch replaced old checkout")
	assert(read(lock_path) ~= lock_before, "fresh install did not write lockfile")
	local lock = vim.json.decode(read(lock_path))
	local old = vim.json.decode(lock_before)
	assert(
		lock.plugins.flip.src == old.plugins.flip.src and lock.plugins.flip.rev == old.plugins.flip.rev,
		"failed flip lock entry changed"
	)
	assert(lock.plugins.fresh and lock.plugins.fresh.rev, "fresh lock entry missing")
	assert(read(vim.fs.joinpath(pack_dir, "start/fresh/lua/demo.lua")):find("beta"), "fresh did not install")
	assert(#vim.fn.glob(vim.fs.joinpath(pack_dir, "start/*.yap-tmp-*"), false, true) == 0, "failed sync left temp")
end)

test("git: helptags refuses a symlinked doc directory outside the checkout", function()
	local git = require("yap.git")
	local root = new_dir("helptags-root")
	local outside = new_dir("helptags-outside")
	write(vim.fs.joinpath(outside, "tags"), "SENTINEL")
	write(vim.fs.joinpath(outside, "demo.txt"), "*demo.txt*\tdemo\n")
	local doc = vim.fs.joinpath(root, "doc")
	vim.fn.mkdir(doc, "p")
	write(vim.fs.joinpath(doc, "demo.txt"), "*demo.txt*\tdemo\n")
	git.helptags(root)
	assert(read(vim.fs.joinpath(doc, "tags")):find("demo.txt", 1, true), "real doc tags were not generated")
	vim.fn.delete(doc, "rf")
	assert(vim.uv.fs_symlink(outside, doc), "could not create doc symlink")
	git.helptags(root)
	assert(read(vim.fs.joinpath(outside, "tags")) == "SENTINEL", "helptags followed doc symlink outside checkout")
end)

test("git: ambient git environment cannot redirect or dirty operations", function()
	local git = require("yap.git")
	local selfmod = require("yap.internal.self")
	local repo = make_repo("git-env-src", { { tag = "v1.0.0", value = "one" } })
	local clone = vim.fs.joinpath(new_dir("git-env-clone-parent"), "clone")
	sh({ "git", "clone", "-q", repo, clone })
	local index = vim.fs.joinpath(new_dir("git-env-index"), "index")
	local objects = new_dir("git-env-objects")
	local other = new_dir("git-env-other")
	sh({ "git", "init", "-q", "-b", "main" }, other)
	with_env({ GIT_INDEX_FILE = index }, function()
		local ok, err = pcall(git.verify, repo)
		assert(ok, "verify leaked GIT_INDEX_FILE: " .. tostring(err))
		local st = selfmod.state(clone)
		assert(st.state == "up-to-date", "self.state leaked GIT_INDEX_FILE: " .. vim.inspect(st))
	end)
	with_env({ GIT_OBJECT_DIRECTORY = objects, GIT_INDEX_FILE = index }, function()
		local ok, err = pcall(git.verify, repo)
		assert(ok, "verify leaked GIT_OBJECT_DIRECTORY: " .. tostring(err))
	end)
	with_env({ GIT_DIR = vim.fs.joinpath(other, ".git") }, function()
		local res = git.run({ "rev-parse", "--absolute-git-dir" }, { cwd = repo })
		assert(
			res.code == 0 and vim.uv.fs_realpath(res.stdout) == vim.uv.fs_realpath(vim.fs.joinpath(repo, ".git")),
			"git.run leaked GIT_DIR: " .. vim.inspect(res)
		)
	end)
	with_env(git_config_env({ { "protocol.file.allow", "always" } }), function()
		local res = git.run({ "config", "--get", "protocol.file.allow" }, { cwd = repo })
		assert(res.code == 0 and res.stdout == "always", "GIT_CONFIG_COUNT was cleared: " .. vim.inspect(res))
	end)

	-- Ambient one-shot config must not inject executable hooks or hide untracked files; only protocol allow entries
	-- survive, and they still work alongside dropped entries.
	local sentinel = vim.fs.joinpath(new_dir("git-env-fsmonitor"), "ran")
	local hook = vim.fs.joinpath(new_dir("git-env-hook"), "fsmonitor")
	write(hook, "#!/bin/sh\ntouch '" .. sentinel .. "'\nexit 1\n")
	assert(vim.uv.fs_chmod(hook, 493), "could not make fsmonitor hook executable")
	write(vim.fs.joinpath(repo, "untracked.txt"), "new\n")
	with_env(
		git_config_env({
			{ "protocol.file.allow", "always" },
			{ "core.fsmonitor", hook },
			{ "status.showUntrackedFiles", "no" },
		}),
		function()
			local status = git.run({ "status", "--porcelain" }, { cwd = repo })
			assert(
				status.code == 0 and status.stdout:find("untracked.txt", 1, true),
				"ambient status.showUntrackedFiles leaked: " .. vim.inspect(status)
			)
			assert(vim.uv.fs_stat(sentinel) == nil, "ambient core.fsmonitor command was executed")
			local res = git.run({ "config", "--get", "protocol.file.allow" }, { cwd = repo })
			assert(res.code == 0 and res.stdout == "always", "safe protocol config was dropped: " .. vim.inspect(res))
			local fsmonitor = git.run({ "config", "--get", "core.fsmonitor" }, { cwd = repo })
			assert(
				fsmonitor.code ~= 0 and fsmonitor.stdout == "",
				"ambient core.fsmonitor config leaked: " .. vim.inspect(fsmonitor)
			)
		end
	)
end)

test("git: ref resolution rejects option-like refs and uses tag/remote namespaces", function()
	local git = require("yap.git")
	local repo = make_repo("git-ref-src", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(repo, "lua/demo.lua"), 'return { v = "two" }\n')
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "two" }, repo)
	local tag_rev = git_rev(repo, "refs/tags/v1.0.0")
	local head_rev = git_rev(repo, "HEAD")
	sh({ "git", "branch", "v1.0.0", "HEAD" }, repo)
	sh({ "git", "branch", "feature", "HEAD" }, repo)
	assert(tag_rev ~= head_rev, "fixture tag and branch unexpectedly point at the same commit")
	local rev, label = git.resolve({ id = "demo", tag = "v1.0.0" }, repo)
	assert(rev == tag_rev and label == "v1.0.0", "tag resolution used the wrong namespace: " .. tostring(rev))
	local commit_rev = git.resolve({ id = "demo", commit = head_rev:sub(1, 8) }, repo)
	assert(commit_rev == head_rev, "short commit hash did not resolve: " .. tostring(commit_rev))
	for _, entry in ipairs({
		{ id = "demo", tag = "--all" },
		{ id = "demo", tag = "v1.0.0~0" },
		{ id = "demo", tag = "v1.0.0^{}" },
		{ id = "demo", commit = "--all" },
		{ id = "demo", commit = "HEAD~1" },
		{ id = "demo", commit = "main^{/two}" },
		{ id = "demo", commit = ".." },
		{ id = "demo", commit = head_rev .. ".." .. tag_rev },
		{ id = "demo", branch = "--all" },
		{ id = "demo", branch = "main~1" },
		{ id = "demo", branch = "main^{/two}" },
		{ id = "demo", branch = "main..other" },
		{ id = "demo", branch = "main@{0}" },
	}) do
		local ok, err = pcall(git.resolve, entry, repo)
		assert(not ok, "invalid ref expression was accepted: " .. vim.inspect(entry) .. " -> " .. tostring(err))
	end
	for _, locked in ipairs({ "--all", "HEAD~1", "main@{0}", "..", head_rev .. ".." .. tag_rev }) do
		local ok = pcall(git.resolve, { id = "demo" }, repo, { locked_rev = locked })
		assert(not ok, "invalid locked rev was accepted: " .. locked)
	end
	local locked_rev = git.resolve({ id = "demo" }, repo, { locked_rev = head_rev })
	assert(locked_rev == head_rev, "exact locked rev did not resolve: " .. tostring(locked_rev))
	local clone = vim.fs.joinpath(new_dir("git-ref-clone-parent"), "clone")
	sh({ "git", "clone", "-q", repo, clone })
	local branch_rev, branch_label = git.resolve({ id = "demo", branch = "feature" }, clone)
	assert(branch_rev == head_rev and branch_label == "feature", "branch resolution failed: " .. tostring(branch_rev))

	-- Local-only tags survive fetch; remote tag additions and moves are still picked up. A tag deleted upstream remains
	-- stale locally (the tradeoff for not using --prune-tags).
	sh({ "git", "-C", clone, "tag", "local-only", tag_rev })
	sh({ "git", "tag", "-f", "v1.0.0", "HEAD" }, repo)
	sh({ "git", "tag", "v2.0.0", "HEAD" }, repo)
	git.fetch(clone)
	assert(vim.tbl_contains(git.tags(clone), "local-only"), "fetch deleted a local-only tag")
	assert(git_rev(clone, "refs/tags/v1.0.0") == head_rev, "fetch did not update a moved remote tag")
	assert(git_rev(clone, "refs/tags/v2.0.0") == head_rev, "fetch did not fetch a new remote tag")
	sh({ "git", "tag", "-d", "v1.0.0" }, repo)
	git.fetch(clone)
	assert(vim.tbl_contains(git.tags(clone), "local-only"), "fetch deleted a local-only tag after remote delete")
	assert(vim.tbl_contains(git.tags(clone), "v1.0.0"), "deleted remote tag unexpectedly pruned")
	assert(git.remote_url(clone) == repo, "remote_url mismatch: " .. tostring(git.remote_url(clone)))
	assert(git.remote_url(new_dir("git-ref-no-remote")) == nil, "remote_url returned a URL without origin")
end)

test("git: is_partial parses config case-insensitively and handles worktree .git files", function()
	local git = require("yap.git")
	local root = new_dir("is-partial-config")
	local config = vim.fs.joinpath(root, ".git/config")
	local function check(text, want, msg)
		write(config, text)
		assert(git.is_partial(root) == want, msg)
	end
	check('[remote "origin"]\n\tPromisor = TRUE\n', true, "case-insensitive promisor not detected")
	check('[remote "origin"]\n\tPartialCloneFilter = BLOB:NONE\n', true, "case-insensitive filter not detected")
	check('[remote "origin"]\n\tpromisor = false\n', false, "false promisor treated as partial")
	check('# [remote "origin"]\n# promisor = true\n', false, "commented promisor treated as partial")
	check("[alias]\n\tpromisor = true\n", false, "unrelated promisor key treated as partial")
	check("[extensions]\n\tPartialClone = origin\n", true, "extensions.partialclone not detected")
	check("[remote.origin]\n\tpromisor = true\n", true, "legacy dotted section not detected")
	check("[remote.origin] partialclonefilter = blob:none\n", true, "legacy dotted same-line filter not detected")
	check('[remote "origin"] promisor = true\n', true, "same-line section not detected")
	check("[alias] promisor = true\n", false, "same-line unrelated key treated as partial")
	check("[extensions] partialclone = origin\n", true, "same-line extensions.partialclone not detected")
	check('[remote "origin"] promisor = false\n', false, "same-line false promisor treated as partial")

	local repo = make_repo("is-partial-worktree-src", { { tag = "v1.0.0", value = "one" } })
	local wt = vim.fs.joinpath(new_dir("is-partial-worktree-parent"), "wt")
	sh({ "git", "worktree", "add", "-q", "-b", "wt", wt }, repo)
	assert(read(vim.fs.joinpath(wt, ".git")):find("^gitdir:"), "fixture worktree .git is not a file")
	assert(not git.is_partial(wt), "clean worktree reported partial")
	sh({ "git", "config", "remote.origin.promisor", "true" }, repo)
	assert(git.is_partial(wt), "worktree did not read common config")
	sh({ "git", "config", "--unset", "remote.origin.promisor" }, repo)
	local pack = vim.fs.joinpath(repo, ".git/objects/pack")
	vim.fn.mkdir(pack, "p")
	write(vim.fs.joinpath(pack, "fixture.promisor"), "")
	assert(git.is_partial(wt), "worktree did not read common promisor packs")

	local rel = new_dir("is-partial-relative")
	local sub = vim.fs.joinpath(rel, "checkout")
	local gitdir = vim.fs.joinpath(rel, "gitdir")
	write(vim.fs.joinpath(gitdir, "config"), '[remote "origin"]\n\tpromisor = true\n')
	write(vim.fs.joinpath(sub, ".git"), "gitdir: ../gitdir\n")
	assert(git.is_partial(sub), "relative .git file was not resolved")
end)

test("git: local clone from existing does not inherit objects/info/alternates", function()
	local git = require("yap.git")
	local base = make_repo("alternates-base", { { tag = "v1.0.0", value = "one" } })
	local existing = vim.fs.joinpath(new_dir("alternates-existing-parent"), "existing")
	sh({ "git", "clone", "-q", "--shared", base, existing })
	assert(vim.uv.fs_stat(vim.fs.joinpath(existing, ".git/objects/info/alternates")), "fixture lacks alternates")
	local dest = vim.fs.joinpath(new_dir("alternates-dest-parent"), "dest")
	git.clone("file://" .. base, dest, { existing = existing })
	assert(
		vim.uv.fs_stat(vim.fs.joinpath(dest, ".git/objects/info/alternates")) == nil,
		"local clone propagated objects/info/alternates"
	)

	local http_existing = vim.fs.joinpath(new_dir("alternates-http-existing-parent"), "existing")
	sh({ "git", "clone", "-q", base, http_existing })
	local http_alt = vim.fs.joinpath(http_existing, ".git/objects/info/http-alternates")
	write(http_alt, "http://example.invalid/objects\n")
	local http_dest = vim.fs.joinpath(new_dir("alternates-http-dest-parent"), "dest")
	git.clone("file://" .. base, http_dest, { existing = http_existing })
	assert(
		vim.uv.fs_stat(vim.fs.joinpath(http_dest, ".git/objects/info/http-alternates")) == nil,
		"local clone propagated objects/info/http-alternates"
	)

	vim.fn.rename(base, base .. ".gone")
	vim.fn.rename(existing, existing .. ".gone")
	local rev = git.rev(dest, "HEAD")
	git.checkout(dest, rev)
	assert(read(vim.fs.joinpath(dest, "lua/demo.lua")):find("one", 1, true), "clone lost objects after source removal")
end)

test("installer: update from an alternates checkout keeps remote-tracking ref objects", function()
	local git = require("yap.git")
	local repo = make_repo("alternates-update-src", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("alternates-update-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", version = "1.0.0" } }, opts)
	local first = yap.sync()
	assert(#first.installed == 1 and #first.failed == 0, vim.inspect(first))
	local dir = vim.fs.joinpath(pack_dir, "start/demo")
	vim.fn.delete(dir, "rf")
	sh({ "git", "clone", "-q", "--shared", "--no-checkout", repo, dir })
	sh({ "git", "-C", dir, "remote", "set-url", "origin", url })
	local v10 = git_rev(repo, "refs/tags/v1.0.0")
	sh({ "git", "-C", dir, "checkout", "-q", v10 })
	assert(vim.uv.fs_stat(vim.fs.joinpath(dir, ".git/objects/info/alternates")), "fixture lacks alternates")

	write(vim.fs.joinpath(repo, "lua/demo.lua"), 'return { v = "three" }\n')
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "three" }, repo)
	local tip = git_rev(repo, "HEAD")
	yap.setup({ { url = url, name = "demo" } }, opts)
	local report = yap.update(nil, { force = true, self = false })
	assert(#report.updated == 1 and #report.failed == 0, vim.inspect(report))
	assert(git_rev(dir, "HEAD") == tip, "update did not advance from alternates checkout")
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("three", 1, true), "updated files missing")
	assert(
		vim.uv.fs_stat(vim.fs.joinpath(dir, ".git/objects/info/alternates")) == nil,
		"updated clone kept alternates dependency"
	)
	vim.fn.rename(repo, repo .. ".gone")
	assert(git.rev(dir, "HEAD") == tip, "updated checkout lost remote-tracking object after source removal")
end)

test("self: apply revalidates branch, clean tree and expected HEAD", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-apply-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(new_dir("self-apply-clone-parent"), "clone")
	sh({ "git", "clone", "-q", upstream, clone })
	sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
	sh({ "git", "config", "user.name", "yap tests" }, clone)
	local initial = git_rev(clone, "HEAD")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	local tip = git_rev(upstream, "HEAD")
	local change = selfmod.check(clone)
	assert(
		change.state == "update-available" and change.old == initial and change.new == tip and change.branch == "main",
		vim.inspect(change)
	)

	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { dirty = true }\n")
	local ok, err = pcall(selfmod.apply, clone, "main", initial)
	assert(not ok and tostring(err):find("clean", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == initial, "apply moved a dirty checkout")
	sh({ "git", "checkout", "-q", "--", "lua/yap/init.lua" }, clone)

	sh({ "git", "checkout", "-qb", "feature" }, clone)
	ok, err = pcall(selfmod.apply, clone, "main", initial)
	assert(not ok and tostring(err):find("branch", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == initial, "apply moved an off-branch checkout")
	sh({ "git", "checkout", "-q", "main" }, clone)

	write(vim.fs.joinpath(clone, "local-note.lua"), "local\n")
	sh({ "git", "add", "-A" }, clone)
	sh({ "git", "commit", "-qm", "local" }, clone)
	local moved = git_rev(clone, "HEAD")
	ok, err = pcall(selfmod.apply, clone, "main", initial)
	assert(not ok and tostring(err):find("HEAD", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == moved, "apply moved a checkout whose HEAD changed")
	sh({ "git", "reset", "-q", "--hard", initial }, clone)

	ok, err = pcall(selfmod.apply, clone, "main", initial, string.rep("0", 40))
	assert(not ok and tostring(err):find("expected", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == initial, "apply moved a checkout with wrong expected target")

	-- Remote advances after check: apply must refuse the stale expected_new target.
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { three = true }\n")
	sh({ "git", "commit", "-qam", "three" }, upstream)
	local tip2 = git_rev(upstream, "HEAD")
	sh({ "git", "fetch", "-q", "origin" }, clone)
	ok, err = pcall(selfmod.apply, clone, "main", initial, tip)
	assert(not ok and tostring(err):find("changed", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == initial, "apply ignored a moved remote target")

	local old, new = selfmod.apply(clone, "main", initial, tip2)
	assert(old == initial and new == tip2 and git_rev(clone, "HEAD") == tip2, "apply did not fast-forward")
end)

test("self: detect ignores vendored yap inside an enclosing parent repository", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-nested-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	local nested_file = vim.fs.joinpath(upstream, "vendor/yap/lua/yap/init.lua")
	write(nested_file, "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local parent = vim.fs.joinpath(new_dir("self-nested-parent"), "parent")
	sh({ "git", "clone", "-q", upstream, parent })
	local nested = vim.fs.joinpath(parent, "vendor/yap")
	local initial = git_rev(parent, "HEAD")
	write(nested_file, "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	assert(git_rev(upstream, "HEAD") ~= initial, "fixture did not advance upstream")

	assert(selfmod.detect({ self_dir = nested }) == nil, "vendored yap bound to enclosing parent repo")
	local inst = require("yap.installer")
	local pack = new_dir("self-nested-pack")
	local compiled = { registry = {}, order = {} }
	local opts = {
		pack_dir = pack,
		lock_path = vim.fs.joinpath(pack, "yap-lock.json"),
		self_dir = nested,
		force = true,
	}
	assert(inst.status(compiled, opts).self == nil, "status reported self for nested yap")
	local report = inst.update(compiled, nil, opts)
	assert(report.self == nil, "update touched nested yap: " .. vim.inspect(report.self))
	assert(git_rev(parent, "HEAD") == initial, "self-update fast-forwarded enclosing parent repository")
end)

test("git/self: .git/HEAD symref path traversal is rejected", function()
	local git = require("yap.git")
	local selfmod = require("yap.internal.self")
	local parent = new_dir("head-traversal-parent")
	local repo = vim.fs.joinpath(parent, "repo")
	vim.fn.mkdir(repo, "p")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "one" }, repo)
	local sentinel = string.rep("a", 40)
	write(vim.fs.joinpath(parent, "outside"), sentinel .. "\n")
	write(vim.fs.joinpath(repo, ".git/HEAD"), "ref: refs/heads/../../../../outside\n")
	local ok, res = pcall(git.head, repo)
	assert(not ok, "HEAD traversal resolved outside file: " .. tostring(res))
	local st = selfmod.state(repo)
	assert(st.state == "error", "self.state did not reject invalid HEAD: " .. vim.inspect(st))
	local apply_ok, apply_err = pcall(selfmod.apply, repo, "../../../../outside", sentinel)
	assert(not apply_ok and tostring(apply_err):find("branch", 1, true), tostring(apply_err))
end)

test("self: state contains git errors instead of throwing", function()
	local selfmod = require("yap.internal.self")
	local repo = make_repo("self-state-error-src", { { tag = "v1.0.0", value = "one" } })
	vim.fn.delete(vim.fs.joinpath(repo, ".git/objects"), "rf")
	local ok, st = pcall(selfmod.state, repo)
	assert(ok, "self.state threw: " .. tostring(st))
	assert(st.state == "error" and st.error ~= nil, "self.state did not report error: " .. vim.inspect(st))
	local check = selfmod.check(repo)
	assert(check.state == "skipped-error", "check did not skip error state: " .. vim.inspect(check))
end)

test("git: run_parallel raises when wait times out", function()
	local git = require("yap.git")
	local original = vim.wait
	local waited = false
	vim.wait = function()
		waited = true
		return false
	end
	local saved_co
	local ran_later = false
	local ok, err = pcall(git.run_parallel, {
		function()
			saved_co = coroutine.running()
			coroutine.yield()
		end,
		function()
			ran_later = true
		end,
	}, 1)
	vim.wait = original
	assert(waited, "run_parallel did not wait")
	assert(not ok and tostring(err):find("timed out", 1, true), "timeout error missing: " .. tostring(err))
	assert(saved_co, "timed-out task did not yield")
	local resumed, resume_err = coroutine.resume(saved_co)
	assert(resumed, "could not resume timed-out worker: " .. tostring(resume_err))
	assert(not ran_later, "timed-out worker ran a later task")
end)
