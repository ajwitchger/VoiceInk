#!/usr/bin/env zsh
# Tests for the fork update scripts. Each scenario gets its own throwaway home, state, app and
# dependency folders, plus stubbed system tools, so the real app, keychain and data are never touched.
# Usage: test-update.sh [scenario ...]   (default: all; scenarios run in parallel)
set -uo pipefail
zmodload zsh/datetime

SRC="$(cd "$(dirname "${(%):-%x}")" && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/fork-test.XXXXXX")"
t0="$EPOCHREALTIME"

export GIT_AUTHOR_NAME="fork-test" GIT_AUTHOR_EMAIL="fork-test@example.invalid"
export GIT_COMMITTER_NAME="fork-test" GIT_COMMITTER_EMAIL="fork-test@example.invalid"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# ZDOTDIR would make child shells load the real startup files, which can put other tools ahead of the stubs.
unset WHISPER_REF JUST_JUSTFILE JUST_WORKING_DIRECTORY ZDOTDIR

typeset -g out="" rc=0 D=""
typeset -ga SCN_FAILS=()
SHA_A="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
SHA_B="BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

# ---- Assertions (record a one-line reason; never abort the harness) ----

fail() { SCN_FAILS+=("$*"); }
assert_rc() { [[ "$rc" == "$1" ]] || fail "rc=$rc, expected $1 (output: ${out[1,300]})"; }
assert_contains() { [[ "$out" == *"$1"* ]] || fail "output lacks: $1 (output: ${out[1,300]})"; }
assert_not_contains() { [[ "$out" != *"$1"* ]] || fail "output unexpectedly has: $1"; }
assert_eq() { [[ "$2" == "$3" ]] || fail "$1: got '$2', expected '$3'"; }
assert_file() { [[ -f "$1" && "$(<"$1")" == "$2" ]] || fail "$1 is not a file containing '$2'"; }
assert_exists() { [[ -e "$1" ]] || fail "missing: $1"; }
assert_absent() { [[ ! -e "$1" ]] || fail "should not exist: $1"; }
assert_called() { grep -qE -- "$1" "$D/calls.log" || fail "no call matching: $1"; }
assert_not_called() { ! grep -qE -- "$1" "$D/calls.log" || fail "unexpected call matching: $1"; }

# ---- Fixture ----

# stub NAME BODY: put an executable zsh script first on PATH. Every call is logged to calls.log.
stub() {
    print -r -- "#!/bin/zsh -f
print -r -- \"$1 \$*\" >> \"\$FX/calls.log\"
$2" >| "$D/bin/$1"
    chmod +x "$D/bin/$1"
}

new_env() {
    D="$T/$SCN"
    mkdir -p "$D"/{bin,home/Downloads,tmp,state,deps,apps}
    : >| "$D/calls.log"
    export FX="$D" HOME="$D/home" TMPDIR="$D/tmp" PATH="$D/bin:$PATH"
    export STATE_DIR="$D/state" APP_PATH="$D/apps/VoiceInk.app" DEPS_DIR="$D/deps"
    export APP_DATA_DIR="$D/home/data"
    mkdir -p "$APP_DATA_DIR"
}

# run SCRIPT [ARGS...]: runs a script from this folder; sets $out (stdout and stderr) and $rc.
run() {
    local script="$1"; shift
    out="$(zsh "$SRC/$script" "$@" 2>&1)"
    rc=$?
    print -r -- "$out" >> "$D/output.log"
}

# As `run`, but the script's output is a terminal.
run_tty() {
    local script="$1"; shift
    out="$(command script -q /dev/null zsh "$SRC/$script" "$@" </dev/null 2>&1)"
    rc=$?
    print -r -- "$out" >> "$D/output.log"
}

stub_identity() { stub security "print '  1) $SHA_A \"VoiceInk Local Signing\"'; print '     1 valid identities found'"; }

# ---- Signing ----

identity_found() {
    stub_identity
    run signing.sh identity
    assert_rc 0
    assert_eq "identity" "$out" "$SHA_A"
}

identity_missing() {
    stub security "print '     0 valid identities found'"
    run signing.sh identity
    assert_rc 1
    assert_contains "just setup-signing"
}

identity_duplicate() {
    stub security "print '  1) $SHA_A \"VoiceInk Local Signing\"'; print '  2) $SHA_B \"VoiceInk Local Signing\"'"
    run signing.sh identity
    assert_rc 1
    assert_contains "$SHA_A"
    assert_contains "$SHA_B"
}

setup_is_idempotent() {
    stub_identity
    run signing.sh setup
    assert_rc 0
    assert_not_called '^security import'
}

setup_cleans_up() {
    stub security '[[ "$1" == import ]] && exit 1; print "     0 valid identities found"'
    run signing.sh setup
    assert_rc 1
    assert_called '^security import'
    assert_eq "files left in TMPDIR" "$(find "$TMPDIR" -type f | wc -l | tr -d ' ')" 0
}

# As above, but at a command nobody checks for: the unencrypted key must not stay on disk.
setup_failure_removes_key() {
    stub security '[[ "$1" == find-certificate ]] && exit 1; print "     0 valid identities found"'
    run signing.sh setup
    assert_rc 1
    assert_called '^security find-certificate'
    assert_eq "files left in TMPDIR" "$(find "$TMPDIR" -type f | wc -l | tr -d ' ')" 0
}

# ---- Progress display ----

progress_wording() {
    line() { (source "$SRC/lib.sh"; progress_line "$@"); }
    assert_eq "part way" "$(line 72 175 3 80)" "  [████████░░░░░░░░░░░░]  41%  1m12s of about 2m55s"
    assert_eq "quiet" "$(line 72 175 45 80)" "  [████████░░░░░░░░░░░░]  41%  1m12s of about 2m55s, quiet for 45s"
    assert_eq "overdue" "$(line 200 175 0 80)" "  [███████████████████░]  99%  3m20s, past last time's 2m55s"
    assert_eq "first time" "$(line 9 0 0 80)" "  9s so far (first run, no estimate)"
    assert_eq "longest text at 80 columns" "$(line 1200 659 615 80)" \
        "  [███████████████████░]  99%  20m0s, past last time's 10m59s, quiet for 10m15s"
    assert_eq "narrow terminal" "$(line 72 175 0 20)" "  [████████░░░░░░░░"
}

progress_on_terminal() {
    verify_env
    export PROGRESS_DELAY=0
    mkdir "$STATE_DIR/durations"
    print 100 >| "$STATE_DIR/durations/verify-build"
    stub make 'sleep 1.5; cp -R "$FX/built.app" "$FX/home/Downloads/VoiceInk.app"'
    run_tty verify.sh "$TREE"
    assert_rc 0
    # Whole seconds: a late redraw can go from 0s straight to 2s.
    [[ "$out" == *[1-3]"s of about 1m40s"* ]] || fail "the time did not advance (output: ${out[1,300]})"
    # The bar is erased before the next message.
    assert_contains $'\r\e[K🔍 Checking the build'
    [[ "$(<"$STATE_DIR/durations/verify-build")" == [1-9] ]] || fail "the new duration was not saved"
}

progress_without_terminal() {
    verify_env
    export PROGRESS_DELAY=0
    stub make 'sleep 1.5; cp -R "$FX/built.app" "$FX/home/Downloads/VoiceInk.app"'
    run verify.sh "$TREE"
    assert_rc 0
    assert_not_contains "so far"
    assert_not_contains $'\r'
    assert_exists "$STATE_DIR/durations/verify-build"
}

# A failed step usually ends early, so its time must not become the next estimate.
progress_failed_step() {
    verify_env
    export PROGRESS_DELAY=0
    mkdir "$STATE_DIR/durations"
    print 100 >| "$STATE_DIR/durations/verify-build"
    stub make 'sleep 1.5; print "error: broken"; exit 2'
    run_tty verify.sh "$TREE"
    assert_rc 1
    assert_contains "error: broken"
    assert_contains "The build failed."
    assert_file "$STATE_DIR/durations/verify-build" 100
}

progress_health_check() {
    install_env
    export HEALTH_SECONDS=2 PROGRESS_DELAY=0
    run_tty install.sh install
    assert_rc 0
    [[ "$out" == *[1-3]"s so far"* ]] || fail "the time did not advance (output: ${out[1,300]})"
    assert_contains "Installed VoiceInk 2."
    # The check's own result must not pick up the progress text.
    assert_not_contains "health check"
}

# ---- Speech engine ----

engine_paths() {
    FW="$DEPS_DIR/whisper.cpp/build-apple/whisper.xcframework"
    REF_FILE="${FW:h}/.engine-ref"
}

# An installed engine whose content is "old" at v1.0.0.
old_engine() {
    engine_paths
    mkdir -p "$FW"
    print old >| "$FW/id"
    print v1.0.0 >| "$REF_FILE"
}

# A finished build of REF whose content is "new".
built_engine() {
    engine_paths
    mkdir -p "$DEPS_DIR/whisper.cpp-$1/build-apple/whisper.xcframework/macos-arm64_x86_64"
    print new >| "$DEPS_DIR/whisper.cpp-$1/build-apple/whisper.xcframework/id"
}

# git that lists TAGS and "clones" a repo whose build script is BUILD_BODY.
stub_engine_git() {
    print -r -- "$2" >| "$D/build-body"
    stub git "case \"\$*\" in
ls-remote*) for t in $1; do print \"0000\\trefs/tags/\$t\"; done ;;
*clone*) mkdir -p \"\${@[-1]}\"; { print '#!/bin/zsh -f'; cat \"\$FX/build-body\"; } >| \"\${@[-1]}/build-xcframework.sh\"; chmod +x \"\${@[-1]}/build-xcframework.sh\" ;;
esac"
}
GOOD_BUILD='mkdir -p build-apple/whisper.xcframework/macos-arm64_x86_64'

engine_target_picks_newest_stable() {
    stub_engine_git "v1.9.6 v1.10.0 v1.11.0-rc1" ""
    run engine.sh target
    assert_rc 0
    assert_eq "target" "$out" "v1.10.0"
}

engine_target_honors_pin() {
    stub_engine_git "v1.10.0" ""
    export WHISPER_REF=v1.9.5
    run engine.sh target
    assert_rc 0
    assert_eq "target" "$out" "v1.9.5"
    assert_not_called '^git'
}

engine_target_offline() {
    old_engine
    stub git 'print "could not resolve host" >&2; exit 128'
    run engine.sh target
    assert_rc 1
    assert_contains "Could not look up"
    assert_file "$FW/id" old
}

engine_build_failure_keeps_old() {
    old_engine
    stub_engine_git "v2.0.0" 'mkdir -p build-apple/whisper.xcframework; exit 1'
    run engine.sh prepare v2.0.0
    assert_rc 1
    assert_file "$FW/id" old
    assert_absent "$DEPS_DIR/whisper.cpp-v2.0.0"
    stub_engine_git "v2.0.0" "$GOOD_BUILD"
    run engine.sh prepare v2.0.0
    assert_rc 0
    assert_eq "clone count" "$(grep -c '^git .*clone ' "$D/calls.log")" 2
    assert_exists "$DEPS_DIR/whisper.cpp-v2.0.0/build-apple/whisper.xcframework/macos-arm64_x86_64"
    run engine.sh prepare v2.0.0
    assert_rc 0
    assert_eq "clone count after a finished build" "$(grep -c '^git .*clone ' "$D/calls.log")" 2
}

engine_swap_restore() {
    old_engine; built_engine v2.0.0
    run engine.sh swap v2.0.0
    assert_rc 0
    assert_file "$FW/id" new
    run engine.sh current
    assert_eq "current after swap" "$out" v2.0.0
    # A second swap before commit must not lose the original.
    run engine.sh swap v2.0.0
    run engine.sh restore
    assert_rc 0
    assert_file "$FW/id" old
    run engine.sh current
    assert_eq "current after restore" "$out" v1.0.0
    run engine.sh restore
    assert_rc 0
    assert_file "$FW/id" old
}

engine_first_install() {
    built_engine v2.0.0
    run engine.sh current
    assert_eq "current" "$out" unknown
    run engine.sh swap v2.0.0
    assert_rc 0
    assert_file "$FW/id" new
    run engine.sh restore
    assert_rc 0
    assert_absent "$FW"
}

engine_commit() {
    old_engine; built_engine v2.0.0; built_engine v1.5.0
    run engine.sh swap v2.0.0
    run engine.sh commit
    assert_rc 0
    assert_file "$FW/id" new
    assert_absent "$FW.previous"
    assert_absent "$REF_FILE.previous"
    assert_absent "$DEPS_DIR/whisper.cpp-v1.5.0"
    assert_exists "$DEPS_DIR/whisper.cpp-v2.0.0"
    run engine.sh restore
    assert_file "$FW/id" new
}

# ---- Verify ----

GOOD_REQUIREMENT="identifier \"com.prakashjoshipax.VoiceInk\" and certificate leaf = H\"${SHA_A:l}\""

# fake_app PATH [BUNDLE_ID] [VERSION]
fake_app() {
    mkdir -p "$1/Contents"
    plutil -create xml1 "$1/Contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "${2:-com.prakashjoshipax.VoiceInk}" "$1/Contents/Info.plist"
    plutil -insert CFBundleShortVersionString -string "${3:-9.9}" "$1/Contents/Info.plist"
}

# A source tree plus passing build tools. $D/requirement and $D/built.app decide what the build produces.
verify_env() {
    TREE="$D/tree"
    git init -q "$TREE"
    print 'build/' >| "$TREE/.gitignore"
    mkdir "$TREE/VoiceInk"
    print 'log("Failed to create persistent ModelContainer")' >| "$TREE/VoiceInk/App.swift"
    print 'let folder = "com.prakashjoshipax.VoiceInk.dev"' >| "$TREE/VoiceInk/Folders.swift"
    git -C "$TREE" add -A && git -C "$TREE" commit -qm base
    engine_paths; old_engine
    stub_identity
    fake_app "$D/built.app"
    print -r -- "$GOOD_REQUIREMENT" >| "$D/requirement"
    stub codesign 'case "$*" in *-r-*) print "designated => $(<$FX/requirement)";; esac'
    stub make 'mkdir -p "$2/.local-build"; print x >| "$2/.local-build/f"
rm -rf "$FX/home/Downloads/VoiceInk.app"
cp -R "$FX/built.app" "$FX/home/Downloads/VoiceInk.app"'
    stub xcodebuild 'case "$*" in
-version) print "Xcode 99.0\nBuild version 99A1" ;;
*-showBuildSettings*) print "    MARKETING_VERSION = 9.9" ;;
esac'
}

old_staged() {
    mkdir -p "$STATE_DIR/staged/VoiceInk.app"
    print old >| "$STATE_DIR/staged/record"
}

verify_stages_app() {
    verify_env
    run verify.sh "$TREE"
    assert_rc 0
    assert_exists "$STATE_DIR/staged/VoiceInk.app/Contents/Info.plist"
    assert_file "$STATE_DIR/staged/record" "commit=$(git -C "$TREE" rev-parse HEAD)
engine=v1.0.0
xcode=99A1
version=9.9
cert=$SHA_A"
    assert_called "^make .*LOCAL_CODESIGN_IDENTITY=$SHA_A"
    assert_absent "$HOME/Downloads/VoiceInk.app"
    assert_eq "tree status" "$(git -C "$TREE" status --porcelain)" ""
}

verify_tests_use_debug() {
    verify_env
    run verify.sh "$TREE"
    assert_called '^xcodebuild test .*-configuration Debug .*-only-testing:VoiceInkTests'
    assert_not_called '^xcodebuild test .*-configuration Release'
}

verify_test_failure() {
    verify_env; old_staged
    stub xcodebuild '[[ "$1" == test ]] && { print "a test failed"; exit 65; }; print "Build version 99A1"'
    run verify.sh "$TREE"
    assert_rc 1
    assert_contains "a test failed"
    assert_not_called '^make'
    assert_file "$STATE_DIR/staged/record" old
}

# The test app would show up as a second VoiceInk in System Settings and Shortcuts.
verify_removes_test_app() {
    verify_env
    local products="$TREE/build/fork-tests/Build/Products"
    stub xcodebuild 'case "$*" in
-version) print "Build version 99A1" ;;
test*) mkdir -p "$FX/tree/build/fork-tests/Build/Products/Debug/VoiceInk Dev.app"; [[ ! -e "$FX/tests_fail" ]] ;;
*-showBuildSettings*) print "    MARKETING_VERSION = 9.9" ;;
esac'
    stub make '[[ ! -e "$2/build/fork-tests/Build/Products" ]] || : >| "$FX/still_there"
cp -R "$FX/built.app" "$FX/home/Downloads/VoiceInk.app"'
    run verify.sh "$TREE"
    assert_rc 0
    assert_called '^xcodebuild test'
    assert_absent "$D/still_there"
    assert_absent "$products"
    : >| "$D/tests_fail"
    run verify.sh "$TREE"
    assert_rc 1
    assert_absent "$products"
}

verify_rejects_adhoc() {
    verify_env; old_staged
    print 'cdhash H"0123"' >| "$D/requirement"
    run verify.sh "$TREE"
    assert_rc 1
    assert_contains "signed"
    assert_file "$STATE_DIR/staged/record" old
}

verify_rejects_wrong_bundle_id() {
    verify_env; old_staged
    rm -rf "$D/built.app"; fake_app "$D/built.app" com.example.other
    run verify.sh "$TREE"
    assert_rc 1
    assert_contains "com.example.other"
    assert_file "$STATE_DIR/staged/record" old
}

verify_rejects_wrong_version() {
    verify_env; old_staged
    rm -rf "$D/built.app"; fake_app "$D/built.app" com.prakashjoshipax.VoiceInk 1.0
    run verify.sh "$TREE"
    assert_rc 1
    assert_file "$STATE_DIR/staged/record" old
}

verify_keeps_existing_download() {
    verify_env
    mkdir -p "$HOME/Downloads/VoiceInk.app"; print mine >| "$HOME/Downloads/VoiceInk.app/id"
    run verify.sh "$TREE"
    assert_rc 0
    assert_file "$HOME/Downloads/VoiceInk.app/id" mine
    stub make 'exit 2'
    run verify.sh "$TREE"
    assert_rc 1
    assert_file "$HOME/Downloads/VoiceInk.app/id" mine
}

verify_needs_engine() {
    verify_env; rm -rf "$DEPS_DIR/whisper.cpp"
    run verify.sh "$TREE"
    assert_rc 1
    assert_not_called '^make'
}

# ---- Install and roll back ----

# Old app and data in place, a new version staged, and a fake app that is running while $D/running exists.
install_env() {
    export HEALTH_SECONDS=0 QUIT_TIMEOUT=1
    PREV="$STATE_DIR/previous"
    fake_app "$APP_PATH"; print old >| "$APP_PATH/id"
    fake_app "$STATE_DIR/staged/VoiceInk.app"; print new >| "$STATE_DIR/staged/VoiceInk.app/id"
    print "version=2" >| "$STATE_DIR/staged/record"
    print "version=1" >| "$STATE_DIR/installed"
    local f
    for f in {default,dictionary,stats}.store{,-shm,-wal}; do print "old $f" >| "$APP_DATA_DIR/$f"; done
    : >| "$D/running"
    stub pgrep '[[ -e $FX/running ]]'
    # Copies what the database backup looks like at this moment, to prove the order of events.
    stub osascript 'ls $STATE_DIR/pending/data >| $FX/backup-at-quit 2>/dev/null; rm -f $FX/running'
    # The new app changes the database as soon as it opens.
    stub open ': >| $FX/running; [[ $(<$1/id) == new ]] && print "new data" >| $APP_DATA_DIR/default.store; true'
    stub log 'true'
    stub kill 'true'; stub pkill 'true'; stub killall 'true'
}

assert_old_state() {
    assert_file "$APP_PATH/id" old
    assert_file "$APP_DATA_DIR/default.store" "old default.store"
    assert_file "$APP_DATA_DIR/stats.store-wal" "old stats.store-wal"
    assert_file "$STATE_DIR/installed" version=1
    assert_absent "$STATE_DIR/installing"
    assert_absent "$APP_PATH.new"
}

install_swaps_and_records() {
    install_env
    run install.sh install
    assert_rc 0
    assert_file "$APP_PATH/id" new
    assert_file "$PREV/VoiceInk.app/id" old
    assert_file "$PREV/record" version=1
    assert_eq "database files kept" "$(ls "$PREV/data" | wc -l | tr -d ' ')" 9
    assert_file "$PREV/data/default.store" "old default.store"
    assert_file "$STATE_DIR/installed" version=2
    assert_absent "$STATE_DIR/installing"
    assert_absent "$APP_PATH.new"
    assert_exists "$STATE_DIR/staged/VoiceInk.app"
}

install_backs_up_after_quit() {
    install_env
    run install.sh install
    assert_called '^osascript'
    assert_file "$D/backup-at-quit" ""
    assert_exists "$PREV/data/default.store"
}

install_app_wont_quit() {
    install_env
    stub osascript 'true'
    run install.sh install
    assert_rc 1
    assert_contains "did not quit"
    assert_old_state
    assert_not_called '^(kill|pkill|killall)'
    assert_not_called '^open'
}

install_new_app_exits() {
    install_env
    mkdir -p "$PREV/VoiceInk.app"; print older >| "$PREV/VoiceInk.app/id"
    stub open 'if [[ $(<$1/id) == new ]]; then print "new data" >| $APP_DATA_DIR/default.store; else : >| $FX/running; fi'
    run install.sh install
    assert_rc 1
    assert_old_state
    assert_eq "last app opened" "$(grep -c '^open' "$D/calls.log")" 2
    assert_exists "$D/running"
    # A failed install must not cost the owner the version kept from the last good one.
    assert_file "$PREV/VoiceInk.app/id" older
}

install_in_memory_fallback() {
    install_env
    stub log 'print "Failed to create persistent ModelContainer: disk"'
    run install.sh install
    assert_rc 1
    assert_contains "database"
    assert_old_state
    assert_exists "$D/running"
}

install_first_time() {
    install_env
    rm -rf "$APP_PATH" "$D/running" "$STATE_DIR/installed"
    run install.sh install
    assert_rc 0
    assert_file "$APP_PATH/id" new
    assert_absent "$PREV/VoiceInk.app"
    assert_not_called '^osascript'
}

install_move_refused() {
    install_env
    stub mv '[[ "$1" == "$APP_PATH" ]] && { print "Operation not permitted" >&2; exit 1; }; exec /bin/mv "$@"'
    run install.sh install
    assert_rc 1
    assert_contains "App Management"
    assert_old_state
}

# A command nobody checks for must still trigger the undo.
install_unexpected_failure() {
    install_env
    stub cp '[[ "$2" == "$STATE_DIR/installed" && "$1" != */pending/record ]] && { print "disk full" >&2; exit 1; }; exec /bin/cp "$@"'
    run install.sh install
    assert_rc 1
    assert_old_state
}

install_interrupted_then_recover() {
    install_env
    # Stop dead right after the old app has been moved away.
    stub mv '/bin/mv "$@"; [[ "$1" == "$APP_PATH" ]] && kill -9 $PPID; true'
    run install.sh install
    assert_absent "$APP_PATH"
    assert_exists "$STATE_DIR/installing"
    rm "$D/bin/mv"
    print "half written" >| "$APP_DATA_DIR/default.store"
    run install.sh recover
    assert_rc 0
    assert_old_state
    run install.sh recover
    assert_rc 0
    assert_old_state
}

rollback_restores_previous() {
    install_env
    run install.sh install
    run install.sh rollback
    assert_rc 0
    assert_old_state
    assert_exists "$D/running"
    local -a aside=( "$STATE_DIR"/set-aside/*/default.store(N) )
    assert_eq "set-aside copies" "${#aside}" 1
    assert_file "${aside[1]:-none}" "new data"
    assert_absent "$PREV"
}

rollback_without_previous() {
    install_env
    run install.sh rollback
    assert_rc 1
    assert_contains "No previous version"
    assert_old_state
    assert_not_called '^osascript'
}

# ---- Update, doctor and status ----

# up_commit FILE TEXT: one more upstream commit.
up_commit() {
    print -r -- "$2" >| "$D/upw/$1"
    git -C "$D/upw" add -A && git -C "$D/upw" commit -qm "upstream: $1" && git -C "$D/upw" push -q origin main
}

# engine_release TAG: a whisper.cpp release whose framework content is the tag.
engine_release() {
    { print '#!/bin/zsh -f'; print "$GOOD_BUILD"; print "print $1 >| build-apple/whisper.xcframework/id" } >| "$D/engine/build-xcframework.sh"
    chmod +x "$D/engine/build-xcframework.sh"
    git -C "$D/engine" add -A && git -C "$D/engine" commit -qm "$1" && git -C "$D/engine" tag "$1"
}

# A fork that is one commit behind upstream, engine v1.0.0 installed and v1.1.0 released, old app running.
update_env() {
    install_env; old_engine
    rm -rf "$STATE_DIR/staged"
    export FORK_REMOTE=origin FORK_BRANCH=main UPSTREAM_REMOTE=upstream UPSTREAM_BRANCH=main
    export UPSTREAM_URL="$D/up.git" SYNC_VERIFY=verify
    FORK="$D/fork"

    git init -q -b main "$D/engine"
    engine_release v1.1.0
    print "[url \"$D/engine\"]\n\tinsteadOf = https://github.com/ggml-org/whisper.cpp.git" >| "$D/gitconfig"
    export GIT_CONFIG_GLOBAL="$D/gitconfig"

    git init -q --bare -b main "$D/up.git"
    git clone -q "$D/up.git" "$D/upw" 2>/dev/null
    mkdir "$D/upw/VoiceInk.xcodeproj"
    print "MACOSX_DEPLOYMENT_TARGET = 15.0;\nMARKETING_VERSION = 1.0;\nMARKETING_VERSION = 2.0;" >| "$D/upw/VoiceInk.xcodeproj/project.pbxproj"
    print -r -- "- Xcode with Swift 6.2 or later" >| "$D/upw/BUILDING.md"
    up_commit a.txt one

    git init -q --bare -b main "$D/origin.git"
    git clone -q "$D/up.git" "$FORK"
    git -C "$FORK" remote set-url origin "$D/origin.git"
    git -C "$FORK" remote add upstream "$D/up.git"
    mkdir -p "$FORK/scripts/fork"
    cp -p "$SRC"/*.sh "$FORK/scripts/fork/"
    cat >| "$FORK/justfile" <<'JUST'
set shell := ["zsh", "-uc"]
repo_root := `git rev-parse --show-toplevel`

verify:
    "$FX/verify-stub" {{ quote(repo_root) }}
JUST
    git -C "$FORK" add -A && git -C "$FORK" commit -qm "fork: runners" && git -C "$FORK" push -q origin main
    up_commit b.txt two

    cat >| "$D/verify-stub" <<'STUB'
#!/bin/zsh -f
print -r -- "verify $1" >> $FX/calls.log
[[ ! -e $FX/verify-fails ]] || { print "tests failed"; exit 1; }
rm -rf $STATE_DIR/staged; mkdir -p $STATE_DIR/staged/VoiceInk.app
print new >| $STATE_DIR/staged/VoiceInk.app/id
print -rl -- "commit=$(git -C $1 rev-parse HEAD)" "engine=$(<$DEPS_DIR/whisper.cpp/build-apple/.engine-ref)" \
    "xcode=$(<$FX/xcode)" version=2 "cert=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" >| $STATE_DIR/staged/record
STUB
    chmod +x "$D/verify-stub"
    stub_identity
    print 99A1 >| "$D/xcode"
    stub xcodebuild '[[ "$1" != -version ]] || print "Xcode 99.0\nBuild version $(<$FX/xcode)"'
    stub xcrun '[[ "$1" != swift ]] || print "Apple Swift version 6.4.4 (swiftlang)"'
    stub sw_vers 'print 27.3'
    stub cmake 'true'
    stub df 'print "Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/x 900000000 1 400000000 1% /"'
    main_before="$(git -C "$FORK" rev-parse main)"
}

# run_fork SCRIPT [ARGS...]: like `run`, but runs the fork's own copy from inside the fork.
run_fork() {
    local script="$1"; shift
    out="$(cd "$FORK" && zsh "scripts/fork/$script" "$@" 2>&1)"
    rc=$?
    print -r -- "$out" >> "$D/output.log"
}

fork_main() { git -C "$FORK" rev-parse main; }
engine_id() { cat "$FW/id" 2>/dev/null; }
sync_branches() { git -C "$FORK" for-each-ref --format='%(refname:short)' refs/heads/sync/; }
verify_count() { grep -c '^verify' "$D/calls.log"; }

assert_untouched() {
    assert_eq "main" "$(fork_main)" "$main_before"
    assert_eq "engine" "$(engine_id)" old
    assert_eq "engine ref" "$(cat "$REF_FILE")" v1.0.0
    assert_file "$APP_PATH/id" old
    assert_absent "$STATE_DIR/lock"
}

update_full() {
    update_env
    run_fork update.sh
    assert_rc 0
    git -C "$FORK" merge-base --is-ancestor "$(git -C "$D/up.git" rev-parse main)" main || fail "main lacks upstream"
    assert_file "$APP_PATH/id" new
    assert_eq "engine" "$(engine_id)" v1.1.0
    assert_absent "$FW.previous"
    assert_contains "git push origin main"
    assert_eq "origin was pushed" "$(git -C "$D/origin.git" rev-parse main)" "$main_before"
    assert_eq "sync branches" "$(sync_branches)" ""
    assert_eq "verify runs" "$(verify_count)" 1
    assert_eq "checkout status" "$(git -C "$FORK" status --porcelain)" ""
    assert_absent "$STATE_DIR/lock"
}

update_noop() {
    update_env
    run_fork update.sh
    run_fork update.sh
    assert_rc 0
    assert_contains "Already up to date"
    assert_eq "verify runs" "$(verify_count)" 1
}

update_engine_only() {
    update_env
    run_fork update.sh
    engine_release v1.2.0
    local before="$(fork_main)"
    run_fork update.sh
    assert_rc 0
    assert_eq "main" "$(fork_main)" "$before"
    assert_eq "sync branches" "$(sync_branches)" ""
    assert_eq "engine" "$(engine_id)" v1.2.0
    assert_eq "verify runs" "$(verify_count)" 2
    grep -qx "engine=v1.2.0" "$STATE_DIR/installed" || fail "installed record lacks the new engine"
    assert_eq "worktrees" "$(git -C "$FORK" worktree list | wc -l | tr -d ' ')" 1
}

update_xcode_only() {
    update_env
    run_fork update.sh
    print 99A2 >| "$D/xcode"
    local before="$(fork_main)"
    run_fork update.sh
    assert_rc 0
    assert_eq "main" "$(fork_main)" "$before"
    assert_eq "verify runs" "$(verify_count)" 2
    grep -qx "xcode=99A2" "$STATE_DIR/installed" || fail "installed record lacks the new Xcode"
}

update_verify_fails() {
    update_env
    : >| "$D/verify-fails"
    run_fork update.sh
    assert_rc 1
    assert_untouched
    local -a kept=( "$FORK"/.sync-worktrees/*(N/) )
    assert_eq "kept worktrees" "${#kept}" 1
    assert_not_called '^osascript'
}

update_conflict_then_resume() {
    update_env
    print mine >| "$FORK/a.txt"
    git -C "$FORK" commit -qam "fork: a"
    main_before="$(fork_main)"
    up_commit a.txt theirs
    run_fork update.sh
    assert_rc 1
    assert_contains "conflicts"
    assert_untouched
    local -a kept=( "$FORK"/.sync-worktrees/*(N/) )
    print both >| "$kept[1]/a.txt"
    git -C "$kept[1]" add -A
    run_fork update.sh
    assert_rc 0
    assert_file "$FORK/a.txt" both
    assert_file "$APP_PATH/id" new
    assert_eq "engine" "$(engine_id)" v1.1.0
}

update_dirty_checkout() {
    update_env
    print x >| "$FORK/a.txt"
    run_fork update.sh
    assert_rc 1
    assert_contains "uncommitted"
    assert_untouched
    assert_not_called '^verify'
}

update_wrong_branch() {
    update_env
    git -C "$FORK" switch -qc other
    run_fork update.sh
    assert_rc 1
    assert_contains "git switch main"
    assert_untouched
    assert_not_called '^verify'
}

update_offline() {
    update_env
    mv "$D/up.git" "$D/up.gone"
    run_fork update.sh
    assert_rc 1
    assert_untouched
    mv "$D/up.gone" "$D/up.git"; mv "$D/engine" "$D/engine.gone"
    run_fork update.sh
    assert_rc 1
    assert_contains "Could not look up"
    assert_untouched
    assert_not_called '^verify'
}

update_recovers_interrupted_run() {
    update_env
    built_engine v1.0.5
    run engine.sh swap v1.0.5
    mkdir -p "$STATE_DIR/pending/data"
    mv "$APP_PATH" "$STATE_DIR/pending/VoiceInk.app"
    cp "$APP_DATA_DIR"/*.store* "$STATE_DIR/pending/data/"
    cp "$STATE_DIR/installed" "$STATE_DIR/pending/record"
    print app >| "$STATE_DIR/installing"
    mkdir "$STATE_DIR/lock"; print 999999 >| "$STATE_DIR/lock/pid"
    : >| "$D/verify-fails"
    run_fork update.sh
    assert_rc 1
    assert_contains "interrupted"
    assert_untouched
    assert_absent "$STATE_DIR/installing"
    assert_absent "$FW.previous"
}

update_refuses_second_run() {
    update_env
    mkdir "$STATE_DIR/lock" "$D/other"
    print 'sleep 20; :' >| "$D/other/update.sh"
    zsh -f "$D/other/update.sh" &
    local other=$!
    print $other >| "$STATE_DIR/lock/pid"
    run_fork update.sh
    /usr/bin/pkill -P $other; wait $other
    assert_rc 1
    assert_contains "already running"
    assert_contains "$STATE_DIR/lock"
    assert_exists "$STATE_DIR/lock/pid"
}

update_disables_upstream_push() {
    update_env
    run_fork update.sh
    assert_eq "push URL" "$(git -C "$FORK" remote get-url --push upstream)" DISABLE
}

# A sync verified earlier with the old engine must not be installed as if it had the new one.
update_reverifies_older_sync() {
    update_env
    git -C "$FORK" remote set-url --push upstream DISABLE
    run_fork sync-via-worktree.sh
    assert_rc 0
    run_fork update.sh
    assert_rc 0
    assert_eq "verify runs" "$(verify_count)" 2
    grep -qx "engine=v1.1.0" "$STATE_DIR/installed" || fail "installed record has the old engine"
    assert_eq "worktrees" "$(git -C "$FORK" worktree list | wc -l | tr -d ' ')" 1
}

# When only the install failed, the retry reuses the verified build.
update_retries_install() {
    update_env
    stub osascript 'true'
    run_fork update.sh
    assert_rc 1
    assert_file "$APP_PATH/id" old
    stub osascript 'rm -f $FX/running'
    run_fork update.sh
    assert_rc 0
    assert_file "$APP_PATH/id" new
    assert_eq "verify runs" "$(verify_count)" 1
}

update_gets_metal_toolchain() {
    update_env
    stub xcrun 'case "$1" in swift) print "Apple Swift version 6.4.4";; metal) [[ -e $FX/metal ]];; esac'
    stub xcodebuild 'case "$1" in -version) print "Build version $(<$FX/xcode)";; -downloadComponent) : >| $FX/metal;; esac'
    run_fork update.sh
    assert_rc 0
    assert_called '^xcodebuild -downloadComponent MetalToolchain'
}

doctor_reads_upstream_floors() {
    update_env
    print "MACOSX_DEPLOYMENT_TARGET = 99.0;" >| "$D/upw/VoiceInk.xcodeproj/project.pbxproj"
    up_commit BUILDING.md "- Xcode with Swift 98.1 or later"
    git -C "$FORK" remote set-url --push upstream DISABLE
    git -C "$FORK" fetch -q upstream
    run_fork doctor.sh
    assert_rc 1
    assert_contains "99.0"
    assert_contains "27.3"
    assert_contains "98.1"
    assert_contains "6.4.4"
}

# cmake comes from neither macOS nor Xcode. git and just must exist for doctor to be running at all.
doctor_checks_only_cmake() {
    update_env
    git -C "$FORK" remote set-url --push upstream DISABLE
    git -C "$FORK" fetch -q upstream
    run_fork doctor.sh
    assert_rc 0
    assert_contains "cmake"
    assert_not_contains "✅ git"
    assert_not_contains "✅ just"
    rm "$D/bin/cmake"
    PATH="$D/bin:/usr/bin:/bin:/usr/sbin:/sbin" run_fork doctor.sh
    assert_rc 1
    assert_contains "brew install cmake"
}

doctor_changes_nothing() {
    update_env
    git -C "$FORK" fetch -q upstream
    git -C "$FORK" remote set-url --push upstream DISABLE
    local before="$(find "$FORK" "$STATE_DIR" "$DEPS_DIR" -type f -exec shasum {} + | sort)"
    run_fork doctor.sh
    assert_rc 0
    assert_eq "files" "$(find "$FORK" "$STATE_DIR" "$DEPS_DIR" -type f -exec shasum {} + | sort)" "$before"
}

# A sync adopted by hand with the command it prints, then another commit on main.
update_after_adopted_sync_and_commit() {
    update_env
    git -C "$FORK" remote set-url --push upstream DISABLE
    run_fork sync-via-worktree.sh
    assert_rc 0
    git -C "$FORK" merge -q --ff-only $(sync_branches)
    print note >| "$FORK/note.txt"
    git -C "$FORK" add -A && git -C "$FORK" commit -qm "fork: note"
    run_fork update.sh
    assert_rc 0
    assert_file "$APP_PATH/id" new
}

status_reports_versions() {
    update_env
    run_fork status.sh
    assert_rc 0
    assert_contains "v1.0.0"
    assert_contains "v1.1.0"
    assert_contains "1 commit"
    assert_contains "99A1"
}

# ---- Failures while undoing, and late recovery ----

# The new app exits at once, and from then on the disk is full.
install_undo_disk_full() {
    install_env
    stub cp '[[ -e $FX/full ]] && { print "disk full" >&2; exit 1; }; exec /bin/cp "$@"'
    stub open '[[ $(<$1/id) == new ]] || exit 0; print "new data" >| $APP_DATA_DIR/default.store; : >| $FX/full'
    run install.sh install
    assert_rc 1
    assert_file "$APP_DATA_DIR/default.store" "new data"
    assert_file "$STATE_DIR/pending/data/default.store" "old default.store"
    assert_exists "$STATE_DIR/installing"
    rm "$D/full" "$D/bin/cp"
    stub open 'true'
    run install.sh recover
    assert_rc 0
    assert_old_state
    local -a aside=( "$STATE_DIR"/set-aside/*/default.store(N) )
    assert_file "${aside[-1]:-none}" "new data"
}

# Snapshots are separate from the copies that undo and rollback use up.
snapshot_survives_undo_and_rollback() {
    install_env
    stub open '[[ $(<$1/id) == new ]] && print "new data" >| $APP_DATA_DIR/default.store; true'
    run install.sh install
    assert_rc 1
    local -a snaps=( "$STATE_DIR"/snapshots/*(N/) )
    assert_eq "snapshots after an undo" "${#snaps}" 1
    assert_file "${snaps[1]:-none}/default.store" "old default.store"
    assert_file "${snaps[1]:-none}/stats.store-wal" "old stats.store-wal"
    install_env
    run install.sh install
    run install.sh rollback
    snaps=( "$STATE_DIR"/snapshots/*(N/) )
    assert_eq "snapshots after a rollback" "${#snaps}" 2
}

snapshot_failure_stops_install() {
    install_env
    # Reports success, but the copy is damaged.
    stub cp '/bin/cp "$@" || exit 1; [[ "${@[-1]}" == */snapshots/* ]] && print damaged >| "${@[-1]}/default.store"; true'
    run install.sh install
    assert_rc 1
    assert_contains "snapshot"
    assert_old_state
    assert_exists "$D/running"
}

snapshot_keeps_newest_ten() {
    install_env
    local -i i
    for (( i = 10; i < 22; i++ )); do mkdir -p "$STATE_DIR/snapshots/20200101-0000$i"; done
    mkdir "$STATE_DIR/snapshots/mine"
    run install.sh install
    assert_rc 0
    local -a snaps=( "$STATE_DIR"/snapshots/2*(N/) )
    assert_eq "snapshots kept" "${#snaps}" 10
    assert_absent "$STATE_DIR/snapshots/20200101-000012"
    assert_exists "$STATE_DIR/snapshots/20200101-000013"
    assert_exists "$STATE_DIR/snapshots/mine"
}

install_undo_cannot_delete_app() {
    install_env
    stub open 'print "new data" >| $APP_DATA_DIR/default.store'
    # The install moves the old app away; the undo then moves the new one away.
    stub mv '[[ "$1" == "$APP_PATH" ]] && { [[ -e $FX/moved ]] && exit 1; : >| $FX/moved; }; exec /bin/mv "$@"'
    run install.sh install
    assert_rc 1
    assert_file "$APP_DATA_DIR/default.store" "new data"
    assert_file "$STATE_DIR/pending/VoiceInk.app/id" old
    assert_file "$STATE_DIR/pending/data/default.store" "old default.store"
    assert_exists "$STATE_DIR/installing"
}

# Terminal closed while the new app is being watched.
install_signals() {
    local sig
    for sig in HUP TERM; do
        install_env
        stub open ": >| \$FX/running; [[ \$(<\$1/id) == new ]] && kill -$sig \$PPID; true"
        run install.sh install
        (( rc )) || fail "rc=0 after SIG$sig"
        assert_old_state
    done
}

install_log_unreadable() {
    install_env
    stub log 'print "log: denied" >&2; exit 1'
    run install.sh install
    assert_rc 1
    assert_contains "system log"
    assert_old_state
}

install_backup_failure_reopens() {
    install_env
    stub cp '[[ "$*" == *default.store* ]] && exit 1; exec /bin/cp "$@"'
    run install.sh install
    assert_rc 1
    assert_old_state
    assert_exists "$D/running"
}

# Killed while watching the new app, which then turned out fine and was used for a while.
recover_keeps_working_new_app() {
    install_env
    stub open ': >| $FX/running; kill -9 $PPID'
    run install.sh install
    assert_exists "$STATE_DIR/installing"
    stub open ': >| $FX/running'
    print "weeks of dictation" >| "$APP_DATA_DIR/default.store"
    run install.sh recover
    assert_rc 0
    assert_file "$APP_PATH/id" new
    assert_file "$APP_DATA_DIR/default.store" "weeks of dictation"
    assert_file "$STATE_DIR/installed" version=2
    assert_file "$PREV/VoiceInk.app/id" old
    assert_absent "$STATE_DIR/installing"
}

# Killed before the old app was moved, which was then used for a while.
recover_keeps_untouched_old_app() {
    install_env
    stub mv '[[ "$1" == "$APP_PATH" ]] && { kill -9 $PPID; exit 1; }; exec /bin/mv "$@"'
    run install.sh install
    assert_exists "$STATE_DIR/installing"
    rm "$D/bin/mv"
    print "weeks of dictation" >| "$APP_DATA_DIR/default.store"
    run install.sh recover
    assert_rc 0
    assert_file "$APP_PATH/id" old
    assert_file "$APP_DATA_DIR/default.store" "weeks of dictation"
    assert_exists "$D/running"
    assert_absent "$STATE_DIR/installing"
}

rollback_interrupted_then_repeated() {
    local when
    for when in 'exit 1' '/bin/mv "$@"'; do
        install_env
        run install.sh install
        stub mv "[[ \"\$1\" == */previous ]] && { ${when/exit 1/:}; kill -9 \$PPID; exit 1; }; exec /bin/mv \"\$@\""
        run install.sh rollback
        rm "$D/bin/mv"
        run install.sh rollback
        assert_rc 0
        assert_old_state
        assert_exists "$D/running"
    done
}

verify_download_move_fails() {
    verify_env
    mkdir -p "$HOME/Downloads/VoiceInk.app"; print mine >| "$HOME/Downloads/VoiceInk.app/id"
    stub mv '[[ "$1" == */Downloads/* ]] && exit 1; exec /bin/mv "$@"'
    run verify.sh "$TREE"
    assert_rc 1
    assert_file "$HOME/Downloads/VoiceInk.app/id" mine
}

# install.sh recognizes a failed database by its log text, so that text must still be in the app.
verify_needs_database_message() {
    verify_env
    print 'print("reworded")' >| "$TREE/VoiceInk/App.swift"
    run verify.sh "$TREE"
    assert_rc 1
    assert_contains "database"
    assert_not_called '^make'
}

# A leftover lock whose process ID now belongs to some other program.
update_ignores_reused_pid() {
    update_env
    mkdir "$STATE_DIR/lock"; print $$ >| "$STATE_DIR/lock/pid"
    run_fork update.sh
    assert_rc 0
}

update_main_changed_after_failed_sync() {
    update_env
    : >| "$D/verify-fails"
    run_fork update.sh
    assert_rc 1
    rm "$D/verify-fails"
    print note >| "$FORK/note.txt"
    git -C "$FORK" add -A && git -C "$FORK" commit -qm "fork: note"
    run_fork update.sh
    assert_rc 1
    assert_contains "just sync-abort orphans"
    assert_eq "verify runs" "$(verify_count)" 1
    run_fork sync-abort.sh orphans
    run_fork update.sh
    assert_rc 0
    assert_file "$APP_PATH/id" new
}

# Whatever reads the output goes away, as with `just update | head`. The run must still end cleanly.
install_output_closed() {
    local app pid SCN
    local -i i
    for app in healthy broken; do
        SCN="output_closed_$app"; new_env; install_env
        stub osascript 'rm -f $FX/running; sleep 0.5'
        [[ "$app" == healthy ]] || stub log 'print "Failed to create persistent ModelContainer: disk"'
        zsh "$SRC/install.sh" install > >(head -1 >/dev/null) 2>&1 &
        pid=$!
        for (( i = 0; i < 150; i++ )); do builtin kill -0 $pid 2>/dev/null || break; sleep 0.1; done
        if builtin kill -9 $pid 2>/dev/null; then fail "$app: still running after 15 seconds"; fi
        wait $pid 2>/dev/null; rc=$?
        if [[ "$app" == healthy ]]; then
            assert_rc 0
            assert_file "$APP_PATH/id" new
            assert_file "$STATE_DIR/installed" version=2
            assert_absent "$STATE_DIR/installing"
        else
            assert_rc 1
            assert_old_state
        fi
    done
}

# The warning dialog can keep the new app from quitting. Once the owner quits it, the next run must
# restore the old app without opening the new one and its dialog again.
install_undo_blocked_by_dialog() {
    install_env
    stub log 'print "Failed to create persistent ModelContainer: disk"'
    stub osascript 'grep -q "^open" $FX/calls.log || rm -f $FX/running'
    run install.sh install
    assert_rc 1
    assert_contains "did not quit"
    assert_file "$STATE_DIR/pending/data/default.store" "old default.store"
    rm "$D/running"
    : >| "$D/calls.log"
    run install.sh recover
    assert_rc 0
    assert_old_state
    assert_eq "apps opened" "$(grep -c '^open' "$D/calls.log")" 1
}

# A rollback that fails before changing anything must not be carried out by the next update.
assert_rollback_called_off() {
    assert_rc 1
    assert_absent "$STATE_DIR/installing"
    assert_file "$PREV/VoiceInk.app/id" old
    assert_file "$PREV/data/default.store" "old default.store"
    assert_file "$APP_PATH/id" new
    assert_file "$APP_DATA_DIR/default.store" "new data"
    assert_exists "$D/running"
}

rollback_copy_fails() {
    install_env
    run install.sh install
    stub cp '[[ "${@[-1]}" == */set-aside/* ]] && exit 1; exec /bin/cp "$@"'
    run install.sh rollback
    assert_rollback_called_off
}

rollback_move_refused() {
    install_env
    run install.sh install
    stub mv '[[ "$1" == "$APP_PATH" ]] && exit 1; exec /bin/mv "$@"'
    run install.sh rollback
    assert_contains "App Management"
    assert_rollback_called_off
}

# As recover_keeps_working_new_app, but the check cannot be completed. Unknown is not broken.
recover_log_unreadable() {
    install_env
    stub open ': >| $FX/running; kill -9 $PPID'
    run install.sh install
    stub open ': >| $FX/running'
    stub log 'exit 1'
    print "weeks of dictation" >| "$APP_DATA_DIR/default.store"
    run install.sh recover
    assert_rc 0
    assert_contains "just rollback"
    assert_file "$APP_PATH/id" new
    assert_file "$APP_DATA_DIR/default.store" "weeks of dictation"
    assert_file "$PREV/VoiceInk.app/id" old
    assert_absent "$STATE_DIR/installing"
}

# Killed while making a good install final, before or after the last rename.
recover_after_check_passed() {
    local when old_app SCN
    for old_app in yes no; do
        for when in before after; do
            SCN="check_passed_${old_app}_$when"; new_env; install_env
            [[ "$old_app" == yes ]] || rm -rf "$APP_PATH" "$STATE_DIR/installed"
            stub mv "[[ \"\$1\" == */pending ]] || exec /bin/mv \"\$@\"
[[ $when == before ]] || /bin/mv \"\$@\"
kill -9 \$PPID"
            run install.sh install
            assert_exists "$STATE_DIR/installing"
            rm "$D/bin/mv"
            print "weeks of dictation" >| "$APP_DATA_DIR/default.store"
            stub open ': >| $FX/running'
            run install.sh recover
            assert_rc 0
            assert_file "$APP_PATH/id" new
            assert_file "$APP_DATA_DIR/default.store" "weeks of dictation"
            assert_file "$STATE_DIR/installed" version=2
            assert_absent "$STATE_DIR/installing"
        done
    done
}

# A failed copy must not count toward the ten that are kept.
snapshot_failure_leaves_nothing() {
    install_env
    stub cp '[[ "${@[-1]}" == */snapshots/* ]] && { /bin/cp "$2" "${@[-1]}"; exit 1; }; exec /bin/cp "$@"'
    run install.sh install
    assert_rc 1
    assert_old_state
    assert_eq "snapshots" "$(command ls -A "$STATE_DIR/snapshots")" ""
}

# Without its own data folder, the Debug build that runs the tests would open the owner's databases.
verify_needs_separate_test_data() {
    verify_env
    git -C "$TREE" rm -q VoiceInk/Folders.swift && git -C "$TREE" commit -qm "no separate folder"
    run verify.sh "$TREE"
    assert_rc 1
    assert_contains "data folder"
    assert_not_called '^xcodebuild test'
}

# The certificate was created, but macOS does not list it as trusted.
setup_reports_untrusted() {
    stub security '[[ "$1" != find-identity ]] || print "     0 valid identities found"'
    run signing.sh setup
    assert_called '^security add-trusted-cert'
    assert_rc 1
    assert_not_contains "Created"
}

lock_blocks_rollback_and_verify() {
    verify_env; install_env
    run install.sh install
    mkdir -p "$STATE_DIR/lock" "$D/other" "$TREE/.local-build"
    print 'sleep 20; :' >| "$D/other/update.sh"
    zsh -f "$D/other/update.sh" &
    local other=$!
    print $other >| "$STATE_DIR/lock/pid"
    run install.sh rollback
    assert_rc 1
    assert_contains "already running"
    assert_file "$APP_PATH/id" new
    run verify.sh "$TREE"
    assert_rc 1
    assert_contains "already running"
    assert_exists "$TREE/.local-build"
    /usr/bin/pkill -P $other; wait $other
    assert_exists "$STATE_DIR/lock/pid"
    run install.sh rollback
    assert_rc 0
    assert_absent "$STATE_DIR/lock"
}

update_installs_new_main_commits() {
    update_env
    run_fork update.sh
    print note >| "$FORK/note.txt"
    git -C "$FORK" add -A && git -C "$FORK" commit -qm "fork: note"
    run_fork update.sh
    assert_rc 0
    assert_eq "verify runs" "$(verify_count)" 2
    assert_eq "installed commit" "$(sed -n 's/^commit=//p' "$STATE_DIR/installed")" "$(fork_main)"
}

# Upstream publishes again while a conflict is being resolved. The work must be kept, and both arrive.
update_upstream_moves_during_conflict() {
    update_env
    print mine >| "$FORK/a.txt"
    git -C "$FORK" commit -qam "fork: a"
    up_commit a.txt theirs
    run_fork update.sh
    assert_rc 1
    local -a kept=( "$FORK"/.sync-worktrees/*(N/) )
    print both >| "$kept[1]/a.txt"
    git -C "$kept[1]" add -A
    up_commit c.txt three
    run_fork update.sh
    assert_rc 0
    assert_file "$FORK/a.txt" both
    assert_file "$FORK/c.txt" three
    assert_eq "sync branches" "$(sync_branches)" ""
    assert_eq "installed commit" "$(sed -n 's/^commit=//p' "$STATE_DIR/installed")" "$(fork_main)"
    assert_absent "$STATE_DIR/lock"
}

# ---- Runner ----

typeset -ga SCENARIOS=(
    identity_found identity_missing identity_duplicate setup_is_idempotent setup_cleans_up
    engine_target_picks_newest_stable engine_target_honors_pin engine_target_offline
    engine_build_failure_keeps_old engine_swap_restore engine_first_install engine_commit
    verify_stages_app verify_tests_use_debug verify_test_failure verify_rejects_adhoc
    verify_removes_test_app
    verify_rejects_wrong_bundle_id verify_rejects_wrong_version verify_keeps_existing_download verify_needs_engine
    install_swaps_and_records install_backs_up_after_quit install_app_wont_quit install_new_app_exits
    install_in_memory_fallback install_first_time install_move_refused install_interrupted_then_recover
    install_unexpected_failure setup_failure_removes_key
    install_undo_disk_full install_undo_cannot_delete_app install_signals install_log_unreadable
    install_backup_failure_reopens recover_keeps_working_new_app recover_keeps_untouched_old_app
    rollback_interrupted_then_repeated verify_download_move_fails verify_needs_database_message
    snapshot_survives_undo_and_rollback snapshot_failure_stops_install snapshot_keeps_newest_ten
    update_ignores_reused_pid update_main_changed_after_failed_sync
    rollback_restores_previous rollback_without_previous
    install_output_closed install_undo_blocked_by_dialog rollback_copy_fails rollback_move_refused
    recover_log_unreadable recover_after_check_passed snapshot_failure_leaves_nothing
    verify_needs_separate_test_data setup_reports_untrusted lock_blocks_rollback_and_verify
    update_installs_new_main_commits update_upstream_moves_during_conflict
    update_full update_noop update_engine_only update_xcode_only update_verify_fails update_conflict_then_resume
    update_dirty_checkout update_wrong_branch update_offline update_recovers_interrupted_run update_refuses_second_run
    update_disables_upstream_push update_reverifies_older_sync update_retries_install update_gets_metal_toolchain
    doctor_reads_upstream_floors doctor_checks_only_cmake doctor_changes_nothing status_reports_versions
    update_after_adopted_sync_and_commit
    progress_wording progress_on_terminal progress_without_terminal progress_failed_step progress_health_check
)
(( $# )) && SCENARIOS=("$@")

run_scenario() {
    SCN="$1"
    new_env
    "$SCN"
    print -r -- "${(j:; :)SCN_FAILS}" >| "$T/$SCN.result"
}

# Refuse to run if a script would reach a real tool instead of its stub.
( SCN=stub_check; new_env; stub git ""; [[ "$(zsh -c 'whence -p git')" == "$D/bin/git" ]] ) ||
    { print -u2 "Stubs are bypassed: a shell startup file changes PATH. Not running."; exit 2; }

typeset -i n_pass=0 n_fail=0
for name in "${SCENARIOS[@]}"; do
    while (( ${#jobstates} >= 6 )); do sleep 0.05; done
    ( run_scenario "$name" ) &
done
wait

print ""
for name in "${SCENARIOS[@]}"; do
    # A missing result means the scenario itself crashed.
    why="$(cat "$T/$name.result" 2>/dev/null || print 'scenario did not finish')"
    if [[ -z "$why" ]]; then
        n_pass+=1; print "PASS  $name"
    else
        n_fail+=1; print -r -- "FAIL  $name: $why"
    fi
done
printf '\nTotals: %d passed, %d failed, %d total (%.1fs)\n' $n_pass $n_fail ${#SCENARIOS} $(( EPOCHREALTIME - t0 ))
if (( n_fail )); then
    print "Scratch left for inspection: $T"
    exit 1
fi
rm -rf "$T"
