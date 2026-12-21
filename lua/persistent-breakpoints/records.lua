-- Breakpoint values shared by DAP, storage and quickfix. Keep validation
-- and comparisons independent of editor sessions and filesystem access.
local M = {}
local MAX_LINE = 2147483647
M.fields = { "condition", "hitCondition", "logMessage" }

---@class PBFields
---@field condition? string
---@field hitCondition? string
---@field logMessage? string

---@class PBBreakpoint: PBFields
---@field line integer One-based source line.

---@alias PBSnapshot table<string, PBBreakpoint[]>

function M.absolute(path)
	-- Store keys can come from POSIX, Windows drive or UNC paths. Validate the
	-- form without consulting the host filesystem or changing the filename.
	return type(path) == "string"
		and not path:find("%z")
		and (path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil or path:sub(1, 2) == "\\\\")
end

-- Never retain verification state, adapter IDs or buffer numbers in a
-- snapshot, unresolved queue or interactive target.
function M.copy(bp)
	local item = { line = bp.line }
	for _, key in ipairs(M.fields) do
		assert(bp[key] == nil or type(bp[key]) == "string", "invalid " .. key)
		item[key] = bp[key]
	end
	return item
end

-- Build a fresh file map from decoded JSON or a live DAP snapshot.
-- Sorting by line makes comparisons independent of DAP sign order.
---@return PBSnapshot
function M.validate(data)
	assert(type(data) == "table" and (not vim.islist(data) or next(data) == nil), "expected file map")
	local result = {}
	for path, list in pairs(data) do
		assert(M.absolute(path), "breakpoint filename must be absolute")
		assert(type(list) == "table" and (vim.islist(list) or next(list) == nil), "expected breakpoint list")
		result[path] = {}
		local lines = {}
		for _, bp in ipairs(list) do
			assert(
				type(bp) == "table"
					and type(bp.line) == "number"
					and bp.line >= 1
					and bp.line <= MAX_LINE
					and bp.line % 1 == 0
					and not lines[bp.line],
				"invalid/duplicate breakpoint line"
			)
			lines[bp.line] = true
			result[path][#result[path] + 1] = M.copy(bp)
		end
		table.sort(result[path], function(a, b)
			return a.line < b.line
		end)
	end
	return result
end

function M.by_line(points)
	local result = {}
	for _, bp in ipairs(points) do
		result[bp.line] = bp
	end
	return result
end

-- A single cursor lookup does not need an index of every other line.
function M.at_line(points, line)
	for _, bp in ipairs(points or {}) do
		if bp.line == line then
			return bp
		end
	end
end

function M.same_fields(a, b)
	return a.condition == b.condition and a.hitCondition == b.hitCondition and a.logMessage == b.logMessage
end

-- A join can move several signs to one line. Coalesce equivalent signs. If
-- their fields disagree, retain this file's last recoverable snapshot until
-- the user resolves the line. Other files can still be captured and saved.
function M.capture(name, points, pending)
	local live = {}
	local merged = {}
	for _, bp in ipairs(points) do
		local previous = live[bp.line]
		if not previous then
			live[bp.line] = bp
			table.insert(merged, bp)
		elseif not M.same_fields(previous, bp) then
			error(("conflicting signs at %s:%d. Use :PBEdit on the joined line"):format(name, bp.line), 0)
		end
	end
	for line, bp in pairs(pending) do
		if not live[line] then
			table.insert(merged, bp)
		end
	end
	-- Only consume unresolved entries after the complete file validates.
	local validated = M.validate({ [name] = merged })[name]
	for line in pairs(live) do
		pending[line] = nil
	end
	return validated
end

return M
