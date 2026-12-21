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
  json = value: lib.escapeShellArg (builtins.toJSON value);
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
    text = ''
      umask 077
      # Secrets reach curl, jq and the XML editor through files, never as
      # arguments, which any local user could read from /proc/<pid>/cmdline.
      TMP=$(mktemp -d)
      trap 'rm -rf "$TMP"' EXIT
      printf 'X-Api-Key: %s\n' "$(read-secret ${name}/api-key)" > "$TMP/key"

      # api METHOD PATH [curl args...]
      api() {
        local method=$1 path=$2
        shift 2
        curl -sS --fail -X "$method" "http://localhost:${toString port}/api/v3/$path" \
          -H @"$TMP/key" -H "Content-Type: application/json" "$@"
      }

      # with_key BODY SECRET: BODY with its apiKey field set to the secret.
      with_key() {
        jq -n --argjson body "$1" --rawfile key "${secretsDir}/$2" \
          '$body | (.fields[] | select(.name == "apiKey")).value = ($key | rtrimstr("\n"))'
      }

      # A fresh install has no config.xml until the app's first start, and
      # the file exists before the app has finished writing it: read then, it
      # can be half-written ("Extra content at the end of the document").
      # The app creates its database only after saving the config, so wait
      # for both.
      echo "Waiting for ${name} to write its config..."
      for _ in $(seq 1 150); do
        [ -f "${dataDir}/config.xml" ] && [ -f "${dataDir}/${name}.db" ] && break
        sleep 2
      done

      if [ -f "${dataDir}/${name}.db" ]; then
        # The app may be writing (just started, migrating): wait for its lock.
        # On a first start the file exists before its tables do, so wait for
        # the Users table too; a database that never gets one has no users.
        db() { sqlite3 -cmd ".timeout 30000" "${dataDir}/${name}.db" "$@"; }
        users_table() {
          [ "$(db "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'Users';")" = Users ]
        }
        for _ in $(seq 1 30); do
          users_table && break
          sleep 2
        done
        if users_table; then
          db 'DELETE FROM "Users";'
        fi
      fi
      xmlstarlet ed -L -u "/Config/AuthenticationMethod" -v "Forms" "${dataDir}/config.xml"
      set-config-xml "${dataDir}/config.xml" \
        Authentication/Username=${secretsDir}/admin/username \
        Authentication/Password=${secretsDir}/${name}/password \
        ApiKey=${secretsDir}/${name}/api-key
      if systemctl -q is-active ${name}.service; then
        systemctl restart ${name}.service
      fi

      echo "Waiting for ${name} to start..."
      wait-for-http "http://localhost:${toString port}/login"

      echo "Adding root folder..."
      api POST rootfolder -d ${json rootFolder} >/dev/null \
        || echo "Root folder may already exist"

      echo "Configuring media management settings..."
      api GET config/mediamanagement \
        | jq --argjson ours ${json mediaManagement} '. * $ours' \
        | api PUT config/mediamanagement/1 -d @- >/dev/null

      ${
        lib.optionalString (naming != { }) ''
          echo "Configuring naming..."
          api GET config/naming \
            | jq --argjson ours ${json naming} '. * $ours' \
            | api PUT config/naming/1 -d @- >/dev/null

        ''
      }${
        lib.concatMapStrings (indexer: ''
          echo "Configuring ${indexer.name}..."
          with_key ${json (newznab indexer)} ${indexer.apiKeySecret} | api POST indexer -d @- >/dev/null \
            || echo "${indexer.name} may already be configured"
        '') indexers
      }
      echo "Configuring SABnzbd..."
      with_key ${json downloadClient} sabnzbd/api-key | api POST downloadclient -d @- >/dev/null \
        || echo "SABnzbd may already be configured"

      echo "Ensuring download cleanup is enabled..."
      SAB_CLIENT=$(api GET downloadclient | jq '.[0]')
      if [ "$(jq '.removeCompletedDownloads and .removeFailedDownloads' <<< "$SAB_CLIENT")" != true ]; then
        jq '.removeCompletedDownloads = true | .removeFailedDownloads = true' <<< "$SAB_CLIENT" \
          | api PUT "downloadclient/$(jq '.id' <<< "$SAB_CLIENT")" -d @- >/dev/null
      fi

      echo "Updating quality definitions..."
      # Radarr's sizes; Sonarr 5's definitions have none (they're in its profile).
      api GET qualitydefinition \
        | jq -c --argjson settings ${json qualitySettings} \
          '.[] | select(has("minSize") and $settings[.quality.name])
            | (. * $settings[.quality.name]) as $merged | select(. != $merged) | $merged' \
        | while read -r def; do
            id=$(jq -r '.id' <<< "$def")
            echo "Updating $id..."
            api PUT "qualitydefinition/$id" -d "$def" >/dev/null || echo "Failed to update $id"
          done

      echo "Importing existing folders from disk..."
      UNMAPPED=$(api GET rootfolder | jq -r '.[0].unmappedFolders[].name')
      if [ -n "$UNMAPPED" ]; then
        while IFS= read -r folder; do
          term=$(sed ${lib.escapeShellArg searchTermSed} <<< "$folder")
          item=$(api GET "${lookupPath}?term=$(jq -rn --arg t "$term" '$t | @uri')" | jq '.[0]') || item=null
          if [ "$item" = null ] || [ -z "$item" ]; then
            echo "  Not found: $folder"
          elif jq --arg path "${rootFolder.path}/$folder" --argjson extra ${
            json {
              rootFolderPath = rootFolder.path;
              qualityProfileId = 1;
              monitored = true;
              inherit addOptions;
            }
          } \
            '. + {path: $path} + $extra' <<< "$item" \
            | api POST ${addPath} -d @- >/dev/null 2>&1; then
            echo "  Added: $folder"
          else
            echo "  Skipped: $folder (already exists or error)"
          fi
        done <<< "$UNMAPPED"
        echo "Triggering disk scan..."
        api POST command -d '{"name": "${rescanCommand}"}' >/dev/null
      else
        echo "  No unmapped folders found"
      fi

      echo "Configuring custom formats..."
      CF_ID=$(api GET customformat \
        | jq --arg name ${lib.escapeShellArg dvWithoutFallback.name} '[.[] | select(.name == $name)][0].id // empty')
      if [ -n "$CF_ID" ]; then
        jq --argjson id "$CF_ID" '. + {id: $id}' <<< ${json dvWithoutFallback} \
          | api PUT "customformat/$CF_ID" -d @- >/dev/null
      else
        CF_ID=$(api POST customformat -d ${json dvWithoutFallback} | jq '.id')
      fi

      echo "Applying quality profile..."
      # The profile must list every custom format; all but ours score 0.
      api GET customformat \
        | jq --argjson profile ${json qualityProfile} --argjson id "$CF_ID" \
          '$profile + {formatItems: map({format: .id, name, score: (if .id == $id then -10000 else 0 end)})}' \
        | api PUT qualityprofile/1 -d @- >/dev/null
    '';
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
