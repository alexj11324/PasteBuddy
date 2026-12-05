#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
EXECUTABLE_NAME="PasteBuddy"
EXPECTED_TEAM_ID="72UN4PF4BL"
SIGNING_CHANNEL="${PASTEBUDDY_SIGNING_CHANNEL:-development}"
case "$SIGNING_CHANNEL" in
  development)
    DEFAULT_APP_NAME="PasteBuddy Dev"
    DEFAULT_BUNDLE_ID="com.alexjiang.PasteBuddy.dev"
    ;;
  release)
    DEFAULT_APP_NAME="PasteBuddy"
    DEFAULT_BUNDLE_ID="com.alexjiang.PasteBuddy"
    ;;
  *)
    echo "Unsupported PASTEBUDDY_SIGNING_CHANNEL='$SIGNING_CHANNEL'. Use 'development' or 'release'." >&2
    exit 1
    ;;
esac
APP_NAME="${PASTEBUDDY_APP_NAME:-$DEFAULT_APP_NAME}"
BUNDLE_ID="${PASTEBUDDY_BUNDLE_ID:-$DEFAULT_BUNDLE_ID}"
APP_VERSION="${PASTEBUDDY_VERSION:-0.0.0-dev}"
[[ "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]] || {
  echo "Invalid PASTEBUDDY_VERSION='$APP_VERSION'." >&2
  exit 1
}
MIN_SYSTEM_VERSION="26.0"
MACOS_SDK_PATH="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
MACOS_SDK_VERSION="$(/usr/bin/xcrun --sdk macosx --show-sdk-version)"
[[ -d "$MACOS_SDK_PATH" ]] || {
  echo "Could not resolve the macOS SDK: $MACOS_SDK_PATH" >&2
  exit 1
}
export SDKROOT="$MACOS_SDK_PATH"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUILD_NUMBER="${PASTEBUDDY_BUILD_NUMBER:-$(/usr/bin/git -C "$ROOT_DIR" rev-list --count HEAD)}"
[[ "$APP_BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]] || {
  echo "Invalid PASTEBUDDY_BUILD_NUMBER='$APP_BUILD_NUMBER'." >&2
  exit 1
}
INTEGRATION_BRANCH="codex/integrated-delivery"
STABLE_DEVELOPMENT_BUNDLE="/Applications/PasteBuddy Dev.app"
SOURCE_BRANCH="$(/usr/bin/git -C "$ROOT_DIR" symbolic-ref --short -q HEAD || true)"
SOURCE_COMMIT="$(/usr/bin/git -C "$ROOT_DIR" rev-parse HEAD)"
DIST_DIR="${PASTEBUDDY_DIST_DIR:-$ROOT_DIR/dist}"
DEFAULT_STAGE_ROOT="/private/tmp/pastebuddy-build-$SOURCE_COMMIT-$$"
STAGE_ROOT="${PASTEBUDDY_STAGE_ROOT:-$DEFAULT_STAGE_ROOT}"
APP_BUNDLE="$STAGE_ROOT/$APP_NAME.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_RESOURCES="$APP_CONTENTS/Resources"
APP_BINARY="$APP_MACOS/$EXECUTABLE_NAME"
INFO_PLIST="$APP_CONTENTS/Info.plist"
APP_ICON_SOURCE="$ROOT_DIR/Support/AppIcon.icns"
APP_ICON_NAME="AppIcon.icns"
INSTALL_BUNDLE_RAW="${PASTEBUDDY_INSTALL_PATH:-/Applications/$APP_NAME.app}"
INSTALL_BUNDLE="$(cd "$(dirname "$INSTALL_BUNDLE_RAW")" && pwd -P)/$(basename "$INSTALL_BUNDLE_RAW")"
PACKAGE_ZIP="$DIST_DIR/${APP_NAME// /-}-${SIGNING_CHANNEL}-${SOURCE_COMMIT:0:12}.zip"
CLOUDKIT_PROVISIONING_PROFILE="${PASTEBUDDY_PROVISIONING_PROFILE:-}"
CLOUDKIT_CAPABILITY_CONFIGURED=false
CLOUDKIT_PROFILE_TEAM_ID=""
CLOUDKIT_KEYCHAIN_ACCESS_GROUP=""
CLOUDKIT_CONTAINER_ENVIRONMENT=""
CLOUDKIT_APP_IDENTIFIER=""
GENERATED_ENTITLEMENTS="$STAGE_ROOT/PasteBuddy.entitlements"
SENTRY_KEYCHAIN_SERVICE="${PASTEBUDDY_SENTRY_KEYCHAIN_SERVICE:-PasteBuddy Sentry DSN}"
SENTRY_KEYCHAIN_ACCOUNT="${PASTEBUDDY_SENTRY_KEYCHAIN_ACCOUNT:-$BUNDLE_ID}"
SENTRY_KEYCHAIN_FALLBACK_ACCOUNT="${PASTEBUDDY_SENTRY_KEYCHAIN_FALLBACK_ACCOUNT:-pastebuddy}"
SWIFT_PACKAGE_ARGS=()
if [[ -n "${PASTEBUDDY_SWIFT_SCRATCH_PATH:-}" ]]; then
  SWIFT_PACKAGE_ARGS+=(--scratch-path "$PASTEBUDDY_SWIFT_SCRATCH_PATH")
fi
SWIFT_PACKAGE_ARGS+=(
  --sdk "$MACOS_SDK_PATH"
  -Xlinker -platform_version
  -Xlinker macos
  -Xlinker "$MIN_SYSTEM_VERSION"
  -Xlinker "$MACOS_SDK_VERSION"
)

die() {
  echo "$*" >&2
  exit 1
}

running_pids_for_bundle_id() {
  local pid details
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    details="$(/usr/bin/lsappinfo info -only bundleID -app "$pid" 2>/dev/null || true)"
    [[ "$details" == *"bundleID=\"$BUNDLE_ID\""* ]] && printf '%s\n' "$pid"
  done < <(pgrep -x "$EXECUTABLE_NAME" 2>/dev/null || true)
}

wait_for_single_installed_app() {
  local binary="$INSTALL_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
  local pids=()
  local pid command
  for _ in {1..20}; do
    pids=()
    while IFS= read -r pid; do
      [[ -n "$pid" ]] && pids+=("$pid")
    done < <(running_pids_for_bundle_id)
    if [[ ${#pids[@]} -eq 1 ]]; then
      command="$(/bin/ps -p "${pids[0]}" -o command= 2>/dev/null || true)"
      command="${command#"${command%%[![:space:]]*}"}"
      [[ "$command" == "$binary" ]] || die "Running $APP_NAME instance is not the stable installed app: $command"
      printf 'runningInstanceCount=1 pid=%s bundlePath=%s\n' "${pids[0]}" "$INSTALL_BUNDLE"
      return 0
    fi
    [[ ${#pids[@]} -lt 2 ]] || die "Expected one running $APP_NAME instance; found ${#pids[@]}."
    sleep 0.5
  done
  die "$APP_NAME did not appear as one stable installed process after launch."
}

verify_development_control_target() {
  [[ "$SIGNING_CHANNEL" == "development" && "$BUNDLE_ID" == "com.alexjiang.PasteBuddy.dev" ]] \
    || die "The development control is available only for com.alexjiang.PasteBuddy.dev."
  [[ "$INSTALL_BUNDLE" == "$STABLE_DEVELOPMENT_BUNDLE" ]] \
    || die "The development control may target only $STABLE_DEVELOPMENT_BUNDLE."
  [[ "$SOURCE_BRANCH" == "$INTEGRATION_BRANCH" ]] \
    || die "The development control must run from $INTEGRATION_BRANCH."
  local installed_info_plist="$STABLE_DEVELOPMENT_BUNDLE/Contents/Info.plist"
  [[ -f "$installed_info_plist" ]] || die "Stable development app is not installed: $STABLE_DEVELOPMENT_BUNDLE"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$installed_info_plist" 2>/dev/null || true)" == "$BUNDLE_ID" ]] \
    || die "Stable development app has the wrong bundle identity."
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :PasteBuddySourceBranch' "$installed_info_plist" 2>/dev/null || true)" == "$INTEGRATION_BRANCH" ]] \
    || die "Stable development app was not delivered from $INTEGRATION_BRANCH."
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :PasteBuddySourceCommit' "$installed_info_plist" 2>/dev/null || true)" == "$SOURCE_COMMIT" ]] \
    || die "Stable development app does not match the current integrated commit; install it through --verify first."
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:0' "$installed_info_plist" 2>/dev/null || true)" == "pastebuddy-dev" ]] \
    || die "Stable development app does not expose the development control URL."
}

open_development_panel() {
  verify_development_control_target
  local panel="${2:-}"
  case "$panel" in
    shelf|side-panel)
      ;;
    *)
      die "usage: $0 --open-panel [shelf|side-panel]"
      ;;
  esac
  /usr/bin/open -a "$STABLE_DEVELOPMENT_BUNDLE" "pastebuddy-dev://panel/$panel"
  wait_for_single_installed_app
}

case "$MODE" in
  --open-panel|open-panel)
    open_development_panel "$@"
    exit 0
    ;;
esac

is_adhoc_sign_identity() {
  local identity="$1"
  local normalized
  normalized="$(printf '%s' "$identity" | tr '[:upper:]' '[:lower:]')"
  case "$normalized" in
    ""|"-"|"adhoc"|"ad-hoc"|"ad hoc"|"sign to run locally")
      return 0
      ;;
  esac
  return 1
}

required_identity_prefix() {
  case "$SIGNING_CHANNEL" in
    development)
      printf '%s\n' "Apple Development"
      ;;
    release)
      printf '%s\n' "Developer ID Application"
      ;;
    *)
      die "Unsupported PASTEBUDDY_SIGNING_CHANNEL='$SIGNING_CHANNEL'. Use 'development' or 'release'."
      ;;
  esac
}

resolve_code_sign_keychain() {
  local keychain
  keychain="${PASTEBUDDY_CODESIGN_KEYCHAIN:-}"
  if [[ -z "$keychain" ]]; then
    keychain="$(/usr/bin/security default-keychain -d user 2>/dev/null | tr -d '" ' || true)"
  fi
  [[ -n "$keychain" ]] || die "Could not resolve a code signing keychain. Set PASTEBUDDY_CODESIGN_KEYCHAIN to a local keychain path."
  if [[ -n "$keychain" && ! -f "$keychain" ]]; then
    die "Configured code signing keychain does not exist: $keychain"
  fi
  printf '%s\n' "$keychain"
}

mode_installs_app() {
  case "$MODE" in
    run|--debug|debug|--logs|logs|--telemetry|telemetry|--verify|verify|--install|install|--install-package|install-package)
      return 0
      ;;
  esac
  return 1
}

mode_packages_app() {
  case "$MODE" in
    --package|package|--install-package|install-package)
      return 0
      ;;
  esac
  return 1
}

assert_committed_package_source() {
  mode_packages_app || return 0
  [[ -z "$(/usr/bin/git -C "$ROOT_DIR" status --porcelain --untracked-files=normal)" ]] \
    || die "Refusing to package an uncommitted source state; commit the exact source before producing a signed artifact."
}

assert_committed_package_source
if [[ "$SIGNING_CHANNEL" == "release" ]] && mode_installs_app; then
  die "Developer ID builds are distribution artifacts, not local install/verify builds. Use script/release_macos.sh from an approved release workflow."
fi

CODESIGN_KEYCHAIN="$(resolve_code_sign_keychain)"

code_signing_identities() {
  /usr/bin/security find-identity -v -p codesigning "$CODESIGN_KEYCHAIN" 2>/dev/null || true
}

parse_identity_line() {
  local line="$1"
  if [[ "$line" =~ ^[[:space:]]*[0-9]+\)[[:space:]]+([A-Fa-f0-9]+)[[:space:]]+\"(.+)\"$ ]]; then
    printf '%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  fi
}

identity_record_for() {
  local requested="$1"
  local parsed hash label matched_record matched_count
  matched_record=""
  matched_count=0
  while IFS= read -r parsed; do
    [[ -n "$parsed" ]] || continue
    hash="${parsed%%$'\t'*}"
    label="${parsed#*$'\t'}"
    if [[ "$requested" == "$hash" ]]; then
      printf '%s\t%s\n' "$hash" "$label"
      return 0
    fi
    if [[ "$requested" == "$label" ]]; then
      matched_record="$(printf '%s\t%s\n' "$hash" "$label")"
      matched_count=$((matched_count + 1))
    fi
  done < <(code_signing_identities | while IFS= read -r line; do parse_identity_line "$line"; done)

  if [[ "$matched_count" -eq 1 ]]; then
    printf '%s' "$matched_record"
    return 0
  fi
  if [[ "$matched_count" -gt 1 ]]; then
    die "Signing identity '$requested' is ambiguous; set PASTEBUDDY_CODESIGN_IDENTITY to a certificate hash from 'security find-identity -v -p codesigning'."
  fi
  return 1
}

find_unique_identity_with_prefix() {
  local prefix="$1"
  local parsed hash label
  local candidates=()
  while IFS= read -r parsed; do
    [[ -n "$parsed" ]] || continue
    hash="${parsed%%$'\t'*}"
    label="${parsed#*$'\t'}"
    if [[ "$label" == "$prefix"* ]]; then
      candidates+=("$hash")
    fi
  done < <(code_signing_identities | while IFS= read -r line; do parse_identity_line "$line"; done)
  case "${#candidates[@]}" in
    0)
      return 1
      ;;
    1)
      printf '%s\n' "${candidates[0]}"
      ;;
    *)
      echo "Multiple '$prefix' identities are valid in the configured keychain. Set PASTEBUDDY_CODESIGN_IDENTITY to the intended certificate SHA-1 hash." >&2
      return 2
      ;;
  esac
}

validate_identity_matches_channel() {
  local identity="$1"
  local label="$2"
  local required_prefix="$3"

  if is_adhoc_sign_identity "$identity"; then
    die "PasteBuddy refuses ad-hoc signing. Use Apple Development for daily builds or Developer ID Application for release/install verification."
  fi

  if [[ "$label" != "$required_prefix"* ]]; then
    die "Signing identity '$identity' is not valid for PASTEBUDDY_SIGNING_CHANNEL='$SIGNING_CHANNEL'. Expected identity prefix: '$required_prefix'."
  fi
}

resolve_code_sign_identity() {
  local required_prefix requested record identity label identity_status
  required_prefix="$(required_identity_prefix)"

  if [[ -n "${PASTEBUDDY_CODESIGN_IDENTITY:-}" ]]; then
    requested="$PASTEBUDDY_CODESIGN_IDENTITY"
    if is_adhoc_sign_identity "$requested"; then
      die "PasteBuddy refuses ad-hoc signing. Use Apple Development for daily builds or Developer ID Application for release/install verification."
    fi
    record="$(identity_record_for "$requested")" \
      || die "Could not find requested signing identity '$requested' in the keychain."
    identity="${record%%$'\t'*}"
    label="${record#*$'\t'}"
    validate_identity_matches_channel "$requested" "$label" "$required_prefix"
    printf '%s\n' "$identity"
    return
  fi

  identity_status=0
  identity="$(find_unique_identity_with_prefix "$required_prefix")" || identity_status=$?
  case "$identity_status" in
    0)
      ;;
    1)
      die "No '$required_prefix' code signing identity found. PasteBuddy will not build with ad-hoc signing."
      ;;
    *)
      return "$identity_status"
      ;;
  esac
  printf '%s\n' "$identity"
}

resolve_sentry_dsn() {
  local configured account dsn
  configured="${PASTEBUDDY_SENTRY_DSN:-${SENTRY_DSN:-}}"
  if [[ -n "$configured" ]]; then
    printf '%s\n' "$configured"
    return
  fi

  for account in "$SENTRY_KEYCHAIN_ACCOUNT" "$SENTRY_KEYCHAIN_FALLBACK_ACCOUNT"; do
    [[ -n "$account" ]] || continue
    dsn="$(/usr/bin/security find-generic-password -w -s "$SENTRY_KEYCHAIN_SERVICE" -a "$account" 2>/dev/null || true)"
    if [[ -n "$dsn" ]]; then
      printf '%s\n' "$dsn"
      return
    fi
  done
}

assert_coordinated_install_source() {
  mode_installs_app || return 0
  [[ "$INSTALL_BUNDLE" == "$STABLE_DEVELOPMENT_BUNDLE" ]] || return 0
  [[ "$SIGNING_CHANNEL" == "development" && "$BUNDLE_ID" == "com.alexjiang.PasteBuddy.dev" ]] \
    || die "The stable development app may only use the development signing channel and bundle identity."
  [[ "$SOURCE_BRANCH" == "$INTEGRATION_BRANCH" ]] \
    || die "Refusing to overwrite $STABLE_DEVELOPMENT_BUNDLE from '$SOURCE_BRANCH'. Use $INTEGRATION_BRANCH."
  [[ -z "$(/usr/bin/git -C "$ROOT_DIR" status --porcelain --untracked-files=normal)" ]] \
    || die "Refusing to install an uncommitted source state into $STABLE_DEVELOPMENT_BUNDLE."
  [[ "$STAGE_ROOT" == "$DEFAULT_STAGE_ROOT" ]] \
    || die "Refusing shared or caller-controlled staging for $STABLE_DEVELOPMENT_BUNDLE."
}

assert_coordinated_install_source
CODESIGN_IDENTITY="$(resolve_code_sign_identity)"

run_coordinated_install_gate_tests() {
  mode_installs_app || return 0
  [[ "$INSTALL_BUNDLE" == "$STABLE_DEVELOPMENT_BUNDLE" ]] || return 0
  python3 Tests/test_localization_catalog_workflow.py --quiet
  bash Tests/test_copy_compiled_localizations.sh
  run_required_test_filter PasteBuddyAppRuntimeTests/testDevelopmentPanel
  run_required_test_filter PasteBuddyAppRuntimeTests/testShelfSingleClickSelectionIsImmediateAndOnlyDoubleClickPastes
  run_required_test_filter PasteBuddyAppRuntimeTests/testShelfShiftSelectionExtendsFromTheExistingAnchor
  run_required_test_filter PasteBuddyAppRuntimeTests/testShelfAndSidePanelRouteShiftArrowToRangeSelection
  run_required_test_filter PasteBuddyAppRuntimeTests/testClipboardPanelArrowKeyCommandUsesExactEventModifiers
  run_required_test_filter PasteBuddyAppRuntimeTests/testClipboardPanelsUseNativeCopyCommandForTheirLocalSelection
  run_required_test_filter PasteBuddyAppRuntimeTests/testPanelPasteCommandRoutesCardsButPreservesEditableFieldPaste
  run_required_test_filter PasteBuddyAppRuntimeTests/testPanelWindowOwnsNativePasteResponder
  run_required_test_filter PasteBuddyAppRuntimeTests/testPanelPasteGateRejectsStaleAsyncSelection
  run_required_test_filter PasteBuddyAppRuntimeTests/testBothPanelModesShareNativeCommandVPasteRoute
  run_required_test_filter PasteBuddyAppRuntimeTests/testSharedPanelPagingStateReachesAll501ItemsWithoutDuplicates
  run_required_test_filter PasteBuddyAppRuntimeTests/testSharedPanelPagingRejectsOldQueryResponseAfterReset
  run_required_test_filter PasteBuddyAppRuntimeTests/testBothPanelModesLoadSubsequentPagesThroughSharedPagingState
  run_required_test_filter PasteBuddyAppRuntimeTests/testBothPanelModesUseSharedPinStateAndPinnedPastePolicy
  run_required_test_filter PasteBuddyAppRuntimeTests/testShelfLayoutPolicyContainsEveryRegionAndCardAcrossDisplays
  run_required_test_filter PasteBuddyAppRuntimeTests/testShelfAndSidePanelShareSourceFilterStateAndTokenSemantics
  run_required_test_filter PasteBuddyStoreTests/testSourceAppFilterReplacementAndClearingPreserveOtherQueryState
  run_required_test_filter PasteBuddyAppRuntimeTests/testPinnedShelfAndSidePanelDoNotDismissForOutsideClick
  run_required_test_filter HistoryCardTimestampFormatterTests
  run_required_test_filter PasteBuddyStoreTests/testCaptureAndSyncRetainItem501AcrossSaveAndRelaunch
  run_required_test_filter PasteBuddyStoreTests/testPanelPagingMakesAll501RepositoryItemsReachableWithFiltersAndScopes
  run_required_test_filter PasteBuddyStoreTests/testStorageConfigurationDropsLegacyCountCapWithoutChangingAgePolicy
  run_required_test_filter PasteBuddyStoreTests/testRepositoryPagingUsesUniqueTieBreakerForEqualTimestamps
  run_required_test_filter PasteBuddyStoreTests/testRepositoryPagingUsesEffectiveContentTypeAcrossMultipleBoundaries
  run_required_test_filter PasteBuddyStoreTests/testConfiguredStaleRepositoryFailsClosedWithoutSnapshotFallback
  run_required_test_filter PasteBuddyStoreTests/testRepositorySyncInFlightKeepsEveryHistoryTransitionOnLastCoherentRevision
  run_required_test_filter PasteBuddyStoreTests/testRepositorySyncReadinessAdvancesQueryRevisionAndReloadsHistory
  run_required_test_filter PasteBuddyStoreTests/testFlushDoesNotMarkRepositoryCurrentWhenSnapshotChangesDuringSync
  run_required_test_filter ClipboardMonitorTests/testPasteBuddyCopyDoesNotInvalidateRepositoryBackedHistory
  run_required_test_filter PasteBuddyStoreTests/testSharedImportRetainsItem501AcrossSaveAndRelaunch
  run_required_test_filter PasteBuddyStoreTests/testSnapshotDatabaseMigratorRetainsItem501
  run_required_test_filter PasteBuddyStoreTests/testEffectiveContentTypesMigrationBackfillsLegacySQLiteAcross501Rows
  run_required_test_filter PasteBuddyStoreTests/testRepositorySyncRepairsStaleEffectiveContentTypes
  run_required_test_filter PasteBuddyStoreTests/testInMemoryStoreDoesNotTruncateHistoryAtRepositoryPageSize
  run_required_test_filter PasteBuddyAppRuntimeTests/testBothClipboardPanelsShowRepositoryQueryFailure
  run_required_test_filter PasteBuddyAppRuntimeTests/testBothClipboardPanelsUseNeutralLoadingInsteadOfUnavailableOrZeroDuringRepositoryTransition
  run_required_test_filter PasteBuddyAppRuntimeTests/testSharedPanelHistoryAvailabilityFailsClosed
  run_required_test_filter LocalizationResourceTests
  run_required_test_filter CopyConfirmationFeedbackTests
  run_required_test_filter PasteboardWriterTests/testCopyReportsPasteboardWriteSuccess
  run_required_test_filter PasteboardWriterTests/testNativeCopyCommand
  run_required_test_filter PasteboardWriterTests/testDirectPaste
}

run_required_test_filter() {
  local filter="$1"
  local output
  output="$(mktemp /private/tmp/pastebuddy-required-test.XXXXXX)"
  if ! swift test "${SWIFT_PACKAGE_ARGS[@]}" --filter "$filter" 2>&1 | /usr/bin/tee "$output"; then
    rm -f "$output"
    return 1
  fi
  /usr/bin/grep -Eq 'Executed [1-9][0-9]* tests?' "$output" \
    || die "Required integration test filter matched no XCTest cases: $filter"
  rm -f "$output"
}

kill_existing_app() {
  local pids=()
  local pid
  while IFS= read -r pid; do
    [[ -n "$pid" ]] && pids+=("$pid")
  done < <(running_pids_for_bundle_id)
  [[ ${#pids[@]} -gt 0 ]] || return 0
  kill "${pids[@]}" >/dev/null 2>&1 || true
  for _ in {1..50}; do
    local remaining=0
    for pid in "${pids[@]}"; do
      if kill -0 "$pid" >/dev/null 2>&1; then
        remaining=1
        break
      fi
    done
    [[ "$remaining" -eq 0 ]] && return 0
    sleep 0.1
  done
  kill -9 "${pids[@]}" >/dev/null 2>&1 || true
}

run_coordinated_install_gate_tests

swift build "${SWIFT_PACKAGE_ARGS[@]}"
BUILD_DIR="$(swift build "${SWIFT_PACKAGE_ARGS[@]}" --show-bin-path)"
BUILD_BINARY="$BUILD_DIR/$EXECUTABLE_NAME"
MCP_BUILD_BINARY="$BUILD_DIR/PasteBuddyMCP"
RESOURCE_BUNDLE="$BUILD_DIR/${EXECUTABLE_NAME}_${EXECUTABLE_NAME}.bundle"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_MACOS" "$APP_RESOURCES"
/usr/bin/ditto --norsrc --noextattr "$BUILD_BINARY" "$APP_BINARY"
chmod +x "$APP_BINARY"
LINKED_SDK_VERSION="$(/usr/bin/xcrun vtool -show-build "$APP_BINARY" | /usr/bin/awk '/^[[:space:]]+sdk / { print $2; exit }')"
[[ "$LINKED_SDK_VERSION" == "$MACOS_SDK_VERSION" ]] \
  || die "PasteBuddy linked against macOS SDK $LINKED_SDK_VERSION; expected $MACOS_SDK_VERSION."
[[ -x "$MCP_BUILD_BINARY" ]] || die "Missing PasteBuddyMCP executable: $MCP_BUILD_BINARY"
/usr/bin/ditto --norsrc --noextattr "$MCP_BUILD_BINARY" "$APP_MACOS/PasteBuddyMCP"
chmod +x "$APP_MACOS/PasteBuddyMCP"
[[ -d "$RESOURCE_BUNDLE" ]] || die "Missing SwiftPM resource bundle: $RESOURCE_BUNDLE"
/usr/bin/ditto --norsrc --noextattr "$RESOURCE_BUNDLE" "$APP_RESOURCES/$(basename "$RESOURCE_BUNDLE")"
"$ROOT_DIR/script/copy_compiled_localizations.sh" "$RESOURCE_BUNDLE" "$APP_RESOURCES" \
  || die "Failed to copy compiled localizations into the app bundle."
if [[ -f "$APP_ICON_SOURCE" ]]; then
  /usr/bin/ditto --norsrc --noextattr "$APP_ICON_SOURCE" "$APP_RESOURCES/$APP_ICON_NAME"
fi

cat >"$INFO_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>$EXECUTABLE_NAME</string>
  <key>CFBundleDisplayName</key>
  <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleIconFile</key>
  <string>$APP_ICON_NAME</string>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$APP_BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key>
  <string>$MIN_SYSTEM_VERSION</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>PasteBuddySigningChannel</key>
  <string>$SIGNING_CHANNEL</string>
  <key>PasteBuddyCodeSigningIdentity</key>
  <string>$CODESIGN_IDENTITY</string>
  <key>PasteBuddyStableAppPath</key>
  <string>$INSTALL_BUNDLE</string>
  <key>PasteBuddySourceBranch</key>
  <string>$SOURCE_BRANCH</string>
  <key>PasteBuddySourceCommit</key>
  <string>$SOURCE_COMMIT</string>
</dict>
</plist>
PLIST

/usr/bin/plutil -insert UTExportedTypeDeclarations -json \
  '[{"UTTypeIdentifier":"app.pastebuddy.pinboard-item-ids","UTTypeConformsTo":["public.data"],"UTTypeDescription":"PasteBuddy Pinboard Items"}]' \
  "$INFO_PLIST"

CONFIGURED_SENTRY_DSN="$(resolve_sentry_dsn)"
CONFIGURED_SENTRY_ENVIRONMENT="${PASTEBUDDY_SENTRY_ENVIRONMENT:-}"
if [[ -n "$CONFIGURED_SENTRY_DSN" ]]; then
  /usr/bin/plutil -insert PasteBuddySentryDSN -string "$CONFIGURED_SENTRY_DSN" "$INFO_PLIST"
fi
if [[ -n "$CONFIGURED_SENTRY_ENVIRONMENT" ]]; then
  /usr/bin/plutil -insert PasteBuddySentryEnvironment -string "$CONFIGURED_SENTRY_ENVIRONMENT" "$INFO_PLIST"
fi
if [[ "$SIGNING_CHANNEL" == "development" && "$BUNDLE_ID" == "com.alexjiang.PasteBuddy.dev" ]]; then
  /usr/bin/plutil -insert CFBundleURLTypes -json \
    '[{"CFBundleURLName":"com.alexjiang.PasteBuddy.dev.panel","CFBundleURLSchemes":["pastebuddy-dev"]}]' \
    "$INFO_PLIST"
fi
plist_array_contains() {
  local plist="$1"
  local key_path="$2"
  local expected="$3"
  local index=0 value
  while value="$(/usr/libexec/PlistBuddy -c "Print :$key_path:$index" "$plist" 2>/dev/null)"; do
    [[ "$value" == "$expected" ]] && return 0
    index=$((index + 1))
  done
  return 1
}

validate_cloudkit_provisioning_profile() {
  local profile="$1"
  local decoded="$STAGE_ROOT/provisioning-profile.plist"
  local platform prefix app_identifier cloud_environment expected_environment
  /usr/bin/security cms -D -i "$profile" -o "$decoded" \
    || die "Could not decode CloudKit provisioning profile: $profile"
  /usr/bin/python3 -c 'import datetime, plistlib, sys; p=plistlib.load(open(sys.argv[1], "rb")); created=p.get("CreationDate"); expires=p.get("ExpirationDate"); now=datetime.datetime.now(expires.tzinfo) if expires and expires.tzinfo else datetime.datetime.utcnow(); ok=created is not None and expires is not None and created <= now < expires; raise SystemExit(0 if ok else 1)' "$decoded" \
    || die "CloudKit provisioning profile is not currently valid."

  platform="$(/usr/libexec/PlistBuddy -c 'Print :Platform:0' "$decoded" 2>/dev/null || true)"
  [[ "$platform" == "OSX" || "$platform" == "macOS" ]] \
    || die "CloudKit provisioning profile is not a macOS profile (Platform=$platform)."
  prefix="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationIdentifierPrefix:0' "$decoded" 2>/dev/null || true)"
  CLOUDKIT_PROFILE_TEAM_ID="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$decoded" 2>/dev/null || true)"
  [[ -n "$prefix" && -n "$CLOUDKIT_PROFILE_TEAM_ID" ]] \
    || die "CloudKit provisioning profile is missing its application prefix or Team ID."
  [[ "$CLOUDKIT_PROFILE_TEAM_ID" == "$EXPECTED_TEAM_ID" ]] \
    || die "CloudKit provisioning profile Team ID '$CLOUDKIT_PROFILE_TEAM_ID' does not match expected Team ID '$EXPECTED_TEAM_ID'."
  app_identifier="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$decoded" 2>/dev/null || /usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$decoded" 2>/dev/null || true)"
  if [[ "$app_identifier" != "$prefix$BUNDLE_ID" ]]; then
    [[ "$app_identifier" == *"*" && "$prefix$BUNDLE_ID" == "${app_identifier%\*}"* ]] \
      || die "CloudKit provisioning profile does not authorize bundle '$BUNDLE_ID'."
  fi
  plist_array_contains "$decoded" "Entitlements:com.apple.developer.icloud-services" "CloudKit" \
    || die "Provisioning profile does not authorize CloudKit."
  plist_array_contains "$decoded" "Entitlements:com.apple.developer.icloud-container-identifiers" "iCloud.com.alexjiang.PasteBuddy" \
    || die "Provisioning profile does not authorize iCloud.com.alexjiang.PasteBuddy."

  expected_environment="Development"
  [[ "$SIGNING_CHANNEL" == "development" ]] || expected_environment="Production"
  cloud_environment="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.icloud-container-environment' "$decoded" 2>/dev/null || true)"
  [[ "$cloud_environment" == "$expected_environment" ]] \
    || die "CloudKit profile environment '$cloud_environment' does not match signing channel '$SIGNING_CHANNEL'."
  CLOUDKIT_CONTAINER_ENVIRONMENT="$cloud_environment"

  CLOUDKIT_KEYCHAIN_ACCESS_GROUP="${prefix}com.alexjiang.PasteBuddy.shared"
  CLOUDKIT_APP_IDENTIFIER="${prefix}${BUNDLE_ID}"
  plist_array_contains "$decoded" "Entitlements:keychain-access-groups" "$CLOUDKIT_KEYCHAIN_ACCESS_GROUP" \
    || die "Provisioning profile does not authorize shared Keychain group '$CLOUDKIT_KEYCHAIN_ACCESS_GROUP'."

  /bin/cp "$ROOT_DIR/Support/Entitlements/PasteBuddy.entitlements" "$GENERATED_ENTITLEMENTS"
  /usr/bin/plutil -replace keychain-access-groups -json "[\"$CLOUDKIT_KEYCHAIN_ACCESS_GROUP\"]" "$GENERATED_ENTITLEMENTS"
  /usr/bin/plutil -replace com.apple.developer.icloud-container-environment -string "$CLOUDKIT_CONTAINER_ENVIRONMENT" "$GENERATED_ENTITLEMENTS"
  /usr/bin/plutil -insert com.apple.developer.team-identifier -string "$CLOUDKIT_PROFILE_TEAM_ID" "$GENERATED_ENTITLEMENTS"
  /usr/bin/plutil -insert com.apple.application-identifier -string "$CLOUDKIT_APP_IDENTIFIER" "$GENERATED_ENTITLEMENTS"
}

if [[ -n "$CLOUDKIT_PROVISIONING_PROFILE" ]]; then
  [[ -f "$CLOUDKIT_PROVISIONING_PROFILE" ]] \
    || die "Configured CloudKit provisioning profile does not exist: $CLOUDKIT_PROVISIONING_PROFILE"
  validate_cloudkit_provisioning_profile "$CLOUDKIT_PROVISIONING_PROFILE"
  /usr/bin/ditto --norsrc --noextattr "$CLOUDKIT_PROVISIONING_PROFILE" \
    "$APP_CONTENTS/embedded.provisionprofile"
  CLOUDKIT_CAPABILITY_CONFIGURED=true
  /usr/bin/plutil -insert PasteBuddyKeychainAccessGroup -string \
    "$CLOUDKIT_KEYCHAIN_ACCESS_GROUP" "$INFO_PLIST"
fi
/usr/bin/plutil -insert PasteBuddyCloudKitCapabilityConfigured -bool \
  "$CLOUDKIT_CAPABILITY_CONFIGURED" "$INFO_PLIST"

assert_safe_bundle_path() {
  local bundle="$1"
  [[ -n "$bundle" ]] || die "Refusing to operate on an empty app bundle path."
  [[ "$bundle" == *.app ]] || die "Refusing to operate on non-.app path: $bundle"
  [[ "$bundle" != "/" ]] || die "Refusing to operate on root path."
}

verify_code_signature() {
  local bundle="$1"
  local details requirements
  local signed_entitlements="$STAGE_ROOT/signed-entitlements.plist"

  /usr/bin/codesign --verify --deep --strict --verbose=4 "$bundle" >/dev/null
  details="$(/usr/bin/codesign -dvvv "$bundle" 2>&1)"

  if [[ "$details" == *"Signature=adhoc"* ]]; then
    die "Refusing ad-hoc signed app bundle: $bundle"
  fi
  if [[ "$details" == *"Authority=(unavailable)"* ]]; then
    die "Code signature authority is unavailable for $bundle. Re-sign from a normal macOS session with a trusted certificate chain."
  fi
  if [[ "$details" == *"TeamIdentifier=not set"* ]]; then
    die "Code signature has no TeamIdentifier for $bundle."
  fi
  if [[ "$details" != *"TeamIdentifier=$EXPECTED_TEAM_ID"* ]]; then
    die "Code signature Team ID does not match expected '$EXPECTED_TEAM_ID'."
  fi
  if [[ -n "$CLOUDKIT_PROFILE_TEAM_ID" && "$details" != *"TeamIdentifier=$CLOUDKIT_PROFILE_TEAM_ID"* ]]; then
    die "Signing identity Team ID does not match the CloudKit provisioning profile."
  fi
  if [[ "$CLOUDKIT_CAPABILITY_CONFIGURED" == true ]]; then
    /usr/bin/codesign -d --entitlements :- "$bundle" >"$signed_entitlements" 2>/dev/null \
      || die "Could not read signed CloudKit entitlements from $bundle."
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.team-identifier' "$signed_entitlements" 2>/dev/null || true)" == "$CLOUDKIT_PROFILE_TEAM_ID" ]] \
      || die "Signed app Team entitlement does not match the provisioning profile."
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.application-identifier' "$signed_entitlements" 2>/dev/null || true)" == "$CLOUDKIT_APP_IDENTIFIER" ]] \
      || die "Signed app application identifier does not match '$BUNDLE_ID'."
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.icloud-container-environment' "$signed_entitlements" 2>/dev/null || true)" == "$CLOUDKIT_CONTAINER_ENVIRONMENT" ]] \
      || die "Signed app CloudKit environment does not match the provisioning profile."
    plist_array_contains "$signed_entitlements" "com.apple.developer.icloud-container-identifiers" "iCloud.com.alexjiang.PasteBuddy" \
      || die "Signed app is missing its CloudKit container entitlement."
    plist_array_contains "$signed_entitlements" "keychain-access-groups" "$CLOUDKIT_KEYCHAIN_ACCESS_GROUP" \
      || die "Signed app is missing its shared Keychain access group."
  fi
  if [[ "$details" != *"Identifier=$BUNDLE_ID"* ]]; then
    printf '%s\n' "$details" >&2
    die "Signed bundle identifier does not match expected '$BUNDLE_ID'."
  fi
  requirements="$(/usr/bin/codesign -d -r- "$bundle" 2>&1)"
  [[ "$requirements" == *"identifier \"$BUNDLE_ID\""* ]] \
    || die "Designated requirement does not bind the signed app to '$BUNDLE_ID'."
}

sign_app() {
  local bundle="$1"
  assert_safe_bundle_path "$bundle"
  local nested_binary="$bundle/Contents/MacOS/PasteBuddyMCP"
  local nested_codesign_args=(--force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID.mcp")
  local codesign_args=(--force --sign "$CODESIGN_IDENTITY" --identifier "$BUNDLE_ID")
  if [[ -n "$CODESIGN_KEYCHAIN" ]]; then
    nested_codesign_args+=(--keychain "$CODESIGN_KEYCHAIN")
    codesign_args+=(--keychain "$CODESIGN_KEYCHAIN")
  fi
  if [[ "$SIGNING_CHANNEL" == "release" ]]; then
    nested_codesign_args+=(--timestamp --options runtime)
    codesign_args+=(--timestamp --options runtime)
  fi
  if [[ "$CLOUDKIT_CAPABILITY_CONFIGURED" == true ]]; then
    codesign_args+=(--entitlements "$GENERATED_ENTITLEMENTS")
  fi
  /usr/bin/codesign "${nested_codesign_args[@]}" "$nested_binary"
  /usr/bin/codesign "${codesign_args[@]}" "$bundle"
  verify_code_signature "$bundle"
}

sign_app "$APP_BUNDLE"

package_app() {
  local source_bundle="${1:-$APP_BUNDLE}"
  mkdir -p "$DIST_DIR"
  rm -f "$PACKAGE_ZIP"
  /usr/bin/ditto -c -k --norsrc --noextattr --keepParent "$source_bundle" "$PACKAGE_ZIP"
  printf 'Packaged %s\n' "$PACKAGE_ZIP"
}

install_app() {
  assert_coordinated_install_source
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :PasteBuddySourceBranch' "$INFO_PLIST")" == "$SOURCE_BRANCH" ]] \
    || die "Staged app source branch does not match the coordinated source."
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :PasteBuddySourceCommit' "$INFO_PLIST")" == "$(/usr/bin/git -C "$ROOT_DIR" rev-parse HEAD)" ]] \
    || die "Staged app source commit does not match the current coordinated HEAD."
  kill_existing_app
  assert_safe_bundle_path "$INSTALL_BUNDLE"
  if [[ "$INSTALL_BUNDLE" == "$STABLE_DEVELOPMENT_BUNDLE" && -d "$INSTALL_BUNDLE" ]]; then
    /usr/bin/chflags nouchg "$INSTALL_BUNDLE"
  fi
  trap '[[ -d "$INSTALL_BUNDLE" ]] && /usr/bin/chflags uchg "$INSTALL_BUNDLE" || true' EXIT
  rm -rf "$INSTALL_BUNDLE"
  /usr/bin/ditto --norsrc --noextattr "$APP_BUNDLE" "$INSTALL_BUNDLE"
  sign_app "$INSTALL_BUNDLE"
  if [[ "$INSTALL_BUNDLE" == "$STABLE_DEVELOPMENT_BUNDLE" ]]; then
    /usr/bin/chflags uchg "$INSTALL_BUNDLE"
  fi
  trap - EXIT
  printf 'Installed %s signed with %s (%s, %s)\n' "$INSTALL_BUNDLE" "$CODESIGN_IDENTITY" "$SIGNING_CHANNEL" "$BUNDLE_ID"
}

open_app() {
  /usr/bin/open "$INSTALL_BUNDLE"
  wait_for_single_installed_app
}

print_runtime_diagnostics() {
  local binary="$INSTALL_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
  [[ -x "$binary" ]] || die "Runtime diagnostics binary is missing: $binary"
  printf 'Runtime diagnostics for %s:\n' "$INSTALL_BUNDLE"
  "$binary" --print-runtime-diagnostics
}

case "$MODE" in
  run)
    install_app
    print_runtime_diagnostics
    open_app
    ;;
  --debug|debug)
    install_app
    print_runtime_diagnostics
    lldb -- "$INSTALL_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
    ;;
  --logs|logs)
    install_app
    print_runtime_diagnostics
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$EXECUTABLE_NAME\""
    ;;
  --telemetry|telemetry)
    install_app
    print_runtime_diagnostics
    open_app
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
    ;;
  --verify|verify)
    install_app
    print_runtime_diagnostics
    /usr/bin/open -W "$INSTALL_BUNDLE" &
    OPEN_PID="$!"
    wait_for_single_installed_app
    kill "$OPEN_PID" >/dev/null 2>&1 || true
    ;;
  --install|install)
    install_app
    ;;
  --package|package)
    package_app
    ;;
  --install-package|install-package)
    install_app
    package_app "$INSTALL_BUNDLE"
    ;;
  *)
    echo "usage: $0 [run|--debug|--logs|--telemetry|--verify|--install|--package|--install-package|--open-panel [shelf|side-panel]]" >&2
    exit 2
    ;;
esac
