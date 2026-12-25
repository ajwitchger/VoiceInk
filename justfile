#!/usr/bin/env just --justfile

# Runners for building VoiceInk from source and keeping this fork current. See docs/fork-updates.md.
# `just sync` runs SYNC_VERIFY inside a sync worktree. Nested `just` calls there inherit JUST_JUSTFILE /
# JUST_WORKING_DIRECTORY from the sync script, so tooling always comes from this checkout.

set shell := ["zsh", "-uc"]
set dotenv-filename := "just.env"
set dotenv-load
set script-interpreter := ["zsh", "-euo", "pipefail"]

# Tree being built: the checkout containing the current folder (a sync worktree during `just sync`).
repo_root := `git rev-parse --show-toplevel`
# Where these scripts live. Always the checkout that holds this justfile.
fork_scripts := justfile_directory() / "scripts/fork"

[private]
@default:
    just --justfile {{ quote(justfile()) }} --list --unsorted

# Update everything: merge upstream, refresh the speech engine, verify, install. Safe to re-run
update:
    @{{ quote(fork_scripts / "update.sh") }}

# One-time: create and trust the local signing certificate
setup-signing:
    @{{ quote(fork_scripts / "signing.sh") }} setup

# Check that this Mac can build current upstream. Changes nothing
doctor:
    @{{ quote(fork_scripts / "doctor.sh") }}

# Show installed, local and upstream versions, plus the speech engine and Xcode
status:
    @{{ quote(fork_scripts / "status.sh") }}

# Merge upstream into a new verified sync/* branch; main is untouched. Re-run to resume
sync:
    @{{ quote(fork_scripts / "sync-via-worktree.sh") }}

# Discard an in-progress sync. `orphans` also deletes sync/* branches with no worktree
sync-abort scope="":
    @{{ quote(fork_scripts / "sync-abort.sh") }} {{ scope }}

# Test, build and sign the current checkout, then stage the app. Installs nothing
verify:
    @{{ quote(fork_scripts / "verify.sh") }} {{ quote(repo_root) }}

# Return to the version and databases from before the last install
rollback:
    @{{ quote(fork_scripts / "install.sh") }} rollback

# Test the runner scripts against throwaway repos and fake apps
[script]
test-tools:
    zsh {{ quote(fork_scripts / "test-sync.sh") }} & sync_pid=$!
    zsh {{ quote(fork_scripts / "test-update.sh") }} & update_pid=$!
    rc=0
    wait $sync_pid || rc=1
    wait $update_pid || rc=1
    exit $rc
