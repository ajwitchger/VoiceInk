#!/usr/bin/env zsh
# Swap the installed app for the staged one, check that it starts, and undo the swap if not.
# Usage: install.sh install | rollback | recover   (`undo` is for this script's own use)
#
# $STATE_DIR/staged     the app to install, from verify.sh
# $STATE_DIR/pending    the old app, its record and its databases while a swap is under way
# $STATE_DIR/installing marker: a swap or an undo is under way, and `recover` must finish it
# $STATE_DIR/previous   what `rollback` returns to; replaced only by a swap that worked
# $STATE_DIR/set-aside  databases replaced by an undo, never deleted
# $STATE_DIR/snapshots  dated database copies, one per install; the newest SNAPSHOTS_KEPT remain
set -uo pipefail
source "${0:A:h}/lib.sh"

HEALTH_SECONDS="${HEALTH_SECONDS:-15}"
QUIT_TIMEOUT="${QUIT_TIMEOUT:-30}"
SNAPSHOTS_KEPT=10
STAGED="$STATE_DIR/staged"
SNAPSHOTS="$STATE_DIR/snapshots"
PENDING="$STATE_DIR/pending"
PREVIOUS="$STATE_DIR/previous"
INSTALLED="$STATE_DIR/installed"
# "app": swapping, and there is an old app to put back. "none": swapping, and there was no app.
# "undo-app", "undo-none": putting things back. "rollback": the same, starting from PREVIOUS.
MARKER="$STATE_DIR/installing"
PROCESS="VoiceInk"
LOG_UNREADABLE="the system log could not be read to check its database"
PERMISSION_HINT="If macOS refused, allow your terminal in System Settings > Privacy & Security > App Management, then try again."

SELF="${0:A}"
MODE="${1:-}"
typeset -g swapping="" quit_by_us="" undone=""

is_running() { pgrep -x "$PROCESS" >/dev/null; }

quit_app() {
    is_running || return 0
    log_info "Quitting VoiceInk..."
    quit_by_us=1
    # Do not wait for a reply: the app may be showing a dialog. The loop below decides.
    osascript -e "ignoring application responses" -e "tell application id \"$BUNDLE_ID\" to quit" \
        -e "end ignoring" >/dev/null || true
    local -i waited=0
    while is_running; do
        (( waited < QUIT_TIMEOUT )) ||
            die "VoiceInk did not quit within $QUIT_TIMEOUT seconds. Close any message it shows, quit it, then run this again."
        sleep 1
        waited+=1
    done
}

reopen_app() {
    [[ -d "$APP_PATH" ]] || return 0
    is_running || open "$APP_PATH" || log_warn "Could not reopen VoiceInk. Open it yourself."
}

# Models and recordings are left alone: they are large, and a swap does not change them.
database_files() { print -rl -- "$APP_DATA_DIR"/{default,dictionary,stats}.store*(N.); }

copy_databases() {
    local -a files=( ${(f)"$(database_files)"} )
    mkdir -p "$1" || return 1
    (( ! ${#files} )) || cp -p "${files[@]}" "$1/"
}

# A copy that no undo or rollback reads or deletes, so a bug in those cannot lose the history.
take_snapshot() {
    local dir="$SNAPSHOTS/$(date +%Y%m%d-%H%M%S)" partial="$SNAPSHOTS/.partial" file
    local -a files=( ${(f)"$(database_files)"} ) old
    (( ${#files} )) || return 0
    [[ ! -e "$dir" ]] || dir+="-$$"
    # Named as a snapshot only once checked, so a failed copy never counts toward the ones kept.
    rm -rf "$partial"
    copy_databases "$partial" || {
        rm -rf "$partial"
        die "Could not take a snapshot of the databases. Nothing was changed."
    }
    for file in "${files[@]}"; do
        cmp -s "$file" "$partial/${file:t}" || {
            rm -rf "$partial"
            die "The database snapshot does not match the original. Nothing was changed."
        }
    done
    mv "$partial" "$dir"
    # Newest first by name. Anything not named like a snapshot is left alone.
    old=( "$SNAPSHOTS"/<20000000-99999999>-<->*(N/On) )
    (( ${#old} <= SNAPSHOTS_KEPT )) || rm -rf "${old[@]:$SNAPSHOTS_KEPT}"
    log_info "Database snapshot: $dir"
}

# Stop an undo that has not changed anything. The owner can simply repeat a rollback, so call it off
# rather than leave it for the next update to finish.
stop_undo() {
    if [[ "$kind" == rollback && -d "$src/VoiceInk.app" ]]; then
        rm -rf "$restore"
        if [[ "$src" == "$PREVIOUS" ]] || mv "$src" "$PREVIOUS"; then rm -f "$MARKER"; fi
        log_warn "The rollback was called off. Nothing was changed."
    fi
    die "$1"
}

# undo_swap [rollback]: put back everything in PENDING, or in PREVIOUS for a rollback. Safe to repeat if
# it is interrupted or fails: nothing is deleted until every copy has succeeded, and the marker and
# PENDING stay until the end.
undo_swap() {
    local kind aside src="$PENDING" restore="$APP_DATA_DIR/.fork-restore"
    local -a files
    kind="${1:-$(<"$MARKER")}"
    [[ "$kind" != rollback || -d "$PENDING" ]] || src="$PREVIOUS"
    quit_app
    [[ -d "$src/data" ]] || stop_undo "The saved databases are missing from $src."

    # A database from a newer app may hold new dictations, so keep it rather than delete it.
    files=( ${(f)"$(database_files)"} )
    if (( ${#files} )); then
        aside="$STATE_DIR/set-aside/$(date +%Y%m%d-%H%M%S)-$$"
        copy_databases "$aside" || stop_undo "Could not keep a copy of the current databases."
        log_info "The replaced databases are in $aside"
    fi
    rm -rf "$restore"
    mkdir -p "$restore" || stop_undo "Could not write to $APP_DATA_DIR."
    files=( "$src"/data/*(N.) )
    if (( ${#files} )); then
        cp -p "${files[@]}" "$restore/" || stop_undo "Could not copy the saved databases."
    fi

    [[ "$kind" == (undo-*|rollback) ]] || kind="undo-$kind"
    print -r -- "$kind" >| "$MARKER" || die "Could not write to $STATE_DIR."
    if [[ "$src" == "$PREVIOUS" ]]; then
        mv "$PREVIOUS" "$PENDING" || stop_undo "Could not prepare the previous version."
        src="$PENDING"
    fi
    if [[ "$kind" == *none || -d "$PENDING/VoiceInk.app" ]]; then
        # Renamed before it is deleted: macOS refuses a rename outright, but can stop a delete halfway.
        rm -rf "$APP_PATH.new"
        [[ ! -d "$APP_PATH" ]] || mv "$APP_PATH" "$APP_PATH.new" ||
            stop_undo "Could not move the new app away. $PERMISSION_HINT"
        [[ "$kind" == *none ]] || mv "$PENDING/VoiceInk.app" "$APP_PATH" ||
            die "Could not put the old app back. It is in $PENDING. $PERMISSION_HINT"
        rm -rf "$APP_PATH.new" || log_warn "Could not delete $APP_PATH.new. Delete it yourself."
    fi

    files=( ${(f)"$(database_files)"} )
    if (( ${#files} )); then
        rm -f "${files[@]}" || die "Could not replace the databases. The saved ones are in $PENDING/data."
    fi
    files=( "$restore"/*(N.) )
    if (( ${#files} )); then
        mv "${files[@]}" "$APP_DATA_DIR/" || die "Could not replace the databases. The saved ones are in $PENDING/data."
    fi
    rm -rf "$restore"

    if [[ -f "$PENDING/record" ]]; then
        cp "$PENDING/record" "$INSTALLED" || die "Could not write to $STATE_DIR."
    else
        rm -f "$INSTALLED"
    fi
    rm -f "$MARKER" || die "Could not write to $STATE_DIR."
    rm -rf "$PENDING"
    undone=1
}

# Prints why the new app is unhealthy; prints nothing if it is fine.
health_problem() {
    local since="$1" entries
    sleep "$HEALTH_SECONDS"
    is_running || { print "it exited"; return 0; }
    # The app hides a failed database behind an empty in-memory one, so running is not proof of health.
    entries="$(command log show --start "$since" --info --predicate "process == \"$PROCESS\"" 2>&1)" ||
        { print -r -- "$LOG_UNREADABLE"; return 0; }
    [[ "$entries" != *"$DATABASE_FAILURE_TEXT"* ]] || print "it could not open its database"
}

# Open the new app and watch it. Sets `problem` if it is not healthy.
check_new_app() {
    local since
    since="$(date '+%Y-%m-%d %H:%M:%S')"
    log_info "Opening the new version and watching it for $HEALTH_SECONDS seconds..."
    if open "$APP_PATH"; then problem="$(with_progress install-check "" health_problem "$since")"; else problem="macOS could not open it"; fi
}

# The new app has been judged. Saved so that, if the undo cannot finish now, `recover` does not open
# the broken app again: its warning dialog can keep it from quitting.
reject_new_app() { print -r -- "undo-$kind" >| "$MARKER"; }

# Make the swap final. Until the marker is gone, `recover` can repeat these steps.
finish_swap() {
    cp "$PENDING/new-record" "$INSTALLED"
    rm -rf "$PREVIOUS"
    mv "$PENDING" "$PREVIOUS"
    swapping=""
    rm -f "$MARKER"
    log_ok "Installed VoiceInk $(record_get "$INSTALLED" version)."
}

recover() {
    [[ -e "$MARKER" ]] || return 0
    local kind problem=""
    kind="$(<"$MARKER")"
    if [[ "$kind" == (app|none) && -d "$APP_PATH" ]]; then
        if [[ ! -d "$PENDING" || ( "$kind" == app && ! -d "$PENDING/VoiceInk.app" ) ]]; then
            # Stopped before the old app was moved, or after the swap was final. The databases are current.
            log_warn "The last install was interrupted. The installed app is intact."
            rm -f "$MARKER"
            rm -rf "$PENDING"
            reopen_app
            return 0
        fi
        # The new app may have been in use since, so do not take its databases away if it works.
        log_warn "The last install was interrupted before the new version was checked. Checking it now."
        quit_app
        check_new_app
        if [[ "$problem" == "$LOG_UNREADABLE" ]]; then
            log_warn "Keeping the new version, but $problem. If your history is missing, run: just rollback"
            problem=""
        fi
        if [[ -z "$problem" ]]; then
            finish_swap
            return 0
        fi
        log_warn "The new version failed its health check: $problem."
        reject_new_app
    fi
    log_warn "Restoring the previous app and databases."
    undo_swap
    reopen_app
}

# zsh does not stop on errors inside a trap, so the undo runs as a separate process.
on_exit() {
    local -i code=$?
    trap - EXIT
    trap '' INT TERM HUP
    rm -rf "$APP_PATH.new"
    if [[ -n "$swapping" && -e "$MARKER" ]]; then
        log_warn "Restoring the previous app and databases."
        # Through a file, so a closed terminal cannot stop it halfway.
        "$SELF" undo >| "$STATE_DIR/undo.log" 2>&1 ||
            log_warn "The undo did not finish. The old app and databases are safe in $PENDING. Fix the problem, then run: just update"
        cat "$STATE_DIR/undo.log" >&2
    elif [[ -n "$quit_by_us" && ! -e "$MARKER" ]]; then
        reopen_app
    fi
    release_lock
    exit $code
}

install() {
    [[ -d "$STAGED/VoiceInk.app" && -f "$STAGED/record" ]] || die "Nothing is staged. Run: just verify"
    recover

    # Copied while the old app still runs, so the swap itself is only two renames.
    rm -rf "$APP_PATH.new"
    ditto "$STAGED/VoiceInk.app" "$APP_PATH.new" || die "Could not write to ${APP_PATH:h}. $PERMISSION_HINT"
    quit_app
    take_snapshot

    local kind=none problem=""
    [[ ! -d "$APP_PATH" ]] || kind=app
    rm -rf "$PENDING"
    copy_databases "$PENDING/data" || die "Could not back up the databases. Nothing was changed."
    [[ ! -f "$INSTALLED" ]] || cp "$INSTALLED" "$PENDING/record"
    cp "$STAGED/record" "$PENDING/new-record"
    swapping=1
    print -r -- "$kind" >| "$MARKER"

    if [[ "$kind" == app ]]; then
        mv "$APP_PATH" "$PENDING/VoiceInk.app" || die "Could not move the old app. $PERMISSION_HINT"
    fi
    mv "$APP_PATH.new" "$APP_PATH" || die "Could not move the new app into place. $PERMISSION_HINT"

    check_new_app
    if [[ -n "$problem" ]]; then
        reject_new_app
        die "The new version failed its health check: $problem."
    fi
    finish_swap
}

rollback() {
    recover
    if [[ -z "$undone" ]]; then
        [[ -d "$PREVIOUS/VoiceInk.app" ]] || die "No previous version is saved."
        quit_app
        rm -rf "$PENDING"
        undo_swap rollback
        reopen_app
    fi
    log_ok "Restored the previous version. 'just update' will install the newer one again."
}

# Set here, not in install(): zsh ties an EXIT trap set in a function to that function.
case "$MODE" in
    install|rollback|recover)
        # Taken before the trap is set: a refused run must not clean up after the one that is running.
        take_lock
        trap 'exit 130' INT TERM HUP
        trap on_exit EXIT
        "$MODE"
        ;;
    undo)
        trap '' INT TERM HUP
        undo_swap
        reopen_app
        ;;
    *) die "Usage: install.sh install | rollback | recover" ;;
esac
