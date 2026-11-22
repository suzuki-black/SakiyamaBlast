#!/usr/bin/env python3
"""坑夫の掛け声を合成して turbo R の PCM 用の波形にする。

  python3 tools/gen_koe.py build/koe.bin build/koe.h
  python3 tools/gen_koe.py --wav out.wav      # 試聴用 (実機で鳴るとおりの音)

**サンプルは録音ではなく合成**（素材の権利を持ち込まないため。絵と曲と太鼓と汽笛と
同じ方針。tools/gen_taiko.py と tools/gen_whistle.py を参照）。

5連鎖で鳴らす。**turbo R を持っている人だけへの報酬**で、Z80 機では何も起きない
（PSG 側の連鎖の音階は両機で鳴るので、無くても連鎖は読める）。

## なぜ母音だけなのか

刻みは汽笛と同じ **3,655Hz**（`tools/gen_whistle.py` の説明。4行ごと＝3,925Hz では
ない）。ナイキストは **1,827Hz** しかないので、乗るのは母音の第1・第2フォルマントまで。

| | F1 | F2 | 乗るか |
|---|---|---|---|
| /a/ | 約 750Hz | 約 1150Hz | ○ |
| /o/ | 約 500Hz | 約 800Hz | ○ |
| /i/ | 約 300Hz | 約 2300Hz | **×**（F2 が折り返す） |
| /s/ /h/ の摩擦 | — | 4k〜8kHz | **×** |

だから「ヨイサ」のような語は**言葉として出せない**。出せるのは /o/ と /a/ の
2音節で、**言葉ではなく「人が叫んだ」という手触り**を狙う。語を聞き取らせようと
すると、この刻みでは必ず嘘になる。

## 作り
声帯のパルス列を2つの共振器（F1・F2）に通す、ふつうのフォルマント合成。
**叫び声なので、息を混ぜて、潰す。** 平らなパルス列だけだと機械の母音になる。
折り返し避けに汽笛と同じ 8倍で作ってから間引く。
"""
import math
import struct
import sys

RATE = 61 * 59.9227      # = 3,655Hz。1フレームに61回の割り込み (gen_whistle.py)
OVER = 8                 # 合成はこの倍率で行い、低域を通してから間引く

# 音節の表。(始まり, 長さ, F0始, F0終, F1始, F1終, F2始, F2終, 立ち上がり)
#   1音節目 /o/ … 息を吸って出す「ホ」。少し上がる
#   2音節目 /a/ … 力を入れる「ア」。高く入って落ちる。こちらが掛け声の芯
SYL = (
    (0.000, 0.135, 126.0, 152.0, 480.0, 560.0,  780.0,  900.0, 0.022),
    (0.160, 0.185, 166.0, 104.0, 700.0, 770.0, 1160.0, 1060.0, 0.010),
)
DUR = 0.360              # 秒。seg24 を1枚まるごと使えるので上限は遠い (8192B = 2.24秒)

BW1, BW2 = 90.0, 130.0   # 共振の幅。狭すぎると鐘になり、広すぎると母音に聞こえない
BREATH = 0.30            # 息の強さ。叫び声は息が混じる
DRIVE = 1.9              # 潰し (tanh)。声を張った感じはここで出る

_seed = [1]


def noise_reset():
    _seed[0] = 1


def noise():
    """息。線形帰還の擬似乱数を -1..1 で返す (gen_taiko.py と同じ作り)。"""
    _seed[0] = (_seed[0] * 1103515245 + 12345) & 0x7FFFFFFF
    return (_seed[0] >> 15) / 32768.0 - 1.0


def lerp(a, b, x):
    return a + (b - a) * x


def syl_at(t):
    """その時刻に鳴っている音節の (F0, F1, F2, 音量) を返す。

    **音節の間は無音にする。** 繋げてしまうと1つの長い母音になり、
    掛け声ではなく唸りに聞こえる。
    """
    for (t0, dur, f0a, f0b, f1a, f1b, f2a, f2b, rise) in SYL:
        if not (t0 <= t < t0 + dur):
            continue
        x = (t - t0) / dur
        # 包絡。立ち上がりは短く、終わりは落とす。叫びは尻を引かない。
        if t - t0 < rise:
            env = (t - t0) / rise
            env = env * env * (3.0 - 2.0 * env)
        else:
            y = (t - t0 - rise) / (dur - rise)
            env = (1.0 - y) ** 0.7
        return (lerp(f0a, f0b, x), lerp(f1a, f1b, x),
                lerp(f2a, f2b, x), env)
    return (0.0, 0.0, 0.0, 0.0)


def synth():
    """声帯のパルス列 → 共振器2段。"""
    n = int(DUR * RATE * OVER)
    sr = RATE * OVER
    out = [0.0] * n
    noise_reset()
    phase = 0.0                      # 声帯の位相 (1周で1パルス)
    r1 = [0.0, 0.0]
    r2 = [0.0, 0.0]
    g1 = math.exp(-math.pi * BW1 / sr)
    g2 = math.exp(-math.pi * BW2 / sr)
    for i in range(n):
        t = i / sr
        f0, f1, f2, env = syl_at(t)
        if env <= 0.0:
            # 無音の間も共振器は鳴らしきらせる (ぷつっと切れないように)
            src = 0.0
        else:
            phase += f0 / sr
            if phase >= 1.0:
                phase -= 1.0
                src = 1.0            # 声帯が閉じる瞬間のパルス
            else:
                src = 0.0
            # **息を足す。** パルスだけだと声に聞こえない
            src += noise() * BREATH * 0.25
            src *= env
        # 共振器 (2極)。F1 と F2 を並列に通して足す
        c1 = 2.0 * g1 * math.cos(2.0 * math.pi * (f1 if f1 else 500.0) / sr)
        c2 = 2.0 * g2 * math.cos(2.0 * math.pi * (f2 if f2 else 900.0) / sr)
        y1 = src + c1 * r1[0] - g1 * g1 * r1[1]
        r1[1] = r1[0]
        r1[0] = y1
        y2 = src + c2 * r2[0] - g2 * g2 * r2[1]
        r2[1] = r2[0]
        r2[0] = y2
        v = y1 * (1.0 - g1) + y2 * (1.0 - g2) * 0.62
        out[i] = math.tanh(v * DRIVE)
    return out


def decimate(x):
    """1,700Hz あたりで落としてから 1/8 にする。折り返しを避けるため。"""
    y = [0.0, 0.0, 0.0]
    a = 1.0 - math.exp(-2.0 * math.pi * 1700.0 / (RATE * OVER))
    out = []
    for i, v in enumerate(x):
        y[0] += (v - y[0]) * a
        y[1] += (y[0] - y[1]) * a
        y[2] += (y[1] - y[2]) * a
        if i % OVER == 0:
            out.append(y[2])
    return out


def to_u8(x):
    """-1..1 を 8bit 符号なし (中心 0x80) へ。**頭を潰さないよう正規化する。**"""
    peak = max(abs(v) for v in x) or 1.0
    g = 0.97 / peak
    return bytes(max(0, min(255, int(round(128.0 + 127.0 * v * g)))) for v in x)


WAV_REP = 12             # 試聴用に1サンプルを何個へ伸ばすか


def wav(path, data):
    """試聴用。**ゼロ次ホールドで伸ばす。** 理由と標本化周波数の決め方は
    tools/gen_whistle.py の同名の関数にある (実機と速さ・高さを合わせるため)。"""
    rate = int(round(RATE * WAV_REP))
    pcm = b"".join(struct.pack("<h", (b - 128) * 256)
                   for b in data for _ in range(WAV_REP))
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", 36 + len(pcm)) + b"WAVEfmt ")
        f.write(struct.pack("<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16))
        f.write(b"data" + struct.pack("<I", len(pcm)) + pcm)


SEG = 8192               # ROM の1セグメント。掛け声はここを1枚まるごと使う


def main():
    data = to_u8(decimate(synth()))

    if sys.argv[1] == "--wav":
        wav(sys.argv[2], data)
        print("%s: %.2f秒 / %d サンプル (%.0fHz)"
              % (sys.argv[2], len(data) / RATE, len(data), RATE))
        return 0

    out_bin, out_h = sys.argv[1], sys.argv[2]
    if len(data) > SEG:
        print("掛け声が %d バイトあり、1セグメント (%d バイト) に入りません。"
              "DUR を縮めること" % (len(data), SEG), file=sys.stderr)
        return 1
    open(out_bin, "wb").write(data)
    with open(out_h, "w") as f:
        f.write("/* tools/gen_koe.py が作る。手で書き換えない。 */\n")
        f.write("#ifndef KOE_H\n#define KOE_H\n")
        f.write("/* 掛け声は専用のセグメントの先頭から。 */\n")
        f.write("#define KOE_LEN %d\n" % len(data))
        f.write("#endif\n")
    print("%s: %d バイト (%.2f秒) / セグメントの残り %d バイト"
          % (out_bin, len(data), len(data) / RATE, SEG - len(data)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
