#!/usr/bin/env zsh
# Shared helpers for the `just sync` workflow.
# Sync never modifies FORK_BRANCH or the checkout's current branch. It builds a
# new sync/<FORK_BRANCH>-<upstream-sha> branch in a worktree under .sync-worktrees/.

# In a subshell, like `say` in lib.sh: a closed output must not stop a sync halfway.
sync_log() {
    (printf '%s\n' "$*") 2>/dev/null || true
}

sync_log_error() {
    sync_log "🚨 $*" >&2
}

# Directory of the primary checkout that holds these scripts (never a sync worktree).
sync_tools_root() {
    git -C "$1" rev-parse --show-toplevel
}

sync_worktree_root() {
    printf '%s/.sync-worktrees' "$1"
}

# sync/main-0e1f26bf -> <root>/.sync-worktrees/sync-main-0e1f26bf
sync_worktree_path_for_branch() {
    local tools_root="$1" branch="$2"
    printf '%s/%s' "$(sync_worktree_root "$tools_root")" "${branch//\//-}"
}

sync_is_merge_in_progress() {
    git -C "$1" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1
}

# The upstream commit that an unfinished sync was started for, from its worktree's name.
# Prints nothing if there is none.
sync_paused_commit() {
    local -a paused=( "$(sync_worktree_root "$1")"/*(N/) )
    (( ${#paused} )) || return 0
    if (( ${#paused} > 1 )); then
        sync_log_error "Several syncs are in progress: ${(j:, :)paused}. Discard them with: just sync-abort"
        return 1
    fi
    if ! git -C "$1" rev-parse -q --verify "${paused[1]##*-}^{commit}"; then
        sync_log_error "Unexpected folder: $paused[1]. Discard it with: just sync-abort"
        return 1
    fi
}
