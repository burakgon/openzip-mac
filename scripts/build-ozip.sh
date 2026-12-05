#!/bin/bash
# Builds ozip, OpenZip's own helper for zip archives, from Packages/OpenZipKit as a
# universal binary in Vendor/ozip. The helper creates, extracts and tests zip archives on
# every core at once; the app runs it as it runs 7zz, and copies it into its bundle.
#
#   scripts/build-ozip.sh
#
# The Xcode project runs this before every build. swift build compiles only what changed,
# so when nothing did it is done in a moment.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=Vendor/ozip
WORK=build/ozip
# The oldest macOS the helper runs on: the same as the app's (Config/Base.xcconfig).
DEPLOYMENT_TARGET=26.0

fail() { echo "error: $*" >&2; exit 1; }

# Inside an Xcode build the environment is full of build settings, which swift build would
# take for its own. It gets a clean one.
CLEAN_ENV=(env -i "PATH=/usr/bin:/bin:/usr/sbin:/sbin" "HOME=$HOME")
[[ -n "${DEVELOPER_DIR:-}" ]] && CLEAN_ENV+=("DEVELOPER_DIR=$DEVELOPER_DIR")

mkdir -p "$OUT" "$WORK"
BINARIES=()
for arch in arm64 x86_64; do
    build=("${CLEAN_ENV[@]}" swift build --package-path Packages/OpenZipKit --product ozip -c release
        --triple "$arch-apple-macosx$DEPLOYMENT_TARGET" --scratch-path "$WORK/$arch")
    "${build[@]}" > "$WORK/build-$arch.log" 2>&1 \
        || { tail -30 "$WORK/build-$arch.log" >&2; fail "ozip did not build for $arch: see $WORK/build-$arch.log"; }
    BINARIES+=("$("${build[@]}" --show-bin-path)/ozip")
done

lipo -create "${BINARIES[@]}" -output "$WORK/ozip.built"
# Nothing to do when this is what was built the last time: the copy in Vendor stays as it
# was signed, and Xcode has nothing new to copy.
if [[ -x "$OUT/ozip" ]] && cmp -s "$WORK/ozip.built" "$WORK/ozip.last"; then
    exit 0
fi
cp "$WORK/ozip.built" "$WORK/ozip"
chmod 755 "$WORK/ozip"
# A quick check that it runs: an empty file is no archive it takes on.
: > "$WORK/empty.zip"
code=0
"$WORK/ozip" t -- "$WORK/empty.zip" > /dev/null || code=$?
[[ $code -eq 100 ]] || fail "the ozip that was built does not run (exit code $code)"
# Signed ad hoc with the hardened runtime. Xcode signs it again with the app's identity
# when it copies it into the bundle, and keeps this flag, which notarization asks for.
codesign --force --sign - --options runtime --identifier com.burakgon.OpenZip.ozip "$WORK/ozip"
mv -f "$WORK/ozip" "$OUT/ozip"
mv -f "$WORK/ozip.built" "$WORK/ozip.last"
echo "==> $OUT/ozip ($(lipo -archs "$OUT/ozip"))"
