#!/usr/bin/env python3
"""生成 simple-translate 扩展图标：圆角方块 + A/文 翻译符号。"""
from PIL import Image, ImageDraw, ImageFont
import os

OUT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "icons")
os.makedirs(OUT, exist_ok=True)

BG = (74, 144, 217, 255)      # #4A90D9
FG = (255, 255, 255, 255)


def font(size):
    for path in (
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/SFNS.ttf",
    ):
        if os.path.exists(path):
            try:
                return ImageFont.truetype(path, size)
            except Exception:
                pass
    return ImageFont.load_default()


def cjk_font(size):
    for path in (
        "/System/Library/Fonts/PingFang.ttc",
        "/System/Library/Fonts/STHeiti Light.ttc",
        "/System/Library/Fonts/Hiragino Sans GB.ttc",
    ):
        if os.path.exists(path):
            try:
                return ImageFont.truetype(path, size)
            except Exception:
                pass
    return font(size)


def draw_icon(size):
    scale = 4
    S = size * scale
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)

    # 圆角背景
    radius = int(S * 0.22)
    d.rounded_rectangle([0, 0, S - 1, S - 1], radius=radius, fill=BG)

    # 左上 "A"，右下 "文"，中间一条斜箭头
    f_a = font(int(S * 0.42))
    f_w = cjk_font(int(S * 0.42))

    def center_text(text, f, cx, cy):
        bbox = d.textbbox((0, 0), text, font=f)
        w, h = bbox[2] - bbox[0], bbox[3] - bbox[1]
        d.text((cx - w / 2 - bbox[0], cy - h / 2 - bbox[1]), text, font=f, fill=FG)

    center_text("A", f_a, S * 0.30, S * 0.30)
    center_text("文", f_w, S * 0.70, S * 0.72)

    # 斜箭头 A -> 文
    lw = max(2, int(S * 0.035))
    d.line([(S * 0.42, S * 0.44), (S * 0.58, S * 0.60)], fill=FG, width=lw)
    # 箭头头部
    hx, hy = S * 0.58, S * 0.60
    ah = S * 0.09
    d.polygon([(hx, hy), (hx - ah, hy - ah * 0.15), (hx - ah * 0.15, hy - ah)], fill=FG)

    return img.resize((size, size), Image.LANCZOS)


for s in (16, 48, 128):
    draw_icon(s).save(os.path.join(OUT, f"icon{s}.png"))
    print(f"icons/icon{s}.png done")