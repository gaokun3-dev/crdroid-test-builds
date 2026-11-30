#!/usr/bin/env python3
"""Upload files as assets of a GitHub release (draft or published).

    GK3_GH_TOKEN=... gh-upload.py <release API URL> <file>... > files.json

<release API URL> is https://api.github.com/repos/<owner>/<repo>/releases/<id>.
Each file becomes an asset named after its basename; an asset of the same
name, e.g. left by an earlier failed attempt, is replaced. A file is tried
three times. Prints a JSON list of {name, size, sha256, url, id} on stdout.
The token is read from the environment and never printed. Output is ASCII.
"""
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API_VERSION = "2022-11-28"


def call(method, url, token, data=None, headers=None, timeout=60):
    h = {
        "Authorization": "Bearer " + token,
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": API_VERSION,
        "User-Agent": "gk3-build",
    }
    if headers:
        h.update(headers)
    req = urllib.request.Request(url, data=data, method=method, headers=h)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        body = resp.read()
    return json.loads(body) if body else None


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def upload(release_url, upload_base, token, path):
    name = os.path.basename(path)
    size = os.path.getsize(path)
    digest = sha256_of(path)
    for attempt in (1, 2, 3):
        try:
            for asset in call("GET", release_url + "/assets?per_page=100", token) or []:
                if asset["name"] == name:
                    call("DELETE", asset["url"], token)
            with open(path, "rb") as f:
                asset = call(
                    "POST", upload_base + "?name=" + urllib.parse.quote(name), token, data=f,
                    headers={"Content-Type": "application/octet-stream",
                             "Content-Length": str(size)},
                    timeout=900)
            if asset.get("name") != name or asset.get("size") != size:
                raise ValueError("GitHub reports %s, %s bytes" % (asset.get("name"), asset.get("size")))
            # Assets carry a "sha256:<hex>" digest on current GitHub.
            got = asset.get("digest")
            if got and got != "sha256:" + digest:
                raise ValueError("GitHub reports digest %s" % got)
            return {"name": name, "size": size, "sha256": digest,
                    "url": asset["browser_download_url"], "id": asset["id"]}
        except (urllib.error.URLError, OSError, ValueError, KeyError) as e:
            print("upload %s: attempt %d failed: %s" % (name, attempt, e), file=sys.stderr)
            if attempt == 3:
                raise SystemExit("upload %s failed" % name)
            time.sleep(20 * attempt)


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__.strip())
    token = os.environ.get("GK3_GH_TOKEN") or ""
    if not token:
        raise SystemExit("GK3_GH_TOKEN is not set")
    release_url = sys.argv[1].rstrip("/")
    if not release_url.startswith("https://api.github.com/repos/"):
        raise SystemExit("not a GitHub release API URL: %s" % release_url)
    release = call("GET", release_url, token)
    upload_base = release["upload_url"].split("{", 1)[0]
    files = []
    for path in sys.argv[2:]:
        files.append(upload(release_url, upload_base, token, path))
        print("uploaded %s (%d bytes)" % (files[-1]["name"], files[-1]["size"]), file=sys.stderr)
    json.dump(files, sys.stdout, indent=1)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
