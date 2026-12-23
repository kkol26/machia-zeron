local ds = require("@ds")
local locale = require("@ds/locale")
local toast = require("@ds/toast")
local sessions = require("@account/sessions")
local auth = require("@account/auth")
local tool_settings = require("@app/screens/settings/project_tool_page")

type Bot = { id: string, name: string, harness: string, archived: boolean, project: string? }
type BotChat = { id: string, name: string, harness: string, cwd: string, project: string? }
type BotEditor = { name: string, harness: string, role: string, memory: string, workflow: string, project: string? }
local M = {}
local agents = {
	{ value = "codex", label = "Codex" },
	{ value = "claude-code", label = "Claude Code" },
}

local function label(key: string): string | Message
	return locale.t("shell.bots." .. key)
end

local revision = ui.shared("bots.revision", -1)
local projects_supported = ui.shared("bots.projects_supported", false)
local rows = ui.state("shell_bot_profiles", {} :: { Bot })
local load_error = ui.state("shell_bot_load_error", false)
local host_missing = ui.state("shell_bot_host_missing", false)
local expanded = ui.state("shell_bot_expanded", nil :: string?)
local show_archived = ui.state("shell_bots_show_archived", false)
local opening = ui.state("shell_bot_opening", false)
local editing = ui.state("shell_bot_editing", false)
local edit_id = ui.state("shell_bot_edit_id", nil :: string?)
local edit_project = ui.state("shell_bot_edit_project", nil :: string?)
local name = ui.state("shell_bot_name", "")
local harness = ui.state("shell_bot_harness", "codex")
local role = ui.state("shell_bot_role", "")
local memory = ui.state("shell_bot_memory", "")
local original_memory = ui.state("shell_bot_original_memory", "")
local workflow = ui.state("shell_bot_workflow", "")
local saving = ui.state("shell_bot_saving", false)
local error_text = ui.state("shell_bot_error", "")

local function error_message(err: any): string?
	if type(err) == "string" then return err end
	if type(err) == "table" and type(err.message) == "string" then return err.message end
	return nil
end

local function fail(err: any)
	toast.show { tone = "danger", title = label("failed"), body = error_message(err) }
end

local function account_key(account: auth.Account): string
	return (if account.user then account.user.id else "") .. "/" .. (account.organization_id or "")
end

local requested = 0
local last_device: string? = nil
local last_account: string? = nil
ui.effect(function()
	local device = sessions.here:get()
	local ready = sessions.state:get() == "ready"
	local account = account_key(auth.account:get())
	revision:get()
	requested += 1
	local generation = requested
	if not ready or last_device ~= device or last_account ~= account then
		rows:set({})
		load_error:set(false)
		editing:set(false)
		expanded:set(nil)
	end
	last_device = device
	last_account = account
	if ready and device then
		-- Hot reload can load these scripts into an executable built before
		-- Bots existed. A missing action throws before it returns a promise.
		local registered, list = pcall(function()
			return ui.call("bots.list", {})
		end)
		host_missing:set(not registered)
		if not registered then
			rows:set({})
			return
		end
		list:after(function(result: any)
			if generation == requested then
				rows:set(result)
				load_error:set(false)
			end
		end, function()
			if generation == requested then
				load_error:set(true)
			end
		end)
	end
end)

function M.host_missing(): boolean
	return host_missing:get()
end

function M.projects_supported(): boolean
	return projects_supported:get() and not host_missing:get()
end

local function local_project(id: string?, projects: { sessions.Project }, device: string?): sessions.Project?
	for _, project in projects do
		if project.id == id and project.device == device then return project end
	end
	return nil
end

function M.choices(): { { value: string, label: string } }
	local choices = {}
	local projects, device = sessions.projects:get(), sessions.here:get()
	for _, bot in rows:get() do
		local project = if bot.project then local_project(bot.project, projects, device) else nil
		if not bot.archived and (not bot.project or project) then
			table.insert(choices, { value = bot.id, label = if project then project.name .. " / " .. bot.name else bot.name })
		end
	end
	return choices
end

function M.available(id: string): boolean
	for _, bot in rows:peek() do
		if bot.id == id then
			return not bot.archived and (not bot.project or local_project(bot.project, sessions.projects:peek(), sessions.here:peek()) ~= nil)
		end
	end
	return false
end

function M.name(id: string): string?
	local projects, device = sessions.projects:get(), sessions.here:get()
	for _, bot in rows:get() do
		if bot.id == id and not bot.archived then
			if not bot.project then return bot.name end
			local project = local_project(bot.project, projects, device)
			return if project then project.name .. " / " .. bot.name else nil
		end
	end
	return nil
end

function M.owns_chat(chat_id: string): boolean
	local id = string.match(chat_id, "^bot%-(%x+)%-[a-f0-9]+$")
	if not id or #id ~= 32 then return false end
	for _, bot in rows:get() do
		if bot.id == id then return true end
	end
	return false
end

local function editor(id: string?, details: BotEditor)
	edit_id:set(id)
	edit_project:set(details.project)
	name:set(details.name)
	harness:set(details.harness)
	role:set(details.role)
	memory:set(details.memory)
	original_memory:set(details.memory)
	workflow:set(details.workflow)
	error_text:set("")
	editing:set(true)
end

function M.add(project: string?)
	if host_missing:peek() then return end
	if project and (not projects_supported:peek() or not local_project(project, sessions.projects:peek(), sessions.here:peek())) then return end
	editor(nil, { name = "", harness = "codex", role = "", memory = "", workflow = "", project = project })
end

local function edit(id: string)
	local device = sessions.here:peek()
	ui.call("bots.read", { id = id }):after(function(details: any)
		if device == sessions.here:peek() then
			editor(id, details)
		end
	end, fail)
end

local function save()
	saving:set(true)
	error_text:set("")
	ui.call("bots.save", {
		id = edit_id:peek(),
		project = edit_project:peek(),
		name = name:peek(),
		harness = harness:peek(),
		role = role:peek(),
		memory = memory:peek(),
		original_memory = original_memory:peek(),
		workflow = workflow:peek(),
	}):after(function(id: any)
		saving:set(false)
		editing:set(false)
		expanded:set(id)
	end, function(err: any)
		saving:set(false)
		error_text:set(error_message(err) or locale.s("shell.bots.failed"))
	end)
end

function M.create_chat(id: string, title: string?): BotChat
	-- Runs inside ui.task so the regular session's creation can be awaited.
	local device = sessions.here:peek()
	local account = account_key(auth.account:peek())
	local project_id: string? = nil
	for _, bot in rows:peek() do
		if bot.id == id then
			project_id = bot.project
			break
		end
	end
	local project = if project_id then local_project(project_id, sessions.projects:peek(), device) else nil
	if project_id and not project then error(locale.s("shell.bots.project_local_only")) end
	local prepared = ui.call("bots.prepare_chat", {
		id = id,
		project = project_id,
		project_path = if project then project.path else nil,
	}):await() :: BotChat
	if not device or sessions.here:peek() ~= device or account_key(auth.account:peek()) ~= account then
		error(locale.s("shell.bots.workspace_changed"))
	end
	sessions.create({
		id = prepared.id,
		title = title or prepared.name,
		device = device,
		project = prepared.project,
		no_project = prepared.project == nil,
		cwd = prepared.cwd,
		config = { harness = prepared.harness, access = "supervised" },
	}):await()
	return prepared
end

local function start(id: string, open_session: (string) -> ())
	if opening:peek() then
		return
	end
	opening:set(true)
	ui.task(function()
		local ok, chat = pcall(M.create_chat, id, nil)
		opening:set(false)
		if ok then
			open_session(chat.id)
		else
			fail(chat)
		end
	end)
end

local function chip(text: string, icon: any, click: () -> (), id: string?): Node
	return ds.IconButton { id = id, icon = icon, label = label(text), tone = "quiet", size = "sm", on_click = click }
end

local function chats(id: string): { sessions.Chat }
	local prefix = "bot-" .. id .. "-"
	local result = {}
	for _, chat in sessions.now:get().chats do
		if string.sub(chat.id, 1, #prefix) == prefix then
			table.insert(result, chat)
		end
	end
	table.sort(result, function(a: sessions.Chat, b: sessions.Chat): boolean
		return a.updated > b.updated or (a.updated == b.updated and a.id < b.id)
	end)
	return result
end

local function bot_details(id: string, archived: () -> boolean, chat_row: (() -> sessions.Chat) -> Node): Node
	return ui.column {
		w_full = true,
		ui.each(ui.computed(function(): { sessions.Chat } return chats(id) end), function(_chat: sessions.Chat, _index: number, current: State<sessions.Chat>): Node
			return chat_row(function(): sessions.Chat return current:get() end)
		end, { key = function(chat: sessions.Chat): string return chat.id end, w_full = true }),
		ui.row {
			gap = "$space.2",
			chip("open_folder", "folder", function()
				ui.call("bots.open_folder", { id = id }):after(function() end, fail)
			end),
			ui.presence(archived, function(is_archived: boolean): Node
				return chip(if is_archived then "restore" else "archive", if is_archived then "archive-up-minimalistic" else "archive-minimalistic",
					function()
						ui.call("bots.archive", { id = id, archived = not is_archived }):after(function() end, fail)
					end)
			end),
		},
	}
end

local function row_details(id: string, signal: State<Bot>, chat_row: (() -> sessions.Chat) -> Node): Node
	return ui.presence(function() return expanded:get() == id end, function(open): Node
		if not open then return ui.div {} end
		return ui.column {
			w_full = true, pl = "$space.4",
			bot_details(id, function() return signal:get().archived end, chat_row),
		}
	end, { w_full = true })
end

local function row(bot: Bot, signal: State<Bot>, chat_row: (() -> sessions.Chat) -> Node, open_session: (string) -> (), select_bot: ((string) -> ())?): Node
	local id = bot.id
	local function is_open(): boolean return expanded:get() == id end
	return ui.column {
		id = "workspace-bot-" .. id,
		w_full = true,
		ui.row {
			w_full = true,
			min_w = 0,
			items = "center",
			ui.button {
				grow = 1,
				min_w = 0,
				h = 34,
				px = "$space.2",
				items = "center",
				gap = "$space.2",
				rounded = "$radius.md",
				label = function(): string return signal:get().name end,
				hover = { bg = "$hover" },
				on_click = function()
					if select_bot then select_bot(id) else expanded:set(if is_open() then nil else id) end
				end,
				ds.Icon { name = "bot", size = 16 },
				ui.text {
					function(): string return signal:get().name end,
					grow = 1,
					min_w = 0,
					truncate = true,
					text_size = "$font.size.sm",
				},
			},
			chip("edit", "settings", function() edit(id) end, "workspace-bot-edit-" .. id),
			ui.show(function(): boolean return not signal:get().archived end,
				chip("new_chat", "pen-new-square", function() start(id, open_session) end, "workspace-bot-chat-" .. id)),
		},
		if not select_bot then row_details(id, signal, chat_row) else nil,
	}
end

local function settings_row(bot: Bot, signal: State<Bot>, chat_row: (() -> sessions.Chat) -> Node, open_session: (string) -> ()): Node
	local id = bot.id
	return ui.column {
		id = "workspace-bot-" .. id,
		w_full = true,
		ds.Settings.Row {
			icon = "bot",
			label = function() return signal:get().name end,
			description = function()
				local agent = signal:get().harness
				for _, option in agents do
					if option.value == agent then return option.label end
				end
				return agent
			end,
			control = ui.row {
				gap = "$space.1", items = "center",
				chip("chats", "chat-round-line", function()
					expanded:set(if expanded:peek() == id then nil else id)
				end),
				ui.show(function() return not signal:get().archived end,
					chip("new_chat", "pen-new-square", function() start(id, open_session) end, "workspace-bot-chat-" .. id)),
				ds.Button {
					id = "workspace-bot-edit-" .. id, size = "sm", tone = "secondary",
					on_click = function() edit(id) end,
					ui.text { ui.t("common.edit") },
				},
			},
		},
		row_details(id, signal, chat_row),
	}
end

function M.body(open: State<boolean>?, chat_row: (() -> sessions.Chat) -> Node, open_session: (string) -> (), project: string?, query: State<string>?, select_bot: ((string) -> ())?): Node
	local displayed = ui.computed(function(): { Bot }
		local search = tool_settings.query(query)
		local result = {}
		for _, bot in rows:get() do
			if bot.project == project and (show_archived:get() or not bot.archived)
				and tool_settings.matches(bot.name, search) then
				table.insert(result, bot)
			end
		end
		return result
	end)
	local function render_row(bot: Bot, _index: number, signal: State<Bot>): Node
		return if open then row(bot, signal, chat_row, open_session, select_bot) else settings_row(bot, signal, chat_row, open_session)
	end
	local options = { key = function(bot: Bot): string return bot.id end, w_full = true }
	local function empty_message(): string
		if load_error:get() then return locale.s("shell.bots.load_failed") end
		if tool_settings.query(query) ~= "" then return locale.s("shell.workspace.tool_search_empty") end
		return locale.s(if project then "shell.bots.no_project_bots" else "shell.workspace.no_bots")
	end
	local content = ui.column {
		id = if project then "workspace-project-bots-content" else "workspace-bots-content",
		w_full = true,
		gap = "$space.1",
		ui.show(function(): boolean return #displayed:get() == 0 end,
			if open then ui.text {
				empty_message, px = "$space.2", text_size = "$font.size.xs", color = "$text.tertiary", wrap = true,
			} else ds.EmptyState { icon = "bot", size = "sm", title = empty_message }),
		ui.show(function(): boolean return host_missing:get() or (project ~= nil and not projects_supported:get()) end, ui.text {
			label("host_missing"),
			px = "$space.2",
			text_size = "$font.size.xs",
			color = "$text.tertiary",
			wrap = true,
		}),
		if open then ui.each(displayed, render_row, options) else ds.Settings.Each(displayed, render_row, options),
		ui.show(function(): boolean
			for _, bot in rows:get() do
				if bot.project == project and bot.archived then return true end
			end
			return false
		end, ds.Button {
			tone = "ghost",
			size = "xs",
			on_click = function() show_archived:set(not show_archived:peek()) end,
			ui.text { function(): string
				return locale.s(if show_archived:get() then "shell.bots.hide_archived" else "shell.bots.show_archived")
			end },
		}),
	}
	return if open then ui.show(open, content) else content
end

function M.detail(project: string, id: string, chat_row: (() -> sessions.Chat) -> Node, open_session: (string) -> ()): Node
	local bot = ui.computed(function(): Bot?
		for _, entry in rows:get() do
			if entry.id == id and entry.project == project then return entry end
		end
		return nil
	end)
	local function present(): boolean return bot:get() ~= nil end
	local function archived(): boolean
		local current = bot:get()
		return current == nil or current.archived
	end
	return ui.column {
		id = "project-bot-detail", w_full = true, items = "center",
		ui.show(function() return not present() end, ds.EmptyState {
			icon = "bot", title = ui.t("shell.workspace.project_item_missing"),
		}),
		ui.show(present, ds.Settings.Page {
			title = function(): string
				local current = bot:get()
				return if current then current.name else ""
			end,
			ui.row {
				gap = "$space.2",
				ui.show(function() return not archived() end, ds.Button {
					id = "project-bot-detail-new-chat", size = "sm",
					on_click = function() start(id, open_session) end,
					ui.text { label("new_chat") },
				}),
				ds.Button {
					id = "project-bot-detail-edit", size = "sm", tone = "secondary", on_click = function() edit(id) end,
					ui.text { ui.t("common.edit") },
				},
			},
			bot_details(id, archived, chat_row),
		}),
	}
end

function M.dialog(): Node
	return ds.Dialog {
		open = editing,
		title = function(): string
			if edit_id:get() then return locale.s("shell.bots.edit") end
			local project = local_project(edit_project:get(), sessions.projects:get(), sessions.here:get())
			return if project then locale.s("shell.bots.add_to_project", { project = project.name }) else locale.s("shell.workspace.add_bot")
		end,
		size = "lg",
		hold = function(): boolean return saving:get() end,
		confirm = {
			label = locale.t("common.save"),
			on_click = save,
			keep_open = true,
			busy = function(): boolean return saving:get() end,
			disabled = function(): boolean return string.match(name:get(), "%S") == nil end,
		},
		build = function(): Node
			return ui.column {
				gap = "$space.3",
				w_full = true,
				ds.TextField { value = name, label = label("name"), w_full = true, autofocus = true },
				ds.Select {
					label = label("agent"),
					value = harness,
					options = agents,
				},
				ds.TextArea { value = role, label = label("role"), rows = 2, max_rows = 6, w_full = true },
				ds.TextArea { value = memory, label = label("memory"), rows = 2, max_rows = 6, w_full = true },
				ds.TextArea { value = workflow, label = label("workflow"), rows = 2, max_rows = 6, w_full = true },
				ui.show(function(): boolean return error_text:get() ~= "" end, ui.text {
					function(): string return error_text:get() end,
					wrap = true,
					color = "$text.secondary",
				}),
			}
		end,
	}
end

return M
