--!strict
-- Home dashboard: a two-column view of actionable items (chats waiting on
-- approval/input/review, unresolved task conflicts, and tasks in Needs You)
-- paired with rich preview cards and one-click actions.

local ds = require("@ds")
local locale = require("@ds/locale")
local auth = require("@account/auth")
local sessions = require("@account/sessions")
local tasks_store = require("@account/tasks")
local route = require("@app/screens/shell/route")
local view = require("@app/screens/shell/view")
local activity = require("@app/screens/shell/activity")
local profile_store = require("@app/screens/settings/store")
local FadeText = require("@ds/fade_text")

local M = {}

export type ActionItem = {
	id: string,
	kind: "session" | "task" | "conflict",
	title: string,
	subtitle: string,
	body: string,
	status: string,
	action_label: string,
	priority: number,
	timestamp: number,
	session_id: string?,
	task_id: string?,
	project_id: string?,
}

local asks = ui.shared("chat.asks", {} :: { [string]: string })
local ASKED: { [string]: string } = { approval = "approval", question = "input" }

local ACTIONABLE: { [string]: { priority: number, body_key: string, action_key: string } } = {
	approval = { priority = 1, body_key = "shell.workspace.dashboard_needs_approval", action_key = "shell.workspace.dashboard_review" },
	input = { priority = 2, body_key = "shell.workspace.dashboard_needs_input", action_key = "shell.workspace.dashboard_reply" },
	failed = { priority = 3, body_key = "shell.workspace.dashboard_failed", action_key = "shell.workspace.dashboard_review" },
	limited = { priority = 3, body_key = "shell.workspace.dashboard_limited", action_key = "shell.workspace.dashboard_review" },
	woke = { priority = 4, body_key = "shell.workspace.dashboard_woke", action_key = "shell.workspace.dashboard_open" },
	done = { priority = 5, body_key = "shell.workspace.dashboard_finished", action_key = "shell.workspace.dashboard_review" },
}

local dismissed = ui.state("shell_home_dismissed", {} :: { [string]: boolean })
local selected_id = ui.state("shell_home_selected", nil :: string?)

local function greeting_key(): string
	local hour = tonumber(os.date("%H")) or 12
	if hour < 12 then
		return "shell.workspace.dashboard_good_morning"
	elseif hour < 18 then
		return "shell.workspace.dashboard_good_afternoon"
	end
	return "shell.workspace.dashboard_good_evening"
end

local function user_first_name(): string
	local me = profile_store.me:get()
	if me then
		if me.first_name and me.first_name ~= "" then
			return me.first_name
		end
		if me.name and me.name ~= "" then
			return string.match(me.name, "^(%S+)") or me.name
		end
	end
	local u = auth.user:get()
	if u then
		if u.first_name and u.first_name ~= "" then
			return u.first_name
		end
		if u.email and u.email ~= "" then
			return string.match(u.email, "^([^@]+)") or ""
		end
	end
	return ""
end

local function effective_chat_status(c: sessions.Chat, asked: { [string]: string }): string?
	local ask = asked[c.id]
	if ask and ASKED[ask] then
		return ASKED[ask]
	end
	if c.woke and (c.status == nil or c.status == "done") then
		return "woke"
	end
	return c.status
end

M.items = ui.computed(function(): { ActionItem }
	local out: { ActionItem } = {}
	local hidden = dismissed:get()
	local now = sessions.now:get()
	local asked = asks:get()

	local project_names: { [string]: string } = {}
	for _, p in now.projects do
		project_names[p.id] = p.name
	end
	local device_names: { [string]: string } = {}
	for _, d in now.devices do
		device_names[d.id] = d.name
	end

	for _, c in now.chats do
		if (c :: any).child_kind ~= nil then
			continue
		end
		local item_id = `session-{c.id}`
		if hidden[item_id] then
			continue
		end
		local st = effective_chat_status(c, asked)
		local spec = if st then ACTIONABLE[st] else nil
		if spec then
			local proj = if c.project then project_names[c.project] else nil
			local sub = proj or (if c.device and device_names[c.device] then device_names[c.device] else locale.s("shell.workspace.chats"))
			local body = locale.s(spec.body_key)
			if st == "waiting" or (c.waiting and #c.waiting > 0) then
				body = activity.waiting_on(c, device_names)
			elseif c.branch and c.branch ~= "" then
				body = `{body} · {c.branch}`
			end
			table.insert(out, {
				id = item_id,
				kind = "session",
				title = if c.title ~= "" then c.title else locale.s("shell.sidebar.session.new_session"),
				subtitle = sub,
				body = body,
				status = st :: string,
				action_label = locale.s(spec.action_key),
				priority = spec.priority,
				timestamp = c.updated or c.created or 0,
				session_id = c.id,
				project_id = c.project,
			})
		end
	end

	local pool = tasks_store.pool:get()
	for _, cf in (pool.conflicts or {}) do
		local kind = if cf.status then cf.status.kind else "open"
		if kind == "resolved" then
			continue
		end
		local item_id = `conflict-{cf.id}`
		if hidden[item_id] then
			continue
		end
		local proj = if cf.projectId then (project_names[cf.projectId] or cf.projectId) else locale.s("shell.workspace.tasks")
		table.insert(out, {
			id = item_id,
			kind = "conflict",
			title = cf.summary,
			subtitle = proj,
			body = locale.s("shell.workspace.dashboard_conflict"),
			status = "conflict",
			action_label = locale.s("shell.workspace.dashboard_resolve"),
			priority = 1,
			timestamp = cf.createdAt or 0,
			project_id = cf.projectId,
			task_id = if cf.involvedTasks then cf.involvedTasks[1] else nil,
		})
	end

	for _, t in (pool.tasks or {}) do
		if tasks_store.kanban_layer_of(t) ~= "needs_you" then
			continue
		end
		local item_id = `task-{t.id}`
		if hidden[item_id] then
			continue
		end
		local proj = if t.projectId then (project_names[t.projectId] or t.projectId) else locale.s("shell.workspace.tasks")
		local body = if t.managerNote and t.managerNote ~= "" then t.managerNote elseif t.goal and t.goal ~= "" then t.goal else locale.s("shell.workspace.dashboard_task_needs_you")
		table.insert(out, {
			id = item_id,
			kind = "task",
			title = t.title,
			subtitle = proj,
			body = body,
			status = "task",
			action_label = locale.s("shell.workspace.dashboard_review"),
			priority = 2,
			timestamp = t.updatedAt or t.createdAt or 0,
			task_id = t.id,
			project_id = t.projectId,
		})
	end

	table.sort(out, function(a: ActionItem, b: ActionItem): boolean
		if a.priority ~= b.priority then
			return a.priority < b.priority
		end
		if a.timestamp ~= b.timestamp then
			return a.timestamp > b.timestamp
		end
		return a.id < b.id
	end)

	return out
end)

M.count = ui.computed(function(): number
	return #M.items:get()
end)

local function open_item(item: ActionItem)
	if item.kind == "session" and item.session_id then
		view.destination:set("home")
		route.open_session(item.session_id)
		return
	end
	tasks_store.focus_for_board(item.project_id or "", item.task_id)
	view.open_workspace("tasks")
end

local function dismiss_item(item: ActionItem)
	if item.kind == "session" and item.session_id and item.status == "done" then
		sessions.seen(item.session_id)
	end
	dismissed:set_key(item.id, true)
end

local function item_icon(status: string, size: number): Node
	if status == "conflict" then
		return ds.Icon { name = "danger-triangle", size = size, color = "$warning" }
	elseif status == "task" then
		return ds.Icon { name = "checklist", size = size, color = "$accent" }
	end
	return ds.StatusIcon { kind = status :: any, size = size }
end

local function list_row(row: State<ActionItem>): Node
	local function item(): ActionItem
		return row:get()
	end
	local function is_selected(): boolean
		local list = M.items:get()
		local cur = selected_id:get()
		if cur then
			return cur == item().id
		end
		return list[1] ~= nil and list[1].id == item().id
	end
	return ds.Surface {
		id = `home-item-{row:peek().id}`,
		role = "button",
		focusable = true,
		kind = "plain",
		interactive = true,
		depth = "flat",
		selected = is_selected,
		w_full = true,
		px = "$space.3",
		py = "$space.2",
		rounded = "$radius.lg",
		on_click = function()
			selected_id:set(item().id)
		end,
		ui.row {
			w_full = true,
			gap = "$space.3",
			items = "center",
			item_icon(row:peek().status, 16),
			FadeText {
				function(): string
					return item().title
				end,
				grow = 1,
				min_w = 0,
				text_size = "$font.size.md",
				line_height = "$font.line.md",
				weight = "$font.weight.medium",
				color = "$text.primary",
			},
		},
	}
end

local function detail_card(row: State<ActionItem>): Node
	local function item(): ActionItem
		return row:get()
	end
	local function is_selected(): boolean
		local list = M.items:get()
		local cur = selected_id:get()
		if cur then
			return cur == item().id
		end
		return list[1] ~= nil and list[1].id == item().id
	end
	return ui.column {
		id = `home-card-{row:peek().id}`,
		w_full = true,
		rounded = "$radius.xl",
		border = 1,
		border_color = function(): string
			return if is_selected() then "$border.strong" else "$border.subtle"
		end,
		bg = "$surface.base",
		overflow = "hidden",
		ui.row {
			w_full = true,
			px = "$space.4",
			py = "$space.3",
			gap = "$space.2",
			items = "center",
			bg = "$surface.raised",
			item_icon(row:peek().status, 16),
			ui.text {
				function(): string
					return item().title
				end,
				grow = 1,
				min_w = 0,
				text_size = "$font.size.md",
				line_height = "$font.line.md",
				weight = "$font.weight.semibold",
				color = "$text.primary",
				wrap = true,
			},
		},
		ui.column {
			w_full = true,
			p = "$space.4",
			gap = "$space.3",
			ui.row {
				w_full = true,
				items = "center",
				justify = "between",
				gap = "$space.2",
				ui.text {
					function(): string
						return item().subtitle
					end,
					text_size = "$font.size.sm",
					line_height = "$font.line.sm",
					color = "$text.secondary",
				},
				ds.Button {
					tone = "ghost",
					size = "xs",
					on_click = function()
						open_item(item())
					end,
					ui.text { locale.t("shell.workspace.dashboard_open") },
					ds.Icon { name = "arrow-up-right", size = 13 },
				},
			},
			ui.text {
				function(): string
					return item().body
				end,
				w_full = true,
				text_size = "$font.size.md",
				line_height = "$font.line.md",
				color = "$text.primary",
				wrap = true,
			},
			ui.row {
				w_full = true,
				gap = "$space.2",
				items = "center",
				ds.Button {
					tone = "secondary",
					size = "sm",
					on_click = function()
						open_item(item())
					end,
					ui.text {
						function(): string
							return item().action_label
						end,
					},
				},
				ds.IconButton {
					icon = "check",
					label = ui.t("shell.workspace.dashboard_dismiss"),
					size = "sm",
					tone = "quiet",
					on_click = function()
						dismiss_item(item())
					end,
				},
			},
		},
	}
end

M.View = ui.component(function(): Node
	return ui.column {
		id = "home-dashboard",
		w_full = true,
		h_full = true,
		min_w = 0,
		min_h = 0,
		bg = "$zeron.inset.bg",
		border = 1,
		border_color = "$zeron.inset.edge",
		rounded = "$zeron.inset.radius",
		overflow = "hidden",
		items = "center",
		ui.row {
			w_full = true,
			max_w = 1120,
			h_full = true,
			min_w = 0,
			min_h = 0,
			p = "$space.6",
			gap = "$space.6",
			items = "start",
			-- Left column: greeting + actionable items list
			ui.column {
				w = 340,
				shrink = 0,
				h_full = true,
				min_h = 0,
				gap = "$space.4",
				pt = "$space.4",
				ui.column {
					w_full = true,
					gap = "$space.2",
					ui.row {
						w_full = true,
						gap = "$space.2",
						wrap = true,
						items = "baseline",
						ui.text {
							function(): string
								return locale.s(greeting_key())
							end,
							text_size = "$font.size.xxl",
							line_height = "$font.line.xxl",
							weight = "$font.weight.semibold",
							color = "$text.primary",
						},
						ui.show(function(): boolean
							return user_first_name() ~= ""
						end, ui.text {
							user_first_name,
							text_size = "$font.size.xxl",
							line_height = "$font.line.xxl",
							weight = "$font.weight.semibold",
							color = "$text.tertiary",
						}),
					},
					ui.text {
						function(): string
							local n = M.count:get()
							if n == 0 then
								return locale.s("shell.workspace.dashboard_all_caught_up")
							end
							return locale.s("shell.workspace.dashboard_items_ready", { n = n })
						end,
						w_full = true,
						text_size = "$font.size.md",
						line_height = "$font.line.md",
						color = "$text.secondary",
						wrap = true,
					},
				},
				ui.show(function(): boolean
					return M.count:get() > 0
				end, ui.scroll {
					id = "home-action-list",
					w_full = true,
					grow = 1,
					min_h = 0,
					fade = { 8, 8 },
					fade_overflow = true,
					ui.column {
						w_full = true,
						gap = "$space.1",
						ui.each(M.items, function(_item: ActionItem, _i: number, row: State<ActionItem>): Node
							return list_row(row)
						end, {
							key = function(item: ActionItem): string
								return item.id
							end,
							w_full = true,
							gap = "$space.1",
						}),
					},
				}),
			},
			-- Right column: detail cards or empty state
			ui.column {
				grow = 1,
				min_w = 0,
				h_full = true,
				min_h = 0,
				ui.presence(function(): boolean
					return M.count:get() > 0
				end, function(has_items: boolean): Node
					if not has_items then
						return ui.column {
							w_full = true,
							h_full = true,
							items = "center",
							justify = "center",
							gap = "$space.4",
							ds.EmptyState {
								icon = "home",
								size = "md",
								max_w = 440,
								title = ui.t("shell.workspace.dashboard_empty_title"),
								body = ui.t("shell.workspace.dashboard_empty_body"),
							},
							ui.row {
								gap = "$space.2",
								ds.Button {
									tone = "secondary",
									size = "sm",
									on_click = function()
										view.destination:set("home")
										route.new_chat()
									end,
									ds.Icon { name = "pen-new-square", size = 15 },
									ui.text { locale.t("shell.workspace.dashboard_new_chat") },
								},
								ds.Button {
									tone = "ghost",
									size = "sm",
									on_click = function()
										view.open_workspace("scheduled")
									end,
									ds.Icon { name = "calendar", size = 15 },
									ui.text { locale.t("shell.workspace.dashboard_open_automations") },
								},
							},
						}
					end
					return ui.scroll {
						id = "home-cards-scroll",
						w_full = true,
						h_full = true,
						min_h = 0,
						fade = { 8, 8 },
						fade_overflow = true,
						ui.column {
							w_full = true,
							gap = "$space.4",
							pb = "$space.6",
							ui.each(M.items, function(_item: ActionItem, _i: number, row: State<ActionItem>): Node
								return detail_card(row)
							end, {
								key = function(item: ActionItem): string
									return item.id
								end,
								w_full = true,
								gap = "$space.4",
							}),
						},
					}
				end, { w_full = true, h_full = true, grow = 1, min_h = 0 }),
			},
		},
	}
end)

return M
