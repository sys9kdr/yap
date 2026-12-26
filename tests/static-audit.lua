--- Offline static source audit for yap.
--- Run with: nvim -l tests/static-audit.lua
---
--- Fast, deterministic checks intended for shift-left CI:
---   1. hot startup modules only require yap.spec/yap.plan at top level
---   2. lua/ uses vim.uv (never vim.loop) and no shell/process execution APIs
---   3. every .lua file parses with loadfile and avoids Lua 5.2+ APIs/removed modules
---   4. every literal require("yap...") resolves to a module under lua/
---   5. NOTICE/LICENSE exist and after/plugin/yap.lua stays require-free
---   6. LuaCATS type references resolve to defined classes/aliases or known builtins
---   7. annotation-only type modules (e.g. lua/yap/types.lua) stay runtime-free and unrequired
local uv = vim.uv

local function dirname(path)
	return path:match("^(.*)/[^/]*$") or "."
end

local function_source = debug.getinfo(1, "S").source
if function_source:sub(1, 1) ~= "@" then
	error("static-audit: run this script as a file", 0)
end
local script_path = function_source:sub(2)
if script_path:sub(1, 1) ~= "/" then
	script_path = uv.cwd() .. "/" .. script_path
end
local ROOT = dirname(dirname(script_path))

local function read_file(path)
	local fd, err = uv.fs_open(path, "r", 420)
	if not fd then
		error(("static-audit: could not open %s for reading: %s"):format(path, tostring(err)), 0)
	end
	local stat, serr = uv.fs_fstat(fd)
	if not stat then
		pcall(uv.fs_close, fd)
		error(("static-audit: could not stat %s: %s"):format(path, tostring(serr)), 0)
	end
	local content = ""
	if stat.size > 0 then
		local data, rerr = uv.fs_read(fd, stat.size, 0)
		if not data then
			pcall(uv.fs_close, fd)
			error(("static-audit: could not read %s: %s"):format(path, tostring(rerr)), 0)
		end
		content = data
	end
	pcall(uv.fs_close, fd)
	return content
end

local function is_file(path)
	local stat = uv.fs_stat(path)
	return stat ~= nil and stat.type == "file"
end

local function list_lua_files()
	local files = {}
	local function walk(rel)
		local abs = rel == "" and ROOT or ROOT .. "/" .. rel
		local stat = uv.fs_stat(abs)
		if not stat then
			return
		end
		if stat.type == "file" then
			if rel:sub(-4) == ".lua" then
				files[#files + 1] = rel
			end
			return
		end
		if stat.type ~= "directory" then
			return
		end
		local base = abs:match("([^/]+)$") or abs
		if base == ".git" then
			return
		end
		local scan = uv.fs_scandir(abs)
		if not scan then
			return
		end
		local entries = {}
		while true do
			local name = uv.fs_scandir_next(scan)
			if not name then
				break
			end
			entries[#entries + 1] = name
		end
		table.sort(entries)
		for _, name in ipairs(entries) do
			walk(rel == "" and name or rel .. "/" .. name)
		end
	end
	walk("")
	table.sort(files)
	return files
end

local function long_bracket(src, pos)
	if src:sub(pos, pos) ~= "[" then
		return nil
	end
	local p = pos + 1
	local eq = 0
	while src:sub(p, p) == "=" do
		eq = eq + 1
		p = p + 1
	end
	if src:sub(p, p) == "[" then
		return eq, p + 1
	end
	return nil
end

local function lex(src)
	local tokens = {}
	local comments = {}
	local i, n, line = 1, #src, 1
	local function at(pos)
		return src:sub(pos, pos)
	end
	local function advance(count)
		for _ = 1, count or 1 do
			if src:sub(i, i) == "\n" then
				line = line + 1
			end
			i = i + 1
		end
	end
	while i <= n do
		local c = at(i)
		if c == "\n" or c == "\r" or c == " " or c == "\t" or c == "\v" or c == "\f" then
			advance()
		elseif c == "-" and at(i + 1) == "-" then
			local level, content_start = long_bracket(src, i + 2)
			if level then
				advance(content_start - i)
				local closer = "]" .. string.rep("=", level) .. "]"
				local found = src:find(closer, i, true)
				if found then
					advance(found + #closer - i)
				else
					advance(n - i + 1)
				end
			else
				local comment_start = i
				local comment_line = line
				while i <= n and at(i) ~= "\n" do
					advance()
				end
				local text = src:sub(comment_start, i - 1)
				if text:sub(1, 3) == "---" then
					comments[#comments + 1] = { line = comment_line, text = text }
				end
			end
		elseif c == "[" then
			local level, content_start = long_bracket(src, i)
			if level then
				local start_line = line
				advance(content_start - i)
				if at(i) == "\r" then
					advance()
				end
				if at(i) == "\n" then
					advance()
				end
				local closer = "]" .. string.rep("=", level) .. "]"
				local found = src:find(closer, i, true)
				local content
				if found then
					content = src:sub(i, found - 1)
					advance(found + #closer - i)
				else
					content = src:sub(i)
					advance(n - i + 1)
				end
				tokens[#tokens + 1] = { kind = "string", value = content, line = start_line }
			else
				tokens[#tokens + 1] = { kind = "symbol", value = "[", line = line }
				advance()
			end
		elseif c == '"' or c == "'" then
			local quote = c
			local start_line = line
			local parts = {}
			advance()
			while i <= n do
				local ch = at(i)
				if ch == quote then
					advance()
					break
				elseif ch == "\\" then
					local nextc = at(i + 1)
					advance(2)
					if nextc == "n" then
						parts[#parts + 1] = "\n"
					elseif nextc == "t" then
						parts[#parts + 1] = "\t"
					elseif nextc == "r" then
						parts[#parts + 1] = "\r"
					elseif nextc == "a" then
						parts[#parts + 1] = "\a"
					elseif nextc == "b" then
						parts[#parts + 1] = "\b"
					elseif nextc == "f" then
						parts[#parts + 1] = "\f"
					elseif nextc == "v" then
						parts[#parts + 1] = "\v"
					elseif nextc == "\\" or nextc == '"' or nextc == "'" or nextc == "\n" then
						parts[#parts + 1] = nextc
					elseif nextc == "z" then
						while i <= n and at(i):match("%s") do
							advance()
						end
					elseif nextc and nextc:match("%d") then
						local digits = nextc
						for _ = 1, 2 do
							local d = at(i)
							if d and d:match("%d") then
								digits = digits .. d
								advance()
							else
								break
							end
						end
						parts[#parts + 1] = string.char(tonumber(digits) % 256)
					else
						parts[#parts + 1] = nextc or ""
					end
				else
					parts[#parts + 1] = ch
					advance()
				end
			end
			tokens[#tokens + 1] = { kind = "string", value = table.concat(parts), line = start_line }
		elseif c:match("[%a_]") then
			local start_line = line
			local start = i
			while i <= n and at(i):match("[%w_]") do
				advance()
			end
			tokens[#tokens + 1] = { kind = "name", value = src:sub(start, i - 1), line = start_line }
		elseif c:match("%d") or (c == "." and at(i + 1):match("%d")) then
			local start_line = line
			local start = i
			local prev = ""
			while i <= n do
				local ch = at(i)
				if
					ch:match("[%w_.]")
					or ((ch == "+" or ch == "-") and (prev == "e" or prev == "E" or prev == "p" or prev == "P"))
				then
					prev = ch
					advance()
				else
					break
				end
			end
			tokens[#tokens + 1] = { kind = "number", value = src:sub(start, i - 1), line = start_line }
		else
			local sym = c
			if c == "." and at(i + 1) == "." then
				if at(i + 2) == "." then
					sym = "..."
				else
					sym = ".."
				end
			elseif (c == "=" or c == "~" or c == "<" or c == ">") and at(i + 1) == "=" then
				sym = c .. "="
			elseif c == ":" and at(i + 1) == ":" then
				sym = "::"
			end
			tokens[#tokens + 1] = { kind = "symbol", value = sym, line = line }
			advance(#sym)
		end
	end
	return tokens, comments
end

local function function_depths(tokens)
	local depths = {}
	local stack = {}
	local func_depth = 0
	for i, tok in ipairs(tokens) do
		depths[i] = func_depth
		if tok.kind == "name" then
			local v = tok.value
			if v == "function" then
				stack[#stack + 1] = { kind = "function" }
				func_depth = func_depth + 1
			elseif v == "if" then
				stack[#stack + 1] = { kind = "if" }
			elseif v == "while" or v == "for" then
				stack[#stack + 1] = { kind = "loop", awaiting_do = true }
			elseif v == "do" then
				local top = stack[#stack]
				if top and top.kind == "loop" and top.awaiting_do then
					top.awaiting_do = false
				else
					stack[#stack + 1] = { kind = "do" }
				end
			elseif v == "repeat" then
				stack[#stack + 1] = { kind = "repeat" }
			elseif v == "until" then
				for k = #stack, 1, -1 do
					if stack[k].kind == "repeat" then
						for _ = #stack, k, -1 do
							table.remove(stack)
						end
						break
					end
				end
			elseif v == "end" then
				local frame = table.remove(stack)
				if frame and frame.kind == "function" then
					func_depth = func_depth - 1
				end
			end
		end
	end
	return depths
end

local function scan_requires(tokens)
	local calls = {}
	for i, tok in ipairs(tokens) do
		if tok.kind == "name" and tok.value == "require" then
			local prev = tokens[i - 1]
			local member = prev and prev.kind == "symbol" and (prev.value == "." or prev.value == ":")
			if not member then
				local next_tok = tokens[i + 1]
				local target = nil
				local is_call = false
				if next_tok and next_tok.kind == "symbol" and next_tok.value == "(" then
					is_call = true
					local arg = tokens[i + 2]
					local after = tokens[i + 3]
					if arg and arg.kind == "string" and after and after.kind == "symbol" and after.value == ")" then
						target = arg.value
					end
				elseif next_tok and next_tok.kind == "string" then
					is_call = true
					target = next_tok.value
				end
				if is_call then
					calls[#calls + 1] = { line = tok.line, token_index = i, target = target }
				end
			end
		end
	end
	return calls
end

local function access_chain(tokens, index)
	local tok = tokens[index]
	if not tok or tok.kind ~= "name" then
		return nil
	end
	local prev = tokens[index - 1]
	if prev and prev.kind == "symbol" and (prev.value == "." or prev.value == ":") then
		return nil
	end
	local parts = { tok.value }
	local j = index + 1
	while true do
		local t = tokens[j]
		local t2 = tokens[j + 1]
		if t and t.kind == "symbol" and t.value == "." and t2 and t2.kind == "name" then
			parts[#parts + 1] = t2.value
			j = j + 2
		elseif
			t
			and t.kind == "symbol"
			and t.value == "["
			and t2
			and t2.kind == "string"
			and tokens[j + 2]
			and tokens[j + 2].kind == "symbol"
			and tokens[j + 2].value == "]"
		then
			parts[#parts + 1] = t2.value
			j = j + 3
		else
			break
		end
	end
	return parts
end

local function starts_with_parts(chain, parts)
	if #chain < #parts then
		return false
	end
	for i = 1, #parts do
		if chain[i] ~= parts[i] then
			return false
		end
	end
	return true
end

local diagnostics = {}
local function add_diag(rel, line, message)
	diagnostics[#diagnostics + 1] = { rel = rel, line = line or 0, message = message }
end

-- LuaCATS annotation type checking (heuristic, source-line based).
local BUILTIN_TYPES = {}
for _, name in ipairs({
	"any",
	"boolean",
	"false",
	"function",
	"integer",
	"lightuserdata",
	"never",
	"nil",
	"number",
	"self",
	"string",
	"table",
	"thread",
	"true",
	"unknown",
	"userdata",
	"void",
	"vim.NIL",
	"vim.SystemCompleted",
	"vim.SystemObj",
	"vim.Version",
	"vim.VersionRange",
	"vim.api.Buffer",
	"vim.api.Tabpage",
	"vim.api.Window",
	"vim.diagnostic.Diagnostic",
	"vim.fs.Path",
	"vim.lsp.Client",
}) do
	BUILTIN_TYPES[name] = true
end

-- Contract classes referenced by the base tree before the dedicated annotation
-- module lands; WS-A defines these as @class entries, which supersede this list.
local PENDING_PROJECT_TYPES = {
	YapCompiled = true,
	YapEntry = true,
	YapPlan = true,
	YapSpec = true,
}

local function is_ident_start(c)
	return c ~= "" and c:find("[%a_]") ~= nil
end

local function is_ident_char(c)
	return c ~= "" and c:find("[%w_]") ~= nil
end

local function skip_ws(s, pos)
	while true do
		local c = s:sub(pos, pos)
		if c == " " or c == "\t" or c == "\r" then
			pos = pos + 1
		else
			break
		end
	end
	return pos
end

local function parse_ident(s, pos)
	if not is_ident_start(s:sub(pos, pos)) then
		return nil, pos
	end
	local start = pos
	pos = pos + 1
	while is_ident_char(s:sub(pos, pos)) do
		pos = pos + 1
	end
	return s:sub(start, pos - 1), pos
end

local function parse_name_path(s, pos)
	local name, p = parse_ident(s, pos)
	if not name then
		return nil, pos
	end
	local parts = { name }
	while s:sub(p, p) == "." do
		local part, np = parse_ident(s, p + 1)
		if not part then
			break
		end
		parts[#parts + 1] = part
		p = np
	end
	return table.concat(parts, "."), p
end

local function add_type_ref(refs, name, line)
	if not BUILTIN_TYPES[name] then
		refs[#refs + 1] = { name = name, line = line }
	end
end

local parse_type
local parse_table_shape
local parse_fun_params
local parse_primary
local parse_postfix

local function parse_string_literal(s, pos)
	local quote = s:sub(pos, pos)
	pos = pos + 1
	while pos <= #s do
		local c = s:sub(pos, pos)
		if c == "\\" then
			pos = pos + 2
		elseif c == quote then
			return pos + 1
		else
			pos = pos + 1
		end
	end
	return nil
end

parse_table_shape = function(s, pos, refs, line)
	while true do
		pos = skip_ws(s, pos)
		local c = s:sub(pos, pos)
		if c == "}" then
			return pos + 1
		end
		if c == "" then
			return nil
		end
		if s:sub(pos, pos + 2) == "..." then
			pos = pos + 3
		elseif c == "[" then
			pos = pos + 1
			local np = parse_type(s, pos, refs, line)
			if not np then
				return nil
			end
			pos = skip_ws(s, np)
			if s:sub(pos, pos) ~= "]" then
				return nil
			end
			pos = skip_ws(s, pos + 1)
			if s:sub(pos, pos) == ":" then
				np = parse_type(s, pos + 1, refs, line)
				if not np then
					return nil
				end
				pos = np
			end
		else
			local save = pos
			local name, p = parse_ident(s, pos)
			local is_field = false
			if name then
				p = skip_ws(s, p)
				if s:sub(p, p) == "?" then
					p = skip_ws(s, p + 1)
				end
				if s:sub(p, p) == ":" then
					is_field = true
					local np = parse_type(s, p + 1, refs, line)
					if not np then
						return nil
					end
					pos = np
				end
			end
			if not is_field then
				pos = save
				local np = parse_type(s, pos, refs, line)
				if not np then
					return nil
				end
				pos = np
			end
		end
		pos = skip_ws(s, pos)
		local sep = s:sub(pos, pos)
		if sep == "," or sep == ";" then
			pos = pos + 1
		elseif sep == "}" then
			return pos + 1
		else
			return nil
		end
	end
end

parse_fun_params = function(s, pos, refs, line)
	while true do
		pos = skip_ws(s, pos)
		local c = s:sub(pos, pos)
		if c == ")" then
			return pos + 1
		end
		if c == "" then
			return nil
		end
		if s:sub(pos, pos + 2) == "..." then
			pos = skip_ws(s, pos + 3)
			if s:sub(pos, pos) == ":" then
				local np = parse_type(s, pos + 1, refs, line)
				if not np then
					return nil
				end
				pos = np
			end
		else
			local save = pos
			local name, p = parse_ident(s, pos)
			local is_named = false
			if name then
				p = skip_ws(s, p)
				if s:sub(p, p) == "?" then
					p = skip_ws(s, p + 1)
				end
				if s:sub(p, p) == ":" then
					is_named = true
					local np = parse_type(s, p + 1, refs, line)
					if not np then
						return nil
					end
					pos = np
				end
			end
			if not is_named then
				pos = save
				local np = parse_type(s, pos, refs, line)
				if not np then
					return nil
				end
				pos = np
			end
		end
		pos = skip_ws(s, pos)
		local sep = s:sub(pos, pos)
		if sep == "," then
			pos = pos + 1
		elseif sep == ")" then
			return pos + 1
		else
			return nil
		end
	end
end

parse_primary = function(s, pos, refs, line)
	pos = skip_ws(s, pos)
	local c = s:sub(pos, pos)
	if c == "" then
		return nil
	end
	if c == "(" then
		local p = parse_type(s, pos + 1, refs, line)
		if not p then
			return nil
		end
		p = skip_ws(s, p)
		if s:sub(p, p) ~= ")" then
			return nil
		end
		return p + 1
	elseif c == "{" then
		return parse_table_shape(s, pos + 1, refs, line)
	elseif c == '"' or c == "'" then
		return parse_string_literal(s, pos)
	elseif c:find("%d") then
		local p = pos + 1
		while s:sub(p, p):find("[%d%.]") do
			p = p + 1
		end
		return p
	elseif s:sub(pos, pos + 2) == "..." then
		return pos + 3
	elseif is_ident_start(c) then
		local word, p = parse_ident(s, pos)
		if word == "fun" then
			p = skip_ws(s, p)
			if s:sub(p, p) ~= "(" then
				return nil
			end
			p = parse_fun_params(s, p + 1, refs, line)
			if not p then
				return nil
			end
			p = skip_ws(s, p)
			if s:sub(p, p) == ":" then
				local rp = parse_type(s, p + 1, refs, line)
				if not rp then
					return nil
				end
				p = rp
			end
			return p
		elseif word == "table" then
			p = skip_ws(s, p)
			if s:sub(p, p) == "<" then
				p = p + 1
				while true do
					local tp = parse_type(s, p, refs, line)
					if not tp then
						return nil
					end
					p = skip_ws(s, tp)
					local sep = s:sub(p, p)
					if sep == "," then
						p = p + 1
					elseif sep == ">" then
						p = p + 1
						break
					else
						return nil
					end
				end
			end
			return p
		end
		local name = word
		while s:sub(p, p) == "." do
			local part, np = parse_ident(s, p + 1)
			if not part then
				break
			end
			name = name .. "." .. part
			p = np
		end
		add_type_ref(refs, name, line)
		return p
	end
	return nil
end

parse_postfix = function(s, pos, refs, line)
	local p = parse_primary(s, pos, refs, line)
	if not p then
		return nil
	end
	while true do
		local c = s:sub(p, p)
		if c == "?" then
			p = p + 1
		elseif s:sub(p, p + 1) == "[]" then
			p = p + 2
		else
			break
		end
	end
	return p
end

parse_type = function(s, pos, refs, line)
	pos = skip_ws(s, pos)
	local p = parse_postfix(s, pos, refs, line)
	if not p then
		return nil
	end
	while true do
		local q = skip_ws(s, p)
		local c = s:sub(q, q)
		if c == "|" or c == "&" then
			local np = parse_postfix(s, q + 1, refs, line)
			if not np then
				return nil
			end
			p = np
		else
			break
		end
	end
	return p
end

local function looks_like_type_start(s, pos)
	pos = skip_ws(s, pos)
	local c = s:sub(pos, pos)
	if c == "" then
		return false
	end
	if c == "{" or c == "(" or c == '"' or c == "'" or c == "[" then
		return true
	end
	if is_ident_start(c) then
		local word = parse_ident(s, pos)
		if BUILTIN_TYPES[word] or word == "fun" or word == "table" or word == "vim" then
			return true
		end
		return word:sub(1, 1):match("%u") ~= nil
	end
	if c:find("%d") or s:sub(pos, pos + 2) == "..." then
		return true
	end
	return false
end

local function parse_return_types(s, pos, refs, line)
	local p = parse_type(s, pos, refs, line)
	if not p then
		return nil
	end
	while true do
		p = skip_ws(s, p)
		local name, np = parse_ident(s, p)
		if name then
			p = np
		end
		p = skip_ws(s, p)
		if s:sub(p, p) ~= "," then
			break
		end
		local nextp = skip_ws(s, p + 1)
		if not looks_like_type_start(s, nextp) then
			break
		end
		local tp = parse_type(s, nextp, refs, line)
		if not tp then
			break
		end
		p = tp
	end
	return p
end

local HOT_FILES = {
	"lua/yap/init.lua",
	"lua/yap/spec.lua",
	"lua/yap/plan.lua",
}
local HOT_TOP_LEVEL_ALLOWED = {
	["yap.spec"] = true,
	["yap.plan"] = true,
}

local FORBIDDEN_LUA_PATTERNS = {
	{ { "vim", "loop" }, "vim.loop (use vim.uv)" },
	{ { "os", "execute" }, "os.execute" },
	{ { "io", "popen" }, "io.popen" },
	{ { "vim", "fn", "system" }, "vim.fn.system (use vim.system with an argv list)" },
	{ { "vim", "fn", "systemlist" }, "vim.fn.systemlist (use vim.system with an argv list)" },
}

local LUA52_PLUS_APIS = {
	{ "table", "unpack" },
	{ "table", "pack" },
	{ "table", "move" },
	{ "math", "type" },
	{ "math", "tointeger" },
	{ "math", "maxinteger" },
	{ "math", "mininteger" },
	{ "math", "ult" },
	{ "string", "pack" },
	{ "string", "unpack" },
	{ "string", "packsize" },
	{ "coroutine", "isyieldable" },
	{ "coroutine", "close" },
	{ "rawlen" },
	{ "utf8" },
	{ "bit32" },
}

local REMOVED_LOADER = "yap.internal." .. "loader"

local lua_files = list_lua_files()
local parsed = {}
for _, rel in ipairs(lua_files) do
	local abs = ROOT .. "/" .. rel
	local src = read_file(abs)
	local tokens, comments = lex(src)
	parsed[rel] = { abs = abs, tokens = tokens, comments = comments }
end

-- Check 3a: every Lua file must parse under the running Lua 5.1/LuaJIT interpreter.
for _, rel in ipairs(lua_files) do
	local chunk, err = loadfile(parsed[rel].abs)
	if not chunk then
		local msg = tostring(err)
		local line = tonumber(msg:match(":(%d+):")) or 0
		msg = msg:gsub("^.-:%d+:%s*", "")
		add_diag(rel, line, "failed to parse with loadfile: " .. msg)
	end
end

-- Check 1: hot startup modules may only require yap.spec/yap.plan at top level.
for _, rel in ipairs(HOT_FILES) do
	if not parsed[rel] then
		add_diag(rel, 0, "hot startup module is missing")
	else
		local tokens = parsed[rel].tokens
		local depths = function_depths(tokens)
		for _, call in ipairs(scan_requires(tokens)) do
			if depths[call.token_index] == 0 and call.target ~= nil and not HOT_TOP_LEVEL_ALLOWED[call.target] then
				add_diag(
					rel,
					call.line,
					("top-level require(%q) in hot startup module; only yap.spec and yap.plan may be required at top level"):format(
						call.target
					)
				)
			end
		end
	end
end

-- Check 2: lua/ must not use vim.loop or shell/process execution APIs.
for _, rel in ipairs(lua_files) do
	if rel:sub(1, 4) == "lua/" then
		local tokens = parsed[rel].tokens
		for i, tok in ipairs(tokens) do
			local chain = access_chain(tokens, i)
			if chain then
				for _, rule in ipairs(FORBIDDEN_LUA_PATTERNS) do
					if starts_with_parts(chain, rule[1]) then
						add_diag(rel, tok.line, "forbidden API in lua/: " .. rule[2])
					end
				end
			end
		end
	end
end

-- Check 3b: reject Lua 5.2+ APIs and references to the removed loader module.
for _, rel in ipairs(lua_files) do
	local tokens = parsed[rel].tokens
	for i, tok in ipairs(tokens) do
		local chain = access_chain(tokens, i)
		if chain then
			for _, api in ipairs(LUA52_PLUS_APIS) do
				if starts_with_parts(chain, api) then
					add_diag(rel, tok.line, "Lua 5.2+ API is incompatible with Lua 5.1/LuaJIT: " .. table.concat(api, "."))
				end
			end
		end
		if tok.kind == "string" and tok.value:find(REMOVED_LOADER, 1, true) then
			add_diag(rel, tok.line, "reference to removed module " .. REMOVED_LOADER)
		end
		if
			tok.kind == "name"
			and tok.value == "yap"
			and tokens[i + 1]
			and tokens[i + 1].kind == "symbol"
			and tokens[i + 1].value == "."
			and tokens[i + 2]
			and tokens[i + 2].kind == "name"
			and tokens[i + 2].value == "internal"
			and tokens[i + 3]
			and tokens[i + 3].kind == "symbol"
			and tokens[i + 3].value == "."
			and tokens[i + 4]
			and tokens[i + 4].kind == "name"
			and tokens[i + 4].value == "loader"
		then
			add_diag(rel, tok.line, "reference to removed module " .. REMOVED_LOADER)
		end
	end
end

-- Check 4: literal require("yap...") targets must resolve under lua/.
local module_cache = {}
local function module_exists(target)
	if module_cache[target] ~= nil then
		return module_cache[target]
	end
	local rel = target:gsub("%.", "/")
	local exists = is_file(ROOT .. "/lua/" .. rel .. ".lua") or is_file(ROOT .. "/lua/" .. rel .. "/init.lua")
	module_cache[target] = exists
	return exists
end
for _, rel in ipairs(lua_files) do
	for _, call in ipairs(scan_requires(parsed[rel].tokens)) do
		local target = call.target
		if target and (target == "yap" or target:sub(1, 4) == "yap.") and not module_exists(target) then
			add_diag(
				rel,
				call.line,
				("require(%q) does not resolve to lua/%s.lua or lua/%s/init.lua"):format(
					target,
					target:gsub("%.", "/"),
					target:gsub("%.", "/")
				)
			)
		end
	end
end

-- Check 5: license/notice files exist; after/plugin/yap.lua only reads package.loaded.
for _, name in ipairs({ "NOTICE", "LICENSE" }) do
	if not is_file(ROOT .. "/" .. name) then
		add_diag(name, 0, "required repository file is missing")
	end
end
local AFTER_PLUGIN = "after/plugin/yap.lua"
if not parsed[AFTER_PLUGIN] then
	add_diag(AFTER_PLUGIN, 0, "after/plugin hook is missing")
else
	local tokens = parsed[AFTER_PLUGIN].tokens
	for _, call in ipairs(scan_requires(tokens)) do
		add_diag(AFTER_PLUGIN, call.line, "after/plugin/yap.lua must not require modules (read package.loaded instead)")
	end
	local reads_package_loaded = false
	for i = 1, #tokens do
		local chain = access_chain(tokens, i)
		if chain and starts_with_parts(chain, { "package", "loaded" }) then
			reads_package_loaded = true
			break
		end
	end
	if not reads_package_loaded then
		add_diag(AFTER_PLUGIN, 1, "after/plugin/yap.lua must read package.loaded without requiring modules")
	end
end

-- Check 6: LuaCATS annotation type references resolve to a defined class/alias or known builtin.
local defined_types = {}
local type_refs = {}
local function flush_type_refs(rel, refs)
	for _, ref in ipairs(refs) do
		type_refs[#type_refs + 1] = { rel = rel, line = ref.line, name = ref.name }
	end
end
for _, rel in ipairs(lua_files) do
	for _, comment in ipairs(parsed[rel].comments or {}) do
		local text = comment.text:gsub("\r$", "")
		local body = text:match("^%-%-%-%s*(.*)$")
		local tag, rest
		if body then
			tag, rest = body:match("^@([%w_%-]+)%s*(.*)$")
		end
		if tag then
			local line = comment.line
			local refs = {}
			if tag == "class" or tag == "enum" then
				local pos = skip_ws(rest, 1)
				if rest:sub(pos, pos) == "(" then
					local close = rest:find(")", pos, true)
					if close then
						pos = skip_ws(rest, close + 1)
					end
				end
				local name, np = parse_name_path(rest, pos)
				if name then
					defined_types[name] = true
					pos = skip_ws(rest, np)
					if rest:sub(pos, pos) == "<" then
						local close = rest:find(">", pos, true)
						if close then
							for gname in rest:sub(pos + 1, close - 1):gmatch("[%a_][%w_]*") do
								defined_types[gname] = true
							end
							pos = skip_ws(rest, close + 1)
						end
					end
					if tag == "class" and rest:sub(pos, pos) == ":" then
						pos = pos + 1
						while pos <= #rest do
							pos = skip_ws(rest, pos)
							local p = parse_type(rest, pos, refs, line)
							if not p then
								break
							end
							pos = skip_ws(rest, p)
							if rest:sub(pos, pos) ~= "," then
								break
							end
							pos = pos + 1
						end
					end
				else
					add_diag(rel, line, "could not parse @" .. tag .. " annotation")
				end
			elseif tag == "alias" then
				local pos = skip_ws(rest, 1)
				local name, np = parse_name_path(rest, pos)
				if name then
					defined_types[name] = true
					pos = skip_ws(rest, np)
					if rest:sub(pos, pos) == "<" then
						local close = rest:find(">", pos, true)
						if close then
							for gname in rest:sub(pos + 1, close - 1):gmatch("[%a_][%w_]*") do
								defined_types[gname] = true
							end
							pos = skip_ws(rest, close + 1)
						end
					end
					if not parse_type(rest, pos, refs, line) then
						add_diag(rel, line, "could not parse @alias type")
					end
				else
					add_diag(rel, line, "could not parse @alias annotation")
				end
			elseif tag == "generic" then
				local name = parse_ident(rest, skip_ws(rest, 1))
				if name then
					defined_types[name] = true
				end
			elseif tag == "field" then
				local pos = skip_ws(rest, 1)
				if rest:sub(pos, pos) == "[" then
					local p = parse_type(rest, pos + 1, refs, line)
					if p then
						p = skip_ws(rest, p)
						if rest:sub(p, p) == "]" then
							pos = skip_ws(rest, p + 1)
							if rest:sub(pos, pos) == ":" then
								pos = skip_ws(rest, pos + 1)
							end
						else
							pos = nil
						end
					else
						pos = nil
					end
				else
					local name, np = parse_ident(rest, pos)
					if name then
						pos = skip_ws(rest, np)
						if rest:sub(pos, pos) == "?" then
							pos = skip_ws(rest, pos + 1)
						end
					else
						pos = nil
					end
				end
				if pos then
					if not parse_type(rest, pos, refs, line) then
						add_diag(rel, line, "could not parse @field type")
					end
				else
					add_diag(rel, line, "could not parse @field annotation")
				end
			elseif tag == "param" then
				local pos = skip_ws(rest, 1)
				local has_name = false
				if rest:sub(pos, pos + 2) == "..." then
					pos = skip_ws(rest, pos + 3)
					has_name = true
				else
					local name, np = parse_ident(rest, pos)
					if name then
						pos = skip_ws(rest, np)
						if rest:sub(pos, pos) == "?" then
							pos = skip_ws(rest, pos + 1)
						end
						has_name = true
					end
				end
				if has_name then
					if not parse_type(rest, pos, refs, line) then
						add_diag(rel, line, "could not parse @param type")
					end
				else
					add_diag(rel, line, "could not parse @param annotation")
				end
			elseif tag == "return" then
				if not parse_return_types(rest, skip_ws(rest, 1), refs, line) then
					add_diag(rel, line, "could not parse @return type")
				end
			elseif tag == "type" or tag == "vararg" or tag == "overload" then
				if not parse_type(rest, skip_ws(rest, 1), refs, line) then
					add_diag(rel, line, "could not parse @" .. tag .. " type")
				end
			end
			flush_type_refs(rel, refs)
		end
	end
end
for _, ref in ipairs(type_refs) do
	if not defined_types[ref.name] and not BUILTIN_TYPES[ref.name] and not PENDING_PROJECT_TYPES[ref.name] then
		add_diag(
			ref.rel,
			ref.line,
			("unknown LuaCATS type %q (define it with @class/@alias or use a known builtin)"):format(ref.name)
		)
	end
end

-- Check 7: annotation-only modules (including lua/yap/types.lua when present) must stay
-- free of runtime statements and must not be required anywhere.
local function module_names_for_rel(rel)
	if rel:sub(1, 4) ~= "lua/" or rel:sub(-4) ~= ".lua" then
		return {}
	end
	local mod = rel:sub(5, -5):gsub("/", ".")
	local names = { mod }
	if mod:sub(-5) == ".init" then
		names[#names + 1] = mod:sub(1, -6)
	end
	return names
end

local annotation_module_by_name = {}
local TYPES_MODULE = "lua/yap/types.lua"
for _, rel in ipairs(lua_files) do
	local info = parsed[rel]
	local is_types_module = rel == TYPES_MODULE
	local has_annotation = false
	for _, comment in ipairs(info.comments or {}) do
		if comment.text:sub(1, 3) == "---" then
			has_annotation = true
			break
		end
	end
	if is_types_module and #info.tokens > 0 then
		local first = info.tokens[1]
		add_diag(rel, first.line, "lua/yap/types.lua must be annotation-only (found runtime code)")
	end
	if is_types_module or (rel:sub(1, 4) == "lua/" and #info.tokens == 0 and has_annotation) then
		for _, mod in ipairs(module_names_for_rel(rel)) do
			annotation_module_by_name[mod] = rel
		end
	end
end
for _, rel in ipairs(lua_files) do
	for _, call in ipairs(scan_requires(parsed[rel].tokens)) do
		local target = call.target
		local owner = target and annotation_module_by_name[target]
		if owner then
			add_diag(rel, call.line, ("annotation-only module %q (%s) must not be required at runtime"):format(target, owner))
		end
	end
end

table.sort(diagnostics, function(a, b)
	if a.rel ~= b.rel then
		return a.rel < b.rel
	end
	if a.line ~= b.line then
		return a.line < b.line
	end
	return a.message < b.message
end)
local deduped = {}
for _, d in ipairs(diagnostics) do
	local prev = deduped[#deduped]
	if not prev or prev.rel ~= d.rel or prev.line ~= d.line or prev.message ~= d.message then
		deduped[#deduped + 1] = d
	end
end

if #deduped > 0 then
	for _, d in ipairs(deduped) do
		vim.api.nvim_err_writeln(("%s:%d: %s"):format(d.rel, d.line, d.message))
	end
	vim.api.nvim_err_writeln(("static audit failed: %d issue(s)"):format(#deduped))
	os.exit(1)
end

print(("static audit passed (%d Lua files)"):format(#lua_files))
