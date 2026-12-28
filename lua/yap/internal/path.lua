--- Path handling shared by runtime plan code and the installer/build path: escaping for 'runtimepath', Vim globs and
--- `:source`, where commas, `$`, `#`, `%`, wildcards and backticks would otherwise be interpreted.
local M = {}

-- 'runtimepath' is a comma-separated option: a path containing a comma needs `\,`, and Neovim expands environment
-- variables and wildcards in option entries, so literal `$` and glob metacharacters need a backslash as well.
---@param path string
---@return string
function M.rtp_escape(path)
	if not path:find("[\\,%[%]{}*?$`]") then
		return path
	end
	return (path:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$`])", "\\%1"))
end

-- Split a raw 'runtimepath' option value on unescaped commas, keeping each entry's original escaping so entries we do
-- not touch round-trip unchanged (including trailing empty entries).
---@param rtp string
---@return string[]
function M.rtp_split(rtp)
	if rtp == "" then
		return {}
	end
	local entries = {}
	local start = 1
	local i = 1
	local len = #rtp
	while i <= len do
		local ch = rtp:sub(i, i)
		if ch == "\\" and i < len then
			i = i + 2
		elseif ch == "," then
			entries[#entries + 1] = rtp:sub(start, i - 1)
			start = i + 1
			i = i + 1
		else
			i = i + 1
		end
	end
	entries[#entries + 1] = rtp:sub(start)
	return entries
end

---@param raw string
---@return string
function M.rtp_unescape(raw)
	if not raw:find("\\", 1, true) then
		return raw
	end
	local out = {}
	local i = 1
	local len = #raw
	while i <= len do
		local ch = raw:sub(i, i)
		if ch == "\\" and i < len then
			out[#out + 1] = raw:sub(i + 1, i + 1)
			i = i + 2
		else
			out[#out + 1] = ch
			i = i + 1
		end
	end
	return table.concat(out)
end

--- Prepend `path` to 'runtimepath' without materializing the option through `vim.opt.rtp`; escapes commas, `$` and
--- wildcard metacharacters because Neovim expands them in option values, and leaves an already-present entry in place.
---@param path string
function M.prepend_rtp(path)
	local rtp = vim.o.runtimepath
	if rtp == "" then
		vim.o.runtimepath = M.rtp_escape(path)
		return
	end
	for _, raw in ipairs(M.rtp_split(rtp)) do
		if M.rtp_unescape(raw) == path then
			return
		end
	end
	vim.o.runtimepath = M.rtp_escape(path) .. "," .. rtp
end

--- Append `path` to 'runtimepath' using the same escaping/deduplication as prepend_rtp.
---@param path string
function M.append_rtp(path)
	local rtp = vim.o.runtimepath
	if rtp == "" then
		vim.o.runtimepath = M.rtp_escape(path)
		return
	end
	for _, raw in ipairs(M.rtp_split(rtp)) do
		if M.rtp_unescape(raw) == path then
			return
		end
	end
	vim.o.runtimepath = rtp .. "," .. M.rtp_escape(path)
end

-- Vim's glob magic for one literal path segment. Neovim has no globescape(): prefix every metacharacter (and the
-- backslash itself) so a pkg dir containing e.g. brackets or `$HOME` still matches by name instead of being read as a
-- pattern or environment variable.
---@param segment string
---@return string
function M.glob_escape(segment)
	return (segment:gsub("[\\%[%]{}*?$`]", "\\%0"))
end

local source_env_counter = 0

-- `:source` expands `$VAR`/`${VAR}` even with `magic.file = false`, which breaks literal paths containing `$`.
-- Rewrite each `$` token to a temporary environment variable whose value is the original literal token, then source
-- the resulting path through the structured command API. Values are not re-expanded, so the literal path is opened;
-- `magic.file = false, bar = false` protects `#`, `%`, wildcards and `|` at the same time.
---@param path string
function M.safe_source(path)
	local target = path
	local saved
	if path:find("$", 1, true) then
		saved = {}
		local out = {}
		local i = 1
		local len = #path
		while i <= len do
			if path:sub(i, i) == "$" then
				local token_end
				local brace_name, brace_stop = path:match("^%$%{([A-Za-z_][A-Za-z0-9_]*)%}()", i)
				if brace_name then
					token_end = brace_stop - 1
				else
					local name, name_stop = path:match("^%$([A-Za-z_][A-Za-z0-9_]*)()", i)
					token_end = name and (name_stop - 1) or i
				end
				source_env_counter = source_env_counter + 1
				local tmp = "YAPSRC" .. source_env_counter
				while vim.env[tmp] ~= nil do
					tmp = tmp .. "X"
				end
				vim.env[tmp] = path:sub(i, token_end)
				saved[#saved + 1] = tmp
				out[#out + 1] = "${" .. tmp .. "}"
				i = token_end + 1
			else
				local next_dollar = path:find("$", i + 1, true)
				if next_dollar then
					out[#out + 1] = path:sub(i, next_dollar - 1)
					i = next_dollar
				else
					out[#out + 1] = path:sub(i)
					break
				end
			end
		end
		target = table.concat(out)
	end
	local ok, err = pcall(vim.cmd.source, { target, magic = { file = false, bar = false } })
	if saved then
		for _, tmp in ipairs(saved) do
			vim.env[tmp] = nil
		end
	end
	if not ok then
		error(err, 0)
	end
end

--- Remove a file or directory tree using literal filesystem paths. `vim.fs.rm` expands `$VAR`/wildcards in path
--- components, so a literal `$HOME` or backtick path fails or targets the wrong directory.
---@param path string
function M.rm(path)
	local st = vim.uv.fs_lstat(path)
	if not st then
		return
	end
	if st.type == "directory" then
		local handle = vim.uv.fs_scandir(path)
		if handle then
			while true do
				local name = vim.uv.fs_scandir_next(handle)
				if not name then
					break
				end
				M.rm(path .. "/" .. name)
			end
		end
		pcall(vim.uv.fs_rmdir, path)
	else
		pcall(vim.uv.fs_unlink, path)
	end
end

return M
