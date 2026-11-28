#!/bin/sh
# ROM が実際に起動して SCREEN 5 を組み、面データ (坑道・火薬・岩・風呂) と自機を
# 正しく用意したかを openMSX 上で検査する。画面を開かない (renderer none) ので CI でも回せる。
#
# スプライト (OAM) は無敵中の点滅や敵の追跡で揺れるため見ない。代わりにリンクマップから
# 変数のアドレスを引いて RAM を直接読む。
set -e

ROM=${1:-build/sakiyama.rom}
MAP=${MAP:-build/sakiyama.map}
TITLE=${TITLE:-build/title.bin}
MACHINE=${MACHINE:-C-BIOS_MSX2+_JP}
OUT=$(mktemp -t sakiyama-smoke)
# **openMSX は設定のコピーで起動する** (CLAUDE.md)。`renderer none` や `throttle off`
# を本体の settings.xml へ書き戻させないため。openMSX は終了時に設定を保存するので、
# -setting を付けずに自動実行すると、作者が次に遊ぶときの環境が変わってしまう。
SETDIR=$(mktemp -d -t sakiyama-smoke-set)
trap 'rm -f "$OUT"; rm -rf "$SETDIR"' EXIT
cp "$HOME/.openMSX/share/settings.xml" "$SETDIR/s.xml" 2>/dev/null || true
# **写せなくても `-setting` は必ず付ける。** 以前はここで素の `openmsx` へ
# 落ちていたが、それだと本体の settings.xml が書き替わる (写せない状況=本体の
# 設定が無い状況なので、終了時にこの実行の値がそのまま本体へ保存される)。
# 空のファイルを渡せば openMSX は既定値で起動し、保存先も写しのほうになる。
[ -f "$SETDIR/s.xml" ] || : > "$SETDIR/s.xml"
OPENMSX="openmsx -setting $SETDIR/s.xml"

if [ ! -f "$ROM" ] || [ ! -f "$MAP" ] || [ ! -f "$TITLE" ]; then
    echo "smoketest: $ROM / $MAP がありません。先に make を実行してください。" >&2
    exit 1
fi

# リンクマップから C 変数のアドレスを引く (例: _px -> 0xC173)
addr() {
    a=$(awk -v s="_$1" '$2==s {print $1; exit}' "$MAP")
    if [ -z "$a" ]; then
        echo "smoketest: シンボル _$1 がマップに見つかりません" >&2
        exit 1
    fi
    printf '0x%s' "$(echo "$a" | sed 's/^0*//')"
}

A_PX=$(addr px);        A_PY=$(addr py)
A_STARTC=$(addr start_c); A_STARTR=$(addr start_r)
A_NESTC=$(addr nest_c); A_NESTR=$(addr nest_r)
A_BATHON=$(addr bath_on); A_BATHC=$(addr bath_c); A_BATHR=$(addr bath_r)
# **升ごとの真偽値は cflag[] の1バイトにまとめてある** (src/game.h の CF_*)。
# 掘り済み=0x01 / 火薬=0x02 / 梅干し=0x08 / 炭柱=0x10 / 支柱=0x20。
A_COAL=$(addr coal); A_CFLAG=$(addr cflag)
A_COALLEFT=$(addr coal_left)
A_CHUTE=$(addr chute)
A_PCT=$(addr dug_pct)
A_CFGSTAGE=$(addr cfg_start_stage)
A_SPRINGON=$(addr spring_on); A_SPRINGC=$(addr spring_c); A_SPRINGR=$(addr spring_r)
A_WATER=$(addr water)
A_TLHI=$(addr tl_sec_hi); A_TLLO=$(addr tl_sec_lo)
A_CARTON=$(addr cart_on); A_CARTR=$(addr cart_r); A_CARTC0=$(addr cart_c0); A_CARTC1=$(addr cart_c1)
A_GAPVN=$(addr gapv_n); A_GAPVC=$(addr gapv_c); A_GAPVR=$(addr gapv_r)
A_GAPVBI=$(addr gapv_bi)
A_ROCKPROP=$(addr rock_prop); A_ROCKX=$(addr rock_x); A_ROCKY=$(addr rock_y)
A_ROCKSTATE=$(addr rock_state)

# 面1は掘り抜きが数字の「1」(15升) ＋ 敵の湧き出し口1升 = 16升。
# 自機は掘り抜きの上端、湧き出し口は土の中の独立した1ブロック (位置は乱数)。
# 火薬・岩・黒ダイヤ・湧き出し口の位置は乱数なので、位置ではなく性質で検査する。
# 面を1つ起動して、結果を $2 のファイルへ書き出す。
# **面1と面4の2回走らせる。** 樋は第二坑 (面4) からなので、樋の検査は面4で行う。
run_stage() {
    SMOKE_STAGE=$1
    SMOKE_OUT=$2
$OPENMSX -machine "$MACHINE" -carta "$ROM" -romtype ASCII8 \
    -command "set renderer none; set throttle off; \
        after time 6 {debug write memory $A_CFGSTAGE $SMOKE_STAGE; keymatrixdown 8 0x01}; after time 6.2 {keymatrixup 8 0x01}; \
        proc ready {} { \
            if {[debug read {VDP regs} 1] != 98} { after time 0.1 ready; return }; \
            after time 0.5 sample }; \
        after time 6.5 ready; \
        proc sample {} { \
            set f [open $SMOKE_OUT w]; \
            puts \$f \"R0 [debug read {VDP regs} 0]\"; \
            puts \$f \"R1 [debug read {VDP regs} 1]\"; \
            puts \$f \"DIRT [debug read VRAM 0]\"; \
            set sc [debug read memory $A_STARTC]; set sr [debug read memory $A_STARTR]; \
            puts \$f \"TUNNELCELL [debug read VRAM [expr {(\$sr*16+8)*128 + (\$sc*16+8)/2}]]\"; \
            puts \$f \"PX [debug read memory $A_PX]\"; \
            puts \$f \"PY [debug read memory $A_PY]\"; \
            puts \$f \"STARTC [debug read memory $A_STARTC]\"; \
            puts \$f \"STARTR [debug read memory $A_STARTR]\"; \
            set nc [debug read memory $A_NESTC]; set nr [debug read memory $A_NESTR]; \
            set sc [debug read memory $A_STARTC]; set sr [debug read memory $A_STARTR]; \
            puts \$f \"NESTDUG [expr {[debug read memory [expr {$A_CFLAG+\$nr*16+\$nc}]] & 1}]\"; \
            puts \$f \"NESTFAR [expr {(abs(\$nc-\$sc)+abs(\$nr-\$sr)) >= 6}]\"; \
            puts \$f \"NESTOPEN [expr {[expr {[debug read memory [expr {$A_CFLAG+(\$nr-1)*16+\$nc}]] & 1}] || [expr {[debug read memory [expr {$A_CFLAG+(\$nr+1)*16+\$nc}]] & 1}] || [expr {[debug read memory [expr {$A_CFLAG+\$nr*16+\$nc-1}]] & 1}] || [expr {[debug read memory [expr {$A_CFLAG+\$nr*16+\$nc+1}]] & 1}]}]\"; \
            puts \$f \"BATHON [debug read memory $A_BATHON]\"; \
            set p 0; set d 0; set g 0; \
            for {set i 0} {\$i<176} {incr i} { \
                incr p [expr {([debug read memory [expr {$A_CFLAG+\$i}]] >> 1) & 1}]; \
                if {[debug read memory [expr {$A_COAL+\$i}]]} {incr d}; \
                incr g [expr {[debug read memory [expr {$A_CFLAG+\$i}]] & 1}] }; \
            set pl 0; \
            for {set i 0} {\$i<176} {incr i} { if {[expr {[debug read memory [expr {$A_CFLAG+\$i}]] & 0x10}]} {incr pl} }; \
            puts \$f \"PILLARN \$pl\"; \
            set cn 0; set cc -1; set cr -1; \
            for {set i 0} {\$i<176} {incr i} { \
                if {[debug read memory [expr {$A_CHUTE+\$i}]]} { \
                    incr cn; if {\$cc<0} { set cc [expr {\$i%16}]; set cr [expr {\$i/16}] } } }; \
            puts \$f \"CHUTEN \$cn\"; \
            set cok 1; \
            for {set i 0} {\$i<176} {incr i} { \
                set v [debug read memory [expr {$A_CHUTE+\$i}]]; \
                if {!\$v} continue; \
                if {![expr {[debug read memory [expr {$A_CFLAG+\$i}]] & 1}]} { set cok 0 }; \
                set x [expr {\$i%16}]; \
                set nx [expr {\$x + (\$v==1 ? 1 : -1)}]; \
                if {\$nx>=0 && \$nx<16} { \
                    if {![expr {[debug read memory [expr {$A_CFLAG+\$i-\$x+\$nx}]] & 1}]} { set cok 0 } } }; \
            puts \$f \"CHUTEOPEN \$cok\"; \
            set ::cc \$cc; set ::cr \$cr; \
            puts \$f \"POWDERN \$p\"; puts \$f \"COALN \$d\"; puts \$f \"COALLEFT [debug read memory $A_COALLEFT]\"; puts \$f \"DUGN \$g\"; \
            puts \$f \"PCT [debug read memory $A_PCT]\"; \
            puts \$f \"SPRINGON [debug read memory $A_SPRINGON]\"; \
            set sp_c [debug read memory $A_SPRINGC]; set sp_r [debug read memory $A_SPRINGR]; \
            puts \$f \"SPRINGDUG [expr {[debug read memory [expr {$A_CFLAG+\$sp_r*16+\$sp_c}]] & 1}]\"; \
            set wn 0; set pn 0; \
            for {set i 0} {\$i<176} {incr i} { \
                set wv [debug read memory [expr {$A_WATER+\$i}]]; \
                if {\$wv == 3} { incr pn } elseif {\$wv} { incr wn } }; \
            puts \$f \"WATERN \$wn\"; \
            puts \$f \"POOLN \$pn\"; \
            puts \$f \"CARTON [debug read memory $A_CARTON]\"; \
            set rr [debug read memory $A_CARTR]; set r0 [debug read memory $A_CARTC0]; set r1 [debug read memory $A_CARTC1]; \
            puts \$f \"CARTLEN [expr {\$r1 - \$r0 + 1}]\"; \
            set ro 1; \
            for {set k \$r0} {\$k<=\$r1} {incr k} { if {![expr {[debug read memory [expr {$A_CFLAG+\$rr*16+\$k}]] & 1}]} { set ro 0 } }; \
            puts \$f \"CARTOPEN \$ro\"; \
            puts \$f \"TIMEM [debug read memory $A_TLHI]\"; \
            puts \$f \"TIMES [debug read memory $A_TLLO]\"; \
            set gn [debug read memory $A_GAPVN]; \
            puts \$f \"GAPVN \$gn\"; \
            set gok 1; \
            for {set k 0} {\$k<\$gn} {incr k} { \
                set gc [debug read memory [expr {$A_GAPVC+\$k}]]; \
                set gr [debug read memory [expr {$A_GAPVR+\$k}]]; \
                if {![debug read memory [expr {$A_COAL+\$gr*16+\$gc}]]} { set gok 0 }; \
                if {[expr {[debug read memory [expr {$A_CFLAG+(\$gr+1)*16+\$gc}]] & 1}]} { set gok 0 }; \
                if {![debug read memory [expr {$A_COAL+(\$gr+2)*16+\$gc}]]} { set gok 0 } }; \
            puts \$f \"GAPVOK \$gok\"; \
            set pn 0; \
            for {set k 0} {\$k<8} {incr k} { incr pn [debug read memory [expr {$A_ROCKPROP+\$k}]] }; \
            puts \$f \"PROPN \$pn\"; \
            set hn 0; set hok 1; \
            for {set k 0} {\$k<\$gn} {incr k} { \
                set bi [expr {[debug read memory [expr {$A_GAPVBI+\$k*2}]] \
                              + 256*[debug read memory [expr {$A_GAPVBI+\$k*2+1}]]}]; \
                if {[debug read memory [expr {$A_COAL+\$bi}]] != 254} { continue }; \
                incr hn; \
                set hr [expr {\$bi/16}]; set up 0; \
                for {set j 0} {\$j<8} {incr j} { \
                    if {[debug read memory [expr {$A_ROCKSTATE+\$j}]] == 0} { continue }; \
                    if {[expr {[debug read memory [expr {$A_ROCKY+\$j}]]/16}] <= \$hr-2} { set up 1 } }; \
                if {!\$up} { set hok 0 } }; \
            puts \$f \"HARDN \$hn\"; \
            puts \$f \"HARDOK \$hok\"; \
            close \$f; \
            if {\$cc < 0} { exit }; \
            after time 4 wood }; \
        proc wood {} { \
            set f [open $SMOKE_OUT a]; set w 0; \
            for {set y 0} {\$y<16} {incr y} { for {set x 0} {\$x<8} {incr x} { \
                set b [debug read VRAM [expr {(\$::cr*16+\$y)*128 + \$::cc*8 + \$x}]]; \
                if {(\$b>>4)==10} {incr w}; if {(\$b&15)==10} {incr w} } }; \
            puts \$f \"CHUTEWOOD \$w\"; \
            close \$f; exit }; \
        " >/dev/null 2>&1
}

run_stage 1 "$OUT"

fail=0
val() { awk -v k="$1" '$1==k {print $2}' "$OUT"; }
# 下限だけを見る検査 (乱数で値が動くが、0 では困るもの)
check_min() {
    got=$(val "$1")
    if [ -n "$got" ] && [ "$got" -ge "$2" ] 2>/dev/null; then
        echo "  ok   $3 ($1=$got >= $2)"
    else
        echo "  FAIL $3 ($1: expected >= $2, got ${got:-none})"
        fail=1
    fi
}
check() {
    got=$(awk -v k="$1" '$1==k {print $2}' "$OUT")
    if [ "$got" = "$2" ]; then
        echo "  ok   $3 ($1=$got)"
    else
        echo "  FAIL $3 ($1: expected $2, got ${got:-none})"
        fail=1
    fi
}

echo "smoketest: $ROM on $MACHINE"
check R0       6   "SCREEN 5 (GRAPHIC 4) になっている"
check R1       98  "表示ON・垂直帰線割り込みON・16x16スプライト"
check DIRT     102 "盤面が土で塗られている (0x66)"
check TUNNELCELL 17 "自機の出発点が坑道として描かれている (0x11)"
# 掘り抜き「1」(15升) ＋ 湧き出し口(1升) ＝ 16。**樋の升とその落とし先も
# 最初から開いている**ので、そのぶん増える (樋の位置は面の種で変わる)。
check_min DUGN 16  "掘り抜き「1」(15升) ＋ 湧き出し口(1升)"
check_min PCT  9   "開始時の採掘率"
check POWDERN  10  "火薬が10個置かれている"
# 黒ダイヤは coal_n_tbl[0]=4 個 ＋ 炭柱 (PILLAR_MAX 本まで)。岩の真下が既に
# 埋まっていれば炭柱は置かれないので、実際に立った本数で照合する。
PILLARN=$(val PILLARN)
check_min PILLARN 1 "炭柱が岩の真下に置かれている"
check COALN    $((4 + PILLARN)) "黒ダイヤ = 面1の4個 + 炭柱${PILLARN}個"
check COALLEFT $((4 + PILLARN)) "残りの黒ダイヤ数が一致している"
check_min STARTR 0 "自機の出発点の行 (掘り抜き「1」の上端)"
check NESTDUG  1   "敵の湧き出し口が1ブロック開いている"
check NESTFAR  1   "湧き出し口が自機の出発点から6升以上離れている"
check NESTOPEN 1   "湧き出し口が坑道に面している (敵が歩いて出てこられる)"
check PX       $(( $(val STARTC) * 16 )) "自機のX (= 出発点の列 x16)"
check PY       $(( $(val STARTR) * 16 )) "自機のY (= 出発点の行 x16)"
check BATHON   1   "風呂が健在"
check CHUTEN   0   "第一坑 (面1) には樋が無い"
check CARTON   0   "第一坑 (面1) に鉱車は無い"
# **持ち時間は面ごと** (src/tlimit.c の tlimit_tbl)。面1 は 150秒 = 2:30。
# 面4 でも読んで、表どおりに面ごとで変わっていることを確かめる (下)。
check GAPVN    0   "面1 には下ごしらえの鉱脈を仕込まない (教材)"
check PROPN    0   "面1 には支柱も無い"
check TIMEM    2   "面1 の持ち時間が 2:30 から始まる (分)"
check TIMES    30  "面1 の持ち時間が 2:30 から始まる (秒)"

# ここから面4 (第二坑)。樋が出るのはこの幕から。
OUT4=$(mktemp -t sakiyama-smoke4)
trap 'rm -f "$OUT" "$OUT4"' EXIT
run_stage 4 "$OUT4"
OUT=$OUT4
check GAPVN    1   "面4 に下ごしらえの鉱脈が1本ある"
check GAPVOK   1   "その鉱脈が「黒ダイヤ・土・黒ダイヤ」の並びで、隙間が掘られていない"
check PROPN    1   "その鉱脈の引き金の岩が支柱で止めてある"
check TIMEM    2   "面4 の持ち時間が 2:40 (面ごとの表が効いている・分)"
check TIMES    40  "面4 の持ち時間が 2:40 (秒)"
check CHUTEN   2   "面4 で樋が2枚置かれている (第二坑の枚数)"
check CHUTEOPEN 1  "すべての樋の升と、その落とし先が最初から開いている"
# 板の色は**面開始の表示「第 n 坑 m 番方」が消えてから**読む (4秒後)。
# 表示は5行目に出るので、そこに板があると文字に隠れて 0 になる。
check_min CHUTEWOOD 20 "樋の板が坑木の色で描かれている"

# ここから面7 (第三坑)。出水はこの面だけの試験導入。
OUT7=$(mktemp -t sakiyama-smoke7)
trap 'rm -f "$OUT" "$OUT4" "$OUT7"' EXIT
run_stage 7 "$OUT7"
OUT=$OUT7
check SPRINGON 1 "面7 に熱水の湧き出し口が置かれている"
check SPRINGDUG 1 "湧き出し口が坑道の上にある (面の開始から見えている)"
check WATERN   0 "面の開始時はまだ水が湧いていない"
check POOLN    0 "第三坑には溜まり湯を置かない (湧き出す水と混ざらない)"
# **枚数は面ごとの表 (`src/levels.c` の `chute_tbl`)。** 幕ごとに1枚増える
# (面4〜6 は2枚、面7〜9 は3枚、面10〜12 は4枚、面13〜15 は5枚。2026-11-07)。
check CHUTEN   3 "面7 で樋が3枚 (第三坑の枚数。幕ごとに1枚増える)"

# 出水は第三坑ぜんぶ (面7〜9)。幕の終わりの面9 でも湧き出し口があることを見る。
OUT9=$(mktemp -t sakiyama-smoke9)
trap 'rm -f "$OUT" "$OUT4" "$OUT7" "$OUT9"' EXIT
run_stage 9 "$OUT9"
OUT=$OUT9
check SPRINGON 1 "面9 にも熱水の湧き出し口が置かれている (第三坑ぜんぶ)"
check SPRINGDUG 1 "面9 の湧き出し口も坑道の上にある"
check POOLN    0 "面9 に溜まり湯は無い"

# ここから面12 (第四坑)。溜まり湯 (最初から止まっている熱水) はこの幕から。
OUT12=$(mktemp -t sakiyama-smoke12)
trap 'rm -f "$OUT" "$OUT4" "$OUT7" "$OUT9" "$OUT12"' EXIT
run_stage 12 "$OUT12"
OUT=$OUT12
check POOLN    2 "面12 に溜まり湯が2升 置かれている"
check GAPVN    2 "面12 には下ごしらえの鉱脈が2本ある (第四坑から)"
check GAPVOK   1 "2本とも隙間が掘られていない"
check PROPN    2 "2本とも引き金の岩が支柱で止めてある"
check CARTON   1 "面12 に鉱車のレールが置かれている"
check CARTLEN  5 "レールの長さが5升"
check CARTOPEN 1 "レールの升が最初から開いている (鉱車が走れる)"
check SPRINGON 0 "第四坑に湧き出し口は無い (溜まり湯は広がらない)"
check BATHON   1 "水風呂が健在 (溜まり湯で潰されていない)"
check HARDN    0 "第四坑にはまだ硬磐を置かない"

# ここから面13 (第五坑)。**硬磐の黒ダイヤ**はこの幕から。
# つるはしが通らないので、**貫ける岩が無い盤面は面の開始から詰んでいる**。
# 置き場 (src/stagegen.c) は岩を載せられた鉱脈にだけ硬磐を置くので、HARDOK は必ず1。
OUT13=$(mktemp -t sakiyama-smoke13)
trap 'rm -f "$OUT" "$OUT4" "$OUT7" "$OUT9" "$OUT12" "$OUT13"' EXIT
run_stage 13 "$OUT13"
OUT=$OUT13
check GAPVN    2 "面13 にも下ごしらえの鉱脈が2本ある"
check HARDN    2 "2本とも一番下が硬磐になっている (第五坑から)"
check HARDOK   1 "どの硬磐にも、2升以上上に岩がある (貫ける = 開始から詰んでいない)"
check PROPN    2 "引き金の岩は支柱で止めてある"

[ $fail -eq 0 ] && echo "smoketest: PASS" || echo "smoketest: FAIL"
exit $fail
