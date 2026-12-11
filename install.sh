#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DEST="${INSTALL_DIR:-$HOME/.local/bin}/qa-pointer"
TARGETS=""

usage() {
  echo "Usage: $0 --allow <bundle-id> [--allow <bundle-id> ...]" >&2
  echo "  Bakes the allowed macOS bundle IDs into the compiled qa-pointer binary." >&2
  echo "  Set INSTALL_DIR=/usr/local/bin (with sudo) for a root-owned install." >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --allow)
      [ $# -ge 2 ] || usage
      case "$2" in
        ""|*[!A-Za-z0-9._-]*)
          echo "error: invalid bundle ID: $2" >&2
          exit 2
          ;;
      esac
      TARGETS="$TARGETS \"$2\","
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage
      ;;
  esac
done

[ -n "$TARGETS" ] || {
  echo "error: at least one --allow <bundle-id> is required" >&2
  usage
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cp "$ROOT/qa-pointer.swift" "$TMP/main.swift"
cat > "$TMP/AllowedTargets.swift" <<EOF
let bakedAllowedBundleIDs: [String] = [$TARGETS]
EOF

swiftc -O -swift-version 5 -D BAKED_ALLOWLIST "$TMP/main.swift" "$TMP/AllowedTargets.swift" -o "$TMP/qa-pointer"
codesign -f -s - -i com.jnersn.qa-pointer "$TMP/qa-pointer"
mkdir -p "$(dirname "$DEST")"
install -m 0755 "$TMP/qa-pointer" "$DEST"
echo "installed $DEST (allowed targets:$TARGETS)"
