#!/bin/bash
# Builds the iPhone app for the simulator, unsigned. Given a base commit,
# only when the app, shared character view or NiruxCore changed since it.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ -n ${1:-} ]]; then
  git fetch --quiet --depth=1 origin "$1"
  if git diff --quiet "$1" HEAD -- Apps/iOS NiruxCore Sources/Nirux/Views/AgentCharacterView.swift scripts/build-ios.sh; then
    echo "No iPhone sources changed."
    exit 0
  fi
fi

xcodebuild -project Apps/iOS/Nirux.xcodeproj -scheme Nirux -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "${NIRUX_IOS_BUILD:-.build/ios}" CODE_SIGNING_ALLOWED=NO -quiet build
