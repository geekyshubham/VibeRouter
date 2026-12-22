#!/usr/bin/env python3
"""Write a Sparkle feed that offers one release. Sparkle only ever installs the newest one."""
import argparse
import re
from email.utils import formatdate
from xml.sax.saxutils import escape, quoteattr

parser = argparse.ArgumentParser(description=__doc__)
for name in ("output", "title", "version", "build", "url", "signature", "length", "minimum-system"):
    parser.add_argument("--" + name, required=True)
args = parser.parse_args()

# 64 signature bytes in base64. An empty one would publish an update that no copy accepts.
if not re.fullmatch(r"[A-Za-z0-9+/]{86}==", args.signature):
    parser.error("the signature is missing or malformed")
if not args.build.isdigit() or not args.length.isdigit() or int(args.length) == 0:
    parser.error("build and length must be numbers")
try:
    published = open(args.output, encoding="utf-8").read()
except FileNotFoundError:
    published = ""
for build in re.findall(r"<sparkle:version>(\d+)</sparkle:version>", published):
    if int(build) > int(args.build):
        parser.error(f"the feed already offers build {build}, which is newer than {args.build}")

open(args.output, "w", encoding="utf-8").write(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>{escape(args.title)}</title>
    <link>https://github.com/Geekyshubham/VibeRouter/releases</link>
    <description>Updates for VibeRouter</description>
    <language>en</language>
    <item>
      <title>Version {escape(args.version)}</title>
      <link>https://github.com/Geekyshubham/VibeRouter/releases/tag/v{escape(args.version)}</link>
      <sparkle:version>{args.build}</sparkle:version>
      <sparkle:shortVersionString>{escape(args.version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{escape(args.minimum_system)}</sparkle:minimumSystemVersion>
      <pubDate>{formatdate(usegmt=True)}</pubDate>
      <enclosure url={quoteattr(args.url)} type="application/octet-stream" sparkle:edSignature={quoteattr(args.signature)} length={quoteattr(args.length)}/>
    </item>
  </channel>
</rss>
""")
