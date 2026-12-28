--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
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

test("startup: disabled parents do not load their inline dependencies", function()
	local parent = new_dir("disabled-parent")
	local child = new_dir("disabled-child")
	local grandchild = new_dir("disabled-grandchild")
	write(vim.fs.joinpath(parent, "plugin/p.lua"), "vim.g.disabled_parent = true\n")
	write(vim.fs.joinpath(child, "plugin/c.lua"), "vim.g.disabled_child = true\n")
	write(vim.fs.joinpath(grandchild, "plugin/g.lua"), "vim.g.disabled_grandchild = true\n")
	local parent_enabled = new_dir("enabled-parent")
	local child_enabled = new_dir("enabled-child")
	write(vim.fs.joinpath(parent_enabled, "plugin/p.lua"), "vim.g.enabled_parent_disabled = true\n")
	write(vim.fs.joinpath(child_enabled, "plugin/c.lua"), "vim.g.enabled_child_disabled = true\n")
	run_child(
		"disabled-inline-deps",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'disabled-parent', cond = function() return false end, dependencies = {"):format(parent),
			("    { dir = %q, name = 'disabled-child', dependencies = { { dir = %q, name = 'disabled-grandchild' } } },"):format(
				child,
				grandchild
			),
			"  } },",
			("  { dir = %q, name = 'disabled-parent-enabled', enabled = function() return false end, dependencies = {"):format(
				parent_enabled
			),
			("    { dir = %q, name = 'disabled-child-enabled' },"):format(child_enabled),
			"  } },",
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.disabled_parent == nil, 'disabled parent loaded')",
			"assert(vim.g.disabled_child == nil, 'disabled parent inline dep loaded')",
			"assert(vim.g.disabled_grandchild == nil, 'nested disabled inline dep loaded')",
			"assert(vim.g.enabled_parent_disabled == nil, 'enabled=false parent loaded')",
			"assert(vim.g.enabled_child_disabled == nil, 'enabled=false parent inline dep loaded')",
			"local c = yap.get_compiled()",
			"assert(c.registry['disabled-child'].pack_kind == 'opt', 'demoted inline dep kept start/')",
			"assert(c.enabled_ok['disabled-child'] == false, 'inline dep verdict stayed active')",
			"assert(c.enabled_ok['disabled-grandchild'] == false, 'nested inline dep verdict stayed active')",
		}, "\n")
	)
end)

test("compile: shared inline dependency stays active through an active parent", function()
	local a = new_dir("shared-dep-parent-a")
	local b = new_dir("shared-dep-parent-b")
	local dep = new_dir("shared-dep")
	local compiled = yap.compile({
		{
			dir = a,
			name = "shared-parent-a",
			cond = function()
				return false
			end,
			dependencies = { { dir = dep, name = "shared-dep" } },
		},
		{
			dir = b,
			name = "shared-parent-b",
			dependencies = { "shared-dep" },
		},
	}, {})
	local enabled_ok, cond_ok = require("yap.plan").resolve_verdicts(compiled.registry, "/tmp/yap-unused")
	assert(cond_ok["shared-parent-a"] == false, "disabled parent verdict missing")
	assert(enabled_ok["shared-dep"] ~= false, "shared dep dropped despite active parent")
	assert(compiled.registry["shared-dep"].pack_kind == "start", "shared dep lost its eager kind")
end)

test("startup: init can require an eager local plugin's module", function()
	local dir = new_dir("init-local-require")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.init_local_require_loaded = true\n")
	write(vim.fs.joinpath(dir, "lua/initlocalmod.lua"), "return { value = 'ok' }\n")
	run_child(
		"init-local-require",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'init-local-require', init = function() vim.g.init_local_require = require('initlocalmod').value end },"):format(
				dir
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_local_require == 'ok', 'init require ' .. tostring(vim.g.init_local_require))",
			"assert(vim.g.init_local_require_loaded == true, 'plugin files not sourced')",
		}, "\n")
	)
end)

test("startup: disabled plugin installs no trigger handlers or maps", function()
	local dir = new_dir("disabled-routes")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.disabled_routes_loaded = true\n")
	write(vim.fs.joinpath(dir, "lua/disabledmod.lua"), "return { value = 'bad' }\n")
	run_child(
		"disabled-routes",
		table.concat({
			("yap.setup({ { dir = %q, name = 'disabled-routes', cond = function() return false end,"):format(dir),
			"  event = 'User DisabledRoute', cmd = 'DisabledRouteCmd', ft = 'disabledrouteft', keys = { '<F7>' }, module = 'disabledmod' } })",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DisabledRoute' })",
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':DisabledRouteCmd') == 0, 'disabled command stub installed')",
			"assert(vim.fn.maparg('<F7>', 'n') == '', 'disabled key map installed')",
			"vim.bo.filetype = 'disabledrouteft'",
			"assert(not pcall(require, 'disabledmod'), 'disabled module trigger fired')",
			"assert(vim.g.disabled_routes_loaded == nil, 'disabled plugin loaded')",
		}, "\n")
	)
end)

test("startup: shared after dependency is configured before an eager dependent", function()
	local dep = new_dir("shared-after-dep")
	local parent = new_dir("shared-after-parent")
	write(vim.fs.joinpath(dep, "plugin/plugin.lua"), "vim.g.shared_after_plugin = (vim.g.shared_after_plugin or 0) + 1\n")
	write(
		vim.fs.joinpath(parent, "plugin/plugin.lua"),
		"vim.g.shared_after_parent = (vim.g.shared_after_parent or 0) + 1\n"
	)
	run_child(
		"shared-after-order",
		table.concat({
			"vim.cmd('enew | setfiletype sharedafterft')",
			"yap.setup({",
			("  { dir = %q, name = 'shared-after-dep', ft = 'sharedafterft', config = function() vim.g.shared_after_order = 'D' end },"):format(
				dep
			),
			("  { dir = %q, name = 'shared-after-parent', after = { 'shared-after-dep' }, config = function() vim.g.shared_after_order = (vim.g.shared_after_order or '') .. 'P' end },"):format(
				parent
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.shared_after_plugin == 1, 'ft dep plugin count ' .. tostring(vim.g.shared_after_plugin))",
			"assert(vim.g.shared_after_parent == 1, 'eager parent plugin count ' .. tostring(vim.g.shared_after_parent))",
			"assert(vim.g.shared_after_order == 'DP', 'config order ' .. tostring(vim.g.shared_after_order))",
		}, "\n")
	)
end)

test("startup: event replay skips pre-existing groups and reaches new ones once", function()
	local dir = new_dir("event-replay-groups")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.event_replay_loaded = (vim.g.event_replay_loaded or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapNewReplayGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('User', { group = g, pattern = 'YapReplayEvent', callback = function(ev)",
			"  vim.g.event_replay_new = (vim.g.event_replay_new or 0) + 1",
			"  vim.g.event_replay_data = ev.data",
			"end })",
		}, "\n")
	)
	run_child(
		"event-replay-groups",
		table.concat({
			"local eg = vim.api.nvim_create_augroup('YapExistingReplayGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('User', { group = eg, pattern = 'YapReplayEvent', callback = function()",
			"  vim.g.event_replay_existing = (vim.g.event_replay_existing or 0) + 1",
			"end })",
			("yap.setup({ { dir = %q, name = 'event-replay-groups', event = 'User YapReplayEvent' } })"):format(dir),
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapReplayEvent', data = { x = 7 } })",
			"assert(vim.g.event_replay_loaded == 1, 'plugin count ' .. tostring(vim.g.event_replay_loaded))",
			"assert(vim.g.event_replay_existing == 1, 'pre-existing handler count ' .. tostring(vim.g.event_replay_existing))",
			"assert(vim.g.event_replay_new == 1, 'new handler count ' .. tostring(vim.g.event_replay_new))",
			"assert(vim.g.event_replay_data and vim.g.event_replay_data.x == 7, 'event data lost')",
		}, "\n")
	)
end)

test("startup: top-level dependency of a lazy plugin loads at startup", function()
	local parent = new_dir("topdep-parent")
	local dep = new_dir("topdep-dep")
	write(vim.fs.joinpath(parent, "plugin/parent.lua"), "vim.g.topdep_parent = true\n")
	write(vim.fs.joinpath(dep, "plugin/dep.lua"), "vim.g.topdep_dep = true\n")
	run_child(
		"topdep-startup",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'topdep-parent', event = 'User Topdep', dependencies = { 'topdep-dep' } },"):format(
				parent
			),
			("  { dir = %q, name = 'topdep-dep' },"):format(dep),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.topdep_parent == nil, 'lazy parent loaded early')",
			"assert(vim.g.topdep_dep == true, 'top-level dependency did not load at startup')",
		}, "\n")
	)
end)

test("startup: local eager dependencies source before their dependent", function()
	local dep = new_dir("local-dep")
	local parent = new_dir("local-parent")
	write(vim.fs.joinpath(dep, "plugin/dep.lua"), "vim.g.local_dep_order = (vim.g.local_dep_order or '') .. 'D'\n")
	write(vim.fs.joinpath(parent, "plugin/parent.lua"), "vim.g.local_dep_order = (vim.g.local_dep_order or '') .. 'P'\n")
	run_child(
		"local-dep-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'local-parent', dependencies = { { dir = %q, name = 'local-dep', config = function(p) vim.g.local_dep_plugin_lazy = p.lazy end } } },"):format(
				parent,
				dep
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.local_dep_order == 'DP', 'source order ' .. tostring(vim.g.local_dep_order))",
			"assert(vim.g.local_dep_plugin_lazy == true, 'inline dep plugin.lazy ' .. tostring(vim.g.local_dep_plugin_lazy))",
		}, "\n")
	)
end)

test("startup: local dir loads after/ runtime files in native packadd order", function()
	local dir = new_dir("local-after-order")
	write(vim.fs.joinpath(dir, "ftplugin/yap-after-ft.lua"), "vim.g.ft_order = (vim.g.ft_order or '') .. 'base;'\n")
	write(
		vim.fs.joinpath(dir, "after/ftplugin/yap-after-ft.lua"),
		"vim.g.ft_order = (vim.g.ft_order or '') .. 'after;'\n"
	)
	run_child(
		"local-after-order",
		("yap.setup({ { dir = %q, name = 'local-after-order' } })"):format(dir),
		table.concat({
			"vim.cmd('enew | setfiletype yap-after-ft')",
			"assert(vim.g.ft_order == 'base;after;', 'ftplugin order ' .. tostring(vim.g.ft_order))",
		}, "\n")
	)
end)

test("startup: lazy local plugin activation adds its after/ directory to runtimepath", function()
	local dir = new_dir("local-after-lazy")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.lazy_local_plugin = (vim.g.lazy_local_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapLocalAfterCmd', function() vim.g.lazy_local_ran = true end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.lazy_local_after = (vim.g.lazy_local_after or 0) + 1\n")
	write(vim.fs.joinpath(dir, "ftplugin/yap-after-ft.lua"), "vim.g.ft_order = (vim.g.ft_order or '') .. 'base;'\n")
	write(
		vim.fs.joinpath(dir, "after/ftplugin/yap-after-ft.lua"),
		"vim.g.ft_order = (vim.g.ft_order or '') .. 'after;'\n"
	)
	run_child(
		"local-after-lazy",
		("yap.setup({ { dir = %q, name = 'local-after-lazy', cmd = 'YapLocalAfterCmd' } })"):format(dir),
		table.concat({
			"assert(vim.g.lazy_local_plugin == nil, 'lazy local plugin loaded before its command')",
			"vim.cmd('YapLocalAfterCmd')",
			"assert(vim.g.lazy_local_plugin == 1, 'plugin count ' .. tostring(vim.g.lazy_local_plugin))",
			"assert(vim.g.lazy_local_after == 1, 'after/plugin count ' .. tostring(vim.g.lazy_local_after))",
			"assert(vim.g.lazy_local_ran == true, 'command did not run')",
			"vim.cmd('enew | setfiletype yap-after-ft')",
			"assert(vim.g.ft_order == 'base;after;', 'ftplugin order ' .. tostring(vim.g.ft_order))",
		}, "\n")
	)
end)

test("startup: deferred local dirs keep priority, dependency and after/ runtimepath order", function()
	local function batch_dir(label, order)
		local dir = new_dir(label)
		write(
			vim.fs.joinpath(dir, "plugin/plugin.lua"),
			("vim.g.batch_order = (vim.g.batch_order or '') .. %q\n"):format(order)
		)
		return dir
	end
	local dep = batch_dir("batch-dep", "D")
	local parent = batch_dir("batch-parent", "P")
	local high = batch_dir("batch-high", "H")
	local mid = batch_dir("batch-mid", "M")
	local low = batch_dir("batch-low", "L")
	for _, dir in ipairs({ dep, parent, high }) do
		vim.fn.mkdir(vim.fs.joinpath(dir, "after"), "p")
	end
	local expected_prefix = table.concat({
		dep,
		dep .. "/after",
		parent,
		parent .. "/after",
		high,
		high .. "/after",
		mid,
		low,
	}, ",")
	run_child(
		"local-batch-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'batch-low', priority = 10 },"):format(low),
			("  { dir = %q, name = 'batch-mid', priority = 30 },"):format(mid),
			("  { dir = %q, name = 'batch-high', priority = 50 },"):format(high),
			("  { dir = %q, name = 'batch-parent', priority = 70, dependencies = { { dir = %q, name = 'batch-dep' } } },"):format(
				parent,
				dep
			),
			"})",
			"vim.g.rtp_after_setup = vim.o.runtimepath",
		}, "\n"),
		table.concat({
			"assert(vim.g.batch_order == 'DPHML', 'source order ' .. tostring(vim.g.batch_order))",
			("local expected = %q"):format(expected_prefix),
			"assert(",
			"  vim.g.rtp_after_setup:sub(1, #expected) == expected,",
			"  'rtp prefix ' .. vim.g.rtp_after_setup",
			")",
		}, "\n")
	)
end)

test("startup: deferred local rtp batching keeps existing entries and trailing commas", function()
	local existing = new_dir("batch-existing")
	local added = new_dir("batch-added")
	vim.fn.mkdir(vim.fs.joinpath(added, "after"), "p")
	run_child(
		"local-batch-rtp-existing",
		table.concat({
			("vim.opt.rtp:append(%q)"):format(ROOT .. "/after"),
			("vim.o.runtimepath = %q .. ',' .. vim.o.runtimepath .. ','"):format(existing),
			"local before_rtp = vim.o.runtimepath",
			("yap.setup({ { dir = %q, name = 'batch-existing', priority = 100 }, { dir = %q, name = 'batch-added' } })"):format(
				existing,
				added
			),
			"vim.g.rtp_before_setup = before_rtp",
			"vim.g.rtp_after_setup = vim.o.runtimepath",
		}, "\n"),
		table.concat({
			("local prefix = %q"):format(added .. "," .. added .. "/after"),
			"local expected = prefix .. ',' .. vim.g.rtp_before_setup",
			"assert(vim.g.rtp_after_setup == expected, 'rtp ' .. vim.g.rtp_after_setup)",
			"assert(vim.g.rtp_after_setup:sub(-1) == ',', 'trailing comma lost')",
		}, "\n")
	)
end)

test("startup: init receives opts, main, pkg and identity from the spec", function()
	local dir = new_dir("init-view")
	local dep = new_dir("init-view-dep")
	run_child(
		"init-view",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-view', lazy = true, opts = { x = 7 }, main = 'init-view-main',"):format(
				dir
			),
			("  event = 'User InitView', cmd = 'InitViewCmd', ft = 'lua', keys = { '<F9>' }, dependencies = { { dir = %q, name = 'init-dep' } },"):format(
				dep
			),
			"  init = function(p)",
			"    vim.g.init_view = { name = p.name, dir = p.dir, lazy = p.lazy, x = p.opts and p.opts.x, main = p.main, pkg = p.pkg,",
			"      event = p.event, cmd = p.cmd, ft = p.ft, key = p.keys and p.keys[1], dep = p.dependencies and p.dependencies[1],",
			"      config = p.config, init = type(p.init) }",
			"  end } })",
		}, "\n"),
		table.concat({
			"local v = vim.g.init_view or {}",
			"assert(v.name == 'init-view', 'name ' .. tostring(v.name))",
			("assert(v.dir == %q, 'dir ' .. tostring(v.dir))"):format(dir),
			"assert(v.lazy == true, 'lazy ' .. tostring(v.lazy))",
			"assert(v.x == 7, 'opts ' .. tostring(v.x))",
			"assert(v.main == 'init-view-main', 'main ' .. tostring(v.main))",
			"assert(v.pkg == nil, 'local dir pkg ' .. tostring(v.pkg))",
			"assert(v.event == 'User InitView', 'event ' .. tostring(v.event))",
			"assert(v.cmd == 'InitViewCmd', 'cmd ' .. tostring(v.cmd))",
			"assert(v.ft == 'lua', 'ft ' .. tostring(v.ft))",
			"assert(v.key == '<F9>', 'key ' .. tostring(v.key))",
			"assert(v.dep == 'init-dep', 'dep ' .. tostring(v.dep))",
			"assert(v.config == nil, 'raw config should stay nil with opts')",
			"assert(v.init == 'function', 'init ' .. tostring(v.init))",
		}, "\n")
	)
end)

test("startup: config receives the loaded plugin table with spec fields", function()
	local dir = new_dir("config-view")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "-- config-view\n")
	run_child(
		"config-view",
		table.concat({
			("yap.setup({ { dir = %q, name = 'config-view', priority = 77, silent = true, opts = { x = 9 }, config = function(p, opts)"):format(
				dir
			),
			"  vim.g.config_view = { name = p.name, dir = p.dir, lazy = p.lazy, priority = p.priority, silent = p.silent, x = p.opts and p.opts.x, arg = opts.x, pkg = p.pkg }",
			"end } })",
		}, "\n"),
		table.concat({
			"local v = vim.g.config_view or {}",
			"assert(v.name == 'config-view', 'name ' .. tostring(v.name))",
			("assert(v.dir == %q, 'dir ' .. tostring(v.dir))"):format(dir),
			"assert(v.lazy == false, 'lazy ' .. tostring(v.lazy))",
			"assert(v.priority == 77, 'priority ' .. tostring(v.priority))",
			"assert(v.silent == true, 'silent ' .. tostring(v.silent))",
			"assert(v.x == 9 and v.arg == 9, 'opts ' .. tostring(v.x) .. '/' .. tostring(v.arg))",
			"assert(v.pkg == nil, 'local dir pkg ' .. tostring(v.pkg))",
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

test("startup: eager config sees plugin/ before startup argv directory and file buffers", function()
	local dir = new_dir("argv-eager-config")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.argv_eager_plugin = (vim.g.argv_eager_plugin or 0) + 1",
			"vim.g.argv_eager_order = (vim.g.argv_eager_order or '') .. 'p'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.argv_eager_after = (vim.g.argv_eager_after or 0) + 1",
			"vim.g.argv_eager_order = (vim.g.argv_eager_order or '') .. 'a'",
		}, "\n")
	)
	local setup = table.concat({
		("yap.setup({ { dir = %q, name = 'argv-eager', config = function()"):format(dir),
		"  vim.g.argv_eager_config = (vim.g.argv_eager_config or 0) + 1",
		"  vim.g.argv_eager_config_saw_plugin = vim.g.argv_eager_plugin",
		"  vim.g.argv_eager_config_saw_after = vim.g.argv_eager_after",
		"  vim.g.argv_eager_order = (vim.g.argv_eager_order or '') .. 'c'",
		"  vim.api.nvim_create_autocmd('BufEnter', { callback = function() vim.g.argv_eager_bufenter = (vim.g.argv_eager_bufenter or 0) + 1 end })",
		"  vim.api.nvim_create_autocmd('BufReadPost', { callback = function() vim.g.argv_eager_bufreadpost = (vim.g.argv_eager_bufreadpost or 0) + 1 end })",
		"end } })",
	}, "\n")
	local body = table.concat({
		"assert(vim.g.argv_eager_config == 1, 'config count ' .. tostring(vim.g.argv_eager_config))",
		"assert(vim.g.argv_eager_config_saw_plugin == 1, 'config ran before plugin/: ' .. tostring(vim.g.argv_eager_config_saw_plugin))",
		"assert(vim.g.argv_eager_config_saw_after == 1, 'config ran before after/plugin/: ' .. tostring(vim.g.argv_eager_config_saw_after))",
		"assert(vim.g.argv_eager_order == 'pac', 'order ' .. tostring(vim.g.argv_eager_order))",
		"assert(vim.g.argv_eager_plugin == 1, 'plugin count ' .. tostring(vim.g.argv_eager_plugin))",
		"assert(vim.g.argv_eager_after == 1, 'after count ' .. tostring(vim.g.argv_eager_after))",
		"assert((vim.g.argv_eager_bufenter or 0) >= 1, 'config BufEnter handler did not see startup buffer')",
	}, "\n")
	local startup_dir = new_dir("argv-eager-startup-dir")
	run_child("argv-eager-dir", setup, body, { startup_dir })
	local target = vim.fs.joinpath(TMP, "argv-eager-startup-file.txt")
	write(target, "startup file\n")
	run_child(
		"argv-eager-file",
		setup,
		body .. "\nassert((vim.g.argv_eager_bufreadpost or 0) >= 1, 'config BufReadPost handler did not see startup file')",
		{ target }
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

test("startup: managed start dependencies keep native scan order (documented limitation)", function()
	local dep =
		make_plugin_repo("managed-start-dep", "vim.g.managed_start_order = (vim.g.managed_start_order or '') .. 'D'\n")
	local parent =
		make_plugin_repo("managed-start-parent", "vim.g.managed_start_order = (vim.g.managed_start_order or '') .. 'P'\n")
	local pack_dir = vim.fs.joinpath(new_dir("pack-managed-start-order"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. parent, name = "aparent", dependencies = { "zdep" } },
		{ url = "file://" .. dep, name = "zdep" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 2 and #report.failed == 0, vim.inspect(report))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/aparent")) == 1, "parent not installed in start/")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/zdep")) == 1, "dep not installed in start/")

	run_child(
		"managed-start-order",
		table.concat({
			"yap.setup({",
			("  { url = 'file://%s', name = 'aparent', dependencies = { 'zdep' }, config = function() vim.g.managed_start_config = (vim.g.managed_start_config or '') .. 'P' end },"):format(
				parent
			),
			("  { url = 'file://%s', name = 'zdep', config = function() vim.g.managed_start_config = (vim.g.managed_start_config or '') .. 'D' end },"):format(
				dep
			),
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"local c = yap.get_compiled()",
			"assert(c.registry.aparent.pack_kind == 'start' and c.registry.zdep.pack_kind == 'start', 'eager dep lost start/')",
			-- Documented limitation: managed start packages are sourced by Neovim's native scan in name order, not
			-- dependency order. yap still runs config hooks dependency-first.
			"assert(vim.g.managed_start_order == 'PD', 'native scan order ' .. tostring(vim.g.managed_start_order))",
			"assert(vim.g.managed_start_config == 'DP', 'config order ' .. tostring(vim.g.managed_start_config))",
		}, "\n")
	)
end)

test("startup: disabled managed start package still sourced natively (documented limitation)", function()
	local cond_repo = make_plugin_repo("managed-disabled-cond", "vim.g.managed_disabled_cond = true\n")
	local enabled_repo = make_plugin_repo("managed-disabled-enabled", "vim.g.managed_disabled_enabled = true\n")
	local pack_dir = vim.fs.joinpath(new_dir("pack-disabled-managed-start"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. cond_repo, name = "disabled-cond" },
		{ url = "file://" .. enabled_repo, name = "disabled-enabled" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 2 and #report.failed == 0, vim.inspect(report))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/disabled-cond")) == 1, "cond package not in start/")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/disabled-enabled")) == 1, "enabled package not in start/")

	run_child(
		"disabled-managed-start",
		table.concat({
			"yap.setup({",
			("  { url = 'file://%s', name = 'disabled-cond', cond = false, config = function() vim.g.disabled_cond_config = true end },"):format(
				cond_repo
			),
			("  { url = 'file://%s', name = 'disabled-enabled', enabled = false, config = function() vim.g.disabled_enabled_config = true end },"):format(
				enabled_repo
			),
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"local c = yap.get_compiled()",
			"assert(c.cond_ok['disabled-cond'] == false and c.enabled_ok['disabled-enabled'] == false, 'disabled verdict missing')",
			"assert(vim.g.disabled_cond_config == nil and vim.g.disabled_enabled_config == nil, 'disabled config ran')",
			-- Documented limitation: Neovim's native start scan does not consult yap's enabled/cond verdicts, so an
			-- already-installed package under start/ is still sourced.
			"assert(vim.g.managed_disabled_cond == true, 'native start scan skipped cond=false package')",
			"assert(vim.g.managed_disabled_enabled == true, 'native start scan skipped enabled=false package')",
		}, "\n")
	)
end)

test("extras: setup() registers no command; yap.extras.setup() registers Yap* commands once by default", function()
	local repo = make_repo("extras", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-extras"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()

	run_child(
		"extras",
		("yap.setup({ { url = 'file://%s', name = 'demo' } }, { pack_dir = %q })"):format(repo, pack_dir),
		table.concat({
			"assert(vim.fn.exists(':Yap') == 0 and vim.fn.exists(':YapStatus') == 0, 'setup() must not register commands')",
			"local api = require('yap')",
			"local calls = {}",
			"api.status = function() calls[#calls + 1] = 'status'; return { plugins = {}, summary = {} } end",
			"api.sync = function(opts) calls[#calls + 1] = 'sync:' .. tostring(opts.confirm); assert(opts.confirm == (not opts.force), 'sync opts: ' .. vim.inspect(opts)); return { installed = {} } end",
			"api.update = function(names, opts) calls[#calls + 1] = 'update:' .. table.concat(names or {}, ','); assert(opts.confirm == true and opts.force == false, 'update opts: ' .. vim.inspect(opts)); return { updated = {} } end",
			"api.clean = function(opts) calls[#calls + 1] = 'clean:' .. tostring(opts.dry_run); return { removed = {}, would_remove = {}, dry_run = opts.dry_run } end",
			"api.reload = function() calls[#calls + 1] = 'reload'; return { diagnostics = {} } end",
			"require('yap.extras').setup({ use_command = false })",
			"assert(vim.fn.exists(':YapStatus') == 0, 'use_command=false must skip commands')",
			"require('yap.extras').setup()",
			"require('yap.extras').setup({ use_command = true })",
			"for _, name in ipairs({ 'YapStatus', 'YapSync', 'YapUpdate', 'YapClean', 'YapReload' }) do assert(vim.fn.exists(':' .. name) == 2, name .. ' not registered') end",
			"assert(vim.api.nvim_get_commands({})['Yap'] == nil, 'built-in :Yap subcommand must not be registered')",
			"local ok, err = pcall(require('yap.extras').setup, { use_command = 'yes' })",
			"assert(not ok and tostring(err):find('use_command', 1, true), 'invalid use_command accepted')",
			"vim.cmd('YapStatus')",
			"vim.cmd('YapSync')",
			"vim.cmd('YapSync!')",
			"vim.cmd('YapUpdate demo')",
			"vim.cmd('YapClean')",
			"vim.cmd('YapClean!')",
			"vim.cmd('YapReload')",
			"assert(table.concat(calls, ',') == 'status,sync:true,sync:false,update:demo,clean:true,clean:false,reload', 'dispatched: ' .. table.concat(calls, ','))",
		}, "\n")
	)
end)

test("startup: event pattern arrays route each pattern independently", function()
	local dir = new_dir("event-patterns")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.pattern_event_loaded = (vim.g.pattern_event_loaded or 0) + 1\n"
	)
	run_child(
		"event-patterns",
		("yap.setup({ { dir = %q, name = 'event-patterns', event = { { event = 'User', pattern = { 'YapPatOne', 'YapPatTwo' } } } } })"):format(
			dir
		),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPatOther' })",
			"assert(vim.g.pattern_event_loaded == nil, 'unrelated pattern loaded the plugin')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPatOne' })",
			"assert(vim.g.pattern_event_loaded == 1, 'matching pattern did not load the plugin')",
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

test("startup: lazy ft trigger sources the local plugin's own ftdetect", function()
	local dir = new_dir("ftdetect-local")
	write(
		vim.fs.joinpath(dir, "ftdetect/plugin.lua"),
		"vim.filetype.add({ extension = { yapftlocal = 'yapftlocal' } })\n"
	)
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.ftdetect_local_plugin = (vim.g.ftdetect_local_plugin or 0) + 1\n"
	)
	local target = vim.fs.joinpath(TMP, "ftdetect-local-target.yapftlocal")
	write(target, "x")
	run_child(
		"ftdetect-local",
		("yap.setup({ { dir = %q, name = 'ftdetect-local', ft = 'yapftlocal' } })"):format(dir),
		table.concat({
			"assert(vim.bo.filetype == 'yapftlocal', 'filetype ' .. tostring(vim.bo.filetype))",
			"assert(vim.g.ftdetect_local_plugin == 1, 'plugin count ' .. tostring(vim.g.ftdetect_local_plugin))",
		}, "\n"),
		{ target }
	)
end)

test("startup: lazy ft trigger sources the installed plugin's own ftdetect", function()
	local repo = make_repo("ftdetect-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-ftdetect"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", ft = "yapftmanaged" } }, opts)
	yap.sync()
	write(
		vim.fs.joinpath(pack_dir, "opt/demo/ftdetect/demo.lua"),
		"vim.filetype.add({ extension = { yapftmanaged = 'yapftmanaged' } })\n"
	)
	local target = vim.fs.joinpath(TMP, "ftdetect-managed-target.yapftmanaged")
	write(target, "x")
	run_child(
		"ftdetect-managed",
		("yap.setup({ { url = 'file://%s', name = 'demo', ft = 'yapftmanaged', config = function() vim.g.ftdetect_managed_config = (vim.g.ftdetect_managed_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.bo.filetype == 'yapftmanaged', 'filetype ' .. tostring(vim.bo.filetype))",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.ftdetect_managed_config == 1, 'config count ' .. tostring(vim.g.ftdetect_managed_config))",
		}, "\n"),
		{ target }
	)
end)

test("startup: key trigger replays the key through the active mapping", function()
	local dir = new_dir("keys-replay")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.key_replay_loaded = (vim.g.key_replay_loaded or 0) + 1",
			"vim.keymap.set('n', '<F6>', function() vim.g.key_replay_override = (vim.g.key_replay_override or 0) + 1 end)",
		}, "\n")
	)
	run_child(
		"keys-replay",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-replay', keys = {"):format(dir),
			"  { '<F5>', function() vim.g.key_replay_rhs = (vim.g.key_replay_rhs or 0) + 1; return 'ihi' end, expr = true, silent = true },",
			"  { '<F6>', 'ihi', silent = true },",
			"} } })",
		}, "\n"),
		table.concat({
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.key_replay_loaded == 1, 'plugin count ' .. tostring(vim.g.key_replay_loaded))",
			"assert(vim.g.key_replay_rhs == 1, 'expr rhs count ' .. tostring(vim.g.key_replay_rhs))",
			"assert(vim.api.nvim_get_current_line() == 'hi', 'expr result ' .. vim.inspect(vim.api.nvim_get_current_line()))",
			"local map = vim.fn.maparg('<F5>', 'n', false, true)",
			"assert(map.desc == nil, 'declared rhs kept trigger desc ' .. tostring(map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'mx', false)",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"assert(vim.g.key_replay_loaded == 1, 'second key reloaded plugin')",
			"assert(vim.g.key_replay_override == 1, 'plugin mapping did not take precedence')",
		}, "\n")
	)
end)

test("startup: requiring a lazy plugin's Lua module loads it automatically", function()
	local dir = new_dir("auto-require")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.auto_require_loaded = (vim.g.auto_require_loaded or 0) + 1\n")
	write(vim.fs.joinpath(dir, "lua/autoreqmod/init.lua"), "return { value = 'root' }\n")
	write(vim.fs.joinpath(dir, "lua/autoreqmod/sub.lua"), "return { value = 'sub' }\n")
	local blocked = new_dir("auto-require-blocked")
	write(vim.fs.joinpath(blocked, "plugin/plugin.lua"), "vim.g.auto_require_blocked_loaded = true\n")
	write(vim.fs.joinpath(blocked, "lua/blockedmod.lua"), "return { value = 'blocked' }\n")
	run_child(
		"auto-require",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'auto-require', lazy = true, config = function() vim.g.auto_require_config = (vim.g.auto_require_config or 0) + 1 end },"):format(
				dir
			),
			("  { dir = %q, name = 'auto-require-blocked', lazy = true, module = false },"):format(blocked),
			"})",
		}, "\n"),
		table.concat({
			"local sub = require('autoreqmod.sub')",
			"assert(sub.value == 'sub', 'submodule value ' .. tostring(sub.value))",
			"assert(vim.g.auto_require_loaded == 1, 'plugin count ' .. tostring(vim.g.auto_require_loaded))",
			"assert(vim.g.auto_require_config == 1, 'config count ' .. tostring(vim.g.auto_require_config))",
			"local root = require('autoreqmod')",
			"assert(root.value == 'root', 'root value ' .. tostring(root.value))",
			"assert(vim.g.auto_require_loaded == 1, 'plugin reloaded ' .. tostring(vim.g.auto_require_loaded))",
			"assert(not pcall(require, 'blockedmod'), 'module=false plugin was auto-loaded')",
			"assert(vim.g.auto_require_blocked_loaded == nil, 'module=false plugin files were sourced')",
		}, "\n")
	)
end)

test("startup: auto-require prefers normalized-name and Lua providers", function()
	local named = new_dir("auto-order-named")
	write(vim.fs.joinpath(named, "plugin/plugin.lua"), "vim.g.auto_order_named = (vim.g.auto_order_named or 0) + 1\n")
	write(vim.fs.joinpath(named, "lua/sharedmod.lua"), "return { from = 'named' }\n")
	local other = new_dir("auto-order-other")
	write(vim.fs.joinpath(other, "plugin/plugin.lua"), "vim.g.auto_order_other = (vim.g.auto_order_other or 0) + 1\n")
	write(vim.fs.joinpath(other, "lua/sharedmod.lua"), "return { from = 'other' }\n")
	local bin = new_dir("auto-order-bin")
	write(vim.fs.joinpath(bin, "plugin/plugin.lua"), "vim.g.auto_order_bin = (vim.g.auto_order_bin or 0) + 1\n")
	write(vim.fs.joinpath(bin, "lua/mixedmod.so"), "not a real shared object\n")
	local lua = new_dir("auto-order-lua")
	write(vim.fs.joinpath(lua, "plugin/plugin.lua"), "vim.g.auto_order_lua = (vim.g.auto_order_lua or 0) + 1\n")
	write(vim.fs.joinpath(lua, "lua/mixedmod.lua"), "return { from = 'lua' }\n")
	run_child(
		"auto-require-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'aaa-provider', lazy = true },"):format(other),
			("  { dir = %q, name = 'sharedmod.nvim', lazy = true },"):format(named),
			("  { dir = %q, name = 'aaa-bin-provider', lazy = true },"):format(bin),
			("  { dir = %q, name = 'zzz-lua-provider', lazy = true },"):format(lua),
			"})",
		}, "\n"),
		table.concat({
			"local shared = require('sharedmod')",
			"assert(shared.from == 'named', 'normalized-name provider did not win: ' .. tostring(shared.from))",
			"assert(vim.g.auto_order_named == 1, 'named provider plugin not loaded')",
			"assert(vim.g.auto_order_other == nil, 'alphabetical provider was loaded')",
			"local mixed = require('mixedmod')",
			"assert(mixed.from == 'lua', 'Lua provider did not beat binary: ' .. tostring(mixed.from))",
			"assert(vim.g.auto_order_lua == 1, 'Lua provider plugin not loaded')",
			"assert(vim.g.auto_order_bin == nil, 'binary provider was loaded')",
		}, "\n")
	)
end)

test("startup: selecting a lazy plugin's colorscheme loads the plugin", function()
	local dir = new_dir("auto-colorscheme")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.auto_colorscheme_loaded = (vim.g.auto_colorscheme_loaded or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(dir, "colors/autocolorscheme.lua"),
		"vim.g.auto_colorscheme_file = (vim.g.auto_colorscheme_file or 0) + 1\n"
	)
	run_child(
		"auto-colorscheme",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'auto-colorscheme', lazy = true, config = function() vim.g.auto_colorscheme_config = (vim.g.auto_colorscheme_config or 0) + 1 end },"):format(
				dir
			),
			"})",
			"local color_ok, color_err = pcall(vim.cmd, 'colorscheme autocolorscheme')",
			"assert(color_ok, tostring(color_err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.auto_colorscheme_loaded == 1, 'plugin count ' .. tostring(vim.g.auto_colorscheme_loaded))",
			"assert(vim.g.auto_colorscheme_config == 1, 'config count ' .. tostring(vim.g.auto_colorscheme_config))",
			"assert(vim.g.auto_colorscheme_file == 1, 'colorscheme count ' .. tostring(vim.g.auto_colorscheme_file))",
		}, "\n")
	)
end)

test("startup: active runtimepath colorscheme wins over a lazy plugin with the same name", function()
	local active = new_dir("active-colorscheme")
	local lazy = new_dir("lazy-colorscheme")
	write(vim.fs.joinpath(active, "colors/sharedcolor.vim"), "let g:shared_color = 'active'\n")
	write(vim.fs.joinpath(lazy, "colors/sharedcolor.lua"), "vim.g.shared_color = 'lazy'\n")
	write(vim.fs.joinpath(lazy, "plugin/plugin.lua"), "vim.g.shared_color_lazy_loaded = true\n")
	run_child(
		"active-colorscheme",
		table.concat({
			("vim.opt.rtp:prepend(%q)"):format(active),
			"yap.setup({",
			("  { dir = %q, name = 'lazy-colorscheme', lazy = true },"):format(lazy),
			"})",
			"local color_ok, color_err = pcall(vim.cmd, 'colorscheme sharedcolor')",
			"assert(color_ok, tostring(color_err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.shared_color == 'active', 'colorscheme ' .. tostring(vim.g.shared_color))",
			"assert(vim.g.shared_color_lazy_loaded == nil, 'lazy plugin loaded despite active colorscheme')",
		}, "\n")
	)
end)

test("startup: lazy vim colorscheme loads its plugin", function()
	local dir = new_dir("lazy-vim-colorscheme")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.vim_color_loaded = (vim.g.vim_color_loaded or 0) + 1\n")
	write(vim.fs.joinpath(dir, "colors/vimcolor.vim"), "let g:vim_color_file = get(g:, 'vim_color_file', 0) + 1\n")
	run_child(
		"lazy-vim-colorscheme",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'lazy-vim-colorscheme', lazy = true },"):format(dir),
			"})",
			"local color_ok, color_err = pcall(vim.cmd, 'colorscheme vimcolor')",
			"assert(color_ok, tostring(color_err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.vim_color_loaded == 1, 'plugin count ' .. tostring(vim.g.vim_color_loaded))",
			"assert(vim.g.vim_color_file == 1, 'colorscheme count ' .. tostring(vim.g.vim_color_file))",
		}, "\n")
	)
end)

test("startup: managed manifest module/colors indexes work and old manifests fall back", function()
	local function make_managed_repo(label, files)
		local repo = new_dir(label)
		sh({ "git", "init", "-q", "-b", "main" }, repo)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
		sh({ "git", "config", "user.name", "yap tests" }, repo)
		for rel, content in pairs(files) do
			write(vim.fs.joinpath(repo, rel), content)
		end
		sh({ "git", "add", "-A" }, repo)
		sh({ "git", "commit", "-qm", "initial" }, repo)
		return repo
	end
	local module_repo = make_managed_repo("manifest-module-src", {
		["plugin/plugin.lua"] = "vim.g.manifest_module_plugin = (vim.g.manifest_module_plugin or 0) + 1\n",
		["lua/managedauto.lua"] = "return { value = 'managed' }\n",
		["lua/managedauto/sub.lua"] = "return { value = 'managed-sub' }\n",
	})
	local color_repo = make_managed_repo("manifest-color-src", {
		["plugin/plugin.lua"] = "vim.g.manifest_color_plugin = (vim.g.manifest_color_plugin or 0) + 1\n",
		["lua/blockedmanaged.lua"] = "return { value = 'blocked' }\n",
		["colors/managedcolor.lua"] = "vim.g.manifest_color_file = (vim.g.manifest_color_file or 0) + 1\n",
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-manifest-index"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(pack_dir)
	local url_a = "file://" .. module_repo
	local url_b = "file://" .. color_repo
	yap.setup({
		{ url = url_a, name = "managed-module", lazy = true },
		{ url = url_b, name = "managed-color", lazy = true, module = false },
	}, opts)
	local synced = yap.sync()
	assert(#synced.installed == 2 and #synced.failed == 0, vim.inspect(synced))
	local manifest = vim.json.decode(read(manifest_path))
	assert(
		vim.deep_equal(manifest.plugins["managed-module"].modules, { "managedauto", "managedauto.sub" }),
		vim.inspect(manifest.plugins["managed-module"])
	)
	assert(
		vim.deep_equal(manifest.plugins["managed-color"].modules, { "blockedmanaged" }),
		vim.inspect(manifest.plugins["managed-color"])
	)
	assert(
		vim.deep_equal(manifest.plugins["managed-color"].colors, { "managedcolor" }),
		vim.inspect(manifest.plugins["managed-color"])
	)

	local module_setup = ("yap.setup({ { url = %q, name = 'managed-module', lazy = true }, { url = %q, name = 'managed-color', lazy = true, module = false } }, { pack_dir = %q })"):format(
		url_a,
		url_b,
		pack_dir
	)
	local module_body = table.concat({
		"local blocked_ok, blocked_err = pcall(require, 'blockedmanaged')",
		"assert(not blocked_ok and tostring(blocked_err):find('module = false', 1, true), tostring(blocked_err))",
		"assert(vim.g.manifest_color_plugin == nil, 'module=false plugin loaded on blocked require')",
		"local mod = require('managedauto')",
		"assert(mod.value == 'managed', 'module value ' .. tostring(mod.value))",
		"assert(vim.g.manifest_module_plugin == 1, 'module plugin count ' .. tostring(vim.g.manifest_module_plugin))",
		"local sub = require('managedauto.sub')",
		"assert(sub.value == 'managed-sub', 'submodule value ' .. tostring(sub.value))",
		"assert(vim.g.manifest_module_plugin == 1, 'module plugin reloaded')",
	}, "\n")
	local color_pre = table.concat({
		module_setup,
		"local color_ok, color_err = pcall(vim.cmd, 'colorscheme managedcolor')",
		"assert(color_ok, tostring(color_err))",
	}, "\n")
	local color_body = table.concat({
		"assert(vim.g.manifest_color_plugin == 1, 'color plugin count ' .. tostring(vim.g.manifest_color_plugin))",
		"assert(vim.g.manifest_color_file == 1, 'color file count ' .. tostring(vim.g.manifest_color_file))",
	}, "\n")
	local function run_index_children(label)
		run_child(label .. "-module", module_setup, module_body)
		run_child(label .. "-color", color_pre, color_body)
	end
	run_index_children("manifest-plan-index")

	-- Remove the optional index fields to simulate an old version-1 manifest: fs fallback must still work.
	local old_manifest = vim.deepcopy(manifest)
	for _, id in ipairs({ "managed-module", "managed-color" }) do
		old_manifest.plugins[id].modules = nil
		old_manifest.plugins[id].colors = nil
	end
	write(manifest_path, vim.json.encode(old_manifest))
	assert(manifestlib.read(pack_dir) ~= nil, "old-style manifest rewrite was rejected")
	run_index_children("manifest-plan-old-fallback")
end)

test("startup: key triggers detach when another path loads the plugin", function()
	local dir = new_dir("keys-detach")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.key_detach_plugin = (vim.g.key_detach_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapKeyDetach', function() vim.g.key_detach_cmd = true end, { force = true })",
		}, "\n")
	)
	run_child(
		"keys-detach",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-detach', cmd = 'YapKeyDetach', keys = {"):format(dir),
			"  '<F7>',",
			"  { '<F8>', rhs = function() vim.g.key_detach_rhs = (vim.g.key_detach_rhs or 0) + 1 end, desc = 'detach rhs' },",
			"} } })",
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F7>', 'n') ~= '', 'trigger missing before load')",
			"assert(vim.fn.maparg('<F8>', 'n') ~= '', 'rhs trigger missing before load')",
			"vim.cmd('YapKeyDetach')",
			"assert(vim.g.key_detach_plugin == 1, 'plugin not loaded')",
			"assert(vim.fn.maparg('<F7>', 'n') == '', 'no-rhs key trigger remained installed')",
			"assert(vim.fn.maparg('<F8>', 'n') ~= '', 'declared rhs mapping disappeared')",
			"local map = vim.fn.maparg('<F8>', 'n', false, true)",
			"assert(map.desc == 'detach rhs', 'rhs desc ' .. tostring(map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F8>', true, false, true), 'mx', false)",
			"assert(vim.g.key_detach_rhs == 1, 'rhs count ' .. tostring(vim.g.key_detach_rhs))",
			"assert(vim.g.key_detach_plugin == 1, 'rhs press reloaded plugin')",
		}, "\n")
	)
end)

test("startup: loading a plugin removes its command stubs before sourcing", function()
	local dir = new_dir("cmd-stub-detach")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cmd_stub_loaded = (vim.g.cmd_stub_loaded or 0) + 1",
			"if vim.fn.exists(':YapCmdStubDetach') == 0 then",
			"  vim.g.cmd_stub_defined = 1",
			"  vim.api.nvim_create_user_command('YapCmdStubDetach', function() vim.g.cmd_stub_ran = true end, {})",
			"end",
		}, "\n")
	)
	run_child(
		"cmd-stub-detach",
		table.concat({
			("yap.setup({ { dir = %q, name = 'cmd-stub-detach', cmd = 'YapCmdStubDetach', event = 'User YapCmdStubDetachLoad' } } )"):format(
				dir
			),
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapCmdStubDetach') == 2, 'command stub was not installed')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapCmdStubDetachLoad' })",
		}, "\n"),
		table.concat({
			"assert(vim.g.cmd_stub_loaded == 1, 'plugin not loaded')",
			"assert(vim.g.cmd_stub_defined == 1, 'stub blocked the plugin command')",
			"vim.cmd('YapCmdStubDetach')",
			"assert(vim.g.cmd_stub_ran == true, 'plugin command did not run')",
		}, "\n")
	)
end)

test("startup: key map options survive trigger cleanup and apply to the declared rhs", function()
	local dir = new_dir("keys-options")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.key_options_loaded = (vim.g.key_options_loaded or 0) + 1",
			"vim.api.nvim_create_user_command('YapKeyOptionsLoad', function() vim.g.key_options_cmd = true end, { force = true })",
		}, "\n")
	)
	run_child(
		"keys-options",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-options', cmd = 'YapKeyOptionsLoad', keys = {"):format(dir),
			"  { '<F4>', rhs = function() return 'lt' end, expr = true, silent = true, nowait = true, script = true, replace_keycodes = false, unique = true, desc = 'decl' },",
			"} } })",
		}, "\n"),
		table.concat({
			"local before = vim.fn.maparg('<F4>', 'n', false, true)",
			"assert(before.desc == 'decl', 'trigger desc ' .. tostring(before.desc))",
			"assert(before.nowait == 1, 'trigger nowait ' .. tostring(before.nowait))",
			"vim.cmd('YapKeyOptionsLoad')",
			"assert(vim.g.key_options_loaded == 1, 'plugin not loaded')",
			"local after = vim.fn.maparg('<F4>', 'n', false, true)",
			"assert(after.desc == 'decl', 'rhs desc ' .. tostring(after.desc))",
			"assert(after.nowait == 1, 'rhs nowait ' .. tostring(after.nowait))",
			"assert(after.silent == 1, 'rhs silent ' .. tostring(after.silent))",
			"assert(after.expr == 1, 'rhs expr ' .. tostring(after.expr))",
			"assert(after.script == 1, 'rhs script ' .. tostring(after.script))",
			"assert(after.replace_keycodes == 0, 'rhs replace_keycodes ' .. tostring(after.replace_keycodes))",
		}, "\n")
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

test("startup: eager package found in opt/ loads natively instead of assuming start scan", function()
	local pack_dir = vim.fs.joinpath(new_dir("pack-moved-kind"), "pack", "yap")
	local pkg = vim.fs.joinpath(pack_dir, "opt", "moved-start")
	write(vim.fs.joinpath(pkg, "plugin/plugin.lua"), "vim.g.moved_plugin = (vim.g.moved_plugin or 0) + 1\n")
	write(vim.fs.joinpath(pkg, "after/plugin/plugin.lua"), "vim.g.moved_after = (vim.g.moved_after or 0) + 1\n")
	write(vim.fs.joinpath(pkg, "lua/movedmod.lua"), "return { value = 'ok' }\n")

	run_child(
		"moved-kind",
		("yap.setup({ { url = 'https://example.invalid/moved-start', name = 'moved-start', config = function() vim.g.moved_config = require('movedmod').value end } }, { pack_dir = %q })"):format(
			pack_dir
		),
		table.concat({
			"assert(vim.g.moved_plugin == 1, 'moved plugin count ' .. tostring(vim.g.moved_plugin))",
			"assert(vim.g.moved_after == 1, 'moved after count ' .. tostring(vim.g.moved_after))",
			"assert(vim.g.moved_config == 'ok', 'moved config ' .. tostring(vim.g.moved_config))",
		}, "\n")
	)
end)

test("self: detect_dir locates the checkout the modules were loaded from", function()
	local selfmod = require("yap.internal.self")
	assert(selfmod.detect_dir() == ROOT, "detect_dir: " .. tostring(selfmod.detect_dir()))
end)

test("update: self-update is opt-in and fast-forwards a clean default-branch clone only", function()
	local upstream = new_dir("self-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(TMP, "self-checkout")
	sh({ "git", "clone", "-q", upstream, clone })
	sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
	sh({ "git", "config", "user.name", "yap tests" }, clone)
	local initial = git_rev(clone, "HEAD")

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

	assert(run({ self_dir = clone, self_src = upstream, self = false }).self == nil, "self=false must skip self-update")
	assert(
		run({ self_dir = clone, self_src = upstream, self = true }).self.state == "up-to-date",
		"fresh clone is current"
	)

	local tip = advance_upstream("two")
	-- Default update() does not touch yap's own checkout; self = true opts in.
	local default_report = run({ self_dir = clone, self_src = upstream })
	assert(default_report.self == nil, "default update checked self: " .. vim.inspect(default_report.self))
	assert(git_rev(clone, "HEAD") == initial, "default update moved yap checkout")
	local report = run({ self_dir = clone, self_src = upstream, self = true })
	assert(report.self.state == "updated", "expected updated, got " .. report.self.state)
	assert(report.self.new == tip, "reported new rev mismatch")
	assert(git_rev(clone, "HEAD") == tip, "clone HEAD did not move")

	assert(
		run({ self_dir = clone, self_src = upstream, self = true }).self.state == "up-to-date",
		"second run is current"
	)

	advance_upstream("three")
	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { local = true }\n")
	assert(
		run({ self_dir = clone, self_src = upstream, self = true }).self.state == "skipped-dirty",
		"dirty tree must not move"
	)
	sh({ "git", "checkout", "-q", "--", "lua/yap/init.lua" }, clone)

	sh({ "git", "checkout", "-qb", "feature" }, clone)
	assert(
		run({ self_dir = clone, self_src = upstream, self = true }).self.state == "skipped-off-branch",
		"off-branch must not move"
	)
	sh({ "git", "checkout", "-q", "main" }, clone)

	-- A diverged clone (local commit on top) is never merged; only true fast-forwards apply.
	write(vim.fs.joinpath(clone, "local-note.lua"), "local\n")
	sh({ "git", "add", "-A" }, clone)
	sh({ "git", "commit", "-qm", "local" }, clone)
	local diverged = run({ self_dir = clone, self_src = upstream, self = true }).self.state
	assert(diverged == "skipped-diverged" or diverged == "skipped-dirty", "diverged: " .. diverged)
	sh({ "git", "reset", "-q", "--hard", "origin/main" }, clone)

	-- Name filter: `yap` addresses the self-update target when opted in.
	advance_upstream("four")
	report = run({ self_dir = clone, self_src = upstream, self = true }, { "yap" })
	assert(report.self.state == "updated", "named self update failed: " .. report.self.state)
end)
