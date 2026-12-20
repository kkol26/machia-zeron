--!strict
local tasks = require("@account/tasks")
local Button = require("@self/button")
local TextField = require("@self/text_field")
local toast = require("@self/toast")

local function small(label: string, run: () -> ()): Node
	return Button {
		label = label, tone = "ghost", size = "xs", on_click = run,
		ui.text { label, text_size = "$font.size.xs" },
	}
end

-- Only portable commands can be copied. Never transfer check output, local paths
-- or arbitrary arguments into project settings.
local portable: { [string]: boolean } = {
	["cargo build"] = true, ["cargo test"] = true, ["cargo check"] = true,
	["cargo build --locked"] = true, ["cargo test --locked"] = true,
	["cargo build --locked -p zeron --bin zeron-engine"] = true,
	["cargo build --locked --manifest-path apps/zgx/Cargo.toml --bin zeron-zgx"] = true,
	["zgx test apps/zgx/ui"] = true, ["npm test"] = true, ["npm run build"] = true,
}
local function save_workflow(t: any, attempt: any, name: string)
	local current = tasks.settings:peek()
	local workflows = table.clone(tasks.effective_workflows("project", t.projectId, false))
	local id = `run-{attempt.id}-{attempt.verifiedVersion}`
	for _, wf in workflows do
		if wf.id == id then
			toast.show { title = "This run is already saved", body = wf.name }
			return
		end
	end
	local stages = {}
	local seen = {} :: { [string]: boolean }
	local passed = {} :: { [string]: boolean }
	for _, result in attempt.ciResults or {} do
		passed[result.command] = result.passed == true
	end
	for _, stage in t.sdlcStages or {} do
		-- Copy resolved steps only. Unused overrides can contain local paths,
		-- unrelated commands or prompts that never ran in this attempt.
		local st = {
			id = stage.id, name = stage.name, kind = stage.kind, commands = stage.commands or {},
			instructions = "", models = {}, council = stage.council, quorum = stage.quorum,
			maxIterations = stage.maxIterations, loopTarget = stage.loopTarget,
		}
		for _, slot in stage.models or {} do
			table.insert(st.models, { harness = slot.harness, model = slot.model, effort = slot.effort, fast = slot.fast })
		end
		for _, cmd in st.commands or {} do
			seen[cmd] = true
			if not portable[cmd] or not passed[cmd] then
				toast.show { title = "Review commands in the workflow editor", body = "Only portable build and test commands can be copied." }
				return
			end
		end
		table.insert(stages, st)
	end
	if #stages == 0 then return end
	local additional = {} :: { string }
	for _, result in attempt.ciResults or {} do
		local cmd = result.command
		if not seen[cmd] then
			if not portable[cmd] or not passed[cmd] then
				toast.show { title = "Cannot copy this check", body = "Only successful portable commands can be saved." }
				return
			end
			seen[cmd] = true
			table.insert(additional, cmd)
		end
	end
	if #additional > 0 then
		table.insert(stages, { id = "checks-" .. id, name = "Candidate verification", kind = "check", commands = additional, models = {} })
	end
	table.insert(workflows, { id = id, name = name, tracks = { { id = "1", name = "Implementation", sdlcPipeline = stages } } })
	local projects = table.clone(current.perProject or {})
	local settings = table.clone(projects[t.projectId] or current.global or {})
	settings.workflows = workflows
	projects[t.projectId] = settings
	tasks.save_settings({ global = current.global, perProject = projects }):after(function()
		toast.show { title = "Saved to project workflows", body = name }
	end, function(err: any)
		toast.show { title = "Could not save workflow", body = tostring(err), tone = "danger" }
	end)
end

return ui.component(function(props: { task: any, on_open_chat: ((string) -> ())? }): Node
	local t = props.task
	local open = ui.use_state(false)
	local showAssignment = ui.use_state(false)
	local history = ui.use_state({} :: { any })
	local text = ui.use_state("")
	local name = ui.use_state(t.title)
	local busy = ui.use_state(false)
	local refresh = ui.use_state(0)
	local function request(value: string?, previous: string?, id: string?, placement: string?)
		if busy:peek() then return end
		busy:set(true)
		tasks.decisions({
			projectId = t.projectId, taskId = t.id, expectedVersion = t.version or 0,
			text = value, replaces = previous, decisionId = id, placement = placement,
		}):after(function(rows: any)
			busy:set(false)
			history:set(rows or {})
			refresh:set(refresh:peek() + 1)
			if value then text:set("") end
		end, function(err: any)
			busy:set(false)
			toast.show { title = "Could not load project decisions", body = tostring(err), tone = "danger" }
		end)
	end
	local preview = ui.use_state(nil :: any)
	local feedback = ui.use_state("")
	local anchor = ui.use_state("")
	local function correction(): string
		local location = anchor:get()
		return (if location:find("%S") then `Control or view: {location}\n` else "") .. feedback:get()
	end
	local paths = ui.use_state("")
	local previews = ui.use_state({} :: { any })
	local runRefresh = ui.use_state(0)
	local function control(action: string, prior: any?)
		if busy:peek() then return end
		busy:set(true)
		local current = prior or preview:peek()
		tasks.preview({
			projectId = t.projectId, taskId = t.id, revision = if prior then prior.revision else t.selectedCandidateRevision or "",
			runId = if current then current.runId else nil, action = action,
			expectedVersion = t.version, feedback = if action == "correct" then correction() else nil,
		}):after(function(result: any)
			busy:set(false)
			local found = nil :: any
			for _, run in result.runs or {} do
				if run.revision == t.selectedCandidateRevision then found = run end
			end
			previews:set(result.runs or {})
			runRefresh:set(runRefresh:peek() + 1)
			if not found and result.revision == t.selectedCandidateRevision then found = result end
			if action == "correct" or (preview:peek() and found and found.runId ~= preview:peek().runId) then
				feedback:set("")
				anchor:set("")
			end
			preview:set(found)
		end, function(err: any)
			busy:set(false)
			toast.show { title = "Preview unavailable", body = tostring(err), tone = "danger" }
		end)
	end
	local selected: any = nil
	local verified: any = nil
	for _, a in t.attempts or {} do
		if a.id == t.selectedAttemptId then selected = a end
		if a.id == t.selectedAttemptId and a.verifiedVersion and not a.superseded and #(a.ciResults or {}) > 0
			and #(t.sdlcStages or {}) > 0 and (a.verifiedVersion == t.version or (t.integrationStatus or {}).kind == "integrated") then
			verified = a
		end
	end
	local function prepare()
		if busy:peek() or not selected then return end
		local files = {}
		for part in paths:peek():gmatch("[^,]+") do
			local file = part:match("^%s*(.-)%s*$")
			if file and file ~= "" then table.insert(files, file) end
		end
		local commands = table.clone((t.verification or {}).commands or {})
		for _, result in (selected.ciResults or {}) do
			if not table.find(commands, result.command) then table.insert(commands, result.command) end
		end
		busy:set(true)
		tasks.deliver({
			projectId = t.projectId, taskId = t.id, revision = t.selectedCandidateRevision,
			target = t.targetRef or "main", expectedVersion = t.version, commands = commands,
			integrate = false, preparePaths = files,
		}):after(function()
			busy:set(false)
			toast.show { title = "New candidate ready", body = "Compare the new diff before selecting it." }
		end, function(err: any)
			busy:set(false)
			toast.show { title = "Could not prepare candidate", body = tostring(err), tone = "danger" }
		end)
	end
	return ui.column {
		w_full = true, shrink = 0, gap = "$space.1",
		small("Project context", function()
			open:toggle()
			if open:peek() then request(nil, nil) end
		end),
		ui.presence(function() return open:get() end, function(visible: boolean): Node
			if not visible then return ui.div {} end
			return ui.column {
				w_full = true, gap = "$space.1", p = "$space.2",
				ui.text { if #(t.expectedPaths or {}) == 0 then "Applies to all local project tasks" else "Applies to tasks sharing " .. table.concat(t.expectedPaths, ", "),
					text_size = "$font.size.xs", wrap = true },
				small("Preview assignment decisions", function() showAssignment:toggle() end),
				ui.presence(function() return showAssignment:get() end, function(shown: boolean): Node
					if not shown then return ui.div {} end
					return ui.scroll { w_full = true, h = 125,
						ui.text { function(): string
							local lines: { string } = {}
							local bytes, excluded = 0, 0
							for _, decision in history:get() do
								if decision.supersededBy or decision.placement == "exclude" then
									excluded += 1
								else
									local line = `{decision.text} (decision {decision.id}, source {decision.sourceChat} / {decision.sourceTurn or ""})`
									bytes += #line
									table.insert(lines, line)
								end
							end
							local limit = if bytes > 8192 then `Over budget by {bytes - 8192} bytes. Shorten or exclude a decision.`
								else `{bytes} of 8192 bytes`
							local summary = `{#lines} included · {excluded} omitted · {limit}`
							return if #lines == 0 then summary else summary .. "\n" .. table.concat(lines, "\n")
						end, text_size = "$font.size.xs", wrap = true },
					}
				end),
				TextField { value = text, placeholder = "Decision and rationale for future workers" },
				small("Save decision", function()
					if text:peek():find("%S") then request(text:peek(), nil) end
				end),
				ui.presence(function() return tostring(refresh:get()) end, function(): Node
					local rows = history:peek()
					local children: { Node } = {}
					for _, row in rows do
						table.insert(children, ui.column {
							w_full = true,
							ui.text { (if row.supersededBy then "Superseded · " else "") .. row.text, wrap = true, text_size = "$font.size.xs" },
							if not row.supersededBy then ui.row {
								small(if row.placement == "pin" then "Unpin" else "Pin first", function()
									request(nil, nil, row.id, if row.placement == "pin" then "include" else "pin")
								end),
								small(if row.placement == "exclude" then "Include in next assignment" else "Exclude from assignment", function()
									request(nil, nil, row.id, if row.placement == "exclude" then "include" else "exclude")
								end),
							} else nil,
							ui.row {
								if props.on_open_chat and row.sourceChat ~= "standalone" and row.sourceChat ~= "manual"
									then small("Source chat", function() (props.on_open_chat :: any)(row.sourceChat) end)
									else ui.text { "Source chat unavailable", text_size = "$font.size.xs" },
								if not row.supersededBy then small("Replace with entered text", function()
									if text:peek():find("%S") then request(text:peek(), row.id) end
								end) else nil,
							},
						})
					end
					return ui.scroll { w_full = true, h = if #children > 0 then 124 else 1,
						ui.column { w_full = true, gap = "$space.2", table.unpack(children) } }
				end),
				small("List local previews", function() control("list") end),
				ui.presence(function() return tostring(runRefresh:get()) end, function(): Node
					local rows: { Node } = {}
					for _, run in previews:peek() do
						if run.revision ~= t.selectedCandidateRevision then
							table.insert(rows, ui.column {
								w_full = true,
								ui.text { `Earlier revision {run.revision} · {run.message}`, wrap = true, text_size = "$font.size.xs" },
								if run.active then small(`Stop {run.revision:sub(1, 8)}`, function() control("stop", run) end) else nil,
							})
						end
					end
					return ui.column { w_full = true, table.unpack(rows) }
				end),
				if t.selectedCandidateRevision then ui.column {
					w_full = true,
					ui.text { "Build and launch this revision locally with Cargo in a separate profile. Only run trusted code.", text_size = "$font.size.xs", wrap = true },
					ui.row {
						small("Build and launch", function() control("start") end),
						small("Refresh preview", function() control("status") end),
						small("Stop preview", function() control("stop") end),
					},
					ui.text { function(): string
						local p = preview:get()
						return if p then `{p.revision} · {p.message}` else ""
					end, text_size = "$font.size.xs", wrap = true },
					ui.presence(function() return preview:get() ~= nil end, function(ready: boolean): Node
						if not ready then return ui.div {} end
						return ui.column {
							w_full = true, gap = "$space.1",
							TextField { value = anchor, placeholder = "Control name or view (optional)" },
							TextField { value = feedback, placeholder = "View, steps and requested correction" },
							ui.text { function(): string
								local p = preview:get()
								if not p or not feedback:get():find("%S") then return "" end
								return `For {p.revision} · {p.runId}\n{correction()}`
							end, wrap = true, text_size = "$font.size.xs" },
							small("Request correction", function()
								if feedback:peek():find("%S") then control("correct") end
							end),
						}
					end),
					if selected and not selected.superseded and not selected.deliveryStartedAt and #(selected.reviewVerdicts or {}) == 0 then ui.row {
						TextField { grow = 1, value = paths, placeholder = "Files to restore, comma-separated. Blank for all." },
						small("Prepare on target", prepare),
					} else nil,
				} else nil,
				if verified then ui.row {
					TextField { grow = 1, value = name, placeholder = "Workflow name" },
					small("Save workflow", function()
						if name:peek():find("%S") then save_workflow(t, verified, name:peek()) end
					end),
				} else nil,
			}
		end),
	}
end)
