#!/usr/bin/env bash
# Packaged with strict mode and runtimeEnv by anibridge.nix.
: "${secretsDir?}" "${runDir?}" "${dryRun?}" "${plexPort?}" "${anibridgePort?}"
: "${dataDir?}"
cd "$secretsDir" || exit 1
missing=0
for file in plex/token anilist/token admin/username anibridge/password; do
  if [ ! -s "$file" ]; then
    echo "MISSING: ${secretsDir}/$file"
    missing=1
  fi
done
[ "$missing" -eq 0 ] || exit 1

umask 077
install -d -m 700 "${runDir}"
# The image's /init runs AniBridge as PUID:PGID (and chowns /config).
printf 'PUID=%s\nPGID=%s\n' "$(id -u anibridge)" "$(id -g anibridge)" > "${runDir}/env"

# JSON is valid YAML. Tokens are read by jq from their files, never
# passed as arguments.
jq -n --argjson dry "$dryRun" --arg port "$plexPort" --argjson web "$anibridgePort" \
  --rawfile plexToken plex/token \
  --rawfile anilistToken anilist/token \
  --rawfile username admin/username \
  --rawfile password anibridge/password \
  '
    def secret: sub("\\s+$"; "");
    {
      log_level: "INFO",
      global_config: {
        library_provider: "plex",
        list_provider: "anilist",
        # No webhook: that needs Plex Pass. Polling catches a finished
        # episode within a minute; a full scan runs daily.
        scan_modes: ["periodic", "poll"],
        # Never delete an AniList entry or lower its progress. The
        # default sync rules already keep ratings and reviews out and
        # prevent regressions.
        destructive_sync: false,
        dry_run: $dry,
        library_provider_config: {
          plex: {url: ("http://127.0.0.1:" + $port), token: ($plexToken | secret)}
        },
        list_provider_config: {anilist: {token: ($anilistToken | secret)}}
      },
      web: {
        host: "127.0.0.1",
        port: $web,
        basic_auth: {username: ($username | secret), password: ($password | secret)}
      }
    }
  ' > "${runDir}/config.yaml"

if cmp -s "${runDir}/config.yaml" "$dataDir/config.yaml"; then
  rm "${runDir}/config.yaml"
  echo "config.yaml unchanged."
else
  install -m 600 -o anibridge -g anibridge "${runDir}/config.yaml" "${dataDir}/config.yaml"
  rm "${runDir}/config.yaml"
  echo "Wrote $dataDir/config.yaml; restarting AniBridge."
  # --no-block: the container is ordered after this unit.
  systemctl --no-block try-restart docker-anibridge.service
fi
