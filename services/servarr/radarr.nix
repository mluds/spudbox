{
  config,
  lib,
  pkgs,
  helpers,
  ...
}:

let
  inherit (config.spudbox)
    radarrPort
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
mkArrConfig {
  name = "radarr";
  port = radarrPort;
  rootFolder = {
    name = "Movies";
    path = "${storageDir}/data/media/movies";
  };
  sabCategory = "movies";
  priority = 1;
  indexerFields = [
    {
      name = "categories";
      value = [
        2000
        2010
        2020
        2030
        2040
        2045
        2050
        2060
      ];
    }
  ];
  qualityProfile = (import ./qualityDefinitions.nix).radarrQualityProfile;
  lookupPath = "movie/lookup";
  addPath = "movie";
  addOptions.searchForMovie = false;
  rescanCommand = "RescanMovie";
  # "Title (2020)" -> "Title 2020"
  searchTermSed = "s/(//; s/)//";
}
