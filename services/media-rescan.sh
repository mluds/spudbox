umask 077
FILE=$1
RUN=$(mktemp -d)
trap 'rm -rf "$RUN"' EXIT
# secret NAME: a secret such as plex/token. The unit gets them as
# credentials (plex-token); a manual `sudo media-fixup` reads secretsDir.
secret() {
  if [ -n "${CREDENTIALS_DIRECTORY:-}" ]; then
    cat "$CREDENTIALS_DIRECTORY/${1//\//-}"
  else
    read-secret "$1"
  fi
}
# rescan: have Sonarr/Radarr pick up the new file and Plex refresh its folder.
# Keys go to curl through header files, never on its command line.
rescan() {
  local dir id
  dir=$(dirname "$FILE")
  if [[ $FILE == "$TV_DIR"/* ]]; then
    printf 'X-Api-Key: %s\n' "$(secret sonarr/api-key)" > "$RUN/arr-key"
    id=$(curl --max-time 20 -sf -H @"$RUN/arr-key" "http://localhost:$SONARR_PORT/api/v3/series" \
      | jq --arg f "$FILE" '[.[] | select(.path as $p | $f | startswith($p + "/"))][0].id // empty') || true
    [ -z "$id" ] || curl --max-time 20 -sf -o /dev/null -H @"$RUN/arr-key" -H "Content-Type: application/json" \
      -d "{\"name\":\"RescanSeries\",\"seriesId\":$id}" "http://localhost:$SONARR_PORT/api/v3/command" || true
  else
    printf 'X-Api-Key: %s\n' "$(secret radarr/api-key)" > "$RUN/arr-key"
    id=$(curl --max-time 20 -sf -H @"$RUN/arr-key" "http://localhost:$RADARR_PORT/api/v3/movie" \
      | jq --arg d "$dir" '[.[] | select(.path == $d)][0].id // empty') || true
    [ -z "$id" ] || curl --max-time 20 -sf -o /dev/null -H @"$RUN/arr-key" -H "Content-Type: application/json" \
      -d "{\"name\":\"RescanMovie\",\"movieId\":$id}" "http://localhost:$RADARR_PORT/api/v3/command" || true
  fi
  printf 'X-Plex-Token: %s\n' "$(secret plex/token)" > "$RUN/plex-key"
  curl --max-time 20 -sf -H @"$RUN/plex-key" "http://localhost:$PLEX_PORT/library/sections" \
    | xmlstarlet sel -t -v '//Directory/@key' -n \
    | while read -r s; do
      curl --max-time 20 -sf -o /dev/null -G -H @"$RUN/plex-key" "http://localhost:$PLEX_PORT/library/sections/$s/refresh" \
        --data-urlencode "path=$dir" || true
    done
  rm -f "$RUN/arr-key" "$RUN/plex-key"
}
rescan
