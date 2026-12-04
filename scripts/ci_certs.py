"""Lists (and with --delete, removes) the throwaway development certificates that
xcodebuild creates on each fresh CI runner. Only touches certs named 'Created via API'."""
import sys
from asc import api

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
