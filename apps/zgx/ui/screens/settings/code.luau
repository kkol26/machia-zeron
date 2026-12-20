--!strict
local ds = require("@ds")
local general = require("@app/screens/settings/general")
local defaults = require("@app/screens/settings/task_defaults")
local search = require("@app/screens/settings/search")

local M = {}

search.index("git", "Git", "git branch merge direct commit delivery", {
	{ key = "delivery", title = "Delivery", terms = "branch direct commit merge" },
	{ key = "commit_credit", title = ui.t("settings.general.commit_credit.label"), terms = ui.t("settings.general.commit_credit.terms") },
})
search.index("autonomy", "Autonomy", "autonomy permission access supervised auto-accept", {})

function M.delivery(project_id: string?): Node
	return ds.Settings.Section {
		title = "Delivery",
		search.anchor("delivery", ds.Settings.Group { defaults.row("gitDelivery", project_id) }),
	}
end

function M.access(project_id: string?): Node
	return ds.Settings.Section {
		title = "Autonomy",
		ds.Settings.Group { defaults.row("access", project_id) },
	}
end

M.git = {
	ID = "git",
	TITLE = "Git",
	view = function(): Node
		return ds.Settings.Page {
			title = "Git",
			M.delivery(),
			ds.Settings.Section { title = "Commit credit", ds.Settings.Group { general.commit_credit() } },
		}
	end,
}
M.autonomy = {
	ID = "autonomy",
	TITLE = "Autonomy",
	view = function(): Node
		return ds.Settings.Page { title = "Autonomy", ds.Settings.Group { defaults.row("access") } }
	end,
}

return M
