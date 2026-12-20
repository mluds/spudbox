{
  config,
  lib,
  pkgs,
  ...
}:

# Claude Desktop (the official Linux beta, from Anthropic's apt repository)
# and Google Chrome with the Claude extension, on a virtual display
# (spudbox.claudeDesktop; x86_64). Signed in to the owner's Claude account,
# the Chrome shows up in it as a connected browser, so Claude Duet and
# Claude's other surfaces can drive it from anywhere. One-time sign-in over
# VNC: see docs/GUIDE.md ("Claude Desktop and Chrome on the server").
#
# Runs as spudbox.claudeDesktop.user, with that user's Claude and Chrome
# profiles (~/.config/Claude, ~/.config/google-chrome). Whoever controls the
# Claude account can browse as that Chrome (its sign-ins included), and the
# desktop app can run Claude Code sessions as the user.
#
# One unit: the display, window manager, keyring, VNC, the app and Chrome
# all start together, and if any of them exits the unit restarts all of them.
let
  cfg = config.spudbox.claudeDesktop;
  inherit (cfg) user;
  inherit (config.spudbox) secretsDir;
  home = config.users.users.${user}.home;

  display = ":5";
  runDir = "/run/claude-desktop";

  # The app's version and the hash of its .deb: claude-desktop.json, which
  # scripts/update-claude-desktop.sh rewrites (see "Pinned versions" in
  # CLAUDE.md).
  pin = lib.importJSON ./claude-desktop.json;
  claude-desktop = pkgs.stdenvNoCC.mkDerivation {
    pname = "claude-desktop";
    inherit (pin) version;
    src = pkgs.fetchurl {
      url = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/claude-desktop_${pin.version}_amd64.deb";
      inherit (pin) hash;
    };
    nativeBuildInputs = [ pkgs.dpkg ];
    dontUnpack = true;
    # Prebuilt Electron app: it runs inside the FHS env below, as shipped.
    dontPatchELF = true;
    dontStrip = true;
    # Without the setuid bit (the store can't hold it) chrome-sandbox is
    # unused; Electron sandboxes with user namespaces instead.
    installPhase = ''
      mkdir -p $out
      dpkg-deb --fsys-tarfile $src | tar -x --no-same-permissions --no-same-owner -C $out
      mv $out/usr/* $out/ && rmdir $out/usr
    '';
  };

  # Everything inside runs as on Debian: the app's prebuilt binaries (its
  # native module needs libpipewire, or it refuses to write its own config
  # dir), Chrome, and the native-messaging host Chrome starts from the app.
  session = pkgs.buildFHSEnv {
    name = "claude-desktop-session";
    targetPkgs =
      p: with p; [
        claude-desktop
        google-chrome
        # The app's libraries (the .deb's Depends and Recommends)
        gtk3
        glib
        nss
        nspr
        libnotify
        xdg-utils
        at-spi2-atk
        at-spi2-core
        libdrm
        mesa
        libgbm
        libsecret
        util-linux
        alsa-lib
        libpulseaudio
        pipewire
        libayatana-appindicator
        cups
        dbus
        expat
        libxkbcommon
        pango
        cairo
        gdk-pixbuf
        systemd
        zlib
        libGL
        vulkan-loader
        libx11
        libxcomposite
        libxdamage
        libxext
        libxfixes
        libxrandr
        libxtst
        libxshmfence
        libxcb
        libxi
        libxcursor
        # The session
        xorg-server
        xauth
        openbox
        gnome-keyring
        x11vnc
        coreutils
        bash
      ];
    runScript = pkgs.writeShellScript "claude-desktop-session" ''
      set -euo pipefail
      export DISPLAY=${display}
      export XAUTHORITY=${runDir}/Xauthority
      creds=$CREDENTIALS_DIRECTORY

      # Only holders of this cookie (the user, root) can use the display;
      # the socket in /tmp is this unit's alone (PrivateTmp), the abstract
      # one needs the cookie. The cookie goes in on stdin, not argv.
      (umask 077 && : >"$XAUTHORITY")
      printf 'add %s . %s\n' "$DISPLAY" "$(mcookie)" | xauth -q -f "$XAUTHORITY" source -
      Xvfb "$DISPLAY" -screen 0 1600x1000x24 -nolisten tcp -auth "$XAUTHORITY" &
      for _ in $(seq 100); do [ -S /tmp/.X11-unix/X${lib.removePrefix ":" display} ] && break; sleep 0.1; done
      openbox &

      # The keyring the app keeps its sign-in in (without one it can't save
      # it): created on first start, unlocked with a generated password.
      eval "$(gnome-keyring-daemon --unlock --components=secrets <"$creds/keyring-password")"

      # VNC for the one-time sign-ins: a socket only the user can reach (ssh
      # -L 5905:${runDir}/vnc.sock), plus a password.
      x11vnc -display "$DISPLAY" -forever -shared -rfbport 0 -unixsock ${runDir}/vnc.sock \
        -passwdfile "$creds/vnc-password" -noxdamage -quiet &

      # The app saves its sign-in through libsecret only when it thinks it's
      # on a desktop that has one. Chrome keeps the "basic" store: its
      # cookies are encrypted with whichever store it first used.
      XDG_CURRENT_DESKTOP=GNOME claude-desktop --password-store=gnome-libsecret --disable-gpu &
      google-chrome-stable --no-first-run --no-default-browser-check --password-store=basic \
        --hide-crash-restore-bubble --disable-gpu &

      wait -n
      echo "A part of the session exited; restarting all of it" >&2
      exit 1
    '';
  };
in
lib.mkIf cfg.enable {
  assertions = [
    {
      assertion = lib.any (u: u.username == user) config.spudbox.users;
      message = "spudbox.claudeDesktop.user (${user}) must be one of spudbox.users.";
    }
    {
      assertion = pkgs.stdenv.hostPlatform.isx86_64;
      message = "spudbox.claudeDesktop is x86_64 only (Google Chrome).";
    }
  ];

  # For spudbox-test.
  environment.etc."spudbox/env".text = lib.concatLines [
    (lib.toShellVar "CLAUDE_DESKTOP_USER" user)
    (lib.toShellVar "CLAUDE_DESKTOP_HOME" home)
    (lib.toShellVar "CLAUDE_DESKTOP_DISPLAY" display)
    (lib.toShellVar "CLAUDE_DESKTOP_RUN_DIR" runDir)
    (lib.toShellVar "XDPYINFO" (lib.getExe pkgs.xdpyinfo))
  ];

  systemd.services.claude-desktop = {
    description = "Claude Desktop and Chrome on a virtual display";
    # spudbox-secrets makes its passwords (on a switch it runs again, after
    # basic.target, so ordering on that alone wouldn't wait for it).
    after = [
      "network-online.target"
      "spudbox-secrets.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      User = user;
      WorkingDirectory = home;
      ExecStart = "${pkgs.dbus}/bin/dbus-run-session --dbus-daemon=${pkgs.dbus}/bin/dbus-daemon --config-file=${pkgs.dbus}/share/dbus-1/session.conf -- ${lib.getExe session}";
      Environment = [ "XDG_RUNTIME_DIR=${runDir}" ];
      RuntimeDirectory = "claude-desktop";
      RuntimeDirectoryMode = "0700";
      PrivateTmp = true;
      LoadCredential = [
        "vnc-password:${secretsDir}/claude-desktop/vnc-password"
        "keyring-password:${secretsDir}/claude-desktop/keyring-password"
      ];
      Restart = "always";
      RestartSec = 10;
      # Chromium's GPU and media probes on a display without a GPU,
      # repeated on every start; errors that matter still reach the journal.
      LogFilterPatterns = [
        "~ANGLE.Display::initialize"
        "~EGL.Driver.message"
        "~eglInitialize"
        "~GLDisplayEGL::Initialize"
        "~Initialization.of.all"
        "~Exiting.GPU.process"
      ];
    };
  };
}
