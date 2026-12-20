--!strict
local ds = require("@ds")

local M = {}

function M.query(value: State<string>?): string
	return if value then string.lower(string.match(value:get(), "^%s*(.-)%s*$") or "") else ""
end

function M.matches(text: string, query: string): boolean
	return query == "" or string.find(string.lower(text), query, 1, true) ~= nil
end

function M.empty_search(): Node
	return ds.EmptyState { icon = "search", size = "sm", title = ui.t("shell.workspace.tool_search_empty") }
end

function M.view(
	id: string, title: string, description: string, search_label: string,
	query: State<string>, actions: { Node }, body: Node, search_id: string?
): Node
	local open = ui.use_state(false)
	local label = ui.t(search_label)
	local return_focus = false
	local function close()
		return_focus = true
		query:set("")
		open:set(false)
	end
	return ui.column {
		id = id, w_full = true, items = "center",
		ds.Settings.Page {
			title = ui.t(title),
			description = ui.t(description),
			ui.column {
				w_full = true, gap = "$space.2",
				ui.row {
					id = `{id}-toolbar`,
					w_full = true, items = "center", justify = "between", flex_wrap = true, gap = "$space.2",
					ui.column {
						grow = 1, basis = 160, max_w = 240, min_w = 0, items = "start",
						ui.presence(function() return open:get() end, function(active: boolean): Node
							if not active then
								return ds.Button {
									id = search_id or `{id}-search`, size = "sm", tone = "secondary",
									on_click = function() open:set(true) end,
									on_mount = function(element)
										if return_focus then
											return_focus = false
											element:focus()
										end
									end,
									ds.Icon { name = "search", size = 14 },
									ui.text { ui.t("common.search") },
								}
							end
							return ds.TextField {
								value = query, name = label, placeholder = label,
								icon = "search", inputmode = "search", size = "sm", w_full = true, autofocus = true,
								on_key = function(event)
									if event.key ~= "Escape" then return false end
									close()
									return true
								end,
								trailing = ds.IconButton {
									icon = "close", label = ui.t("shell.workspace.tool_search_close"), size = "sm", on_click = close,
								},
							}
						end, { w_full = true }),
					},
					ui.row { gap = "$space.2", items = "center", shrink = 0, table.unpack(actions) },
				},
				body,
			},
		},
	}
end

return M
