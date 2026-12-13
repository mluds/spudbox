{
  config,
  lib,
  pkgs,
  helpers,
  ...
}:

let
  inherit (config.spudbox)
    secretsDir
    storageDir
    plexPort
    domain
    ;

  configScript = pkgs.writers.writePython3Bin "plex-config" {
    libraries = with pkgs.python3Packages; [
      plexapi
      requests
    ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./plex-config.py);

  # Plex runs the newest release, ahead of nixpkgs: plex.json is the version
  # and its .debs' hashes, which scripts/update-plex.sh rewrites (the daily
  # update workflow runs it; see "Pinned versions" in CLAUDE.md).
  pin = lib.importJSON ./plex.json;
  debArch = {
    x86_64-linux = "amd64";
    aarch64-linux = "arm64";
  };
in
{
  nixpkgs.overlays = [
    (final: prev: {
      plexRaw = prev.plexRaw.overrideAttrs (_: {
        inherit (pin) version;
        src =
          let
            arch = debArch.${final.stdenv.hostPlatform.system};
          in
          prev.fetchurl {
            url = "https://downloads.plex.tv/plex-media-server-new/${pin.version}/debian/plexmediaserver_${pin.version}_${arch}.deb";
            hash = pin.hashes.${arch};
          };
      });
    })
  ];

  services.plex = {
    enable = true;
    user = "plex";
    group = "media";
    openFirewall = true;
    # The iGPU for hardware transcoding, instead of every device ("*")
    accelerationDevices = [ "char-drm" ];
  };

  # HDHomeRun tuners answer Plex's discovery broadcast (UDP to port 65001)
  # from their port 65001. Conntrack can't tie a reply to a broadcast, so the
  # firewall dropped them, and Plex never noticed a tuner that changed IP (its
  # Live TV failed with "Couldn't find channel ... URL"). Accepted only from
  # private addresses. Inserted, since the chain already ends in its refuse.
  networking.firewall = {
    extraCommands = ''
      iptables -I nixos-fw -p udp --sport 65001 -s 10.0.0.0/8,172.16.0.0/12,192.168.0.0/16 -j nixos-fw-accept
    '';
    extraStopCommands = ''
      iptables -D nixos-fw -p udp --sport 65001 -s 10.0.0.0/8,172.16.0.0/12,192.168.0.0/16 -j nixos-fw-accept 2>/dev/null || true
    '';
  };

  systemd = {
    # Plex state (databases, Preferences.xml with its token) is private
    tmpfiles.rules = [ "d ${config.services.plex.dataDir} 0700 plex media -" ];

    services = {
      # On top of the module's own hardening (MemoryDenyWriteExecute,
      # ProtectSystem, ...). RestrictNamespaces stays off, as upstream notes.
      plex.serviceConfig = {
        CapabilityBoundingSet = "";
        # Plex sends its debug output to stdout too (~1,900 lines an hour) and
        # keeps full logs in its own Logs dir; the journal gets info and up.
        LogLevelMax = "info";
        ProtectProc = "invisible";
        ProtectKernelLogs = true;
        ProtectClock = true;
        ProtectHostname = true;
        SystemCallArchitectures = "native";
        # The main process is the FHS env's bwrap, not Plex. The module's
        # KillSignal (SIGQUIT, to the whole cgroup) made bwrap dump core (the
        # unit ended "failed") and, through --die-with-parent, SIGKILL Plex
        # mid-shutdown, so its transcoder and EasyAudioEncode were left until
        # the 90 s stop timeout. Signal only Plex (bwrap's one child) and wait:
        # it stops its own helpers, and bwrap exits with it. Anything left
        # still gets KillSignal afterwards.
        ExecStop = lib.getExe (
          pkgs.writeShellApplication {
            name = "plex-stop";
            runtimeInputs = with pkgs; [
              coreutils
              procps
            ];
            text = ''
              pkill -QUIT -P "''${MAINPID:-0}" || exit 0
              while kill -0 "$MAINPID" 2>/dev/null; do sleep 0.2; done
            '';
          }
        );
      };

      plex-config = {
        description = "Configure Plex libraries and settings after startup";
        # Wants, not Requires: the nightly backup stops Plex, and Requires=
        # would deactivate this unit until the next switch.
        after = [ "plex.service" ];
        wants = [ "plex.service" ];
        wantedBy = [ "multi-user.target" ];

        serviceConfig = {
          Environment = [
            "SECRETS_DIR=${secretsDir}"
            "MEDIA_DIR=${storageDir}/data/media"
            "PLEX_URL=http://localhost:${toString plexPort}"
            "PLEX_ACCESS_URL=https://plex.${domain}"
          ];

          ExecStartPre = "${helpers}/bin/wait-for-http http://localhost:${toString plexPort}/identity 1";
          ExecStart = lib.getExe configScript;
        };
      };
    };
  };
}
