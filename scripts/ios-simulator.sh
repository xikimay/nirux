#!/bin/bash
# Lends the Mac's kept iPhone simulator of a model to one command at a time:
#
#   scripts/ios-simulator.sh air|se command [arguments]
#
# The command reads the device's UDID in NIRUX_SIMULATOR. Create, erase and
# delete no device of your own: each new one makes macOS write crash reports
# for Apple's daemons.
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
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

# Every worktree of the account shares the devices, so the locks too.
locks="${NIRUX_SIMULATOR_LOCKS:-/tmp/nirux-simulators-$UID}"
mkdir -p "$locks"
lock="$locks/$1"
exec 9>>"$lock"
if ! lockf -s -t 0 9; then
  echo "Waiting for the $1 simulator: another command has it." >&2
  lockf 9
fi

# The kept device, else the first of the model.
id="$(xcrun simctl list -j devices available | jq -r --arg name "$name" --arg type "$type" \
  '[.devices[][] | select(.deviceTypeIdentifier == $type)] | sort_by(.name != $name) | .[0].udid // empty')"
if [[ -z $id ]]; then id="$(xcrun simctl create "$name" "$type")"; fi

# A simulator shut down less than 8 minutes after its boot left 1 to 4 crash
# reports of daemons killed at work, and almost none after 15 (measured on 161
# simulators, December 2026).
idle=900
shut_down_once_idle() {
  trap '' HUP
  cd /
  sleep "$idle"
  exec 9>>"$lock"
  lockf 9
  if (($(date +%s) - $(stat -f %m "$lock") >= idle)); then xcrun simctl shutdown "$id"; fi
}
release() {
  touch "$lock"
  shut_down_once_idle 9>&- </dev/null >/dev/null 2>&1 &
}
trap release EXIT
# Bash runs it once the command ends: until then, the device stays lent.
trap 'exit 1' HUP INT TERM

xcrun simctl bootstatus "$id" -b >/dev/null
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

NIRUX_SIMULATOR="$id" "${@:2}" 9>&-
