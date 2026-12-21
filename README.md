# qa-harness

A **visual, human-collaborative GUI test harness** you can point at any desktop
app — regardless of language or toolkit. It drives real mouse/keyboard input,
captures the screen, and asserts on **regions of pixels**, so a test proves the
app *looks* right, not just that a function returned. It grew out of a QB64
pixel-editor's QA script and was split along a **driver + adapter seam** so the
same core runs against a Rust GUI, a C app, a web page — anything you can point
at and screenshot.

> Status: the core is ported out of the original `draw-qa.sh`, with drivers for
> Linux/X11, macOS and Windows (2026-10). See `ARCHITECTURE.md` for the seam map.

## Why it exists (the design goals)

- **Human sees what the harness sees.** Tests declare named **regions**
  (`region canvas 40 40 300 200`); `--calibrate` outlines every region on the
  live UI so a person can confirm placement *before* trusting a run, and a failed
  assertion auto-saves a `-where` frame with the region boxed in red.
- **Human-emulated input**: mouse move/click/drag, key chords, typing, scroll —
  through one driver so a test never hard-codes `xdotool`.
- **Runs anywhere on the spectrum**: one run, a subset (shell glob), or the whole
  suite; **offscreen by default** under Xvfb (a shared machine stays usable, and
  it's the CI path) or **onscreen** with a takeover warning + ETA + consent.
- **You always know where a run is**: per-test + session ETA in **clock time**, a
  queryable live-status file, and a machine-readable `PROGRESS` stream.
- **Results you can act on**: a rendered HTML report (header + test/result/secs/
  notes) and JUnit XML + non-zero exit for CI.

## The three layers (one narrow seam)

```
CORE     portable; knows nothing about the app or the OS
  runner · assert(region diff) · regions/mark · eta · status · report · consent
      │ needs 3 verbs from a DRIVER        │ needs a few facts from an ADAPTER
      ▼                                     ▼
DRIVER (per platform)                 ADAPTER (per app — tiny)
  input:  move/click/drag/key/type/scroll   launch/quit · window match
  capture: full-frame → PNG                  logical→screen geometry
  target:  find window · bounds · offscreen  blessed config · hooks(wait/alive)
  linux-x11 = xdotool + scrot + Xvfb               draw / rust-gui / web = adapters
  macos     = qa-io (C, CoreGraphics) + screencapture
  windows   = qa-io (C#, SendInput / GDI) in Git Bash
```

Tests speak **logical** coordinates; the adapter maps logical→screen. That single
seam is what lets one test file run against different apps. Full contract:
`ARCHITECTURE.md`.

## Layout

| Path | Role |
|------|------|
| `core/` | portable bash: runner, assertions, regions/marks, eta, status, report hook, CLI |
| `drivers/linux-x11/` | `xdotool` input, `scrot` capture, `xwininfo` bounds, Xvfb offscreen |
| `drivers/macos/` | `qa-io.c` (CoreGraphics input, window list, Retina px↔pt), `screencapture`, the `QA Runner.app` that holds the permissions, `qa-run` |
| `drivers/windows/` | `qa-io.cs` (SendInput scan codes, per-monitor DPI-aware pixels, GDI capture, EnumWindows), ImageMagick shims, `qa-run` |
| `report/qa-report.py` | project-agnostic HTML + JUnit report from a run's TSV (already portable) |
| `bin/qa-dash`, `dash/` | the live dashboard over every run's results (any adapter) |
| `bin/qa-stats` | the run history: a local SQLite ledger of every run, verdicts per OS, trends |
| `adapters/` | one tiny manifest per app; `adapters/draw/` is the reference adapter |
| `bin/qa` | entry point: load core + a driver + an adapter manifest, then run |
| `examples/` | sample tests that exercise the driver against a trivial app |

## Quickstart (once core is ported)

```bash
# run an app's suite offscreen, render a report + junit
bin/qa --adapter adapters/draw --offscreen
bin/qa --adapter adapters/draw tests/smoke.sh   # one test, onscreen (warns first)
bin/qa --adapter adapters/draw --status         # where is a running suite?
```

### Running suites in parallel

The core is concurrency-safe: `xvfb-run -a` auto-picks a free X display, and every
snapshot/FAIL frame is PID-scoped (`…_<PID>.png`), so files never collide. The
startup screenshot clean is also PID-scoped — it only removes frames whose run PID
is dead, so a newcomer can never wipe an in-flight run's frames.

For fully independent runs (separate results, logs, passed-cache, and per-app
sandbox in one move), give each its own results dir:

```bash
QA_RESULTS_DIR=/tmp/runA bin/qa --adapter adapters/draw     --offscreen &
QA_RESULTS_DIR=/tmp/runB bin/qa --adapter adapters/kaleidotron --offscreen &
```

One caveat is per-adapter, not core: an adapter that pins a fixed app-`HOME`/config
path must derive it from `QA_RESULTS_DIR` (as the kaleidotron adapter does) or two
runs of *that* app share one app sandbox.

### `--jobs N` - N tests at once on one machine

`bin/qa ... --jobs 6` (or `-j 6`) runs the suite on N workers, each a full runner
under its own Xvfb (offscreen only - a real desktop has one screen). The parent
queues the tests longest first (ledger medians), workers pop the queue, and the
results merge into one run (log, durations, passed cache, ledger). The adapter
keeps the workers apart with `adapter_par_worker I DIR` (DRAW: a copy of the
checkout + binary per worker). Each run takes its own *lane* (a lock in
`~/.cache/qa-harness/par/lanes`), so two parallel runs at once never share those
copies. Workers run at `nice 5` with `LP_NUM_THREADS=2` (Mesa's software GL).

When the run ends with 1-15 failed tests, those run once more, one at a time on
one worker (`retry/` in the run folder). N apps at once slow each other's frames
and timer-based behaviour (a double-click window, key repeat) fails under that
load: a test that passes alone becomes a pass noted `flaky under load (passed
alone): <first failure>`, listed with `~` and in `par/flaky-under-load.txt`; one
that fails again stays failed. `QA_RETRY=0` turns it off, `QA_RETRY_MAX` (15) caps it.

### Frame sync - waits that end when the app has settled

An app can write a frame record: a file it rewrites at the end of every frame
with four little-endian uint32 - frames run, frames that saw input, settled
frames in a row, flags. A settled frame saw no input, left nothing to redraw and
had no delay counting (a tooltip about to show). The adapter points
`QA_SYNC_FILE` at it (DRAW: `--option QA_SYNC=<file>`, DRAW's `CORE/QA-SYNC`).

- `qa_settle CAP` returns once the app has run 4+ frames since the call and the
  last 3 were settled, else after CAP seconds (a modal loop stops the frames; an
  app without the record; macOS bash 3.2 without `EPOCHREALTIME`).
- `wait_for SECS MSG` uses it unless MSG names something on the clock (tooltip,
  hover, delay, repeat, blink, play, anim, timer, compile, job, ... -
  `QA_SYNC_CLOCK_RE` in `core/input.sh`); `wait_real` always sleeps.
- `snap_region` waits with it (was a fixed 1 s) and, on X11, grabs only the
  region (`driver_capture_rect`, `scrot -a`) instead of the screen + two crops.
- The launch waits for 10+ frames with a settled streak instead of looking at
  pixels, and under Xvfb skips the window-manager waits.
- Off: `QA_SYNC=0` for a run, `# QA-SYNC: off` in a test's header.
- A picture that animates never settles: `QA_SNAP_NOW=1 snap_region ...` captures at once
  (burst checks of an animation - no settle wait, no aliasing with its loop).
- Presses are held apart: a click / drag / mouse_down on the spot of the last press
  (same button, 6 px) within `QA_DBLCLICK_GAP` (0.4 s) waits out the rest - synced
  waits end in ~75 ms, and a click then a drag from the same cell read as a
  double-click. `pause` is a clock word: a test pausing on purpose (a recording's
  timing) gets the real time.
- `qa_frames N CAP` - for the steps of a gesture (a drag's moves): returns once the
  app has run N more frames (it has taken the input sent before), CAP at most, without
  waiting for the app's reaction to settle.
- The app must count as not settled while something on the clock is about to change
  it - DRAW: a tooltip / help card about to show, a resize snap, a stand-in drop file
  not read yet (polled every 0.2 s: a wait settled first, the test moved the pointer
  and the drop landed there).

### Flight recorder - a film of every failed test

Each test is filmed (Linux / X11: `ffmpeg` x11grab of the test's display, 5 fps,
x264 ultrafast - a few % of a core); a test that passes throws its film away. A
failed test keeps `videos/<test>.mkv` in the results folder, its timeline
`videos/<test>.timeline.tsv` (every log line with its ms into the test) and
`videos/<test>-sheet.png`: ~24 frames cropped to the app's window, each labelled with
its time and the log line at that moment - the frame where a check failed shows the
FAIL. `bin/qa-video-sheet VIDEO TIMELINE OUT.png` remakes a sheet. `QA_VIDEO=0` turns
it off; `QA_VIDEO_FPS`, `QA_VIDEO_CRF` tune it. A driver films when it has
`driver_record_start OUT` / `driver_record_stop` (macOS / Windows: not yet).

### `# QA-OS:` - a test for some systems only

`# QA-OS: linux macos` runs a test only there; `# QA-OS: !windows` everywhere
but. The runner skips it elsewhere (SKIP with the reason), so a test that cannot
work on a platform (a screen too small, a missing input path) says so in the
test instead of a known-failures line.

An adapter can add its own rules: when it declares `adapter_skip_reason
TEST_FILE`, the runner calls it after the QA-OS check, and anything it prints
is the skip reason. The DRAW adapter uses it for `# QA-DISPLAY-SCALE: 2` - a
test whose expected sizes are DRAW's at that DISPLAY_SCALE. A Retina Mac run
pins DISPLAY_SCALE 1 (the window is sized in points), where a panel's 1x Scale
is its Auto and the floating panels come out twice as big, so such a test is
skipped there. `QA_PIN_DISPLAY_SCALE=1` runs DRAW at DISPLAY_SCALE 1 on Linux
(the viewport is the same, the window 1x) - that reproduces a Mac run's scales
without the Mac; add `QA_DS_RUN_ALL=1` to run the tagged tests anyway, to find the
tags that are no longer needed.

### `# QA-LAUNCH: self` - a test that starts the app itself

The runner starts a fresh app before every test. A test that starts its own (its
own arguments, files it makes first) says `# QA-LAUNCH: self` and the runner skips
that launch - it would only be quit again (a launch + quit each, ~200 of DRAW's
tests). An adapter can define `adapter_self_launch` to give such a test the start it
had before: DRAW writes its config when it quits, and tests had always started from
that written config (dock tests depend on it), so the DRAW adapter makes it once - a
plain start + quit - per binary, config and options, caches it in the results folder
and copies it in. And a test never relaunches the app at its end "for the next
test": the next test gets its own.

### The harness's own tests

`bash tests/unit.sh` - no app, no display: the input timing rules (the press gap,
clock words, `qa_frames` / `qa_settle` without a sync record) against stubbed
driver verbs and a recording `sleep`. Run it after touching `core/input.sh`.

### Profiling (`QA_PROFILE=1`, `bin/qa-profile`)

`QA_PROFILE=1 bin/qa ...` times every harness function and every `sleep` into
`$RESULTS_DIR/profile/<test>.tsv`; `bin/qa-profile DIR [--tests]` reports the
phases, the sleeps by caller and the helpers by their own time. `QA_TIMELINE_KEEP=1` keeps a passing
test's timeline (`videos/<test>.timeline.tsv`, ms per log line) - the gaps show
where its time goes.

## Watching runs (`bin/qa-dash`)

A live terminal dashboard for every run on the machine, any adapter: progress,
the current test against its usual time (flags a stall), finish time from all
past timings, the app's checkout and branch, and each failure with a verdict -
**NEW** (passed before), **flaky**, **failed before too**, **known** (listed in the
adapter's known-failures file) or **first run**. Keys: `1-9` follow a run's log,
`Shift+1-9` open its newest failure screenshot, `?` help.

```bash
bin/qa-dash                                  # live
bin/qa-dash --once                           # one snapshot
bin/qa-dash --app kaleidotron --plan anim    # what a set of tests would take, last results
bin/qa-dash --app kaleidotron --target "before release" 'a.*' chrome   # "needs to pass" panel
```

It needs no setup: each runner writes what it is into `status.json` (app,
checkout, tests, known failures, pid + host) and records its results folder in
`~/.cache/qa-harness/results-dirs`. Adapters can set `ADAPTER_APP_ROOT`,
`ADAPTER_KNOWN_FAILURES` and `ADAPTER_TARGET_FILE` (see the template). An app can
ship a one-line wrapper with its own title and paths, as DRAW's `DEV/qa-dash.sh`
does. Build-farm hosts appear as panels when your farm tooling writes
`~/.cache/qa-dash/farm/<host>.json` (format in `dash/qa-dash.py`). Needs Python 3.9+
with `rich`; [uv](https://docs.astral.sh/uv/) fetches it automatically.

## Run history (`bin/qa-stats`)

A local SQLite ledger of every run, so you can see how a suite is doing over time
and whether a failure is new. Each run records its machine, OS, app, branch and
commit in `run-<stamp>.json`. When the run ends, the runner adds it to
`~/.local/share/qa-harness/qa-stats.db` (or `$QA_STATS_DB`). Nothing to install:
plain Python 3, and `sqlite3` is in its standard library. `QA_STATS=0` turns the
recording off. Without Python a run just isn't recorded; it never fails because of it.

```bash
bin/qa-stats                     # the latest runs: tests, failing, NEW, checks, time, state
bin/qa-stats run 3228            # one run's failures, grouped by verdict
bin/qa-stats new                 # the NEW failures of each machine's latest run
bin/qa-stats test dock-small     # one test's history, a pass / fail strip per OS
bin/qa-stats flaky --os Linux    # tests by failure rate
bin/qa-stats trend               # failing tests per run, NEW in red
bin/qa-stats ingest              # read every results dir this machine knows (first use,
                                 # or runs from before the ledger)
bin/qa-stats ingest DIR --host mac --os macOS    # runs copied from another machine
```

A verdict compares a run with the last 6 runs of the same test **on the same OS**,
so a Windows failure is never called NEW just because it passes on Linux. A test
listed in the run's known-failures file is **known**. Runs from other machines
(a build farm) are added by copying their `run-*.tsv` + `run-*.json` here and
ingesting them with `--host` / `--os`, as DRAW's `DEV/farm-check.sh stats` does.
For anything the commands don't cover, query the database with `sqlite3`: there
are two tables, `runs` and `results` (one row per test per run).

## Platforms

`bin/qa` picks the driver from `uname` (override with `--driver`). The core and
the tests are the same everywhere; only `drivers/<os>/` differs, and nothing
outside it calls an OS tool (DRAW's `qa-no-os-tools-in-tests` guards that).
macOS and Windows have **no offscreen mode**: a run drives the real desktop, so
the machine is unusable for its duration.

**macOS** (`drivers/macos/setup.sh` once: Homebrew bash 5, GNU coreutils / sed /
grep / findutils / awk, ImageMagick; builds `qa-io` and `~/Applications/QA Runner.app`).
- Grant **QA Runner** Accessibility and Screen Recording once (System Settings >
  Privacy & Security). The grants follow the app's code signature: rebuilding the
  app invalidates them, so `setup.sh` only rebuilds it when its source changed.
- Run through `drivers/macos/qa-run CMD...` (from SSH too): the job runs inside
  QA Runner in the logged-in session, so it inherits the grants. `--wait` returns
  its exit code and log; `--check` tests the grants.
- Coordinates are physical pixels; `qa-io` converts to points (Retina scale 2).
- Two input faults, both handled by the driver:
  - an app launched by QA Runner reads as frontmost but gets **no mouse-moved
    events** until it has been switched away from and back, so every click lands
    where the pointer last was. `driver_window_ready` does a Cmd+Tab round trip
    after launch (the AX frontmost flag and `NSRunningApplication activate` do not
    help);
  - a drag whose press, moves and release come from **separate processes** is
    dropped, and input stops reaching the app. `qa-io serve` (started per launch,
    stopped when the job ends) posts all input; each `qa-io` call forwards to it.

**Windows** (`drivers/windows/setup.sh` builds `qa-io.exe` with the .NET
Framework `csc`; Git Bash runs the core; a portable ImageMagick 7 lives in
`C:\qa-runner\imagemagick`, with `convert` / `compare` / `identify` shims).
- SSH sessions have no desktop: `drivers/windows/qa-run CMD...` writes the job to
  `C:\qa-runner` and starts it through a Scheduled Task (`/IT`, the desktop user),
  which runs it hidden in the console session. Everything it needs lives in
  `C:\qa-runner` because the desktop user can't read the SSH user's profile.
- The QA monitor must run at **100% scaling**: QB64-PE opens a window at image size x
  the monitor scale (150% made DRAW 1.5x too big; the geometry check refuses to run).
  `qa-run --wait /c/qa-runner/bin/dpi.exe [PERCENT]` prints / sets each monitor's
  scale live (DisplayConfig, as Windows Settings does; it stays set).
- Coordinates are physical pixels (qa-io is per-monitor DPI-aware). Keys go out
  as scan codes: GLFW apps ignore virtual-key-only input.
- MSYS pids are not Windows pids: the driver converts them (`ps -W`).
- A box nobody asked for takes every click a test sends. Examples: Windows'
  "Application Error" (a process that could not start: 0xc0000142 after hours of
  launches), a crash reporter, a console left open by an app's failed shell
  command. One once failed ~40 tests in a row. Before each test, and after a
  failing one, the runner asks the driver for such windows (`qa-io dialogs`),
  screenshots them (`FOREIGN-*.png`), closes them (`qa-io close`) and ends the
  run if one stays. A failure found with one up says so in its result. Re-run
  `setup.sh` after `qa-io.cs` changes.

## Adding an app (write an adapter)

Copy `adapters/adapter.template.sh`, fill in six things: how to **launch/quit**,
how to **match the window** (title / pid / geometry — a stable window id is *not*
required), the **logical→screen** mapping, any **blessed config**, lifecycle
**hooks** (`is_alive`, optional `wait`/`park_window`), and where the **tests**
live. That's the whole integration surface.

## License

MIT - see [LICENSE](LICENSE). The test fixtures include DejaVu Sans
(`adapters/kaleidotron/fixtures-plugins/05-font.ttf`), under its own free licence
(embedded in the font).
