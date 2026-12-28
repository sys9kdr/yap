--- Install-time package manifest. Written during sync/update/clean and read lazily at runtime only when a plugin
--- needs main-module resolution or after/plugin sourcing, avoiding runtime filesystem scans and globbing.
local uv = vim.uv

local M = {}
local MANIFEST_NAME = ".yap-manifest.json"
local MANIFEST_VERSION = 1

---@param pack_dir string
---@return string
function M.path(pack_dir)
	return pack_dir .. "/" .. MANIFEST_NAME
end

---@param dir string
---@return boolean
local function has_dir(dir)
	local st = uv.fs_stat(dir)
	return st ~= nil and st.type == "directory"
end

---@param value any
---@return boolean
local function has_control(value)
	if type(value) ~= "string" then
		return true
	end
	for i = 1, #value do
		local b = value:byte(i)
		if b < 32 or b == 127 then
			return true
		end
	end
	return false
end

--- Module names are dotted Lua module identifiers without empty/dot-dot path segments. Used both to filter inspected
--- files and to validate untrusted manifest JSON at runtime.
---@param value any
---@return boolean
local function safe_module(value)
	if type(value) ~= "string" or value == "" or has_control(value) then
		return false
	end
	if value:find("/", 1, true) or value:find("\\", 1, true) then
		return false
	end
	for segment in (value .. "."):gmatch("([^.]*)%.") do
		if segment == "" or segment == "." or segment == ".." then
			return false
		end
	end
	return true
end

--- Colorscheme names are safe relative paths (usually a plain basename) without extension.
---@param value any
---@return boolean
local function safe_color(value)
	if type(value) ~= "string" or value == "" or has_control(value) then
		return false
	end
	if value:sub(1, 1) == "/" or value:find("\\", 1, true) or value:match("^%a:") then
		return false
	end
	if value:sub(-1) == "/" or value:find("//", 1, true) then
		return false
	end
	for segment in (value .. "/"):gmatch("([^/]*)/") do
		if segment == "" or segment == "." or segment == ".." then
			return false
		end
	end
	return true
end

---@param dir string
---@param prefix string
---@param out string[]
local function collect_scripts(dir, prefix, out)
	local handle = uv.fs_scandir(dir)
	if not handle then
		return
	end
	local subdirs = {}
	while true do
		local name, t = uv.fs_scandir_next(handle)
		if not name then
			break
		end
		local full = dir .. "/" .. name
		if t == nil then
			local st = uv.fs_stat(full)
			t = st and st.type or nil
		end
		if t == "directory" then
			subdirs[#subdirs + 1] = { name = name, full = full }
		elseif t == "file" or t == "link" then
			local ext4 = name:sub(-4)
			if ext4 == ".lua" or ext4 == ".vim" then
				out[#out + 1] = prefix .. "/" .. name
			end
		end
	end
	for i = 1, #subdirs do
		local sub = subdirs[i]
		collect_scripts(sub.full, prefix .. "/" .. sub.name, out)
	end
end

---@param dir string
---@param prefix string
---@param out table<string, boolean>
local function collect_modules(dir, prefix, out)
	local handle = uv.fs_scandir(dir)
	if not handle then
		return
	end
	local subdirs = {}
	while true do
		local name, t = uv.fs_scandir_next(handle)
		if not name then
			break
		end
		local full = dir .. "/" .. name
		if t == nil then
			local st = uv.fs_stat(full)
			t = st and st.type or nil
		end
		if t == "directory" then
			subdirs[#subdirs + 1] = { name = name, full = full }
		elseif t == "file" or t == "link" then
			local ext
			if name:sub(-4) == ".lua" then
				ext = ".lua"
			elseif name:sub(-4) == ".dll" then
				ext = ".dll"
			elseif name:sub(-3) == ".so" then
				ext = ".so"
			end
			if ext then
				local stem = name:sub(1, #name - #ext)
				local rel
				if stem == "init" then
					rel = prefix ~= "" and prefix or "init"
				else
					rel = prefix ~= "" and (prefix .. "/" .. stem) or stem
				end
				local modname = rel:gsub("/", ".")
				if safe_module(modname) then
					out[modname] = true
				end
			end
		end
	end
	for i = 1, #subdirs do
		local sub = subdirs[i]
		local next_prefix = prefix ~= "" and (prefix .. "/" .. sub.name) or sub.name
		collect_modules(sub.full, next_prefix, out)
	end
end

---@param dir string
---@param prefix string
---@param out table<string, boolean>
local function collect_colors(dir, prefix, out)
	local handle = uv.fs_scandir(dir)
	if not handle then
		return
	end
	local subdirs = {}
	while true do
		local name, t = uv.fs_scandir_next(handle)
		if not name then
			break
		end
		local full = dir .. "/" .. name
		if t == nil then
			local st = uv.fs_stat(full)
			t = st and st.type or nil
		end
		if t == "directory" then
			subdirs[#subdirs + 1] = { name = name, full = full }
		elseif t == "file" or t == "link" then
			if name:sub(-4) == ".lua" or name:sub(-4) == ".vim" then
				local stem = name:sub(1, -5)
				local rel = prefix ~= "" and (prefix .. "/" .. stem) or stem
				if safe_color(rel) then
					out[rel] = true
				end
			end
		end
	end
	for i = 1, #subdirs do
		local sub = subdirs[i]
		local next_prefix = prefix ~= "" and (prefix .. "/" .. sub.name) or sub.name
		collect_colors(sub.full, next_prefix, out)
	end
end

---@param set table<string, boolean>
---@return string[]
local function sorted_keys(set)
	local list = {}
	for name in pairs(set) do
		list[#list + 1] = name
	end
	table.sort(list)
	return list
end

--- Inspect a single installed package directory and return its precomputed runtime metadata.
---@param id string
---@param dir string
---@param kind "start"|"opt"
---@return table
function M.inspect(id, dir, kind)
	local main = require("yap.internal.mainmod").get_main(dir, id)
	local after_dir = dir .. "/after"
	local has_after_dir = has_dir(after_dir)
	local after_files
	if has_after_dir then
		local after_plugin = after_dir .. "/plugin"
		if has_dir(after_plugin) then
			local collected = {}
			collect_scripts(after_plugin, "after/plugin", collected)
			if #collected > 0 then
				table.sort(collected)
				after_files = collected
			end
		end
	end
	local modules = {}
	collect_modules(dir .. "/lua", "", modules)
	local colors = {}
	collect_colors(dir .. "/colors", "", colors)
	return {
		kind = kind,
		main = main or false,
		has_after_dir = has_after_dir,
		after_files = after_files,
		modules = sorted_keys(modules),
		colors = sorted_keys(colors),
	}
end

--- Scan `pack_dir/{start,opt}` and return a fresh manifest table. Only inspects installed packages.
---@param pack_dir string
---@param broken? table<string, string>
---@return table
function M.build(pack_dir, broken)
	local atomic = require("yap.internal.atomic")
	local plugins = {}
	for _, kind in ipairs({ "start", "opt" }) do
		local root = pack_dir .. "/" .. kind
		local handle = uv.fs_scandir(root)
		if handle then
			while true do
				local name, t = uv.fs_scandir_next(handle)
				if not name then
					break
				end
				if not atomic.parse_temp_name(name) then
					local full = root .. "/" .. name
					if t == nil then
						local st = uv.fs_stat(full)
						t = st and st.type or nil
					end
					if t == "directory" or t == "link" then
						local meta = M.inspect(name, full, kind)
						if broken and broken[name] then
							meta.broken = broken[name]
						end
						plugins[name] = meta
					end
				end
			end
		end
	end
	return { version = MANIFEST_VERSION, plugins = plugins }
end

---@param value any
---@return boolean
local function is_dense_array(value)
	if type(value) ~= "table" then
		return false
	end
	if vim.islist and not vim.islist(value) then
		return false
	end
	local n = #value
	local count = 0
	for key in pairs(value) do
		if type(key) ~= "number" or key < 1 or key > n or key % 1 ~= 0 then
			return false
		end
		count = count + 1
	end
	return count == n
end

---@param value any
---@return boolean
local function safe_main(value)
	if type(value) ~= "string" or value == "" or has_control(value) then
		return false
	end
	if value == "." or value == ".." or value:find("%.%.") or value:find("[/\\]") or value:match("^%a:") then
		return false
	end
	return true
end

---@param value any
---@return boolean
local function safe_after_file(value)
	if type(value) ~= "string" or value == "" or has_control(value) then
		return false
	end
	if value:sub(1, 1) == "/" or value:find("\\", 1, true) or value:match("^%a:") then
		return false
	end
	local prefix = "after/plugin/"
	if value:sub(1, #prefix) ~= prefix then
		return false
	end
	local rest = value:sub(#prefix + 1)
	if rest == "" or rest:find("//", 1, true) or rest:sub(-1) == "/" then
		return false
	end
	for segment in (rest .. "/"):gmatch("([^/]*)/") do
		if segment == "" or segment == "." or segment == ".." then
			return false
		end
	end
	return true
end

---@param fd integer
---@return string?
local function read_all(fd)
	local chunk = 4096
	local raw = uv.fs_read(fd, chunk, 0)
	if raw and #raw == chunk then
		local stat = uv.fs_fstat(fd)
		if stat and stat.size > chunk then
			raw = uv.fs_read(fd, stat.size, 0)
		end
	end
	return raw
end

---@param pack_dir string
---@return table?
function M.read(pack_dir)
	local fd = uv.fs_open(M.path(pack_dir), "r", 438)
	if not fd then
		return nil
	end
	local raw = read_all(fd)
	uv.fs_close(fd)
	if not raw or raw == "" then
		return nil
	end
	local ok, decoded = pcall(vim.json.decode, raw)
	if not ok or type(decoded) ~= "table" or decoded.version ~= MANIFEST_VERSION or type(decoded.plugins) ~= "table" then
		return nil
	end
	for _, entry in pairs(decoded.plugins) do
		if type(entry) ~= "table" then
			return nil
		end
		if entry.kind ~= "start" and entry.kind ~= "opt" then
			return nil
		end
		if entry.main ~= nil and entry.main ~= false and not safe_main(entry.main) then
			return nil
		end
		if type(entry.has_after_dir) ~= "boolean" then
			return nil
		end
		if entry.after_files ~= nil then
			if not is_dense_array(entry.after_files) then
				return nil
			end
			for i = 1, #entry.after_files do
				if not safe_after_file(entry.after_files[i]) then
					return nil
				end
			end
		end
		if entry.modules ~= nil then
			if not is_dense_array(entry.modules) then
				return nil
			end
			for i = 1, #entry.modules do
				if not safe_module(entry.modules[i]) then
					return nil
				end
			end
		end
		if entry.colors ~= nil then
			if not is_dense_array(entry.colors) then
				return nil
			end
			for i = 1, #entry.colors do
				if not safe_color(entry.colors[i]) then
					return nil
				end
			end
		end
		if entry.broken ~= nil and type(entry.broken) ~= "string" then
			return nil
		end
	end
	return decoded
end

---@param pack_dir string
---@param manifest table
---@return boolean ok
---@return string? err
function M.write(pack_dir, manifest)
	local data = vim.json.encode(manifest, { sort_keys = true }) .. "\n"
	return require("yap.internal.atomic").write(M.path(pack_dir), data)
end

--- Rebuild and persist the manifest. The manifest is derived from the directory scan, so concurrent rebuilds are
--- last-writer-wins rather than merged; lockfile writes use an optimistic compare to avoid lost plugin updates.
---@param pack_dir string
---@param broken? table<string, string>
---@return table
function M.rebuild(pack_dir, broken)
	local manifest = M.build(pack_dir, broken)
	local ok, err = M.write(pack_dir, manifest)
	if not ok then
		error(("could not write manifest %s: %s"):format(M.path(pack_dir), tostring(err)), 0)
	end
	return manifest
end

return M
