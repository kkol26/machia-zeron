-- Chat and tools share these actions. The host is responsible for storing
-- their layout and placing the panes in its available space.
type Host = {
	move_tools: (string) -> (),
	set_open: (boolean) -> (),
	is_open: () -> boolean,
	fill_chat: (boolean) -> (),
	fill_tools: (boolean) -> (),
	chat_filled: () -> boolean,
	tools_filled: () -> boolean,
	split_tools: ((string) -> boolean)?,
}

local OPPOSITE = { left = "right", right = "left", top = "bottom", bottom = "top" }
local M = {}

function M.bind(host: Host)
	local function show()
		host.fill_tools(false)
		host.set_open(true)
	end
	local function move_chat(edge: string)
		host.move_tools(OPPOSITE[edge])
		show()
	end
	local function split(edge: string)
		if host.is_open() and not host.chat_filled() and host.split_tools and host.split_tools(edge) then return end
		host.move_tools(edge)
		show()
	end
	return {
		split = split,
		move_chat = move_chat,
		move_tools = host.move_tools,
		fill_chat = function(fill: boolean)
			host.fill_tools(false)
			host.fill_chat(fill)
		end,
		fill_tools = host.fill_tools,
		chat_filled = host.chat_filled,
		tools_filled = host.tools_filled,
	}
end

return M
