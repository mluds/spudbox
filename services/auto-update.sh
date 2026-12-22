#!/usr/bin/env bash
# Packaged with strict mode and runtimeEnv by auto-update.nix.
: "${secretsDir?}" "${plexPort?}" "${systemdBoot?}" "${repository?}" "${branch?}"
: "${reboot?}"
state=$STATE_DIRECTORY
repo=$state/repo
tree=$state/tree
export GIT_SSH_COMMAND="ssh -i ${secretsDir}/auto-update/deploy-key -o IdentitiesOnly=yes -o BatchMode=yes"
umask 077
printf 'X-Plex-Token: %s\n' "$(cat "$secretsDir/plex/token" 2>/dev/null)" > "$RUNTIME_DIRECTORY/plex-header"

# wait_for_streams: until nobody is watching Plex, for up to 3 hours
# (fails if someone still is).
wait_for_streams() {
  local streams
  for _ in $(seq 18); do
    streams=$(curl -fs --max-time 10 -H @"$RUNTIME_DIRECTORY/plex-header" -H 'Accept: application/json' \
      "http://localhost:$plexPort/status/sessions" | jq '.MediaContainer.size // 0') || streams=0
    [ "$streams" -eq 0 ] && return 0
    echo "Plex is streaming to $streams; checking again in 10 minutes."
    sleep 600
  done
  return 1
}

# spudbox-test needs a login PATH: sudo (a setuid wrapper), curl, jq, ...
run_tests() {
  PATH=/run/wrappers/bin:/run/current-system/sw/bin:$PATH \
    spudbox-test > "$RUNTIME_DIRECTORY/test.log" 2>&1
}
test_summary() { tail -n 1 "$RUNTIME_DIRECTORY/test.log" | sed 's/\x1b\[[0-9;]*m//g' | xargs; }
test_failures() { grep -a FAIL "$RUNTIME_DIRECTORY/test.log" | sed 's/\x1b\[[0-9;]*m//g' || true; }

# Retry early for slow starters. Keep the old final grace period
# (120s after a switch, 240s after a reboot) and run the full suite
# on every attempt. Offsets are relative to the first failed run.
validate() {
  local start offset delay
  wait-for-apps
  run_tests && return 0
  start=$SECONDS
  for offset in 10 30 120 "$@"; do
    delay=$((start + offset - SECONDS))
    # A slow probe may have consumed an intermediate retry already.
    if (( delay <= 0 && offset < 120 )); then continue; fi
    test_failures
    if (( delay > 0 )); then
      echo "Retrying spudbox-test in ${delay}s."
      sleep "$delay"
    fi
    run_tests && return 0
  done
  test_failures
  return 1
}

# What only a reboot brings in.
boot_parts() { readlink -f "$1/kernel" "$1/kernel-modules" "$1/initrd"; }
linux_version() { ls "$1/kernel-modules/lib/modules"; }
# The id of the newest boot entry that boots system $1, if any. Matched
# on the entry's init= rather than its file name: since NixOS 26.11
# entries are nixos-<content hash>.conf, not nixos-generation-<n>.conf.
entry_of() {
  bootctl list --json=short | jq -r --arg init "init=$1/init" \
    'first(.[] | select((.cmdline // "") | split(" ") | index($init)) | .id) // empty'
}

# Reboot onto the current system if its kernel isn't the running one.
reboot_if_due() {
  local target booted kernel version new_entry old_entry
  target=$(readlink -f /run/current-system)
  booted=$(readlink -f /run/booted-system)
  [ "$(boot_parts "$booted")" != "$(boot_parts "$target")" ] || return 0
  kernel=$(readlink -f "$target/kernel")
  version=$(linux_version "$target")
  if [ "$(cat "$state/reboot-failed" 2>/dev/null)" = "$kernel" ]; then
    echo "Not rebooting onto Linux $version: the last reboot onto it came back on the old system. Reboot by hand to try it again."
    return 0
  fi
  if ! wait_for_streams; then
    echo "Plex is still streaming; rebooting onto Linux $version tomorrow night instead."
    return 0
  fi
  printf '%s\n' "$target" "$booted" > "$state/reboot"
  if [[ $systemdBoot == true ]]; then
    # Boot the new system once; until it passes, the old one stays the default.
    new_entry=$(entry_of "$target")
    old_entry=$(entry_of "$booted")
    if [ -n "$new_entry" ] && [ -n "$old_entry" ]; then
      bootctl set-default "$old_entry"
      bootctl set-oneshot "$new_entry"
    else
      echo "No boot entry for the running system (${old_entry:-none}) or the new one (${new_entry:-none}): if Linux $version doesn't boot, the server won't come back by itself."
    fi
  fi
  echo "Rebooting onto Linux $version (running $(uname -r)); spudbox-reboot-check tests it after the boot."
  systemctl --no-block reboot
  exit 0
}

# After a reboot by reboot_if_due (spudbox-reboot-check).
after_reboot() {
  local target from booted version
  [ -s "$state/reboot" ] || exit 0
  { read -r target; read -r from; } < "$state/reboot"
  rm "$state/reboot"
  if [[ $systemdBoot == true ]]; then
    # The newest generation is the default entry again.
    bootctl set-default "" || echo "Couldn't reset the default boot entry (bootctl set-default \"\")."
  fi
  booted=$(readlink -f /run/booted-system)
  version=$(linux_version "$target")
  if [ "$booted" != "$target" ]; then
    if [ "$booted" != "$from" ]; then
      echo "Booted $booted, not the system the reboot was for ($target); not checking it."
      exit 0
    fi
    readlink -f "$target/kernel" > "$state/reboot-failed"
    echo "Rebooted onto Linux $version, but the server came back on the old system ($(uname -r)): the new kernel didn't boot."
    echo "It won't reboot onto it again by itself; a reboot by hand tries it again (it's the default entry)."
    exit 1
  fi
  if validate 240; then
    echo "Rebooted onto Linux $version; $(test_summary)."
    exit 0
  fi
  echo "spudbox-test failed after rebooting onto Linux $version. The previous system is in the boot menu."
  exit 1
}

if [ "${1:-}" = --after-reboot ]; then after_reboot; fi

# skip REASON: leave the running system alone; after three days of
# that, fail (an alert) so auto-updates don't stop unnoticed.
skip() {
  echo "$1"
  [ -s "$state/skipped-since" ] || date +%s > "$state/skipped-since"
  if [ $(($(date +%s) - $(cat "$state/skipped-since"))) -gt $((3 * 86400)) ]; then
    echo "Auto-updates have been paused like this since $(date -d "@$(cat "$state/skipped-since")")."
    exit 1
  fi
  exit 0
}

[ -d "$repo" ] || git init -q "$repo"
git -C "$repo" fetch -q --no-tags "$repository" "$branch"
new=$(git -C "$repo" rev-parse FETCH_HEAD)
# shellcheck disable=SC1091
running=$(source /run/current-system/etc/spudbox/env && echo "$REVISION")

case $running in
  *-dirty) skip "Running $running, deployed by hand with uncommitted changes; not replacing it." ;;
esac
if ! running_full=$(git -C "$repo" rev-parse -q --verify "$running^{commit}") ||
  ! git -C "$repo" merge-base --is-ancestor "$running_full" "$new"; then
  skip "Running $running, which isn't on $branch; not replacing it."
fi
rm -f "$state/skipped-since"
if [ "$running_full" = "$new" ]; then
  echo "Up to date: $running."
  if [[ $reboot == true ]]; then reboot_if_due; fi
  exit 0
fi
if [ "$(cat "$state/failed" 2>/dev/null)" = "$new" ]; then
  echo "${new:0:7} already failed its tests; waiting for a newer commit."
  if [[ $reboot == true ]]; then reboot_if_due; fi
  exit 0
fi
echo "Updating $running -> ${new:0:7}:"
git -C "$repo" log --format='  %h %s' "$running_full..$new"

# Don't restart Plex under someone watching (after 3 hours, go ahead).
wait_for_streams || true

# The tree as ./deploy.sh copies it: no .git, no secrets (the flake
# isn't a git checkout, so all of it goes into the world-readable store).
rm -rf "$tree"
mkdir -p "$tree"
git -C "$repo" archive "$new" -- . ':(exclude)secrets' | tar -x -C "$tree"
git -C "$repo" rev-parse --short "$new" > "$tree/.revision"

prev=$(readlink -f /nix/var/nix/profiles/system)
rollback() {
  echo "Rolling back to $prev."
  nix-env -p /nix/var/nix/profiles/system --set "$prev"
  "$prev/bin/switch-to-configuration" switch || true
  echo "$new" > "$state/failed"
}

# Exit 4: switched, but some units failed to start; the tests decide.
rc=0
nixos-rebuild switch --flake "path:$tree#default" || rc=$?
if [ "$rc" -ne 0 ] && [ "$rc" -ne 4 ]; then
  if [ "$(readlink -f /nix/var/nix/profiles/system)" != "$prev" ]; then rollback; fi
  echo "nixos-rebuild failed (exit $rc)."
  exit 1
fi

if validate; then
  echo "Updated to ${new:0:7}; $(test_summary)."
  if [[ $reboot == true ]]; then reboot_if_due; fi
  exit 0
fi
rollback
echo "spudbox-test failed on ${new:0:7}."
exit 1
