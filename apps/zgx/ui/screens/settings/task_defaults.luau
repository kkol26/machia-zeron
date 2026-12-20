--!strict
local ds = require("@ds")
local tasks = require("@account/tasks")
local toast = require("@ds/toast")

local M = {}

local fields = {
	workspace = {
		label = "Where tasks make edits",
		default = "isolatedWorkspace",
		options = {
			{ value = "currentCheckout", label = "Current checkout" },
			{ value = "isolatedWorkspace", label = "Isolated workspace" },
		},
		description = "For Git tasks. Comparisons, plans with multiple editing stages, and tasks resumed from another revision use isolation.",
	},
	gitDelivery = {
		label = "How changes land",
		default = "directCommit",
		options = {
			{ value = "directCommit", label = "Direct commit" },
			{ value = "mergeBranch", label = "Merge from a branch" },
		},
		description = "Applies when an approved result is integrated into the local target branch.",
	},
	access = {
		label = "Agent access",
		default = "full-access",
		options = {
			{ value = "supervised", label = "Supervised" },
			{ value = "auto-accept-edits", label = "Auto-accept edits" },
			{ value = "auto", label = "Auto" },
			{ value = "full-access", label = "Full access" },
		},
		description = "Controls when task implementers can act without asking.",
	},
}

function M.row(field: "workspace" | "gitDelivery" | "access", project_id: string?): Node
	local spec = fields[field]
	local loaded = ui.use_state(false)
	local loading = ui.use_state(false)
	local saving = ui.use_state(false)
	local problem = ui.use_state(false)
	local function load()
		loading:set(true)
		tasks.load_settings():after(function()
			loaded:set(true)
			loading:set(false)
			problem:set(false)
		end, function()
			loading:set(false)
			problem:set(true)
		end)
	end
	load()
	local function global_value(): string
		local execution = tasks.settings:get().execution or {}
		return (execution.global or {})[field] or spec.default
	end
	local function global_label(): string
		local value = global_value()
		for _, option in spec.options do
			if option.value == value then return option.label end
		end
		return value
	end
	local function saved_value(): string
		if not project_id then return global_value() end
		local execution = tasks.settings:get().execution or {}
		local project = (execution.perProject or {})[project_id] or {}
		return project[field] or "inherit"
	end
	local selection = ui.use_state(saved_value())
	ui.effect(function()
		selection:set(saved_value())
	end)
	return ui.div {
		id = "task-default-" .. field,
		w_full = true,
		ds.Settings.Row {
			label = spec.label,
			description = function(): string
				return if project_id then spec.description .. " Global default: " .. global_label() .. "." else spec.description
			end,
			stacked = true,
			control = ui.column {
				ds.Select {
					name = spec.label,
					w = 220,
					value = selection,
					options = if project_id
						then { { value = "inherit", label = "Inherit global default" }, table.unpack(spec.options) }
						else spec.options,
					disabled = function(): boolean return not loaded:get() or saving:get() end,
					on_change = function(value: string)
						if not loaded:peek() or saving:peek() then return end
						saving:set(true)
						tasks.set_execution_default(project_id, field, if value == "inherit" then nil else value):after(function()
							saving:set(false)
						end, function(err: any)
							saving:set(false)
							selection:set(saved_value())
							toast.show { title = "Could not save task setting", body = tostring(err), tone = "danger" }
						end)
					end,
				},
				ui.show(function() return problem:get() and not loading:get() end, ds.Button {
					size = "sm", on_click = load, ui.text { "Retry loading settings" },
				}),
			},
		},
	}
end

return M
