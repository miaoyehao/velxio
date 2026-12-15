#!/bin/zsh
# Build the self-contained Velxio.app (frontend dist + embedded Python + QEMU libs).
# By default the compile toolchains (Arduino15) stay in the user's library; this
# bundle is the runtime, not a redistributable compiler image.
# Set INCLUDE_ARDUINO15=1 for the "full" build that also carries the installed
# Arduino cores + toolchains, so compiling works on a Mac with no Arduino15.
set -euo pipefail

INCLUDE_ARDUINO15="${INCLUDE_ARDUINO15:-0}"
INCLUDE_ESP_IDF="${INCLUDE_ESP_IDF:-0}"

ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
APP="${APP:-$ROOT/packaging/Velxio.app}"
RES="$APP/Contents/Resources"
PY_SRC="${PY_SRC:-$HOME/.local/share/uv/python/cpython-3.12.16-macos-x86_64-none}"
VENV_SP="${VENV_SP:-$ROOT/backend/venv/lib/python3.12/site-packages}"
RHV_LIB="${RHV_LIB:-$HOME/.local/rhv-build/lib}"
ARDUINO_CLI_BIN="${ARDUINO_CLI_BIN:-$HOME/.local/bin/arduino-cli}"
ARDUINO15_DIR="${ARDUINO15_DIR:-$HOME/Library/Arduino15}"
ESP_IDF_DIR="${ESP_IDF_DIR:-$HOME/esp/esp-idf}"
IDF_TOOLS_DIR="${IDF_TOOLS_DIR:-$HOME/.espressif}"
ICNS="$ROOT/desktop/AppIcon.icns"
# Fall back to /tmp for older checkouts that predate desktop/AppIcon.icns.
if [[ ! -f "$ICNS" ]]; then
  ICNS="/tmp/Velxio.icns"
  [[ -f "$ICNS" ]] || { echo "missing app icon (desktop/AppIcon.icns)" >&2; exit 1; }
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$RES/backend" "$RES/lib" "$RES/bin"

cp "$ROOT/desktop/Info.plist" "$APP/Contents/Info.plist"
cp "$ICNS" "$RES/AppIcon.icns"

echo "== frontend =="
mkdir -p "$RES/web"
cp -R "$ROOT/frontend/dist/." "$RES/web/"

echo "== python runtime =="
# -p keeps mtimes: a stale __pycache__ mtime makes Python recompile, and a
# rewrite after signing would break the bundle seal.
cp -Rp "$PY_SRC" "$RES/python"
echo "== python deps =="
rsync -a "$VENV_SP/" "$RES/python/lib/python3.12/site-packages/"

echo "== backend =="
rsync -a --exclude '__pycache__' --exclude 'qemu-roms' "$ROOT/backend/app" "$RES/backend/"
# the custom-chip SDK header the WASM compiler expects next to backend/app
if [[ -d "$ROOT/backend/sdk" ]]; then
  rsync -a --exclude '__pycache__' "$ROOT/backend/sdk" "$RES/backend/"
fi

echo "== qemu shared libs =="
for lib in \
  libgcrypt.20.dylib libgpg-error.0.dylib libslirp.0.dylib \
  libglib-2.0.0.dylib libiconv.2.dylib libintl.8.dylib \
  libpcre2-8.0.16.1.dylib libpixman-1.0.dylib; do
  cp "$RHV_LIB/$lib" "$RES/lib/"
done
# pcre2 is looked up by its versioned name
ln -sf libpcre2-8.0.16.1.dylib "$RES/lib/libpcre2-8.0.dylib"

# Let the libs find each other, and the qemu libs find Resources/lib.
for f in "$RES"/lib/*.dylib; do
  install_name_tool -delete_rpath "$RHV_LIB" "$f" 2>/dev/null || true
  install_name_tool -add_rpath "@loader_path" "$f" 2>/dev/null || true
done
# services → app → backend → Resources, so THREE levels up, not four.
for f in "$RES"/backend/app/services/libqemu-*.dylib; do
  install_name_tool -delete_rpath "$RHV_LIB" "$f" 2>/dev/null || true
  install_name_tool -add_rpath "@loader_path/../../../lib" "$f" 2>/dev/null || true
done

if [[ "$INCLUDE_ARDUINO15" == "1" ]]; then
  echo "== arduino cores (Arduino15) =="
  ADATA="$ARDUINO15_DIR"
  [[ -d "$ADATA/packages" ]] || { echo "missing Arduino15 packages at $ADATA/packages" >&2; exit 1; }
  mkdir -p "$RES/arduino15"
  # staging = downloads, tmp = scratch: both are rebuildable and huge.
  rsync -a --exclude 'staging' --exclude 'tmp' \
    "$ADATA/packages" "$RES/arduino15/"
  # (N) = no error when a fresh Arduino15 has no index files yet.
  indexes=("$ADATA"/library_index.json*(N) "$ADATA"/package*_index.json*(N))
  if (( ${#indexes} )); then
    cp "${indexes[@]}" "$RES/arduino15/"
  fi
  # Ship the board-manager URLs too: on a fresh Mac arduino-cli's config file
  # would otherwise be empty/absent, and the backend would try (and fail on a
  # read-only bundle) to add them at startup.
  cat > "$RES/arduino15/arduino-cli.yaml" <<'YAML'
board_manager:
    additional_urls:
        - http://drazzy.com/package_drazzy.com_index.json
        - https://github.com/earlephilhower/arduino-pico/releases/download/global/package_rp2040_index.json
        - https://espressif.github.io/arduino-esp32/package_esp32_index.json
        - https://github.com/stm32duino/BoardManagerFiles/raw/main/package_stmicroelectronics_index.json
YAML
  du -sh "$RES/arduino15"
fi

echo "== arduino-cli =="
[[ -x "$ARDUINO_CLI_BIN" ]] || { echo "missing arduino-cli at $ARDUINO_CLI_BIN (set ARDUINO_CLI_BIN)" >&2; exit 1; }
cp "$ARDUINO_CLI_BIN" "$RES/bin/arduino-cli"
chmod +x "$RES/bin/arduino-cli"

if [[ "$INCLUDE_ESP_IDF" == "1" ]]; then
  echo "== ESP-IDF =="
  ADATA_IDF="$ESP_IDF_DIR"
  ESPRESSIF="$IDF_TOOLS_DIR"
  [[ -d "$ADATA_IDF/components" ]] || { echo "missing ESP-IDF at $ADATA_IDF" >&2; exit 1; }
  [[ -d "$ESPRESSIF/tools" && -d "$ESPRESSIF/python_env" ]] || {
    echo "missing Espressif tools/python_env at $ESPRESSIF" >&2; exit 1; }
  mkdir -p "$RES/esp-idf" "$RES/espressif"
  # .git (2.7 GB), examples and docs are not used by a compile.
  rsync -a --exclude '.git' --exclude 'examples' --exclude 'docs' \
    "$ADATA_IDF/" "$RES/esp-idf/"
  # dist = downloaded installers; the toolchains/py venv are what builds read.
  # root_managed_components is optional (only exists after an ESP-IDF build).
  esp_srcs=("$ESPRESSIF/tools" "$ESPRESSIF/python_env")
  if [[ -d "$ESPRESSIF/root_managed_components" ]]; then
    esp_srcs+=("$ESPRESSIF/root_managed_components")
  fi
  rsync -a --exclude 'dist' "${esp_srcs[@]}" "$RES/espressif/"
  for f in esp_idf.json idf-env.json; do
    if [[ -f "$ESPRESSIF/$f" ]]; then cp "$ESPRESSIF/$f" "$RES/espressif/"; fi
  done

  # The ESP-IDF Python venv points at the build machine's interpreter. Rebase
  # it onto the app's bundled Python (same 3.12) with paths relative to this
  # venv, so the bundle works wherever the .app is installed.
  venvs=("$RES"/espressif/python_env/idf*_env(N))
  if (( ${#venvs} == 0 )); then
    echo "no IDF python venv under $RES/espressif/python_env" >&2; exit 1
  fi
  for venv in "${venvs[@]}"; do
    ln -sfn ../../../../python/bin/python3.12 "$venv/bin/python3"
    cat > "$venv/pyvenv.cfg" <<'CFG'
home = ../../../../python/bin
include-system-site-packages = false
version = 3.12.16
executable = ../../../../python/bin/python3.12
CFG
    # Script shebangs still carry the build-machine path; the IDF build puts
    # this venv's bin/ first on PATH, so /usr/bin/env finds it.
    for f in "$venv"/bin/*(.N); do
      head -1 "$f" 2>/dev/null | grep -q '^#!.*python' || continue
      sed -i '' '1s|^#!.*python[0-9.]*|#!/usr/bin/env python3|' "$f"
    done
  done

  # Registry cache for the component manager (managed components). Seeded into
  # ~/Library/Caches on first launch by the app, so an ESP32 build skips the
  # ~170 MB of downloads the core's own manifest pulls in.
  if [[ -d "$HOME/Library/Caches/Espressif/ComponentManager" ]]; then
    mkdir -p "$RES/esp-component-cache"
    rsync -a --exclude '.velxio-configure.lock' \
      "$HOME/Library/Caches/Espressif/ComponentManager/" "$RES/esp-component-cache/"
  fi

  # arduino-esp32 3.x = Arduino API as an ESP-IDF component.
  CORE3="$ROOT/packaging/arduino-esp32-3"
  if [[ ! -d "$CORE3/cores" ]]; then
    git clone --depth 1 --branch 3.3.10 \
      https://github.com/espressif/arduino-esp32.git "$CORE3"
    rm -rf "$CORE3/.git"
  fi
  rsync -a "$CORE3/" "$RES/arduino-esp32-3/"
  du -sh "$RES/esp-idf" "$RES/espressif" "$RES/arduino-esp32-3"
fi

echo "== compile app =="
cd "$ROOT/desktop"
swiftc -O -swift-version 5 -framework Cocoa -framework WebKit \
  main-selfcontained.swift -o "$APP/Contents/MacOS/Velxio"
chmod +x "$APP/Contents/MacOS/Velxio"

echo "== sign =="
if ! codesign --force --sign - "$APP/Contents/MacOS/Velxio"; then
  echo "codesign failed on the app executable" >&2; exit 1
fi
if [[ "$INCLUDE_ARDUINO15" == "1" || "$INCLUDE_ESP_IDF" == "1" ]]; then
  # --deep would re-sign thousands of toolchain binaries inside arduino15 /
  # espressif (slow, and unnecessary: they are only executed, never loaded).
  if ! codesign --force --sign - "$APP"; then
    echo "codesign failed on the app bundle" >&2; exit 1
  fi
else
  if ! codesign --force --deep --sign - "$APP"; then
    echo "codesign failed on the app bundle" >&2; exit 1
  fi
fi

echo "== size =="
du -sh "$APP"
echo "done: $APP"
