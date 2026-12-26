#!/bin/zsh
# Generates Roll.xcodeproj from project.yml and builds the Release app, signed with the team in
# Config/Team.xcconfig, into .build/xcode/Build/Products/Release/Album.app.
#
#   scripts/build-app.sh             build and check the signatures
#   scripts/build-app.sh --install   also replace the app in /Applications (quit it first)
#   scripts/build-app.sh --debug     the ad-hoc Debug app (engine in the app, development switches)
#                                    into .build/xcode/Build/Products/Debug/Album.app
#
# Other arguments go to xcodebuild, e.g. scripts/build-app.sh -quiet
set -euo pipefail
cd "${0:A:h}/.."

install=0
debug=0
args=()
for arg in "$@"; do
  case "$arg" in
    --install) install=1 ;;
    --debug) debug=1 ;;
    *) args+=("$arg") ;;
  esac
done
if (( install && debug )); then
  echo "error: --install takes the signed Release build only." >&2
  exit 1
fi

if (( ! debug )) && ! grep -qsE '^DEVELOPMENT_TEAM *= *[A-Z0-9]{10}' Config/Team.xcconfig; then
  if (( install )); then
    echo "error: Config/Team.xcconfig has no team. Config/Album.xcconfig says how to set it." >&2
    exit 1
  fi
  echo "note: no team in Config/Team.xcconfig: this build signs ad hoc and runs the engine in the app."
fi

xcodegen generate

# Use the versions pinned for `swift test` in the app build too. Xcode reads the workspace's
# Package.resolved; without this copy it resolves the newest versions on its own.
SWIFTPM_DIR="Roll.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$SWIFTPM_DIR"
cp Packages/RollKit/Package.resolved "$SWIFTPM_DIR/Package.resolved"

if (( debug )); then
  xcodebuild -project Roll.xcodeproj -scheme Roll -configuration Debug -derivedDataPath .build/xcode build "${args[@]}"
  exit 0
fi

# The build's commit and time go into Info.plist (RollBuildCommit, RollBuildStamp). RollHelper reports them
# (EngineStatus.build), so the app sees a helper that still runs an older binary and restarts it once.
COMMIT=$(git rev-parse --short HEAD 2>/dev/null || true)
if [[ -n "$COMMIT" ]] && ! git diff --quiet HEAD 2>/dev/null; then COMMIT="$COMMIT+"; fi
STAMP=$(date -u +%Y%m%d%H%M%S)

# -allowProvisioningUpdates lets Xcode create the development certificate for the team.
xcodebuild -project Roll.xcodeproj -scheme Roll -configuration Release -derivedDataPath .build/xcode \
  -allowProvisioningUpdates build ROLL_BUILD_COMMIT="$COMMIT" ROLL_BUILD_STAMP="$STAMP" "${args[@]}"

APP=".build/xcode/Build/Products/Release/Album.app"
HELPER="$APP/Contents/MacOS/RollHelper"
FINDER="$APP/Contents/PlugIns/RollFinder.appex"
TEAM=$(/usr/libexec/PlistBuddy -c "Print :RollTeamID" "$APP/Contents/Info.plist")

# The app, the helper and the Finder extension must carry the same team as RollTeamID, or the app runs the
# engine itself (and the helper refuses the extension).
codesign --verify --deep --strict "$APP"
for code in "$APP" "$HELPER" "$FINDER"; do
  signed=$(codesign -dv "$code" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  if [[ -n "$TEAM" && "$signed" != "$TEAM" ]]; then
    echo "error: $code is signed with team '$signed', not '$TEAM' (RollTeamID)." >&2
    exit 1
  fi
  echo "$code: TeamIdentifier=$signed"
done

# The helper's launchd plist names the Finder service <team>.app.roll.finder (a build phase puts the team in): it must
# be this build's team, or the extension finds no helper.
PLIST="$APP/Contents/Library/LaunchAgents/app.roll.Roll.Helper.plist"
if [[ -n "$TEAM" ]] && ! /usr/libexec/PlistBuddy -c "Print :MachServices:$TEAM.app.roll.finder" "$PLIST" >/dev/null 2>&1; then
  echo "error: $PLIST has no Mach service $TEAM.app.roll.finder." >&2
  exit 1
fi

if (( install )); then
  NEW="/Applications/Album.app"
  # The name of the app before December 2026. It has the same bundle id, so the two cannot stay side by side.
  OLD="/Applications/Roll.app"
  is_ours() { [[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$1/Contents/Info.plist" 2>/dev/null)" == app.roll.Roll ]] }
  if [[ -e "$NEW" ]] && ! is_ours "$NEW"; then
    echo "error: $NEW is another app. Move it away first." >&2
    exit 1
  fi
  if pgrep -xq Album || pgrep -xq Roll; then
    echo "error: the app is running. Quit it, then run scripts/build-app.sh --install again." >&2
    exit 1
  fi
  LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  # ditto replaces the bundle's contents and keeps the signatures.
  rm -rf /Applications/Album.app
  ditto "$APP" "$NEW"
  codesign --verify --deep --strict "$NEW"
  if [[ -d "$OLD" ]] && is_ours "$OLD"; then
    "$LSREGISTER" -u "$OLD" 2>/dev/null || true
    rm -rf /Applications/Roll.app
    echo "Removed $OLD (the old name of this app)."
  fi
  # LaunchServices must know the new copy before launchd starts the helper again: else launchd resolves
  # app.roll.Roll to another copy of the app (a build folder) and the helper cannot start.
  "$LSREGISTER" -u "$PWD/$APP" 2>/dev/null || true
  "$LSREGISTER" -f "$NEW"
  # A running RollHelper still runs the old binary. Stop it: launchd (KeepAlive) starts the new one.
  if launchctl print "gui/$(id -u)/app.roll.Roll.Helper" >/dev/null 2>&1; then
    launchctl kill SIGTERM "gui/$(id -u)/app.roll.Roll.Helper" || true
    echo "Stopped the running RollHelper; launchd starts the new one."
  fi
  echo "Installed $NEW (team ${TEAM:-ad hoc}, build $COMMIT $STAMP)."
  echo "Open Album. If the helper does not start, see docs/TESTING.md, section 2."
fi
