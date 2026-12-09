#!/bin/sh
# `make release`: test, build from scratch, package, sign and publish the version in
# Resources/Info.plist as a GitHub release (tag v<version>, assets Lite-<version>.tgz and .sig).
# Bump the version first (Info.plist and LiteInfo.version; a test checks they match), commit and push.
set -eu
cd "$(dirname "$0")/.."

fail() { echo "release: $*" >&2; exit 1; }

VERSION=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
TAG="v$VERSION"
ARCHIVE="build/Lite-$VERSION.tgz"

[ "$(git branch --show-current)" = main ] || fail "not on main"
[ -z "$(git status --porcelain)" ] || fail "uncommitted changes"
git fetch -q origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "main isn't the same as origin/main (push first)"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && fail "tag $TAG already exists"
gh release view "$TAG" >/dev/null 2>&1 && fail "release $TAG already exists"

# The Keychain key must be the one built into Lite, or installed copies would refuse the update.
PUBLIC_KEY=$(swift scripts/release-key.swift public-key)
grep -qF "\"$PUBLIC_KEY\"" Sources/TermCore/Update.swift || fail "the Keychain's signing key isn't UpdateSignature.publicKey"

# Releases must carry the stable signature, or every update would lose users' privacy permissions.
scripts/signing-cert.sh check || fail "releases are signed with \"Lite Signing\""

make test
make clean
make
codesign -dvv build/Lite.app 2>&1 | grep -qx 'Authority=Lite Signing' || fail "build/Lite.app isn't signed with \"Lite Signing\""
(cd build && COPYFILE_DISABLE=1 tar -czf "Lite-$VERSION.tgz" Lite.app)
swift scripts/release-key.swift sign "$ARCHIVE" >/dev/null

NOTES=$(mktemp -t lite-release-notes)
trap 'rm -f "$NOTES"' EXIT
cat > "$NOTES" <<NOTES
What's new in $VERSION.
NOTES
${EDITOR:-vi} "$NOTES"

echo
echo "Ready to publish $TAG with $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1 | tr -d ' ')) and its signature."
printf "Publish? [y/N] "
read -r answer
[ "$answer" = y ] || [ "$answer" = Y ] || fail "cancelled"

git tag -a "$TAG" -m "Lite $VERSION"
git push -q origin "$TAG"
gh release create "$TAG" "$ARCHIVE" "$ARCHIVE.sig" --title "$TAG" --notes-file "$NOTES" --verify-tag
