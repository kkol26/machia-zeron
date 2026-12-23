-- How full a model's context is, as the composer's ring shows it and its
-- card says it (Zeron's crates/ui/src/context_usage.rs): what the agent
-- reports (tokens in it, the window's size, either missing), how full that
-- is, the ink it reads in (the text's own, amber from three quarters, red
-- from nine tenths), and the card itself.
--
--   context_usage.fraction(u)  0 to 1, or nil while it can't be said
--   context_usage.lines(u)     the card's two lines, as Zeron writes them
--   context_usage.ink(f)       the ring's and the bar's ink at `f`
--   Card { usage = fn }        the card (ds/hover_card's), "Context window"
--                              and how full at its head, a slim bar, the
--                              lines (followed as the usage changes)

local locale = require("@self/locale")
local HoverCard = require("@self/hover_card")
local progress = require("@self/progress")
local PanelHome = require("@self/panel_home")
local Icon = require("@self/icon")
local Menu = require("@self/menu")

export type Call = { input: number, output: number, cachedInput: number?, reasoningOutput: number? }
export type Usage = { tokens: number?, window: number?, last_call: Call? }
type Category = { id: string?, name: string, tokens: number, kind: string?, isDeferred: boolean? }
type Detail = { name: string?, serverName: string?, path: string?, agentType: string?, tokens: number, isLoaded: boolean?, display: string? }
export type EstimateGroup = { key: string, entries: { Detail } }
type Inventory = { mcpTools: { Detail }?, skills: { Detail }?, workspaceSkills: { Detail }? }
type MessageBreakdown = {
	toolCallTokens: number?, toolResultTokens: number?, attachmentTokens: number?,
	userMessageTokens: number?, assistantMessageTokens: number?, redirectedContextTokens: number?, unattributedTokens: number?,
	toolCallsByType: { { name: string, callTokens: number, resultTokens: number } }?,
}
export type Report = {
	harness: string?, categories: { Category }?, totalTokens: number?, maxTokens: number?,
	saved: boolean?, detail: string?,
	inventory: Inventory?,
	isAutoCompactEnabled: boolean?, autoCompactThreshold: number?,
	mcpTools: { Detail }?, mcpInstructions: { Detail }?, memoryFiles: { Detail }?, agents: { Detail }?,
	systemTools: { Detail }?, deferredBuiltinTools: { Detail }?, systemPromptSections: { Detail }?,
	skills: { skillFrontmatter: { Detail }? }?,
	messageBreakdown: MessageBreakdown?,
}

local M = {}

-- A count of tokens, its thousands grouped ("408,389").
function M.grouped(n: number): string
	local digits = string.format("%d", math.max(0, math.floor(n + 0.5)))
	local out = string.reverse((string.gsub(string.reverse(digits), "(%d%d%d)", "%1,")))
	return (string.gsub(out, "^,", ""))
end

function M.fraction(u: Usage?): number?
	if u and u.tokens and u.window and u.window > 0 then
		return math.clamp(u.tokens / u.window, 0, 1)
	end
	return nil
end

-- Used of the window and what is left; or what is known of it (tokens
-- with no window, a window with nothing counted yet, nothing at all).
function M.lines(u: Usage?): (string, string?)
	local tokens = if u then u.tokens else nil
	local window = if u then u.window else nil
	if tokens and window and window > 0 then
		return locale.s("ds.composer.context.of", { used = M.grouped(tokens), window = M.grouped(window) }),
			locale.s("ds.composer.context.left", { n = M.grouped(math.max(window - tokens, 0)) })
	elseif tokens then
		return locale.s("ds.composer.context.used_only", { n = M.grouped(tokens) }), locale.s("ds.composer.context.no_limit")
	elseif window and window > 0 then
		return locale.s("ds.composer.context.capacity", { n = M.grouped(window) }), locale.s("ds.composer.context.waiting")
	end
	return locale.s("ds.composer.context.unreported"), nil
end

function M.ink(f: number): string
	return if f >= 0.9 then "$danger" elseif f >= 0.75 then "$warning" else "$text.secondary"
end

-- The ring itself: a faint track under an arc from twelve o'clock, in the
-- ink of how full it is, the chips' glyph size (12 across its ink, so it
-- reads as one of them rather than a size up).
function M.Ring(props: { fraction: () -> number, ink: ((f: number) -> string)? }): Node
	local ink = props.ink or M.ink
	return ui.canvas {
		w = 12,
		h = 12,
		shrink = 0,
		draw = function(c, w, h)
			local f = props.fraction()
			c:stroke(ui.path():arc(w / 2, h / 2, 5.25, 0, 360), "$border.strong", 1.5)
			if f > 0 then
				c:stroke(ui.path():arc(w / 2, h / 2, 5.25, -90, 360 * f), ink(f), 1.5, { cap = "round" })
			end
		end,
	}
end

-- A plan's usage, as Zeron's account ring reads it: the accent, so it reads
-- apart from the context ring; amber from four fifths, red from 95%.
function M.usage_ink(f: number): string
	return if f >= 0.95 then "$danger" elseif f >= 0.8 then "$warning" else "$accent"
end

local function tone(f: number): progress.Tone
	return if f >= 0.9 then "danger" elseif f >= 0.75 then "warning" else "neutral"
end

-- The card: a hover card (ds/hover_card: the menus' glass, framed once),
-- a group's inset (its heading's row, then the
-- body on the heading's text edge). The percentage sits at the heading's
-- end in the ring's ink; the figures are tabular, so they don't jitter as
-- they count.
function M.Card(props: { usage: () -> Usage? }): Node
	local usage = props.usage
	local function fraction(): number?
		return M.fraction(usage())
	end
	local function known(): boolean
		return fraction() ~= nil
	end
	return HoverCard.Card {
		id = "composer-context-card",
		w = 248,
		p = "$space.1",
		gap = 0,
		ui.row {
			h = "$zeron.menu.heading",
			px = "$space.2",
			gap = "$space.2",
			items = "center",
			ui.text {
				locale.t("ds.composer.context.heading"),
				grow = 1,
				text_size = "$font.size.xs",
				weight = "$font.weight.medium",
				color = "$text.tertiary",
			},
			ui.show(known, ui.text {
				function(): string
					return locale.s("ds.composer.context.percent", { n = math.floor((fraction() or 0) * 100 + 0.5) })
				end,
				tabular = true,
				text_size = "$font.size.xs",
				weight = "$font.weight.medium",
				color = function(): string
					return M.ink(fraction() or 0)
				end,
			}),
		},
		ui.column {
			px = "$space.2",
			pt = "$space.1",
			pb = "$space.2",
			gap = "$space.2",
			ui.show(known, progress.ProgressBar {
				value = fraction,
				size = "thin",
				w_full = true,
				label = locale.t("ds.composer.context.heading"),
				tone = function(): progress.Tone
					return tone(fraction() or 0)
				end,
			}),
			ui.column {
				gap = "$zeron.space.hair",
				ui.text {
					function(): string
						return (M.lines(usage()))
					end,
					id = "composer-context-used",
					tabular = true,
					text_size = "$font.size.sm",
					line_height = "$font.line.sm",
					weight = "$font.weight.medium",
					color = "$text.primary",
				},
				ui.show(function(): boolean
					local _, second = M.lines(usage())
					return second ~= nil
				end, ui.text {
					function(): string
						local _, second = M.lines(usage())
						return second or ""
					end,
					id = "composer-context-left",
					tabular = true,
					text_size = "$font.size.sm",
					line_height = "$font.line.sm",
					color = "$text.tertiary",
				}),
			},
		},
	}
end

local context_colors = {
	messages = "$accent",
	used_space = "$accent",
	input = "$accent",
	uncached_input = "$accent",
	cached_input = "$zeron.visual.series.teal",
	output = "$zeron.visual.series.violet",
	other_output = "$zeron.visual.series.violet",
	reasoning = "$zeron.visual.series.amber",
	system_prompt = "$zeron.visual.series.amber",
	system_tools = "$zeron.visual.series.teal",
	mcp_tools = "$zeron.visual.series.rose",
	mcp_instructions = "$zeron.visual.series.lime",
	skills = "$zeron.visual.series.violet",
	memory_files = "$zeron.visual.series.sky",
}

local function word(key: string): string
	return locale.s(`ds.composer.context.{key}`)
end

local category_labels = {
	messages = "messages", mcp_tools = "mcp_loaded", system_tools = "system_tools", system_prompt = "system_prompt",
	skills = "skill_tokens", mcp_instructions = "mcp_server_instructions", memory_files = "memory_files",
	custom_agents = "agent_definitions", autocompact_buffer = "autocompact_buffer", compact_buffer = "compact_buffer",
	free_space = "free_space", mcp_tools_deferred = "mcp_deferred", system_tools_deferred = "system_tools_deferred",
}

local category_order = {
	messages = 1, mcp_tools = 2, system_tools = 3, system_prompt = 4, skills = 5, mcp_instructions = 6,
	custom_agents = 7, memory_files = 8, autocompact_buffer = 10, compact_buffer = 11, free_space = 12,
	mcp_tools_deferred = 13, system_tools_deferred = 14,
}

local function category_key(row: Category): string
	if row.id then return row.id end
	-- Earlier Claude builds sent display names without stable category IDs.
	local key = string.lower(row.name):gsub("[()]", ""):gsub("[%s%-]+", "_")
	if key == "mcp_server_instructions" then return "mcp_instructions" end
	if key == "auto_compaction_buffer" or key == "auto_compact_buffer" then return "autocompact_buffer" end
	return key
end

local function category_kind(row: Category): string
	if row.kind == "used" or row.kind == "deferred" or row.kind == "free" or row.kind == "buffer" then return row.kind end
	local key = category_key(row)
	if row.isDeferred or string.find(key, "deferred", 1, true) then return "deferred" end
	if key == "free_space" then return "free" end
	if string.find(key, "buffer", 1, true) then return "buffer" end
	return "used"
end

local function category_band(row: Category): number
	local kind = category_kind(row)
	return if kind == "used" then 1 elseif kind == "deferred" then 3 else 2
end

local function category_color(row: Category): string
	local kind = category_kind(row)
	if kind == "free" then return "$border.strong" end
	if kind == "deferred" then return "$text.tertiary" end
	if kind == "buffer" then return "$warning" end
	return context_colors[category_key(row)] or "$text.secondary"
end

local function detail_group(key: string, entries: { Detail }, estimated: boolean?): Node
	local open = ui.use_state(false)
	local total = 0
	if estimated then
		for _, entry in entries do total += entry.tokens end
	end
	return ui.column {
		id = `context-detail-{key}`, w_full = true,
		PanelHome.Row {
			label = word(key), icon = "document",
			on_click = if #entries > 0 then function() open:toggle() end else nil,
			expanded = if #entries > 0 then function() return open:get() end else nil,
			trail = ui.row {
				gap = "$space.2", items = "center",
				ui.text { if estimated then locale.s("ds.composer.context.token_count", { n = M.grouped(total) }) else tostring(#entries),
					color = "$text.tertiary", tabular = true, text_size = "$font.size.xs" },
				if #entries > 0 then Icon { name = function() return if open:get() then "alt-arrow-up" else "alt-arrow-down" end, size = 12 } else nil,
			},
		},
		ui.presence(function() return if open:get() then "open" else "" end, function(key: string)
			if key == "" then return ui.div {} end
			local rows = {}
			for _, item in entries do
				local name = item.name or item.agentType or item.path or item.serverName or ""
				if item.serverName and item.name then name = `{item.serverName} · {item.name}` end
				table.insert(rows, PanelHome.Row {
					label = name, tooltip = name,
					trail = ui.text { item.display or M.grouped(item.tokens), tabular = true, color = "$text.secondary", text_size = "$font.size.xs" },
				})
			end
			return ui.column { w_full = true, table.unpack(rows) }
		end, { w_full = true }),
	}
end

local function message_details(report: MessageBreakdown): (Node?, Node?)
	local rows: { Detail } = {}
	for _, item in {
		{ key = "tool_call_tokens", tokens = report.toolCallTokens },
		{ key = "tool_result_tokens", tokens = report.toolResultTokens },
		{ key = "user_message_tokens", tokens = report.userMessageTokens },
		{ key = "assistant_message_tokens", tokens = report.assistantMessageTokens },
		{ key = "attachment_tokens", tokens = report.attachmentTokens },
		{ key = "redirected_context_tokens", tokens = report.redirectedContextTokens },
		{ key = "unattributed_message_tokens", tokens = report.unattributedTokens },
	} do
		if item.tokens ~= nil then table.insert(rows, { name = word(item.key), tokens = item.tokens }) end
	end
	local tools: { Detail } = {}
	for _, item in report.toolCallsByType or {} do
		if type(item.callTokens) ~= "number" or type(item.resultTokens) ~= "number" then continue end
		table.insert(tools, {
			name = item.name, tokens = item.callTokens + item.resultTokens,
			display = locale.s("ds.composer.context.tool_token_pair", {
				calls = M.grouped(item.callTokens), results = M.grouped(item.resultTokens),
			}),
		})
	end
	return if #rows > 0 then detail_group("message_tokens", rows) else nil,
		if #tools > 0 then detail_group("tool_tokens_by_name", tools) else nil
end

local function estimates(inventory: Inventory?, recorded: { EstimateGroup }, saved: boolean?): Node
	local groups = table.clone(recorded)
	if inventory and inventory.mcpTools then table.insert(groups, { key = "available_mcp_tools", entries = inventory.mcpTools }) end
	if inventory and inventory.skills then table.insert(groups, { key = "available_skills", entries = inventory.skills }) end
	if inventory and inventory.workspaceSkills then table.insert(groups, { key = "workspace_skills", entries = inventory.workspaceSkills }) end
	if #groups == 0 then return ui.div {} end
	local rows = {}
	for _, group in groups do table.insert(rows, detail_group(group.key, group.entries, true)) end
	return ui.column {
		id = "context-token-estimates", w_full = true, gap = "$space.1",
		Menu.Rule {},
		PanelHome.Heading { label = word("token_estimates") },
		if #recorded > 0 then ui.text { word("recorded_token_estimates"), wrap = true, text_size = "$font.size.xs", color = "$text.tertiary" } else nil,
		if inventory and (inventory.mcpTools or inventory.skills) then ui.text { word(if saved then "saved_catalog_estimates" else "catalog_estimates"),
			wrap = true, text_size = "$font.size.xs", color = "$text.tertiary" } else nil,
		ui.column { w_full = true, table.unpack(rows) },
	}
end

-- The expanded summary, with provider-reported categories when available.
-- The fallback only charts the reported occupancy and the unfilled window.
function M.Breakdown(props: { usage: () -> Usage?, report: () -> Report?, loading: () -> boolean, recorded: () -> { EstimateGroup } }): Node
	local function usage(): Usage?
		local report = props.report()
		if report and report.totalTokens ~= nil and report.maxTokens ~= nil then
			return { tokens = report.totalTokens, window = report.maxTokens }
		end
		return props.usage()
	end
	local category_rows = ui.computed(function(): { Category }
		local report = props.report()
		if report and report.categories and #report.categories > 0 then
			local rows = table.clone(report.categories)
			table.sort(rows, function(a, b)
				local band_a, band_b = category_band(a), category_band(b)
				if band_a ~= band_b then return band_a < band_b end
				local rank_a = category_order[category_key(a)] or math.huge
				local rank_b = category_order[category_key(b)] or math.huge
				return if rank_a == rank_b then a.tokens > b.tokens else rank_a < rank_b
			end)
			return rows
		end
		local u = usage()
		if not u or not u.tokens then return {} end
		local rows: { Category } = {}
		local function add(id: string, tokens: number, kind: string)
			table.insert(rows, { id = id, name = word(id), tokens = tokens, kind = kind })
		end
		local call = u.last_call
		if call then
			local cached = call.cachedInput or 0
			local reasoning = call.reasoningOutput or 0
			if cached > 0 then add("cached_input", cached, "used") end
			add(if cached > 0 then "uncached_input" else "input", call.input - cached, "used")
			if reasoning > 0 then add("reasoning", reasoning, "used") end
			add(if reasoning > 0 then "other_output" else "output", call.output - reasoning, "used")
		elseif u.window and u.window > 0 then
			add("used_space", u.tokens, "used")
		end
		if u.window and u.window > 0 then add("free_space", math.max(u.window - u.tokens, 0), "free") end
		return rows
	end)
	local function note(): string?
		local report, u = props.report(), usage()
		if report and report.categories and #report.categories > 0 then
			if report.detail == "full" then return if report.saved then word("saved_full_breakdown") else nil end
			return word(if report.saved then "saved_breakdown" else "estimated")
		end
		if props.loading() then return word("loading_breakdown") end
		if u and u.last_call then return word("latest_model_call") end
		if u and u.tokens then return word("totals_only") end
		return nil
	end
	local function window(): number
		local u = usage()
		return if u then u.window or 0 else 0
	end
	local function percent(n: number, w: number): string
		return locale.s("ds.composer.context.percent", { n = string.format("%.1f", 100 * n / w) })
	end
	return ui.column {
		id = "workspace-summary-context-usage",
		w_full = true, p = "$space.2", gap = "$space.2",
		ui.row {
			items = "center", gap = "$space.2",
			ui.text { locale.t("ds.composer.context.heading"), grow = 1, color = "$text.tertiary", text_size = "$font.size.xs" },
			ui.text {
				function()
					local fraction = M.fraction(usage())
					return if fraction then percent(fraction, 1) else ""
				end,
				color = function() return M.ink(M.fraction(usage()) or 0) end,
				tabular = true, text_size = "$font.size.xs",
			},
		},
		ui.text { function() return (M.lines(usage())) end, tabular = true, weight = "$font.weight.medium", text_size = "$font.size.sm" },
		ui.show(function() return #category_rows:get() > 0 and window() > 0 end, ui.canvas {
			id = "workspace-summary-context-bar", w_full = true, h = 6,
			draw = function(c, w, h)
				c:rect(0, 0, w, h, "$border.strong", 3)
				local limit = window()
				if limit <= 0 then return end
				local x = 0
				for _, row in category_rows:get() do
					local kind = category_kind(row)
					if kind ~= "deferred" and kind ~= "free" then
						local width = math.clamp(row.tokens * w / limit, 0, math.max(0, w - x))
						if width > 0 then c:rect(x, 0, width, h, category_color(row), 2) end
						x += width
					end
				end
			end,
		}),
		ui.each(category_rows, function(item: Category, index: number, row: State<Category>): Node
			return ui.column {
				w_full = true, gap = "$space.2",
				ui.show(function()
					local previous = category_rows:get()[index - 1]
					return previous ~= nil and category_band(previous) ~= category_band(row:get())
				end, function() return Menu.Rule {} end),
				ui.row {
					id = `context-category-{category_key(item)}`,
					w_full = true, items = "center", gap = "$space.2",
					ui.div { w = 8, h = 8, shrink = 0, rounded = "$radius.sm", bg = function() return category_color(row:get()) end },
					ui.text { function()
						local label = category_labels[category_key(row:get())]
						return if label then word(label) else row:get().name
					end, grow = 1, min_w = 0, wrap = true, text_size = "$font.size.sm" },
					ui.text { function() return M.grouped(row:get().tokens) end, tabular = true, shrink = 0, color = "$text.secondary", text_size = "$font.size.xs" },
					ui.row {
						w = 48, shrink = 0, justify = "end",
						ui.text {
							function() return if category_kind(row:get()) ~= "deferred" and window() > 0 then percent(row:get().tokens, window()) else "—" end,
							tabular = true, text_size = "$font.size.xs", color = "$text.tertiary",
						},
					},
				},
			}
		end, { key = function(row: Category, index: number) return `{row.id or row.name}:{index}` end, w_full = true }),
		ui.show(function() return #category_rows:get() == 0 or window() <= 0 end, ui.text {
			function()
				local _, detail = M.lines(usage())
				return detail or ""
			end,
			wrap = true, color = "$text.tertiary", text_size = "$font.size.xs",
		}),
		ui.show(function()
			local report = props.report()
			return report ~= nil and (report.isAutoCompactEnabled == false or type(report.autoCompactThreshold) == "number")
		end, ui.text {
			function()
				local report = props.report()
				if not report then return "" end
				if report.isAutoCompactEnabled == false then return word("compact_disabled") end
				return locale.s("ds.composer.context.compact_threshold", { n = M.grouped(report.autoCompactThreshold or 0) })
			end,
			wrap = true, color = "$text.secondary", text_size = "$font.size.xs",
		}),
		ui.show(function() return note() ~= nil end, ui.text {
			function() return note() or "" end,
			wrap = true, color = "$text.tertiary", text_size = "$font.size.xs",
		}),
		ui.presence(function() return if props.report() then ui.json.encode(props.report()) else "" end, function(): Node
			local report = props.report()
			if not report then return ui.div {} end
			local loaded, deferred, unclassified = {}, {}, {}
			for _, tool in report.mcpTools or {} do
				table.insert(if tool.isLoaded == false then deferred elseif tool.isLoaded == true then loaded else unclassified, tool)
			end
			local skills = if report.skills then report.skills.skillFrontmatter else nil
			local groups: { { label: string, entries: { Detail }? } } = {
				{ label = "mcp_loaded", entries = loaded }, { label = "system_tools", entries = report.systemTools },
				{ label = "system_prompt", entries = report.systemPromptSections },
				{ label = "mcp_deferred", entries = deferred }, { label = "system_tools_deferred", entries = report.deferredBuiltinTools },
				{ label = "mcp_unclassified", entries = unclassified },
				{ label = "mcp_instructions", entries = report.mcpInstructions }, { label = "skills", entries = skills },
				{ label = "memory_files", entries = report.memoryFiles }, { label = "agent_definitions", entries = report.agents },
			}
			local details = {}
			for _, group in groups do
				if group.entries and #group.entries > 0 then table.insert(details, detail_group(group.label, group.entries)) end
			end
			if report.messageBreakdown then
				local messages, tools = message_details(report.messageBreakdown)
				if messages then table.insert(details, messages) end
				if tools then table.insert(details, tools) end
			end
			return ui.column { w_full = true, table.unpack(details) }
		end, { w_full = true }),
		ui.presence(function()
			local report = props.report()
			return ui.json.encode({ recorded = props.recorded(), inventory = if report then report.inventory else nil, saved = report ~= nil and report.saved == true })
		end, function(): Node
			local report = props.report()
			return estimates(if report then report.inventory else nil, props.recorded(), if report then report.saved else nil)
		end, { w_full = true }),
	}
end

return M
