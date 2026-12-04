#!/bin/bash
# Builds this fork and publishes it as a GitHub release of the fork, so both Macs can install it
# with "Check for Updates". Needs: gh (logged in), a remote named "fork", and the
# "DuoDisplay Local Signing" certificate (scripts/make-signing-cert.sh) – the updater only accepts
# updates signed with the same certificate as the running app.
#
#   scripts/publish-fork-release.sh "What changed"
#
# Versions: <upstream version>.0.<n>, e.g. 1.5.0.3 – numerically newer than upstream 1.5 and than
# every earlier fork build, and never clashing with an upstream tag.
set -euo pipefail
cd "$(dirname "$0")/.."

NOTES="${1:-Fork build}"
[[ -f "$HOME/Library/Keychains/duodisplay-signing.keychain-db" ]] \
    || { echo "✗ No signing certificate. Run scripts/make-signing-cert.sh first."; exit 1; }
git diff --quiet && git diff --cached --quiet || { echo "✗ Uncommitted changes – commit them first."; exit 1; }

FORK_URL="$(git remote get-url fork)"
REPO="$(gh repo view "$FORK_URL" --json nameWithOwner -q .nameWithOwner)"
BASE="$(git describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*' --exclude 'v*.*.*.*' | sed 's/^v//')"
LAST="$(gh release list --repo "$REPO" --limit 100 --json tagName -q '.[].tagName' \
        | grep -E "^v${BASE//./\\.}\.0\.[0-9]+$" | sed 's/.*\.//' | sort -n | tail -1 || true)"
N=$(( ${LAST:-0} + 1 ))
VERSION="$BASE.0.$N"
echo "▶︎ Publishing $VERSION to $REPO"

VERSION="$VERSION" BUILD_NUMBER="$(git rev-list --count HEAD)" UPDATE_REPO="$REPO" ./build.sh
SIG="$(codesign -dvv build/DuoDisplay.app 2>&1 || true)"   # not piped into grep -q: SIGPIPE + pipefail
[[ "$SIG" == *"Authority=DuoDisplay Local Signing"* ]] \
    || { echo "✗ build is not signed with DuoDisplay Local Signing"; exit 1; }

ZIP="build/DuoDisplay-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent build/DuoDisplay.app "$ZIP"

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
git tag -a "v$VERSION" -m "DuoDisplay $VERSION"
git push -q fork "$BRANCH" "v$VERSION"
gh release create "v$VERSION" "$ZIP" --repo "$REPO" --target "$BRANCH" \
    --title "DuoDisplay $VERSION" --notes "$NOTES"
echo "✓ Released $VERSION: https://github.com/$REPO/releases/tag/v$VERSION"
