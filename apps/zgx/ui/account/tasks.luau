--!strict
-- Project Task Pool, Task Manager, and Multi-Model Execution state (`src/tasks.rs`).

local M = {}

export type ModelSlot = {
	harness: string,
	model: string,
	effort: string?,
	fast: boolean?,
	deviceTarget: any?,
}

export type SdlcStageKind = "work" | "review" | "check"

export type SlantStageOverride = {
	mode: "inherit" | "skip" | "override",
	models: { any }?,
	council: boolean?,
	quorum: string?,
	commands: { string }?,
	instructions: string?,
}

export type SdlcStage = {
	id: string,
	name: string,
	kind: SdlcStageKind,
	models: { any },
	council: boolean?,
	quorum: string?,
	commands: { string }?,
	instructions: string?,
	onlySlants: { string }?,
	slantOverrides: { [string]: SlantStageOverride }?,
	maxIterations: number?,
	loopTarget: string?,
	skipByDefault: boolean?,
}

export type ResolvedSdlcStage = {
	id: string,
	name: string,
	kind: SdlcStageKind,
	models: { ModelSlot }?,
	council: boolean,
	quorum: string?,
	loopTarget: string?,
	maxIterations: number?,
	commands: { string }?,
	instructions: string?,
}

export type TrackCheckStep = { kind: "command" | "model", command: string?, model: ModelSlot?, instructions: string? }
export type TrackFailure = { target: string?, maxIterations: number }
export type TrackProcess = {
	kind: "check" | "review",
	steps: { TrackCheckStep }?,
	reviewers: { ModelSlot }?,
	instructions: string?,
	council: boolean?,
	quorum: string?,
	failure: TrackFailure,
}
export type ProposalTrack = {
	id: number,
	name: string?,
	workflowId: string?,
	candidateLabel: string?,
	stages: { ResolvedSdlcStage }?,
	implementer: ModelSlot?,
	implementers: { ModelSlot }?,
	implementerCouncil: boolean?,
	processes: { [string]: TrackProcess }?,
}

export type WorkflowTrack = {
	id: string,
	name: string,
	sdlcPipeline: { SdlcStage }?,
}

export type WorkflowPreset = {
	id: string,
	name: string,
	stages: { SdlcStage }?,
	requiredOutputs: { string }?,
	tracks: { WorkflowTrack },
}

export type SlantCandidate = {
	id: string,
	label: string?,
	stageModels: { [string]: { ModelSlot } }?,
}

export type SlantTrackBinding = {
	id: string,
	workflowId: string,
	syncDownstream: boolean?,
	candidates: { SlantCandidate }?,
}

export type SlantConfig = {
	guidance: string?,
	tracks: { SlantTrackBinding }?,
}

export type ReviewPair = {
	index: number,
	implementer: ModelSlot,
	reviewer: ModelSlot,
	additionalReviewers: { ModelSlot }?,
	quorum: string?,
}

export type ExecutionPlan = {
	kind: string,
	implementer: ModelSlot?,
	reviewer: ModelSlot?,
	implementers: { ModelSlot }?,
	sharedReviewer: ModelSlot?,
	selectionMode: string?,
	council: { ModelSlot }?,
	quorum: string?,
	pairs: { ReviewPair }?,
}

export type ProjectTask = {
	id: string,
	projectId: string,
	originChatId: string,
	originProposalId: string?,
	createdByUserId: string?,
	hostDeviceId: string?,
	title: string,
	domain: any,
	goal: string,
	acceptanceCriteria: { string }?,
	architecturalAssumptions: { string }?,
	expectedPaths: { string }?,
	touchedPaths: { string }?,
	declaredDeps: { string }?,
	managerDeps: { string }?,
	conflictIds: { string }?,
	priority: number?,
	execution: ExecutionPlan,
	sdlcStages: { ResolvedSdlcStage }?,
	sdlcOverrides: { [string]: any }?,
	sdlcTracks: { ProposalTrack }?,
	workflowId: string?,
	verification: { runCiGate: boolean?, commands: { string }?, maxCiRetries: number?, maxReviewIterations: number? }?,
	autoMerge: boolean?,
	status: { kind: string, reason: string? },
	attempts: { any }?,
	selectedAttemptId: string?,
	managerNote: string?,
	createdAt: number?,
	updatedAt: number?,
}

export type TaskConflict = {
	id: string,
	projectId: string,
	kind: string,
	involvedTasks: { string },
	involvedUsers: { string }?,
	summary: string,
	options: { { id: string, label: string, description: string?, action: any } },
	status: { kind: string, chosenOptionId: string?, resolvedBy: string?, note: string? },
	createdAt: number?,
}

export type PoolSnapshot = {
	projectId: string,
	tasks: { ProjectTask },
	conflicts: { TaskConflict },
	rules: { [string]: any }?,
}

M.pool = ui.shared("tasks.pool", {
	projectId = "",
	tasks = {},
	conflicts = {},
	rules = {},
} :: PoolSnapshot)

M.project_pools = ui.shared("tasks.project_pools", {} :: { [string]: PoolSnapshot })

M.settings = ui.shared("tasks.settings", {} :: { [string]: any })
M.rules = ui.shared("tasks.rules", {} :: { [string]: any })
M.selected_task_id = ui.state("tasks.selected_task_id", nil :: string?)
M.active_project_id = ui.state("tasks.active_project_id", nil :: string?)
M.active_layer = ui.state("tasks.active_layer", "in_progress" :: string)

function M.focus_for_board(project_id: string, task_id: string?)
	M.active_project_id:set(project_id)
	if task_id and task_id ~= "" then
		local pool = M.project_pools:peek()[project_id] or M.pool:peek()
		for _, t in (if pool.projectId == project_id then pool.tasks else {}) do
			if t.id == task_id then
				M.active_layer:set(M.kanban_layer_of(t))
				break
			end
		end
		M.selected_task_id:set(task_id)
	else
		M.selected_task_id:set(nil)
	end
end

export type KanbanLayerDef = {
	key: string,
	title: string,
	color: string,
}

M.KANBAN_LAYERS = {
	{ key = "backlog", title = "Backlog", color = "$text.tertiary" },
	{ key = "todo", title = "Todo", color = "$zeron.status.input" },
	{ key = "in_progress", title = "In progress", color = "$zeron.status.working" },
	{ key = "needs_you", title = "Needs You", color = "$zeron.status.approval" },
	{ key = "done", title = "Done", color = "$zeron.status.done" },
} :: { KanbanLayerDef }

export type OutputOption = {
	key: string,
	label: string,
	icon: string,
}

M.OUTPUT_OPTIONS = {
	{ key = "app_running", label = "Web preview", icon = "global" },
	{ key = "video", label = "Video", icon = "action-play" },
	{ key = "image", label = "Image", icon = "gallery" },
	{ key = "diff", label = "Diff", icon = "file-diff" },
	{ key = "ci_logs", label = "Check logs", icon = "terminal" },
} :: { OutputOption }

M.DEFAULT_OUTPUTS = { "app_running", "diff", "ci_logs" } :: { string }

M.PRESETS = {
	chat_breakdown = "Help the user clarify scope before decomposing work. Break requests into focused, independently testable subtasks with clean file boundaries, explicit `depends_on` edges, acceptance criteria, and `expected_paths`. Advise on task breakdown regardless of which model is selected in the chat.",
	orchestrator = "Route and arrange subtasks produced in chats into the Task Manager queue. Match each task to the appropriate slant, order dependencies, and configure stage execution and loop limits without acting as a conversational chat.",
	implementation = "Make minimal, surgical changes that match existing codebase conventions and patterns. Avoid speculative abstractions or unrelated refactors. Run relevant tests and typechecks before finishing, and produce the verification deliverables described in Output Rules.",
	review = "Focus on bugs, spec violations, edge cases, security issues, and architectural mismatches. Ignore style-only nitpicks. Verify acceptance criteria and CI results, and provide concrete file/line fixes for every blocking issue.",
	output_rules = "Always attach a concise git diff summary and CI/test command logs. For UI or interactive changes, keep the app running for live inspection and attach a screenshot or short video when visual verification helps. List any remaining manual checks clearly.",
	merge_rules = "Do not auto-merge by default—hold passing tasks for human review and approval. Require all CI checks and configured reviewer approvals to pass before a task is eligible to merge. Block merging if there are unresolved file overlaps, protected-path edits, or open conflicts.",
}

M.SDLC_STAGE_PRESETS = {
	{
		id = "spec",
		name = "Spec & Plan",
		kind = "work" :: SdlcStageKind,
		description = "Draft design contract, edge cases, and file plan in the worktree before coding.",
		instructions = "Write a concise implementation spec covering interfaces, edge cases, and verification plan before making code edits.",
	},
	{
		id = "tdd-tests",
		name = "TDD Failing Tests",
		kind = "work" :: SdlcStageKind,
		description = "Author reproduction or acceptance tests before implementation begins.",
		instructions = "Write focused failing tests that encode the task's acceptance criteria before implementing the production code.",
	},
	{
		id = "implementation",
		name = "Implementation",
		kind = "work" :: SdlcStageKind,
		description = "Implement the task and run the relevant tests.",
		instructions = M.PRESETS.implementation,
	},
	{
		id = "visual-qa",
		name = "Visual QA",
		kind = "review" :: SdlcStageKind,
		description = "Verify rendered layout, spacing, responsive bounds, and light/dark contrast.",
		instructions = "Inspect UI changes, layout bounds, responsiveness, and contrast. Flag any visual regressions with concrete fixes.",
	},
	{
		id = "security-audit",
		name = "Security Audit",
		kind = "review" :: SdlcStageKind,
		description = "Fresh-context check for auth, input validation, injection, and secret boundaries.",
		instructions = "Audit the diff strictly for security vulnerabilities, unsafe trust boundaries, privilege escalation, and secret leaks.",
	},
	{
		id = "docs-changelog",
		name = "Docs & Changelog",
		kind = "work" :: SdlcStageKind,
		description = "Update documentation and inline comments once implementation and checks pass.",
		instructions = "Update relevant docs, comments, and changelog notes to match the final behavior without touching unrelated files.",
	},
}

function M.default_sdlc_pipeline(): { SdlcStage }
	return {
		{
			id = "implementation",
			name = "Implementation",
			kind = "work",
			models = {},
			council = false,
			quorum = "unanimous",
			commands = {},
			instructions = M.PRESETS.implementation,
			onlySlants = {},
			slantOverrides = {},
		},
		{
			id = "ci-gate",
			name = "CI Gate",
			kind = "check",
			models = {},
			council = false,
			quorum = "unanimous",
			commands = {},
			instructions = "Deterministic build, lint, and test verification.",
			onlySlants = {},
			slantOverrides = {},
			maxIterations = 2,
		},
		{
			id = "code-review",
			name = "Code Review",
			kind = "review",
			models = {},
			council = false,
			quorum = "unanimous",
			commands = {},
			instructions = M.PRESETS.review,
			onlySlants = {},
			slantOverrides = {},
			maxIterations = 3,
		},
	}
end

local function to_engine_model_slot(slot: any): { [string]: any }?
	if type(slot) ~= "table" then
		return nil
	end
	local model = if type(slot.model) == "string" then slot.model else ""
	local harness = if type(slot.harness) == "string" and slot.harness ~= ""
		then slot.harness
		else string.match(model, "^([^/]+)/")
	if not harness or harness == "" then
		return nil
	end
	local bare_model = string.match(model, "^[^/]+/(.+)$") or model
	return {
		harness = harness,
		model = bare_model,
		effort = slot.effort,
		fast = slot.fast,
	}
end

local function to_engine_stage(stage: SdlcStage): { [string]: any }
	local models: { any } = {}
	for _, m in (stage.models or {}) do
		local encoded = to_engine_model_slot(m)
		if encoded then
			table.insert(models, encoded)
		end
	end
	local overrides: { [string]: any } = {}
	for slant_key, ov in (stage.slantOverrides or {}) do
		if type(ov) == "table" and type(ov.mode) == "string" then
			if ov.mode == "skip" then
				overrides[string.lower(slant_key)] = { mode = "skip" }
			elseif ov.mode == "override" then
				local ov_models: { any } = {}
				for _, m in (ov.models or {}) do
					local encoded = to_engine_model_slot(m)
					if encoded then
						table.insert(ov_models, encoded)
					end
				end
				overrides[string.lower(slant_key)] = {
					mode = "override",
					models = ov_models,
					council = ov.council,
					quorum = ov.quorum,
					commands = ov.commands or {},
					instructions = ov.instructions,
				}
			end
		end
	end
	return {
		id = stage.id,
		name = stage.name,
		kind = stage.kind,
		models = models,
		council = stage.council == true,
		quorum = stage.quorum or "unanimous",
		commands = stage.commands or {},
		instructions = stage.instructions or "",
		onlySlants = stage.onlySlants or {},
		slantOverrides = overrides,
		maxIterations = stage.maxIterations,
		loopTarget = stage.loopTarget,
		skipByDefault = stage.skipByDefault,
	}
end

function M.sync_sdlc_pipeline_to_engine(
	scope: "project" | "global",
	project_id: string?,
	stages: { SdlcStage }?,
	slants: { { id: string, name: string, instructions: string? } }?
)
	local current = M.settings:peek()
	if type(current) ~= "table" then current = {} end
	local global = table.clone(current.global or {})
	local per_project = table.clone(current.perProject or {})
	local target = if scope == "project" and project_id and project_id ~= ""
		then table.clone(per_project[project_id] or global)
		else global
	if stages then
		local encoded: { any } = {}
		for _, stage in stages do
			table.insert(encoded, to_engine_stage(stage))
		end
		target.sdlcPipeline = encoded
	end
	if slants then
		local guidance: { [string]: string } = {}
		for _, slant in slants do
			guidance[slant.name] = slant.instructions or ""
		end
		target.slantGuidance = guidance
	end
	if target ~= global and project_id then per_project[project_id] = target end
	local next_settings = { global = global, perProject = per_project }
	M.settings:set({ global = global, perProject = per_project, autoQueueProjects = current.autoQueueProjects })
	local ok, prom = pcall(M.save_settings, next_settings)
	if ok and (type(prom) == "table" or type(prom) == "userdata") and prom.after then
		prom:after(function() end, function() end)
	end
end

function M.sync_slants_to_engine(
	scope: "project" | "global",
	project_id: string?,
	slants: { [string]: SlantConfig }
)
	local current = M.settings:peek()
	if type(current) ~= "table" then current = {} end
	local global = table.clone(current.global or {})
	local per_project = table.clone(current.perProject or {})
	local target = if scope == "project" and project_id and project_id ~= ""
		then table.clone(per_project[project_id] or global)
		else global
	target.slants = slants
	if target ~= global and project_id then per_project[project_id] = target end
	local next_settings = { global = global, perProject = per_project }
	M.settings:set({ global = global, perProject = per_project, autoQueueProjects = current.autoQueueProjects })
	local ok, prom = pcall(M.save_settings, next_settings)
	if ok and (type(prom) == "table" or type(prom) == "userdata") and prom.after then
		prom:after(function() end, function() end)
	end
end

function M.sync_workflows_to_engine(
	scope: "project" | "global",
	project_id: string?,
	workflows: { WorkflowPreset }?,
	active_workflow_id: string?
)
	local current = M.settings:peek()
	if type(current) ~= "table" then current = {} end
	local global = table.clone(current.global or {})
	local per_project = table.clone(current.perProject or {})
	local target = if scope == "project" and project_id and project_id ~= ""
		then table.clone(per_project[project_id] or global)
		else global

	if workflows then
		local encoded_wfs: { any } = {}
		for _, wf in workflows do
			local encoded_tracks: { any } = {}
			for _, tr in (wf.tracks or {}) do
				local encoded_stages: { any } = {}
				for _, st in (tr.sdlcPipeline or {}) do
					table.insert(encoded_stages, to_engine_stage(st))
				end
				table.insert(encoded_tracks, {
					id = tr.id,
					name = tr.name,
					sdlcPipeline = encoded_stages,
				})
			end
			local wf_stages: { any } = {}
			for _, st in (wf.stages or {}) do
				table.insert(wf_stages, to_engine_stage(st))
			end
			table.insert(encoded_wfs, {
				id = wf.id,
				name = wf.name,
				stages = wf_stages,
				requiredOutputs = wf.requiredOutputs or {},
				tracks = encoded_tracks,
			})
		end
		target.workflows = encoded_wfs
	end

	if active_workflow_id and active_workflow_id ~= "" then
		target.activeWorkflowId = active_workflow_id
		local list = workflows or M.effective_workflows(scope, project_id, false)
		for _, wf in list do
			if wf.id == active_workflow_id and #(wf.tracks or {}) > 0 then
				local track0 = wf.tracks[1].sdlcPipeline
				if type(track0) == "table" and #track0 > 0 then
					local encoded: { any } = {}
					for _, st in track0 do
						table.insert(encoded, to_engine_stage(st))
					end
					target.sdlcPipeline = encoded
				end
				break
			end
		end
	end

	if target ~= global and project_id then per_project[project_id] = target end
	local next_settings = { global = global, perProject = per_project }
	M.settings:set({ global = global, perProject = per_project, autoQueueProjects = current.autoQueueProjects })
	local ok, prom = pcall(M.save_settings, next_settings)
	if ok and (type(prom) == "table" or type(prom) == "userdata") and prom.after then
		prom:after(function() end, function() end)
	end
end

export type CandidateEntry = {
	id: string,
	harness: string,
	model: string,
	label: string,
	status: string?,
	attempt: any?,
	track_id: number?,
}

local project_model_prefs_persist = ui.persist("shell_workspace_project_model_prefs", {} :: { [string]: any })
local global_model_prefs_persist = ui.persist("shell_workspace_global_model_prefs", {} :: { [string]: any })
M.project_model_prefs = project_model_prefs_persist
M.global_model_prefs = global_model_prefs_persist

function M.expected_outputs_for(project_id: string?): { string }
	if project_id and project_id ~= "" then
		local proj_entry = project_model_prefs_persist:get()[project_id]
		if type(proj_entry) == "table" and type(proj_entry.expected_outputs) == "table" and #proj_entry.expected_outputs > 0 then
			return proj_entry.expected_outputs
		end
	end
	local global_entry = global_model_prefs_persist:get()
	if type(global_entry) == "table" and type(global_entry.expected_outputs) == "table" and #global_entry.expected_outputs > 0 then
		return global_entry.expected_outputs
	end
	local s = M.settings:get()
	if type(s) == "table" and type(s.global) == "table" and type(s.global.implementer) == "table" then
		local raw = s.global.implementer.expectedOutputs
		if type(raw) == "table" and #raw > 0 then
			local out: { string } = {}
			for _, item in raw do
				if type(item) == "table" then
					if item.kind == "appRunning" then
						table.insert(out, "app_running")
					elseif item.kind == "video" then
						table.insert(out, "video")
					elseif item.kind == "image" then
						table.insert(out, "image")
					elseif item.kind == "diff" then
						table.insert(out, "diff")
					elseif item.kind == "ciLogs" then
						table.insert(out, "ci_logs")
					elseif item.kind == "custom" and type(item.value) == "string" and item.value ~= "" then
						table.insert(out, `custom:{item.value}`)
					end
				end
			end
			if #out > 0 then
				return out
			end
		end
	end
	return M.DEFAULT_OUTPUTS
end

export type TaskManagerSlot = {
	harness: string?,
	model: string?,
	effort: string?,
	fast: boolean?,
	options: { [string]: string }?,
}

function M.task_manager_slot(project_id: string?, session_project_id: string?): TaskManagerSlot?
	local function usable(slot: any): TaskManagerSlot?
		if type(slot) == "table" and ((type(slot.model) == "string" and slot.model ~= "") or (type(slot.harness) == "string" and slot.harness ~= "")) then
			return slot
		end
		return nil
	end

	local proj_prefs = project_model_prefs_persist:get()
	if type(proj_prefs) == "table" then
		for _, pid in { session_project_id, project_id } do
			if pid and pid ~= "" then
				local entry = proj_prefs[pid]
				local slot = if type(entry) == "table" and type(entry.slots) == "table" then usable(entry.slots.orchestrator) else nil
				if slot then
					return slot
				end
			end
		end
	end

	local s = M.settings:get()
	if type(s) == "table" and type(s.perProject) == "table" then
		for _, pid in { project_id, session_project_id } do
			if pid and pid ~= "" then
				local proj = s.perProject[pid]
				local slot = if type(proj) == "table" and type(proj.taskManager) == "table" then usable(proj.taskManager.modelSlot) else nil
				if slot then
					return slot
				end
			end
		end
	end

	local global_prefs = global_model_prefs_persist:get()
	if type(global_prefs) == "table" and type(global_prefs.slots) == "table" then
		local slot = usable(global_prefs.slots.orchestrator)
		if slot then
			return slot
		end
	end

	if type(s) == "table" then
		local g_slot = if type(s.global) == "table" and type(s.global.taskManager) == "table" then usable(s.global.taskManager.modelSlot) else nil
		if g_slot then
			return g_slot
		end
	end

	return nil
end

local function effective_engine_role(project_id: string?): any?
	local s = M.settings:get()
	if type(s) ~= "table" then
		return nil
	end
	if project_id and project_id ~= "" and type(s.perProject) == "table" and type(s.perProject[project_id]) == "table" then
		return s.perProject[project_id]
	end
	return if type(s.global) == "table" then s.global else nil
end

function M.instructions_for(project_id: string?, role: "chat_breakdown" | "orchestrator" | "implementation" | "review", slant_id: string?): string
	local role_settings = effective_engine_role(project_id)
	if type(role_settings) == "table" then
		if slant_id and slant_id ~= "" then
			local key = string.lower(slant_id)
			if role == "implementation" and type(role_settings.implementer) == "table" and type(role_settings.implementer.domainInstructions) == "table" then
				local v = role_settings.implementer.domainInstructions[key]
				if type(v) == "string" and v ~= "" then
					return v
				end
			elseif role == "review" and type(role_settings.reviewer) == "table" and type(role_settings.reviewer.domainInstructions) == "table" then
				local v = role_settings.reviewer.domainInstructions[key]
				if type(v) == "string" and v ~= "" then
					return v
				end
			end
		else
			if role == "chat_breakdown" and type(role_settings.orchestrator) == "table" and type(role_settings.orchestrator.chatBreakdownInstructions) == "string" and role_settings.orchestrator.chatBreakdownInstructions ~= "" then
				return role_settings.orchestrator.chatBreakdownInstructions
			elseif role == "orchestrator" and type(role_settings.orchestrator) == "table" and type(role_settings.orchestrator.instructions) == "string" and role_settings.orchestrator.instructions ~= "" then
				return role_settings.orchestrator.instructions
			elseif role == "implementation" and type(role_settings.implementer) == "table" and type(role_settings.implementer.instructions) == "string" and role_settings.implementer.instructions ~= "" then
				return role_settings.implementer.instructions
			elseif role == "review" and type(role_settings.reviewer) == "table" and type(role_settings.reviewer.globalInstructions) == "string" and role_settings.reviewer.globalInstructions ~= "" then
				return role_settings.reviewer.globalInstructions
			end
		end
	end

	if project_id and project_id ~= "" then
		local proj = project_model_prefs_persist:get()[project_id]
		if type(proj) == "table" then
			if slant_id and slant_id ~= "" and type(proj.slants) == "table" then
				for _, sl in proj.slants do
					if sl.id == slant_id then
						local v = if role == "implementation" then sl.impl_instructions elseif role == "review" then sl.review_instructions else nil
						if type(v) == "string" and v ~= "" then
							return v
						end
					end
				end
			elseif type(proj.instructions) == "table" then
				local v = proj.instructions[role]
				if type(v) == "string" and v ~= "" then
					return v
				end
			end
		end
	end

	local global_prefs = global_model_prefs_persist:get()
	if type(global_prefs) == "table" then
		if slant_id and slant_id ~= "" and type(global_prefs.slants) == "table" then
			for _, sl in global_prefs.slants do
				if sl.id == slant_id then
					local v = if role == "implementation" then sl.impl_instructions elseif role == "review" then sl.review_instructions else nil
					if type(v) == "string" and v ~= "" then
						return v
					end
				end
			end
		elseif type(global_prefs.instructions) == "table" then
			local v = global_prefs.instructions[role]
			if type(v) == "string" and v ~= "" then
				return v
			end
		end
	end

	return M.PRESETS[role]
end

function M.rule_for(project_id: string?, kind: "output_rules" | "merge_rules"): string
	local role_settings = effective_engine_role(project_id)
	if type(role_settings) == "table" then
		if kind == "output_rules" and type(role_settings.implementer) == "table" and type(role_settings.implementer.outputRules) == "string" and role_settings.implementer.outputRules ~= "" then
			return role_settings.implementer.outputRules
		elseif kind == "merge_rules" and type(role_settings.orchestrator) == "table" and type(role_settings.orchestrator.mergeRules) == "string" and role_settings.orchestrator.mergeRules ~= "" then
			return role_settings.orchestrator.mergeRules
		end
	end

	if project_id and project_id ~= "" then
		local proj = project_model_prefs_persist:get()[project_id]
		if type(proj) == "table" and type(proj[kind]) == "string" and proj[kind] ~= "" then
			return proj[kind]
		end
	end

	local global_prefs = global_model_prefs_persist:get()
	if type(global_prefs) == "table" and type(global_prefs[kind]) == "string" and global_prefs[kind] ~= "" then
		return global_prefs[kind]
	end

	return M.PRESETS[kind]
end

export type CompletionRule = { name: string, instructions: string, target: "output" | "merge" }
export type CompletionRules = { [string]: CompletionRule }

function M.completion_rules_for(project_id: string?): CompletionRules
	local settings = M.settings:get()
	local global = settings.global or {}
	local project = if project_id then (settings.perProject or {})[project_id] else nil
	if project and type(project.completionRules) == "table" then
		return project.completionRules
	end

	local explicit_global = type(global.completionRules) == "table"
	local rules: CompletionRules = if explicit_global then table.clone(global.completionRules) else {}
	local function apply(id: "output" | "merge", name: string, preset: string, global_text: string?, project_text: string?)
		local inherited = global_text or preset
		local override = project_text ~= nil and project_text ~= inherited and project_text ~= preset
		if override or not explicit_global then
			local instructions = if override and project_text ~= nil then project_text else inherited
			for key, rule in rules do
				if rule.target == id then
					rules[key] = nil
				end
			end
			if string.match(instructions, "%S") then
				rules[id] = { name = name, instructions = instructions, target = id }
			end
		end
	end

	apply("output", "Output rules", M.PRESETS.output_rules, (global.implementer or {}).outputRules,
		if project then (project.implementer or {}).outputRules else nil)
	apply("merge", "Merge rules", M.PRESETS.merge_rules, (global.orchestrator or {}).mergeRules,
		if project then (project.orchestrator or {}).mergeRules else nil)
	return rules
end

function M.save_completion_rule(project_id: string?, id: string, rule: CompletionRule?): any
	return ui.call("tasks.set_completion_rule", { projectId = project_id, id = id, rule = rule })
end

function M.copy_completion_rules_to_global(project_id: string): any
	return ui.call("tasks.set_completion_rule", { copyFromProjectId = project_id })
end

function M.sync_instructions_to_engine(
	scope: "project" | "global",
	project_id: string?,
	patch: {
		chat_breakdown: string?,
		orchestrator: string?,
		implementation: string?,
		review: string?,
		output_rules: string?,
		merge_rules: string?,
		slant_id: string?,
		slant_implementation: string?,
		slant_review: string?,
	}
)
	local current = M.settings:peek()
	if type(current) ~= "table" then
		current = {}
	end
	local global = table.clone(current.global or {})
	local per_project = table.clone(current.perProject or {})

	local target: { [string]: any }
	if scope == "project" and project_id and project_id ~= "" then
		target = table.clone(per_project[project_id] or global)
	else
		target = global
	end

	local orch = table.clone(target.orchestrator or {})
	local imp = table.clone(target.implementer or {})
	local rev = table.clone(target.reviewer or {})

	if patch.chat_breakdown ~= nil then
		orch.chatBreakdownInstructions = patch.chat_breakdown
	end
	if patch.orchestrator ~= nil then
		orch.instructions = patch.orchestrator
	end
	if patch.merge_rules ~= nil then
		orch.mergeRules = patch.merge_rules
	end
	if patch.implementation ~= nil then
		imp.instructions = patch.implementation
	end
	if patch.output_rules ~= nil then
		imp.outputRules = patch.output_rules
	end
	if patch.review ~= nil then
		rev.globalInstructions = patch.review
	end
	if patch.slant_id and patch.slant_id ~= "" then
		local key = string.lower(patch.slant_id)
		if patch.slant_implementation ~= nil then
			local dom_imp = table.clone(imp.domainInstructions or {})
			dom_imp[key] = patch.slant_implementation
			imp.domainInstructions = dom_imp
		end
		if patch.slant_review ~= nil then
			local dom_rev = table.clone(rev.domainInstructions or {})
			dom_rev[key] = patch.slant_review
			rev.domainInstructions = dom_rev
		end
	end

	target.orchestrator = orch
	target.implementer = imp
	target.reviewer = rev

	if scope == "project" and project_id and project_id ~= "" then
		per_project[project_id] = target
	else
		global = target
	end

	local ok, prom = pcall(M.save_settings, {
		global = global,
		perProject = per_project,
	})
	if ok and (type(prom) == "table" or type(prom) == "userdata") and prom.after then
		prom:after(function() end, function() end)
	end
end

function M.save_instruction_for(
	project_id: string?,
	kind: "chat_breakdown" | "orchestrator" | "implementation" | "review" | "output_rules" | "merge_rules",
	text_val: string
)
	local scope: "project" | "global" = if project_id and project_id ~= "" then "project" else "global"
	if scope == "project" and project_id then
		local all = table.clone(project_model_prefs_persist:peek())
		local entry = table.clone(all[project_id] or {})
		if kind == "output_rules" or kind == "merge_rules" then
			entry[kind] = text_val
		else
			local instr = table.clone(entry.instructions or {})
			instr[kind] = text_val
			entry.instructions = instr
		end
		all[project_id] = entry
		project_model_prefs_persist:set(all)
	else
		if kind == "output_rules" or kind == "merge_rules" then
			global_model_prefs_persist:set_key(kind, text_val)
		else
			local instr = table.clone(global_model_prefs_persist:peek().instructions or {})
			instr[kind] = text_val
			global_model_prefs_persist:set_key("instructions", instr)
		end
	end

	M.sync_instructions_to_engine(scope, project_id, {
		chat_breakdown = if kind == "chat_breakdown" then text_val else nil,
		orchestrator = if kind == "orchestrator" then text_val else nil,
		implementation = if kind == "implementation" then text_val else nil,
		review = if kind == "review" then text_val else nil,
		output_rules = if kind == "output_rules" then text_val else nil,
		merge_rules = if kind == "merge_rules" then text_val else nil,
	})
end

function M.watch(project_id: string, activate: boolean?)
	if project_id ~= "" then
		ui.invoke("tasks.watch", { projectId = project_id, activate = activate })
	end
end

function M.assignment_commands(t: ProjectTask): { string }
	local checks: { string } = {}
	local function collect(commands: { string }?)
		for _, cmd in commands or {} do
			if not table.find(checks, cmd) then table.insert(checks, cmd) end
		end
	end
	collect(if t.verification then t.verification.commands else nil)
	for _, stage in t.sdlcStages or {} do collect((stage :: any).commands) end
	for _, track in t.sdlcTracks or {} do
		for _, process in (track :: any).processes or {} do
			for _, step in process.steps or {} do
				if step.command then collect({ step.command }) end
			end
		end
	end
	return checks
end

function M.assignment_preview(t: ProjectTask): string
	local checks = M.assignment_commands(t)
	local scope = if #(t.expectedPaths or {}) > 0 then table.concat(t.expectedPaths or {}, ", ") else "No candidate paths specified"
	local checks_text = if #checks > 0 then "Local commands\n" .. table.concat(checks, "\n") else "No shell checks requested"
	return `{t.title} · {scope}\n{checks_text}`
end

function M.decisions(request: { [string]: any }): any
	return ui.call("tasks.decisions", request)
end

function M.preview(request: { [string]: any }): any
	return ui.call("tasks.preview", request)
end

function M.deliver(request: { [string]: any }): any
	return ui.call("tasks.deliver", request)
end

function M.list(project_id: string): any
	return ui.call("tasks.list", { projectId = project_id })
end

function M.create(project_id: string, task: { [string]: any }, origin_chat_id: string?): any
	return ui.call("tasks.create", {
		projectId = project_id,
		originChatId = origin_chat_id,
		task = task,
	})
end

function M.approve_proposal(project_id: string, proposal_id: string?, task_ids: { string }?, remember: boolean?, versions: { [string]: number }?): any
	return ui.call("tasks.approve_proposal", {
		projectId = project_id,
		proposalId = proposal_id,
		taskIds = task_ids,
		remember = remember,
		expectedVersions = versions,
	})
end

function M.update(project_id: string, task_id: string, patch: { [string]: any }): any
	return ui.call("tasks.update", {
		projectId = project_id,
		taskId = task_id,
		patch = patch,
	})
end

function M.cancel(project_id: string, task_id: string, expected_version: number?): any
	return ui.call("tasks.cancel", {
		projectId = project_id,
		taskId = task_id,
		expectedVersion = expected_version,
	})
end

function M.complete(project_id: string, task_id: string, expected_version: number?, waive_dependent_task_ids: { string }?): any
	return ui.call("tasks.complete", {
		projectId = project_id,
		taskId = task_id,
		expectedVersion = expected_version,
		waiveDependentTaskIds = waive_dependent_task_ids or {},
	})
end

function M.stop(project_id: string, task_id: string, expected_version: number?): any
	return ui.call("tasks.stop", {
		projectId = project_id,
		taskId = task_id,
		expectedVersion = expected_version,
	})
end

function M.resume(project_id: string, task_id: string, expected_version: number?): any
	return ui.call("tasks.resume", {
		projectId = project_id,
		taskId = task_id,
		expectedVersion = expected_version,
	})
end

function M.remove_from_board(project_id: string, task_id: string, expected_version: number?): any
	return ui.call("tasks.remove_from_board", {
		projectId = project_id,
		taskId = task_id,
		expectedVersion = expected_version,
	})
end

function M.restore_to_board(project_id: string, task_id: string, expected_version: number?): any
	return ui.call("tasks.restore_to_board", {
		projectId = project_id,
		taskId = task_id,
		expectedVersion = expected_version,
	})
end

function M.resolve_dependency(
	project_id: string,
	task_id: string,
	prerequisite_task_id: string,
	action: { [string]: any },
	expected_version: number?
): any
	return ui.call("tasks.resolve_dependency", {
		projectId = project_id,
		taskId = task_id,
		prerequisiteTaskId = prerequisite_task_id,
		action = action,
		expectedVersion = expected_version,
	})
end

function M.resolve_conflict(project_id: string, conflict_id: string, chosen_option_id: string, note: string?): any
	return ui.call("tasks.resolve_conflict", {
		projectId = project_id,
		conflictId = conflict_id,
		chosenOptionId = chosen_option_id,
		note = note,
	})
end

function M.select_attempt(
	project_id: string,
	task_id: string,
	attempt_id: string,
	expected_version: number?,
	candidate_revision: string?
): any
	return ui.call("tasks.select_attempt", {
		projectId = project_id,
		taskId = task_id,
		attemptId = attempt_id,
		expectedVersion = expected_version,
		candidateRevision = candidate_revision,
	})
end

export type DependencyEvaluationUI = {
	prerequisiteTaskId: string,
	kind: string,
	source: string,
	state: string,
	title: string,
	detail: string,
	requiredTargetRef: string,
	tone: string,
	canResolve: boolean,
}

export type IntegrationSummaryUI = {
	badge: string,
	badgeTone: string,
	line: string,
	lineColor: string,
	icon: string,
	targetRef: string,
	revision: string?,
}

function M.short_rev(rev: string?): string?
	if type(rev) ~= "string" or rev == "" then
		return nil
	end
	return if #rev > 7 then string.sub(rev, 1, 7) else rev
end

function M.integration_summary(t: ProjectTask, all_tasks: { ProjectTask }?): IntegrationSummaryUI?
	local sk = M.status_kind(t)
	local target = if type((t :: any).targetRef) == "string" and (t :: any).targetRef ~= "" then (t :: any).targetRef else "main"
	local rev = M.short_rev((t :: any).selectedCandidateRevision)
	local ist = (t :: any).integrationStatus
	local ist_kind = if type(ist) == "table" then ist.kind else nil
	local pending = false
	for _, eff in ((t :: any).pendingEffects or {}) do
		if type(eff) == "table" and eff.kind == "integrationPending" then
			pending = true
			break
		end
	end

	local waiting_titles: { string } = {}
	if all_tasks then
		for _, other in all_tasks do
			if other.id ~= t.id and M.status_kind(other) ~= "completed" and M.status_kind(other) ~= "cancelled" then
				for _, dep in (other.declaredDeps or {}) do
					if dep == t.id then
						table.insert(waiting_titles, other.title)
						break
					end
				end
			end
		end
	end
	local waiting_suffix = if #waiting_titles == 1
		then ` · {waiting_titles[1]} is still waiting`
		elseif #waiting_titles > 1 then ` · {#waiting_titles} tasks still waiting`
		else ""

	if ist_kind == "integrated" then
		local vref = if type(ist.targetRef) == "string" and ist.targetRef ~= "" then ist.targetRef else target
		return {
			badge = "Integrated",
			badgeTone = "success",
			line = `Verified on {vref}{if #waiting_titles > 0 then " · Ready to start" else ""}`,
			lineColor = "$zeron.status.done",
			icon = "check-circle",
			targetRef = vref,
			revision = M.short_rev(ist.revision) or rev,
		}
	end
	if sk == "completed" then
		if rev ~= nil or pending then
			return {
				badge = "Completed",
				badgeTone = "neutral",
				line = `{target} unchanged{waiting_suffix}`,
				lineColor = "$zeron.status.approval",
				icon = "clock-circle",
				targetRef = target,
				revision = rev,
			}
		end
		return {
			badge = "Completed",
			badgeTone = "neutral",
			line = "Earlier record · No revision evidence",
			lineColor = "$text.tertiary",
			icon = "info-circle",
			targetRef = target,
			revision = nil,
		}
	end
	if ist_kind == "pending" or ist_kind == "requested" or pending then
		return {
			badge = "Selected",
			badgeTone = "info",
			line = `Waiting for integration on {target}`,
			lineColor = "$zeron.status.approval",
			icon = "clock-circle",
			targetRef = target,
			revision = rev,
		}
	end
	return nil
end

function M.effective_edges(t: ProjectTask): { any }
	local default_ref = if type((t :: any).targetRef) == "string" and (t :: any).targetRef ~= "" then (t :: any).targetRef else "main"
	local edges: { any } = {}
	local seen: { [string]: boolean } = {}
	for _, e in ((t :: any).dependencyEdges or {}) do
		if type(e) == "table" and type(e.prerequisiteTaskId) == "string" and not seen[e.prerequisiteTaskId] then
			seen[e.prerequisiteTaskId] = true
			table.insert(edges, e)
		end
	end
	for _, dep_id in (t.declaredDeps or {}) do
		if not seen[dep_id] then
			seen[dep_id] = true
			table.insert(edges, {
				prerequisiteTaskId = dep_id,
				kind = "targetRevision",
				source = "declared",
				requiredTargetRef = default_ref,
			})
		end
	end
	for _, dep_id in (t.managerDeps or {}) do
		if not seen[dep_id] then
			seen[dep_id] = true
			table.insert(edges, {
				prerequisiteTaskId = dep_id,
				kind = "schedulingHold",
				source = "manager",
			})
		end
	end
	return edges
end

function M.evaluate_dependencies(t: ProjectTask, all_tasks: { ProjectTask }): { DependencyEvaluationUI }
	local by_id: { [string]: ProjectTask } = {}
	for _, item in all_tasks do
		by_id[item.id] = item
	end
	local default_ref = if type((t :: any).targetRef) == "string" and (t :: any).targetRef ~= "" then (t :: any).targetRef else "main"
	local out: { DependencyEvaluationUI } = {}
	for _, edge in M.effective_edges(t) do
		local prereq_id = edge.prerequisiteTaskId
		local prereq = by_id[prereq_id]
		local p_name = if prereq then prereq.title else prereq_id
		local kind = edge.kind or "targetRevision"
		local target_ref = if type(edge.requiredTargetRef) == "string" and edge.requiredTargetRef ~= ""
			then edge.requiredTargetRef else default_ref
		if edge.waiver ~= nil then
			table.insert(out, {
				prerequisiteTaskId = prereq_id,
				kind = kind,
				source = edge.source or "declared",
				state = "waived",
				title = "Allowed to proceed",
				detail = `The exception applies only to {t.title}. {target_ref} is unchanged.`,
				requiredTargetRef = target_ref,
				tone = "$accent",
				canResolve = false,
			})
		elseif kind == "schedulingHold" then
			local done = prereq and (M.status_kind(prereq) == "completed" or M.status_kind(prereq) == "cancelled")
			table.insert(out, {
				prerequisiteTaskId = prereq_id,
				kind = kind,
				source = edge.source or "manager",
				state = if done then "satisfied" else "waitingForHold",
				title = if done then "Hold released" else "Waiting for the checkout",
				detail = if done then `{p_name} finished using this checkout.` else `{p_name} is using this checkout. This task will wait for release.`,
				requiredTargetRef = target_ref,
				tone = if done then "$zeron.status.done" else "$zeron.status.approval",
				canResolve = not done,
			})
		elseif kind == "deliveredOutcome" then
			local psk = if prereq then M.status_kind(prereq) else "missing"
			local delivered = prereq and psk == "completed" and (prereq :: any).deliveredOutcome ~= nil
			local cancelled = not prereq or psk == "cancelled"
			table.insert(out, {
				prerequisiteTaskId = prereq_id,
				kind = kind,
				source = edge.source or "declared",
				state = if delivered then "satisfied" elseif cancelled then "unresolvedCancelled" else "waitingForOutcome",
				title = if delivered then "Outcome delivered" elseif cancelled then `{p_name} was cancelled` else "Waiting for outcome delivery",
				detail = if delivered then `{p_name} delivered its requested outcome.` else `{p_name} must deliver its outcome before this task starts.`,
				requiredTargetRef = target_ref,
				tone = if delivered then "$zeron.status.done" else "$zeron.status.approval",
				canResolve = not delivered,
			})
		else
			-- Match the engine's full revision identity. Only abbreviate for display.
			local required = edge.requiredRevision or (prereq and (prereq :: any).selectedCandidateRevision)
			local req_rev = M.short_rev(required)
			local receipts = if prereq then ((prereq :: any).integrationReceipts or {}) else {}
			local matched: any = nil
			local wrong: any = nil
			for _, r in receipts do
				if type(r) == "table" and r.verified then
					local rev_ok = required == nil or r.candidateRevision == required
					if rev_ok and r.targetRef == target_ref then
						matched = r
					elseif rev_ok and r.targetRef ~= target_ref then
						wrong = r
					end
				end
			end
			if matched then
				table.insert(out, {
					prerequisiteTaskId = prereq_id,
					kind = kind,
					source = edge.source or "declared",
					state = "satisfied",
					title = "Requirement met",
					detail = `{target_ref} contains {M.short_rev(matched.candidateRevision) or "result"}. Ready to start.`,
					requiredTargetRef = target_ref,
					tone = "$zeron.status.done",
					canResolve = false,
				})
			elseif wrong then
				table.insert(out, {
					prerequisiteTaskId = prereq_id,
					kind = kind,
					source = edge.source or "declared",
					state = "wrongTarget",
					title = `Waiting for {p_name} on {target_ref}`,
					detail = `{M.short_rev(wrong.candidateRevision) or "Result"} is on {wrong.targetRef} only.`,
					requiredTargetRef = target_ref,
					tone = "$zeron.status.approval",
					canResolve = true,
				})
			elseif not prereq or M.status_kind(prereq) == "cancelled" then
				table.insert(out, {
					prerequisiteTaskId = prereq_id,
					kind = kind,
					source = edge.source or "declared",
					state = "unresolvedCancelled",
					title = `{p_name} was cancelled`,
					detail = `Still needs the revision on {target_ref}.`,
					requiredTargetRef = target_ref,
					tone = "$zeron.status.approval",
					canResolve = true,
				})
			elseif M.status_kind(prereq) == "completed" and (prereq :: any).selectedCandidateRevision == nil and #receipts == 0 then
				table.insert(out, {
					prerequisiteTaskId = prereq_id,
					kind = kind,
					source = edge.source or "declared",
					state = "legacyUnclear",
					title = "Requirement unclear",
					detail = "The earlier record has no target revision.",
					requiredTargetRef = target_ref,
					tone = "$zeron.status.approval",
					canResolve = true,
				})
			else
				table.insert(out, {
					prerequisiteTaskId = prereq_id,
					kind = kind,
					source = edge.source or "declared",
					state = "waitingForRevision",
					title = `Waiting for {p_name} on {target_ref}`,
					detail = if req_rev then `Needs {req_rev} on {target_ref}` else `Waiting for verified revision on {target_ref}`,
					requiredTargetRef = target_ref,
					tone = "$zeron.status.approval",
					canResolve = false,
				})
			end
		end
	end
	return out
end

function M.automatic_queue(project_id: string): boolean
	local projects = M.settings:get().autoQueueProjects or {}
	return table.find(projects, project_id) ~= nil
end

function M.set_automatic_queue(project_id: string, enabled: boolean): any
	return ui.call("tasks.set_project_auto_queue", { projectId = project_id, enabled = enabled })
end

function M.load_settings(): any
	return ui.call("tasks.get_settings", {})
end

function M.project_token_usage(project_id: string): any
	return ui.call("tasks.project_token_usage", { projectId = project_id })
end

function M.set_execution_default(project_id: string?, field: string, value: string?): any
	return ui.call("tasks.set_execution_default", { projectId = project_id, field = field, value = value })
end

function M.save_settings(settings: { [string]: any }): any
	return ui.call("tasks.set_settings", settings)
end

function M.load_rules(project_id: string): any
	return ui.call("tasks.get_rules", { projectId = project_id })
end

function M.save_rules(project_id: string, rules: { [string]: any }): any
	return ui.call("tasks.set_rules", { projectId = project_id, rules = rules })
end

function M.status_kind(t: ProjectTask): string
	if type(t.status) == "table" and t.status.kind then
		return t.status.kind
	end
	return "proposed"
end

function M.for_chat(project_id: string, chat_id: string, include_proposed: boolean?): { ProjectTask }
	local pool = M.project_pools:get()[project_id]
	local result: { ProjectTask } = {}
	for _, task in (pool and pool.tasks) or {} do
		if task.originChatId == chat_id and (task :: any).removedFromBoardAt == nil
			and (include_proposed or M.status_kind(task) ~= "proposed")
		then
			table.insert(result, task)
		end
	end
	return result
end

function M.domain_label(domain: any): string
	if type(domain) == "string" then
		return string.upper(string.sub(domain, 1, 1)) .. string.sub(domain, 2)
	elseif type(domain) == "table" and domain.custom then
		return tostring(domain.custom)
	end
	return "General"
end

function M.lane_of(t: ProjectTask): string
	local k = M.status_kind(t)
	if k == "proposed" or k == "needsDecision" or k == "needsHumanReview" or k == "failed" then
		return "needs_you"
	elseif k == "inProgress" or k == "verifyingCi" or k == "inReview" then
		return "in_progress"
	elseif k == "queued" or k == "pendingTriage" then
		if #(t.declaredDeps or {}) > 0 or #(t.managerDeps or {}) > 0 then
			return "blocked"
		end
		return "not_started"
	elseif k == "completed" then
		return "completed"
	end
	return "not_started"
end

function M.kanban_layer_of(t: ProjectTask): string
	local k = M.status_kind(t)
	if k == "proposed" then
		return "backlog"
	elseif k == "queued" or k == "pendingTriage" then
		return "todo"
	elseif k == "inProgress" or k == "verifyingCi" or k == "inReview" then
		return "in_progress"
	elseif k == "needsDecision" or k == "needsHumanReview" or k == "failed" then
		return "needs_you"
	elseif k == "completed" then
		return "done"
	end
	return "backlog"
end

function M.candidates_of(t: ProjectTask): { CandidateEntry }
	local out: { CandidateEntry } = {}
	local attempts = t.attempts or {}
	if #attempts > 0 then
		for idx, att in attempts do
			local imp = att.implementer or {}
			table.insert(out, {
				id = tostring(att.id or `attempt-{idx}`),
				harness = tostring(imp.harness or "codex"),
				model = tostring(imp.model or imp.harness or "Default"),
				label = tostring(att.label or imp.model or imp.harness or `Attempt {idx}`),
				status = if type(att.status) == "string" then att.status else nil,
				attempt = att,
			})
		end
		return out
	end

	local function planned(track: ProposalTrack?, stages: { ResolvedSdlcStage })
		local work: ResolvedSdlcStage? = nil
		for _, stage in stages do
			if stage.kind == "work" then
				work = work or stage
				if stage.id == "implementation" then work = stage; break end
			end
		end
		local models = if track and track.implementers and #track.implementers > 0
			then track.implementers
			elseif work and work.models and #work.models > 0 then work.models
			elseif track and track.implementer then { track.implementer }
			else {}
		local council = if track and track.implementers and #track.implementers > 0
			then track.implementerCouncil else work and work.council
		if track and track.implementer and #(track.implementers or {}) == 0 and #models <= 1 then
			models = { track.implementer }
		end
		for index, model in models do
			if council and index > 1 then break end
			local label = if model.model ~= "" then model.model else model.harness
			table.insert(out, {
				id = `planned-{if track then track.id else 1}-{index}`,
				harness = model.harness, model = model.model, label = label,
				status = "Pending", track_id = if track then track.id else nil,
			})
		end
	end
	if #(t.sdlcTracks or {}) > 0 then
		for _, track in t.sdlcTracks or {} do
			planned(track, if track.stages and #track.stages > 0 then track.stages else t.sdlcStages or {})
		end
	elseif #(t.sdlcStages or {}) > 0 then
		planned(nil, t.sdlcStages or {})
	end
	if #out > 0 then return out end

	local exec = t.execution
	if type(exec) == "table" then
		if exec.kind == "multiImplementationSharedReviewer" and type(exec.implementers) == "table" then
			for idx, slot in exec.implementers do
				table.insert(out, {
					id = `slot-{idx}`,
					harness = tostring(slot.harness or "codex"),
					model = tostring(slot.model or slot.harness or "Default"),
					label = tostring(slot.model or slot.harness or `Implementer {idx}`),
					status = M.status_kind(t),
					attempt = nil,
				})
			end
		elseif exec.kind == "implementationReviewPairs" and type(exec.pairs) == "table" then
			for idx, pair in exec.pairs do
				local slot = pair.implementer or {}
				table.insert(out, {
					id = `pair-{pair.index or idx}`,
					harness = tostring(slot.harness or "codex"),
					model = tostring(slot.model or slot.harness or "Default"),
					label = tostring(slot.model or slot.harness or `Pair {idx}`),
					status = M.status_kind(t),
					attempt = nil,
				})
			end
		elseif exec.implementer then
			local slot = exec.implementer
			table.insert(out, {
				id = "slot-1",
				harness = tostring(slot.harness or "codex"),
				model = tostring(slot.model or slot.harness or "Default"),
				label = tostring(slot.model or slot.harness or "Implementer"),
				status = M.status_kind(t),
				attempt = nil,
			})
		end
	end
	if #out == 0 then
		table.insert(out, {
			id = "default-1",
			harness = "codex",
			model = "Default",
			label = "Default",
			status = M.status_kind(t),
			attempt = nil,
		})
	end
	return out
end

function M.has_review(t: ProjectTask): boolean
	local exec = t.execution
	if type(exec) == "table" then
		if exec.reviewer ~= nil or exec.sharedReviewer ~= nil then
			return true
		end
		if type(exec.council) == "table" and #exec.council > 0 then
			return true
		end
		if type(exec.pairs) == "table" and #exec.pairs > 0 then
			return true
		end
	end
	for _, att in (t.attempts or {}) do
		if type(att.reviewVerdicts) == "table" and #att.reviewVerdicts > 0 then
			return true
		end
	end
	return false
end

function M.topology_summary(exec: ExecutionPlan): string
	if exec.kind == "multiImplementationSharedReviewer" then
		local n = #(exec.implementers or {})
		return `{n} implementations · shared review`
	elseif exec.kind == "singleWithReviewCouncil" then
		local m = #(exec.council or {})
		return `1 impl · {m} review council`
	elseif exec.kind == "implementationReviewPairs" then
		local k = #(exec.pairs or {})
		return `{k} implementation-review pairs`
	end
	return if exec.reviewer then "1 impl · 1 reviewer" else "1 implementer"
end

local function clone_stage_deep(st: SdlcStage): SdlcStage
	local copy = table.clone(st)
	if type(st.models) == "table" then
		copy.models = table.clone(st.models)
	end
	if type(st.commands) == "table" then
		copy.commands = table.clone(st.commands)
	end
	if type(st.onlySlants) == "table" then
		copy.onlySlants = table.clone(st.onlySlants)
	end
	if type(st.slantOverrides) == "table" then
		local ovs: { [string]: SlantStageOverride } = {}
		for k, v in st.slantOverrides do
			ovs[k] = table.clone(v)
		end
		copy.slantOverrides = ovs
	end
	return copy
end

local function clone_pipeline_deep(list: { SdlcStage }): { SdlcStage }
	local out: { SdlcStage } = {}
	for _, st in list do
		table.insert(out, clone_stage_deep(st))
	end
	return out
end

function M.default_workflows(base_pipeline: { SdlcStage }): { WorkflowPreset }
	local verified_stages = clone_pipeline_deep(base_pipeline)
	local lean_stages: { SdlcStage } = {}
	for _, st in base_pipeline do
		if st.kind == "work" or st.kind == "check" then
			local lean_st = clone_stage_deep(st)
			if lean_st.kind == "check" then
				lean_st.maxIterations = 1
			end
			table.insert(lean_stages, lean_st)
		end
	end
	if #lean_stages == 0 and #verified_stages > 0 then
		table.insert(lean_stages, clone_stage_deep(verified_stages[1]))
	end

	return {
		{
			id = "wf-verified",
			name = "Default Verified",
			tracks = {
				{ id = "track-a", name = "Track A · Verified", sdlcPipeline = verified_stages },
			},
		},
		{
			id = "wf-compare",
			name = "Full vs Lean Compare",
			tracks = {
				{ id = "track-a", name = "Track A · Full verified", sdlcPipeline = clone_pipeline_deep(verified_stages) },
				{ id = "track-b", name = "Track B · Lean fast", sdlcPipeline = clone_pipeline_deep(lean_stages) },
			},
		},
		{
			id = "wf-lean",
			name = "Lean Fast",
			tracks = {
				{ id = "track-a", name = "Track A · Lean fast", sdlcPipeline = clone_pipeline_deep(lean_stages) },
			},
		},
	}
end

local function fallback_base_pipeline(): { SdlcStage }
	return {
		{
			id = "implementation",
			name = "Implementation",
			kind = "work",
			models = {},
			instructions = M.PRESETS.implementation,
		},
		{
			id = "ci-gate",
			name = "Automated checks",
			kind = "check",
			models = {},
			commands = {},
			instructions = "",
			maxIterations = 2,
			loopTarget = "implementation",
		},
		{
			id = "code-review",
			name = "Code review",
			kind = "review",
			models = {},
			instructions = M.PRESETS.review,
			maxIterations = 2,
			loopTarget = "implementation",
		},
	}
end

function M.effective_workflows(scope: "global" | "project", project_id: string?, reactive: boolean?, base_pipeline: { SdlcStage }?): { WorkflowPreset }
	local s = if reactive == false then M.settings:peek() else M.settings:get()
	local global = if type(s) == "table" and type(s.global) == "table" then s.global else {}
	local proj = if scope == "project" and project_id and type(s) == "table" and type(s.perProject) == "table"
		then s.perProject[project_id]
		else nil

	if proj and type(proj.workflows) == "table" and #proj.workflows > 0 then
		return proj.workflows
	end
	if type(global.workflows) == "table" and #global.workflows > 0 then
		return global.workflows
	end
	local seed = if base_pipeline and #base_pipeline > 0
		then base_pipeline
		elseif proj and type(proj.sdlcPipeline) == "table" and #proj.sdlcPipeline > 0 then proj.sdlcPipeline
		elseif type(global.sdlcPipeline) == "table" and #global.sdlcPipeline > 0 then global.sdlcPipeline
		else fallback_base_pipeline()
	return M.default_workflows(seed)
end

function M.active_workflow_id(scope: "global" | "project", project_id: string?, reactive: boolean?, base_pipeline: { SdlcStage }?): string
	local s = if reactive == false then M.settings:peek() else M.settings:get()
	local global = if type(s) == "table" and type(s.global) == "table" then s.global else {}
	local proj = if scope == "project" and project_id and type(s) == "table" and type(s.perProject) == "table"
		then s.perProject[project_id]
		else nil

	local workflows = M.effective_workflows(scope, project_id, reactive, base_pipeline)
	local candidate: string? = nil
	if proj and type(proj.activeWorkflowId) == "string" and proj.activeWorkflowId ~= "" then
		candidate = proj.activeWorkflowId
	elseif type(global.activeWorkflowId) == "string" and global.activeWorkflowId ~= "" then
		candidate = global.activeWorkflowId
	end
	if candidate then
		for _, wf in workflows do
			if wf.id == candidate then
				return wf.id
			end
		end
	end
	return if #workflows > 0 then workflows[1].id else "wf-verified"
end

function M.workflow_id_for_slant(scope: "global" | "project", project_id: string?, slant_id: string?): string?
	local key = string.lower(slant_id or "")
	if string.sub(key, 1, 7) == "custom:" then
		key = string.sub(key, 8)
	end
	if key == "" or key == "general" or key == "default" then
		return M.active_workflow_id(scope, project_id, false)
	end

	local function find_in_entry(entry: any): string?
		if type(entry) ~= "table" or type(entry.slants) ~= "table" then
			return nil
		end
		for _, sl in entry.slants do
			if type(sl) == "table" then
				local id_l = if type(sl.id) == "string" then string.lower(sl.id) else ""
				local name_l = if type(sl.name) == "string" then string.lower(sl.name) else ""
				if id_l == key or name_l == key then
					if type(sl.workflowId) == "string" and sl.workflowId ~= "" then
						return sl.workflowId
					end
					return nil
				end
			end
		end
		return nil
	end

	local wf_id: string? = nil
	if scope == "project" and project_id and project_id ~= "" then
		wf_id = find_in_entry(project_model_prefs_persist:peek()[project_id])
	end
	if not wf_id then
		wf_id = find_in_entry(global_model_prefs_persist:peek())
	end
	if wf_id then
		for _, wf in M.effective_workflows(scope, project_id, false) do
			if wf.id == wf_id then
				return wf_id
			end
		end
	end
	return nil
end

return M
