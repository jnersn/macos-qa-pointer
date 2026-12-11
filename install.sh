#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DEST="${INSTALL_DIR:-$HOME/.local/bin}/qa-pointer"
mkdir -p "$(dirname "$DEST")"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
swiftc -O -swift-version 5 "$ROOT/qa-pointer.swift" -o "$TMP/qa-pointer"
codesign -f -s - -i com.jnersn.qa-pointer "$TMP/qa-pointer"
install -m 0755 "$TMP/qa-pointer" "$DEST"
echo "installed $DEST"
