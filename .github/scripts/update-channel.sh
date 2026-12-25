#!/usr/bin/env bash
# Points a rolling pre-release (beta-channel, relay-latest) at a new build, in place. The release is
# never deleted, so its download links keep working, and if an upload fails the next run (or running
# this one again) carries on from there.
# Usage: update-channel.sh <tag> <commit> <title> <notes> <file>...
set -euo pipefail
TAG="$1"; SHA="$2"; TITLE="$3"; NOTES="$4"; shift 4
REPO="${GITHUB_REPOSITORY:?}"
[ "$#" -gt 0 ] || { echo "::error::No files to publish to ${TAG}."; exit 1; }
for file in "$@"; do
  [ -s "$file" ] || { echo "::error::${file} is missing or empty; ${TAG} was left as it is."; exit 1; }
done

if ! gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release create "$TAG" "$@" -R "$REPO" --target "$SHA" --prerelease --latest=false --title "$TITLE" --notes "$NOTES"
  exit 0
fi

# One file at a time, each replaced within a moment. GitHub's uploads fail now and then: try again.
for file in "$@"; do
  for attempt in 1 2 3; do
    if gh release upload "$TAG" "$file" -R "$REPO" --clobber; then break; fi
    [ "$attempt" -lt 3 ] || { echo "::error::Could not upload ${file} to ${TAG}."; exit 1; }
    sleep $((attempt * ${RETRY_DELAY:-5}))
  done
done
gh release edit "$TAG" -R "$REPO" --prerelease --latest=false --title "$TITLE" --notes "$NOTES"
# The tag follows, so the source GitHub offers beside the files is the source they were built from.
gh api -X PATCH "repos/${REPO}/git/refs/tags/${TAG}" -f sha="$SHA" -F force=true >/dev/null \
  || echo "::warning::${TAG} has the new files, but its tag could not be moved to ${SHA}."
