#!/bin/zsh
set -euo pipefail
root=${0:A:h:h:h}
scratch=$(/usr/bin/mktemp -d)
trap '/bin/rm -rf "$scratch"' EXIT
/usr/bin/xcrun swiftc -swift-version 5 -DWORKBENCH_UI_FIXTURE \
  "$root"/Sources/UniCodex/*.swift "$root/Tests/UI/TranscriptDisclosureCheck.swift" -o "$scratch/disclosure-check"
"$scratch/disclosure-check"
