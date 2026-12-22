#!/usr/bin/env bash
# Packaged with strict mode and runtimeEnv by anibridge.nix.
: "${anibridgePort?}" "${secretsDir?}"
readyz=http://127.0.0.1:$anibridgePort/readyz

# check_expiry FILE: the JWT's exp claim is more than 30 days away
check_expiry() {
  local exp days
  exp=$(jq -Rr 'split(".")[1] | gsub("-"; "+") | gsub("_"; "/")
    | . + ("=" * ((4 - length % 4) % 4)) | @base64d | fromjson | .exp' "$1" 2>/dev/null) || exp=
  if ! [[ $exp =~ ^[0-9]+$ ]]; then
    echo "The AniList token isn't a JWT with an expiry date: is it the client secret? See docs/GUIDE.md"
    return 1
  fi
  days=$(( (exp - $(date +%s)) / 86400 ))
  if [ "$days" -lt 30 ]; then
    echo "The AniList token expires on $(date -d "@$exp" +%F) ($days days): renew it (docs/GUIDE.md, AniList sync)"
    return 1
  fi
  echo "The AniList token expires on $(date -d "@$exp" +%F) ($days days)."
}

# check_viewer HTTP_CODE BODY_FILE: AniList's answer to { Viewer { name } }
check_viewer() {
  local user
  user=$(jq -r '.data.Viewer.name // empty' "$2" 2>/dev/null) || user=
  if [ "$1" = 200 ] && [ -n "$user" ]; then
    echo "AniList token works (user $user)."
  elif [ "$1" = 400 ] || [ "$1" = 401 ]; then
    echo "AniList rejected the token in ${secretsDir}/anilist/token: renew it (docs/GUIDE.md, AniList sync)"
    return 1
  else
    echo "Couldn't check the AniList token: AniList answered HTTP $1"
    return 1
  fi
}

# sync_failed URL: AniBridge runs, but a profile failed to start
sync_failed() {
  curl -s --max-time 10 "$1" | jq -e '.scheduler_running and .profiles.failed > 0' >/dev/null
}

case ${1:-} in
  --expiry) check_expiry "$2"; exit ;;
  --viewer) check_viewer "$2" "$3"; exit ;;
  --sync-failed) sync_failed "$2"; exit ;;
esac

status=0
umask 077
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
token=${secretsDir}/anilist/token
jq -Rrj '"Authorization: Bearer " + sub("\\s+$"; "") + "\n"' "$token" > "$tmp/auth"
code=$(curl -s --max-time 30 --retry 3 -o "$tmp/viewer" -w '%{http_code}' -H @"$tmp/auth" \
  -H "Content-Type: application/json" -d '{"query":"{ Viewer { name } }"}' \
  https://graphql.anilist.co) || true
check_viewer "${code:-000}" "$tmp/viewer" || status=1
check_expiry "$token" || status=1

if sync_failed "$readyz"; then
  echo "AniBridge isn't syncing (a profile failed to start); restarting it."
  systemctl restart anibridge-config.service docker-anibridge.service
  for _ in $(seq 60); do
    curl -s --max-time 10 "$readyz" | jq -e '.ready' >/dev/null 2>&1 && break
    sleep 5
  done
  if curl -s --max-time 10 "$readyz" | jq -e '.ready' >/dev/null 2>&1; then
    echo "AniBridge is syncing again."
  else
    echo "AniBridge still isn't syncing after a restart: journalctl -u docker-anibridge"
    status=1
  fi
fi
exit "$status"
