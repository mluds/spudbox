#!/usr/bin/env bash
# Moves services/anibridge.json to AniBridge's newest v2.x.y image tag on
# GHCR (not beta/develop tags), pinned by its digest. A new major version
# changes the config format: moving to it is a change by hand. Prints a
# commit message, or nothing when it's already current. Needs curl and jq.
set -euo pipefail
shopt -s inherit_errexit

cd "$(dirname "$0")/.."
PIN=services/anibridge.json
REPO=anibridge/anibridge
MAJOR=2

# An anonymous pull token (GHCR, not GitHub's API: no hourly rate limit
# shared with other jobs on the runner's address).
token=$(curl -fsS --retry 3 "https://ghcr.io/token?scope=repository:$REPO:pull" | jq -r .token)
auth=(-H "Authorization: Bearer $token")
tag=$(curl -fsS --retry 3 "${auth[@]}" "https://ghcr.io/v2/$REPO/tags/list?n=10000" |
  jq -r --arg major "$MAJOR" '[.tags[] | select(test("^v" + $major + "\\.[0-9]+\\.[0-9]+$"))]
    | sort_by(ltrimstr("v") | split(".") | map(tonumber)) | last // empty')
if [[ ! $tag =~ ^v$MAJOR\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: no v$MAJOR.x.y tag found on GHCR: '$tag'" >&2
  exit 1
fi
digest=$(curl -fsS --retry 3 -I -o /dev/null -w '%header{docker-content-digest}' "${auth[@]}" \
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
