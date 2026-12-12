# クロダイヤの TurboRShowcase のアダプタ (~/work/TurboRShowcase。README と docs/指示書.md)。
# bin/trshow がこのファイルの `trs_game` の行を読んで openMSX を起動する
# (Tcl の中でも同じ値が ::GAME に入る)。
#
# **openMSX の起動は trshow だけが行う。** 起動のたびに作者の settings.xml を
# 作業の場所へ写し、`-setting <写し>` で起動するので、作者の設定は汚れない
# (`~/.claude/CLAUDE.md` の openMSX の節が要求している形)。
# アダプタと台本から openMSX を起動しない。

trs_game name     Kurodaiya
trs_game machine  My_FS-A1ST_512K
trs_game rom      build/sakiyama.rom
trs_game romtype  ASCII8
trs_game build    make

# 番地の表。
#   map: … 大域の記号 (`::SYM(名前)`)
#   ovl:x: … **static の変数** (`::OSYM(x.名前)`)。.map には出ないので、
#            syms.py が「Files Linked の順に各モジュールの _DATA を足す」やり方で引く。
#            クロダイヤは1回のリンクなので、名前は何でもよく `x` にしてある。
#            **検算済み**: 大域と static の両方がこの表に出るので、両方に出る
#            109個の記号で `::SYM` と `::OSYM` を突き合わせ、全部一致した
#            (2026-12-12)。`state` のような main.c の static もこれで読める。
trs_game syms     map:build/sakiyama.map ovl:x:build/sakiyama.map

# 毎フレームの判断をする所。
#   **`snd_set_tempo` は `main.c` の大ループの先頭から1フレームに1回だけ呼ばれ、
#   他のどこからも呼ばれない** (`src/main.c` の `for (;;)` の中、`wait_vsync()` と
#   `frame_n++` の直後)。タイトルでもエンディングでも通るので、場面を選ばず
#   毎フレーム1回の足場になる。**RAM 実行の領域に居る**ので、窓の切り替えに
#   影響されない (`haze_tick` は 0xA000 の窓に居るので、そちらは選ばない)。
#   ゲームが入力を読む (`player_update` / `player_pick`) のはこの後なので、
#   ここで決めたキーはそのフレームに間に合う。
trs_game frame    snd_set_tempo
