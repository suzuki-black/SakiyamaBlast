#!/usr/bin/env python3
"""GitHub の social preview (1280x640) を作る。

絵は作り物ではなく **実際の画面** (docs/media/*.png) をそのまま等倍で置く。
文字は黒に近い帯へ白で載せる。色相ではなく**明度**で差を付ける。
"""
from PIL import Image, ImageDraw, ImageFont

W, H = 1280, 640
BG = (10, 9, 13)
BAND = (18, 16, 20)
INK = (238, 234, 226)
SUB = (176, 168, 156)
GOLD = (226, 184, 92)

JP = "/System/Library/Fonts/Hiragino Sans GB.ttc"
EN = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
ENR = "/System/Library/Fonts/Supplemental/Arial.ttf"

base = "docs/media/"
title = Image.open(base + "title.png").convert("RGB")
stage = Image.open(base + "stage13.png").convert("RGB")

im = Image.new("RGB", (W, H), BG)
d = ImageDraw.Draw(im)

# --- 画面を2枚、等倍で並べる (512x424 x2 + 間 32 = 1056) ---
gap = 32
tw = title.width * 2 + gap
x0 = (W - tw) // 2
y0 = 30
for i, pic in enumerate((title, stage)):
    x = x0 + i * (title.width + gap)
    d.rectangle([x - 3, y0 - 3, x + pic.width + 2, y0 + pic.height + 2], outline=(70, 62, 54), width=3)
    im.paste(pic, (x, y0))

# --- 下の帯 ---
by = y0 + title.height + 30
d.rectangle([0, by, W, H], fill=BAND)

f_en = ImageFont.truetype(EN, 46)
f_jp = ImageFont.truetype(JP, 28, index=0)
f_sub = ImageFont.truetype(ENR, 24)

d.text((x0 - 3, by + 26), "KURODAIYA", font=f_en, fill=INK)
w = d.textlength("KURODAIYA", font=f_en)
d.text((x0 - 3 + w + 16, by + 38), "— Black Diamond", font=ImageFont.truetype(ENR, 34), fill=GOLD)
# 〜(U+301C) はこのフォントに無いので ～(U+FF5E) で描く
d.text((x0 - 3, by + 86), "クロダイヤ ～先山丹野3時～", font=f_jp, fill=SUB)

right = "Dig-and-blast action for the MSX2 and later"
r2 = "A 256 KB ASCII8 MegaROM, written in C for the MSX turbo R"
rw = d.textlength(right, font=f_sub)
rw2 = d.textlength(r2, font=f_sub)
edge = x0 + tw + 3
d.text((edge - rw, by + 38), right, font=f_sub, fill=INK)
d.text((edge - rw2, by + 78), r2, font=f_sub, fill=SUB)

out = "docs/media/social-preview.png"
im.save(out)
print(out, im.size)
