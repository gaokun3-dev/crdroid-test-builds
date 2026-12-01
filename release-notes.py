#!/usr/bin/env python3
"""Title and notes of one build's release, in Markdown (run by `gk3cloud ci`).

    release-notes.py RESULT_JSON SRC_REPO SHA BRANCH TITLE_OUT > notes.md

RESULT_JSON  the build VM's result.json
SRC_REPO     owner/name of the source repository on GitHub
SHA          the commit that was built (full SHA)
BRANCH       the source branch the commit was built from
TITLE_OUT    file that receives the release title, "<short SHA>@<branch>"

The notes link the commit and give the branch and the security patch level
(left out when the build has none).
"""
import json
import re
import sys


def main():
    result_path, src_repo, sha, branch, title_out = sys.argv[1:6]
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        sys.exit("SHA must be a full 40-character SHA")
    if not re.fullmatch(r"[A-Za-z0-9._/-]+", branch):
        sys.exit("invalid branch: %s" % branch)
    r = json.load(open(result_path))
    spl = r.get("security_patch") or ""
    short = sha[:7]

    with open(title_out, "w") as f:
        f.write("%s@%s" % (short, branch))
    out = ["Built from [%s](https://github.com/%s/commit/%s) on branch `%s`."
           % (short, src_repo, sha, branch)]
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", spl):
        out += ["", "Security Patch Level: %s" % spl]
    sys.stdout.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()
