-- Zeron's sidebar glyph (icons.zeron.sh "Sidebar", as the shipping app draws
-- it in crates/ui/src/icons.rs): a rounded frame holding a panel that
-- narrows as the sidebar closes. `SidebarIcon { open = state, size = 16 }`.
-- `side` places the inset on any edge. Without `open`, the inset stays narrow
-- to mark a direction in the workspace menus.
-- `ink`: its colour, the secondary text's by default (a title bar's controls
-- give theirs, `$zeron.bar.ink`, solid so their wash never shows through).

export type Side = "left" | "right" | "top" | "bottom"
export type Props = { id: string?, open: State<boolean>?, size: number?, side: Side?, ink: string? }

-- The source's 24-unit box: frame `x=3 y=4 w=18 h=16 rx=4`, stroke 1.75;
-- panel `x=6.5 y=7.5 h=9 rx=.875`, 5.5 wide open, 1.75 closed. The frame's
-- line, and the panel's width closed, are the theme's glyph stroke (heavier
-- in light, so it reads the same weight); the frame's grows inward from the
-- source's outer edge.
return function(props: Props): Node
	local size = props.size or 16
	local s = size / 24
	local stroke = 1.75
	local side = props.side or "left"
	local across = side == "top" or side == "bottom"
	local ink = props.ink or "$text.secondary"
	local function raw(v: number): any
		return ui.raw(v, "the glyph's own geometry, scaled from its 24-unit source")
	end
	local depth = if props.open then ui.tween(props.open, { from = 0, to = (5.5 - 1.75) * s, duration = 200 }) else nil
	local panel: ContainerProps = {
		id = if props.id then props.id .. "-inset" else nil,
		absolute = true,
		left = if across then 7.5 * s elseif side == "left" then 6.5 * s else nil,
		right = if side == "right" then 6.5 * s else nil,
		top = if side ~= "bottom" then 7.5 * s else nil,
		bottom = if side == "bottom" then 7.5 * s else nil,
		w = if across then 9 * s else nil,
		h = if across then nil else 9 * s,
		rounded = raw(0.875 * s),
		bg = ink,
		ui.div {
			w = if across then nil else "$zeron.glyph.stroke",
			h = if across then "$zeron.glyph.stroke" else nil,
			shrink = 0,
		},
		if depth then ui.div { w = if across then nil else depth, h = if across then depth else nil, shrink = 0 } else nil,
	}
	return ui.div {
		w = size,
		h = size,
		shrink = 0,
		relative = true,
		ui.div {
			id = if props.id then props.id .. "-frame" else nil,
			absolute = true,
			left = (3 - stroke / 2) * s,
			top = (4 - stroke / 2) * s,
			w = (18 + stroke) * s,
			h = (16 + stroke) * s,
			rounded = raw((4 + stroke / 2) * s),
			border = "$zeron.glyph.stroke",
			border_color = ink,
		},
		-- The panel: as wide as the frame's line closed (so it weighs the
		-- same in either theme), opening out by the rest of its width.
		if across then ui.column(panel) else ui.row(panel),
	}
end
