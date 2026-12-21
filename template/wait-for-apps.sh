#!/usr/bin/env bash
# Run on the server after a switch or boot. Any HTTP reply counts here.
# spudbox-test decides whether the replies are correct, even after a timeout.
set -euo pipefail
# shellcheck disable=SC1091
source /etc/spudbox/env
deadline=$((SECONDS + 300))
for path in "$TAUTULLI_PORT" "$BAZARR_PORT" "$SONARR_PORT" "$RADARR_PORT" "$JELLYSEERR_PORT" "$SABNZBD_PORT" "$PLEX_PORT/identity"; do
  (
    while (( SECONDS < deadline )); do
      remaining=$((deadline - SECONDS))
      (( remaining > 0 )) || break
      curl -q -s --noproxy '*' --max-time "$((remaining < 3 ? remaining : 3))" \
        -o /dev/null "http://localhost:$path" && exit 0
      if (( SECONDS < deadline )); then sleep 1; fi
    done
    echo "Still waiting for localhost:$path after 5 minutes. Continuing to validation." >&2
  ) &
done
wait
