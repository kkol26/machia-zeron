local ds = require("@ds")
local Home = require("@app/screens/panel/home")
local PanelHome = require("@ds/panel_home")
local Menu = require("@ds/menu")
local store = require("@app/screens/chat/store")
local lanes = require("@app/screens/chat/lanes")
local sessions = require("@account/sessions")

local function section(label: string, icon: any, meta: (() -> string)?, content: () -> Node): Node
	local open = ui.use_state(false)
	return ui.column {
		w_full = true,
		PanelHome.Row {
			label = label, icon = icon, on_click = function() open:toggle() end,
			trail = ui.row {
				items = "center", gap = "$space.2",
				if meta then ds.Text { meta, text_size = "$font.size.xs", color = "$text.tertiary" } else nil,
				ds.Icon { name = function() return if open:get() then "alt-arrow-up" else "alt-arrow-down" end, size = 12 },
			},
		},
		ui.presence(function() return if open:get() then "open" else "" end, function(key: string)
			return if key == "open" then content() else ui.div {}
		end, { w_full = true }),
	}
end

return function(id: string, dismiss: () -> (), focus: (() -> ())?, max_height: (() -> number)?): Node
	local function act(run: () -> ())
		dismiss()
		if focus then focus() end
		run()
	end
	local processes = ui.computed(function(): { any }
		local chat = store.session:get()
		local out = {}
		if chat and chat.id == id then
			for _, task in chat.tasks or {} do
				if not task.ended then table.insert(out, task) end
			end
		end
		return out
	end)
	local agents = ui.computed(function(): { any }
		local chat = store.session:get()
		return if chat and chat.id == id then lanes.tasks(id) else {}
	end)
	local stopping = ui.use_state({} :: { [string]: boolean })
	local function stop(task: string)
		if stopping:peek()[task] then return end
		stopping:set_key(task, true)
		store.stop_task(id, task):after(function() end, function()
			stopping:set_key(task, nil)
			ds.toast.show { title = "Could not stop process", tone = "danger" }
		end)
	end
	local function project_of_chat(): sessions.Project?
		local now = sessions.now:get()
		for _, chat in now.chats do
			if chat.id ~= id then continue end
			for _, project in now.projects do
				if project.id == chat.project and project.device == chat.device then return project end
			end
		end
		return nil
	end
	return ui.scroll {
		id = "workspace-summary-details", w_full = true, max_h = max_height or 440, p = "$space.2",
		overscroll = "contain", gap = "$space.1",
		provide = { session = id },
		Home.Info(id, "workspace-summary"),
		ui.show(function()
			local project = project_of_chat()
			return project ~= nil and project.git
		end, PanelHome.Row {
			id = "workspace-summary-changes", icon = "file-diff", label = "Branch changes",
			on_click = function()
				act(function()
					require("@app/screens/panel").open_plugin_tab(id, {
						plugin = "git", kind = "git-changes", title = "Changes", icon = "file-diff",
						data = { session = id },
					})
				end)
			end,
		}),
		ui.show(function() return #processes:get() > 0 end, ui.column {
			w_full = true,
			Menu.Rule {},
			section("Background work", "terminal", function() return `{#processes:get()} running` end, function()
				return ui.column {
					w_full = true,
					ui.each(processes, function(task: any): Node
						local name = task.name or "Background process"
						return PanelHome.Row {
							icon = "terminal", label = name, tooltip = task.detail or name,
							trail = ds.IconButton {
								icon = "stop", label = "Stop process", size = "sm",
								disabled = function() return stopping:get()[task.id] == true end,
								on_click = function() stop(task.id) end,
							},
						}
					end, { key = function(task: any): string return task.id end, w_full = true }),
					ui.show(function() return #processes:get() > 1 end, PanelHome.Row {
						label = "Stop all", icon = "stop", on_click = function()
							for _, task in processes:peek() do stop(task.id) end
						end,
					}),
				}
			end),
		}),
		ui.show(function() return #agents:get() > 0 end, ui.column {
			w_full = true,
			Menu.Rule {},
			section("Subagents", "bot", function() return tostring(#agents:get()) end, function()
				return ui.each(agents, function(agent: any): Node
					return PanelHome.Row {
						icon = "bot", label = agent.name,
						trail = ds.Text { agent.ended or agent.state or "Running", text_size = "$font.size.xs", color = "$text.tertiary" },
						on_click = function() act(function() lanes.open_task(id, agent.id) end) end,
					}
				end, { key = function(agent: any): string return agent.id end, w_full = true })
			end),
		}),
		Menu.Rule {},
		PanelHome.Row {
			id = "workspace-summary-new-side-chat", label = "New side chat", icon = "plus",
			on_click = function() act(function() lanes.new_side_chat(id) end) end,
		},
		ui.show(function() return project_of_chat() ~= nil end, section("Actions", "action-play", nil, function()
			return Home.Actions({
				hide_heading = true,
				open_action = function(title, run)
					act(function() require("@app/screens/panel").open_action(title, run) end)
				end,
			}, id)
		end)),
	}
end
