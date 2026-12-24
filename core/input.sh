#!/usr/bin/env bash
# core/input.sh — the test-facing input aliases. These are the names DRAW's ~97
# tests call (click, drag, key, type_text, scroll_*, park_mouse, wait_for). Each
# takes LOGICAL coords, wakes the app (adapter_pre_input), maps logical→screen
# (adapter_to_screen), and drives the OS through the driver_* verbs. The composite
# click/drag SEQUENCES (the SDL2-safe 1px-drag) live here; the primitives and the
# key-chord logic live in the driver. Ported from DRAW/QA/draw-qa.sh.

# A press on the spot of the last one (same button, within 6 px) inside the app's
# double-click time reads as a double-click. Fixed waits kept presses far apart;
# frame-synced waits end in ~75 ms, so a click and then a drag from the same cell
# became a double-click (swatches-drag, 2026-12-16). _qa_press_gap waits out what is
# left of QA_DBLCLICK_GAP (default 0.4 s; DRAW's window is 0.3 s) - double_click()
# itself is one atomic sequence and is not held apart.
QA_DBLCLICK_GAP=${QA_DBLCLICK_GAP:-0.4}
_QA_LAST_PRESS=""   # "us x y button"
# _qa_to_screen_v VX VY -> _QTS "X Y" (adapter_to_screen_v: no subshell - a fork a
# click was ~65 ms on Windows)
_qa_to_screen_v() {
    if declare -F adapter_to_screen_v >/dev/null; then adapter_to_screen_v "$1" "$2"; _QTS=$ADAPTER_OUT
    else _QTS=$(adapter_to_screen "$1" "$2"); fi
}

_qa_press_gap() { # SCREEN_X SCREEN_Y BUTTON
    [[ -z "${EPOCHREALTIME:-}" || -z "$_QA_LAST_PRESS" ]] && return 0
    local t x y b now left dx dy
    read -r t x y b <<< "$_QA_LAST_PRESS"
    [[ "$b" == "$3" ]] || return 0
    dx=$(( $1 - x )); dy=$(( $2 - y )); (( dx < 0 )) && dx=$(( -dx )); (( dy < 0 )) && dy=$(( -dy ))
    (( dx <= 6 && dy <= 6 )) || return 0
    now=${EPOCHREALTIME//[.,]/}; _qa_us_v "$QA_DBLCLICK_GAP"; left=$(( _QUS - (now - t) ))
    if (( left > 0 )); then local d; printf -v d '0.%06d' "$left"; sleep "$d"; fi
    return 0
}
# _qa_hold FRAMES SECS - keep an input state (a key / button down, a pointer resting)
# until the app has run FRAMES more frames, at most SECS - when the driver says its
# input reaches the app before its next frame (DRIVER_FRAME_HOLDS=1: Linux XTEST);
# otherwise, or without frame sync, sleep SECS. [macOS / Windows] qa-io posts events
# the OS delivers later, so counting the app's frames from the send proves nothing.
_qa_hold() {
    if [[ "${DRIVER_FRAME_HOLDS:-0}" == 1 ]]; then qa_frames "$1" "$2" || true; else sleep "$2"; fi
}
# The app has run two frames since _qa_frame_mark (so one that began after the input): a
# gesture's fixed sleeps are enough on an idle machine, but a frame longer than them (a busy
# box, a big document) took the press and the move after it together - the drag then started
# at its END point. Nothing to do without frame sync; 1 s at most (a modal loop counts no frames).
_QA_FRAME_MARK=""
_qa_frame_mark() {
    _QA_FRAME_MARK=""
    [[ "${QA_SYNC:-1}" == 0 || "${QA_SYNC_OFF:-0}" == 1 || -z "${EPOCHREALTIME:-}" || -z "${QA_SYNC_FILE:-}" || ! -s "$QA_SYNC_FILE" ]] && return 0
    _qa_sync_get; read -r _QA_FRAME_MARK _ <<< "$_QS"; return 0
}
_qa_frame_saw() {
    [[ -n "$_QA_FRAME_MARK" ]] || return 0
    local f i
    for (( i = 0; i < 50; i++ )); do
        _qa_sync_get; read -r f _ <<< "$_QS"
        [[ -n "$f" ]] && (( f - _QA_FRAME_MARK >= 2 || f < _QA_FRAME_MARK )) && return 0
        sleep 0.02
    done
    return 0
}
_qa_press_note() { [[ -n "${EPOCHREALTIME:-}" ]] && _QA_LAST_PRESS="${EPOCHREALTIME//[.,]/} $1 $2 $3"; return 0; }

# click X Y [button=1] — logical coords.
# Implemented as a 1px drag (down → move 1px → up) because SDL2 reliably processes
# XTEST pointer events that include motion.
click() {
    local x=$1 y=$2 btn=${3:-1} ax ay
    _qa_pre_input
    _qa_to_screen_v "$x" "$y"; read -r ax ay <<< "$_QTS"
    dbg "click vp=($x,$y) abs=($ax,$ay) btn=$btn"
    _qa_press_gap "$ax" "$ay" "$btn"
    driver_input_move "$ax" "$ay"
    _qa_hold 2 0.08    # the app has the pointer there (hover state) before the press
    _qa_input_mark
    driver_input_button down "$btn"
    _qa_press_note "$ax" "$ay" "$btn"
    _qa_hold 2 0.05    # a whole frame sees the button down
    # The 1 px nudge while down was an SDL2 + XTEST workaround (it took a press only
    # with motion in it). A driver that does not need it sets DRIVER_CLICK_NUDGE=0:
    # half a viewport px at DISPLAY_SCALE 2 can be a whole canvas px, and a Move-tool
    # click became a 1 px move of the layers (macOS: 3 undo steps from one click).
    if [[ "${DRIVER_CLICK_NUDGE:-1}" == 1 ]]; then
        driver_input_move $(( ax + 1 )) "$ay"
        _qa_hold 1 0.05
    fi
    driver_input_button up "$btn"
    _qa_hold 1 0.1
}

# right_click X Y
right_click() { click "$1" "$2" 3; }

# middle_click X Y — middle mouse button (X11/xdotool button 2). Panels use MMB
# for alternate actions (e.g. DRAW: palette-ops delete/insert, custom-font load).
middle_click() { click "$1" "$2" 2; }

# double_click X Y
double_click() {
    local ax ay
    _qa_pre_input
    _qa_to_screen_v "$1" "$2"; read -r ax ay <<< "$_QTS"
    _qa_press_gap "$ax" "$ay" 1   # a click just before on this spot + this pair = a triple
    driver_input_move "$ax" "$ay"; sleep 0.05
    # one atomic sequence with exact pauses: the app's double-click window (DRAW:
    # 0.3s) must not depend on what one driver call costs (~70ms on Windows -
    # six separate calls put the clicks ~0.45s apart and it saw two single clicks)
    # A small move first wakes an idle app (DRAW drops to 15 fps when idle), then
    # two quick clicks ~130ms apart, each held long enough for a frame to see it.
    _qa_input_mark
    driver_input_seq move $(( ax + 1 )) "$ay" sleep 80 \
                     down 1 sleep 60 up 1 sleep 70 down 1 sleep 60 up 1
    _qa_press_note "$ax" "$ay" 1
    sleep 0.1
}

# drag from_x from_y to_x to_y [button=1]
drag() {
    local x1=$1 y1=$2 x2=$3 y2=$4 btn=${5:-1} ax1 ay1 ax2 ay2
    _qa_pre_input
    _qa_to_screen_v "$x1" "$y1"; read -r ax1 ay1 <<< "$_QTS"
    _qa_to_screen_v "$x2" "$y2"; read -r ax2 ay2 <<< "$_QTS"
    dbg "drag vp=($x1,$y1)→($x2,$y2) abs=($ax1,$ay1)→($ax2,$ay2) btn=$btn"
    _qa_press_gap "$ax1" "$ay1" "$btn"
    driver_input_move "$ax1" "$ay1"
    sleep 0.1
    # Atomic press+motion so DRAW registers a real drag-start (see driver note).
    _qa_input_mark
    _qa_frame_mark
    driver_input_button_move down "$btn" $(( ax1 + 1 )) "$ay1" "$ax1" "$ay1"   # (and back: see mouse_down)
    _qa_press_note "$ax1" "$ay1" "$btn"
    # the press must be seen on its own frame before the pointer moves on: an
    # idle app polls slowly (DRAW: 15 fps, ~66ms) and a press + jump read in one
    # frame starts the stroke at the END point (a dot, not a line)
    sleep 0.15
    _qa_frame_saw
    _qa_frame_mark
    driver_input_move "$ax2" "$ay2"
    sleep 0.15
    _qa_frame_saw
    driver_input_button up "$btn"
    sleep 0.1
}

# hover X Y — move the pointer to a logical point WITHOUT clicking. For hover,
# z-order and cursor tests (e.g. "is the cursor drawn on top of the floating
# window under the pointer"). Unlike park_mouse (a fixed inert spot), this targets
# an arbitrary logical coordinate.
hover() {
    local x=$1 y=$2 ax ay
    _qa_pre_input
    _qa_to_screen_v "$x" "$y"; read -r ax ay <<< "$_QTS"
    dbg "hover vp=($x,$y) abs=($ax,$ay)"
    driver_input_move "$ax" "$ay"
    sleep 0.05
}

# mouse_down X Y [button=1] / mouse_up [button=1] — split press / release for
# multi-step gestures the atomic click()/drag() can't express: hold a button, do
# something (move, tap a key), then release. The press carries a 1px motion so
# SDL2 registers a real button-with-motion event (same reason drag() does), and goes
# back: where a screen pixel is a whole logical one (DRAW at DISPLAY_SCALE 1, a Retina
# Mac) every drag started 1 px off - missed a 1 px edge, moved 5 for 6 (2026-12-24).
mouse_down() {
    local x=$1 y=$2 btn=${3:-1} ax ay
    _qa_pre_input
    _qa_to_screen_v "$x" "$y"; read -r ax ay <<< "$_QTS"
    dbg "mouse_down vp=($x,$y) abs=($ax,$ay) btn=$btn"
    _qa_press_gap "$ax" "$ay" "$btn"
    driver_input_move "$ax" "$ay"
    sleep 0.06
    _qa_input_mark
    _qa_frame_mark
    driver_input_button_move down "$btn" $(( ax + 1 )) "$ay" "$ax" "$ay"
    _qa_press_note "$ax" "$ay" "$btn"
    sleep 0.15   # its own frame before any motion (see drag)
    _qa_frame_saw
}
mouse_up() {
    local btn=${1:-1}
    dbg "mouse_up btn=$btn"
    driver_input_button up "$btn"
    sleep 0.08
}

# scroll_up / scroll_down at logical-pixel coords
scroll_up() {
    local ax ay; _qa_to_screen_v "$1" "$2"; read -r ax ay <<< "$_QTS"
    _qa_pre_input; driver_input_move "$ax" "$ay"; sleep 0.05
    _qa_input_mark; driver_input_scroll up 1; sleep 0.05
}
scroll_down() {
    local ax ay; _qa_to_screen_v "$1" "$2"; read -r ax ay <<< "$_QTS"
    _qa_pre_input; driver_input_move "$ax" "$ay"; sleep 0.05
    _qa_input_mark; driver_input_scroll down 1; sleep 0.05
}

# with_mods "ctrl+shift" <gesture> [args…] — hold the named modifier keys DOWN,
# run any pointer gesture (click / right_click / middle_click / drag / hover /
# scroll_up / scroll_down / mouse_down …), then release the modifiers in reverse.
# This is the "mixed WITH mouse input" primitive: any modifier combo can wrap any
# gesture — Ctrl+click, Shift+drag, Alt+click, Ctrl+Shift+wheel. Modifier names:
# ctrl shift alt super (xdotool names). Each is held with a beat so the app's
# per-frame modifier poll registers it before the gesture fires.
with_mods() {
    local combo=$1; shift
    local oldIFS=$IFS; IFS='+'; local -a _mods=($combo); IFS=$oldIFS
    local m i rc
    for m in "${_mods[@]}"; do driver_input_key_hold down "$m"; sleep 0.06; done
    sleep 0.06
    dbg "with_mods [$combo] $*"
    "$@"; rc=$?
    # the gesture on a frame of its own while the keys are still down: an app that
    # polls slowly read a wheel notch and the release together (a plain wheel - DRAW's
    # brush-palette on DAW, 2026-12-17)
    _qa_hold 2 0.1
    for (( i=${#_mods[@]}-1; i>=0; i-- )); do driver_input_key_hold up "${_mods[$i]}"; done
    sleep 0.05
    return $rc
}
# Convenience wrappers for the common single-modifier gestures.
ctrl_click()  { with_mods ctrl        click "$@"; }
shift_click() { with_mods shift       click "$@"; }
alt_click()   { with_mods alt         click "$@"; }
ctrl_shift_click() { with_mods ctrl+shift click "$@"; }
shift_drag()  { with_mods shift       drag "$@"; }
ctrl_drag()   { with_mods ctrl        drag "$@"; }
alt_drag()    { with_mods alt         drag "$@"; }
# Modifier + wheel (e.g. DRAW's Shift+wheel canvas pan). scroll_up/down take X Y.
shift_scroll_up()   { with_mods shift scroll_up "$@"; }
shift_scroll_down() { with_mods shift scroll_down "$@"; }
ctrl_scroll_up()    { with_mods ctrl  scroll_up "$@"; }
ctrl_scroll_down()  { with_mods ctrl  scroll_down "$@"; }

# type text (printable chars only)
type_text() {
    _qa_pre_input
    _qa_input_mark
    driver_input_type "$1"
    sleep 0.1
}

# key — send one or more key combos (space-separated).
# Examples: key Return   key ctrl+z   key Escape F1
# The per-combo SDL2-safe chord handling lives in driver_input_key.
key() {
    if [[ "$*" == *+* ]]; then _qa_pre_input; else _qa_pre_input_quick; fi
    dbg "key $*"
    local combo
    _qa_input_mark
    for combo in "$@"; do
        driver_input_key "$combo"
    done
    _qa_hold 1 0.1   # the app took the release
}

# num_lock on|off — Num Lock where the driver can set it (Windows: a keypad digit is
# a character only while it is on). What it was goes in QA_NUM_LOCK ("" = not set
# here), so `num_lock on; ...; num_lock "$QA_NUM_LOCK"` leaves it as it found it.
num_lock() {
    local DRIVER_OUT="" want=$1
    QA_NUM_LOCK=""
    [[ "$want" == on || "$want" == off ]] && declare -F driver_num_lock_v >/dev/null || return 0
    _qa_pre_input
    _qa_input_mark
    driver_num_lock_v "$want" && QA_NUM_LOCK=$DRIVER_OUT
}

# Move the cursor to an inert corner so the app's crosshair overlay doesn't appear
# in canvas snap regions. Logical (50,60) is an inert spot for DRAW.
park_mouse() {
    local ax ay
    _qa_to_screen_v 50 60; read -r ax ay <<< "$_QTS"
    dbg "park_mouse → abs ($ax,$ay)"
    driver_input_move "$ax" "$ay"
    sleep 0.05
}

# ── frame sync ───────────────────────────────────────────────────────────────
# An adapter whose app can say "I have settled" sets QA_SYNC_FILE: a file the app
# rewrites at the end of every frame with four little-endian uint32 - frames run,
# frames that saw input, settled frames in a row, flags (DRAW: --option QA_SYNC=,
# CORE/QA-SYNC). A settled frame saw no input and left nothing to redraw.
#
# qa_settle CAP - returns 0 as soon as the app has run 4+ frames since the call and
# the last 3 were settled, else 1 after CAP seconds (a modal loop, a busy app, an
# app without the record, bash without EPOCHREALTIME - macOS bash 3.2). The wait
# starts after the input was sent, so the input is in the app's queue: 4 frames
# (~65 ms at 60 fps) pick it up, and the streak resets on the frame that does.
# QA_SYNC=0 (environment) or a test's `# QA-SYNC: off` header: always CAP.
_qa_us() {   # seconds ("0.35", "2") -> microseconds
    local s=$1 i f=""
    i=${s%%.*}; [[ "$s" == *.* ]] && f=${s#*.}
    f="${f}000000"; f=${f:0:6}
    echo $(( 10#${i:-0} * 1000000 + 10#$f ))
}
_qa_sync_read() { od -An -tu4 -N16 "$QA_SYNC_FILE" 2>/dev/null; }
# _qa_sleep_raw SECS - the driver's own sleep when it has one (Windows: a builtin
# read on a FIFO - Git Bash starts a process for `sleep`), else sleep(1)
_qa_sleep_raw() { if declare -F driver_sleep >/dev/null; then driver_sleep "$@"; else command sleep "$@"; fi; }
# _qa_sync_get - the record into _QS without a subshell: a driver that can read it
# itself (driver_sync_read_v - Windows: the qa-io server) saves an `od` per poll
# (~35 ms each under Git Bash, where a $(...) costs as much again).
_qa_sync_get() {
    if declare -F driver_sync_read_v >/dev/null; then
        driver_sync_read_v "$QA_SYNC_FILE" && { _QS=$DRIVER_OUT; return 0; }
        _QS=""; return 1
    fi
    _QS=$(od -An -tu4 -N16 "$QA_SYNC_FILE" 2>/dev/null)
}
_qa_now_us() { local t=${EPOCHREALTIME//[.,]/}; echo "$t"; }
# (hot paths use ${EPOCHREALTIME//[.,]/} and _qa_us_v inline: no subshell)
_qa_us_v() {   # like _qa_us, into _QUS
    local s=$1 i f=""
    i=${s%%.*}; [[ "$s" == *.* ]] && f=${s#*.}
    f="${f}000000"; f=${f:0:6}
    _QUS=$(( 10#${i:-0} * 1000000 + 10#$f ))
}
# _qa_input_mark - just before a key / button / wheel the app counts as input: note
# its input-frame count. The next qa_settle is not done until that count has moved
# (the app has SEEN the input): under load the X server handed DRAW a Ctrl+N late,
# DRAW was idle - "settled" - 79 ms after the key, and a poll of 10 short waits
# gave up before the dialog opened (system-rules, 2026-12-16). Hovers are left out:
# a move to where the pointer already is may give the app no event at all.
_QA_INPUT_MARK=""
_qa_input_mark() {
    if [[ "${QA_SYNC:-1}" == 0 || "${QA_SYNC_OFF:-0}" == 1 || -z "${QA_SYNC_FILE:-}" || ! -s "$QA_SYNC_FILE" ]]; then return 0; fi
    local f i; _qa_sync_get; read -r f i _ <<< "$_QS"
    [[ -z "${_QA_INPUT_MARK:-}" && -n "$i" ]] && _QA_INPUT_MARK="$f $i"   # (several before a settle: the first counts)
    return 0
}
QA_SYNC_SAVED_US=0   # this test: time the synced waits did not sleep (reported by the runner)
QA_SETTLE_N=0; QA_SETTLE_CAPPED=0   # this test: synced settles, and those that ran to their cap
qa_settle() {
    local cap=$1
    if [[ "${QA_SYNC:-1}" == 0 || "${QA_SYNC_OFF:-0}" == 1 || -z "${QA_SYNC_FILE:-}" \
          || -z "${EPOCHREALTIME:-}" || ! -s "$QA_SYNC_FILE" ]]; then
        sleep "$cap"; return 1
    fi
    local f0 f i s t0 capus now mf need
    read -r mf need <<< "${_QA_INPUT_MARK:-}"
    t0=${EPOCHREALTIME//[.,]/}; _qa_us_v "$cap"; capus=$_QUS
    _qa_sync_get; read -r f0 _ <<< "$_QS"
    [[ -z "$f0" ]] && { _QA_INPUT_MARK=""; sleep "$cap"; return 1; }
    [[ -n "$need" ]] && (( f0 < mf )) && need=""   # a new app instance since the mark (its counts restart)
    while :; do
        _qa_sleep_raw 0.02
        _qa_sync_get; read -r f i s _ <<< "$_QS"
        now=${EPOCHREALTIME//[.,]/}
        # settled, and (after an input) the app has counted it
        if [[ -n "$f" ]] && (( f - f0 >= 4 && s >= 3 )) && [[ -z "$need" || "${i:-0}" -gt "$need" ]]; then
            (( capus > now - t0 )) && QA_SYNC_SAVED_US=$(( QA_SYNC_SAVED_US + capus - (now - t0) ))
            _QA_INPUT_MARK=""; QA_SETTLE_N=$(( QA_SETTLE_N + 1 ))
            return 0
        fi
        (( now - t0 >= capus )) && { _QA_INPUT_MARK=""; QA_SETTLE_N=$(( QA_SETTLE_N + 1 )); QA_SETTLE_CAPPED=$(( QA_SETTLE_CAPPED + 1 )); return 1; }
    done
}

# qa_frames N CAP - returns 0 once the app has run N more frames (each frame takes
# the input already queued, so after a move / press 2 frames = the app has seen it),
# else 1 after CAP seconds; without frame sync it sleeps CAP. For the steps of a
# gesture, where qa_settle would wait out the app's reaction to every step.
qa_frames() {
    local n=$1 cap=$2
    if [[ "${QA_SYNC:-1}" == 0 || "${QA_SYNC_OFF:-0}" == 1 || -z "${QA_SYNC_FILE:-}" \
          || -z "${EPOCHREALTIME:-}" || ! -s "$QA_SYNC_FILE" ]]; then
        sleep "$cap"; return 1
    fi
    local f0 f t0 capus now
    t0=${EPOCHREALTIME//[.,]/}; _qa_us_v "$cap"; capus=$_QUS
    _qa_sync_get; read -r f0 _ <<< "$_QS"
    [[ -z "$f0" ]] && { sleep "$cap"; return 1; }
    while :; do
        _qa_sleep_raw 0.01
        _qa_sync_get; read -r f _ <<< "$_QS"
        now=${EPOCHREALTIME//[.,]/}
        if [[ -n "$f" ]] && (( f - f0 >= n )); then
            (( capus > now - t0 )) && QA_SYNC_SAVED_US=$(( QA_SYNC_SAVED_US + capus - (now - t0) ))
            return 0
        fi
        (( now - t0 >= capus )) && return 1
    done
}

# wait_for SECS [MSG] - let the app react. Synced (qa_settle: ends once the app has
# settled, SECS at most) unless MSG names something that runs on the clock - a
# tooltip / hover delay, a key repeat, a blink, playback, a timer, a background
# job - which no frame state can tell is over. wait_real always sleeps SECS.
QA_SYNC_CLOCK_RE='pause|tooltip|hover|delay|repeat|blink|double|play|anim|autosave|timer|music|sound|hold|fade|splash|compile|code|job|run|tick|second|idle|flash|cycl|march|thumb|preview|watch|poll|heartbeat|instance|clip|record|take|loop|async|background|browse|scan|font|thread|shell|launch|start|quit|exit|crash'
wait_for() {
    local secs=$1 msg=${2:-"settling..."} lc
    if (( BASH_VERSINFO[0] >= 4 )); then lc=${msg,,}; else lc=$(printf '%s' "$msg" | tr '[:upper:]' '[:lower:]'); fi
    if [[ "${QA_SYNC_FILE:-}" && ! "$lc" =~ $QA_SYNC_CLOCK_RE ]]; then
        local t0=${EPOCHREALTIME//[.,]/}
        if qa_settle "$secs"; then
            info "Waited $(( (${EPOCHREALTIME//[.,]/} - t0) / 1000 ))ms of ${secs}s — $msg (settled)"
            return 0
        fi
        info "Waited ${secs}s — $msg"
        return 0
    fi
    info "Waiting ${secs}s — $msg"
    sleep "$secs"
}
wait_real() {
    local secs=$1 msg=${2:-"waiting..."}
    info "Waiting ${secs}s — $msg"
    sleep "$secs"
}


# ── raw verbs: SCREEN coordinates (from adapter_to_screen / _abs) ────────────
# For multi-step gestures a test times itself (hold a key across a drag, press
# and move without the drag verb's waits). Everything goes through the driver,
# so tests never call an OS tool (xdotool, cliclick, …) directly.
raw_move()     { driver_input_move "$1" "$2"; }
raw_move_rel() { driver_input_move_rel "$1" "$2"; }
raw_button()   { driver_input_button "$1" "$2"; }      # down|up|click  1|2|3
raw_key()      { driver_input_key_hold "$1" "$2"; }    # down|up  keyname
raw_seq()      { driver_input_seq "$@"; }              # atomic: move X Y | down B | up B | key K | keydown K | keyup K | moverel DX DY

# native_path PATH — the path as the app (a native program) can open it. On Windows
# (Git Bash) /tmp/... and /c/... become C:/...; elsewhere it is unchanged. Use it for
# any path a test hands the app through a FILE (a drop hook, a list) - Git Bash only
# rewrites paths it sees as command-line arguments (2026-11-17: DRAW's drop tests
# wrote /tmp/x.gif into the drop hook on Windows and nothing loaded).
native_path() { native_path_v "$1"; printf '%s\n' "$_NP"; }
# native_path_v PATH -> _NP (no subshell; the Windows driver maps it without cygpath)
native_path_v() {
    if declare -F driver_native_path_v >/dev/null; then driver_native_path_v "$1"
    elif command -v cygpath >/dev/null 2>&1; then _NP=$(cygpath -m "$1")
    else _NP=$1; fi
}

# _qa_fresh_dir DIR - DIR exists and is empty. Already so: no process (a rm -rf +
# mkdir per launch was ~200 ms on Windows, and the folders are nearly always empty).
_qa_fresh_dir() {
    if [[ -d "$1" ]]; then
        local _e=("$1"/* "$1"/.[!.]* "$1"/..?*) _f
        for _f in "${_e[@]}"; do [[ -e "$_f" || -L "$_f" ]] && { rm -rf "$1"; break; }; done
        [[ -d "$1" ]] && return 0
    fi
    mkdir -p "$1"
}

# qa_pids_with_arg TEXT — PIDs of the processes whose command line contains TEXT (plain
# text, not a pattern), one per line. [Windows] Git Bash's pgrep / ps see only MSYS
# processes - a native program the app starts (a second DRAW.exe) was invisible to
# them (drag-drop-settings on the thinkpad), so ask Windows itself (CIM).
qa_pids_with_arg() {
    [[ -n "$1" ]] || return 0
    if command -v cygpath >/dev/null 2>&1; then
        QA_PA_TEXT="$1" powershell -NoProfile -Command '$t = $env:QA_PA_TEXT; Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($t) -and $_.ProcessId -ne $PID -and $_.Name -notmatch "^(powershell|pwsh|bash|sh)\.exe$" } | ForEach-Object { $_.ProcessId }' 2>/dev/null | tr -d '\r'
    else
        pgrep -f -- "$1" 2>/dev/null | grep -vx "$$"
    fi
}
# qa_kill_pids PID... — end those processes (by PID - never by name or pattern)
qa_kill_pids() {
    local p
    for p in "$@"; do
        [[ "$p" =~ ^[0-9]+$ ]] || continue
        if command -v cygpath >/dev/null 2>&1; then taskkill //PID "$p" //F >/dev/null 2>&1
        else kill "$p" 2>/dev/null; fi
    done
}

# qa_fsize FILE / qa_mtime FILE — its size in bytes / modification time (epoch s), empty
# if it is missing. `stat -c` is GNU only: macOS's /usr/bin/stat reads -f as its format
# flag and GNU's -f as "file system" (2026-12-16: anim-ansimation-export on the Mac got
# a file-system report for a file size). Git Bash's stat is GNU.
qa_fsize() {
    [[ -e "$1" ]] || return 0
    if [[ "$(uname -s)" == Darwin ]]; then /usr/bin/stat -f %z "$1"; else stat -c %s "$1"; fi
}
qa_mtime() {
    [[ -e "$1" ]] || return 0
    if [[ "$(uname -s)" == Darwin ]]; then /usr/bin/stat -f %m "$1"; else stat -c %Y "$1"; fi
}
