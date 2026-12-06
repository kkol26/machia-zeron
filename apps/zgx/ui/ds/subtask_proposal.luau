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
local Surface = require("@ds/surface")
local badge = require("@ds/badge")
local icon = require("@ds/icon")
local dialog = require("@ds/dialog").Dialog
local select_field = require("@ds/select")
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
local function catalog_model(slot: tasks_store.ModelSlot): ModelPicker.Model?
	for _, model in catalog:get().models or {} do
		if model.harness == slot.harness then
			if model.value == slot.model or model.value == slot.harness .. "/" .. slot.model or (slot.model == "" and model.default) then
				return model
			end
		end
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
	local showing = ui.use_state(false)
	local last_model: string? = nil
	local last_effort = effort:peek()
	ui.effect(function()
		-- Saving refreshes the task row, including the anchor of this picker.
		-- Apply the model and reasoning together once the panel closes.
		if showing:get() then
			return
		end
		local picked = model:peek()
		local level = effort:peek()
		if picked == last_model and level == last_effort then
			return
		end

		last_model = picked
		last_effort = level

		local selected = picked or value_for_slot()
		for _, entry in catalog:peek().models or {} do
			if entry.value == selected then
				local prefix = entry.harness .. "/"
				local id = if string.sub(entry.value, 1, #prefix) == prefix then string.sub(entry.value, #prefix + 1) else entry.value
				props.on_change({
					harness = entry.harness,
					model = id,
					effort = level,
					deviceTarget = device_target,
				})
				return
			end
		end
	end)

	return ModelPicker {
		model = model,
		effort = effort,
		showing = showing,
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
			p = 0, px = "$space.1", bg = "$surface.overlay", rounded = "$radius.full",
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
	return badge.Badge { label = label, tone = tone :: any }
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
		bg = "$surface.sunken",
		border = 1,
		border_color = "$border.subtle",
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
			bg = "$surface.sunken",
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

local ColumnLoops = ui.component(function(props: { task: tasks_store.ProjectTask, editable: boolean }): Node
	local task = props.task
	local stages = task.sdlcStages or {}
	local links: { [number]: number } = {}
	local loop_counts: { [number]: number } = {}
	local indices: { [string]: number } = {}
	local last_work: number? = nil
	for index, stage in stages do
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
		indices[stage.id] = index
		if stage.kind == "work" then last_work = index end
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
		return type(payload) == "table" and payload.task == task.id and payload.kind == "stage-loop"
	end
	local cells: { Node } = {}
	for index, stage in stages do
		if index > 1 then table.insert(cells, ui.div { w = 1, shrink = 0 }) end
		local target = links[index]
		if target then
			local destination = stages[target]
			local loop_text = `↻{loop_counts[index]}`
			local description = `Loop from {stage.name} to {destination.name}`
			table.insert(cells, ui.column {
				grow = 1, basis = 0, min_w = 0, items = "center", justify = "end",
				if props.editable then ui.button {
					id = `proposal-loop-count-{task.id}-{stage.id}`,
					label = description, tooltip = description,
					p = 0, px = "$space.1", bg = "$surface.overlay", rounded = "$radius.full",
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
		if index > 1 then table.insert(handles, ui.div { w = 1, shrink = 0 }) end
		table.insert(handles, ui.row {
			grow = 1, basis = 0, min_w = 0, justify = "center",
			ui.div {
				id = `proposal-loop-handle-{task.id}-{stage.id}`,
				w = 24, h = 20, items = "center", justify = "center",
				label = `Connect a loop at {stage.name}`,
				role = if props.editable and index > 1 then "button" else nil,
				focusable = props.editable and index > 1,
				on_click = if props.editable and index > 1 then function() edit(index, links[index]) end else nil,
				cursor = if props.editable and index > 1 then "grab" else nil,
				on_drag = if props.editable and index > 1 then function()
					return { kind = "stage-loop", task = task.id, source = index }
				end else nil,
				on_drag_end = function() preview:set(nil) end,
				drop_when = function(payload: any) return props.editable and accepts(payload) and payload.source > index end,
				on_drag_over = function(payload: any) preview:set({ source = payload.source, target = index }) end,
				on_drop = function(payload: any) edit(payload.source, index) end,
				ui.div { w = 9, h = 9, rounded = "$radius.full", border = 1, border_color = "$text.tertiary" },
			},
		})
	end
	return ui.column {
		w_full = true,
		ui.column {
			id = `proposal-column-loops-{task.id}`,
			w_full = true, relative = true, h = 54, justify = "end",
			drop_when = accepts,
			on_drag_over = function(payload: any, point: DragPoint)
				preview:set({ source = payload.source, x = point.local_x, y = point.local_y })
			end,
			ui.canvas {
				absolute = true, left = 0, right = 0, top = 0, bottom = 0, pointer_events = "none",
				draw = function(c, w, h)
					local function x(index: number): number
						return (w - #stages + 1) * ((index - 0.5) / #stages) + index - 1
					end
					local baseline = h - 10
					for source, target in links do
						local start_x, end_x = x(source), x(target)
						local top = math.max(2, baseline - 16 - (source - target) * 8)
						local color = if stages[source].kind == "check" then "$warning" else "$accent"
						draw_column_loop(c, start_x, end_x, baseline, top, color)
					end
					local drag = preview:get()
					if drag then
						local start_x = x(drag.source)
						local end_x = if drag.target then x(drag.target) else (drag.x or start_x)
						local end_y = if drag.target then baseline else (drag.y or baseline)
						local top = math.max(2, math.min(baseline, end_y) - 22)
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
					saving:set(true)
					update_task(task, { stageSettings = {
						stageId = stages[source].id,
						loopSettings = { target = if retries > 0 then target_id:peek() else nil, maxIterations = retries },
					} }, function(ok)
						saving:set(false)
						if ok then open:set(false) end
					end)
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
	hide_stage_titles: boolean?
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
	return if #stages > 3 then ui.scroll_x { w_full = true, pipeline } else pipeline
end

local function render_task_row(
	t: tasks_store.ProjectTask,
	dependency_title: (id: string) -> string?,
	on_open_row: ((tasks_store.ProjectTask) -> ())?,
	unified_stages: boolean?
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
			ui.row {
				grow = left_grow,
				basis = 0,
				min_w = 180,
				p = "$space.3",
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
			v_divider(),
			ui.column {
				grow = right_grow,
				basis = 0,
				min_w = 260,
				justify = "center",
				ui.show(function() return editable and details_open() end, function()
					return if has_stages
						then stage_assignments(t, true, true, unified_stages)
						elseif has_pipeline then ui.text { "No stages apply to this task", p = "$space.2", color = "$text.secondary" }
						else task_assignments(t, true, true)
				end, function()
					return if has_stages
						then stage_assignments(t, editable, false, unified_stages)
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
						bg = "$surface.sunken",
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

return function(props: Props): Node
	tasks_store.watch(props.project_id, false)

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

	return Surface {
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
				ui.text {
					props.title or "Proposed subtasks",
					text_size = "$font.size.md",
					line_height = "$font.line.md",
					weight = "$font.weight.semibold",
					color = "$text.primary",
					wrap = true,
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
			return ui.column {
				w_full = true,
				gap = "$space.2",
				ui.presence(function(): string
					local list = batch_tasks:get()
					local cols = shared_stage_columns(list)
					if #list == 0 then
						return "empty"
					end
					if not cols then
						return "mixed"
					end
					local ids: { string } = {}
					for _, c in cols do
						table.insert(ids, c.id)
					end
					return "cols:" .. table.concat(ids, "|")
				end, function(mode_key: string): Node
					if mode_key == "empty" then
						return ui.div {}
					end
					local cols = shared_stage_columns(batch_tasks:peek())
					if cols then
						local header_nodes: { Node } = {
							ui.div {
								grow = 3,
								basis = 0,
								min_w = 180,
								px = "$space.2",
								ui.text { "Task", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.tertiary" },
							},
						}
						for _, st in cols do
							table.insert(header_nodes, ui.div { w = 1, shrink = 0 })
							table.insert(header_nodes, ui.div {
								grow = 2,
								basis = 0,
								min_w = 0,
								px = "$space.2",
								ui.text { st.name, text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.tertiary", truncate = true },
							})
						end
						return ui.row {
							w_full = true,
							items = "center",
							table.unpack(header_nodes),
						}
					end
					return ui.row {
						w_full = true,
						items = "center",
						ui.div {
							grow = 4,
							basis = 0,
							min_w = 180,
							px = "$space.2",
							ui.text { "Task", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.tertiary" },
						},
						ui.div { w = 1, shrink = 0 },
						ui.div {
							grow = 6,
							basis = 0,
							min_w = 260,
							px = "$space.2",
							ui.text { "Model assignments", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.tertiary" },
						},
					}
				end, { w_full = true }),
				ui.each(batch_tasks, function(t: tasks_store.ProjectTask): Node
					local unified = shared_stage_columns(batch_tasks:peek()) ~= nil
					return render_task_row(t, dependency_title, open_row, unified)
				end, { key = function(t) return t.id end, w_full = true, gap = "$space.2" }),
			}
		end),
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			wrap = true,
			gap = "$space.2",
			if props.on_open_project_sdlc then button {
				tone = "ghost",
				size = "sm",
				on_click = function()
					if props.on_open_project_sdlc then props.on_open_project_sdlc(props.project_id) end
				end,
				ui.row {
					items = "center", gap = "$space.1",
					icon { name = "settings-minimalistic", size = 14 },
					ui.text { "Project SDLC & Models", text_size = "$font.size.xs" },
				},
			} else ui.div {},
			ui.show(function(): boolean
				for _, task in batch_tasks:get() do
					if tasks_store.status_kind(task) == "proposed" then
						return true
					end
				end
				return false
			end, function(): Node
				return ui.row {
					items = "center",
					wrap = true,
					gap = "$space.2",
					checkbox {
						label = "Do not ask this again",
						description = "Future proposals in this project will queue automatically.",
						value = function() return remember_approval:get()[props.proposal_id] == true end,
						on_change = function(checked)
							remember_approval:set_key(props.proposal_id, checked)
						end,
					},
					button {
						tone = "primary",
						size = "sm",
						disabled = function()
							if approving:get()[props.proposal_id] then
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
							tasks_store.approve_proposal(props.project_id, props.proposal_id, props.task_ids, remember):after(function(result)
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
	}
end
