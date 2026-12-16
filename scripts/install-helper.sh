#!/bin/bash
# Builds mac-kit and installs "mac-kit Helper.app", the app that holds the
# Calendar and Reminders permission. Run it again after updating mac-kit.
#
#   scripts/install-helper.sh [--sign IDENTITY] [--dest PATH]
#
#   --sign   Code signing identity: a certificate name or SHA-1 from
#            `security find-identity -v -p codesigning`, or "-" for ad hoc.
#            Default: $MAC_KIT_SIGN_IDENTITY, else the certificate the installed
#            helper is signed with, else ad hoc.
#   --dest   Default: $MAC_KIT_HELPER, else ~/Applications/mac-kit Helper.app
#
# macOS ties the permission to the bundle id plus the certificate, so it
# survives rebuilds as long as the certificate stays the same. An ad hoc
# signature is different after every build: it works, but macOS then asks again.
#
# Only builds, signs and copies. Never touches privacy settings.
set -euo pipefail

identity="${MAC_KIT_SIGN_IDENTITY:-}"
dest="${MAC_KIT_HELPER:-$HOME/Applications/mac-kit Helper.app}"
while [ $# -gt 0 ]; do
  case "$1" in
    --sign) identity="${2:?--sign needs an identity}"; shift 2 ;;
    --dest) dest="${2:?--dest needs a path}"; shift 2 ;;
    -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done
case "$dest" in
  /*.app) ;;
  *) echo "the helper path must be absolute and end in .app: $dest" >&2; exit 2 ;;
esac

root="$(cd "$(dirname "$0")/.." && pwd)"
bundle_id="$(plutil -extract CFBundleIdentifier raw "$root/helper/Info.plist")"

# Never replace something that isn't this helper.
if [ -e "$dest" ]; then
  installed_id="$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist" 2>/dev/null || true)"
  [ "$installed_id" = "$bundle_id" ] || { echo "$dest exists and is not mac-kit Helper; not replacing it" >&2; exit 1; }
  if [ -z "$identity" ]; then
    identity="$(codesign -dvv "$dest" 2>&1 | sed -n 's/^Authority=//p' | head -1 || true)"
  fi
fi
identity="${identity:--}"

cd "$root"
swift build -c release
binary="$(swift build -c release --show-bin-path)/mac-kit"

mkdir -p "$(dirname "$dest")"
# Assembled next to its final place, so the last step is a plain rename.
staging="$(mktemp -d "$(dirname "$dest")/.mac-kit-helper.XXXXXX")"
# Whatever interrupts the swap below, the old helper goes back before the cleanup.
cleanup() {
  if [ -e "$staging/old.app" ] && [ ! -e "$dest" ]; then mv "$staging/old.app" "$dest" || return; fi
  rm -rf "$staging"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
app="$staging/new.app"
mkdir -p "$app/Contents/MacOS"
cp "$binary" "$app/Contents/MacOS/mac-kit"
cp helper/Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$("$binary" --version)" "$app/Contents/Info.plist"

# The alarm is for a keychain prompt nobody is there to answer.
if ! perl -e 'alarm 120; exec @ARGV' codesign --force --sign "$identity" --identifier "$bundle_id" "$app"; then
  echo "codesign failed, or waited 2 minutes on a keychain prompt; the installed helper was not touched" >&2
  exit 1
fi
codesign --verify --strict "$app"

if [ -e "$dest" ]; then mv "$dest" "$staging/old.app"; fi
mv "$app" "$dest"

echo "Installed $dest"
if [ "$identity" = "-" ]; then
  echo "Signed ad hoc: after the next rebuild macOS will ask for access again. Use --sign with a certificate to avoid that."
else
  echo "Signed with a certificate: access survives rebuilds signed with the same one."
fi
echo "Next: $binary permissions request"
