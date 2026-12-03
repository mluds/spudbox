---
name: upgrade-nixos
description: Use when moving spudbox to a new NixOS release (a channel jump such as nixos-26.05 to nixos-26.11), when a new NixOS release has come out, or when the release spudbox is on is nearing end of life.
---

# Upgrade spudbox to a new NixOS release

The daily `update` workflow keeps nixpkgs current *within* the release in
`flake.nix`; it never jumps releases. This skill does the jump: in this
(module) repository first, then in an instance, which follows the module's
nixpkgs through its `flake.lock`. Expect a few hours: most of it is builds
and the VM test, and each major app version tends to break one `*-config`
unit.

NixOS releases come out in May and November (`YY.05`, `YY.11`); each is
supported for about seven months, so the old one stops getting security
fixes roughly a month after the new one is out.

## The one trap

An instance's server deploys its own branch every night (`autoUpdate`,
04:30), and bots move that branch daily. A test deploy of an unpushed
module (`--override-input` / `SPUDBOX_SRC`) is **replaced by the old
release at the next nightly run** once the instance branch moves, and an
old Sonarr/Radarr on a database the new one migrated doesn't start. So
finish the whole thing, module and instance pushed, the same day as the
test deploy. If it can't be finished, roll back (step 7) rather than leave
it to the nightly run.

## Steps

The person asking for the upgrade has asked for the deploy and the
pushes; still tell them before each, and ask before anything this skill
doesn't list.

### 1. Check the release is out, and read what changed

- `curl -sI https://channels.nixos.org/nixos-YY.MM` answers 302 and the
  release announcement is on https://nixos.org/blog/announcements/. A
  channel that exists before the announcement is a beta: wait.
- Read the release notes' incompatibilities and notable changes. The
  manual page is big; pull out the section and grep it:
  ```bash
  curl -sL https://nixos.org/manual/nixos/stable/release-notes -o /tmp/rn.html
  # text between id="sec-release-YY.MM-incompatibilities" and the previous
  # release's id="sec-release-..." (strip tags), then:
  grep -n -i -E 'sonarr|radarr|bazarr|sabnzbd|transmission|tautulli|seerr|audiobookshelf|caddy|homepage|plex|restic|mergerfs|fuse|smartd|systemd-boot|boot.loader|networkmanager|docker|avahi|firewall|openssh|sudo|python'
  ```
  Write down every hit that touches something spudbox uses. Boot-loader
  items matter twice: `services/auto-update.nix` drives systemd-boot with
  `bootctl`.

### 2. Work in worktrees

Other sessions may be editing the main checkouts, and bots move `main` in
both repositories. From up-to-date `origin/main`:

```bash
git -C <module> fetch origin && git -C <module> worktree add -b nixos-YY.MM ../<module>-YYMM origin/main
git -C <instance> fetch origin && git -C <instance> worktree add -b nixos-YY.MM ../<instance>-YYMM origin/main
```

On the server itself, use `path:.` flake refs in a worktree (a plain `.#`
fails with libgit2 "object not found"), and never build from an instance
checkout: that copies its encrypted `secrets/` into the world-readable
store. Build instances from an rsync copy without `secrets/` (step 5).

### 3. Bump the module

```bash
sed -i 's|nixos-OLD|nixos-NEW|' flake.nix
nix flake update nixpkgs --flake path:.
grep -rn --exclude-dir=.git 'OLD' . | grep -v flake.lock
```

Set `template/spudbox.nix`'s `system.stateVersion` to the new release (new
installs start there) and move `docs/GUIDE.md`'s example. Never change an
existing instance's `system.stateVersion`.

### 4. Evaluate, fix, compare

```bash
nix build --no-link path:.#checks.x86_64-linux.template path:.#checks.x86_64-linux.all-features
bash scripts/update-caddy.sh     # Caddy's plugin hash almost always moves
```

Fix every error and `evaluation warning` (see "Things that commonly break
on a channel jump" in `CLAUDE.md`). For a renamed option, build the
generated file before and after (old checkout vs worktree) and diff it, so
the rename is a no-op.

Then list the app versions, old to new: the `versions` function in
`scripts/update-nixpkgs.sh`, run in each checkout. **Every major version
bump is a likely `*-config` break** (APIs move). For each one, check the
calls its config unit makes, either against the app's own API spec if the
package ships one (seerr: `share/seerr-api.yml`) or by replaying them
against a scratch copy of the app from the store, which is much faster
than the VM test:

```bash
mkdir -p /tmp/x && cat > /tmp/x/config.xml <<'X'
<Config><BindAddress>127.0.0.1</BindAddress><Port>18989</Port><ApiKey>testkey0123456789abcdef0123456789</ApiKey><AuthenticationMethod>External</AuthenticationMethod></Config>
X
/nix/store/...-sonarr-N/bin/Sonarr -nobrowser -data=/tmp/x &
```

Kill the scratch apps afterwards (`ps -eo pid,args | grep '[S]onarr'`, not
`pgrep -f`, which matches its own shell).

### 5. Build against the instance

```bash
rsync -a --delete --exclude=/.git --exclude=/secrets/ --exclude=/result <instance worktree>/ /tmp/inst/
cd /tmp/inst && nix build --no-link --print-out-paths \
  "path:$PWD#nixosConfigurations.default.config.system.build.toplevel" \
  --override-input spudbox path:<module worktree> --no-write-lock-file
```

In the new system, check what the release notes flagged: the kernel
(`ls <new>/kernel-modules/lib/modules`), `/etc/fstab`'s mergerfs line,
removed `/etc` files.

### 6. Lint and VM test

```bash
nix develop path:. -c ./lint.sh
nix build -L --no-link path:.#checks.x86_64-linux.vm > /tmp/vm.log 2>&1   # several minutes
```

On a failure, grep the log for the failing unit's lines
(`grep -a 'sonarr-config\['`) and the app's own `[Error]`/`[Fatal]`. The VM
is offline with no Plex account: steps that need Plex (seerr's libraries,
Tautulli) only run on the real server, in step 7.

Commit in the module worktree once it's green (not pushed yet), so the
deployed module revision is a commit.

### 7. Back up, deploy and test

1. Check nobody else is deploying (`ps -eo args | grep '[n]ixos-rebuild'`)
   and nobody is watching Plex (`/status/sessions`, size 0).
2. Back up, because the new apps migrate their databases one way:
   `sudo systemctl start restic-backups-local` (seconds; it stops and
   restarts the apps).
3. Deploy. From another machine: `SPUDBOX_SRC=<module worktree>` in the
   instance's `deploy.env`, `./deploy.sh`. From a Claude session on the
   server, as the instance's `CLAUDE.md` describes: rsync the instance
   worktree to `~/deploy` without `.git`/`secrets`, write `.revision`, then
   `nixos-rebuild switch --sudo --flake path:.#default --override-input
   spudbox path:<module worktree>`.
4. Exit 4 means switched, but units failed: `systemctl --failed`, then each
   one's journal. With Pushover on, each failure has already alerted the
   owner: tell them. Fix it in the module and deploy again (setup units
   re-run when they change), rather than rolling back.
5. Wait for the apps, then `spudbox-test`: `N passed, 0 failed` is the bar.
6. Look at each app's journal since the deploy for errors
   (`journalctl --since <deploy time> -p warning -u homepage-dashboard -u seerr ...`)
   and open the dashboard: a check that only sees an HTTP 200 passes a page
   that loaded no content. Add a test for anything that got through.

To undo: `sudo nixos-rebuild switch --rollback`, then `sudo
spudbox-restore` (the snapshot from 7.2) for the migrated databases.

### 8. Commit and push the module

Add what this jump hit to `CLAUDE.md` "Things that commonly break on a
channel jump", a row to `docs/CODE-MAP.md`'s *Done*, and a line to
"Lessons from past jumps" below. Commit, `git fetch` and rebase onto
`origin/main` (bot commits within the old channel: take ours for
`flake.lock`, `services/caddy.json`), rebuild if anything came in, and push
`main`. Watch CI (`check.yml`) on the push.

### 9. Move the instance to it

In the instance worktree: `nix flake update spudbox` (in an rsync copy on
the server, then copy `flake.lock` back), log the jump in the instance's
server log, commit, push, and deploy again **without** the override from
the pushed commit, so the running revision is on the branch (a `-dirty` or
off-branch revision pauses the nightly updates). `spudbox-test` again.

### 10. Reboot

The new release brings a new initrd and systemd even when the kernel
version stays. With `autoUpdate.reboot` on, the 04:30 run reboots by
itself once Plex is idle (also when it finds nothing new to deploy), with
a one-shot boot entry so a bad boot falls back; check the next morning:
`journalctl -u spudbox-auto-update -u spudbox-reboot-check -b -1 -b 0`,
`uname -r`, `systemctl --failed`. To reboot sooner the same way, start it
by hand: `sudo systemctl start --no-block spudbox-auto-update` (it finds
nothing to deploy and reboots). Without `autoUpdate.reboot`, ask the person
and reboot by hand, then `spudbox-test`. A Claude session running on the
server ends with the reboot, so do it last (schedule yourself a message
to check afterwards). Only 5 boot entries are kept: after five deploys the
pre-upgrade system has none, so this reboot has no fallback to it.

Remove the worktrees and scratch dirs.

## Common mistakes

| Mistake | What happens |
| --- | --- |
| Test-deploying and leaving the push for later | The nightly auto-update puts the old release back on top of migrated databases. |
| Trusting the VM test for the whole stack | It has no Plex: seerr's and Tautulli's Plex steps break only on the real server. |
| Trusting a green `*-config` on a live server | Its POSTs fail as "may already exist" on purpose, which also hides an API that now rejects the request. Fresh installs (the VM test) see it. |
| Rolling back without restoring | The old Sonarr/Radarr can't open the database the new one migrated. |
| Building from the instance checkout on the server | Its encrypted `secrets/` lands in the world-readable store. |
| Changing an instance's `system.stateVersion` | Stateful services migrate (or don't) unexpectedly; it stays at the install's release. |
| Jumping on a beta channel | Moving packages, missing caches; wait for the announcement. |

## Lessons from past jumps

The fixes themselves are in `CLAUDE.md`; this is where the time went.

- **26.05 → 26.11** (2026-12-03): the release notes flagged both real
  infrastructure breaks (systemd-boot entries renamed to content hashes,
  which `autoUpdate.reboot` looked up by generation; bazarr's new upstream
  sandboxing). The VM test's first run failed on `sonarr-config` (Sonarr 5:
  priority required, partial PUT rejected); replaying the calls against
  scratch Sonarr 5 / Radarr 7 found the rest in minutes. The first real
  deploy then failed `jellyseerr-config` (seerr 3.5 API, needs Plex, so not
  in the VM) and `tautulli-config` (raced Plex's restart). FUSE becoming
  opt-in didn't affect mergerfs (mounted by root from fstab). The owner
  then found the dashboard empty: `spudbox-test` passed 265/265 while
  Homepage 2 couldn't load `services.yaml` (a key file's trailing newline;
  it now checks the cards). Its journal had said so since the deploy.
  The reboot (auto-update job started by hand) came back fine, 266/266,
  but with no fallback entry: seven deploys that day had pushed the 26.05
  entry out of systemd-boot's five.
