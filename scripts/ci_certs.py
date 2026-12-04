"""Lists (and with --delete, removes) the throwaway development certificates that
xcodebuild creates on each fresh CI runner. Only touches certs named 'Created via API'."""
import json, os, sys, time, urllib.request, urllib.error
import jwt

now = int(time.time())
token = jwt.encode({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"},
                   os.environ["ASC_KEY_P8"], algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"})

def api(method, path):
    req = urllib.request.Request("https://api.appstoreconnect.apple.com" + path, method=method,
                                 headers={"Authorization": f"Bearer {token}"})
    try:
        with urllib.request.urlopen(req) as r:
            body = r.read()
            return json.loads(body) if body else {}
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{method} {path} -> {e.code}: {e.read().decode()}")

certs = api("GET", "/v1/certificates?limit=200")["data"]
for c in certs:
    a = c["attributes"]
    print(c["id"], a.get("certificateType"), repr(a.get("name")), repr(a.get("displayName")), a.get("expirationDate"))
if "--delete" in sys.argv:
    for c in certs:
        a = c["attributes"]
        if a.get("certificateType") in ("DEVELOPMENT", "IOS_DEVELOPMENT") and "Created via API" in (a.get("displayName") or "") + (a.get("name") or ""):
            api("DELETE", f"/v1/certificates/{c['id']}")
            print("revoked", c["id"])
