--!strict
-- Settings → Plugins: the plugins on one of your computers, this one first.
-- The gallery's Plugins example (demos/example_plugins.luau) with real
-- data: installed and created-by-you filters, with a searchable grid of
-- cards. Each card follows its plugin as the
-- list changes, and its controls swap only when what it can do
-- does: a switch once you've allowed it; Review while it waits for you;
-- the folder when it can't load.
--
-- Plugins are per device (what each runs, what each allowed), so the page
-- has Providers' device choice at its title's end (screens/settings/
-- devices `picker`): another device's plugins are listed, allowed, turned
-- on or off, installed (from a link, or a file here sent there), updated
-- and removed there, the engine carrying each call (`targetDeviceId`,
-- src/plugins/remote.rs). What's this device's alone isn't offered there:
-- a plugin's settings (its windows here read them) and its folder. A
-- device that's away says so in place of its list.
--
-- Allowing happens in a window of its own (screens/plugins/consent),
-- never here: this page runs beside plugins and your template, which
-- must not be able to allow anything themselves.
--
-- Someone else's plugins come in by Install… (a link: a package, a GitHub
-- release, a git repository; or a .zeron-plugin file on this computer):
-- the engine checks the signature, then it waits for the consent window
-- like any other. Each one's source is checked for a newer version as the
-- page opens on a device (the engine checks every few hours too); a row
-- with one says what it changes in what the plugin asks and has Update.

local ds = require("@ds")
local sessions = require("@account/sessions")
local state = require("@app/screens/plugins/state")
local words = require("@app/screens/plugins/words")
local plugin_settings = require("@app/screens/plugins/settings")
local devices_page = require("@app/screens/settings/devices")
local visits = require("@app/screens/settings/visits")
local SearchField = require("@ds/search_field")
local Menu = require("@ds/menu")
local Skeleton = require("@ds/skeleton")
local SidebarHeader = require("@ds/sidebar_header")

local M = {}
local sidebar_width = ui.persist("plugins_sidebar_width", 344)
M.NavigationWidth = sidebar_width

local tab = ui.state("plugins_tab", "installed")
local query = ui.state("plugins_query", "")
local nav_search_open = ui.state("plugins_nav_search_open", false)
local nav_query = ui.state("plugins_nav_query", "")
local sidebar_section = ui.state("plugins_sidebar_section", "plugins")
local sidebar_plugin = ui.state("plugins_sidebar_plugin", nil :: string?)
local settings_plugin = ui.state("plugins_settings_selected", nil :: string?)
local sidebar_value = ui.computed(function(): string
	local id = sidebar_plugin:get()
	return if id then `plugin:{id}` else sidebar_section:get()
end)
local add_open = ui.state("plugins_add_open", false)
-- The plugin Remove was asked of, and its device (nil: this one), kept as
-- the dialog opened.
local removing = ui.state("plugins_removing", nil :: string?)
local removing_on = ui.state("plugins_removing_on", nil :: string?)
local removing_open = ui.state("plugins_removing_open", false)
local naming = ui.state("plugins_naming", false)
local new_name = ui.state("plugins_new_name", "")
local installing = ui.state("plugins_installing", false)
local install_link = ui.state("plugins_install_link", "")
-- An install on its way: the dialog stays open, its Install spinning,
-- until it's done (closed) or fails (kept, to try again).
local install_busy = ui.state("plugins_install_busy", false)
local updating = ui.state("plugins_updating", nil :: string?)
-- When each device last had its sources checked (by its id; "" this one):
-- at most every ten minutes, so reloads, quick visits and switching back
-- and forth don't.
local checked_at = ui.state("plugins_checked_at", {} :: { [string]: number })

-- The device shown: another's id, or nil (this one).
local function device(): string?
	return state.device()
end

local function shown_device(): sessions.Device?
	local id = device()
	for _, d in sessions.devices:get() or {} do
		if (id and d.id == id) or (not id and d.here) then
			return d
		end
	end
	return nil
end

-- Its name, for a sentence (in the locale shown: read where it's drawn).
local function device_name(): string
	local d = shown_device()
	if d == nil or d.here then
		return ui.t("settings.providers.this_mac"):get()
	end
	return d.name
end

-- Another device shown that's away (its presence says so, or it couldn't
-- be reached).
local function away(): boolean
	if not device() then
		return false
	end
	local d = shown_device()
	return state.remote:get().state == "offline" or (d ~= nil and d.online == false)
end

-- (As a row is built: read once, not followed. Rows are keyed by device.)
local function device_now(): string?
	local d = state.remote:peek().device
	return if type(d) == "string" and d ~= "" then d else nil
end

local function choose(id: string)
	local here = false
	for _, d in sessions.now:peek().devices or {} do
		if d.id == id then
			here = d.here
		end
	end
	state.target(if here then nil else id)
end

-- (Its name read as the dialog opens, in the locale then.)
local function package_filter(): { any }
	return { { ui.t("plugins.page.package_filter"):get(), { "zeron-plugin" } } }
end

-- What went wrong asking the host, said once: a device that couldn't be
-- reached says so by its name.
local function failed(title: string | Message): (err: any) -> ()
	local where = device_name()
	return function(err: any)
		local message = if type(err) == "table" and err.message then tostring(err.message) else nil
		ds.toast.show {
			title = title,
			body = if message == "offline" then ui.t("plugins.page.cant_reach", { device = where }) elseif message then words.failure(message) else nil,
			tone = "warning",
		}
	end
end

-- An install or update's outcome: someone else's waiting says so with its
-- own notice (screens/plugins/waiting); otherwise a word.
-- (`plain` its key without a version, `versioned` with one.)
local function settled(plain: string, versioned: string): (done: any) -> ()
	return function(done: any)
		if type(done) ~= "table" or type(done.plugin) ~= "table" then
			return
		end
		if done.waiting then
			return
		end
		local name = done.plugin.name or done.plugin.id
		local version = if type(done.plugin.version) == "string" and done.plugin.version ~= "" then done.plugin.version else nil
		ds.toast.show {
			title = if version then ui.t(versioned, { name = name, version = version }) else ui.t(plain, { name = name }),
			tone = "success",
		}
	end
end

local function install(from: { path: string?, url: string?, device: string? })
	local p: any = state.install(from)
	if p == nil then
		installing:set(false)
		return
	end
	install_busy:set(true)
	p:after(function(done: any)
		install_busy:set(false)
		installing:set(false)
		install_link:set("")
		settled("plugins.page.installed_toast", "plugins.page.installed_toast_version")(done)
	end, function(err: any)
		install_busy:set(false)
		failed(ui.t("plugins.page.couldnt_install"))(err)
	end)
end

-- Install's file: a .zeron-plugin on this computer, installed with the
-- dialog open as a link is, here or on the device shown (sent there).
local function choose_file()
	if install_busy:peek() then
		return
	end
	ui.task(function()
		local files = ui.open_files({ title = ui.t("plugins.page.install_title"):get(), filters = package_filter() }):await()
		local file = files and files[1]
		if file then
			install { path = file.path, device = device() }
		end
	end)
end

local function update(id: string, name: string)
	updating:set(id)
	local p: any = state.update(id, device())
	if p == nil then
		updating:set(nil)
		return
	end
	p:after(function(done: any)
		updating:set(nil)
		settled("plugins.page.updated_toast", "plugins.page.updated_toast_version")(done)
	end, function(err: any)
		updating:set(nil)
		failed(ui.t("plugins.page.couldnt_update", { name = name }))(err)
	end)
end

-- Each device's sources checked as it's shown, at most every ten minutes.
local function check_updates()
	local at = checked_at:peek()
	local on = device_now()
	local key = on or ""
	if os.time() - (at[key] or 0) <= 600 then
		return
	end
	local next = table.clone(at)
	next[key] = os.time()
	checked_at:set(next)
	local ok, p: any = pcall(state.check_updates, on)
	if ok and p ~= nil then
		p:after(function(_: any) end, function(_: any) end)
	end
end

local function belongs(p: state.Item, which: string): boolean
	if which == "builtin" then
		return p.builtin == true
	elseif which == "yours" then
		return p.own == true or p.author.kind == "you"
	end
	return true
end

local function matches(p: state.Item, q: string): boolean
	if q == "" then
		return true
	end
	local hay = string.lower(`{p.name} {p.description or ""} {words.author(p)}`)
	return string.find(hay, q, 1, true) ~= nil
end

-- The plugins the tab holds that the search finds, on the device shown.
local found = ui.computed(function(): { state.Item }
	local q = string.lower(query:get())
	local which = tab:get()
	local out: { state.Item } = {}
	for _, p in state.shown:get() do
		if belongs(p, which) and matches(p, q) then
			table.insert(out, p)
		end
	end
	return out
end)

-- (Another device's while its list isn't known, away or still coming: a
-- dash, never a 0 that says it has none.)
local function count(which: string): () -> string
	return function(): string
		if device() and (away() or state.remote:get().state ~= "ready") then
			return "–"
		end
		local n = 0
		for _, p in state.shown:get() do
			if belongs(p, which) then
				n += 1
			end
		end
		return tostring(n)
	end
end

-- What a row ends with, by what the plugin can do now.
local function kind(p: state.Item): string
	if p.failed then
		return "broken"
	elseif p.status == "off" and #(p.ask or {}) > 0 then
		-- Declined ("Not now"): reviewed again from here.
		return "review"
	elseif p.status == "on" or p.status == "off" then
		return "switch"
	elseif p.status == "pending" or p.status == "tampered" then
		return "review"
	end
	return "broken"
end

-- How long a switch's knob takes to land (ds/switch: a 180 ms fill, its
-- spring a little longer).
local SETTLE_MS = 260

-- (A row is built for one device: the rows are keyed by it, so a switch of
-- device builds them again. `on` is that device, nil for this one.)
local Control = ui.component(function(props: { now: State<any>, on: string? }): Node
	local now, on_device = props.now, props.on
	local on = ui.use_state(now:peek().status == "on")
	ui.effect(function()
		local want = now:get().status == "on"
		if on:peek() ~= want then
			on:set(want)
		end
	end)
	local function remove()
		removing:set(now:peek().id)
		removing_on:set(on_device)
		removing_open:set(true)
	end
	return ui.row {
		gap = "$space.2",
		items = "center",
		-- Its settings, when it's on here and has some: their page. (Its room
		-- kept on every row, empty where there are none, so the versions line
		-- up. Another device's plugins' settings are that device's.)
		ui.div {
			w = function(): number
				return (ui.theme.get("zeron.icon_button.sm") :: number?) or 22
			end,
			shrink = 0,
			ui.show(function(): boolean
				return on_device == nil and plugin_settings.has(now:get().id)
			end, ds.IconButton {
			icon = "settings-minimalistic",
			label = function(): string
				return ui.t("plugins.page.settings_of", { name = now:get().name }):get()
			end,
			size = "sm",
			tone = "quiet",
			hook = false,
			on_click = function()
				plugin_settings.open(now:peek().id)
			end,
		}),
		},
		ui.switch(function(): string
			return kind(now:get())
		end, {
			switch = ds.Switch {
				value = on,
				label = function(): string
					return now:get().name
				end,
				-- (Asked once the knob has landed: turning a plugin on or off
				-- reloads the window's scripts to load or drop it, which
				-- rebuilds this switch already in place, cutting its slide.)
				on_change = function(value: boolean)
					local id, name = now:peek().id, now:peek().name
					ui.after(SETTLE_MS, function()
						if on:peek() ~= value then
							return
						end
						local p: any = state.set_off(id, not value, on_device)
						if p ~= nil then
							-- (Not done, as on a device out of reach: back as it is.)
							p:after(function(_: any) end, function(err: any)
								on:set(now:peek().status == "on")
								failed(ui.t("plugins.page.couldnt_switch", { name = name }))(err)
							end)
						end
					end)
				end,
			},
			review = ds.Button {
				tone = "accent",
				size = "sm",
				on_click = function()
					state.review(now:peek().id, on_device, if on_device then device_name() else nil)
				end,
				ui.t("plugins.page.review"),
			},
			-- (Its folder is on its device: here, shown; elsewhere, its words
			-- say what's wrong.)
			broken = if on_device == nil
				then ds.Button {
					tone = "secondary",
					size = "sm",
					on_click = function()
						state.open_folder(now:peek().id)
					end,
					ui.t("plugins.page.show_folder"),
				}
				else ui.div {},
		}),
		-- (Zeron's own are turned off, never removed: their button is there,
		-- off, so every row's controls line up.)
		ds.IconButton {
			icon = "trash-bin-minimalistic",
			label = function(): string
				local name = now:get().name
				return if now:get().builtin
					then ui.t("plugins.page.builtin", { name = name }):get()
					else ui.t("plugins.page.remove_named", { name = name }):get()
			end,
			size = "sm",
			tone = "quiet",
			hook = false,
			disabled = function(): boolean
				return now:get().builtin == true
			end,
			on_click = function()
				if not now:peek().builtin then
					remove()
				end
			end,
		},
	}
end)

-- Update, at the end of the line saying what it changes: link-like (the
-- markdown link's underline, the accent under the pointer), so the row's
-- control and its version stay where every other row has them.
local UpdateLink = ui.component(function(props: { now: State<any> }): Node
	local now = props.now
	local function busy(): boolean
		return updating:get() == now:get().id
	end
	return ui.show(function(): boolean
		local it: any = now:get()
		return type(it.update) == "table" and it.update.refused == nil and not it.builtin and kind(it) ~= "broken"
	end, ui.row {
		role = "button",
		label = ui.t("plugins.page.update"),
		focusable = function(): boolean
			return not busy()
		end,
		disabled = busy,
		shrink = 0,
		cursor = "pointer",
		color = "$text.primary",
		hover = { color = "$accent" },
		on_click = function()
			if not busy() then
				update(now:peek().id, now:peek().name)
			end
		end,
		ui.text {
			function(): string
				return if busy() then ui.t("plugins.page.updating"):get() else ui.t("plugins.page.update"):get()
			end,
			text_size = "$font.size.sm",
			line_height = "$font.line.sm",
			weight = "$font.weight.medium",
			underline = true,
			underline_offset = 4,
		},
	})
end)

local function row(p: state.Item, _i: number, now: State<any>): Node
	return ds.Settings.Row {
		label = function(): string
			return now:get().name
		end,
		description = function(): string
			local it = now:get()
			-- (The host's words: where it was placed and couldn't show, or
			-- what this template doesn't have.)
			local problem = (it :: any).problem
			if type(problem) == "string" and problem ~= "" and it.status == "on" then
				return problem
			end
			return words.about(it)
		end,
		-- Who made it, on its own line.
		byline = function(): string
			return words.author(now:get())
		end,
		-- (Its icon from its device: the listing carries it.)
		lead = words.tile(p, 32),
		-- (Zeron's own: what it's allowed, wrapped on a line of its own.)
		-- (Someone else's: a newer version found where it came from.)
		detail = function(): string?
			local it = now:get()
			return words.grants(it) or words.update(it)
		end,
		detail_action = UpdateLink { now = now },
		truncate = true,
		-- Its version, centred on the row beside its controls; before it,
		-- Unverified for one whose maker Zeron can't vouch for.
		control = ui.row {
			gap = "$space.3",
			items = "center",
			ui.show(function(): boolean
				return words.unverified(now:get())
			end, ds.Badge { ui.t("plugins.words.unverified"), tone = "warning", class = "plugin-unverified" }),
			ds.Badge {
				function(): string
					return now:get().version
				end,
				tone = "neutral",
				tabular = true,
			},
			Control { now = now, on = device_now() },
		},
	}
end

-- What a tab says with no plugins at all: here, the folder they go in;
-- on another device, a link to install one from.
local function none(which: string): Node
	local title = if which == "yours" then ui.t("plugins.page.none_yours") else ui.t("plugins.page.none")
	return ui.switch(function(): string
		return if device() then "elsewhere" else "here"
	end, {
		here = ds.EmptyState {
			icon = "widget",
			title = title,
			body = ui.t("plugins.page.none_body"),
			size = "sm",
			action = {
				label = ui.t("plugins.page.show_plugins_folder"),
				on_click = function()
					state.open_folder(nil)
				end,
			},
		},
		elsewhere = ds.EmptyState {
			icon = "widget",
			title = title,
			body = ui.t("plugins.page.none_body_device"),
			size = "sm",
			action = {
				label = ui.t("plugins.page.install_link"),
				on_click = function()
					installing:set(true)
				end,
			},
		},
	})
end

-- Another device that's away: its name, and a way to look again.
local function away_notice(): Node
	return ds.Callout {
		tone = "neutral",
		icon = "wifi-off",
		title = function(): string
			return ui.t("plugins.page.device_offline_title", { device = device_name() }):get()
		end,
		body = ui.t("plugins.page.device_offline_body"),
		action = {
			label = ui.t("plugins.page.try_again"),
			on_click = function()
				local d = device()
				if d then
					state.target(d)
				end
			end,
		},
	}
end

local function dialogs(): { Node }
	return {
		ds.Dialog {
			open = removing_open,
			title = ui.t("plugins.page.remove_title"),
			body = function(): string
				return if removing_on:get()
					then ui.t("plugins.page.remove_body_device", { device = device_name() }):get()
					else ui.t("plugins.page.remove_body"):get()
			end,
			tone = "danger",
			confirm = {
				label = ui.t("common.remove"),
				on_click = function()
					local id, on = removing:peek(), removing_on:peek()
					removing:set(nil)
					if id then
						local p: any = state.remove(id, on)
						if p ~= nil then
							p:after(function(_: any) end, failed(ui.t("plugins.page.couldnt_remove")))
						end
					end
				end,
			},
		},
		ds.Dialog {
			open = naming,
			title = ui.t("plugins.page.new_title"),
			body = ui.t("plugins.page.new_body"),
			size = "sm",
			confirm = {
				label = ui.t("plugins.page.make_it"),
				on_click = function()
					local name = string.match(new_name:peek(), "^%s*(.-)%s*$") or ""
					if name ~= "" then
						state.new_plugin(name)
						tab:set("yours")
					end
				end,
			},
			ds.TextField {
				value = new_name,
				label = ui.t("plugins.page.name"),
				placeholder = ui.t("plugins.page.name_placeholder"),
				select_on_focus = true,
				w_full = true,
			},
		},
		-- Install…: a link, or a file on this computer, on any device.
		ds.Dialog {
			open = installing,
			title = function(): string
				return if device()
					then ui.t("plugins.page.install_dialog_title_device", { device = device_name() }):get()
					else ui.t("plugins.page.install_dialog_title"):get()
			end,
			body = function(): string
				return if device() then ui.t("plugins.page.install_dialog_body_device"):get() else ui.t("plugins.page.install_dialog_body"):get()
			end,
			size = "sm",
			confirm = {
				label = ui.t("plugins.page.install"),
				keep_open = true,
				busy = function(): boolean
					return install_busy:get()
				end,
				on_click = function()
					local link = string.match(install_link:peek(), "^%s*(.-)%s*$") or ""
					if link ~= "" then
						install { url = link, device = device() }
					end
				end,
			},
			ds.TextField {
				value = install_link,
				label = ui.t("plugins.page.link"),
				placeholder = "github.com/owner/plugin",
				select_on_focus = true,
				w_full = true,
			},
			ds.Button {
				id = "plugins-choose-file",
				tone = "secondary",
				size = "sm",
				disabled = function(): boolean
					return install_busy:get()
				end,
				on_click = choose_file,
				ui.t("plugins.page.choose_file"),
			},
		},
	}
end

local function status_now(): string
	if device() then
		if away() then
			return "away"
		end
		return if state.remote:get().state == "ready" then "ready" else "loading"
	end
	return state.now:get().state
end

local function select_plugin(id: string)
	ui.batch(function()
		sidebar_section:set("plugins")
		sidebar_plugin:set(id)
	end)
end

local function navigation_items(): { any }
	-- The navigation list is stored in computed state. Translate labels
	-- before publishing it, and pass icon data for Settings.Nav to render.
	local out: { any } = {
		{ value = "plugins", label = ui.t("plugins.page.title"):get(), icon = "plug-circle" },
		{ value = "skills", label = ui.t("plugins.page.skills"):get(), icon = "magic-stick" },
		{ value = "mcp", label = ui.t("settings.mcp.title"):get(), icon = "remote-server" },
		{ heading = ui.t("plugins.page.installed"):get() },
	}
	local q = string.lower(nav_query:get())
	for _, plugin in state.shown:get() do
		if matches(plugin, q) then
			table.insert(out, {
				value = `plugin:{plugin.id}`,
				label = plugin.name,
				tile = { label = plugin.name, svg = plugin.icon_svg, hue = words.hue(plugin.id) },
				class = "settings-nav-row",
			})
		end
	end
	return out
end

function M.Navigation(props: any): Node
	return ds.Settings.Nav {
		card = props.card,
		value = sidebar_value,
		width = sidebar_width,
		min_w = props.min_w,
		max_w = props.max_w,
		top = props.top,
		items = navigation_items,
		head = ui.column {
			w_full = true,
			gap = "$space.2",
			SidebarHeader {
				id = "customize-sidebar-heading",
				title = ui.t("plugins.page.customize"),
				action = ds.IconButton {
					icon = "search",
					label = ui.t("plugins.page.search_installed"),
					size = "sm",
					lit = nav_search_open,
					on_click = function()
						local open = not nav_search_open:peek()
						nav_search_open:set(open)
						if not open then nav_query:set("") end
					end,
				},
			},
			ui.show(nav_search_open, SearchField { value = nav_query, name = ui.t("plugins.page.search_installed"), placeholder = ui.t("plugins.page.search_installed"), size = "sm", w_full = true }),
		},
		on_choose = function(value: string)
			if value == "plugins" or value == "skills" or value == "mcp" then
				ui.batch(function()
					sidebar_plugin:set(nil)
					sidebar_section:set(value)
				end)
				return
			end
			local id = string.match(value, "^plugin:(.+)$")
			if id then
				select_plugin(id)
			end
		end,
	}
end

local function plugin_card(p: state.Item, now: State<any>, selected: State<string?>): Node
	return ui.column {
		class = "plugin-market-card",
		w_full = true,
		min_w = 0,
		min_h = 144,
		p = "$space.4",
		gap = "$space.3",
		rounded = "$radius.xl",
		bg = "$zeron.settings.card",
		border = 1,
		border_color = "$zeron.settings.edge",
		ui.row {
			w_full = true,
			min_w = 0,
			gap = "$space.3",
			items = "start",
			words.tile(p, 40),
			ui.column {
				grow = 1,
				min_w = 0,
				gap = "$space.1",
				ds.Button {
					tone = "ghost",
					size = "sm",
					on_click = function() selected:set(p.id) end,
					ui.text { function(): string return now:get().name end, text_size = "$font.size.md", weight = "$font.weight.semibold", color = "$text.primary", wrap = true },
				},
				ui.text {
					function(): string
						local item = now:get()
						return words.about(item)
					end,
					text_size = "$font.size.sm",
					line_height = "$font.line.sm",
					color = "$text.secondary",
					wrap = true,
				},
				ui.text { function(): string return words.author(now:get()) end, text_size = "$font.size.xs", color = "$text.tertiary" },
			},
		},
		ui.div { grow = 1, min_h = 0 },
		ui.row {
			w_full = true,
			justify = "end",
			items = "center",
			Control { now = now, on = device_now() },
		},
	}
end

local function category(item: state.Item): string
	return if item.id == "parallax-scenes" then "appearance" else "development"
end

local function builtin_group(which: string, label: string, selected: State<string?>): Node
	local members = ui.computed(function(): { state.Item }
		local out: { state.Item } = {}
		for _, item in found:get() do
			if category(item) == which then table.insert(out, item) end
		end
		return out
	end)
	return ui.show(function(): boolean return #members:get() > 0 end, ui.column {
		w_full = true,
		gap = "$space.2",
		ui.text { ui.t(label), heading = 2, text_size = "$font.size.md", weight = "$font.weight.semibold", color = "$text.primary" },
		ui.each(members, function(item: state.Item, _i: number, now: State<any>): Node
			return plugin_card(item, now, selected)
		end, {
			key = function(item: state.Item): string return `{device() or ""}/{item.id}` end,
			w_full = true,
			grid = true,
			cols = 2,
			gap = "$space.3",
		}),
	})
end

local function catalog_listing(selected: State<string?>): Node
	return ui.presence(function(): string
		local current = status_now()
		if current == "offline" or current == "setup" or current == "away" then return current end
		if #found:get() > 0 then return if tab:get() == "builtin" then "builtin" else "installed" end
		if current ~= "ready" then return "loading" end
		if query:get() ~= "" then return "no-results" end
		return `empty:{tab:get()}`
	end, function(which: string): Node
		if which == "offline" then
			return ds.Callout { tone = "warning", title = ui.t("plugins.page.offline_title"), body = ui.t("plugins.page.offline_body") }
		elseif which == "setup" then
			return ds.Callout { tone = "info", title = ui.t("plugins.page.setup_title"), body = ui.t("plugins.page.setup_body") }
		elseif which == "away" then
			return away_notice()
		elseif which == "loading" then
			return ui.column {
				w_full = true,
				gap = "$space.2",
				Skeleton.Row { trail = 40 },
				Skeleton.Row { title = 96, line = 280, trail = 40 },
				Skeleton.Row { title = 120, line = 200, trail = 40 },
			}
		elseif which == "builtin" then
			return ui.column {
				w_full = true,
				gap = "$space.4",
				ui.text { ui.t("plugins.page.built_in_description"), text_size = "$font.size.sm", color = "$text.secondary", wrap = true },
				builtin_group("development", "plugins.page.development_section", selected),
				builtin_group("appearance", "plugins.page.appearance_section", selected),
			}
		elseif which == "installed" then
			return ds.Settings.Group {
				ds.Settings.Each(found, row, {
					key = function(item: state.Item): string return `{device() or ""}/{item.id}` end,
				}),
			}
		elseif which == "no-results" then
			return ds.EmptyState {
				icon = "search",
				size = "sm",
				title = ui.t("ds.settings.catalog.nothing_matches", { query = query }),
				body = ui.t("ds.settings.catalog.try_another"),
				action = { label = ui.t("ds.settings.catalog.clear_search"), on_click = function() query:set("") end },
			}
		elseif which == "empty:builtin" then
			return ds.EmptyState { icon = "plug-circle", size = "sm", title = ui.t("plugins.page.no_built_in") }
		end
		return none(string.sub(which, 7))
	end, { w_full = true })
end

local function tab_button(value: string, label: Message, results: () -> string): Node
	return ui.button {
		role = "tab",
		label = label,
		selected = function(): boolean return tab:get() == value end,
		focusable = true,
		cursor = "pointer",
		h = 30,
		px = "$space.3",
		gap = "$space.2",
		items = "center",
		rounded = "$radius.full",
		bg = function(): string return if tab:get() == value then "$hover" else "#00000000" end,
		color = function(): string return if tab:get() == value then "$text.primary" else "$text.secondary" end,
		hover = { bg = "$hover", color = "$text.primary" },
		focus = { outline = "$zeron.focus.width", outline_color = "$zeron.focus.ring", outline_offset = -2 },
		on_click = function() tab:set(value) end,
		ui.text { label, text_size = "$font.size.sm", weight = "$font.weight.medium" },
		ui.text { results, text_size = "$font.size.xs", color = "$text.tertiary", tabular = true },
	}
end

local function add_menu(): Node
	local open = add_open
	local trigger = ds.Button {
		id = "plugins-add",
		tone = "secondary",
		size = "sm",
		label = ui.t("plugins.page.add"),
		on_click = function() open:set(not open:peek()) end,
		ui.row { gap = "$space.1", items = "center", ui.text { ui.t("plugins.page.add") }, ds.Icon { name = "alt-arrow-down", size = 14 } },
	}
	return ui.popover(Menu.panel {
		open = open,
		anchor = trigger,
		placement = { side = "bottom", align = "end", offset = 6 },
		w = 208,
		label = ui.t("plugins.page.add"),
		build = function(): Node
			return ui.column {
				w_full = true,
				gap = "$space.1",
				Menu.Row {
					icon = "plug-circle",
					role = "menuitem",
					label = ui.t("plugins.page.install_plugin"),
					on_click = function()
						open:set(false)
						installing:set(true)
					end,
				},
				Menu.Row {
					icon = "plus",
					role = "menuitem",
					label = ui.t("plugins.page.create_plugin"),
					on_click = function()
						open:set(false)
						new_name:set("")
						naming:set(true)
					end,
				},
			}
		end,
	})
end

local function refresh_plugins()
	local p: any = state.check_updates(device_now())
	if p ~= nil then
		p:after(function(_: any) end, function(err: any)
			failed(ui.t("plugins.page.refresh_failed"))(err)
		end)
	end
end

local function catalog_view(selected: State<string?>): Node
	return ds.Settings.Page {
		title = ui.t("plugins.page.title"),
		description = ui.t("plugins.page.description"),
		trail = ui.row {
			gap = "$space.2",
			items = "center",
			ds.IconButton {
				icon = "refresh",
				label = ui.t("plugins.page.refresh"),
				tooltip_side = "bottom",
				size = "md",
				tone = "quiet",
				on_click = refresh_plugins,
			},
			devices_page.picker(device, choose),
			ui.show(function(): boolean return device() == nil end, ds.IconButton {
				icon = "folder",
				label = ui.t("plugins.page.open_folder"),
				tone = "quiet",
				on_click = function() state.open_folder(nil) end,
			}),
			add_menu(),
		},
		trail_top = true,
		ui.column {
			w_full = true,
			gap = "$space.4",
			ui.row {
				w_full = true,
				flex_wrap = true,
				items = "center",
				justify = "between",
				gap = "$space.2",
				ui.row {
					role = "tablist",
					label = ui.t("plugins.page.tabs"),
					gap = "$space.1",
					items = "center",
					tab_button("installed", ui.t("plugins.page.installed"), count("installed")),
					tab_button("builtin", ui.t("plugins.page.built_in_tab"), count("builtin")),
					tab_button("yours", ui.t("plugins.page.personal_tab"), count("yours")),
				},
				SearchField { value = query, name = ui.t("plugins.page.search"), placeholder = ui.t("plugins.page.search"), shape = "pill", size = "sm", w = 224 },
			},
			catalog_listing(selected),
		},
	}
end

local function selected_plugin_view(id: string, selected: State<string?>): Node
	local current = ui.computed(function(): any
		for _, plugin in state.shown:get() do
			if plugin.id == id then
				return plugin
			end
		end
		return nil
	end)
	local initial = current:get()
	if initial == nil then
		return ds.EmptyState { icon = "plug-circle", size = "sm", title = ui.t("plugins.page.plugin_missing") }
	end
	return ds.Settings.Page {
		title = function(): string return (current:get() or initial).name end,
		description = function(): string return words.about(current:get() or initial) end,
		trail = ui.row {
			gap = "$space.2",
			items = "center",
			ds.Button {
				tone = "ghost",
				size = "sm",
				on_click = function() selected:set(nil) end,
				ui.text { ui.t("plugins.page.all_plugins") },
			},
			Control { now = ui.computed(function(): any return current:get() or initial end), on = device_now() },
		},
		trail_top = true,
		ds.Settings.Section {
			title = ui.t("plugins.page.plugin_details"),
			ds.Settings.Group {
				ds.Settings.Row { label = ui.t("plugins.page.version"), value = function(): string return (current:get() or initial).version end, icon = "widget" },
				ds.Settings.Row { label = ui.t("plugins.page.author_label"), value = function(): string return words.author(current:get() or initial) end, icon = "user-rounded" },
				ds.Settings.Row {
					label = ui.t("plugins.page.permissions_label"),
					description = function(): string return words.grants(current:get() or initial) or words.about(current:get() or initial) end,
					icon = "shield-check",
				},
				if device_now() == nil and plugin_settings.has(id) then ds.Settings.Row {
					label = ui.t("plugins.page.plugin_settings"),
					control = ds.Button { tone = "secondary", size = "sm", on_click = function() plugin_settings.open(id) end, ui.text { ui.t("plugins.page.open_settings") } },
				} else nil,
			},
		},
	}
end

local skills_cache = ui.state("plugins_skills_cache", { key = "", state = "idle", rows = {} :: { any } })

local function load_skills(): { any }
	local projects = sessions.projects:get()
	local project = projects[1]
	if not project then
		return {}
	end
	local harness = "codex"
	local ok_agents, agents_mod = pcall(require, "@account/agents")
	if ok_agents and type(agents_mod) == "table" and agents_mod.now then
		local now = agents_mod.now:get()
		for _, a in now.list do
			if a.enabled then
				harness = a.id
				break
			end
		end
	end
	local key = `{harness}|{project.device or "here"}|{project.id}`
	local cur = skills_cache:peek()
	if cur.key ~= key then
		skills_cache:set({ key = key, state = "loading", rows = {} })
		local ok, promise = pcall(ui.call, "chat.invocations", {
			harness = harness,
			target = { space = project.id, device = project.device },
		})
		if ok and promise and type(promise.after) == "function" then
			promise:after(function(got: any)
				local out: { any } = {}
				if type(got) == "table" and type(got.rows) == "table" then
					for _, row in got.rows do
						if row.kind == "skill" then
							table.insert(out, row)
						end
					end
				end
				skills_cache:set({ key = key, state = "ready", rows = out })
			end, function()
				skills_cache:set({ key = key, state = "ready", rows = {} })
			end)
		else
			skills_cache:set({ key = key, state = "ready", rows = {} })
		end
	end
	return skills_cache:get().rows
end

local function skills_view(): Node
	local rows = load_skills()
	if #rows == 0 then
		return ds.Settings.Page {
			title = ui.t("plugins.page.skills"),
			description = ui.t("plugins.page.skills_description"),
			ds.EmptyState {
				icon = "magic-stick",
				size = "sm",
				title = ui.t("plugins.page.skills_empty_title"),
				body = ui.t("plugins.page.skills_empty_body"),
			},
		}
	end
	local items: { Node } = {}
	for _, r in rows do
		table.insert(items, ds.Settings.Row {
			label = r.label or r.name,
			description = r.detail or "",
			icon = "magic-stick",
		})
	end
	return ds.Settings.Page {
		title = ui.t("plugins.page.skills"),
		description = ui.t("plugins.page.skills_description"),
		ds.Settings.Section {
			title = ui.t("plugins.page.skills"),
			ds.Settings.Group(items),
		},
	}
end

-- Both entry points browse the device's installed, built-in and personal plugins.
local function view(selected: State<string?>, customize: boolean): Node
	-- Once a visit: another device shown is looked at again (its list as
	-- it is now; it may have been away).
	visits.once("plugins", function()
		local d = device()
		if d then
			state.target(d)
		end
	end)
	-- As a device is shown: its plugins' sources, for a newer version.
	local shown_id = ui.computed(function(): string
		return device() or ""
	end)
	ui.effect(function()
		shown_id:get()
		check_updates()
	end)
	-- A device shown that was away coming back: looked at again.
	local was_online: boolean? = nil
	ui.effect(function()
		local d = shown_device()
		local id = device()
		local online = d ~= nil and d.online ~= false
		if id and online and was_online == false and state.remote:peek().state == "offline" then
			state.target(id)
		end
		was_online = if id then online else nil
	end)
	ui.effect(function()
		local id = selected:get()
		if id then
			local exists = false
			for _, plugin in state.shown:get() do
				if plugin.id == id then
					exists = true
					break
				end
			end
			local ready = if device() then state.remote:get().state == "ready" else state.now:get().state == "ready"
			if not exists and ready then
				selected:set(nil)
			end
		end
	end)
	return ui.column {
		w_full = true,
		max_w = ui.theme.get("zeron.settings.measure") :: number?,
		grow = 1,
		min_h = 0,
		ui.presence(function(): string
			if customize and sidebar_section:get() ~= "plugins" then
				return sidebar_section:get()
			end
			local id = selected:get()
			return if id then `plugin:{id}` else "plugins"
		end, function(which: string): Node
			if which == "skills" then
				return skills_view()
			elseif which == "mcp" then
				return require("@app/screens/settings/mcp").view()
			elseif string.sub(which, 1, 7) == "plugin:" then
				return selected_plugin_view(string.sub(which, 8), selected)
			end
			return catalog_view(selected)
		end, { w_full = true, grow = 1, min_h = 0 }),
		table.unpack(dialogs()),
	}
end

local CUSTOMIZE_TABS = {
	{ key = "plugins", label = "plugins.page.title", icon = "plug-circle" },
	{ key = "skills", label = "plugins.page.skills", icon = "magic-stick" },
	{ key = "mcp", label = "settings.mcp.title", icon = "remote-server" },
}

function M.CustomizeTabs(): Node
	local tabs: { [any]: any } = {
		id = "customize-tabs",
		role = "tablist",
		w_full = true,
		px = "$space.6",
		pt = "$space.4",
		pb = "$space.3",
		gap = "$space.2",
		items = "center",
	}
	for i, tab in CUSTOMIZE_TABS do
		local key = tab.key
		local function active(): boolean
			return sidebar_section:get() == key
		end
		tabs[i] = ui.button {
			id = `customize-tab-{key}`,
			role = "tab",
			selected = active,
			cursor = "pointer",
			px = "$space.3",
			py = "$space.2",
			rounded = "$radius.lg",
			bg = function(): string
				return if active() then "$zeron.selected.flat.bg" else "#00000000"
			end,
			hover = { bg = "$hover" },
			active = { bg = "$pressed" },
			on_click = function()
				ui.batch(function()
					sidebar_plugin:set(nil)
					sidebar_section:set(key)
				end)
			end,
			ui.row {
				gap = "$space.2",
				items = "center",
				ds.Icon {
					name = tab.icon,
					size = 14,
					color = function(): string
						return if active() then "$text.primary" else "$text.secondary"
					end,
				},
				ui.text {
					ui.t(tab.label),
					text_size = "$font.size.sm",
					weight = "$font.weight.medium",
					color = function(): string
						return if active() then "$text.primary" else "$text.secondary"
					end,
				},
			},
		}
	end
	return ui.column {
		w_full = true,
		shrink = 0,
		ui.row(tabs),
		ui.div { w_full = true, h = 1, bg = "$border.subtle" },
	}
end

function M.View(): Node
	return view(settings_plugin, false)
end

function M.CustomizeView(): Node
	return view(sidebar_plugin, true)
end

return M
