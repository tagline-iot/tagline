#!/bin/sh
# Vendor the API contract (ADR-0021 §5) into a consumer, usually its
# vendor/tagline-idl/. This script ships with the contract and is
# vendored with it, so every consumer uses the version of its pinned tag.
#
# Usage:
#   SOURCE/scripts/sync-idl.sh pull SOURCE DEST   copy the contract into DEST
#   DEST/scripts/sync-idl.sh check SOURCE DEST    fail if DEST differs from SOURCE
#   DEST/scripts/sync-idl.sh verify [DEST]        fail if DEST differs from its MANIFEST
#
# SOURCE is the contract directory (idl/ of tagline) at the wanted tag. Refresh with the
# SOURCE's script; verify with the vendored one, whose DEST defaults to the
# directory it was vendored into. Only the files that consumers read are
# vendored: VERSION, THRIFT_VERSION (the Thrift compiler and runtime every
# generated client must use), this script, the schema (tagline/), the
# wiretype spec and vectors (wiretype/) and the conformance fixtures
# (conformance/). MANIFEST lists "SHA-256  PATH" for every other vendored
# file, sorted.
set -eu

die() {
  echo "sync-idl: $*" >&2
  exit 1
}

script_dir=$(cd "$(dirname "$0")" && pwd)
# The vendored copy verifies the directory it was vendored into.
default_dest=$(cd "$script_dir/.." && pwd)

# Print the vendored file list of DIR, one relative path per line, sorted.
vendored_files() {
  (
    cd "$1"
    {
      for file in VERSION THRIFT_VERSION scripts/sync-idl.sh; do
        [ -f "$file" ] && echo "$file"
      done
      for part in tagline wiretype conformance; do
        [ -d "$part" ] && find "$part" -type f
      done
    } | LC_ALL=C sort
  )
}

# Print the manifest of DIR: "SHA-256  PATH" for each vendored file.
manifest() {
  vendored_files "$1" | while IFS= read -r file; do
    (cd "$1" && sha256sum -- "$file")
  done
}

check_source() {
  [ -f "$1/VERSION" ] && [ -f "$1/THRIFT_VERSION" ] && [ -d "$1/tagline" ] ||
    die "$1 is not the contract directory (no VERSION, THRIFT_VERSION or tagline/)"
}

verify() {
  dest=$1
  [ -f "$dest/MANIFEST" ] || die "missing $dest/MANIFEST; run sync-idl.sh pull"
  actual=$(manifest "$dest")
  [ "$actual" = "$(cat "$dest/MANIFEST")" ] ||
    die "$dest does not match its MANIFEST; rerun sync-idl.sh pull from the pinned tag"
  extra=$(cd "$dest" && find . -type f ! -name MANIFEST | sed 's#^\./##' | LC_ALL=C sort)
  [ "$extra" = "$(vendored_files "$dest")" ] || die "$dest holds files that are not vendored"
}

command=${1:-}
case $command in
pull)
  [ $# -eq 3 ] || die "usage: sync-idl.sh pull SOURCE DEST"
  source=$2
  dest=$3
  check_source "$source"
  staging=$(mktemp -d "${TMPDIR:-/tmp}/sync-idl.XXXXXX")
  trap 'rm -rf "$staging"' EXIT
  vendored_files "$source" | while IFS= read -r file; do
    mkdir -p "$staging/$(dirname "$file")"
    cp -- "$source/$file" "$staging/$file"
  done
  manifest "$staging" >"$staging/MANIFEST"
  rm -rf "$dest"
  mkdir -p "$(dirname "$dest")"
  cp -R "$staging" "$dest"
  chmod -R u+rwX,go+rX "$dest"
  echo "sync-idl: vendored tagline-idl $(cat "$dest/VERSION") into $dest"
  ;;
check)
  [ $# -eq 3 ] || die "usage: sync-idl.sh check SOURCE DEST"
  source=$2
  dest=$3
  check_source "$source"
  verify "$dest"
  [ "$(manifest "$source")" = "$(cat "$dest/MANIFEST")" ] ||
    die "$dest differs from $source; run $source/scripts/sync-idl.sh pull $source $dest"
  ;;
verify)
  verify "${2:-$default_dest}"
  ;;
*)
  die "usage: sync-idl.sh pull SOURCE DEST | check SOURCE DEST | verify [DEST]"
  ;;
esac
