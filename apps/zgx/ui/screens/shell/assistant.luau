--!strict
-- Proactive Assistant: monitors connected external MCP tools (Slack, email,
-- GitHub, Linear, etc.) in the background and surfaces actionable suggestions
-- without waiting for explicit instructions.

local ds = require("@ds")
local locale = require("@ds/locale")
local toast = require("@ds/toast")
local auth = require("@account/auth")
local mcp = require("@account/mcp")
local sessions = require("@account/sessions")
local boundary = require("@app/screens/shell/boundary")
local route = require("@app/screens/shell/route")
local view = require("@app/screens/shell/view")

export type Config = {
	enabled: boolean,
	interval_minutes: number,
	harness: string,
	model: string?,
	watched_servers: { string },
	focus: string,
	auto_send: boolean,
	last_scan_at: number?,
	last_scan_session_id: string?,
	last_scan_status: string,
	last_scan_error: string?,
}

export type Suggestion = {
	id: string,
	dedupe_key: string,
	title: string,
	summary: string,
	source: string,
	source_url: string?,
	priority: string,
	action_label: string,
	suggested_prompt: string,
	status: string,
	snoozed_until: number?,
	created_at: number,
	updated_at: number,
	scan_session_id: string?,
}

local M = {}

local DEFAULT_CONFIG: Config = {
	enabled = true,
	interval_minutes = 30,
	harness = "codex",
	model = nil,
	watched_servers = {},
	focus = "",
	auto_send = false,
	last_scan_at = nil,
	last_scan_session_id = nil,
	last_scan_status = "idle",
	last_scan_error = nil,
}

local PREFIX = "shell.assistant."
local function label(key: string): Message
	return locale.t(PREFIX .. key)
end

local revision = ui.shared("assistant.revision", -1)
local config = ui.state("shell_assistant_config", table.clone(DEFAULT_CONFIG) :: Config)
local suggestions = ui.state("shell_assistant_suggestions", {} :: { Suggestion })
local host_missing = ui.state("shell_assistant_host_missing", false)
local load_error = ui.state("shell_assistant_load_error", false)
local active_tab = ui.state("shell_assistant_tab", "pending")
local settings_open = ui.state("shell_assistant_settings_open", false)
local scanning = ui.state("shell_assistant_scanning", false)

local draft_enabled = ui.state("shell_assistant_draft_enabled", true)
local draft_interval = ui.state("shell_assistant_draft_interval", 30)
local draft_harness = ui.state("shell_assistant_draft_harness", "codex")
local draft_auto_send = ui.state("shell_assistant_draft_auto_send", false)
local draft_focus = ui.state("shell_assistant_draft_focus", "")
local saving_config = ui.state("shell_assistant_saving_config", false)

local function chat_store(): any
	return boundary.load("@app/screens/chat/store")
end

local function chat_shared(): any
	return boundary.load("@app/screens/chat/shared")
end

local function error_message(err: any): string?
	if type(err) == "string" then
		return err
	end
	if type(err) == "table" and type(err.message) == "string" then
		return err.message
	end
	return nil
end

local function fail(err: any)
	toast.show { tone = "danger", title = label("failed"), body = error_message(err) }
end

local function account_key(account: auth.Account): string
	return (if account.user then account.user.id else "") .. "/" .. (account.organization_id or "")
end

local function sync_draft(cfg: Config)
	draft_enabled:set(cfg.enabled ~= false)
	draft_interval:set(cfg.interval_minutes or 30)
	draft_harness:set(if cfg.harness == "claude-code" then "claude-code" else "codex")
	draft_auto_send:set(cfg.auto_send == true)
	draft_focus:set(cfg.focus or "")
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
		suggestions:set({})
		load_error:set(false)
		scanning:set(false)
	end
	last_device = device
	last_account = account
	if ready and device then
		local registered, state_promise = pcall(function()
			return ui.call("assistant.state", {})
		end)
		host_missing:set(not registered)
		if not registered then
			suggestions:set({})
			return
		end
		state_promise:after(function(result: any)
			if generation ~= requested or type(result) ~= "table" then
				return
			end
			if type(result.config) == "table" then
				config:set(result.config)
				scanning:set(result.config.last_scan_status == "scanning")
				if not settings_open:peek() then
					sync_draft(result.config)
				end
			end
			if type(result.suggestions) == "table" then
				suggestions:set(result.suggestions)
			end
			load_error:set(false)
		end, function()
			if generation == requested then
				load_error:set(true)
			end
		end)
	end
end)

M.count = ui.computed(function(): number
	local n = 0
	for _, item in suggestions:get() do
		if item.status == "pending" then
			n += 1
		end
	end
	return n
end)

function M.owns_chat(chat_id: string): boolean
	return string.match(chat_id, "^assistant%-scan%-%x+$") ~= nil
end

local function enabled_servers(peek: boolean?): { mcp.Server }
	local snapshot = if peek then mcp.now:peek() else mcp.now:get()
	local out: { mcp.Server } = {}
	for _, s in snapshot.servers or {} do
		if s.enabled then
			table.insert(out, s)
		end
	end
	return out
end

local function connected_servers(peek: boolean?): { mcp.Server }
	local cfg = if peek then config:peek() else config:get()
	local watched = cfg.watched_servers or {}
	local out: { mcp.Server } = {}
	for _, s in enabled_servers(peek) do
		if s.status == "connected" then
			if #watched == 0 or table.find(watched, s.id) ~= nil then
				table.insert(out, s)
			end
		end
	end
	return out
end

local function finish_scan_call(session_id: string?, failed: boolean, err: string?)
	local registered, promise = pcall(function()
		return ui.call("assistant.finish_scan", {
			session_id = session_id or "",
			failed = failed,
			error = err,
		})
	end)
	if registered and promise then
		promise:after(function()
			scanning:set(false)
		end, function()
			scanning:set(false)
		end)
	else
		scanning:set(false)
	end
end

local function trigger_scan(slot: number?)
	if host_missing:peek() or scanning:peek() then
		return
	end
	if sessions.state:peek() ~= "ready" then
		return
	end
	local device = sessions.here:peek()
	if not device then
		return
	end
	local connected = connected_servers(true)
	if #connected == 0 then
		if not slot then
			toast.show { tone = "neutral", title = label("no_connected_tools") }
		end
		return
	end

	local server_payload = {}
	for _, s in connected do
		table.insert(server_payload, {
			id = s.id,
			name = s.name,
			agentName = s.agentName or s.name,
			status = s.status,
		})
	end

	scanning:set(true)
	ui.task(function()
		local session_id: string? = nil
		local ok, err = pcall(function()
			local prepared = ui.call("assistant.prepare_scan", {
				servers = server_payload,
				slot = slot,
			}):await()
			if type(prepared) ~= "table" or prepared.skipped then
				scanning:set(false)
				return
			end
			session_id = prepared.session_id
			local store = chat_store()
			if not store or not store.send then
				error("Chat store is unavailable.")
			end
			sessions.create({
				id = prepared.session_id,
				title = locale.s("shell.assistant.scan_chat_title"),
				device = device,
				no_project = true,
				cwd = prepared.cwd,
				config = {
					harness = prepared.harness,
					model = prepared.model,
					access = "supervised",
				},
			}):await()
			store.send({
				session = prepared.session_id,
				text = prepared.prompt,
				cwd = prepared.cwd,
				harness = prepared.harness,
				model = prepared.model,
				access = "supervised",
				fresh = true,
			}):await()
		end)
		if not ok then
			finish_scan_call(session_id, true, error_message(err) or "Scan failed")
			if not slot then
				fail(err)
			end
		end
	end)
end

local attempted_slot: number? = nil
ui.every(60000, function()
	if host_missing:peek() or scanning:peek() then
		return
	end
	if sessions.state:peek() ~= "ready" or not sessions.here:peek() then
		return
	end
	local cfg = config:peek()
	if not cfg.enabled or cfg.last_scan_status == "scanning" then
		return
	end
	if #connected_servers(true) == 0 then
		return
	end
	local now = os.time()
	local interval_secs = math.max(5, cfg.interval_minutes or 30) * 60
	if cfg.last_scan_at and (now - cfg.last_scan_at) < interval_secs then
		return
	end
	local slot = math.floor(now / interval_secs)
	if slot > 0 and attempted_slot ~= slot then
		attempted_slot = slot
		trigger_scan(slot)
	end
end)

local finished_scan_id: string? = nil
ui.effect(function()
	local cfg = config:get()
	local sid = cfg.last_scan_session_id
	local chats = sessions.now:get().chats
	if not sid or sid == "" or sid == finished_scan_id then
		return
	end
	if cfg.last_scan_status ~= "scanning" and not scanning:peek() then
		return
	end
	for _, c in chats do
		if c.id == sid and (c.status == "done" or c.status == "failed") then
			finished_scan_id = sid
			finish_scan_call(sid, c.status == "failed", nil)
			break
		end
	end
end)

local function set_status(id: string, status: string, snooze_minutes: number?)
	local registered, promise = pcall(function()
		return ui.call("assistant.set_status", {
			id = id,
			status = status,
			snooze_minutes = snooze_minutes,
		})
	end)
	if registered and promise then
		promise:after(function() end, fail)
		return
	end
	local next_list: { Suggestion } = {}
	for _, item in suggestions:peek() do
		if item.id == id then
			local copy = table.clone(item)
			copy.status = status
			table.insert(next_list, copy)
		else
			table.insert(next_list, item)
		end
	end
	suggestions:set(next_list)
end

local function clear_resolved()
	local registered, promise = pcall(function()
		return ui.call("assistant.clear_resolved", {})
	end)
	if registered and promise then
		promise:after(function() end, fail)
		return
	end
	local next_list: { Suggestion } = {}
	for _, item in suggestions:peek() do
		if item.status ~= "accepted" and item.status ~= "dismissed" then
			table.insert(next_list, item)
		end
	end
	suggestions:set(next_list)
end

local function save_settings()
	saving_config:set(true)
	local payload = {
		enabled = draft_enabled:peek(),
		interval_minutes = draft_interval:peek(),
		harness = draft_harness:peek(),
		auto_send = draft_auto_send:peek(),
		focus = draft_focus:peek(),
	}
	local registered, promise = pcall(function()
		return ui.call("assistant.save_config", payload)
	end)
	if registered and promise then
		promise:after(function(saved: any)
			saving_config:set(false)
			if type(saved) == "table" then
				config:set(saved)
			end
			settings_open:set(false)
		end, function(err: any)
			saving_config:set(false)
			fail(err)
		end)
		return
	end
	local next_cfg = table.clone(config:peek())
	next_cfg.enabled = payload.enabled
	next_cfg.interval_minutes = payload.interval_minutes
	next_cfg.harness = payload.harness
	next_cfg.auto_send = payload.auto_send
	next_cfg.focus = payload.focus
	config:set(next_cfg)
	saving_config:set(false)
	settings_open:set(false)
end

local function accept_suggestion(item: Suggestion)
	set_status(item.id, "accepted")
	local cfg = config:peek()
	local store = chat_store()
	if cfg.auto_send and store and store.send then
		local session_id = if store.new_id then store.new_id() else `asst-{os.time()}-{math.random(1000, 9999)}`
		local promise = sessions.create({
			id = session_id,
			title = item.title,
			device = sessions.here:peek(),
			no_project = true,
			config = {
				harness = cfg.harness,
				model = cfg.model,
			},
		})
		if promise and promise.after then
			promise:after(function()
				view.destination:set("home")
				route.open_session(session_id)
				store.send({
					session = session_id,
					text = item.suggested_prompt,
					fresh = true,
					harness = cfg.harness,
					model = cfg.model,
				})
			end, function()
				view.destination:set("home")
				route.new_chat(view.project:peek() or "none")
				ui.after(0, function()
					if store.insert then
						store.insert(item.suggested_prompt)
					end
				end)
			end)
			return
		end
	end

	local already_home = route.chat:peek().name == "home"
	view.destination:set("home")
	route.new_chat(view.project:peek() or "none")
	local function prefill()
		if store and store.insert then
			store.insert(item.suggested_prompt)
		end
		local shared = chat_shared()
		if shared and shared.text and shared.text:peek() == "" then
			shared.text:set(item.suggested_prompt)
		end
		if shared and shared.focus then
			shared.focus:add(1)
		end
	end
	if already_home then
		prefill()
	else
		ui.after(0, prefill)
	end
end

local function priority_tone(priority: string): "danger" | "warning" | "neutral"
	if priority == "high" then
		return "danger"
	elseif priority == "low" then
		return "neutral"
	end
	return "warning"
end

local function priority_label(priority: string): Message
	if priority == "high" then
		return label("priority_high")
	elseif priority == "low" then
		return label("priority_low")
	end
	return label("priority_medium")
end

local function tool_pill(_srv: mcp.Server, _index: number, row: State<mcp.Server>): Node
	local function srv(): mcp.Server
		return row:get()
	end
	return ds.Badge {
		function(): string
			return srv().name
		end,
		tone = if srv().status == "connected" then "success" else "warning",
		dot = true,
		size = "md",
	}
end

local function suggestion_card(_item: Suggestion, _index: number, row: State<Suggestion>): Node
	local function item(): Suggestion
		return row:get()
	end
	return ds.Surface {
		id = "assistant-suggestion-" .. row:peek().id,
		kind = "raised",
		depth = "flat",
		w_full = true,
		p = "$space.4",
		gap = "$space.3",
		rounded = "$radius.xl",
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.2",
			wrap = true,
			ui.row {
				items = "center",
				gap = "$space.2",
				ds.Badge {
					function(): string
						return item().source
					end,
					tone = "accent",
					size = "sm",
				},
				ds.Badge {
					priority_label(row:peek().priority),
					tone = priority_tone(row:peek().priority),
					size = "sm",
				},
			},
			ui.show(function(): boolean
				return item().source_url ~= nil and item().source_url ~= ""
			end, ds.Button {
				tone = "ghost",
				size = "xs",
				on_click = function()
					local url = item().source_url
					if url then
						ui.open_url(url)
					end
				end,
				ui.text { label("open_source") },
				ds.Icon { name = "arrow-up-right", size = 12 },
			}),
		},
		ui.column {
			w_full = true,
			gap = "$space.1",
			ui.text {
				function(): string
					return item().title
				end,
				w_full = true,
				wrap = true,
				text_size = "$font.size.md",
				line_height = "$font.line.md",
				weight = "$font.weight.semibold",
				color = "$text.primary",
			},
			ui.show(function(): boolean
				return item().summary ~= ""
			end, ui.text {
				function(): string
					return item().summary
				end,
				w_full = true,
				wrap = true,
				text_size = "$font.size.sm",
				line_height = "$font.line.sm",
				color = "$text.secondary",
			}),
		},
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.2",
			wrap = true,
			ui.row {
				items = "center",
				gap = "$space.2",
				ds.Button {
					id = "assistant-accept-" .. row:peek().id,
					tone = "primary",
					size = "sm",
					on_click = function()
						accept_suggestion(item())
					end,
					ui.text {
						function(): string
							local lbl = item().action_label
							return if lbl ~= "" then lbl else locale.s("shell.assistant.open_in_chat")
						end,
					},
				},
				ui.show(function(): boolean
					return item().status ~= "snoozed"
				end, ds.Button {
					id = "assistant-snooze-" .. row:peek().id,
					tone = "secondary",
					size = "sm",
					on_click = function()
						set_status(item().id, "snoozed", 60)
					end,
					ds.Icon { name = "clock-circle", size = 13 },
					ui.text { label("snooze") },
				}),
			},
			ui.show(function(): boolean
				return item().status ~= "dismissed"
			end, ds.IconButton {
				id = "assistant-dismiss-" .. row:peek().id,
				icon = "close",
				label = label("dismiss"),
				tone = "quiet",
				size = "sm",
				on_click = function()
					set_status(item().id, "dismissed")
				end,
			}),
		},
	}
end

local function settings_panel(): Node
	return ui.show(settings_open, ds.Surface {
		id = "assistant-settings-panel",
		kind = "raised",
		depth = "flat",
		w_full = true,
		p = "$space.4",
		gap = "$space.3",
		rounded = "$radius.xl",
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.3",
			ui.column {
				grow = 1,
				gap = "$space.1",
				ui.text { label("enable_scans"), text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
				ui.text { label("enable_scans_hint"), text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
			},
			ds.Switch { value = draft_enabled, label = label("enable_scans") },
		},
		ui.row {
			w_full = true,
			items = "center",
			gap = "$space.3",
			wrap = true,
			ds.Select {
				label = label("interval"),
				value = draft_interval,
				size = "sm",
				options = {
					{ value = 15, label = label("interval_15m") },
					{ value = 30, label = label("interval_30m") },
					{ value = 60, label = label("interval_1h") },
					{ value = 120, label = label("interval_2h") },
					{ value = 360, label = label("interval_6h") },
				},
			},
			ds.Select {
				label = label("agent"),
				value = draft_harness,
				size = "sm",
				options = {
					{ value = "codex", label = "Codex" },
					{ value = "claude-code", label = "Claude Code" },
				},
			},
		},
		ui.row {
			w_full = true,
			items = "center",
			justify = "between",
			gap = "$space.3",
			ui.column {
				grow = 1,
				gap = "$space.1",
				ui.text { label("auto_send"), text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
				ui.text { label("auto_send_hint"), text_size = "$font.size.xs", color = "$text.secondary", wrap = true },
			},
			ds.Switch { value = draft_auto_send, label = label("auto_send") },
		},
		ds.TextField {
			value = draft_focus,
			label = label("focus_label"),
			placeholder = label("focus_placeholder"),
			size = "sm",
			w_full = true,
		},
		ui.row {
			w_full = true,
			justify = "end",
			gap = "$space.2",
			ds.Button {
				tone = "ghost",
				size = "sm",
				on_click = function()
					sync_draft(config:peek())
					settings_open:set(false)
				end,
				ui.text { locale.t("common.cancel") },
			},
			ds.Button {
				id = "assistant-settings-save",
				tone = "primary",
				size = "sm",
				busy = saving_config,
				on_click = save_settings,
				ui.text { locale.t("common.save") },
			},
		},
	})
end

M.View = ui.component(function(): Node
	local enabled = ui.computed(function(): { mcp.Server }
		return enabled_servers(false)
	end)
	local connected = ui.computed(function(): { mcp.Server }
		return connected_servers(false)
	end)
	local filtered = ui.computed(function(): { Suggestion }
		local tab = active_tab:get()
		local out: { Suggestion } = {}
		for _, item in suggestions:get() do
			if tab == "pending" and item.status == "pending" then
				table.insert(out, item)
			elseif tab == "snoozed" and item.status == "snoozed" then
				table.insert(out, item)
			elseif tab == "resolved" and (item.status == "accepted" or item.status == "dismissed") then
				table.insert(out, item)
			end
		end
		return out
	end)
	local pending_count = ui.computed(function(): number
		return M.count:get()
	end)
	local snoozed_count = ui.computed(function(): number
		local n = 0
		for _, item in suggestions:get() do
			if item.status == "snoozed" then
				n += 1
			end
		end
		return n
	end)
	local resolved_count = ui.computed(function(): number
		local n = 0
		for _, item in suggestions:get() do
			if item.status == "accepted" or item.status == "dismissed" then
				n += 1
			end
		end
		return n
	end)

	return ui.column {
		id = "assistant-workspace",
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
		pointer_events = "auto",
		ui.column {
			w_full = true,
			max_w = 960,
			h_full = true,
			min_w = 0,
			min_h = 0,
			p = "$space.6",
			gap = "$space.4",
			ui.row {
				w_full = true,
				items = "center",
				justify = "between",
				gap = "$space.3",
				wrap = true,
				ui.column {
					grow = 1,
					min_w = 0,
					gap = "$space.1",
					ui.text {
						locale.t("shell.workspace.assistant"),
						heading = 1,
						text_size = "$font.size.xl",
						weight = "$font.weight.semibold",
						color = "$text.primary",
					},
					ui.text {
						label("description"),
						text_size = "$font.size.sm",
						color = "$text.secondary",
						wrap = true,
					},
				},
				ui.row {
					items = "center",
					gap = "$space.2",
					ds.Button {
						id = "assistant-scan-now",
						tone = "secondary",
						size = "sm",
						busy = scanning,
						disabled = function(): boolean
							return host_missing:get() or #connected:get() == 0
						end,
						on_click = function()
							trigger_scan(nil)
						end,
						ds.Icon { name = "refresh", size = 14 },
						ui.text { label("scan_now") },
					},
					ds.IconButton {
						id = "assistant-settings-toggle",
						icon = "settings",
						label = label("settings"),
						tone = "quiet",
						size = "sm",
						disabled = host_missing,
						on_click = function()
							if not settings_open:peek() then
								sync_draft(config:peek())
							end
							settings_open:set(not settings_open:peek())
						end,
					},
				},
			},
			ui.row {
				id = "assistant-connected-tools",
				w_full = true,
				items = "center",
				justify = "between",
				gap = "$space.2",
				wrap = true,
				ui.row {
					items = "center",
					gap = "$space.2",
					wrap = true,
					ui.text {
						label("connected_tools"),
						text_size = "$font.size.xs",
						color = "$text.secondary",
					},
					ui.show(function(): boolean
						return #enabled:get() == 0
					end, ui.text {
						label("no_tools_short"),
						text_size = "$font.size.xs",
						color = "$text.tertiary",
					}),
					ui.each(enabled, tool_pill, {
						key = function(s: mcp.Server): string
							return s.id
						end,
						display = "contents",
					}),
				},
				ds.Button {
					id = "assistant-connect-tools",
					tone = "ghost",
					size = "xs",
					on_click = function()
						route.settings("mcp")
					end,
					ds.Icon { name = "plug-circle", size = 13 },
					ui.text { label("manage_connections") },
				},
			},
			settings_panel(),
			ui.row {
				w_full = true,
				items = "center",
				justify = "between",
				gap = "$space.3",
				wrap = true,
				ds.Segmented {
					id = "assistant-tabs",
					value = active_tab,
					label = label("filter_label"),
					options = {
						{
							value = "pending",
							label = function(): string
								return locale.s("shell.assistant.tab_inbox", { n = pending_count:get() })
							end,
						},
						{
							value = "snoozed",
							label = function(): string
								return locale.s("shell.assistant.tab_snoozed", { n = snoozed_count:get() })
							end,
						},
						{
							value = "resolved",
							label = function(): string
								return locale.s("shell.assistant.tab_done", { n = resolved_count:get() })
							end,
						},
					},
				},
				ui.show(function(): boolean
					return active_tab:get() == "resolved" and resolved_count:get() > 0
				end, ds.Button {
					id = "assistant-clear-resolved",
					tone = "ghost",
					size = "xs",
					on_click = clear_resolved,
					ui.text { label("clear_done") },
				}),
			},
			ui.presence(function(): string
				if host_missing:get() then
					return "host_missing"
				elseif load_error:get() then
					return "load_error"
				elseif #filtered:get() > 0 then
					return "list"
				end
				local has_connected_tools = #connected:get() > 0
				if not has_connected_tools and #suggestions:get() == 0 then
					return "no_tools"
				end
				local tab = active_tab:get()
				return if tab == "pending" and has_connected_tools then "empty_pending_scan" else "empty_" .. tab
			end, function(kind: string): Node
				if kind == "host_missing" then
					return ui.column {
						w_full = true,
						grow = 1,
						items = "center",
						justify = "center",
						ds.EmptyState {
							icon = "magic-stick",
							size = "md",
							title = label("host_missing"),
						},
					}
				elseif kind == "load_error" then
					return ui.column {
						w_full = true,
						grow = 1,
						items = "center",
						justify = "center",
						ds.EmptyState {
							icon = "danger-triangle",
							size = "md",
							title = label("load_failed"),
						},
					}
				elseif kind == "no_tools" then
					return ui.column {
						w_full = true,
						grow = 1,
						items = "center",
						justify = "center",
						ds.EmptyState {
							icon = "plug-circle",
							size = "md",
							title = label("empty_no_tools_title"),
							body = label("empty_no_tools_body"),
							action = {
								label = label("connect_tools"),
								icon = "plug-circle",
								on_click = function()
									route.settings("mcp")
								end,
							},
						},
					}
				elseif string.sub(kind, 1, 6) == "empty_" then
					local can_scan = kind == "empty_pending_scan"
					local tab = if can_scan then "pending" else string.sub(kind, 7)
					return ui.column {
						id = "assistant-empty-list",
						w_full = true,
						grow = 1,
						items = "center",
						justify = "center",
						ds.EmptyState {
							icon = "magic-stick",
							size = "md",
							title = if tab == "snoozed"
								then label("empty_snoozed")
								elseif tab == "resolved" then label("empty_done")
								else label("empty_inbox"),
							body = if tab == "pending" then label("empty_inbox_body") else nil,
							action = if can_scan
								then {
									label = label("scan_now"),
									icon = "refresh",
									on_click = function()
										trigger_scan(nil)
									end,
								}
								else nil,
						},
					}
				end
				return ui.scroll {
					id = "assistant-list",
					w_full = true,
					grow = 1,
					min_h = 0,
					fade = { 8, 8 },
					fade_overflow = true,
					ui.column {
						w_full = true,
						gap = "$space.3",
						pb = "$space.4",
						ui.each(filtered, suggestion_card, {
							key = function(item: Suggestion): string
								return item.id
							end,
							display = "contents",
						}),
					},
				}
			end, { w_full = true, grow = 1, min_h = 0 }),
		},
	}
end)

return M
