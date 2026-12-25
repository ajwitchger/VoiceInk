#!/usr/bin/env zsh
# `just sync`: build a verified sync/<FORK_BRANCH>-<upstream-sha> branch.
# The upstream branch is merged inside a dedicated worktree, and the result is verified there.
# FORK_BRANCH and the current checkout are never modified.
# Re-run after resolving conflicts (or after a failed verify) to resume.
set -euo pipefail

script_dir="$(cd "$(dirname "${(%):-%x}")" && pwd)"
# shellcheck disable=SC1091
source "$script_dir/sync-lib.sh"

tools_root="$(sync_tools_root "$script_dir")"
FORK_REMOTE="${FORK_REMOTE:-origin}"
FORK_BRANCH="${FORK_BRANCH:?FORK_BRANCH not set (see just.env)}"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:?UPSTREAM_REMOTE not set (see just.env)}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:?UPSTREAM_BRANCH not set (see just.env)}"
UPSTREAM_URL="${UPSTREAM_URL:-}"
# Gate run in the sync worktree (a recipe name from the justfile; may include args).
SYNC_VERIFY="${SYNC_VERIFY:-verify}"

# ---- Upstream: fetch-only remote, removed again on exit if this run added it ----

added_upstream=0
cleanup() {
    if (( added_upstream )); then
        git -C "$tools_root" remote remove "$UPSTREAM_REMOTE" >/dev/null 2>&1 || true
        sync_log "Removed temporary fetch-only remote '$UPSTREAM_REMOTE'."
    fi
}
trap cleanup EXIT

if git -C "$tools_root" remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
    if [[ "$(git -C "$tools_root" remote get-url --push "$UPSTREAM_REMOTE")" != "DISABLE" ]]; then
        sync_log_error "Remote '$UPSTREAM_REMOTE' is pushable. Run: git remote set-url --push $UPSTREAM_REMOTE DISABLE"
        exit 1
    fi
else
    if [[ -z "$UPSTREAM_URL" ]]; then
        sync_log_error "Remote '$UPSTREAM_REMOTE' is not configured and UPSTREAM_URL is empty (set it in just.env)."
        exit 1
    fi
    git -C "$tools_root" remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL"
    git -C "$tools_root" remote set-url --push "$UPSTREAM_REMOTE" DISABLE
    added_upstream=1
    sync_log "Added fetch-only remote '$UPSTREAM_REMOTE' ($UPSTREAM_URL)."
fi

sync_log "🔍 Fetching $UPSTREAM_REMOTE/$UPSTREAM_BRANCH..."
git -C "$tools_root" fetch --no-tags "$UPSTREAM_REMOTE" \
    "+refs/heads/${UPSTREAM_BRANCH}:refs/remotes/${UPSTREAM_REMOTE}/${UPSTREAM_BRANCH}"
upstream_sha="$(git -C "$tools_root" rev-parse "refs/remotes/$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")"

# ---- Fork branch must exist locally; it is the base of every sync ----

if ! git -C "$tools_root" show-ref --verify --quiet "refs/heads/$FORK_BRANCH"; then
    sync_log_error "Local branch '$FORK_BRANCH' not found."
    exit 1
fi

# One sync at a time. An unfinished one is finished for the upstream commit it was started with, so no
# conflict resolution is lost when upstream moves on.
latest_sha="$upstream_sha"
paused_sha="$(sync_paused_commit "$tools_root")"
upstream_sha="${paused_sha:-$latest_sha}"

sync_branch="sync/${FORK_BRANCH}-${upstream_sha[1,10]}"
worktree_path="$(sync_worktree_path_for_branch "$tools_root" "$sync_branch")"

ignore_worktree_dir() {
    # Kept in the local exclude file so upstream's .gitignore stays unmodified.
    local exclude
    exclude="$(git -C "$tools_root" rev-parse --path-format=absolute --git-path info/exclude)"
    mkdir -p "${exclude:h}"
    grep -qxF '/.sync-worktrees/' "$exclude" 2>/dev/null || printf '/.sync-worktrees/\n' >> "$exclude"
}

warn_kept_branches() {
    # Older sync/* branches without a worktree are kept for review; list them, never delete.
    local b
    local -a kept=()
    for b in ${(f)"$(git -C "$tools_root" for-each-ref --format='%(refname:short)' refs/heads/sync/)"}; do
        [[ -z "$b" || "$b" == "$sync_branch" ]] && continue
        [[ -d "$(sync_worktree_path_for_branch "$tools_root" "$b")" ]] && continue
        kept+=("$b")
    done
    if (( ${#kept} )); then
        sync_log ""
        sync_log "⚠️  Other sync branches kept for review: ${(j:, :)kept}"
        sync_log "   Delete them with: just sync-abort orphans"
    fi
}

print_publish_hints() {
    sync_log ""
    sync_log "Review:   git log --oneline $FORK_BRANCH..$sync_branch"
    sync_log "Adopt and publish (not run automatically):"
    sync_log "  git switch $FORK_BRANCH && git merge --ff-only $sync_branch"
    sync_log "  git push $FORK_REMOTE $FORK_BRANCH"
    if [[ "$upstream_sha" != "$latest_sha" ]]; then
        sync_log "Upstream has newer commits. Adopt this branch, then run: just sync"
    fi
    sync_log "Discard:  just sync-abort"
}

# Complete a paused merge once every conflict is staged. Leaves it paused if conflicts or conflict
# markers remain, or if git refuses to continue.
continue_resolved_merge() {
    local wt="$1"
    sync_is_merge_in_progress "$wt" || return 0
    [[ -z "$(git -C "$wt" diff --name-only --diff-filter=U)" ]] || return 0
    # Not `grep -q`: it stops reading at the first match, which makes git fail and hides that match.
    if [[ -n "$(git -C "$wt" diff --cached | grep -E '^\+(<{7}|>{7})( |$)' || true)" ]]; then
        sync_log_error "Staged changes still contain conflict markers (<<<<<<< / >>>>>>>). Fix them, git add, re-run."
        return 0
    fi
    sync_log "🔍 Conflicts resolved; completing the merge..."
    GIT_EDITOR=true git -C "$wt" -c rerere.enabled=true merge --continue >/dev/null ||
        sync_log_error "git merge --continue failed in $wt."
}

# Removing the worktree would delete these, and verifying them would vouch for a commit without them.
require_clean_worktree() {
    [[ -n "$(git -C "$worktree_path" status --porcelain)" ]] || return 0
    sync_log_error "$worktree_path has uncommitted changes$1:"
    git -C "$worktree_path" status --short >&2
    sync_log "Commit or remove them there, then re-run: just sync"
    exit 1
}

# ---- Create or resume the worktree ----

ignore_worktree_dir

if [[ -d "$worktree_path" ]]; then
    sync_log "🔍 Resuming $sync_branch at $worktree_path"
elif git -C "$tools_root" show-ref --verify --quiet "refs/heads/$sync_branch"; then
    verified_sha="$(git -C "$tools_root" config --get "branch.$sync_branch.syncverified" || true)"
    if [[ -n "$verified_sha" && "$verified_sha" == "$(git -C "$tools_root" rev-parse "refs/heads/$sync_branch")" ]]; then
        sync_log "✅ $sync_branch is already verified (${verified_sha[1,10]}). Nothing to do."
        print_publish_hints
        warn_kept_branches
        exit 0
    fi
    sync_log "🔍 Re-attaching worktree for existing $sync_branch"
    mkdir -p "$(sync_worktree_root "$tools_root")"
    git -C "$tools_root" worktree add "$worktree_path" "$sync_branch"
else
    if git -C "$tools_root" merge-base --is-ancestor "$upstream_sha" "refs/heads/$FORK_BRANCH"; then
        sync_log "✅ $FORK_BRANCH already contains $UPSTREAM_REMOTE/$UPSTREAM_BRANCH (${upstream_sha[1,10]}). Nothing to sync."
        exit 0
    fi

    base="$(git -C "$tools_root" merge-base "refs/heads/$FORK_BRANCH" "$upstream_sha")"
    n_up="$(git -C "$tools_root" rev-list --count "$base..$upstream_sha")"
    n_fork="$(git -C "$tools_root" rev-list --count "$base..refs/heads/$FORK_BRANCH")"
    sync_log "🔍 $UPSTREAM_REMOTE/$UPSTREAM_BRANCH is $n_up commit(s) ahead to merge; $n_fork fork commit(s) on $FORK_BRANCH are kept as-is."
    git -C "$tools_root" log --oneline --no-decorate -n 20 "$base..$upstream_sha" | sed 's/^/    /'
    (( n_up > 20 )) && sync_log "    ... and $(( n_up - 20 )) more"

    mkdir -p "$(sync_worktree_root "$tools_root")"
    sync_log "🔍 Creating $sync_branch from $FORK_BRANCH at $worktree_path"
    git -C "$tools_root" worktree add -b "$sync_branch" "$worktree_path" "$FORK_BRANCH"

    set +e
    sync_log "🔍 Merging $UPSTREAM_REMOTE/$UPSTREAM_BRANCH (${upstream_sha[1,10]}) into $sync_branch..."
    git -C "$worktree_path" -c rerere.enabled=true merge \
        -m "chore(sync): merge $UPSTREAM_REMOTE/$UPSTREAM_BRANCH (${upstream_sha[1,10]})" "$upstream_sha"
    merge_rc=$?
    set -e
    if (( merge_rc != 0 )) && ! sync_is_merge_in_progress "$worktree_path"; then
        sync_log_error "merge failed without a conflict state. Inspect: cd $worktree_path && git status"
        sync_log "Discard with: just sync-abort"
        exit 1
    fi
fi

continue_resolved_merge "$worktree_path"

if sync_is_merge_in_progress "$worktree_path"; then
    sync_log_error "merge paused with conflicts in $worktree_path."
    sync_log "Resolve them and stage the files in that worktree: git add -A"
    sync_log "Then re-run: just sync   (continues the merge and runs verify)"
    sync_log "Discard instead: just sync-abort"
    exit 1
fi

# A worktree that does not contain the upstream commit was not fully merged
# (e.g. `git merge --abort` ran, or the branch was re-attached after a removal). Never verify that.
if ! git -C "$worktree_path" merge-base --is-ancestor "$upstream_sha" HEAD; then
    sync_log_error "$sync_branch does not contain ${upstream_sha[1,10]} — the merge is incomplete."
    sync_log "Discard it with: just sync-abort, then re-run: just sync"
    exit 1
fi

# ---- Verify the merged tree with this checkout's justfile ----

require_clean_worktree ""
head_sha="$(git -C "$worktree_path" rev-parse HEAD)"
sync_log "🔍 Running just $SYNC_VERIFY in $worktree_path..."
set +e
JUST_JUSTFILE="$tools_root/justfile" JUST_WORKING_DIRECTORY="$worktree_path" \
    just --justfile "$tools_root/justfile" --working-directory "$worktree_path" ${=SYNC_VERIFY}
verify_rc=$?
set -e

if (( verify_rc != 0 )); then
    sync_log_error "just $SYNC_VERIFY failed in $worktree_path. $sync_branch is kept for inspection."
    sync_log "Fix in that worktree, commit, then re-run: just sync"
    sync_log "Discard instead: just sync-abort"
    exit 1
fi

# ---- Success: drop the worktree, keep the branch for review ----

require_clean_worktree " that appeared while verifying"
if [[ "$(git -C "$worktree_path" rev-parse HEAD)" != "$head_sha" ]]; then
    sync_log_error "$sync_branch changed while it was being verified. Re-run: just sync"
    exit 1
fi
git -C "$tools_root" worktree remove "$worktree_path"
# Record what was verified so a re-run for the same upstream commit is a no-op.
git -C "$tools_root" config "branch.$sync_branch.syncverified" "$head_sha"

sync_log ""
sync_log "✅ Verified sync branch: $sync_branch (${head_sha[1,10]})"
sync_log "$FORK_BRANCH, your current branch, and the upstream remote are unchanged."
print_publish_hints
warn_kept_branches
