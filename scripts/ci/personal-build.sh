#!/usr/bin/env bash
# Release build for the personal workflow. Keep build products in DerivedData
# and stage the IPA separately so signing never modifies the build cache.
set -euo pipefail

version=$1
work="$HOME/Library/Developer/Xcode/DerivedData/PersonalSideStore"
tools="$RUNNER_TEMP/sidestore-tools"
mkdir -p "$tools"
arch=$(uname -m)
case "$arch" in
    arm64) digest=99b8c3052c188184e259b9c512f8ceb7c40ca89e44c99bb96b38c4bd635ff4df ;;
    x86_64) digest=d15baf446b7908b202210f3d852e8ba794c6fba4d7f83fe55f9db89b2a2ff9f6 ;;
    *) echo "Unsupported runner architecture: $arch" >&2; exit 1 ;;
esac
curl --fail --silent --show-error --location --retry 3 \
    "https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/ldid_macosx_$arch" \
    -o "$tools/ldid"
echo "$digest  $tools/ldid" | shasum -a 256 -c -
chmod +x "$tools/ldid"
export PATH="$tools:$PATH"

python3 scripts/ci/restore-source-times.py "$work"
cas="$work/CompilationCache.noindex"
mkdir -p "$cas"
echo "Compiler cache before build: $(du -sh "$cas" | cut -f1)"
products="$work/Build/Products/Release-iphoneos"
# Recreate only the app bundles to avoid shipping resources removed since the cache was saved.
rm -rf "$products/SideStore.app" "$products/SideBackup.app" "$products/AltWidgetExtension.appex"
log="$RUNNER_TEMP/personal-build.log"
for attempt in 1 2 3; do
    if xcodebuild build -project AltStore.xcodeproj -scheme SideStore -sdk iphoneos \
        -configuration Release -destination 'generic/platform=iOS' -derivedDataPath "$work" \
        -scmProvider system -skipPackageUpdates -showBuildTimingSummary \
        CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO AD_HOC_CODE_SIGNING_ALLOWED=YES \
        DEVELOPMENT_TEAM=XYZ0123456 ORG_IDENTIFIER=com.SideStore MARKETING_VERSION="$version" \
        COMPILER_INDEX_STORE_ENABLE=NO SWIFT_COMPILATION_MODE=incremental \
        SWIFT_ENABLE_EXPLICIT_MODULES=YES CLANG_ENABLE_EXPLICIT_MODULES=YES \
        COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH="$cas" \
        COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES \
        > "$log" 2>&1; then
        break
    fi
    if [[ "$attempt" == 3 ]] || ! grep -q 'Could not resolve package dependencies' "$log"; then
        grep -E 'error:|fatal error:' "$log" | tail -40 || true
        tail -60 "$log"
        exit 1
    fi
    echo "Retrying package resolution ($attempt)"
done
echo "Compiler cache after build: $(du -sh "$cas" | cut -f1)"
du -sh "$work"/{Build,SourcePackages,ModuleCache.noindex} 2>/dev/null || true
staging=SideStore.xcarchive/Products/Applications
mkdir -p "$staging"
ditto "$products/SideStore.app" "$staging/SideStore.app"
app="$staging/SideStore.app"
test -s "$app/SideBackup.ipa"
symbols="$products/SideStore.app.dSYM"
xcrun dwarfdump --uuid "$symbols"
test "$(xcrun dwarfdump --uuid "$symbols" | awk '{print $2}')" = "$(xcrun dwarfdump --uuid "$app/SideStore" | awk '{print $2}')"
# A regular Release build retains local symbols that archive normally strips.
xcrun strip -S -x "$app/SideStore" "$app/PlugIns/AltWidgetExtension.appex/AltWidgetExtension"
make fakesign ipa > "$RUNNER_TEMP/packaging.log" 2>&1 || { tail -60 "$RUNNER_TEMP/packaging.log"; exit 1; }
