#!/bin/zsh
# Wrap a built Velxio.app into a compressed DMG with the app icon, an
# /Applications shortcut and the volume icon.
#
#   build-dmg.sh <path-to-Velxio.app> <output.dmg>
#
# The app is staged (copied) so the DMG never references the build tree.
set -euo pipefail

APP="${1:?usage: build-dmg.sh <Velxio.app> <output.dmg>}"
OUT="${2:?usage: build-dmg.sh <Velxio.app> <output.dmg>}"
HERE="${0:A:h}"
ICNS="$HERE/../desktop/AppIcon.icns"
[[ -f "$ICNS" ]] || ICNS="/tmp/Velxio.icns"

[[ -d "$APP" ]] || { echo "no such app: $APP" >&2; exit 1; }
[[ -f "$ICNS" ]] || { echo "missing icon: $ICNS" >&2; exit 1; }

# stage copy + RW image live at the same time; measured peak is ~2.5x the app.
need_kb=$(( $(du -sk "$APP" | awk '{print $1}') * 5 / 2 + 2097152 ))
free_kb=$(df -k "$(dirname "$OUT")" | awk 'NR==2 {print $4}')
if (( free_kb < need_kb )); then
  echo "not enough disk: need ~$(( need_kb / 1048576 )) GB free, have $(( free_kb / 1048576 )) GB" >&2
  exit 1
fi

STAGE=$(mktemp -d /tmp/Velxio-dmg.XXXXXX)
RW="${OUT%.dmg}_rw.dmg"
TMPOUT="${OUT%.dmg}.tmp.dmg"
VOL=""
cleanup() {
  if [[ -n "$VOL" ]]; then hdiutil detach "$VOL" >/dev/null 2>&1 || true; fi
  rm -rf "$STAGE" "$RW" "$TMPOUT"
}
trap cleanup EXIT

echo "== stage =="
cp -R "$APP" "$STAGE/Velxio.app"
ln -s /Applications "$STAGE/Applications"
cp "$ICNS" "$STAGE/.VolumeIcon.icns"
if [[ -f "$HERE/DMG-README.txt" ]]; then
  cp "$HERE/DMG-README.txt" "$STAGE/README.txt"
fi
chmod 755 "$STAGE"

echo "== create =="
rm -f "$RW" "$TMPOUT"
hdiutil create -volname "Velxio" -srcfolder "$STAGE" -ov -format UDRW "$RW" >/dev/null

hdiutil attach -readwrite -noverify -noautoopen "$RW" >/tmp/velxio-dmg-attach.log 2>&1
VOL=$(grep -o '/Volumes/Velxio.*' /tmp/velxio-dmg-attach.log | head -1 | sed 's/ *$//')
[[ -n "$VOL" ]] || { echo "could not mount the RW image" >&2; exit 1; }
SetFile -a C "$VOL"
cp "$ICNS" "$VOL/.VolumeIcon.icns"
rm -rf "$VOL/.fseventsd"
chmod 755 "$VOL"
sync
hdiutil detach "$VOL" >/dev/null
VOL=""

echo "== compress =="
hdiutil convert "$RW" -format UDZO -o "$TMPOUT" >/dev/null
hdiutil verify "$TMPOUT" >/dev/null
mv -f "$TMPOUT" "$OUT"

echo "== done =="
ls -lh "$OUT"
shasum -a 256 "$OUT"
