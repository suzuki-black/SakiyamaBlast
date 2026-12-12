# クロダイヤの遊び方の判断 (TurboRShowcase のアダプタ)。
# `on_frame` が毎フレームの押すキーを返す。盤面は scenes.tcl の `read_board` が読む。
#
# **中身は `tools/hostsim/sim.c` の「賢いボット」の移植。** あちらは面の当たり外れを
# 測るために書いたもので、720回ずつ実測して重みを決めてある (sim.c の長い説明)。
# 同じ重みをそのまま使う。**値を思いつきで変えない** —— 変えるなら
# `tools/hostsim/metrics.py` で測り直すこと。
#
# **ROM には手を入れない。** 無敵もコンフィグも使わず、本当に掘って本当に避ける。
# 失敗したら共通部が巻き戻すので、`on_fail` で死んだ所を覚えて次は近づかない。
#
# 移植で変えたところ (理由つき):
#   - **硬磐 (`COAL_HARD`) とガスを「通れない」扱いにする。** C 側は
#     `BOT_INF/4` の値段を付けて候補に残していて、硬磐しか残っていない面では
#     そこへ歩いて振り続けて茹だる (sim.c がそう書いている。だから第五坑を
#     クリアできない)。ここでは経路から外し、硬磐は別の段取りで採る。
#   - **死んだ場所を覚える** (`::haz`)。移植元は乱数を使わないので、巻き戻しても
#     同じ手を指して同じ所で死ぬ。Criterion と同じやり方で、やり直すほど広く避ける。

# ---- 重み (sim.c と揃えること) ----
set ::BOT_INF    268435456
set ::WALL       [expr {$::BOT_INF / 4}]
set ::BOT_SLACK  24
set ::FC_FAR     99999
set ::FC_HORIZON 128
set ::FC_PANIC   32
set ::GH_NEAR    2
set ::GH_W       96
set ::CR_SPAN    8
set ::CR_W       64
set ::SPD_UNIT   24
set ::SPD_GHOST  3
set ::STUN_STEP  120
set ::KIND_SPD   {14 12 12 10}

# 方向の添字 0=上 1=左 2=下 3=右 (sim.c の bot_dc / bot_dr と同じ順)
set ::DC   {0 -1 0 1}
set ::DR   {-1 0 1 0}
set ::DKEY {UP LEFT DOWN RIGHT}

# ---- 升の読み出し ----
proc cdug  {i} { expr {[lindex $::cflag $i] & 1} }
proc cprop {i} { expr {([lindex $::cflag $i] & 0x20) != 0} }
proc ccoal {i} { set v [lindex $::coal $i] ; expr {$v != 0 && $v != 255} }
proc chard {i} { expr {[lindex $::coal $i] == 254} }
proc cwater {i} { expr {[lindex $::water $i] != 0} }
proc cchute {i} { set v [lindex $::chute $i] ; expr {$v == 1 || $v == 2} }
proc inb {c r} { expr {$c >= 0 && $c < 16 && $r >= 0 && $r < 11} }

# 升と升の境目が抜けているか (cflag の bit6/bit7)
proc clinked {c r nc nr} {
    if {$nc == $c + 1} { return [expr {[lindex $::cflag [expr {$r * 16 + $c}]] & 0x40}] }
    if {$nc == $c - 1} { return [expr {[lindex $::cflag [expr {$nr * 16 + $nc}]] & 0x40}] }
    if {$nr == $r + 1} { return [expr {[lindex $::cflag [expr {$r * 16 + $c}]] & 0x80}] }
    if {$nr == $r - 1} { return [expr {[lindex $::cflag [expr {$nr * 16 + $nc}]] & 0x80}] }
    return 0
}

# ---- 盤面から引いた表 (判断のたびに作り直す) ----
# ::RK(升)   … そこに居る岩の番号 (落下中・待機中。割れた姿は数えない)
# ::EN(升)   … そこに居る生きた敵の数
# ::GAS(升)  … ガス
# ::CARTC    … 鉱車の居る列 (無ければ -1)
proc prep_board {} {
    global RK EN GAS
    unset -nocomplain RK EN GAS
    set i 0
    foreach rk $::rock {
        lassign $rk st c r
        if {$st != 0 && $st != 4 && [inb $c $r]} { set RK([expr {$r * 16 + $c}]) $i }
        incr i
    }
    foreach e $::ene {
        lassign $e st x y
        if {$st != 1} continue
        set j [expr {($y >> 4) * 16 + ($x >> 4)}]
        if {$j >= 0 && $j < 176} { set EN($j) [expr {[info exists EN($j)] ? $EN($j) + 1 : 1}] }
    }
    foreach g $::gas {
        lassign $g c r
        if {[inb $c $r]} { set GAS([expr {$r * 16 + $c}]) 1 }
    }
    set ::CARTC [expr {$::cart_on ? (($::cart_x + 8) >> 4) : -1}]
}

proc rock_at {c r} {
    if {![inb $c $r]} { return -1 }
    set j [expr {$r * 16 + $c}]
    expr {[info exists ::RK($j)] ? $::RK($j) : -1}
}
proc cart_at {c r} { expr {$::cart_on && $r == $::cart_r && $c == $::CARTC} }

# 自機がその升へ動けるか (黒ダイヤと岩は通れない。土は掘って進める)
proc can_step {c r} {
    if {![inb $c $r]} { return 0 }
    set j [expr {$r * 16 + $c}]
    if {[ccoal $j]} { return 0 }
    if {[rock_at $c $r] >= 0} { return 0 }
    return 1
}

# 敵の通行グラフで通れるか (膜も見る)
proc passable {c r} {
    if {![inb $c $r]} { return 0 }
    set j [expr {$r * 16 + $c}]
    if {![cdug $j]} { return 0 }
    if {[ccoal $j]} { return 0 }
    if {[rock_at $c $r] >= 0} { return 0 }
    return 1
}

# ---- 敵の先読み (sim.c の forecast) ----
proc cross_frames {spd} { expr {16 * $::SPD_UNIT / ($spd ? $spd : 1)} }

# 敵kの歩数表。**最初の一歩だけ引き返しを除く。**
proc hops_from_enemy {ec er edir} {
    set out [lrepeat 176 -1]
    if {![inb $ec $er]} { return $out }
    # DIR_UP=1 DIR_DOWN=2 DIR_LEFT=3 DIR_RIGHT=4 -> dc/dr の添字
    set dirk [lindex {-1 0 2 1 3} $edir]
    set rev -1
    if {$dirk >= 0} {
        set rev [expr {($dirk + 2) & 3}]
        set n 0
        for {set d 0} {$d < 4} {incr d} {
            if {$d == $rev} continue
            set nc [expr {$ec + [lindex $::DC $d]}] ; set nr [expr {$er + [lindex $::DR $d]}]
            if {[passable $nc $nr] && [clinked $ec $er $nc $nr]} { incr n }
        }
        if {$n == 0} { set rev -1 }        ;# 行き止まり: 引き返す
    }
    set home [expr {$er * 16 + $ec}]
    lset out $home 0
    set q [list $home]
    set head 0
    while {$head < [llength $q]} {
        set cur [lindex $q $head] ; incr head
        set c [expr {$cur % 16}] ; set r [expr {$cur / 16}]
        set dcur [lindex $out $cur]
        for {set d 0} {$d < 4} {incr d} {
            if {$cur == $home && $d == $rev} continue
            set nc [expr {$c + [lindex $::DC $d]}] ; set nr [expr {$r + [lindex $::DR $d]}]
            if {![passable $nc $nr] || ![clinked $c $r $nc $nr]} continue
            set j [expr {$nr * 16 + $nc}]
            if {[lindex $out $j] >= 0} continue
            lset out $j [expr {$dcur + 1}]
            lappend q $j
        }
    }
    return $out
}

# 盤面ぜんぶの「一番早い敵が来るまでのフレーム数」
proc forecast {} {
    set th [lrepeat 176 $::FC_FAR]
    foreach e $::ene {
        lassign $e st x y edir ghost kind warm stun stunt
        if {$st != 1} continue
        set ec [expr {$x >> 4}] ; set er [expr {$y >> 4}]
        set delay $warm
        if {$stun} { set delay [expr {$delay + ($stun - 1) * $::STUN_STEP + $stunt}] }
        # **直線で来る道は、いま透明な敵だけ。**
        set gwait [expr {$ghost ? 0 : $::FC_FAR}]
        set gstep [cross_frames $::SPD_GHOST]
        set walk [expr {$ghost ? -1 : [cross_frames [lindex $::KIND_SPD $kind]]}]
        set hop {}
        if {$walk > 0} { set hop [hops_from_enemy $ec $er $edir] }
        for {set i 0} {$i < 176} {incr i} {
            set dc2 [expr {abs(($i % 16) - $ec)}]
            set dr2 [expr {abs(($i / 16) - $er)}]
            if {$gwait >= $::FC_FAR} {
                set t $::FC_FAR
            } else {
                set t [expr {$gwait + ($dc2 > $dr2 ? $dc2 : $dr2) * $gstep}]
            }
            if {$walk > 0} {
                set h [lindex $hop $i]
                if {$h >= 0} {
                    set wt [expr {$h * $walk}]
                    if {$wt < $t} { set t $wt }
                }
            }
            incr t $delay
            if {$t < [lindex $th $i]} { lset th $i $t }
        }
    }
    set ::threat $th
}

# 升から一番近い透明な敵までの画素のチェビシェフ距離 (居なければ -1)
proc ghost_px {c r} {
    set best -1
    foreach e $::ene {
        lassign $e st x y edir ghost kind warm stun
        if {$st != 1 || !$ghost || $warm || $stun} continue
        set dx [expr {abs($x - ($c << 4))}] ; set dy [expr {abs($y - ($r << 4))}]
        set d [expr {$dx > $dy ? $dx : $dy}]
        if {$best < 0 || $d < $best} { set best $d }
    }
    return $best
}

# 支えを失った岩が落ちてくる升か (sim.c の rock_drops_onto)
proc rock_drops_onto {c r} {
    for {set rr [expr {$r - 1}]} {$rr >= 0} {incr rr -1} {
        set k [rock_at $c $rr]
        if {$k >= 0} {
            set st [lindex [lindex $::rock $k] 0]
            if {$st != 2 && $st != 3} { return 0 }      ;# 静止している岩は落ちてこない
            return [expr {$r - $rr >= 2}]               ;# 真下は支えになるので除く
        }
        if {![cdug [expr {$rr * 16 + $c}]]} { return 0 }
    }
    return 0
}

# ---- 升の値段 (sim.c の bot_cost / bot_heat) ----
proc bot_heat {j} {
    set v [lindex $::coal $j]
    if {$v != 0 && $v != 255} {
        if {$v == 254} { return 0 }
        return [expr {$v * ($::HEAT_PER_SWING + $::PICK_FRAMES / $::TEMP_TICK) + 16 / $::TEMP_TICK}]
    }
    if {[cwater $j]} { return [expr {16 * $::WATER_HEAT}] }
    return [expr {16 / $::TEMP_TICK}]
}

proc build_costs {} {
    set cost {}
    for {set j 0} {$j < 176} {incr j} {
        set c [expr {$j % 16}] ; set r [expr {$j / 16}]
        # ガスと硬磐は通らない (移植で変えたところ。ファイル冒頭の説明)
        if {[info exists ::GAS($j)] || [chard $j]} { lappend cost $::WALL ; continue }
        # **仕込んだ鉱脈の黒ダイヤへは入らない。** 入ると自機が採ってしまい、
        # 落ちる岩が貫いて採るぶん = 連鎖が短くなる (下の「仕込んだ鉱脈」の節)。
        # 隙間の土は掘るので、通れないのは黒ダイヤの升だけ。
        if {[protected $j] && [lindex $::coal $j]} { lappend cost $::WALL ; continue }
        set v [lindex $::coal $j]
        if {$v != 0 && $v != 255} {
            # **黒ダイヤには下の罰則を足さない** (sim.c: 足すと成績が落ちた)
            lappend cost [expr {$v * $::PICK_FRAMES + 24}] ; continue
        }
        set w [expr {[cdug $j] ? 16 : 24}]
        if {[cwater $j]} { incr w 96 }
        if {$::cart_on && $r == $::cart_r} { incr w [expr {[cart_at $c $r] ? 400 : 64}] }
        if {[rock_at $c $r] >= 0} { incr w 48 }
        if {$r > 0 && [rock_at $c [expr {$r - 1}]] >= 0} { incr w 96 }
        if {[rock_drops_onto $c $r]} { incr w 96 }
        set t [lindex $::threat $j]
        if {$t < $::FC_HORIZON} { incr w [expr {$::FC_HORIZON - $t}] }
        set gp [ghost_px $c $r]
        if {$gp >= 0 && $gp < $::GH_NEAR * 16} {
            incr w [expr {($::GH_NEAR * 16 - $gp) * $::GH_W / 16}]
        }
        # **死んだ所は避ける** (移植で足したところ)。やり直すほど広く、長く。
        incr w [haz_cost $c $r]
        lappend cost $w
    }
    set ::cost $cost
}

# ---- 死んだ所の記憶 ----
#
# **時刻で効き方を変えない。** 最初は「死んだ時刻の前後だけ」効かせていたが、
# 巻き戻しは同じ所で失敗するほど深く戻る (最大30秒) ので、戻った先では
# 時刻の窓から外れて記憶が消え、**まったく同じ手を指して同じ升で死ぬ**のを
# 繰り返した (面13、160回。2026-12-12 実測)。この遊びは Criterion のような
# 弾よけと違って**升の上を歩く**のだから、記憶も升に紐付けて、
# **その面を抜けるまで残す**のが素直。
set ::haz {} ; set ::seed 1
proc haz_cost {c r} {
    set add 0
    foreach h $::haz {
        lassign $h hc hr hw hst
        if {$hst != $::stage} continue
        set d [expr {abs($c - $hc) + abs($r - $hr)}]
        if {$d > 2} continue
        incr add [expr {($hw * (3 - $d)) / 3}]
    }
    return $add
}

proc on_fail {t retry} {
    set c [expr {$::px >> 4}] ; set r [expr {$::py >> 4}]
    set w [expr {24 + 24 * ($retry > 8 ? 8 : $retry)}]
    lappend ::haz [list $c $r $w $::stage]
    if {[llength $::haz] > 80} { set ::haz [lrange $::haz end-79 end] }
    # **何に殺されたかを書く。** 死因の番号だけでは、敵なのか岩なのか分からない。
    set near {}
    set i 0
    foreach e $::ene {
        lassign $e st x y edir ghost kind warm stun
        if {$st == 1 && abs($x - ($c << 4)) < 24 && abs($y - ($r << 4)) < 24} {
            lappend near "敵${i}([expr {$x >> 4}],[expr {$y >> 4}])種$kind[expr {$ghost ? "透明" : ""}]"
        }
        incr i
    }
    set i 0
    foreach rk $::rock {
        lassign $rk rst rc rr
        if {$rst != 0 && $rst != 4 && $rc == $c && $rr <= $r && $r - $rr <= 3} {
            lappend near "岩${i}($rc,$rr)状態$rst"
        }
        incr i
    }
    trs_log "  死んだ升 ($c,$r) 理由[dead_why] 体温$::temp 残機$::lives 罰則$w 近く:$near"
    incr ::seed
}

# ---- 最短路 (sim.c の bot_dijkstra) ----
# 値段は「何升ぶん遠回りしてよいか」の尺度。掘り済み16 / 土24 が基準。
proc bot_dijkstra {sc sr} {
    global BD BH BF
    unset -nocomplain BD BH BF
    array set done {}
    set s [expr {$sr * 16 + $sc}]
    set BD($s) 0 ; set BH($s) 0 ; set BF($s) -1
    set front [list $s]
    while {[llength $front]} {
        set bi -1 ; set bx -1 ; set bv $::BOT_INF ; set n 0
        foreach f $front {
            if {$BD($f) < $bv} { set bv $BD($f) ; set bi $f ; set bx $n }
            incr n
        }
        if {$bi < 0} break
        set front [lreplace $front $bx $bx]
        set done($bi) 1
        set c [expr {$bi % 16}] ; set r [expr {$bi / 16}]
        set d0 $BD($bi) ; set h0 $BH($bi)
        for {set k 0} {$k < 4} {incr k} {
            set nc [expr {$c + [lindex $::DC $k]}] ; set nr [expr {$r + [lindex $::DR $k]}]
            if {![inb $nc $nr]} continue
            set j [expr {$nr * 16 + $nc}]
            if {[info exists done($j)]} continue
            set w [lindex $::cost $j]
            if {$w >= $::WALL} continue
            set nd [expr {$d0 + $w}]
            if {![info exists BD($j)]} {
                set BD($j) $nd ; set BH($j) [expr {$h0 + [bot_heat $j]}] ; set BF($j) $bi
                lappend front $j
            } elseif {$nd < $BD($j)} {
                set BD($j) $nd ; set BH($j) [expr {$h0 + [bot_heat $j]}] ; set BF($j) $bi
            }
        }
    }
}

proc bot_reach {j} { expr {[info exists ::BD($j)]} }
proc bot_d {j} { expr {[info exists ::BD($j)] ? $::BD($j) : $::BOT_INF} }

# 目標までの道の「最初の一升」。無ければ -1
proc bot_first_step {to from} {
    if {$to < 0 || ![bot_reach $to]} { return -1 }
    set prev -1
    while {$to >= 0 && $to != $from} {
        set prev $to
        set to $::BF($to)
    }
    expr {$to == $from ? $prev : -1}
}

# 向き (0..3) をその升へ向ける添字にする
proc dir_to {pc pr j} {
    set c [expr {$j % 16}] ; set r [expr {$j / 16}]
    for {set k 0} {$k < 4} {incr k} {
        if {$pc + [lindex $::DC $k] == $c && $pr + [lindex $::DR $k] == $r} { return $k }
    }
    return -1
}

# ---- ダイナマイト (sim.c の bomb_choose) ----
proc bomb_flyable {c r} {
    if {![inb $c $r]} { return 0 }
    set j [expr {$r * 16 + $c}]
    if {![cdug $j]} { return 0 }
    if {[ccoal $j]} { return 0 }
    if {[rock_at $c $r] >= 0} { return 0 }
    if {$::bath_on && $c == $::bath_c && $r == $::bath_r} { return 0 }
    return 1
}
proc bomb_gas_risk {bc br pc pr} {
    foreach g $::gas {
        lassign $g gc gr
        if {abs($bc - $gc) + abs($br - $gr) > 1} continue
        if {abs($pc - $gc) + abs($pr - $gr) <= 1} { return 1 }
    }
    return 0
}
proc bomb_choose {pc pr} {
    if {!$::stock || $::bomb_state} { return -1 }
    set best -1 ; set bestn 0 ; set bestd [expr {$::BOMB_RANGE + 1}]
    for {set k 0} {$k < 4} {incr k} {
        set c $pc ; set r $pr
        for {set step 1} {$step <= $::BOMB_RANGE} {incr step} {
            incr c [lindex $::DC $k] ; incr r [lindex $::DR $k]
            if {![inb $c $r]} break
            set j [expr {$r * 16 + $c}]
            set n [expr {[info exists ::EN($j)] ? $::EN($j) : 0}]
            if {$n} {
                if {[bomb_gas_risk $c $r $pc $pr]} break
                if {$n > $bestn || ($n == $bestn && $step < $bestd)} {
                    set bestn $n ; set bestd $step ; set best $k
                }
                break
            }
            if {![bomb_flyable $c $r]} break
        }
    }
    return $best
}

# ---- 岩で潰す (sim.c の crush_try) ----
proc crush_count {i} {
    lassign [lindex $::rock $i] st c r
    set n 0
    for {set rr [expr {$r + 1}]} {$rr <= $r + $::CR_SPAN && $rr < 11} {incr rr} {
        if {[rock_at $c $rr] >= 0} break
        if {[cart_at $c $rr]} break
        set j [expr {$rr * 16 + $c}]
        if {![cdug $j] && ![ccoal $j]} break
        if {[info exists ::EN($j)]} { incr n $::EN($j) }
        if {[cchute $j]} break
    }
    return $n
}
proc crush_below_open {i} {
    lassign [lindex $::rock $i] st c r
    if {$r + 1 >= 11} { return 0 }
    if {![cdug [expr {($r + 1) * 16 + $c}]]} { return 0 }
    if {[rock_at $c [expr {$r + 1}]] >= 0} { return 0 }
    if {[cart_at $c $r] || [cart_at $c [expr {$r + 1}]]} { return 0 }
    if {($::px >> 4) == $c && ($::py >> 4) == $r + 1} { return 0 }
    return 1
}
# 打つなら {向きの添字 振るか} を返す。打たないなら {}
proc crush_try {pc pr} {
    set best -1 ; set bestn 0 ; set bestk -1 ; set bestd [expr {$::CR_W + 1}] ; set walk -1
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        lassign [lindex $::rock $i] st c r prop
        if {$st != 1 || !$prop} continue
        # **引き金の支柱は折らない** (列が通る前に折ると岩を失う)
        if {[info exists ::TRIG($i)]} continue
        if {![crush_below_open $i]} continue
        set n [crush_count $i]
        if {!$n} continue
        if {[expr {abs($c - $pc) + abs($r - $pr)}] == 1} {
            set k [dir_to $pc $pr [expr {$r * 16 + $c}]]
            if {$k >= 0 && $n > $bestn} { set bestn $n ; set best $i ; set bestk $k }
            continue
        }
        for {set k 0} {$k < 4} {incr k} {
            set nc [expr {$c + [lindex $::DC $k]}] ; set nr [expr {$r + [lindex $::DR $k]}]
            if {![inb $nc $nr]} continue
            set j [expr {$nr * 16 + $nc}]
            # **掘り済みの升だけを足場にする** (土を掘ってからでは揺れに間に合わない)
            if {![passable $nc $nr] && ![cdug $j]} continue
            if {![bot_reach $j] || [bot_d $j] > $bestd} continue
            set bestd [bot_d $j] ; set walk $j
        }
    }
    if {$best >= 0} { return [list $bestk 1] }
    if {$walk < 0} { return {} }
    set step [bot_first_step $walk [expr {$pr * 16 + $pc}]]
    if {$step < 0} { return {} }
    set k [dir_to $pc $pr $step]
    if {$k < 0} { return {} }
    return [list $k 0]
}

# ------------------------------------------------------------------ *
# 仕込んだ鉱脈 — 連鎖の引き金と、硬磐 (2026-12-12)
#
# **これが移植元に無い部分。** `tools/hostsim/sim.c` の賢いボットは硬磐を
# 「通れない壁」として扱って第五坑を諦めている (sim.c の `bot_cost` の説明)。
# 硬磐はつるはしが通らず、**落ちてくる岩だけが採る**ので、
# 「隙間を全部掘り抜いてから支柱を折る」という段取りが要る
# (docs/GAME_RULES.md §硬磐の黒ダイヤ)。
#
# 要するに**落ちる岩がどこで止まるか**の話で、`supported()`(src/rock.c) は
# 真下の升を次の順で見る:
#
#   支柱 → 盤の底 → **硬磐なら支えない** → **掘り済みでなければ支え** →
#   自機 → 鉱車 → 岩
#
# **見ているのは「掘り済みか」で、黒ダイヤかどうかではない。** そして
# 黒ダイヤを割ると `dig_sweep()` が走って掘り済みになる (`coal_hit`)。だから
#
#   - 未割りの黒ダイヤ・未掘の土 … 掘り済みでない = **岩はそこで止まる**
#   - 割った黒ダイヤ … 掘り済み = 岩は入って `coal_smash()` で**採る**
#   - 硬磐 … 支えないので、岩は入って採る (耐久を見ずに採る)
#
# つまり**列の升を上から下まで「掘り済み」にしてから引き金を引く**のが段取りで、
# 黒ダイヤの升はそれが「割る」、土の隙間は「掘る」になる。
#
# **割った升へは入らない。** 入ると自機が採ってしまい (`coal_take`)、
# そのぶん岩が採る数 = 連鎖が短くなる。だから横の列から割る。
# 作者の注文は「最大限連鎖するように」なので、ここが本題。
#
# **一番上を最後にする。** 引き金の岩は鉱脈の真上に載っていて、支柱が無ければ
# 一番上の黒ダイヤが支えになっている。そこを先に割ると、列が通っていないのに
# 岩が落ちて下の黒ダイヤを砕いた着地で割れて消える (GAME_RULES: 「順番を
# 間違えると岩を失う」)。だから下から整える。
# ------------------------------------------------------------------ *

# 鉱脈の列 {列 一番上の行 一番下の行} の並び。ゲームが `gapv_*` で教えてくれる。
proc veins {} {
    set out {}
    foreach g $::gapv {
        lassign $g c r0 bi
        if {$c < 0 || $c > 15 || $r0 < 0 || $r0 > 10} continue
        if {$bi < 0 || $bi >= 176} continue
        if {$bi % 16 != $c} continue          ;# 列が合わない = 当てにしない
        set rb [expr {$bi / 16}]
        if {$rb < $r0} continue
        lappend out [list $c $r0 $rb]
    }
    return $out
}

# 手掘りしない升 (`::PROT`) と、折ってはいけない支柱 (`::TRIG`)。
# 鉱脈の列の黒ダイヤは岩に採らせるので、自機は入らない。
proc vein_protect {} {
    global PROT TRIG
    unset -nocomplain PROT TRIG
    foreach v [veins] {
        lassign $v c r0 rb
        for {set r $r0} {$r <= $rb} {incr r} { set PROT([expr {$r * 16 + $c}]) 1 }
        # **列が通る前に引き金を引かない。** 敵を潰すための支柱折り
        # (`crush_try`) が、段取りの途中で引き金を折ってしまうのを止める。
        if {![vein_ready $v]} {
            set rk [vein_rock $v]
            if {$rk >= 0} { set TRIG($rk) 1 }
        }
    }
}
proc protected {j} { expr {[info exists ::PROT($j)]} }

# 鉱脈 v の列が通ったか (引き金を引いてよいか)
proc vein_ready {v} {
    lassign $v c r0 rb
    for {set r $rb} {$r >= $r0} {incr r -1} {
        set j [expr {$r * 16 + $c}]
        if {[chard $j]} continue              ;# 硬磐は割れない。支えないので通る
        if {![cdug $j]} { return 0 }
    }
    return 1
}

# 引き金の岩 (鉱脈の真上)。無ければ -1
proc vein_rock {v} {
    lassign $v c r0 rb
    return [rock_at $c [expr {$r0 - 1}]]
}

# 段取りの次の一手。{種類 升} / 用が無ければ {}
#   crack … その升を割る (横から。入らない)
#   dig   … その升を掘る (入る)
#   prop  … 支柱を折る = 引き金
proc vein_task {} {
    foreach v [veins] {
        lassign $v c r0 rb
        set rk [vein_rock $v]
        if {$rk < 0} continue                 ;# 引き金の岩が無い = 段取りできない
        # **下から整える。** 一番上を割るのが最後 (そこが岩の支えのことがある)
        for {set r $rb} {$r >= $r0} {incr r -1} {
            set j [expr {$r * 16 + $c}]
            if {[chard $j]} continue
            if {[cdug $j]} continue
            if {[lindex $::coal $j]} { return [list crack $j] }
            return [list dig $j]
        }
        if {[lindex [lindex $::rock $rk] 3]} {
            return [list prop [expr {($r0 - 1) * 16 + $c}]]
        }
    }
    return {}
}

# その升を割る/折るために立つ升。**割った黒ダイヤの上には立たない** (採ってしまう)。
# 届くもののうち一番安い升。無ければ -1
#   nobelow=1 … 真下には立たない (支柱を折るとき。自機が真下に居ると岩は
#               落ちないし、動いた瞬間に自分の上へ落ちてくる)
proc vein_stand {j {nobelow 0}} {
    set c [expr {$j % 16}] ; set r [expr {$j / 16}]
    set best -1 ; set bestd $::BOT_INF
    for {set k 0} {$k < 4} {incr k} {
        set nc [expr {$c + [lindex $::DC $k]}] ; set nr [expr {$r + [lindex $::DR $k]}]
        if {![inb $nc $nr]} continue
        set n [expr {$nr * 16 + $nc}]
        if {$nobelow && $nr == $r + 1} continue
        if {[ccoal $n] || [rock_at $nc $nr] >= 0} continue      ;# 立てない
        if {[protected $n] && [lindex $::coal $n]} continue      ;# 守る黒ダイヤ
        if {![bot_reach $n]} continue
        if {[bot_d $n] < $bestd} { set bestd [bot_d $n] ; set best $n }
    }
    return $best
}

# ---- 1升ぶんの判断 (sim.c の bot_smart) ----
set ::last_task ""     ;# 直前に書いた段取りの一手 (ログを重ねないため)
set ::best_combo 0     ;# その面でいちばん長かった連鎖
set ::combo_stage -1
set ::held -1          ;# 押し続けている向き (-1 = 何も押さない)
set ::want_pick 0      ;# つるはしを振りたい (黒ダイヤ以外の理由)
set ::bomb_k -1        ;# 投げる向き
set ::bomb_t 0         ;# B を押しているフレーム数
set ::bomb_cool 0

proc decide {} {
    set pc [expr {$::px >> 4}] ; set pr [expr {$::py >> 4}]
    set me [expr {$pr * 16 + $pc}]
    read_board                 ;# 盤面は判断のときだけ読む (毎フレームだと重い)
    prep_board
    vein_protect               ;# **値段を組む前に** (守る升を壁にする)
    set ::want_pick 0

    # **ダイナマイトが最優先。** 届くなら、寄られる前に片付けるほうが安い。
    if {!$::bomb_cool} {
        set bk [bomb_choose $pc $pr]
        if {$bk >= 0} {
            set ::bomb_k $bk ; set ::bomb_t 3 ; set ::bomb_cool 20
            set ::held $bk
            return
        }
    }

    # **敵が隣まで来たら逃げ道を探す。無ければ振ってよろけさせる。**
    set ek -1
    for {set k 0} {$k < 4 && $ek < 0} {incr k} {
        set nc [expr {$pc + [lindex $::DC $k]}] ; set nr [expr {$pr + [lindex $::DR $k]}]
        if {![inb $nc $nr]} continue
        if {[info exists ::EN([expr {$nr * 16 + $nc}])]} { set ek $k }
    }
    if {$ek >= 0} {
        forecast
        set bk -1 ; set bs $::FC_PANIC
        for {set k 0} {$k < 4} {incr k} {
            set nc [expr {$pc + [lindex $::DC $k]}] ; set nr [expr {$pr + [lindex $::DR $k]}]
            if {![can_step $nc $nr]} continue
            set d [lindex $::threat [expr {$nr * 16 + $nc}]]
            if {$d > $bs} { set bs $d ; set bk $k }
        }
        if {$bk >= 0} { set ::held $bk ; return }
        set ::want_pick 1
        set ::held $ek
        return
    }

    # 風呂に入っていて熱いなら、冷めるまで浸かる
    if {$::bath_on && $pc == $::bath_c && $pr == $::bath_r && $::temp > $::TEMP_MAX / 5} {
        set ::held -1
        return
    }

    forecast                 ;# **値段が threat を見るので先に**
    build_costs
    bot_dijkstra $pc $pr

    # 岩で潰す (支柱を折れば落ちる岩の落ち先に敵が居るときだけ)
    set cr [crush_try $pc $pr]
    if {[llength $cr]} {
        lassign $cr k pick
        set ::held $k ; set ::want_pick $pick
        return
    }

    # 目標: 着いたときの体温の見積もりで風呂へ立つ。でなければ一番「近い」黒ダイヤ
    set target -1
    if {$::bath_on} {
        set bc [expr {$::bath_r * 16 + $::bath_c}]
        if {[bot_reach $bc] && $::temp + $::BH($bc) + $::BOT_SLACK >= $::TEMP_MAX} {
            set target $bc
        }
    }
    if {$target < 0} {
        set bestd $::BOT_INF
        for {set i 0} {$i < 176} {incr i} {
            if {![lindex $::coal $i]} continue
            if {[chard $i]} continue            ;# 硬磐はつるはしで採れない
            if {[protected $i]} continue        ;# 仕込んだ鉱脈は岩に採らせる
            if {[bot_d $i] < $bestd} { set bestd [bot_d $i] ; set target $i }
        }
    }
    # **手掘りのぶんが尽きたら、鉱脈の段取りに入る。** 先に普通の黒ダイヤを
    # 片付けるのは、割った鉱脈の列が**敵の高速道路になる**から
    # (docs/GAME_RULES.md: 「全部割ってから一気に採る」のリスク)。
    if {$target < 0} {
        set task [vein_task]
        if {[llength $task]} {
            lassign $task kind j
            if {$kind eq "dig"} {
                set target $j                   ;# 隙間の土は入って掘る
            } else {
                set stand [vein_stand $j [expr {$kind eq "prop"}]]
                if {$stand == $me} {
                    set k [dir_to $pc $pr $j]
                    if {$k >= 0} {
                        set ::held $k
                        set ::want_pick 1       ;# 黒ダイヤを割る / 支柱を折る
                        # 同じ一手を毎フレーム書かない (立って振っている間ずっと通る)
                        if {$::last_task ne "$kind $j"} {
                            set ::last_task "$kind $j"
                            trs_log "段取り $kind 升([expr {$j % 16}],[expr {$j / 16}]) 面$::stage"
                        }
                        return
                    }
                } elseif {$stand >= 0} {
                    set target $stand
                }
            }
        }
    }
    if {$target < 0} { set ::held -1 ; return }

    set step [bot_first_step $target $me]
    if {$step < 0} { set ::held -1 ; return }
    set k [dir_to $pc $pr $step]
    if {$k < 0} { set ::held -1 ; return }

    # **引き返すのは、踏み込んだら即死のときだけ。**
    if {[lindex $::threat $step] < $::FC_PANIC && [lindex $::threat $me] >= $::FC_PANIC} {
        set bk -1 ; set bs [lindex $::threat $me]
        for {set j 0} {$j < 4} {incr j} {
            set nc [expr {$pc + [lindex $::DC $j]}] ; set nr [expr {$pr + [lindex $::DR $j]}]
            if {![can_step $nc $nr]} continue
            set d [lindex $::threat [expr {$nr * 16 + $nc}]]
            if {$d > $bs} { set bs $d ; set bk $j }
        }
        if {$bk >= 0} { set ::held $bk ; return }
    }
    set ::held $k
}

# ---- 毎フレーム ----
# つるはし (スペース) は**毎フレーム**決める。向いている先が黒ダイヤなら押し、
# 威力が最大まで溜まったら離す (溜め打ち)。sim.c の説明:
#   「歩いている間もずっと溜め続けると、78フレームごとに威力3の空振りを打って
#     体温だけが上がる。黒ダイヤを向いているときだけ押す」
proc on_frame {} {
    if {$::state != $::ST_PLAY || $::dead} {
        set ::held -1 ; set ::bomb_t 0
        return {}
    }
    if {$::bomb_cool > 0} { incr ::bomb_cool -1 }
    # **連鎖の長さを記録する。** 作者の注文は「最大限連鎖するように」なので、
    # クリアしたかどうかと同じくらい、ここが成果の尺度になる。
    if {$::stage != $::combo_stage} { set ::combo_stage $::stage ; set ::best_combo 0 }
    if {$::combo > $::best_combo} {
        set ::best_combo $::combo
        trs_log "連鎖 $::combo 面$::stage 残り黒ダイヤ$::coal_left"
    }
    # 升の境目でだけ決め直す
    if {!($::px & 15) && !($::py & 15)} {
        decide
    }
    set keys {}
    if {$::held >= 0} { lappend keys [lindex $::DKEY $::held] }
    # 向いている先が黒ダイヤか (いま押している向きの隣)
    set face 0
    if {$::held >= 0} {
        set nc [expr {($::px >> 4) + [lindex $::DC $::held]}]
        set nr [expr {($::py >> 4) + [lindex $::DR $::held]}]
        if {[inb $nc $nr]} {
            set j [expr {$nr * 16 + $nc}]
            # **硬磐は振らない** (撥ねられるだけで耐久が減らず、体温だけ上がる)
            if {[ccoal $j] && ![chard $j]} { set face 1 }
        }
    }
    if {($face || $::want_pick) && $::swing_pow < $::CHARGE_MAX} { lappend keys SPACE }
    if {$::bomb_t > 0} {
        incr ::bomb_t -1
        lappend keys B
    }
    return $keys
}
