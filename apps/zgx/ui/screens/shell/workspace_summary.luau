local ds = require("@ds")
local Home = require("@app/screens/panel/home")
local PanelHome = require("@ds/panel_home")
local Menu = require("@ds/menu")
local locale = require("@ds/locale")
local ContextUsage = require("@ds/context_usage")
local Library = require("@app/screens/shell/library")
local store = require("@app/screens/chat/store")
local lanes = require("@app/screens/chat/lanes")
local sessions = require("@account/sessions")
local tasks = require("@account/tasks")

local function section(label: string, icon: any, meta: (() -> string)?, content: () -> Node, expanded: boolean?, divider: boolean?): Node
	local open = ui.use_state(expanded == true)
	return ui.column {
		w_full = true,
		if divider then Menu.Rule {} else nil,
		PanelHome.Row {
			label = label, icon = icon, on_click = function() open:toggle() end,
			expanded = function() return open:get() end,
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

local function words(key: string): string
	return locale.s(`panel.summary.{key}`)
end

local tool_kinds = {
	exec = "command", readFile = "read", writeFile = "write", editFile = "edit", applyPatch = "edit",
	search = "search", glob = "list", webSearch = "web_search", webFetch = "web_fetch", todo = "plan", mcp = "mcp",
}

local function tool_name(tool: store.ToolCount): string
	if tool.name and tool.server then return `{tool.server} · {tool.name}` end
	return tool.name or words(`tool_{tool_kinds[tool.kind] or "other"}`)
end

local function project_task_state(task: tasks.ProjectTask): ds.TaskStatusState
	local layer = tasks.kanban_layer_of(task)
	if layer == "done" then
		return "done"
	elseif layer == "in_progress" then
		return "in_progress"
	elseif layer == "needs_you" then
		return "needs_you"
	end
	return "idle"
end

local function todo_state(state: string?): ds.TaskStatusState
	if state == "done" then
		return "done"
	elseif state == "doing" then
		return "in_progress"
	end
	return "idle"
end

type Full = {
	open_changes: () -> (),
	open_lane: (lane: any) -> (),
	open_artifact: (item: Library.Artifact) -> (),
	open_task: ((project_id: string, task_id: string) -> ())?,
}

return function(id: string, dismiss: () -> (), focus: (() -> ())?, max_height: (() -> number)?, full: Full?): Node
	local split = lanes.view(`split-{id}`)
	local function chat(): store.Session?
		local current = store.session:get()
		if current and current.id == id then return current end
		local other = split.session:get()
		return if other and other.id == id then other else nil
	end
	local function usage(): ContextUsage.Usage?
		local current = chat()
		return if current then { tokens = current.context_tokens, window = current.context_window, last_call = current.context_call } else nil
	end
	local function act(run: () -> ())
		dismiss()
		if focus then focus() end
		run()
	end
	local processes = ui.computed(function(): { any }
		local current = chat()
		local out = {}
		if current then
			for _, task in current.tasks or {} do
				if not task.ended then table.insert(out, task) end
			end
		end
		return out
	end)
	local agents = ui.computed(function(): { any }
		local current = store.session:get()
		if current and current.id == id then return lanes.tasks(id) end
		if not chat() then return {} end
		return lanes.tasks(id, lanes.subagents_of(split.messages:get()))
	end)
	local todos = ui.computed(function(): { any }
		local current = chat()
		return if current then current.todos or {} else {}
	end)
	local function open_agent(agent: any)
		local child = lanes.child_of(agent.id)
		local lane = if child then { kind = "side_chat", id = child, title = agent.name }
			else { kind = "subagent", id = agent.id, title = agent.name or locale.s("chat.lanes.subagent"),
				data = { parent = id, frozen = agent.ended ~= nil } }
		if full then
			full.open_lane(lane)
		else
			act(function() lanes.open(id, lane) end)
		end
	end
	local function messages(): { store.Message }
		if not chat() then return {} end
		local current = store.session:get()
		return if current and current.id == id then store.messages:get() else split.messages:get()
	end
	type AttachedFile = { id: string, name: string, icon: string }
	local attached_files = ui.computed(function(): { AttachedFile }
		local files = {}
		for _, message in messages() do
			for i, attachment in message.attachments or {} do
				if attachment.kind == "file" or attachment.kind == "image" then
					table.insert(files, {
						id = `{message.id}:{i}`, name = attachment.name,
						icon = if attachment.kind == "image" then "gallery" else "document",
					})
				end
			end
		end
		return files
	end)
	local artifacts = ui.use_state({} :: { Library.Artifact })
	local artifact_status = ui.use_state("loading")
	do
		local revision = ui.shared("library.revision", 0)
		local request = 0
		ui.on_cleanup(function() request += 1 end)
		ui.effect(function()
			revision:get()
			request += 1
			local ticket = request
			ui.task(function()
				local ok, result = pcall(Library.read)
				if ticket ~= request then return end
				if not ok then
					artifact_status:set("error")
					return
				end
				local produced = {}
				for _, item in result or {} do
					if item.chat == id and item.source == "created" then table.insert(produced, item) end
				end
				artifacts:set(produced)
				artifact_status:set("ready")
			end)
		end)
	end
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
	local function project_task_key(): string?
		local project = project_of_chat()
		return if project then project.repository or project.id else nil
	end
	local project_tasks = ui.computed(function(): { tasks.ProjectTask }
		local project = project_task_key()
		return if project then tasks.for_chat(project, id, true) else {}
	end)
	ui.effect(function()
		local project = project_task_key()
		if project then tasks.watch(project, false) end
	end)
	local contents = ui.ref()
	local padding = (ui.theme.get("space.2") :: number?) or 8
	local context = section(words("context"), "gauge", function()
		local fraction = ContextUsage.fraction(usage())
		return if fraction then locale.s("ds.composer.context.percent", { n = math.floor(fraction * 100 + 0.5) }) else ""
	end, function()
		local tool_calls = ui.computed(function(): { store.ToolCount }
			-- The host has the recorded parts even when long replies keep their UI blocks off screen.
			messages()
			return store.context_tools(id) or {}
		end)
		local call_count = ui.computed(function(): number
			local total = 0
			for _, tool in tool_calls:get() do total += tool.count end
			return total
		end)
		local report = ui.use_state(nil :: ContextUsage.Report?)
		local recorded = ui.computed(function(): { ContextUsage.EstimateGroup }
			local current = report:get()
			if current and current.messageBreakdown then return {} end
			local system: ContextUsage.EstimateGroup = { key = "recorded_system_tools", entries = {} }
			local mcp: ContextUsage.EstimateGroup = { key = "recorded_mcp_tools", entries = {} }
			local skills: ContextUsage.EstimateGroup = { key = "recorded_skills", entries = {} }
			for _, tool in tool_calls:get() do
				local tokens = tool.estimated_tokens
				if tokens == nil then continue end
				local group = if tool.kind == "mcp" then mcp
					elseif tool.kind == "unknown" and string.lower(tool.name or "") == "skill" then skills
					else system
				table.insert(group.entries, { name = tool_name(tool), tokens = tokens })
			end
			local groups = {}
			for _, group in { system, mcp, skills } do
				if #group.entries > 0 then table.insert(groups, group) end
			end
			return groups
		end)
		local loading = ui.use_state(false)
		local request = 0
		local last_attempt = ""
		local source: string? = nil
		ui.on_cleanup(function() request += 1 end)
		ui.effect(function()
			local current = chat()
			if not current then
				request += 1
				last_attempt = ""
				source = nil
				report:set(nil)
				loading:set(false)
				return
			end
			local runtime = current.harness
			local selection = `{runtime}:{current.model}`
			if selection ~= source then
				request += 1
				report:set(nil)
				loading:set(false)
			end
			source = selection
			-- Refresh once when opened and when a turn settles with new totals.
			local usage_key = if current.running then "running" else `{current.context_tokens}/{current.context_window}`
			local key = `{selection}:{usage_key}`
			if last_attempt == key or (current.running and report:peek()) then return end
			last_attempt = key
			local ticket = request + 1
			request = ticket
			loading:set(true)
			store.context_report(id):after(function(value: ContextUsage.Report?)
				if ticket ~= request then return end
				-- Older saved Claude reports predate the harness field.
				report:set(if value and (value.harness or "claude-code") == runtime then value else nil)
				loading:set(false)
			end, function()
				if ticket ~= request then return end
				loading:set(false)
			end)
		end)
		return ui.column {
			w_full = true, gap = "$space.1",
			ContextUsage.Breakdown {
				usage = usage,
				report = function() return report:get() end,
				loading = function() return loading:get() end,
				recorded = function() return recorded:get() end,
			},
			ui.show(function() return call_count:get() > 0 end, section(words("tool_calls"), "terminal", function()
				return ContextUsage.grouped(call_count:get())
			end, function()
				return ui.each(tool_calls, function(_item: store.ToolCount, _index: number, row: State<store.ToolCount>): Node
					return PanelHome.Row {
						label = function() return tool_name(row:get()) end,
						tooltip = function() return tool_name(row:get()) end,
						trail = ds.Text { function() return ContextUsage.grouped(row:get().count) end,
							text_size = "$font.size.xs", color = "$text.secondary", tabular = true },
					}
				end, { key = function(tool: store.ToolCount) return ui.json.encode({ tool.kind, tool.server or "", tool.name or "" }) end, w_full = true })
			end, false, true)),
			ui.show(function() return #attached_files:get() > 0 end, PanelHome.Heading { label = words("attached_files") }),
			ui.each(attached_files, function(file: AttachedFile): Node
				return PanelHome.Row { icon = file.icon :: any, label = file.name, tooltip = file.name }
			end, { key = function(file: AttachedFile): string return file.id end, w_full = true }),
		}
	end, false, true)
	return ui.scroll {
		id = if full then "chat-summary-view" else "workspace-summary-details",
		w_full = true, grow = if full then 1 else nil, min_h = 0,
		h = if full then nil else function()
			local height = (contents.height or 240) + padding * 2
			return ui.raw(math.min(height, if max_height then max_height() else 560), "fit chat details to their content")
		end,
		p = "$space.2", overscroll = "contain",
		provide = { session = id },
		ui.column {
			ref = contents, w_full = true, shrink = 0, gap = "$space.1",
			Home.Info(id, "workspace-summary"),
			ui.show(function()
				local project = project_of_chat()
				return project ~= nil and project.git
			end, PanelHome.Row {
				id = "workspace-summary-changes", icon = "file-diff", label = words("code_changes"),
				trail = ds.Icon { name = "alt-arrow-right", size = 12, color = "$text.tertiary" },
				on_click = function()
					if full then
						full.open_changes()
						return
					end
					act(function()
						require("@app/screens/panel").open_plugin_tab(id, {
							plugin = "git", kind = "git-changes", title = "Changes", icon = "file-diff",
							data = { session = id },
						})
					end)
				end,
			}),
			if not full then ui.column {
				w_full = true, gap = "$space.1",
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
			} else nil,
			context,
			ui.show(function() return #processes:get() > 0 end,
				section(words("background_tasks"), "terminal", function() return tostring(#processes:get()) end, function()
					return ui.column {
						w_full = true,
						ui.each(processes, function(task: any, _index: number, row: State<any>): Node
							local function name(): string return row:get().name or "Background process" end
							return PanelHome.Row {
								icon = "terminal", label = name, tooltip = function() return row:get().detail or name() end,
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
				end, full ~= nil, true)),
			ui.show(function() return #agents:get() > 0 end,
				section(words("subagents"), "bot", function() return tostring(#agents:get()) end, function()
					return ui.each(agents, function(agent: any, _index: number, row: State<any>): Node
						return PanelHome.Row {
							icon = "bot", label = function() return row:get().name end,
							trail = ds.Text { function() return row:get().ended or row:get().state or "Running" end, text_size = "$font.size.xs", color = "$text.tertiary" },
							on_click = function() open_agent(row:peek()) end,
						}
					end, { key = function(agent: any): string return agent.id end, w_full = true })
				end, full ~= nil, true)),
			ui.show(function() return #todos:get() > 0 end, section(words("tasks"), "checklist", function()
				return tostring(#todos:get())
			end, function()
				return ui.each(todos, function(item: any, _index: number, row: State<any>): Node
					return PanelHome.Row {
						icon = ds.TaskStatusIcon { state = function() return todo_state(row:get().state) end, size = PanelHome.ICON }, label = function() return row:get().text end,
						tooltip = function() return row:get().text end,
						trail = ds.Text { function() return words(row:get().state or "pending") end, text_size = "$font.size.xs", color = "$text.tertiary" },
					}
				end, { key = function(item: any): string return item.id end, w_full = true })
			end, full ~= nil, true)),
			ui.show(function() return #project_tasks:get() > 0 end, section(words("project_tasks"), "checklist", function()
				return tostring(#project_tasks:get())
			end, function()
				return ui.each(project_tasks, function(task: tasks.ProjectTask, _index: number, row: State<tasks.ProjectTask>): Node
					return PanelHome.Row {
						id = `summary-project-task-{task.id}`, icon = ds.TaskStatusIcon { state = function() return project_task_state(row:get()) end, size = PanelHome.ICON }, label = function() return row:get().title end,
						tooltip = function() return row:get().title end,
						on_click = function()
							local project = project_of_chat()
							if not project then return end
							local current = row:peek()
							if full and full.open_task then
								full.open_task(project.id, current.id)
							else
								act(function()
									require("@app/screens/panel").open_chat_tasks(id, project.id, current.id)
								end)
							end
						end,
					}
				end, { key = function(task: tasks.ProjectTask): string return task.id end, w_full = true })
			end, full ~= nil, true)),
			section(words("artifacts"), "document", function()
				return if artifact_status:get() == "ready" then tostring(#artifacts:get()) else ""
			end, function()
				return ui.column {
					w_full = true,
					ui.each(artifacts, function(item: Library.Artifact, _index: number, row: State<Library.Artifact>): Node
						return PanelHome.Row {
							id = `summary-artifact-{item.id}`, icon = "document", label = function() return row:get().name end,
							on_click = function()
								local item = row:peek()
								if full then
									full.open_artifact(item)
								else
									act(function() require("@app/screens/panel").open_artifact(id, item) end)
								end
							end,
						}
					end, { key = function(item: Library.Artifact): string return item.id end, w_full = true }),
					ui.show(function() return #artifacts:get() == 0 end, ds.Text {
						function() return words(`artifacts_{artifact_status:get()}`) end,
						p = "$space.2", color = "$text.tertiary", wrap = true,
					}),
				}
			end, true, true),
		},
	}
end
