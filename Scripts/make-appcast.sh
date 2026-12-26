#!/bin/bash
# Write the update feed for a release: macOS/Direct/appcast.xml, one item describing the disk image
# (version, size, EdDSA signature) with the release notes. It is uploaded with the disk image to the
# GitHub release, and FluidCraft reads it from .../releases/latest/download/appcast.xml.
#
#   Scripts/make-appcast.sh <FluidCraft.dmg> <version> <build> [download URL]
#
# The signature is made with Sparkle's private key: from the login keychain, where Sparkle's
# generate_keys keeps it under the account "fluidcraft" (.build/artifacts/sparkle/Sparkle/bin/
# generate_keys --account fluidcraft; its public key is in macOS/Direct/sparkle-public-key.txt), or
# from the file named by SPARKLE_KEY_FILE. SPARKLE_ACCOUNT names another keychain account;
# APPCAST_OUT writes the feed somewhere else (tests).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DMG="${1:?usage: make-appcast.sh <FluidCraft.dmg> <version> <build> [download URL]}"
VERSION="${2:?version}"
BUILD="${3:?build}"
URL="${4:-https://github.com/perseus-sepahi/fluidcraft/releases/download/v$VERSION/FluidCraft.dmg}"
OUT="${APPCAST_OUT:-$ROOT/macOS/Direct/appcast.xml}"
NOTES="$ROOT/macOS/Direct/release-notes.md"
SIGN="$ROOT/.build/artifacts/sparkle/Sparkle/bin/sign_update"
[ -x "$SIGN" ] || { echo "error: Sparkle's sign_update is missing (swift package resolve)" >&2; exit 1; }

if [ -n "${SPARKLE_KEY_FILE:-}" ]; then
    ATTRS="$("$SIGN" --ed-key-file "$SPARKLE_KEY_FILE" "$DMG")"
else
    ATTRS="$("$SIGN" --account "${SPARKLE_ACCOUNT:-fluidcraft}" "$DMG")"
fi
case "$ATTRS" in *sparkle:edSignature=*length=*) ;; *) echo "error: sign_update gave no signature: $ATTRS" >&2; exit 1 ;; esac

# The release notes as HTML for the update window (the install steps are left out: an update needs none).
NOTES_HTML="$(python3 - "$NOTES" <<'PY'
import html, re, sys
text = open(sys.argv[1], encoding="utf-8").read()
def inline(s):
    s = html.escape(s, quote=False)
    s = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", s)
    s = re.sub(r"(?<![\w*])\*([^*\s][^*]*?)\*(?![\w*])", r"<em>\1</em>", s)
    s = re.sub(r"`(.+?)`", r"<code>\1</code>", s)
    s = re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)", r'<a href="\2">\1</a>', s)
    return s
out, skip = [], False
for block in re.split(r"\n\s*\n", text.strip()):
    lines = block.strip().splitlines()
    if lines[0].startswith("## "):
        skip = lines[0][3:].strip().lower() == "install"
        if not skip:
            out.append("<h3>%s</h3>" % inline(lines[0][3:].strip()))
        lines = lines[1:]
        if not lines:
            continue
    if skip:
        continue
    if all(re.match(r"(- |\d+\. )", l) for l in lines):
        tag = "ul" if lines[0].startswith("- ") else "ol"
        items = "".join("<li>%s</li>" % inline(re.sub(r"^(- |\d+\. )", "", l)) for l in lines)
        out.append("<%s>%s</%s>" % (tag, items, tag))
    else:
        out.append("<p>%s</p>" % inline(" ".join(l.strip() for l in lines)))
print("\n".join(out).replace("]]>", "]]&gt;"))
PY
)"

PUBDATE="$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")"
mkdir -p "$(dirname "$OUT")"
cat > "$OUT" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>FluidCraft</title>
    <link>https://github.com/perseus-sepahi/fluidcraft</link>
    <description>FluidCraft releases</description>
    <language>en</language>
    <item>
      <title>FluidCraft $VERSION</title>
      <pubDate>$PUBDATE</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/perseus-sepahi/fluidcraft/releases</sparkle:fullReleaseNotesLink>
      <description><![CDATA[
$NOTES_HTML
      ]]></description>
      <enclosure url="$URL" type="application/octet-stream" $ATTRS />
    </item>
  </channel>
</rss>
XML
xmllint --noout "$OUT"
echo "Wrote $OUT ($VERSION, build $BUILD)"
