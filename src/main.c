/*
 * SakiyamaBlast - 先山＋発破 / 常磐炭鉱ダイナマイト堀り
 *
 * 仕様の正は DESIGN.md、Mr. Do! 由来の挙動の根拠は docs/MRDO_RESEARCH.md。
 */
#include "msx.h"
#include "vdp.h"
#include "sprite.h"
#include "game.h"
#include "text.h"
#include "sound.h"
#include "art.h"
#include "config.h"
#include "haze.h"
#include "palette.h"   /* tools/palette.py から自動生成 */

#define ST_TITLE 0
#define ST_START 1        /* 面を描き切って "STAGE n START" を出している間 */
#define ST_PLAY  2
#define ST_CLEAR 3        /* クリア。自機も敵もその場で停止しファンファーレ */
#define ST_CONFIG 4       /* 隠しコンフィグ (タイトルで 上上下下左右左右BA) */
#define ST_ENDING 5       /* エンディング */
#define ST_MISS   6       /* ミス。短いジングルの間、画面をその場で止める */
#define ST_OVER   7       /* ゲームオーバー */
#define ST_STUCK  8       /* 詰み。巻き戻した旨を出してキー待ち (goto_stuck) */
#define ST_ENDPIC 9       /* エンディングの一枚絵。キー待ちでロールへ進む */

/* **一枚絵で止まったままにしない。** 画面に案内を出していないので
   (絵の上に字を乗せると、絵のパレットから色を選ぶことになり、明度が読めない)、
   押さなくても 20秒で勝手にロールへ進む。押せばすぐ進む。 */
#define ENDPIC_HOLD 1200

#define START_HOLD  60    /* 開始表示を出しておくフレーム数 (1秒) */
#define MSG_ROW     5     /* 開始表示を出すセル行 */

static uint8_t state;
static uint16_t endpic_t;           /* 一枚絵を出しているフレーム数 */
static uint8_t player_pat = 0xFF;   /* いま出している自機の絵 (変化時だけ色表を書く) */
static uint8_t prev_trig;
uint16_t frame_n;                 /* 実フレーム数。速度計測用 (1フレーム1増) */
/* **0 = 表 (1周目) / 1以上 = 裏 (2周目以降)。**
   裏面の規則は各所がこれを見て切り替える (持ち時間・敵・湧水・水風呂・ガス)。
   15面をクリアするとエンディングのあと 1 になり、タイトルに `URAMEN` が出る。
   隠しコンフィグの `URAMEN` でも最初から 1 にできる。 */
uint8_t loop_n;
static uint8_t timer;
static uint8_t msg_c0, msg_c1;    /* 開始表示が占めたセル列 (消すとき使う) */
static char    msg[16];

/* 垂直帰線待ち。
   「次に JIFFY が変わるまで待つ」だけにすると、1フレームの処理が 16.7ms を
   わずかでも超えたときに次の次まで待ってしまい、60fps から 30fps へ一気に半減する
   (移動は1フレーム1pxなので、そのまま速度が半分になる)。
   既に遅れている場合は待たずに進めることで、落ち方をなだらかにする。 */
static uint8_t last_j;

/* 陽炎を出しているか。しきい値の上で出たり消えたりしないよう、
   入るときと切るときで体温のしきい値を変えてある。 */
static uint8_t haze_on;

/*
 * **計測用の画面表示。** 1 にすると盤面の一番上に `CPU R8D FPS 55 HZ 1` を出し、
 * H キーで陽炎を強制、C キーで CPU モード (Z80 <-> R800 DRAM) を切り替えられる。
 * turbo R の実機で fps を見るためのもので、出荷する ROM では 0 にしておく。
 */
#define DEBUG_HUD 0

#if DEBUG_HUD
static uint8_t dbg_j0, dbg_fps, dbg_hkey, dbg_ckey, dbg_force;
static uint16_t dbg_f0;

static void dbg_draw(void)
{
    char buf[24];
    uint8_t n = 0, m;
    if ((uint8_t)(JIFFY - dbg_j0) < 60) {
        return;                      /* 1秒たっていない */
    }
    dbg_j0 = JIFFY;
    dbg_fps = (uint8_t)(frame_n - dbg_f0);
    dbg_f0 = frame_n;
    buf[n++] = 'C'; buf[n++] = 'P'; buf[n++] = 'U'; buf[n++] = ' ';
    m = (uint8_t)((msxver() >= 3) ? (getcpu() & 3) : 0);
    buf[n++] = (uint8_t)((m == 0) ? 'Z' : 'R');
    buf[n++] = (uint8_t)((m == 0) ? '8' : '8');
    buf[n++] = (uint8_t)((m == 0) ? '0' : (m == 1) ? 'R' : 'D');
    buf[n++] = ' ';
    buf[n++] = 'F'; buf[n++] = 'P'; buf[n++] = 'S'; buf[n++] = ' ';
    n = (uint8_t)(n + text_u8(&buf[n], dbg_fps));
    buf[n++] = ' ';
    buf[n++] = 'H'; buf[n++] = 'Z'; buf[n++] = ' ';
    buf[n++] = (uint8_t)(haze_n ? '1' : '0');
    buf[n] = 0;
    text_draw(0, 0, buf, COL_WHITE, COL_TUNNEL, 1);
}
#endif

/* 前回からいくつ垂直帰線を跨いだか。1 なら 60fps が出ている。 */
static uint8_t frames_passed;

static void wait_vsync(void)
{
    uint8_t j;
    while (JIFFY == last_j) {
        /* まだ次のフレームが来ていない */
    }
    j = JIFFY;
    frames_passed = (uint8_t)(j - last_j);
    if (frames_passed > 4) {
        frames_passed = 4;          /* 面の組み立てなど長い停止のあとは追いつかない */
    }
    last_j = j;
}

/*
 * 音を実時間に合わせる。
 *
 * snd_tick() をループ1周に1回だけ呼ぶと、**処理落ちがそのまま曲のテンポになる。**
 * 実測で、掘っている間は 43回/秒 しか回らず、曲が 72% の速さで鳴っていた。
 * 跨いだフレーム数だけ回して実時間に追いつかせる。
 */
static void snd_catch_up(void)
{
    uint8_t i;
    for (i = 0; i < frames_passed; i++) {
        snd_tick();
        opll_tick();   /* 叩いた FM のリズムを少し後で落とす */
    }
}

/* A ボタン (スペース / ジョイスティックのトリガA) の立ち上がり。
   ゲーム中はつるはし、タイトルやコンフィグでは決定に使う。 */
static uint8_t fire_pressed(void)
{
    uint8_t t = (uint8_t)(gttrig(0) || gttrig(1));
    uint8_t edge = (uint8_t)(t && !prev_trig);
    prev_trig = t;
    return edge;
}

/* B ボタン (キーボードの B / ジョイスティック1のトリガB) の立ち上がり。ダイナマイトを投げる。
   キーマトリクスの行2は下位から : ` , . / _ A B なので、B はビット7。 */
static uint8_t prev_trig_b;
static uint8_t throw_pressed(void)
{
    uint8_t t = (uint8_t)(gttrig(3) || !(snsmat(2) & 0x80));
    uint8_t edge = (uint8_t)(t && !prev_trig_b);
    prev_trig_b = t;
    return edge;
}

/* --- 一時停止 (F1) --- */

/* **PAUSE は盤面の真ん中へ出す。** 倍角5文字 = 80x16画素なので、横は
   (256-80)/2 = 88 (`text_draw` の x は偶数でなければならない)、縦は中央の
   行5 (80〜95画素) にちょうど収まる。横 88〜167画素は列5〜10 にかかる。
   疑似ボールドは字形の8ビットの中で太らせるので、右隣の升へはみ出さない。 */
#define PAUSE_X   88
#define PAUSE_Y   80
#define PAUSE_C0  5
#define PAUSE_C1  10
#define PAUSE_R   5

/* F1 はキーマトリクスの行6 bit5 (行6は bit0 から SHIFT CTRL GRAPH CAPS KANA
   F1 F2 F3)。押されているビットが 0 になる。 */
static uint8_t f1_down(void)
{
    return (uint8_t)((snsmat(6) & 0x20) ? 0 : 1);
}

/*
 * F1 で止める。**本体のポーズキーには頼らない。**
 *
 * **止めるのは更新だけで、曲は流し続ける** (作者の指定)。`snd_catch_up()` を
 * 呼ばないと PSG と FM が止めた瞬間の和音を鳴らし続ける。**連鎖の途中でも
 * 止められてよい** (同じ指定) ので、`combo_t` も体温も止まったままにする。
 *
 * **陽炎 (`haze_tick`) は呼ばない。** 呼ばずに置くと最後に計算したずらしの表が
 * そのまま割り込みに使われるので、画面は F1 を押したフレームの見た目で止まる。
 * ここで `haze_tick(0)` を呼ぶと IE1 を落とすが、**IE1 は PCM と共有**している
 * ので、太鼓や掛け声が鳴っている最中だと割り込みが止まって `pcm_play` が
 * 0 に戻らなくなる。触らないのがいちばん安い。
 *
 * **持ち越す変数を作らない。** 0xC000- は1バイトも空いていないので、
 * 押し下げの段階はローカルで持ち、離す→押す→離すを待ち切ってから戻る。
 */
static void pause_hold(void)
{
    uint8_t n = 0;      /* 偶数 = 離すのを待つ / 奇数 = 押されるのを待つ */
    int8_t  c;
    /* **音を先に出す。** 文字を描くのに1フレーム近くかかるので、あとに回すと
       「押してから鳴るまでの間」が耳に付く。曲は止めている間も流れ続けるので、
       この音はその上に重なって鳴る。 */
    snd_sfx(SFX_PAUSE);
    text_draw(PAUSE_X, PAUSE_Y, "PAUSE", COL_WHITE, COL_TUNNEL, 2);
    while (n < 3) {
        wait_vsync();
        snd_catch_up();
        if (f1_down() == (uint8_t)(n & 1)) {
            n++;
        }
    }
    /* 文字を消す = 覆った升を描き直す (`score_popup()` の片付けと同じ型)。 */
    for (c = PAUSE_C0; c <= PAUSE_C1; c++) {
        field_redraw_cell(c, PAUSE_R);
    }
    player_carve();
}

/* 坑内の色。1枚絵 (タイトル・エンディング) がパレットを上書きするので、
   面を組む前とロールへ移るときに必ず焼き直す。**`ending.c` からも呼ぶ**ので
   static にしない (宣言は `game.h`)。 */
void set_game_palette(void)
{
    uint8_t i;
    /* 色の値は tools/palette.py が正。build/palette.h はそこから自動生成される。
       **0番も焼き直す。** 背景色レジスタ (R#7) が指す色でもあるので、1枚絵の
       パレットが残ると画面の縁がその色のままになる (裏の絵では灰色だった)。 */
    for (i = 0; i < 16; i++) {
        vdp_set_palette(i, game_palette[i][0], game_palette[i][1], game_palette[i][2]);
    }
}

/* 面の中央に文字を出す。フォントは本体 BIOS のものを使う。 */
static void show_msg(const char *t, uint8_t n, uint8_t col)
{
    uint16_t x = (uint16_t)((256 - (uint16_t)n * 16) >> 1) & 0xFFFE;
    text_draw(x, MSG_ROW * CELL, t, col, COL_TUNNEL, 2);
    msg_c0 = (uint8_t)(x >> 4);
    msg_c1 = (uint8_t)((x + (uint16_t)n * 16 - 1) >> 4);
}

/* 中央に2行目を出す。**消す範囲は憶えない** —— これを使うのは詰みの表示だけで、
   そのあとは必ず面を組み直すか、ゲームオーバーへ行くので画面ごと描き替わる。 */
static void show_msg2(const char *t, uint8_t n, uint8_t col)
{
    uint16_t x = (uint16_t)((256 - (uint16_t)n * 16) >> 1) & 0xFFFE;
    text_draw(x, (uint16_t)((MSG_ROW + 2) * CELL), t, col, COL_TUNNEL, 2);
}

/* 何かキーが押されているか。**行0〜10 のどれかに押下 (0) があれば真。**
   詰みの表示を消すのに使う。特定のキーにしないのは、止まった理由が
   プレイヤーの手順ではなく盤面なので、押し直しを探させる筋合いが無いから。 */
static uint8_t any_key(void)
{
    uint8_t r;
    for (r = 0; r < 11; r++) {
        if (snsmat(r) != 0xFF) {
            return 1;
        }
    }
    return 0;
}

/*
 * 面の開始表示「第 n 坑 m 番方」。
 *
 * **15面を「3面で1日、3日ごとに1つ深い坑」に区切る。** 史実では坑内は一番方・
 * 二番方・三番方の3交代で24時間動き、常磐の炭層は海側へ傾斜していて深いほど
 * 条件が悪かった (docs/HISTORY.md §5.3・§6)。以前の表示は「第 n 階層 開始」で、
 * 面番号をそのまま出していただけだった。
 *
 * 漢字は自前の 16x16 (src/kanji.c)。全体を中央へ寄せるため先に横幅を数える。
 * 坑の番号 (1〜5) と番方 (1〜3) はどちらも一桁なので、漢数字は1字で足りる。
 */
static void show_stage_msg(void)
{
    uint8_t act = STAGE_ACT(stage), shift = STAGE_SHIFT(stage);
    uint16_t y = MSG_ROW * CELL;
    uint16_t w = 16 * 8;                      /* 第n坑 + 空き1字 + m番方 = 8字ぶん */
    uint16_t x = (uint16_t)(((256 - w) >> 1) & 0xFFFE);

    msg_c0 = (uint8_t)(x >> 4);
    kanji_draw(x, y, KJ_DAI, COL_WHITE, COL_TUNNEL);                   x += 16;
    kanji_draw(x, y, (uint8_t)(KJ_NUM + act - 1), COL_FUSE, COL_TUNNEL); x += 16;
    kanji_draw(x, y, KJ_KOU, COL_WHITE, COL_TUNNEL);                   x += 32;  /* 1字ぶん空ける */
    kanji_draw(x, y, (uint8_t)(KJ_NUM + shift - 1), COL_FUSE, COL_TUNNEL); x += 16;
    kanji_draw(x, y, KJ_BAN, COL_WHITE, COL_TUNNEL);                   x += 16;
    kanji_draw(x, y, KJ_HOU, COL_WHITE, COL_TUNNEL);                   x += 16;

    /* 消す範囲 (升単位)。show_msg と同じ約束。 */
    msg_c1 = (uint8_t)((x - 1) >> 4);
}

static void hide_stage_msg(void)
{
    uint8_t c;
    for (c = msg_c0; c <= msg_c1 && c < COLS; c++) {
        field_redraw_cell((int8_t)c, (int8_t)MSG_ROW);
    }
    player_carve();          /* 表示が自機の掘り跡に掛かっていた場合に備えて */
}

/* 面クリア時に得点を入れた本数。ストックは次の面へ持ち越すので、これを憶えて
   おかないと同じ1本に毎面ボーナスが入ってしまう。1本につき1回だけ入れる。 */
static uint8_t scored_stock;

/*
 * **面に入ったときの控え** (詰みのやり直しに使う。2026-11-08)。
 *
 * 詰み (盤面がもう採り切れない状態) は普通のミスと扱いを分ける。普通のミスは
 * `player_respawn()` で**自機だけ**戻す ―― 盤面はそのままなので、割った黒ダイヤも
 * 落とした岩もそこに残る。**詰みでそれをやると意味が無い**（岩を失った盤面へ
 * 戻るだけなので、残機を1つずつオーバーヒートで溶かすしかなくなる）。
 *
 * そこで**面に来る前の状態へ丸ごと戻す**: 盤面は `start_stage()` が組み直し、
 * 点と火薬はここの控えから戻す。残機だけは減る (作者の判断、2026-11-08)。
 *
 * 控えるのは `start_stage()` の頭。あそこは**面が新しく始まるときだけ**走る
 * (`new_game` / `next_stage` / 詰みのやり直し) ので、普通のミスでは上書きされない。
 */
static uint8_t sv_score[SCORE_DIGITS];
static uint8_t sv_stock;
static uint8_t sv_scored;
/* 詰みの表示を消してよいか。**詰んだ瞬間はまだキーを押している**ので、
   そのまま `any_key()` を見ると表示が1フレームで消える。手を離すまで待つ。 */
static uint8_t stuck_rel;

static void start_stage(void)
{
    {
        uint8_t i;
        for (i = 0; i < SCORE_DIGITS; i++) {
            sv_score[i] = score_d[i];
        }
        sv_stock = stock;
        sv_scored = scored_stock;
    }
    /* **先に音を止める。** ここから面を描き切るまで約1.1秒ブロックする間は
       snd_tick() が回らないので、鳴っていた音を PSG が保持し続けてしまう。
       止めておかないと「ピー」と鳴りっぱなしになり、固まったように聞こえる。 */
    snd_stop();
    field_fx_reset();      /* 揺れ・閃光・閃き・連鎖を落としてから組み直す */
    /* パレットの差し替えと面の描き起こしは見せない。描き切ってから幕を上げる。 */
    vdp_display(0);
    set_game_palette();
    /* **窓2を組み立て側へ向ける。** build_stage() は 0x8000 の STAGEGEN に
       あるので、向けないと呼べない。**この間 player.c (PLAYCODE) は見えない**
       ので、組み立てが終わったら必ず戻す。切り替えるのはここだけ。 */
    win2_select(WIN2_GEN_SEG);
    build_stage();
    win2_select(WIN2_PLAY_SEG);
    bomb_clear();
    player_start();
    enemy_stage_reset();
    bonus_stage_reset();
    debris_clear();
    hud_reset();
    hud_draw();
    tlimit_reset();          /* 持ち時間を満タンに (HUD を塗った後。次の tick で出る) */
    show_stage_msg();        /* 面を描き切ってから開始表示を出す */
    vdp_display(1);
    timer = START_HOLD;
    state = ST_START;
}

/*
 * 詰みへ入る。**点と火薬を面に来る前へ戻し、残機を1つ減らして、キー待ちにする。**
 * 盤面を組み直すのはキーを押したあと (`ST_STUCK` の処理)。先に戻した点を見せたいので、
 * HUD はここで描き替える。
 */
static void goto_stuck(void)
{
    uint8_t i;
    snd_stop();
    snd_play_miss();
    for (i = 0; i < SCORE_DIGITS; i++) {
        score_d[i] = sv_score[i];
    }
    stock = sv_stock;
    scored_stock = sv_scored;
    if (lives) {
        lives--;                  /* 0 になったらキーのあとゲームオーバー */
    }
    hud_reset();                  /* 控えを無効にして全桁描き直させる */
    hud_draw();
    show_msg("DEAD END", 8, COL_RED);
    show_msg2("ONE MISS", 8, COL_WHITE);
    timer = START_HOLD;       /* 1秒は必ず出す (押しっぱなしで飛ばされないように) */
    stuck_rel = 0;
    state = ST_STUCK;
}

static void new_game(void)
{
    /* **これは面の配置には効かない。** 配置は面番号だけで決まる (build_stage)。
       ここで撒くのは遊んでいる最中の揺らぎ (敵の 1/16 の気まぐれ、ボーナスの抽選) で、
       同じ面でも敵の動きまで完全に同じにはならないようにするため。 */
    rnd_seed((uint16_t)((uint16_t)JIFFY << 8 | (uint16_t)JIFFY));
    lives = cfg_lives;
    stage = cfg_start_stage;
    score_reset();
    stock = 0;              /* 開始ストックは0。火薬を拾って貯める。 */
    scored_stock = 0;
    start_stage();
}

static void next_stage(void)
{
    if (scored_stock > stock) {
        scored_stock = stock;        /* 使った分は勘定から外す */
    }
    score_add((uint16_t)(stock - scored_stock) * PTS_LEFTOVER_DYN);
    scored_stock = stock;
    stage++;                /* ストックは持ち越す (リセットしない) */
    start_stage();
}

/* スプライトを OAM へ流し込む。停止中 (ST_START / ST_CLEAR) もその場に出したままにする。 */
static void draw_actors(void)
{
    if (invuln && (invuln & 4)) {
        spr_park(SPR_PLAYER);           /* 無敵中は点滅 */
    } else {
        /* 溜めている間は構えの絵に差し替える。色の帯の位置も変わるので色表も。 */
        {
            uint8_t pat = player_pattern();
            if (pat != player_pat) {
                player_pat = pat;
                spr_color_lines(SPR_PLAYER, art_colours(pat));
            }
            spr_set(SPR_PLAYER, px, (uint8_t)(py - 1), pat);
        }
    }
    rock_draw();
    enemy_draw();
    debris_draw();
    cart_draw();
    oam_flush();
}

/* ゲームオーバー。コンティニューが ON なら、その面から続きを遊べる。 */
static void goto_gameover(void)
{
    snd_stop();
    dead = 0;
    show_msg("GAME OVER", 9, COL_RED);
    state = ST_OVER;
}

/*
 * エンディングは**一枚絵 → エンドロール**の2段。**どちらもページ1 にある。**
 * 絵は 0..211行、クレジットは 224行目から用意するので、R#23 を進めるだけで
 * 絵が上へ抜けていき、そのあとをクレジットが追ってくる (作者の希望、2026-11-16)。
 *
 * 絵は表と裏で別のものを出す (表=炭鉱長屋の茶の間 / 裏=ドームの温水プール)。
 * **絵のパレットに塗り替わる**ので戻す必要があるが、**それは `ending_tick()` の
 * 役目**になった (絵が画面から抜けた瞬間に戻す。タイトル画像とは約束が違う)。
 *
 * **曲は絵と一緒に始める。** 絵も結びの一部なので、無音で見せない。
 *
 * **重い描画は曲より前にぜんぶ済ませる。** 音は主ループ1周に1回しか進まない
 * (`snd_catch_up`) ので、曲が鳴っている最中に重い描画を挟むと、そのぶん音が
 * 伸びる (作者の報告、2026-11-16)。だから一枚絵もロールの下ごしらえも、
 * `snd_play_ending()` より前に置いてある。絵からロールへは R#23 を進めるだけ
 * なので、移るところで一切止まらない。
 */
static void goto_ending(void)
{
    snd_stop();
    spr_park_all();
    oam_flush();
    vdp_display(0);              /* 1枚絵のパレットに切り替わるところを見せない */
    /* **消すのが先、絵が後。** `ending_start()` はページ1 をまるごと消すので、
       順番を逆にすると置いたばかりの絵を消してしまう。 */
    ending_start();
    ending_pic();
    ending_show();               /* 表示をページ1 (一枚絵＋この下にロール) へ */
    vdp_display(1);
    snd_play_ending();
    endpic_t = 0;
    /* **押しっぱなしのスペースで絵を飛ばさない。** コンフィグの SEE ENDING は
       スペースで決定するので、ここへ来た時点でまだ指が乗っている。`fire_pressed()`
       は立ち上がりを見るが、コンフィグ中は呼ばれていないので控えが 0 のままで、
       次のフレームに「押した瞬間」と誤って読む。押されていたことにしておく。 */
    prev_trig = 1;
    state = ST_ENDPIC;
}

/*
 * 一枚絵からエンドロールへ。**ここでは何もしない** (理由は goto_ending)。
 * 状態を移すだけで、絵が上へ抜けていくのも、パレットを戻すのも `ending_tick()`。
 *
 * **「掘り尽くす」ではなく「帰る」で書く。** docs/HISTORY.md §8 の通り、
 * この人物は炭鉱町がにぎわう中をまっすぐ家へ帰る側の人だった。勝利や達成では
 * なく、番方を終えて帰るのが結びとして合う。
 * **名前は架空の「丹野3時」のまま。** 実在の先山の名前は ROM にも README にも
 * 入れない (資料にだけ載せる。`DESIGN.md` の公開前 TODO)。
 * 文面は `src/endtext.c`、流す仕組みは `src/ending.c`。
 */
static void goto_endroll(void)
{
    state = ST_ENDING;
}

static void goto_title(void)
{
    snd_stop();
    /* **先に幕を下ろす。** ページ0 には最後に遊んだ盤面が残っているので、
       表示をページ0 へ戻す前に消さないと、それが一瞬出る。 */
    vdp_display(0);              /* 1枚絵のパレットに切り替わるところを見せない */
    ending_stop();          /* エンドロールのページ1 表示を戻す (何度呼んでもよい) */
    spr_park_all();         /* 1枚絵の上にスプライトが残らないように */
    oam_flush();
    title_draw();
    vdp_display(1);
    snd_play_title();
    /* **汽笛。turbo R だけ鳴る。** 絵が出てから鳴らす (1枚絵の読み込み中は
       窓をタイトル画像へ向けているので、その最中に PCM の割り込みを張らない)。
       曲はこの下で鳴り続ける。汽笛が止むまで太鼓は出ない (`src/pcm.c`)。 */
    pcm_whistle();
    state = ST_TITLE;
}

void main(void)
{
    /* **RAM で走らせるコードを写す。いちばん先。**
       0x4000-0xBFFF の 32KB はもう埋まっていて、並べ替えでは空きが作れない。
       **これより前に enemy / bomb / sound の関数を呼んではいけない。** */
    {
        uint8_t *d = (uint8_t *)RAMCODE_ADDR;
        const uint8_t *s;
        uint16_t n;
        /* **写す量が窓 (8KB) を超えたのでセグメント2枚に分けてある。**
           1枚目を写し切ったら、窓を次のセグメントへ向けて残りを続ける。 */
        bank_select(RAMCODE_SEG);
        s = (const uint8_t *)0xA000;
        for (n = 0x2000; n; n--) {
            *d++ = *s++;
        }
        bank_select(RAMCODE_SEG + 1);
        s = (const uint8_t *)0xA000;
        for (n = RAMCODE_LEN - 0x2000; n; n--) {
            *d++ = *s++;
        }
    }
    bank_select(DATA_SEG);      /* 0xA000 の窓を絵と曲へ向けておく */
    /* **2枚目の窓も明示的に選んでおく。** crt0 が起動時に書いた値と控えを揃える
       (crt0 はポートへ直接書くので、控えだけが 0 のままになる)。 */
    win2_select(WIN2_PLAY_SEG);

    /*
     * **turbo R なら R800 の DRAM モードへ切り替える。**
     *
     * カートリッジは必ず Z80 モードで起動するので、自分で CHGCPU を呼ばない限り
     * 3.58MHz の Z80 のままになる (実機の turbo R でもそうなっていた)。
     *
     * 速くなるのは**内蔵 DRAM にあるものだけ**。DRAM モードでは内蔵 BIOS ROM が
     * DRAM へ写るので、**BIOS 呼び出しと割り込み処理**が速くなる (陽炎のライン割り込みは
     * ここが律速)。RAMCODE (0xD000 の enemy) も速くなる。
     * **カートリッジスロットのクロックは常に 3.58MHz** で、S1990 が外部スロットと
     * I/O に wait を入れるので、固定領域のコードと VDP 書き込みは速くならない。
     *
     * VDP は I/O なので S1990 が wait を入れる (さらに VDP I/O には追加の wait が
     * 入る)。**だから vdp_wblock の OTIR もそのまま安全。**
     *
     * **turbo R 以外では呼んではいけない。** 0x0180 は MSX2+ 以前では別の意味。
     */
    if (msxver() >= 3) {
        chgcpu(CPU_R800D | 0x80);        /* R800 DRAM。0x80 で本体の LED も変える */
    }
    vdp_screen5();
    vdp_adjust_init();
    /* **初期値なしの変数はゼロで始まらない。** crt0 の gsinit は「初期値付きを
       ROM から写す」だけで、初期値なしの領域は起動時の RAM の中身のまま
       (実測で bomb_state が起動直後 251 だった)。
       0 で始まってほしい変数は必ず自分で入れること。 */
    haze_on = 0;
    /* **これを忘れると、選んだ盤面の種 (stage_seed[]) が一度も使われない。**
       道具用の強制種で、0 以外なら全面がその種で組まれる。openMSX では起動時に
       0x3333 が入っていて、全15面が同じ種で組まれていた (2026-09-16 に発覚)。 */
    layout_seed_force = 0;
#if DEBUG_HUD
    dbg_j0 = 0; dbg_f0 = 0; dbg_fps = 0;
    dbg_hkey = 0; dbg_ckey = 0; dbg_force = 0;
#endif
    haze_init();
    set_game_palette();
    text_init();
    snd_init();
    /* **設定を先に初期化してから音源を検出する。** 検出のしまいに
       「検出できたか && 設定が ON か」を見るので、逆にすると設定がまだ 0 で、
       **載っている機械でも FM と太鼓が鳴らない** (実際にそうなっていた。2026-10-23)。 */
    config_init();
    pcm_detect();       /* 和太鼓 (turbo R の PCM)。機種を見るだけ */
    opll_detect();      /* **FM は検出してから。** 内蔵 MSX-MUSIC を先に探す (src/opll.c) */

    spr_init();
    {
        uint8_t i;
        /* 絵は assets の PNG から生成したものをそのまま使う */
        /* **枚数は art 側から取る。** ここを PAT_xxx で決め打ちにすると、
           絵を足したときに転送漏れが起きて VRAM のゴミが表示される
           (割れた岩を足したとき、実際にそうなった)。 */
        for (i = 0; i < art_pattern_count(); i++) {
            spr_pattern_rows(i, art_pattern(i));
        }
        spr_color_lines(SPR_PLAYER, art_colours(PAT_MINER));
        spr_color_lines(SPR_BOMB, art_colours(PAT_BOMB));
        for (i = 0; i < ROCK_MAX; i++) {
            spr_color_lines((uint8_t)(SPR_ROCK + i), art_colours(PAT_ROCK));
        }
        for (i = 0; i < DEBRIS_MAX; i++) {
            spr_color_lines((uint8_t)(SPR_DEBRIS + i), art_colours(PAT_CHIP));
        }
    }

    goto_title();

    for (;;) {
        wait_vsync();
        frame_n++;
        /* **体温が上がるほど曲が速くなる。** 体温が制限時間であることを音で伝える。
           水風呂で冷えれば戻るので、そのまま解放の合図にもなる。
           **遊んでいる間だけ。** 体温は面をまたいで残るので、外すとクリアの
           ファンファーレやタイトル曲まで速くなる。 */
        snd_set_tempo((uint8_t)(state != ST_PLAY ? TEMPO_UNIT
                              : temp >= TEMPO_T3 ? 22
                              : temp >= TEMPO_T2 ? 20
                              : temp >= TEMPO_T1 ? 18 : TEMPO_UNIT));
        snd_catch_up();

        /* **体温が危険域に入ったら陽炎を出す。**
           真夏のアスファルトの陽炎のような、ごく小さい振り幅の揺らぎ。
           BGM が最速になるのと同じしきい値なので、**音と絵が同時に危険を告げる。**
           遊んでいる間だけ。コンフィグで切れる (重いので) 。 */
        if (state != ST_PLAY || !cfg_haze) {
            haze_on = 0;
        } else if (temp >= HAZE_ON_T) {
            haze_on = 1;
        } else if (temp < HAZE_OFF_T) {
            haze_on = 0;
        }
#if DEBUG_HUD
        /* H = 陽炎を強制 / C = CPU モードを Z80 <-> R800 DRAM で切り替え。
           row3 は C D E F G H I J なので bit0=C、bit5=H。 */
        {
            uint8_t r3 = snsmat(3);
            uint8_t h = (uint8_t)((r3 & 0x20) ? 0 : 1);
            uint8_t c = (uint8_t)((r3 & 0x01) ? 0 : 1);
            if (h && !dbg_hkey) { dbg_force = (uint8_t)!dbg_force; }
            dbg_hkey = h;
            if (c && !dbg_ckey && msxver() >= 3) {
                chgcpu((uint8_t)((((getcpu() & 3) == CPU_R800D) ? CPU_Z80 : CPU_R800D) | 0x80));
            }
            dbg_ckey = c;
        }
        haze_tick((uint8_t)(state == ST_PLAY && (haze_on || dbg_force)));
        dbg_draw();
#else
        haze_tick(haze_on);
#endif

        if (state == ST_TITLE) {
            if (konami_check()) {
                vdp_display(0);
                set_game_palette();      /* タイトル1枚絵のパレットから戻す */
                config_enter();
                vdp_display(1);
                state = ST_CONFIG;
            } else if (fire_pressed()) {
                new_game();      /* start_stage() が ST_START にする */
            }
            continue;
        }

        if (state == ST_CONFIG) {
            uint8_t r = config_update();
            if (r == CFG_START) {
                new_game();
            } else if (r == CFG_ENDING) {
                goto_ending();
            }
            continue;
        }

        if (state == ST_ENDPIC) {
            /* **押さなくても進む。** 絵の上に案内を出していないため (理由は
               ENDPIC_HOLD の説明)。押せばその場でロールへ移る。 */
            if (fire_pressed() || ++endpic_t >= ENDPIC_HOLD) {
                goto_endroll();
            }
            continue;
        }

        if (state == ST_ENDING) {
            ending_tick();
            /* **一枚絵が流れている間はスペースを効かせない。** そこはまだ
               「絵を見せている」ところなので、絵を飛ばすつもりで押した指で
               エンドロールごと終わってしまう。 */
            if (fire_pressed() && !ending_sliding()) {
                /* **どちらへ行くにせよ、先に表示を戻す。** 裏面へ進む経路で
                   これが抜けていて、ページ1 (エンドロール) のまま次の面が
                   始まっていた (作者の報告、2026-10-25)。 */
                ending_stop();
                /* **エンディングを見たら裏面が開く。** その場で始めるのではなく、
                   いったんタイトルへ戻して `URAMEN` を出す (作者の指定、2026-10-25)。
                   次にスペースを押すと裏面が始まる。 */
                if (!loop_n) {
                    loop_n = 1;
                }
                goto_title();
            }
            continue;
        }

        if (state == ST_MISS) {
            /* ミスした瞬間はその場で止め、短いジングルを鳴らし切る */
            draw_actors();
            cavein_flash_tick();     /* 落ちた灯りを戻す (FLASH_MISS フレーム後) */
            if (!snd_busy()) {
                hide_stage_msg();
                if (lives <= 1) {
                    lives = 0;
                    hud_draw();
                    goto_gameover();
                } else {
                    player_respawn();
                    hud_draw();
                    /* **持ち時間も戻す。** 0秒のまま出ると、出た瞬間にまた
                       時間切れになって残機を全部持っていかれる。 */
                    tlimit_reset();
                    snd_play_bgm();
                    state = ST_PLAY;
                }
            }
            continue;
        }

        if (state == ST_STUCK) {
            /* **出し続ける。** 何かキーを押すまで盤面はそのまま見せておく
               (何が起きたのか読む時間を取らせる。作者の指示、2026-11-08)。 */
            draw_actors();
            if (timer) {
                timer--;
            } else if (!stuck_rel) {
                if (!any_key()) {
                    stuck_rel = 1;    /* 押していた手を離した。ここから押し直しを待つ */
                }
            } else if (any_key()) {
                if (!lives) {
                    hud_draw();
                    goto_gameover();
                } else {
                    start_stage();    /* 盤面は面番号から組み直される */
                }
            }
            continue;
        }

        if (state == ST_OVER) {
            if (fire_pressed()) {
                /* **裏面 (2周目) はコンティニュー不可。** 設定が ON でも効かない。
                   面1から通しで抜けることを裏の条件にする (作者の方針、2026-10-25)。 */
                if (cfg_continue && !loop_n) {
                    lives = cfg_lives;      /* その面から続きを遊ぶ */
                    score_reset();
                    start_stage();
                } else {
                    goto_title();
                }
            }
            continue;
        }

        if (state == ST_START) {
            timer--;
            if (timer == 0) {
                hide_stage_msg();
                snd_play_bgm();
                state = ST_PLAY;
            }
            draw_actors();
            continue;
        }

        if (state == ST_CLEAR) {
            /* 自機も敵もその場で停止したまま、ファンファーレが終わるのを待つ */
            draw_actors();
            cavein_flash_tick();     /* 明るくした坑を戻す (FLASH_CLEAR フレーム後) */
            if (!snd_busy()) {
                /* **ファンファーレの後に、残り時間を得点へ換える。**
                   数字が高速に減り、刻み音と一緒にスコアが上がる。
                   換え終わるまで次の面へ行かない。 */
                if (!tlimit_bonus()) {
                    hud_draw();
                    continue;
                }
                if (stage >= MAX_STAGE) {
                    goto_ending();             /* 15面クリア -> エンディング (裏面は TODO) */
                } else {
                    next_stage();
                }
            }
            continue;
        }

        /* **面リセット (R キー)。動作確認用。** コンフィグで ON にしたときだけ効く。
           ここへ来ているのは ST_PLAY のときだけ (他の状態は上で continue している)。
           得点・残機・ストックはそのまま残し、面だけ組み直す。連鎖や樋の経路を
           何度も同じ条件で試すためのもの。 */
        if (reset_pressed()) {
            start_stage();
            continue;
        }

        /* **一時停止 (F1)。遊んでいる最中だけ。** 1枚絵が出ている状態
           (`ST_TITLE` / `ST_ENDPIC` / 絵が抜け切るまでの `ST_ENDING`) では
           **文字を出せない** —— 絵は自前のパレット16色で塗ってあり、
           ゲームのパレットと重ねるとどちらかの色が壊れる。ここは
           `ST_PLAY` しか通らないので、読むのも遊んでいる最中だけになる。 */
        if (f1_down()) {
            pause_hold();
            continue;
        }

        /* ヒットストップ。**止めるのは更新だけ**で、音と描画は進める。
           止まっている間に効果音が途切れると、逆に手応えが痩せる。 */
        if (hitstop) {
            hitstop--;
            coal_shake_tick();
            popup_tick();
            cavein_flash_tick();
            debris_tick();      /* 止めている間もかけらは動かす。吸い込まれる絵が要る */
            draw_actors();
            hud_draw();
            continue;
        }
        if (!dead) {
            player_update();
            /* **押しているかどうか**をそのまま渡す。押した瞬間に威力1で即座に振り、
               押したままなら振り終わるたびに自動で次を振って威力が上がる。 */
            fire_pressed();
            player_pick((uint8_t)(gttrig(0) || gttrig(1)));
            if (throw_pressed()) {
                bomb_throw(player_dir());
            }
        } else {
            fire_pressed();        /* 死亡中もエッジ検出の状態は進めておく */
            throw_pressed();
        }
        coal_shake_tick();
        popup_tick();
        cavein_flash_tick();
        debris_tick();
        bomb_update();
        rock_update();
        enemy_update();
        bonus_update();
        water_tick();                /* 出水 (第三坑)。落盤のあと1秒に1升ずつ広がる */
        cart_update();               /* 鉱車 (第四坑)。レールの上を等速で往復する */
        tlimit_tick();               /* 持ち時間。0 で時間切れ = 1ミス */

        if (dead && cfg_invincible) {
            dead = 0;                /* 無敵設定 (動作確認用) */
            if (temp >= TEMP_MAX) {
                temp = 0;            /* オーバーヒートのときだけ冷ます */
            }
        }

        if (dead) {
            /* 自爆の場合は爆風の閃光を見せ切ってからミス処理する。
               閃光中に片付けると finish_blast() が走らず黄色が残ってしまう。 */
            if (bomb_state != 2) {
                snd_stop();
                snd_play_miss();
                if (dead_cause == DEAD_HEAT) {
                    show_msg("HEATSTROKE", 10, COL_RED);
                } else if (dead_cause == DEAD_TIME) {
                    show_msg("TIME OVER", 9, COL_RED);
                } else {
                    msg_c0 = 1;         /* 表示は無いので消す範囲も空に */
                    msg_c1 = 0;
                }
                /* **灯りが落ちる。** クリアの逆向き。土を真っ暗にして、
                   ジングルの間そのまま見せ、戻るときに坑が戻ってくる。 */
                combo = 0;
                field_flash(FLASH_MISS, 0);
                state = ST_MISS;
            }
        } else if (coal_left == 0 && rock_busy()) {
            /* **落盤が終わるまでクリアを待つ。** 最後の炭柱を割ってすぐ回収すると、
               岩が揺れている最中にクリアが成立して落盤が一度も完走しなかった。
               待っている間は自機を無敵にしておく。自分で起こした落盤に潰されて
               「クリアしたのに死ぬ」のは理不尽なので。 */
            invuln = 2;
        } else if (coal_left == 0) {
            /* 盤面の黒ダイヤを全部掘り出した = ステージクリア。
               掘削率はクリア条件ではなく、ここで得点として加算する。 */
            score_add((uint16_t)dug_pct * PTS_DUG_PCT);
            snd_stop();
            snd_play_fanfare();
            /* **抜けた瞬間、坑が明るくなる。** ここまでファンファーレだけで、
               画面は止まる以外に何も起きていなかった。土のパレットを白へ飛ばす
               だけなので1ドットも描かず、fps にも響かない。
               `combo` を落としておくのは、戻るときに連鎖の熱が乗らないように
               するため (`set_dirt_palette()` / `src/levels.c`)。 */
            combo = 0;
            field_flash(FLASH_CLEAR, 7);
            state = ST_CLEAR;
        } else if (!rock_busy() && stage_stuck()) {
            /* **盤面がもう採り切れない。** 残りを採る手が無くなった形を見つけたら、
               オーバーヒートを待たせずにここで巻き戻す (`goto_stuck`)。
               **ミスとクリアを先に見る。** 死んでいるなら普通のミスだし、採り切って
               いれば詰みではない。**岩が動いている間も判定しない** (`rock_busy`) ――
               落ちている途中の岩はこれから仕事をするので、止まってから数えないと嘘になる。 */
            goto_stuck();
        }

        draw_actors();
        hud_draw();
    }
}
