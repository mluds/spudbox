# spudbox guide

What you need, what gets installed, and how to run it afterwards. To
install, see the [README](../README.md).

## Requirements

### Hardware

Any ordinary 64-bit PC works. A used office desktop is a good, cheap choice.
It runs around the clock, so a low-power one pays off.

| | Minimum | Recommended |
| --- | --- | --- |
| **CPU** | 64-bit Intel or AMD | Intel with integrated graphics (Quick Sync), 8th-gen Core or newer, or an N100-class mini PC |
| **Memory** | 8 GB | 16 GB |
| **Boot disk** | 256 GB SSD | 1-2 TB NVMe SSD |
| **Data disks** | none (the library goes on the boot disk) | one or more large hard drives (8-20 TB each) |
| **Network** | wired Ethernet | gigabit Ethernet |

Things worth knowing when picking one:

- **Intel graphics matter for Plex.** When a TV or phone can't play a file
  as it is, Plex converts it on the fly. With Intel Quick Sync this is easy
  even on a cheap CPU; without it, the CPU does all the work. Plex's
  hardware transcoding needs a [Plex Pass](https://www.plex.tv/plex-pass/).
  The Dolby Vision fix-up extra needs an Intel iGPU too.
- **The boot disk holds more than the system.** It also holds every app's
  database, Plex's artwork, and downloads in progress (unless you add a
  separate cache disk with `cacheDrives`). That's why 1 TB or more is
  comfortable.
- **Data disks are pooled, not mirrored.** spudbox merges your data disks
  into one big folder (`/mnt/storage`) with [mergerfs](https://github.com/trapexit/mergerfs).
  You can add disks of different sizes later. A blank disk is formatted on
  first boot. A disk that already has a single XFS partition is used as it
  is, existing files included. spudbox leaves any other disk alone.
- **Room for hard drives.** A tower or small-form-factor case takes
  3.5-inch drives. Most mini PCs don't.
- **Memory.** The apps use about 3 GB. Updates are built on the server
  itself, so extra memory makes them quicker.
- **x86_64 is what's tested.** The module also evaluates for 64-bit ARM, but
  no ARM install has been tried, and the install steps assume a PC.

For a sense of scale, spudbox was built on an Intel Core i5-8400 (UHD 630
graphics) with 16 GB of memory, a 2 TB NVMe boot disk and one 14 TB hard
drive. At idle it uses about 3 GB of memory.

**For the install only:** a USB stick (2 GB or more), and a monitor and
keyboard on the server for a few minutes. The server boots in UEFI mode;
turn Secure Boot off.

### Accounts

| | What for | Cost |
| --- | --- | --- |
| A domain name | Gives each app its address. Point a wildcard record (`*.yourdomain`) at the server's home address | About $10 a year |
| A plex.tv account | Plex | Free. A [Plex Pass](https://www.plex.tv/plex-pass/) adds hardware transcoding and streaming away from home |
| A usenet provider | Where downloads come from | Paid subscription |
| A usenet indexer (e.g. [NZBGeek](https://nzbgeek.info)) | How Sonarr and Radarr search usenet | Usually a small yearly fee |
| Optional: [Cloudflare](https://www.cloudflare.com) DNS for your domain | Real HTTPS certificates. Without it the apps use spudbox's own certificate, which browsers warn about until you trust it | Free |
| Optional: [OpenSubtitles](https://www.opensubtitles.com) | Subtitles in Bazarr | Free tier |
| Optional: an [AniDB](https://anidb.net) account | Anime subtitles from AnimeTosho in Bazarr (`animetosho_net`): register an HTTP API client (Projects, then "Add new version"; name all lowercase, no key) | Free |
| Optional: an S3 bucket (e.g. Cloudflare R2), [Pushover](https://pushover.net) | Off-site backups; failure alerts | Pay as you go; one-time app purchase |

### Your own computer

macOS or Linux (on Windows, WSL should work but hasn't been tried), with
`git`, `ssh` and `rsync`. [git-crypt](https://github.com/AGWA/git-crypt) is
recommended: it keeps your passwords encrypted in git. You don't need NixOS
or Nix: the server builds everything itself.

## Apps

Every app is up, logged in and connected to the others. Each has its own
page on your home network, at `https://<app>.<your domain>`:

| Address | App | What it's for |
| --- | --- | --- |
| `homepage.<domain>` | [Homepage](https://gethomepage.dev) | Your start page: every app, its status, and what's downloading |
| `plex.<domain>` | [Plex](https://www.plex.tv) | Watch your library. Plex's apps for TVs, phones, Roku, Apple TV and so on find the server through your plex.tv account |
| `jellyseerr.<domain>` | [Jellyseerr](https://github.com/seerr-team/seerr) | Browse and request movies and shows; share it with your household |
| `sonarr.<domain>` | [Sonarr](https://sonarr.tv) | Tracks your TV shows: grabs new episodes, upgrades quality, names and files them |
| `radarr.<domain>` | [Radarr](https://radarr.video) | The same for movies |
| `sabnzbd.<domain>` | [SABnzbd](https://sabnzbd.org) | Downloads from usenet, for Sonarr and Radarr |
| `bazarr.<domain>` | [Bazarr](https://www.bazarr.media) | Finds subtitles in your languages |
| `tautulli.<domain>` | [Tautulli](https://tautulli.com) | Plex statistics: who watched what, and when |
| `audiobookshelf.<domain>` | [Audiobookshelf](https://www.audiobookshelf.org) | Audiobooks and podcasts, with its own phone apps |
| `transmission.<domain>` | [Transmission](https://transmissionbt.com) + [Flood](https://flood.js.org) | Optional torrent client for manual downloads |
| `homebridge.<domain>` | [Homebridge](https://homebridge.io) | Optional: a HomeKit bridge |
| `anibridge.<domain>` | [AniBridge](https://github.com/anibridge/anibridge) | Optional: keeps your [AniList](https://anilist.co) up to date with the anime you watch in Plex (see AniList sync) |

**How a request flows:** you ask for a movie in Jellyseerr. Radarr searches
your usenet indexer for it and hands the best match to SABnzbd. When the
download is done, Radarr renames it into `Movies` and Plex picks it up.
Bazarr then fetches subtitles. TV shows go the same way through Sonarr, and
new episodes keep arriving on their own.

A paused SABnzbd queue stays paused until you resume it or its own schedule
resumes it. If Radarr blocks a download, review its reason under Activity →
Queue and use Manual Import when appropriate. Normal imports remain automatic.

Set `spudbox.transmission.enable = false;` to skip the torrent client, its web
route and its dashboard card. Existing data and passwords stay on disk.
The Videos library in Plex stays available. Re-enable Transmission before
restoring its application state from a snapshot.

**Behind the scenes:**

- **Already set up.** Logins, API keys, download clients, indexers, quality
  profiles and the Plex libraries (Movies, TV Shows, Videos) are all done on
  first boot, through each app's own API. There are no setup wizards to
  click through, apart from the few first-run steps the install walks you
  through.
- **One password per app,** generated on the server. `sudo spudbox-passwords`
  prints them.
- **Nightly backups** of every app's settings and database, kept on your
  data disks and optionally copied off-site (S3 or Cloudflare R2), with a
  one-command restore. Your media files aren't backed up (see
  [Hardware](#hardware)).
- **A health check.** `./deploy.sh test` runs the pytest suite. It checks that every app
  answers, logins are enforced, secrets are locked down, the disks are
  mounted, and the last backup is under two days old.
- **Updates in one command.** `./deploy.sh update` moves to the newest
  spudbox and NixOS packages, and a bad update rolls back in one command.
- **Optional extras:** phone alerts when something fails (Pushover), spinning
  idle hard drives down, fixing Dolby Vision files that some Plex clients
  can't play, a HomeKit bridge, [Claude Code](https://claude.com/claude-code)
  on the server for maintenance, and Claude Desktop with Chrome, so Claude
  (Claude Duet, the app) can browse from the server.

## Day to day

```bash
./deploy.sh            # copy, rebuild, wait for the apps, run the checks
./deploy.sh switch     # copy and rebuild, no checks
./deploy.sh test       # the checks only (spudbox-test on the server)
./deploy.sh update     # move flake.lock to the newest spudbox, then deploy
./deploy.sh ssh
```

Nix installs pytest with the checks. Run `spudbox-test` on the server for
the full suite, or select categories with `spudbox-test services backups`
or `./deploy.sh test services backups`. Use `spudbox-test --help` for the
list. Each FAIL line identifies the test and the command exits nonzero on
failure. Unknown categories and runs with no applicable checks also fail.

A deploy copies your working tree (uncommitted changes included) and streams
`secrets/` into `/var/lib/secrets` (root-only), never into the Nix store. If a
secret changed, the setup units re-run so the apps pick it up.

To undo a bad deploy: `ssh you@server sudo nixos-rebuild switch --rollback`,
or revert and deploy again.

## AniList sync

With `anibridge.enable`, AniBridge updates your AniList as you watch anime
in Plex: status, episodes watched, rewatches, start and finish dates, within
a minute of finishing an episode (it checks Plex every minute, and scans the
whole library daily; no Plex Pass needed). It syncs the Plex account the
server is signed in with, one way, Plex to AniList. It matches shows and
movies by their TVDB/TMDB IDs, so anything that isn't anime is skipped. It
never deletes an AniList entry or lowers one (fewer episodes, an earlier
status), and doesn't touch ratings or reviews. Its page,
`anibridge.<domain>`, shows each sync, and can undo one.

It needs an AniList access token, in `secrets/anilist/token`:

1. On [AniList's developer settings](https://anilist.co/settings/developer),
   "Create New Client", with the redirect URL
   `https://anilist.co/api/v2/oauth/pin`. Note its ID (a number).
2. Signed in to AniList, open
   `https://anilist.co/api/v2/oauth/authorize?client_id=<ID>&response_type=token`
   and authorize. The page shows the token: a long string starting with
   `eyJ`. (The client's 40-character secret is not the token.)
3. `./deploy.sh secret anilist/token`, paste it, and deploy.

The token lasts a year. `anibridge-check` checks it every morning and,
with Pushover, alerts when it stops working or has less than 30 days left;
get a new one the same way. (A token written straight into
`/var/lib/secrets` on the server, not deployed, is picked up with `sudo
systemctl restart anibridge-config`, or by the next morning's check.) The
same check restarts AniBridge if its sync isn't running (say AniList was
down when it started) and alerts if that doesn't help.

If your AniList already has history, try `anibridge.dryRun = true` first:
AniBridge then only logs what it would change (`journalctl -u
docker-anibridge`). Settings come from spudbox: changes made in AniBridge's
own settings page are replaced whenever `anibridge-config` runs again (each
boot, a deploy that changes it or a secret, a restore).

## Staying up to date

A daily GitHub Action in the spudbox repository (`update.yml`) updates
everything spudbox pins: nixpkgs within its NixOS release (security fixes
and updates for every app it packages, and the kernel), Plex (ahead of
NixOS's own package), Caddy's Cloudflare plugin, Homebridge and AniBridge. `main` moves
to the updates only once the usual checks pass, including the VM test. Moving
to the next NixOS release (e.g. 26.11 to 27.05) stays a deliberate, manual
step.

To have your server follow by itself:

1. Copy `.github/workflows/update-lock.yml` from the template into your
   instance repository (new instances have it). Daily, it moves `flake.lock`
   to the newest spudbox, if your settings still evaluate with it, and
   commits that.
2. Set `autoUpdate` in `spudbox.nix`, with your repository's SSH URL, and
   deploy:
   ```nix
   autoUpdate = {
     enable = true;
     repository = "git@github.com:you/spudbox-home.git";
   };
   ```
3. Give the server read access: the deploy brought a key in
   `/var/lib/secrets/auto-update/deploy-key`. Print its public half with
   `sudo ssh-keygen -y -f /var/lib/secrets/auto-update/deploy-key` and add it
   to the repository as a read-only deploy key (GitHub: Settings → Deploy
   keys). `spudbox-test` checks it works.

Every night at 04:30 (`autoUpdate.time`) the server fetches the branch and,
if it moved, deploys it the way `./deploy.sh` does, minus secrets (they stay
as you last deployed them). It waits up to three hours for Plex streams to
end. Both the updater and `deploy.sh` wait for the apps in parallel for
up to five minutes. The updater retries a failed `spudbox-test` after 10, 30
and 120 seconds from the first failure, skipping early retries if a check
takes longer. If the suite still fails, the updater rolls back and skips
that commit on future runs. With `pushover`, a failure sends an alert.
`journalctl -u spudbox-auto-update` shows what it did.

It only moves forward along the branch. If you deployed uncommitted changes
or a commit that isn't on it, it leaves the server alone, and alerts after
three days of that. Since the server may run a newer `flake.lock` than your
checkout, `./deploy.sh` refuses to deploy a checkout that's behind `origin`:
pull first. A new secret still needs `./deploy.sh` (or the tests fail and the
update rolls back).

A new kernel takes effect at the next reboot. With `autoUpdate.reboot = true`
the server does that itself, right after the nightly check, once nobody is
watching Plex (it waits up to three hours, else tries the next night). It
boots the new kernel once and keeps the system it was running as the default
boot entry: if the new kernel panics or hangs, the server restarts (kernel
`panic=10`, the board's hardware watchdog) on the old one. After the boot,
`spudbox-reboot-check` runs `spudbox-test`, makes the newest system the
default again, and alerts if the tests fail or the server came back on the
old kernel; a kernel that didn't boot isn't tried again by itself. A hang
that neither the panic setting nor the watchdog catches still needs a power
cycle, and the reboot ends any Claude Code session on the server. `journalctl
-u spudbox-auto-update -u spudbox-reboot-check` shows what happened.

## Backups and restores

At 02:30 each night, `restic-backups-local` prepares the repository on
the data disks at `<storageDir>/backups/restic`. It stops the apps while
it snapshots `/var/lib` (app configs and databases, minus caches and logs).
It restarts them even if the snapshot fails. On success it prunes old
snapshots with the apps running. With `offsiteBackup`, Restic then copies
the snapshots to your S3/R2 bucket, prunes the bucket and checks it.
Media isn't backed up.

Both repositories are encrypted with `/var/lib/secrets/restic/password`.
**Copy it into your password manager**: without it nothing can be restored.

To put the apps' state back (after a reinstall, or a bad day):

```bash
./deploy.sh restore              # the latest local snapshot; asks first
./deploy.sh restore r2 4f2a91c0  # a given snapshot from the off-site copy
```

That runs `sudo spudbox-restore` on the server: it stops the apps, restores
each app's state directory and the snapshot's secrets (the apps match the
secrets they were backed up with), re-owns the files to the current service
users, starts the apps and re-runs the setup units. The local repository is on
the data disks, so it survives reinstalling the boot disk; restore it after
the first deploy. For single files, `sudo restic-local snapshots` and
`sudo restic-local restore latest --target /tmp/restore --include <path>`
(`restic-r2` for the off-site copy).

## Codex Remote Control

Set `spudbox.codex = { enable = true; user = "alice"; };` with an existing
Spudbox login user and deploy. Remote sessions have that user's privileges,
including passwordless sudo for a superuser. Choose the account accordingly.

For first setup, SSH in as that user. Run these commands in your own terminal.
Skip login if `codex login status` already shows the right ChatGPT account.

```bash
codex login --device-auth
systemctl --user start codex-remote-control.service
codex remote-control pair
```

Complete the device login and approve the connection in your client. Use the
short-lived pairing code for manual pairing if needed. Keep credentials, QR
images and codes out of the repository and chat. Pairing state lives in the
user's home. A new installation or revoked login may require fresh approval.

The user manager starts at boot without an SSH session (linger). The service
waits for an existing login and retries startup failures. Every two minutes
a timer checks the daemon and asks the service to start it again if missing.
An intentional `systemctl --user stop codex-remote-control` lasts until the
next start or boot. Disable the option to remove automatic startup.

```bash
loginctl show-user "$USER" -p Linger
systemctl --user is-active codex-remote-control.service codex-remote-check.timer
codex app-server daemon version
```

Look for `Linger=yes`, both units active and daemon status `running`.
The launcher normally shows `active (exited)`. Verify an actual connection
from your paired client as well. The experimental CLI may change on updates.

## Claude Code on the server

With `claudeCode.enable`, the server runs [Claude Code](https://claude.com/claude-code)
Remote Control as `claudeCode.user`, so you can drive it from the Claude app.
The login is one-time and interactive. As that user on the server
(`./deploy.sh ssh`):

```bash
curl -fsSL https://claude.ai/install.sh | bash
claude auth login
cd ~/workspace && claude remote-control   # accept the prompts once, then Ctrl+C
sudo systemctl start claude-remote-control
```

Every session there has the `request-media` skill: ask it "can you get Dune?"
or "download season 2 of The Bear" and it finds the title, requests it
through Jellyseerr (or, for something Radarr/Sonarr already have, has them
search for it), and can tell you later whether it's downloading or in Plex.
It uses `spudbox-media`, which works by hand too (`spudbox-media search
dune`, `request movie <id>`, `status`, `queue`; `DRY_RUN=1` shows what a
request would change).

If that user is a superuser, Claude sessions on the server have root.

## Claude Desktop and Chrome on the server

With `claudeDesktop.enable` (x86_64), the server runs Claude Desktop (the
official Linux beta) and Google Chrome with the Claude extension on a
virtual display, as `claudeDesktop.user`. Once both are signed in to your
Claude account, this Chrome is one of your account's connected browsers, so
Claude Duet and the Claude apps can use it from anywhere. It starts at boot
and restarts itself if anything in it exits; the sign-ins are kept in that
user's home (`~/.config/Claude`, `~/.config/google-chrome`, and a keyring
in `~/.local/share/keyrings` unlocked with a generated password).

The sign-ins are one-time and need you at the screen, over VNC. On your own
computer:

```bash
ssh -N -L 5905:/run/claude-desktop/vnc.sock <user>@<server>   # leave running
```

Then open a VNC viewer on `localhost::5905` (macOS: `vnc://localhost:5905`;
on Windows, e.g. TigerVNC). The password is `sudo cat
/var/lib/secrets/claude-desktop/vnc-password` on the server (VNC uses its
first 8 characters). On the screen:

1. In Claude Desktop: sign in (the email code is easiest), then **Approve**
   Claude on this computer.
2. In Chrome: install the Claude extension from the Chrome Web Store and sign
   it in.
3. In Claude Desktop: Settings → Capabilities → Preferred browser → Chrome.
   Settings → Desktop app → Connected browsers lists this Chrome (Linux).

Anyone who controls your Claude account can browse as this Chrome, with
whatever you sign in to in it, and the desktop app can run Claude Code
sessions as `claudeDesktop.user`. On the server, only that user and root can
reach the display (it needs the cookie in `/run/claude-desktop/Xauthority`)
or the VNC socket. `journalctl -u claude-desktop` has the logs; the app's own
are in `~/.config/Claude/logs`.

## Automatic video fixes

With `mediaFixup.enable`, a Rust service watches TV and movie directories
through inotify. It handles completed writes, moves, hard links and imported
folders, waiting three seconds for events to settle. FFmpeg converts Dolby
Vision profile 5 to HDR10, strips profile 8 and cleans embedded SRT font tags.
Rewrites trigger library refreshes.

The watcher registers directories at startup and leaves existing files alone.
There is no periodic scan. Use `sudo media-fixup "/path/to/video.mkv"` for
imports missed during downtime or made directly on an underlying disk.
Use `journalctl -u media-fixup` to check activity and processing errors.

## Settings reference

All options are in [`common/options.nix`](../common/options.nix), with
descriptions and defaults. The main ones:

| Option | Default | |
| --- | --- | --- |
| `domain` | (required) | `https://<service>.<domain>` |
| `users` | (required) | Login users and SSH keys; `superuser` gets passwordless sudo |
| `tls` | `"internal"` | `"cloudflare"` for a Let's Encrypt wildcard certificate |
| `storageDrives`, `cacheDrives` | `[ ]` | Data disks, pooled with mergerfs at `/mnt/storage`, `/mnt/cache` |
| `usenet.servers` | `[ ]` | Usenet servers in priority order |
| `indexers` | `[ ]` | Newznab indexers for Sonarr and Radarr |
| `subtitleProviders` | `[ ]` | `opensubtitlescom`, `assrt`, `animetosho_net` (anime) |
| `bazarr.languageProfiles` | English | Subtitle languages |
| `disableIPv6` | `true` | |
| `pushover.enable` | off | Alerts when a setup unit, backup or timer job fails, or a disk reports a SMART problem |
| `offsiteBackup.enable` | off | Copy backups to an S3 bucket |
| `hddSpindown.enable` | off | Spin idle data HDDs down, show their state on the dashboard, and log what wakes them (`sudo drive-wakes`) |
| `mediaFixup.enable` | off | Fix Dolby Vision profile 5 and 8 files (Intel iGPU) |
| `transmission.enable` | on | Standalone torrent client with Flood UI |
| `homebridge.enable` | off | HomeKit bridge in Docker |
| `anibridge.enable` | off | Plex watch progress to AniList (see AniList sync) |
| `anibridge.dryRun` | `false` | AniBridge only logs what it would change |
| `codex.enable` | off | Codex Remote Control at boot as `codex.user` (see pairing above) |
| `claudeCode.enable` | off | Claude Code Remote Control as a service (see its security note) |
| `claudeDesktop.enable` | off | Claude Desktop and Chrome on a virtual display, for Claude to browse with (see its security note) |
| `autoUpdate.enable` | off | Deploy the instance repository's newest commit nightly, test, roll back on failure (see Staying up to date) |
| `autoUpdate.reboot` | off | Also reboot onto a new kernel, booting it once so a failed boot comes back on the old system; tested afterwards |
| `homepage.*` | | Dashboard title and bookmarks |
| `*Port` | | Each app's (loopback) port |

`spudbox.nix` is an ordinary NixOS module, so any other NixOS option can go
there too (`time.timeZone`, extra packages, ...).

## Security model

- Web UIs listen on 127.0.0.1 only; Caddy serves them over HTTPS and refuses
  anything outside private address ranges. Plex's port 32400 is open (and can
  be port-forwarded) for remote streaming.
- Secrets are root-only in `/var/lib/secrets`, never in the Nix store or on a
  command line; services that need one get it through systemd's
  `LoadCredential`.
- Apps that handle downloaded files run sandboxed (`systemd-analyze security`).
- With `autoUpdate`, the server can read (not write) your instance
  repository with its own deploy key. Whoever can push to that branch, or to
  the spudbox repository it follows, can change what runs on the server.
- `spudbox-test` checks all of the above on every deploy.

## Working on spudbox

See [CLAUDE.md](../CLAUDE.md) for the layout, conventions and how to test a
change against a real server before it's released. CI runs the lint, both
evaluation checks and a VM test of a fresh install (`tests/vm.nix`) on every
push.
