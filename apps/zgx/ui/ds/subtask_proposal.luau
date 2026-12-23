--!strict
-- Inline `Proposed subtasks` transcript card (`b.kind == "subtask_proposal"`).
-- Supports all 4 ExecutionPlan topologies, inline model slot editing before
-- approval, Graph toggle, live progress, and a link to project SDLC settings.

local tasks_store = require("@account/tasks")
local AgentMark = require("@self/agent_mark")
local ModelCarousel = require("@self/model_carousel")
local ModelMaker = require("@self/model_maker")
local ModelPicker = require("@self/model_picker")
local checkbox = require("@self/checkbox")
local toast = require("@self/toast")
local catalog = ui.shared("chat.catalog", {
	state = "looking",
	models = {} :: { ModelPicker.Model },
	harnesses = {} :: { ModelPicker.Harness },
})
local task_graph = require("@ds/task_graph")
local button = require("@ds/button")
local Menu = require("@ds/menu")
local Surface = require("@ds/surface")
local badge = require("@ds/badge")
local icon = require("@ds/icon")
local dialog = require("@ds/dialog").Dialog
local IconButton = require("@ds/icon_button").IconButton
local segmented = require("@ds/segmented")
local select_field = require("@ds/select")
local text_area = require("@ds/text_area")
local text_field = require("@ds/text_field")

export type Props = {
	proposal_id: string,
	project_id: string,
	task_ids: { string },
	title: string?,
	on_inspect: ((task_id: string) -> ())?,
	on_open_board: ((project_id: string, task_id: string?) -> ())?,
	on_open_project_sdlc: ((project_id: string) -> ())?,
}

local remember_approval = ui.state("subtask_proposal_remember", {} :: { [string]: boolean })
local expanded_tasks = ui.state("subtask_proposal_details", {} :: { [string]: boolean })
local saving_models = ui.state("subtask_proposal_saving_models", {} :: { [string]: number })
local approving = ui.state("subtask_proposal_approving", {} :: { [string]: boolean })
local graph_open = ui.state("subtask_proposal_graph", {} :: { [string]: boolean })
local selected_track_by_task = ui.state("subtask_proposal_selected_track", {} :: { [string]: number })
local selected_stage_by_task = ui.state("subtask_proposal_selected_stage", {} :: { [string]: number })
local extra_models_popup_key = ui.state("subtask_proposal_extra_popup_key", nil :: string?)
local INLINE_MODEL_LIMIT = 2

local ExtraModelsPopover = ui.component(function(props: {
	button_id: string,
	panel_id: string,
	expand_key: string,
	extra_count: number,
	rows: () -> { Node },
}): Node
	local open = ui.use_state(extra_models_popup_key:peek() == props.expand_key)
	ui.effect(function()
		if open:get() then
			extra_models_popup_key:set(props.expand_key)
		elseif extra_models_popup_key:peek() == props.expand_key then
			extra_models_popup_key:set(nil)
		end
	end)

	local trigger = button {
		id = props.button_id,
		tone = "secondary",
		size = "xs",
		shrink = 0,
		on_click = function()
			open:set(not open:peek())
		end,
		ui.text { `+{props.extra_count} more`, text_size = "$font.size.xs", wrap = false },
	}

	return ui.popover(Menu.panel {
		open = open,
		anchor = trigger,
		placement = { side = "bottom", align = "start", offset = 6 },
		w = 296,
		label = `More models ({props.extra_count})`,
		ui.presence(function(): boolean
			return open:get()
		end, function(visible: boolean): Node
			if not visible then
				return ui.div {}
			end
			return ui.column {
				id = props.panel_id,
				w_full = true,
				p = "$space.2",
				gap = "$space.2",
				focusable = true,
				focus = { outline = 0 },
				on_mount = function(el)
					el:focus()
				end,
				on_key = function(e): boolean
					if e.key == "Escape" then
						open:set(false)
						return true
					end
					return false
				end,
				ui.row {
					w_full = true,
					items = "center",
					justify = "between",
					ui.text { `More models ({props.extra_count})`, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.secondary" },
					button {
						label = "Close",
						tone = "ghost",
						size = "xs",
						on_click = function()
							open:set(false)
						end,
						icon { name = "close-thin", size = 12 },
					},
				},
				Menu.Rule(),
				ui.scroll {
					w_full = true,
					max_h = 260,
					ui.column {
						w_full = true,
						gap = "$space.1",
						props.rows(),
					},
				},
			}
		end, { w_full = true }),
	})
end)
local function catalog_model(slot: tasks_store.ModelSlot): ModelPicker.Model?
	local models = catalog:get().models or {}
	for _, model in models do
		if model.harness == slot.harness then
			if model.value == slot.model or model.value == slot.harness .. "/" .. slot.model or (slot.model == "" and model.default) then
				return model
			end
		end
	end
	if slot.model ~= "" then
		local suffix = "/" .. slot.model
		for _, model in models do
			if model.harness == slot.harness and string.sub(model.value, -#suffix) == suffix then
				return model
			end
		end
	end
	return nil
end

local function default_effort_for_entry(entry: ModelPicker.Model): string?
	if entry.effort and entry.effort ~= "" then
		return entry.effort
	end
	if entry.efforts and #entry.efforts > 0 then
		return entry.efforts[math.ceil(#entry.efforts / 2)].value
	end
	return nil
end

local function slot_label(slot: tasks_store.ModelSlot): string
	local model = catalog_model(slot)
	return if model then model.label elseif slot.model ~= "" then slot.model else "Default model"
end

local TaskModelPicker = ui.component(function(props: {
	slot: tasks_store.ModelSlot?,
	label: string?,
	tone: ("filled" | "ghost" | "chip")?,
	on_change: (tasks_store.ModelSlot) -> (),
}): Node
	local slot = props.slot
	local device_target = if slot then slot.deviceTarget else nil
	local function value_for_slot(): string?
		if not slot then
			return nil
		end
		local model = catalog_model(slot)
		return if model then model.value elseif slot.model ~= "" then slot.harness .. "/" .. slot.model else nil
	end

	local model = ui.use_state(nil :: string?)
	local effort = ui.use_state(if slot then slot.effort else nil)
	local fast = ui.use_state(if slot and slot.fast == true then true else false)
	local showing = ui.use_state(false)
	local last_model: string? = nil
	local last_effort = effort:peek()
	local last_fast = fast:peek()
	ui.effect(function()
		-- Saving refreshes the task row, including the anchor of this picker.
		-- Apply the model, reasoning, and fast mode together once the panel closes.
		if showing:get() then
			return
		end
		local picked = model:peek()
		local level = effort:peek()
		local is_fast = fast:peek()
		if picked == last_model and level == last_effort and is_fast == last_fast then
			return
		end

		last_model = picked
		last_effort = level
		last_fast = is_fast

		local selected = picked or value_for_slot()
		for _, entry in catalog:peek().models or {} do
			if entry.value == selected then
				local prefix = entry.harness .. "/"
				local id = if string.sub(entry.value, 1, #prefix) == prefix then string.sub(entry.value, #prefix + 1) else entry.value
				props.on_change({
					harness = entry.harness,
					model = id,
					effort = if level and level ~= "" then level else default_effort_for_entry(entry),
					fast = if is_fast then true else nil,
					deviceTarget = device_target,
				})
				return
			end
		end
	end)

	return ModelPicker {
		model = model,
		effort = effort,
		fast = fast,
		showing = showing,
		tone = props.tone,
		default_model = value_for_slot,
		model_label = function()
			return if slot then slot_label(slot) else props.label
		end,
		label = props.label,
		browse_all = true,
		always_expanded = true,
		models = function() return catalog:get().models end,
		harnesses = function() return catalog:get().harnesses end,
		loading = function() return catalog:get().state == "looking" end,
		placement = { side = "bottom", align = "start", offset = 6 },
	}
end)

local function update_task(task: tasks_store.ProjectTask, patch: { [string]: any }, on_finish: ((boolean) -> ())?)
	local id = task.id
	saving_models:set_key(id, (saving_models:peek()[id] or 0) + 1)
	local function finish()
		saving_models:set_key(id, math.max(0, (saving_models:peek()[id] or 1) - 1))
	end
	patch.expectedVersion = (task :: any).version
	tasks_store.update(task.projectId, id, patch):after(function()
		finish()
		if on_finish then on_finish(true) end
	end, function(err: any)
		finish()
		if on_finish then on_finish(false) end
		toast.show { title = "Could not update task execution", body = tostring(err), tone = "danger" }
	end)
end

local function update_task_exec(task: tasks_store.ProjectTask, next_exec: tasks_store.ExecutionPlan)
	update_task(task, { execution = next_exec })
end

local QUORUM_OPTIONS: { select_field.Option } = {
	{ value = "unanimous", label = "All reviewers approve" },
	{ value = "majority", label = "Majority approves" },
	{ value = "anyApprove", label = "Any reviewer approves" },
}

local function valid_loop_count(value: string): boolean
	local count = tonumber(value)
	return count ~= nil and count % 1 == 0 and count >= 1 and count <= 255
end

local StageSettings = ui.component(function(props: {
	task: tasks_store.ProjectTask, stage_index: number,
}): Node
	local task = props.task
	local stages = task.sdlcStages or {}
	local stage = stages[props.stage_index]
	local open = ui.use_state(false)
	local saving = ui.use_state(false)
	local council = ui.use_state(stage.council)
	local quorum = ui.use_state(stage.quorum or "unanimous")
	return ui.div {
		button {
			tone = "ghost", size = "xs",
			label = `Configure {stage.name}`,
			on_click = function() open:set(true) end,
			ui.text { "Configure", text_size = "$font.size.xs" },
		},
		dialog {
			open = open,
			title = `{stage.name} execution`,
			body = task.title,
			hold = function() return saving:get() end,
			confirm = {
				label = "Save",
				keep_open = true,
				busy = function() return saving:get() end,
				on_click = function()
					saving:set(true)
					update_task(task, { stageSettings = {
						stageId = stage.id,
						council = council:peek(),
					quorum = if stage.kind ~= "work" then quorum:peek() else nil,
					} }, function(ok)
						saving:set(false)
						if ok then open:set(false) end
					end)
				end,
			},
			build = function()
				council:set(stage.council)
				quorum:set(stage.quorum or "unanimous")
				return ui.column {
					w_full = true, gap = "$space.3",
					checkbox {
						label = if stage.kind == "work" then "Parallel planning" else "Run a council",
						description = if stage.kind == "work" then "Models plan in parallel. The first model implements." else "Run the assigned models in parallel.",
						value = council,
						on_change = function(value) council:set(value) end,
					},
					if stage.kind == "work" then nil else ui.show(function() return council:get() end, function()
						return select_field { label = "Approval rule", value = quorum, options = QUORUM_OPTIONS, w_full = true }
					end),
				}
			end,
		},
	}
end)

local function draw_column_loop(c: Canvas, start_x: number, end_x: number, baseline: number, top: number, color: string)
	local path = ui.path():move(start_x, baseline):cubic(start_x, top, end_x, top, end_x, baseline - 2)
	c:stroke(path, color, 1.5, { cap = "round" })
	c:fill(ui.path():move(end_x, baseline):line(end_x - 3, baseline - 5)
		:line(end_x + 3, baseline - 5):close(), color)
end

local ReviewLoop = ui.component(function(props: { task: tasks_store.ProjectTask, editable: boolean, retries: number }): Node
	local task = props.task
	local verification = task.verification or {}
	local open = ui.use_state(false)
	local saving = ui.use_state(false)
	local passes = ui.use_state("")
	local has_loop = props.retries > 0
	local label = if has_loop then `↻{props.retries}` else "Set review loop"
	return ui.div {
		id = `proposal-review-connector-{task.id}`,
		w_full = true, relative = true, h = 34, items = "center", justify = "center",
		if has_loop then ui.canvas {
			id = `proposal-review-arc-{task.id}`,
			absolute = true, left = 0, right = 0, top = 0, bottom = 0, pointer_events = "none",
			draw = function(c, w, h)
				local half_column = (w - 1) / 4
				local baseline = h - 5
				draw_column_loop(c, w - half_column, half_column, baseline, 3, "$accent")
				c:circle(w - half_column, baseline, 2, "$accent")
			end,
		} else nil,
		if props.editable then ui.button {
			id = `proposal-review-loop-{task.id}`,
			label = "Configure review loop",
			tooltip = "Loop from Reviewer to Implementer",
			p = 0, px = "$space.1", bg = "$surface.raised", rounded = "$radius.full",
			on_click = function()
				passes:set(tostring(math.max(1, verification.maxReviewIterations or 3)))
				open:set(true)
			end,
			ui.text { label, text_size = "$font.size.xs", color = "$accent" },
		} else badge.Badge { label, tone = "accent", size = "sm" },
		if props.editable then dialog {
			open = open,
			title = "Review loop",
			body = task.title,
			hold = function() return saving:get() end,
			confirm = {
				label = "Save", keep_open = true,
				busy = function() return saving:get() end,
			disabled = function() return not valid_loop_count(passes:get()) end,
				on_click = function()
					saving:set(true)
					update_task(task, { reviewPasses = tonumber(passes:peek()) }, function(ok)
						saving:set(false)
						if ok then open:set(false) end
					end)
				end,
			},
			build = function()
				return text_field {
					label = "Maximum review passes", value = passes, w_full = true,
					hint = "The first pass counts. Use 1 to disable retries.",
				}
			end,
		} else nil,
	}
end)

local QuorumPicker = ui.component(function(props: { value: string?, on_change: (string) -> () }): Node
	return select_field {
		label = "Approval rule", value = ui.use_state(props.value or "unanimous"),
		options = QUORUM_OPTIONS, on_change = props.on_change, size = "sm", w_full = true,
	}
end)

local function add_implementer(task: tasks_store.ProjectTask, model: tasks_store.ModelSlot)
	local exec = task.execution
	local implementers = table.clone(exec.implementers or (if exec.implementer then { exec.implementer } else {}))
	table.insert(implementers, model)
	update_task_exec(task, {
		kind = "multiImplementationSharedReviewer",
		implementers = implementers,
		sharedReviewer = exec.sharedReviewer or exec.reviewer,
		selectionMode = exec.selectionMode or "humanPicksWithComparison",
	})
end

local function add_reviewer(task: tasks_store.ProjectTask, model: tasks_store.ModelSlot)
	local exec = table.clone(task.execution)
	if exec.kind == "multiImplementationSharedReviewer" then
		exec.sharedReviewer = model
	elseif exec.kind == "single" and exec.reviewer == nil then
		exec.reviewer = model
	else
		local council = table.clone(exec.council or (if exec.reviewer then { exec.reviewer } else {}))
		table.insert(council, model)
		exec.kind = "singleWithReviewCouncil"
		exec.reviewer = nil
		exec.council = council
		exec.quorum = exec.quorum or "unanimous"
	end
	update_task_exec(task, exec)
end

local function pair_default_reviewer(exec: tasks_store.ExecutionPlan): tasks_store.ModelSlot?
	local pairs = exec.pairs or {}
	local last = pairs[#pairs]
	return if last then last.reviewer else (exec.council or {})[1] or exec.reviewer or exec.sharedReviewer
end

local function add_review_pair(task: tasks_store.ProjectTask, model: tasks_store.ModelSlot, reviewer: tasks_store.ModelSlot)
	local exec = task.execution
	local pairs = table.clone(exec.pairs or {})
	if exec.kind ~= "implementationReviewPairs" then
		local implementers = exec.implementers or (if exec.implementer then { exec.implementer } else {})
		local additional = table.clone(exec.council or {})
		if #additional > 0 then
			table.remove(additional, 1)
		end
		for index, implementer in implementers do
			table.insert(pairs, {
				index = index,
				implementer = implementer,
				reviewer = reviewer,
				additionalReviewers = additional,
				quorum = exec.quorum,
			})
		end
	end
	local index = 0
	for _, pair in pairs do
		index = math.max(index, pair.index)
	end
	table.insert(pairs, { index = index + 1, implementer = model, reviewer = reviewer })
	update_task_exec(task, { kind = "implementationReviewPairs", pairs = pairs, selectionMode = exec.selectionMode or "humanPicks" })
end

local function remove_implementer(task: tasks_store.ProjectTask, idx: number)
	local exec = task.execution
	if exec.kind ~= "multiImplementationSharedReviewer" then
		return
	end
	local next_list: { tasks_store.ModelSlot } = {}
	for i, slot in (exec.implementers or {}) do
		if i ~= idx then
			table.insert(next_list, slot)
		end
	end
	if #next_list <= 1 then
		update_task_exec(task, {
			kind = "single",
			implementer = next_list[1] or { harness = "codex", model = "gpt-5.3-codex" },
			reviewer = exec.sharedReviewer,
		})
	else
		update_task_exec(task, {
			kind = "multiImplementationSharedReviewer",
			implementers = next_list,
			sharedReviewer = exec.sharedReviewer,
			selectionMode = exec.selectionMode or "humanPicksWithComparison",
		})
	end
end

local function remove_reviewer(task: tasks_store.ProjectTask, idx: number)
	local exec = task.execution
	if exec.kind == "singleWithReviewCouncil" then
		local next_c: { tasks_store.ModelSlot } = {}
		for i, slot in (exec.council or {}) do
			if i ~= idx then
				table.insert(next_c, slot)
			end
		end
		if #next_c <= 1 then
			update_task_exec(task, {
				kind = "single",
				implementer = exec.implementer or { harness = "codex", model = "gpt-5.3-codex" },
				reviewer = next_c[1],
			})
		else
			update_task_exec(task, {
				kind = "singleWithReviewCouncil",
				implementer = exec.implementer or { harness = "codex", model = "gpt-5.3-codex" },
				council = next_c,
				quorum = exec.quorum or "unanimous",
			})
		end
	elseif exec.kind == "single" and exec.reviewer then
		update_task_exec(task, {
			kind = "single",
			implementer = exec.implementer or { harness = "codex", model = "gpt-5.3-codex" },
			reviewer = nil,
		})
	end
end

local function pair_reviewers(pair: tasks_store.ReviewPair): { tasks_store.ModelSlot }
	local reviewers = { pair.reviewer }
	for _, reviewer in pair.additionalReviewers or {} do
		table.insert(reviewers, reviewer)
	end
	return reviewers
end

local function edit_pair(task: tasks_store.ProjectTask, pair_index: number, edit: (tasks_store.ReviewPair) -> ())
	local pairs = table.clone(task.execution.pairs or {})
	for i, pair in pairs do
		if pair.index == pair_index then
			local next_pair = table.clone(pair)
			edit(next_pair)
			pairs[i] = next_pair
			update_task_exec(task, {
				kind = "implementationReviewPairs",
				pairs = pairs,
				selectionMode = task.execution.selectionMode,
			})
			return
		end
	end
end

local function set_pair_reviewers(pair: tasks_store.ReviewPair, reviewers: { tasks_store.ModelSlot })
	pair.reviewer = table.remove(reviewers, 1) :: tasks_store.ModelSlot
	pair.additionalReviewers = reviewers
end

local function remove_pair(task: tasks_store.ProjectTask, pair_index: number)
	local exec = task.execution
	local pairs: { tasks_store.ReviewPair } = {}
	for _, pair in exec.pairs or {} do
		if pair.index ~= pair_index then
			local kept = table.clone(pair)
			kept.index = #pairs + 1
			table.insert(pairs, kept)
		end
	end
	local lone = pairs[1]
	if #pairs > 1 or not lone then
		update_task_exec(task, { kind = "implementationReviewPairs", pairs = pairs, selectionMode = exec.selectionMode })
	else
		local reviewers = pair_reviewers(lone)
		if #reviewers > 1 then
			update_task_exec(task, { kind = "singleWithReviewCouncil", implementer = lone.implementer, council = reviewers, quorum = lone.quorum })
		else
			update_task_exec(task, { kind = "single", implementer = lone.implementer, reviewer = lone.reviewer })
		end
	end
end

local function status_pill(t: tasks_store.ProjectTask): Node
	local sk = tasks_store.status_kind(t)
	local label = if sk == "proposed"
		then "Needs approval"
		elseif sk == "pendingTriage" then "Triaging"
		elseif sk == "needsDecision" then "Conflict"
		elseif sk == "queued" then "Queued"
		elseif sk == "inProgress" then "Running"
		elseif sk == "verifyingCi" then "CI gate"
		elseif sk == "inReview" then "In review"
		elseif sk == "needsHumanReview" then "Needs review"
		elseif sk == "completed" then "Completed"
		elseif sk == "failed" then "Failed"
		else "Cancelled"
	local tone = if sk == "completed"
		then "success"
		elseif sk == "failed" then "danger"
		elseif sk == "needsDecision" or sk == "needsHumanReview" or sk == "proposed" then "warning"
		elseif sk == "inProgress" or sk == "verifyingCi" or sk == "inReview" then "accent"
		else "neutral"
	return badge.Badge { label, tone = tone :: any }
end

local function slot_chip(
	slot: tasks_store.ModelSlot,
	on_change: ((tasks_store.ModelSlot) -> ())?,
	on_remove: (() -> ())?,
	label: string?
): Node
	local chip = if on_change then TaskModelPicker { slot = slot, label = label, on_change = on_change } else ui.row {
		items = "center",
		gap = "$space.1",
		px = "$space.2",
		py = "$space.1",
		rounded = "$radius.full",
		bg = "$surface.raised",
		border = 1,
		border_color = "$border",
		ui.show(function() return catalog_model(slot) ~= nil or slot.model ~= "" end, function()
			local model = catalog_model(slot)
			local mark = ModelMaker(slot.harness, slot.model, if model and model.provider then model.provider.id else nil, true)
				or ModelCarousel.harness_to_mark(slot.harness)
			return AgentMark { label = slot_label(slot), mark = mark, seed = slot.harness, size = 14, bare = true }
		end),
		ui.text { function() return slot_label(slot) end, text_size = "$font.size.xs", color = "$text.primary", wrap = true },
	}
	if not on_remove then
		return chip
	end
	return ui.row {
		items = "center",
		gap = 0,
		chip,
		button {
			tone = "ghost",
			size = "xs",
			on_click = on_remove,
			icon { name = "close-thin", size = 11 },
		},
	}
end

local function v_divider(): Node
	return ui.div { w = 1, bg = "$border.subtle", shrink = 0 }
end

local function h_divider(): Node
	return ui.div { w_full = true, h = 1, bg = "$border.subtle" }
end

local function empty_cell(): Node
	return ui.text { "—", text_size = "$font.size.xs", color = "$text.tertiary" }
end

local function add_model(label: string, on_change: (tasks_store.ModelSlot) -> ()): Node
	return TaskModelPicker { label = label, on_change = on_change }
end

local function task_assignments(t: tasks_store.ProjectTask, editable: boolean, show_controls: boolean): Node
	local exec = t.execution
	local reviewer = pair_default_reviewer(exec)
	local review_retries = ((t.verification or {}).maxReviewIterations or 3) - 1
	local show_loop = reviewer ~= nil and exec.kind ~= "multiImplementationSharedReviewer"
		and (review_retries > 0 or show_controls)
	local sections: { Node } = {
		ui.row {
			id = `proposal-model-headings-{t.id}`,
			w_full = true,
			ui.text { "Implementer", grow = 1, basis = 0, px = "$space.2", text_size = "$font.size.xs", color = "$text.tertiary" },
			v_divider(),
			ui.text { "Reviewer", grow = 1, basis = 0, px = "$space.2", text_size = "$font.size.xs", color = "$text.tertiary" },
		},
	}
	if exec.kind == "implementationReviewPairs" then
		for pair_pos, pair in exec.pairs or {} do
			if pair_pos > 1 then
				table.insert(sections, h_divider())
			end
			local reviewers = pair_reviewers(pair)
			local rev_chips: { Node } = {}
			for index, reviewer in reviewers do
				table.insert(rev_chips, slot_chip(reviewer, if editable then function(model)
					edit_pair(t, pair.index, function(next_pair)
						local updated = table.clone(reviewers)
						updated[index] = model
						set_pair_reviewers(next_pair, updated)
					end)
				end else nil, if show_controls and #reviewers > 1 then function()
					edit_pair(t, pair.index, function(next_pair)
						local remaining = table.clone(reviewers)
						table.remove(remaining, index)
						set_pair_reviewers(next_pair, remaining)
					end)
				end else nil))
			end
			local impl_cell_items: { Node } = {
				slot_chip(pair.implementer, if editable then function(model)
					edit_pair(t, pair.index, function(next_pair)
						next_pair.implementer = model
					end)
				end else nil, if show_controls and #(exec.pairs or {}) > 1 then function()
					remove_pair(t, pair.index)
				end else nil),
			}
			local rev_cell_items: { Node } = {}
			if #reviewers > 1 then
				table.insert(rev_cell_items, ui.text { "Review council", text_size = "$font.size.xs", color = "$text.tertiary" })
				if show_controls then
					table.insert(rev_cell_items, QuorumPicker { value = pair.quorum, on_change = function(quorum)
						edit_pair(t, pair.index, function(next_pair) next_pair.quorum = quorum end)
					end })
				end
			end
			table.insert(rev_cell_items, ui.row {
				w_full = true,
				wrap = true,
				items = "center",
				gap = "$space.1",
				table.unpack(rev_chips),
			})
			if show_controls then
				table.insert(rev_cell_items, add_model("+ Reviewer", function(model)
					edit_pair(t, pair.index, function(next_pair)
						local next_reviewers = table.clone(reviewers)
						table.insert(next_reviewers, model)
						set_pair_reviewers(next_pair, next_reviewers)
					end)
				end))
			end
			table.insert(sections, ui.row {
				w_full = true,
				items = "stretch",
				ui.column {
					grow = 1,
					basis = 0,
					min_w = 0,
					p = "$space.2",
					gap = "$space.1",
					justify = "center",
					table.unpack(impl_cell_items),
				},
				v_divider(),
				ui.column {
					grow = 1,
					basis = 0,
					min_w = 0,
					p = "$space.2",
					gap = "$space.1",
					justify = "center",
					table.unpack(rev_cell_items),
				},
			})
		end
	elseif exec.kind == "multiImplementationSharedReviewer" then
		local impls = exec.implementers or {}
		local impl_subrows: { Node } = {}
		for idx, slot in impls do
			local impl_idx = idx
			if impl_idx > 1 then
				table.insert(impl_subrows, h_divider())
			end
			table.insert(impl_subrows, ui.column {
				w_full = true,
				p = "$space.2",
				justify = "center",
				slot_chip(slot, if editable then function(model)
					local next_list = table.clone(exec.implementers or {})
					next_list[impl_idx] = model
					update_task_exec(t, {
						kind = "multiImplementationSharedReviewer",
						implementers = next_list,
						sharedReviewer = exec.sharedReviewer,
						selectionMode = exec.selectionMode,
					})
				end else nil, if show_controls and #impls > 1 then function()
					remove_implementer(t, impl_idx)
				end else nil),
			})
		end
		if show_controls then
			table.insert(impl_subrows, ui.row {
				w_full = true,
				px = "$space.2",
				pb = "$space.2",
				add_model("+ Implementer", function(model)
					add_implementer(t, model)
				end),
			})
		end
		local rev_items: { Node } = {}
		if exec.sharedReviewer then
			local shared_slot = exec.sharedReviewer
			table.insert(rev_items, slot_chip(shared_slot, if editable then function(model)
				update_task_exec(t, {
					kind = "multiImplementationSharedReviewer",
					implementers = exec.implementers,
					sharedReviewer = model,
					selectionMode = exec.selectionMode,
				})
			end else nil, nil))
		else
			if show_controls then
				table.insert(rev_items, add_model("+ Reviewer", function(model)
					add_reviewer(t, model)
				end))
			else
				table.insert(rev_items, empty_cell())
			end
		end
		table.insert(sections, ui.row {
			w_full = true,
			items = "stretch",
			ui.column {
				grow = 1,
				basis = 0,
				min_w = 0,
				table.unpack(impl_subrows),
			},
			v_divider(),
			ui.column {
				grow = 1,
				basis = 0,
				min_w = 0,
				p = "$space.2",
				gap = "$space.1",
				justify = "center",
				table.unpack(rev_items),
			},
		})
	else
		local impl_items: { Node } = {}
		if exec.implementer then
			local impl_slot = exec.implementer
			table.insert(impl_items, slot_chip(impl_slot, if editable then function(model)
				if exec.kind == "singleWithReviewCouncil" then
					update_task_exec(t, {
						kind = "singleWithReviewCouncil",
						implementer = model,
						council = exec.council,
						quorum = exec.quorum,
					})
				else
					update_task_exec(t, {
						kind = "single",
						implementer = model,
						reviewer = exec.reviewer,
					})
				end
			end else nil, nil))
		end
		if show_controls and exec.kind ~= "singleWithReviewCouncil" then
			table.insert(impl_items, add_model("+ Implementer", function(model)
				add_implementer(t, model)
			end))
		end

		local revs: { tasks_store.ModelSlot } = if exec.kind == "singleWithReviewCouncil"
			then (exec.council or {})
			elseif exec.reviewer then { exec.reviewer }
			else {}
		local rev_chips: { Node } = {}
		for idx, slot in revs do
			local rev_idx = idx
			table.insert(rev_chips, slot_chip(slot, if editable then function(model)
				if exec.kind == "singleWithReviewCouncil" then
					local next_c = table.clone(exec.council or {})
					next_c[rev_idx] = model
					update_task_exec(t, {
						kind = "singleWithReviewCouncil",
						implementer = exec.implementer,
						council = next_c,
						quorum = exec.quorum,
					})
				else
					update_task_exec(t, {
						kind = "single",
						implementer = exec.implementer,
						reviewer = model,
					})
				end
			end else nil, if show_controls and (exec.kind == "singleWithReviewCouncil" or (exec.kind == "single" and exec.reviewer ~= nil)) then function()
				remove_reviewer(t, rev_idx)
			end else nil))
		end
		local rev_items: { Node } = {}
		if exec.kind == "singleWithReviewCouncil" then
			table.insert(rev_items, ui.text { "Review council", text_size = "$font.size.xs", color = "$text.tertiary" })
			if show_controls then
				table.insert(rev_items, QuorumPicker { value = exec.quorum, on_change = function(quorum)
					local next_exec = table.clone(exec)
					next_exec.quorum = quorum
					update_task_exec(t, next_exec)
				end })
			end
		end
		if #rev_chips > 0 then
			table.insert(rev_items, ui.row {
				w_full = true,
				wrap = true,
				items = "center",
				gap = "$space.1",
				table.unpack(rev_chips),
			})
		elseif not show_controls then
			table.insert(rev_items, empty_cell())
		end
		if show_controls then
			table.insert(rev_items, add_model("+ Reviewer", function(model)
				add_reviewer(t, model)
			end))
		end

		table.insert(sections, ui.row {
			w_full = true,
			items = "stretch",
			ui.column {
				grow = 1,
				basis = 0,
				min_w = 0,
				p = "$space.2",
				gap = "$space.1",
				justify = "center",
				table.unpack(impl_items),
			},
			v_divider(),
			ui.column {
				grow = 1,
				basis = 0,
				min_w = 0,
				p = "$space.2",
				gap = "$space.1",
				justify = "center",
				table.unpack(rev_items),
			},
		})
	end

	if show_controls and reviewer then
		table.insert(sections, h_divider())
		table.insert(sections, ui.row {
			w_full = true,
			items = "center", wrap = true, gap = "$space.1",
			py = "$space.1",
			px = "$space.2",
			bg = "$surface.base",
			add_model("+ Add parallel pair", function(model)
				add_review_pair(t, model, reviewer)
			end),
		})
	end

	return ui.column {
		w_full = true,
		if show_loop then ReviewLoop { task = t, editable = editable, retries = review_retries } else nil,
		sections,
	}
end

local function shared_stage_columns(list: { tasks_store.ProjectTask }): { tasks_store.ResolvedSdlcStage }?
	if #list == 0 then
		return nil
	end
	local first = list[1].sdlcStages
	if type(first) ~= "table" or #first == 0 or #first > 3 then
		return nil
	end
	for i = 2, #list do
		local st = list[i].sdlcStages
		if type(st) ~= "table" or #st ~= #first then
			return nil
		end
		for j = 1, #first do
			if st[j].id ~= first[j].id then
				return nil
			end
		end
	end
	return first
end

local function stage_steps(stage: tasks_store.ResolvedSdlcStage): { tasks_store.TrackCheckStep }
	local steps: { tasks_store.TrackCheckStep } = {}
	for _, command in stage.commands or {} do
		table.insert(steps, { kind = "command", command = command })
	end
	for index, model in stage.models or {} do
		table.insert(steps, { kind = "model", model = model,
			instructions = if string.find(stage.instructions or "", "%S") then stage.instructions else "Verify the changes and report failures." })
		if index == 1 and not stage.council then break end
	end
	return steps
end

local function models_equal(a: { tasks_store.ModelSlot }, b: { tasks_store.ModelSlot }): boolean
	if #a ~= #b then
		return false
	end
	for i = 1, #a do
		if a[i].harness ~= b[i].harness or a[i].model ~= b[i].model or a[i].effort ~= b[i].effort or (a[i].fast == true) ~= (b[i].fast == true) then
			return false
		end
	end
	return true
end

local function effective_review_config(
	track: tasks_store.ProposalTrack,
	stage: tasks_store.ResolvedSdlcStage
): ({ tasks_store.ModelSlot }, string, boolean, boolean)
	local config = (track.processes or {})[stage.id]
	if config then
		local reviewers = config.reviewers or {}
		local is_council = if config.council ~= nil then config.council == true else #reviewers > 1
		return reviewers, config.quorum or "unanimous", true, is_council
	end
	local stage_models = stage.models or {}
	local effective: { tasks_store.ModelSlot } = {}
	for _, model in stage_models do
		table.insert(effective, model)
	end
	return effective, stage.quorum or "unanimous", false, stage.council == true
end

local ColumnLoops = ui.component(function(props: {
	task: tasks_store.ProjectTask,
	tasks: { tasks_store.ProjectTask }?,
	track: tasks_store.ProposalTrack?,
	stages: { tasks_store.ResolvedSdlcStage }?,
	compact: boolean?,
	editable: boolean,
}): Node
	local task = props.task
	local track = props.track
	local track_id = if track then track.id else nil
	local stages = props.stages or task.sdlcStages or {}
	if #stages < 2 then
		return ui.div {}
	end
	local links: { [number]: number } = {}
	local loop_counts: { [number]: number } = {}
	local indices: { [string]: number } = {}
	local last_work: number? = nil
	for index, stage in stages do
		local proc = if track and track.processes then track.processes[stage.id] else nil
		if proc then
			local failure = proc.failure
			if failure and failure.target and (failure.maxIterations or 0) > 0 then
				links[index] = indices[failure.target]
				loop_counts[index] = failure.maxIterations
			end
		else
			local limit = stage.maxIterations or 0
			if stage.loopTarget and limit > 0 then
				links[index] = indices[stage.loopTarget]
				loop_counts[index] = limit
			elseif stage.kind == "check" and limit > 0 and (#(stage.commands or {}) > 0 or #(stage.models or {}) > 0) then
				links[index] = last_work
				loop_counts[index] = limit
			elseif stage.kind == "review" and limit > 1 and #(stage.models or {}) > 0 then
				links[index] = last_work
				loop_counts[index] = limit - 1
			end
		end
		indices[stage.id] = index
		if stage.kind == "work" then last_work = index end
	end
	local incoming: { [number]: boolean } = {}
	for _, target in links do
		incoming[target] = true
	end
	local preview = ui.use_state(nil :: { source: number, x: number?, y: number?, target: number? }?)
	local open = ui.use_state(false)
	local saving = ui.use_state(false)
	local count = ui.use_state("")
	local source_index = ui.use_state(nil :: number?)
	local target_id = ui.use_state("")
	local function edit(source: number, target: number?)
		source_index:set(source)
		target_id:set(if target then stages[target].id else "")
		count:set(tostring(loop_counts[source] or 1))
		open:set(true)
	end
	local function accepts(payload: any): boolean
		return type(payload) == "table" and payload.task == task.id and payload.kind == "stage-loop" and payload.track == track_id
	end
	-- A loop starts at a later stage; per-track loops live on check/review processes.
	local function loop_source_ok(index: number): boolean
		return index > 1 and (not track or stages[index].kind ~= "work")
	end
	local sep_w = 14
	local cells: { Node } = {}
	for index, stage in stages do
		if index > 1 then table.insert(cells, ui.div { w = sep_w, shrink = 0 }) end
		local target = links[index]
		if target then
			local destination = stages[target]
			local loop_text = `↻{loop_counts[index]}`
			local description = `Loop from {stage.name} to {destination.name}`
			table.insert(cells, ui.column {
				grow = 1, basis = 0, min_w = 0, items = "center", justify = "end",
				if props.editable then ui.button {
					id = if track_id then `proposal-track-loop-count-{task.id}-{track_id}-{stage.id}` else `proposal-loop-count-{task.id}-{stage.id}`,
					label = description, tooltip = description,
					p = 0, px = "$space.1", bg = "$surface.raised", rounded = "$radius.full",
					on_click = function() edit(index, target) end,
					ui.text { loop_text, text_size = "$font.size.xs", color = "$accent" },
				} else badge.Badge { loop_text, tone = "accent", size = "sm" },
			})
		else
			table.insert(cells, ui.div { grow = 1, basis = 0, min_w = 0 })
		end
	end
	local handles: { Node } = {}
	for index, stage in stages do
		if index > 1 then table.insert(handles, ui.div { w = sep_w, shrink = 0 }) end
		local connected = links[index] ~= nil or incoming[index] == true
		-- Any handle starts a drag and any other handle accepts it, in either
		-- direction: the loop always runs from the later stage back to the earlier.
		local can_click = props.editable and loop_source_ok(index)
		table.insert(handles, ui.row {
			grow = 1, basis = 0, min_w = 0, justify = "center",
			ui.div {
				id = if track_id then `proposal-track-loop-handle-{task.id}-{track_id}-{stage.id}` else `proposal-loop-handle-{task.id}-{stage.id}`,
				w = 24, h = if props.compact then 16 else 20, items = "center", justify = "center",
				label = `Connect a loop at {stage.name}`,
				role = if props.editable then "button" else nil,
				focusable = props.editable,
				on_click = if can_click then function() edit(index, links[index]) end else nil,
				cursor = if props.editable then "grab" else nil,
				on_drag = if props.editable then function()
					return { kind = "stage-loop", task = task.id, track = track_id, source = index }
				end else nil,
				on_drag_end = function() preview:set(nil) end,
				drop_when = function(payload: any)
					return props.editable and accepts(payload) and payload.source ~= index
						and loop_source_ok(math.max(payload.source, index))
				end,
				on_drag_over = function(payload: any)
					preview:set({ source = math.max(payload.source, index), target = math.min(payload.source, index) })
				end,
				on_drop = function(payload: any)
					edit(math.max(payload.source, index), math.min(payload.source, index))
				end,
				ui.div {
					w = if props.compact then 8 else 9, h = if props.compact then 8 else 9, rounded = "$radius.full", border = 1.5,
					bg = function(): string
						local drag = preview:get()
						if (drag and drag.target == index) or connected then
							return "$accent"
						end
						return "#00000000"
					end,
					border_color = function(): string
						local drag = preview:get()
						if (drag and drag.target == index) or connected then
							return "$accent"
						end
						return "$border.strong"
					end,
				},
			},
		})
	end
	return ui.column {
		w_full = true,
		ui.column {
			id = if track_id then `proposal-track-loops-{task.id}-{track_id}` else `proposal-column-loops-{task.id}`,
			w_full = true, relative = true, h = if props.compact then 36 else 54, justify = "end",
			drop_when = accepts,
			on_drag_over = function(payload: any, point: DragPoint)
				preview:set({ source = payload.source, x = point.local_x, y = point.local_y })
			end,
			ui.canvas {
				absolute = true, left = 0, right = 0, top = 0, bottom = 0, pointer_events = "none",
				draw = function(c, w, h)
					local stage_w = (w - (#stages - 1) * sep_w) / #stages
					local function x(index: number): number
						return (index - 0.5) * stage_w + (index - 1) * sep_w
					end
					local baseline = h - (if props.compact then 8 else 10)
					for source, target in links do
						local start_x, end_x = x(source), x(target)
						local top = math.max(2, baseline - (if props.compact then 12 + (source - target) * 6 else 16 + (source - target) * 8))
						local color = if stages[source].kind == "check" then "$warning" else "$accent"
						draw_column_loop(c, start_x, end_x, baseline, top, color)
					end
					local drag = preview:get()
					if drag then
						local start_x = x(drag.source)
						local end_x = if drag.target then x(drag.target) else (drag.x or start_x)
						local end_y = if drag.target then baseline else (drag.y or baseline)
						local top = math.max(2, math.min(baseline, end_y) - (if props.compact then 16 else 22))
						local path = ui.path():move(start_x, baseline):cubic(start_x, top, end_x, top, end_x, end_y)
						c:stroke(path, "$accent", 2, { cap = "round", dash = if drag.target then nil else { 4, 3 } })
						c:circle(end_x, end_y, 3, "$accent")
					end
				end,
			},
			ui.row { w_full = true, cells },
			ui.row { w_full = true, handles },
		},
		if props.editable then dialog {
			open = open,
			title = function()
				local source = source_index:get()
				local target = indices[target_id:get()]
				if not source then return "Stage loop" end
				return if target then `Loop from {stages[source].name} to {stages[target].name}` else `Loop from {stages[source].name}`
			end,
			hold = function() return saving:get() end,
			confirm = {
				label = "Save", keep_open = true,
				busy = function() return saving:get() end,
				disabled = function()
					if count:get() == "0" then
						local source = source_index:get()
						return source == nil or links[source] == nil
					end
					return target_id:get() == "" or not valid_loop_count(count:get())
				end,
				on_click = function()
					local source = source_index:peek()
					if not source then return end
					local retries = tonumber(count:peek()) or 0
					if track then
						local source_stage = stages[source]
						local existing = if track.processes then track.processes[source_stage.id] else nil
						local failure: tasks_store.TrackFailure = {
							target = if retries > 0 then target_id:peek() else nil,
							maxIterations = if retries > 0 then retries else 0,
						}
						local process: tasks_store.TrackProcess
						if source_stage.kind == "check" then
							local steps = if existing and existing.steps then existing.steps else stage_steps(source_stage)
							if #steps == 0 then
								toast.show { title = "Add a check step first", tone = "warning" }
								return
							end
							process = { kind = "check", steps = steps, failure = failure }
						else
							local reviewers = if existing and existing.reviewers then existing.reviewers else effective_review_config(track, source_stage)
							if #reviewers == 0 then
								toast.show { title = "Assign a reviewer first", tone = "warning" }
								return
							end
							process = {
								kind = "review",
								reviewers = reviewers,
								instructions = if existing then existing.instructions else source_stage.instructions,
								quorum = (if existing then existing.quorum else source_stage.quorum) or "unanimous",
								failure = failure,
							}
						end
						saving:set(true)
						update_task(task, { trackEdit = { kind = "setProcess", trackId = track.id, stageId = source_stage.id, process = process } }, function(ok)
							saving:set(false)
							if ok then open:set(false) end
						end)
						return
					end
					local targets: { tasks_store.ProjectTask } = {}
					if props.tasks then
						for _, item in props.tasks do
							if tasks_store.status_kind(item) == "proposed" then
								table.insert(targets, item)
							end
						end
					else
						table.insert(targets, task)
					end
					if #targets == 0 then
						open:set(false)
						return
					end
					saving:set(true)
					local remaining = #targets
					local all_ok = true
					local patch = { stageSettings = {
						stageId = stages[source].id,
						loopSettings = { target = if retries > 0 then target_id:peek() else nil, maxIterations = retries },
					} }
					for _, target_task in targets do
						update_task(target_task, patch, function(ok)
							if not ok then all_ok = false end
							remaining -= 1
							if remaining == 0 then
								saving:set(false)
								if all_ok then open:set(false) end
							end
						end)
					end
				end,
			},
			build = function()
				local choices: { select_field.Option } = {}
				for index = 1, (source_index:peek() or 1) - 1 do
					table.insert(choices, { value = stages[index].id, label = stages[index].name })
				end
				return ui.column {
					w_full = true, gap = "$space.2",
					select_field { label = "Loop back to", value = target_id, options = choices, w_full = true },
					text_field { label = "Loop count", hint = "Enter 0 to remove the loop.", value = count, w_full = true },
				}
			end,
		} else nil,
	}
end)

local function stage_assignments(
	task: tasks_store.ProjectTask,
	editable: boolean,
	show_controls: boolean,
	hide_stage_titles: boolean?,
	on_edit_process: ((number) -> ())?
): Node
	local cols: { Node } = {}
	local stages = task.sdlcStages or {}
	for s_idx, stage in stages do
		if s_idx > 1 then table.insert(cols, v_divider()) end
		local function update_model(index: number, model: tasks_store.ModelSlot?)
			update_task(task, { stageModel = { stageId = stage.id, index = index - 1, model = model } })
		end

		local assignments: { Node } = {}
		local models = stage.models or {}
		local commands = stage.commands or {}
		if stage.kind == "check" and #commands > 0 then
			table.insert(assignments, ui.text {
				table.concat(commands, "\n"),
				text_size = "$font.size.xs", color = "$text.secondary", wrap = true,
			})
		end
		for index, model_slot in models do
			table.insert(assignments, slot_chip(model_slot, if editable then function(model)
				update_model(index, model)
			end else nil, if show_controls and (stage.kind ~= "work" or #models > 1) then function()
				update_model(index, nil)
			end else nil, stage.name .. " model" .. (if #models > 1 then " " .. tostring(index) else "")))
		end
		if editable and ((#models == 0 and (stage.kind ~= "check" or show_controls)) or (stage.council and show_controls)) then
			table.insert(assignments, add_model(if #models == 0 then "Choose model" else "+ Add model", function(model)
				update_model(#models + 1, model)
			end))
		elseif #models == 0 and #commands == 0 then
			table.insert(assignments, ui.text { "No model assigned", text_size = "$font.size.xs", color = "$text.secondary" })
		end
		if stage.council then
			table.insert(assignments, badge.Badge { if stage.kind == "work" then "Parallel planning" else "Council", tone = "neutral", size = "sm" })
		elseif #models > 1 then
			table.insert(assignments, badge.Badge { "First model only", tone = "neutral", size = "sm" })
		end
		if show_controls then
			table.insert(assignments, StageSettings { task = task, stage_index = s_idx })
		end
		if editable and on_edit_process and stage.kind ~= "work" then
			table.insert(assignments, button {
				label = "Edit " .. stage.name .. " for Track A", tone = "secondary", size = "xs",
				on_click = function() on_edit_process(s_idx) end,
				ui.text { "Edit process", text_size = "$font.size.xs" },
			})
		end
		table.insert(cols, ui.column {
			id = `proposal-stage-{task.id}-{stage.id}`,
			grow = 1,
			basis = 0,
			min_w = 0,
			p = "$space.2",
			gap = "$space.1",
			justify = "center",
			if not hide_stage_titles
				then ui.text { stage.name, text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.secondary", wrap = true }
				else nil,
			ui.row { w_full = true, wrap = true, items = "center", gap = "$space.1", table.unpack(assignments) },
		})
	end
	local pipeline = ui.column {
		w_full = #stages <= 3,
		w = if #stages > 3 then #stages * 128 else nil,
		if #stages > 1 then ColumnLoops { task = task, editable = editable } else nil,
		ui.row { w_full = true, items = "stretch", cols },
	}
	return if #stages > 3 then ui.scroll_x { id = `proposal-tracks-scroll-{task.id}`, w_full = true, pipeline } else pipeline
end

type TrackEditorTarget = {
	task_id: string,
	track_id: number,
	stage_index: number?,
	shared_all_tracks: boolean?,
}
type DraftStep = tasks_store.TrackCheckStep & { id: number }

local function track_label(id: number): string
	return if id >= 1 and id <= 26 then string.char(64 + id) else tostring(id)
end

local function stage_failure_defaults(
	stages: { tasks_store.ResolvedSdlcStage },
	stage_index: number,
	proc: tasks_store.TrackProcess?
): { options: { select_field.Option }, target: string, max_loops: string }
	local stage = stages[stage_index]
	local is_check = stage.kind == "check"
	local options: { select_field.Option } = { { value = "stop", label = "Stop this track" } }
	local inherited_target = stage.loopTarget
	for earlier_idx = 1, stage_index - 1 do
		local earlier = stages[earlier_idx]
		table.insert(options, { value = earlier.id, label = "Return to " .. earlier.name })
		if not stage.loopTarget and earlier.kind == "work" and (stage.maxIterations or 0) > (if is_check then 0 else 1) then
			inherited_target = earlier.id
		end
	end
	local target = (if proc then proc.failure.target else inherited_target) or "stop"
	local limit = if proc then proc.failure.maxIterations else (stage.maxIterations or 0) - (if not is_check and not stage.loopTarget then 1 else 0)
	return {
		options = options,
		target = target,
		max_loops = tostring(math.max(1, limit)),
	}
end

local function track_stage_summary(
	track: tasks_store.ProposalTrack,
	stages: { tasks_store.ResolvedSdlcStage },
	stage_index: number
): string
	local stage = stages[stage_index]
	local proc = (track.processes or {})[stage.id]
	local summary: string
	if stage.kind == "check" then
		if proc then
			local n = #(proc.steps or {})
			summary = if n == 1 then "1 step" else `{n} steps`
		elseif #(stage.commands or {}) > 0 then
			summary = "Project checks"
		elseif #(stage.models or {}) > 0 then
			summary = slot_label(stage.models[1])
		else
			summary = "No steps"
		end
	else
		local models = effective_review_config(track, stage)
		if #models >= 2 then
			summary = `Council · {#models}`
		elseif #models == 1 then
			summary = slot_label(models[1])
		else
			summary = "No reviewer"
		end
	end
	local failure = stage_failure_defaults(stages, stage_index, proc)
	if failure.target ~= "stop" then
		local target_name = failure.target
		for idx = 1, stage_index - 1 do
			if stages[idx].id == failure.target then
				target_name = stages[idx].name
				break
			end
		end
		summary = `{summary} · ↻{failure.max_loops} → {target_name}`
	end
	return summary
end

local StageProcessDialog = ui.component(function(props: {
	task: tasks_store.ProjectTask,
	track: tasks_store.ProposalTrack,
	stage_index: number,
	shared_all_tracks: boolean?,
	close: () -> (),
}): Node
	local task, track = props.task, props.track
	local stages = task.sdlcStages or {}
	local stage_index = props.stage_index
	local stage = stages[stage_index]
	local tracks = if task.sdlcTracks and #task.sdlcTracks > 0 then task.sdlcTracks else { track }
	local can_scope = props.shared_all_tracks == true and #tracks > 1
	local scope = ui.use_state("all")
	local scope_options: { segmented.Option } = { { value = "all", label = "All tracks" } }
	for _, t in tracks do
		table.insert(scope_options, { value = tostring(t.id), label = "Track " .. track_label(t.id) })
	end

	local process = (track.processes or {})[stage.id]
	local is_check = stage.kind == "check"
	local open = ui.use_state(true)
	ui.effect(function()
		if not open:get() then props.close() end
	end)
	local saving = ui.use_state(false)
	local initial_rows: { DraftStep } = {}
	if is_check then
		for i, step in (if process then process.steps or {} else stage_steps(stage)) do
			table.insert(initial_rows, { id = i, kind = step.kind, command = step.command, model = step.model, instructions = step.instructions })
		end
	else
		for i, model in (if process then process.reviewers or {} else stage.models or {}) do
			table.insert(initial_rows, { id = i, kind = "model", model = model })
			if not process and not stage.council then break end
		end
	end
	local rows = ui.use_state(initial_rows)
	local revision = ui.use_state(0)
	local next_id = #initial_rows
	local quorum = ui.use_state((if process then process.quorum else stage.quorum) or "unanimous")
	local instructions = ui.use_state((if process then process.instructions else stage.instructions) or "")
	local failure_defaults = stage_failure_defaults(stages, stage_index, process)
	local on_failure = ui.use_state(failure_defaults.target)
	local max_loops = ui.use_state(failure_defaults.max_loops)

	local function edit_row(id: number, edit: (DraftStep) -> ())
		local list = table.clone(rows:peek())
		for index, row in list do
			if row.id == id then
				local next_row = table.clone(row)
				edit(next_row)
				list[index] = next_row
				rows:set(list)
				return
			end
		end
	end
	local function add_step(kind: "command" | "model")
		next_id += 1
		rows:push({ id = next_id, kind = kind })
		revision:add(1)
	end
	local function valid(): boolean
		local list = rows:get()
		if #list == 0 then return false end
		for _, row in list do
			if row.kind == "command" then
				if not string.find(row.command or "", "%S") then return false end
			elseif not row.model or (is_check and not string.find(row.instructions or "", "%S")) then
				return false
			end
		end
		if on_failure:get() ~= "stop" and not valid_loop_count(max_loops:get()) then
			return false
		end
		return true
	end

	local function target_track_ids(): { number }
		if can_scope then
			local chosen = scope:peek()
			if chosen == "all" then
				local ids: { number } = {}
				for _, t in tracks do
					table.insert(ids, t.id)
				end
				return ids
			end
			local tid = tonumber(chosen)
			if tid then return { tid } end
		end
		return { track.id }
	end

	local has_override = false
	if can_scope then
		for _, t in tracks do
			if (t.processes or {})[stage.id] ~= nil then
				has_override = true
				break
			end
		end
	else
		has_override = process ~= nil
	end

	local function apply_process(value: tasks_store.TrackProcess?, close_on_done: boolean)
		if saving:peek() then return end
		local ids = target_track_ids()
		saving:set(true)
		local remaining = #ids
		local all_ok = true
		for _, tid in ids do
			update_task(task, { trackEdit = { kind = "setProcess", trackId = tid, stageId = stage.id, process = value } }, function(ok)
				if not ok then all_ok = false end
				remaining -= 1
				if remaining == 0 then
					saving:set(false)
					if close_on_done and all_ok then open:set(false) end
				end
			end)
		end
	end

	local function save_stage()
		if saving:peek() or not valid() then return end
		local fail_target = on_failure:peek()
		local failure: tasks_store.TrackFailure = {
			target = if fail_target ~= "stop" then fail_target else nil,
			maxIterations = if fail_target ~= "stop" then (tonumber(max_loops:peek()) or 1) else 0,
		}
		local value: tasks_store.TrackProcess
		if is_check then
			local steps: { tasks_store.TrackCheckStep } = {}
			for _, row in rows:peek() do
				table.insert(steps, { kind = row.kind, model = row.model, command = row.command, instructions = row.instructions })
			end
			value = { kind = "check", steps = steps, failure = failure }
		else
			local reviewers: { tasks_store.ModelSlot } = {}
			for _, row in rows:peek() do
				if row.model then table.insert(reviewers, row.model) end
			end
			value = { kind = "review", reviewers = reviewers, instructions = instructions:peek(), quorum = quorum:peek(), failure = failure }
		end
		apply_process(value, true)
	end

	return dialog {
		open = open,
		size = "md",
		title = function(): string
			if can_scope then
				local chosen = scope:get()
				if chosen == "all" then
					return stage.name .. " · All tracks"
				end
				local tid = tonumber(chosen) or track.id
				return stage.name .. " · Track " .. track_label(tid)
			end
			return stage.name .. " · Track " .. track_label(track.id)
		end,
		body = task.title,
		hold = function() return saving:get() end,
		aside = if has_override then {
			label = "Reset to default",
			on_click = function() apply_process(nil, false) end,
		} else nil,
		confirm = {
			label = "Save",
			keep_open = true,
			busy = function() return saving:get() end,
			disabled = function() return saving:get() or not valid() end,
			on_click = save_stage,
		},
		build = function(): Node
			return ui.column {
				id = "proposal-track-process-editor",
				w_full = true,
				gap = "$space.3",
				if can_scope then ui.column {
					w_full = true, gap = "$space.1",
					ui.text { "Apply changes to", text_size = "$font.size.xs", color = "$text.secondary" },
					segmented { value = scope, fill = true, label = "Apply scope", options = scope_options },
				} else nil,
				if is_check then ui.column {
					w_full = true, gap = "$space.2",
					ui.row {
						w_full = true, items = "center", justify = "between", gap = "$space.2",
						ui.text { "Steps", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.secondary" },
						ui.row {
							items = "center", gap = "$space.1",
							button {
								label = "+ Command", tone = "secondary", size = "xs",
								on_click = function() add_step("command") end,
								ui.text { "+ Command", text_size = "$font.size.xs" },
							},
							button {
								label = "+ Model check", tone = "secondary", size = "xs",
								on_click = function() add_step("model") end,
								ui.text { "+ Model check", text_size = "$font.size.xs" },
							},
						},
					},
					ui.presence(function() return tostring(revision:get()) end, function(): Node
						local list = rows:peek()
						local nodes: { Node } = {}
						for index, row in list do
							local text = ui.use_state(if row.kind == "command" then row.command or "" else row.instructions or "")
							ui.effect(function()
								local value = text:get()
								edit_row(row.id, function(draft)
									if draft.kind == "command" then draft.command = value else draft.instructions = value end
								end)
							end)
							local function move(offset: number)
								local next_list = table.clone(rows:peek())
								local other = index + offset
								next_list[index], next_list[other] = next_list[other], next_list[index]
								rows:set(next_list)
								revision:add(1)
							end
							table.insert(nodes, ui.column {
								w_full = true, gap = "$space.2", p = "$space.2",
								rounded = "$radius.md", bg = "$surface.base", border = 1, border_color = "$border",
								ui.row {
									w_full = true, items = "center", justify = "between", gap = "$space.2",
									ui.text {
										if row.kind == "command" then `{index}. Command` else `{index}. Model verification`,
										text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.secondary",
									},
									ui.row {
										items = "center", gap = "$space.1",
										if index > 1 then IconButton {
											icon = "alt-arrow-up", label = "Move up", size = "sm", tone = "quiet",
											on_click = function() move(-1) end,
										} else nil,
										if index < #list then IconButton {
											icon = "alt-arrow-down", label = "Move down", size = "sm", tone = "quiet",
											on_click = function() move(1) end,
										} else nil,
										IconButton {
											icon = "close-thin", label = "Remove", size = "sm", tone = "danger",
											on_click = function()
												local next_list = table.clone(rows:peek())
												table.remove(next_list, index)
												rows:set(next_list)
												revision:add(1)
											end,
										},
									},
								},
								if row.kind == "command"
									then text_area { value = text, label = "Command", rows = 2, max_rows = 5, w_full = true }
									else ui.column {
										w_full = true, gap = "$space.2",
										TaskModelPicker {
											slot = row.model,
											label = "Choose verifier",
											on_change = function(model) edit_row(row.id, function(draft) draft.model = model end) end,
										},
										text_area { value = text, label = "Verification instructions", rows = 2, max_rows = 5, w_full = true },
									},
							})
						end
						return ui.column { w_full = true, gap = "$space.2", nodes }
					end, { w_full = true }),
				} else ui.column {
					w_full = true, gap = "$space.3",
					ui.column {
						w_full = true, gap = "$space.2",
						ui.row {
							w_full = true, items = "center", justify = "between", gap = "$space.2",
							ui.text { "Reviewers", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.secondary" },
							button {
								label = "+ Reviewer", tone = "secondary", size = "xs",
								on_click = function() add_step("model") end,
								ui.text { "+ Reviewer", text_size = "$font.size.xs" },
							},
						},
						ui.presence(function() return tostring(revision:get()) end, function(): Node
							local list = rows:peek()
							local nodes: { Node } = {}
							for index, row in list do
								table.insert(nodes, ui.row {
									w_full = true, items = "center", justify = "between", gap = "$space.2",
									p = "$space.2", rounded = "$radius.md", bg = "$surface.base", border = 1, border_color = "$border",
									ui.div {
										grow = 1, min_w = 0,
										TaskModelPicker {
											slot = row.model,
											label = "Choose reviewer",
											on_change = function(model) edit_row(row.id, function(draft) draft.model = model end) end,
										},
									},
									IconButton {
										icon = "close-thin", label = "Remove", size = "sm", tone = "danger",
										on_click = function()
											local next_list = table.clone(rows:peek())
											table.remove(next_list, index)
											rows:set(next_list)
											revision:add(1)
										end,
									},
								})
							end
							return ui.column { w_full = true, gap = "$space.2", nodes }
						end, { w_full = true }),
					},
					ui.show(function() return #rows:get() > 1 end, function()
						return ui.column {
							w_full = true, gap = "$space.1",
							ui.text { "Approval rule", text_size = "$font.size.xs", color = "$text.secondary" },
							segmented {
								value = quorum, fill = true, label = "Approval rule",
								options = {
									{ value = "unanimous", label = "Unanimous" },
									{ value = "majority", label = "Majority" },
									{ value = "anyApprove", label = "Any approval" },
								},
							},
						}
					end),
					text_area { label = "Review instructions", value = instructions, rows = 3, max_rows = 8, w_full = true },
				},
				if #failure_defaults.options > 1 then ui.row {
					w_full = true, items = "start", gap = "$space.2",
					ui.div {
						grow = 2, basis = 0, min_w = 0,
						select_field { label = "On failure", value = on_failure, options = failure_defaults.options, w_full = true },
					},
					ui.show(function() return on_failure:get() ~= "stop" end, function()
						return ui.div {
							w = 110, shrink = 0,
							text_field { label = "Max loops", value = max_loops, inputmode = "numeric", w_full = true },
						}
					end),
				} else nil,
			}
		end,
	}
end)

local TrackOverviewDialog = ui.component(function(props: {
	task: tasks_store.ProjectTask,
	track: tasks_store.ProposalTrack,
	close: () -> (),
	on_open_stage: (stage_index: number) -> (),
}): Node
	local task, track = props.task, props.track
	local stages = task.sdlcStages or {}
	local letter = track_label(track.id)
	local open = ui.use_state(true)
	ui.effect(function()
		if not open:get() then props.close() end
	end)
	local saving = ui.use_state(false)
	local first_stage = stages[1]
	local initial_impl = if first_stage and first_stage.kind == "work" then track.implementer or (first_stage.models or {})[1] else nil
	local draft_impl = ui.use_state(initial_impl)
	local impl_dirty = ui.use_state(false)
	local impl_rev = ui.use_state(0)

	local tracks = if task.sdlcTracks and #task.sdlcTracks > 0 then task.sdlcTracks else { track }
	local first_track_id = tracks[1].id
	local can_remove = #tracks > 1 and track.id ~= first_track_id
	local override_stage_ids: { string } = {}
	for sid, _ in (track.processes or {}) do
		table.insert(override_stage_ids, sid)
	end
	local has_overrides = #override_stage_ids > 0

	local function reset_track()
		if saving:peek() or not has_overrides then return end
		saving:set(true)
		local remaining = #override_stage_ids
		for _, sid in override_stage_ids do
			update_task(task, { trackEdit = { kind = "setProcess", trackId = track.id, stageId = sid, process = nil } }, function()
				remaining -= 1
				if remaining == 0 then saving:set(false) end
			end)
		end
	end

	local function save_track()
		if saving:peek() then return end
		local picked = draft_impl:peek()
		if impl_dirty:peek() and picked then
			saving:set(true)
			update_task(task, { trackEdit = { kind = "setImplementer", trackId = track.id, model = picked } }, function(ok)
				saving:set(false)
				if ok then open:set(false) end
			end)
			return
		end
		open:set(false)
	end

	local function remove_track()
		if saving:peek() or not can_remove then return end
		saving:set(true)
		update_task(task, { trackEdit = { kind = "remove", trackId = track.id } }, function(ok)
			saving:set(false)
			if ok then open:set(false) end
		end)
	end

	local stage_rows: { Node } = {}
	for stage_index, stage in stages do
		if stage.kind ~= "work" then
			if #stage_rows > 0 then table.insert(stage_rows, h_divider()) end
			local s_idx = stage_index
			table.insert(stage_rows, ui.row {
				w_full = true, items = "center", justify = "between", gap = "$space.2", px = "$space.3", py = "$space.2",
				ui.column {
					grow = 1, min_w = 0, gap = "$space.1",
					ui.text { stage.name, text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.primary" },
					ui.text { track_stage_summary(track, stages, s_idx), text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
				},
				IconButton {
					icon = "pen",
					label = "Edit " .. stage.name .. " for Track " .. letter,
					size = "sm",
					tone = "quiet",
					on_click = function() props.on_open_stage(s_idx) end,
				},
			})
		end
	end

	return dialog {
		open = open,
		size = "md",
		title = "Track " .. letter,
		body = task.title,
		hold = function() return saving:get() end,
		aside = if has_overrides then {
			label = "Reset track",
			on_click = reset_track,
		} else nil,
		confirm = {
			label = "Save",
			keep_open = true,
			busy = function() return saving:get() end,
			on_click = save_track,
		},
		build = function(): Node
			return ui.column {
				id = "proposal-track-overview-editor",
				w_full = true,
				gap = "$space.3",
				if first_stage and first_stage.kind == "work" then ui.column {
					w_full = true, gap = "$space.1",
					ui.text { "Implementer", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.secondary" },
					ui.presence(function() return tostring(impl_rev:get()) end, function(): Node
						return TaskModelPicker {
							slot = draft_impl:peek(),
							label = "Implementation model for Track " .. letter,
							on_change = function(selected)
								draft_impl:set(selected)
								impl_dirty:set(true)
								impl_rev:add(1)
							end,
						}
					end),
				} else nil,
				if #stage_rows > 0 then ui.column {
					w_full = true, gap = "$space.1",
					ui.text { "Pipeline stages", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.secondary" },
					ui.column {
						w_full = true, rounded = "$radius.md", bg = "$surface.base",
						border = 1, border_color = "$border", overflow = "hidden",
						stage_rows,
					},
				} else nil,
				if can_remove then ui.row {
					w_full = true, justify = "start",
					button {
						label = "Remove Track " .. letter,
						tone = "danger", size = "xs",
						disabled = function() return saving:get() end,
						on_click = remove_track,
						ui.row {
							items = "center", gap = "$space.1",
							icon { name = "trash-bin-minimalistic", size = 12 },
							ui.text { "Remove Track " .. letter, text_size = "$font.size.xs" },
						},
					},
				} else nil,
			}
		end,
	}
end)

local ARROW_WIDTH = 16
local TRACK_WIDTH = 52

local function default_track_model(task: tasks_store.ProjectTask): tasks_store.ModelSlot
	local tracks = task.sdlcTracks or {}
	local last = tracks[#tracks]
	if last and last.implementer then
		return last.implementer
	end
	local stages = task.sdlcStages or {}
	local first_stage = stages[1]
	local first_models: { tasks_store.ModelSlot }? = if first_stage then first_stage.models else nil
	if first_models and first_models[1] then
		return first_models[1]
	end
	if task.execution.implementer then
		return task.execution.implementer
	end
	local first = (catalog:peek().models or {})[1]
	if first then
		local prefix = first.harness .. "/"
		local id = if string.sub(first.value, 1, #prefix) == prefix then string.sub(first.value, #prefix + 1) else first.value
		return { harness = first.harness, model = id }
	end
	return { harness = "claude-code", model = "" }
end

local function lane_arrow_connector(): Node
	return ui.div {
		w = ARROW_WIDTH, shrink = 0, relative = true,
		ui.canvas {
			absolute = true, left = 0, right = 0, top = 0, bottom = 0, pointer_events = "none",
			draw = function(c, w, h)
				local cy = h / 2
				local tip_x = w - 2
				c:stroke(ui.path():move(0, cy):line(tip_x - 4, cy), "$border.strong", 1.5, { cap = "round" })
				c:fill(ui.path():move(tip_x, cy):line(tip_x - 5, cy - 3.5):line(tip_x - 5, cy + 3.5):close(), "$text.tertiary")
			end,
		},
	}
end

local function fan_out_connector(count: number): Node
	return ui.div {
		w = 18, shrink = 0, relative = true,
		ui.canvas {
			absolute = true, left = 0, right = 0, top = 0, bottom = 0, pointer_events = "none",
			draw = function(c, w, h)
				local cy = h / 2
				local tip_x = w - 2
				local mid_x = w * 0.45
				for i = 1, count do
					local ty = h * ((i - 0.5) / count)
					local path = ui.path():move(0, cy):cubic(mid_x, cy, mid_x, ty, tip_x - 4, ty)
					c:stroke(path, "$accent", 1.5, { cap = "round" })
					c:fill(ui.path():move(tip_x, ty):line(tip_x - 5, ty - 3):line(tip_x - 5, ty + 3):close(), "$accent")
				end
			end,
		},
	}
end

local function converge_connector(track_count: number): Node
	return ui.div {
		w = ARROW_WIDTH, shrink = 0, relative = true,
		ui.canvas {
			absolute = true, left = 0, right = 0, top = 0, bottom = 0, pointer_events = "none",
			draw = function(c, w, h)
				local cy = h / 2
				local tip_x = w - 2
				local mid_x = w * 0.48
				for i = 1, track_count do
					local sy = h * ((i - 0.5) / track_count)
					local path = ui.path():move(0, sy):cubic(mid_x, sy, mid_x, cy, tip_x - 4, cy)
					c:stroke(path, "$accent", 1.5, { cap = "round" })
				end
				c:fill(ui.path():move(tip_x, cy):line(tip_x - 5, cy - 3.5):line(tip_x - 5, cy + 3.5):close(), "$accent")
			end,
		},
	}
end

local function tracks_share_final_review(
	tracks: { tasks_store.ProposalTrack },
	stages: { tasks_store.ResolvedSdlcStage }
): boolean
	if #tracks <= 1 or #stages < 2 then
		return false
	end
	local final_stage = stages[#stages]
	if final_stage.kind ~= "review" then
		return false
	end
	local first_models, first_quorum, first_custom = effective_review_config(tracks[1], final_stage)
	local first_cfg = (tracks[1].processes or {})[final_stage.id]
	for i = 2, #tracks do
		local models, quorum, custom = effective_review_config(tracks[i], final_stage)
		local cfg = (tracks[i].processes or {})[final_stage.id]
		if custom ~= first_custom or quorum ~= first_quorum or not models_equal(models, first_models) then
			return false
		end
		if custom and first_cfg and cfg then
			if cfg.instructions ~= first_cfg.instructions
				or cfg.failure.target ~= first_cfg.failure.target
				or cfg.failure.maxIterations ~= first_cfg.failure.maxIterations then
				return false
			end
		end
	end
	return true
end

local function track_edit_button(
	task: tasks_store.ProjectTask,
	track: tasks_store.ProposalTrack,
	stage: tasks_store.ResolvedSdlcStage,
	stage_index: number,
	busy: () -> boolean,
	editor: State<TrackEditorTarget?>
): Node
	return button {
		label = "Edit " .. stage.name .. " for Track " .. track_label(track.id),
		tooltip = "Edit " .. stage.name,
		tone = "ghost", size = "xs", shrink = 0,
		disabled = busy,
		on_click = function()
			local current = editor:peek()
			if current and current.task_id == task.id and current.track_id == track.id and current.stage_index == stage_index and not current.shared_all_tracks then
				editor:set(nil)
			else
				editor:set({ task_id = task.id, track_id = track.id, stage_index = stage_index })
			end
		end,
		icon { name = "pen", size = 12 },
	}
end

local function track_overview_button(
	task: tasks_store.ProjectTask,
	track: tasks_store.ProposalTrack,
	busy: () -> boolean,
	editor: State<TrackEditorTarget?>
): Node
	local letter = track_label(track.id)
	return button {
		label = "Edit Track " .. letter,
		tooltip = "Edit Track " .. letter .. " settings",
		tone = "ghost", size = "xs", shrink = 0,
		disabled = busy,
		on_click = function()
			local current = editor:peek()
			if current and current.task_id == task.id and current.track_id == track.id and current.stage_index == nil then
				editor:set(nil)
			else
				editor:set({ task_id = task.id, track_id = track.id, stage_index = nil })
			end
		end,
		icon { name = "pen", size = 12 },
	}
end

local function track_stage_cell(
	task: tasks_store.ProjectTask,
	track: tasks_store.ProposalTrack,
	stage: tasks_store.ResolvedSdlcStage,
	stage_index: number,
	editable: boolean,
	unified: boolean?,
	busy: () -> boolean,
	editor: State<TrackEditorTarget?>
): Node
	local config = (track.processes or {})[stage.id]
	local models: { tasks_store.ModelSlot } = stage.models or {}
	local body_items: { Node } = {}
	if stage.kind == "work" then
		local model = if stage_index == 1 then track.implementer or models[1] else models[1]
		table.insert(body_items, if editable and stage_index == 1 then TaskModelPicker {
			slot = model, label = "Implementation model for Track " .. track_label(track.id),
			on_change = function(selected)
				update_task(task, { trackEdit = { kind = "setImplementer", trackId = track.id, model = selected } })
			end,
		} elseif model then slot_chip(model) else empty_cell())
	else
		local review_models: { tasks_store.ModelSlot } = {}
		if stage.kind == "check" then
			if config then
				for _, step in config.steps or {} do
					if step.kind == "model" and step.model then
						table.insert(body_items, slot_chip(step.model))
					elseif step.command then
						table.insert(body_items, ui.text { step.command, text_size = "$font.size.xs", wrap = true })
					end
				end
			else
				if #(stage.commands or {}) > 0 then
					table.insert(body_items, ui.text { "Project checks", text_size = "$font.size.xs", wrap = true })
				end
				for i, model in models do
					table.insert(body_items, slot_chip(model))
					if i == 1 and not stage.council then break end
				end
			end
		else
			review_models = effective_review_config(track, stage)
			if #review_models >= 2 then
				local chips: { Node } = {}
				for _, model in review_models do
					table.insert(chips, slot_chip(model))
				end
				table.insert(body_items, ui.row {
					w_full = true, items = "stretch", gap = "$space.1",
					fan_out_connector(#review_models),
					ui.column { grow = 1, min_w = 0, gap = "$space.1", items = "start", chips },
				})
			elseif #review_models == 1 then
				table.insert(body_items, slot_chip(review_models[1]))
			end
		end
		if not config and #models == 0 and #(stage.commands or {}) == 0 then
			table.insert(body_items, ui.text { "No process assigned", text_size = "$font.size.xs", wrap = true })
		end
		if stage.kind == "review" and #review_models >= 2 then
			table.insert(body_items, ui.text { `Council · {#review_models}`, text_size = "$font.size.xs", color = "$accent" })
		end
		if config and config.failure.target then
			table.insert(body_items, ui.text {
				"Rework · " .. tostring(config.failure.maxIterations),
				text_size = "$font.size.xs", color = "$text.secondary",
			})
		end
	end

	local show_edit = editable and stage.kind ~= "work"
	local content: { Node } = {}
	if not unified then
		table.insert(content, ui.row {
			w_full = true, items = "center", justify = "between", gap = "$space.1",
			ui.text { stage.name, text_size = "$font.size.xs", weight = "$font.weight.medium", wrap = true },
			if show_edit then track_edit_button(task, track, stage, stage_index, busy, editor) else nil,
		})
		for _, item in body_items do
			table.insert(content, item)
		end
	elseif show_edit then
		table.insert(content, ui.row {
			w_full = true, items = "start", justify = "between", gap = "$space.1",
			ui.column { grow = 1, min_w = 0, gap = "$space.1", items = "start", body_items },
			track_edit_button(task, track, stage, stage_index, busy, editor),
		})
	else
		for _, item in body_items do
			table.insert(content, item)
		end
	end

	return ui.column {
		id = `proposal-track-{task.id}-{track.id}-{stage.id}`,
		grow = 1, basis = 0, min_w = 0, p = "$space.2", gap = "$space.1", justify = "center", items = "start",
		bg = function()
			local active = editor:get()
			if active and active.task_id == task.id and active.track_id == track.id and active.stage_index == stage_index then
				return "$hover"
			end
			return "#00000000"
		end,
		content,
	}
end

local function track_assignments(
	task: tasks_store.ProjectTask,
	editable: boolean,
	unified: boolean?,
	editor: State<TrackEditorTarget?>
): Node
	local stages = task.sdlcStages or {}
	local raw_tracks = task.sdlcTracks
	local tracks: { tasks_store.ProposalTrack } = if raw_tracks and #raw_tracks > 0 then raw_tracks else { { id = 1 } }
	local busy = function() return (saving_models:get()[task.id] or 0) > 0 end
	local converged = tracks_share_final_review(tracks, stages)
	local body: Node

	if converged then
		local final_idx = #stages
		local final_stage = stages[final_idx]
		local upstream_stages: { tasks_store.ResolvedSdlcStage } = {}
		for i = 1, final_idx - 1 do
			table.insert(upstream_stages, stages[i])
		end
		local shared_models = effective_review_config(tracks[1], final_stage)
		local shared_cfg = (tracks[1].processes or {})[final_stage.id]
		local left_rows: { Node } = {}
		for index, track in tracks do
			local cells: { Node } = {}
			table.insert(cells, ui.column {
				w = TRACK_WIDTH, shrink = 0, items = "center", justify = "center", gap = "$space.1",
				ui.text { track_label(track.id), text_size = "$font.size.xs", weight = "$font.weight.medium" },
				ui.row {
					items = "center", justify = "center", gap = 0,
					if editable then track_overview_button(task, track, busy, editor) else nil,
					if editable and index > 1 then button {
						label = "Remove track " .. track_label(track.id), size = "xs", tone = "ghost", disabled = busy,
						on_click = function() update_task(task, { trackEdit = { kind = "remove", trackId = track.id } }) end,
						icon { name = "close-thin", size = 12 },
					} else nil,
				},
			})
			table.insert(cells, v_divider())
			for stage_index = 1, final_idx - 1 do
				if stage_index > 1 then
					table.insert(cells, lane_arrow_connector())
				end
				table.insert(cells, track_stage_cell(task, track, stages[stage_index], stage_index, editable, unified, busy, editor))
			end
			if index > 1 then table.insert(left_rows, h_divider()) end
			if #upstream_stages > 1 then
				table.insert(left_rows, ui.row {
					w_full = true,
					ui.div { w = TRACK_WIDTH + 1, shrink = 0 },
					ui.column { grow = 1, min_w = 0, ColumnLoops { task = task, track = track, stages = upstream_stages, compact = true, editable = editable } },
				})
			end
			table.insert(left_rows, ui.row { w_full = true, items = "stretch", cells })
		end

		local shared_content: { Node } = {}
		if not unified then
			table.insert(shared_content, ui.text { final_stage.name, text_size = "$font.size.xs", weight = "$font.weight.medium", wrap = true })
		end
		local shared_edit_btn: Node? = nil
		if editable then
			shared_edit_btn = button {
				id = `proposal-track-{task.id}-shared-{final_stage.id}`,
				label = "Edit " .. final_stage.name .. " for all tracks",
				tooltip = "Edit " .. final_stage.name,
				tone = "ghost", size = "xs", shrink = 0,
				disabled = busy,
				on_click = function()
					local current = editor:peek()
					if current and current.task_id == task.id and current.stage_index == final_idx and current.shared_all_tracks then
						editor:set(nil)
					else
						editor:set({ task_id = task.id, track_id = tracks[1].id, stage_index = final_idx, shared_all_tracks = true })
					end
				end,
				icon { name = "pen", size = 12 },
			}
		end
		table.insert(shared_content, ui.row {
			w_full = true, items = "center", justify = "between", wrap = true, gap = "$space.1",
			badge.Badge { "Shared reviewer", tone = "accent", size = "sm" },
			shared_edit_btn,
		})
		if #shared_models >= 2 then
			local chips: { Node } = {}
			for _, model in shared_models do
				table.insert(chips, slot_chip(model))
			end
			table.insert(shared_content, ui.row {
				w_full = true, items = "stretch", gap = "$space.1",
				fan_out_connector(#shared_models),
				ui.column { grow = 1, min_w = 0, gap = "$space.1", items = "start", chips },
			})
		elseif #shared_models == 1 then
			table.insert(shared_content, slot_chip(shared_models[1]))
		else
			table.insert(shared_content, ui.text { "No process assigned", text_size = "$font.size.xs", wrap = true })
		end
		if shared_cfg and shared_cfg.failure.target then
			table.insert(shared_content, ui.text {
				"Rework · " .. tostring(shared_cfg.failure.maxIterations),
				text_size = "$font.size.xs", color = "$text.secondary",
			})
		end

		if #stages > 1 and #upstream_stages <= 1 then
			local track_loop_rows: { Node } = {}
			for _, track in tracks do
				table.insert(track_loop_rows, ui.row {
					w_full = true, items = "center",
					ui.div {
						w = TRACK_WIDTH + 1, shrink = 0, items = "center", justify = "center",
						if #tracks > 1 then ui.text { track_label(track.id), text_size = "$font.size.xs", color = "$text.tertiary" } else nil,
					},
					ui.column { grow = 1, min_w = 0, ColumnLoops { task = task, track = track, compact = true, editable = editable } },
				})
			end
			body = ui.column {
				w_full = true,
				ui.column { w_full = true, track_loop_rows },
				ui.row {
					w_full = true, items = "stretch",
					ui.column {
						grow = #stages - 1, basis = 0, min_w = 0,
						left_rows,
					},
					converge_connector(#tracks),
					ui.column {
						grow = 1, basis = 0, min_w = 0, p = "$space.2", gap = "$space.1", justify = "center", items = "start",
						bg = function()
							local active = editor:get()
							if active and active.task_id == task.id and active.stage_index == final_idx then
								return "$hover"
							end
							return "#00000000"
						end,
						shared_content,
					},
				},
			}
		else
			body = ui.row {
				w_full = true, items = "stretch",
				ui.column {
					grow = #stages - 1, basis = 0, min_w = 0,
					left_rows,
				},
				converge_connector(#tracks),
				ui.column {
					grow = 1, basis = 0, min_w = 0, p = "$space.2", gap = "$space.1", justify = "center", items = "start",
					bg = function()
						local active = editor:get()
						if active and active.task_id == task.id and active.stage_index == final_idx then
							return "$hover"
						end
						return "#00000000"
					end,
					shared_content,
				},
			}
		end
	else
		local rows: { Node } = {}
		for index, track in tracks do
			local cells: { Node } = {}
			table.insert(cells, ui.column {
				w = TRACK_WIDTH, shrink = 0, items = "center", justify = "center", gap = "$space.1",
				ui.text { track_label(track.id), text_size = "$font.size.xs", weight = "$font.weight.medium" },
				ui.row {
					items = "center", justify = "center", gap = 0,
					if editable then track_overview_button(task, track, busy, editor) else nil,
					if editable and index > 1 then button {
						label = "Remove track " .. track_label(track.id), size = "xs", tone = "ghost", disabled = busy,
						on_click = function() update_task(task, { trackEdit = { kind = "remove", trackId = track.id } }) end,
						icon { name = "close-thin", size = 12 },
					} else nil,
				},
			})
			table.insert(cells, v_divider())
			for stage_index, stage in stages do
				if stage_index > 1 then
					table.insert(cells, lane_arrow_connector())
				end
				table.insert(cells, track_stage_cell(task, track, stage, stage_index, editable, unified, busy, editor))
			end
			if index > 1 then table.insert(rows, h_divider()) end
			if #stages > 1 then
				table.insert(rows, ui.row {
					w_full = true,
					ui.div { w = TRACK_WIDTH + 1, shrink = 0 },
					ui.column { grow = 1, min_w = 0, ColumnLoops { task = task, track = track, compact = true, editable = editable } },
				})
			end
			table.insert(rows, ui.row { w_full = true, items = "stretch", cells })
		end
		body = ui.column { w_full = true, rows }
	end

	local pipeline = ui.column {
		w_full = #stages <= 3,
		w = if #stages > 3 then TRACK_WIDTH + #stages * 120 else nil,
		if not unified and #stages > 1 then ui.row {
			w_full = true,
			ui.div { w = TRACK_WIDTH + 1, shrink = 0 },
			ui.column { grow = 1, min_w = 0, ColumnLoops { task = task, editable = editable } },
		} else nil,
		body,
	}
	return if #stages > 3 then ui.scroll_x { id = `proposal-tracks-scroll-{task.id}`, w_full = true, pipeline } else pipeline
end

local function render_task_row(
	t: tasks_store.ProjectTask,
	dependency_title: (id: string) -> string?,
	on_open_row: ((tasks_store.ProjectTask) -> ())?,
	unified_stages: boolean?,
	editor: State<TrackEditorTarget?>
): Node
	local sk = tasks_store.status_kind(t)
	local editable = sk == "proposed"
	local deps = t.declaredDeps or {}
	local has_stages = #(t.sdlcStages or {}) > 0
	local has_pipeline = has_stages or t.sdlcOverrides ~= nil
	local domain = tasks_store.domain_label(t.domain)
	local details_open = function(): boolean
		return expanded_tasks:get()[t.id] == true
	end
	local stage_count = #(t.sdlcStages or {})
	local first_stage = (t.sdlcStages or {})[1]
	local show_tracks = has_stages and (unified_stages or first_stage.id == "implementation" or #(t.sdlcTracks or {}) > 0)
	local function edit_first_track(stage_index: number)
		if (saving_models:peek()[t.id] or 0) == 0 then
			editor:set({ task_id = t.id, track_id = 1, stage_index = stage_index })
		end
	end
	local left_grow = if unified_stages then 3 else 4
	local right_grow = if unified_stages and stage_count > 0 then stage_count * 2 else 6

	return ui.column {
		w_full = true,
		rounded = "$radius.lg",
		border = 1,
		overflow = "hidden",
		bg = function(): string
			return if details_open() then "$surface.raised" else "$surface.base"
		end,
		border_color = function(): string
			return if details_open() then "$border.strong" else "$border.subtle"
		end,
		ui.row {
			w_full = true,
			items = "stretch",
			ui.column {
				grow = left_grow,
				basis = 0,
				min_w = 180,
				p = "$space.3",
				gap = "$space.2",
				justify = "center",
				items = "start",
				ui.row {
					w_full = true,
					gap = "$space.2",
					items = "center",
					role = "button",
					focusable = true,
					cursor = "pointer",
					label = t.title,
					on_click = function()
						expanded_tasks:set_key(t.id, not details_open())
					end,
					ui.show(details_open, function(): Node
						return icon { name = "alt-arrow-down", size = 12, color = "$text.secondary" }
					end, function(): Node
						return icon { name = "alt-arrow-right", size = 12, color = "$text.tertiary" }
					end),
					ui.column {
						grow = 1,
						min_w = 0,
						gap = "$space.1",
						ui.row {
							items = "center",
							wrap = true,
							gap = "$space.2",
							ui.text {
								t.title,
								text_size = "$font.size.sm",
								line_height = "$font.line.sm",
								weight = "$font.weight.medium",
								color = "$text.primary",
								wrap = true,
							},
							if not editable then status_pill(t) else nil,
						},
						ui.text {
							function(): string
								local titles = {}
								for _, id in deps do
									table.insert(titles, dependency_title(id) or id)
								end
								local timing = if #titles == 0 then "Starts first" else "After " .. table.concat(titles, ", ")
								return domain .. " · " .. timing
							end,
							text_size = "$font.size.xs",
							line_height = "$font.line.xs",
							color = "$text.tertiary",
							wrap = true,
						},
					},
				},
				if editable and has_stages then button {
					label = "+ Add track",
					tone = "ghost",
					size = "xs",
					disabled = function() return (saving_models:get()[t.id] or 0) > 0 end,
					on_click = function()
						update_task(t, { trackEdit = { kind = "add", model = default_track_model(t) } })
					end,
					ui.text { "+ Add track", text_size = "$font.size.xs" },
				} else nil,
			},
			v_divider(),
			ui.column {
				grow = right_grow,
				basis = 0,
				min_w = 260,
				justify = "center",
				if show_tracks then track_assignments(t, editable, unified_stages, editor)
				else ui.show(function() return editable and details_open() end, function()
					return if has_stages
						then stage_assignments(t, true, true, unified_stages, edit_first_track)
						elseif has_pipeline then ui.text { "No stages apply to this task", p = "$space.2", color = "$text.secondary" }
						else task_assignments(t, true, true)
				end, function()
					return if has_stages
						then stage_assignments(t, editable, false, unified_stages, edit_first_track)
						elseif has_pipeline then ui.text { "No stages apply to this task", p = "$space.2", color = "$text.secondary" }
						else task_assignments(t, editable, false)
				end),
			},
		},
		ui.show(details_open, function(): Node
			local criteria: { Node } = {}
			for _, item in t.acceptanceCriteria or {} do
				table.insert(criteria, ui.text { "• " .. item, text_size = "$font.size.xs", color = "$text.primary", wrap = true })
			end
			return ui.column {
				w_full = true,
				h_divider(),
				ui.column {
					w_full = true,
					p = "$space.3",
					gap = "$space.2",
					ui.text { t.goal, text_size = "$font.size.sm", color = "$text.primary", wrap = true },
					if #criteria > 0 then ui.column {
						w_full = true,
						p = "$space.2",
						gap = "$space.1",
						rounded = "$radius.md",
						bg = "$surface.base",
						border = 1,
						border_color = "$border.subtle",
						ui.text { "Acceptance criteria", text_size = "$font.size.xs", color = "$text.secondary" },
						ui.column { w_full = true, gap = "$space.1", table.unpack(criteria) },
					} else nil,
					if on_open_row then ui.row {
						w_full = true,
						justify = "end",
						button {
							tone = "ghost",
							size = "xs",
							on_click = function() if on_open_row then on_open_row(t) end end,
							ui.row {
								items = "center",
								gap = "$space.1",
								ui.text { "Open on task board", text_size = "$font.size.xs" },
								icon { name = "arrow-up-right", size = 12 },
							},
						},
					} else nil,
				},
			}
		end),
	}
end

local function pipeline_from_task(task: tasks_store.ProjectTask): { tasks_store.SdlcStage }
	local track1 = (task.sdlcTracks or {})[1]
	local track1_procs: { [string]: tasks_store.TrackProcess }? = if track1 then track1.processes else nil
	local out: { tasks_store.SdlcStage } = {}
	for stage_index, stage in (task.sdlcStages or {}) do
		local proc: tasks_store.TrackProcess? = if track1_procs then track1_procs[stage.id] else nil
		local models: { any } = {}
		local commands: { string } = {}
		local council = stage.council == true
		local quorum = stage.quorum or "unanimous"
		local instructions = stage.instructions or ""
		local loop_target = stage.loopTarget
		local max_iterations = stage.maxIterations
		if stage.kind == "work" then
			if stage_index == 1 and track1 and track1.implementer then
				models = { track1.implementer }
			else
				models = table.clone(stage.models or {})
			end
		elseif stage.kind == "check" and proc then
			for _, step in (proc.steps or {}) do
				if step.kind == "command" and step.command then
					table.insert(commands, step.command)
				elseif step.kind == "model" and step.model then
					table.insert(models, step.model)
				end
			end
			council = #models > 1
			loop_target = proc.failure.target
			max_iterations = proc.failure.maxIterations
		elseif stage.kind == "review" and proc then
			local reviewers: { tasks_store.ModelSlot } = proc.reviewers or {}
			models = table.clone(reviewers)
			council = #reviewers > 1
			quorum = proc.quorum or "unanimous"
			instructions = proc.instructions or ""
			loop_target = proc.failure.target
			max_iterations = proc.failure.maxIterations
		else
			models = table.clone(stage.models or {})
			commands = table.clone(stage.commands or {})
		end
		table.insert(out, {
			id = stage.id,
			name = stage.name,
			kind = stage.kind,
			models = models,
			council = council,
			quorum = quorum,
			commands = commands,
			instructions = instructions,
			onlySlants = {},
			slantOverrides = {},
			maxIterations = max_iterations,
			loopTarget = loop_target,
		})
	end
	return out
end

local function save_pipeline_default(scope: "project" | "global", project_id: string, stages: { tasks_store.SdlcStage })
	if scope == "global" then
		tasks_store.global_model_prefs:set_key("sdlc_pipeline", stages)
		tasks_store.sync_sdlc_pipeline_to_engine("global", nil, stages, nil)
		return
	end
	local all = table.clone(tasks_store.project_model_prefs:peek())
	local entry = if type(all[project_id]) == "table" then table.clone(all[project_id]) else {}
	entry.sdlc_pipeline = stages
	all[project_id] = entry
	tasks_store.project_model_prefs:set(all)
	tasks_store.sync_sdlc_pipeline_to_engine("project", project_id, stages, nil)
end

local SaveDefaultsButtons = ui.component(function(props: { project_id: string, tasks: () -> { tasks_store.ProjectTask } }): Node
	local function save_for(chosen: "project" | "global")
		local source_task: tasks_store.ProjectTask? = nil
		for _, task in props.tasks() do
			if #(task.sdlcStages or {}) > 0 then
				source_task = task
				break
			end
		end
		if not source_task then return end
		save_pipeline_default(chosen, props.project_id, pipeline_from_task(source_task))
		toast.show {
			title = if chosen == "global" then "Saved as global default" else "Saved as project default",
			tone = "success",
		}
	end
	local function default_button(label: string, scope: "project" | "global"): Node
		return button {
			tone = "ghost",
			size = "sm",
			shrink = 0,
			on_click = function() save_for(scope) end,
			ui.row {
				items = "center", gap = "$space.1",
				icon { name = "download", size = 14 },
				ui.text { label, text_size = "$font.size.xs" },
			},
		}
	end
	return ui.show(function(): boolean
		for _, task in props.tasks() do
			if #(task.sdlcStages or {}) > 0 then
				return true
			end
		end
		return false
	end, function(): Node
		return ui.row {
			items = "center", wrap = true, gap = "$space.2",
			default_button("Save to project default", "project"),
			default_button("Save to global default", "global"),
		}
	end)
end)

local function domain_key_of(domain: any): string
	if type(domain) == "string" then
		return string.lower(domain)
	elseif type(domain) == "table" then
		if type(domain.custom) == "string" then
			return "custom:" .. domain.custom
		end
	end
	return "general"
end

local function domain_from_key(key: string): any
	if string.sub(key, 1, 7) == "custom:" then
		return { custom = string.sub(key, 8) }
	end
	return key
end

local function workflow_label_for(task: tasks_store.ProjectTask, workflows: { tasks_store.WorkflowPreset }): string
	if task.workflowId and task.workflowId ~= "" then
		for _, wf in workflows do
			if wf.id == task.workflowId then
				return wf.name
			end
		end
	end
	if #(task.sdlcTracks or {}) > 1 then
		return "Custom parallel"
	end
	return "Default"
end

local function labeled_control(label: string, control: Node): Node
	return ui.column {
		gap = ui.raw(3, "micro label gap"),
		items = "start",
		ui.text {
			label,
			text_size = ui.raw(10, "dropdown micro label"),
			weight = "$font.weight.medium",
			color = "$text.tertiary",
		},
		control,
	}
end

local ProposalBatchWorkflowPicker = ui.component(function(props: {
	proposal_id: string,
	project_id: string,
	tasks: () -> { tasks_store.ProjectTask },
}): Node
	local batch_val = ui.use_state("__mixed__")
	local workflows = tasks_store.effective_workflows("project", props.project_id, true)
	local active_id = tasks_store.active_workflow_id("project", props.project_id, true)

	local list = props.tasks()
	local shared: string? = nil
	local all_same = #list > 0
	for i, item in list do
		local wid = item.workflowId or active_id
		if i == 1 then
			shared = wid
		elseif shared ~= wid then
			all_same = false
			break
		end
	end
	local current = if all_same and shared then shared else "__mixed__"
	if batch_val:peek() ~= current then
		batch_val:set(current)
	end

	local opts: { select_field.Option } = {
		{ value = "__mixed__", label = "Apply workflow to all…", disabled = true },
	}
	for _, wf in workflows do
		table.insert(opts, {
			value = wf.id,
			label = wf.name,
		})
	end

	return ui.div {
		id = `proposal-batch-workflow-{props.proposal_id}`,
		w = 220,
		shrink = 0,
		select_field {
			name = "Apply workflow to all",
			value = batch_val,
			options = opts,
			size = "sm",
			w_full = true,
			on_change = function(wf_id: any)
				if type(wf_id) ~= "string" or wf_id == "__mixed__" then
					return
				end
				for _, item in props.tasks() do
					if tasks_store.status_kind(item) == "proposed" then
						update_task(item, { workflowId = wf_id })
					end
				end
			end,
		},
	}
end)

local TaskWorkflowSelect = ui.component(function(props: {
	task: tasks_store.ProjectTask,
	project_id: string,
	editable: boolean,
}): Node
	local t = props.task
	local workflows = tasks_store.effective_workflows("project", props.project_id, true)
	local active_id = tasks_store.active_workflow_id("project", props.project_id, true)

	local wf_val = ui.use_state(t.workflowId or active_id)
	local cur_wf = t.workflowId or active_id
	if wf_val:peek() ~= cur_wf then
		wf_val:set(cur_wf)
	end
	local wf_opts: { select_field.Option } = {}
	for _, wf in workflows do
		table.insert(wf_opts, {
			value = wf.id,
			label = wf.name,
		})
	end

	return ui.div {
		id = `proposal-task-workflow-{t.id}`,
		w = 190,
		shrink = 0,
		select_field {
			name = "Task workflow",
			value = wf_val,
			options = wf_opts,
			size = "sm",
			w_full = true,
			disabled = not props.editable,
			on_change = function(v: any)
				if type(v) == "string" then
					update_task(t, { workflowId = v })
				end
			end,
		},
	}
end)

local TaskSlantSelect = ui.component(function(props: {
	task: tasks_store.ProjectTask,
	project_id: string,
	editable: boolean,
}): Node
	local t = props.task

	local slant_val = ui.use_state(domain_key_of(t.domain))
	local cur_slant = domain_key_of(t.domain)
	if slant_val:peek() ~= cur_slant then
		slant_val:set(cur_slant)
	end
	local slant_opts: { select_field.Option } = {
		{ value = "general", label = "Default" },
		{ value = "frontend", label = "Frontend" },
		{ value = "backend", label = "Backend" },
		{ value = "infra", label = "Infra" },
	}
	if string.sub(cur_slant, 1, 7) == "custom:" then
		table.insert(slant_opts, { value = cur_slant, label = string.sub(cur_slant, 8) })
	end

	return ui.div {
		id = `proposal-task-slant-{t.id}`,
		w = 120,
		shrink = 0,
		select_field {
			name = "Task slant",
			value = slant_val,
			options = slant_opts,
			size = "sm",
			w_full = true,
			disabled = not props.editable,
			on_change = function(v: any)
				if type(v) == "string" then
					local mapped_wf = tasks_store.workflow_id_for_slant("project", props.project_id, v)
					if mapped_wf and mapped_wf ~= "" and mapped_wf ~= t.workflowId then
						update_task(t, { domain = domain_from_key(v), workflowId = mapped_wf })
					else
						update_task(t, { domain = domain_from_key(v) })
					end
				end
			end,
		},
	}
end)

local function effective_stage_models(
	track: tasks_store.ProposalTrack,
	st: tasks_store.ResolvedSdlcStage,
	s_idx: number,
	is_multi_track: boolean
): { tasks_store.ModelSlot }
	local cfg = (track.processes or {})[st.id]
	if st.kind == "work" then
		if s_idx == 1 and track.implementers and #track.implementers > 0 then
			return track.implementers
		elseif is_multi_track and s_idx == 1 and track.implementer then
			return { track.implementer }
		elseif st.models and #st.models > 0 then
			return st.models
		elseif s_idx == 1 and track.implementer then
			return { track.implementer }
		end
		return {}
	elseif st.kind == "check" then
		if cfg and cfg.steps then
			for _, step in cfg.steps do
				if step.kind == "model" and step.model then
					return { step.model }
				end
			end
		end
		-- Check stages expose a single model in the inspector.
		return if st.models and st.models[1] then { st.models[1] } else {}
	end
	local reviewers = effective_review_config(track, st)
	return reviewers
end

local function pick_additional_proposal_model(
	task: tasks_store.ProjectTask,
	existing: { tasks_store.ModelSlot }
): tasks_store.ModelSlot
	local used: { [string]: boolean } = {}
	for _, m in existing do
		if type(m.model) == "string" and m.model ~= "" then
			used[`{m.harness}/{m.model}`] = true
			used[m.model] = true
		end
	end
	for _, entry in catalog:peek().models or {} do
		local prefix = entry.harness .. "/"
		local id = if string.sub(entry.value, 1, #prefix) == prefix then string.sub(entry.value, #prefix + 1) else entry.value
		if id ~= "" and not used[entry.value] and not used[id] then
			return { harness = entry.harness, model = id, effort = default_effort_for_entry(entry) }
		end
	end
	return default_track_model(task)
end

local function stage_primary_slot(track: tasks_store.ProposalTrack, st: tasks_store.ResolvedSdlcStage, s_idx: number): tasks_store.ModelSlot?
	return effective_stage_models(track, st, s_idx, false)[1]
end

local function stage_logo_node(slot: tasks_store.ModelSlot?): Node
	if slot and (slot.harness ~= "" or slot.model ~= "") then
		local m = catalog_model(slot)
		local mark = ModelMaker(slot.harness, slot.model, if m and m.provider then m.provider.id else nil, true)
			or ModelCarousel.harness_to_mark(slot.harness)
		return AgentMark { label = slot_label(slot), mark = mark, seed = slot.harness, size = 15, bare = true }
	end
	return ui.div { w = 6, h = 6, shrink = 0, rounded = "$radius.full", bg = "$text.tertiary" }
end

local function proposal_forward_connector(arrow_w: number, highlighted: boolean): Node
	return ui.canvas {
		w = arrow_w,
		h = 24,
		shrink = 0,
		pointer_events = "none",
		draw = function(c, w, h)
			local mid = h / 2
			local col = if highlighted then "$accent" else "$border.strong"
			c:circle(2.5, mid, 2.2, col)
			c:line(4.5, mid, w - 7, mid, col, 1.5, { cap = "round" })
			local head = ui.path()
				:move(w - 1.5, mid)
				:line(w - 7.5, mid - 3.5)
				:line(w - 7.5, mid + 3.5)
				:close()
			c:fill(head, col)
		end,
	}
end

local function split_list(input: string): { string }
	local result = {}
	for item in string.gmatch(input, "[^,]+") do
		local value = string.match(item, "^%s*(.-)%s*$")
		if value and value ~= "" then table.insert(result, value) end
	end
	return result
end

local DraftFields = ui.component(function(props: { task: tasks_store.ProjectTask }): Node
	local t = props.task
	local open = ui.use_state(false)
	local goal = ui.use_state(t.goal)
	local paths = ui.use_state(table.concat(t.expectedPaths or {}, ", "))
	local deps = ui.use_state(table.concat(t.declaredDeps or {}, ", "))
	local check = ui.use_state("")
	return ui.column {
		w_full = true, gap = "$space.2",
		button {
			label = "Edit scope and checks", size = "xs", tone = "ghost",
			on_click = function() open:toggle() end,
			ui.text { "Edit scope and checks", text_size = "$font.size.xs" },
		},
		ui.presence(function() return open:get() end, function(visible: boolean): Node
			if not visible then return ui.div {} end
			local existing = (t.verification and t.verification.commands) or {}
			return ui.column {
				w_full = true, gap = "$space.2",
				text_field { value = goal, placeholder = "Task goal" },
				text_field { value = paths, placeholder = "Candidate files or folders, comma-separated" },
				ui.text { `Task ID · {t.id}`, text_size = "$font.size.xs", wrap = true },
				text_field { value = deps, placeholder = "Prerequisite task IDs, comma-separated" },
				if #existing > 0 then ui.text { table.concat(existing, "\n"), text_size = "$font.size.xs", wrap = true } else nil,
				text_field { value = check, placeholder = "Add a required verification command" },
				button {
					label = "Save draft", size = "xs", tone = "secondary",
					disabled = function() return not string.find(goal:get(), "%S") or (saving_models:get()[t.id] or 0) > 0 end,
					on_click = function()
						local patch: any = { goal = goal:peek(), expectedPaths = split_list(paths:peek()), declaredDeps = split_list(deps:peek()) }
						if string.find(check:peek(), "%S") then
							local verification: any = table.clone(t.verification or {})
							verification.commands = table.clone(existing)
							table.insert(verification.commands, check:peek())
							verification.runCiGate = true
							patch.verification = verification
						end
						update_task(t, patch, function(ok) if ok then open:set(false) end end)
					end,
					ui.text { "Save draft", text_size = "$font.size.xs" },
				},
			}
		end),
	}
end)

local function TaskOption1DBody(
	t: tasks_store.ProjectTask,
	project_id: string,
	dependency_title: (id: string) -> string?,
	on_open_row: ((tasks_store.ProjectTask) -> ())?,
	editor: State<TrackEditorTarget?>
): Node
	local sk = tasks_store.status_kind(t)
	local editable = sk == "proposed"
	local busy = function(): boolean
		return (saving_models:get()[t.id] or 0) > 0
	end
	local stages = t.sdlcStages or {}
	local has_stages = #stages > 0
	local tracks: { tasks_store.ProposalTrack } = if #(t.sdlcTracks or {}) > 0
		then (t.sdlcTracks :: { tasks_store.ProposalTrack })
		else { { id = 1, implementer = if has_stages and stages[1].models then stages[1].models[1] else nil, processes = {} } }
	local selected_track_idx = math.clamp(selected_track_by_task:get()[t.id] or 1, 1, #tracks)
	local active_track = tracks[selected_track_idx] or tracks[1]

	-- Horizontal flow diagram with slim single-line provider-logo nodes and smooth multi-lane loopback rails
	local flow_node: Node
	if has_stages then
		local track_diagrams: { Node } = {}
		local multi = #tracks > 1
		local card_w = if multi then 188 else 204
		local arrow_w = 24

		for t_i, tr in tracks do
			local track = tr
			local t_idx = t_i
			local is_active_track = t_idx == selected_track_idx
			local row_cards: { Node } = {}
			local loop_edges: { { from_idx: number, to_idx: number, iters: number, is_check: boolean } } = {}
			local stage_index_by_id: { [string]: number } = {}
			for s_idx, st in stages do
				stage_index_by_id[st.id] = s_idx
			end

			for s_idx, st in stages do
				local cfg = (track.processes or {})[st.id]
				local stage_models = effective_stage_models(track, st, s_idx, multi)
				local logo_icons: { Node } = {}
				local visible_logos = math.min(3, #stage_models)
				if #stage_models > 0 then
					for m_i = 1, visible_logos do
						table.insert(logo_icons, ui.div {
							absolute = true, left = (m_i - 1) * 10, top = 0,
							w = 15, h = 15,
							stage_logo_node(stage_models[m_i]),
						})
					end
				else
					table.insert(logo_icons, stage_logo_node(nil))
				end

				if s_idx > 1 and st.kind ~= "work" then
					local fail_target: string? = if cfg then cfg.failure.target else st.loopTarget
					local fail_iters: number = if cfg then cfg.failure.maxIterations else (st.maxIterations or 0)
					if fail_target and fail_iters > 0 and stage_index_by_id[fail_target] and stage_index_by_id[fail_target] < s_idx then
						table.insert(loop_edges, {
							from_idx = s_idx,
							to_idx = stage_index_by_id[fail_target],
							iters = fail_iters,
							is_check = st.kind == "check",
						})
					end
				end

				local function is_focus_node(): boolean
					local cur_idx = math.clamp(selected_stage_by_task:get()[t.id] or 1, 1, math.max(1, #stages))
					return is_active_track and s_idx == cur_idx
				end
				table.insert(row_cards, ui.button {
					id = `proposal-flow-{t.id}-{t_idx}-{st.id}`,
					w = card_w,
					shrink = 0,
					px = "$space.3",
					py = "$space.2",
					rounded = "$radius.md",
					bg = function(): string
						return if is_focus_node() then "$zeron.selected.bg" else "$surface.raised"
					end,
					border = 1,
					border_color = function(): string
						return if is_focus_node() then "$accent" else "$border"
					end,
					shadow = "$zeron.lift",
					cursor = "pointer",
					on_click = function()
						if (selected_track_by_task:peek()[t.id] or 1) ~= t_idx then
							selected_track_by_task:set_key(t.id, t_idx)
						end
						selected_stage_by_task:set_key(t.id, s_idx)
					end,
					ui.row {
						w_full = true,
						items = "center",
						gap = "$space.2",
						if visible_logos > 0
							then ui.div { relative = true, w = 15 + (visible_logos - 1) * 10, h = 15, shrink = 0, logo_icons }
							else ui.row { items = "center", logo_icons },
						if #stage_models > 1
							then ui.text { `{#stage_models}×`, shrink = 0, text_size = "$font.size.xs", color = "$text.secondary" }
							else nil,
						ui.text { st.name, grow = 1, min_w = 0, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.primary", truncate = true },
					},
				})
				if s_idx < #stages then
					table.insert(row_cards, proposal_forward_connector(arrow_w, is_active_track))
				end
			end

			table.sort(loop_edges, function(a, b)
				local sa, sb = a.from_idx - a.to_idx, b.from_idx - b.to_idx
				if sa ~= sb then return sa < sb end
				return a.to_idx < b.to_idx
			end)

			local loop_badges: { Node } = {}
			for lane, edge in loop_edges do
				local src_idx = edge.from_idx
				local cx_from = (edge.from_idx - 1) * (card_w + arrow_w) + card_w / 2
				local cx_to = (edge.to_idx - 1) * (card_w + arrow_w) + card_w / 2
				local mid_x = (cx_from + cx_to) / 2
				local rail_y = 18 + (lane - 1) * 26
				local is_primary = t_idx == 1 and lane == #loop_edges
				local badge_border = if is_active_track then "$accent" elseif edge.is_check then "$zeron.tone.warning.edge" else "$zeron.tone.accent.edge"
				local badge_ink = if is_active_track then "$accent" elseif edge.is_check then "$zeron.tone.warning.ink" else "$zeron.tone.accent.ink"
				table.insert(loop_badges, ui.button {
					id = if is_primary then `proposal-review-loop-{t.id}` else `proposal-flow-loop-{t.id}-{t_idx}-{src_idx}`,
					absolute = true,
					left = math.max(4, math.floor(mid_x - 22)),
					top = rail_y - 10,
					w = 44,
					h = 20,
					items = "center",
					justify = "center",
					rounded = "$radius.full",
					bg = "$popover.bg",
					border = 1,
					border_color = badge_border,
					cursor = if editable then "pointer" else "default",
					on_click = function()
						if editable and not busy() then
							editor:set({ task_id = t.id, track_id = track.id, stage_index = src_idx })
						end
					end,
					ui.text { `↻{edge.iters}`, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = badge_ink },
				})
			end

			local content_w = math.max(280, #stages * card_w + math.max(0, #stages - 1) * arrow_w)
			local rail_h = if #loop_edges > 0 then (18 + #loop_edges * 26) else 0
			local dot_color = if is_active_track then "$accent" elseif t_idx == 2 then "$zeron.tone.info.ink" else "$zeron.tone.success.ink"
			table.insert(track_diagrams, ui.column {
				w_full = true,
				gap = "$space.1",
				if multi
					then ui.row {
						items = "center",
						gap = "$space.1",
						ui.div { w = 7, h = 7, rounded = "$radius.full", bg = dot_color },
						ui.text { `Track {track_label(track.id)}`, text_size = "$font.size.xs", weight = "$font.weight.medium", color = if is_active_track then "$text.primary" else "$text.tertiary" },
					}
					else nil,
				ui.div {
					w = content_w,
					ui.column {
						w_full = true,
						ui.row { items = "center", row_cards },
						if rail_h > 0
							then ui.div {
								id = if t_idx == 1 then `proposal-review-connector-{t.id}` else nil,
								relative = true,
								w_full = true,
								h = rail_h,
								ui.canvas {
									id = if t_idx == 1 then `proposal-review-arc-{t.id}` else `proposal-flow-arc-{t.id}-{t_idx}`,
									absolute = true,
									left = 0,
									right = 0,
									top = 0,
									bottom = 0,
									pointer_events = "none",
									draw = function(c, _w, _h)
										for lane, edge in loop_edges do
											local x_from = (edge.from_idx - 1) * (card_w + arrow_w) + card_w / 2
											local x_to = (edge.to_idx - 1) * (card_w + arrow_w) + card_w / 2
											local mid_x = (x_from + x_to) / 2
											local rail_y = 18 + (lane - 1) * 26
											local r = math.min(9, math.abs(x_from - x_to) / 4)
											local right_gap_x = math.min(x_from - r, mid_x + 26)
											local left_gap_x = math.max(x_to + r, mid_x - 26)
											local stroke_col = if edge.is_check
												then "$zeron.tone.warning.ink"
												elseif is_active_track then "$accent"
												else "$border.strong"
											local wash_col = if edge.is_check then "$zeron.tone.warning.wash" else "$zeron.tone.accent.wash"
											local path_right = ui.path()
												:move(x_from, 1)
												:line(x_from, rail_y - r)
												:quad(x_from, rail_y, x_from - r, rail_y)
												:line(right_gap_x, rail_y)
											local path_left = ui.path()
												:move(left_gap_x, rail_y)
												:line(x_to + r, rail_y)
												:quad(x_to, rail_y, x_to, rail_y - r)
												:line(x_to, 5)
											if is_active_track then
												c:stroke(path_right, wash_col, 4.5, { cap = "round", join = "round" })
												c:stroke(path_left, wash_col, 4.5, { cap = "round", join = "round" })
											end
											c:stroke(path_right, stroke_col, 1.6, {
												cap = "round",
												join = "round",
											})
											c:stroke(path_left, stroke_col, 1.6, {
												cap = "round",
												join = "round",
											})
											c:circle(x_from, 1.5, 2.5, stroke_col)
											local arrow = ui.path()
												:move(x_to, 1)
												:line(x_to - 3.5, 6.5)
												:line(x_to + 3.5, 6.5)
												:close()
											c:fill(arrow, stroke_col)
										end
									end,
								},
								loop_badges,
							}
							else nil,
					},
				},
			})
		end

		flow_node = ui.div {
			w_full = true,
			relative = true,
			overflow = "hidden",
			rounded = "$radius.lg",
			bg = "$surface.base",
			border = 1,
			border_color = "$border",
			ui.canvas {
				absolute = true,
				left = 0,
				right = 0,
				top = 0,
				bottom = 0,
				pointer_events = "none",
				draw = function(c, w, h)
					local step = 18
					local x = step
					while x < w do
						local y = step
						while y < h do
							c:circle(x, y, 0.9, "$border")
							y += step
						end
						x += step
					end
				end,
			},
			ui.scroll_x {
				w_full = true,
				ui.column { w_full = true, p = "$space.2", gap = "$space.2", track_diagrams },
			},
		}
	else
		local retries = if t.verification and t.verification.maxReviewIterations then t.verification.maxReviewIterations else 0
		flow_node = ui.column {
			w_full = true,
			gap = "$space.1",
			if tasks_store.has_review(t) then ReviewLoop { task = t, editable = editable, retries = retries } else nil,
			task_assignments(t, editable, true),
		}
	end

	-- Single-row Selected Stage Inspector Strip for the focused stage
	local stage_table: Node? = nil
	if has_stages then
		local track_tabs: { Node } = {}
		if #tracks > 1 then
			for i, tr in tracks do
				local idx = i
				local track = tr
				table.insert(track_tabs, ui.row {
					items = "center",
					gap = ui.raw(2, "track tab gap"),
					button {
						id = `proposal-track-tab-{t.id}-{track.id}`,
						label = `Track {track_label(track.id)}`,
						tone = if idx == selected_track_idx then "primary" else "secondary",
						size = "xs",
						on_click = function() selected_track_by_task:set_key(t.id, idx) end,
						ui.text { `Track {track_label(track.id)}`, text_size = "$font.size.xs" },
					},
					if editable and idx > 1
						then button {
							label = `Remove track {track_label(track.id)}`,
							tone = "ghost",
							size = "xs",
							disabled = busy,
							on_click = function()
								selected_track_by_task:set_key(t.id, 1)
								update_task(t, { trackEdit = { kind = "remove", trackId = track.id } })
							end,
							icon { name = "close-thin", size = 12 },
						}
						else nil,
				})
			end
		end

		local function build_inspector(selected_stage_idx: number): Node
			local active_stage = stages[selected_stage_idx] or stages[1]
			local cfg = (active_track.processes or {})[active_stage.id]
			local loop_target: string? = if cfg then cfg.failure.target else active_stage.loopTarget
			local loop_iters: number = if cfg then cfg.failure.maxIterations else (active_stage.maxIterations or 0)
			local is_multi_track = #tracks > 1

			local stage_models = effective_stage_models(active_track, active_stage, selected_stage_idx, is_multi_track)
			local expand_key = `{t.id}:{active_track.id}:{active_stage.id}`
			local models_row: Node

			if active_stage.kind == "check" then
				local check_slot = stage_models[1]
				local step_note = if cfg and cfg.steps and #cfg.steps > 0
					then `{#cfg.steps} custom steps`
					elseif #(active_stage.commands or {}) > 0 then table.concat(active_stage.commands :: { string }, " && ")
					else nil
				local picker_node = if editable
					then ui.div {
						shrink = 0,
						TaskModelPicker {
							slot = check_slot,
							tone = "ghost",
							label = `Choose {active_stage.name} model`,
							on_change = function(selected)
								update_task(t, { stageModel = { stageId = active_stage.id, index = 0, model = selected } })
							end,
						},
					}
					else (if check_slot then slot_chip(check_slot) else ui.text { step_note or "Project checks", text_size = "$font.size.xs", color = "$text.secondary", truncate = true })
				models_row = ui.row {
					w_full = true,
					items = "center",
					gap = "$space.2",
					wrap = true,
					ui.text { "Model:", text_size = "$font.size.xs", color = "$text.tertiary" },
					picker_node,
					if editable and step_note then badge.Badge { step_note, tone = "neutral", size = "sm" } else nil,
				}
			elseif active_stage.kind == "work" then
				local track_scoped_impl = is_multi_track and selected_stage_idx == 1
				local slot_nodes: { Node } = {}
				local extra_nodes: { Node } = {}
				for m_i = 1, math.max(1, #stage_models) do
					local m_idx = m_i
					local slot_item: tasks_store.ModelSlot? = stage_models[m_idx]
					local chip_node: Node
					if editable then
						local picker_label = if track_scoped_impl and m_idx == 1
							then `Implementation model for Track {track_label(active_track.id)}`
							elseif m_idx == 1 then `Choose {active_stage.name} model`
							else `Choose {active_stage.name} model {m_idx}`
						local picker = TaskModelPicker {
							slot = slot_item,
							tone = "ghost",
							label = picker_label,
							on_change = function(selected)
								if track_scoped_impl then
									local next_models = table.clone(stage_models)
									next_models[m_idx] = selected
									update_task(t, { trackEdit = { kind = "setImplementers", trackId = active_track.id, models = next_models } })
								else
									if selected_stage_idx == 1 and #(t.sdlcTracks or {}) > 0 and #stage_models <= 1 and m_idx == 1 then
										update_task(t, { trackEdit = { kind = "setImplementer", trackId = active_track.id, model = selected } })
									end
									update_task(t, { stageModel = { stageId = active_stage.id, index = m_idx - 1, model = selected } })
								end
							end,
						}
						if #stage_models > 1 then
							chip_node = ui.row {
								w_full = m_idx > INLINE_MODEL_LIMIT,
								shrink = 0,
								items = "center",
								justify = if m_idx > INLINE_MODEL_LIMIT then "between" else nil,
								gap = ui.raw(2, "tight model remove gap"),
								ui.div { shrink = 0, picker },
								button {
									label = `Remove {active_stage.name} model {m_idx}`,
									tone = "ghost",
									size = "xs",
									disabled = busy,
									on_click = function()
										if track_scoped_impl then
											local next_models = table.clone(stage_models)
											table.remove(next_models, m_idx)
											update_task(t, { trackEdit = { kind = "setImplementers", trackId = active_track.id, models = next_models } })
										else
											update_task(t, { stageModel = { stageId = active_stage.id, index = m_idx - 1, model = nil } })
										end
									end,
									icon { name = "close-thin", size = 12 },
								},
							}
						else
							chip_node = ui.div { shrink = 0, picker }
						end
					elseif slot_item then
						chip_node = ui.div { shrink = 0, slot_chip(slot_item) }
					else
						chip_node = empty_cell()
					end
					if m_idx <= INLINE_MODEL_LIMIT then
						table.insert(slot_nodes, chip_node)
					else
						table.insert(extra_nodes, chip_node)
					end
				end
				if #extra_nodes > 0 then
					table.insert(slot_nodes, ExtraModelsPopover {
						button_id = `proposal-stage-more-models-{t.id}-{active_stage.id}`,
						panel_id = `proposal-stage-extra-models-{t.id}-{active_stage.id}`,
						expand_key = expand_key,
						extra_count = #extra_nodes,
						rows = function() return extra_nodes end,
					})
				end
				if editable then
					table.insert(slot_nodes, button {
						id = `proposal-stage-add-model-{t.id}-{active_stage.id}`,
						label = `+ Model`,
						tone = "ghost",
						size = "xs",
						shrink = 0,
						disabled = busy,
						on_click = function()
							local next_model = pick_additional_proposal_model(t, stage_models)
							if #stage_models >= INLINE_MODEL_LIMIT then
								extra_models_popup_key:set(expand_key)
							end
							if track_scoped_impl then
								local next_models = table.clone(stage_models)
								table.insert(next_models, next_model)
								update_task(t, {
									trackEdit = {
										kind = "setImplementers",
										trackId = active_track.id,
										models = next_models,
										council = active_track.implementerCouncil == true,
									},
								})
							else
								local next_idx = #(active_stage.models or {})
								update_task(t, { stageModel = { stageId = active_stage.id, index = next_idx, model = next_model } })
							end
						end,
						ui.text { "+ Model", text_size = "$font.size.xs", color = "$text.secondary", wrap = false },
					})
				end
				local inline_mode: Node? = nil
				if #stage_models >= 2 then
					local is_together = if track_scoped_impl then (active_track.implementerCouncil == true) else (active_stage.council == true)
					inline_mode = ui.row {
						shrink = 0,
						items = "center",
						gap = "$space.1",
						ui.text { "·", text_size = "$font.size.xs", color = "$text.tertiary" },
						button {
							id = `proposal-stage-mode-parallel-{t.id}-{active_stage.id}`,
							tone = if not is_together then "primary" else "ghost",
							size = "xs",
							disabled = not editable or busy(),
							on_click = function()
								if editable then
									if track_scoped_impl then
										update_task(t, { trackEdit = { kind = "setImplementers", trackId = active_track.id, models = stage_models, council = false } })
									else
										update_task(t, { stageSettings = { stageId = active_stage.id, council = false } })
									end
								end
							end,
							ui.text { "Parallel", text_size = "$font.size.xs", wrap = false },
						},
						button {
							id = `proposal-stage-mode-together-{t.id}-{active_stage.id}`,
							tone = if is_together then "primary" else "ghost",
							size = "xs",
							disabled = not editable or busy(),
							on_click = function()
								if editable then
									if track_scoped_impl then
										update_task(t, { trackEdit = { kind = "setImplementers", trackId = active_track.id, models = stage_models, council = true } })
									else
										update_task(t, { stageSettings = { stageId = active_stage.id, council = true } })
									end
								end
							end,
							ui.text { "Together", text_size = "$font.size.xs", wrap = false },
						},
					}
				end
				models_row = ui.row {
					w_full = true,
					items = "center",
					gap = "$space.2",
					wrap = true,
					ui.text { "Models:", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
					slot_nodes,
					inline_mode,
				}
			else
				local rev_models, rev_quorum, has_track_override, is_council = effective_review_config(active_track, active_stage)
				local slot_nodes: { Node } = {}
				local extra_nodes: { Node } = {}
				if is_council and #rev_models > 1 then
					table.insert(slot_nodes, badge.Badge { `Council · {#rev_models}`, tone = "accent", size = "sm" })
				end
				if editable then
					for r_i = 1, math.max(1, #rev_models) do
						local r_idx = r_i
						local rm: tasks_store.ModelSlot? = rev_models[r_idx]
						local picker = TaskModelPicker {
							slot = rm,
							tone = "ghost",
							label = if r_idx == 1 then `Choose {active_stage.name} reviewer` else `Choose {active_stage.name} reviewer {r_idx}`,
							on_change = function(selected)
								if has_track_override and cfg then
									local next_reviewers = table.clone(rev_models)
									next_reviewers[r_idx] = selected
									update_task(t, {
										trackEdit = {
											kind = "setProcess",
											trackId = active_track.id,
											stageId = active_stage.id,
											process = {
												kind = "review",
												reviewers = next_reviewers,
												instructions = cfg.instructions or active_stage.instructions or "",
												council = is_council,
												quorum = rev_quorum,
												failure = cfg.failure,
											},
										},
									})
								else
									update_task(t, { stageModel = { stageId = active_stage.id, index = r_idx - 1, model = selected } })
								end
							end,
						}
						local chip_node: Node
						if #rev_models > 1 then
							chip_node = ui.row {
								w_full = r_idx > INLINE_MODEL_LIMIT,
								shrink = 0,
								items = "center",
								justify = if r_idx > INLINE_MODEL_LIMIT then "between" else nil,
								gap = ui.raw(2, "tight reviewer remove gap"),
								ui.div { shrink = 0, picker },
								button {
									label = `Remove {active_stage.name} reviewer {r_idx}`,
									tone = "ghost",
									size = "xs",
									disabled = busy,
									on_click = function()
										if has_track_override and cfg then
											local next_reviewers = table.clone(rev_models)
											table.remove(next_reviewers, r_idx)
											update_task(t, {
												trackEdit = {
													kind = "setProcess",
													trackId = active_track.id,
													stageId = active_stage.id,
													process = {
														kind = "review",
														reviewers = next_reviewers,
														instructions = cfg.instructions or active_stage.instructions or "",
														council = is_council,
														quorum = rev_quorum,
														failure = cfg.failure,
													},
												},
											})
										else
											update_task(t, { stageModel = { stageId = active_stage.id, index = r_idx - 1, model = nil } })
										end
									end,
									icon { name = "close-thin", size = 12 },
								},
							}
						else
							chip_node = ui.div { shrink = 0, picker }
						end
						if r_idx <= INLINE_MODEL_LIMIT then
							table.insert(slot_nodes, chip_node)
						else
							table.insert(extra_nodes, chip_node)
						end
					end
					if #extra_nodes > 0 then
						table.insert(slot_nodes, ExtraModelsPopover {
							button_id = `proposal-stage-more-models-{t.id}-{active_stage.id}`,
							panel_id = `proposal-stage-extra-models-{t.id}-{active_stage.id}`,
							expand_key = expand_key,
							extra_count = #extra_nodes,
							rows = function() return extra_nodes end,
						})
					end
					table.insert(slot_nodes, button {
						id = `proposal-stage-add-model-{t.id}-{active_stage.id}`,
						label = `+ Model`,
						tone = "ghost",
						size = "xs",
						shrink = 0,
						disabled = busy,
						on_click = function()
							local next_model = pick_additional_proposal_model(t, rev_models)
							if #rev_models >= INLINE_MODEL_LIMIT then
								extra_models_popup_key:set(expand_key)
							end
							if has_track_override and cfg then
								local next_reviewers = table.clone(rev_models)
								table.insert(next_reviewers, next_model)
								update_task(t, {
									trackEdit = {
										kind = "setProcess",
										trackId = active_track.id,
										stageId = active_stage.id,
										process = {
											kind = "review",
											reviewers = next_reviewers,
											instructions = cfg.instructions or active_stage.instructions or "",
											council = is_council,
											quorum = rev_quorum,
											failure = cfg.failure,
										},
									},
								})
							else
								local next_idx = #(active_stage.models or {})
								update_task(t, { stageModel = { stageId = active_stage.id, index = next_idx, model = next_model } })
							end
						end,
						ui.text { "+ Model", text_size = "$font.size.xs", color = "$text.secondary", wrap = false },
					})
				elseif #rev_models > 0 then
					for r_i, rm in rev_models do
						local chip_node = ui.div { shrink = 0, slot_chip(rm) }
						if r_i <= INLINE_MODEL_LIMIT then
							table.insert(slot_nodes, chip_node)
						else
							table.insert(extra_nodes, chip_node)
						end
					end
					if #extra_nodes > 0 then
						table.insert(slot_nodes, ExtraModelsPopover {
							button_id = `proposal-stage-more-models-{t.id}-{active_stage.id}`,
							panel_id = `proposal-stage-extra-models-{t.id}-{active_stage.id}`,
							expand_key = expand_key,
							extra_count = #extra_nodes,
							rows = function() return extra_nodes end,
						})
					end
				else
					table.insert(slot_nodes, empty_cell())
				end
				local inline_mode: Node? = nil
				if #rev_models >= 2 then
					local cur_quorum = rev_quorum
					inline_mode = ui.row {
						shrink = 0,
						items = "center",
						gap = "$space.1",
						ui.text { "·", text_size = "$font.size.xs", color = "$text.tertiary" },
						button {
							id = `proposal-stage-mode-separate-{t.id}-{active_stage.id}`,
							tone = if not is_council then "primary" else "ghost",
							size = "xs",
							disabled = not editable or busy(),
							on_click = function()
								if editable then
									if has_track_override and cfg then
										update_task(t, {
											trackEdit = {
												kind = "setProcess",
												trackId = active_track.id,
												stageId = active_stage.id,
												process = {
													kind = "review",
													reviewers = rev_models,
													instructions = cfg.instructions or active_stage.instructions or "",
													council = false,
													quorum = rev_quorum,
													failure = cfg.failure,
												},
											},
										})
									else
										update_task(t, { stageSettings = { stageId = active_stage.id, council = false } })
									end
								end
							end,
							ui.text { "Separate", text_size = "$font.size.xs", wrap = false },
						},
						button {
							id = `proposal-stage-mode-council-{t.id}-{active_stage.id}`,
							tone = if is_council then "primary" else "ghost",
							size = "xs",
							disabled = not editable or busy(),
							on_click = function()
								if editable then
									if has_track_override and cfg then
										update_task(t, {
											trackEdit = {
												kind = "setProcess",
												trackId = active_track.id,
												stageId = active_stage.id,
												process = {
													kind = "review",
													reviewers = rev_models,
													instructions = cfg.instructions or active_stage.instructions or "",
													council = true,
													quorum = rev_quorum,
													failure = cfg.failure,
												},
											},
										})
									else
										update_task(t, { stageSettings = { stageId = active_stage.id, council = true } })
									end
								end
							end,
							ui.text { "Council", text_size = "$font.size.xs", wrap = false },
						},
						if is_council
							then ui.row {
								shrink = 0,
								items = "center",
								gap = "$space.1",
								ui.text { "·", text_size = "$font.size.xs", color = "$text.tertiary" },
								button {
									id = `proposal-stage-quorum-majority-{t.id}-{active_stage.id}`,
									tone = if cur_quorum == "majority" then "primary" else "ghost",
									size = "xs",
									disabled = not editable or busy(),
									on_click = function()
										if editable then
											if has_track_override and cfg then
												update_task(t, {
													trackEdit = {
														kind = "setProcess",
														trackId = active_track.id,
														stageId = active_stage.id,
														process = {
															kind = "review",
															reviewers = rev_models,
															instructions = cfg.instructions or active_stage.instructions or "",
															council = true,
															quorum = "majority",
															failure = cfg.failure,
														},
													},
												})
											else
												update_task(t, { stageSettings = { stageId = active_stage.id, quorum = "majority" } })
											end
										end
									end,
									ui.text { "Majority", text_size = "$font.size.xs", wrap = false },
								},
								button {
									id = `proposal-stage-quorum-unanimous-{t.id}-{active_stage.id}`,
									tone = if cur_quorum == "unanimous" then "primary" else "ghost",
									size = "xs",
									disabled = not editable or busy(),
									on_click = function()
										if editable then
											if has_track_override and cfg then
												update_task(t, {
													trackEdit = {
														kind = "setProcess",
														trackId = active_track.id,
														stageId = active_stage.id,
														process = {
															kind = "review",
															reviewers = rev_models,
															instructions = cfg.instructions or active_stage.instructions or "",
															council = true,
															quorum = "unanimous",
															failure = cfg.failure,
														},
													},
												})
											else
												update_task(t, { stageSettings = { stageId = active_stage.id, quorum = "unanimous" } })
											end
										end
									end,
									ui.text { "Unanimous", text_size = "$font.size.xs", wrap = false },
								},
							}
							else nil,
					}
				end
				models_row = ui.row {
					w_full = true,
					items = "center",
					gap = "$space.2",
					wrap = true,
					ui.text { "Models:", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
					slot_nodes,
					inline_mode,
				}
			end

			local on_issue_label = if loop_target
				then `↻ Return to {loop_target}`
				elseif active_stage.kind == "work" then "Pause & report"
				else "Stop track"

			return ui.column {
				id = `proposal-stage-{t.id}-{active_stage.id}`,
				w_full = true,
				px = "$space.3",
				py = "$space.2",
				gap = "$space.2",
				ui.row {
					w_full = true,
					items = "center",
					justify = "between",
					wrap = true,
					gap = "$space.3",
					ui.row {
						grow = 1,
						min_w = 0,
						items = "center",
						wrap = true,
						gap = "$space.3",
						ui.row {
							items = "center",
							gap = "$space.1",
							ui.text { "Stage:", text_size = "$font.size.xs", color = "$text.tertiary" },
							ui.text { active_stage.name, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.primary" },
						},
						ui.row {
							items = "center",
							gap = "$space.1",
							ui.text { "On issue:", text_size = "$font.size.xs", color = "$text.tertiary" },
							if editable and active_stage.kind ~= "work"
								then button {
									tone = "secondary",
									size = "xs",
									disabled = busy,
									on_click = function()
										editor:set({ task_id = t.id, track_id = active_track.id, stage_index = selected_stage_idx })
									end,
									ui.text { on_issue_label, text_size = "$font.size.xs" },
								}
								else ui.text { on_issue_label, text_size = "$font.size.xs", color = "$text.secondary" },
						},
						ui.row {
							items = "center",
							gap = "$space.1",
							ui.text { "Retries:", text_size = "$font.size.xs", color = "$text.tertiary" },
							if active_stage.kind ~= "work"
								then button {
									tone = if loop_target and loop_iters > 0 then "secondary" else "ghost",
									size = "xs",
									disabled = not editable or busy(),
									on_click = function()
										if editable then
											editor:set({ task_id = t.id, track_id = active_track.id, stage_index = selected_stage_idx })
										end
									end,
									ui.text { if loop_target and loop_iters > 0 then `↻{loop_iters}×` else "—", text_size = "$font.size.xs", color = if loop_target and loop_iters > 0 then "$accent" else "$text.tertiary" },
								}
								else ui.text { "—", text_size = "$font.size.xs", color = "$text.tertiary" },
						},
					},
					ui.div {
						shrink = 0,
						if editable and active_stage.kind ~= "work"
							then button {
								label = `Edit {active_stage.name} for Track {track_label(active_track.id)}`,
								tone = "secondary",
								size = "xs",
								disabled = busy,
								on_click = function()
									editor:set({ task_id = t.id, track_id = active_track.id, stage_index = selected_stage_idx })
								end,
								ui.text { "Configure", text_size = "$font.size.xs" },
							}
							else StageSettings { task = t, stage_index = selected_stage_idx },
					},
				},
				models_row,
			}
		end

		stage_table = ui.column {
			w_full = true,
			rounded = "$radius.md",
			border = 1,
			border_color = "$border.subtle",
			bg = "$surface.base",
			if #track_tabs > 0
				then ui.column {
					w_full = true,
					ui.row { w_full = true, px = "$space.2", py = "$space.2", items = "center", gap = "$space.1", wrap = true, track_tabs },
					h_divider(),
				}
				else nil,
			ui.div {
				w_full = true,
				min_h = ui.raw(40, "inspector min height"),
				ui.presence(function(): string
					local idx = math.clamp(selected_stage_by_task:get()[t.id] or 1, 1, math.max(1, #stages))
					local st = stages[idx] or stages[1]
					local ms = effective_stage_models(active_track, st, idx, #tracks > 1)
					local ids: { string } = {}
					for _, m in ms do
						table.insert(ids, `{m.harness or ""}/{m.model or ""}`)
					end
					local cfg = (active_track.processes or {})[st.id]
					local lt = if cfg then (cfg.failure.target or "") else (st.loopTarget or "")
					local li = if cfg then (cfg.failure.maxIterations or 0) else (st.maxIterations or 0)
					local rq = if cfg then (cfg.quorum or "unanimous") else (st.quorum or "unanimous")
					local rc = if cfg then tostring(cfg.council) else tostring(st.council == true)
					return `{active_track.id}:{idx}:{table.concat(ids, ",")}:{tostring(active_track.implementerCouncil == true)}:{rc}:{rq}:{lt}:{li}:{tostring(editable)}`
				end, function(key: string): Node
					local idx_str = string.match(key, "^[^:]+:([^:]+):")
					return build_inspector(tonumber(idx_str) or 1)
				end, { w_full = true }),
			},
		}
	end

	local deps = t.declaredDeps or {}
	local dep_titles: { string } = {}
	for _, did in deps do
		table.insert(dep_titles, dependency_title(did) or did)
	end
	local timing_text = if #dep_titles == 0 then "Starts first" else "After " .. table.concat(dep_titles, ", ")
	local criteria: { Node } = {}
	for _, item in t.acceptanceCriteria or {} do
		table.insert(criteria, ui.text { "• " .. item, text_size = "$font.size.xs", color = "$text.primary", wrap = true })
	end

	return ui.column {
		w_full = true,
		gap = "$space.3",
		if editable and has_stages
			then ui.row {
				w_full = true,
				items = "center",
				justify = "between",
				wrap = true,
				gap = "$space.2",
				ui.text { `{timing_text} · {t.goal}`, grow = 1, min_w = 0, text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
				button {
					label = "+ Add track",
					tone = "secondary",
					size = "xs",
					shrink = 0,
					disabled = busy,
					on_click = function()
						selected_track_by_task:set_key(t.id, #tracks + 1)
						update_task(t, { trackEdit = { kind = "add", model = default_track_model(t) } })
					end,
					ui.text { "+ Add track", text_size = "$font.size.xs", wrap = false },
				},
			}
			else ui.text { `{timing_text} · {t.goal}`, text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
		if editable then DraftFields { task = t } else nil,
		flow_node,
		stage_table,
		if #criteria > 0 or on_open_row
			then ui.row {
				w_full = true,
				items = "center",
				justify = "between",
				wrap = true,
				gap = "$space.2",
				if #criteria > 0
					then ui.column {
						grow = 1,
						min_w = 0,
						gap = "$space.1",
						ui.text { "Acceptance criteria", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.tertiary" },
						table.unpack(criteria),
					}
					else ui.div {},
				if on_open_row
					then button {
						tone = "ghost",
						size = "xs",
						on_click = function() if on_open_row then on_open_row(t) end end,
						ui.row {
							items = "center",
							gap = "$space.1",
							ui.text { "Open on task board", text_size = "$font.size.xs" },
							icon { name = "arrow-up-right", size = 12 },
						},
					}
					else nil,
			}
			else nil,
	}
end

return function(props: Props): Node
	tasks_store.watch(props.project_id, false)
	local editor = ui.state("subtask-proposal-process-" .. props.proposal_id, nil :: TrackEditorTarget?)

	local function project_pool(): tasks_store.PoolSnapshot?
		local project = tasks_store.project_pools:get()[props.project_id]
		if project then
			return project
		end
		local active = tasks_store.pool:get()
		return if active.projectId == props.project_id then active else nil
	end

	local batch_tasks = ui.computed(function(): { tasks_store.ProjectTask }
		local pool = project_pool()
		local by_id: { [string]: tasks_store.ProjectTask } = {}
		local out: { tasks_store.ProjectTask } = {}
		for _, task in (if pool then pool.tasks else {}) do
			by_id[task.id] = task
		end
		for _, id in props.task_ids do
			local task = by_id[id]
			if task then
				table.insert(out, task)
				by_id[id] = nil
			end
		end
		for _, task in (if pool then pool.tasks else {}) do
			if by_id[task.id] and props.proposal_id ~= "" and task.originProposalId == props.proposal_id then
				table.insert(out, task)
			end
		end
		return out
	end)

	return ui.column {
		w_full = true,
		Surface {
		w_full = true,
		p = "$space.4",
		gap = "$space.3",
		bg = "$surface.raised",
		border = 1,
		border_color = "$border.subtle",
		-- Header
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			wrap = true,
			gap = "$space.3",
			ui.column {
				min_w = 0,
				gap = "$space.1",
				ui.row {
					items = "center",
					gap = "$space.2",
					ui.text {
						props.title or "Proposed subtasks",
						text_size = "$font.size.md",
						line_height = "$font.line.md",
						weight = "$font.weight.semibold",
						color = "$text.primary",
						wrap = true,
					},
					ui.show(function(): boolean
						for _, task in batch_tasks:get() do
							if tasks_store.status_kind(task) == "proposed" then
								return true
							end
						end
						return false
					end, function(): Node
						return badge.Badge {
							function(): string
								local planned_runs = 0
								for _, t in batch_tasks:get() do
									planned_runs += math.max(1, #(t.sdlcTracks or {}))
								end
								return if planned_runs == 1 then "Draft · 1 run" else `Draft · {planned_runs} runs`
							end,
							tone = "neutral",
							size = "sm",
						}
					end),
				},
				ui.text {
					function(): string
						local list = batch_tasks:get()
						if #list == 0 and #props.task_ids > 0 then
							local count = tostring(#props.task_ids) .. (if #props.task_ids == 1 then " task" else " tasks")
							return count .. (if project_pool() then " · Task details unavailable" else " · Loading task details…")
						end
						local proposed, running, done, waiting = 0, 0, 0, 0
						for _, t in list do
							local sk = tasks_store.status_kind(t)
							if sk == "proposed" then
								proposed += 1
							elseif sk == "inProgress" or sk == "verifyingCi" or sk == "inReview" then
								running += 1
							elseif sk == "completed" then
								done += 1
							elseif sk == "queued" or sk == "pendingTriage" then
								waiting += 1
							end
						end
						if proposed == #list and proposed > 0 then
							return `{#list} tasks · Needs your approval`
						end
						return `{#list} tasks · {running} running · {waiting} waiting · {done} completed`
					end,
					text_size = "$font.size.xs",
					line_height = "$font.line.xs",
					color = "$text.secondary",
				},
			},
			ui.row {
				items = "center",
				gap = "$space.2",
				ui.show(function(): boolean
					for _, task in batch_tasks:get() do
						if tasks_store.status_kind(task) == "proposed" then
							return true
						end
					end
					return false
				end, function(): Node
					return ProposalBatchWorkflowPicker {
						proposal_id = props.proposal_id,
						project_id = props.project_id,
						tasks = function() return batch_tasks:get() end,
					}
				end),
				if props.on_open_board
					then button {
						tone = "secondary",
						size = "sm",
						on_click = function()
							(props.on_open_board :: any)(props.project_id, nil)
						end,
						ui.row {
							items = "center",
							gap = "$space.1",
							icon { name = "checklist", size = 14 },
							ui.text { "Task board", text_size = "$font.size.xs" },
						},
					}
					else nil,
				button {
					tone = "secondary",
					size = "sm",
					on_click = function()
						local map = graph_open:peek()
						graph_open:set_key(props.proposal_id, not (map[props.proposal_id] == true))
					end,
					ui.row {
						items = "center",
						gap = "$space.1",
						icon { name = "git-branch", size = 14 },
						ui.text {
							function() return if graph_open:get()[props.proposal_id] then "List" else "Graph" end,
							text_size = "$font.size.xs",
						},
					},
				},
			},
		},
		-- Body: Graph view or structured task rows
		ui.show(function(): boolean
			return graph_open:get()[props.proposal_id] == true
		end, function(): Node
			return task_graph.Graph {
				tasks = function() return batch_tasks:get() end,
				compact = true,
				on_select = function(t)
					if props.on_open_board then
						(props.on_open_board :: any)(props.project_id, t.id)
					elseif props.on_inspect then
						props.on_inspect(t.id)
					end
				end,
			}
		end, function(): Node
			local function open_row(task_item: tasks_store.ProjectTask)
				if props.on_open_board then
					(props.on_open_board :: any)(props.project_id, task_item.id)
				elseif props.on_inspect then
					props.on_inspect(task_item.id)
				end
			end
			local titles = ui.computed(function(): { [string]: string }
				local title_by_id: { [string]: string } = {}
				for _, item in batch_tasks:get() do
					title_by_id[item.id] = item.title
				end
				return title_by_id
			end)
			local function dependency_title(id: string): string?
				return titles:get()[id]
			end
			return ui.presence(function(): string
				local list = batch_tasks:get()
				if #list == 0 then
					return "empty"
				end
				local wfs = tasks_store.effective_workflows("project", props.project_id, true)
				local exp_map = expanded_tasks:get()
				local tr_map = selected_track_by_task:get()
				local cat_count = #(catalog:get().models or {})
				local parts = { tostring(#wfs), tostring(cat_count) }
				local function slot_sig(s: tasks_store.ModelSlot?): string
					if not s then
						return ""
					end
					return `{s.harness}/{s.model}/{s.effort or ""}/{if s.fast then "fast" else ""}`
				end
				local function task_render_sig(item: tasks_store.ProjectTask): string
					local segs = {
						item.id,
						tostring((item :: any).version or 0),
						if exp_map[item.id] then "1" else "0",
						tostring(tr_map[item.id] or 1),
						tasks_store.status_kind(item),
						domain_key_of(item.domain),
						item.workflowId or "",
						if item.verification and item.verification.maxReviewIterations then tostring(item.verification.maxReviewIterations) else "",
						if item.execution then item.execution.kind else "",
						slot_sig(if item.execution then item.execution.implementer else nil),
						slot_sig(if item.execution then item.execution.reviewer else nil),
						slot_sig(if item.execution then item.execution.sharedReviewer else nil),
						if item.execution and item.execution.implementers then tostring(#item.execution.implementers) else "",
						if item.execution and item.execution.council then tostring(#item.execution.council) else "",
						if item.execution and item.execution.pairs then tostring(#item.execution.pairs) else "",
					}
					for _, st in item.sdlcStages or {} do
						local m_ids = {}
						for _, m in st.models or {} do
							table.insert(m_ids, slot_sig(m))
						end
						table.insert(segs, `{st.id}:{table.concat(m_ids, ",")}:{tostring(st.council)}:{st.quorum or ""}:{st.loopTarget or ""}:{tostring(st.maxIterations or 0)}`)
					end
					for _, tr in item.sdlcTracks or {} do
						local p_ids = {}
						for sid, cfg in tr.processes or {} do
							local s_parts = {}
							for _, step in cfg.steps or {} do
								table.insert(s_parts, `{step.kind}:{step.command or ""}:{if step.model then slot_sig(step.model) else ""}`)
							end
							local r_parts = {}
							for _, rev in cfg.reviewers or {} do
								table.insert(r_parts, slot_sig(rev))
							end
							table.insert(p_ids, `{sid}={table.concat(s_parts, "+")}/{table.concat(r_parts, ",")}/{tostring(cfg.council)}:{cfg.quorum}:{cfg.failure.target or ""}:{cfg.failure.maxIterations}`)
						end
						table.sort(p_ids)
						local impl_parts = {}
						for _, im in tr.implementers or {} do
							table.insert(impl_parts, slot_sig(im))
						end
						table.insert(segs, `T{tr.id}:{tr.workflowId or ""}:{tr.candidateLabel or ""}:{slot_sig(tr.implementer)}/{table.concat(impl_parts, ",")}/{tostring(tr.implementerCouncil)}:{table.concat(p_ids, ";")}`)
					end
					return table.concat(segs, ":")
				end
				for _, item in list do
					table.insert(parts, task_render_sig(item))
				end
				return table.concat(parts, "|")
			end, function(key: string): Node
				if key == "empty" then
					return ui.div {}
				end
				local list = batch_tasks:peek()
				local exp_map = expanded_tasks:peek()
				local workflows = tasks_store.effective_workflows("project", props.project_id, false)
				local cards: { Node } = {}
				for idx, item in list do
					local t = item
					local is_open = exp_map[t.id] == true
					local editable = tasks_store.status_kind(t) == "proposed"
					local t_count = math.max(1, #(t.sdlcTracks or {}))
					local wf_name = workflow_label_for(t, workflows)

					local header_controls: { Node } = {}
					if editable then
						table.insert(header_controls, labeled_control("TASK SLANT", TaskSlantSelect { task = t, project_id = props.project_id, editable = true }))
						table.insert(header_controls, labeled_control("WORKFLOW", TaskWorkflowSelect { task = t, project_id = props.project_id, editable = true }))
					else
						table.insert(header_controls, labeled_control("TASK SLANT", badge.Badge { tasks_store.domain_label(t.domain), tone = "neutral", size = "sm" }))
						table.insert(header_controls, labeled_control("WORKFLOW", badge.Badge { wf_name, tone = if is_open then "accent" else "neutral", size = "sm" }))
					end

					table.insert(cards, ui.column {
						id = `proposal-task-card-{t.id}`,
						w_full = true,
						rounded = "$radius.lg",
						border = 1,
						border_color = if is_open then "$zeron.tone.accent.edge" else "$border.subtle",
						bg = "$surface.base",
						overflow = "hidden",
						ui.column {
							w_full = true,
							bg = if is_open then "$zeron.selected.bg" else "$surface.base",
							ui.button {
								id = `proposal-task-item-{t.id}`,
								label = t.title,
								w_full = true,
								px = "$space.3",
								py = "$space.2",
								hover = if not is_open then { bg = "$hover" } else nil,
								cursor = "pointer",
								on_click = function()
									expanded_tasks:set_key(t.id, not is_open)
								end,
								ui.row {
									w_full = true,
									items = "center",
									justify = "between",
									gap = "$space.2",
									ui.row {
										grow = 1,
										min_w = 0,
										items = "center",
										gap = "$space.2",
										icon {
											name = if is_open then "alt-arrow-down" else "alt-arrow-right",
											size = 14,
											color = "$text.secondary",
										},
										ui.text {
											`{idx}. {t.title}`,
											grow = 1,
											min_w = 0,
											text_size = "$font.size.xs",
											weight = "$font.weight.semibold",
											color = "$text.primary",
											truncate = true,
										},
									},
									if not editable then status_pill(t) else nil,
								},
							},
							h_divider(),
							ui.row {
								w_full = true,
								pl = ui.raw(34, "align under title past chevron"),
								pr = "$space.3",
								py = "$space.2",
								items = "center",
								wrap = true,
								gap = "$space.2",
								header_controls,
							},
						},
						if is_open
							then ui.column {
								w_full = true,
								h_divider(),
								ui.column {
									id = `proposal-task-detail-{t.id}`,
									w_full = true,
									p = "$space.3",
									TaskOption1DBody(t, props.project_id, dependency_title, open_row, editor),
								},
							}
							else nil,
					})
				end

				return ui.column {
					id = `proposal-task-list-{props.proposal_id}`,
					w_full = true,
					gap = "$space.2",
					cards,
				}
			end, { w_full = true })
		end),
		ui.column {
			w_full = true,
			gap = "$space.2",
			ui.row {
				w_full = true, items = "center", wrap = true, gap = "$space.2",
				if props.on_open_project_sdlc then button {
					tone = "ghost",
					size = "sm",
					shrink = 0,
					on_click = function()
						if props.on_open_project_sdlc then props.on_open_project_sdlc(props.project_id) end
					end,
					ui.row {
						items = "center", gap = "$space.1",
						icon { name = "settings-minimalistic", size = 14 },
						ui.text { "Project SDLC & Models", text_size = "$font.size.xs" },
					},
				} else nil,
				SaveDefaultsButtons { project_id = props.project_id, tasks = function() return batch_tasks:get() end },
			},
			ui.presence(function(): string
				local commands = {}
				for _, item in batch_tasks:get() do
					if tasks_store.status_kind(item) == "proposed" then
						for _, cmd in tasks_store.assignment_commands(item) do
							if not table.find(commands, cmd) then table.insert(commands, cmd) end
						end
					end
				end
				return table.concat(commands, "\n")
			end, function(commands: string): Node
				if commands == "" then return ui.div { hidden = true } end
				return ui.column { w_full = true, gap = "$space.1",
					ui.text { "Local commands on approval", text_size = "$font.size.sm", weight = "$font.weight.medium" },
					ui.text { commands, text_size = "$font.size.sm", wrap = true, w_full = true },
				}
			end),
			ui.show(function(): boolean
				for _, task in batch_tasks:get() do
					if tasks_store.status_kind(task) == "proposed" then
						return true
					end
				end
				return false
			end, function(): Node
				return ui.row {
					w_full = true,
					items = "center",
					justify = "between",
					wrap = true,
					gap = "$space.3",
					checkbox {
						label = "Do not ask this again",
						description = "Queue future proposals automatically. Drafts and imported checks still require approval.",
						value = function() return remember_approval:get()[props.proposal_id] == true end,
						on_change = function(checked)
							remember_approval:set_key(props.proposal_id, checked)
						end,
					},
					button {
						tone = "primary",
						size = "sm",
						shrink = 0,
						disabled = function()
							if approving:get()[props.proposal_id] or editor:get() ~= nil then
								return true
							end
							local pending = saving_models:get()
							for _, task in batch_tasks:get() do
								if (pending[task.id] or 0) > 0 then
									return true
								end
							end
							return false
						end,
						on_click = function()
							approving:set_key(props.proposal_id, true)
							local remember = remember_approval:peek()[props.proposal_id] == true
							local versions = {}
							for _, item in batch_tasks:peek() do
								versions[item.id] = (item :: any).version or 0
							end
							tasks_store.approve_proposal(props.project_id, props.proposal_id, props.task_ids, remember, versions):after(function(result)
								approving:set_key(props.proposal_id, false)
								if result and result.preferenceError then
									toast.show { title = "Tasks approved. Could not save approval preference", body = tostring(result.preferenceError), tone = "danger" }
								end
							end, function(err)
								approving:set_key(props.proposal_id, false)
								toast.show { title = "Could not approve tasks", body = tostring(err), tone = "danger" }
							end)
						end,
						ui.text { "Approve and queue", text_size = "$font.size.xs", weight = "$font.weight.medium" },
					},
				}
			end),
		},
		},
		ui.presence(function()
			local active = editor:get()
			if not active then return "" end
			local scope_tag = if active.shared_all_tracks then ":all" else ""
			return `{active.task_id}:{active.track_id}:{active.stage_index or "track"}{scope_tag}`
		end, function(key: string)
			local active = editor:peek()
			if key == "" or not active then return ui.div {} end
			local target_task: tasks_store.ProjectTask? = nil
			for _, item in batch_tasks:peek() do
				if item.id == active.task_id then
					target_task = item
					break
				end
			end
			if not target_task then
				editor:set(nil)
				return ui.div {}
			end
			local target_track: tasks_store.ProposalTrack = { id = active.track_id }
			for _, tr in (target_task.sdlcTracks or {}) do
				if tr.id == active.track_id then
					target_track = tr
					break
				end
			end
			local close = function() editor:set(nil) end
			if active.stage_index then
				return StageProcessDialog {
					task = target_task,
					track = target_track,
					stage_index = active.stage_index,
					shared_all_tracks = active.shared_all_tracks,
					close = close,
				}
			end
			return TrackOverviewDialog {
				task = target_task,
				track = target_track,
				close = close,
				on_open_stage = function(stage_index: number)
					editor:set({ task_id = target_task.id, track_id = target_track.id, stage_index = stage_index })
				end,
			}
		end),
	}
end
