#!/bin/bash
# Lends the Mac's kept iPhone simulator of a model to one command at a time:
#
#   scripts/ios-simulator.sh air|se command [arguments]
#
# The command reads the device's UDID in NIRUX_SIMULATOR. The loan ends with it,
# whatever it leaves running. Create, erase and delete no device of your own:
# each new one makes macOS write crash reports for Apple's daemons.
set -euo pipefail

case "${1:-}" in
  air) name="P11 Lead Air" type=com.apple.CoreSimulator.SimDeviceType.iPhone-Air ;;
  se) name="P11 Lead SE" type=com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation ;;
  *) type="" ;;
esac
if [[ -z $type || $# -lt 2 ]]; then
  echo "usage: scripts/ios-simulator.sh air|se command [arguments]" >&2
  exit 64
fi
if [[ -n ${NIRUX_SIMULATOR:-} ]]; then
  echo "This command already has a simulator: $NIRUX_SIMULATOR. A second loan could wait for its own end." >&2
  exit 64
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

# Every worktree of the account shares the devices, so the locks too.
locks="${NIRUX_SIMULATOR_LOCKS:-$(getconf DARWIN_USER_TEMP_DIR)nirux-simulators}"
mkdir -p "$locks"
lock="$locks/$1"
# Not lockf: it waits for a descriptor's lock with a whole core.
take_lock() {
  exec 9>>"$lock"
  /usr/bin/perl -MFcntl=:flock -e 'open L, ">&=9" or die $!; flock L, LOCK_EX | LOCK_NB or warn(shift) && flock L, LOCK_EX or die $!' \
    "Waiting for \"$name\": another command has it.
"
}
take_lock

device="$(xcrun simctl list -j devices available | jq -r --arg name "$name" --arg type "$type" \
  '[.devices[][] | select(.deviceTypeIdentifier == $type)] | sort_by(.name != $name) | .[0] // empty | "\(.udid) \(.name)"')"
id="${device%% *}"
if [[ -z $device ]]; then
  id="$(xcrun simctl create "$name" "$type")"
elif [[ ${device#* } != "$name" ]]; then
  echo "No simulator is named \"$name\". A loan erases the device's apps and keychain: to lend \"${device#* }\", run" >&2
  echo "  DEVELOPER_DIR=$DEVELOPER_DIR xcrun simctl rename $id \"$name\"" >&2
  exit 1
fi

# A simulator shut down less than 8 minutes after its boot left 1 to 4 crash
# reports of daemons killed at work, and almost none after 15 (measured on 161
# simulators, December 2026).
shut_down_once_idle() {
  trap '' HUP
  cd /
  take_lock
  last_end="$(stat -f %Fm "$lock")"
  exec 9>&-
  sleep 900
  take_lock
  # A loan that ended since has its own watcher.
  if [[ $(stat -f %Fm "$lock") == "$last_end" ]]; then xcrun simctl shutdown "$id"; fi
}
# Neither a child of this script nor in its process group: whatever stops them
# leaves it alone.
set -m
(shut_down_once_idle &) 9>&- </dev/null >/dev/null 2>&1 &
set +m

# A boot that hangs would keep the device from every worktree.
/usr/bin/perl -e 'alarm 600; exec @ARGV' xcrun simctl bootstatus "$id" -b >/dev/null
# It crashes at each launch in the iOS 27.2 simulator, and launchd launches it
# again: 16 times in 9 minutes. The setting may not survive a boot.
daemon=user/foreground/com.apple.intelligencetasksd
{
  xcrun simctl spawn "$id" launchctl disable "$daemon" &&
    xcrun simctl spawn "$id" launchctl bootout "$daemon"
} 2>/dev/null || true

# The last loan's apps, and the pairing that stays in the keychain without them.
apps="$(xcrun simctl listapps "$id" | plutil -convert json -o - - |
  jq -r 'to_entries[] | select(.value.ApplicationType == "User") | .key')"
for app in $apps; do xcrun simctl uninstall "$id" "$app"; done
xcrun simctl keychain "$id" reset

# This subshell keeps the lock until the command ends, even if the script is
# killed, then dates the loan's end.
(
  trap : HUP INT TERM
  trap 'touch "$lock"' EXIT
  NIRUX_SIMULATOR="$id" "${@:2}" 9>&-
)
