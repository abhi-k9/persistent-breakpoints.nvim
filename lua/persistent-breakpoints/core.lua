-- Coordinate one project's lifetime. DAP owns the live signs. The project
-- snapshot also retains files that are closed and lines awaiting restoration.
assert(vim.fn.has("nvim-0.12") == 1, "persistent-breakpoints.nvim requires Neovim 0.12 or newer")

local Store = require("persistent-breakpoints.store")
local Debugger = require("persistent-breakpoints.debugger")
local Tracking = require("persistent-breakpoints.tracking")
local Restore = require("persistent-breakpoints.restore")
local Records = require("persistent-breakpoints.records")
local Project = require("persistent-breakpoints.project")
local Profiles = require("persistent-breakpoints.profiles")
local M = {}

-- setup() establishes ownership before any event handler or edit uses it.
---@type PBProject
local project
---@type PBSettings
local settings = {}
local directory

local function notify(message)
	vim.notify("Breakpoint persistence: " .. message, vim.log.levels.WARN)
end

local function warn(message)
	-- Buffer events can encounter the same conflict repeatedly.
	if project then
		if project.notices[message] then
			return
		end
		project.notices[message] = true
	end
	notify(message)
end

-- Check the effective cwd even if a window change skipped DirChanged. Only
-- resolve aliases when the spelling differs from the original directory.
local function same_root(cwd)
	return cwd == project.store.cwd or Store.identity(cwd) == project.store.root
end

local function owns_edits()
	if project.blocked or project.recovery then
		return false
	end
	local cwd = vim.fn.getcwd()
	return (project.pinned == cwd and Debugger.active()) or same_root(cwd)
end

local function recovery(cwd)
	return (
		"Cannot switch to %s. Breakpoints still belong to %s. Return there or repair the store and retry "
		.. "with :lua require('persistent-breakpoints.api').load_breakpoints(). Use :PBExport <file> before quitting"
	):format(cwd, project.store.root)
end

local function track(buf, name)
	if not project.tracked[buf] then
		Tracking.track(project, buf, name)
	end
end

local function capture_buffer(buf, points)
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

local function check_untracked(buf, points, adopt)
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
	track(buf, name)
	return true
end

-- Local events read one buffer. Snapshot, reload, project switch and shutdown
-- collect all tracked buffers once, including edits made directly through DAP.
local function capture(buf, adopt, leaving)
	if buf then
		if not project.tracked[buf] then
			return true
		end
		return capture_buffer(buf, Debugger.get(buf)[buf])
	end
	if not leaving and not adopt and not next(project.tracked) then
		return true
	end
	local all = Debugger.get()
	local complete = true
	if adopt or leaving then
		for target, points in pairs(all) do
			if not project.tracked[target] and not check_untracked(target, points, adopt) then
				complete = false
			end
		end
	end
	for target in pairs(project.tracked) do
		if not capture_buffer(target, all[target]) then
			complete = false
		end
	end
	return complete, next(all) ~= nil, all
end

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

local function flush()
	if project.dirty then
		-- A problem in one buffer must not block writes for other files.
		-- An incomplete capture still prevents a destructive reload or switch.
		local ok, err = project.store.save(project.data)
		if not ok then
			warn(write_problem(err) .. ". Changes remain in memory. Use :PBExport <file> before quitting")
			return false
		end
		project.dirty, project.notices = false, {}
	end
	return true
end

-- Reload and switch both clear all live signs. Check for untracked edits
-- first, even when the plugin has no tracked buffers of its own.
local function prepare_replacement()
	-- dap.clear_breakpoints() enumerates all signs again to notify adapters.
	-- Skip that call when the preflight already established there are none.
	local complete, has_signs, signs = capture(nil, false, true)
	return flush() and complete, has_signs, signs
end

local function save(buf, adopt)
	if project.applying or Debugger.temporary() or not owns_edits() then
		return false
	end
	local complete = capture(buf, adopt)
	return flush() and complete
end

function M.save()
	return not project or save()
end

local function apply(buf)
	if not buf then
		project.deferred = false
	end
	Restore.apply(project, buf, settings.on_load_breakpoint, warn)
end

local function refresh(buf)
	if project and (project.applying or project.recovery) then
		return false
	end
	if project and Debugger.temporary() then
		project.deferred = true
		return false
	end
	local cwd = vim.fn.getcwd()
	local has_signs
	if project then
		if same_root(cwd) then
			project.blocked, project.pinned = nil, nil
			apply(buf)
			return true
		end
		-- A failed switch is retried explicitly or on a workspace event.
		-- Opening more buffers there must not keep reading a broken store.
		if buf and project.blocked == cwd then
			return false
		end
		if Debugger.active() then
			if project.blocked then
				warn(recovery(cwd))
			else
				project.pinned = cwd
				warn("project switch deferred while debugging. Breakpoints still belong to " .. project.store.root)
			end
			return false
		end
		-- The cwd has already changed. Only this transition can finish the
		-- source save before the destination takes ownership of the signs.
		project.pinned = nil
		local ready
		ready, has_signs = prepare_replacement()
		if not ready then
			project.blocked = cwd
			warn(recovery(cwd))
			return false
		end
	end
	-- Read the destination before clearing DAP. A failed first load leaves
	-- DAP usable but the store blocks writes until a successful reload.
	local candidate = Store.new(directory, cwd)
	local loaded = candidate.load()
	if not loaded then
		local message = "Cannot read project breakpoints. Store left untouched. "
		if project then
			project.blocked = cwd
			warn(message .. recovery(cwd))
			return false
		end
		warn(message .. "Check the profile index and snapshot in save_dir. Use :PBExport <file> before quitting")
	end
	if has_signs then
		Debugger.clear()
	end
	local switched = project ~= nil
	project = Project.new(candidate, loaded or {})
	if Debugger.temporary() then
		project.deferred = true
	else
		apply()
	end
	if switched then
		Profiles.emit("project", project.store.index)
	end
	return loaded ~= nil
end

function M.refresh()
	if not project then
		return M.setup()
	end
	return refresh()
end

-- Validate the target before changing DAP. A callback cannot interrupt an
-- in-progress restore, and temporary signs must never become project edits.
local function editable()
	M.setup()
	if project.recovery then
		notify("DAP rollback incomplete. Use :PBExport and restart before editing")
		return false
	end
	if project.applying then
		warn("wait for breakpoint restoration to finish before editing")
		return false
	end
	if Debugger.temporary() then
		warn("wait for Run to Cursor to finish before editing breakpoints")
		return false
	end
	if not owns_edits() then
		notify("Edit cancelled. " .. recovery(vim.fn.getcwd()))
		return false
	end
	return true
end

local function target_buffer()
	if not editable() then
		return
	end
	local buf = vim.api.nvim_get_current_buf()
	local name = Debugger.filename(buf)
	if not name then
		warn("breakpoints require a named file buffer")
		return
	end
	if not Tracking.action(project, buf, name, warn) then
		return
	end
	return buf, name
end

function M.changed()
	local buf, name = target_buffer()
	if not buf then
		return false
	end
	track(buf, name)
	return save(buf)
end

function M.toggle()
	local buf, name = target_buffer()
	if not buf then
		return false
	end
	Debugger.toggle()
	track(buf, name)
	return save(buf)
end

function M.clear()
	if not editable() then
		return false
	end
	-- Commit the empty map first so a rejected clear leaves live signs intact.
	local ok, err = project.store.save({})
	if not ok then
		notify(write_problem(err) .. ". Clear cancelled")
		return false
	end
	Debugger.clear()
	project = Project.new(project.store, {}, project.pinned)
	return true
end

local function change_collection(action, plan)
	local ready, _, signs = prepare_replacement()
	if not ready then
		return false, "Cannot save the source profile. Review :PBList and :PBExport"
	end
	local next_owner, message, staged = Project.change(project, plan, signs, settings.on_load_breakpoint)
	if not next_owner then
		return false, message
	end
	project = next_owner
	Restore.finish(project, staged, settings.on_load_breakpoint, warn)
	if message then
		warn(message)
	end
	Profiles.emit(action, project.store.index)
	return true
end

function M.reload()
	if not project then
		return M.setup()
	end
	if not editable() or Debugger.active() then
		return false
	end
	local ok, err = change_collection("reload")
	if not ok then
		warn(err)
	end
	return ok
end

function M.store_all(clear)
	if clear == true then
		return M.clear()
	end
	return editable() and save(nil, true)
end

---@return PBSnapshot, string
function M.snapshot()
	M.setup()
	-- Views and recovery exports can still use the last stable snapshot
	-- during Run to Cursor or a load callback.
	if not project.applying and not Debugger.temporary() and owns_edits() then
		capture()
	end
	return vim.deepcopy(project.data), project.store.path
end

-- Keep the editor owner private. A picker holds a validity check, never a
-- mutable snapshot or a reference it can use to write to an old workspace.
function M.profile_index()
	M.setup()
	if not project.store.index then
		return nil, "Cannot read profiles. Repair the project store and reload"
	end
	return project.store.index
end

function M.profile_guard()
	local index = M.profile_index()
	local owner, cwd = project, vim.fn.getcwd()
	return function()
		return owner == project and index == project.store.index and cwd == vim.fn.getcwd()
	end
end

function M.profile_snapshot(name)
	local index, err = M.profile_index()
	if not index then
		return nil, err
	end
	local id = Profiles.find(index, name)
	if not id then
		return nil, "Unknown profile. Check :PBProfiles"
	end
	if id == index.active then
		return (M.snapshot())
	end
	local data = project.store.inspect(id)
	if not data then
		return nil, "Cannot read profile. Check for external changes or damaged files"
	end
	return data
end

function M.change_profile(action, name, new_name)
	if not editable() then
		return false, "Profile editing is currently blocked"
	end
	local index, err = M.profile_index()
	if not index then
		return false, err
	end
	if action == "save" then
		-- Explicit save, like store_breakpoints(), opts in to raw DAP signs.
		-- Even a clean snapshot must not claim success against a stale index.
		local complete = capture(nil, true)
		local saved
		if project.dirty then
			saved = flush()
		else
			saved = project.store.verify()
		end
		if not complete or not saved then
			return false, "Cannot save this profile. Review :PBDiff and :PBExport"
		end
		return true
	end
	if Debugger.active() then
		return false, "Finish debugging before changing profiles"
	end
	local plan, reason = Profiles.plan(index, action, name, new_name)
	if not plan then
		return false, reason
	end
	return change_collection(action, plan)
end

function M.disk_snapshot()
	M.setup()
	local disk, err = project.store.peek()
	return disk, err
end

function M.export(path)
	local data = M.snapshot()
	project.store.export(path, data)
end

function M.unresolved(buf, line)
	local entry = project and project.tracked[buf]
	if entry and entry.pending[line] and entry.path == Debugger.filename(buf) then
		return entry.pending[line]
	end
end

function M.remove_unresolved(line)
	local buf = target_buffer()
	if not buf then
		return false
	end
	if not M.unresolved(buf, line) then
		warn("no unresolved breakpoint at line " .. line)
		return false
	end
	project.tracked[buf].pending[line] = nil
	return save(buf)
end

-- input() runs the event loop. Keep the owner object as well as cwd so a
-- switch away and back, a reload or a clear invalidates an outstanding edit.
-- Only interactive operations pay for these buffer-local breakpoint reads.
function M.edit_target(source_line)
	local buf, name = target_buffer()
	if not buf then
		return
	end
	local owner, cwd = project, vim.fn.getcwd()
	local win, cursor = vim.api.nvim_get_current_win(), vim.api.nvim_win_get_cursor(0)
	local tick = vim.api.nvim_buf_get_changedtick(buf)
	local source = source_line and M.unresolved(buf, source_line)
	if source_line and not source then
		notify("No unresolved breakpoint at line " .. source_line)
		return
	end

	-- A join can leave several signs at the target. Compare every set of
	-- fields, ignoring adapter verification updates while the prompt is open.
	local function signs()
		local result = {}
		for _, bp in ipairs(Debugger.get(buf)[buf] or {}) do
			if bp.line == cursor[1] or bp.line == source_line then
				result[#result + 1] = {
					line = bp.line,
					condition = bp.condition,
					hitCondition = bp.hitCondition,
					logMessage = bp.logMessage,
				}
			end
		end
		return result
	end
	local original = signs()
	local function unchanged()
		if
			project ~= owner
			or vim.fn.getcwd() ~= cwd
			or not editable()
			or vim.api.nvim_get_current_win() ~= win
			or vim.api.nvim_get_current_buf() ~= buf
			or Debugger.filename(buf) ~= name
			or vim.api.nvim_buf_get_changedtick(buf) ~= tick
			or not vim.deep_equal(vim.api.nvim_win_get_cursor(0), cursor)
			or (source_line and M.unresolved(buf, source_line) ~= source)
			or not vim.deep_equal(signs(), original)
		then
			notify("Breakpoint edit cancelled because the target changed. Review the location and retry")
			return false
		end
		return true
	end
	return source or original[#original] or {}, unchanged
end

---@param fields PBFields
---@param source_line? integer
function M.set_breakpoint(fields, source_line)
	vim.validate("fields", fields, "table")
	for _, key in ipairs(Records.fields) do
		vim.validate(key, fields[key], "string", true)
	end
	local buf, name = target_buffer()
	if not buf or (source_line and not M.unresolved(buf, source_line)) then
		return false
	end
	Debugger.set(fields)
	track(buf, name)
	if source_line then
		-- Consume the old location only after placement at the cursor succeeds.
		project.tracked[buf].pending[source_line] = nil
	end
	return save(buf)
end

local function register_events()
	local group = vim.api.nvim_create_augroup("persistent_breakpoints", { clear = true })
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter", "SessionLoadPost", "DirChanged" }, {
		group = group,
		callback = function(ev)
			if ev.event == "BufReadPost" or ev.event == "BufWinEnter" then
				refresh(ev.buf)
			else
				refresh()
			end
		end,
	})
	-- :saveas swaps two names. Only the loaded buffer carries live signs.
	local previous = {}
	vim.api.nvim_create_autocmd("BufFilePre", {
		group = group,
		callback = function(ev)
			if vim.api.nvim_buf_is_loaded(ev.buf) and not project.tracked[ev.buf] then
				previous[ev.buf] = Debugger.filename(ev.buf) or ""
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufFilePost", {
		group = group,
		callback = function(ev)
			local old, name = previous[ev.buf], Debugger.filename(ev.buf)
			previous[ev.buf] = nil
			if
				old
				and name
				and old ~= name
				and project.data[name]
				and (old ~= "" or next(Debugger.get(ev.buf)[ev.buf] or {}))
			then
				-- An unnamed scratch buffer can already carry raw DAP signs.
				-- Keep them isolated even if a later refresh retries restoration.
				track(ev.buf, old)
			end
			local entry = project.tracked[ev.buf]
			if entry and name then
				Tracking.renamed(entry, name)
				if not entry.vacant or project.data[name] then
					Tracking.action(project, ev.buf, name, warn)
				end
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWritePre", {
		group = group,
		callback = function(ev)
			local entry = project.tracked[ev.buf]
			if entry then
				Tracking.writing(entry, ev.match)
			end
		end,
	})
	vim.api.nvim_create_autocmd({ "BufWritePost", "BufUnload" }, {
		group = group,
		callback = function(ev)
			-- Neovim sends BufUnload for every buffer before VimLeavePre.
			-- Keep the tracking map intact for one final project-wide save.
			if vim.v.exiting ~= vim.NIL then
				return
			end
			local entry = project.tracked[ev.buf]
			if entry and ev.event == "BufWritePost" and ev.match == Debugger.filename(ev.buf) then
				Tracking.written(entry, ev.match)
			end
			save(ev.buf)
			if ev.event == "BufUnload" then
				-- :edit! and :bunload can retain signs on the same buffer number.
				-- A fresh restore must never adopt those signs for a rejected name.
				local current = project.tracked[ev.buf]
				if current and current.path == Debugger.filename(ev.buf) then
					project.tracked[ev.buf] = nil
				end
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = group,
		callback = function(ev)
			previous[ev.buf] = nil
			if not vim.api.nvim_buf_is_loaded(ev.buf) then
				project.tracked[ev.buf] = nil
			end
		end,
	})
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = group,
		callback = function()
			if project.blocked then
				-- Retry only the source data captured before the failed switch.
				flush()
			else
				save()
			end
		end,
	})
	Debugger.listen(M.refresh, function()
		return project.deferred
	end)
end

---@param opts? PBSettings
function M.setup(opts)
	if project then
		return true
	end
	settings = opts or {}
	local configured = settings.save_dir or settings.directory or vim.fn.stdpath("data") .. "/nvim_checkpoints"
	-- Resolve a relative save_dir once. Later cwd changes select a different
	-- project within that same directory.
	directory = vim.fs.normalize(vim.fn.fnamemodify(configured, ":p"), { expand_env = false })
	local loaded = refresh()
	register_events()
	return loaded
end

return M
