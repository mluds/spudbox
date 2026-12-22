{
  config,
  lib,
  pkgs,
  ...
}:

# autoUpdate: every night, deploy the instance repository's newest commit on
# its branch, as `./deploy.sh` would (no secrets: those stay as deployed),
# then run spudbox-test and roll back if it fails. With daily GitHub Actions
# updating the module's pins (update.yml) and the module in the
# instance's flake.lock (template/.github/workflows/update-lock.yml), the
# server keeps itself current.
#
# It only moves forward along the branch: if the running system was
# deployed by hand from uncommitted changes, or from a commit that isn't on
# the branch, it leaves it alone (and fails, so an alert goes out, once
# that has lasted three days). A commit that failed its tests isn't retried.
#
# autoUpdate.reboot: when the running kernel (or its modules or initrd) is
# older than the installed one, it then reboots, once Plex is idle. With
# systemd-boot the new system is booted once, with the system that was
# running left as the default entry, so a kernel that panics (panic=10) or
# hangs (the hardware watchdog) comes back up on the old one. After the
# boot, spudbox-reboot-check runs spudbox-test, makes the newest entry the
# default again, and alerts if the tests fail or the server came back on the
# old system. A kernel that didn't boot isn't tried again by itself.
let
  cfg = config.spudbox.autoUpdate;
  inherit (config.spudbox) secretsDir plexPort;
  systemdBoot = config.boot.loader.systemd-boot.enable;

  waitForApps = pkgs.writeShellApplication {
    name = "wait-for-apps";
    runtimeInputs = [ pkgs.curl ];
    text = builtins.readFile ../template/wait-for-apps.sh;
  };

  script = pkgs.writeShellApplication {
    name = "spudbox-auto-update";
    runtimeInputs = with pkgs; [
      waitForApps
      coreutils
      curl
      jq
      gitMinimal
      gnutar
      openssh
      config.nix.package
      config.systemd.package
      config.system.build.nixos-rebuild
    ];
    runtimeEnv = {
      inherit secretsDir;
      plexPort = toString plexPort;
      inherit (cfg) repository branch;
      reboot = lib.boolToString cfg.reboot;
      systemdBoot = lib.boolToString systemdBoot;
    };
    text = builtins.readFile ./auto-update.sh;
  };
in
lib.mkIf cfg.enable {
  # The deploy key reaches the repository over SSH; GitHub's host key
  # (https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints).
  programs.ssh.knownHosts."github.com".publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

  # For spudbox-test.
  environment.etc."spudbox/env".text = lib.concatLines [
    (lib.toShellVar "AUTO_UPDATE_REPOSITORY" cfg.repository)
    (lib.toShellVar "AUTO_UPDATE_BRANCH" cfg.branch)
  ];

  # With reboot: a kernel that panics or hangs reboots (onto the old system,
  # see above) instead of waiting for someone to power-cycle it. The
  # watchdog only works where the board has one (/dev/watchdog).
  boot.kernelParams = lib.mkIf cfg.reboot [ "panic=10" ];

  systemd = {
    settings.Manager.RuntimeWatchdogSec = lib.mkIf cfg.reboot (lib.mkDefault "30s");

    services.spudbox-auto-update = {
      description = "Deploy the newest spudbox instance commit";
      # A switch must not restart the unit that's running the switch.
      restartIfChanged = false;
      # The nightly backup stops the apps at 02:30.
      after = [
        "network-online.target"
        "restic-backups-local.service"
        "restic-backups-r2.service"
      ];
      wants = [ "network-online.target" ];
      environment.HOME = "/root";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe script;
        StateDirectory = "spudbox-auto-update";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "spudbox-auto-update";
      };
    };

    # Not in notify.nix's ALERT_UNITS: spudbox-test fails on those when
    # they've failed, and that would roll back every update after one bad boot.
    services.spudbox-reboot-check = lib.mkIf cfg.reboot {
      description = "Test the server after spudbox-auto-update rebooted it";
      wantedBy = [ "multi-user.target" ];
      after = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "/var/lib/spudbox-auto-update/reboot";
      restartIfChanged = false;
      inherit (config.spudbox) onFailure;
      environment.HOME = "/root";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe script} --after-reboot";
        StateDirectory = "spudbox-auto-update";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "spudbox-reboot-check";
      };
    };

    timers.spudbox-auto-update = {
      wantedBy = [ "timers.target" ];
      timerConfig.OnCalendar = cfg.time;
    };
  };
}
