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

echo "$P passed, $F failed"
(( F == 0 ))
