#!/bin/bash
# Publishes a notarized app zip as a GitHub release that AppUpdater will offer.
#
# Usage:
#   tools/publish-release.sh --tag vX.Y.Z --zip build/App.zip --notes NOTES.md \
#       --feed-repo owner/name [--source-repo owner/name] [--title "App X.Y.Z"] \
#       [--asset-name App.zip] [--extra-asset FILE]...
#
#   --feed-repo    the public repository the updater reads (AppUpdater.Configuration.feedRepository)
#   --source-repo  optional second repository to publish to as well (for an app whose source is
#                  private, the feed is a separate public repo); its tag must already be pushed
#   --asset-name   the name the zip is uploaded as; must equal Configuration.assetName
#                  (default: the zip's file name)
#   --extra-asset  another file to attach to the same release; repeatable
#
# Refuses what the updater would reject, or that installed copies couldn't verify: a tag that isn't
# vX.Y.Z or doesn't match the app's CFBundleShortVersionString, a zip without a .app at its top
# level, a signature that isn't Developer ID, no stapled notarization ticket, or Gatekeeper
# rejecting the app. Needs the gh CLI, signed in. Never moves or deletes anything.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

TAG="" ZIP="" NOTES="" FEED_REPO="" SOURCE_REPO="" TITLE="" ASSET_NAME="" EXTRA=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --tag) TAG="${2:?}"; shift 2 ;;
        --zip) ZIP="${2:?}"; shift 2 ;;
        --notes) NOTES="${2:?}"; shift 2 ;;
        --feed-repo) FEED_REPO="${2:?}"; shift 2 ;;
        --source-repo) SOURCE_REPO="${2:?}"; shift 2 ;;
        --title) TITLE="${2:?}"; shift 2 ;;
        --asset-name) ASSET_NAME="${2:?}"; shift 2 ;;
        --extra-asset) EXTRA+=("${2:?}"); shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[[ -n "$TAG" && -n "$ZIP" && -n "$NOTES" && -n "$FEED_REPO" ]] || die "usage: --tag --zip --notes --feed-repo are required (see the top of this script)"
[[ "$TAG" =~ ^v[0-9]+(\.[0-9]+)*$ ]] || die "tag must look like vX.Y.Z"
[[ -f "$ZIP" ]] || die "$ZIP not found"
[[ -f "$NOTES" ]] || die "$NOTES not found"
for f in ${EXTRA[@]+"${EXTRA[@]}"}; do [[ -f "$f" ]] || die "$f not found"; done
ASSET_NAME="${ASSET_NAME:-$(basename "$ZIP")}"
VERSION="${TAG#v}"

CHECK=$(mktemp -d)
trap 'rm -rf "$CHECK"' EXIT
ditto -x -k "$ZIP" "$CHECK"
APP=$(find "$CHECK" -maxdepth 1 -name '*.app' -print -quit)
[[ -n "$APP" ]] || die "$ZIP has no .app at its top level"
NAME=$(basename "$APP" .app)

ZIP_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
[[ "$ZIP_VERSION" == "$VERSION" ]] || die "$ZIP contains $ZIP_VERSION, not $VERSION (stale build, or the tag is wrong)"

codesign --verify --strict --deep "$APP" || die "signature doesn't verify"
SIGNING=$(codesign -dvv "$APP" 2>&1)
grep -q "^Authority=Developer ID Application" <<<"$SIGNING" || die "not signed with Developer ID"
TEAM=$(sed -n 's/^TeamIdentifier=//p' <<<"$SIGNING")
xcrun stapler validate "$APP" >/dev/null || die "no stapled notarization ticket"
spctl --assess --type execute "$APP" || die "Gatekeeper rejects the app"

TITLE="${TITLE:-$NAME $VERSION}"
echo "$NAME $VERSION, team $TEAM, notarized. Publishing as $ASSET_NAME..."

# The zip is uploaded under the asset name the updater expects.
STAGE="$CHECK/upload"
mkdir -p "$STAGE"
cp "$ZIP" "$STAGE/$ASSET_NAME"

# Already there when an earlier run got this far and the feed's release then failed.
if [[ -n "$SOURCE_REPO" ]] && gh release view "$TAG" -R "$SOURCE_REPO" >/dev/null 2>&1; then
    echo "$SOURCE_REPO already has $TAG; leaving it as it is."
elif [[ -n "$SOURCE_REPO" ]]; then
    gh release create "$TAG" "$STAGE/$ASSET_NAME" ${EXTRA[@]+"${EXTRA[@]}"} -R "$SOURCE_REPO" --verify-tag \
        --title "$TITLE" --notes-file "$NOTES"
fi
gh release create "$TAG" "$STAGE/$ASSET_NAME" ${EXTRA[@]+"${EXTRA[@]}"} -R "$FEED_REPO" \
    --title "$TITLE" --notes-file "$NOTES"

echo "Published. The updater now offers $VERSION:"
echo "  https://github.com/$FEED_REPO/releases/tag/$TAG"
