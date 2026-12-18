#!/usr/bin/env bash
# core/runner.sh — the portable runner. Owns logging/tally, the region-diff
# assertions (core/assert.sh), the test-facing input aliases (core/input.sh),
# ETA, live status, per-run results + report, run isolation/cache, run
# modes/consent, and the CLI. Knows nothing about any app or OS — it calls
# driver_* verbs and adapter_* facts. Bodies ported from DRAW/QA/draw-qa.sh.
#
# NOTE: no set -e — (( N++ )) returns 1 when N=0 and would kill the script.

# core/assert.sh and core/input.sh live beside this file.
# shellcheck source=/dev/null
[[ -f "${QA_HARNESS_ROOT:-.}/core/assert.sh" ]] && source "${QA_HARNESS_ROOT}/core/assert.sh"
# shellcheck source=/dev/null
[[ -f "${QA_HARNESS_ROOT:-.}/core/input.sh"  ]] && source "${QA_HARNESS_ROOT}/core/input.sh"
# shellcheck source=/dev/null
[[ -f "${QA_HARNESS_ROOT:-.}/core/profile.sh" ]] && source "${QA_HARNESS_ROOT}/core/profile.sh"
# shellcheck source=/dev/null
[[ -f "${QA_HARNESS_ROOT:-.}/core/parallel.sh" ]] && source "${QA_HARNESS_ROOT}/core/parallel.sh"

# ── output locations (kept inside the toolkit) ───────────────────────────────
RESULTS_DIR="${QA_RESULTS_DIR:-${QA_HARNESS_ROOT:-.}/results}"
SCREENSHOTS_DIR="$RESULTS_DIR/screenshots"
CALIBRATE_DIR="$RESULTS_DIR/calibrate"
SNAP_DUMP_DIR="$RESULTS_DIR/snapshots"

# Resolve the adapter's tests dir (absolute, or relative to the manifest dir).
TESTS_DIR="${ADAPTER_TESTS_DIR:-tests}"
[[ "$TESTS_DIR" != /* ]] && TESTS_DIR="${QA_ADAPTER_DIR:-.}/$TESTS_DIR"

PROJECT_NAME="${QA_PROJECT:-${ADAPTER_NAME:-QA}}"

# ── state / tally ─────────────────────────────────────────────────────────────
PASS=0
FAIL=0
SKIP=0
KEEP_OPEN=0
FAIL_FAST=0
VERBOSE=0
RERUN_PASSED=0
CALIBRATE=0
ETA=0
REPORT=0
DUMP_SNAPS=${DUMP_SNAPS:-0}
MODE=""                # "" = auto (offscreen if Xvfb) | ask | offscreen | onscreen
EFFECTIVE_MODE=""
LAST_FAIL_MSG=""       # first failure reason of the current test → report "notes"
LOG_FILE=""
RESULTS_TSV=""         # per-run structured results (name<TAB>result<TAB>secs<TAB>notes)
CURRENT_TEST=""
SNAP_SEQ=0
PASSED_CACHE="$RESULTS_DIR/passed.txt"
DURATIONS_FILE="$RESULTS_DIR/durations.tsv"
STATUS_JSON="$RESULTS_DIR/status.json"
STATUS_TXT="$RESULTS_DIR/status.txt"

# ── colours ──────────────────────────────────────────────────────────────────
GREEN="\033[0;32m"
RED="\033[0;31m"
YELLOW="\033[0;33m"
CYAN="\033[0;36m"
RESET="\033[0m"

# ── logging + tally ───────────────────────────────────────────────────────────
log()  {
    echo -e "$*"; [[ -n "$LOG_FILE" ]] && echo -e "$*" >> "$LOG_FILE"
    # the flight recorder's timeline: each line with its ms into the test (QA_VIDEO)
    if [[ -n "${QA_TIMELINE:-}" && -n "${EPOCHREALTIME:-}" ]]; then
        local p=$* t=${EPOCHREALTIME/./}
        p=${p//"$GREEN"/}; p=${p//"$RED"/}; p=${p//"$YELLOW"/}; p=${p//"$CYAN"/}; p=${p//"$RESET"/}
        printf '%s\t%s\n' $(( (t - QA_TL_T0) / 1000 )) "$p" >> "$QA_TIMELINE"
    fi
}
info() { log "${CYAN}  »${RESET} $*"; }
dbg()  { [[ $VERBOSE -eq 1 ]] && { echo -e "${YELLOW}  ◦${RESET} $*" >&2; [[ -n "$LOG_FILE" ]] && echo -e "${YELLOW}  ◦${RESET} $*" >> "$LOG_FILE"; }; }
pass() { log "${GREEN}  ✓ PASS${RESET} — $*"; PASS=$(( PASS + 1 )); }
fail() {
    log "${RED}  ✗ FAIL${RESET} — $*"; FAIL=$(( FAIL + 1 ))
    [[ -z "$LAST_FAIL_MSG" ]] && LAST_FAIL_MSG="$*"   # keep the first failure as the report note
    if [[ $FAIL_FAST -eq 1 ]]; then
        log "${RED}  ✗ --fail-fast: stopping on first failure${RESET}"
        adapter_quit
        exit 1
    fi
}
warn() { log "${YELLOW}  ! WARN${RESET} — $*"; }
skip() { log "${YELLOW}  ~ SKIP${RESET} — $*"; SKIP=$(( SKIP + 1 )); }

# ── crash-report detection (via the adapter's crash-log dir) ─────────────────
# Some apps survive a runtime error (DRAW's FatalError stashes it and RESUME
# NEXTs), so the process stays up and assert_no_crash still passes. The only
# trace is a report file. Snapshot before each test, diff after.
# _crash_count -> _CRASH_N files in CRASH_LOG_DIR, _CRASH_B bytes of its *.log (a
# process only when there are logs to measure - nearly never)
_crash_count() {
    local _a=("$CRASH_LOG_DIR"/*) _l=("$CRASH_LOG_DIR"/*.log)
    [[ -e "${_a[0]}" ]] || _a=()
    [[ -e "${_l[0]}" ]] || _l=()
    _CRASH_N=${#_a[@]}; _CRASH_B=0
    (( ${#_l[@]} )) && _CRASH_B=$(cat "${_l[@]}" 2>/dev/null | wc -c)
    return 0
}
_crash_snapshot() {
    if declare -F adapter_crashlog_dir_v >/dev/null; then adapter_crashlog_dir_v; CRASH_LOG_DIR=$ADAPTER_OUT
    else CRASH_LOG_DIR="$(adapter_crashlog_dir 2>/dev/null || echo "")"; fi
    [[ -z "$CRASH_LOG_DIR" ]] && { CRASH_N_BEFORE=0; CRASH_B_BEFORE=0; return; }
    [[ -d "$CRASH_LOG_DIR" ]] || mkdir -p "$CRASH_LOG_DIR" 2>/dev/null
    _crash_count; CRASH_N_BEFORE=$_CRASH_N; CRASH_B_BEFORE=$_CRASH_B
}

# Fails if a crash report appeared OR grew since _crash_snapshot.
assert_no_crash_log() {
    local label="${1:-no runtime errors trapped}"

    # Console-output trap (adapter-provided): some apps survive a runtime error by
    # RESUME NEXT AND never write a report file for it — e.g. a crash that recurs
    # inside the render loop. Its only trace is the console line the app prints. If
    # the adapter exposes a per-launch console log, grep it for runtime-error text.
    # This catches errors the crash-report-dir snapshot below is structurally blind
    # to, so it runs FIRST.
    if declare -F adapter_console_log >/dev/null; then
        local clog _cl=() _ca=""
        if declare -F adapter_console_log_v >/dev/null; then adapter_console_log_v; clog=$ADAPTER_OUT
        else clog="$(adapter_console_log 2>/dev/null || echo "")"; fi
        # looked at in bash first (a grep per test was ~100 ms on Windows); grep only
        # for the report.
        # -a: a stray byte in the app's output made grep call the log binary, and the
        # report read "Binary file ... matches" instead of the error (thinkpad, 2026-12-16);
        # the line after it too (QB64-PE prints "Line N (in FILE)", then the message)
        if [[ -n "$clog" && -s "$clog" ]]; then
            mapfile -t _cl < "$clog"; printf -v _ca '%s\n' "${_cl[@]}"; _ca=${_ca,,}
            [[ "$_ca" == *"runtime error"* || "$_ca" == *"memory region out of range"* || "$_ca" == *"subscript out of range"* ]] || _ca=""
        fi
        if [[ -n "$_ca" ]]; then
            local hit; hit=$(grep -aiE -A1 'Runtime error|Memory region out of range|Subscript out of range' "$clog" | head -2 | tr -cd '[:print:]\t\n' | tr '\n' ' ')
            fail "$label — app printed a runtime error: ${hit}"
            return
        fi
    fi

    [[ -z "${CRASH_LOG_DIR:-}" ]] && { pass "$label"; return; }
    local n b
    _crash_count; n=$_CRASH_N; b=$_CRASH_B
    if [[ "$n" -gt "${CRASH_N_BEFORE:-0}" ]]; then
        fail "$label — new crash report: $(ls -1t "$CRASH_LOG_DIR" 2>/dev/null | head -1)"
    elif [[ "$b" -gt "${CRASH_B_BEFORE:-0}" ]]; then
        fail "$label — crash report grew ${CRASH_B_BEFORE:-0} -> $b bytes (error trapped)"
    else
        pass "$label"
    fi
}

# ── ETA (per-test duration history) ───────────────────────────────────────────
_record_duration() {
    [[ -d "$RESULTS_DIR" ]] || mkdir -p "$RESULTS_DIR"
    printf '%s\t%s\n' "$1" "$2" >> "$DURATIONS_FILE"
}

# _record_result NAME RESULT SECS NOTES → one TSV row for THIS run (report source).
#   RESULT ∈ pass | fail | skip | cached.  Tabs/newlines in NOTES are flattened.
_record_result() {
    [[ -z "$RESULTS_TSV" ]] && return
    local notes=${4//$'\t'/ }; notes=${notes//$'\n'/ }
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$notes" >> "$RESULTS_TSV"
}

# _eta_for NAME [DEFAULT] → estimated seconds (median of the last ~10 runs: this
# results folder's durations.tsv, else the qa-stats ledger's for this OS).
_LEDGER_DUR=""
_ledger_durations() {   # once per run: the ledger's medians -> a file _eta_for reads
    [[ -n "$_LEDGER_DUR" ]] && return 0
    _LEDGER_DUR="$RESULTS_DIR/.ledger-durations.tsv"
    local py; py=$(command -v python3 || command -v python) || { : > "$_LEDGER_DUR"; return 0; }
    [[ "$py" == *WindowsApps* ]] && { : > "$_LEDGER_DUR"; return 0; }
    mkdir -p "$RESULTS_DIR"
    "$py" "${QA_HARNESS_ROOT:-.}/bin/qa-stats" durations > "$_LEDGER_DUR" 2>/dev/null || : > "$_LEDGER_DUR"
}
# The medians are worked out once per run with one awk (an awk per test was
# seconds of start-up on Windows): _eta_load fills _QA_MED (this folder's
# durations.tsv) and _QA_LMED (the ledger's).
declare -gA _QA_MED=() _QA_LMED=()
_QA_ETA_LOADED=""
_eta_load() {
    [[ -n "$_QA_ETA_LOADED" ]] && return 0
    _QA_ETA_LOADED=1
    local n v
    if [[ -s "$DURATIONS_FILE" ]]; then
        while IFS=$'\t' read -r n v; do [[ -n "$n" ]] && _QA_MED[$n]=$v; done < <(awk -F'\t' '
            NF >= 2 { k = ++c[$1]; a[$1, k] = $2 }
            END {
                for (n in c) {
                    k = c[n]; s = (k > 10) ? k - 10 : 0; m = 0
                    for (i = s + 1; i <= k; i++) v[m++] = a[n, i]
                    for (i = 0; i < m; i++) for (j = i + 1; j < m; j++) if (v[j] + 0 < v[i] + 0) { t = v[i]; v[i] = v[j]; v[j] = t }
                    print n "\t" ((m % 2) ? v[int(m / 2)] : int((v[int(m / 2) - 1] + v[int(m / 2)]) / 2))
                }
            }' "$DURATIONS_FILE")
    fi
    _ledger_durations
    if [[ -s "$_LEDGER_DUR" ]]; then
        while IFS=$'\t' read -r n v; do [[ -n "$n" && -z "${_QA_LMED[$n]+x}" ]] && _QA_LMED[$n]=$v; done < "$_LEDGER_DUR"
    fi
    return 0
}
# _eta_for_v NAME [DEFAULT] -> _QA_ETA
_eta_for_v() {
    _eta_load
    _QA_ETA=${_QA_MED[$1]:-${_QA_LMED[$1]:-${2:-20}}}
}
_eta_for() { _eta_for_v "$@"; echo "$_QA_ETA"; }

# _fmt_secs N → "m:ss"
_fmt_secs() { printf '%d:%02d' $(( $1 / 60 )) $(( $1 % 60 )); }
_fmt_secs_v() { printf -v _FS '%d:%02d' $(( $1 / 60 )) $(( $1 % 60 )); }   # -> _FS

# ── Live status (queryable while a suite runs) ────────────────────────────────
# A JSON string literal (escapes \ and ").
_json_str() { local v=${1//\\/\\\\}; v=${v//\"/\\\"}; printf '"%s"' "$v"; }

# What this run is, for anything reading status.json without the adapter
# (bin/qa-dash): which app, which checkout, where its tests / known failures /
# target live, and the runner's pid + host (so "still running?" needs no /proc).
# Adapters set ADAPTER_APP_ROOT / ADAPTER_KNOWN_FAILURES / ADAPTER_TARGET_FILE;
# the last two default to files beside the tests folder.
_STATUS_META=""
_status_meta_init() {
    local tdir=${ADAPTER_TESTS_DIR:-}
    [[ -n "$tdir" && -d "$tdir" ]] && tdir=$(cd "$tdir" && pwd)
    local base=${tdir%/*}
    local kf=${ADAPTER_KNOWN_FAILURES:-${base:+$base/known-failures.txt}}
    local tf=${ADAPTER_TARGET_FILE:-${base:+$base/qa-target.txt}}
    # the OS, and the app checkout's branch + commit as the run starts (qa-stats keeps them per run)
    local os branch="" sha="" root=${ADAPTER_APP_ROOT:-}
    case "$(uname -s)" in Darwin) os=macOS ;; MINGW*|MSYS*|CYGWIN*) os=Windows ;; *) os=$(uname -s) ;; esac
    if [[ -n "$root" ]] && command -v git >/dev/null 2>&1; then
        branch=$(git -C "$root" rev-parse --abbrev-ref HEAD 2>/dev/null)
        sha=$(git -C "$root" rev-parse --short=8 HEAD 2>/dev/null)
    fi
    _STATUS_META=$(printf ',"app":%s,"app_root":%s,"tests_dir":%s,"known_failures":%s,"target_file":%s,"pid":%d,"host":%s,"harness":%s,"os":%s,"branch":%s,"sha":%s,"label":%s' \
        "$(_json_str "${ADAPTER_NAME:-}")" "$(_json_str "${ADAPTER_APP_ROOT:-}")" "$(_json_str "$tdir")" \
        "$(_json_str "$kf")" "$(_json_str "$tf")" "$$" "$(_json_str "$(hostname 2>/dev/null || uname -n)")" \
        "$(_json_str "${QA_HARNESS_ROOT:-}")" "$(_json_str "$os")" "$(_json_str "$branch")" "$(_json_str "$sha")" \
        "$(_json_str "${QA_RUN_LABEL:-}")")
}

# Remember this results dir in ${XDG_CACHE_HOME:-~/.cache}/qa-harness/results-dirs
# (one absolute path per line) - how bin/qa-dash finds every run, live or past.
_register_results_dir() {
    [[ -n "${QA_WORKER:-}" ]] && return 0   # a --jobs worker: its parent's run is the one shown
    local reg="${XDG_CACHE_HOME:-$HOME/.cache}/qa-harness/results-dirs" d
    d=$(cd "$RESULTS_DIR" 2>/dev/null && pwd) || return 0
    mkdir -p "${reg%/*}" 2>/dev/null || return 0
    grep -qxF "$d" "$reg" 2>/dev/null || echo "$d" >> "$reg"
}

# _write_status <phase> <i> <total> <curname> <elapsed_s> <remaining_s>
_write_status() {
    local phase=$1 i=$2 total=$3 curname=$4 elapsed=$5 remaining=$6
    [[ "$phase" == "done" ]] && _QA_DONE=1
    [[ -d "$RESULTS_DIR" ]] || mkdir -p "$RESULTS_DIR"
    # (no process here: a date / mv / cp each was ~0.25 s a test on Windows. The
    # files are written in place - a reader may catch one mid-write, and every
    # reader of them already copes with a short or missing one.)
    local now_epoch eta_epoch eta_clock json _fe _fr
    printf -v now_epoch '%(%s)T' -1
    eta_epoch=$(( now_epoch + remaining ))
    printf -v eta_clock '%(%H:%M:%S)T' "$eta_epoch"
    printf -v json '{"phase":"%s","current":%d,"total":%d,"test":"%s","passed":%d,"failed":%d,"skipped":%d,"elapsed_s":%d,"remaining_s":%d,"eta_epoch":%d,"eta_clock":"%s","updated":%d%s}\n' \
        "$phase" "$i" "$total" "$curname" "$PASS" "$FAIL" "$SKIP" \
        "$elapsed" "$remaining" "$eta_epoch" "$eta_clock" "$now_epoch" "$_STATUS_META"
    printf '%s' "$json" > "$STATUS_JSON"
    [[ -n "$LOG_FILE" ]] && printf '%s' "$json" > "${LOG_FILE%.log}.json" 2>/dev/null   # this run's own record (qa-stats)
    [[ "$phase" == "done" ]] && _qa_stats_ingest
    _fmt_secs_v "$elapsed"; _fe=$_FS
    _fmt_secs_v "$remaining"; _fr=$_FS
    { printf 'phase      %s\n'            "$phase"
      printf 'progress   %d/%d  %s\n'     "$i" "$total" "$curname"
      printf 'results    %d passed  %d failed  %d skipped\n' "$PASS" "$FAIL" "$SKIP"
      printf 'elapsed    %s\n'            "$_fe"
      printf 'remaining  ~%s\n'           "$_fr"
      printf 'eta        ~%s\n'           "${eta_clock:-?}"
    } > "$STATUS_TXT"
    log "PROGRESS ${i}/${total} test=${curname} passed=${PASS} failed=${FAIL} elapsed=${elapsed}s remaining=${remaining}s eta=${eta_clock:-?} phase=${phase}"
}

# _suffix_eta START0 → sum of _TEST_ETA[] from 0-based START0 to end (seconds).
_suffix_eta() { _suffix_eta_v "$1"; echo "$_QA_SUF"; }
_suffix_eta_v() {   # -> _QA_SUF
    local j; _QA_SUF=0
    for (( j=$1; j<${#_TEST_ETA[@]}; j++ )); do _QA_SUF=$(( _QA_SUF + ${_TEST_ETA[j]:-0} )); done
}

# ── test runner ───────────────────────────────────────────────────────────────
# `# QA-OS: linux macos` (runs only there) or `# QA-OS: !windows` (everywhere but):
# a test written for one OS's behaviour (a key only one keyboard layer sends, a
# driver gap, a native dialog) is SKIPPED elsewhere with the reason, instead of
# failing there and being listed in known-failures. Names: linux, macos, windows.
# Test-file header lookups without a process each (on Windows every sed / grep is
# ~70-100 ms, and a test made a dozen): the file is read once per test.
_QA_TL_FILE=""
printf -v _QA_CR '\r'
_qa_test_lines() {
    [[ "$_QA_TL_FILE" == "$1" ]] && return 0
    _QA_TL=(); [[ -r "$1" ]] && mapfile -t _QA_TL < "$1"
    # a checkout with CRLF endings: Git Bash's grep / sed dropped the CR, mapfile keeps
    # it - the last QA-OPTIONS value of every test then ended in one ("SMALL\r"). In a variable: in Git Bash a
    # $'\r' inside "${x%...}" is empty, and nothing is stripped
    _QA_TL=("${_QA_TL[@]%"$_QA_CR"}")
    _QA_TL_FILE=$1
}
# _qa_header FILE ERE [FROM [TO [i]]] - is a line FROM..TO (1-based; default the
# whole file) matching ERE? 0 with BASH_REMATCH set by the first one, else 1.
# i: match the line lowercased (write ERE in lowercase).
_qa_header() {
    local re=$2 from=${3:-1} to=${4:-0} ci=${5:-} n l
    _qa_test_lines "$1"
    n=${#_QA_TL[@]}; (( to == 0 || to > n )) && to=$n
    for (( l = from - 1; l < to; l++ )); do
        if [[ -n "$ci" ]]; then [[ "${_QA_TL[l],,}" =~ $re ]] && return 0
        else [[ "${_QA_TL[l]}" =~ $re ]] && return 0; fi
    done
    return 1
}

_os_skip_reason() {   # -> _QA_SKIPWHY ("" = runs here)
    local line="" os w hit=0 neg=0
    _QA_SKIPWHY=""
    _qa_header "$1" '^#[[:space:]]*QA-OS:[[:space:]]*(.*)' 2 40 && line=${BASH_REMATCH[1]}
    line=${line%%#*}; line=${line%"${line##*[![:space:]]}"}   # (a comment after the systems)
    [[ -z "$line" ]] && return 0
    os=${QA_OS:-Linux}; os=${os,,}; os=${os%% *}
    w=${line,,}
    for w in ${w//,/ }; do
        [[ "$w" == "#"* ]] && break
        if [[ "$w" == !* ]]; then neg=1; [[ "${w#!}" == "$os" ]] && hit=1
        else [[ "$w" == "$os" ]] && hit=1; fi
    done
    if (( neg )); then (( hit )) && _QA_SKIPWHY="QA-OS: not on ${QA_OS:-Linux} ($line)"
    else (( hit )) || _QA_SKIPWHY="QA-OS: ${line} only"; fi
    return 0
}

run_test_file() {
    local test_file=$1
    local name=${test_file##*/}; name=${name%.sh}
    CURRENT_TEST="$name"
    [[ "${QA_PROFILE:-0}" == 1 ]] && qa_profile_begin "$name"
    LAST_FAIL_MSG=""
    SNAP_SEQ=0
    if [[ $DUMP_SNAPS -eq 1 ]]; then mkdir -p "$SNAP_DUMP_DIR"; rm -f "$SNAP_DUMP_DIR/${name}-"*.png 2>/dev/null; fi
    log ""
    log "${CYAN}━━━ $name ━━━${RESET}"
    # A modifier a test left down at the OS level (a lost key-up) turns every later
    # test's keys and clicks into Alt / Ctrl ones: on the Mac an Option stuck from
    # apron-multilayer-ops failed ~60 tests in a row (2026-12-09). Drivers that share
    # one real desktop across tests let them all go here.
    command -v driver_input_release_mods >/dev/null 2>&1 && driver_input_release_mods
    _qa_foreign_check "before $name"

    # Check passed-test cache (skip unless --rerun-passed)
    if [[ $RERUN_PASSED -eq 0 ]] && grep -qxF "$name" "$PASSED_CACHE" 2>/dev/null; then
        skip "$name — already passed (use --rerun-passed to re-run)"
        _record_result "$name" cached 0 "already passed (cache)"
        return
    fi

    # Check for SKIP marker: first non-shebang comment starting with "# SKIP:"
    local skip_reason
    _QA_TL_FILE=""   # (re-read: a file may change between runs of the same name)
    skip_reason=""
    _qa_header "$test_file" '^# SKIP: *(.*)' 2 5 && skip_reason=${BASH_REMATCH[1]}
    [[ -z "$skip_reason" ]] && { _os_skip_reason "$test_file"; skip_reason=$_QA_SKIPWHY; }
    # the adapter's own rules (DRAW: a test written for one DISPLAY_SCALE);
    # adapter_skip_reason_v sets ADAPTER_OUT (no subshell)
    if [[ -z "$skip_reason" ]]; then
        if declare -F adapter_skip_reason_v >/dev/null; then adapter_skip_reason_v "$test_file"; skip_reason=$ADAPTER_OUT
        elif declare -F adapter_skip_reason >/dev/null; then skip_reason=$(adapter_skip_reason "$test_file"); fi
    fi
    if [[ -n "$skip_reason" ]]; then
        skip "$name — $skip_reason"
        log "  ${YELLOW}  Run manually: bin/qa --adapter <adapter> $TESTS_DIR/$name.sh${RESET}"
        _record_result "$name" skip 0 "$skip_reason"
        return
    fi

    # Track failures before this test; time the whole thing for ETA history.
    local fail_before=$FAIL
    local _t0=$SECONDS

    # Each test is atomic: fresh app instance. Re-assert the blessed cfg first —
    # the previous test's app may have written its live config back over it.
    adapter_ensure_config
    # Optional adapter hook: derive per-test launch options from the test file
    # (e.g. DRAW's `# QA-OPTIONS:` → --option overrides) before the app starts.
    if declare -F adapter_pre_launch >/dev/null; then adapter_pre_launch "$test_file"; fi
    # `# QA-SYNC: off` - this test's waits sleep their full time (see qa_settle)
    QA_SYNC_OFF=0
    _qa_header "$test_file" '^[[:space:]]*#[[:space:]]*qa-sync:[[:space:]]*off' 1 0 i && QA_SYNC_OFF=1
    _crash_snapshot
    QA_SYNC_SAVED_US=0; QA_SETTLE_N=0; QA_SETTLE_CAPPED=0
    # flight recorder (QA_VIDEO=0: off): film the test, keep it only if it fails
    local _vid=""
    QA_TIMELINE=""
    if [[ "${QA_VIDEO:-1}" != 0 ]] && declare -F driver_record_start >/dev/null && [[ -n "${EPOCHREALTIME:-}" ]]; then
        mkdir -p "$RESULTS_DIR/videos"
        _vid="$RESULTS_DIR/videos/$name.mkv"
        rm -f "$_vid" "$RESULTS_DIR/videos/$name".* "$RESULTS_DIR/videos/$name-sheet.png"
        if driver_record_start "$_vid"; then
            QA_TL_T0=${EPOCHREALTIME/./}; QA_TIMELINE="$RESULTS_DIR/videos/$name.timeline.tsv"
        else _vid=""; fi
    fi
    # `# QA-LAUNCH: self` - the test starts the app itself (its own arguments,
    # files it makes first): no launch here for it to quit straight away
    # (QA_SELF_LAUNCH=0: ignore the header - the A/B check that a test starts the same)
    if [[ "${QA_SELF_LAUNCH:-1}" != 0 ]] && _qa_header "$test_file" '^[[:space:]]*#[[:space:]]*qa-launch:[[:space:]]*self' 1 0 i; then
        dbg "QA-LAUNCH: self - $name starts the app itself"
        if declare -F adapter_self_launch >/dev/null; then adapter_self_launch; fi
    else
        adapter_launch 15
    fi
    # Run it under a watchdog (a hung test must never leave the run in limbo).
    _run_test_guarded "$test_file" "$name"
    # (the film ends with the test, not with the app closing)
    [[ -n "$_vid" ]] && driver_record_stop
    # Trapped runtime errors leave the app running, so this is the only automatic
    # signal that something raised during the test.
    assert_no_crash_log "$name — no runtime errors trapped"
    adapter_quit
    if [[ -n "$_vid" ]]; then
        QA_TIMELINE=""
        if [[ $FAIL -eq $fail_before ]]; then
            rm -f "$_vid"   # QA_TIMELINE_KEEP=1: keep a pass's timeline (where did the time go?)
            [[ "${QA_TIMELINE_KEEP:-0}" == 1 ]] || rm -f "$RESULTS_DIR/videos/$name.timeline.tsv"
        elif [[ -s "$_vid" ]]; then
            "${QA_HARNESS_ROOT:-.}/bin/qa-video-sheet" "$_vid" "$RESULTS_DIR/videos/$name.timeline.tsv" "$RESULTS_DIR/videos/$name-sheet.png" >/dev/null 2>&1
            log "${YELLOW}  ▶ flight recorder: videos/$name.mkv$([[ -s "$RESULTS_DIR/videos/$name-sheet.png" ]] && echo " + videos/$name-sheet.png (frames with the log line at each)")${RESET}"
        fi
    fi
    local _dur=$(( SECONDS - _t0 ))
    _record_duration "$name" "$_dur"
    # frame sync: the fixed waits this test did not sleep (qa_settle) - per test and run
    local _sv=$(( ${QA_SYNC_SAVED_US:-0} / 1000000 ))
    QA_SYNC_SAVED_TOTAL=$(( ${QA_SYNC_SAVED_TOTAL:-0} + _sv ))
    log "${GREEN}  ► $name: done (${_dur}s$( (( _sv > 0 )) && echo ", frame sync saved ${_sv}s"))${RESET}"
    # the app never settled: nearly every synced wait ran to its cap with the app still
    # busy - something redraws on its own every frame (an idle bug in the app, or a state
    # that changes on the clock the adapter should count as not settled). Found this
    # way: DRAW's Pen panel docked out of sight redrew the GUI every frame (2026-12-17).
    if (( ${QA_SETTLE_N:-0} >= 20 && ${QA_SETTLE_CAPPED:-0} * 100 >= ${QA_SETTLE_N:-0} * 80 )); then
        log "${YELLOW}  ⚠ $name: the app settled in only $(( QA_SETTLE_N - QA_SETTLE_CAPPED )) of $QA_SETTLE_N waits - it keeps redrawing with no input (an idle bug?); the waits ran to their caps${RESET}"
        mkdir -p "$RESULTS_DIR" && printf '%s\t%s\t%s\n' "$name" "$QA_SETTLE_N" "$QA_SETTLE_CAPPED" >> "$RESULTS_DIR/never-settled.tsv"
    fi

    # Record in passed cache if no new failures
    if [[ $FAIL -eq $fail_before ]]; then
        mkdir -p "$RESULTS_DIR"
        echo "$name" >> "$PASSED_CACHE"
        _record_result "$name" pass "$_dur" ""
    else
        # a box over the desktop is the likelier cause than the app: say so in the result
        _qa_foreign_check "after $name failed"
        [[ -n "$FOREIGN_SEEN" ]] && LAST_FAIL_MSG="[a window no test opened was up: $FOREIGN_SEEN] $LAST_FAIL_MSG"
        _record_result "$name" fail "$_dur" "$LAST_FAIL_MSG"
    fi
}

# Add this run to the local stats ledger (bin/qa-stats, SQLite). Never fails a run:
# no python3, a locked database, anything - it just does not record. QA_STATS=0 skips it.
_qa_stats_ingest() {
    [[ "${QA_STATS:-1}" == 0 ]] && return 0
    local py; py=$(command -v python3 || command -v python) || return 0
    [[ "$py" == *WindowsApps* ]] && return 0   # [Windows] the Store stub, not a Python
    "$py" "${QA_HARNESS_ROOT:-.}/bin/qa-stats" ingest -q "$RESULTS_DIR" >/dev/null 2>&1 || true
}

# A box no test asked for (Windows' "Application Error", a crash reporter, a message
# box an app left up) takes every click: each later test failed "action had no effect"
# behind one for hours (thinkpad 2026-12-15). Drivers that can see them define
# driver_foreign_windows; here: screenshot, close each, and end the run if one stays.
FOREIGN_SEEN=""
_qa_foreign_check() {
    FOREIGN_SEEN=""
    declare -F driver_foreign_windows >/dev/null || return 0
    local list hw left shot exe cls title
    if declare -F driver_foreign_windows_v >/dev/null; then driver_foreign_windows_v; list=$DRIVER_OUT
    else list=$(driver_foreign_windows); fi
    [[ -n "$list" ]] || return 0
    shot="$SCREENSHOTS_DIR/FOREIGN-${CURRENT_TEST:-run}-$$.png"
    driver_capture_full "$shot" >/dev/null 2>&1 || shot="(no screenshot)"
    while IFS=$'\t' read -r hw _ exe cls title; do
        [[ -n "$hw" ]] || continue
        warn "a window no test opened is up ($1): [$exe] $cls \"$title\" - closing it (screenshot $shot)"
        driver_close_window "$hw"
        FOREIGN_SEEN="${FOREIGN_SEEN:+$FOREIGN_SEEN; }$exe \"$title\""
    done <<< "$list"
    sleep 1
    left=$(driver_foreign_windows)
    [[ -n "$left" ]] || { info "  ↳ closed"; return 0; }
    QA_ABORT_REASON="a window no test opened stays up: $(cut -f3,5 <<< "$left" | head -1 | tr '\t' ' ') - every later click would land on it"
    exit 3
}

# ── early exit: say why ──────────────────────────────────────────────────────
# A run that ends before its "done" status (the app binary vanished mid-run, a
# Ctrl+C, an adapter `exit`) used to leave status.json saying "running" - a
# dashboard could only guess it had stopped. Mark it aborted, with the reason
# (QA_ABORT_REASON from whoever bailed out, else the exit code).
_qa_on_exit() {
    local rc=$? reason
    rm -f "${TMPDIR:-/tmp}/qa-state.$$" "${TMPDIR:-/tmp}/qa-parse.$$" 2>/dev/null
    adapter_quit
    declare -F driver_run_end >/dev/null && driver_run_end
    [[ "${_QA_DONE:-0}" -eq 1 || ! -f "$STATUS_JSON" ]] && return
    reason=${QA_ABORT_REASON:-"runner exited (code $rc)"}
    reason=${reason//\\/\/}; reason=${reason//\"/\'}
    sed -i "s/\"phase\":\"[a-z]*\"/\"phase\":\"aborted\",\"reason\":\"${reason//\//\\/}\"/" "$STATUS_JSON" 2>/dev/null
    [[ -n "$LOG_FILE" ]] && cp -f "$STATUS_JSON" "${LOG_FILE%.log}.json" 2>/dev/null
    log "${RED}  ✗ RUN ABORTED — ${reason}${RESET}"
    _qa_stats_ingest
}

# ── per-test watchdog ─────────────────────────────────────────────────────────
# A test is sourced into a SUBSHELL so it can be killed: a hung step (an app
# stuck behind a dialog, an input call that never returns, a wait loop on a
# condition that never comes) used to hang the whole run forever - the status
# file stopped moving and nothing ever ended it (one run sat 30 min in a test).
# Past its limit the subshell's whole process tree is killed, the test FAILs
# "timed out", and the run goes on (adapter_quit / adapter_after_test clean up
# the app). The test's counters and the adapter's app state come back through a
# state file, so pass/fail tallies, LAST_FAIL_MSG and relaunched app pids survive.
#   limit: `# QA-TIMEOUT: <seconds>` in the test's header, else $QA_TEST_TIMEOUT
#   (default 600s - the slowest normal test takes ~4 min).
QA_TEST_TIMEOUT=${QA_TEST_TIMEOUT:-600}
_STATE_VARS="PASS FAIL SKIP LAST_FAIL_MSG SNAP_SEQ QA_SYNC_SAVED_US QA_SETTLE_N QA_SETTLE_CAPPED"

_test_timeout_for() {   # -> _QA_LIMIT
    _QA_LIMIT=$QA_TEST_TIMEOUT
    _qa_header "$1" '^# QA-TIMEOUT: *([0-9]+)' 2 40 && _QA_LIMIT=${BASH_REMATCH[1]}
    return 0
}

_kill_tree() {   # _kill_tree PID [SIG] - children first, then the pid
    local pid=$1 sig=${2:-TERM} c
    for c in $(pgrep -P "$pid" 2>/dev/null); do _kill_tree "$c" "$sig"; done
    kill "-$sig" "$pid" 2>/dev/null
}

_run_test_guarded() {
    local test_file=$1 name=$2 limit state tpid t0 timed_out=0 fail0=$FAIL
    _test_timeout_for "$test_file"; limit=$_QA_LIMIT
    # a script that does not parse never ran: a FAIL, not a quiet pass
    # (parsed as a function body - no process: a bash -n was ~150 ms on Windows)
    local perr="${TMPDIR:-/tmp}/qa-parse.$$" _pl=() _body
    _qa_test_lines "$test_file"; printf -v _body '%s\n' "${_QA_TL[@]}"
    if ! eval "_qa_parse_check() {
$_body
}" 2>"$perr"; then
        mapfile -t -n 3 _pl < "$perr"
        fail "$name — the test script does not parse: ${_pl[*]}"
        return
    fi
    unset -f _qa_parse_check
    state="${TMPDIR:-/tmp}/qa-state.$$"
    : > "$state"
    (
        # _QA_RC / _QA_DONE: how the script ended. It reaching its last line
        # (or a deliberate 'exit 0') is a normal end; anything else - an unbound
        # variable under set -u, a failed command under set -e, 'exit 1' - died
        # part way, and the checks after that point never ran.
        # shellcheck disable=SC2064
        trap "_QA_RC=\$?; { declare -p $_STATE_VARS ${ADAPTER_STATE_VARS:-} 2>/dev/null; echo \"_QA_RC=\$_QA_RC\"; echo \"_QA_DONE=\${_QA_DONE:-0}\"; } > '$state'" EXIT
        _QA_DONE=0
        # shellcheck disable=SC1090
        source "$test_file"
        _QA_DONE=1
    ) &
    tpid=$!
    t0=$SECONDS
    while kill -0 "$tpid" 2>/dev/null; do
        if (( SECONDS - t0 >= limit )); then
            timed_out=1
            _kill_tree "$tpid" TERM
            sleep 1
            _kill_tree "$tpid" KILL
            break
        fi
        sleep 0.05
    done
    wait "$tpid" 2>/dev/null
    # back into the runner's globals (declare -p output would be local in here)
    # shellcheck disable=SC1090
    local _QA_RC=0 _QA_DONE=1
    local _st=""
    [[ -s "$state" ]] && { IFS= read -r -d '' _st < "$state"; _st=$'\n'$_st; eval "${_st//$'\n'declare /$'\n'declare -g }"; }
    if (( timed_out )); then
        fail "$name — TIMED OUT after ${limit}s (killed; the run goes on). Raise it with '# QA-TIMEOUT: <s>' if the test is legitimately long"
    elif [[ "$_QA_DONE" != 1 && "${_QA_RC:-0}" != 0 ]]; then
        fail "$name — the test script DIED part way (exit $_QA_RC: an unbound variable, a failed command, 'exit'); the checks after that never ran - see the error above"
    fi
    # --fail-fast: a failure inside the subshell only ended the subshell
    if [[ $FAIL_FAST -eq 1 && $FAIL -gt $fail0 ]]; then
        adapter_quit
        exit 1
    fi
}

# ── emergency stop ────────────────────────────────────────────────────────────
_qa_stop() {
    echo "Stopping any running QA session..."
    local _me=$$ _pp=${PPID:-0} _cfg_base _killed=0 pid
    _cfg_base="$(basename "${ADAPTER_CONFIG:-}")"
    # 1) Other harness instances (not this --stop invocation or its shell).
    for pid in $(pgrep -f "bin/qa" 2>/dev/null); do
        [[ "$pid" == "$_me" || "$pid" == "$_pp" ]] && continue
        kill "$pid" 2>/dev/null && { echo "  killed harness  $pid"; _killed=1; }
    done
    # 2) The app the harness launched (identified by the blessed config in argv).
    if [[ -n "$_cfg_base" ]]; then
        for pid in $(pgrep -f "$_cfg_base" 2>/dev/null); do
            [[ "$pid" == "$_me" ]] && continue
            kill "$pid" 2>/dev/null && { echo "  killed app      $pid"; _killed=1; }
        done
    fi
    # 3) The input driver + screenshot tool the harness spawns.
    for pid in $(pgrep -x xdotool 2>/dev/null);   do kill "$pid" 2>/dev/null && _killed=1; done
    for pid in $(pgrep -x spectacle 2>/dev/null); do kill "$pid" 2>/dev/null && _killed=1; done
    sleep 0.4
    # 4) Escalate any survivors.
    if [[ -n "$_cfg_base" ]]; then
        for pid in $(pgrep -f "$_cfg_base" 2>/dev/null); do [[ "$pid" == "$_me" ]] && continue; kill -9 "$pid" 2>/dev/null; done
    fi
    for pid in $(pgrep -x xdotool 2>/dev/null); do kill -9 "$pid" 2>/dev/null; done
    [[ "$_killed" -eq 1 ]] && echo "Done — QA session stopped." || echo "Nothing running to stop."
}

_qa_help() {
    cat <<'HELP'
qa — a portable, driver/adapter GUI QA harness.

Usage:  bin/qa --adapter <adapter> [--driver linux-x11] [flags] [tests…]

Selecting tests:
  (none)                        Run every test in the adapter's tests dir
  path/to/test.sh …             Run one or several named test files (globs work)
  --list                        List available tests, then exit

Estimate & report:
  --eta [tests]                 Dry run: print per-test + total ETA, then exit
  --report [tests]              Open the rendered HTML report when the run ends
  --status [--json]             Show a running suite's progress + finish time

Run mode (shared-screen consent):
  --mode M                      M = offscreen | onscreen | ask
  --offscreen                   Invisible run under Xvfb (default when available)
  --onscreen                    Drive the real screen (warns + shows ETA first)

Debugging:
  --rerun-passed                Re-run tests that previously passed
  --keep-open                   Don't close the app after tests (debugging)
  --fail-fast                   Stop on first failure
  --verbose                     Show every mouse/key action
  --dump-snaps                  Save every compared region + a -where overlay
  --calibrate T                 Outline+label every region() in test T

Maintenance & emergency:
  --reset                       Clear the passed-test cache
  --reset-cfg                   Rebuild the blessed adapter config
  --stop                        EMERGENCY STOP a running QA session

Env: QA_XVFB_RES=WxH  QA_PROJECT=name  QA_CAPTURE=tool  QA_RESULTS_DIR=dir
HELP
}

# Remove ONLY dead runs' PNG frames from a shared screenshots dir. Snapshots and
# FAIL frames embed the runner PID (…_<PID>.png / …-<PID>.png); a run already in
# flight has that PID alive. An indiscriminate `rm *.png` at startup would delete a
# concurrently-running run's in-flight frames — and the victim's asserts then fail
# like app bugs ("regions identical", "could not read colour"), not like
# interference. So keep any file whose embedded PID is still alive; delete the rest
# (genuinely stale frames from finished/dead runs, plus non-PID cruft). This is the
# per-run isolation that makes two adapters (or two of the same) run in parallel
# safely off one shared dir; QA_RESULTS_DIR gives each run its own dir outright.
_qa_clean_dead_snaps() {
    local dir=$1 f base pid
    [[ -d "$dir" ]] || return 0
    shopt -s nullglob
    for f in "$dir"/*.png; do
        base=${f##*/}
        pid=${base%.png}; pid=${pid##*[-_]}   # trailing …<sep><PID>.png
        if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
            continue   # a live run owns this frame — never touch it
        fi
        rm -f "$f" 2>/dev/null
    done
    shopt -u nullglob
}

# ── entrypoint ────────────────────────────────────────────────────────────────
qa_main() {
    local -a QA_ARGS=("$@")

    # Parse flags
    local _want_mode=0 _want_jobs=0 arg
    for arg in "$@"; do
        if [[ $_want_mode -eq 1 ]]; then MODE="$arg"; _want_mode=0; continue; fi
        if [[ $_want_jobs -eq 1 ]]; then JOBS="$arg"; _want_jobs=0; continue; fi
        [[ "$arg" == "--jobs" || "$arg" == "-j" ]] && { _want_jobs=1; continue; }
        [[ "$arg" == --jobs=* ]]         && JOBS="${arg#--jobs=}"
        [[ "$arg" == "--keep-open" ]]    && KEEP_OPEN=1
        [[ "$arg" == "--fail-fast" ]]    && FAIL_FAST=1
        [[ "$arg" == "--verbose" ]]      && VERBOSE=1
        [[ "$arg" == "--rerun-passed" ]] && RERUN_PASSED=1
        [[ "$arg" == "--dump-snaps" ]]   && DUMP_SNAPS=1
        [[ "$arg" == "--calibrate" ]]    && { CALIBRATE=1; RERUN_PASSED=1; }
        [[ "$arg" == "--eta" ]]          && ETA=1
        [[ "$arg" == "--report" ]]       && REPORT=1
        [[ "$arg" == "--mode" ]]         && { _want_mode=1; continue; }
        [[ "$arg" == --mode=* ]]         && MODE="${arg#--mode=}"
        [[ "$arg" == "--offscreen" ]]    && MODE="offscreen"
        [[ "$arg" == "--onscreen" ]]     && MODE="onscreen"
        # Pass DRAW's own developer mode through (input conflict audit → inputs.log)
        [[ "$arg" == "--developer" ]]    && DRAW_EXTRA_ARGS="--developer"
    done

    mkdir -p "$RESULTS_DIR" "$SCREENSHOTS_DIR"
    _qa_clean_dead_snaps "$SCREENSHOTS_DIR"   # PID-scoped: never wipe a live run's frames
    [[ $CALIBRATE -eq 1 ]] && { mkdir -p "$CALIBRATE_DIR"; rm -f "$CALIBRATE_DIR"/*.png 2>/dev/null; }
    LOG_FILE="$RESULTS_DIR/run-$(date '+%Y%m%d-%H%M%S').log"
    RESULTS_TSV="${LOG_FILE%.log}.tsv"   # structured results paired with this run's log

    # ── CLI subcommands that exit ─────────────────────────────────────────────
    case "${1:-}" in
        --stop|--abort|--kill)
            _qa_stop; exit 0 ;;
        --list)
            echo "Available tests:"
            for f in "$TESTS_DIR"/*.sh; do echo "  $(basename "$f" .sh)"; done
            exit 0 ;;
        --status)
            if [[ "${2:-}" == "--json" || "${2:-}" == "json" ]]; then
                [[ -f "$STATUS_JSON" ]] && cat "$STATUS_JSON" || { echo '{"phase":"none"}'; exit 1; }
            else
                [[ -f "$STATUS_TXT" ]] && cat "$STATUS_TXT" || { echo "No run status yet (nothing has run in this results dir)."; exit 1; }
            fi
            exit 0 ;;
        --reset)
            rm -f "$PASSED_CACHE"; echo "Passed-test cache cleared."; exit 0 ;;
        --reset-cfg)
            rm -f "${ADAPTER_CONFIG:-}"; adapter_ensure_config; exit 0 ;;
        --help|-h)
            _qa_help; exit 0 ;;
    esac

    # ── Run mode: offscreen (Xvfb) vs onscreen (real-screen takeover) ─────────
    local _have_xvfb=0; driver_offscreen_available && _have_xvfb=1
    EFFECTIVE_MODE="$MODE"
    [[ -z "$EFFECTIVE_MODE" ]] && { [[ $_have_xvfb -eq 1 ]] && EFFECTIVE_MODE=offscreen || EFFECTIVE_MODE=onscreen; }
    # Already inside our own Xvfb re-exec → we ARE offscreen; never recurse.
    [[ -n "${QA_IN_XVFB:-}" ]] && EFFECTIVE_MODE=offscreen

    if [[ "$EFFECTIVE_MODE" == ask ]]; then
        if [[ $_have_xvfb -eq 0 ]]; then
            EFFECTIVE_MODE=onscreen
        elif [[ -t 0 ]]; then
            printf '» Run [O]ffscreen (invisible, Xvfb) or on[s]creen (drives your real screen)? [O/s] ' >&2
            read -r _ans
            [[ "$_ans" =~ ^[sS] ]] && EFFECTIVE_MODE=onscreen || EFFECTIVE_MODE=offscreen
        else
            EFFECTIVE_MODE=offscreen
        fi
    fi

    if [[ "$EFFECTIVE_MODE" == offscreen && $_have_xvfb -eq 0 && -z "${QA_IN_XVFB:-}" ]]; then
        warn "offscreen requested but Xvfb/xvfb-run not found — falling back to onscreen"
        EFFECTIVE_MODE=onscreen
    fi

    # --jobs N: N workers, each under its own Xvfb - only offscreen (one real desktop)
    [[ "$JOBS" =~ ^[0-9]+$ ]] || JOBS=1
    if (( JOBS > 1 )) && [[ "$EFFECTIVE_MODE" != offscreen || -n "${QA_WORKER:-}" ]]; then
        [[ -z "${QA_WORKER:-}" ]] && warn "--jobs needs an offscreen run - running one at a time"
        JOBS=1
    fi
    # Re-run under Xvfb for a truly invisible run (skip for --eta: a dry-run
    # estimate never launches anything; skip for --jobs: the workers each start one).
    # WAYLAND_DISPLAY is unset by the driver.
    if [[ "$EFFECTIVE_MODE" == offscreen && -z "${QA_IN_XVFB:-}" && $ETA -eq 0 && $JOBS -le 1 ]]; then
        echo "» Offscreen: launching under Xvfb — nothing appears on your screen." >&2
        export QA_IN_XVFB=1
        driver_run_offscreen "${QA_SELF:-$0}" \
            --adapter "${QA_ADAPTER_ARG:?}" --driver "${QA_DRIVER_ARG:-linux-x11}" \
            "${QA_ARGS[@]}"
        exit $?
    fi

    command -v driver_check_deps >/dev/null 2>&1 && { driver_check_deps || exit 1; }
    _calibrate_ae
    trap '_qa_on_exit' EXIT
    # A real desktop's helpers can take the app's keys before it sees them (on the
    # Mac farm Rectangle's Ctrl+Option+C centred DRAW's window: every click after
    # it landed 50 pt off). driver_run_begin pauses them, driver_run_end (at exit)
    # gives them back.
    declare -F driver_run_begin >/dev/null && driver_run_begin
    trap 'QA_ABORT_REASON="stopped (Ctrl+C / killed)"; exit 130' INT TERM

    # Count cached passes for banner
    local _CACHED_COUNT=0
    [[ -f "$PASSED_CACHE" ]] && _CACHED_COUNT=$(wc -l < "$PASSED_CACHE")

    log "═══════════════════════════════════════════════════"
    log " $PROJECT_NAME QA — $(date '+%Y-%m-%d %H:%M:%S')"
    log " Adapter: ${ADAPTER_NAME:-?}   Config: ${ADAPTER_CONFIG:-none}${DRAW_EXTRA_ARGS:+  Args: $DRAW_EXTRA_ARGS}"
    log " Mode: ${EFFECTIVE_MODE}${QA_IN_XVFB:+ (Xvfb)}"
    if [[ $_CACHED_COUNT -gt 0 ]]; then
        if [[ $RERUN_PASSED -eq 1 ]]; then
            log " Cache: ${_CACHED_COUNT} passed (re-running all)"
        else
            log " Cache: ${_CACHED_COUNT} already passed (--rerun-passed to redo)"
        fi
    fi
    log "═══════════════════════════════════════════════════"

    # Collect test files (skip flags)
    local -a TEST_FILES=() _NOT_FOUND=()
    local _skip_val=0
    for arg in "$@"; do
        if (( _skip_val )); then _skip_val=0; continue; fi
        [[ "$arg" == "--jobs" || "$arg" == "-j" ]] && { _skip_val=1; continue; }   # (its value is no file)
        [[ "$arg" == --* ]] && continue
        # a bare --mode VALUE token (offscreen/onscreen/ask) is not a file, so the
        # -f guard below naturally skips it.
        if [[ -f "$arg" ]]; then TEST_FILES+=("$arg")
        elif [[ "$arg" != offscreen && "$arg" != onscreen && "$arg" != ask ]]; then _NOT_FOUND+=("$arg"); fi
    done
    # Tests were named but none exists: stop, never fall back to the whole suite.
    # (A shell that did not split a list - zsh's unquoted $VAR - hands over ONE
    # bogus path; the full-suite fallback then ran for hours, five times.)
    if [[ ${#TEST_FILES[@]} -eq 0 && ${#_NOT_FOUND[@]} -gt 0 ]]; then
        log "${RED}No such test file: ${_NOT_FOUND[0]:0:200}${RESET}"
        (( ${#_NOT_FOUND[@]} > 1 )) && log "${RED}(and $(( ${#_NOT_FOUND[@]} - 1 )) more)${RESET}"
        log "Name the files one argument each (zsh: \${=VAR} or a literal array), or none for the whole suite."
        QA_ABORT_REASON="no such test file"; exit 2
    fi
    if [[ ${#TEST_FILES[@]} -eq 0 && -z "${QA_QUEUE:-}" ]]; then
        for f in "$TESTS_DIR"/*.sh; do
            [[ -f "$f" ]] && TEST_FILES+=("$f")
        done
    fi

    # ── ETA: estimate this run from per-test duration history ────────────────
    _ledger_durations   # (here, not in _eta_for's $(...): a subshell would redo it each test)
    local _ETA_TOTAL=0 _ETA_ROWS="" _nm _e f
    _TEST_ETA=()   # per-test seconds, parallel to TEST_FILES (0 = cached-skip)
    local _row _now
    for f in "${TEST_FILES[@]}"; do
        _nm=${f##*/}; _nm=${_nm%.sh}
        if [[ $RERUN_PASSED -eq 0 ]] && grep -qxF "$_nm" "$PASSED_CACHE" 2>/dev/null; then
            _TEST_ETA+=(0)
            printf -v _row '   %-30s %8s  (cached — skip)' "$_nm" "-"
        else
            _eta_for_v "$_nm"; _e=$_QA_ETA
            _TEST_ETA+=("$_e")
            _ETA_TOTAL=$(( _ETA_TOTAL + _e ))
            _fmt_secs_v "$_e"; printf -v _row '   %-30s %8s' "$_nm" "$_FS"
        fi
        _ETA_ROWS+=$_row$'\n'
    done
    local _ETA_DONE; printf -v _now '%(%s)T' -1; printf -v _ETA_DONE '%(%H:%M:%S)T' $(( _now + _ETA_TOTAL ))
    if [[ $CALIBRATE -eq 0 ]]; then
        log ""
        log "${CYAN}ETA — ${#TEST_FILES[@]} test(s), est. total $(_fmt_secs "$_ETA_TOTAL")${_ETA_DONE:+, done ~${_ETA_DONE}}${RESET}"
        [[ $ETA -eq 1 || $VERBOSE -eq 1 ]] && printf '%s' "$_ETA_ROWS"
    fi
    [[ $ETA -eq 1 ]] && exit 0
    (( JOBS > 1 )) && qa_par_run "${TEST_FILES[@]}"   # (exits)

    # Onscreen runs drive the REAL mouse & keyboard — warn (with ETA) first.
    if [[ "$EFFECTIVE_MODE" == onscreen && -z "${QA_IN_XVFB:-}" ]]; then
        log ""
        log "${YELLOW}⚠ ONSCREEN — the harness will drive your real mouse & keyboard for ~$(_fmt_secs "$_ETA_TOTAL")${_ETA_DONE:+ (done ~${_ETA_DONE})}.${RESET}"
        log "${YELLOW}  Keep your hands off the mouse/keyboard until it finishes. Ctrl-C aborts.${RESET}"
        if [[ "$MODE" != onscreen && -t 0 ]]; then
            printf 'Proceed on the real screen? [y/N] ' >&2
            read -r _go
            [[ "$_go" =~ ^[yY] ]] || { log "Aborted — try --mode offscreen for an invisible run."; exit 130; }
        fi
    fi

    local LAST_TEST_FILE=""
    for f in "${TEST_FILES[@]}"; do LAST_TEST_FILE="$f"; done

    local ORIG_KEEP_OPEN=$KEEP_OPEN
    local RUN_T0=$SECONDS _TOTAL=${#TEST_FILES[@]} _i=0 _name
    _status_meta_init
    mkdir -p "$RESULTS_DIR"
    for f in "${TEST_FILES[@]}"; do basename "$f" .sh; done > "$RESULTS_DIR/run-plan.txt"   # this run's tests, in order
    _register_results_dir
    [[ "${QA_PROFILE:-0}" == 1 ]] && { qa_profile_install; log " Profile: every helper timed -> $RESULTS_DIR/profile/ (bin/qa-profile)"; }
    _write_status starting 0 "$_TOTAL" "-" 0 "$_ETA_TOTAL"
    local _qn
    # a --jobs worker takes its tests from the shared queue, one at a time
    if [[ -n "${QA_QUEUE:-}" ]]; then
        TEST_FILES=(); _TOTAL=$(wc -l < "$QA_QUEUE"); LAST_TEST_FILE=""
        while _qn=$(_qa_queue_pop); [[ -n "$_qn" ]]; do
            [[ -f "$TESTS_DIR/$_qn.sh" ]] || { _record_result "$_qn" fail 0 "worker $QA_WORKER: no such test file in $TESTS_DIR"; continue; }
            KEEP_OPEN=0
            _write_status running $(( _i + 1 )) "$_TOTAL" "$_qn" $(( SECONDS - RUN_T0 )) 0
            run_test_file "$TESTS_DIR/$_qn.sh"
            _i=$(( _i + 1 ))
            if declare -F adapter_after_test >/dev/null; then adapter_after_test; fi
            sleep 0.5
        done
    fi
    for f in "${TEST_FILES[@]}"; do
        if [[ "$f" == "$LAST_TEST_FILE" ]]; then KEEP_OPEN=$ORIG_KEEP_OPEN; else KEEP_OPEN=0; fi
        _name=${f##*/}; _name=${_name%.sh}
        _suffix_eta_v "$_i"
        _write_status running $(( _i + 1 )) "$_TOTAL" "$_name" \
            $(( SECONDS - RUN_T0 )) "$_QA_SUF"
        run_test_file "$f"
        _i=$(( _i + 1 ))
        # Between-test cleanup hook: gives the adapter a chance to make sure the
        # just-finished test's app is fully GONE before the next launch, so
        # instances never overlap and contend for CPU/GPU (which drops inputs and
        # causes load-induced flakes). Runs BETWEEN tests only — a test that
        # relaunches the app internally is unaffected.
        if declare -F adapter_after_test >/dev/null; then adapter_after_test; fi
        sleep 0.5
    done
    KEEP_OPEN=$ORIG_KEEP_OPEN
    _write_status done "$_TOTAL" "$_TOTAL" "-" $(( SECONDS - RUN_T0 )) 0

    log ""
    log "═══════════════════════════════════════════════════"
    log " Results: ${GREEN}${PASS} passed${RESET}  ${RED}${FAIL} failed${RESET}  ${YELLOW}${SKIP} skipped${RESET}"
    (( ${QA_SYNC_SAVED_TOTAL:-0} > 0 )) && log " Frame sync: ${QA_SYNC_SAVED_TOTAL}s of fixed waits not slept"
    log " Log → $LOG_FILE"
    [[ $CALIBRATE -eq 1 ]] && log " ${CYAN}Calibration frames → $CALIBRATE_DIR${RESET}"
    log "═══════════════════════════════════════════════════"

    # ── Rendered report ──────────────────────────────────────────────────────
    if [[ -s "$RESULTS_TSV" ]] && command -v python3 &>/dev/null && [[ -n "${QA_REPORT_PY:-}" ]]; then
        local REPORT_HTML="$RESULTS_DIR/report.html"
        local REPORT_JUNIT="$RESULTS_DIR/junit.xml"
        if python3 "$QA_REPORT_PY" \
                --project "$PROJECT_NAME" --run "$RESULTS_TSV" \
                --out "$REPORT_HTML" --junit "$REPORT_JUNIT" 2>/dev/null; then
            log " ${CYAN}Report → $REPORT_HTML${RESET}"
            log " ${CYAN}JUnit  → $REPORT_JUNIT${RESET}"
            [[ $REPORT -eq 1 ]] && command -v xdg-open &>/dev/null && xdg-open "$REPORT_HTML" &>/dev/null &
        fi
    fi

    [[ $FAIL -eq 0 ]]
}
