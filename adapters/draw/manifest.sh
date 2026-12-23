#!/usr/bin/env bash
# adapters/draw/manifest.sh — the DRAW adapter (reference).
#
# The ENTIRE app-specific integration surface for DRAW (a QB64-PE pixel editor).
# The core sources this after the driver, then calls the adapter_* facts below.
# Everything here is ported from DRAW/QA/draw-qa.sh — only the calls that cross
# the seam (capture → driver, geometry math kept app-local) were adapted.
#
# QB64-PE exposes no stable window id, so we match by title "DRAW v" + pid.

# ── DRAW locations ───────────────────────────────────────────────────────────
# DRAW's QA/draw-qa.sh sets DRAW_ROOT; run directly, the DRAW checkout is the
# current folder or its parent (from QA/).
if [[ -z "${DRAW_ROOT:-}" ]]; then
    for _d in "$PWD" "$PWD/.."; do
        [[ -f "$_d/DRAW.BAS" ]] && { DRAW_ROOT=$(cd "$_d" && pwd); break; }
    done
    unset _d
fi
[[ -n "${DRAW_ROOT:-}" ]] || { echo "ERROR: set DRAW_ROOT to your DRAW checkout (or run from it, or from its QA folder)" >&2; exit 1; }
# Overridable so a scratch/alternate binary can be exercised without disturbing
# the tree's DRAW.run (e.g. validating a crash trap against a deliberately-broken
# build). Still launched from DRAW_ROOT so asset paths resolve.
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) DRAW_BIN="${DRAW_BIN:-$DRAW_ROOT/DRAW.exe}" ;;
    *)                    DRAW_BIN="${DRAW_BIN:-$DRAW_ROOT/DRAW.run}" ;;
esac

# ── 1. Identity ──────────────────────────────────────────────────────────────
ADAPTER_NAME="${QA_PROJECT:-DRAW}"          # report title / project name
ADAPTER_TESTS_DIR="$DRAW_ROOT/QA/tests"     # absolute — DRAW's tests live in its repo
ADAPTER_APP_ROOT="$DRAW_ROOT"               # the checkout under test (bin/qa-dash shows its branch)
# known failures: QA/known-failures.txt (the default, beside the tests)
ADAPTER_TARGET_FILE="$DRAW_ROOT/.claude/qa-target.txt"

WINDOW_TITLE="DRAW v"
# No splash in any DRAW a run starts - including the ones a test starts itself
# (batch exports, a second instance, CLI checks) on a scratch config whose
# SPLASH_ENABLED is the factory 1: on mac / Windows they showed it on the real
# screen (2026-12-16). A test that wants the splash: unset DRAW_NO_SPLASH there.
export DRAW_NO_SPLASH=1
# A native crash (SIGSEGV ...) ends DRAW with a backtrace on stderr and exit 128+N,
# not the OS crash box: on the Mac one stayed over the canvas through the next run
# (2026-12-17). DRAW's native/crash_exit.h; QA_SYNC runs get it anyway.
export DRAW_CRASH_EXIT=1
# Crash reports into this run's own folder (DRAW_CRASH_DIR), not the shared
# <Desktop>/DRAW-log/DRAW-crash-logs: there a crash of one -j worker, another run
# or a bisect build failed every test that was running beside it with "new crash
# report" (2026-12-16). Same default as the runner's RESULTS_DIR (sourced later).
QA_CRASH_DIR="${QA_RESULTS_DIR:-${QA_HARNESS_ROOT:-.}/results}/crash-logs"
mkdir -p "$QA_CRASH_DIR" 2>/dev/null
QA_CRASH_DIR="$(cd "$QA_CRASH_DIR" 2>/dev/null && pwd || echo "$QA_CRASH_DIR")"
if command -v cygpath >/dev/null 2>&1; then export DRAW_CRASH_DIR="$(cygpath -m "$QA_CRASH_DIR")"; else export DRAW_CRASH_DIR="$QA_CRASH_DIR"; fi
DRAW_PID=""
DRAW_WID=""
# app state a test can change (a relaunch) - handed back from the watchdog's
# per-test subshell to the runner (core/runner.sh _run_test_guarded)
ADAPTER_STATE_VARS="DRAW_PID DRAW_WID"
DRAW_EXTRA_ARGS="${DRAW_EXTRA_ARGS:-}"
# Per-test DRAW --option overrides, computed from a test file's `# QA-OPTIONS:`
# line by adapter_pre_launch. Reset each test so options never leak forward.
DRAW_TEST_OPTIONS=""

# ── QA config isolation ───────────────────────────────────────────────────────
# DRAW is always launched with --config DRAW.qa.cfg, so runs are deterministic
# and never read or write the user's own DRAW.cfg. See draw-qa.sh for the why.
QA_CFG="$DRAW_ROOT/QA/DRAW.qa.cfg"

# Deterministic geometry — every value the coordinate maths below depends on must
# be explicit here; a 0 means "auto-detect" to DRAW and breaks the model.
# UI_SCALE MUST stay 0 (SCREEN_init only honors an explicit SCREEN_WIDTH/HEIGHT in
# pure Auto mode); with a UI_SCALE master set, DRAW re-derives the viewport from
# desktop/scale and the model below stops matching.
# STOCK_DEFAULT_LAYOUT=0: the dock tests arrange panels in Default and read the
# result from this file (DRAW's default 1 would ask for a workspace name instead;
# tests/workspace-stock-default.sh turns it on for itself).
# DRAWER_MINI_PALETTE=1: the suite was written with the Drawer's mini palette
# (DRAW's default became off, 2026-11-10); drawer-minipal-off.sh turns it off.
# WORKSPACE=default + WORKSPACE_HOME=default: DRAW 2.9.1+ starts in DEFAULT 2 and hides the
# plain Default from its lists (Rick 2026-11-20); the suite was written in the plain Default
# (the no-overlay base) and switches back to it by name ("workspace: default"), so pin both.
# SELECTION_BAR=FALSE: the Tool Options bar (DRAW's tool-options branch: a dock row for
# most tools) stays off, so no test's geometry moves when it shows; the bar's own tests
# turn it on with "# QA-OPTIONS: SELECTION_BAR=TRUE" (2026-11-19)
# NEW_IMAGE_ON_STARTUP=0: DRAW 2026-12-07+ opens File > New's NEW IMAGE dialog when it
# starts with no file - every test starts on the bare canvas; the dialog's tests open it
# SCALE_RATIO_NEW_IMAGE=1: DRAW 3.0.0 draws NEW IMAGE at half the UI scale by default
# (0.5); the suite reads its controls at the UI scale, so pin the ratio to 1
# TEXTMODE_PANEL=FALSE: DRAW 2026-12-12+ shows a TEXTMODE dock panel with a TEXTMODE layer
# and slims the Text bar to TEXTMODE + KIND; the suite drives the Text bar's TEXTMODE
# controls, so the panel stays off - its own test turns it on (--option TEXTMODE_PANEL=TRUE)
# WORKSPACE_TEXTMODE_ON_OPEN=0: DRAW 2026-12-13+ switches to the TEXTMODE workspace when a
# file opens on a TEXTMODE layer; tests that open text art keep their layout - its own test
# turns it on (workspace-textmode-open.sh)
# LAYER_PROPS_PANEL=FALSE: DRAW 2026-12-14+ shows a LAYER PROPERTIES dock panel under the
# Layers panel while a code layer is current; the code-layer tests keep their layout - its
# own test turns it on (code-layer-inputs.sh: --option LAYER_PROPS_PANEL=TRUE)
# DRAW_STRING_PANEL=FALSE: DRAW 2026-12-21+ shows a DRAW STRING dock panel in a row under
# the canvas while a DRAW string layer is current; the DRAW string tests keep their layout -
# its own test turns it on (draw-string-panel.sh)
# SPLASH_ENABLED=0: the splash fades in, holds and fades out (0.4 + 1.0 + 0.4 s) on
# every launch - ~2 s x ~1000 launches a suite; no test reads it (Rick 2026-12-14).
# A test that wants it: "# QA-OPTIONS: SPLASH_ENABLED=1"
_qa_cfg_overrides() {
    cat <<'OVERRIDES'
UI_SCALE=0
DISPLAY_SCALE=2
TOOLBAR_SCALE=2
SCREEN_WIDTH=958
SCREEN_HEIGHT=514
LAYER_PANEL_WIDTH=120
LAYERS_PANEL_DOCK_EDGE=LEFT
TOOLBOX_DOCK_EDGE=RIGHT
DEFAULT_CANVAS_SIZE_W=320
DEFAULT_CANVAS_SIZE_H=200
DEFAULT_PALETTE=ANSI32 (32)
PALETTE_CHIP_WIDTH=16
PALETTE_CHIP_HEIGHT=8
PALETTE_MAX_CHIPS_PER_ROW=32
PALETTE_MAX_ROWS=3
PALETTE_MIN_ROWS=1
SOUNDS_ENABLED=FALSE
MUSIC_ENABLED=FALSE
STOCK_DEFAULT_LAYOUT=0
WORKSPACE_SAVE_PROMPT=0
WORKFLOW_BAR=0
LAYER_PANEL_BAR=OFF
FPS_IDLE=60
DRAWER_MINI_PALETTE=1
SELECTION_BAR=FALSE
WORKSPACE=default
WORKSPACE_HOME=default
NEW_IMAGE_ON_STARTUP=0
SCALE_RATIO_NEW_IMAGE=1
TEXTMODE_PANEL=FALSE
WORKSPACE_TEXTMODE_ON_OPEN=0
LAYER_PROPS_PANEL=FALSE
DRAW_STRING_PANEL=FALSE
SPLASH_ENABLED=0
OVERRIDES
    # [Windows] the OS enforces DRAW's window minimum on every resize (Xvfb has
    # no window manager, so Linux never does): its chrome needs 516 rows, and a
    # 514-row window snaps to 516 - pin 516 so the model matches the window
    [[ "${QA_OS:-}" == Windows ]] && echo "SCREEN_HEIGHT=516"
    # [macOS] since QB64-PE #786 a window is sized in points: each image pixel is
    # backing x backing physical pixels, so DISPLAY_SCALE 1 on Retina gives the
    # same 2 physical px per viewport px as everywhere else
    local ds=2
    (( QA_BACKING > 1 && 2 % QA_BACKING == 0 )) && ds=$(( 2 / QA_BACKING ))
    # QA_PIN_DISPLAY_SCALE=N: run DRAW at that DISPLAY_SCALE (the viewport stays
    # 958x514, the window is N x that) - QA_PIN_DISPLAY_SCALE=1 on Linux gives DRAW
    # the scales a Retina Mac run has, to reproduce its failures here
    [[ "${QA_PIN_DISPLAY_SCALE:-}" =~ ^[1-4]$ ]] && ds=$QA_PIN_DISPLAY_SCALE
    (( ds == 2 )) && return 0
    echo "DISPLAY_SCALE=$ds"
    # The TOOLBAR_SCALE=2 pin sizes the toolbox (viewport px) AND the Preview, message /
    # input boxes, pickers, Color Mixer and Browser (window px): at DISPLAY_SCALE 1 those
    # came out twice as big as everything around them (seen on the Mac, 2026-12-20). The
    # ratios pin the toolbox family alone; the rest then follow DISPLAY_SCALE.
    if (( ds == 1 )); then
        echo "TOOLBAR_SCALE=0"
        echo "SCALE_RATIO_TOOLBAR=2"
        echo "SCALE_RATIO_ORGANIZER=2"
        echo "SCALE_RATIO_DRAWER=2"
        echo "SCALE_RATIO_FLYOUT=2"
        echo "SCALE_RATIO_TOOLTIP=2"
    fi
    return 0
}

# physical pixels per window-image pixel: 2 on a Retina Mac (QB64-PE #786 sizes
# windows in points), 1 elsewhere
QA_BACKING=$(driver_backing_scale 2>/dev/null)
[[ "$QA_BACKING" =~ ^[0-9]+$ ]] || QA_BACKING=1

# FPS_IDLE=60: DRAW reads input at its full rate even when idle (default 15 fps,
# ~66ms frames), so a press + move or two quick clicks are never folded into one
# idle frame - tests start on an idle DRAW (wait-until-painted).

# QA_USER_PROFILE=1: test with the USER's own settings instead of the factory
# defaults - DRAW.qa.cfg is built from a copy of their DRAW.cfg (QA_USER_CFG,
# default ~/.config/DRAW/DRAW.cfg) and only the geometry / sound / pacing pins
# below are applied, and each launch gets fresh scratch copies of their config
# and data folders (workspaces, bindings, drawer sets) as XDG_CONFIG_HOME /
# XDG_DATA_HOME - so a test sees their workspace and keys, and never writes to
# the real files. [Linux/macOS] (Windows: not wired yet.)
QA_USER_PROFILE=${QA_USER_PROFILE:-0}
QA_USER_CFG=${QA_USER_CFG:-${XDG_CONFIG_HOME:-$HOME/.config}/DRAW/DRAW.cfg}
QA_USER_CONFIG_DIR=${QA_USER_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/DRAW}
QA_USER_DATA_DIR=${QA_USER_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/DRAW}
# QA_USER_SCREEN=WxH@S: the viewport and scale the user's DRAW really runs at
# (e.g. 1152x648@3 = a 3840x2160 desktop at UI_SCALE=3: 90% of the desktop / 3);
# the Xvfb screen must hold it (QA_XVFB_RES=3840x2160). Unset = the QA 958x514@2.
QA_USER_SCREEN=${QA_USER_SCREEN:-}
_qa_user_overrides() {
    # what the coordinate model needs explicit (0 = auto breaks it), plus quiet
    # and full-rate input; everything else stays the user's
    if [[ "$QA_USER_SCREEN" =~ ^([0-9]+)x([0-9]+)@([0-9]+)$ ]]; then
        _qa_cfg_overrides | grep -E '^(UI_SCALE|SOUNDS_ENABLED|MUSIC_ENABLED|WORKSPACE_SAVE_PROMPT|FPS_IDLE|NEW_IMAGE_ON_STARTUP|SPLASH_ENABLED)='
        echo "SCREEN_WIDTH=${BASH_REMATCH[1]}"
        echo "SCREEN_HEIGHT=${BASH_REMATCH[2]}"
        echo "DISPLAY_SCALE=${BASH_REMATCH[3]}"
        echo "TOOLBAR_SCALE=${BASH_REMATCH[3]}"
        return 0
    fi
    _qa_cfg_overrides | grep -E '^(UI_SCALE|DISPLAY_SCALE|TOOLBAR_SCALE|SCALE_RATIO_(TOOLBAR|ORGANIZER|DRAWER|FLYOUT|TOOLTIP)|SCREEN_WIDTH|SCREEN_HEIGHT|SOUNDS_ENABLED|MUSIC_ENABLED|WORKSPACE_SAVE_PROMPT|FPS_IDLE|NEW_IMAGE_ON_STARTUP|SPLASH_ENABLED)='
}

# Build DRAW.qa.cfg from DRAW.cfg.default with the overrides above applied.
# Re-asserts the overrides on EVERY call (startup + before each test launch) — it
# does NOT cache-and-skip. DRAW's CONFIG_save writes its live config back to the
# --config file on exit, which can flip a pinned override, and a cached cfg would
# make that clobbered value sticky. Ported from draw-qa.sh _ensure_qa_cfg.
adapter_ensure_config() {
    if [[ ! -f "$DRAW_ROOT/DRAW.cfg.default" ]]; then
        echo "ERROR: $DRAW_ROOT/DRAW.cfg.default not found — cannot build QA config" >&2
        exit 1
    fi
    local existed=0; [[ -f "$QA_CFG" ]] && existed=1
    local base="$DRAW_ROOT/DRAW.cfg.default" ovr=_qa_cfg_overrides
    if [[ "$QA_USER_PROFILE" == 1 ]]; then
        if [[ ! -f "$QA_USER_CFG" ]]; then
            echo "ERROR: QA_USER_PROFILE=1 but $QA_USER_CFG not found" >&2
            exit 1
        fi
        base="$QA_USER_CFG"; ovr=_qa_user_overrides
    fi
    # one pass in bash (was a grep + sed per override: ~2 s a test under Git Bash):
    # each override replaces every line of its key, the rest are appended in order
    local line key out="" order=()
    local -A ov=() used=()
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        key=${line%%=*}
        [[ -n "${ov[$key]+x}" ]] || order+=("$key")
        ov[$key]=$line
    done < <($ovr)
    while IFS= read -r line || [[ -n "$line" ]]; do
        key=${line%%=*}
        if [[ "$line" == *=* && -n "${ov[$key]+x}" ]]; then out+=${ov[$key]}$'\n'; used[$key]=1
        else out+=$line$'\n'; fi
    done < "$base"
    for key in "${order[@]}"; do [[ -n "${used[$key]+x}" ]] || out+=${ov[$key]}$'\n'; done
    printf '%s' "$out" > "$QA_CFG"
    [[ $existed -eq 0 ]] && echo "Created QA config: $QA_CFG"
}
ADAPTER_CONFIG="$QA_CFG"

# Build the cfg now, at source-time, so the geometry block below can read it.
adapter_ensure_config
DRAW_CFG="$QA_CFG"

# ── parse DRAW.cfg ────────────────────────────────────────────────────────────
_cfg() { [[ -n "$DRAW_CFG" ]] && grep -m1 "^${1}=" "$DRAW_CFG" 2>/dev/null | cut -d= -f2 | tr -d '[:space:]'; }

# ${x:-1} is NOT enough — it only substitutes when x is unset/empty, and DRAW
# writes a literal 0 to mean "auto-detect". A zero scale collapses every click
# onto the window origin and crops captures to 0x0.
_num_or() {
    local v=$1 fallback=$2
    [[ "$v" =~ ^[0-9]+$ ]] && [[ "$v" -gt 0 ]] && { echo "$v"; return; }
    echo "$fallback"
}

# physical pixels per viewport pixel = DRAW's DISPLAY_SCALE x backing scale. [Windows] needs
# QB64-PE with #786 (2026-10-10): before it, windows opened shrunk by the monitor
# content scale and the geometry check fails.
DISPLAY_SCALE=$(( $(_num_or "$(_cfg DISPLAY_SCALE)" 1) * QA_BACKING ))   # physical px per viewport px
QA_DRAW_DS=$(_num_or "$(_cfg DISPLAY_SCALE)" 1)                     # DRAW's own (what its panel scales are relative to)

# `# QA-DISPLAY-SCALE: 2` in a test's header: its expected sizes are DRAW's at that
# DISPLAY_SCALE - a panel's Scale is relative to it (1x is half of Auto at 2, Auto
# itself at 1) and the TOOLBAR_SCALE pin sizes the floating panels (Color Mixer,
# ACP, Pen ...) over it, so they come out twice as big at 1. A Retina Mac run pins
# DISPLAY_SCALE 1 (the window is sized in points, see _qa_cfg_overrides): there such
# a test is skipped with the reason instead of failing (~40 tests failed every Mac
# run on this, 2026-12-16). The runner asks through adapter_skip_reason.
# QA_DS_RUN_ALL=1 runs them anyway - with QA_PIN_DISPLAY_SCALE=1 on Linux, to find the
# tags that are no longer needed.
adapter_skip_reason_v() {   # -> ADAPTER_OUT
    local want=""
    ADAPTER_OUT=""
    _qa_header "$1" '^#[[:space:]]*QA-DISPLAY-SCALE:[[:space:]]*([0-9]+)' 2 40 && want=${BASH_REMATCH[1]}
    [[ -z "$want" || "$want" == "$QA_DRAW_DS" ]] && return 0
    [[ "${QA_DS_RUN_ALL:-}" == 1 ]] && return 0 # (run it anyway: is the tag still needed? - DRAW 2026-12-21)
    local why="QA_PIN_DISPLAY_SCALE"
    (( QA_BACKING > 1 )) && why="Retina: the window is sized in points - until QB64-PE #789, native pixel density"
    ADAPTER_OUT="QA-DISPLAY-SCALE: written for DRAW at DISPLAY_SCALE $want - this run pins $QA_DRAW_DS ($why)"
}
adapter_skip_reason() { adapter_skip_reason_v "$1"; [[ -n "$ADAPTER_OUT" ]] && echo "$ADAPTER_OUT"; return 0; }

# Window decoration height — detected after window creation (always 0 here; see
# driver_detect_decoration_height). Override with DECORATION_H=22.
DECORATION_H=${DECORATION_H:-0}

VIEWPORT_W=$(_num_or "$(_cfg SCREEN_WIDTH)" 904)
VIEWPORT_H=$(_num_or "$(_cfg SCREEN_HEIGHT)" 510)
LAYER_PANEL_W=$(_num_or "$(_cfg LAYER_PANEL_WIDTH)" 100)
LAYERS_DOCK=$(_cfg LAYERS_PANEL_DOCK_EDGE); LAYERS_DOCK=${LAYERS_DOCK:-LEFT}
TOOLBOX_DOCK=$(_cfg TOOLBOX_DOCK_EDGE);    TOOLBOX_DOCK=${TOOLBOX_DOCK:-RIGHT}
TOOLBAR_SCALE=$(_num_or "$(_cfg TOOLBAR_SCALE)" 2)
CANVAS_W=$(_num_or "$(_cfg DEFAULT_CANVAS_SIZE_W)" 320)
CANVAS_H=$(_num_or "$(_cfg DEFAULT_CANVAS_SIZE_H)" 200)

# Derived chrome sizes (internal viewport pixels, matching DRAW's layout constants)
MENU_BAR_H=12
STATUS_H=11

# Bottom chrome band below the canvas — a CONSERVATIVE reservation, NOT the real
# palette strip. It only has to be >= the actual chrome so the canvas work area
# never overlaps it. Do NOT use PAL_Y to click a palette chip.
PALETTE_H=30

# Palette-name dropdown button — the click target that opens the palette menu.
PAL_NAME_X_OFFSET=80   # from the right edge
PAL_NAME_Y=$(( VIEWPORT_H - STATUS_H - 6 ))  # ≈497, inside the strip's 491..502 band
TOOLBAR_W=$(( 47 * TOOLBAR_SCALE + 2 ))   # TB_COLS*TB_BTN_W*TB + gaps + 2
# the toolbox's default rows, as this checkout has them (7 up to DRAW 2.x, 8 with the vector tools)
TB_ROWS_NOW=$(sed -nE 's/^CONST TB_ROWS *= *([0-9]+).*/\1/p' "$DRAW_ROOT/GUI/TOOLBAR.BI" 2>/dev/null | head -1)
TOOLBAR_H=$(( (${TB_ROWS_NOW:-7} * 12 - 1) * TOOLBAR_SCALE ))   # TB_ROWS*TB_BTN_H*TB + gaps
ORGANIZER_H=$(( 32 * TOOLBAR_SCALE ))      # 3 rows × 10 × TB + 2 gaps × TB

# Convenience aliases used by tests
VP_W=$VIEWPORT_W
VP_H=$VIEWPORT_H

# Canvas work area in viewport pixels
if [[ "$LAYERS_DOCK" == "LEFT" ]]; then
    WORK_LEFT=$LAYER_PANEL_W
    WORK_RIGHT=$(( VIEWPORT_W - TOOLBAR_W ))
else
    WORK_LEFT=$TOOLBAR_W
    WORK_RIGHT=$(( VIEWPORT_W - LAYER_PANEL_W ))
fi
WORK_TOP=$MENU_BAR_H
WORK_BOTTOM=$(( VIEWPORT_H - STATUS_H - PALETTE_H ))
WORK_W=$(( WORK_RIGHT - WORK_LEFT ))
WORK_H=$(( WORK_BOTTOM - WORK_TOP ))

# Canvas top-left within work area (centred)
CANVAS_OFFSET_X=$(( WORK_LEFT + (WORK_W - CANVAS_W) / 2 ))
CANVAS_OFFSET_Y=$(( WORK_TOP  + (WORK_H - CANVAS_H) / 2 ))

# Centre of the canvas in viewport pixels
CANVAS_CX=$(( CANVAS_OFFSET_X + CANVAS_W / 2 ))
CANVAS_CY=$(( CANVAS_OFFSET_Y + CANVAS_H / 2 ))

# ── panel geometry (viewport pixels) for test snap regions ────────────────────
if [[ "$TOOLBOX_DOCK" == "RIGHT" ]]; then
    TB_X=$(( VIEWPORT_W - TOOLBAR_W ))
else
    TB_X=0
fi
TB_Y=$MENU_BAR_H
TB_W=$TOOLBAR_W
TB_H=$TOOLBAR_H

if [[ "$LAYERS_DOCK" == "LEFT" ]]; then
    LP_X=0
else
    LP_X=$(( VIEWPORT_W - LAYER_PANEL_W ))
fi
# LAYER_PANEL_render sets panelY% = 0 — anchored to the TOP of the window.
LP_Y=0
LP_W=$LAYER_PANEL_W
# menu-bar x offset vs the 100px layer panel the fixed menu coordinates were
# measured with (the menu bar starts where the left, full-height layers end)
MENU_DX=$(( LAYER_PANEL_W - 100 ))
LP_H=$(( VIEWPORT_H - MENU_BAR_H - STATUS_H - PALETTE_H ))

# Aliases used by new-layer.sh
LAYER_PANEL_X=$LP_X
LAYER_PANEL_Y=$LP_Y
LAYER_PANEL_H=$LP_H

# Palette strip position & size
PAL_X=0
PAL_Y=$(( VIEWPORT_H - STATUS_H - PALETTE_H ))
PAL_W=$VIEWPORT_W
PAL_H=$PALETTE_H

# Absolute click target for the palette-name dropdown button
PAL_NAME_X=$(( VIEWPORT_W - PAL_NAME_X_OFFSET ))

# ── window position (client-area origin, via the driver) ─────────────────────
WIN_ABS_X=""
WIN_ABS_Y=""

# Refresh cached window position. Delegates the xwininfo math to the driver; the
# driver returns the reparenting-aware client-area origin. Ported from
# draw-qa.sh _update_win_pos.
_update_win_pos() {
    local ax ay w h
    if declare -F driver_window_bounds_by_title_v >/dev/null; then   # (no subshell: Windows)
        DRIVER_OUT=""; driver_window_bounds_by_title_v "$WINDOW_TITLE" "$DRAW_PID"
        read -r ax ay w h <<< "$DRIVER_OUT"
    else
        read -r ax ay w h < <(driver_window_bounds_by_title "$WINDOW_TITLE" "$DRAW_PID")
    fi
    if [[ -n "$ax" && -n "$ay" ]]; then
        WIN_ABS_X=$ax
        WIN_ABS_Y=$ay
    else
        WIN_ABS_X=0
        WIN_ABS_Y=0
    fi
}

# ── 4. Logical → screen mapping (the seam) ───────────────────────────────────
# Ported from draw-qa.sh _abs. DECORATION_H skips the title bar so (0,0) maps to
# the client-area origin; each logical pixel is DISPLAY_SCALE physical pixels.
adapter_to_screen() { adapter_to_screen_v "$@"; echo "$ADAPTER_OUT"; }
adapter_to_screen_v() {   # -> ADAPTER_OUT
    [[ -z "$WIN_ABS_X" ]] && _update_win_pos
    ADAPTER_OUT="$(( WIN_ABS_X + $1 * DISPLAY_SCALE )) $(( WIN_ABS_Y + DECORATION_H + $2 * DISPLAY_SCALE ))"
}
# DRAW's tests call `_abs vx vy` directly when they drop to raw xdotool for
# multi-step gestures (pan, hold-key drags, mid-drag key taps). Expose it under
# that name — same as draw_focus below. Without this the tests get empty coords
# ("" ""), the gesture is a no-op, and every _abs-using test fails "regions
# identical". (Missed in the initial port; found dogfooding the full suite.)
_abs() { adapter_to_screen "$@"; }

# ── 3. Window match — returns the CLIENT rect: "X Y W H" (physical px) ────────
# X/Y = client origin; W/H = viewport × DISPLAY_SCALE (what the core crops to for
# a full-window capture, matching draw-qa.sh _capture_client_area).
adapter_window_bounds() {
    adapter_window_bounds_v; echo "$ADAPTER_OUT"
}
adapter_window_bounds_v() {   # the same into ADAPTER_OUT (core: no subshell)
    _update_win_pos
    ADAPTER_OUT="$WIN_ABS_X $(( WIN_ABS_Y + DECORATION_H )) $(( VIEWPORT_W * DISPLAY_SCALE )) $(( VIEWPORT_H * DISPLAY_SCALE ))"
}

# ── focus (lightweight — used by capture; no cursor jiggle) ──────────────────
# Ported from draw-qa.sh draw_focus. Also exposed to tests under that name.
draw_focus() {
    [[ -z "$DRAW_WID" ]] && return
    if ! driver_window_title "$DRAW_WID" &>/dev/null; then
        local new_wid
        new_wid=$(driver_window_find "$DRAW_PID" "$WINDOW_TITLE")
        [[ -n "$new_wid" ]] && DRAW_WID="$new_wid"
    fi
    # Offscreen (our Xvfb, no window manager): nothing to activate or wait for -
    # the X focus alone (once per input; was activate --sync + focus --sync + 50 ms)
    if [[ -n "${QA_IN_XVFB:-}" && "${QA_OS:-Linux}" == Linux ]] && declare -F driver_window_focus >/dev/null; then
        driver_window_focus "$DRAW_WID"
        return 0
    fi
    # already in front (the driver can tell): nothing to activate or wait for - this
    # runs before every input (Windows: 50 ms each, ~1.2 s a test)
    declare -F driver_window_is_front >/dev/null && driver_window_is_front "$DRAW_WID" && return 0
    driver_window_activate "$DRAW_WID"
    sleep 0.05
}
adapter_focus() { draw_focus; }

# ── 6. pre-input hook (wake DRAW from idle before each dispatched input) ──────
# Ported from draw-qa.sh wake_draw. DRAW drops to 13fps when idle and can miss a
# modifier combo mid-chord; a 1px cursor jiggle sets FRAME_IDLE% = FALSE, keeping
# it at active fps long enough for the key event to register. Exposed to tests as
# wake_draw AND wired as the core's adapter_pre_input hook.
wake_draw() {
    _update_win_pos
    draw_focus
    local ax ay
    adapter_to_screen_v 50 60; read -r ax ay <<< "$ADAPTER_OUT"
    driver_input_move "$ax" "$ay"
    driver_input_move_rel 1 0
    sleep 0.03
    driver_input_move_rel -1 0
    sleep 0.03
}
# Before each dispatched input, match the ORIGINAL draw-qa.sh: its click/drag/key/
# type_text did `draw_focus` only — a lightweight window focus, NOT a cursor
# jiggle. wake_draw (mouse move-to-park + jiggle) is a SEPARATE helper tests call
# explicitly before an idle-sensitive combo. Wiring wake_draw as the per-input
# hook made every key first move+jiggle the cursor, which perturbed mode-sensitive
# combos (text ctrl+u underline, polygon ctrl+z undo) → "regions identical".
adapter_pre_input() {
    draw_focus
    # Jiggle the cursor IN PLACE (±1px, nets to zero — no reposition) so DRAW's
    # idle detector (FRAME_IDLE% via a mouseMoved% event) wakes and the following
    # input isn't dropped. This is the best of both: it wakes like wake_draw but,
    # unlike wake_draw, it does NOT move the cursor to a park spot — that absolute
    # move is what perturbed mode-sensitive combos (text Ctrl+U, polygon Ctrl+Z).
    # Plain draw_focus alone (no jiggle) left DRAW idle, so drag-paint tests
    # (edit-stroke-selection, layer-group-auto-layer) dropped their stroke.
    driver_input_move_rel 1 0
    driver_input_move_rel -1 0
}

# canvas_focus [restore_key] — give DRAW focus by clicking the canvas centre with
# the Move tool (non-destructive), then optionally restore the prior tool. NOT
# selection-neutral once groups are involved — after selecting a layer, prefer
# `key <tool>`. Ported from draw-qa.sh. Uses the core input aliases key/click.
canvas_focus() {
    local restore_key=${1:-""}
    key v            # Move tool — non-destructive click
    sleep 0.05
    click "$CANVAS_CX" "$CANVAS_CY"
    sleep 0.1
    if [[ -n "$restore_key" ]]; then
        key "$restore_key"
        sleep 0.05
    fi
}

# open_effect <category_index> <child_index>
# Navigate DRAW's EFFECTS menu flyout categories: open EFFECTS, click the
# category row (opens its flyout), then click the child effect.
# EFFECTS root is at viewport (395,6). Dropdown rows START at subY=14 (so row
# centres are 20 + N*12). Each category flyout is anchored to its parent row's
# top and drawn to the RIGHT of the dropdown, starting at the dropdown's right
# edge (~x=454 viewport). The dropdown is sized to its VISIBLE rows (the 9 short
# category labels), so every flyout's LEFT edge is at ~454 regardless of category
# — click the child over the label near that left edge (x~490), NOT a fixed
# centre (older code used 560, which overshoots the right edge of the narrower
# flyouts like TEXTURE). Child rows start at genY+2, 12px tall, so child centre
# y = 22 + cat*12 + child*12.
# Categories: 0=ADJUST 1=STYLIZE 2=LAYER FX 3=DISTORT 4=PIXELATE 5=NOISE 6=RENDER
#             7=SHAPE 8=TEXTURE
open_effect() {
    local cat=$1 child=$2
    # 2026-08-15: the EFFECTS menu pins Redo/Recall/Blend Last Effect + a divider.
    # 2026-08-31 (BUG-R): two effect-modifier checkboxes — CLIP EFFECT TO SELECTION
    # and USE SELECTION AS SHAPE — moved from the SELECT menu to the TOP of EFFECTS,
    # above the last-effect trio. So the pinned block is now 5 items + 1 divider:
    # 5*MENU_ITEM_HEIGHT(12) + MENU_DIVIDER_HEIGHT(5) = 65px.
    local top=65
    local caty=$(( 20 + top + cat * 12 ))            # category row centre
    local childy=$(( 22 + top + cat * 12 + child * 12 ))  # child row centre
    # x measured with the 100px layer panel docked LEFT (full height): the menu
    # bar starts where it ends, so shift by MENU_DX for the pinned width
    click $(( 395 + MENU_DX )) 6           # EFFECTS root
    sleep 0.25
    click $(( 420 + MENU_DX )) "$caty"     # category row -> opens flyout
    sleep 0.25
    # child effect: the flyout's middle. 2026-11-18: the UPPERCASE menu labels widened the
    # dropdown, so its flyout starts ~589 (viewport) - x 560 now missed it to the left.
    click $(( 640 + MENU_DX )) "$childy"
    sleep 0.3
}

# ── 2. Launch / quit ─────────────────────────────────────────────────────────
# adapter_pre_launch <test_file> — runner hook, called before the per-test launch.
# Lets a test request DRAW --option overrides for its OWN launch via a magic line:
#     # QA-OPTIONS: GROUP_DRAW_AUTO_LAYER=TRUE TOOLTIPS_DISABLED=FALSE
# Turns each KEY=VALUE into a "--option KEY=VALUE" arg (DRAW's CLI override, which
# beats the .cfg). This is how a test flips a config option WITHOUT the fragile
# edit-cfg-then-relaunch dance (a mid-test relaunch disturbs window/click state).
# DRAW_TEST_OPTIONS is reset every call so options never leak into the next test.
adapter_pre_launch() {
    local test_file=$1
    DRAW_TEST_OPTIONS=""
    # QA_COV_DIR: a coverage build (DRAW DEV/qa/cov-build.sh) appends the ids of the
    # blocks it ran to $QBCOV_FILE - every DRAW of this test, the ones it starts
    # itself too (exported)
    if [[ -n "${QA_COV_DIR:-}" ]]; then
        mkdir -p "$QA_COV_DIR"
        export QBCOV_FILE="$QA_COV_DIR/$(basename "$test_file" .sh).ids"
        : > "$QBCOV_FILE"
    fi
    [[ -f "$test_file" ]] || return 0
    local line="" kv
    _qa_header "$test_file" '^[[:space:]]*#[[:space:]]*QA-OPTIONS:(.*)' && line=${BASH_REMATCH[1]}
    # A workspace saves the layout changes made in it into its file, and DRAW's
    # user workspaces folder is outside the QA config: unless the test pins its
    # own (or runs on a copied user profile), give it an empty one of its own,
    # so no run can write the user's real workspaces.
    if [[ "$QA_USER_PROFILE" != 1 && " $line " != *" WORKSPACES_DIR="* ]]; then
        local wsd="$RESULTS_DIR/draw-qa-workspaces"
        _qa_fresh_dir "$wsd"
        [[ "${QA_OS:-}" == Windows ]] && { native_path_v "$wsd"; wsd=${_NP//\//\\}; }
        DRAW_TEST_OPTIONS+=" --option WORKSPACES_DIR=$wsd"
    fi
    # The config folder (DRAW.bindings - the keymap Customize Controls writes - TDF
    # lists, AI cfg) is the user's real one unless the run copies a profile: give
    # each normal-mode test a fresh copy of it without the keymap (tests assume the
    # default keys), so no run writes the user's files. [Linux + macOS:
    # XDG_CONFIG_HOME - DRAW's $IF LINUX path code also runs on macOS (QB64-PE sets
    # LINUX there), so a Mac DRAW reads ~/.config/DRAW and honours it (checked
    # 2026-11-17: tests sharing the real folder broke later tests in a Mac run).
    # Windows reads %APPDATA% and still shares the user's.]
    #     # QA-BINDINGS: ASSETS/PRESETS/deluxepaint.bindings
    # starts the test with that file as its DRAW.bindings (repo-relative).
    QA_CONFIG_DIR=""
    if [[ "$QA_USER_PROFILE" != 1 && ( "${QA_OS:-}" == Linux || "${QA_OS:-}" == macOS ) ]]; then
        local qcfg="$RESULTS_DIR/draw-qa-config" src bfile="" _bw
        rm -rf "$qcfg"; mkdir -p "$qcfg/DRAW"
        src=$QA_USER_CONFIG_DIR   # (resolved when the adapter loaded, before any export)
        if [[ -d "$src" ]]; then
            for f in "$src"/*; do
                [[ -f "$f" ]] || continue
                case "${f##*/}" in DRAW.bindings|DRAW.cfg|DRAW.instance-*.cfg|*.log) continue ;; esac
                cp -p "$f" "$qcfg/DRAW/"
            done
        fi
        : > "$qcfg/DRAW/MIGRATED_TO_NATIVE.txt"   # (no first-run "settings moved" dialog)
        if _qa_header "$test_file" '^[[:space:]]*#[[:space:]]*QA-BINDINGS:(.*)'; then
            read -r -a _bw <<< "${BASH_REMATCH[1]}"; bfile="${_bw[*]}"
        fi
        if [[ -n "$bfile" ]]; then
            cp "$DRAW_ROOT/$bfile" "$qcfg/DRAW/DRAW.bindings" && info "Keymap: $bfile"
        fi
        export XDG_CONFIG_HOME="$qcfg"
        QA_CONFIG_DIR="$qcfg/DRAW"
    fi
    for kv in $line; do
        [[ "$kv" == *=* ]] || continue
        # [Windows] DRAW runs *_COMMAND through cmd.exe, which runs neither a .sh
        # nor a forward-slash path: use the fixture's .cmd twin, backslashed.
        if [[ "${QA_OS:-}" == Windows && "$kv" == *_COMMAND=*.sh ]]; then
            local v=${kv#*=}; v=${v%.sh}.cmd; kv="${kv%%=*}=${v//\//\\}"
        # [Windows] a POSIX path (/tmp/draw-qa-seasons) is Git Bash's: DRAW would read
        # it as C:\tmp\..., not the folder the test filled - give DRAW the real one
        elif [[ "${QA_OS:-}" == Windows && "${kv#*=}" == /* ]]; then
            native_path_v "${kv#*=}"; kv="${kv%%=*}=$_NP"
        fi
        DRAW_TEST_OPTIONS+=" --option $kv"
    done
    [[ -n "$DRAW_TEST_OPTIONS" ]] && info "Per-test DRAW options:${DRAW_TEST_OPTIONS//\\/\\\\}"   # (info is echo -e: C:\vfy would print a tab)
}

# window lookups into DRIVER_OUT - without a subshell where the driver can (each
# $(...) is a fork, ~65 ms on Windows, and the launch polls)
_dl_find_v() {
    if declare -F driver_window_find_v >/dev/null; then driver_window_find_v "$@" || DRIVER_OUT=""
    else DRIVER_OUT=$(driver_window_find "$@"); fi
}
_dl_bounds_v() {
    if declare -F driver_window_bounds_v >/dev/null; then driver_window_bounds_v "$1" || DRIVER_OUT=""
    else DRIVER_OUT=$(driver_window_bounds "$1"); fi
}

# Ported from draw-qa.sh draw_launch. Exposed to tests under that name too.
draw_launch() {
    local timeout=${1:-15}
    if [ ! -x "$DRAW_BIN" ]; then
        echo "ERROR: $DRAW_BIN not found or not executable" >&2
        QA_ABORT_REASON="$DRAW_BIN not found or not executable (rebuilt while the run was using it?)"
        exit 1
    fi
    info "Launching DRAW (--config ${QA_CFG##*/})..."
    # Capture DRAW's console ($CONSOLE) output to a per-launch log so runtime
    # errors are trappable. DRAW survives a trapped error (FatalError RESUME NEXT)
    # and — critically — a crash that recurs inside the RENDER loop never flushes a
    # crash-report FILE, so the crash-log-dir trap is blind to it. Its only trace
    # is the console line "Runtime error: Line N (in FILE) / <message>". A fresh
    # (truncated) log per launch means a grep of it sees only THIS test's output.
    DRAW_CONSOLE_LOG="${TMPDIR:-/tmp}/draw-qa-console.log"
    : > "$DRAW_CONSOLE_LOG"
    # Clear any stale developer-mode FIRE log so it is fresh per launch. Without
    # this a leftover inputs.log from an earlier --developer run makes the
    # dispatch tests (fire-*) assert against stale content in a NORMAL run instead
    # of skipping. In --developer runs DRAW recreates it during the test.
    [[ -e "$DRAW_ROOT/inputs.log" ]] && rm -f "$DRAW_ROOT/inputs.log" 2>/dev/null
    # A fresh cache dir per launch, never the user's: DRAW keeps its multi-instance
    # registry there (~/.cache/DRAW/instances), and test instances that are killed
    # leave their slots looking alive for a while - the user's own DRAW then opened
    # as "[5]" on a per-instance config. Exported, so DRAWs a test starts itself
    # (the --capture hand-off) share it. Linux + macOS read XDG_CACHE_HOME (DRAW's
    # macOS build takes the Unix branch); Windows reads LOCALAPPDATA.
    local qa_cache="$RESULTS_DIR/draw-cache"
    _qa_fresh_dir "$qa_cache"
    # QA_USER_PROFILE: the user's config + data folders, copied fresh per launch
    if [[ "$QA_USER_PROFILE" == 1 && "${QA_OS:-}" != Windows ]]; then
        local qa_ucfg="$RESULTS_DIR/draw-user-config" qa_udata="$RESULTS_DIR/draw-user-data"
        rm -rf "$qa_ucfg" "$qa_udata"; mkdir -p "$qa_ucfg" "$qa_udata"
        [[ -d "$QA_USER_CONFIG_DIR" ]] && cp -a "$QA_USER_CONFIG_DIR" "$qa_ucfg/DRAW"
        [[ -d "$QA_USER_DATA_DIR" ]] && cp -a "$QA_USER_DATA_DIR" "$qa_udata/DRAW"
        export XDG_CONFIG_HOME="$qa_ucfg" XDG_DATA_HOME="$qa_udata"
        info "User profile: ${QA_USER_CFG##*/} + copies of $QA_USER_CONFIG_DIR and $QA_USER_DATA_DIR"
    fi
    if [[ "${QA_OS:-}" == Windows ]]; then
        native_path_v "$qa_cache"; export LOCALAPPDATA="${_NP//\//\\}"
    else
        export XDG_CACHE_HOME="$qa_cache"
    fi
    # Launch from DRAW_ROOT, not QA/. DRAW never CHDIRs and resolves some assets
    # against the current directory ("./ASSETS/..."), so running elsewhere breaks
    # palette .GPL previews and friends. Redirect (not tee) so DRAW_PID stays
    # DRAW's own pid for the xdotool window search below.
    # QB64PE_NOPROMPT=y: a QB64-PE error that ON ERROR cannot trap (the _MEM
    # errors 300-315, out of memory) prints "Runtime error: ..." to the console
    # log and exits, instead of a kdialog / zenity alert - which reaches the
    # user's real desktop (D-Bus / Wayland), not the offscreen display.
    # QA_SYNC: DRAW rewrites a frame record there every frame (CORE/QA-SYNC) - the
    # core's qa_settle / wait_for end a wait once DRAW has settled. Removed first:
    # a record left by the last launch would read as this one's.
    export QA_SYNC_FILE="$RESULTS_DIR/draw-sync.bin"
    [[ -e "$QA_SYNC_FILE" ]] && rm -f "$QA_SYNC_FILE"
    local sync_opt=""
    [[ "${QA_SYNC:-1}" != 0 ]] && { native_path_v "$QA_SYNC_FILE"; sync_opt="--option QA_SYNC=$_NP"; }
    # [Windows] DRAW's data folder is %APPDATA% there, not XDG_DATA_HOME (macOS
    # DRAW takes the $IF LINUX path code and reads it): a test that moves the data
    # folder with it (presets, palettes it writes) did not move it on Windows -
    # DRAW_DATA_DIR (every OS) carries it for this launch, unless the test set it.
    local qa_ddir=""
    [[ "${QA_OS:-}" == Windows && -n "${XDG_DATA_HOME:-}" && -z "${DRAW_DATA_DIR:-}" ]] && { native_path_v "$XDG_DATA_HOME/DRAW"; qa_ddir=$_NP; }
    ( cd "$DRAW_ROOT" && { [[ -z "$qa_ddir" ]] || export DRAW_DATA_DIR="$qa_ddir"; } && QB64PE_NOPROMPT=y exec "$DRAW_BIN" --config "$QA_CFG" $DRAW_EXTRA_ARGS $DRAW_TEST_OPTIONS $sync_opt ) > "$DRAW_CONSOLE_LOG" 2>&1 &
    DRAW_PID=$!

    info "Waiting for window (up to ${timeout}s) — PID=$DRAW_PID"
    local i=0 wpoll=0.2 wn=5
    # (Windows: a window lookup is a request to the qa-io server - poll finer)
    [[ "${QA_OS:-}" == Windows ]] && { wpoll=0.05; wn=20; }
    while [[ $i -lt $(( timeout * wn )) ]]; do
        _dl_find_v "$DRAW_PID" "$WINDOW_TITLE"; DRAW_WID=$DRIVER_OUT
        [[ -n "$DRAW_WID" ]] && break
        sleep "$wpoll"
        i=$(( i + 1 ))
    done

    if [[ -z "$DRAW_WID" ]]; then
        echo "ERROR: DRAW window never appeared after ${timeout}s" >&2
        exit 1
    fi
    info "Window found: WID=$DRAW_WID"
    if ! driver_window_ready "$DRAW_WID"; then
        echo "ERROR: DRAW's window could not be made the active app - stopping rather than sending input to another app" >&2
        exit 1
    fi
    # Offscreen (our own Xvfb): no window manager - nothing to focus, park or
    # animate, so none of the waits for one.
    # Windows: activation is synchronous (qa-io activate) and nothing animates the
    # window into place - the geometry / settle waits below cover the rest (was
    # 1 s of fixed sleeps a launch).
    local nowm=0
    [[ -n "${QA_IN_XVFB:-}" && "${QA_OS:-Linux}" == Linux ]] && nowm=1
    [[ "${QA_OS:-}" == Windows ]] && nowm=1
    draw_focus
    (( nowm )) || sleep 0.3
    driver_window_activate "$DRAW_WID"
    (( nowm )) || sleep 0.2
    # Meta+Home is the KDE window manager's "park" shortcut - Linux only. On a
    # Mac DRAW gets it as Home and FLIPS the layer (an undo step in every test);
    # on Windows Win+Home minimises the other windows.
    if [[ "${QA_OS:-Linux}" == Linux ]] && (( ! nowm )); then
        info "Positioning window (Meta+Home)..."
        driver_input_seq key super+Home
        sleep 0.5   # let the WM finish the window animation
    elif [[ "${QA_OS:-Linux}" != Linux ]] && (( ! nowm )); then
        sleep 0.5
    fi
    # No WM: nothing waited above, and the window can still be QB64-PE's first
    # 640x400 one, or not mapped yet (0x0) - wait for DRAW to size it as the model
    # says: 15 s at most (a busy machine - 6 parallel workers - took over 5 s and the
    # geometry check then refused a 0x0 window, 2026-12-16)
    if (( nowm )); then
        local gx gy gw gh gn=0 gt0=$SECONDS
        while (( SECONDS - gt0 < 15 )); do
            _dl_bounds_v "$DRAW_WID"; read -r gx gy gw gh <<< "$DRIVER_OUT"
            (( ${gw:-0} >= VIEWPORT_W * DISPLAY_SCALE - 4 && ${gh:-0} >= VIEWPORT_H * DISPLAY_SCALE - 4 )) && break
            kill -0 "$DRAW_PID" 2>/dev/null || break
            sleep 0.05
        done
        # ... and stops moving (DRAW places it once sized): the same spot twice
        local px="" py=""
        while (( gn < 100 )); do
            sleep 0.05; gn=$(( gn + 1 ))
            px=$gx; py=$gy
            _dl_bounds_v "$DRAW_WID"; read -r gx gy gw gh <<< "$DRIVER_OUT"
            [[ "$gx,$gy" == "$px,$py" ]] && break
        done
    fi
    _update_win_pos
    info "Window position: ${WIN_ABS_X},${WIN_ABS_Y}"
    if [[ "$DECORATION_H" -eq 0 && "${QA_OS:-}" != Windows ]]; then   # (Windows: always 0)
        DECORATION_H=$(driver_detect_decoration_height)
    fi
    info "Decoration height: ${DECORATION_H}px"
    _verify_geometry_model
    # DRAW reports its frames (QA_SYNC): painted and settled = 10+ frames run, the
    # last 3 settled. Else (an older DRAW, QA_SYNC=0) look at the pixels.
    if _launch_settled 20; then
        # DRAW places its window during its first frames: read it again, until two
        # reads agree (the pixel wait below does the same between its captures)
        local lp="" ln=0
        while (( ln < 40 )); do
            _update_win_pos
            [[ "$WIN_ABS_X,$WIN_ABS_Y" == "$lp" ]] && break
            lp="$WIN_ABS_X,$WIN_ABS_Y"; sleep 0.05; ln=$(( ln + 1 ))
        done
        info "Window position: ${WIN_ABS_X},${WIN_ABS_Y}"
    else
        _wait_painted 20
        sleep 0.3
    fi
}

# _launch_settled SECS - DRAW has run 10+ frames and the last 3 were settled
# (its first frames draw the whole GUI, so a settled streak after them means
# painted). 1 = no frame record within 6 s, or not settled in SECS.
_launch_settled() {
    local limit=${1:-20} t0=$SECONDS f s
    [[ "${QA_SYNC:-1}" == 0 || -z "${QA_SYNC_FILE:-}" ]] && return 1
    while (( SECONDS - t0 < limit )); do
        if [[ -s "$QA_SYNC_FILE" ]]; then
            _qa_sync_get; read -r f _ s _ <<< "$_QS"
            if [[ -n "$f" ]] && (( f >= 10 && s >= 3 )); then
                info "DRAW settled after $f frames"
                return 0
            fi
        elif (( SECONDS - t0 >= 6 )); then
            return 1
        fi
        sleep 0.05
    done
    warn "DRAW had not settled after ${limit}s (frame record) - looking at its pixels"
    return 1
}
adapter_launch() { draw_launch "$@"; }

# adapter_self_launch - before a `# QA-LAUNCH: self` test (the runner skips its
# launch): the config such a test always started from. DRAW writes its config when
# it quits (the preview window's place, the dock tree, ...), so the old start -
# the runner's DRAW, quit straight away by the test - left that written config,
# and dock tests depend on it (dock-display-scale-live failed without). A plain
# start + quit from the pinned config is the same every time: do it once per
# binary + config + options and copy the result in.
adapter_self_launch() {
    local key f bt
    bt=$(stat -c %Y "$DRAW_BIN" 2>/dev/null || stat -f %m "$DRAW_BIN" 2>/dev/null)
    key=$( { cksum < "$QA_CFG"; echo "$DRAW_TEST_OPTIONS" | sed 's/--option WORKSPACES_DIR=[^ ]*//'; echo "$bt"; } | cksum | cut -d' ' -f1)
    f="$RESULTS_DIR/.qa-cfg-primed-$key"
    if [[ -s "$f" ]]; then cp "$f" "$QA_CFG"; dbg "self launch: primed config (cached)"; return 0; fi
    info "QA-LAUNCH: self - priming the config (a plain start + quit, once per binary + options)"
    draw_launch 15 && draw_quit
    draw_settle
    cp "$QA_CFG" "$f"
}

# _wait_painted SECS - until DRAW's client area shows real content (more than a
# handful of colours) and holds still. On a slower Linux host (2026-10-09)
# the first snapshot of a test caught the window before its first frames were
# drawn - one flat grey - and 12 of the first 14 tests failed on that alone.
_wait_painted() {
    local limit=${1:-20} t0=$SECONDS tmp n prev="" pos
    tmp="$(mktemp --suffix=.png 2>/dev/null || echo "/tmp/qa-paint-$$.png")"
    while (( SECONDS - t0 < limit )); do
        _update_win_pos
        pos="$WIN_ABS_X,$WIN_ABS_Y"
        if _capture_client_area "$tmp" 2>/dev/null; then
            n=$(identify -format '%k' "$tmp" 2>/dev/null || echo 0)
            if (( ${n:-0} > 16 )) && [[ "$pos" == "$prev" ]]; then
                (( SECONDS - t0 > 1 )) && info "Window painted after $(( SECONDS - t0 ))s ($n colours)"
                rm -f "$tmp"; return 0
            fi
        fi
        prev=$pos
        sleep 0.4
    done
    rm -f "$tmp"
    warn "DRAW's window still looks blank after ${limit}s - snapshots may be empty"
    return 0
}

# adapter_park_window → move+resize the DRAW window to a known desktop rect.
# Linux/KDE: the window manager's Meta+Home shortcut (also done inside draw_launch).
adapter_park_window() {
    [[ -z "$DRAW_WID" ]] && return
    driver_window_activate "$DRAW_WID"
    [[ "${QA_OS:-Linux}" == Linux ]] && driver_input_seq key super+Home   # KDE only (see draw_launch)
    sleep 0.5
    _update_win_pos
}

# Cross-check the cfg-derived coordinate model against the real window. If the
# window disagrees, every assertion silently degrades into "compare two
# full-desktop screenshots" (which passes for the wrong reason). Fail loudly.
# Ported from draw-qa.sh _verify_geometry_model.
_verify_geometry_model() {
    local _x _y win_w win_h
    _dl_bounds_v "$DRAW_WID"; read -r _x _y win_w win_h <<< "$DRIVER_OUT"
    local want_w=$(( VIEWPORT_W * DISPLAY_SCALE ))
    local want_h=$(( VIEWPORT_H * DISPLAY_SCALE ))
    local dw=$(( win_w - want_w )); [[ $dw -lt 0 ]] && dw=$(( -dw ))
    local dh=$(( win_h - want_h )); [[ $dh -lt 0 ]] && dh=$(( -dh ))
    if [[ $dw -le 4 && $dh -le 4 ]]; then
        info "Geometry model OK: ${win_w}x${win_h} (viewport ${VIEWPORT_W}x${VIEWPORT_H} @ ${DISPLAY_SCALE}x)"
        return 0
    fi
    echo "ERROR: window geometry does not match the QA coordinate model." >&2
    echo "       window   = ${win_w}x${win_h}" >&2
    echo "       expected = ${want_w}x${want_h} (${VIEWPORT_W}x${VIEWPORT_H} @ ${DISPLAY_SCALE}x)" >&2
    echo "       config   = $DRAW_CFG" >&2
    echo "       Clicks and screenshot crops would be wrong; refusing to run." >&2
    adapter_quit
    exit 1
}

# Ported from draw-qa.sh draw_quit. Honours --keep-open via KEEP_OPEN (core sets
# it). Exposed to tests under that name too.
draw_quit() {
    if [[ "${KEEP_OPEN:-0}" -eq 1 ]]; then
        info "Keeping DRAW open (--keep-open). Close it manually."
        return
    fi
    if [[ -n "$DRAW_PID" ]] && kill -0 "$DRAW_PID" 2>/dev/null; then
        info "Closing DRAW (PID $DRAW_PID)..."
        driver_window_key "$DRAW_WID" ctrl+q || true
        local qn=0   # up to 0.5 s to exit by itself (most quits take < 0.1 s)
        while (( qn < 10 )) && kill -0 "$DRAW_PID" 2>/dev/null; do sleep 0.05; qn=$(( qn + 1 )); done
        if kill -0 "$DRAW_PID" 2>/dev/null; then
            kill "$DRAW_PID" 2>/dev/null || true
        fi
        DRAW_PID=""
        DRAW_WID=""
    fi
}

# draw_settle — block (bounded) until NO "DRAW v" window is mapped. Call it
# between draw_quit and draw_launch in a test that relaunches with a BLANK
# document (which appears fast enough to race the outgoing instance's still-dying
# window). DRAW/SDL2 sets no _NET_WM_PID, so the relaunch's title search can't
# tell the two apart and binds the stale one → every input misses the canvas.
#
# This is OPT-IN, not baked into draw_quit, on purpose: forcing every quit to
# wait for the old instance to fully die reproducibly breaks the NEXT instance's
# first Ctrl+S save (file-draw-roundtrip) — DRAW's startup is sensitive to the
# quit→launch overlap. A file-loading relaunch is slow enough that the old window
# is already gone, so those tests must NOT call this and keep the overlap.
draw_settle() {
    local i=0
    while [[ $i -lt 60 ]] && { _dl_find_v "" "$WINDOW_TITLE"; [[ -n "$DRIVER_OUT" ]]; }; do
        sleep 0.1; i=$(( i + 1 ))
    done
}
adapter_quit() { draw_quit; }

# adapter_after_test — between-test cleanup (called by the runner AFTER each test,
# never inside one). draw_quit only sends a graceful Ctrl+Q then a single SIGTERM
# and returns WITHOUT confirming the process died. Under load that let a dying
# instance overlap the next test's launch — two 30 FPS GPU apps contend for the
# CPU/GPU and the new instance drops clicks/drags, producing load-induced
# "regions identical" flakes whose failing set rotates run to run.
#
# Wait (bounded) for the just-finished instance's window to be gone, then SIGKILL
# any orphan process that ignored the quit, so every test starts from a clean
# single-instance slate. This is SAFE where draw_settle-in-a-test is not: it runs
# between tests, so a test that relaunches DRAW internally (file-draw-roundtrip,
# which relies on the quit->launch overlap) never reaches this path.
adapter_after_test() {
    [[ "${KEEP_OPEN:-0}" -eq 1 ]] && return   # last test in --keep-open: leave it up
    draw_settle                                # bounded: until no "DRAW v" window is mapped
    # --developer: DRAW's action log ([FIRE] ... action=) per test - the next launch
    # deletes inputs.log, so a farm run kept only its last test's
    if [[ "${DRAW_EXTRA_ARGS:-}" == *--developer* && -s "$DRAW_ROOT/inputs.log" ]]; then
        mkdir -p "$RESULTS_DIR/inputs" && cp "$DRAW_ROOT/inputs.log" "$RESULTS_DIR/inputs/${CURRENT_TEST:-test}.log" 2>/dev/null
    fi
    # [Windows] Git Bash's ps -W shows no arguments, so the search below never found a
    # DRAW there - and cost ~0.3 s a test (ps + awk + grep). draw_settle above has
    # already waited for the window to go.
    [[ "${QA_OS:-}" == Windows ]] && return 0
    local pid _me=$$
    # Only DRAWs the harness launched (they all run with --config $QA_CFG), never
    # the user's own DRAW from the same checkout - matching "$DRAW_BIN" alone
    # SIGKILLed a DRAW the user was working in mid-run (2026-11-01).
    for pid in $(pgrep -f -- "--config $QA_CFG" 2>/dev/null); do
        [[ "$pid" == "$_me" ]] && continue
        kill -9 "$pid" 2>/dev/null
    done
}

# ── lifecycle hooks used by the core's crash/window assertions ───────────────
# adapter_is_alive → 0 if DRAW is still up. Refreshes a stale WID from the pid so
# the window-title assertion keeps working after e.g. a capture invalidates it.
adapter_is_alive() {
    [[ -n "$DRAW_PID" ]] || return 1
    kill -0 "$DRAW_PID" 2>/dev/null || return 1
    if [[ -n "$DRAW_WID" ]] && ! driver_window_title "$DRAW_WID" &>/dev/null; then
        local new_wid
        new_wid=$(driver_window_find "$DRAW_PID" "$WINDOW_TITLE")
        [[ -n "$new_wid" ]] && DRAW_WID="$new_wid"
    fi
    return 0
}

# adapter_window_title → the app window's current title (for assert_window_title).
# app_window_title / raw_move_in_window — for tests (no OS tool in a test)
app_window_title() { adapter_window_title; }
raw_move_in_window() { _update_win_pos; driver_input_move $(( WIN_ABS_X + $1 )) $(( WIN_ABS_Y + DECORATION_H + $2 )); }  # window-relative physical px

adapter_window_title() {
    adapter_is_alive >/dev/null 2>&1
    driver_window_title "$DRAW_WID" || echo ""
}

# adapter_crashlog_dir → where DRAW writes crash reports. DRAW survives a runtime
# error (FatalError stashes it and RESUME NEXTs), leaving only a report here.
# NOTE: a crash that recurs inside the render loop never flushes a report file, so
# this trap alone is incomplete — see adapter_console_log below.
adapter_crashlog_dir_v() { ADAPTER_OUT=$QA_CRASH_DIR; }
adapter_crashlog_dir() { echo "$QA_CRASH_DIR"; }   # this run's own (DRAW_CRASH_DIR, above)

# adapter_console_log → the per-launch capture of DRAW's $CONSOLE output (set in
# draw_launch). The runner's crash check greps it for QB64 runtime-error lines,
# which ARE emitted even when no report file is written (e.g. render-loop crashes
# like the wand-drag "Memory region out of range" #300). Empty until first launch.
adapter_console_log_v() { ADAPTER_OUT=${DRAW_CONSOLE_LOG:-}; }
adapter_console_log() { echo "${DRAW_CONSOLE_LOG:-}"; }

# ── --jobs N: what keeps N DRAWs apart (core/parallel.sh) ────────────────────
# Most of a test's files sit in the checkout: the QA config (QA/DRAW.qa.cfg), the
# state dump (QA/.dock-dump.txt, 480 tests), fixtures, workspaces dirs, files
# DRAW writes beside its assets. Worker I runs from its own copy, kept between
# runs (~/.cache/qa-harness/par/draw/lL-wI; rsync copies only what changed), with a
# copy of the user's DRAW data folder and its own TMPDIR (the console log).
adapter_par_worker() {
    local i=$1 dir=$2 sb
    # (one set per lane - core/parallel.sh QA_PAR_LANE - so runs at once never share)
    sb="${QA_PAR_SANDBOX:-${XDG_CACHE_HOME:-$HOME/.cache}/qa-harness/par/draw}/${QA_PAR_LANE:+l$QA_PAR_LANE-}w$i"
    mkdir -p "$sb" "$dir/data"
    rsync -a --delete \
        --exclude=.git --exclude=/.claude --exclude=/PLANS --exclude=/docs \
        --exclude='/*.run' --exclude='/*.exe' --exclude='/*.pdf' --exclude='/*.log' \
        --exclude=/QA/results --exclude='/QA/.dock-dump*' \
        "$DRAW_ROOT/" "$sb/" >&2
    # the binary too: DRAW resolves relative paths (DOCK_DUMP=QA/..., ./ASSETS) against
    # its own folder, so one run from the checkout wrote every worker's dump there
    rsync -a "$DRAW_BIN" "$sb/" >&2
    [[ -d "$QA_USER_DATA_DIR" ]] && cp -a "$QA_USER_DATA_DIR" "$dir/data/DRAW"
    echo "DRAW_ROOT=$sb"
    echo "DRAW_BIN=$sb/${DRAW_BIN##*/}"
    echo "XDG_DATA_HOME=$dir/data"
}
