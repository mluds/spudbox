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
    runtimeEnv = {
      inherit secretsDir runDir dataDir;
      dryRun = lib.boolToString cfg.anibridge.dryRun;
      plexPort = toString plexPort;
      anibridgePort = toString anibridgePort;
    };
    text = builtins.readFile ./anibridge-config.sh;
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
    runtimeEnv = {
      inherit secretsDir;
      anibridgePort = toString anibridgePort;
    };
    text = builtins.readFile ./anibridge-check.sh;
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
