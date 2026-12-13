#!/usr/bin/env bash
# Moves services/claude-desktop.json to the newest Claude Desktop in
# Anthropic's apt repository: its version and the SRI hash of its amd64
# .deb, once the download matches the SHA-256 the repository lists. Prints a
# commit message, or nothing when it's already current. Needs curl, jq,
# sort -V and nix. Run daily by scripts/update.sh.
set -euo pipefail
shopt -s inherit_errexit

cd "$(dirname "$0")/.."
PIN=services/claude-desktop.json
REPO=https://downloads.claude.ai/claude-desktop/apt/stable

index=$(curl -fsS --retry 3 "$REPO/dists/stable/main/binary-amd64/Packages")
# "version sha256 filename" for each claude-desktop entry, newest last
newest=$(awk '
  /^Package: / { pkg = $2 }
  /^Version: / { ver = $2 }
  /^Filename: / { file = $2 }
  /^SHA256: / { sha = $2 }
  /^$/ { if (pkg == "claude-desktop") print ver, sha, file; pkg = "" }
  END { if (pkg == "claude-desktop") print ver, sha, file }
' <<<"$index" | sort -V | tail -n 1)
read -r version sha256 filename <<<"$newest"
current=$(jq -r .version "$PIN")
if [[ ! $version =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
  echo "ERROR: unexpected version in the apt index: '$version'" >&2
  exit 1
fi
[ "$version" = "$current" ] && exit 0
[ "$filename" = "pool/main/c/claude-desktop/claude-desktop_${version}_amd64.deb" ] || {
  echo "ERROR: the index lists '$filename'; services/claude-desktop.nix builds the URL differently" >&2
  exit 1
}

fetched=$(nix --extra-experimental-features nix-command store prefetch-file --json "$REPO/$filename")
sha256sum -c --quiet <<<"$sha256  $(jq -r .storePath <<<"$fetched")" >&2
jq -n --arg version "$version" --arg hash "$(jq -r .hash <<<"$fetched")" \
  '{version: $version, hash: $hash}' >"$PIN.tmp"
mv "$PIN.tmp" "$PIN"
echo "Claude Desktop $version"
