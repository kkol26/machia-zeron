test("Assistant shows pending suggestions, unread badge, and supports Snooze and Dismiss", function()
	local app = mount("shell_fixture.luau")
	app:resize(1240, 900)
	app:set_state("shell_collapsed", false)
	app:frames(40)

	app:set_state("shell_assistant_host_missing", false)
	app:set_state("mcp.servers", {
		loaded = true,
		storage = "local",
		vaultAvailable = false,
		presets = {},
		servers = {
			{
				id = "srv-slack",
				name = "Slack",
				transport = "http",
				authKind = "oauth",
				enabled = true,
				storage = "local",
				status = "connected",
				args = {},
				envKeys = {},
				headerKeys = {},
				scopes = {},
				updatedAt = 1,
			},
		},
	})
	app:set_state("shell_assistant_suggestions", {
		{
			id = "s1",
			dedupe_key = "slack:C1:1",
			title = "Reply to Alex in #eng-release",
			summary = "Alex asked whether the v2.4 migration is ready to ship today.",
			source = "Slack",
			priority = "high",
			action_label = "Draft reply",
			suggested_prompt = "Draft a concise reply to Alex in #eng-release about v2.4.",
			status = "pending",
			created_at = 100,
			updated_at = 100,
		},
		{
			id = "s2",
			dedupe_key = "email:msg-2",
			title = "Follow up on customer onboarding email",
			summary = "Acme Corp asked for updated SSO setup steps.",
			source = "Email",
			priority = "medium",
			action_label = "Draft email",
			suggested_prompt = "Draft an email to Acme Corp with the updated SSO setup steps.",
			status = "pending",
			created_at = 90,
			updated_at = 90,
		},
	})
	app:frames(15)

	expect(app:has('#sidebar-nav-assistant >> "2"')).to_be(true)
	app:click("#sidebar-nav-assistant")
	app:frames(20)

	expect(app:has("#assistant-workspace")).to_be(true)
	expect(app:has('#assistant-connected-tools >> "Slack"')).to_be(true)
	expect(app:has('#assistant-suggestion-s1 >> "Reply to Alex in #eng-release"')).to_be(true)
	expect(app:has('#assistant-suggestion-s2 >> "Follow up on customer onboarding email"')).to_be(true)

	app:click("#assistant-snooze-s1")
	app:frames(15)
	expect(app:has("#assistant-suggestion-s1")).to_be(false)
	expect(app:has('#sidebar-nav-assistant >> "1"')).to_be(true)

	app:click("#assistant-dismiss-s2")
	app:frames(15)
	expect(app:has("#assistant-suggestion-s2")).to_be(false)
	expect(app:has('"You\'re all caught up"')).to_be(true)
	local scan = '#assistant-empty-list >> role:button "Scan now"'
	expect(app:has(scan)).to_be(true)
	local connections = app:state("mcp.servers")
	app:set_state("mcp.servers", { loaded = true, servers = {}, presets = {} })
	app:frames(15)
	expect(app:has('"You\'re all caught up"')).to_be(true)
	expect(app:has(scan)).to_be(false)
	app:set_state("mcp.servers", connections)
	app:frames(15)
	expect(app:has(scan)).to_be(true)
	expect(app:error()).to_be_nil()
end)

test("Assistant accepting a suggestion opens home with the suggested prompt", function()
	local app = mount("shell_fixture.luau")
	app:resize(1240, 900)
	app:set_state("shell_collapsed", false)
	app:frames(40)

	app:set_state("shell_assistant_host_missing", false)
	app:set_state("shell_assistant_suggestions", {
		{
			id = "s-accept",
			dedupe_key = "github:org/repo#42",
			title = "Review PR #42",
			summary = "CI checks passed and your review is requested.",
			source = "GitHub",
			priority = "high",
			action_label = "Review PR",
			suggested_prompt = "Summarize changes and review blockers on PR #42.",
			status = "pending",
			created_at = 100,
			updated_at = 100,
		},
	})
	app:frames(10)

	app:click("#sidebar-nav-assistant")
	app:frames(20)
	app:click("#assistant-accept-s-accept")
	app:frames(20)

	expect(app:state("shell_workspace_destination")).to_be("home")
	expect(app:state("chat.composer.text")).to_be("Summarize changes and review blockers on PR #42.")
	local list = app:state("shell_assistant_suggestions")
	expect(list[1].status).to_be("accepted")
	expect(app:error()).to_be_nil()
end)

test("Assistant with no connected tools directs user to Connections settings", function()
	local app = mount("mcp_page_fixture.luau")
	app:resize(1240, 900)
	app:set_state("shell_collapsed", false)
	app:frames(40)

	app:set_state("shell_assistant_host_missing", false)
	app:set_state("shell_assistant_suggestions", {})
	app:set_state("mcp.servers", {
		loaded = true,
		storage = "local",
		vaultAvailable = false,
		presets = {},
		servers = {},
	})
	app:frames(10)

	app:click("#sidebar-nav-assistant")
	app:frames(20)
	expect(app:has('"No external tools connected"')).to_be(true)
	app:click('#assistant-workspace >> role:button "Connect tools"')
	app:frames(20)

	expect(app:state("shell_route_path")).to_be("/settings/mcp")
	expect(app:error()).to_be_nil()
end)

test("Assistant background scan sessions are hidden from regular sidebar Chats", function()
	local app = mount("shell_fixture.luau")
	app:resize(1240, 900)
	app:set_state("shell_zeron_projects", false)
	app:set_state("shell_workspace_project", nil)
	app:set_state("shell_collapsed", false)
	app:frames(40)

	local catalog = table.clone(app:state("sessions"))
	catalog.chats = table.clone(catalog.chats)
	table.insert(catalog.chats, {
		id = "assistant-scan-0123456789abcdef01234567",
		title = "Assistant scan",
		device = catalog.here,
		updated = 999,
		created = 998,
	})
	app:set_state("sessions", catalog)
	app:frames(20)

	expect(app:has('role:button "Assistant scan"')).to_be(false)
	expect(app:error()).to_be_nil()
end)

test("Assistant on an older executable shows an upgrade message cleanly", function()
	local app = mount("shell_fixture.luau")
	app:resize(1240, 900)
	app:set_state("shell_collapsed", false)
	app:frames(40)

	app:click("#sidebar-nav-assistant")
	app:frames(20)

	expect(app:has('"Assistant requires a newer Machia build."')).to_be(true)
	expect(app:error()).to_be_nil()
end)
