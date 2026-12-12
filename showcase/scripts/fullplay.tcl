# fullplay — MSX の起動からタイトル、表面の15面を通してエンディングまで。
#
#   trshow run ~/work/SakiyamaBlast fullplay
#
# 調べもの用 (録画には使わない):
#   --set start=<面>   その面から始める (コンフィグの `cfg_start_stage` に書く)
#   --set lives=<数>   残機
#   --set stop=<面>    その面をクリアしたら終える
#
# **裏面へは進まない。** エンドロールでスペースを押すと `loop_n` が立って
# タイトルへ戻る作りなので、押さずにロールを見せ切って終える。

proc script_main {} {
    trs_chapter "起動とタイトル"
    # MSX の起動 → タイトル
    trs_wait_until {$::state == $::ST_TITLE} 90
    if {[info exists ::ARG(start)] && $::ARG(start) > 1} {
        wr8 [sym cfg_start_stage] $::ARG(start)
        trs_log "調べもの: 面 $::ARG(start) から始める"
    }
    if {[info exists ::ARG(lives)]} {
        wr8 [sym cfg_lives] $::ARG(lives)
        trs_log "調べもの: 残機 $::ARG(lives)"
    }
    # タイトルの曲と汽笛を聞かせる (一枚絵も見せる)
    trs_hold_for 14
    trs_tap SPACE
    trs_wait_until {$::state == $::ST_PLAY} 60

    trs_autoplay 1
    set cur 0
    set stop [expr {[info exists ::ARG(stop)] ? $::ARG(stop) : 0}]
    while 1 {
        if {$::state == $::ST_ENDPIC || $::state == $::ST_ENDING} break
        if {$::state == $::ST_PLAY && $::stage != $cur} {
            set cur $::stage
            trs_chapter "第[act_of $cur]坑 面$cur"
            trs_log "面 $cur へ 残機$::lives 体温$::temp ストック$::stock 黒ダイヤ$::coal_left"
        }
        if {$stop && $::state == $::ST_CLEAR && $::stage >= $stop} {
            trs_autoplay 0
            trs_log "調べもの: 面 $stop をクリアしたので終える"
            trs_hold_for 4
            trs_fade_out 4          ;# 1面だけの試し撮りも、終わりを締めておく
            trs_hold_for 2
            return
        }
        yield
    }
    trs_autoplay 0

    # ---- エンディング ----
    # 一枚絵 (ENDPIC) は押さずに置いておくと 20秒でロールへ移る。動画では
    # 絵を数秒見せてから進めたいので、少し待ってから1回だけ押す。
    trs_chapter "エンディング"
    trs_wait_until {$::state == $::ST_ENDPIC} 30
    trs_hold_for 6
    trs_tap SPACE
    trs_wait_until {$::state == $::ST_ENDING} 30
    trs_chapter "エンドロール"
    # ロールが止まるまで待つ (`roll_px` が増えなくなったら終わり)
    set last -1
    set still 0
    while {$still < 180} {
        set p [rd16 [osym x roll_px]]
        if {$p == $last} { incr still } else { set still 0 ; set last $p }
        yield
    }
    trs_log "エンドロールが止まった (roll_px=$last)"
    trs_hold_for 2
    trs_fade_out 4
    trs_hold_for 5
}
