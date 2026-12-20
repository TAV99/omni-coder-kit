#!/bin/bash
# Install or update the Omni internal beta from this package folder.
# Usage: ./install.sh [--adopt-existing-store] [--reinstall]
# The app's update button runs --check, then --after-app-exit PID --open after it quits.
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

last_error=""
die() { last_error="$*"; echo "install: $*" >&2; exit 1; }
state() { [ -f "$STATE_FILE" ] && sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1 || true; }
file_sha() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
manifest() { plutil -extract "$1" raw -o - "$PKG/manifest.json" 2>/dev/null || die "manifest.json lacks $1."; }

require_developer_id=no
adopt=no
reinstall=no
check_only=no
open_after=no
app_pid=""
while [ $# -gt 0 ]; do
    case "$1" in
        --require-developer-id) require_developer_id=yes ;;
        --adopt-existing-store) adopt=yes ;;
        --reinstall) reinstall=yes ;;
        --check) check_only=yes ;;
        --open) open_after=yes ;;
        --after-app-exit)
            shift
            case "${1:-}" in ''|*[!0-9]*) die "--after-app-exit needs a process ID." ;; esac
            app_pid="$1" ;;
        *) die "Unknown option $1" ;;
    esac
    shift
done

finish() {
    # With --open: report a failure to the app and open whichever app is installed.
    local rc=$?
    rm -f "${tool_out:-}" "${tool_err:-}"
    [ "$open_after" = yes ] || return 0
    if [ "$rc" -ne 0 ]; then
        if [ ! -d "$APP" ] && [ -d "$PREVIOUS_APP" ]; then mv "$PREVIOUS_APP" "$APP" || true; fi
        mkdir -p "$BETA"
        printf '%s\n' "${last_error:-The update stopped unexpectedly.}" > "$BETA/update-error" || true
    fi
    if [ -d "$APP" ]; then open "$APP" || true; fi
}
trap finish EXIT
tool_out="$(mktemp "${TMPDIR:-/tmp}/omni-install.XXXXXX")"
tool_err="$(mktemp "${TMPDIR:-/tmp}/omni-install.XXXXXX")"
tool() {
    # Run a package omni-beta command; its output lands in $tool_out, its error becomes ours.
    "$PKG/omni-beta" "$@" > "$tool_out" 2> "$tool_err" || die "$(sed 's/^omni-beta: //' "$tool_err")"
}

[ "$(uname -s)" = "Darwin" ] || die "This beta runs on macOS only."
[ "$(uname -m)" = "arm64" ] || die "This beta was tested on Apple silicon (arm64) only."

echo "Checking the package…"
(cd "$PKG" && shasum -a 256 -c -s SHA256SUMS) || die "The package is damaged or was changed. Download it again."
if [ "$(manifest signature)" = developer-id ]; then
    for item in "$PKG/Omni Beta.app" "$PKG/omni-core"; do
        /usr/bin/codesign --verify --strict "$item" || die "Invalid code signature."
        /usr/sbin/spctl --assess --type execute "$item" || die "Gatekeeper refused this package."
    done
elif [ "$require_developer_id" = yes ]; then
    die "Homebrew requires the notarized Developer ID package."
elif xattr -p com.apple.quarantine "$PKG/omni-core" > /dev/null 2>&1; then
    # A browser download. The package is not signed by Apple, so macOS would block Core and the app.
    quarantined="This downloaded package is quarantined. Run install.sh from Terminal."
    [ "$check_only" = no ] || die "$quarantined"
    echo
    echo "This beta is not signed or notarized by Apple, so macOS quarantined the download."
    echo "Install it only if you received it from the beta owner. The files above match their checksums."
    printf 'Remove the quarantine from this package folder and continue? Type yes: '
    answer=""
    read -r answer < /dev/tty 2> /dev/null || die "$quarantined"
    [ "$answer" = yes ] || die "Stopped. Nothing was installed."
    xattr -dr com.apple.quarantine "$PKG"
fi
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
if [ "$check_only" = yes ]; then
    tool idle-for-install "$PKG/omni-core"
    echo "Ready to install $version."
    exit 0
fi
if [ -n "$app_pid" ]; then
    for i in $(seq 1 120); do
        kill -0 "$app_pid" 2> /dev/null || break
        sleep 0.5
    done
    kill -0 "$app_pid" 2> /dev/null && die "Omni Beta did not quit within a minute."
fi
if pgrep -f "$APP/Contents/MacOS/" > /dev/null 2>&1; then
    die "Quit Omni Beta first."
fi

# Stop the Core that serves ~/.omni-native, whichever build it is, and back up its store.
tool stop-for-install "$PKG/omni-core"
tool backup-for-install "before-$version"
backup="$(cat "$tool_out")"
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

# Keep the toolchain with its Core so rollback also restores the compiler.
if [ ! -d "$dest/tools" ]; then
    stage="$(mktemp -d "$dest/tools.XXXXXX")"
    ditto "$PKG/tools" "$stage"
    mv "$stage" "$dest/tools"
fi
(cd "$dest" && grep '  tools/' "$PKG/SHA256SUMS" | shasum -a 256 -c -s) ||
    die "The installed TypeScript tools are damaged. Remove $dest/tools and retry."

mkdir -p "$BETA"
# Every Core this beta installed, so uninstall can remove them all.
grep -qx "$digest" "$BETA/cores" 2>/dev/null || echo "$digest" >> "$BETA/cores"

echo "Installing the app to ${APP}…"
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

rm -f "$BETA/update-error"
echo
echo "Omni Beta $version is installed."
# Start Core with the PATH of the last Terminal start, or with this Terminal's PATH on a first install,
# so it finds the codex, claude or agy CLIs. The app cannot connect until Core runs.
"$BETA/omni-beta" restart-after-update || die "Installed, but Core did not start. Run: \"$BETA/omni-beta\" start"
echo "After a restart of your Mac, start Core again with: \"$BETA/omni-beta\" start"
if [ -n "$previous_version" ]; then echo "Roll back to $previous_version with: \"$BETA/omni-beta\" rollback"; fi
# With --open, the exit handler opens the app.
if [ "$open_after" = no ]; then open "$APP"; fi
