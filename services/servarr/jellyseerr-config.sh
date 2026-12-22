#!/usr/bin/env bash
# Packaged with strict mode and shell variables by jellyseerr.nix.
: "${jellyseerrPort?}" "${secretsDir?}" "${radarr?}" "${sonarr?}" "${settingsFile?}"
: "${plexSettings?}" "${pushover?}"
umask 077
BASE="http://localhost:$jellyseerrPort/api/v1"
# Secrets reach curl and jq through files, never as arguments, which any
# local user could read from /proc/<pid>/cmdline.
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# api METHOD PATH [curl args...]: authenticated with the API key, or
# with the session cookie before setup has created a key.
api() {
  local method=$1 path=$2
  shift 2
  curl -s -X "$method" "$BASE/$path" -H 'Content-Type: application/json' \
    -H @"$TMP/key" -b "$TMP/cookies" "$@"
}
touch "$TMP/key" "$TMP/cookies"

echo "Waiting for Jellyseerr to start..."
wait-for-http "$BASE/settings/public"

# First run: sign in with the Plex token (which creates the API key),
# finish the setup wizard and add Radarr and Sonarr.
FRESH=false
if [ "$(api GET settings/public | jq -r '.initialized')" != true ]; then
  FRESH=true
  echo "Authenticating with Plex..."
  jq -n --rawfile token "${secretsDir}/plex/token" '{authToken: ($token | rtrimstr("\n"))}' \
    | api POST auth/plex -c "$TMP/cookies" -d @- >/dev/null

  echo "Marking setup as complete..."
  api POST settings/initialize >/dev/null

  # add_arr BODY APP: POST BODY with its apiKey set to APP's secret.
  add_arr() {
    jq -n --argjson body "$1" --rawfile key "${secretsDir}/$2/api-key" \
      '$body + {apiKey: ($key | rtrimstr("\n"))}' \
      | api POST "settings/$2" -d @- >/dev/null
  }
  echo "Adding Radarr..."
  add_arr "$radarr" radarr
  echo "Adding Sonarr..."
  add_arr "$sonarr" sonarr
fi

printf 'X-Api-Key: %s\n' "$(jq -r '.main.apiKey' "$settingsFile")" > "$TMP/key"
echo "Exporting API key..."
mkdir -p "${secretsDir}/jellyseerr"
# No trailing newline: homepage inserts this file into services.yaml
# as-is, and since homepage 2 (js-yaml 5) the newline breaks the YAML.
# Homepage reads a copy made when it starts, so restart it on a change
# (without waiting: it's ordered after this unit).
jq -j '.main.apiKey' "${settingsFile}" > "$TMP/api-key"
if ! cmp -s "$TMP/api-key" "$secretsDir/jellyseerr/api-key"; then
  cp "$TMP/api-key" "${secretsDir}/jellyseerr/api-key"
  systemctl --no-block try-restart homepage-dashboard.service
fi

echo "Configuring Plex settings..."
api POST settings/plex -d "$plexSettings" >/dev/null
# Sync the library list from Plex and enable every library for scanning
# (seerr >= 3.5; it rejects the old `library?sync=true&enable=` query).
api POST settings/plex/library/sync \
  | jq -r '.[] | select(.enabled | not) | .id' \
  | while read -r id; do
      api PUT "settings/plex/library/$id" -d '{"enabled": true}' >/dev/null
    done
# Run recently added scan once daily instead of every 5 minutes
# to avoid waking the HDD with constant Plex API queries
api POST settings/jobs/plex-recently-added-scan/schedule \
  -d '{"schedule": "0 0 6 * * *"}' >/dev/null

if [[ $pushover == true ]]; then
  echo "Configuring Pushover notifications..."
  jq -n --rawfile token "${secretsDir}/pushover/app-token" \
    --rawfile user "${secretsDir}/pushover/user-key" \
    '{enabled: true, types: 24, options: {
      accessToken: ($token | rtrimstr("\n")),
      userToken: ($user | rtrimstr("\n")),
      sound: "pushover"
    }}' \
    | api POST settings/notifications/pushover -d @- >/dev/null
fi
if [ "$FRESH" = true ]; then
  echo "Restarting Jellyseerr..."
  systemctl restart seerr
fi
echo "Jellyseerr configured."
