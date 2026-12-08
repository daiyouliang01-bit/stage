#!/usr/bin/env bash
# 纯逻辑单测：只编译不依赖 AppKit 窗口/系统状态的源文件 + macos-app/Tests。
# 新增可测的纯逻辑文件时，把它加到 PURE_SOURCES。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEFAULT_SDK="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
if [[ ! -d "$DEFAULT_SDK" ]]; then
  DEFAULT_SDK="$(xcrun --show-sdk-path 2>/dev/null || echo "$DEFAULT_SDK")"
fi
SDK="${MACSTAGE_SDK:-$DEFAULT_SDK}"
SRC="$ROOT/macos-app/Sources"
PURE_SOURCES=(
  "$SRC/Models.swift"
  "$SRC/AppIdentity.swift"
  "$SRC/EntityMerger.swift"
)
for extra in StageLayout.swift AppProfile.swift AppQuota.swift FocusRailOrder.swift AgentActivityFeed.swift RibbonSelection.swift FileTailReader.swift TranscriptIncrementalHelper.swift SystemDockReader.swift; do
  [[ -f "$SRC/$extra" ]] && PURE_SOURCES+=("$SRC/$extra")
done
mkdir -p "$ROOT/build"
swiftc -sdk "$SDK" -target arm64-apple-macosx14.0 "${PURE_SOURCES[@]}" "$ROOT"/macos-app/Tests/*.swift -o "$ROOT/build/macstage-tests"
"$ROOT/build/macstage-tests"
