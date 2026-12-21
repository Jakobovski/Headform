#!/usr/bin/env bash
# Copies every recording off a USB-connected iPhone into a local dataset folder.
#
#   scripts/pull-recordings.sh [destination]   (default: ./dataset)
#
# Needs Xcode 15+ (devicectl) and a development build of Shapeloom on the
# phone. Without Xcode, use Finder instead: select the iPhone, open the Files
# tab, and drag the Shapeloom › Recordings folder out.
set -euo pipefail
DEST="${1:-dataset}"
BUNDLE_ID="${BUNDLE_ID:-com.minskylabs.headform}"
mkdir -p "$DEST"

DEVICE="${DEVICE:-$(xcrun devicectl list devices --json-output /dev/stdout 2>/dev/null \
  | python3 -c 'import json,sys; d=json.load(sys.stdin)["result"]["devices"]; print(next(x["identifier"] for x in d if x.get("connectionProperties",{}).get("transportType")=="wired"))')}"
echo "Pulling from device $DEVICE into $DEST"

xcrun devicectl device copy from \
  --device "$DEVICE" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE_ID" \
  --source Documents/Recordings \
  --destination "$DEST"

echo "Done. Benchmark with:"
echo "  swift run -c release --package-path Packages/ShapeloomCore shapeloom bench \"$DEST\""
