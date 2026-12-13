{
  config,
  lib,
  pkgs,
  ...
}:

# spudbox.anibridge: AniBridge (https://github.com/anibridge/anibridge) syncs
# the Plex owner's watch progress to their AniList, one way. It matches Plex
# items by their TVDB/TMDB IDs through its own mappings database, so it works
# with the standard Plex agents; shows it can't map (non-anime) are skipped.
# It needs Python newer than nixpkgs has, hence Docker, like Homebridge.
#
# Its settings all come from here: anibridge-config renders config.yaml from
# Nix and the secrets before the container starts (edits in its web UI are
# replaced on the next run).
let
  cfg = config.spudbox;
  inherit (cfg)
    anibridgePort
    plexPort
    secretsDir
    ;
  dataDir = "/var/lib/anibridge";
  runDir = "/run/anibridge";

  configScript = pkgs.writeShellApplication {
    name = "anibridge-config";
    runtimeInputs = with pkgs; [
      coreutils
      diffutils
      jq
      systemd
    ];
    text = ''
      cd ${secretsDir}
      missing=0
      for file in plex/token anilist/token admin/username anibridge/password; do
        if [ ! -s "$file" ]; then
          echo "MISSING: ${secretsDir}/$file"
          missing=1
        fi
      done
      [ "$missing" -eq 0 ] || exit 1

      umask 077
      install -d -m 700 ${runDir}
      # The image's /init runs AniBridge as PUID:PGID (and chowns /config).
      printf 'PUID=%s\nPGID=%s\n' "$(id -u anibridge)" "$(id -g anibridge)" > ${runDir}/env

      # JSON is valid YAML. Tokens are read by jq from their files, never
      # passed as arguments.
      jq -n \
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
              dry_run: ${lib.boolToString cfg.anibridge.dryRun},
              library_provider_config: {
                plex: {url: "http://127.0.0.1:${toString plexPort}", token: ($plexToken | secret)}
              },
              list_provider_config: {anilist: {token: ($anilistToken | secret)}}
            },
            web: {
              host: "127.0.0.1",
              port: ${toString anibridgePort},
              basic_auth: {username: ($username | secret), password: ($password | secret)}
            }
          }
        ' > ${runDir}/config.yaml

      if cmp -s ${runDir}/config.yaml ${dataDir}/config.yaml; then
        rm ${runDir}/config.yaml
        echo "config.yaml unchanged."
      else
        install -m 600 -o anibridge -g anibridge ${runDir}/config.yaml ${dataDir}/config.yaml
        rm ${runDir}/config.yaml
        echo "Wrote ${dataDir}/config.yaml; restarting AniBridge."
        # --no-block: the container is ordered after this unit.
        systemctl --no-block try-restart docker-anibridge.service
      fi
    '';
  };

  # AniList tokens last a year. Daily: the token still works, and has more
  # than 30 days left (an alert, with Pushover, gives time to renew it).
  # --expiry FILE checks only a token file's expiry date.
  tokenCheckScript = pkgs.writeShellApplication {
    name = "anibridge-token-check";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
    ];
    text = ''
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

      if [ "''${1:-}" = --expiry ]; then
        check_expiry "$2"
        exit
      fi

      token=${secretsDir}/anilist/token
      umask 077
      auth=$(mktemp)
      trap 'rm -f "$auth"' EXIT
      jq -Rrj '"Authorization: Bearer " + sub("\\s+$"; "") + "\n"' "$token" > "$auth"
      user=$(curl -sS --max-time 30 --retry 3 -H @"$auth" -H "Content-Type: application/json" \
        -d '{"query":"{ Viewer { name } }"}' https://graphql.anilist.co | jq -r '.data.Viewer.name // empty')
      if [ -z "$user" ]; then
        echo "AniList rejected the token in ${secretsDir}/anilist/token: renew it (docs/GUIDE.md, AniList sync)"
        exit 1
      fi
      echo "AniList token works (user $user)."
      check_expiry "$token"
    '';
  };
in
lib.mkIf cfg.anibridge.enable {
  users.users.anibridge = {
    isSystemUser = true;
    group = "anibridge";
  };
  users.groups.anibridge = { };

  systemd = {
    tmpfiles.rules = [ "d ${dataDir} 0700 anibridge anibridge -" ];

    services = {
      anibridge-config = {
        description = "Write AniBridge's configuration";
        # plex-config exports the Plex token.
        after = [ "plex-config.service" ];
        wants = [ "plex-config.service" ];
        before = [ "docker-anibridge.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = lib.getExe configScript;
      };

      # Without its config (a missing token) it doesn't start at all.
      docker-anibridge = {
        after = [ "anibridge-config.service" ];
        requires = [ "anibridge-config.service" ];
      };

      anibridge-token-check = {
        description = "Check the AniList token";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        # An alert, but not in ALERT_UNITS: an expiring token mustn't fail
        # spudbox-test (and with it the nightly update).
        inherit (cfg) onFailure;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe tokenCheckScript;
        };
      };
    };

    timers.anibridge-token-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };
  };

  virtualisation.docker.autoPrune.enable = true;
  virtualisation.oci-containers = {
    backend = "docker";
    # Pinned by tag + digest (anibridge.json); scripts/update-anibridge.sh
    # moves it to the newest release, daily.
    containers.anibridge = {
      inherit (lib.importJSON ./anibridge.json) image;
      # Host network: it reaches Plex on loopback, and its UI listens on
      # 127.0.0.1 only (Caddy serves it at anibridge.<domain>).
      extraOptions = [ "--network=host" ];
      volumes = [ "${dataDir}:/config" ];
      environment = {
        UMASK = "077";
      }
      // lib.optionalAttrs (config.time.timeZone != null) { TZ = config.time.timeZone; };
      environmentFiles = [ "${runDir}/env" ];
    };
  };
}
