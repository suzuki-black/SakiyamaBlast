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
        # **黒ダイヤと割れ升は、収穫のとき以外は通らない。** 通る = 入って採る
        # ことなので、塊でまとめて採るぶん = 連鎖が短くなる
        # (下の「最大連鎖の段取り」)。**壁にはしない** —— 塞ぐと行き場が
        # 無くなる面があるので、重い値段で避けるだけにする。
        set v [lindex $::coal $j]
        if {$v == 255} {
            if {$::phase eq "harvest" && !$::rmoving} { lappend cost 16 ; continue }
            lappend cost $::CRACK_PEN ; continue
        }
        if {$v != 0} {
            # 落盤の引き金に残す升 (支柱の無い岩の真下) はいちばん重い
            if {[info exists ::KEEP($j)]} { lappend cost $::KEEP_PEN ; continue }
            lappend cost $::CRACK_PEN ; continue
        }
        set w [expr {[cdug $j] ? 16 : 24}]
        if {[cwater $j]} { incr w 96 }
        if {$::cart_on && $r == $::cart_r} { incr w [expr {[cart_at $c $r] ? 400 : 64}] }
        # **止まっている岩は押しのけない。** 横から歩いて入ると押してしまうので、
        # 段取りに乗っている岩でも平気で動かしてしまう。面1で、炭層に載っていた岩を
        # 通りがかりに押して縦坑へ落とした (2026-12-12)。並べ直すときは
        # `push_next` が向きを直に決めるので、ここを重くしても困らない。
        set rk [rock_at $c $r]
        if {$rk >= 0} {
            # **揺れている岩 (ROCK_JIG) もここに入れる。** 落ち始めるまで45フレーム
            # あり、その間はまだ押せる。面14 は支柱を折った直後のこの45フレームに
            # 岩を横へ押し出してしまい、土の上に載せて落ちなくしていた
            # ——列14 の硬磐を採れる岩が盤面から消えた (2026-12-13)。
            set rst [lindex [lindex $::rock $rk] 0]
            if {$rst == 1 || $rst == 2} {
                incr w $::KEEP_PEN
            } else {
                incr w 48
            }
        }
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
    # **やり直すほど強く効かせる。** 上限を 216 (=8回ぶん) にしていたら、
    # 面14 で「左端の袋小路から黒ダイヤを割る」という立ち位置を400回選び直し、
    # そのたびに透明化した敵2体に挟まれて死んだ (2026-12-13)。土の値段が24なので
    # 216 では9升ぶんの遠回りしか買えず、**反対側へ回るほうが高いままだった。**
    set w [expr {24 + 24 * ($retry > 60 ? 60 : $retry)}]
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
    if {$best >= 0} {
        lassign [lindex $::rock $best] bst bc br
        task_log "潰し用に支柱を折る(岩$best)" [expr {$br * 16 + $bc}]
        return [list $bestk 1]
    }
    if {$walk < 0} { return {} }
    set step [bot_first_step $walk [expr {$pr * 16 + $pc}]]
    if {$step < 0} { return {} }
    set k [dir_to $pc $pr $step]
    if {$k < 0} { return {} }
    return [list $k 0]
}

# ------------------------------------------------------------------ *
# 最大連鎖の段取り (2026-12-12。作者の指摘で組み直した)
#
# **連鎖は「3秒のうちに次を採る」で繋がる。** `take_one()`(src/field.c) は採るたびに
# `combo_t` を `CHAIN_WINDOW`(180フレーム) へ戻すので、**落ちてきた岩が貫いたぶんと
# 自分の手で採ったぶんは地続きで1本の連鎖になる。** ゲーム側のコメントが
# 「岩が4升貫いた直後に自分でも採りに走る、が狙いの遊び」と書いている。
#
# **`coal_take()` は繋がった割れ升をまとめて採る**(幅優先、`CHAIN_MAX`=16まで)。
# **割っておいた升の塊へ一歩入るだけで、その塊ぜんぶが連鎖として走る。**
#
# **そして落盤 (§6.5)。** 炭柱が消えると `rock_collapse()`(src/rock.c) が
# **真下が未割りの黒ダイヤである岩すべて**の支えを一斉に外す。各岩は真下を
# `coal_crack_by_rock()` で割って (**採らない**) 落ち始め、下が掘り済みである限り
# 貫いて `coal_smash()` で採っていく。**場所が離れた列が同時に走るので、
# 炭柱ひとつが「盤面のあちこちで縦の連鎖が同時に起きる」合図になる。**
#
# だから段取りはこうなる。
#
#   1. **割れるものは全部割る。1つも採らない。**
#      - 普通の黒ダイヤ … 耐久0まで (割れただけ。入らなければ採らない)
#      - **炭柱は耐久1で止める。** 0にすると落盤が起きてしまう。炭柱は
#        **どの面にも2本ある**ので、片方を引き金に使い、もう片方は落盤のあとに
#        1発で割って拾う (だから1まで削いでおく)
#      - **支柱の無い岩の真下は割らない** (`::KEEP`) … 割ると支えが消えてその場で
#        落ち、連鎖になる前に1升だけ採ってしまう。**落盤のときに割られるのが正しい**
#      - 硬磐は割れない。**落ちてくる岩だけが採れる**
#   2. **引き金**: 耐久1の炭柱をもう1発 → 落盤。支柱も折る
#      (支柱の岩は落盤では落ちない。`supported()` が支柱を最初に見る)
#   3. **収穫**: 割れ升へ歩いて入る。塊ごと採れて、採るたびに窓が3秒へ戻る
#
# **岩が動いている間は収穫しない。** 貫く先の升を先に拾うと、岩の取り分
# = 連鎖の長さを自分で削ることになる。
#
# **つるはしは狙った升にだけ振る** (`::pick_j`)。移植元は向いている先が黒ダイヤなら
# 振っていたが、それだと通りがかりに割って**入って採ってしまう**。
#
# **振り方は単発 (1フレームだけ押す)。** 溜め打ちは威力3で 60+18 フレーム
# = 1ダメージ26フレームで、単発の18フレームより遅い。そして**溜めすぎると
# 炭柱を割ってしまう** (耐久1で止められない)。発熱は威力に比例するので同じ。
# ------------------------------------------------------------------ *

set ::CRACK_PEN 4000      ;# 割れ升・黒ダイヤを通る値段 (収穫のとき以外)
set ::KEEP_PEN 20000      ;# 落盤の引き金に残す升。ほぼ入らないが塞ぎはしない

proc cpillar  {j} { expr {([lindex $::cflag $j] & 0x10) != 0} }
proc ccracked {j} { expr {[lindex $::coal $j] == 255} }

# まだ落盤を起こせるか (炭柱が盤面に残っているか)
proc pillars_left {} {
    set n 0
    for {set j 0} {$j < 176} {incr j} {
        if {[lindex $::coal $j] && [cpillar $j]} { incr n }
    }
    return $n
}

# 岩が動いている間は収穫しない
proc rocks_moving {} {
    foreach rk $::rock {
        if {[lindex $rk 0] >= 2} { return 1 }
    }
    return 0
}

# 升(c,r) に岩が載っているとして、そこから放したら何升の黒ダイヤを採るか。
#   cavein=1 … 落盤で放す (真下の未割りの黒ダイヤは `coal_crack_by_rock` が割る)
# 岩が升(c,r)から落ちたら何升の黒ダイヤを採るか。
#
# **落ちている岩は未割りの黒ダイヤを3種類とも貫いて採り続ける** (`rock.c:443`。
# 落下の続きを決める条件は `cell_dug() || cell_coal()` で、`cell_coal()` は
# **割れていない**黒ダイヤを返す)。黒ダイヤを支えとして数えるのは
# `supported()` = **静止している岩だけ**。止まるのは未掘の土・別の岩・鉱車・最下段。
#
# **ここを「未割りの黒ダイヤで止まる」と読み違えていた** (2026-12-13、作者の指摘)。
# そのせいで、岩が勝手に採ってくれる升を全部つるはしで割る段取りを組んでいて、
# 手数と時間と体温をそこへ捨てていた。
proc col_take {c r {cavein 0}} {
    set n 0
    for {set rr [expr {$r + 1}]} {$rr < 11} {incr rr} {
        set j [expr {$rr * 16 + $c}]
        if {[rock_at $c $rr] >= 0 || [cart_at $c $rr]} break
        if {[cchute $j]} break                          ;# 樋は横へ逃がす。数えない
        if {[lindex $::coal $j] != 0} { incr n ; continue }  ;# 貫いて採る
        if {![cdug $j]} break                           ;# 未掘の土で止まる
    }
    return $n
}

proc fall_take {i {cavein 0}} {
    lassign [lindex $::rock $i] st c r prop
    return [col_take $c $r $cavein]
}

# 升(c,r) の下の列に、まだ採られていない黒ダイヤが何升あるか (割れ升・硬磐も数える)。
# **下ごしらえが済んでいなくても数えられる**ので、支柱を守る判断はこちらで行う。
# 岩を落とす前に、まだやることがあるか。
#   {} … 無い / {crack 升} … 真下の黒ダイヤを割る / {dig 升} … 隙間の土を掘る
#
# **割るのは真下の1升だけで、しかも支柱付きの岩のときだけ。** 静止した岩を
# 支えているのは真下の黒ダイヤなので、支柱を折っても真下が黒ダイヤなら落ちない。
# 支柱の無い岩は落盤が真下を割ってくれるので、こちらから触らない
# (触ると連鎖の外で落ちてしまう)。
#
# **隙間 (未掘の土) は掘る。** 鉱脈は黒ダイヤと土が交互に並べてあり
# (`stagegen.c` の `place_gap_veins`)、掘らないと岩はそこで止まって一段しか採れない。
proc fall_todo {i} {
    lassign [lindex $::rock $i] st c r prop
    for {set rr [expr {$r + 1}]} {$rr < 11} {incr rr} {
        set j [expr {$rr * 16 + $c}]
        if {[rock_at $c $rr] >= 0 || [cart_at $c $rr] || [cchute $j]} break
        if {[lindex $::coal $j] != 0} {
            if {$rr == $r + 1 && $prop && [ccoal $j] && ![chard $j]} {
                # 落盤が起こせるなら、真下は落盤が割る。自分では触らない
                if {[pillars_left] > 0} { return "" }
                return [list crack $j]
            }
            continue
        }
        if {[cdug $j]} continue
        if {[col_value $c $rr] > 0} { return [list dig $j] }   ;# 掘れば下が繋がる
        break
    }
    return ""
}

proc fall_ready {i} { expr {[fall_todo $i] eq ""} }

# その岩は落とすつもりか (支柱を折る / 落盤に乗る)
proc will_fall {i} {
    lassign [lindex $::rock $i] st c r prop
    if {$st != 1} { return 0 }
    if {$prop} { return [expr {[col_value $c $r] > 0}] }
    if {[pillars_left] == 0} { return 0 }
    return [cavein_ready $c $r]
}

# 落とすつもりの岩の、下ごしらえの残り
proc fall_todo_next {kind} {
    set best -1 ; set bestd $::BOT_INF
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        if {![will_fall $i]} continue
        set t [fall_todo $i]
        if {[lindex $t 0] ne $kind} continue
        set j [lindex $t 1]
        if {[bot_d $j] < $bestd} { set bestd [bot_d $j] ; set best $j }
    }
    return $best
}

proc fall_todo_left {kind} {
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        if {![will_fall $i]} continue
        if {[lindex [fall_todo $i] 0] eq $kind} { return 1 }
    }
    return 0
}

# **落盤より先に折っておく支柱**。条件は
#   ・その列に黒ダイヤが残っている
#   ・炭柱がまだ盤面にある（＝落盤を起こせる）
#   ・真下が未割りの普通の黒ダイヤ（折っても落ちない。落盤が割ってくれる）
# 硬磐の上・掘り済みの上の岩は折った瞬間に落ちるので、ここでは折らない
# （連鎖の窓の中で折る＝引き金のまま）。
proc prop_prep {i} {
    lassign [lindex $::rock $i] st c r prop
    if {$st != 1 || !$prop} { return 0 }
    if {[col_value $c $r] <= 0} { return 0 }
    if {[pillars_left] == 0} { return 0 }
    if {$r + 1 >= 11} { return 0 }
    set j [expr {($r + 1) * 16 + $c}]
    if {![ccoal $j] || [chard $j]} { return 0 }
    return 1
}

proc prop_prep_next {} {
    set best -1 ; set bestd $::BOT_INF
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        if {![prop_prep $i]} continue
        lassign [lindex $::rock $i] st c r
        set j [expr {$r * 16 + $c}]
        if {![stand_any $j]} continue
        if {[bot_d $j] < $bestd} { set bestd [bot_d $j] ; set best $j }
    }
    if {$best < 0} { return {} }
    return [list $best]
}

proc prop_prep_left {} {
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        if {[prop_prep $i]} { return 1 }
    }
    return 0
}

proc dig_next {} { fall_todo_next dig }
proc dig_left {} { fall_todo_left dig }

proc col_value {c r} {
    set n 0
    for {set rr [expr {$r + 1}]} {$rr < 11} {incr rr} {
        if {[rock_at $c $rr] >= 0} break
        set j [expr {$rr * 16 + $c}]
        if {[cchute $j]} break
        if {[lindex $::coal $j] != 0} { incr n }
    }
    return $n
}

# ------------------------------------------------------------------ *
# 岩を並べる (2026-12-12。作者の指摘)
#
# **落盤に乗れるのは「真下が未割りの黒ダイヤ」の岩だけ。** 土の上に載っている岩は
# 炭柱を壊しても動かない。盤面は**面2から、岩の一部を炭層の真上から横へずらして
# 置いてある** (`docs/GAME_RULES.md`「ずらして置く岩」)。**押して真上へ揃えないと、
# その岩は連鎖に加われない。**
#
# 面1でも、炭柱(8,4)の斜め右上に岩(9,3)が居る。そのままだと炭柱は落盤に
# 乗らず、**落盤が済んだあとに自分で割って拾う**ことになり、3秒の窓に
# 間に合うかどうかの運まかせになる。真上へ押しておけば、**落盤そのものが
# その炭柱を採る**ので確実に1本の連鎖になる。
#
# 押しの規則 (`rock_can_push` / `rock_push`):
#   - 支柱の付いた岩は押せない。落ちている岩も押せない
#   - **土の中へも押し込める。** 黒ダイヤ・炭柱・別の岩・場外へは押せない
#   - 自機が1ドット進むごとに岩も1ドット動く = 横から歩いて入るだけ
#   - **支えは岩の中心で見る。** 途中の列に支えが無いと、通り過ぎる前に落ちる
# ------------------------------------------------------------------ *

# 升(c,r) に岩が載っていられるか (真下が支えになるか)
proc col_support {c r} {
    if {$r + 1 >= 11} { return 1 }                     ;# 盤の底
    set j [expr {($r + 1) * 16 + $c}]
    if {[cprop $j]} { return 1 }
    if {[chard $j]} { return 0 }                       ;# 硬磐は支えない
    if {[rock_at $c [expr {$r + 1}]] >= 0} { return 1 }
    return [expr {![cdug $j]}]                         ;# 掘り済みでなければ支え
}

# 岩を (c,r) から dx 方向へ n 升ずらせるか
proc push_ok {c r dx n} {
    for {set k 1} {$k <= $n} {incr k} {
        set cc [expr {$c + $dx * $k}]
        if {$cc < 0 || $cc > 15} { return 0 }
        set j [expr {$r * 16 + $cc}]
        if {[lindex $::coal $j] != 0} { return 0 }     ;# 黒ダイヤ・炭柱・割れ升・硬磐
        if {[rock_at $cc $r] >= 0 || [cart_at $cc $r]} { return 0 }
        if {$::bath_on && $cc == $::bath_c && $r == $::bath_r} { return 0 }
        # **最後の升以外は支えが要る。** 途中で縁を越えると、そこで落ちてしまう
        if {$k < $n && ![col_support $cc $r]} { return 0 }
    }
    return 1
}

# 岩 i をどこへ寄せると落盤に乗るか {向き 升数 採れる数}。動かさないなら {}
proc push_best {i} {
    lassign [lindex $::rock $i] st c r prop
    if {$st != 1 || $prop} { return {} }
    if {$r + 1 >= 11} { return {} }                    ;# 底の岩は落ちようがない
    # **落盤に乗る条件は「真下が未割りの黒ダイヤ」。** もう乗っている岩は動かさない
    if {[cavein_ready $c $r]} { return {} }
    set bn 0 ; set bdx 0 ; set bk 0
    foreach dx {-1 1} {
        for {set n 1} {$n <= 4} {incr n} {
            if {![push_ok $c $r $dx $n]} break
            set cc [expr {$c + $dx * $n}]
            # **割れ升の上へ載せない。** 支えが無いので押した瞬間に落ちてしまい、
            # 落盤と別口で1升採って終わる (連鎖に加われない)
            if {![cavein_ready $cc $r]} continue
            # **上に岩が居る列へは寄せない。その岩が貫く道を塞ぐ。**
            # 面2で、鉱脈の隙間(11,3)へ岩を押し込み、真上の支柱付きの岩が
            # 鉱脈を貫けなくした。1升の得のために2升を失っている (2026-12-13)
            # **上に岩が居る列へ寄せるのは、そこが未掘の土のときだけ。**
            # 掘ってある升へ寄せると、上の岩はそこへ着地して止まり、その下を
            # 貫けなくなる。未掘の土 (鉱脈の隙間) なら上の岩はどのみちそこで
            # 止まるので、寄せた岩が下を引き受けて**一度に壊せる**
            # (作者の規則。2026-12-13)
            if {[rock_above $cc $r] && [cdug [expr {$r * 16 + $cc}]]} continue
            set v [col_take $cc $r 1]
            if {$v > $bn} { set bn $v ; set bdx $dx ; set bk $n }
        }
    }
    if {$bn <= 0} { return {} }
    return [list $bdx $bk $bn]
}

# その列の、その行より上に岩が居るか
proc rock_above {c r} {
    for {set rr [expr {$r - 1}]} {$rr >= 0} {incr rr -1} {
        if {[rock_at $c $rr] >= 0} { return 1 }
    }
    return 0
}

# 升(c,r) に岩が載っていたら落盤で落ちるか (真下が未割りの黒ダイヤか)
proc cavein_ready {c r} {
    if {$r + 1 >= 11} { return 0 }
    set j [expr {($r + 1) * 16 + $c}]
    return [expr {[ccoal $j] && ![chard $j]}]
}

# 並べ直す岩 {岩 向き 升数 採れる数}。無ければ {}
proc push_next {} {
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        set p [push_best $i]
        if {[llength $p]} { return [linsert $p 0 $i] }
    }
    return {}
}

# 守る升 `::KEEP` と、折ってはいけない支柱 `::TRIG`
#
# **真上に岩が載っている炭柱には触らない。** 落盤が `coal_crack_by_rock` で割って、
# その岩が入って採る —— つまり**落盤そのものに含まれる**ので、自分で削る手間も、
# 窓が切れる心配も要らない。削ってしまうと岩がその場で落ちて1升だけ採って終わる。
# ただし**引き金にする1本だけは残す** (全部が岩の下だと落盤を起こせない)。
proc plan_marks {} {
    global KEEP TRIG
    unset -nocomplain KEEP TRIG
    set pl [pillars_left]
    # 真上に (支柱の無い) 岩が載っている升
    array set under {}
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        lassign [lindex $::rock $i] st c r prop
        if {$st != 1 || $prop} continue
        if {$r + 1 < 11} { set under([expr {($r + 1) * 16 + $c}]) 1 }
    }
    # 引き金に使う炭柱を1本決める。真上に岩が無いものを優先する
    set trig -1 ; set free -1
    for {set j 0} {$j < 176} {incr j} {
        if {![cpillar $j] || ![lindex $::coal $j]} continue
        if {$trig < 0} { set trig $j }
        if {$free < 0 && ![info exists under($j)]} { set free $j }
    }
    if {$free >= 0} { set trig $free }
    set ::trig_pillar $trig
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        lassign [lindex $::rock $i] st c r prop
        if {$st != 1} continue                      ;# 止まっている岩だけ
        if {$prop} {
            # **引き金になる支柱は折らない** (敵を潰すために折られると連鎖が消える)。
            # **「いま落としたら何升採れるか」で判じてはいけない。** 下ごしらえの前は
            # 真下が未割りの黒ダイヤなので0と出て、守りが外れる。その隙に `crush_try` が
            # 折ってしまうと、**硬磐を採れる岩が盤面から居なくなって二度と採れない**
            # (面14。残り硬磐1個のまま時間切れを126回繰り返した。2026-12-13)。
            # 見るのは**その列に黒ダイヤが残っているか**。
            if {[col_value $c $r] > 0} { set TRIG($i) 1 }
            continue
        }
        # **もう炭柱が無いなら落盤は起きない。** 真下も普通に割って採る
        # (でないと最後の黒ダイヤが永久に残ってクリアできない)
        if {$pl == 0} continue
        if {$r + 1 >= 11} continue
        set j [expr {($r + 1) * 16 + $c}]
        if {![ccoal $j] || [chard $j]} continue
        set TRIG($i) 1
    }
    # **岩が貫いて採る升は、自分では採らない。** 岩に任せたほうが速いし、
    # 貫きは一瞬で終わるので連鎖の窓(3秒)から外れない。先に拾ってしまうと
    # 岩の取り分が減って連鎖が浅くなる (2026-12-13)
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        if {![will_fall $i]} continue
        lassign [lindex $::rock $i] st c r prop
        for {set rr [expr {$r + 1}]} {$rr < 11} {incr rr} {
            set j [expr {$rr * 16 + $c}]
            if {[rock_at $c $rr] >= 0 || [cart_at $c $rr] || [cchute $j]} break
            if {[lindex $::coal $j] != 0} {
                if {$j != $trig} { set KEEP($j) 1 }
                continue
            }
            if {![cdug $j]} break
        }
    }
}

# その升を割る/折るために立つ升。**黒ダイヤ・割れ升には立たない** (入ると採る)。
#   nobelow=1 … 真下には立たない (支柱を折るとき。真下に居ると岩は落ちない)
proc stand_for {j {nobelow 0}} {
    set c [expr {$j % 16}] ; set r [expr {$j / 16}]
    set best -1 ; set bestd $::BOT_INF
    for {set k 0} {$k < 4} {incr k} {
        set nc [expr {$c + [lindex $::DC $k]}] ; set nr [expr {$r + [lindex $::DR $k]}]
        if {![inb $nc $nr]} continue
        set n [expr {$nr * 16 + $nc}]
        if {$nobelow && $nr == $r + 1} continue
        if {[lindex $::coal $n] != 0} continue        ;# 黒ダイヤ・割れ升・硬磐
        if {[rock_at $nc $nr] >= 0} continue
        if {![bot_reach $n]} continue
        # **袋小路で振らない。** つるはしは振り切るまで18フレーム動けないので、
        # 逃げ道の無い升で振ると、寄ってきた敵をかわせない。面14 は左端の
        # 行き止まりから割ろうとして、透明化した敵2体に挟まれ続けた (2026-12-13)。
        set d [expr {[bot_d $n] + (4 - [openness $n]) * 96}]
        if {$d < $bestd} { set bestd $d ; set best $n }
    }
    return $best
}

# その升から踏み出せる向きの数 (逃げ道の本数)
proc openness {j} {
    set c [expr {$j % 16}] ; set r [expr {$j / 16}]
    set cnt 0
    for {set k 0} {$k < 4} {incr k} {
        set nc [expr {$c + [lindex $::DC $k]}] ; set nr [expr {$r + [lindex $::DR $k]}]
        if {![inb $nc $nr]} continue
        set n [expr {$nr * 16 + $nc}]
        if {[ccoal $n]} continue                 ;# 未割りの黒ダイヤ・硬磐は通れない
        if {[rock_at $nc $nr] >= 0} continue
        incr cnt
    }
    return $cnt
}

# その升の目標耐久 (炭柱は1で止める)
proc crack_goal {j} { expr {[cpillar $j] ? 1 : 0} }

# その升を割るために立てる隣升があるか。
#
# **これが無い升を「やることがある」と数えてはいけない。** 盤の隅の黒ダイヤは
# 四方が黒ダイヤで囲まれていて立つ場所が無いことがある (面3の(15,10))。そこを
# 段取りが掴んだまま進めなくなると、**その場に突っ立ったまま敵に捕まる**。
# 2026-12-12 の通しは、これで面3 を400回やり直して力尽きた。
# (距離は見ない。値段を組む前に呼ぶので `bot_d` はまだ無い)
proc stand_any {j} {
    set c [expr {$j % 16}] ; set r [expr {$j / 16}]
    for {set k 0} {$k < 4} {incr k} {
        set nc [expr {$c + [lindex $::DC $k]}] ; set nr [expr {$r + [lindex $::DR $k]}]
        if {![inb $nc $nr]} continue
        set n [expr {$nr * 16 + $nc}]
        if {[lindex $::coal $n] != 0} continue
        if {[rock_at $nc $nr] >= 0} continue
        return 1
    }
    return 0
}

# まだ割るものが残っているか (値段を組む前に決めるので距離は使わない)
proc prep_left {} {
    for {set j 0} {$j < 176} {incr j} {
        set v [lindex $::coal $j]
        if {$v == 0 || $v == 255 || $v == 254} continue
        if {[info exists ::KEEP($j)]} continue
        if {$v > [crack_goal $j] && [stand_any $j]} { return 1 }
    }
    if {[prop_prep_left]} { return 1 }        ;# 落盤より先に折る支柱
    if {[fall_todo_left crack]} { return 1 }   ;# 支柱付きの岩の真下
    return [dig_left]      ;# 隙間の掘り残しも「下ごしらえ」のうち
}

# 引き金が残っているか
proc trig_left {} {
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        lassign [lindex $::rock $i] st c r prop
        if {$st == 1 && $prop && [fall_take $i] > 0 && [fall_ready $i]
            && [stand_any [expr {$r * 16 + $c}]]} {
            return 1
        }
    }
    for {set j 0} {$j < 176} {incr j} {
        if {[cpillar $j] && [lindex $::coal $j] == 1 && [stand_any $j]} { return 1 }
    }
    return 0
}

proc phase_now {} {
    # **並べるのが先。** 岩を動かしてから `::KEEP` が決まるし、寄せ先の列を
    # 先に割ってしまうと、載せた岩がその場で落ちて1升だけ採って終わる
    if {[llength [push_next]]} { return push }
    if {[prep_left]} { return prep }
    if {[trig_left]} { return trigger }
    return harvest
}

# 下ごしらえの次の一手 {升 目標耐久}。無ければ {}
proc prep_next {} {
    set best {} ; set bestd $::BOT_INF
    for {set j 0} {$j < 176} {incr j} {
        set v [lindex $::coal $j]
        if {$v == 0 || $v == 255 || $v == 254} continue
        if {[info exists ::KEEP($j)]} continue
        set g [crack_goal $j]
        if {$v <= $g} continue
        set s [stand_for $j]
        if {$s < 0} continue
        if {[bot_d $s] < $bestd} { set bestd [bot_d $s] ; set best [list $j $g] }
    }
    return $best
}

# 引き金の次の一手 {種類 升}。無ければ {}
#   prop   … 支柱を折る
#   pillar … 耐久1の炭柱をもう1発 → 落盤
proc trigger_next {} {
    set best {} ; set bestd $::BOT_INF
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        lassign [lindex $::rock $i] st c r prop
        if {$st != 1 || !$prop} continue
        if {[fall_take $i] <= 0 || ![fall_ready $i]} continue
        set j [expr {$r * 16 + $c}]
        set s [stand_for $j 1]
        if {$s < 0} continue
        if {[bot_d $s] < $bestd} { set bestd [bot_d $s] ; set best [list prop $j] }
    }
    for {set j 0} {$j < 176} {incr j} {
        if {![cpillar $j] || [lindex $::coal $j] != 1} continue
        set s [stand_for $j]
        if {$s < 0} continue
        if {[bot_d $s] < $bestd} { set bestd [bot_d $s] ; set best [list pillar $j] }
    }
    return $best
}

# 収穫: いちばん近い割れ升。無ければ -1
proc harvest_next {} {
    set best -1 ; set bestd $::BOT_INF
    for {set j 0} {$j < 176} {incr j} {
        if {![ccracked $j]} continue
        if {[bot_d $j] < $bestd} { set bestd [bot_d $j] ; set best $j }
    }
    return $best
}

# ---- 1升ぶんの判断 (sim.c の bot_smart + 上の段取り) ----
set ::last_task ""     ;# 直前に書いた段取りの一手 (ログを重ねないため)
set ::held -1          ;# 押し続けている向き (-1 = 何も押さない)
set ::want_pick 0      ;# つるはしを振りたい (敵をよろけさせる。溜め打ち)
set ::pick_j -1        ;# 割る/折る狙いの升 (単発で振る)
set ::tapwait 0
set ::phase prep
set ::rmoving 0
set ::bomb_k -1        ;# 投げる向き
set ::bomb_t 0         ;# B を押しているフレーム数
set ::bomb_cool 0

# **面ごとに下見を1行書く。** 「どの升を岩に残したか」「どれを引き金にするか」が
# 見えないと、連鎖が短かったときに段取りのどこが崩れたのか分からない。
set ::plan_sig ""
set ::idle_at ""
proc plan_log {} {
    set ks {}
    foreach j [lsort -integer [array names ::KEEP]] {
        lappend ks "([expr {$j % 16}],[expr {$j / 16}])"
    }
    set t $::trig_pillar
    set ts [expr {$t < 0 ? "無し" : "([expr {$t % 16}],[expr {$t / 16}])"}]
    set sig "$::stage|$ts|$ks"
    if {$::plan_sig eq $sig} return
    set ::plan_sig $sig
    # 岩の居場所も一緒に出す (守る升が変わったのは岩が動いたからのことが多い)
    set rs {}
    for {set i 0} {$i < $::ROCK_MAX} {incr i} {
        lassign [lindex $::rock $i] st c r prop
        if {$st == 0} continue
        lappend rs "$i:($c,$r)[expr {$prop ? "支" : ""}][expr {$st != 1 ? "動" : ""}]"
    }
    trs_log "下見 面$::stage 黒ダイヤ$::coal_left 引き金$ts 岩に残す升$ks 岩$rs"
}

proc task_log {kind j} {
    if {$::last_task eq "$kind $j"} return
    set ::last_task "$kind $j"
    trs_log "段取り($::phase) $kind 升([expr {$j % 16}],[expr {$j / 16}]) 面$::stage"
}

proc decide {} {
    set pc [expr {$::px >> 4}] ; set pr [expr {$::py >> 4}]
    set me [expr {$pr * 16 + $pc}]
    read_board                 ;# 盤面は判断のときだけ読む (毎フレームだと重い)
    prep_board
    set ::want_pick 0 ; set ::pick_j -1
    plan_marks                 ;# **値段を組む前に** (守る升を重くする)
    set ::rmoving [rocks_moving]
    set ::phase [phase_now]
    plan_log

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

    # 岩で潰す (引き金でない支柱を折れば落ちる岩の落ち先に敵が居るときだけ)
    set cr [crush_try $pc $pr]
    if {[llength $cr]} {
        lassign $cr k pick
        set ::held $k ; set ::want_pick $pick
        return
    }

    # 目標: 着いたときの体温の見積もりで風呂へ立つ
    set target -1
    if {$::bath_on} {
        set bc [expr {$::bath_r * 16 + $::bath_c}]
        if {[bot_reach $bc] && $::temp + $::BH($bc) + $::BOT_SLACK >= $::TEMP_MAX} {
            set target $bc
        }
    }

    # **段取りは上から順に試す。** その段取りで手が無ければ (立つ升へ行けない等)
    # 次へ落ちる。止まってしまうと時間切れで巻き戻るだけなので、必ず何かをする。
    if {$target < 0 && $::phase eq "push"} {
        set p [push_next]
        if {[llength $p]} {
            lassign $p i dx n yld
            lassign [lindex $::rock $i] st c r prop
            set from [expr {$r * 16 + $c - $dx}]      ;# 岩の反対側に立って歩く
            if {$me == $from} {
                set ::held [expr {$dx < 0 ? 1 : 3}]   ;# 1=左 3=右
                task_log "押す(${n}升→採$yld)" [expr {$r * 16 + $c}]
                return
            }
            if {[inb [expr {$c - $dx}] $r] && [bot_reach $from]} { set target $from }
        }
    }

    # 割る/折るの一手。立てなければ {} を返して次の段取りへ落とす
    if {$target < 0} {
        set t [prep_next]
        if {[llength $t]} {
            lassign $t j g
            set s [stand_for $j]
            if {$s == $me} {
                set k [dir_to $pc $pr $j]
                if {$k >= 0} {
                    set ::held $k ; set ::pick_j $j
                    task_log "割る(→$g)" $j
                    return
                }
            } elseif {$s >= 0} {
                set target $s
            }
        }
    }

    # **支柱を折るのは引き金ではなく下ごしらえ。**
    #
    # 真下が未割りの黒ダイヤなら、支柱を折っても岩は落ちない（支柱が無くても
    # 静止した岩は黒ダイヤに支えられる。`supported()`）。そして落盤は
    # **止まっている岩すべての真下を割る**（`rock_collapse`。支柱付きの岩の
    # 真下も割っている）。だから**落盤より先に折っておけば、その岩も落盤に
    # 加わって全部が同時に落ちる = 1本の連鎖になる。**
    #
    # 「折る＝落とす操作」だと思い込んでいて、折る前に真下を自分で割る手を
    # 入れていた。それだと岩が落盤と別口で落ちて、連鎖が分かれる
    # （面2。作者の指摘、2026-12-13）。
    if {$target < 0} {
        set t [prop_prep_next]
        if {[llength $t]} {
            lassign $t j
            set s2 [stand_for $j 1]
            if {$s2 == $me} {
                set k [dir_to $pc $pr $j]
                if {$k >= 0} {
                    set ::held $k ; set ::pick_j $j
                    task_log 支柱を折る $j
                    return
                }
            } elseif {$s2 >= 0} {
                set target $s2 ; task_log 支柱を折る $j
            }
        }
    }

    # 落盤が使えないときだけ、支柱付きの岩の**真下を自分で割る**
    if {$target < 0} {
        set j [fall_todo_next crack]
        if {$j >= 0} {
            set st2 [stand_for $j]
            if {$st2 == $me} {
                set k [dir_to $pc $pr $j]
                if {$k >= 0} {
                    set ::held $k ; set ::pick_j $j
                    task_log 真下を割る $j
                    return
                }
            } elseif {$st2 >= 0} {
                set target $st2 ; task_log 真下を割る $j
            }
        }
    }

    # 鉱脈の隙間を掘る (入って掘るので、目標はその升そのもの)
    if {$target < 0} {
        set j [dig_next]
        if {$j >= 0} { set target $j ; task_log 掘る $j }
    }

    # **引き金は下ごしらえが済んでから。** ここで `prep_left` を見るのは、
    # 上の `prep_next` が「いま立てない」だけで {} を返すことがあるから。
    # 引き金は取り返しがつかないので、そこへ落ちてはいけない。
    if {$target < 0 && ![prep_left]} {
        set t [trigger_next]
        if {[llength $t]} {
            lassign $t kind j
            set s [stand_for $j [expr {$kind eq "prop"}]]
            if {$s == $me} {
                set k [dir_to $pc $pr $j]
                if {$k >= 0} {
                    set ::held $k ; set ::pick_j $j
                    task_log $kind $j
                    return
                }
            } elseif {$s >= 0} {
                set target $s
            }
        }
    }

    # **岩が落ちている間は拾わない。** 貫く先を先に拾うと連鎖が短くなる
    if {$target < 0 && !$::rmoving} {
        set target [harvest_next]
        if {$target >= 0} { task_log 収穫 $target }
    }

    # **逃げ道**: 段取りが全部詰まったら、残っている黒ダイヤを普通に掘る。
    # (硬磐しか残っていないときは手が無い)
    if {$target < 0 && !$::rmoving} {
        set bestd $::BOT_INF
        for {set i 0} {$i < 176} {incr i} {
            if {![lindex $::coal $i] || [chard $i]} continue
            if {[bot_d $i] < $bestd} { set bestd [bot_d $i] ; set target $i }
        }
        if {$target >= 0} {
            set s [stand_for $target]
            if {$s == $me} {
                set k [dir_to $pc $pr $target]
                if {$k >= 0} {
                    set ::held $k ; set ::pick_j $target
                    task_log 手掘り $target
                    return
                }
            } elseif {$s >= 0} {
                set target $s
            }
        }
    }

    # **やることが無くても突っ立たない。** 立ち止まると敵が寄ってきて必ず死ぬ。
    # 面3でこれを400回繰り返して力尽きた (2026-12-12)。いちばん安全な隣へ逃げる。
    if {$target < 0} {
        set bk -1 ; set bs -1
        for {set k 0} {$k < 4} {incr k} {
            set nc [expr {$pc + [lindex $::DC $k]}] ; set nr [expr {$pr + [lindex $::DR $k]}]
            if {![can_step $nc $nr]} continue
            set d [lindex $::threat [expr {$nr * 16 + $nc}]]
            if {$d > $bs} { set bs $d ; set bk $k }
        }
        if {$::idle_at ne "$::stage $::coal_left"} {
            set ::idle_at "$::stage $::coal_left"
            # **何が残っているのかを書く。** 「手が無い」だけでは、割れないのか
            # 立てないのか岩待ちなのか分からない (面14 で残り1個のまま
            # 時間切れを繰り返した。2026-12-13)
            set rest {}
            for {set j 0} {$j < 176} {incr j} {
                if {![lindex $::coal $j]} continue
                set tag ""
                if {[chard $j]} { append tag "硬" }
                if {[cpillar $j]} { append tag "柱" }
                if {[ccracked $j]} { append tag "割" }
                if {[info exists ::KEEP($j)]} { append tag "残" }
                if {![stand_any $j]} { append tag "立×" }
                lappend rest "([expr {$j % 16}],[expr {$j / 16}])$tag"
            }
            trs_log "やることが無い 面$::stage ($::phase) 残り:$rest"
        }
        set ::held $bk
        return
    }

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
# つるはし (スペース) は**毎フレーム**決める。**狙った升 (`::pick_j`) を向いている
# ときだけ、1フレーム押して離す** = 威力1の単発。
#
# 移植元は「向いている先が黒ダイヤなら押し続け、溜まったら離す」(溜め打ち) だが、
# 最大連鎖の段取りでは2つとも都合が悪い。
#
#   - 手当たりに振ると、通りがかりに割って**そのまま入って採ってしまう**
#   - 溜め打ちは**炭柱を耐久1で止められない** (威力3で0まで行って落盤が起きる)。
#     しかも1ダメージ26フレームで、単発の18フレームより遅い (発熱は同じ)
#
# 敵をよろけさせるための空振り (`::want_pick`) だけは溜め打ちのまま
# (段数ぶん深くよろけるので、逃げ切るには強いほうがよい)。
proc on_frame {} {
    # 連鎖の記録は `scenes.tcl` の `chain_watch` が持つ (どのモードでも数えるため)
    if {$::state != $::ST_PLAY || $::dead} {
        set ::held -1 ; set ::bomb_t 0
        return {}
    }
    if {$::bomb_cool > 0} { incr ::bomb_cool -1 }
    # 升の境目でだけ決め直す
    if {!($::px & 15) && !($::py & 15)} {
        decide
    }
    set keys {}
    if {$::held >= 0} { lappend keys [lindex $::DKEY $::held] }
    # 狙った升を向いているか (いま押している向きの隣)
    set hit 0
    if {$::pick_j >= 0 && $::held >= 0} {
        set nc [expr {($::px >> 4) + [lindex $::DC $::held]}]
        set nr [expr {($::py >> 4) + [lindex $::DR $::held]}]
        if {[inb $nc $nr] && $nr * 16 + $nc == $::pick_j} { set hit 1 }
    }
    if {$::tapwait > 0} { incr ::tapwait -1 }
    if {$::want_pick} {
        if {$::swing_pow < $::CHARGE_MAX} { lappend keys SPACE }   ;# よろけ狙いは溜め打ち
    } elseif {$hit && $::tapwait <= 0} {
        lappend keys SPACE                 ;# 1フレームだけ = 威力1の単発
        set ::tapwait 20                   ;# 振り切るまで18フレーム。少し余裕を取る
    }
    if {$::bomb_t > 0} {
        incr ::bomb_t -1
        lappend keys B
    }
    return $keys
}
