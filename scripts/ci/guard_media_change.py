#!/usr/bin/env python3
"""Fail a pull request that changes the media pointer while nothing validates the real revision.

PR builds compile placeholder media, so such a change is allowed only when the target branch requires the
"Media validation" status check. The guard stops applying by itself once that rule exists.
"""
import json
import os
import sys
import urllib.parse
import urllib.request

REQUIRED_CHECK = "Media validation"


def get(url: str, token: str):
    request = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}",
                                                   "Accept": "application/vnd.github+json",
                                                   "User-Agent": "media-guard"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def problem(repository: str, base_ref: str, base: str, head: str, token: str, fetch=get):
    api = f"https://api.github.com/repos/{repository}"
    before, after = (fetch(f"{api}/contents/media?ref={sha}", token) for sha in (base, head))
    if (before.get("sha"), before.get("submodule_git_url")) == (after.get("sha"), after.get("submodule_git_url")):
        return None
    rules = fetch(f"{api}/rules/branches/{urllib.parse.quote(base_ref, safe='')}?per_page=100", token)
    required = {check["context"] for rule in rules if rule.get("type") == "required_status_checks"
                for check in rule["parameters"]["required_status_checks"]}
    if REQUIRED_CHECK in required:
        return None
    return f'media changes, but "{REQUIRED_CHECK}" is not a required check on {base_ref}'


def main() -> int:
    env = os.environ
    try:
        found = problem(env["GITHUB_REPOSITORY"], env["PR_BASE_REF"], env["PR_BASE_SHA"], env["PR_HEAD_SHA"],
                        env["REPO_TOKEN"])
    except (OSError, KeyError, ValueError, TypeError) as error:
        found = f"cannot check the media pointer: {error}"
    if found:
        print(f"::error::{found}")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
