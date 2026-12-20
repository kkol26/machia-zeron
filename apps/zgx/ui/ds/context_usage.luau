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

export type Call = { input: number, output: number, cachedInput: number?, reasoningOutput: number? }
export type Usage = { tokens: number?, window: number?, last_call: Call? }
type Category = { id: string?, name: string, tokens: number, kind: string?, isDeferred: boolean? }
type Detail = { name: string?, serverName: string?, path: string?, agentType: string?, tokens: number, isLoaded: boolean? }
export type Report = {
	categories: { Category }, totalTokens: number, maxTokens: number,
	saved: boolean?,
	isAutoCompactEnabled: boolean?, autoCompactThreshold: number?,
	mcpTools: { Detail }?, mcpInstructions: { Detail }?, memoryFiles: { Detail }?, agents: { Detail }?,
	skills: { skillFrontmatter: { Detail }? }?,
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

local function category_kind(row: Category): string
	if row.kind then return row.kind end
	-- Older CLI versions omit kind and id. They still report deferred rows by name/flag.
	local name = string.lower(row.name)
	if row.isDeferred or string.find(name, "deferred", 1, true) then return "deferred" end
	if name == "free space" then return "free" end
	if string.find(name, "buffer", 1, true) then return "buffer" end
	return "used"
end

local function category_color(row: Category): string
	local kind = category_kind(row)
	if kind == "free" then return "$border.strong" end
	if kind == "deferred" then return "$text.tertiary" end
	if kind == "buffer" then return "$warning" end
	local key = row.id or string.gsub(string.lower(row.name), " ", "_")
	return context_colors[key] or "$text.secondary"
end

local function detail_group(label: string, entries: { Detail }): Node
	local open = ui.use_state(false)
	return ui.column {
		w_full = true,
		PanelHome.Row {
			label = label, icon = "document",
			on_click = function() open:toggle() end,
			expanded = function() return open:get() end,
			trail = ui.row {
				gap = "$space.2", items = "center",
				ui.text { tostring(#entries), color = "$text.tertiary", tabular = true, text_size = "$font.size.xs" },
				Icon { name = function() return if open:get() then "alt-arrow-up" else "alt-arrow-down" end, size = 12 },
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
					trail = ui.text { M.grouped(item.tokens), tabular = true, color = "$text.secondary", text_size = "$font.size.xs" },
				})
			end
			return ui.column { w_full = true, table.unpack(rows) }
		end, { w_full = true }),
	}
end

-- The expanded summary, with provider-reported categories when available.
-- The fallback only charts the reported occupancy and the unfilled window.
function M.Breakdown(props: { usage: () -> Usage?, report: () -> Report?, loading: () -> boolean }): Node
	local function usage(): Usage?
		local report = props.report()
		return if report then { tokens = report.totalTokens, window = report.maxTokens } else props.usage()
	end
	local category_rows = ui.computed(function(): { Category }
		local report = props.report()
		if report and #report.categories > 0 then return report.categories end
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
		if report and #report.categories > 0 then return word(if report.saved then "saved_breakdown" else "estimated") end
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
		ui.each(category_rows, function(_item: Category, _index: number, row: State<Category>): Node
			return ui.row {
				w_full = true, items = "center", gap = "$space.2",
				ui.div { w = 8, h = 8, shrink = 0, rounded = "$radius.xs", bg = function() return category_color(row:get()) end },
				ui.text { function() return row:get().name end, grow = 1, min_w = 0, wrap = true, text_size = "$font.size.sm" },
				ui.text { function() return M.grouped(row:get().tokens) end, tabular = true, shrink = 0, color = "$text.secondary", text_size = "$font.size.xs" },
				ui.row {
					w = 48, shrink = 0, justify = "end",
					ui.text {
						function() return if category_kind(row:get()) ~= "deferred" and window() > 0 then percent(row:get().tokens, window()) else "—" end,
						tabular = true, text_size = "$font.size.xs", color = "$text.tertiary",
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
			local loaded, deferred = {}, {}
			for _, tool in report.mcpTools or {} do
				table.insert(if tool.isLoaded == false then deferred else loaded, tool)
			end
			local skills = if report.skills then report.skills.skillFrontmatter else nil
			local groups: { { label: string, entries: { Detail }? } } = {
				{ label = "mcp_loaded", entries = loaded }, { label = "mcp_deferred", entries = deferred },
				{ label = "mcp_instructions", entries = report.mcpInstructions }, { label = "skills", entries = skills },
				{ label = "memory_files", entries = report.memoryFiles }, { label = "agent_definitions", entries = report.agents },
			}
			local details = {}
			for _, group in groups do
				if group.entries and #group.entries > 0 then table.insert(details, detail_group(word(group.label), group.entries)) end
			end
			return ui.column { w_full = true, table.unpack(details) }
		end, { w_full = true }),
	}
end

return M
