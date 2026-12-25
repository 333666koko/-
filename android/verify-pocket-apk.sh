#!/usr/bin/env sh
set -eu

# Offline checks for an independently built pocket APK. This script never
# reads a keystore, password, or signing configuration. By default it requires
# a valid public APK signature. Use --unsigned only for an explicitly marked
# pre-signing structural check.

unsigned=false
base=
apk=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --unsigned) unsigned=true; shift ;;
    --base)
      [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$base" ] \
        || { echo "--base requires one base APK" >&2; exit 2; }
      base=$2; shift 2 ;;
    --help|-h)
      printf '%s\n' "Usage: $0 [--unsigned] [--base installed-pocket.apk] candidate.apk" \
        "Check ZIP structure/alignment and Pocket package metadata offline (Python 3 and aapt)." \
        "By default, apksigner verifies the candidate. --base additionally verifies the base," \
        "matches the public signer certificates, and requires an increased versionCode." \
        "--unsigned checks a pre-signing candidate and cannot be used with --base." \
        "This script does not sign, install, or prove that the app runs."
      exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) [ -z "$apk" ] || { echo "only one candidate APK is allowed" >&2; exit 2; }; apk=$1; shift ;;
  esac
done

[ -n "$apk" ] && [ -f "$apk" ] || { echo "candidate APK is required" >&2; exit 2; }
[ -z "$base" ] || [ -f "$base" ] || { echo "base APK not found: $base" >&2; exit 2; }
[ "$unsigned" = false ] || [ -z "$base" ] \
  || { echo "--unsigned cannot claim an upgrade against a signed base" >&2; exit 2; }
case "$apk" in /*) ;; *) apk=./$apk ;; esac
case "$base" in ''|/*) ;; *) base=./$base ;; esac
command -v python3 >/dev/null 2>&1 || { echo "python3 is required" >&2; exit 3; }
command -v aapt >/dev/null 2>&1 || { echo "aapt is required" >&2; exit 3; }

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
if [ "$unsigned" = true ]; then
  python3 "$script_dir/assemble-pocket-apk.py" --check-zip "$apk" --expect-unsigned
else
  python3 "$script_dir/assemble-pocket-apk.py" --check-zip "$apk"
fi

metadata() { aapt dump badging "$1"; }
version_code() { sed -n "s/^package:.*versionCode='\([0-9][0-9]*\)'.*/\1/p"; }
candidate_meta=$(metadata "$apk")
printf '%s\n' "$candidate_meta" | grep -E "^package: name='org\.perlica\.pocket' " >/dev/null \
  || { echo "candidate is not org.perlica.pocket" >&2; exit 1; }
printf '%s\n' "$candidate_meta" | grep -Fx "application-label:'小佩 · Luna'" >/dev/null \
  || { echo "candidate label is not 小佩 · Luna" >&2; exit 1; }
candidate_code=$(printf '%s\n' "$candidate_meta" | version_code)
[ -n "$candidate_code" ] && [ "$candidate_code" -gt 0 ] \
  || { echo "missing or invalid candidate versionCode" >&2; exit 1; }

certs() {
  verified=$(apksigner verify --verbose --print-certs "$1") || return 1
  printf '%s\n' "$verified" \
    | sed -n 's/^[[:space:]]*Signer #[0-9][0-9]* certificate SHA-256 digest: \([[:xdigit:]]\{64\}\)$/\1/p' \
    | tr '[:upper:]' '[:lower:]' \
    | sort
}

if [ "$unsigned" = true ]; then
  echo "pocket unsigned structure and metadata OK (versionCode $candidate_code; not install/upgrade proof)"
  exit 0
fi

command -v apksigner >/dev/null 2>&1 || { echo "apksigner is required for signed verification" >&2; exit 3; }
candidate_certs=$(certs "$apk") || { echo "candidate APK signature verification failed" >&2; exit 1; }
[ -n "$candidate_certs" ] || { echo "candidate signer certificate digest unavailable" >&2; exit 1; }

if [ -n "$base" ]; then
  base_meta=$(metadata "$base")
  printf '%s\n' "$base_meta" | grep -E "^package: name='org\.perlica\.pocket' " >/dev/null \
    || { echo "base is not org.perlica.pocket" >&2; exit 1; }
  base_code=$(printf '%s\n' "$base_meta" | version_code)
  [ -n "$base_code" ] && [ "$base_code" -gt 0 ] \
    || { echo "missing or invalid base versionCode" >&2; exit 1; }
  base_certs=$(certs "$base") || { echo "base APK signature verification failed" >&2; exit 1; }
  [ -n "$base_certs" ] || { echo "base signer certificate digest unavailable" >&2; exit 1; }
  [ "$candidate_certs" = "$base_certs" ] || { echo "candidate signer differs from installed/base APK" >&2; exit 1; }
  [ "$candidate_code" -gt "$base_code" ] || { echo "candidate versionCode must be newer than base APK" >&2; exit 1; }
fi

if [ -n "$base" ]; then
  echo "pocket signed metadata, certificate, and upgrade ordering OK (versionCode $base_code -> $candidate_code; no install performed)"
else
  echo "pocket signed metadata and public certificate OK (versionCode $candidate_code; no upgrade base supplied)"
fi
