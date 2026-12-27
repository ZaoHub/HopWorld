#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work="${HOPWORLD_PLUGIN_TEST_BUILD:-${TMPDIR:-/tmp}/hopworld-plugin-tests}"
location_project="${HOPWORLD_LOCATION_PROJECT:-../HopWorld-Location}"
if [[ -n "${HOPWORLD_LOCATION_PROJECT:-}" && ! -f "$location_project/Package.swift" ]]; then
    echo "未找到 HopWorld-Location 项目，请设置 HOPWORLD_LOCATION_PROJECT 指向它的目录。" >&2
    exit 2
fi
mkdir -p "$work"
fixture_project="Scripts/Tests/PluginFixture"
swift build --disable-sandbox --package-path "$fixture_project" --scratch-path "$work/fixture" --product HopWorldPluginFixture
bin="$(swift build --disable-sandbox --package-path "$fixture_project" --scratch-path "$work/fixture" --show-bin-path)"
codesign --force --sign - "$bin/HopWorldPluginFixture"
export HOPWORLD_PLUGIN_FIXTURE="$bin/HopWorldPluginFixture"
if [[ -f "$location_project/Package.swift" ]]; then
    export HOPWORLD_PLUGIN_SDK_PATH="$PWD/Plugins"
    unset HOPWORLD_PLUGIN_SDK_URL HOPWORLD_PLUGIN_SDK_VERSION
    swift build --disable-sandbox --package-path "$location_project" --scratch-path "$work/location" --product HopWorldLocationService
    location_bin="$(swift build --disable-sandbox --package-path "$location_project" --scratch-path "$work/location" --show-bin-path)"
    codesign --force --sign - "$location_bin/HopWorldLocationService"
    export HOPWORLD_LOCATION_FIXTURE="$location_bin/HopWorldLocationService"
fi
exchange_dir="$(mktemp -d "$work/exchange.XXXXXX")"
export HOPWORLD_EXCHANGE_FIXTURE="$exchange_dir/assets"
HOPWORLD_EXCHANGE_TEST_KEY="$(bash PluginPackages/HopWorld-Exchange/package.sh "$HOPWORLD_EXCHANGE_FIXTURE" "$work/exchange-build")"
export HOPWORLD_EXCHANGE_TEST_KEY
xcodebuild -project HopWorld.xcodeproj -scheme HopWorld -configuration Debug -destination 'platform=macOS' \
    -derivedDataPath "$work/host" "$@" build-for-testing
xcrun xctest -XCTest HopWorldTests.PluginLifecycleTests,HopWorldTests.ExchangeClientTests,HopWorldTests.LocationRouteTests,HopWorldTests.MacLocationTests \
    "$work/host/Build/Products/Debug/HopWorldTests.xctest"
