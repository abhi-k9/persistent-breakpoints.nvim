-- Profile policy is independent of DAP and file I/O. Names are display data.
-- Only validated IDs may be used to construct a store path.
local M = {}

---@class PBIndex
---@field version integer
---@field root string
---@field names table<string,string> Stable ID to display name.
---@field active string
---@field previous? string
---@field revision? string Distinguish even a switch away and back.

---@return PBIndex
function M.initial(root)
	return { version = 1, root = root, names = { default = "Default" }, active = "default" }
end

local function valid_id(id)
	return type(id) == "string" and #id == 32 and id:match("^[0-9a-f]+$") ~= nil
end

local function unique_id()
	local bytes = vim.uv.random(16)
	if not bytes then
		return nil
	end
	return (bytes:gsub(".", function(c)
		return ("%02x"):format(c:byte())
	end))
end

-- Use one portable naming policy on every filesystem. Reject control bytes
-- before passing a possibly binary string to Vim's UTF-8 functions.
local function valid_name(name)
	if
		type(name) ~= "string"
		or #name == 0
		or #name > 128
		or name:find('[%c<>:"/\\|?*]')
		or name:find("^%s")
		or name:find("[%s.]$")
	then
		return false
	end
	-- Windows also treats superscript 1, 2 and 3 as device numbers.
	local stem = vim.trim(name:match("^[^.]*")):lower():gsub("¹", "1"):gsub("²", "2"):gsub("³", "3")
	if
		stem == "con"
		or stem == "nul"
		or stem == "aux"
		or stem == "prn"
		or stem:match("^com%d$")
		or stem:match("^lpt%d$")
	then
		return false
	end
	local chars = vim.fn.str2list(name, true)
	for _, code in ipairs(chars) do
		-- Vim can round-trip surrogates and values outside Unicode.
		if (code >= 128 and code <= 159) or (code >= 0xD800 and code <= 0xDFFF) or code > 0x10FFFF then
			return false
		end
	end
	return vim.fn.list2str(chars, true) == name
end

-- Validate the complete index before resolving a single ID. Never infer a
-- different selection from a broken active/previous pointer.
function M.decode(raw, root)
	if not raw then
		return M.initial(root)
	end
	local index = vim.json.decode(raw)
	assert(
		type(index) == "table" and index.version == 1 and index.root == root and valid_id(index.revision),
		"invalid profile index"
	)
	local names = index.names
	assert(type(names) == "table" and names.default == "Default" and names[index.active], "invalid active profile")
	assert(
		index.previous == nil or (names[index.previous] and index.previous ~= index.active),
		"invalid previous profile"
	)
	local seen = {}
	for id, name in pairs(names) do
		assert((id == "default" or valid_id(id)) and valid_name(name), "invalid profile record")
		local key = vim.fn.tolower(name)
		assert(not seen[key], "duplicate profile")
		seen[key] = true
	end
	return index
end

function M.find(index, name)
	for id, label in pairs(index.names) do
		if label == name then
			return id
		end
	end
end

function M.list(index)
	local rows = {}
	for id, name in pairs(index.names) do
		rows[#rows + 1] =
			{ name = name, active = id == index.active, previous = id == index.previous, default = id == "default" }
	end
	table.sort(rows, function(a, b)
		if a.default ~= b.default then
			return a.default
		end
		return a.name < b.name
	end)
	return rows
end

-- Produce a candidate, never mutate the current index. A rename leaves both
-- selection pointers and the snapshot identity intact.
function M.plan(index, action, name, new_name)
	local next_index = vim.deepcopy(index)
	local plan = { index = next_index }
	local id = M.find(index, name)
	if action == "previous" then
		id = index.previous
		if not id then
			return nil, "No previous profile"
		end
	elseif action == "default" then
		id = "default"
	end
	if action == "create" or action == "save_as" or action == "rename" then
		local label = name
		if action == "rename" then
			label = new_name
		end
		if not valid_name(label) then
			return nil,
				"Invalid profile name. Use 1–128 UTF-8 bytes without surrounding spaces, reserved names or path characters"
		end
		local key = vim.fn.tolower(label)
		for other, value in pairs(index.names) do
			if vim.fn.tolower(value) == key and (action ~= "rename" or other ~= id) then
				return nil, "Profile name already in use"
			end
		end
		if action ~= "rename" then
			id = unique_id()
			if not id or index.names[id] then
				return nil, "Cannot allocate a new profile ID"
			end
			plan.created = id
			plan.copy = action == "save_as"
		elseif label == name then
			return nil, "Profile name is unchanged"
		end
		if not id or id == "default" then
			return nil, "Choose an existing named profile to rename"
		end
		next_index.names[id] = label
	elseif not id then
		return nil, "Unknown profile. Check :PBProfiles"
	elseif action == "delete" then
		if id == "default" or id == index.active then
			return nil, "Cannot delete Default or the active profile"
		end
		next_index.names[id] = nil
		if index.previous == id then
			next_index.previous = nil
		end
		plan.deleted = id
	elseif action == "use" or action == "default" or action == "previous" then
		if id == index.active then
			return nil, "Profile is already active"
		end
		next_index.active, next_index.previous = id, index.active
	else
		return nil, "Unknown profile operation"
	end
	next_index.revision = unique_id()
	if not next_index.revision or next_index.revision == index.revision then
		return nil, "Cannot allocate a new profile revision"
	end
	return plan
end

-- Consumers see only committed selections. A faulty listener cannot
-- retroactively turn a completed operation into a rejected edit.
function M.emit(action, index)
	local ok = pcall(vim.api.nvim_exec_autocmds, "User", {
		pattern = "PBProfileChanged",
		modeline = false,
		data = { action = action, active = index.names[index.active] },
	})
	if not ok then
		vim.notify("PBProfileChanged listener failed", vim.log.levels.WARN)
	end
end

return M
