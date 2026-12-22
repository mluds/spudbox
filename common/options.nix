{ config, lib, ... }:

# Typed `spudbox.*` options, set in an instance's spudbox.nix (see
# template/spudbox.nix). A typo such as `spudbox.sonarPort` is an eval error
# instead of a silently ignored attribute.
let
  inherit (lib) mkOption mkEnableOption types;
  cfg = config.spudbox;

  str =
    description:
    mkOption {
      type = types.str;
      inherit description;
    };

  port =
    default: description:
    mkOption {
      type = types.port;
      inherit default description;
    };

  drives =
    description:
    mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            device = str "Whole-disk block device, e.g. /dev/disk/by-id/ata-WDC_...";
            partition = str "Its single XFS partition, e.g. /dev/disk/by-id/ata-WDC_...-part1.";
            mount = str "Where the partition is mounted before being pooled by mergerfs, e.g. /mnt/storage1.";
          };
        }
      );
      default = [ ];
      inherit description;
    };
in
{
  options.spudbox = {
    domain = str ''
      Base domain; each web UI is served at https://<service>.<domain>
      (LAN only). Point a wildcard DNS record *.<domain> at the server.
    '';

    secretsDir = mkOption {
      type = types.str;
      default = "/var/lib/secrets";
      description = "Root-only directory holding the secrets (deployed and generated).";
    };
    storageDir = mkOption {
      type = types.str;
      default = "/mnt/storage";
      description = "mergerfs pool of storageDrives: the media library.";
    };
    cacheDir = mkOption {
      type = types.str;
      default = "/mnt/cache";
      description = "mergerfs pool of cacheDrives: downloads in progress. Without cacheDrives it's a plain directory on the root disk.";
    };
    backupDir = mkOption {
      type = types.str;
      default = "${cfg.storageDir}/backups";
      defaultText = lib.literalExpression ''"''${config.spudbox.storageDir}/backups"'';
      description = "Where the local restic repository lives (on the media disks, not the boot disk).";
    };

    cacheDrives = drives "Drives pooled at cacheDir.";
    storageDrives = drives "Drives pooled at storageDir.";
    backupDrives = drives "Drives pooled at backupDir.";

    plexPort = port 32400 "Plex";
    tautulliPort = port 8181 "Tautulli";
    sonarrPort = port 8989 "Sonarr";
    radarrPort = port 7878 "Radarr";
    bazarrPort = port 6767 "Bazarr";
    sabnzbdPort = port 8081 "SABnzbd";
    caddyAdminPort = port 2019 "Caddy admin API";
    jellyseerrPort = port 5055 "Jellyseerr (seerr)";
    homepagePort = port 3000 "Homepage dashboard";
    transmission.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Run the standalone Transmission torrent client and Flood UI.";
    };
    transmissionPort = port 9091 "Transmission RPC/web UI";
    audiobookshelfPort = port 8000 "Audiobookshelf";
    homebridgePort = port 8581 "Homebridge UI";
    anibridgePort = port 4848 "AniBridge UI";
    driveStatusPort = port 9100 "drive-status JSON server";

    users = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            username = str "Login name.";
            sshPublicKey = str "Authorized SSH key.";
            superuser = mkOption {
              type = types.bool;
              default = false;
              description = "Member of wheel (passwordless sudo); admin in apps that have users.";
            };
          };
        }
      );
      description = ''
        Login users. SSH keys only; an optional password hash can be put in
        secrets/users/<name>/hashed (mkpasswd -m yescrypt).
      '';
    };

    usenet = {
      servers = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "news.example-provider.com" ];
        description = "Usenet server hostnames, in priority order. All share the login in secrets/usenet/{username,password}.";
      };
      port = port 563 "Usenet server port (TLS).";
      connections = mkOption {
        type = types.ints.positive;
        default = 20;
        description = "Connections per usenet server.";
      };
    };

    indexers = mkOption {
      type = types.listOf (
        types.submodule (
          { config, ... }:
          {
            options = {
              name = str "Indexer name, as shown in Sonarr and Radarr.";
              url = str "Newznab API base URL, e.g. https://api.nzbgeek.info/.";
              apiPath = mkOption {
                type = types.str;
                default = "/api";
                description = "Newznab API path.";
              };
              apiKeySecret = mkOption {
                type = types.str;
                default = "${lib.toLower config.name}/api-key";
                defaultText = lib.literalExpression ''"''${lib.toLower name}/api-key"'';
                description = "Secret file (under secretsDir) holding the indexer's API key.";
              };
            };
          }
        )
      );
      default = [ ];
      description = "Newznab (usenet) indexers added to Sonarr and Radarr.";
    };

    subtitleProviders = mkOption {
      type = types.listOf (
        types.enum [
          "opensubtitlescom"
          "assrt"
          "animetosho_net"
          "animetosho_xyz" # Compatibility with instances configured before Bazarr 1.6.3.
        ]
      );
      default = [ ];
      apply =
        providers: lib.unique (map (p: if p == "animetosho_xyz" then "animetosho_net" else p) providers);
      description = ''
        Bazarr subtitle providers. opensubtitlescom needs
        secrets/opensubtitles/{username,password}; assrt needs secrets/assrt/api-token;
        animetosho_net (anime: the subtitle tracks of fansub and Blu-ray
        releases) needs an AniDB HTTP API client, its name in
        secrets/anidb/client and its version in secrets/anidb/client-version.
      '';
    };

    tls = mkOption {
      type = types.enum [
        "cloudflare"
        "internal"
      ];
      default = "internal";
      description = ''
        Where the HTTPS certificate comes from. "cloudflare": a real wildcard
        certificate for *.<domain> from Let's Encrypt via a Cloudflare DNS
        challenge (needs secrets/cloudflare/api-token, a token with
        Zone:DNS:Edit). "internal": Caddy's own CA; browsers warn until you
        trust its root (/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt).
      '';
    };

    disableIPv6 = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Turn IPv6 off, so the torrent client doesn't announce a global IPv6
        address. NetworkManager re-enables it per profile, so
        networkmanager-ipv6-off also sets every wired profile to disabled.
      '';
    };

    bazarr.languageProfiles = mkOption {
      type = types.listOf (
        types.submodule {
          options = {
            name = str "Profile name.";
            languages = mkOption {
              type = types.listOf types.str;
              description = "ISO 639-1 codes, in order of preference.";
            };
          };
        }
      );
      default = [
        {
          name = "Default";
          languages = [ "en" ];
        }
      ];
      description = "Bazarr language profiles; the first is the default for new series and movies.";
    };

    homepage = {
      title = mkOption {
        type = types.str;
        default = "SpudBox";
        description = "Dashboard title.";
      };
      description = mkOption {
        type = types.str;
        default = "Home Server";
        description = "Dashboard description.";
      };
      bookmarks = mkOption {
        type = types.listOf (
          types.submodule {
            options = {
              title = str "Shown name.";
              href = str "Link.";
              description = str "Subtitle.";
              icon = str "homepage icon name, e.g. cloudflare or mdi-multimedia.";
            };
          }
        );
        default = [ ];
        description = "Bookmarks row under the services (provider dashboards, ...).";
      };
    };

    pushover.enable = mkEnableOption ''
      Pushover alerts when a setup unit, backup or timer job fails or a disk
      reports a SMART problem, and Jellyseerr request notifications. Needs secrets/pushover/{app-token,user-key}
    '';

    offsiteBackup = {
      enable = mkEnableOption ''
        copying each nightly local backup to an S3-compatible bucket
        (restic copy), then pruning and checking it. Needs
        secrets/r2/s3-credentials.env (AWS_ACCESS_KEY_ID=..., AWS_SECRET_ACCESS_KEY=...)
      '';
      repository = mkOption {
        type = types.str;
        example = "s3:https://<account>.r2.cloudflarestorage.com/<bucket>";
        description = "restic repository URL.";
      };
    };

    hddSpindown.enable = mkEnableOption ''
      spinning the storage drives down after 5 idle minutes (for drives that
      ignore hdparm -S), logging each spin-down and wake and what caused it
      (`sudo drive-wakes`), and their state on the dashboard. For rotating
      storageDrives only
    '';

    mediaFixup.enable = mkEnableOption ''
      media-fixup: on import, rewrite new videos some Plex clients
      can't play (Dolby Vision profile 5 to HDR10, DV8 stripped, SRT
      font tags). Needs an Intel iGPU (x86_64)
    '';

    homebridge = {
      enable = mkEnableOption "Homebridge (HomeKit bridge, in Docker)";
      dummySwitches = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "Dummy Door Switch" ];
        description = "Stateful homebridge-dummy switches created on first setup.";
      };
    };

    anibridge = {
      enable = mkEnableOption ''
        AniBridge (in Docker): the Plex owner's watch progress (status,
        episodes, rewatches, dates; not ratings) synced to their AniList,
        matched by TVDB/TMDB ID, checked every minute. Never deletes or
        lowers an AniList entry. Needs secrets/anilist/token (see
        docs/GUIDE.md)
      '';
      dryRun = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Log what AniBridge would change on AniList without changing it
          (`journalctl -u docker-anibridge`). Worth a first run with an
          AniList that already has history.
        '';
      };
    };

    autoUpdate = {
      enable = mkEnableOption ''
        deploying the newest commit of the instance repository every night,
        then running spudbox-test and rolling back if it fails. The server
        reads the repository with a deploy key it generates
        (secrets/auto-update/deploy-key): add its public key to the
        repository, read-only. See docs/GUIDE.md
      '';
      repository = mkOption {
        type = types.str;
        example = "git@github.com:you/spudbox-home.git";
        description = "The instance repository, as an SSH URL the deploy key can read.";
      };
      branch = mkOption {
        type = types.str;
        default = "main";
        description = "The branch to deploy.";
      };
      time = mkOption {
        type = types.str;
        default = "04:30";
        description = "When to check, as a systemd OnCalendar expression (server time). After the 02:30 backup.";
      };
      reboot = mkOption {
        type = types.bool;
        default = false;
        description = ''
          After the nightly check, reboot when the running kernel is older
          than the installed one (once Plex is idle), then run spudbox-test
          again (an alert if it fails). With systemd-boot the new kernel is
          booted once, the old system staying the default entry, so a kernel
          that panics or hangs comes back on the old one (kernel panic=10 and
          the hardware watchdog; a hang where neither fires needs a power
          cycle). A kernel that didn't boot isn't tried again by itself. The
          reboot ends Claude Code sessions running on the server.
        '';
      };
    };

    codex = {
      enable = mkEnableOption "Codex Remote Control at boot (see docs/GUIDE.md for pairing and user privileges)";
      user = mkOption {
        type = types.str;
        description = "Login user whose Codex account and pairing to use.";
      };
    };

    claudeCode = {
      enable = mkEnableOption ''
        Claude Code Remote Control as a service, so the server can be driven
        from the Claude app. Runs as `user`; if that user is a superuser,
        Claude sessions have root. One-time login: see docs/GUIDE.md
      '';
      user = mkOption {
        type = types.str;
        description = "Login user the service runs as (one of `users`).";
      };
      name = mkOption {
        type = types.str;
        default = "spudbox";
        description = "Session name shown in the Claude app.";
      };
    };

    claudeDesktop = {
      enable = mkEnableOption ''
        Claude Desktop and Google Chrome (with the Claude extension) on a
        virtual display, signed in to your Claude account, so Claude (Duet,
        the app, claude.ai) can use this server's Chrome from anywhere. Runs
        as `user`, with that user's Claude and Chrome profiles. x86_64 only.
        One-time sign-in over VNC: see docs/GUIDE.md
      '';
      user = mkOption {
        type = types.str;
        description = "Login user the app and Chrome run as (one of `users`).";
      };
    };

    dataMounts = mkOption {
      type = types.attrsOf types.anything;
      internal = true;
      readOnly = true;
      description = "The fileSystems entries for the data drives and their pools (storage.nix); a VM test mounts them too.";
    };

    features = mkOption {
      type = types.listOf types.str;
      internal = true;
      readOnly = true;
      description = "Enabled optional features, exported to spudbox-test as FEATURES.";
    };
  };

  config.spudbox.features =
    lib.optional cfg.pushover.enable "pushover"
    ++ lib.optional cfg.offsiteBackup.enable "offsite-backup"
    ++ lib.optional cfg.hddSpindown.enable "hdd-spindown"
    ++ lib.optional cfg.mediaFixup.enable "media-fixup"
    ++ lib.optional cfg.transmission.enable "transmission"
    ++ lib.optional cfg.homebridge.enable "homebridge"
    ++ lib.optional cfg.anibridge.enable "anibridge"
    ++ lib.optional cfg.autoUpdate.enable "auto-update"
    ++ lib.optional (cfg.autoUpdate.enable && cfg.autoUpdate.reboot) "auto-reboot"
    ++ lib.optional cfg.codex.enable "codex"
    ++ lib.optional cfg.claudeCode.enable "claude-code"
    ++ lib.optional cfg.claudeDesktop.enable "claude-desktop"
    ++ lib.optional cfg.disableIPv6 "no-ipv6"
    ++ lib.optional (cfg.tls == "cloudflare") "tls-cloudflare";
}
