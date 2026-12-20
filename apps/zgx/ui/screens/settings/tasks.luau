--!strict
local ds = require("@ds")
local tasks = require("@account/tasks")
local search = require("@app/screens/settings/search")
local matrix = require("@app/screens/shell/sdlc_matrix")
local toast = require("@ds/toast")
local defaults = require("@app/screens/settings/task_defaults")
local code = require("@app/screens/settings/code")

local M = { ID = "tasks", TITLE = "Tasks" }

search.index(M.ID, M.TITLE, "sdlc models matrix pipeline slant orchestrator task manager implementer reviewer council ci gate rules instructions", {
	{ key = "matrix", title = "Stages", terms = "pipeline stages slants model settings" },
	{ key = "task_manager", title = "Queue", terms = "orchestrator triage overlap" },
	{ key = "workspace", title = "Workspace", terms = "task edits checkout isolation" },
	{ key = "caps", title = "Review limits", terms = "quorum retries ci gate review iterations" },
	{ key = "retention", title = "Completed tasks", terms = "remove completed tasks board retention" },
})

function M.view(project_id: string?, project_name: string?, workspace_id: string?): Node
	local loaded = ui.use_state(false)
	local saving = ui.use_state(false)
	local overlap = ui.use_state(true)
	local ci_limit = ui.use_state("2")
	local review_limit = ui.use_state("3")
	local retention = ui.use_state("manual")
	local days = ui.use_state("14")
	local problem = ui.use_state("")
	local function role(settings: any): any
		return (if project_id then (settings.perProject or {})[project_id] else nil) or settings.global or {}
	end
	tasks.load_settings():after(function(settings: any)
		local current = role(settings)
		local reviewer = current.reviewer or {}
		local policy = current.boardRetention or {}
		overlap:set((current.taskManager or {}).midFlightOverlapCheck ~= false)
		ci_limit:set(tostring(reviewer.maxCiRetries or 2))
		review_limit:set(tostring(reviewer.maxReviewIterations or 3))
		retention:set(if policy.mode ~= "afterDays" then "manual" elseif policy.days == 7 then "7" elseif policy.days == 30 then "30" else "custom")
		if policy.days then days:set(tostring(policy.days)) end
		loaded:set(true)
	end, function()
		problem:set("Could not load task settings. Reopen this page to retry.")
	end)

	local function disabled(): boolean return not loaded:get() or saving:get() end
	local function save(change: (any) -> (), restore: (() -> ())?)
		if disabled() then return end
		local settings = tasks.settings:peek()
		local global = table.clone(settings.global or {})
		local projects = table.clone(settings.perProject or {})
		if project_id then
			local project = table.clone(role(settings))
			change(project)
			projects[project_id] = project
		else
			change(global)
		end
		saving:set(true)
		tasks.save_settings({ global = global, perProject = projects }):after(function()
			saving:set(false)
			toast.show { title = "Saved task settings", tone = "success" }
		end, function(err: any)
			saving:set(false)
			if restore then restore() end
			toast.show { title = "Could not save task settings", body = tostring(err), tone = "danger" }
		end)
	end

	local function save_review()
		local ci, review = tonumber(ci_limit:peek()), tonumber(review_limit:peek())
		if not ci or not review or ci % 1 ~= 0 or review % 1 ~= 0 or ci < 0 or ci > 255 or review < 0 or review > 255 then
			problem:set("Enter retry limits from 0 to 255.")
			return
		end
		problem:set("")
		save(function(current)
			local reviewer = table.clone(current.reviewer or {})
			reviewer.maxCiRetries, reviewer.maxReviewIterations = ci, review
			current.reviewer = reviewer
		end)
	end

	local function save_retention()
		local mode = retention:peek()
		local automatic = mode ~= "manual"
		local count = if mode == "custom" then tonumber(days:peek()) else tonumber(mode)
		if automatic and (not count or count < 1 or count > 4294967295 or count % 1 ~= 0) then
			problem:set("Enter a positive whole number of days.")
			return
		end
		problem:set("")
		save(function(current)
			current.boardRetention = if automatic then { mode = "afterDays", days = count } else { mode = "manual" }
		end)
	end

	local workspace = search.anchor("workspace", ds.Settings.Section {
		title = "Workspace",
		ds.Settings.Group { defaults.row("workspace", project_id) },
	})
	return ds.Settings.Page {
		title = "Tasks",
		description = if project_id then ui.t("shell.workspace.project_tasks_description") else nil,
		max_w = if project_id then nil else 760,
		ui.div {
			id = if project_id then "settings-project-tasks" else "settings-global-model-settings",
			w_full = true,
			matrix.MatrixView {
				scope = if project_id then "project" else "global",
				project_id = workspace_id or project_id,
				rules_project_id = project_id,
				project_name = project_name,
				stages_heading = search.anchor("matrix", ui.text { "Stages", heading = 2, weight = "$font.weight.semibold" }),
				before_stages = if project_id then { code.access(project_id), workspace } else { workspace },
				queue_controls = search.anchor("task_manager", ds.Settings.Group {
					ds.Settings.Row {
						label = "Mid-flight file overlap guard",
						description = "Pause and flag collisions when an active worker touches files owned by another task.",
						control = ds.Switch {
							value = overlap,
							label = "Mid-flight file overlap guard",
							disabled = disabled,
							on_change = function(on: boolean)
								save(function(current)
									local manager = table.clone(current.taskManager or {})
									manager.midFlightOverlapCheck = on
									current.taskManager = manager
								end, function()
									overlap:set((role(tasks.settings:peek()).taskManager or {}).midFlightOverlapCheck ~= false)
								end)
							end,
						},
					},
				}),
				review_controls = search.anchor("caps", ds.Settings.Group {
					ds.Settings.Row {
						label = "Limits",
						stacked = true,
						control = ui.column {
							w_full = true, gap = "$space.2",
							ds.TextField { label = "Maximum CI retries", value = ci_limit, disabled = disabled },
							ds.TextField { label = "Maximum review iterations", value = review_limit, disabled = disabled },
							ds.Button { size = "sm", disabled = disabled, on_click = save_review, ui.text { "Save limits" } },
						},
					},
				}),
			},
		},
		search.anchor("retention", ds.Settings.Section {
			title = "Completed tasks",
			description = "Removed tasks remain searchable in history.",
			ds.Settings.Group {
				ds.Settings.Row {
					label = "Remove from board",
					stacked = true,
					control = ui.column {
						gap = "$space.2",
						ds.Select {
							name = "Remove from board",
							value = retention,
							w = 200,
							disabled = disabled,
						options = {
							{ value = "manual", label = "Manually" },
							{ value = "7", label = "After 7 days" },
							{ value = "30", label = "After 30 days" },
							{ value = "custom", label = "Custom interval" },
						},
						},
					ui.show(function() return retention:get() == "custom" end,
							ds.TextField { label = "Days after completion", value = days, disabled = disabled }),
						ds.Button { size = "sm", disabled = disabled, on_click = save_retention, ui.text { "Save retention" } },
					},
				},
			},
		}),
		ui.show(function() return problem:get() ~= "" end, ui.text {
			function() return problem:get() end, color = "$zeron.status.failed",
		}),
	}
end

return M
