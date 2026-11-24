#!/usr/bin/env python3
"""Print, as JSON, a 7-day presigned GET URL for every file uploaded to R2.

    presign.py <r2-prefix> <artifact-dir>

For each file in <artifact-dir> the output has name, size, sha256 (from
<artifact-dir>/SHA256SUMS when listed there), key and url. The bucket stays
private: whoever holds a URL can download that one object until it expires.

Credentials come from the environment, as for gaokun-android scripts/r2-upload.py:
    R2_ENDPOINT  R2_BUCKET  R2_ACCESS_KEY_ID  R2_SECRET_ACCESS_KEY
Standard library only. Signs path-style URLs with SigV4, region "auto".
"""
import datetime
import hashlib
import hmac
import json
import os
import sys
import urllib.parse

EXPIRES = 7 * 24 * 3600  # SigV4 maximum
REGION = "auto"


def _q(s, safe="-_.~"):
    return urllib.parse.quote(s, safe=safe)


def presign(endpoint, key_id, secret, bucket, key, now, region=REGION, expires=EXPIRES):
    """Path-style URL; an empty bucket gives a virtual-hosted one (used by the self-test)."""
    host = urllib.parse.urlparse(endpoint).netloc
    amzdate = now.strftime("%Y%m%dT%H%M%SZ")
    day = now.strftime("%Y%m%d")
    scope = f"{day}/{region}/s3/aws4_request"
    path = "/" + _q(f"{bucket}/{key}" if bucket else key, safe="-_.~/")
    params = {
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256",
        "X-Amz-Credential": f"{key_id}/{scope}",
        "X-Amz-Date": amzdate,
        "X-Amz-Expires": str(expires),
        "X-Amz-SignedHeaders": "host",
    }
    query = "&".join(f"{_q(k)}={_q(v)}" for k, v in sorted(params.items()))
    canonical = "\n".join(["GET", path, query, f"host:{host}\n", "host", "UNSIGNED-PAYLOAD"])
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amzdate, scope,
                         hashlib.sha256(canonical.encode()).hexdigest()])

    def h(k, m):
        return hmac.new(k, m.encode(), hashlib.sha256).digest()

    k = h(h(h(h(("AWS4" + secret).encode(), day), region), "s3"), "aws4_request")
    sig = hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest()
    return f"https://{host}{path}?{query}&X-Amz-Signature={sig}"


def sha256_of(path):
    d = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            d.update(chunk)
    return d.hexdigest()


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    prefix, art = sys.argv[1].rstrip("/"), sys.argv[2]
    env = os.environ
    try:
        endpoint, bucket = env["R2_ENDPOINT"], env["R2_BUCKET"]
        key_id, secret = env["R2_ACCESS_KEY_ID"], env["R2_SECRET_ACCESS_KEY"]
    except KeyError as e:
        sys.exit(f"missing environment variable {e}")

    sums = {}
    sums_path = os.path.join(art, "SHA256SUMS")
    if os.path.exists(sums_path):
        with open(sums_path) as f:
            for line in f:
                digest, name = line.rstrip("\n").split(None, 1)
                sums[name.lstrip("*")] = digest

    now = datetime.datetime.now(datetime.timezone.utc)
    out = []
    for name in sorted(os.listdir(art)):
        p = os.path.join(art, name)
        if not os.path.isfile(p):
            continue
        key = f"{prefix}/{name}"
        out.append({
            "name": name,
            "size": os.path.getsize(p),
            "sha256": sums.get(name) or sha256_of(p),
            "key": key,
            "url": presign(endpoint, key_id, secret, bucket, key, now),
            "expires_utc": (now + datetime.timedelta(seconds=EXPIRES)).strftime("%Y-%m-%dT%H:%M:%SZ"),
        })
    json.dump(out, sys.stdout, indent=1)
    print()


if __name__ == "__main__":
    main()
