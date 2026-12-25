#!/usr/bin/env zsh
# Show what is installed, what is in this checkout, and what is available. Only fetches.
set -uo pipefail
source "${0:A:h}/lib.sh"

REPO="$(git -C "${0:A:h}" rev-parse --show-toplevel)"
FORK_BRANCH="${FORK_BRANCH:-main}"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}" UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
UPSTREAM_REF="refs/remotes/$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
INSTALLED="$STATE_DIR/installed"

row() { printf '%-14s %s\n' "$1" "$2"; }
# The app's version is the highest one in the project file; test targets stay at 1.0.
version_at() {
    git -C "$REPO" show "$1:VoiceInk.xcodeproj/project.pbxproj" 2>/dev/null |
        sed -nE 's/.*MARKETING_VERSION = ([0-9.]+);.*/\1/p' | sort -V | tail -1
}

fresh=""
git -C "$REPO" fetch --quiet --no-tags "$UPSTREAM_REMOTE" "+refs/heads/$UPSTREAM_BRANCH:$UPSTREAM_REF" 2>/dev/null ||
    fresh=" (offline; as of the last fetch)"
latest_engine="$("${0:A:h}/engine.sh" target 2>/dev/null || print unknown)"

app="not installed"
if [[ -d "$APP_PATH" ]]; then
    app="$(plutil -extract CFBundleShortVersionString raw "$APP_PATH/Contents/Info.plist" 2>/dev/null || print unknown)"
    commit="$(record_get "$INSTALLED" commit)"
    [[ -z "$commit" ]] || app+=" (${commit[1,10]})"
fi
row "Installed" "$app"
row "Local $FORK_BRANCH" "$(version_at "refs/heads/$FORK_BRANCH") ($(git -C "$REPO" rev-parse --short=10 "refs/heads/$FORK_BRANCH"))"
if git -C "$REPO" rev-parse -q --verify "$UPSTREAM_REF" >/dev/null; then
    behind="$(git -C "$REPO" rev-list --count "refs/heads/$FORK_BRANCH..$UPSTREAM_REF")"
    row "Upstream" "$(version_at "$UPSTREAM_REF") ($(git -C "$REPO" rev-parse --short=10 "$UPSTREAM_REF")), $behind commit(s) to merge$fresh"
else
    row "Upstream" "not fetched yet; run: just update"
fi
row "Speech engine" "$("${0:A:h}/engine.sh" current), latest $latest_engine${WHISPER_REF:+ (pinned)}"
built_with="$(record_get "$INSTALLED" xcode)"
row "Xcode" "$(xcode_build || true), installed app built with ${built_with:-unknown}"
[[ ! -d "$STATE_DIR/previous/VoiceInk.app" ]] || row "Rollback to" "$(record_get "$STATE_DIR/previous/record" version || true) (just rollback)"
