#!/usr/bin/env zsh
# Check that this Mac can build current upstream. Reports every problem at once and changes nothing.
# Version requirements are read from the last fetched upstream commit.
set -uo pipefail
source "${0:A:h}/lib.sh"
autoload -Uz is-at-least

REPO="$(git -C "${0:A:h}" rev-parse --show-toplevel)"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
UPSTREAM_REF="refs/remotes/$UPSTREAM_REMOTE/${UPSTREAM_BRANCH:-main}"
FORK_REMOTE="${FORK_REMOTE:-origin}"
MIN_FREE_GB=20
typeset -i problems=0

problem() { say "🚨 $1"; say "   Fix: $2"; problems+=1; }

# floor NAME DEFAULT FOUND: the requirement read from upstream, or the last known one.
floor() {
    [[ -n "$3" ]] || log_warn "Could not read the required $1 version from upstream; assuming $2."
    print -r -- "${3:-$2}"
}

# The speech engine build needs cmake, which neither macOS nor Xcode includes.
if command -v cmake >/dev/null; then log_ok "cmake"; else problem "cmake is not installed." "brew install cmake"; fi

project="$(git -C "$REPO" show "$UPSTREAM_REF:VoiceInk.xcodeproj/project.pbxproj" 2>/dev/null || true)"
building="$(git -C "$REPO" show "$UPSTREAM_REF:BUILDING.md" 2>/dev/null || true)"
min_macos="$(floor macOS 15.0 "$(print -r -- "$project" | sed -nE 's/.*MACOSX_DEPLOYMENT_TARGET = ([0-9.]+);.*/\1/p' | sort -V | tail -1)")"
min_swift="$(floor Swift 6.2 "$(print -r -- "$building" | sed -nE 's/.*Swift ([0-9]+(\.[0-9]+)*) or later.*/\1/p' | sort -V | tail -1)")"

macos="$(sw_vers -productVersion)"
if is-at-least "$min_macos" "$macos"; then log_ok "macOS $macos (needs $min_macos)"
else problem "VoiceInk needs macOS $min_macos; this Mac has $macos." "update macOS in System Settings > General > Software Update"; fi

xcode="$(xcode_build || true)"
if [[ -n "$xcode" ]]; then
    log_ok "Xcode build $xcode"
    swift="$(xcrun swift --version 2>/dev/null | sed -nE 's/.*Swift version ([0-9.]+).*/\1/p' || true)"
    if [[ -n "$swift" ]] && is-at-least "$min_swift" "$swift"; then log_ok "Swift $swift (needs $min_swift)"
    else problem "VoiceInk needs Swift $min_swift; Xcode has ${swift:-none}." "update Xcode from the App Store"; fi
    if xcrun metal --version >/dev/null 2>&1; then log_ok "Metal Toolchain"
    else problem "The Metal Toolchain is missing." "xcodebuild -downloadComponent MetalToolchain"; fi
else
    problem "Xcode is not installed or not selected." "install it from the App Store, open it once, then run: sudo xcode-select -s /Applications/Xcode.app"
fi

if cert="$("${0:A:h}/signing.sh" identity 2>&1)"; then log_ok "Signing certificate $cert"
else problem "${${cert#🚨 }%% Run:*}" "just setup-signing"; fi

free_gb=$(( $(df -Pk "$HOME" | awk 'NR == 2 { print $4 }') / 1024 / 1024 ))
if (( free_gb >= MIN_FREE_GB )); then log_ok "$free_gb GB free"
else problem "Only $free_gb GB is free; a build needs about $MIN_FREE_GB GB." "free some disk space"; fi

if git -C "$REPO" remote get-url "$FORK_REMOTE" >/dev/null 2>&1; then log_ok "Remote '$FORK_REMOTE'"
else problem "The '$FORK_REMOTE' remote is missing." "git remote add $FORK_REMOTE <your fork's URL>"; fi
push_url="$(git -C "$REPO" remote get-url --push "$UPSTREAM_REMOTE" 2>/dev/null || true)"
if [[ "$push_url" == DISABLE ]]; then log_ok "Remote '$UPSTREAM_REMOTE' is fetch-only"
elif [[ -z "$push_url" ]]; then log_warn "The '$UPSTREAM_REMOTE' remote is missing; 'just update' will add it."
else log_warn "The '$UPSTREAM_REMOTE' remote accepts pushes; 'just update' will make it fetch-only."; fi

say ""
(( ! problems )) || die "$problems problem(s) found."
log_ok "Ready to update."
