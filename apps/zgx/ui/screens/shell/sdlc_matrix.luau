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
				table.insert(out, { id = s.id, name = s.name, instructions = s.instructions })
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

function M.effective_pipeline(scope: Scope, pid: string?, reactive: boolean): { SdlcStage }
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

local function mutate_pipeline(scope: Scope, pid: string?, mutator: ({ SdlcStage }) -> { SdlcStage })
	local cur = clone_stages(M.effective_pipeline(scope, pid, false))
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
			table.insert(cur, { id = s.id, name = s.name, instructions = s.instructions })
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
local matrix_mode = ui.persist("sdlc_settings_view_mode", "matrix" :: "matrix" | "lens")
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

local function cell_model_assignments(list: { ModelSlotConfig }, council: boolean): { ModelSlotConfig }?
	local out: { ModelSlotConfig } = {}
	local multiple = council and #list > 1
	for i, draft in list do
		local slot = clone_slot(draft)
		if type(slot.model) ~= "string" or slot.model == "" then
			if not multiple then
				continue
			end
			-- The first row displays the default until a model is explicitly chosen.
			-- Keep that model when the user adds other members to the council.
			local default = if i == 1 then catalog_default_model() else nil
			if not default then
				return nil
			end
			slot.model = default
			slot.harness = resolve_harness(default)
		end
		table.insert(out, slot)
		if not council then
			break
		end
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
	if not edit_id then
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

	return ui.row {
		id = props.row_id,
		w_full = true,
		gap = "$space.1",
		items = "center",
		ui.div {
			grow = 1,
			min_w = 0,
			ds.ModelPicker {
				label = props.label,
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
				icon = "trash-bin-minimalistic",
				label = ui.t("common.delete"),
				size = "sm",
				tone = "danger",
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
				ui.row {
					w_full = true,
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
				ui.row {
					w_full = true,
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
							ui.text { "Task Orchestrator", text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
						},
						ui.text { "Routes & arranges tasks produced in chats (non-conversational).", text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
					},
					ui.row {
						items = "center",
						gap = "$space.1",
						shrink = 0,
						ui.div { w = 180, picker },
						instr_btn,
					},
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
			rounded = "$radius.full", bg = "$surface.overlay",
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
					cursor = "grab",
					label = `Drag {stage.name} to reorder`,
					on_drag = function(): any
						return { matrix = prefix, pid = pid, kind = "stage", id = stage.id }
					end,
					on_drag_end = function() matrix_drop:set(nil) end,
					drag_preview = function(): Node
						return ui.text { stage.name, color = "$text.primary", bg = "$surface.overlay" }
					end,
					ds.Icon { name = "grip", size = 16, color = "$text.tertiary" },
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
					disabled = #stages <= 1,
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

	local selected_id = lens_selected_stage:get()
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
						`{idx}. {stage.name}`,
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
						disabled = #stages <= 1,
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

	local spine = LensConnectedSpine {
		prefix = prefix,
		stages = stages,
		card_nodes = cards,
		add_button = add_stage_btn,
		compact = compact,
	}

	if compact or not selected_stage then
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

	local sel = selected_stage :: SdlcStage
	local sel_ov = if active_slant and sel.slantOverrides then sel.slantOverrides[string.lower(active_slant.id)] else nil
	local sel_models = if sel_ov and sel_ov.mode == "override" and sel_ov.models and #sel_ov.models > 0
		then sel_ov.models
		else sel.models
	local sel_multi = if sel_ov and sel_ov.mode == "override" and sel_ov.council ~= nil
		then sel_ov.council == true
		else (sel.council == true or #(sel_models or {}) > 1)
	local sel_loop = stage_loop_iters(sel)

	local function update_inspector_models(next_models: { ModelSlotConfig }, multi: boolean)
		mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
			for _, st in list do
				if st.id == sel.id then
					if active_slant then
						local key = string.lower(active_slant.id)
						local overrides: { [string]: SlantStageOverride } = st.slantOverrides or {}
						st.slantOverrides = overrides
						local cur_ov = overrides[key]
						overrides[key] = {
							mode = "override",
							models = next_models,
							council = multi,
							commands = if cur_ov then cur_ov.commands else st.commands,
							instructions = if cur_ov then cur_ov.instructions else nil,
						}
					else
						st.models = next_models
						st.council = multi
					end
				end
			end
			return list
		end)
	end

	local inspector_pickers: { Node } = {}
	local display_models = if #(sel_models or {}) > 0 then clone_slots(sel_models) else ({ {} } :: { ModelSlotConfig })
	for i, slot in display_models do
		local m_idx = i
		table.insert(inspector_pickers, SlotPicker {
			row_id = `{prefix}-lens-inspector-{sel.id}-{m_idx}`,
			initial = slot,
			on_change = function(cfg: ModelSlotConfig)
				local next_list = clone_slots(display_models)
				next_list[m_idx] = cfg
				update_inspector_models(next_list, sel_multi or #next_list > 1)
			end,
			on_remove = if #display_models > 1
				then function()
					local next_list = clone_slots(display_models)
					table.remove(next_list, m_idx)
					update_inspector_models(next_list, #next_list > 1)
				end
				else nil,
		})
	end

	local inspector = ui.div {
		id = `{prefix}-lens-inspector`,
		w = 320,
		shrink = 0,
		ds.Settings.Group {
			ui.column {
				w_full = true,
				p = "$space.4",
				gap = "$space.3",
				ui.row {
					w_full = true,
					items = "center",
					justify = "between",
					gap = "$space.2",
					ui.column {
						min_w = 0,
						gap = "$space.1",
						ui.text { sel.name, text_size = "$font.size.sm", weight = "$font.weight.semibold", truncate = true },
						ui.text {
							if active_slant then `Slant: {active_slant.name}` else "Default pipeline stage",
							text_size = "$font.size.xs",
							color = "$text.secondary",
						},
					},
					ds.Button {
						tone = "ghost",
						size = "xs",
						on_click = function()
							open_cell_dialog(scope, pid, sel, active_slant)
						end,
						ui.text { "Edit details", text_size = "$font.size.xs" },
					},
				},
				ds.Settings.Rule(),
				if sel.kind == "check"
					then ui.column {
						w_full = true,
						gap = "$space.2",
						ui.text { "CI check commands", text_size = "$font.size.xs", color = "$text.secondary" },
						ui.text {
							format_stage_summary(sel, sel_ov),
							text_size = "$font.size.xs",
							color = "$text.primary",
							wrap = true,
						},
						ds.Button {
							tone = "secondary",
							size = "xs",
							on_click = function()
								open_cell_dialog(scope, pid, sel, active_slant)
							end,
							ui.text { "Edit check commands", text_size = "$font.size.xs" },
						},
					}
					else ui.column {
						w_full = true,
						gap = "$space.2",
						ui.text {
							if sel.kind == "review" then "Reviewer models" else "Assigned models",
							text_size = "$font.size.xs",
							color = "$text.secondary",
						},
						ui.column { w_full = true, gap = "$space.1", inspector_pickers },
						ds.Button {
							id = `{prefix}-lens-inspector-add-model`,
							tone = "secondary",
							size = "xs",
							w_full = true,
							on_click = function()
								local next_list = clone_slots(display_models)
								table.insert(next_list, {})
								update_inspector_models(next_list, true)
							end,
							ui.text { "+ Add model", text_size = "$font.size.xs" },
						},
					},
				if sel_loop
					then ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						pt = "$space.1",
						ui.text { "Max loop retries", text_size = "$font.size.xs", color = "$text.secondary" },
						ui.row {
							items = "center",
							gap = "$space.1",
							ds.Button {
								tone = "secondary",
								size = "xs",
								disabled = sel_loop <= 1,
								on_click = function()
									mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
										for _, st in list do
											if st.id == sel.id then
												st.maxIterations = math.max(1, (sel_loop :: number) - 1)
											end
										end
										return list
									end)
								end,
								ui.text { "−", text_size = "$font.size.xs" },
							},
							ds.Badge { `↻ {sel_loop}`, tone = "accent", size = "sm" },
							ds.Button {
								tone = "secondary",
								size = "xs",
								on_click = function()
									mutate_pipeline(scope, pid, function(list: { SdlcStage }): { SdlcStage }
										for _, st in list do
											if st.id == sel.id then
												st.maxIterations = (sel_loop :: number) + 1
											end
										end
										return list
									end)
								end,
								ui.text { "+", text_size = "$font.size.xs" },
							},
						},
					}
					else nil,
				ds.Settings.Rule(),
				ds.Button {
					id = `{prefix}-lens-inspector-remove-stage`,
					tone = "danger",
					size = "xs",
					w_full = true,
					disabled = #stages <= 1,
					on_click = function()
						remove_stage(scope, pid, sel.id)
					end,
					ui.text { "Remove stage", text_size = "$font.size.xs" },
				},
			},
		},
	}

	return ui.column {
		w_full = true,
		gap = "$space.3",
		ui.scroll_x {
			w_full = true,
			ui.row(pills),
		},
		ui.row {
			w_full = true,
			items = "start",
			gap = "$space.3",
			ui.div { grow = 1, min_w = 0, spine },
			inspector,
		},
	}
end

-- ---------------------------------------------------------------------------
-- Completion Gate & Rules Footer (native ds.Settings.Group in wide mode)
-- ---------------------------------------------------------------------------
local function CompletionRulesFooter(scope: Scope, pid: string?, rules_project_id: string?, compact: boolean): Node
	local prefix = if scope == "global" then "global" else "project"
	return ui.column {
		id = `{prefix}-task-rules`,
		w_full = true,
		gap = "$space.3",
		completion_rules.View(rules_project_id, compact),
		ds.Settings.Group {
			ui.row {
				id = `{prefix}-task-auto-queue`,
				w_full = true, p = "$space.3",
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
		},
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
local project_matrix_mode = ui.state("project_sdlc_matrix_mode", "matrix" :: "matrix" | "lens")

function M.open_matrix(id: string, name: string, rules_project_id: string)
	matrix_project:set({ id = id, name = name, rules_project_id = rules_project_id })
	project_matrix_mode:set("matrix")
	matrix_open:set(true)
end

function M.MatrixView(props: {
	scope: Scope,
	project_id: string?,
	rules_project_id: string?,
	project_name: string?,
	on_back: (() -> ())?,
}): Node
	ensure_model_catalog()
	local scope = props.scope
	local pid = props.project_id
	local rules_pid = props.rules_project_id or (if scope == "project" then pid else nil)
	local prefix = if scope == "global" then "global" else "project"
	local mode = if scope == "global" then matrix_mode else project_matrix_mode

	return ui.column {
		id = `{prefix}-sdlc-matrix-root`,
		w_full = true,
		gap = "$space.4",
		ui.row {
			id = `{prefix}-sdlc-mode-toggle`,
			w_full = true,
			items = "center",
			justify = "between",
			wrap = true,
			gap = "$space.2",
			ui.column {
				min_w = 0,
				gap = "$space.1",
				ui.text { "Pipeline", text_size = "$font.size.md", weight = "$font.weight.semibold" },
				ui.text {
					function() return if mode:get() == "matrix" then "Drag a stage by its grip. Connect a loop by dragging its circle to an earlier stage." else "Select a slant to see its stages in order and edit models or loop limits." end,
					text_size = "$font.size.xs",
					color = "$text.secondary",
					wrap = true,
				},
			},
			ds.Segmented {
				id = `{prefix}-sdlc-mode-segmented`,
				value = mode,
				label = "SDLC view mode",
				options = {
					{ value = "lens", label = "Pipeline Lens" },
					{ value = "matrix", label = "Matrix" },
				},
			},
		},
		IntakeStrip(scope, pid, false),
		ui.presence(function(): string
			local stages = M.effective_pipeline(scope, pid, true)
			local slants = M.effective_slants(scope, pid, true)
			local parts = { mode:get(), active_lens:get(), lens_selected_stage:get(), tostring(#stages), tostring(#slants), catalog_default_model() or "" }
			for _, st in stages do
				table.insert(parts, `{st.id}:{st.name}:{st.kind}:{tostring(st.maxIterations)}:{tostring(st.loopTarget)}:{tostring(st.skipByDefault)}:{table.concat(stage_model_labels(st, nil), ",")}:{#(st.onlySlants or {})}`)
				for k, ov in (st.slantOverrides or {}) do
					table.insert(parts, `{k}={ov.mode}:{table.concat(stage_model_labels(st, ov), ",")}`)
				end
			end
			for _, sl in slants do
				table.insert(parts, `sl:{sl.id}:{sl.name}:{sl.instructions or ""}`)
			end
			return table.concat(parts, "|")
		end, function(): Node
			local stages = M.effective_pipeline(scope, pid, false)
			local slants = M.effective_slants(scope, pid, false)
			if mode:peek() == "lens" then
				return PipelineLensBody(scope, pid, stages, slants, false)
			end
			return MatrixTable { scope = scope, pid = pid, stages = stages, slants = slants }
		end, { w_full = true }),
		CompletionRulesFooter(scope, pid, rules_pid, false),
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
			width = 1080,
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
				if cell_quick_edit:peek() then return nil end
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
					if is_edit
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
						"Slants start with the default pipeline. Choose models or skip stages in the Matrix.",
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
