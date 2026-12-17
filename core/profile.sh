# core/profile.sh - where does a test's time go? (QA_PROFILE=1)
#
# Every function the harness has defined when the run starts (core, adapter,
# driver) is wrapped with a timer, and so is `sleep`. Each call appends one line
# to $RESULTS_DIR/profile/<test>.tsv:
#
#     name <TAB> start <TAB> end <TAB> depth <TAB> pid <TAB> caller
#
# (epoch seconds with microseconds; depth = wrapped calls already open in that
# process; caller = the function that called it, "main" = the test body).
# bin/qa-profile adds it up: time per helper (inclusive / exclusive), sleeps by
# who slept, launch / quit, and what the test body did between helpers.
#
# Functions a test library defines later (sourced inside the test) are not
# wrapped; the helpers they call are, so their sleeps still show (caller = the
# library function). Off by default: the wrappers cost ~0.1 ms a call.

_PROF_D=0
_PROF_FILE=""
# Not wrapped: called by the wrappers, or too small / too frequent to time, or they
# read their own caller (FUNCNAME / caller) and a wrapper would shift it.
_PROF_SKIP=" _prof_rec qa_profile_install qa_profile_begin log info warn dbg pass fail skip _json_str _fmt_secs _now _qa_scale _qa_scale_v _qa_sleep_raw driver_sleep sleep "

_prof_rec() {   # _prof_rec NAME START CALLER
    [[ -n "$_PROF_FILE" ]] || return 0
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$EPOCHREALTIME" "$_PROF_D" "$BASHPID" "$3" >> "$_PROF_FILE"
}

qa_profile_install() {
    [[ -n "${_PROF_INSTALLED:-}" ]] && return 0
    _PROF_INSTALLED=1
    local f body
    for f in $(declare -F | awk '{print $3}'); do
        [[ "$_PROF_SKIP" == *" $f "* || "$f" == __p_* ]] && continue
        body=$(declare -f "$f") || continue
        eval "__p_${f}${body#"$f"}"
        eval "$f() { local _pt=\$EPOCHREALTIME _pc=\${FUNCNAME[1]:-main}; (( _PROF_D++ )); __p_$f \"\$@\"; local _rc=\$?; (( _PROF_D-- )); _prof_rec $f \"\$_pt\" \"\$_pc\"; return \$_rc; }"
    done
    sleep() { local _pt=$EPOCHREALTIME _pc=${FUNCNAME[1]:-main}; _qa_sleep_raw "$@"; local _rc=$?; _prof_rec sleep "$_pt" "$_pc"; return $_rc; }
}

qa_profile_begin() {   # qa_profile_begin TESTNAME - a fresh file for this test
    mkdir -p "$RESULTS_DIR/profile"
    _PROF_FILE="$RESULTS_DIR/profile/$1.tsv"
    : > "$_PROF_FILE"
    _PROF_D=0
}
