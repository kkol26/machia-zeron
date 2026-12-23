--!strict
-- Unified Post-Orchestrator SDLC Pipeline & Task Slants editor:
--   - `M.MatrixView`: Wide Stage x Slant Matrix (with optional Pipeline Lens toggle)
--     used in Global Settings -> SDLC & Models and the project Matrix dialog.
--   - `M.SidebarLensView`: Compact ~300px Project Sidebar Slant Lens with an
--     "Expand to Matrix" action.
--   - `M.Dialogs`: Cell editor, Add/Edit Stage, Add Slant, and Rules Notepad dialogs.

local ds = require("@ds")
local completion_rules = require("@ds/completion_rules")
local locale = require("@ds/locale")
local model_maker = require("@ds/model_maker")
local tasks_store = require("@account/tasks")
local boundary = require("@app/screens/shell/boundary")
local toast = require("@ds/toast")

local M = {}

export type Scope = "global" | "project"
export type SdlcStage = tasks_store.SdlcStage
export type SdlcStageKind = tasks_store.SdlcStageKind
export type SlantStageOverride = tasks_store.SlantStageOverride

export type ModelSlotConfig = {
	harness: string?,
	model: string?,
	effort: string?,
	fast: boolean?,
	options: { [string]: string }?,
}

export type SlantDef = {
	id: string,
	name: string,
	instructions: string?,
	workflowId: string?,
}

local function chat_store(): any
	return boundary.load("@app/screens/chat/store")
end

local function catalog_now(reactive: boolean?): any
	local store = chat_store()
	if store then
		local local_catalog = if reactive == false then store.local_catalog:peek() else store.local_catalog:get()
		return local_catalog or (if reactive == false then store.catalog:peek() else store.catalog:get())
	end
	return { state = "ready", harnesses = {}, models = {} }
end

local function ensure_model_catalog()
	local store = chat_store()
	if store and store.load_catalog then
		local state = catalog_now(false).state
		if state ~= "ready" and state ~= "loading" then
			pcall(store.load_catalog)
		end
	end
end

local function catalog_default_model(): string?
	local models = catalog_now().models
	if type(models) ~= "table" or #models == 0 then
		return nil
	end
	for _, m in models do
		if m.default == true and m.value then
			return m.value
		end
	end
	return models[1].value
end

local function resolve_harness(model_val: string?): string?
	if not model_val or model_val == "" then
		return nil
	end
	local cat = catalog_now(false)
	if cat and type(cat.models) == "table" then
		for _, m in cat.models do
			if m.value == model_val then
				return m.harness
			end
		end
	end
	return string.match(model_val, "^([^/]+)/")
end

local function trim(s: string?): string
	return string.match(s or "", "^%s*(.-)%s*$") or ""
end

local function slugify(name: string): string
	local base = string.gsub(string.lower(trim(name)), "[^%w]+", "-")
	base = string.gsub(base, "^-+", "")
	base = string.gsub(base, "-+$", "")
	return if base ~= "" then base else "item"
end

local function short_model_label(slot: any): string
	if type(slot) ~= "table" then
		return "Default"
	end
	local m = slot.model
	if type(m) ~= "string" or m == "" then
		if type(slot.harness) == "string" and slot.harness ~= "" then
			return slot.harness
		end
		return "Default"
	end
	local bare = string.match(m, "^[^/]+/(.+)$") or m
	return bare
end

local function full_model_label(slot: any): string
	if type(slot) ~= "table" then
		return "Default"
	end
	local m = slot.model
	if type(m) ~= "string" or m == "" then
		if type(slot.harness) == "string" and slot.harness ~= "" then
			return slot.harness
		end
		return "Default"
	end
	local cat = catalog_now()
	if cat and type(cat.models) == "table" then
		local h = slot.harness
		for _, entry in cat.models do
			if entry.value == m or (type(h) == "string" and h ~= "" and entry.value == `{h}/{m}`) then
				if type(entry.label) == "string" and entry.label ~= "" then
					return entry.label
				end
			end
		end
	end
	return short_model_label(slot)
end

local function clone_slot(cfg: any): ModelSlotConfig
	if type(cfg) ~= "table" then
		return {}
	end
	return {
		harness = cfg.harness,
		model = cfg.model,
		effort = cfg.effort,
		fast = cfg.fast,
		options = if type(cfg.options) == "table" then table.clone(cfg.options) else nil,
	}
end

local function clone_slots(list: { any }?): { ModelSlotConfig }
	local out: { ModelSlotConfig } = {}
	for _, item in (list or {}) do
		table.insert(out, clone_slot(item))
	end
	return out
end

local function clone_override(ov: any): SlantStageOverride
	if type(ov) ~= "table" then
		return { mode = "inherit" }
	end
	if ov.mode == "skip" then
		return { mode = "skip" }
	elseif ov.mode == "override" then
		return {
			mode = "override",
			models = clone_slots(ov.models),
			council = ov.council,
			quorum = ov.quorum,
			commands = if type(ov.commands) == "table" then table.clone(ov.commands) else {},
			instructions = ov.instructions,
		}
	end
	return { mode = "inherit" }
end

local function clone_stages(list: { SdlcStage }): { SdlcStage }
	local out: { SdlcStage } = {}
	for _, st in list do
		local ovs: { [string]: SlantStageOverride } = {}
		for k, v in (st.slantOverrides or {}) do
			ovs[k] = clone_override(v)
		end
		table.insert(out, {
			id = st.id,
			name = st.name,
			kind = st.kind,
			models = clone_slots(st.models),
			council = st.council == true,
			quorum = st.quorum or "unanimous",
			commands = if type(st.commands) == "table" then table.clone(st.commands) else {},
			instructions = st.instructions or "",
			onlySlants = if type(st.onlySlants) == "table" then table.clone(st.onlySlants) else {},
			slantOverrides = ovs,
			maxIterations = st.maxIterations,
			loopTarget = st.loopTarget,
			skipByDefault = st.skipByDefault,
		})
	end
	return out
end

-- ---------------------------------------------------------------------------
-- Prefs reading / writing (shared with tasks_store & engine sync)
-- ---------------------------------------------------------------------------
local project_prefs = tasks_store.project_model_prefs
local global_prefs = tasks_store.global_model_prefs

local function read_entry(scope: Scope, pid: string?, reactive: boolean): { [string]: any }
	if scope == "global" then
		local g = if reactive then global_prefs:get() else global_prefs:peek()
		return if type(g) == "table" then g else {}
	end
	if not pid or pid == "" then
		return {}
	end
	local all = if reactive then project_prefs:get() else project_prefs:peek()
	local entry = if type(all) == "table" then all[pid] else nil
	return if type(entry) == "table" then entry else {}
end

local function write_entry_key(scope: Scope, pid: string?, key: string, val: any)
	if scope == "global" then
		global_prefs:set_key(key, val)
		return
	end
	if not pid or pid == "" then
		return
	end
	local all = table.clone(project_prefs:peek())
	local entry = if type(all[pid]) == "table" then table.clone(all[pid]) else {}
	entry[key] = val
	all[pid] = entry
	project_prefs:set(all)
end

local function default_slants(): { SlantDef }
	return {
		{ id = "frontend", name = "Frontend" },
		{ id = "backend", name = "Backend" },
	}
end

function M.effective_slants(scope: Scope, pid: string?, reactive: boolean): { SlantDef }
	local entry = read_entry(scope, pid, reactive)
	if type(entry.slants) == "table" then
		local out: { SlantDef } = {}
		for _, s in entry.slants do
			if type(s) == "table" and type(s.id) == "string" and type(s.name) == "string" then
				table.insert(out, {
					id = s.id,
					name = s.name,
					instructions = s.instructions,
					workflowId = if type(s.workflowId) == "string" and s.workflowId ~= "" then s.workflowId else nil,
				})
			end
		end
		return out
	end
	if scope == "project" then
		return M.effective_slants("global", nil, reactive)
	end
	return default_slants()
end

local function seed_pipeline_from_legacy(entry: { [string]: any }): { SdlcStage }
	local stages = tasks_store.default_sdlc_pipeline()
	local impl_stage = stages[1]
	local rev_stage = stages[3]

	if type(entry.slots) == "table" and type(entry.slots.implementation) == "table" and entry.slots.implementation.model then
		impl_stage.models = { clone_slot(entry.slots.implementation) }
	end
	if type(entry.instructions) == "table" then
		if type(entry.instructions.implementation) == "string" and entry.instructions.implementation ~= "" then
			impl_stage.instructions = entry.instructions.implementation
		end
		if type(entry.instructions.review) == "string" and entry.instructions.review ~= "" then
			rev_stage.instructions = entry.instructions.review
		end
	end
	if type(entry.review_models) == "table" and #entry.review_models > 0 then
		rev_stage.models = clone_slots(entry.review_models)
		rev_stage.council = entry.review_mode == "council"
	end
	if type(entry.slants) == "table" then
		for _, sl in entry.slants do
			if type(sl) == "table" and type(sl.id) == "string" then
				local key = string.lower(sl.id)
				if sl.has_impl == false then
					impl_stage.slantOverrides[key] = { mode = "skip" }
				elseif (type(sl.model) == "table" and sl.model.model) or (type(sl.impl_instructions) == "string" and sl.impl_instructions ~= "") then
					impl_stage.slantOverrides[key] = {
						mode = "override",
						models = if type(sl.model) == "table" and sl.model.model then { clone_slot(sl.model) } else {},
						instructions = sl.impl_instructions,
					}
				end
				if (type(sl.review_models) == "table" and #sl.review_models > 0) or (type(sl.review_instructions) == "string" and sl.review_instructions ~= "") then
					rev_stage.slantOverrides[key] = {
						mode = "override",
						models = clone_slots(sl.review_models),
						council = sl.review_mode == "council",
						instructions = sl.review_instructions,
					}
				end
			end
		end
	end
	return stages
end

local function saved_pipeline(scope: Scope, pid: string?, reactive: boolean): { SdlcStage }
	local entry = read_entry(scope, pid, reactive)
	if type(entry.sdlc_pipeline) == "table" and #entry.sdlc_pipeline > 0 then
		return entry.sdlc_pipeline :: { SdlcStage }
	end
	local settings = if reactive then tasks_store.settings:get() else tasks_store.settings:peek()
	local saved = if scope == "project" and pid and settings.perProject then settings.perProject[pid] else settings.global
	if saved and type(saved.sdlcPipeline) == "table" and #saved.sdlcPipeline > 0 then
		return saved.sdlcPipeline :: { SdlcStage }
	end
	if scope == "project" then
		local g = read_entry("global", nil, reactive)
		if type(g.sdlc_pipeline) == "table" and #g.sdlc_pipeline > 0 then
			return g.sdlc_pipeline :: { SdlcStage }
		end
		if settings.global and type(settings.global.sdlcPipeline) == "table" and #settings.global.sdlcPipeline > 0 then
			return settings.global.sdlcPipeline :: { SdlcStage }
		end
	end
	return seed_pipeline_from_legacy(entry)
end

function M.effective_pipeline(scope: Scope, pid: string?, reactive: boolean): { SdlcStage }
	local stages = saved_pipeline(scope, pid, reactive)
	local implementation: SdlcStage? = nil
	local rest: { SdlcStage } = {}
	for _, stage in stages do
		if stage.id == "implementation" then
			implementation = clone_stages({ stage })[1]
		else
			table.insert(rest, stage)
		end
	end
	local required = implementation or tasks_store.default_sdlc_pipeline()[1]
	required.kind = "work"
	required.onlySlants = {}
	required.skipByDefault = false
	required.loopTarget = nil
	for slant, override in required.slantOverrides or {} do
		if override.mode == "skip" then (required.slantOverrides :: { [string]: SlantStageOverride })[slant] = nil end
	end
	table.insert(rest, 1, required)
	return rest
end

local function clone_workflow_list(list: { tasks_store.WorkflowPreset }): { tasks_store.WorkflowPreset }
	local out: { tasks_store.WorkflowPreset } = {}
	for _, wf in list do
		local tracks_copy: { tasks_store.WorkflowTrack } = {}
		for _, tr in (wf.tracks or {}) do
			table.insert(tracks_copy, {
				id = tr.id,
				name = tr.name,
				sdlcPipeline = clone_stages(tr.sdlcPipeline or {}),
			})
		end
		table.insert(out, {
			id = wf.id,
			name = wf.name,
			tracks = tracks_copy,
		})
	end
	return out
end

local active_workflow_view = ui.state("sdlc_viewing_workflow_id", {} :: { [string]: string })
local active_track_index = ui.state("sdlc_active_track_idx", {} :: { [string]: number })
local project_overrides_only = ui.state("sdlc_project_overrides_only", false)

local function viewing_workflow_and_track(
	scope: Scope,
	pid: string?,
	base_stages: { SdlcStage },
	reactive: boolean
): ({ tasks_store.WorkflowPreset }, tasks_store.WorkflowPreset, string, number)
	local prefix = if scope == "global" then "global" else "project"
	local wfs = tasks_store.effective_workflows(scope, pid, reactive, base_stages)
	local active_id = tasks_store.active_workflow_id(scope, pid, reactive, base_stages)
	local view_map = if reactive then active_workflow_view:get() else active_workflow_view:peek()
	local chosen_id = view_map[prefix] or active_id
	local chosen_wf: tasks_store.WorkflowPreset? = nil
	for _, wf in wfs do
		if wf.id == chosen_id then
			chosen_wf = wf
			break
		end
	end
	if not chosen_wf then
		chosen_wf = wfs[1]
	end
	local wf = chosen_wf :: tasks_store.WorkflowPreset
	local t_map = if reactive then active_track_index:get() else active_track_index:peek()
	local t_idx = math.clamp(t_map[prefix] or 1, 1, math.max(1, #(wf.tracks or {})))
	return wfs, wf, active_id, t_idx
end

local function mutate_pipeline(scope: Scope, pid: string?, mutator: ({ SdlcStage }) -> { SdlcStage })
	local cur = clone_stages(M.effective_pipeline(scope, pid, false))
	local wfs, viewing_wf, active_id, t_idx = viewing_workflow_and_track(scope, pid, cur, false)
	local next_wfs = clone_workflow_list(wfs)
	local target_wf: tasks_store.WorkflowPreset? = nil
	for _, wf in next_wfs do
		if wf.id == viewing_wf.id then
			target_wf = wf
			break
		end
	end
	if target_wf and target_wf.tracks[t_idx] then
		local track_stages = if target_wf.id == active_id and t_idx == 1
			then cur
			else clone_stages(target_wf.tracks[t_idx].sdlcPipeline or cur)
		if #track_stages == 0 then
			track_stages = clone_stages(cur)
		end
		local updated = mutator(track_stages)
		target_wf.tracks[t_idx].sdlcPipeline = updated
		if target_wf.id == active_id and t_idx == 1 then
			write_entry_key(scope, pid, "sdlc_pipeline", updated)
			tasks_store.sync_sdlc_pipeline_to_engine(scope, pid, updated, M.effective_slants(scope, pid, false))
		end
		tasks_store.sync_workflows_to_engine(scope, pid, next_wfs, active_id)
		return
	end
	local updated = mutator(cur)
	write_entry_key(scope, pid, "sdlc_pipeline", updated)
	tasks_store.sync_sdlc_pipeline_to_engine(scope, pid, updated, M.effective_slants(scope, pid, false))
end

local function mutate_slants(scope: Scope, pid: string?, mutator: ({ any }) -> { any })
	local entry = read_entry(scope, pid, false)
	local cur: { any } = {}
	if type(entry.slants) == "table" then
		for _, s in entry.slants do
			table.insert(cur, table.clone(s))
		end
	else
		for _, s in M.effective_slants(scope, pid, false) do
			table.insert(cur, { id = s.id, name = s.name, instructions = s.instructions, workflowId = s.workflowId })
		end
	end
	local updated = mutator(cur)
	write_entry_key(scope, pid, "slants", updated)
	tasks_store.sync_sdlc_pipeline_to_engine(scope, pid, nil, updated)
end

local function read_orchestrator_slot(scope: Scope, pid: string?, reactive: boolean): ModelSlotConfig
	local entry = read_entry(scope, pid, reactive)
	if type(entry.slots) == "table" and type(entry.slots.orchestrator) == "table" then
		return entry.slots.orchestrator
	end
	if scope == "project" then
		local g = read_entry("global", nil, reactive)
		if type(g.slots) == "table" and type(g.slots.orchestrator) == "table" then
			return g.slots.orchestrator
		end
	end
	return {}
end

local function write_orchestrator_slot(scope: Scope, pid: string?, cfg: ModelSlotConfig?)
	local entry = read_entry(scope, pid, false)
	local slots = if type(entry.slots) == "table" then table.clone(entry.slots) else {}
	slots.orchestrator = cfg
	write_entry_key(scope, pid, "slots", slots)
	pcall(function()
		require("@app/screens/shell/tasks").sync_orchestrator_model(if scope == "project" then pid else nil, cfg)
	end)
end

local function read_bool_pref(scope: Scope, pid: string?, field: string, reactive: boolean): boolean
	local entry = read_entry(scope, pid, reactive)
	if entry[field] ~= nil then
		return entry[field] == true
	end
	if scope == "project" then
		return read_entry("global", nil, reactive)[field] == true
	end
	return false
end

local function read_chat_breakdown_instructions(scope: Scope, pid: string?, reactive: boolean): string
	local entry = read_entry(scope, pid, reactive)
	if type(entry.instructions) == "table" and type(entry.instructions.chat_breakdown) == "string" and entry.instructions.chat_breakdown ~= "" then
		return entry.instructions.chat_breakdown
	end
	if scope == "project" then
		return read_chat_breakdown_instructions("global", nil, reactive)
	end
	return tasks_store.PRESETS.chat_breakdown
end

local function read_orchestrator_instructions(scope: Scope, pid: string?, reactive: boolean): string
	local entry = read_entry(scope, pid, reactive)
	if type(entry.instructions) == "table" and type(entry.instructions.orchestrator) == "string" and entry.instructions.orchestrator ~= "" then
		return entry.instructions.orchestrator
	end
	if scope == "project" then
		return read_orchestrator_instructions("global", nil, reactive)
	end
	return tasks_store.PRESETS.orchestrator
end

function M.promote_project_to_global(pid: string, rules_project_id: string)
	local stages = clone_stages(M.effective_pipeline("project", pid, false))
	local slants = M.effective_slants("project", pid, false)
	local orch = read_orchestrator_slot("project", pid, false)
	local auto_q = read_bool_pref("project", pid, "queue_without_approval", false)
	local cb_instr = read_chat_breakdown_instructions("project", pid, false)
	local orch_instr = read_orchestrator_instructions("project", pid, false)

	local g = table.clone(global_prefs:peek())
	g.sdlc_pipeline = stages
	g.slants = slants
	g.queue_without_approval = auto_q
	g.slots = table.clone(g.slots or {})
	g.slots.orchestrator = clone_slot(orch)
	g.instructions = table.clone(g.instructions or {})
	g.instructions.chat_breakdown = cb_instr
	g.instructions.orchestrator = orch_instr
	global_prefs:set(g)

	local wfs = tasks_store.effective_workflows("project", pid, false, stages)
	local active_id = tasks_store.active_workflow_id("project", pid, false, stages)
	tasks_store.sync_workflows_to_engine("global", nil, clone_workflow_list(wfs), active_id)
	tasks_store.sync_sdlc_pipeline_to_engine("global", nil, stages, slants)
	tasks_store.sync_instructions_to_engine("global", nil, { chat_breakdown = cb_instr, orchestrator = orch_instr })
	local ok_rules, rules_prom = pcall(tasks_store.copy_completion_rules_to_global, rules_project_id)
	if ok_rules and type(rules_prom) == "table" and rules_prom.after then
		rules_prom:after(function()
			toast.show { title = locale.s("shell.workspace.saved_as_global_default"), tone = "success" }
		end, function(err)
			toast.show { title = "Could not copy completion rules", body = tostring(err), tone = "danger" }
		end)
	else
		toast.show { title = locale.s("shell.workspace.saved_as_global_default"), tone = "success" }
	end
end

-- ---------------------------------------------------------------------------
-- Shared UI state for Matrix view mode, Slant Lens, and Dialogs
-- ---------------------------------------------------------------------------
local matrix_mode = ui.persist("sdlc_settings_view_mode", "lens" :: "matrix" | "lens")
local active_lens = ui.state("sdlc_active_lens", "base" :: string)

-- Cell editor dialog state
local cell_open = ui.state("sdlc_cell_dialog_open", false)
local cell_epoch = ui.state("sdlc_cell_dialog_epoch", 0)
local cell_scope = ui.state("sdlc_cell_dialog_scope", "global" :: Scope)
local cell_pid = ui.state("sdlc_cell_dialog_pid", nil :: string?)
local cell_stage_id = ui.state("sdlc_cell_dialog_stage_id", "")
local cell_stage_name = ui.state("sdlc_cell_dialog_stage_name", "")
local cell_stage_kind = ui.state("sdlc_cell_dialog_stage_kind", "work" :: SdlcStageKind)
local cell_slant_id = ui.state("sdlc_cell_dialog_slant_id", nil :: string?)
local cell_slant_name = ui.state("sdlc_cell_dialog_slant_name", nil :: string?)
local cell_mode = ui.state("sdlc_cell_dialog_mode", "override" :: "override" | "skip")
local cell_models = ui.state("sdlc_cell_dialog_models", {} :: { ModelSlotConfig })
local cell_council = ui.state("sdlc_cell_dialog_council", false)
local cell_quorum = ui.state("sdlc_cell_dialog_quorum", "unanimous")
local cell_commands = ui.state("sdlc_cell_dialog_commands", "")
local cell_instructions = ui.state("sdlc_cell_dialog_instructions", "")
local cell_quick_edit = ui.state("sdlc_cell_dialog_quick_edit", false)

-- Add / Edit Stage dialog state
local stage_open = ui.state("sdlc_stage_dialog_open", false)
local stage_scope = ui.state("sdlc_stage_dialog_scope", "global" :: Scope)
local stage_pid = ui.state("sdlc_stage_dialog_pid", nil :: string?)
local stage_edit_id = ui.state("sdlc_stage_dialog_edit_id", nil :: string?)
local stage_insert_at = ui.state("sdlc_stage_dialog_insert_at", nil :: number?)
local stage_name = ui.state("sdlc_stage_dialog_name", "")
local stage_only_slants = ui.state("sdlc_stage_dialog_only_slants", {} :: { string })
local stage_instructions = ui.state("sdlc_stage_dialog_instructions", "")

-- Add Slant dialog state
local slant_open = ui.state("sdlc_slant_dialog_open", false)
local slant_scope = ui.state("sdlc_slant_dialog_scope", "global" :: Scope)
local slant_pid = ui.state("sdlc_slant_dialog_pid", nil :: string?)
local slant_name = ui.state("sdlc_slant_dialog_name", "")
local slant_instructions = ui.state("sdlc_slant_dialog_instructions", "")

-- Rules / Instructions Notepad dialog state
local rule_open = ui.state("sdlc_rule_dialog_open", false)
local rule_scope = ui.state("sdlc_rule_dialog_scope", "global" :: Scope)
local rule_pid = ui.state("sdlc_rule_dialog_pid", nil :: string?)
local rule_kind = ui.state("sdlc_rule_dialog_kind", "orchestrator" :: "chat_breakdown" | "orchestrator")
local rule_text = ui.state("sdlc_rule_dialog_text", "")
local lens_selected_stage = ui.state("sdlc_lens_selected_stage", "implementation" :: string)
local lens_extra_popup_key = ui.state("sdlc_lens_extra_popup_key", nil :: string?)
local LENS_INLINE_MODEL_LIMIT = 2

local LensExtraModelsPopover = ui.component(function(props: {
	button_id: string,
	panel_id: string,
	expand_key: string,
	extra_count: number,
	rows: () -> { Node },
}): Node
	local open = ui.use_state(lens_extra_popup_key:peek() == props.expand_key)
	ui.effect(function()
		if open:get() then
			lens_extra_popup_key:set(props.expand_key)
		elseif lens_extra_popup_key:peek() == props.expand_key then
			lens_extra_popup_key:set(nil)
		end
	end)

	local trigger = ds.Button {
		id = props.button_id,
		tone = "secondary",
		size = "xs",
		on_click = function()
			open:set(not open:peek())
		end,
		ui.text { `+{props.extra_count} more`, text_size = "$font.size.xs", wrap = false },
	}

	return ui.popover(ds.Menu.panel {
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
					ds.IconButton {
						icon = "close-thin",
						label = "Close",
						size = "sm",
						tone = "quiet",
						on_click = function()
							open:set(false)
						end,
					},
				},
				ds.Menu.Rule(),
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

local function find_stage(list: { SdlcStage }, id: string): SdlcStage?
	for _, s in list do
		if s.id == id then
			return s
		end
	end
	return nil
end

local function is_scoped_to(stage: SdlcStage, slant_id: string): boolean
	local list = stage.onlySlants
	if type(list) ~= "table" or #list == 0 then
		return true
	end
	local lower = string.lower(slant_id)
	for _, s in list do
		if string.lower(s) == lower then
			return true
		end
	end
	return false
end

local function edit_stage_config(
	scope: Scope,
	pid: string?,
	stage_id: string,
	slant_id: string?,
	edit: (SdlcStage | SlantStageOverride, SdlcStage) -> ()
)
	mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
		local stage = find_stage(list, stage_id)
		if stage then
			if slant_id then
				local key = string.lower(slant_id)
				local overrides = stage.slantOverrides or {}
				local override = overrides[key]
				if is_scoped_to(stage, slant_id) and (not override or override.mode ~= "skip") then
					local config: SlantStageOverride = if override and override.mode == "override"
						then override
						else { mode = "override" }
					edit(config, stage)
					overrides[key] = config
					stage.slantOverrides = overrides
				end
			else
				edit(stage, stage)
			end
		end
		return list
	end)
end

local function open_cell_dialog(scope: Scope, pid: string?, stage: SdlcStage, slant: SlantDef?, quick_edit: boolean?)
	ensure_model_catalog()
	stage = find_stage(M.effective_pipeline(scope, pid, false), stage.id) or stage
	cell_scope:set(scope)
	cell_pid:set(pid)
	cell_stage_id:set(stage.id)
	cell_stage_name:set(stage.name)
	cell_stage_kind:set(stage.kind)
	cell_quick_edit:set(quick_edit == true)
	cell_slant_id:set(if slant then slant.id else nil)
	cell_slant_name:set(if slant then slant.name else nil)

	local ov = if slant and stage.slantOverrides then stage.slantOverrides[string.lower(slant.id)] else nil
	local override = if ov and ov.mode == "override" then ov else nil
	local models = clone_slots(if override and override.models and #override.models > 0 then override.models else stage.models)
	local skipped = if slant
		then not is_scoped_to(stage, slant.id) or (ov and ov.mode == "skip") or (stage.skipByDefault and not override)
		else stage.skipByDefault == true
	cell_mode:set(if skipped and not quick_edit then "skip" else "override")
	cell_models:set(if #models > 0 then models else { {} })
	cell_council:set(if override and override.council ~= nil then override.council == true else stage.council == true or #models > 1)
	cell_quorum:set((override and override.quorum) or stage.quorum or "unanimous")
	cell_commands:set(table.concat(if override and override.commands and #override.commands > 0 then override.commands else stage.commands or {}, "\n"))
	cell_instructions:set((override and override.instructions) or stage.instructions or "")

	cell_epoch:set(cell_epoch:peek() + 1)
	cell_open:set(true)
end

local function parse_commands_text(raw: string): { string }
	local out: { string } = {}
	for line in string.gmatch(raw or "", "[^\r\n]+") do
		local t = trim(line)
		if t ~= "" then
			table.insert(out, t)
		end
	end
	return out
end

local function cell_model_assignments(list: { ModelSlotConfig }, _council: boolean): { ModelSlotConfig }?
	local out: { ModelSlotConfig } = {}
	local multiple = #list > 1
	for i, draft in list do
		local slot = clone_slot(draft)
		if type(slot.model) ~= "string" or slot.model == "" then
			if not multiple then
				continue
			end
			-- The first row displays the default until a model is explicitly chosen.
			-- Keep that model when the user adds other members.
			local default = if i == 1 then catalog_default_model() else nil
			if not default then
				return nil
			end
			slot.model = default
			slot.harness = resolve_harness(default)
		end
		table.insert(out, slot)
	end
	return out
end

local function save_cell_dialog()
	local scope = cell_scope:peek()
	local pid = cell_pid:peek()
	local sid = cell_stage_id:peek()
	local slant_id = cell_slant_id:peek()
	if cell_quick_edit:peek() then
		local instructions = trim(cell_instructions:peek())
		local commands = parse_commands_text(cell_commands:peek())
		edit_stage_config(scope, pid, sid, slant_id, function(config)
			config.instructions = if slant_id and instructions == "" then nil else instructions
			if cell_stage_kind:peek() == "check" then config.commands = commands end
		end)
		cell_open:set(false)
		return
	end
	local mode = cell_mode:peek()
	local council = cell_council:peek()
	local models = if mode == "skip" then {} else cell_model_assignments(cell_models:peek(), council)
	if not models then
		return
	end

	mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
		for _, st in list do
			if st.id == sid then
				if slant_id and slant_id ~= "" then
					local key = string.lower(slant_id)
					-- Include this slant when enabling a stage that was scoped to other slants.
					if mode ~= "skip" and st.onlySlants and #st.onlySlants > 0 and not is_scoped_to(st, slant_id) then
						table.insert(st.onlySlants, key)
					end
					st.slantOverrides = st.slantOverrides or {}
					if mode == "skip" then
						st.slantOverrides[key] = { mode = "skip" }
					else
						local prior = clone_override(st.slantOverrides[key])
						st.slantOverrides[key] = {
							mode = "override",
							models = models,
							council = council,
							quorum = cell_quorum:peek(),
							commands = prior.commands,
							instructions = prior.instructions,
						}
					end
				else
					st.skipByDefault = mode == "skip"
					if mode ~= "skip" then
						st.models = models
						st.council = council
						st.quorum = cell_quorum:peek()
					end
				end
			end
		end
		return list
	end)
	cell_open:set(false)
end

local function open_add_stage_dialog(scope: Scope, pid: string?, insert_at: number?, scoped_slant: string?)
	stage_scope:set(scope)
	stage_pid:set(pid)
	stage_edit_id:set(nil)
	stage_insert_at:set(insert_at)
	stage_name:set("")
	stage_only_slants:set(if scoped_slant and scoped_slant ~= "" and scoped_slant ~= "base" then { string.lower(scoped_slant) } else {})
	stage_instructions:set("")
	stage_open:set(true)
end

local function open_edit_stage_dialog(scope: Scope, pid: string?, stage: SdlcStage)
	stage_scope:set(scope)
	stage_pid:set(pid)
	stage_edit_id:set(stage.id)
	stage_insert_at:set(nil)
	stage_name:set(stage.name)
	stage_instructions:set(stage.instructions or "")
	stage_open:set(true)
end

local function add_preset_stage(preset: { id: string, name: string, kind: SdlcStageKind, instructions: string })
	local scope = stage_scope:peek()
	local pid = stage_pid:peek()
	local insert_at = stage_insert_at:peek()
	local only = table.clone(stage_only_slants:peek())
	mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
		local id = preset.id
		local n = 2
		while find_stage(list, id) do
			id = `{preset.id}-{n}`
			n += 1
		end
		local new_stage: SdlcStage = {
			id = id,
			name = preset.name,
			kind = preset.kind,
			models = {},
			council = false,
			quorum = "unanimous",
			commands = {},
			instructions = preset.instructions,
			onlySlants = only,
			slantOverrides = {},
			maxIterations = if preset.kind == "check" then 2 elseif preset.kind == "review" then 3 else nil,
		}
		if insert_at and insert_at >= 1 and insert_at <= #list + 1 then
			table.insert(list, insert_at, new_stage)
		else
			table.insert(list, new_stage)
		end
		return list
	end)
	stage_open:set(false)
end

local function remove_stage(scope: Scope, pid: string?, stage_id: string)
	if stage_id == "implementation" then return end
	local next_selected: string? = nil
	mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
		if #list <= 1 then
			return list
		end
		local out: { SdlcStage } = {}
		for _, st in list do
			if st.id ~= stage_id then
				table.insert(out, st)
			end
		end
		next_selected = if #out > 0 then out[1].id else nil
		return out
	end)
	if lens_selected_stage:peek() == stage_id and next_selected then
		lens_selected_stage:set(next_selected)
	end
end

local function save_stage_dialog()
	local name = trim(stage_name:peek())
	if name == "" then
		return
	end
	local scope = stage_scope:peek()
	local pid = stage_pid:peek()
	local edit_id = stage_edit_id:peek()
	local insert_at = stage_insert_at:peek()
	local only = table.clone(stage_only_slants:peek())
	local instr = trim(stage_instructions:peek())

	mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
		if edit_id then
			for _, st in list do
				if st.id == edit_id then
					st.name = name
					st.instructions = instr
				end
			end
			return list
		end
		local base_id = slugify(name)
		local id = base_id
		local n = 2
		while find_stage(list, id) do
			id = `{base_id}-{n}`
			n += 1
		end
		local new_stage: SdlcStage = {
			id = id,
			name = name,
			kind = "work",
			models = {},
			council = false,
			quorum = "unanimous",
			commands = {},
			instructions = instr,
			onlySlants = only,
			slantOverrides = {},
		}
		if insert_at and insert_at >= 1 and insert_at <= #list + 1 then
			table.insert(list, insert_at, new_stage)
		else
			table.insert(list, new_stage)
		end
		return list
	end)
	stage_open:set(false)
end

local function remove_stage(scope: Scope, pid: string?, stage_id: string)
	if stage_id == "implementation" then return end
	local next_selected: string? = nil
	mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
		if #list <= 1 then
			return list
		end
		local out: { SdlcStage } = {}
		for _, st in list do
			if st.id ~= stage_id then
				table.insert(out, st)
			end
		end
		next_selected = if #out > 0 then out[1].id else nil
		return out
	end)
	if lens_selected_stage:peek() == stage_id and next_selected then
		lens_selected_stage:set(next_selected)
	end
end

local function delete_stage_dialog()
	local edit_id = stage_edit_id:peek()
	if not edit_id or edit_id == "implementation" then
		return
	end
	local scope = stage_scope:peek()
	local pid = stage_pid:peek()
	mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
		if #list <= 1 then
			return list
		end
		local out: { SdlcStage } = {}
		for _, st in list do
			if st.id ~= edit_id then
				table.insert(out, st)
			end
		end
		return out
	end)
	stage_open:set(false)
end

local function remove_stage(scope: Scope, pid: string?, stage_id: string)
	if stage_id == "implementation" then return end
	local next_selected: string? = nil
	mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
		if #list <= 1 then
			return list
		end
		local out: { SdlcStage } = {}
		for _, st in list do
			if st.id ~= stage_id then
				if st.loopTarget == stage_id then
					st.loopTarget = nil
					st.maxIterations = 0
				end
				table.insert(out, st)
			end
		end
		next_selected = if #out > 0 then out[1].id else nil
		return out
	end)
	if lens_selected_stage:peek() == stage_id and next_selected then
		lens_selected_stage:set(next_selected)
	end
end

local function move_stage(scope: Scope, pid: string?, source: string, target: string)
	if source == "implementation" or target == "implementation" then return end
	mutate_pipeline(scope, pid, function(list)
		local from, to
		for i, stage in list do
			if stage.id == source then from = i end
			if stage.id == target then to = i end
		end
		if from and to and from ~= to then
			local stage = table.remove(list, from)
			if stage then table.insert(list, to, stage) end
		end
		return list
	end)
end

local note_open = ui.state("sdlc_slant_note_open", false)
local note_title = ui.state("sdlc_slant_note_title", "")
local note_text = ui.state("sdlc_slant_note_text", "")
local note_save: ((string) -> ())? = nil

local function open_slant_note(scope: Scope, pid: string?, slant: SlantDef)
	for _, latest in M.effective_slants(scope, pid, false) do
		if latest.id == slant.id then slant = latest break end
	end
	note_title:set(`{slant.name} slant instructions`)
	note_text:set(slant.instructions or "")
	note_save = function(value)
		mutate_slants(scope, pid, function(list)
			for _, item in list do
				if item.id == slant.id then item.instructions = trim(value) end
			end
			return list
		end)
	end
	note_open:set(true)
end

local function open_add_slant_dialog(scope: Scope, pid: string?)
	slant_scope:set(scope)
	slant_pid:set(pid)
	slant_name:set("")
	slant_instructions:set("")
	slant_open:set(true)
end

local function save_slant_dialog()
	local name = trim(slant_name:peek())
	if name == "" then
		return
	end
	local instructions = trim(slant_instructions:peek())
	local scope = slant_scope:peek()
	local pid = slant_pid:peek()
	local added_id = ""
	mutate_slants(scope, pid, function(list: { any }): { any }
		local base = slugify(name)
		local id = base
		local n = 2
		local function exists(candidate: string): boolean
			for _, s in list do
				if s.id == candidate then
					return true
				end
			end
			return false
		end
		while exists(id) do
			id = `{base}-{n}`
			n += 1
		end
		added_id = id
		table.insert(list, { id = id, name = name, instructions = if instructions ~= "" then instructions else nil })
		return list
	end)
	if added_id ~= "" then
		active_lens:set(added_id)
	end
	slant_open:set(false)
end

local function remove_slant(scope: Scope, pid: string?, slant_id: string)
	mutate_slants(scope, pid, function(list: { any }): { any }
		local out: { any } = {}
		for _, s in list do
			if s.id ~= slant_id then
				table.insert(out, s)
			end
		end
		return out
	end)
	if active_lens:peek() == slant_id then
		active_lens:set("base")
	end
end

local function open_instructions_dialog(scope: Scope, pid: string?, kind: "chat_breakdown" | "orchestrator")
	rule_scope:set(scope)
	rule_pid:set(pid)
	rule_kind:set(kind)
	rule_text:set(if kind == "chat_breakdown" then read_chat_breakdown_instructions(scope, pid, false) else read_orchestrator_instructions(scope, pid, false))
	rule_open:set(true)
end

local function save_instructions_dialog()
	local scope, pid, kind = rule_scope:peek(), rule_pid:peek(), rule_kind:peek()
	local val = trim(rule_text:peek())
	if val == "" then
		val = if kind == "chat_breakdown" then tasks_store.PRESETS.chat_breakdown else tasks_store.PRESETS.orchestrator
	end
	local entry = read_entry(scope, pid, false)
	local instructions = if type(entry.instructions) == "table" then table.clone(entry.instructions) else {}
	instructions[kind] = val
	write_entry_key(scope, pid, "instructions", instructions)
	if kind == "chat_breakdown" then
		tasks_store.sync_instructions_to_engine(scope, pid, { chat_breakdown = val })
	else
		tasks_store.sync_instructions_to_engine(scope, pid, { orchestrator = val })
	end
	rule_open:set(false)
end

-- ---------------------------------------------------------------------------
-- Reusable ModelPicker wrapper & cell label formatting
-- ---------------------------------------------------------------------------
local SlotPicker = ui.component(function(props: {
	row_id: string,
	initial: ModelSlotConfig?,
	label: string?,
	unset_label: string?,
	tone: ("filled" | "ghost" | "chip")?,
	w_full: boolean?,
	on_change: (ModelSlotConfig) -> (),
	on_remove: (() -> ())?,
}): Node
	local init = props.initial or {}
	local model_s = ui.use_state(init.model)
	local effort_s = ui.use_state(init.effort)
	local fast_s = ui.use_state(init.fast == true)
	local opts_s = ui.use_state(init.options or {} :: { [string]: string })
	local mounted = false

	ui.effect(function()
		local m = model_s:get()
		local e = effort_s:get()
		local f = fast_s:get()
		local o = opts_s:get()
		if not mounted then
			mounted = true
			return
		end
		props.on_change({
			harness = resolve_harness(m),
			model = m,
			effort = e,
			fast = f,
			options = o,
		})
	end)

	local is_chip = props.tone == "chip" or props.tone == "ghost"
	return ui.row {
		id = props.row_id,
		w_full = if props.w_full ~= nil then props.w_full else not is_chip,
		shrink = if is_chip and not props.w_full then 0 else nil,
		justify = if props.w_full then "between" else nil,
		gap = if is_chip then ui.raw(2, "tight chip remove gap") else "$space.1",
		items = "center",
		ui.div {
			grow = if is_chip then nil else 1,
			min_w = if is_chip then nil else 0,
			shrink = if is_chip then 0 else nil,
			ds.ModelPicker {
				label = props.label,
				tone = props.tone,
				browse_all = true,
				always_expanded = true,
				model = model_s,
				effort = effort_s,
				fast = fast_s,
				options = opts_s,
				harnesses = function(): { any }
					return catalog_now().harnesses or {}
				end,
				models = function(): { any }
					return catalog_now().models or {}
				end,
				loading = function(): boolean
					return catalog_now().state ~= "ready"
				end,
				default_model = if props.unset_label then nil else catalog_default_model,
				model_label = function(): string?
					if model_s:get() ~= nil then
						return nil
					end
					return props.unset_label or catalog_default_model() or "Default"
				end,
				placement = { side = "bottom", align = "start", offset = 6 },
			},
		},
		if props.on_remove
			then ds.IconButton {
				icon = if is_chip then "close-thin" else "trash-bin-minimalistic",
				label = ui.t("common.delete"),
				size = "sm",
				tone = if is_chip then "quiet" else "danger",
				on_click = props.on_remove,
			}
			else nil,
	}
end)

local function stage_models(stage: SdlcStage, override: SlantStageOverride?): { ModelSlotConfig }
	if override and override.mode == "override" and override.models and #override.models > 0 then
		return override.models
	end
	return stage.models or {}
end

local function model_mark_name(slot: any): string?
	if type(slot) ~= "table" then
		return nil
	end
	local m = slot.model
	local h = slot.harness
	local provider: string? = nil
	local cat = catalog_now(false)
	if cat and type(cat.models) == "table" and type(m) == "string" and m ~= "" then
		for _, entry in cat.models do
			if entry.value == m or (type(h) == "string" and h ~= "" and entry.value == `{h}/{m}`) then
				if not h or h == "" then
					h = entry.harness
				end
				if type(entry.provider) == "table" then
					provider = entry.provider.id
				end
				break
			end
		end
	end
	local mark = model_maker(h, m, provider, true)
	if mark then
		return mark
	end
	if type(h) == "string" and h ~= "" and cat and type(cat.harnesses) == "table" then
		for _, harness in cat.harnesses do
			if harness.id == h and harness.mark then
				return harness.mark
			end
		end
	end
	return nil
end

local function stage_model_labels(stage: SdlcStage, override: SlantStageOverride?): { string }
	local out: { string } = {}
	for _, m in stage_models(stage, override) do
		table.insert(out, full_model_label(m))
	end
	return out
end

local function stage_loop_iters(stage: SdlcStage): number?
	if stage.maxIterations ~= nil then
		return if stage.maxIterations > 0 then stage.maxIterations else nil
	end
	if stage.kind == "check" then
		return 2
	elseif stage.kind == "review" then
		return 3
	elseif stage.loopTarget then
		return 1
	end
	return nil
end

local function format_stage_summary(stage: SdlcStage, override: SlantStageOverride?): string
	local models = if override and override.mode == "override" and override.models and #override.models > 0
		then override.models
		else stage.models
	local cmds = if override and override.mode == "override" and override.commands and #override.commands > 0
		then override.commands
		else (stage.commands or {})
	if stage.kind == "check" then
		if #cmds > 0 then
			local first = cmds[1]
			return if #cmds > 1 then `{first} (+{#cmds - 1})` else first
		end
		return "Project CI"
	end
	if #models == 0 then
		return if stage.kind == "review" then "Off" else "Default"
	end
	local names: { string } = {}
	for _, m in models do
		table.insert(names, full_model_label(m))
	end
	return table.concat(names, " · ")
end

local function count_slant_diffs(stages: { SdlcStage }, slant_id: string): number
	local key = string.lower(slant_id)
	local n = 0
	for _, st in stages do
		if st.onlySlants and #st.onlySlants > 0 and is_scoped_to(st, key) then
			n += 1
		elseif st.slantOverrides and st.slantOverrides[key] and st.slantOverrides[key].mode ~= "inherit" then
			n += 1
		end
	end
	return n
end

-- ---------------------------------------------------------------------------
-- Intake Strip: Chat Breakdown (no fixed model) + Task Orchestrator (fixed)
-- ---------------------------------------------------------------------------
local function IntakeStrip(scope: Scope, pid: string?, compact: boolean): Node
	local prefix = if scope == "global" then "global" else "project"
	local initial = read_orchestrator_slot(scope, pid, false)
	local picker = SlotPicker {
		row_id = `{prefix}-model-slot-orchestrator`,
		initial = initial,
		on_change = function(cfg: ModelSlotConfig)
			write_orchestrator_slot(scope, pid, cfg)
		end,
	}
	local cb_btn = ds.IconButton {
		id = `{prefix}-instructions-chat-breakdown`,
		icon = "document",
		label = "Chat Breakdown instructions",
		tooltip = "Edit Chat Breakdown instructions",
		size = "sm",
		tone = "quiet",
		on_click = function()
			open_instructions_dialog(scope, pid, "chat_breakdown")
		end,
	}
	local instr_btn = ds.IconButton {
		id = `{prefix}-instructions-orchestrator`,
		icon = "document",
		label = "Task Orchestrator instructions",
		tooltip = "Edit Task Orchestrator instructions",
		size = "sm",
		tone = "quiet",
		on_click = function()
			open_instructions_dialog(scope, pid, "orchestrator")
		end,
	}
	if compact then
		return ui.column {
			id = `{prefix}-sdlc-intake-strip`,
			w_full = true,
			gap = "$space.2",
			ds.Settings.Group {
				ui.column {
					w_full = true,
					p = "$space.2",
					gap = "$space.1",
					ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						gap = "$space.1",
						ui.row {
							items = "center",
							gap = "$space.1",
							min_w = 0,
							ui.text { "Chat Breakdown", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.primary", truncate = true },
						},
						cb_btn,
					},
					ui.text { "Top-level task-splitting instructions for all chats.", text_size = "$font.size.xs", color = "$text.tertiary", wrap = true },
				},
				ds.Settings.Rule(),
				ui.column {
					id = `{prefix}-sdlc-orchestrator-card`,
					w_full = true,
					p = "$space.2",
					gap = "$space.1",
					ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						gap = "$space.1",
						ui.row {
							items = "center",
							gap = "$space.1",
							min_w = 0,
							ui.text { "Task Orchestrator", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.primary", truncate = true },
						},
						instr_btn,
					},
					picker,
				},
			},
		}
	end
	return ui.row {
		id = `{prefix}-sdlc-intake-strip`,
		w_full = true,
		items = "stretch",
		gap = "$space.3",
		ui.div {
			id = `{prefix}-sdlc-chat-breakdown-card`,
			grow = 1,
			basis = 0,
			min_w = 0,
			ds.Settings.Group {
				h_full = true,
				ui.row {
					w_full = true,
					grow = 1,
					px = "$space.4",
					py = "$space.3",
					items = "center",
					justify = "between",
					gap = "$space.3",
					ui.column {
						grow = 1,
						min_w = 0,
						gap = "$space.1",
						ui.row {
							items = "center",
							gap = "$space.2",
							wrap = true,
							ui.text { "Chat Breakdown", text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
						},
						ui.text { "Top-level instructions guiding every chat on splitting work into tasks.", text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
					},
					cb_btn,
				},
			},
		},
		ui.div {
			id = `{prefix}-sdlc-orchestrator-card`,
			grow = 1,
			basis = 0,
			min_w = 0,
			ds.Settings.Group {
				h_full = true,
				ui.column {
					w_full = true,
					grow = 1,
					px = "$space.4",
					py = "$space.3",
					justify = "between",
					gap = "$space.2",
					ui.row {
						w_full = true,
						items = "start",
						justify = "between",
						gap = "$space.3",
						ui.column {
							grow = 1,
							min_w = 0,
							gap = "$space.1",
							ui.row {
								items = "center",
								gap = "$space.2",
								wrap = true,
								ui.text { "Task Orchestrator", text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
							},
							ui.text { "Routes & arranges tasks produced in chats (non-conversational).", text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
						},
						instr_btn,
					},
					picker,
				},
			},
		},
	}
end

-- ---------------------------------------------------------------------------
-- Canvas Helpers: Stage Flow Lines & Curved Half-Circle Loop Connectors
-- ---------------------------------------------------------------------------
type LoopEdge = {
	from_idx: number,
	to_idx: number,
	iters: number,
	color: string,
}

local function compute_loop_edges(stages: { SdlcStage }): { LoopEdge }
	local edges: { LoopEdge } = {}
	for i, st in stages do
		local iters = stage_loop_iters(st)
		if iters and i > 1 then
			local target: number? = nil
			for j = i - 1, 1, -1 do
				if if st.loopTarget then stages[j].id == st.loopTarget else stages[j].kind == "work" then
					target = j
					break
				end
			end
			if target then
				table.insert(edges, {
					from_idx = i,
					to_idx = target,
					iters = iters,
					color = if st.kind == "check" then "$warning" else "$accent",
				})
			end
		end
	end
	return edges
end

local function draw_loop_arcs(c: any, w: number, _h: number, edges: { LoopEdge }, centers: { number }, compact: boolean?)
	local count = #edges
	if count == 0 then
		return
	end
	local x_right = w - 4
	local lane_span = if compact then w - 14 else math.max(18, w - 18)
	for idx, edge in edges do
		local y_from = centers[edge.from_idx]
		local y_to = centers[edge.to_idx]
		if y_from and y_to and y_from > y_to then
			-- Offset arrival slightly when multiple loops hit the same target stage.
			local y_target = y_to + (idx - (count + 1) / 2) * 8
			local lane_t = if compact then (idx + count) / (2 * count) else idx / (count + 0.5)
			local x_ctrl = x_right - lane_span * lane_t
			local p = ui.path():move(x_right, y_from)
			local segs = 24
			for s = 1, segs do
				local t = s / segs
				local mt = 1 - t
				-- Cubic Bezier from (x_right, y_from) with ctrl (x_ctrl, y_from) and (x_ctrl, y_target) to (x_right - 5, y_target)
				local bx = (mt * mt * mt) * x_right + 3 * (mt * mt * t) * x_ctrl + 3 * (mt * t * t) * x_ctrl + (t * t * t) * (x_right - 5)
				local by = (mt * mt * mt) * y_from + 3 * (mt * mt * t) * y_from + 3 * (mt * t * t) * y_target + (t * t * t) * y_target
				p:line(bx, by)
			end
			c:stroke(p, edge.color, 1.5, { join = "round", cap = "round" })

			-- Arrowhead pointing right into the target stage
			local arrow = ui.path()
				:move(x_right, y_target)
				:line(x_right - 6, y_target - 3.5)
				:line(x_right - 6, y_target + 3.5)
				:close()
			c:fill(arrow, edge.color)

		end
	end
end

local function StageFlowConnector(): Node
	return ui.canvas {
		w_full = true,
		h = 12,
		pointer_events = "none",
		draw = function(c, w, h)
			local cx = math.min(24, w / 2)
			c:rect(cx - 0.75, 0, 1.5, math.max(1, h - 4), "$border.strong")
			local arrow = ui.path()
				:move(cx, h)
				:line(cx - 3.5, h - 5)
				:line(cx + 3.5, h - 5)
				:close()
			c:fill(arrow, "$text.tertiary")
		end,
	}
end

local MATRIX_ROW_HEIGHT = 44
local MATRIX_MODEL_LINE_HEIGHT = 16
local MATRIX_LOOP_WIDTH = 87
local MATRIX_LOOP_COLUMN_WIDTH = 72
local MATRIX_LOOP_HANDLE_WIDTH = 20
type LoopPreview = { source: number, x: number, y: number, snapped: boolean }

local loop_open = ui.state("sdlc_loop_open", false)
local loop_title = ui.state("sdlc_loop_title", "")
local loop_count = ui.state("sdlc_loop_count", "")
local save_loop: ((number) -> ())? = nil

local function open_loop_dialog(scope: Scope, pid: string?, source: SdlcStage, target: SdlcStage, count: number)
	loop_title:set(`Loop from {source.name} to {target.name}`)
	loop_count:set(tostring(count))
	save_loop = function(value)
		mutate_pipeline(scope, pid, function(list)
			local stage = find_stage(list, source.id)
			if stage then
				stage.loopTarget = if value > 0 then target.id else nil
				stage.maxIterations = value
			end
			return list
		end)
	end
	loop_open:set(true)
end

local function MatrixStageRows(props: {
	prefix: string, stages: { SdlcStage }, row_nodes: { Node }, centers: { number },
	loop_x: number, loop_preview: State<LoopPreview?>,
	is_loop_drag: (any) -> boolean,
	on_edit_loop: (SdlcStage, SdlcStage, number) -> (),
}): Node
	local edges = compute_loop_edges(props.stages)
	local centers = props.centers
	local badges: { Node } = {}
	for i, edge in edges do
		local source, target = props.stages[edge.from_idx], props.stages[edge.to_idx]
		local y_target = centers[edge.to_idx] + (i - (#edges + 1) / 2) * 8
		local x = math.max(14, MATRIX_LOOP_WIDTH - 6 - 0.75 * (MATRIX_LOOP_WIDTH - 18) * i / (#edges + 0.5))
		table.insert(badges, ui.button {
			id = `{props.prefix}-matrix-loop-count-{source.id}`,
			absolute = true,
			left = math.floor(x - 14),
			top = math.floor((centers[edge.from_idx] + y_target) / 2 - 9),
			w = 28, h = 18,
			items = "center", justify = "center",
			rounded = "$radius.full", bg = "$surface.raised",
			border = 1, border_color = edge.color,
			cursor = "pointer",
			label = `Edit loop from {source.name} to {target.name}`,
			on_click = function() props.on_edit_loop(source, target, edge.iters) end,
			ui.text { `↻{edge.iters}`, text_size = "$font.size.xs", color = edge.color },
		})
	end
	return ui.div {
		relative = true, w_full = true,
		drop_when = props.is_loop_drag,
		on_drag_over = function(payload: any, point: DragPoint)
			props.loop_preview:set({ source = payload.index, x = point.local_x, y = point.local_y, snapped = false })
		end,
		ui.column { w_full = true, props.row_nodes },
		if #edges > 0 then ui.canvas {
			id = `{props.prefix}-matrix-loop-arcs`,
			absolute = true, left = 0, top = 0, bottom = 0, w = MATRIX_LOOP_WIDTH,
			pointer_events = "none",
			draw = function(c, w, h) draw_loop_arcs(c, w, h, edges, centers) end,
		} else nil,
		badges,
		ui.canvas {
			id = `{props.prefix}-matrix-loop-preview`,
			absolute = true, left = 0, right = 0, top = 0, bottom = 0,
			pointer_events = "none",
			draw = function(c, _w, _h)
				local preview = props.loop_preview:get()
				if not preview then return end
				local start_x, start_y = props.loop_x, centers[preview.source]
				local bend = math.max(8, start_x - math.min(46, math.abs(preview.y - start_y) * 0.6))
				local end_bend = if preview.snapped then bend else preview.x - (start_x - bend) / 2
				local color = if props.stages[preview.source].kind == "check" then "$warning" else "$accent"
				local path = ui.path():move(start_x, start_y)
					:cubic(bend, start_y, end_bend, preview.y, preview.x, preview.y)
				c:stroke(path, color, 2, { cap = "round", dash = if preview.snapped then nil else { 4, 3 } })
				c:circle(preview.x, preview.y, if preview.snapped then 4 else 2.5, color)
			end,
		},
	}
end

local LensConnectedSpine = ui.component(function(props: {
	prefix: string,
	stages: { SdlcStage },
	card_nodes: { Node },
	add_button: Node,
	compact: boolean,
}): Node
	local rev = ui.use_state(0)
	local heights: { number } = {}
	for i in props.stages do
		heights[i] = 56
	end
	local edges = compute_loop_edges(props.stages)
	local has_loops = #edges > 0
	local gutter_w = if has_loops then (if props.compact then 68 else 58) else 0
	local conn_h = 12

	local flow_items: { Node } = {}
	for i, card_node in props.card_nodes do
		local idx = i
		table.insert(flow_items, ui.div {
			w_full = true,
			on_resize = function(size: { w: number, h: number })
				if math.abs((heights[idx] or 0) - size.h) > 0.5 then
					heights[idx] = size.h
					rev:set(rev:peek() + 1)
				end
			end,
			card_node,
		})
		if idx < #props.card_nodes then
			table.insert(flow_items, StageFlowConnector())
		end
	end

	return ui.column {
		w_full = true,
		gap = "$space.2",
		ui.div {
			relative = true,
			w_full = true,
			pl = if gutter_w > 0 then ui.raw(gutter_w, "left gutter for curved stage loop-back arcs") else nil,
			ui.column {
				w_full = true,
				flow_items,
			},
			if has_loops
				then ui.canvas {
					id = `{props.prefix}-lens-loop-arcs`,
					absolute = true,
					left = 0,
					top = 0,
					bottom = 0,
					w = gutter_w,
					pointer_events = "none",
					draw = function(c, w, h)
						local _ = rev:get()
						local centers: { number } = {}
						local y = 0
						for i = 1, #props.stages do
							local ch = heights[i] or 56
							centers[i] = y + ch / 2
							y += ch + (if i < #props.stages then conn_h else 0)
						end
						draw_loop_arcs(c, w, h, edges, centers, props.compact)
					end,
				}
				else nil,
		},
		props.add_button,
	}
end)

-- ---------------------------------------------------------------------------
-- Wide Matrix Table (native ds.Settings.Group styling, fluid columns)
-- ---------------------------------------------------------------------------
local matrix_drop = ui.state("sdlc_matrix_drop", nil :: string?)

local MatrixTable = ui.component(function(props: { scope: Scope, pid: string?, stages: { SdlcStage }, slants: { SlantDef } }): Node
	local scope, pid, stages, slants = props.scope, props.pid, props.stages, props.slants
	local prefix = if scope == "global" then "global" else "project"
	local use_scroll = #slants > 3
	local loop_preview = ui.use_state(nil :: LoopPreview?)
	local loop_x = (ui.theme.get("space.4") :: number) + MATRIX_LOOP_COLUMN_WIDTH - MATRIX_LOOP_HANDLE_WIDTH / 2
	local function is_loop_drag(payload: any): boolean
		return type(payload) == "table" and payload.matrix == prefix and payload.pid == pid and payload.kind == "loop"
	end

	local function model_cell(stage: SdlcStage, slant: SlantDef?): (Node, number)
		local ov = if slant and stage.slantOverrides then stage.slantOverrides[string.lower(slant.id)] else nil
		local skipped = if slant
			then not is_scoped_to(stage, slant.id) or (ov and ov.mode == "skip") or (stage.skipByDefault and not (ov and ov.mode == "override"))
			else stage.skipByDefault or (stage.onlySlants and #stage.onlySlants > 0)
		local models = stage_models(stage, ov)
		local off = skipped or (#models == 0 and stage.kind == "review")
		local lines: { Node } = {}
		local function add_line(value: string, mark: string?)
			table.insert(lines, ui.row {
				w_full = true,
				h = MATRIX_MODEL_LINE_HEIGHT,
				items = "center",
				gap = "$space.1",
				if mark then ds.Mark { name = mark :: any, size = 12, bare = true } else nil,
				ui.text { value, min_w = 0, truncate = true, text_size = "$font.size.xs", color = "$text.secondary" },
			})
		end
		if off then
			add_line("—", nil)
		elseif #models == 0 then
			local default_model = catalog_default_model()
			if default_model then
				local slot = { model = default_model }
				add_line(full_model_label(slot), model_mark_name(slot))
			else
				add_line("Default model", nil)
			end
		else
			for _, slot in models do
				add_line(full_model_label(slot), model_mark_name(slot))
			end
		end
		return ui.button {
			id = `{prefix}-matrix-cell-{stage.id}-{if slant then slant.id else "base"}`,
			w_full = true,
			px = "$space.2", py = "$space.1",
			rounded = "$radius.md",
			bg = "#00000000",
			border = 1,
			border_color = "$border.subtle",
			cursor = "pointer",
			justify = "start",
			hover = { bg = "$hover", border_color = "$border.strong" },
			on_click = function() open_cell_dialog(scope, pid, stage, slant) end,
			if not off then ds.Icon { name = "chevrons-up-down", size = 12, color = "$text.tertiary" } else nil,
			ui.column { grow = 1, min_w = 0, lines },
		}, #lines
	end

	-- Header row sits directly on the ds.Settings.Group surface (no black bar)
	local header_cells: { [any]: any } = {
		w_full = true,
		items = "center",
		px = "$space.4",
		py = "$space.2",
		gap = "$space.2",
		ui.text {
			"Loops",
			w = MATRIX_LOOP_COLUMN_WIDTH,
			shrink = 0,
			text_size = "$font.size.xs",
			weight = "$font.weight.medium",
			color = "$text.tertiary",
		},
		ui.text {
			"Stage",
			w = if use_scroll then 188 else nil,
			grow = if use_scroll then nil else 2,
			min_w = 156,
			shrink = 0,
			text_size = "$font.size.xs",
			weight = "$font.weight.medium",
			color = "$text.tertiary",
		},
		ui.text {
			"Default",
			w = if use_scroll then 148 else nil,
			grow = if use_scroll then nil else 1.4,
			min_w = 120,
			shrink = 0,
			text_size = "$font.size.xs",
			weight = "$font.weight.medium",
			color = "$text.tertiary",
		},
	}
	for _, sl in slants do
		local slant = sl
		table.insert(header_cells, ui.row {
			w = if use_scroll then 128 else nil,
			grow = if use_scroll then nil else 1,
			min_w = 104,
			shrink = 0,
			items = "center",
			ui.text {
				slant.name,
				min_w = 0,
				shrink = 1,
				text_size = "$font.size.xs",
				weight = "$font.weight.medium",
				color = "$text.secondary",
				truncate = true,
			},
			ds.IconButton {
				id = `{prefix}-matrix-slant-instructions-{slant.id}`,
				icon = "document",
				label = `Edit {slant.name} slant instructions`,
				tooltip = "Define which tasks use this slant",
				size = "sm",
				tone = "quiet",
				on_click = function() open_slant_note(scope, pid, slant) end,
			},
			ui.div { grow = 1 },
			ds.IconButton {
				id = `{prefix}-matrix-slant-remove-{slant.id}`,
				icon = "close-thin",
				label = `Remove {slant.name}`,
				tooltip = `Remove {slant.name} slant`,
				size = "sm",
				tone = "quiet",
				on_click = function()
					remove_slant(scope, pid, slant.id)
				end,
			},
		})
	end

	-- Stage rows
	local stage_row_nodes: { Node } = {}
	local centers: { number } = {}
	local row_top = 0
	for idx, st in stages do
		local stage = st
		local row_key = `{prefix}-matrix-row-{stage.id}`
		local base_cell, max_lines = model_cell(stage, nil)
		local slant_cells: { Node } = {}
		for _, slant in slants do
			local cell, line_count = model_cell(stage, slant)
			table.insert(slant_cells, cell)
			max_lines = math.max(max_lines, line_count)
		end
		local row_height = MATRIX_ROW_HEIGHT + (max_lines - 1) * MATRIX_MODEL_LINE_HEIGHT
		local row_center = row_top + (row_height - 1) / 2
		centers[idx] = row_center
		row_top += row_height
		local row_cells: { [any]: any } = {
			id = row_key,
			w_full = true,
			h = row_height - 1,
			drop_when = function(payload: any): boolean
				return type(payload) == "table" and payload.matrix == prefix and payload.pid == pid
					and payload.kind == "stage" and payload.id ~= stage.id
			end,
			bg = function() return if matrix_drop:get() == row_key then "$hover" else "#00000000" end,
			on_drag_over = function() matrix_drop:set(row_key) end,
			on_drag_leave = function()
				if matrix_drop:peek() == row_key then matrix_drop:set(nil) end
			end,
			on_drop = function(payload: any)
				matrix_drop:set(nil)
				move_stage(scope, pid, payload.id, stage.id)
			end,
			items = "center",
			px = "$space.4",
			py = "$space.2",
			gap = "$space.2",
			ui.row {
				w = MATRIX_LOOP_COLUMN_WIDTH,
				shrink = 0,
				items = "center",
				justify = "end",
				ui.div {
					id = `{prefix}-matrix-loop-handle-{stage.id}`,
					w = MATRIX_LOOP_HANDLE_WIDTH,
					h = 22,
					items = "center",
					justify = "center",
					cursor = if idx > 1 then "grab" else nil,
					label = `Connect a loop at {stage.name}`,
					on_drag = if idx > 1 then function(): any
						return { matrix = prefix, pid = pid, kind = "loop", id = stage.id, index = idx }
					end else nil,
					on_drag_end = function() loop_preview:set(nil) end,
					drop_when = function(payload: any): boolean
						return is_loop_drag(payload) and payload.index > idx
					end,
					on_drag_over = function(payload: any)
						loop_preview:set({ source = payload.index, x = loop_x, y = row_center, snapped = true })
					end,
					on_drop = function(payload: any)
						open_loop_dialog(scope, pid, stages[payload.index], stage, stage_loop_iters(stages[payload.index]) or 1)
					end,
					ui.div { w = 10, h = 10, rounded = "$radius.full", border = 1, border_color = "$text.tertiary" },
				},
			},
			ui.row {
				w = if use_scroll then 188 else nil,
				grow = if use_scroll then nil else 2,
				min_w = 156,
				shrink = 0,
				items = "center",
				ui.div {
					id = `{prefix}-matrix-drag-{stage.id}`,
					shrink = 0,
					cursor = if stage.id == "implementation" then nil else "grab",
					label = if stage.id == "implementation" then "Required implementation stage" else `Drag {stage.name} to reorder`,
					on_drag = if stage.id ~= "implementation" then function(): any
						return { matrix = prefix, pid = pid, kind = "stage", id = stage.id }
					end else nil,
					on_drag_end = function() matrix_drop:set(nil) end,
					drag_preview = function(): Node
						return ui.text { stage.name, color = "$text.primary", bg = "$surface.overlay" }
					end,
					ds.Icon { name = if stage.id == "implementation" then "shield-check" else "grip", size = 16, color = "$text.tertiary" },
				},
				ui.button {
					id = `{prefix}-matrix-stage-edit-{stage.id}`,
					shrink = 1,
					min_w = 0,
					px = "$space.1",
					py = "$space.1",
					rounded = "$radius.md",
					bg = "#00000000",
					hover = { bg = "$hover" },
					cursor = "pointer",
					items = "center",
					justify = "start",
					gap = "$space.2",
					on_click = function()
						open_edit_stage_dialog(scope, pid, stage)
					end,
					ui.text {
						`{idx}. {stage.name}`,
						text_size = "$font.size.xs",
						weight = "$font.weight.medium",
						color = "$text.primary",
						truncate = true,
					},
				},
				ds.IconButton {
					id = `{prefix}-matrix-stage-instructions-{stage.id}`,
					icon = "document",
					label = `Edit {stage.name} instructions`,
					tooltip = "Edit stage instructions",
					size = "sm",
					tone = "quiet",
					on_click = function() open_cell_dialog(scope, pid, stage, nil, true) end,
				},
				ui.div { grow = 1 },
				ds.IconButton {
					id = `{prefix}-matrix-stage-remove-{stage.id}`,
					icon = "close-thin",
					label = `Remove {stage.name}`,
					tooltip = "Remove stage",
					size = "sm",
					tone = "danger",
					disabled = #stages <= 1 or stage.id == "implementation",
					on_click = function()
						remove_stage(scope, pid, stage.id)
					end,
				},
			},
			ui.div {
				w = if use_scroll then 148 else nil,
				grow = if use_scroll then nil else 1.4,
				min_w = 120, shrink = 0,
				base_cell,
			},
		}

		for _, cell in slant_cells do
			table.insert(row_cells, ui.div {
				w = if use_scroll then 128 else nil,
				grow = if use_scroll then nil else 1,
				min_w = 104, shrink = 0,
				cell,
			})
		end

		table.insert(stage_row_nodes, ui.column { w_full = true, h = row_height, ui.row(row_cells), ds.Settings.Rule() })
	end

	local rows: { Node } = {
		ui.row(header_cells),
		ds.Settings.Rule(),
		MatrixStageRows {
			prefix = prefix,
			stages = stages,
			row_nodes = stage_row_nodes,
			centers = centers,
			loop_x = loop_x,
			loop_preview = loop_preview,
			is_loop_drag = is_loop_drag,
			on_edit_loop = function(source, target, count) open_loop_dialog(scope, pid, source, target, count) end,
		},
	}

	-- Footer row: clean inline + Add stage & + Add slant actions
	table.insert(rows, ui.row {
		w_full = true,
		px = "$space.4",
		py = "$space.2",
		items = "center",
		justify = "between",
		gap = "$space.2",
		ds.Button {
			id = `{prefix}-matrix-add-stage`,
			tone = "ghost",
			size = "xs",
			on_click = function()
				open_add_stage_dialog(scope, pid, #stages + 1, nil)
			end,
			ui.text { "+ Add SDLC stage", text_size = "$font.size.xs", color = "$text.secondary" },
		},
		ds.Button {
			id = `{prefix}-matrix-add-slant`,
			tone = "ghost",
			size = "xs",
			on_click = function()
				open_add_slant_dialog(scope, pid)
			end,
			ui.text { "+ Add slant", text_size = "$font.size.xs", color = "$text.secondary" },
		},
	})

	local table_body = ui.column {
		w_full = true,
		min_w = if use_scroll then MATRIX_LOOP_COLUMN_WIDTH + 188 + 148 + (#slants * 136) + 48 else nil,
		rows,
	}

	return ui.div {
		id = `{prefix}-sdlc-matrix-table`,
		w_full = true,
		ds.Settings.Group {
			if use_scroll
				then ui.scroll_x { w_full = true, table_body }
				else table_body,
		},
	}
end)

-- ---------------------------------------------------------------------------
-- Slant Lens Vertical Pipeline Spine + Wide Stage Inspector
-- ---------------------------------------------------------------------------

local function flow_forward_connector(arrow_w: number, highlighted: boolean): Node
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

local function HorizontalFlowDiagram(props: {
	prefix: string,
	scope: Scope,
	pid: string?,
	tracks: { tasks_store.WorkflowTrack },
	active_track_idx: number,
	active_slant: SlantDef?,
	selected_stage_id: () -> string,
	on_select_stage: (track_idx: number, stage_id: string) -> (),
	on_add_stage: (() -> ())?,
	on_add_track: (() -> ())?,
}): Node
	local tracks = props.tracks
	local active_slant = props.active_slant
	local track_rows: { Node } = {}
	local multi = #tracks > 1
	local viewport, content = ui.ref(), ui.ref()
	local offset = ui.use_state(0)
	local widest_track = 0
	local Rail = require("@ds/rail")

	for t_i, tr in tracks do
		local t_idx = t_i
		local raw_stages = if type(tr.sdlcPipeline) == "table" and #tr.sdlcPipeline > 0
			then tr.sdlcPipeline
			else M.effective_pipeline(props.scope, props.pid, false)

		local visible_stages: { SdlcStage } = {}
		for _, st in raw_stages do
			local applies = if active_slant then is_scoped_to(st, active_slant.id) else true
			local ov = if active_slant and st.slantOverrides then st.slantOverrides[string.lower(active_slant.id)] else nil
			local skipped = (ov ~= nil and ov.mode == "skip") or (st.skipByDefault and not (ov and ov.mode == "override"))
			if st.id == "implementation" or (applies and not skipped) then
				table.insert(visible_stages, st)
			end
		end

		local card_w = if multi then 188 else 204
		local arrow_w = 24
		local is_active_track = t_idx == props.active_track_idx
		local row_items: { Node } = {}
		for idx, st in visible_stages do
			local stage = st
			local ov = if active_slant and stage.slantOverrides then stage.slantOverrides[string.lower(active_slant.id)] else nil
			local function is_sel(): boolean
				return is_active_track and stage.id == props.selected_stage_id()
			end
			local models = stage_models(stage, ov)
			local logo_icons: { Node } = {}
			if #models > 0 then
				for m_i = 1, math.min(3, #models) do
					local slot = models[m_i]
					local mark = model_mark_name(slot)
					if mark then
						table.insert(logo_icons, ds.AgentMark {
							label = full_model_label(slot),
							mark = mark,
							seed = slot.harness or "",
							size = 14,
							bare = true,
						})
					end
				end
			end
			if #logo_icons == 0 then
				table.insert(logo_icons, ui.div { w = 6, h = 6, shrink = 0, rounded = "$radius.full", bg = "$text.tertiary" })
			end
			local mode_badge_text: string? = nil
			if #models > 1 then
				if stage.kind == "work" then
					mode_badge_text = if stage.council then `{#models}× Together` else `{#models}× Parallel`
				elseif stage.kind == "review" then
					mode_badge_text = if stage.council then `Council · {#models}` else `{#models} Separate`
				else
					mode_badge_text = `{#models}×`
				end
			end

			table.insert(row_items, ui.button {
				id = `{props.prefix}-flow-node-{t_idx}-{stage.id}`,
				w = card_w,
				shrink = 0,
				px = "$space.3",
				py = "$space.2",
				rounded = "$radius.md",
				bg = function(): string
					return if is_sel() then "$zeron.selected.bg" else "$surface.raised"
				end,
				border = 1,
				border_color = function(): string
					return if is_sel() then "$accent" else "$border"
				end,
				shadow = "$zeron.lift",
				cursor = "pointer",
				on_click = function()
					props.on_select_stage(t_idx, stage.id)
				end,
				ui.row {
					w_full = true,
					items = "center",
					gap = "$space.2",
					ui.row { items = "center", gap = ui.raw(2, "tight model icon stack"), logo_icons },
					ui.text { stage.name, grow = 1, min_w = 0, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.primary", truncate = true },
					if mode_badge_text
						then ds.Badge { mode_badge_text, tone = "accent", size = "sm" }
						else nil,
				},
			})
			if idx < #visible_stages then
				table.insert(row_items, flow_forward_connector(arrow_w, is_active_track))
			end
		end

		local has_add_stage = is_active_track and props.on_add_stage ~= nil
		if has_add_stage then
			table.insert(row_items, ui.div { w = 14, shrink = 0 })
			table.insert(row_items, ui.button {
				id = `{props.prefix}-lens-add-stage`,
				shrink = 0,
				px = "$space.3",
				py = "$space.2",
				rounded = "$radius.md",
				bg = "#00000000",
				hover = { bg = "$hover" },
				border = 1,
				border_color = "$border",
				cursor = "pointer",
				on_click = props.on_add_stage,
				ui.text { "+ Add stage", text_size = "$font.size.xs", color = "$text.secondary", wrap = false },
			})
		end

		local edges = table.clone(compute_loop_edges(visible_stages))
		table.sort(edges, function(a, b)
			local sa, sb = a.from_idx - a.to_idx, b.from_idx - b.to_idx
			if sa ~= sb then return sa < sb end
			return a.to_idx < b.to_idx
		end)

		local loop_badges: { Node } = {}
		for lane, edge in edges do
			local src = visible_stages[edge.from_idx]
			local dst = visible_stages[edge.to_idx]
			local is_check = src.kind == "check"
			local function is_focus(): boolean
				return is_active_track and src.id == props.selected_stage_id()
			end
			local cx_from = (edge.from_idx - 1) * (card_w + arrow_w) + card_w / 2
			local cx_to = (edge.to_idx - 1) * (card_w + arrow_w) + card_w / 2
			local mid_x = (cx_from + cx_to) / 2
			local rail_y = 18 + (lane - 1) * 26
			table.insert(loop_badges, ui.button {
				id = `{props.prefix}-flow-loop-{t_idx}-{src.id}`,
				absolute = true,
				left = math.max(4, math.floor(mid_x - 26)),
				top = rail_y - 10,
				w = 52,
				h = 20,
				items = "center",
				justify = "center",
				rounded = "$radius.full",
				bg = "$popover.bg",
				border = 1,
				border_color = function(): string
					return if is_focus() then "$accent" elseif is_check then "$zeron.tone.warning.ink" else "$accent"
				end,
				shadow = "$zeron.lift",
				cursor = "pointer",
				on_click = function()
					open_loop_dialog(props.scope, props.pid, src, dst, edge.iters)
				end,
				ui.text {
					`↻{edge.iters}×`,
					text_size = "$font.size.xs",
					weight = "$font.weight.semibold",
					wrap = false,
					color = function(): string
						return if is_focus() then "$accent" elseif is_check then "$zeron.tone.warning.ink" else "$zeron.tone.accent.ink"
					end,
				},
			})
		end

		local content_w = math.max(320, #visible_stages * card_w + math.max(0, #visible_stages - 1) * arrow_w + (if has_add_stage then 120 else 0))
		widest_track = math.max(widest_track, content_w)
		local rail_h = if #edges > 0 then (18 + #edges * 26) else 0
		local dot_color = if is_active_track then "$accent" elseif t_idx == 2 then "$zeron.tone.info.ink" else "$zeron.tone.success.ink"

		table.insert(track_rows, ui.column {
			w_full = true,
			gap = "$space.1",
			if multi
				then ui.row {
					items = "center",
					gap = "$space.1",
					ui.div { w = 7, h = 7, rounded = "$radius.full", bg = dot_color },
					ui.text { tr.name, text_size = "$font.size.xs", weight = "$font.weight.medium", color = if is_active_track then "$text.primary" else "$text.tertiary" },
				}
				else nil,
			ui.div {
				w = content_w,
				ui.column {
					w_full = true,
					ui.row { items = "center", row_items },
					if rail_h > 0
						then ui.div {
							relative = true,
							w_full = true,
							h = rail_h,
							ui.canvas {
								id = if t_idx == 1 then `{props.prefix}-lens-loop-arcs` else `{props.prefix}-lens-loop-arcs-{t_idx}`,
								absolute = true,
								left = 0,
								right = 0,
								top = 0,
								bottom = 0,
								pointer_events = "none",
								draw = function(c, _w, _h)
									for lane, edge in edges do
										local src = visible_stages[edge.from_idx]
										local x_from = (edge.from_idx - 1) * (card_w + arrow_w) + card_w / 2
										local x_to = (edge.to_idx - 1) * (card_w + arrow_w) + card_w / 2
										local mid_x = (x_from + x_to) / 2
										local rail_y = 18 + (lane - 1) * 26
										local r = math.min(9, math.abs(x_from - x_to) / 4)
										local right_gap_x = math.min(x_from - r, mid_x + 30)
										local left_gap_x = math.max(x_to + r, mid_x - 30)
										local is_check = src.kind == "check"
										local is_focus = is_active_track and src.id == props.selected_stage_id()
										local stroke_col = if is_focus
											then "$accent"
											elseif is_check then "$zeron.tone.warning.ink"
											elseif is_active_track then "$accent"
											else "$border.strong"
										local wash_col = if is_check then "$zeron.tone.warning.wash" else "$zeron.tone.accent.wash"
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
										if is_focus or is_active_track then
											c:stroke(path_right, wash_col, 4.5, { cap = "round", join = "round" })
											c:stroke(path_left, wash_col, 4.5, { cap = "round", join = "round" })
										end
										c:stroke(path_right, stroke_col, if is_focus then 1.8 else 1.6, {
											cap = "round",
											join = "round",
										})
										c:stroke(path_left, stroke_col, if is_focus then 1.8 else 1.6, {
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

	return ui.div {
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
		ui.column {
			w_full = true,
			ui.div {
				w_full = true,
				relative = true,
				ui.scroll_x {
					id = `{props.prefix}-flow-scroll`,
					ref = viewport,
					offset = offset,
					w_full = true,
					wheel_across = true,
					ui.column {
						ref = content, shrink = 0,
						w = function(): number
							local pad = (ui.theme.get("space.3") :: number?) or 12
							return math.max(viewport.width or 0, widest_track + 2 * pad)
						end,
						p = "$space.3", gap = "$space.2", track_rows,
					},
				},
				Rail {
					id = `{props.prefix}-flow-rail`,
					horizontal = true,
					offset = offset,
					extent = function(): number return content.width or 0 end,
					view = function(): number return viewport.width or 0 end,
					hint = function(): boolean return true end,
				},
			},
			if props.on_add_track and #tracks < 3
				then ui.row {
					w_full = true,
					px = "$space.3",
					pb = "$space.3",
					items = "center",
					justify = "start",
					ds.Button {
						id = `{props.prefix}-workflow-add-track`,
						tone = "secondary",
						size = "xs",
						on_click = props.on_add_track,
						ui.text { "+ Parallel track", text_size = "$font.size.xs" },
					},
				}
				else nil,
		},
	}
end

local function PipelineLensBody(scope: Scope, pid: string?, stages: { SdlcStage }, slants: { SlantDef }, compact: boolean): Node
	local prefix = if scope == "global" then "global" else "project"
	local current_lens = active_lens:get()
	local active_slant: SlantDef? = nil
	if current_lens ~= "base" then
		for _, sl in slants do
			if sl.id == current_lens then
				active_slant = sl
				break
			end
		end
		if not active_slant then
			current_lens = "base"
		end
	end

	local selected_id = if compact then lens_selected_stage:get() else lens_selected_stage:peek()
	local selected_stage: SdlcStage? = find_stage(stages, selected_id) or stages[1]

	-- Slant Lens pill bar
	local pills: { [any]: any } = {
		gap = "$space.1",
		items = "center",
		ds.Button {
			id = `{prefix}-lens-base`,
			tone = if current_lens == "base" then "primary" else "secondary",
			size = "xs",
			on_click = function()
				active_lens:set("base")
			end,
			ui.text { if compact then "Default" else `Default Pipeline ({#stages})`, text_size = "$font.size.xs" },
		},
	}
	for _, sl in slants do
		local slant = sl
		local diffs = count_slant_diffs(stages, slant.id)
		local label = if diffs > 0 and not compact then `{slant.name} · {diffs}` else slant.name
		table.insert(pills, ui.row {
			items = "center",
			gap = ui.raw(2, "tight gap between slant pill and remove button"),
			ds.Button {
				id = `{prefix}-lens-{slant.id}`,
				tone = if current_lens == slant.id then "primary" else "secondary",
				size = "xs",
				on_click = function()
					active_lens:set(slant.id)
				end,
				ui.text { label, text_size = "$font.size.xs" },
			},
			if current_lens == slant.id
				then ds.IconButton {
					id = `{prefix}-lens-slant-remove-{slant.id}`,
					icon = "close-thin",
					label = `Remove {slant.name}`,
					tooltip = `Remove {slant.name} slant`,
					size = "sm",
					tone = "quiet",
					on_click = function()
						remove_slant(scope, pid, slant.id)
					end,
				}
				else nil,
		})
	end
	table.insert(pills, ds.IconButton {
		id = `{prefix}-lens-add-slant`,
		icon = "plus",
		label = "Add slant",
		size = "sm",
		tone = "quiet",
		on_click = function()
			open_add_slant_dialog(scope, pid)
		end,
	})

	local cards: { Node } = {}
	for idx, st in stages do
		local stage = st
		local is_base = active_slant == nil
		local is_scoped = stage.onlySlants ~= nil and #stage.onlySlants > 0
		local applies = if active_slant then is_scoped_to(stage, active_slant.id) else true
		local ov = if active_slant and stage.slantOverrides then stage.slantOverrides[string.lower(active_slant.id)] else nil
		local is_skipped = ov ~= nil and ov.mode == "skip"
		local is_overridden = ov ~= nil and ov.mode == "override"
		local is_selected = not compact and selected_stage ~= nil and selected_stage.id == stage.id
		local is_multi = if is_overridden and ov and ov.council ~= nil
			then ov.council == true
			else (stage.council == true or #(stage.models or {}) > 1)

		local body_node: Node
		if is_skipped then
			body_node = ui.text { "Skipped for this slant", text_size = "$font.size.xs", color = "$zeron.tone.danger.ink", truncate = true }
		elseif not applies then
			body_node = ui.text { "Not scoped to this slant", text_size = "$font.size.xs", color = "$text.tertiary", truncate = true }
		elseif stage.kind == "check" then
			local cmds = if is_overridden and ov and ov.commands and #ov.commands > 0 then ov.commands else (stage.commands or {})
			body_node = ui.row {
				w_full = true,
				items = "center",
				wrap = true,
				gap = "$space.1",
				ds.Badge { if #cmds > 0 then table.concat(cmds, " && ") else "Project CI", tone = "neutral", size = "sm" },
			}
		elseif compact then
			local models = if is_overridden and ov and ov.models and #ov.models > 0 then ov.models else stage.models
			local slots = if #models > 0 then models else { {} }
			local pickers: { Node } = {}
			local slant_id = if active_slant then active_slant.id else nil
			for i, slot in slots do
				local model_index = i
				table.insert(pickers, SlotPicker {
					row_id = `{prefix}-lens-model-{stage.id}-{model_index}`,
					label = `Choose model for {stage.name}`,
					unset_label = if stage.kind == "review" then "Off" else "Default",
					initial = slot,
					on_change = function(cfg: ModelSlotConfig)
						edit_stage_config(scope, pid, stage.id, slant_id, function(config, base)
							local current = config.models
							local next_models = clone_slots(if current and #current > 0 then current else base.models)
							next_models[model_index] = cfg
							config.models = next_models
						end)
					end,
				})
			end
			body_node = ui.column { w_full = true, gap = "$space.1", pickers }
		else
			local labels = stage_model_labels(stage, ov)
			local model_chips: { Node } = {}
			if #labels == 0 then
				table.insert(model_chips, ds.Badge { if stage.kind == "review" then "Off" else "Default", tone = "neutral", size = "sm" })
			else
				for _, mname in labels do
					table.insert(model_chips, ds.Badge {
						mname,
						tone = if is_overridden then "accent" else "neutral",
						size = "sm",
					})
				end
			end
			body_node = ui.row {
				w_full = true,
				items = "center",
				wrap = true,
				gap = "$space.1",
				table.unpack(model_chips),
			}
		end

		local function select_or_edit()
			if compact then
				open_cell_dialog(scope, pid, stage, active_slant)
			else
				lens_selected_stage:set(stage.id)
			end
		end

		table.insert(cards, ui.column {
			id = `{prefix}-lens-stage-{stage.id}`,
			w_full = true,
			p = "$space.2",
			gap = "$space.1",
			rounded = "$radius.md",
			bg = if is_skipped or not applies then "#00000000" else "$surface.raised",
			border = 1,
			border_color = if is_selected then "$accent" elseif is_overridden or (not is_base and is_scoped and applies) then "$border.strong" else "$border.subtle",
			ui.row {
				w_full = true,
				items = "center",
				justify = "between",
				gap = "$space.1",
				ui.button {
					grow = 1,
					min_w = 0,
					p = 0,
					bg = "#00000000",
					hover = { bg = "#00000000" },
					cursor = "pointer",
					items = "center",
					justify = "start",
					gap = "$space.1",
					on_click = select_or_edit,
					ui.text {
						stage.name,
						text_size = "$font.size.xs",
						weight = "$font.weight.semibold",
						color = if is_skipped or not applies then "$text.tertiary" else "$text.primary",
						truncate = true,
					},
					if not compact and stage.kind ~= "check" and is_multi
						then ds.Badge { if stage.kind == "review" then "Council" else "Parallel", tone = "neutral", size = "sm" }
						else nil,
				},
				ui.row {
					shrink = 0,
					items = "center",
					gap = ui.raw(2, "tight gap between stage card actions"),
					if compact then ds.IconButton {
						id = `{prefix}-lens-stage-instructions-{stage.id}`,
						icon = "document",
						label = if is_skipped or not applies then `Edit {stage.name} settings`
							elseif stage.kind == "check" then `Edit {stage.name} commands`
							else `Edit {stage.name} instructions`,
						size = "sm",
						tone = "quiet",
						on_click = function()
							open_cell_dialog(scope, pid, stage, active_slant, applies and not is_skipped)
						end,
					} else nil,
					ds.IconButton {
						id = `{prefix}-lens-stage-remove-{stage.id}`,
						icon = "close-thin",
						label = `Remove {stage.name}`,
						tooltip = "Remove stage",
						size = "sm",
						tone = "quiet",
						disabled = #stages <= 1 or stage.id == "implementation",
						on_click = function()
							remove_stage(scope, pid, stage.id)
						end,
					},
				},
			},
			if compact then body_node else ui.button {
				w_full = true,
				p = 0,
				bg = "#00000000",
				hover = { bg = "#00000000" },
				cursor = "pointer",
				justify = "start",
				on_click = select_or_edit,
				body_node,
			},
		})
	end

	local add_stage_btn = ds.Button {
		id = `{prefix}-lens-add-stage`,
		tone = "secondary",
		size = "xs",
		w_full = true,
		on_click = function()
			open_add_stage_dialog(scope, pid, #stages + 1, if active_slant then active_slant.id else nil)
		end,
		ui.text { "+ Add SDLC step", text_size = "$font.size.xs" },
	}

	if compact then
		local spine = LensConnectedSpine {
			prefix = prefix,
			stages = stages,
			card_nodes = cards,
			add_button = add_stage_btn,
			compact = compact,
		}
		return ui.column {
			w_full = true,
			gap = "$space.2",
			ui.scroll_x {
				w_full = true,
				ui.row(pills),
			},
			spine,
		}
	end

	-- Wide Pipeline layout: Horizontal Looped Flow Diagram + Single-Row Selected Stage Inspector
	local wfs, viewing_wf, active_id, t_idx = viewing_workflow_and_track(scope, pid, stages, false)
	local tracks: { tasks_store.WorkflowTrack } = if #(viewing_wf.tracks or {}) > 0
		then clone_workflow_list({ viewing_wf })[1].tracks
		else ({ { id = "track-a", name = "Track A · Verified", sdlcPipeline = stages } } :: { tasks_store.WorkflowTrack })
	if viewing_wf.id == active_id and tracks[1] then
		tracks[1].sdlcPipeline = stages
	end
	local active_track = tracks[t_idx] or tracks[1]
	local track_stages = if type(active_track.sdlcPipeline) == "table" and #active_track.sdlcPipeline > 0
		then active_track.sdlcPipeline
		else stages

	local function add_parallel_track()
		local next_wfs = clone_workflow_list(wfs)
		for _, wf in next_wfs do
			if wf.id == viewing_wf.id and #(wf.tracks or {}) < 3 then
				local n = #(wf.tracks or {}) + 1
				local letter = string.char(64 + n)
				local lean: { SdlcStage } = {}
				for _, st in stages do
					if st.kind == "work" or st.kind == "check" then
						table.insert(lean, clone_stages({ st })[1])
					end
				end
				table.insert(wf.tracks, {
					id = `track-{string.lower(letter)}`,
					name = `Track {letter} · Alt chain`,
					sdlcPipeline = if #lean > 0 then lean else clone_stages(stages),
				})
				active_track_index:set_key(prefix, n)
				break
			end
		end
		tasks_store.sync_workflows_to_engine(scope, pid, next_wfs, active_id)
	end

	local track_tabs: { Node } = {}
	if #tracks > 1 then
		for i, tr in tracks do
			local idx = i
			local is_cur = idx == t_idx
			table.insert(track_tabs, ui.row {
				items = "center",
				gap = ui.raw(2, "track tab gap"),
				ds.Button {
					id = `{prefix}-lens-track-tab-{idx}`,
					tone = if is_cur then "primary" else "secondary",
					size = "xs",
					on_click = function()
						active_track_index:set_key(prefix, idx)
					end,
					ui.text { tr.name, text_size = "$font.size.xs" },
				},
				if idx > 1
					then ds.IconButton {
						id = `{prefix}-lens-track-remove-{idx}`,
						icon = "close-thin",
						label = `Remove {tr.name}`,
						size = "sm",
						tone = "quiet",
						on_click = function()
							local next_wfs = clone_workflow_list(wfs)
							for _, wf in next_wfs do
								if wf.id == viewing_wf.id and #wf.tracks > 1 then
									table.remove(wf.tracks, idx)
									break
								end
							end
							active_track_index:set_key(prefix, 1)
							tasks_store.sync_workflows_to_engine(scope, pid, next_wfs, active_id)
						end,
					}
					else nil,
			})
		end
	end

	local OnIssueSelect = ui.component(function(props: {
		root_id: string,
		name: string,
		value: string,
		options: { { value: any, label: string } },
		on_change: (string) -> (),
	}): Node
		local sel_val = ui.use_state(props.value :: any)
		return ui.div {
			id = props.root_id,
			shrink = 0,
			ds.Select {
				name = props.name,
				value = sel_val,
				options = props.options,
				size = "sm",
				on_change = function(v: any)
					if type(v) == "string" then
						props.on_change(v)
					end
				end,
			},
		}
	end)

	local function build_inspector(sel_id: string): Node
		local insp_stage = track_stages[1]
		local insp_idx = 1
		for i, st in track_stages do
			if st.id == sel_id then
				insp_stage = st
				insp_idx = i
				break
			end
		end

		local insp_models = stage_models(insp_stage, nil)
		local display_slots: { ModelSlotConfig } = if #insp_models > 0 then insp_models else { {} }
		local loop_iters = stage_loop_iters(insp_stage)
		local target_stage: SdlcStage? = nil
		if loop_iters and insp_idx > 1 then
			for j = insp_idx - 1, 1, -1 do
				if if insp_stage.loopTarget then track_stages[j].id == insp_stage.loopTarget else track_stages[j].kind == "work" then
					target_stage = track_stages[j]
					break
				end
			end
		end
		local on_issue_val = if target_stage then target_stage.id else "none"
		local on_issue_opts: { { value: any, label: string } } = {
			{ value = "none", label = "Pause & report" },
		}
		for j = 1, insp_idx - 1 do
			local cand = track_stages[j]
			table.insert(on_issue_opts, { value = cand.id, label = `↻ Return to {cand.name}` })
		end

		local function pick_additional_model(existing: { ModelSlotConfig }): ModelSlotConfig
			ensure_model_catalog()
			local cat = catalog_now(false)
			local used: { [string]: boolean } = {}
			for _, m in existing do
				if type(m.model) == "string" and m.model ~= "" then
					used[m.model] = true
				end
			end
			if cat and type(cat.models) == "table" then
				for _, entry in cat.models do
					local val = entry.value
					if type(val) == "string" and val ~= "" and not used[val] then
						local default_effort = if type(entry.effort) == "string" and entry.effort ~= ""
							then entry.effort
							elseif type(entry.efforts) == "table" and #entry.efforts > 0
							then entry.efforts[math.ceil(#entry.efforts / 2)].value
							else nil
						return {
							harness = entry.harness or resolve_harness(val),
							model = val,
							effort = default_effort,
						}
					end
				end
			end
			local def = catalog_default_model() or ""
			return {
				harness = resolve_harness(def),
				model = def,
			}
		end

		local expand_key = `{prefix}:{t_idx}:{insp_stage.id}`
		local models_row: Node
		if insp_stage.kind == "check" then
			local check_slot = display_slots[1]
			local model_cell = SlotPicker {
				row_id = `{prefix}-lens-table-model-{insp_stage.id}`,
				initial = check_slot,
				tone = "ghost",
				unset_label = "Checks only",
				on_change = function(cfg: ModelSlotConfig)
					edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
						config.models = if cfg.model and cfg.model ~= "" then { cfg } else {}
					end)
				end,
			}
			models_row = ui.row {
				w_full = true,
				items = "center",
				wrap = true,
				gap = "$space.2",
				ui.text { "Model:", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
				model_cell,
			}
		else
			local slot_pickers: { Node } = {}
			local extra_pickers: { Node } = {}
			for m_i, slot_cfg in display_slots do
				local m_idx = m_i
				local picker = SlotPicker {
					row_id = if m_idx == 1
						then `{prefix}-lens-table-model-{insp_stage.id}`
						else `{prefix}-lens-table-model-{insp_stage.id}-{m_idx}`,
					initial = slot_cfg,
					tone = "ghost",
					w_full = m_idx > LENS_INLINE_MODEL_LIMIT,
					unset_label = if insp_stage.kind == "review" then "Off" else "Default",
					on_change = function(cfg: ModelSlotConfig)
						edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
							local next_models = clone_slots((config :: SdlcStage).models or {})
							if m_idx == 1 and #next_models == 0 and (not cfg.model or cfg.model == "") then
								config.models = {}
								return
							end
							while #next_models < m_idx do
								table.insert(next_models, pick_additional_model(next_models))
							end
							if cfg.model and cfg.model ~= "" then
								next_models[m_idx] = cfg
							elseif #next_models > 1 then
								table.remove(next_models, m_idx)
							else
								next_models = {}
							end
							config.models = next_models
						end)
					end,
					on_remove = if #insp_models > 1
						then function()
							edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
								local next_models = clone_slots((config :: SdlcStage).models or {})
								if m_idx <= #next_models and #next_models > 1 then
									table.remove(next_models, m_idx)
									config.models = next_models
								end
							end)
						end
						else nil,
				}
				if m_idx <= LENS_INLINE_MODEL_LIMIT then
					table.insert(slot_pickers, picker)
				else
					table.insert(extra_pickers, picker)
				end
			end
			if #extra_pickers > 0 then
				table.insert(slot_pickers, LensExtraModelsPopover {
					button_id = `{prefix}-lens-more-models-{insp_stage.id}`,
					panel_id = `{prefix}-lens-extra-models-{insp_stage.id}`,
					expand_key = expand_key,
					extra_count = #extra_pickers,
					rows = function() return extra_pickers end,
				})
			end
			table.insert(slot_pickers, ds.Button {
				id = `{prefix}-lens-add-model-{insp_stage.id}`,
				tone = "ghost",
				size = "xs",
				on_click = function()
					if #insp_models >= LENS_INLINE_MODEL_LIMIT then
						lens_extra_popup_key:set(expand_key)
					end
					edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
						local next_models = clone_slots((config :: SdlcStage).models or {})
						if #next_models == 0 then
							table.insert(next_models, pick_additional_model(next_models))
						end
						table.insert(next_models, pick_additional_model(next_models))
						config.models = next_models
					end)
				end,
				ui.text { "+ Model", text_size = "$font.size.xs", color = "$text.secondary", wrap = false },
			})

			local inline_mode: Node? = nil
			if #insp_models >= 2 then
				local is_council = insp_stage.council == true
				if insp_stage.kind == "work" then
					inline_mode = ui.row {
						shrink = 0,
						items = "center",
						gap = "$space.1",
						ui.text { "·", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
						ds.Button {
							id = `{prefix}-lens-mode-parallel-{insp_stage.id}`,
							tone = if not is_council then "primary" else "ghost",
							size = "xs",
							tooltip = `Run {#insp_models} isolated attempts through CI Gate & Review`,
							on_click = function()
								edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
									config.council = false
								end)
							end,
							ui.text { "Parallel", text_size = "$font.size.xs", wrap = false },
						},
						ds.Button {
							id = `{prefix}-lens-mode-together-{insp_stage.id}`,
							tone = if is_council then "primary" else "ghost",
							size = "xs",
							tooltip = `{#insp_models} models collaborate on one attempt`,
							on_click = function()
								edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
									config.council = true
								end)
							end,
							ui.text { "Together", text_size = "$font.size.xs", wrap = false },
						},
					}
				else
					local cur_quorum = insp_stage.quorum or "unanimous"
					inline_mode = ui.row {
						shrink = 0,
						items = "center",
						gap = "$space.1",
						ui.text { "·", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
						ds.Button {
							id = `{prefix}-lens-mode-separate-{insp_stage.id}`,
							tone = if not is_council then "primary" else "ghost",
							size = "xs",
							tooltip = `Each of the {#insp_models} reviewers evaluates independently`,
							on_click = function()
								edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
									config.council = false
								end)
							end,
							ui.text { "Separate", text_size = "$font.size.xs", wrap = false },
						},
						ds.Button {
							id = `{prefix}-lens-mode-council-{insp_stage.id}`,
							tone = if is_council then "primary" else "ghost",
							size = "xs",
							tooltip = "Reviewers deliberate into one combined verdict",
							on_click = function()
								edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
									config.council = true
								end)
							end,
							ui.text { "Council", text_size = "$font.size.xs", wrap = false },
						},
						if is_council
							then OnIssueSelect {
								root_id = `{prefix}-lens-quorum-{insp_stage.id}`,
								name = `Quorum for {insp_stage.name}`,
								value = cur_quorum,
								options = {
									{ value = "majority", label = "Majority" },
									{ value = "unanimous", label = "Unanimous" },
									{ value = "anyApprove", label = "Any approval" },
								},
								on_change = function(v: string)
									edit_stage_config(scope, pid, insp_stage.id, nil, function(config, _base)
										config.quorum = v
									end)
								end,
							}
							else nil,
					}
				end
			end

			models_row = ui.row {
				w_full = true,
				items = "center",
				wrap = true,
				gap = "$space.2",
				ui.text { "Models:", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
				slot_pickers,
				inline_mode,
			}
		end

		return ui.column {
			id = `{prefix}-lens-stage-{insp_stage.id}`,
			w_full = true,
			px = "$space.3",
			py = "$space.2",
			gap = "$space.2",
			ui.row {
				w_full = true,
				items = "center",
				justify = "between",
				wrap = true,
				gap = "$space.2",
				ui.row {
					grow = 1,
					min_w = 0,
					items = "center",
					wrap = true,
					gap = "$space.2",
					ui.text { insp_stage.name, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.primary", wrap = false },
					ui.row {
						shrink = 0,
						items = "center",
						gap = "$space.1",
						ui.text { "On issue:", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
						if insp_idx > 1 and insp_stage.id ~= "implementation"
							then OnIssueSelect {
								root_id = `{prefix}-lens-on-issue-{insp_stage.id}`,
								name = `On issue for {insp_stage.name}`,
								value = on_issue_val,
								options = on_issue_opts,
								on_change = function(v: string)
									mutate_pipeline(scope, pid, function(list)
										local stage = find_stage(list, insp_stage.id)
										if stage then
											if v == "none" then
												stage.loopTarget = nil
												stage.maxIterations = 0
											else
												stage.loopTarget = v
												stage.maxIterations = if stage.maxIterations and stage.maxIterations > 0
													then stage.maxIterations
													elseif stage.kind == "check" then 2
													elseif stage.kind == "review" then 3
													else 1
											end
										end
										return list
									end)
								end,
							}
							else ui.text { "Pause & report", text_size = "$font.size.xs", color = "$text.secondary", wrap = false },
					},
					ui.row {
						shrink = 0,
						items = "center",
						gap = "$space.1",
						ui.text { "Retries:", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
						if insp_stage.id ~= "implementation" and insp_idx > 1
							then ds.Button {
								id = `{prefix}-lens-table-loop-{insp_stage.id}`,
								tone = if loop_iters then "secondary" else "ghost",
								size = "xs",
								on_click = function()
									open_loop_dialog(scope, pid, insp_stage, target_stage or track_stages[1], loop_iters or 2)
								end,
								ui.text { if loop_iters then `↻ {loop_iters}×` else "—", text_size = "$font.size.xs", color = if loop_iters then "$accent" else "$text.tertiary", wrap = false },
							}
							else ui.text { "—", text_size = "$font.size.xs", color = "$text.tertiary", wrap = false },
					},
				},
				ui.row {
					shrink = 0,
					items = "center",
					gap = "$space.1",
					ds.Button {
						tone = "secondary",
						size = "xs",
						on_click = function()
							open_cell_dialog(scope, pid, insp_stage, nil)
						end,
						ui.text { "Details", text_size = "$font.size.xs" },
					},
					ds.IconButton {
						id = `{prefix}-lens-stage-remove-{insp_stage.id}`,
						icon = "close-thin",
						label = `Remove {insp_stage.name}`,
						size = "sm",
						tone = "quiet",
						disabled = #track_stages <= 1 or insp_stage.id == "implementation",
						on_click = function()
							remove_stage(scope, pid, insp_stage.id)
						end,
					},
				},
			},
			models_row,
		}
	end

	return ui.column {
		w_full = true,
		gap = "$space.3",
		HorizontalFlowDiagram {
			prefix = prefix,
			scope = scope,
			pid = pid,
			tracks = tracks,
			active_track_idx = t_idx,
			active_slant = nil,
			selected_stage_id = function(): string
				local cur = lens_selected_stage:get()
				for _, st in track_stages do
					if st.id == cur then
						return cur
					end
				end
				return track_stages[1].id
			end,
			on_select_stage = function(chosen_track_idx, stage_id)
				if (active_track_index:peek()[prefix] or 1) ~= chosen_track_idx then
					active_track_index:set_key(prefix, chosen_track_idx)
				end
				lens_selected_stage:set(stage_id)
			end,
			on_add_stage = function()
				open_add_stage_dialog(scope, pid, #track_stages + 1, nil)
			end,
			on_add_track = add_parallel_track,
		},
		ui.div {
			id = `{prefix}-lens-stage-table`,
			w_full = true,
			ds.Settings.Group {
				ui.column {
					w_full = true,
					if #track_tabs > 0
						then ui.column {
							w_full = true,
							ui.row { w_full = true, px = "$space.3", py = "$space.2", items = "center", gap = "$space.1", wrap = true, track_tabs },
							ds.Settings.Rule(),
						}
						else nil,
					ui.div {
						w_full = true,
						min_h = ui.raw(44, "inspector min height"),
						ui.presence(function(): string
							local sel = lens_selected_stage:get()
							local st = find_stage(track_stages, sel) or track_stages[1]
							local ms = stage_models(st, nil)
							local ids: { string } = {}
							for _, m in ms do
								table.insert(ids, `{m.harness or ""}/{m.model or ""}`)
							end
							return `{t_idx}:{st.id}:{table.concat(ids, ",")}:{tostring(st.council == true)}:{st.quorum or "unanimous"}:{st.loopTarget or ""}:{tostring(st.maxIterations or 0)}`
						end, function(_key: string): Node
							return build_inspector(lens_selected_stage:peek())
						end, { w_full = true }),
					},
				},
			},
		},
	}
end

-- ---------------------------------------------------------------------------
-- Completion Gate & Rules Footer (native ds.Settings.Group in wide mode)
-- ---------------------------------------------------------------------------
local function AutoQueueRow(scope: Scope, pid: string?): Node
	local prefix = if scope == "global" then "global" else "project"
	return ds.Settings.Group {
		ui.row {
			id = `{prefix}-task-auto-queue`,
			w_full = true,
			p = "$space.3",
			ds.Checkbox {
				value = function(): boolean
					return read_bool_pref(scope, pid, "queue_without_approval", true)
				end,
				on_change = function(on: boolean)
					write_entry_key(scope, pid, "queue_without_approval", on)
				end,
				label = ui.t("shell.workspace.queue_without_approval"),
			},
		},
	}
end

local function CompletionRulesFooter(scope: Scope, pid: string?, rules_project_id: string?, compact: boolean): Node
	local prefix = if scope == "global" then "global" else "project"
	return ui.column {
		id = `{prefix}-task-rules`,
		w_full = true,
		gap = "$space.3",
		completion_rules.View(rules_project_id, compact),
		if compact then AutoQueueRow(scope, pid) else nil,
		if scope == "project" and pid and rules_project_id then ui.row {
			w_full = true,
			justify = "end",
			ds.Button {
				id = "project-model-save-global",
				tone = "secondary", size = "sm",
				on_click = function() M.promote_project_to_global(pid, rules_project_id) end,
				ui.text { locale.t("shell.workspace.save_as_global_default") },
			},
		} else nil,
	}
end

local matrix_open = ui.state("project_sdlc_matrix_open", false)
local matrix_project = ui.state("project_sdlc_matrix_project", nil :: { id: string, name: string, rules_project_id: string }?)

function M.open_matrix(id: string, name: string, rules_project_id: string)
	matrix_project:set({ id = id, name = name, rules_project_id = rules_project_id })
	matrix_open:set(true)
end

local function WorkflowLibraryBar(scope: Scope, pid: string?, base_stages: { SdlcStage }): Node
	local prefix = if scope == "global" then "global" else "project"
	local wfs, viewing_wf, active_id = viewing_workflow_and_track(scope, pid, base_stages, true)
	local pills: { Node } = {}
	for _, wf_item in wfs do
		local wf = wf_item
		local is_viewing = wf.id == viewing_wf.id
		table.insert(pills, ds.Button {
			id = `{prefix}-workflow-{wf.id}`,
			tone = if is_viewing then "primary" else "secondary",
			size = "xs",
			on_click = function()
				active_workflow_view:set_key(prefix, wf.id)
				active_track_index:set_key(prefix, 1)
			end,
			ui.text { wf.name, text_size = "$font.size.xs" },
		})
	end

	local function add_workflow()
		local next_wfs = clone_workflow_list(wfs)
		local idx = #next_wfs + 1
		local new_id = `wf-custom-{os.time()}-{idx}`
		table.insert(next_wfs, {
			id = new_id,
			name = `Custom Workflow {idx}`,
			tracks = {
				{ id = "track-a", name = "Track A · Custom", sdlcPipeline = clone_stages(base_stages) },
			},
		})
		active_workflow_view:set_key(prefix, new_id)
		active_track_index:set_key(prefix, 1)
		tasks_store.sync_workflows_to_engine(scope, pid, next_wfs, active_id)
	end

	local function duplicate_workflow()
		local next_wfs = clone_workflow_list(wfs)
		local idx = #next_wfs + 1
		local new_id = `wf-copy-{os.time()}-{idx}`
		local cloned_tracks: { tasks_store.WorkflowTrack } = {}
		for _, tr in (viewing_wf.tracks or {}) do
			table.insert(cloned_tracks, {
				id = tr.id,
				name = tr.name,
				sdlcPipeline = clone_stages(tr.sdlcPipeline or base_stages),
			})
		end
		if #cloned_tracks == 0 then
			cloned_tracks = {
				{ id = "track-a", name = "Track A · Copy", sdlcPipeline = clone_stages(base_stages) },
			}
		end
		table.insert(next_wfs, {
			id = new_id,
			name = `{viewing_wf.name} Copy`,
			tracks = cloned_tracks,
		})
		active_workflow_view:set_key(prefix, new_id)
		active_track_index:set_key(prefix, 1)
		tasks_store.sync_workflows_to_engine(scope, pid, next_wfs, active_id)
	end

	local function save_required_outputs(next_outputs: { string })
		local next_wfs = clone_workflow_list(wfs)
		for _, wf in next_wfs do
			if wf.id == viewing_wf.id then
				wf.requiredOutputs = next_outputs
				break
			end
		end
		tasks_store.sync_workflows_to_engine(scope, pid, next_wfs, active_id)
	end

	local preset_outputs = viewing_wf.requiredOutputs or {}
	local output_choices = { "Diff", "Screenshots", "Screen recording", "Markdown doc", "Tests summary" }
	local output_pills: { Node } = {}
	for _, label in output_choices do
		local name = label
		local active = false
		for _, existing in preset_outputs do
			if existing == name then
				active = true
				break
			end
		end
		table.insert(output_pills, ds.Button {
			id = `{prefix}-workflow-output-{string.lower((string.gsub(name, "%s+", "-")))}`,
			tone = if active then "primary" else "secondary",
			size = "xs",
			on_click = function()
				local updated: { string } = {}
				local removed = false
				for _, existing in preset_outputs do
					if existing == name then
						removed = true
					else
						table.insert(updated, existing)
					end
				end
				if not removed then
					table.insert(updated, name)
				end
				save_required_outputs(updated)
			end,
			ui.text { name, text_size = "$font.size.xs" },
		})
	end

	return ui.column {
		w_full = true,
		gap = "$space.2",
		ui.column {
			gap = ui.raw(2, "workflows heading gap"),
			ui.text { "Workflows", text_size = "$font.size.sm", color = "$text.primary", weight = "$font.weight.semibold" },
			ui.text { "Model-agnostic templates: stages, loop caps, and required outputs. Models are assigned per Slant.", text_size = "$font.size.xs", color = "$text.secondary" },
		},
		ui.row {
			id = `{prefix}-workflow-library`,
			w_full = true,
			items = "center",
			justify = "between",
			wrap = true,
			gap = "$space.2",
			ui.scroll_x {
				grow = 1,
				min_w = 0,
				ui.row {
					items = "center",
					gap = "$space.1",
					pills,
					ds.Button {
						id = `{prefix}-workflow-add`,
						tone = "ghost",
						size = "xs",
						on_click = add_workflow,
						ui.text { "+ New workflow", text_size = "$font.size.xs", color = "$text.secondary" },
					},
				},
			},
			ds.Button {
				id = `{prefix}-workflow-duplicate`,
				tone = "secondary",
				size = "xs",
				shrink = 0,
				on_click = duplicate_workflow,
				ui.row {
					items = "center",
					gap = "$space.1",
					ds.Icon { name = "copy", size = 12 },
					ui.text { "Duplicate", text_size = "$font.size.xs" },
				},
			},
		},
		ui.row {
			id = `{prefix}-workflow-required-outputs`,
			w_full = true,
			items = "center",
			wrap = true,
			gap = "$space.2",
			ui.text { "Required outputs:", text_size = "$font.size.xs", color = "$text.secondary" },
			table.unpack(output_pills),
		},
	}
end

local SlantWorkflowSelect = ui.component(function(props: {
	root_id: string,
	name: string,
	current_wf_id: string,
	workflows: { tasks_store.WorkflowPreset },
	on_change: (string) -> (),
}): Node
	local wf_val = ui.use_state(props.current_wf_id)
	if wf_val:peek() ~= props.current_wf_id then
		wf_val:set(props.current_wf_id)
	end
	local opts: { { value: any, label: string } } = {}
	for _, wf in props.workflows do
		table.insert(opts, { value = wf.id, label = wf.name })
	end
	return ui.div {
		id = props.root_id,
		w = 180,
		shrink = 0,
		ds.Select {
			name = props.name,
			value = wf_val,
			options = opts,
			size = "sm",
			w_full = true,
			on_change = function(v: any)
				if type(v) == "string" then
					props.on_change(v)
				end
			end,
		},
	}
end)

local function SlantsRoutingSection(scope: Scope, pid: string?, base_stages: { SdlcStage }, slants: { SlantDef }): Node
	local prefix = if scope == "global" then "global" else "project"
	local wfs, _, active_id = viewing_workflow_and_track(scope, pid, base_stages, false)
	local expanded_slant = ui.use_state(nil :: string?)

	local function load_slant_configs(): { [string]: tasks_store.SlantConfig }
		local cur = tasks_store.settings:peek() or {}
		local role = if scope == "project" and pid and pid ~= ""
			then (cur.perProject or {})[pid] or cur.global or {}
			else cur.global or {}
		local copy: { [string]: tasks_store.SlantConfig } = {}
		for k, v in (role.slants or {}) do
			copy[k] = table.clone(v)
		end
		return copy
	end

	local function ensure_slant_config(map: { [string]: tasks_store.SlantConfig }, slant: SlantDef): tasks_store.SlantConfig
		local key = string.lower(slant.id)
		local cfg = map[key]
		if not cfg then
			cfg = {
				guidance = slant.instructions or "",
				tracks = {
					{
						id = `track-1`,
						workflowId = slant.workflowId or active_id,
						syncDownstream = true,
						candidates = {
							{ id = "cand-1", label = "Primary", stageModels = {} },
						},
					},
				},
			}
			map[key] = cfg
		elseif not cfg.tracks or #cfg.tracks == 0 then
			cfg.tracks = {
				{
					id = `track-1`,
					workflowId = slant.workflowId or active_id,
					syncDownstream = true,
					candidates = {
						{ id = "cand-1", label = "Primary", stageModels = {} },
					},
				},
			}
		end
		return cfg
	end

	local function set_default_workflow(wf_id: string)
		local next_wfs = clone_workflow_list(wfs)
		for _, wf in next_wfs do
			if wf.id == wf_id and #(wf.tracks or {}) > 0 and #(wf.tracks[1].sdlcPipeline or {}) > 0 then
				write_entry_key(scope, pid, "sdlc_pipeline", clone_stages(wf.tracks[1].sdlcPipeline :: { SdlcStage }))
				break
			end
		end
		tasks_store.sync_workflows_to_engine(scope, pid, next_wfs, wf_id)
	end

	local rows: { Node } = {
		ui.row {
			id = `{prefix}-slant-row-default`,
			w_full = true,
			px = "$space.3",
			py = "$space.2",
			items = "center",
			gap = "$space.2",
			ui.div { grow = 1, basis = 0, min_w = 72, ui.text { "Default", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.primary", truncate = true } },
			ui.div { grow = 2, basis = 0, min_w = 0, ui.text { "Fallback for general tasks", text_size = "$font.size.xs", color = "$text.secondary", truncate = true } },
			ui.div {
				w = 180,
				shrink = 0,
				SlantWorkflowSelect {
					root_id = `{prefix}-slant-workflow-default`,
					name = "Default slant workflow",
					current_wf_id = active_id,
					workflows = wfs,
					on_change = set_default_workflow,
				},
			},
			ui.div { w = 64, shrink = 0 },
		},
	}

	for _, sl in slants do
		local slant = sl
		table.insert(rows, ds.Settings.Rule())
		table.insert(rows, ui.row {
			id = `{prefix}-slant-row-{slant.id}`,
			w_full = true,
			px = "$space.3",
			py = "$space.2",
			items = "center",
			gap = "$space.2",
			ui.div { grow = 1, basis = 0, min_w = 72, ui.text { slant.name, text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.primary", truncate = true } },
			ui.div {
				grow = 2,
				basis = 0,
				min_w = 0,
				ui.text {
					if slant.instructions and slant.instructions ~= "" then slant.instructions else "No guidance set",
					text_size = "$font.size.xs",
					color = if slant.instructions and slant.instructions ~= "" then "$text.secondary" else "$text.tertiary",
					truncate = true,
				},
			},
			ui.div {
				w = 180,
				shrink = 0,
				SlantWorkflowSelect {
					root_id = `{prefix}-slant-workflow-{slant.id}`,
					name = `{slant.name} workflow`,
					current_wf_id = slant.workflowId or active_id,
					workflows = wfs,
					on_change = function(wf_id: string)
						mutate_slants(scope, pid, function(list: { any }): { any }
							for _, item in list do
								if item.id == slant.id then
									item.workflowId = wf_id
								end
							end
							return list
						end)
					end,
				},
			},
			ui.row {
				w = 64,
				shrink = 0,
				justify = "end",
				items = "center",
				gap = "$space.1",
				ds.IconButton {
					id = `{prefix}-slant-expand-{slant.id}`,
					icon = function() return if expanded_slant:get() == slant.id then "alt-arrow-up" else "alt-arrow-down" end,
					label = `Configure {slant.name} tracks and candidates`,
					size = "sm",
					tone = "quiet",
					on_click = function()
						expanded_slant:set(if expanded_slant:peek() == slant.id then nil else slant.id)
					end,
				},
				ds.IconButton {
					id = `{prefix}-slant-edit-{slant.id}`,
					icon = "pen",
					label = `Edit {slant.name} guidance`,
					size = "sm",
					tone = "quiet",
					on_click = function()
						open_slant_note(scope, pid, slant)
					end,
				},
				ds.IconButton {
					id = `{prefix}-lens-slant-remove-{slant.id}`,
					icon = "trash-bin-minimalistic",
					label = `Remove {slant.name}`,
					size = "sm",
					tone = "quiet",
					on_click = function()
						remove_slant(scope, pid, slant.id)
					end,
				},
			},
		})
		table.insert(rows, ui.show(function() return expanded_slant:get() == slant.id end, function(): Node
			local map = load_slant_configs()
			local cfg = ensure_slant_config(map, slant)
			local tracks = cfg.tracks or {}
			local track_nodes: { Node } = {}
			for t_idx, tr in tracks do
				local track_index = t_idx
				local cand_list = tr.candidates or {}
				local cand_rows: { Node } = {}
				for c_idx, cand in cand_list do
					local cand_index = c_idx
					table.insert(cand_rows, ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						gap = "$space.2",
						px = "$space.2",
						py = "$space.1",
						rounded = "$radius.sm",
						bg = "$surface.base",
						ui.row {
							items = "center",
							gap = "$space.2",
							ds.Badge {
								if cand_index == 1 then "Candidate 1 · Primary" else (cand.label or `Candidate {cand_index}`),
								tone = if cand_index == 1 then "accent" else "neutral",
								size = "sm",
							},
						},
						if cand_index > 1 then ds.IconButton {
							icon = "trash-bin-minimalistic",
							label = `Remove candidate {cand_index}`,
							size = "sm",
							tone = "quiet",
							on_click = function()
								local next_map = load_slant_configs()
								local next_cfg = ensure_slant_config(next_map, slant)
								local t = (next_cfg.tracks or {})[track_index]
								if t and t.candidates and #t.candidates > 1 then
									table.remove(t.candidates, cand_index)
									tasks_store.sync_slants_to_engine(scope, pid, next_map)
								end
							end,
						} else nil,
					})
				end
				table.insert(track_nodes, ui.column {
					w_full = true,
					gap = "$space.2",
					p = "$space.2",
					rounded = "$radius.md",
					bg = "$surface.raised",
					border = 1,
					border_color = "$border.subtle",
					ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						gap = "$space.2",
						ui.row {
							items = "center",
							gap = "$space.2",
							ds.Badge { `Track {track_index}`, tone = if track_index == 1 then "accent" else "warning", size = "sm" },
							SlantWorkflowSelect {
								root_id = `{prefix}-slant-{slant.id}-track-{track_index}-wf`,
								name = `{slant.name} track {track_index} workflow`,
								current_wf_id = tr.workflowId or active_id,
								workflows = wfs,
								on_change = function(wf_id: string)
									local next_map = load_slant_configs()
									local next_cfg = ensure_slant_config(next_map, slant)
									local t = (next_cfg.tracks or {})[track_index]
									if t then
										t.workflowId = wf_id
										tasks_store.sync_slants_to_engine(scope, pid, next_map)
									end
								end,
							},
						},
						if track_index > 1 then ds.IconButton {
							icon = "trash-bin-minimalistic",
							label = `Remove track {track_index}`,
							size = "sm",
							tone = "quiet",
							on_click = function()
								local next_map = load_slant_configs()
								local next_cfg = ensure_slant_config(next_map, slant)
								if next_cfg.tracks and #next_cfg.tracks > 1 then
									table.remove(next_cfg.tracks, track_index)
									tasks_store.sync_slants_to_engine(scope, pid, next_map)
								end
							end,
						} else nil,
					},
					ui.column { w_full = true, gap = "$space.1", table.unpack(cand_rows) },
					ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						wrap = true,
						gap = "$space.2",
						ds.Button {
							id = `{prefix}-slant-{slant.id}-track-{track_index}-add-candidate`,
							tone = "ghost",
							size = "xs",
							on_click = function()
								local next_map = load_slant_configs()
								local next_cfg = ensure_slant_config(next_map, slant)
								local t = (next_cfg.tracks or {})[track_index]
								if t then
									t.candidates = t.candidates or {}
									local n = #t.candidates + 1
									table.insert(t.candidates, {
										id = `cand-{os.time()}-{n}`,
										label = `Candidate {n}`,
										stageModels = {},
									})
									tasks_store.sync_slants_to_engine(scope, pid, next_map)
								end
							end,
							ui.text { "+ Add candidate", text_size = "$font.size.xs", color = "$text.secondary" },
						},
						ds.Switch {
							value = function(): boolean
								local cur_map = load_slant_configs()
								local cur_cfg = cur_map[string.lower(slant.id)]
								local t = cur_cfg and cur_cfg.tracks and cur_cfg.tracks[track_index]
								return if t then t.syncDownstream ~= false else true
							end,
							label = "Keep downstream stages synced",
							on_change = function(on: boolean)
								local next_map = load_slant_configs()
								local next_cfg = ensure_slant_config(next_map, slant)
								local t = (next_cfg.tracks or {})[track_index]
								if t then
									t.syncDownstream = on
									tasks_store.sync_slants_to_engine(scope, pid, next_map)
								end
							end,
						},
					},
				})
			end
			return ui.column {
				id = `{prefix}-slant-tracks-{slant.id}`,
				w_full = true,
				gap = "$space.2",
				px = "$space.3",
				pb = "$space.3",
				table.unpack(track_nodes),
				ds.Button {
					id = `{prefix}-slant-{slant.id}-add-track`,
					tone = "secondary",
					size = "xs",
					on_click = function()
						local next_map = load_slant_configs()
						local next_cfg = ensure_slant_config(next_map, slant)
						next_cfg.tracks = next_cfg.tracks or {}
						local n = #next_cfg.tracks + 1
						local alt_wf = (wfs[2] and wfs[2].id) or active_id
						table.insert(next_cfg.tracks, {
							id = `track-{os.time()}-{n}`,
							workflowId = alt_wf,
							syncDownstream = true,
							candidates = {
								{ id = `cand-{os.time()}-1`, label = "Primary", stageModels = {} },
							},
						})
						tasks_store.sync_slants_to_engine(scope, pid, next_map)
					end,
					ui.text { "+ Add track (pit another workflow)", text_size = "$font.size.xs" },
				},
			}
		end))
	end

	return ui.column {
		id = `{prefix}-slants-section`,
		w_full = true,
		gap = "$space.2",
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.2",
			ui.text { "Slants", text_size = "$font.size.sm", color = "$text.primary", weight = "$font.weight.semibold" },
			ds.Button {
				id = `{prefix}-lens-add-slant`,
				tone = "secondary",
				size = "xs",
				on_click = function()
					open_add_slant_dialog(scope, pid)
				end,
				ui.text { "+ Add slant", text_size = "$font.size.xs" },
			},
		},
		ui.div {
			id = `{prefix}-slants-table`,
			w_full = true,
			ds.Settings.Group {
				ui.column {
					w_full = true,
					ui.row {
						w_full = true,
						px = "$space.3",
						py = "$space.2",
						items = "center",
						gap = "$space.2",
						ui.div { grow = 1, basis = 0, min_w = 72, ui.text { "Slant", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.tertiary" } },
						ui.div { grow = 2, basis = 0, min_w = 0, ui.text { "Guidance", text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.tertiary" } },
						ui.text { "Workflow", w = 180, shrink = 0, text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.tertiary" },
						ui.div { w = 64, shrink = 0 },
					},
					ds.Settings.Rule(),
					table.unpack(rows),
				},
			},
		},
	}
end

function M.MatrixView(props: {
	scope: Scope,
	project_id: string?,
	rules_project_id: string?,
	project_name: string?,
	on_back: (() -> ())?,
	before_stages: { Node }?,
	queue_controls: Node?,
	review_controls: Node?,
	stages_heading: Node?,
}): Node
	ensure_model_catalog()
	local scope = props.scope
	local pid = props.project_id
	local rules_pid = props.rules_project_id or (if scope == "project" then pid else nil)
	local prefix = if scope == "global" then "global" else "project"

	return ui.column {
		id = `{prefix}-sdlc-matrix-root`,
		w_full = true,
		gap = "$space.4",
		ui.text { "Planning", heading = 2, weight = "$font.weight.semibold" },
		IntakeStrip(scope, pid, false),
		ui.text { "Queue", heading = 2, weight = "$font.weight.semibold" },
		AutoQueueRow(scope, pid),
		props.queue_controls,
		props.before_stages,
		ui.div {
			id = `{prefix}-sdlc-mode-toggle`, w_full = true,
			props.stages_heading or ui.text { "Stages", heading = 2, weight = "$font.weight.semibold" },
		},
		ui.presence(function(): string
			local stages = M.effective_pipeline(scope, pid, true)
			local wfs, viewing_wf, active_id, t_idx = viewing_workflow_and_track(scope, pid, stages, true)
			return `{viewing_wf.id}:{active_id}:{t_idx}:{#wfs}:{#(viewing_wf.tracks or {})}`
		end, function(): Node
			local stages = M.effective_pipeline(scope, pid, false)
			return WorkflowLibraryBar(scope, pid, stages)
		end, { w_full = true }),
		ui.presence(function(): string
			local stages = M.effective_pipeline(scope, pid, true)
			local slants = M.effective_slants(scope, pid, true)
			local wfs, viewing_wf, active_id, t_idx = viewing_workflow_and_track(scope, pid, stages, true)
			local parts = { viewing_wf.id, active_id, tostring(t_idx), tostring(#wfs), tostring(#(viewing_wf.tracks or {})), tostring(#stages), tostring(#slants), catalog_default_model() or "" }
			for _, st in stages do
				table.insert(parts, `{st.id}:{st.name}:{st.kind}:{tostring(st.council == true)}:{st.quorum or "unanimous"}:{tostring(st.maxIterations)}:{tostring(st.loopTarget)}:{tostring(st.skipByDefault)}:{table.concat(stage_model_labels(st, nil), ",")}`)
			end
			for _, tr in (viewing_wf.tracks or {}) do
				for _, st in (tr.sdlcPipeline or {}) do
					table.insert(parts, `wf:{tr.id}:{st.id}:{tostring(st.council == true)}:{st.quorum or "unanimous"}:{tostring(st.maxIterations)}:{tostring(st.loopTarget)}:{tostring(st.skipByDefault)}:{table.concat(stage_model_labels(st, nil), ",")}`)
				end
			end
			for _, sl in slants do
				table.insert(parts, `sl:{sl.id}:{sl.name}:{sl.instructions or ""}:{sl.workflowId or ""}`)
			end
			return table.concat(parts, "|")
		end, function(): Node
			local stages = M.effective_pipeline(scope, pid, false)
			local slants = M.effective_slants(scope, pid, false)
			return ui.column {
				w_full = true,
				gap = "$space.4",
				PipelineLensBody(scope, pid, stages, slants, false),
				SlantsRoutingSection(scope, pid, stages, slants),
			}
		end, { w_full = true }),
		ui.text { "Review", heading = 2, weight = "$font.weight.semibold" },
		CompletionRulesFooter(scope, pid, rules_pid, false),
		props.review_controls,
	}
end

function M.SidebarLensView(props: {
	project_id: string,
	rules_project_id: string?,
	on_expand_matrix: () -> (),
}): Node
	ensure_model_catalog()
	local pid = props.project_id
	local rules_pid = props.rules_project_id or pid
	return ui.column {
		id = "project-sdlc-sidebar-lens",
		w_full = true,
		gap = "$space.2",
		IntakeStrip("project", pid, true),
		ds.Divider {},
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.1",
			ui.text { "SDLC Pipeline", text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.secondary" },
			ds.Button {
				id = "project-sdlc-expand-matrix",
				tone = "ghost",
				size = "xs",
				on_click = props.on_expand_matrix,
				ui.text { "Expand Matrix ↗", text_size = "$font.size.xs", color = "$accent" },
			},
		},
		ui.presence(function(): string
			local stages = M.effective_pipeline("project", pid, true)
			local slants = M.effective_slants("project", pid, true)
			local parts = { pid, active_lens:get(), tostring(#stages), tostring(#slants) }
			for _, st in stages do
				table.insert(parts, `{st.id}:{st.name}:{st.kind}:{tostring(st.maxIterations)}:{tostring(st.loopTarget)}:{tostring(st.skipByDefault)}:{table.concat(stage_model_labels(st, nil), ",")}`)
				for k, ov in (st.slantOverrides or {}) do
					table.insert(parts, `{k}={ov.mode}:{table.concat(stage_model_labels(st, ov), ",")}`)
				end
			end
			for _, sl in slants do
				table.insert(parts, `sl:{sl.id}`)
			end
			return table.concat(parts, "|")
		end, function(): Node
			local stages = M.effective_pipeline("project", pid, false)
			local slants = M.effective_slants("project", pid, false)
			return PipelineLensBody("project", pid, stages, slants, true)
		end, { w_full = true }),
		ds.Divider {},
		CompletionRulesFooter("project", pid, rules_pid, true),
	}
end

-- ---------------------------------------------------------------------------
-- Shared Modal Dialogs (mount once in shell / settings)
-- ---------------------------------------------------------------------------
function M.Dialogs(): Node
	return ui.div {
		ds.Dialog {
			open = matrix_open,
			title = function(): string
				local project = matrix_project:get()
				return if project then project.name else "SDLC Matrix"
			end,
			body = "Project SDLC & Models",
			width = 760,
			close_in_header = true,
			build = function(): Node
				local project = matrix_project:peek()
				return ui.div {
					id = "project-sdlc-matrix-workspace",
					w_full = true,
					if project then M.MatrixView {
						scope = "project",
						project_id = project.id,
						rules_project_id = project.rules_project_id,
					} else nil,
				}
			end,
		},
		completion_rules.Dialog(),
		ds.Dialog {
			open = note_open,
			title = function(): string return note_title:get() end,
			size = "md",
			confirm = {
				label = ui.t("common.save") :: any,
				on_click = function()
					if note_save then note_save(note_text:peek()) end
					note_open:set(false)
				end,
			},
			build = function(): Node
				return ds.TextArea {
					label = "When to use this slant",
					value = note_text, rows = 6, max_rows = 12, w_full = true, autofocus = true,
				}
			end,
		},
		ds.Dialog {
			open = loop_open,
			title = function(): string return loop_title:get() end,
			size = "sm",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					local n = tonumber(loop_count:get())
					return n == nil or n < 0 or n > 255 or n ~= math.floor(n)
				end,
				on_click = function()
					local n = tonumber(loop_count:peek())
					if save_loop and n then save_loop(n) end
					loop_open:set(false)
				end,
			},
			build = function(): Node
				return ds.TextField {
					id = "sdlc-loop-count",
					label = "Loop count",
					hint = "Enter 0 to remove the loop.",
					value = loop_count, w_full = true, autofocus = true,
				}
			end,
		},
		-- 1. Cell Editor Dialog
		ds.Dialog {
			open = cell_open,
			title = function(): string
				local sname = cell_stage_name:get()
				local sl = cell_slant_name:get()
				return if sl and sl ~= "" then `{sl} · {sname}` else `Default · {sname}`
			end,
			size = "md",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return not cell_quick_edit:get() and cell_mode:get() ~= "skip"
						and cell_model_assignments(cell_models:get(), cell_council:get()) == nil
				end,
				on_click = save_cell_dialog,
			},
			header_action = function()
				if cell_quick_edit:peek() or cell_stage_id:peek() == "implementation" then return nil end
				return ds.Checkbox {
					label = "Skip stage",
					value = function() return cell_mode:get() == "skip" end,
					on_change = function(skip) cell_mode:set(if skip then "skip" else "override") end,
				}
			end,
			build = function(): Node
				local epoch = cell_epoch:peek()
				local kind = cell_stage_kind:peek()
				if cell_quick_edit:peek() then
					return ui.column {
						id = "sdlc-stage-quick-edit",
						w_full = true, gap = "$space.3",
						ds.TextArea {
							label = "Stage instructions",
							value = cell_instructions, rows = 5, max_rows = 12, w_full = true, autofocus = true,
						},
						if kind == "check" then ds.TextArea {
							label = "CI commands",
							hint = "One command per line. Leave empty to use project CI commands.",
							value = cell_commands, rows = 4, max_rows = 8, w_full = true,
						} else nil,
					}
				end
				return ui.column {
					id = "sdlc-cell-dialog",
					w_full = true,
					gap = "$space.3",
					ui.presence(function(): string
						return `{epoch}|{cell_mode:get()}|{if cell_council:get() then "1" else "0"}|{tostring(#cell_models:get())}`
					end, function(): Node
						local m = cell_mode:peek()
						if m == "skip" then return ui.div {} end
						local list = cell_models:peek()
						local is_council = cell_council:peek()
						local pickers: { Node } = {}
						for i, slot in list do
							local idx = i
							table.insert(pickers, SlotPicker {
								row_id = `sdlc-cell-model-{epoch}-{idx}`,
								label = `Choose model for {cell_stage_name:peek()}`,
								initial = slot,
								unset_label = if idx > 1 then "Select model" else nil,
								on_change = function(cfg: ModelSlotConfig)
									local next_list = clone_slots(cell_models:peek())
									next_list[idx] = cfg
									cell_models:set(next_list)
								end,
								on_remove = if is_council and #list > 1
									then function()
										local next_list = clone_slots(cell_models:peek())
										table.remove(next_list, idx)
										cell_models:set(next_list)
									end
									else nil,
							})
						end
						return ui.column {
							w_full = true,
							gap = "$space.2",
							ui.row {
								w_full = true,
								items = "center",
								justify = "between",
								ui.text {
									if kind == "review" then "Reviewer model(s)" else "Model(s)",
									text_size = "$font.size.xs",
									color = "$text.secondary",
								},
								ui.row {
									items = "center",
									gap = "$space.2",
									ui.text {
										if kind == "work" then "Parallel planning" else "Council",
										text_size = "$font.size.xs",
										color = "$text.tertiary",
									},
									ds.Switch {
										value = cell_council,
										label = if kind == "work" then "Parallel planning" else "Council",
										on_change = function(on: boolean)
											if not on then
												local cur = clone_slots(cell_models:peek())
												if #cur > 1 then
													cell_models:set({ cur[1] })
												end
											end
										end,
									},
								},
							},
							ui.column { w_full = true, gap = "$space.1", pickers },
							if is_council
								then ds.Button {
									id = if kind == "review" then "sdlc-cell-add-council-model" else "sdlc-cell-add-model",
									tone = "secondary",
									size = "xs",
									on_click = function()
										local next_list = clone_slots(cell_models:peek())
										table.insert(next_list, {})
										cell_models:set(next_list)
									end,
									ui.text { if kind == "review" then "+ Add council reviewer" else "+ Add model" },
								}
								else nil,
							if kind ~= "work" and is_council then ds.Segmented {
								value = cell_quorum,
								options = {
									{ value = "unanimous", label = "Unanimous" },
									{ value = "majority", label = "Majority" },
									{ value = "anyApprove", label = "Any approval" },
								},
							} else nil,
						}
					end, { w_full = true }),
				}
			end,
		},

		-- 2. Add / Edit Stage Dialog
		ds.Dialog {
			open = stage_open,
			title = function(): string
				return if stage_edit_id:get() then "Edit SDLC stage" else "Add SDLC stage"
			end,
			size = "md",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(stage_name:get()) == ""
				end,
				on_click = save_stage_dialog,
			},
			build = function(): Node
				local is_edit = stage_edit_id:peek() ~= nil
				local preset_nodes: { Node } = {}
				if not is_edit then
					for _, p in tasks_store.SDLC_STAGE_PRESETS do
						local preset = p
						table.insert(preset_nodes, ui.button {
							id = `sdlc-preset-{preset.id}`,
							w_full = true,
							p = "$space.2",
							rounded = "$radius.md",
							bg = "#00000000",
							border = 1,
							border_color = "$border.subtle",
							cursor = "pointer",
							hover = { bg = "$hover", border_color = "$border.strong" },
							on_click = function()
								add_preset_stage(preset)
							end,
							ui.column {
								w_full = true,
								gap = "$space.1",
								ui.text { preset.name, text_size = "$font.size.xs", weight = "$font.weight.semibold", color = "$text.primary" },
								ui.text { preset.description, text_size = "$font.size.xs", color = "$text.tertiary", wrap = true },
							},
						})
					end
				end
				return ui.column {
					id = "sdlc-stage-dialog",
					w_full = true,
					gap = "$space.3",
					if not is_edit
						then ui.column {
							w_full = true,
							gap = "$space.1",
							ui.text { "Quick templates", text_size = "$font.size.xs", color = "$text.secondary" },
							preset_nodes,
							ds.Divider {},
						}
						else nil,
					ds.TextField {
						value = stage_name,
						label = "Stage name",
						placeholder = "e.g. Perf Benchmark",
						w_full = true,
						autofocus = is_edit,
					},
					ds.TextArea {
						label = "Instructions",
						value = stage_instructions,
						rows = 3,
						max_rows = 8,
						w_full = true,
					},
					if is_edit and stage_edit_id:peek() ~= "implementation"
						then ds.Button {
							id = "sdlc-stage-delete",
							tone = "danger",
							size = "xs",
							on_click = delete_stage_dialog,
							ui.text { "Remove stage" },
						}
						else nil,
				}
			end,
		},

		-- 3. Add Slant Dialog
		ds.Dialog {
			open = slant_open,
			title = "Add task slant",
			size = "sm",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(slant_name:get()) == ""
				end,
				on_click = save_slant_dialog,
			},
			build = function(): Node
				return ui.column {
					id = "sdlc-slant-dialog",
					w_full = true,
					gap = "$space.3",
					ui.text {
						"Define when to use this slant and which workflow it maps to.",
						text_size = "$font.size.xs",
						color = "$text.tertiary",
						wrap = true,
					},
					ds.TextField {
						value = slant_name,
						label = ui.t("shell.workspace.slant_name"),
						placeholder = "e.g. Mobile, Infra, Data",
						autofocus = true,
						w_full = true,
					},
					ds.TextArea {
						label = "Instructions",
						placeholder = "When to use this slant (optional)",
						value = slant_instructions,
						rows = 3,
						max_rows = 8,
						w_full = true,
					},
				}
			end,
		},

		-- 4. Chat Breakdown / Task Orchestrator Instructions Notepad Dialog
		ds.Dialog {
			open = rule_open,
			title = function(): string
				return if rule_kind:get() == "chat_breakdown"
					then "Chat Breakdown instructions"
					else "Task Orchestrator instructions"
			end,
			size = "md",
			confirm = {
				label = ui.t("common.save") :: any,
				on_click = save_instructions_dialog,
			},
			build = function(): Node
				return ui.column {
					id = "sdlc-rule-notepad-dialog",
					w_full = true,
					gap = "$space.3",
					ds.TextArea {
						value = rule_text,
						rows = 10,
						max_rows = 18,
						w_full = true,
						autofocus = true,
					},
					ds.Button {
						id = "sdlc-rule-notepad-reset",
						tone = "ghost",
						size = "xs",
						on_click = function()
							rule_text:set(if rule_kind:peek() == "chat_breakdown" then tasks_store.PRESETS.chat_breakdown else tasks_store.PRESETS.orchestrator)
						end,
						ui.text { locale.t("shell.workspace.reset_to_preset") },
					},
				}
			end,
		},
	}
end

return M
