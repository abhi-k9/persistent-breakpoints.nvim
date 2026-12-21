-- Reconcile live DAP signs with one owner's tracked files. Capture never
-- chooses a project or writes to disk. Core decides when either is safe.
local Debugger = require("persistent-breakpoints.debugger")
local Tracking = require("persistent-breakpoints.tracking")
local Records = require("persistent-breakpoints.records")
local M = {}

---@param project PBProject
function M.buffer(project, buf, points, warn)
	local entry = project.tracked[buf]
	local name = Debugger.filename(buf)
	if not entry or not name or not vim.api.nvim_buf_is_loaded(buf) then
		return true
	end
	-- Reject an ambiguous name before capture can consume a pending line.
	local action = Tracking.action(project, buf, name, warn)
	if not action then
		return false
	end
	local old, pending = entry.path, entry.pending
	-- A retry may verify live signs but must not consume unresolved entries
	-- or import edits made in another workspace into the retained snapshot.
	local ok, normalized =
		pcall(Records.capture, name, points or {}, project.blocked and vim.deepcopy(pending) or pending)
	if not ok then
		warn(tostring(normalized) .. ". Keeping the previous snapshot for " .. name)
		return false
	end
	if project.blocked then
		if name ~= old or not vim.deep_equal(normalized, project.data[old] or {}) then
			warn("Live breakpoints changed in " .. name .. ". Return to " .. project.store.root .. " to review them")
			return false
		end
		return true
	end
	if action == "move" and project.data[old] then
		project.data[old], project.dirty = nil, true
	end
	if name ~= old then
		Tracking.track(project, buf, name, pending)
	end
	if not vim.deep_equal(normalized, project.data[name] or {}) then
		-- Removing the last breakpoint also removes the file from the map.
		-- The versioned store itself remains to suppress legacy re-imports.
		project.data[name] = #normalized > 0 and normalized or nil
		project.dirty = true
	end
	return true
end

local function check_untracked(project, buf, points, adopt, warn)
	local name = Debugger.filename(buf)
	if not name then
		return true
	end
	-- :bunload can leave signs behind. They are safe to clear on a switch
	-- only when the previous capture already accounts for every live sign.
	if not vim.api.nvim_buf_is_loaded(buf) then
		local saved = Records.by_line(project.data[name] or {})
		for _, bp in ipairs(points) do
			if not saved[bp.line] or not Records.same_fields(bp, saved[bp.line]) then
				warn("Open " .. name .. " and review its DAP breakpoints before saving")
				return false
			end
		end
		return true
	end
	if not adopt then
		warn(
			("Review untracked DAP breakpoints in %s. Call store_breakpoints() in %s to include them"):format(
				name,
				project.store.root
			)
		)
		return false
	end
	if not Tracking.action(project, buf, name, warn) then
		return false
	end
	Tracking.track(project, buf, name)
	return true
end

-- Only explicit adoption may import untracked signs. A replacement must
-- also inspect them so it can refuse to clear an unowned collection.
---@param project PBProject
---@param mode? "adopt"|"replace"
function M.all(project, warn, mode)
	if not mode and not next(project.tracked) then
		return true
	end
	local all = Debugger.get()
	local complete = true
	if mode then
		for target, points in pairs(all) do
			if not project.tracked[target] and not check_untracked(project, target, points, mode == "adopt", warn) then
				complete = false
			end
		end
	end
	for target in pairs(project.tracked) do
		if not M.buffer(project, target, all[target], warn) then
			complete = false
		end
	end
	return complete, all
end

return M
