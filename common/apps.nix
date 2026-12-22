# Web apps keyed by their Caddy name. Only share metadata used across modules.
# A null state skips restore. Stop SQLite writers during the local snapshot.
{ cfg, lib }:
let
  definitions = {
    homepage = {
      unit = "homepage-dashboard";
      state = null;
      password = false;
    };
    plex.password = false;
    jellyseerr = {
      unit = "seerr";
      password = false;
    };
    tautulli.state = "plexpy";
    sonarr = { };
    radarr = { };
    bazarr = { };
    audiobookshelf = { };
    sabnzbd = { };
    transmission.enabled = cfg.transmission.enable;
    homebridge = {
      enabled = cfg.homebridge.enable;
      stop = false;
    };
    anibridge = {
      enabled = cfg.anibridge.enable;
      unit = "docker-anibridge";
    };
  };
in
lib.mapAttrs (
  name: app:
  {
    unit = name;
    state = name;
    port = cfg."${name}Port";
    password = true;
    stop = true;
  }
  // app
) (lib.filterAttrs (_: app: app.enabled or true) definitions)
