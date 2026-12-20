-- A task row's circular status icon: green tick in a circle for done, yellow
-- dot in a circle for in progress, red alert in a circle for needs you, and a
-- muted hollow circle for idle.

local Icon = require("@self/icon")

export type State = "done" | "in_progress" | "needs_you" | "idle"

export type Props = {
	state: State | () -> State,
	size: number?,
}

type Look = { icon: Icon.Name, color: string }

local LOOKS: { [State]: Look } = {
	done = { icon = "check-circle", color = "$success" },
	in_progress = { icon = "circle-dot", color = "$warning" },
	needs_you = { icon = "alert-circle", color = "$danger" },
	idle = { icon = "circle", color = "$text.tertiary" },
}

local function look(state: State): Look
	return LOOKS[state] or LOOKS.idle
end

return function(props: Props): Node
	local size = props.size or 16
	local state = props.state
	if type(state) == "function" then
		return Icon {
			name = function(): Icon.Name
				return look(state()).icon
			end,
			size = size,
			color = function(): string
				return look(state()).color
			end,
		}
	end
	local entry = look(state)
	return Icon {
		name = entry.icon,
		size = size,
		color = entry.color,
	}
end
