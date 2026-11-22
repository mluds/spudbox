{
  config,
  lib,
  pkgs,
  ...
}:

# spudbox-media: request movies and shows through Jellyseerr and follow them
# into Plex (see spudbox-media.sh). The request-media Claude Code skill
# (.claude/skills/request-media, installed for spudbox.claudeCode.user) runs it.
let
  cfg = config.spudbox;

  spudboxMedia = pkgs.writeShellApplication {
    name = "spudbox-media";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
      util-linux # column
    ];
    text =
      lib.concatLines (
        lib.mapAttrsToList (n: v: "export ${n}=${lib.escapeShellArg (toString v)}") {
          SECRETS_DIR = cfg.secretsDir;
          STORAGE_DIR = cfg.storageDir;
          JELLYSEERR_PORT = cfg.jellyseerrPort;
          RADARR_PORT = cfg.radarrPort;
          SONARR_PORT = cfg.sonarrPort;
          PLEX_PORT = cfg.plexPort;
        }
      )
      + builtins.readFile ./spudbox-media.sh;
  };
in
{
  environment.systemPackages = [ spudboxMedia ];
}
