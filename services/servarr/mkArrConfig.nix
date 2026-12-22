{
  config,
  lib,
  pkgs,
  helpers,
}:

# Sonarr or Radarr: the app itself (loopback only) and its *-config unit,
# which sets the admin login and API key, then configures the app through its
# v3 API. It runs on every boot, so POSTs for things that already exist fail
# and are skipped.
{
  name, # "sonarr" / "radarr": service, secret and data dir name
  port,
  rootFolder, # { name, path }
  sabCategory, # SABnzbd category for its downloads
  indexerFields, # extra Newznab fields for every indexer (categories, ...)
  priority ? null, # indexer and download client priority, if not the app's default (1-50)
  qualityProfile, # PUT to /qualityprofile/1
  naming ? { }, # merged into config/naming (folder and file name formats)
  # Adding existing folders found on disk:
  lookupPath, # e.g. "movie/lookup"
  addPath, # e.g. "movie"
  addOptions, # merged into each added item
  rescanCommand, # e.g. "RescanMovie"
  searchTermSed, # sed script turning a folder name into a search term
}:

let
  inherit (config.services.${name}) dataDir;
  inherit (config.spudbox) secretsDir sabnzbdPort indexers;
  inherit (import ./qualityDefinitions.nix) qualitySettings;
  setConfigXml = import ./set-config-xml.nix { inherit pkgs; };
  # Sonarr 5 and Radarr 7 reject a missing priority (read as 0); `default` is
  # the app's own default for that kind.
  withPriority =
    default: attrs: attrs // { priority = if priority != null then priority else default; };
  field = name: value: { inherit name value; };

  # Radarr's field names, merged into either app's current settings (Sonarr 5
  # fails on a PUT that leaves its own fields out, and ignores Radarr's).
  mediaManagement = {
    id = 1;
    autoUnmonitorPreviouslyDownloadedMovies = false;
    recycleBin = "";
    recycleBinCleanupDays = 7;
    downloadPropersAndRepacks = "preferAndUpgrade";
    createEmptyMovieFolders = false;
    deleteEmptyFolders = false;
    fileDate = "none";
    # No disk rescan after the scheduled 12-24 h metadata refresh, to spare the
    # HDD. Files changed outside the apps show up after a manual refresh.
    rescanAfterRefresh = "afterManual";
    autoRenameFolders = false;
    pathsDefaultStatic = false;
    setPermissionsLinux = true;
    chmodFolder = "775";
    chownGroup = "";
    skipFreeSpaceCheckWhenImporting = false;
    minimumFreeSpaceWhenImporting = 100;
    copyUsingHardlinks = true;
    useScriptImport = false;
    scriptImportPath = "";
    importExtraFiles = false;
    extraFileExtensions = "srt";
    enableMediaInfo = true;
  };

  # Newznab indexers (spudbox.indexers). The apiKey fields are filled in from
  # secret files at runtime (with_key).
  newznab =
    indexer:
    withPriority 25 {
      inherit (indexer) name;
      implementationName = "Newznab";
      implementation = "Newznab";
      configContract = "NewznabSettings";
      enable = true;
      protocol = "usenet";
      enableRss = true;
      enableAutomaticSearch = true;
      enableInteractiveSearch = true;
      supportsRss = true;
      supportsSearch = true;
      fields = [
        (field "baseUrl" indexer.url)
        (field "apiPath" indexer.apiPath)
        (field "apiKey" "")
      ]
      ++ indexerFields;
    };

  # Dolby Vision releases without an HDR10 layer (profile 5, typical of
  # streaming WEB-DLs) only play on DV-capable clients; anything else shows
  # green/purple or fails. Blu-ray DV is profile 7 with an HDR10 base, so it's
  # left alone. Scored -10000 in the profile so such releases are rejected;
  # any that still slip through are converted by media-fixup.
  dvWithoutFallback =
    let
      title = name: negate: value: {
        inherit name negate;
        implementation = "ReleaseTitleSpecification";
        required = true;
        fields = [ (field "value" value) ];
      };
    in
    {
      name = "DV without HDR fallback";
      includeCustomFormatWhenRenaming = false;
      specifications = [
        (title "Dolby Vision" false "\\b(dv|dovi|dolby[ .]?vision)\\b")
        (title "HDR10 fallback" true "\\b(hdr|pq\\b)")
        (title "Blu-ray" true "\\b(blu-?ray|bdremux|bdrip|uhd)\\b")
      ];
    };

  downloadClient = withPriority 1 {
    name = "SABnzbd";
    enable = true;
    protocol = "usenet";
    implementation = "Sabnzbd";
    configContract = "SabnzbdSettings";
    removeCompletedDownloads = true;
    removeFailedDownloads = true;
    fields = [
      (field "host" "localhost")
      (field "port" sabnzbdPort)
      (field "apiKey" "")
      (field "category" sabCategory)
    ];
  };

  configScript = pkgs.writeShellApplication {
    name = "${name}-config";
    runtimeInputs = with pkgs; [
      curl
      jq
      xmlstarlet
      sqlite
      helpers
      setConfigXml
    ];
    text =
      lib.toShellVars (
        {
          inherit
            name
            secretsDir
            dataDir
            lookupPath
            addPath
            rescanCommand
            searchTermSed
            ;
          port = toString port;
          rootPath = rootFolder.path;
          indexers = builtins.toJSON (
            map (i: {
              body = newznab i;
              secret = i.apiKeySecret;
            }) indexers
          );
          extra = builtins.toJSON {
            rootFolderPath = rootFolder.path;
            qualityProfileId = 1;
            monitored = true;
            inherit addOptions;
          };
        }
        // lib.mapAttrs (_: builtins.toJSON) {
          inherit
            rootFolder
            mediaManagement
            naming
            downloadClient
            qualitySettings
            dvWithoutFallback
            qualityProfile
            ;
        }
      )
      + "\n"
      + builtins.readFile ./arr-config.sh;
  };
in
{
  services.${name} = {
    enable = true;
    user = name;
    group = "media";
    openFirewall = false;
    # Loopback only; reached through Caddy (env var overrides config.xml).
    settings.server.bindaddress = "127.0.0.1";
    settings.server.port = port;
  };

  systemd.services."${name}-config" = {
    wantedBy = [ "multi-user.target" ];
    after = [ "${name}.service" ];
    serviceConfig.ExecStart = lib.getExe configScript;
  };
}
