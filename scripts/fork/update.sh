#!/usr/bin/env zsh
# `just update`: bring the fork, the speech engine and the installed app to the latest versions.
# Until the new build is verified, any failure leaves local FORK_BRANCH, the engine and the app as they were.
set -uo pipefail

HERE="${0:A:h}"
source "$HERE/lib.sh"
source "$HERE/sync-lib.sh"

REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
FORK_REMOTE="${FORK_REMOTE:-origin}"
FORK_BRANCH="${FORK_BRANCH:?FORK_BRANCH not set (see just.env)}"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:?UPSTREAM_REMOTE not set (see just.env)}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:?UPSTREAM_BRANCH not set (see just.env)}"
UPSTREAM_REF="refs/remotes/$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
INSTALLED="$STATE_DIR/installed"

typeset -g engine_swapped="" verify_tree=""

on_exit() {
    local -i code=$?
    trap - EXIT
    trap '' INT TERM HUP
    [[ -z "$verify_tree" ]] || drop_verify_tree
    if [[ -n "$engine_swapped" ]]; then
        log_info "Restoring the previous speech engine."
        "$HERE/engine.sh" restore
    fi
    release_lock
    exit $code
}

contains() { git -C "$REPO" merge-base --is-ancestor "$1" "$2" 2>/dev/null; }

# Does RECORD describe a build made with the engine, Xcode and certificate in use now?
built_with_current_tools() {
    [[ "$(record_get "$1" engine)" == "$engine" && "$(record_get "$1" xcode)" == "$xcode" &&
        "$(record_get "$1" cert)" == "$cert" ]]
}

staged_is() {
    [[ -d "$STATE_DIR/staged/VoiceInk.app" && "$(record_get "$STATE_DIR/staged/record" commit)" == "$1" ]] &&
        built_with_current_tools "$STATE_DIR/staged/record"
}

drop_verify_tree() {
    git -C "$REPO" worktree remove --force "$verify_tree" >/dev/null 2>&1 || true
    rm -rf "${verify_tree:h}"
    git -C "$REPO" worktree prune
    verify_tree=""
}

# Verify COMMIT in a throwaway worktree, so build output never lands in this checkout.
verify_commit() {
    local dir
    dir="$(mktemp -d)"
    verify_tree="$dir/VoiceInk"
    git -C "$REPO" worktree add --quiet --detach "$verify_tree" "$1"
    JUST_JUSTFILE="$REPO/justfile" JUST_WORKING_DIRECTORY="$verify_tree" \
        just --justfile "$REPO/justfile" --working-directory "$verify_tree" verify ||
        die "Verification failed. Logs are in $STATE_DIR."
    drop_verify_tree
}

require_ready_checkout() {
    local branch
    branch="$(git -C "$REPO" branch --show-current)"
    [[ "$branch" == "$FORK_BRANCH" ]] ||
        die "This checkout is on '${branch:-a detached commit}'. Run: git switch $FORK_BRANCH"
    [[ -z "$(git -C "$REPO" status --porcelain)" ]] ||
        die "This checkout has uncommitted changes. Commit or stash them first."
}

fetch_upstream() {
    if ! git -C "$REPO" remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
        git -C "$REPO" remote add "$UPSTREAM_REMOTE" "${UPSTREAM_URL:?UPSTREAM_URL not set (see just.env)}"
    fi
    git -C "$REPO" remote set-url --push "$UPSTREAM_REMOTE" DISABLE
    log_info "Fetching $UPSTREAM_REMOTE/$UPSTREAM_BRANCH..."
    with_progress fetch "" git -C "$REPO" fetch --quiet --no-tags "$UPSTREAM_REMOTE" "+refs/heads/$UPSTREAM_BRANCH:$UPSTREAM_REF" ||
        die "Could not fetch upstream. Check the network connection."
}

update_once() {
    local engine xcode cert sha branch head old_version

    "$HERE/install.sh" recover
    "$HERE/engine.sh" restore

    require_ready_checkout
    fetch_upstream
    if ! xcrun metal --version >/dev/null 2>&1; then
        log_info "Downloading Apple's Metal Toolchain (about 900 MB)..."
        xcodebuild -downloadComponent MetalToolchain || log_warn "The Metal Toolchain download failed."
    fi
    "$HERE/doctor.sh"

    engine="$("$HERE/engine.sh" target)"
    xcode="$(xcode_build)"
    cert="$("$HERE/signing.sh" identity)"
    sha="$(git -C "$REPO" rev-parse "$UPSTREAM_REF")"
    old_version="$(record_get "$INSTALLED" version)"

    head="$(git -C "$REPO" rev-parse "$FORK_BRANCH^{commit}")"
    if [[ -d "$APP_PATH" && "$(record_get "$INSTALLED" commit)" == "$head" ]] &&
        contains "$sha" "$FORK_BRANCH" && built_with_current_tools "$INSTALLED"; then
        log_ok "Already up to date: VoiceInk $old_version, whisper.cpp $engine, Xcode $xcode."
        return 0
    fi

    # A sync that was paused earlier is finished first, for the upstream commit it was started with.
    local paused
    paused="$(sync_paused_commit "$REPO")"
    # Checked before the long steps. Git refuses the merge itself if this is ever missed.
    branch="sync/$FORK_BRANCH-${${paused:-$sha}[1,10]}"
    if ! contains "$sha" "$FORK_BRANCH" &&
        git -C "$REPO" rev-parse -q --verify "refs/heads/$branch" >/dev/null && ! contains "$FORK_BRANCH" "$branch"; then
        die "'$FORK_BRANCH' has changed since $branch was started. Run: just sync-abort orphans, then: just update"
    fi

    if [[ "$("$HERE/engine.sh" current)" != "$engine" ]]; then
        "$HERE/engine.sh" prepare "$engine"
        engine_swapped=1
        "$HERE/engine.sh" swap "$engine"
    fi

    branch=""
    if ! contains "$sha" "$FORK_BRANCH"; then
        "$HERE/sync-via-worktree.sh" || die "The update stopped. After fixing the problem above, run: just update"
        # The sync fetches again, so upstream may have moved on.
        sha="${paused:-$(git -C "$REPO" rev-parse "$UPSTREAM_REF")}"
        branch="sync/$FORK_BRANCH-${sha[1,10]}"
        contains "$FORK_BRANCH" "$branch" ||
            die "'$FORK_BRANCH' has commits that $branch lacks. Run: just sync-abort orphans, then: just update"
    fi
    head="$(git -C "$REPO" rev-parse "${branch:-$FORK_BRANCH}^{commit}")"
    if staged_is "$head"; then
        log_info "This build is already verified."
    else
        verify_commit "$head"
        staged_is "$head" || die "The staged app does not match what was verified. Run: just update"
    fi

    if [[ -n "$branch" ]]; then
        # Checked again because verifying takes minutes and the checkout may have changed meanwhile.
        require_ready_checkout
        git -C "$REPO" merge --quiet --ff-only "$branch"
        git -C "$REPO" branch --quiet -d "$branch"
    fi
    engine_swapped=""
    "$HERE/engine.sh" commit

    "$HERE/install.sh" install ||
        die "'$FORK_BRANCH' is updated, but the new app is not installed. After fixing the problem above, run: just update"

    say ""
    log_ok "Updated VoiceInk ${old_version:-(unknown version)} → $(record_get "$INSTALLED" version), whisper.cpp $engine, Xcode $xcode."
    if ! contains "$FORK_BRANCH" "refs/remotes/$FORK_REMOTE/$FORK_BRANCH"; then
        say "To back up '$FORK_BRANCH' to your fork: git push $FORK_REMOTE $FORK_BRANCH"
    fi
    say "If something is wrong with the new version: just rollback"
}

# Everything runs from this function, so zsh has read the whole script before the merge can change it.
main() {
    take_lock
    update_once
    until contains "$UPSTREAM_REF" "$FORK_BRANCH"; do
        log_info "Upstream has newer commits than the sync that was just finished. Updating again."
        update_once
    done
}

trap on_exit EXIT
trap 'exit 130' INT TERM HUP
main "$@"
exit
