-- A buffer number follows :file and :saveas. Its signs still belong to the
-- original path until we can establish what happened to the files on disk.
local Store = require("persistent-breakpoints.store")
local M = {}

---@class PBTracked
---@field path string
---@field pending table<integer,PBBreakpoint> Unplaced records by saved line.
---@field file? table|false Original file identity, false for a new buffer.
---@field vacant? string A destination seen before it was created.
---@field written? string A successful write to that new destination.

local function identity(path)
	local stat, _, code = vim.uv.fs_lstat(path)
	if code == "ENOENT" then
		return false
	end
	if stat and stat.type == "file" and stat.ino ~= 0 then
		return { dev = stat.dev, ino = stat.ino, birthtime = stat.birthtime }
	end
	-- An inaccessible path or symlink is not evidence of a move.
	return nil
end

function M.track(project, buf, name, pending)
	project.tracked[buf] = { path = name, file = identity(name), pending = pending or {} }
end

-- A missing destination can still have saved records under a symlinked
-- directory. Resolve the parent in that case, keeping stored keys literal.
local function resolved(path)
	return vim.uv.fs_realpath(path) or vim.fs.joinpath(Store.identity(vim.fs.dirname(path)), vim.fs.basename(path))
end

local function claimed(project, buf, name)
	local target = resolved(name)
	for path in pairs(project.data) do
		if resolved(path) == target then
			return true
		end
	end
	for other, entry in pairs(project.tracked) do
		if other ~= buf and entry.path ~= "" and (entry.path == name or resolved(entry.path) == target) then
			return true
		end
	end
	return false
end

local function transfer(entry, name)
	local source, dest = identity(entry.path), identity(name)
	if source == false then
		if entry.file and vim.deep_equal(entry.file, dest) then
			return "move"
		end
		if entry.file == false and (dest == false or entry.written == name) then
			return "move"
		end
	end
	if entry.written == name and dest then
		return "copy"
	end
end

-- Only a confirmed move may retire the old key. A new copy gets independent
-- records. Never merge lines from unrelated files, even if they are disjoint.
function M.action(project, buf, name, warn)
	local entry = project.tracked[buf]
	if not entry then
		-- A suppressed BufReadPost leaves no pending queue. Adopting the
		-- live signs alone would discard every unplaced record in this file.
		if project.data[name] and #project.data[name] > 0 then
			warn(
				"Saved breakpoints pending for "
					.. name
					.. ". Run :lua require('persistent-breakpoints.api').load_breakpoints() before editing or saving"
			)
			return nil
		end
		return "keep"
	end
	if entry.path == name then
		return "keep"
	end
	-- Only a plausible transfer needs a realpath check against every saved file.
	local action = not project.data[name] and transfer(entry, name)
	if action and not claimed(project, buf, name) then
		return action
	end
	warn(
		(
			"Cannot transfer breakpoints from %s to %s. Saved records kept. "
			.. "Restore the original name with :file or use :saveas with a new path, then review :PBList"
		):format(entry.path ~= "" and entry.path or "[unnamed]", name)
	)
	return nil
end

-- :saveas announces the new name before writing. Neither a bare :file nor
-- a forced write over an existing destination proves that this is a copy.
function M.renamed(entry, name)
	entry.written = nil
	entry.vacant = name ~= entry.path and identity(name) == false and name or nil
end

function M.writing(entry, name)
	-- Another file may have appeared between :file and :write!.
	if entry.vacant == name and identity(name) ~= false then
		entry.vacant = nil
	end
end

function M.written(entry, name)
	if entry.path == name then
		-- A regular write can replace the inode used to recognize a later move.
		entry.file = identity(name)
	elseif entry.vacant == name then
		entry.written = name
	end
end

return M
