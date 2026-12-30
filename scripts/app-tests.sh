#!/bin/bash
# Runs the app's unit tests (ArchipelTests): what only the app target has, such as AppModel.
#
#   ./scripts/app-tests.sh                                # everything
#   ./scripts/app-tests.sh AppTests/ArchiveTests          # one suite
#
# They run inside "Archipel UI Tests", the copy the UI tests drive too. It opens no window, and copies
# of Archipel that are already running are not touched.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"

if [[ ! -d "$root/Packages/TerminalKit/Frameworks/GhosttyKit.xcframework" ]]; then
  echo "error: GhosttyKit is missing. Run ./scripts/build-ghostty.sh first." >&2
  exit 1
fi

only=()
for test in "$@"; do
  only+=("-only-testing:ArchipelTests/$test")
done

# Shared with ui-tests.sh, which builds the same app.
exec xcodebuild test \
  -project "$root/Archipel.xcodeproj" \
  -scheme Archipel \
  -destination 'platform=macOS' \
  -derivedDataPath "${ARCHIPEL_UI_TESTS_DERIVED_DATA:-$root/.build/ui-tests}" \
  ${only[@]+"${only[@]}"}
