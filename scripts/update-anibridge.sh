#!/usr/bin/env bash
# Moves services/anibridge.json to AniBridge's newest release (vX.Y.Z on
# GitHub; not beta/develop tags), pinned by the digest GHCR serves for that
# tag. Prints a commit message, or nothing when it's already current. Needs
# curl and jq.
set -euo pipefail
shopt -s inherit_errexit

cd "$(dirname "$0")/.."
PIN=services/anibridge.json
REPO=anibridge/anibridge

tag=$(curl -fsS --retry 3 "https://api.github.com/repos/$REPO/releases/latest" | jq -r .tag_name)
if [[ ! $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: unexpected latest release tag from GitHub: '$tag'" >&2
  exit 1
fi
# An anonymous pull token, then the digest of the tag's manifest (index).
token=$(curl -fsS --retry 3 "https://ghcr.io/token?scope=repository:$REPO:pull" | jq -r .token)
digest=$(curl -fsS --retry 3 -I -o /dev/null -w '%header{docker-content-digest}' \
  -H "Authorization: Bearer $token" \
  -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
  "https://ghcr.io/v2/$REPO/manifests/$tag")
if [[ ! $digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "ERROR: unexpected digest from GHCR for $tag: '$digest'" >&2
  exit 1
fi
image="ghcr.io/$REPO:$tag@$digest"
[ "$image" = "$(jq -r .image "$PIN")" ] && exit 0

jq -n --arg image "$image" '{image: $image}' >"$PIN.tmp"
mv "$PIN.tmp" "$PIN"
echo "AniBridge $tag"
