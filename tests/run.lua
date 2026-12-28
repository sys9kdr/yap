--- yap test suite. Run with:  nvim -l tests/run.lua
---
--- Test fragments live under tests/suite/*.lua and are concatenated in lexical order into one chunk so
--- helpers and section-local declarations keep the same shared lexical scope as the old single-file suite.
--- The runner fragment preserves sequential, sharded, indexed, cached and parallel-worker modes.
local source = debug.getinfo(1, "S").source:sub(2)
local ROOT = vim.fn.fnamemodify(source, ":p:h:h")
local suite_dir = ROOT .. "/tests/suite"
local files = vim.fn.glob(suite_dir .. "/*.lua", false, true)
table.sort(files)
local parts = {}
for _, path in ipairs(files) do
	parts[#parts + 1] = table.concat(vim.fn.readfile(path), "\n")
end
local chunk, err = load(table.concat(parts, "\n\n"), "@" .. ROOT .. "/tests/run.lua")
if not chunk then
	vim.api.nvim_err_writeln("yap tests: failed to load suite: " .. tostring(err))
	vim.cmd("cq")
end
chunk()
