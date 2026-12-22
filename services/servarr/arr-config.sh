#!/usr/bin/env bash
# Packaged with strict mode and shell variables by mkArrConfig.nix.
: "${name?}" "${port?}" "${secretsDir?}" "${dataDir?}" "${rootFolder?}"
: "${mediaManagement?}" "${naming?}" "${indexers?}" "${downloadClient?}" "${qualitySettings?}"
: "${searchTermSed?}" "${lookupPath?}" "${rootPath?}" "${extra?}" "${addPath?}"
: "${rescanCommand?}" "${dvWithoutFallback?}" "${qualityProfile?}"
umask 077
# Secrets reach curl, jq and the XML editor through files, never as
# arguments, which any local user could read from /proc/<pid>/cmdline.
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
printf 'X-Api-Key: %s\n' "$(read-secret "$name/api-key")" > "$TMP/key"

# api METHOD PATH [curl args...]
api() {
  local method=$1 path=$2
  shift 2
  curl -sS --fail -X "$method" "http://localhost:$port/api/v3/$path" \
    -H @"$TMP/key" -H "Content-Type: application/json" "$@"
}

# with_key BODY SECRET: BODY with its apiKey field set to the secret.
with_key() {
  jq -n --argjson body "$1" --rawfile key "${secretsDir}/$2" \
    '$body | (.fields[] | select(.name == "apiKey")).value = ($key | rtrimstr("\n"))'
}

# A fresh install has no config.xml until the app's first start, and
# the file exists before the app has finished writing it: read then, it
# can be half-written ("Extra content at the end of the document").
# The app creates its database only after saving the config, so wait
# for both.
echo "Waiting for ${name} to write its config..."
for _ in $(seq 1 150); do
  [ -f "${dataDir}/config.xml" ] && [ -f "${dataDir}/${name}.db" ] && break
  sleep 2
done

if [ -f "${dataDir}/${name}.db" ]; then
  # The app may be writing (just started, migrating): wait for its lock.
  # On a first start the file exists before its tables do, so wait for
  # the Users table too; a database that never gets one has no users.
  db() { sqlite3 -cmd ".timeout 30000" "${dataDir}/${name}.db" "$@"; }
  users_table() {
    [ "$(db "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'Users';")" = Users ]
  }
  for _ in $(seq 1 30); do
    users_table && break
    sleep 2
  done
  if users_table; then
    db 'DELETE FROM "Users";'
  fi
fi
xmlstarlet ed -L -u "/Config/AuthenticationMethod" -v "Forms" "${dataDir}/config.xml"
set-config-xml "${dataDir}/config.xml" \
  Authentication/Username="${secretsDir}/admin/username" \
  Authentication/Password="${secretsDir}/${name}/password" \
  ApiKey="${secretsDir}/${name}/api-key"
if systemctl -q is-active "$name.service"; then
  systemctl restart "$name.service"
fi

echo "Waiting for ${name} to start..."
wait-for-http "http://localhost:$port/login"

echo "Adding root folder..."
api POST rootfolder -d "$rootFolder" >/dev/null \
  || echo "Root folder may already exist"

echo "Configuring media management settings..."
api GET config/mediamanagement \
  | jq --argjson ours "$mediaManagement" '. * $ours' \
  | api PUT config/mediamanagement/1 -d @- >/dev/null

if [[ $naming != '{}' ]]; then
  echo "Configuring naming..."
  api GET config/naming \
    | jq --argjson ours "$naming" '. * $ours' \
    | api PUT config/naming/1 -d @- >/dev/null
fi
jq -c '.[]' <<< "$indexers" | while read -r indexer; do
  label=$(jq -r .body.name <<< "$indexer")
  echo "Configuring $label..."
  with_key "$(jq -c .body <<< "$indexer")" "$(jq -r .secret <<< "$indexer")" \
    | api POST indexer -d @- >/dev/null || echo "$label may already be configured"
done
echo "Configuring SABnzbd..."
with_key "$downloadClient" sabnzbd/api-key | api POST downloadclient -d @- >/dev/null \
  || echo "SABnzbd may already be configured"

echo "Ensuring download cleanup is enabled..."
SAB_CLIENT=$(api GET downloadclient | jq '.[0]')
if [ "$(jq '.removeCompletedDownloads and .removeFailedDownloads' <<< "$SAB_CLIENT")" != true ]; then
  jq '.removeCompletedDownloads = true | .removeFailedDownloads = true' <<< "$SAB_CLIENT" \
    | api PUT "downloadclient/$(jq '.id' <<< "$SAB_CLIENT")" -d @- >/dev/null
fi

echo "Updating quality definitions..."
# Radarr's sizes; Sonarr 5's definitions have none (they're in its profile).
api GET qualitydefinition \
  | jq -c --argjson settings "$qualitySettings" \
    '.[] | select(has("minSize") and $settings[.quality.name])
      | (. * $settings[.quality.name]) as $merged | select(. != $merged) | $merged' \
  | while read -r def; do
      id=$(jq -r '.id' <<< "$def")
      echo "Updating $id..."
      api PUT "qualitydefinition/$id" -d "$def" >/dev/null || echo "Failed to update $id"
    done

echo "Importing existing folders from disk..."
UNMAPPED=$(api GET rootfolder | jq -r '.[0].unmappedFolders[].name')
if [ -n "$UNMAPPED" ]; then
  while IFS= read -r folder; do
    term=$(sed "$searchTermSed" <<< "$folder")
    item=$(api GET "${lookupPath}?term=$(jq -rn --arg t "$term" '$t | @uri')" | jq '.[0]') || item=null
    if [ "$item" = null ] || [ -z "$item" ]; then
      echo "  Not found: $folder"
    elif jq --arg path "$rootPath/$folder" --argjson extra "$extra" '. + {path: $path} + $extra' <<< "$item" \
      | api POST "$addPath" -d @- >/dev/null 2>&1; then
      echo "  Added: $folder"
    else
      echo "  Skipped: $folder (already exists or error)"
    fi
  done <<< "$UNMAPPED"
  echo "Triggering disk scan..."
  api POST command -d "$(jq -nc --arg name "$rescanCommand" '{name:$name}')" >/dev/null
else
  echo "  No unmapped folders found"
fi

echo "Configuring custom formats..."
CF_ID=$(api GET customformat \
  | jq --arg name "$(jq -r .name <<< "$dvWithoutFallback")" '[.[] | select(.name == $name)][0].id // empty')
if [ -n "$CF_ID" ]; then
  jq --argjson id "$CF_ID" '. + {id: $id}' <<< "$dvWithoutFallback" \
    | api PUT "customformat/$CF_ID" -d @- >/dev/null
else
  CF_ID=$(api POST customformat -d "$dvWithoutFallback" | jq '.id')
fi

echo "Applying quality profile..."
# The profile must list every custom format; all but ours score 0.
api GET customformat \
  | jq --argjson profile "$qualityProfile" --argjson id "$CF_ID" \
    '$profile + {formatItems: map({format: .id, name, score: (if .id == $id then -10000 else 0 end)})}' \
  | api PUT qualityprofile/1 -d @- >/dev/null
