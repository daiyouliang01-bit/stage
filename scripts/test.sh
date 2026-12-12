#!/usr/bin/env bash
# Stage (MacStage) Test & Property-Based Testing Suite
# Runs:
#   1. Pure Core Target (build/macstage-tests): unit assertions and core properties
#   2. Full-Module System PBT Target (build/macstage-system-tests): system properties or native window checks
#
# Flags:
#   --pure-only     Run only the fast pure-Swift suite (legacy + Core PBTs)
#   --system-only   Run only the full-module system PBT suite
#   --native-windows  Exercise two real AppKit test windows only (requires existing AX access)
#   --legacy-only   Pass through to macstage-tests to run only legacy unit assertions
#
# Environment:
#   MACSTAGE_TEST_BUILD_DIR  Optional isolated build directory
#   MACSTAGE_SDK    Override macOS SDK path
#   PBT_SEED        Deterministic PRNG seed (decimal or 0x hex)
#   PBT_ITERATIONS  Randomized cases per property (default: 300)
#   PBT_VERBOSE     Set to 1 to print per-property derived seeds
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/macos-app/Sources"
TESTS="$ROOT/macos-app/Tests"
ARCH="$(uname -m)"
TARGET="${MACSTAGE_TARGET:-${ARCH}-apple-macosx14.0}"

NATIVE_WINDOWS=0
RUN_PURE=1
RUN_SYSTEM=1
LEGACY_FLAG=""
for arg in "$@"; do
  case "$arg" in
    --pure-only) RUN_SYSTEM=0 ;;
    --native-windows) RUN_PURE=0; NATIVE_WINDOWS=1 ;;
    --system-only) RUN_PURE=0 ;;
    --legacy-only) LEGACY_FLAG="--legacy-only"; RUN_SYSTEM=0 ;;
    *) echo "Unknown flag: $arg" >&2; exit 2 ;;
  esac
done

# Portable macOS SDK selection:
# Prefer MACSTAGE_SDK / SDKROOT when explicitly provided; otherwise check default SDK,
# automatically avoiding broken beta SDKs (e.g. MacOSX27.0.sdk missing CLT SwiftUIMacros)
# when a stable SDK such as MacOSX26.5.sdk is available, with automatic fallback retry.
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

  # If the active symlink points to a known macOS 27 beta SDK lacking CLT SwiftUIMacros,
  # prefer stable 26.x / 15.x / 14.x SDKs first while keeping the default as fallback.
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

SELECTED_SDK="${CANDIDATE_SDKS[0]}"

compile_with_sdk_fallback() {
  local out_bin="$1"
  shift
  local last_err=""
  local jobs
  jobs="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  for sdk in "${CANDIDATE_SDKS[@]}"; do
    if err_out="$(swiftc -j "$jobs" -sdk "$sdk" -target "$TARGET" "$@" -o "$out_bin" 2>&1)"; then
      SELECTED_SDK="$sdk"
      if [[ -n "$err_out" ]]; then
        echo "$err_out"
      fi
      return 0
    else
      last_err="$err_out"
      # Retry with next SDK only when the failure looks like an SDK/macro toolchain mismatch
      if [[ "$err_out" == *"SwiftUIMacros"* || "$err_out" == *"external macro implementation"* || "$err_out" == *"failed to build module"* || "$err_out" == *"SDK"* ]]; then
        echo "[test.sh] SDK $sdk incompatible with swiftc, trying fallback..." >&2
        continue
      fi
      echo "$err_out" >&2
      return 1
    fi
  done
  echo "$last_err" >&2
  return 1
}

BUILD_DIR="${MACSTAGE_TEST_BUILD_DIR:-$ROOT/build}"
mkdir -p "$BUILD_DIR"

# 1. Pure Core Suite
if [[ "$RUN_PURE" -eq 1 ]]; then
  PURE_SOURCES=(
    "$SRC/Models.swift"
    "$SRC/AppIdentity.swift"
    "$SRC/EntityMerger.swift"
  )
  for extra in WindowCapabilities.swift StageLayout.swift AppProfile.swift AppQuota.swift FocusRailOrder.swift AgentActivityFeed.swift RibbonSelection.swift FileTailReader.swift TranscriptIncrementalHelper.swift SystemDockReader.swift StorageService.swift MarkdownLite.swift AppPaths.swift StageTiming.swift StageActivity.swift; do
    [[ -f "$SRC/$extra" ]] && PURE_SOURCES+=("$SRC/$extra")
  done

  echo "=== [1/2] Building Pure Core + PBT Suite (SDK: $SELECTED_SDK) ==="
  compile_with_sdk_fallback "$BUILD_DIR/macstage-tests" -lsqlite3 "${PURE_SOURCES[@]}" "$TESTS"/*.swift
  if [[ -n "$LEGACY_FLAG" ]]; then
    "$BUILD_DIR/macstage-tests" "$LEGACY_FLAG"
  else
    "$BUILD_DIR/macstage-tests"
  fi
fi

# 2. Full-Module System PBT Suite
if [[ "$RUN_SYSTEM" -eq 1 && -d "$TESTS/System" ]]; then
  SYSTEM_SOURCES=()
  for f in "$SRC"/*.swift; do
    base="$(basename "$f")"
    [[ "$base" == "MacStageApp.swift" ]] && continue
    SYSTEM_SOURCES+=("$f")
  done

  echo ""
  echo "=== [2/2] Building Full-Module System PBT Suite (SDK: $SELECTED_SDK) ==="
  compile_with_sdk_fallback "$BUILD_DIR/macstage-system-tests" \
    -D MACSTAGE_TESTING -D MACSTAGE_DEBUG_HARNESS \
    -lsqlite3 \
    "${SYSTEM_SOURCES[@]}" \
    "$TESTS/PropertyTestEngine.swift" \
    "$TESTS"/System/*.swift
  if [[ "$NATIVE_WINDOWS" -eq 1 ]]; then
    fixture="$BUILD_DIR/StageFixture.app"
    mkdir -p "$fixture/Contents/MacOS"
    cp "$BUILD_DIR/macstage-system-tests" "$fixture/Contents/MacOS/StageFixture"
    cat > "$fixture/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.macstage.WindowFixture</string>
<key>CFBundleExecutable</key><string>StageFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
    codesign --force --sign - "$fixture"
    "$BUILD_DIR/macstage-system-tests" --native-windows
  else
    "$BUILD_DIR/macstage-system-tests"
  fi
fi
