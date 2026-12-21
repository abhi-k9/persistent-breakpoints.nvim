-- Commands load the API on demand. vim.ui implementations may return long
-- after the user has changed projects, reloaded or renamed a profile.
local M = {}

local function warn(message)
	vim.notify(message, vim.log.levels.WARN)
end

local function report(ok, reason)
	if ok then
		vim.notify("Active breakpoint profile: " .. require("persistent-breakpoints.api").active_profile())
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
				local label = item.active and " (active)" or item.previous and " (previous)" or ""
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

function M.register()
	local function command(suffix, takes_name, callback)
		vim.api.nvim_create_user_command("PBProfile" .. suffix, function(opts)
			callback(require("persistent-breakpoints.api"), opts.args)
		end, { nargs = takes_name and "+" or 0, force = true })
	end
	command("s", false, picker)
	command("Current", false, function(api)
		report(api.active_profile())
	end)
	command("Inspect", true, function(_, name)
		require("persistent-breakpoints.views").inspect(name)
	end)
	command("Rename", true, function(api, name)
		report(api.rename_profile(api.active_profile(), name))
	end)
	command("Delete", true, function(api, name)
		confirm(api, name, require("persistent-breakpoints.core").profile_guard())
	end)
	for suffix, method in pairs({
		Create = "create_profile",
		SaveAs = "save_profile_as",
		Use = "use_profile",
		Save = "save_profile",
		Default = "default_profile",
		Previous = "previous_profile",
	}) do
		local takes_name = suffix == "Create" or suffix == "SaveAs" or suffix == "Use"
		command(suffix, takes_name, function(api, name)
			report(api[method](name))
		end)
	end
end

return M
