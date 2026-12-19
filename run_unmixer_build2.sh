#!/bin/bash
set -u
cd /Users/core/coresapian_inc/Codebases/unMixer-iOS || exit 99
echo "=== LIST CORRECTED PROJECT $(date) ==="
xcodebuild -list -project unMixer-iOS/unMixer-iOS.xcodeproj 2>&1 | head -n 100
echo "=== BUILD CORRECTED $(date) ==="
xcodebuild build -project unMixer-iOS/unMixer-iOS.xcodeproj -scheme unMixer-iOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO > /Users/core/unmixer_build2.log 2>&1
BUILD_EXIT=$?
echo "BUILD_EXIT=$BUILD_EXIT"
grep -E "BUILD SUCCEEDED|BUILD FAILED" /Users/core/unmixer_build2.log | tail -5
echo "--- first errors ---"
grep -E "error:" /Users/core/unmixer_build2.log | head -n 30
tail -n 25 /Users/core/unmixer_build2.log
echo "=== GIT STATUS AFTER BUILD ==="
git status --porcelain=v1 -b
echo "=== DONE $(date) BUILD_EXIT=$BUILD_EXIT ==="
