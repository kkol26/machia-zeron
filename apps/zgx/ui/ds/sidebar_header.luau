export type Props = {
	id: string?,
	title: string | Message,
	action: Node?,
}

return function(props: Props): Node
	return ui.row {
		w_full = true,
		h = 32,
		shrink = 0,
		px = "$space.2",
		gap = "$space.2",
		items = "center",
		ui.text {
			props.title,
			id = props.id,
			heading = 2,
			grow = 1,
			min_w = 0,
			text_size = "$font.size.lg",
			line_height = "$font.line.lg",
			weight = "$font.weight.semibold",
			color = "$text.primary",
		},
		props.action,
	}
end
