#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
output="${1:?Specify a new release assets directory}"
scratch="${2:-$(mktemp -d)}"
mkdir "$output"
for arch in arm64 x86_64; do
    build=(swift build -c release -Xswiftc -gnone -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$here/ServiceInfo.plist" --arch "$arch" --disable-sandbox --package-path "$here" --scratch-path "$scratch/$arch")
    "${build[@]}" >&2
    bin="$("${build[@]}" --show-bin-path)"
    name="service-$arch"
    cp "$bin/ExchangeService" "$output/$name"
    test "$(xcrun lipo -archs "$output/$name")" = "$arch"
    codesign --force --sign "${EXCHANGE_CODESIGN_IDENTITY:--}" --identifier org.hopworld.exchange \
        --options runtime --entitlements "$here/Service.entitlements" "$output/$name" >&2
    codesign --verify --strict "$output/$name" >&2
done
cp "$here/../../LICENSE" "$output/licenses.txt"
swift -module-cache-path "$scratch/ModuleCache" "$here/sign.swift" "$output"
