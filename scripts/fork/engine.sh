#!/usr/bin/env zsh
# Speech engine (whisper.cpp) releases: build beside the current one, swap in, and undo.
# Usage: engine.sh target | current | prepare REF | swap REF | commit | restore
set -uo pipefail
source "${0:A:h}/lib.sh"

ENGINE_URL="https://github.com/ggml-org/whisper.cpp.git"
BUILT="build-apple/whisper.xcframework"
REF_FILE="${FW:h}/.engine-ref"
# Exists only between `swap` and `commit`. Holds the old ref, or nothing if no engine was installed.
UNDO_FILE="$REF_FILE.previous"

require_ref() {
    [[ "${1:-}" == v<->.<->.<-> ]] || die "Expected a whisper.cpp release tag such as v1.9.6, got '${1:-}'."
}

target() {
    if [[ -n "${WHISPER_REF:-}" ]]; then
        require_ref "$WHISPER_REF"
        print -r -- "$WHISPER_REF"
        return 0
    fi
    local refs newest
    refs="$(git ls-remote --tags --refs "$ENGINE_URL")" ||
        die "Could not look up whisper.cpp releases. Check the network connection."
    newest="$(print -r -- "$refs" | sed -nE 's#.*refs/tags/(v[0-9]+\.[0-9]+\.[0-9]+)$#\1#p' | sort -V | tail -1)"
    [[ -n "$newest" ]] || die "Could not find a whisper.cpp release."
    print -r -- "$newest"
}

current() {
    if [[ -d "$FW" && -s "$REF_FILE" ]]; then cat "$REF_FILE"; else print unknown; fi
}

build_framework() { (cd "$1" && ./build-xcframework.sh); }

prepare() {
    require_ref "${1:-}"
    local final="$DEPS_DIR/whisper.cpp-$1" log="$STATE_DIR/engine-build.log"
    local partial="$final.partial"
    if [[ -d "$final/$BUILT" ]]; then
        log_ok "whisper.cpp $1 is already built."
        return 0
    fi
    mkdir -p "$DEPS_DIR" "$STATE_DIR"
    rm -rf "$partial"
    log_info "Building whisper.cpp $1 (several minutes). Log: $log"
    with_progress engine-download "" git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$1" "$ENGINE_URL" "$partial" ||
        die "Could not download whisper.cpp $1."
    if ! with_progress engine-build "$log" build_framework "$partial" ||
        [[ ! -d "$partial/$BUILT/macos-arm64_x86_64" ]]; then
        tail -20 "$log" >&2
        die "whisper.cpp $1 did not build. The current engine is unchanged. Log: $log"
    fi
    # Renamed only once complete, so an interrupted build is never mistaken for a finished one.
    rm -rf "$final"
    mv "$partial" "$final"
    log_ok "Built whisper.cpp $1."
}

swap() {
    require_ref "${1:-}"
    local new="$DEPS_DIR/whisper.cpp-$1/$BUILT"
    [[ -d "$new" ]] || die "whisper.cpp $1 is not built. Run: engine.sh prepare $1"
    # Undo an interrupted swap first, so the saved copy is always the last good engine.
    restore
    mkdir -p "${FW:h}"
    rm -rf "$FW.previous"
    # The undo file comes first: from here on, `restore` can recover from any interruption.
    if [[ -d "$FW" ]]; then
        current >| "$UNDO_FILE"
        mv "$FW" "$FW.previous"
    else
        : >| "$UNDO_FILE"
    fi
    cp -Rc "$new" "$FW"
    print -r -- "$1" >| "$REF_FILE"
}

restore() {
    [[ -e "$UNDO_FILE" ]] || return 0
    local old="$(<"$UNDO_FILE")"
    if [[ -z "$old" ]]; then
        rm -rf "$FW"
    elif [[ -d "$FW.previous" ]]; then
        rm -rf "$FW"
        mv "$FW.previous" "$FW"
    fi
    if [[ -z "$old" || "$old" == unknown ]]; then
        rm -f "$REF_FILE"
    else
        print -r -- "$old" >| "$REF_FILE"
    fi
    rm -f "$UNDO_FILE"
}

commit() {
    rm -f "$UNDO_FILE"
    rm -rf "$FW.previous"
    local ref="$(current)" dir
    [[ "$ref" == unknown ]] && return 0
    for dir in "$DEPS_DIR"/whisper.cpp-v<->.<->.<->{,.partial}(N/); do
        [[ "${dir:t}" == "whisper.cpp-$ref" ]] || rm -rf "$dir"
    done
}

case "${1:-}" in
    target|current|prepare|swap|commit|restore) "$@" ;;
    *) die "Usage: engine.sh target | current | prepare REF | swap REF | commit | restore" ;;
esac
