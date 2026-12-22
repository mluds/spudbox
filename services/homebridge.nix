{
  config,
  lib,
  pkgs,
  helpers,
  ...
}:

let
  cfg = config.spudbox;
  inherit (cfg)
    homebridgePort
    secretsDir
    ;

  # spudbox.homebridge.dummySwitches, added on first setup
  dummySwitch = {
    platform = "HomebridgeDummy";
    name = "HomebridgeDummy";
    accessories = map (name: {
      type = "Switch";
      inherit name;
      stateful = true;
    }) cfg.homebridge.dummySwitches;
  };

  configScript = pkgs.writeShellApplication {
    name = "homebridge-config";
    runtimeInputs = with pkgs; [
      curl
      jq
      docker
      helpers
    ];
    text =
      lib.toShellVars {
        inherit secretsDir;
        homebridgePort = toString homebridgePort;
        dummySwitch = lib.optionalString (cfg.homebridge.dummySwitches != [ ]) (
          builtins.toJSON dummySwitch
        );
      }
      + "\n"
      + builtins.readFile ./homebridge-config.sh;
  };
in
lib.mkIf cfg.homebridge.enable {
  virtualisation.docker.autoPrune.enable = true;
  virtualisation.oci-containers = {
    backend = "docker";
    containers.homebridge = {
      # Keep the existing service, container name, host mDNS and pairing data.
      serviceName = "homebridge";
      inherit (lib.importJSON ./homebridge.json) image;
      volumes = [ "/var/lib/homebridge/volumes:/homebridge" ];
      environment = {
        HOMEBRIDGE_CONFIG_UI = "1";
        HOMEBRIDGE_CONFIG_UI_PORT = toString homebridgePort;
      }
      // lib.optionalAttrs (config.time.timeZone != null) { TZ = config.time.timeZone; };
      log-driver = "json-file";
      extraOptions = [
        "--network=host"
        "--log-opt=max-size=10mb"
        "--log-opt=max-file=1"
      ];
    };
  };

  systemd = {
    tmpfiles.rules = [
      # Private: volumes/ holds auth.json and config.json (container runs as root)
      "d /var/lib/homebridge 0700 root root -"
      "d /var/lib/homebridge/volumes 0700 root root -"
    ];

    services.homebridge.serviceConfig.Restart = lib.mkForce "always";

    services.homebridge-config = {
      description = "Configure Homebridge";
      after = [ "homebridge.service" ];
      wants = [ "homebridge.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = lib.getExe configScript;
    };
  };

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    settings = {
      reflector.enable-reflector = true;
      publish = {
        disable-publishing = false;
        publish-addresses = true;
      };
    };
  };

  # The UI port (homebridgePort) stays closed: the UI is served over TLS by
  # Caddy at https://homebridge.<domain>, which reaches it via loopback.
  networking.firewall = {
    allowedTCPPorts = [
      51215 # homebridge HAP bridge port
    ];
    allowedUDPPorts = [
      5353 # mDNS/Bonjour discovery
    ];
  };
}
