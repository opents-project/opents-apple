#!/bin/bash
# Reuse the macOS Debug build so checks exercise the same models as the app.
set -euo pipefail
cd "$(dirname "$0")/.."
products="$PWD/build/Xcode/Build/Products/Debug"
library="$products/OpenTS.app/Contents/MacOS"
if [[ ! -f "$library/OpenTS.debug.dylib" ]]; then
    echo 'Build OpenTS-macOS in Debug with -derivedDataPath build/Xcode first.' >&2
    exit 1
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/opents-ui.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
for name in RoomSearch QualityHistory MemberPlaybackVolume TalkGroupHistory IntercomNotification TalkGroups ChatState WorkspaceRecovery ConnectionPresence PermissionsState ServerLog BookmarkConnection PokeInbox ServerInvite RoomCapture TalkShortcut MacBackgroundPlayback SoundPack; do
    source="tests/${name}Check.swift"
    echo "Checking $name"
    # Most checks also run standalone with a subset of the application sources.
    if ! grep -q '^@testable import OpenTS$' "$source"; then
        { echo '@testable import OpenTS'; cat "$source"; } > "$scratch/$name.swift"
        source="$scratch/$name.swift"
    fi
    xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos14" \
        -I build/headers -I "$products" -F "$products" \
        -Xlinker -rpath -Xlinker "$library" -Xlinker -rpath -Xlinker "$products" \
        -module-cache-path build/checks/ModuleCache "$library/OpenTS.debug.dylib" \
        "$source" -o "$scratch/$name"
    case "$name" in
        ChatState) "$scratch/$name" write "$scratch/chat"
                   "$scratch/$name" read "$scratch/chat" ;;
        WorkspaceRecovery) mkdir -p "$scratch/home"
                           CFFIXED_USER_HOME="$scratch/home" "$scratch/$name" ;;
        BookmarkConnection) "$scratch/$name" --without-keychain ;;
        *) "$scratch/$name" ;;
    esac
done
