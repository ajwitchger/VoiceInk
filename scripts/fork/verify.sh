#!/usr/bin/env zsh
# Test, build and sign the app in TREE, check the result, and stage it for install.sh.
# Leaves $STATE_DIR/staged/{VoiceInk.app,record}. An earlier staged app survives any failure.
# Usage: verify.sh TREE
set -uo pipefail
source "${0:A:h}/lib.sh"

TREE="${1:?Usage: verify.sh TREE}"
TREE="${TREE:A}"
DOWNLOAD="$HOME/Downloads/VoiceInk.app"
aside="" download_is_ours=""

# run_logged NAME COMMAND...: full output goes to a log; its end is shown only on failure.
run_logged() {
    local log="$STATE_DIR/$1.log"
    with_progress "$1" "$log" "${@:2}" && return 0
    { grep -E 'error:|✘|failed' "$log" | head -20; tail -20 "$log"; } >&2 || true
    log_warn "Full log: $log"
    return 1
}

# The tests run inside "VoiceInk Dev.app". Left behind, macOS offers it beside the real app in System Settings and
# Shortcuts. The rest of the build folder stays, so the next run is faster.
remove_test_app() { rm -rf "$TREE/build/fork-tests/Build/Products"; }

# `make local` always overwrites ~/Downloads/VoiceInk.app, so an existing copy waits elsewhere.
cleanup() {
    remove_test_app
    rm -rf "$TREE/.local-build" "$STATE_DIR/staged.partial"
    if [[ -n "$aside" ]]; then
        [[ -z "$download_is_ours" ]] || rm -rf "$DOWNLOAD"
        [[ ! -d "$aside/VoiceInk.app" ]] || mv "$aside/VoiceInk.app" "$DOWNLOAD" ||
            log_warn "Your copy of VoiceInk from Downloads is in $aside"
        rmdir "$aside" 2>/dev/null
    fi
    release_lock
}
# Taken before the trap is set: a refused run must not clean up after the one that is running.
take_lock
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

mkdir -p "$STATE_DIR" "${DOWNLOAD:h}"
cert="$("${0:A:h}/signing.sh" identity)"
[[ -d "$FW" ]] || die "No speech engine is installed. Run: just update"
engine="$("${0:A:h}/engine.sh" current)"
xcode="$(xcode_build)"
commit="$(git -C "$TREE" rev-parse HEAD)"
[[ -z "$(git -C "$TREE" status --porcelain)" ]] || commit+="-dirty"

grep -rqF --include='*.swift' "$DATABASE_FAILURE_TEXT" "$TREE/VoiceInk" ||
    die "Upstream changed the message that shows a failed database. Update DATABASE_FAILURE_TEXT in scripts/fork/lib.sh."

# Debug builds of current versions keep their data in a folder of their own. A Release build, or a version
# that lacks this folder, would open the owner's real databases.
grep -rqF --include='*.swift' "$BUNDLE_ID.dev" "$TREE/VoiceInk" ||
    die "This version's tests would use VoiceInk's real data folder. Run 'just update' to get a newer version."
log_info "Running unit tests..."
run_logged verify-tests xcodebuild test -project "$TREE/VoiceInk.xcodeproj" -scheme VoiceInk \
    -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$TREE/build/fork-tests" -only-testing:VoiceInkTests \
    -xcconfig "$TREE/LocalBuild.xcconfig" \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=YES DEVELOPMENT_TEAM= \
    CODE_SIGN_ENTITLEMENTS="$TREE/VoiceInk/VoiceInk.local.entitlements" \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LOCAL_BUILD' \
    -skipPackagePluginValidation -skipMacroValidation ||
    die "Unit tests failed."
remove_test_app

log_info "Building the signed app..."
aside="$(mktemp -d "$STATE_DIR/download.XXXXXX")"
[[ ! -d "$DOWNLOAD" ]] || mv "$DOWNLOAD" "$aside/" || die "Could not move $DOWNLOAD aside."
download_is_ours=1
run_logged verify-build make -C "$TREE" local LOCAL_CODESIGN_IDENTITY="$cert" || die "The build failed."
[[ -d "$DOWNLOAD" ]] || die "The build did not produce $DOWNLOAD."

log_info "Checking the build..."
codesign --verify --deep --strict "$DOWNLOAD" || die "The app's signature is not valid."
requirement="$(codesign -d -r- "$DOWNLOAD" 2>/dev/null)"
[[ "${requirement:l}" == *"certificate "*"h\"${cert:l}\""* ]] ||
    die "The app is not signed with '$SIGNING_NAME', so permissions would reset. Got: $requirement"
plist="$DOWNLOAD/Contents/Info.plist"
bundle_id="$(plutil -extract CFBundleIdentifier raw "$plist")"
[[ "$bundle_id" == "$BUNDLE_ID" ]] || die "Unexpected bundle ID '$bundle_id'; expected '$BUNDLE_ID'."
version="$(plutil -extract CFBundleShortVersionString raw "$plist")"
build_settings() {
    xcodebuild -project "$TREE/VoiceInk.xcodeproj" -target VoiceInk -configuration Release -showBuildSettings 2>/dev/null
}
settings="$(with_progress verify-settings "" build_settings)"
expected="$(print -r -- "$settings" | awk '$1 == "MARKETING_VERSION" { print $3 }')"
[[ "$version" == "$expected" ]] || die "The app says version '$version', but the source says '$expected'."

staged="$STATE_DIR/staged"
rm -rf "$staged.partial"
mkdir "$staged.partial"
ditto "$DOWNLOAD" "$staged.partial/VoiceInk.app"
print -rl -- "commit=$commit" "engine=$engine" "xcode=$xcode" "version=$version" "cert=$cert" >| "$staged.partial/record"
rm -rf "$staged"
mv "$staged.partial" "$staged"
log_ok "VoiceInk $version is tested, signed and staged."
