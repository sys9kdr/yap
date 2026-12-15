--- yap test suite. Run with:  nvim -l tests/run.lua
---
--- Everything is local: repositories are created under a temporary directory, so the suite never touches the network.
--- Startup/lazy behaviour runs in child Neovim processes because the ordering it tests only exists during real startup.
local source = debug.getinfo(1, "S").source:sub(2)
local ROOT = vim.fn.fnamemodify(source, ":p:h:h")
vim.opt.rtp:append(ROOT)

local yap = require("yap")

local TMP = vim.fs.joinpath(vim.fn.stdpath("cache"), "yap-tests-" .. tostring(vim.uv.os_getpid()))
vim.fn.delete(TMP, "rf")
vim.fn.mkdir(TMP, "p")

local tests = {}
local function test(name, fn)
	tests[#tests + 1] = { name = name, fn = fn }
end

local function sh(cmd, cwd)
	local res = vim.system(cmd, { cwd = cwd, text = true }):wait()
	if res.code ~= 0 then
		error(
			("%s failed (%d):\n%s\n%s"):format(table.concat(cmd, " "), res.code or -1, res.stdout or "", res.stderr or ""),
			0
		)
	end
	return res.stdout or ""
end

local function write(path, content)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(vim.split(content, "\n"), path)
end

local function read(path)
	return table.concat(vim.fn.readfile(path), "\n")
end

local counter = 0
local function new_dir(label)
	counter = counter + 1
	local dir = vim.fs.joinpath(TMP, ("%03d-%s"):format(counter, label))
	vim.fn.delete(dir, "rf")
	vim.fn.mkdir(dir, "p")
	return dir
end

--- Create a git repository with one file changed per version: `versions = { {tag="v1.0.0", value="one"}, ... }`.
local function make_repo(label, versions)
	local dir = new_dir(label)
	sh({ "git", "init", "-q", "-b", "main" }, dir)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, dir)
	sh({ "git", "config", "user.name", "yap tests" }, dir)
	for _, version in ipairs(versions) do
		write(vim.fs.joinpath(dir, "lua/demo.lua"), ("return { v = %q }"):format(version.value))
		write(
			vim.fs.joinpath(dir, "plugin/demo.lua"),
			("vim.g.demo_plugin = (vim.g.demo_plugin or 0) + 1\nvim.g.demo_version = %q"):format(version.value)
		)
		write(vim.fs.joinpath(dir, "after/plugin/demo.lua"), "vim.g.demo_after = (vim.g.demo_after or 0) + 1\n")
		sh({ "git", "add", "-A" }, dir)
		sh({ "git", "commit", "-qm", version.tag }, dir)
		sh({ "git", "tag", version.tag }, dir)
	end
	return dir
end

--- A local directory plugin (no git), for startup source-order tests.
local function make_local_plugin(label, order)
	local dir = new_dir(label)
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		("vim.g.order = (vim.g.order or '') .. %q\nvim.api.nvim_create_user_command('LocalCmd', function() vim.g.local_ran = true end, { force = true })\n"):format(
			order
		)
	)
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.local_after = (vim.g.local_after or 0) + 1\n")
	write(vim.fs.joinpath(dir, "lua/localmod.lua"), "return { ok = true }\n")
	return dir
end

local function setup_opts(pack_dir, extra)
	return vim.tbl_extend("force", {
		pack_dir = pack_dir,
	}, extra or {})
end

local function run_child(label, pre, body, argv)
	local init = vim.fs.joinpath(TMP, label .. "-init.lua")
	write(
		init,
		table.concat({
			("vim.opt.rtp:append(%q)"):format(ROOT),
			"vim.opt.swapfile = false",
			"local yap = require('yap')",
			pre or "",
			"vim.api.nvim_create_autocmd('VimEnter', { callback = function()",
			"  local ok, err = pcall(function()",
			body,
			"  end)",
			"  if ok then",
			"    print('CHILD_OK')",
			"    vim.cmd('qa!')",
			"  else",
			"    print('CHILD_FAIL: ' .. tostring(err))",
			"    vim.cmd('cq')",
			"  end",
			"end })",
		}, "\n")
	)
	local cmd = { "nvim", "--headless", "-u", init, "-i", "NONE" }
	if argv then
		vim.list_extend(cmd, argv)
	end
	local res = vim.system(cmd, { text = true, timeout = 60000 }):wait()
	assert(
		res.code == 0,
		("child %s failed (%d)\nstdout:\n%s\nstderr:\n%s"):format(label, res.code or -1, res.stdout or "", res.stderr or "")
	)
end

---------------------------------------------------------------------------
-- Specification / planner
---------------------------------------------------------------------------

test("compile: identity, package kind and routes", function()
	local compiled = yap.compile({
		{ "author/start-plugin.nvim" },
		{ "author/lazy-plugin", name = "lazy", cmd = "LazyCmd", event = "User YapTest", ft = "lua" },
		{ "author/parent", dependencies = { "author/eager-dep", { "author/forced-opt-dep", lazy = true } } },
	})
	local start = compiled.registry["start-plugin.nvim"]
	assert(start, "identity keeps the repository basename")
	assert(start.eager == true and start.pack_kind == "start", "plugin without triggers is start/eager")
	local lazy = compiled.registry.lazy
	assert(lazy.eager == false and lazy.pack_kind == "opt", "triggered plugin is opt")
	assert(compiled.registry["eager-dep"].pack_kind == "start", "dep of eager plugin uses start/")
	assert(compiled.registry["forced-opt-dep"].pack_kind == "opt", "lazy=true dep stays opt/")
	assert(vim.tbl_contains(compiled.routes.cmds.LazyCmd, "lazy"))
	assert(vim.tbl_contains(compiled.routes.fts.lua, "lazy"))
	-- compile exposes no sorted `order` anymore: only the installer sorts (for lockfile/install order), asserted by
	-- the lock-determinism test. compile keeps spec insertion order.
	assert(vim.tbl_count(compiled.registry) == 5, "registry holds every spec")
end)

test("compile: duplicate identity is rejected", function()
	local ok, err = pcall(yap.compile, {
		{ "author/a", name = "same" },
		{ "author/b", name = "same" },
	})
	assert(not ok and tostring(err):find("duplicate"), tostring(err))
end)

test("compile: circular dependency is rejected", function()
	local ok, err = pcall(yap.compile, {
		{ "author/a", name = "a", dependencies = { "b" } },
		{ "author/b", name = "b", dependencies = { "a" } },
	})
	assert(not ok and tostring(err):find("circular"), tostring(err))
end)

test("compile: glob characters in a name are rejected", function()
	local ok, err = pcall(yap.compile, { { "author/a", name = "bad*name" } })
	assert(not ok and tostring(err):find("glob"), tostring(err))
end)

---------------------------------------------------------------------------
-- Installer / lockfile
---------------------------------------------------------------------------

test("installer: locked install, update, rollback, clean and lock determinism", function()
	local repo = make_repo("demo", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-installer"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)

	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0", lazy = true } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	local install_dir = vim.fs.joinpath(pack_dir, "opt", "demo")
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("one"), "installed at the pinned version")

	local lock1 = read(lock_path)
	local locked_rev = vim.json.decode(lock1).plugins.demo.rev
	assert(locked_rev, "lockfile records a revision")
	assert(yap.status().plugins[1].state == "ok", "status is not ok")

	-- Manifest is precomputed at install time with main module and after/plugin scripts.
	local manifest = vim.json.decode(read(vim.fs.joinpath(pack_dir, ".yap-manifest.json")))
	assert(manifest.plugins.demo and manifest.plugins.demo.main == "demo", vim.inspect(manifest))
	assert(
		manifest.plugins.demo.after_files and manifest.plugins.demo.after_files[1] == "after/plugin/demo.lua",
		vim.inspect(manifest)
	)

	-- No-op sync neither reports false repairs nor rewrites the lockfile.
	local noop = yap.sync()
	assert(#noop.installed == 0 and #noop.repaired == 0 and #noop.failed == 0, vim.inspect(noop))
	assert(read(lock_path) == lock1, "no-op sync does not rewrite lockfile")

	-- Deleting the checkout and syncing again must restore the locked revision, not the newest one.
	vim.fn.delete(install_dir, "rf")
	assert(yap.sync().installed[1] == "demo", "sync did not reinstall the locked plugin")
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("one"), "sync respects the lockfile revision")
	assert(read(lock_path) == lock1, "sync does not rewrite an unchanged lockfile")

	-- Relax the constraint; update advances to the default branch.
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	local updated = yap.update(nil, { force = true, self = false })
	assert(#updated.updated == 1, vim.inspect(updated))
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("two"), "update advanced the checkout")
	local rev_after_update = yap.status().plugins[1].rev
	local lock2 = read(lock_path)
	assert(lock2 ~= lock1, "update wrote the new revision")

	-- A failing build must not replace the previous installation.
	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0", build = "exit 7", lazy = true } }, opts)
	local failed = yap.update(nil, { force = true, self = false })
	assert(#failed.failed == 1 and #failed.updated == 0, vim.inspect(failed))
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("two"), "failed update preserved the old checkout")
	assert(yap.status().plugins[1].rev == rev_after_update, "failed update kept the old HEAD")

	-- clean removes declared-then-removed plugins, never unmanaged directories.
	local foreign = vim.fs.joinpath(pack_dir, "start", "not-yours")
	write(vim.fs.joinpath(foreign, "marker"), "keep me")
	local local_dir = make_local_plugin("local-clean", "L")
	yap.setup({ { dir = local_dir, name = "local-clean" } }, opts)
	local cleaned = yap.clean()
	assert(vim.tbl_contains(cleaned.removed, "demo"), vim.inspect(cleaned))
	assert(vim.fn.isdirectory(install_dir) == 0, "removed the managed checkout")
	assert(vim.fn.isdirectory(foreign) == 1, "left an unmanaged directory alone")
	assert(#yap.status().stale == 0, "lockfile no longer lists the removed plugin")

	-- update() on a missing plugin installs it at the declared constraint instead of skipping it.
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	local reinstalled = yap.update(nil, { force = true, self = false })
	assert(vim.tbl_contains(reinstalled.installed, "demo"), vim.inspect(reinstalled))
	assert(read(vim.fs.joinpath(pack_dir, "start/demo/lua/demo.lua")):find("two"), "installed the newest revision")
end)

test("install: a Lua build function sees the plugin on 'runtimepath'", function()
	local repo = make_repo("demo", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-buildfn"), "pack", "yap")
	local opts = setup_opts(pack_dir)

	yap.setup({
		{
			url = "file://" .. repo,
			name = "demo",
			lazy = true,
			build = function()
				vim.g.buildfn_main = require("demo").v
				vim.g.buildfn_sourced = vim.g.demo_plugin
			end,
		},
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(vim.g.buildfn_main == "one", "the build function could not require the plugin")
	assert(vim.g.buildfn_sourced == 1, "the build did not source the plugin/ files")
	assert(
		not table.concat(vim.api.nvim_list_runtime_paths(), "\n"):find("yap%-tmp"),
		"the temporary checkout stayed on runtimepath"
	)
	package.loaded["demo"] = nil

	-- A failing Lua build must abort installation: nothing swapped in, nothing locked.
	local pack2 = vim.fs.joinpath(new_dir("pack-buildfail"), "pack", "yap")
	yap.setup({
		{
			url = "file://" .. repo,
			name = "demo",
			lazy = true,
			build = function()
				error("boom")
			end,
		},
	}, setup_opts(pack2))
	local failed = yap.sync()
	assert(#failed.failed == 1 and #failed.installed == 0, vim.inspect(failed))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack2, "opt", "demo")) == 0, "a failed build must not swap in")
end)

test("installer: switching sources reinstalls from the new source", function()
	local a = make_repo("source-a", { { tag = "v1.0.0", value = "alpha" } })
	local b = make_repo("source-b", { { tag = "v1.0.0", value = "beta" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-source"), "pack", "yap")
	local opts = setup_opts(pack_dir)

	yap.setup({ { url = "file://" .. a, name = "flip" } }, opts)
	yap.sync()
	assert(read(vim.fs.joinpath(pack_dir, "start/flip/lua/demo.lua")):find("alpha"))

	yap.setup({ { url = "file://" .. b, name = "flip" } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1, vim.inspect(report))
	assert(read(vim.fs.joinpath(pack_dir, "start/flip/lua/demo.lua")):find("beta"), "reinstalled from the new source")
end)

test("installer: start/opt relocation and lockfile-target revert", function()
	local repo = make_repo("relocate", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
		{ tag = "v1.2.0", value = "three" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-relocate"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)

	-- Pin the first install so the lockfile records v1.0.0.
	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0" } }, opts)
	yap.sync()
	local start_dir = vim.fs.joinpath(pack_dir, "start/demo")
	local opt_dir = vim.fs.joinpath(pack_dir, "opt/demo")
	assert(vim.fn.isdirectory(start_dir) == 1, "eager install goes to start")
	local lock_v1 = read(lock_path)

	-- Adding a trigger moves the same checkout to opt without fetching.
	yap.setup({ { url = "file://" .. repo, name = "demo", cmd = "DemoCmd" } }, opts)
	local moved = yap.sync()
	assert(#moved.installed == 0 and #moved.failed == 0, vim.inspect(moved))
	assert(vim.fn.isdirectory(start_dir) == 0 and vim.fn.isdirectory(opt_dir) == 1, "moved start -> opt")
	assert(read(vim.fs.joinpath(opt_dir, "lua/demo.lua")):find("one"), "relocation preserves the checkout")

	-- Removing the trigger moves it back to start.
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()
	assert(vim.fn.isdirectory(start_dir) == 1 and vim.fn.isdirectory(opt_dir) == 0, "moved opt -> start")

	-- Update to the newest revision, then restore the old lockfile and revert to it.
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.update(nil, { force = true, self = false }).updated == 1, "update did not advance")
	assert(read(vim.fs.joinpath(start_dir, "lua/demo.lua")):find("three"))
	local rev_latest = yap.status().plugins[1].rev

	write(lock_path, lock_v1)
	local reverted = yap.update(nil, { target = "lockfile", force = true })
	assert(#reverted.updated == 1, vim.inspect(reverted))
	assert(read(vim.fs.joinpath(start_dir, "lua/demo.lua")):find("one"), "reverted to the old lockfile revision")
	assert(yap.status().plugins[1].rev ~= rev_latest, "revision did not change")
	assert(yap.status().plugins[1].state == "ok", "lockfile was rewritten to the reverted revision")
end)

---------------------------------------------------------------------------
-- Startup and lazy activation (child Neovim processes)
---------------------------------------------------------------------------

test("startup: local start package sources once, config sees plugin and after files", function()
	local dir = make_local_plugin("local-start", "S")
	run_child(
		"local-start",
		("yap.setup({ { dir = %q, name = 'local-start', config = function() vim.g.local_config = (vim.g.local_config or 0) + 1; vim.g.local_config_order = vim.g.order; vim.g.local_config_after = vim.g.local_after end } })"):format(
			dir
		),
		table.concat({
			"assert(vim.g.order == 'S', 'plugin order ' .. tostring(vim.g.order))",
			"assert(vim.g.local_after == 1, 'after count ' .. tostring(vim.g.local_after))",
			"assert(vim.g.local_config == 1, 'config count ' .. tostring(vim.g.local_config))",
			"assert(vim.g.local_config_order == 'S', 'config ran before plugin/: ' .. tostring(vim.g.local_config_order))",
			"assert(vim.g.local_config_after == 1, 'config ran before after/plugin/: ' .. tostring(vim.g.local_config_after))",
			"assert(vim.fn.exists(':LocalCmd') == 2, 'plugin command missing')",
		}, "\n")
	)
end)

test("startup: init runs inside setup(), before the plugin round and config", function()
	-- lazy.nvim users disable netrw with `vim.g.loaded_netrw` guards that must land before Neovim's
	-- startup plugin round sources `runtime/plugin/netrwPlugin.vim`. yap runs `init` synchronously in
	-- setup(), so a global set there is visible to plugin/ files sourced in that round; `config` runs
	-- after its own plugin/ and after/plugin/ files (load-relative) and sees it too. Locks both halves.
	local dir = new_dir("guard-order")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.seq = (vim.g.seq or '') .. 'p'\nvim.g.guard_at_plugin = tostring(vim.g.guard)\n"
	)
	run_child(
		"guard-order",
		(table.concat({
			"yap.setup({ { dir = %q, name = 'guard-order',",
			"  init = function() vim.g.seq = (vim.g.seq or '') .. 'i'; vim.g.guard = 'set-in-init' end,",
			"  config = function() vim.g.seq = vim.g.seq .. 'c'; vim.g.guard_at_config = vim.g.guard end } })",
		}, "\n")):format(dir),
		table.concat({
			"assert(vim.g.seq == 'ipc', 'order ' .. tostring(vim.g.seq))",
			"assert(vim.g.guard_at_plugin == 'set-in-init', 'plugin saw ' .. tostring(vim.g.guard_at_plugin))",
			"assert(vim.g.guard_at_config == 'set-in-init', 'config saw ' .. tostring(vim.g.guard_at_config))",
		}, "\n")
	)
end)

test("startup: eager config runs before the startup buffer is entered", function()
	local dir = make_local_plugin("config-bufenter", "C")
	local startup_dir = new_dir("config-bufenter-startup")
	run_child(
		"config-bufenter",
		(table.concat({
			"yap.setup({ { dir = %q, name = 'config-bufenter',",
			"  config = function()",
			"    vim.g.config_did_enter = vim.v.vim_did_enter",
			"    vim.api.nvim_create_autocmd('BufEnter', { callback = function() vim.g.config_saw_startup_buf = true end })",
			"  end } })",
		}, "\n")):format(dir),
		table.concat({
			"assert(vim.g.config_did_enter == 0, 'config ran with vim_did_enter already set')",
			"assert(vim.g.config_saw_startup_buf, 'config ran after the startup buffer was entered')",
		}, "\n"),
		{ startup_dir }
	)
end)

test("startup: VimEnter finalizer still configures when loadplugins is disabled after setup()", function()
	-- The after/plugin hook is only sourced while 'loadplugins' is on. If the vimrc turns it off after setup(),
	-- Neovim never sources native start packages; the VimEnter finalizer still runs config once. That edge is
	-- documented: config does not run first, the files are simply never sourced. Turning 'loadplugins' off
	-- before setup() follows the normal plugin -> after/plugin -> config rule (test below).
	local dir = make_local_plugin("late-noplugin", "N")
	run_child(
		"late-noplugin",
		(table.concat({
			"yap.setup({ { dir = %q, name = 'late-noplugin',",
			"  config = function()",
			"    vim.g.late_config = (vim.g.late_config or 0) + 1",
			"    vim.g.late_config_at = vim.v.vim_did_enter",
			"    vim.g.late_config_saw_plugin = vim.g.order",
			"  end } })",
			"vim.go.loadplugins = false",
		}, "\n")):format(dir),
		table.concat({
			"assert(vim.g.late_config == 1, 'config count ' .. tostring(vim.g.late_config))",
			"assert(vim.g.late_config_at == 1, 'config did not run from the VimEnter finalizer')",
			"assert(vim.g.late_config_saw_plugin == nil, 'native start plugin was sourced with loadplugins off')",
		}, "\n")
	)
end)

test("startup: eager config runs after its own and other plugins' after/plugin scripts", function()
	-- Load-relative contract: config never runs before its own plugin/ or after/plugin/ files are sourced. At startup
	-- it lands after the whole native after/plugin pass too ("pac" for this plugin, and the other plugin's scripts
	-- have already run), while still before the first startup buffer.
	local dir = new_dir("config-after-order")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.seq = (vim.g.seq or '') .. 'p'\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.seq = (vim.g.seq or '') .. 'a'\n")
	local other = new_dir("config-after-other")
	write(vim.fs.joinpath(other, "plugin/plugin.lua"), "vim.g.other_plugin = 1\n")
	write(vim.fs.joinpath(other, "after/plugin/plugin.lua"), "vim.g.other_after = (vim.g.other_after or 0) + 1\n")
	run_child(
		"config-after-order",
		(table.concat({
			"yap.setup({ { dir = %q, name = 'config-after-other' },",
			"  { dir = %q, name = 'config-after-order', config = function()",
			"    vim.g.seq = vim.g.seq .. 'c'",
			"    vim.g.config_saw_other_plugin = vim.g.other_plugin",
			"    vim.g.config_saw_other_after = vim.g.other_after",
			"    vim.g.config_did_enter = vim.v.vim_did_enter",
			"  end } })",
		}, "\n")):format(other, dir),
		table.concat({
			"assert(vim.g.seq == 'pac', 'order ' .. tostring(vim.g.seq))",
			"assert(vim.g.config_saw_other_plugin == 1, 'other plugin/ missing at config')",
			"assert(vim.g.config_saw_other_after == 1, 'other after/plugin missing at config')",
			"assert(vim.g.config_did_enter == 0, 'config ran at VimEnter')",
		}, "\n")
	)
end)

test("startup: loadplugins off before setup keeps config after plugin/ and after/plugin/", function()
	-- Same load-relative rule when native plugin loading is disabled at setup(): yap activates and sources the
	-- package inside setup(), then configures it (plugin -> after/plugin -> config), all before VimEnter.
	local dir = new_dir("noplugins-before")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.seq = (vim.g.seq or '') .. 'p'\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.seq = (vim.g.seq or '') .. 'a'\n")
	run_child(
		"noplugins-before",
		(table.concat({
			"vim.go.loadplugins = false",
			"yap.setup({ { dir = %q, name = 'noplugins-before', config = function()",
			"  vim.g.seq = vim.g.seq .. 'c'",
			"  vim.g.config_at_setup = vim.g.seq",
			"  vim.g.config_did_enter = vim.v.vim_did_enter",
			"  vim.g.config_count = (vim.g.config_count or 0) + 1",
			"end } })",
			"vim.g.seq_after_setup = vim.g.seq",
		}, "\n")):format(dir),
		table.concat({
			"assert(vim.g.seq == 'pac', 'order ' .. tostring(vim.g.seq))",
			"assert(vim.g.seq_after_setup == 'pac', 'config did not run inside setup(): ' .. tostring(vim.g.seq_after_setup))",
			"assert(vim.g.config_at_setup == 'pac', 'config saw ' .. tostring(vim.g.config_at_setup))",
			"assert(vim.g.config_did_enter == 0, 'config ran at VimEnter')",
			"assert(vim.g.config_count == 1, 'config count ' .. tostring(vim.g.config_count))",
		}, "\n")
	)
end)

test("startup: managed start package sources once via packloadall", function()
	local repo = make_repo("start-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-start"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	yap.sync()
	-- Reload as eager; sync moves opt -> start.
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/demo")) == 1, "moved to start")

	run_child(
		"start-managed",
		("yap.setup({ { url = 'file://%s', name = 'demo', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
			"assert(vim.g.demo_version == 'one')",
		}, "\n")
	)
end)

test("extras: setup() registers no command; yap.extras.setup() registers :Yap once", function()
	local repo = make_repo("extras", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-extras"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()

	run_child(
		"extras",
		("yap.setup({ { url = 'file://%s', name = 'demo' } }, { pack_dir = %q })"):format(repo, pack_dir),
		table.concat({
			"assert(vim.fn.exists(':Yap') == 0, 'setup() must not register :Yap')",
			"require('yap.extras').setup()",
			"require('yap.extras').setup()",
			"assert(vim.fn.exists(':Yap') == 2, ':Yap registered after extras.setup()')",
			-- no subcommand: warns, must not error
			"vim.cmd('Yap')",
		}, "\n")
	)
end)

test("startup: event trigger before the plugin phase sources plugin/after once", function()
	local repo = make_repo("event-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-event"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", event = "User YapTrigger", lazy = true } }, opts)
	yap.sync()

	run_child(
		"event",
		("yap.setup({ { url = 'file://%s', name = 'demo', event = 'User YapTrigger', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })\nvim.cmd('doautocmd User YapTrigger')"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: command typed during startup is replayed at VimEnter", function()
	local repo = make_repo("startup-cmd", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-startup-cmd"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", cmd = "YapStartupCmd", lazy = true } }, opts)
	yap.sync()

	-- Replace the fixture plugin file with one that defines the trigger command and records its execution.
	for _, rev in ipairs(vim.split(sh({ "git", "tag" }, repo), "\n", { trimempty = true })) do
		-- no-op: keep the list deterministic; the installed checkout is edited directly for this test only
		_ = rev
	end
	local plugin_file = vim.fs.joinpath(pack_dir, "opt/demo/plugin/demo.lua")
	write(
		plugin_file,
		table.concat({
			"vim.g.demo_plugin = (vim.g.demo_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapStartupCmd', function() vim.g.startup_cmd_ran = (vim.g.startup_cmd_ran or 0) + 1 end, { force = true })",
		}, "\n")
	)

	run_child(
		"startup-cmd",
		("yap.setup({ { url = 'file://%s', name = 'demo', cmd = 'YapStartupCmd' } }, { pack_dir = %q })\nvim.cmd('YapStartupCmd')"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.startup_cmd_ran == 1, 'command ran ' .. tostring(vim.g.startup_cmd_ran))",
		}, "\n")
	)
end)

test("startup: command trigger after startup loads dependencies first", function()
	local a = make_repo("dep-a", { { tag = "v1.0.0", value = "one" } })
	local b = make_repo("dep-b", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-deps"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. a, name = "dep-a", lazy = true },
		{ url = "file://" .. b, name = "dep-b", cmd = "DepCmd", dependencies = { "dep-a" }, lazy = true },
	}, opts)
	yap.sync()

	-- Give each installed plugin an order marker and a command.
	write(
		vim.fs.joinpath(pack_dir, "opt/dep-a/plugin/demo.lua"),
		"vim.g.order = (vim.g.order or '') .. 'A'\nvim.api.nvim_create_user_command('DepACmd', function() end, { force = true })"
	)
	write(
		vim.fs.joinpath(pack_dir, "opt/dep-b/plugin/demo.lua"),
		"vim.g.order = (vim.g.order or '') .. 'B'\nvim.api.nvim_create_user_command('DepCmd', function() vim.g.dep_cmd_ran = true end, { force = true })"
	)

	run_child(
		"deps",
		("yap.setup({ { url = 'file://%s', name = 'dep-a', lazy = true }, { url = 'file://%s', name = 'dep-b', cmd = 'DepCmd', dependencies = { 'dep-a' }, lazy = true, config = function() vim.g.dep_config = (vim.g.dep_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			a,
			b,
			pack_dir
		),
		table.concat({
			"vim.cmd('DepCmd')",
			"assert(vim.g.order == 'AB', 'dependency order ' .. tostring(vim.g.order))",
			"assert(vim.g.dep_cmd_ran == true, 'command did not run')",
			"assert(vim.g.dep_config == 1, 'config count ' .. tostring(vim.g.dep_config))",
			"assert(vim.fn.exists(':DepACmd') == 2, 'dependency plugin was not sourced')",
		}, "\n")
	)
end)

test("startup: filetype trigger activates the plugin and replays FileType", function()
	local repo = make_repo("ft-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-ft"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", ft = "yapft" } }, opts)
	yap.sync()

	run_child(
		"ft",
		("yap.setup({ { url = 'file://%s', name = 'demo', ft = 'yapft', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"vim.bo.filetype = 'yapft'",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: key trigger loads the plugin once and runs the declared rhs", function()
	local repo = make_repo("keys-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-keys"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{
			url = "file://" .. repo,
			name = "demo",
			keys = { {
				"<F6>",
				rhs = function()
					vim.g.key_rhs = true
				end,
			} },
		},
	}, opts)
	yap.sync()

	local key_body = table.concat({
		"  local lhs = '<F6>'",
		"  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), 'mx', false)",
		"  assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
		"  assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		"  assert(vim.g.key_rhs == true, 'declared rhs did not run')",
	}, "\n")
	run_child(
		"keys",
		("yap.setup({ { url = 'file://%s', name = 'demo', keys = { { '<F6>', rhs = function() vim.g.key_rhs = true end } }, config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		key_body
	)
end)

local function run_child_args(label, extra_args, pre, body)
	local init = vim.fs.joinpath(TMP, label .. "-init.lua")
	write(
		init,
		table.concat({
			("vim.opt.rtp:append(%q)"):format(ROOT),
			"vim.opt.swapfile = false",
			"local yap = require('yap')",
			pre or "",
			"vim.api.nvim_create_autocmd('VimEnter', { callback = function()",
			"  local ok, err = pcall(function()",
			body,
			"  end)",
			"  if ok then",
			"    print('CHILD_OK')",
			"    vim.cmd('qa!')",
			"  else",
			"    print('CHILD_FAIL: ' .. tostring(err))",
			"    vim.cmd('cq')",
			"  end",
			"end })",
		}, "\n")
	)
	local cmd = { "nvim", "--headless", "-u", init, "-i", "NONE" }
	vim.list_extend(cmd, extra_args or {})
	local res = vim.system(cmd, { text = true, timeout = 60000 }):wait()
	assert(
		res.code == 0,
		("child %s failed (%d)\nstdout:\n%s\nstderr:\n%s"):format(label, res.code or -1, res.stdout or "", res.stderr or "")
	)
end

test("startup: CLI file FileType after load_plugins() sources plugin/ and after/plugin/ once", function()
	local repo = make_repo("cli-ft", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-cli-ft"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", ft = "lua" } }, opts)
	yap.sync()

	local target = vim.fs.joinpath(TMP, "cli-ft-target.lua")
	write(target, "-- lua file")
	run_child_args(
		"cli-ft",
		{ target },
		("yap.setup({ { url = 'file://%s', name = 'demo', ft = 'lua', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: --noplugin trigger sources plugin/ and after/plugin/ once", function()
	local repo = make_repo("noplugin", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-noplugin"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", event = "User YapNoPlugin" } }, opts)
	yap.sync()

	run_child_args(
		"noplugin",
		{ "--noplugin" },
		("yap.setup({ { url = 'file://%s', name = 'demo', event = 'User YapNoPlugin', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })\nvim.cmd('doautocmd User YapNoPlugin')"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: trigger inside after/plugin/ phase sources plugin/ and after/plugin/ once", function()
	local starter = make_repo("starter", { { tag = "v1.0.0", value = "s" } })
	local lazy = make_repo("after-triggered", { { tag = "v1.0.0", value = "l" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-after-phase"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. starter, name = "starter" },
		{ url = "file://" .. lazy, name = "demo", event = "User YapFromAfter" },
	}, opts)
	yap.sync()

	write(
		vim.fs.joinpath(pack_dir, "start/starter/plugin/demo.lua"),
		"vim.g.starter_plugin = (vim.g.starter_plugin or 0) + 1"
	)
	write(vim.fs.joinpath(pack_dir, "start/starter/after/plugin/demo.lua"), "vim.cmd('doautocmd User YapFromAfter')")
	run_child(
		"after-phase",
		("yap.setup({ { url = 'file://%s', name = 'starter' }, { url = 'file://%s', name = 'demo', event = 'User YapFromAfter', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			starter,
			lazy,
			pack_dir
		),
		table.concat({
			"assert(vim.g.starter_plugin == 1, 'starter count ' .. tostring(vim.g.starter_plugin))",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: packloadall before setup() still loads opt/ plugin/ and after/plugin/ once", function()
	local lazy = make_repo("packload-o", { { tag = "v1.0.0", value = "o" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-packload"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. lazy, name = "demo", event = "User YapPackload" },
	}, opts)
	yap.sync()

	run_child(
		"packloadall",
		("vim.cmd('packloadall')\nyap.setup({ { url = 'file://%s', name = 'demo', event = 'User YapPackload', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })\nvim.cmd('doautocmd User YapPackload')"):format(
			lazy,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'demo plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'demo after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'demo config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("self: detect_dir locates the checkout the modules were loaded from", function()
	local selfmod = require("yap.internal.self")
	assert(selfmod.detect_dir() == ROOT, "detect_dir: " .. tostring(selfmod.detect_dir()))
end)

test("update: self-update fast-forwards a clean default-branch clone only", function()
	local upstream = new_dir("self-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(TMP, "self-checkout")
	sh({ "git", "clone", "-q", upstream, clone })

	local function advance_upstream(msg)
		write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), ("return { %q }\n"):format(msg))
		sh({ "git", "commit", "-qam", msg }, upstream)
		return sh({ "git", "rev-parse", "HEAD" }, upstream):gsub("%s+$", "")
	end

	local inst = require("yap.installer")
	local self_pack = new_dir("self-pack")
	local self_lock = vim.fs.joinpath(self_pack, "yap-lock.json")
	local base = { pack_dir = self_pack, lock_path = self_lock, force = true }
	local function run(extra, names)
		local opts = vim.tbl_extend("force", base, extra or {})
		return inst.update({ registry = {}, order = {} }, names, opts)
	end

	assert(run({ self = false }).self == nil, "self=false must skip self-update")
	assert(run({ self_dir = clone, self_src = upstream }).self.state == "up-to-date", "fresh clone is current")

	local tip = advance_upstream("two")
	local report = run({ self_dir = clone, self_src = upstream })
	assert(report.self.state == "updated", "expected updated, got " .. report.self.state)
	assert(report.self.new == tip, "reported new rev mismatch")
	assert(sh({ "git", "rev-parse", "HEAD" }, clone):gsub("%s+$", "") == tip, "clone HEAD did not move")

	assert(run({ self_dir = clone, self_src = upstream }).self.state == "up-to-date", "second run is current")

	advance_upstream("three")
	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { local = true }\n")
	assert(run({ self_dir = clone, self_src = upstream }).self.state == "skipped-dirty", "dirty tree must not move")
	sh({ "git", "checkout", "-q", "--", "lua/yap/init.lua" }, clone)

	sh({ "git", "checkout", "-qb", "feature" }, clone)
	assert(run({ self_dir = clone, self_src = upstream }).self.state == "skipped-off-branch", "off-branch must not move")
	sh({ "git", "checkout", "-q", "main" }, clone)

	-- A diverged clone (local commit on top) is never merged; only true fast-forwards apply.
	write(vim.fs.joinpath(clone, "local-note.lua"), "local\n")
	sh({ "git", "add", "-A" }, clone)
	sh({ "git", "commit", "-qm", "local" }, clone)
	local diverged = run({ self_dir = clone, self_src = upstream }).self.state
	assert(diverged == "skipped-diverged" or diverged == "skipped-dirty", "diverged: " .. diverged)
	sh({ "git", "reset", "-q", "--hard", "origin/main" }, clone)

	-- Name filter: `yap` addresses the self-update target.
	advance_upstream("four")
	report = run({ self_dir = clone, self_src = upstream }, { "yap" })
	assert(report.self.state == "updated", "named self update failed: " .. report.self.state)
end)

---------------------------------------------------------------------------
-- Run
---------------------------------------------------------------------------

local failed = {}
for _, case in ipairs(tests) do
	local ok, err = pcall(case.fn)
	if ok then
		print("PASS " .. case.name)
	else
		print("FAIL " .. case.name .. ": " .. tostring(err))
		failed[#failed + 1] = case.name
	end
end

vim.fn.delete(TMP, "rf")
print(("\n%d passed, %d failed"):format(#tests - #failed, #failed))
if #failed > 0 then
	vim.cmd("cq")
end
