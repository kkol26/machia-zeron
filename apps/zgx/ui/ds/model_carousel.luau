--!strict
-- Cover-flow provider logo carousel for multi-model task attempts.
-- Styled after the FIFA/EA FC kit selector: left/right arrows flanking
-- dimmed smaller side provider logos and a prominent active center logo.

local tasks_store = require("@account/tasks")
local AgentMark = require("@self/agent_mark")
local control = require("@self/control")
local Badge = require("@self/badge")
local IconButton = require("@self/icon_button").IconButton

local M = {}

export type Candidate = {
	id: string,
	harness: string,
	model: string,
	label: string?,
	status: string?,
}

export type Props = {
	candidates: { Candidate },
	selected_index: number,
	on_select: (index: number) -> (),
}

function M.harness_to_mark(harness: string): string
	local h = string.lower(harness or "")
	if h == "codex" or h == "openai" then
		return "openai"
	elseif h == "claude" or h == "claude-code" or h == "claude_code" then
		return "claude"
	elseif h == "gemini" or h == "google" then
		return "provider-gemini"
	elseif h == "grok" or h == "xai" then
		return "grok"
	elseif h == "cursor" then
		return "cursor"
	elseif h == "agy" or h == "antigravity" then
		return "antigravity"
	elseif h == "devin" then
		return "devin"
	elseif h == "opencode" then
		return "opencode"
	elseif h == "pi" then
		return "pi"
	elseif h == "hermes" then
		return "hermes"
	elseif h == "muse" then
		return "muse"
	end
	return h
end

-- The same previous/current/next selector in the provider position of a chat header.
function M.Header(props: { candidates: { tasks_store.CandidateEntry }, selected: () -> number, on_select: (number) -> () }): Node
	local list = props.candidates
	local count = #list
	local current = ui.ref()
	local function select_and_focus(i: number)
		props.on_select(i)
		ui.after(0, function()
			local button = current:peek()
			if button then button:focus() end
		end)
	end
	return ui.presence(function(): string
		return tostring(props.selected())
	end, function(key: string): Node
		local index = tonumber(key) or 1
		local previous = (index - 2) % count + 1
		local following = index % count + 1
		local function slot(i: number): Node
			local cand = list[i]
			local active = i == index
			return ui.row {
				id = "task-focus-model-" .. i,
				ref = if active then current else nil,
				w = 26, h = 26, shrink = 0, items = "center", justify = "center",
				role = "button", label = cand.model, tooltip = cand.model,
				focusable = count > 1, cursor = if count > 1 then "pointer" else nil,
				on_click = if count > 1 then function() props.on_select(i) end else nil,
				on_key = if count > 1 then function(e): boolean
					if e.key == "Enter" or e.key == "Space" then
						select_and_focus(i)
						return true
					elseif e.key == "Left" or e.key == "Right" then
						select_and_focus(if e.key == "Left" then previous else following)
						return true
					end
					return false
				end else nil,
				selected = active, color = if active then "$text.primary" else "$text.secondary",
				rounded = "$radius.md", border = 1,
				border_color = if active and count > 1 then "$focus.ring" else "#00000000",
				hover = if count > 1 then { bg = "$hover" } else nil,
				focus = control.ring,
				ui.div {
					items = "center", justify = "center",
					opacity = if active then 1 else 0.52,
					AgentMark {
						label = cand.label or cand.model, mark = M.harness_to_mark(cand.harness),
						seed = cand.harness, size = if active then 16 else 14, bare = true,
					},
				},
			}
		end
		return ui.row {
			shrink = 0, items = "center", gap = "$zeron.space.hair",
			if count > 1 then slot(previous) else nil,
			slot(index),
			if count > 2 then slot(following) else nil,
		}
	end, { shrink = 0 })
end

local function logo_slot(cand: Candidate, active: boolean, on_click: (() -> ())?): Node
	local mark = M.harness_to_mark(cand.harness)
	local size = if active then 44 else 28
	local box_size = if active then 58 else 40
	return ui.div {
		key = `carousel-slot-{cand.id}-{if active then "active" else "side"}`,
		w = box_size,
		h = box_size,
		shrink = 0,
		items = "center",
		justify = "center",
		rounded = if active then "$radius.lg" else "$radius.md",
		bg = if active then "$surface.raised" else "$surface.sunken",
		border = 1,
		border_color = if active then "$focus.ring" else "$border.subtle",
		opacity = if active then 1 else ui.raw(0.48, "dim inactive side logos in cover-flow carousel"),
		cursor = if on_click then "pointer" else "default",
		on_click = on_click,
		hover = if not active and on_click then { opacity = ui.raw(0.85, "brighten side logo on hover") } else nil,
		AgentMark {
			label = cand.label or cand.model or cand.harness,
			mark = mark,
			seed = cand.harness,
			size = size,
		},
	}
end

local function status_tone(st: string?): "success" | "danger" | "warning" | "neutral"
	if st == "passed" or st == "completed" then
		return "success"
	elseif st == "failed" then
		return "danger"
	elseif st == "running" or st == "verifyingCi" or st == "inReview" or st == "inProgress" then
		return "warning"
	end
	return "neutral"
end

function M.Carousel(props: Props): Node
	local list = props.candidates
	local count = #list
	if count == 0 then
		return ui.div {}
	end

	local active_idx = math.max(1, math.min(count, props.selected_index))
	local active = list[active_idx]
	local prev_idx = if active_idx == 1 then count else active_idx - 1
	local next_idx = if active_idx == count then 1 else active_idx + 1

	local dots: { Node } = {}
	for i = 1, count do
		local idx = i
		local is_cur = idx == active_idx
		table.insert(dots, ui.div {
			key = `dot-{idx}`,
			w = if is_cur then 14 else 6,
			h = 6,
			rounded = "$radius.full",
			bg = if is_cur then "$focus.ring" else "$border.subtle",
			cursor = "pointer",
			on_click = function()
				props.on_select(idx)
			end,
		})
	end

	local stage_children: { any } = {
		w_full = true,
		items = "center",
		justify = "center",
		gap = "$space.3",
	}
	if count > 1 then
		table.insert(stage_children, IconButton {
			id = "carousel-prev",
			icon = "alt-arrow-left",
			label = "Previous implementation model",
			size = "sm",
			tone = "quiet",
			on_click = function()
				props.on_select(prev_idx)
			end,
		})
		table.insert(stage_children, logo_slot(list[prev_idx], false, function()
			props.on_select(prev_idx)
		end))
	end

	table.insert(stage_children, logo_slot(active, true, nil))

	if count > 2 or (count == 2 and next_idx ~= prev_idx) then
		table.insert(stage_children, logo_slot(list[next_idx], false, function()
			props.on_select(next_idx)
		end))
	elseif count == 2 then
		-- When there are exactly 2 models, keep right-hand preview symmetric as a subtle secondary ghost or omit duplicate.
		table.insert(stage_children, ui.div { w = 40, h = 40, shrink = 0 })
	end

	if count > 1 then
		table.insert(stage_children, IconButton {
			id = "carousel-next",
			icon = "alt-arrow-right",
			label = "Next implementation model",
			size = "sm",
			tone = "quiet",
			on_click = function()
				props.on_select(next_idx)
			end,
		})
	end

	return ui.column {
		w_full = true,
		py = "$space.2",
		px = "$space.3",
		gap = "$space.2",
		items = "center",
		bg = "$surface.raised",
		rounded = "$radius.md",
		border = 1,
		border_color = "$border.subtle",
		ui.row(stage_children),
		ui.row {
			items = "center",
			gap = "$space.2",
			ui.text {
				active.model,
				text_size = "$font.size.sm",
				weight = "$font.weight.semibold",
				color = "$text.primary",
			},
			ui.text {
				`· {active.harness} ({active_idx}/{count})`,
				text_size = "$font.size.xs",
				color = "$text.tertiary",
			},
			if active.status
				then Badge.Badge { label = active.status :: string, tone = status_tone(active.status) }
				else nil,
		},
		if count > 1
			then ui.row { items = "center", gap = "$space.1", table.unpack(dots) }
			else nil,
	}
end

return M
