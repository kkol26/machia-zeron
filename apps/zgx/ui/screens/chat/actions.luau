local sessions = require("@account/sessions")
local route = require("@app/screens/shell/route")
local toast = require("@ds/toast")

local M = {}

function M.copy_link(id: string, copied: string, unavailable: string)
	sessions.link(id):after(function(link: any)
		if type(link) == "string" then
			ui.clipboard.write(link)
			toast.show { title = copied, tone = "success" }
		end
	end, function()
		toast.show { title = unavailable, tone = "danger" }
	end)
end

function M.archive(id: string)
	if route.current:peek().session == id then
		route.new_chat()
	end
	sessions.archive(id)
end

function M.archive_blocked(status: string?): boolean
	return status == "working" or status == "waiting"
end

function M.rename(id: string, title: string)
	sessions.rename(id, string.sub(title, 1, 200))
end

return M
