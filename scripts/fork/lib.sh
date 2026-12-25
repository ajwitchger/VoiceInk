#!/usr/bin/env zsh
# Shared settings and helpers for the fork update scripts. Every path can be overridden for tests.
set -uo pipefail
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
