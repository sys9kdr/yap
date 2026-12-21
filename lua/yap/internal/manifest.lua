--- Install-time package manifest. Written during sync/update/clean and read lazily at runtime only when a plugin
--- needs main-module resolution or after/plugin sourcing, avoiding runtime filesystem scans and globbing.
local M = {}

local uv = vim.uv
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
	return {
		kind = kind,
		main = main or false,
		has_after_dir = has_after_dir,
		after_files = after_files,
	}
end

--- Scan `pack_dir/{start,opt}` and return a fresh manifest table. Only inspects installed packages.
---@param pack_dir string
---@param broken? table<string, string>
---@return table
function M.build(pack_dir, broken)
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
				if not name:find(".yap-tmp-", 1, true) and not name:find(".yap-old-", 1, true) then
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

--- Read a small metadata file without a stat: one bounded read covers it, and only a file that filled the first
--- chunk pays for an `fstat` + full re-read. Saves one syscall per read on the normal path.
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
	return decoded
end

---@param pack_dir string
---@param manifest table
function M.write(pack_dir, manifest)
	local path = M.path(pack_dir)
	local tmp = path .. ".tmp-" .. tostring(uv.os_getpid())
	-- Best-effort like the open/rename below: a manifest that cannot be written must not fail the
	-- sync/update/clean that already completed; runtime falls back to filesystem scans.
	local ok_mkdir, data = pcall(function()
		vim.fn.mkdir(pack_dir, "p")
		return vim.json.encode(manifest, { sort_keys = true }) .. "\n"
	end)
	if not ok_mkdir then
		return
	end
	local fd = uv.fs_open(tmp, "w", 438)
	if not fd then
		return
	end
	local ok = pcall(function()
		assert(uv.fs_write(fd, data) == #data, "short write")
	end)
	uv.fs_close(fd)
	if ok then
		local renamed = uv.fs_rename(tmp, path)
		if not renamed then
			uv.fs_unlink(tmp)
		end
	else
		uv.fs_unlink(tmp)
	end
end

---@param pack_dir string
---@param broken? table<string, string>
---@return table
function M.rebuild(pack_dir, broken)
	local manifest = M.build(pack_dir, broken)
	M.write(pack_dir, manifest)
	return manifest
end

return M
