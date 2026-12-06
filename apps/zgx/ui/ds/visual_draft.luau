-- A frozen window for choosing a region, and a drawing surface for the composer.

local Button = require("@self/button")
local Dialog = require("@self/dialog")
local Glass = require("@self/glass")
local IconButton = require("@self/icon_button").IconButton
local TextArea = require("@self/text_area")
local locale = require("@self/locale")
local toast = require("@self/toast")

local M = {}

function M.can_capture(): boolean
	return ui.shared("platform", ""):peek() ~= "linux"
end

export type Picture = { path: string, name: string }
export type Selection = { x1: number, y1: number, x2: number, y2: number }
export type Attach = (Picture, string?, string?, Selection?) -> ()
export type Target = () -> Attach
type Rect = { x: number, y: number, w: number, h: number }
export type Frame = { id: number, src: Bitmap | string }

function M.comment_text(note: string, selection: Selection?): string
	if not selection then
		return note
	end
	return string.format("(x: %.1f%%, y: %.1f%%) to (x: %.1f%%, y: %.1f%%) %s",
		selection.x1 * 100, selection.y1 * 100, selection.x2 * 100, selection.y2 * 100, note)
end

local function t(key: string): Message | string
	return locale.t("ds.visual_draft." .. key)
end

local function error_toast(err: any)
	local message = if type(err) == "table" and err.message then tostring(err.message) else nil
	toast.show { title = locale.s("ds.visual_draft.failed"), body = message, tone = "danger" }
end

function M.discard(frame: Frame)
	ui.invoke("chat.visual_cancel", frame.id)
end

function M.capture(on_ready: (Frame) -> (), on_error: () -> ())
	local function failed(err: any)
		on_error()
		error_toast(err)
	end
	ui.call("chat.visual_begin", nil):after(function(result: unknown)
		local data = result :: { id: number, png: string }
		ui.decode_image(data.png):after(function(bitmap)
			on_ready({ id = data.id, src = bitmap })
		end, function(err: any)
			ui.invoke("chat.visual_cancel", data.id)
			failed(err)
		end)
	end, failed)
end

function M.crop(frame: Frame, region: Rect, on_ready: (Picture) -> (), on_error: (any) -> ())
	ui.call("chat.visual_crop", { id = frame.id, x = region.x, y = region.y, w = region.w, h = region.h })
		:after(function(picture: unknown)
			on_ready(picture :: Picture)
		end, on_error)
end

function M.select_button(on_click: () -> (), disabled: (() -> boolean)?): Node
	return IconButton {
		icon = "cursor",
		label = t("select"),
		size = "lg",
		tooltip_side = "top",
		on_click = on_click,
		disabled = disabled,
	}
end

local function rect_between(a: { x: number, y: number }, b: { x: number, y: number }): Rect
	return { x = math.min(a.x, b.x), y = math.min(a.y, b.y), w = math.abs(a.x - b.x), h = math.abs(a.y - b.y) }
end

M.Region = ui.component(function(props: {
	frame: Frame,
	bounds: Rect?,
	on_close: () -> (),
	on_attach: Attach,
}): Node
	local area = ui.ref()
	local region = ui.use_state(nil :: Rect?)
	local comment = ui.use_state("")
	local selected = ui.use_state(false)
	local saving = ui.use_state(false)
	local can_save = function(): boolean
		return not saving:get() and string.find(comment:get(), "%S") ~= nil
	end
	local start: { x: number, y: number }? = nil
	local initial_w, initial_h = 0, 0

	local function cancel()
		if not saving:peek() then
			props.on_close()
		end
	end
	ui.on_cleanup(function()
		M.discard(props.frame)
	end)

	local function point(x: number, y: number): { x: number, y: number }
		local w, h = area.width or 0, area.height or 0
		local b = props.bounds or { x = 0, y = 0, w = w, h = h }
		return {
			x = math.clamp(x, math.clamp(b.x, 0, w), math.clamp(b.x + b.w, 0, w)),
			y = math.clamp(y, math.clamp(b.y, 0, h), math.clamp(b.y + b.h, 0, h)),
		}
	end

	local function submit()
		local r = region:peek()
		local w, h = area.width or 0, area.height or 0
		if not r or w <= 0 or h <= 0 or not can_save() then
			return
		end
		saving:set(true)
		local note = string.match(comment:peek(), "^%s*(.-)%s*$") or ""
		-- The crop uses window coordinates. The comment references the full
		-- source image in the lightbox, or the window for a screen capture.
		local b = props.bounds or { x = 0, y = 0, w = w, h = h }
		local selection: Selection = {
			x1 = math.clamp((r.x - b.x) / b.w, 0, 1),
			y1 = math.clamp((r.y - b.y) / b.h, 0, 1),
			x2 = math.clamp((r.x + r.w - b.x) / b.w, 0, 1),
			y2 = math.clamp((r.y + r.h - b.y) / b.h, 0, 1),
		}
		M.crop(props.frame, { x = r.x / w, y = r.y / h, w = r.w / w, h = r.h / h }, function(picture)
			props.on_attach(picture, note, nil, selection)
			props.on_close()
		end, function(err: any)
			props.on_close()
			error_toast(err)
		end)
	end

	return ui.overlay {
		absolute = true,
		left = 0, top = 0, right = 0, bottom = 0,
		label = t("select"),
		ref = area,
		focusable = true,
		focus = { border = 0 },
		on_mount = function(el)
			el:focus()
		end,
		on_key = function(e)
			if e.key == "Escape" then
				cancel()
				return true
			end
			return false
		end,
		on_resize = function(size: Size)
			local w, h = size.w, size.h
			if initial_w > 0 and initial_h > 0 and (w ~= initial_w or h ~= initial_h) then
				cancel()
			end
			initial_w, initial_h = w, h
		end,
		ui.image {
			src = props.frame.src,
			absolute = true, left = 0, top = 0, right = 0, bottom = 0,
			fit = "fill",
			decode = "sync",
			pointer_events = "none",
			aria_hidden = true,
		},
		ui.div {
			id = "visual-region-surface",
			absolute = true, left = 0, top = 0, right = 0, bottom = 0,
			cursor = function(): Cursor
				return if selected:get() then "default" else "crosshair"
			end,
			on_press = function(e)
				if selected:peek() then
					return
				end
				local p = point(e.local_x, e.local_y)
				if math.abs(p.x - e.local_x) > 1 or math.abs(p.y - e.local_y) > 1 then
					return
				end
				start = p
				region:set(rect_between(p, p))
			end,
			on_pointer_move = function(e)
				if start then
					region:set(rect_between(start, point(e.local_x, e.local_y)))
				end
			end,
			on_release = function(e)
				local a = start
				start = nil
				if not a then
					return
				end
				local b = point(e.local_x, e.local_y)
				local r = rect_between(a, b)
				if r.w < 4 and r.h < 4 then
					local lo = point(b.x - 12, b.y - 12)
					local hi = point(b.x + 12, b.y + 12)
					r = rect_between(lo, hi)
				end
				if r.w >= 4 and r.h >= 4 then
					region:set(r)
					selected:set(true)
				else
					region:set(nil)
				end
			end,
			on_wheel = function()
				return true
			end,
		},
		ui.show(function()
			return region:get() ~= nil
		end, ui.div {
			absolute = true,
			pointer_events = "none",
			border = 2,
			border_color = "$accent",
			left = function() return (region:get() or { x = 0 }).x end,
			top = function() return (region:get() or { y = 0 }).y end,
			w = function() return (region:get() or { w = 0 }).w end,
			h = function() return (region:get() or { h = 0 }).h end,
		}),
		ui.show(selected, function()
			local r = region:peek()
			local at_top = r ~= nil and r.y + r.h / 2 > (area.height or 0) / 2
			return Glass.Panel {
				absolute = true,
				self = "center",
				top = if at_top then 16 else nil,
				bottom = if at_top then nil else 16,
				w = function() return math.min(380, math.max(0, (area.width or 0) - 32)) end,
				p = "$space.3",
				gap = "$space.2",
				rounded = "$radius.lg",
				TextArea {
					value = comment,
					name = t("comment"),
					placeholder = locale.s("ds.visual_draft.placeholder"),
					rows = 2, max_rows = 4, w_full = true,
					autofocus = true,
					on_submit = submit,
					on_key = function(e)
						if e.key == "Escape" then
							cancel()
							return true
						end
						return false
					end,
				},
				ui.row {
					justify = "end", items = "center", gap = "$space.2",
					Button { locale.t("common.cancel"), tone = "ghost", size = "sm", on_click = cancel, disabled = saving },
					Button { t("add_comment"), size = "sm", on_click = submit, disabled = function() return not can_save() end },
				},
			}
		end, ui.row(Glass.style({
			absolute = true,
			bottom = 16,
			self = "center",
			items = "center",
			gap = "$space.2",
			px = "$space.3",
			py = "$space.1",
			ui.text { t("hint"), text_size = "$font.size.sm", color = "$text.primary" },
			IconButton { icon = "close", label = locale.t("common.cancel"), on_click = cancel },
		}, "island"))),
	}
end)

local screen = ui.state("visual_selection_open", false)
local screen_frame: Frame? = nil
local screen_attach: Attach? = nil
local opening = false

function M.open_screen(attach: Attach)
	if opening or screen:peek() then
		return
	end
	opening = true
	M.capture(function(frame)
		opening = false
		screen_frame = frame
		screen_attach = attach
		screen:set(true)
	end, function()
		opening = false
	end)
end

function M.sketch_button(on_click: () -> (), open: State<boolean>, disabled: () -> boolean): Node
	return IconButton {
		icon = "pen-new-square",
		label = t("sketchpad"),
		size = "lg",
		tooltip_side = "top",
		on_click = on_click,
		disabled = disabled,
		lit = open,
	}
end

M.Host = ui.component(function(): Node
	-- The frame lives only in this script and in the host's capture slot.
	local function close()
		screen:set(false)
		screen_frame, screen_attach = nil, nil
	end
	local function width()
		return ui.window.size:get().width
	end
	local function height()
		return ui.window.size:get().height
	end
	ui.on_mount(function()
		close()
	end)
	return ui.div {
		theme = { backdrop = "#00000000" },
		ui.modal {
			open = screen,
			on_close = close,
			label = t("select"),
			placement = { x = "start", y = "start", inset = 0 },
			w = width, h = height, max_w = width, max_h = height,
			p = 0, gap = 0, border = 0, rounded = 0,
			bg = "#00000000",
			shadow = "$zeron.dialog.stage",
			build = function()
				local frame, attach = screen_frame, screen_attach
				if not frame or not attach then
					return ui.div {}
				end
				return ui.div {
					w_full = true, h_full = true, relative = true,
					M.Region { frame = frame, on_close = close, on_attach = attach },
				}
			end,
		},
	}
end)

type Point = { x: number, y: number }

local SKETCH_MIN_HEIGHT, SKETCH_DEFAULT_HEIGHT = 96, 168
local SKETCH_EXPORT_WIDTH, SKETCH_EXPORT_HEIGHT = 2048, 1024
local SKETCH_POPUP_SCALE = 0.8

M.Sketchpad = ui.component(function(props: { on_attach: Attach, on_close: () -> (), minimized: State<boolean> }): Node
	local revision = ui.use_state(0)
	local saving = ui.use_state(false)
	local preferred_height = ui.use_state(SKETCH_DEFAULT_HEIGHT)
	local expanded = ui.use_state(false)
	local strokes: { { Point } } = {}
	local function max_height(): number
		return math.clamp(math.floor(ui.window.size:get().height * 0.55), SKETCH_MIN_HEIGHT, SKETCH_EXPORT_HEIGHT)
	end
	local function height(): number
		return math.min(preferred_height:get(), max_height())
	end
	local function resize(to: number)
		preferred_height:set(math.clamp(math.round(to), SKETCH_MIN_HEIGHT, max_height()))
	end
	local function empty(): boolean
		revision:get()
		return #strokes == 0
	end
	local function panel(popup: boolean): Node
		local surface = ui.ref()
		local drag: { y: number, height: number }? = nil
		local stroke: { Point }? = nil
		local function visible(): boolean
			return popup or not props.minimized:get()
		end
		local function toggle_minimized()
			ui.batch(function()
				expanded:set(false)
				props.minimized:set(not props.minimized:peek())
			end)
		end
		local function point(e: PointerEvent): Point
			return {
				x = math.clamp(e.local_x / math.max(1, surface.width or 1), 0, 1),
				y = math.clamp(e.local_y, 0, surface.height or height()),
			}
		end
		local function extend(e: PointerEvent)
			local line = stroke
			if not line or #line >= 2048 then
				return
			end
			local p = point(e)
			local last = line[#line]
			if last.x ~= p.x or last.y ~= p.y then
				table.insert(line, p)
				revision:add(1)
			end
		end
		local function save()
			if empty() or saving:peek() or props.minimized:peek() then
				return
			end
			stroke = nil
			saving:set(true)
			-- Keep the original drawing scale and include any ink below the visible edge.
			local export_width = math.max(1, surface.width or 1)
			local export_height = math.max(1, surface.height or height())
			for _, line in strokes do
				for _, p in line do
					export_height = math.max(export_height, math.ceil(p.y + 2))
				end
			end
			local scale = math.min(1, SKETCH_EXPORT_WIDTH / export_width, SKETCH_EXPORT_HEIGHT / export_height)
			local export_strokes: { { Point } } = {}
			for _, line in strokes do
				local normalized: { Point } = {}
				for _, p in line do
					table.insert(normalized, { x = p.x, y = p.y / export_height })
				end
				table.insert(export_strokes, normalized)
			end
			ui.call("chat.visual_sketch", {
				width = export_width * scale,
				height = export_height * scale,
				strokes = export_strokes,
			})
				:after(function(picture: unknown)
					props.on_attach(picture :: Picture)
					props.on_close()
				end, function(err: any)
					saving:set(false)
					error_toast(err)
				end)
		end
		local contents: ContainerProps = {
			w_full = true,
			h_full = if popup then true else nil,
			mb = if popup then nil else "$space.2",
			p = "$space.2",
			gap = "$space.2",
			if popup then nil else ui.show(visible, ui.row {
				id = "sketchpad-resize",
				w_full = true, h = "$space.2",
				items = "center", justify = "center",
				cursor = "row_resize", focusable = true,
				role = "slider", label = t("resize_sketchpad"), min = 0, max = 100,
				value = function()
					return math.round((height() - SKETCH_MIN_HEIGHT) / math.max(1, max_height() - SKETCH_MIN_HEIGHT) * 100)
				end,
				on_change = function(value: number)
					resize(SKETCH_MIN_HEIGHT + value / 100 * (max_height() - SKETCH_MIN_HEIGHT))
				end,
				on_key = function(e)
					if e.key == "ArrowUp" or e.key == "ArrowDown" then
						resize(height() + (if e.key == "ArrowUp" then 24 else -24))
						return true
					end
					return false
				end,
				on_press = function(e)
					drag = { y = e.y, height = height() }
				end,
				on_pointer_move = function(e)
					local start = drag
					if start then
						resize(start.height + start.y - e.y)
					end
				end,
				on_release = function()
					drag = nil
				end,
				ui.div { w = "$space.8", h = 3, rounded = "$radius.full", bg = "$text.tertiary", pointer_events = "none" },
			}),
			ui.row {
				items = "center",
				gap = "$space.1",
				ui.text { t("sketchpad"), grow = 1, text_size = "$font.size.sm", color = "$text.primary" },
				ui.show(visible, Button {
					t("undo"), tone = "ghost", size = "sm",
					disabled = function() return saving:get() or empty() end,
					on_click = function()
						stroke = nil
						table.remove(strokes)
						revision:add(1)
					end,
				}),
				ui.show(visible, Button {
					t("clear"), tone = "ghost", size = "sm",
					disabled = function() return saving:get() or empty() end,
					on_click = function()
						stroke = nil
						table.clear(strokes)
						revision:add(1)
					end,
				}),
				ui.show(visible, Button { t("attach_sketch"), size = "sm", on_click = save, disabled = function() return saving:get() or empty() end }),
				ui.show(visible, IconButton {
					icon = if popup then "collapse-arrows" else "expand-arrows",
					label = t(if popup then "restore_size" else "expand_sketchpad"),
					on_click = function() expanded:set(not popup) end,
					disabled = saving,
				}),
				IconButton {
					icon = function() return if props.minimized:get() then "alt-arrow-up" else "minus" end,
					label = function() return locale.s(if props.minimized:get() then "ds.visual_draft.show_sketchpad" else "ds.visual_draft.minimize_sketchpad") end,
					on_click = toggle_minimized,
					disabled = saving,
				},
				IconButton { icon = "close", label = locale.t("common.close"), on_click = props.on_close, disabled = saving },
			},
			ui.show(visible, ui.canvas {
				id = "sketchpad-canvas",
				ref = surface,
				w_full = true,
				h = if popup then nil else height,
				grow = if popup then 1 else nil,
				bg = "#ffffff",
				rounded = "$radius.md",
				overflow = "hidden",
				cursor = "crosshair",
				label = t("sketchpad"),
				on_press = function(e)
					if saving:peek() or #strokes >= 128 then
						return
					end
					local line = { point(e) }
					stroke = line
					table.insert(strokes, line)
					revision:add(1)
				end,
				on_pointer_move = extend,
				on_release = function(e)
					extend(e)
					stroke = nil
				end,
				draw = function(c, w)
					revision:get()
					local ink = "#212837"
					for _, line in strokes do
						local first = line[1]
						if #line == 1 then
							c:circle(first.x * w, first.y, 1.5, ink)
						else
							local path = ui.path():move(first.x * w, first.y)
							for i = 2, #line do
								local p = line[i]
								path:line(p.x * w, p.y)
							end
							c:stroke(path, ink, 3, { cap = "round", join = "round" })
						end
					end
				end,
			}),
		}
		return ui.column(if popup then Dialog.panel(contents) else Glass.style(contents, "island"))
	end

	local function popup_width(): number
		return ui.window.size:get().width * SKETCH_POPUP_SCALE
	end
	local function popup_height(): number
		return ui.window.size:get().height * SKETCH_POPUP_SCALE
	end

	return ui.column {
		w_full = true,
		ui.show(function() return not expanded:get() end, function()
			return panel(false)
		end),
		ui.modal {
			open = expanded,
			label = t("sketchpad"),
			placement = { x = "center", y = "center", inset = 0 },
			w = popup_width, max_w = popup_width,
			h = popup_height, max_h = popup_height,
			dismiss_on_backdrop = false,
			on_close = function()
				if not saving:peek() then
					expanded:set(false)
				end
			end,
			p = 0, gap = 0, border = 0,
			rounded = "$zeron.dialog.radius",
			bg = "#00000000",
			shadow = "$zeron.dialog.stage",
			build = function()
				return panel(true)
			end,
		},
	}
end)

return M
