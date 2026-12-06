--!strict
-- Project & Workspace Kanban Board, Dependency Graph, and 80/20 Focused Split View.
--   - Default view: 5-column Kanban board (Backlog, Todo, In progress, Needs You, Done)
--   - Top toolbar: Chat with Project Task Manager, Kanban <-> Dependency Graph switch,
--     thread filter, and `+ New task`.
--   - Focused view (on clicking any task): Left 20% single-layer Kanban column with
--     `< Layer >` switcher; Right 80% split view (Implement / Review / Group Chat +
--     Multi-Model Provider Logo Carousel | Configurable Outputs).

local ds = require("@ds")
local Menu = require("@ds/menu")
local people = require("@ds/people")
local status_ds = require("@ds/status")
local sessions = require("@account/sessions")
local tasks_store = require("@account/tasks")
local model_carousel = require("@ds/model_carousel")
local task_focus_view = require("@ds/task_focus_view")
local task_graph = require("@ds/task_graph")
local task_inspector = require("@ds/task_inspector")
local route = require("@app/screens/shell/route")
local view = require("@app/screens/shell/view")
local chat_store = require("@app/screens/chat/store")
local chat_shared = require("@app/screens/chat/shared")
local Dock = require("@app/screens/chat/dock")
local Header = require("@app/screens/shell/workspace_header")

local M = {}

local view_mode = ui.state("tasks_view_mode", "kanban" :: "kanban" | "graph")
local filter_thread = ui.state("tasks_filter_thread", false)
local filter_stage = ui.state("tasks_filter_stage", nil :: string?)
local filter_domain = ui.state("tasks_filter_domain", nil :: string?)
local filter_model = ui.state("tasks_filter_model", nil :: string?)
local legacy_orchestrators = ui.state("tasks_orchestrator_chats", {} :: { [string]: string })
local orchestrator_ids = ui.persist("project_orchestrator_ids", {} :: { [string]: string })
local opening_orchestrator = ui.state("opening_project_orchestrator", nil :: string?)
local show_create = ui.state("tasks_show_create", false)
local draft_title = ui.state("tasks_draft_title", "")
local draft_goal = ui.state("tasks_draft_goal", "")
local draft_paths = ui.state("tasks_draft_paths", "")
local settings_requested = false

local function resolve_project(fixed_project: string?): (string, string, string?)
	local s = sessions.now:get()
	local projects = s.projects or {}
	if fixed_project then
		for _, project in projects do
			if project.id == fixed_project then
				return project.repository or project.id, project.name, project.id
			end
		end
		return fixed_project, fixed_project, fixed_project
	end
	local active_override = tasks_store.active_project_id:get()
	if active_override and active_override ~= "" then
		for _, sp in projects do
			if sp.id == active_override or sp.repository == active_override then
				return sp.repository or sp.id, sp.name or active_override, sp.id
			end
		end
		return active_override, active_override, active_override
	end

	local tool_pid = view.tool_project:get()
	if tool_pid and tool_pid ~= "" then
		for _, sp in projects do
			if sp.id == tool_pid or sp.repository == tool_pid then
				return sp.repository or sp.id, sp.name or tool_pid, sp.id
			end
		end
	end

	local route_proj = route.project:get()
	if route_proj and route_proj.id ~= "" then
		for _, sp in projects do
			if sp.id == route_proj.id or sp.repository == route_proj.id then
				return sp.repository or sp.id, sp.name or route_proj.name or sp.id, sp.id
			end
		end
		return route_proj.id, route_proj.name or route_proj.id, route_proj.id
	end

	local active_chat = route.current:get().session
	for _, chat in (s.chats or {}) do
		if chat.id == active_chat and chat.project then
			for _, sp in projects do
				if sp.id == chat.project then
					return sp.repository or sp.id, sp.name or sp.id, sp.id
				end
			end
		end
	end

	local first_project = projects[1]
	if first_project then
		return first_project.repository or first_project.id, first_project.name or first_project.id, first_project.id
	end
	return "default", "Project", nil
end

local VALID_MARKS: { [string]: boolean } = {
	claude = true,
	openai = true,
	cursor = true,
	grok = true,
	devin = true,
	opencode = true,
	antigravity = true,
	pi = true,
	hermes = true,
	muse = true,
	["provider-anthropic"] = true,
	["provider-openai"] = true,
	["provider-openrouter"] = true,
	["provider-gemini"] = true,
	["provider-xai"] = true,
	["provider-deepseek"] = true,
	nvidia = true,
	moondream = true,
	cohere = true,
}

local PROVIDER_MARKS: { [string]: string } = {
	anthropic = "provider-anthropic",
	openai = "provider-openai",
	["openai-api"] = "provider-openai",
	codex = "provider-openai",
	google = "provider-gemini",
	gemini = "provider-gemini",
	xai = "grok",
	grok = "grok",
	openrouter = "provider-openrouter",
	deepseek = "provider-deepseek",
}

local function default_task_model(models: { any }): any
	for _, entry in models do
		if entry.default and entry.value then
			return entry
		end
	end
	return models[1]
end

local function resolve_task_manager_mark(pid: string?, session_project_id: string?): string
	local catalog = chat_store.catalog:get()
	local models = if type(catalog) == "table" and type(catalog.models) == "table" then catalog.models else {}

	local model = ""
	local harness = ""
	local direct_provider = ""

	local slot = tasks_store.task_manager_slot(pid, session_project_id)
	if slot then
		model = slot.model or ""
		harness = slot.harness or ""
	else
		local def_entry = default_task_model(models)
		if def_entry then
			model = def_entry.value or ""
			harness = def_entry.harness or ""
			if type(def_entry.provider) == "table" and type(def_entry.provider.id) == "string" then
				direct_provider = def_entry.provider.id
			end
		else
			local session = chat_store.session:get()
			if session then
				model = session.model or ""
				harness = session.harness or ""
			end
		end
	end

	if direct_provider ~= "" then
		local mark = PROVIDER_MARKS[string.lower(direct_provider)]
		if mark then
			return mark
		end
	end

	if model ~= "" then
		for _, entry in models do
			if entry.value == model and (harness == "" or entry.harness == harness) and type(entry.provider) == "table" and type(entry.provider.id) == "string" then
				local mark = PROVIDER_MARKS[string.lower(entry.provider.id)]
				if mark then
					return mark
				end
			end
		end
	end

	local family = string.lower(model)
	if string.find(family, "grok", 1, true) then
		return "grok"
	elseif string.find(family, "claude", 1, true) then
		return "provider-anthropic"
	elseif string.find(family, "gemini", 1, true) then
		return "provider-gemini"
	elseif string.find(family, "gpt", 1, true) or string.find(family, "codex", 1, true) then
		return "provider-openai"
	elseif string.find(family, "deepseek", 1, true) then
		return "provider-deepseek"
	end

	if harness ~= "" then
		local mapped = PROVIDER_MARKS[string.lower(harness)]
		if mapped then
			return mapped
		end
		local mark = model_carousel.harness_to_mark(harness)
		if VALID_MARKS[mark] or string.sub(mark, 1, 4) == "acp." then
			return mark
		end
	end
	return ""
end

local function task_manager_provider_icon(resolve: () -> (string, string, string?)): Node
	return ui.presence(function(): string
		local pid, _, session_project_id = resolve()
		return resolve_task_manager_mark(pid, session_project_id)
	end, function(mark: string): Node
		if mark == "" then
			return ds.Icon { name = "bot", size = 14 }
		end
		return ui.div {
			id = `tasks-provider-{mark}`,
			ds.Mark { name = mark, size = 14, bare = true },
		}
	end, { w = 14, h = 14, shrink = 0 })
end

local LANE_EMPTY: { [string]: { icon: string, title: string, hint: string } } = {
	backlog = {
		icon = "inbox",
		title = "Backlog is clear",
		hint = "Proposed subtasks waiting to be queued appear here.",
	},
	todo = {
		icon = "checklist",
		title = "Nothing queued",
		hint = "Approved tasks ready to run appear here.",
	},
	in_progress = {
		icon = "action-play",
		title = "No active runs",
		hint = "Tasks currently implementing or verifying show here.",
	},
	needs_you = {
		icon = "bell",
		title = "Nothing waiting on you",
		hint = "Reviews, decisions, and blocked items surface here.",
	},
	done = {
		icon = "check-circle",
		title = "No completed tasks",
		hint = "Finished tasks for this project land here.",
	},
}

local function lane_empty_state(layer_key: string): Node
	local def = LANE_EMPTY[layer_key] or {
		icon = "inbox",
		title = "No tasks",
		hint = "Tasks in this stage will appear here.",
	}
	return ui.column {
		w_full = true,
		items = "center",
		justify = "center",
		py = "$space.6",
		px = "$space.3",
		gap = "$space.2",
		ui.row {
			w = 32,
			h = 32,
			shrink = 0,
			aria_hidden = true,
			items = "center",
			justify = "center",
			rounded = "$radius.lg",
			bg = "$surface.raised",
			border = 1,
			border_color = "$border.subtle",
			color = "$text.tertiary",
			ds.Icon { name = def.icon :: any, size = 15 },
		},
		ui.column {
			w_full = true,
			items = "center",
			gap = "$space.1",
			ui.text {
				def.title,
				align = "center",
				text_size = "$font.size.xs",
				weight = "$font.weight.medium",
				color = "$text.secondary",
				wrap = true,
			},
			ui.text {
				def.hint,
				align = "center",
				text_size = "$font.size.xs",
				color = "$text.tertiary",
				wrap = true,
			},
		},
	}
end

local active_chats = ui.computed(function(): { sessions.Chat }
	local chats: { sessions.Chat } = {}
	for _, chat in sessions.now:get().chats do
		if chat.status == "working" then
			table.insert(chats, chat)
		end
	end
	return chats
end)

function M.count(): string
	local pool = tasks_store.pool:get()
	local n = #(pool.tasks or {}) + #active_chats:get()
	return if sessions.state:get() == "ready" then tostring(n) else "—"
end

function M.selected(): boolean
	return view.destination:get() == "tasks" and route.current:get().name ~= "settings"
end

local function select_task(t: tasks_store.ProjectTask)
	tasks_store.active_layer:set(tasks_store.kanban_layer_of(t))
	tasks_store.selected_task_id:set(t.id)
end

local function project_record_of(session_project_id: string?): sessions.Project?
	if not session_project_id or session_project_id == "" then
		return nil
	end
	for _, sp in (sessions.now:get().projects or {}) do
		if sp.id == session_project_id then
			return sp
		end
	end
	return nil
end

local function peek_project_record(session_project_id: string?): sessions.Project?
	if not session_project_id or session_project_id == "" then
		return nil
	end
	for _, sp in (sessions.now:peek().projects or {}) do
		if sp.id == session_project_id then
			return sp
		end
	end
	return nil
end

local function find_orchestrator_chat(project_id: string): sessions.Chat?
	local known_id = orchestrator_ids:peek()[project_id]
	local legacy_id = legacy_orchestrators:peek()[project_id]
	local stable_id = "project-orchestrator-" .. project_id
	local listed = sessions.now:peek()
	for _, id in { known_id, stable_id, legacy_id } do
		if id then
			for _, list in { listed.chats, listed.archived or {} } do
				for _, chat in list do
					if chat.id == id and chat.project == project_id then
						return chat
					end
				end
			end
		end
	end
	return nil
end

local function resolve_orchestrator_slot(
	project: sessions.Project,
	slot_override: any?
): (string?, string?, string?, string?, boolean?, { [string]: string }?)
	local slot: any = nil
	if type(slot_override) == "table" and ((type(slot_override.model) == "string" and slot_override.model ~= "") or (type(slot_override.harness) == "string" and slot_override.harness ~= "")) then
		slot = slot_override
	else
		slot = tasks_store.task_manager_slot(project.repository or project.id, project.id)
			or default_task_model(chat_store.catalog:peek().models)
	end
	if type(slot) ~= "table" then
		return nil, nil, nil, nil, nil, nil
	end
	local raw = if type(slot.model) == "string" and slot.model ~= "" then slot.model elseif type(slot.value) == "string" and slot.value ~= "" then slot.value else nil
	local harness = if type(slot.harness) == "string" and slot.harness ~= "" then slot.harness else nil
	local raw_model: string? = raw
	local full_model: string? = raw
	if raw then
		local prefix, name = raw:match("^([^/]+)/(.+)$")
		if prefix and name then
			harness = harness or prefix
			raw_model = name
			full_model = if harness == prefix then `{harness}/{name}` else raw
		elseif harness then
			raw_model = raw
			full_model = `{harness}/{raw}`
		end
	end
	local effort = if type(slot.effort) == "string" and slot.effort ~= "" then slot.effort else nil
	local fast = if type(slot.fast) == "boolean" then slot.fast else nil
	local options = if type(slot.options) == "table" then slot.options :: { [string]: string } else nil
	return harness, raw_model, full_model, effort, fast, options
end

local function apply_orchestrator_config(chat_id: string, project: sessions.Project, slot_override: any?)
	local harness, _, full_model, effort, fast, options = resolve_orchestrator_slot(project, slot_override)
	if (not harness or harness == "") and (not full_model or full_model == "") then
		return
	end
	local all_picks = chat_shared.picks:peek()
	if all_picks[chat_id] ~= nil then
		local next_picks = table.clone(all_picks)
		next_picks[chat_id] = nil
		chat_shared.picks:set(next_picks)
	end
	local patch: { [string]: any } = {
		harness = harness,
		model = full_model,
		effort = effort,
		fast = fast,
		options = options,
	}
	chat_store.configure(chat_id, patch)
end

function M.sync_orchestrator_model(project_id: string?, slot_override: any?)
	if project_id ~= nil then
		local project = peek_project_record(project_id)
		local chat = find_orchestrator_chat(project_id)
		if project and chat then
			apply_orchestrator_config(chat.id, project, slot_override)
		end
		return
	end
	local proj_prefs = tasks_store.project_model_prefs:peek()
	for _, p in (sessions.now:peek().projects or {}) do
		local entry = if type(proj_prefs) == "table" then proj_prefs[p.id] else nil
		local slot = if type(entry) == "table" and type(entry.slots) == "table" then entry.slots.orchestrator else nil
		local has_override = type(slot) == "table"
			and ((type(slot.model) == "string" and slot.model ~= "") or (type(slot.harness) == "string" and slot.harness ~= ""))
		if not has_override then
			local chat = find_orchestrator_chat(p.id)
			if chat then
				apply_orchestrator_config(chat.id, p, slot_override)
			end
		end
	end
end

function M.open_orchestrator(project_id: string, show_board: boolean?)
	local project = project_record_of(project_id)
	if not project or opening_orchestrator:peek() then
		return
	end

	local known_id = orchestrator_ids:peek()[project_id]
	local stable_id = "project-orchestrator-" .. project_id
	local function open(id: string)
		orchestrator_ids:set_key(project_id, id)
		ui.batch(function()
			view.destination:set("home")
			view.project_popup:set(nil)
			route.return_to_chat()
			route.open_session(id)
		end)
		if show_board then
			-- The tools pane belongs to the new route once the navigation settles.
			ui.after(0, function()
				if view.destination:peek() == "home" and route.chat:peek().session == id then
					require("@app/screens/panel").open_taskboard(id, project_id)
				end
			end)
		end
	end

	local existing = find_orchestrator_chat(project_id)
	if existing then
		if tasks_store.task_manager_slot(project.repository or project_id, project_id) ~= nil or existing.model == nil or existing.model == "" then
			apply_orchestrator_config(existing.id, project, nil)
		end
		open(existing.id)
		return
	end

	-- A stable id lets any device reopen the same chat, including on retries.
	local id = known_id or (if #stable_id <= 64 and stable_id:match("^[a-zA-Z0-9%-]+$") then stable_id else chat_store.new_id())
	orchestrator_ids:set_key(project_id, id)
	local harness, raw_model, full_model, effort, fast, options = resolve_orchestrator_slot(project, nil)
	opening_orchestrator:set(project_id)
	local source_route = route.current:peek()
	local source_destination = view.destination:peek()
	sessions.create {
		id = id,
		project = project_id,
		device = project.device,
		cwd = project.path,
		title = "Project Orchestrator",
		config = if harness and harness ~= "" then { harness = harness, model = raw_model, reasoning = effort, sandbox = "workspace-write" } else nil,
	}:after(function(created: string)
		opening_orchestrator:set(nil)
		if fast == true or (type(options) == "table" and next(options) ~= nil) then
			chat_store.configure(created, {
				harness = harness,
				model = full_model,
				effort = effort,
				fast = fast,
				options = options,
			})
		end
		local current = route.current:peek()
		if current.name == source_route.name and current.session == source_route.session
			and current.project == source_route.project and current.page == source_route.page
			and view.destination:peek() == source_destination
		then
			open(created)
		end
	end, function(err: any)
		opening_orchestrator:set(nil)
		ds.toast.show { title = "Could not open Project Orchestrator", body = tostring(err), tone = "danger" }
	end)
end

local function any_filter_active(): boolean
	return filter_thread:get()
		or filter_stage:get() ~= nil
		or filter_domain:get() ~= nil
		or filter_model:get() ~= nil
end

local function clear_filters()
	ui.batch(function()
		filter_thread:set(false)
		filter_stage:set(nil)
		filter_domain:set(nil)
		filter_model:set(nil)
	end)
end

local function sorted_keys(set: { [string]: boolean }): { string }
	local list: { string } = {}
	for k in set do
		table.insert(list, k)
	end
	table.sort(list, function(a: string, b: string): boolean
		return string.lower(a) < string.lower(b)
	end)
	return list
end

local function filter_menu(): Node
	local opened = ui.use_state(false)
	local anchor = Header.button("tasks-filter-menu", "Filter tasks", "filter", function()
		opened:toggle()
	end, function(): boolean
		return opened:get() or any_filter_active()
	end)
	return ui.popover(Menu.panel {
		open = opened,
		anchor = anchor,
		placement = { side = "bottom", align = "end", offset = 6 },
		w = 264,
		ui.column {
			id = "tasks-filter-choices",
			w_full = true,
			gap = 0,
			ui.presence(function(): string
				local pool = tasks_store.pool:get()
				local parts = {
					if filter_thread:get() then "1" else "0",
					filter_stage:get() or "",
					filter_domain:get() or "",
					filter_model:get() or "",
				}
				for _, t in (pool.tasks or {}) do
					table.insert(parts, `{t.id}:{tostring(t.updatedAt or 0)}`)
				end
				return table.concat(parts, "|")
			end, function(): Node
				local pool = tasks_store.pool:peek()
				local domain_set: { [string]: boolean } = {}
				local model_set: { [string]: boolean } = {}
				for _, t in (pool.tasks or {}) do
					domain_set[tasks_store.domain_label(t.domain)] = true
					for _, c in tasks_store.candidates_of(t) do
						if c.model and c.model ~= "" then
							model_set[c.model] = true
						end
					end
				end
				local cur_domain = filter_domain:peek()
				if cur_domain and cur_domain ~= "" then
					domain_set[cur_domain] = true
				end
				local cur_model = filter_model:peek()
				if cur_model and cur_model ~= "" then
					model_set[cur_model] = true
				end
				local domains = sorted_keys(domain_set)
				local models = sorted_keys(model_set)

				local stage_rows: { Node } = {}
				for _, layer in tasks_store.KANBAN_LAYERS do
					table.insert(stage_rows, Menu.Row {
						id = `tasks-filter-stage-{layer.key}`,
						label = layer.title,
						lead = ui.div {
							w = "$zeron.menu.glyph.box",
							h = "$zeron.menu.glyph.box",
							shrink = 0,
							items = "center",
							justify = "center",
							ui.div { w = 7, h = 7, rounded = "$radius.full", bg = layer.color, shrink = 0 },
						},
						checked = function(): boolean
							return filter_stage:get() == layer.key
						end,
						on_click = function()
							filter_stage:set(if filter_stage:peek() == layer.key then nil else layer.key)
						end,
					})
				end

				local domain_rows: { Node } = {}
				if #domains == 0 then
					table.insert(domain_rows, Menu.Row {
						bare = true,
						disabled = true,
						label = "No domains yet",
					})
				else
					for _, dom in domains do
						table.insert(domain_rows, Menu.Row {
							bare = true,
							label = dom,
							checked = function(): boolean
								return filter_domain:get() == dom
							end,
							on_click = function()
								filter_domain:set(if filter_domain:peek() == dom then nil else dom)
							end,
						})
					end
				end

				local model_rows: { Node } = {}
				if #models == 0 then
					table.insert(model_rows, Menu.Row {
						bare = true,
						disabled = true,
						label = "No models yet",
					})
				else
					for _, mod in models do
						table.insert(model_rows, Menu.Row {
							bare = true,
							label = mod,
							checked = function(): boolean
								return filter_model:get() == mod
							end,
							on_click = function()
								filter_model:set(if filter_model:peek() == mod then nil else mod)
							end,
						})
					end
				end

				local dynamic_sections = ui.column {
					w_full = true,
					gap = 0,
					Menu.Group {
						heading = "Domain",
						table.unpack(domain_rows),
					},
					Menu.Rule {},
					Menu.Group {
						heading = "Model",
						table.unpack(model_rows),
					},
				}

				return ui.column {
					w_full = true,
					gap = 0,
					Menu.Group {
						heading = "Stage",
						table.unpack(stage_rows),
					},
					Menu.Rule {},
					if #domains + #models > 8
						then ui.scroll {
							w_full = true,
							h = 220,
							overscroll = "contain",
							dynamic_sections,
						}
						else dynamic_sections,
					Menu.Rule {},
					Menu.Group {
						heading = "Thread",
						Menu.Row {
							id = "tasks-filter-thread",
							icon = "chat-round-line",
							label = "Current thread only",
							checked = filter_thread,
							on_click = function()
								filter_thread:set(not filter_thread:peek())
							end,
						},
					},
					ui.show(any_filter_active, ui.column {
						w_full = true,
						gap = 0,
						Menu.Rule {},
						Menu.Group {
							Menu.Row {
								id = "tasks-filter-clear",
								icon = "close",
								label = "Clear filters",
								on_click = function()
									clear_filters()
									opened:set(false)
								end,
							},
						},
					}),
				}
			end, { w_full = true }),
		},
	})
end

local function candidate_logos_row(cands: { tasks_store.CandidateEntry }, compact: boolean): Node?
	if #cands == 0 then
		return nil
	end
	local size = if compact then 18 else 22
	local max_show = 3
	local shown = math.min(#cands, max_show)
	if #cands == max_show + 1 then
		shown = #cands
	end
	local rest = #cands - shown
	local overlap = math.floor(size * 0.3)
	local cut = { x = size - overlap + size / 2, r = size / 2 + 1.5 }
	local marks: { Node } = {}
	for i = 1, shown do
		local c = cands[i]
		local held: { [any]: any } = {
			w = size,
			h = size,
			shrink = 0,
			rounded = "$radius.full",
			overflow = "hidden",
			items = "center",
			justify = "center",
			bg = "$surface.sunken",
			border = 1,
			border_color = "$border.subtle",
			color = "$text.primary",
			ds.AgentMark {
				label = c.model,
				mark = model_carousel.harness_to_mark(c.harness),
				seed = c.harness,
				size = math.floor(size * 0.58),
				bare = true,
			},
		}
		if #cands > 1 and (i < shown or rest > 0) then
			people.cut_into(held, size, cut)
		end
		table.insert(marks, ui.div {
			shrink = 0,
			ml = if i == 1 then 0 else ui.raw(-overlap, "marks overlap by a third, as faces do"),
			ui.column(held),
		})
	end
	if rest > 0 then
		table.insert(marks, ui.div {
			shrink = 0,
			ml = ui.raw(-overlap, "marks overlap by a third, as faces do"),
			ui.row {
				w = size,
				h = size,
				rounded = "$radius.full",
				bg = "$surface.sunken",
				border = 1,
				border_color = "$border.subtle",
				items = "center",
				justify = "center",
				ui.text {
					`+{rest}`,
					literal = true,
					text_size = "$font.size.xs",
					weight = "$font.weight.medium",
					color = "$text.secondary",
					tabular = true,
				},
			},
		})
	end
	return ui.row {
		shrink = 0,
		items = "center",
		table.unpack(marks),
	}
end

local function task_status_dot_color(sk: string): string
	if sk == "failed" then
		return "$zeron.status.failed"
	elseif sk == "needsDecision" or sk == "needsHumanReview" then
		return "$zeron.status.approval"
	elseif sk == "completed" then
		return "$zeron.status.done"
	elseif sk == "inProgress" or sk == "verifyingCi" or sk == "inReview" then
		return "$zeron.status.working"
	elseif sk == "queued" or sk == "pendingTriage" then
		return "$zeron.status.input"
	end
	return "$text.tertiary"
end

local function task_card_action(
	t: tasks_store.ProjectTask,
	sk: string,
	cand_count: number,
	dep_count: number,
	from_here: boolean,
	compact: boolean
): (string?, string)
	if sk == "failed" then
		return "Failed", "$zeron.status.failed"
	elseif sk == "needsDecision" then
		return "Decision", "$zeron.status.approval"
	elseif sk == "needsHumanReview" then
		return (if cand_count > 1 then `Compare {cand_count}` else "Review"), "$zeron.status.approval"
	elseif sk == "verifyingCi" then
		return "Verifying CI", "$text.secondary"
	elseif sk == "inReview" then
		return "In review", "$text.secondary"
	elseif sk == "inProgress" and cand_count > 1 then
		local done_count = 0
		for _, att in (t.attempts or {}) do
			local att_status = if type(att.status) == "string" then string.lower(att.status) else ""
			if att_status == "completed" or att_status == "done" or att_status == "passed" or att_status == "ready" then
				done_count += 1
			end
		end
		return (if done_count > 0 then `{done_count}/{cand_count} done` else `{cand_count} running`), "$text.secondary"
	elseif sk == "completed" and cand_count > 1 then
		return "Selected", "$zeron.status.done"
	elseif dep_count > 0 then
		return (if dep_count == 1 then "1 dep" else `{dep_count} deps`), "$text.tertiary"
	elseif from_here and not compact then
		return "This thread", "$text.secondary"
	end
	return nil, "$text.tertiary"
end

local function task_card(t: tasks_store.ProjectTask, active_chat_id: string?, compact: boolean, _narrow: (() -> boolean)?): Node
	local sk = tasks_store.status_kind(t)
	local from_here = active_chat_id ~= nil and t.originChatId == active_chat_id
	local dep_count = #(t.declaredDeps or {}) + #(t.managerDeps or {})
	local is_sel = tasks_store.selected_task_id:get() == t.id
	local cands = tasks_store.candidates_of(t)
	local action_label, action_color = task_card_action(t, sk, #cands, dep_count, from_here, compact)
	local raw_ts = t.updatedAt or t.createdAt
	local ts: number? = if type(raw_ts) == "number" and raw_ts > 0
		then (if raw_ts > 1e12 then math.floor(raw_ts / 1000) else raw_ts)
		else nil

	return ds.Surface {
		id = `task-card-{t.id}`,
		key = t.id,
		kind = "raised",
		interactive = true,
		selected = is_sel,
		w_full = true,
		p = if compact then "$space.2" else "$space.3",
		gap = "$space.2",
		on_click = function()
			select_task(t)
		end,
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.2",
			ui.div { w = 7, h = 7, rounded = "$radius.full", bg = task_status_dot_color(sk), shrink = 0 },
			candidate_logos_row(cands, compact),
		},
		ui.text {
			t.title,
			w_full = true,
			min_w = 0,
			text_size = if compact then "$font.size.xs" else "$font.size.sm",
			weight = "$font.weight.medium",
			color = "$text.primary",
			wrap = true,
		},
		if action_label ~= nil or ts ~= nil
			then ui.column {
				w_full = true,
				gap = "$space.2",
				ui.div { w_full = true, h = 1, shrink = 0, bg = "$zeron.inset.edge" },
				ui.row {
					w_full = true,
					items = "center",
					justify = "between",
					gap = "$space.2",
					if action_label
						then ui.text {
							action_label,
							min_w = 0,
							truncate = true,
							text_size = "$font.size.xs",
							weight = "$font.weight.medium",
							color = action_color,
						}
						else ui.div { grow = 1 },
					if ts
						then ui.text {
							function(): string
								return status_ds.ago(status_ds.since(ts))
							end,
							shrink = 0,
							tabular = true,
							text_size = "$font.size.xs",
							color = "$text.tertiary",
						}
						else nil,
				},
			}
			else nil,
	}
end

local function layer_index_of(key: string): number
	for i, layer in tasks_store.KANBAN_LAYERS do
		if layer.key == key then
			return i
		end
	end
	return 3 -- "in_progress"
end

local function kanban_column(layer: tasks_store.KanbanLayerDef, list: { tasks_store.ProjectTask }, active_chat: string?,
	hidden: () -> boolean, narrow: () -> boolean): Node
	local cards: { Node } = {}
	for _, t in list do
		table.insert(cards, task_card(t, active_chat, false, narrow))
	end
	return ui.column {
		key = layer.key,
		id = `kanban-column-{layer.key}`,
		hidden = hidden,
		grow = 1,
		basis = 0,
		min_w = 0,
		h_full = true,
		ui.row {
			w_full = true,
			shrink = 0,
			px = "$space.3",
			py = "$space.2",
			items = "center",
			justify = "between",
			gap = "$space.2",
			ui.row {
				items = "center",
				gap = "$space.2",
				min_w = 0,
				ui.div { w = 7, h = 7, rounded = "$radius.full", bg = layer.color, shrink = 0 },
				ui.text {
					string.upper(layer.title), min_w = 0, truncate = true,
					text_size = "$font.size.xs",
					weight = "$font.weight.semibold",
					color = "$text.secondary",
				},
			},
			ui.text {
				tostring(#list),
				text_size = "$font.size.xs",
				color = "$text.tertiary",
				tabular = true,
				shrink = 0,
			},
		},
		ui.div { w_full = true, h = 1, shrink = 0, bg = "$zeron.inset.edge" },
		ui.scroll {
			w_full = true,
			grow = 1,
			min_h = 0,
			if #cards > 0
				then ui.column { w_full = true, p = "$space.3", gap = "$space.2", table.unpack(cards) }
				else ui.column { w_full = true, p = "$space.3", lane_empty_state(layer.key) },
		},
	}
end

local function focused_layer_rail(
	layers_map: { [string]: { tasks_store.ProjectTask } },
	active_chat: string?,
	hidden: () -> boolean
): Node
	local total = #tasks_store.KANBAN_LAYERS
	local cur_key = tasks_store.active_layer:get()
	local idx = layer_index_of(cur_key)
	local layer = tasks_store.KANBAN_LAYERS[idx]
	local list = layers_map[layer.key] or {}
	local prev_idx = if idx == 1 then total else idx - 1
	local next_idx = if idx == total then 1 else idx + 1

	local cards: { Node } = {}
	for _, t in list do
		table.insert(cards, task_card(t, active_chat, true))
	end

	return ui.column {
		hidden = hidden,
		grow = 1,
		min_w = 220,
		max_w = 320,
		h_full = true,
		p = "$space.3",
		gap = "$space.2",
		-- `< In progress >` layer switcher header
		ui.row {
			w_full = true,
			shrink = 0,
			items = "center",
			justify = "between",
			gap = "$space.1",
			ds.IconButton {
				id = "kanban-layer-prev",
				icon = "alt-arrow-left",
				label = "Previous Kanban layer",
				size = "sm",
				tone = "quiet",
				on_click = function()
					tasks_store.active_layer:set(tasks_store.KANBAN_LAYERS[prev_idx].key)
				end,
			},
			ui.row {
				items = "center",
				gap = "$space.2",
				ui.div { w = 8, h = 8, rounded = "$radius.full", bg = layer.color, shrink = 0 },
				ui.text {
					layer.title,
					text_size = "$font.size.sm",
					weight = "$font.weight.semibold",
					color = "$text.primary",
				},
				ui.text {
					tostring(#list),
					text_size = "$font.size.xs",
					color = "$text.tertiary",
				},
			},
			ds.IconButton {
				id = "kanban-layer-next",
				icon = "alt-arrow-right",
				label = "Next Kanban layer",
				size = "sm",
				tone = "quiet",
				on_click = function()
					tasks_store.active_layer:set(tasks_store.KANBAN_LAYERS[next_idx].key)
				end,
			},
		},
		ui.scroll {
			w_full = true,
			grow = 1,
			min_h = 0,
			if #cards > 0
				then ui.column { w_full = true, gap = "$space.2", table.unpack(cards) }
				else lane_empty_state(layer.key),
		},
	}
end

local function task_focus(task: tasks_store.ProjectTask, task_project: string, project: sessions.Project?,
	outputs: { string }, compact: () -> boolean, visible: (() -> boolean)?, focus: task_focus_view.FocusState): Node
	local panel_state = require("@app/screens/panel/state")
	local function back()
		tasks_store.selected_task_id:set(nil)
	end
	local function reveal()
		view.destination:set("home")
		view.project_popup:set(nil)
		route.return_to_chat()
	end
	local function open_chat(id: string)
		reveal()
		route.open_session(id)
	end
	local function target(candidate: () -> tasks_store.CandidateEntry): string?
		local attempt = candidate().attempt
		local child = if attempt and attempt.childChatId then tostring(attempt.childChatId) else nil
		-- Worker subagents can have a transcript without appearing as a workspace chat.
		if child and Header.chat_project(child) then return child end
		return if task.originChatId ~= "" and task.originChatId ~= "manual" then task.originChatId else nil
	end
	local function context(candidate: () -> tasks_store.CandidateEntry)
		return { project = function() return project end, chat = function() return target(candidate) end, reveal = reveal }
	end
	local panel = require("@app/screens/panel")
	local output_kinds = if #outputs > 0 then outputs else tasks_store.DEFAULT_OUTPUTS
	local function output_key(cand: tasks_store.CandidateEntry): string
		return `workspace:task:{task_project}:{task.id}:{cand.id}`
	end
	return task_focus_view.SplitView {
		state = focus,
		task = task,
		project_id = task_project,
		split_tools = function(cand, side) return panel.split_tools(side, output_key(cand)) end,
		compact = compact,
		visible = visible,
		on_close = back,
		on_open_chat = open_chat,
		thread = function(chat)
			local slot = "task-focus-" .. chat
			local lanes = require("@app/screens/chat/lanes")
			ui.on_cleanup(function() lanes.watch(slot, nil) end)
			return require("@app/screens/chat/lane_tab").Tab {
				tab = { id = slot, kind = "side_chat", chat = chat, data = { parent = task.originChatId } },
			}
		end,
		chat_actions = function(candidate, layout, small)
			local ctx = context(candidate)
			local function more(): { any }
				local options: { any } = {
					{ value = "back", label = "Back to Kanban board", icon = "checklist", run = back },
					{ value = "outputs", label = if layout.outputs_open() then "Hide outputs" else "Show outputs",
						icon = "split-columns", run = layout.toggle_outputs },
				}
				local kind = tasks_store.status_kind(task)
				if kind ~= "completed" and kind ~= "cancelled" then
					table.insert(options, { value = "cancel-task", label = "Cancel task", icon = "close",
						run = function() tasks_store.cancel(task_project, task.id) end })
				end
				return options
			end
			local function terminal()
				layout.show_outputs()
				panel_state.open(output_key(candidate()), "terminal")
			end
			return ui.row {
				items = "center", shrink = 0, gap = "$zeron.space.hair",
				Header.switcher("task-focus-chat-switcher", nil, ctx),
				ui.presence(function() return if ctx.chat() then "chat" else "task" end, function(kind)
					if kind == "chat" then
						return Header.chat_actions("task-focus-chat", ctx.chat, nil, nil, small,
							function() return nil end, more, terminal)
					end
					return Header.menu("task-focus-chat-options", "More task options", "more-horizontal", more)
				end, { shrink = 0 }),
				Header.layout("task-focus-chat", layout.split,
					layout.move, layout.fill, layout.filled, layout.outputs_open, small),
				Header.button("task-focus-toggle-outputs", "Toggle outputs", "split-columns", layout.toggle_outputs, layout.outputs_open),
			}
		end,
		outputs = function(candidate, layout)
			return ui.presence(function()
				return candidate().id
			end, function(): Node
				local cand = candidate()
				local key = output_key(cand)
				local ctx = context(candidate)
				local function output_kind(tab: { kind: string, data: any }): string?
					return if tab.kind == "custom" or tab.data == "app_running" then tab.data else nil
				end
				local function open_output(kind: string, take_keys: boolean?): string
					local title, icon = task_focus_view.output_label_and_icon(kind)
					return panel_state.open(key, if kind == "app_running" then "browser" else "custom",
						{ title = title, icon = icon, data = kind }, take_keys)
				end
				if panel_state.sessions:peek()[key] == nil then
					local first: string? = nil
					ui.batch(function()
						for _, kind in output_kinds do
							local id = open_output(kind, false)
							first = first or id
						end
						panel_state.activate(key, first, false)
					end)
				end
				local function choices(): { any }
					local open = {}
					for _, tab in panel_state.of(key).tabs do
						local kind = output_kind(tab)
						if kind then open[kind] = true end
					end
					local items = {}
					for _, kind in output_kinds do
						if not open[kind] then
							local title, icon = task_focus_view.output_label_and_icon(kind)
							table.insert(items, {
								value = "output:" .. kind, label = title .. " (task tab)", icon = icon,
								run = function() open_output(kind) end,
							})
						end
					end
					return items
				end
				return panel.Panel {
					project = function() return project end,
					session = function(): any
						local id = ctx.chat()
						local attempt = candidate().attempt
						local child = attempt and attempt.childChatId
						if child and child ~= "" and attempt and attempt.worktreePath then
							return { id = tostring(child), cwd = attempt.worktreePath, device = if project then project.device else nil }
						end
						for _, chat in sessions.now:get().chats do
							if chat.id == id then return chat end
						end
						return nil
					end,
					workspace = true,
					visible = function()
						return (not visible or visible()) and layout.outputs_visible()
					end,
					grow = 1,
					host = {
						key = key,
						controls_id = "task-focus-tools",
						strip_id = "task-focus-outputs-header",
						close_label = "Close outputs pane",
						close = layout.toggle_outputs,
						move = layout.move,
						fill = layout.fill,
						filled = layout.filled,
						choices = choices,
						browser_context = function(tab: { data: any }): { show_services: boolean, session: () -> string? }?
							if tab.data ~= "app_running" then return nil end
							return {
								show_services = true,
								session = function()
									local attempt = candidate().attempt
									return if attempt and attempt.childChatId and attempt.childChatId ~= ""
										then tostring(attempt.childChatId) else ctx.chat()
								end,
							}
						end,
						draw = function(tab: { data: any, title: string? }): Node
							local attempt = candidate().attempt
							if tab.data == "diff" and project and project.git and attempt
								and attempt.worktreePath and attempt.childChatId
							then
								return panel.plugin_body {
									plugin = "git", plugin_kind = "git-changes", title = tab.title,
									data = { session = tostring(attempt.childChatId), scope = "branch" },
								}
							end
							return ui.scroll {
								w_full = true, grow = 1, min_h = 0,
								ui.column {
									w_full = true, px = "$space.2", py = "$space.2",
									task_focus_view.output_body(tab.data, task, candidate()),
								},
							}
						end,
					},
				}
			end, { w_full = true, grow = 1, min_h = 0 })
		end,
	}
end

function M.Workspace(project_id: string?, visible: (() -> boolean)?): Node
	local focus = task_focus_view.state()
	local board_width = ui.use_state(0)
	local first_column = ui.use_state(1)
	local total_columns = #tasks_store.KANBAN_LAYERS
	local column_count = ui.computed(function(): number
		local width = board_width:get()
		if width <= 0 or width >= 800 then return total_columns end
		return if width >= 330 then 2 else 1
	end)
	local visible_start = ui.computed(function(): number
		local count = column_count:get()
		return math.floor((first_column:get() - 1) / count) * count + 1
	end)
	local visible_end = ui.computed(function(): number
		return math.min(total_columns, visible_start:get() + column_count:get() - 1)
	end)
	local function narrow_column(): boolean
		return board_width:get() / (visible_end:get() - visible_start:get() + 1) < 210
	end
	local function page_columns(direction: number)
		first_column:set(math.clamp(visible_start:peek() + direction * column_count:peek(), 1, total_columns))
	end
	ui.effect(function()
		local stage = filter_stage:get()
		if stage then first_column:set(layer_index_of(stage)) end
	end)
	local function resolve(): (string, string, string?)
		return resolve_project(project_id)
	end
	local function project_tile_id(): string?
		local _, _, id = resolve()
		return id
	end
	local function project_name(): string
		local _, name = resolve()
		return name
	end
	local function compact_header(): boolean
		local width = board_width:get()
		return width > 0 and width < 166
	end
	local actions: { any } = {}
	if not project_id then
		table.insert(actions, {
			value = "chat-manager", label = "Open Project Orchestrator", icon = "chat-round-line",
			disabled = function(): boolean
				return project_record_of(project_tile_id()) == nil or opening_orchestrator:get() ~= nil
			end,
			run = function()
				local id = project_tile_id()
				if id then M.open_orchestrator(id, true) end
			end,
		})
	end
	table.insert(actions, { value = "view-kanban", label = "Kanban board", icon = "checklist",
		run = function() view_mode:set("kanban") end,
		lit = function() return view_mode:get() == "kanban" end,
	})
	table.insert(actions, { value = "view-graph", label = "Dependency graph", icon = "git-branch",
		run = function()
			tasks_store.selected_task_id:set(nil)
			view_mode:set("graph")
		end,
		lit = function() return view_mode:get() == "graph" end,
	})
	table.insert(actions, { value = "new-task", label = "New task", icon = "plus",
		run = function() show_create:toggle() end,
		lit = function() return show_create:get() end,
	})
	local function action_button(action: any): Node
		return ds.IconButton {
			id = `tasks-{action.value}`, label = action.label, icon = action.icon,
			w = 24, h = 24, size = "sm", tone = "normal", tooltip_side = "bottom",
			disabled = action.disabled, on_click = action.run, lit = action.lit,
		}
	end
	local buttons: { Node } = {}
	for _, action in actions do
		table.insert(buttons, action_button(action))
	end
	ui.effect(function()
		if not visible or visible() then
			local pid = resolve()
			pcall(tasks_store.watch, pid)
		end
	end)
	local cat = chat_store.catalog:peek()
	if cat and cat.state == "looking" and #(cat.models or {}) == 0 then
		pcall(chat_store.load_catalog)
	end
	if not settings_requested and (type(tasks_store.settings:peek()) ~= "table" or tasks_store.settings:peek().global == nil) then
		settings_requested = true
		local ok, req = pcall(tasks_store.load_settings)
		if ok and req and req.after then
			req:after(function() end, function() end)
		end
	end

	return ui.row {
		id = "active-tasks-workspace",
		w_full = true,
		h_full = true,
		gap = "$zeron.inset.gap",
		pointer_events = "auto",
		ui.column {
			id = "tasks-board-pane",
			grow = 3,
			basis = 0,
			min_w = 0,
			h_full = true,
			bg = "$zeron.inset.bg",
			border = 1,
			border_color = "$zeron.inset.edge",
			rounded = "$zeron.inset.radius",
			overflow = "hidden",
			pointer_events = "auto",
			on_resize = function(size) board_width:set(size.w) end,
			ui.row {
				id = "tasks-header",
				w_full = true,
				h = ui.raw(Dock.head(), "match chat pane header"),
				shrink = 0,
				items = "center",
				gap = "$space.1",
				px = "$space.2",
				bg = "$zeron.inset.bg",
				relative = true,
				pointer_events = "auto",
				ui.div {
					absolute = true,
					bottom = 0,
					left = 0,
					right = 0,
					h = 1,
					bg = "$zeron.inset.edge",
					pointer_events = "none",
				},
				ui.row {
					grow = 1,
					min_w = 0,
					items = "center",
					gap = "$space.1",
					ui.row {
						min_w = 0,
						items = "center",
						gap = "$zeron.space.hair",
						Header.project_label(project_tile_id, project_name, 220),
						Header.project_switcher("tasks-project-switcher", function(target)
							ui.batch(function()
								tasks_store.active_project_id:set(target.repository or target.id)
								tasks_store.selected_task_id:set(nil)
								view.project:set(target.id)
							end)
							if project_id and target.id ~= project_id then
								M.open_orchestrator(target.id, true)
							end
						end),
					},
					if not project_id then ui.show(function() return board_width:get() >= 320 end, Header.divider()) else nil,
					if not project_id then ui.show(function() return board_width:get() >= 320 end, Header.title(task_manager_provider_icon(resolve), ui.text {
						"Taskboard",
						text_size = "$font.size.sm",
						weight = "$font.weight.semibold",
						color = "$text.primary",
						shrink = 0,
					})) else nil,
				},
				ui.row {
					shrink = 0,
					items = "center",
					gap = "$zeron.space.hair",
					ui.row {
						shrink = 0, hidden = compact_header, items = "center", gap = "$zeron.space.hair",
						table.unpack(buttons, 1, #buttons - 1),
					},
					filter_menu(),
					ui.row { shrink = 0, hidden = compact_header, buttons[#buttons] },
					ui.show(compact_header, Header.menu("tasks-more-actions", "More Taskboard actions", "more-horizontal", function()
						local choices: { any } = {}
						for _, action in actions do
							local choice = table.clone(action)
							choice.disabled = action.disabled ~= nil and action.disabled()
							table.insert(choices, choice)
						end
						return choices
					end)),
				},
			},
		-- Body below header
		ui.column {
			w_full = true,
			grow = 1,
			min_h = 0,
			p = 0,
			gap = 0,
			-- Manual task creation drawer
			ui.presence(function(): string
				return if show_create:get() then "open" else ""
			end, function(state: string): Node
				if state == "" then
					return ui.div {}
				end
				return ui.column {
					w_full = true,
					shrink = 0,
					px = "$space.4",
					py = "$space.3",
					gap = "$space.3",
					ds.Surface {
						w_full = true,
						shrink = 0,
						p = function() return if board_width:get() < 600 then "$space.2" else "$space.4" end,
						gap = "$space.3",
						bg = "$surface.raised",
						border = 1,
						border_color = "$border.subtle",
						ui.text { "Create project task", text_size = "$font.size.sm", weight = "$font.weight.semibold", color = "$text.primary" },
						ds.TextField {
							placeholder = "Task title",
							value = draft_title,
						},
						ds.TextField {
							placeholder = "Goal & acceptance criteria",
							value = draft_goal,
						},
						ds.TextField {
							placeholder = "Expected paths (comma-separated, optional)",
							value = draft_paths,
						},
						ui.row {
							gap = "$space.2",
							flex_wrap = true,
							ds.Button {
								tone = "primary",
								size = "sm",
								on_click = function()
									local title = draft_title:peek()
									if title ~= "" then
										local paths: { string } = {}
										for part in string.gmatch(draft_paths:peek(), "[^,]+") do
											local trimmed = string.match(part, "^%s*(.-)%s*$") or ""
											if trimmed ~= "" then
												table.insert(paths, trimmed)
											end
										end
										local req = tasks_store.create(resolve(), {
											title = title,
											goal = draft_goal:peek(),
											expectedPaths = paths,
										}, route.current:peek().session)
										if req and req.after then
											req:after(function() end, function(err: any)
												ds.toast.show { title = "Could not create task", body = tostring(err), tone = "danger" }
											end)
										end
										draft_title:set("")
										draft_goal:set("")
										draft_paths:set("")
										show_create:set(false)
									end
								end,
								ui.text { "Queue task", text_size = "$font.size.xs" },
							},
							ds.Button {
								tone = "ghost",
								size = "sm",
								on_click = function() show_create:set(false) end,
								ui.text { "Cancel", text_size = "$font.size.xs" },
							},
						},
					},
					ui.div { w_full = true, h = 1, shrink = 0, bg = "$zeron.inset.edge" },
				}
			end, {
				w_full = true,
				shrink = 0,
				hidden = function(): boolean
					return not show_create:get()
				end,
			}),
			-- Open Task Manager conflicts
			ui.presence(function(): string
				local pool = tasks_store.pool:get()
				local ids: { string } = {}
				for _, c in (pool.conflicts or {}) do
					if c.status and c.status.kind == "open" then
						table.insert(ids, tostring(c.id))
					end
				end
				return table.concat(ids, "|")
			end, function(key: string): Node
				if key == "" then
					return ui.div {}
				end
				local pool = tasks_store.pool:peek()
				local cards: { Node } = {}
				for _, c in (pool.conflicts or {}) do
					if c.status and c.status.kind == "open" then
						table.insert(cards, task_inspector.ConflictCard { conflict = c, project_id = pool.projectId })
					end
				end
				if #cards == 0 then
					return ui.div {}
				end
				return ui.column {
					w_full = true,
					shrink = 0,
					px = "$space.4",
					py = "$space.3",
					gap = "$space.2",
					table.unpack(cards),
					ui.div { w_full = true, h = 1, shrink = 0, bg = "$zeron.inset.edge" },
				}
			end, {
				w_full = true,
				shrink = 0,
				hidden = function(): boolean
					local pool = tasks_store.pool:get()
					for _, c in (pool.conflicts or {}) do
						if c.status and c.status.kind == "open" then
							return false
						end
					end
					return true
				end,
			}),
			-- Main Body: 80/20 Focused Task View OR Full Kanban Board OR Dependency Graph
			ui.presence(function(): string
				local pool = tasks_store.pool:get()
				local active_chat = route.current:get().session or ""
				local mode = view_mode:get()
				local f_thread = if filter_thread:get() then "1" else "0"
				local f_stage = filter_stage:get() or ""
				local f_domain = filter_domain:get() or ""
				local f_model = filter_model:get() or ""
				local sel = tasks_store.selected_task_id:get() or ""
				local layer = if sel ~= "" then tasks_store.active_layer:get() else ""
				local parts = { pool.projectId or "", active_chat, mode, f_thread, f_stage, f_domain, f_model, sel, layer }
				for _, t in (pool.tasks or {}) do
					table.insert(parts, `{t.id}:{tasks_store.status_kind(t)}:{tostring(t.updatedAt or 0)}`)
				end
				return table.concat(parts, "|")
			end, function(): Node
				local pool = tasks_store.pool:peek()
				local active_chat = route.current:peek().session
				local f_thread = filter_thread:peek()
				local f_stage = filter_stage:peek()
				local f_domain = filter_domain:peek()
				local f_model = filter_model:peek()
				local filtered: { tasks_store.ProjectTask } = {}
				for _, t in (pool.tasks or {}) do
					local ok = true
					if f_thread and t.originChatId ~= active_chat then
						ok = false
					end
					if ok and f_stage and tasks_store.kanban_layer_of(t) ~= f_stage then
						ok = false
					end
					if ok and f_domain and tasks_store.domain_label(t.domain) ~= f_domain then
						ok = false
					end
					if ok and f_model then
						local matched = false
						for _, c in tasks_store.candidates_of(t) do
							if c.model == f_model or c.harness == f_model then
								matched = true
								break
							end
						end
						if not matched then
							ok = false
						end
					end
					if ok then
						table.insert(filtered, t)
					end
				end

				local layers_map: { [string]: { tasks_store.ProjectTask } } = {
					backlog = {},
					todo = {},
					in_progress = {},
					needs_you = {},
					done = {},
				}
				local sel_id = tasks_store.selected_task_id:peek()
				local sel_task: tasks_store.ProjectTask? = nil
				for _, t in filtered do
					local l = tasks_store.kanban_layer_of(t)
					table.insert(layers_map[l], t)
					if sel_id and t.id == sel_id then
						sel_task = t
					end
				end

				if sel_task then
					local cur_pid, _, cur_sp_id = resolve()
					local expected_outs = tasks_store.expected_outputs_for(cur_sp_id or cur_pid)
					return ui.row {
						w_full = true,
						grow = 1,
						min_h = 0,
						p = function() return if board_width:get() < 600 then "$space.2" else "$space.4" end,
						gap = "$space.3",
						items = "stretch",
						-- Left 20%: Single active Kanban layer with `< Layer >` switcher
						focused_layer_rail(layers_map, active_chat, function() return board_width:get() < 850 end),
						-- Right 80%: Focused Split View (Chat Threads | Outputs)
						ui.div {
							grow = 4,
							min_w = 0,
							h_full = true,
							task_focus(sel_task, if pool.projectId ~= "" then pool.projectId else cur_pid,
								project_record_of(cur_sp_id), expected_outs, function() return board_width:get() < 600 end, visible, focus),
						},
					}
				end

				if view_mode:peek() == "graph" then
					return ui.column {
						w_full = true,
						h_full = true,
						grow = 1,
						min_h = 0,
						task_graph.Graph {
							tasks = function() return filtered end,
							stacked = function() return board_width:get() < 420 end,
							on_select = function(t)
								select_task(t)
							end,
						},
					}
				end

				local cols: { Node } = {}
				for i, layer in tasks_store.KANBAN_LAYERS do
					local function outside_page(): boolean
						return i < visible_start:get() or i > visible_end:get()
					end
					table.insert(cols, kanban_column(layer, layers_map[layer.key], active_chat, outside_page, narrow_column))
					if i < total_columns then
						table.insert(cols, ui.div {
							key = `divider-{i}`,
							hidden = function()
								return outside_page() or i == visible_end:get()
							end,
							w = 1,
							h_full = true,
							shrink = 0,
							bg = "$zeron.inset.edge",
						})
					end
				end
				return ui.column {
					w_full = true,
					grow = 1,
					min_w = 0,
					min_h = 0,
					ui.show(function() return column_count:get() < total_columns end, ui.row {
						w_full = true, shrink = 0, items = "center", justify = "between", px = "$space.2",
						ds.IconButton {
							id = "kanban-page-prev", label = "Previous Kanban columns", icon = "alt-arrow-left",
							size = "sm", tone = "quiet",
							disabled = function() return visible_start:get() == 1 end,
							on_click = function() page_columns(-1) end,
						},
						ui.text {
							function()
								local first = visible_start:get()
								local last = visible_end:get()
								return if first == last then `Column {first} of {total_columns}`
									else `Columns {first}–{last} of {total_columns}`
							end,
							text_size = "$font.size.xs", color = "$text.secondary", min_w = 0, truncate = true,
						},
						ds.IconButton {
							id = "kanban-page-next", label = "Next Kanban columns", icon = "alt-arrow-right",
							size = "sm", tone = "quiet",
							disabled = function() return visible_end:get() == total_columns end,
							on_click = function() page_columns(1) end,
						},
					}),
					ui.row {
						w_full = true, grow = 1, min_w = 0, min_h = 0, items = "stretch",
						table.unpack(cols),
					},
				}
			end, { w_full = true, h_full = true, grow = 1, min_h = 0 }),
		},
		},
	}
end

return M
