# A fresh install in a VM, offline: the template's settings plus a blank
# data disk. Run with `nix build .#checks.x86_64-linux.vm` (or `nix flake
# check`); takes several minutes. Without internet, everything that needs
# plex.tv (plex-config, then Tautulli's Plex link, Jellyseerr, homepage) is
# expected to fail and isn't checked here.
{ pkgs, module }:

pkgs.testers.runNixOSTest {
  name = "spudbox";
  # The module sets nixpkgs.overlays (Plex) and allowUnfree itself.
  node.pkgsReadOnly = false;

  nodes.machine =
    { config, lib, ... }:
    {
      imports = [
        module
        ../template/spudbox.nix
      ];
      # Simulate a paired CLI offline. Alice never logs in to this VM.
      spudbox = {
        transmission.enable = false;
        codex = {
          enable = true;
          user = "alice";
        };
        storageDrives = [
          {
            device = "/dev/vdb";
            partition = "/dev/vdb1";
            mount = "/mnt/storage1";
          }
        ];
      };
      nixpkgs.overlays = [
        (_final: prev: {
          codex = prev.writeShellScriptBin "codex" ''
            case "$*" in
              "login status") exit 0 ;;
              "remote-control start") touch "$HOME/codex-running" ;;
              "remote-control stop") rm -f "$HOME/codex-running" ;;
              "app-server daemon version")
                test -e "$HOME/codex-running" || exit 1
                echo '{"status":"running"}' ;;
              *) exit 1 ;;
            esac
          '';
        })
      ];
      virtualisation = {
        # A test VM replaces fileSystems with its own; add the data mounts.
        fileSystems = config.spudbox.dataMounts;
        # Over 4 GB: mergerfs skips branches with less free space (minfreespace).
        emptyDiskImages = [ 8192 ];
        memorySize = 4096;
        diskSize = 8192;
        cores = 2;
      };
      # The test VM boots its kernel directly.
      boot.loader.systemd-boot.enable = lib.mkForce false;
      # A placeholder plex.tv login, so spudbox-secrets finds every required
      # secret (signing in fails offline anyway).
      systemd.tmpfiles.rules = [
        "d /var/lib/secrets/plex 0700 root root -"
        "f /var/lib/secrets/plex/username 0600 root root - test"
        "f /var/lib/secrets/plex/password 0600 root root - test"
      ];
      systemd.services = {
        spudbox-secrets.after = [ "systemd-tmpfiles-setup.service" ];
        # No plex.tv token offline. Skip the dashboard so the backup can
        # exercise a successful app restart followed by retention.
        homepage-dashboard.unitConfig.ConditionPathExists = "/var/lib/secrets/plex/token";
        restic-backups-local.preStart = lib.mkAfter ''
          if [ -e /run/fail-backup ]; then
            echo /missing-input >/run/restic-backups-local/includes
          fi
        '';
      };
    };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("disabled downloads have no units, login or proxy"):
        for unit in ["transmission.service", "radarr-auto-import.timer", "sabnzbd-resume.timer"]:
            machine.succeed(f"test $(systemctl show -p LoadState --value {unit}) = not-found")
        machine.fail("test -e /var/lib/secrets/transmission/password")
        machine.fail("grep -q transmission.example.com /etc/caddy/caddy_config")

    with subtest("Codex starts without a login and recovers a missing daemon"):
        machine.wait_until_succeeds("test -f /home/alice/codex-running", timeout=120)
        ctl = "systemctl --user --machine=alice@.host"
        machine.succeed(f"{ctl} is-active codex-remote-check.timer")
        machine.succeed("rm /home/alice/codex-running")
        machine.succeed(f"{ctl} start codex-remote-check.service")
        machine.succeed("test -f /home/alice/codex-running")
        machine.succeed(f"{ctl} stop codex-remote-control.service")
        machine.succeed(f"{ctl} start codex-remote-check.service")
        machine.fail("test -f /home/alice/codex-running")

    with subtest("internal secrets are generated, none required are missing"):
        machine.succeed("journalctl -u spudbox-secrets | grep -q 'All required secrets present'")
        machine.succeed("test -s /var/lib/secrets/sonarr/api-key -a -s /var/lib/secrets/restic/password")
        machine.succeed("test \"$(stat -c %a /var/lib/secrets)\" = 700")

    with subtest("the blank data disk is partitioned, formatted and pooled"):
        machine.wait_for_unit("mnt-storage.mount")
        machine.succeed("findmnt -no FSTYPE --mountpoint /mnt/storage1 | grep -qx xfs")
        machine.succeed("findmnt -no FSTYPE --mountpoint /mnt/storage | grep -qx fuse.mergerfs")
        machine.wait_for_unit("create-dirs.service")
        machine.succeed("test -d /mnt/storage1/data/media/movies")

    with subtest("packaged pytest checks report success and propagate failures"):
        summary = machine.succeed("spudbox-test storage").strip().splitlines()[-1]
        assert summary.endswith(" passed, 0 failed") and not summary.startswith("0 passed")
        machine.fail("spudbox-test unknown_category")
        machine.succeed("sed 's|^BACKUP_DIR=.*|BACKUP_DIR=/missing-directory|' /etc/spudbox/env >/tmp/test-env")
        failure = machine.fail("SPUDBOX_ENV=/tmp/test-env spudbox-test storage")
        assert "FAIL" in failure and failure.strip().endswith("1 failed")

    with subtest("setup units that need no internet succeed"):
        for unit in ["sonarr-config", "radarr-config", "bazarr-config", "audiobookshelf-access",
                     "networkmanager-ipv6-off"]:
            machine.wait_for_unit(f"{unit}.service", timeout=600)

    with subtest("Homepage can read the new Audiobooks library after setup runs again"):
        machine.succeed("systemctl restart audiobookshelf-access.service")
        machine.succeed("""
            printf 'Authorization: Bearer %s' "$(cat /var/lib/secrets/audiobookshelf/apikey)" |
                curl -fsS -H @- http://127.0.0.1:8000/api/libraries |
                jq -e '[.libraries[].name] == ["Audiobooks"]' >/dev/null
        """)

    with subtest("IPv6 is off, including in NetworkManager's wired profiles"):
        machine.succeed("test \"$(sysctl -n net.ipv6.conf.all.disable_ipv6)\" = 1")
        machine.succeed(
            "nmcli -t -f UUID,TYPE connection show | awk -F: '$2 == \"802-3-ethernet\" {print $1}'"
            " | while read -r u; do test \"$(nmcli -g ipv6.method connection show $u)\" = disabled; done"
        )

    with subtest("web UIs: loopback only, behind Caddy with its own CA, logins required"):
        machine.wait_for_open_port(443)
        ca = "/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt"
        machine.wait_until_succeeds(
            f"curl -sf --cacert {ca} --resolve sonarr.example.com:443:127.0.0.1"
            " -o /dev/null https://sonarr.example.com/login", timeout=120)
        machine.succeed("test \"$(curl -s -o /dev/null -w '%{http_code}' localhost:8989/api/v3/system/status)\" = 401")
        machine.succeed("ss -tlnH 'sport = :8989' | awk '{print $4}' | grep -qx '127.0.0.1:8989'")

    with subtest("concurrent probes preserve category selection and failures"):
        machine.succeed("cp /etc/spudbox/env /tmp/probe-env && echo 'declare -a CADDY_HOSTS=(sonarr radarr)' >>/tmp/probe-env")
        command = "SPUDBOX_ENV=/tmp/probe-env spudbox-test caddy"
        machine.wait_until_succeeds(command, timeout=60)
        assert machine.succeed(command).strip().endswith("2 passed, 0 failed")
        machine.succeed("echo 'DOMAIN=wrong.invalid' >>/tmp/probe-env")
        failure = machine.fail(command)
        assert failure.count("FAIL") == 2 and failure.strip().endswith("0 passed, 2 failed")

    with subtest("a nightly backup, then spudbox-restore puts the state back"):
        # Hold the same shared lock as the freshness probe. Apps must be
        # back up by the time the pruning step waits for exclusive access.
        machine.succeed("systemd-run --unit=hold-prune --setenv=PATH=/run/current-system/sw/bin:/bin flock -s /run/spudbox-restic-local.lock "
                        "sh -c 'touch /run/holding-lock; exec sleep 180'")
        machine.wait_until_succeeds("test -e /run/holding-lock", timeout=15)
        machine.succeed("systemctl start --no-block restic-backups-local")
        machine.wait_until_succeeds(
            "pid=$(systemctl show -p MainPID --value restic-backups-local); "
            "grep -qx flock /proc/$pid/comm", timeout=120)
        machine.succeed("systemctl is-active sonarr.service")
        machine.succeed("systemctl stop hold-prune")
        machine.wait_until_succeeds("systemctl show -p ActiveState --value restic-backups-local | grep -qx inactive")
        machine.succeed("spudbox-test backups")
        machine.succeed("test \"$(restic-local snapshots --json | jq length)\" -ge 1")
        machine.succeed("touch /var/lib/sonarr/after-the-backup")
        machine.succeed("timeout 900 spudbox-restore --yes", timeout=960)
        machine.fail("test -e /var/lib/sonarr/after-the-backup")
        machine.wait_for_unit("sonarr.service")
        machine.wait_for_unit("sonarr-config.service", timeout=600)
        machine.succeed("test \"$(stat -c %U /var/lib/sonarr/.config/NzbDrone/config.xml)\" = sonarr")

    with subtest("a failed snapshot still restarts the apps"):
        machine.succeed("touch /run/fail-backup")
        machine.fail("systemctl start restic-backups-local")
        machine.succeed("systemctl is-active sonarr.service")
        machine.fail("test -e /run/restic-backups-local/apps-stopped")
  '';
}
