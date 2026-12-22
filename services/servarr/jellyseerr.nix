{
  config,
  pkgs,
  lib,
  helpers,
  ...
}:

let
  cfg = config.spudbox;
  inherit (cfg)
    secretsDir
    storageDir
    domain
    plexPort
    radarrPort
    sonarrPort
    jellyseerrPort
    ;

  settingsFile = "/var/lib/jellyseerr/config/settings.json";

  plexSettings = {
    ip = "127.0.0.1";
    port = plexPort;
    useSsl = false;
    # Periodic full scan catches movies that were unmatched when first added
    # to Plex (race between add and metadata match).
    periodicScanning = 21600;
  };

  # apiKey filled in from radarr/sonarr secrets at runtime.
  radarr = {
    name = "Radarr";
    hostname = "localhost";
    port = radarrPort;
    useSsl = false;
    externalUrl = "https://radarr.${domain}";
    activeProfileId = 1;
    activeProfileName = "Any";
    activeDirectory = "${storageDir}/data/media/movies";
    is4k = false;
    minimumAvailability = "released";
    tags = [ ];
    isDefault = true;
    syncEnabled = true;
    preventSearch = false;
    tagRequests = false;
  };
  sonarr = {
    name = "Sonarr";
    hostname = "localhost";
    port = sonarrPort;
    useSsl = false;
    externalUrl = "https://sonarr.${domain}";
    baseUrl = "";
    activeProfileId = 1;
    activeProfileName = "Any";
    activeDirectory = "${storageDir}/data/media/tv";
    tags = [ ];
    animeTags = [ ];
    is4k = false;
    isDefault = true;
    enableSeasonFolders = false;
    syncEnabled = true;
    preventSearch = false;
    tagRequests = false;
  };

  configScript = pkgs.writeShellApplication {
    name = "jellyseerr-config";
    runtimeInputs = with pkgs; [
      curl
      diffutils
      jq
      helpers
    ];
    text =
      lib.toShellVars {
        inherit secretsDir settingsFile;
        jellyseerrPort = toString jellyseerrPort;
        pushover = lib.boolToString cfg.pushover.enable;
        radarr = builtins.toJSON radarr;
        sonarr = builtins.toJSON sonarr;
        plexSettings = builtins.toJSON plexSettings;
      }
      + "\n"
      + builtins.readFile ./jellyseerr-config.sh;
  };
in
{
  users.groups.jellyseerr = { };
  users.users.jellyseerr = {
    isSystemUser = true;
    group = "jellyseerr";
    extraGroups = [ "media" ];
    createHome = false;
    useDefaultShell = false;
  };

  services.seerr = {
    enable = true;
    port = jellyseerrPort;
    openFirewall = false;
    # The pre-26.05 location on every install (upstream moves it to
    # /var/lib/seerr for stateVersion >= 26.05), so scripts and tests have one path.
    configDir = "/var/lib/jellyseerr/config";
  };

  systemd.services.seerr = {
    environment = {
      # Loopback only; reached through Caddy.
      HOST = "127.0.0.1";
      # Its default, debug, logs a line every minute (~1,400 a day).
      LOG_LEVEL = "info";
    };
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = "jellyseerr";
      Group = "jellyseerr";
      StateDirectory = lib.mkForce "jellyseerr";
      # settings.json holds the Plex token and API keys
      StateDirectoryMode = "0700";
      # On top of the module's ProtectSystem=strict etc. Node's JIT rules
      # out MemoryDenyWriteExecute.
      CapabilityBoundingSet = "";
      ProtectProc = "invisible";
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK" # getifaddrs (Node's os.networkInterfaces)
      ];
    };
  };

  systemd.services.jellyseerr-config = {
    description = "Configure Jellyseerr";
    after = [
      "seerr.service"
      "plex-config.service"
      "radarr-config.service"
      "sonarr-config.service"
    ];
    wants = [ "seerr.service" ];
    wantedBy = [ "multi-user.target" ];

    serviceConfig.ExecStart = lib.getExe configScript;
  };
}
