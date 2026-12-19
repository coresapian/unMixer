#!/bin/bash
cd /Users/core/coresapian_inc/Codebases/unMixer-iOS || exit 99
df -h /System/Volumes/Data
echo "=== BUILD3 $(date) ==="
xcodebuild build -project unMixer-iOS/unMixer-iOS.xcodeproj -scheme unMixer-iOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO 2>&1 | tail -n 60
echo "PIPESTATUS_XCODEBUILD=${PIPESTATUS[0]}"
df -h /System/Volumes/Data
git status --porcelain=v1 -b
echo "=== BUILD3 DONE $(date) ==="
