# クロダイヤの「確かめること」(TurboRShowcase のアダプタ。任意)。
#
#   trshow audit ~/work/SakiyamaBlast fullplay
#
# 通しのリプレイを**巻き戻しなしで**流して数える。探索の間は巻き戻しで
# 何度も死んでいるが、**残ったリプレイには1回も死が無いはず**なので、
# それがここで分かる (出るようなら、録る前に気づける)。

set ::AU_stage 0
set ::AU_t0 0
set ::AU_combo 0
set ::AU_deaths 0
set ::AU_rows {}
set ::AU_seen_end 0
set ::AU_temp_max 0

proc audit_frame {} {
    # 面が変わったら、前の面の行を締める
    if {$::state == $::ST_PLAY && $::stage != $::AU_stage} {
        au_close
        set ::AU_stage $::stage
        set ::AU_t0 [machine_info time]
        set ::AU_combo 0
        set ::AU_temp_max 0
    }
    # `chain_watch`(scenes.tcl) の値を使う。最後の1升ぶんの補正が入っている
    if {$::best_combo > $::AU_combo} { set ::AU_combo $::best_combo }
    if {$::temp > $::AU_temp_max} { set ::AU_temp_max $::temp }
    # **遊んでいる最中だけ数える。** MSX が起動する前は RAM がゴミなので、
    # `dead` もでたらめな値を持っている (それを死として1回数えていた)。
    if {($::state == $::ST_PLAY || $::state == $::ST_MISS)
        && $::dead && !$::was_dead} {
        incr ::AU_deaths
        trs_log "AUDIT 死 面$::stage 理由[dead_why] (リプレイに死が残っている)"
    }
    if {$::state == $::ST_ENDPIC || $::state == $::ST_ENDING} { set ::AU_seen_end 1 }
}

proc au_close {} {
    if {!$::AU_stage} return
    lappend ::AU_rows [list $::AU_stage \
                            [format %.1f [expr {[machine_info time] - $::AU_t0}]] \
                            $::AU_combo $::AU_temp_max $::lives]
}

proc au_score {} {
    binary scan [rdblk [sym score_d] 6] cu* d
    set s ""
    foreach x $d { append s $x }
    return $s
}

proc audit_summary {} {
    au_close
    trs_log "AUDIT ---- 通しの中身 ----"
    trs_log "AUDIT 面 | 秒 | 最長連鎖 | 最高体温 | 残機"
    set best 0
    foreach r $::AU_rows {
        lassign $r st sec cb tp lv
        trs_log "AUDIT $st | $sec | $cb | $tp | $lv"
        if {$cb > $best} { set best $cb }
    }
    trs_log "AUDIT 面の数=[llength $::AU_rows] 最長連鎖=$best 死=$::AU_deaths エンディング=$::AU_seen_end 得点=[au_score]"
    if {$::AU_deaths} { trs_log "AUDIT 注意: リプレイに死が $::AU_deaths 回残っている" }
    if {!$::AU_seen_end} { trs_log "AUDIT 注意: エンディングまで行っていない" }
}
