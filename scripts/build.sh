#!/usr/bin/env bash
# MacStage 构建脚本：自动探测架构与稳定 SDK -> 编译 -> 原地签名 -> 重启。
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
ARCH="$(uname -m)"
TARGET="${MACSTAGE_TARGET:-${ARCH}-apple-macosx14.0}"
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

# Portable macOS SDK selection (matching scripts/test.sh, BUG-072):
# Prefer MACSTAGE_SDK / SDKROOT when explicitly set; automatically avoid beta MacOSX27.*
# SDKs lacking CLT SwiftUIMacros when a stable 26.x / 15.x / 14.x SDK is available.
collect_candidate_sdks() {
  local seen=""
  add_sdk() {
    local p="$1"
    [[ -n "$p" && -d "$p" ]] || return 0
    local rp
    rp="$(cd "$p" && pwd -P)"
    case ":$seen:" in
      *":$rp:"*) return 0 ;;
    esac
    seen="${seen}:${rp}"
    echo "$rp"
  }

  if [[ -n "${MACSTAGE_SDK:-}" ]]; then
    add_sdk "$MACSTAGE_SDK"
    return 0
  fi
  if [[ -n "${SDKROOT:-}" ]]; then
    add_sdk "$SDKROOT"
  fi

  local default_sdk=""
  default_sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || xcrun --show-sdk-path 2>/dev/null || true)"
  local default_real=""
  if [[ -n "$default_sdk" && -d "$default_sdk" ]]; then
    default_real="$(cd "$default_sdk" && pwd -P)"
  fi

  if [[ "$default_real" == *"MacOSX27."* ]]; then
    add_sdk "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    for cand in /Library/Developer/CommandLineTools/SDKs/MacOSX26.*.sdk \
                /Library/Developer/CommandLineTools/SDKs/MacOSX15.*.sdk \
                /Library/Developer/CommandLineTools/SDKs/MacOSX14.*.sdk; do
      [[ -d "$cand" ]] && add_sdk "$cand"
    done
    add_sdk "$default_real"
  else
    add_sdk "$default_real"
    add_sdk "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    for cand in /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk; do
      [[ -d "$cand" && ! -L "$cand" ]] && add_sdk "$cand"
    done
  fi
}

CANDIDATE_SDKS=()
while IFS= read -r line; do
  [[ -n "$line" ]] && CANDIDATE_SDKS+=("$line")
done < <(collect_candidate_sdks)

if [[ ${#CANDIDATE_SDKS[@]} -eq 0 ]]; then
  echo "ERROR: No valid macOS SDK found." >&2
  exit 1
fi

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

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
BASE_FLAGS=(-j "$JOBS" -O -target "$TARGET" -lsqlite3)
if [[ $RELEASE -eq 0 ]]; then
  BASE_FLAGS+=(-D MACSTAGE_DEBUG_HARNESS)
  echo "▸ 开发构建（含 /tmp 调试接口 · target=${TARGET}）"
else
  echo "▸ 发布构建（target=${TARGET}）"
fi

SWIFT_FILES=()
while IFS= read -r -d '' f; do
  SWIFT_FILES+=("$f")
done < <(find "$ROOT/macos-app/Sources" -name '*.swift' -print0 | sort -z)

BUILD_OK=0
LAST_ERR=""
SELECTED_SDK=""
for sdk in "${CANDIDATE_SDKS[@]}"; do
  if err_out="$(swiftc "${BASE_FLAGS[@]}" -sdk "$sdk" "${SWIFT_FILES[@]}" -o "$BIN.tmp" 2>&1)"; then
    SELECTED_SDK="$sdk"
    BUILD_OK=1
    if [[ -n "$err_out" ]]; then
      echo "$err_out"
    fi
    break
  else
    LAST_ERR="$err_out"
    if [[ "$err_out" == *"SwiftUIMacros"* || "$err_out" == *"external macro implementation"* || "$err_out" == *"failed to build module"* || "$err_out" == *"SDK"* ]]; then
      echo "[build.sh] SDK $sdk incompatible with swiftc, trying fallback..." >&2
      continue
    fi
    echo "$err_out" >&2
    rm -f "$BIN.tmp"
    exit 1
  fi
done

if [[ $BUILD_OK -ne 1 ]]; then
  echo "$LAST_ERR" >&2
  rm -f "$BIN.tmp"
  exit 1
fi

mv -f "$BIN.tmp" "$BIN"
echo "▸ 使用 SDK: $SELECTED_SDK"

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
