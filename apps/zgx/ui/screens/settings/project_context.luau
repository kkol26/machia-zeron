--!strict
local ds = require("@ds")
local tasks = require("@account/tasks")
local toast = require("@ds/toast")

local M = {}

function M.view(project_id: string): Node
	local value = ui.use_state("")
	local saved = ui.use_state(nil :: string?)
	local busy = ui.use_state(false)
	local failed = ui.use_state(false)
	local function load()
		busy:set(true)
		failed:set(false)
		tasks.load_rules(project_id):after(function(rules: any)
			local context = rules.architectureInvariants or ""
			value:set(context)
			saved:set(context)
			busy:set(false)
		end, function()
			failed:set(true)
			busy:set(false)
		end)
	end
	load()
	local function save()
		local next_context = value:peek()
		local function save_failed()
			busy:set(false)
			toast.show { title = ui.t("shell.workspace.project_context_save_failed"):get(), tone = "danger" }
		end
		busy:set(true)
		tasks.load_rules(project_id):after(function(rules: any)
			if (rules.architectureInvariants or "") ~= saved:peek() then
				save_failed()
				failed:set(true)
				return
			end
			local next_rules = table.clone(rules)
			next_rules.architectureInvariants = next_context
			tasks.save_rules(project_id, next_rules):after(function(result: any)
				saved:set(result.architectureInvariants or "")
				busy:set(false)
			end, save_failed)
		end, save_failed)
	end
	return ds.Settings.Page {
		title = ui.t("shell.workspace.project_context"),
		description = ui.t("shell.workspace.project_architecture_hint"),
		trail_top = true,
		trail = ds.Button {
			size = "sm",
			disabled = function(): boolean
				return busy:get() or failed:get() or saved:get() == nil or value:get() == saved:get()
			end,
			on_click = save,
			ui.text { ui.t("common.save") },
		},
		ds.Settings.Section {
			title = ui.t("shell.workspace.project_context_section"),
			ds.Settings.Group {
				ui.column {
					w_full = true, p = "$space.4", gap = "$space.2",
					ui.show(function() return saved:get() ~= nil end, ds.TextArea {
						name = ui.t("shell.workspace.project_context"),
						placeholder = ui.t("shell.workspace.project_context_placeholder"),
						value = value, w_full = true, rows = 6,
					}),
					ui.show(function() return busy:get() and saved:get() == nil end, ui.text { ui.t("common.loading") }),
					ui.show(function() return failed:get() end, ds.Button {
						size = "sm", tone = "secondary", on_click = load,
						ui.text { ui.t("shell.workspace.reload_project_context") },
					}),
				},
			},
		},
	}
end

return M
