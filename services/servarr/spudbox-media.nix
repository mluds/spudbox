{ config, pkgs, ... }:
let
  cfg = config.spudbox;
  media = pkgs.callPackage ../media-fixup { };
in
{
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "spudbox-media";
      runtimeInputs = [ pkgs.coreutils ];
      runtimeEnv = {
        SECRETS_DIR = cfg.secretsDir;
        STORAGE_DIR = cfg.storageDir;
        JELLYSEERR_PORT = toString cfg.jellyseerrPort;
        RADARR_PORT = toString cfg.radarrPort;
        SONARR_PORT = toString cfg.sonarrPort;
        PLEX_PORT = toString cfg.plexPort;
      };
      text = ''
        # sudo resets the environment. Keep dry runs read-only across re-exec.
        if (( EUID != 0 )); then
          exec /run/wrappers/bin/sudo "${pkgs.coreutils}/bin/env" DRY_RUN="''${DRY_RUN:-}" "$0" "$@"
        fi
        exec ${media}/bin/spudbox-media "$@"
      '';
    })
  ];
}
