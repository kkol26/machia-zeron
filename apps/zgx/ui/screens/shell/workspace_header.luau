local ds = require("@ds")
local route = require("@app/screens/shell/route")
local sessions = require("@account/sessions")
local files = require("@app/screens/files/api")
local panel_state = require("@app/screens/panel/state")
local view = require("@app/screens/shell/view")
local store = require("@app/screens/chat/store")
local Menu = require("@ds/menu")
local SidebarIcon = require("@ds/sidebar_icon")
local ModelMaker = require("@ds/model_maker")
local project_look = require("@app/screens/shell/project_look")

local ChatActions = require("@app/screens/chat/actions")
local M = {}
local open_target = ui.persist("workspace_open_target", "external")
local apps = ui.state("workspace_open_apps", nil :: { any }?)
local discovering = false

local function lookup_chat(id: string?): sessions.Chat?
	local now = sessions.now:get()
	for _, list in { now.chats, now.archived or {} } do
		for _, entry in list do
			if entry.id == id then return entry end
		end
	end
	return nil
end

function M.chat_project(id: string?): sessions.Project?
	local chat = lookup_chat(id)
	if not chat or not chat.project then return nil end
	for _, project in sessions.projects:get() do
		if project.id == chat.project then return project end
	end
	return nil
end

function M.project_tile(project: () -> string?, name: () -> string): Node
	local look = ui.computed(function()
		return project_look.by_id(project())
	end)
	return ds.Tile {
		size = 18,
		label = name,
		project = project,
		hue = function()
			local current = look:get()
			return if current then current.hue else project_look.hue(project() or name())
		end,
		src = function()
			local current = look:get()
			return if current then current.src else nil
		end,
		emoji = function()
			local current = look:get()
			return if current then current.emoji else nil
		end,
	}
end

function M.project_label(project: () -> string?, name: () -> string, max_width: number, compact: State<boolean>?): Node
	local label = ds.FadeText {
		name, text_size = "$font.size.sm", weight = "$font.weight.medium",
		color = "$text.secondary", min_w = 0, max_w = max_width,
	}
	return ui.row {
		min_w = 0, items = "center", gap = "$space.2",
		ui.show(function() return project() ~= nil end, M.project_tile(project, name)),
		if compact then ui.show(function() return not compact:get() end, label) else label,
	}
end

function M.divider(compact: State<boolean>?): Node
	return ui.row {
		class = "workspace-divider",
		hidden = compact, w = 8, h = 22, shrink = 0, items = "center", justify = "center",
		-- The switcher's chevrons sit farther inside their button than the provider mark.
		ml = ui.raw(-4, "balance the visible gap beside the project switcher"), mr = "$space.1",
		aria_hidden = true, pointer_events = "none",
		ui.div { w = 1.5, h = 22, bg = "$text.tertiary", rotate = 17 },
	}
end

function M.title(mark: Node, label: Node): Node
	return ui.row { min_w = 0, items = "center", gap = "$space.2", mark, label }
end

local PROVIDER_MARKS = {
	anthropic = "provider-anthropic", openai = "provider-openai", ["openai-api"] = "provider-openai",
	codex = "provider-openai", google = "provider-gemini", gemini = "provider-gemini",
	xai = "grok", grok = "grok", openrouter = "provider-openrouter", deepseek = "provider-deepseek",
}

local function provider_name(record: sessions.Chat?, shown: store.Session?, catalog: store.Catalog): string
	local session = shown or record
	if not session then return "" end
	local model = session.model or (record and record.model) or ""
	local harness = session.harness or (record and record.harness)
	local maker = ModelMaker(harness or session.agent, model)
	if maker then return maker end
	for _, entry in catalog.models do
		if entry.value == model and (not harness or entry.harness == harness) and entry.provider then
			local mark = PROVIDER_MARKS[string.lower(entry.provider.id)]
			if mark then return mark end
		end
	end
	local family = string.lower(model)
	if family:find("grok", 1, true) then return "grok" end
	if family:find("claude", 1, true) then return "provider-anthropic" end
	if family:find("gemini", 1, true) then return "provider-gemini" end
	if family:find("gpt", 1, true) or family:find("codex", 1, true) then return "provider-openai" end
	if family:find("deepseek", 1, true) then return "provider-deepseek" end
	local agent = session.agent or (record and record.agent)
	local key = harness or agent or ""
	if key == "claude" or key == "claude-code" then return "provider-anthropic" end
	return PROVIDER_MARKS[key] or ""
end

function M.provider_mark(chat: () -> string?): Node
	return ui.presence(function(): string
		local id = chat()
		local shown = store.session:get()
		return provider_name(lookup_chat(id), if shown and shown.id == id then shown else nil, store.catalog:get())
	end, function(mark: string): Node
		if mark == "" then return ds.Icon { name = "chat-round-line", size = 14 } end
		return ui.div { id = `chat-provider-{mark}`, ds.Mark { name = mark, size = 14, bare = true } }
	end, { w = 14, h = 14, shrink = 0 })
end

local function glyph(name: any): Node
	return ui.svg {
		src = function()
			return `assets/icons/ui/workspace-{if type(name) == "function" then name() else name}.svg`
		end,
		w = 14, h = 14, shrink = 0, tint = "currentColor", aria_hidden = true,
	}
end

function M.button(id: string, label: any, icon: any, click: () -> (), selected: any?, glyph: Node?): Node
	return ds.IconButton {
		id = id, label = label, w = 24, h = 24, size = "sm", tone = "normal",
		tooltip_side = "bottom", on_click = click, lit = selected,
		glyph or ds.Icon { name = icon, size = 14 },
	}
end

-- Dropdown handles keyboard navigation, dismissal and placement outside the pane's clip.
function M.menu(id: string, label: string, icon: any, choices: () -> { any }, options: any?): Node
	local value = ui.use_state(nil :: string?)
	local on_choose = options and options.on_choose
	return ds.Dropdown {
		value = value,
		label = label,
		items = if on_choose
			then choices
			else function(): { any }
				local items: { any } = {}
				for _, choice in choices() do
					table.insert(items, {
						value = choice.value, label = choice.label, icon = choice.icon,
						disabled = choice.disabled, hint = choice.hint, description = choice.description,
						src = choice.src, emoji = choice.emoji, hue = choice.hue, project = choice.project, mark = choice.mark,
						image_fallback = choice.image_fallback,
					})
				end
				return items
			end,
		search = if options and options.search then options.search else false,
		width = if options and options.width then options.width else 208,
		list_max_height = if options then options.list_max_height else nil,
		placement = { side = "bottom", align = if options and options.align then options.align else "end", offset = 6 },
		on_choose = function(which: string)
			if on_choose then
				on_choose(which)
			else
				for _, choice in choices() do
					if choice.value == which and not choice.disabled and choice.run then
						choice.run()
						break
					end
				end
			end
			value:set(nil)
		end,
		on_open = if options then options.on_open else nil,
		trigger = function(menu: any): Node
			return M.button(id, label, icon, menu.toggle, menu.open, if options then options.glyph else nil)
		end,
	}
end

function M.project_switcher(id: string, on_select: ((sessions.Project) -> ())?, glyph: Node?): Node
	return M.menu(id, "Switch project", "chevrons-up-down", function(): { any }
		local choices: { any } = {}
		for _, project in route.projects:get() do
			local choice = table.clone(project) :: any
			choice.run = function()
				local now = sessions.now:peek()
				local target: sessions.Project? = nil
				for _, candidate in now.projects do
					if candidate.id == project.value then
						target = candidate
						break
					end
				end
				if not target then return end
				if on_select then
					on_select(target)
					return
				end
				local latest: sessions.Chat? = nil
				for _, chat in now.chats do
					if chat.project == target.id and (not latest or chat.updated > latest.updated) then
						latest = chat
					end
				end
				ui.batch(function()
					view.project:set(target.id)
					local current = route.session:peek()
					if current and current.project == target.id then return end
					if latest then
						route.open_session(latest.id)
					else
						route.new_chat(target.id, target.device)
					end
				end)
			end
			table.insert(choices, choice)
		end
		return choices
	end, { width = 270, align = "start", search = "Search projects…", glyph = glyph })
end

function M.tool_title(tab: any): string
	if tab.kind == "files" then return "Files" end
	if tab.kind == "browser" then return tab.title or tab.url or "Browser" end
	if tab.kind == "terminal" then
		return tab.title or (if (tab.n or 1) > 1 then `Terminal {tab.n}` else "Terminal")
	end
	return tab.title or "Side chat"
end

function M.tool_icon(tab: any): string
	return tab.icon or ({ files = "folder", browser = "global", terminal = "terminal", side_chat = "side-chat", subagent = "list" })[tab.kind] or "widget"
end

export type SwitchContext = {
	project: () -> sessions.Project?,
	chat: () -> string?,
	reveal: () -> (),
	tool_scope: string?,
}

local function switch_choices(select: ((string, string) -> ())?, context: SwitchContext?): { any }
	local project = if context then context.project() else route.project:get()
	local current = if context then lookup_chat(context.chat()) else route.session:get()
	local choices: { any } = {}
	local function tools_of(key: string, owner: string?, title: string?)
		for _, tab in panel_state.of(key).tabs do
			table.insert(choices, {
				value = `{key}/{tab.id}`, label = M.tool_title(tab), icon = M.tool_icon(tab), hint = title,
				run = function()
					if context and context.tool_scope == key and select then
						select(key, tab.id)
						return
					end
					if context then context.reveal() end
					if select and owner == (current and current.id) then
						select(key, tab.id)
					else
						if owner and (context or not current or owner ~= current.id) then
							route.open_session(owner)
						elseif not owner and (context or current) and project then
							route.new_chat(project.id, project.device)
						end
						panel_state.activate(key, tab.id)
						view.set_files(true)
					end
				end,
			})
		end
	end
	if context and context.tool_scope then
		tools_of(context.tool_scope, nil, nil)
		return choices
	end
	local shown = store.session:get()
	local catalog = store.catalog:get()
	for _, chat in sessions.now:get().chats do
		if (project and chat.project == project.id) or (current and chat.id == current.id) then
			local mark = provider_name(chat, if shown and shown.id == chat.id then shown else nil, catalog)
			table.insert(choices, {
				value = `chat/{chat.id}`, label = chat.title,
				mark = if mark ~= "" then mark else nil,
				icon = if mark == "" then "chat-round-line" else nil,
				run = function()
					if context then context.reveal() end
					route.open_session(chat.id)
				end,
			})
			tools_of(`chat:{chat.id}`, chat.id, chat.title)
		end
	end
	if project then
		tools_of(`project:{project.id}`, nil, project.name)
	end
	return choices
end

function M.switcher(id: string, select: ((string, string) -> ())?, context: SwitchContext?): Node
	return M.menu(id, "Switch project chat or tool", "chevrons-up-down", function()
		return switch_choices(select, context)
	end, { width = 310, align = "start", search = "Search project chats and tools…" })
end

local DIRECTIONS: { SidebarIcon.Side } = { "left", "right", "top", "bottom" }
local LABELS: { [SidebarIcon.Side]: string } = { left = "Left", right = "Right", top = "Above", bottom = "Below" }

function M.tools_overflow(id: string, tools: () -> { any }, select: ((string, string) -> ())?,
	split: (string) -> (), move: (string) -> (), fill: (boolean) -> (), expanded: () -> boolean, close: () -> (), context: SwitchContext?): Node
	return M.menu(id, "More pane actions", "more-horizontal", function()
		local filled = expanded()
		local rows: { any } = {
			{ value = "fill", label = if filled then "Show all panes" else "Fill pane", run = function() fill(not filled) end },
			{ value = "close-pane", label = "Close tools pane", icon = "close", run = close },
		}
		for _, choice in tools() do
			local item = table.clone(choice)
			item.label = "Open " .. choice.label
			table.insert(rows, item)
		end
		for _, edge in DIRECTIONS do
			table.insert(rows, { value = "split-" .. edge, label = "Split " .. LABELS[edge], icon = "split-columns", run = function()
				view.split_direction:set(edge)
				split(edge)
			end })
		end
		for _, edge in DIRECTIONS do
			table.insert(rows, { value = "move-" .. edge, label = "Move " .. LABELS[edge], run = function() move(edge) end })
		end
		for _, choice in switch_choices(select, context) do
			choice.label = "Switch to " .. choice.label
			table.insert(rows, choice)
		end
		return rows
	end, { width = 260, search = "Search pane actions…", list_max_height = 368 })
end

local function layout_menu(id: string, label: string, icon: Node, groups: any): Node
	local opened = ui.use_state(false)
	local anchor = M.button(id, label, nil, function() opened:toggle() end, opened, icon)
	local rows: { Node } = {}
	for _, group in groups do
		local buttons: { Node } = {}
		for _, item in group.items do
			local button = Menu.look {
				id = item.id, label = item.label, tooltip = item.label,
				w = 30, h = 28, m = 0, justify = "center", color = "$text.secondary",
				bg = function() return if item.selected and item.selected() then "$pressed" else "#00000000" end,
				hover = { bg = "$hover", color = "$text.primary" },
				on_click = function()
					opened:set(false)
					item.action()
				end,
				item.icon,
			}
			button.w_full = nil
			button.px = 0
			button.py = 0
			table.insert(buttons, ui.menu_item(button))
		end
		local row = ui.column {
			gap = "$zeron.space.hair", w_full = true,
			ds.Text { group.label, text_size = "$font.size.xs", color = "$text.tertiary" },
			ui.row {
				w_full = true, gap = "$space.1",
				justify = if #buttons == #DIRECTIONS then "between" else "start",
				table.unpack(buttons),
			},
		}
		table.insert(rows, if group.visible then ui.show(group.visible, row) else row)
	end
	return ui.menu(Menu.panel {
		open = opened, anchor = anchor, placement = { side = "bottom", align = "end", offset = 6 },
		w = 176,
		ui.column { id = id .. "-choices", p = "$space.2", gap = "$space.2", table.unpack(rows) },
	})
end

function M.layout(id: string, split: (string) -> (), move: (string) -> (), fill: (boolean) -> (), expanded: () -> boolean, has_split: (() -> boolean)?, compact: State<boolean>?): Node
	local function open(edge: string)
		view.split_direction:set(edge)
		split(edge)
	end
	local function choices(verb: string, action: (string) -> (), prefix: string?): { any }
		local list = {}
		for _, edge in DIRECTIONS do
			local choice_id = (prefix or id) .. "-" .. string.lower(verb) .. "-" .. edge
			table.insert(list, {
				id = choice_id,
				label = verb .. " " .. LABELS[edge],
				icon = SidebarIcon { id = choice_id .. "-icon", side = edge, size = 16 },
				selected = if verb == "Split" then function() return view.split_direction:get() == edge end else nil,
				action = function() action(edge) end,
			})
		end
		return list
	end
	return ui.row {
		shrink = 0, items = "center", gap = "$space.1",
		ui.row {
			hidden = compact,
			items = "center", border = 1, border_color = "$border", rounded = "$radius.md",
			M.button(id .. "-split", "Split pane", nil, function() open(view.split_direction:peek()) end, nil,
				ui.presence(function() return view.split_direction:get() end, function(edge: string)
					return SidebarIcon { id = id .. "-split-icon", side = edge :: SidebarIcon.Side, size = 16 }
				end, { w = 16, h = 16, shrink = 0 })),
			ui.div { w = 1, h = 24, bg = "$border" },
			layout_menu(id .. "-split-direction", "Split direction", glyph("alt-arrow-down"), {
				{ label = "Split", items = choices("Split", open) },
			}),
		},
		layout_menu(id .. "-layout", "Pane layout", glyph(function()
			return if expanded() then "collapse-arrows" else "expand-arrows"
		end), {
			{ label = "Move", items = choices("Move", move) },
			{ label = "Fill and arrange", visible = has_split, items = {
				{ id = id .. "-fill", label = "Fill pane", icon = glyph("window-maximize"), selected = expanded, action = function() fill(true) end },
				{ id = id .. "-restore", label = "Show all panes", icon = glyph("split-columns"), selected = function() return not expanded() end, action = function() fill(false) end },
			} },
			if compact then {
				label = "Split", visible = function() return compact:get() end,
				items = choices("Split", open, id .. "-layout"),
			} else nil,
		}),
	}
end

type ToolControls = {
	id: string,
	add: Node,
	compact: State<boolean>,
	choices: () -> { any },
	select: ((string, string) -> ())?,
	context: SwitchContext?,
	split: (string) -> (),
	move: (string) -> (),
	fill: (boolean) -> (),
	filled: () -> boolean,
	has_split: (() -> boolean)?,
	close: () -> (),
	close_label: string,
}

-- These are direct children of the header row. The spacer takes the room
-- left by the tabs, keeping the layout and close controls at the pane edge.
function M.tool_controls(props: ToolControls): { Node }
	local id = props.id
	return {
		ui.row {
			hidden = props.compact, shrink = 0, items = "center",
			props.add,
			M.switcher(id .. "-switcher", props.select, props.context),
		},
		ui.div { grow = 1, min_w = 0 },
		ui.row {
			hidden = props.compact, shrink = 0, items = "center",
			M.layout(id, props.split, props.move, props.fill, props.filled, props.has_split),
			M.button(id .. "-close", props.close_label, "close", props.close),
		},
		ui.show(function() return props.compact:get() end,
			M.tools_overflow(id .. "-more", props.choices, props.select, props.split, props.move,
				props.fill, props.filled, props.close, props.context)),
	}
end

local function load_apps()
	if apps:peek() ~= nil or discovering then return end
	discovering = true
	local function finish(result: any)
		discovering = false
		apps:set(if type(result) == "table" then result else {})
	end
	local ok, request = pcall(ui.call, "files.workspace_apps", {})
	if ok then
		request:after(finish, function() finish({}) end)
	else
		finish({})
	end
end

local APP_HUES = { "blue", "violet", "teal", "orange", "pink", "green" }

local function app_tile(app: any): any
	local prefix = string.byte(app.id, 1, 1) or 0
	local external = app.id == "external"
	return {
		value = app.id,
		label = app.name, src = if app.image ~= "" then app.image else nil, image_fallback = true,
		icon = if external then "folder-with-files" else nil,
		hue = if external then "yellow" else APP_HUES[prefix % #APP_HUES + 1],
	}
end

local app_rows = ui.computed(function(): { any }
	local list = apps:get()
	local rows: { any } = {}
	local found = false
	for _, app in list or {} do
		found = found or app.id == "external"
		table.insert(rows, app_tile(app))
	end
	if not found then
		table.insert(rows, 1, app_tile({ id = "external", name = "File manager" }))
	end
	if list == nil then
		table.insert(rows, { value = "loading", label = "Finding installed apps…", disabled = true })
	end
	return rows
end)

local function app_icon_fallback(id: string, app: any, size: number): Node
	local tile = app_tile(app)
	return ui.row {
		id = id,
		w = size, h = size, shrink = 0, items = "center", justify = "center", aria_hidden = true,
		if tile.icon
			then ds.Icon { name = tile.icon, size = size, color = `$palette.{tile.hue}.400` }
			else ds.Tile { label = tile.label, hue = tile.hue, size = size },
	}
end

function M.chat_actions(id: string, chat: () -> string?, focus: (() -> ())?, inline_summary: State<string?>?, compact: State<boolean>, extra: () -> any, more: (() -> { any })?, terminal: (() -> ())?): Node
	local summary = ui.use_state(false)
	local function target(): any
		local c = lookup_chat(chat())
		if not c then return nil end
		local root = c.cwd
		if not root and c.project then
			for _, project in sessions.now:get().projects do
				if project.id == c.project then
					root = project.path
					break
				end
			end
		end
		return if root then { chat = c.id, device = c.device, root = root } else nil
	end
	local function local_target(): any
		local folder = target()
		return if folder and folder.device == sessions.here:get() then folder else nil
	end
	local folder_root = ui.computed(function(): string?
		local folder = target()
		return if folder then folder.root else nil
	end)
	local folder_local = ui.computed(function(): boolean
		return local_target() ~= nil
	end)
	ui.effect(function()
		if folder_local:get() then load_apps() end
	end)
	local function open_app(app: string)
		local folder = local_target()
		if not folder then return end
		files.open_external(folder, "", app):after(function()
			open_target:set(app)
		end, function(err: any)
			ds.toast.show { title = "Could not open workspace", body = tostring(err), tone = "danger" }
		end)
	end
	local function primary(): any
		local fallback = { id = "external", name = "File manager" }
		for _, app in apps:get() or {} do
			if app.id == open_target:get() then return app end
			if app.id == "external" then fallback = app end
		end
		return fallback
	end
	local primary_mark = ui.presence(function(): string
		return if folder_local:get() then primary().id else "remote"
	end, function(mark: string): Node
		if mark == "remote" then return ds.Icon { name = "arrow-up-right", size = 14 } end
		local size = if mark == "external" then 14 else 18
		return ui.presence(function(): string return primary().image or "" end, function(image: string): Node
			local fallback = app_icon_fallback(id .. "-open-app-fallback", primary(), size)
			if image ~= "" then
				return ui.image {
					id = id .. "-open-app-icon", src = image, w = size, h = size,
					fit = "contain", fallback = fallback, aria_hidden = true,
				}
			end
			return fallback
		end, { w = size, h = size })
	end, { w = 18, h = 18, shrink = 0, items = "center", justify = "center" })
	local function copy_link()
		local target = chat()
		if target then
			ChatActions.copy_link(target, "Conversation link copied", "Could not copy conversation link")
		end
	end
	local info = M.button(`{id}-environment`, "Toggle conversation summary", nil, function()
		if inline_summary then
			local session = chat()
			inline_summary:set(if inline_summary:peek() == session then nil else session)
		else
			summary:toggle()
		end
	end, function()
		return if inline_summary then inline_summary:get() ~= nil and inline_summary:get() == chat() else summary:get()
	end, glyph("summary"))
	local function toggle_terminal()
		if terminal then
			terminal()
			return
		end
		if focus then focus() end
		require("@app/screens/panel").toggle_terminal()
	end
	local function open_choices(in_overflow: boolean): { any }
		local root = folder_root:get()
		local is_local = folder_local:get()
		local rows: { any } = {}
		if is_local then
			local base = app_rows:get()
			if not in_overflow then
				rows = table.clone(base)
			else
				for _, entry in base do
					local row = table.clone(entry)
					if not row.disabled then
						row.label = "Open in " .. row.label
						row.run = function() open_app(row.value) end
					end
					table.insert(rows, row)
				end
			end
		elseif root then
			table.insert(rows, { value = "remote", label = "Workspace is on another computer", disabled = true })
		end
		if root or not in_overflow then
			table.insert(rows, { value = "path", label = "Copy workspace path", icon = "copy", disabled = root == nil, run = if in_overflow then function()
				if root then ui.clipboard.write(root) end
			end else nil })
		end
		return rows
	end
	return ui.row {
		shrink = 0, items = "center", gap = "$zeron.space.hair",
		M.menu(`{id}-options`, "More chat options", "more-horizontal", function()
			local target = chat()
			local entry = lookup_chat(target)
			local busy = entry ~= nil and ChatActions.archive_blocked(entry.status)
			local choices = {
				{ value = "rename", label = "Rename chat", icon = "pen", run = function()
					if target then require("@app/screens/shell/sidebar").rename(target) end
				end },
				{ value = "copy", label = "Copy conversation link", icon = "copy", run = copy_link },
				{ value = "archive", label = "Archive chat", icon = "archive-minimalistic",
					disabled = target == nil or busy,
					description = if busy then ui.t("shell.sidebar.menu.archive_working"):get() else nil,
					run = function() if target then ChatActions.archive(target) end end },
			}
			if more then
				for _, choice in more() do table.insert(choices, choice) end
			end
			if compact:get() then
				table.insert(choices, { value = "terminal", label = "Toggle terminal", icon = "terminal", run = toggle_terminal })
				local action = extra()
				if action then table.insert(choices, action) end
				for _, choice in open_choices(true) do
					table.insert(choices, choice)
				end
			end
			return choices
		end, { width = 260, list_max_height = 368 }),
		ui.row {
			hidden = compact,
			items = "center", border = 1, border_color = "$border", rounded = "$radius.md",
			M.button(id .. "-open-workspace", function() return "Open in " .. primary().name end, nil, function()
				open_app(primary().id)
			end, nil, primary_mark),
			ui.div { w = 1, h = 24, bg = "$border" },
			M.menu(id .. "-open-workspace-menu", "Open in…", nil, function()
				return open_choices(false)
			end, {
				glyph = glyph("alt-arrow-down"), search = "Search installed apps…",
				width = 300, list_max_height = 368, on_open = load_apps,
				on_choose = function(which: string)
					if which == "path" then
						local root = folder_root:peek()
						if root then ui.clipboard.write(root) end
					elseif which ~= "remote" and which ~= "loading" then
						open_app(which)
					end
				end,
			}),
		},
		ui.row { hidden = compact, M.button(id .. "-copy-link", "Copy conversation link", "upload-minimalistic", copy_link) },
		if inline_summary then info else ui.popover(Menu.panel {
			open = summary, anchor = info, placement = { side = "bottom", align = "end", offset = 6 },
			w = 320,
			ui.presence(function(): string
				return if summary:get() then chat() or "" else ""
			end, function(session: string): Node
				if session == "" then return ui.div {} end
				return require("@app/screens/shell/workspace_summary")(session, function() summary:set(false) end, focus)
			end, { w_full = true }),
		}),
		ui.row { hidden = compact, M.button(`{id}-terminal`, "Toggle terminal", "terminal", toggle_terminal) },
	}
end

return M
