#!/bin/sh
# Plan B — no Apple Developer Program: build without a team, ad-hoc sign with the FSKit entitlements,
# launch, attach the test image. Needs SIP off + boot-arg amfi_get_out_of_my_way=0x1 (README, «Без Apple Developer Program»).
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
csrutil status | grep -q disabled && nvram boot-args 2>/dev/null | grep -q amfi_get_out_of_my_way \
  || { echo "first: Recovery → Reduced Security + `csrutil disable`, then `sudo nvram boot-args=amfi_get_out_of_my_way=0x1`, reboot"; exit 1; }
[ -f Tests/Fixtures/ext4.img ] || sh Tests/Fixtures/make.sh
xcodebuild -project Voltara.xcodeproj -scheme Voltara -configuration Debug -derivedDataPath .build/xcode CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E 'error:|BUILD'
APP=.build/xcode/Build/Products/Debug/Voltara.app
codesign -f -s - --entitlements App/VoltaraFS.entitlements "$APP/Contents/Extensions/VoltaraFS.appex"   # inner first: the outer seals it
codesign -f -s - --entitlements App/Voltara.entitlements "$APP"
open "$APP"; sleep 3
echo "--- FSKit modules known to the system ---"; pluginkit -m -v -p com.apple.fskit.fsmodule | cut -f1,4
echo "--- attach Tests/Fixtures/ext4.img ---"; diskutil image attach Tests/Fixtures/ext4.img || true
sleep 5
echo "--- mounts that are not apfs/devfs ---"; mount | grep -ivE 'apfs|devfs|map |autofs' || true
echo "--- /Volumes/voltara ---"; ls /Volumes/voltara 2>/dev/null | head || true
echo "--- fskitd/VoltaraFS log (last 2 min) ---"
log show --last 2m --style compact --predicate 'process == "fskitd" OR process == "VoltaraFS" OR (process == "diskarbitrationd" AND eventMessage CONTAINS "FSModule")' 2>/dev/null | grep -v 'About to get current agent' | tail -40
