#!/bin/zsh
set -euo pipefail

INSTALL_AFTER_BUILD=0
case "${1:-}" in
  "") ;;
  --install) INSTALL_AFTER_BUILD=1 ;;
  *)
    print -u2 "사용법: scripts/build_dmg.sh [--install]"
    exit 2
    ;;
esac

PROJECT_ROOT="${0:A:h:h}"
DIST_DIR="$PROJECT_ROOT/dist"
BUILD_STAMP="$(/bin/date '+%Y%m%d-%H%M%S')"
# 버전은 Packaging/Info.plist 한 곳에서만 정의한다. 예전에는 여기에도 따로
# 적어 두어 둘이 어긋날 수 있었다.
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${0:A:h:h}/Packaging/Info.plist")"
DMG_NAME="시장체온-$APP_VERSION-arm64-$BUILD_STAMP.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
VOLUME_NAME="시장체온 설치"
# Keep build products below a .noindex ancestor so Spotlight/Launch Services
# cannot retain the temporary .app as another installed application.
PACKAGE_TEMP_ROOT="/private/tmp/humanindicator-package.noindex"
/bin/mkdir -p "$PACKAGE_TEMP_ROOT"
PACKAGE_TEMP="$(/usr/bin/mktemp -d "$PACKAGE_TEMP_ROOT/build.XXXXXX")"
APP_PATH="$PACKAGE_TEMP/HumanIndicator.app"
STAGE_DIR="$PACKAGE_TEMP/dmg-root"
MOUNT_DIR="/Volumes/MarketTemperatureInstaller-$BUILD_STAMP"
RW_DMG="$PACKAGE_TEMP/market-temperature-rw.dmg"
TEMP_DMG="$PACKAGE_TEMP/$DMG_NAME"
MODULE_CACHE="$PACKAGE_TEMP/module-cache"
ATTACHED_DEVICE=""
SIGNING_IDENTITY="${MARKET_TEMPERATURE_SIGNING_IDENTITY:-}"
# Keep temporary compilation products ASCII-only so Spotlight cannot register
# composed/decomposed Korean filename variants while the app is being built.
# The signed distribution copy receives its user-facing Korean name below.
MARKET_NAME="시장체온"
INSTALL_APP_NAME="$MARKET_NAME.app"
APPLICATIONS_LINK_NAME="응용 프로그램"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"
INSTALLED_APP="/Applications/$INSTALL_APP_NAME"
LEGACY_INSTALLED_APP="/Applications/HumanIndicator.app"
INSTALL_BACKUP_DIR="/Applications/.HumanIndicator-backup-$BUILD_STAMP"
INSTALL_REPLACEMENT_STARTED=0
INSTALL_BACKUP_ARCHIVE="$PACKAGE_TEMP/previous-install.zip"

if [[ -z "$PROJECT_ROOT" || "$PROJECT_ROOT" == "/" ]]; then
  print -u2 "안전하지 않은 프로젝트 경로입니다."
  exit 1
fi

# A run that was interrupted (or a DMG the user opened and never ejected)
# leaves an installer volume mounted. Spotlight/Launch Services then show that
# leftover copy of the app alongside the real /Applications install as a
# duplicate search result. Clear any such leftovers before building a new one.
for stale_mount in /Volumes/MarketTemperatureInstaller-*(N) "/Volumes/$VOLUME_NAME"; do
  if [[ -d "$stale_mount" ]]; then
    /usr/bin/hdiutil detach "$stale_mount" -force >/dev/null 2>&1 || true
  fi
done

if [[ -z "$SIGNING_IDENTITY" ]]; then
  SIGNING_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/awk '/"Developer ID Application:/ { print $2; exit }')"
fi
if [[ -z "$SIGNING_IDENTITY" ]]; then
  # Xcode가 인증서를 갱신하면 폐기된 이전 인증서가 키체인에 함께 남을 수 있다.
  # security는 생성 순서대로 표시하므로 마지막 Apple Development 항목을 골라
  # 방금 갱신한 인증서보다 오래된 항목으로 다시 서명하지 않게 한다.
  SIGNING_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/awk '/"Apple Development:/ { identity = $2 } END { print identity }')"
fi
if [[ -z "$SIGNING_IDENTITY" ]]; then
  print -u2 "고정 코드 서명 인증서를 찾지 못했습니다."
  print -u2 "MARKET_TEMPERATURE_SIGNING_IDENTITY에 Developer ID Application 또는 Apple Development 인증서 이름/해시를 지정하세요."
  exit 1
fi

cleanup_package_temp() {
	if [[ -n "$ATTACHED_DEVICE" ]]; then
		/usr/bin/hdiutil detach "$ATTACHED_DEVICE" -force >/dev/null 2>&1 || true
	fi
  # Deleting temp .app bundles from disk without telling Launch Services first
  # leaves a phantom "Bundle node not found on disk" registration behind for
  # each one (the intermediate xcodebuild product, the ditto'd $APP_PATH, and
  # the staged DMG copy). Those pile up across repeated builds and can surface
  # as extra, broken entries in Spotlight's application search. Unregister
  # every bundle under this run's temp tree before removing it.
  if [[ -d "$PACKAGE_TEMP" ]]; then
    for bundle in "$PACKAGE_TEMP"/**/*.app(N/); do
      "$LSREGISTER" -u "$bundle" >/dev/null 2>&1 || true
    done
  fi
  if [[ -d "$INSTALL_BACKUP_DIR" ]]; then
    if (( INSTALL_REPLACEMENT_STARTED == 1 )); then
      rollback_new_install || true
    else
      restore_previous_install || true
    fi
  fi
  /bin/rm -rf "$PACKAGE_TEMP"
  /bin/rmdir "$PACKAGE_TEMP_ROOT" 2>/dev/null || true
}
trap cleanup_package_temp EXIT

restore_previous_install() {
  if [[ -f "$INSTALL_BACKUP_ARCHIVE" ]]; then
    /usr/bin/ditto -x -k "$INSTALL_BACKUP_ARCHIVE" "$INSTALL_BACKUP_DIR"
    /bin/rm -f "$INSTALL_BACKUP_ARCHIVE"
  fi
  local previous_apps=("$INSTALL_BACKUP_DIR"/*.app(N/))
  if (( ${#previous_apps} == 0 )); then
    /bin/rmdir "$INSTALL_BACKUP_DIR" 2>/dev/null || true
    return
  fi
  if [[ -d "$INSTALLED_APP" ]]; then
    "$LSREGISTER" -u "$INSTALLED_APP" >/dev/null 2>&1 || true
    /bin/rm -rf "$INSTALLED_APP"
  fi
  for previous_app in "${previous_apps[@]}"; do
    /bin/mv "$previous_app" "/Applications/${previous_app:t}"
    "$LSREGISTER" -f "/Applications/${previous_app:t}" >/dev/null 2>&1 || true
  done
  /bin/rmdir "$INSTALL_BACKUP_DIR" 2>/dev/null || true
}

rollback_new_install() {
  if [[ -d "$INSTALLED_APP" ]]; then
    "$LSREGISTER" -u "$INSTALLED_APP" >/dev/null 2>&1 || true
    /bin/rm -rf "$INSTALLED_APP"
  fi
  restore_previous_install
  INSTALL_REPLACEMENT_STARTED=0
}

install_distribution_copy() {
  if [[ -e "$INSTALL_BACKUP_DIR" ]]; then
    print -u2 "이전 설치 작업의 백업 경로가 남아 있습니다: $INSTALL_BACKUP_DIR"
    exit 1
  fi

  /bin/mkdir "$INSTALL_BACKUP_DIR"
  /usr/bin/codesign --verify --deep --strict "$APP_PATH"

  # Replacing an app without unregistering the old bundle first makes macOS
  # 27 beta append another Launch Services record for the same path. Move all
  # known production/legacy copies aside only after the new copy is verified.
  for previous_app in "$INSTALLED_APP" "$LEGACY_INSTALLED_APP"; do
    if [[ -d "$previous_app" ]]; then
      "$LSREGISTER" -u "$previous_app" >/dev/null 2>&1 || true
      local backup_app="$INSTALL_BACKUP_DIR/${previous_app:t}"
      /bin/mv "$previous_app" "$backup_app"
      # The stale Launch Services record follows the old file node to this
      # backup path on macOS 27 beta. Unregister the moved node too.
      "$LSREGISTER" -u "$backup_app" >/dev/null 2>&1 || true
    fi
  done

  # Preserve rollback as an archive, then remove old bundle nodes before gc.
  # Unregistering a still-existing moved app leaves a launch-disabled record
  # on macOS 27; deleting it after gc leaves that record behind indefinitely.
  local backup_apps=("$INSTALL_BACKUP_DIR"/*.app(N/))
  if (( ${#backup_apps} > 0 )); then
    /usr/bin/ditto -c -k "$INSTALL_BACKUP_DIR" "$INSTALL_BACKUP_ARCHIVE"
    for previous_app in "$INSTALL_BACKUP_DIR"/*.app(N/); do
      "$LSREGISTER" -u "$previous_app" >/dev/null 2>&1 || true
      /bin/rm -rf "$previous_app"
    done
  fi

  # Garbage collection only removes the obsolete file-node record while the
  # production and legacy paths are both genuinely absent.
  if [[ -e "$INSTALLED_APP" || -e "$LEGACY_INSTALLED_APP" ]]; then
    restore_previous_install
    print -u2 "기존 앱 경로를 완전히 비우지 못해 설치를 중단하고 이전 설치본을 복원했습니다."
    exit 1
  fi
  "$LSREGISTER" -gc >/dev/null 2>&1 || true

  # Refuse to install onto a path whose old Launch Services node survived gc.
  local launch_services_dump
  if ! launch_services_dump="$("$LSREGISTER" -dump)"; then
    restore_previous_install
    print -u2 "Launch Services 상태를 확인하지 못해 설치를 중단하고 이전 설치본을 복원했습니다."
    exit 1
  fi
  if print -r -- "$launch_services_dump" | PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 -B -c '
import re, sys, unicodedata
state = unicodedata.normalize("NFC", sys.stdin.read())
paths = r"^\s*path:\s+/Applications/(?:시장체온|HumanIndicator)\.app(?:\s|$)"
sys.exit(0 if re.search(paths, state, re.MULTILINE) else 1)
    '; then
    restore_previous_install
    print -u2 "비어 있는 시장체온.app 경로의 유령 등록이 남아 설치를 중단하고 이전 설치본을 복원했습니다."
    exit 1
  fi

  # The signed source remains below a .noindex path. Create the replacement
  # directly at its final path only after the obsolete node has disappeared;
  # an intermediate *.app under /Applications would create another LS node.
  INSTALL_REPLACEMENT_STARTED=1
  if ! /usr/bin/ditto "$APP_PATH" "$INSTALLED_APP"; then
    rollback_new_install
    print -u2 "새 앱을 /Applications에 설치하지 못해 이전 설치본을 복원했습니다."
    exit 1
  fi
  if ! /usr/bin/codesign --verify --deep --strict "$INSTALLED_APP"; then
    rollback_new_install
    print -u2 "설치된 앱 검증에 실패해 이전 설치본을 복원했습니다."
    exit 1
  fi

  # Unregister and remove packaging copies before the final registration.
  # On macOS 27, unregistering a temporary copy with the production identifier
  # after registering the installed app can mark that installed record
  # launch-disabled. The DMG and verified installed copy already exist here.
  for bundle in "$PACKAGE_TEMP"/**/*.app(N/); do
    "$LSREGISTER" -u "$bundle" >/dev/null 2>&1 || true
  done
  for bundle in "$PACKAGE_TEMP"/**/*.app(N/); do
    /bin/rm -rf "$bundle"
  done

  # Register exactly once. Do not restart lsd after this line: doing so and
  # force-registering again is itself enough to create a duplicate record on
  # the affected macOS beta.
  if ! "$LSREGISTER" -f "$INSTALLED_APP" >/dev/null 2>&1; then
    rollback_new_install
    print -u2 "설치 앱 등록에 실패해 이전 설치본을 복원했습니다."
    exit 1
  fi
  /usr/bin/mdimport -i "$INSTALLED_APP" >/dev/null 2>&1 || true
  /usr/bin/killall corespotlightd >/dev/null 2>&1 || true
  /usr/bin/killall suggestd >/dev/null 2>&1 || true

  /bin/rm -rf "$INSTALL_BACKUP_DIR"
  INSTALL_REPLACEMENT_STARTED=0
}

/bin/mkdir -p "$DIST_DIR" "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources" "$STAGE_DIR" "$MODULE_CACHE"

XCODE_APPS=(
  "/Applications/Xcode.app"
  "/Applications/Xcode-beta.app"
  "$HOME/Downloads/Xcode-beta.app"
)
XCODE_DEVELOPER=""
for candidate in "${XCODE_APPS[@]}"; do
  if [[ -x "$candidate/Contents/Developer/usr/bin/xcodebuild" ]]; then
    XCODE_DEVELOPER="$candidate/Contents/Developer"
    break
  fi
done

if [[ -n "$XCODE_DEVELOPER" ]]; then
  XCODE_DERIVED="$PACKAGE_TEMP/DerivedData"
  XCODE_PRODUCT_NAME="HumanIndicatorBuild"
  XCODE_BUILD_INFO="$PACKAGE_TEMP/Packaging.Build.plist"
  /bin/cp "$PROJECT_ROOT/Packaging/Info.plist" "$XCODE_BUILD_INFO"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName HumanIndicatorBuild' "$XCODE_BUILD_INFO"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleName HumanIndicatorBuild' "$XCODE_BUILD_INFO"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.personal.HumanIndicator.build' "$XCODE_BUILD_INFO"
  DEVELOPER_DIR="$XCODE_DEVELOPER" \
    CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" SWIFT_MODULE_CACHE_PATH="$MODULE_CACHE" \
    /usr/bin/xcodebuild -quiet \
    -project "$PROJECT_ROOT/HumanIndicator.xcodeproj" -scheme HumanIndicator -configuration Release \
    -destination "platform=macOS,arch=arm64" -derivedDataPath "$XCODE_DERIVED" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO \
    CODE_SIGNING_ALLOWED=NO REGISTER_WITH_LAUNCH_SERVICES=NO \
    EXCLUDED_SOURCE_FILE_NAMES=InfoPlist.strings \
    PRODUCT_NAME="$XCODE_PRODUCT_NAME" EXECUTABLE_NAME=HumanIndicatorBuild \
    PRODUCT_BUNDLE_IDENTIFIER=com.personal.HumanIndicator.build \
    INFOPLIST_FILE="$XCODE_BUILD_INFO" build
  /usr/bin/ditto "$XCODE_DERIVED/Build/Products/Release/$XCODE_PRODUCT_NAME.app" "$APP_PATH"
  /bin/mv "$APP_PATH/Contents/MacOS/HumanIndicatorBuild" "$APP_PATH/Contents/MacOS/HumanIndicator"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable HumanIndicator' "$APP_PATH/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $MARKET_NAME" "$APP_PATH/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleName $MARKET_NAME" "$APP_PATH/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.personal.HumanIndicator' "$APP_PATH/Contents/Info.plist"
else
  SOURCE_FILES=("$PROJECT_ROOT"/HumanIndicator/**/*.swift(N))
  if (( ${#SOURCE_FILES} == 0 )); then
    print -u2 "Swift 소스를 찾지 못했습니다."
    exit 1
  fi
  CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" SWIFT_MODULE_CACHE_PATH="$MODULE_CACHE" \
    /usr/bin/swiftc -O -whole-module-optimization -parse-as-library \
    -target arm64-apple-macosx14.0 "${SOURCE_FILES[@]}" -framework Security -lsqlite3 \
    -o "$APP_PATH/Contents/MacOS/HumanIndicator"
  /bin/cp "$PROJECT_ROOT/Packaging/Info.plist" "$APP_PATH/Contents/Info.plist"
  ICONSET="$PACKAGE_TEMP/AppIcon.iconset"
  /bin/mkdir -p "$ICONSET" "$APP_PATH/Contents/Resources"
  /bin/cp "$PROJECT_ROOT"/HumanIndicator/Resources/Assets.xcassets/AppIcon.appiconset/*.png "$ICONSET/"
  /usr/bin/iconutil -c icns "$ICONSET" -o "$APP_PATH/Contents/Resources/AppIcon.icns"
fi

/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $MARKET_NAME" "$APP_PATH/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $MARKET_NAME" "$APP_PATH/Contents/Info.plist"
/bin/mkdir -p "$APP_PATH/Contents/Resources/ko.lproj"
/bin/cp "$PROJECT_ROOT/HumanIndicator/Resources/ko.lproj/InfoPlist.strings" \
  "$APP_PATH/Contents/Resources/ko.lproj/InfoPlist.strings"

AUTOMATION_ROOT="$APP_PATH/Contents/Resources/KOSPIFGI"
/bin/mkdir -p "$AUTOMATION_ROOT" "$AUTOMATION_ROOT/Data"
for directory in collectors services scripts config automation; do
  /usr/bin/ditto "$PROJECT_ROOT/$directory" "$AUTOMATION_ROOT/$directory"
done
# Matches holidays_path() in run_kospi_fgi.py, which falls back to <root>/Data
# because the runtime --data-dir points at Application Support, not the bundle.
/bin/cp "$PROJECT_ROOT/Data/krx_holidays.csv" "$AUTOMATION_ROOT/Data/krx_holidays.csv"
/bin/chmod +x "$AUTOMATION_ROOT/scripts/run_kospi_fgi.py" "$AUTOMATION_ROOT/scripts/prepare_krx_playwright_profile.py" "$AUTOMATION_ROOT/automation/run_packaged_worker.py"
PYTHONPATH="$AUTOMATION_ROOT" PYTHONDONTWRITEBYTECODE=1 \
  /usr/bin/python3 -B "$AUTOMATION_ROOT/scripts/run_kospi_fgi.py" --self-check >/dev/null

BUNDLE_INFO="$APP_PATH/Contents/Info.plist"
BUNDLE_DISPLAY_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$BUNDLE_INFO")"
BUNDLE_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$BUNDLE_INFO")"
if [[ "$BUNDLE_DISPLAY_NAME" != "$MARKET_NAME" || "$BUNDLE_NAME" != "$MARKET_NAME" ]]; then
	print -u2 "앱 표시 이름 또는 내부 번들 이름이 올바르지 않습니다."
  exit 1
fi
ACTUAL_APP_NAME="$(/usr/bin/basename "$APP_PATH" .app)"
if [[ "$ACTUAL_APP_NAME" != "HumanIndicator" ]]; then
  print -u2 "실제 앱 파일명과 내부 이름이 일치하지 않습니다."
  exit 1
fi
LOCALIZED_INFO="$APP_PATH/Contents/Resources/ko.lproj/InfoPlist.strings"
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$LOCALIZED_INFO")" != "$MARKET_NAME" ]]; then
  print -u2 "Spotlight용 한국어 앱 이름이 올바르지 않습니다."
  exit 1
fi
if [[ ! -s "$APP_PATH/Contents/Resources/AppIcon.icns" ]]; then
  print -u2 "AppIcon.icns가 앱 번들에 포함되지 않았습니다."
  exit 1
fi

/usr/bin/xattr -cr "$APP_PATH"
/usr/bin/codesign --force --deep --options runtime --timestamp=none --sign "$SIGNING_IDENTITY" \
  "$APP_PATH"
/usr/bin/codesign --verify --deep --strict "$APP_PATH"

TEAM_IDENTIFIER="$(/usr/bin/codesign -dvv "$APP_PATH" 2>&1 | /usr/bin/awk -F= '/^TeamIdentifier=/ { print $2; exit }')"
DESIGNATED_REQUIREMENT="$(/usr/bin/codesign -d -r- "$APP_PATH" 2>&1)"
if [[ -z "$TEAM_IDENTIFIER" || "$TEAM_IDENTIFIER" == "not set" || "$DESIGNATED_REQUIREMENT" == *"cdhash"* ]]; then
  print -u2 "앱이 고정된 개발자 신원으로 서명되지 않았습니다."
  exit 1
fi

# Keep compilation products ASCII-only, then give only the signed distribution
# copy its user-facing Korean name.
/usr/bin/ditto "$APP_PATH" "$STAGE_DIR/$INSTALL_APP_NAME"
/bin/ln -s /Applications "$STAGE_DIR/$APPLICATIONS_LINK_NAME"
/bin/mkdir -p "$STAGE_DIR/.background"
CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" SWIFT_MODULE_CACHE_PATH="$MODULE_CACHE" \
  /usr/bin/swift "$PROJECT_ROOT/Packaging/GenerateDMGBackground.swift" \
    "$STAGE_DIR/.background/installer-background.png"
/bin/cp "$APP_PATH/Contents/Resources/AppIcon.icns" "$STAGE_DIR/.VolumeIcon.icns"
/usr/bin/touch "$STAGE_DIR/.metadata_never_index"

# Create a writable image first so Finder can save the designed window layout
# into .DS_Store. The build itself still lives below a .noindex directory, and
# the mounted installer disables metadata indexing.
/usr/bin/hdiutil create -volname "$VOLUME_NAME" -srcfolder "$STAGE_DIR" \
  -fs HFS+ -ov -format UDRW "$RW_DMG" >/dev/null
ATTACH_OUTPUT="$(/usr/bin/hdiutil attach -readwrite -noverify -noautoopen \
  -mountpoint "$MOUNT_DIR" "$RW_DMG")"
ATTACHED_DEVICE="$(print -r -- "$ATTACH_OUTPUT" | /usr/bin/awk -v mount="$MOUNT_DIR" '$NF == mount { print $1; exit }')"
if [[ -z "$ATTACHED_DEVICE" ]]; then
	print -u2 "설치 디스크를 편집 가능한 상태로 열지 못했습니다."
	exit 1
fi

/usr/bin/SetFile -a C "$MOUNT_DIR"
# The window layout is cosmetic: it positions the icons and sets the background.
# It needs permission to drive Finder, which the operator grants once in System
# Settings > Privacy & Security > Automation. A missing grant used to abort the
# whole build even though the installer itself -- the app and the Applications
# link -- is already complete, so failing here only drops the styling.
LAYOUT_LOG="$PACKAGE_TEMP/layout.log"
if /usr/bin/osascript "$PROJECT_ROOT/Packaging/LayoutDMG.applescript" \
  "$MOUNT_DIR" "$INSTALL_APP_NAME" "$APPLICATIONS_LINK_NAME" >"$LAYOUT_LOG" 2>&1; then
  LAYOUT_APPLIED=1
else
  LAYOUT_APPLIED=0
  print -u2 "경고: 설치 창 레이아웃을 적용하지 못했습니다. DMG 기능에는 영향이 없습니다."
  print -u2 "      $(/usr/bin/tail -n 1 "$LAYOUT_LOG")"
  print -u2 "      시스템 설정 > 개인정보 보호 및 보안 > 자동화에서 Finder 제어를 허용한 뒤 다시 빌드하면 적용됩니다."
fi
/bin/sync
# Finder briefly touching the mounted staging volume gets its copy of the app
# registered with Launch Services. Unregister it before detaching so the
# vanished mount doesn't linger as a phantom Spotlight search result.
"$LSREGISTER" -u "$MOUNT_DIR/$INSTALL_APP_NAME" >/dev/null 2>&1 || true
# Finder can still hold the volume for a moment after laying the window out,
# which fails the unmount with "resource busy" and discards a finished build.
# Give it a few tries before resorting to a forced detach.
for attempt in 1 2 3 4 5; do
  if /usr/bin/hdiutil detach "$ATTACHED_DEVICE" >/dev/null 2>&1; then
    break
  fi
  if (( attempt == 5 )); then
    /usr/bin/hdiutil detach "$ATTACHED_DEVICE" -force >/dev/null
  else
    /bin/sleep 2
  fi
done
ATTACHED_DEVICE=""
# Finder can enqueue a registration after the pre-detach unregister. Remove
# that stale mounted-path record again now that the volume is actually gone.
"$LSREGISTER" -u "$MOUNT_DIR/$INSTALL_APP_NAME" >/dev/null 2>&1 || true
/usr/bin/hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 \
  -o "$TEMP_DMG" >/dev/null
/usr/bin/ditto "$TEMP_DMG" "$DMG_PATH"

if (( LAYOUT_APPLIED == 0 )); then
  print -u2 "참고: 이 DMG에는 설치 창 배경과 아이콘 배치가 적용되지 않았습니다."
fi
if (( INSTALL_AFTER_BUILD == 1 )); then
  install_distribution_copy
fi
print "$DMG_PATH"
