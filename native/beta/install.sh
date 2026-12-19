#!/bin/bash
# Install or update the Omni internal beta from this package folder.
# Usage: ./install.sh [--adopt-existing-store] [--reinstall]
set -euo pipefail
umask 077
unset OMNI_NATIVE_HOME

PKG="$(cd "$(dirname "$0")" && pwd -P)"
SUPPORT="$HOME/Library/Application Support/OmniNative"
BETA="$SUPPORT/Beta"
STATE_FILE="$BETA/state"
CORE_ROOT="$SUPPORT/Core"
STORE_HOME="$HOME/.omni-native"
APP="$HOME/Applications/Omni Beta.app"
PREVIOUS_APP="$BETA/previous/Omni Beta.app"

die() { echo "install: $*" >&2; exit 1; }
state() { [ -f "$STATE_FILE" ] && sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1 || true; }
file_sha() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
manifest() { plutil -extract "$1" raw -o - "$PKG/manifest.json" 2>/dev/null || die "manifest.json lacks $1."; }

adopt=no
reinstall=no
for arg in "$@"; do
    case "$arg" in
        --adopt-existing-store) adopt=yes ;;
        --reinstall) reinstall=yes ;;
        *) die "Unknown option $arg" ;;
    esac
done

[ "$(uname -s)" = "Darwin" ] || die "This beta runs on macOS only."
[ "$(uname -m)" = "arm64" ] || die "This beta was tested on Apple silicon (arm64) only."

echo "Checking the package…"
(cd "$PKG" && shasum -a 256 -c -s SHA256SUMS) || die "The package is damaged or was changed. Download it again."
version="$(manifest version)"
digest="$(manifest core.sha256)"
[ "$(file_sha "$PKG/omni-core")" = "$digest" ] || die "omni-core does not match manifest.json."
[ -d "$PKG/Omni Beta.app" ] || die "Omni Beta.app is missing from the package."

current="$(state version)"
current_core="$(state core)"
if [ -n "$current" ] && [ "$current" = "$version" ] && [ "$reinstall" = no ]; then
    echo "Beta $version is already installed. Use --reinstall to copy it again."
    exit 0
fi
if [ -z "$current" ] && [ -s "$STORE_HOME/core.sqlite3" ] && [ "$adopt" = no ]; then
    die "Found an existing Omni Core store in $STORE_HOME that this beta did not create.
The beta would upgrade it in place. Quit any other Omni app and rerun with --adopt-existing-store.
A verified backup is taken first."
fi
if pgrep -f "$APP/Contents/MacOS/" > /dev/null 2>&1; then
    die "Quit Omni Beta first."
fi

# Stop the Core that serves ~/.omni-native, whichever build it is, and back up its store.
"$PKG/omni-beta" stop-for-install "$PKG/omni-core"
backup="$("$PKG/omni-beta" backup-for-install "before-$version")"
if [ -n "$backup" ]; then echo "Backed up the Core store to $backup"; fi

echo "Installing Core $(printf '%s' "$digest" | cut -c 1-12)…"
dest="$CORE_ROOT/$digest"
if [ -f "$dest/omni-core" ]; then
    [ "$(file_sha "$dest/omni-core")" = "$digest" ] || die "$dest/omni-core exists but does not match. Remove that folder and retry."
else
    mkdir -p "$dest"
    cp "$PKG/omni-core" "$dest/omni-core.partial"
    chmod 500 "$dest/omni-core.partial"
    [ "$(file_sha "$dest/omni-core.partial")" = "$digest" ] || die "Copying Core failed."
    mv "$dest/omni-core.partial" "$dest/omni-core"
fi

mkdir -p "$BETA"
# Every Core this beta installed, so uninstall can remove them all.
grep -qx "$digest" "$BETA/cores" 2>/dev/null || echo "$digest" >> "$BETA/cores"

echo "Installing the app to $APP…"
mkdir -p "$HOME/Applications"
previous_version="$(state previous_version)"
previous_core="$(state previous_core)"
if [ -d "$APP" ]; then
    if [ -n "$current" ] && [ "$current" != "$version" ]; then
        # Keep exactly one earlier app for rollback.
        if [ -d "$PREVIOUS_APP" ]; then rm -r "$PREVIOUS_APP"; fi
        mkdir -p "$BETA/previous"
        mv "$APP" "$PREVIOUS_APP"
        previous_version="$current"
        previous_core="$current_core"
    else
        rm -r "$APP"
    fi
fi
ditto "$PKG/Omni Beta.app" "$APP"

cp "$PKG/omni-beta" "$BETA/omni-beta.partial"
chmod 755 "$BETA/omni-beta.partial"
mv "$BETA/omni-beta.partial" "$BETA/omni-beta"
cp "$PKG/README.md" "$BETA/README.md"

if [ -z "$backup" ] && [ -n "$current" ] && [ "$current" = "$version" ]; then backup="$(state last_backup)"; fi
tmp="$STATE_FILE.tmp.$$"
printf 'version=%s\ncore=%s\nprevious_version=%s\nprevious_core=%s\nlast_backup=%s\n' \
    "$version" "$digest" "$previous_version" "$previous_core" "$backup" > "$tmp"
mv -f "$tmp" "$STATE_FILE"

echo
echo "Omni Beta $version is installed."
echo "Start it from Terminal, where your codex, claude or agy CLIs are on PATH:"
echo "  \"$BETA/omni-beta\" start"
if [ -n "$previous_version" ]; then echo "Roll back to $previous_version with: \"$BETA/omni-beta\" rollback"; fi
