-- Interactive project tools inside the Home sidebar: Tasks, Model settings,
-- Documents, Workflows, Commands, Sources, Pull requests, and project-scoped
-- archived chats.

local ds = require("@ds")
local locale = require("@ds/locale")
local sessions = require("@account/sessions")
local tasks_account = require("@account/tasks")
local route = require("@app/screens/shell/route")
local view = require("@app/screens/shell/view")
local boundary = require("@app/screens/shell/boundary")
local home_api = require("@app/screens/panel/home_api")
local toast = require("@ds/toast")
local motion = require("@ds/motion")
local sdlc_matrix = require("@app/screens/shell/sdlc_matrix")

local M = {}

export type TaskStatus = "needs_you" | "in_progress" | "not_started" | "done"
export type ProjectTask = { id: string, title: string, description: string, status: TaskStatus }
export type ProjectWorkflow = { id: string, name: string, instructions: string }
export type ProjectSource = { id: string, name: string, url: string }
export type ProjectSection = { id: string, name: string, item_ids: { string } }
export type ProjectDocFolder = { id: string, name: string }
export type ProjectDocument = { id: string, title: string, content: string, folder_id: string? }
export type ProjectDocsState = { folders: { ProjectDocFolder }, docs: { ProjectDocument } }
export type ModelSlotConfig = {
	harness: string?,
	model: string?,
	effort: string?,
	fast: boolean?,
	options: { [string]: string }?,
}
export type ModelSlant = {
	id: string,
	name: string,
	has_impl: boolean?,
	model: ModelSlotConfig?,
	review_mode: ReviewMode?,
	review_models: { ModelSlotConfig }?,
	impl_instructions: string?,
	review_instructions: string?,
}
export type ReviewMode = "independent" | "council"
export type ModelInstructions = {
	orchestrator: string?,
	implementation: string?,
	review: string?,
}
export type ModelPrefs = {
	queue_without_approval: boolean?,
	auto_merge: boolean?,
	slots: { [string]: ModelSlotConfig }?,
	slants: { ModelSlant }?,
	review_mode: ReviewMode?,
	review_models: { ModelSlotConfig }?,
	expected_outputs: { string }?,
	custom_output: string?,
	instructions: ModelInstructions?,
	output_rules: string?,
	merge_rules: string?,
}

local function chat_store(): any
	return boundary.load("@app/screens/chat/store")
end

local function panel_mod(): any
	return boundary.load("@app/screens/panel")
end

local function workspace_project(project_id: string?): sessions.Project?
	local id = project_id or view.tool_project:get()
	if not id then
		return nil
	end
	for _, p in sessions.projects:get() do
		if p.id == id then
			return p
		end
	end
	return nil
end

local function workspace_thread_id(project_id: string?): string?
	local p = workspace_project(project_id)
	if not p then
		return nil
	end
	local current = route.chat:get()
	if current.name == "session" and current.project == p.id then
		return current.session
	end
	local best: sessions.Chat? = nil
	for _, c in sessions.now:get().chats do
		if c.project == p.id and (best == nil or c.updated > (best :: sessions.Chat).updated) then
			best = c
		end
	end
	return if best then best.id else nil
end

local function next_id(prefix: string): string
	return `{prefix}-{os.time()}-{math.random(1000, 9999)}`
end

local function trim(s: string): string
	return string.match(s or "", "^%s*(.-)%s*$") or ""
end

local function project_repo(p: sessions.Project?): string?
	if not p then
		return nil
	end
	local repo = p.repository or p.github
	if repo and repo ~= "" then
		return repo
	end
	return nil
end

local function repo_web_url(repo: string, suffix: string?): string
	local base = if string.match(repo, "^https?://")
		then repo
		elseif string.find(repo, ".", 1, true) then `https://{repo}`
		else `https://github.com/{repo}`
	if suffix and not string.find(base, suffix, 1, true) then
		return base .. suffix
	end
	return base
end

local function has_github_pulls_page(): boolean
	local pages = ui.shared("plugins.pages", {} :: { any }):peek()
	for _, page in pages do
		if page.plugin == "github" and page.id == "pulls" then
			return true
		end
	end
	return false
end

local function open_github_pulls(p: sessions.Project?)
	if has_github_pulls_page() then
		route.plugin_page("github", "pulls")
		return
	end
	local repo = project_repo(p)
	if repo then
		ui.invoke("open_url", repo_web_url(repo, "/pulls"))
	end
end

-- Shared UI building blocks (reused by Settings in sidebar.luau).
function M.project_section(id: string, heading_key: string, actions: { Node }?, body: Node, inline: boolean?): Node
	local header_children: { [any]: any } = {
		id = `{id}-heading`,
		w_full = true,
		h = 28,
		shrink = 0,
		pl = "$space.1",
		gap = "$space.1",
		items = "center",
		ui.text { locale.t(heading_key), heading = if inline then 3 else nil, grow = 1, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.secondary" },
	}
	if actions then
		for _, act in actions do
			table.insert(header_children, act)
		end
	end
	return ui.column {
		id = id,
		w_full = true,
		grow = if inline then nil else 1,
		min_h = 0,
		gap = "$space.1",
		ui.row(header_children),
		body,
	}
end

local tool_settings = require("@app/screens/settings/project_tool_page")

local function tool_page(
	query: State<string>?, id: string, title: string, actions: { Node }, body: Node,
	description: string, search_label: string, search_id: string?, inline: boolean?
): Node
	if not query then
		return M.project_section(id, title, actions, body, inline)
	end
	return tool_settings.view(id, title, description, search_label, query, actions, body, search_id)
end

local function tool_empty(label: string, icon: any, settings: boolean?, inline: boolean): Node
	if inline then
		return ui.text { ui.t(label), px = "$space.2", text_size = "$font.size.xs", color = "$text.tertiary", wrap = true }
	end
	return ds.EmptyState { icon = icon, size = "sm", fill = not settings, title = ui.t(label) }
end

local function tool_action(settings: boolean?, primary: boolean, props: {
	id: string, icon: any, label: Message, disabled: () -> boolean, on_click: () -> (),
}): Node
	if settings then
		return ds.Button {
			id = props.id, size = "sm", tone = if primary then "primary" else "secondary",
			disabled = props.disabled, on_click = props.on_click,
			ds.Icon { name = if primary then "plus" else props.icon, size = 14 },
			ui.text { props.label },
		}
	end
	return ds.IconButton {
		id = props.id, icon = props.icon, label = props.label, size = "sm", tone = "quiet",
		disabled = props.disabled, on_click = props.on_click,
	}
end

function M.project_nav_row(id: string, icon: any, label: any, on_click: () -> ()): Node
	return ui.button {
		id = id,
		role = "button",
		label = label,
		w_full = true,
		h = 28,
		px = "$space.2",
		gap = "$space.2",
		items = "center",
		justify = "start",
		rounded = "$radius.md",
		bg = "#00000000",
		color = "$text.secondary",
		cursor = "pointer",
		hover = { bg = "$hover", color = "$text.primary" },
		on_click = on_click,
		if type(icon) == "string" then ds.Icon { name = icon, size = 14 } else icon,
		ui.text { label, grow = 1, min_w = 0, text_size = "$font.size.sm", line_height = "$font.line.sm", align = "left" },
	}
end

function M.choose_project_empty(icon: any): Node
	return ds.EmptyState {
		icon = icon,
		size = "sm",
		fill = true,
		title = ui.t("shell.workspace.choose_project"),
	}
end

local ProjectScroll = ui.component(function(props: { [number]: Child, px: string?, py: string?, gap: any? }): Node
	local offset = ui.use_state(0)
	local extent = ui.use_state(0)
	local view_h = ui.use_state(0)
	local col_props: { [any]: any } = {
		w_full = true,
		pl = props.px or "$space.1",
		pr = "$space.3",
		py = props.py or "$space.1",
		gap = props.gap or "$space.1",
		on_resize = function(sz: { h: number })
			extent:set(sz.h)
		end,
	}
	for i, child in ipairs(props :: any) do
		col_props[i] = child
	end
	return ui.div {
		w_full = true,
		grow = 1,
		min_h = 0,
		relative = true,
		ui.scroll {
			w_full = true,
			h_full = true,
			offset = offset,
			fade = { 8, 8 },
			fade_overflow = true,
			on_resize = function(sz: { h: number })
				view_h:set(sz.h)
			end,
			ui.column(col_props),
		},
		ui.div {
			absolute = true,
			top = 0,
			bottom = 0,
			right = ui.raw(-6, "align scrollbar near sidebar right edge"),
			w = ui.raw(10, "rail hit strip width"),
			ds.Rail {
				offset = offset,
				extent = extent,
				view = view_h,
				hint = function(): boolean
					return true
				end,
			},
		},
	}
end)

-- ---------------------------------------------------------------------------
-- Persisted stores & shared section grouping
-- ---------------------------------------------------------------------------
local sections_store = ui.persist("shell_workspace_project_sections", {} :: { [string]: { [string]: { ProjectSection } } })
local workflows_store = ui.persist("shell_workspace_project_workflows", {} :: { [string]: { ProjectWorkflow } })
local sources_store = ui.persist("shell_workspace_project_sources", {} :: { [string]: { ProjectSource } })
local tasks_store = ui.persist("shell_workspace_project_tasks", {} :: { [string]: { ProjectTask } })
local model_prefs: State<{ [string]: ModelPrefs }> = tasks_account.project_model_prefs :: any
local global_model_prefs: State<ModelPrefs> = tasks_account.global_model_prefs :: any
local docs_store = ui.persist("shell_workspace_project_documents", {} :: { [string]: ProjectDocsState })
local commands_cache = ui.state("shell_workspace_project_commands", {} :: { [string]: { state: string, snapshot: any?, error: string? } })

local function get_sections(project_id: string, kind: string): { ProjectSection }
	local by_proj = sections_store:get()[project_id]
	return if by_proj and by_proj[kind] then by_proj[kind] else {}
end

local function update_sections(project_id: string, kind: string, mutator: ({ ProjectSection }) -> { ProjectSection })
	local all = table.clone(sections_store:peek())
	local by_proj = if all[project_id] then table.clone(all[project_id]) else {}
	local list = if by_proj[kind] then table.clone(by_proj[kind]) else {}
	by_proj[kind] = mutator(list)
	all[project_id] = by_proj
	sections_store:set(all)
end

-- Section editor dialog state
type SectionCandidate = { id: string, name: string }
local sec_open = ui.state("shell_sec_dialog_open", false)
local sec_project = ui.state("shell_sec_dialog_project", "")
local sec_kind = ui.state("shell_sec_dialog_kind", "")
local sec_edit_id = ui.state("shell_sec_dialog_edit_id", nil :: string?)
local sec_name = ui.state("shell_sec_dialog_name", "")
local sec_selected = ui.state("shell_sec_dialog_selected", {} :: { string })
local sec_candidates = ui.state("shell_sec_dialog_candidates", {} :: { SectionCandidate })

local function open_section_dialog(project_id: string, kind: string, existing: ProjectSection?, candidates: { SectionCandidate })
	sec_project:set(project_id)
	sec_kind:set(kind)
	sec_edit_id:set(if existing then existing.id else nil)
	sec_name:set(if existing then existing.name else "")
	sec_selected:set(if existing then table.clone(existing.item_ids) else {})
	sec_candidates:set(candidates)
	sec_open:set(true)
end

local function toggle_sec_item(id: string)
	local cur = table.clone(sec_selected:peek())
	local at = table.find(cur, id)
	if at then
		table.remove(cur, at)
	else
		table.insert(cur, id)
	end
	sec_selected:set(cur)
end

local function save_section_dialog()
	local name = trim(sec_name:peek())
	if name == "" then
		return
	end
	local pid = sec_project:peek()
	local kind = sec_kind:peek()
	local edit_id = sec_edit_id:peek()
	local chosen = table.clone(sec_selected:peek())
	update_sections(pid, kind, function(list)
		local out: { ProjectSection } = {}
		local updated = false
		for _, s in list do
			local copy = { id = s.id, name = s.name, item_ids = {} :: { string } }
			if edit_id and s.id == edit_id then
				copy.name = name
				copy.item_ids = chosen
				updated = true
			else
				for _, iid in s.item_ids do
					if not table.find(chosen, iid) then
						table.insert(copy.item_ids, iid)
					end
				end
			end
			table.insert(out, copy)
		end
		if not updated then
			table.insert(out, { id = next_id("sec"), name = name, item_ids = chosen })
		end
		return out
	end)
	sec_open:set(false)
end

local function delete_section_dialog()
	local edit_id = sec_edit_id:peek()
	if not edit_id then
		return
	end
	update_sections(sec_project:peek(), sec_kind:peek(), function(list)
		local out: { ProjectSection } = {}
		for _, s in list do
			if s.id ~= edit_id then
				table.insert(out, s)
			end
		end
		return out
	end)
	sec_open:set(false)
end

type SectionedItem = { id: string, name: string, node: Node }

local function render_sectioned_items(
	project_id: string, kind: string, items: { SectionedItem }, candidates: { SectionCandidate },
	settings: boolean?, filtering: boolean
): Node
	local sections = get_sections(project_id, kind)
	local assigned: { [string]: boolean } = {}
	local groups: { Node } = {}
	for _, s in sections do
		local sec = s
		local sec_rows: { Node } = {}
		for _, item in items do
			if table.find(sec.item_ids, item.id) then
				assigned[item.id] = true
				table.insert(sec_rows, item.node)
			end
		end
		if settings then
			if filtering and #sec_rows == 0 then continue end
			table.insert(groups, ds.Settings.Section {
				title = sec.name,
				trail = ds.IconButton {
					icon = "settings",
					label = ui.t("shell.workspace.edit_section"),
					size = "sm",
					tone = "quiet",
					on_click = function() open_section_dialog(project_id, kind, sec, candidates) end,
				},
				if #sec_rows > 0 then ds.Settings.Group { table.unpack(sec_rows) } else nil,
			})
			continue
		end
		table.insert(groups, ui.column {
			id = `project-resource-section-{sec.id}`,
			w_full = true,
			gap = "$space.1",
			ui.row {
				w_full = true,
				h = 24,
				pl = "$space.1",
				gap = "$space.1",
				items = "center",
				ui.text { sec.name, grow = 1, min_w = 0, text_size = "$font.size.xs", line_height = "$font.line.xs", weight = "$font.weight.medium", color = "$text.tertiary" },
				ds.IconButton {
					icon = "settings",
					label = ui.t("shell.workspace.edit_section"),
					size = "sm",
					tone = "quiet",
					on_click = function()
						open_section_dialog(project_id, kind, sec, candidates)
					end,
				},
			},
			ui.column { w_full = true, pl = "$space.2", gap = "$space.1", sec_rows },
		})
	end
	local unassigned: { Node } = {}
	for _, item in items do
		if not assigned[item.id] then
			table.insert(unassigned, item.node)
		end
	end
	if settings then
		return ui.column {
			w_full = true, gap = "$space.4",
			if #unassigned > 0 then ds.Settings.Group { table.unpack(unassigned) } else nil,
			table.unpack(groups),
		}
	end
	for _, row in unassigned do
		table.insert(groups, row)
	end
	return ui.column { w_full = true, gap = "$space.1", groups }
end

local function tool_link(settings: boolean?, id: string, icon: any, label: any, on_click: () -> ()): Node
	if settings then
		return ui.div {
			id = id, w_full = true,
			ds.Settings.Row { label = label, icon = icon, on_click = on_click },
		}
	end
	return M.project_nav_row(id, icon, label, on_click)
end

local function editable_item_row(settings: boolean?, row_id: string, icon: any, label: string, on_open: () -> (), edit_label: any, on_edit: () -> ()): Node
	if settings then
		return ui.div {
			id = row_id, w_full = true,
			ds.Settings.Row {
				label = label, icon = icon,
				control = ui.row {
					gap = "$space.1",
					ds.IconButton {
						id = `{row_id}-open`, icon = "arrow-up-right", label = label,
						size = "sm", tone = "quiet", on_click = on_open,
					},
					ds.Button {
						id = `{row_id}-edit`, label = edit_label, size = "sm", tone = "secondary", on_click = on_edit,
						ui.text { ui.t("common.edit") },
					},
				},
			},
		}
	end
	return ui.row {
		id = row_id,
		w_full = true,
		gap = "$space.1",
		items = "center",
		ui.div {
			grow = 1,
			min_w = 0,
			M.project_nav_row(`{row_id}-open`, icon, label, on_open),
		},
		ds.IconButton {
			id = `{row_id}-edit`,
			icon = "settings",
			label = edit_label,
			size = "sm",
			tone = "quiet",
			on_click = on_edit,
		},
	}
end

-- ---------------------------------------------------------------------------
-- Documents (per-project meta-plan documents & folders)
-- ---------------------------------------------------------------------------
local docs_folder = ui.state("shell_project_docs_folder", {} :: { [string]: string })
local docs_search_open = ui.state("shell_workspace_docs_search_open", false)
local docs_search_query = ui.state("shell_workspace_docs_search_query", "")

local doc_edit_open = ui.state("shell_doc_edit_open", false)
local doc_edit_project = ui.state("shell_doc_edit_project", "")
local doc_edit_id = ui.state("shell_doc_edit_id", nil :: string?)
local doc_edit_folder = ui.state("shell_doc_edit_folder", nil :: string?)
local doc_edit_title = ui.state("shell_doc_edit_title", "")
local doc_edit_content = ui.state("shell_doc_edit_content", "")

local doc_folder_open = ui.state("shell_doc_folder_open", false)
local doc_folder_project = ui.state("shell_doc_folder_project", "")
local doc_folder_name = ui.state("shell_doc_folder_name", "")

local function docs_state_peek(pid: string): ProjectDocsState
	local entry = docs_store:peek()[pid]
	return {
		folders = if entry and entry.folders then entry.folders else {},
		docs = if entry and entry.docs then entry.docs else {},
	}
end

local function open_doc_dialog(pid: string, existing: ProjectDocument?, folder_id: string?)
	doc_edit_project:set(pid)
	doc_edit_id:set(if existing then existing.id else nil)
	doc_edit_folder:set(if existing then existing.folder_id elseif folder_id and folder_id ~= "" then folder_id else nil)
	doc_edit_title:set(if existing then existing.title else "")
	doc_edit_content:set(if existing then existing.content else "")
	doc_edit_open:set(true)
end

local function save_doc_dialog()
	local title = trim(doc_edit_title:peek())
	if title == "" then
		return
	end
	local pid = doc_edit_project:peek()
	local edit_id = doc_edit_id:peek()
	local folder_id = doc_edit_folder:peek()
	local content = doc_edit_content:peek()
	local all = table.clone(docs_store:peek())
	local cur = docs_state_peek(pid)
	local out_docs: { ProjectDocument } = {}
	local updated = false
	for _, d in cur.docs do
		if edit_id and d.id == edit_id then
			table.insert(out_docs, { id = d.id, title = title, content = content, folder_id = folder_id })
			updated = true
		else
			table.insert(out_docs, d)
		end
	end
	if not updated then
		table.insert(out_docs, { id = next_id("doc"), title = title, content = content, folder_id = folder_id })
	end
	all[pid] = { folders = table.clone(cur.folders), docs = out_docs }
	docs_store:set(all)
	doc_edit_open:set(false)
end

local function delete_doc_dialog()
	local edit_id = doc_edit_id:peek()
	if not edit_id then
		return
	end
	local pid = doc_edit_project:peek()
	local all = table.clone(docs_store:peek())
	local cur = docs_state_peek(pid)
	local out_docs: { ProjectDocument } = {}
	for _, d in cur.docs do
		if d.id ~= edit_id then
			table.insert(out_docs, d)
		end
	end
	all[pid] = { folders = table.clone(cur.folders), docs = out_docs }
	docs_store:set(all)
	doc_edit_open:set(false)
end

local function send_doc_to_thread()
	local pid = doc_edit_project:peek()
	local title = trim(doc_edit_title:peek())
	local content = trim(doc_edit_content:peek())
	if pid == "" or title == "" then
		return
	end
	local prompt = if content ~= "" then `# {title}\n\n{content}` else title
	doc_edit_open:set(false)
	route.new_chat(pid)
	view.show_project_threads()
	ui.after(0, function()
		local store = chat_store()
		if store and store.insert then
			store.insert(prompt)
		end
	end)
end

local function open_doc_folder_dialog(pid: string)
	doc_folder_project:set(pid)
	doc_folder_name:set("")
	doc_folder_open:set(true)
end

local function save_doc_folder_dialog()
	local name = trim(doc_folder_name:peek())
	local pid = doc_folder_project:peek()
	if name == "" or pid == "" then
		return
	end
	local all = table.clone(docs_store:peek())
	local cur = docs_state_peek(pid)
	local out_folders = table.clone(cur.folders)
	table.insert(out_folders, { id = next_id("folder"), name = name })
	all[pid] = { folders = out_folders, docs = table.clone(cur.docs) }
	docs_store:set(all)
	doc_folder_open:set(false)
end

function M.documents_view(settings: boolean?, project_id: string?): Node
	local inline = project_id ~= nil and not settings
	local query = if settings then ui.use_state("") else docs_search_query
	local folder = tool_action(settings, false, {
		id = "project-documents-new-folder",
		icon = "folder-with-files",
		label = ui.t("shell.workspace.new_folder"),
		disabled = function(): boolean
			return workspace_project(project_id) == nil
		end,
		on_click = function()
			local p = workspace_project(project_id)
			if p then
				open_doc_folder_dialog(p.id)
			end
		end,
	})
	local legacy_search = if not settings then ds.IconButton {
		id = "project-documents-search",
		icon = "search",
		label = ui.t("shell.workspace.search_files"),
		lit = docs_search_open,
		size = "sm", tone = "quiet",
		disabled = function(): boolean
			return workspace_project(project_id) == nil
		end,
		on_click = function()
			local next_open = not docs_search_open:peek()
			docs_search_open:set(next_open)
			if not next_open then
				docs_search_query:set("")
			end
		end,
	} else nil
	local create = tool_action(settings, true, {
		id = "project-documents-new-file",
		icon = "document-add",
		label = ui.t("shell.workspace.new_document"),
		disabled = function(): boolean
			return workspace_project(project_id) == nil
		end,
		on_click = function()
			local p = workspace_project(project_id)
			if p then
				open_doc_dialog(p.id, nil, docs_folder:peek()[p.id])
			end
		end,
	})
	local actions = if legacy_search then { folder, legacy_search, create } else { folder, create }
	return tool_page(if settings then query else nil, "project-view-documents", "shell.workspace.documents", actions,
		ui.presence(function(): string
			local p = workspace_project(project_id)
			return if p then p.id else ""
		end, function(pid: string): Node
			if pid == "" then
				return M.choose_project_empty("document")
			end
			return ui.column {
				w_full = true,
				grow = 1,
				min_h = 0,
				gap = "$space.1",
				if not settings then ui.show(docs_search_open, ui.div {
					w_full = true,
					px = "$space.1",
					ds.TextField {
						value = docs_search_query,
						name = ui.t("shell.workspace.search_files"),
						placeholder = function(): string return locale.s("shell.workspace.search_files") end,
						size = "sm",
						clearable = true,
						escape_clears = true,
						w_full = true,
					},
				}) else nil,
				ui.presence(function(): string
					local cur_folder = docs_folder:get()[pid] or ""
					local st = docs_store:get()[pid]
					local folders = if st and st.folders then st.folders else {}
					local docs = if st and st.docs then st.docs else {}
					local parts = { cur_folder, tool_settings.query(query), tostring(#folders), tostring(#docs) }
					for _, f in folders do
						table.insert(parts, `f:{f.id}:{f.name}`)
					end
					for _, d in docs do
						table.insert(parts, `d:{d.id}:{d.folder_id or ""}:{d.title}`)
					end
					return table.concat(parts, "|")
				end, function(): Node
					local cur_folder = docs_folder:peek()[pid] or ""
					local st = docs_state_peek(pid)
					local q = tool_settings.query(query)
					local folders_out: { ProjectDocFolder } = {}
					local docs_out: { ProjectDocument } = {}
					if cur_folder == "" then
						for _, f in st.folders do
							if q == "" or string.find(string.lower(f.name), q, 1, true) ~= nil then
								table.insert(folders_out, f)
							end
						end
					end
					for _, d in st.docs do
						local in_scope = if q ~= "" then true elseif cur_folder ~= "" then d.folder_id == cur_folder else (d.folder_id == nil or d.folder_id == "")
						if in_scope then
							local hay = string.lower(`{d.title}\n{d.content}`)
							if q == "" or string.find(hay, q, 1, true) ~= nil then
								table.insert(docs_out, d)
							end
						end
					end
					table.sort(folders_out, function(a: ProjectDocFolder, b: ProjectDocFolder): boolean
						return a.name < b.name
					end)
					table.sort(docs_out, function(a: ProjectDocument, b: ProjectDocument): boolean
						return a.title < b.title
					end)
					if settings and q ~= "" and #folders_out == 0 and #docs_out == 0 then
						return tool_settings.empty_search()
					end
					if cur_folder == "" and #folders_out == 0 and #docs_out == 0 then
						return tool_empty("shell.workspace.documents_empty", if q ~= "" then "search" else "document", settings, inline)
					end
					local rows: { Node } = {}
					if cur_folder ~= "" then
						table.insert(rows, tool_link(settings, "project-doc-up", "folder", "..", function()
							docs_folder:set_key(pid, "")
						end))
					end
					for _, f in folders_out do
						local folder_item = f
						table.insert(rows, tool_link(settings, `project-doc-folder-{folder_item.id}`, "folder", folder_item.name, function()
							docs_folder:set_key(pid, folder_item.id)
						end))
					end
					for _, d in docs_out do
						local doc_item = d
						table.insert(rows, tool_link(settings, `project-doc-{doc_item.id}`, "document", doc_item.title, function()
							if project_id and not settings then
								view.open_project_item(pid, "files", doc_item.id)
							else
								open_doc_dialog(pid, doc_item, doc_item.folder_id)
							end
						end))
					end
					if settings then return ds.Settings.Group { table.unpack(rows) } end
					if inline then return ui.column { w_full = true, rows } end
					return ProjectScroll {
						gap = "$space.1",
						rows,
					}
				end, { w_full = true, grow = 1, min_h = 0 }),
			}
		end, { w_full = true, grow = 1, min_h = 0 }),
		"shell.workspace.project_documents_description", "shell.workspace.tool_search_documents", "project-documents-search", inline
	)
end

-- ---------------------------------------------------------------------------
-- Workflows
-- ---------------------------------------------------------------------------
local wf_open = ui.state("shell_wf_dialog_open", false)
local wf_project = ui.state("shell_wf_dialog_project", "")
local wf_edit_id = ui.state("shell_wf_dialog_edit_id", nil :: string?)
local wf_name = ui.state("shell_wf_dialog_name", "")
local wf_instructions = ui.state("shell_wf_dialog_instructions", "")

local function open_workflow_dialog(project_id: string, existing: ProjectWorkflow?)
	wf_project:set(project_id)
	wf_edit_id:set(if existing then existing.id else nil)
	wf_name:set(if existing then existing.name else "")
	wf_instructions:set(if existing then existing.instructions else "")
	wf_open:set(true)
end

local function start_workflow(project: string, instructions: string)
	route.new_chat(project)
	view.show_project_threads()
	ui.after(0, function()
		local store = chat_store()
		if store and store.insert then store.insert(instructions) end
	end)
end

local function save_workflow_dialog()
	local name = trim(wf_name:peek())
	local instructions = trim(wf_instructions:peek())
	if name == "" or instructions == "" then
		return
	end
	local pid = wf_project:peek()
	local edit_id = wf_edit_id:peek()
	local all = table.clone(workflows_store:peek())
	local list = if all[pid] then table.clone(all[pid]) else {}
	local updated = false
	local out: { ProjectWorkflow } = {}
	for _, w in list do
		if edit_id and w.id == edit_id then
			table.insert(out, { id = w.id, name = name, instructions = instructions })
			updated = true
		else
			table.insert(out, w)
		end
	end
	if not updated then
		table.insert(out, { id = next_id("wf"), name = name, instructions = instructions })
	end
	all[pid] = out
	workflows_store:set(all)
	wf_open:set(false)
end

local function delete_workflow_dialog()
	local edit_id = wf_edit_id:peek()
	if not edit_id then
		return
	end
	local pid = wf_project:peek()
	local all = table.clone(workflows_store:peek())
	local out: { ProjectWorkflow } = {}
	for _, w in (all[pid] or {}) do
		if w.id ~= edit_id then
			table.insert(out, w)
		end
	end
	all[pid] = out
	workflows_store:set(all)
	wf_open:set(false)
end

function M.workflows_view(settings: boolean?, project_id: string?): Node
	local inline = project_id ~= nil and not settings
	local query = if settings then ui.use_state("") else nil
	local function candidates(): { SectionCandidate }
		local p = workspace_project(project_id)
		if not p then
			return {}
		end
		local out: { SectionCandidate } = {}
		for _, w in (workflows_store:peek()[p.id] or {}) do
			table.insert(out, { id = `resource:{w.id}`, name = w.name })
		end
		return out
	end
	local actions: { Node } = {
		tool_action(settings, false, {
			id = "project-workflows-add-section",
			icon = "folder-with-files",
			label = ui.t("shell.workspace.create_section"),
			disabled = function(): boolean
				return workspace_project(project_id) == nil
			end,
			on_click = function()
				local p = workspace_project(project_id)
				if p then
					open_section_dialog(p.id, "workflows", nil, candidates())
				end
			end,
		}),
		tool_action(settings, true, {
			id = "project-workflows-add",
			icon = "plus",
			label = ui.t("shell.workspace.add_workflow"),
			disabled = function(): boolean
				return workspace_project(project_id) == nil
			end,
			on_click = function()
				local p = workspace_project(project_id)
				if p then
					open_workflow_dialog(p.id, nil)
				end
			end,
		}),
	}
	return tool_page(query, "project-view-workflows", "shell.workspace.workflows", actions,
		ui.presence(function(): string
			local p = workspace_project(project_id)
			return if p then p.id else ""
		end, function(pid: string): Node
			if pid == "" then
				return M.choose_project_empty("action-play")
			end
			return ui.presence(function(): string
				local list = workflows_store:get()[pid] or {}
				local secs = get_sections(pid, "workflows")
				local parts = { tostring(#list), tostring(#secs), tool_settings.query(query) }
				for _, w in list do
					table.insert(parts, w.id .. ":" .. w.name)
				end
				for _, s in secs do
					table.insert(parts, s.id .. ":" .. s.name .. ":" .. table.concat(s.item_ids, ","))
				end
				return table.concat(parts, "|")
			end, function(): Node
				local list = workflows_store:peek()[pid] or {}
				local search = tool_settings.query(query)
				if search ~= "" and #list == 0 then return tool_settings.empty_search() end
				if #list == 0 then
					return tool_empty("shell.workspace.workflows_empty", "action-play", settings, inline)
				end
				local items: { SectionedItem } = {}
				local cand: { SectionCandidate } = {}
				for _, w in list do
					local wf = w
					local item_id = `resource:{wf.id}`
					table.insert(cand, { id = item_id, name = wf.name })
					if not tool_settings.matches(wf.name, search) then continue end
					table.insert(items, {
						id = item_id,
						name = wf.name,
						node = editable_item_row(settings, `project-workflow-{wf.id}`, "action-play", wf.name, function()
							if project_id and not settings then
								view.open_project_item(pid, "workflows", wf.id)
							else
								start_workflow(pid, wf.instructions)
							end
						end, ui.t("shell.workspace.edit_workflow"), function()
							open_workflow_dialog(pid, wf)
						end),
					})
				end
				if search ~= "" and #items == 0 then return tool_settings.empty_search() end
				local body = render_sectioned_items(pid, "workflows", items, cand, settings, search ~= "")
				if settings or inline then return body end
				return ProjectScroll {
					gap = "$space.1",
					body,
				}
			end, { w_full = true, grow = 1, min_h = 0 })
		end, { w_full = true, grow = 1, min_h = 0 }),
		"shell.workspace.project_workflows_description", "shell.workspace.tool_search_workflows", nil, inline
	)
end

-- ---------------------------------------------------------------------------
-- Sources
-- ---------------------------------------------------------------------------
local src_open = ui.state("shell_src_dialog_open", false)
local src_project = ui.state("shell_src_dialog_project", "")
local src_edit_id = ui.state("shell_src_dialog_edit_id", nil :: string?)
local src_name = ui.state("shell_src_dialog_name", "")
local src_url = ui.state("shell_src_dialog_url", "")

local function open_source_dialog(project_id: string, existing: ProjectSource?)
	src_project:set(project_id)
	src_edit_id:set(if existing then existing.id else nil)
	src_name:set(if existing then existing.name else "")
	src_url:set(if existing then existing.url else "https://")
	src_open:set(true)
end

local function save_source_dialog()
	local name = trim(src_name:peek())
	local url = trim(src_url:peek())
	if name == "" or not string.match(url, "^https?://") then
		return
	end
	local pid = src_project:peek()
	local edit_id = src_edit_id:peek()
	local all = table.clone(sources_store:peek())
	local list = if all[pid] then table.clone(all[pid]) else {}
	local updated = false
	local out: { ProjectSource } = {}
	for _, s in list do
		if edit_id and s.id == edit_id then
			table.insert(out, { id = s.id, name = name, url = url })
			updated = true
		else
			table.insert(out, s)
		end
	end
	if not updated then
		table.insert(out, { id = next_id("src"), name = name, url = url })
	end
	all[pid] = out
	sources_store:set(all)
	src_open:set(false)
end

local function delete_source_dialog()
	local edit_id = src_edit_id:peek()
	if not edit_id then
		return
	end
	local pid = src_project:peek()
	local all = table.clone(sources_store:peek())
	local out: { ProjectSource } = {}
	for _, s in (all[pid] or {}) do
		if s.id ~= edit_id then
			table.insert(out, s)
		end
	end
	all[pid] = out
	sources_store:set(all)
	src_open:set(false)
end

function M.sources_view(settings: boolean?, project_id: string?): Node
	local inline = project_id ~= nil and not settings
	local query = if settings then ui.use_state("") else nil
	local function build_items(pid: string, search: string): ({ SectionedItem }, { SectionCandidate })
		local items: { SectionedItem } = {}
		local cand: { SectionCandidate } = {}
		local p = workspace_project(project_id)
		local repo = project_repo(p)
		if repo then
			local url = repo_web_url(repo, nil)
			local rid = `repository:{url}`
			table.insert(cand, { id = rid, name = repo })
			if tool_settings.matches(repo .. " " .. url, search) then
				table.insert(items, {
					id = rid,
					name = repo,
					node = tool_link(settings, "project-source-repository", "global", repo, function()
						if project_id and not settings then
							view.open_project_item(pid, "sources", "repository")
						else
							ui.invoke("open_url", url)
						end
					end),
				})
			end
		end
		for _, s in (sources_store:peek()[pid] or {}) do
			local src = s
			local iid = `resource:{src.id}`
			table.insert(cand, { id = iid, name = src.name })
			if not tool_settings.matches(src.name .. " " .. src.url, search) then continue end
			table.insert(items, {
				id = iid,
				name = src.name,
				node = editable_item_row(settings, `project-source-{src.id}`, "global", src.name, function()
					if project_id and not settings then
						view.open_project_item(pid, "sources", src.id)
					else
						ui.invoke("open_url", src.url)
					end
				end, ui.t("shell.workspace.edit_source"), function()
					open_source_dialog(pid, src)
				end),
			})
		end
		return items, cand
	end

	local actions: { Node } = {
		tool_action(settings, false, {
			id = "project-sources-add-section",
			icon = "folder-with-files",
			label = ui.t("shell.workspace.create_section"),
			disabled = function(): boolean
				return workspace_project(project_id) == nil
			end,
			on_click = function()
				local p = workspace_project(project_id)
				if p then
					local _, cand = build_items(p.id, "")
					open_section_dialog(p.id, "sources", nil, cand)
				end
			end,
		}),
		tool_action(settings, true, {
			id = "project-sources-add",
			icon = "plus",
			label = ui.t("shell.workspace.add_source"),
			disabled = function(): boolean
				return workspace_project(project_id) == nil
			end,
			on_click = function()
				local p = workspace_project(project_id)
				if p then
					open_source_dialog(p.id, nil)
				end
			end,
		}),
	}
	return tool_page(query, "project-view-sources", "shell.workspace.sources", actions,
		ui.presence(function(): string
			local p = workspace_project(project_id)
			return if p then p.id else ""
		end, function(pid: string): Node
			if pid == "" then
				return M.choose_project_empty("global")
			end
			return ui.presence(function(): string
				local list = sources_store:get()[pid] or {}
				local secs = get_sections(pid, "sources")
				local repo = project_repo(workspace_project(project_id)) or ""
				local parts = { repo, tostring(#list), tostring(#secs), tool_settings.query(query) }
				for _, s in list do
					table.insert(parts, s.id .. ":" .. s.name .. ":" .. s.url)
				end
				for _, s in secs do
					table.insert(parts, s.id .. ":" .. s.name .. ":" .. table.concat(s.item_ids, ","))
				end
				return table.concat(parts, "|")
			end, function(): Node
				local search = tool_settings.query(query)
				local items, cand = build_items(pid, search)
				if search ~= "" and #items == 0 then return tool_settings.empty_search() end
				if #items == 0 then
					return tool_empty("shell.workspace.sources_empty", "global", settings, inline)
				end
				local body = render_sectioned_items(pid, "sources", items, cand, settings, search ~= "")
				if settings or inline then return body end
				return ProjectScroll {
					gap = "$space.1",
					body,
				}
			end, { w_full = true, grow = 1, min_h = 0 })
		end, { w_full = true, grow = 1, min_h = 0 }),
		"shell.workspace.project_sources_description", "shell.workspace.tool_search_sources", nil, inline
	)
end

-- ---------------------------------------------------------------------------
-- Commands (backed by home_api / project_actions.rs)
-- ---------------------------------------------------------------------------
local cmd_open = ui.state("shell_cmd_dialog_open", false)
local cmd_project = ui.state("shell_cmd_dialog_project", "")
local cmd_device = ui.state("shell_cmd_dialog_device", nil :: string?)
local cmd_edit_id = ui.state("shell_cmd_dialog_edit_id", nil :: string?)
local cmd_name = ui.state("shell_cmd_dialog_name", "")
local cmd_command = ui.state("shell_cmd_dialog_command", "")

local function load_commands(p: sessions.Project)
	local cur = commands_cache:peek()[p.id]
	if cur and (cur.state == "loading" or cur.state == "ready") then
		return
	end
	commands_cache:set_key(p.id, { state = "loading", snapshot = if cur then cur.snapshot else nil })
	home_api.actions(p.id, p.device):after(function(snapshot: any)
		commands_cache:set_key(p.id, { state = "ready", snapshot = snapshot })
	end, function(err: any)
		local msg = if type(err) == "table" and err.message then tostring(err.message) else tostring(err)
		commands_cache:set_key(p.id, { state = if msg == "unsupported" then "unsupported" else "failed", error = msg })
	end)
end

local function open_command_dialog(p: sessions.Project, existing: any?)
	cmd_project:set(p.id)
	cmd_device:set(p.device)
	cmd_edit_id:set(if existing then existing.id else nil)
	cmd_name:set(if existing then existing.name or "" else "")
	cmd_command:set(if existing then existing.command or "" else "")
	cmd_open:set(true)
end

local function save_command_dialog()
	local name = trim(cmd_name:peek())
	local command = trim(cmd_command:peek())
	if name == "" or command == "" then
		return
	end
	local pid = cmd_project:peek()
	local dev = cmd_device:peek()
	local edit_id = cmd_edit_id:peek()
	home_api.save_action(pid, dev, {
		id = edit_id,
		name = name,
		command = command,
		icon = "play",
		setup = false,
	}):after(function(snapshot: any)
		commands_cache:set_key(pid, { state = "ready", snapshot = snapshot })
	end, function(err: any)
		local msg = if type(err) == "table" and err.message then tostring(err.message) else tostring(err)
		toast.show { title = msg, tone = "danger" }
	end)
	cmd_open:set(false)
end

local function delete_command_dialog()
	local edit_id = cmd_edit_id:peek()
	if not edit_id then
		return
	end
	local pid = cmd_project:peek()
	local dev = cmd_device:peek()
	home_api.delete_action(pid, dev, edit_id):after(function(snapshot: any)
		commands_cache:set_key(pid, { state = "ready", snapshot = snapshot })
	end)
	cmd_open:set(false)
end

local function run_command(project: sessions.Project, action: string, name: string)
	local tid = workspace_thread_id(project.id)
	local run = { space = project.id, device = project.device, chat = tid, action = action }
	local pm = panel_mod()
	if view.destination:peek() == "project_item" then view.destination:set("home") end
	if tid then
		local current = route.chat:peek()
		if current.name ~= "session" or current.session ~= tid then route.open_session(tid) end
	end
	ui.after(0, function()
		if pm and pm.open_action then pm.open_action(name, run) end
	end)
end

function M.commands_view(settings: boolean?, project_id: string?): Node
	local inline = project_id ~= nil and not settings
	local query = if settings then ui.use_state("") else nil
	local function command_candidates(pid: string): { SectionCandidate }
		local entry = commands_cache:peek()[pid]
		local list = if entry and entry.snapshot and type(entry.snapshot.actions) == "table" then entry.snapshot.actions else {}
		local out: { SectionCandidate } = {}
		for _, a in list do
			table.insert(out, { id = a.id, name = a.name or a.id })
		end
		return out
	end
	local actions: { Node } = {
		tool_action(settings, false, {
			id = "project-commands-add-section",
			icon = "folder-with-files",
			label = ui.t("shell.workspace.create_section"),
			disabled = function(): boolean
				return workspace_project(project_id) == nil
			end,
			on_click = function()
				local p = workspace_project(project_id)
				if p then
					open_section_dialog(p.id, "commands", nil, command_candidates(p.id))
				end
			end,
		}),
		tool_action(settings, true, {
			id = "project-commands-add",
			icon = "plus",
			label = ui.t("shell.workspace.add_command"),
			disabled = function(): boolean
				return workspace_project(project_id) == nil
			end,
			on_click = function()
				local p = workspace_project(project_id)
				if p then
					open_command_dialog(p, nil)
				end
			end,
		}),
	}
	return tool_page(query, "project-view-commands", "shell.workspace.commands", actions,
		ui.presence(function(): string
			local p = workspace_project(project_id)
			return if p then p.id else ""
		end, function(pid: string): Node
			if pid == "" then
				return M.choose_project_empty("terminal")
			end
			local p = workspace_project(project_id)
			if p then
				load_commands(p)
			end
			return ui.presence(function(): string
				local entry = commands_cache:get()[pid]
				local st = if entry then entry.state else "none"
				local snap = if entry then entry.snapshot else nil
				local list = if snap and type(snap.actions) == "table" then snap.actions else {}
				local secs = get_sections(pid, "commands")
				local parts = { st, tool_settings.query(query) }
				for _, action in list do
					table.insert(parts, `{action.id}:{action.name or ""}:{action.command or ""}:{tostring(action.runOnWorktreeCreate)}`)
				end
				for _, section in secs do
					table.insert(parts, section.id .. ":" .. section.name .. ":" .. table.concat(section.item_ids, ","))
				end
				return table.concat(parts, "|")
			end, function(): Node
				local entry = commands_cache:peek()[pid]
				if not entry or entry.state == "loading" then
					return ui.text { locale.t("common.loading"), px = "$space.2", py = "$space.1", text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.tertiary" }
				end
				local snap = entry.snapshot
				local list = if snap and type(snap.actions) == "table" then snap.actions else {}
				local search = tool_settings.query(query)
				if search ~= "" and #list == 0 then return tool_settings.empty_search() end
				if #list == 0 then
					return tool_empty("shell.workspace.commands_empty", "terminal", settings, inline)
				end
				local items: { SectionedItem } = {}
				local cand: { SectionCandidate } = {}
				for _, a in list do
					local act = a
					local label = if act.runOnWorktreeCreate then `{act.name} (setup)` else (act.name or act.id)
					table.insert(cand, { id = act.id, name = label })
					if not tool_settings.matches(label, search) then continue end
					table.insert(items, {
						id = act.id,
						name = label,
						node = editable_item_row(settings, `project-command-{act.id}`, "terminal", label, function()
							if project_id and not settings then
								view.open_project_item(pid, "commands", act.id)
								return
							end
							local proj = workspace_project(project_id)
							if proj then run_command(proj, act.id, act.name or label) end
						end, ui.t("shell.workspace.edit_command"), function()
							local proj = workspace_project(project_id)
							if proj then
								open_command_dialog(proj, act)
							end
						end),
					})
				end
				if search ~= "" and #items == 0 then return tool_settings.empty_search() end
				local body = render_sectioned_items(pid, "commands", items, cand, settings, search ~= "")
				if settings or inline then return body end
				return ProjectScroll {
					gap = "$space.1",
					body,
				}
			end, { w_full = true, grow = 1, min_h = 0 })
		end, { w_full = true, grow = 1, min_h = 0 }),
		"shell.workspace.project_commands_description", "shell.workspace.tool_search_commands", nil, inline
	)
end

type ItemDetail = {
	title: string,
	body: string,
	edit: (() -> ())?,
	action: { label: string, run: () -> () }?,
}

local function item_detail(item: view.ProjectItem): ItemDetail?
	local pid, id = item.project, item.id
	local project = workspace_project(pid)
	if not project then return nil end
	if item.tool == "files" then
		local state = docs_store:get()[pid]
		for _, doc in if state then state.docs else {} do
			if doc.id == id then
				return {
					title = doc.title, body = doc.content,
					edit = function() open_doc_dialog(pid, doc, doc.folder_id) end,
				}
			end
		end
	elseif item.tool == "workflows" then
		for _, workflow in workflows_store:get()[pid] or {} do
			if workflow.id == id then
				return {
					title = workflow.name, body = workflow.instructions,
					edit = function() open_workflow_dialog(pid, workflow) end,
					action = { label = "shell.workspace.start_thread", run = function() start_workflow(pid, workflow.instructions) end },
				}
			end
		end
	elseif item.tool == "sources" then
		if id == "repository" then
			local repo = project_repo(project)
			if not repo then return nil end
			local url = repo_web_url(repo, nil)
			return {
				title = repo, body = url,
				action = { label = "shell.workspace.open_on_github", run = function() ui.invoke("open_url", url) end },
			}
		end
		for _, source in sources_store:get()[pid] or {} do
			if source.id == id then
				return {
					title = source.name, body = source.url,
					edit = function() open_source_dialog(pid, source) end,
					action = { label = "shell.workspace.project_open_source", run = function() ui.invoke("open_url", source.url) end },
				}
			end
		end
	elseif item.tool == "commands" then
		local entry = commands_cache:get()[pid]
		for _, command in (entry and entry.snapshot and entry.snapshot.actions) or {} do
			if command.id == id then
				local name = command.name or command.id
				return {
					title = name, body = command.command or "",
					edit = function() open_command_dialog(project, command) end,
					action = { label = "shell.workspace.project_run_command", run = function() run_command(project, id, name) end },
				}
			end
		end
	end
	return nil
end

function M.item_detail(item: view.ProjectItem): Node
	local function detail(): ItemDetail? return item_detail(item) end
	local function present(): boolean return detail() ~= nil end
	return ui.column {
		id = "project-tool-item-detail", w_full = true, items = "center",
		ui.show(function() return not present() end, ds.EmptyState {
			icon = "folder", title = ui.t("shell.workspace.project_item_missing"),
		}),
		ui.show(present, ds.Settings.Page {
			title = function(): string
				local current = detail()
				return if current then current.title else ""
			end,
			ui.row {
				gap = "$space.2",
				ui.show(function()
					local current = detail()
					return current ~= nil and current.action ~= nil
				end, ds.Button {
					id = "project-item-action", size = "sm",
					on_click = function()
						local current = detail()
						if current and current.action then current.action.run() end
					end,
					ui.text { function(): string
						local current = detail()
						return if current and current.action then locale.s(current.action.label) else ""
					end },
				}),
				ui.show(function()
					local current = detail()
					return current ~= nil and current.edit ~= nil
				end, ds.Button {
					id = "project-item-edit", size = "sm", tone = "secondary",
					on_click = function()
						local current = detail()
						if current and current.edit then current.edit() end
					end,
					ui.text { ui.t("common.edit") },
				}),
			},
			ui.text {
				function(): string
					local current = detail()
					return if current then current.body else ""
				end,
				w_full = true, wrap = true,
				font = if item.tool == "commands" then "$font.mono" else nil,
			},
		}),
	}
end

-- ---------------------------------------------------------------------------
-- Model settings (uses chat composer ds.ModelPicker)
-- ---------------------------------------------------------------------------
type ModelScope = "project" | "global"

local function ensure_model_catalog()
	local store = chat_store()
	if store and store.catalog and store.load_catalog then
		local st = store.catalog:peek().state
		if st ~= "ready" and st ~= "loading" then
			pcall(store.load_catalog)
		end
	end
end

local function clone_slot(cfg: ModelSlotConfig?): ModelSlotConfig
	if not cfg then
		return {}
	end
	return {
		harness = cfg.harness,
		model = cfg.model,
		effort = cfg.effort,
		fast = cfg.fast,
		options = if cfg.options then table.clone(cfg.options) else nil,
	}
end

local function clone_slot_list(list: { ModelSlotConfig }?): { ModelSlotConfig }
	local out: { ModelSlotConfig } = {}
	for _, m in (list or {}) do
		table.insert(out, clone_slot(m))
	end
	return out
end

local function clone_slants(list: { ModelSlant }): { ModelSlant }
	local out: { ModelSlant } = {}
	for _, s in list do
		table.insert(out, {
			id = s.id,
			name = s.name,
			has_impl = s.has_impl,
			model = if s.model then clone_slot(s.model) else nil,
			review_mode = s.review_mode,
			review_models = if s.review_models then clone_slot_list(s.review_models) else nil,
			impl_instructions = s.impl_instructions,
			review_instructions = s.review_instructions,
		})
	end
	return out
end

local function default_slants(legacy_slots: { [string]: ModelSlotConfig }?): { ModelSlant }
	return {
		{
			id = "frontend",
			name = locale.s("shell.workspace.model_slot_frontend"),
			model = if legacy_slots and legacy_slots.frontend then clone_slot(legacy_slots.frontend) else nil,
		},
		{
			id = "backend",
			name = locale.s("shell.workspace.model_slot_backend"),
			model = if legacy_slots and legacy_slots.backend then clone_slot(legacy_slots.backend) else nil,
		},
	}
end

local function read_prefs_entry(pid: string?, scope: ModelScope, reactive: boolean): ModelPrefs
	if scope == "global" then
		return if reactive then global_model_prefs:get() else global_model_prefs:peek()
	end
	if not pid then
		return {}
	end
	local all = if reactive then model_prefs:get() else model_prefs:peek()
	return all[pid] or {}
end

local function set_prefs_field(pid: string?, scope: ModelScope, key: string, val: any)
	if scope == "global" then
		global_model_prefs:set_key(key, val)
		return
	end
	if not pid then
		return
	end
	local all = table.clone(model_prefs:peek())
	local entry: { [string]: any } = if all[pid] then table.clone(all[pid] :: any) else {}
	entry[key] = val
	all[pid] = entry :: any
	model_prefs:set(all)
end

local function get_global_model_pref(field: "queue_without_approval" | "auto_merge"): boolean
	return global_model_prefs:get()[field] == true
end

local function set_global_model_pref(field: "queue_without_approval" | "auto_merge", on: boolean)
	global_model_prefs:set_key(field, on)
end

local function get_model_pref(field: "queue_without_approval" | "auto_merge"): boolean
	local p = workspace_project()
	if not p then
		return get_global_model_pref(field)
	end
	local entry = model_prefs:get()[p.id]
	if entry and entry[field] ~= nil then
		return entry[field] == true
	end
	return get_global_model_pref(field)
end

local function set_model_pref(field: "queue_without_approval" | "auto_merge", on: boolean)
	local p = workspace_project()
	if not p then
		return
	end
	set_prefs_field(p.id, "project", field, on)
end

local function effective_expected_outputs(pid: string?, scope: ModelScope, reactive: boolean): { string }
	local entry = read_prefs_entry(pid, scope, reactive)
	if entry.expected_outputs and #entry.expected_outputs > 0 then
		return entry.expected_outputs
	end
	if scope == "project" then
		local g = read_prefs_entry(nil, "global", reactive)
		if g.expected_outputs and #g.expected_outputs > 0 then
			return g.expected_outputs
		end
	end
	return tasks_account.DEFAULT_OUTPUTS
end

local function read_custom_output(pid: string?, scope: ModelScope, reactive: boolean): string
	local entry = read_prefs_entry(pid, scope, reactive)
	if entry.custom_output and entry.custom_output ~= "" then
		return entry.custom_output
	end
	if scope == "project" then
		local g = read_prefs_entry(nil, "global", reactive)
		return g.custom_output or ""
	end
	return ""
end

function M.get_expected_outputs(project_id: string?): { string }
	return tasks_account.expected_outputs_for(project_id)
end

-- ---------------------------------------------------------------------------
-- Text instructions & rules (skill-like Notepad editor)
-- ---------------------------------------------------------------------------
type NotepadKind = "orchestrator" | "implementation" | "review" | "output_rules" | "merge_rules"
type NotepadTarget = {
	scope: ModelScope,
	pid: string?,
	kind: NotepadKind,
	slant_id: string?,
	slant_name: string?,
}

local notepad_open = ui.state("shell_instructions_notepad_open", false)
local notepad_title = ui.state("shell_instructions_notepad_title", "")
local notepad_text = ui.state("shell_instructions_notepad_text", "")
local notepad_preset = ui.state("shell_instructions_notepad_preset", "")
local notepad_target = ui.state("shell_instructions_notepad_target", nil :: NotepadTarget?)
local engine_settings_requested = false

local function ensure_engine_task_settings()
	if engine_settings_requested then
		return
	end
	engine_settings_requested = true
	local ok, prom = pcall(tasks_account.load_settings)
	if ok and (type(prom) == "table" or type(prom) == "userdata") and prom.after then
		prom:after(function() end, function() end)
	end
end

local function read_engine_role_for_scope(pid: string?, scope: ModelScope, reactive: boolean): any?
	local s = if reactive then tasks_account.settings:get() else tasks_account.settings:peek()
	if type(s) ~= "table" then
		return nil
	end
	if scope == "project" and pid and pid ~= "" and type(s.perProject) == "table" and type(s.perProject[pid]) == "table" then
		return s.perProject[pid]
	end
	return if type(s.global) == "table" then s.global else nil
end

local function find_slant_in(list: { ModelSlant }?, id: string): ModelSlant?
	if not list then
		return nil
	end
	for _, s in list do
		if s.id == id then
			return s
		end
	end
	return nil
end

local function read_instruction(pid: string?, scope: ModelScope, kind: NotepadKind, slant_id: string?, reactive: boolean): string
	local engine_role = read_engine_role_for_scope(pid, scope, reactive)
	if type(engine_role) == "table" then
		if slant_id and slant_id ~= "" then
			local key = string.lower(slant_id)
			if kind == "implementation" and type(engine_role.implementer) == "table" and type(engine_role.implementer.domainInstructions) == "table" then
				local v = engine_role.implementer.domainInstructions[key]
				if type(v) == "string" and v ~= "" then
					return v
				end
			elseif kind == "review" and type(engine_role.reviewer) == "table" and type(engine_role.reviewer.domainInstructions) == "table" then
				local v = engine_role.reviewer.domainInstructions[key]
				if type(v) == "string" and v ~= "" then
					return v
				end
			end
		elseif kind == "orchestrator" and type(engine_role.orchestrator) == "table" and type(engine_role.orchestrator.instructions) == "string" and engine_role.orchestrator.instructions ~= "" then
			return engine_role.orchestrator.instructions
		elseif kind == "implementation" and type(engine_role.implementer) == "table" and type(engine_role.implementer.instructions) == "string" and engine_role.implementer.instructions ~= "" then
			return engine_role.implementer.instructions
		elseif kind == "review" and type(engine_role.reviewer) == "table" and type(engine_role.reviewer.globalInstructions) == "string" and engine_role.reviewer.globalInstructions ~= "" then
			return engine_role.reviewer.globalInstructions
		elseif kind == "output_rules" and type(engine_role.implementer) == "table" and type(engine_role.implementer.outputRules) == "string" and engine_role.implementer.outputRules ~= "" then
			return engine_role.implementer.outputRules
		elseif kind == "merge_rules" and type(engine_role.orchestrator) == "table" and type(engine_role.orchestrator.mergeRules) == "string" and engine_role.orchestrator.mergeRules ~= "" then
			return engine_role.orchestrator.mergeRules
		end
	end

	local function from_entry(entry: ModelPrefs): string?
		if slant_id and slant_id ~= "" then
			local sl = find_slant_in(entry.slants, slant_id)
			if sl then
				local v = if kind == "implementation" then sl.impl_instructions elseif kind == "review" then sl.review_instructions else nil
				if type(v) == "string" and v ~= "" then
					return v
				end
			end
			return nil
		end
		if kind == "output_rules" or kind == "merge_rules" then
			local v = entry[kind]
			return if type(v) == "string" and v ~= "" then v else nil
		end
		if type(entry.instructions) == "table" then
			local v = (entry.instructions :: any)[kind]
			return if type(v) == "string" and v ~= "" then v else nil
		end
		return nil
	end

	if scope == "project" and pid and pid ~= "" then
		local v = from_entry(read_prefs_entry(pid, "project", reactive))
		if v then
			return v
		end
	end
	local gv = from_entry(read_prefs_entry(nil, "global", reactive))
	if gv then
		return gv
	end
	return tasks_account.PRESETS[kind] or ""
end

local function write_instruction(pid: string?, scope: ModelScope, kind: NotepadKind, slant_id: string?, text_val: string)
	if slant_id and slant_id ~= "" then
		mutate_slants(pid, scope, function(cur: { ModelSlant }): { ModelSlant }
			for _, row in cur do
				if row.id == slant_id then
					if kind == "implementation" then
						row.impl_instructions = text_val
					elseif kind == "review" then
						row.review_instructions = text_val
					end
				end
			end
			return cur
		end)
		tasks_account.sync_instructions_to_engine(scope, pid, {
			slant_id = slant_id,
			slant_implementation = if kind == "implementation" then text_val else nil,
			slant_review = if kind == "review" then text_val else nil,
		})
		return
	end

	if kind == "output_rules" or kind == "merge_rules" then
		set_prefs_field(pid, scope, kind, text_val)
		tasks_account.sync_instructions_to_engine(scope, pid, {
			output_rules = if kind == "output_rules" then text_val else nil,
			merge_rules = if kind == "merge_rules" then text_val else nil,
		})
		return
	end

	local entry = read_prefs_entry(pid, scope, false)
	local instr = if type(entry.instructions) == "table" then table.clone(entry.instructions :: any) else {}
	instr[kind] = text_val
	set_prefs_field(pid, scope, "instructions", instr)
	tasks_account.sync_instructions_to_engine(scope, pid, {
		orchestrator = if kind == "orchestrator" then text_val else nil,
		implementation = if kind == "implementation" then text_val else nil,
		review = if kind == "review" then text_val else nil,
	})
end

local function notepad_title_for(kind: NotepadKind, slant_name: string?): string
	if kind == "orchestrator" then
		return locale.s("shell.workspace.orchestrator_instructions")
	elseif kind == "output_rules" then
		return locale.s("shell.workspace.output_rules")
	elseif kind == "merge_rules" then
		return locale.s("shell.workspace.merge_rules")
	elseif kind == "implementation" then
		local base = locale.s("shell.workspace.implementation_instructions")
		return if slant_name and slant_name ~= "" then `{slant_name} · {base}` else base
	else
		local base = locale.s("shell.workspace.review_instructions")
		return if slant_name and slant_name ~= "" then `{slant_name} · {base}` else base
	end
end

local function open_instructions_notepad(pid: string?, scope: ModelScope, kind: NotepadKind, slant_id: string?, slant_name: string?)
	ensure_engine_task_settings()
	local current = read_instruction(pid, scope, kind, slant_id, false)
	local preset = tasks_account.PRESETS[kind] or ""
	notepad_target:set({
		scope = scope,
		pid = pid,
		kind = kind,
		slant_id = slant_id,
		slant_name = slant_name,
	})
	notepad_title:set(notepad_title_for(kind, slant_name))
	notepad_preset:set(preset)
	notepad_text:set(current)
	notepad_open:set(true)
end

local function save_instructions_notepad()
	local t = notepad_target:peek()
	if not t then
		notepad_open:set(false)
		return
	end
	local val = trim(notepad_text:peek())
	if val == "" then
		val = notepad_preset:peek()
	end
	write_instruction(t.pid, t.scope, t.kind, t.slant_id, val)
	notepad_open:set(false)
end

local function reset_instructions_notepad()
	notepad_text:set(notepad_preset:peek())
end

local function paper_icon_btn(btn_id: string, on_click: () -> ()): Node
	return ds.IconButton {
		id = btn_id,
		icon = "document",
		label = ui.t("shell.workspace.edit_instructions"),
		tooltip = locale.s("shell.workspace.edit_instructions"),
		size = "sm",
		tone = "quiet",
		on_click = on_click,
	}
end

local function first_line_preview(s: string): string
	local line = string.match(s or "", "^[^\n]*") or ""
	if #line > 72 then
		return string.sub(line, 1, 69) .. "..."
	end
	return line
end

local function read_slot_config(pid: string?, slot: string, scope: ModelScope): ModelSlotConfig
	local entry = read_prefs_entry(pid, scope, false)
	local slots = entry.slots
	local cfg = if slots then slots[slot] else nil
	return cfg or {}
end

local function write_slot_config(pid: string?, slot: string, scope: ModelScope, cfg: ModelSlotConfig?)
	local entry = read_prefs_entry(pid, scope, false)
	local slots = if entry.slots then table.clone(entry.slots :: any) else {}
	slots[slot] = cfg
	set_prefs_field(pid, scope, "slots", slots)
end

local function effective_global_slants(reactive: boolean): { ModelSlant }
	local g_entry = read_prefs_entry(nil, "global", reactive)
	return if g_entry.slants and #g_entry.slants > 0 then g_entry.slants else default_slants(g_entry.slots)
end

local function find_slant(list: { ModelSlant }, id: string): ModelSlant?
	for _, s in list do
		if s.id == id then
			return s
		end
	end
	return nil
end

local function effective_slants(pid: string?, scope: ModelScope, reactive: boolean): { ModelSlant }
	local g_list = effective_global_slants(reactive)
	if scope == "global" then
		return g_list
	end
	local p_entry = read_prefs_entry(pid, "project", reactive)
	if p_entry.slants then
		return p_entry.slants
	end
	local seeded: { ModelSlant } = {}
	for _, gs in g_list do
		local legacy = if p_entry.slots then p_entry.slots[gs.id] else nil
		table.insert(seeded, {
			id = gs.id,
			name = gs.name,
			model = if legacy then clone_slot(legacy) else nil,
		})
	end
	return seeded
end

local function mutate_slants(pid: string?, scope: ModelScope, mutator: ({ ModelSlant }) -> { ModelSlant })
	local cur = if scope == "global" then effective_global_slants(false) else effective_slants(pid, "project", false)
	local updated = mutator(clone_slants(cur))
	set_prefs_field(pid, scope, "slants", updated)
end

local function next_slant_id(name: string, existing: { ModelSlant }): string
	local base = string.gsub(string.lower(trim(name)), "[^%w]+", "-")
	base = string.gsub(base, "^-+", "")
	base = string.gsub(base, "-+$", "")
	if base == "" then
		base = "slant"
	end
	if not find_slant(existing, base) then
		return base
	end
	local n = 2
	while find_slant(existing, `{base}-{n}`) do
		n += 1
	end
	return `{base}-{n}`
end

local function effective_review_mode(pid: string?, scope: ModelScope, reactive: boolean): ReviewMode
	local g_entry = read_prefs_entry(nil, "global", reactive)
	local g_mode: ReviewMode = if g_entry.review_mode == "council" then "council" else "independent"
	if scope == "global" then
		return g_mode
	end
	local p_entry = read_prefs_entry(pid, "project", reactive)
	if p_entry.review_mode == "council" or p_entry.review_mode == "independent" then
		return p_entry.review_mode
	end
	return g_mode
end

local function set_review_mode(pid: string?, scope: ModelScope, mode: ReviewMode)
	set_prefs_field(pid, scope, "review_mode", mode)
end

local function effective_review_models(pid: string?, scope: ModelScope, reactive: boolean): { ModelSlotConfig }
	local entry = read_prefs_entry(pid, scope, reactive)
	if entry.review_models ~= nil then
		return entry.review_models
	end
	if entry.slots and entry.slots.review and entry.slots.review.model then
		return { entry.slots.review }
	end
	if scope == "project" then
		local g_list = effective_review_models(nil, "global", reactive)
		local seeded: { ModelSlotConfig } = {}
		for _ = 1, #g_list do
			table.insert(seeded, {})
		end
		return seeded
	end
	return {}
end

local function mutate_review_models(pid: string?, scope: ModelScope, mutator: ({ ModelSlotConfig }) -> { ModelSlotConfig })
	local cur = effective_review_models(pid, scope, false)
	local updated = mutator(clone_slot_list(cur))
	set_prefs_field(pid, scope, "review_models", updated)
end

local function effective_slant_review_mode(pid: string?, scope: ModelScope, slant_id: string, reactive: boolean): ReviewMode
	local g_s = find_slant(effective_global_slants(reactive), slant_id)
	local g_mode: ReviewMode = if g_s and g_s.review_mode == "council" then "council" else "independent"
	if scope == "global" then
		return g_mode
	end
	local p_s = find_slant(effective_slants(pid, "project", reactive), slant_id)
	if p_s and (p_s.review_mode == "council" or p_s.review_mode == "independent") then
		return p_s.review_mode
	end
	return g_mode
end

local function set_slant_review_mode(pid: string?, scope: ModelScope, slant_id: string, mode: ReviewMode)
	mutate_slants(pid, scope, function(cur: { ModelSlant }): { ModelSlant }
		for _, row in cur do
			if row.id == slant_id then
				row.review_mode = mode
			end
		end
		return cur
	end)
end

local function effective_slant_review_models(pid: string?, scope: ModelScope, slant_id: string, reactive: boolean): { ModelSlotConfig }
	local s = find_slant(if scope == "global" then effective_global_slants(reactive) else effective_slants(pid, "project", reactive), slant_id)
	if s and s.review_models ~= nil then
		return s.review_models
	end
	if scope == "project" then
		local gs = find_slant(effective_global_slants(reactive), slant_id)
		local g_list = if gs and gs.review_models then gs.review_models else {}
		local seeded: { ModelSlotConfig } = {}
		for _ = 1, #g_list do
			table.insert(seeded, {})
		end
		return seeded
	end
	return {}
end

local function mutate_slant_review_models(pid: string?, scope: ModelScope, slant_id: string, mutator: ({ ModelSlotConfig }) -> { ModelSlotConfig })
	local cur = effective_slant_review_models(pid, scope, slant_id, false)
	local updated = mutator(clone_slot_list(cur))
	mutate_slants(pid, scope, function(list: { ModelSlant }): { ModelSlant }
		for _, row in list do
			if row.id == slant_id then
				row.review_models = updated
			end
		end
		return list
	end)
end

local function catalog_now(): any
	local store = chat_store()
	if store and store.catalog then
		return store.catalog:get()
	end
	return { state = "ready", harnesses = {}, models = {} }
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

local function effective_default_model(slot: string, scope: ModelScope): string?
	if scope == "global" then
		if slot == "review" then
			return nil
		end
		return catalog_default_model()
	end
	local g_entry = global_model_prefs:get()
	local g_slots = g_entry.slots
	local gcfg = if g_slots then g_slots[slot] else nil
	if gcfg and gcfg.model then
		return gcfg.model
	end
	if slot == "review" then
		return nil
	end
	return catalog_default_model()
end

local function effective_slant_default_model(slant_id: string, scope: ModelScope): string?
	if scope == "project" then
		local gs = find_slant(effective_global_slants(true), slant_id)
		local gcfg = if gs then gs.model else nil
		if gcfg and gcfg.model then
			return gcfg.model
		end
	end
	return catalog_default_model()
end

local function effective_slant_review_default_model(slant_id: string, index: number, scope: ModelScope): string?
	if scope == "global" then
		return nil
	end
	local gs = find_slant(effective_global_slants(true), slant_id)
	local g_list = if gs and gs.review_models then gs.review_models else {}
	local gcfg = g_list[index]
	return if gcfg and gcfg.model then gcfg.model else nil
end

local function effective_review_default_model(index: number, scope: ModelScope): string?
	if scope == "global" then
		return nil
	end
	local g_list = effective_review_models(nil, "global", true)
	local gcfg = g_list[index]
	return if gcfg and gcfg.model then gcfg.model else nil
end

local function resolve_harness(model_val: string?): string?
	if not model_val then
		return nil
	end
	local store = chat_store()
	local cat = if store and store.catalog then store.catalog:peek() else nil
	if cat and type(cat.models) == "table" then
		for _, m in cat.models do
			if m.value == model_val then
				return m.harness
			end
		end
	end
	return string.match(model_val, "^([^/]+)/")
end

local function existing_model_ids(list: { ModelSlotConfig }): { string }
	local out: { string } = {}
	for _, cfg in list do
		if cfg.model and cfg.model ~= "" then
			table.insert(out, cfg.model)
		end
	end
	return out
end

local function random_catalog_model(exclude: { string }?): ModelSlotConfig
	local store = chat_store()
	local cat = if store and store.catalog then store.catalog:peek() else nil
	local models = if cat and type(cat.models) == "table" then cat.models else nil
	if not models or #models == 0 then
		return {}
	end
	local pool: { any } = {}
	if exclude and #exclude > 0 then
		for _, m in models do
			if m.value and table.find(exclude, m.value) == nil then
				table.insert(pool, m)
			end
		end
	end
	if #pool == 0 then
		pool = models
	end
	local pick = pool[math.random(1, #pool)]
	if not pick or not pick.value then
		return {}
	end
	return {
		harness = pick.harness or resolve_harness(pick.value),
		model = pick.value,
		effort = pick.effort,
	}
end

local function merge_slot_lists(p_list: { ModelSlotConfig }, g_list: { ModelSlotConfig }): { ModelSlotConfig }
	local out: { ModelSlotConfig } = {}
	for i, pr in p_list do
		if pr and pr.model then
			table.insert(out, clone_slot(pr))
		elseif g_list[i] and g_list[i].model then
			table.insert(out, clone_slot(g_list[i]))
		else
			table.insert(out, {})
		end
	end
	return out
end

local function promote_project_to_global(pid: string)
	local p_entry = read_prefs_entry(pid, "project", false)
	local g_entry = read_prefs_entry(nil, "global", false)
	local p_slots = p_entry.slots or {}
	local g_slots = g_entry.slots or {}
	local next_slots: { [string]: ModelSlotConfig } = {}
	for _, key in { "orchestrator", "implementation" } do
		local chosen = p_slots[key]
		if chosen and chosen.model then
			next_slots[key] = clone_slot(chosen)
		elseif g_slots[key] and g_slots[key].model then
			next_slots[key] = clone_slot(g_slots[key])
		end
	end
	local p_slants = effective_slants(pid, "project", false)
	local g_slants = effective_global_slants(false)
	local next_slants: { ModelSlant } = {}
	for _, ps in p_slants do
		local gs = find_slant(g_slants, ps.id)
		local merged_model = if ps.model and ps.model.model then clone_slot(ps.model) elseif gs and gs.model and gs.model.model then clone_slot(gs.model) else nil
		local p_s_rev = effective_slant_review_models(pid, "project", ps.id, false)
		local g_s_rev = if gs and gs.review_models then gs.review_models else {}
		table.insert(next_slants, {
			id = ps.id,
			name = ps.name,
			has_impl = ps.has_impl,
			model = merged_model,
			review_mode = effective_slant_review_mode(pid, "project", ps.id, false),
			review_models = merge_slot_lists(p_s_rev, g_s_rev),
			impl_instructions = ps.impl_instructions or (if gs then gs.impl_instructions else nil),
			review_instructions = ps.review_instructions or (if gs then gs.review_instructions else nil),
		})
	end
	local p_rev = effective_review_models(pid, "project", false)
	local g_rev = effective_review_models(nil, "global", false)
	local p_outputs = effective_expected_outputs(pid, "project", false)
	local p_custom = read_custom_output(pid, "project", false)
	local p_orch_instr = read_instruction(pid, "project", "orchestrator", nil, false)
	local p_impl_instr = read_instruction(pid, "project", "implementation", nil, false)
	local p_rev_instr = read_instruction(pid, "project", "review", nil, false)
	local p_out_rules = read_instruction(pid, "project", "output_rules", nil, false)
	local p_merge_rules = read_instruction(pid, "project", "merge_rules", nil, false)
	global_model_prefs:set({
		queue_without_approval = if p_entry.queue_without_approval ~= nil then p_entry.queue_without_approval else g_entry.queue_without_approval,
		auto_merge = if p_entry.auto_merge ~= nil then p_entry.auto_merge else g_entry.auto_merge,
		slots = next_slots,
		slants = next_slants,
		review_mode = effective_review_mode(pid, "project", false),
		review_models = merge_slot_lists(p_rev, g_rev),
		expected_outputs = p_outputs,
		custom_output = p_custom,
		instructions = {
			orchestrator = p_orch_instr,
			implementation = p_impl_instr,
			review = p_rev_instr,
		},
		output_rules = p_out_rules,
		merge_rules = p_merge_rules,
	})
	tasks_account.sync_instructions_to_engine("global", nil, {
		orchestrator = p_orch_instr,
		implementation = p_impl_instr,
		review = p_rev_instr,
		output_rules = p_out_rules,
		merge_rules = p_merge_rules,
	})
	if next_slots.orchestrator then
		require("@app/screens/shell/tasks").sync_orchestrator_model(nil, next_slots.orchestrator)
	end
	toast.show { title = locale.s("shell.workspace.saved_as_global_default") }
end

-- Add implementation slant dialog state
local slant_open = ui.state("shell_slant_dialog_open", false)
local slant_epoch = ui.state("shell_slant_dialog_epoch", 0)
local slant_scope = ui.state("shell_slant_dialog_scope", "project" :: ModelScope)
local slant_project = ui.state("shell_slant_dialog_project", "")
local slant_name = ui.state("shell_slant_dialog_name", "")
local slant_has_impl = ui.state("shell_slant_dialog_has_impl", true)
local slant_impl_model = ui.state("shell_slant_dialog_impl_model", nil :: ModelSlotConfig?)
local slant_council = ui.state("shell_slant_dialog_council", false)
local slant_review_models = ui.state("shell_slant_dialog_review_models", {} :: { ModelSlotConfig })

local function open_slant_dialog(pid: string?, scope: ModelScope)
	local impl = random_catalog_model(nil)
	local rev = random_catalog_model(existing_model_ids({ impl }))
	slant_project:set(pid or "")
	slant_scope:set(scope)
	slant_name:set("")
	slant_has_impl:set(true)
	slant_impl_model:set(impl)
	slant_council:set(false)
	slant_review_models:set({ rev })
	slant_epoch:set(slant_epoch:peek() + 1)
	slant_open:set(true)
end

local function save_slant_dialog()
	local name = trim(slant_name:peek())
	if name == "" then
		return
	end
	local scope = slant_scope:peek()
	local pid = slant_project:peek()
	local has_impl = slant_has_impl:peek()
	local impl = slant_impl_model:peek()
	local revs = clone_slot_list(slant_review_models:peek())
	local mode: ReviewMode = if #revs > 0 and slant_council:peek() then "council" else "independent"
	mutate_slants(if scope == "project" then pid else nil, scope, function(list: { ModelSlant }): { ModelSlant }
		table.insert(list, {
			id = next_slant_id(name, list),
			name = name,
			has_impl = has_impl,
			model = if has_impl and impl then clone_slot(impl) else nil,
			review_mode = mode,
			review_models = revs,
		})
		return list
	end)
	slant_open:set(false)
end

local ModelPickerControl = ui.component(function(props: {
	id_prefix: string,
	initial: ModelSlotConfig?,
	allow_clear: boolean?,
	sync_token: (() -> string)?,
	read_latest: (() -> ModelSlotConfig)?,
	default_model: (() -> string?)?,
	fallback_key: string,
	inline: boolean?,
	on_change: (ModelSlotConfig?) -> (),
	on_remove: (() -> ())?,
	remove_id: string?,
	remove_label: any?,
}): Node
	local init = props.initial or {}
	local model_state = ui.use_state(init.model)
	local effort_state = ui.use_state(init.effort)
	local fast_state = ui.use_state(init.fast == true)
	local options_state = ui.use_state(init.options or {} :: { [string]: string })
	local last_token = if props.sync_token then props.sync_token() else ""
	local syncing = false

	if props.sync_token and props.read_latest then
		ui.effect(function()
			local tok = props.sync_token()
			if tok ~= last_token then
				last_token = tok
				local cfg = props.read_latest()
				syncing = true
				model_state:set(cfg.model)
				effort_state:set(cfg.effort)
				fast_state:set(cfg.fast == true)
				options_state:set(cfg.options or {})
				syncing = false
			end
		end)
	end

	local mounted = false
	ui.effect(function()
		local m = model_state:get()
		local e = effort_state:get()
		local f = fast_state:get()
		local o = options_state:get()
		if not mounted then
			mounted = true
			return
		end
		if syncing then
			return
		end
		if m == nil then
			props.on_change(nil)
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
		id = if props.inline then props.id_prefix else nil,
		w_full = not props.inline,
		gap = "$space.1",
		items = "center",
		ui.div {
			grow = if props.inline then nil else 1,
			min_w = 0,
			ds.ModelPicker {
				always_expanded = true,
				model = model_state,
				effort = effort_state,
				fast = fast_state,
				options = options_state,
				harnesses = function(): { any }
					return catalog_now().harnesses or {}
				end,
				models = function(): { any }
					return catalog_now().models or {}
				end,
				loading = function(): boolean
					return catalog_now().state == "loading"
				end,
				default_model = props.default_model,
				model_label = function(): string?
					if model_state:get() ~= nil then
						return nil
					end
					local eff = if props.default_model then props.default_model() else nil
					if eff then
						return eff
					end
					return locale.s(props.fallback_key)
				end,
				placement = { side = if props.inline then "bottom" else "right", align = if props.inline then "end" else "start", offset = 6 },
			},
		},
		if props.allow_clear
			then ui.show(function(): boolean
				return model_state:get() ~= nil
			end, ds.IconButton {
				id = `{props.id_prefix}-clear`,
				icon = "close-thin",
				label = ui.t("shell.workspace.clear_model"),
				size = "sm",
				tone = "quiet",
				on_click = function()
					model_state:set(nil)
					effort_state:set(nil)
					fast_state:set(false)
					options_state:set({})
				end,
			})
			else nil,
		if props.on_remove
			then ds.IconButton {
				id = props.remove_id or `{props.id_prefix}-remove`,
				icon = "trash-bin-minimalistic",
				label = props.remove_label or ui.t("common.delete"),
				size = "sm",
				tone = "danger",
				on_click = props.on_remove,
			}
			else nil,
	}
end)

local ModelSlotRow = ui.component(function(props: { slot: string, label_key: string, scope: ModelScope?, inline: boolean?, primary: boolean?, extra_action: Node? }): Node
	local slot = props.slot
	local scope: ModelScope = props.scope or "project"
	local id_prefix = if scope == "global" then `global-model-slot-{slot}` else `project-model-slot-{slot}`
	local cur_pid = if scope == "project" then view.tool_project:peek() else nil
	local picker = ModelPickerControl {
		id_prefix = id_prefix,
		initial = read_slot_config(cur_pid, slot, scope),
		allow_clear = false,
		inline = props.inline,
		fallback_key = "shell.workspace.model_slot_default",
		sync_token = if scope == "project"
			then function(): string
				return view.tool_project:get() or ""
			end
			else nil,
		read_latest = if scope == "project"
			then function(): ModelSlotConfig
				return read_slot_config(view.tool_project:peek(), slot, "project")
			end
			else nil,
		default_model = function(): string?
			return effective_default_model(slot, scope)
		end,
		on_change = function(cfg: ModelSlotConfig?)
			local pid = if scope == "project" then view.tool_project:peek() else nil
			if scope == "project" and not pid then
				return
			end
			write_slot_config(pid, slot, scope, cfg)
			if slot == "orchestrator" then
				require("@app/screens/shell/tasks").sync_orchestrator_model(if scope == "project" then pid else nil, cfg)
			end
		end,
	}
	if props.inline then
		if props.extra_action then
			return ui.row {
				gap = "$space.1",
				items = "center",
				picker,
				props.extra_action,
			}
		end
		return picker
	end
	return ui.column {
		id = id_prefix,
		w_full = true,
		gap = "$space.1",
		ui.row {
			w_full = true,
			items = "center",
			gap = "$space.1",
			ui.text {
				locale.t(props.label_key),
				grow = 1,
				text_size = if props.primary then "$font.size.sm" else "$font.size.xs",
				line_height = if props.primary then "$font.line.sm" else "$font.line.xs",
				weight = if props.primary then "$font.weight.medium" else nil,
				color = if props.primary then "$text.primary" else "$text.secondary",
			},
			props.extra_action,
		},
		picker,
	}
end)

local SWITCH_W, SWITCH_H, SWITCH_KNOB, SWITCH_INSET = 28, 16, 12, 2

local function CompactSwitch(props: { value: State<boolean>, label: any, on_change: ((boolean) -> ())? }): Node
	local value = props.value
	local function flip()
		value:toggle()
		if props.on_change then
			props.on_change(value:peek())
		end
	end
	return ui.div {
		role = "switch",
		checked = value,
		label = props.label,
		focusable = true,
		cursor = "pointer",
		focus = { outline = 1, outline_offset = 1, outline_color = "$focus.ring" },
		on_click = flip,
		on_key = function(e)
			if e.key == " " or e.key == "Enter" then
				flip()
				return true
			end
			return false
		end,
		w = SWITCH_W,
		h = SWITCH_H,
		shrink = 0,
		relative = true,
		rounded = "$radius.full",
		bg = ui.tween(value, { from = "$surface.sunken", to = "$accent", duration = 180 }),
		ui.div {
			absolute = true,
			left = SWITCH_INSET,
			top = SWITCH_INSET,
			w = SWITCH_KNOB,
			h = SWITCH_KNOB,
			rounded = "$radius.full",
			bg = ui.raw("#ffffff", "switch knob"),
			shadow = "$shadow.sm",
			x = motion.spring(value, { from = 0, to = SWITCH_W - SWITCH_KNOB - SWITCH_INSET * 2, stiffness = 420, damping = 30 }),
		},
	}
end

local CouncilSwitch = ui.component(function(props: {
	switch_id: string,
	value_fn: () -> boolean,
	on_change: (boolean) -> (),
	inline: boolean?,
}): Node
	local sw = ui.use_state(props.value_fn())
	ui.effect(function()
		local next_val = props.value_fn()
		if sw:peek() ~= next_val then
			sw:set(next_val)
		end
	end)
	if props.inline then
		return ui.div {
			id = props.switch_id,
			ds.Switch {
				value = sw,
				label = ui.t("shell.workspace.review_mode_council"),
				on_change = props.on_change,
			},
		}
	end
	return ui.row {
		id = props.switch_id,
		items = "center",
		gap = "$space.1",
		ui.text { locale.t("shell.workspace.review_mode_council"), text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.tertiary" },
		CompactSwitch {
			value = sw,
			label = ui.t("shell.workspace.review_mode_council"),
			on_change = props.on_change,
		},
	}
end)

local function build_review_list_rows(opts: {
	id_prefix: string,
	remove_prefix: string,
	list: { ModelSlotConfig },
	inline: boolean,
	council: boolean,
	default_model_at: ((number) -> string?)?,
	on_update_at: (number, ModelSlotConfig?) -> (),
	on_remove_at: (number) -> (),
}): { Node }
	local rows: { Node } = {}
	local show_bin = opts.council and #opts.list > 1
	for i, item in opts.list do
		local idx = i
		local picker = ModelPickerControl {
			id_prefix = `{opts.id_prefix}-{idx}`,
			initial = item,
			allow_clear = false,
			inline = opts.inline,
			fallback_key = "shell.workspace.model_slot_default",
			default_model = if opts.default_model_at
				then function(): string?
					return opts.default_model_at(idx)
				end
				else nil,
			on_change = function(cfg: ModelSlotConfig?)
				opts.on_update_at(idx, cfg)
			end,
			on_remove = if show_bin
				then function()
					opts.on_remove_at(idx)
				end
				else nil,
			remove_id = `{opts.remove_prefix}-{idx}`,
			remove_label = ui.t("shell.workspace.remove_review_model"),
		}
		if opts.inline then
			table.insert(rows, ds.Settings.Rule())
			table.insert(rows, ds.Settings.Row {
				label = `{locale.s("shell.workspace.model_role_review")} #{idx}`,
				control = picker,
			})
		else
			table.insert(rows, ui.div {
				id = `{opts.id_prefix}-{idx}`,
				w_full = true,
				picker,
			})
		end
	end
	return rows
end

local function build_review_block(opts: {
	presence_key: () -> string,
	inline: boolean,
	header_label: any,
	id_prefix: string,
	remove_prefix: string,
	council_id: string,
	add_id: string,
	remove_all_id: string,
	instructions_btn: (() -> Node)?,
	read_list: (reactive: boolean) -> { ModelSlotConfig },
	read_mode: (reactive: boolean) -> ReviewMode,
	default_model_at: (number) -> string?,
	on_add: ({ ModelSlotConfig }) -> (),
	on_clear: () -> (),
	on_set_mode: (boolean) -> (),
	on_update_at: (number, ModelSlotConfig?) -> (),
	on_remove_at: (number) -> (),
}): Node
	return ui.presence(opts.presence_key, function(): Node
		local list = opts.read_list(false)
		local is_council = opts.read_mode(false) == "council"
		local function instr_node(): Node?
			return if opts.instructions_btn then opts.instructions_btn() else nil
		end
		local function add_btn(): Node
			return ds.IconButton {
				id = opts.add_id,
				icon = "plus",
				label = ui.t("shell.workspace.add_review_model"),
				size = "sm",
				tone = "quiet",
				on_click = function()
					opts.on_add(list)
				end,
			}
		end
		if #list == 0 then
			if opts.inline then
				return ui.column {
					w_full = true,
					ds.Settings.Rule(),
					ds.Settings.Row {
						label = opts.header_label,
						control = ui.row {
							gap = "$space.1",
							items = "center",
							ds.Button {
								id = opts.add_id,
								tone = "secondary",
								size = "xs",
								on_click = function()
									opts.on_add(list)
								end,
								ui.text { locale.t("shell.workspace.add_review_model") },
							},
							instr_node(),
						},
					},
				}
			end
			return ui.row {
				w_full = true,
				items = "center",
				gap = "$space.1",
				ui.text { opts.header_label, grow = 1, text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.secondary" },
				instr_node(),
				add_btn(),
			}
		end

		local council_sw = CouncilSwitch {
			switch_id = opts.council_id,
			inline = false,
			value_fn = function(): boolean
				return opts.read_mode(true) == "council"
			end,
			on_change = opts.on_set_mode,
		}
		local clear_btn = ds.IconButton {
			id = opts.remove_all_id,
			icon = "close-thin",
			label = ui.t("common.delete"),
			size = "sm",
			tone = "quiet",
			on_click = opts.on_clear,
		}
		local rows = build_review_list_rows {
			id_prefix = opts.id_prefix,
			remove_prefix = opts.remove_prefix,
			list = list,
			inline = opts.inline,
			council = is_council,
			default_model_at = opts.default_model_at,
			on_update_at = opts.on_update_at,
			on_remove_at = opts.on_remove_at,
		}
		if opts.inline then
			local controls: { Node } = {
				council_sw,
			}
			if is_council then
				table.insert(controls, ds.Button {
					id = opts.add_id,
					tone = "secondary",
					size = "xs",
					on_click = function()
						opts.on_add(list)
					end,
					ui.text { locale.t("shell.workspace.add_review_model") },
				})
			end
			local extra = instr_node()
			if extra then
				table.insert(controls, extra)
			end
			table.insert(controls, clear_btn)
			return ui.column {
				w_full = true,
				ds.Settings.Rule(),
				ds.Settings.Row {
					label = opts.header_label,
					control = ui.row { gap = "$space.2", items = "center", controls },
				},
				rows,
			}
		end

		local head: { [any]: any } = {
			w_full = true,
			items = "center",
			gap = "$space.1",
			ui.text { opts.header_label, grow = 1, text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.secondary" },
			council_sw,
		}
		local extra = instr_node()
		if extra then
			table.insert(head, extra)
		end
		if is_council then
			table.insert(head, add_btn())
		end
		table.insert(head, clear_btn)
		return ui.column {
			w_full = true,
			gap = "$space.2",
			ui.row(head),
			ui.column { w_full = true, gap = "$space.1", rows },
		}
	end, { w_full = true })
end

local function build_review_models_presence(pid: string?, scope: ModelScope, inline: boolean): Node
	local prefix = if scope == "global" then "global" else "project"
	return build_review_block {
		presence_key = function(): string
			local p = if scope == "project" then (pid or "") else "global"
			local list = effective_review_models(pid, scope, true)
			local mode = effective_review_mode(pid, scope, true)
			return `{p}|{mode}|{tostring(#list)}`
		end,
		inline = inline,
		header_label = if inline
			then `{locale.s("shell.workspace.model_group_default")} · {locale.s("shell.workspace.model_role_review")}`
			else locale.t("shell.workspace.model_role_review"),
		id_prefix = `{prefix}-review-model`,
		remove_prefix = `{prefix}-review-remove`,
		council_id = `{prefix}-review-council`,
		add_id = `{prefix}-review-add`,
		remove_all_id = `{prefix}-review-remove-all`,
		instructions_btn = function(): Node
			return paper_icon_btn(`{prefix}-instructions-review`, function()
				open_instructions_notepad(pid, scope, "review", nil, nil)
			end)
		end,
		read_list = function(reactive: boolean): { ModelSlotConfig }
			return effective_review_models(pid, scope, reactive)
		end,
		read_mode = function(reactive: boolean): ReviewMode
			return effective_review_mode(pid, scope, reactive)
		end,
		default_model_at = function(idx: number): string?
			return effective_review_default_model(idx, scope)
		end,
		on_add = function(_: { ModelSlotConfig })
			mutate_review_models(pid, scope, function(cur: { ModelSlotConfig }): { ModelSlotConfig }
				table.insert(cur, random_catalog_model(existing_model_ids(cur)))
				return cur
			end)
		end,
		on_clear = function()
			set_review_mode(pid, scope, "independent")
			mutate_review_models(pid, scope, function(): { ModelSlotConfig }
				return {}
			end)
		end,
		on_set_mode = function(on: boolean)
			set_review_mode(pid, scope, if on then "council" else "independent")
			if not on then
				mutate_review_models(pid, scope, function(cur: { ModelSlotConfig }): { ModelSlotConfig }
					return if #cur > 1 then { cur[1] } else cur
				end)
			end
		end,
		on_update_at = function(idx: number, cfg: ModelSlotConfig?)
			mutate_review_models(pid, scope, function(cur: { ModelSlotConfig }): { ModelSlotConfig }
				cur[idx] = cfg or {}
				return cur
			end)
		end,
		on_remove_at = function(idx: number)
			mutate_review_models(pid, scope, function(cur: { ModelSlotConfig }): { ModelSlotConfig }
				table.remove(cur, idx)
				return cur
			end)
		end,
	}
end

local function build_slant_review_presence(pid: string?, scope: ModelScope, slant: ModelSlant, inline: boolean): Node
	local prefix = if scope == "global" then "global" else "project"
	local slant_id = slant.id
	return build_review_block {
		presence_key = function(): string
			local p = if scope == "project" then (pid or "") else "global"
			local list = effective_slant_review_models(pid, scope, slant_id, true)
			local mode = effective_slant_review_mode(pid, scope, slant_id, true)
			return `{p}|{slant_id}|{mode}|{tostring(#list)}`
		end,
		inline = inline,
		header_label = if inline
			then `{slant.name} · {locale.s("shell.workspace.model_role_review")}`
			else locale.t("shell.workspace.model_role_review"),
		id_prefix = `{prefix}-slant-review-model-{slant_id}`,
		remove_prefix = `{prefix}-slant-review-remove-{slant_id}`,
		council_id = `{prefix}-slant-review-council-{slant_id}`,
		add_id = `{prefix}-slant-review-add-{slant_id}`,
		remove_all_id = `{prefix}-slant-review-remove-all-{slant_id}`,
		instructions_btn = function(): Node
			return paper_icon_btn(`{prefix}-slant-instructions-review-{slant_id}`, function()
				open_instructions_notepad(pid, scope, "review", slant_id, slant.name)
			end)
		end,
		read_list = function(reactive: boolean): { ModelSlotConfig }
			return effective_slant_review_models(pid, scope, slant_id, reactive)
		end,
		read_mode = function(reactive: boolean): ReviewMode
			return effective_slant_review_mode(pid, scope, slant_id, reactive)
		end,
		default_model_at = function(idx: number): string?
			return effective_slant_review_default_model(slant_id, idx, scope)
		end,
		on_add = function(_: { ModelSlotConfig })
			mutate_slant_review_models(pid, scope, slant_id, function(cur: { ModelSlotConfig }): { ModelSlotConfig }
				table.insert(cur, random_catalog_model(existing_model_ids(cur)))
				return cur
			end)
		end,
		on_clear = function()
			set_slant_review_mode(pid, scope, slant_id, "independent")
			mutate_slant_review_models(pid, scope, slant_id, function(): { ModelSlotConfig }
				return {}
			end)
		end,
		on_set_mode = function(on: boolean)
			set_slant_review_mode(pid, scope, slant_id, if on then "council" else "independent")
			if not on then
				mutate_slant_review_models(pid, scope, slant_id, function(cur: { ModelSlotConfig }): { ModelSlotConfig }
					return if #cur > 1 then { cur[1] } else cur
				end)
			end
		end,
		on_update_at = function(idx: number, cfg: ModelSlotConfig?)
			mutate_slant_review_models(pid, scope, slant_id, function(cur: { ModelSlotConfig }): { ModelSlotConfig }
				cur[idx] = cfg or {}
				return cur
			end)
		end,
		on_remove_at = function(idx: number)
			mutate_slant_review_models(pid, scope, slant_id, function(cur: { ModelSlotConfig }): { ModelSlotConfig }
				table.remove(cur, idx)
				return cur
			end)
		end,
	}
end

local function build_slants_presence(pid: string?, scope: ModelScope, inline: boolean): Node
	local prefix = if scope == "global" then "global" else "project"
	return ui.presence(function(): string
		local p = if scope == "project" then (pid or "") else "global"
		local list = effective_slants(pid, scope, true)
		local parts = { p, tostring(#list) }
		for _, s in list do
			table.insert(parts, `{s.id}:{s.name}:{if s.has_impl == false then "0" else "1"}`)
		end
		return table.concat(parts, "|")
	end, function(): Node
		local list = effective_slants(pid, scope, false)
		local blocks: { Node } = {}
		for _, item in list do
			local s = item
			local has_impl = s.has_impl ~= false
			local remove_btn = ds.IconButton {
				id = `{prefix}-slant-remove-{s.id}`,
				icon = "trash-bin-minimalistic",
				label = ui.t("shell.workspace.remove_slant"),
				size = "sm",
				tone = "danger",
				on_click = function()
					mutate_slants(pid, scope, function(cur: { ModelSlant }): { ModelSlant }
						local out: { ModelSlant } = {}
						for _, row in cur do
							if row.id ~= s.id then
								table.insert(out, row)
							end
						end
						return out
					end)
				end,
			}
			local impl_picker = if has_impl
				then ModelPickerControl {
					id_prefix = `{prefix}-model-slant-impl-{s.id}`,
					initial = s.model,
					allow_clear = false,
					inline = inline,
					fallback_key = "shell.workspace.model_slot_default",
					default_model = function(): string?
						return effective_slant_default_model(s.id, scope)
					end,
					on_change = function(cfg: ModelSlotConfig?)
						mutate_slants(pid, scope, function(cur: { ModelSlant }): { ModelSlant }
							for _, row in cur do
								if row.id == s.id then
									row.model = cfg
								end
							end
							return cur
						end)
					end,
				}
				else nil
			local impl_toggle_btn = if has_impl
				then ds.IconButton {
					id = `{prefix}-slant-impl-remove-{s.id}`,
					icon = "close-thin",
					label = ui.t("common.delete"),
					size = "sm",
					tone = "quiet",
					on_click = function()
						mutate_slants(pid, scope, function(cur: { ModelSlant }): { ModelSlant }
							for _, row in cur do
								if row.id == s.id then
									row.has_impl = false
									row.model = nil
								end
							end
							return cur
						end)
					end,
				}
				else ds.IconButton {
					id = `{prefix}-slant-impl-add-{s.id}`,
					icon = "plus",
					label = ui.t("shell.workspace.model_role_implementation"),
					size = "sm",
					tone = "quiet",
					on_click = function()
						mutate_slants(pid, scope, function(cur: { ModelSlant }): { ModelSlant }
							for _, row in cur do
								if row.id == s.id then
									row.has_impl = true
									row.model = random_catalog_model(nil)
								end
							end
							return cur
						end)
					end,
				}
			local impl_instr_btn = paper_icon_btn(`{prefix}-slant-instructions-impl-{s.id}`, function()
				open_instructions_notepad(pid, scope, "implementation", s.id, s.name)
			end)
			if inline then
				table.insert(blocks, ds.Settings.Rule())
				table.insert(blocks, ds.Settings.Row {
					label = s.name,
					control = remove_btn,
				})
				table.insert(blocks, ds.Settings.Rule())
				table.insert(blocks, ds.Settings.Row {
					label = `{s.name} · {locale.s("shell.workspace.model_role_implementation")}`,
					control = ui.row {
						gap = "$space.1",
						items = "center",
						impl_picker,
						impl_instr_btn,
						impl_toggle_btn,
					},
				})
				table.insert(blocks, build_slant_review_presence(pid, scope, s, true))
			else
				table.insert(blocks, ds.Divider {})
				table.insert(blocks, ui.column {
					id = `{prefix}-model-slant-{s.id}`,
					w_full = true,
					gap = "$space.2",
					ui.row {
						w_full = true,
						items = "center",
						gap = "$space.1",
						ui.text { s.name, grow = 1, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.primary" },
						remove_btn,
					},
					ui.column {
						w_full = true,
						gap = "$space.1",
						ui.row {
							w_full = true,
							items = "center",
							gap = "$space.1",
							ui.text { locale.t("shell.workspace.model_role_implementation"), grow = 1, text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.secondary" },
							impl_instr_btn,
							impl_toggle_btn,
						},
						impl_picker,
					},
					build_slant_review_presence(pid, scope, s, false),
				})
			end
		end
		return ui.column { w_full = true, gap = if inline then 0 else "$space.2", blocks }
	end, { w_full = true })
end

local function rule_row(opts: {
	row_id: string,
	edit_id: string,
	label_key: string,
	pid: string?,
	scope: ModelScope,
	kind: NotepadKind,
	inline: boolean?,
}): Node
	local preview = function(): string
		return first_line_preview(read_instruction(opts.pid, opts.scope, opts.kind, nil, true))
	end
	local btn = paper_icon_btn(opts.edit_id, function()
		open_instructions_notepad(opts.pid, opts.scope, opts.kind, nil, nil)
	end)
	if opts.inline then
		return ui.div {
			id = opts.row_id,
			w_full = true,
			ds.Settings.Row {
				label = locale.t(opts.label_key),
				description = preview,
				truncate = true,
				control = btn,
			},
		}
	end
	return ui.row {
		id = opts.row_id,
		w_full = true,
		items = "center",
		gap = "$space.2",
		p = "$space.2",
		rounded = "$radius.md",
		bg = "$surface.base",
		border = 1,
		border_color = "$border.subtle",
		ui.column {
			grow = 1,
			min_w = 0,
			gap = "$space.1",
			ui.text { locale.t(opts.label_key), text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.primary" },
			ui.text { preview, text_size = "$font.size.xs", color = "$text.tertiary", truncate = true },
		},
		btn,
	}
end

function M.global_model_settings_section(): Node
	ensure_model_catalog()
	ensure_engine_task_settings()
	local rows: { Node } = {
		ds.Settings.Row {
			label = ui.t("shell.workspace.model_slot_orchestrator"),
			control = ModelSlotRow {
				slot = "orchestrator",
				label_key = "shell.workspace.model_slot_orchestrator",
				scope = "global",
				inline = true,
				extra_action = paper_icon_btn("global-instructions-orchestrator", function()
					open_instructions_notepad(nil, "global", "orchestrator", nil, nil)
				end),
			},
		},
		ui.column {
			w_full = true,
			ds.Settings.Row {
				label = `{locale.s("shell.workspace.model_group_default")} · {locale.s("shell.workspace.model_role_implementation")}`,
				control = ModelSlotRow {
					slot = "implementation",
					label_key = "shell.workspace.model_role_implementation",
					scope = "global",
					inline = true,
					extra_action = paper_icon_btn("global-instructions-implementation", function()
						open_instructions_notepad(nil, "global", "implementation", nil, nil)
					end),
				},
			},
			build_review_models_presence(nil, "global", true),
		},
		ui.column {
			w_full = true,
			ds.Settings.Row {
				label = ui.t("shell.workspace.model_section_implementation"),
				control = ds.Button {
					id = "global-slant-add",
					tone = "secondary",
					size = "xs",
					on_click = function()
						open_slant_dialog(nil, "global")
					end,
					ui.text { locale.t("shell.workspace.add_slant") },
				},
			},
			build_slants_presence(nil, "global", true),
		},
		ui.div {
			id = "global-task-auto-queue",
			w_full = true,
			px = "$space.4",
			py = "$space.3",
			ds.Checkbox {
				value = function(): boolean
					return get_global_model_pref("queue_without_approval")
				end,
				on_change = function(on: boolean)
					set_global_model_pref("queue_without_approval", on)
				end,
				label = ui.t("shell.workspace.queue_without_approval"),
			},
		},
		ui.column {
			id = "global-task-rules",
			w_full = true,
			ui.div {
				w_full = true,
				px = "$space.4",
				pt = "$space.3",
				pb = "$space.1",
				ui.text { locale.t("shell.workspace.rules"), text_size = "$font.size.xs", weight = "$font.weight.medium", color = "$text.secondary" },
			},
			rule_row {
				row_id = "global-rule-output",
				edit_id = "global-rule-output-edit",
				label_key = "shell.workspace.output_rules",
				pid = nil,
				scope = "global",
				kind = "output_rules",
				inline = true,
			},
			ds.Settings.Rule(),
			rule_row {
				row_id = "global-rule-merge",
				edit_id = "global-rule-merge-edit",
				label_key = "shell.workspace.merge_rules",
				pid = nil,
				scope = "global",
				kind = "merge_rules",
				inline = true,
			},
		},
	}
	return ui.div {
		id = "settings-global-model-settings",
		w_full = true,
		ds.Settings.Section {
			title = ui.t("shell.workspace.model_settings"),
			description = ui.t("shell.workspace.global_model_settings_description"),
			ds.Settings.Group(rows :: any),
		},
	}
end

local function project_name_of(pid: string): string
	for _, project in sessions.projects:peek() do
		if project.id == pid then
			return project.name
		end
	end
	return pid
end

function M.open_model_settings(project_id: string, name: string?)
	ensure_model_catalog()
	ensure_engine_task_settings()
	view.project_popup:set(nil)
	sdlc_matrix.open_matrix(project_id, name or project_name_of(project_id), project_id)
end

function M.model_settings_view(): Node
	ensure_model_catalog()
	ensure_engine_task_settings()
	local header_actions: { Node } = {
		ds.IconButton {
			id = "project-model-expand-matrix",
			icon = "arrow-up-right",
			label = "Expand SDLC Matrix",
			tooltip = "Open full SDLC Matrix",
			size = "sm",
			tone = "quiet",
			disabled = function(): boolean
				return workspace_project() == nil
			end,
			on_click = function()
				local p = workspace_project()
				if p then
					M.open_model_settings(p.id, p.name)
				end
			end,
		},
	}
	return M.project_section("project-view-model-settings", "shell.workspace.model_settings", header_actions,
		ui.presence(function(): string
			local p = workspace_project()
			return if p then p.id else ""
		end, function(pid: string): Node
			if pid == "" then
				return M.choose_project_empty("widget")
			end
			return ProjectScroll {
				gap = "$space.2",
				sdlc_matrix.SidebarLensView {
					project_id = pid,
					rules_project_id = pid,
					on_expand_matrix = function()
						local p = workspace_project()
						M.open_model_settings(pid, if p then p.name else pid)
					end,
				},
			}
		end, { w_full = true, grow = 1, min_h = 0 })
	)
end

-- ---------------------------------------------------------------------------
-- Tasks (persisted per project + Open Kanban in center workspace)
-- ---------------------------------------------------------------------------
local task_open = ui.state("shell_task_dialog_open", false)
local task_project = ui.state("shell_task_dialog_project", "")
local task_edit_id = ui.state("shell_task_dialog_edit_id", nil :: string?)
local task_title = ui.state("shell_task_dialog_title", "")
local task_desc = ui.state("shell_task_dialog_desc", "")
local task_status = ui.state("shell_task_dialog_status", "not_started" :: TaskStatus)

local TASK_STATUSES: { { key: TaskStatus, label_key: string, group_key: string } } = {
	{ key = "needs_you", label_key = "shell.workspace.task_status_needs_you", group_key = "shell.workspace.tasks_needs_you" },
	{ key = "in_progress", label_key = "shell.workspace.task_status_in_progress", group_key = "shell.workspace.tasks_in_progress" },
	{ key = "not_started", label_key = "shell.workspace.task_status_not_started", group_key = "shell.workspace.tasks_not_started" },
	{ key = "done", label_key = "shell.workspace.task_status_done", group_key = "shell.workspace.tasks_done" },
}

local function open_task_dialog(project_id: string, existing: ProjectTask?)
	task_project:set(project_id)
	task_edit_id:set(if existing then existing.id else nil)
	task_title:set(if existing then existing.title else "")
	task_desc:set(if existing then existing.description else "")
	task_status:set(if existing then existing.status else "not_started")
	task_open:set(true)
end

local function save_task_dialog()
	local title = trim(task_title:peek())
	if title == "" then
		return
	end
	local pid = task_project:peek()
	local edit_id = task_edit_id:peek()
	local desc = trim(task_desc:peek())
	local st = task_status:peek()
	local all = table.clone(tasks_store:peek())
	local list = if all[pid] then table.clone(all[pid]) else {}
	local out: { ProjectTask } = {}
	local updated = false
	for _, t in list do
		if edit_id and t.id == edit_id then
			table.insert(out, { id = t.id, title = title, description = desc, status = st })
			updated = true
		else
			table.insert(out, t)
		end
	end
	if not updated then
		table.insert(out, { id = next_id("task"), title = title, description = desc, status = st })
	end
	all[pid] = out
	tasks_store:set(all)
	task_open:set(false)
end

local function delete_task_dialog()
	local edit_id = task_edit_id:peek()
	if not edit_id then
		return
	end
	local pid = task_project:peek()
	local all = table.clone(tasks_store:peek())
	local out: { ProjectTask } = {}
	for _, t in (all[pid] or {}) do
		if t.id ~= edit_id then
			table.insert(out, t)
		end
	end
	all[pid] = out
	tasks_store:set(all)
	task_open:set(false)
end

local function set_task_status(pid: string, id: string, status: TaskStatus)
	local all = table.clone(tasks_store:peek())
	local out: { ProjectTask } = {}
	for _, t in (all[pid] or {}) do
		if t.id == id then
			table.insert(out, { id = t.id, title = t.title, description = t.description, status = status })
		else
			table.insert(out, t)
		end
	end
	all[pid] = out
	tasks_store:set(all)
end

local function launch_task_in_thread(pid: string, title: string, desc: string)
	route.new_chat(pid)
	view.show_project_threads()
	local prompt = if desc ~= "" then `{title}\n\n{desc}` else title
	ui.after(0, function()
		local store = chat_store()
		if store and store.insert then
			store.insert(prompt)
		end
	end)
end

function M.tasks_view(): Node
	local actions: { Node } = {
		ds.IconButton {
			id = "project-task-add",
			icon = "plus",
			label = ui.t("shell.workspace.add_task"),
			size = "sm",
			tone = "quiet",
			disabled = function(): boolean
				return workspace_project() == nil
			end,
			on_click = function()
				local p = workspace_project()
				if p then
					open_task_dialog(p.id, nil)
				end
			end,
		},
		ds.IconButton {
			id = "project-task-kanban",
			icon = "checklist",
			label = ui.t("shell.workspace.open_kanban"),
			size = "sm",
			tone = "quiet",
			disabled = function(): boolean
				return workspace_project() == nil
			end,
			on_click = function()
				local p = workspace_project()
				if p then
					tasks_account.active_project_id:set(p.repositoryId or p.id)
					tasks_account.selected_task_id:set(nil)
					view.project_popup:set(nil)
					view.open_workspace("tasks")
				end
			end,
		},
		ds.IconButton {
			id = "project-task-chat",
			icon = "chat-round-line",
			label = ui.t("shell.workspace.talk_to_orchestrator"),
			size = "sm",
			tone = "quiet",
			disabled = function(): boolean
				return workspace_project() == nil
			end,
			on_click = function()
				local p = workspace_project()
				if not p then
					return
				end
				require("@app/screens/shell/tasks").open_orchestrator(p.id)
			end,
		},
	}
	return M.project_section("project-view-tasks", "shell.workspace.tasks", actions,
		ui.presence(function(): string
			local p = workspace_project()
			return if p then p.id else ""
		end, function(pid: string): Node
			if pid == "" then
				return M.choose_project_empty("checklist")
			end
			return ui.presence(function(): string
				local list = tasks_store:get()[pid] or {}
				local parts = { tostring(#list) }
				for _, t in list do
					table.insert(parts, t.id .. ":" .. t.status .. ":" .. t.title)
				end
				return table.concat(parts, "|")
			end, function(): Node
				local list = tasks_store:peek()[pid] or {}
				if #list == 0 then
					return ds.EmptyState {
						icon = "checklist",
						size = "sm",
						fill = true,
						title = ui.t("shell.workspace.tasks_empty"),
					}
				end
				local groups: { Node } = {}
				for i = 1, 3 do
					local def = TASK_STATUSES[i]
					local matches: { ProjectTask } = {}
					for _, t in list do
						if t.status == def.key then
							table.insert(matches, t)
						end
					end
					local rows: { Node } = {}
					for _, m in matches do
						local item = m
						local state: ds.TaskStatusState = if item.status == "not_started" then "idle" else item.status
						table.insert(rows, M.project_nav_row(`project-task-row-{item.id}`, ds.TaskStatusIcon { state = state, size = 14 }, item.title, function()
							open_task_dialog(pid, item)
						end))
					end
					table.insert(groups, ui.column {
						w_full = true,
						gap = "$space.1",
						ui.text { locale.t(def.group_key, { n = #matches }), text_size = "$font.size.xs", line_height = "$font.line.xs", weight = "$font.weight.medium", color = "$text.tertiary" },
						rows,
					})
				end
				return ProjectScroll {
					gap = "$space.2",
					groups,
				}
			end, { w_full = true, grow = 1, min_h = 0 })
		end, { w_full = true, grow = 1, min_h = 0 })
	)
end

-- ---------------------------------------------------------------------------
-- Project Pull Requests
-- ---------------------------------------------------------------------------
function M.project_pull_requests_view(settings: boolean?): Node
	local body = ui.presence(function(): string
		local p = workspace_project()
		if not p then
			return "no-project"
		end
		return if project_repo(p) then "repository" else "no-repository"
	end, function(kind: string): Node
		if kind == "no-project" then
			return M.choose_project_empty("pull-request")
		elseif kind == "no-repository" then
			return ds.EmptyState {
				icon = "pull-request",
				size = "sm",
				fill = true,
				title = ui.t("shell.workspace.project_pr_no_repository"),
				body = ui.t("shell.workspace.project_pr_no_repository_body"),
			}
		end
		local rows: { Node } = {}
		if has_github_pulls_page() then
			table.insert(rows, tool_link(settings, "project-pr-open-board", "pull-request", ui.t("shell.workspace.browse_pull_requests"), function()
				open_github_pulls(workspace_project())
			end))
		end
		table.insert(rows, tool_link(settings, "project-pr-open-github", "arrow-up-right", ui.t("shell.workspace.open_on_github"), function()
			local repo = project_repo(workspace_project())
			if repo then
				ui.invoke("open_url", repo_web_url(repo, "/pulls"))
			end
		end))
		return if settings then ds.Settings.Group { table.unpack(rows) } else ui.column {
			w_full = true, grow = 1, min_h = 0, px = "$space.1", py = "$space.1", gap = "$space.2",
			table.unpack(rows),
		}
	end, { w_full = true, grow = 1, min_h = 0 })
	return if settings then body else M.project_section("project-view-pull-requests", "shell.workspace.pull_requests", nil, body)
end

function M.archived_view(project_id: string): Node
	local query = ui.use_state("")
	local matches = ui.computed(function(): { sessions.Chat }
		local selected: { sessions.Chat } = {}
		local search = string.lower(trim(query:get()))
		for _, chat in sessions.now:get().archived or {} do
			local title = if chat.title ~= "" then chat.title else locale.s("settings.archived.untitled")
			if chat.project == project_id and string.find(string.lower(title), search, 1, true) then
				table.insert(selected, chat)
			end
		end
		return selected
	end)
	return ds.Settings.Page {
		title = ui.t("shell.workspace.archived_chats"),
		description = ui.t("shell.workspace.project_archived_description"),
		trail_top = true,
		trail = ds.TextField {
			value = query,
			name = ui.t("settings.archived.search"),
			placeholder = ui.t("settings.archived.search"),
			clearable = true,
			w = 200,
		},
		ds.Settings.Section {
			title = ui.t("shell.workspace.project_archived_section"),
			ui.show(function() return #matches:get() == 0 end, ds.EmptyState {
				icon = "archive-minimalistic",
				size = "sm",
				title = function()
					return locale.s(if trim(query:get()) == "" then "shell.workspace.project_archived_empty" else "settings.archived.none_match", { q = query:get() })
				end,
			}),
			ds.Settings.Each(matches, function(chat: sessions.Chat, _, row: State<sessions.Chat>): Node
				return ui.div {
					id = `project-archived-row-{chat.id}`,
					w_full = true,
					ds.Settings.Row {
						icon = "chat-round-line",
						label = function()
							local title = row:get().title
							return if title ~= "" then title else locale.s("settings.archived.untitled")
						end,
						control = ui.row {
							gap = "$space.1",
							ds.IconButton {
								id = `project-archived-open-{chat.id}`, icon = "arrow-up-right", label = ui.t("shell.workspace.project_archived_open"),
								size = "sm", tone = "quiet", on_click = function() route.open_session(chat.id) end,
							},
							ds.IconButton {
								icon = "archive-up-minimalistic", label = ui.t("settings.archived.restore"), size = "sm", tone = "quiet",
								on_click = function() sessions.unarchive(chat.id) end,
							},
							ds.IconButton {
								icon = "trash-bin-minimalistic", label = ui.t("common.delete"), size = "sm", tone = "danger",
								on_click = function() sessions.delete(chat.id) end,
							},
						},
					},
				}
			end, { key = function(chat: sessions.Chat) return chat.id end }),
		},
	}
end

-- Dialogs mounted in the sidebar.
function M.dialogs(): Node
	return ui.div {
		sdlc_matrix.Dialogs(),
		-- Create / edit meta-plan document dialog
		ds.Dialog {
			open = doc_edit_open,
			title = function(): string
				return locale.s(if doc_edit_id:get() then "shell.workspace.edit_document" else "shell.workspace.new_document")
			end,
			size = "md",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(doc_edit_title:get()) == ""
				end,
				on_click = save_doc_dialog,
			},
			build = function(): Node
				return ui.column {
					w_full = true,
					gap = "$space.3",
					ds.TextField {
						value = doc_edit_title,
						label = ui.t("shell.workspace.document_title"),
						placeholder = function(): string return locale.s("shell.workspace.document_title") end,
						autofocus = true,
						w_full = true,
					},
					ds.TextArea {
						value = doc_edit_content,
						label = ui.t("shell.workspace.document_content"),
						placeholder = ui.t("shell.workspace.document_content"),
						rows = 6,
						max_rows = 12,
						w_full = true,
					},
					ui.row {
						w_full = true,
						gap = "$space.2",
						ds.Button {
							id = "project-doc-send",
							tone = "secondary",
							size = "xs",
							disabled = function(): boolean
								return trim(doc_edit_title:get()) == ""
							end,
							on_click = send_doc_to_thread,
							ui.text { locale.t("shell.workspace.send_to_thread") },
						},
						if doc_edit_id:peek()
							then ds.Button {
								id = "project-doc-delete",
								tone = "danger",
								size = "xs",
								on_click = delete_doc_dialog,
								ui.text { locale.t("common.delete") },
							}
							else nil,
					},
				}
			end,
		},

		-- New document folder dialog
		ds.Dialog {
			open = doc_folder_open,
			title = function(): string
				return locale.s("shell.workspace.new_folder")
			end,
			size = "sm",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(doc_folder_name:get()) == ""
				end,
				on_click = save_doc_folder_dialog,
			},
			build = function(): Node
				return ds.TextField { value = doc_folder_name, label = ui.t("shell.workspace.new_folder_name"), autofocus = true, w_full = true }
			end,
		},

		-- Add / edit task dialog
		ds.Dialog {
			open = task_open,
			title = function(): string
				return locale.s(if task_edit_id:get() then "shell.workspace.edit_task" else "shell.workspace.add_task")
			end,
			size = "sm",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(task_title:get()) == ""
				end,
				on_click = save_task_dialog,
			},
			build = function(): Node
				local buttons: { Node } = {}
				for _, def in TASK_STATUSES do
					local d = def
					table.insert(buttons, ds.Button {
						id = `task-status-{d.key}`,
						tone = "ghost",
						size = "xs",
						selected = function(): boolean
							return task_status:get() == d.key
						end,
						on_click = function()
							task_status:set(d.key)
						end,
						ui.text { locale.t(d.label_key) },
					})
				end
				return ui.column {
					w_full = true,
					gap = "$space.3",
					ds.TextField {
						value = task_title,
						label = ui.t("shell.workspace.task_title"),
						placeholder = function(): string return locale.s("shell.workspace.task_title") end,
						autofocus = true,
						w_full = true,
					},
					ds.TextField {
						value = task_desc,
						label = ui.t("shell.workspace.task_description"),
						placeholder = function(): string return locale.s("shell.workspace.task_description") end,
						w_full = true,
					},
					ui.row { w_full = true, gap = "$space.1", wrap = true, buttons },
					if task_edit_id:peek() then ui.row {
						w_full = true,
						gap = "$space.2",
						ds.Button {
							tone = "secondary",
							size = "xs",
							on_click = function()
								local pid = task_project:peek()
								local title = trim(task_title:peek())
								local desc = trim(task_desc:peek())
								task_open:set(false)
								if pid ~= "" and title ~= "" then
									launch_task_in_thread(pid, title, desc)
								end
							end,
							ui.text { locale.t("shell.workspace.start_thread") },
						},
						ds.Button {
							tone = "danger",
							size = "xs",
							on_click = delete_task_dialog,
							ui.text { locale.t("common.delete") },
						},
					} else nil,
				}
			end,
		},

		-- Add / edit workflow dialog
		ds.Dialog {
			open = wf_open,
			title = function(): string
				return locale.s(if wf_edit_id:get() then "shell.workspace.edit_workflow" else "shell.workspace.add_workflow")
			end,
			size = "sm",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(wf_name:get()) == "" or trim(wf_instructions:get()) == ""
				end,
				on_click = save_workflow_dialog,
			},
			build = function(): Node
				return ui.column {
					w_full = true,
					gap = "$space.3",
					ds.TextField { value = wf_name, label = ui.t("shell.workspace.item_name"), autofocus = true, w_full = true },
					ds.TextField { value = wf_instructions, label = ui.t("shell.workspace.workflow_instructions"), w_full = true },
					if wf_edit_id:peek() then ds.Button { tone = "danger", size = "xs", on_click = delete_workflow_dialog, ui.text { locale.t("common.delete") } } else nil,
				}
			end,
		},

		-- Add / edit source dialog
		ds.Dialog {
			open = src_open,
			title = function(): string
				return locale.s(if src_edit_id:get() then "shell.workspace.edit_source" else "shell.workspace.add_source")
			end,
			size = "sm",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(src_name:get()) == "" or not string.match(trim(src_url:get()), "^https?://")
				end,
				on_click = save_source_dialog,
			},
			build = function(): Node
				return ui.column {
					w_full = true,
					gap = "$space.3",
					ds.TextField { value = src_name, label = ui.t("shell.workspace.item_name"), autofocus = true, w_full = true },
					ds.TextField { value = src_url, label = ui.t("shell.workspace.source_url"), w_full = true },
					if src_edit_id:peek() then ds.Button { tone = "danger", size = "xs", on_click = delete_source_dialog, ui.text { locale.t("common.delete") } } else nil,
				}
			end,
		},

		-- Add / edit command dialog
		ds.Dialog {
			open = cmd_open,
			title = function(): string
				return locale.s(if cmd_edit_id:get() then "shell.workspace.edit_command" else "shell.workspace.add_command")
			end,
			size = "sm",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(cmd_name:get()) == "" or trim(cmd_command:get()) == ""
				end,
				on_click = save_command_dialog,
			},
			build = function(): Node
				return ui.column {
					w_full = true,
					gap = "$space.3",
					ds.TextField { value = cmd_name, label = ui.t("shell.workspace.item_name"), autofocus = true, w_full = true },
					ds.TextField { value = cmd_command, label = ui.t("shell.workspace.command_shell"), w_full = true },
					if cmd_edit_id:peek() then ds.Button { tone = "danger", size = "xs", on_click = delete_command_dialog, ui.text { locale.t("common.delete") } } else nil,
				}
			end,
		},

		-- Create / edit section dialog
		ds.Dialog {
			open = sec_open,
			title = function(): string
				return locale.s(if sec_edit_id:get() then "shell.workspace.edit_section" else "shell.workspace.create_section")
			end,
			size = "sm",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(sec_name:get()) == ""
				end,
				on_click = save_section_dialog,
			},
			build = function(): Node
				local checks: { Node } = {}
				for _, cand in sec_candidates:peek() do
					local c = cand
					table.insert(checks, ds.Button {
						tone = "ghost",
						size = "xs",
						w_full = true,
						justify = "start",
						selected = function(): boolean
							return table.find(sec_selected:get(), c.id) ~= nil
						end,
						on_click = function()
							toggle_sec_item(c.id)
						end,
						ui.text {
							function(): string
								local prefix = if table.find(sec_selected:get(), c.id) then "✓ " else ""
								return prefix .. c.name
							end,
						},
					})
				end
				return ui.column {
					w_full = true,
					gap = "$space.3",
					ds.TextField { value = sec_name, label = ui.t("shell.workspace.section_name"), autofocus = true, w_full = true },
					if #checks > 0 then ui.column { w_full = true, gap = "$space.1", checks } else nil,
					if sec_edit_id:peek() then ds.Button { tone = "danger", size = "xs", on_click = delete_section_dialog, ui.text { locale.t("common.delete") } } else nil,
				}
			end,
		},

		-- Add implementation slant dialog
		ds.Dialog {
			open = slant_open,
			title = function(): string
				return locale.s("shell.workspace.add_slant")
			end,
			size = "md",
			confirm = {
				label = ui.t("common.save") :: any,
				disabled = function(): boolean
					return trim(slant_name:get()) == ""
				end,
				on_click = save_slant_dialog,
			},
			build = function(): Node
				local epoch = slant_epoch:peek()
				return ui.column {
					w_full = true,
					gap = "$space.3",
					ds.TextField { value = slant_name, label = ui.t("shell.workspace.slant_name"), autofocus = true, w_full = true },
					ui.presence(function(): string
						return `{epoch}|{if slant_has_impl:get() then "1" else "0"}`
					end, function(key: string): Node
						if string.sub(key, -1) == "0" then
							return ui.row {
								w_full = true,
								items = "center",
								gap = "$space.1",
								ui.text { locale.t("shell.workspace.model_role_implementation"), grow = 1, text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.secondary" },
								ds.IconButton {
									id = "slant-dialog-impl-add",
									icon = "plus",
									label = ui.t("shell.workspace.model_role_implementation"),
									size = "sm",
									tone = "quiet",
									on_click = function()
										slant_impl_model:set(random_catalog_model(nil))
										slant_has_impl:set(true)
									end,
								},
							}
						end
						return ui.column {
							w_full = true,
							gap = "$space.1",
							ui.row {
								w_full = true,
								items = "center",
								gap = "$space.1",
								ui.text { locale.t("shell.workspace.model_role_implementation"), grow = 1, text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.secondary" },
								ds.IconButton {
									id = "slant-dialog-impl-remove",
									icon = "close-thin",
									label = ui.t("common.delete"),
									size = "sm",
									tone = "quiet",
									on_click = function()
										slant_has_impl:set(false)
										slant_impl_model:set(nil)
									end,
								},
							},
							ModelPickerControl {
								id_prefix = `slant-dialog-impl-{epoch}`,
								initial = slant_impl_model:peek(),
								allow_clear = false,
								fallback_key = "shell.workspace.model_slot_default",
								default_model = catalog_default_model,
								on_change = function(cfg: ModelSlotConfig?)
									slant_impl_model:set(cfg)
								end,
							},
						}
					end, { w_full = true }),
					build_review_block {
						presence_key = function(): string
							local revs = slant_review_models:get()
							local mode = if slant_council:get() then "council" else "independent"
							return `{epoch}|{mode}|{tostring(#revs)}`
						end,
						inline = false,
						header_label = ui.t("shell.workspace.model_role_review"),
						id_prefix = `slant-dialog-review-model-{epoch}`,
						remove_prefix = "slant-dialog-review-remove",
						council_id = "slant-dialog-council",
						add_id = "slant-dialog-review-add",
						remove_all_id = "slant-dialog-review-remove-all",
						read_list = function(reactive: boolean): { ModelSlotConfig }
							return if reactive then slant_review_models:get() else slant_review_models:peek()
						end,
						read_mode = function(reactive: boolean): ReviewMode
							local on = if reactive then slant_council:get() else slant_council:peek()
							return if on then "council" else "independent"
						end,
						default_model_at = function(): string?
							return catalog_default_model()
						end,
						on_add = function(_: { ModelSlotConfig })
							local cur = clone_slot_list(slant_review_models:peek())
							table.insert(cur, random_catalog_model(existing_model_ids(cur)))
							slant_review_models:set(cur)
						end,
						on_clear = function()
							slant_council:set(false)
							slant_review_models:set({})
						end,
						on_set_mode = function(on: boolean)
							slant_council:set(on)
							if not on then
								local cur = clone_slot_list(slant_review_models:peek())
								if #cur > 1 then
									slant_review_models:set({ cur[1] })
								end
							end
						end,
						on_update_at = function(idx: number, cfg: ModelSlotConfig?)
							local cur = clone_slot_list(slant_review_models:peek())
							cur[idx] = cfg or {}
							slant_review_models:set(cur)
						end,
						on_remove_at = function(idx: number)
							local cur = clone_slot_list(slant_review_models:peek())
							table.remove(cur, idx)
							slant_review_models:set(cur)
						end,
					},
				}
			end,
		},

		-- Skill-like text instructions & rules Notepad dialog
		ds.Dialog {
			open = notepad_open,
			title = function(): string
				return notepad_title:get()
			end,
			size = "md",
			confirm = {
				label = ui.t("common.save") :: any,
				on_click = save_instructions_notepad,
			},
			build = function(): Node
				return ui.column {
					id = "instructions-notepad-dialog",
					w_full = true,
					gap = "$space.3",
					ui.text {
						locale.t("shell.workspace.instructions_notepad_hint"),
						text_size = "$font.size.xs",
						color = "$text.tertiary",
						wrap = true,
					},
					ui.div {
						id = "instructions-notepad-textarea",
						w_full = true,
						ds.TextArea {
							value = notepad_text,
							name = notepad_title,
							rows = 10,
							max_rows = 18,
							w_full = true,
							autofocus = true,
						},
					},
					ui.row {
						w_full = true,
						justify = "between",
						items = "center",
						ds.Button {
							id = "instructions-notepad-reset",
							tone = "ghost",
							size = "xs",
							on_click = reset_instructions_notepad,
							ui.text { locale.t("shell.workspace.reset_to_preset") },
						},
					},
				}
			end,
		},
	}
end

return M
