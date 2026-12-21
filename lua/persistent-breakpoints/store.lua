-- Bounded JSON storage with validation, optimistic concurrency and atomic replace.
local Records = require("persistent-breakpoints.records")
local Files = require("persistent-breakpoints.files")
local M = { export = Files.export }

---@class PBStore
---@field root string
---@field cwd string Original spelling, also used for legacy lookup.
---@field path string
---@field peek fun(): PBSnapshot?, string?, string?, string?
---@field load fun(): PBSnapshot?, string?
---@field save fun(data: PBSnapshot): boolean, string?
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
	local self = { root = root, cwd = cwd, path = directory .. "/v1-" .. vim.fn.sha256(root) .. ".json" }
	-- Remember the exact bytes from load or the last verified save. A missing
	-- versioned store also needs a legacy baseline until migration completes.
	local baseline, legacy_baseline, loaded = nil, nil, false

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

	local function read_current()
		if not Files.check_directory(directory) then
			return {}
		end
		local raw = Files.read(self.path)
		if raw then
			local envelope = vim.json.decode(raw)
			assert(
				type(envelope) == "table" and envelope.version == 1 and envelope.root == root,
				"unknown schema or project identity"
			)
			return Records.validate(envelope.breakpoints), raw
		end
		-- Legacy names are inherently ambiguous. Never modify/delete that source.
		local old = Files.read(legacy_path, true)
		return old and Records.validate(vim.json.decode(old)) or {}, nil, old
	end

	-- Conflict previews need fresh disk data without accepting it as our baseline.
	function self.peek()
		local ok, data, raw, old = pcall(read_current)
		if not ok then
			return nil, tostring(data)
		end
		return data, nil, raw, old
	end

	-- A failed first load blocks writes. A failed reload keeps the previous
	-- baseline so an unchanged file can be saved after a transient read error.
	function self.load()
		local data, err, raw, old = self.peek()
		if data then
			baseline, legacy_baseline, loaded = raw, old, true
		end
		return data, err
	end

	local function check_baseline()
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

	function self.save(data)
		if not loaded then
			return false, "store could not be loaded; repair it before saving"
		end
		local ok, err = pcall(function()
			local encoded = vim.json.encode({ version = 1, root = root, breakpoints = Records.validate(data) })
			Files.with_lock(directory, self.path .. ".lock", function()
				check_baseline()
				Files.replace(self.path, encoded)
				baseline, legacy_baseline = encoded, nil
			end)
		end)
		return ok, not ok and tostring(err) or nil
	end
	return self
end

return M
