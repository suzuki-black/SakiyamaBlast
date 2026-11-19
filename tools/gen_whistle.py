#!/usr/bin/env python3
"""炭鉱の汽笛を合成して turbo R の PCM 用の波形にする。

  python3 tools/gen_whistle.py build/taiko.bin build/whistle.bin build/whistle.h
  python3 tools/gen_whistle.py --wav out.wav      # 試聴用 (実機で鳴るとおりの音)

**第1引数に和太鼓の波形を渡すのは、置き場を数えるため。** 汽笛は同じセグメントの
後ろへ足すので、始まりの位置は和太鼓の大きさそのもの。これを決め打ちにすると、
太鼓を作り直した日に黙ってずれる (鳴らす位置が狂い、尻が切れる)。

**サンプルは録音ではなく合成**（素材の権利を持ち込まないため。絵と曲と太鼓と同じ方針。
tools/gen_taiko.py を参照）。

題名が「先山丹野3時」で、**3時は交替の刻**。汽笛は坑夫に時を告げる音なので、
タイトルの頭で鳴らす音としてこれ以上のものは無い。そして技術的にも PCM 向きで、
**汽笛は「少しずつずれた複数の管＋蒸気の息」でできている**ので、PSG でも FM でも
似せられない。turbo R だけが鳴らせる音になる。

turbo R の PCM は 8bit 符号なし（中心 0x80）。本作は走査線4行ごとに1サンプル出す。

**刻みは 3,655Hz。4行ごと＝3,925Hz ではない**（2026-11-19 に openMSX で実測）。
割り込みを張り直す `src/lowlevel.s` は、次の行が 244 以上になると次のフレームの頭へ
回すので、1フレームに出るのは 0,4,…,240 の **61回**。61 × 59.92fps = 3,655Hz。
7458サンプルが 2.00秒で減るのを見て気付いた（設計どおりなら 1.90秒）。
**ここを 3,925 のままにすると、実機では約7%低く（1.2半音下）、長く鳴る。**

**波形は和太鼓と同じセグメントへ後ろに足す。** そうすれば割り込み側は何も変わらない
(読む先のセグメントは `src/lowlevel.s` が決め打ちしている) し、変数も増やさずに済む。
変数の領域は 0xC000-0xC9A0 がちょうど埋まっていて、**1バイトも空いていない**。

**折り返しを避けるため 8倍で作ってから間引く。** 3,925Hz のナイキストは 1,962Hz で、
汽笛の倍音はその上まで伸びている。そのまま 3,925Hz で作ると、上の倍音が低い側へ
折り返して濁る。8倍 (31,400Hz) で合成し、1,700Hz あたりで落としてから 1/8 にする。
"""
import math
import os
import struct
import sys

RATE = 61 * 59.9227      # = 3,655Hz。1フレームに61回の割り込み (上の説明)
OVER = 8                 # 合成はこの倍率で行い、低域を通してから間引く
DUR = 1.90               # 秒。**太鼓と同じ 8KB のセグメントに同居させる**ので、
                         # 上限は 8192 から太鼓のバイト数を引いたぶん。
                         # 実際の太鼓の大きさを見て main() が検査する

# 三管の和音。汽笛は単管より、少しうなる複数管のほうが「遠くの坑」に聞こえる。
# 短三和音 (A3-C4-E4) は汽笛の定番で、もの悲しく響く。
PIPES = (
    (220.0, 1.00, 0.0),      # 基音・振幅・離調(セント)
    (261.6, 0.72, +4.0),
    (329.6, 0.55, -5.0),
)

TONE = 0.80              # 管の強さ
STEAM = 0.42             # 蒸気の息の強さ。**ここが汽笛らしさの決め手**

# 管の倍音。実際の汽笛は奇数倍音が強い (閉管に近い)。
HARM = ((1, 1.00), (2, 0.30), (3, 0.55), (4, 0.14), (5, 0.26), (6, 0.07))

_seed = [1]


def noise_reset():
    _seed[0] = 1


def noise():
    """蒸気の息。線形帰還の擬似乱数を -1..1 で返す (gen_taiko.py と同じ作り)。"""
    _seed[0] = (_seed[0] * 1103515245 + 12345) & 0x7FFFFFFF
    return (_seed[0] >> 15) / 32768.0 - 1.0


def envelope(t):
    """汽笛の包絡。

    **蒸気は一気には立たない。** 弁を開けてから圧が乗るまでに少し間があり、
    切ったあとも尾を引く。立ち上がり 0.28秒、終わりの 0.5秒で落ちる。
    """
    rise, fall = 0.28, 0.50
    if t < rise:
        x = t / rise
        return x * x * (3.0 - 2.0 * x)          # なめらかに立ち上げる
    if t > DUR - fall:
        x = (DUR - t) / fall
        return max(0.0, x) ** 1.4
    return 1.0


def pitch_bend(t):
    """圧の立ち上がりで少し上がり、切るときに下がる。これが無いと機械の音になる。"""
    if t < 0.28:
        return 0.955 + 0.045 * (t / 0.28)
    if t > DUR - 0.50:
        return 1.0 - 0.035 * ((t - (DUR - 0.50)) / 0.50)
    return 1.0


def synth():
    n = int(DUR * RATE * OVER)
    sr = RATE * OVER
    out = [0.0] * n
    noise_reset()
    # 蒸気の息。白色を2段のローパスに通して「シュー」にする。
    hp = [0.0, 0.0]
    for i in range(n):
        t = i / sr
        env = envelope(t)
        bend = pitch_bend(t)
        # --- 管 ---
        v = 0.0
        for f0, amp, cents in PIPES:
            f = f0 * bend * (2.0 ** (cents / 1200.0))
            # ごく浅いビブラート。管ごとに速さを変えるとうなりが生きる。
            f *= 1.0 + 0.0035 * math.sin(2.0 * math.pi * (4.3 + f0 / 300.0) * t)
            for k, ka in HARM:
                v += amp * ka * math.sin(2.0 * math.pi * f * k * t)
        v /= 6.0
        # --- 蒸気 ---
        w = noise()
        hp[0] += (w - hp[0]) * 0.35
        hp[1] += (hp[0] - hp[1]) * 0.35
        steam = hp[1]
        # 弁を開けた瞬間だけ息が強い (チャフ)
        chuff = 1.0 + 2.2 * math.exp(-t / 0.10)
        out[i] = (v * TONE + steam * STEAM * chuff) * env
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
    """試聴用。**ゼロ次ホールドで伸ばす。** D/A は次の値が来るまで前の値を保つので、
    これが実機で聞こえるとおりの音になる (なめらかに補間すると実機より良い音に
    なってしまい、判断を誤る)。

    **書き出す標本化周波数は RATE の整数倍にする。** 44,100Hz に決め打ちして
    端数を丸めると、そのぶん速さと高さがずれる (3,655Hz なら 12.07 個を12個に
    丸めるので 0.6% 高くなる)。倍率を固定して周波数のほうを合わせれば、
    伸ばし方は整数のまま、速さと高さが実機と一致する。
    """
    rate = int(round(RATE * WAV_REP))
    pcm = b"".join(struct.pack("<h", (b - 128) * 256)
                   for b in data for _ in range(WAV_REP))
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", 36 + len(pcm)) + b"WAVEfmt ")
        f.write(struct.pack("<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16))
        f.write(b"data" + struct.pack("<I", len(pcm)) + pcm)


SEG = 8192               # ROM の1セグメント。太鼓と汽笛はここに同居する


def main():
    data = to_u8(decimate(synth()))

    if sys.argv[1] == "--wav":
        wav(sys.argv[2], data)
        print("%s: %.2f秒 / %d サンプル (%.0fHz)" % (sys.argv[2], len(data) / RATE,
                                                     len(data), RATE))
        return 0

    taiko_bin, out_bin, out_h = sys.argv[1], sys.argv[2], sys.argv[3]
    off = os.path.getsize(taiko_bin)     # 汽笛はこの後ろから始まる
    room = SEG - off
    if len(data) > room:
        print("汽笛が %d バイトあり、和太鼓 (%d バイト) と同じ %d バイトの"
              "セグメントに入りません (%d まで)。DUR を縮めること"
              % (len(data), off, SEG, room), file=sys.stderr)
        return 1
    open(out_bin, "wb").write(data)
    with open(out_h, "w") as f:
        f.write("/* tools/gen_whistle.py が作る。手で書き換えない。 */\n")
        f.write("#ifndef WHISTLE_H\n#define WHISTLE_H\n")
        f.write("/* 和太鼓と同じセグメントの、太鼓のすぐ後ろ。 */\n")
        f.write("#define WHISTLE_OFF %d\n" % off)
        f.write("#define WHISTLE_LEN %d\n" % len(data))
        f.write("#endif\n")
    print("%s: %d バイト (%.2f秒) / 置き場 %d-%d / セグメントの残り %d バイト"
          % (out_bin, len(data), len(data) / RATE, off, off + len(data) - 1,
             room - len(data)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
