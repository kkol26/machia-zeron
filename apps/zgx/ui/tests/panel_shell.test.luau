-- The right panel in the main window (A's ui/shell_fixture.luau, read as it
-- is): closing a chat's last tab closes that chat's panel, easing shut as
-- the title bar's toggle closes it, and leaves the other chats' alone;
-- opened again, it shows its empty page, its block a little over the
-- panel's middle, level with where a new chat's composer stands.

local function eventually(app: any, ok: () -> boolean, ms: number?): boolean
	local tries = math.ceil((ms or 15000) / 50)
	for _ = 1, tries do
		if ok() then
			return true
		end
		app:wait('"never shown, only waited past"', { timeout_ms = 50 })
	end
	return ok()
end

-- Whether chat `id`'s panel is open (the shell's own state).
local function panel_open(app: any, id: string): boolean
	return ((app:state("shell_panel_open") :: any) or {})[id] == true
end

-- How wide the panel's column stands now.
local function panel_width(app: any): number
	for line in app:tree("#shell-files"):gmatch("[^\n]+") do
		if line:find(" #shell-files", 1, true) then
			return tonumber(line:match(" %-?%d+,%-?%d+ (%d+)x%d+")) or 0
		end
	end
	return 0
end

-- Where node `#id` stands in the window: x, y, w, h.
local function box(app: any, id: string): { x: number, y: number, w: number, h: number }?
	for line in app:tree(`#{id}`):gmatch("[^\n]+") do
		if line:find(` #{id} `, 1, true) or line:sub(-#id - 2) == ` #{id}` then
			local x, y, w, h = line:match(" (%-?%d+),(%-?%d+) (%d+)x(%d+)")
			if x then
				return { x = tonumber(x) :: number, y = tonumber(y) :: number, w = tonumber(w) :: number, h = tonumber(h) :: number }
			end
		end
	end
	return nil
end

local function show_chat(app: any, title: string)
	app:click(`#shell-sidebar >> role:button "{title}"`)
	app:frames(20)
end

-- Its panel open with a file viewer's tab in it.
local function open_files_tab(app: any)
	app:command("shell.toggle_files")
	expect(app:wait("#panel-open-files", { timeout_ms = 15000 })).to_be(true)
	-- (Opened all the way: it eases in.)
	local last = -1
	expect(eventually(app, function(): boolean
		app:frames(5)
		local w = panel_width(app)
		local still = w > 300 and w == last
		last = w
		return still
	end)).to_be(true)
	app:click("#panel-open-files")
	expect(app:wait("#panel-strip >> role:tab", { timeout_ms = 15000 })).to_be(true)
	app:frames(30)
end

test("chat summary opens in the tools pane with context, tasks and produced artifacts", function()
	local app = mount("shell_fixture.luau")
	app:resize(1500, 900)
	app:set_state("fixture.chats", { b1 = {
		session = {
			id = "b1", state = "ready", title = "Ship the release", project = "borealis", device = "box", harness = "claude-code",
			context_tokens = 52000, context_window = 200000,
			todos = { { id = "todo0", text = "Prepare the release brief", state = "done" } },
			tasks = { { id = "process1", kind = "process", name = "Watch package build" } },
		},
		messages = {
			{ id = "request", role = "user", text = "Prepare the release brief.", attachments = {
				{ kind = "file", name = "release-checklist.md" },
			} },
			{ id = "result", role = "assistant", text = "The release brief is ready." },
		},
		context_report = {
			totalTokens = 52000, maxTokens = 200000, isAutoCompactEnabled = true, autoCompactThreshold = 180000,
			saved = true, detail = "full",
			categories = {
				{ name = "System tools (deferred)", tokens = 3600 },
				{ id = "messages", name = "Messages", tokens = 37000, kind = "used" },
				{ id = "mcp_tools", name = "MCP tools", tokens = 6000, kind = "used" },
				{ id = "system_tools", name = "System tools", tokens = 4000, kind = "used" },
				{ id = "system_prompt", name = "System prompt", tokens = 2500, kind = "used" },
				{ id = "skills", name = "Skills", tokens = 2000, kind = "used" },
				{ id = "mcp_instructions", name = "MCP server instructions", tokens = 500, kind = "used" },
				{ id = "autocompact_buffer", name = "Auto-compaction buffer", tokens = 20000, kind = "buffer" },
				{ id = "free_space", name = "Free space", tokens = 128000, kind = "free" },
				{ id = "mcp_tools_deferred", name = "MCP tools (deferred)", tokens = 12100, kind = "deferred" },
			},
			mcpTools = {
				{ name = "check_release", serverName = "Build", tokens = 6000, isLoaded = true },
				{ name = "create_release", serverName = "Build", tokens = 12100, isLoaded = false },
				{ name = "older_tool", serverName = "Build", tokens = 120 },
			},
			systemTools = { { name = "Read workspace file", tokens = 4000 } },
			deferredBuiltinTools = { { name = "Spawn worker", tokens = 3600 } },
			skills = { skillFrontmatter = { { name = "Release checklist skill", tokens = 2000 } } },
			messageBreakdown = { toolCallTokens = 700, toolResultTokens = 1200, attachmentTokens = 300,
				toolCallsByType = { { name = "check_release", callTokens = 700, resultTokens = 1200 } } },
		},
		context_tools = {
			{ kind = "exec", count = 2, estimated_tokens = 190 },
			{ kind = "mcp", server = "Build", name = "check_release", count = 1, estimated_tokens = 85 },
		},
	} })
	app:set_state("tasks.project_pools", { borealis = { tasks = {
		{ id = "board1", title = "Audit release checks", originChatId = "b1", status = { kind = "failed" } },
		{ id = "board2", title = "Another chat's task", originChatId = "b2", status = { kind = "inProgress" } },
		{ id = "board3", title = "Ship final changelog", originChatId = "b1", status = { kind = "completed" } },
		{ id = "board4", title = "Verify Windows installer", originChatId = "b1", status = { kind = "inProgress" } },
		{ id = "board5", title = "Queue smoke test run", originChatId = "b1", status = { kind = "queued" } },
	} } })
	app:set_state("chat.subagents", { { ref = "agent1", title = "Verify the checklist", status = "done" } })
	app:frames(30)
	show_chat(app, "Write the docs")
	app:click("#chat-header-project-switcher")
	expect(app:wait('role:option "Borealis"', { timeout_ms = 3000 })).to_be(true)
	app:click('role:option "Borealis"')
	expect(app:wait('#page-title >> "Ship the release"', { timeout_ms = 3000 })).to_be(true)
	app:click("#chat-header-environment")
	expect(app:wait("#workspace-summary-details", { timeout_ms = 3000 })).to_be(true)
	app:frames(20)
	expect(app:has('#workspace-summary-branch >> "No ref"')).to_be(true)
	expect(app:has('#workspace-summary-changes >> "Code changes"')).to_be(true)
	expect(app:has("#workspace-summary-context-usage")).to_be(false)
	app:click('role:button "Context"')
	expect(app:wait('#workspace-summary-context-usage >> "52,000 / 200,000 tokens"', { timeout_ms = 3000 })).to_be(true)
	expect(app:wait('#workspace-summary-context-usage >> "Auto-compact at 180,000 tokens"', { timeout_ms = 3000 })).to_be(true)
	expect(app:has('#workspace-summary-context-usage >> "Last saved context breakdown."')).to_be(true)
	for _, row in {
		{ "messages", "37,000", "18.5%" }, { "mcp_tools", "6,000", "3.0%" }, { "system_tools", "4,000", "2.0%" },
		{ "system_prompt", "2,500", "1.2%" }, { "skills", "2,000", "1.0%" }, { "mcp_instructions", "500", "0.2%" },
		{ "autocompact_buffer", "20,000", "10.0%" }, { "free_space", "128,000", "64.0%" },
		{ "mcp_tools_deferred", "12,100", "—" }, { "system_tools_deferred", "3,600", "—" },
	} do
		local selector = `#workspace-summary-context-usage >> #context-category-{row[1]}`
		expect(app:has(`{selector} >> "{row[2]}"`)).to_be(true)
		expect(app:has(`{selector} >> "{row[3]}"`)).to_be(true)
	end
	expect(app:has('#workspace-summary-details >> "release-checklist.md"')).to_be(true)
	for _, group in {
		{ "mcp_loaded", "Loaded MCP tools", "Build · check_release", "6,000" },
		{ "system_tools", "System tools", "Read workspace file", "4,000" },
		{ "mcp_deferred", "Deferred MCP tools", "Build · create_release", "12,100" },
		{ "system_tools_deferred", "Deferred system tools", "Spawn worker", "3,600" },
		{ "mcp_unclassified", "MCP tools with unknown load status", "Build · older_tool", "120" },
		{ "skills", "Skills by name", "Release checklist skill", "2,000" },
		{ "message_tokens", "Message token breakdown", "Tool call tokens", "700", "Tool result tokens", "1,200" },
		{ "tool_tokens_by_name", "Tool tokens by name", "700 call · 1,200 result" },
	} do
		local detail = `#workspace-summary-details >> #context-detail-{group[1]}`
		local selector = `{detail} >> role:button "{group[2]}"`
		local viewport = box(app, "workspace-summary-details") :: { y: number, h: number }
		local _, y = app:tree(selector):match(" (%-?%d+),(%-?%d+) %d+x%d+")
		if y then
			local delta = tonumber(y) - viewport.y
			if delta < 0 or delta > viewport.h - 50 then
				app:scroll("#workspace-summary-details", delta - 100)
				app:frames(20)
			end
		end
		app:click(selector)
		for i = 3, #group do expect(app:has(`{detail} >> "{group[i]}"`)).to_be(true) end
		app:click(selector)
	end
	app:scroll("#workspace-summary-details", -2000)
	app:frames(20)
	app:click('role:button "Context"')
	expect(app:has("#workspace-summary-context-usage")).to_be(false)
	for _, pair in {
		{ "Tasks", "Prepare the release brief" }, { "Project tasks", "Audit release checks" },
		{ "Subagents", "Verify the checklist" }, { "Background tasks", "Watch package build" },
	} do
		local selector = `#workspace-summary-details >> role:button "{pair[1]}"`
		app:click(selector)
		expect(app:has(`#workspace-summary-details >> "{pair[2]}"`)).to_be(true)
		app:click(selector)
	end
	expect(app:has('#workspace-summary-details >> "Project brief"')).to_be(true)
	expect(app:has('#workspace-summary-details >> role:button "Latest reply"')).to_be(false)
	expect(app:has('#workspace-summary-details >> "Another chat\'s task"')).to_be(false)
	expect(app:has('#workspace-summary-details >> "Release source notes"')).to_be(false)
	app:key("Escape")

	app:click("#chat-header-split")
	expect(app:wait("#panel-open-summary", { timeout_ms = 3000 })).to_be(true)
	app:frames(30)
	app:click("#panel-open-summary")
	expect(app:wait('#chat-summary-view >> "Project brief"', { timeout_ms = 3000 })).to_be(true)
	expect(app:has('#chat-summary-view >> "Prepare the release brief"')).to_be(true)
	expect(app:has('#chat-summary-view >> "Watch package build"')).to_be(true)
	expect(app:has('#chat-summary-view >> "Audit release checks"')).to_be(true)
	expect(app:has('#chat-summary-view >> "Ship final changelog"')).to_be(true)
	expect(app:has('#chat-summary-view >> "Verify Windows installer"')).to_be(true)
	expect(app:has('#chat-summary-view >> "Queue smoke test run"')).to_be(true)
	expect(app:has('#chat-summary-view >> "Verify the checklist"')).to_be(true)
	expect(app:has('#chat-summary-view >> role:button "Latest reply"')).to_be(false)
	expect(app:has('#chat-summary-view >> "Research notes"')).to_be(false)
	expect(app:has('#chat-summary-view >> "Another chat\'s task"')).to_be(false)
	app:click('#chat-summary-view >> #summary-project-task-board1')
	expect(app:wait('#panel-strip >> role:tab "Tasks"', { timeout_ms = 3000 })).to_be(true)
	expect(app:wait('#chat-tasks-pane >> "Audit release checks"', { timeout_ms = 3000 })).to_be(true)
	app:click('#panel-strip >> role:tab "Summary"')
	app:click("#summary-artifact-brief")
	expect(app:wait('#panel-strip >> role:tab "Project brief"', { timeout_ms = 3000 })).to_be(true)
	expect(app:wait('#library-artifact-preview >> "Release snapshot contents"', { timeout_ms = 3000 })).to_be(true)
	expect(app:state("fixture_opened_artifact")).to_be("")
	app:click('#panel-strip >> role:tab "Summary"')
	app:click('#chat-summary-view >> #workspace-summary-changes')
	expect(app:wait('#panel-strip >> role:tab "Changes"', { timeout_ms = 3000 })).to_be(true)
	app:click("#chat-header-environment")
	app:click("#workspace-summary-details >> #summary-artifact-brief")
	expect(app:wait('#library-artifact-preview >> "Release snapshot contents"', { timeout_ms = 3000 })).to_be(true)
	expect(app:has("#workspace-summary-details")).to_be(false)
	app:click("#chat-header-environment")
	expect(app:wait("#workspace-summary-details", { timeout_ms = 3000 })).to_be(true)
	app:click('#workspace-summary-details >> role:button "Project tasks"')
	app:click("#workspace-summary-details >> #summary-project-task-board3")
	expect(app:wait('#chat-tasks-pane >> "Ship final changelog"', { timeout_ms = 3000 })).to_be(true)
	expect(app:has("#workspace-summary-details")).to_be(false)
	expect(app:state("fixture_opened_artifact")).to_be("")
	local count = 0
	for _, tab in app:state("panel_sessions")["chat:b1"].tabs do
		if tab.artifact == "brief" then count += 1 end
	end
	expect(count).to_be(1)
	local chats = table.clone(app:state("fixture.chats"))
	chats.b1 = table.clone(chats.b1)
	chats.b1.session = table.clone(chats.b1.session)
	chats.b1.session.harness = "codex"
	chats.b1.session.context_call = { input = 50000, cachedInput = 20000, output = 2000, reasoningOutput = 1500 }
	chats.b1.context_report = {
		harness = "codex", saved = true,
		inventory = {
			mcpTools = { { name = "read_page", serverName = "Docs", tokens = 320 } },
			skills = { { name = "release-review", tokens = 76 } },
		},
	}
	app:set_state("fixture.chats", chats)
	app:frames(10)
	app:click("#chat-header-environment")
	app:click('#workspace-summary-details >> role:button "Context"')
	expect(app:wait('#workspace-summary-context-usage >> "148,000"', { timeout_ms = 3000 })).to_be(true)
	local breakdown = "#workspace-summary-context-usage"
	for _, value in { "Cached input", "20,000", "Uncached input", "30,000", "Reasoning", "1,500", "Other output", "500" } do
		expect(app:has(`{breakdown} >> "{value}"`)).to_be(true)
	end
	local tool_calls = '#workspace-summary-details >> role:button "Tool calls in this chat"'
	expect(app:has(`{tool_calls} >> "3"`)).to_be(true)
	app:scroll("#workspace-summary-details", 360)
	app:frames(20)
	app:click(tool_calls)
	expect(app:has('#workspace-summary-details >> "Terminal commands"')).to_be(true)
	expect(app:has('#workspace-summary-details >> "Build · check_release"')).to_be(true)
	expect(app:has('#workspace-summary-context-usage >> "Tool call tokens"')).to_be(false)
	expect(app:has(`{breakdown} >> "Showing the recorded totals for this chat."`)).to_be(false)
	for _, row in {
		{ "recorded_system_tools", "190 tokens" }, { "recorded_mcp_tools", "85 tokens" },
		{ "available_mcp_tools", "320 tokens" }, { "available_skills", "76 tokens" },
	} do
		expect(app:wait(`{breakdown} >> #context-detail-{row[1]} >> "{row[2]}"`, { timeout_ms = 3000 })).to_be(true)
	end
	app:click('#workspace-summary-details >> #context-detail-available_skills >> role:button "Available skill listings"')
	expect(app:has(`{breakdown} >> "release-review"`)).to_be(true)
	expect(app:has(`{breakdown} >> "52,000 / 200,000 tokens"`)).to_be(true)
	chats.b1.session.harness = "opencode"
	chats.b1.session.context_call = nil
	chats.b1.context_report = {
		harness = "opencode", inventory = { workspaceSkills = { { name = "workspace-review", tokens = 48 } } },
	}
	app:set_state("fixture.chats", chats)
	expect(app:wait(`{breakdown} >> "Showing the recorded totals for this chat."`, { timeout_ms = 3000 })).to_be(true)
	expect(app:has(`{breakdown} >> "Cached input"`)).to_be(false)
	expect(app:has(`{breakdown} >> #context-detail-recorded_system_tools >> "190 tokens"`)).to_be(true)
	expect(app:has(`{breakdown} >> #context-detail-available_skills`)).to_be(false)
	expect(app:wait(`{breakdown} >> #context-detail-workspace_skills >> "48 tokens"`, { timeout_ms = 3000 })).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("the workspace chat header separates the transcript and shows model and workspace actions", function()
	local app = mount("shell_fixture.luau")
	app:resize(1320, 900)
	show_chat(app, "Write the docs")
	expect(app:has("#chat-header-add")).to_be(false)
	expect(app:has('#chat-header >> .project-icon >> "A"')).to_be(true)
	expect(app:has("#chat-header >> #chat-provider-provider-openai")).to_be(true)
	local header, transcript = box(app, "chat-header"), box(app, "chat-session")
	expect(header ~= nil and transcript ~= nil and transcript.y >= header.y + header.h).to_be(true)
	local title, switcher = box(app, "page-title"), box(app, "chat-header-switcher")
	expect(title ~= nil and title.w > 0 and title.w < 120).to_be(true)
	expect(switcher ~= nil and math.abs(switcher.x - (title.x + title.w)) <= 4).to_be(true)

	app:click("#chat-header-environment")
	expect(app:wait("#workspace-summary-details", { timeout_ms = 3000 })).to_be(true)
	expect(app:has("#workspace-summary-branch")).to_be(true)
	expect(app:has("#workspace-summary-new-side-chat")).to_be(true)
	expect(app:has('role:button "Actions"')).to_be(true)
	local summary, chat_body = box(app, "chat-summary-panel"), box(app, "chat-session")
	expect(summary ~= nil and chat_body ~= nil and chat_body.y == transcript.y).to_be(true)
	expect(summary.y >= header.y + header.h and summary.y - chat_body.y <= 16).to_be(true)
	expect(summary.x + summary.w <= chat_body.x + chat_body.w and (chat_body.x + chat_body.w) - (summary.x + summary.w) <= 16).to_be(true)
	app:key("Escape")
	expect(app:has("#workspace-summary-details")).to_be(false)

	local installed_apps: { any } = {
		{ id = "external", name = "File Explorer" },
		{ id = "fixture-vscode", name = "Visual Studio Code", image = "assets/icons/antigravity-mark.png" },
	}
	for i = 1, 9 do
		table.insert(installed_apps, { id = `fixture-tool-{i}`, name = `Workspace Tool {i}` })
	end
	app:set_state("workspace_open_apps", installed_apps)
	app:set_state("workspace_open_target", "external")
	expect(app:wait("#chat-header-open-app-fallback", { timeout_ms = 3000 })).to_be(true)
	app:set_state("workspace_open_target", "fixture-vscode")
	app:frames(5)
	expect(app:tree("#chat-header-open-workspace")).to_contain("Open in Visual Studio Code")
	expect(app:has("#chat-header-open-app-icon")).to_be(true)
	app:click("#chat-header-open-workspace-menu")
	expect(app:wait('role:option "Visual Studio Code"', { timeout_ms = 3000 })).to_be(true)
	expect(app:has('role:option "Copy workspace path"')).to_be(true)
	app:key("Escape")

	installed_apps[1].image = "missing-file-explorer-icon.png"
	app:set_state("workspace_open_apps", installed_apps)
	app:set_state("workspace_open_target", "external")
	expect(app:wait("#chat-header-open-app-fallback", { timeout_ms = 3000 })).to_be(true)

	app:click("#chat-header-project-switcher")
	expect(app:wait('role:option "Borealis"', { timeout_ms = 3000 })).to_be(true)
	app:click('role:option "Borealis"')
	expect(app:wait('#page-title >> "Ship the release"', { timeout_ms = 3000 })).to_be(true)
	expect(app:has('#chat-header >> .project-icon >> "B"')).to_be(true)
	expect(app:state("shell_workspace_project")).to_be("borealis")
	app:click("#chat-header-switcher")
	expect(app:has('role:option "Answer the review"')).to_be(true)
	expect(app:has('role:option "Write the docs"')).to_be(false)
	app:key("Escape")
	app:command("empty_projects")
	app:click("#chat-header-project-switcher")
	app:click('role:option "Ember"')
	expect(app:state("shell_workspace_project")).to_be("ember")
	expect(app:state("shell_project")).to_be("ember")
	expect(app:has("#page-title")).to_be(false)
	expect(app:error()).to_be_nil()
end)

test("compact workspace keeps the chat title and moves actions into More", function()
	local app = mount("shell_fixture.luau")
	app:resize(1320, 800)
	show_chat(app, "Fix the build")
	app:command("shell.toggle_files")
	app:resize(820, 800)
	app:frames(60)

	local header, title = box(app, "chat-header"), box(app, "page-title")
	expect(header ~= nil and title ~= nil and title.w > 0).to_be(true)
	expect(app:has('#page-title >> "Fix the build"')).to_be(true)
	app:command("long_titles")
	app:frames(20)
	local long_title, switcher = box(app, "page-title"), box(app, "chat-header-switcher")
	expect(long_title ~= nil and long_title.w > title.w and long_title.h > 0).to_be(true)
	expect(switcher ~= nil and math.abs(switcher.x - (long_title.x + long_title.w)) <= 4).to_be(true)
	for _, id in { "options", "environment", "split", "layout", "hide-splits" } do
		local button = box(app, "chat-header-" .. id)
		expect(button ~= nil and button.x + button.w <= header.x + header.w).to_be(true)
	end
	expect(box(app, "chat-header-open-workspace").w).to_be(0)
	app:set_state("workspace_open_apps", { { id = "external", name = "File Explorer" } })
	app:click("#chat-header-options")
	expect(app:has('role:option "Open in File Explorer"')).to_be(true)
	expect(app:has('role:option "Copy workspace path"')).to_be(true)
	expect(app:has('role:option "Copy conversation link"')).to_be(true)
	app:click('role:option "Toggle terminal"')
	expect(app:wait('#panel-strip >> role:tab "Terminal 1"', { timeout_ms = 3000 })).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("compact workspace switches to tool tabs with the same composer and restores the split", function()
	local app = mount("shell_fixture.luau")
	app:resize(1320, 800)
	show_chat(app, "Fix the build")
	app:command("shell.toggle_terminal")
	app:resize(820, 800)
	app:frames(60)
	app:type('#chat-composer >> role:textbox "Message"', "Keep this draft")
	expect(app:has("#floating-chat-title")).to_be(false)

	app:resize(760, 800)
	app:frames(60)
	expect(app:has('#floating-chat-title >> "Fix the build"')).to_be(true)
	expect(app:has('#panel-strip >> role:tab "Terminal 1"')).to_be(true)
	expect(app:tree("#chat-composer")).to_contain("Keep this draft")
	local tools, composer = box(app, "shell-files"), box(app, "chat-composer")
	expect(tools ~= nil and composer ~= nil and composer.x > tools.x
		and tools.x + tools.w - (composer.x + composer.w) <= 20).to_be(true)
	expect(app:tree('role:slider "Resize files"')).to_contain("hidden")

	app:resize(820, 800)
	app:frames(60)
	expect(app:has("#floating-chat-title")).to_be(false)
	expect(app:has('role:slider "Resize files"')).to_be(true)
	expect(app:tree("#chat-composer")).to_contain("Keep this draft")
	expect(app:state("shell_panel_expanded")["a1"]).to_be_nil()

	app:resize(760, 800)
	app:frames(60)
	app:click('role:button "Show conversation"')
	app:frames(60)
	expect(app:has('#page-title >> "Fix the build"')).to_be(true)
	expect(app:has("#floating-chat-title")).to_be(false)
	expect(app:tree("#chat-composer")).to_contain("Keep this draft")
	expect(app:error()).to_be_nil()
end)

test("workspace chat tab restores the transcript and keeps the draggable composer draft", function()
	local app = mount("shell_fixture.luau")
	app:resize(1320, 800)
	show_chat(app, "Fix the build")
	app:command("shell.toggle_files")
	expect(app:wait("#panel-open-browser", { timeout_ms = 3000 })).to_be(true)
	app:click("#panel-open-browser")
	app:resize(760, 800)
	app:frames(60)

	local chat_tab = '#panel-strip >> role:tab "Fix the build"'
	local tool_tab = '#panel-strip >> role:tab "Browser"'
	expect(app:has(chat_tab)).to_be(true)
	expect(app:has(tool_tab)).to_be(true)
	app:type('#chat-composer >> role:textbox "Message"', "Keep this draft")
	local before = box(app, "chat-composer")
	app:drag("#floating-chat-drag", "#workspace-chat-tab")
	app:frames(20)
	local dragged = box(app, "chat-composer")
	expect(dragged.x < before.x and dragged.y < before.y).to_be(true)
	local panel_strip = box(app, "panel-strip")
	expect(dragged.x >= panel_strip.x and dragged.y >= panel_strip.y + panel_strip.h).to_be(true)
	expect(app:tree("#chat-composer")).to_contain("Keep this draft")

	app:click("#floating-chat-restore")
	app:frames(20)
	expect(app:has("#floating-chat-title")).to_be(false)
	expect(app:tree("#panel-browser-tab1")).to_contain("hidden")
	local transcript = box(app, "chat-session")
	local tabs = box(app, "panel-strip")
	expect(transcript ~= nil and transcript.y >= tabs.y + tabs.h).to_be(true)
	expect(panel_open(app, "a1")).to_be(true)
	expect(app:tree("#chat-composer")).to_contain("Keep this draft")

	app:click(tool_tab)
	app:frames(20)
	expect(app:has("#floating-chat-title")).to_be(true)
	expect(box(app, "panel-browser-tab1").h > 0).to_be(true)
	expect(box(app, "chat-composer").y).to_be(dragged.y)
	app:click(chat_tab)
	expect(app:has("#floating-chat-title")).to_be(false)
	app:key("ArrowRight")
	expect(app:has("#floating-chat-title")).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("dragging the workspace divider past the split limit opens tool tabs", function()
	local app = mount("shell_fixture.luau")
	app:resize(1320, 800)
	show_chat(app, "Fix the build")
	app:command("shell.toggle_files")
	app:frames(60)

	app:drag('role:slider "Resize files"', "#chat-header-project-switcher")
	app:frames(60)
	expect(app:state("shell_panel_expanded")["a1"]).to_be(true)
	expect(app:has('#floating-chat-title >> "Fix the build"')).to_be(true)
	app:click("#panel-expand")
	app:frames(60)
	expect(app:has("#floating-chat-title")).to_be(false)
	expect(app:tree('role:slider "Resize files"'):find("hidden", 1, true)).to_be_nil()
	expect(app:error()).to_be_nil()
end)

test("workspace pane controls open tools and keep one Files viewer", function()
	local app = mount("shell_fixture.luau")
	app:resize(1320, 900)
	show_chat(app, "Write the docs")
	local split_button, frame, inset = box(app, "chat-header-split"), box(app, "chat-header-split-icon-frame"), box(app, "chat-header-split-icon-inset")
	expect(split_button ~= nil and frame ~= nil and inset ~= nil
		and frame.x >= split_button.x and frame.x + frame.w <= split_button.x + split_button.w
		and frame.y >= split_button.y and frame.y + frame.h <= split_button.y + split_button.h
		and inset.x >= frame.x and inset.x + inset.w <= frame.x + frame.w
		and inset.y >= frame.y and inset.y + inset.h <= frame.y + frame.h).to_be(true)
	app:click("#chat-header-layout")
	expect(app:wait("#chat-header-move-bottom", { timeout_ms = 3000 })).to_be(true)
	expect(app:has("#chat-header-fill")).to_be(false)
	app:key("Escape")
	app:click("#chat-header-split-direction")
	expect(app:wait("#chat-header-split-bottom", { timeout_ms = 3000 })).to_be(true)
	local menu, left, right = box(app, "chat-header-split-direction-choices"), box(app, "chat-header-split-left"), box(app, "chat-header-split-bottom")
	expect(menu ~= nil and left ~= nil and right ~= nil
		and left.x > menu.x
		and math.abs((left.x - menu.x) - (menu.x + menu.w - right.x - right.w)) <= 1).to_be(true)
	app:click("#chat-header-split-bottom")
	expect(app:wait("#workspace-horizontal-divider", { timeout_ms = 3000 })).to_be(true)
	expect(app:wait("#workspace-tools-add", { timeout_ms = 3000 })).to_be(true)
	app:frames(20)
	local chat, tools = box(app, "shell-page"), box(app, "shell-files")
	expect(chat ~= nil and tools ~= nil and tools.y >= chat.y + chat.h).to_be(true)
	expect(tools ~= nil and tools.w > 500).to_be(true)
	app:click("#workspace-tools-add")
	app:click('role:option "Files"')
	expect(app:wait("#panel-strip >> role:tab", { timeout_ms = 3000 })).to_be(true)
	app:frames(10)
	local add, switch, layout_button = box(app, "workspace-tools-add"), box(app, "workspace-tools-switcher"), box(app, "workspace-tools-layout")
	local strip = box(app, "panel-strip")
	expect(add ~= nil and switch ~= nil and layout_button ~= nil and strip ~= nil
		and add.x < strip.x + strip.w / 2
		and switch.x == add.x + add.w and layout_button.x > switch.x + switch.w).to_be(true)
	app:click("#workspace-tools-add")
	app:click('role:option "Files"')
	local tabs = (app:state("panel_sessions") :: any)["chat:a2"].tabs
	expect(#tabs).to_be(1)
	app:click("#workspace-tools-split")
	expect(app:wait("#workspace-pane-tools-1", { timeout_ms = 3000 })).to_be(true)
	app:click("#tools-1-add")
	app:click('role:option "Browser"')
	expect(app:wait("#workspace-pane-tools-1 >> #panel-browser-tab2", { timeout_ms = 3000 })).to_be(true)
	show_chat(app, "Fix the build")
	app:click("#chat-header-switcher")
	app:type('role:textbox "Search project chats and tools…"', "Browser")
	app:frames(10)
	app:key("Enter")
	expect(app:wait("#panel-browser-tab2", { timeout_ms = 3000 })).to_be(true)
	app:click("#workspace-tools-layout")
	app:click("#workspace-tools-move-left")
	app:frames(20)
	chat, tools = box(app, "shell-page"), box(app, "shell-files")
	expect(chat ~= nil and tools ~= nil and tools.x + tools.w <= chat.x).to_be(true)
	app:click("#workspace-tools-layout")
	app:click("#workspace-tools-fill")
	app:frames(30)
	local filled = box(app, "shell-files")
	expect(filled ~= nil and tools ~= nil and filled.w > tools.w).to_be(true)
	app:click("#workspace-tools-layout")
	app:click("#workspace-tools-restore")
	app:frames(30)
	local restored = box(app, "shell-files")
	expect(restored ~= nil and tools ~= nil and restored.x == tools.x and restored.w == tools.w).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("closing a chat's last tab closes its panel, easing shut; other chats keep theirs; reopened, its empty page, a little over the middle", function()
	local app = mount("shell_fixture.luau")
	app:resize(1200, 800)
	app:frames(30)
	expect(app:error()).to_be_nil()
	-- (Settings → General's "Close the panel with its last tab": on, untouched.)
	-- Two chats, each with its panel open and a tab in it.
	show_chat(app, "Write the docs")
	open_files_tab(app)
	show_chat(app, "Fix the build")
	open_files_tab(app)
	expect(panel_open(app, "a1")).to_be(true)
	expect(panel_open(app, "a2")).to_be(true)
	local open_w = panel_width(app)
	expect(open_w > 300).to_be(true)
	-- Its one tab closed: the panel closes for this chat, easing (part way
	-- a few frames in, as the toggle's close is).
	app:click("#panel-strip >> role:tab")
	app:key("cmd+w")
	expect(eventually(app, function(): boolean
		return not panel_open(app, "a1")
	end)).to_be(true)
	app:frames(3)
	local mid = panel_width(app)
	expect(mid > 0 and mid < open_w).to_be(true)
	expect(eventually(app, function(): boolean
		app:frames(5)
		return panel_width(app) == 0
	end)).to_be(true)
	-- The other chat's is as it was: open, its tab there.
	expect(panel_open(app, "a2")).to_be(true)
	show_chat(app, "Write the docs")
	expect(eventually(app, function(): boolean
		app:frames(5)
		return panel_width(app) == open_w and app:has("#panel-strip >> role:tab")
	end)).to_be(true)
	-- Back, and opened again: its empty page.
	show_chat(app, "Fix the build")
	app:command("shell.toggle_files")
	expect(app:wait("#panel-empty", { timeout_ms = 15000 })).to_be(true)
	expect(app:has("#panel-strip >> role:tab")).to_be(false)
	-- Its block a little over the page's middle (the composer's lift: as
	-- a new chat's composer stands, below).
	expect(eventually(app, function(): boolean
		app:frames(5)
		local page, block = box(app, "panel-empty"), box(app, "panel-home-block")
		if not page or not block or block.h <= 0 or block.h >= page.h then
			return false
		end
		local over, under = block.y - page.y, (page.y + page.h) - (block.y + block.h)
		return over > 24 and under - over > 48
	end)).to_be(true)
	-- A window too short for it: it starts at the page's top and scrolls.
	app:resize(1200, 360)
	expect(eventually(app, function(): boolean
		app:frames(5)
		local page, block = box(app, "panel-empty"), box(app, "panel-home-block")
		return page ~= nil and block ~= nil and block.h > page.h and block.y == page.y
	end)).to_be(true)
end)

-- The focused node's line, as the tree says.
local function focused(app: any): string
	for line in app:tree():gmatch("[^\n]+") do
		if line:find(" focused", 1, true) then
			return line
		end
	end
	return ""
end

-- Tab `n` times from where focus is: whether any stop is in the panel
-- (its strip's tabs, its empty page's choices).
local function tab_reaches_panel(app: any, n: number): boolean
	for _ = 1, n do
		app:key("Tab")
		app:frames(4)
		local line = focused(app)
		if line:find("Panel tabs", 1, true) or line:find("panel-open-files", 1, true) or line:find("Open files", 1, true) then
			return true
		end
	end
	return false
end

test("a closed panel leaves nothing to Tab to: its tabs and choices come back as it opens", function()
	local app = mount("shell_fixture.luau")
	app:resize(1200, 800)
	app:frames(30)
	show_chat(app, "Fix the build")
	expect(panel_open(app, "a1")).to_be(false)
	-- (Closed: none of its strip or its empty page's choices to reach by
	-- Tab. What it holds stays built, hidden, so opening it again shows it
	-- as it was at once: a plugin's page in it isn't read or fetched again.)
	expect(eventually(app, function(): boolean
		app:frames(5)
		return panel_width(app) == 0
	end)).to_be(true)
	expect(tab_reaches_panel(app, 60)).to_be(false)
	app:command("shell.toggle_files")
	expect(app:wait("#panel-open-files", { timeout_ms = 15000 })).to_be(true)
	expect(app:has("#panel-strip")).to_be(true)
	app:frames(60)
	expect(tab_reaches_panel(app, 80)).to_be(true)
	-- Closed again, once it has eased shut: out of reach again.
	app:command("shell.toggle_files")
	expect(eventually(app, function(): boolean
		app:frames(5)
		return panel_width(app) == 0
	end)).to_be(true)
	expect(tab_reaches_panel(app, 60)).to_be(false)
end)

-- Whether the window holds the panel's home at all, shown or hidden.
local function home_made(app: any): boolean
	return app:tree("#shell-files", { all = true }):find("#panel-home-block", 1, true) ~= nil
end

test("a shut panel makes no home for the chats switched to; opened, its home is there at once", function()
	local app = mount("shell_fixture.luau")
	app:resize(1200, 800)
	app:frames(30)
	show_chat(app, "Fix the build")
	expect(panel_open(app, "a1")).to_be(false)
	expect(eventually(app, function(): boolean
		app:frames(5)
		return panel_width(app) == 0
	end)).to_be(true)
	-- (Each chat switched to would otherwise make a home nobody sees.)
	expect(home_made(app)).to_be(false)
	show_chat(app, "Write the docs")
	expect(home_made(app)).to_be(false)
	-- Opened: its home, in the frame the panel opens in.
	app:command("shell.toggle_files")
	app:frames(1)
	expect(home_made(app)).to_be(true)
	expect(app:wait("#panel-empty", { timeout_ms = 15000 })).to_be(true)
	-- Shut again, once it has eased shut: let go of.
	app:command("shell.toggle_files")
	expect(eventually(app, function(): boolean
		app:frames(5)
		return panel_width(app) == 0 and not home_made(app)
	end)).to_be(true)
end)

test("closing a chat's last tab, the panel shuts on what it showed: no frame of its home", function()
	local app = mount("shell_fixture.luau")
	app:resize(1200, 800)
	app:frames(30)
	show_chat(app, "Fix the build")
	open_files_tab(app)
	expect(app:has("#files-pane")).to_be(true)
	app:click("#panel-strip >> role:tab")
	app:key("cmd+w")
	-- Frame by frame as it eases shut: the file tab's view, never the home.
	local seen = 0
	for _ = 1, 120 do
		app:frames(1)
		-- (Shut: the panel itself has no width left, hidden.)
		local p = box(app, "panel")
		if not p or p.w == 0 then
			break
		end
		seen += 1
		expect(app:has("#panel-empty")).to_be(false)
		expect(app:has("#files-pane")).to_be(true)
	end
	expect(seen > 3).to_be(true)
	-- Opened again: its home, at once.
	app:command("shell.toggle_files")
	expect(app:wait("#panel-empty", { timeout_ms = 15000 })).to_be(true)
	expect(app:has("#panel-strip >> role:tab")).to_be(false)
end)
-- Where node `#id`'s middle stands, down the window.
local function middle(app: any, id: string): number?
	local b = box(app, id)
	return if b and b.h > 0 then b.y + b.h / 2 else nil
end

test("the panel's home stands level with a new chat's composer, its rows no wider than a list's", function()
	local app = mount("shell_fixture.luau")
	for _, size in { { 1100, 760 }, { 1440, 900 }, { 2560, 1440 } } do
		app:resize(size[1], size[2])
		app:frames(30)
		app:command("shell.new_chat")
		app:frames(30)
		if not app:has("#panel-home-block") or (box(app, "panel-home-block") :: any).w == 0 then
			app:click('#titlebar >> role:button "Panel"')
		end
		expect(eventually(app, function(): boolean
			app:frames(5)
			local home, composer = middle(app, "panel-home-block"), middle(app, "chat-composer-dock")
			return home ~= nil and composer ~= nil and math.abs(home - composer) <= 1
		end)).to_be(true)
		-- (No wider than a list's (zeron.form.list), in the panel's middle; each row
		-- as wide as the block's inside, its whole width a target.)
		local panel, block = box(app, "panel-empty") :: any, box(app, "panel-home-block") :: any
		local row = box(app, "panel-open-browser") :: any
		expect(block.w <= 480).to_be(true)
		expect(math.abs((block.x - panel.x) - ((panel.x + panel.w) - (block.x + block.w))) <= 1).to_be(true)
		expect(row.w).to_be(block.w - 32)
		if size[1] == 2560 then
			expect(block.w).to_be(480)
			expect(panel.w > 700).to_be(true)
		end
	end
end)

-- The Files tab's tree as it shows (its width; 0 put away).
local function tree_w(app: any): number
	local b = box(app, "files-tree-beside")
	local pane = box(app, "files-pane")
	if not b or not pane or b.w == 0 then
		return 0
	end
	-- (Slid under the pane's edge when put away.)
	return math.max(0, math.min(b.x + b.w, pane.x + pane.w) - math.max(b.x, pane.x))
end

test("Files with no file and its tree put away shows the tree, never an empty file; a file chosen shows alone", function()
	local app = mount("shell_fixture.luau")
	app:resize(1440, 900)
	app:frames(30)
	show_chat(app, "Fix the build")
	open_files_tab(app)
	expect(tree_w(app) > 200).to_be(true)
	-- Its toggle puts the tree away: with no file to show, the tree stays,
	-- every frame.
	app:click('#files-pane >> role:button "Toggle File Tree"')
	for _ = 1, 30 do
		app:frames(1)
		expect(tree_w(app) > 200).to_be(true)
	end
	-- A file chosen: the file, the tree away as asked.
	app:click('#files-pane >> role:treeitem "README.md"')
	expect(app:wait('#file-viewer-head >> "README.md"', { timeout_ms = 15000 })).to_be(true)
	expect(eventually(app, function(): boolean
		app:frames(5)
		return tree_w(app) == 0
	end)).to_be(true)
end)

test("switching the panel's tabs, Files or not, and its tree in or out, never moves the panel's width, wide or narrow", function()
	for _, size in { { 1440, 900 }, { 1100, 760 } } do
		local app = mount("shell_fixture.luau")
		app:resize(size[1], size[2])
		app:frames(30)
		show_chat(app, "Fix the build")
		open_files_tab(app)
		local w = panel_width(app)
		expect(w > 300).to_be(true)
		local function held(what: string, act: () -> ())
			act()
			for f = 1, 30 do
				app:frames(1)
				expect(`{size[1]}, {what}, frame {f}: {panel_width(app)}`).to_be(`{size[1]}, {what}, frame {f}: {w}`)
			end
		end
		held("a Browser tab", function()
			app:click("#workspace-tools-add")
			app:click('role:option "Browser"')
		end)
		held("back to Files", function()
			app:click('#panel-strip >> role:tab "Files"')
		end)
		held("its tree toggled", function()
			app:click('#files-pane >> role:button "Toggle File Tree"')
		end)
		held("its tree toggled back", function()
			app:click('#files-pane >> role:button "Toggle File Tree"')
		end)
		expect(app:error()).to_be_nil()
	end
end)

test("split workspace panes share Home.Page without device or project and promote when main closes", function()
	local app = mount("shell_fixture.luau")
	app:resize(1320, 900)
	app:frames(30)
	show_chat(app, "Write the docs")
	app:click("#chat-header-split")
	expect(app:wait("#panel-empty", { timeout_ms = 15000 })).to_be(true)
	app:frames(20)
	expect(app:has("#panel-home-device")).to_be(false)
	expect(app:has("#panel-home-project")).to_be(false)

	app:click("#workspace-tools-split")
	expect(app:wait("#workspace-pane-tools-1 >> #panel-empty", { timeout_ms = 3000 })).to_be(true)
	app:frames(10)
	expect(app:count("#panel-empty")).to_be(2)
	expect(app:has("#workspace-pane-tools-1 >> #panel-home-device")).to_be(false)
	expect(app:has("#workspace-pane-tools-1 >> #panel-home-project")).to_be(false)

	app:click("#workspace-pane-tools-1 >> #panel-open-browser")
	expect(app:wait("#workspace-pane-tools-1 >> #panel-browser-tab1", { timeout_ms = 3000 })).to_be(true)

	app:click("#workspace-tools-more")
	app:frames(20)
	app:click('role:option "Close tools pane"')
	app:frames(10)
	expect(app:has("#workspace-pane-tools-1")).to_be(false)
	expect(app:wait("#panel-browser-tab1", { timeout_ms = 3000 })).to_be(true)
	expect(panel_open(app, "a2")).to_be(true)

	app:click("#workspace-tools-close")
	expect(eventually(app, function(): boolean
		app:frames(5)
		return not panel_open(app, "a2") and panel_width(app) == 0
	end)).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("the chat column shifts left for the workspace summary popup when space exists on the left", function()
	local app = mount("shell_fixture.luau")
	app:resize(1500, 900)
	app:frames(30)
	show_chat(app, "Write the docs")
	local before = box(app, "chat-composer")
	expect(before ~= nil).to_be(true)

	app:click("#chat-header-environment")
	expect(app:wait("#workspace-summary-details", { timeout_ms = 3000 })).to_be(true)
	expect(eventually(app, function(): boolean
		app:frames(5)
		local after = box(app, "chat-composer")
		local summary = box(app, "chat-summary-panel")
		return after ~= nil and summary ~= nil and after.x < (before :: any).x and after.x + after.w < summary.x
	end)).to_be(true)

	local after = box(app, "chat-composer") :: { x: number, y: number, w: number, h: number }
	local summary = box(app, "chat-summary-panel") :: { x: number, y: number, w: number, h: number }
	expect(after.w).to_be((before :: any).w)
	expect(after.x + after.w < summary.x).to_be(true)

	app:key("Escape")
	expect(app:has("#workspace-summary-details")).to_be(false)
	expect(eventually(app, function(): boolean
		app:frames(5)
		local restored = box(app, "chat-composer")
		return restored ~= nil and restored.x == (before :: any).x
	end)).to_be(true)

	app:resize(980, 900)
	app:frames(30)
	local narrow_before = box(app, "chat-composer")
	expect(narrow_before ~= nil).to_be(true)

	app:click("#chat-header-environment")
	expect(app:wait("#workspace-summary-details", { timeout_ms = 3000 })).to_be(true)
	app:frames(30)
	local narrow_after = box(app, "chat-composer")
	expect(narrow_after ~= nil and narrow_after.x == (narrow_before :: any).x).to_be(true)
	expect(app:error()).to_be_nil()
end)
