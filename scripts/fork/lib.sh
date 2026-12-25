#!/usr/bin/env zsh
# Shared settings and helpers for the fork update scripts. Every path can be overridden for tests.
set -uo pipefail
zmodload zsh/datetime zsh/zselect
zmodload -F zsh/stat b:zstat
# Not set -e: zsh 5.9 would skip EXIT traps inside functions.
trap 'exit $?' ZERR
# If the reader of our output goes away (`just update | head`), finish, or stop and undo, without output.
trap '' PIPE

SIGNING_NAME="${SIGNING_NAME:-VoiceInk Local Signing}"
BUNDLE_ID="com.prakashjoshipax.VoiceInk"
APP_PATH="${APP_PATH:-/Applications/VoiceInk.app}"
APP_DATA_DIR="${APP_DATA_DIR:-$HOME/Library/Application Support/$BUNDLE_ID}"
# Logged by the app when it falls back to an empty in-memory database. verify.sh checks that it still is.
DATABASE_FAILURE_TEXT="Failed to create persistent ModelContainer"
# Fixed by the Xcode project, which looks for the speech engine here.
DEPS_DIR="${DEPS_DIR:-$HOME/VoiceInk-Dependencies}"
FW="$DEPS_DIR/whisper.cpp/build-apple/whisper.xcframework"
# Not inside DEPS_DIR: upstream's `make clean` deletes that folder.
STATE_DIR="${STATE_DIR:-$HOME/Library/Application Support/VoiceInk-fork}"

# In a subshell: zsh keeps text it could not write, fails again on it later, and would stop the script.
say() { (print -r -- "$*") 2>/dev/null || true; }
log_info() { say "🔍 $*"; }
log_ok() { say "✅ $*"; }
log_warn() { say "⚠️  $*" >&2; }
die() { say "🚨 $*" >&2; exit 1; }

# record_get FILE KEY: value from a staged or installed record; prints nothing if it is missing.
record_get() {
    [[ -f "$1" ]] || return 0
    sed -n "s/^$2=//p" "$1"
}

xcode_build() { xcodebuild -version 2>/dev/null | awk '/^Build version/ { print $3 }'; }

# ---- Progress display ----

# Steps that finish sooner than this many seconds show no progress.
PROGRESS_DELAY="${PROGRESS_DELAY:-2}"

# 75 -> 1m15s
short_time() {
    if (( $1 < 60 )); then print -rn -- "$1s"; else print -rn -- "$(( $1 / 60 ))m$(( $1 % 60 ))s"; fi
}

# progress_line ELAPSED EXPECTED QUIET COLUMNS: EXPECTED is 0 if unknown; QUIET is the time since the last output.
progress_line() {
    local -i elapsed=$1 expected=$2 quiet=$3 columns=$4 percent filled
    local text none=""
    if (( expected )); then
        percent=$(( elapsed * 100 / expected ))
        # Only an estimate, so never claim to be finished.
        (( percent < 100 )) || percent=99
        filled=$(( percent / 5 ))
        text="  [${(l:filled::█:)none}${(l:20 - filled::░:)none}]  $percent%  $(short_time $elapsed)"
        if (( elapsed > expected )); then
            text+=", past last time's $(short_time $expected)"
        else
            text+=" of about $(short_time $expected)"
        fi
    else
        text="  $(short_time $elapsed) so far (first run, no estimate)"
    fi
    (( quiet < 10 )) || text+=", quiet for $(short_time $quiet)"
    # A wrapped line could not be erased.
    print -rn -- "${text[1,columns - 1]}"
}

# Redraw one line every second until stopped. LOG may be empty.
draw_progress() {
    local -i started=$EPOCHSECONDS elapsed quiet columns expected="$1" changed
    local log="$2" size
    trap - ZERR
    trap '(print -n "\r\e[K") 2>/dev/null; exit 0' INT TERM HUP
    # Ends on its own if the script itself was killed.
    while kill -0 $$ 2>/dev/null; do
        elapsed=$(( EPOCHSECONDS - started ))
        if (( elapsed >= PROGRESS_DELAY )); then
            quiet=0
            if [[ -n "$log" ]]; then
                changed="$(zstat +mtime "$log" 2>/dev/null)"
                quiet=$(( EPOCHSECONDS - changed ))
                (( quiet <= elapsed )) || quiet=$elapsed
            fi
            size="$(stty size <&2 2>/dev/null)"
            columns="${size#* }"
            (( columns )) || columns=80
            (print -n "\r\e[K$(progress_line $elapsed $expected $quiet $columns)") 2>/dev/null
        fi
        zselect -t 100
    done
}

# with_progress NAME LOG COMMAND...: run COMMAND, showing progress if stderr is a terminal. The estimate is how long
# NAME took last time. With a LOG, all output goes there; if LOG is empty, output is left alone.
with_progress() {
    local name="$1" log="$2" times="$STATE_DIR/durations" expected="" drawer=""
    local -i code=0 started=$EPOCHSECONDS
    shift 2
    [[ ! -f "$times/$name" ]] || expected="$(<"$times/$name")"
    [[ "$expected" == <-> ]] || expected=0
    # The command stays in the foreground, so Ctrl-C still reaches it.
    if [[ -t 2 ]]; then
        draw_progress "$expected" "$log" >&2 &
        drawer=$!
    fi
    if [[ -n "$log" ]]; then
        "$@" >| "$log" 2>&1 </dev/null || code=$?
    else
        "$@" || code=$?
    fi
    if [[ -n "$drawer" ]]; then
        kill "$drawer" 2>/dev/null || true
        wait "$drawer" 2>/dev/null || true
    fi
    if (( code == 0 )); then
        { mkdir -p "$times" && print -r -- $(( EPOCHSECONDS - started )) >| "$times/$name" } 2>/dev/null || true
    fi
    return $code
}

# One update, install, rollback or verify at a time. Callers release it in their EXIT trap.
LOCK="$STATE_DIR/lock"
typeset -g have_lock=""

take_lock() {
    # Set by the script that holds the lock and is running this one.
    [[ -z "${FORK_LOCK_HELD:-}" ]] || return 0
    local pid owner
    mkdir -p "$STATE_DIR"
    if ! mkdir "$LOCK" 2>/dev/null; then
        pid="$(cat "$LOCK/pid" 2>/dev/null || true)"
        # After a crash or restart, the old process ID may belong to some other program.
        owner="$([[ -z "$pid" ]] || ps -p "$pid" -o command= 2>/dev/null || true)"
        [[ "$owner" != */(update|install|verify).sh* ]] ||
            die "An update, rollback or verify is already running (process $pid). If that is wrong, delete $LOCK"
        rm -rf "$LOCK"
        mkdir "$LOCK" 2>/dev/null || die "An update, rollback or verify is already running."
    fi
    have_lock=1
    export FORK_LOCK_HELD=1
    print -r -- $$ >| "$LOCK/pid"
}

release_lock() { [[ -z "$have_lock" ]] || rm -rf "$LOCK"; }
