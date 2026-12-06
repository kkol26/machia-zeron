#!/usr/bin/env python3
"""Render Machia's dotted eyes and teeth app mark and the Windows multi-size icon."""

from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parent.parent
ICON_DIR = ROOT / "dist/icon"
WINDOWS_DIR = ROOT / "dist/windows"

SIZE = 1024
GRID = (
    "01000010",
    "00100100",
    "10000001",
    "11000011",
    "11000011",
    "01111110",
)

DOT_SIDE = 86
DOT_GAP = 12

INK_TOP = (37, 37, 43)
INK_BOTTOM = (9, 9, 12)
IVORY_TOP = (252, 252, 249)
IVORY_BOTTOM = (233, 229, 222)


def gradient(size: int, top: tuple[int, int, int], bottom: tuple[int, int, int]) -> Image.Image:
    strip = Image.new("RGBA", (1, size))
    pixels = [
        (*tuple(round(a + (b - a) * y / max(size - 1, 1)) for a, b in zip(top, bottom)), 255)
        for y in range(size)
    ]
    strip.putdata(pixels)
    return strip.resize((size, size))


def rounded_mask(size: int, inset: int = 0) -> Image.Image:
    mask = Image.new("L", (size, size), 0)
    radius = round(size * 0.22)
    ImageDraw.Draw(mask).rounded_rectangle(
        (inset, inset, size - inset - 1, size - inset - 1),
        radius=max(radius - inset, 1),
        fill=255,
    )
    return mask


def background(size: int) -> Image.Image:
    icon = gradient(size, INK_TOP, INK_BOTTOM)
    icon.putalpha(rounded_mask(size))
    draw = ImageDraw.Draw(icon)
    draw.rounded_rectangle(
        (2, 2, size - 3, size - 3),
        radius=round(size * 0.22),
        outline=(96, 94, 104, 110),
        width=max(round(size / 320), 1),
    )
    return icon


def dot_positions(side: int, gap: int, canvas_size: int) -> list[tuple[int, int]]:
    cols = len(GRID[0])
    rows = len(GRID)
    pitch = side + gap
    total_w = cols * side + (cols - 1) * gap
    total_h = rows * side + (rows - 1) * gap
    x0 = (canvas_size - total_w) // 2
    y0 = (canvas_size - total_h) // 2
    return [
        (x0 + col * pitch, y0 + row * pitch)
        for row, pattern in enumerate(GRID)
        for col, on in enumerate(pattern)
        if on == "1"
    ]


def draw_dot(icon: Image.Image, x: int, y: int, side: int, crisp: bool = False) -> None:
    if crisp:
        draw = ImageDraw.Draw(icon)
        box = (x, y, x + side - 1, y + side - 1)
        if side <= 2:
            draw.rectangle(box, fill=(244, 241, 234, 255))
        else:
            draw.rounded_rectangle(box, radius=max(round(side * 0.23), 1), fill=(244, 241, 234, 255))
        return

    radius = max(round(side * 0.23), 1)
    shadow = Image.new("RGBA", icon.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        (x + 3, y + 7, x + side + 2, y + side + 6), radius=radius, fill=(0, 0, 0, 185)
    )
    icon.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(max(side * 0.035, 1))))

    mask = Image.new("L", (side, side), 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        (0, 0, side - 1, side - 1), radius=radius, fill=255
    )
    fill = gradient(side, IVORY_TOP, IVORY_BOTTOM)
    fill.putalpha(mask)
    icon.alpha_composite(fill, (x, y))

    draw = ImageDraw.Draw(icon)
    draw.rounded_rectangle(
        (x + 1, y + 1, x + side - 2, y + side - 2),
        radius=max(radius - 1, 1),
        outline=(255, 254, 250, 225),
        width=max(round(side / 64), 1),
    )


def icon_art() -> Image.Image:
    icon = background(SIZE)
    for x, y in dot_positions(DOT_SIDE, DOT_GAP, SIZE):
        draw_dot(icon, x, y, DOT_SIDE)
    return icon


def scaled_frame(art: Image.Image, size: int) -> Image.Image:
    tile = size - 2 * round(size / 32)
    scaled = art.resize((tile, tile), Image.Resampling.LANCZOS)
    frame = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    frame.alpha_composite(scaled, ((size - tile) // 2, (size - tile) // 2))
    return frame


def small_frame(size: int, cell: int, gap: int) -> Image.Image:
    frame = scaled_frame(background(SIZE), size)
    for x, y in dot_positions(cell, gap, size):
        draw_dot(frame, x, y, cell, crisp=True)
    return frame


def svg_source() -> str:
    rx = round(DOT_SIDE * 0.23)
    dots = [
        f'<rect x="{x + 3}" y="{y + 7}" width="{DOT_SIDE}" height="{DOT_SIDE}" '
        f'rx="{rx}" fill="#050507" opacity=".72"/>'
        f'<rect x="{x}" y="{y}" width="{DOT_SIDE}" height="{DOT_SIDE}" '
        f'rx="{rx}" fill="url(#ivory)" stroke="#fffefa" stroke-opacity=".85" stroke-width="2"/>'
        for x, y in dot_positions(DOT_SIDE, DOT_GAP, SIZE)
    ]
    return (
        '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
        '<defs><linearGradient id="ink" x1="0" y1="0" x2="0" y2="1">'
        f'<stop stop-color="#{INK_TOP[0]:02x}{INK_TOP[1]:02x}{INK_TOP[2]:02x}"/>'
        f'<stop offset="1" stop-color="#{INK_BOTTOM[0]:02x}{INK_BOTTOM[1]:02x}{INK_BOTTOM[2]:02x}"/>'
        '</linearGradient><linearGradient id="ivory" x1="0" y1="0" x2="0" y2="1">'
        f'<stop stop-color="#{IVORY_TOP[0]:02x}{IVORY_TOP[1]:02x}{IVORY_TOP[2]:02x}"/>'
        f'<stop offset="1" stop-color="#{IVORY_BOTTOM[0]:02x}{IVORY_BOTTOM[1]:02x}{IVORY_BOTTOM[2]:02x}"/>'
        '</linearGradient></defs><rect x="1" y="1" width="1022" height="1022" rx="225" fill="url(#ink)" stroke="#605e68" stroke-opacity=".43" stroke-width="2"/>'
        + "".join(dots)
        + "</svg>\n"
    )


def main() -> None:
    ICON_DIR.mkdir(parents=True, exist_ok=True)
    WINDOWS_DIR.mkdir(parents=True, exist_ok=True)

    art = icon_art()
    art.save(ICON_DIR / "machia-mark.png")
    (ICON_DIR / "machia-mark.svg").write_text(svg_source(), encoding="utf-8")

    frames = [
        scaled_frame(art, 16),
        *(small_frame(size, cell, gap) for size, cell, gap in ((24, 1, 1), (32, 2, 1), (48, 4, 1))),
        *(scaled_frame(art, size) for size in (64, 128, 256)),
    ]

    frames[-1].save(
        WINDOWS_DIR / "zeron.ico",
        format="ICO",
        sizes=[frame.size for frame in frames],
        append_images=frames[:-1],
        bitmap_format="png",
    )


if __name__ == "__main__":
    main()
