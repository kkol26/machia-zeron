-- The rail's usage limits, with provider tabs styled like the model picker.

local ds = require("@ds")
local Menu = require("@ds/menu")
local control = require("@ds/control")
local context_usage = require("@ds/context_usage")
local progress = require("@ds/progress")
local locale = require("@ds/locale")
local route = require("@app/screens/shell/route")
local view = require("@app/screens/shell/view")
local agents = require("@account/agents")

local M = {}

type ActiveProvider = { agent: agents.Agent, account: agents.Account }

local function providers(): { ActiveProvider }
	local out: { ActiveProvider } = {}
	local now = agents.now:get()
	if now.state ~= "ready" then
		return out
	end
	for _, agent in now.list do
		if not agent.enabled then
			continue
		end
		for _, acc in agent.accounts do
			if acc.active and not (acc :: any).key then
				table.insert(out, { agent = agent, account = acc })
				break
			end
		end
	end
	return out
end

local function format_reset(at: number?): string
	local now = os.time()
	if not at or at <= now then
		return locale.s("shell.workspace.usage_reset_unavailable")
	end
	local minutes = math.floor((at - now) / 60)
	if minutes >= 1440 then
		return locale.s("shell.workspace.usage_resets_days", {
			d = math.floor(minutes / 1440),
			h = math.floor(minutes / 60) % 24,
		})
	elseif minutes >= 60 then
		return locale.s("shell.workspace.usage_resets_hours", {
			h = math.floor(minutes / 60),
			m = string.format("%02d", minutes % 60),
		})
	end
	return locale.s("shell.workspace.usage_resets_minutes", { m = minutes })
end

local function window_block(label_key: string, used: () -> number, resets_at: () -> number?): Node
	local label = locale.t(label_key)
	local function remaining(): number
		return math.clamp(1 - used(), 0, 1)
	end
	return ui.column {
		w_full = true,
		gap = "$zeron.space.tight",
		ui.row {
			w_full = true,
			justify = "between",
			items = "center",
			gap = "$space.2",
			ui.text { label, text_size = "$font.size.sm", weight = "$font.weight.medium", color = "$text.primary" },
			ui.text {
				function(): string
					return locale.s("shell.workspace.usage_left", { n = math.floor(remaining() * 100 + 0.5) })
				end,
				text_size = "$font.size.sm",
				tabular = true,
				color = function(): string
					local fraction = used()
					return if fraction >= 0.8 then context_usage.usage_ink(fraction) else "$text.secondary"
				end,
			},
		},
		ds.ProgressBar {
			value = remaining,
			label = label,
			size = "thin",
			w_full = true,
			tone = function(): progress.Tone
				local fraction = used()
				return if fraction >= 0.95 then "danger" elseif fraction >= 0.8 then "warning" else "accent"
			end,
		},
		ui.text {
			function(): string
				return format_reset(resets_at())
			end,
			text_size = "$font.size.xs",
			color = "$text.tertiary",
		},
	}
end

local function provider_detail(id: string, entry: State<ActiveProvider>): Node
	local function account(): agents.Account
		return entry:get().account
	end
	return ui.column {
		id = `usage-provider-detail-{id}`,
		w_full = true,
		p = "$space.3",
		gap = "$space.3",
		ui.row {
			w_full = true,
			gap = "$space.2",
			items = "center",
			ui.text {
				function(): string
					return entry:get().agent.name
				end,
				grow = 1,
				min_w = 0,
				truncate = true,
				text_size = "$font.size.md",
				weight = "$font.weight.medium",
				color = "$text.primary",
			},
			ui.show(function(): boolean
				local plan = account().plan
				return plan ~= nil and plan ~= ""
			end, ui.text {
				function(): string
					return account().plan or ""
				end,
				shrink = 1,
				max_w = 160,
				truncate = true,
				text_size = "$font.size.sm",
				color = "$text.secondary",
			}),
			ui.show(function(): boolean
				local acc = account()
				return (not acc.plan or acc.plan == "") and acc.email ~= nil and acc.email ~= ""
			end, ds.PrivateText {
				function(): string
					return account().email or ""
				end,
				reveal = false,
				shrink = 1,
				max_w = 160,
				truncate = true,
				text_size = "$font.size.sm",
				color = "$text.tertiary",
			}),
		},
		window_block("shell.workspace.usage_session", function(): number
			return account().session or 0
		end, function(): number?
			return account().session_resets
		end),
		window_block("shell.workspace.usage_weekly", function(): number
			return account().week or 0
		end, function(): number?
			return account().week_resets
		end),
	}
end

local UsageMenu = ui.component(function(): Node
	local picked = ui.use_state(nil :: string?)
	local entries = ui.computed(providers)
	local active = ui.computed(function(): { ActiveProvider }
		local list = entries:get()
		local id = picked:get()
		for _, entry in list do
			if entry.agent.id == id then
				return { entry }
			end
		end
		return if list[1] then { list[1] } else {}
	end)
	local function has_providers(): boolean
		return #entries:get() > 0
	end
	local function loading(): boolean
		return agents.now:get().state == "looking"
	end
	local function key(entry: ActiveProvider): string
		return entry.agent.id
	end

	return ui.column {
		id = "usage-limits-panel",
		w_full = true,
		gap = 0,
		ui.show(has_providers, ui.column {
			w_full = true,
			relative = true,
			ui.div { absolute = true, left = 0, right = 0, bottom = 0, h = 1, bg = "$border.subtle", pointer_events = "none" },
			ui.scroll_x {
				w_full = true,
				h = 40,
				fade_x = { 20, 20 },
				fade_overflow = true,
				wheel_across = true,
				ui.row {
					h = 40,
					px = "$space.1",
					pt = "$space.1",
					gap = "$zeron.space.hair",
					role = "tablist",
					label = locale.t("shell.workspace.usage_limits"),
					ui.each(entries, function(entry: ActiveProvider): Node
						local agent = entry.agent
						local function selected(): boolean
							local current = active:get()[1]
							return current ~= nil and current.agent.id == agent.id
						end
						return ui.button {
							id = `usage-provider-{agent.id}`,
							label = agent.name,
							tooltip = ds.Tooltip { agent.name },
							role = "tab",
							selected = selected,
							w = 32,
							h = 32,
							shrink = 0,
							relative = true,
							items = "center",
							justify = "center",
							rounded = "$zeron.icon_button.radius",
							bg = "#00000000",
							color = function(): string
								return if selected() then "$text.primary" else "$text.tertiary"
							end,
							hover = { bg = "$hover", color = "$text.primary" },
							active = { bg = "$pressed" },
							focus = control.ring,
							on_click = function()
								picked:set(agent.id)
							end,
							ds.AgentMark {
								label = agent.name,
								mark = agent.mark,
								icon = (agent :: any).icon,
								seed = agent.id,
								size = 16,
								bare = true,
							},
							ui.show(selected, function(): Node
								return ui.div {
									absolute = true,
									left = 8,
									right = 8,
									bottom = -4,
									h = 2,
									rounded = "$radius.full",
									bg = "$accent",
									pointer_events = "none",
								}
							end),
						}
					end, { key = key }),
				},
			},
		}),
		ui.each(active, function(entry: ActiveProvider, _index: number, row: State<ActiveProvider>): Node
			return provider_detail(entry.agent.id, row)
		end, { key = key }),
		ui.show(function(): boolean
			return not has_providers()
		end, ui.column {
			w_full = true,
			p = "$space.3",
			gap = "$space.2",
			ui.text { locale.t("shell.workspace.usage_limits"), text_size = "$font.size.md", weight = "$font.weight.medium" },
			ui.text {
				function(): string
					local state = agents.now:get().state
					local message = if state == "looking" then "usage_loading" elseif state == "ready" then "usage_empty" else "usage_unavailable"
					return locale.s(`shell.workspace.{message}`)
				end,
				text_size = "$font.size.sm",
				color = "$text.secondary",
				wrap = true,
			},
		}),
		Menu.Rule {},
		Menu.Group {
			ui.presence(loading, function(is_loading: boolean): Node
				return Menu.Row {
					id = "usage-refresh",
					icon = "refresh",
					label = locale.t("shell.workspace.refresh_usage"),
					role = "button",
					disabled = is_loading,
					on_click = agents.load,
				}
			end, { w_full = true }),
			Menu.Row {
				id = "usage-provider-settings",
				icon = "widget",
				label = locale.t("shell.workspace.open_provider_settings"),
				role = "button",
				on_click = function()
					view.usage_open:set(false)
					route.settings("providers")
				end,
			},
		},
	}
end)

function M.Control(control_size: number, icon_size: number, side: ("right" | "top")?): Node
	local open = view.usage_open
	local placement_side = side or "top"
	local trigger = ds.IconButton {
		id = "shell-usage",
		label = ui.t("shell.workspace.usage_limits"),
		tooltip_side = placement_side,
		w = control_size,
		h = control_size,
		tone = "quiet",
		lit = open,
		expanded = function(): boolean
			return open:get()
		end,
		on_click = function()
			local opening = not open:peek()
			open:set(opening)
			if opening then
				agents.load()
			end
		end,
		ds.Icon { name = "gauge", size = icon_size },
	}
	return ui.popover(Menu.panel {
		open = open,
		anchor = trigger,
		placement = { side = placement_side, align = "end", offset = 6 },
		w = 300,
		label = locale.s("shell.workspace.usage_limits"),
		build = function(): Node
			return UsageMenu {}
		end,
	})
end

return M
