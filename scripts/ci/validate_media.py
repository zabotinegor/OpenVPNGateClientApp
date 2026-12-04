#!/usr/bin/env python3
"""Check that the media revision a pull request records exists and has the files the build needs.

Runs from trusted base-branch code only. The pull request head is read through the API and never checked out or
executed. The asset names mirror src/copy_drawables.gradle.kts.
"""
import json
import os
import re
import sys
import urllib.request

MEDIA_REPOSITORY = "OpenVPNGateClientMedia"
LOGO_DIRS = ("Logos", "Logo")
ICONS = ("appicon_GP_512x512.png", "appicon.png")
BANNERS = ("appbanner_GP_1280x720.png", "appdesc_GP_1024x500.png", "logo_with_text_1536x1024.png")
VIDEOS = ("Video/Logo text in right.gif", "Video/Logo text in bottom.gif")


def missing_assets(files: set) -> list:
    logo = next((d for d in LOGO_DIRS if any(f.startswith(d + "/") for f in files)), None)
    if logo is None:
        missing = ["Logo directory"]
    else:
        missing = [name for name, candidates in (("app icon", ICONS), ("banner", BANNERS))
                   if not any(f"{logo}/{c}" in files for c in candidates)]
    return missing + [v for v in VIDEOS if v not in files]


def get(url: str, token: str) -> dict:
    request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}",
                                                   "Accept": "application/vnd.github+json",
                                                   "User-Agent": "media-validation"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def validate(repository: str, head: str, repo_token: str, media_token: str, fetch=get) -> list:
    """Return the list of problems; empty means the recorded revision satisfies the contract."""
    if not re.fullmatch(r"[0-9a-f]{40}", head):
        return ["head is not a full commit SHA"]
    api = "https://api.github.com/repos"
    link = fetch(f"{api}/{repository}/contents/media?ref={head}", repo_token)
    if link.get("type") != "submodule":
        return ["media is not a submodule at this head"]
    owner = repository.split("/")[0]
    # Release checkout follows .gitmodules, so the recorded URL must name the repository validated here.
    url = f"https://github.com/{owner}/{MEDIA_REPOSITORY}.git"
    if link.get("submodule_git_url") != url:
        return [f"media submodule URL must be {url}"]
    # The Trees API also accepts tree IDs; only a commit can be checked out as a submodule.
    commit = fetch(f"{api}/{owner}/{MEDIA_REPOSITORY}/git/commits/{link['sha']}", media_token)
    if commit.get("sha") != link["sha"]:
        return [f"media {link['sha']} is not a commit"]
    tree = fetch(f"{api}/{owner}/{MEDIA_REPOSITORY}/git/trees/{commit['tree']['sha']}?recursive=1", media_token)
    if tree.get("truncated"):
        return ["media tree listing is truncated"]
    files = {e["path"] for e in tree["tree"] if e["type"] == "blob" and e.get("size", 0) > 0}
    return [f"media {link['sha']} lacks {name}" for name in missing_assets(files)]


def main() -> int:
    env = os.environ
    try:
        problems = validate(env["GITHUB_REPOSITORY"], env["PR_HEAD_SHA"], env["REPO_TOKEN"], env["MEDIA_TOKEN"])
    except (OSError, KeyError, ValueError) as error:  # unavailable revision, API failure, bad response
        problems = [f"cannot read the recorded media revision: {error}"]
    for problem in problems:
        print(f"::error::{problem}")
    if not problems:
        print("recorded media revision satisfies the asset contract")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
