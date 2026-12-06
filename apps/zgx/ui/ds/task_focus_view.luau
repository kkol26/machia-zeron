--!strict
-- Focused task conversation and its configurable outputs.

local tasks_store = require("@account/tasks")
local AgentMark = require("@self/agent_mark")
local Badge = require("@self/badge")
local Button = require("@self/button")
local Icon = require("@self/icon")
local IconButton = require("@self/icon_button").IconButton
local Tabs = require("@self/tabs")
local ModelCarousel = require("@self/model_carousel")
local Surface = require("@self/surface")
local control = require("@self/control")
local seam = require("@self/seam")
local toast = require("@self/toast")
local WorkspaceLayout = require("@self/workspace_layout")

local M = {}

export type PaneLayout = {
	move: (string) -> (),
	split: (string) -> (),
	fill: (boolean) -> (),
	filled: () -> boolean,
	toggle_outputs: () -> (),
	show_outputs: () -> (),
	outputs_open: () -> boolean,
	outputs_visible: () -> boolean,
}

local function focus_state()
	return {
		task = ui.use_state(""),
		candidate = ui.use_state(1),
		view = ui.use_state("implement"),
		outputs_open = ui.use_state(true),
		share = ui.use_state(0.5),
		starting = ui.use_state(false),
		filled = ui.use_state(nil :: string?),
		edge = ui.use_state("right"),
	}
end

export type FocusState = typeof(focus_state())
M.state = focus_state

export type SplitViewProps = {
	state: FocusState,
	task: tasks_store.ProjectTask,
	project_id: string,
	compact: (() -> boolean)?,
	visible: (() -> boolean)?,
	on_close: () -> (),
	on_open_chat: ((chat_id: string) -> ())?,
	thread: ((chat_id: string) -> Node)?,
	chat_actions: ((candidate: () -> tasks_store.CandidateEntry, layout: PaneLayout, compact: State<boolean>) -> Node)?,
	outputs: (candidate: () -> tasks_store.CandidateEntry, layout: PaneLayout) -> Node,
	split_tools: ((candidate: tasks_store.CandidateEntry, edge: string) -> boolean)?,
}

local thread_mode = ui.state("task_focus_thread_mode", "tabbed" :: "tabbed" | "group")

function M.output_label_and_icon(kind: string): (string, Icon.Name)
	for _, option in tasks_store.OUTPUT_OPTIONS do
		if option.key == kind then
			return option.label, option.icon :: Icon.Name
		end
	end
	if string.sub(kind, 1, 7) == "custom:" then
		return string.sub(kind, 8), "widget"
	end
	return kind, "document"
end

local function chat_bubble(
	key_id: string,
	harness: string,
	author: string,
	role_label: string,
	role_tone: "neutral" | "accent" | "success" | "warning" | "danger",
	timestamp_or_meta: string?,
	body_nodes: { Node }
): Node
	local mark = ModelCarousel.harness_to_mark(harness)
	return ui.column {
		id = key_id,
		w_full = true,
		p = "$space.3",
		gap = "$space.2",
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.2",
			ui.row {
				items = "center",
				gap = "$space.2",
				AgentMark {
					label = author,
					mark = mark,
					seed = harness,
					size = 20,
				},
				ui.text {
					author,
					text_size = "$font.size.xs",
					weight = "$font.weight.semibold",
					color = "$text.primary",
				},
				Badge.Badge { label = role_label, tone = role_tone },
			},
			if timestamp_or_meta and timestamp_or_meta ~= ""
				then ui.text { timestamp_or_meta, text_size = "$font.size.xs", color = "$text.tertiary" }
				else nil,
		},
		table.unpack(body_nodes),
	}
end

local function build_implement_nodes(t: tasks_store.ProjectTask, cand: tasks_store.CandidateEntry,
	on_open_chat: ((string) -> ())?, run: (() -> ())?, starting: State<boolean>): { Node }
	local att = cand.attempt
	local body: { Node } = {
		ui.text {
			if t.goal ~= "" then t.goal else "Implement the requested changes and pass verification.",
			text_size = "$font.size.sm",
			color = "$text.primary",
			wrap = true,
		},
	}

	if att then
		if att.branch or att.worktreePath then
			table.insert(body, ui.text {
				`Worktree: {att.branch or att.worktreePath}`,
				text_size = "$font.size.xs",
				color = "$text.tertiary",
				wrap = true,
			})
		end
		if att.diffSummary and att.diffSummary ~= "" then
			table.insert(body, ui.text {
				att.diffSummary,
				text_size = "$font.size.xs",
				color = "$text.secondary",
				wrap = true,
			})
		end
		if att.error and att.error ~= "" then
			table.insert(body, ui.text {
				`Error: {att.error}`,
				text_size = "$font.size.xs",
				color = "$zeron.status.failed",
				wrap = true,
			})
		end
		if att.childChatId and on_open_chat then
			local chat_id = tostring(att.childChatId)
			table.insert(body, ui.row {
				w_full = true,
				justify = "start",
				Button {
					tone = "secondary",
					size = "xs",
					on_click = function()
						on_open_chat(chat_id)
					end,
					ui.text { "Open implementation thread", text_size = "$font.size.xs" },
				},
			})
		end
		local tone = if cand.status == "passed" or cand.status == "completed" then "success"
			elseif cand.status == "failed" then "danger"
			elseif cand.status == "running" or cand.status == "inProgress" then "warning"
			else "accent"
		return { chat_bubble(`impl-{cand.id}`, cand.harness, cand.model, "Implementer", tone, cand.status, body) }
	end

	local model = if cand.model ~= "" then cand.model else cand.harness
	return { Surface {
		id = "task-focus-message", w_full = true, p = "$space.3", gap = "$space.2",
		bg = "$surface.raised", border = 1, border_color = "$border.subtle",
		ui.row {
			w_full = true, gap = "$space.2", items = "center",
			ui.text {
				`Message to {model}`, grow = 1, min_w = 0, truncate = true,
				text_size = "$font.size.xs", color = "$text.secondary",
			},
			if run then Button {
				id = "task-focus-run", label = "Run task", tooltip = "Run task",
				tone = "primary", size = "xs", icon = true, busy = starting, on_click = run,
				Icon { name = "action-play-filled", size = 14 },
			} else nil,
		},
		table.unpack(body),
	} }
end

local function configured_reviewers(t: tasks_store.ProjectTask, cand_idx: number): { tasks_store.ModelSlot }
	local exec = t.execution
	if type(exec) ~= "table" then
		return {}
	end
	if exec.kind == "singleWithReviewCouncil" and type(exec.council) == "table" then
		return exec.council
	elseif exec.kind == "multiImplementationSharedReviewer" and exec.sharedReviewer then
		return { exec.sharedReviewer }
	elseif exec.kind == "implementationReviewPairs" and type(exec.pairs) == "table" then
		local pair = exec.pairs[cand_idx] or exec.pairs[1]
		if pair and pair.reviewer then
			return { pair.reviewer }
		end
	elseif exec.reviewer then
		return { exec.reviewer }
	end
	return {}
end

local function build_review_nodes(t: tasks_store.ProjectTask, cand: tasks_store.CandidateEntry, cand_idx: number): { Node }
	local att = cand.attempt
	local verdicts = if att and type(att.reviewVerdicts) == "table" then att.reviewVerdicts else {}
	local nodes: { Node } = {}

	if #verdicts > 0 then
		for idx, v in verdicts do
			local rev = v.reviewer or {}
			local approved = v.verdict == "approve"
			local body: { Node } = {
				ui.text {
					if v.summary and v.summary ~= "" then v.summary else (if approved then "Approved without blocking findings." else "Changes requested."),
					text_size = "$font.size.sm",
					color = "$text.primary",
					wrap = true,
				},
			}
			for _, issue in (v.blockingIssues or {}) do
				local loc = if issue.line then `{issue.file}:{issue.line}` else (issue.file or "file")
				table.insert(body, ui.column {
					w_full = true,
					p = "$space.2",
					gap = "$space.1",
					bg = "$surface.sunken",
					rounded = "$radius.sm",
					ui.text { `{loc} · {issue.severity or "issue"}`, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$zeron.status.failed" },
					ui.text { issue.message or "", text_size = "$font.size.xs", color = "$text.primary", wrap = true },
					if issue.suggestedFix
						then ui.text { `Fix: {issue.suggestedFix}`, text_size = "$font.size.xs", color = "$text.secondary", wrap = true }
						else nil,
				})
			end
			for _, note in (v.nonBlockingNotes or {}) do
				table.insert(body, ui.text {
					`Note: {note}`,
					text_size = "$font.size.xs",
					color = "$text.tertiary",
					wrap = true,
				})
			end
			table.insert(nodes, chat_bubble(
				`rev-{cand.id}-{idx}`,
				tostring(rev.harness or "claude"),
				tostring(rev.model or rev.harness or "Reviewer"),
				if approved then "Approved" else "Reviewer",
				if approved then "success" else "warning",
				`Iter {v.iteration or idx}`,
				body
			))
		end
		return nodes
	end

	local reviewers = configured_reviewers(t, cand_idx)
	if #reviewers == 0 then
		table.insert(nodes, ui.text {
			"No reviewer assigned to this task.",
			text_size = "$font.size.xs",
			color = "$text.tertiary",
		})
		return nodes
	end

	for idx, r in reviewers do
		table.insert(nodes, chat_bubble(
			`rev-pending-{cand.id}-{idx}`,
			tostring(r.harness or "claude"),
			tostring(r.model or r.harness or "Reviewer"),
			if #reviewers > 1 then "Review Council" else "Reviewer",
			"neutral",
			"Pending CI",
			{
				ui.text {
					"Waiting for implementation + deterministic CI gate before reviewing.",
					text_size = "$font.size.xs",
					color = "$text.tertiary",
					wrap = true,
				},
			}
		))
	end
	return nodes
end

local function build_group_chat_nodes(t: tasks_store.ProjectTask, cand: tasks_store.CandidateEntry, cand_idx: number,
	on_open_chat: ((string) -> ())?, run: (() -> ())?, starting: State<boolean>): { Node }
	local out = build_implement_nodes(t, cand, on_open_chat, run, starting)
	local att = cand.attempt
	if att and type(att.ciResults) == "table" and #att.ciResults > 0 then
		local ci_lines: { Node } = {}
		local all_ok = true
		for _, ci in att.ciResults do
			if not ci.passed then
				all_ok = false
			end
			table.insert(ci_lines, ui.row {
				items = "center",
				gap = "$space.2",
				Badge.Badge {
					label = if ci.passed then "PASS" else "FAIL",
					tone = if ci.passed then "success" else "danger",
				},
				ui.text { ci.command or "check", text_size = "$font.size.xs", color = "$text.primary", wrap = true },
			})
		end
		table.insert(out, chat_bubble(
			`ci-{cand.id}`,
			"opencode",
			"Verification Gate",
			"CI",
			if all_ok then "success" else "danger",
			if all_ok then "All checks passed" else "Checks failed",
			ci_lines
		))
	end
	for _, n in build_review_nodes(t, cand, cand_idx) do
		table.insert(out, n)
	end
	return out
end

function M.output_body(kind: string, t: tasks_store.ProjectTask, cand: tasks_store.CandidateEntry): Node
	local att = cand.attempt
	if kind == "video" or kind == "image" then
		local title = if kind == "video" then "Video output" else "Image output"
		local desc = if kind == "video"
			then "Requested in Model Settings. Walkthrough recordings / verification clips produced by the implementer appear here."
			else "Requested in Model Settings. Screenshots and visual renders produced by the implementer appear here."
		return Surface {
			w_full = true,
			p = "$space.4",
			gap = "$space.2",
			bg = "$surface.raised",
			border = 1,
			border_color = "$border.subtle",
			ui.row {
				items = "center",
				gap = "$space.2",
				Icon { name = if kind == "video" then "action-play" else "gallery", size = 16 },
				ui.text { title, text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
				Badge.Badge { label = "Configured", tone = "accent" },
			},
			ui.text { desc, text_size = "$font.size.xs", color = "$text.tertiary", wrap = true },
		}
	elseif kind == "diff" then
		local touched = t.touchedPaths or {}
		local expected = t.expectedPaths or {}
		return Surface {
			w_full = true,
			p = "$space.4",
			gap = "$space.2",
			bg = "$surface.raised",
			border = 1,
			border_color = "$border.subtle",
			ui.text { "Diff & changed files", text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
			ui.text {
				if att and att.diffSummary and att.diffSummary ~= "" then att.diffSummary else "No diff summary recorded yet.",
				text_size = "$font.size.xs",
				color = "$text.secondary",
				wrap = true,
			},
			if #touched > 0
				then ui.text { `Touched: {table.concat(touched, ", ")}`, text_size = "$font.size.xs", color = "$text.primary", wrap = true }
				elseif #expected > 0 then ui.text { `Expected: {table.concat(expected, ", ")}`, text_size = "$font.size.xs", color = "$text.tertiary", wrap = true }
				else nil,
		}
	elseif kind == "ci_logs" then
		local ci_list = if att and type(att.ciResults) == "table" then att.ciResults else {}
		if #ci_list == 0 then
			return Surface {
				w_full = true,
				p = "$space.4",
				gap = "$space.2",
				bg = "$surface.raised",
				border = 1,
				border_color = "$border.subtle",
				ui.text { "Output from verification commands will appear here after the checks run.", text_size = "$font.size.xs", color = "$text.tertiary", wrap = true },
			}
		end
		local cards: { Node } = {}
		for idx, ci in ci_list do
			table.insert(cards, Surface {
				key = `ci-out-{idx}`,
				w_full = true,
				p = "$space.3",
				gap = "$space.1",
				bg = "$surface.raised",
				border = 1,
				border_color = "$border.subtle",
				ui.row {
					w_full = true,
					items = "center",
					justify = "between",
					ui.text { ci.command or "command", text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.primary", wrap = true },
					Badge.Badge {
						label = if ci.passed then "Passed" else `Exit {ci.exitCode or "?"}`,
						tone = if ci.passed then "success" else "danger",
					},
				},
				if ci.stdoutTail and ci.stdoutTail ~= ""
					then ui.text { ci.stdoutTail, text_size = "$font.size.xs", color = "$text.secondary", wrap = true }
					else nil,
				if ci.stderrTail and ci.stderrTail ~= ""
					then ui.text { ci.stderrTail, text_size = "$font.size.xs", color = "$zeron.status.failed", wrap = true }
					else nil,
			})
		end
		return ui.column { w_full = true, gap = "$space.2", table.unpack(cards) }
	end

	local label = M.output_label_and_icon(kind)
	return Surface {
		w_full = true,
		p = "$space.4",
		gap = "$space.2",
		bg = "$surface.raised",
		border = 1,
		border_color = "$border.subtle",
		ui.text { label, text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
		ui.text { "Custom output deliverable configured in Model Settings.", text_size = "$font.size.xs", color = "$text.tertiary", wrap = true },
	}
end

local HEADER_HEIGHT = 38
local DIVIDER_SIZE = 2 * seam.REACH

local function rule(): Node
	return ui.div { w_full = true, h = 1, shrink = 0, bg = "$zeron.inset.edge" }
end

M.SplitView = ui.component(function(props: SplitViewProps): Node
	local t = props.task
	local candidates = tasks_store.candidates_of(t)
	local state = props.state
	local active_tab = state.view
	local outputs_open, filled, edge = state.outputs_open, state.filled, state.edge
	local candidate_idx = state.candidate
	local status = tasks_store.status_kind(t)
	local show_review = tasks_store.has_review(t)

	if state.task:peek() ~= t.id then
		ui.batch(function()
			state.task:set(t.id)
			candidate_idx:set(1)
			active_tab:set("implement")
			outputs_open:set(true)
			state.share:set(0.5)
			state.starting:set(false)
			filled:set(nil)
			edge:set("right")
		end)
	end
	local function run_task()
		if state.starting:peek() then return end
		state.starting:set(true)
		tasks_store.approve_proposal(props.project_id, nil, { t.id }, false):after(function()
			if state.task:peek() == t.id then state.starting:set(false) end
		end, function(err: any)
			if state.task:peek() == t.id then state.starting:set(false) end
			toast.show { title = "Could not run task", body = tostring(err), tone = "danger" }
		end)
	end
	local run = if status == "proposed" then run_task else nil
	if not show_review and active_tab:peek() == "review" then active_tab:set("implement") end
	local function selected(): number
		return math.clamp(candidate_idx:get(), 1, #candidates)
	end
	local function candidate(): tasks_store.CandidateEntry
		return candidates[selected()]
	end
	local function visible(): boolean
		return not props.visible or props.visible()
	end
	local function stacked(): boolean
		return (props.compact ~= nil and props.compact()) or edge:get() == "top" or edge:get() == "bottom"
	end
	local function split_visible(): boolean
		return outputs_open:get() and filled:get() == nil
	end
	local function toggle_outputs()
		ui.batch(function()
			if filled:peek() ~= "chat" then outputs_open:toggle() end
			filled:set(nil)
		end)
	end
	local workspace_layout = WorkspaceLayout.bind {
		move_tools = function(side) edge:set(side) end,
		set_open = function(open) outputs_open:set(open) end,
		is_open = function() return outputs_open:get() end,
		fill_chat = function(fill) filled:set(if fill then "chat" else nil) end,
		fill_tools = function(fill) filled:set(if fill then "outputs" else nil) end,
		chat_filled = function() return filled:get() == "chat" end,
		tools_filled = function() return filled:get() == "outputs" end,
		split_tools = function(side)
			return if props.split_tools then props.split_tools(candidate(), side) else false
		end,
	}
	local function layout(pane: string): PaneLayout
		local chat = pane == "chat"
		return {
			move = if chat then workspace_layout.move_chat else workspace_layout.move_tools,
			split = workspace_layout.split,
			fill = if chat then workspace_layout.fill_chat else workspace_layout.fill_tools,
			filled = if chat then workspace_layout.chat_filled else workspace_layout.tools_filled,
			toggle_outputs = toggle_outputs,
			show_outputs = function()
				if filled:peek() == "chat" then filled:set(nil) end
				outputs_open:set(true)
			end,
			outputs_open = function() return outputs_open:get() end,
			outputs_visible = function() return outputs_open:get() and not workspace_layout.chat_filled() end,
		}
	end

	local thread_tabs: { Tabs.Option } = { { value = "implement", label = "Implement" } }
	if show_review then
		table.insert(thread_tabs, { value = "review", label = "Review" })
	end

	local function close_drawer(id: string): Node
		return IconButton {
			id = id, icon = "close", label = "Close task drawer", size = "sm",
			tooltip_side = "bottom", on_click = props.on_close,
		}
	end

	local function thread_pane(): Node
		local compact = ui.use_state(false)
		return ui.column {
			id = "task-focus-thread",
			grow = function() return if split_visible() then 1 - state.share:get() else 1 end,
			basis = 0, min_w = 0, min_h = 0,
			hidden = function() return filled:get() == "outputs" end,
			on_resize = function(size) compact:set(size.w > 0 and size.w < 430) end,
			ui.row {
				id = "task-focus-chat-header", h = HEADER_HEIGHT, w_full = true, shrink = 0,
				px = "$space.2", gap = "$space.2", items = "center",
				close_drawer("task-focus-close"),
				ModelCarousel.Header { candidates = candidates, selected = selected, on_select = function(i) candidate_idx:set(i) end },
				ui.text { t.title, grow = 1, min_w = 0, truncate = true, text_size = "$font.size.sm", weight = "$font.weight.semibold" },
				if props.chat_actions then props.chat_actions(candidate, layout("chat"), compact) else nil,
			},
			rule(),
			ui.row {
				w_full = true, shrink = 0, items = "center", justify = "between", px = "$space.2", py = "$space.1",
				ui.show(function() return thread_mode:get() == "tabbed" end,
					Tabs { value = active_tab, options = thread_tabs, look = "pill", size = "sm", label = "Task threads" }),
				ui.show(function() return thread_mode:get() == "group" end,
					ui.text { "Group chat (all models)", text_size = "$font.size.xs", color = "$text.secondary" }),
				Button {
					tone = "ghost", size = "xs",
					on_click = function() thread_mode:set(if thread_mode:peek() == "group" then "tabbed" else "group") end,
					ui.row {
						items = "center", gap = "$space.1",
						Icon { name = function() return if thread_mode:get() == "group" then "split-columns" else "users-group-rounded" end, size = 13 },
						ui.text { function() return if thread_mode:get() == "group" then "Tabbed" else "Group chat" end, text_size = "$font.size.xs" },
					},
				},
			},
			rule(),
			ui.presence(function(): string
				if not visible() then return "" end
				return thread_mode:get() .. "/" .. active_tab:get() .. "/" .. selected()
			end, function(key: string): Node
				if key == "" then return ui.div {} end
				local cand, idx = candidate(), selected()
				local mode, tab = thread_mode:peek(), active_tab:peek()
				local attempt = cand.attempt
				local chat = attempt and attempt.childChatId
				local implementation = mode == "tabbed" and tab == "implement"
				if implementation and chat and chat ~= "" and props.thread then
					return props.thread(tostring(chat))
				end
				local nodes = if mode == "group" then build_group_chat_nodes(t, cand, idx, props.on_open_chat, run, state.starting)
					elseif tab == "review" then build_review_nodes(t, cand, idx)
					else build_implement_nodes(t, cand, props.on_open_chat, run, state.starting)
				return ui.column {
					w_full = true, grow = 1, min_h = 0,
					ui.scroll {
						w_full = true, grow = 1, min_h = 0,
						ui.column { w_full = true, px = "$space.2", py = "$space.3", gap = "$space.2", table.unpack(nodes) },
					},
				}
			end, { w_full = true, grow = 1, min_h = 0 }),
		}
	end

	local function outputs_pane(): Node
		return ui.column {
			id = "task-focus-outputs",
			grow = function() return if split_visible() then state.share:get() else 1 end,
			basis = 0, min_w = 0, min_h = 0,
			hidden = function() return not outputs_open:get() or filled:get() == "chat" end,
			ui.show(function() return filled:get() == "outputs" end, close_drawer("task-focus-close-filled")),
			props.outputs(candidate, layout("outputs")),
			ui.presence(function()
				local attempt = candidate().attempt
				return if attempt and (status == "needsHumanReview" or #(t.attempts or {}) > 1) then attempt.id else ""
			end, function(attempt_id: string): Node
				if attempt_id == "" then return ui.div {} end
				local chosen = t.selectedAttemptId == attempt_id
				local label = if chosen then "Selected" else "Select & merge"
				return ui.row {
					w_full = true, justify = "end", p = "$space.2",
					Button {
						label = label,
						tone = if chosen then "secondary" else "primary", size = "xs",
						on_click = function() tasks_store.select_attempt(props.project_id, t.id, candidate().id) end,
						ui.text { label, text_size = "$font.size.xs" },
					},
				}
			end),
		}
	end

	return ui.presence(function() return edge:get() end, function(side: string): Node
		local outputs_first = side == "left" or side == "top"
		local split = ui.ref()
		local divider = seam.share_input(state.share, stacked, function() return outputs_first end, function(vertical)
			local span = if vertical then split.height else split.width
			return (span or 0) - DIVIDER_SIZE
		end)
		local divider_props: { [any]: any } = {
			label = "Resize task outputs", hover = { bg = "$hover" },
			id = "task-focus-divider", shrink = 0, items = "center", justify = "center", pointer_events = "auto",
			hidden = function() return not split_visible() end,
			w = function() return if stacked() then "100%" else DIVIDER_SIZE end,
			h = function() return if stacked() then DIVIDER_SIZE else "100%" end,
			cursor = function() return if stacked() then "row_resize" else "col_resize" end,
			focusable = true, focus = control.ring,
			ui.div {
				bg = "$zeron.inset.edge", pointer_events = "none",
				w = function() return if stacked() then "100%" else 1 end,
				h = function() return if stacked() then 1 else "100%" end,
			},
		}
		for key, value in divider_props do divider[key] = value end
		return ui.div {
			ref = split, w_full = true, h_full = true, min_h = 0, min_w = 0, items = "stretch",
			direction = function(): Direction return if stacked() then "column" else "row" end,
			on_key = function(e): boolean
				if e.key == "Escape" and not e.shift and not e.cmd and not e.alt and not e.ctrl then
					props.on_close()
					return true
				end
				return false
			end,
			if outputs_first then outputs_pane() else thread_pane(),
			ui.div(divider),
			if outputs_first then thread_pane() else outputs_pane(),
		}
	end, { w_full = true, h_full = true, min_h = 0, min_w = 0 })
end)

return M
