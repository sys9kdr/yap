--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
--------------------------------------------------------------------------
-- Opt-in rockspec / LuaRocks integration
--------------------------------------------------------------------------

local function make_fake_luarocks(label)
	local bin = new_dir(label .. "-bin")
	local fake = vim.fs.joinpath(bin, "luarocks")
	write(fake, table.concat({
		"#!/bin/sh",
		"{",
		"  printf 'cwd=%s\\n' \"$PWD\"",
		'  for arg in "$@"; do printf \'arg=%s\\n\' "$arg"; done',
		'} > "$FAKE_ROCK_LOG"',
		'if [ "${FAKE_ROCK_FAIL:-0}" = "1" ]; then',
		"  printf 'fake luarocks boom\\n' >&2",
		"  exit 7",
		"fi",
		"mkdir -p .yap-rocks/share/lua/5.1/fake .yap-rocks/lib/lua/5.1",
		'printf \'return { v = "%s" }\\n\' "${FAKE_ROCK_TAG:-one}" > .yap-rocks/share/lua/5.1/fakemod.lua',
		"printf 'return { nested = true }\\n' > .yap-rocks/share/lua/5.1/fake/init.lua",
		"printf 'not-a-real-so' > .yap-rocks/lib/lua/5.1/fakec.so",
	}, "\n") .. "\n")
	assert(vim.uv.fs_chmod(fake, 493), "could not make fake luarocks executable")
	local log = vim.fs.joinpath(new_dir(label .. "-log"), "log.txt")
	return bin, fake, log
end

local function fake_luarocks_env(bin, log, extra)
	local env = {
		PATH = bin .. ":" .. (vim.env.PATH or "/usr/bin:/bin"),
		FAKE_ROCK_LOG = log,
	}
	for k, v in pairs(extra or {}) do
		env[k] = v
	end
	return env
end

local function read_fake_luarocks_log(path)
	local cwd, args = nil, {}
	for _, line in ipairs(vim.fn.readfile(path)) do
		if line:sub(1, 4) == "cwd=" then
			cwd = line:sub(5)
		elseif line:sub(1, 4) == "arg=" then
			args[#args + 1] = line:sub(5)
		end
	end
	return cwd, args
end

test("rockspec: opt-in build runs fake luarocks with argv/cwd and materializes modules in special paths", function()
	local rockspec = require("yap.extras.rockspec")
	local dir = new_dir("rockspec-special,dir $ [x]")
	write(vim.fs.joinpath(dir, "demo-1.0-1.rockspec"), "rockspec_format = '3.0'\n")
	local bin, _, log = make_fake_luarocks("rockspec-ok")
	local cwd_before = vim.uv.cwd()
	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_TAG = "one" }), function()
		assert(rockspec.build({ name = "demo", dir = dir }) == true, "rockspec build failed")
	end)
	assert(vim.uv.cwd() == cwd_before, "rockspec build changed cwd")
	local cwd, args = read_fake_luarocks_log(log)
	assert(cwd == vim.uv.fs_realpath(dir), "cwd mismatch: " .. tostring(cwd))
	assert(
		vim.deep_equal(args, { "make", "demo-1.0-1.rockspec", "--tree", ".yap-rocks", "--deps-mode=none" }),
		"argv mismatch: " .. vim.inspect(args)
	)
	assert(read(vim.fs.joinpath(dir, "lua/fakemod.lua")):find('"one"', 1, true), "pure Lua module not exported")
	assert(read(vim.fs.joinpath(dir, "lua/fake/init.lua")):find("nested", 1, true), "nested module not exported")
	assert(read(vim.fs.joinpath(dir, "lua/fakec.so")) == "not-a-real-so", "C module not exported")
	assert(vim.uv.fs_stat(vim.fs.joinpath(dir, ".yap-rocks")) ~= nil, "LuaRocks tree was not kept")
end)

test("rockspec: missing/multiple rockspec selection and missing luarocks report actionable errors", function()
	local rockspec = require("yap.extras.rockspec")
	local dir = new_dir("rockspec-multi")
	write(vim.fs.joinpath(dir, "a-1.0-1.rockspec"), "")
	write(vim.fs.joinpath(dir, "b-1.0-1.rockspec"), "")
	local ok, err = pcall(rockspec.build, { name = "multi", dir = dir })
	assert(not ok and tostring(err):find("multiple rockspec", 1, true), tostring(err))
	assert(
		tostring(err):find("a-1.0-1.rockspec", 1, true) and tostring(err):find("b-1.0-1.rockspec", 1, true),
		tostring(err)
	)
	ok, err = pcall(rockspec.build, { name = "multi", dir = dir }, { rockspec = "../evil.rockspec" })
	assert(not ok and tostring(err):find("top-level filename", 1, true), tostring(err))
	local bin, _, log = make_fake_luarocks("rockspec-select")
	with_env(fake_luarocks_env(bin, log), function()
		assert(
			rockspec.build({ name = "multi", dir = dir }, { rockspec = "b-1.0-1.rockspec" }) == true,
			"selected rockspec build failed"
		)
	end)
	local _, args = read_fake_luarocks_log(log)
	assert(args[2] == "b-1.0-1.rockspec", "selected rockspec mismatch: " .. vim.inspect(args))

	local empty = new_dir("rockspec-none")
	ok, err = pcall(rockspec.build, { name = "none", dir = empty })
	assert(not ok and tostring(err):find("no *.rockspec", 1, true), tostring(err))

	local single = new_dir("rockspec-missing-tool")
	write(vim.fs.joinpath(single, "demo-1.0-1.rockspec"), "")
	local empty_bin = new_dir("rockspec-empty-bin")
	with_env({ PATH = empty_bin }, function()
		ok, err = pcall(rockspec.build, { name = "missing-tool", dir = single })
	end)
	assert(not ok and tostring(err):find("luarocks", 1, true), tostring(err))
	assert(tostring(err):find("not found", 1, true), tostring(err))
end)

test("rockspec: failure cleanup, offline/deps policy and module collision protection", function()
	local rockspec = require("yap.extras.rockspec")
	local dir = new_dir("rockspec-fail")
	write(vim.fs.joinpath(dir, "demo-1.0-1.rockspec"), "")
	local bin, _, log = make_fake_luarocks("rockspec-fail-tool")
	local cwd_before = vim.uv.cwd()
	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_FAIL = "1" }), function()
		local ok, err = pcall(rockspec.build, { name = "fail", dir = dir })
		assert(not ok and tostring(err):find("exit 7", 1, true), tostring(err))
		assert(tostring(err):find("fake luarocks boom", 1, true), tostring(err))
	end)
	assert(vim.uv.cwd() == cwd_before, "failed rockspec build changed cwd")
	assert(vim.uv.fs_lstat(vim.fs.joinpath(dir, ".yap-rocks")) == nil, "failed build left tree")
	assert(vim.uv.fs_lstat(vim.fs.joinpath(dir, "lua")) == nil, "failed build exported modules")

	local offline_dir = new_dir("rockspec-offline")
	write(vim.fs.joinpath(offline_dir, "demo-1.0-1.rockspec"), "")
	with_env(fake_luarocks_env(bin, log), function()
		assert(
			rockspec.build({ name = "offline", dir = offline_dir, offline = true }, { deps_mode = "all" }) == true,
			"offline rockspec build failed"
		)
	end)
	local _, offline_args = read_fake_luarocks_log(log)
	assert(
		offline_args[#offline_args] == "--deps-mode=none",
		"offline did not force deps-mode none: " .. vim.inspect(offline_args)
	)

	local online_dir = new_dir("rockspec-online-deps")
	write(vim.fs.joinpath(online_dir, "demo-1.0-1.rockspec"), "")
	with_env(fake_luarocks_env(bin, log), function()
		assert(
			rockspec.build({ name = "online", dir = online_dir }, { deps_mode = "one" }) == true,
			"online rockspec build failed"
		)
	end)
	local _, online_args = read_fake_luarocks_log(log)
	assert(online_args[#online_args] == "--deps-mode=one", "explicit deps mode not passed: " .. vim.inspect(online_args))

	local bad_dir = new_dir("rockspec-bad-deps")
	write(vim.fs.joinpath(bad_dir, "demo-1.0-1.rockspec"), "")
	local ok, err = pcall(rockspec.build, { name = "bad", dir = bad_dir }, { deps_mode = "network" })
	assert(not ok and tostring(err):find("deps_mode", 1, true), tostring(err))

	local collision_dir = new_dir("rockspec-collision")
	write(vim.fs.joinpath(collision_dir, "demo-1.0-1.rockspec"), "")
	write(vim.fs.joinpath(collision_dir, "lua/fakemod.lua"), "return { original = true }\n")
	with_env(fake_luarocks_env(bin, log), function()
		local ok_col, err_col = pcall(rockspec.build, { name = "collision", dir = collision_dir })
		assert(not ok_col and tostring(err_col):find("overwrite existing plugin file", 1, true), tostring(err_col))
	end)
	assert(
		read(vim.fs.joinpath(collision_dir, "lua/fakemod.lua")):find("original", 1, true),
		"collision overwrote plugin file"
	)
	assert(vim.uv.fs_lstat(vim.fs.joinpath(collision_dir, ".yap-rocks")) == nil, "collision failure left tree")
end)

test("rockspec: yap sync/update build preserves previous install on failure and exposes offline", function()
	local repo = new_dir("rockspec-yap-repo")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "demo-1.0-1.rockspec"), "rockspec_format = '3.0'\n")
	write(vim.fs.joinpath(repo, "plugin/demo.lua"), "vim.g.rockspec_demo_plugin = true\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "v1" }, repo)
	sh({ "git", "tag", "v1.0.0" }, repo)
	write(vim.fs.joinpath(repo, "plugin/demo.lua"), "vim.g.rockspec_demo_plugin = 2\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "v2" }, repo)
	sh({ "git", "tag", "v1.1.0" }, repo)

	local pack_dir = vim.fs.joinpath(new_dir("rockspec-yap-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local bin, _, log = make_fake_luarocks("rockspec-yap-tool")
	local seen_offline = {}
	local function build(plugin)
		seen_offline[#seen_offline + 1] = plugin.offline
		require("yap.extras.rockspec").build(plugin)
	end
	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_TAG = "one" }), function()
		yap.setup({
			{ url = "file://" .. repo, name = "rockspec-demo", version = "1.0.0", lazy = true, build = build },
		}, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	end)
	local dir = vim.fs.joinpath(pack_dir, "opt/rockspec-demo")
	assert(seen_offline[1] == false, "online build did not see offline=false: " .. vim.inspect(seen_offline))
	assert(read(vim.fs.joinpath(dir, "lua/fakemod.lua")):find('"one"', 1, true), "installed module missing")
	local lock_v1 = read(lock_path)
	assert(vim.json.decode(lock_v1).plugins["rockspec-demo"] ~= nil, "lockfile entry missing")

	yap.setup({
		{ url = "file://" .. repo, name = "rockspec-demo", version = "1.1.0", lazy = true, build = build },
	}, opts)
	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_FAIL = "1" }), function()
		local failed = yap.update(nil, { force = true, offline = true, self = false })
		assert(#failed.failed == 1 and failed.failed[1].id == "rockspec-demo", vim.inspect(failed))
		local msg = tostring(failed.failed[1].err)
		assert(msg:find("build failed", 1, true) and msg:find("exit 7", 1, true), msg)
	end)
	assert(seen_offline[2] == true, "offline update build did not see offline=true: " .. vim.inspect(seen_offline))
	assert(read(vim.fs.joinpath(dir, "lua/fakemod.lua")):find('"one"', 1, true), "failed update replaced module")
	assert(read(lock_path) == lock_v1, "failed update rewrote lockfile")
	assert(read(vim.fs.joinpath(dir, "plugin/demo.lua")):find("true", 1, true), "failed update replaced checkout")

	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_TAG = "two" }), function()
		local updated = yap.update(nil, { force = true, offline = true, self = false })
		assert(#updated.updated == 1 and #updated.failed == 0, vim.inspect(updated))
	end)
	assert(read(vim.fs.joinpath(dir, "lua/fakemod.lua")):find('"two"', 1, true), "offline update module mismatch")
	assert(read(vim.fs.joinpath(dir, "plugin/demo.lua")):find("2", 1, true), "offline update checkout mismatch")
	local status = yap.status().plugins[1]
	assert(status.state == "ok", vim.inspect(status))
	local _, offline_args = read_fake_luarocks_log(log)
	assert(
		offline_args[#offline_args] == "--deps-mode=none",
		"offline yap update did not force none: " .. vim.inspect(offline_args)
	)
end)

test("rockspec: core startup does not require the opt-in module", function()
	local dir = new_dir("rockspec-core")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.rockspec_core_plugin = true\n")
	run_child(
		"rockspec-core",
		"yap.setup({ { dir = " .. ("%q"):format(dir) .. ", name = 'rockspec-core' } })",
		table.concat({
			"assert(package.loaded['yap.extras.rockspec'] == nil, 'core loaded yap.extras.rockspec')",
			"assert(package.loaded['yap.extras'] == nil, 'core loaded yap.extras')",
			"local loaded = {}",
			"for name in pairs(package.loaded) do",
			"  if name == 'yap' or name:sub(1, 4) == 'yap.' then loaded[#loaded + 1] = name end",
			"end",
			"table.sort(loaded)",
			"assert(vim.deep_equal(loaded, { 'yap', 'yap.plan', 'yap.spec' }), 'unexpected yap modules at startup: ' .. vim.inspect(loaded))",
		}, "\n")
	)
end)
