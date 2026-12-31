#!/usr/bin/env bash
# Build the Webhook Receiver Control4 driver (.c4z) from src/.
#
#   ./build.sh    -> dist/webhook_receiver.c4z
#
# Regenerates driver.xml and documentation.html, checks driver.xml with xmllint, runs the tests,
# then zips src/ so driver.xml sits at the archive root. The file name must never change:
# Composer identifies drivers by it (and driver.xml's <proxy> names it).
#
# Needs: bash, python3, zip, xmllint (libxml2-utils), lua5.1 or luajit.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/src"
OUT="$HERE/dist/webhook_receiver.c4z"
cd "$HERE"

die() { echo "build.sh: error: $*" >&2; exit 1; }
for t in python3 zip xmllint; do command -v "$t" >/dev/null 2>&1 || die "$t not found"; done

echo "==> Generating driver.xml and documentation"
python3 tools/mkxml.py
python3 tools/mkdoc.py "$SRC/www/documentation.md" "$SRC/www/documentation.html"
xmllint --noout "$SRC/driver.xml"

echo "==> Tests"
ran=0
for lua in lua5.1 luajit; do
  if command -v "$lua" >/dev/null 2>&1; then "$lua" tests/run.lua; ran=1; fi
done
[ "$ran" = 1 ] || die "no lua5.1 or luajit found to run the tests"

echo "==> Packaging $(basename "$OUT")"
mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"
( cd "$SRC" && zip -r -X -q "$OUT" . -x '.*' -x '*/.*' -x '*~' -x '*.md' )

python3 - "$OUT" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    names = z.namelist()
    if z.testzip(): sys.exit("corrupt archive")
    for need in ("driver.xml", "driver.lua", "lib/http.lua", "lib/hooks.lua",
                 "www/documentation.html", "www/icons/device_sm.png", "www/icons/device_lg.png"):
        if need not in names: sys.exit("missing " + need)
    for i in z.infolist(): print("  %7d  %s" % (i.file_size, i.filename))
PY
echo "==> Built $OUT"
