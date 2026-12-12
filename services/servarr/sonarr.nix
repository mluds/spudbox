{
  config,
  lib,
  pkgs,
  helpers,
  ...
}:

let
  inherit (config.spudbox)
    sonarrPort
    storageDir
    ;

  mkArrConfig = import ./mkArrConfig.nix {
    inherit
      config
      lib
      pkgs
      helpers
      ;
  };
in
lib.mkMerge [
  (mkArrConfig {
    name = "sonarr";
    port = sonarrPort;
    rootFolder = {
      name = "TV";
      path = "${storageDir}/data/media/tv";
    };
    sabCategory = "tv";
    indexerFields = [
      {
        name = "categories";
        value = [
          5020
          5030
          5040
          5045
        ];
      }
      {
        name = "animeCategories";
        value = [ 5070 ];
      }
      {
        name = "animeStandardFormatSearch";
        value = true;
      }
    ];
    qualityProfile = (import ./qualityDefinitions.nix).sonarrQualityProfile;
    # "Show (2020) {tvdb-377543}": Plex matches a folder with a TVDB ID to
    # exactly that show. By name alone it left some unmatched (no poster,
    # summary or episode titles), e.g. an all-caps anime title. Applies to
    # shows added from now on; existing folders keep their names
    # (autoRenameFolders is off).
    naming.seriesFolderFormat = "{Series TitleYear} {tvdb-{TvdbId}}";
    lookupPath = "series/lookup";
    addPath = "series";
    addOptions = {
      monitor = "existing";
      searchForMissingEpisodes = false;
      searchForCutoffUnmetEpisodes = false;
    };
    rescanCommand = "RescanSeries";
    # "Title (2020) {tvdb-123}" -> "tvdb:123"; "Title (2020)" -> "Title"
    searchTermSed = "s/.*{tvdb-\\([0-9]*\\)}.*/tvdb:\\1/; t; s/([^)]*)$//; s/ *$//";
  })
  { systemd.services.sonarr.serviceConfig.StateDirectoryMode = "0700"; }
]
