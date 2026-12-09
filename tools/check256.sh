#!/bin/sh
# **RAM 256KB の turbo R で確かめる。** 作者の実機 (`My_FS-A1ST_512K`) は 512KB へ
# 増設してあるので、それだけで確かめると「増設していない機械では動かない」ことに
# 気づけない。R800 の DRAM モードでは RAM の最後の 64KB に本体の ROM が写されるため、
# 使える区画の数が 256KB と 512KB で違う。
#
#   sh tools/check256.sh [rom]        # 面の組み立ての検査を 256KB で通す
#   FPS=1 sh tools/check256.sh        # 代わりに fps を測る (R800 で回っているかの確認)
#
# **機械定義は作者の `~/.openMSX/share/machines` へ足さない。** 一時の置き場に
# 512K の定義を写して大きさだけ替え、`OPENMSX_USER_DATA` でそちらを見せる。
# openMSX が作る `~/.openMSX/persistent/<機械の名前>/` は、**自分が作った1つだけ**
# 終わりに消す (ほかの機械のフォルダには触らない)。
set -e
ROM=${1:-build/sakiyama.rom}
SRC=$HOME/.openMSX/share/machines/My_FS-A1ST_512K.xml
NAME=SKB_FS-A1ST_256K

if [ ! -f "$SRC" ]; then
    echo "check256: $SRC がありません (実機 BIOS の機械定義が要ります)" >&2
    exit 1
fi

UD=$(mktemp -d -t sakiyama-256)
trap 'rm -rf "$UD"; rm -rf "$HOME/.openMSX/persistent/$NAME"' EXIT
mkdir -p "$UD/machines"
sed 's|<size>512</size>|<size>256</size>|' "$SRC" > "$UD/machines/$NAME.xml"
ln -s "$HOME/.openMSX/share/systemroms" "$UD/systemroms"

# 本当に 256KB になったか (写し間違い・定義の変更に気づくため)。
grep -q "<size>256</size>" "$UD/machines/$NAME.xml" || {
    echo "check256: 機械定義を 256KB に出来ませんでした" >&2
    exit 1
}

export OPENMSX_USER_DATA="$UD"
if [ -n "$FPS" ]; then
    MACHINES="$NAME" sh tools/fps.sh "$ROM"
else
    MACHINE="$NAME" sh tools/smoketest.sh "$ROM"
fi
