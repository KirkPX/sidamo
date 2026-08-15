#!/bin/bash
# Build Sidamo here and install it on a remote Mac that has no Swift toolchain.
#
#   ./scripts/install-remote.sh <ssh-host>
#
# Nothing compiles on the remote machine, so it needs no Xcode Command Line
# Tools — only an ssh login. Useful for a headless/lid-shut Mac, which is
# exactly the machine Sidamo is for.
#
# This script refuses to ship a bundle the remote Mac cannot run: it compares
# CPU architecture and the binary's minimum macOS version against the target
# before copying anything.
#
# It deliberately does NOT touch ~/Applications on THIS machine — unlike
# build-app.sh, which replaces your local install.
set -euo pipefail
cd "$(dirname "$0")/.."

HOST="${1:-}"
if [ -z "$HOST" ]; then
    echo "usage: $(basename "$0") <ssh-host>" >&2
    exit 64
fi

APP=Sidamo
BUNDLE="build/$APP.app"

# ── 1. Build and assemble locally ────────────────────────────────────────────
swift build -c release

rm -rf build
mkdir -p "$BUNDLE/Contents/MacOS"
cp ".build/release/$APP" "$BUNDLE/Contents/MacOS/$APP"
cp Info.plist "$BUNDLE/Contents/"
codesign --force --sign - "$BUNDLE"

BINARY="$BUNDLE/Contents/MacOS/$APP"

# ── 2. Refuse to ship something the target cannot run ────────────────────────
LOCAL_ARCH=$(lipo -info "$BINARY" | awk '{print $NF}')
REMOTE_ARCH=$(ssh "$HOST" 'uname -m')
if [ "$LOCAL_ARCH" != "$REMOTE_ARCH" ]; then
    echo "abort: built for $LOCAL_ARCH but $HOST is $REMOTE_ARCH." >&2
    echo "       Build on a machine of the same architecture, or make the" >&2
    echo "       binary universal with lipo." >&2
    exit 1
fi

MIN_OS=$(vtool -show-build-version "$BINARY" | awk '/minos/ {print $2}')
REMOTE_OS=$(ssh "$HOST" 'sw_vers -productVersion')
OLDEST=$(printf '%s\n%s\n' "$MIN_OS" "$REMOTE_OS" | sort -V | head -1)
if [ "$OLDEST" != "$MIN_OS" ]; then
    echo "abort: binary needs macOS $MIN_OS but $HOST runs $REMOTE_OS." >&2
    exit 1
fi

echo "target ok: $HOST is $REMOTE_ARCH on macOS $REMOTE_OS (binary needs $MIN_OS)"

# ── 3. Ship it ───────────────────────────────────────────────────────────────
# Copy to a staging path first, then move into place, so a dropped connection
# never leaves a half-written bundle in ~/Applications.
ssh "$HOST" "mkdir -p ~/Applications ~/.sidamo-staging && rm -rf ~/.sidamo-staging/$APP.app"
scp -q -r "$BUNDLE" "$HOST:~/.sidamo-staging/$APP.app"
ssh "$HOST" "
set -e
pkill -x '$APP' 2>/dev/null || true
rm -rf ~/Applications/$APP.app
mv ~/.sidamo-staging/$APP.app ~/Applications/$APP.app
rmdir ~/.sidamo-staging 2>/dev/null || true
"

# ── 4. Verify what actually landed ───────────────────────────────────────────
# scp does not set com.apple.quarantine, which is why an ad-hoc signed bundle
# launches here when the same bundle downloaded from a browser would not.
ssh "$HOST" "
codesign -v ~/Applications/$APP.app 2>&1 && echo 'signature: valid'
if xattr ~/Applications/$APP.app 2>/dev/null | grep -q com.apple.quarantine; then
    echo 'warning: bundle is quarantined — run: xattr -dr com.apple.quarantine ~/Applications/$APP.app'
else
    echo 'quarantine: none'
fi
echo \"cli: \$(~/Applications/$APP.app/Contents/MacOS/$APP --status)\"
"

cat <<EOF

Installed ~/Applications/$APP.app on $HOST.

Launch the menu bar app:  ssh $HOST 'open ~/Applications/$APP.app'

To toggle over ssh, $HOST needs the one-time sudoers rule. The first-run admin
dialog cannot appear in an ssh session, so install the rule from a terminal on
$HOST instead — see "Installing the sudoers rule without the dialog" in
README.md, or run:

    ssh -t $HOST '~/Applications/$APP.app/Contents/MacOS/$APP --sudoers-script | sudo sh'
EOF
