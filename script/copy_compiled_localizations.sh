#!/usr/bin/env bash
set -euo pipefail

RESOURCE_BUNDLE="${1:?resource bundle path is required}"
APP_RESOURCES="${2:?app resources path is required}"

[[ -d "$RESOURCE_BUNDLE" ]] || {
  echo "Missing SwiftPM resource bundle: $RESOURCE_BUNDLE" >&2
  exit 1
}

RESOURCE_ROOT="$RESOURCE_BUNDLE"
if [[ -d "$RESOURCE_BUNDLE/Contents/Resources" ]]; then
  RESOURCE_ROOT="$RESOURCE_BUNDLE/Contents/Resources"
fi

COMPILED_ROOT=""
cleanup_compiled_root() {
  [[ -z "$COMPILED_ROOT" ]] || rm -rf "$COMPILED_ROOT"
}
trap cleanup_compiled_root EXIT

for locale in en zh-Hans; do
  [[ -f "$RESOURCE_ROOT/$locale.lproj/Localizable.strings" ]] || MISSING_COMPILED_LOCALIZATION=1
done

if [[ "${MISSING_COMPILED_LOCALIZATION:-0}" == "1" && -f "$RESOURCE_ROOT/Localizable.xcstrings" ]]; then
  COMPILED_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/pastebuddy-xcstrings.XXXXXX")"
  /usr/bin/xcrun xcstringstool compile \
    "$RESOURCE_ROOT/Localizable.xcstrings" \
    --output-directory "$COMPILED_ROOT" \
    --language en \
    --language zh-Hans \
    --serialization-format text || {
      echo "Failed to compile Localizable.xcstrings" >&2
      exit 1
    }
  RESOURCE_ROOT="$COMPILED_ROOT"
fi

for locale in en zh-Hans; do
  localization_dir="$RESOURCE_ROOT/$locale.lproj"
  [[ -f "$localization_dir/Localizable.strings" ]] || {
    echo "Missing compiled $locale localization: $localization_dir/Localizable.strings" >&2
    exit 1
  }
  /usr/bin/ditto --norsrc --noextattr "$localization_dir" "$APP_RESOURCES/$locale.lproj"
done
