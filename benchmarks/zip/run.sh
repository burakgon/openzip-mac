#!/bin/bash
# Races OpenZip's ZIP against the other ways a Mac has of making and extracting one, and
# writes what it measured to build/benchmark-zip/results.json. The numbers on the website
# and in the README come from this script.
#
#   benchmarks/zip/run.sh FOLDER PROGRAM [HELPERS]
#
# FOLDER is a folder of many small files: the website's is a node_modules folder of 12,146
# files and 234 MB. PROGRAM is one large program: the website's is Xcode's swift-frontend,
# 174 MB. The third set, 32 files of 8 MiB that do not compress, is made here. HELPERS is
# the Helpers folder of the OpenZip that races: /Applications/OpenZip.app/Contents/Helpers
# unless you name another.
#
# The others: ditto, zip, unzip and bsdtar, as macOS ships them, and 7-Zip: the copy inside
# OpenZip, built from 7-Zip's own source.
set -euo pipefail
cd "$(dirname "$0")/../.."

SMALL=${1:?a folder of many small files}
LARGE=${2:?one large program}
HELPERS=${3:-/Applications/OpenZip.app/Contents/Helpers}
B=build/benchmark-zip
for tool in ozip 7zz; do
    [[ -x "$HELPERS/$tool" ]] || { echo "!! $HELPERS/$tool is missing" >&2; exit 1; }
done

rm -rf "$B"
mkdir -p "$B/data/large" "$B/data/random" "$B/out"

echo "==> small: $SMALL, without its symbolic links"
rsync -aq --no-links "$SMALL/" "$B/data/small/"
find "$B/data/small" -type d -empty -delete
echo "==> large: $LARGE"
cp "$LARGE" "$B/data/large/"
echo "==> random: 32 files of 8 MiB"
for i in $(seq -w 0 31); do head -c 8388608 /dev/urandom > "$B/data/random/r$i.bin"; done

python3 -u benchmarks/zip/bench.py "$B" "$HELPERS"
echo "==> $B/results.json"
