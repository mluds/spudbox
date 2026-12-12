{
  config,
  pkgs,
  lib,
  ...
}:

let
  cfg = config.spudbox;
  inherit (cfg)
    bazarrPort
    radarrPort
    secretsDir
    sonarrPort
    ;

  configScript = pkgs.writers.writePython3Bin "bazarr-config" {
    libraries = with pkgs.python3Packages; [
      deepmerge
      pyyaml
    ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./bazarr-config.py);
  configTemplate = pkgs.writeText "bazarr-config-template.yaml" (
    lib.generators.toYAML { } (
      {
        general = {
          ip = "127.0.0.1"; # loopback only; reached through Caddy
          enabled_providers = cfg.subtitleProviders;
          serie_default_enabled = true;
          serie_default_profile = 1;
          movie_default_enabled = true;
          movie_default_profile = 1;
          parse_embedded_audio_track = false;
          # No enabled provider matches by file hash (opensubtitlescom has
          # use_hash off, assrt has none), but Bazarr still read each video's
          # first and last 64 KB to compute one on every search, waking the HDD.
          skip_hashing = true;
          use_embedded_subs = true;
          chmod = "0660";
          chmod_enabled = true;
          use_radarr = true;
          use_sonarr = true;
          subzero_mods = "remove_tags,remove_HI,common";
        };
        subsync = {
          use_subsync = true;
          use_subsync_movie_threshold = false;
          use_subsync_threshold = false;
          force_audio = true;
          no_fix_framerate = false;
        };
        auth = {
          type = "form";
        };
        radarr = {
          ip = "localhost";
          port = radarrPort;
        };
        sonarr = {
          ip = "localhost";
          port = sonarrPort;
        };
      }
      // lib.optionalAttrs (lib.elem "opensubtitlescom" cfg.subtitleProviders) {
        opensubtitlescom = {
          include_ai_translated = false;
          use_hash = false;
        };
      }
      // lib.optionalAttrs (lib.elem "assrt" cfg.subtitleProviders) {
        assrt = { };
      }
      // lib.optionalAttrs (lib.elem "animetosho_xyz" cfg.subtitleProviders) {
        anidb = { }; # client name and version: bazarr-config, from secrets
      }
    )
  );
in
{
  services.bazarr = {
    enable = true;
    user = "bazarr";
    group = "media";
    openFirewall = false;
    settings.general.port = bazarrPort;
  };

  # No ../hardening.nix here: since NixOS 26.11 the bazarr module sandboxes
  # the service itself, more strictly (PrivateUsers, a syscall filter).

  systemd.services.bazarr-config = {
    description = "Bazarr Configuration Updater";
    after = [
      "bazarr.service"
      "radarr-config.service"
      "sonarr-config.service"
    ];
    wants = [ "bazarr.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Environment = [
        "SECRETS_DIR=${secretsDir}"
        "CONFIG_PATH=/var/lib/bazarr/config/config.yaml"
        "DB_PATH=/var/lib/bazarr/db/bazarr.db"
        "CONFIG_TEMPLATE=${configTemplate}"
        "LANGUAGE_PROFILES=${pkgs.writeText "bazarr-language-profiles.json" (builtins.toJSON cfg.bazarr.languageProfiles)}"
      ];
      ExecStart = lib.getExe configScript;
    };
  };
}
