#!/usr/bin/env bash
# core/input.sh — the test-facing input aliases. These are the names DRAW's ~97
# tests call (click, drag, key, type_text, scroll_*, park_mouse, wait_for). Each
# takes LOGICAL coords, wakes the app (adapter_pre_input), maps logical→screen
# (adapter_to_screen), and drives the OS through the driver_* verbs. The composite
# click/drag SEQUENCES (the SDL2-safe 1px-drag) live here; the primitives and the
# key-chord logic live in the driver. Ported from DRAW/QA/draw-qa.sh.

# click X Y [button=1] — logical coords.
# Implemented as a 1px drag (down → move 1px → up) because SDL2 reliably processes
# XTEST pointer events that include motion.
click() {
    local x=$1 y=$2 btn=${3:-1} ax ay
    _qa_pre_input
    read -r ax ay <<< "$(adapter_to_screen "$x" "$y")"
    dbg "click vp=($x,$y) abs=($ax,$ay) btn=$btn"
    driver_input_move "$ax" "$ay"
    sleep 0.08
    driver_input_button down "$btn"
    sleep 0.05
    driver_input_move $(( ax + 1 )) "$ay"
    sleep 0.05
    driver_input_button up "$btn"
    sleep 0.1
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
    read -r ax ay <<< "$(adapter_to_screen "$1" "$2")"
    driver_input_move "$ax" "$ay"; sleep 0.05
    # one atomic sequence with exact pauses: the app's double-click window (DRAW:
    # 0.3s) must not depend on what one driver call costs (~70ms on Windows -
    # six separate calls put the clicks ~0.45s apart and it saw two single clicks)
    # A small move first wakes an idle app (DRAW drops to 15 fps when idle), then
    # two quick clicks ~130ms apart, each held long enough for a frame to see it.
    driver_input_seq move $(( ax + 1 )) "$ay" sleep 80 \
                     down 1 sleep 60 up 1 sleep 70 down 1 sleep 60 up 1
    sleep 0.1
}

# drag from_x from_y to_x to_y [button=1]
drag() {
    local x1=$1 y1=$2 x2=$3 y2=$4 btn=${5:-1} ax1 ay1 ax2 ay2
    _qa_pre_input
    read -r ax1 ay1 <<< "$(adapter_to_screen "$x1" "$y1")"
    read -r ax2 ay2 <<< "$(adapter_to_screen "$x2" "$y2")"
    dbg "drag vp=($x1,$y1)→($x2,$y2) abs=($ax1,$ay1)→($ax2,$ay2) btn=$btn"
    driver_input_move "$ax1" "$ay1"
    sleep 0.1
    # Atomic press+motion so DRAW registers a real drag-start (see driver note).
    driver_input_button_move down "$btn" $(( ax1 + 1 )) "$ay1"
    # the press must be seen on its own frame before the pointer moves on: an
    # idle app polls slowly (DRAW: 15 fps, ~66ms) and a press + jump read in one
    # frame starts the stroke at the END point (a dot, not a line)
    sleep 0.15
    driver_input_move "$ax2" "$ay2"
    sleep 0.15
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
    read -r ax ay <<< "$(adapter_to_screen "$x" "$y")"
    dbg "hover vp=($x,$y) abs=($ax,$ay)"
    driver_input_move "$ax" "$ay"
    sleep 0.05
}

# mouse_down X Y [button=1] / mouse_up [button=1] — split press / release for
# multi-step gestures the atomic click()/drag() can't express: hold a button, do
# something (move, tap a key), then release. The press carries a 1px motion so
# SDL2 registers a real button-with-motion event (same reason drag() does).
mouse_down() {
    local x=$1 y=$2 btn=${3:-1} ax ay
    _qa_pre_input
    read -r ax ay <<< "$(adapter_to_screen "$x" "$y")"
    dbg "mouse_down vp=($x,$y) abs=($ax,$ay) btn=$btn"
    driver_input_move "$ax" "$ay"
    sleep 0.06
    driver_input_button_move down "$btn" $(( ax + 1 )) "$ay"
    sleep 0.15   # its own frame before any motion (see drag)
}
mouse_up() {
    local btn=${1:-1}
    dbg "mouse_up btn=$btn"
    driver_input_button up "$btn"
    sleep 0.08
}

# scroll_up / scroll_down at logical-pixel coords
scroll_up() {
    local ax ay; read -r ax ay <<< "$(adapter_to_screen "$1" "$2")"
    _qa_pre_input; driver_input_move "$ax" "$ay"; sleep 0.05
    driver_input_scroll up 1; sleep 0.05
}
scroll_down() {
    local ax ay; read -r ax ay <<< "$(adapter_to_screen "$1" "$2")"
    _qa_pre_input; driver_input_move "$ax" "$ay"; sleep 0.05
    driver_input_scroll down 1; sleep 0.05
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
    for combo in "$@"; do
        driver_input_key "$combo"
    done
    sleep 0.1
}

# Move the cursor to an inert corner so the app's crosshair overlay doesn't appear
# in canvas snap regions. Logical (50,60) is an inert spot for DRAW.
park_mouse() {
    local ax ay
    read -r ax ay <<< "$(adapter_to_screen 50 60)"
    dbg "park_mouse → abs ($ax,$ay)"
    driver_input_move "$ax" "$ay"
    sleep 0.05
}

# wait N seconds with a message
wait_for() {
    local secs=$1 msg=${2:-"settling..."}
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
native_path() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi
}
