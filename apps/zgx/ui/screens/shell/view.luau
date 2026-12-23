-- How the main window is laid out, as chosen: the sidebar collapsed away
-- (kept across launches), and each session's panel open or not. The
-- frame reads them; the title bar's toggles, the keys and the palette flip
-- them. Kept here, outside the screens, so a screen made again (its module
-- saved or replaced) comes back as it was.
--
-- A session's panel is its own, as in the shipping app (crates/ui
-- `SessionPanels`): open in one chat, the others stay as they were; back
-- to a chat, it's as you left it. Closed until opened, and remembered for
-- the app's run (a relaunch starts every chat closed). A new chat shows
-- none. Its width is one for all of them, kept across launches (the
-- shipping app's `right_pane_width`: screens/shell/page).
--
--   view.files:get()       whether the session open now has its panel open
--   view.set_files(on)     open or close it, for the session open now
--   view.toggle_files()
--   view.expanded:get()    whether that panel is expanded over the chat
--   view.toggle_expanded() (the panel's Expand button; per session, as
--                          the shipping app's `right_expanded`; closing
--                          the panel leaves it)

local route = require("@app/screens/shell/route")

local M = {}

-- The collapsed sidebar's rail (ds/rail and the sidebar's flyouts: its
-- actions and group tiles in a column at the window's bottom left). Off:
-- collapsed, the sidebar folds away entirely, as Zeron's does, and the
-- title bar's toggle (⌘B) brings it back. `true` mounts it again.
M.rail = false

M.collapsed = ui.persist("shell_collapsed", false)
-- The project being browsed in the sidebar is independent of the chat open
-- in the main workspace. Nil leaves the area below the project selector blank.
M.project = ui.persist("shell_workspace_project", nil :: string?)
M.project_tool = ui.persist("shell_workspace_project_tool", "threads")
if M.project_tool:peek() ~= "threads" then
	M.project_tool:set("threads")
end
M.zeron_projects_switch = false
M.zeron_projects = ui.persist("shell_zeron_projects", true)
if not M.zeron_projects_switch and not M.zeron_projects:peek() then
	M.zeron_projects:set(true)
end
M.project_popup = ui.state("shell_project_popup", nil :: { project: string, tool: string }?)
export type ProjectItem = { project: string, tool: string, id: string }
M.project_sidebar_tool = ui.state("shell_project_sidebar_tool", {} :: { [string]: string })
M.project_item = ui.state("shell_project_item", nil :: ProjectItem?)
M.tool_project = ui.computed(function(): string?
	local popup = M.project_popup:get()
	return if popup then popup.project else M.project:get()
end)

-- The app-level destination is independent of the chat route and the
-- project toolbar view. Scheduled and global pull requests can therefore
-- replace the workspace without changing the selected chat or its draft.
M.destination = ui.persist("shell_workspace_destination", "home")
if M.destination:peek() == "project_tools" or (M.destination:peek() == "project_item" and M.project_item:peek() == nil) then
	M.destination:set("home")
end
function M.open_workspace(destination: string)
	ui.batch(function()
		route.return_to_chat()
		M.destination:set(destination)
		M.collapsed:set(false)
	end)
end

function M.open_project_item(project: string, tool: string, id: string)
	ui.batch(function()
		route.return_to_chat()
		M.project_item:set({ project = project, tool = tool, id = id })
		M.destination:set("project_item")
	end)
end

function M.show_project_threads()
	if M.destination:peek() == "project_item" then
		M.destination:set("home")
	end
	if M.project_popup:peek() then
		M.project_popup:set(nil)
	else
		M.project_tool:set("threads")
	end
end

M.include_project_chats = ui.persist("shell_workspace_include_project_chats", false)
M.included_chat_projects = ui.persist("shell_workspace_included_chat_projects", {} :: { string })
-- A contextual entry into Devices settings (Mobile or Hosts), when the
-- caller can give that page a more specific explanation.
M.settings_context = ui.state("shell_settings_context", nil :: string?)
M.usage_open = ui.state("shell_usage_open", false)
ui.effect(function()
	local c = route.current:get()
	if (c.name ~= "settings" or c.page ~= "devices") and M.settings_context:peek() ~= nil then
		M.settings_context:set(nil)
	end
end)
M.workspace_sections = {
	chats = ui.persist("shell_workspace_chats_open", true),
	bots = ui.persist("shell_workspace_bots_open", true),
	projects = ui.persist("shell_workspace_projects_open", true),
}
-- Each session's panel, open (by session id; absent, closed).
M.panels = ui.state("shell_panel_open", {} :: { [string]: boolean })
-- Each session's panel, expanded over its chat (by session id).
M.expanded_panels = ui.state("shell_panel_expanded", {} :: { [string]: boolean })
M.split_direction = ui.persist("shell_workspace_split_direction", "right")
local panel_edges = ui.state("shell_workspace_panel_edges", {} :: { [string]: string })
local chat_fills = ui.state("shell_workspace_chat_fills", {} :: { [string]: boolean })
-- Whose panel the window shows: the session it shows a chat of (settings
-- over it keeps it), or a plugin's page's (`page:<plugin>/<id>`: a page has
-- a panel of its own).
local function owner(c: any): string?
	if c.name == "plugin" and c.plugin and c.page then
		return `page:{c.plugin}/{c.page}`
	end
	-- (A new chat's page has a panel of its own too.)
	if c.name == "home" then
		return "home"
	end
	return if c.name == "session" then c.session else nil
end
local function session(): string?
	return owner(route.chat:get())
end
local function layout_owner(): string?
	local p = route.project:get()
	return if p then `project:{p.id}` else session()
end
M.panel_edge = ui.computed(function(): string
	return panel_edges:get()[layout_owner() or ""] or "right"
end)
M.chat_filled = ui.computed(function(): boolean
	return chat_fills:get()[layout_owner() or ""] == true
end)
function M.move_panel(edge: string)
	local id = layout_owner()
	if id then panel_edges:set_key(id, edge) end
end
function M.fill_chat(fill: boolean)
	local id = layout_owner()
	if id then chat_fills:set_key(id, if fill then true else nil) end
end
-- The chats side by side in the page's split (screens/shell/split
-- keeps the list). Their panel is one: open for any of them, it stays open
-- as the focus moves between them, at its one width, so nothing shifts;
-- opened or closed, it is for all of them.
local split_grouped = ui.shared("split.grouped", {} :: { string })
-- The sessions whose panel is this one's: its split's, else it alone.
local function sharing(id: string, peek: boolean?): { string }
	local g = if peek then split_grouped:peek() else split_grouped:get()
	if table.find(g, id) then
		return g
	end
	return { id }
end
M.files = ui.computed(function(): boolean
	local id = session()
	if id == nil then
		return false
	end
	local open = M.panels:get()
	for _, member in sharing(id) do
		if open[member] == true then
			return true
		end
	end
	return false
end)
function M.set_files(on: boolean)
	local id = owner(route.chat:peek())
	if not id then
		return
	end
	local members = sharing(id, true)
	local was_open = M.files:peek()
	M.fill_chat(false)
	local now = table.clone(M.panels:peek())
	for _, member in members do
		now[member] = if on then true else nil
	end
	M.panels:set(now)
	-- (Closed, it isn't expanded: reopening over a chat gone from view
	-- reads as a broken chat, as the shipping app found.)
	if not on then
		for _, member in members do
			if M.expanded_panels:peek()[member] then
				M.expanded_panels:set_key(member, nil)
			end
		end
	else
		require("@app/screens/shell/fit").panel_opened(was_open)
	end
end
function M.toggle_files()
	M.set_files(not M.files:peek())
end
-- (Open by its split's panel counts: expanding a chat whose own was
-- never opened, its split's being, works as its own would.)
M.expanded = ui.computed(function(): boolean
	local id = session()
	return id ~= nil and M.files:get() and M.expanded_panels:get()[id] == true
end)
function M.toggle_expanded()
	local id = owner(route.chat:peek())
	if not id or not M.files:peek() then
		return
	end
	M.expanded_panels:set_key(id, if M.expanded:peek() then nil else true)
end
function M.fill_panel(fill: boolean)
	local id = owner(route.chat:peek())
	if id then
		M.fill_chat(false)
		M.expanded_panels:set_key(id, if fill then true else nil)
	end
end
-- The sidebar's width as it shows, each frame as it folds or comes back
-- (its column, the window's gap before its card included).
M.sidebar_shown = ui.state("shell_sidebar_shown", 0)
-- Counts the sidebar's edge double-clicked (its width put back): the page
-- splits the chat and the panel again then.
M.seam_reset = ui.state("shell_seam_reset", 0)
-- The command palette (⌘K), open.
M.palette = ui.state("shell_palette_open", false)
-- New project's palette, open (screens/shell/add_project).
M.add_project = ui.state("shell_add_project_open", false)

return M
