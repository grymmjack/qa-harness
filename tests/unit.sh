#!/usr/bin/env bash
# tests/unit.sh - the harness's own logic, no app, no display: input timing rules
# (the press gap, clock words, qa_frames' fallback). bash tests/unit.sh; exit 1 on a failure.
set -u
H="$(cd "$(dirname "$0")/.." && pwd)"
P=0; F=0
ok()  { P=$((P + 1)); printf '  ok   %s\n' "$1"; }
bad() { F=$((F + 1)); printf '  FAIL %s\n' "$1"; }

# stubs: the driver / adapter verbs, logging, and a sleep that only records
SLEPT=()
sleep() { SLEPT+=("$1"); }
info() { :; }; dbg() { :; }
_qa_pre_input() { :; }; _qa_pre_input_quick() { :; }
adapter_to_screen() { echo "$1 $2"; }
driver_input_move() { :; }; driver_input_button() { :; }; driver_input_button_move() { :; }
driver_input_seq() { :; }; driver_input_key() { :; }
source "$H/core/input.sh"
sleep() { SLEPT+=("$1"); }   # (input.sh may define nothing named sleep, but keep ours)

gap_slept() { # did any recorded sleep look like a press gap (0.0xxxxx..0.4)?
    local s; for s in "${SLEPT[@]}"; do [[ "$s" == 0.[0-9][0-9][0-9][0-9][0-9][0-9] ]] && return 0; done; return 1
}

echo "press gap (QA_DBLCLICK_GAP=$QA_DBLCLICK_GAP)"
if [[ -z "${EPOCHREALTIME:-}" ]]; then echo "  (no EPOCHREALTIME: skipped)"; else
    _QA_LAST_PRESS=""; SLEPT=(); click 100 100; click 100 100
    gap_slept && ok "a second click on the same spot waits out the double-click time" || bad "same spot: no gap (${SLEPT[*]})"
    _QA_LAST_PRESS=""; SLEPT=(); click 100 100; click 103 98
    gap_slept && ok "within 6 px counts as the same spot" || bad "3 px away: no gap"
    _QA_LAST_PRESS=""; SLEPT=(); click 100 100; click 200 200
    gap_slept && bad "another spot waited (${SLEPT[*]})" || ok "a press elsewhere does not wait"
    _QA_LAST_PRESS=""; SLEPT=(); click 100 100; click 100 100 3
    gap_slept && bad "another button waited" || ok "another button does not wait"
    _QA_LAST_PRESS=""; SLEPT=(); click 100 100; mouse_down 100 100
    gap_slept && ok "a click then a drag from the same spot waits (swatches-drag)" || bad "click + mouse_down: no gap"
    _QA_LAST_PRESS=""; SLEPT=(); double_click 50 50; click 50 50
    gap_slept && ok "a click right after a double-click waits (no triple)" || bad "double + click: no gap"
    _QA_LAST_PRESS="$(( $(_qa_now_us) - 1000000 )) 100 100 1"; SLEPT=(); click 100 100
    gap_slept && bad "a press 1 s later waited" || ok "a press after the window does not wait"
fi

echo "clock words"
for m in "a pause" "tooltip delay" "playback" "the compile"; do
    [[ "$m" =~ $QA_SYNC_CLOCK_RE ]] && ok "'$m' sleeps in full" || bad "'$m' is not a clock word"
done
for m in "settle" "the dialog" "saved"; do
    [[ "$m" =~ $QA_SYNC_CLOCK_RE ]] && bad "'$m' counted as a clock word" || ok "'$m' is synced"
done

echo "qa_frames / qa_settle without a sync record"
QA_SYNC_FILE=""; SLEPT=(); qa_frames 2 0.3
[[ "${SLEPT[*]}" == "0.3" ]] && ok "qa_frames sleeps its cap" || bad "qa_frames slept '${SLEPT[*]}'"
SLEPT=(); qa_settle 0.5
[[ "${SLEPT[*]}" == "0.5" ]] && ok "qa_settle sleeps its cap" || bad "qa_settle slept '${SLEPT[*]}'"

echo "qa_settle waits until the app has counted the input (a fake app writes the record)"
if [[ -z "${EPOCHREALTIME:-}" ]] || ! python3 -c "" 2>/dev/null; then echo "  (no EPOCHREALTIME / python3: skipped)"; else
    T=$(mktemp -d); QA_SYNC_FILE="$T/sync"; BUMP="$T/bump"
    # frames every 20 ms, always settled; its input count is 5 until $BUMP appears
    python3 - "$QA_SYNC_FILE" "$BUMP" <<'PY' &
import os, struct, sys, time
f, bump = sys.argv[1], sys.argv[2]
n = 100
for _ in range(400):
    n += 1
    open(f + ".t", "wb").write(struct.pack("<4I", n, 6 if os.path.exists(bump) else 5, n, 1)); os.replace(f + ".t", f)
    time.sleep(0.02)
PY
    FAKE=$!
    until [[ -s "$QA_SYNC_FILE" ]]; do command sleep 0.02; done
    ms() { echo $(( ($(_qa_now_us) - $1) / 1000 )); }
    _QA_INPUT_MARK=""; t=$(_qa_now_us); qa_settle 1.0; r=$?; e=$(ms "$t")
    (( r == 0 && e < 500 )) && ok "no input sent: settled at once (${e} ms)" || bad "no input: rc $r after ${e} ms"
    _QA_INPUT_MARK=""; _qa_input_mark; t=$(_qa_now_us); qa_settle 0.4; r=$?; e=$(ms "$t")
    (( r == 1 && e >= 380 )) && ok "a key the app never counted: not settled before the cap (${e} ms)" || bad "unseen input: rc $r after ${e} ms"
    [[ -z "$_QA_INPUT_MARK" ]] && ok "... and the mark is cleared at the cap" || bad "mark left: '$_QA_INPUT_MARK'"
    _qa_input_mark; ( command sleep 0.25; : > "$BUMP" ) & t=$(_qa_now_us); qa_settle 2.0; r=$?; e=$(ms "$t")
    (( r == 0 && e >= 200 && e < 1500 )) && ok "settled once the app counted it (${e} ms, the count moved at 250)" || bad "seen input: rc $r after ${e} ms"
    _QA_INPUT_MARK="999999 6"; t=$(_qa_now_us); qa_settle 1.0; r=$?; e=$(ms "$t")
    (( r == 0 && e < 500 )) && ok "a mark from an earlier app instance (frames went back) is ignored (${e} ms)" || bad "old mark: rc $r after ${e} ms"
    kill "$FAKE" 2>/dev/null; wait "$FAKE" 2>/dev/null; rm -rf "$T"; QA_SYNC_FILE=""
fi

echo "test-file headers (_qa_header)"
eval "$(sed -n '/^_QA_TL_FILE=""/,/^}/p; /^_qa_header() {/,/^}/p' "$H/core/runner.sh")"
T=$(mktemp -d)
printf '#!/bin/bash\r\n# QA-OPTIONS: A=1 DOCK_DUMP=QA/.dump.txt\r\n' > "$T/crlf.sh"
printf '#!/bin/bash\n# QA-OPTIONS: A=1 DOCK_DUMP=QA/.dump.txt\n' > "$T/lf.sh"
for k in lf crlf; do
    v=""; _qa_header "$T/$k.sh" '^# QA-OPTIONS: (.*)' && v=${BASH_REMATCH[1]}
    [[ "$v" == "A=1 DOCK_DUMP=QA/.dump.txt" ]] && ok "$k endings: the last option is read clean" || bad "$k endings: read $(printf %q "$v")"
done
rm -rf "$T"

echo "qa_px_diff (ImageMagick's count, as Linux / macOS use it)"
if ! command -v magick >/dev/null; then echo "  (no magick: skipped)"; else
    eval "$(sed -n '/^qa_px_diff() {/,/^}/p' "$H/core/assert.sh")"
    T=$(mktemp -d)
    magick -size 1300x900 xc:black "$T/a.png"; magick -size 1300x900 xc:white "$T/b.png"; magick -size 100x90 xc:white "$T/c.png"
    n=$(unset -f driver_px_diff_v; qa_px_diff "$T/a.png" "$T/b.png" 2)
    [[ "$n" == 1170000 ]] && ok "over a million pixels counted ($n)" || bad "1300x900 all different: '$n' (wanted 1170000)"
    n=$(unset -f driver_px_diff_v; qa_px_diff "$T/a.png" "$T/c.png" 2)
    [[ "$n" == 99999 ]] && ok "different sizes: 99999" || bad "different sizes: '$n'"
    rm -rf "$T"
fi

echo "$P passed, $F failed"
(( F == 0 ))
