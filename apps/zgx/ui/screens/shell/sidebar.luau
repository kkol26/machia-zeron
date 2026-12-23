-- The main window's sidebar: the design system's (ds.Sidebar) on the
-- engine's sessions (@account/sessions). What it shows follows them in
-- place: a session's state, title or time moving reaches its row, one
-- made or archived moves the rest aside. Where sessions are put by hand
-- (dragged to Pinned, into a section of your own) goes to the engine, and
-- comes back as every device has it.
--
-- `Sidebar { collapsed = state, island = bool? }`: the sidebar, or
-- (`island`) its rail. The two share their view options, their places and
-- the session chosen, which is the route's (screens/shell/route).

local ds = require("@ds")
local sessions = require("@account/sessions")
local account_api = require("@account/api")
local project_calls = require("@account/projects")
-- The project editor (screens/shell/project_editor, its emoji picker and
-- the emoji's data): loaded as it's first opened, not with the window, and
-- its dialog placed from then on (`project_editor_used`, kept across a
-- reload, so a dialog open then is there again).
local project_editor_used = ui.state("shell_project_editor_used", false)
local function project_editor(): any
	return require("@app/screens/shell/project_editor")
end
local auth = require("@account/auth")
local PrivateText = require("@ds/private_text")
local status = require("@ds/status")
local route = require("@app/screens/shell/route")
local view = require("@app/screens/shell/view")
local fit = require("@app/screens/shell/fit")
local motion = require("@ds/motion")
local boundary = require("@app/screens/shell/boundary")
local control = require("@ds/control")
local locale = require("@ds/locale")
local toast = require("@ds/toast")
local settings_host = require("@app/screens/settings/host")
local profile_store = require("@app/screens/settings/store")
local ds_session_row = require("@ds/session_row")
local ContextMenu = require("@ds/context_menu")
local Dropdown = require("@ds/dropdown")
local Icon = require("@ds/icon")
local Menu = require("@ds/menu")
local SidebarHeader = require("@ds/sidebar_header")
local FadeText = require("@ds/fade_text")
local activity = require("@app/screens/shell/activity")
local project_tools = require("@app/screens/shell/project_tools")
local scheduled = require("@app/screens/shell/scheduled")
local bots = require("@app/screens/shell/bots")
local tasks_store = require("@account/tasks")
local usage_popover = require("@app/screens/shell/usage_popover")
local cloud = require("@account/cloud")
local where = require("@app/screens/chat/where")
local add_remote_device = require("@app/screens/shell/add_remote_device")
local assistant = require("@app/screens/shell/assistant")
local home_dashboard = require("@app/screens/shell/home_dashboard")

export type Props = {
	collapsed: State<boolean>,
	-- The most it may take, and whether a change follows at once (the
	-- window's fit: screens/shell/fit).
	limit: (() -> number)?,
	direct: (() -> boolean)?,
	island: boolean?,
	-- Room left at its top for the title bar laid over it.
	top: number?,
	-- Whether the sidebar stands as a card with the window's 5-point gap
	-- before it (v3's default; v2's sidebar runs flush to the window edge).
	card: boolean?,
	workspace: boolean?,
}

-- What the sidebar and its rail share: the view options (Zeron's Organize,
-- Sort and Show), its width, where sessions are put, and the session open.
-- Kept across launches, but the session open (the route's) and the places
-- (the engine's).
local shared = {
	compact = ui.persist("shell_sidebar_compact", true),
	-- How it groups, as levels in order (`{ "project", "device" }`: by
	-- project, then device; none, one list). By project, then device, until
	-- changed. Kept as one choice before ("project"): read and kept as its
	-- levels from now (below).
	organize = ui.persist("shell_sidebar_organize", { "project", "device" } :: any),
	-- Both levels as the view menu's rows stand (dragged by their handles):
	-- Organize is those on, in this order.
	organize_order = ui.persist("shell_sidebar_organize_order", { "project", "device" }),
	sort = ui.persist("shell_sidebar_sort", "updated"),
	width = ui.persist("shell_sidebar_width", fit.SIDEBAR_DEFAULT),
	details = {
		branch = ui.persist("shell_sidebar_show_branch", true),
		pr = ui.persist("shell_sidebar_show_pr", true),
		harness = ui.persist("shell_sidebar_show_harness", true),
		project_icon = ui.persist("shell_sidebar_show_project_icon", true),
		location = ui.persist("shell_sidebar_show_location", true),
		-- (Zeron's "Show archived": off until asked for.)
		archived = ui.persist("shell_sidebar_show_archived", false),
		-- (Zeron's project filter over the list: off until asked for.)
		project_filter = ui.persist("shell_sidebar_show_project_filter", false),
		-- The projects with none but archived sessions, folded into one row
		-- at the projects' end: listed there (closed until it's opened), or
		-- not at all (until asked for).
		empty_projects = ui.persist("shell_sidebar_show_empty_projects", false),
		-- A collapsed group still lists its sessions working, asking or done
		-- unseen: on, so folding a group away never hides what needs you.
		keep_active = ui.persist("shell_sidebar_keep_active", true),
	},
	-- The groups showing all their sessions ("Show N more"): until the app
	-- quits (a reload keeps them).
	expanded = ui.state("shell_sidebar_expanded", {} :: { [string]: boolean }),
	-- The project the list is narrowed to (nil: all of them), while the
	-- filter shows.
	project = ui.persist("shell_sidebar_project", nil :: string?),
	places = ui.state("shell_places", { pinned = {}, sections = {} } :: sessions.Places),
	selected = ui.state("shell_selected", nil :: string?),
	-- The sessions picked out together (⇧-clicked), by id.
	marked = ui.state("shell_sidebar_marked", {} :: { [string]: boolean }),
	-- Its view, kept here so a sidebar made again comes back as it was.
	offset = ui.state("shell_sidebar_offset", 0),
	folded = ui.persist("shell_sidebar_folded", {} :: { [string]: boolean }),
}

-- The same, field by field.
local function same(a: any, b: any): boolean
	if type(a) ~= "table" or type(b) ~= "table" then
		return a == b
	end
	for k, v in a do
		if not same(v, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

-- The places, as the sidebar edits them (no fold of the engine's).
local function plain(p: sessions.Places): sessions.Places
	local sections = {}
	for _, s in p.sections do
		table.insert(sections, { id = s.id, name = s.name, sessions = table.clone(s.sessions) })
	end
	return { pinned = table.clone(p.pinned), sections = sections }
end

-- The engine's places reach the sidebar; the sidebar's edits reach the
-- engine (the host sends only what differs from what it has, in order).
-- Made with the module, once for the window (the script owns them, not
-- whichever sidebar or rail came first).
--
-- An edit made here stands until the engine says it back: its places as
-- they were (a session's state moving republishes them), or half way
-- there (the host's changes land one by one), never undo it, or a dropped
-- row would jump back and forward again. What the engine says otherwise
-- wins once it has had time to answer (another device's edit).
local heard: sessions.Places? = nil
local sent: sessions.Places? = nil
local sent_at = 0
local ANSWER_MS = 5000
ui.effect(function()
	local theirs = plain(sessions.places:get())
	-- (Their places as they were: nothing to take.)
	if heard and same(theirs, heard) then
		return
	end
	heard = theirs
	if sent then
		if same(theirs, sent) then
			sent = nil
		elseif ui.now() - sent_at < ANSWER_MS then
			return
		else
			sent = nil
		end
	end
	if not same(theirs, plain(shared.places:peek())) then
		shared.places:set(theirs)
	end
end)
-- (Sent once the sessions are there, whether or not the engine has
-- heard its places yet: what goes is only what differs from what it
-- said, so nothing it hasn't said is ever taken out.)
-- (Nothing sent that the engine said already, or that went last: an echo
-- coming back, or the scripts reloading, sends nothing.)
local last_placed: sessions.Places? = nil
ui.effect(function()
	local mine = plain(shared.places:get())
	if sessions.now:peek().state ~= "ready" then
		return
	end
	if (heard and same(mine, heard)) or (last_placed and same(mine, last_placed)) then
		return
	end
	sent, sent_at, last_placed = mine, ui.now(), mine
	sessions.place(mine)
end)
-- Your sections' folds are the engine's, on every device: what it says
-- folds them here, and folding one here tells it.
ui.effect(function()
	local sections = sessions.places:get().sections
	local mine = shared.folded:peek()
	local next: { [string]: boolean }? = nil
	for _, s in sections do
		local folded = s.collapsed == true
		if (mine[s.id] == true) ~= folded then
			next = next or table.clone(mine)
			;(next :: any)[s.id] = if folded then true else nil
		end
	end
	if next then
		shared.folded:set(next)
	end
end)
ui.effect(function()
	local mine = shared.folded:get()
	for _, s in sessions.now:peek().places.sections do
		local folded = mine[s.id] == true
		if folded ~= (s.collapsed == true) then
			sessions.collapse(s.id, folded)
		end
	end
end)
-- The session chosen is the route's: a choice moves the route, and the
-- route (back, forward, a new chat) moves the choice.
-- (Only a choice moves it: as the sidebar is made, after a reload say,
-- the session kept chosen is the route's already, or settings is open
-- over it, and nothing should move.)
local made = false
ui.effect(function()
	local id = shared.selected:get()
	if not made then
		made = true
		return
	end
	if id and view.destination:peek() ~= "home" then
		view.destination:set("home")
	end
	if id and id ~= route.chat:peek().session then
		route.open_session(id)
	end
end)
ui.effect(function()
	-- (The chat route's: settings over the window leaves it chosen.)
	local dest = view.destination:get()
	local s = if dest ~= "home" then nil else route.chat:get().session
	if shared.selected:peek() ~= s then
		shared.selected:set(s)
	end
end)

-- Going anywhere (a key, the palette, a new chat) lets go of the sessions
-- picked out, as a plain click in the list does.
local settled = false
ui.effect(function()
	route.current:get()
	-- (As it's made, a reload say, nothing has gone anywhere.)
	if settled and next(shared.marked:peek()) ~= nil then
		shared.marked:set({})
	end
	settled = true
end)

-- Device names, by id; this Mac's.
local function devices(): ({ [string]: string }, string?)
	local names: { [string]: string } = {}
	local here: string? = nil
	local here_id = sessions.here:get()
	for _, d in sessions.devices:get() do
		names[d.id] = d.name
		if d.here or d.id == here_id then
			here = d.name
		end
	end
	return names, here
end

-- A device's id by the name its group shows (ds.Sidebar groups by name):
-- the project's own device where it's named so, else the first of yours
-- named so, else one of Cloud's; nil for none (Unknown device).
local function device_named(name: string, project: string?): string?
	local now = sessions.now:peek()
	local own: string? = nil
	for _, p in now.projects do
		if p.id == project then
			own = p.device
		end
	end
	local first, cloud = nil :: string?, nil :: string?
	for _, d in now.devices do
		if d.name == name then
			if d.id == own then
				return d.id
			elseif d.cloud then
				cloud = cloud or d.id
			else
				first = first or d.id
			end
		end
	end
	return first or cloud
end

-- The sessions as the sidebar groups them: under each project (in the
-- engine's order, empty ones too: a new chat starts in one), those in none
-- under Chats.
--
-- A project is empty when every session it has had is archived: none
-- listed, one or more on the Archived shelf. The sidebar folds those into
-- one row at the projects' end. One with no sessions at all (just added)
-- isn't: it's where a new chat is about to start, listed with the rest, until
-- Show → Empty projects is off, which hides it too (it's still in the project
-- selector). Counted on all of them,
-- not what a filter shows, so narrowing never moves a project in or out
-- (the status filter hides every group with none anyway); the project the
-- project filter is narrowed to is never folded away. Archived sessions
-- stay on the Archived shelf, as everyone's do, so Show → Archived changes
-- nothing here.
local NO_PROJECT = "none"
-- What an agent asks of you, by chat (the chat page's, `chat.asks`): it
-- says which of "input" a session waiting on you is, an approval or a
-- question.
local asks = ui.shared("chat.asks", {} :: { [string]: string })
local ASKED: { [string]: string } = { approval = "approval", question = "input" }
-- A chat whose subagent asks to be allowed something: that's the person's to
-- give, and the subagent's own chat isn't listed, so its parent says so. So
-- does one at rest for a question (at work, it answers what it can itself).
local function asked_under(c: sessions.Chat, asked: { [string]: string }): string?
	if next(asked) == nil then
		return nil
	end
	local found: string? = nil
	for _, child in sessions.children(c.id) do
		local ask = asked[child.id]
		if child.child_kind == "subagent" and ask then
			if ask == "approval" then
				return "approval"
			elseif c.status == nil or c.status == "done" or c.status == "waiting" then
				found = "input"
			end
		end
	end
	return found
end

-- Which sessions show, as a plugin allowed to change how the sidebar shows
-- asks (`sidebar.filter`, the plugin system's to grant): nil, all of them;
-- or `{ statuses = { "working", … } }`, those in these states ("idle", in
-- none). Written by a plugin, so read with care: what isn't that shape is
-- nil, and a word it doesn't know counts for nothing. Who's narrowing it is
-- the host's word (`sidebar.filter_by`: the name of the plugin allowed to,
-- src/plugins), never the plugin's own `by`, which could claim to be Zeron.
local KNOWN = { working = true, waiting = true, input = true, approval = true, failed = true, done = true, woke = true, idle = true }
local filter = ui.shared("sidebar.filter", nil :: any)
local filter_by = ui.shared("sidebar.filter_by", nil :: any)
type Narrow = { statuses: { [string]: boolean }, words: { string }, by: string }
local narrow = ui.computed(function(): Narrow?
	local f = filter:get()
	if type(f) ~= "table" or type(f.statuses) ~= "table" then
		return nil
	end
	local statuses: { [string]: boolean } = {}
	local words: { string } = {}
	for _, w in f.statuses do
		if type(w) == "string" and KNOWN[w] and not statuses[w] then
			statuses[w] = true
			table.insert(words, w)
		end
	end
	if #words == 0 then
		return nil
	end
	local named = filter_by:get()
	local by = if type(named) == "string" and named ~= "" then string.sub(named, 1, 40) else locale.s("shell.sidebar.filter.a_plugin")
	return { statuses = statuses, words = words, by = by }
end)
-- How the notice names each state (shell.sidebar.filter.state.<word>).
local function say(word: string): string
	return locale.s(`shell.sidebar.filter.state.{word}`)
end

-- The project the list is narrowed to (the filter showing, and the
-- project still there), else nil.
local function only_project(): string?
	if not shared.details.project_filter:get() then
		return nil
	end
	local id = shared.project:get()
	if not id then
		return nil
	end
	for _, p in sessions.projects:get() do
		if p.id == id then
			return id
		end
	end
	return nil
end
-- (The filter put away: it shows everything again, as Zeron's clears it.)
ui.effect(function()
	if not shared.details.project_filter:get() and shared.project:peek() ~= nil then
		shared.project:set(nil)
	end
end)

-- Each session's row as last made: kept while it says the same, so the
-- row (ds/sidebar follows its session's own table) stays asleep as others
-- change.
local made_rows: { [string]: { [string]: any } } = {}
local function kept(row: { [string]: any }): { [string]: any }
	local was = made_rows[row.id]
	if was then
		local same = true
		for k, v in row do
			if was[k] ~= v then
				same = false
				break
			end
		end
		if same then
			for k in was do
				if row[k] == nil then
					same = false
					break
				end
			end
		end
		if same then
			return was
		end
	end
	made_rows[row.id] = row
	return row
end

-- `p` and the other checkouts of its repository, on any device, the oldest first
-- (its name and picture stand for them all, the same on every device). A project
-- with no repository is its own.
local function checkouts_of(p: any, all: { any }): { any }
	local out: { any } = {}
	for _, q in all do
		if q.id == p.id or (p.repository and q.repository == p.repository) then
			table.insert(out, q)
		end
	end
	table.sort(out, function(a: any, b: any): boolean
		local x, y = a.created or math.huge, b.created or math.huge
		if x ~= y then
			return x < y
		end
		return a.id < b.id
	end)
	return out
end
local function oldest_checkout(p: any, all: { any }): any
	return checkouts_of(p, all)[1]
end
-- Where a new chat in project `id`'s repository starts: its clone on this device,
-- else `id`.
local function checkout_here(id: string?): string?
	local now = sessions.now:peek()
	for _, p in now.projects do
		if p.id == id then
			for _, q in checkouts_of(p, now.projects) do
				if q.device == now.here then
					return q.id
				end
			end
		end
	end
	return id
end

-- Project browsing is independent of the composer and the current chat.
route.narrowed_project(function(): string?
	return nil
end)

-- The projects' groups, with no sessions yet: one for each repository,
-- whichever device its clones are on (it stands where the first of them
-- does, and reads as the oldest of them), then the chats in none; and each
-- project's group, by their ids.
type Groups = { list: { ds.SidebarProject }, of: { [string]: string } }
local groups = ui.computed(function(): Groups
	local all = sessions.now:get().projects
	local out: Groups = { list = {}, of = {} }
	local seen: { [string]: boolean } = {}
	for _, p in all do
		local first = oldest_checkout(p, all)
		out.of[p.id] = first.id
		if not seen[first.id] then
			seen[first.id] = true
			local l = route.look(first.id) or { hue = route.hue(first.id) }
			table.insert(out.list, { id = first.id, name = first.name, hue = l.hue, src = l.src, emoji = l.emoji, sessions = {} })
		end
	end
	table.insert(out.list, { id = NO_PROJECT, name = locale.s("shell.sidebar.chats"), icon = "side-chat", sessions = {} })
	return out
end)

local function workspace_project_filter(): string?
	return if view.zeron_projects:get() then nil else view.project:get()
end

-- The Archived shelf's sessions (the most recently moved first), as the
-- list's rows read them.
local shelf = ui.computed(function(): { any }
	local names = devices()
	local of = groups:get().of
	local workspace_project = workspace_project_filter()
	local out = {}
	for _, c in sessions.archived:get() do
		if workspace_project and c.project ~= workspace_project then
			continue
		end
		table.insert(out, {
			id = c.id,
			title = c.title,
			time = c.updated,
			created = c.created,
			agent = c.agent,
			model = c.model,
			harness = c.harness,
			agent_icon = c.agent_icon,
			device = names[c.device] or locale.s("shell.sidebar.unknown_device"),
			branch = c.branch,
			project = (c.project and of[c.project]) or NO_PROJECT,
		})
	end
	return out
end)

local projects = ui.computed(function(): { ds.SidebarProject }
	local now = sessions.now:get()
	local asked = asks:get()
	local only = narrow:get()
	-- The workspace selector is an exact checkout choice. The legacy project
	-- filter above still groups sibling checkouts by repository; workspace
	-- Threads intentionally includes only chats attached to this project id.
	local workspace_project = workspace_project_filter()
	local grouped = view.zeron_projects:get()
	local just = if workspace_project or grouped then nil else only_project()
	local names = devices()
	local out: { ds.SidebarProject } = {}
	local by: { [string]: ds.SidebarProject } = {}
	local made: { [string]: ds.SidebarProject } = {}
	local all = groups:get()
	local workspace_group = if workspace_project then all.of[workspace_project] else nil
	for _, g in all.list do
		if workspace_project and (workspace_group == nil or g.id ~= workspace_group) then
			continue
		end
		local group = table.clone(g)
		group.sessions = {}
		made[g.id] = group
		if g.id ~= NO_PROJECT then
			table.insert(out, group)
		end
	end
	for id, group in all.of do
		local project = made[group]
		if project then
			by[id] = project
		end
	end
	local loose = made[NO_PROJECT]
	local act = not grouped and activity.on:get()
	-- (Which have sessions listed, and which archived ones.)
	-- (By group: a repository isn't empty while any clone of it has a session.)
	local just_group = if just then by[just] else nil
	local listed: { [any]: boolean } = {}
	for _, c in now.chats do
		if workspace_project and c.project ~= workspace_project then
			continue
		end
		local group = if c.project then by[c.project] else nil
		if group then
			listed[group] = true
		end
	end
	local archived: { [any]: boolean } = {}
	for _, c in now.archived or {} do
		if workspace_project and c.project ~= workspace_project then
			continue
		end
		local group = if c.project then by[c.project] else nil
		if group then
			archived[group] = true
			if not listed[group] and group ~= just_group and group.id ~= workspace_group then
				group.empty = true
			end
		end
	end
	-- (And which have never had one: gone with the empty ones when those are off.)
	for _, group in out do
		if not listed[group] and not archived[group] and group ~= just_group and group.id ~= workspace_group then
			group.unused = true
		end
	end
	for _, c in now.chats do
		if workspace_project and c.project ~= workspace_project then
			continue
		end
		if just and not (just_group and c.project and by[c.project] == just_group) then
			continue
		end
		local group = (c.project and by[c.project]) or loose
		if not group then
			continue
		end
		-- (Waiting on you beats working: an approval, then a question.)
		local status = ASKED[asked[c.id] or ""] or asked_under(c, asked) or c.status
		-- (The Activity view's: woken from sleep and not looked at since, the
		-- alarm, unless it's asking for you or under way. Which shelf it's
		-- on, and its place; asleep, its corner says when it wakes. Off, none
		-- of it.)
		if act and c.woke and (status == nil or status == "done") then
			status = "woke"
		end
		if only and not only.statuses[status or "idle"] then
			continue
		end
		local on_shelf = activity.shelf(c, status)
		local rank = if act then activity.rank(c, on_shelf) else nil
		table.insert(group.sessions, kept({
			id = c.id,
			title = c.title,
			status = status :: any,
			time = if on_shelf == "asleep" and c.sleep_until then activity.wakes_in(c.sleep_until) else c.updated,
			shelf = on_shelf,
			rank = rank,
			created = c.created,
			agent = c.agent :: any,
			harness = c.harness,
			model = c.model,
			device = names[c.device] or locale.s("shell.sidebar.unknown_device"),
			branch = c.branch,
			-- (Its side chats working count as its subagents do, as its
			-- lanes' badge counts them: screens/chat/lanes.)
			subagents = (c.running_subagents or 0) + (c.working_side_chats or 0),
		}) :: any)
	end
	if not grouped and loose and #loose.sessions > 0 then
		table.insert(out, loose)
	end
	-- Narrowed: the groups left with none fold away.
	if only then
		local kept: { ds.SidebarProject } = {}
		for _, g in out do
			if #g.sessions > 0 or (workspace_project ~= nil and g.id == workspace_group) then
				table.insert(kept, g)
			end
		end
		return kept
	end
	return out
end)

-- A project removed on this or another device loses the workspace selection;
-- the chat route and its current draft remain exactly where they are.
ui.effect(function()
	if sessions.state:get() ~= "ready" then
		return
	end
	local id = view.project:get()
	if not id then
		return
	end
	for _, p in sessions.projects:get() do
		if p.id == id then
			return
		end
	end
	view.project:set(nil)
end)

-- The project filter (Zeron's, its view options' "Project filter"): all
-- projects, or one, searched for, the list narrowed to it.
local ALL = "::all"
local function project_filter(): Node
	local chosen = ui.computed(function(): string
		return only_project() or ALL
	end)
	local value = {
		get = function(_): string
			return chosen:get()
		end,
		peek = function(_): string
			return chosen:peek()
		end,
		set = function(_, v: string)
			shared.project:set(if v == ALL then nil else v)
		end,
	}
	return ui.show(
		function(): boolean
			return shared.details.project_filter:get()
		end,
		ui.div {
			id = "sidebar-project-filter",
			w_full = true,
			shrink = 0,
			ds.Dropdown {
				value = value :: any,
				icon = "folder",
				search = function(): string
					return locale.s("shell.sidebar.project_filter.search")
				end,
				-- (Zeron's, pinned under the projects.)
				actions = {
					{
						label = ui.t("shell.sidebar.project_filter.new_project") :: any,
						icon = "plus",
						on_click = function()
							local add: any = boundary.load("@app/screens/shell/add_project")
							if add then
								add.open()
							end
						end,
					},
				},
				items = function(): { any }
					local out: { any } = { { value = ALL, label = locale.s("shell.sidebar.project_filter.all_projects"), icon = "folder-with-files" } }
					-- (A repository once, as the list has it.)
					local all = sessions.projects:get()
					local seen: { [string]: boolean } = {}
					for _, p in all do
						local first = oldest_checkout(p, all)
						if not seen[first.id] then
							seen[first.id] = true
							local l = route.look(first.id) or { hue = route.hue(first.id) }
							table.insert(out, { value = first.id, label = first.name, hue = l.hue, src = l.src, emoji = l.emoji, project = first.id })
						end
					end
					return out
				end,
			},
		}
	)
end

-- What the filter shows, said once at the list's top, and the way back to
-- all of it: "Focus is showing working sessions only · Show all".
local function filter_notice(): Node
	local function says(): string
		local only = narrow:get()
		if not only then
			return ""
		end
		local names: { string } = {}
		for _, w in only.words do
			table.insert(names, say(w))
		end
		local list = if #names == 1
			then names[1]
			else locale.s("shell.sidebar.filter.list_last", {
				rest = table.concat(names, locale.s("shell.sidebar.filter.list_sep"), 1, #names - 1),
				last = names[#names],
			})
		return locale.s("shell.sidebar.filter.notice", { by = only.by, list = list })
	end
	return ui.show(
		function(): boolean
			return narrow:get() ~= nil
		end,
		ui.row {
			id = "sidebar-filter",
			w_full = true,
			shrink = 0,
			px = "$space.2",
			gap = "$space.2",
			items = "start",
			-- (Said whole, over two lines if it needs them: it's why the
			-- list is short.)
			ui.text { says, grow = 1, min_w = 0, wrap = true, text_size = "$font.size.xs", color = "$text.tertiary" },
			ds.Link {
				ui.t("shell.sidebar.filter.show_all") :: any,
				tone = "quiet",
				size = "sm",
				on_click = function()
					filter:set(nil)
				end,
			},
		}
	)
end

-- You, at the foot: your name, else your email; signed out, the
-- workspace's ("Local", as Zeron's: kept on this device); nothing until the
-- engine has said which.
type User = { id: string?, name: string }
local function user(): User
	local u = auth.user:get()
	if u then
		local name = if u.first_name then (u.first_name :: string):match("^%s*(.-)%s*$") else nil
		-- (No first name: the email, unless addresses are hidden on screen.)
		local fallback = if PrivateText.hidden:get() then locale.s("shell.sidebar.you") else u.email
		-- (Your photo: Settings → Profile's, kept from the last time it was heard.)
		local settings_store: any = boundary.load("@app/screens/settings/store")
		local avatar = if settings_store then settings_store.photo_file(settings_store.photo()) else ""
		return { id = u.id, name = if name and name ~= "" then name else fallback, avatar = if avatar ~= "" then avatar else nil }
	end
	if auth.state:get() == "restoring" then
		return { name = "" }
	end
	return { name = locale.s("shell.sidebar.local") }
end

-- What stands over you at the foot: the engine's update notice (C's
-- screens/engine/update: nothing unless this app's engine is out of date
-- and busy, or someone else's is; mounted always, as an idle engine of
-- ours is restarted from it), then Star on GitHub. (The list's gap between
-- them only while the notice says something: an empty one is no height and
-- takes no gap.)
local star: () -> Node
-- What the connection line says (production's connection pill: no
-- surface, a faint caption; the amber dot when offline or a change wasn't
-- saved, the working ring while reconnecting). Healthy: nothing.
local CONNECTION: { [string]: string } = {
	unsaved = "shell.sidebar.connection.unsaved",
	offline = "shell.sidebar.connection.offline",
	reconnecting = "shell.sidebar.connection.reconnecting",
}
local function connection(): string?
	local c: any = sessions.connection:get()
	return if type(c) == "string" and CONNECTION[c] then c else nil
end
local function connection_line(): Node
	return ui.show(
		function(): boolean
			return connection() ~= nil
		end,
		ui.row {
			id = "connection-line",
			w_full = true,
			shrink = 0,
			-- (Its dot on the foot's left edge: Star on GitHub's glyph's, the
			-- filter's and the empty list's words'. Its words on Star on
			-- GitHub's: the dot or the ring in a slot as wide as the star,
			-- as far from them.)
			px = "$space.2",
			pb = "$space.2",
			gap = "$zeron.space.tight",
			items = "center",
			ui.row {
				shrink = 0,
				w = 12,
				items = "center",
				ui.presence(function(): string
					return if connection() == "reconnecting" then "ring" else "dot"
				end, function(glyph: string): Node
					if glyph == "ring" then
						return ui.div { shrink = 0, status.StatusIcon { kind = "connecting", size = 10 } }
					end
					return ui.div { shrink = 0, w = 5, h = 5, rounded = "$radius.full", bg = "$warning" }
				end),
			},
			ds.FadeText {
				function(): string
					local key = CONNECTION[connection() or ""]
					return if key then locale.s(key) else ""
				end,
				grow = 1,
				text_size = "$font.size.xs",
				color = "$text.tertiary",
			},
		}
	)
end

local function foot_notes(): Node
	local notice_h = ui.use_state(0)
	return ui.column {
		w_full = true,
		shrink = 0,
		connection_line(),
		ui.div {
			w_full = true,
			on_resize = function(size)
				if notice_h:peek() ~= size.h then
					notice_h:set(size.h)
				end
			end,
			boundary.screen(boundary.named("shell.boundary.screen.update_notice"), "@app/screens/engine/update", function(update): Node
				return update.Notice()
			end, { pass = true }),
		},
		ui.div {
			w_full = true,
			mt = function(): any
				return if notice_h:get() > 0 then "$zeron.list.gap" else 0
			end,
			star(),
		},
	}
end

-- "Star on GitHub", over you at the foot, until it's put away (its × or
-- following it), and then never again on this Mac: Zeron's, to where its
-- landing page links.
local REPO = "https://github.com/zeronsh/comet"
local starred = ui.persist("shell_star_banner_dismissed", false)
function star(): Node
	local function away()
		starred:set(true)
	end
	return ui.show(
		function(): boolean
			return not starred:get()
		end,
		-- A chip of the accent, a row's corner: its × as far from the chip's
		-- edge at the end as from its top and foot, concentric.
		ui.row {
			id = "star-banner",
			role = "link",
			label = ui.t("shell.sidebar.star"),
			w_full = true,
			-- As tall as a row (you, under it).
			h = ui.raw(30, "a sidebar row's height (ds/sidebar's SLOT)"),
			shrink = 0,
			pl = "$space.2",
			-- (Its × as far in from the end as from the top: (30 − 22) / 2.)
			pr = "$space.1",
			gap = "$zeron.space.tight",
			items = "center",
			rounded = "$radius.lg",
			bg = "$zeron.tone.accent.wash",
			hover = { bg = "$zeron.tone.accent.edge" },
			color = "$zeron.tone.accent.ink",
			cursor = "pointer",
			on_click = function()
				ui.invoke("open_url", REPO)
				away()
			end,
			-- A link's menu (ds/links): Open, as the click; Copy link.
			context_menu = require("@ds/links").outside_menu(function(): string
				return REPO
			end, function()
				ui.invoke("open_url", REPO)
				away()
			end),
			ui.div { shrink = 0, y = 0.5, ds.Icon { name = "star-bold", size = 12 } },
			ui.text { ui.t("shell.sidebar.star"), grow = 1, min_w = 0, text_size = "$font.size.xs", weight = "$font.weight.medium" },
			ui.div {
				theme = { zeron = { icon_button = { radius = control.nest("$radius.lg", "$space.1") } } },
				ds.IconButton { icon = "close", label = ui.t("common.dismiss"), tooltip = locale.s("common.dismiss"), size = "sm", tone = "quiet", on_click = away },
			},
		}
	)
end

-- Renaming a session: which, and the name being typed.
local renaming = ui.state("shell_renaming", nil :: string?)
local rename_open = ui.state("shell_rename_open", false)
-- The session renamed in its row (Zeron's inline rename), while it is.
local renaming_row = ui.state("shell_renaming_row", nil :: string?)
-- The sessions asked about deleting (one, or those picked out), and their
-- dialog.
local deleting = ui.state("shell_deleting_ids", {} :: { string })
local delete_open = ui.state("shell_delete_open", false)
-- How many are asked about (kept as its dialog goes, its words still).
local delete_of = ui.state("shell_delete_of", 1)
-- What the delete takes with it (their subagents and side chats, and those'
-- in turn), as the host counted them when it was asked.
local delete_subagents = ui.state("shell_delete_subagents", 0)
local delete_sides = ui.state("shell_delete_sides", 0)
-- Sleep → Custom…: the chats, the moment chosen, and whether it's asking.
local sleep_custom = ui.state("shell_sleep_custom_ids", {} :: { string })
local sleep_custom_at = ui.state("shell_sleep_custom_at", nil :: number?)
local sleep_custom_open = ui.state("shell_sleep_custom_open", false)
local new_title = ui.state("shell_rename_title", "")

local function chat(id: string): sessions.Chat?
	local now = sessions.now:peek()
	for _, c in now.chats do
		if c.id == id then
			return c
		end
	end
	-- A side chat (the panel's lists and tabs take this menu too).
	for _, list in (now :: any).children or {} do
		for _, c in list do
			if c.id == id then
				return c :: any
			end
		end
	end
	return nil
end

-- Whether `id` is a side chat (under another): the sidebar lists none, so
-- pinning it or putting it in a section doesn't apply.
local function is_side(id: string): boolean
	for _, c in sessions.now:peek().chats do
		if c.id == id then
			return false
		end
	end
	return chat(id) ~= nil
end

-- Where sessions are put by hand: pinned, a section, or back in their
-- group (nil). One already there keeps its place; the rest follow in order.
local function put(ids: { string }, where: string?)
	local p = plain(shared.places:peek())
	-- `list` as it is after, `here` where they're put.
	local function after(list: { string }, here: boolean): { string }
		local out: { string } = {}
		for _, id in list do
			if here or not table.find(ids, id) then
				table.insert(out, id)
			end
		end
		for _, id in if here then ids else {} do
			if not table.find(out, id) then
				table.insert(out, id)
			end
		end
		return out
	end
	p.pinned = after(p.pinned, where == "pinned")
	for _, s in p.sections do
		s.sessions = after(s.sessions, where == s.id)
	end
	shared.places:set(p)
end
-- Whether all of them are in `list`.
local function all_in(ids: { string }, list: { string }): boolean
	for _, id in ids do
		if not table.find(list, id) then
			return false
		end
	end
	return true
end

-- What else asks for these (the shell's keys, the palette).
local ChatActions = require("@app/screens/chat/actions")
local M = {}

local function open_public_profile()
	local function open(username: string?)
		if username and username ~= "" then
			settings_host.invoke("open_url", account_api.link(username))
			return
		end
		toast.show {
			title = ui.t("settings.profile.title"),
			body = ui.t("settings.profile.card.none"),
			action = {
				label = ui.t("settings.profile.claim.open"),
				run = function()
					route.settings("profile")
				end,
			},
		}
	end
	local username = profile_store.username:peek()
	if username then
		open(username)
		return
	end
	account_api.username():after(function(name: string?)
		profile_store.username:set(name)
		open(name)
	end, function()
		open(nil)
	end)
end

-- You and settings at a sidebar's foot (this one's, and the settings
-- window's: screens/shell/settings): you open your profile, chosen while
-- it's open; settings' own button is a toggle, on while a page of theirs
-- other than your profile is open, a click again leaving them.
M.user = user
M.account = {
	on_user = open_public_profile,
	user_open = function(): boolean
		local c = route.current:get()
		return c.name == "settings" and c.page == "profile"
	end,
	on_settings = function()
		local c = route.current:peek()
		if c.name == "settings" and c.page ~= "profile" then
			route.leave_settings()
		else
			route.settings(if c.name == "settings" then "general" else nil)
		end
	end,
	settings_open = function(): boolean
		local c = route.current:get()
		return c.name == "settings" and c.page ~= "profile"
	end,
}


-- The view options, kept across launches (how it's grouped, sorted, …).
M.options = shared
-- The sidebar's view, whole, for other lists of sessions to draw as it
-- draws them (the panel home's side chats and subagents, screens/panel/
-- home, through ds/session_row): `{ compact, organize, sort, details }`,
-- `details` every one of its Show options by name (`ds.SidebarDetails`'s,
-- as ds/sidebar reads them). Made from the options themselves, so one the
-- sidebar gains reaches them with no change here.
local sidebar_view = ui.shared("sidebar.view", {} :: { [string]: any })
-- (Organize kept as one choice before, "project": its levels from now.)
ui.effect(function()
	local v = shared.organize:get()
	if type(v) ~= "table" then
		shared.organize:set(ds_session_row.levels(v))
	end
end)
-- (`same`: the places' field-by-field comparison, above.)
ui.effect(function()
	local details: { [string]: any } = {}
	for name, st in shared.details :: any do
		details[name] = (st :: any):get()
	end
	local v = {
		compact = shared.compact:get(),
		organize = ds_session_row.levels(shared.organize:get()),
		sort = shared.sort:get(),
		details = details,
	}
	if not same(v, sidebar_view:peek()) then
		sidebar_view:set(v)
	end
end)
-- The sessions the list shows, in its order (those folded away, and those
-- past a group's "Show N more", left out): ⌘1–9 go to its first nine.
M.order = ui.state("shell_sidebar_order", {} :: { string })
-- ⌘ held alone: those nine wear their keys (Zeron's jump hints): shown at
-- once, as Zeron's are, kept through the ⌘1–9 they offer, and only while
-- this window is the one typed in and no palette has the keys. Any other
-- key pressed meanwhile is a shortcut (⌘C), not a look at them: they go
-- until the modifiers held change again (`M.key_pressed`, from the shell's
-- root and its commands).
-- ⌘ is the key `cmd+1` is pressed with: Command on macOS, Ctrl elsewhere
-- (zgx's `cmd`), where Super (`meta`) is just another modifier.
local held = ui.modifiers
local mac = string.find(ui.shortcut_text("cmd"), "⌘", 1, true) ~= nil
local primary = if mac then held.meta else held.control
local other = if mac then held.control else held.meta
local pressed = ui.state("shell_jump_hints_pressed", false)
ui.effect(function()
	-- (Every change of what's held starts afresh, as the shipping app's.)
	local _ = { held.meta:get(), held.shift:get(), held.control:get(), held.alt:get() }
	if pressed:peek() then
		pressed:set(false)
	end
end)
-- A key went down (the shell root's `on_key`; a shell command run, its menu
-- key equivalent never reaching `on_key`): the hints go, unless it's the
-- ⌘1–9 they offer (`digit`).
function M.key_pressed(digit: boolean?)
	if primary:peek() and not digit and not pressed:peek() then
		pressed:set(true)
	end
end
M.jump_hints = ui.state("shell_jump_hints", false)
ui.effect(function()
	local alone = primary:get() and not (held.shift:get() or other:get() or held.alt:get())
	local show = alone
		and not pressed:get()
		and ui.window.active:get() ~= false
		and not view.palette:get()
	if not show then
		if M.jump_hints:peek() then
			M.jump_hints:set(false)
		end
		return
	end
	if not M.jump_hints:peek() then
		M.jump_hints:set(true)
	end
end)
-- The session card showing (a row rested on: its id and the row's box in
-- the window), drawn over the window by the shell; nil, none.
export type Card = { id: string, x: number, y: number, w: number, h: number }
M.card = ui.state("shell_session_card", nil :: Card?)
-- (The window's fit narrows it from what it would be: this.)
fit.sidebar_width(function(): number
	return shared.width:get()
end)

M.archive = ChatActions.archive

-- (Copied, said so, as Zeron's: "Path copied".)
local function copy(text: string?, what: string)
	if text then
		ui.clipboard.write(text)
		ds.toast.show { title = locale.s("shell.sidebar.copied", { what = what }), tone = "success" }
	end
end
-- A string as a URL's part (as production's `encode_component`).
local function encoded(v: string): string
	return (string.gsub(v, "[^%w%-_%.~]", function(c: string): string
		return string.format("%%%02X", string.byte(c))
	end))
end

M.pin = function(id: string)
	local pinned = table.find(shared.places:peek().pinned, id) ~= nil
	put({ id }, if pinned then nil else "pinned")
end

-- Move to's sections, for `ids`.
local function sections_menu(ids: { string }): { any }
	local into: { any } = { { heading = locale.s("shell.sidebar.menu.sections") } }
	for _, s in shared.places:peek().sections do
		local here = all_in(ids, s.sessions)
		table.insert(into, {
			label = s.name,
			icon = "folder",
			checked = function(): boolean
				return here
			end,
			-- (Chosen where they are: back to their project.)
			on_select = function()
				put(ids, if here then nil else s.id)
			end,
		})
	end
	table.insert(into, { separator = true })
	table.insert(into, {
		label = locale.s("shell.sidebar.menu.new_section"),
		icon = "plus",
		on_select = function()
			local sid = `section-{os.time()}-{math.random(1, 1e6)}`
			local now = plain(shared.places:peek())
			table.insert(now.sections, { id = sid, name = locale.s("shell.sidebar.menu.new_section"), sessions = {} })
			shared.places:set(now)
			put(ids, sid)
		end,
	})
	return into
end
-- What Copy offers a session: its folder, its harness's link and id where it
-- has them (a Codex thread's), and its own id.
local function copies_menu(c: sessions.Chat): { any }
	local copies: { any } = {
		{
			label = locale.s("shell.sidebar.menu.path"),
			icon = "folder",
			disabled = if c.cwd then nil else locale.s("shell.sidebar.menu.no_folder"),
			on_select = function()
				copy(c.cwd, locale.s("shell.sidebar.menu.path"))
			end,
		},
	}
	table.insert(copies, {
		label = locale.s("shell.sidebar.menu.zeron_link"),
		icon = "arrow-up-right",
		on_select = function()
			ChatActions.copy_link(c.id, locale.s("shell.sidebar.copied", { what = locale.s("shell.sidebar.menu.zeron_link") }),
				locale.s("shell.sidebar.menu.link_not_ready"))
		end,
	})
	if c.harness == "codex" and c.harness_session then
		table.insert(copies, {
			label = locale.s("shell.sidebar.menu.codex_link"),
			icon = "arrow-up-right",
			on_select = function()
				copy(`codex://threads/{encoded(c.harness_session :: string)}`, locale.s("shell.sidebar.menu.codex_link"))
			end,
		})
	end
	if c.harness_session then
		table.insert(copies, {
			label = locale.s("shell.sidebar.menu.harness_session_id"),
			icon = "document",
			on_select = function()
				copy(c.harness_session, locale.s("shell.sidebar.menu.harness_session_id"))
			end,
		})
	end
	table.insert(copies, {
		label = locale.s("shell.sidebar.menu.session_id"),
		icon = "document",
		on_select = function()
			copy(c.id, locale.s("shell.sidebar.menu.session_id"))
		end,
	})
	return copies
end
-- The Activity view's Sleep (its times, each saying when, and one of your
-- own), or, all of them asleep, Wake.
local function sleep_entry(chats: { sessions.Chat }): any
	local ids: { string } = {}
	local awake = false
	for _, c in chats do
		table.insert(ids, c.id)
		awake = awake or not c.sleep_until
	end
	if not awake then
		return {
			label = locale.s("shell.activity.wake"),
			icon = "sun",
			on_select = function()
				for _, id in ids do
					activity.wake(id)
				end
			end,
		}
	end
	local times: { any } = {}
	for _, p in activity.presets() do
		table.insert(times, {
			label = locale.s("shell.activity.sleep.choice", { name = p.label, when = p.detail }),
			on_select = function()
				for _, id in ids do
					activity.sleep(id, p.until_at)
				end
			end,
		})
	end
	table.insert(times, { separator = true })
	table.insert(times, {
		label = locale.s("shell.activity.sleep.custom"),
		on_select = function()
			-- (It opens on tomorrow at 9: a time already chosen,
			-- moved from there.)
			local d = os.date("*t") :: any
			sleep_custom:set(ids)
			sleep_custom_at:set(activity.local_time({ year = d.year, month = d.month, day = d.day + 1, hour = 9, min = 0, sec = 0 }))
			sleep_custom_open:set(true)
		end,
	})
	return { label = locale.s("shell.activity.sleep.title"), icon = "moon", submenu = times }
end
-- Waiting on background work it said it waits on: the person can say
-- otherwise (a dev server marked by mistake). Its background agents aren't
-- its say, so there's nothing to take back there. (Of several: those that
-- are; false, none.)
local function stop_waiting_entry(chats: { sessions.Chat }): any
	local waiting: { string } = {}
	for _, c in chats do
		if c.status == "waiting" then
			for _, w in c.waiting or {} do
				if w.kind == "process" then
					table.insert(waiting, c.id)
					break
				end
			end
		end
	end
	if #waiting == 0 then
		return false
	end
	return {
		label = locale.s("shell.activity.stop_waiting"),
		icon = "close-circle",
		on_select = function()
			for _, id in waiting do
				sessions.stop_waiting(id):after(function() end, function()
					ds.toast.show { title = locale.s("shell.activity.stop_waiting_failed"), tone = "danger" }
				end)
			end
		end,
	}
end
-- Waiting on its subagents: Stop ends them, and it.
local function stop_delegated_entry(chats: { sessions.Chat }): any
	local waiting: { string } = {}
	for _, c in chats do
		if c.status == "waiting" then
			for _, w in c.waiting or {} do
				if w.kind == "chat" then
					table.insert(waiting, c.id)
					break
				end
			end
		end
	end
	if #waiting == 0 then
		return false
	end
	return {
		label = locale.s("shell.activity.stop_delegated"),
		icon = "stop",
		on_select = function()
			for _, id in waiting do
				sessions.stop(id):after(function() end, function()
					ds.toast.show { title = locale.s("shell.activity.stop_delegated_failed"), tone = "danger" }
				end)
			end
		end,
	}
end
-- Deleting asks once more (Zeron's "Delete session?"), once it knows what
-- goes with them, to say so.
local function ask_delete(ids: { string })
	local subagents, sides, left = 0, 0, #ids
	local function heard(with: any)
		subagents += tonumber(with and with.subagents) or 0
		sides += tonumber(with and with.sides) or 0
		left -= 1
		if left == 0 then
			delete_subagents:set(subagents)
			delete_sides:set(sides)
			deleting:set(ids)
			delete_of:set(#ids)
			delete_open:set(true)
		end
	end
	for _, id in ids do
		sessions.deleted_with(id):after(heard, function()
			heard(nil)
		end)
	end
end

-- A session's menu, as the gallery's (Zeron's sidebar chat menu): rename,
-- pin, copy, move into one of your sections, archive (kept: Settings →
-- Archived lists it), delete (for good, asked once more); then plugins'
-- items, under their names (screens/plugins/menus: the app's registry of
-- them, read as the menu opens).
-- Of several (`wanted`, picked out together), without what is one session's
-- own: rename, copy, plugins' items, and the keys, which act on the one open.
local function menu_of(wanted: { string }): { any }?
	local ids: { string } = {}
	local chats: { sessions.Chat } = {}
	local busy = 0
	for _, id in wanted do
		local c = chat(id)
		if c then
			table.insert(ids, id)
			table.insert(chats, c)
			busy += if ChatActions.archive_blocked(c.status) then 1 else 0
		end
	end
	if #ids == 0 then
		return nil
	end
	local one = if #ids == 1 then chats[1] else nil
	-- (A side chat's: without what doesn't apply to it.)
	local side = one ~= nil and is_side(one.id)
	local pinned = all_in(ids, shared.places:peek().pinned)
	local all: { any } = {
		one ~= nil and {
			label = locale.s("common.rename"),
			icon = "pen",
			on_select = function()
				M.rename(ids[1])
			end,
		},
		not side and {
			label = locale.s(if pinned then "shell.sidebar.menu.unpin" else "shell.sidebar.menu.pin"),
			icon = "pin",
			shortcut = if one then "cmd+shift+p" else nil,
			on_select = function()
				put(ids, if pinned then nil else "pinned")
			end,
		},
		one ~= nil and {
			label = locale.s("common.copy"),
			icon = "copy",
			submenu = copies_menu(one),
		},
		-- (Activity lists no sections: nothing to move into.)
		not side and not activity.on:peek() and {
			label = locale.s("shell.sidebar.menu.move_to"),
			icon = "folder-with-files",
			submenu = sections_menu(ids),
		},
		not side and activity.on:peek() and sleep_entry(chats),
		stop_waiting_entry(chats),
		stop_delegated_entry(chats),
		{ separator = true },
		{
			-- (No key: ⌘⌫ is a text field's, deleting to the line's start.)
			label = locale.s("common.archive"),
			icon = "archive-minimalistic",
			disabled = if busy == 0
				then nil
				elseif one then locale.s("shell.sidebar.menu.archive_working")
				else locale.s("shell.sidebar.menu.archive_working_some", { n = busy }),
			on_select = function()
				for _, id in ids do
					M.archive(id)
				end
			end,
		},
		{
			label = locale.s("shell.sidebar.menu.delete"),
			icon = "trash-bin-minimalistic",
			danger = true,
			on_select = function()
				ask_delete(ids)
			end,
		},
	}
	local entries: { any } = {}
	for _, e in all do
		if e then
			table.insert(entries, e)
		end
	end
	-- (The registry is the plugin system's: without it, the app's alone. An
	-- item is told one session.)
	local menus: { extend: ((entries: { any }, kind: string, context: { [string]: any }) -> { any })? }? =
		boundary.load("@app/screens/plugins/menus")
	local extend = menus and menus.extend
	if extend and one then
		return extend(entries, "session", { id = one.id })
	end
	return entries
end
local function menu(id: string): { any }?
	return menu_of({ id })
end

-- The same menu, for a session shown elsewhere (the panel's side chat rows
-- and tabs): a side chat's without Pin and Move to.
M.session_menu = menu

-- The rename dialog, one for the window.
-- A project edited (its name and its icon: screens/shell/project_editor),
-- or removed with its sessions ("Remove project?"), from its header's
-- right click.
local project_acting = ui.state("shell_project_acting", nil :: string?)
local project_remove_open = ui.state("shell_project_remove_open", false)
-- Of a repository on several devices, the checkouts to remove, by id.
local project_remove_chosen = ui.state("shell_project_remove_chosen", {} :: { [string]: boolean })
local function project_of(id: string?): sessions.Project?
	for _, p in sessions.projects:get() do
		if p.id == id then
			return p
		end
	end
	return nil
end
local function project_menu(id: string): { any }?
	local p = project_of(id)
	if not p then
		return nil
	end
	return {
		{
			label = locale.s("shell.workspace.project_settings"),
			icon = "settings",
			on_select = function()
				if view.zeron_projects:peek() and (view.destination:peek() == "home" or view.destination:peek() == "tasks") then
					view.project_popup:set({ project = id, tool = "settings" })
				else
					ui.batch(function()
						view.project:set(id)
						view.project_tool:set("settings")
					end)
				end
			end,
		},
		{
			label = locale.s("shell.sidebar.menu.edit_project"),
			icon = "pen",
			on_select = function()
				M.edit_project(id)
			end,
		},
		{
			label = locale.s("shell.sidebar.menu.remove"),
			icon = "trash-bin-minimalistic",
			danger = true,
			on_select = function()
				-- (Of a repository on several devices: this device's, to begin with.)
				local now = sessions.now:peek()
				local chosen: { [string]: boolean } = {}
				for _, q in checkouts_of(p, now.projects) do
					if q.device == now.here then
						chosen[q.id] = true
					end
				end
				project_remove_chosen:set(chosen)
				project_acting:set(id)
				project_remove_open:set(true)
			end,
		},
	}
end
local function project_dialogs(): Node
	-- The checkouts of the project being removed (one, for most).
	local function acting_checkouts(): { any }
		local p = project_of(project_acting:get())
		return if p then checkouts_of(p, sessions.projects:get()) else {}
	end
	local function device_of(q: any): string
		for _, d in sessions.now:peek().devices do
			if d.id == q.device then
				return d.name
			end
		end
		return locale.s("shell.sidebar.project.its_device")
	end
	local function chats_in(id: string): number
		local n = 0
		for _, c in sessions.now:peek().chats do
			if c.project == id then
				n += 1
			end
		end
		return n
	end
	-- (Its sessions as Zeron counts them: those in it, not archived.)
	local function removing(): string
		local id = project_acting:get()
		local p = project_of(id)
		local name = if p then p.name else locale.s("shell.sidebar.project.this_project")
		local n = 0
		for _, c in sessions.now:get().chats do
			if c.project == id then
				n += 1
			end
		end
		local device = locale.s("shell.sidebar.project.its_device")
		for _, d in sessions.devices:get() do
			if p and d.id == p.device then
				device = d.name
			end
		end
		return locale.s("shell.sidebar.project.removing", { name = name, n = n, device = device })
	end
	return ui.column {
		-- Its name and its icon (Edit project…), once first opened.
		ui.presence(function(): string?
			return if project_editor_used:get() then "editor" else nil
		end, function(): Node
			return project_editor().Dialog()
		end),
		ds.Dialog {
			open = project_remove_open,
			title = ui.t("shell.sidebar.project.remove_title") :: any,
			tone = "danger",
			size = "sm",
			confirm = {
				label = ui.t("common.remove") :: any,
				on_click = function()
					local id = project_acting:peek()
					project_acting:set(nil)
					if not id then
						return
					end
					-- The one project, or the checkouts ticked.
					local going: { string } = { id }
					local list = acting_checkouts()
					if #list > 1 then
						going = {}
						for _, q in list do
							if project_remove_chosen:peek()[q.id] then
								table.insert(going, q.id)
							end
						end
					end
					for _, gone in going do
						-- (Showing it, or one of its sessions: a new chat instead.)
						local shown = route.session:peek()
						if route.chat:peek().project == gone or (shown and shown.project == gone) then
							route.new_chat()
						end
						project_calls.delete(gone):after(function() end, function(err: any)
							ds.toast.show { title = locale.s("shell.sidebar.project.couldnt_remove"), body = if type(err) == "string" then err else nil, tone = "danger" }
						end)
					end
				end,
			},
			ui.presence(function(): string
				return if #acting_checkouts() > 1 then "several" else "one"
			end, function(kind: string): Node
				if kind == "one" then
					return ui.text { removing, w_full = true, wrap = true, text_size = "$font.size.md", line_height = "$font.line.md", color = "$text.secondary" }
				end
				return ui.column {
					w_full = true,
					gap = "$space.3",
					ui.text {
						function(): string
							local p = project_of(project_acting:get())
							return locale.s("shell.sidebar.project.removing_where", { name = if p then p.name else "" })
						end,
						w_full = true,
						wrap = true,
						text_size = "$font.size.md",
						line_height = "$font.line.md",
						color = "$text.secondary",
					},
					ui.each(ui.computed(acting_checkouts), function(q: any): Node
						return ds.Checkbox {
							label = device_of(q),
							description = locale.s("shell.sidebar.project.checkout", { n = chats_in(q.id), path = q.path }),
							value = function(): boolean
								return project_remove_chosen:get()[q.id] == true
							end,
							on_change = function(on: boolean)
								local next = table.clone(project_remove_chosen:peek())
								next[q.id] = if on then true else nil
								project_remove_chosen:set(next)
							end,
						}
					end, {
						key = function(q: any): string
							return q.id
						end,
					}),
				}
			end, { w_full = true }),
		},
	}
end

-- Deleting sessions, asked once more (Zeron's "Delete session?"): for
-- good, so its red Delete waits on Cancel.
local function title_of(c: sessions.Chat?): string
	return if c and c.title ~= "" then (string.gsub(c.title, "%s+", " ")) else locale.s("shell.sidebar.session.new_session")
end
local function delete_dialog(): Node
	local function says(): string
		local first, of = deleting:get()[1], delete_of:get()
		local will = if of == 1
			then locale.s("shell.sidebar.session.will_delete", { title = title_of(if first then chat(first) else nil) })
			else locale.s("shell.sidebar.session.will_delete_some", { n = of })
		local subagents, sides = delete_subagents:get(), delete_sides:get()
		local also = if subagents > 0 and sides > 0
			then locale.s("shell.sidebar.session.also_deletes_both", { of = of, subagents = subagents, sides = sides })
			elseif subagents > 0 then locale.s("shell.sidebar.session.also_deletes_subagents", { of = of, n = subagents })
			elseif sides > 0 then locale.s("shell.sidebar.session.also_deletes_side", { of = of, n = sides })
			else nil
		if not also then
			return will
		end
		return locale.s("shell.sidebar.session.will_delete_with", { will = will, also = also })
	end
	return ds.Dialog {
		open = delete_open,
		title = function(): string
			local of = delete_of:get()
			return if of == 1 then locale.s("shell.sidebar.session.delete_title") else locale.s("shell.sidebar.session.delete_title_some", { n = of })
		end,
		tone = "danger",
		size = "sm",
		confirm = {
			label = ui.t("common.delete") :: any,
			on_click = function()
				local ids = deleting:peek()
				deleting:set({})
				for _, id in ids do
					-- (Its title now: refused, the window has already left it.)
					local title = title_of(chat(id))
					if route.current:peek().session == id then
						route.new_chat()
					end
					sessions.delete(id):after(function() end, function(err: any)
						ds.toast.show {
							title = locale.s("shell.sidebar.session.couldnt_delete", { title = title }),
							body = if type(err) == "string" and err ~= "" then err else nil,
							tone = "warning",
						}
					end)
				end
			end,
		},
		-- (As its own body line, but following the session.)
		ui.text { says, w_full = true, wrap = true, text_size = "$font.size.md", line_height = "$font.line.md", color = "$text.secondary" },
	}
end

-- Sleep until a time of your own: a day and a time from a minute ahead.
local function sleep_dialog(): Node
	return ds.Dialog {
		open = sleep_custom_open,
		title = ui.t("shell.activity.sleep.custom_title") :: any,
		-- Under it, the moment chosen, in words: what Sleep will do.
		body = function(): string
			local at = sleep_custom_at:get()
			if not at then
				return ""
			end
			return locale.s("shell.activity.sleep.until_when", {
				day = locale.weekday(at),
				date = locale.month_day(at),
				time = locale.clock(at),
			})
		end,
		size = "sm",
		confirm = {
			label = ui.t("shell.activity.sleep.title") :: any,
			-- (A time that has passed, or none chosen, puts nothing to sleep.)
			on_click = function()
				local ids, at = sleep_custom:peek(), sleep_custom_at:peek()
				sleep_custom:set({})
				sleep_custom_open:set(false)
				if at and at > os.time() then
					for _, id in ids do
						activity.sleep(id, at)
					end
				end
			end,
		},
		-- (Built as it opens: its month of days is nothing to keep.)
		build = function(): Node
			return ds.DatePicker {
				id = "sleep-custom",
				value = sleep_custom_at,
				min = function(): number
					return os.time() + 60
				end,
				label = ui.t("shell.activity.sleep.custom_title") :: any,
			}
		end,
	}
end

local function rename_dialog(): Node
	local function done()
		local id = renaming:peek()
		local title = string.match(new_title:peek(), "^%s*(.-)%s*$") or ""
		renaming:set(nil)
		rename_open:set(false)
		if id and title ~= "" then
			ChatActions.rename(id, title)
		end
	end
	return ds.Dialog {
		open = rename_open,
		title = ui.t("shell.sidebar.session.rename_title") :: any,
		size = "sm",
		confirm = { label = ui.t("common.rename") :: any, on_click = done },
		ds.TextField { value = new_title, label = ui.t("shell.sidebar.session.name"), placeholder = function(): string
			return locale.s("shell.sidebar.session.name_placeholder")
		end, select_on_focus = true, w_full = true },
	}
end

local function workspace_project(): sessions.Project?
	return project_of(view.tool_project:get())
end

local workspace_project_rows = ui.computed(function(): { sessions.Project }
	return sessions.projects:get()
end)

local function is_project_chat_included(project_id: string): boolean
	if view.include_project_chats:get() then
		return true
	end
	return table.find(view.included_chat_projects:get(), project_id) ~= nil
end

local function has_any_project_chats_included(): boolean
	if view.include_project_chats:get() then
		return true
	end
	local ids = view.included_chat_projects:get()
	for _, p in workspace_project_rows:get() do
		if table.find(ids, p.id) ~= nil then
			return true
		end
	end
	return false
end

local function all_projects_chats_included(): boolean
	local projects = workspace_project_rows:get()
	if #projects == 0 then
		return false
	end
	if view.include_project_chats:get() then
		return true
	end
	local ids = view.included_chat_projects:get()
	for _, p in projects do
		if table.find(ids, p.id) == nil then
			return false
		end
	end
	return true
end

local function some_projects_chats_included(): boolean
	if all_projects_chats_included() then
		return false
	end
	local ids = view.included_chat_projects:get()
	for _, p in workspace_project_rows:get() do
		if table.find(ids, p.id) ~= nil then
			return true
		end
	end
	return false
end

local function set_all_project_chats(on: boolean)
	ui.batch(function()
		view.include_project_chats:set(on)
		view.included_chat_projects:set({})
	end)
end

local function set_project_chat_included(project_id: string, on: boolean)
	local projects = workspace_project_rows:peek()
	local all = view.include_project_chats:peek()
	local ids = view.included_chat_projects:peek()
	local next_ids: { string } = {}
	if all and not on then
		for _, p in projects do
			if p.id ~= project_id then
				table.insert(next_ids, p.id)
			end
		end
	else
		next_ids = table.clone(ids)
		local at = table.find(next_ids, project_id)
		if on and not at then
			table.insert(next_ids, project_id)
		elseif not on and at then
			table.remove(next_ids, at)
		end
	end
	local covers_all = #projects > 0
	if covers_all then
		for _, p in projects do
			if table.find(next_ids, p.id) == nil then
				covers_all = false
				break
			end
		end
	end
	ui.batch(function()
		if covers_all then
			view.include_project_chats:set(true)
			view.included_chat_projects:set({})
		else
			view.include_project_chats:set(false)
			view.included_chat_projects:set(next_ids)
		end
	end)
end

local workspace_loose_chats = ui.computed(function(): { sessions.Chat }
	local out: { sessions.Chat } = {}
	for _, c in sessions.now:get().chats do
		if not c.project or is_project_chat_included(c.project) then
			table.insert(out, c)
		end
	end
	table.sort(out, function(a: sessions.Chat, b: sessions.Chat): boolean
		return a.updated > b.updated
	end)
	return out
end)

type AutomationChatGroup = {
	id: string,
	task: scheduled.ScheduledTask,
	chats: { sessions.Chat },
	latest: number,
}

local workspace_regular_chats = ui.computed(function(): { sessions.Chat }
	local map = scheduled.session_automation_map()
	local out: { sessions.Chat } = {}
	for _, c in workspace_loose_chats:get() do
		if not map[c.id] and not bots.owns_chat(c.id) and not assistant.owns_chat(c.id) then
			table.insert(out, c)
		end
	end
	return out
end)

local workspace_automation_groups = ui.computed(function(): { AutomationChatGroup }
	local map = scheduled.session_automation_map()
	local by_id: { [string]: AutomationChatGroup } = {}
	local out: { AutomationChatGroup } = {}
	for _, c in workspace_loose_chats:get() do
		local task = map[c.id]
		if task then
			local group = by_id[task.id]
			if not group then
				group = { id = task.id, task = task, chats = {}, latest = c.updated }
				by_id[task.id] = group
				table.insert(out, group)
			end
			table.insert(group.chats, c)
			if c.updated > group.latest then
				group.latest = c.updated
			end
		end
	end
	table.sort(out, function(a: AutomationChatGroup, b: AutomationChatGroup): boolean
		return a.latest > b.latest
	end)
	return out
end)

local function workspace_chat_row(get_chat: () -> sessions.Chat, show_project: boolean?): Node
	local function cur(): any
		local c = get_chat()
		return {
			id = c.id,
			title = c.title,
			status = c.status,
			time = c.updated,
			agent = c.agent,
			model = c.model,
			harness = c.harness,
			agent_icon = (c :: any).agent_icon,
			device = c.device,
			branch = c.branch,
			subagents = (c.running_subagents or 0) + (c.working_side_chats or 0),
		}
	end
	local function id(): string
		return get_chat().id
	end
	local trail: Node? = nil
	if show_project then
		local function project_id(): string
			local pid = get_chat().project
			if pid and pid ~= "" and project_of(pid) then
				return pid
			end
			return ""
		end
		trail = ui.show(function(): boolean
			return project_id() ~= ""
		end, ui.presence(project_id, function(pid: string): Node
			if pid == "" then
				return ui.div {}
			end
			local function project_name(): string
				local p = project_of(pid)
				return if p then p.name else ""
			end
			return ui.div {
				shrink = 0,
				tooltip = project_name(),
				ds.Tile {
					label = project_name,
					hue = function(): string?
						return route.hue(pid)
					end,
					src = function(): string?
						local l = route.look(pid)
						return if l then l.src else nil
					end,
					emoji = function(): string?
						local l = route.look(pid)
						return if l then l.emoji else nil
					end,
					project = pid,
					size = 16,
				},
			}
		end))
	end
	return ds_session_row.Row {
		cur = cur,
		compact = function(): boolean
			return shared.compact:get()
		end,
		detail = function(): string
			return if shared.details.location:get() then get_chat().device else ""
		end,
		branch = function(): boolean
			return shared.details.branch:get()
		end,
		selected = function(): boolean
			return shared.selected:get() == id()
		end,
		trail = trail,
		on_click = function()
			if view.destination:peek() ~= "home" then
				view.destination:set("home")
			end
			route.open_session(id())
		end,
		menu = function()
			return menu(id())
		end,
	}
end

local function workspace_thread_id(): string?
	local p = workspace_project()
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

local function open_project_thread()
	local target = workspace_thread_id()
	if target then
		view.destination:set("home")
		route.open_session(target)
	else
		local project = workspace_project()
		if project then
			view.destination:set("home")
			route.new_chat(project.id)
		end
	end
	view.project_popup:set(nil)
end

local function section_heading(id: string, name: string, open: State<boolean>, action: Node?): Node
	return ui.row {
		id = `workspace-section-{id}`,
		w_full = true,
		h = 26,
		gap = "$space.1",
		items = "center",
		ui.button {
			id = `workspace-section-{id}-toggle`,
			role = "button",
			label = locale.t(name),
			w_full = true,
			grow = 1,
			min_w = 0,
			h = 26,
			px = "$space.1",
			gap = "$space.1",
			items = "center",
			justify = "start",
			bg = "#00000000",
			color = "$text.secondary",
			cursor = "pointer",
			hover = { bg = "$hover", color = "$text.primary" },
			on_click = function()
				open:set(not open:peek())
			end,
			ds.Icon { name = function(): any
				return if open:get() then "alt-arrow-down" else "alt-arrow-right"
			end, size = 12 },
			ui.text { locale.t(name), grow = 1, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", align = "left" },
		},
		action,
	}
end

local function add_project()
	local add: any = boundary.load("@app/screens/shell/add_project")
	if add and add.open then
		add.open()
	end
end

local function chats_filter_menu(): Node
	local open = ui.use_state(false)
	local trigger = ds.IconButton {
		id = "workspace-chats-filter",
		icon = "filter",
		label = ui.t("shell.workspace.filter_chats"),
		size = "sm",
		tone = "quiet",
		lit = function(): boolean
			return open:get() or has_any_project_chats_included()
		end,
		selected = has_any_project_chats_included,
		expanded = function(): boolean
			return open:get()
		end,
		on_click = function()
			open:set(not open:peek())
		end,
	}
	return ui.popover(Menu.panel {
		open = open,
		anchor = trigger,
		placement = { side = "bottom", align = "end", offset = 6 },
		w = 240,
		label = locale.s("shell.workspace.filter_chats"),
		build = function(): Node
			local projects = workspace_project_rows:get()
			local empty = #projects == 0
			return ui.column {
				w_full = true,
				p = "$space.2",
				gap = "$space.1",
				ui.text {
					locale.t("shell.workspace.include_project_chats"),
					text_size = "$font.size.xs",
					color = "$text.tertiary",
					px = "$space.1",
					pb = "$space.1",
				},
				ui.div {
					id = "workspace-chats-filter-all",
					w_full = true,
					px = "$space.1",
					py = "$space.1",
					rounded = "$radius.sm",
					hover = { bg = "$hover" },
					ds.Checkbox {
						label = locale.t("shell.workspace.projects"),
						value = all_projects_chats_included,
						mixed = some_projects_chats_included,
						disabled = empty,
						on_change = set_all_project_chats,
					},
				},
				ui.scroll {
					id = "workspace-chats-filter-list",
					w_full = true,
					max_h = 220,
					fade = { 8, 8 },
					fade_overflow = true,
					ui.column {
						w_full = true,
						pl = "$space.5",
						gap = "$space.1",
						if empty
							then ui.text {
								locale.t("shell.workspace.no_projects"),
								text_size = "$font.size.xs",
								color = "$text.tertiary",
								px = "$space.1",
							}
							else ui.each(workspace_project_rows, function(_p: sessions.Project, _i: number, row: State<sessions.Project>): Node
								local project_key = row:peek().id
								local function project_id(): string
									return row:get().id
								end
								local function project_name(): string
									return row:get().name
								end
								return ui.div {
									id = `workspace-chats-filter-project-{project_key}`,
									w_full = true,
									px = "$space.1",
									py = "$space.1",
									rounded = "$radius.sm",
									hover = { bg = "$hover" },
									ds.Checkbox {
										label = project_name,
										value = function(): boolean
											return is_project_chat_included(project_id())
										end,
										on_change = function(on: boolean)
											set_project_chat_included(project_id(), on)
										end,
									},
								}
							end, {
								key = function(p: sessions.Project): string
									return p.id
								end,
								w_full = true,
								gap = "$space.1",
							}),
					},
				},
			}
		end,
	})
end

local function project_view_switch(): Node
	return ds.IconButton {
		id = "workspace-project-view-switch",
		icon = "folder",
		label = function(): string
			return locale.s(if view.zeron_projects:get() then "shell.workspace.show_workspace_projects" else "shell.workspace.show_zeron_projects")
		end,
		tooltip = locale.s("shell.workspace.toggle_project_view"),
		size = "sm",
		tone = "quiet",
		lit = view.zeron_projects,
		on_click = function()
			view.zeron_projects:set(not view.zeron_projects:peek())
		end,
	}
end

local function workspace_home_navigation(): Node
	local sections = view.workspace_sections
	local project_pane_expanded = ui.use_state(false)
	local function selected_project_id(): string
		if not sections.projects:get() or view.zeron_projects:get() then
			return ""
		end
		local project = workspace_project()
		return if project then project.id else ""
	end
	local chat_actions = ui.row {
		gap = "$space.1",
		chats_filter_menu(),
		ds.IconButton {
			icon = "pen-new-square",
			label = ui.t("ds.sidebar.new_chat"),
			size = "sm",
			tone = "quiet",
			on_click = function()
				view.destination:set("home")
				route.new_chat("none")
			end,
		},
	}
	local project_add = ds.IconButton {
		icon = "plus",
		label = ui.t("shell.workspace.add_project"),
		size = "sm",
		tone = "quiet",
		on_click = add_project,
	}
	local bot_add = ds.IconButton {
		id = "workspace-add-bot",
		icon = "plus",
		label = ui.t("shell.workspace.add_bot"),
		size = "sm",
		tone = "quiet",
		disabled = bots.host_missing,
		on_click = function() bots.add(nil) end,
	}
	local project_tiles = ui.scroll_x {
		id = "workspace-project-selector-scroll",
		w_full = true,
		min_w = 0,
		h = 68,
		fade_x = { 12, 12 },
		fade_overflow = true,
		ui.row {
			role = "group",
			label = ui.t("shell.workspace.projects"),
			gap = "$space.1",
			items = "start",
			shrink = 0,
			ui.each(workspace_project_rows, function(_p: sessions.Project, _i: number, row: State<sessions.Project>): Node
			local project_key = row:peek().id
				local function current(): sessions.Project
					return row:get()
				end
			local function project_id(): string
				return current().id
			end
			local function project_name(): string
				return current().name
			end
			local function selected(): boolean
				return view.project:get() == project_id()
			end
			local tile = ds.Surface {
					id = `workspace-project-{project_key}`,
				role = "button",
				focusable = true,
				label = function(): string
					return locale.s("shell.workspace.project_label", { name = project_name() })
				end,
				selected = selected,
				pressed = selected,
				depth = "flat",
				w = 58,
				h = 66,
				shrink = 0,
				p = "$space.1",
				gap = "$space.1",
				items = "center",
				justify = "center",
				on_click = function()
					local id = project_id()
					view.project:set(if view.project:peek() == id then nil else id)
				end,
				ds.Tile {
					label = project_name,
					hue = function(): string?
						return route.hue(project_id())
					end,
					src = function(): string?
						local l = route.look(project_id())
						return if l then l.src else nil
					end,
					emoji = function(): string?
						local l = route.look(project_id())
						return if l then l.emoji else nil
					end,
					project = project_id,
					size = 30,
				},
				FadeText { project_name, max_w = 52, text_size = "$font.size.xs", color = "$text.secondary", align = "center" },
			}
			return ContextMenu {
				label = locale.t("shell.workspace.project_actions", { name = project_name() }),
				items = function()
					return project_menu(project_id())
				end,
				tile,
			}
			end, {
				key = function(p: sessions.Project): string
					return p.id
				end,
				gap = "$space.1",
				items = "start",
			}),
		},
	}
	local selected_project = ui.presence(selected_project_id, function(id: string): Node
		if id == "" then
			return ui.div {}
		end
		return ui.row {
			id = "workspace-project-heading",
			w_full = true,
			relative = true,
			h = 28,
			gap = "$space.2",
			items = "center",
			justify = "center",
			ui.row {
				min_w = 0,
				max_w = 196,
				gap = "$space.1",
				items = "center",
				justify = "center",
				ds.Tile {
					label = function(): string
						local p = workspace_project()
						return if p then p.name else ""
					end,
					hue = function(): string?
						return route.hue(id)
					end,
					src = function(): string?
						local l = route.look(id)
						return if l then l.src else nil
					end,
					emoji = function(): string?
						local l = route.look(id)
						return if l then l.emoji else nil
					end,
					project = id,
					size = 18,
				},
				FadeText {
					function(): string
						local p = workspace_project()
						return if p then p.name else ""
					end,
					max_w = 164,
					min_w = 0,
					text_size = "$font.size.md",
					line_height = "$font.line.md",
					weight = "$font.weight.semibold",
					color = "$text.primary",
					align = "center",
				},
			},
		ui.div {
			absolute = true,
			right = 0,
			top = 2,
			bottom = 2,
			items = "center",
			justify = "center",
			ds.IconButton {
				icon = "pen",
				label = ui.t("shell.sidebar.menu.edit_project"),
				size = "sm",
				tone = "quiet",
				disabled = function(): boolean
					return workspace_project() == nil
				end,
				on_click = function()
					local p = workspace_project()
					if p then
						M.edit_project(p.id)
					end
				end,
			},
		},
		}
	end)
	local chats_body = ui.show(sections.chats, ui.column {
		id = "workspace-chats-content",
		w_full = true,
		gap = "$space.2",
		ui.presence(function(): string
			return if #workspace_regular_chats:get() > 0 or #workspace_automation_groups:get() > 0 then "found" else "empty"
		end, function(kind: string): Node
			if kind == "empty" then
				return ui.text {
					function(): string
						return locale.s(if has_any_project_chats_included() then "shell.workspace.no_chats" else "shell.workspace.no_non_project_chats")
					end,
					id = "workspace-no-non-project-chats",
					px = "$space.2",
					pb = "$space.1",
					text_size = "$font.size.xs",
					line_height = "$font.line.xs",
					color = "$text.tertiary",
				}
			end
			return ui.column {
				id = "workspace-chats-scroll",
				w_full = true,
				gap = "$space.2",
				ui.each(workspace_automation_groups, function(_g: AutomationChatGroup, _i: number, group_row: State<AutomationChatGroup>): Node
					local gid = group_row:peek().id
					return ui.column {
						id = `sidebar-automation-group-{gid}`,
						w_full = true,
						gap = "$zeron.space.hair",
						ui.button {
							id = `sidebar-automation-heading-{gid}`,
							role = "button",
							label = function(): string
								return group_row:get().task.title
							end,
							w_full = true,
							h = 26,
							px = "$space.2",
							gap = "$space.2",
							items = "center",
							justify = "start",
							rounded = "$radius.md",
							bg = "#00000000",
							color = "$text.tertiary",
							cursor = "pointer",
							hover = { bg = "$hover", color = "$text.primary" },
							on_click = function()
								scheduled.open_detail(group_row:peek().id)
							end,
							ds.Icon { name = "clock-circle", size = 14 },
							ui.text {
								function(): string
									return group_row:get().task.title
								end,
								grow = 1,
								min_w = 0,
								truncate = true,
								text_size = "$font.size.sm",
								line_height = "$font.line.sm",
								weight = "$font.weight.medium",
								align = "left",
							},
						},
						ui.column {
							w_full = true,
							pl = "$space.3",
							gap = "$space.1",
							ui.each(ui.computed(function(): { sessions.Chat }
								return group_row:get().chats
							end), function(_c: sessions.Chat, _j: number, row: State<sessions.Chat>): Node
								return workspace_chat_row(function(): sessions.Chat
									return row:get()
								end, true)
							end, {
								key = function(c: sessions.Chat): string
									return c.id
								end,
								w_full = true,
								gap = "$space.1",
							}),
						},
					}
				end, {
					key = function(g: AutomationChatGroup): string
						return g.id
					end,
					w_full = true,
					gap = "$space.2",
				}),
				ui.each(workspace_regular_chats, function(_c: sessions.Chat, _i: number, row: State<sessions.Chat>): Node
					return workspace_chat_row(function(): sessions.Chat
						return row:get()
					end, true)
				end, {
					key = function(c: sessions.Chat): string
						return c.id
					end,
					w_full = true,
					gap = "$space.2",
				}),
			}
		end, { w_full = true }),
	})
	local bots_body = bots.body(sections.bots, workspace_chat_row, function(id: string)
		view.destination:set("home")
		route.open_session(id)
	end, nil)
	local function no_projects(): boolean
		return #workspace_project_rows:get() == 0 and sessions.state:get() == "ready"
	end
	local projects_body = ui.show(function(): boolean
		return sections.projects:get() and (not view.zeron_projects:get() or no_projects())
	end, ui.column {
		id = "workspace-projects-content",
		w_full = true,
		ui.show(no_projects, ui.row {
			id = "workspace-no-projects",
			w_full = true,
			h = 38,
			items = "center",
			color = "$text.tertiary",
			ui.text { locale.t("shell.workspace.no_projects"), text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.tertiary" },
		}),
		ui.presence(function(): boolean
			return not view.zeron_projects:get() and #workspace_project_rows:get() > 0
		end, function(show: boolean): Node
			return if show then project_tiles else ui.div {}
		end, { w_full = true }),
	})
	return ui.column {
		id = "workspace-navigation",
		w_full = true,
		shrink = 0,
		gap = "$space.1",
		ui.column {
			w_full = true,
			gap = "$space.1",
			hidden = function(): boolean
				return project_pane_expanded:get() and selected_project_id() ~= ""
			end,
			section_heading("chats", "shell.workspace.chats", sections.chats, chat_actions),
			chats_body,
			section_heading("bots", "shell.workspace.bots", sections.bots, bot_add),
			bots_body,
			section_heading("projects", "shell.workspace.projects", sections.projects, if view.zeron_projects_switch then ui.row {
				gap = "$space.1",
				project_view_switch(),
				project_add,
			} else project_add),
			projects_body,
		},
		ui.column {
			w_full = true,
			gap = "$space.1",
			hidden = function(): boolean
				return selected_project_id() == ""
			end,
			ui.button {
				id = "workspace-project-pane-toggle",
				role = "button",
				label = function(): string
					return locale.s(if project_pane_expanded:get()
						then "shell.workspace.restore_sidebar_sections"
						else "shell.workspace.expand_project_pane")
				end,
				w_full = true,
				h = 18,
				p = 0,
				shrink = 0,
				gap = "$space.1",
				items = "center",
				rounded = "$radius.sm",
				bg = "#00000000",
				color = "$text.secondary",
				hover = { bg = "$hover", color = "$text.primary" },
				cursor = "pointer",
				on_click = function()
					project_pane_expanded:set(not project_pane_expanded:peek())
				end,
				ui.div { grow = 1, h = 1, bg = "$border.subtle" },
				ds.Icon {
					name = function(): any
						return if project_pane_expanded:get() then "alt-arrow-down" else "alt-arrow-up"
					end,
					size = 14,
				},
				ui.div { grow = 1, h = 1, bg = "$border.subtle" },
			},
			selected_project,
		},
	}
end

local function pull_requests_navigation(): Node
	return ui.column {
		id = "global-pull-requests-sidebar-navigation",
		w_full = true,
		shrink = 0,
		gap = "$space.1",
		ui.div { w_full = true, h = 1, shrink = 0, bg = "$border.subtle" },
	}
end

local function top_nav_row(
	id: string,
	icon: string,
	label_key: string,
	selected: () -> boolean,
	on_click: () -> (),
	badge_count: (() -> number)?
): Node
	return ds.Surface {
		id = id,
		role = "button",
		focusable = true,
		kind = "plain",
		interactive = true,
		depth = "flat",
		selected = selected,
		w_full = true,
		h = 30,
		px = "$space.2",
		rounded = "$radius.lg",
		on_click = on_click,
		ui.row {
			w_full = true,
			h_full = true,
			gap = "$space.2",
			items = "center",
			ds.Icon { name = icon :: any, size = 16, color = "$text.secondary" },
			FadeText {
				locale.t(label_key),
				grow = 1,
				min_w = 0,
				text_size = "$font.size.md",
				line_height = "$font.line.md",
				weight = "$font.weight.medium",
				color = "$text.primary",
			},
			if badge_count
				then ui.show(function(): boolean
					return badge_count() > 0
				end, ui.row {
					id = `{id}-badge`,
					h = 18,
					min_w = 18,
					px = "$space.1",
					items = "center",
					justify = "center",
					rounded = "$radius.full",
					bg = "$accent",
					ui.text {
						function(): string
							local n = badge_count()
							return if n > 99 then "99+" else tostring(n)
						end,
						text_size = "$font.size.xs",
						line_height = "$font.line.xs",
						weight = "$font.weight.medium",
						color = "$accent.text",
						tabular = true,
					},
				})
				else nil,
		},
	}
end

local function workspace_header(): Node
	return ui.show(function(): boolean
		return route.current:get().name ~= "plugin"
	end, ui.column {
		id = "workspace-top-nav",
		w_full = true,
		shrink = 0,
		gap = "$zeron.list.gap",
		pb = "$space.1",
		top_nav_row("sidebar-nav-home", "home", "shell.workspace.home", function(): boolean
			return view.destination:get() == "dashboard" and route.current:get().name ~= "settings"
		end, function()
			view.open_workspace("dashboard")
		end, function(): number
			return home_dashboard.count:get()
		end),
		top_nav_row("sidebar-nav-assistant", "magic-stick", "shell.workspace.assistant", function(): boolean
			return view.destination:get() == "assistant" and route.current:get().name ~= "settings"
		end, function()
			view.open_workspace("assistant")
		end, function(): number
			return assistant.count:get()
		end),
		top_nav_row("sidebar-nav-library", "folder-with-files", "shell.workspace.library", function(): boolean
			return view.destination:get() == "library" and route.current:get().name ~= "settings"
		end, function()
			view.open_workspace("library")
		end),
		top_nav_row("sidebar-nav-automations", "calendar", "shell.workspace.automations", function(): boolean
			return view.destination:get() == "scheduled" and route.current:get().name ~= "settings"
		end, function()
			scheduled.open_index()
		end),
		top_nav_row("sidebar-nav-customizations", "plug-circle", "shell.workspace.customizations", function(): boolean
			return (view.destination:get() == "customizations" and route.current:get().name ~= "settings")
				or route.current:get().name == "plugin"
		end, function()
			view.open_workspace("customizations")
		end),
		ui.div { w_full = true, h = 1, mt = "$space.1", bg = "$border.subtle" },
	})
end

local function workspace_navigation(): Node
	return ui.presence(function(): string
		return if view.destination:get() == "pull_requests" then "pull_requests" else "home"
	end, function(which: string): Node
		if which == "pull_requests" then
			return pull_requests_navigation()
		end
		return workspace_home_navigation()
	end, { w_full = true, shrink = 0 })
end

local workspace_view = ui.computed(function(): string
	local destination = view.destination:get()
	if destination == "pull_requests" then
		return "global_pull_requests"
	end
	if not view.workspace_sections.projects:get() then
		return "blank"
	elseif view.zeron_projects:get() then
		return "project-list"
	end
	local project = view.project:get()
	if not project or not project_of(project) then return "blank" end
	local tool = view.project_tool:get()
	return if tool ~= "settings" and view.project_sidebar_tool:get()[project] then "project-tools" else tool
end)

local function project_detail(label: string, value: () -> string): Node
	return ui.row {
		w_full = true,
		min_h = 28,
		py = "$space.1",
		gap = "$space.2",
		items = "start",
		ui.text { locale.t(label), w = 76, shrink = 0, text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.tertiary" },
		ui.text { value, grow = 1, min_w = 0, text_size = "$font.size.sm", line_height = "$font.line.sm", color = "$text.secondary", wrap = true },
	}
end

local function overview_view(): Node
	return ui.column {
		id = "project-view-overview",
		w_full = true,
		grow = 1,
		min_h = 0,
		gap = "$space.1",
		pt = "$space.2",
		project_detail("shell.workspace.path", function(): string
			local p = workspace_project()
			return if p then p.path else ""
		end),
		project_detail("shell.workspace.device", function(): string
			local p = workspace_project()
			if not p then
				return ""
			end
			for _, d in sessions.devices:get() do
				if d.id == p.device then
					return d.name
				end
			end
			return locale.s("shell.sidebar.unknown_device")
		end),
		project_detail("shell.workspace.repository", function(): string
			local p = workspace_project()
			return if p then p.repository or p.github or locale.s("shell.workspace.no_repository") else ""
		end),
		project_detail("shell.workspace.threads_count", function(): string
			local p = workspace_project()
			if not p then
				return "0"
			end
			local count = 0
			for _, c in sessions.now:get().chats do
				if c.project == p.id then
					count += 1
				end
			end
			return tostring(count)
		end),
		ds.Button {
			tone = "ghost",
			size = "xs",
			on_click = function()
				local p = workspace_project()
				if p then
					M.edit_project(p.id)
				end
			end,
			ui.text { locale.t("shell.sidebar.menu.edit_project") },
		},
	}
end

local project_section = project_tools.project_section
local project_nav_row = project_tools.project_nav_row
local choose_project_empty = project_tools.choose_project_empty

local function git_view(): Node
	return ui.presence(function(): string
		local p = workspace_project()
		if not p then
			return "no-project"
		end
		return if p.git then "git" else "not-git"
	end, function(kind: string): Node
		if kind == "no-project" then
			return ds.EmptyState { icon = "git-branch", size = "sm", fill = true, title = ui.t("shell.workspace.choose_project") }
		end
		if kind == "not-git" then
			return ds.EmptyState {
				icon = "git-branch",
				size = "sm",
				fill = true,
				title = ui.t("shell.workspace.not_git_title"),
				body = ui.t("shell.workspace.not_git_body"),
			}
		end
		return ui.column {
			id = "project-view-git",
			w_full = true,
			grow = 1,
			min_h = 0,
			gap = "$space.2",
			pt = "$space.2",
			ui.text { locale.t("shell.workspace.git_title"), text_size = "$font.size.md", line_height = "$font.line.md", weight = "$font.weight.medium", color = "$text.primary" },
			ui.text { locale.t("shell.workspace.git_body"), text_size = "$font.size.sm", line_height = "$font.line.sm", color = "$text.secondary", wrap = true },
			project_detail("shell.workspace.repository", function(): string
				local p = workspace_project()
				return if p then p.repository or p.github or p.path else ""
			end),
			ds.Button {
				tone = "ghost",
				size = "xs",
				disabled = function(): boolean
					return workspace_thread_id() == nil
				end,
				on_click = open_project_thread,
				ui.text { locale.t("shell.workspace.open_project_thread") },
			},
		}
	end, { w_full = true, grow = 1, min_h = 0 })
end

local function project_settings_view(project: sessions.Project): Node
	local id = project.id
	local name = ui.use_state(project.name)
	local saving = ui.use_state(false)
	local error_message = ui.use_state("")
	local function save_name()
		local next_name = string.match(name:peek(), "^%s*(.-)%s*$") or ""
		local current = project_of(id)
		if not current or saving:peek() then return end
		if next_name == "" then
			error_message:set(locale.s("shell.workspace.project_name_required"))
			return
		end
		error_message:set("")
		if next_name == current.name then
			name:set(next_name)
			return
		end
		saving:set(true)
		sessions.rename_project_or_say(id, next_name):after(function()
			name:set(next_name)
			saving:set(false)
		end, function(err: any)
			saving:set(false)
			error_message:set(tostring(err.message or locale.s("common.something_went_wrong")))
		end)
	end
	local last_name = project.name
	ui.effect(function()
		local current = project_of(id)
		if current and current.name ~= last_name then
			if name:peek() == last_name then name:set(current.name) end
			last_name = current.name
		end
	end)
	return ui.column {
		id = "project-view-settings",
		w_full = true, items = "center",
		ds.Settings.Page {
			title = ui.t("settings.general.title"),
			description = ui.t("shell.workspace.project_general_description"),
			ds.Settings.Section {
				title = ui.t("shell.workspace.project_details"),
				ds.Settings.Group {
					ds.Settings.Row {
						label = locale.t("shell.workspace.project_icon"),
						lead = ds.Tile {
							label = function(): string return (project_of(id) or project).name end,
							hue = function(): string? return route.hue(id) end,
							src = function(): string?
								local look = route.look(id)
								return if look then look.src else nil
							end,
							emoji = function(): string?
								local look = route.look(id)
								return if look then look.emoji else nil
							end,
							project = id, size = 34,
						},
						control = ds.Button {
							id = "project-settings-edit-identity",
							size = "sm",
							tone = "secondary",
							on_click = function() M.edit_project(id) end,
							ui.text { locale.t("shell.workspace.change_project_icon") },
						},
					},
					ds.Settings.Row {
						label = locale.t("shell.workspace.project_name"),
						stacked = true,
						control = ui.column {
							gap = "$space.2",
							ui.row {
								w_full = true, items = "center", gap = "$space.2",
								ui.div {
									grow = 1, min_w = 0,
									ds.TextField {
										name = locale.t("shell.workspace.project_name"),
										value = name,
										w_full = true,
										on_commit = save_name,
									},
								},
								ds.Button {
									size = "sm",
									disabled = function(): boolean
										return saving:get() or name:get() == (project_of(id) or project).name
									end,
									on_click = save_name,
									ui.text { locale.t("common.save") },
								},
							},
							ui.show(function() return error_message:get() ~= "" end, ui.text {
								function() return error_message:get() end, color = "$zeron.status.failed",
							}),
						},
					},
					ds.Settings.Row {
						label = locale.t("shell.workspace.project_folder"),
						description = function(): string return (project_of(id) or project).path or "" end,
						control = if project.device == sessions.here:peek() and project.path ~= "" then ds.Button {
							size = "sm",
							tone = "secondary",
							on_click = function()
								local current = project_of(id)
								if not current then return end
								local files = require("@app/screens/files/api")
								files.reveal({ space = id, device = current.device, root = current.path }, ""):after(function() end, function()
									toast.show { title = ui.t("settings.projects.couldnt_show"):get(), tone = "danger" }
								end)
							end,
							ui.text { ui.t("shell.workspace.project_open_folder") },
						} else nil,
					},
					ds.Settings.Row {
						label = locale.t("shell.workspace.device"),
						description = function(): string
							local device_id = (project_of(id) or project).device
							for _, device in sessions.devices:get() do
								if device.id == device_id then return device.name end
							end
							return device_id or locale.s("shell.sidebar.unknown_device")
						end,
					},
				},
			},
		},
	}
end

local function open_global_pr_board()
	local pages = ui.shared("plugins.pages", {} :: { any }):peek()
	for _, page in pages do
		if page.plugin == "github" and page.id == "pulls" then
			route.plugin_page("github", "pulls")
			return
		end
	end
	route.settings("plugins")
end

local function global_pull_requests_sidebar_view(): Node
	return ds.EmptyState {
		id = "global-pull-requests-sidebar-content",
		icon = "pull-request",
		size = "sm",
		fill = true,
		title = ui.t("shell.workspace.global_pr"),
		body = ui.t("shell.workspace.global_pr_board_body"),
		action = {
			label = locale.t("shell.workspace.browse_pull_requests"),
			icon = "pull-request",
			on_click = open_global_pr_board,
		},
	}
end

local function workspace_threads_header(): Node
	return ui.row {
		id = "workspace-threads-header",
		w_full = true,
		h = 28,
		shrink = 0,
		pl = "$space.1",
		items = "center",
		ui.text { locale.t("shell.workspace.threads"), grow = 1, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.secondary" },
		ds.IconButton {
			icon = "plus",
			label = ui.t("shell.workspace.new_thread"),
			size = "sm",
			tone = "quiet",
			disabled = function(): boolean
				return workspace_project() == nil
			end,
			on_click = function()
				local p = workspace_project()
				if p then
					if view.destination:peek() == "tasks" then
						view.destination:set("home")
					end
					route.new_chat(p.id)
				end
			end,
		},
	}
end

local function project_bots_view(settings: boolean?, fixed_project: string?): Node
	return ui.presence(function(): string
		return fixed_project or view.tool_project:get() or ""
	end, function(project_id: string): Node
		if project_id == "" then return ui.div {} end
		local function is_local(): boolean
			local project = project_of(project_id)
			return project ~= nil and project.device == sessions.here:get()
		end
		local shown = if settings then nil else ui.use_state(true)
		local function can_add(): boolean
			return bots.projects_supported() and is_local()
		end
		local function open_chat(id: string)
			view.project_popup:set(nil)
			view.destination:set("home")
			route.open_session(id)
		end
		local notice = ui.show(function(): boolean return not is_local() end, ui.text {
			locale.t("shell.bots.project_local_only"),
			text_size = "$font.size.sm",
			color = "$text.tertiary",
			wrap = true,
		})
		local query = if settings then ui.use_state("") else nil
		local select_bot = if not settings and fixed_project then function(id: string)
			view.open_project_item(project_id, "bots", id)
		end else nil
		local body = bots.body(shown, workspace_chat_row, open_chat, project_id, query, select_bot)
		if settings then
			local page = require("@app/screens/settings/project_tool_page")
			return page.view(
				"workspace-project-bots", "shell.workspace.bots", "shell.workspace.project_bots_description",
				"shell.workspace.tool_search_bots", query :: State<string>,
				{
					ds.Button {
						id = "workspace-project-add-bot", size = "sm",
						disabled = function() return not can_add() end,
						on_click = function() bots.add(project_id) end,
						ds.Icon { name = "plus", size = 14 },
						ui.text { ui.t("shell.workspace.add_bot") },
					},
				},
				ui.column { w_full = true, gap = "$space.2", notice, body }
			)
		end
		return project_section("workspace-project-bots", "shell.workspace.bots", {
			ds.IconButton {
				id = "workspace-project-add-bot",
				icon = "plus",
				label = ui.t("shell.workspace.add_bot"),
				tone = "quiet",
				size = "sm",
				disabled = function(): boolean return not can_add() end,
				on_click = function()
					-- Close the project-tool modal before opening the bot editor.
					view.project_popup:set(nil)
					bots.add(project_id)
				end,
			},
		}, ui.column { w_full = true, gap = "$space.1", notice, body }, true)
	end, { w_full = true })
end

type ProjectTool = { key: string, label: string, icon: Icon.Name, view: (boolean?, string?) -> Node }

local PROJECT_TOOLS: { ProjectTool } = {
	{ key = "bots", label = "shell.workspace.bots", icon = "bot", view = project_bots_view },
	{ key = "workflows", label = "shell.workspace.workflows", icon = "action-play", view = project_tools.workflows_view },
	{ key = "files", label = "shell.workspace.documents", icon = "document", view = project_tools.documents_view },
	{ key = "commands", label = "shell.workspace.commands", icon = "terminal", view = project_tools.commands_view },
	{ key = "sources", label = "shell.workspace.sources", icon = "global", view = project_tools.sources_view },
}

local function project_tools_shown(project: string): boolean
	return view.project_sidebar_tool:get()[project] ~= nil
end

local function project_tool_picker(id: string, project: string, expand: (() -> ())?): Node
	local function selected(): string
		return view.project_sidebar_tool:get()[project] or "threads"
	end
	local value = {
		get = selected,
		peek = selected,
		set = function(_, tool: string?)
			ui.batch(function()
				view.project_sidebar_tool:set_key(project, if tool == "threads" then nil else tool)
				if view.project:peek() == project then view.project_tool:set("threads") end
				if expand then expand() end
			end)
		end,
	}
	return Dropdown {
		value = value :: any,
		items = function(): { Dropdown.Item }
			local items: { Dropdown.Item } = {
				{ value = "threads", label = locale.s("shell.workspace.threads"), icon = "chat-round-line" },
			}
			for _, tool in PROJECT_TOOLS do
				table.insert(items, { value = tool.key, label = locale.s(tool.label), icon = tool.icon })
			end
			return items
		end,
		search = false,
		width = 184,
		placement = { side = "bottom", align = "end", offset = 6 },
		trigger = function(menu)
			return ds.IconButton {
				id = id,
				icon = "alt-arrow-down",
				label = ui.t("shell.workspace.project_tools_switch"),
				size = "sm",
				tone = "quiet",
				lit = menu.open,
				on_click = menu.toggle,
			}
		end,
	}
end

local function project_settings(): Node
	local project = workspace_project()
	if not project then return choose_project_empty("settings") end
	local page = ui.use_state("general")
	local items: { any } = {
		{ heading = "Project" },
		{ value = "general", label = "General", icon = "settings" },
		{ value = "sharing", label = "Sharing", icon = "users-group-rounded" },
		{ value = "context", label = locale.s("shell.workspace.project_context"), icon = "document" },
		{ heading = "Code" },
		{ value = "tasks", label = "Tasks", icon = "checklist" },
		{ value = "git", label = "Git", icon = "git-branch" },
		{ value = "archived", label = locale.s("shell.workspace.archived_chats"), icon = "archive-minimalistic" },
		{ value = "usage", label = locale.s("shell.workspace.usage"), icon = "list" },
		{ heading = locale.s("shell.workspace.tools_heading") },
	}
	for _, tool in PROJECT_TOOLS do
		table.insert(items, { value = tool.key, label = locale.s(tool.label), icon = tool.icon })
	end
	local task_settings = require("@app/screens/settings/tasks")
	local code = require("@app/screens/settings/code")
	local project_id = project.repository or project.id
	return ui.row {
		id = "project-settings",
		w_full = true,
		h_full = true,
		min_h = 0,
		ds.Settings.Nav {
			value = page,
			w = 155,
			items = items,
		},
		ui.presence(function(): string return page:get() end, function(id: string): Node
			local content: Node? = nil
			for _, tool in PROJECT_TOOLS do
				if id == tool.key then
					content = tool.view(true, project.id)
					break
				end
			end
			return ui.scroll {
				id = "project-settings-scroll",
				w_full = true, h_full = true, min_h = 0,
				ui.column {
					w_full = true, items = "center", px = "$space.3", py = "$space.3",
					content or (if id == "general" then project_settings_view(project)
					elseif id == "sharing" then require("@app/screens/settings/project_sharing").view(project.id)
					elseif id == "tasks" then task_settings.view(project_id, project.name, project.id)
					elseif id == "context" then require("@app/screens/settings/project_context").view(project_id)
					elseif id == "archived" then project_tools.archived_view(project.id)
					elseif id == "usage" then require("@app/screens/settings/project_usage").view(project.id)
					else ds.Settings.Page {
						title = "Git",
						description = ui.t("shell.workspace.project_git_description"),
						ds.Settings.Section {
							title = "Repositories",
							ds.Settings.Group {
								ds.Settings.Row {
									label = project.github or project.repository or project.path,
									description = if project.git or project.github then "Connected repository" else "Project folder",
									stacked = true,
								},
							},
						},
						code.delivery(project_id),
						ds.Settings.Section {
							title = "Pull requests",
							project_tools.project_pull_requests_view(true),
						},
					}),
				},
			}
		end, { grow = 1, min_w = 0, h_full = true }),
	}
end

local PROJECT_VIEWS: { [string]: () -> Node } = {
	blank = function(): Node return ui.div {} end,
	overview = overview_view,
	git = git_view,
	tasks = project_tools.tasks_view,
	model_settings = project_tools.model_settings_view,
	pull_requests = project_tools.project_pull_requests_view,
	settings = project_settings,
	scheduled = scheduled.sidebar_view,
	active_tasks = function(): Node return ui.div {} end,
	global_pull_requests = global_pull_requests_sidebar_view,
}
for _, tool in PROJECT_TOOLS do
	PROJECT_VIEWS[tool.key] = function(): Node
		return tool.view(nil, nil)
	end
end

local function zeron_project_actions(id: string, device: string?, name: string, toolbar: boolean?, expand: (() -> ())?): Node?
	if id == NO_PROJECT then
		return nil
	end
	local prefix = if toolbar then "workspace-tool" elseif device then `zeron-project-{id}-{device}` else `zeron-project-{id}`
	local function project_target(): string?
		local project = project_of(if device then id else checkout_here(id))
		if not project then
			return nil
		end
		local target = if device then device_named(device, id) else nil
		if target then
			for _, checkout in checkouts_of(project, sessions.projects:peek()) do
				if checkout.device == target then
					project = checkout
					break
				end
			end
		end
		return project.id
	end
	local function open_settings()
		local project = project_target()
		if project then
			view.project_popup:set({ project = project, tool = "settings" })
		end
	end
	local function open_board()
		local project = project_of(if device then id else checkout_here(id))
		if project then view.project:set(project.id) end
		tasks_store.active_project_id:set(if project then project.repository or project.id else id)
		tasks_store.selected_task_id:set(nil)
		view.project_popup:set(nil)
		view.open_workspace("tasks")
	end

	return ui.row {
		id = if toolbar then "project-tools-rail" else nil,
		role = if toolbar then "toolbar" else nil,
		items = "center",
		shrink = 0,
		ds.IconButton {
			id = `{prefix}-new-chat`,
			icon = "pen-new-square",
			label = if device then ui.t("ds.sidebar.new_chat_in_on", { name = name, device = device })
				else ui.t("ds.sidebar.new_chat_in", { name = name }),
			size = "sm",
			tone = "quiet",
			on_click = function()
				local destination = view.destination:peek()
				if destination == "tasks" or destination == "project_item" then
					view.destination:set("home")
				end
				route.new_chat(if device then id else checkout_here(id), if device then device_named(device, id) else nil)
			end,
		},
		ds.IconButton {
			id = `{prefix}-tasks`,
			icon = "checklist",
			label = "Task board",
			size = "sm",
			tone = "quiet",
			on_click = open_board,
		},
		ds.IconButton {
			id = `{prefix}-settings`,
			icon = "settings",
			label = ui.t("shell.workspace.project_settings"),
			size = "sm",
			tone = "quiet",
			on_click = open_settings,
		},
		project_tool_picker(`{prefix}-switch`, id, expand),
	}
end

local function workspace_toolbar(id: string): Node
	local project = project_of(id)
	return if project then zeron_project_actions(project.id, nil, project.name, true) :: Node else ui.div {}
end

local function project_threads(project: string, id: string): Node
	local chats = ui.computed(function(): { sessions.Chat }
		local out: { sessions.Chat } = {}
		for _, chat in sessions.now:get().chats do
			if chat.project == project then
				table.insert(out, chat)
			end
		end
		table.sort(out, function(a: sessions.Chat, b: sessions.Chat): boolean
			return a.updated > b.updated
		end)
		return out
	end)
	return project_section(`{id}-threads`, "shell.workspace.threads", {
		ds.IconButton {
			icon = "plus",
			label = ui.t("shell.workspace.new_thread"),
			size = "sm",
			on_click = function()
				view.project_popup:set(nil)
				view.destination:set("home")
				route.new_chat(project)
			end,
		},
	}, ui.scroll {
		w_full = true,
		grow = 1,
		min_h = 0,
		ui.show(function(): boolean
			return #chats:get() == 0
		end, ds.EmptyState { icon = "chat-round-line", size = "sm", title = ui.t("shell.workspace.no_chats") }),
		ui.each(chats, function(_chat: sessions.Chat, _i: number, row: State<sessions.Chat>): Node
			return project_nav_row(`{id}-thread-{row:peek().id}`, "chat-round-line", function(): string
				return title_of(row:get())
			end, function()
				view.project_popup:set(nil)
				view.destination:set("home")
				route.open_session(row:peek().id)
			end)
		end, { key = function(chat: sessions.Chat): string return chat.id end, w_full = true }),
	})
end

local function project_tool_section(group: string): Node
	return ui.column {
		id = `project-tools-sidebar-{group}`,
		w_full = true, shrink = 0, pl = "$space.4", pr = "$space.2",
		ui.presence(function(): string?
			return view.project_sidebar_tool:get()[group]
		end, function(selected: string): Node
			for _, tool in PROJECT_TOOLS do
				if tool.key == selected then return tool.view(false, checkout_here(group) or group) end
			end
			return ui.div {}
		end, { w_full = true, shrink = 0 }),
	}
end

PROJECT_VIEWS["project-tools"] = function(): Node
	return ui.scroll {
		w_full = true, grow = 1, min_h = 0,
		ui.presence(view.project, project_tool_section, { w_full = true }),
	}
end

function M.ProjectItemWorkspace(): Node
	return ui.presence(function(): string?
		local item = view.project_item:get()
		return if item then `{item.project}/{item.tool}/{item.id}` else nil
	end, function(): Node
		local item = view.project_item:peek()
		if not item then return ui.div {} end
		local content = if item.tool == "bots"
			then bots.detail(item.project, item.id, workspace_chat_row, function(id: string)
				view.destination:set("home")
				route.open_session(id)
			end)
			else project_tools.item_detail(item)
		return ui.column {
			id = "project-item-workspace",
			w_full = true, h_full = true, min_w = 0, min_h = 0,
			bg = "$zeron.inset.bg", border = 1, border_color = "$zeron.inset.edge",
			rounded = "$zeron.inset.radius", overflow = "hidden",
			ui.row {
				w_full = true, shrink = 0, px = "$space.4", py = "$space.2", items = "center", justify = "between",
				FadeText {
					function(): string
						local p = project_of(item.project)
						return if p then p.name else ""
					end,
					grow = 1, min_w = 0, weight = "$font.weight.semibold",
				},
				ds.IconButton {
					id = "project-item-close", icon = "close", label = ui.t("common.close"), size = "sm", tone = "quiet",
					on_click = function() view.destination:set("home") end,
				},
			},
			ui.div { w_full = true, h = 1, shrink = 0, bg = "$border.subtle" },
			ui.scroll {
				w_full = true, grow = 1, min_h = 0,
				ui.column { w_full = true, p = "$space.4", content },
			},
		}
	end, { w_full = true, h_full = true, min_w = 0, min_h = 0 })
end

local function project_tool_popup(): Node
	return ui.presence(function(): string
		local popup = view.project_popup:get()
		return if popup then `{popup.project}/{popup.tool}` else ""
	end, function(key: string): Node
		local popup = view.project_popup:peek()
		if key == "" or not popup then
			return ui.div {}
		end
		local project, tool = popup.project, popup.tool
		local open = ui.use_state(true)
		local start_path = route.path:peek()
		ui.effect(function()
			local current = view.project_popup:peek()
			if current and current.project == project and current.tool == tool and (
				not open:get() or route.path:get() ~= start_path or project_of(project) == nil
			) then
				view.project_popup:set(nil)
			end
		end)
		local make = PROJECT_VIEWS[tool]
		return ds.Dialog {
			open = open,
			title = function(): string
				local p = project_of(project)
				return if p then p.name else ""
			end,
			size = "lg",
			width = if tool == "settings" then 970 else nil,
			close_in_header = true,
			build = function(): Node
				return ui.column {
					id = "zeron-project-tool-popup",
					w_full = true,
					h = if tool == "settings" then 560 else 360,
					if tool == "threads" then project_threads(project, "project-popup") elseif make then make() else nil,
				}
			end,
		}
	end)
end

local children_expanded = ui.state("shell_sidebar_delegated_expanded", {} :: { [string]: boolean })

local function delegated_chats(id: string): { ds.SidebarChildSession }
	local children: { ds.SidebarChildSession } = {}
	for _, child in sessions.children(id) do
		if child.child_kind ~= nil then
			table.insert(children, {
				id = child.id,
				title = child.title,
				status = (ASKED[asks:get()[child.id] or ""] or child.status) :: any,
				time = child.updated,
				harness = child.harness,
				agent = child.agent :: any,
				agent_icon = child.agent_icon,
				model = child.model,
			})
		end
	end
	return children
end

local function open_delegated_chat(root: string, child: ds.SidebarChildSession)
	local lanes = boundary.load("@app/screens/chat/lanes")
	if lanes then
		view.destination:set("home")
		route.open_session(root)
		lanes.open(root, { kind = "side_chat", id = child.id, title = child.title })
	end
end

local devices_open = ui.state("shell_sidebar_devices_open", false)
local add_remote_open = ui.state("shell_sidebar_add_remote_open", false)

local function devices_control(): Node
	local trigger = ds.IconButton {
		id = "sidebar-devices",
		label = ui.t("settings.devices.title"),
		tooltip_side = "top",
		w = 30,
		h = 30,
		tone = "quiet",
		lit = devices_open,
		expanded = function(): boolean return devices_open:get() end,
		on_click = function() devices_open:set(not devices_open:peek()) end,
		ds.Icon { name = "laptop", size = 16 },
	}
	return ui.popover(Menu.panel {
		open = devices_open,
		anchor = trigger,
		placement = { side = "top", align = "end", offset = 6 },
		w = 228,
		label = locale.s("settings.devices.title"),
		build = function(): Node
			local rows = {}
			local selected = where.remembered:get().device or sessions.here:get()
			for _, d in sessions.computers(sessions.devices:get()) do
				local online = d.here or (if d.seen then ui.now() / 1000 - d.seen <= 70 else d.online == true)
				table.insert(rows, Menu.Row {
					id = `sidebar-device-{d.id}`,
					icon = "laptop",
					label = d.name,
					description = if d.here then ui.t("settings.devices.this_device") elseif not online then ui.t("settings.devices.offline") else nil,
					checked = function(): boolean return selected == d.id end,
					disabled = not online,
					on_click = function()
						devices_open:set(false)
						route.new_chat(route.current:peek().project, d.id)
					end,
				})
			end
			local cloud_available = false
			if cloud.on() then
				for _, p in sessions.projects:get() do
					if cloud.reaches(p.github) or (p.device and string.sub(p.device, 1, 6) == "cloud-" and p.github) then
						cloud_available = true
						break
					end
				end
			end
			if cloud_available then
				table.insert(rows, Menu.Row {
					id = "sidebar-device-cloud",
					icon = "cloud",
					label = "Cloud",
					on_click = function()
						devices_open:set(false)
						route.new_chat(route.current:peek().project, "cloud")
					end,
				})
			end
			return ui.column {
				w_full = true,
				Menu.Group { table.unpack(rows) },
				Menu.Rule {},
				Menu.Group {
					Menu.Row {
						id = "sidebar-add-remote-device",
						icon = "plus",
						label = "Add a remote machine",
						role = "button",
						on_click = function()
							devices_open:set(false)
							add_remote_open:set(true)
						end,
					},
				},
			}
		end,
	})
end

local function sidebar_body(props: Props, card: boolean, workspace: boolean): Node
	-- Made again on a reload: no row is rested on yet.
	if not props.island then
		M.card:set(nil)
	end
	local details: any = shared.details
	if workspace then
		details = table.clone(shared.details)
		details.project_filter = nil
	end
	local function toolbar_shown(): boolean
		local dest = view.destination:get()
		return dest ~= "pull_requests"
			and view.workspace_sections.projects:get()
			and not view.zeron_projects:get()
			and workspace_project() ~= nil
	end
	return ds.Sidebar {
		compact = shared.compact,
		organize = shared.organize :: any,
		organize_order = shared.organize_order,
		sort = shared.sort :: any,
		details = details,
		places = shared.places :: any,
		width = shared.width,
		default_width = fit.SIDEBAR_DEFAULT,
		shown = if card then view.sidebar_shown else nil,
		before = if card then 5 else nil,
		-- (Its edge double-clicked: the chat and the panel split again, as
		-- Zeron's `reset_panel_widths`.)
		on_reset = function()
			view.seam_reset:set(view.seam_reset:peek() + 1)
		end,
		collapsed = props.collapsed,
		limit = props.limit,
		direct = props.direct,
		loading = function(): boolean
			return sessions.state:get() ~= "ready"
		end,
		island = props.island,
		selected = shared.selected,
		projects = projects,
		here = function(): string?
			local _, here = devices()
			return here
		end :: any,
		user = user,
		top = props.top,
		card = card,
		workspace = if workspace
			then {
				header = workspace_header(),
				navigation = workspace_navigation(),
				toolbar = ui.presence(function(): string?
					return if toolbar_shown() then view.project:get() else nil
				end, workspace_toolbar, {
					w_full = true,
					shrink = 0,
					hidden = function(): boolean return not toolbar_shown() end,
				}),
				list_header = workspace_threads_header,
				view = workspace_view,
				list = "threads",
				project_list = "project-list",
				views = PROJECT_VIEWS,
				hide_account = false,
			}
			else nil,
		foot_actions = if workspace and not props.island then ui.row {
			gap = "$zeron.list.gap",
			items = "center",
			devices_control(),
			usage_popover.Control(30, 16, "top"),
			add_remote_device.Dialog(add_remote_open),
		} else nil,
		foot_actions_width = if workspace and not props.island then 60 + ((ui.theme.get("zeron.list.gap") :: number?) or 2) else nil,
		-- (A device's "+", inside a project's group: on that device too.)
		on_new = function(project: string?, device: string?)
			if view.destination:peek() ~= "home" then
				view.destination:set("home")
			end
			route.new_chat(if device then project else checkout_here(project), if device then device_named(device, project) else nil)
		end,
		on_archive = M.archive,
		archived = shelf,
		known = function(): { ds.SidebarProject }
			return groups:get().list
		end :: any,
		activity = activity.on,
		on_activity_settings = function()
			route.settings("activity")
		end,
		on_unarchive = function(id: string)
			sessions.unarchive(id)
		end,
		pages = if workspace then nil else ui.shared("plugins.pages", {} :: { any }),
		on_page = function(page: any)
			route.plugin_page(page.plugin, page.id)
		end,
		on_search = function()
			view.palette:set(true)
		end,
		on_user = M.account.on_user,
		user_open = M.account.user_open,
		on_settings = M.account.on_settings,
		settings_open = M.account.settings_open,
		menu = menu,
		marked = if props.island then nil else shared.marked,
		menu_many = menu_of,
		project_menu = project_menu,
	project_actions = if workspace then function(id: string, device: string?, name: string, expand: () -> ()): Node?
		return zeron_project_actions(id, device, name, false, expand)
	end else nil,
		project_tools = if workspace then { shown = project_tools_shown, content = project_tool_section } else nil,
		session_children = if workspace then delegated_chats else nil,
		children_expanded = children_expanded,
		on_child = open_delegated_chat,
		narrowed = function(): boolean
			return narrow:get() ~= nil
		end,
		notice = if props.island
			then nil
			else ui.column {
				w_full = true,
				gap = "$zeron.list.gap",
				project_filter(),
				filter_notice(),
			},
		tip = if props.island then nil else foot_notes(),
		-- (The rail has no list to scroll, and its own folds.)
		offset = if props.island then nil else shared.offset,
		folded = if props.island then nil else shared.folded,
		expanded = if props.island then nil else shared.expanded,
		order =if props.island then nil else M.order,
		jump_hints = if props.island
			then nil
			else function(): boolean
				return M.jump_hints:get()
			end,
		renaming_session = if props.island then nil else renaming_row,
		on_card = if props.island
			then nil
			else function(c: Card?)
				M.card:set(c)
			end,
		on_rename = function(id: string, title: string)
			ChatActions.rename(id, title)
		end,
	}
end

M.Sidebar = ui.component(function(props: Props): Node
	if props.island then
		return sidebar_body(props, false, false)
	end
	local card = props.card ~= false
	local holder: { [any]: any } = {
		id = "shell-sidebar",
		hook = "shell.sidebar",
		h_full = true,
		shrink = 0,
		relative = true,
		-- (The window's gap before its card: there as long as the card is,
		-- going only with its last 5 points, so the card's left edge stands
		-- still as it folds and comes back. It once closed on the sidebar's
		-- clock, the whole card sliding 5 points.)
		pl = if card
			then function(): number
				local shown = view.sidebar_shown:get()
				return ui.raw(math.min(5, shown), "the window's gap before its card")
			end
			else nil,
	}
	if card then
		-- (That gap's top moves the window, as the bar beside it does.)
		table.insert(holder, ui.div { absolute = true, left = 0, top = 0, w = ui.raw(5, "the window's gap"), h = ui.raw(42, "the top bar"), window_drag = true })
	end
	table.insert(holder, sidebar_body(props, card, props.workspace == true))
	table.insert(holder, rename_dialog())
	table.insert(holder, delete_dialog())
	table.insert(holder, sleep_dialog())
	table.insert(holder, project_tool_popup())
	table.insert(holder, project_dialogs())
	table.insert(holder, project_tools.dialogs())
	table.insert(holder, scheduled.dialogs())
	table.insert(holder, bots.dialog())
	return ui.div(holder)
end)

-- A project's name and icon edited (Edit project…), from its header's menu
-- or Settings → Projects: the window's one editor, `start` and `also` as its
-- `open`'s.
function M.edit_project(id: string, start: { [string]: any }?, also: { string }?)
	project_editor().open(id, start, also)
	project_editor_used:set(true)
end

-- `Sidebar { … }` builds it; `sidebar.pin(id)`, `sidebar.archive(id)` and
-- `sidebar.rename(id)` act on a session as its menu does.
function M.rename(id: string)
	-- In its row, where the list shows it (as Zeron's); else (folded away,
	-- filtered out) the dialog.
	if table.find(M.order:peek(), id) then
		renaming_row:set(id)
		return
	end
	local c = chat(id)
	if c then
		new_title:set(c.title)
		renaming:set(id)
		rename_open:set(true)
	end
end
-- Its width, kept: the settings window's list shares it (screens/shell/
-- settings), so the two sidebars are one width, dragged in either.
M.width = shared.width

return setmetatable(M, {
	__call = function(_, props: Props): Node
		return M.Sidebar(props)
	end,
})
