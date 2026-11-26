"""Validate or append a signed macOS release to the Sparkle appcast."""

import argparse
from base64 import b64decode
from datetime import datetime, timezone
from email.utils import format_datetime
from pathlib import Path
import xml.etree.ElementTree as ET


SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
RELEASE_BASE = "https://github.com/mjason/erhux/releases/download"
ET.register_namespace("sparkle", SPARKLE)


def sparkle(name):
    return f"{{{SPARKLE}}}{name}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("appcast", type=Path)
    parser.add_argument("version")
    parser.add_argument("build", type=int)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--signature")
    args = parser.parse_args()
    if bool(args.archive) != bool(args.signature):
        parser.error("--archive and --signature must be supplied together")

    tree = ET.parse(args.appcast)
    channel = tree.getroot().find("channel")
    if channel is None:
        parser.error("appcast is missing its RSS channel")
    for item in channel.findall("item"):
        if item.findtext(sparkle("shortVersionString")) == args.version:
            parser.error(f"version {args.version} already exists in the appcast")
        if args.build <= int(item.findtext(sparkle("version"))):
            parser.error("build number must be greater than every published build number")
    if args.build < 1:
        parser.error("build number must be positive")
    if args.archive is None:
        return

    if len(b64decode(args.signature, validate=True)) != 64:
        parser.error("invalid Ed25519 signature")
    expected_name = f"ErhuX-{args.version}-macOS.zip"
    if args.archive.name != expected_name:
        parser.error(f"archive must be named {expected_name}")

    item = ET.Element("item")
    ET.SubElement(item, "title").text = f"ErhuX {args.version}"
    ET.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, sparkle("version")).text = str(args.build)
    ET.SubElement(item, sparkle("shortVersionString")).text = args.version
    ET.SubElement(item, sparkle("minimumSystemVersion")).text = "14.0"
    ET.SubElement(item, "enclosure", {
        "url": f"{RELEASE_BASE}/v{args.version}/{expected_name}",
        "length": str(args.archive.stat().st_size),
        "type": "application/octet-stream",
        sparkle("edSignature"): args.signature,
    })
    channel.insert(1, item)
    ET.indent(tree, space="  ")
    with args.appcast.open("wb") as file:
        tree.write(file, encoding="utf-8", xml_declaration=True)
        file.write(b"\n")


if __name__ == "__main__":
    main()
