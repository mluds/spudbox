{
  description = "spudbox: a self-hosted NixOS media server (Plex, Sonarr, Radarr, Bazarr, Jellyseerr, SABnzbd, Transmission, Audiobookshelf) behind Caddy";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  };

  outputs =
    { self, nixpkgs, ... }:
    let
      inherit (nixpkgs) lib;

      # A checkout's commit: the flake's own rev in a git checkout, else the
      # .revision file deploy.sh writes into a copied tree (not a git
      # checkout), else null.
      revisionOf =
        src:
        src.rev or src.dirtyRev or (
          if builtins.pathExists "${src}/.revision" then
            lib.removeSuffix "\n" (builtins.readFile "${src}/.revision")
          else
            null
        );

      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = lib.genAttrs systems;
    in
    {
      nixosModules.default = ./module.nix;

      lib = {
        # The NixOS system for an instance: `instance` is the instance flake
        # (for its revision), `modules` its settings and hardware config. The
        # architecture comes from the hardware config (nixpkgs.hostPlatform).
        mkSystem =
          {
            instance,
            modules,
            specialArgs ? { },
          }:
          lib.nixosSystem {
            inherit specialArgs;
            modules = [
              self.nixosModules.default
              {
                system.configurationRevision = revisionOf instance;
                spudbox.revision = revisionOf self;
              }
            ]
            ++ modules;
          };
      };

      templates.default = {
        path = ./template;
        description = "A spudbox instance: your settings, hardware config and secrets";
      };

      # Tools for lint.sh: nix develop -c ./lint.sh
      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = with pkgs; [
              statix
              deadnix
              nixfmt
              shellcheck
              ruff
              gitleaks
              typos
            ];
          };
        }
      );

      # The template's example settings evaluate to a full system (only
      # evaluated, not built: nix flake check stays quick).
      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          # evaluates NAME NIXOS: a check that NIXOS evaluates (its drvPath in a file).
          evaluates =
            name: nixos:
            pkgs.writeText name (
              builtins.unsafeDiscardStringContext nixos.config.system.build.toplevel.drvPath
            );
          example = lib.nixosSystem {
            modules = [
              ./module.nix
              ./template/spudbox.nix
              {
                nixpkgs.hostPlatform = system;
                fileSystems."/" = {
                  device = "/dev/disk/by-label/nixos";
                  fsType = "ext4";
                };
                boot.loader.grub.enable = false;
              }
            ];
          };
          allFeatures = example.extendModules {
            modules = [
              {
                spudbox = {
                  tls = lib.mkForce "cloudflare";
                  usenet.servers = [ "news.example.com" ];
                  indexers = [
                    {
                      name = "Example";
                      url = "https://indexer.example.com/";
                    }
                  ];
                  subtitleProviders = [
                    "opensubtitlescom"
                    "assrt"
                    "animetosho_net"
                  ];
                  storageDrives = [
                    {
                      device = "/dev/disk/by-id/ata-EXAMPLE";
                      partition = "/dev/disk/by-id/ata-EXAMPLE-part1";
                      mount = "/mnt/storage1";
                    }
                  ];
                  pushover.enable = true;
                  offsiteBackup = {
                    enable = true;
                    repository = "s3:https://example.r2.cloudflarestorage.com/backups";
                  };
                  hddSpindown.enable = true;
                  mediaFixup.enable = true;
                  homebridge = {
                    enable = true;
                    dummySwitches = [ "Example" ];
                  };
                  anibridge.enable = true;
                  codex = {
                    enable = true;
                    user = "alice";
                  };
                  claudeCode = {
                    enable = true;
                    user = "alice";
                  };
                  claudeDesktop = {
                    enable = true;
                    user = "alice";
                  };
                  autoUpdate = {
                    enable = true;
                    repository = "git@github.com:example/spudbox-home.git";
                    reboot = true;
                  };
                };
              }
            ];
          };
        in
        {
          template = evaluates "spudbox-template-eval" example;
        }
        # And with every optional feature on (media-fixup and claude-desktop are x86_64 only),
        # and a fresh install booted in a VM (tests/vm.nix; several minutes).
        // lib.optionalAttrs (system == "x86_64-linux") {
          vm = import ./tests/vm.nix {
            inherit pkgs;
            module = self.nixosModules.default;
          };

          all-features = evaluates "spudbox-all-features-eval" allFeatures;
          media-fixup = pkgs.callPackage ./services/media-fixup { };
          media-api =
            pkgs.runCommand "spudbox-media-api"
              {
                nativeBuildInputs = [
                  (pkgs.callPackage ./services/media-fixup { })
                  pkgs.python3
                  pkgs.ffmpeg-full
                ];
              }
              ''
                python3 ${./tests/media.py}
                touch "$out"
              '';

          # Built, not just evaluated: its pinned hash breaks whenever nixpkgs
          # moves Caddy (scripts/update-caddy.sh recomputes it).
          caddy-cloudflare = allFeatures.config.services.caddy.package;
        }
      );
    };
}
