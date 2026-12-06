--!strict
-- Settings -> SDLC & Models: Unified global Stage x Slant Matrix,
-- fixed Chats -> Task Orchestrator entry, Task Manager overlap guard,
-- and verification retry caps.

local ds = require("@ds")
local tasks_store = require("@account/tasks")
local search = require("@app/screens/settings/search")
local sdlc_matrix = require("@app/screens/shell/sdlc_matrix")
local toast = require("@ds/toast")

local M = {}

M.ID = "tasks"
M.TITLE = "SDLC & Models"

search.index(M.ID, "SDLC & Models", "sdlc models matrix pipeline slant orchestrator task manager implementer reviewer council ci gate rules instructions", {
	{ key = "matrix", title = "SDLC Matrix & Slants", terms = "pipeline stages slant frontend backend matrix model settings" },
	{ key = "orchestrator", title = "Task Orchestrator", terms = "chats farming tasks decomposition instructions" },
	{ key = "task_manager", title = "Task Manager", terms = "triage conflict overlap air traffic control" },
	{ key = "caps", title = "Verification Caps", terms = "quorum retries ci gate review iterations" },
})

local loaded = ui.state("settings_tasks_loaded", false)
local mid_flight = ui.state("settings_tasks_midflight", true)
local max_ci = ui.state("settings_tasks_max_ci", "2")
local max_rev = ui.state("settings_tasks_max_rev", "3")

local function sync_from_store()
	local ok, prom = pcall(tasks_store.load_settings)
	if not ok or (type(prom) ~= "table" and type(prom) ~= "userdata") or not prom.after then
		loaded:set(true)
		return
	end
	prom:after(function(s: any)
		if type(s) == "table" and type(s.global) == "table" then
			local g = s.global
			if type(g.taskManager) == "table" then
				mid_flight:set(g.taskManager.midFlightOverlapCheck ~= false)
			end
			if type(g.reviewer) == "table" then
				max_ci:set(tostring(g.reviewer.maxCiRetries or 2))
				max_rev:set(tostring(g.reviewer.maxReviewIterations or 3))
			end
			loaded:set(true)
		end
	end, function() end)
end

local function save_guard_and_caps()
	local current = tasks_store.settings:peek()
	local global = table.clone((current and current.global) or {})

	local tm = table.clone(global.taskManager or {})
	tm.midFlightOverlapCheck = mid_flight:peek()
	global.taskManager = tm

	local rev = table.clone(global.reviewer or {})
	rev.maxCiRetries = tonumber(max_ci:peek()) or 2
	rev.maxReviewIterations = tonumber(max_rev:peek()) or 3
	global.reviewer = rev

	local ok, prom = pcall(tasks_store.save_settings, {
		global = global,
		perProject = (current and current.perProject) or {},
	})
	if ok and (type(prom) == "table" or type(prom) == "userdata") and prom.after then
		prom:after(function()
			toast.show { title = "Saved SDLC & orchestration settings", tone = "success" }
		end, function(err: any)
			toast.show { title = "Could not save settings", body = tostring(err), tone = "danger" }
		end)
	end
end

function M.view(): Node
	if not loaded:peek() then
		sync_from_store()
	end
	return ds.Settings.Page {
		title = "SDLC & Models",
		description = "Configure global Chat Breakdown instructions, the Task Orchestrator router model, SDLC stages, per-slant overrides, and verification caps.",
		ui.div {
			id = "settings-global-model-settings",
			w_full = true,
			sdlc_matrix.MatrixView {
				scope = "global",
			},
		},
		ds.Settings.Section {
			title = "Project Task Manager & Verification Caps",
			description = "Admission control and default loop limits across SDLC check and review stages.",
			ds.Settings.Group {
				search.anchor("task_manager", ds.Settings.Row {
					label = "Mid-flight file overlap guard",
					description = "Pause and flag collisions when an active worker touches files owned by another running task.",
					control = ds.Switch {
						value = mid_flight,
						label = "Mid-flight file overlap guard",
					},
				}),
				ds.Settings.Rule(),
				search.anchor("caps", ui.column {
					w_full = true,
					p = "$space.4",
					gap = "$space.3",
					ui.row {
						w_full = true,
						gap = "$space.3",
						ui.column {
							grow = 1,
							gap = "$space.1",
							ui.text { "Default max CI retries", text_size = "$font.size.xs", color = "$text.secondary" },
							ds.TextField {
								value = max_ci,
							},
						},
						ui.column {
							grow = 1,
							gap = "$space.1",
							ui.text { "Default max review iterations", text_size = "$font.size.xs", color = "$text.secondary" },
							ds.TextField {
								value = max_rev,
							},
						},
					},
					ds.Button {
						tone = "primary",
						size = "sm",
						on_click = save_guard_and_caps,
						ui.text { "Save guard & caps", text_size = "$font.size.xs" },
					},
				}),
			},
		},
	}
end

return M
