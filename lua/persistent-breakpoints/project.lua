-- A profile activation uses a fresh tracking table just like a workspace
-- change. Core installs the new owner only after the selection is durable.
local Debugger = require("persistent-breakpoints.debugger")
local Restore = require("persistent-breakpoints.restore")
local Records = require("persistent-breakpoints.records")
local M = {}

---@class PBProject
---@field store PBStore
---@field data PBSnapshot
---@field tracked table<integer,PBTracked>
---@field dirty boolean A write is needed, including retries after a failed save.
---@field applying boolean
---@field recovery? boolean DAP could not roll back. Protect the saved source until restart.
---@field blocked? string Destination of a failed switch. Freeze the source until recovery.
---@field pinned? string Effective cwd whose switch was deferred by an active debugger.
---@field deferred? boolean A refresh arrived during Run to Cursor.
---@field notices table<string,boolean>

---@return PBProject
function M.new(store, data, pinned)
	return {
		store = store,
		data = data,
		tracked = {},
		dirty = false,
		applying = false,
		notices = {},
		pinned = pinned,
	}
end

-- DAP setters can return normally even when sign_place() failed. Check the
-- result once at the transaction boundary, including unexpected old signs.
local function matches(expected)
	local all = Debugger.get()
	for buf, points in pairs(expected) do
		if vim.api.nvim_buf_is_loaded(buf) then
			local actual = all[buf] or {}
			if #actual ~= #points then
				return false
			end
			local live = Records.by_line(actual)
			for _, bp in ipairs(points) do
				if not live[bp.line] or not Records.same_fields(live[bp.line], bp) then
					return false
				end
				live[bp.line] = nil
			end
			all[buf] = nil
		end
	end
	return not next(all)
end

local function rollback(signs)
	local current = Debugger.get()
	if vim.deep_equal(current, signs) then
		return true
	end
	if next(current) then
		Debugger.clear()
	end
	Restore.replay(signs)
	return matches(signs)
end

local function recover(owner, signs)
	local ok, restored = pcall(rollback, signs)
	owner.recovery = not (ok and restored)
	if owner.recovery then
		return "DAP rollback incomplete. Editing is blocked. Use :PBExport and restart to restore the saved profile"
	end
end

-- Let the store reject stale writers and failed temporary writes before
-- touching DAP. Verify the clear before the empty file becomes visible.
function M.clear(owner)
	local signs
	owner.applying = true
	local ok, err = owner.store.save({}, function()
		signs = Debugger.get()
		if next(signs) then
			Debugger.clear()
			assert(matches({}), "DAP did not clear breakpoints")
		end
	end)
	if not ok and signs then
		err = recover(owner, signs) or "Clear cancelled. Original signs restored. Check DAP and storage"
	elseif not ok then
		err = err .. ". Clear cancelled"
	end
	owner.applying = false
	return ok, err
end

-- A nil plan loads an existing selection, either in this workspace or a new
-- one. Every route keeps the old owner until staging and publication succeed.
function M.change(owner, store, plan, signs, hook)
	if not plan or plan.index.active ~= owner.store.index.active then
		for buf in pairs(signs) do
			if not Debugger.filename(buf) then
				return nil, "Review breakpoints outside named files before switching profiles"
			end
		end
	end
	local candidate
	local staged = { signs = {}, callbacks = hook and {} or nil }
	local unresolved = false
	local function stage(data)
		candidate = M.new(store, data)
		if next(signs) then
			Debugger.clear()
		end
		if next(data) then
			local ok = Restore.apply(candidate, nil, nil, function()
				unresolved = true
			end, staged)
			assert(ok, "cannot place destination breakpoints")
		end
		-- An empty-to-empty switch needs only the preflight enumeration.
		if next(signs) or next(staged.signs) then
			assert(matches(staged.signs), "unexpected destination breakpoints")
		end
	end
	owner.applying = true
	local ok, err
	if plan then
		ok, err = store.change(plan, owner.data, stage)
	else
		ok, err = store.load(stage)
	end
	if not ok and candidate then
		err = recover(owner, signs) or "Activation failed. Original profile restored. Check storage and DAP"
	end
	owner.applying = false
	if not ok then
		if candidate then
			return nil, err
		end
		if not plan then
			return nil, "Cannot load breakpoints. Store left untouched. Check the index, snapshot and permissions"
		end
		if err:find("another editor", 1, true) then
			return nil, "Another editor changed the project. Use :PBExport before reloading"
		end
		return nil, "Profile change failed. Check the project lock, permissions and profile files"
	end
	if unresolved then
		err = "Some saved lines are unresolved. Review :PBList"
	end
	return candidate or owner, err, staged.callbacks
end

return M
