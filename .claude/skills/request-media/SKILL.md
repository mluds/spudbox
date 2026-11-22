---
name: request-media
description: Get movies and TV shows onto this spudbox server so they're playable in Plex - finds the right title, requests it through Jellyseerr (Radarr/Sonarr then download it and Plex picks it up), and follows up on progress. Use whenever someone asks to get, download, add, grab or find a movie or show ("can you get Dune?", "download season 2 of The Bear", "add Severance to Plex", "I want to watch Oppenheimer tonight", "get the new Nolan movie"), and when they ask whether something is downloaded, ready, or why it isn't showing up in Plex yet - even if they don't mention Plex, Jellyseerr, Radarr or Sonarr.
---

# Get movies and shows into Plex

This server runs the usual media stack: **Jellyseerr** takes requests,
**Radarr** (movies) and **Sonarr** (TV) find and download releases from
usenet, and the files land in Plex's libraries, which Plex picks up by
itself (it watches the folders). A request made here is approved
automatically (it's made as the owner's Jellyseerr account), and for requests
that go through Jellyseerr, it sends the owner a Pushover notification when
the title becomes available in Plex.

`spudbox-media` (on the PATH; it runs itself with sudo) wraps all of it:

```
spudbox-media search QUERY                   matches, with TMDB ids and what the server already has
spudbox-media request movie TMDB_ID
spudbox-media request tv TMDB_ID [SEASONS]   SEASONS: 1,2 ... (default: every season); what's on disk is skipped
spudbox-media status movie|tv TMDB_ID        requested / downloading (%) / on disk / in Plex, and what to do next
spudbox-media queue                          everything downloading now, and free disk space
spudbox-media retry movie|tv TMDB_ID         search for a release again now
spudbox-media rescan movie|tv TMDB_ID        make Plex scan the folder (on disk, not in Plex)
```

Use it rather than calling the apps' APIs by hand: it keeps the API keys off
command lines and knows how the pieces fit. `request` copes with what's
already there: a title Radarr/Sonarr already has (unmonitored, or episodes
missing) is monitored and searched for there directly, and a stale
Jellyseerr entry ("requested" but in neither Radarr/Sonarr nor Plex, e.g.
after a deletion) is cleared and requested again. So when something should
be downloading and isn't, `request` is usually the fix. `DRY_RUN=1
spudbox-media request ...` shows what it would change without doing it. People usually ask from their
phone, so keep replies short and plain: what you got, and what happens next.

## Getting something

1. **Search** with the title as they said it, minus filler: `spudbox-media
   search "the bear"`. Add the year if they gave one.

2. **Pick the title they mean.** Results are ordered by popularity, which is
   usually right, but check:
   - Movie or show? "Season", "episodes", "series" or "show" mean TV;
     "movie" or "film" mean a movie. A title that's both (Severance, Fargo,
     Dune) with no hint: go with the more popular one, unless both are well
     known, then ask.
   - Remakes and same-name titles (Dune 1984 vs 2021): prefer the one that
     fits what they said ("the new one", a year, an actor); with no hint,
     the most recent popular one, and say which you picked so they can
     correct you.
   - Descriptions like "the new Nolan movie" or "that show about the
     severed office workers": figure out the title (search, or what you
     know), then search for it.
   - If nothing fits or it's a real toss-up, ask one short question with
     the two or three candidates (title and year), rather than guessing.

3. **Check what's already there** (the search line shows it, `status` gives
   detail). "in Plex": tell them it's already there to watch; don't request
   it again. "requested, not in Plex yet": run `status`; if it's downloading,
   say so; if it says it's not in Radarr/Sonarr or nothing is grabbed,
   `request` it again (that repairs it). "partly in Plex" (a show): say which
   seasons are there, and request the missing ones if that's what they asked
   for.

4. **Request it.**
   - Movie: `spudbox-media request movie ID`.
   - Show: with no seasons mentioned, request without SEASONS (every season;
     episodes already on disk are skipped); for "season 2", `request tv ID 2`; for "the latest
     season", the highest numbered season that has episodes (see `status
     tv ID`). Several seasons: `request tv ID 1,2`.
   - Several titles in one message: do each one.

5. **Check once that it started**: wait about 30-60 seconds (`sleep 45`),
   then `spudbox-media status ...`. Radarr/Sonarr search as soon as they get
   the request, so by then there's usually a download in the queue.

6. **Tell them**, in a sentence or two: what you requested (title and year,
   and seasons for a show), and what's happening:
   - downloading: roughly how far along or how long is left; a movie is
     usually ready within the hour, a whole show can take longer;
   - not released yet: when it's expected (digital release date), and that
     it'll download by itself then;
   - nothing found yet: Radarr/Sonarr keep checking for new releases, so it
     may still turn up; older or obscure titles sometimes never do.
   If `request` said Jellyseerr notifies the owner, mention that the
   owner's phone gets a notification when it's in Plex; either way they can
   ask you "is it ready?". If you had to repair a stale request, say so in a
   few words (it explains why "we requested that" didn't mean it was there).

## "Is it ready?" / "Why isn't it in Plex?"

Find the id (search again if you don't have it) and run `spudbox-media
status movie|tv ID`; it says what's next:

- **Downloading / importing**: give the progress; nothing to do.
- **On disk, not in Plex**: `spudbox-media rescan ...`, then check again in a
  minute.
- **No release grabbed yet**: `spudbox-media retry ...` once; if still
  nothing, it just isn't available on usenet yet. Say so plainly.
- **Queue warnings** (e.g. "no files found are eligible for import", failed
  download): `retry` makes Radarr/Sonarr try another release. If the same
  thing keeps failing, tell the person what the warning says rather than
  digging into the apps' settings.
- `spudbox-media queue` shows everything downloading, for "what's
  downloading?" or "is anything stuck?".

## Things to leave alone

- **No other sources.** Don't download from websites, torrents or anywhere
  else by hand, and don't add files to the media folders yourself: the
  stack picks releases that fit the quality settings and the owner's
  usenet accounts, and Plex expects Radarr/Sonarr's file layout.
- **Don't change settings** (quality profiles, indexers, download client,
  root folders) to make a request go through. If something needs that,
  explain the problem and leave the decision to the owner.
- **Deleting** movies or shows isn't part of this. If asked, say it's done in
  Radarr/Sonarr (or Jellyseerr) by the owner, or do it only if the owner
  explicitly asks you to in this conversation.
- **Disk space**: `request` and `queue` print the free space. Below about
  200 GB, mention it; a full disk stops every download.

## When something's broken

- `spudbox-media` not found: this server's spudbox version doesn't have it
  yet; say so.
- An app doesn't answer (curl errors): check `systemctl status seerr radarr
  sonarr sabnzbd plex` and say which one is down; the nightly backup
  stops them around 02:30 for a minute or two, so try again shortly if it's
  that time.
- Jellyseerr refusing a request: `request` prints its reason (e.g. already
  requested); act on it.
