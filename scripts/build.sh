#!/usr/bin/env bash
# MacStage 构建脚本：编译 -> 原地签名 -> 重启。
# 铁律：只覆盖 Contents/MacOS/MacStage，绝不删除/重建 .app 包（会丢失 TCC 授权，见 docs/decisions/0001）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -f "$ROOT/.env.local" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT/.env.local"
  set +a
fi
APP="/Applications/MacStage.app"
BIN="$APP/Contents/MacOS/MacStage"
DEFAULT_SDK="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
if [[ ! -d "$DEFAULT_SDK" ]]; then
  DEFAULT_SDK="$(xcrun --show-sdk-path 2>/dev/null || echo "$DEFAULT_SDK")"
fi
SDK="${MACSTAGE_SDK:-$DEFAULT_SDK}"
SIGN_ID="${MACSTAGE_SIGN_ID:--}"
BUNDLE_ID="local.macstage.desktop"

RELEASE=0
LAUNCH=1
BOOTSTRAP=0
for arg in "$@"; do
  case "$arg" in
    --release) RELEASE=1 ;;
    --no-launch) LAUNCH=0 ;;
    --bootstrap) BOOTSTRAP=1 ;;
    *) echo "unknown arg: $arg" >&2; exit 2 ;;
  esac
done

if [[ $BOOTSTRAP -eq 1 ]]; then
  if [[ -d "$APP/Contents/MacOS" ]]; then
    echo "▸ $APP 已存在，跳过建包以保留 TCC 授权"
  else
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    if [[ -f "$ROOT/macos-app/Resources/Info.plist" ]]; then
      cp -f "$ROOT/macos-app/Resources/Info.plist" "$APP/Contents/Info.plist"
    fi
    if [[ -f "$ROOT/macos-app/Resources/AppIcon.icns" ]]; then
      cp -f "$ROOT/macos-app/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
    fi
    echo "▸ 已初始化 $APP 包结构"
  fi
elif [[ ! -d "$APP/Contents/MacOS" ]]; then
  echo "缺少 $APP 包结构。首次在新机建包请使用 ./scripts/build.sh --bootstrap；已有安装请勿删除，先从备份恢复（会触发重新授权）。" >&2
  exit 1
fi

FLAGS=(-O -sdk "$SDK" -target arm64-apple-macosx14.0)
if [[ $RELEASE -eq 0 ]]; then
  FLAGS+=(-D MACSTAGE_DEBUG_HARNESS)
  echo "▸ 开发构建（含 /tmp 调试接口）"
else
  echo "▸ 发布构建"
fi

SWIFT_FILES=()
while IFS= read -r -d '' f; do
  SWIFT_FILES+=("$f")
done < <(find "$ROOT/macos-app/Sources" -name '*.swift' -print0 | sort -z)

swiftc "${FLAGS[@]}" "${SWIFT_FILES[@]}" -o "$BIN.tmp"
mv -f "$BIN.tmp" "$BIN"

# 背景视频资源：只往包内加/覆盖文件，不删除/重建 .app（由 scripts/render_background.swift 生成）。
mkdir -p "$APP/Contents/Resources"
shopt -s nullglob
BG_VIDEOS=("$ROOT"/macos-app/Resources/*.mp4)
shopt -u nullglob
if [[ ${#BG_VIDEOS[@]} -gt 0 ]]; then
  cp -f "${BG_VIDEOS[@]}" "$APP/Contents/Resources/"
  echo "▸ 已复制 ${#BG_VIDEOS[@]} 个背景视频到 Contents/Resources"
fi
codesign --force --deep --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP"
echo "▸ 已编译并原地签名 $APP"

if [[ $LAUNCH -eq 1 ]]; then
  pkill -x MacStage 2>/dev/null || true
  for _ in {1..20}; do
    pgrep -x MacStage >/dev/null || break
    sleep 0.1
  done
  open -a "$APP"
  echo "▸ 已重启 MacStage"
fi
