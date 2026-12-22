#!/usr/bin/env python3
"""Writes repo.json, the AltStore source of this repository, from its releases.

Usage: gh api "repos/OWNER/REPO/releases?per_page=50" | make_source.py OWNER/REPO [--prereleases] > repo.json

The workflow attaches the result to every official release, so
https://github.com/OWNER/REPO/releases/latest/download/repo.json
always offers the latest one.
"""
import json
import re
import sys

repository = sys.argv[1]
prereleases = "--prereleases" in sys.argv[2:]
raw = f"https://raw.githubusercontent.com/{repository}/main/Ksign/Resources"
icon = f"{raw}/Assets.xcassets/AppIcon.appiconset/Ksign-default.png"


def changes(body):
    """The bullet points of the release notes, without commit hashes."""
    lines = re.findall(r"^\* (.+?)(?: \([0-9a-f]{7,}\))?\s*$", body or "", re.M)
    lines = [line for line in lines if not line.startswith("Merge ")][:15]
    return "\n".join(f"- {line}" for line in lines) or "Bug fixes and improvements."


versions = []
for release in json.load(sys.stdin):
    match = re.fullmatch(r"v(\d+\.\d+\.\d+)(-beta\.\d+)?", release["tag_name"])
    ipa = next((a for a in release["assets"] if a["name"] == "Ksign.ipa"), None)
    if not match or not ipa or release["draft"] or (release["prerelease"] and not prereleases):
        continue
    version = match[1]
    # The app of a beta has the version it prepares: only its newest build counts.
    if any(v["version"] == version for v in versions):
        continue
    versions.append({
        "version": version,
        "buildVersion": "1",
        "date": release["published_at"],
        "localizedDescription": changes(release["body"]),
        "downloadURL": ipa["browser_download_url"],
        "size": ipa["size"],
        "minOSVersion": "16.0",
    })
if not versions:
    sys.exit("No release with a Ksign.ipa")
versions.sort(key=lambda v: [int(n) for n in v["version"].split(".")], reverse=True)

latest = versions[0]
owner = repository.split("/")[0]
source = {
    "name": f"Ksign ({owner})",
    # Not the original's: apps refuse two sources with the same identifier.
    "identifier": f"{owner.lower()}.ksign-repo",
    "subtitle": "Ksign, faster",
    "description": f"Ksign builds by {owner}, based on Ksign by Nagata Asami.",
    "iconURL": f"{raw}/AppIcons/kana_peek.png",
    "website": f"https://github.com/{repository}",
    "tintColor": "3c94fc",
    "apps": [{
        "name": "Ksign",
        "bundleIdentifier": "nya.asami.ksign",
        "developerName": f"{owner}, Nagata Asami",
        "subtitle": "Sign and install apps from your sources.",
        "localizedDescription": "Browse sources, download apps, sign them with your certificate and install them, on the device.",
        "iconURL": icon,
        "tintColor": "3c94fc",
        "category": "utilities",
        "versions": versions,
        "appPermissions": {},
        # Older clients read the latest version here.
        "version": latest["version"],
        "versionDate": latest["date"],
        "versionDescription": latest["localizedDescription"],
        "downloadURL": latest["downloadURL"],
        "size": latest["size"],
    }],
}
json.dump(source, sys.stdout, indent=2, ensure_ascii=False)
print()
