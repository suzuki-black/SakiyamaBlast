# クロダイヤの場面と失敗の条件 (TurboRShowcase のアダプタ)。
#
# `on_read` は**毎フレーム**呼ばれるので、ここでは小さい値しか読まない。
# 盤面 (176升 × 4本) は判断するときだけ読む (`read_board`。升の境目で1回 =
# だいたい16フレームに1回)。毎フレーム 700バイト読むと探索が遅くなる。

# ---- 定数 (src/game.h と揃えること) ----
set ::COLS  16
set ::ROWS  11
set ::NCELL 176
set ::CF_DUG    0x01
set ::CF_POWDER 0x02
set ::CF_UME    0x08
set ::CF_PROP   0x20
set ::LINK_RIGHT 0x40
set ::LINK_DOWN  0x80
set ::COAL_CRACKED 255
set ::COAL_HARD    254
set ::CHUTE_R 1
set ::CHUTE_L 2
set ::TEMP_MAX   240
set ::TEMP_TICK  15
set ::CHARGE_MAX 3
set ::PICK_FRAMES 18
set ::HEAT_PER_SWING 4
set ::WATER_HEAT 1
set ::ROCK_NONE 0
set ::ROCK_WAIT 1
set ::ROCK_JIG  2
set ::ROCK_FALL 3
set ::ROCK_SPLIT 4
set ::ROCK_MAX  8
set ::ENEMY_MAX 6
set ::DIR_NONE 0
set ::DIR_UP 1
set ::DIR_DOWN 2
set ::DIR_LEFT 3
set ::DIR_RIGHT 4
set ::BOMB_RANGE 5
set ::MAX_STAGE 15
# ゲームの状態 (src/main.c の ST_*)
set ::ST_TITLE 0
set ::ST_START 1
set ::ST_PLAY  2
set ::ST_CLEAR 3
set ::ST_CONFIG 4
set ::ST_ENDING 5
set ::ST_MISS  6
set ::ST_OVER  7
set ::ST_STUCK 8
set ::ST_ENDPIC 9

# ---- 毎フレームの読み出し ----
set ::state 255 ; set ::px 0 ; set ::py 0 ; set ::lives 0 ; set ::dead 0
set ::dead_cause 0 ; set ::invuln 0 ; set ::temp 0 ; set ::swing_pow 0
set ::stage 0 ; set ::coal_left 0 ; set ::combo 0 ; set ::combo_t 0
set ::was_lives 0 ; set ::was_dead 0 ; set ::was_stage 0
set ::loop_n 0 ; set ::frame_n 0 ; set ::stock 0 ; set ::bomb_state 0

proc on_read {} {
    set ::was_lives $::lives
    set ::was_dead  $::dead
    set ::state [rd8 [osym x state]]
    # px py lives dead dead_cause invuln temp … swing_pow (0xC3CB から14バイト)
    binary scan [rdblk [sym px] 14] cu* v
    set ::px [lindex $v 0] ; set ::py [lindex $v 1]
    set ::lives [lindex $v 2] ; set ::dead [lindex $v 3]
    set ::dead_cause [lindex $v 4] ; set ::invuln [lindex $v 5]
    set ::temp [lindex $v 6]
    set ::swing_pow [lindex $v [expr {[sym swing_pow] - [sym px]}]]
    # coal_left combo hitstop combo_t (0xC2E0 から4バイト)
    binary scan [rdblk [sym coal_left] 4] cu* w
    set ::coal_left [lindex $w 0] ; set ::combo [lindex $w 1]
    set ::combo_t [lindex $w 3]
    set ::stage [rd8 [sym stage]]
    set ::loop_n [rd8 [sym loop_n]]
    set ::frame_n [rd16 [sym frame_n]]
    binary scan [rdblk [sym stock] 2] cu* s
    set ::stock [lindex $s 0] ; set ::bomb_state [lindex $s 1]
    chain_watch
}

# ---- 連鎖の長さを見張る ----
#
# **最後の1升ぶんは数字で見えない。** `main.c` はクリアと同じフレームに
# `combo = 0` を書くので (「戻るときに連鎖の熱が乗らないように」)、
# **残り1升から0になった連鎖の深さは読めない。** そこで1フレーム前の深さと
# 窓の残りを控えておき、窓が開いているうちに採れたぶんを足す。
# 面1はこれで「連鎖5」ではなく**6**（盤面の黒ダイヤ全部）だと分かった。
#
# **`on_read` に置くのは、ここが毎フレーム・どのモードでも走るから。**
# `on_frame`(play.tcl) は search の自動運転中しか呼ばれないので、
# 録画と監査では数えられない。
set ::best_combo 0 ; set ::combo_stage -1
set ::prev_combo 0 ; set ::prev_ct 0 ; set ::last_left 0

proc chain_watch {} {
    if {$::coal_left == 0 && $::last_left > 0 && $::prev_ct > 0} {
        set n [expr {$::prev_combo + $::last_left}]
        if {$n > $::best_combo} {
            set ::best_combo $n
            trs_log "連鎖 $n 面$::stage (最後の$::last_left升。直前は深さ$::prev_combo 窓$::prev_ct)"
        }
    }
    if {$::stage != $::combo_stage} {
        set ::combo_stage $::stage ; set ::best_combo 0
        set ::prev_combo 0 ; set ::prev_ct 0
    }
    if {$::combo > $::best_combo} {
        set ::best_combo $::combo
        trs_log "連鎖 $::combo 面$::stage 残り黒ダイヤ$::coal_left"
    }
    if {$::coal_left > 0} { set ::prev_combo $::combo ; set ::prev_ct $::combo_t }
    set ::last_left $::coal_left
}

# ---- 盤面と役者 (判断するときだけ) ----
# **升ごとの配列は1本ずつ読む。** 並びが隣り合っていることに頼らない
# (変数を1つ足した日に黙ってずれる)。
set ::cflag {} ; set ::coal {} ; set ::chute {} ; set ::water {}
set ::rock {} ; set ::ene {}
set ::bath_c 0 ; set ::bath_r 0 ; set ::bath_on 0
set ::cart_on 0 ; set ::cart_r 0 ; set ::cart_x 0
set ::gapv_n 0 ; set ::gapv {} ; set ::gas {}

proc read_board {} {
    binary scan [rdblk [sym cflag] $::NCELL] cu* ::cflag
    binary scan [rdblk [sym coal]  $::NCELL] cu* ::coal
    binary scan [rdblk [sym chute] $::NCELL] cu* ::chute
    binary scan [rdblk [sym water] $::NCELL] cu* ::water
    # 岩。**配列ごとに読む** (並びが隣り合っていることに頼らない)。
    #   {状態 升c 升r 支柱 ドットx ドットy}
    #   升の c は**中心で決める** (`rcx()` = (x+8)>>4。岩は横にドット単位で動く)
    binary scan [rdblk [sym rock_state] $::ROCK_MAX] cu* rs
    binary scan [rdblk [sym rock_x]     $::ROCK_MAX] cu* rx
    binary scan [rdblk [sym rock_y]     $::ROCK_MAX] cu* ry
    binary scan [rdblk [sym rock_prop]  $::ROCK_MAX] cu* rp
    set ::rock {}
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        set x [lindex $rx $i] ; set y [lindex $ry $i]
        lappend ::rock [list [lindex $rs $i] [expr {($x + 8) >> 4}] [expr {$y >> 4}] \
                             [lindex $rp $i] $x $y]
    }
    # 敵。{状態 ドットx ドットy 向き 透明 種 点滅中 よろけ よろけ残り}
    binary scan [rdblk [sym en_state]  $::ENEMY_MAX] cu* es
    binary scan [rdblk [sym en_x]      $::ENEMY_MAX] cu* ex
    binary scan [rdblk [sym en_y]      $::ENEMY_MAX] cu* ey
    binary scan [rdblk [sym en_dir]    $::ENEMY_MAX] cu* ed
    binary scan [rdblk [sym en_ghost]  $::ENEMY_MAX] cu* eg
    binary scan [rdblk [sym en_kind]   $::ENEMY_MAX] cu* ek
    binary scan [rdblk [sym en_warm]   $::ENEMY_MAX] cu* ew
    binary scan [rdblk [sym en_stun]   $::ENEMY_MAX] cu* eu
    binary scan [rdblk [sym en_stun_t] [expr {$::ENEMY_MAX * 2}]] su* et
    set ::ene {}
    for {set i 0} {$i < $::ENEMY_MAX} {incr i} {
        lappend ::ene [list [lindex $es $i] [lindex $ex $i] [lindex $ey $i] \
                            [lindex $ed $i] [lindex $eg $i] [lindex $ek $i] \
                            [lindex $ew $i] [lindex $eu $i] [lindex $et $i]]
    }
    # 風呂・鉱車・仕込んだ鉱脈・ガス
    set ::bath_c [rd8 [sym bath_c]]
    set ::bath_r [rd8 [sym bath_r]]
    set ::bath_on [rd8 [sym bath_on]]
    set ::cart_on [rd8 [osym x cart_on]]
    set ::cart_r  [rd8 [osym x cart_r]]
    set ::cart_x  [rd8 [osym x cart_x]]
    set ::gapv_n [rd8 [sym gapv_n]]
    set ::gapv {}
    if {$::gapv_n > 0 && $::gapv_n <= 2} {
        binary scan [rdblk [sym gapv_c] 2] cu* gc
        binary scan [rdblk [sym gapv_r] 2] cu* gr
        binary scan [rdblk [sym gapv_bi] 4] su* gb
        for {set i 0} {$i < $::gapv_n} {incr i} {
            lappend ::gapv [list [lindex $gc $i] [lindex $gr $i] [lindex $gb $i]]
        }
    }
    # ガスは裏面だけ (gas_n は static)
    set ::gas {}
    set n [rd8 [osym x gas_n]]
    if {$n > 0 && $n <= 4} {
        binary scan [rdblk [osym x gas_c] 4] cu* gc
        binary scan [rdblk [osym x gas_r] 4] cu* gr
        for {set i 0} {$i < $n} {incr i} {
            lappend ::gas [list [lindex $gc $i] [lindex $gr $i]]
        }
    }
}

# ---- 場面 ----
proc scene_now {} {
    switch -- $::state \
        $::ST_TITLE  { return "title" } \
        $::ST_START  { return "start$::stage" } \
        $::ST_PLAY   { return "s$::stage" } \
        $::ST_CLEAR  { return "clear$::stage" } \
        $::ST_CONFIG { return "config" } \
        $::ST_ENDING { return "ending" } \
        $::ST_MISS   { return "miss" } \
        $::ST_OVER   { return "over" } \
        $::ST_STUCK  { return "stuck" } \
        $::ST_ENDPIC { return "endpic" }
    return "boot"
}

proc scene_name {sc} {
    switch -glob -- $sc {
        boot    { return "MSX の起動" }
        title   { return "タイトル" }
        config  { return "コンフィグ" }
        ending  { return "エンドロール" }
        endpic  { return "エンディングの一枚絵" }
        miss    { return "ミス" }
        over    { return "ゲームオーバー" }
        stuck   { return "詰み (DEAD END)" }
        start*  { return "第[act_of $::stage]坑 面[string range $sc 5 end] 開始" }
        clear*  { return "面[string range $sc 5 end] クリア" }
        s*      { return "第[act_of $::stage]坑 面[string range $sc 1 end]" }
    }
    return $sc
}

# 幕 (坑)。面1〜3 が第一坑、以降3面ずつ。
proc act_of {st} { return [expr {($st + 2) / 3}] }

# ---- 失敗: 巻き戻してやり直す条件 ----
# **詰み (ST_STUCK) も失敗に入れる。** 硬磐が残っているのに上の行の岩が尽きると
# ゲーム自身が面を組み直して残機を1つ取るので、そのまま進めると動画にならない
# (docs/GAME_RULES.md §硬磐)。巻き戻して、岩を使い切らない手順をやり直す。
proc trs_failed {} {
    if {$::state == $::ST_STUCK} { return "詰み 面$::stage" }
    if {$::state == $::ST_OVER}  { return "ゲームオーバー 面$::stage" }
    if {$::dead && !$::was_dead} {
        return "死 面$::stage 理由[dead_why] 升([expr {$::px >> 4}],[expr {$::py >> 4}])"
    }
    if {$::lives < $::was_lives} { return "残機が減った 面$::stage" }
    return ""
}

proc dead_why {} {
    switch -- $::dead_cause { 0 { return "接触/潰し" } 1 { return "過熱" } 2 { return "時間切れ" } }
    return "?$::dead_cause"
}
