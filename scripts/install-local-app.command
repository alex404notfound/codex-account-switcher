#!/bin/zsh
# Double-click this file in Finder after building the local app. Installation
# takes place with the Mac user's authorization, not in the build sandbox.
set -euo pipefail

PROJECT_DIR=${0:A:h:h}
SOURCE="$PROJECT_DIR/.build/arm64-apple-macosx/release/Codex Account Switcher.app"
DESTINATION="/Applications/Codex Account Switcher.app"
BINARY="/Contents/MacOS/CodexAccountSwitcher"

verify_app() {
    [[ -x "$1$BINARY" ]] || return 1
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist")" == "com.liuzhao.codex-account-switcher" ]] || return 1
    /usr/bin/codesign --verify --deep --strict "$1"
}

if ! verify_app "$SOURCE"; then
    print -u2 "The locally built app is missing or invalid: $SOURCE"
    exit 1
fi
if [[ ${1:-} == "--check" ]]; then
    print "Verified: $SOURCE"
    exit 0
fi

print "Installing the verified local Codex Account Switcher build."
print "This updates only the switcher. Your Codex Desktop app, chats, and saved account data are not changed."
read -r "reply?Replace the installed switcher in /Applications? [y/N] "
[[ "$reply" == [yY] || "$reply" == [yY][eE][sS] ]] || exit 0

STAGE="/Applications/.CodexAccountSwitcher-stage-$(uuidgen).app"
BACKUP_DIR="$PROJECT_DIR/.build/local-installer/backups"
mkdir -p "$BACKUP_DIR"
BACKUP="$BACKUP_DIR/Codex Account Switcher-$(date +%Y%m%d-%H%M%S)-$(uuidgen).app"
had_original=0
installed=0

cleanup() {
    # Roll back if the original was moved but the replacement did not complete.
    if [[ "$installed" == 0 && "$had_original" == 1 && ! -e "$DESTINATION" && -e "$BACKUP" ]]; then
        mv "$BACKUP" "$DESTINATION" || print -u2 "Restore the backup at $BACKUP manually."
    fi
    if [[ -e "$STAGE" ]]; then
        rm -rf "$STAGE"
    fi
}
trap cleanup EXIT

/usr/bin/ditto "$SOURCE" "$STAGE"
verify_app "$STAGE"

# Quit the switcher only, not the Codex Desktop app. Never force-kill it.
process_pattern='/Codex Account Switcher\.app/Contents/MacOS/CodexAccountSwitcher'
if /usr/bin/pgrep -f "$process_pattern" >/dev/null; then
    /usr/bin/osascript -e 'tell application id "com.liuzhao.codex-account-switcher" to quit' || true
    for attempt in {1..15}; do
        if ! /usr/bin/pgrep -f "$process_pattern" >/dev/null; then break; fi
        sleep 1
    done
    if /usr/bin/pgrep -f "$process_pattern" >/dev/null; then
        print -u2 "Please quit Codex Account Switcher from its menu bar and run this installer again."
        exit 1
    fi
fi

if [[ -e "$DESTINATION" ]]; then
    verify_app "$DESTINATION"
    had_original=1
    mv "$DESTINATION" "$BACKUP"
fi
mv "$STAGE" "$DESTINATION"

if ! verify_app "$DESTINATION" || ! /usr/bin/cmp -s "$SOURCE$BINARY" "$DESTINATION$BINARY"; then
    mv "$DESTINATION" "$BACKUP_DIR/failed-$(uuidgen).app"
    print -u2 "Installed bundle verification failed; restoring the previous app."
    exit 1
fi
installed=1

/usr/bin/open "$DESTINATION"
print "Installed and verified the new Codex Account Switcher."
if [[ "$had_original" == 1 ]]; then print "Previous app preserved at: $BACKUP"; fi
print "Open the menu bar switcher → Shared Local Chats."
