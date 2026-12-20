--!strict
-- Task Inspector, Multi-Attempt Comparison Matrix, and Conflict Resolution Cards.

local tasks_store = require("@account/tasks")
local button = require("@ds/button")
local surface = require("@ds/surface")
local badge = require("@ds/badge")
local icon = require("@ds/icon")
local text_field = require("@ds/text_field")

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
					then (function(): Node?
						local rev = (att :: any).candidateRevision
						local att_status = if type(att.status) == "string" then string.lower(att.status) else ""
						local eligible = att_status == "passed" and type(rev) == "string" and rev ~= "" and (att :: any).superseded ~= true
						local label = if is_selected then "Selected"
							elseif rev == nil or rev == "" then "No revision captured"
							else "Select candidate"
						return button {
							tone = if is_selected then "secondary" else "primary",
							size = "sm",
							disabled = not eligible or is_selected,
							on_click = function()
								tasks_store.select_attempt(t.projectId, t.id, att.id, (t :: any).version, rev)
							end,
							ui.text {
								label,
								text_size = "$font.size.xs",
							},
						}
					end)()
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

export type PrerequisitePickerProps = {
	project_id: string,
	task: tasks_store.ProjectTask,
	prerequisite_task_id: string,
	required_target_ref: string,
	all_tasks: { tasks_store.ProjectTask },
	on_back: () -> (),
	on_close: () -> (),
}

local function would_create_cycle(
	task_id: string,
	replacement_id: string,
	all_tasks: { tasks_store.ProjectTask }
): boolean
	if replacement_id == task_id then
		return true
	end
	local by_id: { [string]: tasks_store.ProjectTask } = {}
	for _, item in all_tasks do
		by_id[item.id] = item
	end
	local visited: { [string]: boolean } = {}
	local stack: { string } = { replacement_id }
	while #stack > 0 do
		local cur = table.remove(stack) :: string
		if cur == task_id then
			return true
		end
		if not visited[cur] then
			visited[cur] = true
			local node = by_id[cur]
			if node then
				for _, e in tasks_store.effective_edges(node) do
					table.insert(stack, e.prerequisiteTaskId)
				end
			end
		end
	end
	return false
end

function M.PrerequisitePicker(props: PrerequisitePickerProps): Node
	local query = ui.use_state("")
	local selected_id = ui.use_state(nil :: string?)
	local err_msg = ui.use_state(nil :: string?)
	local t = props.task
	local version = (t :: any).version

	local function build_rows(): ({ Node }, number)
		local q = string.lower(query:get())
		local rows: { Node } = {}
		local count = 0
		for _, cand in props.all_tasks do
			if cand.id == t.id or cand.id == props.prerequisite_task_id then
				continue
			end
			if q ~= "" and not string.find(string.lower(cand.title), q, 1, true) then
				continue
			end
			count += 1
			local removed = (cand :: any).removedFromBoardAt ~= nil
			local cancelled = tasks_store.status_kind(cand) == "cancelled"
			local cand_target = if type((cand :: any).targetRef) == "string" and (cand :: any).targetRef ~= ""
				then (cand :: any).targetRef else "main"
			local wrong_target = cand_target ~= props.required_target_ref
			local cyclic = would_create_cycle(t.id, cand.id, props.all_tasks)
			local eligible = not removed and not cancelled and not wrong_target and not cyclic
			local subtitle = if removed or cancelled then "No longer available"
				elseif wrong_target then `Wrong target · {cand_target}`
				elseif cyclic then "Would create a dependency cycle"
				else `{tasks_store.short_rev((cand :: any).selectedCandidateRevision) or "Ready"} on {cand_target}`
			local is_sel = selected_id:get() == cand.id
			table.insert(rows, surface {
				key = cand.id,
				w_full = true,
				px = "$space.3",
				py = "$space.2",
				bg = if is_sel then "$surface.base" else "$surface.raised",
				border = 1,
				border_color = if is_sel then "$accent" else "$border.subtle",
				interactive = eligible,
				on_click = if eligible then function() selected_id:set(cand.id) end else nil,
				ui.row {
					w_full = true, items = "center", justify = "between", gap = "$space.2",
					ui.column {
						gap = 2, min_w = 0, grow = 1,
						ui.text {
							cand.title,
							text_size = "$font.size.xs",
							weight = "$font.weight.semibold",
							color = if eligible then "$text.primary" else "$text.tertiary",
							truncate = true,
						},
						ui.text {
							subtitle,
							text_size = "$font.size.xs",
							color = if eligible then "$zeron.status.done" else "$text.tertiary",
						},
					},
					icon {
						name = if is_sel then "check-circle" elseif eligible then "alt-arrow-right" else "info-circle",
						size = 15,
						color = if is_sel then "$accent" else "$text.tertiary",
					},
				},
			})
		end
		return rows, count
	end

	return surface {
		w_full = true,
		p = "$space.4",
		gap = "$space.3",
		bg = "$surface.raised",
		border = 1,
		border_color = "$border.subtle",
		ui.row {
			w_full = true, items = "center", justify = "between", gap = "$space.2",
			ui.row {
				items = "center", gap = "$space.2",
				button {
					tone = "ghost", size = "xs", on_click = props.on_back,
					icon { name = "alt-arrow-left", size = 15 },
				},
				ui.text { `Redirect {t.title}`, text_size = "$font.size.sm", weight = "$font.weight.semibold", color = "$text.primary" },
			},
			button {
				tone = "ghost", size = "xs", on_click = props.on_close,
				icon { name = "close", size = 15 },
			},
		},
		ui.text { `Replacement must supply the revision on {props.required_target_ref}.`, text_size = "$font.size.xs", color = "$text.secondary" },
		text_field { value = query, placeholder = "Find a task…" },
		ui.presence(function()
			return query:get() .. ":" .. (selected_id:get() or "")
		end, function(): Node
			local rows, count = build_rows()
			if count == 0 then
				return ui.column {
					w_full = true, py = "$space.4", gap = "$space.1",
					ui.text { "No matching tasks", text_size = "$font.size.sm", weight = "$font.weight.semibold", color = "$text.primary" },
					ui.text { "Try another title or keep the current dependency.", text_size = "$font.size.xs", color = "$text.secondary" },
				}
			end
			return ui.column { w_full = true, gap = "$space.2", table.unpack(rows) }
		end),
		ui.row {
			w_full = true, items = "center", justify = "between", gap = "$space.2",
			ui.text {
				function()
					local msg = err_msg:get()
					if msg then return msg end
					return if selected_id:get() then `Only {t.title} will change.` else "Current prerequisite remains unchanged."
				end,
				text_size = "$font.size.xs",
				color = function() return if err_msg:get() then "$zeron.status.approval" else "$text.tertiary" end,
			},
			button {
				tone = "primary",
				size = "sm",
				disabled = function() return selected_id:get() == nil end,
				on_click = function()
					local rep = selected_id:peek()
					if not rep then return end
					local ok, req = pcall(
						tasks_store.resolve_dependency,
						props.project_id,
						t.id,
						props.prerequisite_task_id,
						{ kind = "redirect", replacementTaskId = rep },
						version
					)
					if ok and req and req.after then
						req:after(function()
							props.on_close()
						end, function(err: any)
							err_msg:set(tostring(err))
						end)
					elseif not ok then
						err_msg:set(tostring(req))
					end
				end,
				ui.text { "Use replacement", text_size = "$font.size.xs" },
			},
		},
	}
end

export type DependencyResolutionCardProps = {
	project_id: string,
	task: tasks_store.ProjectTask,
	eval: tasks_store.DependencyEvaluationUI,
	all_tasks: { tasks_store.ProjectTask },
	on_close: () -> (),
}

function M.DependencyResolutionCard(props: DependencyResolutionCardProps): Node
	local mode = ui.use_state("decision" :: "decision" | "redirect" | "waiting" | "proceeded" | "cancelled")
	local t = props.task
	local ev = props.eval
	local version = (t :: any).version

	return ui.presence(function() return mode:get() end, function(m: string): Node
		if m == "redirect" then
			return M.PrerequisitePicker {
				project_id = props.project_id,
				task = t,
				prerequisite_task_id = ev.prerequisiteTaskId,
				required_target_ref = ev.requiredTargetRef,
				all_tasks = props.all_tasks,
				on_back = function() mode:set("decision") end,
				on_close = props.on_close,
			}
		end
		if m == "waiting" or m == "proceeded" or m == "cancelled" then
			local title = if m == "waiting" then "Waiting for a replacement"
				elseif m == "proceeded" then `{t.title} may proceed`
				else `{t.title} cancelled`
			local body = if m == "waiting" then "This task stays queued. You can revisit this decision."
				elseif m == "proceeded" then `Only {t.title} can bypass this prerequisite. Other tasks still wait.`
				else "Other tasks and the target branch are unchanged."
			return surface {
				w_full = true, p = "$space.4", gap = "$space.2", bg = "$surface.raised", border = 1, border_color = "$border.subtle",
				ui.text { title, text_size = "$font.size.sm", weight = "$font.weight.semibold", color = "$text.primary" },
				ui.text { body, text_size = "$font.size.xs", color = "$text.secondary" },
				ui.row {
					justify = "end",
					button { tone = "ghost", size = "xs", on_click = props.on_close, ui.text { "Done", text_size = "$font.size.xs" } },
				},
			}
		end

		local function submit(action: { [string]: any }, next_mode: "waiting" | "proceeded" | "cancelled")
			local ok, req = pcall(tasks_store.resolve_dependency, props.project_id, t.id, ev.prerequisiteTaskId, action, version)
			if ok and req and req.after then
				req:after(function() mode:set(next_mode) end, function() end)
			end
		end

		local function option_row(ic: string, title: string, desc: string, danger: boolean, on_click: () -> ()): Node
			return button {
				tone = "ghost", size = "sm", w_full = true, on_click = on_click,
				ui.row {
					w_full = true, items = "start", gap = "$space.2", py = "$space.1",
					icon { name = ic :: any, size = 15, color = if danger then "$zeron.status.failed" else "$text.primary" },
					ui.column {
						gap = 2, grow = 1, min_w = 0,
						ui.text { title, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = if danger then "$zeron.status.failed" else "$text.primary" },
						ui.text { desc, text_size = "$font.size.xs", color = "$text.tertiary" },
					},
				},
			}
		end

		return surface {
			w_full = true, p = "$space.4", gap = "$space.2", bg = "$surface.raised", border = 1, border_color = "$zeron.status.approval",
			ui.row {
				w_full = true, items = "center", justify = "between",
				ui.text { `{ev.prerequisiteTaskId} → {t.title}`, text_size = "$font.size.xs", color = "$text.tertiary" },
				button { tone = "ghost", size = "xs", on_click = props.on_close, icon { name = "close", size = 14 } },
			},
			ui.text { ev.title, text_size = "$font.size.md", weight = "$font.weight.semibold", color = "$text.primary" },
			ui.text { ev.detail, text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
			option_row("clock-circle", "Wait", "Keep this task queued until its requirement is met.", false, function()
				submit({ kind = "wait" }, "waiting")
			end),
			option_row("git-branch", "Redirect", "Choose a different prerequisite for this task.", false, function()
				mode:set("redirect")
			end),
			option_row("arrow-right", "Proceed anyway", "Waive this requirement for this task only.", false, function()
				submit({ kind = "proceedAnyway" }, "proceeded")
			end),
			option_row("close-circle", `Cancel {t.title}`, "End this task and leave other tasks alone.", true, function()
				submit({ kind = "cancelTask" }, "cancelled")
			end),
		}
	end)
end

return M
