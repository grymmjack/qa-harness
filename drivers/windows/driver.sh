#!/usr/bin/env bash
# drivers/windows/driver.sh — the Windows driver (Git Bash): the same functions
# as the X11 driver, over qa-io.exe (drivers/windows/qa-io.cs, SendInput / Win32).
#
# Runs INSIDE the logged-in desktop session - an SSH session has no desktop.
# Start runs with drivers/windows/qa-run (a Scheduled Task as the desktop user,
# "run only when logged on"). Coordinates are PHYSICAL pixels (qa-io is
# DPI-aware). No offscreen mode: a run drives the real screen, mouse, keyboard.
# drivers/windows/bin holds Git Bash shims: pgrep (via ps -W) and the
# ImageMagick legacy names (convert / compare / identify -> magick), because
# Windows has its own unrelated convert.exe.

QA_IO="${QA_IO:-/c/qa-runner/bin/qa-io.exe}"
_WIN_DRV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PATH="$_WIN_DRV_DIR/bin:$PATH"
for _im in /c/qa-runner/imagemagick /c/Program\ Files/ImageMagick*; do [[ -x "$_im/magick.exe" ]] && export PATH="$PATH:$_im"; done

# ── qa-io: one process for the whole run ─────────────────────────────────────
# Starting qa-io.exe costs ~90 ms and Git Bash's fork about as much; a test makes
# hundreds of driver calls (a 14 s Linux test took 42 s here, 2026-12-17). So
# `qa-io serve` runs as a coprocess of the runner, started when this file is
# sourced; tests (subshells of the runner) inherit its pipes. _io writes a request
# line and reads the reply with bash builtins - no process is started. QA_IO_SERVE=0,
# or a server that does not answer, runs each command as its own qa-io.exe.
# _io CMD ARGS... - sets _IO_OUT (the output, no trailing newline), returns the rc.
_IO_ID=0
_io_direct() {
    _IO_OUT=$(MSYS_NO_PATHCONV=1 "$QA_IO" "$@"); local rc=$?
    _IO_OUT=${_IO_OUT//$'\r'/}; return $rc
}
_io() {
    [[ -n "${_QAIO_W:-}" ]] || { _io_direct "$@"; return; }
    local a req="" id line rest
    _IO_ID=$(( _IO_ID + 1 )); id="$BASHPID.$_IO_ID"
    for a in "$@"; do a=${a//\\/\\\\}; a=${a//$'\t'/\\t}; a=${a//$'\n'/\\n}; a=${a//$'\r'/\\r}; req+=$'\t'"$a"; done
    if ! printf '%s%s\n' "$id" "$req" >&"$_QAIO_W" 2>/dev/null; then
        _QAIO_W=""; _io_direct "$@"; return
    fi
    _IO_OUT=""
    while IFS= read -r -t "${QA_IO_TIMEOUT:-30}" -u "$_QAIO_R" line; do
        if [[ "$line" == $'\x1e'* ]]; then
            rest=${line#?}
            [[ "${rest%% *}" == "$id" ]] && { _IO_OUT=${_IO_OUT%$'\n'}; return "${rest##* }"; }
            _IO_OUT=""; continue        # a reply a killed client never read
        fi
        _IO_OUT+="$line"$'\n'
    done
    echo "qa-io serve: no reply to '$1' - running commands per call from here" >&2
    _QAIO_W=""; _io_direct "$@"
}
_io_serve_start() {
    [[ "${QA_IO_SERVE:-1}" == 0 || -n "${_QAIO_W:-}" || ! -x "$QA_IO" ]] && return 0
    local me; read -r me < "/proc/$$/winpid" 2>/dev/null
    coproc QAIO { exec "$QA_IO" serve "${me:-}" 2>/dev/null; }
    exec {_QAIO_W}>&"${QAIO[1]}" {_QAIO_R}<&"${QAIO[0]}"
    _io scale || { echo "qa-io serve did not answer - commands run per call" >&2; _QAIO_W=""; }
}

# sleep without a process: Git Bash starts one for `sleep` (~40-70 ms on top of the
# wait, and the frame-settle poll sleeps 20 ms at a time). A builtin `read -t` on a
# FIFO nobody writes waits the time and returns; any process can share it.
_QA_NAP=""
_nap_open() {
    local f="/tmp/qa-nap.$$.$RANDOM"
    mkfifo "$f" 2>/dev/null && exec {_QA_NAP}<>"$f"
    rm -f "$f"
}
driver_sleep() {
    if [[ -n "$_QA_NAP" && $# == 1 && "$1" =~ ^[0-9]*\.?[0-9]+$ ]]; then
        read -r -t "$1" -u "$_QA_NAP" _; return 0
    fi
    command sleep "$@"
}
sleep() { driver_sleep "$@"; }

# POSIX path -> Windows path (forward slashes) without cygpath (a process): the
# mount roots are looked up once. _winpath_v sets _WP.
_WIN_TMP=$(cygpath -m /tmp 2>/dev/null); _WIN_ROOT=$(cygpath -m / 2>/dev/null); _WIN_ROOT=${_WIN_ROOT%/}
_winpath_v() {
    local p=$1
    case "$p" in
        /[a-zA-Z]/*|/[a-zA-Z]) _WP="${p:1:1}:${p:2}"; _WP="${_WP^}"; [[ "$_WP" == ?: ]] && _WP+=/ ;;
        /tmp|/tmp/*) _WP="$_WIN_TMP${p#/tmp}" ;;
        /*)          _WP="$_WIN_ROOT$p" ;;
        *)           _WP="$p" ;;
    esac
}
_winpath() { _winpath_v "$1"; echo "$_WP"; }
driver_native_path_v() { _winpath_v "$1"; _NP=$_WP; }   # (= cygpath -m)

driver_check_deps() {
    local missing=() cmd
    [[ -x "$QA_IO" ]] || missing+=("qa-io.exe ($QA_IO - run drivers/windows/setup.sh)")
    command -v magick &>/dev/null || missing+=("ImageMagick (winget install ImageMagick.ImageMagick)")
    for cmd in convert compare identify pgrep; do command -v "$cmd" &>/dev/null || missing+=("$cmd"); done
    if [[ ${#missing[@]} -gt 0 ]]; then echo "Missing: ${missing[*]}" >&2; return 1; fi
    return 0
}

# ── input (physical screen pixels) ───────────────────────────────────────────
# SendInput has put the event in the input stream before qa-io answers: the app's
# next frame takes it, so core/input.sh _qa_hold can count frames (as on X11)
DRIVER_FRAME_HOLDS=1
# qa-io's key / click holds count the app's frames from its frame record: tell the
# server which file (once a test - "-" = not told yet; QA_SYNC off = none).
_IO_SYNC_SENT="-"
_io_sync_note() {
    local want=""
    if [[ "${QA_SYNC:-1}" != 0 && "${QA_SYNC_OFF:-0}" != 1 && -n "${QA_SYNC_FILE:-}" ]]; then _winpath_v "$QA_SYNC_FILE"; want=$_WP; fi
    [[ "$want" == "$_IO_SYNC_SENT" ]] && return 0
    _io syncfile "$want"; _IO_SYNC_SENT=$want
}
driver_input_move()   { _io move "$1" "$2"; }
driver_input_button() {
    _io_sync_note
    case "$1" in
        down)  _io down "$2" ;;
        up)    _io up "$2" ;;
        click) _io click "$2" ;;
    esac
}
driver_input_button_move() {
    case "$1" in
        down) _io seq down "$2" move "$3" "$4" ${5:+move "$5" "$6"} ;;
        up)   _io up "$2" ;;
    esac
}
driver_input_key()      { _io_sync_note; _io key "$1"; }
# Text that IS an absolute path (/tmp/x.png into a file dialog) goes as the Windows
# path - the app wants that (Git Bash used to rewrite it); any other text as is
# ("/5" is text: a path has a second slash).
driver_input_type()     {
    if [[ "$1" == /?*/* ]]; then _winpath_v "$1"; _io type "$_WP"; else _io type "$1"; fi
}
driver_input_scroll()   { _io scroll "$1" "${2:-1}"; }
driver_input_key_hold() {
    case "$1" in
        down) _io keydown "$2" ;;
        up)   _io keyup "$2" ;;
    esac
}
driver_input_release_mods() { _io seq keyup shift keyup ctrl keyup alt >/dev/null 2>&1; return 0; }   # (runner, before each test)
# Num Lock on / off, what it was in DRIVER_OUT. Its own process: GetKeyState in the
# long-lived server does not follow the keyboard (it reads no window messages).
driver_num_lock_v() { _io_direct numlock "$1" && DRIVER_OUT=$_IO_OUT; }
driver_input_move_rel() { _io moverel "$1" "$2"; }
driver_input_seq()      { _io_sync_note; _io seq "$@"; }

# ── capture: the primary screen, or a rectangle of it ────────────────────────
driver_capture_full() { _winpath_v "$1"; _io capture "$_WP" && [[ -s "$1" ]]; }
driver_capture_rect() { _winpath_v "$1"; _io capture "$_WP" "$2" "$3" "$4" "$5" && [[ -s "$1" ]]; }   # FILE X Y W H

# core/assert.sh qa_px_diff without ImageMagick: differing pixels, or 99999
driver_px_diff_v() {
    local a b; _winpath_v "$1"; a=$_WP; _winpath_v "$2"; b=$_WP
    _io pxdiff "$a" "$b" "${3:-0}" && [[ "$_IO_OUT" =~ ^[0-9]+$ ]] && DRIVER_OUT=$_IO_OUT
}

# the app's frame record (core/input.sh _qa_sync_get): 4 numbers, no `od` process
driver_sync_read_v() { _winpath_v "$1"; _io sync "$_WP" && DRIVER_OUT=$_IO_OUT; }

# ── windows (HWND as a decimal number) ───────────────────────────────────────
# A Git Bash $! is an MSYS pid; qa-io wants the Windows pid of the window owner.
_winpid_v() { _WPID=""; read -r _WPID < "/proc/$1/winpid" 2>/dev/null; _WPID=${_WPID:-$1}; }
_winpid() { _winpid_v "$1"; echo "$_WPID"; }
driver_window_find()     { local p=""; [[ -n "${1:-}" ]] && { _winpid_v "$1"; p=$_WPID; }; _io find "$p" "$2" && echo "$_IO_OUT"; }
driver_window_title()    { _io title "$1" && echo "$_IO_OUT"; }
driver_window_activate() { _io activate "$1"; return 0; }
driver_window_is_front() { _io front "$1"; }   # 0 = H is the foreground window
driver_window_ready()    { return 0; }   # macOS-only need (see drivers/macos)
# Message / error boxes up on the desktop that no test asked for (runner: before each
# test and after a failing one). "hwnd<TAB>pid<TAB>exe<TAB>class<TAB>title" lines.
driver_foreign_windows() { _io dialogs; [[ -n "$_IO_OUT" ]] && echo "$_IO_OUT"; return 0; }
driver_foreign_windows_v() { DRIVER_OUT=""; _io dialogs && DRIVER_OUT=$_IO_OUT; return 0; }
driver_close_window()    { _io close "$1"; }
driver_window_bounds()   { _io client "$1"; echo "$_IO_OUT"; }   # the CLIENT area
# (the same two without a subshell: -> DRIVER_OUT)
driver_window_find_v()   { local p=""; [[ -n "${1:-}" ]] && { _winpid_v "$1"; p=$_WPID; }; DRIVER_OUT=""; _io find "$p" "$2" && DRIVER_OUT=$_IO_OUT; }
driver_window_bounds_v() { DRIVER_OUT=""; _io client "$1" && DRIVER_OUT=$_IO_OUT; }
driver_window_key()      { _io_sync_note; _io activate "$1"; _io key "$2"; }

# client rect of PID's window with TITLE (any window with TITLE if PID has none)
driver_window_bounds_by_title_v() {
    local p=""; [[ -n "${2:-}" ]] && { _winpid_v "$2"; p=$_WPID; }
    _io winclient "$p" "$1" && DRIVER_OUT=$_IO_OUT
}
driver_window_bounds_by_title() { driver_window_bounds_by_title_v "$@" && echo "$DRIVER_OUT"; }
driver_detect_decoration_height() { echo 0; }   # client origin already below the title bar

# physical pixels per point of the main screen (macOS Retina = 2)
driver_backing_scale() { echo 1; }   # qa-io is DPI-aware: physical pixels
driver_content_scale() { _io scale; echo "$_IO_OUT"; }   # monitor scale, 2.5 at 250%

driver_offscreen_available() { return 1; }
driver_run_offscreen() { echo "Windows has no offscreen mode" >&2; return 1; }

_nap_open
_io_serve_start
