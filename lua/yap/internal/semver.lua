-- lazy.nvim's `version` is a semver range, not a git ref. vim.version.range is lenient enough to misparse refs
-- ("abc123" -> 123.0.0), keep only the first comparator of a compound range, and ignore trailing junk, so the whole
-- string is validated here: an unrepresentable range fails at compile time instead of silently narrowing. Refs belong
-- in branch/tag/commit.
local function is_digit(b)
	return b ~= nil and b >= 48 and b <= 57
end

local function is_wildcard(b)
	return b == 42 or b == 120 or b == 88 -- * x X
end

local function is_ident_byte(b)
	return b ~= nil and ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 45)
end

-- Scan one version token after an optional comparator: partial versions,
-- x/X/* wildcards, prerelease, build metadata. false on trailing bytes.
local function is_version_token(s, i)
	local n = #s
	local b = s:byte(i)
	if b == 118 or b == 86 then -- v / V
		i = i + 1
	end

	local components = 0
	local wildcard = false
	while i <= n do
		b = s:byte(i)
		if is_digit(b) then
			if wildcard then
				return false -- no numeric component after a wildcard
			end
			repeat
				i = i + 1
			until not is_digit(s:byte(i))
			components = components + 1
		elseif is_wildcard(b) then
			wildcard = true
			i = i + 1
			components = components + 1
		else
			break
		end
		if s:byte(i) == 46 then -- "."
			i = i + 1
			if i > n then
				return false
			end
		else
			break
		end
	end
	if components == 0 or components > 3 then
		return false
	end

	-- vim.version.range would strip a prerelease/build along with the wildcard, so reject instead of guessing.
	if wildcard and (s:byte(i) == 45 or s:byte(i) == 43) then
		return false
	end

	local function scan_identifiers(j, stop_at_plus)
		local start = j
		while j <= n do
			local bb = s:byte(j)
			if is_ident_byte(bb) then
				j = j + 1
			elseif bb == 46 then -- "."
				if j == start or s:byte(j - 1) == 46 then
					return false
				end
				j = j + 1
				if not is_ident_byte(s:byte(j)) then
					return false
				end
			elseif bb == 43 and stop_at_plus then -- "+"
				break
			else
				return false
			end
		end
		if j == start then
			return false
		end
		return j
	end

	if s:byte(i) == 45 then -- "-" prerelease
		i = scan_identifiers(i + 1, true)
		if i == false then
			return false
		end
	end
	if s:byte(i) == 43 then -- "+" build
		i = scan_identifiers(i + 1, false)
		if i == false then
			return false
		end
	end
	return i > n
end

local function is_range_operand(s, allow_comparator)
	local i = 1
	if allow_comparator then
		local b = s:byte(i)
		if b == 62 or b == 60 then -- > <
			if s:byte(i + 1) == 61 then -- >= <=
				i = i + 2
			else
				i = i + 1
			end
		elseif b == 94 or b == 126 or b == 61 then -- ^ ~ =
			i = i + 1
		end
	end
	return is_version_token(s, i)
end

local function looks_like_semver_range(v)
	local n = #v
	if n == 0 then
		return true -- lazy.nvim and vim.version.range treat "" as "*"
	end
	if n == 1 and v:byte(1) == 42 then -- "*"
		return true
	end

	-- Only a single " - " hyphen-range separator may contain whitespace;
	-- this rejects compound ranges that vim.version.range would truncate.
	local hyphen = v:find(" - ", 1, true)
	if hyphen then
		if v:find(" - ", hyphen + 3, true) then
			return false
		end
		local a = v:sub(1, hyphen - 1)
		local b = v:sub(hyphen + 3)
		return a ~= "" and b ~= "" and is_range_operand(a, false) and is_range_operand(b, false)
	end
	for i = 1, n do
		local b = v:byte(i)
		if b == 32 or b == 9 or b == 10 or b == 13 then
			return false
		end
	end
	return is_range_operand(v, true)
end

--- Parse a string candidate strictly: valid full semver only (optional v/V prefix, prerelease/build identifiers),
--- rejecting partials, trailing junk, surrounding whitespace, and leading-zero numeric components. This matches
--- lazy.nvim's version parser and keeps `range:has("...")` from accepting e.g. "1.2.3junk" via Neovim's lenient parse.
---@param candidate string
---@return vim.Version?
local function parse_candidate_string(candidate)
	local s = candidate
	local b = s:byte(1)
	if b == 118 or b == 86 then -- v / V
		s = s:sub(2)
	end
	local major, minor, patch, suffix = s:match("^(%d+)%.(%d+)%.(%d+)(.*)$")
	if not major then
		return nil
	end
	local function valid_numeric(id)
		return id == "0" or not id:match("^0%d")
	end
	if not (valid_numeric(major) and valid_numeric(minor) and valid_numeric(patch)) then
		return nil
	end
	local function valid_identifiers(text, numeric_rules)
		if text == "" then
			return false
		end
		local start = 1
		while true do
			local dot = text:find(".", start, true)
			local id = dot and text:sub(start, dot - 1) or text:sub(start)
			if id == "" or not id:match("^[0-9A-Za-z-]+$") then
				return false
			end
			if numeric_rules and id:match("^%d+$") and not valid_numeric(id) then
				return false
			end
			if not dot then
				return true
			end
			start = dot + 1
		end
	end
	if suffix ~= "" then
		if suffix:byte(1) == 45 then -- "-"
			local pre, build = suffix:match("^%-([^+]*)(%+.*)$")
			if pre then
				if not valid_identifiers(pre, true) then
					return nil
				end
				if not valid_identifiers(build:sub(2), false) then
					return nil
				end
			else
				if not valid_identifiers(suffix:sub(2), true) then
					return nil
				end
			end
		elseif suffix:byte(1) == 43 then -- "+"
			if not valid_identifiers(suffix:sub(2), false) then
				return nil
			end
		else
			return nil
		end
	end
	local ok, parsed = pcall(vim.version.parse, s, { strict = true })
	if ok and parsed then
		return parsed
	end
	-- Older Neovim ignores the strict flag; the shape was validated above, so fall back to a plain parse.
	local ok2, parsed2 = pcall(vim.version.parse, s)
	return ok2 and parsed2 or nil
end

--- lazy.nvim's SemverRange:matches requires the candidate's prerelease to equal the lower bound's; vim.version.range
--- does not, so `>1.2.3` would otherwise include `1.2.4-alpha`. Wrap only `has`; the range check stays Neovim's.
--- Neovim 0.13 clears the prerelease tag on computed `^`/`~` upper bounds (e.g. `~1.2.3-alpha` has upper bound
--- `1.3.0`), while Neovim 0.12 retains it; normalize the upper bound here so supported Neovim versions agree.
---@param spec string
---@param range vim.VersionRange
---@return vim.VersionRange
local function with_lower_prerelease(spec, range)
	-- lazy/manage/semver.lua lowercases the whole bound before parsing (`spec:lower()`). vim.version.range keeps the
	-- prerelease case on newer Neovim (nightly), so normalize the parse here to keep parity independent of the version.
	local normalized_ok, normalized = pcall(vim.version.range, spec:lower())
	if normalized_ok and type(normalized) == "table" and type(normalized.has) == "function" then
		range = normalized
	end
	local lower = spec
	local hyphen = spec:find(" - ", 1, true)
	if hyphen then
		lower = spec:sub(1, hyphen - 1)
	end
	-- Neovim 0.12 keeps the prerelease on computed `^`/`~` upper bounds while 0.13 clears it; clear it here so range
	-- matching is consistent across supported Neovim versions.
	if lower:match("^[%^~]") and type(range.to) == "table" and range.to.prerelease ~= nil then
		pcall(function()
			range.to.prerelease = nil
		end)
	end
	-- lazy.nvim lowercases the whole bound (`spec:lower()` in lazy/manage/semver.lua), so its prerelease tag is
	-- case-insensitive: `1.2.3-RC.1` accepts `1.2.3-rc.1` and rejects the uppercase spelling. Keep parity.
	local version = lower:lower():match("^[%^=<>~]*(.*)$") or ""
	-- Strip wildcard core components (`1.2.x`, `1.*`) only from the numeric core: `.x` inside a prerelease/build is a
	-- literal identifier (`1.2.3-alpha.x` must match itself, not collapse to `1.2.3-alpha`).
	local core, rest = version:match("^([^-+]*)(.*)$")
	version = core:gsub("%.[%*x]", "") .. rest
	local ok, parsed = pcall(vim.version.parse, version)
	-- Neovim 0.12 strips `.x`/`.X` from prerelease identifiers while 0.13 preserves them. Restore the parsed
	-- prerelease identifiers on the range bounds so exact and comparator matching is consistent across versions.
	local function set_prerelease(target, prerelease)
		if type(target) == "table" and target.prerelease ~= prerelease then
			pcall(function()
				target.prerelease = prerelease
			end)
		end
	end
	if ok and parsed and parsed.prerelease ~= nil then
		if hyphen then
			set_prerelease(range.from, parsed.prerelease)
			local upper = spec:sub(hyphen + 3):lower()
			local ucore, urest = upper:match("^([^-+]*)(.*)$")
			local uok, uparsed = pcall(vim.version.parse, ucore:gsub("%.[%*x]", "") .. urest)
			if uok and uparsed and uparsed.prerelease ~= nil then
				set_prerelease(range.to, uparsed.prerelease)
			end
		else
			local op = lower:match("^[%^~<>=]*") or ""
			if op == ">" then
				set_prerelease(range.from, parsed.prerelease .. ".0")
			elseif op == "<=" then
				set_prerelease(range.to, parsed.prerelease .. ".0")
			elseif op == "<" then
				set_prerelease(range.to, parsed.prerelease)
			elseif op == ">=" then
				set_prerelease(range.from, parsed.prerelease)
			else -- exact, =, ^, ~
				set_prerelease(range.from, parsed.prerelease)
				if op == "" or op == "=" then
					set_prerelease(range.to, parsed.prerelease)
				end
			end
		end
	end
	local want = ok and parsed and parsed.prerelease or nil
	-- "<"/"<=" has no lower-bound prerelease (lower bound is 0.0.0), but a "<=" boundary
	-- prerelease candidate itself must still match, so allow nil or the operand's prerelease.
	local allow_nil = false
	if lower:byte(1) == 60 then -- "<"
		allow_nil = true
		if lower:byte(2) ~= 61 then -- strict "<": operand prerelease is the excluded bound, not an allowed tag
			want = nil
		end
	end

	local wrapper = { from = range.from, to = range.to }
	wrapper.has = function(_, candidate)
		local version_obj
		if type(candidate) == "string" then
			version_obj = parse_candidate_string(candidate)
			if not version_obj then
				return false
			end
		elseif type(candidate) == "table" then
			version_obj = candidate
		else
			return false
		end
		local candidate_prerelease = version_obj.prerelease or nil
		if candidate_prerelease ~= want and not (allow_nil and candidate_prerelease == nil) then
			return false
		end
		return range:has(version_obj)
	end
	return setmetatable(wrapper, {
		__index = range,
		__tostring = function()
			return tostring(range)
		end,
	})
end

---@param v string
---@param idx? integer
---@param spec_id? string
---@return vim.VersionRange
local function to_semver_range(v, idx, spec_id)
	local prefix = idx and ("spec [" .. idx .. "]" .. (spec_id and (" (" .. spec_id .. ")") or "") .. ": ") or ""
	if not looks_like_semver_range(v) then
		error(
			prefix
				.. ("version %q is not a supported semver range (single ranges only; multi-range/whitespace sets are rejected; git refs belong in branch/tag/commit)"):format(
					v
				),
			0
		)
	end
	local range_fn = vim.version and vim.version.range
	if type(range_fn) ~= "function" then
		error(prefix .. "vim.version.range is required to lower version ranges", 0)
	end
	local ok, range = pcall(range_fn, v)
	if not ok or range == nil then
		error(prefix .. ("version %q is not a valid semver range"):format(v), 0)
	end
	-- Non-Neovim test stub: keep the value opaque.
	if type(range) ~= "table" or type(range.has) ~= "function" then
		return range
	end
	return with_lower_prerelease(v, range)
end

return {
	to_semver_range = to_semver_range,
	parse_candidate_string = parse_candidate_string,
}
