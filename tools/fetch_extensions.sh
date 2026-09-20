#!/bin/sh
# Downloads the optional GDExtensions roomcode can use. They are not committed (binaries, 30-120 MB).
#   webrtc-native  (godotengine/webrtc-native 1.2.1)   -> addons/webrtc_native/
#   TwoVoIP        (goatchurchprime/two-voip-godot-4 v6.5) -> addons/twovoip/
#   GodotSteam     (godotsteam 4.22.1 GDExtension)       -> addons/godotsteam/
# Usage: tools/fetch_extensions.sh [webrtc|twovoip|godotsteam|all]
set -e
cd "$(dirname "$0")/.."
what="${1:-all}"
tmp="$(mktemp -d)"
fetch_webrtc() {
  curl -sSL -o "$tmp/webrtc.zip" "https://github.com/godotengine/webrtc-native/releases/download/1.2.1-stable/godot-extension-webrtc_native.zip"
  rm -rf addons/webrtc_native && mkdir -p addons && unzip -qo "$tmp/webrtc.zip" -d "$tmp/webrtc" && mv "$tmp/webrtc/addons/webrtc_native" addons/webrtc_native
}
fetch_twovoip() {
  curl -sSL -o "$tmp/twovoip.zip" "https://github.com/goatchurchprime/two-voip-godot-4/releases/download/v6.5/TwoVoIP.zip"
  rm -rf addons/twovoip && unzip -qo "$tmp/twovoip.zip" -d "$tmp/twovoip" && mv "$tmp/twovoip/project/addons/twovoip" addons/twovoip
}
fetch_godotsteam() {
  curl -sSL -o "$tmp/gs.zip" "https://codeberg.org/godotsteam/godotsteam/releases/download/v4.22.1-gde/godotsteam-4.22.1-gdextension-plugin-4.4.zip"
  rm -rf addons/godotsteam && unzip -qo "$tmp/gs.zip" -d "$tmp/gs" && mv "$tmp/gs/addons/godotsteam" addons/godotsteam
}
case "$what" in
  webrtc) fetch_webrtc ;;
  twovoip) fetch_twovoip ;;
  godotsteam) fetch_godotsteam ;;
  all) fetch_webrtc; fetch_twovoip; fetch_godotsteam ;;
  *) echo "unknown: $what"; exit 1 ;;
esac
rm -rf "$tmp"
echo "done: $what"
