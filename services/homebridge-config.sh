#!/usr/bin/env bash
# Packaged with strict mode and shell variables by homebridge.nix.
: "${homebridgePort?}" "${secretsDir?}"
BASE="http://localhost:$homebridgePort/api"
CONFIG_JSON=/var/lib/homebridge/volumes/config.json

echo "Waiting for Homebridge to start..."
wait-for-http "$BASE/auth/settings"

# Bind the UI to loopback; Caddy reaches it at the configured subdomain.
# The container uses host networking, so this is the host's loopback.
if [ "$(jq -r '.platforms[] | select(.platform == "config") | .host // ""' $CONFIG_JSON)" != 127.0.0.1 ]; then
  echo "Binding Homebridge UI to 127.0.0.1..."
  jq '(.platforms[] | select(.platform == "config")).host = "127.0.0.1"' $CONFIG_JSON > $CONFIG_JSON.tmp
  cat $CONFIG_JSON.tmp > $CONFIG_JSON
  rm -f $CONFIG_JSON.tmp
  systemctl restart homebridge.service
  wait-for-http "$BASE/auth/settings"
fi

# Credentials and session tokens reach curl through files (-d @file,
# -H @file), never as arguments, which any local user could read from
# /proc/<pid>/cmdline.
umask 077
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
creds() { # USERNAME_FILE PASSWORD_FILE
  jq -n --rawfile u "$1" --rawfile p "$2" \
    '{username: ($u | rtrimstr("\n")), password: ($p | rtrimstr("\n"))}'
}
creds "$secretsDir/admin/username" "$secretsDir/homebridge/password" > "$TMP/login.json"

# login CREDS_FILE: on success write "Authorization: Bearer ..." to $TMP/auth
login() {
  local token
  token=$(curl -s -X POST -H "Content-Type: application/json" \
    -d @"$1" "$BASE/auth/login" | jq -r '.access_token // empty')
  [ -n "$token" ] || return 1
  printf 'Authorization: Bearer %s\n' "$token" > "$TMP/auth"
}
# api METHOD PATH [curl args...]
api() {
  local method=$1 path=$2
  shift 2
  curl -s -X "$method" -H @"$TMP/auth" -H "Content-Type: application/json" "$BASE/$path" "$@"
}

if [ "$(curl -s "$BASE/auth/settings" | jq -r '.env.setupWizardComplete')" = true ]; then
  if ! login "$TMP/login.json"; then
    echo "ERROR: homebridge/password doesn't log in to Homebridge"
    exit 1
  fi
  echo "Homebridge already set up."
  exit 0
fi

echo "Getting setup wizard token..."
printf 'Authorization: Bearer %s\n' \
  "$(curl -s "$BASE/setup-wizard/get-setup-wizard-token" | jq -r '.access_token')" > "$TMP/auth"

echo "Creating admin user..."
jq '. + {name: .username, admin: true}' "$TMP/login.json" \
  | api POST setup-wizard/create-first-user -d @- >/dev/null

echo "Logging in..."
login "$TMP/login.json"

if [[ -n $dummySwitch ]]; then
  echo "Installing homebridge-dummy plugin..."
  docker exec homebridge npm install homebridge-dummy@1.6.1

  echo "Adding dummy switches to config..."
  api GET config-editor | jq --argjson dummy "$dummySwitch" \
    '.platforms += [$dummy]' | api POST config-editor -d @- >/dev/null
fi
echo "Restarting Homebridge..."
api PUT server/restart >/dev/null

echo "Waiting for Homebridge to come back..."
sleep 5
wait-for-http "$BASE/auth/settings"

echo "Logging in again..."
login "$TMP/login.json"

echo "Resetting cached accessories..."
api PUT server/reset-cached-accessories >/dev/null

echo "Homebridge setup complete."
