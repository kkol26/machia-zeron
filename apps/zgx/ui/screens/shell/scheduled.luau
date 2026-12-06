local ds = require("@ds")
local locale = require("@ds/locale")
local Menu = require("@ds/menu")
local Select = require("@ds/select")
local model_maker = require("@ds/model_maker")
local sessions = require("@account/sessions")
local route = require("@app/screens/shell/route")
local view = require("@app/screens/shell/view")
local boundary = require("@app/screens/shell/boundary")
local bots = require("@app/screens/shell/bots")
local toast = require("@ds/toast")

local M = {}

export type AutomationRun = {
	id: string,
	session_id: string,
	title: string,
	started_at: number,
	status: string,
	trigger_kind: string?,
}

export type ScheduledTask = {
	id: string,
	title: string,
	prompt: string,
	schedule: string,
	enabled: boolean,
	trigger_type: ("schedule" | "webhook" | "event")?,
	time: string?,
	days: { string }?,
	day_of_month: number?,
	interval_every: number?,
	interval_unit: ("minutes" | "hours")?,
	cron: string?,
	timezone: string?,
	webhook_url: string?,
	webhook_method: ("POST" | "GET")?,
	webhook_secret: string?,
	event_source: string?,
	event_filter: string?,
	model: string?,
	harness: string?,
	model_label: string?,
	effort: string?,
	fast: boolean?,
	options: { [string]: string }?,
	target_device: string?,
	bot_id: string?,
	conversation_mode: ("same" | "new")?,
	thread_id: string?,
	runs: { AutomationRun }?,
}

local tasks_store = ui.persist("shell_workspace_scheduled_tasks", {} :: { ScheduledTask })
M.tasks_store = tasks_store

local selected_id = ui.state("shell_scheduled_selected_id", nil :: string?)
M.selected_id = selected_id

local search_open = ui.state("shell_scheduled_search_open", false)
local search_query = ui.state("shell_scheduled_search_query", "")
local filter_mode = ui.state("shell_scheduled_filter_mode", "all")

local dlg_open = ui.state("shell_scheduled_dlg_open", false)
local dlg_edit_id = ui.state("shell_scheduled_dlg_edit_id", nil :: string?)
local dlg_title = ui.state("shell_scheduled_dlg_title", "")
local dlg_prompt = ui.state("shell_scheduled_dlg_prompt", "")
local dlg_trigger_type = ui.state("shell_scheduled_dlg_trigger_type", "schedule" :: "schedule" | "webhook" | "event")
local dlg_schedule = ui.state("shell_scheduled_dlg_schedule", "daily")
local dlg_time = ui.state("shell_scheduled_dlg_time", "09:00")
local dlg_days = ui.state("shell_scheduled_dlg_days", { "Mon" } :: { string })
local dlg_day_of_month = ui.state("shell_scheduled_dlg_day_of_month", 1)
local dlg_interval_every = ui.state("shell_scheduled_dlg_interval_every", 30)
local dlg_interval_unit = ui.state("shell_scheduled_dlg_interval_unit", "minutes" :: "minutes" | "hours")
local dlg_cron = ui.state("shell_scheduled_dlg_cron", "0 9 * * 1-5")
local dlg_webhook_url = ui.state("shell_scheduled_dlg_webhook_url", "")
local dlg_webhook_method = ui.state("shell_scheduled_dlg_webhook_method", "POST" :: "POST" | "GET")
local dlg_webhook_secret = ui.state("shell_scheduled_dlg_webhook_secret", "")
local dlg_webhook_copied = ui.state("shell_scheduled_dlg_webhook_copied", false)
local dlg_event_source = ui.state("shell_scheduled_dlg_event_source", "github_pr")
local dlg_event_filter = ui.state("shell_scheduled_dlg_event_filter", "")
local dlg_model = ui.state("shell_scheduled_dlg_model", nil :: string?)
local dlg_effort = ui.state("shell_scheduled_dlg_effort", nil :: string?)
local dlg_fast = ui.state("shell_scheduled_dlg_fast", false)
local dlg_options = ui.state("shell_scheduled_dlg_options", {} :: { [string]: string })
local dlg_device = ui.state("shell_scheduled_dlg_device", "")
local dlg_bot = ui.state("shell_scheduled_dlg_bot", "")
local dlg_conv_mode = ui.state("shell_scheduled_dlg_conv_mode", "same" :: "same" | "new")

local templates = {
	{ key = "weekly_summary", icon = "document", cadence = "weekly" },
	{ key = "review_queue", icon = "pull-request", cadence = "weekdays" },
	{ key = "test_reminder", icon = "checklist", cadence = "weekly" },
	{ key = "reading_list", icon = "list", cadence = "weekly" },
	{ key = "price_watch", icon = "bell", cadence = "daily" },
	{ key = "weekend_plan", icon = "calendar", cadence = "weekly" },
}

local CADENCES = { "interval", "daily", "weekdays", "weekly", "monthly", "custom_cron" }
local DAYS_ORDER = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
local EVENT_SOURCES = {
	{ value = "github_pr", key = "shell.workspace.event_github_pr" },
	{ value = "github_issue", key = "shell.workspace.event_github_issue" },
	{ value = "ci_failed", key = "shell.workspace.event_ci_failed" },
	{ value = "file_changed", key = "shell.workspace.event_file_changed" },
}
local INTERVAL_AMOUNTS = { 1, 2, 4, 5, 6, 10, 12, 15, 30, 45 }

local function trim(s: string): string
	return string.match(s or "", "^%s*(.-)%s*$") or ""
end

local function chat_store(): any
	return boundary.load("@app/screens/chat/store")
end

local function clone_task(t: ScheduledTask): ScheduledTask
	local copy = table.clone(t) :: any
	if t.days then
		copy.days = table.clone(t.days)
	end
	if t.runs then
		copy.runs = table.clone(t.runs)
	end
	if t.options then
		copy.options = table.clone(t.options)
	end
	return copy :: ScheduledTask
end

local function make_webhook_url(id: string?): string
	local slug = id or `auto-{os.time()}-{math.random(1000, 9999)}`
	return `https://hooks.machia.dev/v1/automations/{slug}`
end

local function format_time_12h(hhmm: string?): string
	local raw = hhmm or "09:00"
	local h_str, m_str = string.match(raw, "^(%d+):(%d+)$")
	local h = tonumber(h_str) or 9
	local m = tonumber(m_str) or 0
	local ampm = if h >= 12 then "PM" else "AM"
	local h12 = h % 12
	if h12 == 0 then
		h12 = 12
	end
	return string.format("%d:%02d %s", h12, m, ampm)
end

local TIME_OPTIONS: { Select.Option } = {}
for h = 0, 23 do
	for _, m in { 0, 30 } do
		local val = string.format("%02d:%02d", h, m)
		table.insert(TIME_OPTIONS, { value = val, label = format_time_12h(val) })
	end
end

local MONTH_DAY_OPTIONS: { Select.Option } = {}
for d = 1, 28 do
	table.insert(MONTH_DAY_OPTIONS, { value = d, label = tostring(d) })
end

local function catalog_snapshot(): { harnesses: { any }, models: { any } }
	local store = chat_store()
	local cat = if store and store.catalog then store.catalog:get() else nil
	if type(cat) ~= "table" then
		return { harnesses = {}, models = {} }
	end
	return {
		harnesses = if type(cat.harnesses) == "table" then cat.harnesses else {},
		models = if type(cat.models) == "table" then cat.models else {},
	}
end

local function catalog_snapshot_peek(): { harnesses: { any }, models: { any } }
	local store = chat_store()
	local cat = if store and store.catalog then store.catalog:peek() else nil
	if type(cat) ~= "table" then
		return { harnesses = {}, models = {} }
	end
	return {
		harnesses = if type(cat.harnesses) == "table" then cat.harnesses else {},
		models = if type(cat.models) == "table" then cat.models else {},
	}
end

local function ensure_model_catalog()
	local store = chat_store()
	if store and store.catalog and store.load_catalog then
		local cat = store.catalog:peek()
		local st = if type(cat) == "table" then cat.state else nil
		if st ~= "ready" and st ~= "loading" then
			pcall(store.load_catalog)
		end
	end
end

local function resolve_model_choice(choice: string?, known_harness: string?): (string?, string?, string?)
	if not choice or choice == "" then
		return nil, nil, nil
	end
	local cat = catalog_snapshot_peek()
	for _, m in cat.models do
		if m.value == choice and (not known_harness or known_harness == "" or m.harness == known_harness) then
			return m.value, m.harness, m.label or m.value
		end
	end
	for _, m in cat.models do
		local full = if m.harness and m.harness ~= "" then `{m.harness}/{m.value}` else m.value
		if m.value == choice or full == choice then
			return m.value, m.harness, m.label or m.value
		end
	end
	local harness, raw = string.match(choice, "^([^/]+)/(.+)$")
	if harness and raw then
		return raw, harness, raw
	end
	return choice, known_harness, choice
end

local function model_mark_name(harness: string?, model: string?): string?
	local mark = model_maker(harness, model, nil, true)
	if mark then
		return mark
	end
	if harness and harness ~= "" then
		local cat = catalog_snapshot_peek()
		for _, h in cat.harnesses do
			if h.id == harness and h.mark then
				return h.mark
			end
		end
	end
	return nil
end

function M.model_provider_mark(task: ScheduledTask, size: number?): Node
	local sz = size or 14
	local mark = model_mark_name(task.harness, task.model)
	if mark then
		return ds.Mark { name = mark :: any, size = sz, bare = true }
	end
	return ds.Icon { name = "clock-circle", size = sz, color = "$text.secondary" }
end

local function event_label_for(source: string?): string
	for _, item in EVENT_SOURCES do
		if item.value == source then
			return locale.s(item.key)
		end
	end
	return locale.s("shell.workspace.event_github_pr")
end

function M.trigger_summary(task: ScheduledTask): string
	local ttype = task.trigger_type or "schedule"
	if ttype == "webhook" then
		return `{locale.s("shell.workspace.trigger_webhook")} · {task.webhook_method or "POST"}`
	elseif ttype == "event" then
		local base = event_label_for(task.event_source)
		if task.event_filter and trim(task.event_filter) ~= "" then
			return `{base} ({trim(task.event_filter)})`
		end
		return base
	end
	local sched = task.schedule or "daily"
	local time_str = format_time_12h(task.time)
	if sched == "interval" then
		local every = task.interval_every or 30
		local unit = locale.s(if task.interval_unit == "hours" then "shell.workspace.unit_hours" else "shell.workspace.unit_minutes")
		return `{locale.s("shell.workspace.schedule_every")} {every} {unit}`
	elseif sched == "weekdays" then
		return `{locale.s("shell.workspace.cadence_weekdays")} {locale.s("shell.workspace.schedule_at")} {time_str}`
	elseif sched == "weekly" then
		local days = task.days
		local day_text = if days and #days > 0 then table.concat(days, ", ") else "Mon"
		return `{day_text} {locale.s("shell.workspace.schedule_at")} {time_str}`
	elseif sched == "monthly" then
		local day = task.day_of_month or 1
		return `{locale.s("shell.workspace.cadence_monthly")} ({day}) {locale.s("shell.workspace.schedule_at")} {time_str}`
	elseif sched == "custom_cron" then
		return `{locale.s("shell.workspace.cadence_custom_cron")}: {task.cron or "0 9 * * 1-5"}`
	end
	return `{locale.s("shell.workspace.cadence_daily")} {locale.s("shell.workspace.schedule_at")} {time_str}`
end

local function next_run_summary(task: ScheduledTask): string
	if not task.enabled then
		return locale.s("shell.workspace.automation_paused")
	end
	local ttype = task.trigger_type or "schedule"
	if ttype == "webhook" then
		return locale.s("shell.workspace.webhook_waiting")
	elseif ttype == "event" then
		return `{event_label_for(task.event_source)}`
	end
	local tz = task.timezone or "GMT"
	return `{locale.s("shell.workspace.next_run_prefix")} · {M.trigger_summary(task)} {tz}`
end

local function device_display_name(device_id: string?): string
	if not device_id or device_id == "" then
		return locale.s("shell.workspace.this_computer")
	end
	for _, d in sessions.devices:get() do
		if d.id == device_id then
			return d.name
		end
	end
	return locale.s("shell.workspace.this_computer")
end

local function model_display_name(task: ScheduledTask): string
	if task.bot_id then
		return bots.name(task.bot_id) or locale.s("shell.bots.unavailable")
	end
	local base = if task.model_label and task.model_label ~= ""
		then task.model_label
		elseif task.model and task.model ~= "" then (select(3, resolve_model_choice(task.model, task.harness)) or task.model)
		else locale.s("shell.workspace.default_model")
	if task.effort and task.effort ~= "" then
		return `{base} ({task.effort})`
	end
	return base
end

local function format_run_time(ts: number): string
	local now = os.time()
	local diff = now - ts
	if diff < 60 then
		return "Just now"
	end
	local dt = os.date("*t", ts) :: any
	local today = os.date("*t", now) :: any
	local time_str = os.date("%I:%M %p", ts) :: string
	time_str = string.gsub(time_str, "^0", "")
	if dt and today and dt.year == today.year and dt.yday == today.yday then
		return `Today {time_str}`
	end
	return `{os.date("%b %d", ts)} {time_str}`
end

local function find_task(id: string?): ScheduledTask?
	if not id then
		return nil
	end
	for _, t in tasks_store:get() do
		if t.id == id then
			return t
		end
	end
	return nil
end

function M.open_detail(id: string)
	selected_id:set(id)
	view.open_workspace("scheduled")
end

function M.open_index()
	selected_id:set(nil)
	view.open_workspace("scheduled")
end

function M.session_automation_map(): { [string]: ScheduledTask }
	local map: { [string]: ScheduledTask } = {}
	for _, t in tasks_store:get() do
		if t.thread_id and t.thread_id ~= "" then
			map[t.thread_id] = t
		end
		if t.runs then
			for _, r in t.runs do
				if r.session_id and r.session_id ~= "" and not map[r.session_id] then
					map[r.session_id] = t
				end
			end
		end
	end
	return map
end

local function open_dialog(existing: ScheduledTask?, preset: { title: string, prompt: string, cadence: string }?)
	ensure_model_catalog()
	local default_model: string? = nil
	if existing and existing.model and existing.model ~= "" then
		local val = resolve_model_choice(existing.model, existing.harness)
		default_model = val or existing.model
	else
		local cat = catalog_snapshot_peek()
		if #cat.models > 0 then
			default_model = cat.models[1].value
		end
	end
	dlg_edit_id:set(if existing then existing.id else nil)
	dlg_title:set(if existing then existing.title elseif preset then preset.title else "")
	dlg_prompt:set(if existing then existing.prompt elseif preset then preset.prompt else "")
	dlg_trigger_type:set(if existing and existing.trigger_type then existing.trigger_type else "schedule")
	dlg_schedule:set(if existing then existing.schedule elseif preset then preset.cadence else "daily")
	dlg_time:set(if existing and existing.time then existing.time else "09:00")
	dlg_days:set(if existing and existing.days and #existing.days > 0 then table.clone(existing.days) else { "Mon" })
	dlg_day_of_month:set(if existing and existing.day_of_month then existing.day_of_month else 1)
	dlg_interval_every:set(if existing and existing.interval_every then existing.interval_every else 30)
	dlg_interval_unit:set(if existing and existing.interval_unit then existing.interval_unit else "minutes")
	dlg_cron:set(if existing and existing.cron then existing.cron else "0 9 * * 1-5")
	dlg_webhook_url:set(if existing and existing.webhook_url and existing.webhook_url ~= "" then existing.webhook_url else make_webhook_url(if existing then existing.id else nil))
	dlg_webhook_method:set(if existing and existing.webhook_method then existing.webhook_method else "POST")
	dlg_webhook_secret:set(if existing and existing.webhook_secret then existing.webhook_secret else "")
	dlg_webhook_copied:set(false)
	dlg_event_source:set(if existing and existing.event_source then existing.event_source else "github_pr")
	dlg_event_filter:set(if existing and existing.event_filter then existing.event_filter else "")
	dlg_model:set(default_model)
	dlg_effort:set(if existing then existing.effort else nil)
	dlg_fast:set(if existing and existing.fast == true then true else false)
	dlg_options:set(if existing and existing.options then table.clone(existing.options) else {})
	dlg_device:set(if existing and existing.target_device then existing.target_device else "")
	dlg_bot:set(if existing then existing.bot_id or "" else "")
	dlg_conv_mode:set(if existing and existing.conversation_mode then existing.conversation_mode else "same")
	dlg_open:set(true)
end

local function save_dialog()
	local title = trim(dlg_title:peek())
	local prompt = trim(dlg_prompt:peek())
	if title == "" or prompt == "" then
		return
	end
	local edit_id = dlg_edit_id:peek()
	local model_val, harness_val, model_lbl = resolve_model_choice(dlg_model:peek())
	local effort_val = dlg_effort:peek()
	local fast_val = if dlg_fast:peek() then true else nil
	local raw_opts = dlg_options:peek()
	local opts_val = if next(raw_opts) ~= nil then table.clone(raw_opts) else nil
	local dev = dlg_device:peek()
	local target_device = if dev ~= "" then dev else nil
	local bot = if dlg_bot:peek() ~= "" then dlg_bot:peek() else nil
	local days = table.clone(dlg_days:peek())
	if #days == 0 then
		days = { "Mon" }
	end
	local out: { ScheduledTask } = {}
	local updated = false
	for _, t in tasks_store:peek() do
		if edit_id and t.id == edit_id then
			local next_task = clone_task(t)
			next_task.title = title
			next_task.prompt = prompt
			next_task.trigger_type = dlg_trigger_type:peek()
			next_task.schedule = dlg_schedule:peek()
			next_task.time = dlg_time:peek()
			next_task.days = days
			next_task.day_of_month = dlg_day_of_month:peek()
			next_task.interval_every = dlg_interval_every:peek()
			next_task.interval_unit = dlg_interval_unit:peek()
			next_task.cron = trim(dlg_cron:peek())
			next_task.timezone = t.timezone or "GMT"
			next_task.webhook_url = dlg_webhook_url:peek()
			next_task.webhook_method = dlg_webhook_method:peek()
			next_task.webhook_secret = trim(dlg_webhook_secret:peek())
			next_task.event_source = dlg_event_source:peek()
			next_task.event_filter = trim(dlg_event_filter:peek())
			next_task.model = model_val
			next_task.harness = harness_val
			next_task.model_label = model_lbl
			next_task.effort = effort_val
			next_task.fast = fast_val
			next_task.options = opts_val
			next_task.target_device = target_device
			next_task.bot_id = bot
			next_task.conversation_mode = dlg_conv_mode:peek()
			table.insert(out, next_task)
			updated = true
		else
			table.insert(out, t)
		end
	end
	if not updated then
		local new_id = `sched-{os.time()}-{math.random(1000, 9999)}`
		table.insert(out, {
			id = new_id,
			title = title,
			prompt = prompt,
			schedule = dlg_schedule:peek(),
			enabled = true,
			trigger_type = dlg_trigger_type:peek(),
			time = dlg_time:peek(),
			days = days,
			day_of_month = dlg_day_of_month:peek(),
			interval_every = dlg_interval_every:peek(),
			interval_unit = dlg_interval_unit:peek(),
			cron = trim(dlg_cron:peek()),
			timezone = "GMT",
			webhook_url = if dlg_webhook_url:peek() ~= "" then dlg_webhook_url:peek() else make_webhook_url(new_id),
			webhook_method = dlg_webhook_method:peek(),
			webhook_secret = trim(dlg_webhook_secret:peek()),
			event_source = dlg_event_source:peek(),
			event_filter = trim(dlg_event_filter:peek()),
			model = model_val,
			harness = harness_val,
			model_label = model_lbl,
			effort = effort_val,
			fast = fast_val,
			options = opts_val,
			target_device = target_device,
			bot_id = bot,
			conversation_mode = dlg_conv_mode:peek(),
			runs = {},
		})
	end
	tasks_store:set(out)
	dlg_open:set(false)
end

local function delete_task_by_id(id: string)
	local out: { ScheduledTask } = {}
	for _, t in tasks_store:peek() do
		if t.id ~= id then
			table.insert(out, t)
		end
	end
	tasks_store:set(out)
	if selected_id:peek() == id then
		selected_id:set(nil)
	end
end

local function delete_dialog()
	local edit_id = dlg_edit_id:peek()
	if not edit_id then
		return
	end
	delete_task_by_id(edit_id)
	dlg_open:set(false)
end

local function set_task_enabled(id: string, enabled: boolean)
	local out: { ScheduledTask } = {}
	for _, t in tasks_store:peek() do
		if t.id == id then
			local next_task = clone_task(t)
			next_task.enabled = enabled
			table.insert(out, next_task)
		else
			table.insert(out, t)
		end
	end
	tasks_store:set(out)
end

local function duplicate_task(task: ScheduledTask)
	local new_id = `sched-{os.time()}-{math.random(1000, 9999)}`
	local copy = clone_task(task)
	copy.id = new_id
	copy.title = `{task.title} (Copy)`
	copy.thread_id = nil
	copy.runs = {}
	copy.webhook_url = make_webhook_url(new_id)
	tasks_store:push(copy)
	selected_id:set(new_id)
end

local function session_exists(session_id: string?): boolean
	if not session_id or session_id == "" then
		return false
	end
	for _, c in sessions.now:peek().chats do
		if c.id == session_id then
			return true
		end
	end
	return false
end

local function record_run(task_id: string, session_id: string, title: string, conv_mode: string?, trigger_kind: string?, status: string?)
	local run: AutomationRun = {
		id = `run-{os.time()}-{math.random(1000, 9999)}`,
		session_id = session_id,
		title = title,
		started_at = os.time(),
		status = status or "done",
		trigger_kind = trigger_kind or "manual",
	}
	local out: { ScheduledTask } = {}
	for _, t in tasks_store:peek() do
		if t.id == task_id then
			local next_task = clone_task(t)
			local runs = if next_task.runs then table.clone(next_task.runs) else {}
			table.insert(runs, 1, run)
			next_task.runs = runs
			if (conv_mode or "same") ~= "new" then
				next_task.thread_id = session_id
			end
			table.insert(out, next_task)
		else
			table.insert(out, t)
		end
	end
	tasks_store:set(out)
end

local function run_bot_task(task: ScheduledTask, bot: string, slot: number?)
	ui.task(function()
		local chat_id = ""
		local ok, err = pcall(function()
			if slot and not ui.call("bots.claim_schedule", { id = bot, automation = task.id, slot = slot }):await() then
				return
			end
			local chat = bots.create_chat(bot, task.title)
			chat_id = chat.id
			if not slot then
				view.destination:set("home")
				route.open_session(chat.id)
			end
			chat_store().send({
				session = chat.id, text = task.prompt, cwd = chat.cwd,
				harness = chat.harness, access = "supervised", fresh = true,
			}):await()
			record_run(task.id, chat.id, task.title, "new", if slot then "schedule" else "manual", "submitted")
		end)
		if not ok then
			record_run(task.id, chat_id, task.title, "new", if slot then "schedule" else "manual", "failed")
			if not slot then
				toast.show { tone = "danger", title = locale.t("shell.bots.failed"), body = if type(err) == "string" then err else nil }
			end
		end
	end)
end

local function current_slot(task: ScheduledTask, now: number, utc: { hour: number, min: number, wday: number, day: number }): number?
	local minute = math.floor(now / 60)
	if task.schedule == "interval" then
		local interval = math.max(1, task.interval_every or 30) * (if task.interval_unit == "hours" then 60 else 1)
		return if minute % interval == 0 then minute else nil
	end
	if task.time ~= string.format("%02d:%02d", utc.hour, utc.min) then return nil end
	local cadence = task.schedule
	local due = cadence == "daily"
		or (cadence == "weekdays" and utc.wday >= 2 and utc.wday <= 6)
		or (cadence == "weekly" and table.find(task.days or { "Mon" }, DAYS_ORDER[(utc.wday + 5) % 7 + 1]) ~= nil)
		or (cadence == "monthly" and utc.day == (task.day_of_month or 1))
	return if due then minute else nil
end

local attempted_slots: { [string]: number } = {}
ui.every(15000, function()
	if sessions.state:peek() ~= "ready" or not sessions.here:peek() then return end
	local now = os.time()
	local utc = os.date("!*t", now)
	for _, task in tasks_store:peek() do
		local bot = task.bot_id
		if bot and task.enabled and (task.trigger_type or "schedule") == "schedule" and bots.available(bot) then
			local slot = current_slot(task, now, utc)
			if slot and attempted_slots[task.id] ~= slot then
				attempted_slots[task.id] = slot
				run_bot_task(task, bot, slot)
			end
		end
	end
end)

local function run_task_now(task: ScheduledTask)
	if task.bot_id then
		run_bot_task(task, task.bot_id, nil)
		return
	end
	local store = chat_store()
	local reuse = (task.conversation_mode or "same") ~= "new" and session_exists(task.thread_id)
	local session_id: string
	if reuse then
		session_id = task.thread_id :: string
		record_run(task.id, session_id, task.title, task.conversation_mode, "manual")
		view.destination:set("home")
		route.open_session(session_id)
		if store and store.send then
			store.send({
				session = session_id,
				text = task.prompt,
				model = task.model,
				harness = task.harness,
				effort = task.effort,
				fast = task.fast,
				options = task.options,
			})
		end
		return
	end

	session_id = if store and store.new_id then store.new_id() else `auto-chat-{os.time()}-{math.random(1000, 9999)}`
	record_run(task.id, session_id, task.title, task.conversation_mode, "manual")

	local raw_model = task.model
	if raw_model and task.harness and string.sub(raw_model, 1, #task.harness + 1) == `{task.harness}/` then
		raw_model = string.sub(raw_model, #task.harness + 2)
	end
	local create_req: { [string]: any } = {
		id = session_id,
		title = task.title,
		device = task.target_device or sessions.here:peek(),
		no_project = true,
	}
	if task.harness or raw_model or task.effort then
		create_req.config = {
			harness = task.harness,
			model = raw_model,
			reasoning = task.effort,
		}
	end

	local promise = sessions.create(create_req)
	if promise and promise.after then
		promise:after(function()
			view.destination:set("home")
			route.open_session(session_id)
			if store and store.send then
				store.send({
					session = session_id,
					text = task.prompt,
					fresh = true,
					model = task.model,
					harness = task.harness,
					effort = task.effort,
					fast = task.fast,
					options = task.options,
				})
			end
		end, function()
			-- Fallback if host refuses creation (e.g. offline): still open composer with prompt.
			view.destination:set("home")
			route.new_chat(view.project:peek() or "none")
			ui.after(0, function()
				if store and store.insert then
					store.insert(task.prompt)
				end
			end)
		end)
	end
end

local function filtered_tasks(): { ScheduledTask }
	local mode = filter_mode:get()
	local q = string.lower(trim(search_query:get()))
	local out: { ScheduledTask } = {}
	for _, t in tasks_store:get() do
		local mode_ok = mode == "all" or (mode == "enabled" and t.enabled) or (mode == "paused" and not t.enabled)
		local query_ok = q == "" or string.find(string.lower(t.title), q, 1, true) ~= nil or string.find(string.lower(t.prompt), q, 1, true) ~= nil
		if mode_ok and query_ok then
			table.insert(out, t)
		end
	end
	return out
end

function M.header_actions(): Node
	return ui.row {
		gap = "$space.1",
		items = "center",
		ds.IconButton {
			id = "scheduled-sidebar-filter",
			icon = "tuning",
			label = ui.t("shell.workspace.filter_scheduled"),
			size = "sm",
			tone = "quiet",
			lit = function(): boolean
				return filter_mode:get() ~= "all"
			end,
			on_click = function()
				local cur = filter_mode:peek()
				filter_mode:set(if cur == "all" then "enabled" elseif cur == "enabled" then "paused" else "all")
			end,
		},
		ds.IconButton {
			id = "scheduled-sidebar-search",
			icon = "search",
			label = ui.t("shell.workspace.search_scheduled"),
			size = "sm",
			lit = search_open,
			on_click = function()
				local next_open = not search_open:peek()
				search_open:set(next_open)
				if not next_open then
					search_query:set("")
				end
			end,
		},
	}
end

function M.navigation(): Node
	return ui.column {
		id = "scheduled-sidebar-navigation",
		w_full = true,
		shrink = 0,
		gap = "$space.1",
		ui.button {
			id = "scheduled-new-task",
			role = "button",
			label = ui.t("shell.workspace.new_task"),
			w_full = true,
			h = 30,
			px = "$space.2",
			gap = "$space.2",
			items = "center",
			justify = "start",
			rounded = "$radius.md",
			bg = "$surface.raised",
			color = "$text.primary",
			cursor = "pointer",
			hover = { bg = "$hover" },
			on_click = function()
				open_dialog(nil, nil)
			end,
			ds.Icon { name = "plus", size = 14 },
			ui.text { locale.t("shell.workspace.new_task"), text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium" },
		},
		ui.show(search_open, ui.div {
			w_full = true,
			ds.TextField {
				value = search_query,
				name = ui.t("shell.workspace.search_scheduled"),
				placeholder = function(): string return locale.s("shell.workspace.search_scheduled") end,
				size = "sm",
				clearable = true,
				escape_clears = true,
				w_full = true,
			},
		}),
		ui.div { w_full = true, h = 1, shrink = 0, bg = "$border.subtle" },
	}
end

function M.sidebar_view(): Node
	return ui.scroll {
		id = "scheduled-sidebar-content",
		w_full = true,
		grow = 1,
		min_h = 0,
		fade = { 8, 8 },
		fade_overflow = true,
		ui.column {
			w_full = true,
			px = "$space.1",
			py = "$space.1",
			gap = "$space.1",
			ui.presence(function(): string
				local list = filtered_tasks()
				local parts = { tostring(#list) }
				for _, t in list do
					table.insert(parts, `{t.id}:{t.title}:{tostring(t.enabled)}:{t.model or ""}`)
				end
				return table.concat(parts, "|")
			end, function(): Node
				local list = filtered_tasks()
				if #list == 0 then
					return ui.text {
						locale.t("shell.workspace.no_scheduled_tasks"),
						w_full = true,
						px = "$space.1",
						py = "$space.1",
						text_size = "$font.size.xs",
						line_height = "$font.line.xs",
						color = "$text.tertiary",
					}
				end
				local rows: { Node } = {}
				for _, t in list do
					local task = t
					table.insert(rows, ui.row {
						id = `scheduled-task-{task.id}`,
						w_full = true,
						gap = "$space.1",
						items = "center",
						ui.button {
							role = "button",
							label = task.title,
							grow = 1,
							min_w = 0,
							h = 30,
							px = "$space.2",
							gap = "$space.2",
							items = "center",
							justify = "start",
							rounded = "$radius.md",
							bg = "#00000000",
							color = if task.enabled then "$text.primary" else "$text.tertiary",
							cursor = "pointer",
							hover = { bg = "$hover" },
							on_click = function()
								M.open_detail(task.id)
							end,
							M.model_provider_mark(task, 14),
							ui.text { task.title, grow = 1, min_w = 0, truncate = true, text_size = "$font.size.sm", line_height = "$font.line.sm", align = "left" },
						},
						ds.IconButton {
							id = `scheduled-run-{task.id}`,
							icon = "action-play",
							label = ui.t("shell.workspace.run_now"),
							size = "sm",
							tone = "quiet",
							on_click = function()
								run_task_now(task)
							end,
						},
					})
				end
				return ui.column { w_full = true, gap = "$space.1", rows }
			end, { w_full = true }),
		},
	}
end

local function card(template: { key: string, icon: any, cadence: string }): Node
	local key = "shell.workspace.schedule_templates." .. template.key
	return ui.button {
		class = "scheduled-template",
		role = "button",
		label = locale.t(key .. ".title"),
		w_full = true,
		min_w = 0,
		min_h = 90,
		p = "$space.4",
		gap = "$space.3",
		items = "start",
		justify = "start",
		bg = "$surface.raised",
		rounded = "$radius.xl",
		border = 1,
		border_color = "$border.subtle",
		cursor = "pointer",
		hover = { bg = "$hover" },
		on_click = function()
			open_dialog(nil, {
				title = locale.s(key .. ".title"),
				prompt = locale.s(key .. ".description"),
				cadence = template.cadence,
			})
		end,
		ui.div {
			w = 32,
			h = 32,
			shrink = 0,
			items = "center",
			justify = "center",
			rounded = "$radius.md",
			bg = "$hover",
			color = "$text.secondary",
			ds.Icon { name = template.icon, size = 18 },
		},
		ui.column {
			grow = 1,
			min_w = 0,
			gap = "$space.1",
			ui.text { locale.t(key .. ".title"), text_size = "$font.size.md", line_height = "$font.line.md", weight = "$font.weight.medium", color = "$text.primary", wrap = true, align = "left" },
			ui.text { locale.t(key .. ".description"), text_size = "$font.size.sm", line_height = "$font.line.sm", color = "$text.secondary", wrap = true, align = "left" },
		},
	}
end

local function index_workspace(wide: State<boolean>, viewport: State<number>, cards: { Node }): Node
	return ui.scroll {
		w_full = true,
		h_full = true,
		min_h = 0,
		on_resize = function(size) viewport:set(size.h) end,
		ui.column {
			w_full = true,
			min_h = function(): number return viewport:get() end,
			p = "$space.6",
			items = "center",
			justify = "center",
			ui.column {
				w_full = true,
				max_w = 760,
				gap = "$space.5",
				on_resize = function(size) wide:set(size.w >= 560) end,
				ui.column {
					w_full = true,
					items = "center",
					gap = "$space.2",
					color = "$text.secondary",
					ds.Icon { name = "calendar", size = 40 },
					ui.text { locale.t("shell.workspace.schedule_a_task"), heading = 1, text_size = "$font.size.xl", line_height = "$font.line.xl", weight = "$font.weight.semibold", color = "$text.primary" },
					ui.text { locale.t("shell.workspace.schedule_detail"), w_full = true, align = "center", wrap = true, text_size = "$font.size.md", line_height = "$font.line.md", color = "$text.secondary" },
				},
				ui.column {
					id = "scheduled-workspace-tasks",
					w_full = true,
					gap = "$space.2",
					ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						ui.text { locale.t("shell.workspace.your_automations"), heading = 2, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.tertiary" },
						ds.Button {
							id = "scheduled-new-task",
							tone = "secondary",
							size = "xs",
							on_click = function()
								open_dialog(nil, nil)
							end,
							ds.Icon { name = "plus", size = 14 },
							ui.text { locale.t("shell.workspace.new_task") },
						},
					},
					ui.presence(function(): string
						local list = tasks_store:get()
						local parts = { tostring(#list) }
						for _, t in list do
							local run_count = if t.runs then #t.runs else 0
							table.insert(parts, `{t.id}:{t.title}:{tostring(t.enabled)}:{t.schedule}:{t.trigger_type or "schedule"}:{t.model or ""}:{run_count}`)
						end
						return table.concat(parts, "|")
					end, function(): Node
						local list = tasks_store:get()
						if #list == 0 then
							return ui.text {
								locale.t("shell.workspace.no_scheduled_tasks"),
								text_size = "$font.size.xs",
								line_height = "$font.line.xs",
								color = "$text.tertiary",
							}
						end
						local rows: { Node } = {}
						for _, t in list do
							local task = t
							local run_count = if task.runs then #task.runs else 0
							table.insert(rows, ui.row {
								id = `scheduled-task-{task.id}`,
								w_full = true,
								gap = "$space.2",
								items = "center",
								px = "$space.3",
								py = "$space.2",
								rounded = "$radius.lg",
								bg = "$surface.raised",
								border = 1,
								border_color = "$border.subtle",
								ui.button {
									role = "button",
									label = task.title,
									grow = 1,
									min_w = 0,
									gap = "$space.3",
									items = "center",
									justify = "start",
									bg = "#00000000",
									color = if task.enabled then "$text.primary" else "$text.tertiary",
									cursor = "pointer",
									on_click = function()
										selected_id:set(task.id)
									end,
									M.model_provider_mark(task, 16),
									ui.column {
										grow = 1,
										min_w = 0,
										gap = "$zeron.space.hair",
										ui.text { task.title, w_full = true, truncate = true, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", align = "left" },
										ui.text { M.trigger_summary(task), w_full = true, truncate = true, text_size = "$font.size.xs", line_height = "$font.line.xs", color = "$text.tertiary", align = "left" },
									},
									if run_count > 0
										then ds.Badge { tostring(run_count), tone = "neutral", shape = "pill", tabular = true }
										else nil,
								},
								ds.IconButton {
									id = `scheduled-run-{task.id}`,
									icon = "action-play",
									label = ui.t("shell.workspace.run_now"),
									size = "sm",
									tone = "quiet",
									on_click = function()
										run_task_now(task)
									end,
								},
							})
						end
						return ui.column { id = "scheduled-tasks-list", w_full = true, gap = "$space.1", rows }
					end, { w_full = true }),
				},
				ui.column {
					w_full = true,
					gap = "$space.2",
					ui.text { locale.t("shell.workspace.example_ideas"), heading = 2, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.tertiary" },
					ui.grid {
						id = "scheduled-template-grid",
						w_full = true,
						cols = function(): number return if wide:get() then 2 else 1 end,
						gap = "$space.3",
						cards,
					},
				},
			},
		},
	}
end

local function live_session_title(session_id: string, fallback: string): string
	for _, c in sessions.now:get().chats do
		if c.id == session_id and c.title and c.title ~= "" then
			return c.title
		end
	end
	return fallback
end

local DetailView = ui.component(function(props: { task_id: string }): Node
	local wide = ui.use_state(true)
	local more_open = ui.use_state(false)
	local switch_state = ui.use_state(true)

	local function current_task(): ScheduledTask?
		return find_task(props.task_id)
	end

	ui.effect(function()
		local t = current_task()
		if t and switch_state:peek() ~= t.enabled then
			switch_state:set(t.enabled)
		end
	end)

	local more_trigger = ds.IconButton {
		id = "automation-detail-more",
		icon = "more-horizontal",
		label = ui.t("common.more"),
		size = "sm",
		tone = "quiet",
		lit = more_open,
		on_click = function()
			more_open:set(not more_open:peek())
		end,
	}

	local more_menu = ui.popover(Menu.panel {
		open = more_open,
		anchor = more_trigger,
		placement = { side = "bottom", align = "end", offset = 6 },
		w = 180,
		label = locale.s("common.more"),
		build = function(): Node
			local t = find_task(props.task_id)
			return Menu.Group {
				Menu.Row {
					icon = "pen",
					label = locale.t("common.edit"),
					on_click = function()
						more_open:set(false)
						if t then
							open_dialog(t, nil)
						end
					end,
				},
				Menu.Row {
					icon = "copy",
					label = locale.t("shell.workspace.duplicate"),
					on_click = function()
						more_open:set(false)
						if t then
							duplicate_task(t)
						end
					end,
				},
				Menu.Rule {},
				Menu.Row {
					icon = "trash-bin-minimalistic",
					label = locale.t("common.delete"),
					danger = true,
					on_click = function()
						more_open:set(false)
						delete_task_by_id(props.task_id)
					end,
				},
			}
		end,
	})

	return ui.column {
		id = "automation-detail",
		w_full = true,
		h_full = true,
		min_w = 0,
		min_h = 0,
		ui.row {
			id = "automation-breadcrumb",
			w_full = true,
			h = 44,
			px = "$space.5",
			gap = "$space.2",
			items = "center",
			shrink = 0,
			border_sides = { 0, 0, 1, 0 },
			border_color = "$border.subtle",
			ds.Button {
				id = "automation-breadcrumb-back",
				tone = "secondary",
				size = "xs",
				shape = "pill",
				on_click = function()
					selected_id:set(nil)
				end,
				ui.text { locale.t("shell.workspace.automations") },
			},
			ui.text { "/", text_size = "$font.size.sm", color = "$text.tertiary" },
			ui.row {
				id = "automation-breadcrumb-current",
				gap = "$space.2",
				items = "center",
				min_w = 0,
				ui.presence(function(): string
					local t = current_task()
					return if t then `{t.harness or ""}:{t.model or ""}` else ""
				end, function(): Node
					local t = current_task()
					return if t then M.model_provider_mark(t, 16) else ui.div {}
				end),
				ui.text {
					function(): string
						local t = current_task()
						return if t then t.title else ""
					end,
					truncate = true,
					text_size = "$font.size.sm",
					line_height = "$font.line.sm",
					weight = "$font.weight.medium",
					color = "$text.primary",
				},
			},
		},
		ui.scroll {
			w_full = true,
			grow = 1,
			min_h = 0,
			fade = { 8, 8 },
			fade_overflow = true,
			ui.column {
				w_full = true,
				p = "$space.6",
				items = "center",
				ui.column {
					w_full = true,
					max_w = 780,
					gap = "$space.5",
					on_resize = function(size)
						wide:set(size.w >= 540)
					end,
					ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						gap = "$space.3",
						ui.row {
							grow = 1,
							min_w = 0,
							gap = "$space.2",
							items = "center",
							ui.text {
								function(): string
									local t = current_task()
									return if t then t.title else ""
								end,
								heading = 1,
								truncate = true,
								text_size = "$font.size.xl",
								line_height = "$font.line.xl",
								weight = "$font.weight.semibold",
								color = "$text.primary",
							},
							ds.IconButton {
								id = "automation-detail-edit",
								icon = "pen",
								label = ui.t("common.edit"),
								size = "sm",
								tone = "quiet",
								on_click = function()
									local t = find_task(props.task_id)
									if t then
										open_dialog(t, nil)
									end
								end,
							},
						},
						ui.row {
							gap = "$space.2",
							items = "center",
							shrink = 0,
							ui.div {
								id = "automation-detail-toggle",
								ds.Switch {
									value = switch_state,
									label = ui.t("shell.workspace.toggle_paused"),
									on_change = function(on: boolean)
										set_task_enabled(props.task_id, on)
									end,
								},
							},
							more_menu,
							ds.Button {
								id = "automation-detail-run",
								tone = "secondary",
								size = "sm",
								shape = "pill",
								on_click = function()
									local t = find_task(props.task_id)
									if t then
										run_task_now(t)
									end
								end,
								ds.Icon { name = "action-play-filled", size = 12 },
								ui.text { locale.t("shell.workspace.run_now") },
							},
						},
					},
					ui.column {
						w_full = true,
						gap = "$space.2",
						ui.text { locale.t("shell.workspace.settings_heading"), heading = 2, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.secondary" },
						ui.grid {
							id = "automation-detail-settings",
							w_full = true,
							cols = function(): number return if wide:get() then 2 else 1 end,
							gap = "$space.1",
							p = "$space.1",
							rounded = "$radius.xl",
							bg = "$surface.raised",
							border = 1,
							border_color = "$border.subtle",
							ui.button {
								id = "automation-detail-trigger-card",
								role = "button",
								label = ui.t("shell.workspace.trigger"),
								w_full = true,
								p = "$space.3",
								gap = "$space.3",
								items = "center",
								justify = "start",
								rounded = "$radius.lg",
								bg = "#00000000",
								cursor = "pointer",
								hover = { bg = "$hover" },
								on_click = function()
									local t = find_task(props.task_id)
									if t then
										open_dialog(t, nil)
									end
								end,
								ui.div {
									w = 32,
									h = 32,
									shrink = 0,
									rounded = "$radius.full",
									bg = "$hover",
									items = "center",
									justify = "center",
									color = "$text.secondary",
									ds.Icon {
										name = function(): any
											local t = current_task()
											local tt = if t and t.trigger_type then t.trigger_type else "schedule"
											return if tt == "webhook" then "global" elseif tt == "event" then "bell" else "clock-circle"
										end,
										size = 16,
									},
								},
								ui.column {
									grow = 1,
									min_w = 0,
									gap = "$zeron.space.hair",
									ui.text {
										function(): string
											local t = current_task()
											local tt = if t and t.trigger_type then t.trigger_type else "schedule"
											if tt == "webhook" then
												return locale.s("shell.workspace.webhook_label")
											elseif tt == "event" then
												return locale.s("shell.workspace.event_label")
											end
											return locale.s("shell.workspace.schedule_label")
										end,
										text_size = "$font.size.xs",
										line_height = "$font.line.xs",
										weight = "$font.weight.medium",
										color = "$text.tertiary",
										align = "left",
									},
									ui.text {
										function(): string
											local t = current_task()
											return if t then M.trigger_summary(t) else ""
										end,
										w_full = true,
										truncate = true,
										text_size = "$font.size.sm",
										line_height = "$font.line.sm",
										weight = "$font.weight.medium",
										color = "$text.primary",
										align = "left",
									},
								},
								ds.Icon { name = "alt-arrow-right", size = 14, color = "$text.tertiary" },
							},
							ui.button {
								id = "automation-detail-agent-card",
								role = "button",
								label = ui.t("shell.workspace.agent_label"),
								w_full = true,
								p = "$space.3",
								gap = "$space.3",
								items = "center",
								justify = "start",
								rounded = "$radius.lg",
								bg = "#00000000",
								cursor = "pointer",
								hover = { bg = "$hover" },
								on_click = function()
									local t = find_task(props.task_id)
									if t then
										open_dialog(t, nil)
									end
								end,
								ui.div {
									w = 32,
									h = 32,
									shrink = 0,
									rounded = "$radius.full",
									bg = "$hover",
									items = "center",
									justify = "center",
									ui.presence(function(): string
										local t = current_task()
										return if t then `{t.harness or ""}:{t.model or ""}` else ""
									end, function(): Node
										local t = current_task()
										return if t then M.model_provider_mark(t, 16) else ui.div {}
									end),
								},
								ui.column {
									grow = 1,
									min_w = 0,
									gap = "$zeron.space.hair",
									ui.text {
										locale.t("shell.workspace.agent_label"),
										text_size = "$font.size.xs",
										line_height = "$font.line.xs",
										weight = "$font.weight.medium",
										color = "$text.tertiary",
										align = "left",
									},
									ui.text {
										function(): string
											local t = current_task()
											if not t then
												return ""
											end
											local conv = locale.s(if t.conversation_mode == "new" then "shell.workspace.new_conversation" else "shell.workspace.same_conversation")
											return `{model_display_name(t)} · {device_display_name(t.target_device)} · {conv}`
										end,
										w_full = true,
										wrap = true,
										text_size = "$font.size.sm",
										line_height = "$font.line.sm",
										weight = "$font.weight.medium",
										color = "$text.primary",
										align = "left",
									},
								},
							},
						},
						ui.text {
							function(): string
								local t = current_task()
								return if t then next_run_summary(t) else ""
							end,
							text_size = "$font.size.xs",
							line_height = "$font.line.xs",
							color = "$text.tertiary",
						},
					},
					ui.column {
						w_full = true,
						gap = "$space.2",
						ui.row {
							w_full = true,
							items = "center",
							justify = "between",
							ui.text { locale.t("shell.workspace.instructions"), heading = 2, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.secondary" },
							ds.Button {
								id = "automation-detail-edit-instructions",
								tone = "ghost",
								size = "xs",
								on_click = function()
									local t = find_task(props.task_id)
									if t then
										open_dialog(t, nil)
									end
								end,
								ds.Icon { name = "pen", size = 12 },
								ui.text { locale.t("common.edit") },
							},
						},
						ui.div {
							w_full = true,
							p = "$space.4",
							rounded = "$radius.xl",
							bg = "$surface.raised",
							border = 1,
							border_color = "$border.subtle",
							ui.text {
								function(): string
									local t = current_task()
									return if t then t.prompt else ""
								end,
								w_full = true,
								wrap = true,
								text_size = "$font.size.md",
								line_height = "$font.line.md",
								color = "$text.primary",
							},
						},
					},
					ui.column {
						w_full = true,
						gap = "$space.2",
						ui.row {
							w_full = true,
							gap = "$space.2",
							items = "center",
							ui.text { locale.t("shell.workspace.runs_heading"), heading = 2, text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.secondary" },
							ui.text {
								function(): string
									local t = current_task()
									return tostring(if t and t.runs then #t.runs else 0)
								end,
								text_size = "$font.size.sm",
								line_height = "$font.line.sm",
								color = "$text.tertiary",
								tabular = true,
							},
						},
						ui.presence(function(): string
							local t = current_task()
							local runs = if t and t.runs then t.runs else {}
							local parts = { tostring(#runs) }
							for _, r in runs do
								table.insert(parts, `{r.id}:{r.session_id}:{r.status}:{r.title}`)
							end
							return table.concat(parts, "|")
						end, function(): Node
							local t = current_task()
							local runs = if t and t.runs then t.runs else {}
							if #runs == 0 then
								return ui.div {
									w_full = true,
									p = "$space.4",
									rounded = "$radius.xl",
									bg = "$surface.raised",
									border = 1,
									border_color = "$border.subtle",
									ui.text {
										locale.t("shell.workspace.no_runs_yet"),
										text_size = "$font.size.sm",
										line_height = "$font.line.sm",
										color = "$text.tertiary",
									},
								}
							end
							local run_rows: { Node } = {}
							for _, r in runs do
								local run = r
								local function result(): string
									if run.status == "submitted" then
										for _, chat in sessions.now:get().chats do
											if chat.id == run.session_id then return chat.status or "submitted" end
										end
									end
									return run.status
								end
								table.insert(run_rows, ui.button {
									id = `automation-run-{run.id}`,
									role = "button",
									label = run.title,
									w_full = true,
									px = "$space.3",
									py = "$space.2",
									gap = "$space.3",
									items = "center",
									justify = "start",
									rounded = "$radius.lg",
									bg = "$surface.raised",
									border = 1,
									border_color = "$border.subtle",
									cursor = "pointer",
									hover = { bg = "$hover" },
									on_click = if run.session_id == "" then nil else function()
										view.destination:set("home")
										route.open_session(run.session_id)
									end,
									ds.Icon {
										name = function()
											local status = result()
											if status == "failed" then return "close-circle" end
											if status == "done" then return "check" end
											return "clock-circle"
										end,
										size = 14,
										color = function(): string return if result() == "failed" then "$danger" else "$text.secondary" end,
									},
									ui.text {
										format_run_time(run.started_at),
										w = 120,
										shrink = 0,
										text_size = "$font.size.sm",
										line_height = "$font.line.sm",
										color = "$text.tertiary",
										align = "left",
									},
									ui.text {
										function(): string
											return live_session_title(run.session_id, run.title)
										end,
										grow = 1,
										min_w = 0,
										truncate = true,
										text_size = "$font.size.sm",
										line_height = "$font.line.sm",
										weight = "$font.weight.medium",
										color = "$text.primary",
										align = "left",
									},
									ds.Icon { name = "alt-arrow-right", size = 14, color = "$text.tertiary" },
								})
							end
							return ui.column { id = "automation-runs-list", w_full = true, gap = "$space.1", run_rows }
						end, { w_full = true }),
					},
				},
			},
		},
	}
end)

M.Workspace = ui.component(function(): Node
	local wide = ui.use_state(true)
	local viewport = ui.use_state(0)
	local cards: { Node } = {}
	for _, template in templates do
		table.insert(cards, card(template))
	end
	return ui.column {
		id = "scheduled-workspace",
		w_full = true,
		h_full = true,
		min_w = 0,
		min_h = 0,
		bg = "$zeron.inset.bg",
		border = 1,
		border_color = "$zeron.inset.edge",
		rounded = "$zeron.inset.radius",
		overflow = "hidden",
		pointer_events = "auto",
		ui.presence(function(): string
			local id = selected_id:get()
			if id and find_task(id) then
				return id
			end
			return ""
		end, function(active_id: string): Node
			if active_id ~= "" then
				return DetailView { task_id = active_id }
			end
			return index_workspace(wide, viewport, cards)
		end, { w_full = true, grow = 1, min_h = 0 }),
	}
end)

local function toggle_day(day: string)
	local current = table.clone(dlg_days:peek())
	local at = table.find(current, day)
	if at then
		if #current > 1 then
			table.remove(current, at)
		end
	else
		table.insert(current, day)
	end
	local ordered: { string } = {}
	for _, d in DAYS_ORDER do
		if table.find(current, d) then
			table.insert(ordered, d)
		end
	end
	dlg_days:set(ordered)
end

local function schedule_trigger_body(): Node
	local function cadence_options(): { Select.Option }
		local options: { Select.Option } = {}
		for _, c in CADENCES do
			if c ~= "custom_cron" or dlg_bot:get() == "" then
				table.insert(options, { value = c, label = locale.t(`shell.workspace.cadence_{c}`) })
			end
		end
		return options
	end

	local interval_options: { Select.Option } = {}
	for _, n in INTERVAL_AMOUNTS do
		table.insert(interval_options, { value = n, label = tostring(n) })
	end

	local unit_options: { Select.Option } = {
		{ value = "minutes", label = locale.t("shell.workspace.unit_minutes") },
		{ value = "hours", label = locale.t("shell.workspace.unit_hours") },
	}

	local day_buttons: { Node } = {}
	for _, day in DAYS_ORDER do
		local d = day
		local function day_active(): boolean
			return table.find(dlg_days:get(), d) ~= nil
		end
		table.insert(day_buttons, ui.button {
			id = `automation-day-{d}`,
			role = "button",
			label = d,
			pressed = day_active,
			h = 24,
			px = "$space.2",
			items = "center",
			justify = "center",
			rounded = "$radius.md",
			border = 1,
			cursor = "pointer",
			bg = function(): string
				return if day_active() then "$zeron.tone.accent.wash" else "#00000000"
			end,
			border_color = function(): string
				return if day_active() then "$zeron.tone.accent.edge" else "$border.subtle"
			end,
			color = function(): string
				return if day_active() then "$zeron.tone.accent.ink" else "$text.secondary"
			end,
			hover = { bg = "$hover", color = "$text.primary" },
			on_click = function()
				toggle_day(d)
			end,
			ui.text { d, text_size = "$font.size.xs", weight = "$font.weight.medium" },
		})
	end

	return ui.column {
		w_full = true,
		gap = "$space.2",
		ui.row {
			w_full = true,
			gap = "$space.2",
			items = "center",
			flex_wrap = true,
			ui.div {
				w = 156,
				ds.Select {
					value = dlg_schedule,
					options = cadence_options,
					name = ui.t("shell.workspace.trigger"),
					size = "sm",
					w_full = true,
				},
			},
			ui.presence(function(): string
				return dlg_schedule:get()
			end, function(sched: string): Node
				if sched == "interval" then
					return ui.row {
						gap = "$space.2",
						items = "center",
						ui.text { locale.t("shell.workspace.schedule_every"), text_size = "$font.size.sm", color = "$text.secondary" },
						ui.div {
							w = 72,
							ds.Select {
								value = dlg_interval_every,
								options = interval_options,
								name = ui.t("shell.workspace.schedule_every"),
								size = "sm",
								w_full = true,
							},
						},
						ui.div {
							w = 104,
							ds.Select {
								value = dlg_interval_unit,
								options = unit_options,
								name = ui.t("shell.workspace.unit_minutes"),
								size = "sm",
								w_full = true,
							},
						},
					}
				elseif sched == "monthly" then
					return ui.row {
						gap = "$space.2",
						items = "center",
						ui.text { locale.t("shell.workspace.schedule_on_day"), text_size = "$font.size.sm", color = "$text.secondary" },
						ui.div {
							w = 72,
							ds.Select {
								value = dlg_day_of_month,
								options = MONTH_DAY_OPTIONS,
								name = ui.t("shell.workspace.schedule_on_day"),
								size = "sm",
								w_full = true,
							},
						},
						ui.text { locale.t("shell.workspace.schedule_at"), text_size = "$font.size.sm", color = "$text.secondary" },
						ui.div {
							w = 116,
							ds.Select {
								value = dlg_time,
								options = TIME_OPTIONS,
								name = ui.t("shell.workspace.schedule_at"),
								size = "sm",
								w_full = true,
							},
						},
						ui.text { "GMT", text_size = "$font.size.xs", color = "$text.tertiary" },
					}
				elseif sched == "custom_cron" then
					return ui.div {
						grow = 1,
						min_w = 180,
						ds.TextField {
							value = dlg_cron,
							name = ui.t("shell.workspace.cron_expression"),
							placeholder = ui.t("shell.workspace.cron_placeholder"),
							size = "sm",
							w_full = true,
						},
					}
				end
				return ui.row {
					gap = "$space.2",
					items = "center",
					ui.text { locale.t("shell.workspace.schedule_at"), text_size = "$font.size.sm", color = "$text.secondary" },
					ui.div {
						w = 116,
						ds.Select {
							value = dlg_time,
							options = TIME_OPTIONS,
							name = ui.t("shell.workspace.schedule_at"),
							size = "sm",
							w_full = true,
						},
					},
					ui.text { "GMT", text_size = "$font.size.xs", color = "$text.tertiary" },
				}
			end),
		},
		ui.show(function(): boolean
			return dlg_schedule:get() == "weekly"
		end, ui.row {
			w_full = true,
			gap = "$space.1",
			flex_wrap = true,
			day_buttons,
		}),
	}
end

local function webhook_trigger_body(): Node
	local method_options: { Select.Option } = {
		{ value = "POST", label = "POST" },
		{ value = "GET", label = "GET" },
	}
	return ui.column {
		w_full = true,
		gap = "$space.2",
		ui.row {
			w_full = true,
			gap = "$space.2",
			items = "center",
			ui.div {
				w = 96,
				ds.Select {
					value = dlg_webhook_method,
					options = method_options,
					name = ui.t("shell.workspace.webhook_method"),
					size = "sm",
					w_full = true,
				},
			},
			ui.row {
				id = "automation-webhook-url",
				grow = 1,
				min_w = 0,
				h = 28,
				px = "$space.2",
				gap = "$space.2",
				items = "center",
				rounded = "$radius.md",
				bg = "$surface.base",
				border = 1,
				border_color = "$border.subtle",
				ui.text {
					dlg_webhook_url,
					grow = 1,
					min_w = 0,
					truncate = true,
					text_size = "$font.size.xs",
					color = "$text.secondary",
					font = "$font.mono",
				},
				ds.Button {
					id = "automation-webhook-copy",
					tone = "ghost",
					size = "xs",
					on_click = function()
						local url = dlg_webhook_url:peek()
						pcall(function()
							if (ui :: any).clipboard and (ui :: any).clipboard.write then
								(ui :: any).clipboard.write(url)
							end
						end)
						dlg_webhook_copied:set(true)
						ui.after(1500, function()
							dlg_webhook_copied:set(false)
						end)
					end,
					ds.Icon {
						name = function(): any
							return if dlg_webhook_copied:get() then "check" else "copy"
						end,
						size = 12,
					},
				},
			},
		},
		ds.TextField {
			value = dlg_webhook_secret,
			name = ui.t("shell.workspace.webhook_secret"),
			placeholder = ui.t("shell.workspace.webhook_secret_placeholder"),
			size = "sm",
			password = true,
			w_full = true,
		},
	}
end

local function event_trigger_body(): Node
	local source_options: { Select.Option } = {}
	for _, item in EVENT_SOURCES do
		table.insert(source_options, { value = item.value, label = locale.t(item.key) })
	end
	return ui.row {
		w_full = true,
		gap = "$space.2",
		items = "center",
		flex_wrap = true,
		ui.div {
			grow = 1,
			min_w = 200,
			ds.Select {
				value = dlg_event_source,
				options = source_options,
				name = ui.t("shell.workspace.event_source"),
				size = "sm",
				w_full = true,
			},
		},
		ui.div {
			grow = 1,
			min_w = 180,
			ds.TextField {
				value = dlg_event_filter,
				name = ui.t("shell.workspace.event_filter"),
				placeholder = ui.t("shell.workspace.event_filter_placeholder"),
				size = "sm",
				w_full = true,
			},
		},
	}
end

function M.dialogs(): Node
	return ds.Dialog {
		open = dlg_open,
		title = function(): string
			return locale.s(if dlg_edit_id:get() then "shell.workspace.edit_automation" else "shell.workspace.new_automation")
		end,
		size = "lg",
		confirm = {
			label = function(): string
				return locale.s(if dlg_edit_id:get() then "common.save" else "shell.workspace.create_automation")
			end,
			disabled = function(): boolean
				return trim(dlg_title:get()) == "" or trim(dlg_prompt:get()) == ""
					or (dlg_bot:get() ~= "" and (dlg_trigger_type:get() ~= "schedule" or dlg_schedule:get() == "custom_cron"))
			end,
			on_click = save_dialog,
		},
		build = function(): Node
			local edit_id = dlg_edit_id:get()
			local function device_options(): { Select.Option }
				local opts: { Select.Option } = {
					{ value = "", label = locale.s("shell.workspace.this_computer"), icon = "monitor" },
				}
				for _, d in sessions.devices:get() do
					table.insert(opts, {
						value = d.id,
						label = d.name,
						icon = if d.cloud then "cloud" else "laptop",
					})
				end
				return opts
			end

			local conv_options: { Select.Option } = {
				{ value = "same", label = locale.t("shell.workspace.same_conversation"), icon = "chat-round-line" },
				{ value = "new", label = locale.t("shell.workspace.new_conversation"), icon = "pen-new-square" },
			}

			local function trigger_tab(kind: "schedule" | "webhook" | "event", icon_name: any, label_key: string): Node
				local function active(): boolean
					return dlg_trigger_type:get() == kind
				end
				local function disabled(): boolean
					return kind ~= "schedule" and dlg_bot:get() ~= ""
				end
				return ui.button {
					id = `automation-trigger-{kind}`,
					role = "button",
					label = locale.t(label_key),
					pressed = active,
					disabled = disabled,
					h = 24,
					px = "$space.2",
					gap = "$space.1",
					items = "center",
					justify = "center",
					rounded = "$radius.md",
					border = 1,
					cursor = "pointer",
					dim = function(): boolean
						return disabled()
					end,
					bg = function(): string
						return if active() then "$zeron.tone.accent.wash" else "#00000000"
					end,
					border_color = function(): string
						return if active() then "$zeron.tone.accent.edge" else "#00000000"
					end,
					color = function(): string
						return if active() then "$zeron.tone.accent.ink" else "$text.secondary"
					end,
					hover = { bg = "$hover", color = "$text.primary" },
					on_click = function()
						dlg_trigger_type:set(kind)
					end,
					ds.Icon { name = icon_name, size = 13 },
					ui.text { locale.t(label_key), text_size = "$font.size.xs", weight = "$font.weight.medium" },
				}
			end

			local function config_row(id: string, label_key: string, control: Node): Node
				return ui.row {
					id = id,
					w_full = true,
					gap = "$space.3",
					items = "center",
					ui.text {
						locale.t(label_key),
						w = 88,
						shrink = 0,
						text_size = "$font.size.sm",
						line_height = "$font.line.sm",
						weight = "$font.weight.medium",
						color = "$text.secondary",
					},
					ui.div {
						grow = 1,
						min_w = 0,
						control,
					},
				}
			end

			return ui.column {
				w_full = true,
				gap = "$space.3",
				ui.row {
					w_full = true,
					gap = "$space.2",
					items = "center",
					ui.div {
						id = "automation-dlg-title",
						grow = 1,
						min_w = 0,
						ds.TextField {
							value = dlg_title,
							name = ui.t("shell.workspace.task_title"),
							placeholder = ui.t("shell.workspace.automation_title_placeholder"),
							autofocus = true,
							w_full = true,
						},
					},
					ui.show(function(): boolean
						return trim(dlg_title:get()) == ""
					end, ds.Badge { locale.t("shell.workspace.required_badge"), tone = "warning", dot = true, shape = "pill" }),
				},
				ui.show(function(): boolean
					return #bots.choices() > 0 or dlg_bot:get() ~= ""
				end, ui.div {
					id = "automation-dlg-bot",
					w_full = true,
					ds.Select {
						value = dlg_bot,
						label = locale.t("shell.bots.target"),
						options = function(): { Select.Option }
							local choices: { Select.Option } = { { value = "", label = locale.t("shell.bots.standalone") } }
							for _, bot in bots.choices() do
								table.insert(choices, { value = bot.value, label = bot.label, icon = "bot" })
							end
							local selected = dlg_bot:get()
							if selected ~= "" and not bots.name(selected) then
								table.insert(choices, { value = selected, label = locale.t("shell.bots.unavailable"), disabled = true })
							end
							return choices
						end,
						on_change = function(id: string)
							if id ~= "" then
								dlg_trigger_type:set("schedule")
								if dlg_schedule:peek() == "custom_cron" then dlg_schedule:set("daily") end
							end
						end,
						w_full = true,
					},
				}),
				ui.show(function(): boolean return dlg_bot:get() ~= "" end, ui.text {
					locale.t("shell.bots.schedule_hint"),
					text_size = "$font.size.xs",
					color = "$text.tertiary",
					wrap = true,
				}),
				ui.show(function(): boolean return dlg_bot:get() == "" end, ui.column {
					id = "automation-dlg-config",
					w_full = true,
					gap = "$space.2",
					config_row("automation-dlg-row-model", "shell.workspace.model_label", ui.div {
						id = "automation-dlg-model",
						ds.ModelPicker {
							always_expanded = true,
							model = dlg_model,
							effort = dlg_effort,
							fast = dlg_fast,
							options = dlg_options,
							harnesses = function(): { any }
								return catalog_snapshot().harnesses
							end,
							models = function(): { any }
								return catalog_snapshot().models
							end,
							loading = function(): boolean
								local store = chat_store()
								local cat = if store and store.catalog then store.catalog:get() else nil
								return type(cat) == "table" and cat.state == "loading"
							end,
							model_label = function(): string?
								if dlg_model:get() ~= nil then
									return nil
								end
								return locale.s("shell.workspace.default_model")
							end,
							placement = { side = "bottom", align = "start", offset = 6 },
						},
					}),
					config_row("automation-dlg-row-device", "shell.workspace.device", ds.Select {
						value = dlg_device,
						options = device_options,
						name = ui.t("shell.workspace.device"),
						size = "sm",
						w_full = true,
					}),
					config_row("automation-dlg-row-run-type", "shell.workspace.run_type_label", ds.Select {
						value = dlg_conv_mode,
						options = conv_options,
						name = ui.t("shell.workspace.run_type_label"),
						size = "sm",
						w_full = true,
					}),
				}),
				ui.column {
					id = "automation-dlg-trigger",
					w_full = true,
					gap = "$space.2",
					p = "$space.3",
					rounded = "$radius.xl",
					bg = "$surface.raised",
					border = 1,
					border_color = "$zeron.tone.accent.edge",
					ui.row {
						w_full = true,
						items = "center",
						justify = "between",
						gap = "$space.2",
						ui.row {
							gap = "$space.2",
							items = "center",
							ui.text { locale.t("shell.workspace.trigger"), text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.secondary" },
							ds.Badge {
								function(): string
									return locale.s(`shell.workspace.trigger_{dlg_trigger_type:get()}`)
								end,
								tone = "accent",
								dot = true,
								shape = "pill",
							},
						},
						ui.row {
							gap = "$zeron.space.hair",
							p = "$zeron.space.hair",
							items = "center",
							rounded = "$radius.lg",
							bg = "$surface.base",
							border = 1,
							border_color = "$border.subtle",
							trigger_tab("schedule", "clock-circle", "shell.workspace.trigger_schedule"),
							trigger_tab("webhook", "global", "shell.workspace.trigger_webhook"),
							trigger_tab("event", "bell", "shell.workspace.trigger_event"),
						},
					},
					ui.presence(function(): string
						return dlg_trigger_type:get()
					end, function(tt: string): Node
						if tt == "webhook" then
							return webhook_trigger_body()
						elseif tt == "event" then
							return event_trigger_body()
						end
						return schedule_trigger_body()
					end, { w_full = true }),
				},
				ui.column {
					w_full = true,
					gap = "$space.2",
					ui.row {
						w_full = true,
						gap = "$space.2",
						items = "center",
						ui.text { locale.t("shell.workspace.instructions"), text_size = "$font.size.sm", line_height = "$font.line.sm", weight = "$font.weight.medium", color = "$text.secondary" },
						ui.show(function(): boolean
							return trim(dlg_prompt:get()) == ""
						end, ds.Badge { locale.t("shell.workspace.required_badge"), tone = "warning", dot = true, shape = "pill" }),
					},
					ui.div {
						id = "automation-dlg-instructions",
						w_full = true,
						ds.TextArea {
							value = dlg_prompt,
							name = ui.t("shell.workspace.instructions"),
							placeholder = ui.t("shell.workspace.instructions_placeholder"),
							rows = 4,
							max_rows = 8,
							w_full = true,
						},
					},
				},
				if edit_id
					then ui.row {
						w_full = true,
						gap = "$space.2",
						ds.Button {
							tone = "secondary",
							size = "xs",
							on_click = function()
								local t = find_task(edit_id)
								if t then
									set_task_enabled(edit_id, not t.enabled)
								end
								dlg_open:set(false)
							end,
							ui.text { locale.t("shell.workspace.toggle_paused") },
						},
						ds.Button {
							tone = "danger",
							size = "xs",
							on_click = delete_dialog,
							ui.text { locale.t("common.delete") },
						},
					}
					else nil,
			}
		end,
	}
end

return M
