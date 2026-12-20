--!strict
-- Focused task conversation and its configurable outputs.

local tasks_store = require("@account/tasks")
local AgentMark = require("@self/agent_mark")
local Badge = require("@self/badge")
local Button = require("@self/button")
local TaskContext = require("@self/task_context")
local TaskWorkflows = require("@self/task_workflows")
local TextField = require("@self/text_field")
local Icon = require("@self/icon")
local IconButton = require("@self/icon_button").IconButton
local Select = require("@self/select")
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
		workflow = ui.use_state(0),
		pick = ui.use_state(""),
		comparing = ui.use_state(false),
		choosing = ui.use_state(false),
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
	thread: ((chat_id: string, recipient: string?, read_only: boolean?, steer_stage: ((string) -> any)?) -> Node)?,
	docked: boolean?,
	provider_logos: (({ tasks_store.CandidateEntry }) -> Node?)?,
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

	if run then
		table.insert(body, ui.text {
			tasks_store.assignment_preview(t), text_size = "$font.size.xs", wrap = true, color = "$text.secondary",
		})
	end
	if att then
		local base = tasks_store.short_rev((att :: any).baseRevision)
		if base then
			table.insert(body, ui.text {
				`Base revision {base}`,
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
					bg = "$surface.base",
					border = 1,
					border_color = "$border.subtle",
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
	local tracks = TaskWorkflows.resolve(t, candidates)
	local authored = #tracks > 0
	local compare_count = 0
	local track_options: { Select.Option } = {}
	local providers: { tasks_store.CandidateEntry } = {}
	local chosen_candidate: tasks_store.CandidateEntry? = nil
	for _, entry in candidates do
		if entry.id == t.selectedAttemptId then chosen_candidate = entry end
	end
	for _, item in tracks do
		compare_count += #item.candidates
		table.insert(track_options, { value = item.id, label = item.name })
		for _, index in item.candidates do table.insert(providers, candidates[index]) end
	end

	if state.task:peek() ~= t.id then
		ui.batch(function()
			state.task:set(t.id)
			candidate_idx:set(1)
			active_tab:set("implement")
			state.workflow:set(if tracks[1] then tracks[1].id else 0)
			state.pick:set("")
			state.comparing:set(false)
			state.choosing:set(false)
			outputs_open:set(not props.docked)
			state.share:set(0.5)
			state.starting:set(false)
			filled:set(nil)
			edge:set("right")
		end)
	end
	local function run_task()
		if state.starting:peek() then return end
		state.starting:set(true)
		tasks_store.approve_proposal(props.project_id, nil, { t.id }, false, { [t.id] = (t :: any).version or 0 }):after(function()
			if state.task:peek() == t.id then state.starting:set(false) end
		end, function(err: any)
			if state.task:peek() == t.id then state.starting:set(false) end
			toast.show { title = "Could not run task", body = tostring(err), tone = "danger" }
		end)
	end
	local run = if status == "proposed" then run_task else nil
	if not authored and not show_review and active_tab:peek() == "review" then active_tab:set("implement") end
	local function track(): TaskWorkflows.Track?
		for _, item in tracks do
			if item.id == state.workflow:get() then return item end
		end
		return tracks[1]
	end
	local function selected(): number
		local index = math.clamp(candidate_idx:get(), 1, #candidates)
		local active = track()
		if active and not table.find(active.candidates, index) then
			return active.candidates[1] or index
		end
		return index
	end
	local function candidate(): tasks_store.CandidateEntry
		local active = track()
		if active and #active.candidates == 0 then
			return { id = `workflow-{active.id}`, label = active.name, model = "", harness = "codex" }
		end
		return candidates[selected()]
	end
	local function picked(): tasks_store.CandidateEntry?
		local id = state.pick:get()
		for _, entry in candidates do
			if entry.id == id and TaskWorkflows.can_choose(t, entry) then return entry end
		end
		return nil
	end
	local function choose(entry: tasks_store.CandidateEntry)
		if state.choosing:peek() or not TaskWorkflows.can_choose(t, entry) then return end
		state.choosing:set(true)
		tasks_store.select_attempt(props.project_id, t.id, entry.id, (t :: any).version, entry.attempt.candidateRevision):after(function()
			if state.task:peek() ~= t.id then return end
			state.choosing:set(false)
			state.pick:set("")
			if props.docked then outputs_open:set(true) end
		end, function(err: any)
			if state.task:peek() ~= t.id then return end
			state.choosing:set(false)
			if string.find(tostring(err), "stale_version", 1, true) then pcall(tasks_store.list, props.project_id) end
			toast.show { title = "Could not select implementation", body = tostring(err), tone = "danger" }
		end)
	end
	local function visible(): boolean
		return not props.visible or props.visible()
	end
	local function stacked(): boolean
		return props.docked == true or (props.compact ~= nil and props.compact()) or edge:get() == "top" or edge:get() == "bottom"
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

	local function comparison(): Node
		local rows: { Node } = {}
		for _, item in tracks do
			for _, index in item.candidates do
				local entry = candidates[index]
				local attempt = entry.attempt
				local ready = TaskWorkflows.can_choose(t, entry)
				local function checked(): boolean
					local pending = picked()
					return if pending then pending.id == entry.id else t.selectedAttemptId == entry.id
				end
				local label = if attempt and attempt.status == "passed" and not ready
					then "Passed" else entry.status or "Pending"
				table.insert(rows, ui.row {
					w_full = true, items = "center", gap = "$space.2", px = "$space.2", py = "$space.1",
					bg = function() return if checked() then "$hover" else "$surface.raised" end,
					ui.column {
						grow = 1, min_w = 0,
						ui.text { entry.label, text_size = "$font.size.sm", truncate = true },
						ui.text { item.name .. " · " .. label, text_size = "$font.size.xs", color = "$text.secondary", truncate = true },
					},
					Button {
						size = "xs", tone = "ghost", label = `Inspect {entry.label}`,
						on_click = function()
							ui.batch(function()
								state.workflow:set(item.id)
								active_tab:set(item.implementation or (item.stages[1] and item.stages[1].id) or "")
								candidate_idx:set(index)
							end)
						end,
						"Inspect",
					},
					ui.div {
						id = `task-compare-{entry.id}`, role = "radio", checked = checked,
						label = `Choose {entry.label} · {item.name}`, focusable = ready, disabled = not ready, focus = control.ring,
						w = 24, h = 24, items = "center", justify = "center",
						on_click = if ready then function() state.pick:set(entry.id) end else nil,
						on_key = if ready then function(e)
							if e.key ~= "Space" and e.key ~= "Enter" then return false end
							state.pick:set(entry.id)
							return true
						end else nil,
						ui.div {
							w = 16, h = 16, rounded = "$radius.full", border = 1, items = "center", justify = "center",
							border_color = function() return if checked() then "$zeron.check.on" else "$zeron.check.edge" end,
							ui.show(checked, ui.div { w = 6, h = 6, rounded = "$radius.full", bg = "$zeron.check.on" }),
						},
					},
				})
			end
		end
		return ui.column {
			id = "task-comparison", role = "radiogroup", label = "Choose one implementation",
			w_full = true, shrink = 0, px = "$space.2", gap = "$space.1",
			ui.text { "Choose one implementation", text_size = "$font.size.xs", color = "$text.secondary" },
			ui.scroll {
				w_full = true, max_h = 180,
				ui.column { w_full = true, gap = "$zeron.space.hair", table.unpack(rows) },
			},
		}
	end

	local function stage_pane(active: TaskWorkflows.Track): Node
		local options: { Tabs.Option } = {}
		for _, stage in active.stages do
			table.insert(options, { value = stage.id, label = stage.name })
		end
		local function current_stage(): tasks_store.ResolvedSdlcStage?
			local id = active_tab:get()
			for _, stage in active.stages do
				if stage.id == id then return stage end
			end
			return active.stages[1]
		end
		local stage = current_stage()
		if stage and stage.id ~= active_tab:peek() then
			active_tab:set(active.implementation or stage.id)
		end
		return ui.column {
			w_full = true, grow = 1, min_h = 0,
			ui.row {
				id = "task-workflow-navigation", w_full = true, shrink = 0, h = 33,
				items = "center", px = "$space.2", gap = "$space.2",
				if #tracks > 1 then Select {
					value = state.workflow, options = track_options, name = "Workflow track", size = "sm", w = 112,
					on_change = function()
						local next_track = track()
						if next_track then
							active_tab:set(next_track.implementation or (next_track.stages[1] and next_track.stages[1].id) or "")
							candidate_idx:set(next_track.candidates[1] or 1)
						end
					end,
				} else nil,
				ui.scroll_x {
					grow = 1, min_w = 0, h = 33,
					Tabs { value = active_tab, options = options, look = "underline", size = "sm", label = "Workflow stages" },
				},
			},
			ui.presence(function(): string
				if not visible() then return "" end
				local stage = current_stage()
				return if stage then stage.id else ""
			end, function(key: string): Node
				local stage = current_stage()
				if key == "" or not stage then return ui.div {} end
				local primary = active.implementation == stage.id
				local attempts: { Tabs.Option } = {}
				if primary then
					for _, index in active.candidates do
						local item = candidates[index]
						table.insert(attempts, { value = index, label = item.label })
					end
				end
				local function attempt_trace(): Node
				local cand = candidate()
				local stage_candidate = cand.attempt
				local trace = stage_candidate and stage_candidate.stageTraces and stage_candidate.stageTraces[stage.id]
				local agents = if trace then trace.agents or {} else {}
				local agent_tabs: { Tabs.Option } = {}
				for index, agent in agents do
					table.insert(agent_tabs, { value = index, label = agent.model.model ~= "" and agent.model.model or agent.model.harness })
				end
				local agent_index = ui.use_state(math.max(1, #agents))
				local function conversation(): Node
					local agent = agents[agent_index:get()]
					local chat = if agent then agent.chatId
						elseif primary and stage_candidate and not stage_candidate.stageTraces then stage_candidate.childChatId
						else nil
					if chat and chat ~= "" and props.thread then
						local model = if agent then agent.model.model else cand.model
						if model == "" then model = if agent then agent.model.harness else cand.harness end
						local read_only = stage.kind == "work" and stage_candidate.stageTraces ~= nil
							and (stage_candidate.status ~= "running" or stage_candidate.activeStageId ~= stage.id
								or (t :: any).stopIntent ~= nil)
						local function revise(instructions: string): any
							return ui.call("tasks.revise_stage", {
								projectId = props.project_id, taskId = t.id, expectedVersion = (t :: any).version,
								revision = { attemptId = cand.id, stageId = stage.id, instructions = instructions },
							})
						end
						local steer = if not read_only and stage.kind == "work" and stage_candidate.stageTraces then revise else nil
						local thread = props.thread(chat, `To {model} · {cand.label}`, read_only, steer)
						if not read_only or not TaskWorkflows.can_choose(t, cand) or not stage_candidate.baseRevision then
							return thread
						end
						local draft = ui.state(`task-stage-revision-{chat}`, "")
						local submitting = ui.use_state(false)
						return ui.column {
							w_full = true, grow = 1, min_h = 0,
							thread,
							ui.row {
								id = "task-stage-revision", w_full = true, shrink = 0, items = "center", p = "$space.2", gap = "$space.2",
								ui.div { grow = 1, min_w = 0, TextField { value = draft, placeholder = "Ask for a change…" } },
								Button {
									size = "sm", tone = "secondary",
									disabled = function() return submitting:get() or not string.find(draft:get(), "%S") end,
									on_click = function()
										if submitting:peek() then return end
										submitting:set(true)
										revise(draft:peek()):after(function()
											draft:set("")
											submitting:set(false)
										end, function(err: any)
											submitting:set(false)
											toast.show { title = "Could not request change", body = tostring(err), tone = "danger" }
										end)
									end,
									"Request revision",
								},
							},
						}
					end
					local nodes: { Node } = {}
					for _, check in (trace and trace.checks) or {} do
						table.insert(nodes, ui.text {
							`{if check.passed then "Passed" else "Failed"} · {check.command}`,
							text_size = "$font.size.sm", wrap = true,
						})
						local output = table.concat({ check.stdoutTail or "", check.stderrTail or "" }, "\n"):match("^%s*(.-)%s*$")
						if output and output ~= "" then
							table.insert(nodes, ui.text { output, text_size = "$font.size.xs", color = "$text.secondary", wrap = true })
						end
					end
					if #nodes == 0 then
						if primary and run then
							nodes = build_implement_nodes(t, cand, props.on_open_chat, run, state.starting)
						else
							table.insert(nodes, ui.text {
								"No activity recorded for this stage yet.", text_size = "$font.size.sm", color = "$text.secondary",
							})
						end
					end
					return ui.scroll { w_full = true, grow = 1, min_h = 0, ui.column { w_full = true, p = "$space.3", gap = "$space.2", table.unpack(nodes) } }
				end
				return ui.column {
					w_full = true, grow = 1, min_h = 0,
					if #agent_tabs > 1 then ui.scroll_x {
						w_full = true, h = 31, shrink = 0,
						Tabs { value = agent_index, options = agent_tabs, look = "pill", size = "sm", label = "Stage agents", inset = "$space.2" },
					} else nil,
					ui.presence(function() return tostring(agent_index:get()) end, conversation, { w_full = true, grow = 1, min_h = 0 }),
				}
				end
				return ui.column {
					id = "task-stage-content", w_full = true, grow = 1, min_h = 0,
					if #attempts > 1 then ui.scroll_x {
						w_full = true, h = 31, shrink = 0,
						Tabs { value = candidate_idx, options = attempts, look = "pill", size = "sm", label = "Parallel attempts", inset = "$space.2" },
					} else nil,
					ui.presence(function() return candidate().id end, attempt_trace, { w_full = true, grow = 1, min_h = 0 }),
				}
			end, { w_full = true, grow = 1, min_h = 0 }),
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
				pl = "$space.3", pr = "$space.2", gap = "$space.2", items = "center",
				if authored then nil else ModelCarousel.Header { candidates = candidates, selected = selected, on_select = function(i) candidate_idx:set(i) end },
				if authored and props.provider_logos then props.provider_logos(providers) else nil,
				ui.text { t.title, grow = 1, min_w = 0, truncate = true, text_size = "$font.size.sm", weight = "$font.weight.semibold" },
				if authored then IconButton {
					id = "task-compare", size = "sm", tone = "normal", icon = "file-diff",
					label = `Compare implementations ({compare_count})`, tooltip_side = "bottom", lit = state.comparing,
					on_click = function() state.comparing:toggle() end,
				} else nil,
				if authored then ui.presence(function() return if picked() then "choose" else "idle" end, function(kind): Node
					if kind == "choose" then
						return Button {
							id = "task-confirm-implementation", size = "xs", tone = "primary",
							disabled = function() return state.choosing:get() end,
							on_click = function()
								local entry = picked()
								if entry then choose(entry) end
							end,
							ui.text { function()
								local entry = picked()
								return if entry then `Use {entry.label}` else "Use implementation"
							end,
								max_w = 130, truncate = true, text_size = "$font.size.xs" },
						}
					end
					return if chosen_candidate then ui.text {
						`Selected · {chosen_candidate.label}`, max_w = 135, truncate = true,
						text_size = "$font.size.xs", color = "$text.secondary",
					} else ui.div {}
				end) else nil,
				if props.chat_actions then props.chat_actions(candidate, layout("chat"), compact) else nil,
			},
			rule(),
			if authored then ui.show(state.comparing, comparison()) else nil,
			if authored then ui.presence(function()
				local active = track()
				return if active then tostring(active.id) else ""
			end, function(): Node
				local active = track()
				return if active then stage_pane(active) else ui.div {}
			end,
				{ w_full = true, grow = 1, min_h = 0 }) else nil,
			if not authored then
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
			} else nil,
			if not authored then rule() else nil,
			if not authored then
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
					return props.thread(tostring(chat), nil, nil, nil)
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
			end, { w_full = true, grow = 1, min_h = 0 }) else nil,
		}
	end

	local function outputs_pane(): Node
		return ui.column {
			id = "task-focus-outputs",
			grow = function() return if split_visible() then state.share:get() else 1 end,
			basis = 0, min_w = 0, min_h = 0,
			hidden = function() return not outputs_open:get() or filled:get() == "chat" end,
			props.outputs(candidate, layout("outputs")),
			TaskContext { task = t, on_open_chat = props.on_open_chat },
			if (t :: any).stopIntent and (t :: any).stopIntent.state == "paused" then
				ui.presence(function() return t.id end, function(): Node
					local goal = ui.use_state(t.goal)
					local saving = ui.use_state(false)
					return ui.column {
						w_full = true, p = "$space.2", gap = "$space.2",
						ui.text { t.managerNote or "Paused. Changes will go to the next attempt.", wrap = true, text_size = "$font.size.xs" },
						TextField { value = goal, placeholder = "Instructions for next attempt" },
						ui.row {
							gap = "$space.2",
							Button {
								size = "xs", label = "Save instructions",
								disabled = function() return saving:get() or goal:get() == t.goal or not string.find(goal:get(), "%S") end,
								on_click = function()
									saving:set(true)
									tasks_store.update(t.projectId, t.id, { goal = goal:peek(), expectedVersion = (t :: any).version }):after(function()
										saving:set(false)
									end, function(err: any)
										saving:set(false)
										toast.show { title = "Refresh before editing", body = tostring(err), tone = "danger" }
									end)
								end,
								ui.text { "Save instructions", text_size = "$font.size.xs" },
							},
							Button {
								size = "xs", label = "Resume",
								disabled = function() return saving:get() or goal:get() ~= t.goal end,
								on_click = function() tasks_store.resume(t.projectId, t.id, (t :: any).version) end,
								ui.text { "Resume", text_size = "$font.size.xs" },
							},
						},
					}
				end)
			else nil,
			ui.presence(function()
				if authored then return t.selectedAttemptId or "" end
				local attempt = candidate().attempt
				return if attempt and (status == "needsHumanReview" or #(t.attempts or {}) > 1) then attempt.id else ""
			end, function(attempt_id: string): Node
				if attempt_id == "" then return ui.div {} end
				local cand = candidate()
				for _, entry in candidates do
					if entry.id == attempt_id then cand = entry; break end
				end
				local attempt = cand.attempt
				local saving = ui.use_state(false)
				local select_error = ui.use_state(nil :: string?)
				local uncertain = ui.use_state(nil :: string?)
				local chosen = t.selectedAttemptId == attempt_id
				local rev = tasks_store.short_rev(attempt and (attempt :: any).candidateRevision)
				local target_ref = if type((t :: any).targetRef) == "string" and (t :: any).targetRef ~= "" then (t :: any).targetRef else "main"
				local selected_rev = tasks_store.short_rev((t :: any).selectedCandidateRevision)
				local att_status = if attempt and type(attempt.status) == "string" then string.lower(attempt.status) else ""
				local superseded = attempt and (attempt :: any).superseded == true
				local failed = att_status == "failed"
				local uncaptured = rev == nil and not failed and not superseded
				local is_missing = attempt == nil
				local version = (t :: any).version
				local checkKey = `{t.id}/{version}/{if attempt then attempt.id else ""}`

				local status_icon = "git-commit"
				local status_text = `Choose this result. Dependent tasks still wait for {target_ref}.`
				local status_color = "$text.secondary"
				local action_label: string? = "Select candidate"
				local action_tone: any = "primary"
				local action_fn: (() -> ())? = function()
					if saving:peek() or not attempt then return end
					saving:set(true)
					select_error:set(nil)
					local ok, req = pcall(
						tasks_store.select_attempt,
						props.project_id,
						t.id,
						attempt.id,
						version,
						(attempt :: any).candidateRevision
					)
					if ok and req and req.after then
						req:after(function()
							saving:set(false)
						end, function(err: any)
							saving:set(false)
							select_error:set(tostring(err))
						end)
					else
						saving:set(false)
						if not ok then select_error:set(tostring(req)) end
					end
				end

				if saving:get() then
					status_icon = "status-working"
					status_text = "Saving selection…"
					action_label = nil
				elseif chosen and attempt then
					status_icon = "clock-circle"
					status_text = `Waiting for integration on {target_ref}.`
					status_color = "$zeron.status.approval"
					action_label = nil
					local integration = (t :: any).integrationStatus
					if type(integration) == "table" and integration.kind == "integrated" then
						status_text = `Integrated on {target_ref}.`
						status_icon = "git-commit"
					elseif (attempt :: any).baseRevision and not superseded and status == "needsHumanReview" and not (t :: any).stopIntent then
						local commands = table.clone(((t :: any).verification or {}).commands or {})
						for _, result in (attempt.ciResults or {}) do
							if not table.find(commands, result.command) then table.insert(commands, result.command) end
						end
						local verified = version ~= nil and (attempt :: any).verifiedVersion == version
						local started = (attempt :: any).deliveryStartedAt ~= nil
						action_label = if started then "Reconcile" elseif verified then "Approve and integrate" else "Verify candidate"
						status_text = if started then `Confirm delivery on {target_ref}.`
							elseif verified then `Ready for {target_ref} · {if #commands == 0 then "No checks requested" else "Checks passed"}`
							elseif #commands == 0 then "Confirm the target and revision. No checks requested."
							else "Run locally in a disposable checkout · " .. table.concat(commands, " · ")
						action_fn = function()
							if saving:peek() then return end
							saving:set(true)
							select_error:set(nil)
							tasks_store.deliver({
								projectId = props.project_id, taskId = t.id, expectedVersion = version,
								revision = (attempt :: any).candidateRevision, target = target_ref,
								commands = commands, integrate = verified, retryUnknown = uncertain:peek() == checkKey,
							}):after(function()
								saving:set(false)
							end, function(err: any)
								saving:set(false)
								uncertain:set(if string.find(tostring(err), "unknown_effect", 1, true) then checkKey else nil)
								toast.show { title = "Candidate needs attention", body = tostring(err), tone = "danger" }
							end)
						end
					end
				elseif is_missing then
					status_icon = "info-circle"
					status_text = "This result is no longer available."
					status_color = "$zeron.status.approval"
					action_label = "Refresh task"
					action_tone = "secondary"
					action_fn = function() pcall(tasks_store.list, props.project_id) end
				elseif superseded then
					status_icon = "restart"
					status_text = "A newer attempt replaced this result."
					status_color = "$zeron.status.approval"
					action_label = nil
				elseif failed then
					status_icon = "close-circle"
					status_text = "This attempt failed its checks."
					status_color = "$zeron.status.failed"
					action_label = nil
				elseif uncaptured then
					status_icon = "info-circle"
					status_text = (attempt and attempt.error) or "No revision was captured for this attempt."
					status_color = "$zeron.status.approval"
					action_label = nil
				elseif t.selectedAttemptId ~= nil and selected_rev ~= nil then
					status_icon = "info-circle"
					status_text = `Candidate · {selected_rev} remains selected.`
					status_color = "$accent"
				end

				local err_msg = select_error:get()
				if err_msg then
					if string.find(err_msg, "stale_version", 1, true) then
						status_icon = "refresh"
						status_text = "The task changed. Refresh before choosing."
						status_color = "$zeron.status.approval"
						action_label = "Refresh task"
						action_tone = "secondary"
						action_fn = function()
							select_error:set(nil)
							pcall(tasks_store.list, props.project_id)
						end
					elseif string.find(err_msg, "upgrade_required", 1, true) then
						status_icon = "info-circle"
						status_text = "Update Machia to select this result safely."
						status_color = "$zeron.status.approval"
						action_label = nil
					elseif string.find(err_msg, "missing_revision", 1, true) then
						status_icon = "info-circle"
						status_text = "This result is no longer available."
						status_color = "$zeron.status.approval"
						action_label = "Refresh task"
						action_tone = "secondary"
						action_fn = function()
							select_error:set(nil)
							pcall(tasks_store.list, props.project_id)
						end
					else
						status_icon = "wifi-off"
						status_text = "Selection unconfirmed. Reconnect and check."
						status_color = "$zeron.status.approval"
						action_label = "Check status"
						action_tone = "secondary"
						action_fn = function()
							select_error:set(nil)
							pcall(tasks_store.list, props.project_id)
						end
					end
				end

				return ui.column {
					w_full = true,
					p = "$space.2",
					gap = "$space.2",
					border = 1,
					border_color = "$zeron.inset.edge",
					rounded = "$radius.md",
					bg = "$surface.raised",
					ui.row {
						w_full = true, items = "center", justify = "between", gap = "$space.2",
						ui.row {
							items = "center", gap = "$space.2", min_w = 0,
							ui.text { (attempt and attempt.label) or attempt_id, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.primary" },
							ui.text { rev or "Unavailable", text_size = "$font.size.xs", color = "$text.tertiary", tabular = true },
							ui.text { `· {target_ref}`, text_size = "$font.size.xs", color = "$text.tertiary" },
						},
						if attempt and attempt.childChatId and rev and props.on_open_chat then Button {
							label = "Branch from candidate", size = "xs", tone = "ghost",
							disabled = function() return saving:get() end,
							on_click = function()
								if saving:peek() then return end
								saving:set(true)
								ui.call("sessions.fork", {
									source = attempt.childChatId,
									taskCandidate = { projectId = props.project_id, taskId = t.id, attemptId = attempt.id,
										revision = (attempt :: any).candidateRevision },
								}):after(function(id: string)
									saving:set(false)
									local open_chat = props.on_open_chat :: any
									open_chat(id)
								end, function(err: any)
									saving:set(false)
									toast.show { title = "Could not branch from candidate", body = tostring(err), tone = "danger" }
								end)
							end,
							ui.text { "Branch", text_size = "$font.size.xs" },
						} else nil,
						if chosen
							then ui.text { "Selected", text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$accent" }
							else nil,
					},
					ui.row {
						w_full = true, items = "center", justify = "between", gap = "$space.2",
						ui.row {
							items = "center", gap = "$space.2", min_w = 0, grow = 1,
							Icon { name = status_icon :: any, size = 14, color = status_color },
							ui.text { status_text, text_size = "$font.size.xs", color = status_color, wrap = true },
						},
						if action_label and action_fn
							then Button {
								label = action_label,
								tone = action_tone,
								size = "xs",
								disabled = function() return saving:get() end,
								on_click = action_fn,
								ui.text { function(): string return if uncertain:get() == checkKey then "Retry after inspecting effects" else action_label or "" end, text_size = "$font.size.xs" },
							}
							else nil,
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
