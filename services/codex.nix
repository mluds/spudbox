{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.spudbox.codex;
  inherit (cfg) user;
  codex = lib.getExe pkgs.codex;
  unitConfig.ConditionUser = user;
  # The launcher exits after starting a separate daemon. Only recover a
  # missing daemon while the owner has left the service active.
  check = pkgs.writeShellApplication {
    name = "codex-remote-check";
    runtimeInputs = [
      pkgs.systemd
      pkgs.jq
      pkgs.coreutils
    ];
    text = ''
      systemctl --user is-active --quiet codex-remote-control.service || exit 0
      if ! timeout 20 ${codex} app-server daemon version | jq -e '.status == "running"' >/dev/null; then
        systemctl --user reload codex-remote-control.service
      fi
    '';
  };
in
lib.mkIf cfg.enable {
  assertions = [
    {
      assertion = lib.any (u: u.username == user) config.spudbox.users;
      message = "spudbox.codex.user must be a spudbox login user.";
    }
  ];
  environment.systemPackages = [ pkgs.codex ];
  users.users.${user}.linger = true;
  systemd.user = {
    services = {
      codex-remote-control = {
        inherit unitConfig;
        description = "Codex Remote Control";
        wantedBy = [ "default.target" ];
        path = [
          "/run/wrappers"
          "/run/current-system/sw"
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          WorkingDirectory = "-%h/workspace";
          # No startup or pairing prompts on a fresh, unsigned-in server.
          ExecCondition = "${codex} login status";
          ExecStart = "${codex} remote-control start";
          ExecReload = "${codex} remote-control start";
          ExecStop = "${codex} remote-control stop";
          StandardOutput = "null";
          StandardError = "null";
          Restart = "on-failure";
          RestartSec = "30s";
          TimeoutStartSec = "120s";
          TimeoutStopSec = "75s";
        };
      };
      codex-remote-check = {
        inherit unitConfig;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe check;
        };
      };
    };
    timers.codex-remote-check = {
      inherit unitConfig;
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnStartupSec = "2min";
        OnUnitActiveSec = "2min";
      };
    };
  };
}
