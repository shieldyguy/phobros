"""Register the explicit App IDs with Apple so App Store Connect can see them.
Idempotent. Runs in CI with the ASC key from repo secrets."""
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt

IDS = [
    ("com.lunchfirm.phobros", "Phobros"),
    ("com.lunchfirm.phobros.messages", "Phobros Messages"),
]

kid = os.environ["ASC_KEY_ID"]
issuer = os.environ["ASC_ISSUER_ID"]
key = os.environ["ASC_KEY_P8"]
now = int(time.time())
token = jwt.encode(
    {"iss": issuer, "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"},
    key,
    algorithm="ES256",
    headers={"kid": kid, "typ": "JWT"},
)


def api(method, path, body=None):
    req = urllib.request.Request(
        "https://api.appstoreconnect.apple.com" + path,
        method=method,
        data=json.dumps(body).encode() if body else None,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{method} {path} -> {e.code}: {e.read().decode()}")


for ident, name in IDS:
    q = urllib.parse.quote("filter[identifier]") + "=" + urllib.parse.quote(ident)
    found = [b for b in api("GET", f"/v1/bundleIds?{q}")["data"]
             if b["attributes"]["identifier"] == ident]
    if found:
        print(f"exists: {ident} ({found[0]['attributes']['name']})")
        continue
    api("POST", "/v1/bundleIds", {"data": {"type": "bundleIds", "attributes": {
        "identifier": ident, "name": name, "platform": "IOS"}}})
    print(f"registered: {ident}")
