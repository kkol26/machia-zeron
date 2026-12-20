--!strict
local ds = require("@ds")
local locale = require("@ds/locale")
local toast = require("@ds/toast")
local ContextMenu = require("@ds/context_menu")
local FadeText = require("@ds/fade_text")
local FileViewer = require("@ds/file_viewer")
local auth = require("@account/auth")
local sessions = require("@account/sessions")
local route = require("@app/screens/shell/route")
local view = require("@app/screens/shell/view")

export type Artifact = {
	id: string,
	name: string,
	kind: string,
	source: string,
	chat: string,
	chat_title: string,
	created: number,
	url: string?,
	thumbnail: string?,
	filename: string?,
	excerpt: string?,
}

local M = {}
local prefix = "shell.workspace.library_"
local function label(key: string)
	return locale.t(prefix .. key)
end

local revision = ui.shared("library.revision", 0)
local query = ui.state("shell_library_artifact_query", "")
local source = ui.state("shell_library_artifact_source", "all")
local kind = ui.state("shell_library_artifact_kind", "all")
local sort = ui.state("shell_library_artifact_sort", "recent")
local types = { "document", "pdf", "website", "spreadsheet", "presentation", "image", "video", "audio", "archive", "data", "file" }
local icons: { [string]: any } = {
	document = "document", pdf = "document", website = "global", spreadsheet = "document",
	presentation = "document", image = "gallery", video = "play", audio = "play",
	archive = "archive-minimalistic", data = "file-code", file = "document",
}

function M.read(): { Artifact }
	return ui.call("library.list", {}):await()
end

function M.scan()
	return ui.call("library.scan", {}):await()
end

function M.open(id: string)
	ui.call("library.open", { id = id }):after(function() end, function()
		toast.show { tone = "danger", title = locale.s(prefix .. "open_failed") }
	end)
end

local function export(id: string, name: string)
	ui.task(function()
		local target = ui.save_file({ title = locale.s(prefix .. "save_copy"), name = name }):await()
		if target then
			ui.call("library.export", { id = id, path = target.path }):after(function() end, function()
				toast.show { tone = "danger", title = locale.s(prefix .. "save_failed") }
			end)
		end
	end)
end

type Preview = FileViewer.Doc & { html: string?, pdf: string? }

function M.preview(id: string): Promise<Preview>
	return ui.call("library.preview", { id = id }) :: any
end

local function html_frame(source: string): string
	local doc = [[<meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:; base-uri 'none'; form-action 'none'">]] .. source
	local escaped = string.gsub(doc, '[&"<>]', { ["&"] = "&amp;", ['"'] = "&quot;", ["<"] = "&lt;", [">"] = "&gt;" })
	return [[<!doctype html><style>html,body,iframe{width:100%;height:100%;margin:0;border:0;display:block}</style><iframe sandbox title="Artifact" srcdoc="]] .. escaped .. [["></iframe>]]
end

function M.Preview(id: string, name: string): Node
	local doc = ui.use_state({ path = name, state = "loading" } :: Preview)
	local alive = true
	ui.on_cleanup(function() alive = false end)
	M.preview(id):after(function(value: Preview)
		if alive then doc:set(value) end
	end, function()
		if alive then doc:set({ path = name, state = "error", error = locale.s(prefix .. "open_failed") }) end
	end)
	return ui.column {
		id = "library-artifact-preview", w_full = true, grow = 1, min_h = 0,
		ui.row {
			w_full = true, justify = "end", px = "$space.2",
			ds.IconButton {
				icon = "download", label = label("save_copy"), tone = "quiet", size = "sm",
				on_click = function() export(id, doc:peek().path) end,
			},
		},
		ui.presence(function()
			local value = doc:get()
			return if value.html then "html" elseif value.pdf then "pdf" else "file"
		end, function(kind: string): Node
			if kind == "file" then
				return FileViewer { doc = function() return doc:get() end, readonly = true }
			end
			local value = doc:peek()
			return ui.webview {
				w_full = true, grow = 1, min_h = 0,
				profile = "ephemeral", messages = false, new_windows = false, inspectable = false,
				src = value.pdf,
				html = if value.html then html_frame(value.html) else nil,
				on_error = function()
					if alive then
						doc:set({ path = value.path, state = "error", error = locale.s(prefix .. "open_failed") })
					end
				end,
			}
		end, { w_full = true, grow = 1, min_h = 0 }),
	}
end

local function card(_item: Artifact, _index: number, row: State<Artifact>): Node
	local item = row:get()
	local function name(): string return row:get().name end
	local function chat_title(): string return row:get().chat_title end
	local function icon_name() return icons[row:get().kind] or "document" end
	local menu = ui.use_state(false)
	return ds.Surface {
		id = "library-artifact-" .. item.id,
		kind = "raised",
		depth = "flat",
		w_full = true,
		min_w = 0,
		p = "$space.3",
		gap = "$space.2",
		rounded = "$radius.xl",
		ui.button {
			w_full = true,
			h = 146,
			rounded = "$radius.md",
			bg = "$surface.base",
			hover = { border_color = "$border" },
			border = 1,
			border_color = "$border.subtle",
			overflow = "hidden",
			items = "center",
			justify = "center",
			cursor = "pointer",
			label = name,
			on_click = function() M.open(row:get().id) end,
			ui.presence(function(): string
				return row:get().thumbnail or ""
			end, function(src: string): Node
				if src ~= "" then
					return ui.image { src = src, w_full = true, h_full = true, fit = "cover", aria_hidden = true }
				end
				return ui.column {
					w_full = true,
					h_full = true,
					items = "center",
					justify = "center",
					gap = "$space.2",
					p = "$space.3",
					ds.Icon { name = icon_name(), size = 30, color = "$text.secondary" },
					ui.text {
						function(): string return row:get().excerpt or "" end,
						w_full = true,
						wrap = true,
						color = "$text.secondary",
						text_size = "$font.size.xs",
						line_height = "$font.line.xs",
					},
				}
			end, { w_full = true, h_full = true }),
		},
		ui.row {
			w_full = true, min_w = 0, items = "center", gap = "$space.2",
			FadeText { name, grow = 1, min_w = 0, weight = "$font.weight.semibold", color = "$text.primary", text_size = "$font.size.md" },
			ContextMenu {
				open = menu,
				label = label("actions"),
				items = function()
					local entry = row:get()
					local url = entry.url
					return {
						{ label = label("open"), on_select = function() M.open(entry.id) end },
						if url
							then { label = label("copy_link"), on_select = function() ui.clipboard.write(url) end }
							else { label = label("save_copy"), on_select = function() export(entry.id, entry.filename or entry.name) end },
					}
				end,
				ds.IconButton {
					icon = "more-horizontal", label = label("actions"), tone = "quiet", size = "sm",
					on_click = function() menu:set(not menu:peek()) end,
				},
			},
		},
		FadeText {
			function(): string
				local entry = row:get()
				return locale.s(prefix .. entry.kind) .. " · " .. locale.s(prefix .. entry.source)
			end,
			w_full = true,
			color = "$text.secondary",
			text_size = "$font.size.xs",
			line_height = "$font.line.xs",
		},
		ui.show(function(): boolean return chat_title() ~= "" end, ui.button {
			w_full = true,
			min_w = 0,
			justify = "start",
			bg = "#00000000",
			hover = { bg = "$hover" },
			rounded = "$radius.sm",
			cursor = "pointer",
			label = chat_title,
			on_click = function()
				local entry = row:get()
				local snapshot = sessions.now:peek()
				for _, list in { snapshot.chats, snapshot.archived or {} } do
					for _, chat in list do
						if chat.id == entry.chat then
							view.destination:set("home")
							route.open_session(entry.chat)
							return
						end
					end
				end
				toast.show { tone = "neutral", title = locale.s(prefix .. "chat_unavailable") }
			end,
			FadeText { chat_title, w_full = true, color = "$text.tertiary", text_size = "$font.size.xs", line_height = "$font.line.xs" },
		}),
	}
end

M.View = ui.component(function(): Node
	local columns = ui.use_state(3)
	local items = ui.use_state({} :: { Artifact })
	local status = ui.use_state("loading")
	local scanning = ui.use_state(true)
	local scope = ui.computed(function(): string
		local account = auth.account:get()
		return (if account.user then account.user.id else "") .. "/" .. (account.organization_id or "")
	end)
	local ready = ui.computed(function(): boolean
		return sessions.now:get().state ~= "loading" and auth.state:get() ~= "restoring"
	end)
	local request = 0
	local previous_scope = ""

	ui.effect(function()
		local current = scope:get()
		revision:get()
		if current ~= previous_scope then
			previous_scope = current
			items:set({})
			status:set("loading")
		end
		request += 1
		local ticket = request
		if not ready:get() then return end
		ui.task(function()
			local ok, result = pcall(M.read)
			if request == ticket then
				if ok then
					items:set(result or {})
					status:set("ready")
				else
					status:set("error")
				end
			end
		end)
	end)
	ui.effect(function()
		local current = scope:get()
		if not ready:get() then return end
		scanning:set(true)
		ui.task(function()
			pcall(M.scan)
			if scope:peek() == current then scanning:set(false) end
		end)
	end)

	local filtered = ui.computed(function(): { Artifact }
		local q = string.lower(string.match(query:get(), "^%s*(.-)%s*$") or "")
		local chosen_source, chosen_kind = source:get(), kind:get()
		local out = {}
		for _, entry in items:get() do
			if (chosen_source == "all" or entry.source == chosen_source)
				and (chosen_kind == "all" or entry.kind == chosen_kind)
				and (q == "" or string.find(string.lower(entry.name .. " " .. entry.chat_title .. " " .. (entry.url or "")), q, 1, true))
			then
				table.insert(out, entry)
			end
		end
		if sort:get() == "name" then
			table.sort(out, function(a: Artifact, b: Artifact)
				local lhs, rhs = string.lower(a.name), string.lower(b.name)
				return if lhs == rhs then a.id < b.id else lhs < rhs
			end)
		end
		return out
	end)

	local type_options: { any } = { { value = "all", label = label("all_types") } }
	for _, value in types do
		table.insert(type_options, { value = value, label = label(value) })
	end

	return ui.column {
		id = "library-workspace",
		w_full = true, h_full = true, min_w = 0, min_h = 0,
		bg = "$zeron.inset.bg", border = 1, border_color = "$zeron.inset.edge",
		rounded = "$zeron.inset.radius", overflow = "hidden", items = "center",
		ui.column {
			w_full = true, max_w = 1080, h_full = true, min_w = 0, min_h = 0,
			p = "$space.6", gap = "$space.4",
			ui.row {
				w_full = true, items = "center", justify = "between", gap = "$space.3", wrap = true,
				ui.column {
					gap = "$space.1",
					ui.text { locale.t("shell.workspace.library"), heading = 1, text_size = "$font.size.xl", weight = "$font.weight.semibold", color = "$text.primary" },
					ui.text { label("description"), text_size = "$font.size.sm", color = "$text.secondary" },
				},
				ui.div {
					id = "library-search",
					w = 240,
					ds.SearchField { value = query, placeholder = label("search"), size = "sm", w_full = true },
				},
			},
			ui.row {
				w_full = true, items = "center", justify = "between", gap = "$space.3", wrap = true,
				ds.Segmented {
					id = "library-filter",
					value = source,
					label = label("source"),
					options = {
						{ value = "all", label = label("all_artifacts") },
						{ value = "attached", label = label("attached") },
						{ value = "created", label = label("created") },
						{ value = "reference", label = label("reference") },
					},
				},
				ui.row {
					gap = "$space.2",
					ds.Select { value = kind, options = type_options, name = label("type"), size = "sm" },
					ds.Select {
						value = sort, name = label("sort"), size = "sm",
						options = {
							{ value = "recent", label = label("recent") },
							{ value = "name", label = label("name") },
						},
					},
				},
			},
			ui.presence(function(): boolean return #filtered:get() > 0 end, function(has_items: boolean): Node
				if not has_items then
					return ui.column {
						w_full = true, grow = 1, min_h = 0, items = "center", justify = "center",
						ui.presence(function(): string
							if status:get() == "error" then return "load_failed" end
							if status:get() == "loading" or scanning:get() then return "loading" end
							return if #items:get() == 0 then "empty" else "no_matches"
						end, function(key: string): Node
							return ds.EmptyState { icon = "folder-with-files", size = "md", max_w = 420, title = label(key) }
						end),
					}
				end
				return ui.scroll {
					id = "library-list",
					w_full = true, grow = 1, min_h = 0, fade = { 8, 8 }, fade_overflow = true,
					on_resize = function(size)
						columns:set(if size.w >= 790 then 3 elseif size.w >= 480 then 2 else 1)
					end,
					ui.grid {
						w_full = true,
						cols = function(): number return columns:get() end,
						gap = "$space.3",
						pb = "$space.4",
						ui.each(filtered, card, { key = function(entry: Artifact): string return entry.id end, display = "contents" }),
					},
				}
			end, { w_full = true, grow = 1, min_h = 0 }),
		},
	}
end)

return M
