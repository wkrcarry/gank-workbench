#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -m)" == arm64 ]] || { echo "本地版需要 Apple Silicon Mac。" >&2; exit 1; }
dist_dir="${WORKBENCH_DIST_DIR:-$PWD/dist}"
desktop_root=""
base_app=""
app_name="本地工作台"
if [[ $# -eq 2 && "$1" == "--desktop" ]]; then
    desktop_root="$2"
    [[ -s "$desktop_root" ]] || { echo "找不到 Debian 桌面根文件系统：$desktop_root" >&2; exit 1; }
    app_name="Gank 工作台"
    if [[ -z "${WORKBENCH_DESKTOP_BOOT_ASSETS:-}" ]]; then
        base_app="$PWD/dist/本地工作台.app"
    fi
    shift 2
elif [[ $# -eq 1 && "$1" == "--test-runner" && -z "${WORKBENCH_GO:-$(command -v go || true)}" ]]; then
    base_app="$PWD/dist/本地工作台.app"
fi
if [[ -d "$base_app" ]]; then
    codesign --verify --deep --strict "$base_app"
else
    base_app=""
fi
[[ $# -eq 0 || ( $# -eq 1 && "$1" == "--test-runner" ) ]] || {
    echo "Usage: $0 [--test-runner | --desktop debian-rootfs.tgz]" >&2; exit 2;
}
mkdir -p "$dist_dir"
stage="$(mktemp -d "$dist_dir/.build.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/$app_name.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Resources"

swift_flags=(-swift-version 5 -target arm64-apple-macos14.0 -O -parse-as-library)
# Some CLT upgrades leave two definitions of SwiftBridging. Mask the stale
# identical file for this build without modifying the installed toolchain.
swift_headers="$(xcode-select -p)/usr/include/swift"
if [[ -f "$swift_headers/module.modulemap" && -f "$swift_headers/bridging.modulemap" ]] &&
   cmp -s <(sed -n '/^module /,$p' "$swift_headers/module.modulemap") <(sed -n '/^module /,$p' "$swift_headers/bridging.modulemap"); then
    touch "$stage/empty-modulemap"
    python3 - "$swift_headers/module.modulemap" "$stage" <<'PY'
import json, pathlib, sys
old, stage = sys.argv[1], pathlib.Path(sys.argv[2])
(stage / "overlay.json").write_text(json.dumps({"version": 0, "roots": [
    {"type": "file", "name": old, "external-contents": str(stage / "empty-modulemap")}]}))
PY
    swift_flags+=(-vfsoverlay "$stage/overlay.json" -Xcc -ivfsoverlay -Xcc "$stage/overlay.json")
fi
# Only developers need the Go SDK. The application ships one self-contained
# executable with the two upstream policy files and their embedded IPv4 list.
go_cmd="${WORKBENCH_GO:-$(command -v go || true)}"
if [[ -z "$go_cmd" && -n "$base_app" ]]; then
    cp "$base_app/Contents/Helpers/exit-policy" "$bundle/Contents/Helpers/"
    # Check the current offline validator and the split measurement protocol.
    printf '%s' '{"operation":"validate","scope":"any","observation":{"ip":"1.1.1.1","country":"AU","timezone":"UTC"}}' |
        "$bundle/Contents/Helpers/exit-policy" | python3 -c 'import json,sys; r=json.load(sys.stdin); sys.exit(0 if r.get("state")=="passed" and r.get("observation",{}).get("timezone") in ("Etc/UTC","UTC") else "基础应用的检测程序过旧，请使用 Go 从源码构建。")'
    printf '%s' '{"operation":"locate","proxy":"http://127.0.0.1:1","scope":"any","observation":{"ip":"1.0.1.42"}}' |
        "$bundle/Contents/Helpers/exit-policy" | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("state")=="failed" else "基础应用的检测程序过旧，请使用 Go 从源码构建。")'
else
    [[ -n "$go_cmd" ]] || { echo "从源码构建需要 Go SDK，请安装 Go 或设置 WORKBENCH_GO。" >&2; exit 1; }
    go_cache="${GOCACHE:-$PWD/.guest-build/go-cache}"
    (
        cd ExitPolicyGo
        GOWORK=off GOTOOLCHAIN=local GOPROXY=off GOSUMDB=off GOFLAGS= CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 GOCACHE="$go_cache" \
            "$go_cmd" build -trimpath -buildvcs=false -ldflags="-s -w" -o "$bundle/Contents/Helpers/exit-policy" .
    )
    codesign -f -s - "$bundle/Contents/Helpers/exit-policy"
fi
if [[ $# -eq 1 && "$1" == "--test-runner" ]]; then
    out="$PWD/.guest-build/privacy-qa"
    mkdir -p "$out"
    swiftc "${swift_flags[@]}" -D WORKBENCH_TESTING Common/*.swift Host/*.swift -o "$stage/vm-runner"
    codesign -f -s - --entitlements Host/VMRunner.entitlements "$stage/vm-runner"
    mv "$stage/vm-runner" "$out/vm-runner"
    mv "$bundle/Contents/Helpers/exit-policy" "$out/exit-policy"
    echo "$out/vm-runner"
    exit 0
fi
swiftc "${swift_flags[@]}" Common/*.swift Sources/*.swift -o "$bundle/Contents/MacOS/ClaudeSandbox"
swiftc "${swift_flags[@]}" Common/*.swift Host/*.swift -o "$bundle/Contents/Helpers/vm-runner"
codesign -f -s - --entitlements Host/VMRunner.entitlements "$bundle/Contents/Helpers/vm-runner"

cp Resources/Info.plist "$bundle/Contents/Info.plist"
legal="$bundle/Contents/Resources/ExitPolicy"
mkdir -p "$legal"
cp ExitPolicyGo/LICENSE "$legal/Super-Cage-LICENSE"
cp ExitPolicyGo/internal/exitpolicy/data/{LICENSE,source.json} "$legal/"
cp -R Resources/Terminal "$bundle/Contents/Resources/Terminal"
cp README.md "$bundle/Contents/Resources/使用说明.md"
resources="$bundle/Contents/Resources"
if [[ -n "$desktop_root" && -n "${WORKBENCH_DESKTOP_BOOT_ASSETS:-}" ]]; then
    boot_assets="$WORKBENCH_DESKTOP_BOOT_ASSETS"
elif [[ -n "$base_app" ]]; then
    boot_assets="$base_app/Contents/Resources/Linux"
else
    python3 scripts/prepare-guest.py
    boot_assets="$PWD/.guest-build/assets"
fi
if [[ -n "$desktop_root" ]]; then
    python3 scripts/prepare-guest.py --desktop "$boot_assets" "$desktop_root" "$resources/DesktopLinux"
    plutil -replace CFBundleName -string "$app_name" "$bundle/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string local.claudesandbox.debian "$bundle/Contents/Info.plist"
    plutil -replace CFBundleShortVersionString -string 0.8.1 "$bundle/Contents/Info.plist"
    plutil -replace CFBundleVersion -string 12 "$bundle/Contents/Info.plist"
else
    cp -cR "$boot_assets" "$resources/Linux"
fi
plutil -lint "$bundle/Contents/Info.plist"
codesign -f -s - "$bundle"
codesign --verify --deep --strict "$bundle"
# Keep the previous working app usable until the verified replacement is ready.
destination="$dist_dir/$app_name.app"
if [[ -e "$destination" ]]; then mv "$destination" "$stage/previous.app"; fi
if ! mv "$bundle" "$destination"; then
    if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
echo "$destination"
