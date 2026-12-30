#!/bin/bash
# Put a build on TestFlight: ios/scripts/ship.sh. With --dry it signs and archives only.
# The app record in App Store Connect has to be there first; Apple's API cannot make one.
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:$PATH" DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
set -a; . fastlane/.env; set +a
if [ "${1:-}" = "--dry" ]; then exec fastlane build_only; fi
LOG=$(mktemp)
fastlane beta 2>&1 | tee "$LOG" | grep -E "BUILD_NUMBER|error|\[!\]|SUCCEEDED"
# Xcode 27.3 prints a harmless resume file error after a good upload and fastlane then says it failed,
# so altool's own words decide.
grep -qE "UPLOAD SUCCEEDED|Successfully uploaded" "$LOG" || { echo "upload failed, log: $LOG"; exit 1; }
export BUNDLE_ID=$LABEL_BUNDLE_ID EXPECTED_BUILD=$(grep -oE "BUILD_NUMBER=[0-9]+" "$LOG" | tail -1 | cut -d= -f2)
gems=$(ls -d "$HOME"/.local/share/fastlane/*/ | tail -1)
export GEM_HOME=$gems GEM_PATH="$gems:$(brew --prefix fastlane)/libexec"
/opt/homebrew/opt/ruby/bin/ruby "$ASC_TOOL" wait-build && /opt/homebrew/opt/ruby/bin/ruby "$ASC_TOOL" distribute
