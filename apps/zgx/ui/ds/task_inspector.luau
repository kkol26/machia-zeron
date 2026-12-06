--!strict
-- Task Inspector, Multi-Attempt Comparison Matrix, and Conflict Resolution Cards.

local tasks_store = require("@account/tasks")
local button = require("@ds/button")
local surface = require("@ds/surface")
local badge = require("@ds/badge")

local M = {}

export type ConflictCardProps = {
	conflict: tasks_store.TaskConflict,
	project_id: string,
}

function M.ConflictCard(props: ConflictCardProps): Node
	local c = props.conflict
	local buttons: { Node } = {}
	for _, opt in c.options do
		table.insert(
			buttons,
			button {
				key = opt.id,
				tone = "secondary",
				size = "sm",
				on_click = function()
					tasks_store.resolve_conflict(props.project_id, c.id, opt.id, nil)
				end,
				ui.text { opt.label, text_size = "$font.size.xs", line_height = "$font.line.xs" },
			}
		)
	end
	return surface {
		key = c.id,
		w_full = true,
		p = "$space.3",
		gap = "$space.2",
		bg = "$surface.raised",
		border = 1,
		border_color = "$zeron.status.approval",
		ui.row {
			items = "center",
			justify = "between",
			ui.text {
				"Task Manager Decision Needed",
				text_size = "$font.size.xs",
				weight = "$font.weight.semibold",
				color = "$zeron.status.approval",
			},
			badge.Badge { label = c.kind, tone = "warning" },
		},
		ui.text { c.summary, text_size = "$font.size.sm", color = "$text.primary", wrap = true },
		ui.row {
			w_full = true,
			gap = "$space.2",
			wrap = true,
			table.unpack(buttons),
		},
	}
end

export type InspectorProps = {
	task: tasks_store.ProjectTask,
	on_close: (() -> ())?,
	on_open_chat: ((chat_id: string) -> ())?,
}

function M.Inspector(props: InspectorProps): Node
	local t = props.task
	local attempts = t.attempts or {}
	local attempt_cards: { Node } = {}
	for _, att in attempts do
		local ci_ok = true
		for _, ci in (att.ciResults or {}) do
			if not ci.passed then
				ci_ok = false
			end
		end
		local verdicts = att.reviewVerdicts or {}
		local verdict_lines: { Node } = {}
		for idx, v in verdicts do
			table.insert(
				verdict_lines,
				ui.text {
					`Iter {v.iteration or idx}: {v.verdict} — {v.summary or ""}`,
					text_size = "$font.size.xs",
					color = "$text.secondary",
					wrap = true,
				}
			)
		end
		local is_selected = t.selectedAttemptId == att.id
		table.insert(
			attempt_cards,
			surface {
				key = att.id,
				grow = 1,
				min_w = 240,
				p = "$space.3",
				gap = "$space.2",
				bg = "$surface.raised",
				border = 1,
				border_color = if is_selected then "$zeron.status.done" else "$border.subtle",
				ui.row {
					items = "center",
					justify = "between",
					ui.text { att.label or att.id, text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
					badge.Badge {
						label = if ci_ok then "CI passed" else "CI failed",
						tone = if ci_ok then "success" else "danger",
					},
				},
				ui.text {
					`{att.implementer.harness} · {att.implementer.model}`,
					text_size = "$font.size.xs",
					color = "$text.tertiary",
				},
				if att.diffSummary
					then ui.text { att.diffSummary, text_size = "$font.size.xs", color = "$text.secondary" }
					else nil,
				table.unpack(verdict_lines),
				if tasks_store.status_kind(t) == "needsHumanReview" or #attempts > 1
					then button {
						tone = if is_selected then "secondary" else "primary",
						size = "sm",
						on_click = function()
							tasks_store.select_attempt(t.projectId, t.id, att.id)
						end,
						ui.text {
							if is_selected then "Selected" else "Select & merge",
							text_size = "$font.size.xs",
						},
					}
					else nil,
			}
		)
	end

	return surface {
		w_full = true,
		p = "$space.4",
		gap = "$space.3",
		bg = "$surface.raised",
		border = 1,
		border_color = "$border.subtle",
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			ui.column {
				gap = "$space.1",
				ui.text { t.title, text_size = "$font.size.md", weight = "$font.weight.semibold", color = "$text.primary" },
				ui.text {
					`{tasks_store.domain_label(t.domain)} · {tasks_store.topology_summary(t.execution)}`,
					text_size = "$font.size.xs",
					color = "$text.tertiary",
				},
			},
			ui.row {
				gap = "$space.2",
				if props.on_open_chat and t.originChatId ~= "" and t.originChatId ~= "manual"
					then button {
						tone = "secondary",
						size = "sm",
						on_click = function()
							(props.on_open_chat :: any)(t.originChatId)
						end,
						ui.text { "Open thread", text_size = "$font.size.xs" },
					}
					else nil,
				if not t.status or (tasks_store.status_kind(t) ~= "completed" and tasks_store.status_kind(t) ~= "cancelled")
					then button {
						tone = "ghost",
						size = "sm",
						on_click = function()
							tasks_store.cancel(t.projectId, t.id)
						end,
						ui.text { "Cancel task", text_size = "$font.size.xs", color = "$zeron.status.failed" },
					}
					else nil,
				if props.on_close
					then button {
						tone = "ghost",
						size = "sm",
						on_click = props.on_close,
						ui.text { "Close", text_size = "$font.size.xs" },
					}
					else nil,
			},
		},
		ui.text { t.goal, text_size = "$font.size.sm", color = "$text.secondary", wrap = true },
		if #attempt_cards > 0
			then ui.row {
				w_full = true,
				gap = "$space.3",
				wrap = true,
				items = "start",
				table.unpack(attempt_cards),
			}
			else ui.text { "No execution attempts yet.", text_size = "$font.size.xs", color = "$text.tertiary" },
	}
end

return M
