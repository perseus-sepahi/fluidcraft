#!/bin/bash
# Point the Homebrew cask (macOS/Homebrew/fluidcraft.rb) at a release: its version and the disk
# image's SHA-256. The cask is published in the perseus-sepahi/homebrew-tap repository
# (Casks/fluidcraft.rb), so `brew install --cask perseus-sepahi/tap/fluidcraft` installs FluidCraft.
#
#   Scripts/update-cask.sh <version> <FluidCraft.dmg>
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:?usage: update-cask.sh <version> <FluidCraft.dmg>}"
DMG="${2:?usage: update-cask.sh <version> <FluidCraft.dmg>}"
CASK="$ROOT/macOS/Homebrew/fluidcraft.rb"

SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"
sed -i '' -E "s/^  version \".*\"/  version \"$VERSION\"/; s/^  sha256 \".*\"/  sha256 \"$SHA\"/" "$CASK"
grep -q "version \"$VERSION\"" "$CASK" && grep -q "sha256 \"$SHA\"" "$CASK" || { echo "error: could not update $CASK" >&2; exit 1; }
echo "Cask: FluidCraft $VERSION, sha256 $SHA"
