#!/usr/bin/env bash
# Packaged with strict mode and runtimeEnv by backup.nix.
: "${owners?}" "${stoppedServices?}" "${offsite?}" "${secretsDir?}"
mapfile -t dirs < <(cut -d " " -f1 "$owners")
read -ra units <<< "$stoppedServices"
usage() {
  echo "usage: spudbox-restore [--from local|r2] [--yes] [SNAPSHOT (default: latest)]" >&2
  exit 1
}
if [ "$(id -u)" -ne 0 ]; then
  exec sudo "$0" "$@"
fi
repo=local yes=false snapshot=latest
while [ $# -gt 0 ]; do
  case $1 in
    --from) repo=${2:-}; shift 2 ;;
    --yes) yes=true; shift ;;
    -*) usage ;;
    *) snapshot=$1; shift ;;
  esac
done
[[ $repo == local || ( $repo == r2 && $offsite == true ) ]] || usage
restic=/run/current-system/sw/bin/restic-$repo

echo "Snapshot to restore (from the $repo repository):"
if [ "$snapshot" = latest ]; then
  "$restic" snapshots --latest 1 --compact
else
  "$restic" snapshots --compact "$snapshot"
fi
echo
echo "This REPLACES the state of: ${dirs[*]}"
echo "and puts back the snapshot's secrets. The apps are stopped meanwhile."
if [ "$yes" != true ]; then
  read -rp "Type 'restore' to go ahead: " answer < /dev/tty
  [ "$answer" = restore ] || { echo "Nothing changed."; exit 1; }
fi

staging=/var/lib/spudbox-restore
rm -rf "$staging"
install -d -m 700 "$staging"
trap 'rm -rf "$staging"' EXIT

echo "Stopping the apps..."
systemctl stop "${units[@]}"
# Start them again even if the restore fails part-way.
trap 'rm -rf "$staging"; systemctl start "${units[@]}"' EXIT

includes=(--include "$secretsDir")
for dir in "${dirs[@]}"; do includes+=(--include "/var/lib/$dir"); done
"$restic" restore "$snapshot" --target "$staging" "${includes[@]}"

# Each dir goes back owned by the user and group its service runs as
# now (user IDs can differ after a reinstall, and the top of a state
# dir can belong to root while the app's files don't). --delete drops
# files the snapshot doesn't have, such as a fresh install's database
# write-ahead logs.
while read -r dir unit; do
  [ -d "$staging/var/lib/$dir" ] || { echo "Not in the snapshot: /var/lib/$dir"; continue; }
  user=$(systemctl show -p User --value "$unit.service")
  user=${user:-root}
  group=$(systemctl show -p Group --value "$unit.service")
  group=${group:-$(id -gn "$user")}
  owner=$user:$group
  echo "Restoring /var/lib/$dir ($owner)..."
  mkdir -p "/var/lib/$dir"
  rsync -a --delete --chown="$owner" "$staging/var/lib/$dir/" "/var/lib/$dir/"
done < "$owners"
# Secrets: added and overwritten, never deleted (newer ones stay).
if [ -d "$staging${secretsDir}" ]; then
  echo "Restoring ${secretsDir}..."
  rsync -a --numeric-ids --chown=root:root --chmod=D700,F600 "$staging${secretsDir}/" "${secretsDir}/"
fi

echo "Starting the apps and re-running the setup units..."
trap 'rm -rf "$staging"' EXIT
# One app that doesn't start (say homepage, before Plex has a token)
# mustn't stop the rest of the restore.
if ! systemctl start "${units[@]}"; then
  echo "Some apps didn't start (systemctl --failed)."
fi
# shellcheck source=/dev/null
source /etc/spudbox/env
if ! systemctl restart "${SETUP_UNITS[@]/%/.service}"; then
  echo "Some setup units failed (systemctl --failed); the restore itself is done."
fi
echo "Restored. Check with spudbox-test."
