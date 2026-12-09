#!/bin/bash
# Sign a copy of the desktop app. Only publish the copy after Gatekeeper accepts it.
set +x
set -euo pipefail
umask 077
export LC_ALL=C

die() { echo "$1" >&2; exit 1; }
[[ $# == 2 ]] || die "用法：sign-macos-release.sh <开发版.app> <正式版.app>"
for name in CSC_LINK CSC_KEY_PASSWORD APPLE_ID APPLE_PASSWORD APPLE_TEAM_ID; do
    [[ -n "${!name:-}" ]] || die "正式签名缺少环境变量 $name。"
done
team=5362N878N7
[[ "$APPLE_TEAM_ID" == "$team" ]] || die "APPLE_TEAM_ID 与 Minifold 团队不符。"
source_app=$1
output=$2
[[ -d "$source_app" && "$output" == *.app ]] || die "需要有效的源应用和以 .app 结尾的输出路径。"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$source_app/Contents/Info.plist")" == local.claudesandbox.debian ]] ||
    die "应用标识与 Gank Debian 工作台不一致。"
[[ ! -e "$output" && ! -L "$output" ]] || die "正式应用输出路径已存在。"
python3 - "$source_app" "$output" <<'PY'
from pathlib import Path
import sys
if Path(sys.argv[1]).resolve() in Path(sys.argv[2]).resolve().parents:
    sys.exit("输出路径必须位于源应用之外。")
PY
entitlements="$(cd "$(dirname "$0")/../Host" && pwd)/VMRunner.entitlements"
mkdir -p "$(dirname "$output")"
parent="$(cd "$(dirname "$output")" && pwd)"
output="$parent/$(basename "$output")"
work="$(mktemp -d "$parent/.gank-sign.XXXXXXXX")"
app="$work/$(basename "$output")"
keychain="$work/temporary.keychain-db"
saved_list="$work/original-keychains"
keychain_touched=false

search_list() {
    # security quotes each path; preserve spaces and the exact original ordering.
    python3 - "$saved_list" "$@" <<'PY'
import pathlib, shlex, subprocess, sys
original = shlex.split(pathlib.Path(sys.argv[1]).read_text())
subprocess.run(["security", "list-keychains", "-d", "user", "-s", *sys.argv[2:], *original], check=True)
PY
}
cleanup() {
    local status=$?
    trap - EXIT
    set +e
    if "$keychain_touched"; then
        if [[ -e "$keychain" ]]; then security delete-keychain "$keychain" >/dev/null || status=1; fi
        search_list || status=1
    fi
    rm -rf -- "$work" || status=1
    exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

python3 - "$work/signing.p12" <<'PY'
import base64, os, pathlib, sys
value = os.environ["CSC_LINK"].strip()
if value.startswith("data:"):
    prefix, separator, value = value.partition(",")
    if separator != "," or prefix.lower() not in {
        "data:application/x-pkcs12;base64", "data:application/pkcs12;base64",
        "data:application/octet-stream;base64",
    }:
        sys.exit("CSC_LINK 的 PKCS#12 数据格式无效。")
try:
    data = base64.b64decode("".join(value.split()), validate=True)
except ValueError:
    sys.exit("CSC_LINK 必须包含 Base64 编码的 PKCS#12 证书。")
if not data or data[0] != 0x30:
    sys.exit("CSC_LINK 未提供有效的 PKCS#12 数据。")
pathlib.Path(sys.argv[1]).write_bytes(data)
PY
unset CSC_LINK
security list-keychains -d user > "$saved_list"
keychain_touched=true
keypass="$(openssl rand -hex 32)"
security create-keychain -p "$keypass" "$keychain"
security set-keychain-settings -lut 7200 "$keychain"
security unlock-keychain -p "$keypass" "$keychain"
search_list "$keychain"
security import "$work/signing.p12" -k "$keychain" -f pkcs12 -P "$CSC_KEY_PASSWORD" -T /usr/bin/codesign >/dev/null
rm "$work/signing.p12"
unset CSC_KEY_PASSWORD
security set-key-partition-list -S apple-tool:,apple: -s -k "$keypass" "$keychain" >/dev/null
unset keypass

identity="$(security find-identity -v -p codesigning "$keychain" | python3 -c '
import re, sys
pattern = r"^\s*\d+\) ([0-9A-Fa-f]{40}) \"Developer ID Application: .+ \(" + sys.argv[1] + r"\)\"\s*$"
matches = re.findall(pattern, sys.stdin.read(), re.MULTILINE)
if len(matches) != 1:
    sys.exit("导入的证书中必须有且仅有一个受信任、有效的 Minifold Developer ID Application 签名身份。")
print(matches[0])' "$team")"

ditto "$source_app" "$app"
runner="$app/Contents/Helpers/vm-runner"
policy="$app/Contents/Helpers/exit-policy"
sign=(codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp)
"${sign[@]}" "$policy"
"${sign[@]}" --entitlements "$entitlements" "$runner"
"${sign[@]}" "$app"
# Apple's Developer ID CA and Application leaf extensions plus the certificate OU.
requirement="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
for target in "$policy" "$runner" "$app"; do
    codesign --verify --strict "-R=$requirement" "$target"
    codesign --display --verbose=4 "$target" 2>"$work/signature.txt"
    grep -Fxq "TeamIdentifier=$team" "$work/signature.txt" || die "签名团队核验失败。"
    grep -Eq '^CodeDirectory .*flags=.*\([^)]*runtime[^)]*\)' "$work/signature.txt" || die "缺少强化运行时签名。"
    grep -q '^Timestamp=' "$work/signature.txt" || die "签名缺少可信时间戳。"
done
codesign --verify --deep --strict "$app"
codesign -d --entitlements - --xml "$runner" >"$work/vm.plist" 2>/dev/null
python3 - "$entitlements" "$work/vm.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as source, open(sys.argv[2], "rb") as signed:
    actual = plistlib.load(signed)
    if actual != plistlib.load(source) or actual.get("com.apple.security.virtualization") is not True:
        sys.exit("vm-runner 的虚拟化签名权限与源配置不一致。")
PY

ditto -c -k --keepParent --sequesterRsrc "$app" "$work/submit.zip"
profile=gank-release
xcrun notarytool store-credentials "$profile" --keychain "$keychain" --apple-id "$APPLE_ID" \
    --password "$APPLE_PASSWORD" --team-id "$team" --no-validate >/dev/null
unset APPLE_ID APPLE_PASSWORD
xcrun notarytool submit "$work/submit.zip" --keychain "$keychain" --keychain-profile "$profile" \
    --wait --timeout 45m --output-format json > "$work/notarization.json"
python3 - "$work/notarization.json" <<'PY'
import json, sys, uuid
with open(sys.argv[1]) as f:
    record = json.load(f)
submission = uuid.UUID(record["id"])
if record.get("status") != "Accepted":
    sys.exit(f"Apple 公证未通过，提交 ID 为 {submission}。")
print(f"Apple 公证已接受，提交 ID 为 {submission}。")
PY
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict "$app"
spctl --assess --type execute --verbose=2 "$app"
mv "$app" "$output"
echo "已生成正式应用：$output"
