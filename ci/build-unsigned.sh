#!/bin/bash
# CI build of an unsigned AndroPkg IPA (re-sign it with Feather / any signer).
#   ci/build-unsigned.sh launcher            -> out/AndroPkg-unsigned.ipa (launcher + test apps)
#   ci/build-unsigned.sh apk <file.apk> <id> -> out/<name>-unsigned.ipa (one app, convert-ipa style)
set -euxo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); cd "$root"
mode=${1:-launcher}
BID_PREFIX=${BID_PREFIX:-dev.andropkg.augusto}
[ -f Config/Local.xcconfig ] || printf 'DEVELOPMENT_TEAM =\nANDROPKG_BUNDLE_PREFIX = %s\n' "$BID_PREFIX" > Config/Local.xcconfig

conv="$root/converter/.build/release/andropkg"
[ -x "$conv" ] || (cd converter && swift build -c release)

native() { # <apk|dir> <out>
  local apks; if [ -d "$1" ]; then apks=$(ls "$1"/*.apk); else apks=$1; fi
  # shellcheck disable=SC2086
  "$conv" prepare-native $apks -o "$2" --platform ios --adhoc || echo "WARN: prepare-native failed for $1"
}

# Xcode 26 always passes --app-icon AppIcon and fails if the catalog is missing
# or empty. The host ART icon renderer is arm64-only, so on Intel (and whenever
# rendering did not produce icon.png) we drop in a solid-color 1024x1024 PNG.
ensure_appicon() {
  local set="$root/build/ios-stage/Assets.xcassets/AppIcon.appiconset"
  if [ ! -s "$set/icon.png" ]; then
    mkdir -p "$set"
    python3 "$root/ci/make-appicon.py" "$set/icon.png"
    printf '%s\n' '{ "images": [ { "idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "icon.png" } ], "info": { "author": "andropkg", "version": 1 } }' > "$set/Contents.json"
    printf '%s\n' '{ "info": { "author": "andropkg", "version": 1 } }' > "$root/build/ios-stage/Assets.xcassets/Contents.json"
  fi
  export ICON_SETTINGS="ASSETCATALOG_COMPILER_APPICON_NAME=AppIcon"
}

build_app() { # <name> <display> <bundle id> <plist>
  ensure_appicon
  (cd host-app && xcodegen generate --quiet)
  # Do not override PRODUCT_NAME / PRODUCT_MODULE_NAME on the xcodebuild
  # command line: those flags apply to every target (including AndroPkgCore)
  # and make two targets emit the same AndroPkgRunner.swiftmodule.
  # Keep the default product (AndroPkgRunner) and rename the .app in the IPA.
  xcodebuild -project host-app/AndroPkgRunner.xcodeproj -scheme AndroPkgRunner -configuration Release \
    -destination generic/platform=iOS -derivedDataPath build/ci-dd \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= \
    INFOPLIST_KEY_CFBundleDisplayName="$2" PRODUCT_BUNDLE_IDENTIFIER="$3" \
    INFOPLIST_FILE="$4" ${ICON_SETTINGS:-} build | tail -n 200
  local built="build/ci-dd/Build/Products/Release-iphoneos/AndroPkgRunner.app"
  [ -d "$built" ]
  rm -rf build/ci-pay && mkdir -p build/ci-pay/Payload out
  cp -R "$built" "build/ci-pay/Payload/$1.app"
  (cd build/ci-pay && zip -qry "$root/out/$1-unsigned.ipa" Payload)
  ls -la out
}

# Plain test dex files (tests/<name>/*.java), as scripts/runner-ios.sh builds them; stage-android-root
# copies build/tests/*/classes.dex and fails when there are none.
for t in tests/*/; do
  ls "$t"*.java >/dev/null 2>&1 || continue
  n=$(basename "$t"); o="build/tests/$n"; mkdir -p "$o"
  "$JAVA_HOME/bin/javac" --release 8 -nowarn -cp "$ANDROID_PLATFORM_JAR" -d "$o" "$t"*.java || continue
  JAVA_HOME=$JAVA_HOME "$ANDROID_BUILD_TOOLS/d8" --min-api 34 --lib "$ANDROID_PLATFORM_JAR" --output "$o" $(find "$o" -name '*.class') || true
done
ls build/tests/*/classes.dex 2>/dev/null || echo "WARN: no test dex files (launcher will skip them)"

if [ "$mode" = launcher ]; then
  # The test apps' classes, verified on the host ART (arm64 only) like scripts/convert-ipa.sh does.
  if [ -x build/runtime-macos/dalvikvm ]; then
    for a in build/apps/*.apk; do scripts/preverify.sh "$a" || echo "WARN: preverify failed for $a"; done
  fi
  scripts/stage-android-root.sh build/ios-stage
  for a in build/ios-stage/android-root/test/*.apk; do
    [ -e "$a" ] || continue; n=$(basename "$a" .apk)
    native "$a" "build/ios-stage/android-root/native/$n"
  done
  plist="$root/build/ci-Info.plist"; cp host-app/Info-extra.plist "$plist"
  build_app AndroPkg AndroPkg "$BID_PREFIX.launcher" "$plist"
else
  input=$2; bid=${3:-}
  name=$(basename "$input" .apk | tr -c 'A-Za-z0-9_.\n-' '_')
  mkdir -p build/apps-ext; cp "$input" "build/apps-ext/$name.apk"
  dst="build/apps-ext/$name.apk"
  badging=$("$AAPT2" dump badging "$dst" 2>/dev/null || true)
  pkg=$(printf '%s\n' "$badging" | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -1)
  label=$(printf '%s\n' "$badging" | sed -n "s/^application-label:'\(.*\)'$/\1/p" | head -1)
  [ -n "$label" ] || label=$name
  [ -n "$bid" ] || bid="$BID_PREFIX.${pkg:-$name}"
  icon_set="$root/build/ios-stage/Assets.xcassets/AppIcon.appiconset"
  rm -rf "$root/build/ios-stage/Assets.xcassets"; mkdir -p "$icon_set" "build/android-root/data/app/$name"
  # Preverification and the icon run on the host ART (arm64 only): skip them without it.
  if [ -x build/runtime-macos/dalvikvm ]; then
    scripts/preverify.sh "$dst" || echo "WARN: preverify failed"
    ANDROPKG_RENDER_ICON="$icon_set/icon.png" ANDROPKG_BCP=full timeout -k 5 120 scripts/run-dalvikvm-mac.sh \
      -Xhidden-api-policy:disabled -cp build/services/services.dex dev.andropkg.system.AndroPkgSystem \
      "$root/$dst" "$root/build/android-root/data/app/$name" > build/icon.log 2>&1 || true
  else
    echo "WARN: no host ART (build/runtime-macos): APK not preverified, placeholder icon"
  fi
  if [ -s "$icon_set/icon.png" ]; then
    printf '{ "images": [ { "idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "icon.png" } ], "info": { "author": "andropkg", "version": 1 } }\n' > "$icon_set/Contents.json"
    printf '{ "info": { "author": "andropkg", "version": 1 } }\n' > "$root/build/ios-stage/Assets.xcassets/Contents.json"
    export ICON_SETTINGS="ASSETCATALOG_COMPILER_APPICON_NAME=AppIcon"
  else rm -rf "$root/build/ios-stage/Assets.xcassets"; fi
  ANDROPKG_STAGE_ONLY=$name scripts/stage-android-root.sh build/ios-stage
  native "$dst" "build/ios-stage/android-root/native/$name"
  plist="$root/build/ci-Info-$name.plist"; cp host-app/Info-extra.plist "$plist"
  /usr/libexec/PlistBuddy -c "Add :AndroPkgAPK string test/$name.apk" "$plist"
  build_app "$name" "$label" "$bid" "$plist"
fi
