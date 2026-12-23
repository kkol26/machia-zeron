-- Taskboard workspace tests: project switcher, multi-faceted filter menu,
-- centered dependency graph surface, and the Project Orchestrator conversation.

local function box(app: any, selector: string): (number, number, number, number)
	local line = app:tree(selector):match("[^\n]+") or ""
	local x, y, w, h = line:match(" (%-?[%d%.]+),(%-?[%d%.]+) ([%d%.]+)x([%d%.]+)")
	expect(x ~= nil).to_be(true)
	return tonumber(x) or 0, tonumber(y) or 0, tonumber(w) or 0, tonumber(h) or 0
end

local function open_taskboard(): any
	local app = mount("shell_fixture.luau")
	app:resize(1200, 860)
	app:set_state("shell_zeron_projects", false)
	app:set_state("shell_workspace_project", nil)
	app:set_state("shell_collapsed", false)
	app:set_state("tasks_view_mode", "kanban")
	app:set_state("tasks_filter_thread", false)
	app:set_state("tasks_filter_stage", nil)
	app:set_state("tasks_filter_domain", nil)
	app:set_state("tasks_filter_model", nil)
	app:frames(20)
	app:set_state("shell_workspace_destination", "tasks")
	app:frames(30)
	expect(app:has("#active-tasks-workspace")).to_be(true)
	expect(app:error()).to_be_nil()
	return app
end

test("taskboard header switches projects in place without leaving the board", function()
	local app = open_taskboard()
	expect(app:has('#tasks-header >> .project-icon >> "A"')).to_be(true)
	expect(app:has("#tasks-project-switcher")).to_be(true)
	app:click("#tasks-project-switcher")
	app:frames(20)
	app:click('role:option "Borealis"')
	app:frames(25)
	expect(app:has('#tasks-header >> "Borealis"')).to_be(true)
	expect(app:has('#tasks-header >> .project-icon >> "B"')).to_be(true)
	expect(app:state("shell_workspace_destination")).to_be("tasks")
	expect(app:error()).to_be_nil()
end)

test("taskboard filter menu offers stage, domain, model, and thread filters", function()
	local app = open_taskboard()
	app:click("#tasks-filter-menu")
	app:frames(20)
	expect(app:has("#tasks-filter-choices")).to_be(true)
	expect(app:has("#tasks-filter-stage-todo")).to_be(true)
	expect(app:has("#tasks-filter-thread")).to_be(true)
	expect(app:has('#tasks-filter-choices >> "Domain"')).to_be(true)
	expect(app:has('#tasks-filter-choices >> "Model"')).to_be(true)
	expect(app:has("#tasks-filter-clear")).to_be(false)

	app:click("#tasks-filter-stage-todo")
	app:frames(15)
	expect(app:state("tasks_filter_stage")).to_be("todo")
	expect(app:has("#tasks-filter-clear")).to_be(true)

	app:click("#tasks-filter-clear")
	app:frames(15)
	expect(app:state("tasks_filter_stage")).to_be_nil()
	expect(app:error()).to_be_nil()
end)

test("taskboard dependency graph draws on the surface and centers its empty state", function()
	local app = open_taskboard()
	app:click("#tasks-view-graph")
	app:frames(25)
	expect(app:has('#tasks-board-pane >> "No tasks in graph"')).to_be(true)
	local bx, by, bw, bh = box(app, "#tasks-board-pane")
	local _, hy, _, hh = box(app, "#tasks-header")
	local tx, ty, tw, th = box(app, '#tasks-board-pane >> "No tasks in graph"')
	local board_cx = bx + bw / 2
	local text_cx = tx + tw / 2
	local body_cy = (hy + hh + by + bh) / 2
	local text_cy = ty + th / 2
	expect(math.abs(board_cx - text_cx) < 20).to_be(true)
	expect(math.abs(body_cy - text_cy) < 80).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("taskboard opens a regular orchestrator chat beside a resizable Taskboard", function()
	local app = open_taskboard()
	app:resize(1650, 860)
	app:frames(20)

	app:click("#tasks-chat-manager")
	app:frames(60)
	expect(app:state("shell_route_path")).to_be("/session/project-orchestrator-atlas")
	expect(app:has('#chat-header >> "Project Orchestrator"')).to_be(true)
	expect(app:has("#chat-header-environment")).to_be(true)
	expect(app:has("#chat-header-options")).to_be(true)
	expect(app:has("#chat-header-terminal")).to_be(true)
	expect(app:has("#chat-composer")).to_be(true)
	expect(app:has('#shell-files >> #tasks-board-pane')).to_be(true)

	local chat_x, _, chat_w = box(app, "#shell-page-card")
	local board_x, _, board_w = box(app, "#tasks-board-pane")
	expect(chat_x < board_x).to_be(true)
	expect(board_w > 0).to_be(true)
	app:drag('role:slider "Resize files"', "#tasks-project-switcher")
	app:frames(60)
	local _, _, resized_chat = box(app, "#shell-page-card")
	local _, _, resized_board = box(app, "#tasks-board-pane")
	expect(resized_chat > chat_w).to_be(true)
	expect(resized_board < board_w).to_be(true)

	app:click("#chat-header-hide-splits")
	app:frames(60)
	expect(app:state("shell_route_path")).to_be("/session/project-orchestrator-atlas")
	expect(app:has('#chat-header >> "Project Orchestrator"')).to_be(true)

	app:set_state("shell_workspace_destination", "tasks")
	app:frames(30)
	app:click("#tasks-chat-manager")
	app:frames(60)
	expect(app:state("shell_route_path")).to_be("/session/project-orchestrator-atlas")
	local _, creates = string.gsub(app:state("calls"), "create:project%-orchestrator%-atlas", "")
	expect(creates).to_be(1)

	app:click("#tasks-project-switcher")
	app:frames(20)
	app:click('role:option "Borealis"')
	app:frames(60)
	expect(app:state("shell_route_path")).to_be("/session/project-orchestrator-borealis")
	expect(app:has('#shell-files >> #tasks-header >> "Borealis"')).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("taskboard pages its columns and keeps its tab visible in a narrow split", function()
	local app = open_taskboard()
	app:resize(1650, 860)
	app:frames(30)
	expect(app:has("#kanban-column-done")).to_be(true)
	expect(app:has("#kanban-page-next")).to_be(false)

	app:click("#tasks-chat-manager")
	app:frames(60)
	app:resize(1050, 860)
	app:frames(60)
	expect(select(3, box(app, "#kanban-column-todo")) >= 160).to_be(true)
	expect(select(3, box(app, "#kanban-column-in_progress"))).to_be(0)
	local _, _, width = box(app, "#kanban-column-backlog")
	expect(width >= 160).to_be(true)
	app:click("#kanban-page-next")
	app:frames(15)
	expect(select(3, box(app, "#kanban-column-in_progress")) >= 160).to_be(true)
	app:click("#kanban-page-next")
	app:frames(15)
	expect(select(3, box(app, "#kanban-column-done")) >= 330).to_be(true)
	expect(select(3, box(app, "#kanban-column-needs_you"))).to_be(0)
	app:click("#kanban-page-prev")
	app:frames(15)
	app:click("#kanban-page-prev")
	app:frames(15)

	app:click("#workspace-tools-split")
	app:frames(60)
	expect(app:has("#workspace-tools-more")).to_be(true)
	expect(select(3, box(app, "#workspace-tools-add"))).to_be(0)
	local tab = '#panel-strip >> role:tab "Taskboard"'
	local x, _, w = box(app, tab)
	local more_x = box(app, "#workspace-tools-more")
	expect(w >= 80 and x + w <= more_x).to_be(true)
	expect(select(3, box(app, "#kanban-column-backlog")) >= 160).to_be(true)
	expect(select(3, box(app, "#kanban-column-todo"))).to_be(0)
	app:click("#kanban-page-next")
	app:frames(20)
	expect(select(3, box(app, "#kanban-column-backlog"))).to_be(0)
	expect(select(3, box(app, "#kanban-column-todo")) >= 160).to_be(true)
	app:click("#kanban-page-prev")
	app:frames(20)
	expect(select(3, box(app, "#kanban-column-backlog")) >= 160).to_be(true)

	app:set_state("tasks.pool", {
		projectId = "atlas",
		conflicts = {},
		tasks = { {
			id = "layout-test", projectId = "atlas", originChatId = "manual",
			title = "Check the narrow layout", goal = "Keep the details readable", domain = "frontend",
			execution = { kind = "single", implementer = { harness = "codex", model = "Test model" } },
			status = { kind = "proposed" },
		} },
	})
	app:frames(15)
	app:click('#kanban-column-backlog >> "Check the narrow layout"')
	app:frames(15)
	expect(app:has("#task-focus-chat-options")).to_be(true)
	local _, chat_y = box(app, "#task-focus-chat-header")
	local _, output_y = box(app, "#task-focus-outputs-header")
	expect(output_y > chat_y).to_be(true)
	local _, _, _, output_h = box(app, "#task-focus-outputs")
	app:click("#task-focus-divider")
	app:key("ArrowDown")
	app:frames(15)
	expect(select(4, box(app, "#task-focus-outputs")) < output_h).to_be(true)
	app:double_click("#task-focus-divider")
	app:frames(15)
	expect(select(4, box(app, "#task-focus-outputs"))).to_be(output_h)
	app:click("#task-focus-close")
	app:frames(15)
	expect(app:has("#task-focus-chat-header")).to_be(false)
	app:click("#tasks-view-graph")
	app:frames(15)
	local graph_x, _, graph_w = box(app, "#tasks-board-pane")
	local stage_x, _, stage_w = box(app, '"Stage 1"')
	expect(stage_w > 0 and stage_x + stage_w <= graph_x + graph_w).to_be(true)

	app:click("#workspace-tools-more")
	app:frames(20)
	app:type('role:textbox "Search pane actions…"', "Split Right")
	app:click('role:option "Split Right"')
	app:frames(45)
	app:click("#tasks-more-actions")
	app:frames(15)
	app:click('role:option "Kanban board"')
	app:frames(15)
	expect(app:has("#kanban-page-next")).to_be(true)

	app:click("#workspace-tools-more")
	app:frames(20)
	expect(app:has('role:option "Open Browser"')).to_be(true)
	app:click('role:option "Open Browser"')
	app:frames(30)
	expect(app:has('#panel-strip >> role:tab "Browser"')).to_be(true)
	local bar_x, bar_y, bar_w, bar_h = box(app, "#panel-browser-bar-tab2")
	local address_x, address_y, address_w = box(app, 'role:combobox "Address"')
	expect(address_w >= 70 and address_x + address_w <= bar_x + bar_w).to_be(true)
	expect(bar_h == 106 and address_y >= bar_y + 36 and address_y < bar_y + bar_h).to_be(true)
	app:resize(2400, 860)
	app:frames(60)
	expect(select(4, box(app, "#panel-browser-bar-tab2"))).to_be(40)
	expect(app:has("#workspace-tools-more")).to_be(false)
	expect(app:error()).to_be_nil()
end)

test("taskboard orchestrator uses configured model and updates when Model Settings changes", function()
	local app = open_taskboard()
	app:resize(1650, 860)
	local task_catalog = {
		state = "ready",
		harnesses = { { id = "codex", label = "Codex", mark = "openai" } },
		models = {
			{
				value = "codex/gpt-5.2-sol",
				label = "GPT-5.2-Sol",
				harness = "codex",
				efforts = { { value = "medium", label = "Medium" }, { value = "high", label = "High" } },
			},
			{
				value = "codex/gpt-5.3-codex",
				label = "GPT-5.3-Codex",
				harness = "codex",
				efforts = { { value = "medium", label = "Medium" }, { value = "high", label = "High" } },
			},
		},
	}
	app:set_state("chat.local_catalog", task_catalog)
	app:set_state("chat.catalog", task_catalog)
	app:set_state("shell_workspace_project_model_prefs", {
		atlas = {
			slots = {
				orchestrator = { harness = "codex", model = "codex/gpt-5.2-sol", effort = "medium" },
			},
		},
	})
	app:frames(20)

	app:click("#tasks-chat-manager")
	app:frames(60)
	expect(app:state("shell_route_path")).to_be("/session/project-orchestrator-atlas")
	expect(app:has('#chat-composer >> "GPT-5.2-Sol"')).to_be(true)
	expect(app:has('#chat-composer >> "Choose…"')).to_be(false)

	app:click("#workspace-project-atlas")
	app:frames(20)
	-- Mount the settings panel as in shell_workspace_nav. The old rail is gone.
	app:set_state("shell_workspace_project_tool", "model_settings")
	app:frames(25)
	expect(app:has("#project-view-model-settings")).to_be(true)
	app:click('#project-model-slot-orchestrator >> role:button "Model"')
	app:frames(20)
	app:click('role:option "GPT-5.3-Codex"')
	app:frames(30)
	expect(app:has('role:option "GPT-5.3-Codex"')).to_be(true)
	expect(app:state("calls")).to_contain("configure:project-orchestrator-atlas:codex/gpt-5.3-codex")
	expect(app:has('#chat-composer >> "GPT-5.3-Codex"')).to_be(true)
	expect(app:has('#chat-composer >> "Choose…"')).to_be(false)
	expect(app:error()).to_be_nil()
end)

test("taskboard cards show clean title, overlapping corner marks, and action-left time-right footer", function()
	local app = open_taskboard()
	local now = os.time()
	app:set_state("tasks.pool", {
		projectId = "atlas",
		conflicts = {},
		tasks = {
			{
				id = "single-card",
				projectId = "atlas",
				originChatId = "manual",
				title = "Audit the current empty states",
				goal = "Review empty states",
				domain = "general",
				updatedAt = now - 3600,
				execution = { kind = "single", implementer = { harness = "claude", model = "Claude Sonnet" } },
				status = { kind = "proposed" },
			},
			{
				id = "multi-card",
				projectId = "atlas",
				originChatId = "manual",
				title = "Define illustration and layout requirements",
				goal = "Compare three implementations",
				domain = "general",
				updatedAt = now - 7200,
				execution = {
					kind = "multiImplementationSharedReviewer",
					implementers = {
						{ harness = "claude", model = "Claude Sonnet" },
						{ harness = "codex", model = "GPT-5.3-Codex" },
						{ harness = "gemini", model = "Gemini 2.5 Pro" },
					},
				},
				status = { kind = "needsHumanReview" },
			},
		},
	})
	app:frames(20)

	expect(app:has('#task-card-single-card >> "Audit the current empty states"')).to_be(true)
	expect(app:has('#task-card-multi-card >> "Define illustration and layout requirements"')).to_be(true)
	expect(app:has('#task-card-multi-card >> "Compare 3"')).to_be(true)
	expect(app:has('#task-card-single-card >> "Bakeoff"')).to_be(false)
	expect(app:has('#task-card-multi-card >> "Bakeoff"')).to_be(false)
	expect(app:has('#task-card-single-card >> "proposed"')).to_be(false)
	expect(app:has('#task-card-single-card >> "1 implementer"')).to_be(false)

	local action_x = box(app, '#task-card-multi-card >> "Compare 3"')
	local time_x = box(app, '#task-card-multi-card >> "2h"')
	expect(time_x > action_x).to_be(true)

	app:click("#task-card-multi-card")
	app:frames(15)
	expect(app:has("#task-focus-chat-header")).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("focused taskboard switches model threads and exposes project chat and output controls", function()
	local app = open_taskboard()
	app:resize(1800, 900)
	local pool = {
		projectId = "atlas", conflicts = {},
		tasks = { {
			id = "focus-design", projectId = "atlas", originChatId = "a2",
			title = "Define illustration and layout requirements", goal = "Define empty-state layouts.",
			domain = "general", status = { kind = "proposed" },
			execution = {
				kind = "multiImplementationSharedReviewer",
				implementers = {
					{ harness = "antigravity", model = "gemini" },
					{ harness = "grok", model = "grok-4.7" },
					{ harness = "claude", model = "sonnet" },
				},
				sharedReviewer = { harness = "codex", model = "gpt" },
			},
		} },
	}
	app:set_state("tasks.pool", pool)
	app:frames(20)
	app:click('"Define illustration and layout requirements"')
	app:frames(30)
	expect(app:error()).to_be_nil()
	expect(app:has("#task-focus-chat-header >> #task-focus-model-1")).to_be(true)
	expect(app:has("#task-focus-chat-options")).to_be(true)
	expect(app:has("#task-focus-tools-add")).to_be(true)
	expect(app:has("#task-focus-tools-layout")).to_be(true)
	app:set_state("previews", { chat = "a2", ready = true, services = {
		{ id = "task-web", name = "Task dev server", port = 3000, url = "http://localhost:3000" },
	} })
	app:frames(10)
	expect(app:has('#task-focus-outputs >> role:button "Task dev server"')).to_be(true)
	app:click('#task-focus-outputs >> role:button "Task dev server"')
	app:frames(10)
	local scoped_tools = app:state("panel_sessions")["workspace:task:atlas:focus-design:slot-1"]
	local preview = if scoped_tools then scoped_tools.tabs[1] else nil
	expect(preview and preview.url).to_be("http://localhost:3000/")
	local function expect_close_at_edge()
		local header_x, _, header_w = box(app, "#task-focus-outputs-header")
		local close_x, _, close_w = box(app, "#task-focus-tools-close")
		local inset = header_x + header_w - close_x - close_w
		expect(inset >= 0 and inset < 16).to_be(true)
	end
	expect_close_at_edge()
	expect(app:has("#task-focus-close")).to_be(true)
	expect(app:has('#task-focus-message >> "Define empty-state layouts."')).to_be(true)
	app:click("#task-focus-run")
	app:frames(15)
	expect(app:state("calls"):find("approve-task:atlas::focus-design:false", 1, true) ~= nil).to_be(true)

	local _, _, output_w = box(app, "#task-focus-outputs")
	app:drag("#task-focus-divider", '#task-focus-outputs-header >> role:tab "Web preview"')
	app:frames(15)
	expect(select(3, box(app, "#task-focus-outputs")) < output_w).to_be(true)
	expect_close_at_edge()

	app:click("#task-focus-model-2")
	app:frames(20)
	expect(app:has('#task-focus-thread >> "grok-4.7"')).to_be(true)
	app:click('#task-focus-outputs-header >> role:tab "Diff"')
	app:frames(20)
	expect(app:has('#task-focus-outputs >> "No diff summary recorded yet."')).to_be(true)

	app:click("#task-focus-tools-close")
	app:frames(15)
	expect(select(3, box(app, "#task-focus-outputs-header"))).to_be(0)
	app:click("#task-focus-toggle-outputs")
	app:frames(15)
	expect(app:has("#task-focus-outputs-header")).to_be(true)
	expect(app:has('#task-focus-outputs >> "No diff summary recorded yet."')).to_be(true)

	pool.tasks[1].updatedAt = 30
	app:set_state("tasks.pool", pool)
	app:frames(20)
	expect(app:has('#task-focus-thread >> "grok-4.7"')).to_be(true)
	expect(app:has('#task-focus-outputs >> "No diff summary recorded yet."')).to_be(true)

	expect(app:has('role:button "Close Diff"')).to_be(false)
	local _, _, diff_width = box(app, 'role:tab "Diff"')
	app:hover('role:tab "Diff"')
	expect(app:has('role:button "Close Diff"')).to_be(true)
	expect(app:has('role:button "Close Web preview"')).to_be(false)
	expect(select(3, box(app, 'role:tab "Diff"'))).to_be(diff_width)
	app:hover("#task-focus-tools-add")
	expect(app:has('role:button "Close Diff"')).to_be(false)
	app:hover('role:tab "Diff"')
	app:click('role:button "Close Diff"')
	app:frames(15)
	expect(app:has('role:tab "Diff"')).to_be(false)
	app:click('role:tab "Check logs"')
	expect(app:has('#task-focus-outputs >> "Output from verification commands will appear here after the checks run."')).to_be(true)
	app:hover('role:tab "Web preview"')
	app:click('role:button "Close Web preview"')
	app:frames(15)
	app:hover('role:tab "Check logs"')
	app:click('role:button "Close Check logs"')
	app:frames(15)
	expect(app:has('role:tab "Check logs"')).to_be(false)
	local task_route = app:state("shell_route_path")
	app:click("#task-focus-tools-add")
	app:frames(15)
	app:click('role:option "Diff (task tab)"')
	app:frames(15)
	expect(app:has('role:tab "Diff"')).to_be(true)
	local tab_x, _, tab_w = box(app, 'role:tab "Diff"')
	expect(box(app, "#task-focus-tools-add") - tab_x - tab_w < 16).to_be(true)
	expect_close_at_edge()

	app:click("#task-focus-tools-add")
	app:frames(15)
	app:click('role:option "Files"')
	app:frames(30)
	expect(app:has('#task-focus-outputs-header >> role:tab "Files"')).to_be(true)
	app:click("#task-focus-tools-add")
	app:click('role:option "Browser"')
	app:frames(15)
	expect(app:has('#task-focus-outputs-header >> role:tab "Browser"')).to_be(true)

	app:click("#task-focus-tools-layout")
	app:click("#task-focus-tools-move-left")
	app:frames(20)
	expect(box(app, "#task-focus-outputs-header") < box(app, "#task-focus-chat-header")).to_be(true)
	app:click("#task-focus-tools-layout")
	app:click("#task-focus-tools-fill")
	app:frames(20)
	expect(select(3, box(app, "#task-focus-chat-header"))).to_be(0)
	app:click("#task-focus-tools-layout")
	app:click("#task-focus-tools-restore")
	app:frames(20)
	expect(app:has('#task-focus-thread >> "grok-4.7"')).to_be(true)
	expect(app:has('#task-focus-outputs-header >> role:tab "Browser"')).to_be(true)
	for _, edge in { "top", "bottom", "right" } do
		app:click("#task-focus-tools-layout")
		app:click("#task-focus-tools-move-" .. edge)
		app:frames(20)
		local output_x, output_y = box(app, "#task-focus-outputs-header")
		local chat_x, chat_y = box(app, "#task-focus-chat-header")
		expect(if edge == "top" then output_y < chat_y elseif edge == "bottom" then output_y > chat_y else output_x > chat_x).to_be(true)
	end
	app:click("#task-focus-tools-split-direction")
	app:click("#task-focus-tools-split-bottom")
	app:frames(20)
	expect(app:has("#task-focus-outputs >> #workspace-pane-tools-1")).to_be(true)
	expect(app:state("shell_route_path")).to_be(task_route)
	expect(app:error()).to_be_nil()
end)

test("focused taskboard renders the real worker chat and composer when an attempt has a conversation", function()
	local app = open_taskboard()
	app:resize(1800, 900)
	app:set_state("fixture.chats", {
		["worker-1"] = {
			session = { id = "worker-1", project = "atlas", device = "mac", state = "ready", title = "Worker chat" },
			messages = { { id = "worker-message", role = "assistant", text = "The design is in progress." } },
		},
	})
	app:set_state("tasks.pool", {
		projectId = "atlas", conflicts = {},
		tasks = { {
			id = "focus-live", projectId = "atlas", originChatId = "a2",
			title = "Draft the design", goal = "Define the layout.", domain = "general",
			status = { kind = "inProgress" },
			execution = { kind = "single", implementer = { harness = "codex", model = "gpt" } },
			attempts = { { id = "attempt-1", childChatId = "worker-1", implementer = { harness = "codex", model = "gpt" } } },
		} },
	})
	app:frames(20)
	app:click('#task-card-focus-live')
	app:frames(30)
	expect(app:error()).to_be_nil()
	expect(app:has('#task-focus-thread >> "The design is in progress."')).to_be(true)
	expect(app:has('#task-focus-thread >> #lane-composer-task-focus-worker-1')).to_be(true)
	app:click("#task-focus-chat-options")
	app:frames(15)
	app:click('role:option "Back to Kanban board"')
	app:frames(15)
	expect(app:has("#task-focus-chat-header")).to_be(false)
	expect(app:state("split_lanes")["task-focus-worker-1"]).to_be_nil()
	expect(app:error()).to_be_nil()
end)

test("workflow stage tabs switch traces while comparison stays task-wide", function()
	local app = open_taskboard()
	app:resize(1800, 900)
	local function stage(id, name, kind)
		return { id = id, name = name, kind = kind, models = {} }
	end
	local function attempt(id, label, track, chat, stage_id)
		return {
			id = id, label = label, workflowTrackId = track, status = "passed", generation = 1,
			baseRevision = "1234567", candidateRevision = "abcdef0",
			implementer = { harness = "codex", model = "gpt" },
			stageTraces = { [stage_id] = { agents = { { chatId = chat, model = { harness = "codex", model = "gpt" } } } } },
		}
	end
	local design = { stage("plan", "Prototype", "work"), stage("implementation", "Implement", "work"), stage("qa", "Visual QA", "check") }
	local code = { stage("patch", "Write patch", "work"), stage("test", "Build & test", "check"), stage("feedback", "Agent feedback", "review") }
	local task = {
		id = "stage-tabs", projectId = "atlas", originChatId = "a2", title = "Stage tabs", goal = "Exercise the task workflow.",
		status = { kind = "needsHumanReview" }, version = 2, attemptGeneration = 1,
		execution = { kind = "single", implementer = { harness = "codex", model = "gpt" } },
		sdlcStages = design,
		sdlcTracks = { { id = 1, name = "Design-first", stages = design }, { id = 2, name = "Code-first", stages = code } },
		attempts = {
			attempt("illustrated", "Illustrated", 1, "trace-illustrated", "implementation"),
			attempt("minimal", "Minimal", 1, "trace-minimal", "implementation"),
			attempt("inline", "Inline", 2, "trace-inline-feedback", "feedback"),
		},
	}
	local chats = {}
	for _, id in { "trace-illustrated", "trace-minimal", "trace-inline-feedback" } do
		chats[id] = {
			session = { id = id, project = "atlas", device = "mac", state = "ready", title = id },
			messages = { { id = "turn-" .. id, role = "assistant", text = "Message from " .. id } },
		}
	end
	app:set_state("fixture.chats", chats)
	app:set_state("tasks.pool", { projectId = "atlas", conflicts = {}, tasks = { task } })
	app:frames(20)
	app:click("#task-card-stage-tabs")
	app:frames(25)
	expect(app:has('role:tab "Prototype"')).to_be(true)
	expect(app:has('"Message from trace-illustrated"')).to_be(true)
	expect(app:has("#task-stage-revision")).to_be(true)
	app:click('role:tab "Minimal"')
	app:frames(20)
	expect(app:has('"Message from trace-minimal"')).to_be(true)
	app:click("#task-compare")
	app:frames(10)
	app:click("#task-compare-minimal")
	app:frames(10)
	expect(app:has("#task-confirm-implementation")).to_be(true)
	expect(app:has('#task-focus-chat-header >> #task-compare')).to_be(true)
	expect(app:has('#task-focus-chat-header >> #task-focus-chat-options')).to_be(true)
	expect(app:has('#task-focus-chat-switcher')).to_be(false)
	app:click('role:button "Workflow track"')
	app:frames(10)
	app:click('role:menuitem "Code-first"')
	app:frames(15)
	expect(app:has('role:tab "Prototype"')).to_be(false)
	expect(app:has('role:tab "Write patch"')).to_be(true)
	expect(app:has("#task-compare-inline")).to_be(true)
	expect(app:has('#task-confirm-implementation >> "Use Minimal"')).to_be(true)
	app:click('role:tab "Agent feedback"')
	app:frames(20)
	expect(app:has('"Message from trace-inline-feedback"')).to_be(true)
	expect(app:has("#lane-composer-task-focus-trace-inline-feedback")).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("chat Tasks opens only work from the originating conversation in its side pane", function()
	local app = open_taskboard()
	app:resize(1650, 860)
	app:click("#tasks-chat-manager")
	app:frames(60)
	local chat = "project-orchestrator-atlas"
	local function task(id, origin, status)
		return {
			id = id, originChatId = origin, projectId = "atlas", title = id, goal = id,
			status = { kind = status },
			execution = { kind = "single", implementer = { harness = "codex", model = "gpt" } },
			sdlcStages = { { id = "prototype", name = "Prototype", kind = "work", models = {} } },
		}
	end
	app:set_state("tasks.project_pools", { atlas = { projectId = "atlas", conflicts = {}, tasks = {
		task("chat-running", chat, "inProgress"),
		task("chat-proposed", chat, "proposed"),
		task("other-running", "a2", "inProgress"),
	} } })
	app:click('role:button "Add workspace tool"')
	app:frames(15)
	app:click('role:option "Tasks"')
	app:frames(25)
	expect(app:has("#chat-tasks-pane")).to_be(true)
	expect(app:has("#chat-task-chat-running")).to_be(true)
	expect(app:has("#chat-task-chat-proposed")).to_be(false)
	expect(app:has("#chat-task-other-running")).to_be(false)
	app:click("#chat-task-chat-running")
	app:frames(20)
	expect(app:has('#chat-tasks-pane >> role:tab "Prototype"')).to_be(true)
	expect(app:has("#chat-composer")).to_be(true)
	expect(app:state("shell_route_path")).to_be("/session/" .. chat)
	app:click("#chat-tasks-back")
	app:frames(15)
	expect(app:has("#chat-task-chat-running")).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("taskboard keeps verification and delivery separate for the selected revision", function()
	local app = open_taskboard()
	app:resize(1800, 900)
	local function show(verified: boolean)
		app:set_state("tasks.pool", {
			projectId = "atlas", conflicts = {},
			tasks = { {
				id = "candidate", projectId = "atlas", originChatId = "a2", version = if verified then 2 else 1,
				title = "Add field", goal = "Include a field", domain = "general",
				status = { kind = "needsHumanReview" }, selectedAttemptId = "a", selectedCandidateRevision = "abcd123",
				execution = { kind = "single", implementer = { harness = "codex", model = "gpt" } },
				verification = { commands = { "cargo test" } },
				sdlcStages = {
					{ id = "implementation", kind = "work", name = "Implementation", models = {} },
					{ id = "check", kind = "check", name = "Tests", commands = { "cargo test" }, models = {} },
				},
				attempts = { { id = "a", ciResults = { { command = "cargo test", passed = true } }, status = "passed", baseRevision = "123abcd", candidateRevision = "abcd123",
					verifiedVersion = if verified then 2 else nil, implementer = { harness = "codex", model = "gpt" } } },
			} },
		})
		app:frames(20)
	end
	show(false)
	app:click("#task-card-candidate")
	app:frames(25)
	expect(app:has('role:button "Verify candidate"')).to_be(true)
	expect(app:has('role:button "Approve and integrate"')).to_be(false)
	app:click('role:button "Verify candidate"')
	app:frames(10)
	expect(app:state("calls")).to_contain("delivery:candidate:abcd123:1:false:cargo test")
	show(true)
	expect(app:has('role:button "Approve and integrate"')).to_be(true)
	app:click('role:button "Approve and integrate"')
	app:frames(10)
	expect(app:state("calls")).to_contain("delivery:candidate:abcd123:2:true:cargo test")
	app:click('role:button "Project context"')
	app:frames(15)
	expect(app:has('"Use main for delivery"')).to_be(true)
	app:click('role:button "Pin first"')
	app:frames(8)
	expect(app:has('role:button "Unpin"')).to_be(true)
	app:click('role:button "Exclude from assignment"')
	app:frames(8)
	expect(app:state("calls")).to_contain("decisions:candidate:d1:exclude")
	expect(app:has('role:button "Include in next assignment"')).to_be(true)
	app:click('role:button "Preview assignment decisions"')
	app:frames(8)
	expect(app:has('"0 included · 1 omitted · 0 of 8192 bytes"')).to_be(true)
	app:click('role:button "Preview assignment decisions"')
	app:frames(8)
	expect(app:has('role:button "Build and launch"')).to_be(true)
	app:click('role:button "Save workflow"')
	app:frames(10)
	expect(app:state("calls")).to_contain("workflow:Add field:cargo test")
	app:click('role:button "Build and launch"')
	app:frames(12)
	app:type('role:textbox "Control name or view (optional)"', "Submit")
	app:type('role:textbox "View, steps and requested correction"', "Fix button")
	app:click('role:button "Request correction"')
	app:frames(8)
	expect(app:state("calls")).to_contain("preview:candidate:correct:run-local:abcd123:Control or view: Submit\nFix button")
	app:click('role:button "Stop preview"')
	app:frames(8)
	expect(app:state("calls")).to_contain("preview:candidate:stop:run-local:abcd123")
	app:click('role:button "List local previews"')
	app:frames(10)
	app:click('role:button "Stop 12345678"')
	app:frames(10)
	expect(app:state("calls")).to_contain("preview:candidate:stop:run-old:123456789")
	expect(app:has('role:button "Stop 12345678"')).to_be(false)
	expect(app:error()).to_be_nil()
end)

test("taskboard summary requires the full selected revision on the target across chats", function()
	local app = open_taskboard()
	app:resize(1800, 900)
	local function show(version: number, received: string, target: string)
		local execution = { kind = "single", implementer = { harness = "codex", model = "gpt" } }
		app:set_state("tasks.pool", { projectId = "atlas", conflicts = {}, tasks = {
			{ id = "engine", projectId = "atlas", originChatId = "a1", title = "Expose revision", version = version,
				status = { kind = "needsHumanReview" }, execution = execution, selectedCandidateRevision = "abcdef0123",
				integrationReceipts = { { verified = true, candidateRevision = received, targetRef = target } } },
			{ id = "board", projectId = "atlas", originChatId = "a2", title = "Display revision",
				status = { kind = "queued" }, execution = execution, declaredDeps = { "engine" }, targetRef = "main" },
		} })
		app:frames(20)
	end
	show(1, "abcdef0456", "main")
	app:click("#tasks-view-summary")
	app:frames(20)
	expect(app:has('#task-summary >> "Needs abcdef0 on main · queued"')).to_be(true)
	expect(app:has('#task-summary >> "Ready"')).to_be(false)
	show(2, "abcdef0123", "feature")
	expect(app:has('#task-summary >> "needsHumanReview · Selected abcdef0 · feature · abcdef0"')).to_be(true)
	expect(app:has('#task-summary >> "abcdef0 is on feature only. · queued"')).to_be(true)
	expect(app:has('#task-summary >> "Ready"')).to_be(false)
	show(3, "abcdef0123", "main")
	expect(app:has('#task-summary >> "Ready"')).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("taskboard summary flags affected paths without opening a worker", function()
	local app = open_taskboard()
	app:resize(1800, 900)
	app:set_state("tasks.pool", { projectId = "atlas", conflicts = {}, tasks = { {
		id = "report", projectId = "atlas", originChatId = "a2",
		title = "Review this change", goal = "Read the model", domain = "general",
		expectedPaths = { "src/model.rs" }, status = { kind = "completed" },
		execution = { kind = "single", implementer = { harness = "codex", model = "gpt" } },
	} } })
	app:frames(12)
	app:click("#tasks-view-summary")
	app:frames(20)
	app:set_state("files.git", { ["tasks:atlas"] = { ["src/model.rs"] = "modified" } })
	app:frames(10)
	expect(app:has('#task-summary >> "completed · Review local changes to src/model.rs"')).to_be(true)
	app:set_state("files.git", { ["tasks:atlas"] = {} })
	app:frames(10)
	expect(app:has('#task-summary >> "No local changes"')).to_be(true)
	expect(app:has("#task-focus-chat-header")).to_be(false)
	expect(app:error()).to_be_nil()
end)
