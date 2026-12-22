{
  config,
  apps,
  lib,
  pkgs,
  ...
}:

# Nightly restic backup of /var/lib (app configs + databases; media is not
# backed up, it's re-downloadable and the *arr DBs record what we had).
#
#   restic-backups-local  02:30, services stopped, -> ${backupDir}/restic (HDD)
#   restic-backups-r2     on local success, `restic copy` -> an S3 bucket such
#                         as Cloudflare R2 (spudbox.offsiteBackup)
#
# Both repos share secrets/restic/password (generated on first boot unless
# supplied) — keep a copy in a password manager; without it the backups can't
# be decrypted. `sudo spudbox-restore` puts a snapshot's app state back.
let
  cfg = config.spudbox;
  inherit (cfg) backupDir secretsDir;
  localRepo = "${backupDir}/restic";
  passwordFile = "${secretsDir}/restic/password";
  restic = "${pkgs.restic}/bin/restic";

  # Stopped for a consistent copy of their SQLite DBs.
  stoppedServices = map (app: app.unit) (lib.attrValues (lib.filterAttrs (_: app: app.stop) apps));

  restartMarker = "/run/restic-backups-local/apps-stopped";
  startApps = "${pkgs.systemd}/bin/systemctl start ${toString stoppedServices}";
  pruneOpts = [
    "--keep-daily 7"
    "--keep-weekly 4"
    "--keep-monthly 12"
  ];
  # What spudbox-restore puts back: each app's state dir under /var/lib, and
  # the secrets (the restored apps match the secrets they were backed up
  # with, e.g. Audiobookshelf's root password).
  # dir under /var/lib -> the service that runs as its owner.
  appStateDirs =
    lib.mapAttrs' (_: app: lib.nameValuePair app.state app.unit) (
      lib.filterAttrs (_: app: app.state != null) apps
    )
    // lib.optionalAttrs cfg.mediaFixup.enable { media-fixup = "media-fixup"; };

  restoreScript = pkgs.writeShellApplication {
    name = "spudbox-restore";
    runtimeInputs = with pkgs; [
      coreutils
      rsync
      systemd
    ];
    runtimeEnv = {
      inherit secretsDir;
      offsite = lib.boolToString cfg.offsiteBackup.enable;
      stoppedServices = toString stoppedServices;
      owners = pkgs.writeText "restore-owners" (
        lib.concatLines (lib.mapAttrsToList (dir: unit: "${dir} ${unit}") appStateDirs)
      );
    };
    text = builtins.readFile ./restore.sh;
  };
in
{
  environment.systemPackages = [
    pkgs.restic
    restoreScript
  ];

  services.restic.backups = {
    local = {
      repository = localRepo;
      inherit passwordFile;
      initialize = true;
      createWrapper = true;
      paths = [ "/var/lib" ];
      # Things each app rebuilds or re-downloads by itself: caches, poster
      # art, logs, and the apps' own backup copies (~1 GB, mostly Radarr's
      # MediaCover). Plex's Metadata and Media stay: slow to regenerate.
      exclude = [
        "/var/lib/docker"
        "/var/lib/systemd/coredump"
        "/var/lib/plex/Plex Media Server/Cache"
        "/var/lib/plex/Plex Media Server/Logs"
        "/var/lib/plex/Plex Media Server/Crash Reports"
        "/var/lib/plex/Plex Media Server/Plug-in Support/Caches"
        "/var/lib/radarr/.config/Radarr/MediaCover"
        "/var/lib/radarr/.config/Radarr/logs"
        "/var/lib/radarr/.config/Radarr/Backups"
        "/var/lib/sonarr/.config/NzbDrone/MediaCover"
        "/var/lib/sonarr/.config/NzbDrone/logs"
        "/var/lib/sonarr/.config/NzbDrone/Backups"
        "/var/lib/plexpy/logs"
        "/var/lib/plexpy/backups"
        "/var/lib/bazarr/log"
        "/var/lib/bazarr/backup"
        "/var/lib/anibridge/logs"
      ];
      backupPrepareCommand = ''
        ${pkgs.coreutils}/bin/mkdir -p ${backupDir}
        ${pkgs.coreutils}/bin/chmod 700 ${backupDir}
      '';
      # ExecStopPost also runs after a failed or interrupted snapshot.
      backupCleanupCommand = ''
        if [ -e ${restartMarker} ]; then
          ${startApps}
        fi
      '';
      timerConfig = {
        OnCalendar = "*-*-* 02:30:00";
        Persistent = true;
      };
    };
  }
  // lib.optionalAttrs cfg.offsiteBackup.enable {
    # No paths: the module's "prepare" hook copies the local snapshots up,
    # then the unit prunes and checks the R2 repo. Services stay up.
    r2 = {
      inherit (cfg.offsiteBackup) repository;
      inherit passwordFile pruneOpts;
      environmentFile = "${secretsDir}/r2/s3-credentials.env";
      createWrapper = true;
      runCheck = true;
      timerConfig = null;
      backupPrepareCommand = ''
        if ! ${restic} cat config >/dev/null 2>&1; then
          ${restic} init --copy-chunker-params \
            --from-repo ${localRepo} --from-password-file ${passwordFile}
        fi
        ${restic} copy --from-repo ${localRepo} --from-password-file ${passwordFile}
      '';
    };
  };

  # Only root should be able to block local retention by holding this lock.
  systemd.tmpfiles.rules = [ "f /run/spudbox-restic-local.lock 0600 root root -" ];

  systemd.services = {
    restic-backups-local = {
      # /mnt/storage is mounted nofail; never back up onto the NVMe by accident.
      unitConfig.RequiresMountsFor = [ backupDir ];
      # NixOS prepares the repo in ExecStartPre. Stop only for its backup
      # command, then restart before retention. Keep pruning in this oneshot
      # so failures alert and the R2 copy never races a scheduled prune.
      serviceConfig.ExecStart = lib.mkMerge [
        (lib.mkBefore [
          "${pkgs.coreutils}/bin/touch ${restartMarker}"
          "${pkgs.systemd}/bin/systemctl stop ${toString stoppedServices}"
        ])
        (lib.mkAfter [
          startApps
          "${pkgs.coreutils}/bin/rm -f ${restartMarker}"
          "${restic} unlock"
          # The read-only age probe takes the shared side of this lock.
          "${pkgs.util-linux}/bin/flock /run/spudbox-restic-local.lock ${restic} forget --prune ${toString pruneOpts}"
        ])
      ];
      onSuccess = lib.optional cfg.offsiteBackup.enable "restic-backups-r2.service";
    };
    restic-backups-r2 = lib.mkIf cfg.offsiteBackup.enable {
      unitConfig.RequiresMountsFor = [ backupDir ];
    };
  };
}
