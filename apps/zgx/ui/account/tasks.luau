--!strict
-- Project Task Pool, Task Manager, and Multi-Model Execution state (`src/tasks.rs`).

local M = {}

export type ModelSlot = {
	harness: string,
	model: string,
	effort: string?,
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

export type CandidateEntry = {
	id: string,
	harness: string,
	model: string,
	label: string,
	status: string?,
	attempt: any?,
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

function M.approve_proposal(project_id: string, proposal_id: string?, task_ids: { string }?, remember: boolean?): any
	return ui.call("tasks.approve_proposal", {
		projectId = project_id,
		proposalId = proposal_id,
		taskIds = task_ids,
		remember = remember,
	})
end

function M.update(project_id: string, task_id: string, patch: { [string]: any }): any
	return ui.call("tasks.update", {
		projectId = project_id,
		taskId = task_id,
		patch = patch,
	})
end

function M.cancel(project_id: string, task_id: string): any
	return ui.call("tasks.cancel", {
		projectId = project_id,
		taskId = task_id,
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

function M.select_attempt(project_id: string, task_id: string, attempt_id: string): any
	return ui.call("tasks.select_attempt", {
		projectId = project_id,
		taskId = task_id,
		attemptId = attempt_id,
	})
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

return M
