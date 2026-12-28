--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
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

test("compile: precomputes module arrays and local native-runtime flags", function()
	local compiled = yap.compile({
		{ "author/modstr", name = "modstr", module = "modstr.mod" },
		{ "author/modtable", name = "modtable", module = { "modtable", "modtable.sub" } },
		{ "author/modfalse", name = "modfalse", module = false },
		{ "author/modnil", name = "modnil" },
		{ dir = "/tmp/yap-plain-local", name = "plainlocal" },
		{ dir = "/tmp/yap,comma-local", name = "commalocal" },
		{ dir = "/tmp/yap-$special[]{}", name = "speciallocal" },
	})
	local modstr = compiled.registry.modstr
	assert(modstr.module == "modstr.mod", "public module string changed")
	assert(vim.deep_equal(modstr.modules, { "modstr.mod" }), "string module not normalized")
	local modtable = compiled.registry.modtable
	assert(modtable.module[1] == "modtable" and modtable.module[2] == "modtable.sub", "public module table changed")
	assert(
		vim.deep_equal(modtable.modules, { "modtable", "modtable.sub" }),
		"table module not normalized: " .. vim.inspect(modtable.modules)
	)
	assert(compiled.registry.modfalse.module == false and compiled.registry.modfalse.modules == nil, "module=false")
	assert(compiled.registry.modnil.module == nil and compiled.registry.modnil.modules == nil, "module=nil")
	assert(vim.tbl_contains(compiled.routes.modules["modstr.mod"], "modstr"), "string module route missing")
	assert(vim.tbl_contains(compiled.routes.modules.modtable, "modtable"), "table module route missing")
	assert(vim.tbl_contains(compiled.routes.modules["modtable.sub"], "modtable"), "submodule route missing")
	assert(compiled.routes.modules[""] == nil, "false/nil module registered a route")
	assert(compiled.registry.plainlocal.local_native_runtime_ok == true, "plain local dir flagged special")
	assert(compiled.registry.commalocal.local_native_runtime_ok == true, "comma local dir should stay native-ok")
	assert(compiled.registry.speciallocal.local_native_runtime_ok == false, "special local dir not flagged")
end)

test("compile: empty trigger fields still make a plugin lazy unless lazy is false", function()
	local compiled = yap.compile({
		{ "author/empty-ft", ft = {} },
		{ "author/empty-event", event = {} },
		{ "author/forced-eager", ft = {}, lazy = false },
	})
	assert(compiled.registry["empty-ft"].eager == false, "empty ft must stay lazy")
	assert(compiled.registry["empty-ft"].pack_kind == "opt", "empty ft goes to opt/")
	assert(compiled.registry["empty-event"].eager == false, "empty event must stay lazy")
	assert(compiled.registry["forced-eager"].eager == true, "lazy=false must force eager")
	assert(compiled.registry["forced-eager"].pack_kind == "start", "lazy=false goes to start/")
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

test("compile: event specs accept pattern arrays and nested event lists", function()
	local compiled = yap.compile({
		{
			"author/patterns",
			name = "patterns",
			event = { { event = { "BufReadPost", "BufWritePre" }, pattern = { "*.rs", "*.toml" } } },
		},
		{ "author/nested", name = "nested", event = { { "User", "BufNewFile" } } },
	})
	local function has_variant(event, pattern, id)
		for _, variant in ipairs(compiled.routes.events[event] or {}) do
			if variant.pattern == pattern and vim.tbl_contains(variant.ids, id) then
				return true
			end
		end
		return false
	end
	assert(has_variant("BufReadPost", "*.rs", "patterns"), "first array pattern missing")
	assert(has_variant("BufReadPost", "*.toml", "patterns"), "second array pattern missing")
	assert(has_variant("BufWritePre", "*.rs", "patterns"), "event array missing")
	assert(has_variant("User", nil, "nested"), "nested list event missing")
	assert(has_variant("BufNewFile", nil, "nested"), "second nested list event missing")
end)
