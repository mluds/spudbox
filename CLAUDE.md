# CLAUDE.md

The spudbox NixOS module: a self-hosted media stack (Plex, the *arr apps,
Jellyseerr/seerr, SABnzbd, Transmission, Audiobookshelf, Caddy, homepage,
optional Homebridge and AniBridge) configured end to end from `spudbox.*` options.
`README.md` is the front page (what it is, how to install);
`docs/GUIDE.md` is the user guide (requirements, apps, day to day, backups,
settings).

Code map, notes, and the log of improvements done / open / declined — check it
before any cleanup, hardening, or review, and keep it current:

@docs/CODE-MAP.md

## Two repositories

- **This one** (public): the module, `tests/live/`, `lint.sh`, and `template/`
  (what a new instance starts from). No secrets, hostnames, addresses or
  personal settings belong here; they go in an instance's `spudbox.nix`.
- **An instance** (private, one per server): `flake.nix` (input
  `spudbox.url = "github:mluds/spudbox"`, `nixosConfigurations.default =
  spudbox.lib.mkSystem { ... }`), `spudbox.nix`, `hardware.nix`, `secrets/`,
  `deploy.sh` + `deploy.env`. Its `flake.lock` pins this repo; nixpkgs
  follows this repo's lock.

## Layout

- `flake.nix`: `nixosModules.default` (= `module.nix`), `lib.mkSystem`
  (instance revision → `system.configurationRevision`, this repo's →
  `spudbox.revision`), `templates.default`, a `devShell` with the lint tools,
  and `checks.*.template` (the template's settings evaluate to a full system).
- `module.nix`: imports every module; base system (packages, nix GC, SSH,
  sudo, firewall, users, IPv6), `create-dirs`, and `spudbox-test`
  (pytest suite in `tests/live/`) on the PATH.
- `common/options.nix`: every `spudbox.*` option with its default. Optional
  features are `spudbox.<feature>.enable`, collected into
  `spudbox.features` (→ `FEATURES` for `tests/live/`).
- `common/env.nix`: writes `/etc/spudbox/env` (dirs, domain, `REVISION`,
  `SPUDBOX_REVISION`, `FEATURES`, `INDEXERS`, `SUBTITLE_PROVIDERS`,
  `STORAGE_DEVICES`, every `*Port` as `FOO_PORT`; modules append
  `CADDY_HOSTS`, `PASSWORD_SERVICES`, `ALERT_UNITS`, `SETUP_UNITS`,
  `REQUIRED_SECRETS`, `GENERATED_SECRETS`). The pytest probes parse it and `deploy.sh` sources it.
- `common/secrets.nix`: `spudbox-secrets` (before `basic.target`) generates
  missing internal secrets and lists missing third-party ones;
  `spudbox-passwords` prints the logins.
- `common/helpers.nix`: the `helpers` module argument: `read-secret NAME`,
  `wait-for-http URL [INTERVAL]`.
- `services/**`: one file per service, typically the NixOS service plus a
  `*-config` oneshot that configures the app through its API, config file or
  DB on boot (and on a switch that changes it). Sonarr and Radarr share
  `services/servarr/mkArrConfig.nix`.
- `tests/vm.nix`: the VM test of a fresh install (see "Verifying a change").
- `template/`: a new instance (flake, example `spudbox.nix`, placeholder
  `hardware.nix`, `deploy.sh`, `deploy.env`, `secrets/README.md`). Instances
  copy `deploy.sh` and `wait-for-apps.sh` together. The auto-updater packages
  the same readiness script.

### Script conventions

- Shell scripts use `pkgs.writeShellApplication` (strict mode, `runtimeInputs`,
  shellcheck at build time). Keep longer scripts beside their modules and
  pass settings via `runtimeEnv` or `lib.toShellVars`. Python ones are `.py` files next to their module,
  built with `pkgs.writers.writePython3Bin` (flake8 at build time). Values
  from Nix reach Python through the unit's environment; structured values
  through a `pkgs.writeText` JSON file (systemd's `Environment=` strips
  quotes).
- Secrets never go on a command line (`/proc/<pid>/cmdline` is world-readable):
  pass them to curl as files (`-H @file`, `-d @file`/`-d @-`, `-K file`), to jq
  with `--rawfile`, to config.xml with `set-config-xml`, to sqlite on stdin.
  Write temp files under `umask 077`.
- A new secret: add it to `generated` (if the server can make it) or
  `required` (third-party) in `common/secrets.nix`, and to
  `template/secrets/README.md`.
- A new optional feature: an option in `common/options.nix`, an entry in
  `spudbox.features`, `lib.mkIf` in its module, feature guards in
  `tests/live/` (`if "feature" in features:`), and a line in `docs/GUIDE.md`'s settings
  table.

- `common/apps.nix` defines shared web app metadata, including backup and
  password defaults. Keep application-specific setup in the service module.
- The Rust crate in `services/media-fixup` builds the watcher and
  `spudbox-media`. Run `cargo fmt` there. Flake checks exercise both binaries
  against temporary media and mock HTTP services.

## Live tests

Each `tests/live/test_CATEGORY.py` is a pytest module. Add new categories
to `runner.py`. Use `probes.py` for local APIs and system commands. Run
`spudbox-test [CATEGORY...]` on the server. The packaged runner isolates
pytest from the caller's plugins and suppresses captured output and locals
because responses can include credentials. Keep parameter IDs public.
The auto-updater uses the exit status, FAIL lines and the final summary.
For independent read-only I/O, mark the test with
`@pytest.mark.probe(func=helper)` and accept the `probe` fixture. The helper
takes the case's parameter names as keyword arguments and runs before
fixtures, in a pool of eight threads. Keep assertions and skips in the test.
Mark long probes with `@pytest.mark.slow` to start them first.

## Verifying a change

1. **Lint**: `nix develop -c ./lint.sh` (statix, deadnix, nixfmt, shellcheck,
   ruff, gitleaks, typos; from a git worktree on the server, `nix develop
   path:. -c ./lint.sh`). Fix formatting with `nixfmt $(find . -name '*.nix')`
   and `ruff format .`. Allowlist a deliberate finding in that tool's config,
   or `# noqa: <code>` with a reason, rather than switching a rule off.
2. **Evaluate and test**: `nix flake check` evaluates the template with
   every feature off and with every feature on, and runs the VM test
   (`tests/vm.nix`: a fresh install, offline; several minutes; on its own:
   `nix build -L .#checks.x86_64-linux.vm`). CI runs all of it on every
   push (`.github/workflows/check.yml`).
3. **Against a real instance**, without deploying: from the instance checkout,
   ```bash
   nix build --no-link "path:$PWD#nixosConfigurations.default.config.system.build.toplevel" \
     --override-input spudbox path:<this checkout> --no-write-lock-file
   ```
   and compare with the deployed system to see exactly what a deploy would
   change: `nix-diff /run/current-system <new>` (`nix shell nixpkgs#nix-diff`),
   or diff two `.drvPath`s.
4. **Deploy and test**: from the instance, with `SPUDBOX_SRC=<this checkout>`
   in its `deploy.env`, `./deploy.sh` (copies both trees, builds with
   `--override-input`, runs `spudbox-test`). `N passed, 0 failed` is the bar.
   To run the new checks before deploying: `SPUDBOX_ENV=<new system>/etc/spudbox/env
   <new system>/sw/bin/spudbox-test` on the server.

Commit only on a green lint and test run.

## Upgrades

Everything from `nixpkgs` moves together with this repo's `nixpkgs` input;
instances follow it. Within the channel that's automatic (below); a channel
jump is by hand, with the `/upgrade-nixos` skill
(`.claude/skills/upgrade-nixos/SKILL.md`). Never change an instance's
`system.stateVersion`: it's set once at install. Modules that gate
migrations on it (seerr's config dir) are pinned to one path in
`services/servarr/jellyseerr.nix`. The template's is the release new
installs start on.

### Things that commonly break on a channel jump

Seen on the 25.11→26.05 and 26.05→26.11 upgrades:

- **Caddy vendor-hash mismatch**: `services/caddy.json` pins the
  `withPlugins` build `hash`. When Caddy core moves, the build fails with
  `specified:`/`got:`; `scripts/update-caddy.sh` writes the new one.
- **Flaky package test**: a package (e.g. `paho-mqtt`) fails its test suite
  while building from source because Hydra hasn't cached it yet. Nix doesn't
  cache failures; rebuild that derivation (`nix build '/nix/store/<hash>-<pkg>.drv^*'
  --no-link`) and deploy again.
- **Renamed NixOS options / units**: `The option 'services.X' has been
  renamed to 'services.Y'` means the systemd unit renamed too. Update the
  option, `systemd.services.X` overrides, `after`/`wants`, `systemctl` calls
  in `services/**` (and `services/backup.nix`'s stop list), and `tests/live/`.
  `grep -rn "X\.service\|services\.X\|systemctl.*X" .`
- **Upstream module gains its own sandboxing**: `conflicting definition
  values` for a `serviceConfig` hardening key (26.11: bazarr's `PrivateTmp`)
  where we merge `services/hardening.nix`. If upstream's settings are a
  superset of ours (`tests/live/` checks `NoNewPrivileges` and `ProtectProc`),
  drop our import for that unit.
- **Boot-loader changes**: `services/auto-update.nix` drives systemd-boot
  (`bootctl set-oneshot`/`set-default`). 26.11 renamed the entries from
  `nixos-generation-<n>.conf` to `nixos-<content hash>.conf`; entries are now
  found by their `init=`. Read the release notes' boot-loader items.
- **Major app versions** (26.11: Sonarr 4→5, Radarr 6→7, Homepage 1→2,
  seerr 3.2→3.5) change the APIs the `*-config` units call. Sonarr 5 and
  Radarr 7 reject an indexer or download client without `priority`, and
  Sonarr 5 a partial `config/mediamanagement` PUT (GET, merge, PUT); seerr
  3.5 rejects unknown query parameters (its OpenAPI spec is in the package,
  `share/seerr-api.yml`). A POST the script treats as "may already exist"
  hides these on a live server: the VM test (a fresh install) finds them.
  To iterate faster, run the new app from the store in a scratch dir
  (`Sonarr -nobrowser -data=/tmp/x` with a `config.xml` holding a port and
  `ApiKey`) and replay the calls. They also migrate their databases one
  way: a system rollback alone then leaves the old app on a newer
  database. Back up (`sudo systemctl start restic-backups-local`) just
  before the deploy; undoing it is a rollback plus `sudo spudbox-restore`.
- **Homepage's YAML**: Homepage inserts each `HOMEPAGE_FILE_*` file into
  `services.yaml` as-is; since Homepage 2 (js-yaml 5) a trailing newline in
  one makes the whole file fail to load, and the dashboard shows no cards.
  Files homepage reads must not end in a newline (`jq -j`, `printf %s`).
  `spudbox-test`'s "homepage service cards" catches it.
- **Setup units racing a restart**: a jump restarts nearly every app in one
  switch, and a unit ordered after an *unchanged* unit (`tautulli-config`
  after `plex-config`) isn't held back by it. A setup unit that talks to
  another app must wait or retry for it itself.
- **Deprecation warnings** (`evaluation warning: ... renamed`) are non-fatal,
  but fix them in the same change (26.11: `services.avahi.*` moved under
  `services.avahi.settings`); check the generated config file is unchanged.

### Pinned versions (automatic)

`.github/workflows/update.yml` runs `scripts/update.sh` daily: each updater
below that finds something new makes one commit, on the `update` branch;
`check.yml` (lint, evaluations, the Caddy plugin build, the VM test) runs on
it, and `main` fast-forwards only if it passes. An updater that fails is
skipped (the others still land) and the run is marked failed; GitHub emails
the workflow's last editor. Run `scripts/update.sh` (clean tree; commits as
you) or a single `scripts/update-<name>.sh` (prints a commit message, or
nothing when current) by hand to see why. In order:

- **nixpkgs** (`update-nixpkgs.sh`): `nix flake update nixpkgs`, within the
  channel in `flake.nix`; the message lists the apps whose version changed.
- **Caddy cloudflare-dns plugin** (`update-caddy.sh`, `services/caddy.json`):
  the newest version on the Go proxy, and the hash of the build's Go modules,
  which also changes when nixpkgs changes Caddy's build (hence after
  nixpkgs). It builds with an empty hash to learn the real one, then again
  to check it. `checks.x86_64-linux.caddy-cloudflare` builds it in CI.
- **Plex** (`update-plex.sh`, `services/plex.json`): plex.tv's newest
  public release, each `.deb` checked against plex.tv's SHA-1.
- **Homebridge** (`update-homebridge.sh`, `services/homebridge.json`): the
  newest plain `YYYY-MM-DD` image tag (not `alpha-`/`beta-`), by digest. CI
  doesn't run Homebridge; the server's `spudbox-test` does. A deploy
  restarts its OCI unit on the new image.
- **AniBridge** (`update-anibridge.sh`, `services/anibridge.json`): the
  newest GitHub release (`vX.Y.Z`), by the digest GHCR serves for it. Like
  Homebridge, only the server's `spudbox-test` runs it (`/readyz`'s
  `scheduler_running`); a deploy
  restarts the container on the new image.
- **Claude Desktop** (`update-claude-desktop.sh`, `services/claude-desktop.json`):
  the newest version in Anthropic's apt repository, the `.deb` checked
  against the SHA-256 its index lists. Like Homebridge, only the server's
  `spudbox-test` runs it; a deploy restarts it on the new version.
