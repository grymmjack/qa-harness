# core/parallel.sh - run a suite on N workers at once (--jobs N / QA_JOBS=N).
#
# Offscreen only (each worker is its own runner under its own Xvfb - a real
# desktop has one mouse). The parent never opens a display: it orders the tests
# longest first (durations.tsv), writes them to a queue, starts N workers and
# watches them, then merges what they wrote into ITS results folder as one run -
# one run-<stamp>.tsv / .log / .json, durations, the passed cache, one ledger
# entry. The dashboard sees that one run (workers do not register).
#
# A worker is `bin/qa` again with QA_WORKER=i QA_QUEUE=<file>: it pops the next
# test name from the queue (flock) until the queue is empty. What makes N copies
# of an app safe side by side is the adapter's business:
#
#     adapter_par_worker I DIR   - print NAME=VALUE lines: the environment worker I
#                                  runs with (DIR = its results folder, made empty).
#                                  DRAW's: a synced copy of the checkout (its dumps,
#                                  its QA config, fixtures), its own data folder,
#                                  its own TMPDIR.
#
# Without the hook every worker gets only its own results folder and TMPDIR.

JOBS=${QA_JOBS:-1}

_qa_queue_pop() {   # -> the next test name, "" when the queue is empty
    local q=$QA_QUEUE line fd
    exec {fd}>>"$q.lock"
    flock "$fd"
    line=$(head -n 1 "$q" 2>/dev/null)
    [[ -n "$line" ]] && sed -i '1d' "$q"
    flock -u "$fd"
    exec {fd}>&-
    printf '%s' "$line"
}

# _par_merge OUT_TSV - every worker's results so far, one file (finish order)
_par_merge() {
    local out=$1 w
    : > "$out.tmp"
    for w in "$PAR_ROOT"/w*/; do
        cat "$w"run-*.tsv 2>/dev/null >> "$out.tmp"
    done
    mv -f "$out.tmp" "$out"
}

_par_checks() {   # PASS / FAIL = checks (assertions), as a serial run counts them
    local w a b
    PASS=0; FAIL=0
    for w in "$PAR_ROOT"/w*/; do
        a=$(grep -h -c "✓ PASS" "$w"run-*.log 2>/dev/null | awk '{s+=$1} END{print s+0}')
        b=$(grep -h -c "✗ FAIL" "$w"run-*.log 2>/dev/null | awk '{s+=$1} END{print s+0}')
        PASS=$(( PASS + a )); FAIL=$(( FAIL + b ))
    done
}

_par_current() {   # "w1 name · w2 name ..." from the workers' status files
    local w s cur out=""
    for w in "$PAR_ROOT"/w*/; do
        s="$w/status.json"
        [[ -f "$s" ]] || continue
        cur=$(sed -n 's/.*"test":"\([^"]*\)".*/\1/p' "$s")
        [[ -n "$cur" && "$cur" != "-" ]] && out+="${out:+ · }$cur"
    done
    printf '%s' "${out:--}"
}

# _par_busy_cores NCPU - cores busy over the next second (/proc/stat: user nice system
# irq softirq steal of the total), rounded; the 1-minute load average without /proc/stat
_par_busy_cores() {
    local a b
    if [[ -r /proc/stat ]]; then
        a=$(awk '/^cpu /{b = $2+$3+$4+$7+$8+$9; print b, b+$5+$6}' /proc/stat)
        command sleep 1
        b=$(awk '/^cpu /{b = $2+$3+$4+$7+$8+$9; print b, b+$5+$6}' /proc/stat)
        awk -v a="$a" -v b="$b" -v n="$1" 'BEGIN { split(a, x, " "); split(b, y, " ")
            t = y[2] - x[2]; printf "%d", (t > 0 ? (y[1] - x[1]) / t * n : 0) + 0.5 }'
    else
        awk '{printf "%d", $1 + 0.5}' /proc/loadavg 2>/dev/null || echo 0
    fi
}

qa_par_run() {   # qa_par_run TEST_FILE...  (exits)
    local -a files=("$@") pids=()
    local f nm i wdir n_total n_done p f_ n_fail line t0=$SECONDS
    PAR_ROOT="$RESULTS_DIR/par"
    # QA_PAR_LANE: this run's lane - a number no other live parallel run holds, so
    # two runs at once never share an adapter's worker sandboxes (DRAW: a copy of the
    # checkout per worker, kept between runs). Held by a lock fd until this runner
    # exits. (2026-12-16: a -j2 check reused the w1 / w2 a -j8 run was running in.)
    if [[ -z "${QA_PAR_LANE:-}" ]]; then
        local lanes="${XDG_CACHE_HOME:-$HOME/.cache}/qa-harness/par/lanes" l
        mkdir -p "$lanes"
        for (( l = 1; l <= 32; l++ )); do
            exec {_QA_LANE_FD}>"$lanes/$l.lock"
            if flock -n "$_QA_LANE_FD"; then export QA_PAR_LANE=$l; break; fi
            exec {_QA_LANE_FD}>&-
        done
        [[ -z "${QA_PAR_LANE:-}" ]] && export QA_PAR_LANE=$$
    fi
    rm -rf "$PAR_ROOT"; mkdir -p "$PAR_ROOT"
    QA_QUEUE="$PAR_ROOT/queue.txt"
    # longest first: the long tail finishes while the short ones fill the gaps
    for f in "${files[@]}"; do
        nm=$(basename "$f" .sh)
        if [[ $RERUN_PASSED -eq 0 ]] && grep -qxF "$nm" "$PASSED_CACHE" 2>/dev/null; then continue; fi
        _eta_for_v "$nm"; printf '%s\t%s\n' "$_QA_ETA" "$nm"
    done | sort -t$'\t' -k1,1nr | cut -f2 > "$QA_QUEUE"
    n_total=$(wc -l < "$QA_QUEUE")
    (( n_total < JOBS )) && JOBS=$n_total
    (( JOBS < 1 )) && { log "Nothing to run (every test passed before; --rerun-passed to redo)."; exit 0; }
    cp "$QA_QUEUE" "$RESULTS_DIR/run-plan.txt"
    # CPU budget: each worker's app under Xvfb renders in software (Mesa llvmpipe,
    # LP_NUM_THREADS=2) - ~2 cores. Past the free cores, frames slow down and every
    # timer-based behaviour in the app (key repeat after 0.3 s, a double-click
    # window, a drag threshold) starts to fail: 2026-12-16, load 30 on 16 cores,
    # the same tests failed alike with and without frame sync. Fewer workers then
    # (QA_JOBS_FORCE=1 keeps N).
    # Busy cores NOW (/proc/stat over 1 s), not the load average: that lags by minutes,
    # and a run started right after another one read the last run's load 15, got 1
    # worker of 6 and took 70 min instead of ~15 (2026-12-16).
    local ncpu load free cap
    ncpu=$(nproc 2>/dev/null || echo 4)
    load=$(_par_busy_cores "$ncpu")
    free=$(( ncpu - load )); (( free < 2 )) && free=2
    cap=$(( free / ${QA_CORES_PER_JOB:-2} )); (( cap < 1 )) && cap=1
    if (( JOBS > cap )) && [[ "${QA_JOBS_FORCE:-0}" != 1 ]]; then
        log " Parallel: $JOBS workers asked, $cap fit ($ncpu cores, $load busy, ~${QA_CORES_PER_JOB:-2} a worker) - running $cap (QA_JOBS_FORCE=1 for $JOBS)"
        JOBS=$cap
        (( JOBS > n_total )) && JOBS=$n_total
    fi
    log " Parallel: $n_total tests on $JOBS workers (longest first) -> $PAR_ROOT"
    _status_meta_init
    _register_results_dir
    _write_status starting 0 "$n_total" "-" 0 "$(( _ETA_TOTAL / JOBS ))"
    trap '_qa_par_abort' INT TERM
    for (( i = 1; i <= JOBS; i++ )); do
        wdir="$PAR_ROOT/w$i"; mkdir -p "$wdir/tmp"
        # LP_NUM_THREADS: Mesa's software GL (Xvfb) starts a thread per core in every
        # app - N apps x all cores fight; QA_NICE: workers yield to the desktop
        local -a env_=("QA_WORKER=$i" "QA_QUEUE=$QA_QUEUE" "QA_RESULTS_DIR=$wdir" "QA_STATS=0" "TMPDIR=$wdir/tmp" "QA_JOBS=1"
                       "LP_NUM_THREADS=${QA_LP_THREADS:-2}")
        if declare -F adapter_par_worker >/dev/null; then
            while IFS= read -r line; do [[ "$line" == *=* ]] && env_+=("$line"); done < <(adapter_par_worker "$i" "$wdir")
        fi
        env -u QA_IN_XVFB "${env_[@]}" nice -n "${QA_NICE:-5}" "$QA_SELF" --adapter "$QA_ADAPTER_ARG" --driver "$QA_DRIVER_ARG" \
            --rerun-passed --offscreen ${DRAW_EXTRA_ARGS:+--developer} > "$wdir/worker.out" 2>&1 < /dev/null &
        pids+=($!)
        log "   worker $i: pid $! -> $wdir"
    done
    PAR_PIDS="${pids[*]}"
    local alive est
    while :; do
        alive=0
        for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null && alive=$(( alive + 1 )); done
        _par_merge "$RESULTS_TSV"
        n_done=$(wc -l < "$RESULTS_TSV")
        _par_checks
        # left: the queue's estimates spread over the workers still running
        est=0
        while IFS= read -r nm; do [[ -n "$nm" ]] && { _eta_for_v "$nm"; est=$(( est + _QA_ETA )); }; done < "$QA_QUEUE"
        (( alive > 0 )) && est=$(( est / alive ))
        (( alive == 0 )) && break
        _write_status running $(( n_done + 1 > n_total ? n_total : n_done + 1 )) "$n_total" "$(_par_current)" $(( SECONDS - t0 )) "$est"
        sleep 3
    done
    trap - INT TERM
    # one run: logs, durations, passes
    for (( i = 1; i <= JOBS; i++ )); do
        wdir="$PAR_ROOT/w$i"
        for f in "$wdir"/run-*.log; do [[ -f "$f" ]] && { echo "──── worker $i ────"; sed 's/\x1b\[[0-9;]*m//g' "$f"; }; done >> "$LOG_FILE"
        [[ -f "$wdir/durations.tsv" ]] && cat "$wdir/durations.tsv" >> "$DURATIONS_FILE"
        [[ -f "$wdir/passed.txt" ]] && cat "$wdir/passed.txt" >> "$PASSED_CACHE"
        [[ -f "$wdir/never-settled.tsv" ]] && cat "$wdir/never-settled.tsv" >> "$RESULTS_DIR/never-settled.tsv"
        grep -h "TIMED OUT\|DIED part way\|RUN ABORTED" "$wdir"/run-*.log 2>/dev/null | sed "s/^/[w$i] /" >> "$PAR_ROOT/alerts.txt"
    done
    _par_merge "$RESULTS_TSV"
    n_done=$(wc -l < "$RESULTS_TSV")
    _par_checks
    local left; left=$(wc -l < "$QA_QUEUE")
    (( left == 0 )) && _par_retry
    local t_pass t_fail; t_pass=$(grep -c $'\tpass\t' "$RESULTS_TSV"); t_fail=$(grep -c $'\tfail\t' "$RESULTS_TSV")
    if (( left > 0 )); then
        QA_ABORT_REASON="workers ended with $left tests still queued"
        _write_status running "$n_done" "$n_total" "-" $(( SECONDS - t0 )) 0
        exit 1   # _qa_on_exit marks it aborted + ingests
    fi
    _write_status done "$n_total" "$n_total" "-" $(( SECONDS - t0 )) 0
    log ""
    log "═══════════════════════════════════════════════════"
    log " Results: ${GREEN}${t_pass} tests passed${RESET}  ${RED}${t_fail} failed${RESET}  (checks ✓ $PASS ✗ $FAIL)  in $(_fmt_secs $(( SECONDS - t0 ))) on $JOBS workers"
    grep $'\tfail\t' "$RESULTS_TSV" | cut -f1,4 | sed 's/^/   ✗ /' | while IFS= read -r l; do log "${RED}${l:0:200}${RESET}"; done
    local saved
    saved=$(cat "$PAR_ROOT"/w*/run-*.log 2>/dev/null | grep -oE 'frame sync saved [0-9]+s' | grep -oE '[0-9]+' | awk '{s += $1} END {print s + 0}')
    (( saved > 0 )) && log " Frame sync: ${saved}s of fixed waits not slept (all workers)"
    log " Log → $LOG_FILE"
    log "═══════════════════════════════════════════════════"
    _qa_stats_ingest
    exit $(( t_fail > 0 ))
}

# _par_retry - the tests that failed, once more, one at a time on one worker: N apps
# at once slow each other's frames, and timer-based behaviour (a double-click window,
# key repeat, a drag threshold) fails under that load. One that passes alone is a load
# flake - its row becomes a pass noted "flaky under load: <first failure>" and the run
# lists it apart; one that fails again stays failed. QA_RETRY=0: off; at most
# QA_RETRY_MAX (15) failures - more is not load.
_par_retry() {
    [[ "${QA_RETRY:-1}" == 0 ]] && return 0
    local -a failed=(); local nm
    while IFS=$'\t' read -r nm r _; do [[ "$r" == fail ]] && failed+=("$nm"); done < "$RESULTS_TSV"
    (( ${#failed[@]} == 0 || ${#failed[@]} > ${QA_RETRY_MAX:-15} )) && return 0
    local rdir="$PAR_ROOT/retry" i line
    rm -rf "$rdir"; mkdir -p "$rdir/tmp"
    printf '%s\n' "${failed[@]}" > "$QA_QUEUE"
    log ""
    log " Retry: ${#failed[@]} failed test(s) again, alone (a pass = flaky under load)"
    _write_status running "$n_total" "$n_total" "retry: ${failed[*]}" $(( SECONDS - t0 )) 0
    local -a env_=("QA_WORKER=r" "QA_QUEUE=$QA_QUEUE" "QA_RESULTS_DIR=$rdir" "QA_STATS=0" "TMPDIR=$rdir/tmp" "QA_JOBS=1"
                   "LP_NUM_THREADS=${QA_LP_THREADS:-2}")
    if declare -F adapter_par_worker >/dev/null; then
        while IFS= read -r line; do [[ "$line" == *=* ]] && env_+=("$line"); done < <(adapter_par_worker 1 "$rdir")
    fi
    env -u QA_IN_XVFB "${env_[@]}" "$QA_SELF" --adapter "$QA_ADAPTER_ARG" --driver "$QA_DRIVER_ARG" \
        --rerun-passed --offscreen ${DRAW_EXTRA_ARGS:+--developer} > "$rdir/worker.out" 2>&1 < /dev/null &
    PAR_PIDS="$!"
    wait "$!" 2>/dev/null
    for f in "$rdir"/run-*.log; do [[ -f "$f" ]] && { echo "──── retry (alone) ────"; sed 's/\x1b\[[0-9;]*m//g' "$f"; }; done >> "$LOG_FILE"
    cat "$rdir"/run-*.tsv > "$rdir/again.tsv" 2>/dev/null
    : > "$RESULTS_TSV.new"
    local again
    while IFS=$'\t' read -r nm r secs note; do
        again=""
        [[ "$r" == fail ]] && again=$(awk -F'\t' -v n="$nm" '$1 == n { r = $2 } END { print r }' "$rdir/again.tsv")
        if [[ "$again" == pass ]]; then
            printf '%s\tpass\t%s\t%s\n' "$nm" "$secs" "flaky under load (passed alone): $note" >> "$RESULTS_TSV.new"
            log "${YELLOW}   ~ $nm: failed with ${JOBS} workers, passed alone - ${note:0:120}${RESET}"
            echo "$nm" >> "$PASSED_CACHE"
            echo "$nm" >> "$PAR_ROOT/flaky-under-load.txt"
        else
            printf '%s\t%s\t%s\t%s\n' "$nm" "$r" "$secs" "$note" >> "$RESULTS_TSV.new"
        fi
    done < "$RESULTS_TSV"
    mv -f "$RESULTS_TSV.new" "$RESULTS_TSV"   # (no _par_merge after this: it would read the first results again)
    return 0
}

_qa_par_abort() {
    local p
    QA_ABORT_REASON="stopped (Ctrl+C / killed)"
    for p in $PAR_PIDS; do _kill_tree "$p" TERM; done
    sleep 1
    for p in $PAR_PIDS; do _kill_tree "$p" KILL; done
    exit 130
}
