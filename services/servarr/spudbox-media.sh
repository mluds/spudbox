# spudbox-media: request movies and shows through Jellyseerr, and follow
# them through Radarr/Sonarr and the download client into Plex. Used by the
# request-media Claude Code skill; works by hand too. Needs root (the API
# keys are root-only); re-runs itself with sudo.
#
# DRY_RUN=1 prints the changes (requests, searches, monitoring) instead of
# making them. Set by the Nix wrapper: SECRETS_DIR, STORAGE_DIR, JELLYSEERR_PORT,
# RADARR_PORT, SONARR_PORT, PLEX_PORT.

usage() {
  cat <<'EOF'
Usage: spudbox-media COMMAND ...

  search QUERY                   movies and shows matching QUERY, with what the server has
  request movie TMDB_ID          request a movie (Radarr downloads it, Plex gets it)
  request tv TMDB_ID [SEASONS]   request a show: SEASONS is a list like 1,2 (default:
                                 every season); what's already downloaded is skipped
  status movie|tv TMDB_ID        where it is: requested, downloading, on disk, in Plex
  queue                          everything downloading or importing now
  retry movie|tv TMDB_ID         ask Radarr/Sonarr to search for a release again now
  rescan movie|tv TMDB_ID        ask Plex to scan the folder (if it's on disk but not in Plex)

TMDB_ID is the id that search prints.
EOF
  exit 2
}

# sudo resets the environment: DRY_RUN goes through env, or a dry run would
# make real requests.
if [ "$(id -u)" -ne 0 ]; then
  exec /run/wrappers/bin/sudo "$(command -v env)" DRY_RUN="${DRY_RUN:-}" "$0" "$@"
fi

# API keys go to curl as header files, never on the command line.
umask 077
keys=$(mktemp -d)
trap 'rm -rf "$keys"' EXIT
# (A missing key, e.g. Plex's before its first sign-in, fails only the calls that need it.)
header() {
  [ -r "$SECRETS_DIR/$1" ] || return 0
  printf '%s: %s\n' "$2" "$(tr -d '\n' < "$SECRETS_DIR/$1")" > "$keys/$3"
}
header jellyseerr/api-key X-Api-Key seerr
header radarr/api-key X-Api-Key radarr
header sonarr/api-key X-Api-Key sonarr
header plex/token X-Plex-Token plex

# get APP PATH: read from the app's JSON API.
base() {
  case $1 in
    seerr) echo "http://localhost:$JELLYSEERR_PORT/api/v1" ;;
    radarr) echo "http://localhost:$RADARR_PORT/api/v3" ;;
    sonarr) echo "http://localhost:$SONARR_PORT/api/v3" ;;
    plex) echo "http://localhost:$PLEX_PORT" ;;
  esac
}
get() { curl -fsS --max-time 30 -H @"$keys/$1" -H 'Accept: application/json' "$(base "$1")$2"; }
# send METHOD APP PATH [JSON]: a change; with DRY_RUN=1, only printed.
send() {
  if [ -n "${DRY_RUN:-}" ]; then
    echo "DRY RUN: $1 $2 $3 ${4:-}" >&2
    echo '{}'
    return
  fi
  curl -sS --max-time 30 --fail-with-body -X "$1" -H @"$keys/$2" -H 'Content-Type: application/json' \
    ${4:+-d "$4"} "$(base "$2")$3"
}
uri() { jq -rn --arg s "$1" '$s | @uri'; }

# Jellyseerr's media status (mediaInfo.status), in words.
# shellcheck disable=SC2016 # jq, not shell
seerr_status='def seerr_status: if . == null or . == 1 then "not requested"
  elif . == 2 then "requested, waiting for approval"
  elif . == 3 then "requested, not in Plex yet"
  elif . == 4 then "partly in Plex"
  elif . == 5 then "in Plex"
  elif . == 6 then "deleted"
  else "status \(.)" end;'

free_space() {
  df -h --output=avail "$STORAGE_DIR" | tail -n 1 | xargs
}

need_id() {
  case ${1:-} in
    movie | tv) ;;
    *) usage ;;
  esac
  [[ ${2:-} =~ ^[0-9]+$ ]] || usage
}

cmd_search() {
  [ -n "${1:-}" ] || usage
  get seerr "/search?query=$(uri "$*")&page=1" | jq -r "$seerr_status"'
    [.results[] | select(.mediaType == "movie" or .mediaType == "tv")][:10][]
    | "\(.mediaType)\t\(.id)\t\(.title // .name) (\((.releaseDate // .firstAirDate // "")[0:4] | if . == "" then "no date" else . end))\t\(.mediaInfo.status | seerr_status)\t\((.overview // "")[0:110])"' |
    column -t -s $'\t' || true
}

# The Plex libraries of a type ("movie" or "show"): their section keys.
plex_sections() {
  get plex /library/sections | jq -r --arg t "$1" '.MediaContainer.Directory[] | select(.type == $t) | .key'
}

# plex_find TYPE TITLE TMDB_ID: the matching Plex item as JSON, if Plex has it.
plex_find() {
  local key
  for key in $(plex_sections "$1"); do
    get plex "/library/sections/$key/all?title=$(uri "$2")&includeGuids=1" |
      jq -c --arg g "tmdb://$3" '.MediaContainer.Metadata[]? | select(any(.Guid[]?; .id == $g))' || true
  done | jq -cs '.[0] // empty'
}

# What's in the download queue for a Radarr movie id or Sonarr series id.
queue_lines() {
  local app=$1 field=$2 id=$3
  get "$app" "/queue?pageSize=200&includeEpisode=true" | jq -r --arg f "$field" --argjson id "$id" '
    .records[] | select(.[$f] == $id)
    | (if .episode then "S\(.episode.seasonNumber | tostring | if length < 2 then "0" + . else . end)E\(.episode.episodeNumber | tostring | if length < 2 then "0" + . else . end) " else "" end) as $ep
    | (if .size > 0 then ((.size - .sizeleft) * 100 / .size | floor) else 0 end) as $pct
    | "  \($ep)\(.trackedDownloadState // .status): \($pct)% of \(.size / 1e9 * 10 | floor / 10) GB"
      + (if .timeleft then ", \(.timeleft) left" else "" end)
      + ([.statusMessages[]?.messages[]?] | if length > 0 then " (" + join("; ") + ")" else "" end)'
}

cmd_request() {
  need_id "$@"
  [[ ${3:-} =~ ^(|all|[0-9]+(,[0-9]+)*)$ ]] || usage
  local detail
  detail=$(get seerr "/$1/$2")
  jq -r '"\(.title // .name) (\((.releaseDate // .firstAirDate // "")[0:4]))"' <<< "$detail"
  "request_$1" "$2" "$detail" "${3:-}"
  echo "Free space on the media disks: $(free_space)."
}

# Jellyseerr still lists a title as requested or available after it was
# deleted from Radarr/Sonarr and Plex, and then refuses a new request: clear
# its entry (only Jellyseerr's record; no files) so the request goes through.
clear_stale() {
  local status
  status=$(jq -r '.mediaInfo.status // 1' <<< "$1")
  if [ "$status" -ge 2 ] && [ "$status" -le 5 ]; then
    send DELETE seerr "/media/$(jq -r .mediaInfo.id <<< "$1")" > /dev/null
    echo "Jellyseerr still listed it as $(jq -rn "$seerr_status $status | seerr_status"), but it's in neither Radarr/Sonarr nor Plex; cleared that entry."
  fi
}

# seerr_request JSON: make the request; Jellyseerr sends it to Radarr/Sonarr.
seerr_request() {
  local out
  if ! out=$(send POST seerr /request "$1"); then
    echo "Jellyseerr refused the request: $out"
    exit 1
  fi
  if [ -n "${DRY_RUN:-}" ]; then
    echo "Would request it through Jellyseerr. Jellyseerr notifies the owner when it is in Plex."
    return
  fi
  jq -r '"Requested through Jellyseerr (request \(.id), " + (if .status == 2 then "approved" elif .status == 1 then "waiting for approval" else "status \(.status)" end)
    + (if .seasons and (.seasons | length) > 0 then ", seasons \([.seasons[].seasonNumber] | map(tostring) | join(","))" else "" end)
    + "). Jellyseerr notifies the owner when it is in Plex."' <<< "$out"
}

request_movie() {
  local id=$1 detail=$2 title movie queue
  title=$(jq -r .title <<< "$detail")
  if [ -n "$(plex_find movie "$title" "$id")" ]; then
    echo "Already in Plex; nothing to request."
    return
  fi
  movie=$(arr_item movie "$id")
  if [ -z "$movie" ]; then
    clear_stale "$detail"
    seerr_request "$(jq -nc --argjson id "$id" '{mediaType: "movie", mediaId: $id}')"
    return
  fi
  # Radarr has it already (requested before, or added by hand).
  if [ "$(jq -r .hasFile <<< "$movie")" = true ]; then
    echo "Already downloaded; Plex hasn't added it yet (spudbox-media rescan movie $id)."
    return
  fi
  queue=$(queue_lines radarr movieId "$(jq -r .id <<< "$movie")")
  if [ -n "$queue" ]; then
    echo "Already downloading:"
    echo "$queue"
    return
  fi
  if [ "$(jq -r .monitored <<< "$movie")" != true ]; then
    send PUT radarr "/movie/$(jq -r .id <<< "$movie")" "$(jq -c '.monitored = true' <<< "$movie")" > /dev/null
    echo "Radarr had it, unmonitored; monitoring it again."
  fi
  send POST radarr /command "$(jq -c '{name: "MoviesSearch", movieIds: [.id]}' <<< "$movie")" > /dev/null
  echo "Radarr is searching for a release now."
}

request_tv() {
  local id=$1 detail=$2 seasons=$3 series
  series=$(arr_item tv "$id")
  if [ -z "$series" ]; then
    clear_stale "$detail"
    case $seasons in
      "" | all) seasons='"all"' ;;
      *) seasons="[$seasons]" ;;
    esac
    seerr_request "$(jq -nc --argjson id "$id" --argjson s "$seasons" '{mediaType: "tv", mediaId: $id, seasons: $s}')"
    return
  fi
  # Sonarr has the show: monitor the wanted seasons' episodes that have no
  # file (unaired ones too, so they download when they air) and search for
  # the aired ones. Wanted: the seasons asked for, or every season.
  local sid wanted episodes monitor missing
  sid=$(jq -r .id <<< "$series")
  case $seasons in
    "" | all) wanted=$(jq -c '[.seasons[].seasonNumber | select(. > 0)]' <<< "$series") ;;
    *) wanted="[$seasons]" ;;
  esac
  episodes=$(get sonarr "/episode?seriesId=$sid" |
    jq -c --argjson w "$wanted" '[.[] | select(.seasonNumber as $s | $w | index($s)) | select(.hasFile | not)]')
  monitor=$(jq -c '[.[] | select(.monitored | not) | .id]' <<< "$episodes")
  missing=$(jq -c --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[.[] | select(.airDateUtc != null and .airDateUtc <= $now) | .id]' <<< "$episodes")
  if jq -e --argjson w "$wanted" 'any(.seasons[]; (.seasonNumber as $s | $w | index($s)) and (.monitored | not))' <<< "$series" > /dev/null; then
    send PUT sonarr "/series/$sid" "$(jq -c --argjson w "$wanted" '.seasons |= map(if (.seasonNumber as $s | $w | index($s)) then .monitored = true else . end)' <<< "$series")" > /dev/null
  fi
  # "season 2: 1, season 3: 10": how many of the given episodes each season has.
  per_season() {
    jq -r --argjson ids "$1" '[.[] | select(.id as $i | $ids | index($i))] | group_by(.seasonNumber)
      | map("season \(.[0].seasonNumber): \(length)") | join(", ")' <<< "$episodes"
  }
  if [ "$monitor" != "[]" ]; then
    send PUT sonarr /episode/monitor "$(jq -nc --argjson e "$monitor" '{episodeIds: $e, monitored: true}')" > /dev/null
    echo "Sonarr had the show, but not monitoring $(jq length <<< "$monitor") missing episode(s) ($(per_season "$monitor")); monitoring them now."
  fi
  if [ "$missing" = "[]" ]; then
    echo "Every aired episode of seasons $(jq -r 'map(tostring) | join(",")' <<< "$wanted") is already downloaded; new ones download as they air."
    return
  fi
  send POST sonarr /command "$(jq -nc --argjson e "$missing" '{name: "EpisodeSearch", episodeIds: $e}')" > /dev/null
  echo "Sonarr is searching for $(jq length <<< "$missing") missing aired episode(s) ($(per_season "$missing"))."
}

status_movie() {
  local id=$1 detail title year movie plex
  detail=$(get seerr "/movie/$id")
  title=$(jq -r .title <<< "$detail")
  year=$(jq -r '(.releaseDate // "")[0:4]' <<< "$detail")
  echo "$title ($year): $(jq -r "$seerr_status"' .mediaInfo.status | seerr_status' <<< "$detail")"
  plex=$(plex_find movie "$title" "$id")
  if [ -n "$plex" ]; then
    echo "  Playable in Plex ($(jq -r '.title' <<< "$plex"), added $(jq -r '.addedAt | todate' <<< "$plex"))."
    return
  fi
  movie=$(get radarr "/movie?tmdbId=$id" | jq -c '.[0] // empty')
  if [ -z "$movie" ]; then
    echo "  Not in Radarr: it hasn't been requested (or Jellyseerr couldn't send it)."
    return
  fi
  local queue
  queue=$(queue_lines radarr movieId "$(jq -r .id <<< "$movie")")
  if [ -n "$queue" ]; then
    echo "  In the download queue:"
    echo "$queue"
  elif [ "$(jq -r .hasFile <<< "$movie")" = true ]; then
    echo "  Downloaded to $(jq -r .path <<< "$movie"), but Plex hasn't added it yet (spudbox-media rescan movie $id)."
  elif [ "$(jq -r .isAvailable <<< "$movie")" != true ]; then
    echo "  Not released yet; Radarr starts looking once it is ($(jq -r '[("in cinemas " + (.inCinemas // "?")[0:10]), ("digital " + (.digitalRelease // "?")[0:10]), ("physical " + (.physicalRelease // "?")[0:10])] | join(", ")' <<< "$movie"))."
  else
    echo "  No release grabbed yet. Radarr keeps checking for new ones; spudbox-media retry movie $id searches again now."
  fi
}

status_tv() {
  local id=$1 detail title tvdb series plex
  detail=$(get seerr "/tv/$id")
  title=$(jq -r .name <<< "$detail")
  echo "$title ($(jq -r '(.firstAirDate // "")[0:4]' <<< "$detail")): $(jq -r "$seerr_status"' .mediaInfo.status | seerr_status' <<< "$detail")"
  jq -r "$seerr_status"' ([.mediaInfo.seasons[]? | {key: (.seasonNumber | tostring), value: .status}] | from_entries) as $st
    | .seasons[] | select(.seasonNumber > 0)
    | "  Season \(.seasonNumber) (\(.episodeCount) episodes): \($st[.seasonNumber | tostring] | seerr_status)"' <<< "$detail"
  plex=$(plex_find show "$title" "$id")
  if [ -n "$plex" ]; then
    echo "  In Plex: $(jq -r '.leafCount' <<< "$plex") episodes."
  fi
  tvdb=$(jq -r '.externalIds.tvdbId // empty' <<< "$detail")
  series=""
  if [ -n "$tvdb" ]; then series=$(get sonarr "/series?tvdbId=$tvdb" | jq -c '.[0] // empty'); fi
  if [ -z "$series" ]; then
    echo "  Not in Sonarr: it hasn't been requested (or Jellyseerr couldn't send it)."
    return
  fi
  # Per season, from Sonarr's episodes: aired, on disk, missing and unmonitored.
  local sid seasons queue
  sid=$(jq -r .id <<< "$series")
  seasons=$(get sonarr "/episode?seriesId=$sid" | jq -c --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    [.[] | select(.seasonNumber > 0)] | group_by(.seasonNumber) | map({
      season: .[0].seasonNumber,
      aired: map(select(.airDateUtc != null and .airDateUtc <= $now)) | length,
      files: map(select(.hasFile)) | length,
      unmonitored: map(select((.hasFile | not) and (.monitored | not) and .airDateUtc != null and .airDateUtc <= $now)) | length})')
  jq -r '.[] | "  Sonarr, season \(.season): \(.files) of \(.aired) aired episodes on disk"
    + (if .unmonitored > 0 then " (\(.unmonitored) missing and not monitored)" else "" end)' <<< "$seasons"
  queue=$(queue_lines sonarr seriesId "$sid")
  if [ -n "$queue" ]; then
    echo "  In the download queue:"
    echo "$queue"
  fi
  if jq -e 'any(.[]; .unmonitored > 0)' <<< "$seasons" > /dev/null; then
    echo "  Sonarr won't fetch unmonitored episodes: spudbox-media request tv $id $(jq -r '[.[] | select(.unmonitored > 0) | .season] | map(tostring) | join(",")' <<< "$seasons") monitors and searches for them."
  elif [ -z "$queue" ] && jq -e 'any(.[]; .files < .aired)' <<< "$seasons" > /dev/null; then
    echo "  Nothing downloading for the missing episodes; Sonarr keeps checking for new releases (spudbox-media retry tv $id searches again now)."
  fi
  if [ -z "$plex" ] && jq -e '.statistics.episodeFileCount > 0' <<< "$series" > /dev/null; then
    echo "  Episodes are on disk but Plex hasn't added the show yet (spudbox-media rescan tv $id)."
  fi
}

cmd_status() {
  need_id "$@"
  "status_$1" "$2"
}

cmd_queue() {
  local any=""
  local radarr sonarr
  radarr=$(get radarr "/queue?pageSize=200&includeMovie=true" | jq -r '.records[]
    | "movie  \(.movie.title // .title): \(.trackedDownloadState // .status) \(if .size > 0 then ((.size - .sizeleft) * 100 / .size | floor) else 0 end)%" + (if .timeleft then ", \(.timeleft) left" else "" end)
      + ([.statusMessages[]?.messages[]?] | if length > 0 then " (" + join("; ") + ")" else "" end)')
  sonarr=$(get sonarr "/queue?pageSize=200&includeSeries=true&includeEpisode=true" | jq -r '.records[]
    | "tv     \(.series.title // .title) S\(.episode.seasonNumber)E\(.episode.episodeNumber): \(.trackedDownloadState // .status) \(if .size > 0 then ((.size - .sizeleft) * 100 / .size | floor) else 0 end)%" + (if .timeleft then ", \(.timeleft) left" else "" end)
      + ([.statusMessages[]?.messages[]?] | if length > 0 then " (" + join("; ") + ")" else "" end)')
  [ -n "$radarr" ] && echo "$radarr" && any=1
  [ -n "$sonarr" ] && echo "$sonarr" && any=1
  [ -n "$any" ] || echo "Nothing downloading."
  echo "Free space on the media disks: $(free_space)."
}

# arr_item movie|tv TMDB_ID: the Radarr movie or Sonarr series as JSON.
arr_item() {
  if [ "$1" = movie ]; then
    get radarr "/movie?tmdbId=$2" | jq -c '.[0] // empty'
  else
    local tvdb
    tvdb=$(get seerr "/tv/$2" | jq -r '.externalIds.tvdbId // empty')
    [ -n "$tvdb" ] && get sonarr "/series?tvdbId=$tvdb" | jq -c '.[0] // empty'
  fi
}

cmd_retry() {
  need_id "$@"
  local item
  item=$(arr_item "$1" "$2")
  [ -n "$item" ] || {
    echo "Not in $([ "$1" = movie ] && echo Radarr || echo Sonarr) yet; request it first."
    exit 1
  }
  if [ "$1" = movie ]; then
    send POST radarr /command "$(jq -c '{name: "MoviesSearch", movieIds: [.id]}' <<< "$item")" > /dev/null
  else
    send POST sonarr /command "$(jq -c '{name: "SeriesSearch", seriesId: .id}' <<< "$item")" > /dev/null
  fi
  echo "Searching for $(jq -r .title <<< "$item") now; check again in a minute (spudbox-media status $1 $2)."
}

cmd_rescan() {
  need_id "$@"
  local item path key type
  item=$(arr_item "$1" "$2")
  [ -n "$item" ] || {
    echo "Not on disk: not in Radarr/Sonarr."
    exit 1
  }
  path=$(jq -r .path <<< "$item")
  type=$([ "$1" = movie ] && echo movie || echo show)
  for key in $(plex_sections "$type"); do
    if get plex "/library/sections" | jq -e --arg k "$key" --arg p "$path" \
      '.MediaContainer.Directory[] | select(.key == $k) | any(.Location[]; .path as $l | $p | startswith($l))' > /dev/null; then
      send GET plex "/library/sections/$key/refresh?path=$(uri "$path")" > /dev/null
      echo "Plex is scanning $path; it should show up within a minute or two."
      return
    fi
  done
  echo "No Plex library holds $path."
  exit 1
}

case ${1:-} in
  search | request | status | queue | retry | rescan)
    cmd=$1
    shift
    "cmd_$cmd" "$@"
    ;;
  *) usage ;;
esac
