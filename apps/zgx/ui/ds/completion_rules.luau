--!strict
local tasks = require("@account/tasks")
local badge = require("@ds/badge")
local button = require("@ds/button")
local dialog = require("@ds/dialog").Dialog
local icon_button = require("@ds/icon_button").IconButton
local text_area = require("@ds/text_area")
local text_field = require("@ds/text_field")
local toast = require("@ds/toast")

local M = {}

local open = ui.state("completion_rule_open", false)
local saving = ui.state("completion_rule_saving", false)
local project = ui.state("completion_rule_project", nil :: string?)
local editing = ui.state("completion_rule_editing", nil :: string?)
local name = ui.state("completion_rule_name", "")
local instructions = ui.state("completion_rule_instructions", "")
local target = ui.state("completion_rule_target", "merge" :: string)

local function edit(project_id: string?, id: string?, rule: tasks.CompletionRule?)
	project:set(project_id)
	editing:set(id)
	name:set(if rule then rule.name else "")
	instructions:set(if rule then rule.instructions else "")
	target:set(if rule then rule.target else "merge")
	open:set(true)
end

local function save(remove: boolean)
	local id = editing:peek()
	if saving:peek() or (remove and not id) then
		return
	end
	local rule: tasks.CompletionRule? = nil
	if not remove then
		rule = {
			name = string.match(name:peek(), "^%s*(.-)%s*$") or "",
			instructions = string.match(instructions:peek(), "^%s*(.-)%s*$") or "",
			target = if target:peek() == "merge" then "merge" else "output",
		}
	end
	saving:set(true)
	tasks.save_completion_rule(project:peek(), id or `rule-{os.time()}-{math.random(1, 1e9)}`, rule):after(function()
		saving:set(false)
		open:set(false)
	end, function(err)
		saving:set(false)
		toast.show { title = if remove then "Could not delete rule" else "Could not save rule", body = tostring(err), tone = "danger" }
	end)
end

function M.Dialog(): Node
	return dialog {
		open = open,
		title = function() return if editing:get() then "Edit completion rule" else "Add completion rule" end,
		size = "md",
		hold = function() return saving:get() end,
		confirm = {
			label = "Save rule",
			keep_open = true,
			busy = function() return saving:get() end,
			disabled = function()
				return saving:get() or string.match(name:get(), "%S") == nil or string.match(instructions:get(), "%S") == nil
			end,
			on_click = function() save(false) end,
		},
		build = function(): Node
			return ui.column {
				id = "completion-rule-editor",
				w_full = true,
				gap = "$space.3",
				text_field { label = "Rule name", placeholder = "Rule name", value = name, autofocus = true, w_full = true },
				text_area { label = "Instructions", placeholder = "What should Machia do?", value = instructions, rows = 5, max_rows = 12, w_full = true },
				if editing:peek() then button {
					"Delete rule",
					tone = "danger",
					size = "sm",
					disabled = function() return saving:get() end,
					on_click = function() save(true) end,
				} else nil,
			}
		end,
	}
end

function M.View(project_id: string?, compact: boolean): Node
	local rows = ui.computed(function()
		local result: { { id: string, rule: tasks.CompletionRule } } = {}
		for id, rule in tasks.completion_rules_for(project_id) do
			table.insert(result, { id = id, rule = rule })
		end
		table.sort(result, function(a, b)
			if a.rule.target ~= b.rule.target then
				return a.rule.target == "output"
			end
			if a.rule.name == b.rule.name then
				return a.id < b.id
			end
			return a.rule.name:lower() < b.rule.name:lower()
		end)
		return result
	end)

	return ui.column {
		id = "completion-rules",
		w_full = true,
		gap = "$space.2",
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.2",
			ui.text { "Completion rules", text_size = if compact then "$font.size.xs" else "$font.size.sm", color = "$text.primary", weight = "$font.weight.semibold" },
			button {
				"Add rule",
				id = "completion-rule-add",
				tone = "secondary",
				size = "xs",
				on_click = function() edit(project_id, nil, nil) end,
			},
		},
		ui.show(function() return #rows:get() == 0 end, function(): Node
			return ui.text { "No completion rules", text_size = "$font.size.xs", color = "$text.secondary" }
		end),
		ui.each(rows, function(item, _, row): Node
			return ui.row {
				id = `completion-rule-{item.id}`,
				w_full = true,
				items = "center",
				gap = "$space.2",
				p = if compact then "$space.2" else "$space.3",
				rounded = "$radius.md",
				bg = "$surface.raised",
				border = 1,
				border_color = "$border.subtle",
				ui.column {
					min_w = 0,
					grow = 1,
					gap = "$space.1",
					ui.text { function() return row:get().rule.name end, text_size = "$font.size.sm", weight = "$font.weight.medium", truncate = true },
					ui.text { function() return row:get().rule.instructions end, text_size = "$font.size.xs", color = "$text.secondary", truncate = true },
				},
				if not compact and (item.id == "output" or item.id == "merge") then badge.Badge { "Default", tone = "neutral", size = "sm" } else nil,
				if item.rule.target == "output" then badge.Badge { "Legacy · moved to Workflow", tone = "warning", size = "sm" } else nil,
				icon_button {
					icon = "pen",
					label = function() return `Edit {row:get().rule.name}` end,
					tone = "quiet",
					size = "sm",
					on_click = function() edit(project_id, item.id, row:peek().rule) end,
				},
				icon_button {
					id = `completion-rule-delete-{item.id}`,
					icon = "trash-bin-minimalistic",
					label = function() return `Delete {row:get().rule.name}` end,
					tone = "quiet",
					size = "sm",
					on_click = function()
						tasks.save_completion_rule(project_id, item.id, nil):after(function() end, function(err)
							toast.show { title = "Could not delete rule", body = tostring(err), tone = "danger" }
						end)
					end,
				},
			}
		end, { key = function(item) return item.id end, w_full = true, gap = "$space.1" }),
	}
end

return M
