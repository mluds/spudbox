{
  config,
  lib,
  pkgs,
  helpers,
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

  # Daily, after the 02:30 backup and the 04:30 auto-update (both restart
  # AniBridge):
  #  - the AniList token still works, and has more than 30 days left (tokens
  #    last a year; the alert gives time to renew it);
  #  - AniBridge is syncing. A profile that fails to start (Plex or AniList
  #    unreachable at that moment, a renewed token not yet picked up) stays
  #    failed until a restart, so: re-render the config, restart, and alert
  #    if it still doesn't start.
  # Test hooks: --expiry FILE, --viewer HTTP_CODE BODY_FILE, --sync-failed URL.
  checkScript = pkgs.writeShellApplication {
    name = "anibridge-check";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
      systemd
    ];
    text = ''
      readyz=http://127.0.0.1:${toString anibridgePort}/readyz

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

      case ''${1:-} in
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
      check_viewer "''${code:-000}" "$tmp/viewer" || status=1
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

      # Without its config (a missing token) it doesn't start at all; a
      # restart of anibridge-config (deploy.sh after a secret changed, a
      # restore) restarts it too. It talks to Plex only at start and doesn't
      # retry, so it waits for Plex (the backup starts both at once).
      docker-anibridge = {
        after = [
          "anibridge-config.service"
          "plex.service"
        ];
        requires = [ "anibridge-config.service" ];
        serviceConfig.ExecStartPre = [
          "${helpers}/bin/wait-for-http http://127.0.0.1:${toString plexPort}/identity 2"
        ];
      };

      anibridge-check = {
        description = "Check the AniList token and that AniBridge is syncing";
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        # An alert, but not in ALERT_UNITS: an expiring token mustn't fail
        # spudbox-test (and with it the nightly update).
        inherit (cfg) onFailure;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe checkScript;
        };
      };
    };

    timers.anibridge-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 06:00:00";
        RandomizedDelaySec = "30m";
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
      # The attached `docker run` already logs to docker-anibridge.service.
      # Docker's journald driver logged every line a second time under
      # docker.service, at priority err for stderr, where AniBridge writes
      # all its logging (~8,000 lines a day in `journalctl -p err`).
      log-driver = "none";
      volumes = [ "${dataDir}:/config" ];
      environment = {
        UMASK = "077";
      }
      // lib.optionalAttrs (config.time.timeZone != null) { TZ = config.time.timeZone; };
      environmentFiles = [ "${runDir}/env" ];
    };
  };
}
