#!/usr/bin/env bash
# Stage Windows Native Client (Stage.exe) build & portable packaging script.
# Supports both:
#   1) Cross-compilation on macOS/Linux using rustup + x86_64-pc-windows-gnu + mingw-w64
#   2) Native Windows build (MSVC or GNU target)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WIN_DIR="$ROOT/windows-app"
OUT_DIR="$ROOT/build/windows"
TARGET="${STAGE_WIN_TARGET:-x86_64-pc-windows-gnu}"
PROFILE="release"
RUN_TESTS=1
PACKAGE_ZIP=1
OFFLINE=0

for arg in "$@"; do
  case "$arg" in
    --debug) PROFILE="debug" ;;
    --release) PROFILE="release" ;;
    --no-tests) RUN_TESTS=0 ;;
    --no-zip) PACKAGE_ZIP=0 ;;
    --offline) OFFLINE=1 ;;
    --target=*) TARGET="${arg#*=}" ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

# Prefer Homebrew keg-only rustup toolchain when present on macOS so cross-targets work cleanly
# without clobbering system/Homebrew single-target rustc.
if [[ -d "/opt/homebrew/opt/rustup/bin" ]]; then
  export PATH="/opt/homebrew/opt/rustup/bin:$PATH"
elif [[ -d "/usr/local/opt/rustup/bin" ]]; then
  export PATH="/usr/local/opt/rustup/bin:$PATH"
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "ERROR: cargo not found in PATH." >&2
  exit 1
fi

echo "▸ Rust toolchain: $(rustc --version)"
echo "▸ Target triple : $TARGET"

TEST_FLAGS=()
if [[ "$PROFILE" == "release" ]]; then
  TEST_FLAGS+=(--release)
fi
if [[ $OFFLINE -eq 1 ]]; then
  TEST_FLAGS+=(--offline)
fi

if [[ $RUN_TESTS -eq 1 ]]; then
  echo "▸ Running host unit & property tests for windows-app (stage-win)..."
  (cd "$WIN_DIR" && cargo test "${TEST_FLAGS[@]}")
fi

if [[ "$TARGET" == "x86_64-pc-windows-gnu" ]]; then
  if ! command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    echo "ERROR: x86_64-w64-mingw32-gcc not found. Install via: brew install mingw-w64" >&2
    exit 1
  fi
  export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="x86_64-w64-mingw32-gcc"
  export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_AR="x86_64-w64-mingw32-ar"
fi

if command -v rustup >/dev/null 2>&1; then
  if ! rustup target list --installed | grep -qx "$TARGET"; then
    echo "▸ Installing missing Rust target: $TARGET"
    rustup target add "$TARGET"
  fi
fi

CARGO_FLAGS=(--target "$TARGET" --bins)
if [[ "$PROFILE" == "release" ]]; then
  CARGO_FLAGS+=(--release)
fi
if [[ $OFFLINE -eq 1 ]]; then
  CARGO_FLAGS+=(--offline)
fi

echo "▸ Compiling Stage.exe and Stage-cli.exe ($PROFILE / $TARGET)..."
(cd "$WIN_DIR" && cargo build "${CARGO_FLAGS[@]}")

# Locate output artifact whether windows-app is standalone or inside a workspace.
BIN_CANDIDATES=(
  "$ROOT/target/$TARGET/$PROFILE/Stage.exe"
  "$WIN_DIR/target/$TARGET/$PROFILE/Stage.exe"
)
BUILT_EXE=""
for cand in "${BIN_CANDIDATES[@]}"; do
  if [[ -f "$cand" ]]; then
    BUILT_EXE="$cand"
    break
  fi
done

if [[ -z "$BUILT_EXE" ]]; then
  echo "ERROR: Stage.exe not found after build." >&2
  exit 1
fi
BUILT_CLI="$(dirname "$BUILT_EXE")/Stage-cli.exe"
if [[ ! -f "$BUILT_CLI" ]]; then
  echo "ERROR: Stage-cli.exe not found after build."
  exit 1
fi

mkdir -p "$OUT_DIR/portable/config" "$OUT_DIR/portable/packaging"
cp -f "$BUILT_EXE" "$OUT_DIR/Stage.exe"
cp -f "$BUILT_CLI" "$OUT_DIR/Stage-cli.exe"
cp -f "$BUILT_EXE" "$OUT_DIR/portable/Stage.exe"
cp -f "$BUILT_CLI" "$OUT_DIR/portable/Stage-cli.exe"
if [[ -f "$ROOT/config/agents.json" ]]; then
  cp -f "$ROOT/config/agents.json" "$OUT_DIR/portable/config/agents.json"
fi
if [[ -f "$WIN_DIR/packaging/AppxManifest.xml" ]]; then
  cp -f "$WIN_DIR/packaging/AppxManifest.xml" "$OUT_DIR/portable/packaging/AppxManifest.xml"
fi

cat > "$OUT_DIR/portable/README-WINDOWS.txt" <<'EOF'
Stage (MacStage for Windows) — Portable Package
===============================================

Quick Start:
  Stage.exe                       Launch GUI (Spatial Card Wall + Perimeter Stage)
  Stage.exe --columns 3           Launch directly into 3-column equal-width Stage
  Stage.exe --theme dawn          Launch with Dawn light theme (default: dusk)
  Stage-cli.exe --self-test       Run universal stranger-app geometry/DPI/DWM/journal suite
  Stage-cli.exe --bench           Run adaptive tiling, quota & 100-app marquee benchmarks
  Stage-cli.exe --smoke-exit-ms 1500 Run live Win32 GUI smoke check and auto-exit cleanly
  Stage-cli.exe --restore-windows Restore borrowed windows from %LOCALAPPDATA%\Stage\journal.json
  Stage-cli.exe --reset-capabilities Clear persisted stranger-app size cache
  Stage.exe --capabilities <PATH> Override persistent capability cache file path

Universal Quotas (Zero-Config Drop-In JSON):
  Place any *.json file (used/limit, remaining/total, credits_used/credits_limit, windows[], tok_s) in:
    %LOCALAPPDATA%\Stage\quotas.d
    %USERPROFILE%\.stage\quotas.d
    %APPDATA%\Stage\quotas.d
    or set %STAGE_QUOTAS_DIR%

Global Hotkeys:
  Ctrl+Alt+1        Spatial Card Wall (DWM zero-permission live thumbnails)
  Ctrl+Alt+2/3/4    Stage 1 / 2 / 3-column strict equal-width tiling
  Ctrl+Alt+D        Toggle Dusk / Dawn theme
  Ctrl+Alt+S        Toggle 1-column Clipboard Shelf
  Ctrl+Alt+Left/Up/Right  Scroll ribbon viewport
  Ctrl+Alt+M        Switch Stage to next monitor
  Ctrl+Alt+R        Restore all borrowed windows
  Ctrl+Alt+Q        Restore windows & quit
EOF

if [[ $PACKAGE_ZIP -eq 1 ]] && command -v zip >/dev/null 2>&1; then
  rm -f "$OUT_DIR/Stage-windows-x64.zip"
  (cd "$OUT_DIR/portable" && zip -qr "$OUT_DIR/Stage-windows-x64.zip" .)
  if command -v shasum >/dev/null 2>&1; then
    (cd "$OUT_DIR" && shasum -a 256 Stage.exe Stage-cli.exe Stage-windows-x64.zip > SHA256SUMS.txt)
  fi
fi

echo "▸ Built Windows executable: $OUT_DIR/Stage.exe"
if command -v file >/dev/null 2>&1; then
  file "$OUT_DIR/Stage.exe"
fi
ls -lh "$OUT_DIR/Stage.exe" "$OUT_DIR/Stage-windows-x64.zip" 2>/dev/null || ls -lh "$OUT_DIR/Stage.exe"
