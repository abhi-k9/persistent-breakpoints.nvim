-- Bounded JSON storage with validation, optimistic concurrency and atomic replace.
local Records = require("persistent-breakpoints.records")
local Files = require("persistent-breakpoints.files")
local Profiles = require("persistent-breakpoints.profiles")
local M = { export = Files.export }

-- Keep raw I/O and JSON diagnostics out of automatic notifications. They
-- can contain full filenames and fragments of user-supplied expressions.
local function write_problem(err)
	if err:find("another editor", 1, true) then
		return "Project changed in another editor"
	end
	if err:find("4 MiB", 1, true) then
		return "Snapshot exceeds 4 MiB"
	end
	return "Cannot save breakpoints. Check the store, permissions and project lock"
end

---@class PBStore
---@field root string
---@field cwd string Original spelling, also used for legacy lookup.
---@field path string Selected snapshot path.
---@field index? PBIndex Last successfully loaded or published metadata.
---@field inspect fun(id:string): PBSnapshot?, string?
---@field verify fun(): boolean, string?
---@field change fun(plan:table,data:PBSnapshot,stage?:fun(data:PBSnapshot)): boolean, string?
---@field peek fun(): PBSnapshot?, string?
---@field load fun(stage?:fun(data:PBSnapshot)): PBSnapshot?, string?
---@field save fun(data: PBSnapshot, before_publish?:fun()): boolean, string?
---@field export fun(path: string, data: PBSnapshot)

function M.identity(cwd)
	-- Resolve aliases for existing projects while preserving literal names
	-- such as "$PROJECT" when normalizing the path.
	return vim.fs.normalize(vim.uv.fs_realpath(cwd) or cwd, { expand_env = false })
end

---@return PBStore
function M.new(directory, cwd)
	local root = M.identity(cwd)
	assert(Records.absolute(root), "project root must be absolute")
	local legacy = cwd:gsub(vim.fn.has("win32") == 1 and "[:/\\]" or "/", "_")
	local legacy_path = directory .. "/" .. legacy .. ".json"
	-- Hash the full root because replacing separators with underscores can
	-- give distinct projects the same legacy filename.
	local base = directory .. "/v1-" .. vim.fn.sha256(root) .. ".json"
	local index_path = base .. ".profiles.json"
	local lock = base .. ".lock"
	local self = { root = root, cwd = cwd, path = base }
	-- Compare the exact bytes. Clean editors must also detect a change to
	-- the selection, including the very first opt-in from another editor.
	local index_raw, baseline, legacy_baseline

	local function path(id)
		return id == "default" and base or base .. ".profile-" .. id .. ".json"
	end

	function self.export(path, data)
		-- Exclusive creation alone cannot protect a missing store or lock.
		local parent = vim.fs.dirname(vim.fn.fnamemodify(path, ":p"))
		if M.identity(parent) == M.identity(directory) then
			local name = vim.fs.basename(path):lower()
			assert(
				name ~= vim.fs.basename(legacy_path):lower() and not name:match("^v1%-%x+%.json"),
				"reserved breakpoint filename. Export to a separate backup file"
			)
		end
		M.export(path, data)
	end

	local function encode(id, data)
		return vim.json.encode({
			version = 1,
			root = root,
			profile = id ~= "default" and id or nil,
			breakpoints = Records.validate(data),
		})
	end

	local function read_member(id, required)
		local raw = Files.read(path(id))
		if raw then
			local envelope = vim.json.decode(raw)
			local expected = id ~= "default" and id or nil
			assert(
				type(envelope) == "table"
					and envelope.version == 1
					and envelope.root == root
					and envelope.profile == expected,
				"unknown schema or project/profile identity"
			)
			return Records.validate(envelope.breakpoints), raw
		end
		assert(not required and id == "default", "missing profile snapshot")
		-- Only installations without an index can import legacy data.
		local old = Files.read(legacy_path, true)
		return old and Records.validate(vim.json.decode(old)) or {}, nil, old
	end

	-- Peek always compares the editor's own collection, even if another
	-- editor has selected a different profile since the last load.
	function self.peek()
		local ok, data = pcall(function()
			assert(self.index, "repair the store and reload before comparing")
			Files.check_directory(directory)
			return read_member(self.index.active, index_raw ~= nil)
		end)
		if not ok then
			return nil, tostring(data)
		end
		return data
	end

	function self.load(stage)
		local ok, data = pcall(function()
			local exists = Files.check_directory(directory)
			local raw = exists and Files.read(index_path) or nil
			assert(not index_raw or raw, "missing profile index. Restore the project backup before reloading")
			local index = Profiles.decode(raw, root)
			local map, bytes, old = {}, nil, nil
			if exists then
				map, bytes, old = read_member(index.active, raw ~= nil)
			end
			-- An explicit reload can adopt another editor's selection. Keep
			-- the old baseline until DAP also accepts the new snapshot.
			if stage then
				stage(map)
			end
			self.index, index_raw, self.path = index, raw, path(index.active)
			baseline, legacy_baseline = bytes, old
			return map
		end)
		if not ok then
			return nil, tostring(data)
		end
		return data
	end

	local function check_index()
		assert(self.index, "store could not be loaded; repair it before saving")
		assert(
			Files.read(index_path) == index_raw,
			"profiles changed in another editor. Export with :PBExport <file> before reloading"
		)
	end

	local function check_baseline()
		check_index()
		assert(
			Files.read(self.path) == baseline,
			"store changed in another editor. Export with :PBExport <file> before quitting"
		)
		if baseline == nil then
			assert(
				Files.read(legacy_path, true) == legacy_baseline,
				"legacy store changed during migration. Export with :PBExport <file> before quitting"
			)
		end
	end

	function self.verify()
		return pcall(function()
			Files.check_directory(directory)
			check_baseline()
		end)
	end

	function self.inspect(id)
		local ok, data = pcall(function()
			Files.check_directory(directory)
			check_index()
			assert(self.index.names[id], "unknown profile")
			return read_member(id, index_raw ~= nil)
		end)
		if not ok then
			return nil, tostring(data)
		end
		return data
	end

	function self.save(data, before_publish)
		if not self.index then
			return false, "Repair the project store and reload before saving"
		end
		local ok, err = pcall(function()
			local encoded = encode(self.index.active, data)
			Files.with_lock(directory, lock, function(owns_lock)
				check_baseline()
				Files.replace(self.path, encoded, owns_lock, before_publish)
				baseline, legacy_baseline = encoded, nil
			end)
		end)
		if not ok then
			return false, write_problem(tostring(err))
		end
		return true
	end

	-- A failed first opt-in must leave a legacy-only installation intact.
	-- Record each file only after its rename succeeds. While still holding
	-- the lock, remove just our unpublished bytes, never an existing file.
	local function create_members(plan, data, created, owns_lock)
		local function create(id, map)
			local filename = path(id)
			assert(not Files.read(filename), "profile ID already exists")
			local bytes = encode(id, map)
			Files.replace(filename, bytes, owns_lock)
			created[filename] = bytes
		end
		create(plan.created, plan.copy and data or {})
		if not baseline then
			-- In a published index even an empty Default must exist, so
			-- a lost snapshot is distinguishable from an empty collection.
			create("default", data)
		end
	end

	-- The index rename is the only publication point. New files are durable
	-- before they become reachable. Deletion retires the reference first.
	function self.change(plan, data, stage)
		local index = plan.index
		local warning
		local ok, err = pcall(Files.with_lock, directory, lock, function(owns_lock)
			check_baseline()
			local encoded = vim.json.encode(index)
			local target, bytes
			if index.active ~= self.index.active then
				target, bytes = read_member(index.active, true)
			elseif plan.deleted then
				read_member(plan.deleted, true)
			end
			local created = {}
			local published, reason = pcall(Files.replace, index_path, encoded, owns_lock, function()
				if target then
					stage(target)
				elseif plan.created then
					create_members(plan, data, created, owns_lock)
				end
			end)
			if not published then
				for filename, content in pairs(created) do
					local readable, current = pcall(Files.read, filename)
					if readable and current == content and owns_lock() then
						vim.uv.fs_unlink(filename)
					end
				end
				error(reason, 0)
			end

			self.index, index_raw = index, encoded
			if created[base] then
				baseline, legacy_baseline = created[base], nil
			end
			if target then
				self.path, baseline, legacy_baseline = path(index.active), bytes, nil
			elseif plan.deleted and (not owns_lock() or not vim.uv.fs_unlink(path(plan.deleted))) then
				warning = "Profile removed from index. Unreferenced snapshot remains in private storage"
			end
		end)
		if not ok then
			return false, tostring(err)
		end
		return true, warning
	end
	return self
end

return M
