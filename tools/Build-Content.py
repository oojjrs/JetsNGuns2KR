import math
import re
import sys
import zipfile
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont


def visible_characters(text):
    visible = set()
    block_comment = False
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("/*"):
            block_comment = True
        if block_comment:
            if "*/" in line:
                block_comment = False
            continue
        if not line or line.startswith(("[", "//")):
            continue
        value = line.split(" = ", 1)[-1]
        visible.update(c for c in value if ord(c) >= 32)
    return visible


def glyph_image(font, char, stroke):
    left, top, right, bottom = font.getbbox(char, "L", None, None, None, stroke, "ls")
    tile = Image.new("RGBA", (right - left, bottom - top))
    draw = ImageDraw.Draw(tile)
    draw.text((-left, -top), char, (255, 255, 255, 255), font, "ls", 4, "left", None,
              None, None, stroke, (0, 0, 0, 255))
    return tile, left, top


def extend_font(archive, output, name, symbols, font, stroke):
    descriptor = archive.read("ui/font/" + name + ".fnt").decode("utf-8")
    original = {int(n) for n in re.findall(r"(?m)^char id=(\d+)", descriptor)}
    extra = sorted(symbols - {chr(n) for n in original})
    if not extra:
        raise ValueError("No added glyphs: " + name)
    lines = descriptor.splitlines()
    common = next(line for line in lines if line.startswith("common "))
    metric = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", common)}
    width, height, baseline = metric["scaleW"], metric["scaleH"], metric["base"]
    if metric["pages"] != 1:
        raise ValueError("Unexpected source atlas layout")
    tiles = [(char, *glyph_image(font, char, stroke)) for char in extra]
    tofu = glyph_image(font, "\uffff", stroke)[0]
    cell_w = max(tile.width for _, tile, _, _ in tiles) + 2
    cell_h = max(tile.height for _, tile, _, _ in tiles) + 2
    columns = width // cell_w
    capacity = columns * (height // cell_h)
    added_pages = math.ceil(len(tiles) / capacity)
    bindings = []
    glyphs = []
    for page in range(added_pages):
        filename = f"{name}_ko_{page + 1}.png"
        bindings.append(f'page id={page + 1} file="{filename}"')
        atlas = Image.new("RGBA", (width, height))
        for index, (char, tile, left, top) in enumerate(tiles[page * capacity:(page + 1) * capacity]):
            if tile.getbbox() is None or (tofu.size == tile.size and tofu.tobytes() == tile.tobytes()):
                raise ValueError("Missing glyph U+%04X" % ord(char))
            x = index % columns * cell_w + 1
            y = index // columns * cell_h + 1
            atlas.paste(tile, (x, y))
            advance = round(font.getlength(char))
            glyphs.append(f"char id={ord(char)} x={x} y={y} width={tile.width} height={tile.height} "
                          f"xoffset={left} yoffset={baseline + top} xadvance={advance} page={page + 1} chnl=15")
        atlas.save(output / filename)
    lines[lines.index(common)] = common.replace("pages=1", f"pages={1 + added_pages}")
    count_index = next(i for i, line in enumerate(lines) if line.startswith("chars count="))
    lines[count_index:count_index + 1] = bindings + [f"chars count={len(original) + len(extra)}"]
    last_char = max(i for i, line in enumerate(lines) if line.startswith("char id="))
    lines[last_char + 1:last_char + 1] = glyphs
    (output / (name + ".fnt")).write_bytes(("\r\n".join(lines) + "\r\n").encode("utf-8"))
    print(f"{name}: {len(original)} stock glyphs, {len(extra)} added glyphs on {added_pages} new pages")


def main():
    root = Path(__file__).resolve().parent
    game, typeface = Path(sys.argv[1]), Path(sys.argv[2])
    parts = ["01-weapons.txt", "02-equipment.txt", "03-missions-ui.txt", "04-game-modes.txt"]
    text = "\n".join((root.parent / "translations" / part).read_text("utf-8").rstrip("\r\n") for part in parts) + "\n"
    output = root / "content"
    fonts = output / "ui" / "font"
    fonts.mkdir(0o777, True, True)
    symbols = visible_characters(text)
    font = ImageFont.truetype(str(typeface), 26)
    with zipfile.ZipFile(game / "content.zip") as archive:
        for name, stroke in (("conthrax", 2), ("conthrax_nb", 0)):
            extend_font(archive, fonts, name, symbols, font, stroke)
    (output / "text_ko.txt").write_bytes(text.replace("\n", "\r\n").encode("utf-8"))


if __name__ == "__main__":
    main()
