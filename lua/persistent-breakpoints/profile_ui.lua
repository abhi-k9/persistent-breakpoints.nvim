-- Commands load the API on demand. vim.ui implementations may return long
-- after the user has changed projects, reloaded or renamed a profile.
local M = {}

local function warn(message)
	vim.notify(message, vim.log.levels.WARN)
end

local function current(api)
	local name, err = api.active_profile()
	if name then
		vim.notify("Active breakpoint profile: " .. name)
	else
		warn(err)
	end
end

local function report(ok, reason)
	if ok then
		current(require("persistent-breakpoints.api"))
	else
		warn(reason)
	end
end

-- Carry the original guard through the whole interaction, including nested
-- menus. A delayed confirmation must never refer to a replacement profile.
local function guarded(valid, callback)
	return function(answer)
		if answer == nil then
			return
		end
		if valid() then
			callback(answer)
		else
			warn("Project or profile changed. Reopen :PBProfiles")
		end
	end
end

local function confirm(api, name, valid)
	vim.ui.select(
		{ "Keep", "Delete" },
		{ prompt = "Delete breakpoint profile " .. name .. "?" },
		guarded(valid, function(choice)
			if choice == "Delete" then
				report(api.delete_profile(name))
			end
		end)
	)
end

-- Only offer a destructive prompt for a name from the loaded collection.
-- The API still validates the operation again after confirmation.
local function request_delete(api, name)
	local rows, err = api.list_profiles()
	if not rows then
		return warn(err)
	end
	for _, row in ipairs(rows) do
		if row.name == name and not row.default and not row.active then
			return confirm(api, name, require("persistent-breakpoints.core").profile_guard())
		end
	end
	warn("Choose an inactive named profile from :PBProfiles")
end

local function actions(api, row, valid)
	local items = { "Inspect" }
	if not row.active then
		table.insert(items, "Activate")
	end
	if not row.default then
		table.insert(items, "Rename")
		if not row.active then
			table.insert(items, "Delete")
		end
	end
	vim.ui.select(
		items,
		{ prompt = row.name },
		guarded(valid, function(action)
			if action == "Inspect" then
				require("persistent-breakpoints.views").inspect(row.name)
			elseif action == "Activate" then
				report(api.use_profile(row.name))
			elseif action == "Rename" then
				vim.ui.input(
					{ prompt = "New name: ", default = row.name },
					guarded(valid, function(name)
						report(api.rename_profile(row.name, name))
					end)
				)
			elseif action == "Delete" then
				confirm(api, row.name, valid)
			end
		end)
	)
end

local function picker(api)
	local rows, err = api.list_profiles()
	if not rows then
		return warn(err)
	end
	local valid = require("persistent-breakpoints.core").profile_guard()
	local items = { "Create empty", "Save active", "Save active as" }
	for _, row in ipairs(rows) do
		table.insert(items, row)
	end
	vim.ui.select(
		items,
		{
			prompt = "Breakpoint profiles",
			format_item = function(item)
				if type(item) == "string" then
					return item
				end
				local label = item.active and " (active)" or item.previous and " (previous)" or " (inactive)"
				return item.name .. label
			end,
		},
		guarded(valid, function(item)
			if type(item) == "table" then
				actions(api, item, valid)
			elseif item == "Save active" then
				report(api.save_profile())
			else
				local create = item == "Create empty" and api.create_profile or api.save_profile_as
				vim.ui.input(
					{ prompt = "Profile name: " },
					guarded(valid, function(name)
						report(create(name))
					end)
				)
			end
		end)
	)
end

local function command(name, nargs, callback)
	vim.api.nvim_create_user_command(name, function(opts)
		local api = require("persistent-breakpoints.api")
		if type(callback) == "string" then
			report(api[callback](opts.args))
		else
			callback(api, opts.args)
		end
	end, { nargs = nargs, force = true })
end

-- Keep names intact, including spaces. Never interpolate them into Ex or Lua.
function M.register()
	command("PBProfiles", 0, picker)
	command("PBProfileCurrent", 0, current)
	command("PBProfileSave", 0, "save_profile")
	command("PBProfileDefault", 0, "default_profile")
	command("PBProfilePrevious", 0, "previous_profile")
	command("PBProfileCreate", "+", "create_profile")
	command("PBProfileSaveAs", "+", "save_profile_as")
	command("PBProfileUse", "+", "use_profile")
	command("PBProfileDelete", "+", request_delete)
	command("PBProfileInspect", "+", function(_, name)
		require("persistent-breakpoints.views").inspect(name)
	end)
	command("PBProfileRename", "+", function(api, name)
		report(api.rename_profile(api.active_profile(), name))
	end)
end

return M
