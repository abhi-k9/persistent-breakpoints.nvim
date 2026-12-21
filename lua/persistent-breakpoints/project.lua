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
local function matches(candidate)
	local all = Debugger.get()
	for buf, entry in pairs(candidate.tracked) do
		local live = Records.by_line(all[buf] or {})
		for _, bp in ipairs(candidate.data[entry.path]) do
			if not entry.pending[bp.line] then
				if not live[bp.line] or not Records.same_fields(live[bp.line], bp) then
					return false
				end
				live[bp.line] = nil
			end
		end
		if next(live) then
			return false
		end
		all[buf] = nil
	end
	return not next(all)
end

-- A failed clear may have left everything intact. Otherwise rebuild the
-- exact live set. A pending line may now fit the file but a rejected switch
-- must not consume it. The owner's original tracking queues remain valid.
local function rollback(owner, signs)
	local current = Debugger.get()
	if vim.deep_equal(current, signs) then
		return true
	end
	if next(current) then
		Debugger.clear()
	end
	local live = {}
	for buf, points in pairs(signs) do
		if vim.api.nvim_buf_is_loaded(buf) then
			live[Debugger.filename(buf)] = points
		end
	end
	local source = M.new(owner.store, live)
	local failed = false
	local complete = Restore.apply(source, nil, nil, function()
		failed = true
	end, {})
	return complete and not failed and matches(source)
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
	local staged = { callbacks = hook and {} or nil }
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
		if next(signs) or next(candidate.tracked) then
			assert(matches(candidate), "unexpected destination breakpoints")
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
		local restored, complete = pcall(rollback, owner, signs)
		owner.recovery = not (restored and complete)
	end
	owner.applying = false
	if not ok then
		if owner.recovery then
			return nil,
				"DAP rollback incomplete. Editing is blocked. Use :PBExport and restart to restore the saved profile"
		end
		if candidate then
			return nil, "Activation failed. Original profile restored. Check storage and DAP"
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
