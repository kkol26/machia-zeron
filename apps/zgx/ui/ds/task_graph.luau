--!strict
-- Interactive DAG Graph view for Subtask Proposals and full Project Task Pools.
-- Renders layered topological columns with status pills, solid declared edges,
-- and highlighted Task Manager `managerDeps` edges.

local tasks_store = require("@account/tasks")
local EmptyState = require("@self/empty_state")
local surface = require("@ds/surface")

local M = {}

export type GraphProps = {
	stacked: (() -> boolean)?,
	tasks: () -> { tasks_store.ProjectTask },
	on_select: ((task: tasks_store.ProjectTask) -> ())?,
	compact: boolean?,
}

local function status_tone(kind: string): string
	if kind == "completed" then
		return "$zeron.status.done"
	elseif kind == "inProgress" or kind == "verifyingCi" or kind == "inReview" then
		return "$zeron.status.working"
	elseif kind == "needsDecision" or kind == "needsHumanReview" or kind == "proposed" then
		return "$zeron.status.approval"
	elseif kind == "failed" then
		return "$zeron.status.failed"
	end
	return "$text.tertiary"
end

local function compute_layers(items: { tasks_store.ProjectTask }): { { tasks_store.ProjectTask } }
	local by_id: { [string]: tasks_store.ProjectTask } = {}
	for _, t in items do
		by_id[t.id] = t
	end
	local depth: { [string]: number } = {}
	local visiting: { [string]: boolean } = {}
	local function get_depth(id: string): number
		if depth[id] ~= nil then
			return depth[id]
		end
		if visiting[id] then
			return 0
		end
		visiting[id] = true
		local t = by_id[id]
		local max_d = 0
		if t then
			for _, d in (t.declaredDeps or {}) do
				if by_id[d] then
					max_d = math.max(max_d, get_depth(d) + 1)
				end
			end
			for _, d in (t.managerDeps or {}) do
				if by_id[d] then
					max_d = math.max(max_d, get_depth(d) + 1)
				end
			end
		end
		visiting[id] = nil
		depth[id] = max_d
		return max_d
	end
	local max_layer = 0
	for _, t in items do
		max_layer = math.max(max_layer, get_depth(t.id))
	end
	local layers: { { tasks_store.ProjectTask } } = {}
	for l = 0, max_layer do
		layers[l + 1] = {}
	end
	for _, t in items do
		local l = (depth[t.id] or 0) + 1
		table.insert(layers[l], t)
	end
	return layers
end

function M.Graph(props: GraphProps): Node
	local compact = props.compact == true
	local function stacked(): boolean
		return props.stacked ~= nil and props.stacked()
	end
	local root_props: { [any]: any } = {
		w_full = true,
		h_full = if compact then nil else true,
		grow = if compact then nil else 1,
		min_h = if compact then nil else 0,
		gap = "$space.3",
		p = if compact then "$space.2" else "$space.4",
	}
	if compact then
		root_props.bg = "$surface.base"
		root_props.rounded = "$radius.md"
		root_props.border = 1
		root_props.border_color = "$border"
		table.insert(root_props, ui.text {
			"Execution dependency graph",
			text_size = "$font.size.xs",
			line_height = "$font.line.xs",
			weight = "$font.weight.semibold",
			color = "$text.secondary",
		})
	end
	table.insert(root_props, ui.presence(function(): string
		local items = props.tasks()
		if #items == 0 then
			return "empty"
		end
		local parts: { string } = {}
		for _, t in items do
			table.insert(parts, `{t.id}:{tasks_store.status_kind(t)}:{tostring(t.updatedAt or 0)}`)
		end
		return table.concat(parts, "|")
	end, function(key: string): Node
		local function empty_view(): Node
			local state = EmptyState {
				icon = "git-branch",
				size = "sm",
				fill = true,
				title = "No tasks in graph",
				body = "Queued or running subtasks and their dependencies will appear here.",
			}
			if compact then
				return state
			end
			return ui.column {
				w_full = true,
				h_full = true,
				grow = 1,
				min_h = 0,
				items = "center",
				justify = "center",
				state,
			}
		end
		if key == "empty" then
			return empty_view()
		end
		local items = props.tasks()
		if #items == 0 then
			return empty_view()
		end
		local title_by_id: { [string]: string } = {}
		for _, t in items do
			title_by_id[t.id] = t.title
		end
		local layers = compute_layers(items)
		local cols: { Node } = {}
		for idx, layer in layers do
			local cards: { Node } = {}
			for _, t in layer do
				local sk = tasks_store.status_kind(t)
				local evals = tasks_store.evaluate_dependencies(t, items)
				local dep_labels: { string } = {}
				local has_unresolved = false
				for _, ev in evals do
					if ev.state ~= "satisfied" and ev.state ~= "waived" then
						has_unresolved = true
					end
					local prefix = if ev.state == "waived" then "waived: "
						elseif ev.state == "wrongTarget" then "wrong target: "
						elseif ev.state == "unresolvedCancelled" then "cancelled: "
						elseif ev.state == "legacyUnclear" then "unclear: "
						elseif ev.kind == "schedulingHold" then "hold: "
						elseif ev.kind == "deliveredOutcome" then "outcome: "
						else "needs revision: "
					table.insert(dep_labels, `{prefix}{ev.title}`)
				end
				table.insert(
					cards,
					surface {
						key = t.id,
						p = "$space.3",
						gap = "$space.1",
						bg = "$surface.raised",
						border = 1,
						border_color = if has_unresolved or #(t.managerDeps or {}) > 0 then "$zeron.status.approval" else "$border.subtle",
						on_click = if props.on_select
							then function()
								(props.on_select :: any)(t)
							end
							else nil,
						ui.row {
							items = "center",
							gap = "$space.2",
							ui.div { w = 8, h = 8, rounded = "$radius.full", bg = status_tone(sk), shrink = 0 },
							ui.text {
								t.title,
								text_size = "$font.size.sm",
								line_height = "$font.line.sm",
								weight = "$font.weight.medium",
								color = "$text.primary",
								wrap = true,
							},
						},
						ui.text {
							`{tasks_store.domain_label(t.domain)} · {tasks_store.topology_summary(t.execution)}`,
							text_size = "$font.size.xs",
							line_height = "$font.line.xs",
							color = "$text.tertiary",
						},
						if #dep_labels > 0
							then ui.text {
								table.concat(dep_labels, " · "),
								text_size = "$font.size.xs",
								line_height = "$font.line.xs",
								color = "$text.secondary",
								wrap = true,
							}
							else ui.text {
								"Starts first",
								text_size = "$font.size.xs",
								line_height = "$font.line.xs",
								color = "$text.tertiary",
							},
					}
				)
			end
			table.insert(
				cols,
				ui.column {
					key = tostring(idx),
					grow = 1,
					min_w = function() return ui.raw(if stacked() then 0 else 180, "keep a readable graph stage width") end,
					gap = "$space.2",
					ui.text {
						`Stage {idx}`,
						text_size = "$font.size.xs",
						color = "$text.tertiary",
						weight = "$font.weight.medium",
					},
					table.unpack(cards),
				}
			)
		end
		local graph_row = ui.div {
			w_full = true,
			gap = "$space.3",
			direction = function(): Direction return if stacked() then "column" else "row" end,
			flex_wrap = function() return not stacked() end,
			items = function(): Align return if stacked() then "stretch" else "start" end,
			table.unpack(cols),
		}
		if compact then
			return graph_row
		end
		return ui.column {
			w_full = true,
			h_full = true,
			grow = 1,
			min_h = 0,
			gap = "$space.3",
			ui.text {
				"Execution dependency graph",
				text_size = "$font.size.xs",
				line_height = "$font.line.xs",
				weight = "$font.weight.semibold",
				color = "$text.secondary",
			},
			ui.scroll {
				w_full = true,
				grow = 1,
				min_h = 0,
				graph_row,
			},
		}
	end, { w_full = true, h_full = if compact then nil else true, grow = 1, min_h = 0 }))
	return ui.column(root_props)
end

return M
