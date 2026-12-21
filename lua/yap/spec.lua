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

local function normalize_array(v)
	if v == nil then
		return {}
	elseif type(v) == "string" then
		return { v }
	elseif type(v) == "table" then
		return copy_array(v)
	end
	return {}
end

-- Byte categories for the fused scan in derive_name: 1 = path separator, 2 = whitespace, 3 = Vim glob metacharacter.
-- `:` is deliberately absent (`:packadd` globs it harmlessly); `/`, `\`, whitespace 9-13 and `[]{}*?` match the
-- per-byte check in invalid_pkg_name exactly.
local BYTE_CLASS = {
	[9] = 2,
	[10] = 2,
	[11] = 2,
	[12] = 2,
	[13] = 2,
	[32] = 2,
	[42] = 3,
	[47] = 1,
	[63] = 3,
	[91] = 3,
	[92] = 1,
	[93] = 3,
	[123] = 3,
	[125] = 3,
}
for b = 0, 8 do
	BYTE_CLASS[b] = 4
end
for b = 14, 31 do
	BYTE_CLASS[b] = 4
end
BYTE_CLASS[127] = 4
local CLASS_REASON = {
	"must not contain path separators",
	"must not contain whitespace (`:packadd` cannot address it reliably)",
	"must not contain Vim glob metacharacters ([]{}*?) because `:packadd` resolves package names as globs",
	"must not contain control characters",
}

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
	if e >= 4 and src:byte(e - 3) == 46 and src:byte(e - 2) == 103 and src:byte(e - 1) == 105 and src:byte(e) == 116 then
		e = e - 4 -- trailing ".git"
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
	if e - i <= 1 then -- short enough to be a relative path component
		local name = src:sub(i, e)
		if name == "." or name == ".." then
			return name, "must not be a relative path component"
		end
		return name, class and CLASS_REASON[class]
	end
	return src:sub(i, e), class and CLASS_REASON[class]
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
	if b1 == 47 or b1 == 126 then -- "/" or "~"
		return true
	end
	if b1 == 46 then -- "."-prefixed: relative local path, matching resolve_src (".hidden/repo" included)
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
	local i, n = 1, #name
	while i <= n do
		local class = BYTE_CLASS[name:byte(i)]
		if class then
			return CLASS_REASON[class]
		end
		i = i + 1
	end
	return nil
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

--- Expand a leading "~". Byte test, not `:match("^~")`: LuaJIT patterns run
--- interpreted (~50 ns vs sub-ns on this hot path).
---@param path string
---@return string
local function expand_home(path)
	if path:byte(1) == 126 then -- "~"
		return vim.fn.expand(path)
	end
	return path
end

local function resolve_src(src, dir, url)
	if dir then
		return expand_home(dir)
	end

	if url then
		return url
	end

	if src then
		local b1 = src:byte(1)
		if b1 == 126 then -- "~"
			return vim.fn.expand(src)
		elseif b1 == 47 or b1 == 46 then -- "/" or "."
			return src
		elseif
			src:sub(1, 8) == "https://"
			or src:sub(1, 7) == "http://"
			or src:sub(1, 7) == "file://"
			or src:sub(1, 6) == "ssh://"
			or src:sub(1, 6) == "git://"
			or src:sub(1, 4) == "git@"
		then
			return src
		end
		return "https://github.com/" .. src
	end

	error("resolve_src: no source available (specify [1], .dir, or .url)", 0)
end

local function normalize_keys(v)
	if v == nil then
		return {}
	elseif type(v) == "string" then
		return { { lhs = v, mode = "n" } }
	elseif type(v) == "table" then
		local result = {}
		for _, item in ipairs(v) do
			if type(item) == "string" then
				table.insert(result, { lhs = item, mode = "n" })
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
				table.insert(result, {
					lhs = item.lhs or item[1],
					mode = item.mode or "n",
					rhs = rhs,
					desc = item.desc,
					silent = item.silent,
					ft = item.ft,
				})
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
	local ev, pat = s:match("^(%w+)%s+(.*)$")
	ev = ev or s
	pat = (pat and pat ~= "") and pat or nil
	return { event = EVENT_ALIASES[ev] or ev, pattern = pat }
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
		local items = v.event ~= nil and { v } or v
		for _, item in ipairs(items) do
			if type(item) == "string" then
				table.insert(result, parse_event_string(item))
			elseif type(item) == "table" then
				local events = type(item.event) == "table" and item.event or { item.event }
				for _, ev in ipairs(events) do
					local parsed = parse_event_string(ev)
					table.insert(result, {
						event = parsed.event,
						pattern = item.pattern or parsed.pattern,
					})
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
		if not route_map[key] then
			route_map[key] = {}
		end
		-- Same dedup as key routes: a plugin declaring a trigger twice
		-- still appears (and loads) once.
		if not contains(route_map[key], plugin_id) then
			table.insert(route_map[key], plugin_id)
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
			table.insert(variants, variant)
		end
		if not contains(variant.ids, plugin_id) then
			table.insert(variant.ids, plugin_id)
		end
	end
end

--- Variant identity for `ft`: an ft set as one comparable string ("" = global).
local function ft_id(value)
	if not value then
		return ""
	end
	-- Length-prefixed: a plain "\0" join collides ({ "a\0b" } vs { "a", "b" }).
	local parts = {}
	for i = 1, #value do
		parts[i] = #value[i] .. ":" .. value[i]
	end
	return table.concat(parts, "\0")
end

--- One variant per (lhs, mode); a `mode` array expands in declaration order. Each variant is an independent trigger
--- map, so an n-mode press cannot fire a v-only declaration. Variants sharing lhs+mode share one map, so mismatched
--- rhs/desc/silent warns and keeps the first.
local function add_to_key_route(route_map, keys, plugin_id, warn)
	for i = 1, #keys do
		local ke = keys[i]
		local lhs = ke.lhs
		local modes = type(ke.mode) == "table" and ke.mode or { ke.mode }
		local seen_modes = {}
		for j = 1, #modes do
			local mode = modes[j]
			-- Dedup repeated modes. An empty mode array creates no variants (lazy.nvim resolves no handler and keeps the
			-- plugin lazy), so do not leave an empty route behind.
			if not seen_modes[mode] then
				seen_modes[mode] = true
				-- `ft` is part of lazy.nvim's handler id, so a buffer-local
				-- and a global declaration for the same lhs/mode are distinct.
				local ft = ke.ft
				if type(ft) == "string" then
					ft = { ft }
				elseif type(ft) == "table" then
					ft = copy_array(ft)
				end
				local variants = route_map[lhs]
				-- `rhs = false` / vim.NIL removes this plugin's id from
				-- lazy.nvim's resolved handler map. Declaration order matters:
				-- a later false cancels an earlier binding, a later binding
				-- re-adds. A shared variant only loses this plugin's id.
				if ke.rhs == false then
					if variants then
						local want = ft_id(ft)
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
							route_map[lhs] = nil
						end
					end
				else
					if not variants then
						variants = {}
						route_map[lhs] = variants
					end
					local variant
					for k = 1, #variants do
						if variants[k].mode == mode and ft_id(variants[k].ft) == ft_id(ft) then
							variant = variants[k]
							break
						end
					end
					if not variant then
						variant = { mode = mode, ids = {}, rhs = ke.rhs, desc = ke.desc, silent = ke.silent, ft = ft }
						table.insert(variants, variant)
					elseif variant.rhs ~= ke.rhs or variant.desc ~= ke.desc or variant.silent ~= ke.silent then
						warn(
							("keys %q in mode %q is shared by multiple plugins with different rhs/opts — keeping the first"):format(
								lhs,
								mode
							)
						)
					end
					-- A plugin may declare the same (lhs, mode) more than once;
					-- its id still appears once (it is loaded at most once).
					if not contains(variant.ids, plugin_id) then
						table.insert(variant.ids, plugin_id)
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
	-- `optional = false` already matches yap (deps are always required); warning on it would also
	-- consume the dedup slot and suppress a later real `optional = true` warning.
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

-- Dense 1..n only: ipairs stops at the first hole, so a map-shaped or sparse
-- table (ft = { lua = true }, module = { [1] = "a", [3] = "b" }) would
-- silently drop entries and turn a lazy spec eager (or leave it triggerless).
-- Empty counts as dense; empty-array semantics stay as they were.
local function is_dense_array(v)
	local n = 0
	for _ in pairs(v) do
		n = n + 1
		if v[n] == nil then
			return false
		end
	end
	return true
end

local function is_string_array(v)
	if type(v) ~= "table" or not is_dense_array(v) then
		return false
	end
	for _, item in ipairs(v) do
		if type(item) ~= "string" then
			return false
		end
	end
	return true
end

--- Function-shaped triggers are valid in lazy.nvim but rejected here: yap has no runtime evaluation, and normalizing
--- them to "no trigger" would silently make the plugin eager.
local function validate_triggers(spec, idx, spec_id)
	-- A spec with no trigger fields has nothing to validate: every check below is guarded by a non-nil field. Testing the
	-- four fields directly skips the two iterator loops (six field checks) and the `bad` closure for the trigger-free spec.
	if spec.event == nil and spec.ft == nil and spec.cmd == nil and spec.keys == nil then
		return
	end

	local function bad(field, msg)
		require("yap.internal.diag").bad(idx, spec_id, field, msg)
	end

	-- Probed field by field instead of iterating TRIGGER_FIELDS: the iterator machinery is paid per triggered
	-- spec and used by none of the four checks in the common case.
	local event, ft_value, cmd_value, keys_value = spec.event, spec.ft, spec.cmd, spec.keys
	if type(event) == "function" then
		bad("event", "must be a string or array — function triggers are not supported by yap")
	elseif event ~= nil and type(event) ~= "string" and type(event) ~= "table" then
		bad("event", "must be a string or array")
	elseif event == "" then
		-- Would match everything (FileType "") or raise at plan time.
		bad("event", "must not be empty")
	end
	if type(ft_value) == "function" then
		bad("ft", "must be a string or array — function triggers are not supported by yap")
	elseif ft_value ~= nil and type(ft_value) ~= "string" and type(ft_value) ~= "table" then
		bad("ft", "must be a string or array")
	elseif ft_value == "" then
		bad("ft", "must not be empty")
	end
	if type(cmd_value) == "function" then
		bad("cmd", "must be a string or array — function triggers are not supported by yap")
	elseif cmd_value ~= nil and type(cmd_value) ~= "string" and type(cmd_value) ~= "table" then
		bad("cmd", "must be a string or array")
	elseif cmd_value == "" then
		bad("cmd", "must not be empty")
	end
	if type(keys_value) == "function" then
		bad("keys", "must be a string or array — function triggers are not supported by yap")
	elseif keys_value ~= nil and type(keys_value) ~= "string" and type(keys_value) ~= "table" then
		bad("keys", "must be a string or array")
	elseif keys_value == "" then
		bad("keys", "must not be empty")
	end

	-- Map-shaped or sparse trigger tables would be read as empty by ipairs and
	-- silently make the plugin eager (or triggerless-lazy). The one valid map
	-- form is event = { event = ..., pattern = ... } with no array part.
	if type(event) == "table" and not is_dense_array(event) then
		if not (event.event ~= nil and #event == 0) then
			bad("event", "must be an array — map-shaped or sparse tables would silently drop entries")
		end
	end
	if type(ft_value) == "table" and not is_dense_array(ft_value) then
		bad("ft", "must be an array — map-shaped or sparse tables would silently drop entries")
	end
	if type(cmd_value) == "table" and not is_dense_array(cmd_value) then
		bad("cmd", "must be an array — map-shaped or sparse tables would silently drop entries")
	end
	if type(keys_value) == "table" and not is_dense_array(keys_value) then
		bad("keys", "must be an array — map-shaped or sparse tables would silently drop entries")
	end

	if type(spec.event) == "table" then
		local function check_event_spec(item, label)
			local ev = item.event
			if type(ev) == "string" then
				if ev == "" then
					bad(label, "event must not be empty")
				end
			elseif not is_string_array(ev) then
				bad(label, "must have event = string | string[]")
			else
				for _, e in ipairs(ev) do
					if e == "" then
						bad(label, "event must not be empty")
					end
				end
			end
			if item.pattern ~= nil and type(item.pattern) ~= "string" then
				bad(label, "pattern must be a string")
			end
		end

		if spec.event.event ~= nil then
			check_event_spec(spec.event, "event")
		else
			for i, item in ipairs(spec.event) do
				local label = "event[" .. i .. "]"
				if type(item) == "table" then
					check_event_spec(item, label)
				elseif type(item) ~= "string" then
					bad(label, "must be a string or { event, pattern } table")
				elseif item == "" then
					bad(label, "must not be empty")
				end
			end
		end
	end

	if type(ft_value) == "table" then
		for i, item in ipairs(ft_value) do
			if type(item) ~= "string" then
				bad("ft[" .. i .. "]", "must be a string")
			elseif item == "" then
				bad("ft[" .. i .. "]", "must not be empty")
			end
		end
	end
	if type(cmd_value) == "table" then
		for i, item in ipairs(cmd_value) do
			if type(item) ~= "string" then
				bad("cmd[" .. i .. "]", "must be a string")
			elseif item == "" then
				bad("cmd[" .. i .. "]", "must not be empty")
			end
		end
	end

	if type(spec.keys) == "table" then
		for i, item in ipairs(spec.keys) do
			if type(item) == "table" then
				local lhs = item.lhs or item[1]
				if type(lhs) ~= "string" or lhs == "" then
					bad("keys[" .. i .. "]", "must have a non-empty lhs (string)")
				end
				-- rhs is string|fun|false (plus vim.NIL from JSON null). Anything else would fail later inside
				-- nvim_replace_termcodes; reject it now.
				local rhs = item.rhs
				if rhs == nil then
					rhs = item[2]
				end
				local is_nil = rhs ~= nil and vim.NIL ~= nil and rhs == vim.NIL
				if rhs ~= nil and not is_nil and rhs ~= false and type(rhs) ~= "string" and type(rhs) ~= "function" then
					bad("keys[" .. i .. "].rhs", "must be a string, function, false, or vim.NIL")
				end
				if item.ft ~= nil then
					if type(item.ft) == "string" then
						if item.ft == "" then
							bad("keys[" .. i .. "].ft", "must not be empty")
						end
					elseif not is_string_array(item.ft) then
						bad("keys[" .. i .. "].ft", "must be a string or string[]")
					else
						for _, ft in ipairs(item.ft) do
							if ft == "" then
								bad("keys[" .. i .. "].ft", "must not contain empty filetypes")
							end
						end
					end
				end
				-- lazy.nvim does not validate mode contents: "" makes a multi-mode mapping and {} yields no handler while the
				-- plugin stays lazy. Match it instead of rejecting.
				if item.mode ~= nil and type(item.mode) ~= "string" and not is_string_array(item.mode) then
					bad("keys[" .. i .. "]", "mode must be a string or string[]")
				end
			elseif type(item) ~= "string" then
				bad("keys[" .. i .. "]", "must be a string or an entry table")
			elseif item == "" then
				bad("keys[" .. i .. "]", "must not be empty")
			end
		end
	end
end

---@param spec YapSpec
---@return boolean
local function has_dev_source(spec)
	return spec.dev == true
		or (type(spec.dev) == "string" and spec.dev ~= "")
		or (type(spec.dev_path) == "string" and spec.dev_path ~= "")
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
	if vim.fn == nil or type(vim.fn.isdirectory) ~= "function" then
		return true
	end
	return vim.fn.isdirectory(path) == 1
end

---@param spec YapSpec
---@param idx integer
---@param warned table<string, boolean>
---@param notify fun(id: string, detail: string)
---@param warn fun(message: string)
---@return vim.VersionRange|nil
local function validate_spec(spec, idx, warned, notify, warn)
	local src = spec[1] or spec.src
	if not src and not spec.dir and not spec.url then
		require("yap.internal.diag").spec_at(idx, "missing source — use [1], .src, .dir, or .url")
	end
	if src ~= nil and (type(src) ~= "string" or src == "") then
		require("yap.internal.diag").spec_at(idx, "[1]/src must be a non-empty string")
	end
	-- Probed by name instead of iterating SOURCE_FIELDS: this runs once per spec and the common case has none of
	-- them set, so the loop machinery would be paid for on every spec and used on none.
	if spec.dir ~= nil and (type(spec.dir) ~= "string" or spec.dir == "") then
		require("yap.internal.diag").spec_at(idx, "dir must be a non-empty string")
	end
	if spec.url ~= nil and (type(spec.url) ~= "string" or spec.url == "") then
		require("yap.internal.diag").spec_at(idx, "url must be a non-empty string")
	end
	if spec.name ~= nil and (type(spec.name) ~= "string" or spec.name == "") then
		require("yap.internal.diag").spec_at(idx, "name must be a non-empty string")
	end

	local spec_id = tostring(src or spec.dir or spec.url)

	-- One short call per check; the diagnostic module is required inline so it is parsed only when a message fires.
	local function err(msg)
		require("yap.internal.diag").spec(idx, spec_id, msg)
	end

	warn_unsupported(spec, idx, spec_id, warned, notify)

	if type(spec.keys) == "table" then
		local dropped = dropped_key_options(spec.keys)
		if dropped then
			notify(
				"yap-016",
				("spec [%d] (%s): keys option(s) %s are dropped"):format(idx, spec_id, table.concat(dropped, ", "))
			)
		end
	end

	if spec.dev == "" then
		warn(("spec [%d] (%s) has dev='' — ignored"):format(idx, spec_id))
	end
	if spec.dev ~= nil and type(spec.dev) ~= "boolean" and type(spec.dev) ~= "string" then
		err("dev must be a boolean or a path string")
	end
	-- dev_path = "" is truthy, so resolution would replace src with "";
	-- a non-string crashes expand_home.
	if spec.dev_path ~= nil and (type(spec.dev_path) ~= "string" or spec.dev_path == "") then
		err("dev_path must be a non-empty string")
	end
	if spec.silent ~= nil and type(spec.silent) ~= "boolean" then
		err("silent must be a boolean")
	end
	if spec.pin ~= nil and type(spec.pin) ~= "boolean" then
		err("pin must be a boolean")
	end

	if spec.init ~= nil and type(spec.init) ~= "function" then
		err("init must be a function")
	end
	if spec.config ~= nil and type(spec.config) ~= "function" and spec.config ~= true then
		-- The table form is lazy.nvim's removed opts alias, so name the
		-- replacements instead of giving the generic type error.
		if type(spec.config) == "table" then
			err(
				'config = { ... } (lazy.nvim\'s deprecated opts alias) is not supported — use main = "..." with opts = {...}, or config = function() ... end'
			)
		else
			err("config must be a function or true")
		end
	end
	if spec.opts ~= nil and type(spec.opts) ~= "table" and type(spec.opts) ~= "function" then
		err("opts must be a table or function")
	end
	if spec.main ~= nil and (type(spec.main) ~= "string" or spec.main == "") then
		err("main must be a non-empty string")
	end
	-- lazy.nvim accepts boolean or function for both cond and enabled; lazy and submodules are boolean-only.
	if spec.cond ~= nil and type(spec.cond) ~= "function" and type(spec.cond) ~= "boolean" then
		err("cond must be a function or boolean")
	end
	if spec.enabled ~= nil and type(spec.enabled) ~= "function" and type(spec.enabled) ~= "boolean" then
		err("enabled must be a function or boolean")
	end
	if spec.lazy ~= nil and type(spec.lazy) ~= "boolean" then
		err("lazy must be a boolean")
	end
	if spec.submodules ~= nil and type(spec.submodules) ~= "boolean" then
		err("submodules must be a boolean")
	end
	if spec.after ~= nil then
		if type(spec.after) ~= "table" or not is_dense_array(spec.after) then
			err("after must be an array of plugin ids")
		end
		for i, dep_id in ipairs(spec.after) do
			if type(dep_id) ~= "string" or dep_id == "" then
				err("after[" .. i .. "] must be a non-empty plugin id string")
			end
		end
	end
	local dependencies = spec.dependencies
	if dependencies ~= nil then
		if type(dependencies) ~= "string" and type(dependencies) ~= "table" then
			err("dependencies must be a string, name array, or spec array")
		elseif type(dependencies) == "table" then
			if not is_dense_array(dependencies) then
				err("dependencies must be a string, name array, or spec array")
			end
			for i, dep in ipairs(dependencies) do
				if type(dep) ~= "string" and type(dep) ~= "table" then
					err("dependencies[" .. i .. "] must be a string or spec table")
				end
			end
		end
	end
	local build = spec.build
	if build ~= nil and type(build) ~= "string" and type(build) ~= "function" and build ~= false then
		if type(build) == "table" then
			if not is_dense_array(build) then
				err("build must be a string, function, false, or a list of strings/functions")
			end
			for i, item in ipairs(build) do
				if type(item) ~= "string" and type(item) ~= "function" then
					err("build[" .. i .. "] must be a string or function")
				end
			end
		else
			err("build must be a string, function, false, or a list of strings/functions")
		end
	end
	local module = spec.module
	if module ~= nil and type(module) ~= "string" and type(module) ~= "table" and module ~= false then
		err("module must be a string, array, or false")
	end
	if module == "" then
		-- Would register an empty-string route: lazy forever, never loads.
		err("module must not be empty — use false or omit it")
	end
	if type(module) == "table" then
		if not is_dense_array(module) then
			err("module must be an array — map-shaped or sparse tables would silently drop entries")
		end
		if #module == 0 then
			err("module must not be an empty array — use false or omit it")
		end
		for i, mod in ipairs(module) do
			if type(mod) ~= "string" or mod == "" then
				err("module[" .. i .. "] must be a non-empty string")
			end
		end
	end
	if spec.priority ~= nil and type(spec.priority) ~= "number" then
		err("priority must be a number")
	end
	local version = spec.version
	if version ~= nil and version ~= false then
		if type(version) ~= "string" then
			err("version must be a string (semver range) or false")
		end
		-- lazy.nvim precedence is commit > tag > version > branch, so only parse a range that can win. The parse result
		-- stays out of the compiled entry: only the installer resolves versions, and git re-parses the range when it
		-- resolves a checkout. Parsing here is validation only, so a bad range is still a spec error at startup.
		-- semver is required lazily: most configs never use it. Local checkouts (`dir`, an active dev source) ignore
		-- version/refs, so their ranges are validated but never lowered.
		if spec.commit == nil and spec.tag == nil and spec.dir == nil and not has_dev_source(spec) then
			require("yap.internal.semver").to_semver_range(version, idx, spec_id)
		end
	end
	if spec.branch ~= nil and (type(spec.branch) ~= "string" or spec.branch == "") then
		err("branch must be a non-empty string")
	end
	if spec.tag ~= nil and (type(spec.tag) ~= "string" or spec.tag == "") then
		err("tag must be a non-empty string")
	end
	if spec.commit ~= nil and (type(spec.commit) ~= "string" or spec.commit == "") then
		err("commit must be a non-empty string")
	end

	validate_triggers(spec, idx, spec_id)
end

-- lazy.nvim's Util.is_list: keys exactly 1..n; empty tables count. This is what makes `{ { "foo/bar" } }` a nested spec
-- list rather than a spec with a table source.
local function is_list(t)
	local i = 0
	for _ in pairs(t) do
		i = i + 1
		if t[i] == nil then
			return false
		end
	end
	return true
end

--- Flatten lazy.nvim-shaped spec lists: a bare source string is `{ src }`, and lists may nest. Spec tables are kept by
--- reference. Mirrors lazy.nvim's Spec:normalize so a working config does not crash here.
---@param spec any
---@param out YapSpec[]
---@param label string
---@param seen? table<table, boolean> Lists on the current recursion stack (cycle guard)
local function flatten_spec(spec, out, label, seen)
	if type(spec) == "string" then
		table.insert(out, { spec })
		return
	end
	if type(spec) ~= "table" then
		error("compile: " .. label .. " must be a spec table or string", 0)
	end

	if is_list(spec) then
		seen = seen or {}
		if seen[spec] then
			error("compile: " .. label .. " contains a cyclic spec list", 0)
		end
		seen[spec] = true
		for i = 1, #spec do
			flatten_spec(spec[i], out, label .. "[" .. i .. "]", seen)
		end
		seen[spec] = nil
		return
	end
	-- Not a dense 1..n layout (e.g. { [1] = "foo", [3] = "bar" }): ipairs
	-- would silently drop the trailing entry.
	if #spec > 1 then
		error("compile: " .. label .. " must not be sparse", 0)
	end

	local numeric, string = false, false
	for k in pairs(spec) do
		if type(k) == "number" then
			-- A spec table's only numeric key is [1]; [0]/[2]+ would be ignored.
			if k ~= 1 then
				error("compile: " .. label .. " must not be sparse", 0)
			end
			numeric = true
		elseif type(k) == "string" then
			string = true
		end
	end
	if numeric and not string then
		error("compile: " .. label .. " must not be sparse", 0)
	end

	if spec[1] ~= nil or spec.src ~= nil or spec.dir ~= nil or spec.url ~= nil then
		table.insert(out, spec)
		return
	end

	error("compile: " .. label .. " must be a spec table or string", 0)
end

---@param specs YapSpec[]|string|YapSpec
---@param opts? { dev_root?: string, dev?: { path?: string, patterns?: string[], fallback?: boolean } }
---@return YapCompiled
local function compile(specs, opts)
	if specs == nil then
		error("compile: expected a non-empty array of specs", 0)
	end
	local flattened = {}
	flatten_spec(specs, flattened, "specs")
	if #flattened == 0 then
		error("compile: expected a non-empty array of specs", 0)
	end
	specs = flattened

	local dev_opts = opts and opts.dev
	if dev_opts ~= nil and type(dev_opts) ~= "table" then
		error("compile: opts.dev must be a table", 0)
	end
	if dev_opts and dev_opts.path ~= nil and (type(dev_opts.path) ~= "string" or dev_opts.path == "") then
		error("compile: opts.dev.path must be a non-empty string", 0)
	end
	if opts and opts.dev_root ~= nil and (type(opts.dev_root) ~= "string" or opts.dev_root == "") then
		error("compile: opts.dev_root must be a non-empty string", 0)
	end
	if dev_opts and dev_opts.fallback ~= nil and type(dev_opts.fallback) ~= "boolean" then
		error("compile: opts.dev.fallback must be a boolean", 0)
	end
	local dev_root = (dev_opts and dev_opts.path) or (opts and opts.dev_root) or "~/projects"
	local dev_fallback = dev_opts and dev_opts.fallback == true
	-- Plain substrings against the plugin URL (not Lua patterns), applied only when the spec does not set `dev`. Copy so
	-- later opts mutation cannot change a compile.
	local dev_patterns = {}
	if dev_opts and dev_opts.patterns ~= nil then
		if type(dev_opts.patterns) ~= "table" or not is_dense_array(dev_opts.patterns) then
			error("compile: opts.dev.patterns must be an array of strings", 0)
		end
		for i, pattern in ipairs(dev_opts.patterns) do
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
	for _, spec in ipairs(specs) do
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
		if base then
			local ok, resolved = pcall(resolve_src, raw_src, spec.dir, spec.url)
			if ok and resolved then
				cached_src[spec] = resolved
				if name then
					spec_srcs[resolved] = name
				end
			end
		end
	end

	local expanded = {}
	local expanded_names = {}
	local expanded_srcs = {}
	-- Diagnostics are data: compile never notifies. Known-difference messages are deduped per compile (issue #12); the
	-- shell flushes the list after compile returns.
	local diagnostics = {}
	-- `silent = true` suppresses this plugin's warnings (README). Set for
	-- the duration of each spec's validation/registration below; a silent
	-- spec must not consume a known-difference dedup slot either, or it
	-- would suppress a later non-silent spec's warning.
	local current_silent = false
	local function warn(message)
		if current_silent then
			return
		end
		diagnostics[#diagnostics + 1] = { message = message }
	end
	local kd_notified = {}
	local function notify_kd(id, detail, key)
		if current_silent then
			return
		end
		key = key or id
		if kd_notified[key] then
			return
		end
		kd_notified[key] = true
		diagnostics[#diagnostics + 1] = { id = id, detail = detail }
	end
	-- `after` names derived from deps live here, not on user specs: a spec table may be passed to lazy.nvim later.
	local dep_after = {}

	--- Expand one spec's dependencies recursively, deepest first, so `after` always points at a registered id. Top-level
	--- names are referenced, not re-registered (lazy.nvim's fragment merge is out of scope).
	---@param spec table
	---@param label string
	local function expand_dependencies(spec, label)
		-- lazy.nvim skips deps of a plugin disabled at compile time. Function-valued cond/enabled cannot be decided here,
		-- so expand and let the plan skip the parent.
		if spec.dependencies == nil or spec.enabled == false or spec.cond == false then
			return
		end
		-- Guard shapes before derive/expand: validate_spec runs later and a
		-- malformed value would crash with a raw index error here.
		if type(spec.dependencies) ~= "string" and type(spec.dependencies) ~= "table" then
			error(label .. ": dependencies must be a string, name array, or spec array", 0)
		end
		local deps = type(spec.dependencies) == "table" and spec.dependencies or { spec.dependencies }
		local dep_names = {}
		for i, dep in ipairs(deps) do
			if type(dep) ~= "string" and type(dep) ~= "table" then
				error(label .. ": dependencies[" .. i .. "] must be a string or spec table", 0)
			end
			local dep_spec = type(dep) == "string" and { dep } or dep
			-- Same derivation as the compile loop, so dir/url-only inline deps resolve to the id the registry will use.
			local dep_raw_src = dep_spec[1] or dep_spec.src
			local dep_base = dep_raw_src or dep_spec.dir or dep_spec.url
			local dep_name, dep_name_reason = spec_identity(dep_spec.name, dep_base or "")
			local dep_src
			if dep_base then
				local ok, resolved = pcall(resolve_src, dep_raw_src, dep_spec.dir, dep_spec.url)
				if ok then
					dep_src = resolved
				end
			end
			-- Prefer a top-level spec by name, then by resolved source (a renamed spec must not be re-registered under its
			-- repo name), then an already-expanded dep.
			local existing_top = (spec_names[dep_name] and dep_name) or (dep_src and spec_srcs[dep_src])
			local existing_expanded = (dep_src and expanded_srcs[dep_src]) or (expanded_names[dep_name] and dep_name)
			local target = existing_top or existing_expanded or dep_name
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
					expand_dependencies(dep_spec, ("dependency %q"):format(dep_name))
					expanded[#expanded + 1] = dep_spec
				end
			end
		end
		dep_after[spec] = dep_names
	end

	for idx, spec in ipairs(specs) do
		expand_dependencies(spec, "spec [" .. idx .. "]")
		expanded[#expanded + 1] = spec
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

	-- Deduped per field per compile: one message per field, so N specs sharing a field do not produce N diagnostics. The
	-- first offending spec is named in the message.
	local warned = {}

	for idx, spec in ipairs(expanded) do
		current_silent = spec.silent == true
		-- A silent spec gets a throwaway dedup table (see current_silent).
		validate_spec(spec, idx, current_silent and {} or warned, notify_kd, warn)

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

		-- build = false means "no build". Must not be `spec.build == false and nil or spec.build`: nil cannot flow through
		-- and/or, so that returns false again.
		local build = spec.build
		if build == false or (type(build) == "table" and #build == 0) then
			build = nil
		end

		-- opts without config, and config = true, desugar to require(main).setup(opts) at load. main is resolved at load
		-- time because the plugin is not installed during compile. The closure captures only pure values, so recompiles are
		-- deterministic.
		local config = spec.config
		if config == nil and spec.opts ~= nil then
			config = true
		end
		if config == true then
			local explicit_main = spec.main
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

		local norm_event = normalize_events(spec.event)
		local norm_ft = normalize_array(spec.ft)
		local norm_cmd = normalize_array(spec.cmd)
		local norm_keys = normalize_keys(spec.keys)
		local resolved_src = cached_src[spec] or resolve_src(src, dir, url)

		-- Module name(s) that trigger on require(). Explicit only: repo names
		-- do not reliably match module names (cmp-buffer ships cmp_buffer).
		local modname = spec.module

		-- Resolved once here. A non-nil dev_src also marks a local checkout, which changes version handling below.
		local dev_src
		local dev_from_root = false
		if spec.dev == true then
			dev_from_root = true
			dev_src = vim.fn.expand(dev_root .. "/" .. name)
		elseif type(spec.dev) == "string" and spec.dev ~= "" then
			-- Per-plugin dev directory: ~ expands, absolute/relative stay verbatim.
			dev_src = expand_home(spec.dev)
		elseif type(spec.dev_path) == "string" and spec.dev_path ~= "" then
			dev_src = expand_home(spec.dev_path)
		elseif
			dev_may_match
			and spec.dev == nil
			and dir == nil
			and not is_local_src(resolved_src)
			and matches_dev_pattern(dev_patterns, resolved_src)
		then
			-- A URL substring match acts like `dev = true` (`<dev_root>/<name>`) when the spec neither opts in nor out.
			-- selene: allow(if_same_then_else)
			dev_from_root = true
			dev_src = vim.fn.expand(dev_root .. "/" .. name)
		end
		-- `dev.fallback`: a missing root-derived clone falls back to the remote
		-- source. Explicit `dev = "<path>"` / `dev_path` are never probed.
		if dev_src and dev_from_root and dev_fallback and not is_directory(dev_src) then
			dev_src = nil
		end
		local final_src = dev_src or resolved_src

		-- `dir`, dev paths, and path-like `[1]` values are local checkouts: yap never installs or updates them. The plan
		-- loads them by exact runtimepath path. Everything else is managed by the installer.
		local is_local = dir ~= nil or dev_src ~= nil or is_local_src(final_src)
		local local_dir
		if is_local then
			-- Resolve once, here: the plan loads the exact path, and a later `:cd` must not retarget it. Absolute paths
			-- (the normal case) need no Vimscript call, which is measurable at 300 local specs.
			if final_src:byte(1) == 47 then
				local_dir = final_src:gsub("/+$", "")
			else
				local_dir = vim.fn.fnamemodify(vim.fn.expand(final_src), ":p"):gsub("[/\\]+$", "")
			end
		end

		-- `name_reason` comes from spec_identity: explicit names are validated there, derived ones by derive_name's
		-- fused scan. Re-walking the name here would repeat the byte pass for every spec.
		if name_reason then
			error(("spec [%d] (%s): name %q %s"):format(idx, tostring(base_src or name), tostring(name), name_reason), 0)
		end

		local version_spec
		if spec.commit == nil and spec.tag == nil and spec.version ~= nil and spec.version ~= false then
			version_spec = spec.version
		end

		local has_route = #norm_event > 0
			or #norm_ft > 0
			or #norm_cmd > 0
			or #norm_keys > 0
			or (modname ~= nil and modname ~= false)

		registry[name] = {
			id = name,
			src = final_src,
			dir = local_dir,
			local_plugin = is_local,
			init = spec.init,
			config = config,
			cond = spec.cond,
			enabled = enabled,
			after = after,
			silent = spec.silent == true,
			build = build,
			module = modname,
			main = spec.main,
			opts = spec.opts,
			priority = type(spec.priority) == "number" and spec.priority or 50,
			dev = spec.dev,
			dev_path = spec.dev_path,
			lazy = spec.lazy,
			has_route = has_route,
			version = version_spec,
			branch = spec.branch,
			tag = spec.tag,
			commit = spec.commit,
			pin = spec.pin == true,
			data = spec.data,
			pkg = (not is_local) and pkg or nil,
		}

		ids[#ids + 1] = name

		if is_local and build ~= nil then
			warn("plugin '" .. name .. "' is a local directory; build is not run by the installer")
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
			add_to_key_route(routes.keys, norm_keys, name, warn)
		end
		if modname then
			add_to_route(routes.modules, type(modname) == "table" and modname or { modname }, name)
		end
		current_silent = false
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
	-- native `packloadall` loads the entire eager tree without `:packadd!` at startup.
	local is_dep = {}
	for _, entry in pairs(registry) do
		for _, dep_id in ipairs(entry.after or {}) do
			is_dep[dep_id] = true
		end
	end
	local eager_queue = {}
	for id, entry in pairs(registry) do
		entry.is_dep = is_dep[id] == true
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
	CONSUMED_KEYS = CONSUMED_KEYS,
	UNSUPPORTED_FIELDS = UNSUPPORTED_FIELDS,
}
