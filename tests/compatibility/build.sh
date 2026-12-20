#!/usr/bin/env bash
# 构建独立的测试程序，避免覆盖正常的 debug/release bundle。
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$PWD/build/compat
mkdir -p "$work/app"
rsync -a --delete --exclude build --exclude .dart_tool --exclude ephemeral \
  --exclude .idea --exclude .git voice_capsule/ "$work/app/"
ln -sfn "$PWD/third_party" "$work/third_party"
ln -sfn "$PWD/libs" "$work/libs"
ln -sfn "$PWD/tests" "$work/tests"
cp version.yaml "$work/"
(
  cd "$work/app"
  flutter pub get --offline || flutter pub get
  flutter build linux --debug --no-pub --target tool/compat_driver.dart
)
if [[ ${COMPAT_SKIP_ADDON:-0} != 1 ]] && pkg-config --exists Fcitx5Core; then
  cmake -S addons/fcitx5 -B "$work/addon"
  cmake --build "$work/addon" -j2
fi
