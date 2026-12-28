--- Length of a dense 1..n array, or nil when the table is sparse, has map keys, or is not a table.
--- Never uses `#` on user input: Lua 5.1/LuaJIT leaves `#` undefined for tables with holes.
---@param v any
---@return integer?
local function dense_array_len(v)
	if type(v) ~= "table" then
		return nil
	end
	local n = #v
	local count = 0
	for k in next, v do
		if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then
			return nil
		end
		count = count + 1
	end
	return count == n and n or nil
end

--- Reject NUL and C0/DEL control bytes in names and path-like values: C APIs and Vimscript truncate at NUL,
--- and control bytes in paths/ids produce diagnostics and install directories that cannot be addressed reliably.
---@param s string
---@return string? reason
local function unsafe_text_reason(s)
	if s:find("%c") then
		return "must not contain NUL or control characters"
	end
	return nil
end

--- Validate an exact full Git ref name (`refs/...`) without spawning git: rejects revision expressions (`~`, `^`,
--- `..`, `@{`, `:`) and invalid ref components so spec fields cannot smuggle expressions into rev-list.
---@param ref string
---@return boolean
local function valid_ref_name(ref)
	if type(ref) ~= "string" or ref == "" then
		return false
	end
	if ref:sub(1, 5) ~= "refs/" or ref:sub(-1) == "/" or ref:sub(-1) == "." then
		return false
	end
	if ref:find("//", 1, true) or ref:find("..", 1, true) or ref:find("@{", 1, true) then
		return false
	end
	for i = 1, #ref do
		local b = ref:byte(i)
		if
			b <= 32
			or b == 127
			or b == 126 -- ~
			or b == 94 -- ^
			or b == 58 -- :
			or b == 63 -- ?
			or b == 42 -- *
			or b == 91 -- [
			or b == 92 -- \
		then
			return false
		end
	end
	for part in ref:gmatch("[^/]+") do
		if part:sub(1, 1) == "." or part:sub(-5) == ".lock" then
			return false
		end
	end
	return true
end

---@param value string
---@return boolean
local function valid_object_id(value)
	return #value >= 4 and #value <= 64 and value:match("^%x+$") ~= nil
end

--- Copy so compile neither mutates nor shares input tables.
local function copy_array(v)
	local result = {}
	for i = 1, #v do
		result[i] = v[i]
	end
	return result
end

local function contains(list, value)
	for i = 1, #list do
		if list[i] == value then
			return true
		end
	end
	return false
end

-- Byte categories for the fused scan in derive_name: 1 = path separator, 2 = whitespace, 3 = Vim glob metacharacter,
-- 4 = NUL/control byte. `:` is deliberately absent (`:packadd` globs it harmlessly); `/`, `\`, whitespace 9-13,
-- control bytes 0-31/127 and `[]{}*?` match the per-byte check in invalid_pkg_name exactly.
local BYTE_CLASS = {
	[0] = 4,
	[1] = 4,
	[2] = 4,
	[3] = 4,
	[4] = 4,
	[5] = 4,
	[6] = 4,
	[7] = 4,
	[8] = 4,
	[9] = 2,
	[10] = 2,
	[11] = 2,
	[12] = 2,
	[13] = 2,
	[14] = 4,
	[15] = 4,
	[16] = 4,
	[17] = 4,
	[18] = 4,
	[19] = 4,
	[20] = 4,
	[21] = 4,
	[22] = 4,
	[23] = 4,
	[24] = 4,
	[25] = 4,
	[26] = 4,
	[27] = 4,
	[28] = 4,
	[29] = 4,
	[30] = 4,
	[31] = 4,
	[32] = 2,
	[42] = 3,
	[47] = 1,
	[63] = 3,
	[91] = 3,
	[92] = 1,
	[93] = 3,
	[123] = 3,
	[125] = 3,
	[127] = 4,
}
local CLASS_REASON = {
	"must not contain path separators",
	"must not contain whitespace (`:packadd` cannot address it reliably)",
	"must not contain Vim glob metacharacters ([]{}*?) because `:packadd` resolves package names as globs",
	"must not contain NUL or control characters",
}

--- Plugin ids are also directory names under the package root. yap reserves the suffixes it appends to temporary
--- checkouts (`<id>.yap-tmp-<pid>-<n>`) and crash backups (`<id>.yap-old-<pid>-<n>`) for its own cleanup and manifest
--- scans, so a legitimate id containing those markers would be mistaken for a disposable directory.
---@param name string
---@return string? reason
local function reserved_name_reason(name)
	if not name:find(".yap-", 1, true) then
		return nil
	end
	if name:find(".yap-tmp-", 1, true) or name:find(".yap-old-", 1, true) then
		return "must not contain reserved '.yap-tmp-' or '.yap-old-' (used for temporary/backup directories)"
	end
	return nil
end

--- yap keeps the repository's full basename as the plugin identity (`.nvim`/`.lua` included). This makes the
--- identity, the lockfile key, and the package directory identical, so `:packadd` and the lockfile can never disagree.
--- Users who want a short id set `name = "..."` explicitly.
---
--- One backward pass over `src` does what used to be three walks: the trailing `"/"`/`".git"` trim (lazy.nvim's and
--- vim.pack's rule, by index so no temporary strings are allocated), the final `:`/`/` boundary search, and the byte
--- validation of the resulting name. The scan records the lowest offending index — scanning backward, that is the
--- forward scan's first offender, so the reported reason is unchanged. A name that ends at a boundary character keeps
--- the whole trimmed string (the legacy `last_segment(name) or name` fallback), so it is validated in full.
---@param src string
---@return string name (possibly empty; emptiness is reported through reason)
---@return string? reason
local function derive_name(src)
	if type(src) ~= "string" or src == "" then
		return "", "must be a non-empty string"
	end
	local e = #src
	if src:byte(e) == 47 then -- "/"
		e = e - 1
	end
	local trimmed = e ~= #src
	if e >= 4 and src:byte(e - 3) == 46 and src:byte(e - 2) == 103 and src:byte(e - 1) == 105 and src:byte(e) == 116 then
		e = e - 4 -- trailing ".git"
		trimmed = true
	end
	if not trimmed then
		-- Fast path for the common `owner/repo` or plain name: find the last separator with one greedy C match,
		-- slice once, then validate with an anchored C pattern. Any unusual character falls through to the exact-reason
		-- byte scan below.
		local _, sep = src:find("^.*[/:]")
		local name = sep and src:sub(sep + 1) or src
		if
			name ~= ""
			and name ~= "."
			and name ~= ".."
			and name:find("^[%w%-%._]+$")
			and not name:find(".yap-", 1, true)
		then
			return name
		end
	end
	if e < 1 then
		return "", "must be a non-empty string"
	end
	-- Whole-string mode: `s:match("([^/:]+)$")` returns nil when the trimmed string ends at a boundary, and the old
	-- fallback then used the whole trimmed string as the name.
	local whole = src:byte(e) == 47 or src:byte(e) == 58
	local class = BYTE_CLASS[src:byte(e)]
	local i = e
	while i > 1 do
		local b = src:byte(i - 1)
		if not whole and (b == 47 or b == 58) then -- "/" or ":"
			break
		end
		local c = BYTE_CLASS[b]
		if c then
			class = c -- later iterations sit at lower indices: the last write is the forward scan's first offender
		end
		i = i - 1
	end
	local name = src:sub(i, e)
	if e - i <= 1 and (name == "." or name == "..") then -- short enough to be a relative path component
		return name, "must not be a relative path component"
	end
	return name, (class and CLASS_REASON[class]) or reserved_name_reason(name)
end

--- Installation directory name. One identity per spec, matching `derive_name`.
local function pkg_name(src, spec_name)
	if spec_name then
		return spec_name
	end
	return (derive_name(src))
end

--- A source is local when it is a filesystem path rather than a Git URI. `dir` is always local.
---@param src string
---@return boolean
local function is_local_src(src)
	if type(src) ~= "string" or src == "" then
		return false
	end
	local b1, b2, b3 = src:byte(1, 3)
	if b1 == 47 or b1 == 126 or b1 == 46 then -- "/", "~", or a dot-relative path ("./", "../", ".hidden/repo")
		return true
	end
	-- Windows drive paths (kept for completeness; yap targets Neovim's Unix-like environments).
	if b2 == 58 and ((b1 >= 65 and b1 <= 90) or (b1 >= 97 and b1 <= 122)) and (b3 == 47 or b3 == 92) then
		return true
	end
	return false
end

--- A plugin directory name must be addressable through `:packadd` and must not escape the package root.
---@param name string
---@return string? reason
local function invalid_pkg_name(name)
	if type(name) ~= "string" or name == "" then
		return "must be a non-empty string"
	end
	if name == "." or name == ".." then
		return "must not be a relative path component"
	end
	-- Fast path for the common plain id: a positive C pattern scan over the usual `[A-Za-z0-9._-]` alphabet avoids
	-- the slower forbidden-byte class scan and per-byte Lua loop. Unusual (still allowed) or invalid characters fall
	-- through to the exact checks below.
	if name:find("^[%w%-%._]+$") then
		return reserved_name_reason(name)
	end
	if not name:find("[\\/%*%?%[%]{}%c%s]") then
		return reserved_name_reason(name)
	end
	local i, n = 1, #name
	while i <= n do
		local class = BYTE_CLASS[name:byte(i)]
		if class then
			return CLASS_REASON[class]
		end
		i = i + 1
	end
	return reserved_name_reason(name)
end

--- Spec identity: explicit `name` wins over derivation from the source. An explicit name is validated as given;
--- a derived one comes pre-validated from `derive_name`'s single fused scan, so compile never re-walks the bytes.
---@param name string?
---@param base_src string
---@return string name
---@return string? reason
local function spec_identity(name, base_src)
	if name ~= nil then
		return name, invalid_pkg_name(name)
	end
	return derive_name(base_src)
end

--- Expand only a leading "~" (or "~user") without letting Vim expand `$VAR`, backticks, or glob metacharacters
--- elsewhere in the path. A path containing control bytes is returned untouched so validation reports it cleanly.
---@param path string
---@return string
local function expand_home(path)
	if path:byte(1) ~= 126 then -- "~"
		return path
	end
	if path:find("%c") then
		return path
	end
	local b2 = path:byte(2)
	if b2 == nil then
		return vim.fn.expand("~")
	end
	if b2 == 47 then -- "~/"
		return vim.fn.expand("~") .. path:sub(2)
	end
	local slash = path:find("/", 2, true)
	local head = slash and path:sub(1, slash - 1) or path
	-- Only "~user" with a plain username may be handed to Vim; "~$VAR"/"~*" stay literal.
	if not head:match("^~[%w_%.%-]+$") then
		return path
	end
	local expanded = vim.fn.expand(head)
	if slash then
		return expanded .. path:sub(slash)
	end
	return expanded
end

--- A spec that only imports/specs other plugins has no yap equivalent and no plugin source.
---@param spec table
---@return boolean
local function is_unsupported_only(spec)
	return spec[1] == nil
		and spec.src == nil
		and spec.dir == nil
		and spec.url == nil
		and (spec.import ~= nil or spec.specs ~= nil)
end

--- Normalize a package root exactly like setup() does: expand a leading "~", collapse separators without expanding
--- literal environment/glob text, and reject unusable roots. Shared by init and compile so function trigger plugin
--- views and annotated install paths cannot disagree.
---@param pack_dir any
---@param prefix string
---@return string
local function normalize_pack_dir(pack_dir, prefix)
	if type(pack_dir) ~= "string" or pack_dir == "" then
		error(prefix .. "pack_dir must be a non-empty string", 0)
	end
	local expanded = expand_home(pack_dir)
	-- Fast path for the usual clean absolute Unix root: skip vim.fs.normalize's separator/segment walk.
	if
		expanded:byte(1) == 47
		and expanded ~= "/"
		and expanded:byte(-1) ~= 47
		and not expanded:find("\\", 1, true)
		and not expanded:find("//", 1, true)
		and not expanded:find("/./", 1, true)
		and not expanded:find("/../", 1, true)
		and expanded:sub(-2) ~= "/."
		and expanded:sub(-3) ~= "/.."
	then
		return expanded
	end
	local normalized = vim.fs.normalize(expanded, { expand_env = false })
	if normalized:byte(-1) == 47 then -- "/"
		normalized = normalized:gsub("/+$", "")
	end
	if normalized == "" then
		error(prefix .. "pack_dir must be a directory", 0)
	end
	if normalized:byte(1) ~= 47 and not normalized:match("^%a:[/\\]") then
		-- Make relative roots absolute once so 'packpath' entries and install paths do not change meaning when the
		-- working directory changes later. fnamemodify(':p') does not expand literal `$VAR` or glob characters.
		normalized = vim.fn.fnamemodify(normalized, ":p"):gsub("[/\\]+$", "")
		if normalized == "" then
			error(prefix .. "pack_dir must be a directory", 0)
		end
	end
	return normalized
end

--- Join a dev root and plugin id without producing `//` for a root or trailing slash.
---@param root string
---@param leaf string
---@return string
local function join_path(root, leaf)
	if root:byte(-1) ~= 47 then -- "/"
		return root .. "/" .. leaf
	end
	local trimmed = root:gsub("/+$", "")
	if trimmed == "" then
		return "/" .. leaf
	end
	return trimmed .. "/" .. leaf
end

--- Git URL/helper syntaxes that must not be treated as a GitHub shorthand.
---@param src string
---@return boolean
local function is_url_src(src)
	local b1, b2, b3, b4, b5 = src:byte(1, 5)
	if
		(b1 == 103 and b2 == 105 and b3 == 116 and b4 == 64) -- "git@"
		or (b1 == 101 and b2 == 120 and b3 == 116 and b4 == 58 and b5 == 58) -- "ext::"
	then
		return true
	end
	local colon = src:find(":", 1, true)
	if not colon then
		return false
	end
	local n = #src
	-- Standard scheme:// syntax.
	local b = src:byte(1)
	if (b >= 65 and b <= 90) or (b >= 97 and b <= 122) then
		local i = 2
		while i <= n do
			local c = src:byte(i)
			if c == 58 then -- ":"
				if i + 2 <= n and src:byte(i + 1) == 47 and src:byte(i + 2) == 47 then
					return true
				end
				break
			elseif
				(c >= 65 and c <= 90)
				or (c >= 97 and c <= 122)
				or (c >= 48 and c <= 57)
				or c == 43
				or c == 45
				or c == 46
			then
				i = i + 1
			else
				break
			end
		end
	end
	-- SCP-style `[user@]host:path` (no slash before the colon).
	local slash = src:find("[/\\]", 1, true)
	if slash and slash < colon then
		return false
	end
	if colon == 1 or colon == n then
		return false
	end
	local authority = src:sub(1, colon - 1)
	local user, host = authority:match("^([^@]+)@(.+)$")
	if user then
		return not user:find("[%s@]") and not host:find("[%s@]")
	end
	return authority:match("^[%w%.%-_]+$") ~= nil
end

--- Resolve the remote source fields (`url` wins over `src`). Returns nil when only `dir` is present.
---@param src string?
---@param url string?
---@return string?
local function resolve_remote(src, url)
	if url then
		return url
	end
	if src then
		local b1, b2, b3 = src:byte(1, 3)
		if b1 == 126 then -- "~"
			return expand_home(src)
		elseif b1 == 47 or b1 == 46 then -- "/" or "."
			return src
		elseif b2 == 58 and ((b1 >= 65 and b1 <= 90) or (b1 >= 97 and b1 <= 122)) and (b3 == 47 or b3 == 92) then
			return src -- Windows drive path
		elseif is_url_src(src) then
			return src
		end
		return "https://github.com/" .. src
	end
	return nil
end

local function resolve_src(src, dir, url)
	if dir then
		if dir:byte(1) == 126 then -- "~"
			return expand_home(dir)
		end
		return dir
	end
	local remote = resolve_remote(src, url)
	if remote then
		return remote
	end
	error("resolve_src: no source available (specify [1], .dir, or .url)", 0)
end

--- Neovim's runtime-file lookup expands `$VAR` and treats glob bracket/brace characters specially even when
--- 'runtimepath' entries are escaped, so plugin/ and after/plugin/ files in such a local directory are not resolved
--- natively. Compile computes this once per local entry; plan.lua keeps a scan fallback for manually built entries.
---@param dir string
---@return boolean
local function local_dir_native_runtime_ok(dir)
	-- Plain C substring searches avoid the much slower Lua char-class engine for the common clean path.
	return not (
		dir:find("$", 1, true)
		or dir:find("[", 1, true)
		or dir:find("]", 1, true)
		or dir:find("{", 1, true)
		or dir:find("}", 1, true)
		or dir:find("`", 1, true)
	)
end

--- Normalize a local checkout path for exact runtimepath use, preserving the filesystem root "/".
---@param path string
---@return string
local function normalize_local_dir(path)
	if path:byte(1) == 126 then -- "~"
		path = expand_home(path)
	end
	if path:byte(1) == 47 then -- absolute Unix path
		if path:byte(-1) ~= 47 then -- no trailing "/"
			return path
		end
		local stripped = path:gsub("/+$", "")
		return stripped == "" and "/" or stripped
	end
	-- fnamemodify(':p') makes a relative path absolute without expanding `$VAR`, backticks, or glob characters.
	local expanded = vim.fn.fnamemodify(path, ":p")
	local last = expanded:byte(-1)
	if last ~= 47 and last ~= 92 then
		return expanded
	end
	local stripped = expanded:gsub("[/\\]+$", "")
	if stripped == "" and (expanded:byte(1) == 47 or expanded:byte(1) == 92) then
		return "/"
	end
	return stripped
end

local function normalize_keys(v)
	if v == nil then
		return {}
	elseif type(v) == "string" then
		return { { lhs = v, mode = "n" } }
	elseif type(v) == "table" then
		local result = {}
		local count = 0
		for i = 1, #v do
			local item = v[i]
			if type(item) == "string" then
				count = count + 1
				result[count] = { lhs = item, mode = "n" }
			elseif type(item) == "table" then
				-- rhs: string (feedkeys), function, or false (lazy.nvim:
				-- disable the mapping, never load). Must not be
				-- `item.rhs or item[2]`: that swallows a false rhs and turns
				-- the key into a load trigger.
				local rhs = item.rhs
				if rhs == nil then
					rhs = item[2]
				end
				-- vim.NIL (JSON null / empty value) behaves like false.
				if rhs ~= nil and vim.NIL ~= nil and rhs == vim.NIL then
					rhs = false
				end
				local entry = { lhs = item.lhs or item[1], mode = item.mode or "n" }
				if rhs ~= nil then
					entry.rhs = rhs
				end
				if item.desc ~= nil then
					entry.desc = item.desc
				end
				if item.silent ~= nil then
					entry.silent = item.silent
				end
				if item.nowait ~= nil then
					entry.nowait = item.nowait
				end
				if item.noremap ~= nil then
					entry.noremap = item.noremap
				end
				if item.remap ~= nil then
					entry.remap = item.remap
				end
				if item.expr ~= nil then
					entry.expr = item.expr
				end
				if item.script ~= nil then
					entry.script = item.script
				end
				if item.replace_keycodes ~= nil then
					entry.replace_keycodes = item.replace_keycodes
				end
				if item.unique ~= nil then
					entry.unique = item.unique
				end
				if item.ft ~= nil then
					entry.ft = item.ft
				end
				count = count + 1
				result[count] = entry
			end
		end
		return result
	end
	return {}
end

--- Neovim stores some event names under a canonical alias (BufRead shows as BufReadPost). The dispatcher looks routes
--- up by ev.event, so normalize once here. Verified by creating rows and reading them back; matches lazy.nvim passing
--- names straight to nvim_create_autocmd.
local EVENT_ALIASES = {
	BufRead = "BufReadPost",
	BufCreate = "BufAdd",
	BufWrite = "BufWritePre",
}

--- Parse a string event spec like "User VeryLazy" or "BufReadPre *.rs" (lazy.nvim parity).
---@param s string
---@return {event: string, pattern?: string}
local function parse_event_string(s)
	-- The common spec is a bare event name; skip the anchored capture pattern unless the string contains whitespace.
	if not s:find("%s") then
		return { event = EVENT_ALIASES[s] or s }
	end
	local ev, pat = s:match("^(%w+)%s+(.*)$")
	if ev then
		pat = (pat and pat ~= "") and pat or nil
		return { event = EVENT_ALIASES[ev] or ev, pattern = pat }
	end
	return { event = EVENT_ALIASES[s] or s }
end

--- Respect lazy.nvim's `{ event = ..., pattern = ... }` table as a one-item list: ipairs over a map-shaped table yields
--- nothing, which would silently make a lazy spec eager. Accepts string-shaped event specs with patterns
--- (e.g. "User MyEvent" or "BufReadPre *.rs").
---@param v any
---@return {event: string, pattern?: string}[]
local function normalize_events(v)
	if v == nil then
		return {}
	end
	if type(v) == "string" then
		return { parse_event_string(v) }
	end
	if type(v) == "table" then
		local result = {}
		local count = 0
		local items = v.event ~= nil and { v } or v
		for i = 1, #items do
			local item = items[i]
			if type(item) == "string" then
				count = count + 1
				result[count] = parse_event_string(item)
			elseif type(item) == "table" then
				-- An item is either `{ event, pattern }` or a list of event names (lazy.nvim accepts both).
				local events, explicit_pattern
				if item.event ~= nil then
					events = type(item.event) == "table" and item.event or { item.event }
					explicit_pattern = item.pattern
				else
					events = item
				end
				for j = 1, #events do
					local ev = events[j]
					if type(ev) == "string" then
						local parsed = parse_event_string(ev)
						local pattern = explicit_pattern
						if pattern == nil then
							pattern = parsed.pattern
						end
						if type(pattern) == "table" then
							for k = 1, #pattern do
								count = count + 1
								result[count] = { event = parsed.event, pattern = pattern[k] }
							end
						else
							count = count + 1
							result[count] = { event = parsed.event, pattern = pattern }
						end
					end
				end
			end
		end
		return result
	end
	return {}
end

local function add_to_route(route_map, keys, plugin_id)
	for i = 1, #keys do
		local key = keys[i]
		local ids = route_map[key]
		if not ids then
			ids = {}
			route_map[key] = ids
		end
		-- A plugin declaring the same trigger twice still appears (and loads) once.
		if not contains(ids, plugin_id) then
			ids[#ids + 1] = plugin_id
		end
	end
end

--- One variant per (event, pattern): a patternless spec must not inherit
--- another spec's pattern, and a patterned spec must not fire unconditionally.
local function add_to_event_route(route_map, events, plugin_id)
	for i = 1, #events do
		local ev = events[i]
		local variants = route_map[ev.event]
		if not variants then
			variants = {}
			route_map[ev.event] = variants
		end
		local variant
		for j = 1, #variants do
			if variants[j].pattern == ev.pattern then
				variant = variants[j]
				break
			end
		end
		if not variant then
			variant = { pattern = ev.pattern, ids = {} }
			variants[#variants + 1] = variant
		end
		local ids = variant.ids
		if not contains(ids, plugin_id) then
			ids[#ids + 1] = plugin_id
		end
	end
end

--- Variant identity for `ft`: an ft set as one comparable string ("" = global).
local function ft_id(value)
	return value and table.concat(value, "\0") or ""
end

--- Canonical key identity for cancellation/grouping: `<C-h>` and `<c-H>` are the same key. Mirrors plan.lua's
--- grouping key; falls back to the raw lhs in plain-Lua unit tests without `vim.api`.
---@param lhs string
---@return string
local function canonical_lhs(lhs)
	if type(lhs) ~= "string" then
		return lhs
	end
	-- Only `<...>` key notation can change under nvim_replace_termcodes; plain lhs values are already canonical.
	if not lhs:find("<", 1, true) then
		return lhs
	end
	if type(vim) == "table" and type(vim.api) == "table" and type(vim.api.nvim_replace_termcodes) == "function" then
		local ok, res = pcall(vim.api.nvim_replace_termcodes, lhs, true, true, true)
		if ok then
			return res
		end
	end
	return lhs
end

---@param variant table
---@param ke table
---@return boolean
local function same_key_options(variant, ke)
	return variant.rhs == ke.rhs
		and variant.desc == ke.desc
		and variant.silent == ke.silent
		and variant.nowait == ke.nowait
		and variant.noremap == ke.noremap
		and variant.remap == ke.remap
		and variant.expr == ke.expr
		and variant.script == ke.script
		and variant.replace_keycodes == ke.replace_keycodes
		and variant.unique == ke.unique
end

--- Remove this plugin's id from every variant for the equivalent key/mode/ft, deleting variants and keys that become
--- empty. Equivalent spellings such as `<C-h>` / `<c-H>` share lazy.nvim's termcoded handler id.
---@param route_map table
---@param canon_index table<string, string[]>
---@param lhs string
---@param canon string
---@param mode string
---@param want string
---@param plugin_id string
local function remove_plugin_key_variants(route_map, canon_index, lhs, canon, mode, want, plugin_id)
	local matching = canon_index and canon_index[canon]
	if matching then
		for idx = #matching, 1, -1 do
			local existing_lhs = matching[idx]
			local variants = route_map[existing_lhs]
			if not variants then
				table.remove(matching, idx)
			else
				for k = #variants, 1, -1 do
					local variant = variants[k]
					if variant.mode == mode and ft_id(variant.ft) == want then
						for n = #variant.ids, 1, -1 do
							if variant.ids[n] == plugin_id then
								table.remove(variant.ids, n)
							end
						end
						if #variant.ids == 0 then
							table.remove(variants, k)
						end
					end
				end
				if #variants == 0 then
					route_map[existing_lhs] = nil
					table.remove(matching, idx)
				end
			end
		end
		return
	end
	-- Fallback for callers without an index (the compile path always passes one).
	local matching_lhs = {}
	for existing_lhs in pairs(route_map) do
		if existing_lhs == lhs or canonical_lhs(existing_lhs) == canon then
			matching_lhs[#matching_lhs + 1] = existing_lhs
		end
	end
	for _, existing_lhs in ipairs(matching_lhs) do
		local variants = route_map[existing_lhs]
		for k = #variants, 1, -1 do
			local variant = variants[k]
			if variant.mode == mode and ft_id(variant.ft) == want then
				for n = #variant.ids, 1, -1 do
					if variant.ids[n] == plugin_id then
						table.remove(variant.ids, n)
					end
				end
				if #variant.ids == 0 then
					table.remove(variants, k)
				end
			end
		end
		if #variants == 0 then
			route_map[existing_lhs] = nil
		end
	end
end

--- One variant per (lhs, mode, ft, options); a `mode` array expands in declaration order. Each variant is an
--- independent trigger map, so an n-mode press cannot fire a v-only declaration. Options are kept per plugin entry so
--- a disabled plugin's rhs/desc cannot leak to an active plugin sharing the key; plan.lua unions active entries.
--- Within one plugin, the last declaration for the same effective key/mode/ft wins; `rhs = false` removes this
--- plugin's earlier binding for the equivalent key/mode/ft in declaration order.
local function add_to_key_route(route_map, keys, plugin_id, warn, canon_index)
	for i = 1, #keys do
		local ke = keys[i]
		local lhs = ke.lhs
		local canon = canonical_lhs(lhs)
		local canon_list
		if canon_index then
			canon_list = canon_index[canon]
			if not canon_list then
				canon_list = {}
				canon_index[canon] = canon_list
			end
		end
		local mode_list = ke.mode
		local is_mode_array = type(mode_list) == "table"
		local mode_count = is_mode_array and #mode_list or 1
		local seen_modes = is_mode_array and {} or nil
		for j = 1, mode_count do
			local mode = is_mode_array and mode_list[j] or mode_list
			-- Dedup repeated modes. An empty mode array creates no variants (lazy.nvim resolves no handler and keeps the
			-- plugin lazy), so do not leave an empty route behind.
			if not seen_modes or not seen_modes[mode] then
				if seen_modes then
					seen_modes[mode] = true
				end
				-- `ft` is part of lazy.nvim's handler id, so a buffer-local
				-- and a global declaration for the same lhs/mode are distinct.
				local ft = ke.ft
				if type(ft) == "string" then
					ft = { ft }
				elseif type(ft) == "table" then
					ft = copy_array(ft)
				end
				local want
				-- lazy.nvim resolves a plugin's own keys into an id-keyed map: a later declaration (including false)
				-- replaces/removes this plugin's id, and a later binding re-adds it. A shared variant only loses this
				-- plugin's id; other plugins keep the key.
				if canon_list == nil or canon_list[1] ~= nil then
					want = ft_id(ft)
					remove_plugin_key_variants(route_map, canon_index, lhs, canon, mode, want, plugin_id)
				end
				if ke.rhs ~= false then
					local variants = route_map[lhs]
					if not variants then
						variants = {}
						route_map[lhs] = variants
					end
					if canon_list and not contains(canon_list, lhs) then
						canon_list[#canon_list + 1] = lhs
					end
					local variant
					-- The common case is the first declaration for this lhs/mode: the variant list is empty, so the
					-- detach/match/warn passes below would all scan nothing. Skip them and append directly.
					if #variants > 0 then
						want = want or ft_id(ft)
						-- A later declaration by the same plugin replaces its earlier binding for the same effective key,
						-- mode and ft (last wins). Detach it from the old variant first; a variant shared with other
						-- plugins keeps those plugins.
						for k = #variants, 1, -1 do
							local old = variants[k]
							if
								old.mode == mode
								and ft_id(old.ft) == want
								and not same_key_options(old, ke)
								and contains(old.ids, plugin_id)
							then
								for n = #old.ids, 1, -1 do
									if old.ids[n] == plugin_id then
										table.remove(old.ids, n)
									end
								end
								if #old.ids == 0 then
									table.remove(variants, k)
								end
							end
						end
						for k = 1, #variants do
							if variants[k].mode == mode and ft_id(variants[k].ft) == want and same_key_options(variants[k], ke) then
								variant = variants[k]
								break
							end
						end
						if not variant then
							for k = 1, #variants do
								if variants[k].mode == mode and ft_id(variants[k].ft) == want then
									warn(
										("keys %q in mode %q is shared by multiple plugins with different rhs/opts — keeping the first"):format(
											lhs,
											mode
										)
									)
									break
								end
							end
						end
					end
					if not variant then
						variant = {
							mode = mode,
							ids = {},
							rhs = ke.rhs,
							desc = ke.desc,
							silent = ke.silent,
							nowait = ke.nowait,
							noremap = ke.noremap,
							remap = ke.remap,
							expr = ke.expr,
							script = ke.script,
							replace_keycodes = ke.replace_keycodes,
							unique = ke.unique,
							ft = ft,
						}
						variants[#variants + 1] = variant
					end
					-- A plugin may declare the same (lhs, mode) more than once;
					-- its id still appears once (it is loaded at most once).
					if #variant.ids == 0 then
						variant.ids[1] = plugin_id
					elseif not contains(variant.ids, plugin_id) then
						variant.ids[#variant.ids + 1] = plugin_id
					end
				end
			end
		end
	end
end

local CONSUMED_KEYS = {
	src = true,
	name = true,
	event = true,
	ft = true,
	cmd = true,
	keys = true,
	dev = true,
	dev_path = true,
	dir = true,
	url = true,
	init = true,
	config = true,
	cond = true,
	enabled = true,
	after = true,
	version = true,
	data = true,
	silent = true,
	dependencies = true,
	module = true,
	build = true,
	-- lazy.nvim fields mapped to yap installer/planner equivalents
	branch = true,
	tag = true,
	commit = true,
	-- pin is NOT consumed: the installer reads it directly (exclude from updates),
	-- so it flows through the unknown-field passthrough into the pack entry.
	-- lazy.nvim fields with no yap equivalent (safely ignored, see warn_unsupported)
	priority = true,
	main = true,
	submodules = true,
	optional = true,
	specs = true,
	lazy = true,
	opts = true,
	import = true,
}

--- Accepted but without a yap equivalent: consumed, never passed through,
--- warned once per field per compile.
local UNSUPPORTED_FIELDS = {
	submodules = "yap always fetches submodules; `submodules = false` cannot be honored",
	optional = "deps are always required; remove 'optional'",
	import = "lazy.nvim-only; load spec files yourself and pass the tables to setup",
	specs = "no equivalent; inline your specs instead",
}

local KEY_OPTION_FIELDS = {
	lhs = true,
	rhs = true,
	mode = true,
	desc = true,
	silent = true,
	nowait = true,
	noremap = true,
	remap = true,
	expr = true,
	script = true,
	replace_keycodes = true,
	unique = true,
	ft = true,
}

--- Options accepted by a keys entry but dropped by yap. Returns
--- the sorted option names shared with the route, or nil.
local function dropped_key_options(keys)
	local dropped
	if type(keys) ~= "table" then
		return nil
	end
	for _, item in ipairs(keys) do
		if type(item) == "table" then
			for field in pairs(item) do
				if type(field) == "string" and not KEY_OPTION_FIELDS[field] then
					dropped = dropped or {}
					dropped[field] = true
				end
			end
		end
	end
	if not dropped then
		return nil
	end
	local names = {}
	for field in pairs(dropped) do
		table.insert(names, field)
	end
	table.sort(names)
	return names
end

local function report_unsupported(field, idx, spec_id, warned, notify)
	if warned[field] then
		return
	end
	warned[field] = true
	notify(
		"yap-020",
		("spec [%d] (%s): '%s' is not supported by yap (%s)"):format(idx, spec_id, field, UNSUPPORTED_FIELDS[field]),
		"yap-020:" .. field
	)
end

-- Probed by name instead of iterating UNSUPPORTED_FIELDS: every spec passes through here and the common case
-- supports everything, so a pairs iterator over the table is pure cost unless a field actually fires.
local function warn_unsupported(spec, idx, spec_id, warned, notify)
	if spec.silent == true then
		return
	end
	-- `optional = false` already matches yap (deps are always required); warning on it would also consume the
	-- dedup slot and suppress a later real `optional = true` warning.
	if spec.optional ~= nil and spec.optional ~= false then
		report_unsupported("optional", idx, spec_id, warned, notify)
	end
	if spec["import"] ~= nil then
		report_unsupported("import", idx, spec_id, warned, notify)
	end
	if spec.specs ~= nil then
		report_unsupported("specs", idx, spec_id, warned, notify)
	end
	-- `submodules = true` (and the default) already matches yap; only the opt-out is a real difference.
	if spec.submodules == false then
		report_unsupported("submodules", idx, spec_id, warned, notify)
	end
end

--- Normalize the supported `dependencies` shapes into a dense list of string ids / spec tables:
---   string, string[] / spec[], a single spec table `{ "author/d", name = ..., opts = ... }`,
---   or a map-only spec table `{ dir = ..., name = ... }`.
--- Sparse/mixed arrays are rejected instead of being silently truncated by ipairs.
---@param dependencies any
---@return table? items
---@return string? err
local function dependency_items(dependencies)
	if type(dependencies) == "string" then
		if dependencies == "" then
			return nil, "dependencies must be a non-empty plugin id string"
		end
		local reason = unsafe_text_reason(dependencies)
		if reason then
			return nil, "dependencies " .. reason
		end
		return { dependencies }
	end
	if type(dependencies) ~= "table" then
		return nil, "dependencies must be a string, name array, or spec array"
	end
	local n = dense_array_len(dependencies)
	if n ~= nil then
		local items = {}
		for i = 1, n do
			local dep = dependencies[i]
			if type(dep) == "string" then
				if dep == "" then
					return nil, ("dependencies[%d] must be a non-empty plugin id string"):format(i)
				end
				local reason = unsafe_text_reason(dep)
				if reason then
					return nil, ("dependencies[%d] %s"):format(i, reason)
				end
			elseif type(dep) ~= "table" then
				return nil, ("dependencies[%d] must be a string or spec table"):format(i)
			end
			items[i] = dep
		end
		return items
	end
	-- Not a pure array. A spec table may carry `[1]` as its source plus named fields (e.g. `{ "author/d", opts = ... }`),
	-- or be map-only (`{ dir = ..., name = ... }`). Other numeric keys mean a sparse list.
	local has_numeric, has_string, max_numeric, bad_numeric = false, false, 0, false
	for k in pairs(dependencies) do
		local tk = type(k)
		if tk == "string" then
			has_string = true
		elseif tk == "number" then
			has_numeric = true
			if k < 1 or k % 1 ~= 0 then
				bad_numeric = true
			elseif k > max_numeric then
				max_numeric = k
			end
		end
	end
	if has_numeric and not has_string then
		return nil, "dependencies must not be sparse"
	end
	if bad_numeric or (has_numeric and (max_numeric > 1 or dependencies[1] == nil)) then
		return nil, "dependencies must not be sparse"
	end
	if not has_string then
		-- Empty table was caught as a dense array above; unreachable for ordinary tables.
		return nil, "dependencies must be a string, name array, or spec array"
	end
	return { dependencies }
end

--- Validate one set of trigger values. `allow_functions` is true for the raw spec (function triggers are evaluated
--- later, once the plugin table exists) and false for the values returned by those functions.
local function trigger_bad(idx, spec_id, field, msg)
	require("yap.internal.diag").bad(idx, spec_id, field, msg)
end

-- Vim mode shortnames accepted by nvim_set_keymap. `""` is lazy.nvim's multi-mode (normal/visual/operator) spelling;
-- `mode = {}` is handled separately as a no-handler key declaration.
local VALID_KEY_MODES = {
	n = true,
	v = true,
	x = true,
	s = true,
	o = true,
	i = true,
	l = true,
	c = true,
	t = true,
	["!"] = true,
	[""] = true,
}

-- Canonical Neovim event names shared by every supported Neovim release (0.12+, intersection with current 0.13),
-- stored as one constant string so the common path validates events with a plain substring scan (sub-microsecond
-- each) instead of materializing `getcompletion("", "event")` (~40-60µs per fresh process on Neovim builds without
-- `nvim_get_events`). An event absent here (newer or removed events, aliases, or case mismatches) falls back to the
-- running Neovim's event list, so newer events still validate while older/future unsupported names are rejected.
-- `false` = no event API (plain-Lua tests): validation is skipped rather than rejecting custom names.
local KNOWN_EVENTS = [[
|BufAdd|BufCreate|BufDelete|BufEnter|BufFilePost|BufFilePre|BufHidden|BufLeave|BufNew|BufNewFile|BufRead|BufReadCmd|
|BufReadPost|BufReadPre|BufUnload|BufWinEnter|BufWinLeave|BufWipeout|BufWrite|BufWriteCmd|BufWritePost|BufWritePre|ChanInfo|
|ChanOpen|CmdUndefined|CmdlineChanged|CmdlineEnter|CmdlineLeave|CmdlineLeavePre|CmdwinEnter|CmdwinLeave|ColorScheme|ColorSchemePre|CompleteChanged|
|CompleteDone|CompleteDonePre|CursorHold|CursorHoldI|CursorMoved|CursorMovedC|CursorMovedI|DiagnosticChanged|DiffUpdated|DirChanged|DirChangedPre|EncodingChanged|
|ExitPre|FileAppendCmd|FileAppendPost|FileAppendPre|FileChangedRO|FileChangedShell|FileChangedShellPost|FileEncoding|FileReadCmd|FileReadPost|FileReadPre|FileType|
|FileWriteCmd|FileWritePost|FileWritePre|FilterReadPost|FilterReadPre|FilterWritePost|FilterWritePre|FocusGained|FocusLost|FuncUndefined|GUIEnter|GUIFailed|
|InsertChange|InsertCharPre|InsertEnter|InsertLeave|InsertLeavePre|LspAttach|LspDetach|LspNotify|LspProgress|LspRequest|LspTokenUpdate|MarkSet|
|MenuPopup|ModeChanged|OptionSet|PackChanged|PackChangedPre|Progress|QuickFixCmdPost|QuickFixCmdPre|QuitPre|RecordingEnter|RecordingLeave|RemoteReply|
|SafeState|SearchWrapped|SessionLoadPost|SessionLoadPre|SessionWritePost|ShellCmdPost|ShellFilterPost|Signal|SourceCmd|SourcePost|SourcePre|
|SpellFileMissing|StdinReadPost|StdinReadPre|SwapExists|Syntax|TabClosed|TabClosedPre|TabEnter|TabLeave|TabNew|TabNewEntered|
|TermChanged|TermClose|TermEnter|TermLeave|TermOpen|TermRequest|TermResponse|TextChanged|TextChangedI|TextChangedP|TextChangedT|TextYankPost|
|UIEnter|UILeave|User|VimEnter|VimLeave|VimLeavePre|VimResized|VimResume|VimSuspend|WinClosed|
|WinEnter|WinLeave|WinNew|WinNewPre|WinResized|WinScrolled|
]]
local event_name_set
local function is_known_event(name)
	if name ~= "" then
		-- Search without building `"|" .. name .. "|"`; the delimiters still reject partial event names.
		local start = 1
		local len = #name
		while true do
			local at = KNOWN_EVENTS:find(name, start, true)
			if not at then
				break
			end
			if KNOWN_EVENTS:byte(at - 1) == 124 and KNOWN_EVENTS:byte(at + len) == 124 then
				return true
			end
			start = at + 1
		end
	end
	local names = event_name_set
	if names == nil then
		if type(vim) ~= "table" then
			event_name_set = false
			return true
		end
		local api = vim.api
		if type(api) == "table" and type(api.nvim_get_events) == "function" then
			local ok, events = pcall(api.nvim_get_events)
			if ok and type(events) == "table" then
				local set = {}
				for i = 1, #events do
					local ev = events[i]
					if type(ev) == "string" then
						set[ev] = true
					end
				end
				names = set
			end
		end
		if names == nil then
			local fn = vim.fn
			if type(fn) == "table" and type(fn.getcompletion) == "function" then
				local ok, events = pcall(fn.getcompletion, "", "event")
				if ok and type(events) == "table" then
					local set = {}
					for i = 1, #events do
						local ev = events[i]
						if type(ev) == "string" then
							set[ev] = true
						end
					end
					names = set
				end
			end
		end
		event_name_set = names or false
		names = event_name_set
	end
	return names == false or names[name] == true
end

--- Validate one event string (which may be `"User Pattern"` or `"Event glob"`), preserving the caller's diagnostic
--- wording. Returns parse_event_string's result so normalization does not scan the string a second time.
local function validate_event_string(idx, spec_id, field, raw, empty_msg, control_prefix, unknown_prefix)
	if raw == "" then
		trigger_bad(idx, spec_id, field, empty_msg)
	end
	local reason = unsafe_text_reason(raw)
	if reason then
		trigger_bad(idx, spec_id, field, control_prefix .. reason)
	end
	local parsed = parse_event_string(raw)
	-- Synthetic lazy.nvim event emitted by plan.lua's UIEnter handler.
	if parsed.event ~= "VeryLazy" and not is_known_event(parsed.event) then
		trigger_bad(idx, spec_id, field, unknown_prefix .. ("must be a known Neovim event (%q)"):format(parsed.event))
	end
	return parsed
end

-- Shared read-only empty results for trigger-free specs (callers only inspect `#` and iterate).
local EMPTY_TRIGGERS = {}

--- Validate trigger values and build their normalized route inputs in one pass. Keeps retained diagnostics for
--- security/shape/compatibility checks while skipping exhaustive scalar type validation for documented LuaCATS
--- fields. Returns normalized event/ft/cmd/key arrays matching normalize_events/normalize_keys. When `normalize` is
--- false (raw validation of a spec with function triggers, whose values are re-validated after evaluation) only
--- validation runs and read-only empty tables are returned.
local function validate_trigger_values(idx, spec_id, event, ft_value, cmd_value, keys_value, normalize)
	-- A spec with no trigger fields has nothing to validate: every check below is guarded by a non-nil field. Testing the
	-- four fields directly skips the two iterator loops (six field checks) and the `bad` closure for the trigger-free spec.
	if event == nil and ft_value == nil and cmd_value == nil and keys_value == nil then
		return EMPTY_TRIGGERS, EMPTY_TRIGGERS, EMPTY_TRIGGERS, EMPTY_TRIGGERS
	end

	-- Probed field by field instead of iterating TRIGGER_FIELDS: the iterator machinery is paid per triggered
	-- spec and used by none of the four checks in the common case. Cache each type once per field.
	local et, ft_t, cmd_t, keys_t = type(event), type(ft_value), type(cmd_value), type(keys_value)
	local norm_event, norm_ft, norm_cmd, norm_keys = EMPTY_TRIGGERS, EMPTY_TRIGGERS, EMPTY_TRIGGERS, EMPTY_TRIGGERS
	if normalize then
		-- Allocate only the normalized lists for trigger fields that are present; the common one-trigger spec would
		-- otherwise allocate three unused empty tables.
		if et ~= nil then
			norm_event = {}
		end
		if ft_t ~= nil then
			norm_ft = {}
		end
		if cmd_t ~= nil then
			norm_cmd = {}
		end
		if keys_t ~= nil then
			norm_keys = {}
		end
	end
	if et == "string" then
		local parsed = validate_event_string(idx, spec_id, "event", event, "must not be empty", "", "")
		if normalize then
			norm_event[1] = parsed
		end
	end
	if ft_t == "string" then
		if ft_value == "" then
			trigger_bad(idx, spec_id, "ft", "must not be empty")
		else
			local reason = unsafe_text_reason(ft_value)
			if reason then
				trigger_bad(idx, spec_id, "ft", reason)
			end
			if normalize then
				norm_ft[1] = ft_value
			end
		end
	end
	if cmd_t == "string" then
		if cmd_value == "" then
			trigger_bad(idx, spec_id, "cmd", "must not be empty")
		else
			local reason = unsafe_text_reason(cmd_value)
			if reason then
				trigger_bad(idx, spec_id, "cmd", reason)
			end
			if normalize then
				norm_cmd[1] = cmd_value
			end
		end
	end
	if keys_t == "string" then
		if keys_value == "" then
			trigger_bad(idx, spec_id, "keys", "must not be empty")
		else
			local reason = unsafe_text_reason(keys_value)
			if reason then
				trigger_bad(idx, spec_id, "keys", reason)
			end
			if normalize then
				norm_keys[1] = { lhs = keys_value, mode = "n" }
			end
		end
	end

	if et == "table" then
		local function check_event_spec(item, label)
			local explicit_pattern = item.pattern
			local ev = item.event
			local single_parsed
			local parsed_events
			if type(ev) == "string" then
				single_parsed = validate_event_string(idx, spec_id, label, ev, "event must not be empty", "event ", "event ")
			elseif type(ev) == "table" then
				local n = dense_array_len(ev)
				if n == nil then
					trigger_bad(idx, spec_id, label, "event must be a string or dense string[]")
				elseif n == 0 then
					trigger_bad(idx, spec_id, label, "event must not be empty")
				else
					if normalize then
						parsed_events = {}
					end
					for j = 1, n do
						local e = ev[j]
						if type(e) ~= "string" then
							trigger_bad(idx, spec_id, label, "event must be a string or string[]")
						else
							local parsed =
								validate_event_string(idx, spec_id, label, e, "event must not be empty", "event ", "event ")
							if normalize then
								parsed_events[j] = parsed
							end
						end
					end
				end
			else
				trigger_bad(idx, spec_id, label, "must have event = string | string[]")
			end
			local pattern = explicit_pattern
			if pattern ~= nil then
				if type(pattern) == "string" then
					if pattern == "" then
						trigger_bad(idx, spec_id, label, "pattern must not be empty")
					else
						local reason = unsafe_text_reason(pattern)
						if reason then
							trigger_bad(idx, spec_id, label, "pattern " .. reason)
						end
					end
				elseif type(pattern) == "table" then
					local n = dense_array_len(pattern)
					if n == nil then
						trigger_bad(idx, spec_id, label, "pattern must be a string or dense string[]")
					elseif n == 0 then
						trigger_bad(idx, spec_id, label, "pattern array must not be empty")
					else
						for j = 1, n do
							local pat = pattern[j]
							if type(pat) ~= "string" then
								trigger_bad(idx, spec_id, label, "pattern must be a string or string[]")
							elseif pat == "" then
								trigger_bad(idx, spec_id, label, "pattern must not be empty")
							else
								local reason = unsafe_text_reason(pat)
								if reason then
									trigger_bad(idx, spec_id, label, "pattern " .. reason)
								end
							end
						end
					end
				else
					trigger_bad(idx, spec_id, label, "pattern must be a string or string[]")
				end
			end
			if normalize then
				if single_parsed then
					local pat = explicit_pattern
					if pat == nil then
						pat = single_parsed.pattern
					end
					if type(pat) == "table" then
						for k = 1, #pat do
							norm_event[#norm_event + 1] = { event = single_parsed.event, pattern = pat[k] }
						end
					else
						norm_event[#norm_event + 1] = { event = single_parsed.event, pattern = pat }
					end
				else
					for j = 1, #parsed_events do
						local parsed = parsed_events[j]
						local pat = explicit_pattern
						if pat == nil then
							pat = parsed.pattern
						end
						if type(pat) == "table" then
							for k = 1, #pat do
								norm_event[#norm_event + 1] = { event = parsed.event, pattern = pat[k] }
							end
						else
							norm_event[#norm_event + 1] = { event = parsed.event, pattern = pat }
						end
					end
				end
			end
		end

		if event.event ~= nil then
			check_event_spec(event, "event")
		elseif event.pattern ~= nil then
			trigger_bad(idx, spec_id, "event", "event must be specified when pattern is set")
		else
			local event_count = dense_array_len(event)
			if event_count == nil then
				trigger_bad(idx, spec_id, "event", "must be a dense array of event specs (must not be sparse or map-shaped)")
			else
				for i = 1, event_count do
					local item = event[i]
					local label = "event[" .. i .. "]"
					if type(item) == "table" then
						if item.event == nil and item.pattern == nil then
							-- Nested list of event names: `{ { "BufReadPre", "BufNewFile" } }`.
							local nested = dense_array_len(item)
							if nested == nil then
								trigger_bad(idx, spec_id, label, "event list must be a dense array of event names (must not be sparse)")
							elseif nested == 0 then
								trigger_bad(idx, spec_id, label, "event list must not be empty")
							else
								for j = 1, nested do
									local ev = item[j]
									local ev_label = label .. "[" .. j .. "]"
									if type(ev) ~= "string" then
										trigger_bad(idx, spec_id, ev_label, "event must be a string")
									else
										local parsed =
											validate_event_string(idx, spec_id, ev_label, ev, "event must not be empty", "event ", "event ")
										if normalize then
											norm_event[#norm_event + 1] = { event = parsed.event, pattern = parsed.pattern }
										end
									end
								end
							end
						else
							check_event_spec(item, label)
						end
					elseif type(item) ~= "string" then
						trigger_bad(idx, spec_id, label, "must be a string, event list, or { event, pattern } table")
					else
						local parsed = validate_event_string(idx, spec_id, label, item, "must not be empty", "", "")
						if normalize then
							norm_event[#norm_event + 1] = parsed
						end
					end
				end
			end
		end
	end

	if ft_t == "table" then
		local n = dense_array_len(ft_value)
		if n == nil then
			trigger_bad(idx, spec_id, "ft", "must be a string or array (must not be sparse or map-shaped)")
		else
			for i = 1, n do
				local item = ft_value[i]
				if type(item) ~= "string" then
					trigger_bad(idx, spec_id, "ft[" .. i .. "]", "must be a string")
				elseif item == "" then
					trigger_bad(idx, spec_id, "ft[" .. i .. "]", "must not be empty")
				else
					local reason = unsafe_text_reason(item)
					if reason then
						trigger_bad(idx, spec_id, "ft[" .. i .. "]", reason)
					end
					if normalize then
						norm_ft[i] = item
					end
				end
			end
		end
	end
	if cmd_t == "table" then
		local n = dense_array_len(cmd_value)
		if n == nil then
			trigger_bad(idx, spec_id, "cmd", "must be a string or array (must not be sparse or map-shaped)")
		else
			for i = 1, n do
				local item = cmd_value[i]
				if type(item) ~= "string" then
					trigger_bad(idx, spec_id, "cmd[" .. i .. "]", "must be a string")
				elseif item == "" then
					trigger_bad(idx, spec_id, "cmd[" .. i .. "]", "must not be empty")
				else
					local reason = unsafe_text_reason(item)
					if reason then
						trigger_bad(idx, spec_id, "cmd[" .. i .. "]", reason)
					end
					if normalize then
						norm_cmd[i] = item
					end
				end
			end
		end
	end

	if keys_t == "table" then
		local key_count = dense_array_len(keys_value)
		if key_count == nil then
			trigger_bad(
				idx,
				spec_id,
				"keys",
				"must be a string or dense array of key entries (must not be sparse or map-shaped)"
			)
		else
			for i = 1, key_count do
				local item = keys_value[i]
				if type(item) == "table" then
					local lhs = item.lhs or item[1]
					if type(lhs) ~= "string" or lhs == "" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "]", "must have a non-empty lhs (string)")
					else
						local reason = unsafe_text_reason(lhs)
						if reason then
							trigger_bad(idx, spec_id, "keys[" .. i .. "].lhs", reason)
						end
					end
					if item.desc ~= nil and type(item.desc) ~= "string" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].desc", "must be a string")
					elseif type(item.desc) == "string" then
						local reason = unsafe_text_reason(item.desc)
						if reason then
							trigger_bad(idx, spec_id, "keys[" .. i .. "].desc", reason)
						end
					end
					-- rhs is string|fun|false (plus vim.NIL from JSON null). Anything else would fail later inside
					-- nvim_replace_termcodes; reject it now.
					local rhs = item.rhs
					if rhs == nil then
						rhs = item[2]
					end
					local is_nil = rhs ~= nil and vim.NIL ~= nil and rhs == vim.NIL
					if rhs ~= nil and not is_nil and rhs ~= false and type(rhs) ~= "string" and type(rhs) ~= "function" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].rhs", "must be a string, function, false, or vim.NIL")
					elseif type(rhs) == "string" then
						local reason = unsafe_text_reason(rhs)
						if reason then
							trigger_bad(idx, spec_id, "keys[" .. i .. "].rhs", reason)
						end
					end
					if item.silent ~= nil and type(item.silent) ~= "boolean" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].silent", "must be a boolean")
					end
					if item.nowait ~= nil and type(item.nowait) ~= "boolean" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].nowait", "must be a boolean")
					end
					if item.noremap ~= nil and type(item.noremap) ~= "boolean" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].noremap", "must be a boolean")
					end
					if item.remap ~= nil and type(item.remap) ~= "boolean" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].remap", "must be a boolean")
					end
					if item.expr ~= nil and type(item.expr) ~= "boolean" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].expr", "must be a boolean")
					end
					if item.script ~= nil and type(item.script) ~= "boolean" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].script", "must be a boolean")
					end
					if item.replace_keycodes ~= nil and type(item.replace_keycodes) ~= "boolean" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].replace_keycodes", "must be a boolean")
					end
					if item.unique ~= nil and type(item.unique) ~= "boolean" then
						trigger_bad(idx, spec_id, "keys[" .. i .. "].unique", "must be a boolean")
					end
					if item.ft ~= nil then
						if type(item.ft) == "string" then
							if item.ft == "" then
								trigger_bad(idx, spec_id, "keys[" .. i .. "].ft", "must not be empty")
							else
								local reason = unsafe_text_reason(item.ft)
								if reason then
									trigger_bad(idx, spec_id, "keys[" .. i .. "].ft", reason)
								end
							end
						elseif type(item.ft) == "table" then
							local n = dense_array_len(item.ft)
							if n == nil then
								trigger_bad(
									idx,
									spec_id,
									"keys[" .. i .. "].ft",
									"must be a string or dense string[] (must not be sparse)"
								)
							elseif n == 0 then
								trigger_bad(idx, spec_id, "keys[" .. i .. "].ft", "must not be an empty array")
							else
								for j = 1, n do
									local ft = item.ft[j]
									if type(ft) ~= "string" then
										trigger_bad(idx, spec_id, "keys[" .. i .. "].ft", "must be a string or string[]")
									elseif ft == "" then
										trigger_bad(idx, spec_id, "keys[" .. i .. "].ft", "must not contain empty filetypes")
									else
										local reason = unsafe_text_reason(ft)
										if reason then
											trigger_bad(idx, spec_id, "keys[" .. i .. "].ft", reason)
										end
									end
								end
							end
						else
							trigger_bad(idx, spec_id, "keys[" .. i .. "].ft", "must be a string or string[]")
						end
					end
					-- lazy.nvim compatibility: "" makes a multi-mode mapping and {} yields no handler while the plugin
					-- stays lazy. Validate the mode shortname/content here so an invalid mode fails at compile instead
					-- of inside nvim_set_keymap during plan application.
					local mode = item.mode
					if mode ~= nil then
						local mode_field = "keys[" .. i .. "].mode"
						if type(mode) == "string" then
							local reason = unsafe_text_reason(mode)
							if reason then
								trigger_bad(idx, spec_id, mode_field, reason)
							elseif not VALID_KEY_MODES[mode] then
								trigger_bad(idx, spec_id, mode_field, ("invalid mode %q"):format(mode))
							end
						elseif type(mode) == "table" then
							local n = dense_array_len(mode)
							if n == nil then
								trigger_bad(idx, spec_id, "keys[" .. i .. "]", "mode must be a string or string[]")
							else
								for j = 1, n do
									local m = mode[j]
									if type(m) ~= "string" then
										trigger_bad(idx, spec_id, "keys[" .. i .. "]", "mode must be a string or string[]")
									else
										local reason = unsafe_text_reason(m)
										if reason then
											trigger_bad(idx, spec_id, mode_field, reason)
										elseif not VALID_KEY_MODES[m] then
											trigger_bad(idx, spec_id, mode_field, ("invalid mode %q"):format(m))
										end
									end
								end
							end
						else
							trigger_bad(idx, spec_id, "keys[" .. i .. "]", "mode must be a string or string[]")
						end
					end
					if normalize then
						local entry = { lhs = lhs, mode = mode or "n" }
						local normalized_rhs = rhs
						if is_nil then
							normalized_rhs = false
						end
						if normalized_rhs ~= nil then
							entry.rhs = normalized_rhs
						end
						if item.desc ~= nil then
							entry.desc = item.desc
						end
						if item.silent ~= nil then
							entry.silent = item.silent
						end
						if item.nowait ~= nil then
							entry.nowait = item.nowait
						end
						if item.noremap ~= nil then
							entry.noremap = item.noremap
						end
						if item.remap ~= nil then
							entry.remap = item.remap
						end
						if item.expr ~= nil then
							entry.expr = item.expr
						end
						if item.script ~= nil then
							entry.script = item.script
						end
						if item.replace_keycodes ~= nil then
							entry.replace_keycodes = item.replace_keycodes
						end
						if item.unique ~= nil then
							entry.unique = item.unique
						end
						if item.ft ~= nil then
							entry.ft = item.ft
						end
						norm_keys[#norm_keys + 1] = entry
					end
				elseif type(item) ~= "string" then
					trigger_bad(idx, spec_id, "keys[" .. i .. "]", "must be a string or an entry table")
				elseif item == "" then
					trigger_bad(idx, spec_id, "keys[" .. i .. "]", "must not be empty")
				else
					local reason = unsafe_text_reason(item)
					if reason then
						trigger_bad(idx, spec_id, "keys[" .. i .. "]", reason)
					end
					if normalize then
						norm_keys[#norm_keys + 1] = { lhs = item, mode = "n" }
					end
				end
			end
		end
	end

	return norm_event, norm_ft, norm_cmd, norm_keys
end

local function validate_triggers(spec, idx, spec_id, normalize)
	return validate_trigger_values(idx, spec_id, spec.event, spec.ft, spec.cmd, spec.keys, normalize)
end

--- lazy.nvim `dev.patterns`: plain substring match against the plugin URL.
---@param patterns string[]
---@param url string
---@return boolean
local function matches_dev_pattern(patterns, url)
	for i = 1, #patterns do
		if url:find(patterns[i], 1, true) then
			return true
		end
	end
	return false
end

--- Plain-Lua unit runs may have no `vim.fn`; there, keep the dev source.
---@param path string
---@return boolean
local function is_directory(path)
	if type(vim) ~= "table" or type(vim.fn) ~= "table" or type(vim.fn.isdirectory) ~= "function" then
		return true
	end
	return vim.fn.isdirectory(path) == 1
end

---@param idx integer
---@param msg string
local function spec_at_diag(idx, msg)
	require("yap.internal.diag").spec_at(idx, msg)
end

---@param idx integer
---@param spec_id string
---@param msg string
local function spec_err(idx, spec_id, msg)
	require("yap.internal.diag").spec(idx, spec_id, msg)
end

local function validate_spec(spec, idx, warned, notify, warn, dependency_cache, normalize)
	local src1 = spec[1]
	local src_alias = spec.src
	if src1 == nil and src_alias == nil and not spec.dir and not spec.url then
		spec_at_diag(idx, "missing source — use [1], .src, .dir, or .url")
	end
	-- Validate both spellings even when [1] shadows .src; a malformed field is still a configuration error.
	if src1 ~= nil then
		if type(src1) ~= "string" or src1 == "" then
			spec_at_diag(idx, "[1] must be a non-empty string")
		else
			local reason = unsafe_text_reason(src1)
			if reason then
				spec_at_diag(idx, "[1] " .. reason)
			end
		end
	end
	if src_alias ~= nil then
		if type(src_alias) ~= "string" or src_alias == "" then
			spec_at_diag(idx, "src must be a non-empty string")
		else
			local reason = unsafe_text_reason(src_alias)
			if reason then
				spec_at_diag(idx, "src " .. reason)
			end
		end
	end
	local src = src1 or src_alias
	-- Probed by name instead of iterating SOURCE_FIELDS: this runs once per spec and the common case has none of
	-- them set, so the loop machinery would be paid for on every spec and used on none.
	if spec.dir ~= nil and (type(spec.dir) ~= "string" or spec.dir == "") then
		spec_at_diag(idx, "dir must be a non-empty string")
	elseif type(spec.dir) == "string" then
		local reason = unsafe_text_reason(spec.dir)
		if reason then
			spec_at_diag(idx, "dir " .. reason)
		end
	end
	if spec.url ~= nil and (type(spec.url) ~= "string" or spec.url == "") then
		spec_at_diag(idx, "url must be a non-empty string")
	elseif type(spec.url) == "string" then
		local reason = unsafe_text_reason(spec.url)
		if reason then
			spec_at_diag(idx, "url " .. reason)
		end
	end
	if spec.name ~= nil and (type(spec.name) ~= "string" or spec.name == "") then
		spec_at_diag(idx, "name must be a non-empty string")
	elseif type(spec.name) == "string" then
		local reason = unsafe_text_reason(spec.name)
		if reason then
			spec_at_diag(idx, "name " .. reason)
		end
	end

	local spec_id = tostring(src or spec.dir or spec.url)

	warn_unsupported(spec, idx, spec_id, warned, notify)

	if type(spec.keys) == "table" and spec.silent ~= true then
		local dropped = dropped_key_options(spec.keys)
		if dropped then
			notify(
				"yap-016",
				("spec [%d] (%s): keys option(s) %s are dropped"):format(idx, spec_id, table.concat(dropped, ", "))
			)
		end
	end

	if spec.dev ~= nil then
		if type(spec.dev) ~= "boolean" and type(spec.dev) ~= "string" then
			spec_err(idx, spec_id, "dev must be a boolean or string")
		elseif spec.dev == "" then
			if spec.silent ~= true then
				warn(("spec [%d] (%s) has dev='' — ignored"):format(idx, spec_id))
			end
		elseif type(spec.dev) == "string" then
			local reason = unsafe_text_reason(spec.dev)
			if reason then
				spec_err(idx, spec_id, "dev " .. reason)
			end
		end
	end
	if spec.dev_path ~= nil then
		if type(spec.dev_path) ~= "string" or spec.dev_path == "" then
			spec_err(idx, spec_id, "dev_path must be a non-empty string")
		else
			local reason = unsafe_text_reason(spec.dev_path)
			if reason then
				spec_err(idx, spec_id, "dev_path " .. reason)
			end
		end
	end

	-- Fast-path validation policy: fields typed by the LuaCATS contract (init/opts/cond/enabled/lazy/submodules/
	-- priority, scalar trigger types) skip exhaustive runtime type rejection; plan/compile tolerate the shapes
	-- without raw errors. Security checks (NUL/control bytes, paths, names, refs/semver), shape/compatibility checks
	-- (sparse/map-shaped fields, mode/rhs/config/build edge shapes) and diagnostics for retained checks stay.
	if spec.config ~= nil and type(spec.config) ~= "function" and spec.config ~= true then
		-- The table form is lazy.nvim's removed opts alias, so name the
		-- replacements instead of giving the generic type error.
		if type(spec.config) == "table" then
			spec_err(
				idx,
				spec_id,
				'config = { ... } (lazy.nvim\'s deprecated opts alias) is not supported — use main = "..." with opts = {...}, or config = function() ... end'
			)
		else
			spec_err(idx, spec_id, "config must be a function or true")
		end
	end
	if type(spec.main) == "string" then
		if spec.main == "" then
			spec_err(idx, spec_id, "main must be a non-empty string")
		else
			local reason = unsafe_text_reason(spec.main)
			if reason then
				spec_err(idx, spec_id, "main " .. reason)
			end
		end
	end
	if spec.after ~= nil then
		if type(spec.after) ~= "table" then
			spec_err(idx, spec_id, "after must be an array of plugin ids")
		else
			local n = dense_array_len(spec.after)
			if n == nil then
				spec_err(idx, spec_id, "after must be a dense array of plugin ids (must not be sparse or map-shaped)")
			else
				for i = 1, n do
					local dep_id = spec.after[i]
					if type(dep_id) ~= "string" or dep_id == "" then
						spec_err(idx, spec_id, "after[" .. i .. "] must be a non-empty plugin id string")
					else
						local reason = unsafe_text_reason(dep_id)
						if reason then
							spec_err(idx, spec_id, "after[" .. i .. "] " .. reason)
						end
					end
				end
			end
		end
	end
	local dependencies = spec.dependencies
	if dependencies ~= nil then
		local items = dependency_cache and dependency_cache[spec]
		if items == nil then
			local derr
			items, derr = dependency_items(dependencies)
			if not items then
				spec_err(idx, spec_id, derr)
			end
		end
		if items then
			for i = 1, #items do
				local dep = items[i]
				if type(dep) ~= "string" and type(dep) ~= "table" then
					spec_err(idx, spec_id, "dependencies[" .. i .. "] must be a string or spec table")
				end
			end
		end
	end
	local build = spec.build
	if build ~= nil and type(build) ~= "string" and type(build) ~= "function" and build ~= false then
		if type(build) == "table" then
			local n = dense_array_len(build)
			if n == nil then
				spec_err(idx, spec_id, "build must be a dense list of strings/functions (must not be sparse or map-shaped)")
			else
				for i = 1, n do
					local item = build[i]
					if type(item) ~= "string" and type(item) ~= "function" then
						spec_err(idx, spec_id, "build[" .. i .. "] must be a string or function")
					end
				end
			end
		else
			spec_err(idx, spec_id, "build must be a string, function, false, or a list of strings/functions")
		end
	end
	local module = spec.module
	if module ~= nil and type(module) ~= "string" and type(module) ~= "table" and module ~= false then
		spec_err(idx, spec_id, "module must be a string, array, or false")
	elseif type(module) == "string" then
		if module == "" then
			spec_err(idx, spec_id, "module must be a non-empty string")
		else
			local reason = unsafe_text_reason(module)
			if reason then
				spec_err(idx, spec_id, "module " .. reason)
			end
		end
	elseif type(module) == "table" then
		local n = dense_array_len(module)
		if n == nil then
			spec_err(idx, spec_id, "module must be a dense array of module names (must not be sparse or map-shaped)")
		elseif n == 0 then
			spec_err(idx, spec_id, "module must not be an empty array — use false or omit it")
		else
			for i = 1, n do
				local mod = module[i]
				if type(mod) ~= "string" or mod == "" then
					spec_err(idx, spec_id, "module[" .. i .. "] must be a non-empty string")
				else
					local reason = unsafe_text_reason(mod)
					if reason then
						spec_err(idx, spec_id, "module[" .. i .. "] " .. reason)
					end
				end
			end
		end
	end
	local version = spec.version
	if version ~= nil and version ~= false then
		if type(version) ~= "string" then
			spec_err(idx, spec_id, "version must be a string (semver range) or false")
		end
		-- Validate the range for every spec, including `dir`/dev local checkouts: local checkouts never lower or apply
		-- `version`, but a malformed range is still a configuration error at startup (matching the documented contract
		-- and lazy.nvim's range parsing). semver is required lazily: most configs never use it.
		require("yap.internal.semver").to_semver_range(version, idx, spec_id)
	end
	if spec.branch ~= nil and (type(spec.branch) ~= "string" or spec.branch == "") then
		spec_err(idx, spec_id, "branch must be a non-empty string")
	elseif type(spec.branch) == "string" then
		local reason = unsafe_text_reason(spec.branch)
		if reason then
			spec_err(idx, spec_id, "branch " .. reason)
		elseif not valid_ref_name("refs/remotes/origin/" .. spec.branch) then
			spec_err(idx, spec_id, "branch must be an exact Git branch name without revision expressions")
		end
	end
	if spec.tag ~= nil and (type(spec.tag) ~= "string" or spec.tag == "") then
		spec_err(idx, spec_id, "tag must be a non-empty string")
	elseif type(spec.tag) == "string" then
		local reason = unsafe_text_reason(spec.tag)
		if reason then
			spec_err(idx, spec_id, "tag " .. reason)
		elseif not valid_ref_name("refs/tags/" .. spec.tag) then
			spec_err(idx, spec_id, "tag must be an exact Git tag name without revision expressions")
		end
	end
	if spec.commit ~= nil and (type(spec.commit) ~= "string" or spec.commit == "") then
		spec_err(idx, spec_id, "commit must be a non-empty string")
	elseif type(spec.commit) == "string" then
		local reason = unsafe_text_reason(spec.commit)
		if reason then
			spec_err(idx, spec_id, "commit " .. reason)
		elseif not valid_object_id(spec.commit) then
			spec_err(idx, spec_id, "commit must be an exact hex object id without revision expressions")
		end
	end

	return validate_triggers(spec, idx, spec_id, normalize)
end

-- lazy.nvim's Util.is_list: keys exactly 1..n; empty tables count. This is what makes `{ { "foo/bar" } }` a nested spec
-- list rather than a spec with a table source. Flattening fuses this classification with the sparse/spec-table scan so
-- each table is walked only once.
---@param spec any
---@param out YapSpec[]
---@param label string
---@param visiting table
local function flatten_spec(spec, out, label, visiting)
	if type(spec) == "string" then
		out[#out + 1] = { spec }
		return
	end
	if type(spec) ~= "table" then
		error("compile: " .. label .. " must be a spec table or string", 0)
	end
	if visiting[spec] then
		error("compile: " .. label .. " must not be cyclic", 0)
	end

	local count, numeric_count, max_numeric = 0, 0, 0
	local numeric, string, bad_numeric = false, false, false
	for k in pairs(spec) do
		count = count + 1
		local tk = type(k)
		if tk == "string" then
			string = true
		elseif tk == "number" then
			numeric = true
			if k < 1 or k % 1 ~= 0 then
				bad_numeric = true
			else
				numeric_count = numeric_count + 1
				if k > max_numeric then
					max_numeric = k
				end
			end
		end
	end
	if numeric_count == count and max_numeric == count and not bad_numeric then
		-- Dense 1..n list (including the empty table); # is well-defined here.
		visiting[spec] = true
		for i = 1, count do
			flatten_spec(spec[i], out, label .. "[" .. i .. "]", visiting)
		end
		visiting[spec] = nil
		return
	end
	-- Not a dense 1..n layout. A spec table may still carry [1] as its source plus named fields; other numeric keys
	-- (holes, keys beyond 1) mean a sparse array. Avoid `#` on sparse tables entirely.
	if numeric then
		if not string then
			error("compile: " .. label .. " must not be sparse", 0)
		end
		if bad_numeric or max_numeric > 1 or spec[1] == nil then
			error("compile: " .. label .. " must not be sparse", 0)
		end
	end

	if
		spec[1] ~= nil
		or spec.src ~= nil
		or spec.dir ~= nil
		or spec.url ~= nil
		or spec.import ~= nil
		or spec.specs ~= nil
	then
		out[#out + 1] = spec
		return
	end

	error("compile: " .. label .. " must be a spec table or string", 0)
end

--- The plugin table handed to function-valued triggers at compile time. It mirrors plan.plugin_view's fields, using
--- the planned install path for managed plugins (the checkout does not exist yet).
---@param id string
---@param entry YapEntry
---@param pack_dir string
---@return YapPluginView
local function trigger_plugin_view(id, entry, pack_dir)
	local lazy = entry.lazy
	if lazy == nil then
		lazy = entry.inline_dep == true or not entry.eager
	end
	return {
		name = id,
		dir = entry.dir or entry.install_dir or (entry.pkg and vim.fs.joinpath(pack_dir, entry.pack_kind, entry.pkg)),
		url = entry.src,
		lazy = lazy,
		opts = entry.opts,
		main = entry.main,
		pkg = entry.pkg,
		dev = entry.dev,
		dev_path = entry.dev_path,
		priority = entry.priority,
		branch = entry.branch,
		tag = entry.tag,
		commit = entry.commit,
		version = entry.version,
		pin = entry.pin,
		enabled = entry.enabled,
		cond = entry.cond,
		silent = entry.silent,
		after = entry.after,
		build = entry.build,
		module = entry.module,
		data = entry.data,
		config = entry.spec and entry.spec.config,
		init = entry.init,
		event = entry.spec and entry.spec.event,
		cmd = entry.spec and entry.spec.cmd,
		ft = entry.spec and entry.spec.ft,
		keys = entry.spec and entry.spec.keys,
		dependencies = entry.dependencies,
	}
end

--- lazy.nvim's Plugin.values semantics for a function trigger: the function receives the plugin table and a base list
--- (yap has no spec inheritance, so the base starts empty), and may return a table, a single value, or nil/false to
--- keep the base. A non-table result is wrapped as a one-item list. A throwing function is contained per field/plugin
--- and reported as a warning, matching lazy.nvim instead of aborting the whole setup.
---@param fn function
---@param plugin YapPluginView
---@return table? value
---@return string? err
local function resolve_trigger_function(fn, plugin)
	local base = {}
	local ok, res = pcall(fn, plugin, base)
	if not ok then
		return nil, tostring(res)
	end
	res = res or base
	if type(res) ~= "table" then
		res = { res }
	end
	return res, nil
end

---@param specs YapSpec[]|string|YapSpec
---@param opts? YapSetupOpts
---@return YapCompiled
local function compile(specs, opts)
	if specs == nil then
		error("compile: expected a non-empty array of specs", 0)
	end
	local flattened = {}
	flatten_spec(specs, flattened, "specs", {})
	if #flattened == 0 then
		error("compile: expected a non-empty array of specs", 0)
	end
	specs = flattened

	local dev_opts = opts and opts.dev
	if dev_opts ~= nil and type(dev_opts) ~= "table" then
		error("compile: opts.dev must be a table", 0)
	end
	if dev_opts and dev_opts.path ~= nil then
		if type(dev_opts.path) ~= "string" or dev_opts.path == "" then
			error("compile: opts.dev.path must be a non-empty string", 0)
		end
		local reason = unsafe_text_reason(dev_opts.path)
		if reason then
			error("compile: opts.dev.path " .. reason, 0)
		end
	end
	if dev_opts and dev_opts.fallback ~= nil and type(dev_opts.fallback) ~= "boolean" then
		error("compile: opts.dev.fallback must be a boolean", 0)
	end
	if opts and opts.dev_root ~= nil then
		if type(opts.dev_root) ~= "string" or opts.dev_root == "" then
			error("compile: opts.dev_root must be a non-empty string", 0)
		end
		local reason = unsafe_text_reason(opts.dev_root)
		if reason then
			error("compile: opts.dev_root " .. reason, 0)
		end
	end
	local dev_root = (dev_opts and dev_opts.path) or (opts and opts.dev_root) or "~/projects"
	local dev_fallback = dev_opts and dev_opts.fallback == true
	-- Plain substrings against the plugin URL (not Lua patterns), applied only when the spec does not set `dev`. Copy so
	-- later opts mutation cannot change a compile.
	local dev_patterns = {}
	if dev_opts and dev_opts.patterns ~= nil then
		local n = dense_array_len(dev_opts.patterns)
		if n == nil then
			error("compile: opts.dev.patterns must be a dense array of strings (must not be sparse or map-shaped)", 0)
		end
		for i = 1, n do
			local pattern = dev_opts.patterns[i]
			if type(pattern) ~= "string" or pattern == "" then
				error(("compile: opts.dev.patterns[%d] must be a non-empty string"):format(i), 0)
			end
			dev_patterns[i] = pattern
		end
	end
	-- When no patterns are configured (the default), the per-spec pattern match below can never fire: skip the call.
	local dev_may_match = dev_patterns[1] ~= nil

	-- Index top-level names and resolved sources first so dependency expansion
	-- references them instead of re-registering: `{ "foo/baz", name = "bar" }`
	-- must not reappear as `baz` when another spec depends on `"foo/baz"`.
	local spec_names = {}
	local spec_srcs = {}
	local cached_name = {}
	local cached_name_reason = {}
	local cached_src = {}
	local cached_remote = {}
	for _, spec in ipairs(specs) do
		if not is_unsupported_only(spec) then
			local raw_src = spec[1] or spec.src
			local base = raw_src or spec.dir or spec.url
			local name, name_reason
			if spec.name ~= nil or base then
				name, name_reason = spec_identity(spec.name, base)
			end
			if name then
				spec_names[name] = true
				cached_name[spec] = name
				if name_reason then
					cached_name_reason[spec] = name_reason
				end
			end
			-- Only an explicit name can differ from the source-derived name, so only those specs need the resolved-source
			-- index for dependency lookup. Other specs resolve their source in the main loop after validation, avoiding
			-- a duplicate path/control scan during the pre-pass.
			if base and spec.name ~= nil then
				local src_str = type(raw_src) == "string" and raw_src or nil
				local url_str = type(spec.url) == "string" and spec.url or nil
				local dir_str = type(spec.dir) == "string" and spec.dir or nil
				-- Paths are only resolved/expanded here; expand_home leaves control-byte paths untouched and the
				-- main loop's validate_spec still rejects them before anything uses the resolved source.
				local remote = (src_str or url_str) and resolve_remote(src_str, url_str) or nil
				local resolved
				if dir_str then
					resolved = dir_str:byte(1) == 126 and expand_home(dir_str) or dir_str
				else
					resolved = remote
				end
				if resolved then
					cached_src[spec] = resolved
					if name then
						spec_srcs[resolved] = name
					end
				end
				if remote then
					cached_remote[spec] = remote
				end
			end
		end
	end

	local expanded = {}
	local expanded_idx = {}
	local expanded_names = {}
	local expanded_srcs = {}
	-- Diagnostics are data: compile never notifies. Known-difference messages are deduped per compile (issue #12); the
	-- shell flushes the list after compile returns.
	local diagnostics = {}
	local function warn(message)
		diagnostics[#diagnostics + 1] = { message = message }
	end
	local kd_notified = {}
	local function notify_kd(id, detail, key)
		key = key or id
		if kd_notified[key] then
			return
		end
		kd_notified[key] = true
		diagnostics[#diagnostics + 1] = { id = id, detail = detail }
	end
	-- Deduped per field per compile: one message per field, so N specs sharing a field do not produce N diagnostics. The
	-- first offending spec is named in the message.
	local warned = {}
	-- `after` names derived from deps live here, not on user specs: a spec table may be passed to lazy.nvim later.
	local dep_after = {}
	local dependency_cache = {}
	local string_dep_cache = {}
	-- Inline dependency graph: top-level specs stay active per their own verdict; an expanded inline dep is active
	-- only while at least one parent stays active (lazy.nvim drops a disabled plugin's inline deps). Allocated only
	-- when a dependency actually appears, so dependency-free configs pay nothing.
	local inline_specs
	local dep_parents_by_id

	-- import/specs-only specs have no yap equivalent and no plugin source: report yap-020 consistently and drop them
	-- before dependency expansion so their dependencies are neither expanded nor left dangling. Specs that also carry
	-- a source still register normally after the same diagnostic.
	local top_specs = {}
	local top_idx = {}
	for idx, spec in ipairs(specs) do
		if is_unsupported_only(spec) then
			local raw = spec.import ~= nil and spec.import or spec.specs
			local spec_id = type(raw) == "string" and raw or (spec.import ~= nil and "import" or "specs")
			warn_unsupported(spec, idx, spec_id, warned, notify_kd)
		else
			top_specs[#top_specs + 1] = spec
			top_idx[#top_idx + 1] = idx
		end
	end

	--- Expand one spec's dependencies recursively, deepest first, so `after` always points at a registered id. Top-level
	--- names are referenced, not re-registered (lazy.nvim's fragment merge is out of scope).
	---@param spec table
	---@param label string
	---@param idx integer
	local function expand_dependencies(spec, label, idx)
		-- lazy.nvim skips deps of a plugin disabled at compile time. Function-valued cond/enabled cannot be decided here,
		-- so expand and let the plan skip the parent.
		if spec.dependencies == nil or spec.enabled == false or spec.cond == false then
			return
		end
		-- Guard shapes before derive/expand: validate_spec runs later and a
		-- malformed value would crash with a raw index error here. Accepts the
		-- single spec-table dependency form as well as arrays/strings.
		local deps, derr = dependency_items(spec.dependencies)
		if not deps then
			error(label .. ": " .. derr, 0)
		end
		dependency_cache[spec] = deps
		local dep_names = {}
		local parent_id = cached_name[spec]
		for i = 1, #deps do
			local dep = deps[i]
			local dep_type = type(dep)
			if dep_type ~= "string" and dep_type ~= "table" then
				error(label .. ": dependencies[" .. i .. "] must be a string or spec table", 0)
			end
			local dep_spec, dep_name, dep_name_reason, dep_src, is_string_dep, skip_dep
			if dep_type == "string" then
				is_string_dep = true
				local cached = string_dep_cache[dep]
				if cached then
					dep_spec, dep_name, dep_name_reason, dep_src = cached.spec, cached.name, cached.reason, cached.src
				else
					dep_spec = { dep }
					dep_name, dep_name_reason = derive_name(dep)
					-- A non-empty string source always resolves (to itself or a GitHub shorthand URL); no pcall needed.
					dep_src = resolve_remote(dep, nil)
					string_dep_cache[dep] = {
						spec = dep_spec,
						name = dep_name,
						reason = dep_name_reason,
						src = dep_src,
					}
				end
			else
				dep_spec = dep
				if is_unsupported_only(dep_spec) then
					local raw = dep_spec.import ~= nil and dep_spec.import or dep_spec.specs
					local dep_spec_id = type(raw) == "string" and raw or (dep_spec.import ~= nil and "import" or "specs")
					warn_unsupported(dep_spec, idx, dep_spec_id, warned, notify_kd)
					skip_dep = true
				else
					-- Same derivation as the compile loop, so dir/url-only inline deps resolve to the id the registry will use.
					local dep_raw_src = dep_spec[1] or dep_spec.src
					local dep_base = dep_raw_src or dep_spec.dir or dep_spec.url
					dep_name, dep_name_reason = spec_identity(dep_spec.name, dep_base or "")
					if dep_base then
						local ok, resolved = pcall(resolve_src, dep_raw_src, dep_spec.dir, dep_spec.url)
						if ok then
							dep_src = resolved
						end
					end
				end
			end
			if not skip_dep then
				-- Prefer a top-level spec by name, then by resolved source (a renamed spec must not be re-registered under its
				-- repo name), then an already-expanded dep.
				local existing_top = (spec_names[dep_name] and dep_name) or (dep_src and spec_srcs[dep_src])
				local existing_expanded = (dep_src and expanded_srcs[dep_src]) or (expanded_names[dep_name] and dep_name)
				local target = existing_top or existing_expanded or dep_name
				if parent_id then
					dep_parents_by_id = dep_parents_by_id or {}
					local parents = dep_parents_by_id[target]
					if not parents then
						parents = {}
						dep_parents_by_id[target] = parents
					end
					if not contains(parents, parent_id) then
						parents[#parents + 1] = parent_id
					end
				end
				if not contains(dep_names, target) then
					dep_names[#dep_names + 1] = target
					if not existing_top and not existing_expanded then
						-- Mark before recursing so a cycle references the in-flight spec instead of recursing forever.
						expanded_names[dep_name] = true
						cached_name[dep_spec] = dep_name
						if dep_name_reason then
							cached_name_reason[dep_spec] = dep_name_reason
						end
						if dep_src then
							expanded_srcs[dep_src] = dep_name
							cached_src[dep_spec] = dep_src
						end
						if not is_string_dep then
							expand_dependencies(dep_spec, ("dependency %q"):format(dep_name), idx)
						end
						inline_specs = inline_specs or {}
						inline_specs[dep_spec] = true
						expanded[#expanded + 1] = dep_spec
						expanded_idx[#expanded] = idx
					end
				end
			end
		end
		dep_after[spec] = dep_names
	end

	for pos, spec in ipairs(top_specs) do
		local idx = top_idx[pos]
		if spec.dependencies ~= nil and spec.enabled ~= false and spec.cond ~= false then
			expand_dependencies(spec, "spec [" .. idx .. "]", idx)
		end
		expanded[#expanded + 1] = spec
		expanded_idx[#expanded] = idx
	end

	local registry = {}
	-- Registry insertion order (spec order, deterministic). The installer adds the sorted order it needs itself;
	-- compile does not sort on the startup path for a consumer that never runs there.
	local ids = {}
	local routes = {
		events = {},
		fts = {},
		cmds = {},
		keys = {},
		modules = {},
	}

	-- Function triggers are evaluated after entries get their final eager/pack_kind verdicts, so the plugin table they
	-- receive matches the one hooks see. Nil when no spec uses them (the common startup path allocates nothing).
	local function_entries
	-- Key routes are replayed in declaration order after function triggers are resolved, so a static `rhs = false`
	-- cancels an earlier function-provided binding (and vice versa) exactly like lazy.nvim.
	local key_ops = {}
	local key_canon_index = {}

	for pos, spec in ipairs(expanded) do
		local idx = expanded_idx[pos]
		local has_fn_trigger = type(spec.event) == "function"
			or type(spec.ft) == "function"
			or type(spec.cmd) == "function"
			or type(spec.keys) == "function"
		local validated_event, validated_ft, validated_cmd, validated_keys =
			validate_spec(spec, idx, warned, notify_kd, warn, dependency_cache, not has_fn_trigger)

		local src = spec[1] or spec.src
		local dir = spec.dir
		local url = spec.url
		local base_src = src or dir or url
		local name, name_reason = cached_name[spec], cached_name_reason[spec]
		if name == nil then
			name, name_reason = spec_identity(spec.name, base_src)
		end
		local pkg = name

		if registry[name] then
			-- Same id twice would drop the first spec's init/config/after but
			-- keep its pack entry and trigger ids; refuse instead.
			error(
				"spec ["
					.. idx
					.. "] ("
					.. tostring(src or dir or url)
					.. ") has duplicate name '"
					.. name
					.. "' (already defined by "
					.. tostring(registry[name].src)
					.. ")",
				0
			)
		end
		local enabled = spec.enabled
		if enabled == nil then
			enabled = true
		end

		-- Merge explicit `after` with dependency-derived names in that order, without touching the user's spec table. Dedup
		-- keeps a dep named both ways wired once.
		local after = dep_after[spec] or {}
		if spec.after then
			local merged = copy_array(spec.after)
			for _, n in ipairs(after) do
				if not contains(merged, n) then
					merged[#merged + 1] = n
				end
			end
			after = merged
		end

		-- Keep build = false distinct from nil: nil enables build-file auto-detection in the installer, while false (and
		-- an empty list) disables all builds.
		local build = spec.build

		-- opts without config, and config = true, desugar to require(main).setup(opts) at load. main is resolved at load
		-- time because the plugin is not installed during compile. The closure captures only pure values, so recompiles are
		-- deterministic. Fast-path policy: malformed opts/main shapes are ignored rather than triggering an implicit
		-- config call or handing a non-string module name to require().
		local config = spec.config
		local spec_opts = spec.opts
		if config == nil and (type(spec_opts) == "table" or type(spec_opts) == "function") then
			config = true
		end
		local auto_main = config == true
		if config == true then
			local explicit_main = type(spec.main) == "string" and spec.main or nil
			local plugin_name = name
			config = function(plugin, config_opts)
				local main = explicit_main
					or (plugin and plugin.manifest_main)
					or require("yap.internal.mainmod").get_main(plugin and plugin.dir, plugin_name)
				if not main then
					error(
						("Lua module not found for config of %s. Please use a `config()` function instead"):format(plugin_name),
						0
					)
				end
				local mod = require(main)
				if type(mod.setup) ~= "function" then
					error(("module %q has no setup function"):format(main), 0)
				end
				mod.setup(config_opts or {})
			end
		end

		local norm_event, norm_ft, norm_cmd, norm_keys
		if not has_fn_trigger then
			norm_event, norm_ft, norm_cmd, norm_keys = validated_event, validated_ft, validated_cmd, validated_keys
		end
		local remote_src = cached_remote[spec]
		if remote_src == nil then
			remote_src = resolve_remote(src, url)
		end
		local resolved_src = cached_src[spec]
		if resolved_src == nil then
			if dir then
				resolved_src = dir:byte(1) == 126 and expand_home(dir) or dir
			elseif remote_src then
				resolved_src = remote_src
			else
				error("resolve_src: no source available (specify [1], .dir, or .url)", 0)
			end
		end

		-- Module name(s) that trigger on require(). Explicit only: repo names
		-- do not reliably match module names (cmp-buffer ships cmp_buffer). Keep `entry.module` as the public/plugin
		-- view and precompute the normalized array once so the load path never allocates or type-checks it.
		local modname = spec.module
		local normalized_modules
		if type(modname) == "string" then
			normalized_modules = { modname }
		elseif type(modname) == "table" then
			normalized_modules = modname
		end

		-- Resolved once here. A non-nil dev_src also marks a local checkout. An explicit `dir` wins over dev/dev_path
		-- (lazy.nvim parity), and a missing root-derived dev clone with dev.fallback clears the active dev field.
		local dev_src
		local dev_from_root = false
		local resolved_dev = spec.dev
		if resolved_dev == "" then
			-- dev='' behaves like an absent field: patterns still apply and entry.dev stays nil.
			resolved_dev = nil
		end
		if dir == nil then
			if spec.dev == true then
				dev_from_root = true
				dev_src = expand_home(join_path(dev_root, name))
			elseif type(spec.dev) == "string" and spec.dev ~= "" then
				-- Per-plugin dev directory: leading ~ expands, absolute/relative stay verbatim.
				dev_src = expand_home(spec.dev)
			elseif spec.dev_path then
				dev_src = expand_home(spec.dev_path)
			elseif
				dev_may_match
				and (spec.dev == nil or spec.dev == "")
				and not is_local_src(resolved_src)
				and matches_dev_pattern(dev_patterns, resolved_src)
			then
				-- A URL substring match acts like `dev = true` (`<dev_root>/<name>`) when the spec neither opts in nor out.
				-- selene: allow(if_same_then_else)
				dev_from_root = true
				dev_src = expand_home(join_path(dev_root, name))
			end
		end
		-- `dev.fallback`: a missing root-derived clone falls back to the remote
		-- source. Explicit `dev = "<path>"` / `dev_path` are never probed.
		if dev_src and dev_from_root and dev_fallback and not is_directory(dev_src) then
			dev_src = nil
			if spec.dev == true then
				resolved_dev = nil
			end
		end
		local local_source = dev_src or resolved_src

		-- `dir`, dev paths, and path-like `[1]` values are local checkouts: yap never installs or updates them. The plan
		-- loads them by exact runtimepath path. Everything else is managed by the installer. `entry.src` keeps the
		-- remote URL when one was declared, while `entry.dir` carries the local checkout path.
		local is_local = dir ~= nil or dev_src ~= nil or is_local_src(local_source)
		local local_dir
		if is_local then
			local_dir = normalize_local_dir(local_source)
		end
		local entry_src = remote_src or local_source

		-- `name_reason` comes from spec_identity: explicit names are validated there, derived ones by derive_name's
		-- fused scan. Re-walking the name here would repeat the byte pass for every spec.
		if name_reason then
			error(("spec [%d] (%s): name %q %s"):format(idx, tostring(base_src or name), tostring(name), name_reason), 0)
		end

		local version_spec
		if spec.commit == nil and spec.tag == nil and spec.version ~= nil and spec.version ~= false then
			version_spec = spec.version
		end

		-- A trigger field is present even when its normalized route list is empty (e.g. `ft = {}`), and lazy.nvim
		-- treats the field itself as the lazy verdict. `lazy = false` still overrides below.
		local has_route = spec.event ~= nil
			or spec.ft ~= nil
			or spec.cmd ~= nil
			or spec.keys ~= nil
			or (modname ~= nil and modname ~= false)

		local entry = {
			id = name,
			src = entry_src,
			local_plugin = is_local,
			config = config,
			spec = spec,
			enabled = enabled,
			after = after,
			silent = spec.silent == true,
			priority = type(spec.priority) == "number" and spec.priority or 50,
			lazy = spec.lazy,
			has_route = has_route,
			pin = spec.pin == true,
			pkg = (not is_local) and pkg or nil,
		}
		if local_dir ~= nil then
			entry.dir = local_dir
			entry.local_native_runtime_ok = local_dir_native_runtime_ok(local_dir)
		end
		if spec.init ~= nil then
			entry.init = spec.init
		end
		if auto_main then
			entry.auto_main = true
		end
		if spec.cond ~= nil then
			entry.cond = spec.cond
		end
		if build ~= nil then
			entry.build = build
		end
		if modname ~= nil then
			entry.module = modname
		end
		if normalized_modules ~= nil then
			entry.modules = normalized_modules
		end
		if spec.main ~= nil then
			entry.main = spec.main
		end
		if spec.opts ~= nil then
			entry.opts = spec.opts
		end
		if resolved_dev ~= nil then
			entry.dev = resolved_dev
		end
		if spec.dev_path ~= nil then
			entry.dev_path = spec.dev_path
		end
		if version_spec ~= nil then
			entry.version = version_spec
		end
		if spec.branch ~= nil then
			entry.branch = spec.branch
		end
		if spec.tag ~= nil then
			entry.tag = spec.tag
		end
		if spec.commit ~= nil then
			entry.commit = spec.commit
		end
		if spec.data ~= nil then
			entry.data = spec.data
		end
		if dep_after[spec] ~= nil then
			entry.dependencies = dep_after[spec]
		end
		if inline_specs and inline_specs[spec] then
			entry.inline_dep = true
			if dep_parents_by_id then
				entry.dep_parents = dep_parents_by_id[name]
			end
		end
		registry[name] = entry

		ids[#ids + 1] = name

		if
			spec.silent ~= true
			and is_local
			and build ~= nil
			and build ~= false
			and not (type(build) == "table" and dense_array_len(build) == 0)
		then
			warn("plugin '" .. name .. "' is a local directory; build is not run by the installer")
		end

		local statically_disabled = spec.enabled == false or spec.cond == false
		if has_fn_trigger then
			-- Statically disabled plugins must not execute trigger functions.
			if not statically_disabled then
				function_entries = function_entries or {}
				function_entries[#function_entries + 1] = {
					idx = idx,
					spec_id = tostring(src or dir or url),
					spec = spec,
					entry = registry[name],
					name = name,
				}
			end
		else
			if #norm_event > 0 then
				add_to_event_route(routes.events, norm_event, name)
			end
			if #norm_ft > 0 then
				add_to_route(routes.fts, norm_ft, name)
			end
			if #norm_cmd > 0 then
				add_to_route(routes.cmds, norm_cmd, name)
			end
			if #norm_keys > 0 and not statically_disabled then
				key_ops[#key_ops + 1] = { idx = idx, name = name, keys = norm_keys, silent = spec.silent == true }
			end
		end
		if normalized_modules then
			add_to_route(routes.modules, normalized_modules, name)
		end
	end

	for id, entry in pairs(registry) do
		for _, dep_id in ipairs(entry.after or {}) do
			if not registry[dep_id] and not entry.silent then
				warn("plugin '" .. id .. "' has after dependency on '" .. dep_id .. "' which does not exist")
			end
		end
	end

	-- Dependencies of lazy plugins stay `opt` and load on trigger; dependencies of eager (`start`) plugins are
	-- themselves eager (`start`) unless they opted into lazy loading (`lazy = true` or a trigger route), so Neovim's
	-- native `packloadall` loads the entire eager tree without `:packadd!` at startup. Only an inline-only dependency
	-- defaults to lazy: a separately declared top-level plugin stays eager even when another lazy spec names it in
	-- `dependencies`/`after` (lazy.nvim's top-level fragment keeps `lazy = false`).
	local eager_queue = {}
	for id, entry in pairs(registry) do
		entry.is_dep = entry.inline_dep == true
		-- lazy.nvim's `lazy` override:
		--   false -> eager even with triggers / dep status
		--   true  -> never eager
		--   nil   -> eager only without triggers and not a dep
		entry.eager = entry.lazy == false or (entry.lazy ~= true and not entry.has_route and not entry.is_dep)
		if entry.eager then
			eager_queue[#eager_queue + 1] = id
		end
	end
	local q = 1
	while q <= #eager_queue do
		local entry = registry[eager_queue[q]]
		q = q + 1
		for _, dep_id in ipairs(entry.after or {}) do
			local dep = registry[dep_id]
			if dep and not dep.eager and dep.lazy ~= true and not dep.has_route then
				dep.eager = true
				eager_queue[#eager_queue + 1] = dep_id
			end
		end
	end

	-- Package placement is the public native distinction from design.md: non-lazy plugins live under `start/` (Neovim
	-- loads them during startup) and lazy plugins under `opt/` (yap activates them with `:packadd`).
	for _, entry in pairs(registry) do
		entry.pack_kind = entry.eager and "start" or "opt"
	end

	if function_entries then
		local pack_dir
		if opts and opts.pack_dir ~= nil then
			pack_dir = normalize_pack_dir(opts.pack_dir, "compile: opts.")
		else
			pack_dir = vim.fs.joinpath(vim.fn.stdpath("data"), "site", "pack", "yap")
		end
		for _, item in ipairs(function_entries) do
			local spec, entry, name = item.spec, item.entry, item.name
			local plugin = trigger_plugin_view(name, entry, pack_dir)
			local event_value, ft_value, cmd_value, keys_value = spec.event, spec.ft, spec.cmd, spec.keys
			local function eval_trigger(field, fn)
				local value, ferr = resolve_trigger_function(fn, plugin)
				if ferr then
					if spec.silent ~= true then
						warn(("spec [%d] (%s): %s trigger function failed: %s"):format(item.idx, item.spec_id, field, ferr))
					end
					return nil
				end
				return value
			end
			if type(event_value) == "function" then
				event_value = eval_trigger("event", event_value)
			end
			if type(ft_value) == "function" then
				ft_value = eval_trigger("ft", ft_value)
			end
			if type(cmd_value) == "function" then
				cmd_value = eval_trigger("cmd", cmd_value)
			end
			if type(keys_value) == "function" then
				keys_value = eval_trigger("keys", keys_value)
			end
			local norm_event, norm_ft, norm_cmd, norm_keys =
				validate_trigger_values(item.idx, item.spec_id, event_value, ft_value, cmd_value, keys_value, true)
			if keys_value ~= spec.keys and spec.silent ~= true then
				local dropped = dropped_key_options(keys_value)
				if dropped then
					notify_kd(
						"yap-016",
						("spec [%d] (%s): keys option(s) %s are dropped"):format(
							item.idx,
							item.spec_id,
							table.concat(dropped, ", ")
						)
					)
				end
			end
			if #norm_event > 0 then
				add_to_event_route(routes.events, norm_event, name)
			end
			if #norm_ft > 0 then
				add_to_route(routes.fts, norm_ft, name)
			end
			if #norm_cmd > 0 then
				add_to_route(routes.cmds, norm_cmd, name)
			end
			if #norm_keys > 0 then
				key_ops[#key_ops + 1] = {
					idx = item.idx,
					name = name,
					keys = norm_keys,
					silent = spec.silent == true,
				}
			end
		end
	end

	if function_entries then
		table.sort(key_ops, function(a, b)
			return a.idx < b.idx
		end)
	end
	local function noop_warn() end
	for _, op in ipairs(key_ops) do
		add_to_key_route(routes.keys, op.keys, op.name, op.silent and noop_warn or warn, key_canon_index)
	end

	-- Dependency cycles are a compile-time error, not something to discover when a trigger happens to fire. The load
	-- path has its own guard (a cycle must never recurse), but by then the user has a running editor and a partial load.
	local state = {}
	local stack = {}
	local function visit(id)
		if state[id] == 2 then
			return
		end
		if state[id] == 1 then
			local at = 1
			for i = 1, #stack do
				if stack[i] == id then
					at = i
					break
				end
			end
			local path = {}
			for i = at, #stack do
				path[#path + 1] = stack[i]
			end
			path[#path + 1] = id
			error("spec: circular dependency: " .. table.concat(path, " -> "), 0)
		end
		state[id] = 1
		stack[#stack + 1] = id
		for _, dep in ipairs(registry[id].after or {}) do
			if registry[dep] then
				visit(dep)
			end
		end
		stack[#stack] = nil
		state[id] = 2
	end
	for _, id in ipairs(ids) do
		visit(id)
	end

	return {
		registry = registry,
		routes = routes,
		diagnostics = diagnostics,
	}
end

-- Exported for the standalone unit tests and benchmarks.
return {
	compile = compile,
	derive_name = derive_name,
	pkg_name = pkg_name,
	resolve_src = resolve_src,
	normalize_keys = normalize_keys,
	normalize_events = normalize_events,
	normalize_pack_dir = normalize_pack_dir,
	CONSUMED_KEYS = CONSUMED_KEYS,
	UNSUPPORTED_FIELDS = UNSUPPORTED_FIELDS,
}
