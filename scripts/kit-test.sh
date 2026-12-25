#!/bin/bash
# Runs the tests of a Swift package like `swift test`, in the current folder and with the same arguments,
# with a home folder of their own and no way to the personal data of this Mac: contacts, calendars,
# reminders, photos, Health, the keychain, other apps. The system opens some of them by itself, for
# instance the contacts when XCTest looks for the test classes, so a stand-in in the tests is not enough.
#   (cd apple/Packages/FondationKit && ../../../scripts/kit-test.sh --filter Media)
set -euo pipefail
build=()
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    --filter | --skip | -s | --specifier | --num-workers | --xunit-output) i=$((i + 1)) ;;
    --filter=* | --skip=* | --parallel | --no-parallel) ;;
    *) build+=("${args[i]}") ;;
  esac
done
swift build --build-tests ${build[@]+"${build[@]}"}

home=$(mktemp -d "${TMPDIR:-/tmp}/kit-home.XXXXXX")
trap 'rm -rf "$home"' EXIT
mkdir -p "$home/Documents" "$home/Library/Caches" "$home/Library/Application Support"
cage='(version 1)
(allow default)
(define (home path) (subpath (string-append (param "HOME") path)))
(deny file-write* (home "/Library"))
(deny file-read* file-write*
  (home "/Library/Application Support/AddressBook") (home "/Library/Calendars") (home "/Library/Reminders")
  (home "/Library/Containers") (home "/Library/Group Containers") (home "/Library/Health") (home "/Library/Keychains")
  (home "/Library/Mail") (home "/Library/Messages") (home "/Pictures") (home "/.fondation"))
(deny mach-lookup (global-name-regex
  #"^com\.apple\.(contactsd|AddressBook|CalendarAgent|calaccessd|remindd|photolibraryd|healthd|securityd|SecurityServer|secd)"))'
# A cage does not fit in another one, hence --disable-sandbox: this one stays.
CFFIXED_USER_HOME="$home" sandbox-exec -D HOME="$HOME" -p "$cage" swift test --skip-build --disable-sandbox "$@"
