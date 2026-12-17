#!/usr/bin/env bash
# Builds the site into dist/site/: a copy of site/ plus version.json, which
# names the release (scripts/deploy.sh checks it on the live site).
# Replace the copy with the real build when the project has one; keep
# dist/site/ and version.json.
#
#   RELEASE  the release's name (default: <UTC time>-<commit>, with -dirty
#            when the working tree has uncommitted changes)
set -euo pipefail

cd "$(dirname "$0")/.."

commit="$(git rev-parse --short=7 HEAD)"
if [[ -z "${RELEASE:-}" ]]; then
  RELEASE="$(date -u +%Y%m%dT%H%M%SZ)-$commit"
  if [[ -n "$(git status --porcelain -- site scripts/build.sh)" ]]; then
    RELEASE="$RELEASE-dirty"
  fi
fi
if [[ ! "$RELEASE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "error: RELEASE '$RELEASE' must be letters, digits, '.', '_' and '-'" >&2
  exit 2
fi

rm -rf dist/site
mkdir -p dist
cp -R site dist/site
printf '{"release": "%s", "commit": "%s", "built": "%s"}\n' \
  "$RELEASE" "$commit" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > dist/site/version.json
echo "built dist/site/ ($RELEASE)"
