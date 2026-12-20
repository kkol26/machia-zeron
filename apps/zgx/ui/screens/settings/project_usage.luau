--!strict
local ds = require("@ds")
local tasks = require("@account/tasks")
local grouped = require("@ds/context_usage").grouped

local M = {}

type Usage = { inputTokens: number, outputTokens: number, cachedInputTokens: number? }
type Conversation = { title: string?, usage: Usage }

local function tokens(usage: Usage): number
	return usage.inputTokens + usage.outputTokens
end

function M.view(project_id: string): Node
	local rows = ui.use_state(nil :: { Conversation }?)
	local loading = ui.use_state(false)
	local failed = ui.use_state(false)
	local function load()
		loading:set(true)
		failed:set(false)
		tasks.project_token_usage(project_id):after(function(result: { Conversation })
			local ordered = table.clone(result)
			table.sort(ordered, function(a, b)
				return tokens(a.usage) > tokens(b.usage)
					or (tokens(a.usage) == tokens(b.usage) and (a.title or "") < (b.title or ""))
			end)
			rows:set(ordered)
			loading:set(false)
		end, function()
			failed:set(true)
			loading:set(false)
		end)
	end
	load()

	local function stat(label: string, value: number?): Node
		return ds.Settings.Row {
			label = ui.t("shell.workspace." .. label),
			control = ui.text {
				if value ~= nil then grouped(value) else ui.t("shell.workspace.project_tokens_unreported"),
				text_size = "$font.size.md",
				color = if label == "project_tokens_total" then "$text.primary" else "$text.secondary",
				weight = if label == "project_tokens_total" then "$font.weight.semibold" else nil,
			},
		}
	end

	return ds.Settings.Page {
		title = ui.t("shell.workspace.usage"),
		description = ui.t("shell.workspace.project_tokens_scope"),
		trail_top = true,
		trail = ds.Button {
			size = "sm",
			tone = "secondary",
			disabled = function() return loading:get() end,
			on_click = load,
			ui.text { ui.t("shell.workspace.refresh_usage") },
		},
		ui.show(function() return failed:get() end, ui.text { ui.t("shell.workspace.project_tokens_error"), wrap = true }),
		ui.show(function() return loading:get() and not rows:get() end, ui.text { ui.t("shell.workspace.usage_loading") }),
		ui.presence(function() return rows:get() end, function(conversations: { Conversation }?): Node
			if not conversations then return ui.div {} end
			if #conversations == 0 then
				return ds.EmptyState { icon = "list", size = "sm", title = ui.t("shell.workspace.project_tokens_empty") }
			end
			local input, output, cached = 0, 0, 0
			local cache_reported = true
			local breakdown: { Node } = {}
			for i, conversation in conversations do
				local usage = conversation.usage
				input += usage.inputTokens
				output += usage.outputTokens
				cached += usage.cachedInputTokens or 0
				cache_reported = cache_reported and usage.cachedInputTokens ~= nil
				if i <= 10 then
					table.insert(breakdown, ds.Settings.Row {
						label = if conversation.title and conversation.title ~= "" then conversation.title
							else ui.t("settings.archived.untitled"),
						control = ui.text { grouped(tokens(usage)), color = "$text.secondary" },
					})
				end
			end
			return ui.column {
				w_full = true, gap = "$space.4",
				ds.Settings.Section {
					title = ui.t("shell.workspace.project_tokens_title"),
					description = ui.t("shell.workspace.project_tokens_cache_hint"),
					ds.Settings.Group {
						stat("project_tokens_total", input + output),
						stat("project_tokens_input", input),
						stat("project_tokens_output", output),
						stat("project_tokens_cached", if cache_reported then cached else nil),
					},
				},
				ds.Settings.Section {
					title = ui.t(if #conversations > 10 then "shell.workspace.project_tokens_top_threads"
						else "shell.workspace.project_tokens_threads"),
					ds.Settings.Group { table.unpack(breakdown) },
				},
			}
		end, { w_full = true }),
	}
end

return M
